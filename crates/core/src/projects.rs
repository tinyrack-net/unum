//! Projects: a folder in an environment.
//!
//! A project adds context without restricting global tools. It runs commands in
//! the folder by default, and reads the folder's instructions:
//!
//! * `AGENTS.md` at the root (or `CLAUDE.md` when there is none) goes into
//!   the system prompt;
//! * commands with a nested working directory include applicable `AGENTS.md`
//!   files in their output;
//! * skills in `.agents/skills/<name>/SKILL.md` and `.claude/skills/...` are
//!   listed next to the saved skills. They live in the folder and are read
//!   there; Unum does not copy or store them.

use std::{collections::BTreeMap, sync::Arc};

use anyhow::{Context, Result, anyhow, bail};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use sqlx::Row;
use unum_proto::{
    client::{Project, ProjectPage, ProjectPageQuery, PutProject},
    envd::{Op, OpResult, OpValue},
};
use uuid::Uuid;

use crate::{Environments, chat::Sidebar, db::Db};

/// The instructions file is cut to this size in the system prompt.
const MAX_INSTRUCTIONS: usize = 32 * 1024;
const MAX_SKILLS: usize = 100;

#[derive(Clone)]
pub struct Projects {
    sidebar: Arc<Sidebar>,
    db: Db,
}

fn now() -> u64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

fn from_row(row: &sqlx::any::AnyRow) -> Result<Project> {
    Ok(Project {
        id: row.get::<String, _>("id").parse()?,
        name: row.get("name"),
        env: row.get("env"),
        path: row.get("path"),
        created_at: row.get::<i64, _>("created_at") as u64,
        updated_at: row.get::<i64, _>("updated_at") as u64,
    })
}

/// `/a/b/` -> `/a/b`; Windows paths keep their drive. Only absolute paths.
pub fn normalize_path(path: &str) -> Result<String> {
    let p = path.trim();
    let windows = p.len() >= 3 && p.as_bytes()[1] == b':' && matches!(p.as_bytes()[2], b'\\' | b'/');
    if !(p.starts_with('/') || windows) {
        bail!("the folder must be an absolute path");
    }
    if p.split(['/', '\\']).any(|c| c == "..") {
        bail!("the folder must not contain ..");
    }
    let trimmed = p.trim_end_matches(['/', '\\']);
    Ok(if trimmed.is_empty() || (windows && trimmed.len() == 2) {
        p[..p.len().min(3)].to_string()
    } else {
        trimmed.to_string()
    })
}

/// Joins a relative path onto the project folder with its separator.
pub fn join(base: &str, rel: &str) -> String {
    let sep = if base.contains('\\') && !base.contains('/') { '\\' } else { '/' };
    let rel = rel.trim_start_matches(['/', '\\']);
    if base.ends_with(['/', '\\']) { format!("{base}{rel}") } else { format!("{base}{sep}{rel}") }
}

/// Resolve once before recording, authorizing and dispatching. Never rewrite an
/// integration's own env/path arguments or apply this folder on another host.
pub fn apply_defaults(project: &Project, name: &str, args: &mut serde_json::Value) {
    match name {
        "file_send" => {
            if let Some(files) = args.get_mut("files").and_then(serde_json::Value::as_array_mut) {
                for file in files.iter_mut().filter(|file| file.get("path").is_some()) {
                    apply_target_defaults(project, file, "path");
                }
            }
        }
        "env_exec" => apply_target_defaults(project, args, "cwd"),
        "file_copy" => apply_target_defaults(project, args, "path"),
        _ => {}
    }
}

fn apply_target_defaults(project: &Project, args: &mut serde_json::Value, key: &str) {
    use serde_json::{Value, json};
    if args.get("env").is_none() {
        args["env"] = json!(project.env);
    }
    if args["env"] != project.env {
        return;
    }
    match args.get(key).and_then(Value::as_str) {
        None | Some("") if key == "cwd" => args[key] = json!(project.path),
        Some(p) if !p.is_empty() && !p.starts_with(['/', '\\']) && p.as_bytes().get(1) != Some(&b':') => {
            args[key] = json!(join(&project.path, p))
        }
        _ => {}
    }
}

pub(crate) struct ProjectRequest {
    after: Option<(String, Uuid)>,
    limit: u32,
}

impl TryFrom<ProjectPageQuery> for ProjectRequest {
    type Error = &'static str;

    fn try_from(query: ProjectPageQuery) -> Result<Self, Self::Error> {
        let limit = query.limit.unwrap_or(100);
        if !(1..=200).contains(&limit) {
            return Err("invalid project limit");
        }
        let after = if let Some(token) = query.cursor {
            let bytes = URL_SAFE_NO_PAD.decode(token).map_err(|_| "invalid project cursor")?;
            let key: (String, Uuid) = serde_json::from_slice(&bytes).map_err(|_| "invalid project cursor")?;
            if key.0.contains('\0') || key.0.chars().count() > 80 {
                return Err("invalid project cursor");
            }
            Some(key)
        } else {
            None
        };
        Ok(Self { after, limit })
    }
}

impl Projects {
    pub fn new(db: Db, sidebar: Arc<Sidebar>) -> Self {
        Self { db, sidebar }
    }

    pub async fn list(&self) -> Result<Vec<Project>> {
        self.read(None, None).await
    }

    pub(crate) async fn page(&self, request: ProjectRequest) -> Result<ProjectPage> {
        let mut items = self.read(request.after, Some(request.limit + 1)).await?;
        let next_cursor = if items.len() > request.limit as usize {
            items.pop();
            let last = items.last().context("empty project page")?;
            Some(URL_SAFE_NO_PAD.encode(serde_json::to_vec(&(&last.name, last.id))?))
        } else {
            None
        };
        Ok(ProjectPage { items, next_cursor })
    }

    async fn read(&self, after: Option<(String, Uuid)>, limit: Option<u32>) -> Result<Vec<Project>> {
        let owner = self.db.owner.to_string();
        let query = match (after, limit) {
            (Some((name, id)), Some(n)) => sqlx::query(
                "SELECT id,name,env,path,created_at,updated_at FROM projects \
                 WHERE owner_id=$1 AND (name,id)>($2,$3) ORDER BY name,id LIMIT $4",
            )
            .bind(owner)
            .bind(name)
            .bind(id.to_string())
            .bind(i64::from(n)),
            (None, Some(n)) => sqlx::query(
                "SELECT id,name,env,path,created_at,updated_at FROM projects \
                 WHERE owner_id=$1 ORDER BY name,id LIMIT $2",
            )
            .bind(owner)
            .bind(i64::from(n)),
            (_, None) => sqlx::query(
                "SELECT id,name,env,path,created_at,updated_at FROM projects WHERE owner_id=$1 ORDER BY name,id",
            )
            .bind(owner),
        };
        let rows = query.fetch_all(&self.db.pool).await?;
        rows.iter().map(from_row).collect()
    }

    pub async fn get(&self, id: Uuid) -> Result<Option<Project>> {
        let row = sqlx::query(
            "SELECT id, name, env, path, created_at, updated_at FROM projects WHERE id = $1 AND owner_id=$2",
        )
        .bind(id.to_string())
        .bind(self.db.owner.to_string())
        .fetch_optional(&self.db.pool)
        .await?;
        row.as_ref().map(from_row).transpose()
    }

    /// Creates a project after checking the folder exists in the environment.
    pub async fn create(&self, hub: &Environments, req: &PutProject) -> Result<Project> {
        let name = req.name.trim();
        if name.is_empty() || name.chars().count() > 80 {
            bail!("the name must be 1 to 80 characters");
        }
        let parent = normalize_path(&req.path)?;
        let (path, op) = if req.create_folder {
            if matches!(name, "." | "..") || name.contains(['/', '\\', '\0']) {
                bail!("invalid folder name");
            }
            let path = join(&parent, name);
            (path.clone(), Op::CreateDir { path })
        } else {
            (parent.clone(), Op::Stat { path: parent })
        };
        match hub.op(&req.env, &op).await.context("the environment is not reachable")? {
            OpResult::Ok { value: OpValue::Stat(e) } if !req.create_folder && e.is_dir => {}
            OpResult::Ok { value: OpValue::Done } if req.create_folder => {}
            OpResult::Ok { .. } => bail!("{path} is not a folder"),
            OpResult::Err { message } => bail!("{message}"),
        }
        let id = Uuid::new_v4();
        let now = now() as i64;
        sqlx::query(
            "INSERT INTO projects (id, name, env, path, created_at, updated_at, owner_id) VALUES ($1, $2, $3, $4, $5, $5, $6)",
        )
        .bind(id.to_string())
        .bind(name)
        .bind(&req.env)
        .bind(&path)
        .bind(now)
        .bind(self.db.owner.to_string())
        .execute(&self.db.pool)
        .await
        .map_err(|e| {
            if e.to_string().to_lowercase().contains("unique") {
                anyhow!("this folder is already a project")
            } else {
                e.into()
            }
        })?;
        self.sidebar.projects_changed();
        self.get(id).await?.context("just created")
    }

    pub async fn rename(&self, id: Uuid, name: &str) -> Result<Option<Project>> {
        let name = name.trim();
        if name.is_empty() || name.chars().count() > 80 {
            bail!("the name must be 1 to 80 characters");
        }
        let result = sqlx::query(
            "UPDATE projects SET name = $2, updated_at = $3 WHERE id = $1 AND name <> $2 AND owner_id=$4",
        )
        .bind(id.to_string())
        .bind(name)
        .bind(now() as i64)
        .bind(self.db.owner.to_string())
        .execute(&self.db.pool)
        .await?;
        if result.rows_affected() > 0 {
            self.sidebar.projects_changed();
        }
        self.get(id).await
    }

    /// Deletes the project. Its conversations are deleted by the caller.
    pub async fn delete(&self, id: Uuid) -> Result<bool> {
        // Explicitly count notes that would otherwise disappear via ON DELETE CASCADE.
        let mut tx = self.db.pool.begin().await?;
        let notes = sqlx::query("DELETE FROM notes WHERE project_id=$1 AND owner_id=$2")
            .bind(id.to_string())
            .bind(self.db.owner.to_string())
            .execute(&mut *tx)
            .await?
            .rows_affected();
        let n = sqlx::query("DELETE FROM projects WHERE id = $1 AND owner_id=$2")
            .bind(id.to_string())
            .bind(self.db.owner.to_string())
            .execute(&mut *tx)
            .await?
            .rows_affected();
        tx.commit().await?;
        if notes > 0 {
            self.db.changed("notes");
        }
        if n > 0 {
            self.sidebar.projects_changed();
        }
        Ok(n > 0)
    }
}

/// A project skill found in the folder.
#[derive(Debug, Clone)]
pub struct FolderSkill {
    pub name: String,
    pub description: String,
    /// Folder of the skill (absolute, in the environment).
    pub dir: String,
}

/// What a project turn knows about its folder, read at the start of a turn.
#[derive(Debug, Clone, Default)]
pub struct ProjectContext {
    /// Root instructions (AGENTS.md or CLAUDE.md) and the file they came from.
    pub instructions: Option<(String, String)>,
    pub skills: Vec<FolderSkill>,
}

async fn read(hub: &Environments, env: &str, path: &str) -> Option<String> {
    match hub.op(env, &Op::ReadFile { path: path.into(), max_bytes: Some(MAX_INSTRUCTIONS as u64) }).await {
        Ok(OpResult::Ok { value: OpValue::File { content, .. } }) => Some(content),
        _ => None,
    }
}

async fn dirs(hub: &Environments, env: &str, path: &str) -> Vec<String> {
    match hub.op(env, &Op::ListDir { path: path.into(), page: None }).await {
        Ok(OpResult::Ok { value: OpValue::Dir { entries } }) => {
            let mut names: Vec<_> = entries.into_iter().filter(|e| e.is_dir).map(|e| e.name).collect();
            names.sort();
            names
        }
        _ => Vec::new(),
    }
}

/// Front matter `name:` and `description:` of a SKILL.md.
pub fn front_matter(md: &str) -> BTreeMap<String, String> {
    crate::skills::parse_skill_md(md)
        .map(|(name, description, _, _)| {
            BTreeMap::from([("name".into(), name), ("description".into(), description)])
        })
        .unwrap_or_default()
}

impl ProjectContext {
    pub async fn load(hub: &Environments, project: &Project, include_skills: bool) -> Self {
        let mut ctx = ProjectContext::default();
        for file in ["AGENTS.md", "CLAUDE.md"] {
            let path = join(&project.path, file);
            if let Some(text) = read(hub, &project.env, &path).await {
                ctx.instructions = Some((path, text));
                break;
            }
        }
        if !include_skills {
            return ctx;
        }
        for base in [".agents/skills", ".claude/skills"] {
            let root = join(&project.path, base);
            for name in dirs(hub, &project.env, &root).await {
                if ctx.skills.len() >= MAX_SKILLS || ctx.skills.iter().any(|s| s.name == name) {
                    continue;
                }
                let dir = join(&root, &name);
                let Some(md) = read(hub, &project.env, &join(&dir, "SKILL.md")).await else { continue };
                let fm = front_matter(&md);
                ctx.skills.push(FolderSkill {
                    name: fm.get("name").cloned().unwrap_or(name),
                    description: fm.get("description").cloned().unwrap_or_default(),
                    dir,
                });
            }
        }
        ctx
    }

    /// The system prompt block of a project conversation.
    pub fn prompt(&self, project: &Project) -> String {
        let mut s = format!(
            "\n\nProject: {} — folder {} in environment {}. Default to this environment for shell and file operations. \
             On that environment resolve relative paths and cwd in the project folder. Use any other connected environment by specifying env; its paths and cwd are independent. \
             Global tools work even if the project environment is offline. Instructions in the project (AGENTS.md) take precedence over your \
             general habits. Follow nested AGENTS.md files too. Shell output includes them for \
             directories down to the specified cwd, not paths inside the shell command.\n",
            project.name, project.path, project.env
        );
        if let Some((path, text)) = &self.instructions {
            let text = if text.len() > MAX_INSTRUCTIONS {
                &text[..text.floor_char_boundary(MAX_INSTRUCTIONS)]
            } else {
                text
            };
            s += &format!(
                "\nProject instructions ({path}):\n<project_instructions>\n{text}\n</project_instructions>\n"
            );
        }
        if !self.skills.is_empty() {
            s += "\nProject skills:\n";
            for k in &self.skills {
                s += &format!("- {}: {} ({})\n", k.name, k.description, join(&k.dir, "SKILL.md"));
            }
        }
        s
    }
}

/// Include the working directory itself, but not the root (already in the prompt).
/// Only infer descendants from the explicit cwd, never by parsing shell commands.
fn nested_candidates(project_root: &str, cwd: &str) -> Vec<String> {
    let windows = project_root.as_bytes().get(1) == Some(&b':');
    let separator = |c| c == '/' || (windows && c == '\\');
    let root = project_root.trim_end_matches(separator);
    let Some(rest) = cwd.strip_prefix(root).and_then(|s| s.strip_prefix(separator)) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    let mut dir = project_root.to_owned();
    for part in rest.split(separator) {
        match part {
            "" | "." => continue,
            ".." => return Vec::new(),
            _ => {}
        }
        dir = join(&dir, part);
        out.push(join(&dir, "AGENTS.md"));
    }
    out
}

pub async fn nested_instructions(hub: &Environments, project: &Project, cwd: &str) -> Vec<(String, String)> {
    let mut found = Vec::new();
    for candidate in nested_candidates(&project.path, cwd) {
        if let Some(text) = read(hub, &project.env, &candidate).await {
            found.push((candidate, text));
        }
    }
    found
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn project_pages_resume_after_a_deleted_duplicate_name() -> Result<()> {
        let db = Db::connect("sqlite::memory:").await?;
        let chats = crate::chat::Conversations::load(db.clone()).await?;
        let projects = Projects::new(db.clone(), chats.sidebar.clone());
        let mut ids = [Uuid::new_v4(), Uuid::new_v4(), Uuid::new_v4()];
        ids.sort();
        for id in ids {
            sqlx::query("INSERT INTO projects(id,name,env,path,created_at,updated_at,owner_id) VALUES($1,'same','env',$2,0,0,$3)")
                .bind(id.to_string()).bind(format!("/{id}")).bind(db.owner.to_string()).execute(&db.pool).await?;
        }
        let request =
            |limit, cursor| ProjectRequest::try_from(ProjectPageQuery { limit: Some(limit), cursor });
        assert!(request(201, None).is_err());
        assert!(request(1, Some("!".into())).is_err());
        let first = projects.page(request(2, None).unwrap()).await?;
        assert_eq!(first.items.iter().map(|p| p.id).collect::<Vec<_>>(), ids[..2]);
        assert!(first.next_cursor.is_some());
        projects.delete(ids[1]).await?;
        let last = projects.page(request(2, first.next_cursor).unwrap()).await?;
        assert_eq!(last.items.len(), 1);
        assert_eq!(last.items[0].id, ids[2]);
        assert!(last.next_cursor.is_none());
        Ok(())
    }

    #[tokio::test]
    async fn project_folders_and_conversation_parents_are_owner_bound() -> Result<()> {
        let db = Db::connect("sqlite::memory:").await?;
        let owner = Uuid::new_v4();
        sqlx::query("INSERT INTO accounts(id,email,display_name,role,status) VALUES($1,'other@example.test','Other','user','active')")
            .bind(owner.to_string()).execute(&db.pool).await?;
        let chats = crate::chat::Conversations::load(db.clone()).await?;
        let other = chats.scoped(owner);
        let a = Projects::new(db.clone(), chats.sidebar.clone());
        let b = Projects::new(db.scoped(owner), other.sidebar.clone());
        let first = Uuid::new_v4();
        let second = Uuid::new_v4();
        for (id, account) in [(first, db.owner), (second, owner)] {
            sqlx::query("INSERT INTO projects(id,name,env,path,created_at,updated_at,owner_id) VALUES($1,'project','env','/',0,0,$2)")
                .bind(id.to_string()).bind(account.to_string()).execute(&db.pool).await?;
        }
        assert_eq!(a.list().await?.len(), 1);
        let page = a.page(ProjectRequest::try_from(ProjectPageQuery::default()).unwrap()).await?;
        assert_eq!(page.items.len(), 1);
        assert_eq!(page.items[0].id, first);
        assert_eq!(b.list().await?[0].id, second);
        assert!(b.get(first).await?.is_none());
        assert!(b.rename(first, "not mine").await?.is_none());
        assert!(!b.delete(first).await?);
        assert_eq!(a.get(first).await?.unwrap().name, "project");
        assert!(other.create("bad", Some(first)).await.is_err());
        other.create("ok", Some(second)).await?;
        Ok(())
    }

    #[test]
    fn defaults_are_local_to_the_target_host() {
        use serde_json::json;
        let project = Project {
            id: Uuid::new_v4(),
            name: "demo".into(),
            env: "a".into(),
            path: "/root/demo".into(),
            created_at: 0,
            updated_at: 0,
        };
        let mut local = json!({"path":"file"});
        apply_defaults(&project, "file_copy", &mut local);
        assert_eq!(local, json!({"env":"a","path":"/root/demo/file"}));
        let mut other = json!({"env":"b","path":"file"});
        let original = other.clone();
        apply_defaults(&project, "file_copy", &mut other);
        assert_eq!(other, original);
        for (name, mut args) in [
            ("env_exec", json!({"env":"b","cmd":"pwd"})),
            ("env_list", json!({})),
            ("mcp__a__read", json!({"path":"test"})),
            ("runtime_run", json!({"code":"return 1"})),
        ] {
            let original = args.clone();
            apply_defaults(&project, name, &mut args);
            assert_eq!(args, original);
        }
        let mut batch =
            json!({"files":[{"path":"x"},{"env":"b","path":"y"},{"name":"z","text":""},{"id":"old"}]});
        apply_defaults(&project, "file_send", &mut batch);
        assert_eq!(
            batch,
            json!({"files":[{"env":"a","path":"/root/demo/x"},{"env":"b","path":"y"},{"name":"z","text":""},{"id":"old"}]})
        );
        let mut shell = json!({"cmd":"pwd","cwd":"src"});
        apply_defaults(&project, "env_exec", &mut shell);
        assert_eq!(shell, json!({"env":"a","cmd":"pwd","cwd":"/root/demo/src"}));
    }

    #[test]
    fn paths() {
        assert_eq!(normalize_path("/a/b/").unwrap(), "/a/b");
        assert_eq!(normalize_path("/").unwrap(), "/");
        assert_eq!(normalize_path("C:\\Users\\x\\").unwrap(), "C:\\Users\\x");
        assert!(normalize_path("relative").is_err());
        assert!(normalize_path("/a/../b").is_err());
        assert_eq!(join("/a", "AGENTS.md"), "/a/AGENTS.md");
        assert_eq!(join("C:\\p", ".agents/skills"), "C:\\p\\.agents/skills");
    }

    #[test]
    fn nested() {
        assert_eq!(
            nested_candidates("/p", "/p/./src/ui/"),
            vec!["/p/src/AGENTS.md".to_string(), "/p/src/ui/AGENTS.md".to_string()]
        );
        assert_eq!(
            nested_candidates(r"C:\p", r"C:\p\src/ui"),
            [r"C:\p\src\AGENTS.md", r"C:\p\src\ui\AGENTS.md"]
        );
        assert_eq!(nested_candidates("/", "/src"), ["/src/AGENTS.md"]);
        for cwd in ["/p", "/p/.", "/prefix/src", "/other", "/p/src/../../outside"] {
            assert!(nested_candidates("/p", cwd).is_empty());
        }
    }

    #[test]
    fn skill_front_matter() {
        let fm = front_matter("---\nname: deploy\ndescription: \"Ship it\"\n---\nbody");
        assert_eq!(fm.get("name").map(String::as_str), Some("deploy"));
        assert_eq!(fm.get("description").map(String::as_str), Some("Ship it"));
        assert!(front_matter("no front matter").is_empty());
    }
}
