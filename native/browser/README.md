# Desktop CEF host

Desktop builds include the CEF runtime. Users opt in on the local server;
there is no first-run download or separate browser updater. Independent off-screen
Alloy pages and one non-global, off-the-record context per host process.
Windows, Linux and macOS share `host.h`; Linux and macOS also share
`pipe-posix.h`. `bundle.py` stages and verifies the runtime and license files.

Build from the repository root with Python 3.11+ and native C++ tools:

```sh
python3 native/browser/bundle.py native /path/to/build/bundle
python3 native/browser/bundle.py native /path/to/build/bundle --check
```

On macOS supply `Unum.app/Contents` instead. Use build directories only,
not installed applications. Supply `--archive PATH` for an offline build.
Otherwise `sdk.py` downloads the pinned official Minimal archive at build time
and revalidates the cache in `target/native-cef/cache`. `cef.lock.json` has
one CEF version for all native targets. Update the five archive pins together,
including the Windows bootstrap and DLL pins. Re-run native smoke tests and
verify the upstream notices. Ship security updates with Unum. Never compile
Chromium or fetch browser code at runtime. CI and local packaging build the
wrapper and host only. Build outputs and SDK trees can take several GiB.

Desktop packages retain the English (US/UK), Korean and Japanese CEF UI
resources and their variants. Add matching resources in `pack-locales.py` and
`bundle.py` when adding a UI language. This does not limit page languages or
remove ICU or fonts. On Linux only the packaged `libcef.so` is stripped of
non-runtime symbols; use the matching unstripped SDK for symbolization.

## Windows x64 / ARM64

Requires VS 2022 or 2026 Desktop C++, CMake, tar, and the pinned [Windows x64 Minimal archive](https://cef-builds.spotifycdn.com/cef_binary_156.0.35%2Bgee5e2fa%2Bchromium-156.0.8078.149_windows64_minimal.tar.xz).
Use absolute paths. The build verifies the local archive and uses its sandbox
bootstrap, without mixing in a separate Signed distribution. The CDP tests
start the installed Google Chrome with a new profile and an ephemeral loopback
port. No existing personal browser session is attached.

```powershell
$dev = Join-Path $PWD 'target\native-cef\dev'
.\native\browser\build-windows.ps1 -Archive $archive -ServerDirectory $dev
.\native\browser\test-windows.ps1 -ServerDirectory $dev
cargo build --locked -p unum-core --bin unum-server
Copy-Item target\debug\unum-server.exe $dev
uv run native/browser/test-server.py "$dev\unum-server.exe"
```

The Windows host uses `bootstrap.exe --module=unum_browser` and a private
writer thread so a large screenshot cannot block the UI. Stock bootstrap
requires the module switch on child processes too. Only the exact expected
broker argument is accepted. The build accepts the verified SDK's unsigned
runtime, not a user-provided executable path or DLL search path.

## Linux x86-64 / ARM64

Run as a regular user with Chromium's namespace sandbox available. Requires
CMake, Ninja, g++ with C++20 support, tar/xz, the normal CEF Linux desktop
libraries and an X display; the test uses Python 3, Xvfb and xauth. Use an
explicit server directory without an existing `browser/` child. From repo root:

```sh
native/browser/build-linux "$archive" target/native-cef/dev
native/browser/smoke-linux target/native-cef/dev
cargo build --locked -p unum-core --bin unum-server
cp target/debug/unum-server target/native-cef/dev/
xvfb-run -a uv run native/browser/test-server.py target/native-cef/dev/unum-server
```

The input is the official [CEF stable linux64 minimal archive](https://cef-builds.spotifycdn.com/cef_binary_156.0.35%2Bgee5e2fa%2Bchromium-156.0.8078.149_linux64_minimal.tar.xz).
The size and SHA-1 pin match the supplied Spotify index; SHA-256 was computed
locally from that archive, not independently signed. Each build extracts a
verified copy under `target/native-cef/build.*` (several GB including output),
builds only `libcef_dll_wrapper` and the host, and installs `browser/unum-browser`
with `$ORIGIN` lookup, SDK runtime files, locales, LICENSE.txt and CREDITS.html.
No setuid installation and no unsandboxed fallback. The host still needs
compatible OS libraries, fonts and drivers.

## Apple Silicon macOS

The server is under `Contents/MacOS`; the separate browser app is under
`Contents/Helpers/Unum Browser.app`. CEF requires macOS 13 or later. Build with
CMake and Xcode. `build-macos` signs the new isolated build ad hoc for local
verification. `scripts/release/macos.sh` signs the nested code with Developer ID
before the outer app; only the renderer helper has the JIT entitlement.
The host uses a disposable keychain implementation, not personal Keychain data.

## Contract and limits

* Launch (without arguments on Linux) in a newly created, owner-only absolute `HOME`,
  with `UNUM_CEF_PROFILE=$HOME/profile` an existing empty directory. The Rust
  parent supplies a clean environment, private pipes, lifetime timeout and
  cleanup. Keep temp paths short enough for Unix sockets. The trusted parent
  alone may send page CDP JSON terminated by NUL on stdin; replies and events
  use NUL on stdout. The untagged control page handles storage. Normal hosts
  accept `@<decimal>:` followed by `open`, page CDP JSON or `close`; output
  on that channel is `ready`, page CDP JSON or `closed`. Offline hosts reject
  tagged frames. No DevTools port. EOF closes all pages. CDP is privileged:
  never expose these streams to a model, site or untrusted caller.
* Normal browsing uses Chromium's network stack without host IP filters, DNS
  preflight or proxy overrides. Local and private services may be reachable.
  Navigations allow HTTP(S) and `about:blank`, plus `about:srcdoc` in subframes.
* The Rust parent must set `UNUM_CEF_OFFLINE=1` only for disposable offline
  capture children. Keep CDP offline emulation and request interception enabled.
  The host also denies web navigation and resource loads, disables resolution
  and forces a non-resolving proxy (including loopback) in this mode only.
  This is defense in depth, not an OS network firewall.
* The smoke launches separate children. It checks sandboxed srcdoc and CDP JPEG
  capture without loopback access, then normal navigation and fetch against
  a local HTTP fixture. It inspects renderer seccomp and no-new-privileges
  in `/proc` and checks popup, permission and navigation denials.
* No external protocol launch, popups, file pickers, download approval,
  certificate selection or permission grants. Linux printing has no handler.
  Desktop integration (e.g. D-Bus probes) and the unsandboxed browser broker
  still exist. This is not an OS sandbox for the entire application.
* Linux reuses the executable for CEF children via `CefExecuteProcess`.
  On macOS a separate app bundles its own framework and sandbox helpers.
  Keep the page/pipe contract, not Linux's argv, descriptor or packaging code.
