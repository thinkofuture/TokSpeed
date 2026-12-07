import Foundation
import SQLite3

private let jsonlParserVersion = "2"

enum CollectorPhase: String, Equatable {
    case idle
    case running
    case ok
    case warning
    case error
}

struct SourceCollectReport: Equatable {
    var usagePhase: CollectorPhase
    var usageRecordsWritten: Int
    var usageError: String?
    var speedBackfillPhase: CollectorPhase
    var speedSamplesWritten: Int
    var speedBackfillError: String?
    var detail: String?

    init(
        usagePhase: CollectorPhase = .idle,
        usageRecordsWritten: Int = 0,
        usageError: String? = nil,
        speedBackfillPhase: CollectorPhase = .idle,
        speedSamplesWritten: Int = 0,
        speedBackfillError: String? = nil,
        detail: String? = nil
    ) {
        self.usagePhase = usagePhase
        self.usageRecordsWritten = usageRecordsWritten
        self.usageError = usageError
        self.speedBackfillPhase = speedBackfillPhase
        self.speedSamplesWritten = speedSamplesWritten
        self.speedBackfillError = speedBackfillError
        self.detail = detail
    }
}

struct SourceCollectorStatus: Equatable {
    var source: SourceMode
    var usagePhase: CollectorPhase
    var usageLastScanAt: Date?
    var usageRecordsWrittenLastRun: Int
    var usageLastError: String?
    var speedBackfillPhase: CollectorPhase
    var speedBackfillLastScanAt: Date?
    var speedSamplesWrittenLastRun: Int
    var speedBackfillLastError: String?
    var detail: String?

    static func idle(source: SourceMode) -> SourceCollectorStatus {
        SourceCollectorStatus(
            source: source,
            usagePhase: .idle,
            usageLastScanAt: nil,
            usageRecordsWrittenLastRun: 0,
            usageLastError: nil,
            speedBackfillPhase: .idle,
            speedBackfillLastScanAt: nil,
            speedSamplesWrittenLastRun: 0,
            speedBackfillLastError: nil,
            detail: nil
        )
    }
}

struct CollectorStatusSnapshot: Equatable {
    var isRunning: Bool
    var lastRunAt: Date?
    var lastCompletedAt: Date?
    var lastDuration: TimeInterval?
    var sources: [SourceMode: SourceCollectorStatus]
}

/// A local-only usage collector. Each implementation reads one tool's own
/// logs or databases, never modifies them, and commits parsed buckets together
/// with its read checkpoint so an interrupted scan can resume safely.
protocol UsageSourceCollector {
    var source: SourceMode { get }
    func collect(store: HistoryStore, now: Date)
    func collectWithReport(store: HistoryStore, now: Date) -> SourceCollectReport
}

extension UsageSourceCollector {
    func collectWithReport(store: HistoryStore, now: Date) -> SourceCollectReport {
        collect(store: store, now: now)
        return SourceCollectReport(usagePhase: .ok)
    }
}

/// Optional historical speed backfill hook run alongside usage collectors.
protocol SpeedBackfillSource {
    var source: SourceMode { get }
    func backfill(store: HistoryStore, now: Date) -> SourceCollectReport
}

/// Background orchestrator. Usage scans are much slower than the one-second
/// speed poll and are deliberately independent of the menu-bar snapshot.
final class UsageCollector {
    let store: HistoryStore
    private let collectors: [UsageSourceCollector]
    private let speedBackfillers: [any SpeedBackfillSource]
    private let queue = DispatchQueue(label: "io.github.thinkofuture.tokspeed.usage", qos: .utility)
    private let statusLock = NSLock()
    private var lastRun = Date.distantPast
    private var running = false
    private var pendingRescan = false
    private var pendingCompletions: [(queue: DispatchQueue, block: (CollectorStatusSnapshot) -> Void)] = []
    private var status: CollectorStatusSnapshot
    private let interval: TimeInterval
    private var _onChange: (() -> Void)?
    private var _onStatusChange: ((CollectorStatusSnapshot) -> Void)?
    private var statusObservers: [UUID: (CollectorStatusSnapshot) -> Void] = [:]

    /// Called on the main queue after a completed scan, so an open history
    /// window can show newly ingested usage without being reopened.
    var onChange: (() -> Void)? {
        get {
            statusLock.lock()
            defer { statusLock.unlock() }
            return _onChange
        }
        set {
            statusLock.lock()
            _onChange = newValue
            statusLock.unlock()
        }
    }

    /// Legacy single-slot observer kept for backward compatibility.
    /// Prefer `addStatusObserver(_:)` / `removeStatusObserver(_:)` for multicast subscribers.
    var onStatusChange: ((CollectorStatusSnapshot) -> Void)? {
        get {
            statusLock.lock()
            defer { statusLock.unlock() }
            return _onStatusChange
        }
        set {
            statusLock.lock()
            _onStatusChange = newValue
            statusLock.unlock()
        }
    }

    /// Registers a multicast status observer delivered on the main queue.
    @discardableResult
    func addStatusObserver(_ observer: @escaping (CollectorStatusSnapshot) -> Void) -> UUID {
        let token = UUID()
        statusLock.lock()
        statusObservers[token] = observer
        statusLock.unlock()
        return token
    }

    /// Unregisters a previously registered multicast status observer.
    func removeStatusObserver(_ token: UUID) {
        statusLock.lock()
        statusObservers.removeValue(forKey: token)
        statusLock.unlock()
    }

    private func snapshotStatusObserversLocked() -> [(CollectorStatusSnapshot) -> Void] {
        var observers: [(CollectorStatusSnapshot) -> Void] = []
        if let legacy = _onStatusChange {
            observers.append(legacy)
        }
        observers.append(contentsOf: statusObservers.values)
        return observers
    }

    init(store: HistoryStore, interval: TimeInterval = 60,
         collectors: [UsageSourceCollector]? = nil,
         speedBackfillers: [any SpeedBackfillSource]? = nil) {
        self.store = store
        self.interval = interval
        let resolvedCollectors = collectors ?? SourceRegistry.makeDefaultUsageCollectors()
        // Mount default local speed backfillers when callers use the default
        // collector set (production). Callers that isolate usage collectors
        // (e.g. `collectors: []` in tests) stay isolated unless they pass
        // `speedBackfillers` explicitly.
        let resolvedBackfillers: [any SpeedBackfillSource]
        if let speedBackfillers {
            resolvedBackfillers = speedBackfillers
        } else if collectors == nil {
            resolvedBackfillers = SourceRegistry.makeDefaultSpeedBackfillers()
        } else {
            resolvedBackfillers = []
        }
        self.collectors = resolvedCollectors
        self.speedBackfillers = resolvedBackfillers
        var initialSources: [SourceMode: SourceCollectorStatus] = [:]
        for collector in resolvedCollectors {
            initialSources[collector.source] = .idle(source: collector.source)
        }
        for backfiller in resolvedBackfillers where initialSources[backfiller.source] == nil {
            initialSources[backfiller.source] = .idle(source: backfiller.source)
        }
        self.status = CollectorStatusSnapshot(
            isRunning: false,
            lastRunAt: nil,
            lastCompletedAt: nil,
            lastDuration: nil,
            sources: initialSources
        )
    }

    /// O(1) lock-protected snapshot of collector status.
    func statusSnapshot() -> CollectorStatusSnapshot {
        statusLock.lock()
        defer { statusLock.unlock() }
        return status
    }

    /// Scheduling state is guarded by `statusLock` and executed serially on
    /// `queue`, so callers on the speed poll queue can never race a finishing scan.
    func schedule(now: Date = Date(), force: Bool = false) {
        let shouldEnqueue: Bool
        statusLock.lock()
        if !running && (force || now.timeIntervalSince(lastRun) >= interval) {
            running = true
            status.isRunning = true
            shouldEnqueue = true
        } else {
            shouldEnqueue = false
        }
        statusLock.unlock()

        if shouldEnqueue {
            queue.async { [weak self] in
                self?.runLoop()
            }
        }
    }

    /// Runs an immediate scan on the background queue. If a scan is already in
    /// progress, coalesces a single follow-up scan instead of dropping the request.
    func rescanNow(deliverOn: DispatchQueue = .main,
                   completion: ((CollectorStatusSnapshot) -> Void)? = nil) {
        let shouldEnqueue: Bool
        statusLock.lock()
        if let completion {
            pendingCompletions.append((deliverOn, completion))
        }
        if running {
            pendingRescan = true
            shouldEnqueue = false
        } else {
            running = true
            status.isRunning = true
            shouldEnqueue = true
        }
        statusLock.unlock()

        if shouldEnqueue {
            queue.async { [weak self] in
                self?.runLoop()
            }
        }
    }

    func collect(now: Date = Date()) {
        _ = runCollectPass(now: now, fromRunLoop: false)
    }

    private func runLoop() {
        while true {
            statusLock.lock()
            pendingRescan = false
            let completions = pendingCompletions
            pendingCompletions.removeAll()
            status.isRunning = true
            statusLock.unlock()

            let outcome = runCollectPass(now: Date(), fromRunLoop: true)

            if let notifyChange = outcome.notifyChange {
                DispatchQueue.main.async { notifyChange() }
            }
            for entry in completions {
                entry.queue.async { entry.block(outcome.snapshot) }
            }
            if !outcome.shouldContinue { break }
        }
    }

    private func runCollectPass(now: Date, fromRunLoop: Bool)
        -> (snapshot: CollectorStatusSnapshot, shouldContinue: Bool, notifyChange: (() -> Void)?) {
        let wallStart = CFAbsoluteTimeGetCurrent()
        let startSnapshot: CollectorStatusSnapshot
        let startObservers: [(CollectorStatusSnapshot) -> Void]
        statusLock.lock()
        status.isRunning = true
        status.lastRunAt = now
        for collector in collectors {
            var entry = status.sources[collector.source] ?? .idle(source: collector.source)
            entry.usagePhase = .running
            status.sources[collector.source] = entry
        }
        for backfiller in speedBackfillers {
            var entry = status.sources[backfiller.source] ?? .idle(source: backfiller.source)
            entry.speedBackfillPhase = .running
            status.sources[backfiller.source] = entry
        }
        startSnapshot = status
        startObservers = snapshotStatusObserversLocked()
        statusLock.unlock()

        if !startObservers.isEmpty {
            DispatchQueue.main.async {
                for observer in startObservers { observer(startSnapshot) }
            }
        }

        var usageDetails: [SourceMode: String] = [:]
        for collector in collectors {
            let report = collector.collectWithReport(store: store, now: now)
            let scanAt = now.addingTimeInterval(max(0, CFAbsoluteTimeGetCurrent() - wallStart))
            let trimmed = report.detail?.trimmingCharacters(in: .whitespacesAndNewlines)
            let usageDetail = (trimmed?.isEmpty == false) ? trimmed : nil
            usageDetails[collector.source] = usageDetail
            statusLock.lock()
            var entry = status.sources[collector.source] ?? .idle(source: collector.source)
            entry.usagePhase = report.usagePhase
            entry.usageLastScanAt = scanAt
            entry.usageRecordsWrittenLastRun = report.usageRecordsWritten
            entry.usageLastError = report.usageError
            entry.detail = usageDetail
            status.sources[collector.source] = entry
            statusLock.unlock()
        }

        for backfiller in speedBackfillers {
            let report = backfiller.backfill(store: store, now: now)
            let scanAt = now.addingTimeInterval(max(0, CFAbsoluteTimeGetCurrent() - wallStart))
            let trimmed = report.detail?.trimmingCharacters(in: .whitespacesAndNewlines)
            let speedDetail = (trimmed?.isEmpty == false) ? trimmed : nil
            let usageDetail = usageDetails[backfiller.source]
            let combinedDetail: String?
            switch (usageDetail, speedDetail) {
            case let (u?, s?) where u != s:
                combinedDetail = "\(u) · \(s)"
            case let (u?, _):
                combinedDetail = u
            case let (nil, s?):
                combinedDetail = s
            case (nil, nil):
                combinedDetail = nil
            }
            statusLock.lock()
            var entry = status.sources[backfiller.source] ?? .idle(source: backfiller.source)
            entry.speedBackfillPhase = report.speedBackfillPhase
            entry.speedBackfillLastScanAt = scanAt
            entry.speedSamplesWrittenLastRun = report.speedSamplesWritten
            entry.speedBackfillLastError = report.speedBackfillError
            entry.detail = combinedDetail
            status.sources[backfiller.source] = entry
            statusLock.unlock()
        }

        let duration = max(0, CFAbsoluteTimeGetCurrent() - wallStart)
        let finalSnapshot: CollectorStatusSnapshot
        let endObservers: [(CollectorStatusSnapshot) -> Void]
        let shouldContinue: Bool
        let notifyChange: (() -> Void)?
        statusLock.lock()
        let hasPendingFollowUp = pendingRescan || !pendingCompletions.isEmpty
        status.lastDuration = duration
        status.lastCompletedAt = now.addingTimeInterval(duration)
        if fromRunLoop {
            lastRun = Date()
            notifyChange = _onChange
            if hasPendingFollowUp {
                status.isRunning = true
                shouldContinue = true
            } else {
                running = false
                status.isRunning = false
                shouldContinue = false
            }
        } else {
            status.isRunning = hasPendingFollowUp
            shouldContinue = false
            notifyChange = nil
        }
        finalSnapshot = status
        // When a coalesced follow-up pass is already pending, keep `isRunning = true`
        // and skip emitting a transient idle status transition.
        endObservers = hasPendingFollowUp ? [] : snapshotStatusObserversLocked()
        statusLock.unlock()

        if !endObservers.isEmpty {
            DispatchQueue.main.async {
                for observer in endObservers { observer(finalSnapshot) }
            }
        }
        return (finalSnapshot, shouldContinue, notifyChange)
    }
}

// MARK: - Shared incremental JSONL scan

struct JSONLScanResult: Equatable {
    var recordsWritten: Int = 0
    var didWrite: Bool = false
    var error: String? = nil
}

/// Progress is `inode:offset:mtime:tail-digest[:skip][;s=<base64-state>]`.
/// The digest of the bytes just before the offset lets an append continue while
/// a same-inode rewrite or a truncate-and-reappend starts over instead of
/// silently skipping new lines.
func jsonlTailDigest(_ path: String, _ offset: Int64) -> String {
    guard offset > 0 else { return "0" }
    guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { return "" }
    defer { try? handle.close() }
    let length = Int(min(offset, 4096))
    do {
        try handle.seek(toOffset: UInt64(offset - Int64(length)))
        guard let data = try handle.read(upToCount: length), data.count == length else { return "" }
        return HistoryStore.digest(data.base64EncodedString())
    } catch { return "" }
}

let jsonlMaxChunkBytes = 4 * 1024 * 1024
let jsonlSkipChunkBytes = 256 * 1024
let jsonlMaxSkipBudget: Int64 = 64 * 1024 * 1024

func splitJSONLProgress(_ progress: String) -> (base: Substring, state: String?) {
    let sections = progress.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
    let base = sections.first ?? Substring()
    let state: String?
    if sections.count == 2 && sections[1].hasPrefix("s=") {
        state = String(sections[1].dropFirst(2))
    } else {
        state = nil
    }
    return (base, state)
}

func jsonlNeedsScan(_ checkpoint: IngestCheckpoint?, parserVersion: String,
                    inode: UInt64, size: Int64, mtime: TimeInterval) -> Bool {
    guard let checkpoint, checkpoint.parserVersion == parserVersion, checkpoint.complete else { return true }
    let (baseProgress, _) = splitJSONLProgress(checkpoint.progress)
    let parts = baseProgress.split(separator: ":", omittingEmptySubsequences: false)
    guard parts.count == 4,
          let savedInode = UInt64(parts[0]),
          let savedOffset = Int64(parts[1]),
          let savedMtime = Int64(parts[2]) else { return true }
    return savedInode != inode || savedOffset != size || savedMtime != Int64(mtime)
}

func skipOversizedJSONLLine(handle: FileHandle, from startOffset: Int64,
                            fileSize: Int64, maxBytes: Int64) throws -> (offset: Int64, foundNewline: Bool) {
    var cursor = startOffset
    var remaining = max(0, maxBytes)
    try handle.seek(toOffset: UInt64(cursor))
    while cursor < fileSize && remaining > 0 {
        let toRead = Int(min(min(fileSize - cursor, remaining), Int64(jsonlSkipChunkBytes)))
        guard let chunk = try handle.read(upToCount: toRead), !chunk.isEmpty else { break }
        if let newline = chunk.firstIndex(of: 0x0A) {
            return (cursor + Int64(chunk.distance(from: chunk.startIndex, to: newline) + 1), true)
        }
        cursor += Int64(chunk.count)
        remaining -= Int64(chunk.count)
    }
    return (cursor, false)
}

private func commitUsageBuckets(_ buckets: [UsageBucket], checkpoint: IngestCheckpoint,
                                store: HistoryStore) -> (written: Int, ok: Bool) {
    let result = store.saveUsageCommitCount(buckets, checkpoint: checkpoint)
    return (result.written, result.committed)
}

@discardableResult
func scanJSONL(path: String, checkpointSource: String, store: HistoryStore,
               parserVersion: String, now: Date,
               existingCheckpoint: IngestCheckpoint?? = nil,
               maxSkipBudget: Int64 = jsonlMaxSkipBudget,
               restoreState: ((String) -> Void)? = nil,
               saveState: (() -> String?)? = nil,
               parse: (Data) -> UsageBucket?) -> JSONLScanResult {
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
          let size = (attrs[.size] as? NSNumber)?.int64Value,
          let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 else {
        return JSONLScanResult()
    }
    let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
    let previous: IngestCheckpoint?
    if let existingCheckpoint {
        previous = existingCheckpoint
    } else {
        previous = store.checkpoint(source: checkpointSource, location: path)
    }
    var offset: Int64 = 0
    var reusedCheckpoint = false
    var savedMtimeMatches = false
    var skippingOversizedLine = false
    if previous?.parserVersion == parserVersion, let progress = previous?.progress {
        let (baseProgress, savedState) = splitJSONLProgress(progress)
        let parts = baseProgress.split(separator: ":", omittingEmptySubsequences: false)
        if (parts.count == 4 || (parts.count == 5 && parts[4] == "skip")),
           let savedInode = UInt64(parts[0]), let savedOffset = Int64(parts[1]),
           let savedMtime = Int64(parts[2]), savedInode == inode, savedOffset >= 0,
           savedOffset <= size, savedMtime <= Int64(mtime) + 1,
           jsonlTailDigest(path, savedOffset) == String(parts[3]) {
            offset = savedOffset
            reusedCheckpoint = true
            savedMtimeMatches = (savedMtime == Int64(mtime))
            skippingOversizedLine = (parts.count == 5 && parts[4] == "skip")
            if let savedState {
                restoreState?(savedState)
            }
        }
    }

    func checkpoint(_ newOffset: Int64, complete: Bool, skippingLine: Bool = false,
                    readInode: UInt64? = nil, includeState: Bool = true) -> IngestCheckpoint {
        let matched = readInode.map { $0 == inode } ?? true
        let safeOffset = matched ? newOffset : 0
        let stillSkipping = matched && skippingLine && safeOffset < size
        let skipSuffix = stillSkipping ? ":skip" : ""
        let stateSuffix: String
        if matched && includeState, let encoded = saveState?(), !encoded.isEmpty {
            stateSuffix = ";s=\(encoded)"
        } else {
            stateSuffix = ""
        }
        return IngestCheckpoint(source: checkpointSource, location: path,
            progress: "\(inode):\(safeOffset):\(Int64(mtime)):\(jsonlTailDigest(path, safeOffset))\(skipSuffix)\(stateSuffix)",
            parserVersion: parserVersion, complete: matched && complete && !stillSkipping && safeOffset >= size,
            updatedAt: now)
    }

    guard size > offset else {
        if !(reusedCheckpoint && savedMtimeMatches && previous?.complete == true) {
            let cp = checkpoint(offset, complete: true)
            let ok = store.saveUsageCommit([], checkpoint: cp)
            return JSONLScanResult(recordsWritten: 0, didWrite: ok, error: ok ? nil : "Failed to save checkpoint")
        }
        return JSONLScanResult()
    }
    guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else {
        return JSONLScanResult(error: "Unable to open \(path)")
    }
    defer { try? handle.close() }
    do {
        var buckets: [UsageBucket] = []
        var currentOffset = offset
        var skippedBytes: Int64 = 0
        let budget = max(Int64(jsonlSkipChunkBytes), maxSkipBudget)
        while currentOffset < size {
            if skippingOversizedLine {
                let remainingBudget = max(0, budget - skippedBytes)
                guard remainingBudget > 0 else { break }
                let result = try skipOversizedJSONLLine(
                    handle: handle,
                    from: currentOffset,
                    fileSize: size,
                    maxBytes: remainingBudget
                )
                let advanced = result.offset - currentOffset
                guard advanced > 0 else { break }
                skippedBytes += advanced
                currentOffset = result.offset
                if result.foundNewline || currentOffset >= size {
                    skippingOversizedLine = false
                    if skippedBytes >= budget { break }
                    continue
                }
                break
            }
            try handle.seek(toOffset: UInt64(currentOffset))
            let limit = Int(min(size - currentOffset, Int64(jsonlMaxChunkBytes)))
            let data = try handle.read(upToCount: limit) ?? Data()
            guard !data.isEmpty else { break }
            var cursor = data.startIndex
            var consumed = 0
            while let newline = data[cursor...].firstIndex(of: 0x0A) {
                let line = Data(data[cursor..<newline])
                if let bucket = parse(line) { buckets.append(bucket) }
                cursor = newline + 1
                consumed = data.distance(from: data.startIndex, to: cursor)
            }
            let reachedEnd = Int64(data.count) == size - currentOffset && data.count == limit
            // A final line without a newline still counts when the file has been
            // read to its current end; otherwise wait for more bytes.
            if cursor < data.endIndex && reachedEnd {
                if let bucket = parse(Data(data[cursor...])) { buckets.append(bucket) }
                consumed = data.distance(from: data.startIndex, to: data.endIndex)
            }
            if consumed > 0 {
                currentOffset += Int64(consumed)
                break
            }
            // No newline found in a full 4 MiB chunk with more bytes remaining:
            // stream-skip the oversized single line within the per-run budget so
            // the checkpoint advances steadily without unbounded I/O or OOM.
            if data.count == jsonlMaxChunkBytes && currentOffset + Int64(data.count) < size {
                let chunkBytes = Int64(data.count)
                let remainingBudget = max(0, budget - skippedBytes - chunkBytes)
                let result = try skipOversizedJSONLLine(
                    handle: handle,
                    from: currentOffset + chunkBytes,
                    fileSize: size,
                    maxBytes: remainingBudget
                )
                skippedBytes += result.offset - currentOffset
                currentOffset = result.offset
                if result.foundNewline || currentOffset >= size {
                    skippingOversizedLine = false
                    if skippedBytes >= budget { break }
                    continue
                }
                skippingOversizedLine = true
                break
            }
            break
        }
        guard currentOffset > offset || !buckets.isEmpty else { return JSONLScanResult() }
        let newOffset = currentOffset
        // Rotation or truncation between stat and read invalidates the parsed
        // bytes. If the file vanished or shrank below the pre-read size, never
        // advance the checkpoint past the new file's beginning.
        guard let after = try? FileManager.default.attributesOfItem(atPath: path),
              let afterSize = (after[.size] as? NSNumber)?.int64Value else { return JSONLScanResult() }
        let afterInode = (after[.systemFileNumber] as? NSNumber)?.uint64Value ?? inode
        let rotated = afterInode != inode || afterSize < size
        let cp = checkpoint(rotated ? 0 : newOffset, complete: !rotated,
                            skippingLine: !rotated && skippingOversizedLine,
                            readInode: afterInode, includeState: !rotated)
        let committed = commitUsageBuckets(rotated ? [] : buckets, checkpoint: cp, store: store)
        return JSONLScanResult(
            recordsWritten: committed.written,
            didWrite: committed.ok,
            error: committed.ok ? nil : "Failed to commit usage batch"
        )
    } catch {
        // A log can rotate between stat and read; retry from the old offset.
        return JSONLScanResult(error: error.localizedDescription)
    }
}

func jsonlFiles(in root: String, prefix: String? = nil, suffix: String = ".jsonl") -> [String] {
    guard let enumerator = FileManager.default.enumerator(atPath: root) else { return [] }
    var result: [String] = []
    while let relative = enumerator.nextObject() as? String {
        guard relative.hasSuffix(suffix),
              prefix.map({ relative.hasPrefix($0) || relative.contains("/" + $0) }) ?? true else { continue }
        result.append((root as NSString).appendingPathComponent(relative))
    }
    return result
}

func openReadOnly(_ path: String) -> OpaquePointer? {
    var db: OpaquePointer?
    guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
        if let db { sqlite3_close_v2(db) }
        return nil
    }
    sqlite3_busy_timeout(db, 250)
    return db
}

enum SQLiteTablePresence {
    case present
    case missing
    case error
}

func sqliteTablePresence(_ db: OpaquePointer, named name: String) -> SQLiteTablePresence {
    var statement: OpaquePointer?
    let sql = "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ? LIMIT 1"
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
        return .error
    }
    defer { sqlite3_finalize(statement) }
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    let status = name.withCString { sqlite3_bind_text(statement, 1, $0, -1, transient) }
    guard status == SQLITE_OK else { return .error }
    switch sqlite3_step(statement) {
    case SQLITE_ROW:
        return .present
    case SQLITE_DONE:
        return .missing
    default:
        return .error
    }
}

func sqliteTableColumns(_ db: OpaquePointer, table: String) -> [String] {
    guard sqliteTablePresence(db, named: table) == .present else { return [] }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table))", -1, &statement, nil) == SQLITE_OK,
          let statement else {
        return []
    }
    defer { sqlite3_finalize(statement) }
    var columns: [String] = []
    while sqlite3_step(statement) == SQLITE_ROW {
        if let name = columnText(statement, 1), !name.isEmpty {
            columns.append(name)
        }
    }
    return columns
}

func columnText(_ statement: OpaquePointer?, _ column: Int32) -> String? {
    guard let pointer = sqlite3_column_text(statement, column) else { return nil }
    let count = Int(sqlite3_column_bytes(statement, column))
    guard count > 0 else { return "" }
    return String(decoding: UnsafeBufferPointer(start: pointer, count: count), as: UTF8.self)
}

// MARK: - Codex

final class CodexUsageCollector: UsageSourceCollector {
    static let parserVersion = "4"
    let source: SourceMode = .codex
    private let home: String

    init(home: String = CodexHome.path) { self.home = home }

    private static func present(_ value: Any?) -> Bool {
        guard let value, !(value is NSNull) else { return false }
        if let text = value as? String { return !text.isEmpty }
        return true
    }

    private static func isChildOrForkMeta(_ meta: [String: Any]) -> Bool {
        if meta["thread_source"] as? String == "subagent" { return true }
        if meta["source"] as? String == "subagent" { return true }
        if let source = meta["source"] as? [String: Any], present(source["subagent"]) { return true }
        if present(meta["parent_thread_id"]) || present(meta["forked_from_id"]) { return true }
        return false
    }

    private static func optionalNonNegativeInt64(_ dict: [String: Any], _ key: String) -> Int64? {
        guard let raw = dict[key], !(raw is NSNull) else { return nil }
        if let number = raw as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
            let doubleValue = number.doubleValue
            guard doubleValue.isFinite else { return nil }
            if doubleValue <= 0 { return 0 }
            if doubleValue >= Double(Int64.max) { return .max }
            let objCType = String(cString: number.objCType)
            if objCType == "d" || objCType == "f" {
                return Int64(doubleValue)
            }
            return max(0, number.int64Value)
        }
        if let value = raw as? Int64 { return max(0, value) }
        if let value = raw as? Int { return max(0, Int64(value)) }
        return nil
    }

    private struct ParserState: Codable {
        var sessionID: String
        var model: String
        var project: String?
        var sawFirstSessionMeta: Bool
        var isChildOrFork: Bool
        var childStartTimestamp: Double?
        var sawParentReplayMeta: Bool
        var sawChildActivityAfterMeta: Bool
        var prevCumulative: Int64?
    }

    /// Stateful parser that conservatively filters parent replay prefixes in
    /// sub-agent / fork rollouts and deduplicates re-emitted cumulative
    /// `token_count` snapshots across chunk boundaries and incremental appends.
    /// Apple's Compression framework has no Zstandard decoder, so `.jsonl.zst`
    /// rollouts remain skipped until Codex restores their plain `.jsonl` sibling.
    private final class LineParser {
        var sessionID = ""
        var model = ""
        var project: String?
        var sawFirstSessionMeta = false
        var isChildOrFork = false
        var childStartTimestamp: Double?
        var sawParentReplayMeta = false
        var sawChildActivityAfterMeta = false
        var prevCumulative: Int64?

        func restoreState(_ encoded: String) {
            guard let data = Data(base64Encoded: encoded),
                  let state = try? JSONDecoder().decode(ParserState.self, from: data) else { return }
            if sessionID.isEmpty && !state.sessionID.isEmpty {
                sessionID = state.sessionID
            }
            model = state.model
            project = ProjectPathNormalizer.normalize(state.project)
            sawFirstSessionMeta = state.sawFirstSessionMeta
            isChildOrFork = state.isChildOrFork
            childStartTimestamp = state.childStartTimestamp
            sawParentReplayMeta = state.sawParentReplayMeta
            sawChildActivityAfterMeta = state.sawChildActivityAfterMeta
            prevCumulative = state.prevCumulative
        }

        func encodeState() -> String? {
            let state = ParserState(
                sessionID: String(sessionID.prefix(128)),
                model: String(model.prefix(256)),
                project: project.map { String($0.prefix(ProjectPathNormalizer.maxLength)) },
                sawFirstSessionMeta: sawFirstSessionMeta,
                isChildOrFork: isChildOrFork,
                childStartTimestamp: childStartTimestamp,
                sawParentReplayMeta: sawParentReplayMeta,
                sawChildActivityAfterMeta: sawChildActivityAfterMeta,
                prevCumulative: prevCumulative
            )
            guard let data = try? JSONEncoder().encode(state), data.count <= 4096 else { return nil }
            return data.base64EncodedString()
        }

        func parse(_ line: Data) -> UsageBucket? {
            guard let row = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  let stamp = row["timestamp"] as? String,
                  let date = ISO8601DateParser.parse(stamp) else { return nil }
            let ts = date.timeIntervalSince1970
            let type = row["type"] as? String ?? ""
            let payload = row["payload"] as? [String: Any] ?? [:]
            let payloadType = payload["type"] as? String ?? ""

            if type == "session_meta" {
                if !sawFirstSessionMeta {
                    sawFirstSessionMeta = true
                    // The file name is the canonical session id. Only fill it when
                    // that cannot be derived, so a replayed parent meta cannot
                    // relabel this rollout.
                    if sessionID.isEmpty,
                       let id = (payload["id"] as? String) ?? (payload["session_id"] as? String), !id.isEmpty {
                        sessionID = id
                    }
                    if let cwd = ProjectPathNormalizer.normalize(payload["cwd"] as? String) {
                        project = cwd
                    }
                    childStartTimestamp = ts
                    isChildOrFork = CodexUsageCollector.isChildOrForkMeta(payload)
                } else if isChildOrFork {
                    // Subsequent session_meta in a sub-agent/fork rollout is a
                    // replayed parent header; never overwrite classification,
                    // sessionID, or child cwd, and mark that a parent replay
                    // prefix started.
                    sawParentReplayMeta = true
                    sawChildActivityAfterMeta = false
                } else if let cwd = ProjectPathNormalizer.normalize(payload["cwd"] as? String) {
                    project = cwd
                }
                return nil
            }

            if type == "turn_context" {
                if let name = payload["model"] as? String, !name.isEmpty { model = name }
                let isParentReplay = isChildOrFork && (
                    (childStartTimestamp.map { ts + 1e-6 < $0 } ?? false) ||
                    (sawParentReplayMeta && !sawChildActivityAfterMeta)
                )
                if !isParentReplay,
                   let cwd = ProjectPathNormalizer.normalize(payload["cwd"] as? String) {
                    project = cwd
                }
                return nil
            }

            if isChildOrFork && sawFirstSessionMeta {
                let notBeforeChildStart = childStartTimestamp.map { ts >= $0 - 1e-6 } ?? true
                if notBeforeChildStart {
                    let isChildActivity =
                        (type == "event_msg" && (
                            payloadType == "task_started" ||
                            payloadType == "thread_settings_applied" ||
                            payloadType == "token_usage_record"
                        )) ||
                        type == "thread_settings_applied" ||
                        type == "response_item" ||
                        type == "token_usage_record"
                    if isChildActivity {
                        sawChildActivityAfterMeta = true
                    }
                }
            }

            guard type == "event_msg", payloadType == "token_count" else { return nil }
            let info = payload["info"] as? [String: Any] ?? [:]
            // total_token_usage is cumulative; last_token_usage is this call only.
            guard let usage = info["last_token_usage"] as? [String: Any] else { return nil }
            let input = CodexUsageCollector.optionalNonNegativeInt64(usage, "input_tokens") ?? 0
            let output = CodexUsageCollector.optionalNonNegativeInt64(usage, "output_tokens") ?? 0
            guard input > 0 || output > 0 else { return nil }

            let lastTotal = CodexUsageCollector.optionalNonNegativeInt64(usage, "total_tokens")
                ?? clampedAdd(input, output)
            let totalUsage = info["total_token_usage"] as? [String: Any]
            let cumTotal = totalUsage.flatMap {
                CodexUsageCollector.optionalNonNegativeInt64($0, "total_tokens")
            }

            // Rule A: records older than the child/fork rollout start are parent replays.
            if isChildOrFork, let startTS = childStartTimestamp, ts + 1e-6 < startTS {
                if let cumTotal { prevCumulative = cumTotal }
                return nil
            }

            // Rule B: Codex re-emits identical cumulative token_count snapshots on
            // task_complete or state transitions with later timestamps. Filter them
            // for both main and child sessions.
            if let cumTotal, let prev = prevCumulative, cumTotal == prev {
                return nil
            }

            // Rule C: cumulative monotonicity and delta self-consistency.
            if let cumTotal {
                if let prev = prevCumulative {
                    if cumTotal < prev {
                        // Cumulative counter reset (e.g. child starting at 0 after
                        // replayed parent history). Count only if cumTotal == lastTotal.
                        prevCumulative = cumTotal
                        guard cumTotal == lastTotal else { return nil }
                        if isChildOrFork { sawChildActivityAfterMeta = true }
                    } else {
                        let (delta, overflow) = cumTotal.subtractingReportingOverflow(prev)
                        prevCumulative = cumTotal
                        if isChildOrFork {
                            if sawParentReplayMeta && !sawChildActivityAfterMeta {
                                return nil
                            }
                            guard !overflow && delta == lastTotal else { return nil }
                        }
                    }
                } else {
                    prevCumulative = cumTotal
                    if isChildOrFork {
                        // Modern Codex sub-agents start independently from 0
                        // (cumTotal == lastTotal). If a legacy fork first shows a
                        // parent cumulative total > lastTotal, record it as baseline
                        // and wait for subsequent exact-delta child calls.
                        guard cumTotal == lastTotal else { return nil }
                        sawChildActivityAfterMeta = true
                    } else {
                        guard cumTotal >= lastTotal else { return nil }
                    }
                }
            } else if isChildOrFork {
                // Very old logs without total_token_usage: require child activity
                // and a timestamp strictly after childStartTimestamp.
                guard sawChildActivityAfterMeta,
                      let startTS = childStartTimestamp,
                      ts > startTS + 1e-6 else { return nil }
            }

            let name = model.isEmpty ? (info["model"] as? String ?? "") : model
            let cached = CodexUsageCollector.optionalNonNegativeInt64(usage, "cached_input_tokens")
            let total = CodexUsageCollector.optionalNonNegativeInt64(usage, "total_tokens")
            let reasoning = CodexUsageCollector.optionalNonNegativeInt64(usage, "reasoning_output_tokens") ?? 0
            // Preserve legacy v2 identity for main sessions so upgrading parserVersion
            // from "2" to "3" never double-counts previously ingested main-session rows.
            // Sub-agent/fork rollouts were previously skipped, so they use a timestamp-free
            // cumulative key when total_token_usage is present.
            let identitySource: String
            if isChildOrFork, let cumTotal {
                identitySource = "codex-usage|\(sessionID)|\(name)|\(input)|\(output)|\(cumTotal)"
            } else {
                identitySource = "codex-usage|\(sessionID)|\(ts)|\(name)|\(input)|\(output)|\(cumTotal ?? -1)"
            }
            let identity = HistoryStore.digest(identitySource)
            return UsageBucket(source: .codex, scope: "call:" + identity, model: name, kind: .call,
                start: date, input: input, inputReported: true, cachedInput: cached, output: output,
                reasoning: reasoning, total: total, complete: true, project: project)
        }
    }

    func collect(store: HistoryStore, now: Date) {
        _ = collectWithReport(store: store, now: now)
    }

    func collectWithReport(store: HistoryStore, now: Date) -> SourceCollectReport {
        let roots = [
            (home as NSString).appendingPathComponent("sessions"),
            (home as NSString).appendingPathComponent("archived_sessions")
        ]
        let savedCheckpoints = store.checkpoints(source: "codex")
        var files: [(path: String, date: Date, needsScan: Bool, checkpoint: IngestCheckpoint?)] = []
        for root in roots {
            for path in jsonlFiles(in: root, prefix: "rollout-") {
                guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                      let size = (attrs[.size] as? NSNumber)?.int64Value,
                      let date = attrs[.modificationDate] as? Date else { continue }
                let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
                let checkpoint = savedCheckpoints[path]
                let needsScan = jsonlNeedsScan(
                    checkpoint,
                    parserVersion: Self.parserVersion,
                    inode: inode,
                    size: size,
                    mtime: date.timeIntervalSince1970
                )
                files.append((path, date, needsScan, checkpoint))
            }
        }
        guard !files.isEmpty else {
            return SourceCollectReport(usagePhase: .idle)
        }
        // Only scan files that actually need work so idle runs do zero tail reads.
        // Grow history forward in time in bounded batches to keep polling responsive.
        let pending = files
            .filter(\.needsScan)
            .sorted { lhs, rhs in
                if lhs.date != rhs.date { return lhs.date < rhs.date }
                return lhs.path < rhs.path
            }
        guard !pending.isEmpty else {
            return SourceCollectReport(usagePhase: .ok, usageRecordsWritten: 0)
        }

        let batch = Array(pending.prefix(60))
        var totalWritten = 0
        var errorCount = 0
        var firstError: String?
        for file in batch {
            let parser = LineParser()
            parser.sessionID = CodexHome.sessionID(fromRolloutPath: file.path) ?? ""
            let result = scanJSONL(
                path: file.path,
                checkpointSource: "codex",
                store: store,
                parserVersion: Self.parserVersion,
                now: now,
                existingCheckpoint: .some(file.checkpoint),
                restoreState: { parser.restoreState($0) },
                saveState: { parser.encodeState() },
                parse: { parser.parse($0) }
            )
            totalWritten += result.recordsWritten
            if let error = result.error {
                errorCount += 1
                if firstError == nil { firstError = error }
            }
        }
        let phase: CollectorPhase
        if errorCount == 0 {
            phase = .ok
        } else if errorCount == batch.count {
            phase = .error
        } else {
            phase = .warning
        }
        let detail = pending.count > batch.count ? "Scanned \(batch.count) of \(pending.count) pending files" : nil
        return SourceCollectReport(
            usagePhase: phase,
            usageRecordsWritten: totalWritten,
            usageError: firstError,
            detail: detail
        )
    }
}

// MARK: - Claude Code

final class ClaudeUsageCollector: UsageSourceCollector {
    static let parserVersion = "4"
    let source: SourceMode = .claude
    private let home: String
    private let maxSkipBudget: Int64

    init(home: String = ClaudeReader.home, maxSkipBudget: Int64 = jsonlMaxSkipBudget) {
        self.home = home
        self.maxSkipBudget = maxSkipBudget
    }

    /// Derives a fallback project directory segment from `~/.claude/projects/<dir>/...`.
    /// Never blindly converts `-` to `/` because repository names themselves contain hyphens:
    /// leading-hyphen encoded directory names are kept verbatim, while non-hyphen names are used directly.
    static func fallbackProject(forPath path: String, projectsRoot: String) -> String? {
        let normalizedRoot = (ProjectPathNormalizer.normalize(projectsRoot) ?? projectsRoot)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let normalizedPath = (ProjectPathNormalizer.normalize(path) ?? path)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let prefix = normalizedRoot.isEmpty ? "" : normalizedRoot + "/"
        guard !prefix.isEmpty, normalizedPath.hasPrefix(prefix) else { return nil }
        let relative = normalizedPath.dropFirst(prefix.count)
        let components = relative.split(separator: "/", omittingEmptySubsequences: true)
        // Drop the transcript filename itself; only directory segments qualify.
        guard components.count >= 2 else { return nil }
        let directoryComponents = components.dropLast()
        for segment in directoryComponents {
            let name = String(segment)
            if name == "subagents" || name.isEmpty { continue }
            return ProjectPathNormalizer.normalize(name)
        }
        return nil
    }

    private struct ParserState: Codable {
        var cwd: String?
    }

    private final class LineParser {
        let fallbackProject: String?
        private(set) var cwd: String?

        init(fallbackProject: String?) {
            self.fallbackProject = fallbackProject
        }

        func restoreState(_ encoded: String) {
            guard let data = Data(base64Encoded: encoded),
                  let state = try? JSONDecoder().decode(ParserState.self, from: data) else { return }
            if let restored = ProjectPathNormalizer.normalize(state.cwd) {
                cwd = restored
            }
        }

        func encodeState() -> String? {
            guard let cwd, !cwd.isEmpty else { return nil }
            let state = ParserState(cwd: String(cwd.prefix(ProjectPathNormalizer.maxLength)))
            guard let data = try? JSONEncoder().encode(state), data.count <= 4096 else { return nil }
            return data.base64EncodedString()
        }

        func parse(_ line: Data) -> UsageBucket? {
            guard let row = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return nil }
            let rowCwd = ProjectPathNormalizer.normalize(row["cwd"] as? String)
            if let rowCwd {
                cwd = rowCwd
            }
            guard (row["type"] as? String) == "assistant",
                  let message = row["message"] as? [String: Any],
                  let usage = message["usage"] as? [String: Any],
                  let stamp = row["timestamp"] as? String,
                  let date = ISO8601DateParser.parse(stamp) else { return nil }
            // One API call is written as several assistant lines sharing the call
            // ids and repeating the same usage, plus an early partial line. Key on
            // the call identity, falling back to the line uuid on older logs; the
            // store keeps the most complete payload under that key.
            let messageID = (message["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let requestID = (row["requestId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let identity: String
            if !messageID.isEmpty || !requestID.isEmpty {
                identity = "call:\(messageID.utf8.count):\(messageID):\(requestID)"
            } else if let uuid = row["uuid"] as? String, !uuid.isEmpty {
                identity = "uuid:\(uuid)"
            } else { return nil }
            let input = usage.int64("input_tokens")
            let output = usage.int64("output_tokens")
            guard input > 0 || output > 0 else { return nil }
            let read = usage["cache_read_input_tokens"] as? NSNumber
            let created = usage["cache_creation_input_tokens"] as? NSNumber
            let cached: Int64?
            if read == nil && created == nil { cached = nil }
            else { cached = clampedAdd(read?.int64Value ?? 0, created?.int64Value ?? 0) }
            let reasoning = (usage["output_tokens_details"] as? [String: Any])?.int64("thinking_tokens") ?? 0
            // Streaming Claude transcripts repeat one call: an early line has a
            // null stop reason, the finished line names it. Rank the finished line
            // above any partial copy regardless of the numbers it happens to carry.
            let complete = (message["stop_reason"] as? String) != nil
            let project = rowCwd ?? cwd ?? fallbackProject
            return UsageBucket(source: .claude, scope: identity,
                model: message["model"] as? String ?? "", kind: .call, start: date,
                input: input, inputReported: true, cachedInput: cached, output: output,
                reasoning: reasoning, total: nil, complete: complete, project: project)
        }
    }

    func collect(store: HistoryStore, now: Date) {
        _ = collectWithReport(store: store, now: now)
    }

    func collectWithReport(store: HistoryStore, now: Date) -> SourceCollectReport {
        let root = (home as NSString).appendingPathComponent("projects")
        let savedCheckpoints = store.checkpoints(source: "claude")
        var files: [(path: String, date: Date, needsScan: Bool, checkpoint: IngestCheckpoint?)] = []
        for path in jsonlFiles(in: root) {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                  let size = (attrs[.size] as? NSNumber)?.int64Value,
                  let date = attrs[.modificationDate] as? Date else { continue }
            let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
            let checkpoint = savedCheckpoints[path]
            let needsScan = jsonlNeedsScan(
                checkpoint,
                parserVersion: Self.parserVersion,
                inode: inode,
                size: size,
                mtime: date.timeIntervalSince1970
            )
            files.append((path, date, needsScan, checkpoint))
        }
        guard !files.isEmpty else {
            return SourceCollectReport(usagePhase: .idle)
        }
        // Scan only pending transcripts, newest active sessions first, so older
        // logs never starve recently created or updated sessions past the cap
        // and idle runs perform zero redundant tail reads.
        let pending = files
            .filter(\.needsScan)
            .sorted { lhs, rhs in
                if lhs.date != rhs.date { return lhs.date > rhs.date }
                return lhs.path < rhs.path
            }
        guard !pending.isEmpty else {
            return SourceCollectReport(usagePhase: .ok, usageRecordsWritten: 0)
        }

        let batch = Array(pending.prefix(80))
        var totalWritten = 0
        var errorCount = 0
        var firstError: String?
        for file in batch {
            let parser = LineParser(fallbackProject: Self.fallbackProject(forPath: file.path, projectsRoot: root))
            let result = scanJSONL(
                path: file.path,
                checkpointSource: "claude",
                store: store,
                parserVersion: Self.parserVersion,
                now: now,
                existingCheckpoint: .some(file.checkpoint),
                maxSkipBudget: maxSkipBudget,
                restoreState: { parser.restoreState($0) },
                saveState: { parser.encodeState() },
                parse: { parser.parse($0) }
            )
            totalWritten += result.recordsWritten
            if let error = result.error {
                errorCount += 1
                if firstError == nil { firstError = error }
            }
        }
        let phase: CollectorPhase
        if errorCount == 0 {
            phase = .ok
        } else if errorCount == batch.count {
            phase = .error
        } else {
            phase = .warning
        }
        let detail = pending.count > batch.count ? "Scanned \(batch.count) of \(pending.count) pending files" : nil
        return SourceCollectReport(
            usagePhase: phase,
            usageRecordsWritten: totalWritten,
            usageError: firstError,
            detail: detail
        )
    }
}

// MARK: - OpenCode

final class OpenCodeUsageCollector: UsageSourceCollector {
    static let parserVersion = "3"
    let source: SourceMode = .opencode
    private static let defaultBatchLimit = 2000
    private static let cursorIDAllowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.:"))

    private struct TableCursor: Equatable {
        var hasCursor: Bool
        var completedMs: Double
        var lastID: String

        static let empty = TableCursor(hasCursor: false, completedMs: 0, lastID: "")
    }

    private let path: String
    private let batchLimit: Int
    private var lastIdleCheck: (stamp: SQLiteDatabaseStamp, progress: String)?

    init(path: String = OpenCodeReader.dbPath, batchLimit: Int = OpenCodeUsageCollector.defaultBatchLimit) {
        self.path = path
        self.batchLimit = max(1, batchLimit)
    }

    private static func parseTableCursor(_ raw: Substring) -> TableCursor {
        guard !raw.isEmpty else { return .empty }
        let parts = raw.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false)
        guard let msText = parts.first, let ms = Double(msText), ms.isFinite else { return .empty }
        if parts.count == 2 {
            let decodedID = String(parts[1]).removingPercentEncoding ?? String(parts[1])
            return TableCursor(hasCursor: true, completedMs: ms, lastID: decodedID)
        }
        // Backward compatibility for legacy numeric-only timestamp checkpoints (`v2:<ms>;v1:<ms>`).
        guard ms > 0 else { return .empty }
        return TableCursor(hasCursor: true, completedMs: ms, lastID: "")
    }

    private static func encodeTableCursor(_ cursor: TableCursor) -> String {
        guard cursor.hasCursor && cursor.completedMs.isFinite else { return "0" }
        let msText: String
        if cursor.completedMs.rounded(.towardZero) == cursor.completedMs &&
           cursor.completedMs >= Double(Int64.min) &&
           cursor.completedMs <= Double(Int64.max) {
            msText = String(Int64(cursor.completedMs))
        } else {
            msText = String(cursor.completedMs)
        }
        let encodedID = cursor.lastID.addingPercentEncoding(withAllowedCharacters: cursorIDAllowed) ?? cursor.lastID
        return "\(msText),\(encodedID)"
    }

    private static func parseProgress(_ progress: String?) -> (v2: TableCursor, v1: TableCursor) {
        guard let progress, !progress.isEmpty else { return (.empty, .empty) }
        if let single = Double(progress), single.isFinite {
            let cursor = single > 0
                ? TableCursor(hasCursor: true, completedMs: single, lastID: "")
                : .empty
            return (cursor, cursor)
        }
        var v2 = TableCursor.empty
        var v1 = TableCursor.empty
        for part in progress.split(separator: ";") {
            if part.hasPrefix("v2:") {
                v2 = parseTableCursor(part.dropFirst(3))
            } else if part.hasPrefix("v1:") {
                v1 = parseTableCursor(part.dropFirst(3))
            }
        }
        return (v2, v1)
    }

    private static func bindTimestamp(_ value: Double, to statement: OpaquePointer?, index: Int32) -> Bool {
        if value.rounded(.towardZero) == value &&
           value >= Double(Int64.min) &&
           value <= Double(Int64.max) {
            return sqlite3_bind_int64(statement, index, Int64(value)) == SQLITE_OK
        }
        return sqlite3_bind_double(statement, index, value) == SQLITE_OK
    }

    private static func optionalNonNegativeTokenCount(_ statement: OpaquePointer?, column: Int32) -> Int64? {
        switch sqlite3_column_type(statement, column) {
        case SQLITE_NULL:
            return nil
        case SQLITE_INTEGER:
            return max(0, sqlite3_column_int64(statement, column))
        case SQLITE_FLOAT:
            let value = sqlite3_column_double(statement, column)
            guard value.isFinite else { return nil }
            if value <= 0 { return 0 }
            if value >= Double(Int64.max) { return .max }
            return Int64(value)
        default:
            return nil
        }
    }

    func collect(store: HistoryStore, now: Date) {
        _ = collectWithReport(store: store, now: now)
    }

    func collectWithReport(store: HistoryStore, now: Date) -> SourceCollectReport {
        guard let beforeStamp = SQLiteDatabaseStamp(path) else {
            lastIdleCheck = nil
            return SourceCollectReport(usagePhase: .idle)
        }
        let checkpoint = store.checkpoint(source: "opencode", location: path)
        if let checkpoint,
           checkpoint.parserVersion == Self.parserVersion,
           checkpoint.complete,
           let lastIdleCheck,
           lastIdleCheck.stamp == beforeStamp,
           lastIdleCheck.progress == checkpoint.progress {
            return SourceCollectReport(usagePhase: .ok, usageRecordsWritten: 0)
        }
        guard let db = openReadOnly(path) else {
            return SourceCollectReport(usagePhase: .error, usageError: "Unable to open OpenCode database")
        }
        defer { sqlite3_close_v2(db) }

        let previous: (v2: TableCursor, v1: TableCursor)
        if checkpoint?.parserVersion == Self.parserVersion {
            previous = Self.parseProgress(checkpoint?.progress)
        } else {
            previous = (.empty, .empty)
        }

        var merged: [String: UsageBucket] = [:]
        var latestV2 = previous.v2
        var latestV1 = previous.v1
        var v2ReachedEnd = true
        var v1ReachedEnd = true
        var foundAnyTable = false

        for v2 in [true, false] {
            let table = v2 ? "session_message" : "message"
            switch sqliteTablePresence(db, named: table) {
            case .missing:
                continue
            case .error:
                return SourceCollectReport(usagePhase: .error, usageError: "Failed to inspect OpenCode table \(table)")
            case .present:
                foundAnyTable = true
            }

            let sessionTable = v2 ? "session_v2" : "session"
            let sessionColumns = Set(sqliteTableColumns(db, table: sessionTable).map { $0.lowercased() })
            let hasSessionDirectory = sessionColumns.contains("id") && sessionColumns.contains("directory")
            let directorySelect = hasSessionDirectory ? "_s._session_directory" : "NULL"
            let directoryJoin = hasSessionDirectory
                ? "LEFT JOIN (SELECT id AS _session_join_id, directory AS _session_directory FROM \(sessionTable)) _s ON _s._session_join_id = \(table).session_id"
                : ""

            let role = v2 ? "type = 'assistant'" : "json_extract(data,'$.role') = 'assistant'"
            let completedExpr = OpenCodeReader.timestampSQL("completed")
            let cursor = v2 ? previous.v2 : previous.v1
            let cursorFilter = cursor.hasCursor
                ? "AND (\(completedExpr) > ?1 OR (\(completedExpr) = ?1 AND id > ?2))"
                : ""
            let sql = """
                SELECT id, session_id,
                       json_extract(data,'$.tokens.output'),
                       json_extract(data,'$.tokens.input'),
                       json_extract(data,'$.tokens.reasoning'),
                       coalesce(json_extract(data,'$.model.id'),json_extract(data,'$.modelID')),
                       \(completedExpr),
                       CASE WHEN json_type(data,'$.tokens.cache.read') IN ('integer','real')
                            THEN json_extract(data,'$.tokens.cache.read') END,
                       CASE WHEN json_type(data,'$.tokens.cache.write') IN ('integer','real')
                            THEN json_extract(data,'$.tokens.cache.write') END,
                       \(directorySelect)
                FROM \(table)
                \(directoryJoin)
                WHERE \(role) AND id IS NOT NULL
                  AND json_type(data,'$.time.completed') IN ('integer','real')
                  \(cursorFilter)
                ORDER BY \(completedExpr) ASC, id ASC LIMIT \(batchLimit)
                """
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                return SourceCollectReport(usagePhase: .error, usageError: "Failed to query OpenCode table \(table)")
            }
            defer { sqlite3_finalize(statement) }
            if cursor.hasCursor {
                guard Self.bindTimestamp(cursor.completedMs, to: statement, index: 1) else {
                    return SourceCollectReport(usagePhase: .error, usageError: "Failed to bind OpenCode cursor timestamp")
                }
                let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                let bindStatus = cursor.lastID.withCString { sqlite3_bind_text(statement, 2, $0, -1, transient) }
                guard bindStatus == SQLITE_OK else {
                    return SourceCollectReport(usagePhase: .error, usageError: "Failed to bind OpenCode cursor id")
                }
            }

            var rowCount = 0
            while true {
                let stepStatus = sqlite3_step(statement)
                if stepStatus == SQLITE_ROW {
                    rowCount += 1
                    guard let completedMs = OpenCodeReader.optionalDouble(statement, 6),
                          let id = columnText(statement, 0) else { continue }
                    let rowCursor = TableCursor(hasCursor: true, completedMs: completedMs, lastID: id)
                    if v2 {
                        latestV2 = rowCursor
                    } else {
                        latestV1 = rowCursor
                    }
                    let output = Self.optionalNonNegativeTokenCount(statement, column: 2) ?? 0
                    let input = Self.optionalNonNegativeTokenCount(statement, column: 3) ?? 0
                    guard output > 0 || input > 0 else { continue }
                    let cacheRead = Self.optionalNonNegativeTokenCount(statement, column: 7)
                    let cacheWrite = Self.optionalNonNegativeTokenCount(statement, column: 8)
                    let cachedInput: Int64?
                    if cacheRead == nil && cacheWrite == nil {
                        cachedInput = nil
                    } else {
                        cachedInput = clampedAdd(cacheRead ?? 0, cacheWrite ?? 0)
                    }
                    let reasoning = Self.optionalNonNegativeTokenCount(statement, column: 4) ?? 0
                    // A copied store regenerates neither id; session + message is
                    // the stable call identity across roots and profiles.
                    let sessionID = columnText(statement, 1) ?? ""
                    let project = ProjectPathNormalizer.normalize(columnText(statement, 9))
                    let bucket = UsageBucket(source: .opencode,
                        scope: "opencode:\(sessionID):\(id)",
                        model: columnText(statement, 5) ?? "", kind: .call,
                        start: Date(timeIntervalSince1970: completedMs / 1000),
                        input: input, inputReported: true, cachedInput: cachedInput, output: output,
                        reasoning: reasoning, total: nil, complete: true, project: project)
                    if let current = merged[bucket.scope] {
                        if bucket.quality > current.quality ||
                            (bucket.quality == current.quality && (
                                (current.project == nil && bucket.project != nil) ||
                                (bucket.start < current.start && (bucket.project != nil || current.project == nil))
                            )) {
                            merged[bucket.scope] = bucket
                        }
                    } else {
                        merged[bucket.scope] = bucket
                    }
                } else if stepStatus == SQLITE_DONE {
                    break
                } else {
                    return SourceCollectReport(usagePhase: .error, usageError: "SQLite error reading OpenCode table \(table)")
                }
            }
            if rowCount >= batchLimit {
                if v2 { v2ReachedEnd = false } else { v1ReachedEnd = false }
            }
        }

        guard foundAnyTable else {
            return SourceCollectReport(usagePhase: .warning, detail: "No OpenCode message tables found")
        }

        let buckets = merged.values.sorted { $0.start < $1.start }
        let progress = "v2:\(Self.encodeTableCursor(latestV2));v1:\(Self.encodeTableCursor(latestV1))"
        let complete = v2ReachedEnd && v1ReachedEnd
        let afterStamp = SQLiteDatabaseStamp(path)
        if buckets.isEmpty && checkpoint?.progress == progress &&
            checkpoint?.parserVersion == Self.parserVersion && checkpoint?.complete == complete {
            if complete && afterStamp == beforeStamp {
                lastIdleCheck = (beforeStamp, progress)
            }
            return SourceCollectReport(usagePhase: .ok, usageRecordsWritten: 0)
        }
        let cp = IngestCheckpoint(source: "opencode", location: path, progress: progress,
            parserVersion: Self.parserVersion, complete: complete, updatedAt: now)
        let committed = commitUsageBuckets(buckets, checkpoint: cp, store: store)
        if committed.ok && complete && afterStamp == beforeStamp {
            lastIdleCheck = (beforeStamp, progress)
        } else {
            lastIdleCheck = nil
        }
        return committed.ok
            ? SourceCollectReport(usagePhase: .ok, usageRecordsWritten: committed.written)
            : SourceCollectReport(usagePhase: .error, usageError: "Failed to commit OpenCode usage batch")
    }
}

// MARK: - Antigravity

final class AntigravityUsageCollector: UsageSourceCollector {
    static let parserVersion = "3"
    private static let workspaceColumnCandidates = [
        "workspace_uri",
        "workspace_path",
        "workspace_root",
        "directory",
        "cwd"
    ]

    private struct ConversationSummaryRow {
        let id: String
        let project: String?
    }

    let source: SourceMode = .antigravity
    private let rootsProvider: () -> [String]
    private let batchLimit: Int
    private var summaryCaches: [String: SQLiteDatabaseCache<[ConversationSummaryRow]>] = [:]
    private(set) var databaseReadCount = 0

    init(roots: (() -> [String])? = nil, batchLimit: Int = 100) {
        self.rootsProvider = roots ?? { AntigravityReader.defaultRoots() }
        self.batchLimit = max(1, batchLimit)
    }

    private func conversationSummaries(_ path: String) -> [ConversationSummaryRow]? {
        guard let db = openReadOnly(path) else { return nil }
        databaseReadCount += 1
        defer { sqlite3_close_v2(db) }
        let existingColumns = Set(sqliteTableColumns(db, table: "conversation_summaries").map { $0.lowercased() })
        let matchedColumns = Self.workspaceColumnCandidates.filter { existingColumns.contains($0) }
        let sql: String
        if matchedColumns.isEmpty {
            sql = "SELECT conversation_id FROM conversation_summaries"
        } else {
            let projectExpr = "COALESCE(" + matchedColumns.map { "NULLIF(\($0), '')" }.joined(separator: ", ") + ")"
            sql = "SELECT conversation_id, \(projectExpr) FROM conversation_summaries"
        }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        var rows: [ConversationSummaryRow] = []
        while true {
            let stepStatus = sqlite3_step(statement)
            if stepStatus == SQLITE_ROW {
                guard let id = columnText(statement, 0), UUID(uuidString: id) != nil else { continue }
                let project = matchedColumns.isEmpty ? nil : ProjectPathNormalizer.normalize(columnText(statement, 1))
                rows.append(ConversationSummaryRow(id: id, project: project))
            } else if stepStatus == SQLITE_DONE {
                return rows
            } else {
                return nil
            }
        }
    }

    private struct StepInfo {
        let start: Date
        let usage: ProtoFields?
        let retries: [ProtoFields]
        let model: String
    }

    /// Retry payloads are wrapped in an entry whose field 2 is the usage.
    private static func retryUsages(_ proto: ProtoFields, field: Int) -> [ProtoFields] {
        (0..<proto.fields.count).compactMap { index in
            guard proto.fields[index].number == field, let bytes = proto.fields[index].bytes,
                  let entry = ProtoFields(bytes) else { return nil }
            return entry.message(2)
        }
    }

    private func steps(_ db: OpaquePointer) -> [Int: StepInfo]? {
        switch sqliteTablePresence(db, named: "steps") {
        case .missing:
            return [:]
        case .error:
            return nil
        case .present:
            break
        }
        var result: [Int: StepInfo] = [:]
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT idx, metadata FROM steps ORDER BY idx DESC LIMIT 1000", -1, &statement, nil) == SQLITE_OK,
              let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        while true {
            let stepStatus = sqlite3_step(statement)
            if stepStatus == SQLITE_ROW {
                let index = Int(sqlite3_column_int64(statement, 0))
                let size = Int(sqlite3_column_bytes(statement, 1))
                guard size > 0, size <= 16 * 1024 * 1024, let pointer = sqlite3_column_blob(statement, 1),
                      let proto = ProtoFields(Data(bytes: pointer, count: size)) else { continue }
                let end = proto.duration(7).flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
                let created = (proto.message(1)?.integer(1) ?? proto.message(8)?.integer(1))
                    .flatMap { $0 > 0 ? Date(timeIntervalSince1970: Double($0)) : nil }
                guard let start = end ?? created else { continue }
                let model = proto.message(24)
                    .flatMap { Self.text($0, 12) ?? Self.text($0, 8) } ?? ""
                result[index] = StepInfo(start: start, usage: proto.message(9),
                    retries: Self.retryUsages(proto, field: 28), model: model)
            } else if stepStatus == SQLITE_DONE {
                return result
            } else {
                return nil
            }
        }
    }

    private static func text(_ proto: ProtoFields, _ number: Int) -> String? {
        guard let bytes = proto.bytes(number), let value = String(data: bytes, encoding: .utf8),
              !value.isEmpty else { return nil }
        return value
    }

    /// Any shared native id links a `gen_metadata` record and the same call's
    /// step row. Without one, the step index is the only stable local identity.
    private static func identity(_ usage: ProtoFields, fallback: String) -> String {
        if let value = text(usage, 11) { return "response:" + value }
        if let value = text(usage, 12) { return "provider:" + value }
        if let value = text(usage, 7) { return "message:" + value }
        return fallback
    }

    private func bucket(_ usage: ProtoFields, scope: String, model: String,
                        start: Date, project: String?) -> UsageBucket? {
        let totalOutput = usage.integer(3)
        let visible = usage.integer(10)
        let thinking = usage.integer(9) ?? 0
        let outputValue: UInt64
        if let visible { outputValue = min(visible, totalOutput ?? visible) }
        else { outputValue = totalOutput.map { $0 > thinking ? $0 - thinking : 0 } ?? 0 }
        let inputValue = usage.integer(2) ?? 0
        let cached = usage.integer(5)
        guard outputValue <= UInt64(Int64.max), inputValue <= UInt64(Int64.max),
              cached.map({ $0 <= UInt64(Int64.max) }) ?? true,
              outputValue > 0 || inputValue > 0 || (cached ?? 0) > 0 else { return nil }
        let reasoningValue = max(thinking, (totalOutput ?? 0) > outputValue ? (totalOutput ?? 0) - outputValue : 0)
        return UsageBucket(source: .antigravity, scope: scope, model: model, kind: .call,
            start: start, input: Int64(inputValue), inputReported: usage.integer(2) != nil,
            cachedInput: cached.flatMap { $0 <= UInt64(Int64.max) ? Int64($0) : nil },
            output: Int64(outputValue),
            reasoning: Int64(min(reasoningValue, UInt64(Int64.max))),
            total: nil, complete: true, project: project)
    }

    private static func indices(_ data: Data?) -> [Int]? {
        guard let data else { return nil }
        var value: UInt64 = 0, shift = 0
        var result: [Int] = []
        for byte in data {
            guard shift <= 63, !(shift == 63 && byte > 1) else { return nil }
            value |= UInt64(byte & 0x7f) << shift
            if byte & 0x80 == 0 {
                guard value <= UInt64(Int.max) else { return nil }
                result.append(Int(value)); value = 0; shift = 0
            } else { shift += 7 }
        }
        return shift == 0 ? result : nil
    }

    private struct PendingConversation {
        let path: String
        let id: String
        let project: String?
        let stamp: SQLiteDatabaseStamp
        let checkpoint: IngestCheckpoint?
        let previousGenRowID: Int64
    }

    private enum ConversationReadResult {
        case commit(buckets: [UsageBucket], checkpoint: IngestCheckpoint)
        case unchanged
        case error(String)
    }

    private static func decodeCheckpoint(_ checkpoint: IngestCheckpoint?, stamp: SQLiteDatabaseStamp)
        -> (previousRowID: Int64, upToDate: Bool) {
        guard let checkpoint, checkpoint.parserVersion == Self.parserVersion else {
            return (-1, false)
        }
        let parts = checkpoint.progress.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
        let previous = Int64(parts[0]) ?? -1
        let upToDate = parts.count == 2 &&
            checkpoint.complete &&
            !parts[1].isEmpty &&
            stamp.matches(savedFingerprint: String(parts[1]))
        return (previous, upToDate)
    }

    private func readConversation(_ item: PendingConversation, now: Date) -> ConversationReadResult {
        let previous = item.previousGenRowID
        var merged: [String: UsageBucket] = [:]
        var latest = previous

        func keep(_ candidate: UsageBucket?) {
            guard let candidate else { return }
            if let current = merged[candidate.scope] {
                if candidate.quality > current.quality ||
                    (candidate.quality == current.quality && candidate.start < current.start) {
                    merged[candidate.scope] = candidate
                }
            } else {
                merged[candidate.scope] = candidate
            }
        }

        var readSucceeded = true
        do {
            guard let db = openReadOnly(item.path) else {
                return .error("Unable to open Antigravity conversation database \(item.id)")
            }
            databaseReadCount += 1
            defer { sqlite3_close_v2(db) }
            guard let steps = steps(db) else {
                return .error("Failed to read Antigravity steps table for \(item.id)")
            }

            // Older builds write usage into gen_metadata; newer ones keep it in
            // steps.metadata. Both expose native response/provider/message ids, so
            // one logical call is merged once and the richest payload wins.
            switch sqliteTablePresence(db, named: "gen_metadata") {
            case .missing:
                break
            case .error:
                readSucceeded = false
            case .present:
                var statement: OpaquePointer?
                let sql = "SELECT idx, data FROM gen_metadata WHERE idx > ? ORDER BY idx ASC"
                if sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement {
                    defer { sqlite3_finalize(statement) }
                    sqlite3_bind_int64(statement, 1, previous)
                    while true {
                        let stepStatus = sqlite3_step(statement)
                        if stepStatus == SQLITE_ROW {
                            let rowID = sqlite3_column_int64(statement, 0)
                            latest = max(latest, rowID)
                            let size = Int(sqlite3_column_bytes(statement, 1))
                            guard size > 0, size <= 16 * 1024 * 1024, let pointer = sqlite3_column_blob(statement, 1),
                                  let entry = ProtoFields(Data(bytes: pointer, count: size)),
                                  let chat = entry.message(1), let usage = chat.message(4) else { continue }
                            let stepIndex = Self.indices(entry.bytes(2))?.max()
                            let created = chat.message(9)?.message(4)?.integer(1)
                                .flatMap { $0 > 0 ? Date(timeIntervalSince1970: Double($0)) : nil }
                            let at = created ?? stepIndex.flatMap { steps[$0]?.start } ?? now
                            let model = Self.text(chat, 19) ?? Self.text(chat, 21) ?? ""
                            let fallback = "call:\(item.id):\(rowID):\(stepIndex.map(String.init) ?? "-")"
                            keep(bucket(usage, scope: Self.identity(usage, fallback: fallback),
                                        model: model, start: at, project: item.project))
                            for (n, retry) in Self.retryUsages(chat, field: 17).enumerated() {
                                keep(bucket(retry, scope: "\(fallback):retry:\(n)", model: model, start: at, project: item.project))
                            }
                        } else if stepStatus == SQLITE_DONE {
                            break
                        } else {
                            readSucceeded = false
                            break
                        }
                    }
                } else {
                    readSucceeded = false
                }
            }
            if readSucceeded {
                for (index, step) in steps {
                    let scope = "step:\(item.id):\(index)"
                    if let usage = step.usage {
                        keep(bucket(usage, scope: Self.identity(usage, fallback: scope),
                                    model: step.model, start: step.start, project: item.project))
                    }
                    for (n, retry) in step.retries.enumerated() {
                        keep(bucket(retry, scope: "\(scope):retry:\(n)",
                                    model: step.model, start: step.start, project: item.project))
                    }
                }
            }
        }
        // Any transient SQLite error (such as SQLITE_BUSY / SQLITE_LOCKED) must
        // never advance the checkpoint or cache a stable stamp; retry next run.
        guard readSucceeded else {
            return .error("Transient SQLite error while reading Antigravity conversation \(item.id)")
        }
        let after = SQLiteDatabaseStamp(item.path)
        let stableStamp = (after == item.stamp) ? item.stamp.fingerprint : ""
        let buckets = merged.values.sorted { $0.start < $1.start }
        let cp = IngestCheckpoint(source: "antigravity", location: item.path,
            progress: "\(latest);\(stableStamp)",
            parserVersion: Self.parserVersion, complete: !stableStamp.isEmpty, updatedAt: now)
        if buckets.isEmpty &&
           item.checkpoint?.progress == cp.progress &&
           item.checkpoint?.parserVersion == cp.parserVersion &&
           item.checkpoint?.complete == cp.complete {
            return .unchanged
        }
        return .commit(buckets: buckets, checkpoint: cp)
    }

    func collect(store: HistoryStore, now: Date) {
        _ = collectWithReport(store: store, now: now)
    }

    func collectWithReport(store: HistoryStore, now: Date) -> SourceCollectReport {
        let savedCheckpoints = store.checkpoints(source: "antigravity")
        var foundSummaryDB = false
        var visitedPaths = Set<String>()
        var pending: [PendingConversation] = []
        var summaryErrors = 0
        var firstError: String?

        for root in rootsProvider() {
            let summaryPath = "\(root)/conversation_summaries.db"
            guard FileManager.default.fileExists(atPath: summaryPath) else { continue }
            foundSummaryDB = true
            guard let summaries = summaryCaches[root, default: .init()].read(summaryPath, load: conversationSummaries) else {
                summaryErrors += 1
                if firstError == nil { firstError = "Failed to read Antigravity conversation_summaries.db" }
                continue
            }
            for summary in summaries where UUID(uuidString: summary.id) != nil {
                let conversationPath = "\(root)/conversations/\(summary.id).db"
                guard visitedPaths.insert(conversationPath).inserted,
                      let stamp = SQLiteDatabaseStamp(conversationPath) else { continue }
                let existingCP = savedCheckpoints[conversationPath]
                let decoded = Self.decodeCheckpoint(existingCP, stamp: stamp)
                if decoded.upToDate { continue }
                pending.append(PendingConversation(
                    path: conversationPath,
                    id: summary.id,
                    project: summary.project,
                    stamp: stamp,
                    checkpoint: existingCP,
                    previousGenRowID: decoded.previousRowID
                ))
            }
        }

        guard foundSummaryDB else {
            return SourceCollectReport(usagePhase: .idle)
        }
        guard !pending.isEmpty else {
            let phase: CollectorPhase = summaryErrors == 0 ? .ok : (visitedPaths.isEmpty ? .error : .warning)
            return SourceCollectReport(
                usagePhase: phase,
                usageRecordsWritten: 0,
                usageError: firstError
            )
        }

        // Prioritize newest conversations so active sessions are always ingested first
        // while large historical backlogs drain cleanly in bounded batches.
        pending.sort { lhs, rhs in
            if lhs.stamp.lastWrite != rhs.stamp.lastWrite {
                return lhs.stamp.lastWrite > rhs.stamp.lastWrite
            }
            return lhs.path < rhs.path
        }

        let batch = Array(pending.prefix(batchLimit))
        var totalWritten = 0
        var errorCount = summaryErrors
        let attempts = summaryErrors + batch.count
        var commitBuffer: [(buckets: [UsageBucket], checkpoint: IngestCheckpoint)] = []
        commitBuffer.reserveCapacity(min(batch.count, 50))

        func flushBuffer() {
            guard !commitBuffer.isEmpty else { return }
            let result = store.saveUsageBatches(commitBuffer)
            if result.committed {
                totalWritten += result.written
            } else {
                errorCount += commitBuffer.count
                if firstError == nil { firstError = "Failed to commit Antigravity usage batch" }
            }
            commitBuffer.removeAll(keepingCapacity: true)
        }

        for item in batch {
            switch readConversation(item, now: now) {
            case .commit(let buckets, let checkpoint):
                commitBuffer.append((buckets: buckets, checkpoint: checkpoint))
                if commitBuffer.count >= 50 {
                    flushBuffer()
                }
            case .unchanged:
                break
            case .error(let message):
                errorCount += 1
                if firstError == nil { firstError = message }
            }
        }
        flushBuffer()

        let phase: CollectorPhase
        if errorCount == 0 {
            phase = .ok
        } else if attempts > 0 && errorCount >= attempts {
            phase = .error
        } else {
            phase = .warning
        }
        let detail = pending.count > batch.count
            ? "Scanned \(batch.count) of \(pending.count) pending Antigravity conversations"
            : nil
        return SourceCollectReport(
            usagePhase: phase,
            usageRecordsWritten: totalWritten,
            usageError: firstError,
            detail: detail
        )
    }
}

// MARK: - Hermes

final class HermesUsageCollector: UsageSourceCollector {
    let source: SourceMode = .hermes
    private let home: String
    private let pattern = try! NSRegularExpression(pattern:
        #"^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2},\d{3}) INFO(?: \[([^\]\r\n]+)\])? agent\.conversation_loop: API call #(\d+): (?:model=(\S+) provider=(\S+) )?in=(\d+) out=(\d+) total=(\d+) latency=(\d+(?:\.\d+)?)s(?: .*)?$"#)

    private let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss,SSS"
        formatter.isLenient = false
        return formatter
    }()

    private struct HookRow: Decodable {
        let v: Int
        let session, request, model: String
        let ended_at: Double
        let input, output: Int64
    }

    private struct HookCall {
        let at: Date
        let model: String
        let input, output: Int64
    }

    private final class HookIndex {
        private var calls: [HookCall] = []

        func add(_ call: HookCall) {
            calls.append(call)
            if calls.count > 4_000 { calls.removeFirst(calls.count - 4_000) }
        }

        /// The speed reader matches a Hook call to the nearby legacy log row
        /// with the same token counts. Usage uses the same rule so a machine
        /// with both files counts the call once.
        func contains(_ bucket: UsageBucket) -> Bool {
            calls.contains { call in
                abs(call.at.timeIntervalSince(bucket.start)) <= 2 &&
                (call.model.isEmpty || bucket.model.isEmpty || call.model == bucket.model) &&
                call.input == bucket.input && call.output == bucket.output
            }
        }
    }

    init(home: String = HermesReader.home()) { self.home = home }

    private func parseHook(_ line: Data) -> UsageBucket? {
        guard let row = try? JSONDecoder().decode(HookRow.self, from: line), row.v == 1,
              HermesReader.isValidID(row.session), HermesReader.isValidID(row.request),
              HermesReader.isEpoch(row.ended_at), row.output > 0, row.input >= 0 else { return nil }
        let key = row.session + row.request
        return UsageBucket(source: .hermes, scope: "call:" + key, model: row.model, kind: .call,
            start: Date(timeIntervalSince1970: row.ended_at), input: row.input, inputReported: true,
            cachedInput: nil, output: row.output, reasoning: 0, total: clampedAdd(row.input, row.output),
            complete: true)
    }

    private func parseLog(_ line: Data) -> UsageBucket? {
        guard let text = String(data: line, encoding: .utf8),
              let match = pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        func field(_ index: Int) -> String {
            Range(match.range(at: index), in: text).map { String(text[$0]) } ?? ""
        }
        guard let end = formatter.date(from: field(1)),
              let input = Int64(field(6)), let output = Int64(field(7)), output > 0,
              let total = Int64(field(8)) else { return nil }
        let session = field(2)
        let key = field(1) + ":" + (session.isEmpty ? "" : HermesReader.digest(session)) + ":" + field(3)
        return UsageBucket(source: .hermes, scope: "call:" + key, model: field(4), kind: .call,
            start: end, input: input, inputReported: true, cachedInput: nil, output: output,
            reasoning: 0, total: total, complete: true)
    }

    /// Index the newest 8 MiB of every Hook file before reading the logs. This
    /// is independent of the ingest checkpoint, so a log row arriving in a
    /// later run is still recognized as the Hook call it duplicates.
    private func hookCalls(paths: [String]) -> HookIndex {
        let index = HookIndex()
        for path in paths.reversed() {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                  let size = (attrs[.size] as? NSNumber)?.int64Value,
                  let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { continue }
            defer { try? handle.close() }
            let length = Int(min(size, 8 * 1024 * 1024))
            let offset = size - Int64(length)
            do {
                try handle.seek(toOffset: UInt64(offset))
                guard let data = try handle.read(upToCount: length) else { continue }
                var cursor = data.startIndex
                if offset > 0, let first = data.firstIndex(of: 0x0A) { cursor = first + 1 }
                while let newline = data[cursor...].firstIndex(of: 0x0A) {
                    let bucket = parseHook(Data(data[cursor..<newline]))
                    cursor = newline + 1
                    if let bucket {
                        index.add(HookCall(at: bucket.start, model: bucket.model,
                                           input: bucket.input, output: bucket.output))
                    }
                }
            } catch {
                // A rotated Hook file is indexed again on the next run.
            }
        }
        return index
    }

    func collect(store: HistoryStore, now: Date) {
        _ = collectWithReport(store: store, now: now)
    }

    func collectWithReport(store: HistoryStore, now: Date) -> SourceCollectReport {
        let root = URL(fileURLWithPath: home)
        let hook = HermesReader.logURL(home: home)
        let logs = (0...3).map { root.appendingPathComponent("logs/agent.log\($0 == 0 ? "" : ".\($0)")").path }
        let hooks = [hook.appendingPathExtension("1").path, hook.path]
        let existingHooks = hooks.filter { FileManager.default.fileExists(atPath: $0) }
        let existingLogs = logs.reversed().filter { FileManager.default.fileExists(atPath: $0) }
        guard !existingHooks.isEmpty || !existingLogs.isEmpty else {
            return SourceCollectReport(usagePhase: .idle)
        }

        let indexedHooks = hookCalls(paths: existingHooks)
        var totalWritten = 0
        var attempts = 0
        var errorCount = 0
        var firstError: String?

        for path in existingHooks {
            attempts += 1
            let result = scanJSONL(path: path, checkpointSource: "hermes", store: store,
                                   parserVersion: jsonlParserVersion, now: now, parse: parseHook)
            totalWritten += result.recordsWritten
            if let error = result.error {
                errorCount += 1
                if firstError == nil { firstError = error }
            }
        }
        for path in existingLogs {
            attempts += 1
            let result = scanJSONL(path: path, checkpointSource: "hermes", store: store,
                                   parserVersion: jsonlParserVersion, now: now, parse: { line in
                guard let bucket = parseLog(line), !indexedHooks.contains(bucket) else { return nil }
                return bucket
            })
            totalWritten += result.recordsWritten
            if let error = result.error {
                errorCount += 1
                if firstError == nil { firstError = error }
            }
        }
        let phase: CollectorPhase
        if errorCount == 0 {
            phase = .ok
        } else if errorCount == attempts {
            phase = .error
        } else {
            phase = .warning
        }
        return SourceCollectReport(
            usagePhase: phase,
            usageRecordsWritten: totalWritten,
            usageError: firstError
        )
    }
}

// MARK: - Cursor

final class CursorUsageCollector: UsageSourceCollector {
    let source: SourceMode = .cursor
    private let path: String

    init(path: String = CursorReader.logPath()) { self.path = path }

    private func parse(_ line: Data) -> UsageBucket? {
        guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let event = (object["event"] as? String) ?? (object["hook_event_name"] as? String),
              event == "stop", object["status"] as? String == "completed",
              let ids = object["ids"] as? [String: Any] else { return nil }
        func string(_ keys: [String]) -> String? {
            for key in keys {
                if let value = object[key] as? String, !value.isEmpty { return value }
                if let value = ids[key] as? String, !value.isEmpty { return value }
            }
            return nil
        }
        func number(_ keys: [String]) -> Int64? {
            for key in keys {
                if let value = object[key] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() {
                    return value.int64Value
                }
            }
            return nil
        }
        guard let conversation = string(["conversation_id", "conversationId", "session_id", "sessionId"]),
              let nanos = number(["received_unix_ns"]), nanos > 0 else { return nil }
        let generation = string(["generation_id", "generationId"]) ?? ""
        let measurements = object["measurements"] as? [String: Any] ?? [:]
        func token(_ keys: [String]) -> Int64? {
            for key in keys {
                if let value = measurements[key] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() {
                    return value.int64Value
                }
            }
            return nil
        }
        guard let output = token(["output_tokens", "outputTokens"]), output > 0 else { return nil }
        let input = token(["input_tokens", "inputTokens"]) ?? 0
        let identity = generation.isEmpty
            ? conversation + "|stop|" + String(nanos)
            : conversation + "|" + generation
        return UsageBucket(source: .cursor, scope: "call:" + identity,
            model: string(["model", "model_id", "modelId"]) ?? "", kind: .call,
            start: Date(timeIntervalSince1970: Double(nanos) / 1_000_000_000),
            input: input, inputReported: true,
            cachedInput: token(["cache_read_tokens", "cacheReadTokens"]), output: output,
            reasoning: token(["reasoning_tokens", "reasoningTokens"]) ?? 0,
            total: token(["total_tokens", "totalTokens"]), complete: true)
    }

    func collect(store: HistoryStore, now: Date) {
        _ = collectWithReport(store: store, now: now)
    }

    func collectWithReport(store: HistoryStore, now: Date) -> SourceCollectReport {
        let existingPaths = [path + ".1", path].filter { FileManager.default.fileExists(atPath: $0) }
        guard !existingPaths.isEmpty else {
            return SourceCollectReport(usagePhase: .idle)
        }
        var totalWritten = 0
        var errorCount = 0
        var firstError: String?
        for logPath in existingPaths {
            let result = scanJSONL(path: logPath, checkpointSource: "cursor", store: store,
                                   parserVersion: jsonlParserVersion, now: now, parse: parse)
            totalWritten += result.recordsWritten
            if let error = result.error {
                errorCount += 1
                if firstError == nil { firstError = error }
            }
        }
        let phase: CollectorPhase
        if errorCount == 0 {
            phase = .ok
        } else if errorCount == existingPaths.count {
            phase = .error
        } else {
            phase = .warning
        }
        return SourceCollectReport(
            usagePhase: phase,
            usageRecordsWritten: totalWritten,
            usageError: firstError
        )
    }
}
