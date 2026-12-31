import Foundation
import Security

protocol ConnectIdentity {
  func existing(_ session: ConnectVault.Session) throws -> (key: SecKey, leaf: Data)
  func candidate(_ scope: ConnectScope) throws -> ConnectEnrollment
}

protocol ConnectEnrollment: AnyObject {
  var key: SecKey { get }
  var leaf: Data { get }
  func acceptStored(account: String, session: String, acknowledge: () throws -> Void) throws
  func discard() throws
}

struct ConnectStep {
  let ready: Bool
  let outbound: Data
  let plaintext: Data
  var pushResult: String? = nil
}

#if !targetEnvironment(simulator)
private final class Capture {
  var id: UInt64 = 0
  var state: Int32 = -1
  var wire = Data()
  var plain = Data()
  deinit { plain.resetBytes(in: plain.indices) }
}
private let emit: IBEmit = { ctx, id, state, wire, wn, plain, pn in
  guard let ctx = ctx else { return }
  let c = Unmanaged<Capture>.fromOpaque(ctx).takeUnretainedValue()
  c.id = id; c.state = state
  if wn > 0 { c.wire = Data(bytes: wire!, count: wn) }
  if pn > 0 { c.plain = Data(bytes: plain!, count: pn) }
}
#endif

final class ConnectTLS {
  private enum Mode {
    case pairing(ConnectPair, ConnectEnrollment)
    case activation(ConnectVault.Session)
  }
  private let mode: Mode
  var isActivation: Bool {
    if case .activation = mode { return true }
    return false
  }
  func pushTicket() throws -> UUID {
    guard case let .activation(session) = mode, id != 0 else { throw ConnectFailure.invalid }
    return try session.pushTicket()
  }
  func changePush(enabled: Bool, ticket: UUID) throws -> ConnectStep {
    #if !targetEnvironment(simulator)
    guard case let .activation(session) = mode, id != 0 else { throw ConnectFailure.invalid }
    let step = try session.advance(tlsState: 1, plaintext: Data(), change: (enabled, ticket), encrypt: encrypt)
    return ConnectStep(ready: step.ready, outbound: step.outbound, plaintext: step.plaintext,
                       pushResult: session.pushResult)
    #else
    throw ConnectFailure.unavailable
    #endif
  }
  private var id: UInt64 = 0
  private var pairingReady = false
  init(session: ConnectVault.Session) { mode = .activation(session) }
  init(_ scope: ConnectScope, store: ConnectStore, enrollment: ConnectEnrollment) {
    mode = .pairing(ConnectPair(scope, store: store), enrollment)
  }
  func accept(session: String, account: String, acknowledge: () throws -> Void) throws {
    guard case let .pairing(pair, enrollment) = mode else { throw ConnectFailure.invalid }
    try pair.accept(session: session, account: account) {
      try enrollment.acceptStored(account: account, session: session, acknowledge: acknowledge)
    }
  }

  #if !targetEnvironment(simulator)
  private func run(_ call: (UnsafeMutableRawPointer) -> Int32) throws -> ConnectStep {
    let c = Capture()
    guard call(Unmanaged.passUnretained(c).toOpaque()) == 0, c.id != 0,
          id == 0 || id == c.id else { throw ConnectFailure.invalid }
    id = c.id
    switch mode {
    case let .pairing(pair, _):
      guard c.state == 1 || (c.state == 0 && !pairingReady) else { throw ConnectFailure.invalid }
      pairingReady = c.state == 1
      return try ConnectStep(ready: pairingReady, outbound: c.wire, plaintext: pair.filter(c.plain, ready: pairingReady))
    case let .activation(session):
      let activation = try session.advance(tlsState: c.state, plaintext: c.plain, encrypt: encrypt)
      // Keep the client's Finished ahead of the first protected frame.
      c.wire.append(activation.outbound)
      return ConnectStep(ready: activation.ready, outbound: c.wire, plaintext: activation.plaintext,
                         pushResult: session.pushResult)
    }
  }
  private func encrypt(_ frame: Data) throws -> Data {
    let encrypted = Capture()
    let status = frame.withUnsafeBytes { raw in
      ib_write(id, raw.bindMemory(to: UInt8.self).baseAddress, raw.count, emit,
               Unmanaged.passUnretained(encrypted).toOpaque())
    }
    guard status == 0, encrypted.id == id, encrypted.state == 1, encrypted.plain.isEmpty
    else { throw ConnectFailure.invalid }
    return encrypted.wire
  }
  func open(_ scope: ConnectScope, key: SecKey, leaf: Data) throws -> ConnectStep {
    // The channel supplies no DNS name. Pin only; no network lookup.
    let host = Array("connect.invalid".utf8)
    return try run { ctx in
      leaf.withUnsafeBytes { cert in scope.pin.withUnsafeBytes { pin in
        ib_open(key, cert.bindMemory(to: UInt8.self).baseAddress, leaf.count,
                pin.bindMemory(to: UInt8.self).baseAddress, pin.count, host, host.count, emit, ctx)
      }}
    }
  }
  func step(_ bytes: Data, writing: Bool) throws -> ConnectStep {
    guard id != 0, (1...65536).contains(bytes.count) else { throw ConnectFailure.invalid }
    if writing {
      switch mode {
      case let .activation(session):
        let step = try session.advance(tlsState: 1, plaintext: Data(), write: bytes, encrypt: encrypt)
        return ConnectStep(ready: step.ready, outbound: step.outbound, plaintext: step.plaintext)
      case let .pairing(pair, _):
        guard pairingReady else { throw ConnectFailure.invalid }
        try pair.request(bytes)
      }
    }
    return try run { ctx in bytes.withUnsafeBytes { raw in
      let p = raw.bindMemory(to: UInt8.self).baseAddress
      return writing ? ib_write(id,p,raw.count,emit,ctx) : ib_receive(id,p,raw.count,emit,ctx)
    }}
  }
  deinit {
    if id != 0 { _ = ib_close(id, emit, nil) }
    if case let .pairing(_, enrollment) = mode { try? enrollment.discard() }
  }
  #else
  func open(_ scope: ConnectScope, key: SecKey, leaf: Data) throws -> ConnectStep { throw ConnectFailure.unavailable }
  func step(_ bytes: Data, writing: Bool) throws -> ConnectStep { throw ConnectFailure.unavailable }
  #endif
}
