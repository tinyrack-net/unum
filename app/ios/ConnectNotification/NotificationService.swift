import UserNotifications

struct NotificationRenderer {
    let verifier: PushVerifier?
    private let prepare: (PushEvent) throws -> UUID?

    init(verifier: PushVerifier?, prepare: @escaping (PushEvent) throws -> UUID? = { _ in nil }) {
        self.verifier = verifier
        self.prepare = prepare
    }

    static func configured(root: URL, now: @escaping () -> Int64,
                           current: @escaping () throws -> SharedPushItem?,
                           publish: @escaping (PushTap) throws -> UUID = SharedPushKeychain.publish) throws -> Self {
        guard let item = try current(), item.valid(at: now()) else { throw InvalidPush() }
        let store = try FilePushReplayStore.forConsent(root: root, generation: item.generation)
        let binding = PushBinding(session: PushSession(server: item.server, account: item.account,
                                                       session: item.session), key: item.key)
        let valid: () -> Bool = { item.valid(at: now()) && (try? current()) == item }
        let verifier = PushVerifier(current: { valid() ? binding : nil }, unixSeconds: now, replay: store)
        return Self(verifier: verifier) { event in
            guard valid() else { throw InvalidPush() }
            let id = try publish(PushTap(verified: event, item: item, now: now()))
            guard valid(), now() < event.expiresAt else { throw InvalidPush() }
            return id
        }
    }

    static func fromExtension() -> Self {
        guard SharedPushKeychain.available else { return Self(verifier: nil) }
        do {
            let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                   appropriateFor: nil, create: true)
            return try configured(root: root, now: { Int64(Date().timeIntervalSince1970) },
                                  current: SharedPushKeychain.read)
        } catch { return Self(verifier: nil) }
    }

    static func generic() -> UNMutableNotificationContent {
        let result = UNMutableNotificationContent()
        result.title = "Unum"
        result.body = "New activity"
        return result
    }

    func render(_ info: [AnyHashable: Any]) -> UNNotificationContent {
        let result = Self.generic()
        var data = info
        data.removeValue(forKey: "aps")
        guard let fields = data as? [String: String], let event = verifier?.verify(fields) else { return result }
        do {
            if let id = try prepare(event) { result.userInfo = [PushTap.field: id.uuidString.lowercased()] }
        } catch { return result }
        switch event.event {
        case .completed: result.body = "Task completed"
        case .failed: result.body = "Task failed"
        case .waiting: result.body = "Waiting for input"
        }
        return result
    }
}

// Only the extension-specific notification item is available to the renderer.
final class NotificationService: UNNotificationServiceExtension {
    private let lock = NSLock()
    private var pending: ((UNNotificationContent) -> Void)?
    private let renderer: NotificationRenderer?

    override init() {
        renderer = nil
        super.init()
    }

    init(verifier: PushVerifier) {
        renderer = NotificationRenderer(verifier: verifier)
        super.init()
    }

    override func didReceive(_ request: UNNotificationRequest,
                             withContentHandler handler: @escaping (UNNotificationContent) -> Void) {
        lock.lock()
        pending = handler
        lock.unlock()
        finish((renderer ?? NotificationRenderer.fromExtension()).render(request.content.userInfo))
    }

    override func serviceExtensionTimeWillExpire() {
        finish(NotificationRenderer.generic())
    }

    private func finish(_ content: UNNotificationContent) {
        lock.lock()
        let handler = pending
        pending = nil
        lock.unlock()
        handler?(content)
    }
}
