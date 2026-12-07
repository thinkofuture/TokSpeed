import Foundation
import SQLite3

// MARK: - Goose Home Discovery & Desktop Detection

enum GooseHome {
    static let desktopBundleIDs: Set<String> = ["com.electron.goose", "com.block.goose"]

    /// Returns candidate Goose `sessions/` directories in priority order:
    /// 1. `${GOOSE_PATH_ROOT}/data/sessions` when `GOOSE_PATH_ROOT` is set
    /// 2. `~/.local/share/goose/sessions`
    /// 3. `~/Library/Application Support/Block/goose/data/sessions`
    static func sessionsDirectories(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String = NSHomeDirectory()
    ) -> [String] {
        if let root = environment["GOOSE_PATH_ROOT"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !root.isEmpty {
            let expanded = (root as NSString).expandingTildeInPath
            return [(expanded as NSString).appendingPathComponent("data/sessions")]
        }
        return [
            (home as NSString).appendingPathComponent(".local/share/goose/sessions"),
            (home as NSString).appendingPathComponent("Library/Application Support/Block/goose/data/sessions")
        ]
    }

    /// Pure-Foundation desktop bundle check used by `SourceRegistry` `customDetector`
    /// (zero AppKit imports). Checks Launch Services (`context.applicationURL`) for
    /// `com.block.goose` and `com.electron.goose` (excluding `.Trash`), and traverses
    /// `context.applicationDirectories` (`/Applications`, `~/Applications`, or test-injected
    /// directories) for `Goose.app` or any `.app` bundle matching those bundle IDs with a
    /// valid executable binary. Never treats `~/.config/goose` or `~/.local/share/goose`
    /// as an installation.
    static func isDesktopAppInstalled(context: InstallDetectionContext) -> Bool {
        for bundleID in desktopBundleIDs.sorted() {
            if let url = context.applicationURL(bundleID),
               isValidAppBundle(at: url, context: context) {
                return true
            }
        }
        for appDir in context.applicationDirectories {
            let gooseAppURL = URL(fileURLWithPath: appDir).appendingPathComponent("Goose.app")
            if isValidAppBundle(at: gooseAppURL, context: context) {
                return true
            }
            guard let entries = try? context.fileManager.contentsOfDirectory(atPath: appDir) else {
                continue
            }
            for entry in entries where entry.hasSuffix(".app") {
                let appURL = URL(fileURLWithPath: appDir).appendingPathComponent(entry)
                guard !appURL.pathComponents.contains(".Trash"),
                      let bundle = Bundle(url: appURL),
                      let bundleID = bundle.bundleIdentifier,
                      desktopBundleIDs.contains(bundleID),
                      let execPath = bundle.executableURL?.path,
                      context.executable(execPath) else {
                    continue
                }
                return true
            }
        }
        return false
    }

    private static func isValidAppBundle(at url: URL, context: InstallDetectionContext) -> Bool {
        guard !url.pathComponents.contains(".Trash"),
              let bundle = Bundle(url: url),
              let execPath = bundle.executableURL?.path else {
            return false
        }
        return context.executable(execPath)
    }
}

// MARK: - Goose Shared Parser (SQLite sessions.db + Legacy *.jsonl)

enum GooseParser {
    static let maxHeaderLineBytes = 4 * 1024 * 1024
    static let defaultReadChunkBytes = 64 * 1024
    static let defaultBusyTimeoutMs: Int32 = 250
    private static let minEpochSeconds: Double = 946_684_800 // 2000-01-01T00:00:00Z
    private static let maxEpochSeconds: Double = 4_102_444_800 // 2100-01-01T00:00:00Z

    struct DiscoveredDatabase: Equatable {
        let directory: String
        let path: String
        let stamp: SQLiteDatabaseStamp
    }

    struct DiscoveredLegacyFile: Equatable {
        let directory: String
        let path: String
        let stamp: LocalFileStamp

        var modifiedAt: Date {
            Date(timeIntervalSince1970: Double(stamp.modifiedSeconds) + Double(stamp.modifiedNanos) / 1e9)
        }
    }

    struct DiscoveredStores: Equatable {
        let databases: [DiscoveredDatabase]
        let legacyFiles: [DiscoveredLegacyFile]

        var isEmpty: Bool { databases.isEmpty && legacyFiles.isEmpty }
    }

    struct ParsedDatabase: Equatable {
        let sessionIDs: Set<String>
        let latestSessionID: String
        let latestModel: String
        let latestActivityAt: Date?
        let buckets: [UsageBucket]
    }

    enum SQLiteParseOutcome: Equatable {
        case success(ParsedDatabase)
        case missingTable
        case error(String)
    }

    enum SessionIDsOutcome: Equatable {
        case success(Set<String>)
        case missingTable
        case error(String)
    }

    struct ParsedLegacySession: Equatable {
        let sessionID: String
        let latestModel: String
        let activityAt: Date?
        let bucket: UsageBucket?
    }

    static func discoverStores(in directories: [String]) -> DiscoveredStores {
        let fm = FileManager.default
        var seenDB = Set<String>()
        var seenLegacy = Set<String>()
        var databases: [DiscoveredDatabase] = []
        var legacyFiles: [DiscoveredLegacyFile] = []

        for dir in directories {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else { continue }
            let canonicalDir = URL(fileURLWithPath: dir).resolvingSymlinksInPath().path

            let dbPath = (dir as NSString).appendingPathComponent("sessions.db")
            if let dbStamp = SQLiteDatabaseStamp(dbPath) {
                let canonicalDB = URL(fileURLWithPath: dbPath).resolvingSymlinksInPath().path
                if seenDB.insert(canonicalDB).inserted {
                    databases.append(DiscoveredDatabase(directory: canonicalDir, path: dbPath, stamp: dbStamp))
                }
            }

            if let entries = try? fm.contentsOfDirectory(atPath: dir) {
                for entry in entries where !entry.hasPrefix(".") && entry.hasSuffix(".jsonl") {
                    let fullPath = (dir as NSString).appendingPathComponent(entry)
                    guard let stamp = LocalFileStamp(fullPath) else { continue }
                    let canonicalFile = URL(fileURLWithPath: fullPath).resolvingSymlinksInPath().path
                    if seenLegacy.insert(canonicalFile).inserted {
                        legacyFiles.append(DiscoveredLegacyFile(directory: canonicalDir, path: fullPath, stamp: stamp))
                    }
                }
            }
        }

        return DiscoveredStores(databases: databases, legacyFiles: legacyFiles)
    }

    /// Reads Goose `sessions.db` strictly read-only (`SQLITE_OPEN_READONLY`) inside a
    /// read-only transaction, dynamically probing columns with `PRAGMA table_info(sessions)`
    /// to support multiple Goose schema revisions without failing on missing optional columns.
    static func parseSQLiteDatabase(
        at path: String,
        busyTimeoutMs: Int32 = defaultBusyTimeoutMs
    ) -> SQLiteParseOutcome {
        var handle: OpaquePointer?
        let openRC = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY, nil)
        guard openRC == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close_v2(handle) }
            return .error("Unable to open Goose database (code \(openRC))")
        }
        defer { sqlite3_close_v2(db) }
        sqlite3_busy_timeout(db, max(0, busyTimeoutMs))

        let beginRC = sqlite3_exec(db, "BEGIN", nil, nil, nil)
        guard beginRC == SQLITE_OK else {
            return .error("Goose database busy or locked on BEGIN (code \(beginRC))")
        }
        defer { _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }

        switch checkSessionsTable(db) {
        case .missing:
            return .missingTable
        case .error(let msg):
            return .error(msg)
        case .present:
            break
        }

        let columnsResult = inspectSessionsColumns(db)
        let columns: Set<String>
        switch columnsResult {
        case .success(let cols):
            columns = cols
        case .error(let msg):
            return .error(msg)
        }

        guard columns.contains("id") else {
            return .missingTable
        }

        func col(_ name: String) -> String {
            columns.contains(name) ? "\"\(name)\"" : "NULL"
        }

        let sql = """
            SELECT \(col("id")),
                   \(col("accumulated_input_tokens")),
                   \(col("accumulated_output_tokens")),
                   \(col("accumulated_total_tokens")),
                   \(col("accumulated_cache_read_tokens")),
                   \(col("accumulated_cache_write_tokens")),
                   \(col("input_tokens")),
                   \(col("output_tokens")),
                   \(col("working_dir")),
                   \(col("model_config_json")),
                   \(col("provider_name")),
                   \(col("created_at")),
                   \(col("updated_at"))
            FROM sessions
            WHERE id IS NOT NULL
            """

        var stmt: OpaquePointer?
        let prepRC = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prepRC == SQLITE_OK, let stmt else {
            return .error("Failed to prepare Goose sessions query (code \(prepRC))")
        }
        defer { sqlite3_finalize(stmt) }

        var sessionIDs = Set<String>()
        var bucketsByScope: [String: UsageBucket] = [:]
        var scopeOrder: [String] = []

        var latestSessionID = ""
        var latestModel = ""
        var latestActivityAt: Date?

        while true {
            let stepRC = sqlite3_step(stmt)
            if stepRC == SQLITE_ROW {
                guard let rawID = columnText(stmt, 0)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !rawID.isEmpty else {
                    continue
                }
                sessionIDs.insert(rawID)

                let accInput = optionalSQLiteInt64(stmt, 1)
                let accOutput = optionalSQLiteInt64(stmt, 2)
                let cacheRead = optionalSQLiteInt64(stmt, 4)
                let cacheWrite = optionalSQLiteInt64(stmt, 5)
                let snapInput = optionalSQLiteInt64(stmt, 6)
                let snapOutput = optionalSQLiteInt64(stmt, 7)

                let workingDir = columnText(stmt, 8)
                let modelConfigJSON = columnText(stmt, 9)
                let createdAt = parseSQLiteTimestamp(stmt, 11)
                let updatedAt = parseSQLiteTimestamp(stmt, 12)

                let model = extractModelName(fromModelConfigJSON: modelConfigJSON) ?? ""
                let activityAt = updatedAt ?? createdAt

                if let activityAt {
                    let isNewer: Bool
                    if let currentLatest = latestActivityAt {
                        isNewer = activityAt > currentLatest ||
                            (activityAt == currentLatest && rawID > latestSessionID)
                    } else {
                        isNewer = true
                    }
                    if isNewer {
                        latestActivityAt = activityAt
                        latestSessionID = rawID
                        if !model.isEmpty {
                            latestModel = model
                        }
                    } else if latestModel.isEmpty && !model.isEmpty {
                        latestModel = model
                    }
                } else if latestSessionID.isEmpty {
                    latestSessionID = rawID
                    if !model.isEmpty { latestModel = model }
                }

                // Prefer accumulated_* counters strictly; fall back to snapshot input_tokens/output_tokens
                // ONLY when BOTH accumulated_input_tokens and accumulated_output_tokens are NULL.
                let inputOpt: Int64?
                let outputOpt: Int64?
                if accInput != nil || accOutput != nil {
                    inputOpt = accInput
                    outputOpt = accOutput
                } else {
                    inputOpt = snapInput
                    outputOpt = snapOutput
                }

                let input = max(0, inputOpt ?? 0)
                let inputReported = (inputOpt != nil)
                let output = max(0, outputOpt ?? 0)
                guard input > 0 || output > 0 else { continue }

                // Must use immutable `created_at` for primary key stability; never use mutable
                // `updated_at` or file `mtime` as `bucket_start` so growing sessions upsert in place.
                guard let bucketStart = createdAt else { continue }

                let cachedInput: Int64?
                if cacheRead != nil || cacheWrite != nil {
                    cachedInput = clampedAdd(max(0, cacheRead ?? 0), max(0, cacheWrite ?? 0))
                } else {
                    cachedInput = nil
                }

                let scope = "goose:session:\(rawID)"
                let project = ProjectPathNormalizer.normalize(workingDir)
                let bucket = UsageBucket(
                    source: .goose,
                    scope: scope,
                    model: model,
                    kind: .summary,
                    start: bucketStart,
                    input: input,
                    inputReported: inputReported,
                    cachedInput: cachedInput,
                    output: output,
                    reasoning: 0,
                    total: nil,
                    complete: true,
                    project: project
                )
                guard bucket.isValid else { continue }
                mergeBucket(bucket, key: scope, into: &bucketsByScope, order: &scopeOrder)
            } else if stepRC == SQLITE_DONE {
                break
            } else {
                return .error("SQLite error while scanning Goose sessions (code \(stepRC))")
            }
        }

        let buckets = scopeOrder.compactMap { bucketsByScope[$0] }
        return .success(ParsedDatabase(
            sessionIDs: sessionIDs,
            latestSessionID: latestSessionID,
            latestModel: latestModel,
            latestActivityAt: latestActivityAt,
            buckets: buckets
        ))
    }

    /// Lightweight read-only query of all session IDs in `sessions.db`, used to prevent
    /// legacy `*.jsonl` double-counting even when `sessions.db` itself is already up to date.
    static func readSessionIDs(
        at path: String,
        busyTimeoutMs: Int32 = defaultBusyTimeoutMs
    ) -> SessionIDsOutcome {
        var handle: OpaquePointer?
        let openRC = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY, nil)
        guard openRC == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close_v2(handle) }
            return .error("Unable to open Goose database for ID lookup (code \(openRC))")
        }
        defer { sqlite3_close_v2(db) }
        sqlite3_busy_timeout(db, max(0, busyTimeoutMs))

        let beginRC = sqlite3_exec(db, "BEGIN", nil, nil, nil)
        guard beginRC == SQLITE_OK else {
            return .error("Goose database busy on ID lookup (code \(beginRC))")
        }
        defer { _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }

        switch checkSessionsTable(db) {
        case .missing:
            return .missingTable
        case .error(let msg):
            return .error(msg)
        case .present:
            break
        }

        var stmt: OpaquePointer?
        let prepRC = sqlite3_prepare_v2(db, "SELECT id FROM sessions WHERE id IS NOT NULL", -1, &stmt, nil)
        guard prepRC == SQLITE_OK, let stmt else {
            return .error("Failed to prepare Goose session ID query (code \(prepRC))")
        }
        defer { sqlite3_finalize(stmt) }

        var ids = Set<String>()
        while true {
            let stepRC = sqlite3_step(stmt)
            if stepRC == SQLITE_ROW {
                if let raw = columnText(stmt, 0)?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                    ids.insert(raw)
                }
            } else if stepRC == SQLITE_DONE {
                break
            } else {
                return .error("SQLite error while reading Goose session IDs (code \(stepRC))")
            }
        }
        return .success(ids)
    }

    /// Parses only the header (first non-empty line) of a legacy Goose `*.jsonl` session file,
    /// strictly read-only and bounded by `maxLineBytes` to avoid loading large transcripts.
    static func parseLegacyJSONL(
        at path: String,
        maxLineBytes: Int = maxHeaderLineBytes,
        readChunkBytes: Int = defaultReadChunkBytes
    ) -> ParsedLegacySession? {
        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else {
            return nil
        }
        defer { try? handle.close() }

        let fallbackID = fallbackSessionID(fromPath: path)
        let chunkSize = max(1, readChunkBytes)
        var headerLine = Data()
        var foundFirstNonEmpty = false
        var oversized = false

        do {
            while true {
                guard let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty else {
                    break
                }
                var cursor = chunk.startIndex
                while cursor < chunk.endIndex {
                    let newline = chunk[cursor...].firstIndex(of: 0x0A)
                    let segmentEnd = newline ?? chunk.endIndex
                    let segment = chunk[cursor..<segmentEnd]

                    if !oversized {
                        if headerLine.count + segment.count > maxLineBytes {
                            headerLine.removeAll(keepingCapacity: false)
                            oversized = true
                        } else {
                            headerLine.append(segment)
                        }
                    }

                    if let nl = newline {
                        if oversized {
                            // Oversized first line -> skip entire legacy header cleanly.
                            return ParsedLegacySession(sessionID: fallbackID, latestModel: "", activityAt: nil, bucket: nil)
                        }
                        if headerLine.last == 0x0D { headerLine.removeLast() }
                        let hasContent = headerLine.contains { $0 != 0x20 && $0 != 0x09 }
                        if hasContent {
                            foundFirstNonEmpty = true
                            break
                        }
                        headerLine.removeAll(keepingCapacity: false)
                        cursor = nl + 1
                    } else {
                        cursor = chunk.endIndex
                    }
                }
                if foundFirstNonEmpty { break }
            }
        } catch {
            return nil
        }

        if oversized {
            return ParsedLegacySession(sessionID: fallbackID, latestModel: "", activityAt: nil, bucket: nil)
        }
        if headerLine.last == 0x0D { headerLine.removeLast() }
        guard !headerLine.isEmpty,
              let meta = (try? JSONSerialization.jsonObject(with: headerLine)) as? [String: Any] else {
            return ParsedLegacySession(sessionID: fallbackID, latestModel: "", activityAt: nil, bucket: nil)
        }

        let sessionID = nonEmptyString(meta["id"]) ?? fallbackID
        let project = ProjectPathNormalizer.normalize(
            (meta["working_dir"] as? String) ?? (meta["workingDir"] as? String)
        )
        let createdAt = parseAnyTimestamp(meta["created_at"]) ?? parseAnyTimestamp(meta["createdAt"])
        let updatedAt = parseAnyTimestamp(meta["updated_at"]) ?? parseAnyTimestamp(meta["updatedAt"])

        let model = extractModelName(fromDict: meta["model_config"] as? [String: Any])
            ?? extractModelName(fromModelConfigJSON: meta["model_config_json"] as? String)
            ?? nonEmptyString(meta["model_name"])
            ?? nonEmptyString(meta["model"])
            ?? ""

        let accInput = optionalJSONInt64(meta, "accumulated_input_tokens")
        let accOutput = optionalJSONInt64(meta, "accumulated_output_tokens")
        let cacheRead = optionalJSONInt64(meta, "accumulated_cache_read_tokens")
        let cacheWrite = optionalJSONInt64(meta, "accumulated_cache_write_tokens")
        let snapInput = optionalJSONInt64(meta, "input_tokens")
        let snapOutput = optionalJSONInt64(meta, "output_tokens")

        let inputOpt: Int64?
        let outputOpt: Int64?
        if accInput != nil || accOutput != nil {
            inputOpt = accInput
            outputOpt = accOutput
        } else {
            inputOpt = snapInput
            outputOpt = snapOutput
        }

        let input = max(0, inputOpt ?? 0)
        let inputReported = (inputOpt != nil)
        let output = max(0, outputOpt ?? 0)

        var bucket: UsageBucket?
        if (input > 0 || output > 0), let bucketStart = createdAt {
            let cachedInput: Int64?
            if cacheRead != nil || cacheWrite != nil {
                cachedInput = clampedAdd(max(0, cacheRead ?? 0), max(0, cacheWrite ?? 0))
            } else {
                cachedInput = nil
            }
            let candidate = UsageBucket(
                source: .goose,
                scope: "goose:session:\(sessionID)",
                model: model,
                kind: .summary,
                start: bucketStart,
                input: input,
                inputReported: inputReported,
                cachedInput: cachedInput,
                output: output,
                reasoning: 0,
                total: nil,
                complete: true,
                project: project
            )
            if candidate.isValid {
                bucket = candidate
            }
        }

        return ParsedLegacySession(
            sessionID: sessionID,
            latestModel: model,
            activityAt: updatedAt ?? createdAt,
            bucket: bucket
        )
    }

    // MARK: - SQLite & Parsing Helpers

    private enum TableCheck {
        case present
        case missing
        case error(String)
    }

    private enum ColumnsCheck {
        case success(Set<String>)
        case error(String)
    }

    private static func checkSessionsTable(_ db: OpaquePointer) -> TableCheck {
        var stmt: OpaquePointer?
        let sql = "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'sessions' LIMIT 1"
        let prepRC = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prepRC == SQLITE_OK, let stmt else {
            return .error("Failed to inspect Goose sqlite_master (code \(prepRC))")
        }
        defer { sqlite3_finalize(stmt) }
        let stepRC = sqlite3_step(stmt)
        switch stepRC {
        case SQLITE_ROW:
            return .present
        case SQLITE_DONE:
            return .missing
        default:
            return .error("SQLite error checking Goose sessions table (code \(stepRC))")
        }
    }

    private static func inspectSessionsColumns(_ db: OpaquePointer) -> ColumnsCheck {
        var stmt: OpaquePointer?
        let prepRC = sqlite3_prepare_v2(db, "PRAGMA table_info(sessions)", -1, &stmt, nil)
        guard prepRC == SQLITE_OK, let stmt else {
            return .error("Failed to inspect Goose sessions schema (code \(prepRC))")
        }
        defer { sqlite3_finalize(stmt) }
        var columns = Set<String>()
        while true {
            let stepRC = sqlite3_step(stmt)
            if stepRC == SQLITE_ROW {
                if let name = columnText(stmt, 1)?.lowercased(), !name.isEmpty {
                    columns.insert(name)
                }
            } else if stepRC == SQLITE_DONE {
                return .success(columns)
            } else {
                return .error("SQLite error inspecting Goose sessions schema (code \(stepRC))")
            }
        }
    }

    private static func optionalSQLiteInt64(_ stmt: OpaquePointer?, _ column: Int32) -> Int64? {
        switch sqlite3_column_type(stmt, column) {
        case SQLITE_NULL:
            return nil
        case SQLITE_INTEGER:
            return sqlite3_column_int64(stmt, column)
        case SQLITE_FLOAT:
            let val = sqlite3_column_double(stmt, column)
            guard val.isFinite else { return nil }
            if val >= Double(Int64.max) { return Int64.max }
            if val <= Double(Int64.min) { return Int64.min }
            return Int64(val.rounded(.towardZero))
        case SQLITE_TEXT:
            guard let text = columnText(stmt, column)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { return nil }
            if let i = Int64(text) { return i }
            if let d = Double(text), d.isFinite {
                if d >= Double(Int64.max) { return Int64.max }
                if d <= Double(Int64.min) { return Int64.min }
                return Int64(d.rounded(.towardZero))
            }
            return nil
        default:
            return nil
        }
    }

    private static func parseSQLiteTimestamp(_ stmt: OpaquePointer?, _ column: Int32) -> Date? {
        switch sqlite3_column_type(stmt, column) {
        case SQLITE_NULL:
            return nil
        case SQLITE_INTEGER:
            return dateFromNumericEpoch(Double(sqlite3_column_int64(stmt, column)))
        case SQLITE_FLOAT:
            return dateFromNumericEpoch(sqlite3_column_double(stmt, column))
        case SQLITE_TEXT:
            guard let text = columnText(stmt, column) else { return nil }
            return parseTimestampString(text)
        default:
            return nil
        }
    }

    private static func parseAnyTimestamp(_ value: Any?) -> Date? {
        if let text = nonEmptyString(value) {
            return parseTimestampString(text)
        }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            return dateFromNumericEpoch(number.doubleValue)
        }
        return nil
    }

    static func parseTimestampString(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let num = Double(trimmed), num.isFinite {
            return dateFromNumericEpoch(num)
        }

        if let direct = ISO8601DateParser.parse(trimmed) {
            return validatedDate(direct)
        }

        // Normalize SQLite `YYYY-MM-DD HH:MM:SS[.ffffff][±HH:MM|Z]` strings into RFC3339.
        var candidate = trimmed
        if candidate.count >= 19 {
            let idx10 = candidate.index(candidate.startIndex, offsetBy: 10)
            if candidate[idx10] == " " {
                candidate.replaceSubrange(idx10...idx10, with: "T")
            }
        }
        // Normalize trailing ` +00:00` / ` UTC` if present.
        if candidate.hasSuffix(" UTC") {
            candidate = String(candidate.dropLast(4)) + "Z"
        } else if let spaceIdx = candidate.lastIndex(of: " "), spaceIdx > candidate.startIndex {
            let suffix = String(candidate[candidate.index(after: spaceIdx)...])
            if suffix.hasPrefix("+") || suffix.hasPrefix("-") {
                candidate = String(candidate[..<spaceIdx]) + suffix
            }
        }

        // Append UTC `Z` when timezone designator is omitted (SQLite CURRENT_TIMESTAMP is UTC).
        let hasTimezone: Bool = {
            if candidate.hasSuffix("Z") || candidate.hasSuffix("z") { return true }
            guard let tIndex = candidate.firstIndex(of: "T") ?? candidate.firstIndex(of: "t") else { return false }
            let timePart = candidate[candidate.index(after: tIndex)...]
            return timePart.contains("+") || timePart.contains("-")
        }()
        if !hasTimezone {
            candidate += "Z"
        }

        if let parsed = ISO8601DateParser.parse(candidate) {
            return validatedDate(parsed)
        }

        // Clamp fractional seconds to 3 digits for RFC3339 variants with micro/nanoseconds
        // if the platform ISO8601DateFormatter rejected >3 fractional digits.
        if let dotIdx = candidate.firstIndex(of: ".") {
            var fracEnd = candidate.index(after: dotIdx)
            while fracEnd < candidate.endIndex && candidate[fracEnd].isNumber {
                fracEnd = candidate.index(after: fracEnd)
            }
            let frac = candidate[candidate.index(after: dotIdx)..<fracEnd]
            if frac.count > 3 {
                let truncated = String(candidate[..<dotIdx]) + "." + String(frac.prefix(3)) + String(candidate[fracEnd...])
                if let parsed = ISO8601DateParser.parse(truncated) {
                    return validatedDate(parsed)
                }
            }
        }

        return nil
    }

    private static func dateFromNumericEpoch(_ raw: Double) -> Date? {
        guard raw.isFinite, raw > 0 else { return nil }
        let seconds: Double
        if raw >= 100_000_000_000_000 { // microseconds
            seconds = raw / 1_000_000.0
        } else if raw >= 100_000_000_000 { // milliseconds
            seconds = raw / 1_000.0
        } else {
            seconds = raw
        }
        return validatedDate(Date(timeIntervalSince1970: seconds))
    }

    private static func validatedDate(_ date: Date) -> Date? {
        let sec = date.timeIntervalSince1970
        return (minEpochSeconds..<maxEpochSeconds).contains(sec) ? date : nil
    }

    static func extractModelName(fromModelConfigJSON raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        return extractModelName(fromDict: object)
    }

    private static func extractModelName(fromDict dict: [String: Any]?) -> String? {
        guard let dict else { return nil }
        for key in ["model_name", "model", "modelName"] {
            if let value = nonEmptyString(dict[key]) {
                return value
            }
        }
        if let nested = dict["model_config"] as? [String: Any] {
            for key in ["model_name", "model", "modelName"] {
                if let value = nonEmptyString(nested[key]) {
                    return value
                }
            }
        }
        return nil
    }

    private static func optionalJSONInt64(_ dict: [String: Any], _ key: String) -> Int64? {
        guard let raw = dict[key], !(raw is NSNull) else { return nil }
        guard let number = raw as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else {
            return nil
        }
        let d = number.doubleValue
        guard d.isFinite else { return nil }
        if d >= Double(Int64.max) { return Int64.max }
        if d <= Double(Int64.min) { return Int64.min }
        return Int64(d.rounded(.towardZero))
    }

    private static func nonEmptyString(_ value: Any?) -> String? {
        guard let raw = value as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func fallbackSessionID(fromPath path: String) -> String {
        let name = (path as NSString).lastPathComponent
        if name.hasSuffix(".jsonl") {
            let trimmed = String(name.dropLast(".jsonl".count))
            if !trimmed.isEmpty { return trimmed }
        }
        return name.isEmpty ? "session" : name
    }

    private static func mergeBucket(
        _ candidate: UsageBucket,
        key: String,
        into map: inout [String: UsageBucket],
        order: inout [String]
    ) {
        guard let existing = map[key] else {
            map[key] = candidate
            order.append(key)
            return
        }
        if candidate.quality >= existing.quality {
            map[key] = UsageBucket(
                source: candidate.source,
                scope: candidate.scope,
                model: existing.model.isEmpty ? candidate.model : existing.model,
                kind: candidate.kind,
                start: existing.start,
                input: candidate.input,
                inputReported: candidate.inputReported,
                cachedInput: candidate.cachedInput ?? existing.cachedInput,
                output: candidate.output,
                reasoning: candidate.reasoning,
                total: nil,
                complete: candidate.complete,
                project: candidate.project ?? existing.project
            )
        }
    }
}

// MARK: - Goose Diagnostic-Only Reader (Usage Only, No Fabricated Speed)

/// Goose `sessions.db` and legacy `*.jsonl` store cumulative session tokens only
/// without per-call response timing. This reader exposes read-only diagnostics
/// only and never emits fabricated speed samples.
final class GooseReader: SpeedSourceReader {
    let source: SourceMode = .goose

    private let directoriesProvider: () -> [String]
    private let busyTimeoutMs: Int32
    private var cachedSignature = ""

    private(set) var databaseReadCount = 0
    private(set) var legacyFileReadCount = 0
    private(set) var latestStorePath = ""
    private(set) var latestSessionID = ""
    private(set) var latestModel = ""
    private(set) var latestSessionCount = 0

    init(
        sessionsDirectories: [String]? = nil,
        busyTimeoutMs: Int32 = GooseParser.defaultBusyTimeoutMs
    ) {
        if let sessionsDirectories {
            self.directoriesProvider = { sessionsDirectories }
        } else {
            self.directoriesProvider = { GooseHome.sessionsDirectories() }
        }
        self.busyTimeoutMs = busyTimeoutMs
    }

    convenience init(
        sessionsDirectory: String,
        busyTimeoutMs: Int32 = GooseParser.defaultBusyTimeoutMs
    ) {
        self.init(sessionsDirectories: [sessionsDirectory], busyTimeoutMs: busyTimeoutMs)
    }

    init(
        sessionsDirectoriesProvider: @escaping () -> [String],
        busyTimeoutMs: Int32 = GooseParser.defaultBusyTimeoutMs
    ) {
        self.directoriesProvider = sessionsDirectoriesProvider
        self.busyTimeoutMs = busyTimeoutMs
    }

    var hasOnceData: Bool { !latestStorePath.isEmpty }

    func poll(forceScan: Bool, now: Date) {
        poll(now: now)
    }

    func poll(now: Date = Date()) {
        let stores = GooseParser.discoverStores(in: directoriesProvider())
        guard !stores.isEmpty else {
            cachedSignature = ""
            latestStorePath = ""
            latestSessionID = ""
            latestModel = ""
            latestSessionCount = 0
            return
        }

        // Prioritize SQLite sessions.db when available; fall back to newest legacy JSONL.
        if let newestDB = stores.databases.max(by: { lhs, rhs in
            if lhs.stamp.lastWrite != rhs.stamp.lastWrite { return lhs.stamp.lastWrite < rhs.stamp.lastWrite }
            return lhs.path < rhs.path
        }) {
            let signature = "db|\(newestDB.path)|\(newestDB.stamp.fingerprint)"
            if signature == cachedSignature { return }
            databaseReadCount += 1
            switch GooseParser.parseSQLiteDatabase(at: newestDB.path, busyTimeoutMs: busyTimeoutMs) {
            case .success(let parsed):
                let after = SQLiteDatabaseStamp(newestDB.path)
                if after == newestDB.stamp {
                    cachedSignature = signature
                }
                latestStorePath = newestDB.path
                latestSessionID = parsed.latestSessionID
                latestModel = parsed.latestModel
                latestSessionCount = parsed.buckets.count
                return
            case .missingTable:
                if SQLiteDatabaseStamp(newestDB.path) == newestDB.stamp {
                    cachedSignature = signature
                }
                latestStorePath = newestDB.path
                latestSessionID = ""
                latestModel = ""
                latestSessionCount = 0
                return
            case .error:
                // Transient SQLITE_BUSY or read failure: do not cache signature, retry next poll.
                return
            }
        }

        if let newestLegacy = stores.legacyFiles.max(by: { lhs, rhs in
            if lhs.modifiedAt != rhs.modifiedAt { return lhs.modifiedAt < rhs.modifiedAt }
            return lhs.path < rhs.path
        }) {
            let signature = "jsonl|\(newestLegacy.path)|\(newestLegacy.stamp.fingerprint)"
            if signature == cachedSignature { return }
            guard let parsed = GooseParser.parseLegacyJSONL(at: newestLegacy.path) else { return }
            legacyFileReadCount += 1
            if LocalFileStamp(newestLegacy.path) == newestLegacy.stamp {
                cachedSignature = signature
            }
            latestStorePath = newestLegacy.path
            latestSessionID = parsed.sessionID
            latestModel = parsed.latestModel
            latestSessionCount = parsed.bucket == nil ? 0 : 1
        }
    }

    /// Always empty: Goose stores cumulative session tokens only, never per-call timing.
    func completedSpeedSamples(now: Date = Date()) -> [SpeedHistorySample] {
        []
    }

    func snapshot(now: Date = Date()) -> SourceSnapshot {
        let summary = SpeedSummary(
            name: source.label,
            active: false,
            live: nil,
            last: nil,
            completedAt: nil,
            history: [],
            model: latestModel,
            measurement: L10n.text(
                "Goose sessions record cumulative token usage only, without per-call response timing. Token usage is tracked in History."
            ),
            sessions: [],
            metrics: nil
        )
        let defaultPath = (directoriesProvider().first ?? GooseHome.sessionsDirectories().first ?? "")
            .appending("/sessions.db")
        let diagPath = latestStorePath.isEmpty ? defaultPath : latestStorePath
        let status = latestStorePath.isEmpty
            ? "No Goose sessions yet"
            : "Usage only (cumulative session tokens only)"
        return SourceSnapshot(
            source: source,
            summary: summary,
            activityDate: .distantPast,
            inFlightStart: nil,
            liveSpeed: nil,
            hasData: false,
            diagnostic: SourceDiagnostic(
                source: source,
                path: diagPath,
                status: status,
                sampleCount: 0
            )
        )
    }

    func onceLines(now: Date = Date()) -> [String] {
        var lines = [
            "status:    \(latestStorePath.isEmpty ? "No Goose sessions yet" : "Usage only (cumulative session tokens only)")"
        ]
        if !latestSessionID.isEmpty {
            lines.append("session:   \(latestSessionID)")
        }
        if !latestModel.isEmpty {
            lines.append("model:     \(latestModel)")
        }
        lines.append("sessions:  \(latestSessionCount)")
        lines.append("speed:     unavailable (cumulative session tokens only)")
        return lines
    }
}

// MARK: - Goose Usage Collector

final class GooseUsageCollector: UsageSourceCollector {
    let source: SourceMode = .goose
    static let checkpointSource = "goose"
    static let parserVersion = "1"

    private let directoriesProvider: () -> [String]
    private let busyTimeoutMs: Int32
    private let batchLimit: Int
    private let maxLineBytes: Int

    private(set) var databaseReadCount = 0
    private(set) var legacyFilesReadCount = 0

    init(
        sessionsDirectories: [String]? = nil,
        busyTimeoutMs: Int32 = GooseParser.defaultBusyTimeoutMs,
        batchLimit: Int = 80,
        maxLineBytes: Int = GooseParser.maxHeaderLineBytes
    ) {
        if let sessionsDirectories {
            self.directoriesProvider = { sessionsDirectories }
        } else {
            self.directoriesProvider = { GooseHome.sessionsDirectories() }
        }
        self.busyTimeoutMs = busyTimeoutMs
        self.batchLimit = max(1, batchLimit)
        self.maxLineBytes = max(1024, maxLineBytes)
    }

    convenience init(
        sessionsDirectory: String,
        busyTimeoutMs: Int32 = GooseParser.defaultBusyTimeoutMs,
        batchLimit: Int = 80,
        maxLineBytes: Int = GooseParser.maxHeaderLineBytes
    ) {
        self.init(
            sessionsDirectories: [sessionsDirectory],
            busyTimeoutMs: busyTimeoutMs,
            batchLimit: batchLimit,
            maxLineBytes: maxLineBytes
        )
    }

    init(
        sessionsDirectoriesProvider: @escaping () -> [String],
        busyTimeoutMs: Int32 = GooseParser.defaultBusyTimeoutMs,
        batchLimit: Int = 80,
        maxLineBytes: Int = GooseParser.maxHeaderLineBytes
    ) {
        self.directoriesProvider = sessionsDirectoriesProvider
        self.busyTimeoutMs = busyTimeoutMs
        self.batchLimit = max(1, batchLimit)
        self.maxLineBytes = max(1024, maxLineBytes)
    }

    func collect(store: HistoryStore, now: Date) {
        _ = collectWithReport(store: store, now: now)
    }

    func collectWithReport(store: HistoryStore, now: Date) -> SourceCollectReport {
        let stores = GooseParser.discoverStores(in: directoriesProvider())
        guard !stores.isEmpty else {
            return SourceCollectReport(usagePhase: .idle)
        }

        let savedCheckpoints = store.checkpoints(source: Self.checkpointSource)

        var totalWritten = 0
        var attempts = 0
        var errorCount = 0
        var firstError: String?

        var dbSessionIDs = Set<String>()
        var skippedUnchangedDBs: [GooseParser.DiscoveredDatabase] = []
        var failedDBDirectories = Set<String>()

        // Phase 1: Scan SQLite sessions.db files first (WAL-aware SQLiteDatabaseStamp).
        for dbInfo in stores.databases {
            if let cp = savedCheckpoints[dbInfo.path],
               cp.parserVersion == Self.parserVersion,
               cp.complete,
               dbInfo.stamp.matches(savedFingerprint: cp.progress) {
                skippedUnchangedDBs.append(dbInfo)
                continue
            }

            attempts += 1
            databaseReadCount += 1
            switch GooseParser.parseSQLiteDatabase(at: dbInfo.path, busyTimeoutMs: busyTimeoutMs) {
            case .error(let message):
                // Never advance or commit a stable checkpoint on SQLITE_BUSY / read error.
                errorCount += 1
                failedDBDirectories.insert(dbInfo.directory)
                if firstError == nil { firstError = message }

            case .missingTable:
                let afterStamp = SQLiteDatabaseStamp(dbInfo.path)
                let stable = (afterStamp == dbInfo.stamp)
                let cp = IngestCheckpoint(
                    source: Self.checkpointSource,
                    location: dbInfo.path,
                    progress: stable ? dbInfo.stamp.fingerprint : "",
                    parserVersion: Self.parserVersion,
                    complete: stable,
                    updatedAt: now
                )
                if !store.saveUsageCommit([], checkpoint: cp) {
                    errorCount += 1
                    if firstError == nil {
                        firstError = "Failed to commit Goose empty-table checkpoint"
                    }
                }

            case .success(let parsed):
                dbSessionIDs.formUnion(parsed.sessionIDs)

                let afterStamp = SQLiteDatabaseStamp(dbInfo.path)
                let stable = (afterStamp == dbInfo.stamp)
                let cp = IngestCheckpoint(
                    source: Self.checkpointSource,
                    location: dbInfo.path,
                    progress: stable ? dbInfo.stamp.fingerprint : "",
                    parserVersion: Self.parserVersion,
                    complete: stable,
                    updatedAt: now
                )

                let committed = commitBuckets(parsed.buckets, checkpoint: cp, store: store)
                if committed.ok {
                    totalWritten += committed.written
                } else {
                    errorCount += 1
                    if firstError == nil {
                        firstError = "Failed to commit Goose SQLite usage batch"
                    }
                }
            }
        }

        // Phase 2: Scan legacy *.jsonl files, skipping any session already present in sessions.db.
        let pendingLegacy = stores.legacyFiles.filter { file in
            guard let cp = savedCheckpoints[file.path],
                  cp.parserVersion == Self.parserVersion,
                  cp.complete else {
                return true
            }
            return !file.stamp.matches(savedFingerprint: cp.progress)
        }.sorted { lhs, rhs in
            if lhs.modifiedAt != rhs.modifiedAt { return lhs.modifiedAt > rhs.modifiedAt }
            return lhs.path < rhs.path
        }

        if !pendingLegacy.isEmpty {
            // Only look up session IDs from unchanged databases when there are actually
            // pending legacy *.jsonl files to verify against (keeps idle polls 0-read).
            for dbInfo in skippedUnchangedDBs {
                switch GooseParser.readSessionIDs(at: dbInfo.path, busyTimeoutMs: busyTimeoutMs) {
                case .success(let ids):
                    dbSessionIDs.formUnion(ids)
                case .missingTable:
                    break
                case .error(let message):
                    attempts += 1
                    errorCount += 1
                    failedDBDirectories.insert(dbInfo.directory)
                    if firstError == nil { firstError = message }
                }
            }

            let batch = Array(pendingLegacy.prefix(batchLimit))
            for file in batch {
                // If the companion sessions.db in this directory failed (e.g. SQLITE_BUSY),
                // defer legacy JSONL ingestion until the DB is readable so we never 2x count.
                if failedDBDirectories.contains(file.directory) {
                    continue
                }

                attempts += 1
                guard let parsed = GooseParser.parseLegacyJSONL(at: file.path, maxLineBytes: maxLineBytes) else {
                    errorCount += 1
                    if firstError == nil {
                        firstError = "Unable to read legacy Goose session \((file.path as NSString).lastPathComponent)"
                    }
                    continue
                }
                legacyFilesReadCount += 1

                let afterStamp = LocalFileStamp(file.path)
                let stable = (afterStamp == file.stamp)
                let cp = IngestCheckpoint(
                    source: Self.checkpointSource,
                    location: file.path,
                    progress: stable ? file.stamp.fingerprint : "",
                    parserVersion: Self.parserVersion,
                    complete: stable,
                    updatedAt: now
                )

                // Anti-2x guard: skip any legacy session ID already imported into sessions.db,
                // recording a clean skip checkpoint so idle polls do not re-read the file.
                let bucketsToWrite: [UsageBucket]
                if dbSessionIDs.contains(parsed.sessionID) {
                    bucketsToWrite = []
                } else if let bucket = parsed.bucket {
                    bucketsToWrite = [bucket]
                } else {
                    bucketsToWrite = []
                }

                let committed = commitBuckets(bucketsToWrite, checkpoint: cp, store: store)
                if committed.ok {
                    totalWritten += committed.written
                } else {
                    errorCount += 1
                    if firstError == nil {
                        firstError = "Failed to commit legacy Goose session \(parsed.sessionID)"
                    }
                }
            }
        }

        let phase: CollectorPhase
        if errorCount == 0 {
            phase = .ok
        } else if attempts > 0 && errorCount == attempts {
            phase = .error
        } else {
            phase = .warning
        }

        let detail = pendingLegacy.count > batchLimit
            ? "Scanned \(batchLimit) of \(pendingLegacy.count) pending legacy Goose sessions"
            : nil
        return SourceCollectReport(
            usagePhase: phase,
            usageRecordsWritten: totalWritten,
            usageError: firstError,
            detail: detail
        )
    }

    private func commitBuckets(
        _ buckets: [UsageBucket],
        checkpoint cp: IngestCheckpoint,
        store: HistoryStore
    ) -> (written: Int, ok: Bool) {
        if buckets.isEmpty {
            return (0, store.saveUsageCommit([], checkpoint: cp))
        }
        let written = store.saveUsage(buckets, checkpoint: cp)
        if written > 0 {
            return (written, true)
        }
        let landed = store.checkpoint(source: cp.source, location: cp.location)
        let ok = landed?.progress == cp.progress &&
            landed?.parserVersion == cp.parserVersion &&
            landed?.complete == cp.complete
        return (0, ok)
    }
}
