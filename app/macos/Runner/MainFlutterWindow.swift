import Cocoa
import FlutterMacOS
import UserNotifications
import ServiceManagement

class MainFlutterWindow: NSWindow {
  private var capture: CapsuleCapture?
  private var alerts: SystemAlerts?
  private var menuBar: MenuBar?
  fileprivate var loginLaunch = false
  var keepsRunning: Bool { menuBar?.enabled == true }

  func startedAtLogin() {
    loginLaunch = true
    if keepsRunning { orderOut(nil) }
  }

  func showUnum() {
    loginLaunch = false
    if isMiniaturized { deminiaturize(nil) }
    makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  // Keep the Flutter view and its engine alive. Explicit Quit goes through
  // FlutterAppDelegate's exit request instead, including when already hidden.
  override func close() {
    if keepsRunning {
      orderOut(nil)
    } else {
      super.close()
    }
  }

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    // Keep AppKit's traffic lights and fullscreen behaviour. An empty unified
    // toolbar gives the buttons their native sidebar position, while the
    // transparent titlebar passes clicks through to Flutter's header actions.
    styleMask.insert(.fullSizeContentView)
    titleVisibility = .hidden
    titlebarAppearsTransparent = true
    titlebarSeparatorStyle = .none
    toolbar = NSToolbar(identifier: "Unum")
    toolbarStyle = .unified
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)
    menuBar = MenuBar(window: self, messenger: flutterViewController.engine.binaryMessenger)
    let registrar = flutterViewController.registrar(forPlugin: "UnumCapsule")
    registrar.register(PodViewFactory(messenger: registrar.messenger), withId: PodViewFactory.type)
    capture = CapsuleCapture(messenger: registrar.messenger)
    alerts = SystemAlerts(messenger: flutterViewController.engine.binaryMessenger)

    super.awakeFromNib()
  }
}

// Local notifications only. Never request authorization on launch or delivery.
private final class SystemAlerts: NSObject, UNUserNotificationCenterDelegate {
  private let center = UNUserNotificationCenter.current()
  private let channel: FlutterMethodChannel

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "net.tinyrack.unum/alerts", binaryMessenger: messenger)
    super.init()
    center.delegate = self
    center.setNotificationCategories([
      UNNotificationCategory(identifier: "activity", actions: [], intentIdentifiers: [],
                             options: [.customDismissAction])
    ])
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result)
    }
  }

  private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    switch call.method {
    case "requestPermission":
      center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
        DispatchQueue.main.async { result(granted) }
      }
    case "show":
      guard let args = call.arguments as? [String: Any], let token = args["token"] as? Int,
            let title = args["title"] as? String, let body = args["body"] as? String else {
        result(FlutterError(code: "arguments", message: "Invalid alert", details: nil))
        return
      }
      let content = UNMutableNotificationContent()
      content.categoryIdentifier = "activity"
      content.title = title
      content.body = body
      content.sound = .default
      let request = UNNotificationRequest(identifier: String(token), content: content, trigger: nil)
      center.add(request) { error in
        DispatchQueue.main.async {
          result(error.map { FlutterError(code: "delivery", message: $0.localizedDescription, details: nil) })
        }
      }
    case "dismiss":
      if let token = call.arguments as? Int {
        center.removePendingNotificationRequests(withIdentifiers: [String(token)])
        center.removeDeliveredNotifications(withIdentifiers: [String(token)])
      }
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                              withCompletionHandler completion: @escaping (UNNotificationPresentationOptions) -> Void) {
    completion([.banner, .list, .sound])
  }

  func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                              withCompletionHandler completion: @escaping () -> Void) {
    DispatchQueue.main.async {
      defer { completion() }
      guard let token = Int(response.notification.request.identifier) else { return }
      let clicked = response.actionIdentifier == UNNotificationDefaultActionIdentifier
      self.channel.invokeMethod(clicked ? "click" : "closed", arguments: token)
    }
  }
}

/// Owned by the primary window, independent of the current Flutter route.
private final class MenuBar: NSObject {
  private weak var window: MainFlutterWindow?
  private let channel: FlutterMethodChannel
  private var item: NSStatusItem?
  var enabled: Bool { item != nil }

  init(window: MainFlutterWindow, messenger: FlutterBinaryMessenger) {
    self.window = window
    channel = FlutterMethodChannel(name: "net.tinyrack.unum/menu", binaryMessenger: messenger)
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { return result(FlutterMethodNotImplemented) }
      switch call.method {
      case "update":
        guard let labels = call.arguments as? [String: String] else {
          return result(FlutterError(code: "labels", message: nil, details: nil))
        }
        self.update(labels)
        result(nil)
      case "loginStatus", "setLogin":
        if #available(macOS 13.0, *) {
          self.login(call, result)
        } else {
          result("unsupported")
        }
      default: result(FlutterMethodNotImplemented)
      }
    }
  }

  @available(macOS 13.0, *)
  private func login(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    let service = SMAppService.mainApp
    do {
      if call.method == "setLogin", let enable = call.arguments as? Bool {
        if enable && service.status == .notRegistered { try service.register() }
        if !enable && service.status != .notRegistered { try service.unregister() }
      }
      switch service.status {
      case .enabled: result("enabled")
      case .requiresApproval: result("approval")
      case .notRegistered: result("disabled")
      default: result("unsupported")
      }
    } catch {
      result(FlutterError(code: "login", message: error.localizedDescription, details: nil))
    }
  }

  private func update(_ labels: [String: String]) {
    let settings = (labels["settings"] ?? "") + "…"
    if let preferences = NSApp.mainMenu?.items.first?.submenu?.items.first(where: { $0.keyEquivalent == "," }) {
      preferences.title = settings
      preferences.target = self
      preferences.action = #selector(showSettings)
    }
    NSApp.windowsMenu?.items.first(where: { $0.keyEquivalent == "w" })?.title = labels["close"] ?? ""
    guard let open = labels["open"], let quit = labels["quit"] else {
      if let item {
        NSStatusBar.system.removeStatusItem(item)
        self.item = nil
        if window?.isVisible == false { window?.showUnum() }
      }
      window?.loginLaunch = false
      return
    }
    if item == nil {
      let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
      let image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: "Unum")
      image?.isTemplate = true
      status.button?.image = image
      status.button?.toolTip = "Unum"
      item = status
      if window?.loginLaunch == true { window?.orderOut(nil) }
    }
    let menu = NSMenu()
    func add(_ title: String, _ action: Selector?, _ key: String = "") {
      let entry = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
      entry.target = self
    }
    add(open, #selector(show))
    menu.addItem(.separator())
    if let server = labels["server"] { add(server, nil) }
    if let computer = labels["computer"] { add(computer, nil) }
    menu.addItem(.separator())
    add(settings, #selector(showSettings), ",")
    menu.addItem(.separator())
    add(quit, #selector(terminate), "q")
    item?.menu = menu
  }

  @objc private func show() { window?.showUnum() }
  @objc private func showSettings() {
    show()
    channel.invokeMethod("settings", arguments: nil)
  }
  @objc private func terminate() { NSApp.terminate(nil) }
}
