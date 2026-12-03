import Foundation
import SQLite3

private let jsonlParserVersion = "2"
private let claudeParserVersion = "3"

/// A local-only usage collector. Each implementation reads one tool's own
/// logs or databases, never modifies them, and commits parsed buckets together
/// with its read checkpoint so an interrupted scan can resume safely.
protocol UsageSourceCollector {
    var source: SourceMode { get }
    func collect(store: HistoryStore, now: Date)
}

/// Background orchestrator. Usage scans are much slower than the one-second
/// speed poll and are deliberately independent of the menu-bar snapshot.
final class UsageCollector {
    let store: HistoryStore
    private let collectors: [UsageSourceCollector]
    private let queue = DispatchQueue(label: "io.github.thinkofuture.tokspeed.usage", qos: .utility)
    private var lastRun = Date.distantPast
    private var running = false
    private let interval: TimeInterval
    /// Called on the main queue after a completed scan, so an open history
    /// window can show newly ingested usage without being reopened.
    var onChange: (() -> Void)?

    init(store: HistoryStore, interval: TimeInterval = 60,
         collectors: [UsageSourceCollector]? = nil) {
        self.store = store
        self.interval = interval
        // The two locally verifiable sources run first.
        self.collectors = collectors ?? [
            CodexUsageCollector(),
            AntigravityUsageCollector(),
            ClaudeUsageCollector(),
            OpenCodeUsageCollector(),
            HermesUsageCollector(),
            CursorUsageCollector()
        ]
    }

    /// Scheduling state is owned by `queue`, so a caller on the speed poll
    /// queue can never race a scan that is finishing on the usage queue.
    func schedule(now: Date = Date(), force: Bool = false) {
        queue.async { [weak self] in
            guard let self else { return }
            guard !self.running, force || now.timeIntervalSince(self.lastRun) >= self.interval else { return }
            self.running = true
            self.collect(now: Date())
            self.lastRun = Date()
            self.running = false
            let notify = self.onChange
            DispatchQueue.main.async { notify?() }
        }
    }

    func collect(now: Date = Date()) {
        for collector in collectors { collector.collect(store: store, now: now) }
    }
}

// MARK: - Shared incremental JSONL scan

/// Progress is `inode:offset:mtime:tail-digest`. The digest of the bytes just
/// before the offset lets an append continue while a same-inode rewrite or a
/// truncate-and-reappend starts over instead of silently skipping new lines.
private func jsonlTailDigest(_ path: String, _ offset: Int64) -> String {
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

private let jsonlMaxChunkBytes = 4 * 1024 * 1024
private let jsonlSkipChunkBytes = 256 * 1024
private let jsonlMaxSkipBudget: Int64 = 64 * 1024 * 1024

private func jsonlNeedsScan(_ checkpoint: IngestCheckpoint?, parserVersion: String,
                            inode: UInt64, size: Int64, mtime: TimeInterval) -> Bool {
    guard let checkpoint, checkpoint.parserVersion == parserVersion, checkpoint.complete else { return true }
    let parts = checkpoint.progress.split(separator: ":", omittingEmptySubsequences: false)
    guard parts.count == 4,
          let savedInode = UInt64(parts[0]),
          let savedOffset = Int64(parts[1]),
          let savedMtime = Int64(parts[2]) else { return true }
    return savedInode != inode || savedOffset != size || savedMtime != Int64(mtime)
}

private func skipOversizedJSONLLine(handle: FileHandle, from startOffset: Int64,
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

func scanJSONL(path: String, checkpointSource: String, store: HistoryStore,
               parserVersion: String, now: Date,
               existingCheckpoint: IngestCheckpoint?? = nil,
               maxSkipBudget: Int64 = jsonlMaxSkipBudget,
               parse: (Data) -> UsageBucket?) {
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
          let size = (attrs[.size] as? NSNumber)?.int64Value,
          let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 else { return }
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
        let parts = progress.split(separator: ":", omittingEmptySubsequences: false)
        if (parts.count == 4 || (parts.count == 5 && parts[4] == "skip")),
           let savedInode = UInt64(parts[0]), let savedOffset = Int64(parts[1]),
           let savedMtime = Int64(parts[2]), savedInode == inode, savedOffset >= 0,
           savedOffset <= size, savedMtime <= Int64(mtime) + 1,
           jsonlTailDigest(path, savedOffset) == String(parts[3]) {
            offset = savedOffset
            reusedCheckpoint = true
            savedMtimeMatches = (savedMtime == Int64(mtime))
            skippingOversizedLine = (parts.count == 5 && parts[4] == "skip")
        }
    }

    func checkpoint(_ newOffset: Int64, complete: Bool, skippingLine: Bool = false, readInode: UInt64? = nil) -> IngestCheckpoint {
        let matched = readInode.map { $0 == inode } ?? true
        let safeOffset = matched ? newOffset : 0
        let stillSkipping = matched && skippingLine && safeOffset < size
        let suffix = stillSkipping ? ":skip" : ""
        return IngestCheckpoint(source: checkpointSource, location: path,
            progress: "\(inode):\(safeOffset):\(Int64(mtime)):\(jsonlTailDigest(path, safeOffset))\(suffix)",
            parserVersion: parserVersion, complete: matched && complete && !stillSkipping && safeOffset >= size,
            updatedAt: now)
    }

    guard size > offset else {
        if !(reusedCheckpoint && savedMtimeMatches && previous?.complete == true) {
            _ = store.saveUsageCommit([], checkpoint: checkpoint(offset, complete: true))
        }
        return
    }
    guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { return }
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
        guard currentOffset > offset || !buckets.isEmpty else { return }
        let newOffset = currentOffset
        // Rotation or truncation between stat and read invalidates the parsed
        // bytes. If the file vanished or shrank below the pre-read size, never
        // advance the checkpoint past the new file's beginning.
        guard let after = try? FileManager.default.attributesOfItem(atPath: path),
              let afterSize = (after[.size] as? NSNumber)?.int64Value else { return }
        let afterInode = (after[.systemFileNumber] as? NSNumber)?.uint64Value ?? inode
        let rotated = afterInode != inode || afterSize < size
        _ = store.saveUsageCommit(rotated ? [] : buckets,
            checkpoint: checkpoint(rotated ? 0 : newOffset, complete: !rotated,
                                   skippingLine: !rotated && skippingOversizedLine,
                                   readInode: afterInode))
    } catch {
        // A log can rotate between stat and read; retry from the old offset.
    }
}

private func jsonlFiles(in root: String, prefix: String? = nil, suffix: String = ".jsonl") -> [String] {
    guard let enumerator = FileManager.default.enumerator(atPath: root) else { return [] }
    var result: [String] = []
    while let relative = enumerator.nextObject() as? String {
        guard relative.hasSuffix(suffix),
              prefix.map({ relative.hasPrefix($0) || relative.contains("/" + $0) }) ?? true else { continue }
        result.append((root as NSString).appendingPathComponent(relative))
    }
    return result
}

private func openReadOnly(_ path: String) -> OpaquePointer? {
    var db: OpaquePointer?
    guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
        if let db { sqlite3_close_v2(db) }
        return nil
    }
    sqlite3_busy_timeout(db, 250)
    return db
}

private func columnText(_ statement: OpaquePointer?, _ column: Int32) -> String? {
    guard let pointer = sqlite3_column_text(statement, column) else { return nil }
    let count = Int(sqlite3_column_bytes(statement, column))
    guard count > 0 else { return "" }
    return String(decoding: UnsafeBufferPointer(start: pointer, count: count), as: UTF8.self)
}

// MARK: - Codex

final class CodexUsageCollector: UsageSourceCollector {
    let source: SourceMode = .codex
    private let home: String

    init(home: String = CodexHome.path) { self.home = home }

    /// Forks and spawned sub-agents replay their parent's `token_count` records
    /// with new timestamps. Counting those copies would create a token spike at
    /// the fork time and double-count the parent's history. Apple's Compression
    /// framework has no Zstandard decoder, and a Homebrew binary cannot be a
    /// runtime dependency, so `.jsonl.zst` rollouts are left untouched until
    /// Codex restores their plain sibling; the suffix filter below does that.
    private static func present(_ value: Any?) -> Bool {
        guard let value, !(value is NSNull) else { return false }
        if let text = value as? String { return !text.isEmpty }
        return true
    }

    private static func isReplayRollout(_ path: String) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { return false }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: 512 * 1024)) ?? Data()
        var cursor = data.startIndex
        while let newline = data[cursor...].firstIndex(of: 0x0A) {
            let line = Data(data[cursor..<newline])
            cursor = newline + 1
            guard let row = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  (row["type"] as? String) == "session_meta",
                  let meta = row["payload"] as? [String: Any] else { continue }
            // Only the first session_meta is canonical; a replayed parent meta
            // later in a rollout must not change the child's classification.
            if meta["thread_source"] as? String == "subagent" { return true }
            if meta["source"] as? String == "subagent" { return true }
            if let source = meta["source"] as? [String: Any], present(source["subagent"]) { return true }
            if present(meta["parent_thread_id"]) || present(meta["forked_from_id"]) { return true }
            return false
        }
        return false
    }

    private final class LineParser {
        var sessionID = ""
        var model = ""

        func parse(_ line: Data) -> UsageBucket? {
            guard let row = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  let stamp = row["timestamp"] as? String,
                  let date = ISO8601DateParser.parse(stamp) else { return nil }
            let type = row["type"] as? String ?? ""
            let payload = row["payload"] as? [String: Any] ?? [:]
            if type == "session_meta" {
                // The file name is the canonical session id. Only fill it when
                // that cannot be derived, so a replayed parent meta cannot
                // relabel this rollout.
                if sessionID.isEmpty,
                   let id = (payload["id"] as? String) ?? (payload["session_id"] as? String), !id.isEmpty {
                    sessionID = id
                }
                return nil
            }
            if type == "turn_context" {
                if let name = payload["model"] as? String { model = name }
                return nil
            }
            guard type == "event_msg", (payload["type"] as? String) == "token_count" else { return nil }
            let info = payload["info"] as? [String: Any] ?? [:]
            // total_token_usage is cumulative; last_token_usage is this call only.
            guard let usage = info["last_token_usage"] as? [String: Any] else { return nil }
            let input = usage.int64("input_tokens")
            let output = usage.int64("output_tokens")
            guard input > 0 || output > 0 else { return nil }
            let name = model.isEmpty ? (info["model"] as? String ?? "") : model
            let cached = usage["cached_input_tokens"] == nil ? nil : usage.int64("cached_input_tokens")
            let total = usage["total_tokens"] == nil ? nil : usage.int64("total_tokens")
            let cumulative = (info["total_token_usage"] as? [String: Any])?["total_tokens"] as? NSNumber
            let identity = HistoryStore.digest(
                "codex-usage|\(sessionID)|\(date.timeIntervalSince1970)|\(name)|\(input)|\(output)|" +
                "\(cumulative?.int64Value ?? -1)")
            return UsageBucket(source: .codex, scope: "call:" + identity, model: name, kind: .call,
                start: date, input: input, inputReported: true, cachedInput: cached, output: output,
                reasoning: usage.int64("reasoning_output_tokens"), total: total, complete: true)
        }
    }

    func collect(store: HistoryStore, now: Date) {
        let roots = [
            (home as NSString).appendingPathComponent("sessions"),
            (home as NSString).appendingPathComponent("archived_sessions")
        ]
        var files: [(path: String, date: Date, needsScan: Bool, checkpoint: IngestCheckpoint?)] = []
        for root in roots {
            for path in jsonlFiles(in: root, prefix: "rollout-") {
                guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                      let size = (attrs[.size] as? NSNumber)?.int64Value,
                      let date = attrs[.modificationDate] as? Date else { continue }
                let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
                let checkpoint = store.checkpoint(source: "codex", location: path)
                let needsScan = jsonlNeedsScan(
                    checkpoint,
                    parserVersion: jsonlParserVersion,
                    inode: inode,
                    size: size,
                    mtime: date.timeIntervalSince1970
                )
                files.append((path, date, needsScan, checkpoint))
            }
        }
        // Continue unfinished scans first, then grow history forward in time.
        // A bounded batch keeps the one-second menu-bar poll responsive.
        files.sort { lhs, rhs in
            if lhs.needsScan != rhs.needsScan { return lhs.needsScan && !rhs.needsScan }
            return lhs.date < rhs.date
        }
        for file in files.prefix(60) {
            let parser = LineParser()
            parser.sessionID = CodexHome.sessionID(fromRolloutPath: file.path) ?? ""
            let skipReplay = Self.isReplayRollout(file.path)
            scanJSONL(path: file.path, checkpointSource: "codex", store: store,
                      parserVersion: jsonlParserVersion, now: now,
                      existingCheckpoint: .some(file.checkpoint),
                      parse: skipReplay ? { _ in nil } : { parser.parse($0) })
        }
    }
}

// MARK: - Claude Code

final class ClaudeUsageCollector: UsageSourceCollector {
    let source: SourceMode = .claude
    private let home: String
    private let maxSkipBudget: Int64

    init(home: String = ClaudeReader.home, maxSkipBudget: Int64 = jsonlMaxSkipBudget) {
        self.home = home
        self.maxSkipBudget = maxSkipBudget
    }

    private func parse(_ line: Data) -> UsageBucket? {
        guard let row = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              (row["type"] as? String) == "assistant",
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
        return UsageBucket(source: .claude, scope: identity,
            model: message["model"] as? String ?? "", kind: .call, start: date,
            input: input, inputReported: true, cachedInput: cached, output: output,
            reasoning: reasoning, total: nil, complete: complete)
    }

    func collect(store: HistoryStore, now: Date) {
        let root = (home as NSString).appendingPathComponent("projects")
        var files: [(path: String, date: Date, needsScan: Bool, checkpoint: IngestCheckpoint?)] = []
        for path in jsonlFiles(in: root) {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                  let size = (attrs[.size] as? NSNumber)?.int64Value,
                  let date = attrs[.modificationDate] as? Date else { continue }
            let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
            let checkpoint = store.checkpoint(source: "claude", location: path)
            let needsScan = jsonlNeedsScan(
                checkpoint,
                parserVersion: claudeParserVersion,
                inode: inode,
                size: size,
                mtime: date.timeIntervalSince1970
            )
            files.append((path, date, needsScan, checkpoint))
        }
        // Scan pending transcripts first, newest active sessions first, so older
        // logs never starve recently created or updated sessions past the cap.
        files.sort { lhs, rhs in
            if lhs.needsScan != rhs.needsScan { return lhs.needsScan && !rhs.needsScan }
            if lhs.date != rhs.date { return lhs.date > rhs.date }
            return lhs.path < rhs.path
        }
        for file in files.prefix(80) {
            scanJSONL(path: file.path, checkpointSource: "claude", store: store,
                      parserVersion: claudeParserVersion, now: now,
                      existingCheckpoint: .some(file.checkpoint),
                      maxSkipBudget: maxSkipBudget,
                      parse: parse)
        }
    }
}

// MARK: - OpenCode

final class OpenCodeUsageCollector: UsageSourceCollector {
    let source: SourceMode = .opencode
    private let path: String

    init(path: String = OpenCodeReader.dbPath) { self.path = path }

    func collect(store: HistoryStore, now: Date) {
        guard let db = openReadOnly(path) else { return }
        defer { sqlite3_close_v2(db) }
        let checkpoint = store.checkpoint(source: "opencode", location: path)
        let previous = Int64(checkpoint?.progress ?? "") ?? 0
        var merged: [String: UsageBucket] = [:]
        var latest = previous

        for v2 in [true, false] {
            let table = v2 ? "session_message" : "message"
            let role = v2 ? "type = 'assistant'" : "json_extract(data,'$.role') = 'assistant'"
            let sql = """
                SELECT id, session_id,
                       json_extract(data,'$.tokens.output'),
                       json_extract(data,'$.tokens.input'),
                       json_extract(data,'$.tokens.reasoning'),
                       coalesce(json_extract(data,'$.model.id'),json_extract(data,'$.modelID')),
                       json_extract(data,'$.time.completed')
                FROM \(table)
                WHERE \(role) AND json_type(data,'$.time.completed') IN ('integer','real')
                  AND json_extract(data,'$.time.completed') > ?
                ORDER BY json_extract(data,'$.time.completed') ASC LIMIT 2000
                """
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { continue }
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_int64(statement, 1, previous)
            while sqlite3_step(statement) == SQLITE_ROW {
                let completed = sqlite3_column_int64(statement, 6)
                let output = sqlite3_column_int64(statement, 2)
                let input = sqlite3_column_int64(statement, 3)
                guard output > 0 || input > 0, let id = columnText(statement, 0) else { continue }
                latest = max(latest, completed)
                // A copied store regenerates neither id; session + message is
                // the stable call identity across roots and profiles.
                let sessionID = columnText(statement, 1) ?? ""
                let bucket = UsageBucket(source: .opencode,
                    scope: "opencode:\(sessionID):\(id)",
                    model: columnText(statement, 5) ?? "", kind: .call,
                    start: Date(timeIntervalSince1970: Double(completed) / 1000),
                    input: input, inputReported: true, cachedInput: nil, output: output,
                    reasoning: sqlite3_column_int64(statement, 4), total: nil, complete: true)
                if let current = merged[bucket.scope] {
                    if bucket.quality > current.quality ||
                        (bucket.quality == current.quality && bucket.start < current.start) {
                        merged[bucket.scope] = bucket
                    }
                } else {
                    merged[bucket.scope] = bucket
                }
            }
        }
        let buckets = merged.values.sorted { $0.start < $1.start }
        let progress = String(latest)
        if buckets.isEmpty && checkpoint?.progress == progress &&
            checkpoint?.parserVersion == "1" && checkpoint?.complete == true {
            return
        }
        let cp = IngestCheckpoint(source: "opencode", location: path, progress: progress,
            parserVersion: "1", complete: true, updatedAt: now)
        _ = store.saveUsageCommit(buckets, checkpoint: cp)
    }
}

// MARK: - Antigravity

final class AntigravityUsageCollector: UsageSourceCollector {
    private static let parserVersion = "2"
    let source: SourceMode = .antigravity
    private let rootsProvider: () -> [String]
    private var summaryCaches: [String: SQLiteDatabaseCache<[String]>] = [:]
    private(set) var databaseReadCount = 0

    init(roots: (() -> [String])? = nil) {
        self.rootsProvider = roots ?? { AntigravityReader.defaultRoots() }
    }

    private enum TablePresence {
        case present
        case missing
        case error
    }

    private func tablePresence(_ db: OpaquePointer, named name: String) -> TablePresence {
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

    private func conversationIDs(_ path: String) -> [String]? {
        guard let db = openReadOnly(path) else { return nil }
        databaseReadCount += 1
        defer { sqlite3_close_v2(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT conversation_id FROM conversation_summaries", -1, &statement, nil) == SQLITE_OK,
              let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        var ids: [String] = []
        while true {
            let stepStatus = sqlite3_step(statement)
            if stepStatus == SQLITE_ROW {
                if let id = columnText(statement, 0), UUID(uuidString: id) != nil { ids.append(id) }
            } else if stepStatus == SQLITE_DONE {
                return ids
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
        switch tablePresence(db, named: "steps") {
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
                        start: Date) -> UsageBucket? {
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
            total: nil, complete: true)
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

    private func collect(conversation path: String, id: String, store: HistoryStore, now: Date) {
        guard let before = SQLiteDatabaseStamp(path) else { return }
        let checkpoint = store.checkpoint(source: "antigravity", location: path)
        var previous: Int64 = -1
        if let checkpoint, checkpoint.parserVersion == Self.parserVersion {
            let parts = checkpoint.progress.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
            if let savedLatest = Int64(parts[0]) { previous = savedLatest }
            if parts.count == 2, checkpoint.complete, !parts[1].isEmpty,
               String(parts[1]) == before.fingerprint {
                return
            }
        } else if let checkpoint, let savedLatest = Int64(checkpoint.progress) {
            previous = savedLatest
        }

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
            guard let db = openReadOnly(path) else { return }
            databaseReadCount += 1
            defer { sqlite3_close_v2(db) }
            guard let steps = steps(db) else { return }

            // Older builds write usage into gen_metadata; newer ones keep it in
            // steps.metadata. Both expose native response/provider/message ids, so
            // one logical call is merged once and the richest payload wins.
            switch tablePresence(db, named: "gen_metadata") {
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
                            let fallback = "call:\(id):\(rowID):\(stepIndex.map(String.init) ?? "-")"
                            keep(bucket(usage, scope: Self.identity(usage, fallback: fallback),
                                        model: model, start: at))
                            for (n, retry) in Self.retryUsages(chat, field: 17).enumerated() {
                                keep(bucket(retry, scope: "\(fallback):retry:\(n)", model: model, start: at))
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
                    let scope = "step:\(id):\(index)"
                    if let usage = step.usage {
                        keep(bucket(usage, scope: Self.identity(usage, fallback: scope),
                                    model: step.model, start: step.start))
                    }
                    for (n, retry) in step.retries.enumerated() {
                        keep(bucket(retry, scope: "\(scope):retry:\(n)",
                                    model: step.model, start: step.start))
                    }
                }
            }
        }
        // Any transient SQLite error (such as SQLITE_BUSY / SQLITE_LOCKED) must
        // never advance the checkpoint or cache a stable stamp; retry next run.
        guard readSucceeded else { return }
        let after = SQLiteDatabaseStamp(path)
        let stableStamp = (after == before) ? before.fingerprint : ""
        let buckets = merged.values.sorted { $0.start < $1.start }
        let cp = IngestCheckpoint(source: "antigravity", location: path,
            progress: "\(latest);\(stableStamp)",
            parserVersion: Self.parserVersion, complete: !stableStamp.isEmpty, updatedAt: now)
        _ = store.saveUsageCommit(buckets, checkpoint: cp)
    }

    func collect(store: HistoryStore, now: Date) {
        for root in rootsProvider() {
            let summaryPath = "\(root)/conversation_summaries.db"
            guard let ids = summaryCaches[root, default: .init()].read(summaryPath, load: conversationIDs) else { continue }
            for id in ids where UUID(uuidString: id) != nil {
                collect(conversation: "\(root)/conversations/\(id).db", id: id, store: store, now: now)
            }
        }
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
        let root = URL(fileURLWithPath: home)
        let hook = HermesReader.logURL(home: home)
        let logs = (0...3).map { root.appendingPathComponent("logs/agent.log\($0 == 0 ? "" : ".\($0)")").path }
        let hooks = [hook.appendingPathExtension("1").path, hook.path]
        let indexedHooks = hookCalls(paths: hooks)
        for path in hooks {
            scanJSONL(path: path, checkpointSource: "hermes", store: store,
                      parserVersion: jsonlParserVersion, now: now, parse: parseHook)
        }
        for path in logs.reversed() {
            scanJSONL(path: path, checkpointSource: "hermes", store: store,
                      parserVersion: jsonlParserVersion, now: now, parse: { line in
                guard let bucket = parseLog(line), !indexedHooks.contains(bucket) else { return nil }
                return bucket
            })
        }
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
        for path in [path + ".1", path] {
            scanJSONL(path: path, checkpointSource: "cursor", store: store,
                      parserVersion: jsonlParserVersion, now: now, parse: parse)
        }
    }
}
