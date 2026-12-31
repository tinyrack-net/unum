import Foundation
import Darwin

enum ConnectFailure: Error { case invalid, unavailable }

struct ConnectScope {
  let server: String
  let pin: Data
  static let uuid = "[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}"
  static func identifier(_ input: Any?) throws -> String {
    guard let s = input as? String, s.utf8.count == 36,
          s.range(of: uuid, options: .regularExpression) != nil else { throw ConnectFailure.invalid }
    return s
  }
  init(_ args: [String: Any]) throws {
    server = try Self.identifier(args["serverId"])
    guard let text = args["serverCertSha256"] as? String, text.utf8.count == 43,
          text.range(of: "[^A-Za-z0-9_-]", options: .regularExpression) == nil else { throw ConnectFailure.invalid }
    let base = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") + "="
    guard let bytes = Data(base64Encoded: base), bytes.count == 32,
          bytes.base64EncodedString() == base else { throw ConnectFailure.invalid }
    pin = bytes
  }
}

// An attempt-specific receipt, never a broad account/session deletion.
protocol ConnectReceipt {
  // Verify ownership and persist before invoking the callback once, synchronously.
  // Roll back on throw; never throw after successful acknowledgement.
  func accept(_ acknowledge: () throws -> Void) throws
  func discardIfUnaccepted()
}

// Validate the exact TLS plaintext, never a normalized invite or Flutter URL.
// Legacy grants with no origin remain inert, including push-only grants.
enum RelayOrigin {
  static func validate(_ value: String?, hasGrant: Bool) throws {
    guard let value = value else { return }
    guard hasGrant else { throw ConnectFailure.invalid }
    try validateHTTPS(value)
  }
  static func validateHTTPS(_ value: String) throws {
    guard value.utf8.count <= 270, value.hasPrefix("https://"),
          value.utf8.allSatisfy({ (33...126).contains($0) }),
          let parts = URLComponents(string: value), let rawHost = parts.url?.host,
          parts.url?.absoluteString == value else { throw ConnectFailure.invalid }
    let host = rawHost.contains(":") && !rawHost.hasPrefix("[") ? "[\(rawHost)]" : rawHost
    var canonical = "https://" + host
    if let port = parts.port {
      guard (1...65535).contains(port), port != 443 else { throw ConnectFailure.invalid }
      canonical += ":\(port)"
    }
    guard canonical == value else { throw ConnectFailure.invalid }
    if host.hasPrefix("[") && host.hasSuffix("]") {
      var address = in6_addr()
      var output = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
      let literal = String(host.dropFirst().dropLast())
      guard inet_pton(AF_INET6, literal, &address) == 1,
            inet_ntop(AF_INET6, &address, &output, socklen_t(output.count)) != nil,
            String(cString: output) == literal else { throw ConnectFailure.invalid }
      return
    }
    let labels = host.components(separatedBy: ".")
    guard host.utf8.count <= 253, labels.allSatisfy({
      $0.range(of: #"\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z"#, options: .regularExpression) != nil
    }) else { throw ConnectFailure.invalid }
    if labels.last?.range(of: #"\A(?:[0-9]+|0x[0-9a-f]*)\z"#, options: .regularExpression) != nil {
      guard labels.count == 4, labels.allSatisfy({ UInt8($0).map(String.init) == $0 })
      else { throw ConnectFailure.invalid }
    }
  }
}

// Native-only. Presence is not consent to activate either service.
struct ConnectGrant: Codable, Equatable {
  let deviceID: String
  let refresh: Data
  let key: Data?

  func validate(push: Bool) throws {
    _ = try ConnectScope.identifier(deviceID)
    guard refresh.count == 64, refresh.allSatisfy({
      (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
    }), push ? key?.count == 32 : key == nil else { throw ConnectFailure.invalid }
  }
}

protocol ConnectStore {
  // Commit synchronously. Never retain the borrowed buffer.
  func stage(_ scope: ConnectScope, session: String, account: String, token: UnsafeRawBufferPointer,
             remote: ConnectGrant?, push: ConnectGrant?, relayOrigin: String?) throws -> ConnectReceipt
  func stage(_ scope: ConnectScope, session: String, account: String, token: UnsafeRawBufferPointer,
             remote: ConnectGrant?, push: ConnectGrant?, relayOrigin: String?, directOrigin: String?) throws -> ConnectReceipt
}

extension ConnectStore {
  func stage(_ scope: ConnectScope, session: String, account: String, token: UnsafeRawBufferPointer,
             remote: ConnectGrant?, push: ConnectGrant?, relayOrigin: String?, directOrigin: String?) throws -> ConnectReceipt {
    guard directOrigin == nil else { throw ConnectFailure.invalid }
    return try stage(scope, session: session, account: account, token: token,
                     remote: remote, push: push, relayOrigin: relayOrigin)
  }
}

final class ConnectPair {
  private enum Phase { case claim, claiming, poll, polling, done }
  private var phase = Phase.claim
  private let scope: ConnectScope
  private let store: ConnectStore
  private var frame = Data()
  private static let id = ConnectScope.uuid
  private static let claim = #"\A\{"type":"claim","server_id":"(\#(id))","invite_id":"\#(id)","secret":"[A-Za-z0-9_-]{43}","name":"(?:[^"\\\p{Cc}]|\\["\\]){1,80}"\}\n\z"#
  init(_ scope: ConnectScope, store: ConnectStore) { self.scope = scope; self.store = store }
  private var staged: (session: String, account: String, receipt: ConnectReceipt)?
  deinit {
    clear()
    staged?.receipt.discardIfUnaccepted()
  }
  func accept(session: String, account: String, acknowledge: () throws -> Void) throws {
    guard let item = staged, item.session == session, item.account == account else { throw ConnectFailure.invalid }
    try item.receipt.accept(acknowledge)
    staged = nil
  }
  private func clear() {
    frame.resetBytes(in: frame.indices)
    frame.removeAll(keepingCapacity: true)
  }

  func request(_ data: Data) throws {
    guard (1...4096).contains(data.count) else { throw ConnectFailure.invalid }
    switch phase {
    case .claim:
      guard let text = String(data: data, encoding: .utf8),
            text.hasPrefix(#"{"type":"claim","server_id":"\#(scope.server)""#),
            text.range(of: Self.claim, options: .regularExpression) != nil else { throw ConnectFailure.invalid }
      phase = .claiming
    case .poll:
      guard data == Data("{\"type\":\"poll\"}\n".utf8) else { throw ConnectFailure.invalid }
      phase = .polling
    default: throw ConnectFailure.invalid
    }
  }

  // No peer-controlled plaintext crosses the channel. Rebuild every reply.
  func filter(_ bytes: Data, ready: Bool) throws -> Data {
    guard !bytes.isEmpty else { return Data() }
    guard ready, phase == .claiming || phase == .polling,
          bytes.count <= 4096 - frame.count else { throw ConnectFailure.invalid }
    frame.append(bytes)
    guard let lf = frame.firstIndex(of: 10) else {
      guard frame.count < 4096 else { throw ConnectFailure.invalid }
      return Data()
    }
    defer { clear() }
    guard lf == frame.count - 1 else { throw ConnectFailure.invalid }
    let claiming = phase == .claiming
    phase = .done
    let error = Data("{\"type\":\"error\"}\n".utf8)
    if frame == error { return error }
    let ack = Data("{\"type\":\"\(claiming ? "claimed" : "pending")\"}\n".utf8)
    if frame == ack { phase = .poll; return ack }
    guard !claiming else { throw ConnectFailure.invalid }
    var cursor = 0
    func literal(_ s: String) throws {
      guard frame.dropFirst(cursor).starts(with: s.utf8) else { throw ConnectFailure.invalid }
      cursor += s.utf8.count
    }
    func identifier() throws -> String {
      defer { cursor += 36 }
      return try ConnectScope.identifier(String(bytes: frame.dropFirst(cursor).prefix(36), encoding: .ascii))
    }
    try literal(#"{"type":"paired","session_id":""#)
    let session = try identifier()
    try literal(#"","account_id":""#)
    let account = try identifier()
    try literal(#"","token":""#)
    let start = cursor
    guard frame.count >= start + 67 else { throw ConnectFailure.invalid }
    cursor += 64
    try literal("\"")
    func take(_ count: Int) throws -> Data {
      guard frame.count - cursor >= count else { throw ConnectFailure.invalid }
      defer { cursor += count }
      return frame.subdata(in: cursor..<(cursor + count))
    }
    func grant(_ field: String, push: Bool) throws -> ConnectGrant? {
      let prefix = #","\#(field)":{"device_id":""#
      guard frame.dropFirst(cursor).starts(with: prefix.utf8) else { return nil }
      try literal(prefix)
      let device = try identifier()
      try literal(#"","refresh":""#)
      let refresh = try take(64)
      var key: Data?
      if push {
        try literal(#"","key":""#)
        var base = try take(43)
        defer { base.resetBytes(in: base.indices) }
        guard !base.contains(43), !base.contains(47) else { throw ConnectFailure.invalid }
        for i in base.indices {
          if base[i] == 45 { base[i] = 43 }
          if base[i] == 95 { base[i] = 47 }
        }
        base.append(61)
        guard let decoded = Data(base64Encoded: base), decoded.base64EncodedData() == base
        else { throw ConnectFailure.invalid }
        key = decoded
      }
      try literal("\"}")
      let result = ConnectGrant(deviceID: device, refresh: refresh, key: key)
      try result.validate(push: push)
      return result
    }
    let remote = try grant("remote", push: false)
    let push = try grant("push", push: true)
    func readOrigin(_ field: String) throws -> String? {
      let prefix = #","\#(field)":""#
      guard frame.dropFirst(cursor).starts(with: prefix.utf8) else { return nil }
      try literal(prefix)
      guard let end = frame[cursor...].firstIndex(of: 34), end - cursor <= 270,
            let origin = String(bytes: frame[cursor..<end], encoding: .ascii)
      else { throw ConnectFailure.invalid }
      try RelayOrigin.validateHTTPS(origin)
      cursor = end + 1
      return origin
    }
    let relayOrigin = try readOrigin("relay_origin")
    guard relayOrigin == nil || remote != nil || push != nil else { throw ConnectFailure.invalid }
    let directOrigin = try readOrigin("direct_origin")
    try literal("}\n")
    guard cursor == frame.count else { throw ConnectFailure.invalid }
    try frame.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
      let token = UnsafeRawBufferPointer(rebasing: raw[start..<(start + 64)])
      guard token.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }) else { throw ConnectFailure.invalid }
      let receipt = try store.stage(scope, session: session, account: account, token: token,
                                    remote: remote, push: push, relayOrigin: relayOrigin, directOrigin: directOrigin)
      staged = (session, account, receipt)
    }
    return Data((#"{"type":"paired","session_id":"\#(session)","account_id":"\#(account)","stored":true}"# + "\n").utf8)
  }
}
