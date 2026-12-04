import AppKit
import Foundation
import XCTest
@testable import TokSpeedApp

final class HistoryM3WindowTests: XCTestCase {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "io.github.thinkofuture.tokspeed.m3tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (defaults, suite)
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 4, condition: @escaping () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.015))
        }
    }

    // 1. Fifth Cost KPI Card: priced + unpriced share, all-unpriced "Unpriced" (never $0), live pricing.json CNY reload, Speed page hides 5th slot
    @MainActor
    func testCostKPICardHonestUnpricedLivePricingReloadAndSpeedFourCards() throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        let dir = try makeTempDir("TokSpeedM3CostKPI")
        defer { try? FileManager.default.removeItem(at: dir) }
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = HistoryStore(path: dir.appendingPathComponent("history.sqlite").path)
        let now = Date()

        // Case A: Empty DB -> 5th card shows "—", subtitle "API equivalent"
        let emptyController = HistoryWindowController(
            store: store,
            installedSourcesProvider: { [.claude] },
            pricingCatalogProvider: { PricingCatalog() },
            defaults: defaults
        )
        defer { emptyController.window?.close() }
        emptyController.configure(page: .usage, range: .week)
        waitUntil { !emptyController.isLoading }

        XCTAssertEqual(emptyController.kpiStrip.cards.count, 5)
        XCTAssertEqual(emptyController.kpiStrip.visibleCards.count, 5)
        XCTAssertEqual(emptyController.kpiStrip.cards[4].titleText, L10n.text("Est. API cost"))
        XCTAssertEqual(emptyController.kpiStrip.cards[4].valueText, "—")
        XCTAssertEqual(emptyController.kpiStrip.cards[4].subtitleText, L10n.text("API equivalent"))

        // Switch to Speed page -> 5th card automatically hidden, preserving 4 cards
        emptyController.configure(page: .speed, range: .week)
        waitUntil { !emptyController.isLoading }
        XCTAssertTrue(emptyController.kpiStrip.cards[4].isHidden)
        XCTAssertEqual(emptyController.kpiStrip.visibleCards.count, 4)

        // Case B: All-unpriced calls (LM Studio local + unknown model) -> explicit "Unpriced", NEVER "$0"
        let unpricedStore = HistoryStore(path: dir.appendingPathComponent("unpriced.sqlite").path)
        _ = unpricedStore.saveUsage([
            UsageBucket(source: .lmstudio, scope: "u1", model: "qwen3-32b-mlx", kind: .call, start: now,
                        input: 50_000, inputReported: true, cachedInput: nil, output: 10_000, reasoning: 0, total: nil, complete: true),
            UsageBucket(source: .claude, scope: "u2", model: "my-internal-llm", kind: .call, start: now.addingTimeInterval(-60),
                        input: 40_000, inputReported: true, cachedInput: nil, output: 5_000, reasoning: 0, total: nil, complete: true)
        ])

        let pricingURL = dir.appendingPathComponent("pricing.json")
        let liveController = HistoryWindowController(
            store: unpricedStore,
            installedSourcesProvider: { [.claude, .lmstudio] },
            pricingCatalogProvider: { PricingCatalog.load(configPath: pricingURL.path) },
            defaults: defaults
        )
        defer { liveController.window?.close() }
        liveController.configure(page: .usage, range: .week)
        waitUntil { !liveController.isLoading && liveController.usageSummary.count == 2 }

        XCTAssertEqual(liveController.kpiStrip.cards[4].valueText, L10n.text("Unpriced"))
        XCTAssertFalse(liveController.kpiStrip.cards[4].valueText.contains("$0"))
        XCTAssertEqual(liveController.kpiStrip.cards[4].subtitleText, L10n.text("%@ unpriced", "100%"))

        // Write custom pricing.json with CNY currency + rate + custom model override, then reload -> immediate effect!
        let customJSON = """
        {
          "currency": "CNY",
          "rates": { "CNY": 7.5 },
          "models": {
            "my-internal-llm": { "inputPerMillion": 10.0, "outputPerMillion": 40.0 }
          }
        }
        """
        try customJSON.write(to: pricingURL, atomically: true, encoding: .utf8)

        liveController.reload()
        waitUntil { !liveController.isLoading && liveController.activePricingCatalog.currency == .cny }

        // my-internal-llm cost: (40,000 * 10 + 5,000 * 40) / 1e6 = $0.60 USD * 7.5 = ¥4.50
        let expectedCatalog = PricingCatalog.load(configPath: pricingURL.path)
        let expectedFormatted = expectedCatalog.formatUSD(0.60)
        XCTAssertTrue(expectedFormatted.hasPrefix("¥"))
        XCTAssertEqual(liveController.kpiStrip.cards[4].valueText, expectedFormatted)
        XCTAssertEqual(liveController.usageCostSummary.pricedCount, 1)
        XCTAssertEqual(liveController.usageCostSummary.unpricedCount, 1)
        XCTAssertEqual(
            liveController.kpiStrip.cards[4].subtitleText,
            L10n.text("%@ unpriced", Fmt.percent(liveController.usageCostSummary.unpricedShare))
        )
        XCTAssertTrue(liveController.kpiStrip.cards[4].toolTip?.contains("CNY") == true)
        XCTAssertTrue(liveController.kpiStrip.cards[4].toolTip?.contains("7.5") == true)

        // Case C: Mixed priced + unpriced in USD with built-in catalog -> verify cards[0..3] untouched & card[4] accurate
        let mixedStore = HistoryStore(path: dir.appendingPathComponent("mixed.sqlite").path)
        _ = mixedStore.saveUsage([
            UsageBucket(source: .claude, scope: "m1", model: "claude-opus-4-6", kind: .call, start: now,
                        input: 100_000, inputReported: true, cachedInput: 50_000, output: 20_000, reasoning: 4_000, total: nil, complete: true),
            UsageBucket(source: .lmstudio, scope: "m2", model: "qwen3-32b-mlx", kind: .call, start: now.addingTimeInterval(-30),
                        input: 60_000, inputReported: true, cachedInput: nil, output: 10_000, reasoning: 0, total: nil, complete: true)
        ])
        let mixedController = HistoryWindowController(
            store: mixedStore,
            installedSourcesProvider: { [.claude, .lmstudio] },
            pricingCatalogProvider: { PricingCatalog() },
            defaults: defaults
        )
        defer { mixedController.window?.close() }
        mixedController.configure(page: .usage, range: .week)
        waitUntil { !mixedController.isLoading && mixedController.usageSummary.count == 2 }

        // cards[0..3] still correspond to Total / Input·Output / Cache hit / Reasoning
        XCTAssertEqual(mixedController.kpiStrip.cards[0].titleText, L10n.text("Total tokens"))
        XCTAssertEqual(mixedController.kpiStrip.cards[1].titleText, L10n.text("Input / Output"))
        XCTAssertEqual(mixedController.kpiStrip.cards[2].titleText, L10n.text("Cache hit rate"))
        XCTAssertEqual(mixedController.kpiStrip.cards[3].titleText, L10n.text("Reasoning share"))
        XCTAssertEqual(mixedController.kpiStrip.cards[4].titleText, L10n.text("Est. API cost"))

        let expectedCost = PricingCatalog().summarize(
            costGroups: mixedStore.usageCostGroups(query: UsageQuery(from: HistoryRange.week.from()), groupBy: .none)
        )
        XCTAssertEqual(mixedController.kpiStrip.cards[4].valueText, expectedCost.formatted(using: PricingCatalog()))
        XCTAssertEqual(
            mixedController.kpiStrip.cards[4].subtitleText,
            L10n.text("%@ unpriced", Fmt.percent(expectedCost.unpricedShare))
        )
        XCTAssertTrue(
            mixedController.kpiStrip.cards[4].toolTip?.contains(
                L10n.text(
                    "Unpriced: %@ calls (%@ of tokens)",
                    Fmt.int(Int64(expectedCost.unpricedCount)),
                    Fmt.percent(expectedCost.unpricedShare)
                )
            ) == true
        )
    }

    // 2. Project Filter Dropdown: disambiguation, tooltips, model cross-filtering, unclassified, and resetModel resets projectPopup
    @MainActor
    func testProjectFilterDropdownDisambiguationCrossFilteringAndReset() throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        let dir = try makeTempDir("TokSpeedM3ProjectFilter")
        defer { try? FileManager.default.removeItem(at: dir) }
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = HistoryStore(path: dir.appendingPathComponent("history.sqlite").path)
        let now = Date()
        let workApp = "/Users/alice/work/app"
        let playApp = "/Users/alice/play/app"
        let tokspeed = "/Users/alice/dev/tokspeed"

        _ = store.saveUsage([
            UsageBucket(source: .claude, scope: "p1", model: "claude-opus-4-6", kind: .call, start: now,
                        input: 100_000, inputReported: true, cachedInput: 50_000, output: 10_000, reasoning: 0, total: nil, complete: true, project: workApp),
            UsageBucket(source: .codex, scope: "p2", model: "gpt-5.3-codex", kind: .call, start: now.addingTimeInterval(-60),
                        input: 80_000, inputReported: true, cachedInput: 40_000, output: 8_000, reasoning: 0, total: nil, complete: true, project: playApp),
            UsageBucket(source: .qwen, scope: "p3", model: "qwen3-coder-plus", kind: .call, start: now.addingTimeInterval(-120),
                        input: 60_000, inputReported: true, cachedInput: nil, output: 6_000, reasoning: 0, total: nil, complete: true, project: tokspeed),
            UsageBucket(source: .lmstudio, scope: "p4", model: "qwen3-32b-mlx", kind: .call, start: now.addingTimeInterval(-180),
                        input: 40_000, inputReported: true, cachedInput: nil, output: 4_000, reasoning: 0, total: nil, complete: true, project: nil)
        ])

        let controller = HistoryWindowController(
            store: store,
            installedSourcesProvider: { [.claude, .codex, .qwen, .lmstudio] },
            pricingCatalogProvider: { PricingCatalog() },
            defaults: defaults
        )
        defer { controller.window?.close() }

        // Hidden on Speed page
        controller.configure(page: .speed, range: .week)
        waitUntil { !controller.isLoading }
        XCTAssertTrue(controller.projectPopup.isHidden)

        // Visible on Usage page with disambiguated labels, full path tooltips, and trailing Unclassified
        controller.configure(page: .usage, range: .week)
        waitUntil { !controller.isLoading && controller.usageSummary.count == 4 }
        XCTAssertFalse(controller.projectPopup.isHidden)

        let titles = controller.projectPopup.itemTitles
        XCTAssertEqual(titles.first, L10n.text("All projects"))
        XCTAssertEqual(titles.last, L10n.text("Unclassified"))
        XCTAssertTrue(titles.contains("work/app"), "Same-basename repos must disambiguate with parent dir: \(titles)")
        XCTAssertTrue(titles.contains("play/app"), "Same-basename repos must disambiguate with parent dir: \(titles)")
        XCTAssertTrue(titles.contains("tokspeed"))

        if let workIdx = titles.firstIndex(of: "work/app") {
            XCTAssertEqual(controller.projectPopup.item(at: workIdx)?.toolTip, workApp)
        } else {
            XCTFail("Expected work/app item")
        }

        // Filter by work/app -> KPI, table, and modelPopup narrow to claude-opus-4-6 only
        controller.selectProjectFilter(.project(workApp))
        waitUntil { !controller.isLoading && controller.usageSummary.count == 1 }
        XCTAssertEqual(controller.selectedProjectFilter, .project(workApp))
        XCTAssertEqual(controller.usageSummary.total, 110_000)
        XCTAssertEqual(controller.modelPopup.itemTitles, [L10n.text("All models"), "claude-opus-4-6"])

        // Select claude-opus-4-6, then switch project to play/app (which only has gpt-5.3-codex):
        // project stays play/app and model resets cleanly instead of getting stuck!
        controller.modelPopup.selectItem(at: 1)
        controller.reload()
        waitUntil { !controller.isLoading && controller.selectedModel == "claude-opus-4-6" }

        controller.selectProjectFilter(.project(playApp))
        waitUntil { !controller.isLoading && controller.selectedProjectFilter == .project(playApp) }
        XCTAssertEqual(controller.selectedProjectFilter, .project(playApp))
        XCTAssertNil(controller.selectedModel)
        XCTAssertEqual(controller.usageSummary.count, 1)
        XCTAssertEqual(controller.modelPopup.itemTitles, [L10n.text("All models"), "gpt-5.3-codex"])

        // Filter by Unclassified -> only LM Studio call, 5th KPI shows Unpriced
        controller.selectProjectFilter(.unclassified)
        waitUntil { !controller.isLoading && controller.selectedProjectFilter == .unclassified }
        XCTAssertEqual(controller.usageSummary.count, 1)
        XCTAssertEqual(controller.kpiStrip.cards[4].valueText, L10n.text("Unpriced"))

        // configure(..., resetModel: true) must reset projectPopup back to .all (footer "Today's tokens" click behavior)
        controller.configure(page: .usage, range: .today, source: .auto, resetModel: true)
        waitUntil { !controller.isLoading && controller.usageSummary.count == 4 }
        XCTAssertEqual(controller.selectedProjectFilter, .all)
        XCTAssertNil(controller.selectedModel)
        XCTAssertEqual(controller.projectPopup.indexOfSelectedItem, 0)
    }

    // 3. By project subview, Call details Project & Est. cost columns, and all-column sorting with NULLS LAST
    @MainActor
    func testByProjectSubViewCallDetailsColumnsAndNullsLastCostAndProjectSorting() throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        let dir = try makeTempDir("TokSpeedM3SubViews")
        defer { try? FileManager.default.removeItem(at: dir) }
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = HistoryStore(path: dir.appendingPathComponent("history.sqlite").path)
        let cal = Calendar.current
        let today = cal.date(byAdding: .hour, value: 11, to: cal.startOfDay(for: Date()))!
        let yesterday = cal.date(byAdding: .day, value: -1, to: today)!

        let projAlpha = "/Users/dev/alpha"
        let projBeta = "/Users/dev/beta"

        _ = store.saveUsage([
            // Today: Claude (expensive) on alpha + Codex (cheaper) on beta
            UsageBucket(source: .claude, scope: "c1", model: "claude-opus-4-6", kind: .call, start: today,
                        input: 200_000, inputReported: true, cachedInput: 50_000, output: 40_000, reasoning: 0, total: nil, complete: true, project: projAlpha),
            UsageBucket(source: .codex, scope: "c2", model: "gpt-5-mini", kind: .call, start: today.addingTimeInterval(-10),
                        input: 100_000, inputReported: true, cachedInput: 20_000, output: 10_000, reasoning: 0, total: nil, complete: true, project: projBeta),
            // Yesterday: LM Studio (unpriced) with nil project -> all-unpriced day & unclassified project
            UsageBucket(source: .lmstudio, scope: "c3", model: "qwen3-32b-mlx", kind: .call, start: yesterday,
                        input: 150_000, inputReported: true, cachedInput: nil, output: 20_000, reasoning: 0, total: nil, complete: true, project: nil)
        ])

        let controller = HistoryWindowController(
            store: store,
            installedSourcesProvider: { [.claude, .codex, .lmstudio] },
            pricingCatalogProvider: { PricingCatalog() },
            defaults: defaults
        )
        defer { controller.window?.close() }
        controller.configure(page: .usage, range: .week)
        waitUntil { !controller.isLoading && controller.numberOfRows(in: controller.usageTableView) == 3 }

        // Usage sub-view segment count is now 4: Calls, By tool, By project, By day
        XCTAssertEqual(controller.usageSubViewControl.segmentCount, 4)

        // Call details: verify Project & Est. cost columns exist; cost is non-sortable, project is sortable
        let callColumnIDs = controller.usageTableView.tableColumns.map(\.identifier.rawValue)
        XCTAssertTrue(callColumnIDs.contains("project"))
        XCTAssertTrue(callColumnIDs.contains("cost"))
        let costCol = controller.usageTableView.tableColumns.first { $0.identifier.rawValue == "cost" }
        XCTAssertNil(costCol?.sortDescriptorPrototype)
        let projectCol = controller.usageTableView.tableColumns.first { $0.identifier.rawValue == "project" }
        XCTAssertNotNil(projectCol?.sortDescriptorPrototype)

        // Check default reverse-chronological rows: row 0 = alpha (priced), row 1 = beta (priced), row 2 = Unclassified (Unpriced)
        XCTAssertEqual(controller.cellText(tableView: controller.usageTableView, columnIdentifier: "project", row: 0), "alpha")
        XCTAssertEqual(controller.cellTooltip(tableView: controller.usageTableView, columnIdentifier: "project", row: 0), projAlpha)
        XCTAssertTrue(controller.cellText(tableView: controller.usageTableView, columnIdentifier: "cost", row: 0).hasPrefix("$"))
        XCTAssertEqual(controller.cellText(tableView: controller.usageTableView, columnIdentifier: "project", row: 2), L10n.text("Unclassified"))
        XCTAssertEqual(controller.cellText(tableView: controller.usageTableView, columnIdentifier: "cost", row: 2), L10n.text("Unpriced"))

        // Sort Call details by project ascending -> alpha, beta, Unclassified (NULLS LAST)
        controller.toggleSort(columnIdentifier: "project", for: controller.usageTableView)
        waitUntil { !controller.isLoading }
        XCTAssertEqual(controller.cellText(tableView: controller.usageTableView, columnIdentifier: "project", row: 0), "alpha")
        XCTAssertEqual(controller.cellText(tableView: controller.usageTableView, columnIdentifier: "project", row: 1), "beta")
        XCTAssertEqual(controller.cellText(tableView: controller.usageTableView, columnIdentifier: "project", row: 2), L10n.text("Unclassified"))

        // Toggle to descending -> beta, alpha, Unclassified (STILL NULLS LAST!)
        controller.toggleSort(columnIdentifier: "project", for: controller.usageTableView)
        waitUntil { !controller.isLoading }
        XCTAssertEqual(controller.cellText(tableView: controller.usageTableView, columnIdentifier: "project", row: 0), "beta")
        XCTAssertEqual(controller.cellText(tableView: controller.usageTableView, columnIdentifier: "project", row: 1), "alpha")
        XCTAssertEqual(controller.cellText(tableView: controller.usageTableView, columnIdentifier: "project", row: 2), L10n.text("Unclassified"))

        // Switch to By project subview
        controller.selectUsageSubView(.byProject)
        waitUntil { !controller.isLoading && controller.numberOfRows(in: controller.usageTableView) == 3 }
        XCTAssertEqual(controller.selectedUsageSubView, .byProject)
        let byProjectCols = controller.usageTableView.tableColumns.map(\.identifier.rawValue)
        XCTAssertEqual(byProjectCols, ["project", "calls", "input", "cached", "cacheHit", "output", "reasoning", "total", "cost"])

        // Default sort: total descending -> alpha (240k), Unclassified (170k), beta (110k)
        XCTAssertEqual(controller.cellText(tableView: controller.usageTableView, columnIdentifier: "project", row: 0), "alpha")
        XCTAssertEqual(controller.cellTooltip(tableView: controller.usageTableView, columnIdentifier: "project", row: 0), projAlpha)
        XCTAssertEqual(controller.cellText(tableView: controller.usageTableView, columnIdentifier: "project", row: 1), L10n.text("Unclassified"))
        XCTAssertEqual(controller.cellText(tableView: controller.usageTableView, columnIdentifier: "cost", row: 1), L10n.text("Unpriced"))

        // Sort By project by cost descending -> alpha (highest cost), beta (lowest priced), Unclassified (NULLS LAST)
        controller.toggleSort(columnIdentifier: "cost", for: controller.usageTableView)
        XCTAssertEqual(controller.cellText(tableView: controller.usageTableView, columnIdentifier: "project", row: 0), "alpha")
        XCTAssertEqual(controller.cellText(tableView: controller.usageTableView, columnIdentifier: "project", row: 1), "beta")
        XCTAssertEqual(controller.cellText(tableView: controller.usageTableView, columnIdentifier: "project", row: 2), L10n.text("Unclassified"))

        // Toggle cost ascending -> beta, alpha, Unclassified (STILL NULLS LAST!)
        controller.toggleSort(columnIdentifier: "cost", for: controller.usageTableView)
        XCTAssertEqual(controller.cellText(tableView: controller.usageTableView, columnIdentifier: "project", row: 0), "beta")
        XCTAssertEqual(controller.cellText(tableView: controller.usageTableView, columnIdentifier: "project", row: 1), "alpha")
        XCTAssertEqual(controller.cellText(tableView: controller.usageTableView, columnIdentifier: "project", row: 2), L10n.text("Unclassified"))

        // Sort By project by project name descending -> beta, alpha, Unclassified (NULLS LAST)
        controller.toggleSort(columnIdentifier: "project", for: controller.usageTableView) // asc
        XCTAssertEqual(controller.cellText(tableView: controller.usageTableView, columnIdentifier: "project", row: 2), L10n.text("Unclassified"))
        controller.toggleSort(columnIdentifier: "project", for: controller.usageTableView) // desc
        XCTAssertEqual(controller.cellText(tableView: controller.usageTableView, columnIdentifier: "project", row: 0), "beta")
        XCTAssertEqual(controller.cellText(tableView: controller.usageTableView, columnIdentifier: "project", row: 2), L10n.text("Unclassified"))

        // By tool: verify cost column & NULLS LAST sorting (LM Studio stays last in asc and desc)
        controller.selectUsageSubView(.bySource)
        waitUntil { !controller.isLoading && controller.numberOfRows(in: controller.usageTableView) == 3 }
        controller.toggleSort(columnIdentifier: "cost", for: controller.usageTableView) // desc
        XCTAssertEqual(controller.cellText(tableView: controller.usageTableView, columnIdentifier: "source", row: 0), SourceMode.claude.label)
        XCTAssertEqual(controller.cellText(tableView: controller.usageTableView, columnIdentifier: "source", row: 2), SourceMode.lmstudio.label)
        XCTAssertEqual(controller.cellText(tableView: controller.usageTableView, columnIdentifier: "cost", row: 2), L10n.text("Unpriced"))
        controller.toggleSort(columnIdentifier: "cost", for: controller.usageTableView) // asc
        XCTAssertEqual(controller.cellText(tableView: controller.usageTableView, columnIdentifier: "source", row: 0), SourceMode.codex.label)
        XCTAssertEqual(controller.cellText(tableView: controller.usageTableView, columnIdentifier: "source", row: 2), SourceMode.lmstudio.label)

        // By day: verify cost column & NULLS LAST sorting (yesterday's all-unpriced day stays last in asc and desc)
        controller.selectUsageSubView(.byDay)
        waitUntil { !controller.isLoading && controller.numberOfRows(in: controller.usageTableView) == 2 }
        controller.toggleSort(columnIdentifier: "cost", for: controller.usageTableView) // desc
        XCTAssertTrue(controller.cellText(tableView: controller.usageTableView, columnIdentifier: "cost", row: 0).hasPrefix("$"))
        XCTAssertEqual(controller.cellText(tableView: controller.usageTableView, columnIdentifier: "cost", row: 1), L10n.text("Unpriced"))
        controller.toggleSort(columnIdentifier: "cost", for: controller.usageTableView) // asc
        XCTAssertTrue(controller.cellText(tableView: controller.usageTableView, columnIdentifier: "cost", row: 0).hasPrefix("$"))
        XCTAssertEqual(controller.cellText(tableView: controller.usageTableView, columnIdentifier: "cost", row: 1), L10n.text("Unpriced"))
    }

    // 4. Export Pull-Down Menu: CSV / JSON / Markdown, >200 full dataset, path redaction toggle & persistence, UI KPI parity
    @MainActor
    func testExportMenuCSVJSONMarkdownRedactionPersistenceAndKPIParity() throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        let dir = try makeTempDir("TokSpeedM3Export")
        defer { try? FileManager.default.removeItem(at: dir) }
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = HistoryStore(path: dir.appendingPathComponent("history.sqlite").path)
        let now = Date()
        let secretPath = "/Users/secretuser/private/tokspeed"

        // Insert 205 priced rows + 1 unpriced LM Studio row = 206 total (> 200 pagination page size!)
        var buckets: [UsageBucket] = []
        for i in 1...205 {
            buckets.append(UsageBucket(
                source: .claude,
                scope: "exp:\(i)",
                model: "claude-sonnet-4-5",
                kind: .call,
                start: now.addingTimeInterval(-Double(i) * 10),
                input: 10_000,
                inputReported: true,
                cachedInput: 4_000,
                output: 1_000,
                reasoning: 0,
                total: nil,
                complete: true,
                project: secretPath
            ))
        }
        buckets.append(UsageBucket(
            source: .lmstudio,
            scope: "exp:local",
            model: "qwen3-32b-mlx",
            kind: .call,
            start: now.addingTimeInterval(-5),
            input: 20_000,
            inputReported: true,
            cachedInput: nil,
            output: 2_000,
            reasoning: 0,
            total: nil,
            complete: true,
            project: nil
        ))
        XCTAssertEqual(store.saveUsage(buckets), 206)

        _ = store.saveSpeedSamples([
            SpeedHistorySample(source: .claude, sampleID: "spd-1", completedAt: now, output: 400, duration: 4.0, speed: 100.0, basis: .stream, model: "claude-sonnet-4-5", firstToken: 0.5)
        ])

        let controller = HistoryWindowController(
            store: store,
            installedSourcesProvider: { [.claude, .lmstudio] },
            pricingCatalogProvider: { PricingCatalog() },
            defaults: defaults
        )
        defer { controller.window?.close() }
        controller.configure(page: .usage, range: .all)
        waitUntil { !controller.isLoading && controller.usageSummary.count == 206 }

        // UI table is paginated to 200 rows, while export must emit ALL 206 rows
        XCTAssertEqual(controller.numberOfRows(in: controller.usageTableView), 200)
        XCTAssertTrue(controller.usageHasMore)

        // Verify redaction defaults to true and menu item is checked
        XCTAssertTrue(controller.exportRedactProjectPaths)
        let menu = try XCTUnwrap(controller.exportButton.menu)
        let redactItem = try XCTUnwrap(menu.items.first { $0.title == L10n.text("Redact project paths (repo name only)") })
        XCTAssertEqual(redactItem.state, .on)

        // Capture exports via injected hooks (zero modal dialog, zero pasteboard mutation)
        var savedFiles: [(name: String, ext: String, data: Data)] = []
        var copiedTexts: [String] = []
        controller.saveExportFile = { name, ext, data in
            savedFiles.append((name, ext, data))
        }
        controller.copyExportText = { text in
            copiedTexts.append(text)
        }

        // Trigger Export CSV via menu item (with redact = true)
        let csvItem = try XCTUnwrap(menu.items.first { $0.title == L10n.text("Export CSV…") })
        _ = NSApp.sendAction(try XCTUnwrap(csvItem.action), to: csvItem.target, from: csvItem)
        waitUntil { savedFiles.count == 1 }

        XCTAssertEqual(savedFiles[0].name, "tokspeed-usage-all.csv")
        XCTAssertEqual(savedFiles[0].ext, "csv")
        let redactedCSV = String(decoding: savedFiles[0].data, as: UTF8.self)
        let csvLines = redactedCSV.split(separator: "\n", omittingEmptySubsequences: true)
        XCTAssertEqual(csvLines.count, 207, "Header + all 206 usage records (must not stop at 200 UI pagination cap)")
        XCTAssertFalse(redactedCSV.contains("/Users/secretuser"), "Redacted export must never leak full user path")
        XCTAssertTrue(redactedCSV.contains(",tokspeed,"))
        XCTAssertTrue(redactedCSV.contains(",unpriced"))

        // Trigger Export JSON via menu item & verify numbers match UI KPI exactly
        let jsonItem = try XCTUnwrap(menu.items.first { $0.title == L10n.text("Export JSON…") })
        _ = NSApp.sendAction(try XCTUnwrap(jsonItem.action), to: jsonItem.target, from: jsonItem)
        waitUntil { savedFiles.count == 2 }

        XCTAssertEqual(savedFiles[1].name, "tokspeed-usage-all.json")
        XCTAssertEqual(savedFiles[1].ext, "json")
        let rootObj = try XCTUnwrap(JSONSerialization.jsonObject(with: savedFiles[1].data) as? [String: Any])
        XCTAssertEqual(rootObj["schemaVersion"] as? Int, HistoryExporter.schemaVersion)
        XCTAssertEqual(rootObj["kind"] as? String, "usage")
        let summaryObj = try XCTUnwrap(rootObj["summary"] as? [String: Any])
        XCTAssertEqual(summaryObj["count"] as? Int, controller.usageSummary.count)
        XCTAssertEqual((summaryObj["totalTokens"] as? NSNumber)?.int64Value, controller.usageSummary.total)
        let costObj = try XCTUnwrap(summaryObj["costEstimate"] as? [String: Any])
        let exportedCost = try XCTUnwrap(costObj["estimatedCost"] as? Double)
        let uiCost = try XCTUnwrap(controller.usageCostSummary.convertedCost(using: controller.activePricingCatalog))
        XCTAssertEqual(exportedCost, uiCost, accuracy: 1e-6)
        XCTAssertEqual(costObj["unpricedCount"] as? Int, controller.usageCostSummary.unpricedCount)
        let records = try XCTUnwrap(rootObj["records"] as? [[String: Any]])
        XCTAssertEqual(records.count, 206)

        // Trigger Copy Markdown Summary via menu item -> verify text + "Copied" status feedback
        let mdItem = try XCTUnwrap(menu.items.first { $0.title == L10n.text("Copy Markdown Summary") })
        _ = NSApp.sendAction(try XCTUnwrap(mdItem.action), to: mdItem.target, from: mdItem)
        waitUntil { copiedTexts.count == 1 }

        XCTAssertTrue(copiedTexts[0].contains("# TokSpeed Token Usage"))
        XCTAssertTrue(copiedTexts[0].contains("API-equivalent estimate"))
        XCTAssertFalse(copiedTexts[0].contains("/Users/secretuser"))
        XCTAssertFalse(controller.exportStatusLabel.isHidden)
        XCTAssertEqual(controller.exportStatusLabel.stringValue, L10n.text("Copied"))

        // Toggle Redact project paths OFF via menu item -> persists across new controller instance & exports full path
        _ = NSApp.sendAction(try XCTUnwrap(redactItem.action), to: redactItem.target, from: redactItem)
        XCTAssertFalse(controller.exportRedactProjectPaths)
        XCTAssertEqual(redactItem.state, .off)

        let secondController = HistoryWindowController(
            store: store,
            installedSourcesProvider: { [.claude] },
            pricingCatalogProvider: { PricingCatalog() },
            defaults: defaults
        )
        defer { secondController.window?.close() }
        XCTAssertFalse(secondController.exportRedactProjectPaths)
        let secondRedactItem = try XCTUnwrap(
            secondController.exportButton.menu?.items.first { $0.title == L10n.text("Redact project paths (repo name only)") }
        )
        XCTAssertEqual(secondRedactItem.state, .off)

        controller.triggerExportCSV()
        waitUntil { savedFiles.count == 3 }
        let unredactedCSV = String(decoding: savedFiles[2].data, as: UTF8.self)
        XCTAssertTrue(unredactedCSV.contains(secretPath))

        // Speed page export: CSV, JSON, and Markdown
        controller.configure(page: .speed, range: .week)
        waitUntil { !controller.isLoading && controller.speedSummary.count == 1 }

        controller.triggerExportCSV()
        controller.triggerExportJSON()
        controller.triggerCopyMarkdownSummary()
        waitUntil { savedFiles.count == 5 && copiedTexts.count == 2 }

        XCTAssertEqual(savedFiles[3].name, "tokspeed-speed-7d.csv")
        XCTAssertEqual(savedFiles[4].name, "tokspeed-speed-7d.json")
        XCTAssertTrue(copiedTexts[1].contains("# TokSpeed Token Speed"))
    }

    // 5. All 8 languages completeness and strict %[@d] placeholder compliance for M3 keys
    func testM3LocalizationsAcrossAllEightLanguages() throws {
        let requiredKeys = [
            "Est. API cost",
            "API equivalent",
            "Unpriced",
            "%@ unpriced",
            "Est. cost",
            "Est. API cost: %@",
            "Priced: %@ / %@",
            "Unpriced: %@ calls (%@ of tokens)",
            "Currency: %@ (1 USD = %@ %@)",
            "API-equivalent estimate using offline reference rates. Cached input uses cache-read pricing; unknown or local models are shown as Unpriced.",
            "No matching API reference price for this model or local source.",
            "Pricing config notice: %@",
            "All projects",
            "Project",
            "By project",
            "Unclassified",
            "No project path recorded in local logs.",
            "Export",
            "Export CSV…",
            "Export JSON…",
            "Copy Markdown Summary",
            "Redact project paths (repo name only)",
            "Export failed"
        ]

        let allowedPlaceholder = try NSRegularExpression(pattern: "%[@d]")
        let forbiddenPlaceholder = try NSRegularExpression(pattern: "%(?![@d])")

        func extractPlaceholders(_ text: String) -> [String] {
            allowedPlaceholder.matches(in: text, range: NSRange(text.startIndex..., in: text)).map {
                (text as NSString).substring(with: $0.range)
            }
        }

        let english = L10n.table("en")
        for language in L10n.languages {
            let table = L10n.table(language)
            XCTAssertEqual(Set(table.keys), Set(english.keys), "Key mismatch in \(language)")
            for key in requiredKeys {
                let value = try XCTUnwrap(table[key], "Missing key '\(key)' in \(language)")
                XCTAssertFalse(value.isEmpty, "Empty translation for '\(key)' in \(language)")
                XCTAssertEqual(
                    extractPlaceholders(key),
                    extractPlaceholders(value),
                    "Placeholder order mismatch for '\(key)' in \(language): '\(value)'"
                )
                XCTAssertNil(
                    forbiddenPlaceholder.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)),
                    "Forbidden format specifier or bare '%' in '\(key)' (\(language)): '\(value)'"
                )
            }
        }
    }
}
