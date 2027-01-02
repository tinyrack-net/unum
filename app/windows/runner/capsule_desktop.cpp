#include "capsule_desktop.h"

#include <WebView2.h>
#include <WebView2EnvironmentOptions.h>
#include <flutter/standard_method_codec.h>
#include <shlobj.h>
#include <wrl.h>

#include <string>
#include <utility>
#include <vector>

namespace {
using flutter::EncodableMap;
using Value = flutter::EncodableValue;
using Result = std::unique_ptr<flutter::MethodResult<Value>>;
using Channel = flutter::MethodChannel<Value>;
using Microsoft::WRL::Callback;
using Microsoft::WRL::ComPtr;
using Microsoft::WRL::Make;

const Value& Field(const EncodableMap& fields, const char* name) {
  static const Value missing;
  auto it = fields.find(Value(name));
  return it == fields.end() ? missing : it->second;
}

bool ReadBounds(const EncodableMap& fields, RECT* bounds) {
  auto x = std::get_if<int32_t>(&Field(fields, "x"));
  auto y = std::get_if<int32_t>(&Field(fields, "y"));
  auto w = std::get_if<int32_t>(&Field(fields, "width"));
  auto h = std::get_if<int32_t>(&Field(fields, "height"));
  if (!x || !y || !w || !h || *x < 0 || *y < 0 || *w < 0 || *h < 0 ||
      *w > INT32_MAX - *x || *h > INT32_MAX - *y) {
    return false;
  }
  *bounds = {*x, *y, *x + *w, *y + *h};
  return true;
}

std::wstring Wide(const std::string& text) {
  if (text.size() >= INT_MAX || text.find('\0') != std::string::npos) return {};
  int size = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text.c_str(),
                                 -1, nullptr, 0);
  std::wstring result(size, L'\0');
  if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text.c_str(), -1,
                           result.data(), size))
    return {};
  result.pop_back();
  return result;
}

bool AllowedUri(ICoreWebView2NavigationStartingEventArgs* args, bool frame) {
  LPWSTR uri = nullptr;
  if (FAILED(args->get_Uri(&uri)) || !uri) return false;
  // NavigateToString reports a data URL for the initial trusted shell on
  // Evergreen; the caller consumes the single top-level allowance below.
  bool allowed =
      (!frame && wcsncmp(uri, L"data:text/html;charset=", 23) == 0) ||
      wcscmp(uri, L"about:blank") == 0 ||
      (frame && wcscmp(uri, L"about:srcdoc") == 0);
  CoTaskMemFree(uri);
  return allowed;
}
}  // namespace

// One viewer at a time. WebView2 completions and events run on the Flutter
// platform STA. Weak callbacks cannot revive a disposed or replaced viewer.
struct CapsuleDesktop::Session : std::enable_shared_from_this<Session> {
  Session(Channel& messenger, HWND parent, std::string key, RECT rect)
      : channel(messenger), view(parent), id(std::move(key)), bounds(rect) {}
  // A capture never attaches to the Flutter HWND or the interactive profile.
  Session(Channel& messenger, std::string key, RECT rect, bool dark_mode)
      : channel(messenger),
        view(nullptr),
        id(std::move(key)),
        bounds(rect),
        capture(true),
        dark(dark_mode) {}
  ~Session() { Close(); }

  Channel& channel;
  HWND view;
  const std::string id;
  RECT bounds;
  const bool capture = false;
  const bool dark = false;
  Result pending;
  std::wstring html;
  ComPtr<ICoreWebView2Controller> controller;
  ComPtr<ICoreWebView2_22> web;
  bool closed = false;
  bool initial = true;
  bool ready_to_show = false;

  void Close() {
    if (std::exchange(closed, true)) return;
    if (controller) controller->Close();
    web.Reset();
    controller.Reset();
    html.clear();
    if (capture && view) DestroyWindow(std::exchange(view, nullptr));
    if (auto result = std::move(pending)) result->Error("stopped");
  }

  void Fail() {
    if (closed) return;
    Close();
    if (capture) return Message(L"stopped");
    channel.InvokeMethod(
        "stopped",
        std::make_unique<Value>(EncodableMap{{Value("id"), Value(id)}}));
  }

  void Resize(RECT rect) {
    bounds = rect;
    if (ready_to_show && controller &&
        (FAILED(controller->put_Bounds(bounds)) ||
         FAILED(controller->put_IsVisible(!IsRectEmpty(&bounds))))) {
      Fail();
    }
  }

  void Start(const std::string& source) {
    if (capture) {
      // Never show this disabled parent. The controller itself stays visible
      // so Chromium paints even though its surface cannot receive user input.
      view = CreateWindowExW(WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW, L"STATIC",
                             L"", WS_POPUP | WS_DISABLED, 0, 0, bounds.right,
                             bounds.bottom, nullptr, nullptr, nullptr, nullptr);
      if (!view) return Fail();
    }
    html = Wide(source);
    PWSTR local = nullptr;
    if (html.empty() || FAILED(SHGetKnownFolderPath(FOLDERID_LocalAppData, 0,
                                                    nullptr, &local))) {
      return Fail();
    }
    std::wstring folder = std::wstring(local) + L"\\Unum\\CapsuleWebView2";
    if (capture) folder += L"Capture";
    CoTaskMemFree(local);
    auto options = Make<CoreWebView2EnvironmentOptions>();
    // Defense in depth for paths not covered by WebResourceRequested.
    if (!options ||
        FAILED(options->put_AdditionalBrowserArguments(
            L"--proxy-server=http://127.0.0.1:0 "
            L"--proxy-bypass-list=<-loopback> "
            L"--host-resolver-rules=\"MAP * ~NOTFOUND\" "
            L"--force-webrtc-ip-handling-policy=disable_non_proxied_udp "
            L"--disable-background-networking")))
      return Fail();
    auto ready =
        Callback<ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler>(
            [weak = weak_from_this()](HRESULT hr,
                                      ICoreWebView2Environment* env) {
              if (auto self = weak.lock(); self && !self->closed) {
                if (FAILED(hr) || !env || !self->CreateController(env))
                  self->Fail();
              }
              return S_OK;
            });
    if (FAILED(CreateCoreWebView2EnvironmentWithOptions(
            nullptr, folder.c_str(), options.Get(), ready.Get())))
      Fail();
  }

  bool CreateController(ICoreWebView2Environment* environment) {
    ComPtr<ICoreWebView2Environment10> env;
    ComPtr<ICoreWebView2ControllerOptions> options;
    auto ready =
        Callback<ICoreWebView2CreateCoreWebView2ControllerCompletedHandler>(
            [weak = weak_from_this()](HRESULT hr,
                                      ICoreWebView2Controller* child) {
              auto self = weak.lock();
              if (!self || self->closed) {
                if (child) child->Close();
              } else {
                self->controller = child;
                if (FAILED(hr) || !child || !self->Configure()) self->Fail();
              }
              return S_OK;
            });
    return SUCCEEDED(environment->QueryInterface(IID_PPV_ARGS(&env))) &&
           SUCCEEDED(env->CreateCoreWebView2ControllerOptions(&options)) &&
           SUCCEEDED(options->put_ProfileName(capture ? L"UnumCapture"
                                                      : L"UnumCapsule")) &&
           SUCCEEDED(options->put_IsInPrivateModeEnabled(TRUE)) &&
           SUCCEEDED(env->CreateCoreWebView2ControllerWithOptions(
               view, options.Get(), ready.Get()));
  }

  bool Configure() {
    ComPtr<ICoreWebView2> core;
    ComPtr<ICoreWebView2Controller4> child;
    ComPtr<ICoreWebView2Settings> base;
    ComPtr<ICoreWebView2Settings4> settings;
    if (FAILED(controller.As(&child)) || FAILED(child->put_IsVisible(FALSE)) ||
        FAILED(child->put_AllowExternalDrop(FALSE)) ||
        FAILED(child->get_CoreWebView2(&core)) || FAILED(core.As(&web)) ||
        FAILED(web->get_Settings(&base)) || FAILED(base.As(&settings)) ||
        FAILED(settings->put_AreDevToolsEnabled(FALSE)) ||
        FAILED(settings->put_AreHostObjectsAllowed(FALSE)) ||
        FAILED(settings->put_AreDefaultContextMenusEnabled(FALSE)) ||
        FAILED(settings->put_AreDefaultScriptDialogsEnabled(FALSE)) ||
        FAILED(settings->put_AreBrowserAcceleratorKeysEnabled(FALSE)) ||
        FAILED(settings->put_IsPasswordAutosaveEnabled(FALSE)) ||
        FAILED(settings->put_IsGeneralAutofillEnabled(FALSE)) ||
        FAILED(settings->put_IsStatusBarEnabled(FALSE)) ||
        FAILED(settings->put_IsZoomControlEnabled(FALSE)) ||
        FAILED(settings->put_IsWebMessageEnabled(TRUE)) || !Restrict() ||
        !Observe())
      return false;

    if (capture) {
      ComPtr<ICoreWebView2Profile> profile;
      if (FAILED(child->put_ShouldDetectMonitorScaleChanges(FALSE)) ||
          FAILED(child->put_RasterizationScale(1.0)) ||
          FAILED(
              child->put_BoundsMode(COREWEBVIEW2_BOUNDS_MODE_USE_RAW_PIXELS)) ||
          FAILED(child->put_ZoomFactor(1.0)) ||
          FAILED(web->get_Profile(&profile)) ||
          FAILED(profile->put_PreferredColorScheme(
              dark ? COREWEBVIEW2_PREFERRED_COLOR_SCHEME_DARK
                   : COREWEBVIEW2_PREFERRED_COLOR_SCHEME_LIGHT)))
        return false;
      // Put this target offline before loading even the trusted shell.
      auto offline =
          Callback<ICoreWebView2CallDevToolsProtocolMethodCompletedHandler>(
              [weak = weak_from_this()](HRESULT hr, LPCWSTR) {
                if (auto self = weak.lock(); self && !self->closed) {
                  if (FAILED(hr) || !self->Load()) self->Fail();
                }
                return S_OK;
              });
      return SUCCEEDED(web->CallDevToolsProtocolMethod(
          L"Network.emulateNetworkConditions",
          LR"({"offline":true,"latency":0,"downloadThroughput":0,"uploadThroughput":0})",
          offline.Get()));
    }
    return Load();
  }

  bool Load() {
    // No native file chooser event in this SDK. Intercept before loading any
    // content. This fixed CDP command is never exposed to the page or Dart.
    auto ready =
        Callback<ICoreWebView2CallDevToolsProtocolMethodCompletedHandler>(
            [weak = weak_from_this()](HRESULT hr, LPCWSTR) {
              if (auto self = weak.lock(); self && !self->closed) {
                if (FAILED(hr) ||
                    FAILED(self->web->NavigateToString(self->html.c_str()))) {
                  self->Fail();
                } else {
                  self->html.clear();
                  self->ready_to_show = true;
                  self->Resize(self->bounds);
                }
              }
              return S_OK;
            });
    return SUCCEEDED(web->CallDevToolsProtocolMethod(
        L"Page.setInterceptFileChooserDialog",
        LR"({"enabled":true,"cancel":true})", ready.Get()));
  }

  bool Restrict() {
    EventRegistrationToken token{};  // Controller.Close removes all handlers.
    auto navigate = [weak = weak_from_this()](bool frame, auto* args) {
      auto self = weak.lock();
      if (self && !self->closed && AllowedUri(args, frame) &&
          (frame || std::exchange(self->initial, false)))
        return S_OK;
      args->put_Cancel(TRUE);
      if (self) self->Fail();
      return S_OK;
    };
    auto top = Callback<ICoreWebView2NavigationStartingEventHandler>(
        [navigate](auto*, auto* args) { return navigate(false, args); });
    auto sub = Callback<ICoreWebView2NavigationStartingEventHandler>(
        [navigate](auto*, auto* args) { return navigate(true, args); });
    auto popup = Callback<ICoreWebView2NewWindowRequestedEventHandler>(
        [](auto*, auto* args) { return args->put_Handled(TRUE); });
    auto external =
        Callback<ICoreWebView2LaunchingExternalUriSchemeEventHandler>(
            [](auto*, auto* args) { return args->put_Cancel(TRUE); });
    auto download = Callback<ICoreWebView2DownloadStartingEventHandler>(
        [](auto*, auto* args) { return args->put_Cancel(TRUE); });
    auto deny = Callback<ICoreWebView2PermissionRequestedEventHandler>(
        [](auto*, auto* args) {
          return args->put_State(COREWEBVIEW2_PERMISSION_STATE_DENY);
        });
    auto block = Callback<ICoreWebView2WebResourceRequestedEventHandler>(
        [weak = weak_from_this()](auto*, auto* args) {
          auto self = weak.lock();
          if (!self || self->closed) return S_OK;
          ComPtr<ICoreWebView2Environment> env;
          ComPtr<ICoreWebView2WebResourceResponse> response;
          if (FAILED(self->web->get_Environment(&env)) ||
              FAILED(env->CreateWebResourceResponse(nullptr, 403, L"Forbidden",
                                                    L"", &response)) ||
              FAILED(args->put_Response(response.Get())))
            self->Fail();
          return S_OK;
        });
    return SUCCEEDED(web->add_NavigationStarting(top.Get(), &token)) &&
           SUCCEEDED(web->add_FrameNavigationStarting(sub.Get(), &token)) &&
           SUCCEEDED(web->add_NewWindowRequested(popup.Get(), &token)) &&
           SUCCEEDED(
               web->add_LaunchingExternalUriScheme(external.Get(), &token)) &&
           SUCCEEDED(web->add_DownloadStarting(download.Get(), &token)) &&
           SUCCEEDED(web->add_PermissionRequested(deny.Get(), &token)) &&
           SUCCEEDED(web->add_WebResourceRequested(block.Get(), &token)) &&
           SUCCEEDED(web->AddWebResourceRequestedFilterWithRequestSourceKinds(
               L"*", COREWEBVIEW2_WEB_RESOURCE_CONTEXT_ALL,
               COREWEBVIEW2_WEB_RESOURCE_REQUEST_SOURCE_KINDS_ALL));
  }

  bool Observe() {
    EventRegistrationToken token{};
    auto weak = weak_from_this();
    auto failed =
        Callback<ICoreWebView2ProcessFailedEventHandler>([weak](auto*, auto*) {
          if (auto self = weak.lock()) self->Fail();
          return S_OK;
        });
    auto loaded = Callback<ICoreWebView2NavigationCompletedEventHandler>(
        [weak](auto*, auto* args) {
          BOOL ok = FALSE;
          if (FAILED(args->get_IsSuccess(&ok)) || !ok) {
            if (auto self = weak.lock()) self->Fail();
          }
          return S_OK;
        });
    // CoreWebView2.WebMessageReceived is top-level only. Never register the
    // separate CoreWebView2Frame.WebMessageReceived event for Capsule frames.
    auto message = Callback<ICoreWebView2WebMessageReceivedEventHandler>(
        [weak](auto*, auto* args) {
          if (auto self = weak.lock();
              self && !self->closed && !self->initial) {
            LPWSTR text = nullptr;
            if (SUCCEEDED(args->TryGetWebMessageAsString(&text)) && text) {
              self->Message(text);
              CoTaskMemFree(text);
            }
          }
          return S_OK;
        });
    return SUCCEEDED(web->add_ProcessFailed(failed.Get(), &token)) &&
           SUCCEEDED(web->add_NavigationCompleted(loaded.Get(), &token)) &&
           SUCCEEDED(web->add_WebMessageReceived(message.Get(), &token));
  }

  void Reply(const std::string& data) {
    // Deliver as data to the shell, never as executable source.
    auto payload = Wide(data);
    if (!web || initial || payload.empty() ||
        FAILED(web->PostWebMessageAsString(payload.c_str())))
      Fail();
  }

  void Snapshot(Result result) {
    if (!capture || !web || initial || closed || !ready_to_show)
      return result->Error("not-ready");
    if (pending) return result->Error("busy");
    ComPtr<IStream> stream;
    if (FAILED(CreateStreamOnHGlobal(nullptr, TRUE, &stream)))
      return result->Error("snapshot-failed");
    pending = std::move(result);
    auto done = Callback<ICoreWebView2CapturePreviewCompletedHandler>(
        [weak = weak_from_this(), stream](HRESULT hr) {
          auto self = weak.lock();
          if (!self || self->closed || !self->pending) return S_OK;
          auto reply = std::move(self->pending);
          STATSTG stat{};
          if (FAILED(hr) || FAILED(stream->Stat(&stat, STATFLAG_NONAME)) ||
              !stat.cbSize.QuadPart ||
              stat.cbSize.QuadPart > 32 * 1024 * 1024 ||
              FAILED(stream->Seek({}, STREAM_SEEK_SET, nullptr))) {
            reply->Error("snapshot-failed");
            return S_OK;
          }
          ULONG size = stat.cbSize.LowPart, read = 0;
          std::vector<uint8_t> jpeg(size);
          if (FAILED(stream->Read(jpeg.data(), size, &read)) || read != size)
            reply->Error("snapshot-failed");
          else
            reply->Success(Value(std::move(jpeg)));
          return S_OK;
        });
    // Capture only this controller's surface, never its window or the desktop.
    if (FAILED(
            web->CapturePreview(COREWEBVIEW2_CAPTURE_PREVIEW_IMAGE_FORMAT_JPEG,
                                stream.Get(), done.Get()))) {
      if (auto reply = std::move(pending)) reply->Error("snapshot-failed");
    }
  }

  void Message(LPCWSTR text) {
    int size = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, text, -1,
                                   nullptr, 0, nullptr, nullptr);
    if (!size) return Fail();
    std::string data(size, '\0');
    if (!WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, text, -1,
                             data.data(), size, nullptr, nullptr))
      return Fail();
    data.pop_back();
    channel.InvokeMethod(
        "message", std::make_unique<Value>(
                       EncodableMap{{Value("id"), Value(id)},
                                    {Value("data"), Value(std::move(data))}}));
  }
};

CapsuleDesktop::CapsuleDesktop(flutter::BinaryMessenger* messenger, HWND view)
    : channel_(messenger, "net.tinyrack.unum/capsule-desktop",
               &flutter::StandardMethodCodec::GetInstance()),
      capture_channel_(messenger, "net.tinyrack.unum/capsule-capture",
                       &flutter::StandardMethodCodec::GetInstance()) {
  capture_channel_.SetMethodCallHandler([this](const auto& call,
                                               Result result) {
    const auto& method = call.method_name();
    if (method == "supported") {
      LPWSTR version = nullptr;
      bool available = SUCCEEDED(GetAvailableCoreWebView2BrowserVersionString(
                           nullptr, &version)) &&
                       version;
      CoTaskMemFree(version);
      return result->Success(Value(available));
    }
    auto fields = std::get_if<EncodableMap>(call.arguments());
    auto id =
        fields ? std::get_if<std::string>(&Field(*fields, "id")) : nullptr;
    if (!id || id->empty()) return result->Error("invalid-id");
    if (method == "start") {
      auto html = std::get_if<std::string>(&Field(*fields, "html"));
      auto w = std::get_if<int32_t>(&Field(*fields, "width"));
      auto h = std::get_if<int32_t>(&Field(*fields, "height"));
      auto dark = std::get_if<bool>(&Field(*fields, "dark"));
      if (!html || html->empty() || !w || !h || !dark || *w < 1 || *h < 1 ||
          *w > 4096 || *h > 4096)
        return result->Error("invalid-start");
      if (capture_ && !capture_->closed) return result->Error("busy");
      capture_ = std::make_shared<Session>(capture_channel_, *id,
                                           RECT{0, 0, *w, *h}, *dark);
      result->Success();
      return capture_->Start(*html);
    }
    bool active = capture_ && capture_->id == *id && !capture_->closed;
    if (method == "stop") {
      if (active) capture_.reset();
    } else if (method == "snapshot") {
      if (!active) return result->Error("stopped");
      return capture_->Snapshot(std::move(result));
    } else if (method == "reply") {
      auto data = std::get_if<std::string>(&Field(*fields, "data"));
      if (!data) return result->Error("invalid-reply");
      if (active) capture_->Reply(*data);
    } else {
      return result->NotImplemented();
    }
    result->Success();
  });
  channel_.SetMethodCallHandler([this, view](const auto& call, auto result) {
    auto fields = std::get_if<EncodableMap>(call.arguments());
    auto id =
        fields ? std::get_if<std::string>(&Field(*fields, "id")) : nullptr;
    if (!id || id->empty()) return result->Error("invalid-id");
    const auto& method = call.method_name();
    RECT bounds{};
    if (method == "start") {
      auto html = std::get_if<std::string>(&Field(*fields, "html"));
      if (!html || !ReadBounds(*fields, &bounds))
        return result->Error("invalid-start");
      if (current_) current_->Fail();
      current_ = std::make_shared<Session>(channel_, view, *id, bounds);
      current_->Start(*html);
    } else if (method != "close" && method != "reply" && method != "bounds") {
      return result->NotImplemented();
    } else if (current_ && current_->id == *id && !current_->closed) {
      if (method == "close") {
        current_.reset();
      } else if (method == "bounds") {
        if (!ReadBounds(*fields, &bounds))
          return result->Error("invalid-bounds");
        current_->Resize(bounds);
      } else {
        auto data = std::get_if<std::string>(&Field(*fields, "data"));
        if (!data) return result->Error("invalid-reply");
        current_->Reply(*data);
      }
    }
    result->Success();
  });
}

CapsuleDesktop::~CapsuleDesktop() {
  capture_channel_.SetMethodCallHandler(nullptr);
  capture_.reset();
  channel_.SetMethodCallHandler(nullptr);
  current_.reset();
}
