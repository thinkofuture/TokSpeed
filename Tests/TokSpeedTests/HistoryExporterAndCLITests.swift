import Foundation
@testable import TokSpeedApp
import XCTest

final class HistoryExporterAndCLITests: XCTestCase {

    // MARK: - Helpers

    private func makeTempDir(_ prefix: String = "tokspeed-export-cli-tests") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeLocalCalendar() -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone.current
        return cal
    }

    private func parseRFC4180CSV(_ text: String) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var inQuotes = false
        let chars = Array(text)
        var i = 0

        while i < chars.count {
            let ch = chars[i]
            if inQuotes {
                if ch == "\"" {
                    if i + 1 < chars.count && chars[i + 1] == "\"" {
                        field.append("\"")
                        i += 2
                        continue
                    }
                    inQuotes = false
                    i += 1
                    continue
                }
                field.append(ch)
                i += 1
            } else {
                if ch == "\"" && field.isEmpty {
                    inQuotes = true
                    i += 1
                } else if ch == "," {
                    row.append(field)
                    field = ""
                    i += 1
                } else if ch == "\r" {
                    if i + 1 < chars.count && chars[i + 1] == "\n" {
                        i += 2
                    } else {
                        i += 1
                    }
                    row.append(field)
                    field = ""
                    rows.append(row)
                    row = []
                } else if ch == "\n" {
                    row.append(field)
                    field = ""
                    rows.append(row)
                    row = []
                    i += 1
                } else {
                    field.append(ch)
                    i += 1
                }
            }
        }
        if !field.isEmpty || !row.isEmpty {
            row.append(field)
            rows.append(row)
        }
        return rows
    }

    private func runCLI(
        _ args: [String],
        defaultStorePath: String,
        defaultPricingPath: String? = nil,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> (code: Int32?, stdout: String, stderr: String) {
        var outChunks: [String] = []
        var errChunks: [String] = []
        let code = CLI.runAnalytics(
            arguments: args,
            defaultStorePath: defaultStorePath,
            defaultPricingPath: defaultPricingPath,
            now: now,
            calendar: calendar,
            stdout: { outChunks.append($0) },
            stderr: { errChunks.append($0) }
        )
        return (code, outChunks.joined(separator: "\n"), errChunks.joined(separator: "\n"))
    }

    private func locateCompiledBinary() -> URL? {
        let fm = FileManager.default
        if let bundlePath = ProcessInfo.processInfo.environment["TOKSPEED_TEST_APP_BUNDLE"] {
            let candidate = URL(fileURLWithPath: bundlePath)
                .appendingPathComponent("Contents/MacOS/TokSpeed")
            if fm.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        let testBundleDir = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let sibling = testBundleDir.appendingPathComponent("TokSpeed")
        if fm.isExecutableFile(atPath: sibling.path) {
            return sibling
        }
        return nil
    }

    // MARK: - 1. PricingCatalog.summarize(costGroups:) vs summarize(buckets:) Parity

    func testPricingCatalogSummarizeCostGroupsMatchesBucketsAcrossAccountingModes() throws {
        let dir = try makeTempDir("tokspeed-cost-parity")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = HistoryStore(path: dir.appendingPathComponent("history.sqlite").path)

        let cal = makeLocalCalendar()
        let day1 = cal.date(from: DateComponents(year: 2026, month: 4, day: 10, hour: 11, minute: 0))!
        let day2 = cal.date(from: DateComponents(year: 2026, month: 4, day: 11, hour: 15, minute: 0))!

        // Distinct non-equal rates for input/cache/output/reasoning so any double-counting
        // or misclassified token component immediately breaks mathematical equality.
        let catalog = PricingCatalog(
            config: PricingConfigFile(
                models: [
                    "claude-sonnet-4-5": ModelPricing(
                        inputPerMillion: 3.0,
                        cacheReadPerMillion: 0.3,
                        outputPerMillion: 15.0,
                        reasoningPerMillion: 22.0
                    ),
                    "gpt-5": ModelPricing(
                        inputPerMillion: 2.0,
                        cacheReadPerMillion: 0.2,
                        outputPerMillion: 10.0,
                        reasoningPerMillion: 18.0
                    ),
                    "gemini-2.5-pro": ModelPricing(
                        inputPerMillion: 1.25,
                        cacheReadPerMillion: 0.125,
                        outputPerMillion: 10.0,
                        reasoningPerMillion: 14.0
                    )
                ]
            )
        )

        let buckets: [UsageBucket] = [
            // 1. Claude (separateFromInput + includedInOutput) — priced
            UsageBucket(
                source: .claude, scope: "c1", model: "claude-sonnet-4-5", kind: .call, start: day1,
                input: 200_000, inputReported: true, cachedInput: 500_000, output: 100_000, reasoning: 40_000,
                total: nil, complete: true, project: "/Users/alice/work/alpha"
            ),
            UsageBucket(
                source: .claude, scope: "c2", model: "claude-sonnet-4-5", kind: .call, start: day1.addingTimeInterval(60),
                input: 100_000, inputReported: true, cachedInput: 300_000, output: 50_000, reasoning: 10_000,
                total: nil, complete: true, project: "/Users/alice/work/alpha"
            ),
            // 2. Codex (includedInInput + includedInOutput) — priced
            UsageBucket(
                source: .codex, scope: "x1", model: "gpt-5", kind: .call, start: day1.addingTimeInterval(120),
                input: 1_000_000, inputReported: true, cachedInput: 700_000, output: 400_000, reasoning: 150_000,
                total: 1_400_000, complete: true, project: "/Users/alice/work/alpha"
            ),
            // 3. OpenCode (separateFromInput + separateFromOutput) — priced
            UsageBucket(
                source: .opencode, scope: "o1", model: "claude-sonnet-4-5", kind: .call, start: day2,
                input: 300_000, inputReported: true, cachedInput: 200_000, output: 120_000, reasoning: 80_000,
                total: nil, complete: true, project: "/Users/alice/work/beta"
            ),
            // 4. Antigravity (separateFromInput + separateFromOutput + inputReported == false) — priced
            UsageBucket(
                source: .antigravity, scope: "a1", model: "gemini-2.5-pro", kind: .call, start: day2.addingTimeInterval(60),
                input: 0, inputReported: false, cachedInput: 100_000, output: 200_000, reasoning: 50_000,
                total: nil, complete: true, project: "/Users/alice/work/beta"
            ),
            // 5. LM Studio — unpriced (even when model name exists in built-in cloud catalog)
            UsageBucket(
                source: .lmstudio, scope: "l1", model: "qwen2.5-coder", kind: .call, start: day2.addingTimeInterval(120),
                input: 800_000, inputReported: true, cachedInput: nil, output: 200_000, reasoning: 0,
                total: 1_000_000, complete: true, project: "/Users/alice/work/local-llm"
            ),
            // 6. OpenCode :free route — unpriced
            UsageBucket(
                source: .opencode, scope: "o-free", model: "deepseek/deepseek-r1:free", kind: .call,
                start: day2.addingTimeInterval(180),
                input: 400_000, inputReported: true, cachedInput: 100_000, output: 100_000, reasoning: 20_000,
                total: nil, complete: true, project: nil
            ),
            // 7. Cursor unknown model — unpriced & unclassified
            UsageBucket(
                source: .cursor, scope: "u1", model: "unknown", kind: .call,
                start: day2.addingTimeInterval(240),
                input: 250_000, inputReported: true, cachedInput: nil, output: 50_000, reasoning: 0,
                total: 300_000, complete: true, project: nil
            )
        ]

        XCTAssertEqual(store.saveUsage(buckets), buckets.count)

        let storedBuckets = store.usageBuckets()
        let bucketSummary = catalog.summarize(buckets: storedBuckets)
        let groupsNone = store.usageCostGroups(groupBy: .none)
        let groupSummary = catalog.summarize(costGroups: groupsNone)

        XCTAssertNotNil(bucketSummary.estimatedUSD)
        XCTAssertNotNil(groupSummary.estimatedUSD)
        XCTAssertEqual(groupSummary.estimatedUSD ?? -1, bucketSummary.estimatedUSD ?? -2, accuracy: 1e-9)
        XCTAssertEqual(groupSummary.pricedCount, bucketSummary.pricedCount)
        XCTAssertEqual(groupSummary.unpricedCount, bucketSummary.unpricedCount)
        XCTAssertEqual(groupSummary.totalCount, buckets.count)
        XCTAssertEqual(groupSummary.pricedTokens, bucketSummary.pricedTokens)
        XCTAssertEqual(groupSummary.unpricedTokens, bucketSummary.unpricedTokens)
        XCTAssertEqual(groupSummary.totalTokens, bucketSummary.totalTokens)
        XCTAssertEqual(groupSummary.unpricedShare, bucketSummary.unpricedShare, accuracy: 1e-12)

        // summarizeByGroup(.source) matches per-source bucket summaries
        let bySourceMap = catalog.summarizeByGroup(costGroups: store.usageCostGroups(groupBy: .source))
        for source in [SourceMode.claude, .codex, .opencode, .antigravity, .lmstudio, .cursor] {
            let expected = catalog.summarize(buckets: storedBuckets.filter { $0.source == source })
            let actual = try XCTUnwrap(bySourceMap[source.rawValue], "Missing source group \(source.rawValue)")
            XCTAssertEqual(actual.pricedCount, expected.pricedCount)
            XCTAssertEqual(actual.unpricedCount, expected.unpricedCount)
            XCTAssertEqual(actual.pricedTokens, expected.pricedTokens)
            XCTAssertEqual(actual.unpricedTokens, expected.unpricedTokens)
            XCTAssertEqual(actual.unpricedShare, expected.unpricedShare, accuracy: 1e-12)
            if let expectedUSD = expected.estimatedUSD {
                XCTAssertEqual(actual.estimatedUSD ?? -1, expectedUSD, accuracy: 1e-9)
            } else {
                XCTAssertNil(actual.estimatedUSD, "Unpriced source \(source.rawValue) must remain nil, never $0")
            }
        }
        // LM Studio and Cursor(unknown) MUST have estimatedUSD == nil
        XCTAssertNil(bySourceMap["lmstudio"]?.estimatedUSD)
        XCTAssertEqual(bySourceMap["lmstudio"]?.unpricedShare ?? -1, 1.0, accuracy: 1e-9)
        XCTAssertNil(bySourceMap["cursor"]?.estimatedUSD)

        // summarizeByGroup(.project) includes unclassified under ""
        let byProjectMap = catalog.summarizeByGroup(costGroups: store.usageCostGroups(groupBy: .project))
        XCTAssertNil(byProjectMap[""]?.estimatedUSD)
        XCTAssertEqual(byProjectMap[""]?.unpricedCount, 2)
        XCTAssertNil(byProjectMap["/Users/alice/work/local-llm"]?.estimatedUSD)
        let alphaExpected = catalog.summarize(buckets: storedBuckets.filter { $0.project == "/Users/alice/work/alpha" })
        let alphaActual = try XCTUnwrap(byProjectMap["/Users/alice/work/alpha"])
        XCTAssertEqual(alphaActual.estimatedUSD ?? -1, alphaExpected.estimatedUSD ?? -2, accuracy: 1e-9)
        XCTAssertEqual(alphaActual.pricedTokens, alphaExpected.pricedTokens)
        XCTAssertEqual(alphaActual.unpricedTokens, alphaExpected.unpricedTokens)
        XCTAssertEqual(alphaActual.unpricedShare, alphaExpected.unpricedShare, accuracy: 1e-12)

        // summarizeByGroup(.day)
        let byDayMap = catalog.summarizeByGroup(costGroups: store.usageCostGroups(groupBy: .day))
        XCTAssertEqual(Set(byDayMap.keys), ["2026-04-10", "2026-04-11"])
        let day1Expected = catalog.summarize(buckets: storedBuckets.filter { cal.isDate($0.start, inSameDayAs: day1) })
        let day1Actual = try XCTUnwrap(byDayMap["2026-04-10"])
        XCTAssertEqual(day1Actual.estimatedUSD ?? -1, day1Expected.estimatedUSD ?? -2, accuracy: 1e-9)
        XCTAssertEqual(day1Actual.pricedTokens, day1Expected.pricedTokens)
        XCTAssertEqual(day1Actual.unpricedTokens, day1Expected.unpricedTokens)
        XCTAssertEqual(day1Actual.unpricedShare, day1Expected.unpricedShare, accuracy: 1e-12)

        // Also verify parity under the default built-in PricingCatalog()
        let builtinCatalog = PricingCatalog()
        let builtinBucketSummary = builtinCatalog.summarize(buckets: storedBuckets)
        let builtinGroupSummary = builtinCatalog.summarize(costGroups: groupsNone)
        XCTAssertEqual(builtinGroupSummary.estimatedUSD ?? -1, builtinBucketSummary.estimatedUSD ?? -2, accuracy: 1e-9)
        XCTAssertEqual(builtinGroupSummary.pricedCount, builtinBucketSummary.pricedCount)
        XCTAssertEqual(builtinGroupSummary.unpricedCount, builtinBucketSummary.unpricedCount)
        XCTAssertEqual(builtinGroupSummary.pricedTokens, builtinBucketSummary.pricedTokens)
        XCTAssertEqual(builtinGroupSummary.unpricedTokens, builtinBucketSummary.unpricedTokens)
        XCTAssertEqual(builtinGroupSummary.unpricedShare, builtinBucketSummary.unpricedShare, accuracy: 1e-12)

        // Empty inputs
        XCTAssertEqual(catalog.summarize(costGroups: []), .empty)
        XCTAssertTrue(catalog.summarizeByGroup(costGroups: []).isEmpty)
    }

    func testEmptyStoreExportsAndDefaultMissingStoreDoesNotCreateFile() throws {
        let dir = try makeTempDir("tokspeed-empty-export")
        defer { try? FileManager.default.removeItem(at: dir) }
        let missingDefaultPath = dir.appendingPathComponent("never-created/history.sqlite").path
        let now = Date(timeIntervalSince1970: 1_776_000_000)

        // Default missing store succeeds with empty JSON without creating files on disk
        let emptyCLI = runCLI(["--summary", "--json"], defaultStorePath: missingDefaultPath, now: now)
        XCTAssertEqual(emptyCLI.code, 0)
        XCTAssertTrue(emptyCLI.stderr.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingDefaultPath))
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(emptyCLI.stdout.utf8)) as? [String: Any])
        let topSummary = try XCTUnwrap(obj["summary"] as? [String: Any])
        let usage = try XCTUnwrap(topSummary["usage"] as? [String: Any])
        let cost = try XCTUnwrap(usage["costEstimate"] as? [String: Any])
        XCTAssertEqual((usage["count"] as? NSNumber)?.intValue, 0)
        XCTAssertTrue(cost["estimatedCost"] is NSNull)
        XCTAssertTrue(cost["estimatedUSD"] is NSNull)
        XCTAssertEqual(cost["pricingStatus"] as? String, "empty")

        // Empty store CSV headers & Markdown empty states
        let emptyStore = HistoryStore(path: dir.appendingPathComponent("empty.sqlite").path)
        XCTAssertEqual(
            HistoryExporter.exportUsageCSV(store: emptyStore, query: UsageQuery(), pricing: PricingCatalog()),
            HistoryExporter.usageCSVHeader + "\n"
        )
        XCTAssertEqual(
            HistoryExporter.exportSpeedCSV(store: emptyStore, query: SpeedHistoryQuery()),
            HistoryExporter.speedCSVHeader + "\n"
        )
        let emptyMD = HistoryExporter.exportSummaryMarkdown(
            store: emptyStore, usageQuery: UsageQuery(), speedQuery: SpeedHistoryQuery(),
            range: .today, pricing: PricingCatalog()
        )
        XCTAssertTrue(emptyMD.contains("No usage records found"))
        XCTAssertTrue(emptyMD.contains("No speed samples recorded"))
        XCTAssertFalse(emptyMD.contains("| $0.00 |"))
    }

    // MARK: - 2. CSV Export (>250 rows, RFC 4180, Formula Injection, Missing Values, Redaction)

    func testUsageAndSpeedCSVFullExportNoTruncationRFCEscapingFormulaInjectionAndRedaction() throws {
        let dir = try makeTempDir("tokspeed-csv")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = HistoryStore(path: dir.appendingPathComponent("history.sqlite").path)
        let catalog = PricingCatalog()
        let baseTime = Date(timeIntervalSince1970: 1_776_000_000)

        var usageBuckets: [UsageBucket] = []
        for i in 0..<260 {
            usageBuckets.append(UsageBucket(
                source: .codex,
                scope: "call:\(i)",
                model: "gpt-5",
                kind: .call,
                start: baseTime.addingTimeInterval(Double(i)),
                input: 1_000,
                inputReported: true,
                cachedInput: 400,
                output: 200,
                reasoning: 50,
                total: 1_200,
                complete: true,
                project: "/Users/secretuser/work/tokspeed"
            ))
        }

        // Edge-case buckets for formula injection, RFC 4180 escaping, missing fields, unpriced
        let edgeBuckets: [UsageBucket] = [
            UsageBucket(
                source: .antigravity,
                scope: "=CMD('calc'),\"quoted\"\nline2",
                model: "+1+1",
                kind: .call,
                start: baseTime.addingTimeInterval(300),
                input: 0,
                inputReported: false,
                cachedInput: nil,
                output: 350,
                reasoning: 100,
                total: nil,
                complete: true,
                project: nil
            ),
            UsageBucket(
                source: .lmstudio,
                scope: "@SUM(A1:A2)",
                model: "-2+3,model",
                kind: .call,
                start: baseTime.addingTimeInterval(301),
                input: 500,
                inputReported: true,
                cachedInput: nil,
                output: 120,
                reasoning: 0,
                total: 620,
                complete: true,
                project: "/Users/secretuser/work/=evilrepo"
            ),
            UsageBucket(
                source: .claude,
                scope: "\t=tab_inject",
                model: "\r\n=crlf_inject",
                kind: .call,
                start: baseTime.addingTimeInterval(302),
                input: 100,
                inputReported: true,
                cachedInput: 50,
                output: 80,
                reasoning: 0,
                total: nil,
                complete: true,
                project: "/Users/secretuser/work/quoted\"repo,name"
            )
        ]
        usageBuckets.append(contentsOf: edgeBuckets)
        XCTAssertEqual(store.saveUsage(usageBuckets), 263)

        // Export WITH redaction (default)
        let redactedCSV = HistoryExporter.exportUsageCSV(
            store: store,
            query: UsageQuery(),
            pricing: catalog,
            options: HistoryExportOptions(redactProjectPaths: true, now: baseTime.addingTimeInterval(500))
        )
        XCTAssertFalse(redactedCSV.contains("/Users/"), "Redacted CSV must never leak /Users/ path")
        XCTAssertFalse(redactedCSV.contains("secretuser"), "Redacted CSV must never leak OS username")

        let redactedRows = parseRFC4180CSV(redactedCSV)
        XCTAssertEqual(redactedRows.count, 264, "Must export header + all 263 rows without 200-row truncation")
        XCTAssertEqual(
            redactedRows[0],
            ["timestamp", "source", "project", "model", "scope", "input_tokens", "input_reported",
             "cached_input_tokens", "output_tokens", "reasoning_tokens", "total_tokens",
             "estimated_cost", "currency", "pricing_status"]
        )
        XCTAssertTrue(redactedRows.allSatisfy { $0.count == 14 })

        // Row 1 is newest (t + 302): tab/crlf formula injection + RFC 4180 quotes/commas in project
        let rowNewest = redactedRows[1]
        XCTAssertEqual(rowNewest[1], "claude")
        XCTAssertEqual(rowNewest[2], "quoted\"repo,name")
        XCTAssertEqual(rowNewest[3], "'\r\n=crlf_inject")
        XCTAssertEqual(rowNewest[4], "'\t=tab_inject")
        XCTAssertEqual(rowNewest[11], "", "Unpriced custom/injected model must export empty estimated_cost")
        XCTAssertEqual(rowNewest[13], "unpriced")

        // Row 2 is t + 301: LM Studio unpriced, redacted repo starts with '=' -> formula neutralized AFTER redaction!
        let rowLM = redactedRows[2]
        XCTAssertEqual(rowLM[1], "lmstudio")
        XCTAssertEqual(rowLM[2], "'=evilrepo", "Redacted basename starting with '=' must be formula-neutralized")
        XCTAssertEqual(rowLM[3], "'-2+3,model")
        XCTAssertEqual(rowLM[4], "'@SUM(A1:A2)")
        XCTAssertEqual(rowLM[7], "", "Nil cachedInput must be empty string")
        XCTAssertEqual(rowLM[11], "", "LM Studio unpriced cost must be empty string, never 0")
        XCTAssertEqual(rowLM[13], "unpriced")

        // Row 3 is t + 300: inputReported == false, project == nil, cachedInput == nil, formula + quotes + newline
        let rowMissing = redactedRows[3]
        XCTAssertEqual(rowMissing[1], "antigravity")
        XCTAssertEqual(rowMissing[2], "", "Nil project must be empty string")
        XCTAssertEqual(rowMissing[3], "'+1+1")
        XCTAssertEqual(rowMissing[4], "'=CMD('calc'),\"quoted\"\nline2")
        XCTAssertEqual(rowMissing[5], "", "inputReported == false must export empty input_tokens")
        XCTAssertEqual(rowMissing[6], "false")
        XCTAssertEqual(rowMissing[7], "")
        XCTAssertEqual(rowMissing[11], "")
        XCTAssertEqual(rowMissing[13], "unpriced")

        // Row 4 is priced Codex bucket (t + 259, descending order check!)
        let rowPriced = redactedRows[4]
        XCTAssertEqual(rowPriced[1], "codex")
        XCTAssertEqual(rowPriced[2], "tokspeed")
        XCTAssertEqual(rowPriced[3], "gpt-5")
        XCTAssertEqual(rowPriced[4], "call:259")
        XCTAssertEqual(rowPriced[12], "USD")
        XCTAssertEqual(rowPriced[13], "priced")
        let parsedCost = try XCTUnwrap(Double(rowPriced[11]))
        XCTAssertGreaterThan(parsedCost, 0)

        // Export WITHOUT redaction preserves full normalized path
        let unredactedCSV = HistoryExporter.exportUsageCSV(
            store: store,
            query: UsageQuery(),
            pricing: catalog,
            options: HistoryExportOptions(redactProjectPaths: false, now: baseTime.addingTimeInterval(500))
        )
        XCTAssertTrue(unredactedCSV.contains("/Users/secretuser/work/tokspeed"))
        let unredactedRows = parseRFC4180CSV(unredactedCSV)
        XCTAssertEqual(unredactedRows[4][2], "/Users/secretuser/work/tokspeed")

        // Speed CSV: >250 rows + missing TTFT + formula injection
        var speedSamples: [SpeedHistorySample] = []
        for i in 0..<255 {
            speedSamples.append(SpeedHistorySample(
                source: .codex,
                sampleID: "s-\(i)",
                completedAt: baseTime.addingTimeInterval(Double(i)),
                output: 120,
                duration: 2.0,
                speed: 60.0,
                basis: .stream,
                model: "gpt-5",
                firstToken: i.isMultiple(of: 2) ? 0.45 : nil
            ))
        }
        speedSamples.append(SpeedHistorySample(
            source: .cursor,
            sampleID: "=sample,\"id\"\n2",
            completedAt: baseTime.addingTimeInterval(500),
            output: 90,
            duration: 4.5,
            speed: 20.0,
            basis: .turn,
            model: "@bad,model",
            firstToken: nil
        ))
        XCTAssertEqual(store.saveSpeedSamples(speedSamples), 256)

        let speedCSV = HistoryExporter.exportSpeedCSV(store: store, query: SpeedHistoryQuery())
        let speedRows = parseRFC4180CSV(speedCSV)
        XCTAssertEqual(speedRows.count, 257, "Must export header + all 256 speed samples without truncation")
        XCTAssertEqual(
            speedRows[0],
            ["timestamp", "source", "model", "basis", "basis_group", "speed_tps",
             "output_tokens", "duration_seconds", "ttft_seconds", "sample_id"]
        )
        XCTAssertTrue(speedRows.allSatisfy { $0.count == 10 })

        let newestSpeed = speedRows[1]
        XCTAssertEqual(newestSpeed[1], "cursor")
        XCTAssertEqual(newestSpeed[2], "'@bad,model")
        XCTAssertEqual(newestSpeed[3], "turn")
        XCTAssertEqual(newestSpeed[4], "wholeTurn")
        XCTAssertEqual(newestSpeed[8], "", "Missing firstToken must export empty string")
        XCTAssertEqual(newestSpeed[9], "'=sample,\"id\"\n2")

        // t + 254 (even) has ttft = 0.45; t + 253 (odd) has nil ttft
        XCTAssertEqual(speedRows[2][8], "0.4500")
        XCTAssertEqual(speedRows[3][8], "")
    }

    // MARK: - 3. JSON Export & CLI --json Parity, Basis Separation, Custom CNY, Null Honesty

    func testJSONExportAndCLIJSONParityBasisSeparationCustomCNYAndNullHonesty() throws {
        let dir = try makeTempDir("tokspeed-json-cli")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbPath = dir.appendingPathComponent("history.sqlite").path
        let store = HistoryStore(path: dbPath)

        let cal = makeLocalCalendar()
        let now = cal.date(from: DateComponents(year: 2026, month: 4, day: 12, hour: 14, minute: 0))!
        let yesterday = cal.date(byAdding: .day, value: -1, to: now)!
        let tenDaysAgo = cal.date(byAdding: .day, value: -10, to: now)!

        let usageBuckets: [UsageBucket] = [
            UsageBucket(
                source: .claude, scope: "c1", model: "claude-sonnet-4-5", kind: .call, start: now.addingTimeInterval(-300),
                input: 200_000, inputReported: true, cachedInput: 400_000, output: 100_000, reasoning: 20_000,
                total: nil, complete: true, project: "/Users/alice/work/app"
            ),
            UsageBucket(
                source: .codex, scope: "x1", model: "gpt-5", kind: .call, start: yesterday,
                input: 1_000_000, inputReported: true, cachedInput: 600_000, output: 200_000, reasoning: 50_000,
                total: 1_200_000, complete: true, project: "/Users/alice/play/app"
            ),
            UsageBucket(
                source: .lmstudio, scope: "l1", model: "qwen2.5-coder-32b", kind: .call, start: now.addingTimeInterval(-120),
                input: 500_000, inputReported: true, cachedInput: nil, output: 100_000, reasoning: 0,
                total: 600_000, complete: true, project: nil
            ),
            // Outside 7d range (10 days ago)
            UsageBucket(
                source: .claude, scope: "old", model: "claude-sonnet-4-5", kind: .call, start: tenDaysAgo,
                input: 999_000, inputReported: true, cachedInput: 0, output: 1_000, reasoning: 0,
                total: nil, complete: true, project: "/Users/alice/work/old-repo"
            )
        ]
        XCTAssertEqual(store.saveUsage(usageBuckets), 4)

        let speedSamples: [SpeedHistorySample] = [
            SpeedHistorySample(source: .codex, sampleID: "sp-1", completedAt: now.addingTimeInterval(-200), output: 100, duration: 1.0, speed: 100, basis: .stream, model: "gpt-5", firstToken: 0.4),
            SpeedHistorySample(source: .codex, sampleID: "sp-2", completedAt: now.addingTimeInterval(-150), output: 80, duration: 1.0, speed: 80, basis: .streamEstimate, model: "gpt-5", firstToken: 0.6),
            SpeedHistorySample(source: .claude, sampleID: "sp-3", completedAt: now.addingTimeInterval(-100), output: 90, duration: 3.0, speed: 30, basis: .e2e, model: "claude-sonnet-4-5", firstToken: 1.2),
            SpeedHistorySample(source: .cursor, sampleID: "sp-4", completedAt: now.addingTimeInterval(-50), output: 60, duration: 5.0, speed: 12, basis: .turn, model: "claude-sonnet-4-5", firstToken: nil),
            // Outside 7d range
            SpeedHistorySample(source: .codex, sampleID: "sp-old", completedAt: tenDaysAgo, output: 50, duration: 1.0, speed: 50, basis: .stream, model: "gpt-5", firstToken: 0.5)
        ]
        XCTAssertEqual(store.saveSpeedSamples(speedSamples), 5)

        // Custom pricing.json with CNY and rate 7.5
        let pricingURL = dir.appendingPathComponent("pricing.json")
        let pricingJSONText = """
        {
          "currency": "CNY",
          "rates": { "CNY": 7.5 },
          "models": {
            "gpt-5": { "input": 2.0, "cacheRead": 0.2, "output": 10.0 }
          }
        }
        """
        try pricingJSONText.write(to: pricingURL, atomically: true, encoding: .utf8)
        let customCatalog = PricingCatalog.load(configPath: pricingURL.path)
        XCTAssertNil(customCatalog.configLoadError)

        // 1) CLI --usage --json with custom CNY pricing & --redact-paths
        let usageRes = runCLI(
            ["--usage", "--range", "7d", "--db", dbPath, "--pricing", pricingURL.path, "--redact-paths", "--json"],
            defaultStorePath: dbPath,
            now: now,
            calendar: cal
        )
        XCTAssertEqual(usageRes.code, 0)
        XCTAssertEqual(usageRes.stderr, "")
        XCTAssertFalse(usageRes.stdout.contains("/Users/"), "Redacted JSON must not contain /Users/")
        XCTAssertFalse(usageRes.stdout.contains("alice"), "Redacted JSON must not contain OS username")

        let usageObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(usageRes.stdout.utf8)) as? [String: Any])
        XCTAssertEqual(usageObj["schemaVersion"] as? Int, 1)
        XCTAssertEqual(usageObj["range"] as? String, "7d")

        let pricingMeta = try XCTUnwrap(usageObj["pricing"] as? [String: Any])
        XCTAssertEqual(pricingMeta["basis"] as? String, "api_equivalent_estimate")
        XCTAssertEqual(pricingMeta["catalogVersion"] as? String, PricingCatalog.builtinCatalogVersion)
        XCTAssertEqual(pricingMeta["currency"] as? String, "CNY")
        XCTAssertEqual(pricingMeta["exchangeRate"] as? Double ?? -1, 7.5, accuracy: 1e-9)

        let query7d = UsageQuery(from: ExportDateRange.week.from(now: now, calendar: cal))
        let expectedUsageSummary = store.usageSummary(query: query7d)
        let expectedCost = customCatalog.summarize(costGroups: store.usageCostGroups(query: query7d, groupBy: .none))

        let summaryJSON = try XCTUnwrap(usageObj["summary"] as? [String: Any])
        XCTAssertEqual((summaryJSON["count"] as? NSNumber)?.intValue, expectedUsageSummary.count)
        XCTAssertEqual((summaryJSON["totalTokens"] as? NSNumber)?.int64Value, expectedUsageSummary.total)
        XCTAssertEqual((summaryJSON["inputTokens"] as? NSNumber)?.int64Value, expectedUsageSummary.input)
        XCTAssertEqual((summaryJSON["outputTokens"] as? NSNumber)?.int64Value, expectedUsageSummary.output)

        let costJSON = try XCTUnwrap(summaryJSON["costEstimate"] as? [String: Any])
        XCTAssertEqual(costJSON["currency"] as? String, "CNY")
        XCTAssertEqual(costJSON["pricingStatus"] as? String, "partial")
        XCTAssertEqual((costJSON["pricedCount"] as? NSNumber)?.intValue, expectedCost.pricedCount)
        XCTAssertEqual((costJSON["unpricedCount"] as? NSNumber)?.intValue, expectedCost.unpricedCount)
        XCTAssertEqual(costJSON["unpricedShare"] as? Double ?? -1, expectedCost.unpricedShare, accuracy: 1e-9)
        XCTAssertEqual(costJSON["estimatedUSD"] as? Double ?? -1, expectedCost.estimatedUSD ?? -2, accuracy: 1e-9)
        XCTAssertEqual(costJSON["estimatedCost"] as? Double ?? -1, (expectedCost.estimatedUSD ?? -2) * 7.5, accuracy: 1e-9)

        // Colliding project basenames disambiguated cleanly without OS username
        let byProject = try XCTUnwrap(usageObj["byProject"] as? [[String: Any]])
        let projectNames = byProject.compactMap { $0["project"] as? String }
        XCTAssertEqual(Set(projectNames), ["work/app", "play/app"])
        let unclassifiedRow = try XCTUnwrap(byProject.first { ($0["unclassified"] as? Bool) == true })
        XCTAssertTrue(unclassifiedRow["project"] is NSNull)
        let unclassifiedCost = try XCTUnwrap(unclassifiedRow["costEstimate"] as? [String: Any])
        XCTAssertTrue(unclassifiedCost["estimatedCost"] is NSNull, "Unpriced project cost must be JSON null, never 0")
        XCTAssertTrue(unclassifiedCost["estimatedUSD"] is NSNull)
        XCTAssertEqual(unclassifiedCost["pricingStatus"] as? String, "unpriced")

        // records array present in --usage --json, and omitted when includeRecords == false
        let records = try XCTUnwrap(usageObj["records"] as? [[String: Any]])
        XCTAssertEqual(records.count, 3)
        let lmRecord = try XCTUnwrap(records.first { ($0["source"] as? String) == "lmstudio" })
        XCTAssertTrue(lmRecord["estimatedCost"] is NSNull)
        XCTAssertTrue(lmRecord["estimatedUSD"] is NSNull)
        XCTAssertEqual(lmRecord["pricingStatus"] as? String, "unpriced")

        let noRecordsData = try HistoryExporter.exportUsageJSON(
            store: store, query: query7d, range: .week, pricing: customCatalog,
            options: HistoryExportOptions(redactProjectPaths: true, now: now, calendar: cal),
            includeRecords: false
        )
        let noRecordsObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: noRecordsData) as? [String: Any])
        XCTAssertNil(noRecordsObj["records"])

        // 2) All-unpriced query (--source lmstudio) -> null estimatedCost/estimatedUSD, never 0
        let unpricedCLI = runCLI(
            ["--usage", "--range", "7d", "--source", "lmstudio", "--db", dbPath, "--json"],
            defaultStorePath: dbPath,
            now: now,
            calendar: cal
        )
        XCTAssertEqual(unpricedCLI.code, 0)
        let unpricedObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(unpricedCLI.stdout.utf8)) as? [String: Any])
        let unpricedSummary = try XCTUnwrap(unpricedObj["summary"] as? [String: Any])
        let unpricedCostObj = try XCTUnwrap(unpricedSummary["costEstimate"] as? [String: Any])
        XCTAssertTrue(unpricedCostObj["estimatedCost"] is NSNull)
        XCTAssertTrue(unpricedCostObj["estimatedUSD"] is NSNull)
        XCTAssertEqual(unpricedCostObj["pricingStatus"] as? String, "unpriced")
        XCTAssertEqual(unpricedCostObj["unpricedShare"] as? Double ?? -1, 1.0, accuracy: 1e-9)

        // 3) CLI --speed --json: strictly separated by SpeedBasisGroup, no blended top-level median/mean/p90
        let speedRes = runCLI(
            ["--speed", "--range", "7d", "--db", dbPath, "--json"],
            defaultStorePath: dbPath,
            now: now,
            calendar: cal
        )
        XCTAssertEqual(speedRes.code, 0)
        XCTAssertEqual(speedRes.stderr, "")
        let speedObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(speedRes.stdout.utf8)) as? [String: Any])
        let speedSummaryObj = try XCTUnwrap(speedObj["summary"] as? [String: Any])
        XCTAssertNil(speedSummaryObj["medianTps"], "Speed summary must never blend median across incompatible bases")
        XCTAssertNil(speedSummaryObj["meanTps"], "Speed summary must never blend mean across incompatible bases")
        XCTAssertNil(speedSummaryObj["p90Tps"], "Speed summary must never blend p90 across incompatible bases")
        XCTAssertEqual(speedSummaryObj["mixedBases"] as? Bool, true)
        XCTAssertEqual((speedSummaryObj["count"] as? NSNumber)?.intValue, 4)

        let expectedSpeed = store.speedSummary(query: SpeedHistoryQuery(from: ExportDateRange.week.from(now: now, calendar: cal)))
        let byBasisGroup = try XCTUnwrap(speedSummaryObj["byBasisGroup"] as? [String: [String: Any]])
        XCTAssertEqual(Set(byBasisGroup.keys), ["streaming", "endToEnd", "wholeTurn"])
        XCTAssertEqual(byBasisGroup["streaming"]?["medianTps"] as? Double ?? -1, expectedSpeed.byBasisGroup[.streaming]?.median ?? -2, accuracy: 1e-9)
        XCTAssertEqual(byBasisGroup["endToEnd"]?["medianTps"] as? Double ?? -1, expectedSpeed.byBasisGroup[.endToEnd]?.median ?? -2, accuracy: 1e-9)
        XCTAssertEqual(byBasisGroup["wholeTurn"]?["medianTps"] as? Double ?? -1, expectedSpeed.byBasisGroup[.wholeTurn]?.median ?? -2, accuracy: 1e-9)
        XCTAssertTrue(byBasisGroup["wholeTurn"]?["medianFirstTokenSeconds"] is NSNull)

        let samplesJSON = try XCTUnwrap(speedObj["samples"] as? [[String: Any]])
        XCTAssertEqual(samplesJSON.count, 4)
        let turnSample = try XCTUnwrap(samplesJSON.first { ($0["basisGroup"] as? String) == "wholeTurn" })
        XCTAssertTrue(turnSample["ttftSeconds"] is NSNull)

        // 4) CLI --summary --json: combines both usage & speed cleanly
        let summaryRes = runCLI(
            ["--summary", "--range", "7d", "--db", dbPath, "--pricing", pricingURL.path, "--project", "/Users/alice/work/app", "--redact-paths", "--json"],
            defaultStorePath: dbPath,
            now: now,
            calendar: cal
        )
        XCTAssertEqual(summaryRes.code, 0)
        XCTAssertFalse(summaryRes.stdout.contains("/Users/"))
        XCTAssertFalse(summaryRes.stdout.contains("alice"))
        let combinedObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(summaryRes.stdout.utf8)) as? [String: Any])
        let combinedFilters = try XCTUnwrap(combinedObj["filters"] as? [String: Any])
        XCTAssertEqual(combinedFilters["project"] as? String, "app", "Filtered project path must also be redacted when --redact-paths is enabled")
        let combinedSummary = try XCTUnwrap(combinedObj["summary"] as? [String: Any])
        let combinedUsage = try XCTUnwrap(combinedSummary["usage"] as? [String: Any])
        XCTAssertEqual((combinedUsage["count"] as? NSNumber)?.intValue, 1)
    }

    // MARK: - 4. Markdown Reports (Daily / Weekly / Monthly / All-Time & Honesty)

    func testMarkdownReportsIncludeKPIsAPIEquivalentCostUnpricedShareRedactedProjectsAndBasisSpeed() throws {
        let dir = try makeTempDir("tokspeed-md")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = HistoryStore(path: dir.appendingPathComponent("history.sqlite").path)
        let catalog = PricingCatalog()
        let now = Date(timeIntervalSince1970: 1_776_000_000)

        var buckets: [UsageBucket] = [
            UsageBucket(
                source: .claude, scope: "c1", model: "claude-sonnet-4-5", kind: .call, start: now,
                input: 100_000, inputReported: true, cachedInput: 200_000, output: 50_000, reasoning: 0,
                total: nil, complete: true, project: "/Users/privateuser/dev/tokspeed"
            ),
            UsageBucket(
                source: .lmstudio, scope: "l1", model: "qwen2.5-coder-32b", kind: .call, start: now.addingTimeInterval(10),
                input: 300_000, inputReported: true, cachedInput: nil, output: 50_000, reasoning: 0,
                total: 350_000, complete: true, project: "/Users/privateuser/dev/local-lab"
            )
        ]
        // Add 10 more projects so we exceed Top 10
        for i in 1...10 {
            buckets.append(UsageBucket(
                source: .codex, scope: "p\(i)", model: "gpt-5", kind: .call, start: now.addingTimeInterval(Double(20 + i)),
                input: Int64(10_000 + i * 100), inputReported: true, cachedInput: 2_000, output: 2_000, reasoning: 0,
                total: nil, complete: true, project: "/Users/privateuser/dev/proj-\(i)"
            ))
        }
        XCTAssertEqual(store.saveUsage(buckets), 12)

        XCTAssertEqual(store.saveSpeedSamples([
            SpeedHistorySample(source: .codex, sampleID: "s1", completedAt: now, output: 100, duration: 1.5, speed: 66.7, basis: .stream, model: "gpt-5", firstToken: 0.42),
            SpeedHistorySample(source: .claude, sampleID: "s2", completedAt: now.addingTimeInterval(5), output: 80, duration: 2.5, speed: 32.0, basis: .e2e, model: "claude-sonnet-4-5", firstToken: nil),
            SpeedHistorySample(source: .cursor, sampleID: "s3", completedAt: now.addingTimeInterval(10), output: 40, duration: 4.0, speed: 10.0, basis: .turn, model: "claude-sonnet-4-5", firstToken: nil)
        ]), 3)

        let opts = HistoryExportOptions(redactProjectPaths: true, currency: .cny, now: now)

        let dailyUsageMD = HistoryExporter.exportUsageMarkdown(
            store: store, query: UsageQuery(), range: .today, pricing: catalog, options: opts
        )
        XCTAssertTrue(dailyUsageMD.contains("# TokSpeed Token Usage — Daily Report (Today)"))
        XCTAssertTrue(dailyUsageMD.contains("API-equivalent estimate"))
        XCTAssertTrue(dailyUsageMD.contains("CNY"))
        XCTAssertTrue(dailyUsageMD.contains("¥"))
        XCTAssertTrue(dailyUsageMD.contains("Unpriced"))
        XCTAssertTrue(dailyUsageMD.contains("of tokens)"))
        XCTAssertTrue(dailyUsageMD.contains("tokspeed"))
        XCTAssertTrue(dailyUsageMD.contains("Showing top 10 of 12 projects"))
        XCTAssertFalse(dailyUsageMD.contains("/Users/"))
        XCTAssertFalse(dailyUsageMD.contains("privateuser"))

        // All-unpriced Markdown explicitly shows Unpriced, NEVER $0
        let allUnpricedMD = HistoryExporter.exportUsageMarkdown(
            store: store, query: UsageQuery(sources: [.lmstudio]), range: .week, pricing: catalog,
            options: HistoryExportOptions(redactProjectPaths: true, now: now)
        )
        XCTAssertTrue(allUnpricedMD.contains("Weekly Report (Last 7 Days)"))
        XCTAssertTrue(allUnpricedMD.contains("Unpriced"))
        XCTAssertFalse(allUnpricedMD.contains("| $0.00 |"))

        // Speed & Combined Summary Markdown
        let weeklySummaryMD = HistoryExporter.exportSummaryMarkdown(
            store: store, usageQuery: UsageQuery(), speedQuery: SpeedHistoryQuery(),
            range: .week, pricing: catalog, options: HistoryExportOptions(redactProjectPaths: true, now: now)
        )
        XCTAssertTrue(weeklySummaryMD.contains("# TokSpeed Summary — Weekly Report (Last 7 Days)"))
        XCTAssertTrue(weeklySummaryMD.contains("| Streaming |"))
        XCTAssertTrue(weeklySummaryMD.contains("| End to end |"))
        XCTAssertTrue(weeklySummaryMD.contains("| Whole turn |"))
        XCTAssertTrue(weeklySummaryMD.contains("Model × Tool Speed Comparison"))
        XCTAssertTrue(weeklySummaryMD.contains("never blended across incompatible bases"))
        XCTAssertFalse(weeklySummaryMD.contains("/Users/"))

        let monthlySpeedMD = HistoryExporter.exportSpeedMarkdown(
            store: store, query: SpeedHistoryQuery(), range: .month, options: opts
        )
        XCTAssertTrue(monthlySpeedMD.contains("# TokSpeed Token Speed — Monthly Report (Last 30 Days)"))
        let allSpeedMD = HistoryExporter.exportSpeedMarkdown(
            store: store, query: SpeedHistoryQuery(), range: .all, options: opts
        )
        XCTAssertTrue(allSpeedMD.contains("# TokSpeed Token Speed — All-Time Summary"))
    }

    // MARK: - 5. CLI Argument Parsing Boundaries, Plain Text & Legacy Passthrough

    func testCLIArgumentParsingBoundariesValidationPlainTextAndLegacyPassthrough() throws {
        let dir = try makeTempDir("tokspeed-cli-args")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbPath = dir.appendingPathComponent("history.sqlite").path
        let store = HistoryStore(path: dbPath)

        let cal = makeLocalCalendar()
        let now = cal.date(from: DateComponents(year: 2026, month: 4, day: 20, hour: 12, minute: 0))!
        let daysAgo5 = cal.date(byAdding: .day, value: -5, to: now)!
        let daysAgo20 = cal.date(byAdding: .day, value: -20, to: now)!
        let daysAgo60 = cal.date(byAdding: .day, value: -60, to: now)!

        XCTAssertEqual(store.saveUsage([
            UsageBucket(source: .claude, scope: "t0", model: "claude-sonnet-4", kind: .call, start: now.addingTimeInterval(-60), input: 100, inputReported: true, cachedInput: nil, output: 50, reasoning: 0, total: nil, complete: true, project: "/Users/bob/projA"),
            UsageBucket(source: .codex, scope: "t5", model: "gpt-5", kind: .call, start: daysAgo5, input: 200, inputReported: true, cachedInput: 50, output: 60, reasoning: 0, total: nil, complete: true, project: nil),
            UsageBucket(source: .opencode, scope: "t20", model: "gpt-5", kind: .call, start: daysAgo20, input: 300, inputReported: true, cachedInput: nil, output: 70, reasoning: 0, total: nil, complete: true, project: "/Users/bob/projB"),
            UsageBucket(source: .qwen, scope: "t60", model: "qwen3-coder-plus", kind: .call, start: daysAgo60, input: 400, inputReported: true, cachedInput: nil, output: 80, reasoning: 0, total: nil, complete: true, project: "/Users/bob/projC")
        ]), 4)

        // --help and -h return 0
        for helpFlag in ["--help", "-h"] {
            let res = runCLI(["TokSpeed", helpFlag], defaultStorePath: dbPath, now: now, calendar: cal)
            XCTAssertEqual(res.code, 0)
            XCTAssertEqual(res.stderr, "")
            XCTAssertTrue(res.stdout.contains("--usage"))
            XCTAssertTrue(res.stdout.contains("--speed"))
            XCTAssertTrue(res.stdout.contains("--summary"))
            XCTAssertTrue(res.stdout.contains("--redact-paths"))
        }

        // --range aliases: today(1), 7d(2), week(2), 30d(3), month(3), all(4), default(7d -> 2)
        func usageCount(args: [String]) throws -> Int {
            let res = runCLI(["--usage", "--db", dbPath, "--json"] + args, defaultStorePath: dbPath, now: now, calendar: cal)
            XCTAssertEqual(res.code, 0, "Failed args \(args): \(res.stderr)")
            let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(res.stdout.utf8)) as? [String: Any])
            let summary = try XCTUnwrap(obj["summary"] as? [String: Any])
            return try XCTUnwrap((summary["count"] as? NSNumber)?.intValue)
        }

        XCTAssertEqual(try usageCount(args: []), 2)
        XCTAssertEqual(try usageCount(args: ["--range", "today"]), 1)
        XCTAssertEqual(try usageCount(args: ["--range", "7d"]), 2)
        XCTAssertEqual(try usageCount(args: ["--range", "week"]), 2)
        XCTAssertEqual(try usageCount(args: ["--range", "30d"]), 3)
        XCTAssertEqual(try usageCount(args: ["--range", "month"]), 3)
        XCTAssertEqual(try usageCount(args: ["--range", "all"]), 4)
        XCTAssertEqual(try usageCount(args: ["--range=all", "--source=claude,codex"]), 2)
        XCTAssertEqual(try usageCount(args: ["--range", "all", "--source", "all"]), 4)
        XCTAssertEqual(try usageCount(args: ["--range", "all", "--source", "auto"]), 4)
        XCTAssertEqual(try usageCount(args: ["--range", "all", "--project", "unclassified"]), 1)
        XCTAssertEqual(try usageCount(args: ["--range", "all", "--project", "/Users/bob/projA/"]), 1)
        XCTAssertEqual(try usageCount(args: ["--range", "all", "--model", "gpt-5"]), 2)

        // All 10 platform names are accepted by --source
        for tool in SourceRegistry.orderedSources {
            let res = runCLI(["--usage", "--source", tool.rawValue, "--db", dbPath, "--json"], defaultStorePath: dbPath, now: now, calendar: cal)
            XCTAssertEqual(res.code, 0, "Expected valid --source \(tool.rawValue), stderr=\(res.stderr)")
        }

        // Plain-text output (non-JSON) with --redact-paths
        let textRes = runCLI(
            ["--summary", "--range", "all", "--db", dbPath, "--redact-paths"],
            defaultStorePath: dbPath,
            now: now,
            calendar: cal
        )
        XCTAssertEqual(textRes.code, 0)
        XCTAssertEqual(textRes.stderr, "")
        XCTAssertTrue(textRes.stdout.contains("TokSpeed Summary (all)"))
        XCTAssertTrue(textRes.stdout.contains("API-equivalent estimate"))
        XCTAssertTrue(textRes.stdout.contains("projA"))
        XCTAssertFalse(textRes.stdout.contains("/Users/"))
        XCTAssertFalse(textRes.stdout.contains("bob"))

        // Strict validation -> exit code 2 + stderr + empty stdout
        let invalidCases: [[String]] = [
            ["--usage", "--range", "99d", "--db", dbPath],
            ["--usage", "--range"],
            ["--usage", "--range", "--json", "--db", dbPath],
            ["--usage", "--range="],
            ["--usage", "--source", "vscode", "--db", dbPath],
            ["--usage", "--source", "claude,", "--db", dbPath],
            ["--usage", "--source", ",codex", "--db", dbPath],
            ["--usage", "--source", "all,claude", "--db", dbPath],
            ["--usage", "--source"],
            ["--usage", "--model"],
            ["--usage", "--project"],
            ["--usage", "--db"],
            ["--usage", "--pricing"],
            ["--usage", "--speed", "--db", dbPath],
            ["--usage", "--summary", "--db", dbPath],
            ["--speed", "--summary", "--db", dbPath],
            ["--once", "--usage", "--db", dbPath],
            ["--diagnostics", "--summary", "--db", dbPath],
            ["--speed", "--project", "/Users/bob/projA", "--db", dbPath],
            ["--usage", "--range", "today", "--range", "7d", "--db", dbPath],
            ["--usage", "--bogus-flag", "--db", dbPath],
            ["--usage", "unexpected-positional", "--db", dbPath],
            ["--range", "7d", "--json"],
            ["--usage", "--db", dir.appendingPathComponent("does-not-exist.sqlite").path],
            ["--usage", "--db", dir.path],
            ["--usage", "--pricing", dir.appendingPathComponent("missing-pricing.json").path, "--db", dbPath]
        ]

        for badArgs in invalidCases {
            let res = runCLI(badArgs, defaultStorePath: dbPath, now: now, calendar: cal)
            XCTAssertEqual(res.code, 2, "Expected exit code 2 for \(badArgs), got \(String(describing: res.code))")
            XCTAssertTrue(res.stdout.isEmpty, "Invalid args \(badArgs) must not print to stdout")
            XCTAssertFalse(res.stderr.isEmpty, "Invalid args \(badArgs) must write error to stderr")
        }

        // Legacy & GUI invocations return nil so existing behavior is 100% preserved
        let passthroughCases: [[String]] = [
            [],
            ["TokSpeed"],
            ["TokSpeed", "--source", "codex"],
            ["TokSpeed", "--selftest"],
            ["TokSpeed", "--once"],
            ["TokSpeed", "--once", "--source", "codex", "--file", "/tmp/x.jsonl"],
            ["TokSpeed", "--once", "--source", "opencode", "--db", dbPath],
            ["TokSpeed", "--diagnostics"],
            ["TokSpeed", "--install-cursor-hook"],
            ["TokSpeed", "--uninstall-cursor-hook"],
            ["TokSpeed", "--install-hermes-plugin", "--force"],
            ["TokSpeed", "--uninstall-hermes-plugin"]
        ]
        for args in passthroughCases {
            let res = runCLI(args, defaultStorePath: dbPath, now: now, calendar: cal)
            XCTAssertNil(res.code, "Legacy/GUI args \(args) must pass through (return nil)")
            XCTAssertTrue(res.stdout.isEmpty)
            XCTAssertTrue(res.stderr.isEmpty)
        }
    }

    // MARK: - 6. End-to-End Compiled Binary Smoke Verification

    func testCompiledBinaryEndToEndSummaryAndErrorHandling() throws {
        let binary = try XCTUnwrap(
            locateCompiledBinary(),
            "Expected compiled TokSpeed binary via TOKSPEED_TEST_APP_BUNDLE or sibling build output"
        )
        let dir = try makeTempDir("tokspeed-cli-smoke")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbPath = dir.appendingPathComponent("smoke.sqlite").path
        let store = HistoryStore(path: dbPath)
        let now = Date()

        XCTAssertEqual(store.saveUsage([
            UsageBucket(
                source: .claude, scope: "smoke-1", model: "claude-sonnet-4-5", kind: .call, start: now,
                input: 100_000, inputReported: true, cachedInput: 200_000, output: 50_000, reasoning: 0,
                total: nil, complete: true, project: "/Users/smoketest/repos/tokspeed"
            )
        ]), 1)
        XCTAssertEqual(store.saveSpeedSamples([
            SpeedHistorySample(
                source: .codex, sampleID: "smoke-sp-1", completedAt: now,
                output: 120, duration: 2.0, speed: 60.0, basis: .stream, model: "gpt-5", firstToken: 0.35
            )
        ]), 1)

        func exec(_ args: [String]) throws -> (status: Int32, stdout: String, stderr: String) {
            let process = Process()
            process.executableURL = binary
            process.arguments = args
            let outPipe = Pipe()
            let errPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe
            try process.run()
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (
                process.terminationStatus,
                String(decoding: outData, as: UTF8.self),
                String(decoding: errData, as: UTF8.self)
            )
        }

        // 1) TokSpeed --summary --db <tmp> --json
        let summaryRun = try exec(["--summary", "--db", dbPath, "--json"])
        XCTAssertEqual(summaryRun.status, 0, "stderr: \(summaryRun.stderr)")
        XCTAssertTrue(summaryRun.stderr.isEmpty)
        let summaryJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(summaryRun.stdout.utf8)) as? [String: Any])
        XCTAssertEqual(summaryJSON["schemaVersion"] as? Int, 1)
        XCTAssertEqual(summaryJSON["kind"] as? String, "summary")
        let topSummary = try XCTUnwrap(summaryJSON["summary"] as? [String: Any])
        let usage = try XCTUnwrap(topSummary["usage"] as? [String: Any])
        XCTAssertEqual((usage["count"] as? NSNumber)?.intValue, 1)
        XCTAssertEqual((usage["totalTokens"] as? NSNumber)?.int64Value, 150_000)
        let speed = try XCTUnwrap(topSummary["speed"] as? [String: Any])
        XCTAssertEqual((speed["count"] as? NSNumber)?.intValue, 1)
        let groups = try XCTUnwrap(speed["byBasisGroup"] as? [String: [String: Any]])
        XCTAssertEqual(groups["streaming"]?["medianTps"] as? Double ?? -1, 60.0, accuracy: 1e-9)

        // 2) TokSpeed --usage --db <tmp> --redact-paths --json
        let redactedRun = try exec(["--usage", "--db", dbPath, "--redact-paths", "--json"])
        XCTAssertEqual(redactedRun.status, 0, "stderr: \(redactedRun.stderr)")
        XCTAssertFalse(redactedRun.stdout.contains("/Users/"))
        XCTAssertFalse(redactedRun.stdout.contains("smoketest"))
        XCTAssertTrue(redactedRun.stdout.contains("\"tokspeed\""))

        // 3) TokSpeed --help
        let helpRun = try exec(["--help"])
        XCTAssertEqual(helpRun.status, 0)
        XCTAssertTrue(helpRun.stdout.contains("--summary"))

        // 4) Invalid --range exits with code 2 and writes to stderr
        let badRun = try exec(["--summary", "--range", "bad-range", "--db", dbPath])
        XCTAssertEqual(badRun.status, 2)
        XCTAssertTrue(badRun.stdout.isEmpty)
        XCTAssertFalse(badRun.stderr.isEmpty)
    }

    // MARK: - 7. Review Fix Regressions (Home/Hyphen Redaction, Custom CNY Override, Unpriced Token Label, Corrupt --db)

    func testRedactedExportsNeverLeakOSUsernameForHomeRootAndHyphenEncodedDirs() throws {
        let dir = try makeTempDir("tokspeed-redact-home-hyphen")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbPath = dir.appendingPathComponent("history.sqlite").path
        let store = HistoryStore(path: dbPath)
        let catalog = PricingCatalog()
        let now = Date(timeIntervalSince1970: 1_776_000_000)

        let buckets: [UsageBucket] = [
            UsageBucket(
                source: .claude, scope: "home-root", model: "claude-sonnet-4-5", kind: .call, start: now,
                input: 100_000, inputReported: true, cachedInput: 20_000, output: 10_000, reasoning: 0,
                total: nil, complete: true, project: "/Users/alice"
            ),
            UsageBucket(
                source: .claude, scope: "hyphen-repo", model: "claude-sonnet-4-5", kind: .call, start: now.addingTimeInterval(10),
                input: 120_000, inputReported: true, cachedInput: 30_000, output: 15_000, reasoning: 0,
                total: nil, complete: true, project: "-Users-alice-dev-tokspeed"
            ),
            UsageBucket(
                source: .qwen, scope: "hyphen-home", model: "qwen3-coder-plus", kind: .call, start: now.addingTimeInterval(20),
                input: 80_000, inputReported: true, cachedInput: nil, output: 12_000, reasoning: 0,
                total: nil, complete: true, project: "-Users-alice"
            ),
            UsageBucket(
                source: .lmstudio, scope: "lm-unpriced", model: "qwen3-coder-4bit", kind: .call, start: now.addingTimeInterval(30),
                input: 40_000, inputReported: true, cachedInput: nil, output: 10_000, reasoning: 0,
                total: nil, complete: true, project: "-home-alice-work-app"
            )
        ]
        XCTAssertEqual(store.saveUsage(buckets), 4)

        let opts = HistoryExportOptions(redactProjectPaths: true, now: now)

        let csv = HistoryExporter.exportUsageCSV(store: store, query: UsageQuery(), pricing: catalog, options: opts)
        XCTAssertFalse(csv.lowercased().contains("alice"), "Redacted CSV must never leak OS username: \(csv)")
        let csvRows = parseRFC4180CSV(csv)
        XCTAssertEqual(csvRows.count, 5)
        XCTAssertEqual(csvRows[1][2], "app")
        XCTAssertEqual(csvRows[2][2], "~")
        XCTAssertEqual(csvRows[3][2], "tokspeed")
        XCTAssertEqual(csvRows[4][2], "~")

        let jsonData = try HistoryExporter.exportUsageJSON(
            store: store, query: UsageQuery(), range: .all, pricing: catalog, options: opts, includeRecords: true
        )
        let jsonText = String(decoding: jsonData, as: UTF8.self)
        XCTAssertFalse(jsonText.lowercased().contains("alice"), "Redacted JSON must never leak OS username")

        let md = HistoryExporter.exportUsageMarkdown(
            store: store, query: UsageQuery(), range: .all, pricing: catalog, options: opts
        )
        XCTAssertFalse(md.lowercased().contains("alice"), "Redacted Markdown must never leak OS username")
        XCTAssertTrue(md.contains("of tokens)"), "Markdown must explicitly label unpriced share as token share")

        let text = HistoryExporter.renderUsageText(
            store: store, query: UsageQuery(), range: .all, pricing: catalog, options: opts
        )
        XCTAssertFalse(text.lowercased().contains("alice"), "Redacted CLI text must never leak OS username")
        XCTAssertTrue(text.contains("of tokens)"), "CLI text must explicitly label unpriced share as token share")

        // Filtered project path on home root & hyphen-encoded dir must also redact cleanly
        let filteredMD = HistoryExporter.exportUsageMarkdown(
            store: store, query: UsageQuery(projectFilter: .project("/Users/alice")),
            range: .all, pricing: catalog, options: opts
        )
        XCTAssertFalse(filteredMD.lowercased().contains("alice"))
        XCTAssertTrue(filteredMD.contains("Project: `~`"))
    }

    func testExportCurrencyOverrideReusesCustomCNYRateFromPricingConfig() throws {
        let dir = try makeTempDir("tokspeed-cny-override")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = HistoryStore(path: dir.appendingPathComponent("history.sqlite").path)
        let now = Date(timeIntervalSince1970: 1_776_000_000)

        // gpt-5 builtin: 1M uncached input ($1.25) + 0 cached + 100k output ($1.00) = $2.25 USD
        XCTAssertEqual(store.saveUsage([
            UsageBucket(
                source: .codex, scope: "cny-1", model: "gpt-5", kind: .call, start: now,
                input: 1_000_000, inputReported: true, cachedInput: 0, output: 100_000, reasoning: 0,
                total: 1_100_000, complete: true, project: "/Users/dev/app"
            )
        ]), 1)

        let pricingURL = dir.appendingPathComponent("pricing.json")
        let pricingJSON = """
        {
          "currency": "USD",
          "rates": { "CNY": 7.35 }
        }
        """
        try pricingJSON.write(to: pricingURL, atomically: true, encoding: .utf8)
        let catalog = PricingCatalog.load(configPath: pricingURL.path)
        XCTAssertNil(catalog.configLoadError)
        XCTAssertEqual(catalog.currency, .usd)
        XCTAssertEqual(catalog.exchangeRate, 1.0, accuracy: 1e-9)
        XCTAssertEqual(catalog.exchangeRate(for: .cny), 7.35, accuracy: 1e-9)

        let opts = HistoryExportOptions(redactProjectPaths: true, currency: .cny, now: now)
        let jsonData = try HistoryExporter.exportUsageJSON(
            store: store, query: UsageQuery(), range: .all, pricing: catalog, options: opts
        )
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: jsonData) as? [String: Any])
        let pricingMeta = try XCTUnwrap(obj["pricing"] as? [String: Any])
        XCTAssertEqual(pricingMeta["currency"] as? String, "CNY")
        XCTAssertEqual(pricingMeta["exchangeRate"] as? Double ?? -1, 7.35, accuracy: 1e-9)

        let summaryObj = try XCTUnwrap(obj["summary"] as? [String: Any])
        let costObj = try XCTUnwrap(summaryObj["costEstimate"] as? [String: Any])
        XCTAssertEqual(costObj["estimatedUSD"] as? Double ?? -1, 2.25, accuracy: 1e-9)
        XCTAssertEqual(costObj["estimatedCost"] as? Double ?? -1, 2.25 * 7.35, accuracy: 1e-9)

        let csv = HistoryExporter.exportUsageCSV(store: store, query: UsageQuery(), pricing: catalog, options: opts)
        let rows = parseRFC4180CSV(csv)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[1][12], "CNY")
        XCTAssertEqual(Double(rows[1][11]) ?? -1, 2.25 * 7.35, accuracy: 1e-5)

        let md = HistoryExporter.exportUsageMarkdown(store: store, query: UsageQuery(), range: .all, pricing: catalog, options: opts)
        XCTAssertTrue(md.contains("rate 7.35"), "Markdown footnote must report custom rate 7.35: \(md)")
    }

    func testCLIRejectsNonSQLiteAndCorruptExplicitDBFilesWithExitCode2() throws {
        let dir = try makeTempDir("tokspeed-cli-bad-db")
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date(timeIntervalSince1970: 1_776_000_000)

        let plainTextDB = dir.appendingPathComponent("not-a-db.sqlite")
        try "hello world this is plain text, not sqlite".write(to: plainTextDB, atomically: true, encoding: .utf8)

        let emptyDB = dir.appendingPathComponent("empty.sqlite")
        try Data().write(to: emptyDB)

        let truncatedHeaderDB = dir.appendingPathComponent("truncated.sqlite")
        try Data("SQLite format 3\0short".utf8).write(to: truncatedHeaderDB)

        for badFile in [plainTextDB, emptyDB, truncatedHeaderDB] {
            let res = runCLI(
                ["--usage", "--db", badFile.path, "--json"],
                defaultStorePath: badFile.path,
                now: now
            )
            XCTAssertEqual(res.code, 2, "Expected exit code 2 for invalid SQLite file \(badFile.lastPathComponent)")
            XCTAssertTrue(res.stdout.isEmpty, "Invalid --db must not write to stdout")
            XCTAssertFalse(res.stderr.isEmpty, "Invalid --db must write diagnostic to stderr")
        }
    }
}
