#pragma once
// Platform entry points provide a Pipe before including the common CEF page host.
#include <cstdlib>
#include <map>
#include <vector>
#include <string>
#include <string_view>
#include "include/cef_app.h"
#include "include/cef_client.h"
#include "include/cef_devtools_message_observer.h"
#include "include/cef_task.h"
#include "include/cef_parser.h"
#include "include/cef_request_context_handler.h"
#include "include/cef_resource_request_handler.h"

namespace {
constexpr size_t kLimit = 64 * 1024 * 1024;

bool OfflineCapture() {
  const char* value = std::getenv("UNUM_CEF_OFFLINE");
  return value && std::string_view(value) == "1";
}

// A committed, opaque document for sandboxed capture frames (not an initial blank target).
constexpr char kCaptureRoot[] = "data:text/html,%3Cbody%3E";

bool AllowedNavigation(const CefString& url, CefRefPtr<CefFrame> frame) {
  if (url == "about:blank" || (OfflineCapture() && url == kCaptureRoot)) return true;
  if (url == "about:srcdoc") return frame && !frame->IsMain();
  CefURLParts parts;
  if (OfflineCapture() || !CefParseURL(url, parts)) return false;
  const CefString scheme(&parts.scheme);
  return scheme == "http" || scheme == "https";
}

class ContextHandler final : public CefRequestContextHandler, public CefResourceRequestHandler {
 public:
  CefRefPtr<CefResourceRequestHandler> GetResourceRequestHandler(
      CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame, CefRefPtr<CefRequest> request,
      bool navigation, bool download, const CefString&, bool& disable_default) override {
    if (download || (navigation ? !AllowedNavigation(request->GetURL(), frame) : OfflineCapture()))
      disable_default = true;
    return this;
  }
  void OnProtocolExecution(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>,
                           CefRefPtr<CefRequest>, bool& allow_os_execution) override {
    allow_os_execution = false;
  }
 private:
  IMPLEMENT_REFCOUNTING(ContextHandler);
};

class Host final : public CefApp, public CefBrowserProcessHandler,
                   public CefClient, public CefRenderHandler, public CefLoadHandler,
                   public CefLifeSpanHandler, public CefDownloadHandler,
                   public CefRequestHandler, public CefPermissionHandler,
                   public CefContextMenuHandler, public CefDialogHandler,
                   public CefJSDialogHandler, public CefDevToolsMessageObserver,
                   public CefTask {
 public:
  void OnBeforeCommandLineProcessing(const CefString& type,
                                     CefRefPtr<CefCommandLine> cmd) override {
    if (!type.empty()) return;
    cmd->AppendSwitch("disable-background-networking");
    cmd->AppendSwitch("disable-component-update");
    cmd->AppendSwitch("disable-extensions");
    cmd->AppendSwitch("disable-print-preview");
    cmd->AppendSwitch("disable-sync");
    cmd->AppendSwitch("mute-audio");
    cmd->AppendSwitchWithValue("password-store", "basic");
    if (OfflineCapture()) {
      // Backstop the capture parent's CDP interception and offline emulation.
      cmd->AppendSwitch("disable-quic");
      cmd->AppendSwitchWithValue("force-webrtc-ip-handling-policy", "disable_non_proxied_udp");
      cmd->AppendSwitchWithValue("proxy-server", "http://offline.invalid:8080");
      cmd->AppendSwitchWithValue("proxy-bypass-list", "<-loopback>");
      cmd->AppendSwitchWithValue("host-resolver-rules", "MAP * ~NOTFOUND");
    }
  }
  CefRefPtr<CefBrowserProcessHandler> GetBrowserProcessHandler() override { return this; }
  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
  CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }
  CefRefPtr<CefRenderHandler> GetRenderHandler() override { return this; }
  CefRefPtr<CefDownloadHandler> GetDownloadHandler() override { return this; }
  CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }
  CefRefPtr<CefPermissionHandler> GetPermissionHandler() override { return this; }
  CefRefPtr<CefDialogHandler> GetDialogHandler() override { return this; }
  CefRefPtr<CefJSDialogHandler> GetJSDialogHandler() override { return this; }
  CefRefPtr<CefContextMenuHandler> GetContextMenuHandler() override { return this; }

  bool OnBeforeBrowse(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame,
                      CefRefPtr<CefRequest> request, bool, bool) override {
    return !AllowedNavigation(request->GetURL(), frame);
  }
  bool OnOpenURLFromTab(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>, const CefString&,
                        cef_window_open_disposition_t, bool) override { return true; }
  bool OnSelectClientCertificate(CefRefPtr<CefBrowser>, bool, const CefString&, int,
                                 const X509CertificateList&,
                                 CefRefPtr<CefSelectClientCertificateCallback> cb) override {
    cb->Select(nullptr);
    return true;
  }
  bool OnRequestMediaAccessPermission(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>,
                                      const CefString&, uint32_t,
                                      CefRefPtr<CefMediaAccessCallback> cb) override {
    cb->Cancel();
    return true;
  }
  bool OnShowPermissionPrompt(CefRefPtr<CefBrowser>, uint64_t, const CefString&,
                              uint32_t, CefRefPtr<CefPermissionPromptCallback> cb) override {
    cb->Continue(CEF_PERMISSION_RESULT_DENY);
    return true;
  }
  void OnBeforeContextMenu(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>,
                           CefRefPtr<CefContextMenuParams>, CefRefPtr<CefMenuModel> menu) override {
    menu->Clear();
  }
  bool OnFileDialog(CefRefPtr<CefBrowser>, FileDialogMode, const CefString&,
                    const CefString&, const std::vector<CefString>&,
                    const std::vector<CefString>&, const std::vector<CefString>&,
                    CefRefPtr<CefFileDialogCallback> cb) override {
    cb->Cancel();
    return true;
  }
  // Chromium also notifies the attached Page handler. Hold the native
  // callback instead of presenting UI or racing CDP with a default answer.
  // The control page and offline captures never have a dialog owner.
  bool OnJSDialog(CefRefPtr<CefBrowser> browser, const CefString&, JSDialogType,
                  const CefString&, const CefString&, CefRefPtr<CefJSDialogCallback> cb,
                  bool& suppress) override {
    if (HoldDialog(browser, cb)) return true;
    suppress = true;
    return false;
  }
  bool OnBeforeUnloadDialog(CefRefPtr<CefBrowser> browser, const CefString&, bool,
                            CefRefPtr<CefJSDialogCallback> cb) override {
    if (!HoldDialog(browser, cb)) cb->Continue(false, "");
    return true;
  }
  void OnResetDialogState(CefRefPtr<CefBrowser> browser) override {
    auto it = pages_.find(browser->GetIdentifier());
    if (it != pages_.end()) it->second.dialog = nullptr;
  }
  void OnDownloadUpdated(CefRefPtr<CefBrowser>, CefRefPtr<CefDownloadItem>,
                         CefRefPtr<CefDownloadItemCallback> cb) override {
    cb->Cancel();
  }
  bool CanDownload(CefRefPtr<CefBrowser>, const CefString&, const CefString&) override {
    return false;
  }
  bool OnBeforePopup(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>, int,
                     const CefString&, const CefString&, cef_window_open_disposition_t,
                     bool, const CefPopupFeatures&, CefWindowInfo&, CefRefPtr<CefClient>&,
                     CefBrowserSettings&, CefRefPtr<CefDictionaryValue>&, bool*) override {
    return true;
  }
  void GetViewRect(CefRefPtr<CefBrowser>, CefRect& r) override { r = CefRect(0, 0, 1280, 800); }
  void OnPaint(CefRefPtr<CefBrowser>, PaintElementType, const RectList&,
               const void*, int, int) override {}

  void OnContextInitialized() override {
    context_ = CefRequestContext::CreateContext(CefRequestContextSettings(), new ContextHandler);
    if (!context_ || context_->IsGlobal() || !context_->GetCachePath().empty() || !Create("")) {
      context_ = nullptr;
      CefQuitMessageLoop();
    }
  }
  void OnLoadEnd(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, int) override {
    if (!frame->IsMain()) return;
    auto it = pages_.find(browser->GetIdentifier());
    if (it == pages_.end() || it->second.observer) return;
    auto& page = it->second;
    page.observer = page.host->AddDevToolsMessageObserver(this);
    if (!page.observer || !page.host->GetRequestContext()->IsSame(context_)) {
      failed_ = true;
      page.host->CloseBrowser(true);
    } else if (page.prefix.empty()) {
      if (!CefPostTask(TID_UI, this)) page.host->CloseBrowser(true);
    } else {
      Emit(page.prefix, "ready");
    }
  }
  bool OnDevToolsMessage(CefRefPtr<CefBrowser> browser, const void* data, size_t size) override {
    auto it = pages_.find(browser->GetIdentifier());
    if (it != pages_.end()) Emit(it->second.prefix, {static_cast<const char*>(data), size});
    return true;
  }
  void Execute() override {
    if (stopping_) return;
    if (!failed_ && Pump() && CefPostDelayedTask(TID_UI, this, 2)) return;
    Stop();
  }
  void OnBeforeClose(CefRefPtr<CefBrowser> browser) override {
    auto it = pages_.find(browser->GetIdentifier());
    if (it == pages_.end()) return;
    auto prefix = it->second.prefix;
    pages_.erase(it);
    if (pages_.empty()) {
      stopping_ = true;
      context_ = nullptr;
      CefQuitMessageLoop();
    } else if (prefix.empty()) {
      Stop();
    } else if (!stopping_) {
      Emit(prefix, "closed");
    }
  }
  bool clean = false;

 private:
  struct Page {
    std::string prefix;
    CefRefPtr<CefBrowserHost> host;
    CefRefPtr<CefRegistration> observer;
    CefRefPtr<CefJSDialogCallback> dialog = nullptr;
  };
  bool HoldDialog(CefRefPtr<CefBrowser> browser, CefRefPtr<CefJSDialogCallback> cb) {
    auto it = pages_.find(browser->GetIdentifier());
    if (stopping_ || OfflineCapture() || it == pages_.end() ||
        it->second.prefix.empty() || !it->second.observer) return false;
    it->second.dialog = cb;
    return true;
  }
  bool Create(const std::string& prefix) {
    CefWindowInfo window;
    window.SetAsWindowless(0);
    window.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
    CefBrowserSettings settings;
    settings.javascript_access_clipboard = STATE_DISABLED;
    settings.javascript_dom_paste = STATE_DISABLED;
    settings.javascript_close_windows = STATE_DISABLED;
    auto browser = CefBrowserHost::CreateBrowserSync(window, this,
        OfflineCapture() ? kCaptureRoot : "about:blank", settings, nullptr, context_);
    if (!browser) return false;
    pages_.emplace(browser->GetIdentifier(), Page{prefix, browser->GetHost(), nullptr});
    return true;
  }
  void Stop() {
    if (stopping_) return;
    stopping_ = true;
    std::vector<CefRefPtr<CefBrowserHost>> hosts;
    for (auto& entry : pages_) hosts.push_back(entry.second.host);
    for (auto& host : hosts) host->CloseBrowser(true);
  }
  void Emit(const std::string& prefix, std::string_view message) {
    if (message.size() >= kLimit || output_.size() + prefix.size() + message.size() >= kLimit) {
      failed_ = true;
      return;
    }
    output_.append(prefix);
    output_.append(message);
    output_.push_back('\0');
  }
  // The root page keeps the legacy untagged channel. Only the trusted parent
  // can allocate child channels, never a renderer or an offline capture.
  bool Dispatch(std::string_view msg) {
    std::string prefix;
    if (msg.starts_with('@')) {
      auto end = msg.find(':');
      if (OfflineCapture() || end < 2 || end > 21 || msg.find_first_not_of("0123456789", 1) != end)
        return false;
      prefix = msg.substr(0, end + 1);
      msg.remove_prefix(end + 1);
    }
    for (auto& entry : pages_) {
      auto& page = entry.second;
      if (prefix != page.prefix) continue;
      if (!prefix.empty() && msg == "close") {
        page.host->CloseBrowser(true);
        return true;
      }
      return page.observer && msg.starts_with('{') && page.host->SendDevToolsMessage(msg.data(), msg.size());
    }
    if (!prefix.empty() && msg == "open") {
      if (pages_.size() >= 16 || !Create(prefix)) Emit(prefix, "closed");
      return true;
    }
    return !prefix.empty();  // Late command for an already closed tab.
  }
  bool Pump() {
    if (!pipe_.Flush(output_, sent_)) return false;
    char chunk[16384];
    int n = pipe_.Read(chunk, sizeof(chunk));
    if (n < 0) return n == Pipe::kWouldBlock;
    if (!n) {
      clean = input_.empty();
      return false;
    }
    for (int i = 0; i < n; ++i) {
      if (chunk[i]) {
        if (input_.size() >= kLimit) return false;
        input_.push_back(chunk[i]);
      } else {
        if (!Dispatch(input_))
          return false;
        input_.clear();
      }
    }
    return !failed_;
  }
  Pipe pipe_;
  CefRefPtr<CefRequestContext> context_;
  std::map<int, Page> pages_;
  bool stopping_ = false;
  std::string input_, output_;
  size_t sent_ = 0;
  bool failed_ = false;
  IMPLEMENT_REFCOUNTING(Host);
};
}  // namespace
