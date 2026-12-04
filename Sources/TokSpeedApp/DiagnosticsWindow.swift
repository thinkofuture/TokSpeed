import AppKit

private final class DiagnosticsWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "w" {
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

private final class DiagnosticsSurfaceView: NSView {
    override var wantsUpdateLayer: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func updateLayer() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer?.backgroundColor = (isDark
            ? NSColor.white.withAlphaComponent(0.045)
            : NSColor.black.withAlphaComponent(0.025)).cgColor
        layer?.borderColor = (isDark
            ? NSColor.white.withAlphaComponent(0.11)
            : NSColor.black.withAlphaComponent(0.09)).cgColor
        layer?.borderWidth = 1
        layer?.cornerRadius = 10
    }
}

private final class DiagnosticsDotView: NSView {
    var color: NSColor {
        didSet { needsDisplay = true }
    }

    init(color: NSColor) {
        self.color = color
        super.init(frame: NSRect(x: 0, y: 0, width: 7, height: 7))
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 7),
            heightAnchor.constraint(equalToConstant: 7)
        ])
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        color.setFill()
        NSBezierPath(ovalIn: bounds).fill()
    }
}

private final class FlippedDiagnosticsDocumentView: NSView {
    override var isFlipped: Bool { true }
}

struct DiagnosticsLiveSource: Equatable {
    let source: SourceMode
    let isHidden: Bool
    let status: String
    let path: String
    let sampleCount: Int
}

struct DiagnosticsIntegrationItem: Equatable {
    let name: String
    let status: String
    let detail: String?
}

struct DiagnosticsLivePayload {
    var sources: [DiagnosticsLiveSource]
    var integrations: [DiagnosticsIntegrationItem]
    var reportLines: [String]
}

struct DiagnosticsViewData: Equatable {
    var liveSources: [DiagnosticsLiveSource]
    var integrations: [DiagnosticsIntegrationItem]
    var databaseStats: DatabaseStats?
    var collectorStatus: CollectorStatusSnapshot
    var checkpoints: [SourceCheckpointSummary]
}

final class DiagnosticsWindowController: NSWindowController, NSWindowDelegate {
    let databaseSizeValueLabel = NSTextField(labelWithString: "—")
    let databaseSizeDetailLabel = NSTextField(labelWithString: "")
    let speedSamplesValueLabel = NSTextField(labelWithString: "—")
    let speedSamplesDetailLabel = NSTextField(labelWithString: "")
    let usageRecordsValueLabel = NSTextField(labelWithString: "—")
    let usageRecordsDetailLabel = NSTextField(labelWithString: "")
    let collectorStatusValueLabel = NSTextField(labelWithString: L10n.text("Idle"))
    let collectorStatusDetailLabel = NSTextField(labelWithString: L10n.text("Not scanned yet"))
    let databasePathLabel = NSTextField(labelWithString: "")
    let scrollView = NSScrollView()
    let revealDatabaseButton = NSButton(title: L10n.text("Show Database in Finder"), target: nil, action: nil)
    let copyButton = NSButton(title: L10n.text("Copy Diagnostics"), target: nil, action: nil)
    let copyFeedbackLabel = NSTextField(labelWithString: "")
    let progressIndicator = NSProgressIndicator()
    let rescanButton = NSButton(title: L10n.text("Rescan Now"), target: nil, action: nil)

    private let store: HistoryStore
    private let collector: UsageCollector
    private let liveDataProvider: () -> DiagnosticsLivePayload
    private let onForceSpeedScan: (() -> Void)?
    private let revealInFinder: (URL) -> Void
    private let copyToPasteboard: (String) -> Void

    private let collectorDot = DiagnosticsDotView(color: .tertiaryLabelColor)
    private let documentView = FlippedDiagnosticsDocumentView()
    private let detailsStack = NSStackView()
    private let liveSourcesListStack = NSStackView()
    private let collectorsListStack = NSStackView()

    private let generationLock = NSLock()
    private var refreshGeneration: UInt64 = 0
    private var collectorStatusObserverToken: UUID?
    private var manualRescanInFlightCount = 0
    private var copyFeedbackWorkItem: DispatchWorkItem?
    private var liveReportLines: [String] = []
    private(set) var currentData: DiagnosticsViewData
    private(set) var refreshCount = 0

    var isObservingCollector: Bool { collectorStatusObserverToken != nil }
    private var isManualRescanInFlight: Bool { manualRescanInFlightCount > 0 }

    var fullReportText: String {
        buildDiagnosticReport()
    }

    init(store: HistoryStore,
         collector: UsageCollector,
         liveDataProvider: @escaping () -> DiagnosticsLivePayload,
         onForceSpeedScan: (() -> Void)? = nil,
         revealInFinder: ((URL) -> Void)? = nil,
         copyToPasteboard: ((String) -> Void)? = nil) {
        self.store = store
        self.collector = collector
        self.liveDataProvider = liveDataProvider
        self.onForceSpeedScan = onForceSpeedScan
        self.revealInFinder = revealInFinder ?? { targetURL in
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: targetURL.path, isDirectory: &isDirectory), !isDirectory.boolValue {
                NSWorkspace.shared.activateFileViewerSelecting([targetURL])
            } else {
                try? FileManager.default.createDirectory(at: targetURL, withIntermediateDirectories: true)
                NSWorkspace.shared.open(targetURL)
            }
        }
        self.copyToPasteboard = copyToPasteboard ?? { text in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
        self.currentData = DiagnosticsViewData(
            liveSources: [],
            integrations: [],
            databaseStats: nil,
            collectorStatus: collector.statusSnapshot(),
            checkpoints: []
        )

        let window = DiagnosticsWindow(
            contentRect: NSRect(x: 0, y: 0, width: 660, height: 745),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = L10n.text("Diagnostics")
        window.minSize = NSSize(width: 540, height: 460)
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
        window.delegate = self

        setupUI()
        apply(viewData: currentData)
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        stopObservingCollector()
        copyFeedbackWorkItem?.cancel()
    }

    // MARK: - Lifecycle

    func open(sender: Any? = nil) {
        startObservingCollector()
        refreshAsync()
        NSApp?.activate(ignoringOtherApps: true)
        showWindow(sender)
        window?.makeKeyAndOrderFront(sender)
    }

    func windowWillClose(_ notification: Notification) {
        stopObservingCollector()
        _ = nextGeneration()
        copyFeedbackWorkItem?.cancel()
    }

    func startObservingCollector() {
        guard collectorStatusObserverToken == nil else { return }
        collectorStatusObserverToken = collector.addStatusObserver { [weak self] snapshot in
            self?.handleCollectorStatusChange(snapshot)
        }
    }

    func stopObservingCollector() {
        guard let token = collectorStatusObserverToken else { return }
        collectorStatusObserverToken = nil
        collector.removeStatusObserver(token)
    }

    // MARK: - Refresh & Actions

    func refreshAsync(completion: (() -> Void)? = nil) {
        refreshCount += 1
        let live = liveDataProvider()
        liveReportLines = live.reportLines
        currentData.liveSources = live.sources
        currentData.integrations = live.integrations
        currentData.collectorStatus = collector.statusSnapshot()
        render()

        let generation = nextGeneration()
        store.readAsync(
            deliverOn: .main,
            isCancelled: { [weak self] in
                guard let self else { return true }
                return self.currentGeneration() != generation
            },
            { store in
                (store.databaseStats(), store.checkpointSummaries())
            },
            completion: { [weak self] result in
                guard let self, self.currentGeneration() == generation else { return }
                let liveAfter = self.liveDataProvider()
                self.liveReportLines = liveAfter.reportLines
                self.currentData.liveSources = liveAfter.sources
                self.currentData.integrations = liveAfter.integrations
                self.currentData.databaseStats = result.0
                self.currentData.checkpoints = result.1
                self.currentData.collectorStatus = self.collector.statusSnapshot()
                self.render()
                completion?()
            }
        )
    }

    /// Directly populates the window state for deterministic previews or unit tests.
    func apply(viewData: DiagnosticsViewData, reportLines: [String]? = nil) {
        _ = nextGeneration()
        currentData = viewData
        if let reportLines {
            liveReportLines = reportLines
        }
        render()
    }

    /// Lightweight live-source refresh without querying SQLite (safe on every poll tick).
    func updateLivePayload(_ live: DiagnosticsLivePayload) {
        liveReportLines = live.reportLines
        guard currentData.liveSources != live.sources || currentData.integrations != live.integrations else { return }
        currentData.liveSources = live.sources
        currentData.integrations = live.integrations
        renderLiveSources()
        window?.layoutIfNeeded()
    }

    func rescanNow(completion: (() -> Void)? = nil) {
        manualRescanInFlightCount += 1
        updateScanningState()
        onForceSpeedScan?()
        collector.rescanNow(deliverOn: .main) { [weak self] snapshot in
            guard let self else { return }
            self.manualRescanInFlightCount = max(0, self.manualRescanInFlightCount - 1)
            self.currentData.collectorStatus = snapshot
            self.refreshAsync(completion: completion)
        }
    }

    func revealDatabase() {
        let dbPath = currentData.databaseStats?.path ?? store.path
        let fileURL = URL(fileURLWithPath: dbPath)
        let targetURL = FileManager.default.fileExists(atPath: dbPath)
            ? fileURL
            : fileURL.deletingLastPathComponent()
        revealInFinder(targetURL)
    }

    func copyDiagnostics() {
        let report = buildDiagnosticReport()
        copyToPasteboard(report)
        showCopyFeedback()
    }

    private func handleCollectorStatusChange(_ snapshot: CollectorStatusSnapshot) {
        let wasRunning = currentData.collectorStatus.isRunning
        currentData.collectorStatus = snapshot
        renderOverviewAndCollectors()
        // When a manual rescan initiated by this window finishes, its completion handler
        // performs the single refreshAsync call so we do not double-refresh SQLite.
        if wasRunning && !snapshot.isRunning && !isManualRescanInFlight {
            refreshAsync()
        }
    }

    private func nextGeneration() -> UInt64 {
        generationLock.lock()
        defer { generationLock.unlock() }
        refreshGeneration &+= 1
        return refreshGeneration
    }

    private func currentGeneration() -> UInt64 {
        generationLock.lock()
        defer { generationLock.unlock() }
        return refreshGeneration
    }

    // MARK: - UI Construction

    private func setupUI() {
        guard let content = window?.contentView else { return }

        // 1. Overview card
        let overviewCard = DiagnosticsSurfaceView()
        overviewCard.translatesAutoresizingMaskIntoConstraints = false

        let sizeTile = makeMetricTile(
            title: L10n.text("Database size"),
            valueLabel: databaseSizeValueLabel,
            detailLabel: databaseSizeDetailLabel
        )
        let speedTile = makeMetricTile(
            title: L10n.text("Speed samples"),
            valueLabel: speedSamplesValueLabel,
            detailLabel: speedSamplesDetailLabel
        )
        let usageTile = makeMetricTile(
            title: L10n.text("Usage records"),
            valueLabel: usageRecordsValueLabel,
            detailLabel: usageRecordsDetailLabel
        )
        let collectorTile = makeCollectorTile()

        let metricsRow = NSStackView(views: [sizeTile, speedTile, usageTile, collectorTile])
        metricsRow.orientation = .horizontal
        metricsRow.alignment = .top
        metricsRow.distribution = .fillEqually
        metricsRow.spacing = 12

        let overviewDivider = NSBox()
        overviewDivider.boxType = .separator

        let pathTitle = NSTextField(labelWithString: L10n.text("Database") + ":")
        pathTitle.font = .systemFont(ofSize: 11, weight: .semibold)
        pathTitle.textColor = .secondaryLabelColor
        pathTitle.setContentHuggingPriority(.required, for: .horizontal)

        databasePathLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        databasePathLabel.textColor = .secondaryLabelColor
        databasePathLabel.isSelectable = true
        databasePathLabel.lineBreakMode = .byTruncatingMiddle
        databasePathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let pathRow = NSStackView(views: [pathTitle, databasePathLabel])
        pathRow.orientation = .horizontal
        pathRow.alignment = .firstBaseline
        pathRow.spacing = 8

        let overviewStack = NSStackView(views: [metricsRow, overviewDivider, pathRow])
        overviewStack.orientation = .vertical
        overviewStack.alignment = .leading
        overviewStack.spacing = 10
        overviewStack.translatesAutoresizingMaskIntoConstraints = false
        metricsRow.widthAnchor.constraint(equalTo: overviewStack.widthAnchor).isActive = true
        overviewDivider.widthAnchor.constraint(equalTo: overviewStack.widthAnchor).isActive = true
        pathRow.widthAnchor.constraint(equalTo: overviewStack.widthAnchor).isActive = true

        overviewCard.addSubview(overviewStack)
        NSLayoutConstraint.activate([
            overviewStack.topAnchor.constraint(equalTo: overviewCard.topAnchor, constant: 12),
            overviewStack.leadingAnchor.constraint(equalTo: overviewCard.leadingAnchor, constant: 14),
            overviewStack.trailingAnchor.constraint(equalTo: overviewCard.trailingAnchor, constant: -14),
            overviewStack.bottomAnchor.constraint(equalTo: overviewCard.bottomAnchor, constant: -12)
        ])

        // 2. Scrollable detail sections
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.scrollerStyle = .overlay
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        documentView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = documentView

        let liveSectionHeader = makeSectionHeader(L10n.text("Live speed sources"))
        let liveCard = DiagnosticsSurfaceView()
        liveCard.translatesAutoresizingMaskIntoConstraints = false
        liveSourcesListStack.orientation = .vertical
        liveSourcesListStack.alignment = .leading
        liveSourcesListStack.spacing = 0
        liveSourcesListStack.translatesAutoresizingMaskIntoConstraints = false
        liveCard.addSubview(liveSourcesListStack)
        NSLayoutConstraint.activate([
            liveSourcesListStack.topAnchor.constraint(equalTo: liveCard.topAnchor, constant: 4),
            liveSourcesListStack.leadingAnchor.constraint(equalTo: liveCard.leadingAnchor),
            liveSourcesListStack.trailingAnchor.constraint(equalTo: liveCard.trailingAnchor),
            liveSourcesListStack.bottomAnchor.constraint(equalTo: liveCard.bottomAnchor, constant: -4)
        ])

        let collectorsSectionHeader = makeSectionHeader(L10n.text("Background collectors"))
        let collectorsCard = DiagnosticsSurfaceView()
        collectorsCard.translatesAutoresizingMaskIntoConstraints = false
        collectorsListStack.orientation = .vertical
        collectorsListStack.alignment = .leading
        collectorsListStack.spacing = 0
        collectorsListStack.translatesAutoresizingMaskIntoConstraints = false
        collectorsCard.addSubview(collectorsListStack)
        NSLayoutConstraint.activate([
            collectorsListStack.topAnchor.constraint(equalTo: collectorsCard.topAnchor, constant: 4),
            collectorsListStack.leadingAnchor.constraint(equalTo: collectorsCard.leadingAnchor),
            collectorsListStack.trailingAnchor.constraint(equalTo: collectorsCard.trailingAnchor),
            collectorsListStack.bottomAnchor.constraint(equalTo: collectorsCard.bottomAnchor, constant: -4)
        ])

        detailsStack.orientation = .vertical
        detailsStack.alignment = .leading
        detailsStack.spacing = 8
        detailsStack.translatesAutoresizingMaskIntoConstraints = false
        detailsStack.addArrangedSubview(liveSectionHeader)
        detailsStack.addArrangedSubview(liveCard)
        detailsStack.setCustomSpacing(16, after: liveCard)
        detailsStack.addArrangedSubview(collectorsSectionHeader)
        detailsStack.addArrangedSubview(collectorsCard)
        liveCard.widthAnchor.constraint(equalTo: detailsStack.widthAnchor).isActive = true
        collectorsCard.widthAnchor.constraint(equalTo: detailsStack.widthAnchor).isActive = true

        documentView.addSubview(detailsStack)
        NSLayoutConstraint.activate([
            documentView.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
            detailsStack.topAnchor.constraint(equalTo: documentView.topAnchor, constant: 2),
            detailsStack.leadingAnchor.constraint(equalTo: documentView.leadingAnchor),
            detailsStack.trailingAnchor.constraint(equalTo: documentView.trailingAnchor),
            detailsStack.bottomAnchor.constraint(equalTo: documentView.bottomAnchor, constant: -4)
        ])

        // 3. Bottom action bar
        let actionSeparator = NSBox()
        actionSeparator.boxType = .separator
        actionSeparator.translatesAutoresizingMaskIntoConstraints = false

        revealDatabaseButton.bezelStyle = .rounded
        revealDatabaseButton.controlSize = .regular
        revealDatabaseButton.target = self
        revealDatabaseButton.action = #selector(revealDatabaseClicked(_:))

        copyButton.bezelStyle = .rounded
        copyButton.controlSize = .regular
        copyButton.target = self
        copyButton.action = #selector(copyClicked(_:))

        copyFeedbackLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        copyFeedbackLabel.textColor = .secondaryLabelColor
        copyFeedbackLabel.isHidden = true

        progressIndicator.style = .spinning
        progressIndicator.controlSize = .small
        progressIndicator.isDisplayedWhenStopped = false
        progressIndicator.isHidden = true

        rescanButton.bezelStyle = .rounded
        rescanButton.controlSize = .regular
        rescanButton.target = self
        rescanButton.action = #selector(rescanClicked(_:))

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let actionBar = NSStackView(views: [
            revealDatabaseButton,
            copyButton,
            copyFeedbackLabel,
            spacer,
            progressIndicator,
            rescanButton
        ])
        actionBar.orientation = .horizontal
        actionBar.alignment = .centerY
        actionBar.spacing = 8
        actionBar.translatesAutoresizingMaskIntoConstraints = false

        content.addSubview(overviewCard)
        content.addSubview(scrollView)
        content.addSubview(actionSeparator)
        content.addSubview(actionBar)

        NSLayoutConstraint.activate([
            overviewCard.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            overviewCard.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            overviewCard.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),

            scrollView.topAnchor.constraint(equalTo: overviewCard.bottomAnchor, constant: 14),
            scrollView.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            scrollView.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            scrollView.bottomAnchor.constraint(equalTo: actionSeparator.topAnchor, constant: -12),

            actionSeparator.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            actionSeparator.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            actionSeparator.bottomAnchor.constraint(equalTo: actionBar.topAnchor, constant: -12),

            actionBar.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            actionBar.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            actionBar.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14)
        ])
    }

    private func makeSectionHeader(_ title: String) -> NSTextField {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        label.textColor = .secondaryLabelColor
        return label
    }

    private func makeMetricTile(title: String, valueLabel: NSTextField, detailLabel: NSTextField) -> NSStackView {
        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 11, weight: .medium)
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.lineBreakMode = .byTruncatingTail

        valueLabel.font = .monospacedDigitSystemFont(ofSize: 16, weight: .semibold)
        valueLabel.textColor = .labelColor
        valueLabel.isSelectable = true
        valueLabel.lineBreakMode = .byTruncatingTail

        detailLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.isSelectable = true
        detailLabel.lineBreakMode = .byTruncatingTail

        let stack = NSStackView(views: [titleLabel, valueLabel, detailLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        return stack
    }

    private func makeCollectorTile() -> NSStackView {
        let titleLabel = NSTextField(labelWithString: L10n.text("Collector"))
        titleLabel.font = .systemFont(ofSize: 11, weight: .medium)
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.lineBreakMode = .byTruncatingTail

        collectorStatusValueLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        collectorStatusValueLabel.textColor = .labelColor
        collectorStatusValueLabel.isSelectable = true
        collectorStatusValueLabel.lineBreakMode = .byTruncatingTail

        let valueRow = NSStackView(views: [collectorDot, collectorStatusValueLabel])
        valueRow.orientation = .horizontal
        valueRow.alignment = .centerY
        valueRow.spacing = 6

        collectorStatusDetailLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        collectorStatusDetailLabel.textColor = .secondaryLabelColor
        collectorStatusDetailLabel.isSelectable = true
        collectorStatusDetailLabel.lineBreakMode = .byTruncatingTail

        let stack = NSStackView(views: [titleLabel, valueRow, collectorStatusDetailLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        return stack
    }

    // MARK: - Rendering

    private func render() {
        renderOverviewAndCollectors()
        renderLiveSources()
        window?.layoutIfNeeded()
    }

    private func renderOverviewAndCollectors() {
        let stats = currentData.databaseStats
        let dbPath = stats?.path ?? store.path
        databasePathLabel.stringValue = dbPath
        databasePathLabel.toolTip = dbPath

        if let stats {
            databaseSizeValueLabel.stringValue = Fmt.bytes(stats.totalBytes)
            if stats.walFileBytes > 0 {
                databaseSizeDetailLabel.stringValue = L10n.text(
                    "Main %@ · WAL %@",
                    Fmt.bytes(stats.mainFileBytes),
                    Fmt.bytes(stats.walFileBytes)
                )
            } else {
                databaseSizeDetailLabel.stringValue = URL(fileURLWithPath: stats.path).lastPathComponent
            }
            speedSamplesValueLabel.stringValue = Fmt.int(Int64(stats.speedSampleCount))
            speedSamplesDetailLabel.stringValue = stats.latestSpeedAt.map { L10n.text("Latest: %@", Fmt.shortDateTime($0)) } ?? ""
            usageRecordsValueLabel.stringValue = Fmt.int(Int64(stats.usageBucketCount))
            usageRecordsDetailLabel.stringValue = L10n.text("Checkpoints: %@", Fmt.int(Int64(stats.checkpointCount)))
        } else {
            databaseSizeValueLabel.stringValue = "—"
            databaseSizeDetailLabel.stringValue = URL(fileURLWithPath: dbPath).lastPathComponent
            speedSamplesValueLabel.stringValue = "—"
            speedSamplesDetailLabel.stringValue = ""
            usageRecordsValueLabel.stringValue = "—"
            usageRecordsDetailLabel.stringValue = ""
        }

        let status = currentData.collectorStatus
        let running = status.isRunning || isManualRescanInFlight
        collectorStatusValueLabel.stringValue = running ? L10n.text("Running") : L10n.text("Idle")
        collectorDot.color = running ? .controlAccentColor : Self.overallCollectorColor(status)

        if let completed = status.lastCompletedAt {
            let timeText = Fmt.clock(completed)
            if let duration = status.lastDuration {
                collectorStatusDetailLabel.stringValue = L10n.text("%@ · %@", timeText, Fmt.secs(duration))
            } else {
                collectorStatusDetailLabel.stringValue = L10n.text("Last scan: %@", timeText)
            }
        } else {
            collectorStatusDetailLabel.stringValue = L10n.text("Not scanned yet")
        }

        updateScanningState()
        renderCollectorsList()
    }

    private func updateScanningState() {
        let scanning = currentData.collectorStatus.isRunning || isManualRescanInFlight
        rescanButton.isEnabled = !scanning
        rescanButton.title = scanning ? L10n.text("Scanning…") : L10n.text("Rescan Now")
        if scanning {
            progressIndicator.isHidden = false
            progressIndicator.startAnimation(nil)
        } else {
            progressIndicator.stopAnimation(nil)
            progressIndicator.isHidden = true
        }
    }

    private func renderLiveSources() {
        clearStack(liveSourcesListStack)

        if currentData.liveSources.isEmpty && currentData.integrations.isEmpty {
            liveSourcesListStack.addArrangedSubview(makeEmptyRow(L10n.text("No tools installed")))
            return
        }

        var rowViews: [NSView] = []
        for item in currentData.liveSources {
            rowViews.append(makeLiveSourceRow(item))
        }
        for integration in currentData.integrations {
            rowViews.append(makeIntegrationRow(integration))
        }
        appendRowsWithDividers(rowViews, to: liveSourcesListStack)
    }

    private func renderCollectorsList() {
        clearStack(collectorsListStack)

        let orderedSources = orderedCollectorSources()
        if orderedSources.isEmpty {
            collectorsListStack.addArrangedSubview(makeEmptyRow(L10n.text("No collectors configured")))
            return
        }

        let rows = orderedSources.compactMap { source -> NSView? in
            guard let entry = currentData.collectorStatus.sources[source] else { return nil }
            return makeCollectorRow(entry)
        }
        appendRowsWithDividers(rows, to: collectorsListStack)
    }

    private func orderedCollectorSources() -> [SourceMode] {
        let keys = Set(currentData.collectorStatus.sources.keys)
        var ordered = ToolOrder.popular.filter { keys.contains($0) }
        for extra in keys.sorted(by: { $0.rawValue < $1.rawValue }) where !ordered.contains(extra) {
            ordered.append(extra)
        }
        return ordered
    }

    private func makeEmptyRow(_ text: String) -> NSView {
        let container = NSView()
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 12)
        label.textColor = .secondaryLabelColor
        label.isSelectable = true
        label.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: container.topAnchor, constant: 10),
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -10)
        ])
        return container
    }

    private func makeLiveSourceRow(_ item: DiagnosticsLiveSource) -> NSView {
        let container = NSView()

        let icon = NSImageView()
        icon.image = ProviderLogo.image(item.source) ?? NSImage(systemSymbolName: item.source.symbol, accessibilityDescription: nil)
        icon.image?.isTemplate = true
        icon.contentTintColor = item.isHidden ? .tertiaryLabelColor : .labelColor
        icon.imageScaling = .scaleProportionallyDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 15),
            icon.heightAnchor.constraint(equalToConstant: 15)
        ])

        let nameText = item.isHidden
            ? L10n.text("%@ · %@", item.source.label, L10n.text("Hidden"))
            : item.source.label
        let nameLabel = NSTextField(labelWithString: nameText)
        nameLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        nameLabel.textColor = item.isHidden ? .secondaryLabelColor : .labelColor
        nameLabel.isSelectable = true

        let statusLabel = NSTextField(labelWithString: item.status)
        statusLabel.font = .systemFont(ofSize: 11.5)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.isSelectable = true
        statusLabel.lineBreakMode = .byTruncatingTail

        let samplesLabel = NSTextField(labelWithString: L10n.text("Samples: %d", item.sampleCount))
        samplesLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        samplesLabel.textColor = .secondaryLabelColor
        samplesLabel.isSelectable = true
        samplesLabel.setContentHuggingPriority(.required, for: .horizontal)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let topRow = NSStackView(views: [icon, nameLabel, spacer, statusLabel, samplesLabel])
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.spacing = 8

        let rowStack = NSStackView(views: [topRow])
        rowStack.orientation = .vertical
        rowStack.alignment = .leading
        rowStack.spacing = 3
        rowStack.translatesAutoresizingMaskIntoConstraints = false
        topRow.widthAnchor.constraint(equalTo: rowStack.widthAnchor).isActive = true

        if !item.path.isEmpty {
            let pathLabel = NSTextField(labelWithString: item.path)
            pathLabel.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
            pathLabel.textColor = .tertiaryLabelColor
            pathLabel.isSelectable = true
            pathLabel.lineBreakMode = .byTruncatingMiddle
            pathLabel.toolTip = item.path

            let indent = NSView()
            indent.widthAnchor.constraint(equalToConstant: 23).isActive = true
            let pathRow = NSStackView(views: [indent, pathLabel])
            pathRow.orientation = .horizontal
            pathRow.alignment = .centerY
            pathRow.spacing = 0
            rowStack.addArrangedSubview(pathRow)
            pathRow.widthAnchor.constraint(equalTo: rowStack.widthAnchor).isActive = true
        }

        container.addSubview(rowStack)
        NSLayoutConstraint.activate([
            rowStack.topAnchor.constraint(equalTo: container.topAnchor, constant: 6),
            rowStack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            rowStack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            rowStack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -6)
        ])
        return container
    }

    private func makeIntegrationRow(_ item: DiagnosticsIntegrationItem) -> NSView {
        let container = NSView()

        let nameLabel = NSTextField(labelWithString: item.name)
        nameLabel.font = .systemFont(ofSize: 12, weight: .medium)
        nameLabel.textColor = .labelColor
        nameLabel.isSelectable = true

        let statusLabel = NSTextField(labelWithString: item.status)
        statusLabel.font = .systemFont(ofSize: 11.5)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.isSelectable = true

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let topRow = NSStackView(views: [nameLabel, spacer, statusLabel])
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.spacing = 8

        let rowStack = NSStackView(views: [topRow])
        rowStack.orientation = .vertical
        rowStack.alignment = .leading
        rowStack.spacing = 3
        rowStack.translatesAutoresizingMaskIntoConstraints = false
        topRow.widthAnchor.constraint(equalTo: rowStack.widthAnchor).isActive = true

        if let detail = item.detail, !detail.isEmpty {
            let detailLabel = NSTextField(labelWithString: detail)
            detailLabel.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
            detailLabel.textColor = .tertiaryLabelColor
            detailLabel.isSelectable = true
            detailLabel.lineBreakMode = .byTruncatingMiddle
            detailLabel.toolTip = detail
            rowStack.addArrangedSubview(detailLabel)
            detailLabel.widthAnchor.constraint(equalTo: rowStack.widthAnchor).isActive = true
        }

        container.addSubview(rowStack)
        NSLayoutConstraint.activate([
            rowStack.topAnchor.constraint(equalTo: container.topAnchor, constant: 6),
            rowStack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            rowStack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            rowStack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -6)
        ])
        return container
    }

    private func makeCollectorRow(_ entry: SourceCollectorStatus) -> NSView {
        let container = NSView()

        let icon = NSImageView()
        icon.image = ProviderLogo.image(entry.source) ?? NSImage(systemSymbolName: entry.source.symbol, accessibilityDescription: nil)
        icon.image?.isTemplate = true
        icon.contentTintColor = .labelColor
        icon.imageScaling = .scaleProportionallyDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 15),
            icon.heightAnchor.constraint(equalToConstant: 15)
        ])

        let nameLabel = NSTextField(labelWithString: entry.source.label)
        nameLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        nameLabel.textColor = .labelColor
        nameLabel.isSelectable = true

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let supportsSpeedBackfill = SourceRegistry.descriptor(for: entry.source)?.makeSpeedBackfiller != nil
        let usageBadge = makePhaseBadge(prefix: L10n.text("Usage"), phase: entry.usagePhase)
        var headerViews: [NSView] = [icon, nameLabel, spacer, usageBadge]
        if supportsSpeedBackfill {
            headerViews.append(makePhaseBadge(prefix: L10n.text("Speed backfill"), phase: entry.speedBackfillPhase))
        }

        let headerRow = NSStackView(views: headerViews)
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 10

        let rowStack = NSStackView(views: [headerRow])
        rowStack.orientation = .vertical
        rowStack.alignment = .leading
        rowStack.spacing = 4
        rowStack.translatesAutoresizingMaskIntoConstraints = false
        headerRow.widthAnchor.constraint(equalTo: rowStack.widthAnchor).isActive = true

        let usageCheckpoint = checkpointSummary(for: entry.source, speedBackfill: false)
        let usageMeta = formatCollectorLine(
            label: L10n.text("Usage"),
            lastScan: entry.usageLastScanAt,
            written: entry.usageRecordsWrittenLastRun,
            checkpoint: usageCheckpoint
        )
        rowStack.addArrangedSubview(makeIndentedMetadataLabel(usageMeta, color: .secondaryLabelColor))

        if let error = entry.usageLastError, !error.isEmpty {
            rowStack.addArrangedSubview(makeIndentedMetadataLabel(
                L10n.text("%@ · %@", L10n.text("Usage"), error),
                color: .systemRed,
                wraps: true
            ))
        }

        if supportsSpeedBackfill {
            let backfillCheckpoint = checkpointSummary(for: entry.source, speedBackfill: true)
            let backfillMeta = formatCollectorLine(
                label: L10n.text("Speed backfill"),
                lastScan: entry.speedBackfillLastScanAt,
                written: entry.speedSamplesWrittenLastRun,
                checkpoint: backfillCheckpoint
            )
            rowStack.addArrangedSubview(makeIndentedMetadataLabel(backfillMeta, color: .secondaryLabelColor))

            if let error = entry.speedBackfillLastError, !error.isEmpty {
                rowStack.addArrangedSubview(makeIndentedMetadataLabel(
                    L10n.text("%@ · %@", L10n.text("Speed backfill"), error),
                    color: .systemRed,
                    wraps: true
                ))
            }
        }

        if let detail = entry.detail, !detail.isEmpty {
            rowStack.addArrangedSubview(makeIndentedMetadataLabel(detail, color: .tertiaryLabelColor, wraps: true))
        }

        for subview in rowStack.arrangedSubviews.dropFirst() {
            subview.widthAnchor.constraint(equalTo: rowStack.widthAnchor).isActive = true
        }

        container.addSubview(rowStack)
        NSLayoutConstraint.activate([
            rowStack.topAnchor.constraint(equalTo: container.topAnchor, constant: 6),
            rowStack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            rowStack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            rowStack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -6)
        ])
        return container
    }

    private func makePhaseBadge(prefix: String, phase: CollectorPhase) -> NSStackView {
        let dot = DiagnosticsDotView(color: Self.phaseColor(phase))
        let label = NSTextField(labelWithString: L10n.text("%@ · %@", prefix, Self.phaseLabel(phase)))
        label.font = .systemFont(ofSize: 11, weight: .medium)
        label.textColor = .secondaryLabelColor
        label.isSelectable = true
        let stack = NSStackView(views: [dot, label])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        return stack
    }

    private func makeIndentedMetadataLabel(_ text: String, color: NSColor, wraps: Bool = false) -> NSView {
        let indent = NSView()
        indent.translatesAutoresizingMaskIntoConstraints = false
        indent.widthAnchor.constraint(equalToConstant: 25).isActive = true

        let label = NSTextField(labelWithString: text)
        label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        label.textColor = color
        label.isSelectable = true
        if wraps {
            label.lineBreakMode = .byWordWrapping
            label.maximumNumberOfLines = 0
        } else {
            label.lineBreakMode = .byTruncatingTail
        }

        let row = NSStackView(views: [indent, label])
        row.orientation = .horizontal
        row.alignment = .top
        row.spacing = 0
        return row
    }

    private func appendRowsWithDividers(_ rows: [NSView], to stack: NSStackView) {
        for (index, row) in rows.enumerated() {
            if index > 0 {
                let divider = NSBox()
                divider.boxType = .separator
                stack.addArrangedSubview(divider)
                divider.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
    }

    private func clearStack(_ stack: NSStackView) {
        for view in stack.arrangedSubviews {
            stack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
    }

    // MARK: - Formatting & Report

    private func checkpointSummary(for source: SourceMode, speedBackfill: Bool) -> SourceCheckpointSummary? {
        let key = source.rawValue.lowercased()
        if !speedBackfill {
            return currentData.checkpoints.first { $0.source.lowercased() == key }
        }
        let exactKey = "\(key):speed"
        if let exact = currentData.checkpoints.first(where: { $0.source.lowercased() == exactKey }) {
            return exact
        }
        return currentData.checkpoints.first { summary in
            let lowered = summary.source.lowercased()
            return lowered != key && lowered.contains(key) && lowered.contains("speed")
        }
    }

    private func formatCollectorLine(label: String,
                                     lastScan: Date?,
                                     written: Int,
                                     checkpoint: SourceCheckpointSummary?) -> String {
        var parts = [label]
        if let lastScan {
            parts.append(L10n.text("Last scan: %@", Fmt.clock(lastScan)))
        } else {
            parts.append(L10n.text("Not scanned yet"))
        }
        parts.append(L10n.text("Written: %@", Fmt.int(Int64(written))))
        if let checkpoint {
            let ratio = "\(Fmt.int(Int64(checkpoint.completeCount)))/\(Fmt.int(Int64(checkpoint.totalCount)))"
            parts.append(L10n.text("Checkpoints: %@", ratio))
        }
        return parts.joined(separator: " · ")
    }

    private func buildDiagnosticReport() -> String {
        var lines: [String] = []
        lines.append("=== \(L10n.text("Diagnostics")) ===")

        let dbPath = currentData.databaseStats?.path ?? store.path
        lines.append("\(L10n.text("Database")): \(dbPath)")
        if let stats = currentData.databaseStats {
            lines.append("\(L10n.text("Database size")): \(Fmt.bytes(stats.totalBytes)) (\(L10n.text("Main %@ · WAL %@", Fmt.bytes(stats.mainFileBytes), Fmt.bytes(stats.walFileBytes))))")
            lines.append("\(L10n.text("Speed samples")): \(Fmt.int(Int64(stats.speedSampleCount)))")
            lines.append("\(L10n.text("Usage records")): \(Fmt.int(Int64(stats.usageBucketCount)))")
            lines.append(L10n.text("Checkpoints: %@", Fmt.int(Int64(stats.checkpointCount))))
        }

        lines.append("")
        lines.append("=== \(L10n.text("Live speed sources")) ===")
        if !liveReportLines.isEmpty {
            let dbPrefix = "\(L10n.text("Database")):"
            let collectorPrefix = "\(L10n.text("Collector")):"
            let filtered = liveReportLines.filter { !$0.hasPrefix(dbPrefix) && !$0.hasPrefix(collectorPrefix) }
            lines.append(contentsOf: filtered.isEmpty ? liveReportLines : filtered)
        } else if currentData.liveSources.isEmpty && currentData.integrations.isEmpty {
            lines.append(L10n.text("No tools installed"))
        } else {
            for item in currentData.liveSources {
                let hidden = item.isHidden ? " [hidden]" : ""
                lines.append("\(item.source.label)\(hidden): \(item.status) (\(item.sampleCount))")
                if !item.path.isEmpty {
                    lines.append("  \(item.path)")
                }
            }
            for integration in currentData.integrations {
                lines.append("\(integration.name): \(integration.status)")
            }
        }

        lines.append("")
        lines.append("=== \(L10n.text("Background collectors")) ===")
        let status = currentData.collectorStatus
        let overall = status.isRunning ? L10n.text("Running") : L10n.text("Idle")
        if let completed = status.lastCompletedAt {
            let timing = status.lastDuration.map { "\(Fmt.clock(completed)) (\(Fmt.secs($0)))" } ?? Fmt.clock(completed)
            lines.append("\(L10n.text("Collector")): \(overall) · \(L10n.text("Last scan: %@", timing))")
        } else {
            lines.append("\(L10n.text("Collector")): \(overall) · \(L10n.text("Not scanned yet"))")
        }

        for source in orderedCollectorSources() {
            guard let entry = status.sources[source] else { continue }
            lines.append("\(source.label):")
            let usageSummary = formatCollectorLine(
                label: "\(L10n.text("Usage")) [\(Self.phaseLabel(entry.usagePhase))]",
                lastScan: entry.usageLastScanAt,
                written: entry.usageRecordsWrittenLastRun,
                checkpoint: checkpointSummary(for: source, speedBackfill: false)
            )
            lines.append("  \(usageSummary)")
            if let error = entry.usageLastError, !error.isEmpty {
                lines.append("  \(L10n.text("Error")): \(error)")
            }
            if SourceRegistry.descriptor(for: source)?.makeSpeedBackfiller != nil {
                let backfillSummary = formatCollectorLine(
                    label: "\(L10n.text("Speed backfill")) [\(Self.phaseLabel(entry.speedBackfillPhase))]",
                    lastScan: entry.speedBackfillLastScanAt,
                    written: entry.speedSamplesWrittenLastRun,
                    checkpoint: checkpointSummary(for: source, speedBackfill: true)
                )
                lines.append("  \(backfillSummary)")
                if let error = entry.speedBackfillLastError, !error.isEmpty {
                    lines.append("  \(L10n.text("Error")): \(error)")
                }
            }
            if let detail = entry.detail, !detail.isEmpty {
                lines.append("  \(detail)")
            }
        }

        return lines.joined(separator: "\n")
    }

    private func showCopyFeedback() {
        copyFeedbackWorkItem?.cancel()
        copyFeedbackLabel.stringValue = L10n.text("Copied")
        copyFeedbackLabel.isHidden = false
        let work = DispatchWorkItem { [weak self] in
            self?.copyFeedbackLabel.stringValue = ""
            self?.copyFeedbackLabel.isHidden = true
        }
        copyFeedbackWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: work)
    }

    private static func phaseLabel(_ phase: CollectorPhase) -> String {
        switch phase {
        case .idle: return L10n.text("Idle")
        case .running: return L10n.text("Running")
        case .ok: return L10n.text("Healthy")
        case .warning: return L10n.text("Warning")
        case .error: return L10n.text("Error")
        }
    }

    private static func phaseColor(_ phase: CollectorPhase) -> NSColor {
        switch phase {
        case .idle: return .tertiaryLabelColor
        case .running: return .controlAccentColor
        case .ok: return .systemGreen
        case .warning: return .systemOrange
        case .error: return .systemRed
        }
    }

    private static func overallCollectorColor(_ status: CollectorStatusSnapshot) -> NSColor {
        let phases = status.sources.values.flatMap { entry -> [CollectorPhase] in
            if SourceRegistry.descriptor(for: entry.source)?.makeSpeedBackfiller != nil {
                return [entry.usagePhase, entry.speedBackfillPhase]
            }
            return [entry.usagePhase]
        }
        if phases.contains(.error) { return .systemRed }
        if phases.contains(.warning) { return .systemOrange }
        if phases.contains(.ok) { return .systemGreen }
        return .tertiaryLabelColor
    }

    // MARK: - Objective-C Actions

    @objc private func revealDatabaseClicked(_ sender: Any?) {
        revealDatabase()
    }

    @objc private func copyClicked(_ sender: Any?) {
        copyDiagnostics()
    }

    @objc private func rescanClicked(_ sender: Any?) {
        rescanNow()
    }
}
