import Foundation

// MARK: - Gemini CLI Shared Parser

enum GeminiParser {
    static let maxJSONFileBytes = 64 * 1024 * 1024
    static let maxJSONLLineBytes = 4 * 1024 * 1024
    static let defaultReadChunkBytes = 1 << 20
    private static let minEpochSeconds: Double = 946_684_800 // 2000-01-01T00:00:00Z
    private static let maxEpochSeconds: Double = 4_102_444_800 // 2100-01-01T00:00:00Z

    enum SessionFormat: Equatable {
        case jsonl
        case legacyJSON
    }

    struct DiscoveredFile: Equatable {
        let path: String
        let format: SessionFormat
        let stamp: LocalFileStamp
        let projectHint: String?

        init(path: String, format: SessionFormat, stamp: LocalFileStamp, projectHint: String? = nil) {
            self.path = path
            self.format = format
            self.stamp = stamp
            self.projectHint = projectHint
        }

        var modifiedAt: Date {
            Date(timeIntervalSince1970: Double(stamp.modifiedSeconds) + Double(stamp.modifiedNanos) / 1e9)
        }
    }

    struct ParsedSession: Equatable {
        let sessionID: String
        let startTime: Date?
        let lastUpdated: Date?
        let latestModel: String
        let buckets: [UsageBucket]
    }

    static func defaultRoot(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        userHome: String = NSHomeDirectory()
    ) -> String {
        if let custom = nonEmptyString(environment["GEMINI_CLI_HOME"]) {
            let expanded = (custom as NSString).expandingTildeInPath
            return (expanded as NSString).appendingPathComponent(".gemini")
        }
        return (userHome as NSString).appendingPathComponent(".gemini")
    }

    static func isHexHash64(_ value: String) -> Bool {
        guard value.utf8.count == 64 else { return false }
        return value.utf8.allSatisfy { byte in
            (byte >= 48 && byte <= 57) || (byte >= 65 && byte <= 70) || (byte >= 97 && byte <= 102)
        }
    }

    private static func looksLikePath(_ value: String) -> Bool {
        value.hasPrefix("/") || value.hasPrefix("~") || value.lowercased().hasPrefix("file://")
    }

    static func readProjectRootFile(in projectDirPath: String) -> String? {
        let markerPath = (projectDirPath as NSString).appendingPathComponent(".project_root")
        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: markerPath)) else {
            return nil
        }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 4096),
              !data.isEmpty,
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        for line in text.split(whereSeparator: \.isNewline) {
            if let normalized = ProjectPathNormalizer.normalize(String(line)) {
                return normalized
            }
        }
        return nil
    }

    static func loadProjectsMap(in root: String) -> [String: String] {
        let projectsPath = (root as NSString).appendingPathComponent("projects.json")
        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: projectsPath)) else {
            return [:]
        }
        defer { try? handle.close() }
        let data: Data
        do {
            let size = try handle.seekToEnd()
            guard size > 0, size <= 4 * 1024 * 1024 else { return [:] }
            try handle.seek(toOffset: 0)
            data = try handle.readToEnd() ?? Data()
        } catch {
            return [:]
        }
        guard let rawObject = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return [:]
        }
        let entries = (rawObject["projects"] as? [String: Any]) ?? rawObject
        var map: [String: String] = [:]

        func register(key: String, path: String) {
            let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedKey.isEmpty, let normalized = ProjectPathNormalizer.normalize(path) else { return }
            map[trimmedKey] = normalized
            map[trimmedKey.lowercased()] = normalized
        }

        for (key, value) in entries {
            if let strValue = nonEmptyString(value) {
                if looksLikePath(key) && !looksLikePath(strValue) {
                    register(key: strValue, path: key)
                } else if looksLikePath(strValue) {
                    register(key: key, path: strValue)
                } else {
                    register(key: key, path: strValue)
                }
            } else if let dictValue = value as? [String: Any] {
                let candidatePath = nonEmptyString(dictValue["projectRoot"])
                    ?? nonEmptyString(dictValue["project_root"])
                    ?? nonEmptyString(dictValue["root"])
                    ?? nonEmptyString(dictValue["path"])
                    ?? nonEmptyString(dictValue["cwd"])
                    ?? nonEmptyString(dictValue["directory"])
                if let candidatePath {
                    if !looksLikePath(key) {
                        register(key: key, path: candidatePath)
                    }
                    for aliasKey in ["slug", "name", "hash", "id", "dir"] {
                        if let alias = nonEmptyString(dictValue[aliasKey]) {
                            register(key: alias, path: candidatePath)
                        }
                    }
                } else if looksLikePath(key) {
                    for aliasKey in ["slug", "name", "hash", "id", "dir"] {
                        if let alias = nonEmptyString(dictValue[aliasKey]) {
                            register(key: alias, path: key)
                        }
                    }
                }
            }
        }
        return map
    }

    static func resolveProjectHint(
        projectDir: String,
        projectDirPath: String,
        projectsMap: [String: String]
    ) -> String? {
        if let fromMarker = readProjectRootFile(in: projectDirPath) {
            return fromMarker
        }
        if let fromMap = projectsMap[projectDir] ?? projectsMap[projectDir.lowercased()] {
            return fromMap
        }
        guard !isHexHash64(projectDir) else { return nil }
        return ProjectPathNormalizer.normalize(projectDir)
    }

    private static func resolveProjectFallback(forSessionPath path: String) -> String? {
        let components = (path as NSString).pathComponents
        guard let chatsIdx = components.lastIndex(of: "chats"), chatsIdx >= 2 else {
            return nil
        }
        let projectDir = components[chatsIdx - 1]
        guard !projectDir.isEmpty, projectDir != "/", !projectDir.hasPrefix(".") else { return nil }
        let projectDirPath = NSString.path(withComponents: Array(components[..<chatsIdx]))
        var projectsMap: [String: String] = [:]
        if chatsIdx >= 3, components[chatsIdx - 2] == "tmp" {
            let geminiRoot = NSString.path(withComponents: Array(components[..<(chatsIdx - 2)]))
            projectsMap = loadProjectsMap(in: geminiRoot)
        }
        return resolveProjectHint(
            projectDir: projectDir,
            projectDirPath: projectDirPath,
            projectsMap: projectsMap
        )
    }

    private static func extractExplicitProject(from row: [String: Any]) -> String? {
        for key in ["cwd", "projectRoot", "project_root"] {
            if let value = ProjectPathNormalizer.normalize(row[key] as? String) {
                return value
            }
        }
        return nil
    }

    /// Discovers Gemini CLI chat session files strictly under `<root>/tmp/*/chats/`:
    /// - New JSONL format: `*.jsonl` (including `session-*.jsonl`)
    /// - Legacy monolithic JSON format: `session-*.json`
    /// Non-session files (such as `logs.json`) are intentionally ignored.
    static func discoverFiles(in root: String) -> [DiscoveredFile] {
        let fm = FileManager.default
        let tmpRoot = (root as NSString).appendingPathComponent("tmp")
        guard let projectDirs = try? fm.contentsOfDirectory(atPath: tmpRoot) else {
            return []
        }

        let projectsMap = loadProjectsMap(in: root)
        var seenCanonical = Set<String>()
        var files: [DiscoveredFile] = []

        for projectDir in projectDirs where !projectDir.hasPrefix(".") {
            let projectDirPath = (tmpRoot as NSString).appendingPathComponent(projectDir)
            let chatsDir = (projectDirPath as NSString).appendingPathComponent("chats")
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: chatsDir, isDirectory: &isDir), isDir.boolValue,
                  let enumerator = fm.enumerator(atPath: chatsDir) else {
                continue
            }
            let projectHint = resolveProjectHint(
                projectDir: projectDir,
                projectDirPath: projectDirPath,
                projectsMap: projectsMap
            )
            while let relative = enumerator.nextObject() as? String {
                let components = relative.split(separator: "/")
                if components.contains(where: { $0.hasPrefix(".") }) {
                    continue
                }
                let fileName = (relative as NSString).lastPathComponent
                let format: SessionFormat
                if fileName.hasSuffix(".jsonl") {
                    format = .jsonl
                } else if fileName.hasPrefix("session-") && fileName.hasSuffix(".json") {
                    format = .legacyJSON
                } else {
                    continue
                }
                let fullPath = (chatsDir as NSString).appendingPathComponent(relative)
                guard let stamp = LocalFileStamp(fullPath) else { continue }
                let canonical = URL(fileURLWithPath: fullPath).resolvingSymlinksInPath().path
                guard seenCanonical.insert(canonical).inserted else { continue }
                files.append(DiscoveredFile(path: fullPath, format: format, stamp: stamp, projectHint: projectHint))
            }
        }
        return files
    }

    static func parseFile(
        _ file: DiscoveredFile,
        maxLineBytes: Int = maxJSONLLineBytes,
        maxJSONFileBytes: Int = maxJSONFileBytes,
        readChunkBytes: Int = defaultReadChunkBytes
    ) -> ParsedSession? {
        switch file.format {
        case .jsonl:
            return parseJSONLFileResolved(
                at: file.path,
                maxLineBytes: maxLineBytes,
                readChunkBytes: readChunkBytes,
                projectFallback: file.projectHint
            )
        case .legacyJSON:
            return parseLegacyJSONFileResolved(
                at: file.path,
                maxBytes: maxJSONFileBytes,
                projectFallback: file.projectHint
            )
        }
    }

    /// Streams a Gemini CLI `.jsonl` session file read-only without loading the
    /// whole file into memory. Lines exceeding `maxLineBytes` (4 MiB default)
    /// are stream-skipped to prevent OOM.
    static func parseJSONLFile(
        at path: String,
        maxLineBytes: Int = maxJSONLLineBytes,
        readChunkBytes: Int = defaultReadChunkBytes,
        projectFallback: String? = nil
    ) -> ParsedSession? {
        let resolvedFallback = ProjectPathNormalizer.normalize(projectFallback)
            ?? resolveProjectFallback(forSessionPath: path)
        return parseJSONLFileResolved(
            at: path,
            maxLineBytes: maxLineBytes,
            readChunkBytes: readChunkBytes,
            projectFallback: resolvedFallback
        )
    }

    private static func parseJSONLFileResolved(
        at path: String,
        maxLineBytes: Int,
        readChunkBytes: Int,
        projectFallback: String?
    ) -> ParsedSession? {
        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else {
            return nil
        }
        defer { try? handle.close() }
        let chunkSize = max(1, readChunkBytes)

        let fallbackID = fallbackSessionID(forPath: path)
        var sessionID = fallbackID
        var hasExplicitSessionID = false
        var sessionProject: String?
        var startTime: Date?
        var lastUpdated: Date?
        var latestModel = ""
        var bucketsByKey: [String: UsageBucket] = [:]
        var keyOrder: [String] = []

        func processLine(_ lineData: Data) {
            guard !lineData.isEmpty,
                  let row = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any] else {
                return
            }
            // Ignore mutation/control records ($set / $patch / $rewindTo):
            // already-consumed API tokens are never rolled back.
            if isMutationRecord(row) {
                return
            }

            let rowProject = extractExplicitProject(from: row)
            if let rowProject {
                sessionProject = rowProject
            }

            let rowType = row["type"] as? String
            if rowType != "gemini" {
                if !hasExplicitSessionID, let sid = nonEmptyString(row["sessionId"]) {
                    sessionID = sid
                    hasExplicitSessionID = true
                }
                if startTime == nil, let start = parseDate(row["startTime"]) {
                    startTime = start
                }
                if let updated = parseDate(row["lastUpdated"]) {
                    lastUpdated = updated
                }
                return
            }

            if let model = nonEmptyString(row["model"]) {
                latestModel = model
            }
            let effectiveProject = rowProject ?? sessionProject ?? projectFallback
            if let parsed = parseGeminiMessage(
                row: row,
                sessionID: sessionID,
                fallbackDate: startTime,
                project: effectiveProject
            ) {
                mergeBucket(parsed.bucket, key: parsed.key, into: &bucketsByKey, order: &keyOrder)
            }
        }

        var remainder = Data()
        var skippingOversized = false

        do {
            while true {
                guard let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty else {
                    break
                }
                var cursor = chunk.startIndex
                if skippingOversized {
                    if let newline = chunk[cursor...].firstIndex(of: 0x0A) {
                        cursor = newline + 1
                        skippingOversized = false
                    } else {
                        continue
                    }
                }
                if cursor < chunk.endIndex {
                    remainder.append(chunk[cursor...])
                }
                var lineStart = remainder.startIndex
                while let newline = remainder[lineStart...].firstIndex(of: 0x0A) {
                    if newline - lineStart <= maxLineBytes {
                        let lineData = Data(remainder[lineStart..<newline])
                        processLine(lineData)
                    }
                    lineStart = newline + 1
                }
                if lineStart > remainder.startIndex {
                    remainder.removeSubrange(remainder.startIndex..<lineStart)
                }
                if remainder.count > maxLineBytes {
                    remainder.removeAll(keepingCapacity: false)
                    skippingOversized = true
                }
            }
            if !skippingOversized && !remainder.isEmpty && remainder.count <= maxLineBytes {
                processLine(remainder)
            }
        } catch {
            return nil
        }

        let buckets = keyOrder.compactMap { bucketsByKey[$0] }
        return ParsedSession(
            sessionID: sessionID,
            startTime: startTime,
            lastUpdated: lastUpdated,
            latestModel: latestModel,
            buckets: buckets
        )
    }

    static func parseLegacyJSONFile(
        at path: String,
        maxBytes: Int = maxJSONFileBytes,
        projectFallback: String? = nil
    ) -> ParsedSession? {
        let resolvedFallback = ProjectPathNormalizer.normalize(projectFallback)
            ?? resolveProjectFallback(forSessionPath: path)
        return parseLegacyJSONFileResolved(at: path, maxBytes: maxBytes, projectFallback: resolvedFallback)
    }

    private static func parseLegacyJSONFileResolved(
        at path: String,
        maxBytes: Int,
        projectFallback: String?
    ) -> ParsedSession? {
        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else {
            return nil
        }
        defer { try? handle.close() }

        let data: Data
        do {
            let fileSize = try handle.seekToEnd()
            guard fileSize <= UInt64(maxBytes) else { return nil }
            if fileSize == 0 {
                return ParsedSession(
                    sessionID: fallbackSessionID(forPath: path),
                    startTime: nil,
                    lastUpdated: nil,
                    latestModel: "",
                    buckets: []
                )
            }
            try handle.seek(toOffset: 0)
            data = try handle.readToEnd() ?? Data()
        } catch {
            return nil
        }

        let fallbackID = fallbackSessionID(forPath: path)
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return ParsedSession(
                sessionID: fallbackID,
                startTime: nil,
                lastUpdated: nil,
                latestModel: "",
                buckets: []
            )
        }

        let sessionID = nonEmptyString(root["sessionId"]) ?? fallbackID
        let rootProject = extractExplicitProject(from: root)
        let startTime = parseDate(root["startTime"])
        let lastUpdated = parseDate(root["lastUpdated"])
        let messages = root["messages"] as? [[String: Any]] ?? []

        var latestModel = ""
        var bucketsByKey: [String: UsageBucket] = [:]
        var keyOrder: [String] = []

        for row in messages {
            guard (row["type"] as? String) == "gemini" else { continue }
            if let model = nonEmptyString(row["model"]) {
                latestModel = model
            }
            let effectiveProject = extractExplicitProject(from: row) ?? rootProject ?? projectFallback
            if let parsed = parseGeminiMessage(
                row: row,
                sessionID: sessionID,
                fallbackDate: startTime,
                project: effectiveProject
            ) {
                mergeBucket(parsed.bucket, key: parsed.key, into: &bucketsByKey, order: &keyOrder)
            }
        }

        return ParsedSession(
            sessionID: sessionID,
            startTime: startTime,
            lastUpdated: lastUpdated,
            latestModel: latestModel,
            buckets: keyOrder.compactMap { bucketsByKey[$0] }
        )
    }

    private static func isMutationRecord(_ row: [String: Any]) -> Bool {
        if row["$set"] != nil || row["$patch"] != nil || row["$rewindTo"] != nil {
            return true
        }
        if let type = row["type"] as? String, type.hasPrefix("$") {
            return true
        }
        if let op = row["op"] as? String, op.hasPrefix("$") {
            return true
        }
        return false
    }

    private static func parseGeminiMessage(
        row: [String: Any],
        sessionID: String,
        fallbackDate: Date?,
        project: String?
    ) -> (key: String, bucket: UsageBucket)? {
        guard (row["type"] as? String) == "gemini",
              let tokens = row["tokens"] as? [String: Any] else {
            return nil
        }
        guard let timestamp = parseDate(row["timestamp"]) ?? fallbackDate else {
            return nil
        }

        let model = nonEmptyString(row["model"]) ?? ""

        let rawInputOpt = optionalInt64(tokens, "input")
        let toolTokensOpt = optionalInt64(tokens, "tool")
        let rawInput = max(0, rawInputOpt ?? 0)
        let toolTokens = max(0, toolTokensOpt ?? 0)
        let input = clampedAdd(rawInput, toolTokens)
        let inputReported = (rawInputOpt != nil || toolTokensOpt != nil)

        let cachedInput = optionalInt64(tokens, "cached").map { max(0, $0) }

        let rawOutput = max(0, optionalInt64(tokens, "output") ?? 0)
        let thoughts = max(0, optionalInt64(tokens, "thoughts") ?? 0)
        let rawTotal = max(0, optionalInt64(tokens, "total") ?? 0)

        // Normalize output to include thoughts when upstream reports them separately,
        // while guarding against double-counting if upstream already folds thoughts into output.
        let output: Int64
        if thoughts > 0 && (rawTotal == 0 || rawTotal >= clampedAdd(clampedAdd(input, rawOutput), thoughts)) {
            output = clampedAdd(rawOutput, thoughts)
        } else {
            output = rawOutput
        }

        let msgID: String
        if let explicitID = nonEmptyString(row["id"]) {
            msgID = explicitID
        } else {
            msgID = HistoryStore.digest(
                "gemini|\(sessionID)|\(timestamp.timeIntervalSince1970)|\(model)|\(input)|\(output)|\(thoughts)|\(cachedInput ?? -1)"
            )
        }
        let scope = "gemini:\(sessionID):\(msgID)"

        let bucket = UsageBucket(
            source: .gemini,
            scope: scope,
            model: model,
            kind: .call,
            start: timestamp,
            input: input,
            inputReported: inputReported,
            cachedInput: cachedInput,
            output: output,
            reasoning: thoughts,
            total: nil,
            complete: true,
            project: project
        )
        guard bucket.isValid else { return nil }
        return (scope, bucket)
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

        // Keep the earliest token-bearing timestamp and model strictly immutable
        // so HistoryStore's (source, scope, model, bucket_kind, bucket_start)
        // conflict key never mutates across incremental append rescans and causes
        // duplicate rows for the same message ID.
        let stableStart = existing.start
        let stableModel = existing.model

        if candidate.quality >= existing.quality {
            let mergedReasoning = candidate.reasoning > 0
                ? candidate.reasoning
                : (existing.reasoning <= candidate.output ? existing.reasoning : 0)
            map[key] = UsageBucket(
                source: candidate.source,
                scope: candidate.scope,
                model: stableModel,
                kind: candidate.kind,
                start: stableStart,
                input: candidate.input,
                inputReported: candidate.inputReported,
                cachedInput: candidate.cachedInput ?? existing.cachedInput,
                output: candidate.output,
                reasoning: mergedReasoning,
                total: nil,
                complete: candidate.complete,
                project: candidate.project ?? existing.project
            )
        }
    }

    private static func fallbackSessionID(forPath path: String) -> String {
        var name = (path as NSString).lastPathComponent
        if name.hasSuffix(".jsonl") {
            name = String(name.dropLast(".jsonl".count))
        } else if name.hasSuffix(".json") {
            name = String(name.dropLast(".json".count))
        }
        return name.isEmpty ? "session" : name
    }

    private static func parseDate(_ value: Any?) -> Date? {
        if let text = nonEmptyString(value) {
            if let date = ISO8601DateParser.parse(text) {
                let sec = date.timeIntervalSince1970
                return (minEpochSeconds..<maxEpochSeconds).contains(sec) ? date : nil
            }
            if let num = Double(text), num.isFinite, num > 0 {
                let sec = num >= 100_000_000_000 ? num / 1000.0 : num
                return (minEpochSeconds..<maxEpochSeconds).contains(sec)
                    ? Date(timeIntervalSince1970: sec)
                    : nil
            }
            return nil
        }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            let raw = number.doubleValue
            guard raw.isFinite, raw > 0 else { return nil }
            let sec = raw >= 100_000_000_000 ? raw / 1000.0 : raw
            return (minEpochSeconds..<maxEpochSeconds).contains(sec)
                ? Date(timeIntervalSince1970: sec)
                : nil
        }
        return nil
    }

    private static func nonEmptyString(_ value: Any?) -> String? {
        guard let raw = value as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func optionalInt64(_ dict: [String: Any], _ key: String) -> Int64? {
        guard let number = dict[key] as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else {
            return nil
        }
        let d = number.doubleValue
        guard d.isFinite else { return nil }
        if d >= Double(Int64.max) { return Int64.max }
        if d <= Double(Int64.min) { return Int64.min }
        return Int64(d.rounded(.towardZero))
    }
}

// MARK: - Gemini CLI Diagnostic-Only Reader (No Fabricated Speed)

/// Gemini CLI session logs contain accurate token counts but omit response timing
/// (`duration` / `latency` / `ttft`). This reader provides read-only session/model
/// diagnostics only and never produces estimated or fabricated speed samples.
final class GeminiReader: SpeedSourceReader {
    let source: SourceMode = .gemini

    private let rootProvider: () -> String
    private var cachedPath = ""
    private var cachedStamp: LocalFileStamp?

    private(set) var fileReadCount = 0
    private(set) var latestSessionPath = ""
    private(set) var latestSessionID = ""
    private(set) var latestModel = ""
    private(set) var latestUsageCallCount = 0

    init(root: String? = nil) {
        if let root {
            self.rootProvider = { root }
        } else {
            self.rootProvider = { GeminiParser.defaultRoot() }
        }
    }

    init(rootProvider: @escaping () -> String) {
        self.rootProvider = rootProvider
    }

    var hasOnceData: Bool { !latestSessionPath.isEmpty }

    func poll(forceScan: Bool, now: Date) {
        poll(now: now)
    }

    func poll(now: Date = Date()) {
        let files = GeminiParser.discoverFiles(in: rootProvider())
        guard let newest = files.max(by: { lhs, rhs in
            if lhs.modifiedAt != rhs.modifiedAt { return lhs.modifiedAt < rhs.modifiedAt }
            return lhs.path < rhs.path
        }) else {
            cachedPath = ""
            cachedStamp = nil
            latestSessionPath = ""
            latestSessionID = ""
            latestModel = ""
            latestUsageCallCount = 0
            return
        }

        if newest.path == cachedPath && newest.stamp == cachedStamp {
            return
        }

        guard let parsed = GeminiParser.parseFile(newest) else {
            return
        }
        fileReadCount += 1
        cachedPath = newest.path
        cachedStamp = newest.stamp
        latestSessionPath = newest.path
        latestSessionID = parsed.sessionID
        latestModel = parsed.latestModel
        latestUsageCallCount = parsed.buckets.count
    }

    /// Always empty: Gemini CLI logs carry no timing metrics, so no speed is fabricated.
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
            measurement: L10n.text("Gemini CLI logs do not include response timing. Token usage is tracked in History."),
            sessions: [],
            metrics: nil
        )
        let diagPath = latestSessionPath.isEmpty
            ? (rootProvider() as NSString).appendingPathComponent("tmp")
            : latestSessionPath
        let status = latestSessionPath.isEmpty
            ? "No Gemini CLI sessions yet"
            : "Usage only (no timing in logs)"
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
            "status:    \(latestSessionPath.isEmpty ? "No Gemini CLI sessions yet" : "Usage only (no timing in logs)")"
        ]
        if !latestSessionID.isEmpty {
            lines.append("session:   \(latestSessionID)")
        }
        if !latestModel.isEmpty {
            lines.append("model:     \(latestModel)")
        }
        lines.append("calls:     \(latestUsageCallCount)")
        lines.append("speed:     unavailable (no timing in logs)")
        return lines
    }
}

// MARK: - Gemini CLI Usage Collector

final class GeminiUsageCollector: UsageSourceCollector {
    let source: SourceMode = .gemini
    static let checkpointSource = "gemini"
    static let parserVersion = "2"

    private let rootProvider: () -> String
    private let batchLimit: Int
    private let maxLineBytes: Int
    private let maxJSONFileBytes: Int
    private let readChunkBytes: Int
    private(set) var filesReadCount = 0

    init(root: String? = nil,
         batchLimit: Int = 80,
         maxLineBytes: Int = GeminiParser.maxJSONLLineBytes,
         maxJSONFileBytes: Int = GeminiParser.maxJSONFileBytes,
         readChunkBytes: Int = GeminiParser.defaultReadChunkBytes) {
        if let root {
            self.rootProvider = { root }
        } else {
            self.rootProvider = { GeminiParser.defaultRoot() }
        }
        self.batchLimit = max(1, batchLimit)
        self.maxLineBytes = max(1024, maxLineBytes)
        self.maxJSONFileBytes = max(1024, maxJSONFileBytes)
        self.readChunkBytes = max(1, readChunkBytes)
    }

    init(rootProvider: @escaping () -> String,
         batchLimit: Int = 80,
         maxLineBytes: Int = GeminiParser.maxJSONLLineBytes,
         maxJSONFileBytes: Int = GeminiParser.maxJSONFileBytes,
         readChunkBytes: Int = GeminiParser.defaultReadChunkBytes) {
        self.rootProvider = rootProvider
        self.batchLimit = max(1, batchLimit)
        self.maxLineBytes = max(1024, maxLineBytes)
        self.maxJSONFileBytes = max(1024, maxJSONFileBytes)
        self.readChunkBytes = max(1, readChunkBytes)
    }

    func collect(store: HistoryStore, now: Date) {
        _ = collectWithReport(store: store, now: now)
    }

    func collectWithReport(store: HistoryStore, now: Date) -> SourceCollectReport {
        let discovered = GeminiParser.discoverFiles(in: rootProvider())
        guard !discovered.isEmpty else {
            return SourceCollectReport(usagePhase: .idle)
        }

        let savedCheckpoints = store.checkpoints(source: Self.checkpointSource)
        let pending = discovered.filter { file in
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

        guard !pending.isEmpty else {
            return SourceCollectReport(usagePhase: .ok, usageRecordsWritten: 0)
        }

        let batch = Array(pending.prefix(batchLimit))
        var totalWritten = 0
        var errorCount = 0
        var skippedOversizedCount = 0
        var firstError: String?

        func commitOversizedSkipCheckpoint(for file: GeminiParser.DiscoveredFile, stamp: LocalFileStamp) {
            let cp = IngestCheckpoint(
                source: Self.checkpointSource,
                location: file.path,
                progress: stamp.fingerprint,
                parserVersion: Self.parserVersion,
                complete: true,
                updatedAt: now
            )
            if store.saveUsageCommit([], checkpoint: cp) {
                skippedOversizedCount += 1
            } else {
                errorCount += 1
                if firstError == nil {
                    firstError = "Failed to commit skip checkpoint for oversized Gemini CLI session \((file.path as NSString).lastPathComponent)"
                }
            }
        }

        for file in batch {
            if file.format == .legacyJSON && file.stamp.size > off_t(maxJSONFileBytes) {
                commitOversizedSkipCheckpoint(for: file, stamp: file.stamp)
                continue
            }
            guard let parsed = GeminiParser.parseFile(
                file,
                maxLineBytes: maxLineBytes,
                maxJSONFileBytes: maxJSONFileBytes,
                readChunkBytes: readChunkBytes
            ) else {
                if file.format == .legacyJSON,
                   let currentStamp = LocalFileStamp(file.path),
                   currentStamp.size > off_t(maxJSONFileBytes) {
                    commitOversizedSkipCheckpoint(for: file, stamp: currentStamp)
                    continue
                }
                errorCount += 1
                if firstError == nil {
                    firstError = "Unable to read Gemini CLI session \((file.path as NSString).lastPathComponent)"
                }
                continue
            }
            filesReadCount += 1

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

            let committed: (written: Int, ok: Bool)
            if parsed.buckets.isEmpty {
                let ok = store.saveUsageCommit([], checkpoint: cp)
                committed = (0, ok)
            } else {
                let written = store.saveUsage(parsed.buckets, checkpoint: cp)
                if written > 0 {
                    committed = (written, true)
                } else {
                    let landed = store.checkpoint(source: cp.source, location: cp.location)
                    let ok = landed?.progress == cp.progress &&
                        landed?.parserVersion == cp.parserVersion &&
                        landed?.complete == cp.complete
                    committed = (0, ok)
                }
            }

            if committed.ok {
                totalWritten += committed.written
            } else {
                errorCount += 1
                if firstError == nil {
                    firstError = "Failed to commit Gemini CLI usage batch for \(parsed.sessionID)"
                }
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
        var details: [String] = []
        if skippedOversizedCount > 0 {
            details.append("Skipped \(skippedOversizedCount) oversized Gemini CLI session\(skippedOversizedCount == 1 ? "" : "s") (> \(Fmt.bytes(Int64(maxJSONFileBytes))))")
        }
        if pending.count > batch.count {
            details.append("Scanned \(batch.count) of \(pending.count) pending Gemini CLI files")
        }
        return SourceCollectReport(
            usagePhase: phase,
            usageRecordsWritten: totalWritten,
            usageError: firstError,
            detail: details.isEmpty ? nil : details.joined(separator: " · ")
        )
    }
}
