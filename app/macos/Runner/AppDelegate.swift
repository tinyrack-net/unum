import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  override func applicationDidFinishLaunching(_ notification: Notification) {
    // SMAppService launches the main bundle without custom command-line flags.
    // Only hide an actual login launch, never a Finder or Dock launch.
    if let event = NSAppleEventManager.shared().currentAppleEvent,
       event.eventID == kAEOpenApplication,
       event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem {
      (mainFlutterWindow as? MainFlutterWindow)?.startedAtLogin()
    }
  }

  override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    (mainFlutterWindow as? MainFlutterWindow)?.showUnum()
    return false
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return (mainFlutterWindow as? MainFlutterWindow)?.keepsRunning != true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}
