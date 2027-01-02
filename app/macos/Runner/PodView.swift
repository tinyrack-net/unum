import Cocoa
import FlutterMacOS
import WebKit

final class PodViewFactory: NSObject, FlutterPlatformViewFactory {
  static let type = "net.tinyrack.unum/capsule"
  private let messenger: FlutterBinaryMessenger

  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
  }

  func createArgsCodec() -> (FlutterMessageCodec & NSObjectProtocol)? {
    FlutterStandardMessageCodec.sharedInstance()
  }

  func create(withViewIdentifier viewId: Int64, arguments args: Any?) -> NSView {
    let channel = FlutterMethodChannel(name: "\(Self.type)/\(viewId)", binaryMessenger: messenger)
    return PodView(channel: channel, html: (args as? [String: Any])?["html"] as? String)
  }
}

// WKUserContentController retains its handler. Never let it retain the platform view.
private final class PodMessages: NSObject, WKScriptMessageHandler {
  weak var owner: PodView?

  func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
    guard message.frameInfo.isMainFrame, let text = message.body as? String else { return }
    owner?.receive(text)
  }
}

final class PodView: NSView, WKNavigationDelegate, WKUIDelegate {
  private let channel: FlutterMethodChannel
  private var html: String?
  private var browser: WKWebView?
  private var closed = false
  private var allowShell = false
  private var allowFrame = true
  private var committed = false

  init(channel: FlutterMethodChannel, html: String?) {
    self.channel = channel
    self.html = html
    super.init(frame: .zero)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else { return result(FlutterMethodNotImplemented) }
      switch call.method {
      case "start": self.start()
      case "reply":
        guard let value = validatedReply(call.arguments) else {
          return result(FlutterError(code: "arguments", message: "Invalid base64", details: nil))
        }
        self.reply(value)
      case "close": self.detach()
      default: return result(FlutterMethodNotImplemented)
      }
      result(nil)
    }
  }

  required init?(coder: NSCoder) { return nil }

  // FlutterMacOS disposes platform views by releasing the NSView.
  deinit {
    MainActor.assumeIsolated { detach() }
  }

  func detach() {
    guard !closed else { return }
    closed = true
    html = nil
    channel.setMethodCallHandler(nil)
    browser?.configuration.userContentController.removeScriptMessageHandler(forName: "UnumCapsule")
    browser?.navigationDelegate = nil
    browser?.uiDelegate = nil
    browser?.stopLoading()
    browser?.removeFromSuperview()
    browser = nil
  }

  private func stop() {
    guard !closed else { return }
    detach()
    channel.invokeMethod("stopped", arguments: nil)
  }

  func start() {
    guard !closed, let shell = html, !shell.isEmpty else { return stop() }
    html = nil
    let rules = #"[{"trigger":{"url-filter":"^[a-z][a-z0-9+.-]*://"},"action":{"type":"block"}}]"#
    WKContentRuleListStore.default().compileContentRuleList(
      forIdentifier: "net.tinyrack.unum.capsule.offline.v1", encodedContentRuleList: rules
    ) { [weak self] list, error in
      guard let self = self, !self.closed else { return }
      guard let list = list, error == nil else { return self.stop() }
      let config = WKWebViewConfiguration()
      config.websiteDataStore = .nonPersistent()
      config.preferences.javaScriptCanOpenWindowsAutomatically = false
      let messages = PodMessages()
      messages.owner = self
      config.userContentController.add(list)
      config.userContentController.add(messages, name: "UnumCapsule")
      let view = WKWebView(frame: self.bounds, configuration: config)
      view.autoresizingMask = [.width, .height]
      view.navigationDelegate = self
      view.uiDelegate = self
      self.addSubview(view)
      self.browser = view
      self.allowShell = true
      if view.loadHTMLString(shell, baseURL: nil) == nil { self.stop() }
    }
  }

  func receive(_ text: String) {
    guard !closed, committed else { return }
    channel.invokeMethod("message", arguments: text)
  }

  func reply(_ value: String) {
    guard !closed, committed, let view = browser else { return stop() }
    view.evaluateJavaScript("window.unumCapsuleReply('\(value)'); void 0") { [weak self] _, error in
      if error != nil { self?.stop() }
    }
  }

  func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
               decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
    let url = action.request.url?.absoluteString
    if !closed, !action.shouldPerformDownload, let target = action.targetFrame, action.navigationType == .other {
      if target.isMainFrame, allowShell, url == "about:blank" {
        allowShell = false
        return decisionHandler(.allow)
      }
      if !target.isMainFrame, !allowShell, allowFrame, url == "about:srcdoc" {
        allowFrame = false
        return decisionHandler(.allow)
      }
    }
    decisionHandler(.cancel)
    stop()
  }

  func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
    guard !committed, webView.url?.absoluteString == "about:blank" else { return stop() }
    committed = true
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    stop()
  }

  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
               withError error: Error) {
    stop()
  }

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { stop() }

  func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
               for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
    nil
  }

  func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
               initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor ([URL]?) -> Void) {
    completionHandler(nil)
  }

  func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
               initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
               decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
    decisionHandler(.deny)
  }
}

// Only the canonical base64 alphabet may enter the single-quoted JS literal.
private func validatedReply(_ argument: Any?) -> String? {
  guard let value = argument as? String, let bytes = Data(base64Encoded: value),
        bytes.base64EncodedString() == value else { return nil }
  return value
}
