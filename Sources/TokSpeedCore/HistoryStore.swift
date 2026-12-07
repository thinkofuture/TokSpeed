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

enum SpeedBasisGroup: String, CaseIterable, Hashable {
    case streaming
    case endToEnd
    case wholeTurn

    var label: String {
        switch self {
        case .streaming: return L10n.text("Streaming")
        case .endToEnd: return L10n.text("End to end")
        case .wholeTurn: return L10n.text("Whole turn")
        }
    }

    var bases: Set<SpeedHistorySample.Basis> {
        switch self {
        case .streaming: return [.stream, .streamEstimate]
        case .endToEnd: return [.e2e, .hook, .log]
        case .wholeTurn: return [.turn]
        }
    }
}

extension SpeedHistorySample.Basis {
    var group: SpeedBasisGroup {
        switch self {
        case .stream, .streamEstimate: return .streaming
        case .e2e, .hook, .log: return .endToEnd
        case .turn: return .wholeTurn
        }
    }
}

struct SpeedHistoryQuery: Equatable {
    var sources: Set<SourceMode>?
    var from: Date?
    /// Exclusive upper bound.
    var to: Date?
    var model: String?
    var basis: Set<SpeedHistorySample.Basis>?
}

struct SpeedBasisSummary: Equatable {
    let group: SpeedBasisGroup
    let count: Int
    let mean: Double
    let median: Double
    let p90: Double
    let medianFirstToken: Double?
    let firstTokenCount: Int
}

struct SpeedHistorySummary: Equatable {
    static let empty = SpeedHistorySummary(
        count: 0,
        mean: nil,
        median: nil,
        p90: nil,
        medianFirstToken: nil,
        firstTokenCount: 0,
        byBasis: [:],
        byBasisGroup: [:]
    )

    let count: Int
    let mean: Double?
    let median: Double?
    let p90: Double?
    let medianFirstToken: Double?
    let firstTokenCount: Int
    let byBasis: [SpeedHistorySample.Basis: Int]
    let byBasisGroup: [SpeedBasisGroup: SpeedBasisSummary]
}

struct SpeedDailyPoint: Equatable {
    let day: Date
    let dayKey: String
    let basisGroup: SpeedBasisGroup
    let count: Int
    let mean: Double
    let median: Double
    let p90: Double
}

struct SpeedComparisonRow: Equatable {
    let source: SourceMode
    let model: String
    let basisGroup: SpeedBasisGroup
    let count: Int
    let mean: Double
    let median: Double
    let p90: Double
    let medianFirstToken: Double?
    let firstTokenCount: Int
}

enum SpeedComparisonSortColumn: String, CaseIterable, Equatable {
    case source
    case model
    case basisGroup
    case count
    case mean
    case median
    case p90
    case firstToken
}

struct SpeedComparisonSort: Equatable {
    var column: SpeedComparisonSortColumn = .median
    var direction: SortDirection = .descending
}

enum SpeedSortColumn: String, CaseIterable, Equatable {
    case time
    case source
    case model
    case output
    case duration
    case speed
    case basis
    case firstToken
}

struct SpeedSort: Equatable {
    var column: SpeedSortColumn = .time
    var direction: SortDirection = .descending
}

struct TodayUsageTotal: Equatable {
    static let empty = TodayUsageTotal(
        dayStart: .distantPast,
        total: 0,
        input: nil,
        cachedInput: nil,
        output: 0,
        reasoning: 0,
        count: 0
    )

    let dayStart: Date
    let total: Int64
    let input: Int64?
    let cachedInput: Int64?
    let output: Int64
    let reasoning: Int64
    let count: Int
}

struct AvailableSources: Equatable {
    static let empty = AvailableSources(speed: [], usage: [])

    let speed: Set<SourceMode>
    let usage: Set<SourceMode>

    var all: Set<SourceMode> { speed.union(usage) }
}

struct DatabaseStats: Equatable {
    let path: String
    let mainFileBytes: Int64
    let walFileBytes: Int64
    let shmFileBytes: Int64
    let speedSampleCount: Int
    let usageBucketCount: Int
    let checkpointCount: Int
    let earliestSpeedAt: Date?
    let latestSpeedAt: Date?
    let earliestUsageAt: Date?
    let latestUsageAt: Date?

    var totalBytes: Int64 {
        clampedAdd(clampedAdd(mainFileBytes, walFileBytes), shmFileBytes)
    }
}

struct SourceCheckpointSummary: Equatable {
    let source: String
    let totalCount: Int
    let completeCount: Int
    let incompleteCount: Int
    let latestUpdatedAt: Date?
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
    let readQueue = DispatchQueue(label: "io.github.thinkofuture.tokspeed.history-read", qos: .userInitiated)
    private let writeLock = NSLock()
    private let readLock = NSLock()
    private let openCountLock = NSLock()
    private var writeDB: OpaquePointer?
    private var readDB: OpaquePointer?
    private var _connectionOpenCount = 0
    private var _commitCount = 0

    /// Total number of underlying SQLite connections opened by this store instance.
    /// Exposed internally so tests can assert persistent connection reuse.
    var connectionOpenCount: Int {
        openCountLock.lock()
        defer { openCountLock.unlock() }
        return _connectionOpenCount
    }

    /// Total number of successful `commit(_:)` transactions executed by this store.
    /// Exposed internally so tests can assert batching and zero-write idle passes.
    var commitCount: Int {
        openCountLock.lock()
        defer { openCountLock.unlock() }
        return _commitCount
    }

    init(path: String = HistoryStore.defaultPath()) {
        self.path = path
        createSchema()
    }

    deinit {
        close()
    }

    /// Closes persistent read/write SQLite connections cleanly so WAL checkpoints
    /// once on shutdown instead of on every individual query or transaction.
    func close() {
        readLock.lock()
        if let db = readDB {
            sqlite3_close_v2(db)
            readDB = nil
        }
        readLock.unlock()

        writeLock.lock()
        if let db = writeDB {
            sqlite3_close_v2(db)
            writeDB = nil
        }
        writeLock.unlock()
    }

    func readAsync<T>(deliverOn: DispatchQueue = .main,
                      _ work: @escaping (HistoryStore) -> T,
                      completion: @escaping (T) -> Void) {
        readAsync(deliverOn: deliverOn, isCancelled: { false }, work, completion: completion)
    }

    func readAsync<T>(deliverOn: DispatchQueue = .main,
                      isCancelled: @escaping () -> Bool,
                      _ work: @escaping (HistoryStore) -> T,
                      completion: @escaping (T) -> Void) {
        if isCancelled() { return }
        readQueue.async {
            guard !isCancelled() else { return }
            let result = work(self)
            guard !isCancelled() else { return }
            deliverOn.async {
                guard !isCancelled() else { return }
                completion(result)
            }
        }
    }

    private func openConnection() -> OpaquePointer? {
        let directory = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        var db: OpaquePointer?
        guard sqlite3_open(path, &db) == SQLITE_OK, let db else {
            if let db { sqlite3_close_v2(db) }
            return nil
        }
        sqlite3_busy_timeout(db, 2000)
        // WAL mode persists in the DB header, but synchronous, autocheckpoint,
        // journal size limit, and temp_store are per-connection settings.
        _ = exec("""
            PRAGMA synchronous=NORMAL;
            PRAGMA wal_autocheckpoint=1000;
            PRAGMA journal_size_limit=16777216;
            PRAGMA temp_store=MEMORY;
            """, on: db)
        openCountLock.lock()
        _connectionOpenCount += 1
        openCountLock.unlock()
        return db
    }

    private func withWriteConnection<T>(fallback: T, _ body: (OpaquePointer) -> T) -> T {
        writeLock.lock()
        defer { writeLock.unlock() }
        if writeDB == nil {
            writeDB = openConnection()
        }
        guard let db = writeDB else { return fallback }
        return body(db)
    }

    private func withReadConnection<T>(fallback: T, _ body: (OpaquePointer) -> T) -> T {
        readLock.lock()
        defer { readLock.unlock() }
        if readDB == nil {
            readDB = openConnection()
        }
        guard let db = readDB else { return fallback }
        return body(db)
    }

    private func exec(_ sql: String, on db: OpaquePointer) -> Bool {
        sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
    }

    private func createSchema() {
        withWriteConnection(fallback: ()) { db in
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
                CREATE INDEX IF NOT EXISTS speed_samples_by_source_model_time ON speed_samples(source, model, completed_at DESC);
                CREATE INDEX IF NOT EXISTS speed_samples_by_basis_time ON speed_samples(basis, completed_at DESC);
                CREATE INDEX IF NOT EXISTS speed_samples_by_model_time ON speed_samples(model, completed_at DESC);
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
                    project TEXT,
                    PRIMARY KEY (source, scope, model, bucket_kind, bucket_start)
                );
                CREATE INDEX IF NOT EXISTS usage_buckets_by_time ON usage_buckets(bucket_start);
                CREATE INDEX IF NOT EXISTS usage_buckets_by_source_time ON usage_buckets(source, bucket_start DESC);
                CREATE INDEX IF NOT EXISTS usage_buckets_by_source_model_time ON usage_buckets(source, model, bucket_start DESC);
                CREATE INDEX IF NOT EXISTS usage_buckets_by_model_time ON usage_buckets(model, bucket_start DESC);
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
            // Inspect existing columns once so legacy databases receive additive
            // migrations before creating any index referencing new columns.
            var hasInputReported = false
            var hasQuality = false
            var hasProject = false
            var columns: OpaquePointer?
            if sqlite3_prepare_v2(db, "PRAGMA table_info(usage_buckets)", -1, &columns, nil) == SQLITE_OK {
                while sqlite3_step(columns) == SQLITE_ROW {
                    if let name = sqlite3_column_text(columns, 1) {
                        switch String(cString: name) {
                        case "input_reported": hasInputReported = true
                        case "quality": hasQuality = true
                        case "project": hasProject = true
                        default: break
                        }
                    }
                }
            }
            sqlite3_finalize(columns)
            if !hasInputReported {
                _ = exec("ALTER TABLE usage_buckets ADD COLUMN input_reported INTEGER NOT NULL DEFAULT 1", on: db)
            }
            if !hasQuality {
                _ = exec("ALTER TABLE usage_buckets ADD COLUMN quality INTEGER NOT NULL DEFAULT 0", on: db)
            }
            if !hasProject {
                _ = exec("ALTER TABLE usage_buckets ADD COLUMN project TEXT", on: db)
            }
            _ = exec(
                "CREATE INDEX IF NOT EXISTS usage_buckets_by_project_time ON usage_buckets(project, bucket_start DESC)",
                on: db
            )
        }
    }

    /// Runs the supplied statements in one transaction on the persistent write
    /// connection, so data and checkpoints can never diverge after an interrupted
    /// scan and committing does not trigger a close-time WAL checkpoint storm.
    func commit(_ statements: [(OpaquePointer) -> Bool]) -> Bool {
        guard !statements.isEmpty else { return true }
        writeLock.lock()
        defer { writeLock.unlock() }
        if writeDB == nil {
            writeDB = openConnection()
        }
        guard let db = writeDB else { return false }
        func rollbackAndRecover() {
            if sqlite3_get_autocommit(db) == 0 {
                _ = exec("ROLLBACK", on: db)
                if sqlite3_get_autocommit(db) == 0 {
                    sqlite3_close_v2(db)
                    writeDB = nil
                }
            }
        }
        guard exec("BEGIN IMMEDIATE", on: db) else {
            rollbackAndRecover()
            return false
        }
        for statement in statements where !statement(db) {
            rollbackAndRecover()
            return false
        }
        guard exec("COMMIT", on: db) else {
            rollbackAndRecover()
            return false
        }
        openCountLock.lock()
        _commitCount += 1
        openCountLock.unlock()
        return true
    }

    /// Inserts previously unseen completed samples. Re-reading a log is safe:
    /// the source and its stable sample ID form the primary key.
    @discardableResult
    func saveSpeedSamples(_ samples: [SpeedHistorySample]) -> Int {
        let result = saveSpeedSamplesCommit(samples)
        return result.committed ? result.inserted : 0
    }

    /// Inserts valid speed samples in a single `BEGIN IMMEDIATE` transaction,
    /// returning both commit status and the count of newly inserted rows.
    func saveSpeedSamplesCommit(_ samples: [SpeedHistorySample]) -> (committed: Bool, inserted: Int) {
        let valid = samples.filter(\.isValid)
        guard !valid.isEmpty else { return (true, 0) }
        let inserted = UsageWriteCount()
        let committed = commit(speedSampleStatements(valid, inserted: inserted))
        return (committed, committed ? inserted.value : 0)
    }

    /// Writes parsed speed samples and their backfill checkpoint atomically,
    /// returning both commit status and the count of newly inserted rows.
    func saveSpeedCommitCount(_ samples: [SpeedHistorySample],
                              checkpoint: IngestCheckpoint) -> (committed: Bool, inserted: Int) {
        let inserted = UsageWriteCount()
        var statements = speedSampleStatements(samples.filter(\.isValid), inserted: inserted)
        statements.append(saveCheckpointStatement(checkpoint))
        let committed = commit(statements)
        return (committed, committed ? inserted.value : 0)
    }

    /// Writes parsed speed samples and their backfill checkpoint atomically.
    func saveSpeedCommit(_ samples: [SpeedHistorySample], checkpoint: IngestCheckpoint) -> Bool {
        saveSpeedCommitCount(samples, checkpoint: checkpoint).committed
    }

    /// Atomically writes speed samples and checkpoints for multiple sources/sessions
    /// in a single `BEGIN IMMEDIATE` transaction, amortizing WAL write overhead.
    func saveSpeedBatches(_ batches: [(samples: [SpeedHistorySample], checkpoint: IngestCheckpoint)])
        -> (committed: Bool, inserted: Int) {
        guard !batches.isEmpty else { return (true, 0) }
        let inserted = UsageWriteCount()
        var validSamples: [SpeedHistorySample] = []
        var seen = Set<String>()
        var checkpoints: [IngestCheckpoint] = []
        checkpoints.reserveCapacity(batches.count)
        for batch in batches {
            for sample in batch.samples where sample.isValid {
                let key = "\(sample.source.rawValue):\(sample.sampleID)"
                if seen.insert(key).inserted {
                    validSamples.append(sample)
                }
            }
            checkpoints.append(batch.checkpoint)
        }
        var statements = speedSampleStatements(validSamples, inserted: inserted)
        statements.append(saveCheckpointsStatement(checkpoints))
        let committed = commit(statements)
        return (committed, committed ? inserted.value : 0)
    }

    private func speedSampleStatements(_ valid: [SpeedHistorySample],
                                       inserted: UsageWriteCount) -> [(OpaquePointer) -> Bool] {
        guard !valid.isEmpty else { return [] }
        let sql = """
            INSERT OR IGNORE INTO speed_samples
                (source, sample_id, completed_at, output_tokens, duration_seconds,
                 tokens_per_second, basis, model, first_token_seconds)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """
        return [{ db in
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
                inserted.value += Int(sqlite3_changes(db))
            }
            return true
        }]
    }

    func speedSamples(query: SpeedHistoryQuery = .init()) -> [SpeedHistorySample] {
        withReadConnection(fallback: []) { db in
            let (whereClause, bindings) = speedWhereClause(for: query)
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
                if let sample = readSpeedSample(statement) { result.append(sample) }
            }
            return result
        }
    }

    func speedStats(query: SpeedHistoryQuery = .init()) -> SpeedHistoryStats {
        SpeedHistoryStats(samples: speedSamples(query: query))
    }

    func speedSummary(query: SpeedHistoryQuery = .init()) -> SpeedHistorySummary {
        withReadConnection(fallback: .empty) { db in
            let (whereClause, bindings) = speedWhereClause(for: query)

            let overallSQL = """
                WITH filtered AS (
                    SELECT tokens_per_second,
                           \(Self.basisGroupCaseSQL) AS basis_group
                    FROM speed_samples\(whereClause)
                ),
                ranked AS (
                    SELECT tokens_per_second,
                           ROW_NUMBER() OVER (ORDER BY tokens_per_second ASC) AS rn,
                           COUNT(*) OVER () AS cnt
                    FROM filtered
                    WHERE basis_group IS NOT NULL
                )
                SELECT COUNT(*),
                       AVG(tokens_per_second),
                       MAX(CASE WHEN rn = (cnt + 1) / 2 THEN tokens_per_second END),
                       MAX(CASE WHEN rn = (cnt * 9 + 9) / 10 THEN tokens_per_second END)
                FROM ranked
                """
            var overallStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, overallSQL, -1, &overallStmt, nil) == SQLITE_OK else { return .empty }
            defer { sqlite3_finalize(overallStmt) }
            guard bind(bindings, to: overallStmt), sqlite3_step(overallStmt) == SQLITE_ROW else { return .empty }
            let totalCount = Int(sqlite3_column_int64(overallStmt, 0))
            guard totalCount > 0 else { return .empty }
            let overallMean = optionalDouble(overallStmt, 1)
            let overallMedian = optionalDouble(overallStmt, 2)
            let overallP90 = optionalDouble(overallStmt, 3)

            let overallTTFTSQL = """
                WITH filtered AS (
                    SELECT first_token_seconds,
                           \(Self.basisGroupCaseSQL) AS basis_group
                    FROM speed_samples\(whereClause)
                ),
                ranked_ttft AS (
                    SELECT first_token_seconds,
                           ROW_NUMBER() OVER (ORDER BY first_token_seconds ASC) AS rn,
                           COUNT(*) OVER () AS cnt
                    FROM filtered
                    WHERE basis_group IS NOT NULL
                      AND first_token_seconds IS NOT NULL
                      AND first_token_seconds >= 0
                )
                SELECT AVG(first_token_seconds), COALESCE(MAX(cnt), 0)
                FROM ranked_ttft
                WHERE rn IN ((cnt + 1) / 2, (cnt + 2) / 2)
                """
            var overallTTFTStmt: OpaquePointer?
            var overallMedianFirstToken: Double?
            var overallFirstTokenCount = 0
            if sqlite3_prepare_v2(db, overallTTFTSQL, -1, &overallTTFTStmt, nil) == SQLITE_OK {
                defer { sqlite3_finalize(overallTTFTStmt) }
                if bind(bindings, to: overallTTFTStmt), sqlite3_step(overallTTFTStmt) == SQLITE_ROW {
                    overallMedianFirstToken = optionalDouble(overallTTFTStmt, 0)
                    overallFirstTokenCount = Int(sqlite3_column_int64(overallTTFTStmt, 1))
                }
            }

            let byBasisSQL = "SELECT basis, COUNT(*) FROM speed_samples\(whereClause) GROUP BY basis"
            var byBasis: [SpeedHistorySample.Basis: Int] = [:]
            var byBasisStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, byBasisSQL, -1, &byBasisStmt, nil) == SQLITE_OK {
                defer { sqlite3_finalize(byBasisStmt) }
                if bind(bindings, to: byBasisStmt) {
                    while sqlite3_step(byBasisStmt) == SQLITE_ROW {
                        if let raw = text(byBasisStmt, 0),
                           let basis = SpeedHistorySample.Basis(rawValue: raw) {
                            byBasis[basis] = Int(sqlite3_column_int64(byBasisStmt, 1))
                        }
                    }
                }
            }

            let byGroupSQL = """
                WITH filtered AS (
                    SELECT tokens_per_second,
                           first_token_seconds,
                           \(Self.basisGroupCaseSQL) AS basis_group
                    FROM speed_samples\(whereClause)
                ),
                ranked AS (
                    SELECT basis_group,
                           tokens_per_second,
                           ROW_NUMBER() OVER (PARTITION BY basis_group ORDER BY tokens_per_second ASC) AS rn,
                           COUNT(*) OVER (PARTITION BY basis_group) AS cnt
                    FROM filtered
                    WHERE basis_group IS NOT NULL
                ),
                speed_agg AS (
                    SELECT basis_group,
                           COUNT(*) AS sample_count,
                           AVG(tokens_per_second) AS mean_speed,
                           MAX(CASE WHEN rn = (cnt + 1) / 2 THEN tokens_per_second END) AS median_speed,
                           MAX(CASE WHEN rn = (cnt * 9 + 9) / 10 THEN tokens_per_second END) AS p90_speed
                    FROM ranked
                    GROUP BY basis_group
                ),
                ranked_ttft AS (
                    SELECT basis_group,
                           first_token_seconds,
                           ROW_NUMBER() OVER (PARTITION BY basis_group ORDER BY first_token_seconds ASC) AS rn,
                           COUNT(*) OVER (PARTITION BY basis_group) AS cnt
                    FROM filtered
                    WHERE basis_group IS NOT NULL
                      AND first_token_seconds IS NOT NULL
                      AND first_token_seconds >= 0
                ),
                ttft_agg AS (
                    SELECT basis_group,
                           AVG(first_token_seconds) AS median_first_token,
                           MAX(cnt) AS first_token_count
                    FROM ranked_ttft
                    WHERE rn IN ((cnt + 1) / 2, (cnt + 2) / 2)
                    GROUP BY basis_group
                )
                SELECT s.basis_group,
                       s.sample_count,
                       s.mean_speed,
                       s.median_speed,
                       s.p90_speed,
                       t.median_first_token,
                       COALESCE(t.first_token_count, 0)
                FROM speed_agg s
                LEFT JOIN ttft_agg t ON t.basis_group = s.basis_group
                """
            var byBasisGroup: [SpeedBasisGroup: SpeedBasisSummary] = [:]
            var byGroupStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, byGroupSQL, -1, &byGroupStmt, nil) == SQLITE_OK {
                defer { sqlite3_finalize(byGroupStmt) }
                if bind(bindings, to: byGroupStmt) {
                    while sqlite3_step(byGroupStmt) == SQLITE_ROW {
                        guard let raw = text(byGroupStmt, 0),
                              let group = SpeedBasisGroup(rawValue: raw),
                              let mean = optionalDouble(byGroupStmt, 2),
                              let median = optionalDouble(byGroupStmt, 3),
                              let p90 = optionalDouble(byGroupStmt, 4) else { continue }
                        byBasisGroup[group] = SpeedBasisSummary(
                            group: group,
                            count: Int(sqlite3_column_int64(byGroupStmt, 1)),
                            mean: mean,
                            median: median,
                            p90: p90,
                            medianFirstToken: optionalDouble(byGroupStmt, 5),
                            firstTokenCount: Int(sqlite3_column_int64(byGroupStmt, 6))
                        )
                    }
                }
            }

            return SpeedHistorySummary(
                count: totalCount,
                mean: overallMean,
                median: overallMedian,
                p90: overallP90,
                medianFirstToken: overallMedianFirstToken,
                firstTokenCount: overallFirstTokenCount,
                byBasis: byBasis,
                byBasisGroup: byBasisGroup
            )
        }
    }

    func speedDaily(query: SpeedHistoryQuery = .init(),
                    calendar: Calendar = .current) -> [SpeedDailyPoint] {
        withReadConnection(fallback: []) { db in
            let (whereClause, bindings) = speedWhereClause(for: query)
            let sql = """
                WITH filtered AS (
                    SELECT strftime('%Y-%m-%d', completed_at, 'unixepoch', 'localtime') AS day_key,
                           tokens_per_second,
                           \(Self.basisGroupCaseSQL) AS basis_group
                    FROM speed_samples\(whereClause)
                ),
                ranked AS (
                    SELECT day_key,
                           basis_group,
                           tokens_per_second,
                           ROW_NUMBER() OVER (PARTITION BY day_key, basis_group ORDER BY tokens_per_second ASC) AS rn,
                           COUNT(*) OVER (PARTITION BY day_key, basis_group) AS cnt
                    FROM filtered
                    WHERE day_key IS NOT NULL AND basis_group IS NOT NULL
                )
                SELECT day_key,
                       basis_group,
                       COUNT(*) AS sample_count,
                       AVG(tokens_per_second) AS mean_speed,
                       MAX(CASE WHEN rn = (cnt + 1) / 2 THEN tokens_per_second END) AS median_speed,
                       MAX(CASE WHEN rn = (cnt * 9 + 9) / 10 THEN tokens_per_second END) AS p90_speed
                FROM ranked
                GROUP BY day_key, basis_group
                ORDER BY day_key ASC,
                         CASE basis_group WHEN 'streaming' THEN 0 WHEN 'endToEnd' THEN 1 ELSE 2 END ASC
                """
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(statement) }
            guard bind(bindings, to: statement) else { return [] }
            var result: [SpeedDailyPoint] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let dayKey = text(statement, 0),
                      let day = Self.date(fromDayKey: dayKey, calendar: calendar),
                      let rawGroup = text(statement, 1),
                      let basisGroup = SpeedBasisGroup(rawValue: rawGroup),
                      let mean = optionalDouble(statement, 3),
                      let median = optionalDouble(statement, 4),
                      let p90 = optionalDouble(statement, 5) else { continue }
                result.append(SpeedDailyPoint(
                    day: day,
                    dayKey: dayKey,
                    basisGroup: basisGroup,
                    count: Int(sqlite3_column_int64(statement, 2)),
                    mean: mean,
                    median: median,
                    p90: p90
                ))
            }
            return result
        }
    }

    func speedComparison(query: SpeedHistoryQuery = .init(),
                         sort: SpeedComparisonSort = .init(),
                         minSamples: Int = 1) -> [SpeedComparisonRow] {
        withReadConnection(fallback: []) { db in
            let (whereClause, queryBindings) = speedWhereClause(for: query)
            let dir = sort.direction == .ascending ? "ASC" : "DESC"
            let primaryOrder: String
            switch sort.column {
            case .source: primaryOrder = "s.source \(dir)"
            case .model: primaryOrder = "s.model \(dir)"
            case .basisGroup:
                primaryOrder = "CASE s.basis_group WHEN 'streaming' THEN 0 WHEN 'endToEnd' THEN 1 ELSE 2 END \(dir)"
            case .count: primaryOrder = "s.sample_count \(dir)"
            case .mean: primaryOrder = "s.mean_speed \(dir)"
            case .median: primaryOrder = "s.median_speed \(dir)"
            case .p90: primaryOrder = "s.p90_speed \(dir)"
            case .firstToken: primaryOrder = "t.median_first_token \(dir) NULLS LAST"
            }
            let sql = """
                WITH filtered AS (
                    SELECT source,
                           model,
                           tokens_per_second,
                           first_token_seconds,
                           \(Self.basisGroupCaseSQL) AS basis_group
                    FROM speed_samples\(whereClause)
                ),
                ranked AS (
                    SELECT source,
                           model,
                           basis_group,
                           tokens_per_second,
                           ROW_NUMBER() OVER (PARTITION BY source, model, basis_group ORDER BY tokens_per_second ASC) AS rn,
                           COUNT(*) OVER (PARTITION BY source, model, basis_group) AS cnt
                    FROM filtered
                    WHERE basis_group IS NOT NULL
                ),
                speed_agg AS (
                    SELECT source,
                           model,
                           basis_group,
                           COUNT(*) AS sample_count,
                           AVG(tokens_per_second) AS mean_speed,
                           MAX(CASE WHEN rn = (cnt + 1) / 2 THEN tokens_per_second END) AS median_speed,
                           MAX(CASE WHEN rn = (cnt * 9 + 9) / 10 THEN tokens_per_second END) AS p90_speed
                    FROM ranked
                    GROUP BY source, model, basis_group
                    HAVING COUNT(*) >= ?
                ),
                ranked_ttft AS (
                    SELECT source,
                           model,
                           basis_group,
                           first_token_seconds,
                           ROW_NUMBER() OVER (PARTITION BY source, model, basis_group ORDER BY first_token_seconds ASC) AS rn,
                           COUNT(*) OVER (PARTITION BY source, model, basis_group) AS cnt
                    FROM filtered
                    WHERE basis_group IS NOT NULL
                      AND first_token_seconds IS NOT NULL
                      AND first_token_seconds >= 0
                ),
                ttft_agg AS (
                    SELECT source,
                           model,
                           basis_group,
                           AVG(first_token_seconds) AS median_first_token,
                           MAX(cnt) AS first_token_count
                    FROM ranked_ttft
                    WHERE rn IN ((cnt + 1) / 2, (cnt + 2) / 2)
                    GROUP BY source, model, basis_group
                )
                SELECT s.source,
                       s.model,
                       s.basis_group,
                       s.sample_count,
                       s.mean_speed,
                       s.median_speed,
                       s.p90_speed,
                       t.median_first_token,
                       COALESCE(t.first_token_count, 0) AS first_token_count
                FROM speed_agg s
                LEFT JOIN ttft_agg t
                       ON t.source = s.source AND t.model = s.model AND t.basis_group = s.basis_group
                ORDER BY \(primaryOrder), s.median_speed DESC, s.sample_count DESC, s.source ASC, s.model ASC, s.basis_group ASC
                """
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(statement) }
            let bindings = queryBindings + [.integer(Int64(max(1, minSamples)))]
            guard bind(bindings, to: statement) else { return [] }
            var result: [SpeedComparisonRow] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let source = text(statement, 0).flatMap(SourceMode.init(rawValue:)),
                      let rawGroup = text(statement, 2),
                      let basisGroup = SpeedBasisGroup(rawValue: rawGroup),
                      let mean = optionalDouble(statement, 4),
                      let median = optionalDouble(statement, 5),
                      let p90 = optionalDouble(statement, 6) else { continue }
                result.append(SpeedComparisonRow(
                    source: source,
                    model: text(statement, 1) ?? "",
                    basisGroup: basisGroup,
                    count: Int(sqlite3_column_int64(statement, 3)),
                    mean: mean,
                    median: median,
                    p90: p90,
                    medianFirstToken: optionalDouble(statement, 7),
                    firstTokenCount: Int(sqlite3_column_int64(statement, 8))
                ))
            }
            return result
        }
    }

    func speedPage(query: SpeedHistoryQuery = .init(),
                   sort: SpeedSort = .init(),
                   page: HistoryPageRequest = .init()) -> HistoryPageResult<SpeedHistorySample> {
        let limit = max(0, page.limit)
        let offset = max(0, page.offset)
        let emptyPage = HistoryPageResult<SpeedHistorySample>(items: [], offset: offset, limit: limit, hasMore: false)
        return withReadConnection(fallback: emptyPage) { db in
            let (whereClause, queryBindings) = speedWhereClause(for: query)
            let dir = sort.direction == .ascending ? "ASC" : "DESC"
            let orderBy: String
            switch sort.column {
            case .time:
                orderBy = "completed_at \(dir), source ASC, sample_id ASC"
            case .source:
                orderBy = "source \(dir), completed_at DESC, sample_id ASC"
            case .model:
                orderBy = "model \(dir), completed_at DESC, source ASC, sample_id ASC"
            case .output:
                orderBy = "output_tokens \(dir), completed_at DESC, source ASC, sample_id ASC"
            case .duration:
                orderBy = "duration_seconds \(dir), completed_at DESC, source ASC, sample_id ASC"
            case .speed:
                orderBy = "tokens_per_second \(dir), completed_at DESC, source ASC, sample_id ASC"
            case .basis:
                orderBy = "basis \(dir), completed_at DESC, source ASC, sample_id ASC"
            case .firstToken:
                orderBy = "first_token_seconds \(dir) NULLS LAST, completed_at DESC, source ASC, sample_id ASC"
            }
            let sql = """
                SELECT source, sample_id, completed_at, output_tokens, duration_seconds,
                       tokens_per_second, basis, model, first_token_seconds
                FROM speed_samples\(whereClause)
                ORDER BY \(orderBy)
                LIMIT ? OFFSET ?
                """
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                return emptyPage
            }
            defer { sqlite3_finalize(statement) }
            let bindings = queryBindings + [.integer(Int64(limit + 1)), .integer(Int64(offset))]
            guard bind(bindings, to: statement) else {
                return emptyPage
            }
            var rows: [SpeedHistorySample] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                if let sample = readSpeedSample(statement) { rows.append(sample) }
            }
            let hasMore = rows.count > limit
            let items = hasMore ? Array(rows.prefix(limit)) : rows
            return HistoryPageResult(items: items, offset: offset, limit: limit, hasMore: hasMore)
        }
    }

    func allSpeedSampleKeys() -> Set<String> {
        withReadConnection(fallback: []) { db in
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
    }

    func distinctModels(sources: Set<SourceMode>? = nil,
                        from: Date? = nil,
                        to: Date? = nil) -> [String] {
        withReadConnection(fallback: []) { db in
            let (whereClause, bindings) = speedWhereClause(for: SpeedHistoryQuery(sources: sources, from: from, to: to))
            let sql = "SELECT DISTINCT model FROM speed_samples\(whereClause) ORDER BY model"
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

    /// Atomically deletes any stale rows matching `deletingScopePrefixes` for the
    /// affected source(s), upserts `buckets`, and advances `checkpoint` in a single
    /// `BEGIN IMMEDIATE` transaction, returning both commit status and written row count.
    func saveUsageCommitCount(
        _ buckets: [UsageBucket],
        checkpoint: IngestCheckpoint,
        deletingScopePrefixes: [String] = []
    ) -> (committed: Bool, written: Int) {
        let written = UsageWriteCount()
        var statements: [(OpaquePointer) -> Bool] = []
        let nonEmptyPrefixes = deletingScopePrefixes.filter { !$0.isEmpty }
        if !nonEmptyPrefixes.isEmpty {
            var targetSources = Set(buckets.map(\.source.rawValue))
            if targetSources.isEmpty, let inferred = SourceMode(rawValue: checkpoint.source) {
                targetSources.insert(inferred.rawValue)
            }
            if !targetSources.isEmpty {
                statements.append(
                    contentsOf: deleteScopePrefixStatements(
                        sources: targetSources.sorted(),
                        prefixes: nonEmptyPrefixes
                    )
                )
            }
        }
        statements.append(contentsOf: usageStatements(buckets, written: written))
        statements.append(saveCheckpointStatement(checkpoint))
        let committed = commit(statements)
        return (committed, committed ? written.value : 0)
    }

    /// Same atomic write, with an explicit success result for collector loops.
    func saveUsageCommit(
        _ buckets: [UsageBucket],
        checkpoint: IngestCheckpoint,
        deletingScopePrefixes: [String] = []
    ) -> Bool {
        saveUsageCommitCount(
            buckets,
            checkpoint: checkpoint,
            deletingScopePrefixes: deletingScopePrefixes
        ).committed
    }

    /// Atomically writes usage buckets and checkpoints for multiple conversations
    /// or files in a single `BEGIN IMMEDIATE` transaction, avoiding per-conversation
    /// WAL commits during batch ingestion.
    func saveUsageBatches(_ batches: [(buckets: [UsageBucket], checkpoint: IngestCheckpoint)])
        -> (committed: Bool, written: Int) {
        guard !batches.isEmpty else { return (true, 0) }
        let written = UsageWriteCount()
        var allBuckets: [UsageBucket] = []
        var checkpoints: [IngestCheckpoint] = []
        checkpoints.reserveCapacity(batches.count)
        for batch in batches {
            allBuckets.append(contentsOf: batch.buckets)
            checkpoints.append(batch.checkpoint)
        }
        var statements = usageStatements(allBuckets, written: written)
        statements.append(saveCheckpointsStatement(checkpoints))
        let committed = commit(statements)
        return (committed, committed ? written.value : 0)
    }

    private final class UsageWriteCount { var value = 0 }

    private static func sqlLikePrefixPattern(_ prefix: String) -> String {
        var escaped = ""
        escaped.reserveCapacity(prefix.count + 4)
        for ch in prefix {
            switch ch {
            case "\\", "%", "_":
                escaped.append("\\")
                escaped.append(ch)
            default:
                escaped.append(ch)
            }
        }
        escaped.append("%")
        return escaped
    }

    private func deleteScopePrefixStatements(
        sources: [String],
        prefixes: [String]
    ) -> [(OpaquePointer) -> Bool] {
        guard !sources.isEmpty && !prefixes.isEmpty else { return [] }
        let sql = """
            DELETE FROM usage_buckets
            WHERE source = ? AND scope LIKE ? ESCAPE '\\'
            """
        return [{ db in
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return false }
            defer { sqlite3_finalize(statement) }
            for source in sources {
                for prefix in prefixes {
                    sqlite3_reset(statement)
                    sqlite3_clear_bindings(statement)
                    let pattern = Self.sqlLikePrefixPattern(prefix)
                    guard self.bind([.text(source), .text(pattern)], to: statement) &&
                            sqlite3_step(statement) == SQLITE_DONE else { return false }
                }
            }
            return true
        }]
    }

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
             total_tokens, complete, quality, project)
            """
        // One stable key names one call. A copy with a lower completeness rank
        // never displaces a richer record, which keeps a zeroed transcript copy
        // or a partial streaming line from replacing the complete entry.
        // At equal quality, a newly discovered project backfills a NULL/empty
        // project in place without creating duplicate rows or altering metrics.
        let upsertSQL = """
            INSERT INTO usage_buckets \(columns) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(source, scope, model, bucket_kind, bucket_start) DO UPDATE SET
                input_tokens = CASE WHEN excluded.quality > usage_buckets.quality THEN excluded.input_tokens ELSE usage_buckets.input_tokens END,
                input_reported = CASE WHEN excluded.quality > usage_buckets.quality THEN excluded.input_reported ELSE usage_buckets.input_reported END,
                cached_input_tokens = CASE WHEN excluded.quality > usage_buckets.quality THEN excluded.cached_input_tokens ELSE usage_buckets.cached_input_tokens END,
                output_tokens = CASE WHEN excluded.quality > usage_buckets.quality THEN excluded.output_tokens ELSE usage_buckets.output_tokens END,
                reasoning_tokens = CASE WHEN excluded.quality > usage_buckets.quality THEN excluded.reasoning_tokens ELSE usage_buckets.reasoning_tokens END,
                total_tokens = CASE WHEN excluded.quality > usage_buckets.quality THEN excluded.total_tokens ELSE usage_buckets.total_tokens END,
                complete = CASE WHEN excluded.quality > usage_buckets.quality THEN excluded.complete ELSE usage_buckets.complete END,
                quality = CASE WHEN excluded.quality > usage_buckets.quality THEN excluded.quality ELSE usage_buckets.quality END,
                project = COALESCE(NULLIF(excluded.project, ''), NULLIF(usage_buckets.project, ''))
            WHERE excluded.quality > usage_buckets.quality
               OR (excluded.quality = usage_buckets.quality
                   AND (usage_buckets.project IS NULL OR usage_buckets.project = '')
                   AND excluded.project IS NOT NULL AND excluded.project != '')
            """
        let deleteLegacyByIDSQL = """
            DELETE FROM usage_buckets
            WHERE source = 'claude' AND scope = ? AND bucket_kind = ?
            """
        let deleteLegacyBySlotSQL = """
            DELETE FROM usage_buckets
            WHERE source = 'claude' AND scope = ? AND model = ? AND bucket_kind = ? AND bucket_start = ?
            """
        // Prevent 2x double-counting when a session-level summary (e.g. Goose) switches models
        // mid-session or later fills in a real model name after initially recording model = ''.
        let deleteSummaryDifferentModelSQL = """
            DELETE FROM usage_buckets
            WHERE source = ? AND scope = ? AND bucket_kind = ? AND bucket_start = ? AND model != ?
            """
        // Prevent 2x double-counting when a per-call record (e.g. Cline family) is initially
        // written with model = '' before sidecar metadata (task_metadata.json) lands on disk.
        let deleteCallEmptyModelSQL = """
            DELETE FROM usage_buckets
            WHERE source = ? AND scope = ? AND model = '' AND bucket_kind = ? AND bucket_start = ?
            """
        let hasClaude = valid.contains { $0.source == .claude }
        let hasSummaryWithModel = valid.contains { $0.kind == .summary && !$0.model.isEmpty }
        let hasCallWithModel = valid.contains { $0.kind == .call && !$0.model.isEmpty }
        let statements: [(OpaquePointer) -> Bool] = [{ db in
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, upsertSQL, -1, &statement, nil) == SQLITE_OK else { return false }
            defer { sqlite3_finalize(statement) }
            var deleteByIDStatement: OpaquePointer?
            var deleteBySlotStatement: OpaquePointer?
            var deleteSummaryDifferentModelStatement: OpaquePointer?
            var deleteCallEmptyModelStatement: OpaquePointer?
            defer {
                if let deleteByIDStatement { sqlite3_finalize(deleteByIDStatement) }
                if let deleteBySlotStatement { sqlite3_finalize(deleteBySlotStatement) }
                if let deleteSummaryDifferentModelStatement { sqlite3_finalize(deleteSummaryDifferentModelStatement) }
                if let deleteCallEmptyModelStatement { sqlite3_finalize(deleteCallEmptyModelStatement) }
            }
            if hasClaude {
                guard sqlite3_prepare_v2(db, deleteLegacyByIDSQL, -1, &deleteByIDStatement, nil) == SQLITE_OK,
                      sqlite3_prepare_v2(db, deleteLegacyBySlotSQL, -1, &deleteBySlotStatement, nil) == SQLITE_OK else {
                    return false
                }
            }
            if hasSummaryWithModel {
                guard sqlite3_prepare_v2(db, deleteSummaryDifferentModelSQL, -1, &deleteSummaryDifferentModelStatement, nil) == SQLITE_OK else {
                    return false
                }
            }
            if hasCallWithModel {
                guard sqlite3_prepare_v2(db, deleteCallEmptyModelSQL, -1, &deleteCallEmptyModelStatement, nil) == SQLITE_OK else {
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
                if !bucket.model.isEmpty {
                    switch bucket.kind {
                    case .summary:
                        sqlite3_reset(deleteSummaryDifferentModelStatement)
                        sqlite3_clear_bindings(deleteSummaryDifferentModelStatement)
                        let deleteValues: [Bind] = [
                            .text(bucket.source.rawValue),
                            .text(bucket.scope),
                            .text(bucket.kind.rawValue),
                            .real(bucket.start.timeIntervalSince1970),
                            .text(bucket.model)
                        ]
                        guard self.bind(deleteValues, to: deleteSummaryDifferentModelStatement) &&
                                sqlite3_step(deleteSummaryDifferentModelStatement) == SQLITE_DONE else { return false }
                    case .call:
                        sqlite3_reset(deleteCallEmptyModelStatement)
                        sqlite3_clear_bindings(deleteCallEmptyModelStatement)
                        let deleteValues: [Bind] = [
                            .text(bucket.source.rawValue),
                            .text(bucket.scope),
                            .text(bucket.kind.rawValue),
                            .real(bucket.start.timeIntervalSince1970)
                        ]
                        guard self.bind(deleteValues, to: deleteCallEmptyModelStatement) &&
                                sqlite3_step(deleteCallEmptyModelStatement) == SQLITE_DONE else { return false }
                    case .day:
                        break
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
                    .integer(bucket.complete ? 1 : 0), .integer(bucket.quality),
                    .optionalText(bucket.project.flatMap { $0.isEmpty ? nil : $0 })
                ]
                guard self.bind(values, to: statement) && sqlite3_step(statement) == SQLITE_DONE else { return false }
                written.value += Int(sqlite3_changes(db))
            }
            return true
        }]
        return statements
    }

    func usageBuckets(query: UsageQuery = .init()) -> [UsageBucket] {
        withReadConnection(fallback: []) { db in
            let (whereClause, bindings) = usageWhereClause(for: query)
            let sql = """
                SELECT source, scope, model, bucket_kind, bucket_start, input_tokens,
                       input_reported, cached_input_tokens, output_tokens, reasoning_tokens,
                       total_tokens, complete, project
                FROM usage_buckets\(whereClause) ORDER BY bucket_start ASC
                """
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(statement) }
            guard bind(bindings, to: statement) else { return [] }
            var result: [UsageBucket] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                if let bucket = readUsageBucket(statement) { result.append(bucket) }
            }
            return result
        }
    }

    func usageStats(query: UsageQuery = .init()) -> UsageStats {
        UsageStats(buckets: usageBuckets(query: query))
    }

    func usageSummary(query: UsageQuery = .init()) -> UsageSummary {
        withReadConnection(fallback: .empty) { db in
            let (whereClause, bindings) = usageWhereClause(for: query)
            if let summary = queryUsageSummary(db: db, whereClause: whereClause, bindings: bindings, asReal: false) {
                return summary
            }
            return queryUsageSummary(db: db, whereClause: whereClause, bindings: bindings, asReal: true) ?? .empty
        }
    }

    private func queryUsageSummary(db: OpaquePointer,
                                   whereClause: String,
                                   bindings: [Bind],
                                   asReal: Bool) -> UsageSummary? {
        let sql = """
            SELECT
                COUNT(*),
                SUM(CASE WHEN input_reported != 0 THEN 1 ELSE 0 END),
                \(Self.sumExpr("CASE WHEN input_reported != 0 THEN input_tokens ELSE 0 END", asReal: asReal)),
                SUM(CASE WHEN cached_input_tokens IS NOT NULL THEN 1 ELSE 0 END),
                \(Self.sumExpr("CASE WHEN cached_input_tokens IS NOT NULL THEN cached_input_tokens ELSE 0 END", asReal: asReal)),
                \(Self.sumExpr("output_tokens", asReal: asReal)),
                \(Self.sumExpr("reasoning_tokens", asReal: asReal)),
                \(Self.sumExpr("(CASE WHEN input_reported != 0 THEN input_tokens ELSE 0 END) + output_tokens", asReal: asReal)),
                SUM(CASE WHEN input_reported != 0 AND cached_input_tokens IS NOT NULL THEN 1 ELSE 0 END),
                \(Self.sumExpr("CASE WHEN input_reported != 0 AND cached_input_tokens IS NOT NULL THEN MAX(0, cached_input_tokens) ELSE 0 END", asReal: asReal)),
                \(Self.sumExpr(Self.cacheDenominatorExprSQL, asReal: asReal)),
                SUM(CASE WHEN reasoning_tokens > 0 THEN 1 ELSE 0 END),
                \(Self.sumExpr("MAX(0, reasoning_tokens)", asReal: asReal)),
                \(Self.sumExpr(Self.reasoningDenominatorExprSQL, asReal: asReal))
            FROM usage_buckets\(whereClause)
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        guard bind(bindings, to: statement) else { return nil }
        let status = sqlite3_step(statement)
        guard status == SQLITE_ROW else { return status == SQLITE_DONE ? .empty : nil }
        let count = Int(sqlite3_column_int64(statement, 0))
        guard count > 0 else { return .empty }
        let inputReportedCount = Int(sqlite3_column_int64(statement, 1))
        let input: Int64? = inputReportedCount > 0 ? clampedInt64(statement, 2) : nil
        let cachedReportedCount = Int(sqlite3_column_int64(statement, 3))
        let cachedInput: Int64? = cachedReportedCount > 0 ? clampedInt64(statement, 4) : nil
        return UsageSummary(
            count: count,
            input: input,
            inputReportedCount: inputReportedCount,
            cachedInput: cachedInput,
            cachedReportedCount: cachedReportedCount,
            output: clampedInt64(statement, 5),
            reasoning: clampedInt64(statement, 6),
            total: clampedInt64(statement, 7),
            cacheRateNumerator: clampedInt64(statement, 9),
            cacheRateDenominator: clampedInt64(statement, 10),
            cacheRateRowCount: Int(sqlite3_column_int64(statement, 8)),
            reasoningRateNumerator: clampedInt64(statement, 12),
            reasoningRateDenominator: clampedInt64(statement, 13),
            reasoningPositiveRowCount: Int(sqlite3_column_int64(statement, 11))
        )
    }

    func usageDaily(query: UsageQuery = .init(),
                    calendar: Calendar = .current) -> [UsageDailyPoint] {
        withReadConnection(fallback: []) { db in
            let (whereClause, bindings) = usageWhereClause(for: query)
            if let points = queryUsageDaily(db: db, whereClause: whereClause, bindings: bindings,
                                            calendar: calendar, asReal: false) {
                return points
            }
            return queryUsageDaily(db: db, whereClause: whereClause, bindings: bindings,
                                   calendar: calendar, asReal: true) ?? []
        }
    }

    private func queryUsageDaily(db: OpaquePointer,
                                 whereClause: String,
                                 bindings: [Bind],
                                 calendar: Calendar,
                                 asReal: Bool) -> [UsageDailyPoint]? {
        let sql = """
            SELECT
                strftime('%Y-%m-%d', bucket_start, 'unixepoch', 'localtime') AS day_key,
                COUNT(*),
                SUM(CASE WHEN input_reported != 0 THEN 1 ELSE 0 END),
                \(Self.sumExpr("CASE WHEN input_reported != 0 THEN input_tokens ELSE 0 END", asReal: asReal)),
                SUM(CASE WHEN cached_input_tokens IS NOT NULL THEN 1 ELSE 0 END),
                \(Self.sumExpr("CASE WHEN cached_input_tokens IS NOT NULL THEN cached_input_tokens ELSE 0 END", asReal: asReal)),
                \(Self.sumExpr("output_tokens", asReal: asReal)),
                \(Self.sumExpr("reasoning_tokens", asReal: asReal)),
                \(Self.sumExpr("(CASE WHEN input_reported != 0 THEN input_tokens ELSE 0 END) + output_tokens", asReal: asReal))
            FROM usage_buckets\(whereClause)
            GROUP BY day_key
            ORDER BY day_key ASC
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        guard bind(bindings, to: statement) else { return nil }
        var result: [UsageDailyPoint] = []
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return result }
            guard status == SQLITE_ROW else { return nil }
            guard let dayKey = text(statement, 0),
                  let day = Self.date(fromDayKey: dayKey, calendar: calendar) else { continue }
            let inputReportedCount = Int(sqlite3_column_int64(statement, 2))
            let cachedReportedCount = Int(sqlite3_column_int64(statement, 4))
            result.append(UsageDailyPoint(
                day: day,
                dayKey: dayKey,
                input: inputReportedCount > 0 ? clampedInt64(statement, 3) : nil,
                cachedInput: cachedReportedCount > 0 ? clampedInt64(statement, 5) : nil,
                output: clampedInt64(statement, 6),
                reasoning: clampedInt64(statement, 7),
                total: clampedInt64(statement, 8),
                count: Int(sqlite3_column_int64(statement, 1))
            ))
        }
    }

    func usageDailyBreakdown(query: UsageQuery = .init(),
                             groupBy: UsageDailyGroupBy,
                             calendar: Calendar = .current) -> [UsageDailySeriesPoint] {
        withReadConnection(fallback: []) { db in
            let (whereClause, bindings) = usageWhereClause(for: query)
            if let points = queryUsageDailyBreakdown(db: db, whereClause: whereClause, bindings: bindings,
                                                     groupBy: groupBy, calendar: calendar, asReal: false) {
                return points
            }
            return queryUsageDailyBreakdown(db: db, whereClause: whereClause, bindings: bindings,
                                            groupBy: groupBy, calendar: calendar, asReal: true) ?? []
        }
    }

    private func queryUsageDailyBreakdown(db: OpaquePointer,
                                          whereClause: String,
                                          bindings: [Bind],
                                          groupBy: UsageDailyGroupBy,
                                          calendar: Calendar,
                                          asReal: Bool) -> [UsageDailySeriesPoint]? {
        let groupColumn: String
        let groupByClause: String
        let orderByClause: String
        switch groupBy {
        case .day:
            groupColumn = "NULL"
            groupByClause = "day_key"
            orderByClause = "day_key ASC"
        case .source:
            groupColumn = "source"
            groupByClause = "day_key, source"
            orderByClause = "day_key ASC, total_sum DESC, source ASC"
        case .model:
            groupColumn = "model"
            groupByClause = "day_key, model"
            orderByClause = "day_key ASC, total_sum DESC, model ASC"
        }
        let sql = """
            SELECT
                strftime('%Y-%m-%d', bucket_start, 'unixepoch', 'localtime') AS day_key,
                \(groupColumn),
                COUNT(*),
                SUM(CASE WHEN input_reported != 0 THEN 1 ELSE 0 END),
                \(Self.sumExpr("CASE WHEN input_reported != 0 THEN input_tokens ELSE 0 END", asReal: asReal)),
                SUM(CASE WHEN cached_input_tokens IS NOT NULL THEN 1 ELSE 0 END),
                \(Self.sumExpr("CASE WHEN cached_input_tokens IS NOT NULL THEN cached_input_tokens ELSE 0 END", asReal: asReal)),
                \(Self.sumExpr("output_tokens", asReal: asReal)),
                \(Self.sumExpr("reasoning_tokens", asReal: asReal)),
                \(Self.sumExpr("(CASE WHEN input_reported != 0 THEN input_tokens ELSE 0 END) + output_tokens", asReal: asReal)) AS total_sum
            FROM usage_buckets\(whereClause)
            GROUP BY \(groupByClause)
            ORDER BY \(orderByClause)
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        guard bind(bindings, to: statement) else { return nil }
        var result: [UsageDailySeriesPoint] = []
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return result }
            guard status == SQLITE_ROW else { return nil }
            guard let dayKey = text(statement, 0),
                  let day = Self.date(fromDayKey: dayKey, calendar: calendar) else { continue }
            var source: SourceMode?
            var model: String?
            switch groupBy {
            case .day:
                break
            case .source:
                guard let parsed = text(statement, 1).flatMap(SourceMode.init(rawValue:)) else { continue }
                source = parsed
            case .model:
                model = text(statement, 1) ?? ""
            }
            let inputReportedCount = Int(sqlite3_column_int64(statement, 3))
            let cachedReportedCount = Int(sqlite3_column_int64(statement, 5))
            result.append(UsageDailySeriesPoint(
                day: day,
                dayKey: dayKey,
                source: source,
                model: model,
                input: inputReportedCount > 0 ? clampedInt64(statement, 4) : nil,
                cachedInput: cachedReportedCount > 0 ? clampedInt64(statement, 6) : nil,
                output: clampedInt64(statement, 7),
                reasoning: clampedInt64(statement, 8),
                total: clampedInt64(statement, 9),
                count: Int(sqlite3_column_int64(statement, 2))
            ))
        }
    }

    func usageBySource(query: UsageQuery = .init()) -> [UsageSourceSummary] {
        withReadConnection(fallback: []) { db in
            let (whereClause, bindings) = usageWhereClause(for: query)
            if let rows = queryUsageBySource(db: db, whereClause: whereClause, bindings: bindings, asReal: false) {
                return rows
            }
            return queryUsageBySource(db: db, whereClause: whereClause, bindings: bindings, asReal: true) ?? []
        }
    }

    private func queryUsageBySource(db: OpaquePointer,
                                    whereClause: String,
                                    bindings: [Bind],
                                    asReal: Bool) -> [UsageSourceSummary]? {
        let sql = """
            SELECT
                source,
                COUNT(*),
                SUM(CASE WHEN input_reported != 0 THEN 1 ELSE 0 END),
                \(Self.sumExpr("CASE WHEN input_reported != 0 THEN input_tokens ELSE 0 END", asReal: asReal)),
                SUM(CASE WHEN cached_input_tokens IS NOT NULL THEN 1 ELSE 0 END),
                \(Self.sumExpr("CASE WHEN cached_input_tokens IS NOT NULL THEN cached_input_tokens ELSE 0 END", asReal: asReal)),
                \(Self.sumExpr("output_tokens", asReal: asReal)),
                \(Self.sumExpr("reasoning_tokens", asReal: asReal)),
                \(Self.sumExpr("(CASE WHEN input_reported != 0 THEN input_tokens ELSE 0 END) + output_tokens", asReal: asReal)) AS total_sum,
                SUM(CASE WHEN input_reported != 0 AND cached_input_tokens IS NOT NULL THEN 1 ELSE 0 END),
                \(Self.sumExpr("CASE WHEN input_reported != 0 AND cached_input_tokens IS NOT NULL THEN MAX(0, cached_input_tokens) ELSE 0 END", asReal: asReal)),
                \(Self.sumExpr(Self.cacheDenominatorExprSQL, asReal: asReal))
            FROM usage_buckets\(whereClause)
            GROUP BY source
            ORDER BY total_sum DESC, source ASC
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        guard bind(bindings, to: statement) else { return nil }
        var result: [UsageSourceSummary] = []
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return result }
            guard status == SQLITE_ROW else { return nil }
            guard let source = text(statement, 0).flatMap(SourceMode.init(rawValue:)) else { continue }
            let inputReportedCount = Int(sqlite3_column_int64(statement, 2))
            let cachedReportedCount = Int(sqlite3_column_int64(statement, 4))
            result.append(UsageSourceSummary(
                source: source,
                input: inputReportedCount > 0 ? clampedInt64(statement, 3) : nil,
                cachedInput: cachedReportedCount > 0 ? clampedInt64(statement, 5) : nil,
                output: clampedInt64(statement, 6),
                reasoning: clampedInt64(statement, 7),
                total: clampedInt64(statement, 8),
                count: Int(sqlite3_column_int64(statement, 1)),
                cacheRateNumerator: clampedInt64(statement, 10),
                cacheRateDenominator: clampedInt64(statement, 11),
                cacheRateRowCount: Int(sqlite3_column_int64(statement, 9))
            ))
        }
    }

    func usageByProject(query: UsageQuery = .init()) -> [UsageProjectSummary] {
        withReadConnection(fallback: []) { db in
            let (whereClause, bindings) = usageWhereClause(for: query)
            if let rows = queryUsageByProject(db: db, whereClause: whereClause, bindings: bindings, asReal: false) {
                return rows
            }
            return queryUsageByProject(db: db, whereClause: whereClause, bindings: bindings, asReal: true) ?? []
        }
    }

    private func queryUsageByProject(db: OpaquePointer,
                                     whereClause: String,
                                     bindings: [Bind],
                                     asReal: Bool) -> [UsageProjectSummary]? {
        let sql = """
            SELECT
                NULLIF(project, '') AS proj_key,
                COUNT(*),
                SUM(CASE WHEN input_reported != 0 THEN 1 ELSE 0 END),
                \(Self.sumExpr("CASE WHEN input_reported != 0 THEN input_tokens ELSE 0 END", asReal: asReal)),
                SUM(CASE WHEN cached_input_tokens IS NOT NULL THEN 1 ELSE 0 END),
                \(Self.sumExpr("CASE WHEN cached_input_tokens IS NOT NULL THEN cached_input_tokens ELSE 0 END", asReal: asReal)),
                \(Self.sumExpr("output_tokens", asReal: asReal)),
                \(Self.sumExpr("reasoning_tokens", asReal: asReal)),
                \(Self.sumExpr("(CASE WHEN input_reported != 0 THEN input_tokens ELSE 0 END) + output_tokens", asReal: asReal)) AS total_sum,
                SUM(CASE WHEN input_reported != 0 AND cached_input_tokens IS NOT NULL THEN 1 ELSE 0 END),
                \(Self.sumExpr("CASE WHEN input_reported != 0 AND cached_input_tokens IS NOT NULL THEN MAX(0, cached_input_tokens) ELSE 0 END", asReal: asReal)),
                \(Self.sumExpr(Self.cacheDenominatorExprSQL, asReal: asReal))
            FROM usage_buckets\(whereClause)
            GROUP BY proj_key
            ORDER BY total_sum DESC, proj_key ASC NULLS LAST
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        guard bind(bindings, to: statement) else { return nil }
        var result: [UsageProjectSummary] = []
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return result }
            guard status == SQLITE_ROW else { return nil }
            let project: String? = sqlite3_column_type(statement, 0) == SQLITE_NULL ? nil : text(statement, 0)
            let inputReportedCount = Int(sqlite3_column_int64(statement, 2))
            let cachedReportedCount = Int(sqlite3_column_int64(statement, 4))
            result.append(UsageProjectSummary(
                project: project,
                input: inputReportedCount > 0 ? clampedInt64(statement, 3) : nil,
                cachedInput: cachedReportedCount > 0 ? clampedInt64(statement, 5) : nil,
                output: clampedInt64(statement, 6),
                reasoning: clampedInt64(statement, 7),
                total: clampedInt64(statement, 8),
                count: Int(sqlite3_column_int64(statement, 1)),
                cacheRateNumerator: clampedInt64(statement, 10),
                cacheRateDenominator: clampedInt64(statement, 11),
                cacheRateRowCount: Int(sqlite3_column_int64(statement, 9))
            ))
        }
    }

    func usageCostGroups(query: UsageQuery = .init(),
                         groupBy: UsageCostGroupBy = .none) -> [UsageCostGroup] {
        withReadConnection(fallback: []) { db in
            let (whereClause, bindings) = usageWhereClause(for: query)
            if let rows = queryUsageCostGroups(db: db, whereClause: whereClause, bindings: bindings,
                                               groupBy: groupBy, asReal: false) {
                return rows
            }
            return queryUsageCostGroups(db: db, whereClause: whereClause, bindings: bindings,
                                        groupBy: groupBy, asReal: true) ?? []
        }
    }

    private func queryUsageCostGroups(db: OpaquePointer,
                                      whereClause: String,
                                      bindings: [Bind],
                                      groupBy: UsageCostGroupBy,
                                      asReal: Bool) -> [UsageCostGroup]? {
        let groupExpr: String
        let groupByClause: String
        let orderByClause: String
        switch groupBy {
        case .none:
            groupExpr = "''"
            groupByClause = "source, model"
            orderByClause = "total_sum DESC, source ASC, model ASC"
        case .source:
            groupExpr = "source"
            groupByClause = "source, model"
            orderByClause = "source ASC, total_sum DESC, model ASC"
        case .project:
            groupExpr = "COALESCE(NULLIF(project, ''), '')"
            groupByClause = "group_key, source, model"
            orderByClause = "group_key ASC, total_sum DESC, source ASC, model ASC"
        case .day:
            groupExpr = "COALESCE(strftime('%Y-%m-%d', bucket_start, 'unixepoch', 'localtime'), '')"
            groupByClause = "group_key, source, model"
            orderByClause = "group_key ASC, total_sum DESC, source ASC, model ASC"
        }
        let sql = """
            SELECT
                \(groupExpr) AS group_key,
                source,
                model,
                \(Self.sumExpr(Self.uncachedInputExprSQL, asReal: asReal)),
                \(Self.sumExpr("CASE WHEN cached_input_tokens IS NOT NULL THEN MAX(0, cached_input_tokens) ELSE 0 END", asReal: asReal)),
                \(Self.sumExpr(Self.visibleOutputExprSQL, asReal: asReal)),
                \(Self.sumExpr("MAX(0, reasoning_tokens)", asReal: asReal)),
                \(Self.sumExpr("(CASE WHEN input_reported != 0 THEN input_tokens ELSE 0 END) + output_tokens", asReal: asReal)) AS total_sum,
                COUNT(*)
            FROM usage_buckets\(whereClause)
            GROUP BY \(groupByClause)
            ORDER BY \(orderByClause)
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        guard bind(bindings, to: statement) else { return nil }
        var result: [UsageCostGroup] = []
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return result }
            guard status == SQLITE_ROW else { return nil }
            guard let source = text(statement, 1).flatMap(SourceMode.init(rawValue:)) else { continue }
            result.append(UsageCostGroup(
                groupKey: text(statement, 0) ?? "",
                source: source,
                model: text(statement, 2) ?? "",
                uncachedInput: clampedInt64(statement, 3),
                cachedInput: clampedInt64(statement, 4),
                visibleOutput: clampedInt64(statement, 5),
                reasoning: clampedInt64(statement, 6),
                total: clampedInt64(statement, 7),
                count: Int(sqlite3_column_int64(statement, 8))
            ))
        }
    }

    func usagePage(query: UsageQuery = .init(),
                   sort: UsageSort = .init(),
                   page: HistoryPageRequest = .init()) -> HistoryPageResult<UsageBucket> {
        let limit = max(0, page.limit)
        let offset = max(0, page.offset)
        let emptyPage = HistoryPageResult<UsageBucket>(items: [], offset: offset, limit: limit, hasMore: false)
        return withReadConnection(fallback: emptyPage) { db in
            queryUsagePage(db: db, query: query, sort: sort, limit: limit, offset: offset)
        }
    }

    private func queryUsagePage(db: OpaquePointer,
                                query: UsageQuery,
                                sort: UsageSort,
                                limit: Int,
                                offset: Int) -> HistoryPageResult<UsageBucket> {
        let (whereClause, queryBindings) = usageWhereClause(for: query)
        let dir = sort.direction == .ascending ? "ASC" : "DESC"
        let orderBy: String
        switch sort.column {
        case .time:
            orderBy = "bucket_start \(dir), source ASC, scope ASC, model ASC, bucket_kind ASC"
        case .source:
            orderBy = "source \(dir), bucket_start DESC, scope ASC, model ASC, bucket_kind ASC"
        case .model:
            orderBy = "model \(dir), bucket_start DESC, source ASC, scope ASC, bucket_kind ASC"
        case .project:
            orderBy = "NULLIF(project, '') \(dir) NULLS LAST, bucket_start DESC, source ASC, scope ASC, model ASC, bucket_kind ASC"
        case .input:
            orderBy = "(CASE WHEN input_reported != 0 THEN input_tokens ELSE NULL END) \(dir) NULLS LAST, bucket_start DESC, source ASC, scope ASC, model ASC, bucket_kind ASC"
        case .cached:
            orderBy = "cached_input_tokens \(dir) NULLS LAST, bucket_start DESC, source ASC, scope ASC, model ASC, bucket_kind ASC"
        case .output:
            orderBy = "output_tokens \(dir), bucket_start DESC, source ASC, scope ASC, model ASC, bucket_kind ASC"
        case .reasoning:
            orderBy = "(CASE WHEN reasoning_tokens > 0 THEN reasoning_tokens ELSE NULL END) \(dir) NULLS LAST, bucket_start DESC, source ASC, scope ASC, model ASC, bucket_kind ASC"
        case .total:
            orderBy = "((CASE WHEN input_reported != 0 THEN input_tokens ELSE 0 END) + output_tokens) \(dir), bucket_start DESC, source ASC, scope ASC, model ASC, bucket_kind ASC"
        }
        let sql = """
            SELECT source, scope, model, bucket_kind, bucket_start, input_tokens,
                   input_reported, cached_input_tokens, output_tokens, reasoning_tokens,
                   total_tokens, complete, project
            FROM usage_buckets\(whereClause)
            ORDER BY \(orderBy)
            LIMIT ? OFFSET ?
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            return HistoryPageResult(items: [], offset: offset, limit: limit, hasMore: false)
        }
        defer { sqlite3_finalize(statement) }
        let bindings = queryBindings + [.integer(Int64(limit + 1)), .integer(Int64(offset))]
        guard bind(bindings, to: statement) else {
            return HistoryPageResult(items: [], offset: offset, limit: limit, hasMore: false)
        }
        var rows: [UsageBucket] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let bucket = readUsageBucket(statement) { rows.append(bucket) }
        }
        let hasMore = rows.count > limit
        let items = hasMore ? Array(rows.prefix(limit)) : rows
        return HistoryPageResult(items: items, offset: offset, limit: limit, hasMore: hasMore)
    }

    func todayUsageTotal(now: Date = Date(), calendar: Calendar = .current) -> TodayUsageTotal {
        let dayStart = calendar.startOfDay(for: now)
        let nextDay = calendar.date(byAdding: .day, value: 1, to: dayStart)
        let summary = usageSummary(query: UsageQuery(from: dayStart, to: nextDay))
        return TodayUsageTotal(
            dayStart: dayStart,
            total: summary.total,
            input: summary.input,
            cachedInput: summary.cachedInput,
            output: summary.output,
            reasoning: summary.reasoning,
            count: summary.count
        )
    }

    func availableSources() -> AvailableSources {
        withReadConnection(fallback: .empty) { db in
            func readSources(table: String) -> Set<SourceMode> {
                var statement: OpaquePointer?
                guard sqlite3_prepare_v2(db, "SELECT DISTINCT source FROM \(table)", -1, &statement, nil) == SQLITE_OK else {
                    return []
                }
                defer { sqlite3_finalize(statement) }
                var sources: Set<SourceMode> = []
                while sqlite3_step(statement) == SQLITE_ROW {
                    if let source = text(statement, 0).flatMap(SourceMode.init(rawValue:)), source != .auto {
                        sources.insert(source)
                    }
                }
                return sources
            }
            return AvailableSources(
                speed: readSources(table: "speed_samples"),
                usage: readSources(table: "usage_buckets")
            )
        }
    }

    func databaseStats() -> DatabaseStats {
        func fileBytes(_ filePath: String) -> Int64 {
            let attributes = try? FileManager.default.attributesOfItem(atPath: filePath)
            return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        }
        // Measure file sizes before querying SQLite so WAL/SHM bytes are observed accurately.
        let mainBytes = fileBytes(path)
        let walBytes = fileBytes(path + "-wal")
        let shmBytes = fileBytes(path + "-shm")

        let fallback = DatabaseStats(
            path: path,
            mainFileBytes: mainBytes,
            walFileBytes: walBytes,
            shmFileBytes: shmBytes,
            speedSampleCount: 0,
            usageBucketCount: 0,
            checkpointCount: 0,
            earliestSpeedAt: nil,
            latestSpeedAt: nil,
            earliestUsageAt: nil,
            latestUsageAt: nil
        )

        return withReadConnection(fallback: fallback) { db in
            func readTableSpan(_ sql: String) -> (count: Int, earliest: Date?, latest: Date?) {
                var statement: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                    return (0, nil, nil)
                }
                defer { sqlite3_finalize(statement) }
                guard sqlite3_step(statement) == SQLITE_ROW else { return (0, nil, nil) }
                let count = Int(sqlite3_column_int64(statement, 0))
                guard count > 0 else { return (0, nil, nil) }
                let earliest = optionalDouble(statement, 1).map { Date(timeIntervalSince1970: $0) }
                let latest = optionalDouble(statement, 2).map { Date(timeIntervalSince1970: $0) }
                return (count, earliest, latest)
            }

            let speed = readTableSpan("SELECT COUNT(*), MIN(completed_at), MAX(completed_at) FROM speed_samples")
            let usage = readTableSpan("SELECT COUNT(*), MIN(bucket_start), MAX(bucket_start) FROM usage_buckets")
            var checkpointCount = 0
            var cpStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM ingest_checkpoints", -1, &cpStmt, nil) == SQLITE_OK {
                defer { sqlite3_finalize(cpStmt) }
                if sqlite3_step(cpStmt) == SQLITE_ROW {
                    checkpointCount = Int(sqlite3_column_int64(cpStmt, 0))
                }
            }

            return DatabaseStats(
                path: path,
                mainFileBytes: mainBytes,
                walFileBytes: walBytes,
                shmFileBytes: shmBytes,
                speedSampleCount: speed.count,
                usageBucketCount: usage.count,
                checkpointCount: checkpointCount,
                earliestSpeedAt: speed.earliest,
                latestSpeedAt: speed.latest,
                earliestUsageAt: usage.earliest,
                latestUsageAt: usage.latest
            )
        }
    }

    func checkpointSummaries() -> [SourceCheckpointSummary] {
        withReadConnection(fallback: []) { db in
            let sql = """
                SELECT source,
                       COUNT(*),
                       SUM(CASE WHEN complete != 0 THEN 1 ELSE 0 END),
                       SUM(CASE WHEN complete = 0 THEN 1 ELSE 0 END),
                       MAX(updated_at)
                FROM ingest_checkpoints
                GROUP BY source
                ORDER BY source ASC
                """
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(statement) }
            var result: [SourceCheckpointSummary] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let source = text(statement, 0) else { continue }
                result.append(SourceCheckpointSummary(
                    source: source,
                    totalCount: Int(sqlite3_column_int64(statement, 1)),
                    completeCount: Int(sqlite3_column_int64(statement, 2)),
                    incompleteCount: Int(sqlite3_column_int64(statement, 3)),
                    latestUpdatedAt: optionalDouble(statement, 4).map { Date(timeIntervalSince1970: $0) }
                ))
            }
            return result
        }
    }

    func distinctUsageProjects(sources: Set<SourceMode>? = nil,
                               from: Date? = nil,
                               to: Date? = nil,
                               model: String? = nil) -> (projects: [String], hasUnclassified: Bool) {
        withReadConnection(fallback: ([], false)) { db in
            let (whereClause, bindings) = usageWhereClause(
                for: UsageQuery(sources: sources, from: from, to: to, model: model)
            )
            let sql = "SELECT DISTINCT NULLIF(project, '') AS proj_key FROM usage_buckets\(whereClause) ORDER BY proj_key ASC NULLS LAST"
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return ([], false) }
            defer { sqlite3_finalize(statement) }
            guard bind(bindings, to: statement) else { return ([], false) }
            var projects: [String] = []
            var hasUnclassified = false
            while sqlite3_step(statement) == SQLITE_ROW {
                if sqlite3_column_type(statement, 0) == SQLITE_NULL {
                    hasUnclassified = true
                } else if let project = text(statement, 0), !project.isEmpty {
                    projects.append(project)
                }
            }
            return (projects, hasUnclassified)
        }
    }

    func distinctUsageModels(sources: Set<SourceMode>? = nil,
                             from: Date? = nil,
                             to: Date? = nil,
                             projectFilter: UsageProjectFilter = .all) -> [String] {
        withReadConnection(fallback: []) { db in
            let (whereClause, bindings) = usageWhereClause(
                for: UsageQuery(sources: sources, from: from, to: to, projectFilter: projectFilter)
            )
            let sql = "SELECT DISTINCT model FROM usage_buckets\(whereClause) ORDER BY model"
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
    }

    func checkpoints(source: String) -> [String: IngestCheckpoint] {
        withReadConnection(fallback: [:]) { db in
            var statement: OpaquePointer?
            let sql = """
                SELECT location, progress, parser_version, complete, updated_at
                FROM ingest_checkpoints
                WHERE source = ?
                """
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return [:] }
            defer { sqlite3_finalize(statement) }
            guard bind([.text(source)], to: statement) else { return [:] }
            var result: [String: IngestCheckpoint] = [:]
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let location = text(statement, 0) else { continue }
                result[location] = IngestCheckpoint(
                    source: source,
                    location: location,
                    progress: text(statement, 1) ?? "",
                    parserVersion: text(statement, 2) ?? "",
                    complete: sqlite3_column_int(statement, 3) != 0,
                    updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 4))
                )
            }
            return result
        }
    }

    func checkpoint(source: String, location: String) -> IngestCheckpoint? {
        withReadConnection(fallback: nil) { db in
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
    }

    /// Intended to be passed to `commit(_:)` together with the parsed data.
    func saveCheckpointStatement(_ checkpoint: IngestCheckpoint) -> (OpaquePointer) -> Bool {
        saveCheckpointsStatement([checkpoint])
    }

    /// Reuses a single prepared statement to upsert a batch of checkpoints in one transaction.
    func saveCheckpointsStatement(_ checkpoints: [IngestCheckpoint]) -> (OpaquePointer) -> Bool {
        { db in
            guard !checkpoints.isEmpty else { return true }
            var statement: OpaquePointer?
            let sql = """
                INSERT OR REPLACE INTO ingest_checkpoints
                    (source, location, progress, parser_version, complete, updated_at)
                VALUES (?, ?, ?, ?, ?, ?)
                """
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return false }
            defer { sqlite3_finalize(statement) }
            for checkpoint in checkpoints {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
                let values: [Bind] = [.text(checkpoint.source), .text(checkpoint.location),
                    .text(checkpoint.progress), .text(checkpoint.parserVersion),
                    .integer(checkpoint.complete ? 1 : 0), .real(checkpoint.updatedAt.timeIntervalSince1970)]
                guard self.bind(values, to: statement) && sqlite3_step(statement) == SQLITE_DONE else { return false }
            }
            return true
        }
    }

    static func digest(_ value: String) -> String {
        HermesReader.digest(value)
    }

    private enum Bind {
        case text(String)
        case optionalText(String?)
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
            case .optionalText(let text):
                if let text {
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
                } else {
                    status = sqlite3_bind_null(statement, position)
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

    private static let basisGroupCaseSQL = """
        CASE
            WHEN basis IN ('stream', 'stream-estimate') THEN 'streaming'
            WHEN basis IN ('e2e', 'hook-e2e', 'log-e2e') THEN 'endToEnd'
            WHEN basis = 'turn' THEN 'wholeTurn'
            ELSE NULL
        END
        """

    static func sqlSafeSourceInPredicate(_ rawValues: [String]) -> String? {
        let safeValues = rawValues.filter { value in
            !value.isEmpty && value.unicodeScalars.allSatisfy { scalar in
                (scalar >= "a" && scalar <= "z")
                    || (scalar >= "A" && scalar <= "Z")
                    || (scalar >= "0" && scalar <= "9")
                    || scalar == "_" || scalar == "-"
            }
        }
        guard !safeValues.isEmpty else { return nil }
        return "source IN (" + safeValues.map { "'\($0)'" }.joined(separator: ", ") + ")"
    }

    static let cacheDenominatorExprSQL: String = {
        let separateClause = sqlSafeSourceInPredicate(SourceRegistry.separateCacheSourceRawValues)
            .map { "                    WHEN \($0) THEN MAX(0, input_tokens) + MAX(0, cached_input_tokens)\n" } ?? ""
        return """
            CASE
                WHEN input_reported != 0 AND cached_input_tokens IS NOT NULL THEN
                    CASE
            \(separateClause)                    WHEN cached_input_tokens > input_tokens THEN MAX(0, input_tokens) + MAX(0, cached_input_tokens)
                        ELSE MAX(0, input_tokens)
                    END
                ELSE 0
            END
            """
    }()

    static let reasoningDenominatorExprSQL: String = {
        let separateCondition = sqlSafeSourceInPredicate(SourceRegistry.separateReasoningSourceRawValues)
            .map { "\($0) OR " } ?? ""
        return """
            CASE
                WHEN \(separateCondition)reasoning_tokens > output_tokens THEN MAX(0, output_tokens) + MAX(0, reasoning_tokens)
                ELSE MAX(0, output_tokens)
            END
            """
    }()

    static let uncachedInputExprSQL: String = {
        let separateClause = sqlSafeSourceInPredicate(SourceRegistry.separateCacheSourceRawValues)
            .map { "                WHEN \($0) THEN MAX(0, input_tokens)\n" } ?? ""
        return """
            CASE
                WHEN input_reported = 0 THEN 0
                WHEN cached_input_tokens IS NULL THEN MAX(0, input_tokens)
            \(separateClause)                WHEN cached_input_tokens > input_tokens THEN MAX(0, input_tokens)
                ELSE MAX(0, input_tokens) - MAX(0, cached_input_tokens)
            END
            """
    }()

    static let visibleOutputExprSQL: String = {
        let separateCondition = sqlSafeSourceInPredicate(SourceRegistry.separateReasoningSourceRawValues)
            .map { "\($0) OR " } ?? ""
        return """
            CASE
                WHEN \(separateCondition)reasoning_tokens > output_tokens THEN MAX(0, output_tokens)
                ELSE MAX(0, output_tokens) - MAX(0, reasoning_tokens)
            END
            """
    }()

    private static func sumExpr(_ expression: String, asReal: Bool) -> String {
        asReal ? "SUM(CAST((\(expression)) AS REAL))" : "SUM(\(expression))"
    }

    private static func date(fromDayKey dayKey: String, calendar: Calendar) -> Date? {
        let parts = dayKey.split(separator: "-")
        guard parts.count == 3,
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              let day = Int(parts[2]) else { return nil }
        var components = DateComponents()
        components.calendar = calendar
        components.timeZone = calendar.timeZone
        components.year = year
        components.month = month
        components.day = day
        return calendar.date(from: components)
    }

    private func speedWhereClause(for query: SpeedHistoryQuery) -> (clause: String, bindings: [Bind]) {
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
        let clause = conditions.isEmpty ? "" : " WHERE " + conditions.joined(separator: " AND ")
        return (clause, bindings)
    }

    private func usageWhereClause(for query: UsageQuery) -> (clause: String, bindings: [Bind]) {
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
        switch query.projectFilter {
        case .all:
            break
        case .project(let project):
            let normalized = ProjectPathNormalizer.normalize(project) ?? project
            conditions.append("project = ?")
            bindings.append(.text(normalized))
        case .unclassified:
            conditions.append("(project IS NULL OR project = '')")
        }
        let clause = conditions.isEmpty ? "" : " WHERE " + conditions.joined(separator: " AND ")
        return (clause, bindings)
    }

    private func readSpeedSample(_ statement: OpaquePointer?) -> SpeedHistorySample? {
        guard let source = text(statement, 0).flatMap({ SourceMode(rawValue: $0) }),
              let id = text(statement, 1),
              let basis = text(statement, 6).flatMap({ SpeedHistorySample.Basis(rawValue: $0) }) else { return nil }
        let first = sqlite3_column_type(statement, 8) == SQLITE_NULL ? nil : sqlite3_column_double(statement, 8)
        let sample = SpeedHistorySample(
            source: source, sampleID: id,
            completedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 2)),
            output: sqlite3_column_int64(statement, 3),
            duration: sqlite3_column_double(statement, 4),
            speed: sqlite3_column_double(statement, 5),
            basis: basis, model: text(statement, 7) ?? "", firstToken: first)
        return sample.isValid ? sample : nil
    }

    private func readUsageBucket(_ statement: OpaquePointer?) -> UsageBucket? {
        guard let source = text(statement, 0).flatMap({ SourceMode(rawValue: $0) }),
              let scope = text(statement, 1),
              let kind = text(statement, 3).flatMap({ UsageBucket.Kind(rawValue: $0) }) else { return nil }
        func optionalInt(_ column: Int32) -> Int64? {
            sqlite3_column_type(statement, column) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, column)
        }
        let project: String?
        if sqlite3_column_type(statement, 12) == SQLITE_NULL {
            project = nil
        } else {
            project = ProjectPathNormalizer.normalize(text(statement, 12))
        }
        let bucket = UsageBucket(
            source: source, scope: scope, model: text(statement, 2) ?? "",
            kind: kind, start: Date(timeIntervalSince1970: sqlite3_column_double(statement, 4)),
            input: sqlite3_column_int64(statement, 5),
            inputReported: sqlite3_column_int(statement, 6) != 0,
            cachedInput: optionalInt(7), output: sqlite3_column_int64(statement, 8),
            reasoning: sqlite3_column_int64(statement, 9),
            total: optionalInt(10).flatMap { $0 > 0 ? $0 : nil },
            complete: sqlite3_column_int(statement, 11) != 0,
            project: project)
        return bucket.isValid ? bucket : nil
    }

    private func clampedInt64(_ statement: OpaquePointer?, _ column: Int32) -> Int64 {
        switch sqlite3_column_type(statement, column) {
        case SQLITE_NULL:
            return 0
        case SQLITE_INTEGER:
            return sqlite3_column_int64(statement, column)
        case SQLITE_FLOAT:
            let value = sqlite3_column_double(statement, column)
            guard value.isFinite else {
                if value.isNaN { return 0 }
                return value > 0 ? .max : .min
            }
            if value >= Double(Int64.max) { return .max }
            if value <= Double(Int64.min) { return .min }
            return Int64(value)
        default:
            return sqlite3_column_int64(statement, column)
        }
    }

    private func optionalDouble(_ statement: OpaquePointer?, _ column: Int32) -> Double? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
        let value = sqlite3_column_double(statement, column)
        return value.isFinite ? value : nil
    }

    private func text(_ statement: OpaquePointer?, _ column: Int32) -> String? {
        guard let pointer = sqlite3_column_text(statement, column) else { return nil }
        let count = Int(sqlite3_column_bytes(statement, column))
        guard count > 0 else { return "" }
        return String(decoding: UnsafeBufferPointer(start: pointer, count: count), as: UTF8.self)
    }
}
