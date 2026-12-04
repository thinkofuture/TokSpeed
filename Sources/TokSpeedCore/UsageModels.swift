import Foundation

enum ProjectPathNormalizer {
    static let maxLength = 512

    /// Normalizes a raw local project path or directory identifier:
    /// - trims surrounding whitespace and newlines
    /// - decodes `file://` / `file://localhost` URIs
    /// - lexically resolves `.` / `..` and collapses repeated `/`
    /// - strips trailing `/` while preserving root `"/"`
    /// - caps length at 512 characters and maps empty/blank input to `nil`.
    static func normalize(_ raw: String?) -> String? {
        guard var value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        guard !value.contains("\0") else { return nil }

        if value.lowercased().hasPrefix("file://") {
            var stripped = String(value.dropFirst("file://".count))
            if stripped.lowercased().hasPrefix("localhost/") {
                stripped = String(stripped.dropFirst("localhost".count))
            } else if stripped.lowercased() == "localhost" {
                stripped = "/"
            }
            value = (stripped.removingPercentEncoding ?? stripped)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, !value.contains("\0") else { return nil }
        }

        if value == "~" || value.hasPrefix("~/") {
            value = (value as NSString).expandingTildeInPath
        }

        value = lexicallyNormalizePath(value)
        guard !value.isEmpty else { return nil }

        if value.count > maxLength {
            value = String(value.prefix(maxLength))
            while value.count > 1 && value.hasSuffix("/") {
                value.removeLast()
            }
        }
        return value.isEmpty ? nil : value
    }

    private static func lexicallyNormalizePath(_ path: String) -> String {
        let isAbsolute = path.hasPrefix("/")
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        var stack: [Substring] = []
        stack.reserveCapacity(parts.count)
        for part in parts {
            if part == "." {
                continue
            } else if part == ".." {
                if let last = stack.last, last != ".." {
                    stack.removeLast()
                } else if !isAbsolute {
                    stack.append("..")
                }
            } else {
                stack.append(part)
            }
        }
        if isAbsolute {
            return stack.isEmpty ? "/" : "/" + stack.joined(separator: "/")
        }
        return stack.joined(separator: "/")
    }

    /// Returns a privacy-safe short label (last non-empty path segment) without
    /// exposing `/Users/<name>`, `/home/<name>`, or hyphen-encoded home directories.
    static func redactedName(_ project: String?) -> String? {
        guard let normalized = normalize(project) else { return nil }
        let segments = redactedSegments(forNormalizedPath: normalized)
        return segments.last
    }

    /// Builds privacy-safe display labels for project identifiers. Uses
    /// `redactedName` by default and automatically adds parent segments when
    /// distinct paths share the same basename (e.g. `work/app` vs `play/app`).
    static func displayLabels(for projects: [String]) -> [String: String] {
        var uniqueProjects: [String] = []
        var seen = Set<String>()
        for project in projects where seen.insert(project).inserted {
            uniqueProjects.append(project)
        }

        struct Entry {
            let raw: String
            let normalized: String
            let segments: [String]
        }

        var entries: [Entry] = []
        entries.reserveCapacity(uniqueProjects.count)
        for raw in uniqueProjects {
            guard let normalized = normalize(raw) else { continue }
            entries.append(Entry(
                raw: raw,
                normalized: normalized,
                segments: redactedSegments(forNormalizedPath: normalized)
            ))
        }

        var depths: [String: Int] = Dictionary(uniqueKeysWithValues: entries.map { ($0.raw, 1) })

        func label(for entry: Entry, depth: Int) -> String {
            guard !entry.segments.isEmpty else { return "/" }
            if entry.segments == ["/"] { return "/" }
            let count = min(max(1, depth), entry.segments.count)
            return entry.segments.suffix(count).joined(separator: "/")
        }

        let maxDepth = entries.map { $0.segments.count }.max() ?? 1
        for _ in 1...max(1, maxDepth) {
            var groups: [String: [Entry]] = [:]
            for entry in entries {
                let currentLabel = label(for: entry, depth: depths[entry.raw] ?? 1)
                groups[currentLabel, default: []].append(entry)
            }
            var advancedAny = false
            for (_, group) in groups where group.count > 1 {
                let distinctNormalized = Set(group.map(\.normalized))
                guard distinctNormalized.count > 1 else { continue }
                for entry in group {
                    let current = depths[entry.raw] ?? 1
                    if current < entry.segments.count {
                        depths[entry.raw] = current + 1
                        advancedAny = true
                    }
                }
            }
            if !advancedAny { break }
        }

        var result: [String: String] = [:]
        result.reserveCapacity(entries.count)
        for entry in entries {
            result[entry.raw] = label(for: entry, depth: depths[entry.raw] ?? 1)
        }
        return result
    }

    private static func redactedSegments(forNormalizedPath normalized: String) -> [String] {
        if normalized == "/" { return ["/"] }
        var segments = normalized.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if normalized.hasPrefix("/"),
           segments.count >= 2 {
            let rootLower = segments[0].lowercased()
            if rootLower == "users" || rootLower == "home" {
                segments = ["~"] + segments.dropFirst(2)
            }
        }
        var expanded: [String] = []
        expanded.reserveCapacity(segments.count)
        for segment in segments {
            if let decoded = redactedHyphenEncodedHomeSegments(segment) {
                expanded.append(contentsOf: decoded)
            } else {
                expanded.append(segment)
            }
        }
        return expanded.isEmpty ? ["/"] : expanded
    }

    /// Detects Claude/Qwen/Pi hyphen-encoded home directory names such as
    /// `-Users-<user>-dev-tokspeed`, `-home-<user>-work-app`, `-Users-<user>`,
    /// `--Users-<user>-repo--`, or `Users-<user>-...` and strips the `Users/<user>`
    /// or `home/<user>` prefix so OS usernames are never leaked when redacting paths.
    private static func redactedHyphenEncodedHomeSegments(_ segment: String) -> [String]? {
        let hasLeadingHyphen = segment.hasPrefix("-")
        let trimmed = segment.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: "-", omittingEmptySubsequences: true).map(String.init)
        guard parts.count >= 2 else { return nil }

        let first = parts[0]
        let firstLower = first.lowercased()
        let isEncodedHomePrefix: Bool
        if hasLeadingHyphen {
            isEncodedHomePrefix = (firstLower == "users" || firstLower == "home")
        } else {
            isEncodedHomePrefix = (first == "Users") || (firstLower == "home" && parts.count >= 3)
        }
        guard isEncodedHomePrefix else { return nil }

        let remainder = Array(parts.dropFirst(2))
        if remainder.isEmpty {
            return ["~"]
        }
        return ["~"] + remainder
    }
}

enum UsageProjectFilter: Equatable, Hashable {
    case all
    case project(String)
    case unclassified
}

func clampedAdd(_ lhs: Int64, _ rhs: Int64) -> Int64 {
    let (sum, overflow) = lhs.addingReportingOverflow(rhs)
    if !overflow { return sum }
    return rhs >= 0 ? .max : .min
}

/// One locally observed token-usage record. Unlike a speed sample, a usage
/// bucket does not need a reliable duration: a call with token counts alone
/// still belongs in the usage totals and trend.
struct UsageBucket: Equatable {
    enum Kind: String {
        case call = "call"
        case day = "day"
        case summary = "summary"
    }

    let source: SourceMode
    /// Stable source-native identity (call, session or source range).
    let scope: String
    let model: String
    let kind: Kind
    let start: Date
    let input: Int64
    /// False when the local log does not report input tokens at all.
    let inputReported: Bool
    /// nil when the local log does not expose cache detail.
    let cachedInput: Int64?
    let output: Int64
    let reasoning: Int64
    let total: Int64?
    /// A partially scanned bucket must never replace a complete one.
    let complete: Bool
    /// Normalized local project/workspace path or identifier; nil means unclassified.
    let project: String?

    init(
        source: SourceMode,
        scope: String,
        model: String,
        kind: Kind,
        start: Date,
        input: Int64,
        inputReported: Bool,
        cachedInput: Int64?,
        output: Int64,
        reasoning: Int64,
        total: Int64?,
        complete: Bool,
        project: String? = nil
    ) {
        self.source = source
        self.scope = scope
        self.model = model
        self.kind = kind
        self.start = start
        self.input = input
        self.inputReported = inputReported
        self.cachedInput = cachedInput
        self.output = output
        self.reasoning = reasoning
        self.total = total
        self.complete = complete
        self.project = ProjectPathNormalizer.normalize(project)
    }

    var isValid: Bool {
        !scope.isEmpty && start.timeIntervalSinceReferenceDate.isFinite &&
        input >= 0 && output >= 0 && (input > 0 || output > 0)
    }

    /// Effective input total. Cached tokens are already part of input in the
    /// sources that report them, so they are shown separately, never added.
    var effectiveInput: Int64 { inputReported ? input : 0 }

    var effectiveTotal: Int64 { clampedAdd(effectiveInput, output) }

    /// Ranking used to keep the richest copy of one call. A transcript copied
    /// into another directory can carry zeroed usage, and streaming emits an
    /// early partial line before the final one; neither may displace the most
    /// complete payload already stored under the same stable key.
    var quality: Int64 {
        // Completeness outranks token count: an early streaming line or a
        // truncated copy must never displace a finished call, even when its
        // partially counted numbers happen to look larger.
        let rank: Int64 = complete ? 1_000_000_000_000 : 0
        let tokenScore = clampedAdd(clampedAdd(input, output), max(0, cachedInput ?? 0))
        let flags: Int64 = (inputReported ? 1 : 0) + (cachedInput == nil ? 0 : 1)
        return clampedAdd(clampedAdd(rank, tokenScore), flags)
    }
}

struct UsageQuery: Equatable {
    var sources: Set<SourceMode>?
    var from: Date?
    /// Exclusive upper bound.
    var to: Date?
    var model: String?
    var projectFilter: UsageProjectFilter = .all

    init(
        sources: Set<SourceMode>? = nil,
        from: Date? = nil,
        to: Date? = nil,
        model: String? = nil,
        projectFilter: UsageProjectFilter = .all
    ) {
        self.sources = sources
        self.from = from
        self.to = to
        self.model = model
        self.projectFilter = projectFilter
    }
}

enum SortDirection: String, Equatable {
    case ascending
    case descending
}

struct HistoryPageRequest: Equatable {
    var limit: Int = 200
    var offset: Int = 0
}

struct HistoryPageResult<Item: Equatable>: Equatable {
    let items: [Item]
    let offset: Int
    let limit: Int
    let hasMore: Bool
}

struct UsageSummary: Equatable {
    static let empty = UsageSummary(
        count: 0,
        input: nil,
        inputReportedCount: 0,
        cachedInput: nil,
        cachedReportedCount: 0,
        output: 0,
        reasoning: 0,
        total: 0,
        cacheRateNumerator: 0,
        cacheRateDenominator: 0,
        cacheRateRowCount: 0,
        reasoningRateNumerator: 0,
        reasoningRateDenominator: 0,
        reasoningPositiveRowCount: 0
    )

    let count: Int
    let input: Int64?
    let inputReportedCount: Int
    let cachedInput: Int64?
    let cachedReportedCount: Int
    let output: Int64
    let reasoning: Int64
    let total: Int64
    let cacheRateNumerator: Int64
    let cacheRateDenominator: Int64
    let cacheRateRowCount: Int
    let reasoningRateNumerator: Int64
    let reasoningRateDenominator: Int64
    let reasoningPositiveRowCount: Int

    var cacheHitRate: Double? {
        guard cacheRateRowCount > 0, cacheRateDenominator > 0 else { return nil }
        return min(1, max(0, Double(cacheRateNumerator) / Double(cacheRateDenominator)))
    }

    var reasoningRate: Double? {
        guard (reasoningPositiveRowCount > 0 || reasoning > 0), reasoningRateDenominator > 0 else { return nil }
        return min(1, max(0, Double(reasoningRateNumerator) / Double(reasoningRateDenominator)))
    }
}

struct UsageDailyPoint: Equatable {
    let day: Date
    let dayKey: String
    let input: Int64?
    let cachedInput: Int64?
    let output: Int64
    let reasoning: Int64
    let total: Int64
    let count: Int
}

enum UsageDailyGroupBy: String, CaseIterable, Equatable {
    case day
    case source
    case model
}

struct UsageDailySeriesPoint: Equatable {
    let day: Date
    let dayKey: String
    let source: SourceMode?
    let model: String?
    let input: Int64?
    let cachedInput: Int64?
    let output: Int64
    let reasoning: Int64
    let total: Int64
    let count: Int
}

struct UsageSourceSummary: Equatable {
    let source: SourceMode
    let input: Int64?
    let cachedInput: Int64?
    let output: Int64
    let reasoning: Int64
    let total: Int64
    let count: Int
    let cacheRateNumerator: Int64
    let cacheRateDenominator: Int64
    let cacheRateRowCount: Int

    var cacheHitRate: Double? {
        guard cacheRateRowCount > 0, cacheRateDenominator > 0 else { return nil }
        return min(1, max(0, Double(cacheRateNumerator) / Double(cacheRateDenominator)))
    }
}

struct UsageProjectSummary: Equatable {
    /// nil represents unclassified records (no project recorded).
    let project: String?
    let input: Int64?
    let cachedInput: Int64?
    let output: Int64
    let reasoning: Int64
    let total: Int64
    let count: Int
    let cacheRateNumerator: Int64
    let cacheRateDenominator: Int64
    let cacheRateRowCount: Int

    var cacheHitRate: Double? {
        guard cacheRateRowCount > 0, cacheRateDenominator > 0 else { return nil }
        return min(1, max(0, Double(cacheRateNumerator) / Double(cacheRateDenominator)))
    }
}

enum UsageCostGroupBy: String, Equatable {
    case none
    case source
    case project
    case day
}

struct UsageCostGroup: Equatable {
    /// `""` for `.none`, `source.rawValue` for `.source`, `project ?? ""` for
    /// `.project`, and `YYYY-MM-DD` for `.day`.
    let groupKey: String
    let source: SourceMode
    let model: String
    let uncachedInput: Int64
    let cachedInput: Int64
    let visibleOutput: Int64
    let reasoning: Int64
    let total: Int64
    let count: Int
}

enum UsageSortColumn: String, CaseIterable, Equatable {
    case time
    case source
    case model
    case project
    case input
    case cached
    case output
    case reasoning
    case total
}

struct UsageSort: Equatable {
    var column: UsageSortColumn = .time
    var direction: SortDirection = .descending
}

struct UsageStats {
    let buckets: [UsageBucket]

    var count: Int { buckets.count }

    /// nil means no source in the selection reported this field.
    var input: Int64? {
        let values = buckets.filter(\.inputReported).map(\.input)
        return values.isEmpty ? nil : values.reduce(0, clampedAdd)
    }

    var cachedInput: Int64? {
        let values = buckets.compactMap(\.cachedInput)
        return values.isEmpty ? nil : values.reduce(0, clampedAdd)
    }

    var output: Int64 { buckets.reduce(0) { clampedAdd($0, $1.output) } }
    var reasoning: Int64 { buckets.reduce(0) { clampedAdd($0, $1.reasoning) } }

    var total: Int64 { buckets.reduce(0) { clampedAdd($0, $1.effectiveTotal) } }

    /// Daily totals in the machine's local calendar. Optional fields stay nil
    /// when every record in that day omits them.
    var byDay: [(day: Date, input: Int64?, cached: Int64?, output: Int64, count: Int)] {
        let calendar = Calendar.current
        let grouped = Dictionary(grouping: buckets) { calendar.startOfDay(for: $0.start) }
        return grouped.keys.sorted().map { day in
            let records = grouped[day]!
            let reportedInput = records.filter(\.inputReported).map(\.input)
            let caches = records.compactMap(\.cachedInput)
            return (day,
                    reportedInput.isEmpty ? nil : reportedInput.reduce(0, clampedAdd),
                    caches.isEmpty ? nil : caches.reduce(0, clampedAdd),
                    records.reduce(0) { clampedAdd($0, $1.output) },
                    records.count)
        }
    }

    var bySource: [(source: SourceMode, input: Int64?, cached: Int64?, output: Int64, count: Int)] {
        let grouped = Dictionary(grouping: buckets, by: \.source)
        return grouped.keys.sorted { $0.rawValue < $1.rawValue }.map { source in
            let records = grouped[source]!
            let reportedInput = records.filter(\.inputReported).map(\.input)
            let caches = records.compactMap(\.cachedInput)
            return (source,
                    reportedInput.isEmpty ? nil : reportedInput.reduce(0, clampedAdd),
                    caches.isEmpty ? nil : caches.reduce(0, clampedAdd),
                    records.reduce(0) { clampedAdd($0, $1.output) },
                    records.count)
        }
    }
}
