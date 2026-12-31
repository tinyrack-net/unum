import Foundation
import JOSESwift

// Return nil when opted out or unavailable. Replace the instance on every
// consent, scope or key change, even if the new scope has identical IDs.
final class PushBinding: CustomStringConvertible {
    let session: PushSession
    fileprivate let key: Data
    var description: String { "PushBinding" }

    init(session: PushSession, key: Data) {
        self.session = session
        self.key = key
    }
}

// A store must serialize across callers, commit true atomically before returning,
// and throw on unavailable/corrupt state. Never substitute an empty live cache.
protocol PushReplayStore {
    func transaction(_ update: (inout ReplayWindow) -> Bool) throws -> Bool
}

struct ReplayWindow: Codable {
    private struct Row: Codable {
        let session: PushSession
        let conversation, id: UUID
        let revision, expires: Int64
    }
    private var watermark: Int64 = 0
    private var rows: [Row] = []

    mutating func claim(_ event: PushEvent, now: Int64) -> Bool {
        guard now >= watermark, event.issuedAt <= now, now < event.expiresAt else { return false }
        var until = event.expiresAt
        var live = 0
        for row in rows where row.expires > now {
            live += 1
            guard row.session == event.binding, row.conversation == event.conversationID else { continue }
            guard row.id != event.eventID, row.revision < event.revision else { return false }
            // A short-lived successor must not reopen an older revision window.
            until = max(until, row.expires)
        }
        guard live < 4096 else { return false }
        rows.removeAll { $0.expires <= now }
        rows.append(Row(session: event.binding, conversation: event.conversationID,
                        id: event.eventID, revision: event.revision, expires: until))
        watermark = now
        return true
    }
}

struct PushVerifier {
    let current: () -> PushBinding?
    let unixSeconds: () -> Int64
    let replay: PushReplayStore

    func verify(_ data: [String: String]) -> PushEvent? {
        guard data.count == 1, let compact = data["jwe"], compact.utf8.count <= 4096,
              let binding = current(), binding.key.count == 32 else { return nil }
        do {
            let parts = compact.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 5, parts[1].isEmpty, !parts[3].isEmpty,
                  parts[2].utf8.count == 16, parts[4].utf8.count == 22 else { return nil }
            let decoded = try parts.map(Self.canonical)
            guard try FlatObject.parse(decoded[0]) == ["alg": .text("dir"), "enc": .text("A256GCM")],
                  let opener = Decrypter(keyManagementAlgorithm: .direct,
                                         contentEncryptionAlgorithm: .A256GCM, decryptionKey: binding.key)
            else { return nil }
            let jwe = try JWE(compactSerialization: compact)
            let event = try PushEvent(jwe.decrypt(using: opener).data())
            guard event.binding == binding.session, current() === binding,
                  try replay.transaction({ window in
                      let now = unixSeconds()
                      return current() === binding && window.claim(event, now: now)
                  }), current() === binding else { return nil }
            return event
        } catch {
            // Provider and parser diagnostics may contain input.
            return nil
        }
    }

    private static func canonical(_ part: Substring) throws -> Data {
        let base = part.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padded = base + String(repeating: "=", count: (4 - base.utf8.count % 4) % 4)
        guard !base.contains("="), !part.contains("+"), !part.contains("/"),
              let bytes = Data(base64Encoded: padded), bytes.base64EncodedString() == padded
        else { throw InvalidPush() }
        return bytes
    }
}
