import AppKit
import Foundation
import SQLite3
@testable import TokSpeedApp
import XCTest

@MainActor
final class MultiSessionAggregationTests: XCTestCase {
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

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeDefaults() -> UserDefaults {
        let suite = "io.github.thinkofuture.tokspeed.agg.\(UUID().uuidString)"
        suites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    // MARK: - 1. Interval-Union Mathematical Invariants

    func testIntervalUnionSingleSessionDegeneratesExactly() {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        // Two serial calls separated by a 10s tool execution gap.
        let intervals = [
            CallInterval(sessionID: "s1", startedAt: base, completedAt: base.addingTimeInterval(2), output: 200),
            CallInterval(sessionID: "s1", startedAt: base.addingTimeInterval(12), completedAt: base.addingTimeInterval(16), output: 200)
        ]

        let result = SpeedAggregator.intervalUnionThroughput(intervals: intervals)
        XCTAssertNotNil(result)
        XCTAssertEqual(result!.output, 400, accuracy: 0.001)
        XCTAssertEqual(result!.unionDuration, 6.0, accuracy: 0.001)
        XCTAssertEqual(result!.speed, 400.0 / 6.0, accuracy: 0.001)
        XCTAssertEqual(result!.peakConcurrency, 1)
        XCTAssertEqual(result!.sessionCount, 1)

        // Single-session history emits exact 1:1 call points with concurrency == 1.
        let history = SpeedAggregator.aggregateHistory(intervals: intervals)
        XCTAssertEqual(history.count, 2)
        XCTAssertEqual(history[0], CallHistoryPoint(completedAt: base.addingTimeInterval(2), speed: 100, concurrency: 1))
        XCTAssertEqual(history[1], CallHistoryPoint(completedAt: base.addingTimeInterval(16), speed: 50, concurrency: 1))
    }

    func testIntervalUnionAlternatingSessionsDoNotInflateSpeed() {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        // Two active sessions taking turns while the other runs tools — never overlapping.
        let alternating = [
            CallInterval(sessionID: "s1", startedAt: base, completedAt: base.addingTimeInterval(2), output: 200),
            CallInterval(sessionID: "s2", startedAt: base.addingTimeInterval(10), completedAt: base.addingTimeInterval(12), output: 200)
        ]
        let altResult = SpeedAggregator.intervalUnionThroughput(intervals: alternating)
        XCTAssertNotNil(altResult)
        XCTAssertEqual(altResult!.speed, 100, accuracy: 0.001, "Alternating sessions must not sum to 200 tok/s")
        XCTAssertEqual(altResult!.peakConcurrency, 1)
        XCTAssertEqual(altResult!.sessionCount, 2)

        // Strictly back-to-back calls [0, 2] and [2, 4] must also report concurrency 1.
        let backToBack = [
            CallInterval(sessionID: "s1", startedAt: base, completedAt: base.addingTimeInterval(2), output: 200),
            CallInterval(sessionID: "s2", startedAt: base.addingTimeInterval(2), completedAt: base.addingTimeInterval(4), output: 200)
        ]
        let b2bResult = SpeedAggregator.intervalUnionThroughput(intervals: backToBack)
        XCTAssertNotNil(b2bResult)
        XCTAssertEqual(b2bResult!.speed, 100, accuracy: 0.001)
        XCTAssertEqual(b2bResult!.peakConcurrency, 1)

        let b2bHistory = SpeedAggregator.aggregateHistory(intervals: backToBack)
        XCTAssertEqual(b2bHistory.count, 2)
        XCTAssertTrue(b2bHistory.allSatisfy { $0.concurrency == 1 })
    }

    func testIntervalUnionTrueOverlapPartialOverlapAndWindowClipping() {
        let base = Date(timeIntervalSince1970: 1_800_000_000)

        // Full overlap: two 100 tok/s streams -> 200 tok/s combined.
        let fullOverlap = [
            CallInterval(sessionID: "s1", startedAt: base, completedAt: base.addingTimeInterval(2), output: 200),
            CallInterval(sessionID: "s2", startedAt: base, completedAt: base.addingTimeInterval(2), output: 200)
        ]
        let full = SpeedAggregator.intervalUnionThroughput(intervals: fullOverlap)!
        XCTAssertEqual(full.speed, 200, accuracy: 0.001)
        XCTAssertEqual(full.unionDuration, 2, accuracy: 0.001)
        XCTAssertEqual(full.peakConcurrency, 2)

        // Partial overlap: [0, 3] (300 tok) and [1, 4] (300 tok) -> union 4s, total 600 -> 150 tok/s.
        let partialOverlap = [
            CallInterval(sessionID: "s1", startedAt: base, completedAt: base.addingTimeInterval(3), output: 300),
            CallInterval(sessionID: "s2", startedAt: base.addingTimeInterval(1), completedAt: base.addingTimeInterval(4), output: 300)
        ]
        let partial = SpeedAggregator.intervalUnionThroughput(intervals: partialOverlap)!
        XCTAssertEqual(partial.speed, 150, accuracy: 0.001)
        XCTAssertEqual(partial.unionDuration, 4, accuracy: 0.001)
        XCTAssertEqual(partial.peakConcurrency, 2)

        // Long call crossing the left edge of a 60s rolling window must attribute proportionally without distortion.
        let now = base.addingTimeInterval(100)
        let straddling = [
            CallInterval(sessionID: "s1", startedAt: now.addingTimeInterval(-90), completedAt: now.addingTimeInterval(-30), output: 6000)
        ]
        let clipped = SpeedAggregator.intervalUnionThroughput(
            intervals: straddling,
            windowStart: now.addingTimeInterval(-60),
            windowEnd: now
        )!
        XCTAssertEqual(clipped.output, 3000, accuracy: 0.001)
        XCTAssertEqual(clipped.unionDuration, 30, accuracy: 0.001)
        XCTAssertEqual(clipped.speed, 100, accuracy: 0.001)
    }

    func testAggregateHistoryClustersBucketingAndSpikePreservation() {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        // Continuous 90s overlapping cluster:
        // [0, 90]: s1 @ 100 tok/s (9000 tok)
        // [0, 90]: s2 @ 100 tok/s (9000 tok)
        // [30, 60]: s3 @ 100 tok/s (3000 tok) -> middle 30s bucket should hit 300 tok/s (x3)
        let intervals = [
            CallInterval(sessionID: "s1", startedAt: base, completedAt: base.addingTimeInterval(90), output: 9000),
            CallInterval(sessionID: "s2", startedAt: base, completedAt: base.addingTimeInterval(90), output: 9000),
            CallInterval(sessionID: "s3", startedAt: base.addingTimeInterval(30), completedAt: base.addingTimeInterval(60), output: 3000)
        ]

        let buckets = SpeedAggregator.aggregateHistory(intervals: intervals, bucketSeconds: 30)
        XCTAssertEqual(buckets.count, 3)
        XCTAssertEqual(buckets[0].speed, 200, accuracy: 0.01)
        XCTAssertEqual(buckets[0].concurrency, 2)
        XCTAssertEqual(buckets[1].speed, 300, accuracy: 0.01)
        XCTAssertEqual(buckets[1].concurrency, 3)
        XCTAssertEqual(buckets[2].speed, 200, accuracy: 0.01)
        XCTAssertEqual(buckets[2].concurrency, 2)

        // A legitimate 5x concurrent surge must not be stripped by CallHistoryView.withoutIsolatedSpikes.
        let points = [
            CallHistoryPoint(completedAt: base, speed: 50, concurrency: 1),
            CallHistoryPoint(completedAt: base.addingTimeInterval(30), speed: 250, concurrency: 5),
            CallHistoryPoint(completedAt: base.addingTimeInterval(60), speed: 50, concurrency: 1)
        ]
        XCTAssertEqual(CallHistoryView.withoutIsolatedSpikes(points), points)
    }

    // MARK: - 2. Session Cooldown, Stable Ordering & Subagent Metadata

    func testSessionCooldownAndStableActiveOrdering() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        // s1 started earlier (-120s), s2 started later (-40s), s3 is a subagent started at (-20s),
        // s4 finished 45s ago (within 60s cooldown), s5 finished 90s ago (outside 60s cooldown).
        let sessionsTick1 = [
            SessionSummary(id: "s1", title: "Older main", active: true, live: 80, last: 80,
                           activityAt: now.addingTimeInterval(-1), inFlightStart: now.addingTimeInterval(-120),
                           state: .generating, startedAt: now.addingTimeInterval(-120), isSubagent: false),
            SessionSummary(id: "s2", title: "Newer main", active: true, live: 90, last: 90,
                           activityAt: now.addingTimeInterval(-5), inFlightStart: now.addingTimeInterval(-40),
                           state: .runningTool, startedAt: now.addingTimeInterval(-40), isSubagent: false),
            SessionSummary(id: "s3", title: "Child helper", active: true, live: 70, last: 70,
                           activityAt: now, inFlightStart: now.addingTimeInterval(-20),
                           state: .generating, startedAt: now.addingTimeInterval(-20), isSubagent: true),
            SessionSummary(id: "s4", title: "Cooling down", active: false, live: nil, last: 60,
                           activityAt: now.addingTimeInterval(-45), inFlightStart: nil,
                           state: .idle, startedAt: now.addingTimeInterval(-200), isSubagent: false),
            SessionSummary(id: "s5", title: "Expired idle", active: false, live: nil, last: 50,
                           activityAt: now.addingTimeInterval(-90), inFlightStart: nil,
                           state: .idle, startedAt: now.addingTimeInterval(-300), isSubagent: false)
        ]
        let summary1 = SpeedSummary(name: "Codex", active: true, live: 170, last: 80, completedAt: now,
                                    history: [], model: "gpt", measurement: "test", sessions: sessionsTick1)
        let visible1 = summary1.visibleSessions(now: now)
        // Expired idle (>60s) must be hidden; main running sessions come before subagent, ordered stably by startedAt DESC.
        XCTAssertEqual(visible1.map(\.id), ["s2", "s1", "s3", "s4"])

        // Next tick: s1 writes a newer log event than s2, flipping activityAt — order MUST stay unchanged!
        let sessionsTick2 = [
            SessionSummary(id: "s1", title: "Older main", active: true, live: 82, last: 82,
                           activityAt: now.addingTimeInterval(2), inFlightStart: now.addingTimeInterval(-120),
                           state: .generating, startedAt: now.addingTimeInterval(-120), isSubagent: false),
            SessionSummary(id: "s2", title: "Newer main", active: true, live: 91, last: 91,
                           activityAt: now.addingTimeInterval(-4), inFlightStart: now.addingTimeInterval(-40),
                           state: .runningTool, startedAt: now.addingTimeInterval(-40), isSubagent: false),
            SessionSummary(id: "s3", title: "Child helper", active: true, live: 70, last: 70,
                           activityAt: now.addingTimeInterval(3), inFlightStart: now.addingTimeInterval(-20),
                           state: .generating, startedAt: now.addingTimeInterval(-20), isSubagent: true),
            SessionSummary(id: "s4", title: "Cooling down", active: false, live: nil, last: 60,
                           activityAt: now.addingTimeInterval(-45), inFlightStart: nil,
                           state: .idle, startedAt: now.addingTimeInterval(-200), isSubagent: false)
        ]
        let summary2 = SpeedSummary(name: "Codex", active: true, live: 173, last: 82, completedAt: now,
                                    history: [], model: "gpt", measurement: "test", sessions: sessionsTick2)
        let visible2 = summary2.visibleSessions(now: now.addingTimeInterval(3))
        XCTAssertEqual(visible2.map(\.id), ["s2", "s1", "s3", "s4"],
                       "Active session row order must remain stable across alternating log writes")
    }

    // MARK: - 3. Reader Integration: Claude Tool-Use Grace & Multi-Session Call Collection

    func testClaudeToolUseGraceAndMultiSessionCombinedThroughput() throws {
        let root = try makeTempDir("tokspeed-claude-agg")
        let proj = root.appendingPathComponent("projects/demo")
        try FileManager.default.createDirectory(at: proj, withIntermediateDirectories: true)

        let now = Date()
        let fmt = ISO8601DateFormatter.codex

        // Session 1: finishes a call with stop_reason == "tool_use" (still running tools -> .runningTool, not flickering to idle).
        let s1Lines = [
            "{\"timestamp\":\"\(fmt.string(from: now.addingTimeInterval(-20)))\",\"type\":\"user\",\"sessionId\":\"c1\",\"message\":{\"content\":\"Task 1\"}}",
            "{\"timestamp\":\"\(fmt.string(from: now.addingTimeInterval(-10)))\",\"type\":\"api-request\",\"id\":\"r1\",\"sessionId\":\"c1\"}",
            "{\"timestamp\":\"\(fmt.string(from: now.addingTimeInterval(-6)))\",\"type\":\"assistant\",\"requestRef\":\"r1\",\"sessionId\":\"c1\",\"message\":{\"id\":\"m1\",\"model\":\"claude-opus\",\"stop_reason\":\"tool_use\",\"usage\":{\"input_tokens\":10,\"output_tokens\":400}}}"
        ].joined(separator: "\n") + "\n"

        // Session 2: overlaps exact same [now-10, now-6] interval (4s, 600 tok -> 150 tok/s), still generating r2b.
        let s2Lines = [
            "{\"timestamp\":\"\(fmt.string(from: now.addingTimeInterval(-18)))\",\"type\":\"user\",\"sessionId\":\"c2\",\"message\":{\"content\":\"Task 2\"}}",
            "{\"timestamp\":\"\(fmt.string(from: now.addingTimeInterval(-10)))\",\"type\":\"api-request\",\"id\":\"r2a\",\"sessionId\":\"c2\"}",
            "{\"timestamp\":\"\(fmt.string(from: now.addingTimeInterval(-6)))\",\"type\":\"assistant\",\"requestRef\":\"r2a\",\"sessionId\":\"c2\",\"message\":{\"id\":\"m2\",\"model\":\"claude-sonnet\",\"stop_reason\":\"tool_use\",\"usage\":{\"input_tokens\":10,\"output_tokens\":600}}}",
            "{\"timestamp\":\"\(fmt.string(from: now.addingTimeInterval(-4)))\",\"type\":\"api-request\",\"id\":\"r2b\",\"sessionId\":\"c2\"}"
        ].joined(separator: "\n") + "\n"

        try s1Lines.write(to: proj.appendingPathComponent("c1.jsonl"), atomically: true, encoding: .utf8)
        try s2Lines.write(to: proj.appendingPathComponent("c2.jsonl"), atomically: true, encoding: .utf8)

        let reader = ClaudeReader(home: root.path)
        reader.poll(now: now)

        let snap = reader.snapshot(now: now)
        let byID = Dictionary(uniqueKeysWithValues: snap.summary.sessions.map { ($0.id, $0) })
        XCTAssertEqual(byID["c1"]?.state, .runningTool, "tool_use stop_reason must keep session in runningTool during tool execution")
        XCTAssertEqual(byID["c2"]?.state, .generating)

        // All sessions' completed samples must be exported for history persistence.
        let persisted = reader.completedSpeedSamples(now: now)
        XCTAssertEqual(Set(persisted.map(\.sampleID)), Set(["claude:m1", "claude:m2"]))

        // Aggregate mode combines overlapping 100 tok/s + 150 tok/s = 250 tok/s with concurrency 2.
        let aggregated = snap.resolvedSummary(mode: .aggregate, now: now)
        XCTAssertTrue(aggregated.isAggregated)
        XCTAssertEqual(aggregated.activeSessionCount, 2)
        XCTAssertEqual(aggregated.liveConcurrency, 2)
        XCTAssertNotNil(aggregated.current)
        XCTAssertEqual(aggregated.current!, 250, accuracy: 0.01)
        XCTAssertEqual(aggregated.recent.last?.concurrency, 2)
        XCTAssertEqual(aggregated.recent.last!.speed, 250, accuracy: 0.01)

        // Single-session mode preserves primary session speed (c2 = 150 tok/s).
        let primaryOnly = snap.resolvedSummary(mode: .singleSession, now: now)
        XCTAssertFalse(primaryOnly.isAggregated)
        XCTAssertEqual(primaryOnly.current!, 150, accuracy: 0.01)
    }

    func testCodexMultiSessionOverlapAndSubagentClassification() throws {
        let root = try makeTempDir("tokspeed-codex-agg")
        let sessionsDir = root.appendingPathComponent("sessions/2026/12/06")
        try FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)

        let now = Date()
        let fmt = ISO8601DateFormatter.codex
        let mainID = "11111111-1111-4111-8111-111111111111"
        let subID = "22222222-2222-4222-8222-222222222222"

        let mainRollout = [
            "{\"timestamp\":\"\(fmt.string(from: now.addingTimeInterval(-20)))\",\"type\":\"session_meta\",\"payload\":{\"id\":\"\(mainID)\"}}",
            "{\"timestamp\":\"\(fmt.string(from: now.addingTimeInterval(-10)))\",\"type\":\"event_msg\",\"payload\":{\"type\":\"task_started\"}}",
            "{\"timestamp\":\"\(fmt.string(from: now.addingTimeInterval(-10)))\",\"type\":\"event_msg\",\"payload\":{\"type\":\"user_message\",\"message\":\"Main task\"}}",
            "{\"timestamp\":\"\(fmt.string(from: now.addingTimeInterval(-6)))\",\"type\":\"response_item\",\"payload\":{\"type\":\"message\",\"role\":\"assistant\"}}",
            "{\"timestamp\":\"\(fmt.string(from: now.addingTimeInterval(-5)))\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":{\"last_token_usage\":{\"output_tokens\":400},\"total_token_usage\":{\"total_tokens\":400}}}}"
        ].joined(separator: "\n") + "\n"

        let subRollout = [
            "{\"timestamp\":\"\(fmt.string(from: now.addingTimeInterval(-15)))\",\"type\":\"session_meta\",\"payload\":{\"id\":\"\(subID)\",\"parent_thread_id\":\"\(mainID)\"}}",
            "{\"timestamp\":\"\(fmt.string(from: now.addingTimeInterval(-10)))\",\"type\":\"event_msg\",\"payload\":{\"type\":\"task_started\"}}",
            "{\"timestamp\":\"\(fmt.string(from: now.addingTimeInterval(-10)))\",\"type\":\"event_msg\",\"payload\":{\"type\":\"user_message\",\"message\":\"Subagent worker\"}}",
            "{\"timestamp\":\"\(fmt.string(from: now.addingTimeInterval(-6)))\",\"type\":\"response_item\",\"payload\":{\"type\":\"message\",\"role\":\"assistant\"}}",
            "{\"timestamp\":\"\(fmt.string(from: now.addingTimeInterval(-5)))\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":{\"last_token_usage\":{\"output_tokens\":300},\"total_token_usage\":{\"total_tokens\":300}}}}"
        ].joined(separator: "\n") + "\n"

        try mainRollout.write(to: sessionsDir.appendingPathComponent("rollout-2026-12-06T10-00-00-\(mainID).jsonl"), atomically: true, encoding: .utf8)
        try subRollout.write(to: sessionsDir.appendingPathComponent("rollout-2026-12-06T10-00-05-\(subID).jsonl"), atomically: true, encoding: .utf8)

        let reader = CodexMultiReader(home: root.path)
        reader.poll(forceScan: true, now: now)
        let snap = reader.snapshot(now: now)

        let byID = Dictionary(uniqueKeysWithValues: snap.summary.sessions.map { ($0.id, $0) })
        XCTAssertEqual(byID[mainID]?.isSubagent, false)
        XCTAssertEqual(byID[subID]?.isSubagent, true)

        // Both generated over [now-10, now-6] (4s): main 100 tok/s + subagent 75 tok/s = 175 tok/s combined.
        let agg = snap.resolvedSummary(mode: .aggregate, now: now)
        XCTAssertEqual(agg.activeSessionCount, 2)
        XCTAssertEqual(agg.liveConcurrency, 2)
        XCTAssertEqual(agg.current!, 175, accuracy: 0.01)

        // Main session must appear before subagent in visibleSessions even though subagent started later.
        let visible = agg.visibleSessions(now: now)
        XCTAssertEqual(visible.map(\.id), [mainID, subID])
    }

    // MARK: - 4. Settings Switch, Menu Bar Sync & Chart Hover Concurrency Readout

    func testAppDelegateSpeedModeSwitchAndChartConcurrencyHover() throws {
        let defaults = makeDefaults()
        let storeDir = try makeTempDir("tokspeed-app-agg")
        let store = HistoryStore(path: storeDir.appendingPathComponent("history.sqlite").path)
        let collector = UsageCollector(store: store, collectors: [])
        let delegate = AppDelegate(
            defaults: defaults,
            detectInstalledTools: { [.codex] },
            historyStore: store,
            usageCollector: collector
        )
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        delegate.setStatusItemForTesting(statusItem)
        defer { NSStatusBar.system.removeStatusItem(statusItem) }

        let now = Date()
        let sessions = [
            SessionSummary(id: "s1", title: "Session 1", active: true, live: 100, last: 100,
                           activityAt: now, inFlightStart: now.addingTimeInterval(-12),
                           state: .generating, startedAt: now.addingTimeInterval(-12)),
            SessionSummary(id: "s2", title: "Session 2", active: true, live: 80, last: 80,
                           activityAt: now, inFlightStart: now.addingTimeInterval(-10),
                           state: .generating, startedAt: now.addingTimeInterval(-10))
        ]
        let intervals = [
            CallInterval(sessionID: "s1", startedAt: now.addingTimeInterval(-8), completedAt: now.addingTimeInterval(-4), output: 400),
            CallInterval(sessionID: "s2", startedAt: now.addingTimeInterval(-8), completedAt: now.addingTimeInterval(-4), output: 320)
        ]
        let baseSummary = SpeedSummary(
            name: SourceMode.codex.label,
            active: true,
            live: 100,
            last: 100,
            completedAt: now.addingTimeInterval(-4),
            history: [CallHistoryPoint(completedAt: now.addingTimeInterval(-4), speed: 100)],
            model: "gpt-5-codex",
            measurement: "base",
            sessions: sessions
        )
        let snap = SourceSnapshot(
            source: .codex,
            summary: baseSummary,
            activityDate: now,
            inFlightStart: now.addingTimeInterval(-12),
            liveSpeed: 100,
            hasData: true,
            diagnostic: SourceDiagnostic(source: .codex, path: "/tmp/codex", status: "active", sampleCount: 2),
            callIntervals: intervals
        )

        // Default speed mode is Combined throughput -> menu bar shows 180 tok/s.
        XCTAssertEqual(delegate.speedAggregationMode, .aggregate)
        delegate.applySnapshot(AppSnapshot(
            installedSources: [.codex],
            snapshots: [.codex: snap],
            cursorHookStatus: .notInstalled,
            hermesPluginStatus: .notInstalled,
            capturedAt: now
        ))
        XCTAssertEqual(statusItem.button?.title.trimmingCharacters(in: .whitespaces), "180 tok/s")
        XCTAssertTrue(statusItem.button?.toolTip?.contains("180") == true)

        // Settings popup switches live to Primary session -> menu bar switches to 100 tok/s immediately.
        let settings = delegate.prepareSettings()
        XCTAssertEqual(settings.aggregationPopup.indexOfSelectedItem, 0)
        settings.aggregationPopup.selectItem(at: 1)
        XCTAssertTrue(NSApp.sendAction(settings.aggregationPopup.action!, to: settings.aggregationPopup.target, from: settings.aggregationPopup))
        XCTAssertEqual(delegate.speedAggregationMode, .singleSession)
        XCTAssertEqual(defaults.string(forKey: "speedAggregationMode"), SpeedAggregationMode.singleSession.rawValue)
        XCTAssertEqual(statusItem.button?.title.trimmingCharacters(in: .whitespaces), "100 tok/s")

        // Switch back to Combined throughput and verify chart hover readout displays (×2).
        settings.aggregationPopup.selectItem(at: 0)
        XCTAssertTrue(NSApp.sendAction(settings.aggregationPopup.action!, to: settings.aggregationPopup.target, from: settings.aggregationPopup))
        XCTAssertEqual(delegate.speedAggregationMode, .aggregate)
        XCTAssertEqual(statusItem.button?.title.trimmingCharacters(in: .whitespaces), "180 tok/s")

        let panel = SpeedPanelView(sources: [.codex], layout: .chart)
        let resolved = snap.resolvedSummary(mode: .aggregate, now: now)
        panel.update([.codex: resolved], now: now)
        let readings = CallHistoryView.visibleReadings(panel.chart.series, in: panel.chart.bounds)
        let point = try XCTUnwrap(readings.first?.first?.first)
        XCTAssertEqual(point.sample.concurrency, 2)
        panel.chart.track(at: point.position)
        XCTAssertTrue(panel.hoverText.contains("(×2)"), "Concurrent chart point hover must show (×2): \(panel.hoverText)")
        XCTAssertTrue(panel.hoverText.contains("180"), "Concurrent chart point hover must show combined speed: \(panel.hoverText)")

        // Hovering the card itself mentions active session count.
        panel.chart.track(at: nil)
        panel.cards[0].onHoverChange?(.codex, true)
        XCTAssertTrue(panel.hoverText.contains(L10n.text("%d active sessions", 2)),
                      "Card hover readout must mention active session count: \(panel.hoverText)")
    }

    // MARK: - 5. Active-Session Sum Consistency, Stale/Waiting Guards & Rate-Weighted History

    func testActiveSessionsSumMatchesSubRowsAndExcludesIdleWaitingAndStale() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let sessions = [
            SessionSummary(id: "s1", title: "Alpha", active: true, live: 144, last: 144,
                           activityAt: now.addingTimeInterval(-2), inFlightStart: now.addingTimeInterval(-30),
                           state: .generating, startedAt: now.addingTimeInterval(-30)),
            SessionSummary(id: "s2", title: "Beta", active: true, live: 186, last: 186,
                           activityAt: now.addingTimeInterval(-5), inFlightStart: now.addingTimeInterval(-40),
                           state: .runningTool, startedAt: now.addingTimeInterval(-40)),
            SessionSummary(id: "s3", title: "Gamma", active: true, live: 196, last: 196,
                           activityAt: now.addingTimeInterval(-8), inFlightStart: now.addingTimeInterval(-50),
                           state: .generating, startedAt: now.addingTimeInterval(-50)),
            // Active session that just started a new turn (live == nil, old turn had last == 245):
            // must wait with spinner and NEVER leak old 245 into the live sum.
            SessionSummary(id: "s-wait", title: "New turn waiting", active: true, live: nil, last: 245,
                           activityAt: now.addingTimeInterval(-1), inFlightStart: now.addingTimeInterval(-1),
                           state: .generating, startedAt: now.addingTimeInterval(-1)),
            // Stale .runningTool session silent for >120s must not inflate the live total.
            SessionSummary(id: "s-stale", title: "Stale tool", active: true, live: 150, last: 150,
                           activityAt: now.addingTimeInterval(-180), inFlightStart: now.addingTimeInterval(-200),
                           state: .runningTool, startedAt: now.addingTimeInterval(-200)),
            // Recently finished idle session in 60s cooldown must not be included in live sum.
            SessionSummary(id: "s-idle", title: "Finished", active: false, live: nil, last: 102,
                           activityAt: now.addingTimeInterval(-30), inFlightStart: nil,
                           state: .idle, startedAt: now.addingTimeInterval(-120))
        ]
        let baseSummary = SpeedSummary(
            name: SourceMode.antigravity.label,
            active: true,
            live: 144,
            last: 144,
            completedAt: now.addingTimeInterval(-2),
            history: [CallHistoryPoint(completedAt: now.addingTimeInterval(-2), speed: 144)],
            model: "gemini",
            measurement: "base",
            sessions: sessions
        )
        let snap = SourceSnapshot(
            source: .antigravity,
            summary: baseSummary,
            activityDate: now,
            inFlightStart: now.addingTimeInterval(-50),
            liveSpeed: 144,
            hasData: true,
            diagnostic: SourceDiagnostic(source: .antigravity, path: "/tmp/ag", status: "active", sampleCount: 3),
            callIntervals: []
        )

        let resolved = snap.resolvedSummary(mode: .aggregate, now: now)
        XCTAssertTrue(resolved.isAggregated)
        XCTAssertEqual(resolved.current ?? -1, 526, accuracy: 0.01, "Live total must equal 144 + 186 + 196")
        XCTAssertEqual(resolved.liveConcurrency, 3)
        XCTAssertEqual(resolved.caption(now: now), L10n.text("Live · ×%d", 3))

        // Verify waiting session with previous-turn `last` shows spinner instead of stale speed.
        let waitingSession = sessions.first { $0.id == "s-wait" }!
        XCTAssertNil(waitingSession.current)
        XCTAssertNil(waitingSession.speed)
        XCTAssertTrue(waitingSession.isWaitingForSpeed)

        // Verify Classic panel renders main total and spinner for waiting row cleanly.
        let classic = SpeedPanelView(sources: [.antigravity], layout: .classic)
        classic.update([.antigravity: resolved], now: now)
        let card = classic.cards[0]
        XCTAssertEqual(card.summary?.value, "526")
        let waitRow = card.sessionRows.first { $0.titleLabel.stringValue == "New turn waiting" }
        XCTAssertNotNil(waitRow)
        XCTAssertTrue(waitRow?.spinner.isSpinning == true)
        XCTAssertTrue(waitRow?.speedLabel.isHidden == true)
    }

    func testRateWeightedWallClockIntervalsAndDistinctSessionConcurrency() {
        let base = Date(timeIntervalSince1970: 1_800_000_000)

        // Two streaming sessions with long TTFT (20s) + short non-overlapping streams (2s each):
        // Wall-clock spans overlap completely [0, 22] and [0, 22], with streaming rates 150 and 200 tok/s.
        let concurrent = [
            CallInterval(sessionID: "s1", startedAt: base, completedAt: base.addingTimeInterval(22), output: 300, rate: 150),
            CallInterval(sessionID: "s2", startedAt: base, completedAt: base.addingTimeInterval(22), output: 400, rate: 200)
        ]
        let combined = SpeedAggregator.intervalUnionThroughput(intervals: concurrent)!
        XCTAssertEqual(combined.speed, 350, accuracy: 0.01, "Concurrent streaming sessions must sum rates (150 + 200)")
        XCTAssertEqual(combined.peakConcurrency, 2)

        // Adding a 3rd overlapping session with an E2E fallback (10 tok/s) must ADD +10, never drag 350 down!
        let withFallback = concurrent + [
            CallInterval(sessionID: "s3", startedAt: base, completedAt: base.addingTimeInterval(22), output: 220, rate: 10)
        ]
        let withFallbackResult = SpeedAggregator.intervalUnionThroughput(intervals: withFallback)!
        XCTAssertEqual(withFallbackResult.speed, 360, accuracy: 0.01)
        XCTAssertEqual(withFallbackResult.peakConcurrency, 3)

        // Same-session overlapping jitter must NOT fake concurrency == 2.
        let jitteredSingle = [
            CallInterval(sessionID: "s1", startedAt: base, completedAt: base.addingTimeInterval(10), output: 1000, rate: 100),
            CallInterval(sessionID: "s1", startedAt: base.addingTimeInterval(9.9), completedAt: base.addingTimeInterval(20), output: 1000, rate: 100)
        ]
        let singleResult = SpeedAggregator.intervalUnionThroughput(intervals: jitteredSingle)!
        XCTAssertEqual(singleResult.peakConcurrency, 1)
    }

    func testAntigravityMultiSessionShortStreamsPendingWALAndZombieTimeout() throws {
        let root = try makeTempDir("tokspeed-ag-multi")
        let convDir = root.appendingPathComponent("conversations")
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)

        func exec(_ url: URL, _ sql: String) throws {
            var db: OpaquePointer?
            guard sqlite3_open(url.path, &db) == SQLITE_OK else {
                throw NSError(domain: "AGFixture", code: 1)
            }
            defer { sqlite3_close_v2(db) }
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
                throw NSError(domain: "AGFixture", code: 2)
            }
        }
        func varint(_ input: UInt64) -> Data {
            var v = input, out = Data()
            while v >= 128 { out.append(UInt8(v & 127) | 128); v >>= 7 }
            out.append(UInt8(v))
            return out
        }
        func integer(_ field: UInt64, _ value: UInt64) -> Data { varint(field << 3) + varint(value) }
        func message(_ field: UInt64, _ value: Data) -> Data { varint(field << 3 | 2) + varint(UInt64(value.count)) + value }
        func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
        func stepMeta(start: UInt64, end: UInt64?) -> String {
            var blob = message(1, integer(1, start))
            if let end { blob += message(7, integer(1, end)) }
            return "X'\(hex(blob))'"
        }
        func genBlob(output: UInt64, step: UInt64, ttftSec: UInt64, streamNanos: UInt64) -> String {
            let stream = message(12, integer(1, streamNanos / 1_000_000_000) + integer(2, streamNanos % 1_000_000_000))
            let chat = message(4, integer(3, output)) + message(11, integer(1, ttftSec)) + stream + message(21, Data("gemini-pro".utf8))
            return "X'\(hex(message(1, chat) + message(2, varint(step))))'"
        }

        let nowSec: UInt64 = 1_800_000_000
        let now = Date(timeIntervalSince1970: Double(nowSec))
        let idA = "11111111-1111-4111-8111-111111111111"
        let idB = "22222222-2222-4222-8222-222222222222"
        let idC = "33333333-3333-4333-8333-333333333333"
        let idTool = "55555555-5555-4555-8555-555555555555"
        let idZombie = "44444444-4444-4444-8444-444444444444"

        let summaryDB = root.appendingPathComponent("conversation_summaries.db")
        try exec(summaryDB, """
            CREATE TABLE conversation_summaries (conversation_id TEXT, title TEXT, status TEXT, last_modified_time INTEGER);
            INSERT INTO conversation_summaries VALUES
                ('\(idA)', 'Session A', 'CASCADE_RUN_STATUS_RUNNING', 400),
                ('\(idB)', 'Session B', 'CASCADE_RUN_STATUS_RUNNING', 390),
                ('\(idC)', 'Session C', 'CASCADE_RUN_STATUS_RUNNING', 380),
                ('\(idTool)', 'Session Tool', 'CASCADE_RUN_STATUS_RUNNING', 370),
                ('\(idZombie)', 'Zombie running', 'CASCADE_RUN_STATUS_RUNNING', 100);
            """)

        let schema = "CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, status INTEGER, metadata BLOB); CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB);"
        // Session A: completed model call [-20, -3], ttft=15s, stream=2s, output=300 -> 150 tok/s (waiting for next model step -> .generating).
        try exec(convDir.appendingPathComponent("\(idA).db"), schema + """
            INSERT INTO steps VALUES (0, 14, 3, \(stepMeta(start: nowSec - 25, end: nil)));
            INSERT INTO steps VALUES (1, 15, 3, \(stepMeta(start: nowSec - 20, end: nowSec - 3)));
            INSERT INTO gen_metadata VALUES (0, \(genBlob(output: 300, step: 1, ttftSec: 15, streamNanos: 2_000_000_000)));
            """)
        // Session B: pending WAL model call (step_type=15, status=8) with step.end continuously updated to `now`, ttft=18s, stream=2s, output=400 -> 200 tok/s.
        try exec(convDir.appendingPathComponent("\(idB).db"), schema + """
            INSERT INTO steps VALUES (0, 14, 3, \(stepMeta(start: nowSec - 25, end: nil)));
            INSERT INTO steps VALUES (1, 15, 8, \(stepMeta(start: nowSec - 20, end: nowSec)));
            INSERT INTO gen_metadata VALUES (0, \(genBlob(output: 400, step: 1, ttftSec: 18, streamNanos: 2_000_000_000)));
            """)
        // Session C: completed call with tiny 0.05s stream -> E2E fallback (output=151 / 15.05s ≈ 10.03 tok/s)
        // occurring completely inside Session A's [-20, -3] wall-clock span.
        try exec(convDir.appendingPathComponent("\(idC).db"), schema + """
            INSERT INTO steps VALUES (0, 14, 3, \(stepMeta(start: nowSec - 22, end: nil)));
            INSERT INTO steps VALUES (1, 15, 3, \(stepMeta(start: nowSec - 18, end: nowSec - 3)));
            INSERT INTO gen_metadata VALUES (0, \(genBlob(output: 151, step: 1, ttftSec: 15, streamNanos: 50_000_000)));
            """)
        // Session Tool: completed model call (160 tok/s) followed by pending tool step (step_type=132, status=2 -> .runningTool),
        // still contributing to live combined throughput (4a).
        try exec(convDir.appendingPathComponent("\(idTool).db"), schema + """
            INSERT INTO steps VALUES (0, 14, 3, \(stepMeta(start: nowSec - 40, end: nil)));
            INSERT INTO steps VALUES (1, 15, 3, \(stepMeta(start: nowSec - 38, end: nowSec - 30)));
            INSERT INTO steps VALUES (2, 132, 2, \(stepMeta(start: nowSec - 10, end: nil)));
            INSERT INTO gen_metadata VALUES (0, \(genBlob(output: 320, step: 1, ttftSec: 6, streamNanos: 2_000_000_000)));
            """)
        // Zombie session: RUNNING in summary, NO pending step, latestStep 150s ago (> 120s timeout) -> must be idle!
        try exec(convDir.appendingPathComponent("\(idZombie).db"), schema + """
            INSERT INTO steps VALUES (0, 14, 3, \(stepMeta(start: nowSec - 170, end: nil)));
            INSERT INTO steps VALUES (1, 15, 3, \(stepMeta(start: nowSec - 160, end: nowSec - 150)));
            INSERT INTO gen_metadata VALUES (0, \(genBlob(output: 500, step: 1, ttftSec: 8, streamNanos: 2_000_000_000)));
            """)

        let reader = AntigravityReader(root: root.path)
        reader.poll(now: now)
        let snap = reader.snapshot(now: now)

        // Pending interval from Session B must NOT be projected into the future.
        let pendingIntervals = snap.callIntervals.filter(\.isPending)
        XCTAssertEqual(pendingIntervals.count, 1)
        XCTAssertLessThanOrEqual(pendingIntervals[0].completedAt.timeIntervalSince1970, now.timeIntervalSince1970 + 0.001)

        // State classification: step_type=132 pending -> .runningTool; model pending / running -> .generating; zombie -> .idle.
        let byID = Dictionary(uniqueKeysWithValues: snap.summary.sessions.map { ($0.id, $0) })
        XCTAssertEqual(byID[idZombie]?.state, .idle)
        XCTAssertEqual(byID[idA]?.state, .generating)
        XCTAssertEqual(byID[idB]?.state, .generating)
        XCTAssertEqual(byID[idTool]?.state, .runningTool)

        // Aggregate live speed = 150 (A) + 200 (B) + ~10.03 (C) + 160 (Tool) = ~520.03 tok/s (zombie 250 excluded!).
        let agg = snap.resolvedSummary(mode: .aggregate, now: now)
        XCTAssertEqual(agg.activeSessionCount, 4)
        XCTAssertEqual(agg.liveConcurrency, 4)
        XCTAssertNotNil(agg.current)
        XCTAssertEqual(agg.current!, 150 + 200 + (151.0 / 15.05) + 160, accuracy: 0.2)

        // Completed history curve for overlapping A (150) + C (~10) must be > 150 (never dragged below A by C's E2E fallback!).
        let lastPoint = try XCTUnwrap(agg.recent.last)
        XCTAssertEqual(lastPoint.concurrency, 2)
        XCTAssertEqual(lastPoint.speed, (17.0 * 150.0 + 151.0) / 17.0, accuracy: 0.2)
        XCTAssertGreaterThan(lastPoint.speed, 150)
    }

    // MARK: - 6. Session Activity State Transitions & Breathing Indicator

    func testCodexToolCallStateTransitionsAndBreathingIndicator() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let fmt = ISO8601DateFormatter.codex
        let root = try makeTempDir("tokspeed-codex-toolstate")
        let sessionsDir = root.appendingPathComponent("sessions/2026/12/06")
        try FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
        let sid = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
        let rolloutURL = sessionsDir.appendingPathComponent("rollout-2026-12-06T12-00-00-\(sid).jsonl")

        func append(_ lines: [String]) throws {
            let chunk = lines.joined(separator: "\n") + "\n"
            if FileManager.default.fileExists(atPath: rolloutURL.path) {
                let handle = try FileHandle(forWritingTo: rolloutURL)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: Data(chunk.utf8))
            } else {
                try chunk.write(to: rolloutURL, atomically: true, encoding: .utf8)
            }
        }

        let reader = RolloutReader()

        // 1. Turn starts & assistant streams reasoning/message -> must stay .generating.
        try append([
            "{\"timestamp\":\"\(fmt.string(from: now.addingTimeInterval(-20)))\",\"type\":\"session_meta\",\"payload\":{\"id\":\"\(sid)\"}}",
            "{\"timestamp\":\"\(fmt.string(from: now.addingTimeInterval(-18)))\",\"type\":\"event_msg\",\"payload\":{\"type\":\"task_started\"}}",
            "{\"timestamp\":\"\(fmt.string(from: now.addingTimeInterval(-18)))\",\"type\":\"event_msg\",\"payload\":{\"type\":\"user_message\",\"message\":\"Run build\"}}",
            "{\"timestamp\":\"\(fmt.string(from: now.addingTimeInterval(-15)))\",\"type\":\"response_item\",\"payload\":{\"type\":\"reasoning\"}}",
            "{\"timestamp\":\"\(fmt.string(from: now.addingTimeInterval(-14)))\",\"type\":\"response_item\",\"payload\":{\"type\":\"message\",\"role\":\"assistant\"}}"
        ])
        reader.read(rolloutURL)
        XCTAssertEqual(reader.activityState(at: now), .generating)

        // 2. Parallel tool calls (with status:"completed" matching real OpenAI Responses API rollout format) -> .runningTool.
        try append([
            "{\"timestamp\":\"\(fmt.string(from: now.addingTimeInterval(-12)))\",\"type\":\"response_item\",\"payload\":{\"type\":\"custom_tool_call\",\"call_id\":\"call_1\",\"status\":\"completed\"}}",
            "{\"timestamp\":\"\(fmt.string(from: now.addingTimeInterval(-12)))\",\"type\":\"response_item\",\"payload\":{\"type\":\"function_call\",\"call_id\":\"call_2\",\"status\":\"completed\"}}",
            "{\"timestamp\":\"\(fmt.string(from: now.addingTimeInterval(-11)))\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":{\"last_token_usage\":{\"output_tokens\":300},\"total_token_usage\":{\"total_tokens\":300}}}}"
        ])
        reader.read(rolloutURL)
        XCTAssertEqual(reader.activityState(at: now), .runningTool)

        // 3. First tool returns while second is still running -> stays .runningTool.
        try append([
            "{\"timestamp\":\"\(fmt.string(from: now.addingTimeInterval(-8)))\",\"type\":\"response_item\",\"payload\":{\"type\":\"custom_tool_call_output\",\"call_id\":\"call_1\"}}"
        ])
        reader.read(rolloutURL)
        XCTAssertEqual(reader.activityState(at: now), .runningTool)

        // 4. Second tool returns -> back to .generating while model processes tool outputs.
        try append([
            "{\"timestamp\":\"\(fmt.string(from: now.addingTimeInterval(-5)))\",\"type\":\"response_item\",\"payload\":{\"type\":\"function_call_output\",\"call_id\":\"call_2\"}}"
        ])
        reader.read(rolloutURL)
        XCTAssertEqual(reader.activityState(at: now), .generating)

        // 5. Turn completes -> .idle.
        try append([
            "{\"timestamp\":\"\(fmt.string(from: now.addingTimeInterval(-2)))\",\"type\":\"event_msg\",\"payload\":{\"type\":\"task_complete\"}}"
        ])
        reader.read(rolloutURL)
        XCTAssertEqual(reader.activityState(at: now), .idle)

        // 6. Verify ClassicSessionRowView breathing animation lifecycle, tool state styling, tooltips & Reduce Motion.
        let sessions = [
            SessionSummary(id: "g", title: "Streaming task", active: true, live: 144, last: 144,
                           activityAt: now.addingTimeInterval(-1), inFlightStart: now.addingTimeInterval(-20),
                           state: .generating, startedAt: now.addingTimeInterval(-20)),
            SessionSummary(id: "t", title: "Running cargo test", active: true, live: 120, last: 120,
                           activityAt: now.addingTimeInterval(-2), inFlightStart: now.addingTimeInterval(-30),
                           state: .runningTool, startedAt: now.addingTimeInterval(-30)),
            SessionSummary(id: "tw", title: "First tool wait", active: true, live: nil, last: nil,
                           activityAt: now.addingTimeInterval(-3), inFlightStart: now.addingTimeInterval(-7),
                           state: .runningTool, startedAt: now.addingTimeInterval(-7)),
            SessionSummary(id: "i", title: "Cooling down", active: false, live: nil, last: 95,
                           activityAt: now.addingTimeInterval(-25), inFlightStart: nil,
                           state: .idle, startedAt: now.addingTimeInterval(-60))
        ]
        let summary = SpeedSummary(
            name: SourceMode.antigravity.label,
            active: true,
            live: 264,
            last: 144,
            completedAt: now,
            history: [],
            model: "gemini",
            measurement: "test",
            sessions: sessions
        )
        let panel = SpeedPanelView(sources: [.antigravity], layout: .classic)
        panel.update([.antigravity: summary], now: now)
        let rows = panel.cards[0].sessionRows
        XCTAssertEqual(rows.count, 4)

        let genRow = try XCTUnwrap(rows.first { $0.titleLabel.stringValue == "Streaming task" })
        let toolRow = try XCTUnwrap(rows.first { $0.titleLabel.stringValue == "Running cargo test" })
        let toolWaitRow = try XCTUnwrap(rows.first { $0.titleLabel.stringValue == "First tool wait" })
        let idleRow = try XCTUnwrap(rows.first { $0.titleLabel.stringValue == "Cooling down" })

        for row in rows {
            row.statusIndicator.reduceMotionOverride = false
        }

        // Off-window (menu closed): zero animations running.
        XCTAssertFalse(genRow.statusIndicator.isBreathing)
        XCTAssertFalse(toolRow.statusIndicator.isBreathing)
        XCTAssertFalse(idleRow.statusIndicator.isBreathing)

        // Attach to window (menu open): only .generating breathes.
        let window = NSWindow(contentRect: panel.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView?.addSubview(panel)
        XCTAssertTrue(genRow.statusIndicator.isBreathing)
        XCTAssertFalse(toolRow.statusIndicator.isBreathing)
        XCTAssertFalse(toolWaitRow.statusIndicator.isBreathing)
        XCTAssertFalse(idleRow.statusIndicator.isBreathing)

        // Tooltips clearly convey each state.
        XCTAssertTrue(genRow.toolTip?.contains(L10n.text("Generating")) == true)
        XCTAssertTrue(toolRow.toolTip?.contains(L10n.text("Running tool")) == true)
        XCTAssertEqual(toolWaitRow.toolTip, L10n.text("%@ is running tool (%d s elapsed)", "First tool wait", 7))
        XCTAssertTrue(idleRow.toolTip?.contains(L10n.text("Idle")) == true)

        // Reduce Motion disables breathing immediately.
        genRow.statusIndicator.reduceMotionOverride = true
        XCTAssertFalse(genRow.statusIndicator.isBreathing)
        genRow.statusIndicator.reduceMotionOverride = false
        XCTAssertTrue(genRow.statusIndicator.isBreathing)

        // Detach from window (menu dismissed): breathing stops immediately.
        panel.removeFromSuperview()
        XCTAssertFalse(genRow.statusIndicator.isBreathing)
    }

    // MARK: - 7. Full Sub-Session Listing & Lightweight Fold/Expand Controls

    func testUnlimitedVisibleSessionsAndClassicFoldControls() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        // 8 active sessions (6 generating + 2 runningTool) + 1 cooling idle session = 9 total.
        var sessions: [SessionSummary] = []
        for idx in 1...8 {
            let state: SessionActivityState = idx <= 6 ? .generating : .runningTool
            sessions.append(SessionSummary(
                id: "s\(idx)",
                title: "Worker \(idx)",
                active: true,
                live: Double(100 + idx * 10),
                last: Double(100 + idx * 10),
                activityAt: now.addingTimeInterval(-Double(idx)),
                inFlightStart: now.addingTimeInterval(-Double(idx * 10)),
                state: state,
                startedAt: now.addingTimeInterval(-Double(idx * 10))
            ))
        }
        sessions.append(SessionSummary(
            id: "s9",
            title: "Finished worker",
            active: false,
            live: nil,
            last: 90,
            activityAt: now.addingTimeInterval(-20),
            inFlightStart: nil,
            state: .idle,
            startedAt: now.addingTimeInterval(-120)
        ))

        let summary = SpeedSummary(
            name: SourceMode.antigravity.label,
            active: true,
            live: 1160,
            last: 110,
            completedAt: now,
            history: [],
            model: "gemini",
            measurement: "test",
            sessions: sessions
        )

        // visibleSessions returns all 9 without truncating at 6.
        XCTAssertEqual(summary.visibleSessions(now: now).count, 9)
        XCTAssertEqual(summary.visibleSessions(now: now, limit: 6).count, 6)

        let panel = SpeedPanelView(sources: [.antigravity, .codex], layout: .classic)
        let idleCodex = SpeedSummary(name: "Codex", active: false, live: nil, last: 40, completedAt: now, history: [], model: "gpt", measurement: "test")
        var heightChangeCount = 0
        panel.onHeightChange = { heightChangeCount += 1 }
        var pinClicks = 0
        panel.cards[0].onClick = { _ in pinClicks += 1 }

        panel.update([.antigravity: summary, .codex: idleCodex], now: now)
        let card = panel.cards[0]
        let toggleRow = try XCTUnwrap(card.sessionToggleRow)
        let pill = try XCTUnwrap(card.concurrencyPillButton)

        // Default (.standard): shows first 6 rows + "Show 3 more" toggle row.
        XCTAssertEqual(card.totalEligibleSessionCount, 9)
        XCTAssertEqual(card.sessionRows.count, 6)
        XCTAssertFalse(toggleRow.isHidden)
        XCTAssertEqual(toggleRow.displayText, L10n.text("Show %d more", 3))
        XCTAssertFalse(pill.isHidden)
        XCTAssertEqual(pill.pillText, "×8")
        let standardHeight = panel.frame.height

        // Hit-testing interactive controls must NOT route to card (prevents accidental Pin blue bar).
        // NSView.hitTest(_:) expects a point in the receiver's superview coordinate space (`panel`).
        let togglePointInPanel = panel.convert(NSPoint(x: toggleRow.bounds.midX, y: toggleRow.bounds.midY), from: toggleRow)
        XCTAssertTrue(card.hitTest(togglePointInPanel) === toggleRow)
        let pillPointInPanel = panel.convert(NSPoint(x: pill.bounds.midX, y: pill.bounds.midY), from: pill)
        XCTAssertTrue(card.hitTest(pillPointInPanel) === pill)

        // Expand all -> all 9 rows visible, toggle switches to "Show less", height grows by 3 rows.
        heightChangeCount = 0
        toggleRow.performClick(nil)
        XCTAssertEqual(card.sessionDisplayMode, .expandedAll)
        XCTAssertEqual(card.sessionRows.count, 9)
        XCTAssertEqual(toggleRow.displayText, L10n.text("Show less"))
        XCTAssertEqual(panel.frame.height, standardHeight + 3 * ClassicSessionRowView.height, accuracy: 0.5)
        XCTAssertEqual(heightChangeCount, 1)
        XCTAssertEqual(pinClicks, 0)

        // Click ×8 pill -> collapses entire sub-session list; pill displays "×8 ▸".
        pill.performClick(nil)
        XCTAssertEqual(card.sessionDisplayMode, .collapsed)
        XCTAssertEqual(card.sessionRows.count, 0)
        XCTAssertTrue(toggleRow.isHidden)
        XCTAssertEqual(pill.pillText, "×8 ▸")
        XCTAssertEqual(card.frame.height, SpeedPanelView.legendHeight, accuracy: 0.5)
        XCTAssertEqual(pinClicks, 0)

        // Click ×8 ▸ pill again -> restores previous expandedAll state (all 9 rows).
        pill.performClick(nil)
        XCTAssertEqual(card.sessionDisplayMode, .expandedAll)
        XCTAssertEqual(card.sessionRows.count, 9)
        XCTAssertEqual(pill.pillText, "×8")

        // Click "Show less" -> returns to 6-row standard view.
        toggleRow.performClick(nil)
        XCTAssertEqual(card.sessionDisplayMode, .standard)
        XCTAssertEqual(card.sessionRows.count, 6)
        XCTAssertEqual(toggleRow.displayText, L10n.text("Show %d more", 3))
        XCTAssertEqual(panel.frame.height, standardHeight, accuracy: 0.5)
    }
}
