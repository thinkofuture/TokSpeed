import AppKit
import Foundation
import XCTest
@testable import TokSpeedApp

final class HistoryWindowTests: XCTestCase {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 4, condition: @escaping () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.015))
        }
    }

    private func renderToBitmap(_ view: NSView) -> NSBitmapImageRep {
        view.layoutSubtreeIfNeeded()
        let width = max(1, Int(ceil(view.bounds.width)))
        let height = max(1, Int(ceil(view.bounds.height)))
        let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        )!
        NSGraphicsContext.saveGraphicsState()
        let ctx = NSGraphicsContext(bitmapImageRep: bitmap)!
        NSGraphicsContext.current = ctx
        ctx.cgContext.clear(view.bounds)
        view.draw(view.bounds)
        NSGraphicsContext.restoreGraphicsState()
        return bitmap
    }

    // 1. Segmented navigation & tool popup filtering (installed ∪ DB, empty -> only "All tools")
    @MainActor
    func testSegmentedNavigationAndToolDropdownFiltering() throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        let dir = try makeTempDir("TokSpeedHistoryNav")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = HistoryStore(path: dir.appendingPathComponent("history.sqlite").path)

        // Empty DB + no installed tools -> only "All tools"
        let emptyController = HistoryWindowController(store: store, installedSourcesProvider: { [] })
        defer { emptyController.window?.close() }
        waitUntil { !emptyController.isLoading }
        XCTAssertEqual(emptyController.pageControl.segmentCount, HistoryPage.allCases.count)
        XCTAssertEqual(emptyController.rangeControl.segmentCount, HistoryRange.allCases.count)
        XCTAssertEqual(emptyController.displayedTools, [])
        XCTAssertEqual(emptyController.toolPopup.numberOfItems, 1)
        XCTAssertEqual(emptyController.toolPopup.itemTitle(at: 0), L10n.text("All tools"))

        // DB has .hermes, installed has .codex -> merged in ToolOrder (.codex, .hermes)
        let now = Date()
        _ = store.saveUsage([
            UsageBucket(source: .hermes, scope: "call:h1", model: "qwen", kind: .call, start: now,
                        input: 100, inputReported: true, cachedInput: nil, output: 40, reasoning: 0, total: nil, complete: true)
        ])
        let mergedController = HistoryWindowController(store: store, installedSourcesProvider: { [.codex] })
        defer { mergedController.window?.close() }
        XCTAssertEqual(mergedController.displayedTools, [.codex])
        waitUntil { !mergedController.isLoading && mergedController.displayedTools == [.codex, .hermes] }
        XCTAssertEqual(mergedController.displayedTools, [.codex, .hermes])
        XCTAssertEqual(mergedController.toolPopup.numberOfItems, 3)

        mergedController.configure(page: .usage, range: .month, source: .hermes)
        waitUntil { !mergedController.isLoading }
        XCTAssertEqual(mergedController.selectedPage, .usage)
        XCTAssertEqual(mergedController.selectedRange, .month)
        XCTAssertEqual(mergedController.selectedSource, .hermes)
    }

    // 2. Usage KPI cards: compact formatting, cache hit rate, reasoning share, and honest "—" for missing fields
    @MainActor
    func testUsageKPICardsAndHonestMissingValues() throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        let dir = try makeTempDir("TokSpeedHistoryKPIUsage")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = HistoryStore(path: dir.appendingPathComponent("history.sqlite").path)
        let now = Date()

        // Case A: Full fields with cache & reasoning
        _ = store.saveUsage([
            UsageBucket(source: .codex, scope: "call:1", model: "gpt-5", kind: .call, start: now,
                        input: 20_000, inputReported: true, cachedInput: 10_000, output: 5_000,
                        reasoning: 1_000, total: nil, complete: true)
        ])
        let controller = HistoryWindowController(store: store, installedSourcesProvider: { [.codex] })
        defer { controller.window?.close() }
        controller.configure(page: .usage, range: .week)
        waitUntil { !controller.isLoading && controller.usageSummary.count == 1 }

        XCTAssertEqual(controller.kpiStrip.cards[0].valueText, "25K")
        XCTAssertTrue(controller.kpiStrip.cards[0].toolTip?.contains(Fmt.int(25_000)) == true)
        XCTAssertEqual(controller.kpiStrip.cards[1].valueText, "20K / 5K")
        XCTAssertEqual(controller.kpiStrip.cards[2].valueText, "50%")
        XCTAssertTrue(
            controller.kpiStrip.cards[2].toolTip?.contains(
                L10n.text("Cached tokens are shown separately and not added again to total.")
            ) == true
        )
        XCTAssertEqual(controller.kpiStrip.cards[3].valueText, "20%")

        // Case B: Missing input, missing cache, no reasoning -> must show "—", never fake 0 / 0%
        let missingStore = HistoryStore(path: dir.appendingPathComponent("missing.sqlite").path)
        _ = missingStore.saveUsage([
            UsageBucket(source: .cursor, scope: "call:miss", model: "claude-sonnet", kind: .call, start: now,
                        input: 0, inputReported: false, cachedInput: nil, output: 420,
                        reasoning: 0, total: nil, complete: true)
        ])
        let missingController = HistoryWindowController(store: missingStore, installedSourcesProvider: { [.cursor] })
        defer { missingController.window?.close() }
        missingController.configure(page: .usage, range: .week)
        waitUntil { !missingController.isLoading && missingController.usageSummary.count == 1 }

        XCTAssertEqual(missingController.kpiStrip.cards[0].valueText, "420")
        XCTAssertEqual(missingController.kpiStrip.cards[1].valueText, "— / 420")
        XCTAssertEqual(missingController.kpiStrip.cards[2].valueText, "—")
        XCTAssertEqual(missingController.kpiStrip.cards[3].valueText, "—")
    }

    // 3. Stacked bar chart zero-fills missing days, groups Top 5 + Other, and supports hover hit-testing
    @MainActor
    func testStackedBarChartZeroFillModelsAndHover() throws {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let sixDaysAgo = cal.date(byAdding: .day, value: -6, to: today)!

        let sourcePoints = [
            UsageDailySeriesPoint(day: sixDaysAgo, dayKey: HistoryCalendarAxis.dayKey(for: sixDaysAgo, calendar: cal),
                                  source: .claude, model: nil, input: 1000, cachedInput: 400, output: 200, reasoning: 0, total: 1200, count: 2),
            UsageDailySeriesPoint(day: today, dayKey: HistoryCalendarAxis.dayKey(for: today, calendar: cal),
                                  source: .codex, model: nil, input: 3000, cachedInput: 1000, output: 500, reasoning: 100, total: 3500, count: 4)
        ]

        let barChart = UsageStackedBarChartView(frame: NSRect(x: 0, y: 0, width: 640, height: 170))
        barChart.update(points: sourcePoints, groupBy: .source, range: .week, now: today, calendar: cal)

        XCTAssertEqual(barChart.slots.count, 7, "7-day range must zero-fill all 7 consecutive days")
        XCTAssertEqual(barChart.slots[0].total, 1200)
        XCTAssertEqual(barChart.slots[6].total, 3500)
        for middle in 1...5 {
            XCTAssertEqual(barChart.slots[middle].total, 0)
            XCTAssertTrue(barChart.slots[middle].segments.isEmpty)
        }
        XCTAssertEqual(barChart.legendItems.map(\.id), ["claude", "codex"])

        let hoverTarget = barChart.slotCenter(at: 6)!
        barChart.track(at: hoverTarget)
        XCTAssertEqual(barChart.hoveredSlotIndex, 6)
        _ = renderToBitmap(barChart)

        // By-model Top 5 + Other aggregation
        let modelPoints = (1...7).map { idx in
            UsageDailySeriesPoint(
                day: today, dayKey: HistoryCalendarAxis.dayKey(for: today, calendar: cal),
                source: nil, model: "model-\(idx)",
                input: Int64(idx * 100), cachedInput: nil, output: 50, reasoning: 0,
                total: Int64(idx * 100 + 50), count: 1
            )
        }
        barChart.update(points: modelPoints, groupBy: .model, range: .today, now: today, calendar: cal)
        XCTAssertEqual(barChart.legendItems.count, 6, "Top 5 models + Other")
        XCTAssertEqual(barChart.legendItems.last?.id, "__other__")
        XCTAssertEqual(barChart.slots.first?.segments.count, 6)
        _ = renderToBitmap(barChart)
    }

    // 4. Heatmap chart grid generation, levels, hover hit-testing, and rendering
    @MainActor
    func testHeatmapChartGridHoverAndRendering() {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let yesterday = cal.date(byAdding: .day, value: -1, to: today)!
        let todayKey = HistoryCalendarAxis.dayKey(for: today, calendar: cal)
        let yesterdayKey = HistoryCalendarAxis.dayKey(for: yesterday, calendar: cal)

        let points = [
            UsageDailyPoint(day: yesterday, dayKey: yesterdayKey, input: 100, cachedInput: nil, output: 50, reasoning: 0, total: 150, count: 1),
            UsageDailyPoint(day: today, dayKey: todayKey, input: 100_000, cachedInput: 50_000, output: 20_000, reasoning: 5_000, total: 120_000, count: 12)
        ]

        let heatmap = UsageHeatmapChartView(frame: NSRect(x: 0, y: 0, width: 680, height: 170))
        heatmap.update(points: points, range: .month, now: today, calendar: cal)

        XCTAssertTrue(heatmap.hasData)
        XCTAssertGreaterThanOrEqual(heatmap.weeks.count, 18)
        let todayCell = heatmap.cells.first { $0.dayKey == todayKey }
        let yesterdayCell = heatmap.cells.first { $0.dayKey == yesterdayKey }
        XCTAssertEqual(todayCell?.level, 4)
        XCTAssertEqual(yesterdayCell?.level, 1)

        let rect = heatmap.cellRect(forDayKey: todayKey)
        XCTAssertNotNil(rect)
        if let rect {
            heatmap.track(at: NSPoint(x: rect.midX, y: rect.midY))
            XCTAssertEqual(heatmap.hoveredCell?.dayKey, todayKey)
        }
        _ = renderToBitmap(heatmap)
    }

    // 5. Speed chart & KPI strictly separate measurement bases (never blend Streaming / E2E / Whole turn)
    @MainActor
    func testSpeedTrendAndKPIStrictBasisSeparation() throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        let dir = try makeTempDir("TokSpeedHistorySpeedBasis")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = HistoryStore(path: dir.appendingPathComponent("history.sqlite").path)

        let cal = Calendar.current
        let today = cal.date(byAdding: .hour, value: 10, to: cal.startOfDay(for: Date()))!
        let yesterday = cal.date(byAdding: .day, value: -1, to: today)!

        _ = store.saveSpeedSamples([
            SpeedHistorySample(source: .claude, sampleID: "s1", completedAt: yesterday, output: 200, duration: 2.0, speed: 100, basis: .stream, model: "claude-opus", firstToken: 0.8),
            SpeedHistorySample(source: .claude, sampleID: "s2", completedAt: today, output: 240, duration: 2.0, speed: 120, basis: .stream, model: "claude-opus", firstToken: 0.6),
            SpeedHistorySample(source: .claude, sampleID: "s3", completedAt: today.addingTimeInterval(10), output: 220, duration: 2.0, speed: 110, basis: .stream, model: "claude-opus", firstToken: 0.7),
            SpeedHistorySample(source: .opencode, sampleID: "e1", completedAt: today, output: 100, duration: 2.0, speed: 50, basis: .e2e, model: "claude-opus", firstToken: nil),
            SpeedHistorySample(source: .cursor, sampleID: "t1", completedAt: today, output: 40, duration: 2.0, speed: 20, basis: .turn, model: "claude-opus", firstToken: nil)
        ])

        let controller = HistoryWindowController(store: store, installedSourcesProvider: { [.claude, .opencode, .cursor] })
        defer { controller.window?.close() }
        controller.configure(page: .speed, range: .week)
        waitUntil { !controller.isLoading && controller.speedSummary.count == 5 }

        // Separate trend series per SpeedBasisGroup
        XCTAssertEqual(controller.speedTrendChart.series.map(\.group), [.streaming, .endToEnd, .wholeTurn])
        XCTAssertEqual(controller.speedTrendChart.legendItems.map(\.id), ["streaming", "endToEnd", "wholeTurn"])

        // Mixed-basis breakdown bar is visible with all 3 basis groups
        XCTAssertFalse(controller.basisSummaryView.isHidden)
        XCTAssertEqual(controller.basisSummaryView.entries.map(\.group), [.streaming, .endToEnd, .wholeTurn])

        // Dominant KPI headline is pure Streaming median (110), NOT blended overall median (100)
        XCTAssertTrue(controller.kpiStrip.cards[0].valueText.contains("110"))
        XCTAssertEqual(controller.kpiStrip.cards[3].valueText, "5")

        // Model × Tool comparison keeps each (model, source, basisGroup) row separate
        XCTAssertEqual(controller.selectedSpeedSubView, .comparison)
        XCTAssertEqual(controller.numberOfRows(in: controller.speedTableView), 3)
        XCTAssertEqual(controller.cellText(tableView: controller.speedTableView, columnIdentifier: "basisGroup", row: 0), SpeedBasisGroup.streaming.label)
        XCTAssertEqual(controller.cellText(tableView: controller.speedTableView, columnIdentifier: "basisGroup", row: 1), SpeedBasisGroup.endToEnd.label)
        XCTAssertEqual(controller.cellText(tableView: controller.speedTableView, columnIdentifier: "basisGroup", row: 2), SpeedBasisGroup.wholeTurn.label)
        XCTAssertEqual(controller.cellText(tableView: controller.speedTableView, columnIdentifier: "firstToken", row: 1), "—")

        // Hover & metric switch render cleanly
        controller.selectSpeedMetric(.mean)
        XCTAssertEqual(controller.speedTrendChart.metric, .mean)
        controller.speedTrendChart.frame = NSRect(x: 0, y: 0, width: 680, height: 170)
        if let x = controller.speedTrendChart.dayCenterX(at: controller.speedTrendChart.days.count - 1) {
            controller.speedTrendChart.track(at: NSPoint(x: x, y: 80))
            XCTAssertEqual(controller.speedTrendChart.hoveredDayIndex, controller.speedTrendChart.days.count - 1)
        }
        _ = renderToBitmap(controller.speedTrendChart)
    }

    // 6. >250 usage & speed records: no 200 hard cap, reverse chronological order, loadMore pagination, header sorting
    @MainActor
    func testPaginationPast200ReverseOrderAndColumnSorting() throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        let dir = try makeTempDir("TokSpeedHistoryPaging")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = HistoryStore(path: dir.appendingPathComponent("history.sqlite").path)

        let base = Date().addingTimeInterval(-3600)
        var usageBuckets: [UsageBucket] = []
        for i in 1...260 {
            let source: SourceMode = i % 2 == 0 ? .claude : .codex
            let model = i == 260 ? "model-newest" : "model-\(i % 4)"
            let input: Int64 = i == 1 ? 0 : Int64(i * 10)
            let cached: Int64? = i % 3 == 0 ? Int64(i * 2) : nil
            usageBuckets.append(UsageBucket(
                source: source,
                scope: "call:\(i)",
                model: model,
                kind: .call,
                start: base.addingTimeInterval(Double(i)),
                input: input,
                inputReported: i != 1,
                cachedInput: cached,
                output: Int64(i),
                reasoning: 0,
                total: nil,
                complete: true
            ))
        }
        XCTAssertEqual(store.saveUsage(usageBuckets), 260)

        var speedSamples: [SpeedHistorySample] = []
        for i in 1...255 {
            let source: SourceMode = i % 2 == 0 ? .claude : .codex
            let model = i == 255 ? "model-fastest-newest" : "model-\(i % 3)"
            let ttft: Double? = i == 1 ? nil : Double(i) / 100.0
            speedSamples.append(SpeedHistorySample(
                source: source,
                sampleID: "spd-\(i)",
                completedAt: base.addingTimeInterval(Double(i)),
                output: Int64(100 + i),
                duration: 2.0,
                speed: Double(i),
                basis: .stream,
                model: model,
                firstToken: ttft
            ))
        }
        XCTAssertEqual(store.saveSpeedSamples(speedSamples), 255)

        let controller = HistoryWindowController(store: store, installedSourcesProvider: { [.claude, .codex] })
        defer { controller.window?.close() }

        // Usage Calls pagination (260 rows > 200)
        controller.configure(page: .usage, range: .all)
        waitUntil { !controller.isLoading && controller.numberOfRows(in: controller.usageTableView) == 200 }
        XCTAssertEqual(controller.numberOfRows(in: controller.usageTableView), 200)
        XCTAssertTrue(controller.usageHasMore)
        XCTAssertFalse(controller.loadMoreButton.isHidden)
        // Reverse chronological default: newest record (i = 260) is first
        XCTAssertEqual(controller.cellText(tableView: controller.usageTableView, columnIdentifier: "model", row: 0), "model-newest")

        controller.loadMore()
        waitUntil { !controller.isLoadingMore && controller.numberOfRows(in: controller.usageTableView) == 260 }
        XCTAssertEqual(controller.numberOfRows(in: controller.usageTableView), 260)
        XCTAssertFalse(controller.usageHasMore)
        XCTAssertTrue(controller.loadMoreButton.isHidden)

        // Header sort on Usage Calls: sort by input ascending -> NULL (missing input, i = 1) must stay NULLS LAST!
        controller.toggleSort(columnIdentifier: "input", for: controller.usageTableView) // default descending
        waitUntil { !controller.isLoading }
        controller.toggleSort(columnIdentifier: "input", for: controller.usageTableView) // ascending
        waitUntil { !controller.isLoading }
        XCTAssertEqual(controller.cellText(tableView: controller.usageTableView, columnIdentifier: "input", row: 0), Fmt.int(20))
        controller.loadMore()
        waitUntil { !controller.isLoadingMore && controller.numberOfRows(in: controller.usageTableView) == 260 }
        XCTAssertEqual(controller.cellText(tableView: controller.usageTableView, columnIdentifier: "input", row: 259), "—")

        // Usage By tool & By day subviews
        controller.selectUsageSubView(.bySource)
        waitUntil { !controller.isLoading && controller.numberOfRows(in: controller.usageTableView) == 2 }
        XCTAssertEqual(controller.numberOfRows(in: controller.usageTableView), 2)
        controller.toggleSort(columnIdentifier: "source", for: controller.usageTableView)
        XCTAssertEqual(controller.cellText(tableView: controller.usageTableView, columnIdentifier: "source", row: 0), SourceMode.claude.label)

        controller.selectUsageSubView(.byDay)
        waitUntil { !controller.isLoading && controller.numberOfRows(in: controller.usageTableView) >= 1 }
        XCTAssertGreaterThanOrEqual(controller.numberOfRows(in: controller.usageTableView), 1)

        // Speed Samples pagination (255 rows > 200)
        controller.configure(page: .speed, range: .all)
        waitUntil { !controller.isLoading }
        controller.selectSpeedSubView(.samples)
        waitUntil { !controller.isLoading && controller.numberOfRows(in: controller.speedTableView) == 200 }
        XCTAssertEqual(controller.numberOfRows(in: controller.speedTableView), 200)
        XCTAssertTrue(controller.speedHasMore)
        XCTAssertEqual(controller.cellText(tableView: controller.speedTableView, columnIdentifier: "model", row: 0), "model-fastest-newest")

        controller.loadMore()
        waitUntil { !controller.isLoadingMore && controller.numberOfRows(in: controller.speedTableView) == 255 }
        XCTAssertEqual(controller.numberOfRows(in: controller.speedTableView), 255)
        XCTAssertFalse(controller.speedHasMore)

        // Speed Samples sort by speed ascending -> smallest speed (1.0) first
        controller.toggleSort(columnIdentifier: "speed", for: controller.speedTableView) // default descending
        waitUntil { !controller.isLoading }
        controller.toggleSort(columnIdentifier: "speed", for: controller.speedTableView) // ascending
        waitUntil { !controller.isLoading }
        XCTAssertEqual(controller.cellText(tableView: controller.speedTableView, columnIdentifier: "speed", row: 0), "1.0 tok/s")

        // Speed By day subview
        controller.selectSpeedSubView(.byDay)
        waitUntil { !controller.isLoading && controller.numberOfRows(in: controller.speedTableView) >= 1 }
        XCTAssertGreaterThanOrEqual(controller.numberOfRows(in: controller.speedTableView), 1)
    }

    // 7. Deminiaturize triggers automatic reload
    @MainActor
    func testWindowDidDeminiaturizeTriggersReload() throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        let dir = try makeTempDir("TokSpeedHistoryDeminiaturize")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = HistoryStore(path: dir.appendingPathComponent("history.sqlite").path)

        let controller = HistoryWindowController(store: store, installedSourcesProvider: { [.claude] })
        defer { controller.window?.close() }
        controller.configure(page: .usage, range: .week)
        waitUntil { !controller.isLoading }
        XCTAssertEqual(controller.numberOfRows(in: controller.usageTableView), 0)

        let beforeCount = controller.reloadCount
        _ = store.saveUsage([
            UsageBucket(source: .claude, scope: "call:after-min", model: "claude-opus", kind: .call, start: Date(),
                        input: 800, inputReported: true, cachedInput: 200, output: 150, reasoning: 0, total: nil, complete: true)
        ])

        controller.windowDidDeminiaturize(Notification(name: NSWindow.didDeminiaturizeNotification, object: controller.window))
        XCTAssertEqual(controller.reloadCount, beforeCount + 1)
        waitUntil { !controller.isLoading && controller.numberOfRows(in: controller.usageTableView) == 1 }
        XCTAssertEqual(controller.numberOfRows(in: controller.usageTableView), 1)
    }

    // 8. SpeedTrendChartView Y-axis max only considers visible dayKeys
    @MainActor
    func testSpeedTrendChartVisibleMaxIgnoresPointsOutsideVisibleRange() {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let outOfRangeDay = cal.date(byAdding: .day, value: -30, to: today)!

        let points = [
            SpeedDailyPoint(
                day: outOfRangeDay,
                dayKey: HistoryCalendarAxis.dayKey(for: outOfRangeDay, calendar: cal),
                basisGroup: .streaming,
                count: 5,
                mean: 950,
                median: 900,
                p90: 980
            ),
            SpeedDailyPoint(
                day: today,
                dayKey: HistoryCalendarAxis.dayKey(for: today, calendar: cal),
                basisGroup: .streaming,
                count: 5,
                mean: 85,
                median: 80,
                p90: 95
            )
        ]

        let chart = SpeedTrendChartView(frame: NSRect(x: 0, y: 0, width: 640, height: 170))
        chart.update(points: points, range: .week, metric: .median, now: today, calendar: cal)
        XCTAssertEqual(chart.visibleMaxValue, 80, accuracy: 1e-9,
                       "Visible Y-axis upper bound must ignore points outside the active dayKeys window")
        chart.update(points: points, range: .week, metric: .mean, now: today, calendar: cal)
        XCTAssertEqual(chart.visibleMaxValue, 85, accuracy: 1e-9)
        _ = renderToBitmap(chart)
    }
}
