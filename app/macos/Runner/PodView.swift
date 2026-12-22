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
  private let channel: FlutterMethodChannel?
  private let onMessage: ((String) -> Void)?
  private var pendingSnapshot: FlutterResult?
  private var html: String?
  private var browser: WKWebView?
  private var closed = false
  private var allowShell = false
  private var allowFrame = true
  private var committed = false

  init(channel: FlutterMethodChannel, html: String?) {
    self.channel = channel
    onMessage = nil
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

  // A capture owns a fresh browser and never enters a window or Flutter's view tree.
  init(html: String, size: CGSize, dark: Bool, onMessage: @escaping (String) -> Void) {
    channel = nil
    self.onMessage = onMessage
    self.html = html
    super.init(frame: CGRect(origin: .zero, size: size))
    appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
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
    channel?.setMethodCallHandler(nil)
    browser?.configuration.userContentController.removeScriptMessageHandler(forName: "UnumCapsule")
    browser?.navigationDelegate = nil
    browser?.uiDelegate = nil
    browser?.stopLoading()
    browser?.removeFromSuperview()
    browser = nil
    finishSnapshot(FlutterError(code: "stopped", message: nil, details: nil))
  }

  private func stop() {
    guard !closed else { return }
    detach()
    channel?.invokeMethod("stopped", arguments: nil)
    onMessage?("stopped")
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
      if self.channel != nil {
        view.autoresizingMask = [.width, .height]
      } else {
        view.appearance = self.appearance
      }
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
    if let onMessage = onMessage {
      if text == "stopped" { return stop() }
      onMessage(text)
    } else {
      channel?.invokeMethod("message", arguments: text)
    }
  }

  func reply(_ value: String) {
    guard !closed, committed, let view = browser else { return stop() }
    view.evaluateJavaScript("window.unumCapsuleReply('\(value)'); void 0") { [weak self] _, error in
      if error != nil { self?.stop() }
    }
  }

  private func finishSnapshot(_ value: Any) {
    let completion = pendingSnapshot
    pendingSnapshot = nil
    completion?(value)
  }

  func snapshot(_ result: @escaping FlutterResult) {
    guard channel == nil, committed, !closed, pendingSnapshot == nil, let view = browser else {
      return result(FlutterError(code: "unavailable", message: nil, details: nil))
    }
    pendingSnapshot = result
    let config = WKSnapshotConfiguration()
    config.rect = view.bounds
    config.afterScreenUpdates = true
    let size = view.bounds.size
    view.takeSnapshot(with: config) { [weak self] image, error in
      guard let self = self, !self.closed else { return }
      guard error == nil, let image = image, let jpeg = Self.jpeg(image, size: size) else {
        return self.stop()
      }
      self.finishSnapshot(FlutterStandardTypedData(bytes: jpeg))
    }
  }

  // WKWebView can return a Retina representation. Encode exactly one pixel per CSS point.
  private static func jpeg(_ image: NSImage, size: CGSize) -> Data? {
    guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width),
      pixelsHigh: Int(size.height), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
      isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
      let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    image.draw(in: CGRect(origin: .zero, size: size), from: .zero, operation: .copy, fraction: 1)
    NSGraphicsContext.restoreGraphicsState()
    return bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.88])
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

@MainActor
final class CapsuleCapture {
  private let channel: FlutterMethodChannel
  private var active: (id: String, view: PodView)?

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "net.tinyrack.unum/capsule-capture", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else { return result(FlutterMethodNotImplemented) }
      self.handle(call, result)
    }
  }

  deinit {
    MainActor.assumeIsolated {
      channel.setMethodCallHandler(nil)
      active?.view.detach()
    }
  }

  private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    if call.method == "supported" { return result(true) }
    let invalid = FlutterError(code: "arguments", message: "Invalid capture arguments", details: nil)
    guard let args = call.arguments as? [String: Any], let id = args["id"] as? String,
          !id.isEmpty else { return result(invalid) }
    if call.method == "start" {
      guard active == nil else {
        return result(FlutterError(code: "busy", message: "Capture already active", details: nil))
      }
      guard let html = args["html"] as? String, !html.isEmpty,
            let width = args["width"] as? Int, (1...4096).contains(width),
            let height = args["height"] as? Int, (1...4096).contains(height),
            let dark = args["dark"] as? Bool else { return result(invalid) }
      let size = CGSize(width: width, height: height)
      let view = PodView(html: html, size: size, dark: dark) { [weak self] text in
        guard let self = self, self.active?.id == id else { return }
        if text == "stopped" { self.active = nil }
        self.channel.invokeMethod("message", arguments: ["id": id, "data": text])
      }
      active = (id, view)
      result(nil)
      view.start()
      return
    }
    if call.method == "stop" {
      if active?.id == id {
        let view = active?.view
        active = nil
        view?.detach()
      }
      return result(nil)
    }
    guard let session = active, session.id == id else {
      return result(FlutterError(code: "stopped", message: "Inactive capture", details: nil))
    }
    switch call.method {
    case "reply":
      guard let data = validatedReply(args["data"]) else { return result(invalid) }
      session.view.reply(data)
      result(nil)
    case "snapshot": session.view.snapshot(result)
    default: result(FlutterMethodNotImplemented)
    }
  }
}
