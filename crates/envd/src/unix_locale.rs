use std::ffi::OsString;

/// Set inherited defaults before applying explicit request overrides.
pub(super) fn configure(cmd: &mut tokio::process::Command) {
    if !cfg!(any(target_os = "macos", target_os = "linux")) {
        return;
    }

    // The first nonempty value wins, even when it explicitly selects C.
    for key in ["LC_ALL", "LC_CTYPE", "LANG"] {
        let value = child_var(cmd, key);
        if value.is_empty() {
            continue;
        }
        if value != "C" && value != "POSIX" {
            return;
        }
        // LC_ALL masks LC_CTYPE. Otherwise leave all other categories alone.
        if key == "LC_ALL" {
            cmd.env("LC_ALL", if cfg!(target_os = "macos") { "en_US.UTF-8" } else { "C.UTF-8" });
            return;
        }
        break;
    }
    cmd.env("LC_CTYPE", if cfg!(target_os = "macos") { "UTF-8" } else { "C.UTF-8" });
}

fn child_var(cmd: &tokio::process::Command, key: &str) -> OsString {
    match cmd.as_std().get_envs().find(|(name, _)| *name == key) {
        Some((_, value)) => value.unwrap_or_default().to_owned(),
        None => std::env::var_os(key).unwrap_or_default(),
    }
}

#[cfg(all(test, any(target_os = "macos", target_os = "linux")))]
mod tests {
    use super::*;
    use tokio::process::Command;

    fn command(all: &str, ctype: &str, lang: &str) -> Command {
        let mut cmd = Command::new("/bin/sh");
        cmd.env("LC_ALL", all).env("LC_CTYPE", ctype).env("LANG", lang);
        cmd
    }

    #[test]
    fn repairs_only_the_character_category_when_possible() {
        let expected = if cfg!(target_os = "macos") { "UTF-8" } else { "C.UTF-8" };
        for (ctype, lang) in [("", ""), ("", "C"), ("POSIX", "ko_KR.UTF-8")] {
            let mut cmd = command("", ctype, lang);
            configure(&mut cmd);
            assert_eq!(child_var(&cmd, "LC_CTYPE"), expected);
            assert_eq!(child_var(&cmd, "LANG"), lang);
            assert_eq!(child_var(&cmd, "LC_ALL"), "");
        }
    }

    #[test]
    fn repairs_an_overriding_c_locale() {
        let expected = if cfg!(target_os = "macos") { "en_US.UTF-8" } else { "C.UTF-8" };
        for all in ["C", "POSIX"] {
            let mut cmd = command(all, "ja_JP.UTF-8", "C");
            configure(&mut cmd);
            assert_eq!(child_var(&cmd, "LC_ALL"), expected);
            assert_eq!(child_var(&cmd, "LC_CTYPE"), "ja_JP.UTF-8");
        }
    }

    #[test]
    fn preserves_explicit_locales_in_precedence_order() {
        for (all, ctype, lang) in
            [("ko_KR.UTF-8", "C", "POSIX"), ("", "de_DE.ISO-8859-1", "C"), ("", "", "C.UTF-8")]
        {
            let mut cmd = command(all, ctype, lang);
            configure(&mut cmd);
            assert_eq!(child_var(&cmd, "LC_ALL"), all);
            assert_eq!(child_var(&cmd, "LC_CTYPE"), ctype);
            assert_eq!(child_var(&cmd, "LANG"), lang);
        }
    }
}
