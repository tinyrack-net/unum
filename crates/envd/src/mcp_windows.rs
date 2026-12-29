//! Native Windows stdio only. Never retry via another PATH entry, link target or shell.
use std::{io, path::Path};

const BLOCKED: &str = "MCP_UNTRUSTED_MOUNT_POINT: Windows 448 (ERROR_UNTRUSTED_MOUNT_POINT). Windows blocked an untrusted mount point or link. Ask your administrator to review the installation and working folder.";
const CWD: &str = "MCP_CWD_INVALID: Working folder not found, inaccessible or not a directory.";
const COMMAND: &str =
    "MCP_COMMAND_NOT_FOUND: Command not found at the specified path. Check the executable path.";
const PATH: &str =
    "MCP_PATH_NOT_FOUND: Command not found on PATH. Check the installation and this environment's PATH.";

// Windows Copy as path includes double quotes. Accept a single absolute path,
// not a command line. Never change the arguments or expand variables.
fn unquote(value: &str) -> &str {
    value
        .strip_prefix('"')
        .and_then(|s| s.strip_suffix('"'))
        .filter(|s| !s.contains('"') && Path::new(s).is_absolute())
        .unwrap_or(value)
}

pub(super) fn program(value: &str) -> &str {
    let path = unquote(value);
    if Path::new(path).extension().is_some_and(|ext| ext.eq_ignore_ascii_case("exe")) { path } else { value }
}

pub(super) async fn folder(value: &str) -> anyhow::Result<&str> {
    let path = unquote(value);
    match tokio::fs::metadata(path).await {
        Ok(meta) if meta.is_dir() => Ok(path),
        Err(e) if e.raw_os_error() == Some(448) => anyhow::bail!("MCP_CWD_INVALID: {BLOCKED}"),
        _ => anyhow::bail!(CWD),
    }
}

pub(super) fn launch_error(program: &str, error: anyhow::Error) -> anyhow::Error {
    let Some(io) = error.chain().find_map(|e| e.downcast_ref::<io::Error>()) else {
        return error;
    };
    match io.raw_os_error() {
        Some(448) => anyhow::anyhow!(BLOCKED),
        Some(267) => anyhow::anyhow!(CWD), // ERROR_DIRECTORY
        _ if io.kind() == io::ErrorKind::NotFound => {
            if program.contains(['/', '\\', ':']) {
                anyhow::anyhow!(COMMAND)
            } else {
                anyhow::anyhow!(PATH)
            }
        }
        _ => error,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn probe_reports_missing_executable_or_folder_without_disclosing_inputs() {
        let dir = tempfile::tempdir().unwrap();
        let missing = dir.path().join("private.exe");
        for (cwd, expected) in [(dir.path(), COMMAND), (missing.as_path(), CWD)] {
            let raw = serde_json::json!({"command": missing, "cwd": cwd, "args": ["private"]});
            let server = super::super::parse("test", &raw, None).unwrap();
            let err = super::super::probe("test", &server, None).await.err().unwrap();
            assert_eq!(err, expected);
        }
    }

    #[test]
    fn only_unquote_absolute_executables() {
        assert_eq!(program(r#""C:\Program Files\tool.EXE""#), r"C:\Program Files\tool.EXE");
        for literal in [r#""tool.exe""#, r#""C:\tool.cmd""#, r#""C:\a.exe" "b.exe""#, "npx", "uvx"] {
            assert_eq!(program(literal), literal);
        }
    }

    #[test]
    fn launch_diagnostics_are_distinct_and_redacted() {
        for (name, code, expected) in [
            ("uvx", 448, BLOCKED),
            (r"C:\private\tool.exe", 448, BLOCKED),
            (r".\private.exe", 2, COMMAND),
            ("C:/private/tool.exe", 3, COMMAND),
            ("private", 2, PATH),
            ("private", 267, CWD),
        ] {
            let err = anyhow::Error::new(io::Error::from_raw_os_error(code)).context("private");
            assert_eq!(super::super::explain(&launch_error(name, err)), expected);
        }
        let denied = launch_error("uvx", io::Error::from_raw_os_error(5).into());
        assert_eq!(super::super::explain(&denied), "Permission denied");
    }

    #[tokio::test]
    async fn working_folder_must_be_a_directory() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().to_str().unwrap();
        assert_eq!(folder(&format!(r#""{path}""#)).await.unwrap(), path);
        let file = dir.path().join("not-a-folder");
        let name = file.to_str().unwrap();
        assert_eq!(folder(name).await.unwrap_err().to_string(), CWD);
        std::fs::write(&file, []).unwrap();
        assert_eq!(folder(name).await.unwrap_err().to_string(), CWD);
    }
}
