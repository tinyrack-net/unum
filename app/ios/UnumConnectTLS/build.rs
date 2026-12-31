use std::{env, process::Command};
fn main() {
    let dir = env::var("OUT_DIR").unwrap();
    let sdk = match env::var("TARGET").unwrap().as_str() {
        "aarch64-apple-ios" => "iphoneos",
        "aarch64-apple-darwin" => "macosx",
        _ => panic!("unsupported"),
    };
    let mut c = Command::new("xcrun");
    c.args(["--sdk", sdk, "clang", "-Wall", "-Werror"]);
    if sdk == "iphoneos" {
        c.args(["-target", "arm64-apple-ios15.0"]);
    }
    assert!(c
        .args(["-c", "bridge.c", "-o", &format!("{dir}/bridge.o")])
        .status()
        .unwrap()
        .success());
    assert!(Command::new("ar")
        .current_dir(&dir)
        .args(["rcs", "libprobe.a", "bridge.o"])
        .status()
        .unwrap()
        .success());
    println!("cargo:rerun-if-changed=bridge.c\ncargo:rustc-link-search=native={dir}\ncargo:rustc-link-lib=static=probe\ncargo:rustc-link-lib=framework=Security\ncargo:rustc-link-lib=framework=CoreFoundation");
}
