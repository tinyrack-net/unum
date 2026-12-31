import CryptoKit
import Foundation
import Security

// Local only. The ID is not a credential or a caller-supplied alias.
struct RegistrationAddress {
  let scope: ConnectScope
  let keyID: String

  init(_ scope: ConnectScope) {
    self.scope = scope
    keyID = UUID().uuidString.lowercased()
  }

  // Resume only from an authenticated stored binding; never create on miss.
  init(storedID: String, scope: ConnectScope) throws {
    keyID = try ConnectScope.identifier(storedID)
    self.scope = scope
  }

  var tag: Data {
    var bytes = Data(scope.server.utf8)
    bytes.append(scope.pin)
    bytes.append(contentsOf: keyID.utf8)
    return Data("net.tinyrack.unum.connect.registration.v1.".utf8) + Data(SHA256.hash(data: bytes))
  }
}

struct RegistrationBinding {
  let address: RegistrationAddress
  let account: String
  let session: String
}

// Native storage boundary. Handle must identify the exact creation, not just
// its tag. Production Handle should retain a SecKey and an ownership receipt.
protocol RegistrationBackend {
  associatedtype Handle
  // Create only, reject collisions and clean up partial failures internally.
  func createExclusive(_ address: RegistrationAddress) throws -> Handle
  // Prepare the binding inside the verified receipt callback. If acknowledgement
  // fails, discardPending must also roll back this attempt’s prepared binding.
  func adopt(_ handle: Handle, binding: RegistrationBinding) throws
  // Atomic ownership check: never remove adopted, foreign or replacement keys.
  func discardPending(_ handle: Handle, address: RegistrationAddress) throws
}

final class RegistrationCandidate<Backend: RegistrationBackend> {
  let address: RegistrationAddress
  private let backend: Backend
  private let handle: Backend.Handle
  private let lock = NSLock()
  private enum State { case pending, busy, adopted, discarded, cleanupOnly }
  private var state = State.pending

  init(_ scope: ConnectScope, backend: Backend) throws {
    let address = RegistrationAddress(scope)
    self.address = address
    self.backend = backend
    handle = try backend.createExclusive(address)
  }

  private func begin(discard: Bool = false) throws -> Bool {
    lock.lock(); defer { lock.unlock() }
    if discard && (state == .discarded || state == .adopted) { return false }
    guard state == .pending || (discard && state == .cleanupOnly) else { throw ConnectFailure.invalid }
    state = .busy
    return true
  }

  private func finish(_ next: State) {
    lock.lock(); defer { lock.unlock() }
    state = next
  }

  // Synchronous native TLS setup only. Do not export or cache the handle.
  func withPendingHandle<T>(_ body: (Backend.Handle) throws -> T) throws -> T {
    _ = try begin()
    defer { finish(.pending) }
    return try body(handle)
  }

  func acceptStored(account: String, session: String, acknowledge: () throws -> Void = {}) throws {
    let binding = try RegistrationBinding(address: address, account: ConnectScope.identifier(account),
                                          session: ConnectScope.identifier(session))
    _ = try begin()
    do {
      try backend.adopt(handle, binding: binding)
      try acknowledge()
      finish(.adopted)
    } catch {
      finish(.cleanupOnly)
      throw error
    }
  }

  // Close any TLS session first. Explicitly handle cleanup errors on the owner
  // queue; deinit cannot safely resolve uncertain persistent state.
  func discard() throws {
    guard try begin(discard: true) else { return }
    do {
      try backend.discardPending(handle, address: address)
      finish(.discarded)
    } catch {
      finish(.cleanupOnly)
      throw error
    }
  }
}
