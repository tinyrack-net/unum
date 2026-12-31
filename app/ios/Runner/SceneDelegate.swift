import Flutter
import UIKit

class SceneDelegate: FlutterSceneDelegate {
  override func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
                      options connectionOptions: UIScene.ConnectionOptions) {
    if let response = connectionOptions.notificationResponse { AppDelegate.captureConnectTap(response) }
    super.scene(scene, willConnectTo: session, options: connectionOptions)
  }
}
