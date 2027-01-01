import Foundation
#if os(iOS)
import Security
import LocalAuthentication
#endif

/// Only notification material is shared. Never store a login, device signing key,
/// relay grant, provider token, or refresh credential in this access group.
struct SharedPushItem: Codable, Equatable, CustomStringConvertible {
    let server, account, session, device, generation: UUID
    let key: Data
    let expiresAt: Int64
    let completed, failed, waiting: Bool
    let minimumSeconds: Int
    var description: String { "SharedPushItem(<redacted>)" }

    func valid(at now: Int64) -> Bool {
        key.count == 32 && expiresAt > now && expiresAt <= now + 86400 &&
            [0, 5, 10, 30, 60].contains(minimumSeconds)
    }
}

enum SharedPushKeychain {
    enum Failure: Error { case unavailable }
    private static var group: String? {
        #if os(iOS) && UNUM_APNS && !targetEnvironment(simulator) && !targetEnvironment(macCatalyst)
        guard Bundle.main.object(forInfoDictionaryKey: "ConnectPushCondition") as? String == "UNUM_APNS",
              let name = Bundle.main.object(forInfoDictionaryKey: "ConnectPushKeychainGroup") as? String,
              name.range(of: #"\A[A-Z0-9]{10}\.net\.tinyrack\.unum\.push\z"#, options: .regularExpression) != nil
        else { return nil }
        return name
        #else
        return nil
        #endif
    }
    static var available: Bool { group != nil }

    #if os(iOS)
    private static func query() throws -> [String: Any] {
        guard let group = group else { throw Failure.unavailable }
        let context = LAContext()
        context.interactionNotAllowed = true
        return [kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "net.tinyrack.unum.notifications.v1",
                kSecAttrAccount as String: "active",
                kSecAttrSynchronizable as String: false,
                kSecAttrAccessGroup as String: group,
                kSecUseAuthenticationContext as String: context]
    }
    #endif

    static func read() throws -> SharedPushItem? {
        #if os(iOS)
        var request = try query()
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let item = try? JSONDecoder().decode(SharedPushItem.self, from: data), item.key.count == 32
        else { throw Failure.unavailable }
        return item
        #else
        throw Failure.unavailable
        #endif
    }

    static func save(_ item: SharedPushItem) throws {
        #if os(iOS)
        guard item.valid(at: Int64(Date().timeIntervalSince1970)) else { throw Failure.unavailable }
        var q = try query()
        let values: [String: Any] = [kSecValueData as String: try JSONEncoder().encode(item),
                                     kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let update = SecItemUpdate(q as CFDictionary, values as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw Failure.unavailable }
        q.merge(values) { _, new in new }
        guard SecItemAdd(q as CFDictionary, nil) == errSecSuccess else { throw Failure.unavailable }
        #else
        throw Failure.unavailable
        #endif
    }

    static func remove() throws {
        #if os(iOS)
        let status = SecItemDelete(try query() as CFDictionary)
        try clearTaps()
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.unavailable }
        #else
        throw Failure.unavailable
        #endif
    }
}

// A reference is only a random lookup handle, not authorization. Each record is
// immutable. Neither a provider-supplied payload nor a deep link creates one.
struct PushTap: Codable, CustomStringConvertible {
    static let field = "unum_connect_tap_v1"
    let generation, device: UUID
    let since, until: Int64
    private let eventData: Data
    var description: String { "PushTap(<redacted>)" }

    static func reference(_ info: [AnyHashable: Any]) -> UUID? {
        guard info.count == 1, let text = info[field] as? String, text.utf8.count == 36,
              let id = UUID(uuidString: text), id.uuid.6 >> 4 == 4, id.uuid.8 >> 6 == 2,
              text == id.uuidString.lowercased() else { return nil }
        return id
    }

    init(verified event: PushEvent, item: SharedPushItem, now: Int64) throws {
        generation = item.generation
        device = item.device
        since = now
        until = min(item.expiresAt, event.expiresAt)
        eventData = try JSONSerialization.data(withJSONObject: event.flutterFields)
        _ = try validated(item, now: now)
    }

    func validated(_ item: SharedPushItem, now: Int64) throws -> PushEvent {
        guard item.valid(at: now), generation == item.generation, device == item.device,
              since <= now, now < until else { throw InvalidPush() }
        let event = try PushEvent(eventData)
        guard event.issuedAt <= since, until <= event.expiresAt,
              event.binding == PushSession(server: item.server, account: item.account, session: item.session),
              item.allows(event) else { throw InvalidPush() }
        return event
    }
}

extension SharedPushItem {
    func allows(_ event: PushEvent) -> Bool {
        switch event.event {
        case .completed: return completed && (event.elapsedMs ?? 0) >= Int64(minimumSeconds * 1000)
        case .failed: return failed
        case .waiting: return waiting
        }
    }
}

extension SharedPushKeychain {
    #if os(iOS)
    private static func tapQuery(_ id: UUID? = nil) throws -> [String: Any] {
        var q = try query()
        q[kSecAttrService as String] = "net.tinyrack.unum.notifications.taps.v1"
        q[kSecAttrAccount as String] = id?.uuidString
        return q
    }

    private static func clearTaps() throws {
        let status = SecItemDelete(try tapQuery() as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.unavailable }
    }
    #endif

    static func publish(_ tap: PushTap) throws -> UUID {
        #if os(iOS)
        // Bound retained metadata. A tap can never outlive the original 24h lease.
        var list = try tapQuery()
        list[kSecReturnAttributes as String] = true
        list[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        let status = SecItemCopyMatching(list as CFDictionary, &result)
        if status != errSecItemNotFound {
            guard status == errSecSuccess, let rows = result as? [[String: Any]] else { throw Failure.unavailable }
            var live = 0
            for row in rows {
                guard let account = row[kSecAttrAccount as String] as? String, let id = UUID(uuidString: account),
                      let created = row[kSecAttrCreationDate as String] as? Date else { throw Failure.unavailable }
                if created.timeIntervalSinceNow <= -86400 {
                    let deleted = SecItemDelete(try tapQuery(id) as CFDictionary)
                    guard deleted == errSecSuccess || deleted == errSecItemNotFound else { throw Failure.unavailable }
                } else { live += 1 }
            }
            guard live < 128 else { throw Failure.unavailable }
        }
        let id = UUID()
        var q = try tapQuery(id)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        q[kSecValueData as String] = try JSONEncoder().encode(tap)
        guard SecItemAdd(q as CFDictionary, nil) == errSecSuccess else { throw Failure.unavailable }
        return id
        #else
        throw Failure.unavailable
        #endif
    }

    static func take(_ id: UUID) throws -> PushTap {
        #if os(iOS)
        let target = try tapQuery(id)
        var q = target
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        // Only the winner of the delete may decode, even across processes.
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
              SecItemDelete(target as CFDictionary) == errSecSuccess,
              let bytes = result as? Data else { throw Failure.unavailable }
        return try JSONDecoder().decode(PushTap.self, from: bytes)
        #else
        throw Failure.unavailable
        #endif
    }
}
