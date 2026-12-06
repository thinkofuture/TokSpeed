import AppKit
import Foundation
@testable import TokSpeedApp
import XCTest

final class MultiToolLayoutAndRegistryTests: XCTestCase {
    // MARK: - 1. SourceRegistry Integrity & Dynamic SQL Accounting

    func testSourceRegistryCompletenessAndMetadata() {
        let nonAutoCases = SourceMode.allCases.filter { $0 != .auto }
        XCTAssertEqual(SourceRegistry.orderedDescriptors.count, nonAutoCases.count)
        XCTAssertEqual(Set(SourceRegistry.orderedSources), Set(nonAutoCases))
        XCTAssertEqual(SourceRegistry.orderedSources, ToolOrder.popular)
        XCTAssertEqual(SourceRegistry.orderedSources, SourceMode.allTools)
        XCTAssertNil(SourceRegistry.descriptor(for: .auto))
        XCTAssertEqual(
            Array(SourceRegistry.orderedSources.prefix(6)),
            [.claude, .codex, .opencode, .antigravity, .hermes, .cursor]
        )

        let readers = SourceRegistry.makeReaders()
        XCTAssertEqual(Set(readers.keys), Set(SourceRegistry.orderedSources))
        for (source, reader) in readers {
            XCTAssertEqual(reader.source, source)
        }

        let usageCollectors = SourceRegistry.makeDefaultUsageCollectors()
        let speedBackfillers = SourceRegistry.makeDefaultSpeedBackfillers()
        XCTAssertEqual(Set(usageCollectors.map(\.source)), Set(SourceRegistry.orderedSources))
        let expectedBackfillSources = SourceRegistry.orderedDescriptors
            .filter { $0.makeSpeedBackfiller != nil }
            .map(\.source)
        XCTAssertEqual(Set(speedBackfillers.map(\.source)), Set(expectedBackfillSources))
        XCTAssertTrue(SourceRegistry.extraBinSubdirs.contains(".opencode/bin"))

        for descriptor in SourceRegistry.orderedDescriptors {
            XCTAssertEqual(SourceRegistry.descriptor(for: descriptor.source)?.source, descriptor.source)
            XCTAssertFalse(descriptor.label.isEmpty)
            XCTAssertFalse(descriptor.fallbackSymbol.isEmpty)
            XCTAssertFalse(descriptor.logoName.isEmpty)
            XCTAssertEqual(descriptor.source.label, descriptor.label)
            XCTAssertEqual(descriptor.source.symbol, descriptor.fallbackSymbol)
            XCTAssertTrue(descriptor.palette.isValid, "Invalid palette for \(descriptor.source.rawValue)")
            XCTAssertNotEqual(descriptor.palette.dark, descriptor.palette.light)
            XCTAssertNotNil(ProviderLogo.image(descriptor.source), "Missing SVG logo for \(descriptor.source.rawValue)")

            // Verify PanelStyle.traceColor maps registry sRGB accurately in both dark and light appearances.
            for (appearanceName, expectedRGB) in [
                (NSAppearance.Name.darkAqua, descriptor.palette.dark),
                (NSAppearance.Name.aqua, descriptor.palette.light)
            ] {
                NSAppearance(named: appearanceName)!.performAsCurrentDrawingAppearance {
                    let resolved = PanelStyle.traceColor(for: descriptor.source).usingColorSpace(.sRGB)!
                    XCTAssertEqual(Double(resolved.redComponent), expectedRGB.red, accuracy: 0.001)
                    XCTAssertEqual(Double(resolved.greenComponent), expectedRGB.green, accuracy: 0.001)
                    XCTAssertEqual(Double(resolved.blueComponent), expectedRGB.blue, accuracy: 0.001)
                }
            }
        }
    }

    func testDynamicSQLAccountingExpressionsFromRegistry() throws {
        let expectedSeparateCache = Set(
            SourceRegistry.orderedDescriptors
                .filter { $0.cacheAccounting == .separateFromInput }
                .map(\.source.rawValue)
        )
        XCTAssertEqual(Set(SourceRegistry.separateCacheSourceRawValues), expectedSeparateCache)
        XCTAssertTrue(Set(["claude", "opencode", "antigravity", "pi"]).isSubset(of: expectedSeparateCache))
        XCTAssertFalse(expectedSeparateCache.contains("qwen"))
        XCTAssertEqual(Set(SourceRegistry.separateReasoningSourceRawValues), Set(["opencode", "antigravity"]))

        let cacheSQL = HistoryStore.cacheDenominatorExprSQL
        for raw in SourceRegistry.separateCacheSourceRawValues {
            XCTAssertTrue(cacheSQL.contains("'\(raw)'"), "cacheDenominatorExprSQL missing \(raw)")
        }
        let reasoningSQL = HistoryStore.reasoningDenominatorExprSQL
        for raw in SourceRegistry.separateReasoningSourceRawValues {
            XCTAssertTrue(reasoningSQL.contains("'\(raw)'"), "reasoningDenominatorExprSQL missing \(raw)")
        }

        // Verify SQL identifier sanitization helper rejects unsafe inputs and handles empty sets.
        XCTAssertNil(HistoryStore.sqlSafeSourceInPredicate([]))
        XCTAssertNil(HistoryStore.sqlSafeSourceInPredicate(["bad'; DROP TABLE usage_buckets; --", ""]))
        XCTAssertEqual(
            HistoryStore.sqlSafeSourceInPredicate(["claude", "bad'quote", "gemini-cli", "kimi_code"]),
            "source IN ('claude', 'gemini-cli', 'kimi_code')"
        )

        // End-to-end check in SQLite: separate cache source adds input + cached; included source uses input.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokspeed-registry-sql-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = HistoryStore(path: tempDir.appendingPathComponent("history.sqlite").path)
        let now = Date()

        _ = store.saveUsage([
            UsageBucket(source: .claude, scope: "c1", model: "claude-opus", kind: .call, start: now,
                        input: 100, inputReported: true, cachedInput: 300, output: 50, reasoning: 0, total: nil, complete: true),
            UsageBucket(source: .codex, scope: "x1", model: "gpt-5", kind: .call, start: now,
                        input: 400, inputReported: true, cachedInput: 100, output: 100, reasoning: 40, total: nil, complete: true),
            UsageBucket(source: .opencode, scope: "o1", model: "sonnet", kind: .call, start: now,
                        input: 100, inputReported: true, cachedInput: 100, output: 60, reasoning: 40, total: nil, complete: true)
        ])

        let claudeSummary = store.usageSummary(query: UsageQuery(sources: [.claude]))
        XCTAssertEqual(claudeSummary.cacheHitRate ?? -1, 300.0 / 400.0, accuracy: 0.0001)

        let codexSummary = store.usageSummary(query: UsageQuery(sources: [.codex]))
        XCTAssertEqual(codexSummary.cacheHitRate ?? -1, 100.0 / 400.0, accuracy: 0.0001)
        XCTAssertEqual(codexSummary.reasoningRate ?? -1, 40.0 / 100.0, accuracy: 0.0001)

        let opencodeSummary = store.usageSummary(query: UsageQuery(sources: [.opencode]))
        XCTAssertEqual(opencodeSummary.cacheHitRate ?? -1, 100.0 / 200.0, accuracy: 0.0001)
        XCTAssertEqual(opencodeSummary.reasoningRate ?? -1, 40.0 / 100.0, accuracy: 0.0001)
    }

    // MARK: - 2. CardGridLayout (0...15 items) & SpeedPanelView Multi-Row Geometry

    func testCardGridLayoutRowsColumnsGeometryForZeroThroughFifteen() {
        let width = PanelStyle.plotWidth // 328pt
        let rowHeight = SpeedPanelView.legendHeight // 52pt
        let xOffset = PanelStyle.inset // 16pt

        let expected: [(count: Int, rows: Int, columns: Int)] = [
            (0, 0, 0),
            (1, 1, 1),
            (2, 1, 2),
            (3, 1, 3),
            (4, 1, 4),
            (5, 1, 5),
            (6, 2, 3),
            (7, 2, 4),
            (8, 2, 4),
            (9, 2, 5),
            (10, 2, 5),
            (11, 3, 4),
            (12, 3, 4),
            (13, 3, 5),
            (14, 3, 5),
            (15, 3, 5)
        ]

        for spec in expected {
            let grid = CardGridLayout(count: spec.count, width: width, rowHeight: rowHeight, xOffset: xOffset)
            XCTAssertEqual(grid.rows, spec.rows, "count=\(spec.count)")
            XCTAssertEqual(grid.columns, spec.columns, "count=\(spec.count)")

            if spec.count == 0 {
                XCTAssertEqual(grid.totalHeight, rowHeight)
                XCTAssertEqual(grid.frame(at: 0), .zero)
                continue
            }

            XCTAssertGreaterThanOrEqual(grid.slotWidth, 65.6 - 0.001, "Card width too narrow at count=\(spec.count)")
            let expectedHeight = CGFloat(spec.rows) * rowHeight + CGFloat(spec.rows - 1) * CardGridLayout.rowSpacing
            XCTAssertEqual(grid.totalHeight, expectedHeight, accuracy: 0.001, "count=\(spec.count)")

            let frames = (0..<spec.count).map { grid.frame(at: $0) }
            // Row 0 sits at the top (maxY == totalHeight); last row sits at y = 0.
            XCTAssertEqual(frames.first!.maxY, grid.totalHeight, accuracy: 0.001, "count=\(spec.count)")
            XCTAssertEqual(frames.last!.minY, 0, accuracy: 0.001, "count=\(spec.count)")
            XCTAssertEqual(frames.first!.minX, xOffset, accuracy: 0.001, "count=\(spec.count)")
            // First row is always full and reaches xOffset + width.
            XCTAssertEqual(frames[spec.columns - 1].maxX, xOffset + width, accuracy: 0.001, "count=\(spec.count)")
            // Last row is left-aligned.
            let lastRowStart = (spec.rows - 1) * spec.columns
            XCTAssertEqual(frames[lastRowStart].minX, xOffset, accuracy: 0.001, "count=\(spec.count)")

            // Strict vertical row ordering & non-overlapping check.
            for r in 0..<(spec.rows - 1) {
                let upper = frames[r * spec.columns]
                let lower = frames[(r + 1) * spec.columns]
                XCTAssertEqual(upper.minY - lower.maxY, CardGridLayout.rowSpacing, accuracy: 0.001)
            }
            for i in frames.indices {
                XCTAssertEqual(grid.row(of: i), i / spec.columns)
                XCTAssertEqual(grid.column(of: i), i % spec.columns)
                for j in (i + 1)..<frames.count {
                    XCTAssertFalse(frames[i].intersects(frames[j]), "Frames \(i) and \(j) overlap at count=\(spec.count)")
                }
            }
        }
    }

    @MainActor
    func testSpeedPanelDynamicHeightAndChartSubviewResizeAndOpenMenuSync() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)

        // Single-row height matches legacy constant; 6-tool 2-row adds rowHeight + rowSpacing (56pt).
        let singleRowPanel = SpeedPanelView(sources: Array(ToolOrder.popular.prefix(5)), layout: .chart)
        XCTAssertEqual(singleRowPanel.frame.height, SpeedPanelView.height, accuracy: 0.001)
        XCTAssertEqual(singleRowPanel.chart.frame.minY, SpeedPanelView.chartY, accuracy: 0.001)

        let sixTools = Array(ToolOrder.popular.prefix(6))
        let twoRowPanel = SpeedPanelView(sources: sixTools, layout: .chart)
        let expectedTwoRowDelta = SpeedPanelView.legendHeight + CardGridLayout.rowSpacing
        XCTAssertEqual(twoRowPanel.frame.height, SpeedPanelView.height + expectedTwoRowDelta, accuracy: 0.001)
        XCTAssertEqual(twoRowPanel.chart.frame.minY, SpeedPanelView.chartY + expectedTwoRowDelta, accuracy: 0.001)

        // 15-platform full 3x5 grid panel geometry check.
        let fullPanel = SpeedPanelView(sources: ToolOrder.popular, layout: .chart)
        XCTAssertEqual(fullPanel.cards.count, 15)
        XCTAssertEqual(fullPanel.cardGrid.rows, 3)
        XCTAssertEqual(fullPanel.cardGrid.columns, 5)
        XCTAssertEqual(fullPanel.frame.height, SpeedPanelView.height + 2 * expectedTwoRowDelta, accuracy: 0.001)
        XCTAssertEqual(fullPanel.chart.frame.minY, SpeedPanelView.chartY + 2 * expectedTwoRowDelta, accuracy: 0.001)

        // Resizing a .chart SummaryMenuView keeps icon centered and valueLabel spanning width - 4.
        let card = SummaryMenuView(source: .claude, frame: NSRect(x: 0, y: 0, width: 80, height: 52), layout: .chart)
        card.setFrameSize(NSSize(width: 109, height: 52))
        let icon = card.subviews.compactMap { $0 as? NSImageView }.first!
        let valueLabel = card.subviews.compactMap { $0 as? NSTextField }.first!
        XCTAssertEqual(icon.frame.midX, card.bounds.midX, accuracy: 0.001)
        XCTAssertEqual(valueLabel.frame.width, card.bounds.width - 4, accuracy: 0.001)

        // Open menu updates panel height dynamically when visible tool count crosses 5 <-> 6 boundary.
        let suite = "io.github.thinkofuture.tokspeed.m21.menu.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokspeed-m21-menu-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = HistoryStore(path: tempDir.appendingPathComponent("history.sqlite").path)
        let collector = UsageCollector(store: store, collectors: [])

        let delegate = AppDelegate(
            defaults: defaults,
            detectInstalledTools: { Set(sixTools) },
            historyStore: store,
            usageCollector: collector
        )
        delegate.setToolVisible(.cursor, visible: false)
        XCTAssertEqual(delegate.toolOrder.count, 5)

        let menu = NSMenu()
        delegate.menuWillOpen(menu)
        defer { delegate.menuDidClose(menu) }

        let initialPanel = menu.items.first?.view as? SpeedPanelView
        XCTAssertEqual(initialPanel?.cards.count, 5)
        XCTAssertEqual(initialPanel?.cardGrid.rows, 1)
        let initialHeight = initialPanel?.frame.height ?? 0

        // Unhide 6th tool while menu is open -> panel swaps to 2 rows and grows by 56pt.
        delegate.setToolVisible(.cursor, visible: true)
        let grownPanel = menu.items.first?.view as? SpeedPanelView
        XCTAssertEqual(grownPanel?.cards.count, 6)
        XCTAssertEqual(grownPanel?.cardGrid.rows, 2)
        XCTAssertEqual(grownPanel?.frame.height ?? 0, initialHeight + expectedTwoRowDelta, accuracy: 0.001)

        // Hide 6th tool again while menu is open -> panel shrinks back to 1 row.
        delegate.setToolVisible(.cursor, visible: false)
        let shrunkPanel = menu.items.first?.view as? SpeedPanelView
        XCTAssertEqual(shrunkPanel?.cards.count, 5)
        XCTAssertEqual(shrunkPanel?.cardGrid.rows, 1)
        XCTAssertEqual(shrunkPanel?.frame.height ?? 0, initialHeight, accuracy: 0.001)
    }

    // MARK: - 3. MenuCardReorder 2D Cross-Row Hit Testing & Insertion Line Disambiguation

    func testMenuCardReorder2DCrossRowAndDisambiguation() {
        let grid6 = CardGridLayout(count: 6, width: PanelStyle.plotWidth, rowHeight: 52, xOffset: 16)
        let frames6 = (0..<6).map { grid6.frame(at: $0) }
        XCTAssertTrue(MenuCardReorder.hasMultipleRows(frames: frames6))

        let grid5 = CardGridLayout(count: 5, width: PanelStyle.plotWidth, rowHeight: 52, xOffset: 16)
        let frames5 = (0..<5).map { grid5.frame(at: $0) }
        XCTAssertFalse(MenuCardReorder.hasMultipleRows(frames: frames5))

        // Row 0 = [0, 1, 2] at y = 56...108; Row 1 = [3, 4, 5] at y = 0...52.
        // Cross-row drop: drag card 0 to left half of card 4 -> slot 4, index 3.
        let leftOfCard4 = NSPoint(x: frames6[4].minX + 10, y: frames6[4].midY)
        let crossDest = MenuCardReorder.destination(at: leftOfCard4, frames: frames6, from: 0, vertical: false)
        XCTAssertEqual(crossDest, MenuCardReorder.Destination(index: 3, slot: 4, atRowEnd: false))

        // Cross-row upward drop: drag card 5 to left half of card 1 -> slot 1, index 1.
        let leftOfCard1 = NSPoint(x: frames6[1].minX + 10, y: frames6[1].midY)
        let upwardDest = MenuCardReorder.destination(at: leftOfCard1, frames: frames6, from: 5, vertical: false)
        XCTAssertEqual(upwardDest, MenuCardReorder.Destination(index: 1, slot: 1, atRowEnd: false))

        // Disambiguation: Row 0 trailing edge (right half of card 2) vs Row 1 leading edge (left half of card 3).
        let row0EndPoint = NSPoint(x: frames6[2].maxX - 10, y: frames6[2].midY)
        let row1StartPoint = NSPoint(x: frames6[3].minX + 10, y: frames6[3].midY)
        let row0EndDest = MenuCardReorder.destination(at: row0EndPoint, frames: frames6, from: 0, vertical: false)
        let row1StartDest = MenuCardReorder.destination(at: row1StartPoint, frames: frames6, from: 0, vertical: false)

        XCTAssertEqual(row0EndDest, MenuCardReorder.Destination(index: 2, slot: 3, atRowEnd: true))
        XCTAssertEqual(row1StartDest, MenuCardReorder.Destination(index: 2, slot: 3, atRowEnd: false))
        XCTAssertNotEqual(row0EndDest, row1StartDest)

        let row0EndLine = MenuCardReorder.insertionLineFrame(for: row0EndDest!, cardFrames: frames6, vertical: false, isFlipped: false)
        let row1StartLine = MenuCardReorder.insertionLineFrame(for: row1StartDest!, cardFrames: frames6, vertical: false, isFlipped: false)
        // Row 0 end line sits on right edge of card 2 (Row 0); Row 1 start line sits on left edge of card 3 (Row 1).
        XCTAssertEqual(row0EndLine.minX, frames6[2].maxX - 2, accuracy: 0.001)
        XCTAssertEqual(row0EndLine.midY, frames6[2].midY, accuracy: 0.001)
        XCTAssertEqual(row1StartLine.minX, frames6[3].minX, accuracy: 0.001)
        XCTAssertEqual(row1StartLine.midY, frames6[3].midY, accuracy: 0.001)
        XCTAssertNotEqual(row0EndLine.midY, row1StartLine.midY)

        // Same disambiguation when dragging from Row 1 (card 5) to boundary slot 3.
        let from5ToRow0End = MenuCardReorder.destination(at: row0EndPoint, frames: frames6, from: 5, vertical: false)
        let from5ToRow1Start = MenuCardReorder.destination(at: row1StartPoint, frames: frames6, from: 5, vertical: false)
        XCTAssertEqual(from5ToRow0End, MenuCardReorder.Destination(index: 3, slot: 3, atRowEnd: true))
        XCTAssertEqual(from5ToRow1Start, MenuCardReorder.Destination(index: 3, slot: 3, atRowEnd: false))

        // No-op boundary checks: card 2 to left of card 3, and card 3 to right of card 2.
        XCTAssertNil(MenuCardReorder.destination(at: row1StartPoint, frames: frames6, from: 2, vertical: false))
        XCTAssertNil(MenuCardReorder.destination(at: row0EndPoint, frames: frames6, from: 3, vertical: false))

        // Inter-row 4pt gap (y in 52..<56): never flickers to nil when moving across rows.
        let gapNearUpper = NSPoint(x: frames6[1].minX + 8, y: 54.5)
        let gapNearLower = NSPoint(x: frames6[4].minX + 8, y: 53.5)
        XCTAssertEqual(
            MenuCardReorder.destination(at: gapNearUpper, frames: frames6, from: 5, vertical: false),
            MenuCardReorder.Destination(index: 1, slot: 1, atRowEnd: false)
        )
        XCTAssertEqual(
            MenuCardReorder.destination(at: gapNearLower, frames: frames6, from: 0, vertical: false),
            MenuCardReorder.Destination(index: 3, slot: 4, atRowEnd: false)
        )
    }

    func testMenuCardReorderPartialLastRowEmptyRightArea() {
        for count in [7, 9] {
            let grid = CardGridLayout(count: count, width: PanelStyle.plotWidth, rowHeight: 52, xOffset: 16)
            let frames = (0..<count).map { grid.frame(at: $0) }
            let lastCard = frames[count - 1]
            // Empty space to the right of the last card on the bottom row (within union rect width).
            let emptyRightPoint = NSPoint(x: lastCard.maxX + grid.slotWidth * 0.5, y: lastCard.midY)

            let destFromFirst = MenuCardReorder.destination(at: emptyRightPoint, frames: frames, from: 0, vertical: false)
            XCTAssertEqual(
                destFromFirst,
                MenuCardReorder.Destination(index: count - 1, slot: count, atRowEnd: false),
                "Empty right area in \(count)-card grid must drop at end of last row"
            )
            let line = MenuCardReorder.insertionLineFrame(for: destFromFirst!, cardFrames: frames, vertical: false, isFlipped: false)
            XCTAssertEqual(line.minX, lastCard.maxX - 2, accuracy: 0.001)
            XCTAssertEqual(line.midY, lastCard.midY, accuracy: 0.001)

            // Dragging the last card into the empty space beside itself is a no-op.
            XCTAssertNil(MenuCardReorder.destination(at: emptyRightPoint, frames: frames, from: count - 1, vertical: false))
        }
    }

    // MARK: - 4. History Multi-Tool Legend Wrapping (10 & 15 Platforms) & Stacked Tooltip

    @MainActor
    func testHistoryLegendFifteenPlatformWrappingAndBounds() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)

        let items = ToolOrder.popular.map { source in
            HistoryLegendItem(
                id: source.rawValue,
                label: source.label,
                color: PanelStyle.traceColor(for: source)
            )
        }
        XCTAssertEqual(items.count, 15)

        // Single-row compact case (3 items at 600pt) stays 18pt tall.
        let legend = HistoryLegendView(frame: NSRect(x: 0, y: 0, width: 600, height: 18))
        legend.items = Array(items.prefix(3))
        XCTAssertEqual(legend.intrinsicContentSize.height, HistoryLegendView.rowHeight)

        // Verify both 10-item and full 15-platform sets wrap cleanly into multiple rows at 520pt with zero overlap.
        for subsetCount in [10, 15] {
            let subset = Array(items.prefix(subsetCount))
            legend.preferredMaxLayoutWidth = 520
            legend.items = subset
            let intrinsic = legend.intrinsicContentSize
            XCTAssertGreaterThan(intrinsic.height, HistoryLegendView.rowHeight, "\(subsetCount) items must wrap onto multiple rows")
            XCTAssertLessThanOrEqual(intrinsic.width, 520.001)

            let placed = legend.placedItems(in: 520, height: intrinsic.height)
            XCTAssertEqual(placed.count, subsetCount)
            let rowCount = (placed.map(\.row).max() ?? 0) + 1
            XCTAssertGreaterThanOrEqual(rowCount, subsetCount == 15 ? 3 : 2)
            for entry in placed {
                XCTAssertGreaterThanOrEqual(entry.frame.minX, -0.001)
                XCTAssertLessThanOrEqual(entry.frame.maxX, 520.001)
                XCTAssertGreaterThanOrEqual(entry.frame.minY, -0.001)
                XCTAssertLessThanOrEqual(entry.frame.maxY, intrinsic.height + 0.001)
            }
            for i in placed.indices {
                for j in (i + 1)..<placed.count {
                    XCTAssertFalse(placed[i].frame.intersects(placed[j].frame), "Legend items \(i) and \(j) overlap at count=\(subsetCount)")
                }
            }
        }

        // Verify HistoryCardContainerView gives legend enough vertical room when laid out with all 15 platforms.
        let container = HistoryCardContainerView(frame: NSRect(x: 0, y: 0, width: 720, height: 240))
        container.titleLabel.stringValue = "Daily token breakdown"
        container.legendView.items = items
        container.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(container.legendView.frame.height, HistoryLegendView.rowHeight)

        // Verify drawing wrapped 15-platform legend into a bitmap succeeds cleanly.
        let finalIntrinsic = legend.intrinsicContentSize
        legend.frame = NSRect(x: 0, y: 0, width: 520, height: finalIntrinsic.height)
        let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(ceil(legend.bounds.width)),
            pixelsHigh: Int(ceil(legend.bounds.height)),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        legend.draw(legend.bounds)
        NSGraphicsContext.restoreGraphicsState()
    }

    @MainActor
    func testUsageStackedBarTooltipSupportsTenPlatforms() {
        let now = Calendar.current.startOfDay(for: Date())
        let segments = (1...10).map { idx in
            UsageStackedBarChartView.Segment(
                id: "src-\(idx)",
                label: "Tool \(idx)",
                color: HistoryChartPalette.modelColor(at: idx % HistoryChartPalette.modelColors.count),
                total: Int64(idx * 1_000),
                input: Int64(idx * 800),
                cachedInput: nil,
                output: Int64(idx * 200),
                reasoning: 0,
                count: idx
            )
        }
        let slot = UsageStackedBarChartView.DaySlot(
            day: now,
            dayKey: HistoryCalendarAxis.dayKey(for: now),
            total: segments.reduce(0) { $0 + $1.total },
            count: segments.reduce(0) { $0 + $1.count },
            segments: segments
        )
        let lines = UsageStackedBarChartView.tooltipLines(for: slot)
        XCTAssertEqual(lines.count, 10)
        XCTAssertEqual(lines.first?.label, "Tool 10")
        XCTAssertEqual(lines.last?.label, "Tool 1")

        // Render a 10-line tooltip inside a 152pt-tall chart bounds (triggers 2-column compact layout cleanly).
        let bounds = NSRect(x: 0, y: 0, width: 640, height: 152)
        let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(bounds.width),
            pixelsHigh: Int(bounds.height),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        HistoryChartTooltipRenderer.draw(
            title: "Today",
            subtitle: "Total: 55K · 55 calls",
            lines: lines,
            anchor: NSPoint(x: 320, y: 76),
            in: bounds
        )
        NSGraphicsContext.restoreGraphicsState()
    }

    // MARK: - 5. Official SVG Logos Full-Catalog & Geometry Regression

    func testAllFifteenOfficialProviderLogosParseAndRenderGeometry() throws {
        XCTAssertEqual(SourceRegistry.orderedDescriptors.count, 15)

        let logosRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources/Logos")

        let dRegex = try NSRegularExpression(pattern: #"\bd="([^"]+)""#)
        let forbiddenTokens = ["<rect", "<circle", "<ellipse", "<polygon", "<polyline", "<line", "<style", "<defs", "transform", "stroke"]

        for descriptor in SourceRegistry.orderedDescriptors {
            let fileName = "\(descriptor.logoName).svg"
            let svg = try String(contentsOf: logosRoot.appendingPathComponent(fileName), encoding: .utf8)
            XCTAssertTrue(svg.contains(#"fill="white""#), "\(fileName) must specify fill=\"white\"")
            XCTAssertTrue(svg.contains("viewBox=\""), "\(fileName) must specify viewBox")
            let lowered = svg.lowercased()
            for token in forbiddenTokens {
                XCTAssertFalse(lowered.contains(token), "\(fileName) must not contain \(token)")
            }

            let matches = dRegex.matches(in: svg, range: NSRange(svg.startIndex..., in: svg))
            XCTAssertFalse(matches.isEmpty, "\(fileName) must have at least one <path d=...>")
            for match in matches {
                let d = String(svg[Range(match.range(at: 1), in: svg)!])
                XCTAssertFalse(d.contains("A") || d.contains("a"), "\(fileName) must not contain arc commands A/a")
            }

            let parsed = try XCTUnwrap(ProviderLogo.parsePath(svg), "\(fileName) failed ProviderLogo.parsePath")
            let bounds = parsed.bounds
            XCTAssertGreaterThan(bounds.width, 0, "\(fileName) width must be positive")
            XCTAssertGreaterThan(bounds.height, 0, "\(fileName) height must be positive")
            let aspect = bounds.width / bounds.height
            XCTAssertGreaterThanOrEqual(aspect, 0.5, "\(fileName) aspect ratio unexpectedly narrow: \(aspect)")
            XCTAssertLessThanOrEqual(aspect, 2.0, "\(fileName) aspect ratio unexpectedly wide: \(aspect)")

            // Verify ProviderLogo.image renders non-empty ink pixels with reasonable coverage.
            let image = try XCTUnwrap(ProviderLogo.image(descriptor.source), "ProviderLogo.image nil for \(descriptor.source.rawValue)")
            XCTAssertTrue(image.isTemplate, "\(descriptor.source.rawValue) logo must be template")
            XCTAssertEqual(image.size, NSSize(width: 18, height: 18))

            let dim = 36
            let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: dim,
                pixelsHigh: dim,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            )!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            NSColor.clear.setFill()
            NSRect(x: 0, y: 0, width: dim, height: dim).fill()
            image.draw(in: NSRect(x: 0, y: 0, width: dim, height: dim))
            NSGraphicsContext.restoreGraphicsState()

            var inked = 0
            for y in 0..<dim {
                for x in 0..<dim {
                    if let color = rep.colorAt(x: x, y: y), color.alphaComponent > 0.25 {
                        inked += 1
                    }
                }
            }
            let coverage = Double(inked) / Double(dim * dim)
            XCTAssertGreaterThan(coverage, 0.05, "\(fileName) rendered nearly blank (coverage=\(coverage))")
            XCTAssertLessThan(coverage, 0.95, "\(fileName) rendered almost solid fill (coverage=\(coverage))")
        }

        // Regression: cline.svg must preserve outer outline + both rounded capsule eyes (3 <path> elements).
        let clineSVG = try String(contentsOf: logosRoot.appendingPathComponent("cline.svg"), encoding: .utf8)
        XCTAssertEqual(dRegex.numberOfMatches(in: clineSVG, range: NSRange(clineSVG.startIndex..., in: clineSVG)), 3)
        let clinePath = try XCTUnwrap(ProviderLogo.parsePath(clineSVG))
        XCTAssertTrue(clinePath.contains(NSPoint(x: 42.1, y: 64.2)), "Cline left eye must be filled")
        XCTAssertTrue(clinePath.contains(NSPoint(x: 70.9, y: 64.2)), "Cline right eye must be filled")
        XCTAssertFalse(clinePath.contains(NSPoint(x: 56.5, y: 64.2)), "Cline center face interior must remain hollow")

        // Regression: copilot.svg arc-to-cubic conversion must keep helmet filled, visor hollow, and both eyes filled.
        let copilotSVG = try String(contentsOf: logosRoot.appendingPathComponent("copilot.svg"), encoding: .utf8)
        XCTAssertEqual(dRegex.numberOfMatches(in: copilotSVG, range: NSRange(copilotSVG.startIndex..., in: copilotSVG)), 2)
        let copilotPath = try XCTUnwrap(ProviderLogo.parsePath(copilotSVG))
        XCTAssertTrue(copilotPath.contains(NSPoint(x: 12.0, y: 3.5)), "Copilot helmet top must be filled")
        XCTAssertFalse(copilotPath.contains(NSPoint(x: 12.0, y: 16.0)), "Copilot visor cavity must remain hollow")
        XCTAssertTrue(copilotPath.contains(NSPoint(x: 9.5, y: 16.25)), "Copilot left eye must be filled")
        XCTAssertTrue(copilotPath.contains(NSPoint(x: 14.5, y: 16.25)), "Copilot right eye must be filled")

        // Regression: lmstudio.svg arc-to-cubic conversion must keep outer badge filled and all 4 pill bars punched out.
        let lmstudioSVG = try String(contentsOf: logosRoot.appendingPathComponent("lmstudio.svg"), encoding: .utf8)
        let lmstudioPath = try XCTUnwrap(ProviderLogo.parsePath(lmstudioSVG))
        XCTAssertTrue(lmstudioPath.contains(NSPoint(x: 2.0, y: 12.0)), "LM Studio outer badge must be filled")
        for barPoint in [
            NSPoint(x: 10.5, y: 6.375),
            NSPoint(x: 13.5, y: 10.125),
            NSPoint(x: 10.5, y: 13.875),
            NSPoint(x: 13.5, y: 17.625)
        ] {
            XCTAssertFalse(lmstudioPath.contains(barPoint), "LM Studio inner pill cutout at \(barPoint) must remain hollow")
        }
    }

    func testTokSpeedAppStatusLogoParseAndRenderGeometry() throws {
        let logosRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources/Logos")

        let svg = try String(contentsOf: logosRoot.appendingPathComponent("tokspeed.svg"), encoding: .utf8)
        XCTAssertTrue(svg.contains(#"fill="white""#), "tokspeed.svg must specify fill=\"white\"")
        XCTAssertTrue(svg.contains(#"fill-rule="evenodd""#), "tokspeed.svg must use evenodd winding rule")
        XCTAssertTrue(svg.contains("viewBox=\""), "tokspeed.svg must specify viewBox")
        let lowered = svg.lowercased()
        for token in ["<rect", "<circle", "<ellipse", "<polygon", "<polyline", "<line", "<style", "<defs", "transform", "stroke"] {
            XCTAssertFalse(lowered.contains(token), "tokspeed.svg must not contain \(token)")
        }
        let dRegex = try NSRegularExpression(pattern: #"\bd="([^"]+)""#)
        let matches = dRegex.matches(in: svg, range: NSRange(svg.startIndex..., in: svg))
        XCTAssertEqual(matches.count, 1)
        let d = String(svg[Range(matches[0].range(at: 1), in: svg)!])
        XCTAssertFalse(d.contains("A") || d.contains("a"), "tokspeed.svg must not contain arc commands A/a")

        let parsed = try XCTUnwrap(ProviderLogo.parsePath(svg), "tokspeed.svg failed ProviderLogo.parsePath")
        XCTAssertEqual(parsed.windingRule, .evenOdd)
        let bounds = parsed.bounds
        XCTAssertGreaterThan(bounds.width, 0)
        XCTAssertGreaterThan(bounds.height, 0)
        let aspect = bounds.width / bounds.height
        XCTAssertGreaterThanOrEqual(aspect, 0.7)
        XCTAssertLessThanOrEqual(aspect, 1.1)

        // Geometry sanity: both eyes filled, face & brick interiors hollow.
        XCTAssertTrue(parsed.contains(NSPoint(x: 35.2, y: 24.0)), "TokSpeed mascot left eye must be filled")
        XCTAssertTrue(parsed.contains(NSPoint(x: 49.6, y: 21.1)), "TokSpeed mascot right eye must be filled")
        XCTAssertFalse(parsed.contains(NSPoint(x: 40.0, y: 38.0)), "TokSpeed mascot head interior must remain hollow")
        XCTAssertFalse(parsed.contains(NSPoint(x: 67.0, y: 57.5)), "TokSpeed middle brick face must remain hollow")
        XCTAssertFalse(parsed.contains(NSPoint(x: 66.0, y: 67.5)), "TokSpeed bottom brick face must remain hollow")

        let image = try XCTUnwrap(ProviderLogo.appLogo(), "ProviderLogo.appLogo() must not be nil")
        XCTAssertTrue(image.isTemplate)
        XCTAssertEqual(image.size, NSSize(width: 18, height: 18))
        XCTAssertEqual(image.accessibilityDescription, "TokSpeed")

        let dim = 36
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: dim,
            pixelsHigh: dim,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.clear.setFill()
        NSRect(x: 0, y: 0, width: dim, height: dim).fill(using: .copy)
        image.draw(in: NSRect(x: 0, y: 0, width: dim, height: dim))
        NSGraphicsContext.restoreGraphicsState()

        var inked = 0
        for y in 0..<dim {
            for x in 0..<dim {
                if let color = rep.colorAt(x: x, y: y), color.alphaComponent > 0.25 {
                    inked += 1
                }
            }
        }
        let coverage = Double(inked) / Double(dim * dim)
        XCTAssertGreaterThan(coverage, 0.15, "tokspeed.svg rendered too sparse (coverage=\(coverage))")
        XCTAssertLessThan(coverage, 0.75, "tokspeed.svg rendered too dense (coverage=\(coverage))")
    }
}
