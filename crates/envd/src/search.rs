//! Pull-based search: one short slice per request. Typing a new query stops
//! the old walk without a background worker or a cancellation round trip.
use anyhow::{Context, Result, ensure};
use std::{
    collections::{HashMap, VecDeque},
    fs,
    path::PathBuf,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use unum_proto::envd::DirectoryPage;
use uuid::Uuid;

#[cfg(windows)]
pub fn hidden_attribute(meta: &fs::Metadata) -> bool {
    use std::os::windows::fs::MetadataExt;
    meta.file_attributes() & windows_sys::Win32::Storage::FileSystem::FILE_ATTRIBUTE_HIDDEN != 0
}
#[cfg(not(windows))]
pub fn hidden_attribute(_: &fs::Metadata) -> bool {
    false
}

#[derive(Default, Clone)]
pub struct Searches(Arc<Mutex<HashMap<Uuid, Walk>>>);
struct Walk {
    pending: VecDeque<PathBuf>,
    current: Option<fs::ReadDir>,
    found: usize,
    visited: usize,
    last: Instant,
    terms: (String, String, bool),
}
impl Searches {
    pub fn page(
        &self,
        root: String,
        query: String,
        hidden: bool,
        cursor: Option<Uuid>,
    ) -> Result<DirectoryPage> {
        ensure!(!query.trim().is_empty() && query.len() <= 4096, "Invalid folder query");
        let query = if cfg!(windows) { query.replace('\\', "/") } else { query };
        let terms = (root, query.to_lowercase(), hidden);
        let mut walk = if let Some(id) = cursor {
            let walk = self.0.lock().unwrap().remove(&id).context("Folder search expired")?;
            ensure!(walk.terms == terms, "Folder search changed");
            walk
        } else {
            let current = Some(fs::read_dir(&terms.0)?);
            Walk { pending: VecDeque::new(), current, found: 0, visited: 0, last: Instant::now(), terms }
        };
        let page = walk.advance();
        if let Some(id) = page.cursor {
            let mut cache = self.0.lock().unwrap();
            if cache.len() >= 8
                && let Some(oldest) = cache.iter().min_by_key(|(_, w)| w.last).map(|(id, _)| *id)
            {
                cache.remove(&oldest);
            }
            walk.last = Instant::now();
            cache.insert(id, walk);
        }
        Ok(page)
    }
}
impl Walk {
    fn advance(&mut self) -> DirectoryPage {
        let mut page = DirectoryPage { paths: vec![], cursor: None, truncated: false };
        let start = Instant::now();
        let (root, query, hidden) = &self.terms;
        loop {
            if self.visited >= 500_000 || self.found >= 200 || self.pending.len() >= 32_768 {
                page.truncated = true;
                break;
            }
            if page.paths.len() >= 32 || start.elapsed() >= Duration::from_millis(80) {
                page.cursor = Some(Uuid::new_v4());
                break;
            }
            let Some(dir) = self.current.as_mut() else {
                let Some(path) = self.pending.pop_front() else { break };
                self.current = fs::read_dir(path).ok();
                continue;
            };
            let Some(entry) = dir.next() else {
                self.current = None;
                continue;
            };
            self.visited += 1;
            let Ok(entry) = entry else { continue };
            if !entry.file_type().is_ok_and(|kind| kind.is_dir()) {
                continue;
            }
            let Ok(name) = entry.file_name().into_string() else { continue };
            if !hidden && name.starts_with('.') {
                continue;
            }
            #[cfg(windows)]
            {
                use std::os::windows::fs::MetadataExt;
                let Ok(meta) = entry.metadata() else { continue };
                if meta.file_attributes()
                    & windows_sys::Win32::Storage::FileSystem::FILE_ATTRIBUTE_REPARSE_POINT
                    != 0
                    || (!hidden && hidden_attribute(&meta))
                {
                    continue;
                }
            }
            let path = entry.path();
            let candidate = if query.contains('/') {
                path.strip_prefix(root)
                    .unwrap_or(&path)
                    .to_string_lossy()
                    .replace(std::path::MAIN_SEPARATOR, "/")
            } else {
                name
            };
            if candidate.to_lowercase().contains(query) {
                page.paths.push(path.to_string_lossy().into_owned());
                self.found += 1;
            }
            self.pending.push_back(path);
        }
        page
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn recursive_search_is_paged_and_prunes_hidden_and_links() {
        let root = std::env::temp_dir().join(Uuid::new_v4().to_string());
        for i in 0..40 {
            fs::create_dir_all(root.join(format!("work/Design{i}"))).unwrap();
        }
        fs::create_dir_all(root.join(".cache/design")).unwrap();
        fs::write(root.join("design.txt"), b"").unwrap();
        #[cfg(unix)]
        std::os::unix::fs::symlink(&root, root.join("loop")).unwrap();
        let searches = Searches::default();
        for (query, hidden, count) in
            [("design", false, 40), ("DESIGN", true, 41), ("work/design1", true, 11)]
        {
            let mut cursor = None;
            let mut paths = vec![];
            loop {
                let page = searches.page(root.display().to_string(), query.into(), hidden, cursor).unwrap();
                assert!(!page.truncated && page.paths.len() <= 32);
                paths.extend(page.paths);
                cursor = page.cursor;
                if cursor.is_none() {
                    break;
                }
            }
            assert_eq!(paths.len(), count);
            assert!(paths.iter().all(|p| std::path::Path::new(p).starts_with(&root)));
        }
        fs::remove_dir_all(root).unwrap();
    }
}
