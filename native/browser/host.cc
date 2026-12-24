// Linux development host: one disposable, off-the-record context. No DevTools listener.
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

int main(int argc, char** argv) {
  // Chromium rewrites argv in forked children, so identify the zygote first.
  bool zygote = false;
  for (int i = 1; i < argc; ++i)
    if (std::string_view(argv[i]) == "--type=zygote") zygote = true;
  CefMainArgs args(argc, argv);
  int child = CefExecuteProcess(args, nullptr, nullptr);
  // Chromium rotates the stack guard after fork. A zygote child must not
  // unwind through main's pre-fork frame after CEF finishes its work.
  if (zygote && child >= 0) std::_Exit(child);
  if (child >= 0) return child;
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
  CefSettings settings;
  settings.windowless_rendering_enabled = true;
  settings.command_line_args_disabled = true;
  settings.no_sandbox = false;
  settings.remote_debugging_port = 0;
  CefString(&settings.root_cache_path) = profile;
  CefString(&settings.log_file) = std::string(home) + "/cef.log";
  CefRefPtr<Host> app = new Host;
  if (!CefInitialize(args, settings, app, nullptr)) return 3;
  CefRunMessageLoop();
  bool clean = app->clean;
  app = nullptr;
  CefShutdown();
  return clean ? 0 : 1;
}
