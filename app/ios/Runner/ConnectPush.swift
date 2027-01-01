import Foundation
import CoreFoundation
import CryptoKit
#if os(iOS)
import Security
import UIKit
#endif

// The OS can report the same response through both a scene connection and
// the notification center. Keep only an opaque handle while Flutter starts.
final class ConnectTapInbox {
  static let shared = ConnectTapInbox()
  static let changed = Notification.Name("net.tinyrack.unum.connect.tap")
  private let lock = NSLock()
  private var pending: UUID?

  func offer(_ id: UUID) {
    lock.lock()
    let changed = pending != id
    pending = id
    lock.unlock()
    if changed { NotificationCenter.default.post(name: Self.changed, object: self) }
  }

  func pop() -> UUID? {
    lock.lock(); defer { lock.unlock() }
    defer { pending = nil }
    return pending
  }
}

extension PushSession {
  static let fields: Set<String> = ["serverId", "accountId", "sessionId"]
  init(_ args: [String: Any], extra: Set<String> = []) throws {
    guard Set(args.keys) == Self.fields.union(extra) else { throw ConnectFailure.invalid }
    guard let text = args["accountId"] as? String, text.utf8.count == 36, let account = UUID(uuidString: text),
          account.uuidString.lowercased() == text else { throw ConnectFailure.invalid }
    self.init(server: try Self.uuid(args["serverId"]), account: account,
              session: try Self.uuid(args["sessionId"]))
  }
  static func uuid(_ value: Any?) throws -> UUID {
    guard let id = UUID(uuidString: try ConnectScope.identifier(value)) else { throw ConnectFailure.invalid }
    return id
  }
  func matches(_ item: SharedPushItem) -> Bool {
    server == item.server && account == item.account && session == item.session
  }
}

// The private half is captured by the decrypt operation only. Neither half is
// part of a login identity, a Relay grant, or a persistent Keychain item.
struct BrokerEnvelope {
  let publicKey: Data
  let open: (Data) throws -> Data
  #if os(iOS)
  static func ephemeral() throws -> Self {
    let attributes: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
                                     kSecAttrKeySizeInBits as String: 2048,
                                     kSecAttrIsPermanent as String: false]
    guard let secret = SecKeyCreateRandomKey(attributes as CFDictionary, nil),
          SecKeyIsAlgorithmSupported(secret, .decrypt, .rsaEncryptionOAEPSHA256),
          let pub = SecKeyCopyPublicKey(secret),
          let der = SecKeyCopyExternalRepresentation(pub, nil) else { throw ConnectFailure.unavailable }
    return Self(publicKey: der as Data) { bytes in
      guard let plain = SecKeyCreateDecryptedData(secret, .rsaEncryptionOAEPSHA256, bytes as CFData, nil)
      else { throw ConnectFailure.invalid }
      return plain as Data
    }
  }
  #endif
}

struct BrokerAttempt {
  let scope: PushSession
  let engine, id: UUID
  let deadline: TimeInterval
  var envelope: BrokerEnvelope?
  var digest: Data?

  func policy(_ args: [String: Any], now: Int64, generation: UUID) throws -> SharedPushItem {
    guard try PushSession(args, extra: ["attempt", "deviceId", "wrappedKey", "expiresAt", "completed", "failed",
                                          "waiting", "minimumSeconds"]) == scope,
          try PushSession.uuid(args["attempt"]) == id, let wrapped = args["wrappedKey"] as? Data,
          wrapped.count == 256, let envelope = envelope else { throw ConnectFailure.invalid }
    let device = try PushSession.uuid(args["deviceId"])
    var plain = try envelope.open(wrapped)
    defer { plain.resetBytes(in: plain.indices) }
    guard plain.count == 96 else { throw ConnectFailure.invalid }
    for (index, value) in [scope.server, scope.account, scope.session, device].enumerated() {
      let actual = plain.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(fromByteOffset: index * 16, as: uuid_t.self)) }
      guard actual == value else { throw ConnectFailure.invalid }
    }
    return try scope.policy(args, device: device, generation: generation, key: Data(plain.suffix(32)), now: now)
  }
}

extension PushSession {
  func policy(_ args: [String: Any], device: UUID, generation: UUID, key: Data, now: Int64) throws -> SharedPushItem {
    func flag(_ name: String) throws -> Bool {
      guard let n = args[name] as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { throw ConnectFailure.invalid }
      return n.boolValue
    }
    func integer(_ name: String) throws -> Int64 {
      guard let n = args[name] as? NSNumber, CFGetTypeID(n) == CFNumberGetTypeID(),
            ["i", "q", "s"].contains(String(cString: n.objCType)) else { throw ConnectFailure.invalid }
      return n.int64Value
    }
    let item = try SharedPushItem(server: server, account: account, session: session,
      device: device, generation: generation, key: key, expiresAt: integer("expiresAt"),
      completed: flag("completed"), failed: flag("failed"), waiting: flag("waiting"),
      minimumSeconds: Int(integer("minimumSeconds")))
    guard item.valid(at: now) else { throw ConnectFailure.invalid }
    return item
  }
}

struct BrokerRecord: Codable {
  let scope: PushSession
  let generation, device: UUID
  let tokenDigest: Data
}

final class PushProvider {
  static let changed = Notification.Name("net.tinyrack.unum.push.registration")
  static var configured: Bool {
    #if os(iOS) && UNUM_APNS && !targetEnvironment(simulator) && !targetEnvironment(macCatalyst)
    return SharedPushKeychain.available
    #else
    return false
    #endif
  }
  static func ascii(_ token: Data) throws -> Data {
    guard (1...256).contains(token.count) else { throw ConnectFailure.invalid }
    return Data(token.map { String(format: "%02x", $0) }.joined().utf8)
  }
  #if os(iOS)
  static let shared = PushProvider()
  // UIKit and the APNs callbacks run on main. No token cache or background HTTP.
  private var pending: (UUID, (Data?) -> Void)?
  func request(_ attempt: UUID, complete: @escaping (Data?) -> Void) {
    guard Self.configured else { complete(nil); return }
    pending?.1(nil)
    pending = (attempt, complete)
    UIApplication.shared.registerForRemoteNotifications()
    DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
      if self.pending?.0 == attempt { self.received(nil) }
    }
  }
  func received(_ token: Data?) {
    let callback = pending?.1
    pending = nil
    if let callback = callback { callback(token); return }
    guard Self.configured, let token = token, let vault = ConnectVault.shared else { return }
    DispatchQueue.global(qos: .utility).async {
      if vault.brokerTokenChanged(token) {
        DispatchQueue.main.async { NotificationCenter.default.post(name: Self.changed, object: nil) }
      }
    }
  }
  #endif
}
