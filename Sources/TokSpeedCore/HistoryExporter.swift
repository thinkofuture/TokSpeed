import Foundation

/// Time window presets shared across exports and CLI queries, matching `HistoryRange`
/// semantics in `HistoryWindow.swift`.
enum ExportDateRange: String, CaseIterable, Equatable {
    case today
    case week
    case month
    case all

    var cliName: String {
        switch self {
        case .today: return "today"
        case .week: return "7d"
        case .month: return "30d"
        case .all: return "all"
        }
    }

    var reportTitle: String {
        switch self {
        case .today: return "Daily Report (Today)"
        case .week: return "Weekly Report (Last 7 Days)"
        case .month: return "Monthly Report (Last 30 Days)"
        case .all: return "All-Time Summary"
        }
    }

    var shortLabel: String {
        switch self {
        case .today: return "Today"
        case .week: return "Last 7 days"
        case .month: return "Last 30 days"
        case .all: return "All time"
        }
    }

    static func parse(_ raw: String) -> ExportDateRange? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "today": return .today
        case "7d", "week": return .week
        case "30d", "month": return .month
        case "all": return .all
        default: return nil
        }
    }

    /// The start of the first local day included, in the given calendar's time zone.
    func from(now: Date = Date(), calendar: Calendar = .current) -> Date? {
        let midnight = calendar.startOfDay(for: now)
        switch self {
        case .today: return midnight
        case .week: return calendar.date(byAdding: .day, value: -6, to: midnight)
        case .month: return calendar.date(byAdding: .day, value: -29, to: midnight)
        case .all: return nil
        }
    }
}

struct HistoryExportOptions: Equatable {
    var redactProjectPaths: Bool
    var currency: CurrencyCode?
    var now: Date
    var calendar: Calendar

    init(
        redactProjectPaths: Bool = true,
        currency: CurrencyCode? = nil,
        now: Date = Date(),
        calendar: Calendar = .current
    ) {
        self.redactProjectPaths = redactProjectPaths
        self.currency = currency
        self.now = now
        self.calendar = calendar
    }
}

/// Pure-Foundation export, Markdown report, JSON schema, and terminal summary engine.
/// Uses the exact same `HistoryStore` SQL aggregations and `PricingCatalog` offline
/// API-equivalent estimates as the History UI.
enum HistoryExporter {
    static let schemaVersion = 1

    private static let posixLocale = Locale(identifier: "en_US_POSIX")
    private static let displayLocale = Locale(identifier: "en_US")

    private static let isoLock = NSLock()
    private static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let intFormatterLock = NSLock()
    private static let displayIntFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.locale = displayLocale
        formatter.numberStyle = .decimal
        return formatter
    }()

    private static let formulaTriggerScalars: Set<UnicodeScalar> = [
        "=", "+", "-", "@", "\t", "\r"
    ]

    // MARK: - CSV Export

    static let usageCSVHeader =
        "timestamp,source,project,model,scope,input_tokens,input_reported,cached_input_tokens,output_tokens,reasoning_tokens,total_tokens,estimated_cost,currency,pricing_status"

    static let speedCSVHeader =
        "timestamp,source,model,basis,basis_group,speed_tps,output_tokens,duration_seconds,ttft_seconds,sample_id"

    static func exportUsageCSV(
        store: HistoryStore,
        query: UsageQuery,
        pricing: PricingCatalog,
        options: HistoryExportOptions = .init()
    ) -> String {
        let context = resolvedPricingContext(pricing: pricing, currencyOverride: options.currency)
        let records = allUsageBucketsDescending(store: store, query: query)
        var lines: [String] = []
        lines.reserveCapacity(records.count + 1)
        lines.append(usageCSVHeader)

        for bucket in records {
            let timestamp = formatISO8601UTC(bucket.start)
            let sourceText = csvEscapeText(bucket.source.rawValue)
            let projectValue: String
            if let project = bucket.project {
                let displayProject = options.redactProjectPaths
                    ? (ProjectPathNormalizer.redactedName(project) ?? "")
                    : project
                projectValue = csvEscapeText(displayProject)
            } else {
                projectValue = ""
            }
            let modelText = csvEscapeText(bucket.model)
            let scopeText = csvEscapeText(bucket.scope)
            let inputTokens = bucket.inputReported ? "\(bucket.input)" : ""
            let inputReported = bucket.inputReported ? "true" : "false"
            let cachedTokens = bucket.cachedInput.map(String.init) ?? ""
            let outputTokens = "\(bucket.output)"
            let reasoningTokens = "\(bucket.reasoning)"
            let totalTokens = "\(bucket.effectiveTotal)"

            let estimatedCost: String
            let pricingStatus: String
            if let usd = pricing.estimateUSD(for: bucket),
               usd.isFinite, usd >= 0 {
                let converted = usd * context.exchangeRate
                if converted.isFinite, converted >= 0 {
                    estimatedCost = formatCSVDouble(converted, decimals: 6)
                    pricingStatus = "priced"
                } else {
                    estimatedCost = ""
                    pricingStatus = "unpriced"
                }
            } else {
                estimatedCost = ""
                pricingStatus = "unpriced"
            }

            let currencyText = csvEscapeText(context.currency.rawValue)
            let statusText = csvEscapeText(pricingStatus)

            lines.append([
                timestamp,
                sourceText,
                projectValue,
                modelText,
                scopeText,
                inputTokens,
                inputReported,
                cachedTokens,
                outputTokens,
                reasoningTokens,
                totalTokens,
                estimatedCost,
                currencyText,
                statusText
            ].joined(separator: ","))
        }

        return lines.joined(separator: "\n") + "\n"
    }

    static func exportSpeedCSV(
        store: HistoryStore,
        query: SpeedHistoryQuery,
        options: HistoryExportOptions = .init()
    ) -> String {
        _ = options
        let samples = allSpeedSamplesDescending(store: store, query: query)
        var lines: [String] = []
        lines.reserveCapacity(samples.count + 1)
        lines.append(speedCSVHeader)

        for sample in samples {
            let timestamp = formatISO8601UTC(sample.completedAt)
            let sourceText = csvEscapeText(sample.source.rawValue)
            let modelText = csvEscapeText(sample.model)
            let basisText = csvEscapeText(sample.basis.rawValue)
            let basisGroupText = csvEscapeText(sample.basis.group.rawValue)
            let speedText = formatCSVDouble(sample.speed, decimals: 4)
            let outputText = "\(sample.output)"
            let durationText = formatCSVDouble(sample.duration, decimals: 4)
            let ttftText: String
            if let ttft = sample.firstToken, ttft.isFinite, ttft >= 0 {
                ttftText = formatCSVDouble(ttft, decimals: 4)
            } else {
                ttftText = ""
            }
            let sampleIDText = csvEscapeText(sample.sampleID)

            lines.append([
                timestamp,
                sourceText,
                modelText,
                basisText,
                basisGroupText,
                speedText,
                outputText,
                durationText,
                ttftText,
                sampleIDText
            ].joined(separator: ","))
        }

        return lines.joined(separator: "\n") + "\n"
    }

    /// Applies CSV Formula Injection protection (`=`, `+`, `-`, `@`, `\t`, `\r` prefixed
    /// with `'`) followed by RFC 4180 quoting.
    static func csvEscapeText(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        var sanitized = raw
        if let first = sanitized.unicodeScalars.first, formulaTriggerScalars.contains(first) {
            sanitized = "'" + sanitized
        }
        let needsQuotes = sanitized.unicodeScalars.contains { scalar in
            scalar == "," || scalar == "\"" || scalar == "\n" || scalar == "\r"
        }
        guard needsQuotes else { return sanitized }
        let escaped = sanitized.replacingOccurrences(of: "\"", with: "\"\"")
        return "\"\(escaped)\""
    }

    // MARK: - JSON Export

    static func exportUsageJSON(
        store: HistoryStore,
        query: UsageQuery,
        range: ExportDateRange,
        pricing: PricingCatalog,
        options: HistoryExportOptions = .init(),
        includeRecords: Bool = true
    ) throws -> Data {
        let context = resolvedPricingContext(pricing: pricing, currencyOverride: options.currency)
        let usageData = loadUsageAnalytics(
            store: store,
            query: query,
            pricing: pricing,
            context: context,
            options: options
        )
        let records: [UsageRecordPayload]? = includeRecords
            ? allUsageBucketsDescending(store: store, query: query).map { bucket in
                makeUsageRecordPayload(
                    bucket: bucket,
                    pricing: pricing,
                    context: context,
                    redactProjectPaths: options.redactProjectPaths
                )
            }
            : nil

        let payload = UsageExportPayload(
            schemaVersion: schemaVersion,
            kind: "usage",
            exportedAt: formatISO8601UTC(options.now),
            range: range.cliName,
            filters: makeUsageFiltersPayload(query: query, redactProjectPaths: options.redactProjectPaths),
            pricing: makePricingMetadataPayload(pricing: pricing, context: context),
            summary: usageData.summary,
            bySource: usageData.bySource,
            byProject: usageData.byProject,
            byDay: usageData.byDay,
            records: records
        )
        return try encodeJSON(payload)
    }

    static func exportSpeedJSON(
        store: HistoryStore,
        query: SpeedHistoryQuery,
        range: ExportDateRange,
        options: HistoryExportOptions = .init(),
        includeSamples: Bool = true
    ) throws -> Data {
        let speedData = loadSpeedAnalytics(store: store, query: query, options: options)
        let samples: [SpeedSamplePayload]? = includeSamples
            ? allSpeedSamplesDescending(store: store, query: query).map(makeSpeedSamplePayload)
            : nil

        let payload = SpeedExportPayload(
            schemaVersion: schemaVersion,
            kind: "speed",
            exportedAt: formatISO8601UTC(options.now),
            range: range.cliName,
            filters: makeSpeedFiltersPayload(query: query, redactProjectPaths: options.redactProjectPaths),
            summary: speedData.summary,
            byDay: speedData.byDay,
            comparison: speedData.comparison,
            samples: samples
        )
        return try encodeJSON(payload)
    }

    static func exportSummaryJSON(
        store: HistoryStore,
        usageQuery: UsageQuery,
        speedQuery: SpeedHistoryQuery,
        range: ExportDateRange,
        pricing: PricingCatalog,
        options: HistoryExportOptions = .init()
    ) throws -> Data {
        let context = resolvedPricingContext(pricing: pricing, currencyOverride: options.currency)
        let usageData = loadUsageAnalytics(
            store: store,
            query: usageQuery,
            pricing: pricing,
            context: context,
            options: options
        )
        let speedData = loadSpeedAnalytics(store: store, query: speedQuery, options: options)

        let payload = SummaryExportPayload(
            schemaVersion: schemaVersion,
            kind: "summary",
            exportedAt: formatISO8601UTC(options.now),
            range: range.cliName,
            filters: makeSummaryFiltersPayload(
                usageQuery: usageQuery,
                speedQuery: speedQuery,
                redactProjectPaths: options.redactProjectPaths
            ),
            pricing: makePricingMetadataPayload(pricing: pricing, context: context),
            summary: CombinedSummaryPayload(usage: usageData.summary, speed: speedData.summary),
            bySource: usageData.bySource,
            byProject: usageData.byProject,
            byDay: usageData.byDay,
            speedByDay: speedData.byDay,
            comparison: speedData.comparison
        )
        return try encodeJSON(payload)
    }

    // MARK: - Markdown Reports

    static func exportUsageMarkdown(
        store: HistoryStore,
        query: UsageQuery,
        range: ExportDateRange,
        pricing: PricingCatalog,
        options: HistoryExportOptions = .init()
    ) -> String {
        let context = resolvedPricingContext(pricing: pricing, currencyOverride: options.currency)
        let summary = store.usageSummary(query: query)
        let costSummary = pricing.summarize(costGroups: store.usageCostGroups(query: query, groupBy: .none))
        let bySource = store.usageBySource(query: query)
        let costBySource = pricing.summarizeByGroup(costGroups: store.usageCostGroups(query: query, groupBy: .source))
        let byProject = store.usageByProject(query: query)
        let costByProject = pricing.summarizeByGroup(costGroups: store.usageCostGroups(query: query, groupBy: .project))

        var lines: [String] = []
        lines.append("# TokSpeed Token Usage — \(range.reportTitle)")
        lines.append("")
        lines.append(markdownMetaLine(
            range: range,
            options: options,
            sources: query.sources,
            model: query.model,
            projectFilter: query.projectFilter,
            basis: nil
        ))
        lines.append("")
        lines.append(contentsOf: markdownUsageSection(
            summary: summary,
            costSummary: costSummary,
            bySource: bySource,
            costBySource: costBySource,
            byProject: byProject,
            costByProject: costByProject,
            context: context,
            redactProjectPaths: options.redactProjectPaths
        ))
        lines.append("")
        lines.append(contentsOf: markdownUsageFootnotes(
            pricing: pricing,
            context: context,
            redactProjectPaths: options.redactProjectPaths
        ))
        return lines.joined(separator: "\n") + "\n"
    }

    static func exportSpeedMarkdown(
        store: HistoryStore,
        query: SpeedHistoryQuery,
        range: ExportDateRange,
        options: HistoryExportOptions = .init()
    ) -> String {
        let summary = store.speedSummary(query: query)
        let comparison = store.speedComparison(
            query: query,
            sort: SpeedComparisonSort(column: .median, direction: .descending),
            minSamples: 1
        )

        var lines: [String] = []
        lines.append("# TokSpeed Token Speed — \(range.reportTitle)")
        lines.append("")
        lines.append(markdownMetaLine(
            range: range,
            options: options,
            sources: query.sources,
            model: query.model,
            projectFilter: nil,
            basis: query.basis
        ))
        lines.append("")
        lines.append(contentsOf: markdownSpeedSection(summary: summary, comparison: comparison))
        lines.append("")
        lines.append(contentsOf: markdownSpeedFootnotes())
        return lines.joined(separator: "\n") + "\n"
    }

    static func exportSummaryMarkdown(
        store: HistoryStore,
        usageQuery: UsageQuery,
        speedQuery: SpeedHistoryQuery,
        range: ExportDateRange,
        pricing: PricingCatalog,
        options: HistoryExportOptions = .init()
    ) -> String {
        let context = resolvedPricingContext(pricing: pricing, currencyOverride: options.currency)
        let usageSummary = store.usageSummary(query: usageQuery)
        let costSummary = pricing.summarize(costGroups: store.usageCostGroups(query: usageQuery, groupBy: .none))
        let bySource = store.usageBySource(query: usageQuery)
        let costBySource = pricing.summarizeByGroup(costGroups: store.usageCostGroups(query: usageQuery, groupBy: .source))
        let byProject = store.usageByProject(query: usageQuery)
        let costByProject = pricing.summarizeByGroup(costGroups: store.usageCostGroups(query: usageQuery, groupBy: .project))

        let speedSummary = store.speedSummary(query: speedQuery)
        let comparison = store.speedComparison(
            query: speedQuery,
            sort: SpeedComparisonSort(column: .median, direction: .descending),
            minSamples: 1
        )

        var lines: [String] = []
        lines.append("# TokSpeed Summary — \(range.reportTitle)")
        lines.append("")
        lines.append(markdownMetaLine(
            range: range,
            options: options,
            sources: usageQuery.sources ?? speedQuery.sources,
            model: usageQuery.model ?? speedQuery.model,
            projectFilter: usageQuery.projectFilter,
            basis: speedQuery.basis
        ))
        lines.append("")
        lines.append(contentsOf: markdownUsageSection(
            summary: usageSummary,
            costSummary: costSummary,
            bySource: bySource,
            costBySource: costBySource,
            byProject: byProject,
            costByProject: costByProject,
            context: context,
            redactProjectPaths: options.redactProjectPaths
        ))
        lines.append("")
        lines.append(contentsOf: markdownSpeedSection(summary: speedSummary, comparison: comparison))
        lines.append("")
        lines.append(contentsOf: markdownUsageFootnotes(
            pricing: pricing,
            context: context,
            redactProjectPaths: options.redactProjectPaths
        ))
        lines.append(contentsOf: markdownSpeedFootnotes())
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: - Plain Text Summaries (Shared by CLI non-JSON mode)

    static func renderUsageText(
        store: HistoryStore,
        query: UsageQuery,
        range: ExportDateRange,
        pricing: PricingCatalog,
        options: HistoryExportOptions = .init()
    ) -> String {
        let context = resolvedPricingContext(pricing: pricing, currencyOverride: options.currency)
        let summary = store.usageSummary(query: query)
        let costSummary = pricing.summarize(costGroups: store.usageCostGroups(query: query, groupBy: .none))
        let bySource = store.usageBySource(query: query)
        let costBySource = pricing.summarizeByGroup(costGroups: store.usageCostGroups(query: query, groupBy: .source))
        let byProject = store.usageByProject(query: query)
        let costByProject = pricing.summarizeByGroup(costGroups: store.usageCostGroups(query: query, groupBy: .project))

        var lines: [String] = []
        lines.append("TokSpeed Usage (\(range.cliName))")
        if let filterLine = plainFilterSummary(
            sources: query.sources,
            model: query.model,
            projectFilter: query.projectFilter,
            redactProjectPaths: options.redactProjectPaths
        ) {
            lines.append("Filters:     \(filterLine)")
        }
        guard summary.count > 0 else {
            lines.append("No usage records found.")
            return lines.joined(separator: "\n")
        }

        lines.append(contentsOf: plainUsageKPILines(summary: summary, costSummary: costSummary, context: context))

        if !bySource.isEmpty {
            lines.append("")
            lines.append("By Tool:")
            for row in bySource {
                let cost = costBySource[row.source.rawValue] ?? .empty
                let cacheText = row.cacheHitRate.map { formatPercent($0) } ?? "—"
                let costText = formatCompactCostLabel(cost: cost, context: context)
                let name = padRight(row.source.rawValue, width: 13)
                lines.append("  \(name) \(padLeft("\(row.count) calls", width: 10))  \(padLeft(formatCompactTokens(row.total) + " total", width: 13))  cache \(padLeft(cacheText, width: 5))  \(costText)")
            }
        }

        if !byProject.isEmpty {
            lines.append("")
            lines.append("Top Projects:")
            let labels = projectDisplayMap(for: byProject, redactProjectPaths: options.redactProjectPaths)
            for row in byProject.prefix(10) {
                let displayName = formattedProjectLabel(row.project, displayMap: labels, redactProjectPaths: options.redactProjectPaths)
                let cost = costByProject[row.project ?? ""] ?? .empty
                let costText = formatCompactCostLabel(cost: cost, context: context)
                lines.append("  \(displayName)  (\(row.count) calls, \(formatCompactTokens(row.total)) total, \(costText))")
            }
            if byProject.count > 10 {
                lines.append("  ... showing top 10 of \(byProject.count) projects")
            }
        }

        lines.append("")
        lines.append("Note: Cost is an API-equivalent estimate (offline catalog \(PricingCatalog.builtinCatalogVersion), \(context.currency.rawValue)); unpriced/local/free calls are excluded, not $0.")
        return lines.joined(separator: "\n")
    }

    static func renderSpeedText(
        store: HistoryStore,
        query: SpeedHistoryQuery,
        range: ExportDateRange,
        options: HistoryExportOptions = .init()
    ) -> String {
        let summary = store.speedSummary(query: query)
        let comparison = store.speedComparison(
            query: query,
            sort: SpeedComparisonSort(column: .median, direction: .descending),
            minSamples: 1
        )

        var lines: [String] = []
        lines.append("TokSpeed Speed (\(range.cliName))")
        if let filterLine = plainFilterSummary(
            sources: query.sources,
            model: query.model,
            projectFilter: nil,
            redactProjectPaths: options.redactProjectPaths
        ) {
            lines.append("Filters:     \(filterLine)")
        }
        guard summary.count > 0 else {
            lines.append("No speed samples found.")
            return lines.joined(separator: "\n")
        }

        lines.append("Samples:     \(formatInt(Int64(summary.count)))")
        lines.append("")
        lines.append("By Basis (strictly separated; never blended across bases):")
        for group in SpeedBasisGroup.allCases {
            guard let stats = summary.byBasisGroup[group], stats.count > 0 else { continue }
            let ttft = stats.medianFirstToken.map { formatSecs($0) } ?? "—"
            let label = padRight(basisGroupTitle(group), width: 12)
            lines.append("  \(label) \(padLeft("\(stats.count) samples", width: 11))  median \(padLeft(formatTPS(stats.median), width: 5)) tok/s  p90 \(padLeft(formatTPS(stats.p90), width: 5)) tok/s  mean \(padLeft(formatTPS(stats.mean), width: 5)) tok/s  ttft \(ttft)")
        }

        if !comparison.isEmpty {
            lines.append("")
            lines.append("Top Models (same-basis comparison):")
            for row in comparison.prefix(10) {
                let ttft = row.medianFirstToken.map { formatSecs($0) } ?? "—"
                lines.append("  \(padRight(row.source.rawValue, width: 12)) \(row.model) [\(basisGroupTitle(row.basisGroup))]  \(row.count) samples  median \(formatTPS(row.median)) tok/s  p90 \(formatTPS(row.p90)) tok/s  ttft \(ttft)")
            }
            if comparison.count > 10 {
                lines.append("  ... showing top 10 of \(comparison.count) model/basis groups")
            }
        }

        lines.append("")
        lines.append("Note: Speed metrics are grouped strictly by measurement basis (Streaming / End to end / Whole turn); missing TTFT is shown as —.")
        return lines.joined(separator: "\n")
    }

    static func renderSummaryText(
        store: HistoryStore,
        usageQuery: UsageQuery,
        speedQuery: SpeedHistoryQuery,
        range: ExportDateRange,
        pricing: PricingCatalog,
        options: HistoryExportOptions = .init()
    ) -> String {
        let context = resolvedPricingContext(pricing: pricing, currencyOverride: options.currency)
        let usageSummary = store.usageSummary(query: usageQuery)
        let costSummary = pricing.summarize(costGroups: store.usageCostGroups(query: usageQuery, groupBy: .none))
        let bySource = store.usageBySource(query: usageQuery)
        let costBySource = pricing.summarizeByGroup(costGroups: store.usageCostGroups(query: usageQuery, groupBy: .source))
        let byProject = store.usageByProject(query: usageQuery)
        let costByProject = pricing.summarizeByGroup(costGroups: store.usageCostGroups(query: usageQuery, groupBy: .project))

        let speedSummary = store.speedSummary(query: speedQuery)
        let comparison = store.speedComparison(
            query: speedQuery,
            sort: SpeedComparisonSort(column: .median, direction: .descending),
            minSamples: 1
        )

        var lines: [String] = []
        lines.append("TokSpeed Summary (\(range.cliName))")
        if let filterLine = plainFilterSummary(
            sources: usageQuery.sources ?? speedQuery.sources,
            model: usageQuery.model ?? speedQuery.model,
            projectFilter: usageQuery.projectFilter,
            redactProjectPaths: options.redactProjectPaths
        ) {
            lines.append("Filters:     \(filterLine)")
        }

        lines.append("")
        lines.append("Usage:")
        if usageSummary.count > 0 {
            lines.append(contentsOf: plainUsageKPILines(summary: usageSummary, costSummary: costSummary, context: context).map { "  " + $0 })
        } else {
            lines.append("  No usage records found.")
        }

        lines.append("")
        lines.append("Speed (by measurement basis):")
        if speedSummary.count > 0 {
            lines.append("  Samples:     \(formatInt(Int64(speedSummary.count)))")
            for group in SpeedBasisGroup.allCases {
                guard let stats = speedSummary.byBasisGroup[group], stats.count > 0 else { continue }
                let ttft = stats.medianFirstToken.map { formatSecs($0) } ?? "—"
                let label = padRight(basisGroupTitle(group), width: 12)
                lines.append("  \(label) \(padLeft("\(stats.count) samples", width: 11))  median \(padLeft(formatTPS(stats.median), width: 5)) tok/s  p90 \(padLeft(formatTPS(stats.p90), width: 5)) tok/s  ttft \(ttft)")
            }
        } else {
            lines.append("  No speed samples found.")
        }

        if !bySource.isEmpty {
            lines.append("")
            lines.append("By Tool:")
            for row in bySource {
                let cost = costBySource[row.source.rawValue] ?? .empty
                let cacheText = row.cacheHitRate.map { formatPercent($0) } ?? "—"
                let costText = formatCompactCostLabel(cost: cost, context: context)
                lines.append("  \(padRight(row.source.rawValue, width: 13)) \(padLeft("\(row.count) calls", width: 10))  \(padLeft(formatCompactTokens(row.total) + " total", width: 13))  cache \(padLeft(cacheText, width: 5))  \(costText)")
            }
        }

        if !byProject.isEmpty {
            lines.append("")
            lines.append("Top Projects:")
            let labels = projectDisplayMap(for: byProject, redactProjectPaths: options.redactProjectPaths)
            for row in byProject.prefix(10) {
                let displayName = formattedProjectLabel(row.project, displayMap: labels, redactProjectPaths: options.redactProjectPaths)
                let cost = costByProject[row.project ?? ""] ?? .empty
                let costText = formatCompactCostLabel(cost: cost, context: context)
                lines.append("  \(displayName)  (\(row.count) calls, \(formatCompactTokens(row.total)) total, \(costText))")
            }
        }

        if !comparison.isEmpty {
            lines.append("")
            lines.append("Top Speed Comparison (same-basis):")
            for row in comparison.prefix(10) {
                let ttft = row.medianFirstToken.map { formatSecs($0) } ?? "—"
                lines.append("  \(padRight(row.source.rawValue, width: 12)) \(row.model) [\(basisGroupTitle(row.basisGroup))]  \(row.count) samples  median \(formatTPS(row.median)) tok/s  p90 \(formatTPS(row.p90)) tok/s  ttft \(ttft)")
            }
        }

        lines.append("")
        lines.append("Note: Cost is an API-equivalent estimate (offline catalog \(PricingCatalog.builtinCatalogVersion), \(context.currency.rawValue)); unpriced/local/free calls are excluded, not $0. Speed metrics are never blended across incompatible bases.")
        if case .project = usageQuery.projectFilter {
            lines.append("Note: Project filter applies to usage metrics only; speed samples do not record project paths.")
        } else if case .unclassified = usageQuery.projectFilter {
            lines.append("Note: Project filter applies to usage metrics only; speed samples do not record project paths.")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Full-Dataset Queries (No 200-Row Pagination Truncation)

    private static func allUsageBucketsDescending(store: HistoryStore, query: UsageQuery) -> [UsageBucket] {
        store.usageBuckets(query: query).sorted { lhs, rhs in
            if lhs.start != rhs.start { return lhs.start > rhs.start }
            if lhs.source.rawValue != rhs.source.rawValue { return lhs.source.rawValue < rhs.source.rawValue }
            if lhs.scope != rhs.scope { return lhs.scope < rhs.scope }
            if lhs.model != rhs.model { return lhs.model < rhs.model }
            return lhs.kind.rawValue < rhs.kind.rawValue
        }
    }

    private static func allSpeedSamplesDescending(store: HistoryStore, query: SpeedHistoryQuery) -> [SpeedHistorySample] {
        store.speedSamples(query: query).sorted { lhs, rhs in
            if lhs.completedAt != rhs.completedAt { return lhs.completedAt > rhs.completedAt }
            if lhs.source.rawValue != rhs.source.rawValue { return lhs.source.rawValue < rhs.source.rawValue }
            return lhs.sampleID < rhs.sampleID
        }
    }

    // MARK: - Pricing Context & Shared Analytics Loaders

    private struct ResolvedPricingContext {
        let currency: CurrencyCode
        let exchangeRate: Double
        let formatterCatalog: PricingCatalog

        func convertUSD(_ usd: Double?) -> Double? {
            guard let usd, usd.isFinite, usd >= 0 else { return nil }
            let converted = usd * exchangeRate
            return (converted.isFinite && converted >= 0) ? converted : nil
        }

        func formatUSD(_ usd: Double) -> String {
            formatterCatalog.formatUSD(usd, locale: HistoryExporter.displayLocale)
        }
    }

    private static func resolvedPricingContext(
        pricing: PricingCatalog,
        currencyOverride: CurrencyCode?
    ) -> ResolvedPricingContext {
        let target = currencyOverride ?? pricing.currency
        if target == pricing.currency {
            return ResolvedPricingContext(
                currency: target,
                exchangeRate: pricing.exchangeRate,
                formatterCatalog: pricing
            )
        }
        let rate: Double
        switch target {
        case .usd: rate = 1.0
        case .cny: rate = PricingCatalog.defaultCNYRate
        }
        let formatter = PricingCatalog(
            config: PricingConfigFile(
                currency: target,
                rates: target == .cny ? ["CNY": rate] : [:]
            )
        )
        return ResolvedPricingContext(currency: target, exchangeRate: rate, formatterCatalog: formatter)
    }

    private static func loadUsageAnalytics(
        store: HistoryStore,
        query: UsageQuery,
        pricing: PricingCatalog,
        context: ResolvedPricingContext,
        options: HistoryExportOptions
    ) -> (
        summary: UsageSummaryPayload,
        bySource: [UsageSourcePayload],
        byProject: [UsageProjectPayload],
        byDay: [UsageDayPayload]
    ) {
        let summary = store.usageSummary(query: query)
        let overallCost = pricing.summarize(costGroups: store.usageCostGroups(query: query, groupBy: .none))
        let bySourceRows = store.usageBySource(query: query)
        let costBySource = pricing.summarizeByGroup(costGroups: store.usageCostGroups(query: query, groupBy: .source))
        let byProjectRows = store.usageByProject(query: query)
        let costByProject = pricing.summarizeByGroup(costGroups: store.usageCostGroups(query: query, groupBy: .project))
        let byDayRows = store.usageDaily(query: query, calendar: options.calendar)
        let costByDay = pricing.summarizeByGroup(costGroups: store.usageCostGroups(query: query, groupBy: .day))

        let projectLabels = projectDisplayMap(for: byProjectRows, redactProjectPaths: options.redactProjectPaths)

        let summaryPayload = UsageSummaryPayload(
            count: summary.count,
            inputTokens: summary.input,
            inputReportedCount: summary.inputReportedCount,
            cachedInputTokens: summary.cachedInput,
            cachedReportedCount: summary.cachedReportedCount,
            outputTokens: summary.output,
            reasoningTokens: summary.reasoning,
            totalTokens: summary.total,
            cacheHitRate: finiteOptional(summary.cacheHitRate),
            reasoningRate: finiteOptional(summary.reasoningRate),
            costEstimate: makeCostEstimatePayload(summary: overallCost, context: context)
        )

        let sourcePayloads = bySourceRows.map { row in
            UsageSourcePayload(
                source: row.source.rawValue,
                label: sourceTitle(row.source),
                count: row.count,
                inputTokens: row.input,
                cachedInputTokens: row.cachedInput,
                outputTokens: row.output,
                reasoningTokens: row.reasoning,
                totalTokens: row.total,
                cacheHitRate: finiteOptional(row.cacheHitRate),
                costEstimate: makeCostEstimatePayload(
                    summary: costBySource[row.source.rawValue] ?? .empty,
                    context: context
                )
            )
        }

        let projectPayloads = byProjectRows.map { row in
            let projectedName: String? = row.project.map { raw in
                if options.redactProjectPaths {
                    return projectLabels[raw] ?? ProjectPathNormalizer.redactedName(raw) ?? raw
                }
                return raw
            }
            return UsageProjectPayload(
                project: projectedName,
                unclassified: row.project == nil,
                count: row.count,
                inputTokens: row.input,
                cachedInputTokens: row.cachedInput,
                outputTokens: row.output,
                reasoningTokens: row.reasoning,
                totalTokens: row.total,
                cacheHitRate: finiteOptional(row.cacheHitRate),
                costEstimate: makeCostEstimatePayload(
                    summary: costByProject[row.project ?? ""] ?? .empty,
                    context: context
                )
            )
        }

        let dayPayloads = byDayRows.map { row in
            UsageDayPayload(
                day: row.dayKey,
                count: row.count,
                inputTokens: row.input,
                cachedInputTokens: row.cachedInput,
                outputTokens: row.output,
                reasoningTokens: row.reasoning,
                totalTokens: row.total,
                costEstimate: makeCostEstimatePayload(
                    summary: costByDay[row.dayKey] ?? .empty,
                    context: context
                )
            )
        }

        return (summaryPayload, sourcePayloads, projectPayloads, dayPayloads)
    }

    private static func loadSpeedAnalytics(
        store: HistoryStore,
        query: SpeedHistoryQuery,
        options: HistoryExportOptions
    ) -> (
        summary: SpeedSummaryPayload,
        byDay: [SpeedDayPayload],
        comparison: [SpeedComparisonPayload]
    ) {
        let summary = store.speedSummary(query: query)
        let daily = store.speedDaily(query: query, calendar: options.calendar)
        let comparison = store.speedComparison(
            query: query,
            sort: SpeedComparisonSort(column: .median, direction: .descending),
            minSamples: 1
        )

        var byBasis: [String: Int] = [:]
        for (basis, count) in summary.byBasis {
            byBasis[basis.rawValue] = count
        }

        var byBasisGroup: [String: SpeedBasisGroupPayload] = [:]
        for group in SpeedBasisGroup.allCases {
            guard let stats = summary.byBasisGroup[group], stats.count > 0 else { continue }
            byBasisGroup[group.rawValue] = SpeedBasisGroupPayload(
                group: group.rawValue,
                label: basisGroupTitle(group),
                count: stats.count,
                meanTps: stats.mean,
                medianTps: stats.median,
                p90Tps: stats.p90,
                medianFirstTokenSeconds: validOptionalDuration(stats.medianFirstToken),
                firstTokenCount: stats.firstTokenCount
            )
        }

        let summaryPayload = SpeedSummaryPayload(
            count: summary.count,
            mixedBases: byBasisGroup.count > 1,
            byBasis: byBasis,
            byBasisGroup: byBasisGroup,
            note: "Speed metrics are grouped strictly by measurement basis (Streaming, End to end, Whole turn) and never blended across incompatible bases."
        )

        let dayPayloads = daily.map { point in
            SpeedDayPayload(
                day: point.dayKey,
                basisGroup: point.basisGroup.rawValue,
                basisLabel: basisGroupTitle(point.basisGroup),
                count: point.count,
                meanTps: point.mean,
                medianTps: point.median,
                p90Tps: point.p90
            )
        }

        let comparisonPayloads = comparison.map { row in
            SpeedComparisonPayload(
                source: row.source.rawValue,
                label: sourceTitle(row.source),
                model: row.model,
                basisGroup: row.basisGroup.rawValue,
                basisLabel: basisGroupTitle(row.basisGroup),
                count: row.count,
                meanTps: row.mean,
                medianTps: row.median,
                p90Tps: row.p90,
                medianFirstTokenSeconds: validOptionalDuration(row.medianFirstToken),
                firstTokenCount: row.firstTokenCount
            )
        }

        return (summaryPayload, dayPayloads, comparisonPayloads)
    }

    // MARK: - Markdown Section Builders

    private static func markdownMetaLine(
        range: ExportDateRange,
        options: HistoryExportOptions,
        sources: Set<SourceMode>?,
        model: String?,
        projectFilter: UsageProjectFilter?,
        basis: Set<SpeedHistorySample.Basis>?
    ) -> String {
        var parts: [String] = [
            "Generated: `\(formatISO8601UTC(options.now))`",
            "Range: `\(range.cliName)`"
        ]
        if let sources, !sources.isEmpty {
            let list = sources.map(\.rawValue).sorted().joined(separator: ", ")
            parts.append("Tools: `\(list)`")
        }
        if let model, !model.isEmpty {
            parts.append("Model: `\(model)`")
        }
        if let projectFilter {
            switch projectFilter {
            case .all:
                break
            case .unclassified:
                parts.append("Project: `unclassified`")
            case .project(let path):
                let safe = options.redactProjectPaths ? (ProjectPathNormalizer.redactedName(path) ?? path) : path
                parts.append("Project: `\(safe)`")
            }
        }
        if let basis, !basis.isEmpty {
            let list = basis.map(\.rawValue).sorted().joined(separator: ", ")
            parts.append("Basis: `\(list)`")
        }
        return parts.joined(separator: " · ")
    }

    private static func markdownUsageSection(
        summary: UsageSummary,
        costSummary: CostEstimateSummary,
        bySource: [UsageSourceSummary],
        costBySource: [String: CostEstimateSummary],
        byProject: [UsageProjectSummary],
        costByProject: [String: CostEstimateSummary],
        context: ResolvedPricingContext,
        redactProjectPaths: Bool
    ) -> [String] {
        var lines: [String] = []
        lines.append("## Usage Overview")
        lines.append("")
        lines.append("| Metric | Value |")
        lines.append("| --- | --- |")
        lines.append("| Calls | \(formatInt(Int64(summary.count))) |")
        lines.append("| Total tokens | \(summary.count > 0 ? "\(formatCompactTokens(summary.total)) (\(formatInt(summary.total)))" : "—") |")
        lines.append("| Input tokens | \(summary.input.map { formatInt($0) } ?? "—") |")
        lines.append("| Cached input tokens | \(summary.cachedInput.map { formatInt($0) } ?? "—") |")
        lines.append("| Output tokens | \(summary.count > 0 ? formatInt(summary.output) : "—") |")
        lines.append("| Reasoning tokens | \(summary.reasoning > 0 ? formatInt(summary.reasoning) : "—") |")
        lines.append("| Cache hit rate | \(summary.cacheHitRate.map { formatPercent($0) } ?? "—") |")
        lines.append("| Reasoning share | \(summary.reasoningRate.map { formatPercent($0) } ?? "—") |")
        lines.append("| Estimated cost (API-equivalent estimate, \(context.currency.rawValue)) | \(markdownCell(formatDetailedCostLabel(cost: costSummary, count: summary.count, context: context))) |")
        lines.append("| Unpriced calls / share | \(summary.count > 0 ? "\(costSummary.unpricedCount) / \(costSummary.totalCount) calls (\(formatPercent(costSummary.unpricedShare)))" : "—") |")

        lines.append("")
        lines.append("### Usage by Tool")
        lines.append("")
        if bySource.isEmpty {
            lines.append("_No usage records found in this range._")
        } else {
            lines.append("| Tool | Calls | Input | Cached | Output | Total | Cache Hit | Est. Cost (API-eq) |")
            lines.append("| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |")
            for row in bySource {
                let cost = costBySource[row.source.rawValue] ?? .empty
                let inputText = row.input.map { formatInt($0) } ?? "—"
                let cachedText = row.cachedInput.map { formatInt($0) } ?? "—"
                let cacheHitText = row.cacheHitRate.map { formatPercent($0) } ?? "—"
                let costText = formatTableCostLabel(cost: cost, context: context)
                lines.append("| \(markdownCell(sourceTitle(row.source))) | \(formatInt(Int64(row.count))) | \(inputText) | \(cachedText) | \(formatInt(row.output)) | \(formatInt(row.total)) | \(cacheHitText) | \(markdownCell(costText)) |")
            }
        }

        lines.append("")
        lines.append("### Top Projects (Top 10)")
        lines.append("")
        if byProject.isEmpty {
            lines.append("_No usage records found in this range._")
        } else {
            let displayMap = projectDisplayMap(for: byProject, redactProjectPaths: redactProjectPaths)
            lines.append("| Project | Calls | Total Tokens | Cache Hit | Est. Cost (API-eq) |")
            lines.append("| --- | ---: | ---: | ---: | ---: |")
            for row in byProject.prefix(10) {
                let label = formattedProjectLabel(row.project, displayMap: displayMap, redactProjectPaths: redactProjectPaths)
                let cacheHitText = row.cacheHitRate.map { formatPercent($0) } ?? "—"
                let cost = costByProject[row.project ?? ""] ?? .empty
                let costText = formatTableCostLabel(cost: cost, context: context)
                lines.append("| \(markdownCell(label)) | \(formatInt(Int64(row.count))) | \(formatInt(row.total)) | \(cacheHitText) | \(markdownCell(costText)) |")
            }
            if byProject.count > 10 {
                lines.append("")
                lines.append("_Showing top 10 of \(byProject.count) projects._")
            }
        }

        return lines
    }

    private static func markdownSpeedSection(
        summary: SpeedHistorySummary,
        comparison: [SpeedComparisonRow]
    ) -> [String] {
        var lines: [String] = []
        lines.append("## Speed Overview (By Measurement Basis)")
        lines.append("")
        let activeGroups = SpeedBasisGroup.allCases.compactMap { summary.byBasisGroup[$0] }.filter { $0.count > 0 }
        if activeGroups.isEmpty {
            lines.append("_No speed samples recorded in this range._")
        } else {
            lines.append("| Basis | Samples | Mean (tok/s) | Median (tok/s) | P90 (tok/s) | Median TTFT |")
            lines.append("| --- | ---: | ---: | ---: | ---: | ---: |")
            for stats in activeGroups {
                let ttft = stats.medianFirstToken.map { formatSecs($0) } ?? "—"
                lines.append("| \(markdownCell(basisGroupTitle(stats.group))) | \(formatInt(Int64(stats.count))) | \(formatTPS(stats.mean)) | \(formatTPS(stats.median)) | \(formatTPS(stats.p90)) | \(ttft) |")
            }
        }

        lines.append("")
        lines.append("### Model × Tool Speed Comparison (Top 10, Same-Basis)")
        lines.append("")
        if comparison.isEmpty {
            lines.append("_No speed comparison rows available in this range._")
        } else {
            lines.append("| Tool | Model | Basis | Samples | Mean (tok/s) | Median (tok/s) | P90 (tok/s) | Median TTFT |")
            lines.append("| --- | --- | --- | ---: | ---: | ---: | ---: | ---: |")
            for row in comparison.prefix(10) {
                let ttft = row.medianFirstToken.map { formatSecs($0) } ?? "—"
                lines.append("| \(markdownCell(sourceTitle(row.source))) | \(markdownCell(row.model)) | \(markdownCell(basisGroupTitle(row.basisGroup))) | \(formatInt(Int64(row.count))) | \(formatTPS(row.mean)) | \(formatTPS(row.median)) | \(formatTPS(row.p90)) | \(ttft) |")
            }
            if comparison.count > 10 {
                lines.append("")
                lines.append("_Showing top 10 of \(comparison.count) model/tool/basis groups._")
            }
        }

        return lines
    }

    private static func markdownUsageFootnotes(
        pricing: PricingCatalog,
        context: ResolvedPricingContext,
        redactProjectPaths: Bool
    ) -> [String] {
        var notes: [String] = []
        let rateNote = context.currency == .usd
            ? "USD"
            : "\(context.currency.rawValue), rate \(formatCSVDouble(context.exchangeRate, decimals: 2))"
        notes.append("> **Methodology (Usage & Cost):** Estimated cost is an **API-equivalent estimate** derived from offline reference pricing (catalog `\(PricingCatalog.builtinCatalogVersion)`, \(rateNote)) rather than subscription billing or invoice totals. Unpriced models, local LM Studio weights, quantized models, and `:free` routes are shown as `Unpriced` (excluded from totals, never counted as `$0`). Missing input or cache metrics are shown as `—` (never `0`).")
        if redactProjectPaths {
            notes.append("> **Privacy:** Project paths are redacted to repository short labels.")
        }
        if let err = pricing.configLoadError, !err.isEmpty {
            notes.append("> **Pricing config notice:** \(markdownCell(err))")
        }
        return notes
    }

    private static func markdownSpeedFootnotes() -> [String] {
        [
            "> **Methodology (Speed):** Speed statistics are strictly separated by measurement basis (`Streaming`, `End to end`, `Whole turn`) and never blended across incompatible bases. Missing time-to-first-token (TTFT) values are shown as `—`."
        ]
    }

    // MARK: - Plain Text Helpers

    private static func plainUsageKPILines(
        summary: UsageSummary,
        costSummary: CostEstimateSummary,
        context: ResolvedPricingContext
    ) -> [String] {
        let inputText = summary.input.map { formatInt($0) } ?? "—"
        let cachedText = summary.cachedInput.map { formatInt($0) } ?? "—"
        let cacheRateText = summary.cacheHitRate.map { " (\(formatPercent($0)))" } ?? ""
        let reasoningText = summary.reasoning > 0 ? formatInt(summary.reasoning) : "—"
        let reasoningRateText = summary.reasoningRate.map { " (\(formatPercent($0)))" } ?? ""
        let costText = formatDetailedCostLabel(cost: costSummary, count: summary.count, context: context)
        return [
            "Calls:       \(formatInt(Int64(summary.count)))",
            "Total:       \(formatCompactTokens(summary.total)) tokens (\(formatInt(summary.total)))",
            "Input:       \(inputText)   Cached: \(cachedText)\(cacheRateText)",
            "Output:      \(formatInt(summary.output))   Reasoning: \(reasoningText)\(reasoningRateText)",
            "Est. Cost:   \(costText)"
        ]
    }

    private static func plainFilterSummary(
        sources: Set<SourceMode>?,
        model: String?,
        projectFilter: UsageProjectFilter?,
        redactProjectPaths: Bool
    ) -> String? {
        var parts: [String] = []
        if let sources, !sources.isEmpty {
            parts.append("source=" + sources.map(\.rawValue).sorted().joined(separator: ","))
        }
        if let model, !model.isEmpty {
            parts.append("model=" + model)
        }
        if let projectFilter {
            switch projectFilter {
            case .all: break
            case .unclassified: parts.append("project=unclassified")
            case .project(let path):
                let safe = redactProjectPaths ? (ProjectPathNormalizer.redactedName(path) ?? path) : path
                parts.append("project=" + safe)
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: "  ")
    }

    // MARK: - Formatting & Helpers

    private static func projectDisplayMap(
        for rows: [UsageProjectSummary],
        redactProjectPaths: Bool
    ) -> [String: String] {
        guard redactProjectPaths else { return [:] }
        return ProjectPathNormalizer.displayLabels(for: rows.compactMap(\.project))
    }

    private static func formattedProjectLabel(
        _ project: String?,
        displayMap: [String: String],
        redactProjectPaths: Bool
    ) -> String {
        guard let project else { return "Unclassified" }
        guard redactProjectPaths else { return project }
        return displayMap[project] ?? ProjectPathNormalizer.redactedName(project) ?? project
    }

    private static func formatDetailedCostLabel(
        cost: CostEstimateSummary,
        count: Int,
        context: ResolvedPricingContext
    ) -> String {
        guard count > 0 else { return "—" }
        guard let usd = cost.estimatedUSD else {
            return "Unpriced (API-equivalent estimate; \(cost.unpricedCount)/\(cost.totalCount) calls unpriced, \(formatPercent(cost.unpricedShare)))"
        }
        let formatted = context.formatUSD(usd)
        if cost.unpricedCount > 0 {
            return "\(formatted) (API-equivalent estimate; \(cost.unpricedCount)/\(cost.totalCount) calls unpriced, \(formatPercent(cost.unpricedShare)))"
        }
        return "\(formatted) (API-equivalent estimate; 0% unpriced)"
    }

    private static func formatTableCostLabel(
        cost: CostEstimateSummary,
        context: ResolvedPricingContext
    ) -> String {
        guard cost.totalCount > 0 else { return "—" }
        guard let usd = cost.estimatedUSD else { return "Unpriced" }
        let formatted = context.formatUSD(usd)
        if cost.unpricedCount > 0 {
            return "\(formatted) (\(formatPercent(cost.unpricedShare)) unpriced)"
        }
        return formatted
    }

    private static func formatCompactCostLabel(
        cost: CostEstimateSummary,
        context: ResolvedPricingContext
    ) -> String {
        guard cost.totalCount > 0 else { return "—" }
        guard let usd = cost.estimatedUSD else { return "Unpriced" }
        let formatted = context.formatUSD(usd)
        if cost.unpricedCount > 0 {
            return "\(formatted) (API-eq, \(formatPercent(cost.unpricedShare)) unpriced)"
        }
        return "\(formatted) (API-eq)"
    }

    private static func basisGroupTitle(_ group: SpeedBasisGroup) -> String {
        switch group {
        case .streaming: return "Streaming"
        case .endToEnd: return "End to end"
        case .wholeTurn: return "Whole turn"
        }
    }

    private static func sourceTitle(_ source: SourceMode) -> String {
        SourceRegistry.descriptor(for: source)?.label ?? source.rawValue
    }

    static func formatISO8601UTC(_ date: Date) -> String {
        isoLock.lock()
        defer { isoLock.unlock() }
        return isoFormatter.string(from: date)
    }

    private static func formatCSVDouble(_ value: Double, decimals: Int) -> String {
        String(format: "%.\(decimals)f", locale: posixLocale, value)
    }

    private static func formatInt(_ value: Int64) -> String {
        intFormatterLock.lock()
        defer { intFormatterLock.unlock() }
        return displayIntFormatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    private static func formatCompactTokens(_ value: Int64) -> String {
        Fmt.compact(value, locale: displayLocale)
    }

    private static func formatPercent(_ ratio: Double) -> String {
        Fmt.percent(ratio, locale: displayLocale)
    }

    private static func formatTPS(_ value: Double) -> String {
        String(format: value > 10 ? "%.0f" : "%.1f", locale: posixLocale, value)
    }

    private static func formatSecs(_ value: Double) -> String {
        String(format: "%.2fs", locale: posixLocale, value)
    }

    private static func markdownCell(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "|", with: "\\|")
    }

    private static func padRight(_ text: String, width: Int) -> String {
        if text.count >= width { return text }
        return text + String(repeating: " ", count: width - text.count)
    }

    private static func padLeft(_ text: String, width: Int) -> String {
        if text.count >= width { return text }
        return String(repeating: " ", count: width - text.count) + text
    }

    private static func finiteOptional(_ value: Double?) -> Double? {
        guard let value, value.isFinite else { return nil }
        return value
    }

    private static func validOptionalDuration(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value >= 0 else { return nil }
        return value
    }

    // MARK: - JSON Payloads (Explicit `null` for Optional Fields)

    private static func encodeJSON<T: Encodable>(_ payload: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(payload)
    }

    private static func makePricingMetadataPayload(
        pricing: PricingCatalog,
        context: ResolvedPricingContext
    ) -> PricingMetadataPayload {
        PricingMetadataPayload(
            basis: "api_equivalent_estimate",
            catalogVersion: PricingCatalog.builtinCatalogVersion,
            currency: context.currency.rawValue,
            exchangeRate: context.exchangeRate,
            customModelCount: pricing.customModelCount,
            configLoadError: pricing.configLoadError,
            note: "API-equivalent estimate based on offline reference pricing; excludes unpriced, local, and free calls."
        )
    }

    private static func makeCostEstimatePayload(
        summary: CostEstimateSummary,
        context: ResolvedPricingContext
    ) -> CostEstimatePayload {
        let estimatedUSD = finiteOptional(summary.estimatedUSD)
        let estimatedCost = context.convertUSD(estimatedUSD)
        let status: String
        if summary.totalCount == 0 {
            status = "empty"
        } else if summary.pricedCount == 0 {
            status = "unpriced"
        } else if summary.unpricedCount > 0 {
            status = "partial"
        } else {
            status = "priced"
        }
        return CostEstimatePayload(
            estimatedCost: estimatedCost,
            estimatedUSD: estimatedUSD,
            currency: context.currency.rawValue,
            pricedCount: summary.pricedCount,
            unpricedCount: summary.unpricedCount,
            pricedTokens: summary.pricedTokens,
            unpricedTokens: summary.unpricedTokens,
            unpricedShare: summary.unpricedShare,
            pricingStatus: status
        )
    }

    private static func makeUsageFiltersPayload(
        query: UsageQuery,
        redactProjectPaths: Bool
    ) -> UsageFiltersPayload {
        let projectFilterMode: String
        let projectValue: String?
        switch query.projectFilter {
        case .all:
            projectFilterMode = "all"
            projectValue = nil
        case .unclassified:
            projectFilterMode = "unclassified"
            projectValue = nil
        case .project(let path):
            projectFilterMode = "project"
            projectValue = redactProjectPaths ? (ProjectPathNormalizer.redactedName(path) ?? path) : path
        }
        return UsageFiltersPayload(
            sources: query.sources.map { $0.map(\.rawValue).sorted() },
            from: query.from.map(formatISO8601UTC),
            to: query.to.map(formatISO8601UTC),
            model: query.model,
            projectFilter: projectFilterMode,
            project: projectValue,
            redactProjectPaths: redactProjectPaths
        )
    }

    private static func makeSpeedFiltersPayload(
        query: SpeedHistoryQuery,
        redactProjectPaths: Bool
    ) -> SpeedFiltersPayload {
        SpeedFiltersPayload(
            sources: query.sources.map { $0.map(\.rawValue).sorted() },
            from: query.from.map(formatISO8601UTC),
            to: query.to.map(formatISO8601UTC),
            model: query.model,
            basis: query.basis.map { $0.map(\.rawValue).sorted() },
            redactProjectPaths: redactProjectPaths
        )
    }

    private static func makeSummaryFiltersPayload(
        usageQuery: UsageQuery,
        speedQuery: SpeedHistoryQuery,
        redactProjectPaths: Bool
    ) -> SummaryFiltersPayload {
        let usageFilters = makeUsageFiltersPayload(query: usageQuery, redactProjectPaths: redactProjectPaths)
        return SummaryFiltersPayload(
            sources: usageFilters.sources ?? speedQuery.sources.map { $0.map(\.rawValue).sorted() },
            from: usageFilters.from ?? speedQuery.from.map(formatISO8601UTC),
            to: usageFilters.to ?? speedQuery.to.map(formatISO8601UTC),
            model: usageFilters.model ?? speedQuery.model,
            projectFilter: usageFilters.projectFilter,
            project: usageFilters.project,
            basis: speedQuery.basis.map { $0.map(\.rawValue).sorted() },
            redactProjectPaths: redactProjectPaths
        )
    }

    private static func makeUsageRecordPayload(
        bucket: UsageBucket,
        pricing: PricingCatalog,
        context: ResolvedPricingContext,
        redactProjectPaths: Bool
    ) -> UsageRecordPayload {
        let usd = finiteOptional(pricing.estimateUSD(for: bucket))
        let cost = context.convertUSD(usd)
        let projected: String? = bucket.project.map { raw in
            redactProjectPaths ? (ProjectPathNormalizer.redactedName(raw) ?? raw) : raw
        }
        return UsageRecordPayload(
            timestamp: formatISO8601UTC(bucket.start),
            source: bucket.source.rawValue,
            project: projected,
            model: bucket.model,
            scope: bucket.scope,
            kind: bucket.kind.rawValue,
            inputTokens: bucket.inputReported ? bucket.input : nil,
            inputReported: bucket.inputReported,
            cachedInputTokens: bucket.cachedInput,
            outputTokens: bucket.output,
            reasoningTokens: bucket.reasoning,
            totalTokens: bucket.effectiveTotal,
            estimatedUSD: usd,
            estimatedCost: cost,
            currency: context.currency.rawValue,
            pricingStatus: cost != nil ? "priced" : "unpriced"
        )
    }

    private static func makeSpeedSamplePayload(_ sample: SpeedHistorySample) -> SpeedSamplePayload {
        SpeedSamplePayload(
            timestamp: formatISO8601UTC(sample.completedAt),
            source: sample.source.rawValue,
            model: sample.model,
            basis: sample.basis.rawValue,
            basisGroup: sample.basis.group.rawValue,
            speedTps: sample.speed,
            outputTokens: sample.output,
            durationSeconds: sample.duration,
            ttftSeconds: validOptionalDuration(sample.firstToken),
            sampleId: sample.sampleID
        )
    }

    // MARK: - Codable DTOs

    private struct PricingMetadataPayload: Encodable {
        let basis: String
        let catalogVersion: String
        let currency: String
        let exchangeRate: Double
        let customModelCount: Int
        let configLoadError: String?
        let note: String

        enum CodingKeys: String, CodingKey {
            case basis, catalogVersion, currency, exchangeRate, customModelCount, configLoadError, note
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(basis, forKey: .basis)
            try c.encode(catalogVersion, forKey: .catalogVersion)
            try c.encode(currency, forKey: .currency)
            try c.encode(exchangeRate, forKey: .exchangeRate)
            try c.encode(customModelCount, forKey: .customModelCount)
            try c.encode(configLoadError, forKey: .configLoadError)
            try c.encode(note, forKey: .note)
        }
    }

    private struct CostEstimatePayload: Encodable {
        let estimatedCost: Double?
        let estimatedUSD: Double?
        let currency: String
        let pricedCount: Int
        let unpricedCount: Int
        let pricedTokens: Int64
        let unpricedTokens: Int64
        let unpricedShare: Double
        let pricingStatus: String

        enum CodingKeys: String, CodingKey {
            case estimatedCost, estimatedUSD, currency, pricedCount, unpricedCount
            case pricedTokens, unpricedTokens, unpricedShare, pricingStatus
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(estimatedCost, forKey: .estimatedCost)
            try c.encode(estimatedUSD, forKey: .estimatedUSD)
            try c.encode(currency, forKey: .currency)
            try c.encode(pricedCount, forKey: .pricedCount)
            try c.encode(unpricedCount, forKey: .unpricedCount)
            try c.encode(pricedTokens, forKey: .pricedTokens)
            try c.encode(unpricedTokens, forKey: .unpricedTokens)
            try c.encode(unpricedShare, forKey: .unpricedShare)
            try c.encode(pricingStatus, forKey: .pricingStatus)
        }
    }

    private struct UsageFiltersPayload: Encodable {
        let sources: [String]?
        let from: String?
        let to: String?
        let model: String?
        let projectFilter: String
        let project: String?
        let redactProjectPaths: Bool

        enum CodingKeys: String, CodingKey {
            case sources, from, to, model, projectFilter, project, redactProjectPaths
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(sources, forKey: .sources)
            try c.encode(from, forKey: .from)
            try c.encode(to, forKey: .to)
            try c.encode(model, forKey: .model)
            try c.encode(projectFilter, forKey: .projectFilter)
            try c.encode(project, forKey: .project)
            try c.encode(redactProjectPaths, forKey: .redactProjectPaths)
        }
    }

    private struct SpeedFiltersPayload: Encodable {
        let sources: [String]?
        let from: String?
        let to: String?
        let model: String?
        let basis: [String]?
        let redactProjectPaths: Bool

        enum CodingKeys: String, CodingKey {
            case sources, from, to, model, basis, redactProjectPaths
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(sources, forKey: .sources)
            try c.encode(from, forKey: .from)
            try c.encode(to, forKey: .to)
            try c.encode(model, forKey: .model)
            try c.encode(basis, forKey: .basis)
            try c.encode(redactProjectPaths, forKey: .redactProjectPaths)
        }
    }

    private struct SummaryFiltersPayload: Encodable {
        let sources: [String]?
        let from: String?
        let to: String?
        let model: String?
        let projectFilter: String
        let project: String?
        let basis: [String]?
        let redactProjectPaths: Bool

        enum CodingKeys: String, CodingKey {
            case sources, from, to, model, projectFilter, project, basis, redactProjectPaths
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(sources, forKey: .sources)
            try c.encode(from, forKey: .from)
            try c.encode(to, forKey: .to)
            try c.encode(model, forKey: .model)
            try c.encode(projectFilter, forKey: .projectFilter)
            try c.encode(project, forKey: .project)
            try c.encode(basis, forKey: .basis)
            try c.encode(redactProjectPaths, forKey: .redactProjectPaths)
        }
    }

    private struct UsageSummaryPayload: Encodable {
        let count: Int
        let inputTokens: Int64?
        let inputReportedCount: Int
        let cachedInputTokens: Int64?
        let cachedReportedCount: Int
        let outputTokens: Int64
        let reasoningTokens: Int64
        let totalTokens: Int64
        let cacheHitRate: Double?
        let reasoningRate: Double?
        let costEstimate: CostEstimatePayload

        enum CodingKeys: String, CodingKey {
            case count, inputTokens, inputReportedCount, cachedInputTokens, cachedReportedCount
            case outputTokens, reasoningTokens, totalTokens, cacheHitRate, reasoningRate, costEstimate
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(count, forKey: .count)
            try c.encode(inputTokens, forKey: .inputTokens)
            try c.encode(inputReportedCount, forKey: .inputReportedCount)
            try c.encode(cachedInputTokens, forKey: .cachedInputTokens)
            try c.encode(cachedReportedCount, forKey: .cachedReportedCount)
            try c.encode(outputTokens, forKey: .outputTokens)
            try c.encode(reasoningTokens, forKey: .reasoningTokens)
            try c.encode(totalTokens, forKey: .totalTokens)
            try c.encode(cacheHitRate, forKey: .cacheHitRate)
            try c.encode(reasoningRate, forKey: .reasoningRate)
            try c.encode(costEstimate, forKey: .costEstimate)
        }
    }

    private struct UsageSourcePayload: Encodable {
        let source: String
        let label: String
        let count: Int
        let inputTokens: Int64?
        let cachedInputTokens: Int64?
        let outputTokens: Int64
        let reasoningTokens: Int64
        let totalTokens: Int64
        let cacheHitRate: Double?
        let costEstimate: CostEstimatePayload

        enum CodingKeys: String, CodingKey {
            case source, label, count, inputTokens, cachedInputTokens
            case outputTokens, reasoningTokens, totalTokens, cacheHitRate, costEstimate
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(source, forKey: .source)
            try c.encode(label, forKey: .label)
            try c.encode(count, forKey: .count)
            try c.encode(inputTokens, forKey: .inputTokens)
            try c.encode(cachedInputTokens, forKey: .cachedInputTokens)
            try c.encode(outputTokens, forKey: .outputTokens)
            try c.encode(reasoningTokens, forKey: .reasoningTokens)
            try c.encode(totalTokens, forKey: .totalTokens)
            try c.encode(cacheHitRate, forKey: .cacheHitRate)
            try c.encode(costEstimate, forKey: .costEstimate)
        }
    }

    private struct UsageProjectPayload: Encodable {
        let project: String?
        let unclassified: Bool
        let count: Int
        let inputTokens: Int64?
        let cachedInputTokens: Int64?
        let outputTokens: Int64
        let reasoningTokens: Int64
        let totalTokens: Int64
        let cacheHitRate: Double?
        let costEstimate: CostEstimatePayload

        enum CodingKeys: String, CodingKey {
            case project, unclassified, count, inputTokens, cachedInputTokens
            case outputTokens, reasoningTokens, totalTokens, cacheHitRate, costEstimate
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(project, forKey: .project)
            try c.encode(unclassified, forKey: .unclassified)
            try c.encode(count, forKey: .count)
            try c.encode(inputTokens, forKey: .inputTokens)
            try c.encode(cachedInputTokens, forKey: .cachedInputTokens)
            try c.encode(outputTokens, forKey: .outputTokens)
            try c.encode(reasoningTokens, forKey: .reasoningTokens)
            try c.encode(totalTokens, forKey: .totalTokens)
            try c.encode(cacheHitRate, forKey: .cacheHitRate)
            try c.encode(costEstimate, forKey: .costEstimate)
        }
    }

    private struct UsageDayPayload: Encodable {
        let day: String
        let count: Int
        let inputTokens: Int64?
        let cachedInputTokens: Int64?
        let outputTokens: Int64
        let reasoningTokens: Int64
        let totalTokens: Int64
        let costEstimate: CostEstimatePayload

        enum CodingKeys: String, CodingKey {
            case day, count, inputTokens, cachedInputTokens
            case outputTokens, reasoningTokens, totalTokens, costEstimate
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(day, forKey: .day)
            try c.encode(count, forKey: .count)
            try c.encode(inputTokens, forKey: .inputTokens)
            try c.encode(cachedInputTokens, forKey: .cachedInputTokens)
            try c.encode(outputTokens, forKey: .outputTokens)
            try c.encode(reasoningTokens, forKey: .reasoningTokens)
            try c.encode(totalTokens, forKey: .totalTokens)
            try c.encode(costEstimate, forKey: .costEstimate)
        }
    }

    private struct UsageRecordPayload: Encodable {
        let timestamp: String
        let source: String
        let project: String?
        let model: String
        let scope: String
        let kind: String
        let inputTokens: Int64?
        let inputReported: Bool
        let cachedInputTokens: Int64?
        let outputTokens: Int64
        let reasoningTokens: Int64
        let totalTokens: Int64
        let estimatedUSD: Double?
        let estimatedCost: Double?
        let currency: String
        let pricingStatus: String

        enum CodingKeys: String, CodingKey {
            case timestamp, source, project, model, scope, kind
            case inputTokens, inputReported, cachedInputTokens, outputTokens, reasoningTokens, totalTokens
            case estimatedUSD, estimatedCost, currency, pricingStatus
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(timestamp, forKey: .timestamp)
            try c.encode(source, forKey: .source)
            try c.encode(project, forKey: .project)
            try c.encode(model, forKey: .model)
            try c.encode(scope, forKey: .scope)
            try c.encode(kind, forKey: .kind)
            try c.encode(inputTokens, forKey: .inputTokens)
            try c.encode(inputReported, forKey: .inputReported)
            try c.encode(cachedInputTokens, forKey: .cachedInputTokens)
            try c.encode(outputTokens, forKey: .outputTokens)
            try c.encode(reasoningTokens, forKey: .reasoningTokens)
            try c.encode(totalTokens, forKey: .totalTokens)
            try c.encode(estimatedUSD, forKey: .estimatedUSD)
            try c.encode(estimatedCost, forKey: .estimatedCost)
            try c.encode(currency, forKey: .currency)
            try c.encode(pricingStatus, forKey: .pricingStatus)
        }
    }

    private struct SpeedBasisGroupPayload: Encodable {
        let group: String
        let label: String
        let count: Int
        let meanTps: Double
        let medianTps: Double
        let p90Tps: Double
        let medianFirstTokenSeconds: Double?
        let firstTokenCount: Int

        enum CodingKeys: String, CodingKey {
            case group, label, count, meanTps, medianTps, p90Tps, medianFirstTokenSeconds, firstTokenCount
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(group, forKey: .group)
            try c.encode(label, forKey: .label)
            try c.encode(count, forKey: .count)
            try c.encode(meanTps, forKey: .meanTps)
            try c.encode(medianTps, forKey: .medianTps)
            try c.encode(p90Tps, forKey: .p90Tps)
            try c.encode(medianFirstTokenSeconds, forKey: .medianFirstTokenSeconds)
            try c.encode(firstTokenCount, forKey: .firstTokenCount)
        }
    }

    private struct SpeedSummaryPayload: Encodable {
        let count: Int
        let mixedBases: Bool
        let byBasis: [String: Int]
        let byBasisGroup: [String: SpeedBasisGroupPayload]
        let note: String
    }

    private struct SpeedDayPayload: Encodable {
        let day: String
        let basisGroup: String
        let basisLabel: String
        let count: Int
        let meanTps: Double
        let medianTps: Double
        let p90Tps: Double
    }

    private struct SpeedComparisonPayload: Encodable {
        let source: String
        let label: String
        let model: String
        let basisGroup: String
        let basisLabel: String
        let count: Int
        let meanTps: Double
        let medianTps: Double
        let p90Tps: Double
        let medianFirstTokenSeconds: Double?
        let firstTokenCount: Int

        enum CodingKeys: String, CodingKey {
            case source, label, model, basisGroup, basisLabel, count
            case meanTps, medianTps, p90Tps, medianFirstTokenSeconds, firstTokenCount
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(source, forKey: .source)
            try c.encode(label, forKey: .label)
            try c.encode(model, forKey: .model)
            try c.encode(basisGroup, forKey: .basisGroup)
            try c.encode(basisLabel, forKey: .basisLabel)
            try c.encode(count, forKey: .count)
            try c.encode(meanTps, forKey: .meanTps)
            try c.encode(medianTps, forKey: .medianTps)
            try c.encode(p90Tps, forKey: .p90Tps)
            try c.encode(medianFirstTokenSeconds, forKey: .medianFirstTokenSeconds)
            try c.encode(firstTokenCount, forKey: .firstTokenCount)
        }
    }

    private struct SpeedSamplePayload: Encodable {
        let timestamp: String
        let source: String
        let model: String
        let basis: String
        let basisGroup: String
        let speedTps: Double
        let outputTokens: Int64
        let durationSeconds: Double
        let ttftSeconds: Double?
        let sampleId: String

        enum CodingKeys: String, CodingKey {
            case timestamp, source, model, basis, basisGroup
            case speedTps, outputTokens, durationSeconds, ttftSeconds, sampleId
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(timestamp, forKey: .timestamp)
            try c.encode(source, forKey: .source)
            try c.encode(model, forKey: .model)
            try c.encode(basis, forKey: .basis)
            try c.encode(basisGroup, forKey: .basisGroup)
            try c.encode(speedTps, forKey: .speedTps)
            try c.encode(outputTokens, forKey: .outputTokens)
            try c.encode(durationSeconds, forKey: .durationSeconds)
            try c.encode(ttftSeconds, forKey: .ttftSeconds)
            try c.encode(sampleId, forKey: .sampleId)
        }
    }

    private struct UsageExportPayload: Encodable {
        let schemaVersion: Int
        let kind: String
        let exportedAt: String
        let range: String
        let filters: UsageFiltersPayload
        let pricing: PricingMetadataPayload
        let summary: UsageSummaryPayload
        let bySource: [UsageSourcePayload]
        let byProject: [UsageProjectPayload]
        let byDay: [UsageDayPayload]
        let records: [UsageRecordPayload]?

        enum CodingKeys: String, CodingKey {
            case schemaVersion, kind, exportedAt, range, filters, pricing
            case summary, bySource, byProject, byDay, records
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(schemaVersion, forKey: .schemaVersion)
            try c.encode(kind, forKey: .kind)
            try c.encode(exportedAt, forKey: .exportedAt)
            try c.encode(range, forKey: .range)
            try c.encode(filters, forKey: .filters)
            try c.encode(pricing, forKey: .pricing)
            try c.encode(summary, forKey: .summary)
            try c.encode(bySource, forKey: .bySource)
            try c.encode(byProject, forKey: .byProject)
            try c.encode(byDay, forKey: .byDay)
            try c.encodeIfPresent(records, forKey: .records)
        }
    }

    private struct SpeedExportPayload: Encodable {
        let schemaVersion: Int
        let kind: String
        let exportedAt: String
        let range: String
        let filters: SpeedFiltersPayload
        let summary: SpeedSummaryPayload
        let byDay: [SpeedDayPayload]
        let comparison: [SpeedComparisonPayload]
        let samples: [SpeedSamplePayload]?

        enum CodingKeys: String, CodingKey {
            case schemaVersion, kind, exportedAt, range, filters
            case summary, byDay, comparison, samples
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(schemaVersion, forKey: .schemaVersion)
            try c.encode(kind, forKey: .kind)
            try c.encode(exportedAt, forKey: .exportedAt)
            try c.encode(range, forKey: .range)
            try c.encode(filters, forKey: .filters)
            try c.encode(summary, forKey: .summary)
            try c.encode(byDay, forKey: .byDay)
            try c.encode(comparison, forKey: .comparison)
            try c.encodeIfPresent(samples, forKey: .samples)
        }
    }

    private struct CombinedSummaryPayload: Encodable {
        let usage: UsageSummaryPayload
        let speed: SpeedSummaryPayload
    }

    private struct SummaryExportPayload: Encodable {
        let schemaVersion: Int
        let kind: String
        let exportedAt: String
        let range: String
        let filters: SummaryFiltersPayload
        let pricing: PricingMetadataPayload
        let summary: CombinedSummaryPayload
        let bySource: [UsageSourcePayload]
        let byProject: [UsageProjectPayload]
        let byDay: [UsageDayPayload]
        let speedByDay: [SpeedDayPayload]
        let comparison: [SpeedComparisonPayload]
    }
}
