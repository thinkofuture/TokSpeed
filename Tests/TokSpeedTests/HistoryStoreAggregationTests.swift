import AppKit
import Foundation
import SQLite3
import XCTest
@testable import TokSpeedApp

final class HistoryStoreAggregationTests: XCTestCase {
    private func makeTempDirectory(_ prefix: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    }

    private func makeStore(in directory: URL) -> HistoryStore {
        HistoryStore(path: directory.appendingPathComponent("history.sqlite").path)
    }

    // MARK: - 1. Fmt.compact / Fmt.percent / Fmt.bytes

    func testFmtCompactPercentAndBytes() {
        let en = Locale(identifier: "en")
        let de = Locale(identifier: "de")
        let fr = Locale(identifier: "fr")

        // Small integers & zero / negative zero
        XCTAssertEqual(Fmt.compact(Int64(0), locale: en), "0")
        XCTAssertEqual(Fmt.compact(-0.0, locale: en), "0")
        XCTAssertEqual(Fmt.compact(Int64(42), locale: en), "42")
        XCTAssertEqual(Fmt.compact(Int64(-42), locale: en), "-42")
        XCTAssertEqual(Fmt.compact(Int64(999), locale: en), "999")
        XCTAssertEqual(Fmt.compact(999.4, locale: en), "999")
        XCTAssertEqual(Fmt.compact(999.5, locale: en), "1K")
        XCTAssertEqual(Fmt.compact(-999.5, locale: en), "-1K")

        // Standard K / M / B / T scaling & trailing zero stripping
        XCTAssertEqual(Fmt.compact(Int64(1_000), locale: en), "1K")
        XCTAssertEqual(Fmt.compact(Int64(1_250), locale: en), "1.3K")
        XCTAssertEqual(Fmt.compact(Int64(1_150), locale: en), "1.2K")
        XCTAssertEqual(Fmt.compact(Int64(12_400), locale: en), "12.4K")
        XCTAssertEqual(Fmt.compact(Int64(10_040), locale: en), "10K")
        XCTAssertEqual(Fmt.compact(Int64(100_000), locale: en), "100K")
        XCTAssertEqual(Fmt.compact(Int64(125_400), locale: en), "125K")
        XCTAssertEqual(Fmt.compact(Int64(1_500_000), locale: en), "1.5M")
        XCTAssertEqual(Fmt.compact(Int64(2_340_000_000), locale: en), "2.3B")
        XCTAssertEqual(Fmt.compact(Int64(4_000_000_000_000), locale: en), "4T")

        // Carry boundary protection: never "100.0K" or "1000K"
        XCTAssertEqual(Fmt.compact(Int64(99_949), locale: en), "99.9K")
        XCTAssertEqual(Fmt.compact(Int64(99_950), locale: en), "100K")
        XCTAssertEqual(Fmt.compact(Int64(99_960), locale: en), "100K")
        XCTAssertEqual(Fmt.compact(Int64(999_499), locale: en), "999K")
        XCTAssertEqual(Fmt.compact(Int64(999_500), locale: en), "1M")
        XCTAssertEqual(Fmt.compact(Int64(999_500_000), locale: en), "1B")
        XCTAssertEqual(Fmt.compact(Int64(999_500_000_000), locale: en), "1T")
        XCTAssertEqual(Fmt.compact(Int64(999_500_000_000_000), locale: en), "1000T")

        // Negative values & extremes
        XCTAssertEqual(Fmt.compact(Int64(-1_250), locale: en), "-1.3K")
        XCTAssertEqual(Fmt.compact(Int64(-99_960), locale: en), "-100K")
        XCTAssertEqual(Fmt.compact(Int64(-999_500), locale: en), "-1M")
        XCTAssertEqual(Fmt.compact(Int64.max, locale: en), "9223372T")
        XCTAssertEqual(Fmt.compact(Int64.min, locale: en), "-9223372T")

        // Non-finite values
        XCTAssertEqual(Fmt.compact(Double.nan, locale: en), "—")
        XCTAssertEqual(Fmt.compact(Double.infinity, locale: en), "—")
        XCTAssertEqual(Fmt.compact(-Double.infinity, locale: en), "—")

        // Non-English locales use localized decimal separator
        XCTAssertEqual(Fmt.compact(Int64(1_250), locale: de), "1,3K")
        XCTAssertEqual(Fmt.compact(Int64(12_400), locale: fr), "12,4K")
        XCTAssertEqual(Fmt.compact(Int64(1_000), locale: de), "1K")

        // Percent formatting
        XCTAssertEqual(Fmt.percent(0.0, locale: en), "0%")
        XCTAssertEqual(Fmt.percent(-0.0, locale: en), "0%")
        XCTAssertEqual(Fmt.percent(0.4234, locale: en), "42.3%")
        XCTAssertEqual(Fmt.percent(0.4234, locale: de), "42,3%")
        XCTAssertEqual(Fmt.percent(0.5, locale: en), "50%")
        XCTAssertEqual(Fmt.percent(1.0, locale: en), "100%")
        XCTAssertEqual(Fmt.percent(0.9996, locale: en), "100%")
        XCTAssertEqual(Fmt.percent(Double.nan, locale: en), "—")
        XCTAssertEqual(Fmt.percent(Double.infinity, locale: en), "—")
        XCTAssertEqual(Fmt.percent(-Double.infinity, locale: en), "—")

        // Bytes formatting
        let zeroBytes = Fmt.bytes(0)
        let megabyte = Fmt.bytes(1_500_000)
        XCTAssertFalse(zeroBytes.isEmpty)
        XCTAssertFalse(megabyte.isEmpty)
        XCTAssertNotEqual(zeroBytes, megabyte)
    }

    // MARK: - 2. Composite Indexes Verification

    func testCompositeIndexesCreatedIdempotently() throws {
        let dir = makeTempDirectory("TokSpeedIndexes")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = makeStore(in: dir)
        // Re-opening must remain idempotent.
        _ = HistoryStore(path: store.path)

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(store.path, &db), SQLITE_OK)
        defer { if let db { sqlite3_close_v2(db) } }

        func indexNames(for table: String) -> Set<String> {
            var stmt: OpaquePointer?
            var names: Set<String> = []
            if sqlite3_prepare_v2(db, "PRAGMA index_list(\(table))", -1, &stmt, nil) == SQLITE_OK {
                defer { sqlite3_finalize(stmt) }
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if let cstr = sqlite3_column_text(stmt, 1) {
                        names.insert(String(cString: cstr))
                    }
                }
            }
            return names
        }

        let usageIndexes = indexNames(for: "usage_buckets")
        XCTAssertTrue(usageIndexes.contains("usage_buckets_by_source_time"))
        XCTAssertTrue(usageIndexes.contains("usage_buckets_by_source_model_time"))
        XCTAssertTrue(usageIndexes.contains("usage_buckets_by_model_time"))

        let speedIndexes = indexNames(for: "speed_samples")
        XCTAssertTrue(speedIndexes.contains("speed_samples_by_source_model_time"))
        XCTAssertTrue(speedIndexes.contains("speed_samples_by_basis_time"))
        XCTAssertTrue(speedIndexes.contains("speed_samples_by_model_time"))
    }

    // MARK: - 3. Usage SQL Aggregations, Rates & Overflow

    func testUsageSummaryDailyBreakdownBySourceAndRates() {
        let dir = makeTempDirectory("TokSpeedUsageAgg")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = makeStore(in: dir)

        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today)!

        // 1) Codex: input INCLUDES cachedInput (input=1000, cached=400 -> 40%), output INCLUDES reasoning (output=500, reasoning=100 -> 20%)
        let codexNormal = UsageBucket(
            source: .codex, scope: "call:c1", model: "gpt-5", kind: .call,
            start: today.addingTimeInterval(3600),
            input: 1000, inputReported: true, cachedInput: 400,
            output: 500, reasoning: 100, total: 1500, complete: true
        )
        // 2) Codex anomalous: cached > input (input=200, cached=400 -> denom 200+400=600 -> 66.67%)
        let codexAnomalous = UsageBucket(
            source: .codex, scope: "call:c2", model: "gpt-5", kind: .call,
            start: today.addingTimeInterval(7200),
            input: 200, inputReported: true, cachedInput: 400,
            output: 100, reasoning: 0, total: 300, complete: true
        )
        // 3) Claude: input EXCLUDES cachedInput (input=600, cached=400 -> denom 600+400=1000 -> 40%)
        let claudeCall = UsageBucket(
            source: .claude, scope: "call:cl1", model: "claude-sonnet", kind: .call,
            start: today.addingTimeInterval(5400),
            input: 600, inputReported: true, cachedInput: 400,
            output: 200, reasoning: 0, total: nil, complete: true
        )
        // 4) OpenCode: input EXCLUDES cachedInput (input=300, cached=700 -> 70%); reasoning EXCLUDED from output (output=200, reasoning=200 -> 50%)
        let opencodeCall = UsageBucket(
            source: .opencode, scope: "call:oc1", model: "claude-sonnet", kind: .call,
            start: yesterday.addingTimeInterval(3600),
            input: 300, inputReported: true, cachedInput: 700,
            output: 200, reasoning: 200, total: nil, complete: true
        )
        // 5) Antigravity: input EXCLUDES cached (input=250, cached=750 -> 75%); reasoning EXCLUDED from output (output=300, reasoning=100 -> 25%)
        let agCall = UsageBucket(
            source: .antigravity, scope: "call:ag1", model: "gemini-2.5", kind: .call,
            start: yesterday.addingTimeInterval(7200),
            input: 250, inputReported: true, cachedInput: 750,
            output: 300, reasoning: 100, total: nil, complete: true
        )
        // 6) Hermes: no cache, no reasoning (cacheHitRate nil, reasoningRate nil when queried alone)
        let hermesCall = UsageBucket(
            source: .hermes, scope: "call:h1", model: "gpt-4o", kind: .call,
            start: yesterday.addingTimeInterval(10800),
            input: 0, inputReported: false, cachedInput: nil,
            output: 150, reasoning: 0, total: nil, complete: true
        )

        XCTAssertEqual(store.saveUsage([codexNormal, codexAnomalous, claudeCall, opencodeCall, agCall, hermesCall]), 6)

        // Empty query returns empty summary
        XCTAssertEqual(store.usageSummary(query: UsageQuery(model: "no-such-model")), .empty)

        // Codex rate verification
        let codexSummary = store.usageSummary(query: UsageQuery(sources: [.codex]))
        XCTAssertEqual(codexSummary.count, 2)
        XCTAssertEqual(codexSummary.input, 1200)
        XCTAssertEqual(codexSummary.cachedInput, 800)
        XCTAssertEqual(codexSummary.output, 600)
        XCTAssertEqual(codexSummary.reasoning, 100)
        XCTAssertEqual(codexSummary.total, 1800) // input + output only, no cache/reasoning double-count
        XCTAssertEqual(codexSummary.cacheRateNumerator, 800)
        XCTAssertEqual(codexSummary.cacheRateDenominator, 1600) // 1000 + (200+400)
        XCTAssertEqual(codexSummary.cacheHitRate ?? -1, 0.5, accuracy: 1e-9)
        XCTAssertEqual(codexSummary.reasoningRateNumerator, 100)
        XCTAssertEqual(codexSummary.reasoningRateDenominator, 600) // 500 + 100
        XCTAssertEqual(codexSummary.reasoningRate ?? -1, 100.0 / 600.0, accuracy: 1e-9)

        // Claude rate verification (input + cached denom, no reasoning -> reasoningRate == nil)
        let claudeSummary = store.usageSummary(query: UsageQuery(sources: [.claude]))
        XCTAssertEqual(claudeSummary.cacheRateNumerator, 400)
        XCTAssertEqual(claudeSummary.cacheRateDenominator, 1000)
        XCTAssertEqual(claudeSummary.cacheHitRate ?? -1, 0.4, accuracy: 1e-9)
        XCTAssertNil(claudeSummary.reasoningRate)

        // OpenCode rate verification
        let opencodeSummary = store.usageSummary(query: UsageQuery(sources: [.opencode]))
        XCTAssertEqual(opencodeSummary.cacheHitRate ?? -1, 0.7, accuracy: 1e-9)
        XCTAssertEqual(opencodeSummary.reasoningRate ?? -1, 0.5, accuracy: 1e-9)

        // Antigravity rate verification
        let agSummary = store.usageSummary(query: UsageQuery(sources: [.antigravity]))
        XCTAssertEqual(agSummary.cacheHitRate ?? -1, 0.75, accuracy: 1e-9)
        XCTAssertEqual(agSummary.reasoningRate ?? -1, 0.25, accuracy: 1e-9)

        // Hermes missing fields stay nil
        let hermesSummary = store.usageSummary(query: UsageQuery(sources: [.hermes]))
        XCTAssertNil(hermesSummary.input)
        XCTAssertEqual(hermesSummary.inputReportedCount, 0)
        XCTAssertNil(hermesSummary.cachedInput)
        XCTAssertEqual(hermesSummary.cachedReportedCount, 0)
        XCTAssertNil(hermesSummary.cacheHitRate)
        XCTAssertNil(hermesSummary.reasoningRate)
        XCTAssertEqual(hermesSummary.output, 150)
        XCTAssertEqual(hermesSummary.total, 150)

        // Daily aggregation
        let daily = store.usageDaily(calendar: calendar)
        XCTAssertEqual(daily.count, 2)
        XCTAssertTrue(calendar.isDate(daily[0].day, inSameDayAs: yesterday))
        XCTAssertEqual(daily[0].count, 3)
        XCTAssertEqual(daily[0].input, 550)
        XCTAssertEqual(daily[0].cachedInput, 1450)
        XCTAssertEqual(daily[0].output, 650)
        XCTAssertEqual(daily[0].total, 1200)
        XCTAssertTrue(calendar.isDate(daily[1].day, inSameDayAs: today))
        XCTAssertEqual(daily[1].count, 3)
        XCTAssertEqual(daily[1].total, 2600)

        // Daily breakdown by day / source / model
        let byDay = store.usageDailyBreakdown(groupBy: .day, calendar: calendar)
        XCTAssertEqual(byDay.count, 2)
        XCTAssertNil(byDay[0].source)
        XCTAssertNil(byDay[0].model)

        let bySourceDaily = store.usageDailyBreakdown(groupBy: .source, calendar: calendar)
        XCTAssertEqual(bySourceDaily.count, 5) // 3 sources yesterday + 2 sources today
        XCTAssertTrue(bySourceDaily.allSatisfy { $0.source != nil && $0.model == nil })

        let byModelDaily = store.usageDailyBreakdown(groupBy: .model, calendar: calendar)
        XCTAssertEqual(byModelDaily.count, 5) // 3 models yesterday + 2 models today
        XCTAssertTrue(byModelDaily.allSatisfy { $0.source == nil && $0.model != nil })

        // By source summary
        let bySource = store.usageBySource()
        XCTAssertEqual(bySource.count, 5)
        XCTAssertEqual(bySource.first?.source, .codex) // highest total (1800)
        let bySourceMap = Dictionary(uniqueKeysWithValues: bySource.map { ($0.source, $0) })
        XCTAssertEqual(bySourceMap[.claude]?.cacheHitRate ?? -1, 0.4, accuracy: 1e-9)
        XCTAssertNil(bySourceMap[.hermes]?.input)
        XCTAssertNil(bySourceMap[.hermes]?.cacheHitRate)

        // distinctUsageModels with date range
        XCTAssertEqual(store.distinctUsageModels(from: today), ["claude-sonnet", "gpt-5"])
        XCTAssertEqual(store.distinctUsageModels(to: today), ["claude-sonnet", "gemini-2.5", "gpt-4o"])
    }

    func testUsageSQLAggregationOverflowSaturatesAtInt64Max() {
        let dir = makeTempDirectory("TokSpeedUsageOverflow")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = makeStore(in: dir)

        let now = Date()
        let huge1 = UsageBucket(
            source: .claude, scope: "call:huge-1", model: "m-huge", kind: .call, start: now,
            input: Int64.max - 10, inputReported: true, cachedInput: Int64.max - 5,
            output: 500, reasoning: Int64.max - 1, total: nil, complete: true
        )
        let huge2 = UsageBucket(
            source: .claude, scope: "call:huge-2", model: "m-huge", kind: .call, start: now.addingTimeInterval(60),
            input: Int64.max - 10, inputReported: true, cachedInput: Int64.max - 5,
            output: 500, reasoning: Int64.max - 1, total: nil, complete: true
        )
        XCTAssertEqual(store.saveUsage([huge1, huge2]), 2)

        let summary = store.usageSummary()
        XCTAssertEqual(summary.count, 2)
        XCTAssertEqual(summary.input, Int64.max)
        XCTAssertEqual(summary.cachedInput, Int64.max)
        XCTAssertEqual(summary.output, 1000)
        XCTAssertEqual(summary.reasoning, Int64.max)
        XCTAssertEqual(summary.total, Int64.max)
        XCTAssertNotNil(summary.cacheHitRate)

        let daily = store.usageDaily()
        XCTAssertEqual(daily.count, 1)
        XCTAssertEqual(daily[0].input, Int64.max)
        XCTAssertEqual(daily[0].total, Int64.max)

        let bySource = store.usageBySource()
        XCTAssertEqual(bySource.count, 1)
        XCTAssertEqual(bySource[0].total, Int64.max)

        let breakdown = store.usageDailyBreakdown(groupBy: .source)
        XCTAssertEqual(breakdown.count, 1)
        XCTAssertEqual(breakdown[0].total, Int64.max)
    }

    // MARK: - 4. Pagination, Sorting & NULLS LAST (>250 rows)

    func testUsageAndSpeedPaginationNo200CapAndNullsLast() {
        let dir = makeTempDirectory("TokSpeedPaging")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = makeStore(in: dir)

        let base = Date(timeIntervalSince1970: 1_770_000_000)
        var buckets: [UsageBucket] = []
        var samples: [SpeedHistorySample] = []
        for i in 0..<260 {
            let t = base.addingTimeInterval(Double(i) * 10)
            let inputReported = (i % 5 != 0)
            let cached: Int64? = (i % 3 == 0) ? nil : Int64(i * 10)
            buckets.append(UsageBucket(
                source: i % 2 == 0 ? .codex : .claude,
                scope: String(format: "call:%03d", i),
                model: i % 2 == 0 ? "gpt-5" : "claude-sonnet",
                kind: .call,
                start: t,
                input: inputReported ? Int64(100 + i) : 0,
                inputReported: inputReported,
                cachedInput: cached,
                output: Int64(50 + i),
                reasoning: Int64(i % 7),
                total: nil,
                complete: true
            ))

            let ttft: Double? = (i % 4 == 0) ? nil : Double(i + 1) * 0.01
            samples.append(SpeedHistorySample(
                source: i % 2 == 0 ? .codex : .claude,
                sampleID: String(format: "s:%03d", i),
                completedAt: t,
                output: Int64(100 + i),
                duration: 2.0,
                speed: Double(50 + i),
                basis: i % 2 == 0 ? .stream : .e2e,
                model: i % 2 == 0 ? "gpt-5" : "claude-sonnet",
                firstToken: ttft
            ))
        }
        XCTAssertEqual(store.saveUsage(buckets), 260)
        XCTAssertEqual(store.saveSpeedSamples(samples), 260)

        // Usage default paging: descending time, >200 rows without truncation, multi-page no dupes/gaps
        let uPage1 = store.usagePage()
        XCTAssertEqual(uPage1.items.count, 200)
        XCTAssertTrue(uPage1.hasMore)
        XCTAssertEqual(uPage1.items.first?.scope, "call:259")
        XCTAssertEqual(uPage1.items.last?.scope, "call:060")

        let uPage2 = store.usagePage(page: HistoryPageRequest(limit: 200, offset: 200))
        XCTAssertEqual(uPage2.items.count, 60)
        XCTAssertFalse(uPage2.hasMore)
        XCTAssertEqual(uPage2.items.first?.scope, "call:059")
        XCTAssertEqual(uPage2.items.last?.scope, "call:000")

        let allUsageScopes = (uPage1.items + uPage2.items).map(\.scope)
        XCTAssertEqual(Set(allUsageScopes).count, 260)

        // Usage NULLS LAST for input (input_reported == 0) in BOTH ascending & descending
        let inputAsc = store.usagePage(sort: UsageSort(column: .input, direction: .ascending),
                                       page: HistoryPageRequest(limit: 300, offset: 0))
        let reportedAscCount = inputAsc.items.filter(\.inputReported).count
        XCTAssertEqual(reportedAscCount, 208)
        XCTAssertTrue(inputAsc.items.prefix(reportedAscCount).allSatisfy(\.inputReported))
        XCTAssertTrue(inputAsc.items.dropFirst(reportedAscCount).allSatisfy { !$0.inputReported })
        XCTAssertEqual(inputAsc.items.first?.input, 101)

        let inputDesc = store.usagePage(sort: UsageSort(column: .input, direction: .descending),
                                        page: HistoryPageRequest(limit: 300, offset: 0))
        XCTAssertTrue(inputDesc.items.prefix(reportedAscCount).allSatisfy(\.inputReported))
        XCTAssertTrue(inputDesc.items.dropFirst(reportedAscCount).allSatisfy { !$0.inputReported })
        XCTAssertEqual(inputDesc.items.first?.input, 359)

        // Usage NULLS LAST for cached in BOTH ascending & descending
        for direction in [SortDirection.ascending, .descending] {
            let cachedPage = store.usagePage(sort: UsageSort(column: .cached, direction: direction),
                                             page: HistoryPageRequest(limit: 300, offset: 0))
            let nonNilCount = cachedPage.items.filter { $0.cachedInput != nil }.count
            XCTAssertTrue(cachedPage.items.prefix(nonNilCount).allSatisfy { $0.cachedInput != nil })
            XCTAssertTrue(cachedPage.items.dropFirst(nonNilCount).allSatisfy { $0.cachedInput == nil })
        }

        // Usage NULLS LAST for reasoning (0 displayed as "—") in BOTH ascending & descending
        let reasoningAsc = store.usagePage(sort: UsageSort(column: .reasoning, direction: .ascending),
                                           page: HistoryPageRequest(limit: 300, offset: 0))
        let positiveReasoningCount = reasoningAsc.items.filter { $0.reasoning > 0 }.count
        XCTAssertGreaterThan(positiveReasoningCount, 0)
        XCTAssertLessThan(positiveReasoningCount, 260)
        XCTAssertTrue(reasoningAsc.items.prefix(positiveReasoningCount).allSatisfy { $0.reasoning > 0 })
        XCTAssertTrue(reasoningAsc.items.dropFirst(positiveReasoningCount).allSatisfy { $0.reasoning == 0 })
        XCTAssertEqual(reasoningAsc.items.first?.reasoning, 1)
        XCTAssertEqual(reasoningAsc.items.last?.reasoning, 0)

        let reasoningDesc = store.usagePage(sort: UsageSort(column: .reasoning, direction: .descending),
                                            page: HistoryPageRequest(limit: 300, offset: 0))
        XCTAssertTrue(reasoningDesc.items.prefix(positiveReasoningCount).allSatisfy { $0.reasoning > 0 })
        XCTAssertTrue(reasoningDesc.items.dropFirst(positiveReasoningCount).allSatisfy { $0.reasoning == 0 })
        XCTAssertEqual(reasoningDesc.items.first?.reasoning, 6)
        XCTAssertEqual(reasoningDesc.items.last?.reasoning, 0)

        // Usage sort by total uses effectiveTotal (not raw total_tokens which is 0 here)
        let totalDesc = store.usagePage(sort: UsageSort(column: .total, direction: .descending),
                                        page: HistoryPageRequest(limit: 5, offset: 0))
        XCTAssertEqual(totalDesc.items.first?.scope, "call:259")

        // Speed default paging across 50-item slices: no dupes/gaps, descending time
        var pagedSpeedIDs: [String] = []
        var offset = 0
        while true {
            let page = store.speedPage(page: HistoryPageRequest(limit: 50, offset: offset))
            pagedSpeedIDs.append(contentsOf: page.items.map(\.sampleID))
            if !page.hasMore { break }
            offset += page.items.count
        }
        XCTAssertEqual(pagedSpeedIDs.count, 260)
        XCTAssertEqual(Set(pagedSpeedIDs).count, 260)
        XCTAssertEqual(pagedSpeedIDs.first, "s:259")
        XCTAssertEqual(pagedSpeedIDs.last, "s:000")

        // Speed NULLS LAST for firstToken in BOTH ascending & descending
        for direction in [SortDirection.ascending, .descending] {
            let ttftPage = store.speedPage(sort: SpeedSort(column: .firstToken, direction: direction),
                                           page: HistoryPageRequest(limit: 300, offset: 0))
            let nonNilCount = ttftPage.items.filter { $0.firstToken != nil }.count
            XCTAssertEqual(nonNilCount, 195)
            XCTAssertTrue(ttftPage.items.prefix(nonNilCount).allSatisfy { $0.firstToken != nil })
            XCTAssertTrue(ttftPage.items.dropFirst(nonNilCount).allSatisfy { $0.firstToken == nil })
        }
    }

    // MARK: - 5. Speed SQL Summary, Daily & Comparison

    func testSpeedSummaryDailyAndComparisonStrictBasisSeparation() {
        let dir = makeTempDirectory("TokSpeedSpeedAgg")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = makeStore(in: dir)

        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today)!

        func makeSample(_ id: String, source: SourceMode, model: String, basis: SpeedHistorySample.Basis,
                        speed: Double, ttft: Double?, at date: Date) -> SpeedHistorySample {
            SpeedHistorySample(source: source, sampleID: id, completedAt: date,
                               output: 200, duration: 200 / speed, speed: speed,
                               basis: basis, model: model, firstToken: ttft)
        }

        // Streaming (codex, gpt-5): 4 samples -> [50, 60, 80, 100], TTFT [0.2, 0.4, 0.6, 0.8]
        // End to end (claude, claude-sonnet): 3 samples -> [30, 40, 50], TTFT [nil, nil, nil]
        // End to end (codex, gpt-5): 2 samples -> [20, 40], TTFT [0.5, 1.5]
        // Whole turn (cursor, gpt-5): 1 sample -> [12], TTFT nil
        let samples: [SpeedHistorySample] = [
            makeSample("st1", source: .codex, model: "gpt-5", basis: .stream, speed: 50, ttft: 0.2, at: today.addingTimeInterval(60)),
            makeSample("st2", source: .codex, model: "gpt-5", basis: .streamEstimate, speed: 100, ttft: 0.4, at: today.addingTimeInterval(120)),
            makeSample("st3", source: .codex, model: "gpt-5", basis: .stream, speed: 80, ttft: 0.6, at: today.addingTimeInterval(180)),
            makeSample("st4", source: .codex, model: "gpt-5", basis: .stream, speed: 60, ttft: 0.8, at: yesterday.addingTimeInterval(60)),
            makeSample("e1", source: .claude, model: "claude-sonnet", basis: .e2e, speed: 30, ttft: nil, at: today.addingTimeInterval(240)),
            makeSample("e2", source: .claude, model: "claude-sonnet", basis: .hook, speed: 40, ttft: nil, at: today.addingTimeInterval(300)),
            makeSample("e3", source: .claude, model: "claude-sonnet", basis: .log, speed: 50, ttft: nil, at: yesterday.addingTimeInterval(120)),
            makeSample("e4", source: .codex, model: "gpt-5", basis: .e2e, speed: 20, ttft: 0.5, at: today.addingTimeInterval(360)),
            makeSample("e5", source: .codex, model: "gpt-5", basis: .e2e, speed: 40, ttft: 1.5, at: today.addingTimeInterval(420)),
            makeSample("t1", source: .cursor, model: "gpt-5", basis: .turn, speed: 12, ttft: nil, at: today.addingTimeInterval(480))
        ]
        XCTAssertEqual(store.saveSpeedSamples(samples), 10)

        // Verify parity with SpeedHistoryStats across every basis group and overall
        let allSummary = store.speedSummary()
        let allStats = store.speedStats()
        XCTAssertEqual(allSummary.count, allStats.count)
        XCTAssertEqual(allSummary.median, allStats.median)
        XCTAssertEqual(allSummary.p90, allStats.p90)
        XCTAssertEqual(allSummary.medianFirstToken ?? -1, allStats.medianFirstToken ?? -2, accuracy: 1e-9)
        XCTAssertEqual(allSummary.firstTokenCount, 6) // 4 streaming + 2 codex e2e (NOT polluted to 2!)
        XCTAssertEqual(allSummary.byBasis, allStats.byBasis)

        // Strict SpeedBasisGroup separation
        XCTAssertEqual(allSummary.byBasisGroup.count, 3)
        let streamingGroup = try! XCTUnwrap(allSummary.byBasisGroup[.streaming])
        let streamingStats = store.speedStats(query: SpeedHistoryQuery(basis: SpeedBasisGroup.streaming.bases))
        XCTAssertEqual(streamingGroup.count, 4)
        XCTAssertEqual(streamingGroup.mean, 72.5, accuracy: 1e-9)
        XCTAssertEqual(streamingGroup.median, streamingStats.median) // 60
        XCTAssertEqual(streamingGroup.p90, streamingStats.p90) // 100
        XCTAssertEqual(streamingGroup.medianFirstToken ?? -1, 0.5, accuracy: 1e-9)
        XCTAssertEqual(streamingGroup.firstTokenCount, 4)

        let e2eGroup = try! XCTUnwrap(allSummary.byBasisGroup[.endToEnd])
        let e2eStats = store.speedStats(query: SpeedHistoryQuery(basis: SpeedBasisGroup.endToEnd.bases))
        XCTAssertEqual(e2eGroup.count, 5)
        XCTAssertEqual(e2eGroup.median, e2eStats.median)
        XCTAssertEqual(e2eGroup.p90, e2eStats.p90)
        XCTAssertEqual(e2eGroup.medianFirstToken ?? -1, 1.0, accuracy: 1e-9)
        XCTAssertEqual(e2eGroup.firstTokenCount, 2)

        let turnGroup = try! XCTUnwrap(allSummary.byBasisGroup[.wholeTurn])
        XCTAssertEqual(turnGroup.count, 1)
        XCTAssertEqual(turnGroup.median, 12)
        XCTAssertNil(turnGroup.medianFirstToken)
        XCTAssertEqual(turnGroup.firstTokenCount, 0)

        // speedDaily strictly separates (dayKey, basisGroup)
        let daily = store.speedDaily(calendar: calendar)
        // Yesterday: streaming(1), endToEnd(1); Today: streaming(3), endToEnd(4), wholeTurn(1) -> 5 points
        XCTAssertEqual(daily.count, 5)
        let todayStreaming = daily.first { calendar.isDate($0.day, inSameDayAs: today) && $0.basisGroup == .streaming }
        XCTAssertEqual(todayStreaming?.count, 3)
        XCTAssertEqual(todayStreaming?.median, 80) // [50, 80, 100]
        XCTAssertEqual(todayStreaming?.p90, 100)

        // speedComparison separates (source, model, basisGroup) — codex gpt-5 streaming & codex gpt-5 endToEnd are separate rows
        let comparisonAll = store.speedComparison(sort: SpeedComparisonSort(column: .median, direction: .descending), minSamples: 1)
        XCTAssertEqual(comparisonAll.count, 4)
        XCTAssertEqual(comparisonAll[0].source, .codex)
        XCTAssertEqual(comparisonAll[0].basisGroup, .streaming)
        XCTAssertEqual(comparisonAll[0].median, 60)

        // minSamples filter
        let comparisonMin3 = store.speedComparison(minSamples: 3)
        XCTAssertEqual(comparisonMin3.count, 2)
        XCTAssertTrue(comparisonMin3.allSatisfy { $0.count >= 3 })

        // firstToken NULLS LAST in BOTH ascending and descending
        let ttftAsc = store.speedComparison(sort: SpeedComparisonSort(column: .firstToken, direction: .ascending))
        XCTAssertEqual(ttftAsc.prefix(2).compactMap(\.medianFirstToken), [0.5, 1.0])
        XCTAssertTrue(ttftAsc.suffix(2).allSatisfy { $0.medianFirstToken == nil })

        let ttftDesc = store.speedComparison(sort: SpeedComparisonSort(column: .firstToken, direction: .descending))
        XCTAssertEqual(ttftDesc.prefix(2).compactMap(\.medianFirstToken), [1.0, 0.5])
        XCTAssertTrue(ttftDesc.suffix(2).allSatisfy { $0.medianFirstToken == nil })

        // distinctModels with date range
        XCTAssertEqual(store.distinctModels(from: today), ["claude-sonnet", "gpt-5"])
        XCTAssertEqual(store.distinctModels(sources: [.cursor], to: today), [])
    }

    // MARK: - 6. Today Total, Available Sources, DB Stats, Checkpoints, Atomic Commit & Async Cancel

    func testTodayTotalAvailableSourcesDatabaseStatsCheckpointsAndCommits() throws {
        let dir = makeTempDirectory("TokSpeedDiagnostics")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = makeStore(in: dir)

        let calendar = Calendar.current
        let now = Date()
        let todayStart = calendar.startOfDay(for: now)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: todayStart)!
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: todayStart)!

        let todayBucket = UsageBucket(
            source: .claude, scope: "call:today", model: "claude-sonnet", kind: .call,
            start: todayStart.addingTimeInterval(100),
            input: 400, inputReported: true, cachedInput: 100, output: 200, reasoning: 0, total: nil, complete: true
        )
        let yesterdayBucket = UsageBucket(
            source: .codex, scope: "call:yday", model: "gpt-5", kind: .call,
            start: yesterday.addingTimeInterval(100),
            input: 999, inputReported: true, cachedInput: nil, output: 1, reasoning: 0, total: nil, complete: true
        )
        let tomorrowBucket = UsageBucket(
            source: .opencode, scope: "call:tmrw", model: "gpt-5", kind: .call,
            start: tomorrow.addingTimeInterval(100),
            input: 888, inputReported: true, cachedInput: nil, output: 2, reasoning: 0, total: nil, complete: true
        )
        XCTAssertEqual(store.saveUsage([todayBucket, yesterdayBucket, tomorrowBucket]), 3)

        let todayTotal = store.todayUsageTotal(now: now, calendar: calendar)
        XCTAssertEqual(todayTotal.dayStart, todayStart)
        XCTAssertEqual(todayTotal.count, 1)
        XCTAssertEqual(todayTotal.input, 400)
        XCTAssertEqual(todayTotal.cachedInput, 100)
        XCTAssertEqual(todayTotal.output, 200)
        XCTAssertEqual(todayTotal.total, 600)

        // saveSpeedSamplesCommit idempotency: first (true, 1), second (true, 0)
        let speedSample = SpeedHistorySample(
            source: .antigravity, sampleID: "ag-1", completedAt: now,
            output: 120, duration: 2.0, speed: 60, basis: .e2e, model: "gemini", firstToken: 0.3
        )
        let firstCommit = store.saveSpeedSamplesCommit([speedSample])
        XCTAssertTrue(firstCommit.committed)
        XCTAssertEqual(firstCommit.inserted, 1)
        let duplicateCommit = store.saveSpeedSamplesCommit([speedSample])
        XCTAssertTrue(duplicateCommit.committed)
        XCTAssertEqual(duplicateCommit.inserted, 0)

        // saveSpeedCommit atomic write of samples + checkpoint
        let backfillSample = SpeedHistorySample(
            source: .codex, sampleID: "bf-1", completedAt: yesterday,
            output: 150, duration: 3.0, speed: 50, basis: .stream, model: "gpt-5", firstToken: 0.4
        )
        let cp1 = IngestCheckpoint(source: "codex-speed", location: "/logs/a.jsonl",
                                   progress: "100", parserVersion: "1", complete: true, updatedAt: yesterday)
        let cp2 = IngestCheckpoint(source: "codex-speed", location: "/logs/b.jsonl",
                                   progress: "50", parserVersion: "1", complete: false, updatedAt: now)
        let cp3 = IngestCheckpoint(source: "claude", location: "/logs/c.jsonl",
                                   progress: "200", parserVersion: "1", complete: true, updatedAt: now)
        XCTAssertTrue(store.saveSpeedCommit([backfillSample], checkpoint: cp1))
        XCTAssertTrue(store.saveSpeedCommit([], checkpoint: cp2))
        XCTAssertTrue(store.saveUsageCommit([], checkpoint: cp3))

        // checkpoints(source:) batch fetch
        let codexSpeedCPs = store.checkpoints(source: "codex-speed")
        XCTAssertEqual(codexSpeedCPs.count, 2)
        XCTAssertEqual(codexSpeedCPs["/logs/a.jsonl"]?.complete, true)
        XCTAssertEqual(codexSpeedCPs["/logs/b.jsonl"]?.complete, false)
        XCTAssertEqual(store.checkpoints(source: "missing").count, 0)

        // checkpointSummaries()
        let summaries = store.checkpointSummaries()
        XCTAssertEqual(summaries.count, 2)
        XCTAssertEqual(summaries[0].source, "claude")
        XCTAssertEqual(summaries[0].totalCount, 1)
        XCTAssertEqual(summaries[0].completeCount, 1)
        XCTAssertEqual(summaries[0].incompleteCount, 0)
        XCTAssertEqual(summaries[1].source, "codex-speed")
        XCTAssertEqual(summaries[1].totalCount, 2)
        XCTAssertEqual(summaries[1].completeCount, 1)
        XCTAssertEqual(summaries[1].incompleteCount, 1)
        XCTAssertNotNil(summaries[1].latestUpdatedAt)

        // availableSources()
        let available = store.availableSources()
        XCTAssertEqual(available.speed, [.antigravity, .codex])
        XCTAssertEqual(available.usage, [.claude, .codex, .opencode])
        XCTAssertEqual(available.all, [.antigravity, .claude, .codex, .opencode])

        // databaseStats()
        let stats = store.databaseStats()
        XCTAssertEqual(stats.path, store.path)
        XCTAssertGreaterThan(stats.mainFileBytes, 0)
        XCTAssertEqual(stats.totalBytes, stats.mainFileBytes + stats.walFileBytes + stats.shmFileBytes)
        XCTAssertEqual(stats.speedSampleCount, 2)
        XCTAssertEqual(stats.usageBucketCount, 3)
        XCTAssertEqual(stats.checkpointCount, 3)
        XCTAssertNotNil(stats.earliestSpeedAt)
        XCTAssertNotNil(stats.latestSpeedAt)
        XCTAssertNotNil(stats.earliestUsageAt)
        XCTAssertNotNil(stats.latestUsageAt)
        // Empty DB queries return clean empty/zero results without crashing
        let emptyDir = makeTempDirectory("TokSpeedEmpty")
        defer { try? FileManager.default.removeItem(at: emptyDir) }
        let emptyStore = makeStore(in: emptyDir)
        XCTAssertEqual(emptyStore.usageSummary(), .empty)
        XCTAssertEqual(emptyStore.usageDaily(), [])
        XCTAssertEqual(emptyStore.usageDailyBreakdown(groupBy: .source), [])
        XCTAssertEqual(emptyStore.usageBySource(), [])
        XCTAssertEqual(emptyStore.speedSummary(), .empty)
        XCTAssertEqual(emptyStore.speedDaily(), [])
        XCTAssertEqual(emptyStore.speedComparison(), [])
        XCTAssertEqual(emptyStore.availableSources(), .empty)
        XCTAssertEqual(emptyStore.checkpointSummaries(), [])
        let emptyToday = emptyStore.todayUsageTotal(now: now, calendar: calendar)
        XCTAssertEqual(emptyToday.count, 0)
        XCTAssertNil(emptyToday.input)
        XCTAssertNil(emptyToday.cachedInput)
        XCTAssertEqual(emptyToday.total, 0)
        let emptyStats = emptyStore.databaseStats()
        XCTAssertEqual(emptyStats.speedSampleCount, 0)
        XCTAssertEqual(emptyStats.usageBucketCount, 0)
        XCTAssertEqual(emptyStats.checkpointCount, 0)
        XCTAssertNil(emptyStats.earliestSpeedAt)
        XCTAssertNil(emptyStats.latestUsageAt)

        // Verify saveSpeedCommitCount reports real newly inserted rows & advances checkpoint on deduped rewrites
        let updatedCP1 = IngestCheckpoint(source: "codex-speed", location: "/logs/a.jsonl",
                                          progress: "256", parserVersion: "1", complete: true, updatedAt: now)
        let dupCommit = store.saveSpeedCommitCount([backfillSample], checkpoint: updatedCP1)
        XCTAssertTrue(dupCommit.committed)
        XCTAssertEqual(dupCommit.inserted, 0)
        XCTAssertEqual(store.checkpoint(source: "codex-speed", location: "/logs/a.jsonl")?.progress, "256")
        XCTAssertEqual(store.speedSamples().count, 2)

        let freshBackfillSample = SpeedHistorySample(
            source: .codex, sampleID: "bf-2", completedAt: now,
            output: 180, duration: 3.0, speed: 60, basis: .stream, model: "gpt-5", firstToken: 0.3
        )
        let updatedCP2 = IngestCheckpoint(source: "codex-speed", location: "/logs/a.jsonl",
                                          progress: "512", parserVersion: "1", complete: true, updatedAt: now)
        let mixedCommit = store.saveSpeedCommitCount([backfillSample, freshBackfillSample], checkpoint: updatedCP2)
        XCTAssertTrue(mixedCommit.committed)
        XCTAssertEqual(mixedCommit.inserted, 1)
        XCTAssertEqual(store.speedSamples().count, 3)

        // Verify WAL/SHM file sizes are reflected in databaseStats while a live reader holds a WAL snapshot
        var readerDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open(store.path, &readerDB), SQLITE_OK)
        defer { if let readerDB { sqlite3_close_v2(readerDB) } }
        XCTAssertEqual(sqlite3_exec(readerDB, "BEGIN; SELECT COUNT(*) FROM speed_samples;", nil, nil, nil), SQLITE_OK)
        let extraSample = SpeedHistorySample(
            source: .hermes, sampleID: "wal-1", completedAt: now,
            output: 90, duration: 1.5, speed: 60, basis: .log, model: "gpt-5"
        )
        XCTAssertTrue(store.saveSpeedSamplesCommit([extraSample]).committed)
        let statsWithWAL = store.databaseStats()
        XCTAssertGreaterThan(statsWithWAL.walFileBytes, 0)
        XCTAssertGreaterThan(statsWithWAL.shmFileBytes, 0)
        XCTAssertEqual(statsWithWAL.totalBytes,
                       statsWithWAL.mainFileBytes + statsWithWAL.walFileBytes + statsWithWAL.shmFileBytes)
        _ = sqlite3_exec(readerDB, "END;", nil, nil, nil)

        // Verify unwritable path reports committed == false
        let badPath = dir.appendingPathComponent("not-a-dir").path
        try Data("blocker".utf8).write(to: URL(fileURLWithPath: badPath))
        let unwritableStore = HistoryStore(path: (badPath as NSString).appendingPathComponent("history.sqlite"))
        let failedCommit = unwritableStore.saveSpeedSamplesCommit([speedSample])
        XCTAssertFalse(failedCommit.committed)
        XCTAssertEqual(failedCommit.inserted, 0)
        XCTAssertFalse(unwritableStore.saveSpeedCommit([speedSample], checkpoint: cp1))
        let failedCountCommit = unwritableStore.saveSpeedCommitCount([speedSample], checkpoint: cp1)
        XCTAssertFalse(failedCountCommit.committed)
        XCTAssertEqual(failedCountCommit.inserted, 0)
    }

    func testReadAsyncDeliveryAndCancellation() {
        let dir = makeTempDirectory("TokSpeedReadAsync")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = makeStore(in: dir)

        // 1) Pre-cancelled never executes work or completion
        var preWorkRan = false
        var preCompletionRan = false
        store.readAsync(
            isCancelled: { true },
            { _ -> Int in
                preWorkRan = true
                return 1
            },
            completion: { _ in preCompletionRan = true }
        )

        // 2) Queued cancellation: cancelled while waiting in readQueue before work starts
        let gate = DispatchSemaphore(value: 0)
        let queuedLock = NSLock()
        var queuedCancelled = false
        var queuedWorkRan = false
        var queuedCompletionRan = false
        store.readQueue.async { gate.wait() }
        store.readAsync(
            isCancelled: {
                queuedLock.lock()
                defer { queuedLock.unlock() }
                return queuedCancelled
            },
            { _ -> Int in
                queuedWorkRan = true
                return 7
            },
            completion: { _ in queuedCompletionRan = true }
        )
        queuedLock.lock()
        queuedCancelled = true
        queuedLock.unlock()
        gate.signal()

        // 3) Mid-flight cancellation skips completion
        let cancelLock = NSLock()
        var cancelled = false
        let isCancelled = {
            cancelLock.lock()
            defer { cancelLock.unlock() }
            return cancelled
        }
        var midCompletionRan = false
        let midWorkRan = expectation(description: "mid-flight work executed")
        store.readAsync(
            isCancelled: isCancelled,
            { _ -> Int in
                cancelLock.lock()
                cancelled = true
                cancelLock.unlock()
                midWorkRan.fulfill()
                return 42
            },
            completion: { _ in midCompletionRan = true }
        )

        // 4) Normal delivery runs work off main thread and delivers on main thread
        let completed = expectation(description: "normal readAsync completed")
        var workOnMainThread = true
        var deliveredOnMainThread = false
        var deliveredCount = -1
        store.readAsync({ s -> Int in
            workOnMainThread = Thread.isMainThread
            return s.usageSummary().count
        }, completion: { count in
            deliveredOnMainThread = Thread.isMainThread
            deliveredCount = count
            completed.fulfill()
        })

        wait(for: [midWorkRan, completed], timeout: 3.0)
        // Drain main queue once more to confirm cancelled completions never fired.
        let drain = expectation(description: "drain main")
        DispatchQueue.main.async { drain.fulfill() }
        wait(for: [drain], timeout: 1.0)

        XCTAssertFalse(preWorkRan)
        XCTAssertFalse(preCompletionRan)
        XCTAssertFalse(queuedWorkRan)
        XCTAssertFalse(queuedCompletionRan)
        XCTAssertFalse(midCompletionRan)
        XCTAssertFalse(workOnMainThread)
        XCTAssertTrue(deliveredOnMainThread)
        XCTAssertEqual(deliveredCount, 0)
    }

    // MARK: - 7. HistoryWindowController Compatibility Shim

    @MainActor
    func testHistoryWindowControllerShimConfigureAndDisplayedTools() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        let dir = makeTempDirectory("TokSpeedHistoryShim")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = makeStore(in: dir)

        let bucket = UsageBucket(
            source: .opencode, scope: "call:shim-1", model: "m-shim", kind: .call, start: Date(),
            input: 100, inputReported: true, cachedInput: nil, output: 50, reasoning: 0, total: nil, complete: true
        )
        XCTAssertEqual(store.saveUsage([bucket]), 1)

        let controller = HistoryWindowController(store: store, installedSourcesProvider: { [.codex] })
        XCTAssertEqual(controller.displayedTools, [.codex])

        // Wait for async reload to merge available store sources (.opencode) with installed (.codex)
        let merged = expectation(description: "displayedTools merges installed and store sources")
        let deadline = Date().addingTimeInterval(3)
        Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { timer in
            if controller.displayedTools == [.codex, .opencode] || Date() > deadline {
                timer.invalidate()
                merged.fulfill()
            }
        }
        wait(for: [merged], timeout: 4)
        XCTAssertEqual(controller.displayedTools, [.codex, .opencode])

        controller.configure(page: .usage, range: .today, source: .claude)
        XCTAssertEqual(controller.selectedPage, .usage)
        XCTAssertEqual(controller.selectedRange, .today)
        XCTAssertEqual(controller.selectedSource, .claude)
        XCTAssertTrue(controller.displayedTools.contains(.claude))

        controller.configure(source: .auto)
        XCTAssertNil(controller.selectedSource)

        controller.open(page: .speed, range: .month, source: .codex, sender: nil)
        XCTAssertEqual(controller.selectedPage, .speed)
        XCTAssertEqual(controller.selectedRange, .month)
        XCTAssertEqual(controller.selectedSource, .codex)
        controller.window?.close()
    }
}
