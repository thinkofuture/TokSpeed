import AppKit

private final class HistoryWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "w" {
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

enum HistoryPage: Int, CaseIterable {
    case speed, usage

    var label: String {
        switch self {
        case .speed: return L10n.text("Token speed")
        case .usage: return L10n.text("Token usage")
        }
    }
}

enum HistoryRange: Int, CaseIterable {
    case today, week, month, all

    var label: String {
        switch self {
        case .today: return L10n.text("Today")
        case .week: return L10n.text("Last 7 days")
        case .month: return L10n.text("Last 30 days")
        case .all: return L10n.text("All time")
        }
    }

    /// The start of the first local day included, in the machine's time zone.
    func from(now: Date = Date(), calendar: Calendar = .current) -> Date? {
        let midnight = calendar.startOfDay(for: now)
        switch self {
        case .today: return midnight
        case .week: return calendar.date(byAdding: .day, value: -6, to: midnight)
        case .month: return calendar.date(byAdding: .day, value: -29, to: midnight)
        case .all: return nil
        }
    }
}

private enum BasisFilter: Int, CaseIterable {
    case all, streaming, endToEnd, turn

    var label: String {
        switch self {
        case .all: return L10n.text("All bases")
        case .streaming: return L10n.text("Streaming")
        case .endToEnd: return L10n.text("End to end")
        case .turn: return L10n.text("Whole turn")
        }
    }

    var bases: Set<SpeedHistorySample.Basis>? {
        switch self {
        case .all: return nil
        case .streaming: return [.stream, .streamEstimate]
        case .endToEnd: return [.e2e, .hook, .log]
        case .turn: return [.turn]
        }
    }
}

final class HistoryTrendView: NSView {
    var points: [(day: Date, average: Double, count: Int)] = [] {
        didSet { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !points.isEmpty else { return }
        let plot = bounds.insetBy(dx: 8, dy: 8)
        let peak = max(points.map(\.average).max() ?? 1, 0.001)
        let step = plot.width / CGFloat(points.count)
        let accent = NSColor.controlAccentColor.withAlphaComponent(0.75)
        for (index, point) in points.enumerated() {
            let height = CGFloat(point.average / peak) * plot.height * 0.88
            let bar = NSRect(x: plot.minX + CGFloat(index) * step + 2, y: plot.minY,
                             width: max(1, step - 4), height: height)
            accent.setFill()
            NSBezierPath(roundedRect: bar, xRadius: 2, yRadius: 2).fill()
        }
        NSColor.separatorColor.setStroke()
        let baseline = NSBezierPath()
        baseline.move(to: NSPoint(x: plot.minX, y: plot.minY))
        baseline.line(to: NSPoint(x: plot.maxX, y: plot.minY))
        baseline.stroke()
    }
}

final class HistoryUsageTrendView: NSView {
    var points: [(day: Date, total: Double, count: Int)] = [] {
        didSet { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !points.isEmpty else { return }
        let plot = bounds.insetBy(dx: 8, dy: 8)
        let peak = max(points.map(\.total).max() ?? 1, 1)
        let step = plot.width / CGFloat(points.count)
        let accent = NSColor.controlAccentColor.withAlphaComponent(0.75)
        for (index, point) in points.enumerated() {
            let height = CGFloat(point.total / peak) * plot.height * 0.88
            let bar = NSRect(x: plot.minX + CGFloat(index) * step + 2, y: plot.minY,
                             width: max(1, step - 4), height: height)
            accent.setFill()
            NSBezierPath(roundedRect: bar, xRadius: 2, yRadius: 2).fill()
        }
        NSColor.separatorColor.setStroke()
        let baseline = NSBezierPath()
        baseline.move(to: NSPoint(x: plot.minX, y: plot.minY))
        baseline.line(to: NSPoint(x: plot.maxX, y: plot.minY))
        baseline.stroke()
    }
}

final class HistoryWindowController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate {
    let store: HistoryStore
    let pagePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let toolPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let rangePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let basisPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let modelPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let summaryLabel = NSTextField(labelWithString: "")
    let trend = HistoryTrendView()
    let tableView = NSTableView(frame: .zero)
    let usageSummaryLabel = NSTextField(labelWithString: "")
    let usageTrend = HistoryUsageTrendView()
    let usageTableView = NSTableView(frame: .zero)
    let usageLabel = NSTextField(labelWithString: L10n.text("Local usage appears here after the collectors run"))
    private let trendCaption = NSTextField(labelWithString: L10n.text("Daily average"))
    private let usageTrendCaption = NSTextField(labelWithString: L10n.text("Daily tokens"))
    private let scrollView = NSScrollView(frame: .zero)
    private let usageScrollView = NSScrollView(frame: .zero)

    private let installedSourcesProvider: (() -> Set<SourceMode>)?
    private(set) var displayedTools: [SourceMode]
    private var samples: [SpeedHistorySample] = []
    private var usageRows: [UsageBucket] = []
    private let queryQueue = DispatchQueue(label: "io.github.thinkofuture.tokspeed.history-query", qos: .userInitiated)
    private let generationLock = NSLock()
    private var reloadGeneration: UInt64 = 0

    var selectedPage: HistoryPage {
        HistoryPage(rawValue: pagePopup.indexOfSelectedItem) ?? .speed
    }

    var selectedRange: HistoryRange {
        HistoryRange(rawValue: rangePopup.indexOfSelectedItem) ?? .week
    }

    var selectedSource: SourceMode? {
        let index = toolPopup.indexOfSelectedItem - 1
        guard displayedTools.indices.contains(index) else { return nil }
        return displayedTools[index]
    }

    private func nextReloadGeneration() -> UInt64 {
        generationLock.lock()
        defer { generationLock.unlock() }
        reloadGeneration &+= 1
        return reloadGeneration
    }

    private func currentReloadGeneration() -> UInt64 {
        generationLock.lock()
        defer { generationLock.unlock() }
        return reloadGeneration
    }
    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter
    }()

    init(store: HistoryStore = HistoryStore(),
         installedSourcesProvider: (() -> Set<SourceMode>)? = nil) {
        self.store = store
        self.installedSourcesProvider = installedSourcesProvider
        if let provider = installedSourcesProvider {
            let installed = provider()
            let initial = SourceMode.allTools.filter { installed.contains($0) }
            self.displayedTools = initial.isEmpty ? SourceMode.allTools : initial
        } else {
            self.displayedTools = SourceMode.allTools
        }
        let window = HistoryWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 520),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = L10n.text("History")
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 560, height: 380)
        super.init(window: window)
        buildUI()
        reload()
    }

    required init?(coder: NSCoder) { nil }

    private func buildUI() {
        pagePopup.addItems(withTitles: HistoryPage.allCases.map(\.label))
        rangePopup.addItems(withTitles: HistoryRange.allCases.map(\.label))
        rangePopup.selectItem(at: HistoryRange.week.rawValue)
        basisPopup.addItems(withTitles: BasisFilter.allCases.map(\.label))
        toolPopup.addItems(withTitles: [L10n.text("All tools")] + displayedTools.map(\.label))
        modelPopup.addItem(withTitle: L10n.text("All models"))
        for popup in [pagePopup, toolPopup, rangePopup, basisPopup, modelPopup] {
            popup.target = self
            popup.action = #selector(controlChanged(_:))
        }

        summaryLabel.font = .systemFont(ofSize: 12, weight: .medium)
        summaryLabel.lineBreakMode = .byWordWrapping
        summaryLabel.maximumNumberOfLines = 0
        usageSummaryLabel.font = .systemFont(ofSize: 12, weight: .medium)
        usageSummaryLabel.lineBreakMode = .byWordWrapping
        usageSummaryLabel.maximumNumberOfLines = 0
        trendCaption.font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        usageTrendCaption.font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        usageLabel.font = .systemFont(ofSize: 13)
        usageLabel.alignment = .center
        usageLabel.isHidden = true

        tableView.style = .inset
        tableView.rowHeight = 24
        tableView.headerView = NSTableHeaderView()
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.dataSource = self
        tableView.delegate = self
        let titles = [L10n.text("Time"), L10n.text("Tool"), L10n.text("Model"),
                      L10n.text("Speed"), L10n.text("Basis"), L10n.text("First token")]
        let widths: [CGFloat] = [140, 110, 150, 90, 110, 100]
        for (index, title) in titles.enumerated() {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(rawValue: "history-\(index)"))
            column.title = title
            column.width = widths[index]
            tableView.addTableColumn(column)
        }
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = true

        usageTableView.style = .inset
        usageTableView.rowHeight = 24
        usageTableView.headerView = NSTableHeaderView()
        usageTableView.usesAlternatingRowBackgroundColors = true
        usageTableView.dataSource = self
        usageTableView.delegate = self
        let usageTitles = [L10n.text("Time"), L10n.text("Tool"), L10n.text("Model"),
                           L10n.text("Input"), L10n.text("Cached"), L10n.text("Output"),
                           L10n.text("Total")]
        let usageWidths: [CGFloat] = [130, 100, 130, 90, 90, 90, 90]
        for (index, title) in usageTitles.enumerated() {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(rawValue: "usage-\(index)"))
            column.title = title
            column.width = usageWidths[index]
            usageTableView.addTableColumn(column)
        }
        usageScrollView.documentView = usageTableView
        usageScrollView.hasVerticalScroller = true
        usageScrollView.drawsBackground = true

        guard let content = window?.contentView else { return }
        let controls = NSStackView(views: [pagePopup, toolPopup, rangePopup, basisPopup, modelPopup])
        controls.orientation = .horizontal
        controls.spacing = 8
        let body = NSStackView(views: [summaryLabel, trendCaption, trend, scrollView,
                                       usageSummaryLabel, usageTrendCaption, usageTrend,
                                       usageLabel, usageScrollView])
        body.orientation = .vertical
        body.spacing = 8
        let root = NSStackView(views: [controls, body])
        root.orientation = .vertical
        root.spacing = 12
        root.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(root)
        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
            trend.heightAnchor.constraint(equalToConstant: 110),
            usageTrend.heightAnchor.constraint(equalToConstant: 110),
            scrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: 220),
            usageScrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: 220)
        ])
    }

    @objc private func controlChanged(_ sender: Any?) {
        reload()
    }

    func configure(page: HistoryPage? = nil,
                   range: HistoryRange? = nil,
                   source: SourceMode? = nil) {
        if let page {
            pagePopup.selectItem(at: page.rawValue)
        }
        if let range {
            rangePopup.selectItem(at: range.rawValue)
        }
        if let source {
            if source == .auto {
                toolPopup.selectItem(at: 0)
            } else {
                if !displayedTools.contains(source) {
                    let expanded = SourceMode.allTools.filter { displayedTools.contains($0) || $0 == source }
                    applyTools(expanded, selected: source)
                } else if let index = displayedTools.firstIndex(of: source) {
                    toolPopup.selectItem(at: index + 1)
                }
            }
        }
        reload()
    }

    func open(page: HistoryPage? = nil,
              range: HistoryRange? = nil,
              source: SourceMode? = nil,
              sender: Any? = nil) {
        if page != nil || range != nil || source != nil {
            configure(page: page, range: range, source: source)
        } else {
            reload()
        }
        NSApp?.activate(ignoringOtherApps: true)
        showWindow(sender)
        window?.makeKeyAndOrderFront(sender)
    }

    func reload() {
        let page = selectedPage
        let isSpeed = page == .speed
        basisPopup.isHidden = !isSpeed
        trendCaption.isHidden = !isSpeed
        trend.isHidden = !isSpeed
        scrollView.isHidden = !isSpeed
        summaryLabel.isHidden = !isSpeed
        usageSummaryLabel.isHidden = isSpeed
        usageTrendCaption.isHidden = isSpeed
        usageTrend.isHidden = isSpeed
        usageScrollView.isHidden = isSpeed
        if isSpeed { usageLabel.isHidden = true }

        let currentSource = selectedSource
        let sources: Set<SourceMode>? = currentSource.map { [$0] }
        let selectedModel = modelPopup.indexOfSelectedItem > 0 ? modelPopup.titleOfSelectedItem : nil
        let range = selectedRange
        let from = range.from()
        let basis = BasisFilter(rawValue: basisPopup.indexOfSelectedItem)?.bases

        let generation = nextReloadGeneration()
        let store = self.store
        let shouldFilterTools = installedSourcesProvider != nil
        queryQueue.async { [weak self] in
            guard let self, self.currentReloadGeneration() == generation else { return }
            let available = shouldFilterTools ? store.availableSources().all : []
            guard self.currentReloadGeneration() == generation else { return }
            let models = isSpeed ? store.distinctModels(sources: sources)
                                 : store.distinctUsageModels(sources: sources)
            guard self.currentReloadGeneration() == generation else { return }
            let effectiveModel = selectedModel.flatMap { models.contains($0) ? $0 : nil }
            if isSpeed {
                var query = SpeedHistoryQuery()
                query.sources = sources
                query.from = from
                query.model = effectiveModel
                query.basis = basis
                let stats = store.speedStats(query: query)
                DispatchQueue.main.async {
                    guard self.currentReloadGeneration() == generation else { return }
                    self.refreshDisplayedTools(availableInStore: available, keeping: currentSource)
                    self.applyModels(models, selected: effectiveModel)
                    self.applySpeedStats(stats)
                }
            } else {
                var query = UsageQuery()
                query.sources = sources
                query.from = from
                query.model = effectiveModel
                let stats = store.usageStats(query: query)
                DispatchQueue.main.async {
                    guard self.currentReloadGeneration() == generation else { return }
                    self.refreshDisplayedTools(availableInStore: available, keeping: currentSource)
                    self.applyModels(models, selected: effectiveModel)
                    self.applyUsageStats(stats)
                }
            }
        }
    }

    private func refreshDisplayedTools(availableInStore: Set<SourceMode>, keeping selected: SourceMode?) {
        guard let provider = installedSourcesProvider else { return }
        var visible = provider().union(availableInStore)
        if let selected, selected != .auto { visible.insert(selected) }
        let filtered = SourceMode.allTools.filter { visible.contains($0) }
        let resolved = filtered.isEmpty ? SourceMode.allTools : filtered
        applyTools(resolved, selected: selected)
    }

    private func applyTools(_ tools: [SourceMode], selected: SourceMode?) {
        guard tools != displayedTools || selectedSource != selected else { return }
        displayedTools = tools
        toolPopup.removeAllItems()
        toolPopup.addItems(withTitles: [L10n.text("All tools")] + tools.map(\.label))
        if let selected, let index = tools.firstIndex(of: selected) {
            toolPopup.selectItem(at: index + 1)
        } else {
            toolPopup.selectItem(at: 0)
        }
    }

    private func applySpeedStats(_ stats: SpeedHistoryStats) {
        samples = stats.samples
        trend.points = stats.byDay
        let pieces = [L10n.text("Samples: %d", stats.count),
                      stats.median.map { L10n.text("Median: %@ tok/s", Fmt.tps($0)) },
                      stats.p90.map { L10n.text("P90: %@ tok/s", Fmt.tps($0)) },
                      stats.medianFirstToken.map { L10n.text("First token median: %@", Fmt.secs($0)) }]
        summaryLabel.stringValue = pieces.compactMap { $0 }.joined(separator: " · ")
        if pieces.isEmpty { summaryLabel.stringValue = L10n.text("No history samples yet") }
        tableView.reloadData()
    }

    private func applyUsageStats(_ stats: UsageStats) {
        usageRows = Array(stats.buckets.suffix(200))
        usageTrend.points = stats.byDay.map { ($0.day, Double(clampedAdd($0.output, $0.input ?? 0)), $0.count) }
        var pieces = [L10n.text("Calls: %d", stats.count),
                      stats.input.map { L10n.text("Input: %@", Fmt.int($0)) }
                          ?? L10n.text("Input: missing"),
                      stats.cachedInput.map { L10n.text("Cached: %@", Fmt.int($0)) }
                          ?? L10n.text("Cached: missing"),
                      L10n.text("Output: %@", Fmt.int(stats.output)),
                      L10n.text("Total: %@", Fmt.int(stats.total))]
        if stats.reasoning > 0 {
            pieces.append(L10n.text("Reasoning: %@", Fmt.int(stats.reasoning)))
        }
        usageSummaryLabel.stringValue = pieces.joined(separator: " · ")
        usageLabel.isHidden = !usageRows.isEmpty
        usageScrollView.isHidden = usageRows.isEmpty
        usageTrendCaption.isHidden = usageRows.isEmpty
        usageTrend.isHidden = usageRows.isEmpty
        usageTableView.reloadData()
    }

    private func applyModels(_ models: [String], selected: String?) {
        modelPopup.removeAllItems()
        modelPopup.addItem(withTitle: L10n.text("All models"))
        modelPopup.addItems(withTitles: models)
        if let selected, let index = models.firstIndex(of: selected) {
            modelPopup.selectItem(at: index + 1)
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        tableView === usageTableView ? usageRows.count : samples.count
    }

    func tableView(_ tableView: NSTableView, objectValueFor column: NSTableColumn?, row: Int) -> Any? {
        guard let identifier = column?.identifier.rawValue else { return nil }
        if tableView === usageTableView {
            guard let index = Int(identifier.replacingOccurrences(of: "usage-", with: "")),
                  usageRows.indices.contains(row) else { return nil }
            let bucket = usageRows[row]
            switch index {
            case 0: return Self.timeFormatter.string(from: bucket.start)
            case 1: return bucket.source.label
            case 2: return bucket.model
            case 3: return bucket.inputReported ? Fmt.int(bucket.input) : L10n.text("Missing")
            case 4: return bucket.cachedInput.map(Fmt.int) ?? L10n.text("Missing")
            case 5: return Fmt.int(bucket.output)
            case 6: return Fmt.int(bucket.effectiveTotal)
            default: return nil
            }
        }
        guard let index = Int(identifier.replacingOccurrences(of: "history-", with: "")),
              samples.indices.contains(row) else { return nil }
        let sample = samples[row]
        switch index {
        case 0: return Self.timeFormatter.string(from: sample.completedAt)
        case 1: return sample.source.label
        case 2: return sample.model
        case 3: return Fmt.tps(sample.speed)
        case 4: return sample.basis.label
        case 5: return sample.firstToken.map(Fmt.secs) ?? "—"
        default: return nil
        }
    }
}
