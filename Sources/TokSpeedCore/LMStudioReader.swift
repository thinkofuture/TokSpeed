import Foundation

// MARK: - LM Studio Shared Parser

enum LMStudioParser {
    static let maxFileBytes = 64 * 1024 * 1024
    static let maxValidTPS: Double = 50_000
    static let maxValidSeconds: Double = 86_400
    private static let minEpochSeconds: Double = 946_684_800 // 2000-01-01T00:00:00Z
    private static let maxEpochSeconds: Double = 4_102_444_800 // 2100-01-01T00:00:00Z
    private static let minStreamSpanSeconds: Double = 0.12

    struct DiscoveredFile: Equatable {
        let path: String
        let relativePath: String
        let convID: String
        let stamp: LocalFileStamp

        var modifiedAt: Date {
            Date(timeIntervalSince1970: Double(stamp.modifiedSeconds) + Double(stamp.modifiedNanos) / 1e9)
        }
    }

    struct Record: Equatable {
        let stableKey: String
        let timestamp: Date
        let model: String
        let promptTokensCount: Int64?
        let predictedTokensCount: Int64?
        let totalTokensCount: Int64?
        let tokensPerSecond: Double?
        let timeToFirstTokenSec: Double?
        let totalTimeSec: Double?
        let stopReason: String?

        var isFailedWithoutOutput: Bool {
            stopReason == "failed" && (predictedTokensCount ?? 0) <= 0
        }

        func speedHistorySample() -> SpeedHistorySample? {
            guard !isFailedWithoutOutput,
                  let predicted = predictedTokensCount,
                  predicted > 0 else {
                return nil
            }

            if let tps = tokensPerSecond, tps.isFinite, tps > 0, tps <= LMStudioParser.maxValidTPS {
                let duration = Double(predicted) / tps
                guard duration.isFinite, duration > 0, duration <= LMStudioParser.maxValidSeconds else {
                    return nil
                }
                let sample = SpeedHistorySample(
                    source: .lmstudio,
                    sampleID: stableKey,
                    completedAt: timestamp,
                    output: predicted,
                    duration: duration,
                    speed: tps,
                    basis: .stream,
                    model: model,
                    firstToken: timeToFirstTokenSec
                )
                return sample.isValid ? sample : nil
            }

            if let totalTime = totalTimeSec, totalTime.isFinite, totalTime > 0,
               totalTime <= LMStudioParser.maxValidSeconds {
                if let ttft = timeToFirstTokenSec, ttft.isFinite, ttft >= 0 {
                    let streamSpan = totalTime - ttft
                    if streamSpan >= LMStudioParser.minStreamSpanSeconds {
                        let streamSpeed = Double(predicted) / streamSpan
                        if streamSpeed.isFinite, streamSpeed > 0, streamSpeed <= LMStudioParser.maxValidTPS {
                            let sample = SpeedHistorySample(
                                source: .lmstudio,
                                sampleID: stableKey,
                                completedAt: timestamp,
                                output: predicted,
                                duration: streamSpan,
                                speed: streamSpeed,
                                basis: .stream,
                                model: model,
                                firstToken: ttft
                            )
                            return sample.isValid ? sample : nil
                        }
                    }
                }
                let e2eSpeed = Double(predicted) / totalTime
                guard e2eSpeed.isFinite, e2eSpeed > 0, e2eSpeed <= LMStudioParser.maxValidTPS else {
                    return nil
                }
                let sample = SpeedHistorySample(
                    source: .lmstudio,
                    sampleID: stableKey,
                    completedAt: timestamp,
                    output: predicted,
                    duration: totalTime,
                    speed: e2eSpeed,
                    basis: .e2e,
                    model: model,
                    firstToken: timeToFirstTokenSec
                )
                return sample.isValid ? sample : nil
            }

            return nil
        }

        func usageBucket() -> UsageBucket? {
            guard !isFailedWithoutOutput else { return nil }
            let input = max(0, promptTokensCount ?? 0)
            let inputReported = (promptTokensCount != nil)
            let output = max(0, predictedTokensCount ?? 0)
            let bucket = UsageBucket(
                source: .lmstudio,
                scope: stableKey,
                model: model,
                kind: .call,
                start: timestamp,
                input: input,
                inputReported: inputReported,
                cachedInput: nil,
                output: output,
                reasoning: 0,
                total: nil,
                complete: true
            )
            return bucket.isValid ? bucket : nil
        }
    }

    struct ParsedConversation: Equatable {
        let convID: String
        let name: String
        let createdAt: Date?
        let userLastMessagedAt: Date?
        let assistantLastMessagedAt: Date?
        let records: [Record]
    }

    static func defaultDirectories(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        userHome: String = NSHomeDirectory()
    ) -> [String] {
        var rawDirs: [String] = []
        if let custom = nonEmptyString(environment["LMSTUDIO_CONVERSATIONS_DIR"]) {
            rawDirs.append((custom as NSString).expandingTildeInPath)
        } else if let customHome = nonEmptyString(environment["LMSTUDIO_HOME"]) {
            let expanded = (customHome as NSString).expandingTildeInPath
            rawDirs.append((expanded as NSString).appendingPathComponent("conversations"))
        } else {
            rawDirs.append((userHome as NSString).appendingPathComponent(".lmstudio/conversations"))
            rawDirs.append((userHome as NSString).appendingPathComponent(".cache/lm-studio/conversations"))
        }
        var seen = Set<String>()
        var result: [String] = []
        for dir in rawDirs {
            let normalized = URL(fileURLWithPath: dir).standardizedFileURL.path
            if seen.insert(normalized).inserted {
                result.append(normalized)
            }
        }
        return result
    }

    static func discoverFiles(in directories: [String]) -> [DiscoveredFile] {
        let fm = FileManager.default
        var seenCanonical = Set<String>()
        var files: [DiscoveredFile] = []

        for root in directories {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: root, isDirectory: &isDir), isDir.boolValue,
                  let enumerator = fm.enumerator(atPath: root) else {
                continue
            }
            while let relative = enumerator.nextObject() as? String {
                let components = relative.split(separator: "/")
                if components.contains(where: { $0.hasPrefix(".") }) {
                    continue
                }
                guard relative.hasSuffix(".conversation.json") || relative.hasSuffix(".json") else {
                    continue
                }
                let fullPath = (root as NSString).appendingPathComponent(relative)
                guard let stamp = LocalFileStamp(fullPath) else { continue }
                let canonical = URL(fileURLWithPath: fullPath).resolvingSymlinksInPath().path
                guard seenCanonical.insert(canonical).inserted else { continue }
                files.append(DiscoveredFile(
                    path: fullPath,
                    relativePath: relative,
                    convID: canonicalConversationID(fromRelativePath: relative),
                    stamp: stamp
                ))
            }
        }
        return files
    }

    static func canonicalConversationID(fromRelativePath relativePath: String) -> String {
        var normalized = relativePath
            .replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if normalized.hasSuffix(".conversation.json") {
            normalized = String(normalized.dropLast(".conversation.json".count))
        } else if normalized.hasSuffix(".json") {
            normalized = String(normalized.dropLast(".json".count))
        }
        if normalized.isEmpty {
            normalized = "conversation"
        }
        if normalized.count > 80 {
            let digest = HistoryStore.digest(normalized)
            return "\(normalized.prefix(32))-\(digest.prefix(16))"
        }
        return normalized
    }

    static func readFileData(at path: String, maxBytes: Int = maxFileBytes) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else {
            return nil
        }
        defer { try? handle.close() }
        do {
            let fileSize = try handle.seekToEnd()
            guard fileSize > 0, fileSize <= UInt64(maxBytes) else {
                return fileSize == 0 ? Data() : nil
            }
            try handle.seek(toOffset: 0)
            return try handle.readToEnd()
        } catch {
            return nil
        }
    }

    static func parseConversation(data: Data, convID: String) -> ParsedConversation? {
        guard !data.isEmpty,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let messages = root["messages"] as? [[String: Any]] else {
            return nil
        }

        let name = nonEmptyString(root["name"]) ?? ""
        let createdAt = parseEpochDate(root["createdAt"])
        let userLastMessagedAt = parseEpochDate(root["userLastMessagedAt"])
        let assistantLastMessagedAt = parseEpochDate(root["assistantLastMessagedAt"])
        let lastUsedModelDict = root["lastUsedModel"] as? [String: Any]
        let lastUsedModelName = nonEmptyString(lastUsedModelDict?["identifier"])
            ?? nonEmptyString(lastUsedModelDict?["indexedModelIdentifier"])
            ?? nonEmptyString(root["lastUsedModel"])

        var recordsByKey: [String: Record] = [:]
        var keyOrder: [String] = []

        for (m, message) in messages.enumerated() {
            let versions: [[String: Any]]
            if let explicitVersions = message["versions"] as? [[String: Any]] {
                versions = explicitVersions
            } else if (message["role"] as? String) == "assistant" {
                versions = [message]
            } else {
                continue
            }

            for (v, version) in versions.enumerated() {
                guard (version["role"] as? String) == "assistant" else { continue }
                let senderName = nonEmptyString((version["senderInfo"] as? [String: Any])?["senderName"])

                if let steps = version["steps"] as? [[String: Any]], !steps.isEmpty {
                    for (s, step) in steps.enumerated() {
                        if let stepType = step["type"] as? String {
                            if stepType == "debugInfoBlock" || stepType != "contentBlock" {
                                continue
                            }
                        }
                        guard let genInfo = step["genInfo"] as? [String: Any] else { continue }
                        let stepID = nonEmptyString(step["stepIdentifier"])
                        if let record = parseRecord(
                            genInfo: genInfo,
                            stepIdentifier: stepID,
                            senderName: senderName,
                            lastUsedModel: lastUsedModelName,
                            createdAt: createdAt,
                            convID: convID,
                            m: m,
                            v: v,
                            s: s
                        ) {
                            if recordsByKey[record.stableKey] == nil {
                                keyOrder.append(record.stableKey)
                            }
                            recordsByKey[record.stableKey] = record
                        }
                    }
                } else if let genInfo = version["genInfo"] as? [String: Any] {
                    let stepID = nonEmptyString(version["stepIdentifier"])
                    if let record = parseRecord(
                        genInfo: genInfo,
                        stepIdentifier: stepID,
                        senderName: senderName,
                        lastUsedModel: lastUsedModelName,
                        createdAt: createdAt,
                        convID: convID,
                        m: m,
                        v: v,
                        s: 0
                    ) {
                        if recordsByKey[record.stableKey] == nil {
                            keyOrder.append(record.stableKey)
                        }
                        recordsByKey[record.stableKey] = record
                    }
                }
            }
        }

        let ordered = keyOrder.compactMap { recordsByKey[$0] }
        let sorted = ordered.enumerated().sorted { lhs, rhs in
            if lhs.element.timestamp != rhs.element.timestamp {
                return lhs.element.timestamp < rhs.element.timestamp
            }
            return lhs.offset < rhs.offset
        }.map(\.element)

        return ParsedConversation(
            convID: convID,
            name: name,
            createdAt: createdAt,
            userLastMessagedAt: userLastMessagedAt,
            assistantLastMessagedAt: assistantLastMessagedAt,
            records: sorted
        )
    }

    private static func parseRecord(
        genInfo: [String: Any],
        stepIdentifier: String?,
        senderName: String?,
        lastUsedModel: String?,
        createdAt: Date?,
        convID: String,
        m: Int,
        v: Int,
        s: Int
    ) -> Record? {
        let stats = genInfo["stats"] as? [String: Any]

        func field(_ key: String) -> Any? {
            if let value = stats?[key], !(value is NSNull) { return value }
            if let value = genInfo[key], !(value is NSNull) { return value }
            return nil
        }

        let rawTPS = optionalDouble(field("tokensPerSecond"))
        let validTPS: Double?
        if let rawTPS, rawTPS.isFinite, rawTPS > 0, rawTPS <= maxValidTPS {
            validTPS = rawTPS
        } else {
            validTPS = nil
        }

        let rawTTFT = optionalDouble(field("timeToFirstTokenSec"))
        let validTTFT: Double?
        if let rawTTFT, rawTTFT.isFinite, rawTTFT >= 0, rawTTFT <= maxValidSeconds {
            validTTFT = rawTTFT
        } else {
            validTTFT = nil
        }

        let rawTotalTime = optionalDouble(field("totalTimeSec"))
        let validTotalTime: Double?
        if let rawTotalTime, rawTotalTime.isFinite, rawTotalTime > 0, rawTotalTime <= maxValidSeconds {
            validTotalTime = rawTotalTime
        } else {
            validTotalTime = nil
        }

        let promptTokens = optionalNonNegativeInt64(field("promptTokensCount"))
        let predictedTokens = optionalNonNegativeInt64(field("predictedTokensCount"))
        let totalTokens = optionalNonNegativeInt64(field("totalTokensCount"))
        let stopReason = nonEmptyString(field("stopReason"))

        // Require at least one token metric or speed metric so empty genInfo blocks are ignored.
        guard promptTokens != nil || predictedTokens != nil || totalTokens != nil || validTPS != nil || validTotalTime != nil else {
            return nil
        }

        // Skip explicitly failed calls that produced zero predicted tokens.
        if stopReason == "failed" && (predictedTokens ?? 0) <= 0 {
            return nil
        }

        // Deterministic timestamp: stepIdentifier ms prefix -> conversation createdAt.
        // Never use file mtime or mutable assistantLastMessagedAt.
        guard let timestamp = timestampFromStepIdentifier(stepIdentifier) ?? createdAt else {
            return nil
        }

        let stableKey: String
        if let stepIdentifier, !stepIdentifier.isEmpty {
            stableKey = "lmstudio:\(convID):\(stepIdentifier)"
        } else {
            stableKey = "lmstudio:\(convID):m\(m):v\(v):s\(s)"
        }

        let model = nonEmptyString(genInfo["identifier"])
            ?? nonEmptyString(genInfo["indexedModelIdentifier"])
            ?? senderName
            ?? lastUsedModel
            ?? ""

        return Record(
            stableKey: stableKey,
            timestamp: timestamp,
            model: model,
            promptTokensCount: promptTokens,
            predictedTokensCount: predictedTokens,
            totalTokensCount: totalTokens,
            tokensPerSecond: validTPS,
            timeToFirstTokenSec: validTTFT,
            totalTimeSec: validTotalTime,
            stopReason: stopReason
        )
    }

    static func timestampFromStepIdentifier(_ stepIdentifier: String?) -> Date? {
        guard let stepIdentifier, !stepIdentifier.isEmpty else { return nil }
        let prefix = stepIdentifier.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: true).first
        guard let prefix, !prefix.isEmpty, prefix.allSatisfy(\.isNumber),
              let raw = Double(prefix) else {
            return nil
        }
        return dateFromEpochNumber(raw)
    }

    private static func parseEpochDate(_ value: Any?) -> Date? {
        if let number = optionalDouble(value) {
            return dateFromEpochNumber(number)
        }
        if let text = nonEmptyString(value) {
            if let numeric = Double(text) {
                return dateFromEpochNumber(numeric)
            }
            if let date = ISO8601DateParser.parse(text) {
                let sec = date.timeIntervalSince1970
                return (minEpochSeconds..<maxEpochSeconds).contains(sec) ? date : nil
            }
        }
        return nil
    }

    private static func dateFromEpochNumber(_ raw: Double) -> Date? {
        guard raw.isFinite, raw > 0 else { return nil }
        let seconds = raw >= 100_000_000_000 ? raw / 1000.0 : raw
        guard (minEpochSeconds..<maxEpochSeconds).contains(seconds) else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    private static func nonEmptyString(_ value: Any?) -> String? {
        guard let raw = value as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func optionalDouble(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else {
            return nil
        }
        let d = number.doubleValue
        return d.isFinite ? d : nil
    }

    private static func optionalNonNegativeInt64(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else {
            return nil
        }
        let d = number.doubleValue
        guard d.isFinite else { return nil }
        if d <= 0 { return 0 }
        if d >= Double(Int64.max) { return Int64.max }
        return Int64(d.rounded(.towardZero))
    }
}

// MARK: - LM Studio Live Speed Reader

final class LMStudioReader: SpeedSourceReader {
    let source: SourceMode = .lmstudio

    private struct CachedConversation {
        let stamp: LocalFileStamp
        let modifiedAt: Date
        let conversation: LMStudioParser.ParsedConversation?
        let speedEntries: [(record: LMStudioParser.Record, sample: SpeedHistorySample)]
    }

    private static let activeTimeoutSeconds: TimeInterval = 120
    private static let maxLiveFiles = 12

    private let directoriesProvider: () -> [String]
    private var fileCache: [String: CachedConversation] = [:]

    private(set) var fileReadCount = 0
    private(set) var latestPath = ""
    private(set) var latestModel = ""
    private(set) var inFlightStart: Date?
    private(set) var samples: [SpeedHistorySample] = []
    private(set) var latestRecord: LMStudioParser.Record?
    private(set) var sessions: [SessionSummary] = []
    private var allCachedSpeedSamples: [SpeedHistorySample] = []
    private var allCachedCallIntervals: [CallInterval] = []

    init(directories: [String]? = nil) {
        if let directories {
            self.directoriesProvider = { directories }
        } else {
            self.directoriesProvider = { LMStudioParser.defaultDirectories() }
        }
    }

    init(directoriesProvider: @escaping () -> [String]) {
        self.directoriesProvider = directoriesProvider
    }

    var hasOnceData: Bool { !samples.isEmpty || inFlightStart != nil }

    func poll(forceScan: Bool, now: Date) {
        poll(now: now)
    }

    func poll(now: Date = Date()) {
        let discovered = LMStudioParser.discoverFiles(in: directoriesProvider())
        guard !discovered.isEmpty else {
            clear()
            return
        }

        let sorted = discovered.sorted { lhs, rhs in
            if lhs.modifiedAt != rhs.modifiedAt { return lhs.modifiedAt > rhs.modifiedAt }
            return lhs.path < rhs.path
        }
        let candidates = Array(sorted.prefix(Self.maxLiveFiles))
        let keepPaths = Set(candidates.map(\.path))
        fileCache = fileCache.filter { keepPaths.contains($0.key) }

        var loaded: [(path: String, cached: CachedConversation)] = []
        loaded.reserveCapacity(candidates.count)

        for candidate in candidates {
            if let existing = fileCache[candidate.path], existing.stamp == candidate.stamp {
                loaded.append((candidate.path, existing))
                continue
            }
            guard let data = LMStudioParser.readFileData(at: candidate.path) else {
                if let existing = fileCache[candidate.path] {
                    loaded.append((candidate.path, existing))
                }
                continue
            }
            fileReadCount += 1
            let parsed = LMStudioParser.parseConversation(data: data, convID: candidate.convID)
            let speedEntries: [(record: LMStudioParser.Record, sample: SpeedHistorySample)] = parsed?.records.compactMap { rec in
                guard let sample = rec.speedHistorySample() else { return nil }
                return (rec, sample)
            } ?? []
            let cached = CachedConversation(
                stamp: candidate.stamp,
                modifiedAt: candidate.modifiedAt,
                conversation: parsed,
                speedEntries: speedEntries
            )
            fileCache[candidate.path] = cached
            loaded.append((candidate.path, cached))
        }

        let validLoaded = loaded.filter { $0.cached.conversation != nil }
        guard !validLoaded.isEmpty else {
            clearStatePreservingCache()
            return
        }

        func activeStart(for cached: CachedConversation) -> Date? {
            guard let conv = cached.conversation,
                  let userAt = conv.userLastMessagedAt else {
                return nil
            }
            let assistantAt = conv.assistantLastMessagedAt ?? .distantPast
            guard userAt > assistantAt else { return nil }
            let age = now.timeIntervalSince(userAt)
            guard age >= -2 && age < Self.activeTimeoutSeconds else { return nil }
            return userAt
        }

        let primary: (path: String, cached: CachedConversation) = validLoaded
            .compactMap { item -> (path: String, cached: CachedConversation, start: Date)? in
                guard let start = activeStart(for: item.cached) else { return nil }
                return (item.path, item.cached, start)
            }
            .max(by: { lhs, rhs in
                if lhs.start != rhs.start { return lhs.start < rhs.start }
                return lhs.path > rhs.path
            })
            .map { (path: $0.path, cached: $0.cached) }
            ?? validLoaded
                .filter { !$0.cached.speedEntries.isEmpty }
                .max(by: { lhs, rhs in
                    let lDate = lhs.cached.speedEntries.last?.sample.completedAt ?? .distantPast
                    let rDate = rhs.cached.speedEntries.last?.sample.completedAt ?? .distantPast
                    if lDate != rDate { return lDate < rDate }
                    return lhs.cached.modifiedAt < rhs.cached.modifiedAt
                })
            ?? validLoaded[0]

        latestPath = primary.path
        inFlightStart = activeStart(for: primary.cached)
        let primaryEntries = primary.cached.speedEntries
        samples = Array(primaryEntries.map(\.sample).suffix(SpeedSummary.historyLimit))
        latestRecord = primaryEntries.last?.record
        latestModel = primaryEntries.last?.sample.model
            ?? primary.cached.conversation?.records.last?.model
            ?? ""

        var seenSampleIDs = Set<String>()
        var allSamples: [SpeedHistorySample] = []
        var allIntervals: [CallInterval] = []
        for item in validLoaded {
            let sid = item.cached.conversation?.convID ?? item.path
            for entry in item.cached.speedEntries where seenSampleIDs.insert(entry.sample.sampleID).inserted {
                allSamples.append(entry.sample)
                let span = max(entry.record.totalTimeSec ?? 0, entry.sample.duration)
                let interval = CallInterval(
                    sessionID: sid,
                    startedAt: entry.sample.completedAt.addingTimeInterval(-span),
                    completedAt: entry.sample.completedAt,
                    output: entry.sample.output,
                    rate: entry.sample.speed
                )
                if interval.isValid { allIntervals.append(interval) }
            }
        }
        allSamples.sort { $0.completedAt < $1.completedAt }
        allCachedSpeedSamples = allSamples
        allCachedCallIntervals = allIntervals

        let cutoff = now.addingTimeInterval(-SpeedSummary.multiSessionWindow)
        var seenSessions = Set<String>()
        sessions = validLoaded.compactMap { item -> SessionSummary? in
            guard let conv = item.cached.conversation else { return nil }
            guard seenSessions.insert(conv.convID).inserted else { return nil }
            let active = activeStart(for: item.cached)
            let lastSample = item.cached.speedEntries.last?.sample
            let firstSample = item.cached.speedEntries.first?.sample
            let activityAt = max(active ?? .distantPast, lastSample?.completedAt ?? .distantPast)
            guard active != nil || (lastSample != nil && activityAt >= cutoff) else { return nil }
            return SessionSummary(
                id: conv.convID,
                title: SessionSummary.cleanTitle(conv.name, fallback: conv.convID),
                active: active != nil,
                live: nil,
                last: lastSample?.speed,
                activityAt: activityAt,
                inFlightStart: active,
                state: active != nil ? .generating : .idle,
                startedAt: active ?? firstSample.map { $0.completedAt.addingTimeInterval(-$0.duration) }
            )
        }
    }

    private func clear() {
        fileCache.removeAll()
        clearStatePreservingCache()
    }

    private func clearStatePreservingCache() {
        latestPath = ""
        latestModel = ""
        inFlightStart = nil
        samples = []
        latestRecord = nil
        sessions = []
        allCachedSpeedSamples = []
        allCachedCallIntervals = []
    }

    func completedSpeedSamples(now: Date = Date()) -> [SpeedHistorySample] {
        allCachedSpeedSamples
    }

    func snapshot(now: Date = Date()) -> SourceSnapshot {
        let active = inFlightStart != nil
        let lastSample = samples.last
        let completedAt = lastSample?.completedAt
        let history = samples.map { CallHistoryPoint(completedAt: $0.completedAt, speed: $0.speed) }
        let metrics: CallMetrics? = lastSample.map { sample in
            CallMetrics(
                input: latestRecord?.promptTokensCount,
                output: sample.output,
                firstToken: sample.firstToken
            )
        }
        let summary = SpeedSummary(
            name: source.label,
            active: active,
            live: nil,
            last: lastSample?.speed,
            completedAt: completedAt,
            history: history,
            model: latestModel,
            measurement: L10n.text("LM Studio: recorded generation speed when available, otherwise end to end."),
            sessions: sessions,
            metrics: metrics
        )
        let diagPath = latestPath.isEmpty ? (directoriesProvider().first ?? "") : latestPath
        let status: String
        if active {
            status = "active"
        } else if let lastSample {
            status = lastSample.basis.rawValue
        } else {
            status = "no data"
        }
        return SourceSnapshot(
            source: source,
            summary: summary,
            activityDate: max(completedAt ?? .distantPast, inFlightStart ?? .distantPast),
            inFlightStart: inFlightStart,
            liveSpeed: nil,
            hasData: hasOnceData,
            diagnostic: SourceDiagnostic(
                source: source,
                path: diagPath,
                status: status,
                sampleCount: samples.count
            ),
            callIntervals: allCachedCallIntervals
        )
    }

    func onceLines(now: Date = Date()) -> [String] {
        var lines = ["samples:   \(samples.count)", "active:    \(inFlightStart != nil)"]
        if !latestPath.isEmpty {
            lines.append("file:      \(latestPath)")
        }
        if let last = samples.last {
            lines.append("model:     \(last.model)")
            lines.append("output:    \(last.output)")
            lines.append("basis:     \(last.basis.rawValue)")
            lines.append("elapsed:   \(Fmt.secs(last.duration))")
            if let ttft = last.firstToken {
                lines.append("TTFT:      \(Fmt.secs(ttft))")
            }
            lines.append("speed:     \(Fmt.tps(last.speed)) tok/s")
        }
        return lines
    }
}

// MARK: - LM Studio Usage Collector

final class LMStudioUsageCollector: UsageSourceCollector {
    let source: SourceMode = .lmstudio
    static let checkpointSource = "lmstudio"
    static let parserVersion = "1"

    private let directoriesProvider: () -> [String]
    private let batchLimit: Int
    private let maxFileBytes: Int
    private(set) var filesReadCount = 0

    init(directories: [String]? = nil, batchLimit: Int = 80, maxFileBytes: Int = LMStudioParser.maxFileBytes) {
        if let directories {
            self.directoriesProvider = { directories }
        } else {
            self.directoriesProvider = { LMStudioParser.defaultDirectories() }
        }
        self.batchLimit = max(1, batchLimit)
        self.maxFileBytes = max(1024, maxFileBytes)
    }

    init(directoriesProvider: @escaping () -> [String], batchLimit: Int = 80, maxFileBytes: Int = LMStudioParser.maxFileBytes) {
        self.directoriesProvider = directoriesProvider
        self.batchLimit = max(1, batchLimit)
        self.maxFileBytes = max(1024, maxFileBytes)
    }

    func collect(store: HistoryStore, now: Date) {
        _ = collectWithReport(store: store, now: now)
    }

    func collectWithReport(store: HistoryStore, now: Date) -> SourceCollectReport {
        let discovered = LMStudioParser.discoverFiles(in: directoriesProvider())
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

        func commitOversizedSkipCheckpoint(for file: LMStudioParser.DiscoveredFile, stamp: LocalFileStamp) {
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
                if firstError == nil { firstError = "Failed to commit skip checkpoint for oversized LM Studio conversation \(file.convID)" }
            }
        }

        for file in batch {
            if file.stamp.size > off_t(maxFileBytes) {
                commitOversizedSkipCheckpoint(for: file, stamp: file.stamp)
                continue
            }
            guard let data = LMStudioParser.readFileData(at: file.path, maxBytes: maxFileBytes) else {
                if let currentStamp = LocalFileStamp(file.path),
                   currentStamp.size > off_t(maxFileBytes) {
                    commitOversizedSkipCheckpoint(for: file, stamp: currentStamp)
                    continue
                }
                errorCount += 1
                if firstError == nil { firstError = "Unable to read LM Studio conversation \(file.convID)" }
                continue
            }
            filesReadCount += 1
            let parsed = LMStudioParser.parseConversation(data: data, convID: file.convID)
            let buckets = parsed?.records.compactMap { $0.usageBucket() } ?? []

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
            if buckets.isEmpty {
                let ok = store.saveUsageCommit([], checkpoint: cp)
                committed = (0, ok)
            } else {
                let written = store.saveUsage(buckets, checkpoint: cp)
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
                if firstError == nil { firstError = "Failed to commit LM Studio usage batch for \(file.convID)" }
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
            details.append("Skipped \(skippedOversizedCount) oversized LM Studio file\(skippedOversizedCount == 1 ? "" : "s") (> \(Fmt.bytes(Int64(maxFileBytes))))")
        }
        if pending.count > batch.count {
            details.append("Scanned \(batch.count) of \(pending.count) pending LM Studio files")
        }
        return SourceCollectReport(
            usagePhase: phase,
            usageRecordsWritten: totalWritten,
            usageError: firstError,
            detail: details.isEmpty ? nil : details.joined(separator: " · ")
        )
    }
}

// MARK: - LM Studio Speed Backfiller

final class LMStudioSpeedBackfiller: SpeedBackfillSource {
    let source: SourceMode = .lmstudio
    static let checkpointSource = "lmstudio:speed"
    static let parserVersion = "1"

    private let directoriesProvider: () -> [String]
    private let batchLimit: Int
    private let maxFileBytes: Int
    private(set) var filesReadCount = 0

    init(directories: [String]? = nil, batchLimit: Int = 80, maxFileBytes: Int = LMStudioParser.maxFileBytes) {
        if let directories {
            self.directoriesProvider = { directories }
        } else {
            self.directoriesProvider = { LMStudioParser.defaultDirectories() }
        }
        self.batchLimit = max(1, batchLimit)
        self.maxFileBytes = max(1024, maxFileBytes)
    }

    init(directoriesProvider: @escaping () -> [String], batchLimit: Int = 80, maxFileBytes: Int = LMStudioParser.maxFileBytes) {
        self.directoriesProvider = directoriesProvider
        self.batchLimit = max(1, batchLimit)
        self.maxFileBytes = max(1024, maxFileBytes)
    }

    func backfill(store: HistoryStore, now: Date) -> SourceCollectReport {
        let discovered = LMStudioParser.discoverFiles(in: directoriesProvider())
        guard !discovered.isEmpty else {
            return SourceCollectReport(speedBackfillPhase: .idle)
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
            return SourceCollectReport(speedBackfillPhase: .ok, speedSamplesWritten: 0)
        }

        let batch = Array(pending.prefix(batchLimit))
        var totalWritten = 0
        var errorCount = 0
        var skippedOversizedCount = 0
        var firstError: String?

        func commitOversizedSkipCheckpoint(for file: LMStudioParser.DiscoveredFile, stamp: LocalFileStamp) {
            let cp = IngestCheckpoint(
                source: Self.checkpointSource,
                location: file.path,
                progress: stamp.fingerprint,
                parserVersion: Self.parserVersion,
                complete: true,
                updatedAt: now
            )
            let result = store.saveSpeedCommitCount([], checkpoint: cp)
            if result.committed {
                skippedOversizedCount += 1
            } else {
                errorCount += 1
                if firstError == nil { firstError = "Failed to commit skip checkpoint for oversized LM Studio conversation \(file.convID)" }
            }
        }

        for file in batch {
            if file.stamp.size > off_t(maxFileBytes) {
                commitOversizedSkipCheckpoint(for: file, stamp: file.stamp)
                continue
            }
            guard let data = LMStudioParser.readFileData(at: file.path, maxBytes: maxFileBytes) else {
                if let currentStamp = LocalFileStamp(file.path),
                   currentStamp.size > off_t(maxFileBytes) {
                    commitOversizedSkipCheckpoint(for: file, stamp: currentStamp)
                    continue
                }
                errorCount += 1
                if firstError == nil { firstError = "Unable to read LM Studio conversation \(file.convID)" }
                continue
            }
            filesReadCount += 1
            let parsed = LMStudioParser.parseConversation(data: data, convID: file.convID)

            var seen = Set<String>()
            let validSamples: [SpeedHistorySample] = (parsed?.records ?? []).compactMap { record in
                guard let sample = record.speedHistorySample(),
                      sample.isValid,
                      seen.insert(sample.sampleID).inserted else {
                    return nil
                }
                return sample
            }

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
            let result = store.saveSpeedCommitCount(validSamples, checkpoint: cp)
            if result.committed {
                totalWritten += result.inserted
            } else {
                errorCount += 1
                if firstError == nil { firstError = "Failed to commit LM Studio speed batch for \(file.convID)" }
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
            details.append("Skipped \(skippedOversizedCount) oversized LM Studio file\(skippedOversizedCount == 1 ? "" : "s") (> \(Fmt.bytes(Int64(maxFileBytes))))")
        }
        if pending.count > batch.count {
            details.append("Backfilled \(batch.count) of \(pending.count) pending LM Studio files")
        }
        return SourceCollectReport(
            speedBackfillPhase: phase,
            speedSamplesWritten: totalWritten,
            speedBackfillError: firstError,
            detail: details.isEmpty ? nil : details.joined(separator: " · ")
        )
    }
}
