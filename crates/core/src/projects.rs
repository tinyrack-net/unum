//! Projects: a folder in an environment.
//!
//! A project adds context without restricting global tools. It runs commands in
//! the folder by default, and reads the folder's instructions:
//!
//! * `AGENTS.md` at the root (or `CLAUDE.md` when there is none) goes into
//!   the system prompt;
//! * reading a file below a folder with its own `AGENTS.md` adds that file to
//!   the tool output once per conversation turn (nested instructions);
//! * skills in `.agents/skills/<name>/SKILL.md` and `.claude/skills/...` are
//!   listed next to the saved skills. They live in the folder and are read
//!   there; Unum does not copy or store them.

use std::{collections::BTreeMap, sync::Arc};

use anyhow::{Context, Result, anyhow, bail};
use sqlx::Row;
use unum_proto::{
    client::{Project, PutProject},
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
        "env_read_file" | "env_write_file" | "env_list_dir" | "env_status" | "file_copy" => {
            apply_target_defaults(project, args, "path");
        }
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

impl Projects {
    pub fn new(db: Db, sidebar: Arc<Sidebar>) -> Self {
        Self { db, sidebar }
    }

    pub async fn list(&self) -> Result<Vec<Project>> {
        let rows =
            sqlx::query("SELECT id, name, env, path, created_at, updated_at FROM projects ORDER BY name")
                .fetch_all(&self.db.pool)
                .await?;
        rows.iter().map(from_row).collect()
    }

    pub async fn get(&self, id: Uuid) -> Result<Option<Project>> {
        let row =
            sqlx::query("SELECT id, name, env, path, created_at, updated_at FROM projects WHERE id = $1")
                .bind(id.to_string())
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
            "INSERT INTO projects (id, name, env, path, created_at, updated_at) VALUES ($1, $2, $3, $4, $5, $5)",
        )
        .bind(id.to_string())
        .bind(name)
        .bind(&req.env)
        .bind(&path)
        .bind(now)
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
        let result =
            sqlx::query("UPDATE projects SET name = $2, updated_at = $3 WHERE id = $1 AND name <> $2")
                .bind(id.to_string())
                .bind(name)
                .bind(now() as i64)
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
        let notes = sqlx::query("DELETE FROM notes WHERE project_id=$1")
            .bind(id.to_string())
            .execute(&mut *tx)
            .await?
            .rows_affected();
        let n = sqlx::query("DELETE FROM projects WHERE id = $1")
            .bind(id.to_string())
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
    revision: String,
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
    match hub.op(env, &Op::ListDir { path: path.into() }).await {
        Ok(OpResult::Ok { value: OpValue::Dir { entries } }) => {
            entries.into_iter().filter(|e| e.is_dir).map(|e| e.name).collect()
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
    pub async fn load(hub: &Environments, project: &Project) -> Self {
        let mut ctx = ProjectContext::default();
        for file in ["AGENTS.md", "CLAUDE.md"] {
            let path = join(&project.path, file);
            if let Some(text) = read(hub, &project.env, &path).await {
                ctx.instructions = Some((path, text));
                break;
            }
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
                    revision: hex::encode(<sha2::Sha256 as sha2::Digest>::digest(md.as_bytes()))[..16]
                        .to_owned(),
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
             general habits; when you read files below a folder that has its own AGENTS.md, follow it \
             too (tool output shows it).\n",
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
            s += "\nProject skills (in the folder; read SKILL.md with env_read_file before following one, \
                  resolve text references relative to its directory; re-read on revision changes; do not run skill files):\n";
            for k in &self.skills {
                s += &format!(
                    "- {}: {} [revision {}] ({})\n",
                    k.name,
                    k.description,
                    k.revision,
                    join(&k.dir, "SKILL.md")
                );
            }
        }
        s
    }
}

/// Nested instructions: the AGENTS.md files between the project root and
/// `path` (exclusive of the root, which is in the prompt already).
pub fn nested_candidates(project_root: &str, path: &str) -> Vec<String> {
    let sep = if project_root.contains('\\') && !project_root.contains('/') { '\\' } else { '/' };
    let Some(rest) = path.strip_prefix(project_root) else { return Vec::new() };
    let rest = rest.trim_start_matches(['/', '\\']);
    let parts: Vec<&str> = rest.split(['/', '\\']).filter(|p| !p.is_empty()).collect();
    let mut out = Vec::new();
    let mut dir = project_root.trim_end_matches(['/', '\\']).to_string();
    // Every folder above the file (the last part is the file itself).
    for part in parts.iter().take(parts.len().saturating_sub(1)) {
        dir = format!("{dir}{sep}{part}");
        out.push(format!("{dir}{sep}AGENTS.md"));
    }
    out
}

pub async fn nested_instructions(hub: &Environments, project: &Project, path: &str) -> Vec<(String, String)> {
    let mut found = Vec::new();
    for candidate in nested_candidates(&project.path, path) {
        if candidate == path {
            continue;
        }
        if let Some(text) = read(hub, &project.env, &candidate).await {
            found.push((candidate, text));
        }
    }
    found
}

#[cfg(test)]
mod tests {
    use super::*;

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
        for name in ["env_read_file", "env_list_dir", "env_write_file", "file_copy"] {
            let mut local = json!({"path":"file"});
            apply_defaults(&project, name, &mut local);
            assert_eq!(local, json!({"env":"a","path":"/root/demo/file"}));
            let mut other = json!({"env":"b","path":"file"});
            let original = other.clone();
            apply_defaults(&project, name, &mut other);
            assert_eq!(other, original);
        }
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
            nested_candidates("/p", "/p/src/ui/a.rs"),
            vec!["/p/src/AGENTS.md".to_string(), "/p/src/ui/AGENTS.md".to_string()]
        );
        assert!(nested_candidates("/p", "/p/a.rs").is_empty());
        assert!(nested_candidates("/p", "/other/a.rs").is_empty());
    }

    #[test]
    fn skill_front_matter() {
        let fm = front_matter("---\nname: deploy\ndescription: \"Ship it\"\n---\nbody");
        assert_eq!(fm.get("name").map(String::as_str), Some("deploy"));
        assert_eq!(fm.get("description").map(String::as_str), Some("Ship it"));
        assert!(front_matter("no front matter").is_empty());
    }
}
