import Foundation
import JOSESwift
import UserNotifications

// Separate executables share only synthetic event metadata and the test root.
let args = CommandLine.arguments
if args.count == 6, args[1] == "claim" {
    let disk = FilePushReplayStore(root: URL(fileURLWithPath: args[2]),
                                   device: UUID(uuidString: args[3])!, generation: UUID(uuidString: args[4])!)
    let event = try PushEvent(Data(args[5].utf8))
    exit(try disk.transaction { $0.claim(event, now: 100) } ? 0 : 10)
}

final class MockStore: PushReplayStore {
    var state = ReplayWindow()
    var unavailable = false
    var afterCommit: (() -> Void)?
    func transaction(_ update: (inout ReplayWindow) -> Bool) throws -> Bool {
        if unavailable { throw InvalidPush() }
        guard update(&state) else { return false }
        afterCommit?()
        return true
    }
}

var count = 0
func check(_ ok: Bool, line: Int = #line) {
    guard ok else { print("FAIL line \(line)"); exit(1) }
    count += 1
}
func randomKey() -> Data { Data((0..<32).map { _ in UInt8.random(in: 0...255) }) }
let key = randomKey()
let scope = PushSession(server: UUID(), account: UUID(), session: UUID())
let binding = PushBinding(session: scope, key: key)
var active: PushBinding? = binding
var now: Int64 = 100
let store = MockStore()
let verifier = PushVerifier(current: { active }, unixSeconds: { now }, replay: store)
let eventID = UUID().uuidString.lowercased()
let conversation = UUID().uuidString.lowercased()
let json = """
{"v":1,"event_id":"\(eventID)","server_id":"\(scope.server.uuidString.lowercased())",
"account_id":"\(scope.account.uuidString.lowercased())","session_id":"\(scope.session.uuidString.lowercased())",
"conversation_id":"\(conversation)","revision":2,"event":"completed","issued_at":100,"expires_at":200}
"""
func seal(_ text: String) -> String {
    let header = JWEHeader(keyManagementAlgorithm: .direct, contentEncryptionAlgorithm: .A256GCM)
    guard let encoder = Encrypter(keyManagementAlgorithm: .direct, contentEncryptionAlgorithm: .A256GCM, encryptionKey: key),
          let jwe = try? JWE(header: header, payload: Payload(Data(text.utf8)), encrypter: encoder)
    else { print("FAIL fixture"); exit(1) }
    return jwe.compactSerializedString
}
func verify(_ token: String) -> PushEvent? { verifier.verify(["jwe": token]) }
let token = seal(json)
check(verifier.verify(["jwe":token, "extra":""]) == nil)
check(verifier.verify(["other":token]) == nil)
for bad in ["", token + "=", token + ".", String(repeating: "x", count: 4097),
            token.replacingOccurrences(of: "..", with: ".AQ.")] { check(verify(bad) == nil) }
for i in [0, 2, 3, 4] {
    var parts = token.components(separatedBy: ".")
    parts[i] = (parts[i].first == "A" ? "B" : "A") + parts[i].dropFirst()
    check(verify(parts.joined(separator: ".")) == nil)
}
for header in [#"{"alg":"dir","alg":"dir","enc":"A256GCM"}"#, #"{"alg":"dir","enc":"A256GCM","kid":null}"#, #"{"alg":"dir","enc":"A128GCM"}"#] {
    let parsed = try? FlatObject.parse(Data(header.utf8))
    check(parsed != ["alg":.text("dir"), "enc":.text("A256GCM")])
}
for id in [scope.server, scope.account, scope.session] {
    check(verify(seal(json.replacingOccurrences(of: id.uuidString.lowercased(), with: UUID().uuidString.lowercased()))) == nil)
}
for value in ["-0", "-1", "2.0", "2e0", "02", "true", "null", "[]", "9223372036854775808"] {
    check(verify(seal(json.replacingOccurrences(of: "revision\":2", with: "revision\":" + value))) == nil)
}
for (from, to) in [("completed", "unknown"), ("v\":1", "v\":2"), ("expires_at\":200", "expires_at\":100"),
                   (eventID, "00000000-0000-3000-8000-000000000000"),
                   (eventID, "00000000-0000-4000-7000-000000000000"),
                   (conversation, "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"),
                   ("}", ",\"body\":null}"), ("}", #", "\u0076":1}"#), ("}", ",}"), ("}", "}{}") ] {
    check(verify(seal(json.replacingOccurrences(of: from, with: to))) == nil)
}
active = nil
check(verify(token) == nil)
for wrong in [randomKey(), Data(count: 16)] {
    active = PushBinding(session: scope, key: wrong)
    check(verify(token) == nil)
}
active = binding
now = 99
check(verify(token) == nil)
now = 200
check(verify(token) == nil)
now = 100
store.unavailable = true
check(verify(token) == nil)
store.unavailable = false
let rotating = PushVerifier(current: { active }, unixSeconds: {
    active = PushBinding(session: scope, key: key)
    return now
}, replay: store)
check(rotating.verify(["jwe":token]) == nil)
active = binding
check(verify(token)?.event == .completed)
check(verify(token) == nil)
func next(_ revision: Int, expiry: Int = 200) -> String {
    json.replacingOccurrences(of: eventID, with: UUID().uuidString.lowercased())
        .replacingOccurrences(of: "revision\":2", with: "revision\":\(revision)")
        .replacingOccurrences(of: "expires_at\":200", with: "expires_at\":\(expiry)")
}
check(verify(seal(json.replacingOccurrences(of: "revision\":2", with: "revision\":3"))) == nil)
check(verify(seal(next(2))) == nil)
now = 105
check(verify(seal(next(4, expiry: 110))) != nil)
now = 104
check(verify(seal(next(5))) == nil)
now = 111
check(verify(seal(next(3))) == nil)
check(verify(seal(json.replacingOccurrences(of: conversation, with: UUID().uuidString.lowercased()))) != nil)
let failed = next(5).replacingOccurrences(of: "completed", with: "failed").replacingOccurrences(of: "}", with: ",\"elapsed_ms\":0}")
check(verify(seal(failed))?.elapsedMs == 0)
let waiting = next(6).replacingOccurrences(of: "completed", with: "waiting").replacingOccurrences(of: "}", with: ",\"elapsed_ms\":null}")
let renderer = NotificationRenderer(verifier: verifier)
let info: [AnyHashable:Any] = ["aps":["alert":"ignored"], "jwe":seal(waiting)]
check(renderer.render(info).body == "Waiting for input")
let fallback = renderer.render(info)
check(fallback.body == NotificationRenderer.generic().body && fallback.userInfo.isEmpty)
store.afterCommit = { active = nil }
check(verify(seal(next(7))) == nil)
active = binding
let service = NotificationService(verifier: verifier)
let content = UNMutableNotificationContent()
content.userInfo = ["jwe": seal(next(8))]
let request = UNNotificationRequest(identifier: "mock", content: content, trigger: nil)
var callbacks = 0
store.afterCommit = { service.serviceExtensionTimeWillExpire() }
service.didReceive(request) { result in
    callbacks += 1
    check(result.body == NotificationRenderer.generic().body && result.userInfo.isEmpty)
}
service.serviceExtensionTimeWillExpire()
check(callbacks == 1)

func diskChecks() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let device = UUID()
    let first = try FilePushReplayStore.provision(root: root, device: device)
    func reopen() -> FilePushReplayStore {
        FilePushReplayStore(root: root, device: device, generation: first.generation)
    }
    func verifyDisk(_ disk: FilePushReplayStore, _ text: String) -> PushEvent? {
        PushVerifier(current: { active }, unixSeconds: { now }, replay: disk).verify(["jwe": seal(text)])
    }
    func worker() throws -> Process {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: args[0])
        child.arguments = ["claim", root.path, device.uuidString, first.generation.uuidString, json]
        try child.run()
        return child
    }
    let children = try (0..<8).map { _ in try worker() }
    children.forEach { $0.waitUntilExit() }
    check(children.map(\.terminationStatus).sorted() == [0] + Array(repeating: 10, count: 7))
    let restarted = try worker()
    restarted.waitUntilExit()
    check(restarted.terminationStatus == 10)
    check((try? FilePushReplayStore.provision(root: root, device: device)) == nil)
    now = 100
    check(verifyDisk(reopen(), json) == nil)
    let other = try FilePushReplayStore.provision(root: root, device: UUID())
    let original = try PushEvent(Data(json.utf8))
    let rolledBack = try other.transaction { state in
        _ = state.claim(original, now: 100)
        return false
    }
    check(!rolledBack && verifyDisk(other, json) != nil)
    let successor = try PushEvent(Data(next(4, expiry: 110).utf8))
    let lock = NSLock()
    var results = [Bool]()
    DispatchQueue.concurrentPerform(iterations: 24) { _ in
        let accepted = try! reopen().transaction { $0.claim(successor, now: 105) }
        lock.lock(); results.append(accepted); lock.unlock()
    }
    check(results.filter { $0 }.count == 1)
    now = 104
    check(verifyDisk(reopen(), next(5)) == nil)
    now = 111
    check(verifyDisk(reopen(), next(3)) == nil)
    active = nil
    let fresh = next(5)
    check(verifyDisk(first, fresh) == nil)
    active = binding
    check(verifyDisk(reopen(), fresh) != nil)
    let revoked = PushVerifier(current: { active }, unixSeconds: {
        active = nil
        return now
    }, replay: first)
    check(revoked.verify(["jwe": seal(next(6))]) == nil)
    try first.dispose()
    check((try? reopen().transaction { _ in true }) == nil)
    let replacement = try FilePushReplayStore.provision(root: root, device: device)
    check((try? first.dispose()) == nil)
    check((try? first.transaction { _ in true }) == nil)
    active = PushBinding(session: scope, key: key)
    check(verifyDisk(replacement, json) != nil)
    check(verifyDisk(other, json) == nil)
    try other.dispose()
    let folder = root.appendingPathComponent("replay-" + device.uuidString)
    let file = folder.appendingPathComponent(replacement.generation.uuidString)
    let values = try folder.resourceValues(forKeys: [.isExcludedFromBackupKey])
    check(values.isExcludedFromBackup == true)
    let saved = try Data(contentsOf: file)
    check(saved.range(of: key) == nil && saved.range(of: Data("completed".utf8)) == nil)
    var damaged = saved
    damaged[0] ^= 1
    try damaged.write(to: file)
    check(verifyDisk(replacement, fresh) == nil)
    try check(Data(contentsOf: file) == damaged)
    try fm.removeItem(at: file)
    check(verifyDisk(replacement, fresh) == nil && !fm.fileExists(atPath: file.path))
    try saved.write(to: file)
    // Force a commit failure after a successful read.
    let denied = PushVerifier(current: { active }, unixSeconds: {
        try! fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        return now
    }, replay: replacement)
    let output = NotificationRenderer(verifier: denied).render(["jwe": seal(fresh)])
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
    check(output.body == NotificationRenderer.generic().body && output.userInfo.isEmpty)
    check(verifyDisk(replacement, fresh) != nil)
    try replacement.dispose()
    try check(fm.contentsOfDirectory(atPath: root.path).isEmpty)
}
try diskChecks()
func sharingChecks() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    let item = SharedPushItem(server: scope.server, account: scope.account, session: scope.session,
                              device: UUID(), generation: UUID(), key: key, expiresAt: 190,
                              completed: true, failed: false, waiting: true, minimumSeconds: 10)
    var shared: SharedPushItem? = item
    var taps = [UUID: PushTap]()
    let build = { try NotificationRenderer.configured(root: root, now: { 111 }, current: { shared }) { tap in
        let id = UUID()
        taps[id] = tap
        return id
    } }
    let initial = try build()
    check(initial.render(["jwe":seal(json)]).body == NotificationRenderer.generic().body)
    check(initial.render(["jwe":seal(failed)]).body == NotificationRenderer.generic().body)
    check(taps.isEmpty)
    let content = initial.render(info)
    check(content.body == "Waiting for input")
    guard let id = PushTap.reference(content.userInfo), let tap = taps.removeValue(forKey: id) else { throw InvalidPush() }
    check(content.userInfo.count == 1 && content.userInfo[PushTap.field] as? String == id.uuidString.lowercased())
    check(PushTap.reference([PushTap.field: id.uuidString.lowercased(), "aps": [:]]) == nil)
    check(PushTap.reference([PushTap.field: "invalid"]) == nil)
    let saved = try JSONDecoder().decode(PushTap.self, from: JSONEncoder().encode(tap))
    let fieldsOut = try saved.validated(item, now: 112).flutterFields
    check(fieldsOut.count == 10 && fieldsOut["conversation_id"] as? String == conversation)
    check(fieldsOut["event"] as? String == "waiting" && fieldsOut["revision"] as? Int64 == 6)
    check((try? saved.validated(item, now: 110)) == nil)
    check((try? saved.validated(item, now: 190)) == nil)
    for (name, value) in ["generation": UUID().uuidString, "device": UUID().uuidString,
                          "account": UUID().uuidString, "waiting": false] as [String: Any] {
        var changed = try JSONSerialization.jsonObject(with: JSONEncoder().encode(item)) as! [String: Any]
        changed[name] = value
        let other = try JSONDecoder().decode(SharedPushItem.self, from: JSONSerialization.data(withJSONObject: changed))
        check((try? saved.validated(other, now: 112)) == nil)
    }
    let restarted = try build()
    check(restarted.render(info).body == NotificationRenderer.generic().body)
    check(taps.isEmpty)
    let broken = try NotificationRenderer.configured(root: root, now: { 111 }, current: { shared },
                                                      publish: { _ in throw InvalidPush() })
    let noStore = broken.render(["jwe":seal(next(7).replacingOccurrences(of: "completed", with: "waiting"))])
    check(noStore.userInfo.isEmpty && noStore.body == NotificationRenderer.generic().body)
    shared = nil
    check(restarted.render(["jwe":seal(next(8))]).body == NotificationRenderer.generic().body)
    check((try? build()) == nil)
    check(!item.valid(at: 190))
    check(!item.valid(at: 191))
    check(item.valid(at: 189))
    let fields = try JSONSerialization.jsonObject(with: JSONEncoder().encode(item)) as! [String: Any]
    check(Set(fields.keys) == ["server","account","session","device","generation","key","expiresAt","completed","failed","waiting","minimumSeconds"])
}
try sharingChecks()
print("PASS \(count) synthetic checks")
