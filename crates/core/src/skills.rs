//! Skill storage, validation and zip import/export.

use std::time::{SystemTime, UNIX_EPOCH};

use anyhow::{Context, Result, bail};
use sqlx::Row;
use unum_proto::skills::{PutSkill, Skill, SkillFile, SkillSource, SkillSummary};
use uuid::Uuid;

use crate::db::Db;

/// Limits keep a skill small enough to read into a model's context.
const MAX_BODY: usize = 64 * 1024;
const MAX_FILE: usize = 256 * 1024;
const MAX_FILES: usize = 64;
const MAX_DIRECTORIES: usize = 64;

pub struct Skills {
    db: Db,
}

// Stable IDs outside the v4 space used by user skills. Never persist these.
fn builtins() -> impl Iterator<Item = Skill> {
    [
        (
            1,
            "runtime",
            "Code mode: compose tools, filter data, run or test JavaScript.",
            include_str!("../skills/runtime.md"),
        ),
        (
            2,
            "files",
            "Share files with the user or process text in a runtime.",
            include_str!("../skills/files.md"),
        ),
        (
            3,
            "fetch",
            "Make scoped HTTPS requests with optional Vault authentication.",
            include_str!("../skills/fetch.md"),
        ),
        (
            4,
            "capsule-development",
            "Build, test and edit capsules: interactive apps, automation tools, or both.",
            include_str!("../skills/capsule-development/SKILL.md"),
        ),
        (
            5,
            "skill-development",
            "Create reusable Markdown instructions and reference documents.",
            include_str!("../skills/skill-development.md"),
        ),
    ]
    .into_iter()
    .map(|(id, name, description, body)| {
        let files = if name == "capsule-development" { capsule_references() } else { vec![] };
        Skill {
            summary: SkillSummary {
                id: Uuid::from_u128(id),
                name: name.into(),
                description: description.into(),
                enabled: true,
                source: SkillSource::System,
                files: files.iter().map(|f| f.path.clone()).collect(),
                updated_at: 0,
                revision: format!("system-{id}"),
            },
            metadata: String::new(),
            body: body.into(),
            directories: vec![],
            files,
        }
    })
}

fn capsule_references() -> Vec<SkillFile> {
    macro_rules! reference {
        ($name:literal) => {
            SkillFile {
                path: concat!("references/", $name, ".md").into(),
                content: include_str!(concat!("../skills/capsule-development/references/", $name, ".md"))
                    .into(),
            }
        };
    }
    vec![
        reference!("backend"),
        reference!("debugging"),
        reference!("examples"),
        reference!("frontend"),
        reference!("permissions"),
        reference!("storage"),
        reference!("tools"),
    ]
}
fn now() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0)
}

fn source_str(s: SkillSource) -> &'static str {
    match s {
        SkillSource::System => unreachable!("built-ins are never stored"),
        SkillSource::User => "user",
        SkillSource::Agent => "agent",
    }
}

/// Checks a skill and normalizes file paths. Errors are written for the
/// person (or agent) who sent the skill.
pub fn validate(req: &mut PutSkill) -> Result<()> {
    req.name = req.name.trim().to_string();
    req.description = req.description.trim().to_string();
    let n = &req.name;
    if n.is_empty()
        || n.len() > 64
        || !n.chars().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-')
    {
        bail!("name must be 1-64 lowercase letters, digits or '-'");
    }
    if n.starts_with('-') || n.ends_with('-') {
        bail!("name cannot start or end with '-'");
    }
    if req.description.is_empty() {
        bail!("description is required: say when the skill should be used");
    }
    if req.description.chars().count() > 1024 {
        bail!("description is limited to 1024 characters");
    }
    check_text(&req.body)?;
    check_text(&req.description)?;
    if let Some(meta) = &req.metadata {
        check_text(meta)?;
        if meta.len() > MAX_BODY {
            bail!("metadata too large");
        }
        if !meta.is_empty() {
            let map: serde_yaml_ng::Mapping = serde_yaml_ng::from_str(meta)?;
            if map.contains_key("name") || map.contains_key("description") {
                bail!("reserved metadata key");
            }
        }
    }
    if req.body.len() > MAX_BODY {
        bail!("instructions are limited to {MAX_BODY} bytes");
    }
    if req.files.len() > MAX_FILES {
        bail!("a skill has at most {MAX_FILES} files");
    }
    let mut seen = std::collections::HashSet::new();
    for f in &mut req.files {
        f.path = normalize_path(&f.path)?;
        if f.path.eq_ignore_ascii_case("SKILL.md") {
            bail!("SKILL.md is the instructions; put it in the body, not in files");
        }
        check_text(&f.content)?;
        if !matches!(
            f.path.rsplit_once('.').map(|(_, ext)| ext.to_ascii_lowercase()).as_deref(),
            Some("md" | "markdown" | "txt" | "json" | "yaml" | "yml" | "toml" | "csv" | "xml")
        ) {
            bail!("{}: only supporting text documents are allowed; use capsules for code", f.path);
        }
        if f.content.len() > MAX_FILE {
            bail!("{} is larger than {MAX_FILE} bytes", f.path);
        }
        if !seen.insert(f.path.clone()) {
            bail!("{} appears twice", f.path);
        }
    }
    let directories = req.directories.as_deref_mut().unwrap_or_default();
    if directories.len() > MAX_DIRECTORIES {
        bail!("a skill has at most {MAX_DIRECTORIES} directories");
    }
    let mut folders = std::collections::HashSet::new();
    for dir in directories {
        *dir = normalize_path(dir)?;
        if dir.eq_ignore_ascii_case("SKILL.md") || seen.contains(dir) {
            bail!("directory conflicts with file: {dir}");
        }
        if !folders.insert(dir.clone()) {
            bail!("{dir} appears twice");
        }
    }
    for path in seen.iter().chain(&folders) {
        for (i, _) in path.match_indices('/') {
            if seen.contains(&path[..i]) || path[..i].eq_ignore_ascii_case("SKILL.md") {
                bail!("path conflicts with file: {path}");
            }
        }
    }
    Ok(())
}

fn check_text(text: &str) -> Result<()> {
    if text.chars().any(|ch| ch.is_control() && !matches!(ch, '\n' | '\r' | '\t')) {
        bail!("binary or control characters in text document");
    }
    Ok(())
}

/// Relative, `/`-separated, no `..`, no absolute paths.
pub(crate) fn normalize_path(path: &str) -> Result<String> {
    let parts: Vec<&str> = path.split(['/', '\\']).filter(|p| !p.is_empty() && *p != ".").collect();
    if parts.is_empty()
        || parts.contains(&"..")
        || path.starts_with(['/', '\\'])
        || path.len() > 1024
        || path.chars().any(char::is_control)
        || path.contains(':')
    {
        bail!("invalid file path {path:?}: use a relative path like references/guide.md");
    }
    Ok(parts.join("/"))
}

impl Skills {
    pub fn scoped(&self, owner: Uuid) -> Self {
        Self::new(self.db.scoped(owner))
    }

    pub fn new(db: Db) -> Self {
        Self { db }
    }

    async fn files_of(&self, id: &str) -> Result<(Vec<SkillFile>, Vec<String>)> {
        let rows = sqlx::query(
            "SELECT path, content FROM skill_files WHERE owner_id = $2 AND skill_id = $1 ORDER BY path",
        )
        .bind(id)
        .bind(self.db.owner.to_string())
        .fetch_all(&self.db.pool)
        .await?;
        // Only storage uses a trailing slash: normalized document paths never have one.
        let mut files = Vec::new();
        let mut directories = Vec::new();
        for row in rows {
            let path: String = row.get("path");
            if let Some(dir) = path.strip_suffix('/') {
                directories.push(dir.to_owned());
            } else {
                files.push(SkillFile { path, content: row.get("content") });
            }
        }
        Ok((files, directories))
    }

    fn summary_from(row: &sqlx::any::AnyRow, files: Vec<String>) -> Result<SkillSummary> {
        Ok(SkillSummary {
            id: row.get::<String, _>("id").parse()?,
            name: row.get("name"),
            description: row.get("description"),
            enabled: row.get::<i32, _>("enabled") != 0,
            source: if row.get::<String, _>("source") == "agent" {
                SkillSource::Agent
            } else {
                SkillSource::User
            },
            files,
            revision: row.get("revision"),
            updated_at: row.get::<i64, _>("updated_at") as u64,
        })
    }

    pub async fn summaries(&self) -> Result<Vec<SkillSummary>> {
        let rows = sqlx::query(
            "SELECT id, name, description, enabled, source, updated_at, revision FROM skills WHERE owner_id = $1 ORDER BY name",
        )
        .bind(self.db.owner.to_string())
        .fetch_all(&self.db.pool)
        .await?;
        let mut list = rows.iter().map(|r| Self::summary_from(r, vec![])).collect::<Result<Vec<_>>>()?;
        // Existing user skills with conflicting names remain accessible by ID for renaming.
        let system: Vec<_> = builtins().map(|b| b.summary).collect();
        list.retain(|s| !system.iter().any(|b| b.name == s.name));
        list.extend(system);
        Ok(list)
    }

    pub async fn list(&self) -> Result<Vec<SkillSummary>> {
        let mut list = self.summaries().await?;
        let paths = sqlx::query(
            "SELECT skill_id, path FROM skill_files WHERE owner_id = $1 AND path NOT LIKE '%/' ORDER BY path",
        )
        .bind(self.db.owner.to_string())
        .fetch_all(&self.db.pool)
        .await?;
        for skill in list.iter_mut().filter(|s| s.source != SkillSource::System) {
            let id = skill.id.to_string();
            skill.files = paths
                .iter()
                .filter(|p| p.get::<String, _>("skill_id") == id)
                .map(|p| p.get::<String, _>("path"))
                .collect();
        }
        Ok(list)
    }

    async fn find(&self, column: &'static str, value: &str) -> Result<Option<Skill>> {
        let sql = match column {
            "id" => {
                "SELECT id, name, description, body, enabled, source, updated_at, revision, metadata FROM skills WHERE owner_id = $2 AND id = $1"
            }
            _ => {
                "SELECT id, name, description, body, enabled, source, updated_at, revision, metadata FROM skills WHERE owner_id = $2 AND name = $1"
            }
        };
        let Some(row) = sqlx::query(sql)
            .bind(value)
            .bind(self.db.owner.to_string())
            .fetch_optional(&self.db.pool)
            .await?
        else {
            return Ok(None);
        };
        let id: String = row.get("id");
        let (files, directories) = self.files_of(&id).await?;
        let summary = Self::summary_from(&row, files.iter().map(|f| f.path.clone()).collect())?;
        Ok(Some(Skill { summary, metadata: row.get("metadata"), body: row.get("body"), files, directories }))
    }

    pub async fn get(&self, id: Uuid) -> Result<Option<Skill>> {
        if let Some(s) = builtins().find(|s| s.summary.id == id) {
            return Ok(Some(s));
        }
        self.find("id", &id.to_string()).await
    }

    pub async fn by_name(&self, name: &str) -> Result<Option<Skill>> {
        if let Some(s) = builtins().find(|s| s.summary.name == name) {
            return Ok(Some(s));
        }
        self.find("name", name).await
    }

    /// Creates a skill, or replaces the one with `id`.
    pub async fn put(&self, id: Option<Uuid>, mut req: PutSkill, source: SkillSource) -> Result<Skill> {
        let mut tx = self.db.pool.begin().await?;
        if let Some(id) = id.filter(|_| req.directories.is_none()) {
            let rows = sqlx::query(
                "SELECT path FROM skill_files WHERE owner_id = $2 AND skill_id = $1 AND path LIKE '%/'",
            )
            .bind(id.to_string())
            .bind(self.db.owner.to_string())
            .fetch_all(&mut *tx)
            .await?;
            req.directories = Some(
                rows.iter()
                    .map(|row| row.get::<String, _>("path").trim_end_matches('/').to_owned())
                    .collect(),
            );
        }
        validate(&mut req)?;
        if source == SkillSource::System
            || builtins().any(|s| Some(s.summary.id) == id || s.summary.name == req.name)
        {
            bail!("system skills are read-only")
        }
        let now = now();
        let revision = Uuid::new_v4().to_string();
        let taken = sqlx::query("SELECT id FROM skills WHERE owner_id = $2 AND name = $1")
            .bind(&req.name)
            .bind(self.db.owner.to_string())
            .fetch_optional(&mut *tx)
            .await?
            .map(|r| r.get::<String, _>("id"));
        let id = match id {
            Some(id) => {
                if taken.as_deref().is_some_and(|t| t != id.to_string()) {
                    bail!("another skill is already named {}", req.name);
                }
                let n = sqlx::query(
                    "UPDATE skills SET name = $2, description = $3, body = $4, enabled = $5, updated_at = $6, revision=$7, metadata=COALESCE($8,metadata) \
                     WHERE owner_id = $10 AND id = $1 AND revision=$9",
                )
                .bind(id.to_string())
                .bind(&req.name)
                .bind(&req.description)
                .bind(&req.body)
                .bind(req.enabled as i32)
                .bind(now).bind(&revision).bind(req.metadata.as_deref()).bind(req.revision.as_deref().context("read skill revision before updating")?)
                .bind(self.db.owner.to_string())
                .execute(&mut *tx)
                .await?
                .rows_affected();
                if n == 0 {
                    bail!("skill changed or removed; read again before editing");
                }
                id
            }
            None => {
                if taken.is_some() {
                    bail!("a skill named {} already exists", req.name);
                }
                let id = Uuid::new_v4();
                sqlx::query(
                    "INSERT INTO skills (id, name, description, body, enabled, source, created_at, updated_at, revision, metadata, owner_id) \
                     VALUES ($1, $2, $3, $4, $5, $6, $7, $7, $8, $9, $10)",
                )
                .bind(id.to_string())
                .bind(&req.name)
                .bind(&req.description)
                .bind(&req.body)
                .bind(req.enabled as i32)
                .bind(source_str(source))
                .bind(now).bind(&revision).bind(req.metadata.as_deref().unwrap_or_default())
                .bind(self.db.owner.to_string())
                .execute(&mut *tx)
                .await?;
                id
            }
        };
        sqlx::query("DELETE FROM skill_files WHERE owner_id = $2 AND skill_id = $1")
            .bind(id.to_string())
            .bind(self.db.owner.to_string())
            .execute(&mut *tx)
            .await?;
        let documents = req.files.iter().map(|f| (f.path.clone(), f.content.as_str()));
        let markers = req.directories.into_iter().flatten().map(|dir| (format!("{dir}/"), ""));
        for (path, content) in documents.chain(markers) {
            sqlx::query(
                "INSERT INTO skill_files (skill_id, path, content, owner_id) VALUES ($1, $2, $3, $4)",
            )
            .bind(id.to_string())
            .bind(path)
            .bind(content)
            .bind(self.db.owner.to_string())
            .execute(&mut *tx)
            .await?;
        }
        tx.commit().await?;
        self.db.changed("skills");
        self.get(id).await?.context("skill vanished")
    }

    pub async fn set_enabled(&self, id: Uuid, enabled: bool) -> Result<bool> {
        if builtins().any(|s| s.summary.id == id) {
            return Ok(false);
        }
        let n = sqlx::query(
            "UPDATE skills SET enabled = $2, updated_at = $3, revision=$4 WHERE owner_id = $5 AND id = $1",
        )
        .bind(id.to_string())
        .bind(enabled as i32)
        .bind(now())
        .bind(Uuid::new_v4().to_string())
        .bind(self.db.owner.to_string())
        .execute(&self.db.pool)
        .await?
        .rows_affected();
        if n > 0 {
            self.db.changed("skills");
        }
        Ok(n > 0)
    }

    pub async fn delete(&self, id: Uuid, revision: Option<&str>) -> Result<bool> {
        if builtins().any(|s| s.summary.id == id) {
            return Ok(false);
        }
        let mut tx = self.db.pool.begin().await?;
        let n = sqlx::query(
            "DELETE FROM skills WHERE owner_id = $3 AND id=$1 AND revision=COALESCE($2,revision)",
        )
        .bind(id.to_string())
        .bind(revision)
        .bind(self.db.owner.to_string())
        .execute(&mut *tx)
        .await?
        .rows_affected();
        if n > 0 {
            sqlx::query("DELETE FROM skill_files WHERE owner_id = $2 AND skill_id=$1")
                .bind(id.to_string())
                .bind(self.db.owner.to_string())
                .execute(&mut *tx)
                .await?;
        }
        tx.commit().await?;
        if n > 0 {
            self.db.changed("skills");
        }
        Ok(n > 0)
    }
}

/// SKILL.md with YAML-style front matter, the format other agents use.
pub fn to_skill_md(skill: &Skill) -> String {
    let mut map: serde_yaml_ng::Mapping = serde_yaml_ng::from_str(&skill.metadata).unwrap_or_default();
    map.insert("name".into(), skill.summary.name.clone().into());
    map.insert("description".into(), skill.summary.description.clone().into());
    format!("---\n{}---\n\n{}", serde_yaml_ng::to_string(&map).expect("validated skill metadata"), skill.body)
}

pub fn parse_skill_md(text: &str) -> Result<(String, String, String, String)> {
    let text = text.trim_start_matches('\u{feff}');
    let mut lines = text.split_inclusive('\n');
    if lines.next().map(str::trim_end) != Some("---") {
        bail!("SKILL.md must start with ---");
    }
    let mut front = String::new();
    loop {
        let line = lines.next().context("unclosed front matter")?;
        if line.trim_end() == "---" {
            break;
        }
        front.push_str(line);
    }
    let mut map: serde_yaml_ng::Mapping = serde_yaml_ng::from_str(&front)?;
    let mut take = |key: &str| {
        map.remove(key)
            .and_then(|v| v.as_str().map(String::from))
            .with_context(|| format!("missing text field: {key}"))
    };
    let name = take("name")?;
    let description = take("description")?;
    let body = lines.collect::<String>();
    let body = body.strip_prefix("\r\n").or_else(|| body.strip_prefix('\n')).unwrap_or(&body);
    Ok((name, description, body.into(), serde_yaml_ng::to_string(&map)?))
}

/// A zip with `SKILL.md` and the files, rooted at the skill name.
pub fn export_zip(skill: &Skill) -> Result<Vec<u8>> {
    use std::io::Write;
    let mut out = std::io::Cursor::new(Vec::new());
    {
        let mut zip = zip::ZipWriter::new(&mut out);
        let opts =
            zip::write::SimpleFileOptions::default().compression_method(zip::CompressionMethod::Deflated);
        let root = &skill.summary.name;
        zip.start_file(format!("{root}/SKILL.md"), opts)?;
        zip.write_all(to_skill_md(skill).as_bytes())?;
        for dir in &skill.directories {
            zip.add_directory(format!("{root}/{dir}/"), opts)?;
        }
        for f in &skill.files {
            zip.start_file(format!("{root}/{}", f.path), opts)?;
            zip.write_all(f.content.as_bytes())?;
        }
        zip.finish()?;
    }
    Ok(out.into_inner())
}

/// Reads a skill zip: `SKILL.md` at the root or in one top-level folder,
/// every other text file as an attached file. Binary files are refused.
pub fn import_zip(bytes: &[u8]) -> Result<PutSkill> {
    use std::io::Read;
    let mut zip = zip::ZipArchive::new(std::io::Cursor::new(bytes)).context("not a zip file")?;
    let mut entries = Vec::new();
    let mut folders = Vec::new();
    for i in 0..zip.len() {
        let f = zip.by_index(i)?;
        let name = f.name().context("unreadable file name in the zip")?.to_string();
        if f.is_dir() {
            // Allow one additional entry for the skill root itself.
            if folders.len() > MAX_DIRECTORIES || f.size() != 0 {
                bail!("too many directories or nonempty directory entry");
            }
            folders.push(name);
            continue;
        }
        if f.size() as usize > MAX_FILE.max(MAX_BODY) {
            bail!("{name} is too large");
        }
        let mut buf = Vec::new();
        if entries.len() > MAX_FILES {
            bail!("too many files");
        }
        f.take(MAX_FILE as u64 + 1).read_to_end(&mut buf)?;
        if buf.len() > MAX_FILE {
            bail!("file too large");
        }
        entries.push((name, buf));
    }
    let skill_md = entries
        .iter()
        .filter(|(n, _)| n.rsplit('/').next() == Some("SKILL.md"))
        .min_by_key(|(n, _)| n.matches('/').count())
        .context("the zip has no SKILL.md")?;
    let prefix = skill_md.0.strip_suffix("SKILL.md").unwrap_or("").to_string();
    normalize_path(&skill_md.0)?;
    let mut directories = Vec::new();
    for folder in folders {
        let rel = folder.strip_prefix(&prefix).context("directory outside skill directory")?;
        if !rel.is_empty() {
            directories.push(rel.strip_suffix(['/', '\\']).unwrap_or(rel).to_owned());
        }
    }
    let text = String::from_utf8(skill_md.1.clone()).context("SKILL.md is not UTF-8 text")?;
    let (name, description, body, metadata) = parse_skill_md(&text)?;
    let mut files = Vec::new();
    for (n, data) in &entries {
        let rel = n.strip_prefix(&prefix).context("file outside skill directory")?;
        if rel == "SKILL.md" {
            continue;
        }
        let content = String::from_utf8(data.clone()).with_context(|| format!("{rel} is not a text file"))?;
        files.push(SkillFile { path: rel.to_string(), content });
    }
    let mut req = PutSkill {
        name,
        description,
        body,
        enabled: true,
        files,
        directories: Some(directories),
        metadata: Some(metadata),
        revision: None,
    };
    validate(&mut req)?;
    Ok(req)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn req(name: &str) -> PutSkill {
        PutSkill {
            revision: None,
            metadata: None,
            directories: None,
            name: name.into(),
            description: "d".into(),
            body: "b".into(),
            enabled: true,
            files: vec![],
        }
    }

    #[tokio::test]
    async fn same_name_and_files_are_private_to_each_owner() -> Result<()> {
        let a = Skills::new(Db::connect(&unum_test_db::fresh().await?).await?);
        let b = a.scoped(Uuid::new_v4());
        sqlx::query("INSERT INTO accounts(id,email,display_name,role,status) VALUES($1,'b@example.org','B','user','active')")
            .bind(b.db.owner.to_string()).execute(&b.db.pool).await?;
        let mut input = req("guide");
        input.files.push(SkillFile { path: "a.md".into(), content: "private".into() });
        let first = a.put(None, input, SkillSource::User).await?;
        let id = first.summary.id;
        assert!(b.get(id).await?.is_none());
        assert!(b.by_name("guide").await?.is_none());
        assert!(b.files_of(&id.to_string()).await?.0.is_empty());
        assert!(!b.set_enabled(id, false).await?);
        assert!(!b.delete(id, None).await?);
        let second = b.put(None, req("guide"), SkillSource::User).await?;
        assert_eq!(b.by_name("guide").await?.unwrap().summary.id, second.summary.id);
        assert_eq!(a.by_name("guide").await?.unwrap().summary.id, id);
        Ok(())
    }

    #[tokio::test]
    async fn document_edits_preserve_siblings_and_reject_stale_revisions() -> Result<()> {
        use crate::skill_tools::Permissions;
        use serde_json::json;
        use unum_proto::skills::SkillAccess::ReadWrite;
        let skills = Skills::new(crate::db::Db::connect(&unum_test_db::fresh().await?).await?);
        let chats = crate::chat::Conversations::load(skills.db.clone()).await?;
        let (_, mut events) = chats.sidebar.subscribe(false).await?;
        let mut input = req("guide");
        input.files.push(SkillFile { path: "refs/a.md".into(), content: "old".into() });
        input.metadata = Some("version: 3".into());
        input.directories = Some(vec!["refs/empty".into()]);
        let original = skills.put(None, input, SkillSource::User).await?;
        let policy = crate::policy::Policy::default();
        let permissions = Permissions::new(&policy, ReadWrite);
        let args = json!({"name":"guide","revision":original.summary.revision,"body":"updated"});
        permissions.call(&skills, "skill_write", &args).await?;
        assert!(permissions.call(&skills, "skill_write", &args).await.is_err());
        let get = || async { skills.by_name("guide").await.unwrap().unwrap() };
        let mut args = json!({"name":"guide","file":"refs/a.md","revision":get().await.summary.revision,"old_text":"old","new_text":"new"});
        permissions.call(&skills, "skill_edit", &args).await?;
        args["revision"] = json!(get().await.summary.revision);
        args["to"] = json!("nested/refs/b.md");
        permissions.call(&skills, "skill_move", &args).await?;
        let saved = get().await;
        assert_eq!(saved.files[0].content, "new");
        assert_eq!(saved.body, "updated");
        assert_eq!(saved.metadata, "version: 3");
        let args = json!({"name":"guide","file":"nested/refs/b.md","revision":saved.summary.revision});
        permissions.call(&skills, "skill_delete", &args).await?;
        let saved = get().await;
        assert!(saved.files.is_empty());
        assert_eq!(saved.directories, ["refs/empty"]);
        let args = json!({"name":"guide"});
        for tool in ["skill_tree", "skill_read"] {
            assert!(!permissions.call(&skills, tool, &args).await?.contains("refs/empty"));
        }
        let args = json!({"name":"guide", "file":"refs/empty/"});
        assert!(permissions.call(&skills, "skill_read", &args).await.is_err());
        for version in 1..=5 {
            assert!(
                matches!(events.try_recv()?, unum_proto::client::ActivityEvent::ResourcesChanged {resources} if resources.collections["skills"] == version)
            );
        }
        assert!(events.is_empty());
        Ok(())
    }

    #[tokio::test]
    async fn directories_are_explicit_and_preserved_on_legacy_updates() -> Result<()> {
        use serde_json::json;
        let skills = Skills::new(crate::db::Db::connect(&unum_test_db::fresh().await?).await?);
        let mut input = req("guide");
        input.directories = Some(vec!["./refs\\empty/".into()]);
        input.files.push(SkillFile { path: "refs/a.md".into(), content: String::new() });
        let saved = skills.put(None, input, SkillSource::User).await?;
        let id = saved.summary.id;
        let read = skills.get(id).await?.unwrap();
        assert_eq!(read.directories, ["refs/empty"]);
        assert_eq!(read.files.len(), 1);
        assert_eq!(read.summary.files, ["refs/a.md"]);
        let summary = skills.list().await?.into_iter().find(|s| s.id == id).unwrap();
        assert_eq!(summary.files, ["refs/a.md"]);
        let mut legacy: PutSkill = serde_json::from_value(json!({
            "name":"guide", "description":"changed", "body":"new", "revision":summary.revision
        }))?;
        let updated = skills.put(Some(id), legacy.clone(), SkillSource::User).await?;
        assert_eq!(updated.directories, ["refs/empty"]);
        assert!(updated.files.is_empty());
        legacy.revision = Some(updated.summary.revision);
        legacy.directories = Some(vec![]);
        let cleared = skills.put(Some(id), legacy, SkillSource::User).await?;
        assert!(cleared.directories.is_empty());
        Ok(())
    }

    #[test]
    fn validates_directory_paths_and_collisions() {
        let mut input = req("guide");
        input.files.push(SkillFile { path: "refs/a.md".into(), content: String::new() });
        for bad in [
            "",
            "../escape",
            "/root",
            "C:\\x",
            "skill.md",
            "SKILL.md/x",
            "refs/a.md",
            "refs/a.md/x",
            "./refs/",
        ] {
            input.directories = Some(vec!["refs".into(), bad.into()]);
            assert!(validate(&mut input).is_err(), "{bad}");
        }
        input.directories = Some((0..=MAX_DIRECTORIES).map(|n| n.to_string()).collect());
        assert!(validate(&mut input).is_err());
        input.directories.as_mut().unwrap().pop();
        assert!(validate(&mut input).is_ok());
    }

    #[test]
    fn rejects_non_documents() {
        for (path, content) in
            [("asset.bin", "abc"), ("refs/a.md", "a\0b"), ("run.js", "hello"), ("SKILL.md/sub.md", "x")]
        {
            let mut input = req("guide");
            input.files.push(SkillFile { path: path.into(), content: content.into() });
            assert!(validate(&mut input).is_err());
        }
    }

    #[test]
    fn validates_names() {
        assert!(validate(&mut req("pdf-report")).is_ok());
        assert!(validate(&mut req("PDF")).is_err());
        assert!(validate(&mut req("-x")).is_err());
        assert!(validate(&mut req("a b")).is_err());
    }

    #[test]
    fn rejects_escaping_paths() {
        for bad in ["../x", "/etc/passwd", "a/../../b", "C:\\x", ""] {
            assert!(normalize_path(bad).is_err(), "{bad}");
        }
        assert_eq!(normalize_path("./scripts//run.py").unwrap(), "scripts/run.py");
        assert_eq!(normalize_path("scripts\\run.py").unwrap(), "scripts/run.py");
    }

    #[test]
    fn zip_round_trips() {
        let skill = Skill {
            summary: SkillSummary {
                id: Uuid::nil(),
                name: "pdf-report".into(),
                description: "Make PDF reports".into(),
                enabled: true,
                source: SkillSource::User,
                files: vec![],
                updated_at: 0,
                revision: String::new(),
            },
            metadata: "custom: [a, b]".into(),
            body: "# Steps".into(),
            directories: vec!["references".into(), "references/empty".into()],
            files: vec![SkillFile { path: "references/nested/run.md".into(), content: "print(1)".into() }],
        };
        let back = import_zip(&export_zip(&skill).unwrap()).unwrap();
        assert_eq!(back.name, "pdf-report");
        assert_eq!(back.description, "Make PDF reports");
        assert_eq!(back.body.trim(), "# Steps");
        assert_eq!(back.directories.unwrap(), ["references", "references/empty"]);
        assert_eq!(back.files.len(), 1);
        assert_eq!(back.files[0].path, "references/nested/run.md");
        assert!(back.metadata.unwrap().contains("custom:"));
    }

    #[test]
    fn skill_md_round_trips() {
        let md = "---\nname: pdf-report\ndescription: \"Make PDF reports\"\n---\n\n# Steps\n1. go\n";
        let (n, d, b, _) = parse_skill_md(md).unwrap();
        assert_eq!((n.as_str(), d.as_str()), ("pdf-report", "Make PDF reports"));
        assert!(b.starts_with("# Steps"));
        assert!(parse_skill_md("# no front matter").is_err());
    }
}
