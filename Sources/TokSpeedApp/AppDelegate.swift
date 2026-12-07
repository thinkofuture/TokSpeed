import AppKit

struct AppSnapshot {
    var installedSources: Set<SourceMode>
    var snapshots: [SourceMode: SourceSnapshot]
    var cursorHookStatus: CursorHookInstaller.HookStatus
    var hermesPluginStatus: HermesPluginInstaller.PluginStatus
    var capturedAt: Date

    static func empty(installedSources: Set<SourceMode> = []) -> AppSnapshot {
        AppSnapshot(
            installedSources: installedSources,
            snapshots: [:],
            cursorHookStatus: .notInstalled,
            hermesPluginStatus: .notInstalled,
            capturedAt: .distantPast
        )
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    struct ActiveStatusEntry: Equatable {
        let source: SourceMode
        let speed: Double?
        let elapsed: Double
        let activeSessions: Int
        let liveConcurrency: Int
        let isAggregated: Bool

        init(source: SourceMode,
             speed: Double?,
             elapsed: Double,
             activeSessions: Int = 1,
             liveConcurrency: Int = 1,
             isAggregated: Bool = false) {
            self.source = source
            self.speed = speed
            self.elapsed = elapsed
            self.activeSessions = max(1, activeSessions)
            self.liveConcurrency = max(1, liveConcurrency)
            self.isAggregated = isAggregated
        }
    }

    private struct StatusRenderKey: Equatable {
        let source: SourceMode
        let active: Bool
        let showsSpinner: Bool
        let display: StatusDisplay
        let title: String
        let toolTip: String
    }

    private let defaults: UserDefaults
    private let detectInstalledTools: () -> Set<SourceMode>
    private let pollQueue = DispatchQueue(label: "io.github.thinkofuture.tokspeed.poll", qos: .utility)

    // Readers and poll timestamps are mutated exclusively on `pollQueue`.
    private let readers: [SourceMode: any SpeedSourceReader] = SourceRegistry.makeReaders()
    private var lastInstalledScan = Date.distantPast
    private var lastSlowPoll = Date.distantPast
    private var lastMediumPoll = Date.distantPast
    private var cachedInstalledSources: Set<SourceMode>
    private var cachedCursorHookStatus: CursorHookInstaller.HookStatus = .notInstalled
    private var cachedHermesPluginStatus: HermesPluginInstaller.PluginStatus = .notInstalled

    // Main-thread state.
    private(set) var latestSnapshot: AppSnapshot
    private var installedSources: Set<SourceMode>
    private var timer: Timer?
    private var statusSpinnerTimer: Timer?
    private var statusSpinnerFrame = 0
    private var statusSpinnerSource: SourceMode?
    private var statusItem: NSStatusItem!
    private var sleepObservers: [NSObjectProtocol] = []
    private var isPolling = false
    private var pendingForceScan = false
    private var isSleeping = false
    private var isMenuOpen = false
    private var isReordering = false
    private var lastStatusKey: StatusRenderKey?
    private var lastStatusSymbol: String?
    var selftest = false
    var currentSymbol = "-"
    private weak var speedPanel: SpeedPanelView?
    private weak var panelMenuItem: NSMenuItem?
    private weak var activeMenu: NSMenu?
    private weak var footerMenuItem: NSMenuItem?
    private weak var footerView: PanelFooterView?
    private var settingsController: SettingsWindowController?
    private var historyController: HistoryWindowController?
    private var diagnosticsController: DiagnosticsWindowController?
    private let historyStore: HistoryStore
    private let usageCollector: UsageCollector
    private let turnNotifier: any NotificationDelivering
    private let turnNotificationTracker: TurnNotificationTracker
    private var notificationAuthRequestGeneration = 0
    private var persistedSampleKeys: Set<String>
    private var launchAtLoginOverride: Bool?
    private var sessionDisplayModes: [SourceMode: SessionListDisplayMode] = [:]
    private(set) var todayUsageTotal: TodayUsageTotal?
    private var lastTodayUsageRefresh = Date.distantPast
    private var isRefreshingTodayUsage = false

    var settingsState: SettingsState {
        let version = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
            .map { L10n.text("Version %@", $0) } ?? ""
        return SettingsState(
            sources: installedToolOrder,
            visibleSources: toolOrder,
            hiddenSources: hiddenSources,
            source: effectiveMode,
            display: display,
            layout: panelLayout,
            aggregationMode: speedAggregationMode,
            launchAtLogin: launchAtLoginOverride ?? LaunchAtLogin.isEnabled,
            launchAtLoginAvailable: LaunchAtLogin.isAvailable,
            cursorInstalled: installedSources.contains(.cursor),
            cursorHookStatus: latestSnapshot.cursorHookStatus,
            hermesInstalled: installedSources.contains(.hermes),
            hermesPluginStatus: latestSnapshot.hermesPluginStatus,
            versionText: version,
            showIdleTodayTokens: showIdleTodayTokens,
            showConcurrentActiveCount: showConcurrentActiveCount,
            longTurnNotificationEnabled: longTurnNotificationEnabled && turnNotifier.isAvailable,
            longTurnNotificationThresholdSeconds: longTurnNotificationThresholdSeconds,
            longTurnNotificationAvailable: turnNotifier.isAvailable
        )
    }

    init(defaults: UserDefaults = .standard,
         detectInstalledTools: (() -> Set<SourceMode>)? = nil,
         historyStore: HistoryStore? = nil,
         usageCollector: UsageCollector? = nil,
         turnNotifier: any NotificationDelivering = SystemTurnNotifier(),
         turnNotificationTracker: TurnNotificationTracker = TurnNotificationTracker()) {
        self.defaults = defaults
        self.detectInstalledTools = detectInstalledTools ?? { InstalledTools.detect() }
        let initialInstalled = detectInstalledTools?() ?? []
        self.cachedInstalledSources = initialInstalled
        self.installedSources = initialInstalled
        self.latestSnapshot = .empty(installedSources: initialInstalled)
        let store = historyStore ?? HistoryStore()
        self.historyStore = store
        let collector = usageCollector ?? UsageCollector(store: store)
        self.usageCollector = collector
        self.turnNotifier = turnNotifier
        self.turnNotificationTracker = turnNotificationTracker
        self.persistedSampleKeys = []
        super.init()
        collector.onChange = { [weak self] in
            guard let self else { return }
            self.refreshTodayUsage(force: true)
            if let controller = self.historyController, controller.window?.isVisible == true {
                controller.reload()
            }
        }
    }

    deinit {
        timer?.invalidate()
        statusSpinnerTimer?.invalidate()
        let center = NSWorkspace.shared.notificationCenter
        for observer in sleepObservers { center.removeObserver(observer) }
    }

    var mode: SourceMode {
        get { SourceMode(rawValue: defaults.string(forKey: "sourceMode") ?? "auto") ?? .auto }
        set { defaults.set(newValue.rawValue, forKey: "sourceMode") }
    }

    var display: StatusDisplay {
        get { StatusDisplay(rawValue: defaults.string(forKey: "statusDisplay") ?? "") ?? .speedAndUnit }
        set { defaults.set(newValue.rawValue, forKey: "statusDisplay") }
    }

    var panelLayout: PanelLayout {
        get { PanelLayout(rawValue: defaults.string(forKey: "panelLayout") ?? "") ?? .chart }
        set { defaults.set(newValue.rawValue, forKey: "panelLayout") }
    }

    var speedAggregationMode: SpeedAggregationMode {
        get { SpeedAggregationMode(rawValue: defaults.string(forKey: "speedAggregationMode") ?? "") ?? .aggregate }
        set { defaults.set(newValue.rawValue, forKey: "speedAggregationMode") }
    }

    var showIdleTodayTokens: Bool {
        get { defaults.bool(forKey: "showIdleTodayTokens") }
        set { defaults.set(newValue, forKey: "showIdleTodayTokens") }
    }

    var showConcurrentActiveCount: Bool {
        get { defaults.bool(forKey: "showConcurrentActiveCount") }
        set { defaults.set(newValue, forKey: "showConcurrentActiveCount") }
    }

    var longTurnNotificationEnabled: Bool {
        get { defaults.bool(forKey: "longTurnNotificationEnabled") }
        set { defaults.set(newValue, forKey: "longTurnNotificationEnabled") }
    }

    var longTurnNotificationThresholdSeconds: Int {
        get {
            TurnNotificationTracker.normalizedThresholdSeconds(
                defaults.integer(forKey: "longTurnNotificationThresholdSeconds")
            )
        }
        set {
            defaults.set(
                TurnNotificationTracker.normalizedThresholdSeconds(newValue),
                forKey: "longTurnNotificationThresholdSeconds"
            )
        }
    }

    var hiddenSources: Set<SourceMode> {
        get {
            let saved = defaults.stringArray(forKey: "hiddenSources") ?? []
            return Set(saved.compactMap(SourceMode.init(rawValue:)).filter { $0 != .auto })
        }
        set {
            defaults.set(newValue.map(\.rawValue).sorted(), forKey: "hiddenSources")
        }
    }

    var savedToolOrder: [SourceMode] {
        ToolOrder.normalized(defaults.stringArray(forKey: "toolOrder") ?? [])
    }

    var installedToolOrder: [SourceMode] {
        savedToolOrder.filter { installedSources.contains($0) }
    }

    var toolOrder: [SourceMode] {
        savedToolOrder.filter { installedSources.contains($0) && !hiddenSources.contains($0) }
    }

    var effectiveMode: SourceMode {
        toolOrder.contains(mode) ? mode : .auto
    }

    static func preferredSource(mode: SourceMode, activity: [(source: SourceMode, active: Bool, date: Date)]) -> SourceMode {
        guard mode == .auto else { return mode }
        let active = activity.filter(\.active)
        return (active.isEmpty ? activity : active).max { $0.date < $1.date }?.source ?? .auto
    }

    var activeSource: SourceMode {
        let visible = Set(toolOrder)
        let activity: [(source: SourceMode, active: Bool, date: Date)] = ToolOrder.popular.filter { visible.contains($0) }.map { source in
            if let snap = latestSnapshot.snapshots[source] {
                return (source, snap.inFlightStart != nil, snap.activityDate)
            }
            return (source, false, .distantPast)
        }
        return Self.preferredSource(mode: effectiveMode, activity: activity)
    }

    var activeSources: [SourceMode] {
        toolOrder.filter { latestSnapshot.snapshots[$0]?.inFlightStart != nil }
    }

    private func otherActiveEntries(excluding primary: SourceMode, now: Date) -> [ActiveStatusEntry] {
        let mode = speedAggregationMode
        return toolOrder.compactMap { source in
            guard source != primary,
                  let snap = latestSnapshot.snapshots[source],
                  let start = snap.inFlightStart else { return nil }
            let resolved = snap.resolvedSummary(mode: mode, now: now)
            return ActiveStatusEntry(
                source: source,
                speed: resolved.current,
                elapsed: max(0, now.timeIntervalSince(start)),
                activeSessions: resolved.activeSessionCount,
                liveConcurrency: resolved.liveConcurrency,
                isAggregated: resolved.isAggregated
            )
        }
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        NSApp.setActivationPolicy(.accessory)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.imagePosition = .imageLeading
            button.imageHugsTitle = false
        }
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        registerPowerObservers()
        startTimer()
        scheduleRefresh(forceScan: true)
        refreshTodayUsage(force: true)

        if selftest {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { self.report() }
        }
    }

    func applicationWillTerminate(_ note: Notification) {
        timer?.invalidate()
        timer = nil
        stopStatusSpinner()
        historyStore.close()
    }

    private func registerPowerObservers() {
        let center = NSWorkspace.shared.notificationCenter
        let sleepNames: [Notification.Name] = [
            NSWorkspace.willSleepNotification,
            NSWorkspace.screensDidSleepNotification
        ]
        for name in sleepNames {
            sleepObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.handleSleep()
            })
        }
        let wakeNames: [Notification.Name] = [
            NSWorkspace.didWakeNotification,
            NSWorkspace.screensDidWakeNotification
        ]
        for name in wakeNames {
            sleepObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.handleWake()
            })
        }
    }

    private func startTimer() {
        timer?.invalidate()
        let scheduled = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
        scheduled.tolerance = 0.25
        RunLoop.main.add(scheduled, forMode: .common)
        timer = scheduled
    }

    func handleSleep() {
        isSleeping = true
        timer?.invalidate()
        timer = nil
        stopStatusSpinner()
        turnNotificationTracker.reset()
    }

    func handleWake() {
        isSleeping = false
        startTimer()
        scheduleRefresh(forceScan: true)
        refreshTodayUsage(force: true)
        updateTitle()
    }

    private func startStatusSpinner(for source: SourceMode) {
        statusSpinnerSource = source
        guard !isSleeping else { return }
        if statusSpinnerTimer != nil { return }
        let scheduled = Timer.scheduledTimer(withTimeInterval: 0.075, repeats: true) { [weak self] _ in
            self?.advanceStatusSpinner()
        }
        scheduled.tolerance = 0.015
        RunLoop.main.add(scheduled, forMode: .common)
        statusSpinnerTimer = scheduled
    }

    private func stopStatusSpinner() {
        statusSpinnerTimer?.invalidate()
        statusSpinnerTimer = nil
        statusSpinnerSource = nil
        statusSpinnerFrame = 0
    }

    private func advanceStatusSpinner() {
        guard !isSleeping,
              let source = statusSpinnerSource,
              let button = statusItem?.button else {
            stopStatusSpinner()
            return
        }
        statusSpinnerFrame = (statusSpinnerFrame + 1) % ProviderLogo.statusSpinnerFrameCount
        button.image = ProviderLogo.statusImageWithSpinner(for: source, frame: statusSpinnerFrame)
        button.image?.isTemplate = true
    }

    private func tick() {
        guard !isSleeping else { return }
        scheduleRefresh(forceScan: false)
        refreshTodayUsage(force: false)
        // Update elapsed seconds smoothly even while waiting for a poll cycle.
        updateTitle()
    }

    func refreshTodayUsage(force: Bool = false, now: Date = Date(), completion: ((TodayUsageTotal) -> Void)? = nil) {
        if !force {
            guard !isRefreshingTodayUsage, now.timeIntervalSince(lastTodayUsageRefresh) >= 15 else { return }
        }
        isRefreshingTodayUsage = true
        historyStore.readAsync(deliverOn: .main, { store in
            store.todayUsageTotal(now: now)
        }, completion: { [weak self] total in
            guard let self else { return }
            self.isRefreshingTodayUsage = false
            self.lastTodayUsageRefresh = Date()
            let changed = self.todayUsageTotal != total
            self.todayUsageTotal = total
            if changed {
                self.updateTitle()
                self.updateFooterView()
            }
            completion?(total)
        })
    }

    private func updateFooterView() {
        guard let footerView else { return }
        footerView.update(layout: panelLayout, todayUsage: todayUsageTotal)
        if let footerMenuItem, let menu = footerMenuItem.menu {
            menu.itemChanged(footerMenuItem)
        }
    }

    func scheduleRefresh(forceScan: Bool = false) {
        if isPolling {
            if forceScan { pendingForceScan = true }
            return
        }
        isPolling = true
        let shouldForce = forceScan || pendingForceScan
        pendingForceScan = false
        pollQueue.async { [weak self] in
            guard let self else { return }
            let snapshot = self.collectSnapshot(forceScan: shouldForce, now: Date())
            // Usage scans run on their own queue and keep going while the
            // history window is closed; they never block the one-second panel.
            self.usageCollector.schedule(now: Date())
            DispatchQueue.main.async {
                self.isPolling = false
                self.applySnapshot(snapshot)
                if self.pendingForceScan && !self.isSleeping {
                    self.scheduleRefresh(forceScan: true)
                }
            }
        }
    }

    private func collectSnapshot(forceScan: Bool, now: Date) -> AppSnapshot {
        if forceScan || now.timeIntervalSince(lastInstalledScan) >= 30 {
            lastInstalledScan = now
            cachedInstalledSources = detectInstalledTools()
        }
        let installed = cachedInstalledSources
        let slowDue = forceScan || now.timeIntervalSince(lastSlowPoll) >= 5
        let mediumDue = forceScan || now.timeIntervalSince(lastMediumPoll) >= 2
        if slowDue { lastSlowPoll = now }
        if mediumDue { lastMediumPoll = now }

        var snapshots: [SourceMode: SourceSnapshot] = [:]
        for descriptor in SourceRegistry.orderedDescriptors where installed.contains(descriptor.source) {
            let source = descriptor.source
            guard let reader = readers[source] else { continue }
            switch descriptor.pollCadence {
            case .fast1s:
                reader.poll(forceScan: forceScan, now: now)
            case .medium2s:
                if mediumDue { reader.poll(forceScan: forceScan, now: now) }
            case .slow5sOrActive:
                if slowDue || (mediumDue && reader.snapshot(now: now).inFlightStart != nil) {
                    reader.poll(forceScan: forceScan, now: now)
                }
            }
            snapshots[source] = reader.snapshot(now: now)
        }

        // Persist completed calls once per poll, independent of UI snapshots.
        // The in-memory key set avoids rewriting old samples on every tick.
        let candidates = ToolOrder.popular.compactMap { readers[$0] }
            .flatMap { $0.completedSpeedSamples(now: now) }
            .filter { $0.isValid && !persistedSampleKeys.contains($0.source.rawValue + ":" + $0.sampleID) }
        if !candidates.isEmpty {
            let result = historyStore.saveSpeedSamplesCommit(candidates)
            if result.committed {
                persistedSampleKeys.formUnion(candidates.map { $0.source.rawValue + ":" + $0.sampleID })
            }
        }

        if slowDue {
            cachedCursorHookStatus = CursorHookInstaller.status()
            cachedHermesPluginStatus = HermesPluginInstaller.status()
        }

        return AppSnapshot(
            installedSources: installed,
            snapshots: snapshots,
            cursorHookStatus: cachedCursorHookStatus,
            hermesPluginStatus: cachedHermesPluginStatus,
            capturedAt: now
        )
    }

    func applySnapshot(_ snapshot: AppSnapshot) {
        let oldVisible = toolOrder
        latestSnapshot = snapshot
        installedSources = snapshot.installedSources
        if isMenuOpen && !isReordering && oldVisible != toolOrder, let menu = activeMenu ?? statusItem?.menu {
            syncOpenMenuForVisibleToolsChange(in: menu)
        }
        updateTitle(now: Date())
        if isMenuOpen && !isReordering {
            updateSpeedPanel()
        }
        settingsController?.update(settingsState)
        if let diagnostics = diagnosticsController, diagnostics.window?.isVisible == true {
            diagnostics.updateLivePayload(buildDiagnosticsLivePayload())
        }
        let notificationsEnabled = longTurnNotificationEnabled && turnNotifier.isAvailable
        let observationNow = snapshot.capturedAt > .distantPast ? snapshot.capturedAt : Date()
        let completedTurns = turnNotificationTracker.process(
            snapshots: snapshot.snapshots,
            enabled: notificationsEnabled,
            thresholdSeconds: longTurnNotificationThresholdSeconds,
            now: observationNow
        )
        for event in completedTurns {
            turnNotifier.deliver(event)
        }
    }

    private func report() {
        let button = statusItem.button
        let snaps = latestSnapshot.snapshots
        print("selftest: visible=\(statusItem.isVisible)")
        print("selftest: title=\(button?.title ?? "<nil>") icon=\(currentSymbol)")
        print("selftest: source=\(activeSource.label)")
        for source in ToolOrder.popular {
            let snap = snaps[source]
            let count = snap?.diagnostic.sampleCount ?? 0
            let last = snap?.summary.last.map { Fmt.tps($0) } ?? "-"
            let live = snap?.liveSpeed.map { Fmt.tps($0) } ?? "-"
            print("selftest: \(source.rawValue)=\(count) last=\(last) live=\(live) active=\(snap?.inFlightStart != nil)")
        }
        if let menu = statusItem.menu {
            menuWillOpen(menu)
            for source in ToolOrder.popular {
                let summary = speedPanel?.cards.first { $0.source == source }?.summary
                print("selftest: menu \(summary.map { "\($0.name) · \($0.caption()) · \($0.value) tok/s" } ?? "missing")")
            }
            menuDidClose(menu)
        }
        NSApp.terminate(nil)
    }

    private var generating: Bool {
        guard activeSource != .auto else { return false }
        return latestSnapshot.snapshots[activeSource]?.inFlightStart != nil
    }

    private func resolvedPrimarySummary(now: Date = Date()) -> SpeedSummary? {
        guard activeSource != .auto,
              let snap = latestSnapshot.snapshots[activeSource] else { return nil }
        return snap.resolvedSummary(mode: speedAggregationMode, now: now)
    }

    private func liveSpeed(now: Date = Date()) -> Double? {
        resolvedPrimarySummary(now: now)?.current
    }

    private func turnElapsed(now: Date = Date()) -> Double? {
        guard activeSource != .auto,
              let start = latestSnapshot.snapshots[activeSource]?.inFlightStart else { return nil }
        return now.timeIntervalSince(start)
    }

    private static func activeTooltipLine(
        source: SourceMode,
        speed: Double?,
        elapsed: Double,
        activeSessions: Int = 1,
        liveConcurrency: Int = 1,
        isAggregated: Bool = false
    ) -> String {
        if let valid = StatusDisplay.validSpeed(speed) {
            if isAggregated && activeSessions >= 2 {
                return L10n.text("%@: %@ tok/s combined (%d active sessions · %d s elapsed)",
                    source.label, Fmt.tps(valid), activeSessions, Int(elapsed))
            }
            if isAggregated && liveConcurrency >= 2 {
                return L10n.text("%@: %@ tok/s combined (×%d · %d s elapsed)",
                    source.label, Fmt.tps(valid), liveConcurrency, Int(elapsed))
            }
            if SourceRegistry.descriptor(for: source)?.usesRecordedLiveCaption == true {
                return L10n.text("%@: latest recorded model call, %@ tok/s", source.label, Fmt.tps(valid))
            }
            return L10n.text("%@: %@ tok/s this turn (%d s elapsed)", source.label, Fmt.tps(valid), Int(elapsed))
        } else {
            return L10n.text("%@ is generating (%d s elapsed)", source.label, Int(elapsed))
        }
    }

    func updateTitle(now: Date = Date()) {
        let primary = activeSource
        let resolved = resolvedPrimarySummary(now: now)
        renderStatus(
            source: primary,
            active: generating,
            speed: resolved?.current,
            elapsed: max(0, turnElapsed(now: now) ?? 0),
            otherActive: otherActiveEntries(excluding: primary, now: now),
            activeSessions: resolved?.activeSessionCount ?? 1,
            liveConcurrency: resolved?.liveConcurrency ?? 1,
            isAggregated: resolved?.isAggregated ?? false
        )
    }

    func renderStatus(source: SourceMode,
                      active: Bool,
                      speed: Double?,
                      elapsed: Double,
                      otherActive: [ActiveStatusEntry] = [],
                      activeSessions: Int = 1,
                      liveConcurrency: Int = 1,
                      isAggregated: Bool = false) {
        guard let button = statusItem?.button else { return }
        let baseTitle = display.title(active: active, speed: speed, elapsed: elapsed)
        let showsSpinner = display.showsActivitySpinner(active: active, speed: speed)
        let titleText: String
        if !active {
            if showIdleTodayTokens, display != .iconOnly, let usage = todayUsageTotal, usage.total > 0 {
                titleText = Fmt.compact(usage.total)
            } else {
                titleText = ""
            }
        } else if showConcurrentActiveCount, display != .iconOnly, !otherActive.isEmpty {
            titleText = baseTitle.isEmpty ? "+\(otherActive.count)" : "\(baseTitle) +\(otherActive.count)"
        } else {
            titleText = baseTitle
        }

        let toolTipText: String
        if source == .auto {
            var lines = [installedSources.isEmpty
                ? L10n.text("No tools installed")
                : L10n.text("All tools hidden")]
            if let usage = todayUsageTotal, usage.total > 0 {
                lines.append(L10n.text("Today’s tokens: %@", Fmt.int(usage.total)))
            }
            toolTipText = lines.joined(separator: "\n")
        } else if !active {
            var lines = [L10n.text("%@ is idle. Open the menu for speed history.", source.label)]
            for entry in otherActive {
                lines.append(Self.activeTooltipLine(
                    source: entry.source,
                    speed: entry.speed,
                    elapsed: entry.elapsed,
                    activeSessions: entry.activeSessions,
                    liveConcurrency: entry.liveConcurrency,
                    isAggregated: entry.isAggregated
                ))
            }
            if let usage = todayUsageTotal, usage.total > 0 {
                lines.append(L10n.text("Today’s tokens: %@", Fmt.int(usage.total)))
            }
            toolTipText = lines.joined(separator: "\n")
        } else {
            var lines = [Self.activeTooltipLine(
                source: source,
                speed: speed,
                elapsed: elapsed,
                activeSessions: activeSessions,
                liveConcurrency: liveConcurrency,
                isAggregated: isAggregated
            )]
            for entry in otherActive {
                lines.append(Self.activeTooltipLine(
                    source: entry.source,
                    speed: entry.speed,
                    elapsed: entry.elapsed,
                    activeSessions: entry.activeSessions,
                    liveConcurrency: entry.liveConcurrency,
                    isAggregated: entry.isAggregated
                ))
            }
            toolTipText = lines.joined(separator: "\n")
        }

        let key = StatusRenderKey(
            source: source,
            active: active,
            showsSpinner: showsSpinner,
            display: display,
            title: titleText,
            toolTip: toolTipText
        )
        if key == lastStatusKey {
            if showsSpinner && !isSleeping && statusSpinnerTimer == nil {
                startStatusSpinner(for: source)
            }
            return
        }
        if titleText != lastStatusKey?.title {
            button.attributedTitle = Fmt.statusTitle(titleText)
        }
        if toolTipText != lastStatusKey?.toolTip {
            button.toolTip = toolTipText
            button.setAccessibilityLabel(toolTipText)
        }
        lastStatusKey = key

        let useAppLogo = display.usesAppLogo(active: active)
        let appLogo = useAppLogo ? ProviderLogo.appLogo() : nil
        if useAppLogo {
            currentSymbol = appLogo != nil ? "logo-tokspeed" : "bolt.fill"
        } else if showsSpinner {
            currentSymbol = "spinner-\(source.rawValue)"
        } else {
            currentSymbol = "logo-\(source.rawValue)"
        }

        if currentSymbol != lastStatusSymbol {
            lastStatusSymbol = currentSymbol
            if useAppLogo {
                stopStatusSpinner()
                button.image = appLogo ?? NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: "TokSpeed")
            } else if showsSpinner {
                button.image = ProviderLogo.statusImageWithSpinner(for: source, frame: statusSpinnerFrame)
                startStatusSpinner(for: source)
            } else {
                stopStatusSpinner()
                button.image = ProviderLogo.image(source) ?? NSImage(systemSymbolName: source.symbol, accessibilityDescription: source.label)
            }
            button.image?.isTemplate = true
            button.imagePosition = .imageLeading
            button.imageHugsTitle = false
        } else if showsSpinner {
            startStatusSpinner(for: source)
        } else {
            stopStatusSpinner()
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        isMenuOpen = true
        activeMenu = menu
        rebuildMenu(menu)
        scheduleRefresh()
        refreshTodayUsage(force: true)
    }

    func menuDidClose(_ menu: NSMenu) {
        isMenuOpen = false
        if activeMenu === menu {
            activeMenu = nil
        }
        speedPanel?.clearHover()
    }

    private func makeSpeedPanel(for menu: NSMenu, item: NSMenuItem) -> SpeedPanelView {
        let panel = SpeedPanelView(sources: toolOrder, layout: panelLayout)
        panel.sessionDisplayModes = sessionDisplayModes
        panel.onSessionDisplayModeChange = { [weak self] source, mode in
            self?.sessionDisplayModes[source] = mode
        }
        panel.onHeightChange = { [weak menu, weak item] in
            guard let menu, let item else { return }
            menu.itemChanged(item)
        }
        return panel
    }

    private func syncOpenMenuForVisibleToolsChange(in menu: NSMenu) {
        let hasEmptyNotice = menu.items.contains {
            $0.title == L10n.text("No tools installed") || $0.title == L10n.text("All tools hidden")
        }
        if !toolOrder.isEmpty,
           !hasEmptyNotice,
           let pItem = panelMenuItem,
           menu.items.contains(pItem) {
            let panel = makeSpeedPanel(for: menu, item: pItem)
            pItem.view = panel
            speedPanel = panel
            configureReordering(in: menu)
            renderPanel(panel)
            menu.itemChanged(pItem)
            return
        }
        rebuildMenu(menu)
    }

    func rebuildMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        let item = header(L10n.text("Recent completed calls"))
        let panel = makeSpeedPanel(for: menu, item: item)
        item.view = panel
        menu.addItem(item)
        menu.itemChanged(item)
        speedPanel = panel
        panelMenuItem = item
        if toolOrder.isEmpty {
            let emptyKey = installedSources.isEmpty ? "No tools installed" : "All tools hidden"
            menu.addItem(header(L10n.text(emptyKey)))
        }
        configureReordering(in: menu)
        renderPanel(panel)
        let settings = NSMenuItem(title: L10n.text("Settings") + "…", action: #selector(showSettings(_:)), keyEquivalent: ",")
        settings.target = self
        let history = NSMenuItem(title: L10n.text("History"), action: #selector(showHistory(_:)), keyEquivalent: "y")
        history.keyEquivalentModifierMask = [.command]
        history.target = self
        let quit = NSMenuItem(title: L10n.text("Quit"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        // Keep native menu shortcut dispatch without adding visible text rows.
        for action in [settings, history, quit] {
            action.isHidden = true
            action.allowsKeyEquivalentWhenHidden = true
            menu.addItem(action)
        }
        let footer = header("")
        let footerPanel = PanelFooterView(
            history: history,
            settings: settings,
            quit: quit,
            layout: panelLayout,
            todayUsage: todayUsageTotal,
            onOpenTodayUsage: { [weak self] in
                self?.showHistory(page: .usage, range: .today, source: .auto, resetModel: true)
            },
            onToggleLayout: { [weak self, weak menu] in
                self?.togglePanelLayout(in: menu)
            }
        )
        footer.view = footerPanel
        footerMenuItem = footer
        footerView = footerPanel
        menu.addItem(footer)
    }

    func togglePanelLayout(in menu: NSMenu? = nil) {
        panelLayout = (panelLayout == .chart) ? .classic : .chart
        applyPanelLayoutChange(in: menu)
    }

    private func applyPanelLayoutChange(in menu: NSMenu? = nil) {
        let targetMenu = menu ?? (isMenuOpen ? (activeMenu ?? statusItem?.menu) : nil)
        if let targetMenu, let pItem = panelMenuItem, targetMenu.items.contains(pItem) {
            let panel = makeSpeedPanel(for: targetMenu, item: pItem)
            pItem.view = panel
            speedPanel = panel
            configureReordering(in: targetMenu)
            renderPanel(panel)
            targetMenu.itemChanged(pItem)
            if let fItem = footerMenuItem, let fView = footerView, targetMenu.items.contains(fItem) {
                fView.update(layout: panelLayout, todayUsage: todayUsageTotal)
                targetMenu.itemChanged(fItem)
            }
        }
        settingsChanged()
    }

    func prepareSettings() -> SettingsWindowController {
        if let controller = settingsController {
            controller.update(settingsState)
            return controller
        }
        let controller = SettingsWindowController()
        controller.onSource = { [weak self] source in
            self?.mode = source
            self?.settingsChanged()
        }
        controller.onDisplay = { [weak self] display in
            self?.display = display
            self?.settingsChanged()
        }
        controller.onLayout = { [weak self] layout in
            self?.panelLayout = layout
            self?.applyPanelLayoutChange()
        }
        controller.onAggregationMode = { [weak self] mode in
            self?.speedAggregationMode = mode
            self?.settingsChanged()
        }
        controller.onLaunchAtLogin = { [weak self] enabled in
            self?.setLaunchAtLogin(enabled)
        }
        controller.onShowIdleTodayTokens = { [weak self] enabled in
            self?.showIdleTodayTokens = enabled
            self?.settingsChanged()
        }
        controller.onShowConcurrentActiveCount = { [weak self] enabled in
            self?.showConcurrentActiveCount = enabled
            self?.settingsChanged()
        }
        controller.onLongTurnNotificationToggle = { [weak self] enabled in
            self?.setLongTurnNotificationEnabled(enabled)
        }
        controller.onLongTurnNotificationThresholdChange = { [weak self] seconds in
            self?.setLongTurnNotificationThreshold(seconds)
        }
        controller.onToggleTool = { [weak self] source, visible in
            self?.setToolVisible(source, visible: visible)
        }
        controller.onResetOrder = { [weak self] in
            self?.resetToolOrder()
        }
        controller.onCursorHookAction = { [weak self] in
            self?.handleCursorHookAction()
        }
        controller.onHermesPluginAction = { [weak self] in
            self?.handleHermesPluginAction()
        }
        controller.onHermesPluginRemove = { [weak self] in
            self?.handleHermesPluginRemove()
        }
        controller.onShowDiagnostics = { [weak self] in
            self?.showDiagnostics()
        }
        settingsController = controller
        controller.update(settingsState)
        return controller
    }

    @objc private func showSettings(_ sender: Any?) {
        scheduleRefresh(forceScan: true)
        let controller = prepareSettings()
        NSApp.activate(ignoringOtherApps: true)
        controller.showWindow(sender)
        controller.window?.makeKeyAndOrderFront(sender)
    }

    private func ensureHistoryController() -> HistoryWindowController {
        if let controller = historyController {
            return controller
        }
        let controller = HistoryWindowController(
            store: historyStore,
            installedSourcesProvider: { [weak self] in self?.installedSources ?? [] }
        )
        historyController = controller
        return controller
    }

    func prepareHistory() -> HistoryWindowController {
        if let controller = historyController {
            controller.reload()
            return controller
        }
        return ensureHistoryController()
    }

    func showHistory(page: HistoryPage? = nil,
                     range: HistoryRange? = nil,
                     source: SourceMode? = nil,
                     resetModel: Bool = false,
                     sender: Any? = nil) {
        scheduleRefresh(forceScan: true)
        let controller = ensureHistoryController()
        controller.open(page: page, range: range, source: source, resetModel: resetModel, sender: sender)
    }

    @objc private func showHistory(_ sender: Any?) {
        showHistory(page: nil, range: nil, source: nil, sender: sender)
    }

    private func settingsChanged() {
        updateTitle()
        updateSpeedPanel()
        settingsController?.update(settingsState)
    }

    func togglePin(_ source: SourceMode) {
        guard toolOrder.contains(source) else { return }
        mode = (mode == source) ? .auto : source
        settingsChanged()
    }

    func setToolVisible(_ source: SourceMode, visible: Bool) {
        var hidden = hiddenSources
        if visible { hidden.remove(source) } else { hidden.insert(source) }
        hiddenSources = hidden
        if isMenuOpen, let menu = activeMenu ?? statusItem?.menu {
            syncOpenMenuForVisibleToolsChange(in: menu)
        }
        settingsChanged()
    }

    func resetToolOrder() {
        defaults.removeObject(forKey: "toolOrder")
        if isMenuOpen, let menu = activeMenu ?? statusItem?.menu {
            syncOpenMenuForVisibleToolsChange(in: menu)
        }
        settingsChanged()
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            try LaunchAtLogin.setEnabled(enabled)
            launchAtLoginOverride = LaunchAtLogin.isAvailable ? LaunchAtLogin.isEnabled : enabled
        } catch {
            launchAtLoginOverride = nil
            presentAlert(title: L10n.text("Launch at login"), message: error.localizedDescription)
        }
        settingsController?.update(settingsState)
    }

    func setLongTurnNotificationEnabled(_ enabled: Bool) {
        notificationAuthRequestGeneration += 1
        let generation = notificationAuthRequestGeneration

        guard enabled else {
            longTurnNotificationEnabled = false
            turnNotificationTracker.reset()
            settingsController?.update(settingsState)
            return
        }

        guard turnNotifier.isAvailable else {
            longTurnNotificationEnabled = false
            turnNotificationTracker.reset()
            settingsController?.update(settingsState)
            return
        }

        turnNotifier.requestAuthorization { [weak self] granted in
            let apply: () -> Void = {
                guard let self, self.notificationAuthRequestGeneration == generation else { return }
                if granted {
                    self.longTurnNotificationEnabled = true
                } else {
                    self.longTurnNotificationEnabled = false
                    self.turnNotificationTracker.reset()
                }
                self.settingsController?.update(self.settingsState)
            }
            if Thread.isMainThread {
                apply()
            } else {
                DispatchQueue.main.async(execute: apply)
            }
        }
    }

    func setLongTurnNotificationThreshold(_ seconds: Int) {
        longTurnNotificationThresholdSeconds = seconds
        settingsController?.update(settingsState)
    }

    private func handleCursorHookAction() {
        let status: CursorHookInstaller.Status
        if latestSnapshot.cursorHookStatus == .installed {
            status = CursorHookInstaller.remove()
        } else {
            status = CursorHookInstaller.install()
        }
        if let error = status.error {
            presentAlert(title: L10n.text("Cursor hook"), message: error)
        }
        latestSnapshot.cursorHookStatus = CursorHookInstaller.status()
        settingsController?.update(settingsState)
        scheduleRefresh(forceScan: true)
    }

    private func handleHermesPluginAction() {
        do {
            _ = try HermesPluginInstaller.install(force: true)
        } catch {
            presentAlert(title: L10n.text("Hermes plugin"), message: error.localizedDescription)
        }
        latestSnapshot.hermesPluginStatus = HermesPluginInstaller.status()
        settingsController?.update(settingsState)
        scheduleRefresh(forceScan: true)
    }

    private func handleHermesPluginRemove() {
        do {
            _ = try HermesPluginInstaller.uninstall()
        } catch {
            presentAlert(title: L10n.text("Hermes plugin"), message: error.localizedDescription)
        }
        latestSnapshot.hermesPluginStatus = HermesPluginInstaller.status()
        settingsController?.update(settingsState)
        scheduleRefresh(forceScan: true)
    }

    func prepareDiagnostics(revealInFinder: ((URL) -> Void)? = nil,
                            copyToPasteboard: ((String) -> Void)? = nil) -> DiagnosticsWindowController {
        if let controller = diagnosticsController {
            return controller
        }
        let controller = DiagnosticsWindowController(
            store: historyStore,
            collector: usageCollector,
            liveDataProvider: { [weak self] in
                self?.buildDiagnosticsLivePayload()
                    ?? DiagnosticsLivePayload(sources: [], integrations: [], reportLines: [])
            },
            onForceSpeedScan: { [weak self] in
                self?.scheduleRefresh(forceScan: true)
            },
            revealInFinder: revealInFinder,
            copyToPasteboard: copyToPasteboard
        )
        diagnosticsController = controller
        return controller
    }

    func showDiagnostics(_ sender: Any? = nil) {
        scheduleRefresh(forceScan: true)
        let controller = prepareDiagnostics()
        controller.open(sender: sender)
    }

    private func buildDiagnosticsLivePayload() -> DiagnosticsLivePayload {
        var sources: [DiagnosticsLiveSource] = []
        for source in installedToolOrder {
            let isHidden = hiddenSources.contains(source)
            if let diag = latestSnapshot.snapshots[source]?.diagnostic {
                sources.append(DiagnosticsLiveSource(
                    source: source,
                    isHidden: isHidden,
                    status: diag.status,
                    path: diag.path,
                    sampleCount: diag.sampleCount
                ))
            } else {
                sources.append(DiagnosticsLiveSource(
                    source: source,
                    isHidden: isHidden,
                    status: L10n.text("Pending"),
                    path: "",
                    sampleCount: 0
                ))
            }
        }
        var integrations: [DiagnosticsIntegrationItem] = []
        if installedSources.contains(.cursor) || latestSnapshot.cursorHookStatus != .notInstalled {
            integrations.append(DiagnosticsIntegrationItem(
                name: L10n.text("Cursor hook"),
                status: Self.cursorHookStatusLabel(latestSnapshot.cursorHookStatus),
                detail: Self.cursorHookDetail(latestSnapshot.cursorHookStatus)
            ))
        }
        if installedSources.contains(.hermes) || latestSnapshot.hermesPluginStatus != .notInstalled {
            integrations.append(DiagnosticsIntegrationItem(
                name: L10n.text("Hermes plugin"),
                status: Self.hermesPluginStatusLabel(latestSnapshot.hermesPluginStatus),
                detail: Self.hermesPluginDetail(latestSnapshot.hermesPluginStatus)
            ))
        }
        return DiagnosticsLivePayload(
            sources: sources,
            integrations: integrations,
            reportLines: diagnosticsReportLines()
        )
    }

    private static func cursorHookStatusLabel(_ status: CursorHookInstaller.HookStatus) -> String {
        switch status {
        case .notInstalled: return L10n.text("Not installed")
        case .installed: return L10n.text("Enabled")
        case .outdatedPath: return L10n.text("Update needed")
        case .error: return L10n.text("Error")
        }
    }

    private static func cursorHookDetail(_ status: CursorHookInstaller.HookStatus) -> String? {
        if case .error(let message) = status { return message }
        return nil
    }

    private static func hermesPluginStatusLabel(_ status: HermesPluginInstaller.PluginStatus) -> String {
        switch status {
        case .notInstalled: return L10n.text("Not installed")
        case .installed: return L10n.text("Installed")
        case .outdated: return L10n.text("Update available")
        case .conflict: return L10n.text("Conflict")
        case .missingResources: return L10n.text("Error")
        }
    }

    private static func hermesPluginDetail(_ status: HermesPluginInstaller.PluginStatus) -> String? {
        if case .conflict(let path) = status { return path }
        return nil
    }

    func diagnosticsReportLines() -> [String] {
        var lines: [String] = []
        for source in installedToolOrder {
            let hidden = hiddenSources.contains(source) ? " [hidden]" : ""
            if let diag = latestSnapshot.snapshots[source]?.diagnostic {
                lines.append("\(source.label)\(hidden): \(diag.status) (\(diag.sampleCount))")
                lines.append("  \(diag.path)")
            } else {
                lines.append("\(source.label)\(hidden): pending")
            }
        }
        if installedSources.contains(.cursor) || latestSnapshot.cursorHookStatus != .notInstalled {
            lines.append("\(L10n.text("Cursor hook")): \(String(describing: latestSnapshot.cursorHookStatus))")
        }
        if installedSources.contains(.hermes) || latestSnapshot.hermesPluginStatus != .notInstalled {
            lines.append("\(L10n.text("Hermes plugin")): \(String(describing: latestSnapshot.hermesPluginStatus))")
        }
        if lines.isEmpty {
            lines.append(L10n.text("No tools installed"))
        }
        lines.append("\(L10n.text("Database")): \(historyStore.path)")
        if let today = todayUsageTotal {
            lines.append(L10n.text("Today’s tokens: %@", Fmt.int(today.total)))
        }
        let collectorStatus = usageCollector.statusSnapshot()
        let collectorState = collectorStatus.isRunning ? L10n.text("Running") : L10n.text("Idle")
        if let completed = collectorStatus.lastCompletedAt {
            lines.append("\(L10n.text("Collector")): \(collectorState) · \(L10n.text("Last scan: %@", Fmt.clock(completed)))")
        } else {
            lines.append("\(L10n.text("Collector")): \(collectorState) · \(L10n.text("Not scanned yet"))")
        }
        return lines
    }

    private func presentAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: L10n.text("OK"))
        alert.runModal()
    }

    @discardableResult
    func moveTool(_ source: SourceMode, to destination: Int, in menu: NSMenu? = nil) -> Bool {
        let order = ToolOrder.moving(source, to: destination, in: toolOrder)
        guard order != toolOrder else { return false }
        var visible = order.makeIterator()
        let saved = savedToolOrder.map { (installedSources.contains($0) && !hiddenSources.contains($0)) ? visible.next()! : $0 }
        defaults.set(saved.map(\.rawValue), forKey: "toolOrder")
        if let menu, let panel = menu.items.first?.view as? SpeedPanelView {
            // Rebind fixed slots rather than removing/inserting items in an open NSMenu.
            if panel.cards.count == order.count {
                for (card, source) in zip(panel.cards, order) {
                    card.bind(source)
                }
                configureReordering(in: menu)
                renderPanel(panel)
            }
        }
        settingsChanged()
        return true
    }

    private func configureReordering(in menu: NSMenu) {
        guard let panel = menu.items.first?.view as? SpeedPanelView else { return }
        let cards = panel.cards
        let sources = cards.map(\.source)
        for (index, card) in cards.enumerated() {
            card.onClick = { [weak self] clickedSource in
                self?.togglePin(clickedSource)
            }
            card.onDrag = cards.count > 1 ? { [weak self, weak menu, weak panel] card, event in
                guard let self, let menu, let panel else { return }
                MenuCardReorder.track(card, event: event, cards: panel.cards, vertical: panel.layout == .classic,
                    onTrackingChange: { [weak self] active in
                        guard let self else { return }
                        self.isReordering = active
                        guard !active, self.isMenuOpen else { return }
                        if panel.cards.map(\.source) != self.toolOrder {
                            self.syncOpenMenuForVisibleToolsChange(in: menu)
                        } else {
                            self.updateSpeedPanel()
                        }
                    },
                    onClick: { [weak self] in
                        self?.togglePin(card.source)
                    },
                    onDrop: { destination in
                        // Installation detection can refresh during tracking. Do not commit a stale list.
                        guard self.toolOrder == sources else { return }
                        self.moveTool(card.source, to: destination, in: menu)
                    })
            } : nil
            var actions: [NSAccessibilityCustomAction] = []
            var candidateMoves: [(title: String, destination: Int)]
            if panel.layout == .classic {
                candidateMoves = [("Move up", index - 1), ("Move down", index + 1)]
            } else {
                candidateMoves = [("Move left", index - 1), ("Move right", index + 1)]
                let grid = panel.cardGrid
                if grid.rows > 1 && grid.columns > 0 {
                    let row = grid.row(of: index)
                    if row > 0 {
                        candidateMoves.append(("Move up", index - grid.columns))
                    }
                    if row + 1 < grid.rows {
                        candidateMoves.append(("Move down", min(index + grid.columns, cards.count - 1)))
                    }
                }
            }
            for (title, destination) in candidateMoves where cards.indices.contains(destination) && destination != index {
                actions.append(NSAccessibilityCustomAction(name: L10n.text(title), handler: { [weak self, weak menu, weak card] in
                    guard let self, let menu, let card, self.toolOrder == sources else { return false }
                    return self.moveTool(card.source, to: destination, in: menu)
                }))
            }
            card.setAccessibilityCustomActions(actions)
        }
    }

    func updateSpeedPanel() {
        guard isMenuOpen, !isReordering, let panel = speedPanel else { return }
        renderPanel(panel)
    }

    private func renderPanel(_ panel: SpeedPanelView) {
        guard !panel.cards.isEmpty else { return }
        let now = Date()
        let aggMode = speedAggregationMode
        var summaries: [SourceMode: SpeedSummary] = [:]
        for source in ToolOrder.popular {
            if let snap = latestSnapshot.snapshots[source] {
                summaries[source] = snap.resolvedSummary(mode: aggMode, now: now)
            } else {
                summaries[source] = SpeedSummary(name: source.label, active: false, live: nil, last: nil,
                    completedAt: nil, history: [], model: "", measurement: "")
            }
        }
        panel.update(summaries, pinnedSource: effectiveMode == .auto ? nil : effectiveMode, now: now)
    }

    private func header(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    // Testing hooks for deterministic unit verification without file system races.
    func setStatusItemForTesting(_ item: NSStatusItem) {
        stopStatusSpinner()
        statusItem = item
        lastStatusKey = nil
        lastStatusSymbol = nil
    }
    func setTodayUsageForTesting(_ usage: TodayUsageTotal?) {
        todayUsageTotal = usage
        updateTitle()
        updateFooterView()
    }
    var testSettingsController: SettingsWindowController? { settingsController }
    var testHistoryController: HistoryWindowController? { historyController }
    var testDiagnosticsController: DiagnosticsWindowController? { diagnosticsController }
    var testTimerIsActive: Bool { timer != nil && !isSleeping }
    var testStatusSpinnerIsActive: Bool { statusSpinnerTimer != nil && !isSleeping }
}
