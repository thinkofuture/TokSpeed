import Foundation

struct Sample {
    var startedAt: Date
    var completedAt: Date
    var firstOutputAt: Date?
    var model: String
    var input: Int64
    var cachedInput: Int64
    var output: Int64
    var reasoning: Int64
    var total: Int64

    var elapsed: Double { completedAt.timeIntervalSince(startedAt) }
    var effectiveTPS: Double { elapsed > 0 ? Double(output) / elapsed : 0 }
    var visibleTPS: Double { elapsed > 0 ? Double(max(0, output - reasoning)) / elapsed : 0 }
    var ttft: Double? { firstOutputAt.map { $0.timeIntervalSince(startedAt) } }
    var metrics: CallMetrics { .init(input: input, output: output, firstToken: ttft) }
}

enum SessionActivityState: Int, Equatable, Comparable {
    case idle = 0
    case runningTool = 1
    case generating = 2

    var isRunning: Bool { self != .idle }

    var localizedLabel: String {
        switch self {
        case .generating: return L10n.text("Generating")
        case .runningTool: return L10n.text("Running tool")
        case .idle: return L10n.text("Idle")
        }
    }

    static func < (lhs: SessionActivityState, rhs: SessionActivityState) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

struct SessionSummary: Equatable {
    let id: String
    let title: String
    let active: Bool
    let state: SessionActivityState
    let live: Double?
    let last: Double?
    let activityAt: Date
    let inFlightStart: Date?
    let startedAt: Date?
    let isSubagent: Bool

    init(id: String,
         title: String,
         active: Bool,
         live: Double?,
         last: Double?,
         activityAt: Date,
         inFlightStart: Date?,
         state: SessionActivityState? = nil,
         startedAt: Date? = nil,
         isSubagent: Bool = false) {
        self.id = id
        self.title = title
        let resolvedState = state ?? (active ? .generating : .idle)
        self.state = resolvedState
        self.active = active || resolvedState.isRunning
        self.live = live
        self.last = last
        self.activityAt = activityAt
        self.inFlightStart = inFlightStart
        self.startedAt = startedAt
        self.isSubagent = isSubagent
    }

    var current: Double? { active ? StatusDisplay.validSpeed(live) : nil }
    var speed: Double? { active ? current : StatusDisplay.validSpeed(last) }
    var isWaitingForSpeed: Bool { active && current == nil }

    func speedText(now: Date = Date()) -> String {
        if let speed { return Fmt.tps(speed) }
        return "—"
    }

    func statusToolTip(now: Date = Date()) -> String {
        let displayTitle = isSubagent ? "\(title) (\(L10n.text("Subagent")))" : title
        if let speed {
            return L10n.text("%@ · %@ · %@ tok/s", displayTitle, state.localizedLabel, Fmt.tps(speed))
        }
        if state == .runningTool, let start = inFlightStart {
            return L10n.text("%@ is running tool (%d s elapsed)", displayTitle, Int(max(0, now.timeIntervalSince(start))))
        }
        if state == .runningTool {
            return L10n.text("%@ · %@", displayTitle, L10n.text("Running tool"))
        }
        if active, let start = inFlightStart {
            return L10n.text("%@ is generating (%d s elapsed)", displayTitle, Int(max(0, now.timeIntervalSince(start))))
        }
        if active {
            return L10n.text("%@ · %@", displayTitle, L10n.text("Waiting for data"))
        }
        return displayTitle
    }

    static func cleanTitle(_ raw: String?, fallback: String) -> String {
        let firstLine = (raw ?? "")
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? ""
        let collapsed = firstLine.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        let candidate = collapsed.isEmpty ? shortID(fallback) : collapsed
        if candidate.count <= 60 { return candidate }
        return String(candidate.prefix(59)) + "…"
    }

    static func shortID(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "—" }
        if trimmed.count <= 12 { return trimmed }
        return String(trimmed.prefix(8))
    }
}

enum SourceMode: String, CaseIterable {
    case auto, codex, opencode, claude, antigravity, hermes, cursor, gemini, lmstudio, pi, qwen, cline, roocode, kilocode, copilot, goose

    static let allTools: [SourceMode] = ToolOrder.popular

    var label: String {
        if self == .auto { return L10n.text("Automatic") }
        return SourceRegistry.descriptor(for: self)?.label ?? rawValue
    }

    var symbol: String {
        if self == .auto { return "bolt.fill" }
        return SourceRegistry.descriptor(for: self)?.fallbackSymbol ?? "bolt.fill"
    }
}

enum ToolOrder {
    // A static popularity-oriented default, not a measured or network-fetched ranking.
    static let popular: [SourceMode] = SourceRegistry.orderedSources

    static func normalized(_ saved: [String]) -> [SourceMode] {
        var result: [SourceMode] = []
        for raw in saved + popular.map(\.rawValue) {
            if let source = SourceMode(rawValue: raw), source != .auto, !result.contains(source) {
                result.append(source)
            }
        }
        return result
    }

    static func moving(_ source: SourceMode, to destination: Int, in order: [SourceMode]) -> [SourceMode] {
        guard let index = order.firstIndex(of: source), order.indices.contains(destination) else { return order }
        var result = order
        result.remove(at: index)
        result.insert(source, at: destination)
        return result
    }
}

enum StatusDisplay: String, CaseIterable {
    case speedAndUnit, numbersOnly, iconOnly

    var label: String {
        switch self {
        case .speedAndUnit: return L10n.text("Number and unit")
        case .numbersOnly: return L10n.text("Number only")
        case .iconOnly: return L10n.text("Icon only")
        }
    }

    func title(active: Bool, speed: Double?, elapsed: Double) -> String {
        guard active, self != .iconOnly else { return "" }
        if let speed = Self.validSpeed(speed) {
            return Fmt.tps(speed) + (self == .speedAndUnit ? " tok/s" : "")
        }
        return ""
    }

    func showsActivitySpinner(active: Bool, speed: Double?) -> Bool {
        active && self != .iconOnly && Self.validSpeed(speed) == nil
    }

    static func validSpeed(_ value: Double?) -> Double? {
        value.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    }

    func usesAppLogo(active: Bool) -> Bool { !active || self == .iconOnly }
}

enum PanelLayout: String, CaseIterable {
    case chart, classic

    var label: String {
        switch self {
        case .chart: return L10n.text("Trend chart")
        case .classic: return L10n.text("Detailed list")
        }
    }
}

enum SpeedAggregationMode: String, CaseIterable {
    case aggregate, singleSession

    var label: String {
        switch self {
        case .aggregate: return L10n.text("Combined throughput")
        case .singleSession: return L10n.text("Primary session")
        }
    }
}

struct CallHistoryPoint: Equatable {
    let completedAt: Date
    let speed: Double
    let concurrency: Int

    init(completedAt: Date, speed: Double, concurrency: Int = 1) {
        self.completedAt = completedAt
        self.speed = speed
        self.concurrency = max(1, concurrency)
    }

    var isValid: Bool { completedAt.timeIntervalSinceReferenceDate.isFinite && speed.isFinite && speed > 0 }
}

struct CallMetrics: Equatable {
    var input: Int64?
    var output: Int64
    var firstToken: Double?
    var firstChunk: Double?
}

struct SpeedSummary: Equatable {
    static let historyLimit = 60
    /// Discovery window for multi-session readers to keep concurrent session history intact.
    static let multiSessionWindow: TimeInterval = 5 * 60
    /// Longer retention window so recent concurrent sessions stay represented in the aggregated chart.
    static let aggregationHistoryWindow: TimeInterval = 30 * 60
    /// Brief cooldown window to keep just-finished sessions visible (dimmed) in the session list before hiding.
    static let sessionCooldownWindow: TimeInterval = 60
    /// Default number of sub-sessions shown before offering an inline expand toggle.
    static let defaultCollapsedSessionLimit = 6
    static let maxVisibleSessions = defaultCollapsedSessionLimit
    let name: String
    let active: Bool
    let live: Double?
    let last: Double?
    let completedAt: Date?
    let history: [CallHistoryPoint]
    let model: String
    let measurement: String
    let sessions: [SessionSummary]
    let metrics: CallMetrics?
    let isAggregated: Bool
    let activeSessionCount: Int
    let liveConcurrency: Int

    init(name: String, active: Bool, live: Double?, last: Double?, completedAt: Date?,
         history: [CallHistoryPoint], model: String, measurement: String,
         sessions: [SessionSummary] = [], metrics: CallMetrics? = nil,
         isAggregated: Bool = false, activeSessionCount: Int? = nil, liveConcurrency: Int = 1) {
        self.name = name
        self.active = active
        self.live = live
        self.last = last
        self.completedAt = completedAt
        self.history = history
        self.model = model
        self.measurement = measurement
        self.sessions = sessions
        self.metrics = metrics
        self.isAggregated = isAggregated
        let runningSessions = sessions.filter(\.state.isRunning).count
        self.activeSessionCount = activeSessionCount ?? max(runningSessions, active ? 1 : 0)
        self.liveConcurrency = max(1, liveConcurrency)
    }

    var current: Double? { active ? StatusDisplay.validSpeed(live) : nil }
    var value: String { (current ?? StatusDisplay.validSpeed(last)).map(Fmt.tps) ?? "—" }
    var recent: [CallHistoryPoint] {
        Array(history.filter(\.isValid).sorted { $0.completedAt < $1.completedAt }.suffix(Self.historyLimit))
    }

    func visibleSessions(now: Date = Date(), limit: Int? = nil) -> [SessionSummary] {
        let cutoff = now.addingTimeInterval(-Self.sessionCooldownWindow)
        let eligible = sessions.filter { session in
            (session.state.isRunning || session.activityAt >= cutoff) && (session.state.isRunning || session.speed != nil)
        }
        guard eligible.count >= 2 else { return [] }
        let sorted = eligible.sorted { lhs, rhs in
            if lhs.state.isRunning != rhs.state.isRunning { return lhs.state.isRunning }
            if lhs.state.isRunning {
                // Keep active rows stable without jumping on every log append.
                if lhs.isSubagent != rhs.isSubagent { return !lhs.isSubagent }
                if let lhsStart = lhs.startedAt, let rhsStart = rhs.startedAt, lhsStart != rhsStart {
                    return lhsStart > rhsStart
                }
                if lhs.startedAt != nil || rhs.startedAt != nil {
                    if lhs.startedAt != nil { return true }
                    return false
                }
                if lhs.activityAt != rhs.activityAt { return lhs.activityAt > rhs.activityAt }
                return lhs.id < rhs.id
            }
            if lhs.activityAt != rhs.activityAt { return lhs.activityAt > rhs.activityAt }
            return lhs.id < rhs.id
        }
        if let limit {
            return Array(sorted.prefix(max(0, limit)))
        }
        return sorted
    }

    func caption(now: Date = Date()) -> String {
        if current != nil {
            if isAggregated && liveConcurrency >= 2 {
                return L10n.text("Live · ×%d", liveConcurrency)
            }
            return L10n.text("This turn")
        }
        guard StatusDisplay.validSpeed(last) != nil else { return active ? L10n.text("Waiting for data") : L10n.text("No data") }
        guard let date = completedAt else { return L10n.text("Last call") }
        let age = max(0, now.timeIntervalSince(date))
        let time: String
        if age < 5 { time = L10n.text("Just now") }
        else if age < 60 { time = L10n.text("%d s ago", Int(age)) }
        else if age < 3600 { time = L10n.text("%d min ago", Int(age / 60)) }
        else if age < 86400 { time = L10n.text("%d h ago", Int(age / 3600)) }
        else { time = L10n.text("%d d ago", Int(age / 86400)) }
        return L10n.text("Last · %@", time)
    }

    var measurementDetails: String? {
        guard !measurement.isEmpty else { return nil }
        var lines: [String] = []
        if isAggregated && activeSessionCount >= 2 {
            lines.append(L10n.text("%d active sessions", activeSessionCount))
        }
        if let input = metrics?.input { lines.append(L10n.text("Input: %@ tokens", Fmt.int(input))) }
        if let output = metrics?.output { lines.append(L10n.text("Output: %@ tokens", Fmt.int(output))) }
        if let wait = metrics?.firstToken { lines.append(L10n.text("First token: %@", Fmt.secs(wait))) }
        if let wait = metrics?.firstChunk { lines.append(L10n.text("First chunk: %@", Fmt.secs(wait))) }
        let speeds = history.filter(\.isValid).map(\.speed).sorted()
        if !speeds.isEmpty {
            let middle = speeds.count / 2
            let median = speeds.count.isMultiple(of: 2) ? (speeds[middle - 1] + speeds[middle]) / 2 : speeds[middle]
            lines.append(L10n.text("Median: %@ tok/s", Fmt.tps(median)))
        }
        lines.append(measurement)
        return lines.joined(separator: "\n")
    }

    func tooltip(details: String) -> String {
        let identity = model.isEmpty ? name : "\(name) · \(model)"
        return "\(identity)\n\(details)"
    }
}

struct SourceDiagnostic: Equatable {
    let source: SourceMode
    let path: String
    let status: String
    let sampleCount: Int
}

struct SourceSnapshot {
    let source: SourceMode
    let summary: SpeedSummary
    let activityDate: Date
    let inFlightStart: Date?
    let liveSpeed: Double?
    let hasData: Bool
    let diagnostic: SourceDiagnostic
    let callIntervals: [CallInterval]

    init(source: SourceMode,
         summary: SpeedSummary,
         activityDate: Date,
         inFlightStart: Date?,
         liveSpeed: Double?,
         hasData: Bool,
         diagnostic: SourceDiagnostic,
         callIntervals: [CallInterval] = []) {
        self.source = source
        self.summary = summary
        self.activityDate = activityDate
        self.inFlightStart = inFlightStart
        self.liveSpeed = liveSpeed
        self.hasData = hasData
        self.diagnostic = diagnostic
        self.callIntervals = callIntervals
    }

    func resolvedSummary(mode: SpeedAggregationMode, now: Date = Date()) -> SpeedSummary {
        SpeedAggregator.resolveSummary(for: self, mode: mode, now: now)
    }

    func resolvedLiveSpeed(mode: SpeedAggregationMode, now: Date = Date()) -> Double? {
        guard mode == .aggregate else { return liveSpeed }
        return resolvedSummary(mode: .aggregate, now: now).current
    }
}

enum Fmt {
    private static let lock = NSLock()
    private static let integerFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        return f
    }()
    private static let compactFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.usesGroupingSeparator = false
        f.minimumFractionDigits = 0
        f.maximumFractionDigits = 1
        f.roundingMode = .halfUp
        return f
    }()
    private static let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f
    }()
    private static let clockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()
    private static let shortDateTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .short
        return f
    }()

    static func tps(_ v: Double) -> String { String(format: v > 10 ? "%.0f" : "%.1f", v) }
    static func secs(_ v: Double) -> String { String(format: "%.2fs", v) }

    static func int(_ v: Int64) -> String {
        lock.lock()
        defer { lock.unlock() }
        return integerFormatter.string(from: NSNumber(value: v)) ?? "\(v)"
    }

    static func compact(_ v: Int64, locale: Locale = Locale(identifier: L10n.language)) -> String {
        compact(Double(v), locale: locale)
    }

    static func compact(_ v: Double, locale: Locale = Locale(identifier: L10n.language)) -> String {
        guard v.isFinite else { return "—" }
        let negative = v < 0
        let absVal = abs(v)
        let prefix = negative ? "-" : ""

        if absVal < 1_000 {
            let rounded = absVal.rounded(.toNearestOrAwayFromZero)
            if rounded == 0 { return "0" }
            if rounded >= 1_000 { return "\(prefix)1K" }
            return "\(prefix)\(Int64(rounded))"
        }

        let suffixes = ["K", "M", "B", "T"]
        let scales: [Double] = [1e3, 1e6, 1e9, 1e12]
        var index: Int
        if absVal < 1e6 { index = 0 }
        else if absVal < 1e9 { index = 1 }
        else if absVal < 1e12 { index = 2 }
        else { index = 3 }

        let scaled = absVal / scales[index]
        if scaled < 100 {
            let tenths = (absVal / (scales[index] / 10)).rounded(.toNearestOrAwayFromZero)
            if tenths >= 1_000 {
                return "\(prefix)100\(suffixes[index])"
            }
            let tenthsInt = Int64(tenths)
            if tenthsInt % 10 == 0 {
                return "\(prefix)\(tenthsInt / 10)\(suffixes[index])"
            }
            let formatted = formatCompactNumber(Double(tenthsInt) / 10.0, maxFractionDigits: 1, locale: locale)
            return "\(prefix)\(formatted)\(suffixes[index])"
        }

        let whole = scaled.rounded(.toNearestOrAwayFromZero)
        if whole >= 1_000 && index + 1 < suffixes.count {
            return "\(prefix)1\(suffixes[index + 1])"
        }
        let formatted = formatCompactNumber(whole, maxFractionDigits: 0, locale: locale)
        return "\(prefix)\(formatted)\(suffixes[index])"
    }

    static func percent(_ ratio: Double, locale: Locale = Locale(identifier: L10n.language)) -> String {
        guard ratio.isFinite else { return "—" }
        let percentValue = ratio * 100.0
        guard percentValue.isFinite else { return "—" }
        let negative = percentValue < 0
        let absPercent = abs(percentValue)
        let scaledTenths = absPercent * 10.0
        if scaledTenths.isFinite {
            let tenths = scaledTenths.rounded(.toNearestOrAwayFromZero)
            if tenths == 0 { return "0%" }
            let prefix = negative ? "-" : ""
            if tenths < Double(Int64.max) {
                let tenthsInt = Int64(tenths)
                if tenthsInt % 10 == 0 {
                    return "\(prefix)\(tenthsInt / 10)%"
                }
                let formatted = formatCompactNumber(Double(tenthsInt) / 10.0, maxFractionDigits: 1, locale: locale)
                return "\(prefix)\(formatted)%"
            }
            let formatted = formatCompactNumber(tenths / 10.0, maxFractionDigits: 0, locale: locale)
            return "\(prefix)\(formatted)%"
        }
        let prefix = negative ? "-" : ""
        let formatted = formatCompactNumber(absPercent, maxFractionDigits: 0, locale: locale)
        return "\(prefix)\(formatted)%"
    }

    static func bytes(_ count: Int64) -> String {
        lock.lock()
        defer { lock.unlock() }
        return byteFormatter.string(fromByteCount: count)
    }

    static func clock(_ d: Date) -> String {
        lock.lock()
        defer { lock.unlock() }
        return clockFormatter.string(from: d)
    }

    static func shortDateTime(_ d: Date, locale: Locale = Locale(identifier: L10n.language)) -> String {
        lock.lock()
        defer { lock.unlock() }
        shortDateTimeFormatter.locale = locale
        return shortDateTimeFormatter.string(from: d)
    }

    private static func formatCompactNumber(_ value: Double, maxFractionDigits: Int, locale: Locale) -> String {
        lock.lock()
        defer { lock.unlock() }
        compactFormatter.locale = locale
        compactFormatter.maximumFractionDigits = maxFractionDigits
        return compactFormatter.string(from: NSNumber(value: value)) ?? String(format: "%.\(maxFractionDigits)f", value)
    }
}

enum ISO8601DateParser {
    private static let lock = NSLock()
    private static let fractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let wholeSeconds: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func parse(_ text: String) -> Date? {
        lock.lock()
        defer { lock.unlock() }
        return fractional.date(from: text) ?? wholeSeconds.date(from: text)
    }
}

extension ISO8601DateFormatter {
    static let codex: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}

extension Dictionary where Key == String, Value == Any {
    func int64(_ key: String) -> Int64 {
        if let n = self[key] as? NSNumber { return n.int64Value }
        if let i = self[key] as? Int64 { return i }
        if let i = self[key] as? Int { return Int64(i) }
        return 0
    }
}
