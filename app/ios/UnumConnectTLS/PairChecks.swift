import Foundation

final class MockStore: ConnectStore, ConnectReceipt {
  var fail = false
  var discarded = 0
  var accepted = 0
  func stage(_ scope: ConnectScope, session: String, account: String, token: UnsafeRawBufferPointer,
             remote: ConnectGrant?, push: ConnectGrant?, relayOrigin: String?) throws -> ConnectReceipt {
    guard !fail, token.count == 64, token.allSatisfy({ $0 == 65 }) else { throw ConnectFailure.invalid }
    return self
  }
  func accept(_ acknowledge: () throws -> Void) throws { try acknowledge(); accepted += 1 }
  func discardIfUnaccepted() { discarded += 1 }
  func forget(_ scope: ConnectScope, session: String) throws { fatalError() }
  func forget(_ scope: ConnectScope, account: String) throws { fatalError() }
}
func reject(_ body: () throws -> Void) {
  do { try body(); fatalError("expected rejection") } catch {}
}
let id = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
let user = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
let pin = String(repeating: "A", count: 43)
let scope = try ConnectScope(["serverId": id, "serverCertSha256": pin])
let claim = Data((#"{"type":"claim","server_id":"\#(id)","invite_id":"\#(user)","secret":"\#(pin)","name":"Mock"}"# + "\n").utf8)
let poll = Data("{\"type\":\"poll\"}\n".utf8)
let token = String(repeating: "A", count: 64)
let paired = Data((#"{"type":"paired","session_id":"\#(id)","account_id":"\#(user)","token":"\#(token)"}"# + "\n").utf8)
let store = MockStore()
func pending() throws -> ConnectPair {
  let pair = ConnectPair(scope, store: store)
  try pair.request(claim)
  _ = try pair.filter(Data("{\"type\":\"claimed\"}\n".utf8), ready: true)
  try pair.request(poll)
  return pair
}
func stage() throws -> ConnectPair {
  let pair = try pending()
  for byte in paired.dropLast() {
    let part = try pair.filter(Data([byte]), ready: true)
    precondition(part.isEmpty)
  }
  let clean = try pair.filter(Data([10]), ready: true)
  precondition(clean == Data((#"{"type":"paired","session_id":"\#(id)","account_id":"\#(user)","stored":true}"# + "\n").utf8))
  return pair
}
reject { try ConnectPair(scope, store: store).request(poll) }
reject { _ = try pending().filter(paired + paired, ready: true) }
reject { _ = try pending().filter(Data(repeating: 65,count: 4096), ready: true) }
reject { _ = try pending().filter(paired, ready: false) }
store.fail = true
reject { _ = try stage() }
store.fail = false
_ = try stage()
reject { try stage().accept(session: user, account: id) {} }
reject { try stage().accept(session: id, account: user) { throw ConnectFailure.invalid } }
let accepted = try stage()
try accepted.accept(session: id, account: user) {}
reject { try accepted.accept(session: id, account: user) {} }
precondition(store.discarded == 3 && store.accepted == 1)
print("Mock frame, storage, acknowledgement and cleanup checks passed")

// This test unit never includes the iOS-only Security backend.
final class MemoryBackend: ConnectBackend {
  var items = [String: Data]()
  var blocked = false
  var failNextWrite = false
  func read(_ name: String) throws -> Data? {
    guard !blocked else { throw ConnectFailure.unavailable }
    return items[name]
  }
  func replace(_ name: String, with data: Data?, existed: Bool) throws {
    guard !blocked else { throw ConnectFailure.unavailable }
    if failNextWrite { failNextWrite = false; throw ConnectFailure.unavailable }
    precondition((items[name] != nil) == existed)
    items[name] = data
  }
}
let memory = MemoryBackend()
let vault = ConnectVault(memory)
let device = Data(repeating: 7, count: 32)
let other = "cccccccc-cccc-4ccc-8ccc-cccccccccccc"
let rotated = try ConnectScope(["serverId": id, "serverCertSha256": String(repeating: "B", count: 42) + "A"])
let elsewhere = try ConnectScope(["serverId": other, "serverCertSha256": pin])
func writer(_ server: ConnectScope = scope, _ fingerprint: Data = device) throws -> ConnectStore {
  try vault.bind(server, device: fingerprint, since: vault.begin())
}
func issue(_ w: ConnectStore, _ server: ConnectScope = scope, _ session: String = id,
           _ account: String = user, _ byte: UInt8 = 65) throws -> ConnectReceipt {
  try Data(repeating: byte, count: 64).withUnsafeBytes {
    try w.stage(server, session: session, account: account, token: $0, remote: nil, push: nil, relayOrigin: nil)
  }
}
let first = try writer()
reject { _ = try issue(first, rotated) }
reject { _ = try issue(first, elsewhere) }
let temporary = try issue(first)
reject { _ = try issue(first) }
temporary.discardIfUnaccepted()
precondition(memory.items.isEmpty)
let permanent = try issue(first)
try permanent.accept {}
permanent.discardIfUnaccepted()
try issue(first).discardIfUnaccepted()
reject { try issue(first).accept { throw ConnectFailure.invalid } }
reject { _ = try issue(first, scope, id, user, 66) }
reject { _ = try issue(first, scope, id, other) }
reject { _ = try issue(writer(scope, Data(repeating: 8, count: 32))) }
try issue(writer(rotated), rotated).accept {}
try issue(writer(elsewhere), elsewhere).accept {}
try issue(first, scope, other).accept {}
try issue(first, scope, user, other).accept {}
try vault.forget(scope, session: id)
reject { _ = try issue(first) }
let waiting = try issue(writer())
try vault.forget(scope, account: user)
reject { _ = try issue(first, scope, other) }
let replacement = try issue(writer())
reject { try waiting.accept {} }
waiting.discardIfUnaccepted()
try replacement.accept {}
try vault.forget(scope, account: user)
precondition(memory.items.count == 3)
try vault.forget(scope, account: other)
precondition(memory.items.count == 2)
let late = try issue(writer())
reject { try late.accept { throw ConnectFailure.invalid } }
precondition(memory.items.count == 2)
let locked = try issue(writer())
memory.blocked = true
locked.discardIfUnaccepted()
reject { _ = try issue(writer()) }
memory.blocked = false
try issue(writer()).discardIfUnaccepted()
precondition(memory.items.count == 2)
let orphan = try issue(writer())
let restarted = ConnectVault(memory)
let fresh = try restarted.bind(scope, device: device, since: restarted.begin())
try issue(fresh).discardIfUnaccepted()
precondition(memory.items.count == 2)
print("Mock protected store: binding, retry, cancellation, revocation, stale replies and restart passed")

func activationChecks() throws {
  let backend = MemoryBackend()
  let storage = ConnectVault(backend)
  func register(_ byte: UInt8 = 97) throws -> ConnectReceipt {
    let writer = try storage.bind(scope, device: device, since: storage.begin())
    return try issue(writer, scope, other, user, byte)
  }
  func resume() throws -> ConnectVault.Session {
    try storage.resume(scope, account: user, session: other)
  }
  reject { _ = try resume() }
  let pending = try register()
  reject { _ = try resume() }
  try pending.accept {}
  reject { _ = try storage.resume(rotated, account: user, session: other) }
  reject { _ = try storage.resume(elsewhere, account: user, session: other) }
  reject { _ = try storage.resume(scope, account: id, session: other) }
  reject { _ = try storage.resume(scope, account: user, session: id) }
  let channel = try resume()
  precondition(channel.device == device)
  let early = try channel.advance(tlsState: 0, plaintext: Data()) { _ in fatalError() }
  precondition(!early.ready && early.outbound.isEmpty)
  let out = try channel.advance(tlsState: 1, plaintext: Data()) { frame in
    var expected = Data("UCA1".utf8)
    for byte: UInt8 in [0xaa, 0xbb, 0xcc] {
      var uuid = Data(repeating: byte, count: 16)
      uuid[6] = 0x40 | (byte & 15); uuid[8] = 0x80 | (byte & 15)
      expected.append(uuid)
    }
    expected.append(Data(repeating: 97, count: 64))
    precondition(frame.count == 116 && frame == expected)
    return Data([1, 2])
  }
  precondition(!out.ready && out.outbound == Data([1, 2]))
  let again = try channel.advance(tlsState: 1, plaintext: Data()) { _ in fatalError() }
  precondition(!again.ready && again.outbound.isEmpty)

  func receive(_ session: ConnectVault.Session, _ text: String, state: Int32 = 1) throws -> Bool {
    let step = try session.advance(tlsState: state, plaintext: Data(text.utf8)) { _ in fatalError() }
    precondition(step.outbound.isEmpty && step.plaintext.isEmpty)
    return step.ready
  }
  func waiting() throws -> ConnectVault.Session {
    let session = try resume()
    let start = try session.advance(tlsState: 1, plaintext: Data()) { _ in Data([1]) }
    precondition(!start.ready && start.outbound == Data([1]))
    return session
  }
  func invalid(_ body: () throws -> Bool) throws {
    do { _ = try body(); fatalError("expected protocol failure") }
    catch ConnectFailure.invalid {}
  }
  for code in ["UCO1", "UCR1", "UCE1"] {
    for mask in 0..<8 {
      let test = try waiting()
      var part = ""
      for (i, char) in code.enumerated() {
        part.append(char)
        if i < 3 && mask & (1 << i) != 0 {
          let partial = try receive(test, part)
          precondition(!partial)
          part = ""
        }
      }
      do {
        let ok = try receive(test, part)
        precondition(code == "UCO1" && ok)
        let stillReady = try receive(test, "")
        precondition(stillReady)
      } catch ConnectVault.Session.ResponseError.rejected { precondition(code == "UCR1") }
        catch ConnectVault.Session.ResponseError.temporary { precondition(code == "UCE1") }
      try invalid { try receive(test, "UCO1") }
    }
    try invalid { try receive(resume(), code) }
    try invalid { try receive(waiting(), code + "!") }
    for length in 0...4 {
      let test = try waiting()
      let partial = try receive(test, String(code.prefix(min(length, 3))))
      precondition(!partial)
      try invalid { try receive(test, length == 4 ? "1" : "", state: 2) }
      try invalid { try receive(test, "1") }
    }
  }
  for bad in ["X", "UX", "UCX", "UCO0", "UCR2", "UCE!", "UCO1UCO1"] {
    try invalid { try receive(waiting(), bad) }
  }
  try invalid { try receive(waiting(), "UCO1", state: 0) }
  print("PASS: mock activation: 24 reply partitions, early/extra/mutated bytes, peer close, terminal failures and retry")
  func inbound(_ session: ConnectVault.Session, _ bytes: Data) throws -> Data {
    let step = try session.advance(tlsState: 1, plaintext: bytes) { _ in fatalError() }
    precondition(step.ready && step.outbound.isEmpty)
    return step.plaintext
  }
  func write(_ session: ConnectVault.Session, _ count: Int, allowed: Bool = false) throws -> Bool {
    let bytes = Data((Data([2,0,0,0,1,0,1,0,0]) + Data(repeating: 42, count: count)).prefix(count))
    let result = try session.advance(tlsState: 1, plaintext: Data(), write: bytes) { input in
      precondition(allowed && bytes == input)
      return Data([99])
    }
    precondition(result.outbound == Data([99]) && result.plaintext.isEmpty)
    return result.ready
  }
  let approval = Data("UCO1".utf8)
  let frame = Data([8,255,255,255,255,0,0,0,12]) + Data("UCO1UCR1UCE1".utf8)
  let finish = Data([3,0,0,0,1,0,0,0,0])
  for split in 0...frame.count {
    let stream = try waiting()
    let partial = try receive(stream, "UC")
    precondition(!partial)
    let first = try inbound(stream, Data("O1".utf8) + frame.prefix(split))
    precondition(first == frame.prefix(split))
    let second = try inbound(stream, frame.dropFirst(split) + finish)
    precondition(first + second == frame + finish)
    try invalid { try receive(stream, "U") }
  }
  for bad in [Data([0]), Data([9]), Data([1,0,0,0,0,0,0,0,0]), Data([2,0,0,0,1,0,1,0,1]),
              Data([4,0,0,0,1,0,0,0,1]), frame + approval] {
    try invalid { _ = try inbound(waiting(), approval + bad); return true }
  }
  func approved() throws -> ConnectVault.Session {
    let session = try waiting()
    let ok = try receive(session, "UCO1")
    precondition(ok)
    return session
  }
  try invalid { try write(resume(), 1) }
  try invalid { try write(waiting(), 1) }
  for count in [0, 16385] { try invalid { try write(approved(), count) } }
  let writable = try approved()
  for count in [1, 16384] {
    let ok = try write(approved(), count, allowed: true)
    precondition(ok)
  }
  let maxFrame = Data([2,0,0,0,1,0,1,0,0]) + Data(repeating: 85, count: 65536)
  let delivered = try inbound(writable, maxFrame)
  precondition(delivered == maxFrame)
  print("PASS: mock M3 coalesced/split headers and payload, duplicate approval, write gating and limits")
  let inFlight = try resume()
  try storage.forget(scope, session: other)
  reject { _ = try resume() }
  try register().accept {}
  reject { _ = try inFlight.advance(tlsState: 1, plaintext: Data()) { _ in fatalError() } }
  try invalid { try receive(channel, "UCO1") }
  try invalid { try write(writable, 1) }
  let locked = try resume()
  backend.blocked = true
  reject { _ = try locked.advance(tlsState: 1, plaintext: Data()) { _ in fatalError() } }
  reject { try storage.forget(scope, account: user) }
  backend.blocked = false
  reject { _ = try resume() }
  try storage.forget(scope, account: user)
  reject { _ = try resume() }
  try register(65).accept {}
  reject { _ = try resume() }
}
try activationChecks()
print("PASS: mock UCA1 scope, acceptance, exact frame, ready gate, single write, revocation and token checks")

func grantChecks() throws {
  let backend = MemoryBackend()
  let storage = ConnectVault(backend)
  let refresh = String(repeating: "a9", count: 32)
  let key = String(repeating: "-_", count: 21) + "A"
  let remote = #","remote":{"device_id":"\#(other)","refresh":"\#(refresh)"}"#
  let push = #","push":{"device_id":"\#(user)","refresh":"\#(refresh)","key":"\#(key)"}"#
  let both = remote + push
  func submit(_ suffix: String) throws -> ConnectPair {
    let writer = try storage.bind(scope, device: device, since: storage.begin())
    let pair = ConnectPair(scope, store: writer)
    try pair.request(claim)
    _ = try pair.filter(Data("{\"type\":\"claimed\"}\n".utf8), ready: true)
    try pair.request(poll)
    let base = String(decoding: paired.dropLast(2), as: UTF8.self).replacingOccurrences(of: token, with: token.lowercased())
    let frame = Data((base + suffix + "}\n").utf8)
    for byte in frame.dropLast() {
      let part = try pair.filter(Data([byte]), ready: true)
      precondition(part.isEmpty)
    }
    let clean = try pair.filter(Data([10]), ready: true)
    precondition(clean == Data((#"{"type":"paired","session_id":"\#(id)","account_id":"\#(user)","stored":true}"# + "\n").utf8))
    return pair
  }
  for invalid in [push + remote, remote + remote, push + push, #","push":null"#,
                  remote.replacingOccurrences(of: "4ccc", with: "5ccc"),
                  push.replacingOccurrences(of: "8bbb", with: "7bbb"),
                  remote.replacingOccurrences(of: refresh, with: String(refresh.dropLast())),
                  push.replacingOccurrences(of: refresh, with: refresh + "0"),
                  push.replacingOccurrences(of: refresh, with: refresh.dropLast() + "x"),
                  push.replacingOccurrences(of: key, with: key + "="),
                  push.replacingOccurrences(of: key, with: key.dropLast() + "B"),
                  push.replacingOccurrences(of: "-_", with: "+/"),
                  push.replacingOccurrences(of: key, with: String(key.dropLast())),
                  both + #","extra":true"#] {
    reject { _ = try submit(invalid) }
    precondition(backend.items.isEmpty)
  }
  backend.failNextWrite = true
  reject { _ = try submit(both) }
  let failed = try submit(both)
  backend.failNextWrite = true
  reject { try failed.accept(session: id, account: user) { fatalError() } }
  precondition(backend.items.isEmpty)
  reject { try submit(both).accept(session: id, account: user) { throw ConnectFailure.invalid } }
  precondition(backend.items.isEmpty)
  _ = try submit(both)
  precondition(backend.items.isEmpty)
  struct Snapshot: Decodable { let remote, push: ConnectGrant? }
  for suffix in ["", remote, push, both] {
    try submit(suffix).accept(session: id, account: user) {}
    let bytes = backend.items.values.first!
    let entry = try PropertyListDecoder().decode([String: Snapshot].self, from: bytes)[id]!
    precondition(entry.remote == (suffix.contains(remote) ? ConnectGrant(deviceID: other, refresh: Data(refresh.utf8), key: nil) : nil))
    let raw = Data(base64Encoded: String(repeating: "+/", count: 21) + "A=")!
    precondition(entry.push == (suffix.contains(push) ? ConnectGrant(deviceID: user, refresh: Data(refresh.utf8), key: raw) : nil))
    if suffix == both {
      reject { _ = try submit(remote) }
      reject { _ = try submit(both.replacingOccurrences(of: key, with: pin)) }
      reject { _ = try submit(both.replacingOccurrences(of: refresh, with: String(repeating: "f", count: 64))) }
    }
    reject { try submit(suffix).accept(session: id, account: user) { throw ConnectFailure.invalid } }
    precondition(backend.items.values.first == bytes)
    if suffix.contains(push) { try storage.forget(scope, account: user) }
    else { try storage.forget(scope, session: id) }
    precondition(backend.items.isEmpty)
  }
  func origin(_ value: String) -> String { #","relay_origin":"\#(value)""# }
  let target = "https://relay.example:8443"
  let bound = origin(target)
  for bad in ["", "http://relay.example", "HTTPS://relay.example", "https://Relay.example",
              "https://a@relay.example", "https://relay.example/", target + "/x", target + "?",
              target + "#frag", "https://relay.example:443", "https://a:0", "https://a:65536",
              "https://a:080", "https://a:", "https://a.", "https://a..b", "https://-a",
              "https://%61", "https://127.1", "https://0177.0.0.1", "https://[0:0::1]", target + " "] {
    reject { _ = try submit(push + origin(bad)) }
  }
  for bad in [bound, both + bound + bound, remote + bound + push, remote + #","relay_origin":null"#] {
    reject { _ = try submit(bad) }
  }
  for valid in ["https://relay.example", "https://[::1]", "https://127.0.0.1:8443"] {
    _ = try submit(remote + origin(valid))
  }
  final class Hop: RelayTransport {
    var posted: ((HTTPURLResponse?, Data) -> Void)?
    var opened: (() -> Void)?
    var ended: ((Bool) -> Void)?
    var reader: ((Data?) -> Void)?
    var writer: ((Bool) -> Void)?
    var cancelled = false
    let endpoint = URL(string: "https://relay.example:8443/v1/refresh/\(id)/\(other)/relay")!
    func post(_ request: URLRequest, completion: @escaping (HTTPURLResponse?, Data) -> Void) {
      precondition(request.httpMethod == "POST" && request.httpBody == Data() && request.url == endpoint)
      precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + String(repeating: "a9", count: 32))
      posted = completion
    }
    func respond(_ status: Int = 201, expiry: String = "1700000120", wrongURL: Bool = false,
                 credential: String = id, byte: String = "b") {
      let url = wrongURL ? URL(string: "https://other.example")! : endpoint
      let headers = status == 307 ? ["Location":"https://other.example"] : [:]
      let body = #"{"credentialId":"\#(credential)","bearer":"\#(String(repeating: byte, count: 64))","expiresAt":\#(expiry)}"#
      posted!(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers), Data(body.utf8))
    }
    func upgrade(_ request: URLRequest, opened: @escaping () -> Void, ended: @escaping (Bool) -> Void) {
      precondition(request.url?.absoluteString == "wss://relay.example:8443/v1/relay/\(id)/\(other)/device")
      precondition(request.httpMethod == "GET" && request.value(forHTTPHeaderField: "Sec-WebSocket-Protocol") == nil)
      precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + String(repeating: "b", count: 64))
      self.opened = opened; self.ended = ended
    }
    func receive(_ completion: @escaping (Data?) -> Void) { reader = completion }
    func send(_ bytes: Data, completion: @escaping (Bool) -> Void) {
      precondition((1...65536).contains(bytes.count)); writer = completion
    }
    func cancel() { cancelled = true }
  }
  var replies = [String]()
  func track(_ reply: ConnectRelay.Reply) {
    switch reply {
    case .opened: replies.append("open")
    case .failed: replies.append("error")
    case .done: replies.append("null")
    case .bytes(let data): replies.append(String(data.count))
    }
  }
  var clock: Int64 = 1700000000
  func start(_ hop: Hop, _ server: ConnectScope = scope) throws -> ConnectRelay {
    replies.removeAll()
    let registration = try storage.resume(server, account: user, session: id)
    let relay = ConnectRelay(registration, transport: hop, now: { clock })
    relay.open(track)
    return relay
  }
  for suffix in [both, push, push + bound] {
    try submit(suffix).accept(session: id, account: user) {}
    precondition(storage.hasRelayBinding(scope, account: user, session: id, purpose: .push) == suffix.hasSuffix(bound))
    let hop = Hop(), relay = try start(hop)
    precondition(relay.closed && hop.posted == nil && replies == ["error"])
    reject { _ = try submit(both + bound) }
    try storage.forget(scope, account: user)
  }
  let pending = try submit(both + bound)
  reject { _ = try start(Hop()) }
  try pending.accept(session: id, account: user) {}
  reject { _ = try submit(both + origin("https://other.example")) }
  reject { _ = try start(Hop(), rotated) }
  let invalid: [(Hop) -> Void] = [ { $0.respond(307) }, { $0.respond(200) }, { $0.respond(wrongURL: true) },
    { $0.respond(expiry: "1700000000") }, { $0.respond(expiry: "1700000121") }, { $0.respond(expiry: "1700000120.0") },
    { $0.respond(expiry: "\"2030-01-01T00:00:00Z\"") }, { $0.respond(credential: "mock-id") },
    { $0.respond(byte: "A") }, { $0.respond(byte: "") } ]
  for send in invalid {
    let hop = Hop(), relay = try start(hop)
    send(hop)
    precondition(relay.closed && replies == ["error"] && hop.opened == nil && hop.cancelled)
  }
  let stale = Hop(), timeout = try start(stale)
  stale.respond(); clock += 120; stale.opened!(); clock -= 120
  precondition(timeout.closed && replies == ["error"])
  let hop = Hop(), relay = try start(hop)
  hop.respond(); precondition(replies.isEmpty); hop.opened!()
  relay.read(track); relay.read(track); hop.reader!(Data([1]))
  relay.read(track); hop.reader!(Data(count: 65536))
  relay.write(Data(), track); relay.write(Data(count: 65537), track)
  relay.write(Data(count: 65536), track); hop.writer!(true)
  relay.read(track); hop.ended!(true); relay.read(track); relay.close()
  precondition(replies == ["open", "error", "1", "65536", "error", "error", "null", "null", "null"])
  for n in [0, 65537] {
    let h = Hop(), r = try start(h)
    h.respond(); h.opened!(); r.read(track); h.reader!(Data(count: n))
    precondition(r.closed && replies == ["open", "error"])
  }
  let closing = Hop(), link = try start(closing)
  closing.respond(); closing.opened!(); link.read(track); link.write(Data([1]), track)
  link.close(); closing.reader!(Data([1])); closing.writer!(true)
  precondition(replies == ["open", "error", "error"])
  let revoked = Hop(), old = try start(revoked)
  try storage.forget(scope, session: id)
  try submit(both + bound).accept(session: id, account: user) {}
  revoked.respond()
  precondition(old.closed && revoked.opened == nil && replies == ["error"])
  try storage.forget(scope, session: id)
  precondition(backend.items.isEmpty)
  print("PASS: mock relay Unix TTL, UUID/hex, WSS device path, binary limits, pending read, EOF, close, re-enrollment")
  print("PASS: M3 canonical origin, inert legacy, push-only, scoped single-hop POST, redirect and expiry rejection")
  print("PASS: mock optional grants, strict framing, redaction, storage, rollback, immutable retry and deletion")
}
try grantChecks()

// No platform Keychain or notification center. Use the same vault, wire parser,
// registration and claim path as Runner with an in-memory single-use record.
func tapChecks() throws {
  let backend = MemoryBackend(), storage = ConnectVault(backend)
  let origin = "https://example.test", key = Data(repeating: 9, count: 32)
  let auth = Data(repeating: 97, count: 64), leaf = Data(repeating: 0, count: 32)
  let writer = try storage.bind(scope, device: leaf, since: storage.begin())
  let receipt = try auth.withUnsafeBytes {
    try writer.stage(scope, session: other, account: user, token: $0, remote: nil,
                     push: ConnectGrant(deviceID: id, refresh: auth, key: key), relayOrigin: origin, directOrigin: origin)
  }
  try receipt.accept {}
  let session = try storage.resume(scope, account: user, session: other)
  _ = try session.advance(tlsState: 1, plaintext: Data()) { $0 }
  _ = try session.advance(tlsState: 1, plaintext: Data("UCO1".utf8)) { $0 }
  try storage.remember(scope, account: user, session: other, fingerprint: pin, directOrigin: origin, remote: false) { $0.device }
  precondition(storage.restore { $0.device } != nil)
  let now = Int64(Date().timeIntervalSince1970)
  let item = SharedPushItem(server: UUID(uuidString: id)!, account: UUID(uuidString: user)!,
                            session: UUID(uuidString: other)!, device: UUID(uuidString: id)!, generation: UUID(),
                            key: key, expiresAt: now + 600, completed: true, failed: true, waiting: true, minimumSeconds: 5)
  let json = """
  {"v":1,"event_id":"\(id)","server_id":"\(id)","account_id":"\(user)","session_id":"\(other)",
   "conversation_id":"\(user)","revision":7,"event":"completed","elapsed_ms":5000,"issued_at":\(now),"expires_at":\(now + 30)}
  """
  let tap = try PushTap(verified: PushEvent(Data(json.utf8)), item: item, now: now)
  let handle = UUID(), inbox = ConnectTapInbox()
  inbox.offer(handle); inbox.offer(handle)
  precondition(inbox.pop() == handle && inbox.pop() == nil)
  precondition((try? tap.validated(item, now: now + 30)) == nil)
  let fields: [String: Any] = ["serverId": id, "accountId": user, "sessionId": other]
  let binding = try PushSession(fields)
  var regular = fields
  regular["accountId"] = "00000000-0000-0000-0000-000000000001"
  let direct = try PushSession(regular)
  let engine = UUID()
  let before = backend.items
  var shared: SharedPushItem?
  let apns = Data([0, 0xab, 0xff])
  var options = fields
  options["consent"] = "push-v2"
  var update = fields
  update.merge(["deviceId": id, "expiresAt": now + 600, "completed": true, "failed": true,
                "waiting": true, "minimumSeconds": 5]) { _, new in new }
  var plain = Data()
  for uuid in [binding.server, binding.account, binding.session, item.device] {
    withUnsafeBytes(of: uuid.uuid) { plain.append(contentsOf: $0) }
  }
  plain.append(key)
  func prepare(_ bytes: Data) throws -> [String: Any] {
    let attempt = try storage.beginBroker(options, engine: engine)
    let (ascii, pub) = try storage.prepareBroker(attempt, token: apns, authorized: true) {
      BrokerEnvelope(publicKey: Data([7])) { _ in bytes }
    }
    precondition(ascii == Data("00abff".utf8) && pub == Data([7]))
    var args = update
    args["attempt"] = attempt.uuidString.lowercased()
    args["wrappedKey"] = Data(repeating: 0, count: 256)
    return args
  }
  func commit(_ args: [String: Any], allowed: Bool = true) throws {
    try storage.commitBroker(args, engine: engine, authorized: allowed, current: { shared }, save: { shared = $0 })
  }
  func clear(_ target: PushSession) throws {
    try storage.clearBroker(target, current: { shared }, remove: { shared = nil })
  }
  reject { _ = try storage.beginBroker(fields, engine: engine) }
  let denied = try storage.beginBroker(options, engine: engine)
  reject { _ = try storage.prepareBroker(denied, token: apns, authorized: false) { fatalError() } }
  for bad in [Data(), Data(repeating: 1, count: 257)] {
    reject { _ = try storage.prepareBroker(denied, token: bad, authorized: true) { fatalError() } }
  }
  for offset in [0, 16, 32, 48] {
    var wrong = plain; wrong[offset] ^= 1
    reject { try commit(prepare(wrong)) }
  }
  reject { try commit(prepare(plain.dropLast())) }
  reject { try commit(prepare(plain), allowed: false) }
  for (field, value) in ["wrappedKey": Data(), "expiresAt": now + 90000, "minimumSeconds": 1.0,
                         "completed": 1, "extra": true] as [String: Any] {
    var bad = try prepare(plain); bad[field] = value
    reject { try commit(bad) }
  }
  let late = try prepare(plain)
  try clear(binding)
  reject { try commit(late) }
  let stale = try prepare(plain), newer = try prepare(plain)
  reject { try commit(stale) }
  backend.failNextWrite = true
  reject { try commit(newer) }
  let failed = try prepare(plain)
  reject { try storage.commitBroker(failed, engine: engine, authorized: true, current: { nil }, save: { _ in throw InvalidPush() }) }
  precondition(shared == nil && backend.items == before)
  let valid = try prepare(plain)
  var wins = 0
  let lock = NSLock()
  DispatchQueue.concurrentPerform(iterations: 32) { _ in
    if (try? commit(valid)) != nil { lock.lock(); wins += 1; lock.unlock() }
  }
  precondition(wins == 1 && shared?.key == key)
  let generation = shared!.generation
  try commit(prepare(plain))
  precondition(shared?.generation == generation)
  let restarted = ConnectVault(backend)
  let deviceID = try restarted.brokerState(binding, current: { shared })
  precondition(deviceID == id && !restarted.brokerTokenChanged(apns, current: { shared }))
  precondition(restarted.brokerTokenChanged(Data([9]), current: { shared }))
  reject { _ = try restarted.brokerState(direct, current: { shared }) }
  try clear(direct)
  update["waiting"] = false
  reject { try storage.updateBroker(update, authorized: false, current: { shared }, save: { _ in fatalError() }) }
  try storage.updateBroker(update, authorized: true, current: { shared }, save: { shared = $0 })
  precondition(shared?.waiting == false && shared?.generation == generation && shared?.key == key)
  let fresh = try PushTap(verified: PushEvent(Data(json.utf8)), item: shared!, now: now)
  var pending: PushTap? = fresh
  func consume(_ target: PushSession, allowed: Bool = true) throws -> [String: Any] {
    try storage.consumeBrokerTap(handle, scope: target, authorized: allowed, take: { id in
      guard id == handle, let value = pending else { throw InvalidPush() }
      pending = nil; return value
    }, current: { shared })
  }
  let result = try consume(binding)
  precondition(result.count == 11 && result["elapsed_ms"] as? Int64 == 5000)
  reject { _ = try consume(binding) }
  pending = fresh; reject { _ = try consume(direct) }
  pending = fresh; reject { _ = try consume(binding, allowed: false) }
  pending = fresh; wins = 0
  DispatchQueue.concurrentPerform(iterations: 32) { _ in
    if (try? consume(binding)) != nil { lock.lock(); wins += 1; lock.unlock() }
  }
  precondition(wins == 1)
  let delayed = try prepare(plain)
  try clear(binding)
  reject { try commit(delayed) }
  pending = fresh; reject { _ = try consume(binding) }
  precondition(shared == nil && backend.items == before)
  // Direct login has neither a Connect registration nor a signing identity.
  let standalone = MemoryBackend(), independent = ConnectVault(standalone)
  regular["consent"] = "push-v2"
  let ticket = try independent.beginBroker(regular, engine: engine)
  withUnsafeBytes(of: direct.account.uuid) { plain.replaceSubrange(16..<32, with: $0) }
  _ = try independent.prepareBroker(ticket, token: apns, authorized: true) {
    BrokerEnvelope(publicKey: Data([7])) { _ in plain }
  }
  var directArgs = valid
  directArgs["attempt"] = ticket.uuidString.lowercased()
  directArgs["accountId"] = regular["accountId"]
  try independent.commitBroker(directArgs, engine: engine, authorized: true, current: { nil }, save: { shared = $0 })
  precondition(standalone.items.count == 1 && shared?.account == direct.account)
  print("PASS: mock APNs broker, direct and Connect, strict OAEP payload binding, rollback, 32-way commit/tap, rotation, update, replay, clear")

}
try tapChecks()

func sessionPushChecks() throws {
  let backend = MemoryBackend(), storage = ConnectVault(backend)
  let origin = "https://example.test", auth = Data(repeating: 97, count: 64)
  let remote = ConnectGrant(deviceID: other, refresh: auth, key: nil)
  let writer = try storage.bind(scope, device: Data(count: 32), since: storage.begin())
  let receipt = try auth.withUnsafeBytes {
    try writer.stage(scope, session: other, account: user, token: $0, remote: remote,
                     push: nil, relayOrigin: origin, directOrigin: origin)
  }
  try receipt.accept {}
  let record = backend.items.keys.first!
  struct Snapshot: Decodable { let remote, push: ConnectGrant?; let token: Data }
  func check(_ grant: ConnectGrant?) throws {
    let entry = try PropertyListDecoder().decode([String: Snapshot].self, from: backend.items[record]!)[other]!
    precondition(entry.remote == remote && entry.token == auth && entry.push == grant)
    precondition(backend.items.count == 2 && storage.restore { $0.device } != nil)
  }
  typealias Session = ConnectVault.Session
  func receive(_ tls: Session, _ bytes: Data) throws -> Data {
    let step = try tls.advance(tlsState: 1, plaintext: bytes) { _ in fatalError() }
    precondition(step.ready && step.outbound.isEmpty)
    return step.plaintext
  }
  func active() throws -> Session {
    let tls = try storage.resume(scope, account: user, session: other)
    reject { _ = try tls.pushTicket() }
    _ = try tls.advance(tlsState: 1, plaintext: Data()) { _ in Data([1]) }
    reject { _ = try tls.pushTicket() }
    _ = try receive(tls, Data("UCO1".utf8))
    return tls
  }
  func frame(_ kind: UInt8, _ body: Data) -> Data {
    Data([kind,255,255,255,255,0,0,0,UInt8(body.count)]) + body
  }
  func send(_ tls: Session, _ enabled: Bool) throws {
    let expected = frame(9, Data((enabled ? "enable" : "disable").utf8))
    let step = try tls.advance(tlsState: 1, plaintext: Data(), change: (enabled, tls.pushTicket())) {
      precondition($0 == expected); return Data([88])
    }
    precondition(step.ready && step.outbound == Data([88]) && step.plaintext.isEmpty && tls.pushResult == nil)
    reject { _ = try tls.pushTicket() }
  }
  let tls = try active()
  reject { _ = try tls.pushTicket() }
  try storage.remember(scope, account: user, session: other, fingerprint: pin, directOrigin: origin, remote: true) { $0.device }
  let grant = ConnectGrant(deviceID: id, refresh: Data(repeating: 98, count: 64), key: Data(repeating: 9, count: 32))
  var uuid = UUID(uuidString: id)!.uuid
  let body = withUnsafeBytes(of: &uuid) { Data($0) } + grant.refresh + grant.key!
  let success = frame(10, body), ordinary = frame(2, Data([9,10,1]))
  try send(tls, false) // server-only grant, no local key
  _ = try receive(tls, frame(10, Data("disabled".utf8)))
  precondition(tls.pushResult == "disabled")
  try check(nil)
  for split in 0...success.count {
    try send(tls, true)
    let first = try receive(tls, ordinary + success.prefix(split))
    precondition(first == ordinary && tls.pushResult == (split == success.count ? "enabled" : nil))
    let second = try receive(tls, success.dropFirst(split) + ordinary)
    precondition(second == ordinary && tls.pushResult == (split == success.count ? nil : "enabled"))
    try check(grant)
    let existing = try tls.advance(tlsState: 1, plaintext: Data(), change: (true, tls.pushTicket())) { _ in fatalError() }
    precondition(existing.outbound.isEmpty && tls.pushResult == "denied")
    try send(tls, false)
    for byte in frame(10, Data("disabled".utf8)) {
      let result = try receive(tls, Data([byte])); precondition(result.isEmpty)
    }
    precondition(tls.pushResult == "disabled")
    try check(nil)
  }
  for status in ["denied", "unavailable"] {
    try send(tls, true)
    let result = try receive(tls, frame(10, Data(status.utf8)))
    precondition(result.isEmpty && tls.pushResult == status)
  }
  var wrongID = success, upper = success, invalidUUID = success
  wrongID[2] = 1; upper[25] = 65; invalidUUID[15] = 0
  for invalid in [wrongID, upper, invalidUUID, frame(10, body.dropLast()), frame(10, Data("disabled".utf8)),
                  frame(10, Data("Denied".utf8)), success + success, success + Data([9])] {
    let stream = try active()
    try send(stream, true)
    reject { _ = try receive(stream, invalid) }
    try check(nil)
  }
  reject { _ = try receive(active(), Data([10])) }
  let raw = try active()
  reject { _ = try raw.advance(tlsState: 1, plaintext: Data(), write: ordinary + Data([9])) { _ in fatalError() } }
  let stale = try active()
  try send(stale, true)
  try send(tls, true)
  reject { _ = try receive(stale, success) }
  backend.failNextWrite = true
  reject { _ = try receive(tls, success) }
  try check(nil)
  print("PASS: session push 122 splits, coalescing, redaction, grant lifecycle, raw writes, stale and malformed replies, storage failure")
}
try sessionPushChecks()
