import Foundation

// MARK: - Qwen Code directory & file discovery

enum QwenHome {
    static func path(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String = NSHomeDirectory()
    ) -> String {
        if let explicit = environment["QWEN_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            return (explicit as NSString).expandingTildeInPath
        }
        if let runtimeDir = environment["QWEN_RUNTIME_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !runtimeDir.isEmpty {
            return (runtimeDir as NSString).expandingTildeInPath
        }
        return (home as NSString).appendingPathComponent(".qwen")
    }

    /// Scans `projects/*/chats/**/*.jsonl` (including `chats/archive/*.jsonl`),
    /// strictly ignoring `.runtime.json` and other sidecar files.
    static func jsonlSessionFiles(in root: String) -> [String] {
        let projectsRoot = (root as NSString).appendingPathComponent("projects")
        guard let enumerator = FileManager.default.enumerator(atPath: projectsRoot) else { return [] }
        var result: [String] = []
        while let relative = enumerator.nextObject() as? String {
            guard relative.hasSuffix(".jsonl") else { continue }
            let components = relative.split(separator: "/")
            guard components.count >= 3, components[1] == "chats" else { continue }
            result.append((projectsRoot as NSString).appendingPathComponent(relative))
        }
        return result
    }

    /// Scans legacy Gemini-fork single-file session JSONs at `tmp/*/chats/session-*.json`.
    static func legacySessionFiles(in root: String) -> [String] {
        let tmpRoot = (root as NSString).appendingPathComponent("tmp")
        guard let enumerator = FileManager.default.enumerator(atPath: tmpRoot) else { return [] }
        var result: [String] = []
        while let relative = enumerator.nextObject() as? String {
            guard relative.hasSuffix(".json") else { continue }
            let components = relative.split(separator: "/")
            guard components.count == 3,
                  components[1] == "chats",
                  components[2].hasPrefix("session-") else { continue }
            result.append((tmpRoot as NSString).appendingPathComponent(relative))
        }
        return result
    }

    static func fallbackSessionID(fromPath path: String) -> String {
        let filename = (path as NSString).lastPathComponent
        if filename.hasSuffix(".jsonl") {
            let trimmed = String(filename.dropLast(6))
            if !trimmed.isEmpty { return trimmed }
        } else if filename.hasSuffix(".json") {
            let trimmed = String(filename.dropLast(5))
            if !trimmed.isEmpty { return trimmed }
        }
        return filename
    }
}

// MARK: - Shared Qwen Code parser (used by live reader, usage collector, and speed backfiller)

struct QwenSpeedEntry: Equatable {
    let sampleID: String
    let completedAt: Date
    let model: String
    let input: Int64
    let inputReported: Bool
    let output: Int64
    let reasoning: Int64
    let duration: Double
    let speed: Double
    let basis: SpeedHistorySample.Basis
    let firstToken: Double?

    func toHistorySample() -> SpeedHistorySample? {
        let sample = SpeedHistorySample(
            source: .qwen,
            sampleID: sampleID,
            completedAt: completedAt,
            output: output,
            duration: duration,
            speed: speed,
            basis: basis,
            model: model,
            firstToken: firstToken
        )
        return sample.isValid ? sample : nil
    }
}

enum QwenParsedEvent {
    case user(at: Date, isToolResult: Bool)
    case assistant(at: Date?, usage: UsageBucket?)
    case telemetry(speed: QwenSpeedEntry?, clearsInFlight: Bool)
}

final class QwenSessionParser {
    private static let minStreamGenerationMs: Double = 120
    private static let maxDurationMs: Double = 86_400_000
    private static let maxValidTPS: Double = 50_000

    private struct EncodedState: Codable {
        let sessionID: String
        let authType: String?
    }

    let fallbackSessionID: String
    private(set) var sessionID: String = ""
    private(set) var lastAuthType: String?
    private(set) var firstUser: String = ""

    var effectiveSessionID: String {
        sessionID.isEmpty ? fallbackSessionID : sessionID
    }

    var title: String {
        !firstUser.isEmpty ? firstUser : effectiveSessionID
    }

    init(path: String) {
        self.fallbackSessionID = QwenHome.fallbackSessionID(fromPath: path)
    }

    func reset() {
        sessionID = ""
        lastAuthType = nil
        firstUser = ""
    }

    func restoreState(_ encoded: String) {
        guard let data = Data(base64Encoded: encoded),
              let state = try? JSONDecoder().decode(EncodedState.self, from: data) else { return }
        if !state.sessionID.isEmpty {
            sessionID = state.sessionID
        }
        if let auth = state.authType, !auth.isEmpty {
            lastAuthType = auth
        }
    }

    func encodeState() -> String? {
        guard !sessionID.isEmpty || (lastAuthType?.isEmpty == false) else { return nil }
        let state = EncodedState(
            sessionID: String(sessionID.prefix(256)),
            authType: lastAuthType.map { String($0.prefix(128)) }
        )
        guard let data = try? JSONEncoder().encode(state), data.count <= 4096 else { return nil }
        return data.base64EncodedString()
    }

    /// Mirrors Qwen Code's `gen-ai-usage.ts` `outputTokenCount()` normalization:
    /// 1. When `total > 0` and `derived = total - input` sits inside `[rawOutput, rawOutput + thoughts]`,
    ///    trust `derived` (handles both inclusive OpenAI/Qwen and exclusive Gemini totals automatically).
    /// 2. Otherwise, for Gemini / Vertex `authType` with `thoughts > 0`, add `thoughts` to `rawOutput`.
    /// 3. Otherwise (`qwen-oauth` / `qwen-subscription` / OpenAI / default), `rawOutput` already includes `thoughts`.
    static func normalizeOutputTokens(
        input: Int64,
        rawOutput: Int64,
        thoughts: Int64,
        total: Int64?,
        authType: String?
    ) -> Int64 {
        let safeInput = max(0, input)
        let safeRawOutput = max(0, rawOutput)
        let safeThoughts = max(0, thoughts)
        if let total, total > 0, total >= safeInput {
            let derived = total - safeInput
            if derived >= safeRawOutput && derived <= clampedAdd(safeRawOutput, safeThoughts) {
                return derived
            }
        }
        if let auth = authType?.lowercased(),
           (auth.contains("gemini") || auth.contains("vertex")),
           safeThoughts > 0 {
            return clampedAdd(safeRawOutput, safeThoughts)
        }
        return safeRawOutput
    }

    func parseHeaderOnly(_ line: Data) {
        guard !line.isEmpty,
              let row = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
            return
        }
        if let sid = Self.nonEmptyString(row["sessionId"]) { sessionID = sid }
        if let auth = Self.nonEmptyString(row["authType"]) ?? Self.nonEmptyString(row["auth_type"]) {
            lastAuthType = auth
        }
        if (row["type"] as? String) == "user", firstUser.isEmpty,
           !Self.isToolResultUserRow(row),
           let text = Self.extractUserText(from: row) {
            firstUser = text
        }
    }

    func parseLine(_ line: Data) -> QwenParsedEvent? {
        guard !line.isEmpty,
              let row = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
            return nil
        }
        return parseRow(row)
    }

    /// Usage extraction for `.jsonl`: strictly reads `type == "assistant"` lines ONLY.
    /// Completely ignores `type == "system", subtype == "ui_telemetry"` to prevent 2x double counting.
    func parseUsage(_ line: Data) -> UsageBucket? {
        guard !line.isEmpty,
              let row = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
            return nil
        }
        if let sid = Self.nonEmptyString(row["sessionId"]) { sessionID = sid }
        if let auth = Self.nonEmptyString(row["authType"]) ?? Self.nonEmptyString(row["auth_type"]) {
            lastAuthType = auth
        } else if (row["type"] as? String) == "system",
                  (row["subtype"] as? String) == "ui_telemetry",
                  let payload = row["systemPayload"] as? [String: Any],
                  let uiEvent = (payload["uiEvent"] as? [String: Any]) ?? (payload["ui_event"] as? [String: Any]),
                  let auth = Self.nonEmptyString(uiEvent["auth_type"]) ?? Self.nonEmptyString(uiEvent["authType"]) {
            // Capture auth_type metadata only; never emit usage from ui_telemetry.
            lastAuthType = auth
            return nil
        }
        guard (row["type"] as? String) == "assistant" else { return nil }
        return parseAssistantUsage(row)
    }

    /// Speed extraction for `.jsonl`: strictly reads `type == "system", subtype == "ui_telemetry"`
    /// (`qwen-code.api_response` / `api_response`) lines ONLY.
    func parseSpeedHistory(_ line: Data) -> SpeedHistorySample? {
        guard !line.isEmpty,
              let row = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
            return nil
        }
        if let sid = Self.nonEmptyString(row["sessionId"]) { sessionID = sid }
        if let auth = Self.nonEmptyString(row["authType"]) ?? Self.nonEmptyString(row["auth_type"]) {
            lastAuthType = auth
        }
        guard (row["type"] as? String) == "system",
              (row["subtype"] as? String) == "ui_telemetry" else {
            return nil
        }
        return parseTelemetrySpeed(row).speed?.toHistorySample()
    }

    private func parseRow(_ row: [String: Any]) -> QwenParsedEvent? {
        if let sid = Self.nonEmptyString(row["sessionId"]) { sessionID = sid }
        if let auth = Self.nonEmptyString(row["authType"]) ?? Self.nonEmptyString(row["auth_type"]) {
            lastAuthType = auth
        }
        let type = row["type"] as? String ?? ""

        switch type {
        case "user":
            let isToolResult = Self.isToolResultUserRow(row)
            if !isToolResult && firstUser.isEmpty, let text = Self.extractUserText(from: row) {
                firstUser = text
            }
            guard let ts = (row["timestamp"] as? String).flatMap(ISO8601DateParser.parse) else { return nil }
            return .user(at: ts, isToolResult: isToolResult)

        case "assistant":
            let ts = (row["timestamp"] as? String).flatMap(ISO8601DateParser.parse)
            let usage = parseAssistantUsage(row)
            return .assistant(at: ts, usage: usage)

        case "system":
            guard (row["subtype"] as? String) == "ui_telemetry" else { return nil }
            let result = parseTelemetrySpeed(row)
            guard result.speed != nil || result.clearsInFlight else { return nil }
            return .telemetry(speed: result.speed, clearsInFlight: result.clearsInFlight)

        default:
            return nil
        }
    }

    private func parseAssistantUsage(_ row: [String: Any]) -> UsageBucket? {
        let message = row["message"] as? [String: Any]
        guard let usage = (row["usageMetadata"] as? [String: Any])
                ?? (message?["usageMetadata"] as? [String: Any]) else {
            return nil
        }
        guard let stamp = row["timestamp"] as? String,
              let start = ISO8601DateParser.parse(stamp) else {
            return nil
        }

        let sid = Self.nonEmptyString(row["sessionId"]) ?? effectiveSessionID
        let authType = Self.nonEmptyString(row["authType"])
            ?? Self.nonEmptyString(row["auth_type"])
            ?? lastAuthType
        let model = Self.nonEmptyString(row["model"])
            ?? Self.nonEmptyString(message?["model"])
            ?? "unknown"

        let inputRaw = Self.optionalNonNegativeInt64(usage, "promptTokenCount")
        let input = inputRaw ?? 0
        let inputReported = (inputRaw != nil)
        let rawOutput = Self.optionalNonNegativeInt64(usage, "candidatesTokenCount") ?? 0
        let cachedInput = Self.optionalNonNegativeInt64(usage, "cachedContentTokenCount")
        let thoughts = Self.optionalNonNegativeInt64(usage, "thoughtsTokenCount") ?? 0
        let totalRaw = Self.optionalNonNegativeInt64(usage, "totalTokenCount")

        let effectiveOutput = Self.normalizeOutputTokens(
            input: input,
            rawOutput: rawOutput,
            thoughts: thoughts,
            total: totalRaw,
            authType: authType
        )
        guard !(input == 0 && effectiveOutput == 0 && (cachedInput ?? 0) == 0) else {
            return nil
        }

        let uuid = Self.nonEmptyString(row["uuid"]) ?? Self.nonEmptyString(row["id"])
        let scope: String
        if let uuid {
            scope = "qwen:\(sid):\(uuid)"
        } else {
            let digest = HistoryStore.digest("\(sid)|\(start.timeIntervalSince1970)|\(model)|\(input)|\(effectiveOutput)|\(cachedInput ?? -1)|\(thoughts)")
            scope = "qwen:\(sid):d:\(digest)"
        }

        return UsageBucket(
            source: .qwen,
            scope: scope,
            model: model,
            kind: .call,
            start: start,
            input: input,
            inputReported: inputReported,
            cachedInput: cachedInput,
            output: effectiveOutput,
            reasoning: thoughts,
            total: nil,
            complete: true
        )
    }

    private func parseTelemetrySpeed(_ row: [String: Any]) -> (speed: QwenSpeedEntry?, clearsInFlight: Bool) {
        guard let payload = row["systemPayload"] as? [String: Any],
              let uiEvent = (payload["uiEvent"] as? [String: Any]) ?? (payload["ui_event"] as? [String: Any]) else {
            return (nil, false)
        }
        guard let eventName = Self.nonEmptyString(uiEvent["event.name"]),
              eventName == "qwen-code.api_response" || eventName == "api_response" else {
            return (nil, false)
        }
        if (uiEvent["permission_classifier"] as? Bool) == true
            || (payload["permission_classifier"] as? Bool) == true {
            return (nil, false)
        }

        let authType = Self.nonEmptyString(uiEvent["auth_type"])
            ?? Self.nonEmptyString(uiEvent["authType"])
            ?? lastAuthType
        if let authType { lastAuthType = authType }

        let sid = Self.nonEmptyString(row["sessionId"])
            ?? Self.nonEmptyString(uiEvent["session_id"])
            ?? effectiveSessionID

        let completedAt = (uiEvent["event.timestamp"] as? String).flatMap(ISO8601DateParser.parse)
            ?? (row["timestamp"] as? String).flatMap(ISO8601DateParser.parse)
        guard let completedAt else {
            return (nil, true)
        }

        let model = Self.nonEmptyString(uiEvent["model"])
            ?? Self.nonEmptyString(row["model"])
            ?? "unknown"

        let inputRaw = Self.optionalNonNegativeInt64(uiEvent, "input_token_count")
        let input = inputRaw ?? 0
        let inputReported = (inputRaw != nil)
        let rawOutput = Self.optionalNonNegativeInt64(uiEvent, "output_token_count") ?? 0
        let thoughts = Self.optionalNonNegativeInt64(uiEvent, "thoughts_token_count") ?? 0
        let totalRaw = Self.optionalNonNegativeInt64(uiEvent, "total_token_count")

        let effectiveOutput = Self.normalizeOutputTokens(
            input: input,
            rawOutput: rawOutput,
            thoughts: thoughts,
            total: totalRaw,
            authType: authType
        )
        guard effectiveOutput > 0 else {
            return (nil, true)
        }

        let durationMs = Self.optionalFiniteDouble(uiEvent, "duration_ms")
        let generationMs = Self.optionalFiniteDouble(uiEvent, "generation_ms")
        let ttftMs = Self.optionalFiniteDouble(uiEvent, "ttft_ms")
        let validTTFT: Double?
        if let ttftMs, ttftMs >= 0, ttftMs <= Self.maxDurationMs {
            validTTFT = ttftMs / 1000.0
        } else {
            validTTFT = nil
        }

        let chosenBasis: SpeedHistorySample.Basis
        let chosenDuration: Double
        let chosenSpeed: Double

        if let generationMs,
           generationMs >= Self.minStreamGenerationMs,
           generationMs <= Self.maxDurationMs {
            let genSec = generationMs / 1000.0
            let genSpeed = Double(effectiveOutput) / genSec
            if genSpeed.isFinite && genSpeed > 0 && genSpeed <= Self.maxValidTPS {
                chosenBasis = .stream
                chosenDuration = genSec
                chosenSpeed = genSpeed
            } else if let durationMs, durationMs > 0, durationMs <= Self.maxDurationMs {
                let e2eSec = durationMs / 1000.0
                let e2eSpeed = Double(effectiveOutput) / e2eSec
                guard e2eSpeed.isFinite && e2eSpeed > 0 && e2eSpeed <= Self.maxValidTPS else {
                    return (nil, true)
                }
                chosenBasis = .e2e
                chosenDuration = e2eSec
                chosenSpeed = e2eSpeed
            } else {
                return (nil, true)
            }
        } else if let durationMs, durationMs > 0, durationMs <= Self.maxDurationMs {
            let e2eSec = durationMs / 1000.0
            let e2eSpeed = Double(effectiveOutput) / e2eSec
            guard e2eSpeed.isFinite && e2eSpeed > 0 && e2eSpeed <= Self.maxValidTPS else {
                return (nil, true)
            }
            chosenBasis = .e2e
            chosenDuration = e2eSec
            chosenSpeed = e2eSpeed
        } else {
            return (nil, true)
        }

        let sampleID: String
        if let responseID = Self.nonEmptyString(uiEvent["response_id"]) {
            sampleID = "qwen:\(sid):\(responseID)"
        } else if let uuid = Self.nonEmptyString(row["uuid"]) ?? Self.nonEmptyString(row["id"]) {
            sampleID = "qwen:\(sid):\(uuid)"
        } else {
            let digest = HistoryStore.digest("\(sid)|\(completedAt.timeIntervalSince1970)|\(model)|\(effectiveOutput)|\(chosenDuration)")
            sampleID = "qwen:\(sid):d:\(digest)"
        }

        let entry = QwenSpeedEntry(
            sampleID: sampleID,
            completedAt: completedAt,
            model: model,
            input: input,
            inputReported: inputReported,
            output: effectiveOutput,
            reasoning: thoughts,
            duration: chosenDuration,
            speed: chosenSpeed,
            basis: chosenBasis,
            firstToken: validTTFT
        )
        return (entry, true)
    }

    /// Parses legacy Gemini-fork monolithic `tmp/*/chats/session-*.json` files for usage backfill.
    static func parseLegacySessionUsage(data: Data, path: String, fallbackDate: Date) -> [UsageBucket] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let messages = root["messages"] as? [[String: Any]] else {
            return []
        }
        let sid = nonEmptyString(root["sessionId"]) ?? QwenHome.fallbackSessionID(fromPath: path)
        let sessionDate = (root["lastUpdated"] as? String).flatMap(ISO8601DateParser.parse)
            ?? (root["startTime"] as? String).flatMap(ISO8601DateParser.parse)
            ?? fallbackDate

        var buckets: [UsageBucket] = []
        for (index, msg) in messages.enumerated() {
            guard let msgType = nonEmptyString(msg["type"]),
                  msgType == "gemini" || msgType == "assistant",
                  let tokens = msg["tokens"] as? [String: Any] else {
                continue
            }
            let inputRaw = optionalNonNegativeInt64(tokens, "input")
                ?? optionalNonNegativeInt64(tokens, "promptTokenCount")
            let input = inputRaw ?? 0
            let inputReported = (inputRaw != nil)
            let rawOutput = optionalNonNegativeInt64(tokens, "output")
                ?? optionalNonNegativeInt64(tokens, "candidatesTokenCount")
                ?? 0
            let cachedInput = optionalNonNegativeInt64(tokens, "cached")
                ?? optionalNonNegativeInt64(tokens, "cachedContentTokenCount")
            let thoughts = optionalNonNegativeInt64(tokens, "thoughts")
                ?? optionalNonNegativeInt64(tokens, "thoughtsTokenCount")
                ?? 0
            let totalRaw = optionalNonNegativeInt64(tokens, "total")
                ?? optionalNonNegativeInt64(tokens, "totalTokenCount")
            let authType = nonEmptyString(msg["authType"])
                ?? nonEmptyString(root["authType"])
                ?? (msgType == "gemini" ? "gemini" : nil)

            let effectiveOutput = normalizeOutputTokens(
                input: input,
                rawOutput: rawOutput,
                thoughts: thoughts,
                total: totalRaw,
                authType: authType
            )
            guard !(input == 0 && effectiveOutput == 0 && (cachedInput ?? 0) == 0) else { continue }

            let msgDate = (msg["timestamp"] as? String).flatMap(ISO8601DateParser.parse) ?? sessionDate
            let msgID = nonEmptyString(msg["id"]) ?? "msg-\(index)"
            let model = nonEmptyString(msg["model"]) ?? "unknown"
            buckets.append(UsageBucket(
                source: .qwen,
                scope: "qwen:\(sid):\(msgID)",
                model: model,
                kind: .call,
                start: msgDate,
                input: input,
                inputReported: inputReported,
                cachedInput: cachedInput,
                output: effectiveOutput,
                reasoning: thoughts,
                total: nil,
                complete: true
            ))
        }
        return buckets
    }

    static func nonEmptyString(_ value: Any?) -> String? {
        guard let raw = value as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func optionalNonNegativeInt64(_ dict: [String: Any], _ key: String) -> Int64? {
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

    static func optionalFiniteDouble(_ dict: [String: Any], _ key: String) -> Double? {
        guard let raw = dict[key], !(raw is NSNull) else { return nil }
        if let number = raw as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
            let value = number.doubleValue
            return value.isFinite ? value : nil
        }
        if let value = raw as? Double { return value.isFinite ? value : nil }
        if let value = raw as? Int64 { return Double(value) }
        if let value = raw as? Int { return Double(value) }
        return nil
    }

    private static func isToolResultUserRow(_ row: [String: Any]) -> Bool {
        guard let message = row["message"] as? [String: Any] else { return false }
        if let parts = message["parts"] as? [[String: Any]] {
            return parts.contains { $0["functionResponse"] != nil }
        }
        if let content = message["content"] as? [[String: Any]] {
            return content.contains { ($0["type"] as? String) == "tool_result" }
        }
        return false
    }

    private static func extractUserText(from row: [String: Any]) -> String? {
        if let message = row["message"] as? [String: Any] {
            if let text = nonEmptyString(message["content"]) {
                return text
            }
            if let parts = message["parts"] as? [[String: Any]] {
                for part in parts {
                    if let text = nonEmptyString(part["text"]) {
                        return text
                    }
                }
            }
            if let blocks = message["content"] as? [[String: Any]] {
                for block in blocks {
                    if (block["type"] as? String) == "text",
                       let text = nonEmptyString(block["text"]) {
                        return text
                    }
                }
            }
        }
        return nonEmptyString(row["content"])
    }
}

// MARK: - Live Qwen Code SpeedSourceReader

final class QwenReader: SpeedSourceReader {
    let source: SourceMode = .qwen

    private final class SessionFileState {
        let path: String
        let parser: QwenSessionParser
        var stamp = ""
        var inode: UInt64 = 0
        var offset: UInt64 = 0
        var remainder = Data()
        var skipPartialLeadingLine = false

        var entries: [QwenSpeedEntry] = []
        private var seenSampleIDs = Set<String>()
        private var seenSampleOrder: [String] = []

        var awaitingResponse = false
        var lastUserAt = Date.distantPast
        var lastEventAt = Date.distantPast
        var turnOutput: Int64 = 0
        var turnGenSeconds: Double = 0

        private let tailBytes: UInt64 = 8 * 1024 * 1024
        private let fullReadLimit: UInt64 = 16 * 1024 * 1024
        private let headerBytes = 64 * 1024
        private let maxSamples = 300
        private let maxLineBytes = 4 * 1024 * 1024
        private static let inFlightWindow: TimeInterval = 120

        init(path: String) {
            self.path = path
            self.parser = QwenSessionParser(path: path)
        }

        func inFlightStart(at now: Date) -> Date? {
            guard awaitingResponse else { return nil }
            let age = now.timeIntervalSince(lastUserAt)
            guard age >= -2 && age < Self.inFlightWindow else { return nil }
            return lastUserAt
        }

        func liveTPS(at now: Date) -> Double? {
            guard inFlightStart(at: now) != nil, turnOutput > 0, turnGenSeconds > 0 else { return nil }
            return Double(turnOutput) / turnGenSeconds
        }

        func update(stamp: String, inode: UInt64, size: UInt64) {
            if stamp == self.stamp { return }
            if inode != self.inode || size < offset {
                reset(inode: inode)
            }
            self.inode = inode
            if size == offset {
                self.stamp = stamp
                return
            }
            guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { return }
            defer { try? handle.close() }
            do {
                var from = offset
                if from == 0 && size > fullReadLimit {
                    readHeaderMetadata(handle: handle, limit: headerBytes)
                    from = size - tailBytes
                    skipPartialLeadingLine = true
                }
                try handle.seek(toOffset: from)
                offset = from
                while true {
                    guard let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty else { break }
                    offset += UInt64(chunk.count)
                    consume(chunk)
                }
                if !remainder.isEmpty && !skipPartialLeadingLine {
                    if ingestLine(remainder) {
                        remainder.removeAll(keepingCapacity: true)
                    }
                }
                self.stamp = stamp
            } catch {
                return
            }
        }

        private func reset(inode: UInt64) {
            self.inode = inode
            offset = 0
            remainder.removeAll()
            skipPartialLeadingLine = false
            parser.reset()
            entries.removeAll()
            seenSampleIDs.removeAll()
            seenSampleOrder.removeAll()
            awaitingResponse = false
            lastUserAt = .distantPast
            lastEventAt = .distantPast
            turnOutput = 0
            turnGenSeconds = 0
        }

        private func readHeaderMetadata(handle: FileHandle, limit: Int) {
            do {
                try handle.seek(toOffset: 0)
                guard let data = try handle.read(upToCount: limit), !data.isEmpty else { return }
                let lines = data.split(separator: 0x0A, omittingEmptySubsequences: false)
                let completeCount = data.last == 0x0A ? lines.count : max(0, lines.count - 1)
                for index in 0..<completeCount {
                    parser.parseHeaderOnly(Data(lines[index]))
                }
            } catch {
                return
            }
        }

        private func consume(_ chunk: Data) {
            remainder.append(chunk)
            var cursor = remainder.startIndex
            if skipPartialLeadingLine {
                if let nl = remainder[cursor...].firstIndex(of: 0x0A) {
                    cursor = nl + 1
                    skipPartialLeadingLine = false
                } else {
                    if remainder.count > maxLineBytes { remainder.removeAll() }
                    return
                }
            }
            while let nl = remainder[cursor...].firstIndex(of: 0x0A) {
                _ = ingestLine(Data(remainder[cursor..<nl]))
                cursor = nl + 1
            }
            if cursor > remainder.startIndex {
                remainder.removeSubrange(remainder.startIndex..<cursor)
            }
            if remainder.count > maxLineBytes {
                remainder.removeAll()
                skipPartialLeadingLine = true
            }
        }

        @discardableResult
        private func ingestLine(_ line: Data) -> Bool {
            guard !line.isEmpty,
                  let event = parser.parseLine(line) else {
                return false
            }
            switch event {
            case .user(let ts, let isToolResult):
                awaitingResponse = true
                lastUserAt = ts
                if ts > lastEventAt { lastEventAt = ts }
                if !isToolResult {
                    turnOutput = 0
                    turnGenSeconds = 0
                }
            case .assistant(let ts, _):
                awaitingResponse = false
                if let ts, ts > lastEventAt { lastEventAt = ts }
            case .telemetry(let speed, let clearsInFlight):
                if clearsInFlight {
                    awaitingResponse = false
                }
                if let speed {
                    if speed.completedAt > lastEventAt { lastEventAt = speed.completedAt }
                    if seenSampleIDs.insert(speed.sampleID).inserted {
                        seenSampleOrder.append(speed.sampleID)
                        if seenSampleOrder.count > 2000 {
                            seenSampleIDs.remove(seenSampleOrder.removeFirst())
                        }
                        entries.append(speed)
                        entries.sort { $0.completedAt < $1.completedAt }
                        if entries.count > maxSamples {
                            entries.removeFirst(entries.count - maxSamples)
                        }
                        turnOutput = clampedAdd(turnOutput, speed.output)
                        turnGenSeconds += speed.duration
                    }
                }
            }
            return true
        }
    }

    private let homePath: String
    private var fileStates: [String: SessionFileState] = [:]
    private(set) var entries: [QwenSpeedEntry] = []
    private(set) var sessionID = ""
    private(set) var inFlightStart: Date?
    private(set) var path = ""
    private(set) var turnOutput: Int64 = 0
    private(set) var turnGenSeconds: Double = 0
    private(set) var sessions: [SessionSummary] = []

    init(home: String = QwenHome.path()) {
        self.homePath = home
    }

    var hasOnceData: Bool { !sessionID.isEmpty || !entries.isEmpty || inFlightStart != nil }

    func liveTPS() -> Double? {
        guard inFlightStart != nil, turnOutput > 0, turnGenSeconds > 0 else { return nil }
        return Double(turnOutput) / turnGenSeconds
    }

    func poll(forceScan: Bool, now: Date) {
        poll(now: now)
    }

    func poll(now: Date = Date()) {
        let fm = FileManager.default
        let allFiles = QwenHome.jsonlSessionFiles(in: homePath)
        guard !allFiles.isEmpty else {
            clear()
            return
        }

        let cutoff = now.addingTimeInterval(-SpeedSummary.multiSessionWindow)
        var newest: (path: String, date: Date, stamp: String, inode: UInt64, size: UInt64)?
        var recent: [(path: String, date: Date, stamp: String, inode: UInt64, size: UInt64)] = []
        for file in allFiles {
            guard let attrs = try? fm.attributesOfItem(atPath: file),
                  let date = attrs[.modificationDate] as? Date else { continue }
            let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
            let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
            let stamp = "\(inode):\(size):\(date.timeIntervalSince1970)"
            if newest == nil || date > newest!.date { newest = (file, date, stamp, inode, size) }
            if date >= cutoff { recent.append((file, date, stamp, inode, size)) }
        }
        recent.sort { $0.date > $1.date }
        var candidates = Array(recent.prefix(8))
        if let newest, !candidates.contains(where: { $0.path == newest.path }) {
            candidates.insert(newest, at: 0)
        }
        guard !candidates.isEmpty else {
            clear()
            return
        }

        let keep = Set(candidates.map(\.path))
        fileStates = fileStates.filter { keep.contains($0.key) }

        var parsed: [SessionFileState] = []
        for candidate in candidates {
            let state = fileStates[candidate.path] ?? SessionFileState(path: candidate.path)
            state.update(stamp: candidate.stamp, inode: candidate.inode, size: candidate.size)
            fileStates[candidate.path] = state
            parsed.append(state)
        }
        guard !parsed.isEmpty else { return }

        let primary = parsed.filter { $0.inFlightStart(at: now) != nil }.max(by: { $0.lastEventAt < $1.lastEventAt })
            ?? parsed.filter { !$0.entries.isEmpty }.max(by: {
                ($0.entries.last?.completedAt ?? .distantPast) < ($1.entries.last?.completedAt ?? .distantPast)
            })
            ?? parsed[0]

        path = primary.path
        sessionID = primary.parser.effectiveSessionID
        entries = primary.entries
        inFlightStart = primary.inFlightStart(at: now)
        turnOutput = primary.turnOutput
        turnGenSeconds = primary.turnGenSeconds

        var seen = Set<String>()
        sessions = parsed.compactMap { state -> SessionSummary? in
            let sid = state.parser.effectiveSessionID
            guard seen.insert(sid).inserted else { return nil }
            let activeStart = state.inFlightStart(at: now)
            let isActive = activeStart != nil
            let lastEntry = state.entries.last
            let activityAt = max(isActive ? max(activeStart ?? .distantPast, state.lastEventAt) : .distantPast,
                                 lastEntry?.completedAt ?? .distantPast)
            guard isActive || (lastEntry != nil && activityAt >= cutoff) else { return nil }
            return SessionSummary(
                id: sid,
                title: SessionSummary.cleanTitle(state.parser.title, fallback: sid),
                active: isActive,
                live: state.liveTPS(at: now),
                last: lastEntry?.speed,
                activityAt: activityAt,
                inFlightStart: activeStart
            )
        }
    }

    private func clear() {
        sessionID = ""
        path = ""
        entries = []
        inFlightStart = nil
        turnOutput = 0
        turnGenSeconds = 0
        sessions = []
        fileStates.removeAll()
    }

    var medianTPS: Double {
        let values = entries.map(\.speed).sorted()
        guard !values.isEmpty else { return 0 }
        let mid = values.count / 2
        return values.count % 2 == 1 ? values[mid] : (values[mid - 1] + values[mid]) / 2
    }

    func snapshot(now: Date = Date()) -> SourceSnapshot {
        let active = inFlightStart != nil
        let live = liveTPS()
        let lastEntry = entries.last
        let last = lastEntry?.speed
        let completed = lastEntry?.completedAt
        let measurement = L10n.text("Completed calls: streaming speed when available, otherwise end to end. This turn combines those calls without the time between them.")
        let summary = SpeedSummary(
            name: source.label,
            active: active,
            live: live,
            last: last,
            completedAt: completed,
            history: entries.map { CallHistoryPoint(completedAt: $0.completedAt, speed: $0.speed) },
            model: lastEntry?.model ?? "",
            measurement: measurement,
            sessions: sessions,
            metrics: lastEntry.map {
                CallMetrics(
                    input: $0.inputReported ? $0.input : nil,
                    output: $0.output,
                    firstToken: $0.firstToken
                )
            }
        )
        let status = active ? "active" : (entries.isEmpty ? "no data" : "ready")
        let diagPath = path.isEmpty ? (homePath as NSString).appendingPathComponent("projects") : path
        return SourceSnapshot(
            source: source,
            summary: summary,
            activityDate: max(completed ?? .distantPast, inFlightStart ?? .distantPast),
            inFlightStart: inFlightStart,
            liveSpeed: live,
            hasData: !entries.isEmpty || active,
            diagnostic: SourceDiagnostic(source: source, path: diagPath, status: status, sampleCount: entries.count)
        )
    }

    func completedSpeedSamples(now: Date = Date()) -> [SpeedHistorySample] {
        var seen = Set<String>()
        var result: [SpeedHistorySample] = []
        for state in fileStates.values {
            for entry in state.entries {
                guard seen.insert(entry.sampleID).inserted,
                      let sample = entry.toHistorySample() else { continue }
                result.append(sample)
            }
        }
        return result.sorted { $0.completedAt < $1.completedAt }
    }

    func onceLines(now: Date = Date()) -> [String] {
        var lines = ["session:   \(sessionID)", "responses: \(entries.count)"]
        if let entry = entries.last {
            let basisText = entry.basis == .stream ? L10n.text("Streaming") : L10n.text("End to end")
            lines.append("last:      \(Fmt.tps(entry.speed)) tok/s  (\(basisText))  elapsed \(Fmt.secs(entry.duration))  output \(entry.output)")
        }
        lines.append("median:    \(Fmt.tps(medianTPS)) tok/s")
        lines.append("live:      \(liveTPS().map { Fmt.tps($0) } ?? "-") tok/s  turn output \(turnOutput)")
        return lines
    }
}

// MARK: - Qwen Code Usage Collector

final class QwenUsageCollector: UsageSourceCollector {
    let source: SourceMode = .qwen
    static let checkpointSource = "qwen"
    private static let jsonlParserVersion = "1"
    private static let legacyParserVersion = "legacy-1"
    private static let maxLegacyJSONBytes: off_t = 32 * 1024 * 1024

    private let homePath: String
    private let batchLimit: Int
    private let maxSkipBudget: Int64
    private(set) var filesReadCount = 0

    init(
        home: String = QwenHome.path(),
        batchLimit: Int = 80,
        maxSkipBudget: Int64 = jsonlMaxSkipBudget
    ) {
        self.homePath = home
        self.batchLimit = max(1, batchLimit)
        self.maxSkipBudget = maxSkipBudget
    }

    func collect(store: HistoryStore, now: Date) {
        _ = collectWithReport(store: store, now: now)
    }

    func collectWithReport(store: HistoryStore, now: Date) -> SourceCollectReport {
        let savedCheckpoints = store.checkpoints(source: Self.checkpointSource)

        var jsonlFilesList: [(path: String, date: Date, size: Int64, needsScan: Bool, checkpoint: IngestCheckpoint?)] = []
        for path in QwenHome.jsonlSessionFiles(in: homePath) {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                  let size = (attrs[.size] as? NSNumber)?.int64Value,
                  let date = attrs[.modificationDate] as? Date else { continue }
            let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
            let checkpoint = savedCheckpoints[path]
            let needsScan = jsonlNeedsScan(
                checkpoint,
                parserVersion: Self.jsonlParserVersion,
                inode: inode,
                size: size,
                mtime: date.timeIntervalSince1970
            )
            jsonlFilesList.append((path, date, size, needsScan, checkpoint))
        }

        var legacyFilesList: [(path: String, date: Date, stamp: LocalFileStamp, needsScan: Bool)] = []
        for path in QwenHome.legacySessionFiles(in: homePath) {
            guard let stamp = LocalFileStamp(path) else { continue }
            let date = Date(timeIntervalSince1970: Double(stamp.modifiedSeconds) + Double(stamp.modifiedNanos) / 1e9)
            let checkpoint = savedCheckpoints[path]
            let upToDate = checkpoint?.parserVersion == Self.legacyParserVersion
                && checkpoint?.complete == true
                && checkpoint?.progress == stamp.fingerprint
            legacyFilesList.append((path, date, stamp, !upToDate))
        }

        guard !jsonlFilesList.isEmpty || !legacyFilesList.isEmpty else {
            return SourceCollectReport(usagePhase: .idle)
        }

        let pendingJSONL = jsonlFilesList
            .filter(\.needsScan)
            .sorted { lhs, rhs in
                if lhs.date != rhs.date { return lhs.date > rhs.date }
                return lhs.path < rhs.path
            }
        let pendingLegacy = legacyFilesList
            .filter(\.needsScan)
            .sorted { lhs, rhs in
                if lhs.date != rhs.date { return lhs.date > rhs.date }
                return lhs.path < rhs.path
            }

        guard !pendingJSONL.isEmpty || !pendingLegacy.isEmpty else {
            return SourceCollectReport(usagePhase: .ok, usageRecordsWritten: 0)
        }

        var totalWritten = 0
        var attempts = 0
        var errorCount = 0
        var firstError: String?

        let jsonlBatch = Array(pendingJSONL.prefix(batchLimit))
        for file in jsonlBatch {
            attempts += 1
            let parser = QwenSessionParser(path: file.path)
            if file.size > 0 { filesReadCount += 1 }
            let result = scanJSONL(
                path: file.path,
                checkpointSource: Self.checkpointSource,
                store: store,
                parserVersion: Self.jsonlParserVersion,
                now: now,
                existingCheckpoint: .some(file.checkpoint),
                maxSkipBudget: maxSkipBudget,
                restoreState: { parser.restoreState($0) },
                saveState: { parser.encodeState() },
                parse: { parser.parseUsage($0) }
            )
            totalWritten += result.recordsWritten
            if let error = result.error {
                errorCount += 1
                if firstError == nil { firstError = error }
            }
        }

        let remainingBudget = max(0, batchLimit - jsonlBatch.count)
        let legacyBatch = Array(pendingLegacy.prefix(remainingBudget))
        for file in legacyBatch {
            attempts += 1
            let result = scanLegacyFile(
                path: file.path,
                beforeStamp: file.stamp,
                fallbackDate: file.date,
                store: store,
                now: now
            )
            totalWritten += result.written
            if let error = result.error {
                errorCount += 1
                if firstError == nil { firstError = error }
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
        let totalPending = pendingJSONL.count + pendingLegacy.count
        let scannedCount = jsonlBatch.count + legacyBatch.count
        let detail = totalPending > scannedCount
            ? "Scanned \(scannedCount) of \(totalPending) pending Qwen Code sessions"
            : nil
        return SourceCollectReport(
            usagePhase: phase,
            usageRecordsWritten: totalWritten,
            usageError: firstError,
            detail: detail
        )
    }

    private func scanLegacyFile(
        path: String,
        beforeStamp: LocalFileStamp,
        fallbackDate: Date,
        store: HistoryStore,
        now: Date
    ) -> (written: Int, error: String?) {
        guard beforeStamp.size <= Self.maxLegacyJSONBytes else {
            let cp = IngestCheckpoint(
                source: Self.checkpointSource,
                location: path,
                progress: beforeStamp.fingerprint,
                parserVersion: Self.legacyParserVersion,
                complete: true,
                updatedAt: now
            )
            let ok = store.saveUsageCommit([], checkpoint: cp)
            return (0, ok ? nil : "Failed to save Qwen legacy checkpoint")
        }
        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else {
            return (0, "Unable to open \(path)")
        }
        defer { try? handle.close() }
        filesReadCount += 1
        let data: Data
        do {
            data = try handle.readToEnd() ?? Data()
        } catch {
            return (0, error.localizedDescription)
        }

        let buckets = QwenSessionParser.parseLegacySessionUsage(data: data, path: path, fallbackDate: fallbackDate)
        let afterStamp = LocalFileStamp(path)
        let stable = (afterStamp == beforeStamp)
        let cp = IngestCheckpoint(
            source: Self.checkpointSource,
            location: path,
            progress: stable ? beforeStamp.fingerprint : "",
            parserVersion: Self.legacyParserVersion,
            complete: stable,
            updatedAt: now
        )
        if buckets.isEmpty {
            let ok = store.saveUsageCommit([], checkpoint: cp)
            return (0, ok ? nil : "Failed to save Qwen legacy checkpoint")
        }
        let written = store.saveUsage(buckets, checkpoint: cp)
        if written > 0 {
            return (written, nil)
        }
        let landed = store.checkpoint(source: cp.source, location: cp.location)
        let ok = landed?.progress == cp.progress
            && landed?.parserVersion == cp.parserVersion
            && landed?.complete == cp.complete
        return (0, ok ? nil : "Failed to commit Qwen legacy usage batch")
    }
}

// MARK: - Qwen Code Speed Backfiller

final class QwenSpeedBackfiller: SpeedBackfillSource {
    let source: SourceMode = .qwen
    static let checkpointSource = "qwen:speed"
    private static let parserVersion = "1"
    private static let defaultMaxBytesPerPass: Int64 = 32 * 1024 * 1024

    private let homePath: String
    private let batchLimit: Int
    private let maxBytesPerPass: Int64
    private let maxSkipBudget: Int64
    private(set) var filesReadCount = 0

    init(
        home: String = QwenHome.path(),
        batchLimit: Int = 50,
        maxBytesPerPass: Int64 = QwenSpeedBackfiller.defaultMaxBytesPerPass,
        maxSkipBudget: Int64 = jsonlMaxSkipBudget
    ) {
        self.homePath = home
        self.batchLimit = max(1, batchLimit)
        self.maxBytesPerPass = maxBytesPerPass
        self.maxSkipBudget = maxSkipBudget
    }

    func backfill(store: HistoryStore, now: Date) -> SourceCollectReport {
        let savedCheckpoints = store.checkpoints(source: Self.checkpointSource)
        var files: [(path: String, date: Date, needsScan: Bool, checkpoint: IngestCheckpoint?)] = []
        for path in QwenHome.jsonlSessionFiles(in: homePath) {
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
            let parser = QwenSessionParser(path: file.path)
            let result = scanSpeedFile(
                path: file.path,
                existingCheckpoint: file.checkpoint,
                parser: parser,
                store: store,
                now: now
            )
            if result.didReadFile { filesReadCount += 1 }
            totalWritten += result.samplesWritten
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
        let detail = pending.count > batch.count
            ? "Backfilled \(batch.count) of \(pending.count) pending Qwen Code sessions"
            : nil
        return SourceCollectReport(
            speedBackfillPhase: phase,
            speedSamplesWritten: totalWritten,
            speedBackfillError: firstError,
            detail: detail
        )
    }

    private func scanSpeedFile(
        path: String,
        existingCheckpoint: IngestCheckpoint?,
        parser: QwenSessionParser,
        store: HistoryStore,
        now: Date
    ) -> (samplesWritten: Int, didReadFile: Bool, error: String?) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = (attrs[.size] as? NSNumber)?.int64Value,
              let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 else {
            return (0, false, nil)
        }
        let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0

        var offset: Int64 = 0
        var reusedCheckpoint = false
        var savedMtimeMatches = false
        var skippingOversizedLine = false
        if existingCheckpoint?.parserVersion == Self.parserVersion, let progress = existingCheckpoint?.progress {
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
                    parser.restoreState(savedState)
                }
            }
        }

        func makeCheckpoint(
            _ newOffset: Int64,
            complete: Bool,
            skippingLine: Bool = false,
            readInode: UInt64? = nil,
            includeState: Bool = true
        ) -> IngestCheckpoint {
            let matched = readInode.map { $0 == inode } ?? true
            let safeOffset = matched ? newOffset : 0
            let stillSkipping = matched && skippingLine && safeOffset < size
            let skipSuffix = stillSkipping ? ":skip" : ""
            let stateSuffix: String
            if matched && includeState, let encoded = parser.encodeState(), !encoded.isEmpty {
                stateSuffix = ";s=\(encoded)"
            } else {
                stateSuffix = ""
            }
            return IngestCheckpoint(
                source: Self.checkpointSource,
                location: path,
                progress: "\(inode):\(safeOffset):\(Int64(mtime)):\(jsonlTailDigest(path, safeOffset))\(skipSuffix)\(stateSuffix)",
                parserVersion: Self.parserVersion,
                complete: matched && complete && !stillSkipping && safeOffset >= size,
                updatedAt: now
            )
        }

        guard size > offset else {
            if !(reusedCheckpoint && savedMtimeMatches && existingCheckpoint?.complete == true) {
                let cp = makeCheckpoint(offset, complete: true)
                let committed = store.saveSpeedCommitCount([], checkpoint: cp)
                return (0, false, committed.committed ? nil : "Failed to save Qwen speed backfill checkpoint")
            }
            return (0, false, nil)
        }

        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else {
            return (0, false, "Unable to open \(path)")
        }
        defer { try? handle.close() }

        do {
            var seen = Set<String>()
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
                    if let sample = parser.parseSpeedHistory(line),
                       sample.isValid,
                       seen.insert(sample.sampleID).inserted {
                        samples.append(sample)
                    }
                    cursor = newline + 1
                    consumed = data.distance(from: data.startIndex, to: cursor)
                }
                let reachedEnd = Int64(data.count) == size - currentOffset && data.count == limit
                if cursor < data.endIndex && reachedEnd {
                    if let sample = parser.parseSpeedHistory(Data(data[cursor...])),
                       sample.isValid,
                       seen.insert(sample.sampleID).inserted {
                        samples.append(sample)
                    }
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
                return (0, true, nil)
            }
            guard let after = try? FileManager.default.attributesOfItem(atPath: path),
                  let afterSize = (after[.size] as? NSNumber)?.int64Value else {
                return (0, true, nil)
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
            let committed = store.saveSpeedCommitCount(rotated ? [] : samples, checkpoint: cp)
            return (
                committed.committed ? committed.inserted : 0,
                true,
                committed.committed ? nil : "Failed to commit Qwen speed backfill batch"
            )
        } catch {
            return (0, true, error.localizedDescription)
        }
    }
}
