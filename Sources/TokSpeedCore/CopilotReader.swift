import Foundation

// MARK: - GitHub Copilot CLI Home Discovery

enum CopilotHome {
    static func path(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String = NSHomeDirectory()
    ) -> String {
        if let explicit = environment["COPILOT_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            return (explicit as NSString).expandingTildeInPath
        }
        return (home as NSString).appendingPathComponent(".copilot")
    }

    static func sessionStateDir(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String = NSHomeDirectory()
    ) -> String {
        (path(environment: environment, home: home) as NSString)
            .appendingPathComponent("session-state")
    }
}

// MARK: - GitHub Copilot CLI Shared Parser

enum CopilotParser {
    static let maxJSONLLineBytes = 4 * 1024 * 1024
    static let maxWorkspaceYAMLBytes = 256 * 1024
    static let defaultReadChunkBytes = 1 << 20
    private static let minEpochSeconds: Double = 946_684_800 // 2000-01-01T00:00:00Z
    private static let maxEpochSeconds: Double = 4_102_444_800 // 2100-01-01T00:00:00Z

    struct DiscoveredSession: Equatable {
        let sessionID: String
        let eventsPath: String
        let workspacePath: String
        let eventsStamp: LocalFileStamp
        let workspaceStamp: LocalFileStamp?

        var combinedFingerprint: String {
            "\(eventsStamp.fingerprint)|\(workspaceStamp?.fingerprint ?? "-")"
        }

        var modifiedAt: Date {
            let eventsMod = Date(
                timeIntervalSince1970: Double(eventsStamp.modifiedSeconds) + Double(eventsStamp.modifiedNanos) / 1e9
            )
            guard let workspaceStamp else { return eventsMod }
            let workspaceMod = Date(
                timeIntervalSince1970: Double(workspaceStamp.modifiedSeconds) + Double(workspaceStamp.modifiedNanos) / 1e9
            )
            return max(eventsMod, workspaceMod)
        }
    }

    struct ParsedSession: Equatable {
        let sessionID: String
        let project: String?
        let latestModel: String
        let buckets: [UsageBucket]
        let usedPerCallEvents: Bool
    }

    /// Discovers Copilot CLI session directories under `<root>/session-state/<sessionUUID>/events.jsonl`
    /// (also accepts `<root>` pointing directly at a `session-state` directory for test injection).
    static func discoverSessions(in root: String) -> [DiscoveredSession] {
        let fm = FileManager.default
        let candidateStateDir = (root as NSString).appendingPathComponent("session-state")
        let sessionsRoot: String
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: candidateStateDir, isDirectory: &isDir), isDir.boolValue {
            sessionsRoot = candidateStateDir
        } else if fm.fileExists(atPath: root, isDirectory: &isDir), isDir.boolValue {
            sessionsRoot = root
        } else {
            return []
        }

        guard let entries = try? fm.contentsOfDirectory(atPath: sessionsRoot) else {
            return []
        }

        var seenCanonical = Set<String>()
        var sessions: [DiscoveredSession] = []

        for entry in entries where !entry.hasPrefix(".") {
            let sessionDir = (sessionsRoot as NSString).appendingPathComponent(entry)
            var entryIsDir: ObjCBool = false
            guard fm.fileExists(atPath: sessionDir, isDirectory: &entryIsDir), entryIsDir.boolValue else {
                continue
            }
            let eventsPath = (sessionDir as NSString).appendingPathComponent("events.jsonl")
            guard let eventsStamp = LocalFileStamp(eventsPath) else { continue }
            let canonical = URL(fileURLWithPath: eventsPath).resolvingSymlinksInPath().path
            guard seenCanonical.insert(canonical).inserted else { continue }

            let workspacePath = (sessionDir as NSString).appendingPathComponent("workspace.yaml")
            let workspaceStamp = LocalFileStamp(workspacePath)
            sessions.append(DiscoveredSession(
                sessionID: entry,
                eventsPath: eventsPath,
                workspacePath: workspacePath,
                eventsStamp: eventsStamp,
                workspaceStamp: workspaceStamp
            ))
        }

        return sessions
    }

    /// Lightweight, zero-dependency read-only parser for Copilot CLI `workspace.yaml`.
    /// Extracts project path with priority: `git_root` -> `cwd` -> `repository`,
    /// normalized via `ProjectPathNormalizer.normalize`.
    static func parseWorkspaceProject(at path: String, maxBytes: Int = maxWorkspaceYAMLBytes) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else {
            return nil
        }
        defer { try? handle.close() }

        let data: Data
        do {
            let fileSize = try handle.seekToEnd()
            guard fileSize > 0, fileSize <= UInt64(maxBytes) else { return nil }
            try handle.seek(toOffset: 0)
            data = try handle.readToEnd() ?? Data()
        } catch {
            return nil
        }

        guard let text = String(data: data, encoding: .utf8) else { return nil }
        return parseWorkspaceProject(yamlText: text)
    }

    static func parseWorkspaceProject(yamlText: String) -> String? {
        var topLevelValues: [String: String] = [:]
        var nestedValues: [String: String] = [:]

        for rawLine in yamlText.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed == "---" || trimmed == "..." {
                continue
            }
            let isIndented = line.first == " " || line.first == "\t"
            guard let colonIndex = trimmed.firstIndex(of: ":") else { continue }
            let key = trimmed[..<colonIndex].trimmingCharacters(in: .whitespaces).lowercased()
            guard !key.isEmpty else { continue }

            let afterColon = trimmed[trimmed.index(after: colonIndex)...]
            guard let value = decodeYAMLScalar(String(afterColon)) else { continue }
            if isIndented {
                if nestedValues[key] == nil { nestedValues[key] = value }
            } else {
                topLevelValues[key] = value
            }
        }

        let priorityKeys = ["git_root", "cwd", "repository"]
        for key in priorityKeys {
            if let raw = topLevelValues[key] ?? nestedValues[key],
               let normalized = ProjectPathNormalizer.normalize(raw) {
                return normalized
            }
        }
        return nil
    }

    private static func decodeYAMLScalar(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.hasPrefix("\"") {
            return parseDoubleQuotedYAML(trimmed)
        }
        if trimmed.hasPrefix("'") {
            return parseSingleQuotedYAML(trimmed)
        }

        // Strip trailing inline comment preceded by whitespace for unquoted scalars.
        var value = trimmed
        var previousWasSpace = false
        for idx in value.indices {
            let ch = value[idx]
            if ch == "#" && previousWasSpace {
                value = String(value[..<idx]).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
            previousWasSpace = (ch == " " || ch == "\t")
        }

        let lowered = value.lowercased()
        if value.isEmpty || lowered == "null" || lowered == "~" {
            return nil
        }
        return value
    }

    private static func parseDoubleQuotedYAML(_ text: String) -> String? {
        guard text.hasPrefix("\"") else { return nil }
        var result = ""
        var escaping = false
        var idx = text.index(after: text.startIndex)
        while idx < text.endIndex {
            let ch = text[idx]
            if escaping {
                switch ch {
                case "n": result.append("\n")
                case "t": result.append("\t")
                case "r": result.append("\r")
                case "\\": result.append("\\")
                case "\"": result.append("\"")
                default: result.append(ch)
                }
                escaping = false
            } else if ch == "\\" {
                escaping = true
            } else if ch == "\"" {
                let cleaned = result.trimmingCharacters(in: .whitespacesAndNewlines)
                return cleaned.isEmpty ? nil : cleaned
            } else {
                result.append(ch)
            }
            idx = text.index(after: idx)
        }
        let cleaned = result.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func parseSingleQuotedYAML(_ text: String) -> String? {
        guard text.hasPrefix("'") else { return nil }
        var result = ""
        var idx = text.index(after: text.startIndex)
        while idx < text.endIndex {
            let ch = text[idx]
            if ch == "'" {
                let next = text.index(after: idx)
                if next < text.endIndex && text[next] == "'" {
                    result.append("'")
                    idx = text.index(after: next)
                    continue
                }
                let cleaned = result.trimmingCharacters(in: .whitespacesAndNewlines)
                return cleaned.isEmpty ? nil : cleaned
            }
            result.append(ch)
            idx = text.index(after: idx)
        }
        let cleaned = result.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    /// Streams a Copilot CLI session (`events.jsonl` + optional `workspace.yaml`) read-only.
    ///
    /// Strict anti-2x rule:
    /// - If at least one valid `assistant.usage` event is present in `events.jsonl`,
    ///   ONLY those per-call `.call` buckets are emitted and `session.shutdown` summaries
    ///   are completely ignored.
    /// - Otherwise, `session.shutdown` `modelMetrics` entries are emitted as `.summary` buckets.
    static func parseSession(
        _ session: DiscoveredSession,
        maxLineBytes: Int = maxJSONLLineBytes,
        readChunkBytes: Int = defaultReadChunkBytes
    ) -> ParsedSession? {
        let workspaceProject = session.workspaceStamp != nil
            ? parseWorkspaceProject(at: session.workspacePath)
            : nil
        return parseEventsFile(
            at: session.eventsPath,
            defaultSessionID: session.sessionID,
            workspaceProject: workspaceProject,
            maxLineBytes: maxLineBytes,
            readChunkBytes: readChunkBytes
        )
    }

    static func parseEventsFile(
        at path: String,
        defaultSessionID: String? = nil,
        workspaceProject: String? = nil,
        maxLineBytes: Int = maxJSONLLineBytes,
        readChunkBytes: Int = defaultReadChunkBytes
    ) -> ParsedSession? {
        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else {
            return nil
        }
        defer { try? handle.close() }

        let chunkSize = max(1, readChunkBytes)
        let fallbackSessionID: String = {
            if let explicit = nonEmptyString(defaultSessionID) { return explicit }
            let parent = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
            return parent.isEmpty || parent == "/" ? "session" : parent
        }()

        var sessionID = fallbackSessionID
        var hasExplicitSessionID = false
        var startTime: Date?
        let normalizedWorkspaceProject = ProjectPathNormalizer.normalize(workspaceProject)
        var eventFallbackProject: String?

        var usageBucketsByKey: [String: UsageBucket] = [:]
        var usageKeyOrder: [String] = []
        var usageTsOrdinals: [Int64: Int] = [:]

        var shutdownBucketsByKey: [String: UsageBucket] = [:]
        var shutdownKeyOrder: [String] = []
        var shutdownTsOrdinals: [Int64: Int] = [:]

        var seenLatestModel = ""

        func nextOrdinal(for date: Date, table: inout [Int64: Int]) -> String {
            let ms = Int64((date.timeIntervalSince1970 * 1000.0).rounded())
            let ord = table[ms, default: 0]
            table[ms] = ord + 1
            return "ts-\(ms)-\(ord)"
        }

        func processLine(_ rawLineData: Data) {
            var lineData = rawLineData
            if lineData.last == 0x0D {
                lineData.removeLast()
            }
            guard !lineData.isEmpty,
                  let row = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any] else {
                return
            }

            let eventType = nonEmptyString(row["type"]) ?? ""
            let dataObj = (row["data"] as? [String: Any]) ?? [:]

            if eventType == "session.start" {
                if !hasExplicitSessionID,
                   let sid = nonEmptyString(dataObj["sessionId"])
                       ?? nonEmptyString(dataObj["session_id"])
                       ?? nonEmptyString(row["sessionId"])
                       ?? nonEmptyString(row["session_id"]) {
                    sessionID = sid
                    hasExplicitSessionID = true
                }
                if startTime == nil, let ts = parseDate(row["timestamp"]) ?? parseDate(dataObj["timestamp"]) {
                    startTime = ts
                }
                if eventFallbackProject == nil {
                    let context = (dataObj["context"] as? [String: Any]) ?? dataObj
                    for key in ["git_root", "gitRoot", "cwd", "repository"] {
                        if let candidate = ProjectPathNormalizer.normalize(context[key] as? String) {
                            eventFallbackProject = candidate
                            break
                        }
                    }
                }
                return
            }

            let effectiveProject = normalizedWorkspaceProject ?? eventFallbackProject

            if eventType == "assistant.usage" {
                guard let timestamp = parseDate(row["timestamp"]) ?? parseDate(dataObj["timestamp"]) ?? startTime else {
                    return
                }
                let payload = dataObj.isEmpty ? row : dataObj
                let nestedUsage = payload["usage"] as? [String: Any]
                let model = nonEmptyString(payload["model"])
                    ?? nonEmptyString(row["model"])
                    ?? ""
                if !model.isEmpty {
                    seenLatestModel = model
                }

                let inputOpt = firstInt64(in: [payload, nestedUsage], keys: ["inputTokens", "promptTokens", "input_tokens", "prompt_tokens"])
                let outputOpt = firstInt64(in: [payload, nestedUsage], keys: ["outputTokens", "completionTokens", "output_tokens", "completion_tokens"])
                let cacheReadOpt = firstInt64(in: [payload, nestedUsage], keys: ["cacheReadTokens", "cache_read_tokens", "cachedInputTokens", "cached_input_tokens"])
                let cacheWriteOpt = firstInt64(in: [payload, nestedUsage], keys: ["cacheWriteTokens", "cache_write_tokens"])

                let input = max(0, inputOpt ?? 0)
                let inputReported = (inputOpt != nil)
                let output = max(0, outputOpt ?? 0)
                guard input > 0 || output > 0 else { return }

                let cachedInput: Int64?
                if cacheReadOpt != nil || cacheWriteOpt != nil {
                    cachedInput = clampedAdd(max(0, cacheReadOpt ?? 0), max(0, cacheWriteOpt ?? 0))
                } else {
                    cachedInput = nil
                }

                let eventID = nonEmptyString(row["id"])
                    ?? nonEmptyString(payload["id"])
                    ?? nextOrdinal(for: timestamp, table: &usageTsOrdinals)
                let scope = "copilot:\(sessionID):usage:\(eventID)"

                let bucket = UsageBucket(
                    source: .copilot,
                    scope: scope,
                    model: model,
                    kind: .call,
                    start: timestamp,
                    input: input,
                    inputReported: inputReported,
                    cachedInput: cachedInput,
                    output: output,
                    reasoning: 0,
                    total: nil,
                    complete: true,
                    project: effectiveProject
                )
                guard bucket.isValid else { return }
                mergeBucket(bucket, key: scope, into: &usageBucketsByKey, order: &usageKeyOrder)
                return
            }

            if eventType == "session.shutdown" {
                guard let timestamp = parseDate(row["timestamp"]) ?? parseDate(dataObj["timestamp"]) ?? startTime else {
                    return
                }
                let payload = dataObj.isEmpty ? row : dataObj
                guard let modelMetrics = payload["modelMetrics"] as? [String: Any], !modelMetrics.isEmpty else {
                    return
                }

                let eventID = nonEmptyString(row["id"])
                    ?? nonEmptyString(payload["id"])
                    ?? nextOrdinal(for: timestamp, table: &shutdownTsOrdinals)

                for rawModelKey in modelMetrics.keys.sorted() {
                    guard let entry = modelMetrics[rawModelKey] as? [String: Any] else { continue }
                    let nestedUsage = entry["usage"] as? [String: Any]
                    let model = nonEmptyString(rawModelKey)
                        ?? nonEmptyString(entry["model"])
                        ?? ""
                    if !model.isEmpty {
                        seenLatestModel = model
                    }

                    // Prefer nested `entry.usage.{inputTokens, outputTokens, cacheReadTokens, cacheWriteTokens}`
                    // and support flat `{promptTokens, completionTokens, ...}` fallback.
                    let inputOpt = firstInt64(in: [nestedUsage, entry], keys: ["inputTokens", "promptTokens", "input_tokens", "prompt_tokens"])
                    let outputOpt = firstInt64(in: [nestedUsage, entry], keys: ["outputTokens", "completionTokens", "output_tokens", "completion_tokens"])
                    let cacheReadOpt = firstInt64(in: [nestedUsage, entry], keys: ["cacheReadTokens", "cache_read_tokens", "cachedInputTokens", "cached_input_tokens"])
                    let cacheWriteOpt = firstInt64(in: [nestedUsage, entry], keys: ["cacheWriteTokens", "cache_write_tokens"])

                    let input = max(0, inputOpt ?? 0)
                    let inputReported = (inputOpt != nil)
                    let output = max(0, outputOpt ?? 0)
                    guard input > 0 || output > 0 else { continue }

                    let cachedInput: Int64?
                    if cacheReadOpt != nil || cacheWriteOpt != nil {
                        cachedInput = clampedAdd(max(0, cacheReadOpt ?? 0), max(0, cacheWriteOpt ?? 0))
                    } else {
                        cachedInput = nil
                    }

                    let scope = "copilot:\(sessionID):shutdown:\(eventID):\(model)"
                    let bucket = UsageBucket(
                        source: .copilot,
                        scope: scope,
                        model: model,
                        kind: .summary,
                        start: timestamp,
                        input: input,
                        inputReported: inputReported,
                        cachedInput: cachedInput,
                        output: output,
                        reasoning: 0,
                        total: nil,
                        complete: true,
                        project: effectiveProject
                    )
                    guard bucket.isValid else { continue }
                    mergeBucket(bucket, key: scope, into: &shutdownBucketsByKey, order: &shutdownKeyOrder)
                }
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

        let perCallBuckets = usageKeyOrder.compactMap { usageBucketsByKey[$0] }
        let usePerCall = !perCallBuckets.isEmpty
        let finalBuckets = usePerCall
            ? perCallBuckets
            : shutdownKeyOrder.compactMap { shutdownBucketsByKey[$0] }

        let latestModel = finalBuckets
            .filter { !$0.model.isEmpty }
            .max(by: { lhs, rhs in
                if lhs.start != rhs.start { return lhs.start < rhs.start }
                return lhs.scope < rhs.scope
            })?.model ?? seenLatestModel

        return ParsedSession(
            sessionID: sessionID,
            project: normalizedWorkspaceProject ?? eventFallbackProject,
            latestModel: latestModel,
            buckets: finalBuckets,
            usedPerCallEvents: usePerCall
        )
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

        // Preserve stable start & model so repeated event IDs merge deterministically
        // without mutating HistoryStore's primary key.
        let stableStart = existing.start
        let stableModel = existing.model

        if candidate.quality >= existing.quality {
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
                reasoning: candidate.reasoning,
                total: nil,
                complete: candidate.complete,
                project: candidate.project ?? existing.project
            )
        }
    }

    private static func firstInt64(in dicts: [[String: Any]?], keys: [String]) -> Int64? {
        for dict in dicts {
            guard let dict else { continue }
            for key in keys {
                if let value = optionalInt64(dict, key) {
                    return value
                }
            }
        }
        return nil
    }

    private static func optionalInt64(_ dict: [String: Any], _ key: String) -> Int64? {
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
}

// MARK: - GitHub Copilot CLI Diagnostic-Only Reader (Usage Only, No Fabricated Speed)

/// Copilot CLI `session.shutdown` only records cumulative multi-model `totalApiDurationMs`
/// (including TTFT), which cannot produce accurate per-call generation speed. This reader
/// exposes read-only diagnostics only and never emits fabricated speed samples.
final class CopilotReader: SpeedSourceReader {
    let source: SourceMode = .copilot

    private let rootProvider: () -> String
    private var cachedPath = ""
    private var cachedFingerprint = ""

    private(set) var fileReadCount = 0
    private(set) var latestSessionPath = ""
    private(set) var latestSessionID = ""
    private(set) var latestModel = ""
    private(set) var latestRecordCount = 0

    init(root: String? = nil) {
        if let root {
            self.rootProvider = { root }
        } else {
            self.rootProvider = { CopilotHome.path() }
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
        let sessions = CopilotParser.discoverSessions(in: rootProvider())
        guard let newest = sessions.max(by: { lhs, rhs in
            if lhs.modifiedAt != rhs.modifiedAt { return lhs.modifiedAt < rhs.modifiedAt }
            return lhs.eventsPath < rhs.eventsPath
        }) else {
            cachedPath = ""
            cachedFingerprint = ""
            latestSessionPath = ""
            latestSessionID = ""
            latestModel = ""
            latestRecordCount = 0
            return
        }

        if newest.eventsPath == cachedPath && newest.combinedFingerprint == cachedFingerprint {
            return
        }

        guard let parsed = CopilotParser.parseSession(newest) else {
            return
        }
        fileReadCount += 1
        cachedPath = newest.eventsPath
        cachedFingerprint = newest.combinedFingerprint
        latestSessionPath = newest.eventsPath
        latestSessionID = parsed.sessionID
        latestModel = parsed.latestModel
        latestRecordCount = parsed.buckets.count
    }

    /// Always empty: Copilot CLI logs do not provide accurate per-call generation timing.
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
                "Copilot CLI logs only record cumulative session API duration, not per-call generation speed. Token usage is tracked in History."
            ),
            sessions: [],
            metrics: nil
        )
        let diagPath = latestSessionPath.isEmpty
            ? (rootProvider() as NSString).appendingPathComponent("session-state")
            : latestSessionPath
        let status = latestSessionPath.isEmpty
            ? "No Copilot CLI sessions yet"
            : "Usage only (no per-call timing in logs)"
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
            "status:    \(latestSessionPath.isEmpty ? "No Copilot CLI sessions yet" : "Usage only (no per-call timing in logs)")"
        ]
        if !latestSessionID.isEmpty {
            lines.append("session:   \(latestSessionID)")
        }
        if !latestModel.isEmpty {
            lines.append("model:     \(latestModel)")
        }
        lines.append("records:   \(latestRecordCount)")
        lines.append("speed:     unavailable (cumulative session duration only)")
        return lines
    }
}

// MARK: - GitHub Copilot CLI Usage Collector

final class CopilotUsageCollector: UsageSourceCollector {
    let source: SourceMode = .copilot
    static let checkpointSource = "copilot"
    static let parserVersion = "1"

    private let rootProvider: () -> String
    private let batchLimit: Int
    private let maxLineBytes: Int
    private let readChunkBytes: Int
    private(set) var filesReadCount = 0

    init(
        root: String? = nil,
        batchLimit: Int = 80,
        maxLineBytes: Int = CopilotParser.maxJSONLLineBytes,
        readChunkBytes: Int = CopilotParser.defaultReadChunkBytes
    ) {
        if let root {
            self.rootProvider = { root }
        } else {
            self.rootProvider = { CopilotHome.path() }
        }
        self.batchLimit = max(1, batchLimit)
        self.maxLineBytes = max(1024, maxLineBytes)
        self.readChunkBytes = max(1, readChunkBytes)
    }

    init(
        rootProvider: @escaping () -> String,
        batchLimit: Int = 80,
        maxLineBytes: Int = CopilotParser.maxJSONLLineBytes,
        readChunkBytes: Int = CopilotParser.defaultReadChunkBytes
    ) {
        self.rootProvider = rootProvider
        self.batchLimit = max(1, batchLimit)
        self.maxLineBytes = max(1024, maxLineBytes)
        self.readChunkBytes = max(1, readChunkBytes)
    }

    func collect(store: HistoryStore, now: Date) {
        _ = collectWithReport(store: store, now: now)
    }

    func collectWithReport(store: HistoryStore, now: Date) -> SourceCollectReport {
        let discovered = CopilotParser.discoverSessions(in: rootProvider())
        guard !discovered.isEmpty else {
            return SourceCollectReport(usagePhase: .idle)
        }

        let savedCheckpoints = store.checkpoints(source: Self.checkpointSource)
        let pending = discovered.filter { session in
            guard let cp = savedCheckpoints[session.eventsPath],
                  cp.parserVersion == Self.parserVersion,
                  cp.complete else {
                return true
            }
            return cp.progress != session.combinedFingerprint
        }.sorted { lhs, rhs in
            if lhs.modifiedAt != rhs.modifiedAt { return lhs.modifiedAt > rhs.modifiedAt }
            return lhs.eventsPath < rhs.eventsPath
        }

        guard !pending.isEmpty else {
            return SourceCollectReport(usagePhase: .ok, usageRecordsWritten: 0)
        }

        let batch = Array(pending.prefix(batchLimit))
        var totalWritten = 0
        var errorCount = 0
        var firstError: String?

        for session in batch {
            guard let parsed = CopilotParser.parseSession(
                session,
                maxLineBytes: maxLineBytes,
                readChunkBytes: readChunkBytes
            ) else {
                errorCount += 1
                if firstError == nil {
                    firstError = "Unable to read Copilot CLI session \(session.sessionID)"
                }
                continue
            }
            filesReadCount += 1

            let afterEvents = LocalFileStamp(session.eventsPath)
            let afterWorkspace = LocalFileStamp(session.workspacePath)
            let stable = (afterEvents == session.eventsStamp && afterWorkspace == session.workspaceStamp)
            let cp = IngestCheckpoint(
                source: Self.checkpointSource,
                location: session.eventsPath,
                progress: stable ? session.combinedFingerprint : "",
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
                    firstError = "Failed to commit Copilot CLI usage batch for \(parsed.sessionID)"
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

        let detail = pending.count > batch.count
            ? "Scanned \(batch.count) of \(pending.count) pending Copilot CLI sessions"
            : nil
        return SourceCollectReport(
            usagePhase: phase,
            usageRecordsWritten: totalWritten,
            usageError: firstError,
            detail: detail
        )
    }
}
