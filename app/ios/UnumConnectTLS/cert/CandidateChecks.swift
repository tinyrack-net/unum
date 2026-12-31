// Synthetic IDs and integer handles only.
final class MockRegistrations: RegistrationBackend {
  var serial = 0
  var pending = [Data: Int]()
  var approved: RegistrationBinding?
  var saved: RegistrationBinding?
  var deletes = 0
  func createExclusive(_ address: RegistrationAddress) throws -> Int {
    guard pending[address.tag] == nil else { throw ConnectFailure.invalid }
    serial += 1
    pending[address.tag] = serial
    return serial
  }
  func adopt(_ handle: Int, binding: RegistrationBinding) throws {
    guard let receipt = approved, receipt.address.tag == binding.address.tag,
          receipt.session == binding.session, receipt.account == binding.account,
          pending[binding.address.tag] == handle, saved == nil else { throw ConnectFailure.invalid }
    saved = binding
    pending.removeValue(forKey: binding.address.tag)
  }
  func discardPending(_ handle: Int, address: RegistrationAddress) throws {
    guard pending[address.tag] == handle else { throw ConnectFailure.invalid }
    pending.removeValue(forKey: address.tag)
    deletes += 1
  }
}
func reject(_ f: () throws -> Void) {
  do { try f(); fatalError("unexpected success") } catch is ConnectFailure {} catch { fatalError() }
}
let a = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
let b = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
func sample(_ server: String, _ pin: UInt8) throws -> ConnectScope {
  try ConnectScope(["serverId": server, "serverCertSha256": String(Data(repeating: pin, count: 32).base64EncodedString().dropLast())])
}
let scope = try sample(a, 0)
let store = MockRegistrations()
func candidate() throws -> RegistrationCandidate<MockRegistrations> { try RegistrationCandidate(scope, backend: store) }
let one = try candidate(), two = try candidate()
let id = one.address.keyID
let tags = try [scope, sample(b, 0), sample(a, 1)].map { try RegistrationAddress(storedID: id, scope: $0).tag }
precondition(tags[0] == one.address.tag && Set(tags + [two.address.tag]).count == 4)
try one.withPendingHandle { h in
  precondition(h == 1)
  reject { try one.discard() }
}
store.approved = RegistrationBinding(address: one.address, account: a, session: b)
reject { try two.acceptStored(account: a, session: b) }
try two.discard(); try two.discard()
reject { try two.acceptStored(account: a, session: b) }
for (user, session) in [(a, a), (b, b)] {
  let other = try candidate()
  store.approved = RegistrationBinding(address: other.address, account: a, session: b)
  reject { try other.acceptStored(account: user, session: session) }
  try other.discard()
}
store.approved = RegistrationBinding(address: one.address, account: a, session: b)
try one.acceptStored(account: a, session: b)
try one.discard()
reject { try one.acceptStored(account: a, session: b) }
precondition(store.saved?.address.keyID == id && store.deletes == 3 && store.pending.isEmpty)
let replaced = try candidate()
store.pending[replaced.address.tag] = 999
reject { try replaced.discard() }
reject { try replaced.withPendingHandle { _ in } }
precondition(store.pending[replaced.address.tag] == 999)
print("PASS: UUID scope, receipt binding, ownership, reentry and discard")
