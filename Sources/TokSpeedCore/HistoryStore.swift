import Foundation
import SQLite3

private let historyTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// One measurement of a completed call. The sample ID is source-native whenever
/// the local log exposes one; otherwise it is a digest of the stable log fields.
struct SpeedHistorySample: Equatable {
    enum Basis: String {
        case stream = "stream"
        case e2e = "e2e"
        case turn = "turn"
        case streamEstimate = "stream-estimate"
        case hook = "hook-e2e"
        case log = "log-e2e"

        var label: String {
            switch self {
            case .stream, .streamEstimate: return L10n.text("Streaming")
            case .e2e, .hook, .log: return L10n.text("End to end")
            case .turn: return L10n.text("Whole turn")
            }
        }
    }

    let source: SourceMode
    let sampleID: String
    let completedAt: Date
    let output: Int64
    let duration: Double
    let speed: Double
    let basis: Basis
    let model: String
    let firstToken: Double?

    var isValid: Bool {
        !sampleID.isEmpty && output > 0 && duration.isFinite && duration > 0 &&
        speed.isFinite && speed > 0 && completedAt.timeIntervalSinceReferenceDate.isFinite
    }

    init(source: SourceMode, sampleID: String, completedAt: Date, output: Int64,
         duration: Double, speed: Double, basis: Basis, model: String, firstToken: Double? = nil) {
        self.source = source
        self.sampleID = sampleID
        self.completedAt = completedAt
        self.output = output
        self.duration = duration
        self.speed = speed
        self.basis = basis
        self.model = model
        self.firstToken = firstToken
    }

    init?(source: SourceMode, sampleID: String, sample: Sample, basis: Basis,
          duration: Double, speed: Double) {
        self.init(source: source, sampleID: sampleID, completedAt: sample.completedAt,
                  output: sample.output, duration: duration, speed: speed, basis: basis,
                  model: sample.model, firstToken: sample.ttft)
        guard isValid else { return nil }
    }
}

struct SpeedHistoryQuery {
    var sources: Set<SourceMode>?
    var from: Date?
    /// Exclusive upper bound.
    var to: Date?
    var model: String?
    var basis: Set<SpeedHistorySample.Basis>?
}

struct SpeedHistoryStats {
    let samples: [SpeedHistorySample]

    var count: Int { samples.count }

    private func percentile(_ fraction: Double) -> Double? {
        let values = samples.map(\.speed).sorted()
        guard !values.isEmpty else { return nil }
        let index = min(values.count - 1, max(0, Int((fraction * Double(values.count)).rounded(.up)) - 1))
        return values[index]
    }

    var median: Double? { percentile(0.5) }
    var p90: Double? { percentile(0.9) }

    var medianFirstToken: Double? {
        let values = samples.compactMap(\.firstToken).filter { $0.isFinite && $0 >= 0 }.sorted()
        guard !values.isEmpty else { return nil }
        let middle = values.count / 2
        return values.count.isMultiple(of: 2) ? (values[middle - 1] + values[middle]) / 2 : values[middle]
    }

    var byBasis: [SpeedHistorySample.Basis: Int] {
        Dictionary(grouping: samples, by: \.basis).mapValues(\.count)
    }

    /// Daily mean speed, keyed by the start of the day in the local calendar.
    var byDay: [(day: Date, average: Double, count: Int)] {
        let calendar = Calendar.current
        let grouped = Dictionary(grouping: samples) { calendar.startOfDay(for: $0.completedAt) }
        return grouped.keys.sorted().map { day in
            let calls = grouped[day]!
            return (day, calls.map(\.speed).reduce(0, +) / Double(calls.count), calls.count)
        }
    }
}

struct IngestCheckpoint: Equatable {
    let source: String
    let location: String
    let progress: String
    let parserVersion: String
    let complete: Bool
    let updatedAt: Date
}

/// The only TokSpeed history database. All tool logs remain read-only; WAL and
/// SHM files belong to this database and are managed by SQLite.
final class HistoryStore {
    static func defaultPath(home: String = NSHomeDirectory()) -> String {
        (home as NSString).appendingPathComponent("Library/Application Support/TokSpeed/history.sqlite")
    }

    let path: String
    private let lock = NSLock()

    init(path: String = HistoryStore.defaultPath()) {
        self.path = path
        createSchema()
    }

    private func open() -> OpaquePointer? {
        let directory = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        var db: OpaquePointer?
        guard sqlite3_open(path, &db) == SQLITE_OK else {
            if let db { sqlite3_close_v2(db) }
            return nil
        }
        sqlite3_busy_timeout(db, 2000)
        return db
    }

    private func exec(_ sql: String, on db: OpaquePointer) -> Bool {
        sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
    }

    private func createSchema() {
        guard let db = open() else { return }
        defer { sqlite3_close_v2(db) }
        let schema = """
            PRAGMA journal_mode=WAL;
            PRAGMA synchronous=NORMAL;
            CREATE TABLE IF NOT EXISTS speed_samples (
                source TEXT NOT NULL,
                sample_id TEXT NOT NULL,
                completed_at REAL NOT NULL,
                output_tokens INTEGER NOT NULL,
                duration_seconds REAL NOT NULL,
                tokens_per_second REAL NOT NULL,
                basis TEXT NOT NULL,
                model TEXT NOT NULL,
                first_token_seconds REAL,
                PRIMARY KEY (source, sample_id)
            );
            CREATE INDEX IF NOT EXISTS speed_samples_by_time ON speed_samples(completed_at);
            CREATE INDEX IF NOT EXISTS speed_samples_by_source ON speed_samples(source, completed_at);
            CREATE TABLE IF NOT EXISTS usage_buckets (
                source TEXT NOT NULL,
                scope TEXT NOT NULL,
                model TEXT NOT NULL,
                bucket_kind TEXT NOT NULL,
                bucket_start REAL NOT NULL,
                input_tokens INTEGER NOT NULL DEFAULT 0,
                input_reported INTEGER NOT NULL DEFAULT 1,
                cached_input_tokens INTEGER,
                output_tokens INTEGER NOT NULL DEFAULT 0,
                reasoning_tokens INTEGER NOT NULL DEFAULT 0,
                total_tokens INTEGER NOT NULL DEFAULT 0,
                complete INTEGER NOT NULL DEFAULT 1,
                quality INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (source, scope, model, bucket_kind, bucket_start)
            );
            CREATE INDEX IF NOT EXISTS usage_buckets_by_time ON usage_buckets(bucket_start);
            CREATE TABLE IF NOT EXISTS ingest_checkpoints (
                source TEXT NOT NULL,
                location TEXT NOT NULL,
                progress TEXT NOT NULL,
                parser_version TEXT NOT NULL,
                complete INTEGER NOT NULL DEFAULT 1,
                updated_at REAL NOT NULL,
                PRIMARY KEY (source, location)
            );
            """
        _ = exec(schema, on: db)
        // Databases created before input presence was tracked get the safe
        // default: existing values are treated as reported.
        var hasInputReported = false
        var columns: OpaquePointer?
        if sqlite3_prepare_v2(db, "PRAGMA table_info(usage_buckets)", -1, &columns, nil) == SQLITE_OK {
            while sqlite3_step(columns) == SQLITE_ROW {
                if let name = sqlite3_column_text(columns, 1),
                   String(cString: name) == "input_reported" { hasInputReported = true }
            }
        }
        sqlite3_finalize(columns)
        if !hasInputReported {
            _ = exec("ALTER TABLE usage_buckets ADD COLUMN input_reported INTEGER NOT NULL DEFAULT 1", on: db)
        }
        var hasQuality = false
        var qualityColumns: OpaquePointer?
        if sqlite3_prepare_v2(db, "PRAGMA table_info(usage_buckets)", -1, &qualityColumns, nil) == SQLITE_OK {
            while sqlite3_step(qualityColumns) == SQLITE_ROW {
                if let name = sqlite3_column_text(qualityColumns, 1),
                   String(cString: name) == "quality" { hasQuality = true }
            }
        }
        sqlite3_finalize(qualityColumns)
        if !hasQuality {
            _ = exec("ALTER TABLE usage_buckets ADD COLUMN quality INTEGER NOT NULL DEFAULT 0", on: db)
        }
    }

    /// Runs the supplied statements in one transaction, so data and its
    /// checkpoint can never diverge after an interrupted scan.
    func commit(_ statements: [(OpaquePointer) -> Bool]) -> Bool {
        guard !statements.isEmpty else { return true }
        lock.lock()
        defer { lock.unlock() }
        guard let db = open() else { return false }
        defer { sqlite3_close_v2(db) }
        guard exec("BEGIN IMMEDIATE", on: db) else { return false }
        for statement in statements where !statement(db) {
            _ = exec("ROLLBACK", on: db)
            return false
        }
        guard exec("COMMIT", on: db) else {
            _ = exec("ROLLBACK", on: db)
            return false
        }
        return true
    }

    /// Inserts previously unseen completed samples. Re-reading a log is safe:
    /// the source and its stable sample ID form the primary key.
    @discardableResult
    func saveSpeedSamples(_ samples: [SpeedHistorySample]) -> Int {
        let valid = samples.filter(\.isValid)
        guard !valid.isEmpty else { return 0 }
        var inserted = 0
        let sql = """
            INSERT OR IGNORE INTO speed_samples
                (source, sample_id, completed_at, output_tokens, duration_seconds,
                 tokens_per_second, basis, model, first_token_seconds)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """
        let saved = commit([{ db in
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return false }
            defer { sqlite3_finalize(statement) }
            for sample in valid {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
                let values: [Bind] = [
                    .text(sample.source.rawValue), .text(sample.sampleID),
                    .real(sample.completedAt.timeIntervalSince1970),
                    .integer(sample.output), .real(sample.duration), .real(sample.speed),
                    .text(sample.basis.rawValue), .text(sample.model),
                    .optionalReal(sample.firstToken)
                ]
                guard self.bind(values, to: statement) && sqlite3_step(statement) == SQLITE_DONE else { return false }
                inserted += Int(sqlite3_changes(db))
            }
            return true
        }])
        return saved ? inserted : 0
    }

    func speedSamples(query: SpeedHistoryQuery = .init()) -> [SpeedHistorySample] {
        guard let db = open() else { return [] }
        defer { sqlite3_close_v2(db) }
        var conditions: [String] = []
        var bindings: [Bind] = []
        if let sources = query.sources, !sources.isEmpty {
            conditions.append("source IN (\(sources.map { _ in "?" }.joined(separator: ",")))")
            bindings += sources.sorted { $0.rawValue < $1.rawValue }.map { Bind.text($0.rawValue) }
        }
        if let from = query.from {
            conditions.append("completed_at >= ?")
            bindings.append(.real(from.timeIntervalSince1970))
        }
        if let to = query.to {
            conditions.append("completed_at < ?")
            bindings.append(.real(to.timeIntervalSince1970))
        }
        if let model = query.model, !model.isEmpty {
            conditions.append("model = ?")
            bindings.append(.text(model))
        }
        if let basis = query.basis, !basis.isEmpty {
            conditions.append("basis IN (\(basis.map { _ in "?" }.joined(separator: ",")))")
            bindings += basis.map(\.rawValue).sorted().map { Bind.text($0) }
        }
        let whereClause = conditions.isEmpty ? "" : " WHERE " + conditions.joined(separator: " AND ")
        let sql = """
            SELECT source, sample_id, completed_at, output_tokens, duration_seconds,
                   tokens_per_second, basis, model, first_token_seconds
            FROM speed_samples\(whereClause) ORDER BY completed_at ASC
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }
        guard bind(bindings, to: statement) else { return [] }
        var result: [SpeedHistorySample] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let source = text(statement, 0).flatMap({ SourceMode(rawValue: $0) }),
                  let id = text(statement, 1),
                  let basis = text(statement, 6).flatMap({ SpeedHistorySample.Basis(rawValue: $0) }) else { continue }
            let first = sqlite3_column_type(statement, 8) == SQLITE_NULL ? nil : sqlite3_column_double(statement, 8)
            let sample = SpeedHistorySample(
                source: source, sampleID: id,
                completedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 2)),
                output: sqlite3_column_int64(statement, 3),
                duration: sqlite3_column_double(statement, 4),
                speed: sqlite3_column_double(statement, 5),
                basis: basis, model: text(statement, 7) ?? "", firstToken: first)
            if sample.isValid { result.append(sample) }
        }
        return result
    }

    func speedStats(query: SpeedHistoryQuery = .init()) -> SpeedHistoryStats {
        SpeedHistoryStats(samples: speedSamples(query: query))
    }

    func allSpeedSampleKeys() -> Set<String> {
        guard let db = open() else { return [] }
        defer { sqlite3_close_v2(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT source, sample_id FROM speed_samples", -1, &statement, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }
        var keys: Set<String> = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let source = text(statement, 0), let id = text(statement, 1) else { continue }
            keys.insert(source + ":" + id)
        }
        return keys
    }

    func distinctModels(sources: Set<SourceMode>? = nil) -> [String] {
        guard let db = open() else { return [] }
        defer { sqlite3_close_v2(db) }
        var sql = "SELECT DISTINCT model FROM speed_samples"
        var bindings: [Bind] = []
        if let sources, !sources.isEmpty {
            sql += " WHERE source IN (\(sources.map { _ in "?" }.joined(separator: ",")))"
            bindings += sources.sorted { $0.rawValue < $1.rawValue }.map { Bind.text($0.rawValue) }
        }
        sql += " ORDER BY model"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }
        guard bind(bindings, to: statement) else { return [] }
        var result: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let model = text(statement, 0), !model.isEmpty { result.append(model) }
        }
        return result
    }

    /// Writes parsed usage and its checkpoint together: an interrupted scan
    /// can never advance past data that failed to commit.
    @discardableResult
    func saveUsage(_ buckets: [UsageBucket], checkpoint: IngestCheckpoint? = nil) -> Int {
        let written = UsageWriteCount()
        var statements = usageStatements(buckets, written: written)
        if let checkpoint { statements.append(saveCheckpointStatement(checkpoint)) }
        return commit(statements) ? written.value : 0
    }

    /// Same atomic write, with an explicit success result for collector loops.
    func saveUsageCommit(_ buckets: [UsageBucket], checkpoint: IngestCheckpoint) -> Bool {
        var statements = usageStatements(buckets, written: UsageWriteCount())
        statements.append(saveCheckpointStatement(checkpoint))
        return commit(statements)
    }

    private final class UsageWriteCount { var value = 0 }

    /// Earlier versions encoded Claude scopes with an embedded NUL byte
    /// (`call:<messageID>\0<requestID>`), which SQLite truncated to
    /// `call:<messageID>` (or `call:` when messageID was empty). When writing
    /// the length-prefixed format `call:<byteLen>:<messageID>:<requestID>`,
    /// identify the corresponding legacy truncated key so upgrades never
    /// double-count rescanned or continued streaming calls.
    private static func legacyTruncatedClaudeScope(for scope: String) -> (scope: String, matchBySlot: Bool)? {
        guard scope.hasPrefix("call:") else { return nil }
        let afterPrefix = scope.dropFirst(5)
        guard let colon = afterPrefix.firstIndex(of: ":") else { return nil }
        let lengthText = afterPrefix[..<colon]
        guard !lengthText.isEmpty, lengthText.allSatisfy(\.isASCII),
              let byteCount = Int(lengthText), byteCount >= 0 else { return nil }
        let remainder = afterPrefix[afterPrefix.index(after: colon)...].utf8
        guard remainder.count > byteCount else { return nil }
        let messageEnd = remainder.index(remainder.startIndex, offsetBy: byteCount)
        guard remainder[messageEnd] == 0x3A else { return nil }
        let messageID = String(decoding: remainder[..<messageEnd], as: UTF8.self)
        return ("call:" + messageID, messageID.isEmpty)
    }

    private func usageStatements(_ buckets: [UsageBucket], written: UsageWriteCount) -> [(OpaquePointer) -> Bool] {
        let valid = buckets.filter(\.isValid)
        guard !valid.isEmpty else { return [] }
        let columns = """
            (source, scope, model, bucket_kind, bucket_start, input_tokens,
             input_reported, cached_input_tokens, output_tokens, reasoning_tokens,
             total_tokens, complete, quality)
            """
        // One stable key names one call. A copy with a lower completeness rank
        // never displaces a richer record, which keeps a zeroed transcript copy
        // or a partial streaming line from replacing the complete entry.
        let upsertSQL = """
            INSERT INTO usage_buckets \(columns) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(source, scope, model, bucket_kind, bucket_start) DO UPDATE SET
                input_tokens=excluded.input_tokens,
                input_reported=excluded.input_reported,
                cached_input_tokens=excluded.cached_input_tokens,
                output_tokens=excluded.output_tokens,
                reasoning_tokens=excluded.reasoning_tokens,
                total_tokens=excluded.total_tokens,
                complete=excluded.complete,
                quality=excluded.quality
            WHERE excluded.quality > usage_buckets.quality
            """
        let deleteLegacyByIDSQL = """
            DELETE FROM usage_buckets
            WHERE source = 'claude' AND scope = ? AND bucket_kind = ?
            """
        let deleteLegacyBySlotSQL = """
            DELETE FROM usage_buckets
            WHERE source = 'claude' AND scope = ? AND model = ? AND bucket_kind = ? AND bucket_start = ?
            """
        let hasClaude = valid.contains { $0.source == .claude }
        let statements: [(OpaquePointer) -> Bool] = [{ db in
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, upsertSQL, -1, &statement, nil) == SQLITE_OK else { return false }
            defer { sqlite3_finalize(statement) }
            var deleteByIDStatement: OpaquePointer?
            var deleteBySlotStatement: OpaquePointer?
            defer {
                if let deleteByIDStatement { sqlite3_finalize(deleteByIDStatement) }
                if let deleteBySlotStatement { sqlite3_finalize(deleteBySlotStatement) }
            }
            if hasClaude {
                guard sqlite3_prepare_v2(db, deleteLegacyByIDSQL, -1, &deleteByIDStatement, nil) == SQLITE_OK,
                      sqlite3_prepare_v2(db, deleteLegacyBySlotSQL, -1, &deleteBySlotStatement, nil) == SQLITE_OK else {
                    return false
                }
            }
            for bucket in valid {
                if bucket.source == .claude, let legacy = Self.legacyTruncatedClaudeScope(for: bucket.scope) {
                    if legacy.matchBySlot {
                        sqlite3_reset(deleteBySlotStatement)
                        sqlite3_clear_bindings(deleteBySlotStatement)
                        let deleteValues: [Bind] = [
                            .text(legacy.scope),
                            .text(bucket.model),
                            .text(bucket.kind.rawValue),
                            .real(bucket.start.timeIntervalSince1970)
                        ]
                        guard self.bind(deleteValues, to: deleteBySlotStatement) &&
                                sqlite3_step(deleteBySlotStatement) == SQLITE_DONE else { return false }
                    } else {
                        sqlite3_reset(deleteByIDStatement)
                        sqlite3_clear_bindings(deleteByIDStatement)
                        let deleteValues: [Bind] = [
                            .text(legacy.scope),
                            .text(bucket.kind.rawValue)
                        ]
                        guard self.bind(deleteValues, to: deleteByIDStatement) &&
                                sqlite3_step(deleteByIDStatement) == SQLITE_DONE else { return false }
                    }
                }
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
                let values: [Bind] = [
                    .text(bucket.source.rawValue), .text(bucket.scope), .text(bucket.model),
                    .text(bucket.kind.rawValue), .real(bucket.start.timeIntervalSince1970),
                    .integer(bucket.input), .integer(bucket.inputReported ? 1 : 0),
                    .optionalInteger(bucket.cachedInput), .integer(bucket.output),
                    .integer(bucket.reasoning), .integer(bucket.total ?? 0),
                    .integer(bucket.complete ? 1 : 0), .integer(bucket.quality)
                ]
                guard self.bind(values, to: statement) && sqlite3_step(statement) == SQLITE_DONE else { return false }
                written.value += Int(sqlite3_changes(db))
            }
            return true
        }]
        return statements
    }

    func usageBuckets(query: UsageQuery = .init()) -> [UsageBucket] {
        guard let db = open() else { return [] }
        defer { sqlite3_close_v2(db) }
        var conditions: [String] = []
        var bindings: [Bind] = []
        if let sources = query.sources, !sources.isEmpty {
            conditions.append("source IN (\(sources.map { _ in "?" }.joined(separator: ",")))")
            bindings += sources.sorted { $0.rawValue < $1.rawValue }.map { Bind.text($0.rawValue) }
        }
        if let from = query.from {
            conditions.append("bucket_start >= ?")
            bindings.append(.real(from.timeIntervalSince1970))
        }
        if let to = query.to {
            conditions.append("bucket_start < ?")
            bindings.append(.real(to.timeIntervalSince1970))
        }
        if let model = query.model, !model.isEmpty {
            conditions.append("model = ?")
            bindings.append(.text(model))
        }
        let whereClause = conditions.isEmpty ? "" : " WHERE " + conditions.joined(separator: " AND ")
        let sql = """
            SELECT source, scope, model, bucket_kind, bucket_start, input_tokens,
                   input_reported, cached_input_tokens, output_tokens, reasoning_tokens,
                   total_tokens, complete
            FROM usage_buckets\(whereClause) ORDER BY bucket_start ASC
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }
        guard bind(bindings, to: statement) else { return [] }
        var result: [UsageBucket] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let source = text(statement, 0).flatMap({ SourceMode(rawValue: $0) }),
                  let scope = text(statement, 1),
                  let kind = text(statement, 3).flatMap({ UsageBucket.Kind(rawValue: $0) }) else { continue }
            func optionalInt(_ column: Int32) -> Int64? {
                sqlite3_column_type(statement, column) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, column)
            }
            let bucket = UsageBucket(
                source: source, scope: scope, model: text(statement, 2) ?? "",
                kind: kind, start: Date(timeIntervalSince1970: sqlite3_column_double(statement, 4)),
                input: sqlite3_column_int64(statement, 5),
                inputReported: sqlite3_column_int(statement, 6) != 0,
                cachedInput: optionalInt(7), output: sqlite3_column_int64(statement, 8),
                reasoning: sqlite3_column_int64(statement, 9),
                total: optionalInt(10).flatMap { $0 > 0 ? $0 : nil },
                complete: sqlite3_column_int(statement, 11) != 0)
            if bucket.isValid { result.append(bucket) }
        }
        return result
    }

    func usageStats(query: UsageQuery = .init()) -> UsageStats {
        UsageStats(buckets: usageBuckets(query: query))
    }

    func distinctUsageModels(sources: Set<SourceMode>? = nil) -> [String] {
        guard let db = open() else { return [] }
        defer { sqlite3_close_v2(db) }
        var sql = "SELECT DISTINCT model FROM usage_buckets"
        var bindings: [Bind] = []
        if let sources, !sources.isEmpty {
            sql += " WHERE source IN (\(sources.map { _ in "?" }.joined(separator: ",")))"
            bindings += sources.sorted { $0.rawValue < $1.rawValue }.map { Bind.text($0.rawValue) }
        }
        sql += " ORDER BY model"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }
        guard bind(bindings, to: statement) else { return [] }
        var result: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let model = text(statement, 0), !model.isEmpty { result.append(model) }
        }
        return result
    }

    func checkpoint(source: String, location: String) -> IngestCheckpoint? {
        guard let db = open() else { return nil }
        defer { sqlite3_close_v2(db) }
        var statement: OpaquePointer?
        let sql = """
            SELECT progress, parser_version, complete, updated_at FROM ingest_checkpoints
            WHERE source = ? AND location = ?
            """
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        guard bind([.text(source), .text(location)], to: statement), sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return IngestCheckpoint(source: source, location: location,
            progress: text(statement, 0) ?? "", parserVersion: text(statement, 1) ?? "",
            complete: sqlite3_column_int(statement, 2) != 0,
            updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 3)))
    }

    /// Intended to be passed to `commit(_:)` together with the parsed data.
    func saveCheckpointStatement(_ checkpoint: IngestCheckpoint) -> (OpaquePointer) -> Bool {
        { db in
            var statement: OpaquePointer?
            let sql = """
                INSERT OR REPLACE INTO ingest_checkpoints
                    (source, location, progress, parser_version, complete, updated_at)
                VALUES (?, ?, ?, ?, ?, ?)
                """
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return false }
            defer { sqlite3_finalize(statement) }
            let values: [Bind] = [.text(checkpoint.source), .text(checkpoint.location),
                .text(checkpoint.progress), .text(checkpoint.parserVersion),
                .integer(checkpoint.complete ? 1 : 0), .real(checkpoint.updatedAt.timeIntervalSince1970)]
            return self.bind(values, to: statement) && sqlite3_step(statement) == SQLITE_DONE
        }
    }

    static func digest(_ value: String) -> String {
        HermesReader.digest(value)
    }

    private enum Bind {
        case text(String)
        case integer(Int64)
        case optionalInteger(Int64?)
        case real(Double)
        case optionalReal(Double?)
    }

    private func bind(_ values: [Bind], to statement: OpaquePointer?) -> Bool {
        for (index, value) in values.enumerated() {
            let position = Int32(index + 1)
            let status: Int32
            switch value {
            case .text(let text):
                var copy = text
                status = copy.withUTF8 { buffer in
                    guard buffer.count <= Int(Int32.max) else { return SQLITE_TOOBIG }
                    guard let base = buffer.baseAddress else {
                        return "".withCString { sqlite3_bind_text(statement, position, $0, 0, historyTransient) }
                    }
                    return base.withMemoryRebound(to: CChar.self, capacity: buffer.count) { pointer in
                        sqlite3_bind_text(statement, position, pointer, Int32(buffer.count), historyTransient)
                    }
                }
            case .integer(let number): status = sqlite3_bind_int64(statement, position, number)
            case .optionalInteger(let number):
                status = number.map { sqlite3_bind_int64(statement, position, $0) } ?? sqlite3_bind_null(statement, position)
            case .real(let number): status = sqlite3_bind_double(statement, position, number)
            case .optionalReal(let number):
                status = number.map { sqlite3_bind_double(statement, position, $0) } ?? sqlite3_bind_null(statement, position)
            }
            if status != SQLITE_OK { return false }
        }
        return true
    }

    private func text(_ statement: OpaquePointer?, _ column: Int32) -> String? {
        guard let pointer = sqlite3_column_text(statement, column) else { return nil }
        let count = Int(sqlite3_column_bytes(statement, column))
        guard count > 0 else { return "" }
        return String(decoding: UnsafeBufferPointer(start: pointer, count: count), as: UTF8.self)
    }
}
