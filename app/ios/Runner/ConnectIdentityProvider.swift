import CryptoKit
import Foundation
import LocalAuthentication
import Security

struct ConnectIdentityProvider: ConnectIdentity {
  private func accessGroup() throws -> String {
    #if os(iOS) && !targetEnvironment(simulator) && !targetEnvironment(macCatalyst)
    guard let group = Bundle.main.object(forInfoDictionaryKey: "ConnectKeychainGroup") as? String,
          group.range(of: #"\A[A-Z0-9]{10}\.net\.tinyrack\.unum\z"#, options: .regularExpression) != nil
    else { throw ConnectFailure.unavailable }
    return group
    #else
    throw ConnectFailure.unavailable
    #endif
  }
  func existing(_ session: ConnectVault.Session) throws -> (key: SecKey, leaf: Data) {
    #if os(iOS) && !targetEnvironment(simulator) && !targetEnvironment(macCatalyst)
    return try EnclaveStorage(group: accessGroup()).existing(session)
    #else
    throw ConnectFailure.unavailable
    #endif
  }
  func candidate(_ scope: ConnectScope) throws -> ConnectEnrollment {
    #if os(iOS) && !targetEnvironment(simulator) && !targetEnvironment(macCatalyst)
    let candidate = try RegistrationCandidate(scope, backend: EnclaveStorage(group: accessGroup()))
    return try candidate.withPendingHandle { Enrollment(candidate, $0) }
    #else
    throw ConnectFailure.unavailable
    #endif
  }
}

#if os(iOS) && !targetEnvironment(simulator) && !targetEnvironment(macCatalyst)
private final class Enrollment: ConnectEnrollment {
  let key: SecKey
  let leaf: Data
  let candidate: RegistrationCandidate<EnclaveStorage>
  init(_ candidate: RegistrationCandidate<EnclaveStorage>, _ issued: Issued) {
    self.candidate = candidate
    key = issued.key
    leaf = issued.leaf
  }
  func acceptStored(account: String, session: String, acknowledge: () throws -> Void) throws {
    try candidate.acceptStored(account: account, session: session, acknowledge: acknowledge)
  }
  func discard() throws { try candidate.discard() }
}

private final class Issued {
  let key: SecKey
  let leaf: Data
  var recordRef: Data?
  init(key: SecKey, leaf: Data) { self.key = key; self.leaf = leaf }
}

private struct EnclaveStorage: RegistrationBackend {
  let group: String
  private static let lock = NSLock()
  private func query(_ address: RegistrationAddress) -> [CFString: Any] {
    let context = LAContext()
    context.interactionNotAllowed = true
    return [kSecClass: kSecClassKey, kSecAttrAccessGroup: group,
            kSecAttrApplicationTag: address.tag, kSecAttrKeyClass: kSecAttrKeyClassPrivate,
            kSecAttrSynchronizable: false, kSecUseAuthenticationContext: context]
  }

  func createExclusive(_ address: RegistrationAddress) throws -> Issued {
    Self.lock.lock(); defer { Self.lock.unlock() }
    guard SecItemCopyMatching(query(address) as CFDictionary, nil) == errSecItemNotFound,
          let acl = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                                                    .privateKeyUsage, nil) else { throw ConnectFailure.unavailable }
    let attributes: [CFString: Any] = [
      kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256,
      kSecAttrTokenID: kSecAttrTokenIDSecureEnclave,
      kSecPrivateKeyAttrs: [kSecAttrIsPermanent: true, kSecAttrApplicationTag: address.tag,
                           kSecAttrAccessGroup: group, kSecAttrAccessControl: acl] as [CFString: Any]
    ]
    guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, nil) else { throw ConnectFailure.unavailable }
    do { return try Issued(key: key, leaf: issue(key)) }
    catch { try remove(key, address); throw error }
  }

  private func issue(_ key: SecKey) throws -> Data {
    // probe_retain checks enclave/private/P-256/sign capability. Only export the public point.
    guard let pub = SecKeyCopyPublicKey(key), let bytes = SecKeyCopyExternalRepresentation(pub, nil) else {
      throw ConnectFailure.unavailable
    }
    let point = bytes as Data
    var output = [UInt8](repeating: 0, count: 4096)
    var count = 0
    let status = point.withUnsafeBytes { raw in
      ib_issue(key, raw.bindMemory(to: UInt8.self).baseAddress, raw.count, &output, 4096, &count)
    }
    guard status == 0, (1...output.count).contains(count) else { throw ConnectFailure.unavailable }
    let leaf = Data(output.prefix(count))
    guard let cert = SecCertificateCreateWithData(nil, leaf as CFData), SecCertificateCopyData(cert) as Data == leaf,
          let peer = SecCertificateCopyKey(cert), let actual = SecKeyCopyExternalRepresentation(peer, nil),
          CFEqual(bytes, actual) else { throw ConnectFailure.invalid }
    return leaf
  }

  // ConnectVault's accepted session/account entry stores SHA256(leaf). Join by
  // that exact digest; this secondary item alone never authorizes resumption.
  private struct Record: Codable {
    let keyID: String
    let leaf: Data
  }
  func existing(_ session: ConnectVault.Session) throws -> (key: SecKey, leaf: Data) {
    Self.lock.lock(); defer { Self.lock.unlock() }
    let context = LAContext()
    context.interactionNotAllowed = true
    let lookup: [CFString: Any] = [
      kSecClass: kSecClassGenericPassword, kSecAttrAccessGroup: group,
      kSecAttrService: "net.tinyrack.unum.connect.identities.v1",
      kSecAttrAccount: session.device.base64EncodedString(),
      kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly, kSecAttrSynchronizable: false,
      kSecUseAuthenticationContext: context, kSecReturnData: true
    ]
    var result: CFTypeRef?
    guard SecItemCopyMatching(lookup as CFDictionary, &result) == errSecSuccess,
          let data = result as? Data else { throw ConnectFailure.unavailable }
    let record = try PropertyListDecoder().decode(Record.self, from: data)
    guard Data(SHA256.hash(data: record.leaf)) == session.device else { throw ConnectFailure.invalid }
    var keys = query(try RegistrationAddress(storedID: record.keyID, scope: session.scope))
    keys[kSecAttrTokenID] = kSecAttrTokenIDSecureEnclave
    keys[kSecAttrKeyType] = kSecAttrKeyTypeECSECPrimeRandom
    keys[kSecReturnRef] = true
    keys[kSecMatchLimit] = kSecMatchLimitAll
    guard SecItemCopyMatching(keys as CFDictionary, &result) == errSecSuccess,
          let matches = result as? [SecKey], matches.count == 1 else { throw ConnectFailure.unavailable }
    let key = matches[0]
    guard let cert = SecCertificateCreateWithData(nil, record.leaf as CFData),
          SecCertificateCopyData(cert) as Data == record.leaf,
          let peer = SecCertificateCopyKey(cert), let pub = SecKeyCopyPublicKey(key),
          let expected = SecKeyCopyExternalRepresentation(peer, nil),
          let actual = SecKeyCopyExternalRepresentation(pub, nil), CFEqual(expected, actual)
    else { throw ConnectFailure.invalid }
    return (key, record.leaf)
  }

  func adopt(_ handle: Issued, binding: RegistrationBinding) throws {
    let record = Record(keyID: binding.address.keyID, leaf: handle.leaf)
    let item: [CFString: Any] = [
      kSecClass: kSecClassGenericPassword, kSecAttrAccessGroup: group,
      kSecAttrService: "net.tinyrack.unum.connect.identities.v1",
      kSecAttrAccount: Data(SHA256.hash(data: handle.leaf)).base64EncodedString(),
      kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly, kSecAttrSynchronizable: false,
      kSecValueData: try PropertyListEncoder().encode(record), kSecReturnPersistentRef: true
    ]
    var ref: CFTypeRef?
    guard SecItemAdd(item as CFDictionary, &ref) == errSecSuccess, let owned = ref as? Data else {
      throw ConnectFailure.unavailable
    }
    handle.recordRef = owned
  }

  private func remove(_ key: SecKey, _ address: RegistrationAddress) throws {
    var item = query(address)
    item[kSecValueRef] = key
    let status = SecItemDelete(item as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else { throw ConnectFailure.unavailable }
  }
  func discardPending(_ handle: Issued, address: RegistrationAddress) throws {
    try remove(handle.key, address)
    if let ref = handle.recordRef {
      let status = SecItemDelete([kSecValuePersistentRef: ref] as CFDictionary)
      guard status == errSecSuccess || status == errSecItemNotFound else { throw ConnectFailure.unavailable }
    }
  }
}
#endif
