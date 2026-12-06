import AppKit
import Foundation
@testable import TokSpeedApp
import XCTest

private final class StubUsageCollectorSource: UsageSourceCollector {
    let source: SourceMode
    var recordsToWrite: Int
    var errorMessage: String?
    var delaySeconds: TimeInterval
    private let lock = NSLock()
    private(set) var callCount = 0

    init(source: SourceMode, recordsToWrite: Int = 1, errorMessage: String? = nil, delaySeconds: TimeInterval = 0) {
        self.source = source
        self.recordsToWrite = recordsToWrite
        self.errorMessage = errorMessage
        self.delaySeconds = delaySeconds
    }

    func collect(store: HistoryStore, now: Date) {
        _ = collectWithReport(store: store, now: now)
    }

    func collectWithReport(store: HistoryStore, now: Date) -> SourceCollectReport {
        if delaySeconds > 0 {
            Thread.sleep(forTimeInterval: delaySeconds)
        }
        lock.lock()
        callCount += 1
        let invocation = callCount
        lock.unlock()

        if let errorMessage {
            return SourceCollectReport(
                usagePhase: .error,
                usageRecordsWritten: 0,
                usageError: errorMessage,
                detail: "stub-error"
            )
        }
        if recordsToWrite > 0 {
            let buckets = (0..<recordsToWrite).map { index in
                UsageBucket(
                    source: source,
                    scope: "rescan-\(invocation)-\(index)",
                    model: "claude-sonnet",
                    kind: .call,
                    start: now,
                    input: 1_000,
                    inputReported: true,
                    cachedInput: 250,
                    output: 500,
                    reasoning: 0,
                    total: 1_500,
                    complete: true
                )
            }
            let cp = IngestCheckpoint(
                source: source.rawValue,
                location: "/tmp/stub-\(source.rawValue)-\(invocation)",
                progress: "1",
                parserVersion: "1",
                complete: true,
                updatedAt: now
            )
            _ = store.saveUsageCommit(buckets, checkpoint: cp)
        }
        return SourceCollectReport(
            usagePhase: .ok,
            usageRecordsWritten: recordsToWrite,
            usageError: nil,
            detail: "stub-ok-\(invocation)"
        )
    }
}

private final class StubSpeedBackfillSource: SpeedBackfillSource {
    let source: SourceMode
    var samplesToWrite: Int
    private let lock = NSLock()
    private(set) var callCount = 0

    init(source: SourceMode, samplesToWrite: Int = 1) {
        self.source = source
        self.samplesToWrite = samplesToWrite
    }

    func backfill(store: HistoryStore, now: Date) -> SourceCollectReport {
        lock.lock()
        callCount += 1
        let invocation = callCount
        lock.unlock()

        if samplesToWrite > 0 {
            let samples = (0..<samplesToWrite).map { index in
                SpeedHistorySample(
                    source: source,
                    sampleID: "bf-\(invocation)-\(index)",
                    completedAt: now,
                    output: 300,
                    duration: 3.0,
                    speed: 100.0,
                    basis: .stream,
                    model: "gpt-5-codex",
                    firstToken: 0.4
                )
            }
            let cp = IngestCheckpoint(
                source: "\(source.rawValue):speed",
                location: "/tmp/bf-\(source.rawValue)-\(invocation)",
                progress: "1",
                parserVersion: "1",
                complete: true,
                updatedAt: now
            )
            _ = store.saveSpeedCommit(samples, checkpoint: cp)
        }
        return SourceCollectReport(
            speedBackfillPhase: .ok,
            speedSamplesWritten: samplesToWrite
        )
    }
}

@MainActor
final class MenuAndDiagnosticsTests: XCTestCase {
    private var tempDirs: [URL] = []
    private var suites: [String] = []

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
    }

    override func tearDown() {
        for suite in suites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        suites.removeAll()
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempStore(fileName: String = "history.sqlite") throws -> (store: HistoryStore, dir: URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokspeed-m13-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        let store = HistoryStore(path: dir.appendingPathComponent(fileName).path)
        return (store, dir)
    }

    private func makeDefaults() -> UserDefaults {
        let suite = "io.github.thinkofuture.tokspeed.m13.\(UUID().uuidString)"
        suites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    private func send(_ control: NSControl) {
        XCTAssertTrue(NSApp.sendAction(control.action!, to: control.target, from: control))
    }

    private func waitUntil(timeout: TimeInterval = 4.0, condition: @escaping () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.015))
        }
    }

    private func makeActiveSnapshot(source: SourceMode, speed: Double?, elapsed: TimeInterval, now: Date) -> SourceSnapshot {
        let start = now.addingTimeInterval(-elapsed)
        let summary = SpeedSummary(
            name: source.label,
            active: true,
            live: speed,
            last: speed,
            completedAt: now,
            history: [],
            model: "test-model",
            measurement: "test"
        )
        return SourceSnapshot(
            source: source,
            summary: summary,
            activityDate: now,
            inFlightStart: start,
            liveSpeed: speed,
            hasData: true,
            diagnostic: SourceDiagnostic(source: source, path: "/tmp/\(source.rawValue).log", status: "active", sampleCount: 12)
        )
    }

    // MARK: - 1. Panel Footer: Today's Total Tokens & Direct Jump to History (.usage, .today)

    func testFooterTodayUsageDisplayAndHistoryNavigation() throws {
        let (store, _) = try makeTempStore()
        let defaults = makeDefaults()
        let now = Date()
        let collector = UsageCollector(store: store, collectors: [])
        let delegate = AppDelegate(
            defaults: defaults,
            detectInstalledTools: { [.claude, .codex] },
            historyStore: store,
            usageCollector: collector
        )
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        delegate.setStatusItemForTesting(statusItem)
        defer { NSStatusBar.system.removeStatusItem(statusItem) }

        let menu = NSMenu()
        delegate.rebuildMenu(menu)
        let footer = try XCTUnwrap(menu.items.last?.view as? PanelFooterView)

        // Before async load, footer shows honest placeholder "—".
        XCTAssertEqual(footer.todayUsageButton.title, L10n.text("Today · %@", "—"))
        XCTAssertTrue(footer.todayUsageButton.toolTip?.contains("—") == true)

        // Async load on empty DB updates footer cleanly to "0".
        let emptyExp = expectation(description: "empty today usage loaded")
        delegate.refreshTodayUsage(force: true, now: now) { total in
            XCTAssertEqual(total.total, 0)
            emptyExp.fulfill()
        }
        wait(for: [emptyExp], timeout: 3.0)
        XCTAssertEqual(footer.todayUsageButton.title, L10n.text("Today · %@", "0"))

        // Persist today's usage buckets and verify async refresh updates compact label & exact tooltip.
        let bucket = UsageBucket(
            source: .claude,
            scope: "today-1",
            model: "claude-opus",
            kind: .call,
            start: now,
            input: 1_000_000,
            inputReported: true,
            cachedInput: 400_000,
            output: 245_678,
            reasoning: 12_000,
            total: 1_245_678,
            complete: true
        )
        XCTAssertEqual(store.saveUsage([bucket]), 1)

        let loadedExp = expectation(description: "populated today usage loaded")
        delegate.refreshTodayUsage(force: true, now: now) { total in
            XCTAssertEqual(total.total, 1_245_678)
            loadedExp.fulfill()
        }
        wait(for: [loadedExp], timeout: 3.0)

        XCTAssertEqual(footer.todayUsageButton.title, L10n.text("Today · %@", Fmt.compact(Int64(1_245_678))))
        let tip = try XCTUnwrap(footer.todayUsageButton.toolTip)
        XCTAssertTrue(tip.contains(Fmt.int(1_245_678)), "Tooltip must contain exact full integer: \(tip)")
        XCTAssertTrue(tip.contains(Fmt.int(1_000_000)), "Tooltip must include input breakdown: \(tip)")
        XCTAssertTrue(tip.contains(Fmt.int(245_678)), "Tooltip must include output breakdown: \(tip)")

        // Clicking todayUsageButton jumps directly to History -> Token usage -> Today -> All tools -> All models.
        send(footer.todayUsageButton)
        let history = try XCTUnwrap(delegate.testHistoryController)
        defer { history.window?.close() }
        waitUntil { !history.isLoading && history.usageSummary.total == 1_245_678 }
        XCTAssertEqual(history.window?.isVisible, true)
        XCTAssertEqual(history.selectedPage, .usage)
        XCTAssertEqual(history.selectedRange, .today)
        XCTAssertNil(history.selectedSource)
        XCTAssertNil(history.selectedModel)

        // Add a second tool & model for today, filter History to that single tool + model,
        // then click the footer today-usage button again and verify both filters reset.
        let secondBucket = UsageBucket(
            source: .codex,
            scope: "today-2",
            model: "gpt-5-codex",
            kind: .call,
            start: now,
            input: 200_000,
            inputReported: true,
            cachedInput: 50_000,
            output: 50_000,
            reasoning: 10_000,
            total: 250_000,
            complete: true
        )
        XCTAssertEqual(store.saveUsage([secondBucket]), 1)

        let secondRefreshExp = expectation(description: "updated today usage loaded")
        delegate.refreshTodayUsage(force: true, now: now) { total in
            XCTAssertEqual(total.total, 1_495_678)
            secondRefreshExp.fulfill()
        }
        wait(for: [secondRefreshExp], timeout: 3.0)

        history.configure(page: .speed, range: .month, source: .codex)
        waitUntil { !history.isLoading }
        history.configure(page: .usage, range: .week, source: .codex)
        waitUntil { !history.isLoading && history.modelPopup.indexOfItem(withTitle: "gpt-5-codex") > 0 }
        let modelIndex = history.modelPopup.indexOfItem(withTitle: "gpt-5-codex")
        XCTAssertGreaterThan(modelIndex, 0)
        history.modelPopup.selectItem(at: modelIndex)
        history.reload()
        waitUntil { !history.isLoading && history.usageSummary.total == 250_000 }
        XCTAssertEqual(history.selectedSource, .codex)
        XCTAssertEqual(history.selectedModel, "gpt-5-codex")

        // Clicking footer today summary must reset both tool & model filters back to global Today totals.
        send(footer.todayUsageButton)
        waitUntil { !history.isLoading && history.usageSummary.total == 1_495_678 }
        XCTAssertEqual(history.selectedPage, .usage)
        XCTAssertEqual(history.selectedRange, .today)
        XCTAssertNil(history.selectedSource)
        XCTAssertEqual(history.toolPopup.indexOfSelectedItem, 0)
        XCTAssertNil(history.selectedModel)
        XCTAssertEqual(history.modelPopup.indexOfSelectedItem, 0)
        XCTAssertEqual(history.usageSummary.total, 1_495_678)
    }

    // MARK: - 2. Panel Footer: Layout Toggle & ⌘Y Shortcut

    func testFooterLayoutToggleAndHistoryCommandYShortcut() throws {
        let (store, _) = try makeTempStore()
        let defaults = makeDefaults()
        let collector = UsageCollector(store: store, collectors: [])
        let delegate = AppDelegate(
            defaults: defaults,
            detectInstalledTools: { [.claude, .codex, .opencode] },
            historyStore: store,
            usageCollector: collector
        )
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        delegate.setStatusItemForTesting(statusItem)
        defer { NSStatusBar.system.removeStatusItem(statusItem) }

        let settingsController = delegate.prepareSettings()
        defer { settingsController.window?.close() }

        let menu = NSMenu()
        delegate.rebuildMenu(menu)
        let footer = try XCTUnwrap(menu.items.last?.view as? PanelFooterView)

        // Verify footer button tooltips include expected shortcuts.
        XCTAssertEqual(footer.actionButtons.count, 4)
        XCTAssertTrue(footer.historyButton.toolTip?.contains("⌘Y") == true)
        XCTAssertTrue(footer.settingsButton.toolTip?.contains("⌘,") == true)
        XCTAssertTrue(footer.quitButton.toolTip?.contains("⌘Q") == true)
        XCTAssertEqual(footer.layoutToggleButton.toolTip, L10n.text("Switch to detailed list"))
        XCTAssertEqual(delegate.panelLayout, .chart)
        XCTAssertEqual((menu.items.first?.view as? SpeedPanelView)?.layout, .chart)
        XCTAssertEqual(footer.frame.height, PanelFooterView.height(for: .chart))

        // Toggle .chart -> .classic directly from footer.
        send(footer.layoutToggleButton)
        XCTAssertEqual(delegate.panelLayout, .classic)
        XCTAssertEqual(defaults.string(forKey: "panelLayout"), PanelLayout.classic.rawValue)
        XCTAssertEqual((menu.items.first?.view as? SpeedPanelView)?.layout, .classic)
        XCTAssertEqual(footer.layoutToggleButton.toolTip, L10n.text("Switch to trend chart"))
        XCTAssertEqual(footer.frame.height, PanelFooterView.height(for: .classic))
        XCTAssertEqual(settingsController.layoutPopup.indexOfSelectedItem, 1)

        // Toggle .classic -> .chart directly from footer.
        send(footer.layoutToggleButton)
        XCTAssertEqual(delegate.panelLayout, .chart)
        XCTAssertEqual(defaults.string(forKey: "panelLayout"), PanelLayout.chart.rawValue)
        XCTAssertEqual((menu.items.first?.view as? SpeedPanelView)?.layout, .chart)
        XCTAssertEqual(footer.layoutToggleButton.toolTip, L10n.text("Switch to detailed list"))
        XCTAssertEqual(footer.frame.height, PanelFooterView.height(for: .chart))
        XCTAssertEqual(settingsController.layoutPopup.indexOfSelectedItem, 0)

        // Verify hidden ⌘Y menu shortcut opens History window.
        let historyShortcut = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: .command,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "y",
            charactersIgnoringModifiers: "y",
            isARepeat: false,
            keyCode: 16
        ))
        XCTAssertTrue(menu.performKeyEquivalent(with: historyShortcut))
        let history = try XCTUnwrap(delegate.testHistoryController)
        defer { history.window?.close() }
        XCTAssertEqual(history.window?.isVisible, true)
    }

    // MARK: - 3. Menu Bar Idle Today Tokens & Multi-Tool Concurrent Active Indicator

    func testMenuBarIdleTodayTokensAndConcurrentActiveStatus() throws {
        let (store, _) = try makeTempStore()
        let defaults = makeDefaults()
        let collector = UsageCollector(store: store, collectors: [])
        let delegate = AppDelegate(
            defaults: defaults,
            detectInstalledTools: { [.claude, .codex, .opencode] },
            historyStore: store,
            usageCollector: collector
        )
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        delegate.setStatusItemForTesting(statusItem)
        defer { NSStatusBar.system.removeStatusItem(statusItem) }

        // StatusDisplay must still have exactly 3 cases; new toggles default to false.
        XCTAssertEqual(StatusDisplay.allCases.count, 3)
        XCTAssertFalse(delegate.showIdleTodayTokens)
        XCTAssertFalse(delegate.showConcurrentActiveCount)

        let settings = delegate.prepareSettings()
        defer { settings.window?.close() }
        XCTAssertEqual(settings.generalGrid.numberOfRows, 4)
        XCTAssertEqual(settings.idleTodayTokensCheckbox.state, .off)
        XCTAssertEqual(settings.concurrentActiveCheckbox.state, .off)

        let now = Date()
        let today = TodayUsageTotal(
            dayStart: Calendar.current.startOfDay(for: now),
            total: 1_240_000,
            input: 1_000_000,
            cachedInput: 500_000,
            output: 240_000,
            reasoning: 0,
            count: 25
        )
        delegate.setTodayUsageForTesting(today)

        // Default: idle stays TokSpeed-logo-only with empty title, while tooltip includes today's tokens.
        delegate.applySnapshot(.empty(installedSources: [.claude, .codex, .opencode]))
        XCTAssertEqual(delegate.currentSymbol, "logo-tokspeed")
        XCTAssertEqual(statusItem.button?.image?.isTemplate, true)
        XCTAssertEqual(statusItem.button?.image?.size, NSSize(width: 18, height: 18))
        XCTAssertEqual(statusItem.button?.attributedTitle.string, "")
        XCTAssertTrue(statusItem.button?.toolTip?.contains(Fmt.int(1_240_000)) == true)

        // Enable "Show today's tokens when idle" via Settings checkbox.
        settings.idleTodayTokensCheckbox.state = .on
        send(settings.idleTodayTokensCheckbox)
        XCTAssertTrue(delegate.showIdleTodayTokens)
        XCTAssertTrue(defaults.bool(forKey: "showIdleTodayTokens"))
        XCTAssertEqual(delegate.currentSymbol, "logo-tokspeed")
        XCTAssertEqual(statusItem.button?.attributedTitle.string, " " + Fmt.compact(Int64(1_240_000)))

        // Zero today total stays quiet even when the idle toggle is enabled.
        delegate.setTodayUsageForTesting(TodayUsageTotal(
            dayStart: Calendar.current.startOfDay(for: now),
            total: 0, input: nil, cachedInput: nil, output: 0, reasoning: 0, count: 0
        ))
        XCTAssertEqual(statusItem.button?.attributedTitle.string, "")
        delegate.setTodayUsageForTesting(today)
        XCTAssertEqual(statusItem.button?.attributedTitle.string, " " + Fmt.compact(Int64(1_240_000)))

        // Icon-only display must hide idle today tokens too.
        delegate.display = .iconOnly
        delegate.updateTitle(now: now)
        XCTAssertEqual(statusItem.button?.attributedTitle.string, "")
        XCTAssertEqual(delegate.currentSymbol, "logo-tokspeed")
        delegate.display = .speedAndUnit
        delegate.updateTitle(now: now)
        XCTAssertEqual(statusItem.button?.attributedTitle.string, " " + Fmt.compact(Int64(1_240_000)))

        // Two concurrent active tools: switches back to live speed, tooltip ALWAYS lists ALL active tools.
        let claudeSnap = makeActiveSnapshot(source: .claude, speed: 113, elapsed: 12, now: now)
        let codexSnap = makeActiveSnapshot(source: .codex, speed: 46, elapsed: 8, now: now.addingTimeInterval(-1))
        let opencodeSnap = makeActiveSnapshot(source: .opencode, speed: nil, elapsed: 5, now: now.addingTimeInterval(-2))

        delegate.applySnapshot(AppSnapshot(
            installedSources: [.claude, .codex, .opencode],
            snapshots: [.claude: claudeSnap, .codex: codexSnap],
            cursorHookStatus: .notInstalled,
            hermesPluginStatus: .notInstalled,
            capturedAt: now
        ))
        XCTAssertEqual(delegate.currentSymbol, "logo-claude")
        XCTAssertEqual(statusItem.button?.attributedTitle.string, " 113 tok/s")
        let twoToolTip = try XCTUnwrap(statusItem.button?.toolTip)
        XCTAssertTrue(twoToolTip.contains("Claude Code") && twoToolTip.contains("113"))
        XCTAssertTrue(twoToolTip.contains("Codex") && twoToolTip.contains("46"))

        // Enable concurrent active indicator via Settings checkbox.
        settings.concurrentActiveCheckbox.state = .on
        send(settings.concurrentActiveCheckbox)
        XCTAssertTrue(delegate.showConcurrentActiveCount)
        XCTAssertTrue(defaults.bool(forKey: "showConcurrentActiveCount"))
        XCTAssertEqual(statusItem.button?.attributedTitle.string, " 113 tok/s +1")

        // Three active tools with numbersOnly display -> " 113 +2" and tooltip lists all 3.
        delegate.display = .numbersOnly
        delegate.applySnapshot(AppSnapshot(
            installedSources: [.claude, .codex, .opencode],
            snapshots: [.claude: claudeSnap, .codex: codexSnap, .opencode: opencodeSnap],
            cursorHookStatus: .notInstalled,
            hermesPluginStatus: .notInstalled,
            capturedAt: now
        ))
        XCTAssertEqual(statusItem.button?.attributedTitle.string, " 113 +2")
        let threeToolTip = try XCTUnwrap(statusItem.button?.toolTip)
        XCTAssertTrue(threeToolTip.contains("Claude Code"))
        XCTAssertTrue(threeToolTip.contains("Codex"))
        XCTAssertTrue(threeToolTip.contains("OpenCode"))

        // Icon-only display hides concurrent text too.
        delegate.display = .iconOnly
        delegate.updateTitle(now: now)
        XCTAssertEqual(statusItem.button?.attributedTitle.string, "")
        XCTAssertEqual(delegate.currentSymbol, "logo-tokspeed")

        // Primary waiting for first speed with another active tool: spinner replaces "6 s", concurrent "+1" still shown.
        let waitingPrimary = makeActiveSnapshot(source: .opencode, speed: nil, elapsed: 6, now: now.addingTimeInterval(1))
        delegate.display = .speedAndUnit
        delegate.applySnapshot(AppSnapshot(
            installedSources: [.claude, .codex, .opencode],
            snapshots: [.opencode: waitingPrimary, .claude: claudeSnap],
            cursorHookStatus: .notInstalled,
            hermesPluginStatus: .notInstalled,
            capturedAt: now.addingTimeInterval(1)
        ))
        XCTAssertEqual(delegate.currentSymbol, "spinner-opencode")
        XCTAssertTrue(delegate.testStatusSpinnerIsActive)
        XCTAssertEqual(statusItem.button?.attributedTitle.string, " +1")
        XCTAssertTrue(statusItem.button?.toolTip?.contains("OpenCode") == true)

        // Sleep stops the spinner timer; wake restores it while still waiting.
        delegate.handleSleep()
        XCTAssertFalse(delegate.testStatusSpinnerIsActive)
        delegate.handleWake()
        XCTAssertTrue(delegate.testStatusSpinnerIsActive)

        // Single active tool never shows "+0" and stops spinner once speed arrives.
        delegate.display = .speedAndUnit
        delegate.applySnapshot(AppSnapshot(
            installedSources: [.claude, .codex, .opencode],
            snapshots: [.claude: claudeSnap],
            cursorHookStatus: .notInstalled,
            hermesPluginStatus: .notInstalled,
            capturedAt: now
        ))
        XCTAssertFalse(delegate.testStatusSpinnerIsActive)
        XCTAssertEqual(delegate.currentSymbol, "logo-claude")
        XCTAssertEqual(statusItem.button?.attributedTitle.string, " 113 tok/s")
    }

    // MARK: - 4. Standalone Diagnostics Window: Async Load, Copy, Reveal in Finder, Rescan & ⌘W

    func testDiagnosticsWindowAsyncLoadActionsAndRescan() throws {
        let (store, dir) = try makeTempStore()
        let now = Date()

        // Seed initial speed sample, usage bucket, and checkpoints.
        let initialSpeed = SpeedHistorySample(
            source: .codex,
            sampleID: "seed-1",
            completedAt: now,
            output: 200,
            duration: 2.0,
            speed: 100.0,
            basis: .stream,
            model: "gpt-5-codex",
            firstToken: 0.3
        )
        XCTAssertTrue(store.saveSpeedSamplesCommit([initialSpeed]).committed)
        let initialUsage = UsageBucket(
            source: .claude,
            scope: "seed-u1",
            model: "claude-opus",
            kind: .call,
            start: now,
            input: 500,
            inputReported: true,
            cachedInput: 100,
            output: 250,
            reasoning: 0,
            total: 750,
            complete: true
        )
        let initialCP = IngestCheckpoint(
            source: "claude",
            location: "/tmp/seed-claude.jsonl",
            progress: "1",
            parserVersion: "1",
            complete: true,
            updatedAt: now
        )
        XCTAssertTrue(store.saveUsageCommit([initialUsage], checkpoint: initialCP))

        let stubUsage = StubUsageCollectorSource(source: .claude, recordsToWrite: 2, delaySeconds: 0.08)
        let stubBackfill = StubSpeedBackfillSource(source: .codex, samplesToWrite: 3)
        let collector = UsageCollector(store: store, collectors: [stubUsage], speedBackfillers: [stubBackfill])

        var revealedURLs: [URL] = []
        var forceSpeedScans = 0
        var copiedTexts: [String] = []

        let controller = DiagnosticsWindowController(
            store: store,
            collector: collector,
            liveDataProvider: {
                DiagnosticsLivePayload(
                    sources: [
                        DiagnosticsLiveSource(source: .claude, isHidden: false, status: "active", path: "/tmp/claude.jsonl", sampleCount: 7),
                        DiagnosticsLiveSource(source: .codex, isHidden: false, status: "ok", path: "/tmp/codex.jsonl", sampleCount: 5)
                    ],
                    integrations: [
                        DiagnosticsIntegrationItem(name: L10n.text("Cursor hook"), status: L10n.text("Enabled"), detail: nil)
                    ],
                    reportLines: [
                        "Claude Code: active (7)",
                        "  /tmp/claude.jsonl",
                        "Codex: ok (5)",
                        "  /tmp/codex.jsonl"
                    ]
                )
            },
            onForceSpeedScan: { forceSpeedScans += 1 },
            revealInFinder: { revealedURLs.append($0) },
            copyToPasteboard: { text in
                copiedTexts.append(text)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
        )
        defer { controller.window?.close() }

        // Async load populates DB stats without blocking main thread.
        let loadExp = expectation(description: "diagnostics async load")
        controller.refreshAsync {
            loadExp.fulfill()
        }
        wait(for: [loadExp], timeout: 3.0)

        XCTAssertEqual(controller.databasePathLabel.stringValue, store.path)
        XCTAssertEqual(controller.speedSamplesValueLabel.stringValue, Fmt.int(1))
        XCTAssertEqual(controller.usageRecordsValueLabel.stringValue, Fmt.int(1))
        XCTAssertNotEqual(controller.databaseSizeValueLabel.stringValue, "—")

        // Verify speed samples overview uses "Latest: <date+time>" rather than "Last scan: <clock>".
        let threeDaysAgo = now.addingTimeInterval(-3 * 86_400)
        var olderData = controller.currentData
        olderData.databaseStats = DatabaseStats(
            path: store.path,
            mainFileBytes: 4096,
            walFileBytes: 0,
            shmFileBytes: 0,
            speedSampleCount: 1,
            usageBucketCount: 1,
            checkpointCount: 1,
            earliestSpeedAt: threeDaysAgo,
            latestSpeedAt: threeDaysAgo,
            earliestUsageAt: now,
            latestUsageAt: now
        )
        controller.apply(viewData: olderData)
        XCTAssertEqual(
            controller.speedSamplesDetailLabel.stringValue,
            L10n.text("Latest: %@", Fmt.shortDateTime(threeDaysAgo))
        )
        XCTAssertFalse(controller.speedSamplesDetailLabel.stringValue.contains(L10n.text("Last scan: %@", "")))

        // Restore live stats via refresh before continuing interactive checks.
        let reloadExp = expectation(description: "diagnostics reload after older date assertion")
        controller.refreshAsync { reloadExp.fulfill() }
        wait(for: [reloadExp], timeout: 3.0)

        // Show Database in Finder invokes closure with existing sqlite file URL.
        send(controller.revealDatabaseButton)
        XCTAssertEqual(revealedURLs.last?.path, store.path)

        // Copy Diagnostics writes full report to pasteboard and shows brief "Copied" feedback.
        send(controller.copyButton)
        let copied = try XCTUnwrap(copiedTexts.last)
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), copied)
        XCTAssertTrue(copied.contains(store.path))
        XCTAssertTrue(copied.contains("Claude Code: active (7)"))
        XCTAssertTrue(copied.contains("Codex: ok (5)"))
        XCTAssertEqual(controller.copyFeedbackLabel.stringValue, L10n.text("Copied"))
        XCTAssertFalse(controller.copyFeedbackLabel.isHidden)

        // Rescan Now disables button during scan, runs collector + speed backfill, and refreshes DB counts.
        let rescanExp = expectation(description: "diagnostics rescan finished")
        controller.rescanNow {
            rescanExp.fulfill()
        }
        XCTAssertEqual(forceSpeedScans, 1)
        XCTAssertFalse(controller.rescanButton.isEnabled)
        XCTAssertEqual(controller.rescanButton.title, L10n.text("Scanning…"))
        wait(for: [rescanExp], timeout: 5.0)

        XCTAssertEqual(stubUsage.callCount, 1)
        XCTAssertEqual(stubBackfill.callCount, 1)
        XCTAssertTrue(controller.rescanButton.isEnabled)
        XCTAssertEqual(controller.rescanButton.title, L10n.text("Rescan Now"))
        XCTAssertEqual(controller.speedSamplesValueLabel.stringValue, Fmt.int(4))
        XCTAssertEqual(controller.usageRecordsValueLabel.stringValue, Fmt.int(3))
        XCTAssertEqual(controller.currentData.collectorStatus.sources[.claude]?.usagePhase, .ok)
        XCTAssertEqual(controller.currentData.collectorStatus.sources[.claude]?.usageRecordsWrittenLastRun, 2)
        XCTAssertEqual(controller.currentData.collectorStatus.sources[.codex]?.speedBackfillPhase, .ok)
        XCTAssertEqual(controller.currentData.collectorStatus.sources[.codex]?.speedSamplesWrittenLastRun, 3)

        // Verify fallback reveal URL when DB file does not exist yet.
        let missingPath = dir.appendingPathComponent("missing/history.sqlite").path
        let missingStats = DatabaseStats(
            path: missingPath,
            mainFileBytes: 0,
            walFileBytes: 0,
            shmFileBytes: 0,
            speedSampleCount: 0,
            usageBucketCount: 0,
            checkpointCount: 0,
            earliestSpeedAt: nil,
            latestSpeedAt: nil,
            earliestUsageAt: nil,
            latestUsageAt: nil
        )
        var missingData = controller.currentData
        missingData.databaseStats = missingStats
        controller.apply(viewData: missingData)
        send(controller.revealDatabaseButton)
        XCTAssertEqual(revealedURLs.last?.path, dir.appendingPathComponent("missing").path)

        // Verify Command-W closes Diagnostics window cleanly.
        controller.open()
        XCTAssertEqual(controller.window?.isVisible, true)
        let closeEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: .command,
            timestamp: 0,
            windowNumber: controller.window!.windowNumber,
            context: nil,
            characters: "w",
            charactersIgnoringModifiers: "w",
            isARepeat: false,
            keyCode: 13
        ))
        XCTAssertTrue(controller.window!.performKeyEquivalent(with: closeEvent))
        XCTAssertEqual(controller.window?.isVisible, false)
    }

    func testAppDelegateDiagnosticsReplacesModalAlertAndReusesWindow() throws {
        let (store, _) = try makeTempStore()
        let defaults = makeDefaults()
        let collector = UsageCollector(store: store, collectors: [])
        let delegate = AppDelegate(
            defaults: defaults,
            detectInstalledTools: { [.claude, .codex] },
            historyStore: store,
            usageCollector: collector
        )

        let first = delegate.prepareDiagnostics()
        delegate.showDiagnostics()
        XCTAssertTrue(delegate.testDiagnosticsController === first)
        XCTAssertEqual(first.window?.isVisible, true)

        first.window?.close()
        delegate.showDiagnostics()
        XCTAssertTrue(delegate.testDiagnosticsController === first)
        XCTAssertEqual(first.window?.isVisible, true)
        first.window?.close()

        let reportLines = delegate.diagnosticsReportLines()
        XCTAssertTrue(reportLines.contains { $0.contains(store.path) })
    }

    func testDiagnosticsMulticastObserverPreservesExternalSubscribersAndAvoidsDuplicateRefreshes() throws {
        let (store, _) = try makeTempStore()
        let defaults = makeDefaults()
        let stubUsage = StubUsageCollectorSource(source: .claude, recordsToWrite: 1, delaySeconds: 0.03)
        let stubBackfill = StubSpeedBackfillSource(source: .codex, samplesToWrite: 2)
        // Use a large interval so scheduleRefresh(forceScan: true) does not implicitly trigger background collection
        // right after a recent scan.
        let collector = UsageCollector(
            store: store,
            interval: 3600,
            collectors: [stubUsage],
            speedBackfillers: [stubBackfill]
        )

        var legacyEvents: [CollectorStatusSnapshot] = []
        collector.onStatusChange = { snapshot in
            legacyEvents.append(snapshot)
        }
        var peerEvents: [CollectorStatusSnapshot] = []
        let peerToken = collector.addStatusObserver { snapshot in
            peerEvents.append(snapshot)
        }
        defer { collector.removeStatusObserver(peerToken) }

        // Seed lastRun so AppDelegate.showDiagnostics()'s scheduleRefresh doesn't launch a separate scan.
        let warmupExp = expectation(description: "warmup scan")
        collector.rescanNow { _ in warmupExp.fulfill() }
        wait(for: [warmupExp], timeout: 3.0)
        legacyEvents.removeAll()
        peerEvents.removeAll()

        let delegate = AppDelegate(
            defaults: defaults,
            detectInstalledTools: { [.claude, .codex] },
            historyStore: store,
            usageCollector: collector
        )

        // 1) prepareDiagnostics() must not trigger a redundant refresh before open().
        let diagnostics = delegate.prepareDiagnostics()
        XCTAssertEqual(diagnostics.refreshCount, 0)

        // 2) showDiagnostics() opens the window and performs exactly 1 refreshAsync().
        delegate.showDiagnostics()
        defer { diagnostics.window?.close() }
        XCTAssertTrue(diagnostics.isObservingCollector)
        XCTAssertEqual(diagnostics.refreshCount, 1)

        // Wait for initial load to settle.
        waitUntil { diagnostics.currentData.databaseStats != nil }
        let refreshesBeforeRescan = diagnostics.refreshCount

        // 3) Manual rescan while window is open & managed by AppDelegate must trigger ONLY 1 refreshAsync()
        //    (not 3 from onChange + statusObserver + rescanNow completion) AND must not overwrite legacy/peer observers.
        let rescanExp = expectation(description: "single refresh manual rescan")
        diagnostics.rescanNow {
            rescanExp.fulfill()
        }
        wait(for: [rescanExp], timeout: 5.0)
        // Drain main queue to verify no extra queued refreshAsync() arrives after completion.
        let drainExp = expectation(description: "drain main after rescan")
        DispatchQueue.main.async { drainExp.fulfill() }
        wait(for: [drainExp], timeout: 1.0)

        XCTAssertEqual(diagnostics.refreshCount, refreshesBeforeRescan + 1,
                       "A single rescan must trigger exactly 1 refreshAsync on an open diagnostics window")
        XCTAssertTrue(legacyEvents.contains { !$0.isRunning }, "DiagnosticsWindow must not overwrite collector.onStatusChange")
        XCTAssertTrue(peerEvents.contains { !$0.isRunning }, "DiagnosticsWindow must not interfere with peer multicast observers")

        // 4) Closing diagnostics window unsubscribes ONLY its own token without clearing collector.onStatusChange.
        diagnostics.window?.close()
        XCTAssertFalse(diagnostics.isObservingCollector)
        XCTAssertNotNil(collector.onStatusChange)

        legacyEvents.removeAll()
        peerEvents.removeAll()
        let afterCloseExp = expectation(description: "scan after diagnostics closed")
        collector.rescanNow { _ in afterCloseExp.fulfill() }
        wait(for: [afterCloseExp], timeout: 5.0)
        let drainCloseExp = expectation(description: "drain main after close scan")
        DispatchQueue.main.async { drainCloseExp.fulfill() }
        wait(for: [drainCloseExp], timeout: 1.0)
        XCTAssertTrue(legacyEvents.contains { !$0.isRunning })
        XCTAssertTrue(peerEvents.contains { !$0.isRunning })

        // 5) Exact "<source>:speed" checkpoint matching takes precedence over fuzzy fallback.
        let exactSummary = SourceCheckpointSummary(
            source: "codex:speed",
            totalCount: 9,
            completeCount: 9,
            incompleteCount: 0,
            latestUpdatedAt: Date()
        )
        let fuzzySummary = SourceCheckpointSummary(
            source: "legacy-codex-speed-old",
            totalCount: 1,
            completeCount: 0,
            incompleteCount: 1,
            latestUpdatedAt: Date()
        )
        var cpData = diagnostics.currentData
        cpData.checkpoints = [fuzzySummary, exactSummary]
        diagnostics.apply(viewData: cpData)
        XCTAssertTrue(diagnostics.fullReportText.contains("9/9"),
                      "Exact '<source>:speed' checkpoint must win over fuzzy match: \(diagnostics.fullReportText)")
    }

    func testDiagnosticsOmitsSpeedBackfillForUsageOnlySources() throws {
        let (store, _) = try makeTempStore()
        let collector = UsageCollector(store: store, collectors: [])
        let controller = DiagnosticsWindowController(
            store: store,
            collector: collector,
            liveDataProvider: { DiagnosticsLivePayload(sources: [], integrations: [], reportLines: []) }
        )
        defer { controller.window?.close() }

        let now = Date()
        let status = CollectorStatusSnapshot(
            isRunning: false,
            lastRunAt: now,
            lastCompletedAt: now,
            lastDuration: 0.25,
            sources: [
                .gemini: SourceCollectorStatus(
                    source: .gemini,
                    usagePhase: .ok,
                    usageLastScanAt: now,
                    usageRecordsWrittenLastRun: 4,
                    usageLastError: nil,
                    speedBackfillPhase: .idle,
                    speedBackfillLastScanAt: nil,
                    speedSamplesWrittenLastRun: 0,
                    speedBackfillLastError: nil,
                    detail: nil
                ),
                .lmstudio: SourceCollectorStatus(
                    source: .lmstudio,
                    usagePhase: .ok,
                    usageLastScanAt: now,
                    usageRecordsWrittenLastRun: 2,
                    usageLastError: nil,
                    speedBackfillPhase: .ok,
                    speedBackfillLastScanAt: now,
                    speedSamplesWrittenLastRun: 2,
                    speedBackfillLastError: nil,
                    detail: nil
                )
            ]
        )
        controller.apply(viewData: DiagnosticsViewData(
            liveSources: [],
            integrations: [],
            databaseStats: nil,
            collectorStatus: status,
            checkpoints: []
        ))

        let report = controller.fullReportText
        let geminiSectionStart = try XCTUnwrap(report.range(of: "Gemini CLI:"))
        let lmSectionStart = try XCTUnwrap(report.range(of: "LM Studio:"))
        let geminiBlock = String(report[geminiSectionStart.lowerBound..<lmSectionStart.lowerBound])
        let lmBlock = String(report[lmSectionStart.lowerBound...])

        XCTAssertTrue(geminiBlock.contains(L10n.text("Usage")), "Gemini CLI must still report Usage status")
        XCTAssertFalse(geminiBlock.contains(L10n.text("Speed backfill")),
                       "Usage-only Gemini CLI must not show misleading Speed backfill line: \(geminiBlock)")
        XCTAssertFalse(geminiBlock.contains(L10n.text("Not scanned yet")),
                       "Usage-only Gemini CLI must not show 'Not scanned yet': \(geminiBlock)")
        XCTAssertTrue(lmBlock.contains(L10n.text("Speed backfill")),
                      "LM Studio supports speed backfill and must keep displaying it")

        // Verify the rendered view hierarchy has no "Speed backfill · Not scanned yet" label for Gemini.
        func collectLabels(in view: NSView) -> [String] {
            var texts: [String] = []
            if let field = view as? NSTextField {
                texts.append(field.stringValue)
            }
            for child in view.subviews {
                texts.append(contentsOf: collectLabels(in: child))
            }
            return texts
        }
        let allLabels = collectLabels(in: try XCTUnwrap(controller.window?.contentView))
        XCTAssertFalse(
            allLabels.contains { $0.contains(L10n.text("Speed backfill")) && $0.contains(L10n.text("Not scanned yet")) },
            "Gemini CLI collector row must not render 'Speed backfill · Not scanned yet': \(allLabels)"
        )
    }
}
