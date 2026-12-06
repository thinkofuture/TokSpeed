import Foundation
import SQLite3

enum CodexHome {
    static var path: String {
        if let env = ProcessInfo.processInfo.environment["CODEX_HOME"], !env.isEmpty { return env }
        return (NSHomeDirectory() as NSString).appendingPathComponent(".codex")
    }

    static func newestRollout(in rootPath: String = CodexHome.path) -> URL? {
        recentRollouts(in: rootPath, within: 0, limit: 1).first
    }

    static func recentRollouts(in rootPath: String = CodexHome.path,
                                within window: TimeInterval = SpeedSummary.multiSessionWindow,
                                now: Date = Date(), limit: Int = 24,
                                recentPartitionsOnly: Bool = false, keeping tracked: [URL] = []) -> [URL] {
        let fm = FileManager.default
        let cutoff = window > 0 ? now.addingTimeInterval(-window) : Date.distantFuture
        let home = URL(fileURLWithPath: rootPath, isDirectory: true).resolvingSymlinksInPath()
        let sessions = home.appendingPathComponent("sessions", isDirectory: true)
        let roots: [URL]
        if recentPartitionsOnly {
            // Codex puts new rollouts in date directories. Check adjacent days
            // too so local time, UTC and midnight do not delay discovery.
            let calendar = Calendar(identifier: .gregorian)
            roots = (-1...1).compactMap { day in
                guard let date = calendar.date(byAdding: .day, value: day, to: now) else { return nil }
                let parts = calendar.dateComponents([.year, .month, .day], from: date)
                guard let year = parts.year, let month = parts.month, let day = parts.day else { return nil }
                return sessions.appendingPathComponent(String(format: "%04d/%02d/%02d", year, month, day))
            }
        } else {
            roots = [sessions, home.appendingPathComponent("archived_sessions", isDirectory: true)]
        }

        var latest: (url: URL, date: Date)?
        var recent: [(url: URL, date: Date)] = []
        var seen = Set<URL>()
        func consider(_ url: URL) {
            guard seen.insert(url).inserted,
                  let attrs = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                  attrs.isRegularFile == true, let mod = attrs.contentModificationDate else { return }
            if latest == nil || mod > latest!.date { latest = (url, mod) }
            if mod >= cutoff { recent.append((url, mod)) }
        }
        for root in roots {
            guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
                                             options: [.skipsHiddenFiles]) else { continue }
            for case let url as URL in walker where url.pathExtension == "jsonl" && url.lastPathComponent.hasPrefix("rollout-") {
                consider(url)
            }
        }
        // Fresh URL instances avoid using metadata cached by an earlier scan.
        if recentPartitionsOnly { tracked.forEach { consider(URL(fileURLWithPath: $0.path)) } }
        recent.sort { $0.date > $1.date }
        var urls = recent.prefix(limit).map(\.url)
        if let best = latest?.url, !urls.contains(best) {
            urls.insert(best, at: 0)
        }
        return urls
    }

    static func sessionID(fromRolloutPath path: String) -> String? {
        let name = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        // rollout-YYYY-MM-DDTHH-MM-SS-<uuid>
        guard name.count >= 36 else { return nil }
        let suffix = String(name.suffix(36))
        return UUID(uuidString: suffix) != nil ? suffix : nil
    }
}

final class CodexTitleStore {
    private let home: String
    private var indexStamp = ""
    private var indexTitles: [String: String] = [:]
    private var dbCache = SQLiteDatabaseCache<[String: String]>()
    private var dbTitles: [String: String] = [:]

    init(home: String = CodexHome.path) { self.home = home }

    func refresh() {
        loadIndex()
        let dbPath = resolveStateDatabasePath()
        if let loaded = dbCache.read(dbPath, load: Self.readStateDB) {
            dbTitles = loaded
        } else if SQLiteDatabaseStamp(dbPath) == nil {
            dbTitles.removeAll()
        }
    }

    func title(for sessionID: String) -> String? {
        guard !sessionID.isEmpty else { return nil }
        if let name = indexTitles[sessionID], !name.isEmpty { return name }
        if let name = dbTitles[sessionID], !name.isEmpty { return name }
        return nil
    }

    private func resolveStateDatabasePath() -> String {
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: home)) ?? []
        var candidates: [(version: Int, name: String)] = []
        for name in entries where name.hasPrefix("state_") && name.hasSuffix(".sqlite") {
            let middle = String(name.dropFirst(6).dropLast(7))
            if let version = Int(middle), !middle.isEmpty {
                candidates.append((version, name))
            }
        }
        if let newest = candidates.max(by: { $0.version < $1.version }) {
            return (home as NSString).appendingPathComponent(newest.name)
        }
        return (home as NSString).appendingPathComponent("state_5.sqlite")
    }

    private func loadIndex() {
        let path = (home as NSString).appendingPathComponent("session_index.jsonl")
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else {
            indexStamp = ""
            indexTitles.removeAll()
            return
        }
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let stamp = "\(attrs[.systemFileNumber] ?? 0):\(attrs[.size] ?? 0):\(mtime)"
        guard stamp != indexStamp else { return }
        indexStamp = stamp
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return }
        var parsed: [String: String] = [:]
        for line in data.split(separator: 10) {
            guard let row = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let id = row["id"] as? String, !id.isEmpty,
                  let name = row["thread_name"] as? String, !name.isEmpty else { continue }
            parsed[id] = name
        }
        indexTitles = parsed
    }

    private static func readStateDB(_ path: String) -> [String: String]? {
        var db: OpaquePointer?
        defer { sqlite3_close_v2(db) }
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
        sqlite3_busy_timeout(db, 100)
        var stmt: OpaquePointer?
        let sql = "SELECT id, COALESCE(NULLIF(name, ''), title) FROM threads WHERE COALESCE(NULLIF(name, ''), title) != '' ORDER BY updated_at DESC LIMIT 500"
        let legacySQL = "SELECT id, title FROM threads WHERE title != '' ORDER BY updated_at DESC LIMIT 500"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK
                || sqlite3_prepare_v2(db, legacySQL, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        var result: [String: String] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let idPtr = sqlite3_column_text(stmt, 0), let titlePtr = sqlite3_column_text(stmt, 1) {
                result[String(cString: idPtr)] = String(cString: titlePtr)
            }
        }
        return result
    }
}

final class CodexMultiReader: SpeedSourceReader {
    let source: SourceMode = .codex
    private let home: String
    private let titleStore: CodexTitleStore
    private var readers: [String: RolloutReader] = [:]
    private var trackedURLs: [URL] = []
    private var primaryPath = ""
    private var lastScan = Date.distantPast
    private var lastFullScan = Date.distantPast
    private(set) var sessions: [SessionSummary] = []

    init(home: String = CodexHome.path) {
        self.home = home
        self.titleStore = CodexTitleStore(home: home)
    }

    private var primary: RolloutReader? { readers[primaryPath] }
    var samples: [Sample] { primary?.samples ?? [] }
    var model: String { primary?.model ?? "" }
    var sessionID: String { primary?.sessionID ?? "" }
    var turnStart: Date? { primary?.turnStart }
    var turnOutput: Int64 { primary?.turnOutput ?? 0 }
    var turnGenSeconds: Double { primary?.turnGenSeconds ?? 0 }
    func isActive(at now: Date = Date()) -> Bool { primary?.isActive(at: now) ?? false }
    var turnActive: Bool { isActive(at: Date()) }
    func liveTPS(now: Date = Date()) -> Double? { primary?.liveTPS(now: now) }

    var activityDate: Date {
        guard let primary else { return .distantPast }
        return max(primary.samples.last?.completedAt ?? .distantPast,
                   primary.turnActive ? (primary.turnStart ?? .distantPast) : .distantPast)
    }

    var hasOnceData: Bool { !samples.isEmpty || isActive(at: Date()) }

    func poll(forceScan: Bool = false, now: Date = Date()) {
        let fullScan = forceScan || now.timeIntervalSince(lastFullScan) >= 60
        if fullScan || now.timeIntervalSince(lastScan) >= 5 {
            lastScan = now
            if fullScan { lastFullScan = now }
            let urls = CodexHome.recentRollouts(in: home, within: SpeedSummary.aggregationHistoryWindow, now: now,
                recentPartitionsOnly: !fullScan, keeping: trackedURLs)
            trackedURLs = urls
            let keep = Set(urls.map(\.path))
            readers = readers.filter { keep.contains($0.key) }
            titleStore.refresh()
        }
        for url in trackedURLs {
            let reader = readers[url.path] ?? RolloutReader()
            reader.read(url)
            readers[url.path] = reader
        }
        let all = trackedURLs.compactMap { readers[$0.path] }
        let activeReaders = all.filter { $0.isActive(at: now) }
        let chosen: RolloutReader?
        if let bestActive = activeReaders.max(by: { $0.lastActivityAt < $1.lastActivityAt }) {
            chosen = bestActive
        } else if let bestCompleted = all.filter({ !$0.samples.isEmpty }).max(by: {
            ($0.samples.last?.completedAt ?? .distantPast) < ($1.samples.last?.completedAt ?? .distantPast)
        }) {
            chosen = bestCompleted
        } else {
            chosen = all.first
        }
        primaryPath = chosen?.path ?? ""

        var built: [SessionSummary] = []
        var seen = Set<String>()
        for reader in all {
            let sid = reader.sessionID.isEmpty ? (CodexHome.sessionID(fromRolloutPath: reader.path) ?? reader.path) : reader.sessionID
            guard seen.insert(sid).inserted else { continue }
            let state = reader.activityState(at: now)
            let active = state.isRunning
            let lastSample = reader.samples.last
            let activityAt = max(active ? reader.lastActivityAt : .distantPast, lastSample?.completedAt ?? .distantPast)
            guard active || (lastSample != nil && now.timeIntervalSince(activityAt) <= SpeedSummary.multiSessionWindow) else { continue }
            let rawTitle = titleStore.title(for: sid) ?? reader.firstUserMessage
            built.append(SessionSummary(
                id: sid,
                title: SessionSummary.cleanTitle(rawTitle, fallback: sid),
                active: active,
                live: reader.liveTPS(now: now),
                last: lastSample?.effectiveTPS,
                activityAt: activityAt,
                inFlightStart: active ? (reader.turnStart ?? reader.inFlightStart) : nil,
                state: state,
                startedAt: reader.sessionStartedAt,
                isSubagent: reader.isChildOrFork
            ))
        }
        sessions = built
    }

    func snapshot(now: Date = Date()) -> SourceSnapshot {
        let active = isActive(at: now)
        let live = liveTPS(now: now)
        let last = samples.last?.effectiveTPS
        let completed = samples.last?.completedAt
        let history = samples.map { CallHistoryPoint(completedAt: $0.completedAt, speed: $0.effectiveTPS) }
        let measurement = L10n.text("This turn: output tokens / total completed-call duration, excluding tool execution; not instantaneous per-token speed.")
        let summary = SpeedSummary(name: source.label, active: active, live: live, last: last,
            completedAt: completed, history: history, model: model, measurement: measurement,
            sessions: sessions, metrics: samples.last?.metrics)
        let status = active ? "active" : (samples.isEmpty ? "no data" : "ready")
        let diagPath = primaryPath.isEmpty ? (home as NSString).appendingPathComponent("sessions") : primaryPath
        return SourceSnapshot(
            source: source,
            summary: summary,
            activityDate: max(completed ?? .distantPast, active ? (turnStart ?? .distantPast) : .distantPast),
            inFlightStart: active ? (turnStart ?? primary?.inFlightStart) : nil,
            liveSpeed: live,
            hasData: !samples.isEmpty || active,
            diagnostic: SourceDiagnostic(source: source, path: diagPath, status: status, sampleCount: samples.count),
            callIntervals: collectCallIntervals()
        )
    }

    private func collectCallIntervals() -> [CallInterval] {
        var seen = Set<String>()
        var result: [CallInterval] = []
        for reader in readers.values {
            let sid = reader.sessionID.isEmpty ? (CodexHome.sessionID(fromRolloutPath: reader.path) ?? reader.path) : reader.sessionID
            for (sample, id) in zip(reader.samples, reader.sampleIDs) {
                guard seen.insert(id).inserted else { continue }
                let interval = CallInterval(
                    sessionID: sid,
                    startedAt: sample.startedAt,
                    completedAt: sample.completedAt,
                    output: sample.output
                )
                if interval.isValid { result.append(interval) }
            }
        }
        return result
    }

    func completedSpeedSamples(now: Date = Date()) -> [SpeedHistorySample] {
        readers.values.flatMap { reader in
            zip(reader.samples, reader.sampleIDs).compactMap { sample, id in
                RolloutLineMachine.historySample(sample: sample, id: id)
            }
        }
    }

    func onceLines(now: Date = Date()) -> [String] {
        var lines = [
            "rollout:   \(primaryPath.isEmpty ? "-" : primaryPath)",
            "session:   \(sessionID)",
            "model:     \(model)",
            "responses: \(samples.count)"
        ]
        if let s = samples.last {
            lines.append("last:      \(Fmt.tps(s.effectiveTPS)) tok/s effective, \(Fmt.tps(s.visibleTPS)) tok/s visible")
            lines.append("last ttft: \(s.ttft.map { Fmt.secs($0) } ?? "-")  elapsed \(Fmt.secs(s.elapsed))  output \(s.output)")
        }
        if let live = liveTPS(now: now) {
            lines.append("live:      \(Fmt.tps(live)) tok/s  turn output \(turnOutput)")
        }
        if let primary {
            lines.append("median:    \(Fmt.tps(primary.medianTPS)) tok/s")
        }
        return lines
    }
}

// MARK: - Shared rollout line state machine

/// Pure per-line state machine shared by the live `RolloutReader` and the
/// historical `CodexSpeedBackfiller`. Both paths produce identical sample IDs,
/// timings, and sub-agent / fork parent-replay filtering.
final class RolloutLineMachine {
    private struct EncodedState: Codable {
        var sessionID: String
        var model: String
        var samplingStart: Double?
        var firstGeneratedAt: Double?
        var generatedEnd: Double?
        var sawFirstSessionMeta: Bool
        var isChildOrFork: Bool
        var childStartTimestamp: Double?
        var sawParentReplayMeta: Bool
        var sawChildActivityAfterMeta: Bool
        var prevCumulative: Int64?
    }

    var sessionID: String
    var model = ""
    var firstUserMessage = ""
    var startedMidFile: Bool

    private(set) var inFlightStart: Date?
    private(set) var turnOpen = false
    private(set) var firstEventAt: Date?
    private(set) var lastEventAt: Date?
    private(set) var turnStart: Date?
    private(set) var turnOutput: Int64 = 0
    private(set) var turnGenSeconds: Double = 0

    private var samplingStart: Date?
    private var firstGeneratedAt: Date?
    private var generatedEnd: Date?

    private var sawFirstSessionMeta = false
    private(set) var isChildOrFork = false
    private var childStartTimestamp: Double?
    private var sawParentReplayMeta = false
    private var sawChildActivityAfterMeta = false
    private var prevCumulative: Int64?
    private var pendingToolCallIDs: Set<String> = []
    private var awaitingAnonymousToolCall = false

    var isRunningTool: Bool {
        turnOpen && (!pendingToolCallIDs.isEmpty || awaitingAnonymousToolCall)
    }

    init(sessionID: String = "", startedMidFile: Bool = false) {
        self.sessionID = sessionID
        self.startedMidFile = startedMidFile
    }

    func reset(sessionID: String = "", startedMidFile: Bool = false) {
        self.sessionID = sessionID
        self.startedMidFile = startedMidFile
        model = ""
        firstUserMessage = ""
        inFlightStart = nil
        turnOpen = false
        firstEventAt = nil
        lastEventAt = nil
        turnStart = nil
        turnOutput = 0
        turnGenSeconds = 0
        samplingStart = nil
        firstGeneratedAt = nil
        generatedEnd = nil
        sawFirstSessionMeta = false
        isChildOrFork = false
        childStartTimestamp = nil
        sawParentReplayMeta = false
        sawChildActivityAfterMeta = false
        prevCumulative = nil
        pendingToolCallIDs.removeAll()
        awaitingAnonymousToolCall = false
    }

    func restoreState(_ encoded: String) {
        guard let data = Data(base64Encoded: encoded),
              let state = try? JSONDecoder().decode(EncodedState.self, from: data) else { return }
        if sessionID.isEmpty && !state.sessionID.isEmpty {
            sessionID = state.sessionID
        }
        model = state.model
        samplingStart = state.samplingStart.map { Date(timeIntervalSince1970: $0) }
        firstGeneratedAt = state.firstGeneratedAt.map { Date(timeIntervalSince1970: $0) }
        generatedEnd = state.generatedEnd.map { Date(timeIntervalSince1970: $0) }
        sawFirstSessionMeta = state.sawFirstSessionMeta
        isChildOrFork = state.isChildOrFork
        childStartTimestamp = state.childStartTimestamp
        sawParentReplayMeta = state.sawParentReplayMeta
        sawChildActivityAfterMeta = state.sawChildActivityAfterMeta
        prevCumulative = state.prevCumulative
    }

    func encodeState() -> String? {
        let state = EncodedState(
            sessionID: String(sessionID.prefix(128)),
            model: String(model.prefix(256)),
            samplingStart: samplingStart?.timeIntervalSince1970,
            firstGeneratedAt: firstGeneratedAt?.timeIntervalSince1970,
            generatedEnd: generatedEnd?.timeIntervalSince1970,
            sawFirstSessionMeta: sawFirstSessionMeta,
            isChildOrFork: isChildOrFork,
            childStartTimestamp: childStartTimestamp,
            sawParentReplayMeta: sawParentReplayMeta,
            sawChildActivityAfterMeta: sawChildActivityAfterMeta,
            prevCumulative: prevCumulative
        )
        guard let data = try? JSONEncoder().encode(state), data.count <= 4096 else { return nil }
        return data.base64EncodedString()
    }

    static func historySample(sample: Sample, id: String) -> SpeedHistorySample? {
        SpeedHistorySample(
            source: .codex,
            sampleID: id,
            sample: sample,
            basis: .e2e,
            duration: sample.elapsed,
            speed: sample.effectiveTPS
        )
    }

    func applyHeaderLine(_ line: Data) {
        guard !line.isEmpty,
              let row = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
        let type = (row["type"] as? String) ?? ""
        let payload = (row["payload"] as? [String: Any]) ?? [:]
        let payloadType = (payload["type"] as? String) ?? ""
        switch (type, payloadType) {
        case ("session_meta", _):
            if !sawFirstSessionMeta {
                sawFirstSessionMeta = true
                if sessionID.isEmpty,
                   let id = (payload["id"] as? String) ?? (payload["session_id"] as? String), !id.isEmpty {
                    sessionID = id
                }
                if let tsText = row["timestamp"] as? String,
                   let ts = ISO8601DateParser.parse(tsText) {
                    childStartTimestamp = ts.timeIntervalSince1970
                    if firstEventAt == nil { firstEventAt = ts }
                }
                isChildOrFork = Self.isChildOrForkMeta(payload)
            }
        case ("turn_context", _):
            if let m = payload["model"] as? String, !m.isEmpty { model = m }
        case ("event_msg", "user_message"):
            if firstUserMessage.isEmpty, let msg = payload["message"] as? String {
                let cleaned = msg.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty { firstUserMessage = cleaned }
            }
        default:
            break
        }
    }

    @discardableResult
    func ingest(_ line: Data) -> (sample: Sample, sampleID: String)? {
        guard !line.isEmpty, let row = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let tsText = row["timestamp"] as? String,
              let ts = ISO8601DateParser.parse(tsText) else { return nil }
        let tsEpoch = ts.timeIntervalSince1970
        let type = (row["type"] as? String) ?? ""
        let payload = (row["payload"] as? [String: Any]) ?? [:]
        let payloadType = (payload["type"] as? String) ?? ""

        if type == "session_meta" {
            if firstEventAt == nil { firstEventAt = ts }
            lastEventAt = ts
            if !sawFirstSessionMeta {
                sawFirstSessionMeta = true
                if sessionID.isEmpty,
                   let id = (payload["id"] as? String) ?? (payload["session_id"] as? String), !id.isEmpty {
                    sessionID = id
                }
                childStartTimestamp = tsEpoch
                isChildOrFork = Self.isChildOrForkMeta(payload)
            } else if isChildOrFork {
                sawParentReplayMeta = true
                sawChildActivityAfterMeta = false
                samplingStart = nil
                firstGeneratedAt = nil
                generatedEnd = nil
            }
            inFlightStart = (generatedEnd == nil && firstGeneratedAt == nil) ? samplingStart : nil
            return nil
        }

        let isBeforeChildStart = !startedMidFile && isChildOrFork && sawFirstSessionMeta
            && (childStartTimestamp.map { tsEpoch + 1e-6 < $0 } ?? false)
        if !startedMidFile && isChildOrFork && sawFirstSessionMeta && !isBeforeChildStart {
            let isChildActivity =
                (type == "event_msg" && (
                    payloadType == "task_started" ||
                    payloadType == "thread_settings_applied" ||
                    payloadType == "token_usage_record"
                )) ||
                type == "thread_settings_applied" ||
                type == "response_item" ||
                type == "token_usage_record"
            if isChildActivity {
                sawChildActivityAfterMeta = true
            }
        }

        if isBeforeChildStart {
            if type == "turn_context", let m = payload["model"] as? String, !m.isEmpty, model.isEmpty {
                model = m
            } else if type == "event_msg" && payloadType == "token_count" {
                let info = payload["info"] as? [String: Any]
                let totalUsage = info?["total_token_usage"] as? [String: Any]
                if let cumTotal = totalUsage.flatMap({ Self.optionalNonNegativeInt64($0, "total_tokens") }) {
                    prevCumulative = cumTotal
                }
                samplingStart = nil
                firstGeneratedAt = nil
                generatedEnd = nil
            }
            return nil
        }

        if firstEventAt == nil { firstEventAt = ts }
        lastEventAt = ts
        var produced: (sample: Sample, sampleID: String)?

        switch (type, payloadType) {
        case ("turn_context", _):
            if let m = payload["model"] as? String, !m.isEmpty { model = m }
            if generatedEnd == nil { samplingStart = ts }
            if !turnOpen { beginTurn(at: ts) }
        case ("event_msg", "task_started"):
            samplingStart = ts
            generatedEnd = nil
            firstGeneratedAt = nil
            beginTurn(at: ts)
        case ("event_msg", "user_message"):
            if firstUserMessage.isEmpty, let msg = payload["message"] as? String {
                let cleaned = msg.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty { firstUserMessage = cleaned }
            }
            clearPendingTools()
            if generatedEnd == nil { samplingStart = ts }
            if !turnOpen { beginTurn(at: ts) }
        case ("event_msg", "task_complete"), ("event_msg", "turn_aborted"):
            turnOpen = false
            inFlightStart = nil
            clearPendingTools()
        case ("response_item", _):
            trackToolCallState(payload)
            if isGenerated(payload) {
                if firstGeneratedAt == nil { firstGeneratedAt = ts }
                generatedEnd = ts
            } else if generatedEnd == nil && isInput(payload) {
                samplingStart = ts
            }
        case ("event_msg", "token_count"):
            let info = payload["info"] as? [String: Any]
            let usage = info?["last_token_usage"] as? [String: Any]
            let totalUsage = info?["total_token_usage"] as? [String: Any]
            let cumTotal = totalUsage.flatMap { Self.optionalNonNegativeInt64($0, "total_tokens") }
            let lastTotal: Int64? = usage.map { u in
                Self.optionalNonNegativeInt64(u, "total_tokens")
                    ?? clampedAdd(Self.optionalNonNegativeInt64(u, "input_tokens") ?? 0,
                                  Self.optionalNonNegativeInt64(u, "output_tokens") ?? 0)
            }

            var allowSample = true
            var isDuplicateSnapshot = false
            if let cumTotal, let prev = prevCumulative, cumTotal == prev {
                // Re-emitted cumulative snapshot on task_complete / state transition.
                allowSample = false
                isDuplicateSnapshot = true
            } else if !startedMidFile {
                if let cumTotal {
                    if let prev = prevCumulative {
                        if cumTotal < prev {
                            prevCumulative = cumTotal
                            if let lastTotal, cumTotal != lastTotal {
                                allowSample = false
                            } else if isChildOrFork {
                                sawChildActivityAfterMeta = true
                            }
                        } else {
                            let (delta, overflow) = cumTotal.subtractingReportingOverflow(prev)
                            prevCumulative = cumTotal
                            if isChildOrFork {
                                if sawParentReplayMeta && !sawChildActivityAfterMeta {
                                    allowSample = false
                                } else if let lastTotal, overflow || delta != lastTotal {
                                    allowSample = false
                                }
                            }
                        }
                    } else {
                        prevCumulative = cumTotal
                        if isChildOrFork {
                            if let lastTotal, cumTotal != lastTotal {
                                allowSample = false
                            } else {
                                sawChildActivityAfterMeta = true
                            }
                        } else if let lastTotal, cumTotal < lastTotal {
                            allowSample = false
                        }
                    }
                } else if isChildOrFork {
                    if !(sawChildActivityAfterMeta && (childStartTimestamp.map { tsEpoch > $0 + 1e-6 } ?? false)) {
                        allowSample = false
                    }
                }
            } else if let cumTotal {
                prevCumulative = cumTotal
            }

            if allowSample,
               let usage,
               let start = samplingStart, let end = generatedEnd {
                let elapsed = end.timeIntervalSince(start)
                let output = usage.int64("output_tokens")
                let reasoning = usage.int64("reasoning_output_tokens")
                if elapsed > 0 && output > 0 {
                    let sample = Sample(
                        startedAt: start,
                        completedAt: end,
                        firstOutputAt: firstGeneratedAt,
                        model: model,
                        input: usage.int64("input_tokens"),
                        cachedInput: usage.int64("cached_input_tokens"),
                        output: output,
                        reasoning: reasoning,
                        total: usage.int64("total_tokens")
                    )
                    // The token_count event is the only stable per-call marker in rollout JSONL.
                    let sampleID = HistoryStore.digest(
                        "codex|\(sessionID)|\(ts.timeIntervalSince1970)|\(model)|\(output)")
                    produced = (sample, sampleID)
                    turnOutput += output
                    turnGenSeconds += elapsed
                }
            }
            if !isDuplicateSnapshot || generatedEnd == nil {
                samplingStart = ts
                generatedEnd = nil
                firstGeneratedAt = nil
            }
        default:
            break
        }
        inFlightStart = (generatedEnd == nil && firstGeneratedAt == nil) ? samplingStart : nil
        return produced
    }

    func ingestForSpeedHistory(_ line: Data) -> SpeedHistorySample? {
        guard let produced = ingest(line) else { return nil }
        return Self.historySample(sample: produced.sample, id: produced.sampleID)
    }

    private func beginTurn(at ts: Date) {
        turnOpen = true
        turnStart = ts
        turnOutput = 0
        turnGenSeconds = 0
        clearPendingTools()
    }

    private func clearPendingTools() {
        pendingToolCallIDs.removeAll()
        awaitingAnonymousToolCall = false
    }

    private func trackToolCallState(_ payload: [String: Any]) {
        let type = (payload["type"] as? String) ?? ""
        let role = (payload["role"] as? String) ?? ""
        if type.hasSuffix("_call") {
            // Server-side web search calls complete inline without a paired *_call_output item.
            guard type != "web_search_call" else { return }
            if let callID = payload["call_id"] as? String, !callID.isEmpty {
                pendingToolCallIDs.insert(callID)
            } else {
                awaitingAnonymousToolCall = true
            }
            return
        }
        if type.hasSuffix("_call_output") {
            if let callID = payload["call_id"] as? String, !callID.isEmpty {
                pendingToolCallIDs.remove(callID)
            } else {
                awaitingAnonymousToolCall = false
            }
            if pendingToolCallIDs.isEmpty {
                awaitingAnonymousToolCall = false
            }
            return
        }
        if type == "reasoning" || (type == "message" && (role == "assistant" || role == "user")) {
            clearPendingTools()
        }
    }

    private func isGenerated(_ payload: [String: Any]) -> Bool {
        let type = (payload["type"] as? String) ?? ""
        if type == "reasoning" { return true }
        let role = (payload["role"] as? String) ?? ""
        if type == "message" && role == "assistant" { return true }
        return type.hasSuffix("_call")
    }

    private func isInput(_ payload: [String: Any]) -> Bool {
        let type = (payload["type"] as? String) ?? ""
        if type == "function_call_output" || type == "custom_tool_call_output" || type == "agent_message" { return true }
        let role = (payload["role"] as? String) ?? ""
        return type == "message" && (role == "user" || role == "developer" || role == "system")
    }

    private static func present(_ value: Any?) -> Bool {
        guard let value, !(value is NSNull) else { return false }
        if let text = value as? String { return !text.isEmpty }
        return true
    }

    static func isChildOrForkMeta(_ meta: [String: Any]) -> Bool {
        if meta["thread_source"] as? String == "subagent" { return true }
        if meta["source"] as? String == "subagent" { return true }
        if let source = meta["source"] as? [String: Any], present(source["subagent"]) { return true }
        if present(meta["parent_thread_id"]) || present(meta["forked_from_id"]) { return true }
        return false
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
}

// MARK: - Incremental rollout reader

final class RolloutReader {
    private(set) var samples: [Sample] = []
    private(set) var sampleIDs: [String] = []
    private(set) var path = ""
    private var machine = RolloutLineMachine()

    private static let activeTimeoutSeconds: TimeInterval = 5 * 60

    var model: String { machine.model }
    var sessionID: String { machine.sessionID }
    var firstUserMessage: String { machine.firstUserMessage }
    var inFlightStart: Date? { machine.inFlightStart }
    var isChildOrFork: Bool { machine.isChildOrFork }
    var sessionStartedAt: Date? { machine.turnStart ?? machine.firstEventAt ?? samples.first?.startedAt }
    var lastActivityAt: Date { max(samples.last?.completedAt ?? .distantPast, machine.lastEventAt ?? .distantPast) }
    func activityState(at now: Date) -> SessionActivityState {
        guard machine.turnOpen, let lastEventAt = machine.lastEventAt else { return .idle }
        guard abs(now.timeIntervalSince(lastEventAt)) < Self.activeTimeoutSeconds else { return .idle }
        return machine.isRunningTool ? .runningTool : .generating
    }
    func isActive(at now: Date) -> Bool {
        activityState(at: now).isRunning
    }
    var turnActive: Bool { isActive(at: Date()) }
    var turnStart: Date? { machine.turnStart }
    var turnOutput: Int64 { machine.turnOutput }
    var turnGenSeconds: Double { machine.turnGenSeconds }

    /// 本次回复的实时速度 = 已完成调用的输出 token ÷ 这些调用的实际生成时间（不含工具执行）
    func liveTPS(now: Date = Date()) -> Double? {
        guard isActive(at: now), turnOutput > 0, turnGenSeconds > 0 else { return nil }
        return Double(turnOutput) / turnGenSeconds
    }

    private var offset: Int64 = 0
    private var fileID: UInt64 = 0
    private var remainder = Data()
    private var skipPartialLeadingLine = false

    private let tailBytes: Int64 = 8 * 1024 * 1024
    private let headerBytes = 64 * 1024
    private let maxSamples = 300
    private let maxLineBytes = 4 * 1024 * 1024

    func read(_ url: URL) {
        if url.path != path { reset(url) }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            if !path.isEmpty { reset(url) }
            return
        }
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        if inode != fileID || size < offset {
            reset(url)
        }
        fileID = inode
        if size == offset { return }

        guard let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }
        do {
            var from = offset
            if from == 0 && size > tailBytes {
                readHeaderMetadata(handle: handle, limit: min(headerBytes, Int(size)))
                machine.startedMidFile = true
                from = size - tailBytes
                skipPartialLeadingLine = true
            }
            try handle.seek(toOffset: UInt64(from))
            offset = from
            while true {
                guard let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty else { break }
                consume(chunk)
            }
        } catch {
            return
        }
    }

    private func reset(_ url: URL) {
        path = url.path
        samples.removeAll()
        sampleIDs.removeAll()
        remainder = Data()
        skipPartialLeadingLine = false
        offset = 0
        fileID = 0
        machine.reset(sessionID: CodexHome.sessionID(fromRolloutPath: url.path) ?? "")
    }

    private func readHeaderMetadata(handle: FileHandle, limit: Int) {
        do {
            try handle.seek(toOffset: 0)
            guard let data = try handle.read(upToCount: limit), !data.isEmpty else { return }
            let lines = data.split(separator: 10, omittingEmptySubsequences: false)
            let completeCount = data.last == 10 ? lines.count : max(0, lines.count - 1)
            for index in 0..<completeCount {
                machine.applyHeaderLine(Data(lines[index]))
            }
        } catch {
            return
        }
    }

    private func consume(_ chunk: Data) {
        remainder.append(chunk)
        // The file cursor includes buffered partial lines, not just parsed rows.
        offset += Int64(chunk.count)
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
            if let produced = machine.ingest(Data(remainder[cursor..<nl])) {
                samples.append(produced.sample)
                sampleIDs.append(produced.sampleID)
                if samples.count > maxSamples {
                    samples.removeFirst(samples.count - maxSamples)
                    sampleIDs.removeFirst(sampleIDs.count - maxSamples)
                }
            }
            cursor = nl + 1
        }
        let consumedUpTo = cursor - remainder.startIndex
        if consumedUpTo > 0 {
            remainder = Data(remainder[cursor...])
        }
        if remainder.count > maxLineBytes {
            remainder.removeAll()
        }
    }

    var medianTPS: Double {
        let values = samples.map(\.effectiveTPS).sorted()
        guard !values.isEmpty else { return 0 }
        let mid = values.count / 2
        return values.count % 2 == 1 ? values[mid] : (values[mid - 1] + values[mid]) / 2
    }

    var totalOutput: Int64 { samples.reduce(0) { $0 + $1.output } }
}
