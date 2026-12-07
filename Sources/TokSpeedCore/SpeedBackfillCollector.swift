import Foundation
import SQLite3

private let codexSpeedParserVersion = "1"
private let claudeSpeedParserVersion = "1"
private let opencodeSpeedParserVersion = "1"
private let antigravitySpeedParserVersion = "1"
private let hermesSpeedParserVersion = "1"
private let cursorSpeedParserVersion = "1"

let speedJSONLMaxBytesPerPass: Int64 = 32 * 1024 * 1024

// MARK: - Shared speed commit & incremental JSONL scanner

private func deduplicatedValidSpeedSamples(_ samples: [SpeedHistorySample]) -> [SpeedHistorySample] {
    var seen = Set<String>()
    var valid: [SpeedHistorySample] = []
    valid.reserveCapacity(samples.count)
    for sample in samples where sample.isValid {
        let key = "\(sample.source.rawValue):\(sample.sampleID)"
        if seen.insert(key).inserted {
            valid.append(sample)
        }
    }
    return valid
}

private func commitSpeedSamples(_ samples: [SpeedHistorySample],
                                checkpoint: IngestCheckpoint,
                                store: HistoryStore) -> (written: Int, ok: Bool) {
    let valid = deduplicatedValidSpeedSamples(samples)
    let result = store.saveSpeedCommitCount(valid, checkpoint: checkpoint)
    return (result.inserted, result.committed)
}

struct SpeedJSONLScanResult: Equatable {
    var samplesWritten: Int = 0
    var didReadFile: Bool = false
    var error: String? = nil
}

/// Incrementally scans a JSONL file from its saved speed checkpoint without
/// tail truncation or live sample caps. Streams 4 MiB chunks and skips single
/// lines exceeding 4 MiB within a bounded skip budget to prevent OOM.
@discardableResult
func scanSpeedJSONL(
    path: String,
    checkpointSource: String,
    store: HistoryStore,
    parserVersion: String,
    now: Date,
    existingCheckpoint: IngestCheckpoint?? = nil,
    maxBytesPerPass: Int64 = speedJSONLMaxBytesPerPass,
    maxSkipBudget: Int64 = jsonlMaxSkipBudget,
    restoreState: ((String) -> Void)? = nil,
    saveState: (() -> String?)? = nil,
    parse: (Data) -> SpeedHistorySample?
) -> SpeedJSONLScanResult {
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
          let size = (attrs[.size] as? NSNumber)?.int64Value,
          let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 else {
        return SpeedJSONLScanResult()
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

    func makeCheckpoint(_ newOffset: Int64, complete: Bool, skippingLine: Bool = false,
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
        return IngestCheckpoint(
            source: checkpointSource,
            location: path,
            progress: "\(inode):\(safeOffset):\(Int64(mtime)):\(jsonlTailDigest(path, safeOffset))\(skipSuffix)\(stateSuffix)",
            parserVersion: parserVersion,
            complete: matched && complete && !stillSkipping && safeOffset >= size,
            updatedAt: now
        )
    }

    guard size > offset else {
        if !(reusedCheckpoint && savedMtimeMatches && previous?.complete == true) {
            let cp = makeCheckpoint(offset, complete: true)
            let ok = store.saveSpeedCommit([], checkpoint: cp)
            return SpeedJSONLScanResult(
                samplesWritten: 0,
                didReadFile: false,
                error: ok ? nil : "Failed to save speed backfill checkpoint"
            )
        }
        return SpeedJSONLScanResult()
    }

    guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else {
        return SpeedJSONLScanResult(error: "Unable to open \(path)")
    }
    defer { try? handle.close() }

    do {
        var samples: [SpeedHistorySample] = []
        var currentOffset = offset
        var readBytes: Int64 = 0
        var skippedBytes: Int64 = 0
        let readBudget = max(Int64(jsonlMaxChunkBytes), maxBytesPerPass)
        let skipBudget = max(Int64(jsonlSkipChunkBytes), maxSkipBudget)

        while currentOffset < size {
            if skippingOversizedLine {
                let remainingSkip = max(0, skipBudget - skippedBytes)
                guard remainingSkip > 0 else { break }
                let result = try skipOversizedJSONLLine(
                    handle: handle,
                    from: currentOffset,
                    fileSize: size,
                    maxBytes: remainingSkip
                )
                let advanced = result.offset - currentOffset
                guard advanced > 0 else { break }
                skippedBytes += advanced
                currentOffset = result.offset
                if result.foundNewline || currentOffset >= size {
                    skippingOversizedLine = false
                    if skippedBytes >= skipBudget { break }
                    continue
                }
                break
            }

            guard readBytes < readBudget else { break }
            try handle.seek(toOffset: UInt64(currentOffset))
            let remainingFile = size - currentOffset
            let limit = Int(min(remainingFile, Int64(jsonlMaxChunkBytes)))
            let data = try handle.read(upToCount: limit) ?? Data()
            guard !data.isEmpty else { break }

            var cursor = data.startIndex
            var consumed = 0
            while let newline = data[cursor...].firstIndex(of: 0x0A) {
                let line = Data(data[cursor..<newline])
                if let sample = parse(line) { samples.append(sample) }
                cursor = newline + 1
                consumed = data.distance(from: data.startIndex, to: cursor)
            }
            let reachedEnd = Int64(data.count) == size - currentOffset && data.count == limit
            if cursor < data.endIndex && reachedEnd {
                if let sample = parse(Data(data[cursor...])) { samples.append(sample) }
                consumed = data.distance(from: data.startIndex, to: data.endIndex)
            }
            if consumed > 0 {
                currentOffset += Int64(consumed)
                readBytes += Int64(consumed)
                if currentOffset >= size || readBytes >= readBudget {
                    break
                }
                continue
            }

            // No newline in a full 4 MiB chunk with more bytes remaining:
            // stream-skip the oversized single line without loading it into RAM.
            if data.count == jsonlMaxChunkBytes && currentOffset + Int64(data.count) < size {
                let chunkBytes = Int64(data.count)
                let remainingSkip = max(0, skipBudget - skippedBytes - chunkBytes)
                let result = try skipOversizedJSONLLine(
                    handle: handle,
                    from: currentOffset + chunkBytes,
                    fileSize: size,
                    maxBytes: remainingSkip
                )
                skippedBytes += result.offset - currentOffset
                currentOffset = result.offset
                if result.foundNewline || currentOffset >= size {
                    skippingOversizedLine = false
                    if skippedBytes >= skipBudget { break }
                    continue
                }
                skippingOversizedLine = true
                break
            }
            break
        }

        guard currentOffset > offset || !samples.isEmpty else {
            return SpeedJSONLScanResult(samplesWritten: 0, didReadFile: true, error: nil)
        }
        guard let after = try? FileManager.default.attributesOfItem(atPath: path),
              let afterSize = (after[.size] as? NSNumber)?.int64Value else {
            return SpeedJSONLScanResult(samplesWritten: 0, didReadFile: true, error: nil)
        }
        let afterInode = (after[.systemFileNumber] as? NSNumber)?.uint64Value ?? inode
        let rotated = afterInode != inode || afterSize < size
        let cp = makeCheckpoint(
            rotated ? 0 : currentOffset,
            complete: !rotated,
            skippingLine: !rotated && skippingOversizedLine,
            readInode: afterInode,
            includeState: !rotated
        )
        let committed = commitSpeedSamples(rotated ? [] : samples, checkpoint: cp, store: store)
        return SpeedJSONLScanResult(
            samplesWritten: committed.written,
            didReadFile: true,
            error: committed.ok ? nil : "Failed to commit speed backfill batch"
        )
    } catch {
        return SpeedJSONLScanResult(samplesWritten: 0, didReadFile: true, error: error.localizedDescription)
    }
}

func phaseForBatch(errorCount: Int, attempts: Int) -> CollectorPhase {
    if errorCount == 0 { return .ok }
    if attempts > 0 && errorCount == attempts { return .error }
    return .warning
}

// MARK: - Codex Speed Backfiller

final class CodexSpeedBackfiller: SpeedBackfillSource {
    let source: SourceMode = .codex
    static let checkpointSource = "codex:speed"

    private let home: String
    private let batchLimit: Int
    private let maxBytesPerPass: Int64
    private let maxSkipBudget: Int64
    private(set) var filesReadCount = 0

    init(home: String = CodexHome.path,
         batchLimit: Int = 50,
         maxBytesPerPass: Int64 = speedJSONLMaxBytesPerPass,
         maxSkipBudget: Int64 = jsonlMaxSkipBudget) {
        self.home = home
        self.batchLimit = max(1, batchLimit)
        self.maxBytesPerPass = maxBytesPerPass
        self.maxSkipBudget = maxSkipBudget
    }

    func backfill(store: HistoryStore, now: Date) -> SourceCollectReport {
        let roots = [
            (home as NSString).appendingPathComponent("sessions"),
            (home as NSString).appendingPathComponent("archived_sessions")
        ]
        let savedCheckpoints = store.checkpoints(source: Self.checkpointSource)
        var files: [(path: String, date: Date, needsScan: Bool, checkpoint: IngestCheckpoint?)] = []
        for root in roots {
            for path in jsonlFiles(in: root, prefix: "rollout-", suffix: ".jsonl") {
                guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                      let size = (attrs[.size] as? NSNumber)?.int64Value,
                      let date = attrs[.modificationDate] as? Date else { continue }
                let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
                let checkpoint = savedCheckpoints[path]
                let needsScan = jsonlNeedsScan(
                    checkpoint,
                    parserVersion: codexSpeedParserVersion,
                    inode: inode,
                    size: size,
                    mtime: date.timeIntervalSince1970
                )
                files.append((path, date, needsScan, checkpoint))
            }
        }
        guard !files.isEmpty else {
            return SourceCollectReport(speedBackfillPhase: .idle)
        }

        let pending = files
            .filter(\.needsScan)
            .sorted { lhs, rhs in
                if lhs.date != rhs.date { return lhs.date > rhs.date }
                return lhs.path < rhs.path
            }
        guard !pending.isEmpty else {
            return SourceCollectReport(speedBackfillPhase: .ok, speedSamplesWritten: 0)
        }

        let batch = Array(pending.prefix(batchLimit))
        var totalWritten = 0
        var errorCount = 0
        var firstError: String?
        for file in batch {
            let machine = RolloutLineMachine(
                sessionID: CodexHome.sessionID(fromRolloutPath: file.path) ?? "",
                startedMidFile: false
            )
            let result = scanSpeedJSONL(
                path: file.path,
                checkpointSource: Self.checkpointSource,
                store: store,
                parserVersion: codexSpeedParserVersion,
                now: now,
                existingCheckpoint: .some(file.checkpoint),
                maxBytesPerPass: maxBytesPerPass,
                maxSkipBudget: maxSkipBudget,
                restoreState: { machine.restoreState($0) },
                saveState: { machine.encodeState() },
                parse: { machine.ingestForSpeedHistory($0) }
            )
            if result.didReadFile { filesReadCount += 1 }
            totalWritten += result.samplesWritten
            if let error = result.error {
                errorCount += 1
                if firstError == nil { firstError = error }
            }
        }
        let detail = pending.count > batch.count
            ? "Backfilled \(batch.count) of \(pending.count) pending Codex rollouts"
            : nil
        return SourceCollectReport(
            speedBackfillPhase: phaseForBatch(errorCount: errorCount, attempts: batch.count),
            speedSamplesWritten: totalWritten,
            speedBackfillError: firstError,
            detail: detail
        )
    }
}

// MARK: - Claude Code Speed Backfiller

final class ClaudeSpeedBackfiller: SpeedBackfillSource {
    let source: SourceMode = .claude
    static let checkpointSource = "claude:speed"

    private let home: String
    private let batchLimit: Int
    private let maxBytesPerPass: Int64
    private let maxSkipBudget: Int64
    private(set) var filesReadCount = 0

    init(home: String = ClaudeReader.home,
         batchLimit: Int = 50,
         maxBytesPerPass: Int64 = speedJSONLMaxBytesPerPass,
         maxSkipBudget: Int64 = jsonlMaxSkipBudget) {
        self.home = home
        self.batchLimit = max(1, batchLimit)
        self.maxBytesPerPass = maxBytesPerPass
        self.maxSkipBudget = maxSkipBudget
    }

    private static func transcriptFiles(in root: String) -> [String] {
        guard let enumerator = FileManager.default.enumerator(atPath: root) else { return [] }
        var result: [String] = []
        while let relative = enumerator.nextObject() as? String {
            if relative == "subagents" || relative.hasSuffix("/subagents") {
                enumerator.skipDescendants()
                continue
            }
            guard relative.hasSuffix(".jsonl") && !relative.contains("/subagents/") else { continue }
            result.append((root as NSString).appendingPathComponent(relative))
        }
        return result
    }

    func backfill(store: HistoryStore, now: Date) -> SourceCollectReport {
        let root = (home as NSString).appendingPathComponent("projects")
        let savedCheckpoints = store.checkpoints(source: Self.checkpointSource)
        var files: [(path: String, date: Date, needsScan: Bool, checkpoint: IngestCheckpoint?)] = []
        for path in Self.transcriptFiles(in: root) {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                  let size = (attrs[.size] as? NSNumber)?.int64Value,
                  let date = attrs[.modificationDate] as? Date else { continue }
            let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
            let checkpoint = savedCheckpoints[path]
            let needsScan = jsonlNeedsScan(
                checkpoint,
                parserVersion: claudeSpeedParserVersion,
                inode: inode,
                size: size,
                mtime: date.timeIntervalSince1970
            )
            files.append((path, date, needsScan, checkpoint))
        }
        guard !files.isEmpty else {
            return SourceCollectReport(speedBackfillPhase: .idle)
        }

        let pending = files
            .filter(\.needsScan)
            .sorted { lhs, rhs in
                if lhs.date != rhs.date { return lhs.date > rhs.date }
                return lhs.path < rhs.path
            }
        guard !pending.isEmpty else {
            return SourceCollectReport(speedBackfillPhase: .ok, speedSamplesWritten: 0)
        }

        let batch = Array(pending.prefix(batchLimit))
        var totalWritten = 0
        var errorCount = 0
        var firstError: String?
        for file in batch {
            let state = ClaudeReader.SessionFileState(path: file.path, retainEntries: false)
            let result = scanSpeedJSONL(
                path: file.path,
                checkpointSource: Self.checkpointSource,
                store: store,
                parserVersion: claudeSpeedParserVersion,
                now: now,
                existingCheckpoint: .some(file.checkpoint),
                maxBytesPerPass: maxBytesPerPass,
                maxSkipBudget: maxSkipBudget,
                restoreState: { state.restoreBackfillState($0) },
                saveState: { state.encodeBackfillState() },
                parse: { state.ingestLineForSpeedHistory($0) }
            )
            if result.didReadFile { filesReadCount += 1 }
            totalWritten += result.samplesWritten
            if let error = result.error {
                errorCount += 1
                if firstError == nil { firstError = error }
            }
        }
        let detail = pending.count > batch.count
            ? "Backfilled \(batch.count) of \(pending.count) pending Claude transcripts"
            : nil
        return SourceCollectReport(
            speedBackfillPhase: phaseForBatch(errorCount: errorCount, attempts: batch.count),
            speedSamplesWritten: totalWritten,
            speedBackfillError: firstError,
            detail: detail
        )
    }
}

// MARK: - OpenCode Speed Backfiller

final class OpenCodeSpeedBackfiller: SpeedBackfillSource {
    let source: SourceMode = .opencode
    static let checkpointSource = "opencode:speed"

    private struct TableCursor {
        var fileKey: String
        var hasCursor: Bool
        var completedMs: Double
        var lastID: String
        var stableStamp: String
    }

    private let path: String
    private let batchLimit: Int
    private(set) var databaseReadCount = 0

    init(path: String = OpenCodeReader.dbPath, batchLimit: Int = 2000) {
        self.path = path
        self.batchLimit = max(1, batchLimit)
    }

    private static func fileIdentityKey(_ path: String) -> String? {
        guard let fileStamp = LocalFileStamp(path) else { return nil }
        return "\(fileStamp.device):\(fileStamp.inode)"
    }

    private static func decodeCursor(_ checkpoint: IngestCheckpoint?, currentFileKey: String) -> TableCursor {
        guard let checkpoint, checkpoint.parserVersion == opencodeSpeedParserVersion else {
            return TableCursor(fileKey: currentFileKey, hasCursor: false, completedMs: 0, lastID: "", stableStamp: "")
        }
        let parts = checkpoint.progress.split(separator: ";", maxSplits: 3, omittingEmptySubsequences: false)
        guard parts.count == 4 else {
            return TableCursor(fileKey: currentFileKey, hasCursor: false, completedMs: 0, lastID: "", stableStamp: "")
        }
        let savedFileKey = String(parts[0])
        guard savedFileKey == currentFileKey else {
            // Database file was replaced (new device/inode); rescan from the beginning.
            return TableCursor(fileKey: currentFileKey, hasCursor: false, completedMs: 0, lastID: "", stableStamp: "")
        }
        let completedText = String(parts[1])
        let stableStamp = String(parts[2])
        let lastID = String(parts[3])
        if completedText.isEmpty {
            return TableCursor(fileKey: currentFileKey, hasCursor: false, completedMs: 0, lastID: "", stableStamp: stableStamp)
        }
        guard let completedMs = Double(completedText), completedMs.isFinite else {
            return TableCursor(fileKey: currentFileKey, hasCursor: false, completedMs: 0, lastID: "", stableStamp: "")
        }
        return TableCursor(fileKey: currentFileKey, hasCursor: true, completedMs: completedMs, lastID: lastID, stableStamp: stableStamp)
    }

    private static func encodeCursor(_ cursor: TableCursor) -> String {
        let completedText: String
        if cursor.hasCursor && cursor.completedMs.isFinite {
            if cursor.completedMs.rounded(.towardZero) == cursor.completedMs &&
               cursor.completedMs >= Double(Int64.min) &&
               cursor.completedMs <= Double(Int64.max) {
                completedText = String(Int64(cursor.completedMs))
            } else {
                completedText = String(cursor.completedMs)
            }
        } else {
            completedText = ""
        }
        return "\(cursor.fileKey);\(completedText);\(cursor.stableStamp);\(cursor.lastID)"
    }

    private static func bindTimestamp(_ value: Double, to statement: OpaquePointer?, index: Int32) -> Bool {
        if value.rounded(.towardZero) == value &&
           value >= Double(Int64.min) &&
           value <= Double(Int64.max) {
            return sqlite3_bind_int64(statement, index, Int64(value)) == SQLITE_OK
        }
        return sqlite3_bind_double(statement, index, value) == SQLITE_OK
    }

    private enum TableBackfillOutcome {
        case missingTable
        case completed(written: Int, reachedEnd: Bool)
        case failed(String)
    }

    private func scanTable(
        db: OpaquePointer,
        v2: Bool,
        location: String,
        checkpoint: IngestCheckpoint?,
        currentFileKey: String,
        beforeStamp: SQLiteDatabaseStamp,
        store: HistoryStore,
        now: Date
    ) -> TableBackfillOutcome {
        let table = v2 ? "session_message" : "message"
        switch sqliteTablePresence(db, named: table) {
        case .missing:
            let afterStamp = SQLiteDatabaseStamp(path)
            let stableStamp = (afterStamp == beforeStamp) ? beforeStamp.fingerprint : ""
            let cp = IngestCheckpoint(
                source: Self.checkpointSource,
                location: location,
                progress: Self.encodeCursor(TableCursor(
                    fileKey: currentFileKey,
                    hasCursor: false,
                    completedMs: 0,
                    lastID: "",
                    stableStamp: stableStamp
                )),
                parserVersion: opencodeSpeedParserVersion,
                complete: !stableStamp.isEmpty,
                updatedAt: now
            )
            if checkpoint?.progress != cp.progress || checkpoint?.complete != cp.complete || checkpoint?.parserVersion != cp.parserVersion {
                _ = store.saveSpeedCommit([], checkpoint: cp)
            }
            return .missingTable
        case .error:
            return .failed("Failed to inspect OpenCode table \(table)")
        case .present:
            break
        }

        var cursor = Self.decodeCursor(checkpoint, currentFileKey: currentFileKey)
        if checkpoint?.parserVersion == opencodeSpeedParserVersion &&
           checkpoint?.complete == true &&
           !cursor.stableStamp.isEmpty &&
           beforeStamp.matches(savedFingerprint: cursor.stableStamp) {
            return .completed(written: 0, reachedEnd: true)
        }

        let role = v2 ? "type = 'assistant'" : "json_extract(data,'$.role') = 'assistant'"
        let completedExpr = OpenCodeReader.timestampSQL("completed")
        let cursorFilter = cursor.hasCursor
            ? "AND (\(completedExpr) > ?1 OR (\(completedExpr) = ?1 AND id > ?2))"
            : ""
        let sql = """
            SELECT id,
                   json_extract(data,'$.tokens.output'),
                   json_extract(data,'$.tokens.reasoning'),
                   json_extract(data,'$.tokens.input'),
                   coalesce(json_extract(data,'$.model.id'),json_extract(data,'$.modelID')),
                   \(OpenCodeReader.timestampSQL("created")),
                   \(completedExpr),
                   \(v2 ? OpenCodeReader.timestampSQL("firstToken") : "NULL"),
                   \(v2 ? OpenCodeReader.timestampSQL("streamed") : "NULL")
            FROM \(table)
            WHERE \(role)
              AND json_type(data,'$.time.completed') IN ('integer','real')
              \(cursorFilter)
            ORDER BY \(completedExpr) ASC, id ASC
            LIMIT \(batchLimit)
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            return .failed("Failed to query OpenCode table \(table)")
        }
        defer { sqlite3_finalize(statement) }

        if cursor.hasCursor {
            guard Self.bindTimestamp(cursor.completedMs, to: statement, index: 1) else {
                return .failed("Failed to bind OpenCode cursor timestamp")
            }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            let bindStatus = cursor.lastID.withCString { sqlite3_bind_text(statement, 2, $0, -1, transient) }
            guard bindStatus == SQLITE_OK else {
                return .failed("Failed to bind OpenCode cursor id")
            }
        }

        var decodedSamples: [OCSample] = []
        var rowCount = 0
        while true {
            let stepStatus = sqlite3_step(statement)
            if stepStatus == SQLITE_ROW {
                rowCount += 1
                if let rowCompleted = OpenCodeReader.optionalDouble(statement, 6),
                   let rowID = columnText(statement, 0) {
                    cursor.hasCursor = true
                    cursor.completedMs = rowCompleted
                    cursor.lastID = rowID
                }
                if let sample = OpenCodeReader.decodeSample(from: statement) {
                    decodedSamples.append(sample)
                }
            } else if stepStatus == SQLITE_DONE {
                break
            } else {
                return .failed("SQLite error reading OpenCode table \(table)")
            }
        }

        if !v2 && !decodedSamples.isEmpty {
            OpenCodeReader.applyV1FirstOutputTimes(&decodedSamples, db: db)
        }
        let historySamples = decodedSamples.compactMap(OpenCodeReader.historySample(from:))
        let reachedEnd = rowCount < batchLimit
        let afterStamp = SQLiteDatabaseStamp(path)
        let stableStamp = (reachedEnd && afterStamp == beforeStamp) ? beforeStamp.fingerprint : ""
        cursor.stableStamp = stableStamp

        let cp = IngestCheckpoint(
            source: Self.checkpointSource,
            location: location,
            progress: Self.encodeCursor(cursor),
            parserVersion: opencodeSpeedParserVersion,
            complete: reachedEnd && !stableStamp.isEmpty,
            updatedAt: now
        )
        if historySamples.isEmpty &&
           checkpoint?.progress == cp.progress &&
           checkpoint?.parserVersion == cp.parserVersion &&
           checkpoint?.complete == cp.complete {
            return .completed(written: 0, reachedEnd: reachedEnd)
        }
        let committed = commitSpeedSamples(historySamples, checkpoint: cp, store: store)
        guard committed.ok else {
            return .failed("Failed to commit OpenCode speed backfill batch for \(table)")
        }
        return .completed(written: committed.written, reachedEnd: reachedEnd)
    }

    func backfill(store: HistoryStore, now: Date) -> SourceCollectReport {
        guard FileManager.default.fileExists(atPath: path),
              let beforeStamp = SQLiteDatabaseStamp(path),
              let currentFileKey = Self.fileIdentityKey(path) else {
            return SourceCollectReport(speedBackfillPhase: .idle)
        }

        let v2Location = "\(path)#v2"
        let v1Location = "\(path)#v1"
        let savedCheckpoints = store.checkpoints(source: Self.checkpointSource)
        let v2CP = savedCheckpoints[v2Location]
        let v1CP = savedCheckpoints[v1Location]

        let v2Cursor = Self.decodeCursor(v2CP, currentFileKey: currentFileKey)
        let v1Cursor = Self.decodeCursor(v1CP, currentFileKey: currentFileKey)
        let v2UpToDate = v2CP?.parserVersion == opencodeSpeedParserVersion &&
            v2CP?.complete == true &&
            !v2Cursor.stableStamp.isEmpty &&
            beforeStamp.matches(savedFingerprint: v2Cursor.stableStamp)
        let v1UpToDate = v1CP?.parserVersion == opencodeSpeedParserVersion &&
            v1CP?.complete == true &&
            !v1Cursor.stableStamp.isEmpty &&
            beforeStamp.matches(savedFingerprint: v1Cursor.stableStamp)
        if v2UpToDate && v1UpToDate {
            return SourceCollectReport(speedBackfillPhase: .ok, speedSamplesWritten: 0)
        }

        guard let db = openReadOnly(path) else {
            return SourceCollectReport(
                speedBackfillPhase: .error,
                speedBackfillError: "Unable to open OpenCode database"
            )
        }
        databaseReadCount += 1
        defer { sqlite3_close_v2(db) }

        var totalWritten = 0
        var foundAnyTable = false

        // Always drain V2 (`session_message`) before scanning V1 (`message`) so
        // overlapping message IDs keep V2's `.stream` basis instead of V1 `.e2e`.
        let v2Outcome = scanTable(
            db: db,
            v2: true,
            location: v2Location,
            checkpoint: v2CP,
            currentFileKey: currentFileKey,
            beforeStamp: beforeStamp,
            store: store,
            now: now
        )
        switch v2Outcome {
        case .missingTable:
            break
        case .failed(let message):
            return SourceCollectReport(
                speedBackfillPhase: .error,
                speedSamplesWritten: totalWritten,
                speedBackfillError: message
            )
        case .completed(let written, let reachedEnd):
            foundAnyTable = true
            totalWritten += written
            if !reachedEnd {
                return SourceCollectReport(
                    speedBackfillPhase: .ok,
                    speedSamplesWritten: totalWritten,
                    detail: "Backfilled OpenCode V2 batch; more V2 rows pending before V1"
                )
            }
        }

        let v1Outcome = scanTable(
            db: db,
            v2: false,
            location: v1Location,
            checkpoint: v1CP,
            currentFileKey: currentFileKey,
            beforeStamp: beforeStamp,
            store: store,
            now: now
        )
        switch v1Outcome {
        case .missingTable:
            break
        case .failed(let message):
            return SourceCollectReport(
                speedBackfillPhase: foundAnyTable ? .warning : .error,
                speedSamplesWritten: totalWritten,
                speedBackfillError: message
            )
        case .completed(let written, let reachedEnd):
            foundAnyTable = true
            totalWritten += written
            if !reachedEnd {
                return SourceCollectReport(
                    speedBackfillPhase: .ok,
                    speedSamplesWritten: totalWritten,
                    detail: "Backfilled OpenCode V1 batch; more rows pending"
                )
            }
        }

        guard foundAnyTable else {
            return SourceCollectReport(
                speedBackfillPhase: .warning,
                detail: "No OpenCode message tables found"
            )
        }
        return SourceCollectReport(
            speedBackfillPhase: .ok,
            speedSamplesWritten: totalWritten
        )
    }
}

// MARK: - Antigravity Speed Backfiller

final class AntigravitySpeedBackfiller: SpeedBackfillSource {
    let source: SourceMode = .antigravity
    static let checkpointSource = "antigravity:speed"

    private let rootsProvider: () -> [String]
    private let batchLimit: Int
    private(set) var databaseReadCount = 0

    init(roots: (() -> [String])? = nil, batchLimit: Int = 60) {
        self.rootsProvider = roots ?? { AntigravityReader.defaultRoots() }
        self.batchLimit = max(1, batchLimit)
    }

    private static func fileIdentityKey(_ path: String) -> String? {
        guard let fileStamp = LocalFileStamp(path) else { return nil }
        return "\(fileStamp.device):\(fileStamp.inode)"
    }

    private static func decodeCheckpoint(_ checkpoint: IngestCheckpoint?, currentFileKey: String)
        -> (previousRowID: Int64, stableStamp: String) {
        guard let checkpoint, checkpoint.parserVersion == antigravitySpeedParserVersion else {
            return (-1, "")
        }
        let parts = checkpoint.progress.split(separator: ";", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3,
              String(parts[0]) == currentFileKey,
              let savedRowID = Int64(parts[1]) else {
            return (-1, "")
        }
        return (savedRowID, String(parts[2]))
    }

    func backfill(store: HistoryStore, now: Date) -> SourceCollectReport {
        let fm = FileManager.default
        let savedCheckpoints = store.checkpoints(source: Self.checkpointSource)

        var foundAnyRootArtifact = false
        var visitedPaths = Set<String>()
        var pending: [(path: String, id: String, stamp: SQLiteDatabaseStamp, fileKey: String, previousRowID: Int64, checkpoint: IngestCheckpoint?)] = []

        for root in rootsProvider() {
            let summaryPath = "\(root)/conversation_summaries.db"
            if fm.fileExists(atPath: summaryPath) {
                foundAnyRootArtifact = true
            }
            let conversationsDir = "\(root)/conversations"
            guard let entries = try? fm.contentsOfDirectory(atPath: conversationsDir) else { continue }
            for name in entries where name.hasSuffix(".db") {
                let id = String(name.dropLast(3))
                guard UUID(uuidString: id) != nil else { continue }
                let path = "\(conversationsDir)/\(name)"
                guard visitedPaths.insert(path).inserted,
                      let stamp = SQLiteDatabaseStamp(path),
                      let fileKey = Self.fileIdentityKey(path) else { continue }
                foundAnyRootArtifact = true

                let checkpoint = savedCheckpoints[path]
                let decoded = Self.decodeCheckpoint(checkpoint, currentFileKey: fileKey)
                if checkpoint?.parserVersion == antigravitySpeedParserVersion &&
                   checkpoint?.complete == true &&
                   !decoded.stableStamp.isEmpty &&
                   stamp.matches(savedFingerprint: decoded.stableStamp) {
                    continue
                }
                pending.append((path, id, stamp, fileKey, decoded.previousRowID, checkpoint))
            }
        }

        guard foundAnyRootArtifact else {
            return SourceCollectReport(speedBackfillPhase: .idle)
        }
        guard !pending.isEmpty else {
            return SourceCollectReport(speedBackfillPhase: .ok, speedSamplesWritten: 0)
        }

        pending.sort { lhs, rhs in
            if lhs.stamp.lastWrite != rhs.stamp.lastWrite {
                return lhs.stamp.lastWrite > rhs.stamp.lastWrite
            }
            return lhs.path < rhs.path
        }

        let batch = Array(pending.prefix(batchLimit))
        var totalWritten = 0
        var errorCount = 0
        var firstError: String?
        var commitBuffer: [(samples: [SpeedHistorySample], checkpoint: IngestCheckpoint)] = []
        commitBuffer.reserveCapacity(min(batch.count, 50))

        func flushBuffer() {
            guard !commitBuffer.isEmpty else { return }
            let result = store.saveSpeedBatches(commitBuffer)
            if result.committed {
                totalWritten += result.inserted
            } else {
                errorCount += commitBuffer.count
                if firstError == nil { firstError = "Failed to commit Antigravity speed batch" }
            }
            commitBuffer.removeAll(keepingCapacity: true)
        }

        for item in batch {
            guard let db = openReadOnly(item.path) else {
                errorCount += 1
                if firstError == nil { firstError = "Unable to open Antigravity conversation database \(item.id)" }
                continue
            }
            databaseReadCount += 1
            let conversation = AntigravityReader.readConversation(
                db: db,
                conversationID: item.id,
                stepsLimit: nil,
                genLimit: nil,
                afterGenRowID: item.previousRowID,
                allowMissingTables: true
            )
            sqlite3_close_v2(db)

            // Never advance checkpoint or cache a stable stamp on transient SQLite errors (e.g. SQLITE_BUSY).
            guard let conversation else {
                errorCount += 1
                if firstError == nil { firstError = "Transient SQLite error while reading Antigravity conversation \(item.id)" }
                continue
            }

            let samples = conversation.generations.compactMap { generation -> SpeedHistorySample? in
                guard !generation.pending, generation.sample.recordedCompletion != nil else { return nil }
                return AntigravityReader.historySample(from: generation.sample)
            }
            let afterStamp = SQLiteDatabaseStamp(item.path)
            let stableStamp = (afterStamp == item.stamp) ? item.stamp.fingerprint : ""
            let nextRowID = max(item.previousRowID, conversation.safeCheckpointRowID)
            let cp = IngestCheckpoint(
                source: Self.checkpointSource,
                location: item.path,
                progress: "\(item.fileKey);\(nextRowID);\(stableStamp)",
                parserVersion: antigravitySpeedParserVersion,
                complete: !stableStamp.isEmpty,
                updatedAt: now
            )
            if samples.isEmpty &&
               item.checkpoint?.progress == cp.progress &&
               item.checkpoint?.parserVersion == cp.parserVersion &&
               item.checkpoint?.complete == cp.complete {
                continue
            }
            commitBuffer.append((samples: samples, checkpoint: cp))
            if commitBuffer.count >= 50 {
                flushBuffer()
            }
        }
        flushBuffer()

        let detail = pending.count > batch.count
            ? "Backfilled \(batch.count) of \(pending.count) pending Antigravity conversations"
            : nil
        return SourceCollectReport(
            speedBackfillPhase: phaseForBatch(errorCount: errorCount, attempts: batch.count),
            speedSamplesWritten: totalWritten,
            speedBackfillError: firstError,
            detail: detail
        )
    }
}

// MARK: - Hermes Speed Backfiller

final class HermesSpeedBackfiller: SpeedBackfillSource {
    let source: SourceMode = .hermes
    static let checkpointSource = "hermes:speed"

    private let home: String
    private(set) var filesReadCount = 0

    init(home: String = HermesReader.home()) {
        self.home = home
    }

    private func combinedFingerprint() -> String? {
        let stamps = HermesReader.trackedFiles(home: home).map { LocalFileStamp($0.url.path) }
        guard stamps.contains(where: { $0 != nil }) else { return nil }
        return stamps.map { $0?.fingerprint ?? "-" }.joined(separator: "|")
    }

    func backfill(store: HistoryStore, now: Date) -> SourceCollectReport {
        guard let beforeFingerprint = combinedFingerprint() else {
            return SourceCollectReport(speedBackfillPhase: .idle)
        }
        let savedCheckpoints = store.checkpoints(source: Self.checkpointSource)
        if let cp = savedCheckpoints[home],
           cp.parserVersion == hermesSpeedParserVersion,
           cp.complete,
           cp.progress == beforeFingerprint {
            return SourceCollectReport(speedBackfillPhase: .ok, speedSamplesWritten: 0)
        }

        guard let parsed = HermesReader.readAllHistorySamples(home: home) else {
            return SourceCollectReport(
                speedBackfillPhase: .error,
                speedBackfillError: "Failed to read Hermes logs"
            )
        }
        filesReadCount += parsed.filesRead
        let afterFingerprint = combinedFingerprint()
        let stableFingerprint = (afterFingerprint == beforeFingerprint) ? beforeFingerprint : ""
        let cp = IngestCheckpoint(
            source: Self.checkpointSource,
            location: home,
            progress: stableFingerprint,
            parserVersion: hermesSpeedParserVersion,
            complete: !stableFingerprint.isEmpty,
            updatedAt: now
        )
        let committed = commitSpeedSamples(parsed.samples, checkpoint: cp, store: store)
        return committed.ok
            ? SourceCollectReport(speedBackfillPhase: .ok, speedSamplesWritten: committed.written)
            : SourceCollectReport(speedBackfillPhase: .error, speedBackfillError: "Failed to commit Hermes speed batch")
    }
}

// MARK: - Cursor Speed Backfiller

final class CursorSpeedBackfiller: SpeedBackfillSource {
    let source: SourceMode = .cursor
    static let checkpointSource = "cursor:speed"

    private let logPath: String
    private(set) var filesReadCount = 0

    init(logPath: String = CursorReader.logPath()) {
        self.logPath = logPath
    }

    private func combinedFingerprint() -> String? {
        let stamps = [LocalFileStamp(logPath + ".1"), LocalFileStamp(logPath)]
        guard stamps.contains(where: { $0 != nil }) else { return nil }
        return stamps.map { $0?.fingerprint ?? "-" }.joined(separator: "|")
    }

    func backfill(store: HistoryStore, now: Date) -> SourceCollectReport {
        guard let beforeFingerprint = combinedFingerprint() else {
            return SourceCollectReport(speedBackfillPhase: .idle)
        }
        let savedCheckpoints = store.checkpoints(source: Self.checkpointSource)
        if let cp = savedCheckpoints[logPath],
           cp.parserVersion == cursorSpeedParserVersion,
           cp.complete,
           cp.progress == beforeFingerprint {
            return SourceCollectReport(speedBackfillPhase: .ok, speedSamplesWritten: 0)
        }

        guard let parsed = CursorReader.readAllHistorySamples(logPath: logPath) else {
            return SourceCollectReport(
                speedBackfillPhase: .error,
                speedBackfillError: "Failed to read Cursor hook logs"
            )
        }
        filesReadCount += parsed.filesRead
        let afterFingerprint = combinedFingerprint()
        let stableFingerprint = (afterFingerprint == beforeFingerprint) ? beforeFingerprint : ""
        let cp = IngestCheckpoint(
            source: Self.checkpointSource,
            location: logPath,
            progress: stableFingerprint,
            parserVersion: cursorSpeedParserVersion,
            complete: !stableFingerprint.isEmpty,
            updatedAt: now
        )
        let committed = commitSpeedSamples(parsed.samples, checkpoint: cp, store: store)
        return committed.ok
            ? SourceCollectReport(speedBackfillPhase: .ok, speedSamplesWritten: committed.written)
            : SourceCollectReport(speedBackfillPhase: .error, speedBackfillError: "Failed to commit Cursor speed batch")
    }
}
