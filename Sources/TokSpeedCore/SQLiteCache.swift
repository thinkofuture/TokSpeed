import Foundation

struct LocalFileStamp: Equatable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let modifiedSeconds: Int
    let modifiedNanos: Int

    init?(_ path: String) {
        var info = stat()
        guard stat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        modifiedSeconds = info.st_mtimespec.tv_sec
        modifiedNanos = info.st_mtimespec.tv_nsec
    }

    /// Stable content-oriented fingerprint (`device:inode:size:mtimeSec.mtimeNsec`).
    /// Deliberately omits `ctime` so metadata-only touches (xattrs, Spotlight,
    /// Time Machine, chmod) never invalidate checkpoints or trigger mass rescans.
    var fingerprint: String {
        "\(device):\(inode):\(size):\(modifiedSeconds).\(modifiedNanos)"
    }

    /// Matches both the current 4-field fingerprint and legacy 5-field fingerprints
    /// that appended `:ctimeSec.ctimeNsec`, avoiding one-time rescan storms on upgrade.
    func matches(savedFingerprint: String) -> Bool {
        if savedFingerprint == fingerprint { return true }
        let parts = savedFingerprint.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 5 else { return false }
        return "\(parts[0]):\(parts[1]):\(parts[2]):\(parts[3])" == fingerprint
    }

    /// Returns whether a saved file fingerprint represents an absent, empty, or
    /// header-only WAL (size <= 32 bytes, containing zero SQLite WAL frames).
    static func isEmptyWALFingerprint(_ saved: Substring) -> Bool {
        if saved == "-" { return true }
        let parts = saved.split(separator: ":", omittingEmptySubsequences: false)
        guard (parts.count == 4 || parts.count == 5),
              let savedSize = Int64(parts[2]) else { return false }
        return savedSize <= Int64(SQLiteDatabaseStamp.walHeaderBytes)
    }
}

struct LocalDirectoryStamp: Equatable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let modifiedSeconds: Int
    let modifiedNanos: Int

    init?(_ path: String) {
        var info = stat()
        guard stat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return nil }
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        modifiedSeconds = info.st_mtimespec.tv_sec
        modifiedNanos = info.st_mtimespec.tv_nsec
    }
}

// A writer can reuse a preallocated WAL without changing either file's size.
struct SQLiteDatabaseStamp: Equatable {
    static let walHeaderBytes: off_t = 32

    private let database: LocalFileStamp
    private let wal: LocalFileStamp?

    var fingerprint: String {
        "\(database.fingerprint)|\(wal?.fingerprint ?? "-")"
    }

    /// Matches both current fingerprints and legacy fingerprints (which included
    /// `ctime` and/or empty 0-byte WAL files).
    func matches(savedFingerprint: String) -> Bool {
        if savedFingerprint == fingerprint { return true }
        let sections = savedFingerprint.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
        guard sections.count == 2 else { return false }
        guard database.matches(savedFingerprint: String(sections[0])) else { return false }
        if let wal {
            return sections[1] != "-" && wal.matches(savedFingerprint: String(sections[1]))
        }
        return LocalFileStamp.isEmptyWALFingerprint(sections[1])
    }

    var lastWrite: Date {
        func modified(_ file: LocalFileStamp) -> Date {
            Date(timeIntervalSince1970: Double(file.modifiedSeconds) + Double(file.modifiedNanos) / 1e9)
        }
        return max(modified(database), wal.map(modified) ?? .distantPast)
    }

    init?(_ path: String) {
        guard let database = LocalFileStamp(path) else { return nil }
        self.database = database
        // Opening a read-only SQLite handle on a WAL database can create or touch
        // an empty (<=32-byte) WAL containing zero frames. Treat frame-less WALs
        // as absent so read-only opens never invalidate their own stamp or trigger
        // spurious rescans of untouched databases.
        let rawWAL = LocalFileStamp(path + "-wal")
        wal = rawWAL.flatMap { $0.size > Self.walHeaderBytes ? $0 : nil }
    }
}

struct SQLiteDatabaseCache<Value> {
    private var entry: (stamp: SQLiteDatabaseStamp, value: Value)?

    mutating func invalidate() {
        entry = nil
    }

    mutating func read(_ path: String, load: (String) -> Value?) -> Value? {
        let before = SQLiteDatabaseStamp(path)
        if let entry, entry.stamp == before { return entry.value }
        entry = nil
        guard let before, let value = load(path) else { return nil }
        // If a writer raced the read, revisit it next tick rather than caching
        // a snapshot under the newer stamp. Failed reads are also retried.
        if before == SQLiteDatabaseStamp(path) { entry = (before, value) }
        return value
    }
}
