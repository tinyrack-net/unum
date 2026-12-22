// The official sandbox bootstrap loads this DLL in both broker and children.
#include <windows.h>
#include <shellapi.h>
#include <filesystem>
#include <string>
#include <algorithm>

namespace {
// Detach the protocol handles before CEF can launch children or log to stdout.
HANDLE TakePipe(DWORD stream) {
  HANDLE pipe = GetStdHandle(stream);
  if (GetFileType(pipe) != FILE_TYPE_PIPE ||
      !SetHandleInformation(pipe, HANDLE_FLAG_INHERIT, 0)) return nullptr;
  HANDLE sink = CreateFileW(L"NUL", GENERIC_READ | GENERIC_WRITE,
                            FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr,
                            OPEN_EXISTING, 0, nullptr);
  if (sink == INVALID_HANDLE_VALUE || !SetStdHandle(stream, sink)) return nullptr;
  return pipe;
}

class Pipe {
 public:
  static constexpr int kWouldBlock = -2;

  Pipe() {
    if (in_ && out_ && wake_ && done_)
      writer_ = CreateThread(nullptr, 0, WriteLoop, this, 0, nullptr);
  }
  ~Pipe() {
    if (writer_) {
      InterlockedExchange(&stop_, 1);
      SetEvent(wake_);
      // The parent may stop reading a large screenshot. Repeat cancellation
      // to cover the race between checking stop_ and entering WriteFile.
      while (WaitForSingleObject(writer_, 10) == WAIT_TIMEOUT)
        CancelSynchronousIo(writer_);
      CloseHandle(writer_);
    }
    if (wake_) CloseHandle(wake_);
    if (done_) CloseHandle(done_);
  }

  // One bounded batch in flight. Only the writer touches pending_ between
  // wake_ and done_; the UI continues pumping input during backpressure.
  bool Flush(std::string& data, size_t&) {
    if (!writer_) return false;
    DWORD state = WaitForSingleObject(done_, 0);
    if (state == WAIT_TIMEOUT) return true;
    if (state != WAIT_OBJECT_0 || failed_) return false;
    if (data.empty()) return true;
    pending_.swap(data);
    return ResetEvent(done_) && SetEvent(wake_);
  }
  int Read(char* data, size_t size) {
    DWORD available = 0, count = 0;
    if (!PeekNamedPipe(in_, nullptr, 0, nullptr, &available, nullptr))
      return GetLastError() == ERROR_BROKEN_PIPE ? 0 : -1;
    if (!available) return kWouldBlock;
    if (!ReadFile(in_, data, std::min(available, static_cast<DWORD>(size)), &count, nullptr))
      return GetLastError() == ERROR_BROKEN_PIPE ? 0 : -1;
    return static_cast<int>(count);
  }

 private:
  static DWORD WINAPI WriteLoop(void* self) {
    static_cast<Pipe*>(self)->Run();
    return 0;
  }
  void Run() {
    while (WaitForSingleObject(wake_, INFINITE) == WAIT_OBJECT_0) {
      if (InterlockedCompareExchange(&stop_, 0, 0)) return;
      DWORD count = 0;
      failed_ = !WriteFile(out_, pending_.data(), static_cast<DWORD>(pending_.size()),
                           &count, nullptr) || count != pending_.size();
      pending_.clear();
      SetEvent(done_);
      if (failed_) return;
    }
  }
  HANDLE in_ = TakePipe(STD_INPUT_HANDLE), out_ = TakePipe(STD_OUTPUT_HANDLE);
  HANDLE wake_ = CreateEventW(nullptr, FALSE, FALSE, nullptr);
  HANDLE done_ = CreateEventW(nullptr, TRUE, TRUE, nullptr);
  HANDLE writer_ = nullptr;
  LONG stop_ = 0;
  std::string pending_;
  bool failed_ = false;
};
}  // namespace

#include "host.h"
#include "include/cef_sandbox_win.h"
#include "include/wrapper/cef_library_loader.h"
#include "include/base/cef_logging.h"

namespace {
namespace fs = std::filesystem;
bool PlainDirectory(const fs::path& path) {
  DWORD attr = GetFileAttributesW(path.c_str());
  return attr != INVALID_FILE_ATTRIBUTES && (attr & FILE_ATTRIBUTE_DIRECTORY) &&
         !(attr & FILE_ATTRIBUTE_REPARSE_POINT);
}

bool MainArguments() {
  int argc = 0;
  auto argv = CommandLineToArgvW(GetCommandLineW(), &argc);
  bool valid = argv && argc == 2 && std::wstring_view(argv[1]) == L"--module=unum_browser";
  LocalFree(argv);
  return valid;
}
}  // namespace

int RunWinMain(HINSTANCE instance, LPWSTR, int, void* sandbox_info, cef_version_info_t* version) {
  if (!version || !sandbox_info) return 30;
  CefScopedLibraryLoader loader;
  {
    cef::logging::ScopedEarlySupport early({});
    if (!loader.LoadInSubProcessAssert(version)) {
      if (version->size < CEF_VERSION_INFO_SIZE_WITH_INSTALLER_ERROR ||
          version->installer_error_code || version->libcef_path || !MainArguments()) return 31;
      wchar_t path[MAX_PATH];
      DWORD n = GetModuleFileNameW(nullptr, path, MAX_PATH);
      if (!n || n >= MAX_PATH) return 32;
      auto dll = fs::path(path).parent_path() / L"libcef.dll";
      if (!loader.LoadInMainAssert(dll.c_str(), nullptr, true, version)) return 32;
    }
  }
  CefMainArgs args(instance);
  int child = CefExecuteProcess(args, nullptr, sandbox_info);
  if (child >= 0) return child;
  if (!MainArguments()) return 2;
  const wchar_t* root = _wgetenv(L"HOME");
  const wchar_t* cache = _wgetenv(L"UNUM_CEF_PROFILE");
  if (!root || !cache) return 2;
  fs::path home(root), profile(cache);
  std::error_code error;
  if (!home.is_absolute() || home / L"profile" != profile || !PlainDirectory(home) ||
      !PlainDirectory(profile) || !fs::is_empty(profile, error) || error) return 2;

  CefSettings settings;
  settings.no_sandbox = false;
  settings.remote_debugging_port = 0;
  // MainArguments restricts broker switches. command_line_args_disabled would
  // strip --module from bootstrap children and prevent them from starting.
  settings.windowless_rendering_enabled = true;
  CefString(&settings.root_cache_path) = profile.native();
  CefString(&settings.log_file) = (home / L"cef.log").native();
  CefRefPtr<Host> app = new Host;
  if (!CefInitialize(args, settings, app, sandbox_info)) return 3;
  CefRunMessageLoop();
  bool clean = app->clean;
  app = nullptr;
  CefShutdown();
  return clean ? 0 : 1;
}
