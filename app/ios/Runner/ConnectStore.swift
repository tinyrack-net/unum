import Foundation
import CryptoKit

// One atomic item per server + pinned leaf. No searchable user or device IDs.
protocol ConnectBackend {
  func read(_ name: String) throws -> Data?
  func replace(_ name: String, with data: Data?, existed: Bool) throws
}

#if os(iOS) && !targetEnvironment(simulator)
import Security
import LocalAuthentication

private struct ConnectKeychain: ConnectBackend {
  private func query(_ name: String) throws -> [String: Any] {
    guard let group = Bundle.main.object(forInfoDictionaryKey: "ConnectKeychainGroup") as? String,
          group.range(of: #"\A[A-Z0-9]{10}\.net\.tinyrack\.unum\z"#, options: .regularExpression) != nil
    else { throw ConnectFailure.unavailable }
    let context = LAContext()
    context.interactionNotAllowed = true
    return [kSecUseAuthenticationContext as String: context,
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "net.tinyrack.unum.connect.sessions.v1",
            kSecAttrAccount as String: name,
            kSecAttrAccessGroup as String: group,
            kSecAttrSynchronizable as String: false,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
  }

  func read(_ name: String) throws -> Data? {
    var q = try query(name)
    q[kSecReturnData as String] = true
    q[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = SecItemCopyMatching(q as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let data = result as? Data else { throw ConnectFailure.unavailable }
    return data
  }

  func replace(_ name: String, with data: Data?, existed: Bool) throws {
    var q = try query(name)
    let status: OSStatus
    if !existed {
      guard let data = data else { return }
      q[kSecValueData as String] = data
      status = SecItemAdd(q as CFDictionary, nil)
    } else {
      if let data = data {
        status = SecItemUpdate(q as CFDictionary, [kSecValueData as String: data] as CFDictionary)
      } else {
        status = SecItemDelete(q as CFDictionary)
      }
    }
    guard status == errSecSuccess else { throw ConnectFailure.unavailable }
  }
}
#endif

// All engines share this coordinator. Only a connection-bound Writer can stage.
final class ConnectVault {
  #if os(iOS) && !targetEnvironment(simulator)
  static let shared: ConnectVault? = ConnectVault(ConnectKeychain())
  #else
  static let shared: ConnectVault? = nil
  #endif
  private struct Entry: Codable {
    let scope: String
    let account: String
    let device: Data // SHA-256 of the actual client certificate DER
    let token: Data
    let remote: ConnectGrant?
    var push: ConnectGrant?
    var relayOrigin: String?
    let directOrigin: String?
    let attempt: UUID
    var accepted: Bool
  }
  private typealias Records = [String: Entry] // sessionId -> entry
  private let backend: ConnectBackend
  private let lock = NSLock()
  private var live = Set<UUID>()
  private var cancelled = Set<UUID>()
  private var lastApproved: UUID?
  private var pushRevision = UUID()
  private var brokerAttempt: BrokerAttempt?
  private var generation: UInt64 = 0
  private var pendingRemoval = Set<String>()
  private var revoked = [String: UInt64]()
  init(_ backend: ConnectBackend) { self.backend = backend }

  private func name(_ scope: ConnectScope) -> String {
    scope.server + "." + scope.pin.base64EncodedString()
  }
  func begin() -> UInt64 {
    lock.lock(); defer { lock.unlock() }
    return generation
  }
  func bind(_ scope: ConnectScope, device: Data, since: UInt64) throws -> ConnectStore {
    guard device.count == 32 else { throw ConnectFailure.invalid }
    return Writer(owner: self, name: name(scope), device: device, since: since)
  }
  private struct Writer: ConnectStore {
    let owner: ConnectVault
    let name: String
    let device: Data
    let since: UInt64
    func stage(_ scope: ConnectScope, session: String, account: String, token: UnsafeRawBufferPointer,
             remote: ConnectGrant?, push: ConnectGrant?, relayOrigin: String?) throws -> ConnectReceipt {
      try stage(scope, session: session, account: account, token: token,
                remote: remote, push: push, relayOrigin: relayOrigin, directOrigin: nil)
    }
    func stage(_ scope: ConnectScope, session: String, account: String, token: UnsafeRawBufferPointer,
             remote: ConnectGrant?, push: ConnectGrant?, relayOrigin: String?, directOrigin: String?) throws -> ConnectReceipt {
      guard name == owner.name(scope), token.count == 64 else { throw ConnectFailure.invalid }
      try RelayOrigin.validate(relayOrigin, hasGrant: remote != nil || push != nil)
      if let directOrigin = directOrigin { try RelayOrigin.validateHTTPS(directOrigin) }
      try remote?.validate(push: false)
      try push?.validate(push: true)
      return try owner.stage(self, session: ConnectScope.identifier(session), account: ConnectScope.identifier(account), token: Data(token),
                             remote: remote, push: push, relayOrigin: relayOrigin, directOrigin: directOrigin)
    }
  }

  // Caller holds lock. Never treat an unreadable item as an empty vault.
  private func load(_ name: String) throws -> Records {
    guard let bytes = try backend.read(name) else { return [:] }
    var records = try PropertyListDecoder().decode(Records.self, from: bytes)
    for (session, item) in records {
      _ = try ConnectScope.identifier(session)
      _ = try ConnectScope.identifier(item.account)
      try RelayOrigin.validate(item.relayOrigin, hasGrant: item.remote != nil || item.push != nil)
      if let origin = item.directOrigin { try RelayOrigin.validateHTTPS(origin) }
      try item.remote?.validate(push: false)
      try item.push?.validate(push: true)
      guard item.scope == name, item.device.count == 32, item.token.count == 64 else { throw ConnectFailure.invalid }
    }
    // Orphans after process death, or a failed cancellation while locked.
    let stale = records.filter { cancelled.contains($0.value.attempt) || (!$0.value.accepted && !live.contains($0.value.attempt)) }
    if !stale.isEmpty {
      for id in stale.keys { records.removeValue(forKey: id) }
      try save(name, records, existed: true)
      cancelled.subtract(stale.values.map(\.attempt))
    }
    return records
  }
  private func save(_ name: String, _ records: Records, existed: Bool) throws {
    let encoder = PropertyListEncoder()
    encoder.outputFormat = .binary
    let data = records.isEmpty ? nil : try encoder.encode(records)
    try backend.replace(name, with: data, existed: existed)
  }

  private func stage(_ writer: Writer, session: String, account: String, token: Data,
                     remote: ConnectGrant?, push: ConnectGrant?, relayOrigin: String?, directOrigin: String?) throws -> ConnectReceipt {
    lock.lock(); defer { lock.unlock() }
    let name = writer.name
    guard !pendingRemoval.contains(name + ":s:" + session),
          !pendingRemoval.contains(name + ":a:" + account),
          (revoked[name + ":s:" + session] ?? 0) <= writer.since,
          (revoked[name + ":a:" + account] ?? 0) <= writer.since else { throw ConnectFailure.invalid }
    var records = try load(name)
    if let existing = records[session] {
      // An identical retry borrows an accepted registration; never owns it.
      guard existing.accepted, existing.account == account, existing.device == writer.device,
            existing.token == token, existing.remote == remote, existing.push == push,
            existing.relayOrigin == relayOrigin, existing.directOrigin == directOrigin else { throw ConnectFailure.invalid }
      return Receipt(owner: self, name: name, session: session, attempt: existing.attempt, owns: false)
    }
    let attempt = UUID()
    let existed = !records.isEmpty
    records[session] = Entry(scope: name, account: account, device: writer.device, token: token,
                             remote: remote, push: push, relayOrigin: relayOrigin, directOrigin: directOrigin,
                             attempt: attempt, accepted: false)
    try save(name, records, existed: existed)
    live.insert(attempt)
    return Receipt(owner: self, name: name, session: session, attempt: attempt, owns: true)
  }

  private final class Receipt: ConnectReceipt {
    let owner: ConnectVault
    let name: String
    let session: String
    let attempt: UUID
    let owns: Bool
    var finished = false
    init(owner: ConnectVault, name: String, session: String, attempt: UUID, owns: Bool) {
      self.owner = owner; self.name = name; self.session = session; self.attempt = attempt; self.owns = owns
    }
    func accept(_ acknowledge: () throws -> Void) throws {
      owner.lock.lock(); defer { owner.lock.unlock() }
      guard !finished else { throw ConnectFailure.invalid }
      do {
        var records = try owner.load(name)
        guard let entry = records[session], entry.attempt == attempt, entry.accepted != owns else { throw ConnectFailure.invalid }
        if owns {
          records[session]?.accepted = true
          try owner.save(name, records, existed: true)
        }
        try acknowledge()
      } catch {
        discardLocked()
        throw error
      }
      finished = true
      if owns { owner.live.remove(attempt) }
    }
    func discardIfUnaccepted() {
      owner.lock.lock(); defer { owner.lock.unlock() }
      discardLocked()
    }
    private func discardLocked() {
      guard !finished else { return }
      finished = true
      guard owns, owner.live.remove(attempt) != nil else { return }
      owner.cancelled.insert(attempt)
      // On failure load() must reconcile this attempt before any subsequent use.
      _ = try? owner.load(name)
    }
  }

  // Only a locator and the accepted receipt ID, never a token, key or URL.
  private static let locator = "restore.v1"
  private struct Reference: Codable {
    let server, pin, account, session: String
    let device: Data
    let attempt: UUID
    let remote: Bool
    func scope() throws -> ConnectScope {
      try ConnectScope(["serverId": server, "serverCertSha256": pin])
    }
  }
  private func reference() throws -> Reference? {
    guard let bytes = try backend.read(Self.locator) else { return nil }
    return try PropertyListDecoder().decode(Reference.self, from: bytes)
  }
  private func encoded(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
  }

  // Called under the same lock as accept, activation, and removal. The verifier
  // must only look up an existing identity, never enroll or re-enter the vault.
  private func verified(_ scope: ConnectScope, account: String, session: String, remote: Bool,
                        verify: (Session) throws -> Data) throws -> Entry {
    let item = try accepted(name(scope), account: account, session: session)
    guard remote ? (item.remote != nil && item.relayOrigin != nil) : item.directOrigin != nil
    else { throw ConnectFailure.invalid }
    let registration = Session(self, scope, account, session, item.device, item.attempt, generation)
    guard try verify(registration) == item.device else { throw ConnectFailure.invalid }
    return item
  }

  // Flutter calls only after its authenticated /api/me account check. A delayed
  // result from a previous activation must not replace the newer selection.
  func remember(_ scope: ConnectScope, account: String, session: String, fingerprint: String,
                directOrigin: String?, remote: Bool, verify: (Session) throws -> Data) throws {
    lock.lock(); defer { lock.unlock() }
    if let origin = directOrigin { try RelayOrigin.validateHTTPS(origin) }
    let item = try verified(scope, account: account, session: session, remote: remote, verify: verify)
    guard lastApproved == item.attempt, encoded(item.device).utf8.elementsEqual(fingerprint.utf8),
          item.directOrigin == directOrigin else { throw ConnectFailure.invalid }
    let ref = Reference(server: scope.server, pin: encoded(scope.pin), account: account,
                        session: session, device: item.device, attempt: item.attempt, remote: remote)
    let exists = try backend.read(Self.locator) != nil
    if SharedPushKeychain.available, let previous = try reference(), previous.attempt != item.attempt {
      pushRevision = UUID()
      try removePush(previous)
    }
    try backend.replace(Self.locator, with: PropertyListEncoder().encode(ref), existed: exists)
  }

  func restore(verify: (Session) throws -> Data) -> [String: Any]? {
    lock.lock(); defer { lock.unlock() }
    guard let ref = try? reference(), let scope = try? ref.scope(),
          let item = try? verified(scope, account: ref.account, session: ref.session,
                                   remote: ref.remote, verify: verify),
          item.attempt == ref.attempt, item.device == ref.device else { return nil }
    return ["serverId": ref.server, "serverCertSha256": ref.pin, "accountId": ref.account,
            "sessionId": ref.session, "deviceFingerprint": encoded(item.device),
            "directOrigin": item.directOrigin as Any? ?? NSNull(), "remote": ref.remote]
  }

  func clear(_ scope: ConnectScope, account: String, session: String) throws {
    try remove(name(scope), key: ":s:" + ConnectScope.identifier(session), target: (session, account)) {
      $0 == session && $1 == account
    }
  }
  func forget(_ scope: ConnectScope, session: String) throws {
    try remove(name(scope), key: ":s:" + ConnectScope.identifier(session)) { id, _ in id == session }
  }
  func forget(_ scope: ConnectScope, account: String) throws {
    try remove(name(scope), key: ":a:" + ConnectScope.identifier(account)) { _, owner in owner == account }
  }
  private func remove(_ name: String, key: String, target: (session: String, account: String)? = nil,
                      matching: (String, String) -> Bool) throws {
    lock.lock(); defer { lock.unlock() }
    var checked: Records?
    if let target = target {
      checked = try load(name)
      if let existing = checked?[target.session], existing.account != target.account { return }
    }
    generation += 1
    revoked[name + key] = generation
    pendingRemoval.insert(name + key)
    // A shared-item failure must not prevent deletion of login credentials.
    let cleanup = Result<Void, Error> {
      if let ref = try reference(), try self.name(ref.scope()) == name,
         matching(ref.session, ref.account) {
        pushRevision = UUID()
        try removePush(ref)
      }
    }
    let records = try checked ?? load(name)
    let kept = records.filter { !matching($0.key, $0.value.account) }
    if kept.count != records.count { try save(name, kept, existed: true) }
    try cleanup.get()
    // Delete the registration first: a crash between writes leaves an inert
    // locator, never a resumable bearer. A retry can clean that locator too.
    if let ref = try reference(), try self.name(ref.scope()) == name, matching(ref.session, ref.account) {
      try backend.replace(Self.locator, with: nil, existed: true)
    }
    pendingRemoval.remove(name + key)
    for (id, item) in records where kept[id] == nil { live.remove(item.attempt) }
  }
}

extension ConnectVault {
  private func accepted(_ name: String, account: String, session: String) throws -> Entry {
    guard !pendingRemoval.contains(name + ":s:" + session),
          !pendingRemoval.contains(name + ":a:" + account),
          let entry = try load(name)[session], entry.accepted, entry.account == account,
          entry.token.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
    else { throw ConnectFailure.invalid }
    return entry
  }

  func resume(_ scope: ConnectScope, account: String, session: String) throws -> Session {
    lock.lock(); defer { lock.unlock() }
    let item = try accepted(name(scope), account: account, session: session)
    return Session(self, scope, account, session, item.device, item.attempt, generation)
  }

  // No bearer retained between steps. Serialize the final lookup and TLS write
  // with forget across engines, including forget followed by re-enrollment.
  final class Session {
    private let owner: ConnectVault
    let scope: ConnectScope
    let device: Data
    private let account, session: String
    private let attempt: UUID
    private let since: UInt64
    enum ResponseError: Error { case rejected, temporary }
    private enum Phase { case handshake, waiting, active, failed }
    private var phase = Phase.handshake
    private var reply = Data()
    private static let success = Data("UCO1".utf8)
    private static let denial = Data("UCR1".utf8)
    private static let temporary = Data("UCE1".utf8)

    fileprivate init(_ owner: ConnectVault, _ scope: ConnectScope, _ account: String,
                     _ session: String, _ device: Data, _ attempt: UUID, _ since: UInt64) {
      self.owner = owner; self.scope = scope; self.account = account; self.session = session
      self.device = device; self.attempt = attempt; self.since = since
    }

    // Check the original registration on every hop. The callback only submits
    // nonblocking work; never wait for network I/O while holding the vault lock.
    func withRelay(_ submit: (String, ConnectGrant) -> Void) throws {
      owner.lock.lock(); defer { owner.lock.unlock() }
      let name = owner.name(scope)
      let entry = try owner.accepted(name, account: account, session: session)
      guard entry.attempt == attempt, entry.device == device,
            (owner.revoked[name + ":s:" + session] ?? 0) <= since,
            (owner.revoked[name + ":a:" + account] ?? 0) <= since,
            let origin = entry.relayOrigin, let remote = entry.remote else { throw ConnectFailure.invalid }
      submit(origin, remote)
    }

    // Both streams are fragmented independently. Ordinary frames pass through
    // immediately, but even the first byte of a control reply stays native.
    private struct Mux {
      var header = [UInt8]()
      var remaining = 0
      var control = Data()
      var atBoundary: Bool { header.isEmpty && remaining == 0 }

      mutating func filter(_ bytes: Data, expecting: Bool) throws -> (Data, Data?) {
        var rest = bytes[...], visible = Data()
        var response: Data?
        while !rest.isEmpty {
          if remaining == 0 {
            let part = rest.prefix(9 - header.count)
            header.append(contentsOf: part)
            rest = rest.dropFirst(part.count)
            if header[0] == 10 {
              guard expecting, response == nil else { throw ConnectFailure.invalid }
            } else {
              guard (1...8).contains(header[0]) else { throw ConnectFailure.invalid }
              visible.append(part)
            }
            if header.count < 9 { break }
            remaining = header[5...8].reduce(0) { ($0 << 8) | Int($1) }
            if header[0] == 10 {
              guard header[1...4].allSatisfy({ $0 == 255 }), [6, 8, 11, 112].contains(remaining)
              else { throw ConnectFailure.invalid }
            } else {
              guard header[1...4].contains(where: { $0 != 0 }), remaining <= 65536,
                    (header[0] != 3 && header[0] != 4) || remaining == 0 else { throw ConnectFailure.invalid }
            }
          }
          let part = rest.prefix(remaining)
          rest = rest.dropFirst(part.count)
          remaining -= part.count
          if header[0] == 10 {
            control.append(part)
            if remaining == 0 { response = control; control = Data() }
          } else { visible.append(part) }
          if remaining == 0 { header.removeAll(keepingCapacity: true) }
        }
        return (visible, response)
      }
    }
    private var incoming = Mux(), outgoing = Mux()
    private var pending: (enable: Bool, revision: UUID)?
    private(set) var pushResult: String?

    private func reference() throws -> Reference {
      guard let ref = try owner.reference(), ref.attempt == attempt, ref.device == device,
            ref.account == account, ref.session == session, ref.server == scope.server,
            ref.pin == owner.encoded(scope.pin) else { throw ConnectFailure.invalid }
      return ref
    }

    // Snapshot before the async OS check. Logout, policy changes and a newer
    // request invalidate this ticket even when another engine owns the change.
    func pushTicket() throws -> UUID {
      owner.lock.lock(); defer { owner.lock.unlock() }
      guard phase == .active, pending == nil, outgoing.atBoundary else { throw ConnectFailure.invalid }
      _ = try reference()
      return owner.pushRevision
    }

    private func application(_ bytes: Data, item: Entry) throws -> Data {
      let (visible, response) = try incoming.filter(bytes, expecting: pending != nil)
      if var body = response {
        defer { body.resetBytes(in: body.indices) }
        guard let request = pending, request.revision == owner.pushRevision else { throw ConnectFailure.invalid }
        let ref = try reference()
        pending = nil
        owner.pushRevision = UUID()
        if body == Data("unavailable".utf8) { pushResult = "unavailable" }
        else if body == Data("denied".utf8) { pushResult = "denied" }
        else {
          var updated = item
          if request.enable {
            guard body.count == 112 else { throw ConnectFailure.invalid }
            let uuid = body.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
            let grant = ConnectGrant(deviceID: uuid.uuidString.lowercased(),
                                     refresh: body.subdata(in: 16..<80), key: Data(body.suffix(32)))
            try grant.validate(push: true)
            guard !grant.refresh.contains(where: { (65...70).contains($0) }) else { throw ConnectFailure.invalid }
            updated.push = grant
          } else {
            guard body == Data("disabled".utf8) else { throw ConnectFailure.invalid }
            updated.push = nil
            if item.remote == nil { updated.relayOrigin = nil }
          }
          // Legacy replies never provision the notification extension.
          let cleanup = Result<Void, Error> {
            if !request.enable { try owner.removePush(ref) }
          }
          if updated.push != item.push {
            let name = owner.name(scope)
            var records = try owner.load(name)
            records[session] = updated
            try owner.save(name, records, existed: true)
          }
          try cleanup.get()
          pushResult = request.enable ? "enabled" : "disabled"
        }
      }
      phase = .active
      return visible
    }

    func advance(tlsState: Int32, plaintext: Data, write: Data? = nil,
                 change: (enable: Bool, ticket: UUID)? = nil,
                 encrypt: (Data) throws -> Data) throws
      -> (ready: Bool, outbound: Data, plaintext: Data) {
      owner.lock.lock(); defer { owner.lock.unlock() }
      // Any throw is terminal, including peer close (state 2) with buffered data.
      pushResult = nil
      let previous = phase
      phase = .failed
      guard previous != .failed, tlsState == 1 || (tlsState == 0 && previous == .handshake)
      else { throw ConnectFailure.invalid }
      let name = owner.name(scope)
      let item = try owner.accepted(name, account: account, session: session)
      guard item.attempt == attempt, item.device == device,
            (owner.revoked[name + ":s:" + session] ?? 0) <= since,
            (owner.revoked[name + ":a:" + account] ?? 0) <= since else { throw ConnectFailure.invalid }
      if let change = change {
        guard previous == .active, write == nil, plaintext.isEmpty, pending == nil, outgoing.atBoundary,
              owner.pushRevision == change.ticket, item.relayOrigin != nil,
              item.remote != nil || item.push != nil
        else { throw ConnectFailure.invalid }
        _ = try reference()
        if change.enable && item.push != nil {
          // Never replace a local grant on an ambiguous server/client mismatch.
          pushResult = "denied"
          phase = .active
          return (true, Data(), Data())
        }
        let body = Data((change.enable ? "enable" : "disable").utf8)
        let wire = try encrypt(Data([9,255,255,255,255,0,0,0,UInt8(body.count)]) + body)
        guard !wire.isEmpty else { throw ConnectFailure.invalid }
        owner.pushRevision = UUID()
        pending = (change.enable, owner.pushRevision)
        phase = .active
        return (true, wire, Data())
      }
      if let bytes = write {
        guard previous == .active, plaintext.isEmpty, (1...16384).contains(bytes.count)
        else { throw ConnectFailure.invalid }
        _ = try outgoing.filter(bytes, expecting: false) // no raw control writes
        let wire = try encrypt(bytes)
        guard !wire.isEmpty else { throw ConnectFailure.invalid }
        phase = .active
        return (true, wire, Data())
      }
      switch previous {
      case .failed: throw ConnectFailure.invalid
      case .active:
        return (true, Data(), try application(plaintext, item: item))
      case .waiting:
        let prefix = plaintext.prefix(4 - reply.count)
        reply.append(prefix)
        guard [Self.success, Self.denial, Self.temporary].contains(where: { $0.starts(with: reply) })
        else { throw ConnectFailure.invalid }
        guard reply.count == 4 else {
          phase = .waiting
          return (false, Data(), Data())
        }
        if reply == Self.success {
          let payload = try application(Data(plaintext.dropFirst(prefix.count)), item: item)
          owner.lastApproved = attempt
          return (true, Data(), payload)
        }
        guard plaintext.count == prefix.count else { throw ConnectFailure.invalid }
        if reply == Self.denial {
          // Invalidate before Dart signs out. Preserve the rejection even if
          // storage is locked; clearSession also performs scoped cleanup.
          if SharedPushKeychain.available, let ref = try? owner.reference(), ref.attempt == attempt {
            owner.pushRevision = UUID()
            try? owner.removePush(ref)
          }
          throw ResponseError.rejected
        }
        if reply == Self.temporary { throw ResponseError.temporary }
        throw ConnectFailure.invalid
      case .handshake:
        // Even data coalesced with Finished predates the activation request.
        guard plaintext.isEmpty else { throw ConnectFailure.invalid }
        guard tlsState == 1 else {
          phase = .handshake
          return (false, Data(), Data())
        }
      }
      var frame = Data(capacity: 116)
      defer { frame.resetBytes(in: frame.indices) }
      frame.append(contentsOf: "UCA1".utf8)
      for text in [scope.server, account, session] {
        guard var bytes = UUID(uuidString: text)?.uuid else { throw ConnectFailure.invalid }
        withUnsafeBytes(of: &bytes) { frame.append(contentsOf: $0) }
      }
      frame.append(item.token)
      guard frame.count == 116 else { throw ConnectFailure.invalid }
      let wire = try encrypt(frame)
      guard !wire.isEmpty else { throw ConnectFailure.invalid }
      phase = .waiting
      return (false, wire, Data())
    }
  }
}

extension ConnectVault {
  enum RelayPurpose { case remote, push }

  // No caller-specified origin, device or refresh. Do not infer a binding from
  // a different grant, a newer session, an invite, or the direct server URL.
  private func binding(_ scope: ConnectScope, account: String, session: String,
                       purpose: RelayPurpose) throws -> (String, ConnectGrant) {
    let entry = try accepted(name(scope), account: account, session: session)
    guard let origin = entry.relayOrigin,
          let grant = purpose == .remote ? entry.remote : entry.push
    else { throw ConnectFailure.invalid }
    return (origin, grant)
  }

  func hasRelayBinding(_ scope: ConnectScope, account: String, session: String,
                       purpose: RelayPurpose) -> Bool {
    lock.lock(); defer { lock.unlock() }
    return (try? binding(scope, account: account, session: session, purpose: purpose)) != nil
  }

}

// Broker state is independent of the Connect locator. Both kinds of login use
// the same app-only item and the same lock for publication, taps and logout.
extension ConnectVault {
  private static let brokerKey = "broker.v2"
  private func record() throws -> BrokerRecord? {
    guard let bytes = try backend.read(Self.brokerKey) else { return nil }
    return try PropertyListDecoder().decode(BrokerRecord.self, from: bytes)
  }
  private func removePush(_ ref: Reference) throws {
    guard let server = UUID(uuidString: ref.server), let account = UUID(uuidString: ref.account),
          let session = UUID(uuidString: ref.session) else { throw ConnectFailure.invalid }
    try clearLocked(PushSession(server: server, account: account, session: session),
                    current: { SharedPushKeychain.available ? try SharedPushKeychain.read() : nil },
                    remove: SharedPushKeychain.remove)
  }
  private func clearLocked(_ scope: PushSession, current: () throws -> SharedPushItem?, remove: () throws -> Void) throws {
    if brokerAttempt?.scope == scope { brokerAttempt = nil }
    if let item = try current(), scope.matches(item) {
      _ = ConnectTapInbox.shared.pop()
      try remove()
    }
    if try record()?.scope == scope { try backend.replace(Self.brokerKey, with: nil, existed: true) }
  }
  func clearBroker(_ scope: PushSession, current: () throws -> SharedPushItem? = SharedPushKeychain.read,
                   remove: () throws -> Void = SharedPushKeychain.remove) throws {
    lock.lock(); defer { lock.unlock() }
    try clearLocked(scope, current: current, remove: remove)
  }
  func beginBroker(_ args: [String: Any], engine: UUID) throws -> UUID {
    let scope = try PushSession(args, extra: ["consent"])
    guard args["consent"] as? String == "push-v2" else { throw ConnectFailure.invalid }
    lock.lock(); defer { lock.unlock() }
    let id = UUID()
    brokerAttempt = BrokerAttempt(scope: scope, engine: engine, id: id,
                                  deadline: ProcessInfo.processInfo.systemUptime + 120)
    return id
  }
  func cancelBroker(engine: UUID, id: UUID? = nil) {
    lock.lock(); defer { lock.unlock() }
    if brokerAttempt?.engine == engine, id == nil || brokerAttempt?.id == id { brokerAttempt = nil }
  }
  func activeBroker(_ id: UUID, prepared: Bool) -> Bool {
    lock.lock(); defer { lock.unlock() }
    guard let attempt = brokerAttempt, attempt.id == id else { return false }
    return (attempt.digest != nil) == prepared && attempt.deadline > ProcessInfo.processInfo.systemUptime
  }
  func prepareBroker(_ id: UUID, token: Data, authorized: Bool,
                     generate: () throws -> BrokerEnvelope) throws -> (Data, Data) {
    lock.lock(); defer { lock.unlock() }
    guard var attempt = brokerAttempt, attempt.id == id, attempt.digest == nil,
          authorized, attempt.deadline > ProcessInfo.processInfo.systemUptime else { throw ConnectFailure.invalid }
    let ascii = try PushProvider.ascii(token)
    let envelope = try generate()
    attempt.envelope = envelope
    attempt.digest = Data(SHA256.hash(data: token))
    brokerAttempt = attempt
    return (ascii, envelope.publicKey)
  }
  func commitBroker(_ args: [String: Any], engine: UUID, authorized: Bool,
                    current: () throws -> SharedPushItem? = SharedPushKeychain.read,
                    save: (SharedPushItem) throws -> Void = SharedPushKeychain.save) throws {
    lock.lock(); defer { lock.unlock() }
    guard let attempt = brokerAttempt, attempt.engine == engine, let digest = attempt.digest,
          try PushSession.uuid(args["attempt"]) == attempt.id else { throw ConnectFailure.invalid }
    brokerAttempt = nil // consume even malformed or denied replies
    guard authorized, attempt.deadline > ProcessInfo.processInfo.systemUptime else { throw ConnectFailure.invalid }
    let now = Int64(Date().timeIntervalSince1970)
    let prior = try current()
    var item = try attempt.policy(args, now: now, generation: UUID())
    // Preserve the extension replay journal on a renewal of the same grant.
    if let old = prior, attempt.scope.matches(old), old.key == item.key, old.device == item.device {
      item = SharedPushItem(server: item.server, account: item.account, session: item.session,
        device: item.device, generation: old.generation, key: item.key, expiresAt: item.expiresAt,
        completed: item.completed, failed: item.failed, waiting: item.waiting, minimumSeconds: item.minimumSeconds)
    }
    let old = try backend.read(Self.brokerKey)
    let next = BrokerRecord(scope: attempt.scope, generation: item.generation, device: item.device, tokenDigest: digest)
    try backend.replace(Self.brokerKey, with: PropertyListEncoder().encode(next), existed: old != nil)
    do { try save(item) }
    catch {
      try backend.replace(Self.brokerKey, with: old, existed: true)
      throw error
    }
  }
  private func policy(_ scope: PushSession, current: () throws -> SharedPushItem?) throws -> SharedPushItem {
    guard let value = try record(), value.scope == scope, let item = try current(), scope.matches(item),
          item.generation == value.generation, item.device == value.device else { throw ConnectFailure.invalid }
    return item
  }
  func brokerState(_ scope: PushSession, current: () throws -> SharedPushItem? = SharedPushKeychain.read) throws -> String {
    lock.lock(); defer { lock.unlock() }
    return try policy(scope, current: current).device.uuidString.lowercased()
  }
  func updateBroker(_ args: [String: Any], authorized: Bool,
                    current: () throws -> SharedPushItem? = SharedPushKeychain.read,
                    save: (SharedPushItem) throws -> Void = SharedPushKeychain.save) throws {
    lock.lock(); defer { lock.unlock() }
    let scope = try PushSession(args, extra: ["deviceId", "expiresAt", "completed", "failed", "waiting", "minimumSeconds"])
    guard authorized else { throw ConnectFailure.invalid }
    let item = try policy(scope, current: current)
    guard try PushSession.uuid(args["deviceId"]) == item.device else { throw ConnectFailure.invalid }
    try save(scope.policy(args, device: item.device, generation: item.generation, key: item.key,
                          now: Int64(Date().timeIntervalSince1970)))
  }
  func brokerTokenChanged(_ token: Data, current: () throws -> SharedPushItem? = SharedPushKeychain.read) -> Bool {
    lock.lock(); defer { lock.unlock() }
    guard (1...256).contains(token.count) else { return false }
    let digest = Data(SHA256.hash(data: token))
    if let prepared = brokerAttempt?.digest, prepared != digest { brokerAttempt = nil }
    guard let saved = try? record(), saved.tokenDigest != digest,
          let item = try? policy(saved.scope, current: current) else { return false }
    return item.valid(at: Int64(Date().timeIntervalSince1970))
  }
  func consumeBrokerTap(_ id: UUID, scope: PushSession, authorized: Bool,
                        take: (UUID) throws -> PushTap = SharedPushKeychain.take,
                        current: () throws -> SharedPushItem? = SharedPushKeychain.read) throws -> [String: Any] {
    lock.lock(); defer { lock.unlock() }
    let tap = try take(id)
    guard authorized else { throw ConnectFailure.invalid }
    let item = try policy(scope, current: current)
    return try tap.validated(item, now: Int64(Date().timeIntervalSince1970)).flutterFields
  }
}
