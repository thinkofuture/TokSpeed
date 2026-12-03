import Foundation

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

enum UsageSortColumn: String, CaseIterable, Equatable {
    case time
    case source
    case model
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
