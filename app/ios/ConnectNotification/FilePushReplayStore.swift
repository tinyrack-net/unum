import CryptoKit
import Darwin
import Foundation

// The caller owns the private root and retains the generation with its consent
// record. Opening an existing grant must never initialize missing state.
struct FilePushReplayStore: PushReplayStore {
    private struct Snapshot: Codable {
        let version: Int
        let device, generation: UUID
        var window: ReplayWindow
    }

    let root: URL
    let device: UUID
    let generation: UUID
    private var directory: URL { root.appendingPathComponent("replay-" + device.uuidString, isDirectory: true) }
    private var file: URL { directory.appendingPathComponent(generation.uuidString) }
    private let limit = 2 * 1024 * 1024

    init(root: URL, device: UUID, generation: UUID) {
        self.root = root
        self.device = device
        self.generation = generation
    }

    // Only the extension uses this container. No shared App Group or access
    // to the Runner's session store. Each new consent gets an independent ID.
    static func forConsent(root: URL, generation: UUID) throws -> Self {
        let store = Self(root: root, device: generation, generation: generation)
        try store.locked {
            if mkdir(store.directory.path, 0o700) == 0 {
                var dir = store.directory
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try dir.setResourceValues(values)
                try store.save(Snapshot(version: 1, device: generation, generation: generation,
                                        window: ReplayWindow()))
            } else {
                guard errno == EEXIST else { throw InvalidPush() }
                try store.validatePaths()
            }
        }
        return store
    }

    static func provision(root: URL, device: UUID) throws -> Self {
        let store = Self(root: root, device: device, generation: UUID())
        try store.locked {
            var folder = store.directory
            guard mkdir(folder.path, 0o700) == 0 else { throw InvalidPush() }
            do {
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try folder.setResourceValues(values)
                try store.save(Snapshot(version: 1, device: device, generation: store.generation,
                                        window: ReplayWindow()))
            } catch {
                try? FileManager.default.removeItem(at: folder)
                throw error
            }
        }
        return store
    }

    func transaction(_ update: (inout ReplayWindow) -> Bool) throws -> Bool {
        try locked {
            try validatePaths()
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            guard let data = try handle.read(upToCount: limit + 1), data.count <= limit,
                  data.count > SHA256.byteCount else { throw InvalidPush() }
            let body = data.dropLast(SHA256.byteCount)
            guard data.suffix(SHA256.byteCount).elementsEqual(SHA256.hash(data: body)) else { throw InvalidPush() }
            var snapshot = try JSONDecoder().decode(Snapshot.self, from: body)
            guard snapshot.version == 1, snapshot.device == device, snapshot.generation == generation
            else { throw InvalidPush() }
            guard update(&snapshot.window) else { return false }
            try save(snapshot)
            return true
        }
    }

    // Revoke the binding first. A stale handle cannot delete a newer grant.
    func dispose() throws {
        try locked {
            try validatePaths()
            try FileManager.default.removeItem(at: file)
            try FileManager.default.removeItem(at: directory)
        }
    }

    private func validatePaths() throws {
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1 else { throw InvalidPush() }
    }

    private func save(_ snapshot: Snapshot) throws {
        var data = try JSONEncoder().encode(snapshot)
        data.append(contentsOf: SHA256.hash(data: data))
        guard data.count <= limit else { throw InvalidPush() }
        #if os(iOS)
        try data.write(to: file, options: [.atomic, .completeFileProtection])
        #else
        try data.write(to: file, options: .atomic)
        #endif
    }

    // Lock a stable inode, not the snapshot replaced on every commit. Each
    // caller opens independently so flock also serializes threads in one process.
    private func locked<T>(_ body: () throws -> T) throws -> T {
        guard root.isFileURL, root.host == nil || root.host == "" else { throw InvalidPush() }
        let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw InvalidPush() }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw InvalidPush() }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }
}
