#include "include/cef_app.h"
#include "include/wrapper/cef_library_loader.h"

#ifdef UNUM_CEF_HELPER
#include "include/cef_sandbox_mac.h"

int main(int argc, char** argv) {
  // The sandbox must be established before loading the full CEF framework.
  CefScopedSandboxContext sandbox;
  if (!sandbox.Initialize(argc, argv)) return 2;
  CefScopedLibraryLoader loader;
  if (!loader.LoadInHelper()) return 3;
  return CefExecuteProcess(CefMainArgs(argc, argv), nullptr, nullptr);
}
#else
#include "include/cef_application_mac.h"
#include <cerrno>
#include <csignal>
#include <cstdlib>
#include <fcntl.h>
#include <filesystem>
#include <string>
#include <string_view>
#include <sys/stat.h>
#include <unistd.h>

#include "pipe-posix.h"
#include "host.h"

@interface UnumBrowserApplication : NSApplication<CefAppProtocol>
@property(nonatomic, assign, getter=isHandlingSendEvent) BOOL handlingSendEvent;
@end

@implementation UnumBrowserApplication
- (void)sendEvent:(NSEvent*)event {
  CefScopedSendingEvent scope;
  [super sendEvent:event];
}
@end

int main(int argc, char** argv) {
  const char* home = std::getenv("HOME");
  const char* profile = std::getenv("UNUM_CEF_PROFILE");
  if (argc != 1 || !home || *home != '/' || !profile || *profile != '/' || !geteuid())
    return 2;
  umask(0077);
  std::error_code error;
  struct stat dir;
  if (std::filesystem::path(home) / "profile" != profile ||
      lstat(home, &dir) || !S_ISDIR(dir.st_mode) || dir.st_uid != geteuid() ||
      (dir.st_mode & 0077) || lstat(profile, &dir) || !S_ISDIR(dir.st_mode) ||
      dir.st_uid != geteuid() || !std::filesystem::is_empty(profile, error) || error)
    return 2;
  signal(SIGPIPE, SIG_IGN);
  CefScopedLibraryLoader loader;
  if (!loader.LoadInMain()) return 3;
  @autoreleasepool {
    CefRefPtr<Host> app = new Host;
    [UnumBrowserApplication sharedApplication];
    CefSettings settings;
    settings.windowless_rendering_enabled = true;
    // Never pass through caller switches (argc == 1 above). Chromium on macOS
    // otherwise tries to create a Safe Storage item in the login Keychain,
    // even for an off-the-record context. Use only a disposable profile.
    char keychain[] = "--use-mock-keychain";
    char* cef_argv[] = {argv[0], keychain, nullptr};
    settings.no_sandbox = false;
    settings.remote_debugging_port = 0;
    CefString(&settings.root_cache_path) = profile;
    CefString(&settings.log_file) = std::string(home) + "/cef.log";
    if (!CefInitialize(CefMainArgs(2, cef_argv), settings, app, nullptr)) return 4;
    CefRunMessageLoop();
    bool clean = app->clean;
    app = nullptr;
    CefShutdown();
    return clean ? 0 : 1;
  }
}
#endif
