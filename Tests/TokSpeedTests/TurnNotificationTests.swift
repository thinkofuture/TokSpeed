import AppKit
import Foundation
@testable import TokSpeedApp
import XCTest

private final class MockTurnNotifier: NotificationDelivering {
    var isAvailable: Bool
    var grantAuthorization: Bool
    var deferAuthorization: Bool
    private(set) var authRequestCount = 0
    private(set) var delivered: [CompletedTurnNotification] = []
    private var pendingAuthCompletions: [(Bool) -> Void] = []

    init(isAvailable: Bool = true, grantAuthorization: Bool = true, deferAuthorization: Bool = false) {
        self.isAvailable = isAvailable
        self.grantAuthorization = grantAuthorization
        self.deferAuthorization = deferAuthorization
    }

    func requestAuthorization(completion: @escaping (Bool) -> Void) {
        authRequestCount += 1
        if deferAuthorization {
            pendingAuthCompletions.append(completion)
        } else {
            completion(grantAuthorization)
        }
    }

    func finishNextAuthorization(granted: Bool) {
        guard !pendingAuthCompletions.isEmpty else { return }
        let completion = pendingAuthCompletions.removeFirst()
        completion(granted)
    }

    func deliver(_ event: CompletedTurnNotification) {
        delivered.append(event)
    }
}

@MainActor
final class TurnNotificationTests: XCTestCase {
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

    private func makeDefaults() -> UserDefaults {
        let suite = "io.github.thinkofuture.tokspeed.m34.\(UUID().uuidString)"
        suites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    private func makeTempStore() throws -> HistoryStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokspeed-m34-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return HistoryStore(path: dir.appendingPathComponent("history.sqlite").path)
    }

    private func send(_ control: NSControl) {
        XCTAssertTrue(NSApp.sendAction(control.action!, to: control.target, from: control))
    }

    private func makeSnapshot(source: SourceMode,
                              inFlightStart: Date?,
                              completedAt: Date?,
                              live: Double? = nil,
                              last: Double? = nil,
                              model: String = "claude-opus-4-6",
                              activityDate: Date? = nil) -> SourceSnapshot {
        let active = inFlightStart != nil
        let effectiveActivity = activityDate ?? max(inFlightStart ?? .distantPast, completedAt ?? .distantPast)
        let summary = SpeedSummary(
            name: source.label,
            active: active,
            live: live,
            last: last,
            completedAt: completedAt,
            history: [],
            model: model,
            measurement: "test"
        )
        return SourceSnapshot(
            source: source,
            summary: summary,
            activityDate: effectiveActivity,
            inFlightStart: inFlightStart,
            liveSpeed: live,
            hasData: active || completedAt != nil,
            diagnostic: SourceDiagnostic(source: source, path: "/tmp/\(source.rawValue).log", status: active ? "active" : "ready", sampleCount: 1)
        )
    }

    private func makeAppSnapshot(sources: [SourceMode: SourceSnapshot],
                                 installed: Set<SourceMode>? = nil,
                                 at now: Date) -> AppSnapshot {
        AppSnapshot(
            installedSources: installed ?? Set(sources.keys),
            snapshots: sources,
            cursorHookStatus: .notInstalled,
            hermesPluginStatus: .notInstalled,
            capturedAt: now
        )
    }

    // MARK: - 1. Default Off & Zero Startup Authorization Request

    func testDefaultOffAndNoStartupAuthorizationPrompt() throws {
        let store = try makeTempStore()
        let defaults = makeDefaults()
        let collector = UsageCollector(store: store, collectors: [])
        let notifier = MockTurnNotifier(isAvailable: true, grantAuthorization: true)

        let delegate = AppDelegate(
            defaults: defaults,
            detectInstalledTools: { [.claude, .codex] },
            historyStore: store,
            usageCollector: collector,
            turnNotifier: notifier
        )

        XCTAssertFalse(delegate.longTurnNotificationEnabled)
        XCTAssertEqual(delegate.longTurnNotificationThresholdSeconds, 60)
        XCTAssertEqual(notifier.authRequestCount, 0)

        let settings = delegate.prepareSettings()
        defer { settings.window?.close() }
        XCTAssertEqual(settings.generalGrid.numberOfRows, 3)
        XCTAssertEqual(settings.longTurnNotificationCheckbox.state, .off)
        XCTAssertTrue(settings.longTurnNotificationCheckbox.isEnabled)
        XCTAssertFalse(settings.longTurnThresholdPopup.isEnabled)
        XCTAssertEqual(notifier.authRequestCount, 0)

        // Feed a completed 75-second turn while default-off: zero notifications and zero auth prompts.
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)
        for offset in stride(from: 0.0, through: 60.0, by: 20.0) {
            let now = t0.addingTimeInterval(offset)
            let snap = makeSnapshot(source: .claude, inFlightStart: t0, completedAt: nil, live: 88, last: nil)
            delegate.applySnapshot(makeAppSnapshot(sources: [.claude: snap], at: now))
        }
        let completed = makeSnapshot(source: .claude, inFlightStart: nil, completedAt: t0.addingTimeInterval(75), live: nil, last: 92)
        delegate.applySnapshot(makeAppSnapshot(sources: [.claude: completed], at: t0.addingTimeInterval(75)))
        delegate.applySnapshot(makeAppSnapshot(sources: [.claude: completed], at: t0.addingTimeInterval(82)))

        XCTAssertEqual(notifier.authRequestCount, 0)
        XCTAssertTrue(notifier.delivered.isEmpty)
    }

    // MARK: - 2. SystemTurnNotifier Bundle Guard & Zero-Crash Under xctest

    func testSystemTurnNotifierBundleGuardAndSafeNoOpInTests() throws {
        XCTAssertFalse(SystemTurnNotifier.canUseSystemNotifications(bundle: .main))

        let notifier = SystemTurnNotifier()
        XCTAssertFalse(notifier.isAvailable)

        let authExp = expectation(description: "requestAuthorization returns false safely under xctest")
        notifier.requestAuthorization { granted in
            XCTAssertFalse(granted)
            XCTAssertTrue(Thread.isMainThread)
            authExp.fulfill()
        }
        wait(for: [authExp], timeout: 2.0)

        // Must never crash when delivering under xctest.
        let event = CompletedTurnNotification(
            source: .codex,
            durationSeconds: 72,
            speed: 84.2,
            model: "gpt-5-codex",
            completedAt: Date(timeIntervalSince1970: 1_760_000_072)
        )
        notifier.deliver(event)

        // Synthetic .app bundle with CFBundleIdentifier is recognized as eligible; without identifier is rejected.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tokspeed-bundle-guard-\(UUID().uuidString)")
        tempDirs.append(root)

        let validApp = root.appendingPathComponent("Valid.app")
        try FileManager.default.createDirectory(at: validApp.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        let validPlist: [String: Any] = [
            "CFBundleIdentifier": "io.github.thinkofuture.tokspeed.test",
            "CFBundleName": "Valid",
            "CFBundlePackageType": "APPL"
        ]
        try PropertyListSerialization.data(fromPropertyList: validPlist, format: .xml, options: 0)
            .write(to: validApp.appendingPathComponent("Contents/Info.plist"))
        let validBundle = try XCTUnwrap(Bundle(url: validApp))
        XCTAssertTrue(SystemTurnNotifier.canUseSystemNotifications(bundle: validBundle))

        let missingIDApp = root.appendingPathComponent("NoID.app")
        try FileManager.default.createDirectory(at: missingIDApp.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        let noIDPlist: [String: Any] = [
            "CFBundleName": "NoID",
            "CFBundlePackageType": "APPL"
        ]
        try PropertyListSerialization.data(fromPropertyList: noIDPlist, format: .xml, options: 0)
            .write(to: missingIDApp.appendingPathComponent("Contents/Info.plist"))
        let noIDBundle = try XCTUnwrap(Bundle(url: missingIDApp))
        XCTAssertFalse(SystemTurnNotifier.canUseSystemNotifications(bundle: noIDBundle))

        // Verify formatted notification content with and without speed.
        let withSpeed = SystemTurnNotifier.content(for: event)
        XCTAssertEqual(withSpeed.title, L10n.text("%@ finished", SourceMode.codex.label))
        XCTAssertEqual(
            withSpeed.body,
            L10n.text("Completed in %@ · %@ tok/s", TurnNotificationTracker.formatDuration(72), Fmt.tps(84.2))
        )

        let withoutSpeedEvent = CompletedTurnNotification(
            source: .cursor,
            durationSeconds: 65,
            speed: nil,
            model: "",
            completedAt: Date(timeIntervalSince1970: 1_760_000_065)
        )
        let withoutSpeed = SystemTurnNotifier.content(for: withoutSpeedEvent)
        XCTAssertEqual(withoutSpeed.title, L10n.text("%@ finished", SourceMode.cursor.label))
        XCTAssertEqual(
            withoutSpeed.body,
            L10n.text("Completed in %@", TurnNotificationTracker.formatDuration(65))
        )
    }

    // MARK: - 3. Tracker Core State Machine: Long Turn, Deduplication, Short Turn, Missing Speed

    func testLongTurnTriggersOnceAndDeduplicatesSameCompletion() {
        let tracker = TurnNotificationTracker()
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)
        let priorCompleted = t0.addingTimeInterval(-120)

        for offset in stride(from: 0.0, through: 60.0, by: 15.0) {
            let active = makeSnapshot(
                source: .codex,
                inFlightStart: t0,
                completedAt: priorCompleted,
                live: 74.5,
                last: 55.0,
                model: "gpt-5-codex"
            )
            let events = tracker.process(snapshots: [.codex: active], enabled: true, thresholdSeconds: 60, now: t0.addingTimeInterval(offset))
            XCTAssertTrue(events.isEmpty)
        }

        let completedAt = t0.addingTimeInterval(68)
        let done = makeSnapshot(
            source: .codex,
            inFlightStart: nil,
            completedAt: completedAt,
            live: nil,
            last: 81.2,
            model: "gpt-5-codex"
        )
        // Enters grace window at t0 + 68: waits for brief inter-call settle.
        XCTAssertTrue(tracker.process(snapshots: [.codex: done], enabled: true, thresholdSeconds: 60, now: completedAt).isEmpty)
        XCTAssertTrue(tracker.process(snapshots: [.codex: done], enabled: true, thresholdSeconds: 60, now: completedAt.addingTimeInterval(3)).isEmpty)

        // Settles after 6s grace window: emits exactly one notification.
        let fired = tracker.process(snapshots: [.codex: done], enabled: true, thresholdSeconds: 60, now: completedAt.addingTimeInterval(6))
        XCTAssertEqual(fired.count, 1)
        XCTAssertEqual(fired[0], CompletedTurnNotification(
            source: .codex,
            durationSeconds: 68,
            speed: 81.2,
            model: "gpt-5-codex",
            completedAt: completedAt
        ))

        // Repeated polls with the same completedAt never re-emit.
        XCTAssertTrue(tracker.process(snapshots: [.codex: done], enabled: true, thresholdSeconds: 60, now: completedAt.addingTimeInterval(10)).isEmpty)

        // Even if the same completedAt somehow reappears after a bogus re-activation, deduplication blocks it.
        let reseenActive = makeSnapshot(source: .codex, inFlightStart: t0, completedAt: priorCompleted, live: nil, last: nil)
        XCTAssertTrue(tracker.process(snapshots: [.codex: reseenActive], enabled: true, thresholdSeconds: 60, now: completedAt.addingTimeInterval(12)).isEmpty)
        XCTAssertTrue(tracker.process(snapshots: [.codex: done], enabled: true, thresholdSeconds: 60, now: completedAt.addingTimeInterval(13)).isEmpty)
        XCTAssertTrue(tracker.process(snapshots: [.codex: done], enabled: true, thresholdSeconds: 60, now: completedAt.addingTimeInterval(19)).isEmpty)
    }

    func testShortTurnDoesNotNotify() {
        let tracker = TurnNotificationTracker()
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)

        for offset in stride(from: 0.0, through: 40.0, by: 10.0) {
            let active = makeSnapshot(source: .claude, inFlightStart: t0, completedAt: nil, live: 95, last: nil)
            XCTAssertTrue(tracker.process(snapshots: [.claude: active], enabled: true, thresholdSeconds: 60, now: t0.addingTimeInterval(offset)).isEmpty)
        }

        let completedAt = t0.addingTimeInterval(45)
        let done = makeSnapshot(source: .claude, inFlightStart: nil, completedAt: completedAt, live: nil, last: 95)
        XCTAssertTrue(tracker.process(snapshots: [.claude: done], enabled: true, thresholdSeconds: 60, now: completedAt).isEmpty)
        XCTAssertTrue(tracker.process(snapshots: [.claude: done], enabled: true, thresholdSeconds: 60, now: completedAt.addingTimeInterval(7)).isEmpty)
    }

    func testMissingSpeedStaysNilHonestly() {
        let tracker = TurnNotificationTracker()
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)

        for offset in stride(from: 0.0, through: 60.0, by: 20.0) {
            let active = makeSnapshot(source: .cursor, inFlightStart: t0, completedAt: nil, live: nil, last: nil, model: "claude-sonnet")
            XCTAssertTrue(tracker.process(snapshots: [.cursor: active], enabled: true, thresholdSeconds: 60, now: t0.addingTimeInterval(offset)).isEmpty)
        }

        let completedAt = t0.addingTimeInterval(65)
        let done = makeSnapshot(source: .cursor, inFlightStart: nil, completedAt: completedAt, live: nil, last: nil, model: "claude-sonnet")
        XCTAssertTrue(tracker.process(snapshots: [.cursor: done], enabled: true, thresholdSeconds: 60, now: completedAt).isEmpty)
        let fired = tracker.process(snapshots: [.cursor: done], enabled: true, thresholdSeconds: 60, now: completedAt.addingTimeInterval(6))
        XCTAssertEqual(fired.count, 1)
        XCTAssertNil(fired[0].speed)
        XCTAssertEqual(fired[0].durationSeconds, 65)
        XCTAssertEqual(fired[0].model, "claude-sonnet")
    }

    // MARK: - 4. Timeout / Abort / Multi-Call Gap / Sleep False-Positive Prevention

    func testTimeoutOrAbortWithoutNewCompletionNeverNotifies() {
        let tracker = TurnNotificationTracker()
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)
        let oldCompleted = t0.addingTimeInterval(-300)

        // Case A: Reader clears inFlightStart after 900s timeout while completedAt stays at baseline.
        for offset in stride(from: 0.0, through: 900.0, by: 20.0) {
            let active = makeSnapshot(source: .claude, inFlightStart: t0, completedAt: oldCompleted, live: nil, last: 50)
            XCTAssertTrue(tracker.process(snapshots: [.claude: active], enabled: true, thresholdSeconds: 60, now: t0.addingTimeInterval(offset)).isEmpty)
        }
        let timedOut = makeSnapshot(source: .claude, inFlightStart: nil, completedAt: oldCompleted, live: nil, last: 50)
        XCTAssertTrue(tracker.process(snapshots: [.claude: timedOut], enabled: true, thresholdSeconds: 60, now: t0.addingTimeInterval(905)).isEmpty)
        XCTAssertTrue(tracker.process(snapshots: [.claude: timedOut], enabled: true, thresholdSeconds: 60, now: t0.addingTimeInterval(912)).isEmpty)

        // Case B: No completedAt at all (e.g. aborted first turn).
        let t1 = t0.addingTimeInterval(1000)
        for offset in stride(from: 0.0, through: 120.0, by: 20.0) {
            let active = makeSnapshot(source: .hermes, inFlightStart: t1, completedAt: nil, live: nil, last: nil)
            XCTAssertTrue(tracker.process(snapshots: [.hermes: active], enabled: true, thresholdSeconds: 60, now: t1.addingTimeInterval(offset)).isEmpty)
        }
        let aborted = makeSnapshot(source: .hermes, inFlightStart: nil, completedAt: nil, live: nil, last: nil)
        XCTAssertTrue(tracker.process(snapshots: [.hermes: aborted], enabled: true, thresholdSeconds: 60, now: t1.addingTimeInterval(122)).isEmpty)
        XCTAssertTrue(tracker.process(snapshots: [.hermes: aborted], enabled: true, thresholdSeconds: 60, now: t1.addingTimeInterval(130)).isEmpty)

        // Case C: Mid-turn call finished early, then second call hung until timeout (stale completedAt >30s old).
        let t2 = t0.addingTimeInterval(2000)
        let midCompleted = t2.addingTimeInterval(70)
        for offset in stride(from: 0.0, through: 140.0, by: 20.0) {
            let completedSoFar = offset >= 80 ? midCompleted : nil
            let active = makeSnapshot(source: .codex, inFlightStart: t2, completedAt: completedSoFar, live: 60, last: 60)
            XCTAssertTrue(tracker.process(snapshots: [.codex: active], enabled: true, thresholdSeconds: 60, now: t2.addingTimeInterval(offset)).isEmpty)
        }
        let hungTimeout = makeSnapshot(source: .codex, inFlightStart: nil, completedAt: midCompleted, live: nil, last: 60)
        XCTAssertTrue(tracker.process(snapshots: [.codex: hungTimeout], enabled: true, thresholdSeconds: 60, now: t2.addingTimeInterval(145)).isEmpty)
        XCTAssertTrue(tracker.process(snapshots: [.codex: hungTimeout], enabled: true, thresholdSeconds: 60, now: t2.addingTimeInterval(152)).isEmpty)
    }

    func testMultiCallToolGapPreservesTurnStartWithoutPrematureAlert() {
        let tracker = TurnNotificationTracker()
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)

        // Call 1 runs 0..25s, finishes with tool_use, then local tool runs for 3s before Call 2 (28..68s).
        XCTAssertTrue(tracker.process(snapshots: [.claude: makeSnapshot(source: .claude, inFlightStart: t0, completedAt: nil)], enabled: true, thresholdSeconds: 60, now: t0).isEmpty)
        XCTAssertTrue(tracker.process(snapshots: [.claude: makeSnapshot(source: .claude, inFlightStart: t0, completedAt: nil)], enabled: true, thresholdSeconds: 60, now: t0.addingTimeInterval(20)).isEmpty)

        // Call 1 finishes at t0 + 25s (brief inactive gap).
        let call1Done = makeSnapshot(source: .claude, inFlightStart: nil, completedAt: t0.addingTimeInterval(25), live: nil, last: 70)
        XCTAssertTrue(tracker.process(snapshots: [.claude: call1Done], enabled: true, thresholdSeconds: 60, now: t0.addingTimeInterval(25)).isEmpty)

        // Call 2 starts at t0 + 28s (within 6s grace window): must preserve original start t0!
        let call2Start = t0.addingTimeInterval(28)
        XCTAssertTrue(tracker.process(snapshots: [.claude: makeSnapshot(source: .claude, inFlightStart: call2Start, completedAt: t0.addingTimeInterval(25), live: 70, last: 70)], enabled: true, thresholdSeconds: 60, now: call2Start).isEmpty)
        XCTAssertTrue(tracker.process(snapshots: [.claude: makeSnapshot(source: .claude, inFlightStart: call2Start, completedAt: t0.addingTimeInterval(25), live: 70, last: 70)], enabled: true, thresholdSeconds: 60, now: t0.addingTimeInterval(48)).isEmpty)
        XCTAssertTrue(tracker.process(snapshots: [.claude: makeSnapshot(source: .claude, inFlightStart: call2Start, completedAt: t0.addingTimeInterval(25), live: 70, last: 70)], enabled: true, thresholdSeconds: 60, now: t0.addingTimeInterval(65)).isEmpty)

        // Call 2 finishes at t0 + 68s: total elapsed since t0 is 68s >= 60s.
        let finalAt = t0.addingTimeInterval(68)
        let call2Done = makeSnapshot(source: .claude, inFlightStart: nil, completedAt: finalAt, live: nil, last: 94)
        XCTAssertTrue(tracker.process(snapshots: [.claude: call2Done], enabled: true, thresholdSeconds: 60, now: finalAt).isEmpty)
        let fired = tracker.process(snapshots: [.claude: call2Done], enabled: true, thresholdSeconds: 60, now: finalAt.addingTimeInterval(6))
        XCTAssertEqual(fired.count, 1)
        XCTAssertEqual(fired[0].source, .claude)
        XCTAssertEqual(fired[0].durationSeconds, 68)
        XCTAssertEqual(fired[0].speed, 94)
        XCTAssertEqual(fired[0].completedAt, finalAt)
    }

    func testAbortedSecondCallWithinGracePeriodDoesNotRefireFirstCallCompletion() {
        let tracker = TurnNotificationTracker()
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)

        // Call 1 runs 0..62s
        for offset in stride(from: 0.0, through: 60.0, by: 20.0) {
            let active = makeSnapshot(source: .claude, inFlightStart: t0, completedAt: nil, live: 80, last: nil)
            XCTAssertTrue(tracker.process(snapshots: [.claude: active], enabled: true, thresholdSeconds: 60, now: t0.addingTimeInterval(offset)).isEmpty)
        }

        // t=62s: Call 1 finishes -> enters 6s grace window
        let call1CompletedAt = t0.addingTimeInterval(62)
        let call1Done = makeSnapshot(source: .claude, inFlightStart: nil, completedAt: call1CompletedAt, live: nil, last: 82)
        XCTAssertTrue(tracker.process(snapshots: [.claude: call1Done], enabled: true, thresholdSeconds: 60, now: call1CompletedAt).isEmpty)

        // t=65s: Within 6s grace window, Call 2 starts while snapshot still reports call1CompletedAt
        let call2Start = t0.addingTimeInterval(65)
        let call2Active = makeSnapshot(source: .claude, inFlightStart: call2Start, completedAt: call1CompletedAt, live: 75, last: 82)
        XCTAssertTrue(tracker.process(snapshots: [.claude: call2Active], enabled: true, thresholdSeconds: 60, now: call2Start).isEmpty)

        // t=75s: Call 2 is aborted (no new completion; completedAt remains call1CompletedAt, still within 30s freshness)
        let call2Aborted = makeSnapshot(source: .claude, inFlightStart: nil, completedAt: call1CompletedAt, live: nil, last: 82)
        XCTAssertTrue(tracker.process(snapshots: [.claude: call2Aborted], enabled: true, thresholdSeconds: 60, now: t0.addingTimeInterval(75)).isEmpty)
        XCTAssertTrue(tracker.process(snapshots: [.claude: call2Aborted], enabled: true, thresholdSeconds: 60, now: t0.addingTimeInterval(81)).isEmpty)
        XCTAssertTrue(tracker.process(snapshots: [.claude: call2Aborted], enabled: true, thresholdSeconds: 60, now: t0.addingTimeInterval(90)).isEmpty)
    }

    func testFutureCorruptCompletedAtTimestampNeverNotifies() {
        let tracker = TurnNotificationTracker()
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)

        // Short active turn (only 5s elapsed), then log reports a corrupted future completedAt (+3600s)
        let active = makeSnapshot(source: .codex, inFlightStart: t0, completedAt: nil, live: 90, last: nil)
        XCTAssertTrue(tracker.process(snapshots: [.codex: active], enabled: true, thresholdSeconds: 60, now: t0).isEmpty)

        let corruptFuture = makeSnapshot(
            source: .codex,
            inFlightStart: nil,
            completedAt: t0.addingTimeInterval(3600),
            live: nil,
            last: 90
        )
        XCTAssertTrue(tracker.process(snapshots: [.codex: corruptFuture], enabled: true, thresholdSeconds: 60, now: t0.addingTimeInterval(5)).isEmpty)
        XCTAssertTrue(tracker.process(snapshots: [.codex: corruptFuture], enabled: true, thresholdSeconds: 60, now: t0.addingTimeInterval(12)).isEmpty)

        // Also test a slightly-beyond-bound future timestamp (+45s ahead of now)
        let t1 = t0.addingTimeInterval(200)
        let active2 = makeSnapshot(source: .claude, inFlightStart: t1, completedAt: nil, live: 70, last: nil)
        XCTAssertTrue(tracker.process(snapshots: [.claude: active2], enabled: true, thresholdSeconds: 60, now: t1).isEmpty)
        let future45 = makeSnapshot(
            source: .claude,
            inFlightStart: nil,
            completedAt: t1.addingTimeInterval(80),
            live: nil,
            last: 70
        )
        XCTAssertTrue(tracker.process(snapshots: [.claude: future45], enabled: true, thresholdSeconds: 60, now: t1.addingTimeInterval(30)).isEmpty)
        XCTAssertTrue(tracker.process(snapshots: [.claude: future45], enabled: true, thresholdSeconds: 60, now: t1.addingTimeInterval(37)).isEmpty)
    }

    func testSleepGapGreaterThan30SecondsNeverNotifies() {
        let tracker = TurnNotificationTracker()
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)

        // Active before sleep.
        XCTAssertTrue(tracker.process(snapshots: [.codex: makeSnapshot(source: .codex, inFlightStart: t0, completedAt: nil)], enabled: true, thresholdSeconds: 60, now: t0).isEmpty)
        XCTAssertTrue(tracker.process(snapshots: [.codex: makeSnapshot(source: .codex, inFlightStart: t0, completedAt: nil)], enabled: true, thresholdSeconds: 60, now: t0.addingTimeInterval(20)).isEmpty)

        // Case 1: Poll jumps by 50s (>30s) and turn already completed during sleep -> no notification.
        let completedDuringSleep = makeSnapshot(source: .codex, inFlightStart: nil, completedAt: t0.addingTimeInterval(70), live: nil, last: 80)
        XCTAssertTrue(tracker.process(snapshots: [.codex: completedDuringSleep], enabled: true, thresholdSeconds: 60, now: t0.addingTimeInterval(70)).isEmpty)
        XCTAssertTrue(tracker.process(snapshots: [.codex: completedDuringSleep], enabled: true, thresholdSeconds: 60, now: t0.addingTimeInterval(77)).isEmpty)

        // Case 2: Poll jumps by 50s (>30s), pre-sleep turn still appears active for 1 tick after wake, then completes -> STILL suppressed!
        let t1 = t0.addingTimeInterval(200)
        XCTAssertTrue(tracker.process(snapshots: [.claude: makeSnapshot(source: .claude, inFlightStart: t1, completedAt: nil)], enabled: true, thresholdSeconds: 60, now: t1).isEmpty)
        XCTAssertTrue(tracker.process(snapshots: [.claude: makeSnapshot(source: .claude, inFlightStart: t1, completedAt: nil)], enabled: true, thresholdSeconds: 60, now: t1.addingTimeInterval(15)).isEmpty)
        // Jump +50s (now = t1 + 65): still showing inFlightStart = t1.
        XCTAssertTrue(tracker.process(snapshots: [.claude: makeSnapshot(source: .claude, inFlightStart: t1, completedAt: nil)], enabled: true, thresholdSeconds: 60, now: t1.addingTimeInterval(65)).isEmpty)
        // Completes 2s later at t1 + 67: must NOT count sleep time as a long turn.
        let postWakeDone = makeSnapshot(source: .claude, inFlightStart: nil, completedAt: t1.addingTimeInterval(67), live: nil, last: 77)
        XCTAssertTrue(tracker.process(snapshots: [.claude: postWakeDone], enabled: true, thresholdSeconds: 60, now: t1.addingTimeInterval(67)).isEmpty)
        XCTAssertTrue(tracker.process(snapshots: [.claude: postWakeDone], enabled: true, thresholdSeconds: 60, now: t1.addingTimeInterval(74)).isEmpty)
    }

    func testHandleSleepResetPreventsFalseAlertsAndAllowsSubsequentTurns() throws {
        let store = try makeTempStore()
        let defaults = makeDefaults()
        let collector = UsageCollector(store: store, collectors: [])
        let notifier = MockTurnNotifier(isAvailable: true, grantAuthorization: true)

        let delegate = AppDelegate(
            defaults: defaults,
            detectInstalledTools: { [.claude] },
            historyStore: store,
            usageCollector: collector,
            turnNotifier: notifier
        )
        delegate.setLongTurnNotificationEnabled(true)
        XCTAssertTrue(delegate.longTurnNotificationEnabled)

        let t0 = Date(timeIntervalSince1970: 1_760_000_000)
        delegate.applySnapshot(makeAppSnapshot(
            sources: [.claude: makeSnapshot(source: .claude, inFlightStart: t0, completedAt: nil)],
            at: t0
        ))
        delegate.applySnapshot(makeAppSnapshot(
            sources: [.claude: makeSnapshot(source: .claude, inFlightStart: t0, completedAt: nil)],
            at: t0.addingTimeInterval(20)
        ))

        // Lid closes -> handleSleep() resets tracker.
        delegate.handleSleep()

        // Wake up 100s later; even if pre-sleep turn lingers 1 tick then completes, zero alerts fire.
        delegate.applySnapshot(makeAppSnapshot(
            sources: [.claude: makeSnapshot(source: .claude, inFlightStart: t0, completedAt: nil)],
            at: t0.addingTimeInterval(120)
        ))
        let staleDone = makeSnapshot(source: .claude, inFlightStart: nil, completedAt: t0.addingTimeInterval(122), live: nil, last: 66)
        delegate.applySnapshot(makeAppSnapshot(sources: [.claude: staleDone], at: t0.addingTimeInterval(122)))
        delegate.applySnapshot(makeAppSnapshot(sources: [.claude: staleDone], at: t0.addingTimeInterval(129)))
        XCTAssertTrue(notifier.delivered.isEmpty)

        // A brand-new long turn after wake works normally.
        let t1 = t0.addingTimeInterval(200)
        for offset in stride(from: 0.0, through: 60.0, by: 20.0) {
            delegate.applySnapshot(makeAppSnapshot(
                sources: [.claude: makeSnapshot(source: .claude, inFlightStart: t1, completedAt: t0.addingTimeInterval(122))],
                at: t1.addingTimeInterval(offset)
            ))
        }
        let freshDone = makeSnapshot(source: .claude, inFlightStart: nil, completedAt: t1.addingTimeInterval(65), live: nil, last: 105)
        delegate.applySnapshot(makeAppSnapshot(sources: [.claude: freshDone], at: t1.addingTimeInterval(65)))
        delegate.applySnapshot(makeAppSnapshot(sources: [.claude: freshDone], at: t1.addingTimeInterval(71)))
        XCTAssertEqual(notifier.delivered.count, 1)
        XCTAssertEqual(notifier.delivered[0].durationSeconds, 65)
        XCTAssertEqual(notifier.delivered[0].speed, 105)
    }

    // MARK: - 5. Settings UI Authorization Grant/Deny Rollback & Threshold Persistence

    func testSettingsToggleAuthorizationGrantDenyAndThresholdPersistence() throws {
        let store = try makeTempStore()
        let defaults = makeDefaults()
        let collector = UsageCollector(store: store, collectors: [])
        let notifier = MockTurnNotifier(isAvailable: true, grantAuthorization: true)

        let delegate = AppDelegate(
            defaults: defaults,
            detectInstalledTools: { [.claude, .codex] },
            historyStore: store,
            usageCollector: collector,
            turnNotifier: notifier
        )
        let settings = delegate.prepareSettings()
        defer { settings.window?.close() }

        XCTAssertEqual(settings.generalGrid.numberOfRows, 3)
        XCTAssertEqual(settings.longTurnNotificationCheckbox.state, .off)
        XCTAssertFalse(settings.longTurnThresholdPopup.isEnabled)
        XCTAssertEqual(settings.longTurnThresholdPopup.numberOfItems, 4)
        XCTAssertEqual(settings.longTurnThresholdPopup.selectedItem?.representedObject as? Int, 60)

        // 1) User enables checkbox, system grants authorization -> persists true & enables threshold dropdown.
        settings.longTurnNotificationCheckbox.state = .on
        send(settings.longTurnNotificationCheckbox)
        XCTAssertEqual(notifier.authRequestCount, 1)
        XCTAssertTrue(delegate.longTurnNotificationEnabled)
        XCTAssertTrue(defaults.bool(forKey: "longTurnNotificationEnabled"))
        XCTAssertEqual(settings.longTurnNotificationCheckbox.state, .on)
        XCTAssertTrue(settings.longTurnThresholdPopup.isEnabled)

        // 2) Change threshold dropdown through all supported values (30 / 60 / 120 / 300s) and verify persistence.
        for (index, expectedSeconds) in [30, 60, 120, 300].enumerated() {
            settings.longTurnThresholdPopup.selectItem(at: index)
            send(settings.longTurnThresholdPopup)
            XCTAssertEqual(delegate.longTurnNotificationThresholdSeconds, expectedSeconds)
            XCTAssertEqual(defaults.integer(forKey: "longTurnNotificationThresholdSeconds"), expectedSeconds)
        }

        // Select 30s and verify a 35s turn triggers delivery end-to-end.
        settings.longTurnThresholdPopup.selectItem(at: 0)
        send(settings.longTurnThresholdPopup)
        XCTAssertEqual(delegate.longTurnNotificationThresholdSeconds, 30)

        let t0 = Date(timeIntervalSince1970: 1_760_100_000)
        delegate.applySnapshot(makeAppSnapshot(sources: [.codex: makeSnapshot(source: .codex, inFlightStart: t0, completedAt: nil)], at: t0))
        delegate.applySnapshot(makeAppSnapshot(sources: [.codex: makeSnapshot(source: .codex, inFlightStart: t0, completedAt: nil)], at: t0.addingTimeInterval(20)))
        let done35 = makeSnapshot(source: .codex, inFlightStart: nil, completedAt: t0.addingTimeInterval(35), live: nil, last: 76)
        delegate.applySnapshot(makeAppSnapshot(sources: [.codex: done35], at: t0.addingTimeInterval(35)))
        delegate.applySnapshot(makeAppSnapshot(sources: [.codex: done35], at: t0.addingTimeInterval(41)))
        XCTAssertEqual(notifier.delivered.count, 1)
        XCTAssertEqual(notifier.delivered[0].durationSeconds, 35)

        // 3) Restored AppDelegate preserves preferences without re-requesting authorization on startup.
        let restoredNotifier = MockTurnNotifier(isAvailable: true, grantAuthorization: true)
        let restored = AppDelegate(
            defaults: defaults,
            detectInstalledTools: { [.claude, .codex] },
            historyStore: store,
            usageCollector: collector,
            turnNotifier: restoredNotifier
        )
        XCTAssertTrue(restored.longTurnNotificationEnabled)
        XCTAssertEqual(restored.longTurnNotificationThresholdSeconds, 30)
        XCTAssertEqual(restoredNotifier.authRequestCount, 0)

        // 4) User disables checkbox -> persists false, disables threshold dropdown, no extra auth request.
        settings.longTurnNotificationCheckbox.state = .off
        send(settings.longTurnNotificationCheckbox)
        XCTAssertEqual(notifier.authRequestCount, 1)
        XCTAssertFalse(delegate.longTurnNotificationEnabled)
        XCTAssertFalse(defaults.bool(forKey: "longTurnNotificationEnabled"))
        XCTAssertEqual(settings.longTurnNotificationCheckbox.state, .off)
        XCTAssertFalse(settings.longTurnThresholdPopup.isEnabled)

        // 5) User enables checkbox, system DENIES authorization -> automatically rolls back to false & updates UI.
        notifier.grantAuthorization = false
        settings.longTurnNotificationCheckbox.state = .on
        send(settings.longTurnNotificationCheckbox)
        XCTAssertEqual(notifier.authRequestCount, 2)
        XCTAssertFalse(delegate.longTurnNotificationEnabled)
        XCTAssertFalse(defaults.bool(forKey: "longTurnNotificationEnabled"))
        XCTAssertEqual(settings.longTurnNotificationCheckbox.state, .off)
        XCTAssertFalse(settings.longTurnThresholdPopup.isEnabled)

        // 6) Async authorization race: user toggles ON then OFF before prompt resolves true -> stays false.
        notifier.deferAuthorization = true
        settings.longTurnNotificationCheckbox.state = .on
        send(settings.longTurnNotificationCheckbox)
        XCTAssertEqual(notifier.authRequestCount, 3)
        settings.longTurnNotificationCheckbox.state = .off
        send(settings.longTurnNotificationCheckbox)
        notifier.finishNextAuthorization(granted: true)
        XCTAssertFalse(delegate.longTurnNotificationEnabled)
        XCTAssertEqual(settings.longTurnNotificationCheckbox.state, .off)
        XCTAssertFalse(settings.longTurnThresholdPopup.isEnabled)
    }

    func testUnavailableNotifierDisablesSettingsControlsWithTooltip() throws {
        let store = try makeTempStore()
        let defaults = makeDefaults()
        let collector = UsageCollector(store: store, collectors: [])
        let notifier = MockTurnNotifier(isAvailable: false, grantAuthorization: true)

        let delegate = AppDelegate(
            defaults: defaults,
            detectInstalledTools: { [.claude] },
            historyStore: store,
            usageCollector: collector,
            turnNotifier: notifier
        )
        let settings = delegate.prepareSettings()
        defer { settings.window?.close() }

        XCTAssertFalse(settings.longTurnNotificationCheckbox.isEnabled)
        XCTAssertFalse(settings.longTurnThresholdPopup.isEnabled)
        XCTAssertEqual(settings.longTurnNotificationCheckbox.toolTip, L10n.text("Install TokSpeed.app to enable notifications."))
        XCTAssertEqual(settings.longTurnThresholdPopup.toolTip, L10n.text("Install TokSpeed.app to enable notifications."))

        delegate.setLongTurnNotificationEnabled(true)
        XCTAssertEqual(notifier.authRequestCount, 0)
        XCTAssertFalse(delegate.longTurnNotificationEnabled)
    }

    // MARK: - 6. Duration Formatting & 8-Language Localization Completeness

    func testDurationFormattingAndLocalizationKeys() {
        XCTAssertEqual(TurnNotificationTracker.formatDuration(0), L10n.text("%ds", 0))
        XCTAssertEqual(TurnNotificationTracker.formatDuration(30), L10n.text("%ds", 30))
        XCTAssertEqual(TurnNotificationTracker.formatDuration(60), L10n.text("%dm", 1))
        XCTAssertEqual(TurnNotificationTracker.formatDuration(72), L10n.text("%dm %ds", 1, 12))
        XCTAssertEqual(TurnNotificationTracker.formatDuration(300), L10n.text("%dm", 5))
        XCTAssertEqual(TurnNotificationTracker.formatDuration(3600), L10n.text("%dh", 1))
        XCTAssertEqual(TurnNotificationTracker.formatDuration(3720), L10n.text("%dh %dm", 1, 2))
        XCTAssertEqual(TurnNotificationTracker.formatDuration(.nan), L10n.text("%ds", 0))
        XCTAssertEqual(TurnNotificationTracker.normalizedThresholdSeconds(999), 60)
        XCTAssertEqual(TurnNotificationTracker.normalizedThresholdSeconds(120), 120)

        let expectedKeys = [
            "Notify when long turns finish",
            "Long-turn notification threshold",
            "Notify after a turn runs at least this long.",
            "Install TokSpeed.app to enable notifications.",
            "%@ finished",
            "Completed in %@ · %@ tok/s",
            "Completed in %@",
            "%ds",
            "%dm",
            "%dm %ds",
            "%dh",
            "%dh %dm"
        ]
        for language in L10n.languages {
            let table = L10n.table(language)
            for key in expectedKeys {
                XCTAssertNotNil(table[key], "Missing key '\(key)' in \(language)")
                XCTAssertFalse(table[key]?.isEmpty ?? true, "Empty value for '\(key)' in \(language)")
            }
        }
    }
}
