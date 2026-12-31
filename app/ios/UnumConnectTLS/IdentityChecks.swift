// Run after PairChecks.swift. Exercise the ConnectPair receipt with no Security objects.
final class IdentityMock: RegistrationBackend {
  var record: RegistrationBinding?
  var discarded = false
  func createExclusive(_ address: RegistrationAddress) throws -> String { address.keyID }
  func adopt(_ handle: String, binding: RegistrationBinding) throws {
    precondition(handle == binding.address.keyID && record == nil)
    record = binding
  }
  func discardPending(_ handle: String, address: RegistrationAddress) throws {
    precondition(handle == address.keyID)
    record = nil
    discarded = true
  }
}
func receiptCheck(_ failAck: Bool) throws {
  let mock = IdentityMock()
  let candidate = try RegistrationCandidate(scope, backend: mock)
  let pair = try stage()
  reject { try pair.accept(session: user, account: id) { fatalError() } }
  func finish() throws {
    try pair.accept(session: id, account: user) {
      try candidate.acceptStored(account: user, session: id) {
        precondition(mock.record?.account == user && mock.record?.session == id)
        if failAck { throw ConnectFailure.invalid }
      }
    }
  }
  if failAck { reject { try finish() } } else { try finish() }
  try candidate.discard()
  precondition(mock.discarded == failAck && (mock.record == nil) == failAck)
}
try receiptCheck(false)
try receiptCheck(true)
print("PASS: paired receipt adoption and acknowledgement rollback")
