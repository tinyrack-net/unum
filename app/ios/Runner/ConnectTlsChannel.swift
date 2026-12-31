import Flutter
import UIKit
import UserNotifications
import CryptoKit
import Foundation

final class ConnectTlsChannel: NSObject, FlutterPlugin {
  private let queue = DispatchQueue(label: "net.tinyrack.unum.connect_tls")
  private let identity: ConnectIdentity?
  private let store: ConnectVault?
  private var sessions = [String: ConnectTLS]()
  private var relays = [String: ConnectRelay]()
  private let brokerEngine = UUID()
  private var providerObserver: NSObjectProtocol?
  private var tapObserver: NSObjectProtocol?
  private var detached = false // main thread only

  init(identity: ConnectIdentity?, store: ConnectVault?) {
    self.identity = identity; self.store = store
  }
  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(name: "net.tinyrack.unum/connect_tls", binaryMessenger: registrar.messenger())
    // No software key fallback or ephemeral token storage.
    let plugin = ConnectTlsChannel(identity: ConnectIdentityProvider(), store: ConnectVault.shared)
    plugin.tapObserver = NotificationCenter.default.addObserver(
      forName: ConnectTapInbox.changed, object: nil, queue: .main
    ) { [weak plugin] _ in
      guard let plugin = plugin, !plugin.detached else { return }
      channel.invokeMethod("pushTapAvailable", arguments: nil)
    }
    plugin.providerObserver = NotificationCenter.default.addObserver(
      forName: PushProvider.changed, object: nil, queue: .main
    ) { [weak plugin] _ in
      guard let plugin = plugin, !plugin.detached else { return }
      channel.invokeMethod("brokerTokenChanged", arguments: nil)
    }
    registrar.publish(plugin)
    registrar.addMethodCallDelegate(plugin, channel: channel)
  }
  func detachFromEngine(for registrar: FlutterPluginRegistrar) {
    detached = true
    if let observer = providerObserver { NotificationCenter.default.removeObserver(observer); providerObserver = nil }
    if let observer = tapObserver { NotificationCenter.default.removeObserver(observer); tapObserver = nil }
    queue.async {
      self.store?.cancelBroker(engine: self.brokerEngine)
      self.sessions.removeAll()
      let active = self.relays; self.relays.removeAll()
      active.values.forEach { $0.close() }
    }
  }
  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard !detached else { return }
    if call.method == "deviceModel" {
      result(UIDevice.current.model)
      return
    }
    queue.async {
      if ["brokerAvailable", "brokerAuthorized", "updateBroker", "requestBrokerPermission", "prepareBroker", "commitBroker",
          "brokerState", "clearBroker", "consumeBrokerTap"].contains(call.method) {
        self.handleBroker(call, result: result); return
      }
      if ["changeSessionPush", "consumePushTap", "pushRegistrationStatus", "pushAvailable",
          "requestPushPermission", "configurePush", "disablePush"].contains(call.method) {
        DispatchQueue.main.async { if !self.detached { result(FlutterMethodNotImplemented) } }
        return
      }
      if ["openRelay", "readRelay", "writeRelay", "closeRelay"].contains(call.method) {
        self.handleRelay(call, result: result); return
      }
      let reply: Any?
      do {
        reply = try self.performCall(call) {
          try DispatchQueue.main.sync {
            guard !self.detached else { throw ConnectFailure.invalid }
            result(true)
          }
        }
        if call.method == "acceptStored" { return }
      }
      catch ConnectVault.Session.ResponseError.rejected {
        reply = FlutterError(code: "connect_session_rejected", message: "Session rejected", details: nil)
      }
      catch ConnectVault.Session.ResponseError.temporary {
        reply = FlutterError(code: "connect_session_unavailable", message: "Temporary session error", details: nil)
      }
      catch ConnectFailure.unavailable where call.method != "openSession" {
        reply = FlutterError(code: "unsupported", message: "Protected Connect dependencies unavailable", details: nil)
      }
      catch { reply = FlutterError(code: "connect_tls", message: "Connect TLS operation failed", details: nil) }
      DispatchQueue.main.async { if !self.detached { result(reply) } }
    }
  }
  private func handleRelay(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    func respond(_ reply: ConnectRelay.Reply, id: String) {
      if relays[id]?.closed == true { relays.removeValue(forKey: id) }
      DispatchQueue.main.async {
        guard !self.detached else { return }
        switch reply {
        case .opened: result(id)
        case .done: result(nil)
        case .bytes(let bytes): result(FlutterStandardTypedData(bytes: bytes))
        case .failed: result(FlutterError(code: "connect_relay", message: "Relay operation failed", details: nil))
        }
      }
    }
    do {
      guard let args = call.arguments as? [String: Any] else { throw ConnectFailure.invalid }
      let keys = Set(args.keys)
      if call.method == "openRelay" {
        guard keys == ["serverId", "serverCertSha256", "accountId", "sessionId"], relays.count < 8,
              let store = store, let identity = identity else { throw ConnectFailure.invalid }
        let registration = try store.resume(ConnectScope(args), account: ConnectScope.identifier(args["accountId"]),
                                            session: ConnectScope.identifier(args["sessionId"]))
        let existing = try identity.existing(registration)
        guard Data(SHA256.hash(data: existing.leaf)) == registration.device else { throw ConnectFailure.invalid }
        let id = UUID().uuidString.lowercased()
        let relay = ConnectRelay(registration, transport: NativeRelayTransport(queue: queue))
        relays[id] = relay
        relay.open { respond($0, id: id) }
        return
      }
      let id = try ConnectScope.identifier(args["id"])
      guard let relay = relays[id] else { throw ConnectFailure.invalid }
      switch call.method {
      case "closeRelay" where keys == ["id"]:
        relays.removeValue(forKey: id); relay.close(); respond(.done, id: id)
      case "readRelay" where keys == ["id"]:
        relay.read { respond($0, id: id) }
      case "writeRelay" where keys == ["id", "data"]:
        guard let data = args["data"] as? FlutterStandardTypedData, data.type == .uInt8 else { throw ConnectFailure.invalid }
        relay.write(data.data) { respond($0, id: id) }
      default: throw ConnectFailure.invalid
      }
    } catch { respond(.failed, id: "") }
  }
  private func response(_ step: ConnectStep) -> [String: Any] {
    var value: [String: Any] = ["ready": step.ready, "outbound": FlutterStandardTypedData(bytes: step.outbound),
     "plaintext": FlutterStandardTypedData(bytes: step.plaintext)]
    if let status = step.pushResult { value["pushResult"] = status }
    return value
  }
  private func performCall(_ call: FlutterMethodCall, acknowledge: () throws -> Void) throws -> Any? {
    guard let args = call.arguments as? [String: Any] else { throw ConnectFailure.invalid }
    let keys = Set(args.keys)
    switch call.method {
    case "restoreSession":
      guard keys.isEmpty else { throw ConnectFailure.invalid }
      guard let store = store, let identity = identity else { return nil }
      return store.restore { Data(SHA256.hash(data: try identity.existing($0).leaf)) }
    case "rememberSession":
      guard keys == ["serverId", "serverCertSha256", "accountId", "sessionId", "deviceFingerprint", "directOrigin", "remote"],
            let fingerprint = args["deviceFingerprint"] as? String,
            args["directOrigin"] is NSNull || args["directOrigin"] is String,
            let remote = args["remote"] as? NSNumber, CFGetTypeID(remote) == CFBooleanGetTypeID()
      else { throw ConnectFailure.invalid }
      guard let store = store, let identity = identity else { throw ConnectFailure.unavailable }
      try store.remember(ConnectScope(args), account: ConnectScope.identifier(args["accountId"]),
                         session: ConnectScope.identifier(args["sessionId"]), fingerprint: fingerprint,
                         directOrigin: args["directOrigin"] as? String, remote: remote.boolValue) {
        Data(SHA256.hash(data: try identity.existing($0).leaf))
      }
      return true
    case "clearSession":
      guard keys == ["serverId", "serverCertSha256", "accountId", "sessionId"] else { throw ConnectFailure.invalid }
      guard let store = store else { throw ConnectFailure.unavailable }
      try store.clear(ConnectScope(args), account: ConnectScope.identifier(args["accountId"]),
                      session: ConnectScope.identifier(args["sessionId"]))
      return nil
    case "openSession":
      guard keys == ["serverId", "serverCertSha256", "accountId", "sessionId"], sessions.count < 8
      else { throw ConnectFailure.invalid }
      let scope = try ConnectScope(args)
      guard let identity = identity, let store = store else { throw ConnectFailure.unavailable }
      let session = try store.resume(scope, account: ConnectScope.identifier(args["accountId"]),
                                     session: ConnectScope.identifier(args["sessionId"]))
      let existing = try identity.existing(session)
      guard Data(SHA256.hash(data: existing.leaf)) == session.device else { throw ConnectFailure.invalid }
      let tls = ConnectTLS(session: session)
      var reply = try response(tls.open(scope, key: existing.key, leaf: existing.leaf))
      let id = UUID().uuidString.lowercased()
      sessions[id] = tls
      reply["certificate"] = FlutterStandardTypedData(bytes: existing.leaf)
      reply["id"] = id
      return reply
    case "open":
      guard keys == ["serverId", "serverCertSha256", "create"], sessions.count < 8,
            let create = args["create"] as? NSNumber, CFGetTypeID(create) == CFBooleanGetTypeID() else { throw ConnectFailure.invalid }
      let scope = try ConnectScope(args)
      guard let identity = identity, let store = store else { throw ConnectFailure.unavailable }
      let started = store.begin()
      // A server + pin alone cannot select an accepted registration.
      guard create.boolValue else { throw ConnectFailure.unavailable }
      let enrollment = try identity.candidate(scope)
      let leaf = enrollment.leaf, key = enrollment.key
      let writer: ConnectStore
      do { writer = try store.bind(scope, device: Data(SHA256.hash(data: leaf)), since: started) }
      catch { try enrollment.discard(); throw error }
      let tls = ConnectTLS(scope, store: writer, enrollment: enrollment)
      var reply = try response(tls.open(scope, key: key, leaf: leaf))
      let id = UUID().uuidString.lowercased()
      sessions[id] = tls
      reply["certificate"] = FlutterStandardTypedData(bytes: leaf)
      reply["id"] = id
      return reply
    case "acceptStored":
      let id = try ConnectScope.identifier(args["id"])
      guard let tls = sessions.removeValue(forKey: id), keys == ["id", "sessionId", "accountId"] else { throw ConnectFailure.invalid }
      try tls.accept(session: ConnectScope.identifier(args["sessionId"]),
                          account: ConnectScope.identifier(args["accountId"]), acknowledge: acknowledge)
      sessions[id] = tls
      return nil
    case "receive", "write", "close":
      let id = try ConnectScope.identifier(args["id"])
      let tls = sessions.removeValue(forKey: id)
      if call.method == "close" && keys == ["id"] { return nil }
      guard call.method != "close", keys == ["id", "data"], let tls = tls,
            let data = args["data"] as? FlutterStandardTypedData, data.type == .uInt8 else { throw ConnectFailure.invalid }
      let reply: [String: Any]
      do { reply = try response(tls.step(data.data, writing: call.method == "write")) }
      catch ConnectFailure.unavailable where tls.isActivation { throw ConnectFailure.invalid }
      sessions[id] = tls
      return reply
    case "forgetDevice", "forgetUser":
      let device = call.method == "forgetDevice"
      let field = device ? "sessionId" : "accountId"
      guard keys == ["serverId", "serverCertSha256", field] else { throw ConnectFailure.invalid }
      let scope = try ConnectScope(args)
      let id = try ConnectScope.identifier(args[field])
      guard let store = store else { throw ConnectFailure.unavailable }
      if device { try store.forget(scope, session: id) } else { try store.forget(scope, account: id) }
      return nil
    default: return FlutterMethodNotImplemented
    }
  }
}

extension ConnectTlsChannel {
  private func handleBroker(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    func finish(_ value: Any?) {
      DispatchQueue.main.async { if !self.detached { result(value) } }
    }
    func authorized(_ action: @escaping (Bool) -> Void) {
      UNUserNotificationCenter.current().getNotificationSettings { settings in
        let allowed = settings.authorizationStatus == .authorized && settings.alertSetting == .enabled
        self.queue.async { action(allowed) }
      }
    }
    let empty: Any? = ["prepareBroker", "brokerState", "consumeBrokerTap"].contains(call.method) ? nil : false
    guard var args = call.arguments as? [String: Any] else { finish(empty); return }
    if call.method == "brokerAvailable" { finish(args.isEmpty && PushProvider.configured); return }
    guard let store = store, PushProvider.configured || call.method == "clearBroker" else { finish(empty); return }
    do {
      switch call.method {
      case "brokerAuthorized":
        guard args.isEmpty else { finish(false); return }
        authorized { finish($0) }
      case "updateBroker":
        authorized { allowed in
          do { try store.updateBroker(args, authorized: allowed); finish(true) }
          catch { finish(false) }
        }
      case "requestBrokerPermission":
        guard args.isEmpty else { finish(false); return }
        DispatchQueue.main.async {
          guard !self.detached else { return }
          UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, error in
            guard granted, error == nil else { finish(false); return }
            authorized { finish($0) }
          }
        }
      case "prepareBroker":
        let engine = brokerEngine
        let id = try store.beginBroker(args, engine: engine)
        queue.asyncAfter(deadline: .now() + 120) { store.cancelBroker(engine: engine, id: id) }
        func fail() { store.cancelBroker(engine: engine, id: id); finish(nil) }
        authorized { allowed in
          guard allowed else { fail(); return }
          DispatchQueue.main.async {
            guard !self.detached, store.activeBroker(id, prepared: false) else { fail(); return }
            PushProvider.shared.request(id) { token in
              guard let token = token else { fail(); return }
              authorized { allowed in
                guard let (ascii, der) = try? store.prepareBroker(id, token: token, authorized: allowed,
                                                                generate: BrokerEnvelope.ephemeral) else { fail(); return }
                DispatchQueue.main.async {
                  guard !self.detached else { return }
                  guard store.activeBroker(id, prepared: true) else { result(nil); return }
                  result(["attempt": id.uuidString.lowercased(), "provider": "apns",
                          "token": FlutterStandardTypedData(bytes: ascii), "publicKey": FlutterStandardTypedData(bytes: der)])
                }
              }
            }
          }
        }
      case "commitBroker":
        guard let wrapped = args["wrappedKey"] as? FlutterStandardTypedData, wrapped.type == .uInt8,
              wrapped.data.count == 256 else { finish(false); return }
        args["wrappedKey"] = wrapped.data
        authorized { allowed in
          do { try store.commitBroker(args, engine: self.brokerEngine, authorized: allowed); finish(true) }
          catch { finish(false) }
        }
      case "brokerState": finish(try store.brokerState(PushSession(args)))
      case "clearBroker": try store.clearBroker(PushSession(args)); finish(true)
      case "consumeBrokerTap":
        let scope = try PushSession(args)
        guard let id = ConnectTapInbox.shared.pop() else { finish(nil); return }
        authorized { allowed in finish(try? store.consumeBrokerTap(id, scope: scope, authorized: allowed)) }
      default: finish(empty)
      }
    } catch { finish(empty) }
  }
}
