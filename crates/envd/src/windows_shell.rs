//! Resolve from the daemon's installation environment, never the requested cwd or PATH.
use std::{
    env,
    path::{Path, PathBuf},
    process::Stdio,
    time::Duration,
};
use tokio::{process::Command, sync::OnceCell, time::timeout};

static SHELL: OnceCell<PathBuf> = OnceCell::const_new();

fn legacy() -> PathBuf {
    PathBuf::from(env::var_os("SystemRoot").unwrap_or_else(|| r"C:\Windows".into()))
        .join(r"System32\WindowsPowerShell\v1.0\powershell.exe")
}

fn candidates() -> impl Iterator<Item = PathBuf> {
    let standard = env::var_os("ProgramFiles").map(|p| PathBuf::from(p).join(r"PowerShell\7\pwsh.exe"));
    let paths = env::split_paths(&env::var_os("PATH").unwrap_or_default())
        .filter(|p| p.is_absolute())
        .map(|p| p.join("pwsh.exe"))
        .collect::<Vec<_>>();
    standard.into_iter().chain(paths)
}

fn launch(path: &Path) -> Command {
    let mut c = Command::new(path);
    // CREATE_NO_WINDOW: don't change a shared parent console's code page.
    c.creation_flags(0x08000000).kill_on_drop(true).args([
        "-NoLogo",
        "-NoProfile",
        "-NonInteractive",
        "-Command",
    ]);
    c
}

async fn detect(paths: impl Iterator<Item = PathBuf>) -> PathBuf {
    // Only probe the version. Never replay a user's command after a failure.
    for path in paths.filter(|p| p.is_file()) {
        let mut probe = launch(&path);
        probe
            .arg("if ($PSVersionTable.PSVersion.Major -ge 7) { exit 7 }; exit 1")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        if matches!(timeout(Duration::from_secs(4), probe.status()).await, Ok(Ok(s)) if s.code() == Some(7)) {
            return path;
        }
    }
    legacy()
}

// Windows PowerShell uses Console.InputEncoding's preamble for native pipes,
// even if $OutputEncoding is already UTF-8. Set all three without a BOM.
const INIT: &str = r#"[Console]::InputEncoding = [Console]::OutputEncoding = $OutputEncoding = [Text.UTF8Encoding]::new($false)
if ($PSVersionTable.PSVersion.Major -eq 5) {
    $PSDefaultParameterValues['Get-Content:Encoding']='utf8'
    $PSDefaultParameterValues['Set-Content:Encoding']='utf8'
    $PSDefaultParameterValues['Add-Content:Encoding']='utf8'
    $PSDefaultParameterValues['Out-File:Encoding']='utf8'
}
"#;

fn script(path: &Path, source: &str) -> Command {
    let mut c = launch(path);
    c.arg(format!("{INIT}{source}"));
    c
}

pub(super) async fn command(source: &str) -> Command {
    let path = SHELL.get_or_init(|| detect(candidates())).await;
    script(path, source)
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::AsyncWriteExt;

    #[tokio::test]
    async fn rejects_old_or_missing_pwsh() {
        assert_eq!(detect(std::iter::empty()).await, legacy());
        assert_eq!(detect([legacy()].into_iter()).await, legacy());
    }

    async fn check(path: &Path) {
        let dir = tempfile::tempdir().unwrap();
        let text = "한글 ✅ → 🚀 日本語 café";
        std::fs::write(dir.path().join("input.txt"), text).unwrap();
        let source = r#"$s = '한글 ✅ → 🚀 日本語 café'
[Console]::Error.Write($s)
[Console]::In.ReadToEnd()
Add-Content input.txt $s
Get-Content input.txt
Set-Content output.txt $s
Get-Content output.txt
$s | powershell.exe -NoProfile -NonInteractive -Command '[Console]::OpenStandardInput().CopyTo([Console]::OpenStandardOutput())'
exit 23"#;
        let mut child = script(path, source)
            .current_dir(dir.path())
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        child.stdin.take().unwrap().write_all(text.as_bytes()).await.unwrap();
        let out = child.wait_with_output().await.unwrap();
        assert_eq!(String::from_utf8_lossy(&out.stderr), text);
        assert_eq!(out.status.code(), Some(23));
        assert_eq!(
            String::from_utf8(out.stdout).unwrap().lines().collect::<Vec<_>>(),
            [text.to_owned(), text.repeat(2), text.to_owned(), text.to_owned()]
        );
    }

    #[tokio::test]
    async fn windows_powershell_utf8() {
        check(&legacy()).await;
    }

    #[tokio::test]
    async fn preferred_shell_utf8() {
        let preferred = detect(candidates()).await;
        eprintln!("preferred: {}", preferred.display());
        check(&preferred).await;
    }
}
