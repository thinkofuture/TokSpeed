import Foundation

// MARK: - Pi directory resolution

enum PiHome {
    static func sessionsDir(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String = NSHomeDirectory()
    ) -> String {
        if let explicit = environment["PI_CODING_AGENT_SESSION_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            return (explicit as NSString).expandingTildeInPath
        }
        if let agentDir = environment["PI_CODING_AGENT_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !agentDir.isEmpty {
            return ((agentDir as NSString).expandingTildeInPath as NSString).appendingPathComponent("sessions")
        }
        return (home as NSString).appendingPathComponent(".pi/agent/sessions")
    }

    static func fallbackSessionID(fromPath path: String) -> String {
        let filename = (path as NSString).lastPathComponent
        if filename.hasSuffix(".jsonl") {
            let trimmed = String(filename.dropLast(6))
            if !trimmed.isEmpty { return trimmed }
        }
        return filename
    }
}

// MARK: - Shared Pi JSONL parser (used by live reader, usage collector, and speed backfiller)

struct PiSpeedEntry: Equatable {
    let sampleID: String
    let completedAt: Date
    let model: String
    let input: Int64
    let inputReported: Bool
    let cachedInput: Int64?
    let output: Int64
    let reasoning: Int64
    let duration: Double
    let speed: Double

    func toHistorySample() -> SpeedHistorySample? {
        let sample = SpeedHistorySample(
            source: .pi,
            sampleID: sampleID,
            completedAt: completedAt,
            output: output,
            duration: duration,
            speed: speed,
            basis: .e2e,
            model: model,
            firstToken: nil
        )
        return sample.isValid ? sample : nil
    }
}

enum PiParsedEvent {
    case header
    case user(at: Date)
    case toolResult(at: Date)
    case assistant(at: Date?, usage: UsageBucket?, speed: PiSpeedEntry?)
    case auxiliaryUsage(UsageBucket)
}

final class PiSessionParser {
    private static let maxDurationMs: Double = 86_400_000
    private static let maxValidTPS: Double = 50_000

    private struct EncodedState: Codable {
        let sessionID: String
    }

    let fallbackSessionID: String
    private(set) var sessionID: String = ""
    private(set) var cwd: String = ""
    private(set) var sessionName: String = ""
    private(set) var firstUser: String = ""

    var effectiveSessionID: String {
        sessionID.isEmpty ? fallbackSessionID : sessionID
    }

    var title: String {
        if !sessionName.isEmpty { return sessionName }
        if !firstUser.isEmpty { return firstUser }
        if !cwd.isEmpty {
            let dirName = (cwd as NSString).lastPathComponent
            if !dirName.isEmpty && dirName != "/" { return dirName }
        }
        return effectiveSessionID
    }

    init(path: String) {
        self.fallbackSessionID = PiHome.fallbackSessionID(fromPath: path)
    }

    func reset() {
        sessionID = ""
        cwd = ""
        sessionName = ""
        firstUser = ""
    }

    func restoreState(_ encoded: String) {
        guard let data = Data(base64Encoded: encoded),
              let state = try? JSONDecoder().decode(EncodedState.self, from: data),
              !state.sessionID.isEmpty else { return }
        sessionID = state.sessionID
    }

    func encodeState() -> String? {
        guard !sessionID.isEmpty else { return nil }
        let state = EncodedState(sessionID: String(sessionID.prefix(256)))
        guard let data = try? JSONEncoder().encode(state), data.count <= 4096 else { return nil }
        return data.base64EncodedString()
    }

    func parseLine(_ line: Data) -> PiParsedEvent? {
        guard !line.isEmpty,
              let row = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
            return nil
        }
        return parseRow(row)
    }

    func parseHeaderOnly(_ line: Data) {
        guard !line.isEmpty,
              let row = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
            return
        }
        let type = row["type"] as? String ?? ""
        if type == "session" {
            if let id = Self.nonEmptyString(row["id"]) { sessionID = id }
            if let dir = Self.nonEmptyString(row["cwd"]) { cwd = dir }
        } else if type == "session_info" {
            if let name = Self.nonEmptyString(row["name"]) { sessionName = name }
        } else if type == "message", firstUser.isEmpty,
                  let message = row["message"] as? [String: Any],
                  Self.nonEmptyString(message["role"]) == "user",
                  let text = Self.extractMessageText(message["content"]) {
            firstUser = text
        }
    }

    func parseUsage(_ line: Data) -> UsageBucket? {
        guard let event = parseLine(line) else { return nil }
        switch event {
        case .assistant(_, let usage, _):
            return usage
        case .auxiliaryUsage(let usage):
            return usage
        case .header, .user, .toolResult:
            return nil
        }
    }

    func parseSpeedHistory(_ line: Data) -> SpeedHistorySample? {
        guard let event = parseLine(line) else { return nil }
        switch event {
        case .assistant(_, _, let speed):
            return speed?.toHistorySample()
        case .header, .user, .toolResult, .auxiliaryUsage:
            return nil
        }
    }

    private func parseRow(_ row: [String: Any]) -> PiParsedEvent? {
        let type = row["type"] as? String ?? ""

        switch type {
        case "session":
            if let id = Self.nonEmptyString(row["id"]) { sessionID = id }
            if let dir = Self.nonEmptyString(row["cwd"]) { cwd = dir }
            return .header

        case "session_info":
            if let name = Self.nonEmptyString(row["name"]) { sessionName = name }
            return nil

        case "message":
            guard let message = row["message"] as? [String: Any],
                  let role = Self.nonEmptyString(message["role"]) else {
                return nil
            }
            let entryID = Self.nonEmptyString(row["id"])
            let entryDate = (row["timestamp"] as? String).flatMap(ISO8601DateParser.parse)
            let msgStartMs = Self.optionalFiniteDouble(message, "timestamp")
            let msgDate = msgStartMs.flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0 / 1000.0) : nil }

            if role == "user" {
                if firstUser.isEmpty, let text = Self.extractMessageText(message["content"]) {
                    firstUser = text
                }
                guard let ts = entryDate ?? msgDate else { return nil }
                return .user(at: ts)
            }

            if role == "toolResult" || role == "tool_result" {
                guard let ts = entryDate ?? msgDate else { return nil }
                return .toolResult(at: ts)
            }

            guard role == "assistant" else { return nil }

            // Skip in-progress placeholder rows.
            if Self.nonEmptyString(message["stopReason"]) == "pending" {
                return nil
            }

            let model = Self.nonEmptyString(message["responseModel"])
                ?? Self.nonEmptyString(message["model"])
                ?? "unknown"
            let durationMs = Self.optionalFiniteDouble(message, "durationMs")

            var usageBucket: UsageBucket?
            var speedEntry: PiSpeedEntry?

            if let usage = message["usage"] as? [String: Any] {
                let parsedUsage = Self.extractUsageFields(usage)
                let bucketStart = entryDate ?? msgDate
                let completedAt: Date?
                if let entryDate {
                    completedAt = entryDate
                } else if let msgStartMs, msgStartMs > 0,
                          let durationMs, durationMs > 0, durationMs <= Self.maxDurationMs {
                    completedAt = Date(timeIntervalSince1970: (msgStartMs + durationMs) / 1000.0)
                } else {
                    completedAt = nil
                }

                let stableScope = makeScope(
                    entryID: entryID,
                    timestamp: bucketStart ?? completedAt,
                    model: model,
                    input: parsedUsage.input,
                    output: parsedUsage.output,
                    cachedInput: parsedUsage.cachedInput,
                    reasoning: parsedUsage.reasoning
                )

                if let bucketStart,
                   !(parsedUsage.input == 0 && parsedUsage.output == 0 && (parsedUsage.cachedInput ?? 0) == 0) {
                    usageBucket = UsageBucket(
                        source: .pi,
                        scope: stableScope,
                        model: model,
                        kind: .call,
                        start: bucketStart,
                        input: parsedUsage.input,
                        inputReported: parsedUsage.inputReported,
                        cachedInput: parsedUsage.cachedInput,
                        output: parsedUsage.output,
                        reasoning: parsedUsage.reasoning,
                        total: nil,
                        complete: true
                    )
                }

                if parsedUsage.output > 0,
                   let durationMs, durationMs > 0, durationMs <= Self.maxDurationMs,
                   let completedAt {
                    let duration = durationMs / 1000.0
                    let speed = Double(parsedUsage.output) / duration
                    if speed.isFinite && speed > 0 && speed <= Self.maxValidTPS {
                        speedEntry = PiSpeedEntry(
                            sampleID: stableScope,
                            completedAt: completedAt,
                            model: model,
                            input: parsedUsage.input,
                            inputReported: parsedUsage.inputReported,
                            cachedInput: parsedUsage.cachedInput,
                            output: parsedUsage.output,
                            reasoning: parsedUsage.reasoning,
                            duration: duration,
                            speed: speed
                        )
                    }
                }
            }

            return .assistant(at: entryDate ?? msgDate, usage: usageBucket, speed: speedEntry)

        case "usage", "compaction", "branch_summary":
            guard let entryID = Self.nonEmptyString(row["id"]) else { return nil }
            let message = row["message"] as? [String: Any]
            let details = row["details"] as? [String: Any]
            guard let usage = (row["usage"] as? [String: Any])
                    ?? (message?["usage"] as? [String: Any])
                    ?? (details?["usage"] as? [String: Any]) else {
                return nil
            }
            let entryDate = (row["timestamp"] as? String).flatMap(ISO8601DateParser.parse)
                ?? Self.optionalFiniteDouble(row, "timestamp").flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0 / 1000.0) : nil }
            guard let bucketStart = entryDate else { return nil }

            let parsedUsage = Self.extractUsageFields(usage)
            guard !(parsedUsage.input == 0 && parsedUsage.output == 0 && (parsedUsage.cachedInput ?? 0) == 0) else {
                return nil
            }
            let model = Self.nonEmptyString(row["responseModel"])
                ?? Self.nonEmptyString(row["model"])
                ?? Self.nonEmptyString(message?["responseModel"])
                ?? Self.nonEmptyString(message?["model"])
                ?? "unknown"
            let bucket = UsageBucket(
                source: .pi,
                scope: "pi:\(effectiveSessionID):\(entryID)",
                model: model,
                kind: .call,
                start: bucketStart,
                input: parsedUsage.input,
                inputReported: parsedUsage.inputReported,
                cachedInput: parsedUsage.cachedInput,
                output: parsedUsage.output,
                reasoning: parsedUsage.reasoning,
                total: nil,
                complete: true
            )
            return .auxiliaryUsage(bucket)

        default:
            return nil
        }
    }

    private func makeScope(
        entryID: String?,
        timestamp: Date?,
        model: String,
        input: Int64,
        output: Int64,
        cachedInput: Int64?,
        reasoning: Int64
    ) -> String {
        if let entryID, !entryID.isEmpty {
            return "pi:\(effectiveSessionID):\(entryID)"
        }
        let ts = timestamp?.timeIntervalSince1970 ?? 0
        let digest = HistoryStore.digest("\(effectiveSessionID)|\(ts)|\(model)|\(input)|\(output)|\(cachedInput ?? -1)|\(reasoning)")
        return "pi:\(effectiveSessionID):d:\(digest)"
    }

    private struct UsageFields {
        let input: Int64
        let inputReported: Bool
        let cachedInput: Int64?
        let output: Int64
        let reasoning: Int64
    }

    private static func extractUsageFields(_ usage: [String: Any]) -> UsageFields {
        let inputRaw = optionalNonNegativeInt64(usage, "input")
        let input = inputRaw ?? 0
        let inputReported = (inputRaw != nil)

        let cacheRead = optionalNonNegativeInt64(usage, "cacheRead")
        let cacheWrite = optionalNonNegativeInt64(usage, "cacheWrite")
        let cacheWrite1h = optionalNonNegativeInt64(usage, "cacheWrite1h")
        let cachedInput: Int64?
        if cacheRead == nil && cacheWrite == nil && cacheWrite1h == nil {
            cachedInput = nil
        } else {
            cachedInput = clampedAdd(cacheRead ?? 0, clampedAdd(cacheWrite ?? 0, cacheWrite1h ?? 0))
        }

        let output = optionalNonNegativeInt64(usage, "output") ?? 0
        let reasoning = optionalNonNegativeInt64(usage, "reasoning") ?? 0
        return UsageFields(
            input: input,
            inputReported: inputReported,
            cachedInput: cachedInput,
            output: output,
            reasoning: reasoning
        )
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

    private static func extractMessageText(_ content: Any?) -> String? {
        if let text = nonEmptyString(content) {
            return text
        }
        if let blocks = content as? [[String: Any]] {
            for block in blocks {
                if (block["type"] as? String) == "text",
                   let text = nonEmptyString(block["text"]) {
                    return text
                }
            }
        }
        return nil
    }
}

// MARK: - Live Pi SpeedSourceReader

final class PiReader: SpeedSourceReader {
    let source: SourceMode = .pi

    private final class SessionFileState {
        let path: String
        let parser: PiSessionParser
        var stamp = ""
        var inode: UInt64 = 0
        var offset: UInt64 = 0
        var remainder = Data()
        var skipPartialLeadingLine = false

        var entries: [PiSpeedEntry] = []
        private var seenSampleIDs = Set<String>()
        private var seenSampleOrder: [String] = []

        var lastValidRole: String?
        var lastValidMessageAt = Date.distantPast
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
            self.parser = PiSessionParser(path: path)
        }

        func inFlightStart(at now: Date) -> Date? {
            guard lastValidRole == "user" || lastValidRole == "toolResult" else { return nil }
            let age = now.timeIntervalSince(lastValidMessageAt)
            guard age >= -2 && age < Self.inFlightWindow else { return nil }
            return lastValidMessageAt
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
                // Process a trailing final line without newline if complete JSON.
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
            lastValidRole = nil
            lastValidMessageAt = .distantPast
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
            case .header, .auxiliaryUsage:
                break
            case .user(let ts):
                lastValidRole = "user"
                lastValidMessageAt = ts
                if ts > lastEventAt { lastEventAt = ts }
                turnOutput = 0
                turnGenSeconds = 0
            case .toolResult(let ts):
                lastValidRole = "toolResult"
                lastValidMessageAt = ts
                if ts > lastEventAt { lastEventAt = ts }
            case .assistant(let ts, _, let speed):
                lastValidRole = "assistant"
                if let ts {
                    lastValidMessageAt = ts
                    if ts > lastEventAt { lastEventAt = ts }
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

    private let sessionsDir: String
    private var fileStates: [String: SessionFileState] = [:]
    private(set) var entries: [PiSpeedEntry] = []
    private(set) var sessionID = ""
    private(set) var inFlightStart: Date?
    private(set) var path = ""
    private(set) var turnOutput: Int64 = 0
    private(set) var turnGenSeconds: Double = 0
    private(set) var sessions: [SessionSummary] = []

    init(sessionsDir: String = PiHome.sessionsDir()) {
        self.sessionsDir = sessionsDir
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
        let allFiles = jsonlFiles(in: sessionsDir)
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
        let summary = SpeedSummary(
            name: source.label,
            active: active,
            live: live,
            last: last,
            completedAt: completed,
            history: entries.map { CallHistoryPoint(completedAt: $0.completedAt, speed: $0.speed) },
            model: lastEntry?.model ?? "",
            measurement: L10n.text("Last call: output tokens / full API time."),
            sessions: sessions,
            metrics: lastEntry.map {
                CallMetrics(input: $0.inputReported ? $0.input : nil, output: $0.output, firstToken: nil)
            }
        )
        let status = active ? "active" : (entries.isEmpty ? "no data" : "ready")
        let diagPath = path.isEmpty ? sessionsDir : path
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
            lines.append("last:      \(Fmt.tps(entry.speed)) tok/s  elapsed \(Fmt.secs(entry.duration))  output \(entry.output)")
        }
        lines.append("median:    \(Fmt.tps(medianTPS)) tok/s")
        lines.append("live:      \(liveTPS().map { Fmt.tps($0) } ?? "-") tok/s  turn output \(turnOutput)")
        return lines
    }
}

// MARK: - Pi Usage Collector

final class PiUsageCollector: UsageSourceCollector {
    let source: SourceMode = .pi
    static let checkpointSource = "pi"
    private static let parserVersion = "1"

    private let sessionsDir: String
    private let batchLimit: Int
    private let maxSkipBudget: Int64
    private(set) var filesReadCount = 0

    init(
        sessionsDir: String = PiHome.sessionsDir(),
        batchLimit: Int = 80,
        maxSkipBudget: Int64 = jsonlMaxSkipBudget
    ) {
        self.sessionsDir = sessionsDir
        self.batchLimit = max(1, batchLimit)
        self.maxSkipBudget = maxSkipBudget
    }

    func collect(store: HistoryStore, now: Date) {
        _ = collectWithReport(store: store, now: now)
    }

    func collectWithReport(store: HistoryStore, now: Date) -> SourceCollectReport {
        let savedCheckpoints = store.checkpoints(source: Self.checkpointSource)
        var files: [(path: String, date: Date, size: Int64, needsScan: Bool, checkpoint: IngestCheckpoint?)] = []
        for path in jsonlFiles(in: sessionsDir) {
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
            files.append((path, date, size, needsScan, checkpoint))
        }
        guard !files.isEmpty else {
            return SourceCollectReport(usagePhase: .idle)
        }
        let pending = files
            .filter(\.needsScan)
            .sorted { lhs, rhs in
                if lhs.date != rhs.date { return lhs.date > rhs.date }
                return lhs.path < rhs.path
            }
        guard !pending.isEmpty else {
            return SourceCollectReport(usagePhase: .ok, usageRecordsWritten: 0)
        }

        let batch = Array(pending.prefix(batchLimit))
        var totalWritten = 0
        var errorCount = 0
        var firstError: String?
        for file in batch {
            let parser = PiSessionParser(path: file.path)
            if file.size > 0 { filesReadCount += 1 }
            let result = scanJSONL(
                path: file.path,
                checkpointSource: Self.checkpointSource,
                store: store,
                parserVersion: Self.parserVersion,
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

        let phase: CollectorPhase
        if errorCount == 0 {
            phase = .ok
        } else if errorCount == batch.count {
            phase = .error
        } else {
            phase = .warning
        }
        let detail = pending.count > batch.count
            ? "Scanned \(batch.count) of \(pending.count) pending Pi sessions"
            : nil
        return SourceCollectReport(
            usagePhase: phase,
            usageRecordsWritten: totalWritten,
            usageError: firstError,
            detail: detail
        )
    }
}

// MARK: - Pi Speed Backfiller

final class PiSpeedBackfiller: SpeedBackfillSource {
    let source: SourceMode = .pi
    static let checkpointSource = "pi:speed"
    private static let parserVersion = "1"
    private static let defaultMaxBytesPerPass: Int64 = 32 * 1024 * 1024

    private let sessionsDir: String
    private let batchLimit: Int
    private let maxBytesPerPass: Int64
    private let maxSkipBudget: Int64
    private(set) var filesReadCount = 0

    init(
        sessionsDir: String = PiHome.sessionsDir(),
        batchLimit: Int = 50,
        maxBytesPerPass: Int64 = PiSpeedBackfiller.defaultMaxBytesPerPass,
        maxSkipBudget: Int64 = jsonlMaxSkipBudget
    ) {
        self.sessionsDir = sessionsDir
        self.batchLimit = max(1, batchLimit)
        self.maxBytesPerPass = maxBytesPerPass
        self.maxSkipBudget = maxSkipBudget
    }

    func backfill(store: HistoryStore, now: Date) -> SourceCollectReport {
        let savedCheckpoints = store.checkpoints(source: Self.checkpointSource)
        var files: [(path: String, date: Date, needsScan: Bool, checkpoint: IngestCheckpoint?)] = []
        for path in jsonlFiles(in: sessionsDir) {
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
            let parser = PiSessionParser(path: file.path)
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
            ? "Backfilled \(batch.count) of \(pending.count) pending Pi sessions"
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
        parser: PiSessionParser,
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
                return (0, false, committed.committed ? nil : "Failed to save Pi speed backfill checkpoint")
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
                committed.committed ? nil : "Failed to commit Pi speed backfill batch"
            )
        } catch {
            return (0, true, error.localizedDescription)
        }
    }
}
