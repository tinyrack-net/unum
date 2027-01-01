#![cfg_attr(not(test), windows_subsystem = "windows")]
//! Compiled with rustc (no cargo dependencies). Only a clean exit of the
//! original process, with the ready marker still present, authorizes install.
use std::{
    env, fs,
    io::{self, Write},
    os::windows::fs::{MetadataExt, OpenOptionsExt},
    path::{Component, Path, PathBuf},
    process::{Child, Command},
    thread::sleep,
    time::{Duration, Instant},
};

#[link(name = "kernel32")]
unsafe extern "system" {
    fn OpenProcess(access: u32, inherit: i32, pid: u32) -> isize;
    fn WaitForSingleObject(handle: isize, ms: u32) -> u32;
    fn GetExitCodeProcess(handle: isize, code: *mut u32) -> i32;
    fn CloseHandle(handle: isize) -> i32;
}
struct Parent(isize);
impl Drop for Parent {
    fn drop(&mut self) {
        unsafe {
            CloseHandle(self.0);
        }
    }
}
impl Parent {
    fn open(pid: u32) -> io::Result<Self> {
        // SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION. No terminate rights.
        let handle = unsafe { OpenProcess(0x101000, 0, pid) };
        if handle == 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(Self(handle))
    }
    fn stopped(&self, marker: &Path) -> bool {
        let start = Instant::now();
        while marker.is_file() && start.elapsed() < Duration::from_secs(120) {
            match unsafe { WaitForSingleObject(self.0, 200) } {
                0 => {
                    let mut code = 1;
                    return unsafe { GetExitCodeProcess(self.0, &mut code) != 0 }
                        && code == 0
                        && marker.is_file();
                }
                258 => continue,
                _ => break,
            }
        }
        false
    }
}
fn check(ok: bool) -> io::Result<()> {
    if ok { Ok(()) } else { Err(io::Error::other("invalid update state")) }
}
fn plain(p: &Path) -> io::Result<()> {
    check(fs::symlink_metadata(p)?.file_attributes() & 0x400 == 0)
}
fn owned(root: &Path) -> io::Result<Vec<PathBuf>> {
    let list = root.join("unum-files.txt");
    plain(&list)?;
    let mut files = vec![PathBuf::from("unum-files.txt"), PathBuf::from("distribution.ini")];
    for name in fs::read_to_string(list)?.lines() {
        let path = Path::new(name);
        check(
            !name.is_empty()
                && !name.contains(':')
                && path.components().all(|c| matches!(c, Component::Normal(_))),
        )?;
        files.push(path.to_owned());
    }
    check(files.iter().any(|p| p == Path::new("unum.exe")))?;
    for name in &files {
        let mut current = root.to_owned();
        for part in name.components() {
            current.push(part);
            plain(&current)?;
        }
        check(current.is_file())?;
    }
    Ok(files)
}
fn copy_files(src: &Path, dst: &Path, files: &[PathBuf]) -> io::Result<()> {
    for name in files {
        let dest = dst.join(name);
        fs::create_dir_all(dest.parent().unwrap())?;
        fs::copy(src.join(name), dest)?;
    }
    Ok(())
}
fn portable(root: &Path, next: &Path) -> io::Result<()> {
    plain(next)?;
    check(
        root.join("portable.txt").is_file()
            && next.join("portable.txt").is_file()
            && next.join("unum-updater.exe").is_file(),
    )?;
    for item in fs::read_dir(root)? {
        let item = item?;
        plain(&item.path())?;
        check(next.join(item.file_name()).exists())?;
    }
    Ok(())
}
fn retry(mut action: impl FnMut() -> io::Result<()>) -> io::Result<()> {
    let start = Instant::now();
    loop {
        match action() {
            Err(e)
                if matches!(e.raw_os_error(), Some(5 | 32 | 33))
                    && start.elapsed() < Duration::from_secs(10) =>
            {
                sleep(Duration::from_millis(200))
            }
            r => return r,
        }
    }
}
struct Update {
    root: PathBuf,
    stage: PathBuf,
    state: PathBuf,
    version: String,
    hidden: bool,
    setup: Option<PathBuf>,
}
impl Update {
    fn log(&self, step: &str, code: Option<i32>) {
        if let Ok(mut file) =
            fs::OpenOptions::new().create(true).append(true).open(self.state.join("update.log"))
        {
            let _ = writeln!(
                file,
                "{:?} {} {} {step} {code:?}",
                std::time::SystemTime::now(),
                self.version,
                if self.setup.is_some() { "setup" } else { "portable" }
            );
        }
    }
    fn launch(&self, confirm: bool) -> io::Result<Child> {
        let mut cmd = Command::new(self.root.join("unum.exe"));
        cmd.current_dir(&self.root).env_remove("UNUM_CONFIRM_UPDATE");
        if self.hidden {
            cmd.arg("--hidden");
        }
        if confirm {
            cmd.env("UNUM_CONFIRM_UPDATE", self.stage.file_name().unwrap());
        }
        cmd.spawn()
    }
    fn fail(&self, stage: &str, relaunch: bool) {
        self.log(stage, None);
        let _ = fs::write(self.state.join("failure"), stage);
        if relaunch && self.launch(false).is_err() {
            self.log("relaunch failed", None);
        }
    }
    fn install(&self, files: &[PathBuf]) -> io::Result<()> {
        let backup = self.stage.join("original");
        let next = self.stage.join("next");
        if let Some(setup) = &self.setup {
            // A lingering desktop or envd process must release the installed binaries first.
            retry(|| {
                for p in files {
                    if matches!(p.extension().and_then(|s| s.to_str()), Some("exe" | "dll" | "so")) {
                        fs::OpenOptions::new().read(true).share_mode(0).open(self.root.join(p))?;
                    }
                }
                Ok(())
            })?;
            copy_files(&self.root, &backup, files)?;
            fs::write(self.stage.join("snapshot"), [])?;
            let mut dir = std::ffi::OsString::from("/DIR=");
            dir.push(&self.root);
            let status = Command::new(setup)
                .args([
                    "/VERYSILENT",
                    "/SUPPRESSMSGBOXES",
                    "/NORESTART",
                    "/SP-",
                    "/NOCLOSEAPPLICATIONS",
                    "/NORESTARTAPPLICATIONS",
                    "/UNUMUPDATE=1",
                ])
                .arg(dir)
                .status()?;
            self.log("setup exit", status.code());
            check(status.success())
        } else {
            portable(&self.root, &next)?;
            retry(|| fs::rename(&self.root, &backup))?;
            retry(|| fs::rename(&next, &self.root))
        }
    }
    fn restore(&self, files: &[PathBuf]) -> io::Result<()> {
        let backup = self.stage.join("original");
        if self.setup.is_some() {
            if self.stage.join("snapshot").is_file() {
                retry(|| copy_files(&backup, &self.root, files))?;
            }
        } else if backup.exists() {
            if self.root.exists() {
                retry(|| fs::rename(&self.root, self.stage.join("next")))?;
            }
            retry(|| fs::rename(&backup, &self.root))?;
        }
        Ok(())
    }
    fn run(&self, parent: Parent) -> io::Result<()> {
        let _lock = fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(false)
            .share_mode(0)
            .open(self.state.join("lock"))?;
        plain(&self.root)?;
        plain(&self.stage)?;
        check(
            self.root.parent().is_some()
                && self.root.parent() == self.stage.parent()
                && self.root != self.stage
                && self.root.join("unum.exe").is_file(),
        )?;
        let files = if let Some(setup) = &self.setup {
            check(setup.is_file() && setup.is_absolute())?;
            owned(&self.root)?
        } else {
            portable(&self.root, &self.stage.join("next"))?;
            vec![]
        };
        let ready = self.stage.join("ready");
        self.log("ready", None);
        fs::write(&ready, [])?;
        if !parent.stopped(&ready) {
            if ready.exists() {
                self.fail("shutdown", false);
            }
            return Ok(());
        }
        let _ = fs::remove_file(&ready);
        let mut failure = "install";
        let installed = self.install(&files);
        if let Some(path) = &self.setup {
            if let Some(cache) = path
                .parent()
                .filter(|p| p.file_name().is_some_and(|n| n.to_string_lossy().starts_with("unum-update-")))
            {
                let _ = fs::remove_file(path);
                let _ = fs::remove_dir(cache);
            }
        }
        match installed {
            Err(e) => self.log("install error", e.raw_os_error()),
            Ok(()) => {
                failure = "restart";
                if let Ok(mut child) = self.launch(true) {
                    let reply = self.state.join(format!(
                        "started-{}-{}",
                        self.stage.file_name().unwrap().to_string_lossy(),
                        child.id()
                    ));
                    let start = Instant::now();
                    loop {
                        if let Ok(version) = fs::read_to_string(&reply) {
                            let _ = fs::remove_file(&reply);
                            if version == self.version {
                                self.log("confirmed", None);
                                // Keep portable originals (they may contain unrecognized nested files).
                                if self.setup.is_some() {
                                    let _ = fs::remove_dir_all(self.stage.join("original"));
                                    let _ = fs::remove_file(self.stage.join("snapshot"));
                                    let _ = fs::remove_dir(&self.stage);
                                }
                                return Ok(());
                            }
                            self.fail("restart", false);
                            return Ok(());
                        }
                        if matches!(child.try_wait(), Ok(Some(_))) {
                            break;
                        }
                        // Never swap out, kill, or start a second copy over a live application.
                        if start.elapsed() > Duration::from_secs(60) {
                            self.fail("restart", false);
                            return Ok(());
                        }
                        sleep(Duration::from_millis(150));
                    }
                }
            }
        }
        if self.restore(&files).is_err() {
            self.fail("rollback", false)
        } else {
            self.fail(failure, true)
        }
        Ok(())
    }
}
fn main() -> io::Result<()> {
    let args: Vec<_> = env::args_os().collect();
    check(matches!(args.len(), 6 | 7))?;
    let state = env::current_exe()?.parent().unwrap().to_owned();
    let update = Update {
        root: args[2].clone().into(),
        stage: args[3].clone().into(),
        state,
        version: args[4].to_string_lossy().into_owned(),
        hidden: args[5] == "hidden",
        setup: args.get(6).map(PathBuf::from),
    };
    let pid = args[1].to_string_lossy().parse().unwrap_or(0);
    if let Err(e) = Parent::open(pid).and_then(|p| update.run(p)) {
        update.log("preflight", e.raw_os_error());
        let _ = fs::write(update.stage.join("rejected"), []);
        return Err(e);
    }
    Ok(())
}
