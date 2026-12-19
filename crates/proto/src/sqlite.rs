//! SQLite database URLs for local files, portable across Windows and Unix.
//!
//! `format!("sqlite://{}", path.display())` is not a URL on Windows: in
//! `sqlite://C:\data\core.db` the drive letter becomes a host and `\data` a
//! port, so connecting fails with "invalid port number". Build URLs with
//! [`url`] and read the file back with [`path`] instead.

use std::path::{Path, PathBuf};

/// Characters that end or change the meaning of the database part of a
/// SQLite URL, plus everything outside printable ASCII.
fn escaped(c: char) -> bool {
    !c.is_ascii_graphic() || matches!(c, '%' | '?' | '#')
}

fn encode(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for c in s.chars() {
        if escaped(c) {
            let mut buf = [0; 4];
            for b in c.encode_utf8(&mut buf).bytes() {
                out.push_str(&format!("%{b:02X}"));
            }
        } else {
            out.push(c);
        }
    }
    out
}

fn decode(s: &str) -> Option<String> {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            let hex = std::str::from_utf8(bytes.get(i + 1..i + 3)?).ok()?;
            out.push(u8::from_str_radix(hex, 16).ok()?);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8(out).ok()
}

/// A URL that opens (and with `?mode=rwc`, creates) the SQLite file at `path`.
///
/// Absolute Unix paths keep their form (`sqlite:///data/core.db`). Windows
/// paths use forward slashes after a leading slash
/// (`sqlite:///C:/data/core.db`), which both URL parsing and SQLite accept.
pub fn url(path: &Path) -> String {
    let text = path.to_string_lossy();
    let mut path = text.replace('\\', "/");
    if !path.starts_with('/') {
        path.insert(0, '/');
    }
    format!("sqlite://{}", encode(&path))
}

/// The file a SQLite URL opens, for creating its directory before connecting.
/// `None` for in-memory databases and non-SQLite URLs.
pub fn path(url: &str) -> Option<PathBuf> {
    let rest = url.strip_prefix("sqlite://").or_else(|| url.strip_prefix("sqlite:"))?;
    let file = decode(rest.split('?').next().unwrap_or(rest))?;
    if file.is_empty() || file == ":memory:" {
        return None;
    }
    // `/C:/data` is the drive path `C:/data`.
    let bytes = file.as_bytes();
    let drive = bytes.len() >= 3 && bytes[0] == b'/' && bytes[1].is_ascii_alphabetic() && bytes[2] == b':';
    Some(PathBuf::from(if drive { &file[1..] } else { &file[..] }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unix_paths_keep_their_form() {
        assert_eq!(url(Path::new("/data/core.db")), "sqlite:///data/core.db");
        assert_eq!(path("sqlite:///data/core.db?mode=rwc"), Some(PathBuf::from("/data/core.db")));
    }

    #[test]
    fn windows_drive_paths_have_no_port() {
        let u = url(Path::new(r"C:\Users\me\AppData\Roaming\unum\server\hub.db"));
        assert_eq!(u, "sqlite:///C:/Users/me/AppData/Roaming/unum/server/hub.db");
        // The form SQLx's Any driver accepts; the old one failed here.
        let parsed = u.split("://").nth(1).unwrap();
        assert!(!parsed.starts_with("C:"));
        assert_eq!(path(&u), Some(PathBuf::from("C:/Users/me/AppData/Roaming/unum/server/hub.db")));
    }

    #[test]
    fn special_characters_round_trip() {
        let p = Path::new("/home/user name/100%/a?b#c/데이터.db");
        let u = url(p);
        assert!(!u.contains(' ') && !u.contains('?') && !u.contains('#'));
        assert_eq!(path(&format!("{u}?mode=rwc")), Some(p.to_path_buf()));
    }

    #[test]
    fn memory_and_other_backends_have_no_file() {
        assert_eq!(path("sqlite::memory:"), None);
        assert_eq!(path("postgres://unum@db/unum"), None);
    }
}
