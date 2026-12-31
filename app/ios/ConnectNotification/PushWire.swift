import Foundation

struct PushSession: Hashable, Codable {
    let server, account, session: UUID
}

struct PushEvent: CustomStringConvertible {
    enum Activity: String { case completed, failed, waiting }
    let v: Int64
    let eventID: UUID
    let binding: PushSession
    let conversationID: UUID
    let revision: Int64
    let event: Activity
    let elapsedMs: Int64?
    let issuedAt, expiresAt: Int64
    var description: String { "PushEvent" }

    init(_ data: Data) throws {
        var fields = try FlatObject.parse(data)
        func number(_ name: String) throws -> Int64 {
            guard case let .number(n)? = fields.removeValue(forKey: name) else { throw InvalidPush() }
            return n
        }
        func id(_ name: String) throws -> UUID {
            guard case let .text(s)? = fields.removeValue(forKey: name),
                  let uuid = UUID(uuidString: s), uuid.uuidString.lowercased().utf8.elementsEqual(s.utf8)
            else { throw InvalidPush() }
            return uuid
        }
        v = try number("v")
        eventID = try id("event_id")
        binding = try PushSession(server: id("server_id"), account: id("account_id"), session: id("session_id"))
        conversationID = try id("conversation_id")
        revision = try number("revision")
        issuedAt = try number("issued_at")
        expiresAt = try number("expires_at")
        switch fields.removeValue(forKey: "elapsed_ms") {
        case nil, .null?: elapsedMs = nil
        case let .number(n)?: elapsedMs = n
        default: throw InvalidPush()
        }
        guard v == 1, eventID.uuid.6 >> 4 == 4, eventID.uuid.8 >> 6 == 2, expiresAt > issuedAt,
              case let .text(value)? = fields.removeValue(forKey: "event"),
              let activity = Activity(rawValue: value), fields.isEmpty else { throw InvalidPush() }
        event = activity
    }
}

struct InvalidPush: Error {}

// Foundation object decoding collapses duplicate names and normalizes numeric literals.
// Scan the flat wire grammar first; Foundation handles JSON string escapes only.
struct FlatObject {
    enum Value: Equatable { case text(String), number(Int64), null }
    private var bytes: ArraySlice<UInt8>

    static func parse(_ data: Data) throws -> [String: Value] {
        guard data.count <= 4096, String(data: data, encoding: .utf8) != nil else { throw InvalidPush() }
        var input = FlatObject(bytes: Array(data)[...])
        var result: [String: Value] = [:]
        guard input.take(123) else { throw InvalidPush() } // {
        repeat {
            let name = try input.string()
            guard result.count < 11, result[name] == nil, input.take(58) else { throw InvalidPush() }
            result[name] = try input.value()
        } while input.take(44) // ,
        guard input.take(125), input.bytes.isEmpty else { throw InvalidPush() }
        return result
    }

    private mutating func skipSpace() {
        while let b = bytes.first, [9, 10, 13, 32].contains(b) { bytes.removeFirst() }
    }

    private mutating func take(_ byte: UInt8) -> Bool {
        skipSpace()
        guard bytes.first == byte else { return false }
        bytes.removeFirst()
        skipSpace()
        return true
    }

    private mutating func string() throws -> String {
        let start = bytes
        guard bytes.popFirst() == 34 else { throw InvalidPush() }
        while let b = bytes.popFirst() {
            if b == 34 {
                let token = Data(start.prefix(start.count - bytes.count))
                return try JSONDecoder().decode(String.self, from: token)
            }
            if b == 92 { _ = bytes.popFirst() }
        }
        throw InvalidPush()
    }

    private mutating func value() throws -> Value {
        if bytes.first == 34 { return .text(try string()) }
        if bytes.starts(with: "null".utf8) {
            bytes.removeFirst(4)
            return .null
        }
        let digits = bytes.prefix { (48...57).contains($0) }
        guard digits.count == 1 || digits.first != 48,
              let n = Int64(String(decoding: digits, as: UTF8.self)) else { throw InvalidPush() }
        bytes.removeFirst(digits.count)
        return .number(n)
    }
}

extension PushEvent {
    // Same flat schema as ConnectPushEvent.fromJson. Never pass the JWE or
    // provider's notification dictionary back to the app.
    var flutterFields: [String: Any] {
        var fields: [String: Any] = [
            "v": v, "event_id": eventID.uuidString.lowercased(),
            "server_id": binding.server.uuidString.lowercased(),
            "account_id": binding.account.uuidString.lowercased(),
            "session_id": binding.session.uuidString.lowercased(),
            "conversation_id": conversationID.uuidString.lowercased(),
            "revision": revision, "event": event.rawValue, "issued_at": issuedAt, "expires_at": expiresAt
        ]
        if let elapsedMs = elapsedMs { fields["elapsed_ms"] = elapsedMs }
        return fields
    }
}
