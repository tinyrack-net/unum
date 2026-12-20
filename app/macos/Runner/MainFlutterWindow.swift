import Cocoa
import FlutterMacOS
import UserNotifications

class MainFlutterWindow: NSWindow {
  private var alerts: SystemAlerts?

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)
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
