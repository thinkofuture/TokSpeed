import AppKit
import UniformTypeIdentifiers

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

    var shortLabel: String {
        switch self {
        case .today: return L10n.text("Today")
        case .week: return L10n.text("7 days")
        case .month: return L10n.text("30 days")
        case .all: return L10n.text("All")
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

    var exportDateRange: ExportDateRange {
        switch self {
        case .today: return .today
        case .week: return .week
        case .month: return .month
        case .all: return .all
        }
    }
}

enum UsageChartMode: Int, CaseIterable {
    case byTool
    case byModel
    case heatmap

    var label: String {
        switch self {
        case .byTool: return L10n.text("By tool")
        case .byModel: return L10n.text("By model")
        case .heatmap: return L10n.text("Heatmap")
        }
    }
}

enum UsageSubView: Int, CaseIterable {
    case calls
    case bySource
    case byProject
    case byDay

    var label: String {
        switch self {
        case .calls: return L10n.text("Call details")
        case .bySource: return L10n.text("By tool")
        case .byProject: return L10n.text("By project")
        case .byDay: return L10n.text("By day")
        }
    }
}

enum SpeedSubView: Int, CaseIterable {
    case comparison
    case samples
    case byDay

    var label: String {
        switch self {
        case .comparison: return L10n.text("Model comparison")
        case .samples: return L10n.text("Sample details")
        case .byDay: return L10n.text("By day")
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
        case .streaming: return SpeedBasisGroup.streaming.bases
        case .endToEnd: return SpeedBasisGroup.endToEnd.bases
        case .turn: return SpeedBasisGroup.wholeTurn.bases
        }
    }

    init(group: SpeedBasisGroup) {
        switch group {
        case .streaming: self = .streaming
        case .endToEnd: self = .endToEnd
        case .wholeTurn: self = .turn
        }
    }
}

final class HistoryWindowController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private struct TableColumnSpec {
        let id: String
        let title: String
        let width: CGFloat
        let minWidth: CGFloat
        let alignment: NSTextAlignment
        let defaultAscending: Bool
        let sortable: Bool

        init(id: String,
             title: String,
             width: CGFloat,
             minWidth: CGFloat,
             alignment: NSTextAlignment,
             defaultAscending: Bool,
             sortable: Bool = true) {
            self.id = id
            self.title = title
            self.width = width
            self.minWidth = minWidth
            self.alignment = alignment
            self.defaultAscending = defaultAscending
            self.sortable = sortable
        }
    }

    private struct UsageLoadPayload {
        let availableSources: Set<SourceMode>
        let projects: [String]
        let hasUnclassifiedProjects: Bool
        let effectiveProjectFilter: UsageProjectFilter
        let models: [String]
        let effectiveModel: String?
        let query: UsageQuery
        let pricing: PricingCatalog
        let summary: UsageSummary
        let costSummary: CostEstimateSummary
        let breakdown: [UsageDailySeriesPoint]
        let daily: [UsageDailyPoint]
        let callsPage: HistoryPageResult<UsageBucket>?
        let bySource: [UsageSourceSummary]?
        let byProject: [UsageProjectSummary]?
        let costBySource: [String: CostEstimateSummary]
        let costByProject: [String: CostEstimateSummary]
        let costByDay: [String: CostEstimateSummary]
        let range: HistoryRange
        let chartMode: UsageChartMode
        let subView: UsageSubView
    }

    private struct SpeedLoadPayload {
        let availableSources: Set<SourceMode>
        let models: [String]
        let effectiveModel: String?
        let query: SpeedHistoryQuery
        let summary: SpeedHistorySummary
        let daily: [SpeedDailyPoint]
        let comparison: [SpeedComparisonRow]?
        let samplesPage: HistoryPageResult<SpeedHistorySample>?
        let range: HistoryRange
        let basisFilter: BasisFilter
        let subView: SpeedSubView
    }

    static let exportRedactProjectPathsDefaultsKey = "exportRedactProjectPaths"

    private static let pageSize = 200
    private static let cellIdentifier = NSUserInterfaceItemIdentifier("HistoryTableCell")

    let store: HistoryStore
    let pageControl: NSSegmentedControl
    let rangeControl: NSSegmentedControl
    let exportButton = NSPopUpButton(frame: .zero, pullsDown: true)
    let exportStatusLabel = NSTextField(labelWithString: "")
    let toolPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let projectPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let modelPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let basisPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let usageChartModeControl: NSSegmentedControl
    let speedMetricControl: NSSegmentedControl
    let usageSubViewControl: NSSegmentedControl
    let speedSubViewControl: NSSegmentedControl

    let kpiStrip = HistoryKPIStripView(count: 5)
    let basisSummaryView = HistoryBasisSummaryView()
    let chartContainer = HistoryCardContainerView()
    let usageBarChart = UsageStackedBarChartView()
    let usageHeatmapChart = UsageHeatmapChartView()
    let speedTrendChart = SpeedTrendChartView()

    let usageTableView = NSTableView(frame: .zero)
    let speedTableView = NSTableView(frame: .zero)
    let loadMoreButton = NSButton(title: L10n.text("Load more"), target: nil, action: nil)
    let rowCountLabel = NSTextField(labelWithString: "")
    let loadingIndicator = NSProgressIndicator()
    let loadingLabel = NSTextField(labelWithString: L10n.text("Loading…"))

    /// Injectable hooks so tests can verify CSV/JSON/Markdown exports without modal panels or touching the system clipboard.
    var saveExportFile: ((_ suggestedName: String, _ contentTypeExtension: String, _ data: Data) -> Void)?
    var copyExportText: ((String) -> Void)?

    private let tableContainer = HistorySurfaceView()
    private let usageScrollView = NSScrollView(frame: .zero)
    private let speedScrollView = NSScrollView(frame: .zero)
    private let emptyTableLabel = NSTextField(labelWithString: "")

    private let installedSourcesProvider: (() -> Set<SourceMode>)?
    private let pricingCatalogProvider: () -> PricingCatalog
    private let defaults: UserDefaults
    private weak var redactProjectPathsMenuItem: NSMenuItem?
    private var exportStatusHideWorkItem: DispatchWorkItem?

    private(set) var displayedTools: [SourceMode]
    private(set) var displayedProjects: [String] = []
    private(set) var hasUnclassifiedProjects = false
    private(set) var usageSummary: UsageSummary = .empty
    private(set) var usageCostSummary: CostEstimateSummary = .empty
    private(set) var activePricingCatalog: PricingCatalog = PricingCatalog()
    private(set) var speedSummary: SpeedHistorySummary = .empty
    private(set) var usageHasMore = false
    private(set) var speedHasMore = false
    private(set) var isLoading = false
    private(set) var isLoadingMore = false
    private(set) var isExporting = false
    private(set) var reloadCount = 0

    // Active table backing datasets.
    private var usageCallRows: [UsageBucket] = []
    private var usageSourceRows: [UsageSourceSummary] = []
    private var usageProjectRows: [UsageProjectSummary] = []
    private var usageDayRows: [UsageDailyPoint] = []
    private var usageSourceCosts: [String: CostEstimateSummary] = [:]
    private var usageProjectCosts: [String: CostEstimateSummary] = [:]
    private var usageDayCosts: [String: CostEstimateSummary] = [:]
    private var callProjectDisplayLabels: [String: String] = [:]
    private var projectRowDisplayLabels: [String: String] = [:]

    private var speedComparisonRows: [SpeedComparisonRow] = []
    private var speedSampleRows: [SpeedHistorySample] = []
    private var speedDailyPoints: [SpeedDailyPoint] = []
    private var speedDayRows: [SpeedDailyPoint] = []

    // Active queries for pagination and local redraws.
    private var activeUsageQuery = UsageQuery()
    private var activeSpeedQuery = SpeedHistoryQuery()
    private var activeRange: HistoryRange = .week

    // Per-subview sort state.
    private var usageCallSort = UsageSort(column: .time, direction: .descending)
    private var usageSourceSort: (column: String, ascending: Bool) = ("total", false)
    private var usageProjectSort: (column: String, ascending: Bool) = ("total", false)
    private var usageDaySort: (column: String, ascending: Bool) = ("date", false)

    private var speedComparisonSort = SpeedComparisonSort(column: .median, direction: .descending)
    private var speedSampleSort = SpeedSort(column: .time, direction: .descending)
    private var speedDaySort: (column: String, ascending: Bool) = ("date", false)

    private var isSyncingSortDescriptors = false
    private var configuredUsageSubView: UsageSubView?
    private var configuredSpeedSubView: SpeedSubView?
    private var scrollObservers: [NSObjectProtocol] = []

    private let generationLock = NSLock()
    private var reloadGeneration: UInt64 = 0

    var selectedPage: HistoryPage {
        HistoryPage(rawValue: pageControl.selectedSegment) ?? .speed
    }

    var selectedRange: HistoryRange {
        HistoryRange(rawValue: rangeControl.selectedSegment) ?? .week
    }

    var selectedSource: SourceMode? {
        let index = toolPopup.indexOfSelectedItem - 1
        guard displayedTools.indices.contains(index) else { return nil }
        return displayedTools[index]
    }

    var selectedProjectFilter: UsageProjectFilter {
        let index = projectPopup.indexOfSelectedItem
        guard index > 0 else { return .all }
        let projectIndex = index - 1
        if displayedProjects.indices.contains(projectIndex) {
            return .project(displayedProjects[projectIndex])
        }
        if hasUnclassifiedProjects && projectIndex == displayedProjects.count {
            return .unclassified
        }
        return .all
    }

    var selectedModel: String? {
        modelPopup.indexOfSelectedItem > 0 ? modelPopup.titleOfSelectedItem : nil
    }

    var exportRedactProjectPaths: Bool {
        get {
            if defaults.object(forKey: Self.exportRedactProjectPathsDefaultsKey) == nil {
                return true
            }
            return defaults.bool(forKey: Self.exportRedactProjectPathsDefaultsKey)
        }
        set {
            defaults.set(newValue, forKey: Self.exportRedactProjectPathsDefaultsKey)
            redactProjectPathsMenuItem?.state = newValue ? .on : .off
        }
    }

    var selectedUsageChartMode: UsageChartMode {
        UsageChartMode(rawValue: usageChartModeControl.selectedSegment) ?? .byTool
    }

    var selectedSpeedMetric: SpeedChartMetric {
        SpeedChartMetric(rawValue: speedMetricControl.selectedSegment) ?? .median
    }

    var selectedUsageSubView: UsageSubView {
        UsageSubView(rawValue: usageSubViewControl.selectedSegment) ?? .calls
    }

    var selectedSpeedSubView: SpeedSubView {
        SpeedSubView(rawValue: speedSubViewControl.selectedSegment) ?? .comparison
    }

    private var selectedBasisFilter: BasisFilter {
        BasisFilter(rawValue: basisPopup.indexOfSelectedItem) ?? .all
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
        formatter.locale = Locale(identifier: L10n.language)
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter
    }()

    private static let dateOnlyFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: L10n.language)
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter
    }()

    private static let costFormatterLock = NSLock()
    private static let exactCostFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = true
        formatter.minimumFractionDigits = 2
        formatter.roundingMode = .halfUp
        return formatter
    }()

    private static let exchangeRateFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = false
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 4
        formatter.roundingMode = .halfUp
        return formatter
    }()

    private static func formatExactCost(usd: Double, pricing: PricingCatalog) -> String {
        guard usd.isFinite, usd >= 0 else { return "—" }
        let converted = usd * pricing.exchangeRate
        guard converted.isFinite, converted >= 0 else { return "—" }
        costFormatterLock.lock()
        defer { costFormatterLock.unlock() }
        exactCostFormatter.locale = Locale(identifier: L10n.language)
        exactCostFormatter.maximumFractionDigits = (converted > 0 && converted < 1.0) ? 4 : 2
        let text = exactCostFormatter.string(from: NSNumber(value: converted))
            ?? String(format: "%.2f", converted)
        return pricing.currency.symbol + text
    }

    private static func formatExchangeRate(_ rate: Double) -> String {
        guard rate.isFinite, rate > 0 else { return "—" }
        costFormatterLock.lock()
        defer { costFormatterLock.unlock() }
        exchangeRateFormatter.locale = Locale(identifier: L10n.language)
        return exchangeRateFormatter.string(from: NSNumber(value: rate)) ?? String(format: "%.2f", rate)
    }

    init(store: HistoryStore = HistoryStore(),
         installedSourcesProvider: (() -> Set<SourceMode>)? = nil,
         pricingCatalogProvider: @escaping () -> PricingCatalog = { PricingCatalog.load() },
         defaults: UserDefaults = .standard) {
        self.store = store
        self.installedSourcesProvider = installedSourcesProvider
        self.pricingCatalogProvider = pricingCatalogProvider
        self.defaults = defaults
        if let provider = installedSourcesProvider {
            let installed = provider()
            self.displayedTools = SourceMode.allTools.filter { installed.contains($0) }
        } else {
            self.displayedTools = []
        }

        self.pageControl = NSSegmentedControl(labels: HistoryPage.allCases.map(\.label),
                                              trackingMode: .selectOne, target: nil, action: nil)
        self.rangeControl = NSSegmentedControl(labels: HistoryRange.allCases.map(\.shortLabel),
                                               trackingMode: .selectOne, target: nil, action: nil)
        self.usageChartModeControl = NSSegmentedControl(labels: UsageChartMode.allCases.map(\.label),
                                                        trackingMode: .selectOne, target: nil, action: nil)
        self.speedMetricControl = NSSegmentedControl(labels: SpeedChartMetric.allCases.map(\.label),
                                                     trackingMode: .selectOne, target: nil, action: nil)
        self.usageSubViewControl = NSSegmentedControl(labels: UsageSubView.allCases.map(\.label),
                                                      trackingMode: .selectOne, target: nil, action: nil)
        self.speedSubViewControl = NSSegmentedControl(labels: SpeedSubView.allCases.map(\.label),
                                                      trackingMode: .selectOne, target: nil, action: nil)

        let window = HistoryWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = L10n.text("History")
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 820, height: 580)
        super.init(window: window)
        window.delegate = self
        buildUI()
        reload()
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        exportStatusHideWorkItem?.cancel()
        for observer in scrollObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    // MARK: - Window Lifecycle

    func windowDidDeminiaturize(_ notification: Notification) {
        reload()
    }

    // MARK: - UI Construction

    private func buildUI() {
        pageControl.selectedSegment = HistoryPage.speed.rawValue
        pageControl.segmentStyle = .automatic
        pageControl.target = self
        pageControl.action = #selector(pageChanged(_:))

        rangeControl.selectedSegment = HistoryRange.week.rawValue
        rangeControl.segmentStyle = .automatic
        rangeControl.target = self
        rangeControl.action = #selector(filterChanged(_:))

        usageChartModeControl.selectedSegment = UsageChartMode.byTool.rawValue
        usageChartModeControl.controlSize = .small
        usageChartModeControl.font = .systemFont(ofSize: 11)
        usageChartModeControl.target = self
        usageChartModeControl.action = #selector(usageChartModeChanged(_:))

        speedMetricControl.selectedSegment = SpeedChartMetric.median.rawValue
        speedMetricControl.controlSize = .small
        speedMetricControl.font = .systemFont(ofSize: 11)
        speedMetricControl.target = self
        speedMetricControl.action = #selector(speedMetricChanged(_:))

        usageSubViewControl.selectedSegment = UsageSubView.calls.rawValue
        usageSubViewControl.controlSize = .small
        usageSubViewControl.font = .systemFont(ofSize: 11.5)
        usageSubViewControl.target = self
        usageSubViewControl.action = #selector(usageSubViewChanged(_:))

        speedSubViewControl.selectedSegment = SpeedSubView.comparison.rawValue
        speedSubViewControl.controlSize = .small
        speedSubViewControl.font = .systemFont(ofSize: 11.5)
        speedSubViewControl.target = self
        speedSubViewControl.action = #selector(speedSubViewChanged(_:))

        populateToolPopup(tools: displayedTools, selected: nil)
        populateProjectPopup(projects: [], hasUnclassified: false, selected: .all)
        modelPopup.addItem(withTitle: L10n.text("All models"))
        basisPopup.addItems(withTitles: BasisFilter.allCases.map(\.label))

        for popup in [toolPopup, projectPopup, modelPopup, basisPopup] {
            popup.controlSize = .small
            popup.font = .systemFont(ofSize: 11.5)
            popup.target = self
            popup.action = #selector(filterChanged(_:))
        }
        toolPopup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        projectPopup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        modelPopup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        basisPopup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        configureExportButton()

        exportStatusLabel.font = .systemFont(ofSize: 11, weight: .medium)
        exportStatusLabel.textColor = .secondaryLabelColor
        exportStatusLabel.isHidden = true
        exportStatusLabel.setContentHuggingPriority(.required, for: .horizontal)

        loadingIndicator.style = .spinning
        loadingIndicator.controlSize = .small
        loadingIndicator.isDisplayedWhenStopped = false
        loadingLabel.font = .systemFont(ofSize: 11)
        loadingLabel.textColor = .secondaryLabelColor
        loadingLabel.isHidden = true

        basisSummaryView.isHidden = true
        basisSummaryView.onSelectGroup = { [weak self] group in
            guard let self else { return }
            self.basisPopup.selectItem(at: BasisFilter(group: group).rawValue)
            self.reload()
        }

        chartContainer.installChart(usageBarChart)
        chartContainer.installChart(usageHeatmapChart)
        chartContainer.installChart(speedTrendChart)

        configureTableView(usageTableView)
        configureTableView(speedTableView)
        configureScrollView(usageScrollView, documentView: usageTableView)
        configureScrollView(speedScrollView, documentView: speedTableView)

        rebuildUsageColumns(for: .calls)
        rebuildSpeedColumns(for: .comparison)

        emptyTableLabel.font = .systemFont(ofSize: 12.5)
        emptyTableLabel.textColor = .secondaryLabelColor
        emptyTableLabel.alignment = .center
        emptyTableLabel.isHidden = true
        emptyTableLabel.translatesAutoresizingMaskIntoConstraints = false

        tableContainer.cornerRadius = 10
        tableContainer.setContentHuggingPriority(.init(1), for: .vertical)

        let tableClipView = NSView()
        tableClipView.wantsLayer = true
        tableClipView.layer?.cornerRadius = 9
        tableClipView.layer?.masksToBounds = true
        tableClipView.translatesAutoresizingMaskIntoConstraints = false
        tableContainer.addSubview(tableClipView)
        NSLayoutConstraint.activate([
            tableClipView.topAnchor.constraint(equalTo: tableContainer.topAnchor, constant: 1),
            tableClipView.leadingAnchor.constraint(equalTo: tableContainer.leadingAnchor, constant: 1),
            tableClipView.trailingAnchor.constraint(equalTo: tableContainer.trailingAnchor, constant: -1),
            tableClipView.bottomAnchor.constraint(equalTo: tableContainer.bottomAnchor, constant: -1)
        ])

        for sub in [usageScrollView, speedScrollView] {
            sub.translatesAutoresizingMaskIntoConstraints = false
            tableClipView.addSubview(sub)
            NSLayoutConstraint.activate([
                sub.topAnchor.constraint(equalTo: tableClipView.topAnchor),
                sub.leadingAnchor.constraint(equalTo: tableClipView.leadingAnchor),
                sub.trailingAnchor.constraint(equalTo: tableClipView.trailingAnchor),
                sub.bottomAnchor.constraint(equalTo: tableClipView.bottomAnchor)
            ])
        }
        tableClipView.addSubview(emptyTableLabel)
        NSLayoutConstraint.activate([
            emptyTableLabel.centerXAnchor.constraint(equalTo: tableClipView.centerXAnchor),
            emptyTableLabel.centerYAnchor.constraint(equalTo: tableClipView.centerYAnchor),
            emptyTableLabel.leadingAnchor.constraint(greaterThanOrEqualTo: tableClipView.leadingAnchor, constant: 16),
            emptyTableLabel.trailingAnchor.constraint(lessThanOrEqualTo: tableClipView.trailingAnchor, constant: -16)
        ])

        rowCountLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        rowCountLabel.textColor = .secondaryLabelColor
        rowCountLabel.setContentHuggingPriority(.required, for: .horizontal)

        loadMoreButton.bezelStyle = .rounded
        loadMoreButton.controlSize = .small
        loadMoreButton.target = self
        loadMoreButton.action = #selector(loadMoreClicked(_:))
        loadMoreButton.isHidden = true

        // Row 1: Primary navigation
        let loadingStack = NSStackView(views: [loadingIndicator, loadingLabel])
        loadingStack.orientation = .horizontal
        loadingStack.alignment = .centerY
        loadingStack.spacing = 4

        let topNavRow = NSStackView(views: [pageControl, loadingStack, NSView(), exportStatusLabel, rangeControl, exportButton])
        topNavRow.orientation = .horizontal
        topNavRow.alignment = .centerY
        topNavRow.spacing = 10

        // Row 2: Compact filters & chart controls
        let filterRow = NSStackView(views: [toolPopup, projectPopup, modelPopup, basisPopup, NSView(), usageChartModeControl, speedMetricControl])
        filterRow.orientation = .horizontal
        filterRow.alignment = .centerY
        filterRow.spacing = 8

        // Row 5: Sub-view switch & row count / pagination
        let subViewRow = NSStackView(views: [usageSubViewControl, speedSubViewControl, NSView(), rowCountLabel, loadMoreButton])
        subViewRow.orientation = .horizontal
        subViewRow.alignment = .centerY
        subViewRow.spacing = 8

        let root = NSStackView(views: [topNavRow, filterRow, kpiStrip, basisSummaryView, chartContainer, subViewRow, tableContainer])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 10
        root.translatesAutoresizingMaskIntoConstraints = false

        guard let content = window?.contentView else { return }
        content.addSubview(root)

        for item in [topNavRow, filterRow, kpiStrip, basisSummaryView, chartContainer, subViewRow, tableContainer] {
            item.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        }

        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),

            toolPopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 108),
            toolPopup.widthAnchor.constraint(lessThanOrEqualToConstant: 156),
            projectPopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 116),
            projectPopup.widthAnchor.constraint(lessThanOrEqualToConstant: 184),
            modelPopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 126),
            modelPopup.widthAnchor.constraint(lessThanOrEqualToConstant: 212),
            basisPopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 116),
            basisPopup.widthAnchor.constraint(lessThanOrEqualToConstant: 156),

            chartContainer.heightAnchor.constraint(equalToConstant: 214),
            tableContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 180)
        ])

        syncVisibilityForCurrentSelection()
    }

    private func configureExportButton() {
        exportButton.pullsDown = true
        exportButton.bezelStyle = .rounded
        exportButton.controlSize = .regular
        exportButton.font = .systemFont(ofSize: 12)
        exportButton.imagePosition = .imageLeading
        exportButton.autoenablesItems = false
        exportButton.toolTip = L10n.text("Export")
        exportButton.setAccessibilityLabel(L10n.text("Export"))
        exportButton.setContentHuggingPriority(.required, for: .horizontal)
        exportButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        let menu = NSMenu(title: L10n.text("Export"))
        menu.autoenablesItems = false

        let titleItem = NSMenuItem(title: L10n.text("Export"), action: nil, keyEquivalent: "")
        if let symbol = NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: L10n.text("Export")) {
            let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
            let configured = symbol.withSymbolConfiguration(config) ?? symbol
            configured.isTemplate = true
            titleItem.image = configured
        }
        menu.addItem(titleItem)

        let csvItem = NSMenuItem(title: L10n.text("Export CSV…"), action: #selector(exportCSVClicked(_:)), keyEquivalent: "")
        csvItem.target = self
        menu.addItem(csvItem)

        let jsonItem = NSMenuItem(title: L10n.text("Export JSON…"), action: #selector(exportJSONClicked(_:)), keyEquivalent: "")
        jsonItem.target = self
        menu.addItem(jsonItem)

        let markdownItem = NSMenuItem(title: L10n.text("Copy Markdown Summary"), action: #selector(copyMarkdownClicked(_:)), keyEquivalent: "")
        markdownItem.target = self
        menu.addItem(markdownItem)

        menu.addItem(.separator())

        let redactItem = NSMenuItem(
            title: L10n.text("Redact project paths (repo name only)"),
            action: #selector(toggleRedactProjectPaths(_:)),
            keyEquivalent: ""
        )
        redactItem.target = self
        redactItem.state = exportRedactProjectPaths ? .on : .off
        menu.addItem(redactItem)
        self.redactProjectPathsMenuItem = redactItem

        exportButton.menu = menu
    }

    private func configureTableView(_ tableView: NSTableView) {
        tableView.style = .plain
        tableView.rowHeight = 25
        tableView.intercellSpacing = NSSize(width: 6, height: 2)
        tableView.headerView = NSTableHeaderView()
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.allowsColumnReordering = false
        tableView.allowsMultipleSelection = false
        tableView.backgroundColor = .clear
        tableView.dataSource = self
        tableView.delegate = self
    }

    private func configureScrollView(_ scrollView: NSScrollView, documentView: NSTableView) {
        scrollView.documentView = documentView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.contentView.postsBoundsChangedNotifications = true
        let observer = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
            queue: .main
        ) { [weak self, weak scrollView] _ in
            guard let self, let scrollView else { return }
            self.handleScrollBoundsChanged(scrollView)
        }
        scrollObservers.append(observer)
    }

    private func handleScrollBoundsChanged(_ scrollView: NSScrollView) {
        guard !isLoading, !isLoadingMore else { return }
        if scrollView === usageScrollView {
            guard selectedPage == .usage, selectedUsageSubView == .calls, usageHasMore else { return }
        } else if scrollView === speedScrollView {
            guard selectedPage == .speed, selectedSpeedSubView == .samples, speedHasMore else { return }
        } else {
            return
        }
        guard let documentView = scrollView.documentView else { return }
        let visibleMaxY = scrollView.contentView.bounds.maxY
        let docHeight = documentView.bounds.height
        if docHeight > 0 && visibleMaxY >= docHeight - 100 {
            loadMore()
        }
    }

    // MARK: - Public Contract

    func configure(page: HistoryPage? = nil,
                   range: HistoryRange? = nil,
                   source: SourceMode? = nil,
                   resetModel: Bool = false) {
        if let page {
            pageControl.selectedSegment = page.rawValue
        }
        if let range {
            rangeControl.selectedSegment = range.rawValue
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
        if resetModel {
            if modelPopup.numberOfItems > 0 {
                modelPopup.selectItem(at: 0)
            }
            if projectPopup.numberOfItems > 0 {
                projectPopup.selectItem(at: 0)
            }
        }
        reload()
    }

    func open(page: HistoryPage? = nil,
              range: HistoryRange? = nil,
              source: SourceMode? = nil,
              resetModel: Bool = false,
              sender: Any? = nil) {
        if page != nil || range != nil || source != nil || resetModel {
            configure(page: page, range: range, source: source, resetModel: resetModel)
        } else {
            reload()
        }
        NSApp?.activate(ignoringOtherApps: true)
        showWindow(sender)
        window?.makeKeyAndOrderFront(sender)
    }

    func selectUsageChartMode(_ mode: UsageChartMode) {
        usageChartModeControl.selectedSegment = mode.rawValue
        usageChartModeChanged(usageChartModeControl)
    }

    func selectSpeedMetric(_ metric: SpeedChartMetric) {
        speedMetricControl.selectedSegment = metric.rawValue
        speedMetricChanged(speedMetricControl)
    }

    func selectUsageSubView(_ subView: UsageSubView) {
        usageSubViewControl.selectedSegment = subView.rawValue
        usageSubViewChanged(usageSubViewControl)
    }

    func selectSpeedSubView(_ subView: SpeedSubView) {
        speedSubViewControl.selectedSegment = subView.rawValue
        speedSubViewChanged(speedSubViewControl)
    }

    func selectProjectFilter(_ filter: UsageProjectFilter) {
        switch filter {
        case .all:
            if projectPopup.numberOfItems > 0 {
                projectPopup.selectItem(at: 0)
            }
        case .project(let raw):
            let normalized = ProjectPathNormalizer.normalize(raw) ?? raw
            if let index = displayedProjects.firstIndex(of: normalized) {
                projectPopup.selectItem(at: index + 1)
            } else {
                let expanded = displayedProjects + [normalized]
                applyProjects(expanded, hasUnclassified: hasUnclassifiedProjects, selected: .project(normalized))
            }
        case .unclassified:
            if hasUnclassifiedProjects {
                projectPopup.selectItem(at: displayedProjects.count + 1)
            } else {
                applyProjects(displayedProjects, hasUnclassified: true, selected: .unclassified)
            }
        }
        reload()
    }

    func triggerExportCSV(completion: (() -> Void)? = nil) {
        performExport(.csv, completion: completion)
    }

    func triggerExportJSON(completion: (() -> Void)? = nil) {
        performExport(.json, completion: completion)
    }

    func triggerCopyMarkdownSummary(completion: (() -> Void)? = nil) {
        performExport(.markdown, completion: completion)
    }

    // MARK: - Actions

    @objc private func pageChanged(_ sender: Any?) {
        reload()
    }

    @objc private func filterChanged(_ sender: Any?) {
        reload()
    }

    @objc private func usageChartModeChanged(_ sender: Any?) {
        syncVisibilityForCurrentSelection()
        reload()
    }

    @objc private func speedMetricChanged(_ sender: Any?) {
        speedTrendChart.update(points: speedDailyPoints, range: activeRange, metric: selectedSpeedMetric)
        chartContainer.legendView.items = speedTrendChart.legendItems
    }

    @objc private func usageSubViewChanged(_ sender: Any?) {
        rebuildUsageColumns(for: selectedUsageSubView)
        reload()
    }

    @objc private func speedSubViewChanged(_ sender: Any?) {
        rebuildSpeedColumns(for: selectedSpeedSubView)
        reload()
    }

    @objc private func loadMoreClicked(_ sender: Any?) {
        loadMore()
    }

    @objc private func exportCSVClicked(_ sender: Any?) {
        triggerExportCSV()
    }

    @objc private func exportJSONClicked(_ sender: Any?) {
        triggerExportJSON()
    }

    @objc private func copyMarkdownClicked(_ sender: Any?) {
        triggerCopyMarkdownSummary()
    }

    @objc private func toggleRedactProjectPaths(_ sender: Any?) {
        exportRedactProjectPaths = !exportRedactProjectPaths
    }

    // MARK: - Export

    private enum ExportActionKind {
        case csv
        case json
        case markdown
    }

    private enum ExportOutcome {
        case file(suggestedName: String, ext: String, data: Data)
        case markdown(String)
        case failure(Error)
    }

    private func performExport(_ kind: ExportActionKind, completion: (() -> Void)? = nil) {
        let page = selectedPage
        let range = selectedRange
        let exportRange = range.exportDateRange
        let sources: Set<SourceMode>? = selectedSource.map { [$0] }
        let model = selectedModel
        let projectFilter = selectedProjectFilter
        let basis = selectedBasisFilter.bases
        let from = range.from()
        let redact = exportRedactProjectPaths
        let pricingProvider = self.pricingCatalogProvider
        let pageSlug = page == .usage ? "usage" : "speed"

        isExporting = true
        store.readAsync({ store -> ExportOutcome in
            let options = HistoryExportOptions(redactProjectPaths: redact)
            let usageQuery = UsageQuery(
                sources: sources,
                from: from,
                to: nil,
                model: model,
                projectFilter: projectFilter
            )
            let speedQuery = SpeedHistoryQuery(
                sources: sources,
                from: from,
                to: nil,
                model: model,
                basis: basis
            )

            switch kind {
            case .csv:
                let csv: String
                if page == .usage {
                    let pricing = pricingProvider()
                    csv = HistoryExporter.exportUsageCSV(store: store, query: usageQuery, pricing: pricing, options: options)
                } else {
                    csv = HistoryExporter.exportSpeedCSV(store: store, query: speedQuery, options: options)
                }
                return .file(
                    suggestedName: "tokspeed-\(pageSlug)-\(exportRange.cliName).csv",
                    ext: "csv",
                    data: Data(csv.utf8)
                )

            case .json:
                do {
                    let data: Data
                    if page == .usage {
                        let pricing = pricingProvider()
                        data = try HistoryExporter.exportUsageJSON(
                            store: store,
                            query: usageQuery,
                            range: exportRange,
                            pricing: pricing,
                            options: options,
                            includeRecords: true
                        )
                    } else {
                        data = try HistoryExporter.exportSpeedJSON(
                            store: store,
                            query: speedQuery,
                            range: exportRange,
                            options: options,
                            includeSamples: true
                        )
                    }
                    return .file(
                        suggestedName: "tokspeed-\(pageSlug)-\(exportRange.cliName).json",
                        ext: "json",
                        data: data
                    )
                } catch {
                    return .failure(error)
                }

            case .markdown:
                let text: String
                if page == .usage {
                    let pricing = pricingProvider()
                    text = HistoryExporter.exportUsageMarkdown(
                        store: store,
                        query: usageQuery,
                        range: exportRange,
                        pricing: pricing,
                        options: options
                    )
                } else {
                    text = HistoryExporter.exportSpeedMarkdown(
                        store: store,
                        query: speedQuery,
                        range: exportRange,
                        options: options
                    )
                }
                return .markdown(text)
            }
        }, completion: { [weak self] outcome in
            guard let self else {
                completion?()
                return
            }
            self.isExporting = false
            switch outcome {
            case .file(let suggestedName, let ext, let data):
                if let handler = self.saveExportFile {
                    handler(suggestedName, ext, data)
                } else {
                    self.presentSavePanel(suggestedName: suggestedName, contentTypeExtension: ext, data: data)
                }
            case .markdown(let text):
                if let handler = self.copyExportText {
                    handler(text)
                } else {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(text, forType: .string)
                }
                self.flashExportStatus(L10n.text("Copied"))
            case .failure(let error):
                self.presentExportError(error)
            }
            completion?()
        })
    }

    private func presentSavePanel(suggestedName: String, contentTypeExtension: String, data: Data) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggestedName
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        if let contentType = UTType(filenameExtension: contentTypeExtension) {
            panel.allowedContentTypes = [contentType]
        }

        let handleResponse: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try data.write(to: url, options: .atomic)
            } catch {
                self?.presentExportError(error)
            }
        }

        if let window = self.window {
            panel.beginSheetModal(for: window, completionHandler: handleResponse)
        } else {
            panel.begin(completionHandler: handleResponse)
        }
    }

    private func presentExportError(_ error: Error) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.text("Export failed")
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: L10n.text("OK"))
        if let window = self.window {
            alert.beginSheetModal(for: window, completionHandler: nil)
        } else {
            alert.runModal()
        }
    }

    private func flashExportStatus(_ text: String) {
        exportStatusHideWorkItem?.cancel()
        exportStatusLabel.stringValue = text
        exportStatusLabel.isHidden = false
        let work = DispatchWorkItem { [weak self] in
            self?.exportStatusLabel.isHidden = true
        }
        exportStatusHideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: work)
    }

    // MARK: - Async Reload & Pagination

    func reload() {
        reloadCount += 1
        syncVisibilityForCurrentSelection()

        let page = selectedPage
        let range = selectedRange
        let currentSource = selectedSource
        let sources: Set<SourceMode>? = currentSource.map { [$0] }
        let requestedProjectFilter = self.selectedProjectFilter
        let selectedModel = self.selectedModel
        let from = range.from()
        let basisFilter = selectedBasisFilter
        let chartMode = selectedUsageChartMode
        let usageSubView = selectedUsageSubView
        let speedSubView = selectedSpeedSubView
        let currentUsageCallSort = usageCallSort
        let currentSpeedCompSort = speedComparisonSort
        let currentSpeedSampleSort = speedSampleSort
        let pricingProvider = self.pricingCatalogProvider

        let generation = nextReloadGeneration()
        setLoadingState(true)
        isLoadingMore = false

        let isCancelled: () -> Bool = { [weak self] in
            guard let self else { return true }
            return self.currentReloadGeneration() != generation
        }

        if page == .usage {
            store.readAsync(isCancelled: isCancelled, { store -> UsageLoadPayload in
                let available = store.availableSources().all
                let pricing = pricingProvider()

                let allProjectsInRange = store.distinctUsageProjects(sources: sources, from: from, to: nil, model: nil)
                let provisionalProjectFilter: UsageProjectFilter
                switch requestedProjectFilter {
                case .all:
                    provisionalProjectFilter = .all
                case .project(let path):
                    provisionalProjectFilter = allProjectsInRange.projects.contains(path) ? .project(path) : .all
                case .unclassified:
                    provisionalProjectFilter = allProjectsInRange.hasUnclassified ? .unclassified : .all
                }

                let models = store.distinctUsageModels(
                    sources: sources,
                    from: from,
                    to: nil,
                    projectFilter: provisionalProjectFilter
                )
                let effectiveModel = selectedModel.flatMap { models.contains($0) ? $0 : nil }

                let projectsResult: (projects: [String], hasUnclassified: Bool)
                if let effectiveModel {
                    projectsResult = store.distinctUsageProjects(
                        sources: sources,
                        from: from,
                        to: nil,
                        model: effectiveModel
                    )
                } else {
                    projectsResult = allProjectsInRange
                }

                let effectiveProjectFilter: UsageProjectFilter
                switch provisionalProjectFilter {
                case .all:
                    effectiveProjectFilter = .all
                case .project(let path):
                    effectiveProjectFilter = projectsResult.projects.contains(path) ? .project(path) : .all
                case .unclassified:
                    effectiveProjectFilter = projectsResult.hasUnclassified ? .unclassified : .all
                }

                let query = UsageQuery(
                    sources: sources,
                    from: from,
                    to: nil,
                    model: effectiveModel,
                    projectFilter: effectiveProjectFilter
                )
                let summary = store.usageSummary(query: query)
                let costSummary = pricing.summarize(
                    costGroups: store.usageCostGroups(query: query, groupBy: .none)
                )

                let breakdown: [UsageDailySeriesPoint]
                let daily: [UsageDailyPoint]
                switch chartMode {
                case .byTool:
                    breakdown = store.usageDailyBreakdown(query: query, groupBy: .source)
                    daily = usageSubView == .byDay ? store.usageDaily(query: query) : []
                case .byModel:
                    breakdown = store.usageDailyBreakdown(query: query, groupBy: .model)
                    daily = usageSubView == .byDay ? store.usageDaily(query: query) : []
                case .heatmap:
                    breakdown = []
                    daily = store.usageDaily(query: query)
                }

                let callsPage: HistoryPageResult<UsageBucket>?
                let bySource: [UsageSourceSummary]?
                let byProject: [UsageProjectSummary]?
                let costBySource: [String: CostEstimateSummary]
                let costByProject: [String: CostEstimateSummary]
                let costByDay: [String: CostEstimateSummary]
                switch usageSubView {
                case .calls:
                    callsPage = store.usagePage(query: query, sort: currentUsageCallSort,
                                                page: HistoryPageRequest(limit: Self.pageSize, offset: 0))
                    bySource = nil
                    byProject = nil
                    costBySource = [:]
                    costByProject = [:]
                    costByDay = [:]
                case .bySource:
                    callsPage = nil
                    bySource = store.usageBySource(query: query)
                    byProject = nil
                    costBySource = pricing.summarizeByGroup(
                        costGroups: store.usageCostGroups(query: query, groupBy: .source)
                    )
                    costByProject = [:]
                    costByDay = [:]
                case .byProject:
                    callsPage = nil
                    bySource = nil
                    byProject = store.usageByProject(query: query)
                    costBySource = [:]
                    costByProject = pricing.summarizeByGroup(
                        costGroups: store.usageCostGroups(query: query, groupBy: .project)
                    )
                    costByDay = [:]
                case .byDay:
                    callsPage = nil
                    bySource = nil
                    byProject = nil
                    costBySource = [:]
                    costByProject = [:]
                    costByDay = pricing.summarizeByGroup(
                        costGroups: store.usageCostGroups(query: query, groupBy: .day)
                    )
                }

                return UsageLoadPayload(
                    availableSources: available,
                    projects: projectsResult.projects,
                    hasUnclassifiedProjects: projectsResult.hasUnclassified,
                    effectiveProjectFilter: effectiveProjectFilter,
                    models: models,
                    effectiveModel: effectiveModel,
                    query: query,
                    pricing: pricing,
                    summary: summary,
                    costSummary: costSummary,
                    breakdown: breakdown,
                    daily: daily,
                    callsPage: callsPage,
                    bySource: bySource,
                    byProject: byProject,
                    costBySource: costBySource,
                    costByProject: costByProject,
                    costByDay: costByDay,
                    range: range,
                    chartMode: chartMode,
                    subView: usageSubView
                )
            }, completion: { [weak self] payload in
                guard let self, self.currentReloadGeneration() == generation else { return }
                self.setLoadingState(false)
                self.refreshDisplayedTools(availableInStore: payload.availableSources, keeping: currentSource)
                self.applyProjects(
                    payload.projects,
                    hasUnclassified: payload.hasUnclassifiedProjects,
                    selected: payload.effectiveProjectFilter
                )
                self.applyModels(payload.models, selected: payload.effectiveModel)
                self.applyUsagePayload(payload)
            })
        } else {
            store.readAsync(isCancelled: isCancelled, { store -> SpeedLoadPayload in
                let available = store.availableSources().all
                let models = store.distinctModels(sources: sources, from: from)
                let effectiveModel = selectedModel.flatMap { models.contains($0) ? $0 : nil }
                let query = SpeedHistoryQuery(sources: sources, from: from, to: nil, model: effectiveModel, basis: basisFilter.bases)
                let summary = store.speedSummary(query: query)
                let daily = store.speedDaily(query: query)

                let comparison: [SpeedComparisonRow]?
                let samplesPage: HistoryPageResult<SpeedHistorySample>?
                switch speedSubView {
                case .comparison:
                    comparison = store.speedComparison(query: query, sort: currentSpeedCompSort)
                    samplesPage = nil
                case .samples:
                    comparison = nil
                    samplesPage = store.speedPage(query: query, sort: currentSpeedSampleSort,
                                                  page: HistoryPageRequest(limit: Self.pageSize, offset: 0))
                case .byDay:
                    comparison = nil
                    samplesPage = nil
                }

                return SpeedLoadPayload(
                    availableSources: available,
                    models: models,
                    effectiveModel: effectiveModel,
                    query: query,
                    summary: summary,
                    daily: daily,
                    comparison: comparison,
                    samplesPage: samplesPage,
                    range: range,
                    basisFilter: basisFilter,
                    subView: speedSubView
                )
            }, completion: { [weak self] payload in
                guard let self, self.currentReloadGeneration() == generation else { return }
                self.setLoadingState(false)
                self.refreshDisplayedTools(availableInStore: payload.availableSources, keeping: currentSource)
                self.applyModels(payload.models, selected: payload.effectiveModel)
                self.applySpeedPayload(payload)
            })
        }
    }

    func loadMore() {
        guard !isLoading, !isLoadingMore else { return }
        let generation = currentReloadGeneration()
        let isCancelled: () -> Bool = { [weak self] in
            guard let self else { return true }
            return self.currentReloadGeneration() != generation
        }

        if selectedPage == .usage && selectedUsageSubView == .calls && usageHasMore {
            let query = activeUsageQuery
            let sort = usageCallSort
            let offset = usageCallRows.count
            isLoadingMore = true
            updatePaginationFooter()
            store.readAsync(isCancelled: isCancelled, { store in
                store.usagePage(query: query, sort: sort, page: HistoryPageRequest(limit: Self.pageSize, offset: offset))
            }, completion: { [weak self] result in
                guard let self, self.currentReloadGeneration() == generation else { return }
                self.isLoadingMore = false
                self.usageCallRows.append(contentsOf: result.items)
                self.callProjectDisplayLabels = ProjectPathNormalizer.displayLabels(
                    for: self.usageCallRows.compactMap(\.project)
                )
                self.usageHasMore = result.hasMore
                self.usageTableView.reloadData()
                self.updatePaginationFooter()
            })
        } else if selectedPage == .speed && selectedSpeedSubView == .samples && speedHasMore {
            let query = activeSpeedQuery
            let sort = speedSampleSort
            let offset = speedSampleRows.count
            isLoadingMore = true
            updatePaginationFooter()
            store.readAsync(isCancelled: isCancelled, { store in
                store.speedPage(query: query, sort: sort, page: HistoryPageRequest(limit: Self.pageSize, offset: offset))
            }, completion: { [weak self] result in
                guard let self, self.currentReloadGeneration() == generation else { return }
                self.isLoadingMore = false
                self.speedSampleRows.append(contentsOf: result.items)
                self.speedHasMore = result.hasMore
                self.speedTableView.reloadData()
                self.updatePaginationFooter()
            })
        }
    }

    private func setLoadingState(_ loading: Bool) {
        isLoading = loading
        loadingLabel.isHidden = !loading
        if loading {
            loadingIndicator.startAnimation(nil)
        } else {
            loadingIndicator.stopAnimation(nil)
        }
    }

    private func syncVisibilityForCurrentSelection() {
        let isSpeed = selectedPage == .speed
        projectPopup.isHidden = isSpeed
        basisPopup.isHidden = !isSpeed
        speedMetricControl.isHidden = !isSpeed
        usageChartModeControl.isHidden = isSpeed
        speedSubViewControl.isHidden = !isSpeed
        usageSubViewControl.isHidden = isSpeed
        speedScrollView.isHidden = !isSpeed
        usageScrollView.isHidden = isSpeed

        if isSpeed {
            usageBarChart.isHidden = true
            usageHeatmapChart.isHidden = true
            speedTrendChart.isHidden = false
            chartContainer.titleLabel.stringValue = L10n.text("Speed trend by basis")
            rebuildSpeedColumns(for: selectedSpeedSubView)
        } else {
            basisSummaryView.isHidden = true
            speedTrendChart.isHidden = true
            let isHeatmap = selectedUsageChartMode == .heatmap
            usageBarChart.isHidden = isHeatmap
            usageHeatmapChart.isHidden = !isHeatmap
            chartContainer.titleLabel.stringValue = isHeatmap
                ? L10n.text("Daily activity heatmap")
                : L10n.text("Daily token breakdown")
            rebuildUsageColumns(for: selectedUsageSubView)
        }
    }

    // MARK: - Filter Popups

    private func refreshDisplayedTools(availableInStore: Set<SourceMode>, keeping selected: SourceMode?) {
        var visible = (installedSourcesProvider?() ?? []).union(availableInStore)
        if let selected, selected != .auto {
            visible.insert(selected)
        }
        let filtered = SourceMode.allTools.filter { visible.contains($0) }
        applyTools(filtered, selected: selected)
    }

    private func applyTools(_ tools: [SourceMode], selected: SourceMode?) {
        guard tools != displayedTools || selectedSource != selected else { return }
        displayedTools = tools
        populateToolPopup(tools: tools, selected: selected)
    }

    private func populateToolPopup(tools: [SourceMode], selected: SourceMode?) {
        toolPopup.removeAllItems()
        toolPopup.addItem(withTitle: L10n.text("All tools"))
        for tool in tools {
            toolPopup.addItem(withTitle: tool.label)
            toolPopup.lastItem?.image = ProviderLogo.image(tool)
        }
        if let selected, let index = tools.firstIndex(of: selected) {
            toolPopup.selectItem(at: index + 1)
        } else {
            toolPopup.selectItem(at: 0)
        }
    }

    private func applyProjects(_ projects: [String],
                               hasUnclassified: Bool,
                               selected: UsageProjectFilter) {
        let labels = ProjectPathNormalizer.displayLabels(for: projects)
        let sortedProjects = projects.sorted { lhs, rhs in
            let l = labels[lhs] ?? lhs
            let r = labels[rhs] ?? rhs
            let cmp = l.localizedCaseInsensitiveCompare(r)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return lhs < rhs
        }
        displayedProjects = sortedProjects
        hasUnclassifiedProjects = hasUnclassified
        populateProjectPopup(
            projects: sortedProjects,
            labels: labels,
            hasUnclassified: hasUnclassified,
            selected: selected
        )
    }

    private func populateProjectPopup(projects: [String],
                                      labels: [String: String] = [:],
                                      hasUnclassified: Bool,
                                      selected: UsageProjectFilter) {
        let menu = projectPopup.menu ?? NSMenu()
        menu.removeAllItems()

        let allItem = NSMenuItem(title: L10n.text("All projects"), action: nil, keyEquivalent: "")
        menu.addItem(allItem)

        for path in projects {
            let title = labels[path] ?? ProjectPathNormalizer.redactedName(path) ?? path
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.toolTip = path
            menu.addItem(item)
        }

        if hasUnclassified {
            let unclassifiedItem = NSMenuItem(title: L10n.text("Unclassified"), action: nil, keyEquivalent: "")
            unclassifiedItem.toolTip = L10n.text("No project path recorded in local logs.")
            menu.addItem(unclassifiedItem)
        }

        projectPopup.menu = menu

        switch selected {
        case .all:
            projectPopup.selectItem(at: 0)
        case .project(let path):
            if let index = projects.firstIndex(of: path) {
                projectPopup.selectItem(at: index + 1)
            } else {
                projectPopup.selectItem(at: 0)
            }
        case .unclassified:
            if hasUnclassified {
                projectPopup.selectItem(at: projects.count + 1)
            } else {
                projectPopup.selectItem(at: 0)
            }
        }
    }

    private func applyModels(_ models: [String], selected: String?) {
        modelPopup.removeAllItems()
        modelPopup.addItem(withTitle: L10n.text("All models"))
        modelPopup.addItems(withTitles: models)
        if let selected, let index = models.firstIndex(of: selected) {
            modelPopup.selectItem(at: index + 1)
        } else {
            modelPopup.selectItem(at: 0)
        }
    }

    // MARK: - Apply Payloads

    private func applyUsagePayload(_ payload: UsageLoadPayload) {
        activeUsageQuery = payload.query
        activeRange = payload.range
        activePricingCatalog = payload.pricing
        usageSummary = payload.summary
        usageCostSummary = payload.costSummary
        usageSourceCosts = payload.costBySource
        usageProjectCosts = payload.costByProject
        usageDayCosts = payload.costByDay

        updateUsageKPICards(payload.summary, cost: payload.costSummary, pricing: payload.pricing)
        basisSummaryView.isHidden = true

        let hasFilters = payload.query.sources != nil
            || payload.query.model != nil
            || payload.query.projectFilter != .all
        let emptyChartMsg = hasFilters
            ? L10n.text("No matching records")
            : L10n.text("Local usage appears here after the collectors run")
        usageBarChart.emptyMessage = emptyChartMsg
        usageHeatmapChart.emptyMessage = emptyChartMsg

        switch payload.chartMode {
        case .byTool:
            usageBarChart.update(points: payload.breakdown, groupBy: .source, range: payload.range)
            chartContainer.legendView.items = usageBarChart.legendItems
        case .byModel:
            usageBarChart.update(points: payload.breakdown, groupBy: .model, range: payload.range)
            chartContainer.legendView.items = usageBarChart.legendItems
        case .heatmap:
            usageHeatmapChart.update(points: payload.daily, range: payload.range)
            chartContainer.legendView.items = []
        }

        rebuildUsageColumns(for: payload.subView)
        switch payload.subView {
        case .calls:
            usageCallRows = payload.callsPage?.items ?? []
            callProjectDisplayLabels = ProjectPathNormalizer.displayLabels(
                for: usageCallRows.compactMap(\.project)
            )
            usageHasMore = payload.callsPage?.hasMore ?? false
        case .bySource:
            usageSourceRows = sortedUsageSources(payload.bySource ?? [])
            usageHasMore = false
        case .byProject:
            let rows = payload.byProject ?? []
            projectRowDisplayLabels = ProjectPathNormalizer.displayLabels(
                for: rows.compactMap(\.project)
            )
            usageProjectRows = sortedUsageProjects(rows)
            usageHasMore = false
        case .byDay:
            usageDayRows = sortedUsageDays(payload.daily)
            usageHasMore = false
        }
        usageTableView.reloadData()
        updateEmptyTableLabel(hasFilters: hasFilters)
        updatePaginationFooter()
    }

    private func applySpeedPayload(_ payload: SpeedLoadPayload) {
        activeSpeedQuery = payload.query
        activeRange = payload.range
        speedSummary = payload.summary
        speedDailyPoints = payload.daily

        updateSpeedKPICards(payload.summary, basisFilter: payload.basisFilter)
        if payload.basisFilter == .all && payload.summary.byBasisGroup.count > 1 {
            basisSummaryView.update(byBasisGroup: payload.summary.byBasisGroup)
        } else {
            basisSummaryView.isHidden = true
        }

        let hasFilters = payload.query.sources != nil || payload.query.model != nil || payload.query.basis != nil
        speedTrendChart.emptyMessage = hasFilters
            ? L10n.text("No matching records")
            : L10n.text("No history samples yet")
        speedTrendChart.update(points: payload.daily, range: payload.range, metric: selectedSpeedMetric)
        chartContainer.legendView.items = speedTrendChart.legendItems

        rebuildSpeedColumns(for: payload.subView)
        switch payload.subView {
        case .comparison:
            speedComparisonRows = payload.comparison ?? []
            speedHasMore = false
        case .samples:
            speedSampleRows = payload.samplesPage?.items ?? []
            speedHasMore = payload.samplesPage?.hasMore ?? false
        case .byDay:
            speedDayRows = sortedSpeedDays(payload.daily)
            speedHasMore = false
        }
        speedTableView.reloadData()
        updateEmptyTableLabel(hasFilters: hasFilters)
        updatePaginationFooter()
    }

    private func updateUsageKPICards(_ summary: UsageSummary,
                                     cost: CostEstimateSummary,
                                     pricing: PricingCatalog) {
        let totalValue = summary.count > 0 ? Fmt.compact(summary.total) : "—"
        let totalSub = summary.count > 0
            ? L10n.text("%@ calls", Fmt.compact(Int64(summary.count)))
            : L10n.text("No data")
        let totalTip = [
            L10n.text("Total: %@", Fmt.int(summary.total)),
            L10n.text("Calls: %d", summary.count)
        ].joined(separator: "\n")

        let inputCompact = summary.input.map { Fmt.compact($0) } ?? "—"
        let outputCompact = Fmt.compact(summary.output)
        let inOutValue = summary.count > 0 ? "\(inputCompact) / \(outputCompact)" : "—"
        let inOutSub: String
        if summary.count == 0 {
            inOutSub = L10n.text("No data")
        } else if summary.input == nil {
            inOutSub = L10n.text("Input: missing")
        } else if summary.inputReportedCount < summary.count {
            inOutSub = L10n.text("%@ / %@ reported",
                                 Fmt.compact(Int64(summary.inputReportedCount)),
                                 Fmt.compact(Int64(summary.count)))
        } else {
            inOutSub = L10n.text("In / Out tokens")
        }
        let inOutTip = [
            summary.input.map { L10n.text("Input: %@", Fmt.int($0)) } ?? L10n.text("Input: missing"),
            L10n.text("Output: %@", Fmt.int(summary.output))
        ].joined(separator: "\n")

        let cacheValue = summary.cacheHitRate.map { Fmt.percent($0) } ?? "—"
        let cacheSub: String
        if summary.count == 0 {
            cacheSub = L10n.text("No data")
        } else if let cached = summary.cachedInput {
            cacheSub = L10n.text("Cached: %@", Fmt.compact(cached))
        } else {
            cacheSub = L10n.text("Cached: missing")
        }
        var cacheTipLines: [String] = []
        if let cached = summary.cachedInput {
            cacheTipLines.append(L10n.text("Cached: %@", Fmt.int(cached)))
            cacheTipLines.append(L10n.text("%@ / %@ reported",
                                           Fmt.int(Int64(summary.cachedReportedCount)),
                                           Fmt.int(Int64(summary.count))))
            cacheTipLines.append(L10n.text("Cached tokens are shown separately and not added again to total."))
        } else {
            cacheTipLines.append(L10n.text("Cached: missing"))
        }

        let reasoningValue = summary.reasoningRate.map { Fmt.percent($0) } ?? "—"
        let reasoningSub: String
        if summary.count == 0 {
            reasoningSub = L10n.text("No data")
        } else if summary.reasoning > 0 {
            reasoningSub = L10n.text("Reasoning: %@", Fmt.compact(summary.reasoning))
        } else {
            reasoningSub = L10n.text("Not reported")
        }
        var reasoningTipLines: [String] = []
        if summary.reasoning > 0 {
            reasoningTipLines.append(L10n.text("Reasoning: %@", Fmt.int(summary.reasoning)))
            reasoningTipLines.append(L10n.text("%@ / %@ reported",
                                               Fmt.int(Int64(summary.reasoningPositiveRowCount)),
                                               Fmt.int(Int64(summary.count))))
            reasoningTipLines.append(L10n.text("Reasoning tokens are shown separately and not added again to total."))
        } else {
            reasoningTipLines.append(L10n.text("Not reported"))
        }

        let costValue: String
        let costMutedValue: Bool
        if summary.count == 0 {
            costValue = "—"
            costMutedValue = false
        } else if cost.pricedCount == 0 {
            costValue = L10n.text("Unpriced")
            costMutedValue = true
        } else {
            costValue = cost.formatted(using: pricing) ?? "—"
            costMutedValue = false
        }

        let costSub: String
        if summary.count == 0 {
            costSub = L10n.text("API equivalent")
        } else if cost.unpricedCount > 0 {
            costSub = L10n.text("%@ unpriced", Fmt.percent(cost.unpricedShare))
        } else {
            costSub = L10n.text("API equivalent")
        }

        var costTipLines: [String] = []
        if summary.count == 0 {
            costTipLines.append(L10n.text("No data"))
        } else {
            if let usd = cost.estimatedUSD {
                costTipLines.append(L10n.text("Est. API cost: %@", Self.formatExactCost(usd: usd, pricing: pricing)))
            } else {
                costTipLines.append(L10n.text("Est. API cost: %@", L10n.text("Unpriced")))
            }
            costTipLines.append(L10n.text(
                "Priced: %@ / %@",
                Fmt.int(Int64(cost.pricedCount)),
                Fmt.int(Int64(cost.totalCount))
            ))
            if cost.unpricedCount > 0 {
                costTipLines.append(L10n.text(
                    "Unpriced: %@ calls (%@ of tokens)",
                    Fmt.int(Int64(cost.unpricedCount)),
                    Fmt.percent(cost.unpricedShare)
                ))
            }
        }
        if pricing.currency == .cny {
            costTipLines.append(L10n.text(
                "Currency: %@ (1 USD = %@ %@)",
                pricing.currency.rawValue,
                Self.formatExchangeRate(pricing.exchangeRate),
                pricing.currency.rawValue
            ))
        }
        costTipLines.append(L10n.text("API-equivalent estimate using offline reference rates. Cached input uses cache-read pricing; unknown or local models are shown as Unpriced."))
        if let loadError = pricing.configLoadError, !loadError.isEmpty {
            costTipLines.append(L10n.text("Pricing config notice: %@", loadError))
        }

        kpiStrip.update([
            HistoryKPICardModel(title: L10n.text("Total tokens"), value: totalValue, subtitle: totalSub, tooltip: totalTip),
            HistoryKPICardModel(title: L10n.text("Input / Output"), value: inOutValue, subtitle: inOutSub, tooltip: inOutTip),
            HistoryKPICardModel(title: L10n.text("Cache hit rate"), value: cacheValue, subtitle: cacheSub, tooltip: cacheTipLines.joined(separator: "\n")),
            HistoryKPICardModel(title: L10n.text("Reasoning share"), value: reasoningValue, subtitle: reasoningSub, tooltip: reasoningTipLines.joined(separator: "\n")),
            HistoryKPICardModel(title: L10n.text("Est. API cost"), value: costValue, subtitle: costSub, tooltip: costTipLines.joined(separator: "\n"), mutedValue: costMutedValue)
        ])
    }

    private func updateSpeedKPICards(_ summary: SpeedHistorySummary, basisFilter: BasisFilter) {
        let activeGroups = SpeedBasisGroup.allCases.compactMap { summary.byBasisGroup[$0] }.filter { $0.count > 0 }
        let isMixedBases = basisFilter == .all && activeGroups.count > 1
        // Pick the dominant single basis when multiple bases coexist so median/P90
        // never blend incompatible measurement bases into one misleading headline number.
        let dominantGroup = activeGroups.max { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count < rhs.count }
            return lhs.group.rawValue > rhs.group.rawValue
        }

        let medianValue: String
        let medianSub: String
        let medianTip: String

        let p90Value: String
        let p90Sub: String
        let p90Tip: String

        if let dominant = dominantGroup {
            medianValue = Fmt.tps(dominant.median)
            p90Value = Fmt.tps(dominant.p90)
            if isMixedBases {
                medianSub = L10n.text("%@ (dominant)", dominant.group.label)
                p90Sub = L10n.text("%@ (dominant)", dominant.group.label)
                let perBasisMedianLines = activeGroups.map { group in
                    L10n.text("%@: %@ tok/s (P90 %@ · %@)",
                              group.group.label,
                              Fmt.tps(group.median),
                              Fmt.tps(group.p90),
                              L10n.text("%@ samples", Fmt.int(Int64(group.count))))
                }
                medianTip = (perBasisMedianLines + [L10n.text("Filter by basis to compare one measurement type")]).joined(separator: "\n")
                p90Tip = medianTip
            } else {
                medianSub = L10n.text("%@ · %@", dominant.group.label, L10n.text("Mean: %@ tok/s", Fmt.tps(dominant.mean)))
                p90Sub = dominant.group.label
                medianTip = [
                    L10n.text("Median: %@ tok/s", Fmt.tps(dominant.median)),
                    L10n.text("Mean: %@ tok/s", Fmt.tps(dominant.mean)),
                    L10n.text("Samples: %d", dominant.count)
                ].joined(separator: "\n")
                p90Tip = [
                    L10n.text("P90: %@ tok/s", Fmt.tps(dominant.p90)),
                    L10n.text("Samples: %d", dominant.count)
                ].joined(separator: "\n")
            }
        } else {
            medianValue = "—"
            medianSub = L10n.text("No data")
            medianTip = L10n.text("No history samples yet")
            p90Value = "—"
            p90Sub = L10n.text("No data")
            p90Tip = L10n.text("No history samples yet")
        }

        let ttftValue = summary.medianFirstToken.map(Fmt.secs) ?? "—"
        let ttftSub: String
        if summary.count == 0 {
            ttftSub = L10n.text("No data")
        } else if summary.firstTokenCount > 0 {
            ttftSub = L10n.text("%@ with TTFT", Fmt.compact(Int64(summary.firstTokenCount)))
        } else {
            ttftSub = L10n.text("Not reported")
        }
        let ttftTip = summary.medianFirstToken.map {
            [
                L10n.text("First token median: %@", Fmt.secs($0)),
                L10n.text("%@ / %@ reported", Fmt.int(Int64(summary.firstTokenCount)), Fmt.int(Int64(summary.count)))
            ].joined(separator: "\n")
        } ?? L10n.text("Not reported")

        let countValue = summary.count > 0 ? Fmt.compact(Int64(summary.count)) : "—"
        let countSub: String
        if summary.count == 0 {
            countSub = L10n.text("No data")
        } else if activeGroups.count > 1 {
            countSub = L10n.text("%@ bases", Fmt.int(Int64(activeGroups.count)))
        } else if let only = activeGroups.first {
            countSub = only.group.label
        } else {
            countSub = L10n.text("%@ samples", Fmt.compact(Int64(summary.count)))
        }
        var countTipLines = [L10n.text("Samples: %d", summary.count)]
        for group in activeGroups {
            countTipLines.append(L10n.text("%@ · %@", group.group.label, L10n.text("%@ samples", Fmt.int(Int64(group.count)))))
        }

        kpiStrip.update([
            HistoryKPICardModel(title: L10n.text("Median speed"), value: medianValue, unitSuffix: "tok/s", subtitle: medianSub, tooltip: medianTip),
            HistoryKPICardModel(title: L10n.text("P90 speed"), value: p90Value, unitSuffix: "tok/s", subtitle: p90Sub, tooltip: p90Tip),
            HistoryKPICardModel(title: L10n.text("First token (TTFT)"), value: ttftValue, subtitle: ttftSub, tooltip: ttftTip),
            HistoryKPICardModel(title: L10n.text("Valid samples"), value: countValue, subtitle: countSub, tooltip: countTipLines.joined(separator: "\n"))
        ])
    }

    private func updateEmptyTableLabel(hasFilters: Bool) {
        let count: Int
        if selectedPage == .usage {
            count = numberOfRows(in: usageTableView)
            emptyTableLabel.stringValue = hasFilters
                ? L10n.text("No matching records")
                : L10n.text("Local usage appears here after the collectors run")
        } else {
            count = numberOfRows(in: speedTableView)
            emptyTableLabel.stringValue = hasFilters
                ? L10n.text("No matching records")
                : L10n.text("No history samples yet")
        }
        emptyTableLabel.isHidden = count > 0
    }

    private func updatePaginationFooter() {
        let count: Int
        let hasMore: Bool
        if selectedPage == .usage {
            count = numberOfRows(in: usageTableView)
            hasMore = selectedUsageSubView == .calls && usageHasMore
        } else {
            count = numberOfRows(in: speedTableView)
            hasMore = selectedSpeedSubView == .samples && speedHasMore
        }

        if count == 0 {
            rowCountLabel.stringValue = ""
            loadMoreButton.isHidden = true
            return
        }
        if hasMore {
            rowCountLabel.stringValue = L10n.text("Showing %@ rows · more available", Fmt.int(Int64(count)))
            loadMoreButton.title = isLoadingMore ? L10n.text("Loading…") : L10n.text("Load more")
            loadMoreButton.isEnabled = !isLoadingMore
            loadMoreButton.isHidden = false
        } else {
            rowCountLabel.stringValue = L10n.text("Showing %@ rows", Fmt.int(Int64(count)))
            loadMoreButton.isHidden = true
        }
    }

    // MARK: - Table Column Configuration

    private func usageColumnSpecs(for subView: UsageSubView) -> [TableColumnSpec] {
        switch subView {
        case .calls:
            return [
                .init(id: "time", title: L10n.text("Time"), width: 114, minWidth: 96, alignment: .left, defaultAscending: false),
                .init(id: "source", title: L10n.text("Tool"), width: 96, minWidth: 74, alignment: .left, defaultAscending: true),
                .init(id: "project", title: L10n.text("Project"), width: 106, minWidth: 76, alignment: .left, defaultAscending: true),
                .init(id: "model", title: L10n.text("Model"), width: 134, minWidth: 92, alignment: .left, defaultAscending: true),
                .init(id: "input", title: L10n.text("Input"), width: 70, minWidth: 56, alignment: .right, defaultAscending: false),
                .init(id: "cached", title: L10n.text("Cached"), width: 70, minWidth: 56, alignment: .right, defaultAscending: false),
                .init(id: "output", title: L10n.text("Output"), width: 66, minWidth: 54, alignment: .right, defaultAscending: false),
                .init(id: "reasoning", title: L10n.text("Reasoning"), width: 70, minWidth: 54, alignment: .right, defaultAscending: false),
                .init(id: "total", title: L10n.text("Total"), width: 78, minWidth: 62, alignment: .right, defaultAscending: false),
                .init(id: "cost", title: L10n.text("Est. cost"), width: 82, minWidth: 66, alignment: .right, defaultAscending: false, sortable: false)
            ]
        case .bySource:
            return [
                .init(id: "source", title: L10n.text("Tool"), width: 128, minWidth: 94, alignment: .left, defaultAscending: true),
                .init(id: "calls", title: L10n.text("Calls"), width: 68, minWidth: 54, alignment: .right, defaultAscending: false),
                .init(id: "input", title: L10n.text("Input"), width: 92, minWidth: 68, alignment: .right, defaultAscending: false),
                .init(id: "cached", title: L10n.text("Cached"), width: 92, minWidth: 68, alignment: .right, defaultAscending: false),
                .init(id: "cacheHit", title: L10n.text("Cache hit"), width: 84, minWidth: 66, alignment: .right, defaultAscending: false),
                .init(id: "output", title: L10n.text("Output"), width: 88, minWidth: 66, alignment: .right, defaultAscending: false),
                .init(id: "reasoning", title: L10n.text("Reasoning"), width: 88, minWidth: 66, alignment: .right, defaultAscending: false),
                .init(id: "total", title: L10n.text("Total"), width: 100, minWidth: 74, alignment: .right, defaultAscending: false),
                .init(id: "cost", title: L10n.text("Est. cost"), width: 94, minWidth: 70, alignment: .right, defaultAscending: false)
            ]
        case .byProject:
            return [
                .init(id: "project", title: L10n.text("Project"), width: 152, minWidth: 104, alignment: .left, defaultAscending: true),
                .init(id: "calls", title: L10n.text("Calls"), width: 66, minWidth: 54, alignment: .right, defaultAscending: false),
                .init(id: "input", title: L10n.text("Input"), width: 90, minWidth: 66, alignment: .right, defaultAscending: false),
                .init(id: "cached", title: L10n.text("Cached"), width: 90, minWidth: 66, alignment: .right, defaultAscending: false),
                .init(id: "cacheHit", title: L10n.text("Cache hit"), width: 82, minWidth: 64, alignment: .right, defaultAscending: false),
                .init(id: "output", title: L10n.text("Output"), width: 86, minWidth: 64, alignment: .right, defaultAscending: false),
                .init(id: "reasoning", title: L10n.text("Reasoning"), width: 86, minWidth: 64, alignment: .right, defaultAscending: false),
                .init(id: "total", title: L10n.text("Total"), width: 98, minWidth: 72, alignment: .right, defaultAscending: false),
                .init(id: "cost", title: L10n.text("Est. cost"), width: 94, minWidth: 70, alignment: .right, defaultAscending: false)
            ]
        case .byDay:
            return [
                .init(id: "date", title: L10n.text("Date"), width: 130, minWidth: 96, alignment: .left, defaultAscending: false),
                .init(id: "calls", title: L10n.text("Calls"), width: 74, minWidth: 58, alignment: .right, defaultAscending: false),
                .init(id: "input", title: L10n.text("Input"), width: 102, minWidth: 72, alignment: .right, defaultAscending: false),
                .init(id: "cached", title: L10n.text("Cached"), width: 102, minWidth: 72, alignment: .right, defaultAscending: false),
                .init(id: "output", title: L10n.text("Output"), width: 98, minWidth: 70, alignment: .right, defaultAscending: false),
                .init(id: "reasoning", title: L10n.text("Reasoning"), width: 98, minWidth: 70, alignment: .right, defaultAscending: false),
                .init(id: "total", title: L10n.text("Total"), width: 110, minWidth: 78, alignment: .right, defaultAscending: false),
                .init(id: "cost", title: L10n.text("Est. cost"), width: 98, minWidth: 72, alignment: .right, defaultAscending: false)
            ]
        }
    }

    private func speedColumnSpecs(for subView: SpeedSubView) -> [TableColumnSpec] {
        switch subView {
        case .comparison:
            return [
                .init(id: "model", title: L10n.text("Model"), width: 186, minWidth: 120, alignment: .left, defaultAscending: true),
                .init(id: "source", title: L10n.text("Tool"), width: 112, minWidth: 88, alignment: .left, defaultAscending: true),
                .init(id: "basisGroup", title: L10n.text("Basis"), width: 106, minWidth: 84, alignment: .left, defaultAscending: true),
                .init(id: "count", title: L10n.text("Samples"), width: 76, minWidth: 60, alignment: .right, defaultAscending: false),
                .init(id: "median", title: L10n.text("Median"), width: 92, minWidth: 72, alignment: .right, defaultAscending: false),
                .init(id: "p90", title: L10n.text("P90"), width: 84, minWidth: 66, alignment: .right, defaultAscending: false),
                .init(id: "mean", title: L10n.text("Mean"), width: 84, minWidth: 66, alignment: .right, defaultAscending: false),
                .init(id: "firstToken", title: L10n.text("TTFT"), width: 82, minWidth: 64, alignment: .right, defaultAscending: true)
            ]
        case .samples:
            return [
                .init(id: "time", title: L10n.text("Time"), width: 132, minWidth: 108, alignment: .left, defaultAscending: false),
                .init(id: "source", title: L10n.text("Tool"), width: 108, minWidth: 84, alignment: .left, defaultAscending: true),
                .init(id: "model", title: L10n.text("Model"), width: 182, minWidth: 115, alignment: .left, defaultAscending: true),
                .init(id: "speed", title: L10n.text("Speed"), width: 96, minWidth: 74, alignment: .right, defaultAscending: false),
                .init(id: "basis", title: L10n.text("Basis"), width: 104, minWidth: 82, alignment: .left, defaultAscending: true),
                .init(id: "firstToken", title: L10n.text("TTFT"), width: 82, minWidth: 64, alignment: .right, defaultAscending: true),
                .init(id: "output", title: L10n.text("Output"), width: 84, minWidth: 64, alignment: .right, defaultAscending: false)
            ]
        case .byDay:
            return [
                .init(id: "date", title: L10n.text("Date"), width: 148, minWidth: 110, alignment: .left, defaultAscending: false),
                .init(id: "basisGroup", title: L10n.text("Basis"), width: 128, minWidth: 96, alignment: .left, defaultAscending: true),
                .init(id: "count", title: L10n.text("Samples"), width: 96, minWidth: 72, alignment: .right, defaultAscending: false),
                .init(id: "median", title: L10n.text("Median"), width: 118, minWidth: 84, alignment: .right, defaultAscending: false),
                .init(id: "mean", title: L10n.text("Mean"), width: 118, minWidth: 84, alignment: .right, defaultAscending: false),
                .init(id: "p90", title: L10n.text("P90"), width: 118, minWidth: 84, alignment: .right, defaultAscending: false)
            ]
        }
    }

    private func rebuildUsageColumns(for subView: UsageSubView) {
        if configuredUsageSubView != subView {
            configuredUsageSubView = subView
            applyColumns(usageColumnSpecs(for: subView), to: usageTableView)
        }
        let active: (key: String, ascending: Bool)
        switch subView {
        case .calls:
            active = (usageCallSort.column.rawValue, usageCallSort.direction == .ascending)
        case .bySource:
            active = (usageSourceSort.column, usageSourceSort.ascending)
        case .byProject:
            active = (usageProjectSort.column, usageProjectSort.ascending)
        case .byDay:
            active = (usageDaySort.column, usageDaySort.ascending)
        }
        syncSortDescriptor(key: active.key, ascending: active.ascending, on: usageTableView)
    }

    private func rebuildSpeedColumns(for subView: SpeedSubView) {
        if configuredSpeedSubView != subView {
            configuredSpeedSubView = subView
            applyColumns(speedColumnSpecs(for: subView), to: speedTableView)
        }
        let active: (key: String, ascending: Bool)
        switch subView {
        case .comparison:
            active = (speedComparisonSort.column.rawValue, speedComparisonSort.direction == .ascending)
        case .samples:
            active = (speedSampleSort.column.rawValue, speedSampleSort.direction == .ascending)
        case .byDay:
            active = (speedDaySort.column, speedDaySort.ascending)
        }
        syncSortDescriptor(key: active.key, ascending: active.ascending, on: speedTableView)
    }

    private func applyColumns(_ specs: [TableColumnSpec], to tableView: NSTableView) {
        for column in tableView.tableColumns {
            tableView.removeTableColumn(column)
        }
        for spec in specs {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(rawValue: spec.id))
            column.title = spec.title
            column.width = spec.width
            column.minWidth = spec.minWidth
            column.headerCell.alignment = spec.alignment
            column.sortDescriptorPrototype = spec.sortable
                ? NSSortDescriptor(key: spec.id, ascending: spec.defaultAscending)
                : nil
            tableView.addTableColumn(column)
        }
        tableView.sizeToFit()
    }

    private func syncSortDescriptor(key: String, ascending: Bool, on tableView: NSTableView) {
        isSyncingSortDescriptors = true
        tableView.sortDescriptors = [NSSortDescriptor(key: key, ascending: ascending)]
        isSyncingSortDescriptors = false
    }

    func toggleSort(columnIdentifier: String, for tableView: NSTableView) {
        guard let column = tableView.tableColumns.first(where: { $0.identifier.rawValue == columnIdentifier }),
              let prototype = column.sortDescriptorPrototype else { return }
        let current = tableView.sortDescriptors.first
        let nextAscending: Bool
        if current?.key == columnIdentifier {
            nextAscending = !(current?.ascending ?? prototype.ascending)
        } else {
            nextAscending = prototype.ascending
        }
        tableView.sortDescriptors = [NSSortDescriptor(key: columnIdentifier, ascending: nextAscending)]
    }

    // MARK: - Sorting (Memory Summaries)

    private func compareOptional<T: Comparable>(_ lhs: T?, _ rhs: T?, ascending: Bool) -> ComparisonResult {
        switch (lhs, rhs) {
        case (nil, nil): return .orderedSame
        case (nil, .some): return .orderedDescending // NULLS LAST
        case (.some, nil): return .orderedAscending  // NULLS LAST
        case let (a?, b?):
            if a == b { return .orderedSame }
            let asc = a < b
            return (ascending ? asc : !asc) ? .orderedAscending : .orderedDescending
        }
    }

    private func sortedUsageSources(_ rows: [UsageSourceSummary]) -> [UsageSourceSummary] {
        let (col, asc) = usageSourceSort
        return rows.sorted { lhs, rhs in
            let primary: ComparisonResult
            switch col {
            case "source":
                primary = compareOptional(lhs.source.label, rhs.source.label, ascending: asc)
            case "calls":
                primary = compareOptional(lhs.count, rhs.count, ascending: asc)
            case "input":
                primary = compareOptional(lhs.input, rhs.input, ascending: asc)
            case "cached":
                primary = compareOptional(lhs.cachedInput, rhs.cachedInput, ascending: asc)
            case "cacheHit":
                primary = compareOptional(lhs.cacheHitRate, rhs.cacheHitRate, ascending: asc)
            case "output":
                primary = compareOptional(lhs.output, rhs.output, ascending: asc)
            case "reasoning":
                let lr: Int64? = lhs.reasoning > 0 ? lhs.reasoning : nil
                let rr: Int64? = rhs.reasoning > 0 ? rhs.reasoning : nil
                primary = compareOptional(lr, rr, ascending: asc)
            case "cost":
                let lc = usageSourceCosts[lhs.source.rawValue]?.estimatedUSD
                let rc = usageSourceCosts[rhs.source.rawValue]?.estimatedUSD
                primary = compareOptional(lc, rc, ascending: asc)
            default:
                primary = compareOptional(lhs.total, rhs.total, ascending: asc)
            }
            if primary != .orderedSame { return primary == .orderedAscending }
            if lhs.total != rhs.total { return lhs.total > rhs.total }
            return lhs.source.rawValue < rhs.source.rawValue
        }
    }

    private func sortedUsageProjects(_ rows: [UsageProjectSummary]) -> [UsageProjectSummary] {
        let (col, asc) = usageProjectSort
        return rows.sorted { lhs, rhs in
            let primary: ComparisonResult
            switch col {
            case "project":
                let lLabel = lhs.project.map { (projectRowDisplayLabels[$0] ?? $0).lowercased() }
                let rLabel = rhs.project.map { (projectRowDisplayLabels[$0] ?? $0).lowercased() }
                primary = compareOptional(lLabel, rLabel, ascending: asc)
            case "calls":
                primary = compareOptional(lhs.count, rhs.count, ascending: asc)
            case "input":
                primary = compareOptional(lhs.input, rhs.input, ascending: asc)
            case "cached":
                primary = compareOptional(lhs.cachedInput, rhs.cachedInput, ascending: asc)
            case "cacheHit":
                primary = compareOptional(lhs.cacheHitRate, rhs.cacheHitRate, ascending: asc)
            case "output":
                primary = compareOptional(lhs.output, rhs.output, ascending: asc)
            case "reasoning":
                let lr: Int64? = lhs.reasoning > 0 ? lhs.reasoning : nil
                let rr: Int64? = rhs.reasoning > 0 ? rhs.reasoning : nil
                primary = compareOptional(lr, rr, ascending: asc)
            case "cost":
                let lc = usageProjectCosts[lhs.project ?? ""]?.estimatedUSD
                let rc = usageProjectCosts[rhs.project ?? ""]?.estimatedUSD
                primary = compareOptional(lc, rc, ascending: asc)
            default:
                primary = compareOptional(lhs.total, rhs.total, ascending: asc)
            }
            if primary != .orderedSame { return primary == .orderedAscending }
            if lhs.total != rhs.total { return lhs.total > rhs.total }
            switch (lhs.project, rhs.project) {
            case (nil, nil): return false
            case (nil, .some): return false
            case (.some, nil): return true
            case let (a?, b?): return a < b
            }
        }
    }

    private func sortedUsageDays(_ rows: [UsageDailyPoint]) -> [UsageDailyPoint] {
        let (col, asc) = usageDaySort
        return rows.sorted { lhs, rhs in
            let primary: ComparisonResult
            switch col {
            case "date":
                primary = compareOptional(lhs.dayKey, rhs.dayKey, ascending: asc)
            case "calls":
                primary = compareOptional(lhs.count, rhs.count, ascending: asc)
            case "input":
                primary = compareOptional(lhs.input, rhs.input, ascending: asc)
            case "cached":
                primary = compareOptional(lhs.cachedInput, rhs.cachedInput, ascending: asc)
            case "output":
                primary = compareOptional(lhs.output, rhs.output, ascending: asc)
            case "reasoning":
                let lr: Int64? = lhs.reasoning > 0 ? lhs.reasoning : nil
                let rr: Int64? = rhs.reasoning > 0 ? rhs.reasoning : nil
                primary = compareOptional(lr, rr, ascending: asc)
            case "cost":
                let lc = usageDayCosts[lhs.dayKey]?.estimatedUSD
                let rc = usageDayCosts[rhs.dayKey]?.estimatedUSD
                primary = compareOptional(lc, rc, ascending: asc)
            default:
                primary = compareOptional(lhs.total, rhs.total, ascending: asc)
            }
            if primary != .orderedSame { return primary == .orderedAscending }
            return lhs.dayKey > rhs.dayKey
        }
    }

    private func sortedSpeedDays(_ rows: [SpeedDailyPoint]) -> [SpeedDailyPoint] {
        let (col, asc) = speedDaySort
        func groupRank(_ g: SpeedBasisGroup) -> Int {
            switch g {
            case .streaming: return 0
            case .endToEnd: return 1
            case .wholeTurn: return 2
            }
        }
        return rows.sorted { lhs, rhs in
            let primary: ComparisonResult
            switch col {
            case "date":
                primary = compareOptional(lhs.dayKey, rhs.dayKey, ascending: asc)
            case "basisGroup":
                primary = compareOptional(groupRank(lhs.basisGroup), groupRank(rhs.basisGroup), ascending: asc)
            case "count":
                primary = compareOptional(lhs.count, rhs.count, ascending: asc)
            case "median":
                primary = compareOptional(lhs.median, rhs.median, ascending: asc)
            case "mean":
                primary = compareOptional(lhs.mean, rhs.mean, ascending: asc)
            default:
                primary = compareOptional(lhs.p90, rhs.p90, ascending: asc)
            }
            if primary != .orderedSame { return primary == .orderedAscending }
            if lhs.dayKey != rhs.dayKey { return lhs.dayKey > rhs.dayKey }
            return groupRank(lhs.basisGroup) < groupRank(rhs.basisGroup)
        }
    }

    // MARK: - NSTableViewDataSource

    func numberOfRows(in tableView: NSTableView) -> Int {
        if tableView === usageTableView {
            switch selectedUsageSubView {
            case .calls: return usageCallRows.count
            case .bySource: return usageSourceRows.count
            case .byProject: return usageProjectRows.count
            case .byDay: return usageDayRows.count
            }
        }
        switch selectedSpeedSubView {
        case .comparison: return speedComparisonRows.count
        case .samples: return speedSampleRows.count
        case .byDay: return speedDayRows.count
        }
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard !isSyncingSortDescriptors,
              let descriptor = tableView.sortDescriptors.first,
              let key = descriptor.key else { return }
        let ascending = descriptor.ascending
        let direction: SortDirection = ascending ? .ascending : .descending

        if tableView === usageTableView {
            switch selectedUsageSubView {
            case .calls:
                if let col = UsageSortColumn(rawValue: key) {
                    usageCallSort = UsageSort(column: col, direction: direction)
                    reload()
                }
            case .bySource:
                usageSourceSort = (key, ascending)
                usageSourceRows = sortedUsageSources(usageSourceRows)
                usageTableView.reloadData()
            case .byProject:
                usageProjectSort = (key, ascending)
                usageProjectRows = sortedUsageProjects(usageProjectRows)
                usageTableView.reloadData()
            case .byDay:
                usageDaySort = (key, ascending)
                usageDayRows = sortedUsageDays(usageDayRows)
                usageTableView.reloadData()
            }
        } else {
            switch selectedSpeedSubView {
            case .comparison:
                if let col = SpeedComparisonSortColumn(rawValue: key) {
                    speedComparisonSort = SpeedComparisonSort(column: col, direction: direction)
                    reload()
                }
            case .samples:
                if let col = SpeedSortColumn(rawValue: key) {
                    speedSampleSort = SpeedSort(column: col, direction: direction)
                    reload()
                }
            case .byDay:
                speedDaySort = (key, ascending)
                speedDayRows = sortedSpeedDays(speedDayRows)
                speedTableView.reloadData()
            }
        }
    }

    // MARK: - NSTableViewDelegate

    func cellText(tableView: NSTableView, columnIdentifier: String, row: Int) -> String {
        cellSpec(tableView: tableView, columnIdentifier: columnIdentifier, row: row)?.text ?? ""
    }

    func cellTooltip(tableView: NSTableView, columnIdentifier: String, row: Int) -> String? {
        cellSpec(tableView: tableView, columnIdentifier: columnIdentifier, row: row)?.tooltip
    }

    private func groupCostCellSpec(for cost: CostEstimateSummary) -> CellSpec {
        guard cost.totalCount > 0 else {
            return .init(text: "—", alignment: .right, monospaced: true,
                         emphasized: false, muted: true, dotColor: nil, tooltip: nil)
        }
        guard let usd = cost.estimatedUSD, let formatted = cost.formatted(using: activePricingCatalog) else {
            return .init(
                text: L10n.text("Unpriced"),
                alignment: .right,
                monospaced: false,
                emphasized: false,
                muted: true,
                dotColor: nil,
                tooltip: L10n.text("No matching API reference price for this model or local source.")
            )
        }
        let text = cost.unpricedCount > 0 ? "\(formatted)*" : formatted
        var tipLines = [
            L10n.text("Est. API cost: %@", Self.formatExactCost(usd: usd, pricing: activePricingCatalog)),
            L10n.text("Priced: %@ / %@", Fmt.int(Int64(cost.pricedCount)), Fmt.int(Int64(cost.totalCount)))
        ]
        if cost.unpricedCount > 0 {
            tipLines.append(L10n.text(
                "Unpriced: %@ calls (%@ of tokens)",
                Fmt.int(Int64(cost.unpricedCount)),
                Fmt.percent(cost.unpricedShare)
            ))
        }
        tipLines.append(L10n.text("API-equivalent estimate using offline reference rates. Cached input uses cache-read pricing; unknown or local models are shown as Unpriced."))
        return .init(
            text: text,
            alignment: .right,
            monospaced: true,
            emphasized: false,
            muted: false,
            dotColor: nil,
            tooltip: tipLines.joined(separator: "\n")
        )
    }

    private struct CellSpec {
        let text: String
        let alignment: NSTextAlignment
        let monospaced: Bool
        let emphasized: Bool
        let muted: Bool
        let dotColor: NSColor?
        let tooltip: String?
    }

    private func cellSpec(tableView: NSTableView, columnIdentifier: String, row: Int) -> CellSpec? {
        if tableView === usageTableView {
            switch selectedUsageSubView {
            case .calls:
                guard usageCallRows.indices.contains(row) else { return nil }
                let bucket = usageCallRows[row]
                switch columnIdentifier {
                case "time":
                    return .init(text: Self.timeFormatter.string(from: bucket.start), alignment: .left,
                                 monospaced: true, emphasized: false, muted: false, dotColor: nil, tooltip: nil)
                case "source":
                    return .init(text: bucket.source.label, alignment: .left, monospaced: false, emphasized: false,
                                 muted: false, dotColor: HistoryChartPalette.sourceColor(bucket.source), tooltip: nil)
                case "project":
                    if let project = bucket.project {
                        let label = callProjectDisplayLabels[project]
                            ?? ProjectPathNormalizer.redactedName(project)
                            ?? project
                        return .init(text: label, alignment: .left, monospaced: false, emphasized: false,
                                     muted: false, dotColor: nil, tooltip: project)
                    }
                    return .init(text: L10n.text("Unclassified"), alignment: .left, monospaced: false,
                                 emphasized: false, muted: true, dotColor: nil,
                                 tooltip: L10n.text("No project path recorded in local logs."))
                case "model":
                    let modelText = bucket.model.isEmpty ? "—" : bucket.model
                    return .init(text: modelText, alignment: .left, monospaced: false, emphasized: false,
                                 muted: bucket.model.isEmpty, dotColor: nil, tooltip: bucket.model.isEmpty ? nil : bucket.model)
                case "input":
                    let text = bucket.inputReported ? Fmt.int(bucket.input) : "—"
                    return .init(text: text, alignment: .right, monospaced: true, emphasized: false,
                                 muted: !bucket.inputReported, dotColor: nil,
                                 tooltip: bucket.inputReported ? nil : L10n.text("Missing"))
                case "cached":
                    let text = bucket.cachedInput.map(Fmt.int) ?? "—"
                    return .init(text: text, alignment: .right, monospaced: true, emphasized: false,
                                 muted: bucket.cachedInput == nil, dotColor: nil,
                                 tooltip: bucket.cachedInput == nil ? L10n.text("Missing") : nil)
                case "output":
                    return .init(text: Fmt.int(bucket.output), alignment: .right, monospaced: true,
                                 emphasized: false, muted: false, dotColor: nil, tooltip: nil)
                case "reasoning":
                    let hasReasoning = bucket.reasoning > 0
                    return .init(text: hasReasoning ? Fmt.int(bucket.reasoning) : "—", alignment: .right,
                                 monospaced: true, emphasized: false, muted: !hasReasoning, dotColor: nil,
                                 tooltip: hasReasoning ? nil : L10n.text("Not reported"))
                case "total":
                    return .init(text: Fmt.int(bucket.effectiveTotal), alignment: .right, monospaced: true,
                                 emphasized: true, muted: false, dotColor: nil, tooltip: nil)
                case "cost":
                    if let usd = activePricingCatalog.estimateUSD(for: bucket) {
                        let tip = [
                            L10n.text("Est. API cost: %@", Self.formatExactCost(usd: usd, pricing: activePricingCatalog)),
                            L10n.text("API-equivalent estimate using offline reference rates. Cached input uses cache-read pricing; unknown or local models are shown as Unpriced.")
                        ].joined(separator: "\n")
                        return .init(text: activePricingCatalog.formatUSD(usd), alignment: .right, monospaced: true,
                                     emphasized: false, muted: false, dotColor: nil, tooltip: tip)
                    }
                    return .init(text: L10n.text("Unpriced"), alignment: .right, monospaced: false,
                                 emphasized: false, muted: true, dotColor: nil,
                                 tooltip: L10n.text("No matching API reference price for this model or local source."))
                default:
                    return nil
                }

            case .bySource:
                guard usageSourceRows.indices.contains(row) else { return nil }
                let item = usageSourceRows[row]
                switch columnIdentifier {
                case "source":
                    return .init(text: item.source.label, alignment: .left, monospaced: false, emphasized: true,
                                 muted: false, dotColor: HistoryChartPalette.sourceColor(item.source), tooltip: nil)
                case "calls":
                    return .init(text: Fmt.int(Int64(item.count)), alignment: .right, monospaced: true,
                                 emphasized: false, muted: false, dotColor: nil, tooltip: nil)
                case "input":
                    let text = item.input.map(Fmt.int) ?? "—"
                    return .init(text: text, alignment: .right, monospaced: true, emphasized: false,
                                 muted: item.input == nil, dotColor: nil,
                                 tooltip: item.input == nil ? L10n.text("Missing") : nil)
                case "cached":
                    let text = item.cachedInput.map(Fmt.int) ?? "—"
                    return .init(text: text, alignment: .right, monospaced: true, emphasized: false,
                                 muted: item.cachedInput == nil, dotColor: nil,
                                 tooltip: item.cachedInput == nil ? L10n.text("Missing") : nil)
                case "cacheHit":
                    let text = item.cacheHitRate.map { Fmt.percent($0) } ?? "—"
                    return .init(text: text, alignment: .right, monospaced: true, emphasized: false,
                                 muted: item.cacheHitRate == nil, dotColor: nil,
                                 tooltip: item.cacheHitRate == nil ? L10n.text("Missing") : nil)
                case "output":
                    return .init(text: Fmt.int(item.output), alignment: .right, monospaced: true,
                                 emphasized: false, muted: false, dotColor: nil, tooltip: nil)
                case "reasoning":
                    let hasReasoning = item.reasoning > 0
                    return .init(text: hasReasoning ? Fmt.int(item.reasoning) : "—", alignment: .right,
                                 monospaced: true, emphasized: false, muted: !hasReasoning, dotColor: nil,
                                 tooltip: hasReasoning ? nil : L10n.text("Not reported"))
                case "total":
                    return .init(text: Fmt.int(item.total), alignment: .right, monospaced: true,
                                 emphasized: true, muted: false, dotColor: nil, tooltip: nil)
                case "cost":
                    return groupCostCellSpec(for: usageSourceCosts[item.source.rawValue] ?? .empty)
                default:
                    return nil
                }

            case .byProject:
                guard usageProjectRows.indices.contains(row) else { return nil }
                let item = usageProjectRows[row]
                switch columnIdentifier {
                case "project":
                    if let project = item.project {
                        let label = projectRowDisplayLabels[project]
                            ?? ProjectPathNormalizer.redactedName(project)
                            ?? project
                        return .init(text: label, alignment: .left, monospaced: false, emphasized: true,
                                     muted: false, dotColor: nil, tooltip: project)
                    }
                    return .init(text: L10n.text("Unclassified"), alignment: .left, monospaced: false,
                                 emphasized: false, muted: true, dotColor: nil,
                                 tooltip: L10n.text("No project path recorded in local logs."))
                case "calls":
                    return .init(text: Fmt.int(Int64(item.count)), alignment: .right, monospaced: true,
                                 emphasized: false, muted: false, dotColor: nil, tooltip: nil)
                case "input":
                    let text = item.input.map(Fmt.int) ?? "—"
                    return .init(text: text, alignment: .right, monospaced: true, emphasized: false,
                                 muted: item.input == nil, dotColor: nil,
                                 tooltip: item.input == nil ? L10n.text("Missing") : nil)
                case "cached":
                    let text = item.cachedInput.map(Fmt.int) ?? "—"
                    return .init(text: text, alignment: .right, monospaced: true, emphasized: false,
                                 muted: item.cachedInput == nil, dotColor: nil,
                                 tooltip: item.cachedInput == nil ? L10n.text("Missing") : nil)
                case "cacheHit":
                    let text = item.cacheHitRate.map { Fmt.percent($0) } ?? "—"
                    return .init(text: text, alignment: .right, monospaced: true, emphasized: false,
                                 muted: item.cacheHitRate == nil, dotColor: nil,
                                 tooltip: item.cacheHitRate == nil ? L10n.text("Missing") : nil)
                case "output":
                    return .init(text: Fmt.int(item.output), alignment: .right, monospaced: true,
                                 emphasized: false, muted: false, dotColor: nil, tooltip: nil)
                case "reasoning":
                    let hasReasoning = item.reasoning > 0
                    return .init(text: hasReasoning ? Fmt.int(item.reasoning) : "—", alignment: .right,
                                 monospaced: true, emphasized: false, muted: !hasReasoning, dotColor: nil,
                                 tooltip: hasReasoning ? nil : L10n.text("Not reported"))
                case "total":
                    return .init(text: Fmt.int(item.total), alignment: .right, monospaced: true,
                                 emphasized: true, muted: false, dotColor: nil, tooltip: nil)
                case "cost":
                    return groupCostCellSpec(for: usageProjectCosts[item.project ?? ""] ?? .empty)
                default:
                    return nil
                }

            case .byDay:
                guard usageDayRows.indices.contains(row) else { return nil }
                let item = usageDayRows[row]
                switch columnIdentifier {
                case "date":
                    return .init(text: Self.dateOnlyFormatter.string(from: item.day), alignment: .left,
                                 monospaced: true, emphasized: false, muted: false, dotColor: nil, tooltip: item.dayKey)
                case "calls":
                    return .init(text: Fmt.int(Int64(item.count)), alignment: .right, monospaced: true,
                                 emphasized: false, muted: false, dotColor: nil, tooltip: nil)
                case "input":
                    let text = item.input.map(Fmt.int) ?? "—"
                    return .init(text: text, alignment: .right, monospaced: true, emphasized: false,
                                 muted: item.input == nil, dotColor: nil,
                                 tooltip: item.input == nil ? L10n.text("Missing") : nil)
                case "cached":
                    let text = item.cachedInput.map(Fmt.int) ?? "—"
                    return .init(text: text, alignment: .right, monospaced: true, emphasized: false,
                                 muted: item.cachedInput == nil, dotColor: nil,
                                 tooltip: item.cachedInput == nil ? L10n.text("Missing") : nil)
                case "output":
                    return .init(text: Fmt.int(item.output), alignment: .right, monospaced: true,
                                 emphasized: false, muted: false, dotColor: nil, tooltip: nil)
                case "reasoning":
                    let hasReasoning = item.reasoning > 0
                    return .init(text: hasReasoning ? Fmt.int(item.reasoning) : "—", alignment: .right,
                                 monospaced: true, emphasized: false, muted: !hasReasoning, dotColor: nil,
                                 tooltip: hasReasoning ? nil : L10n.text("Not reported"))
                case "total":
                    return .init(text: Fmt.int(item.total), alignment: .right, monospaced: true,
                                 emphasized: true, muted: false, dotColor: nil, tooltip: nil)
                case "cost":
                    return groupCostCellSpec(for: usageDayCosts[item.dayKey] ?? .empty)
                default:
                    return nil
                }
            }
        }

        switch selectedSpeedSubView {
        case .comparison:
            guard speedComparisonRows.indices.contains(row) else { return nil }
            let item = speedComparisonRows[row]
            switch columnIdentifier {
            case "model":
                let text = item.model.isEmpty ? "—" : item.model
                return .init(text: text, alignment: .left, monospaced: false, emphasized: true,
                             muted: item.model.isEmpty, dotColor: nil, tooltip: item.model.isEmpty ? nil : item.model)
            case "source":
                return .init(text: item.source.label, alignment: .left, monospaced: false, emphasized: false,
                             muted: false, dotColor: HistoryChartPalette.sourceColor(item.source), tooltip: nil)
            case "basisGroup":
                return .init(text: item.basisGroup.label, alignment: .left, monospaced: false, emphasized: false,
                             muted: false, dotColor: HistoryChartPalette.basisColor(for: item.basisGroup), tooltip: nil)
            case "count":
                return .init(text: Fmt.int(Int64(item.count)), alignment: .right, monospaced: true,
                             emphasized: false, muted: false, dotColor: nil, tooltip: nil)
            case "median":
                return .init(text: Fmt.tps(item.median) + " tok/s", alignment: .right, monospaced: true,
                             emphasized: true, muted: false, dotColor: nil, tooltip: nil)
            case "p90":
                return .init(text: Fmt.tps(item.p90) + " tok/s", alignment: .right, monospaced: true,
                             emphasized: false, muted: false, dotColor: nil, tooltip: nil)
            case "mean":
                return .init(text: Fmt.tps(item.mean) + " tok/s", alignment: .right, monospaced: true,
                             emphasized: false, muted: false, dotColor: nil, tooltip: nil)
            case "firstToken":
                let text = item.medianFirstToken.map(Fmt.secs) ?? "—"
                return .init(text: text, alignment: .right, monospaced: true, emphasized: false,
                             muted: item.medianFirstToken == nil, dotColor: nil,
                             tooltip: item.medianFirstToken == nil ? L10n.text("Not reported") : L10n.text("%@ with TTFT", Fmt.int(Int64(item.firstTokenCount))))
            default:
                return nil
            }

        case .samples:
            guard speedSampleRows.indices.contains(row) else { return nil }
            let sample = speedSampleRows[row]
            switch columnIdentifier {
            case "time":
                return .init(text: Self.timeFormatter.string(from: sample.completedAt), alignment: .left,
                             monospaced: true, emphasized: false, muted: false, dotColor: nil, tooltip: nil)
            case "source":
                return .init(text: sample.source.label, alignment: .left, monospaced: false, emphasized: false,
                             muted: false, dotColor: HistoryChartPalette.sourceColor(sample.source), tooltip: nil)
            case "model":
                let text = sample.model.isEmpty ? "—" : sample.model
                return .init(text: text, alignment: .left, monospaced: false, emphasized: false,
                             muted: sample.model.isEmpty, dotColor: nil, tooltip: sample.model.isEmpty ? nil : sample.model)
            case "speed":
                return .init(text: Fmt.tps(sample.speed) + " tok/s", alignment: .right, monospaced: true,
                             emphasized: true, muted: false, dotColor: nil, tooltip: nil)
            case "basis":
                return .init(text: sample.basis.label, alignment: .left, monospaced: false, emphasized: false,
                             muted: false, dotColor: HistoryChartPalette.basisColor(for: sample.basis.group), tooltip: nil)
            case "firstToken":
                let text = sample.firstToken.map(Fmt.secs) ?? "—"
                return .init(text: text, alignment: .right, monospaced: true, emphasized: false,
                             muted: sample.firstToken == nil, dotColor: nil,
                             tooltip: sample.firstToken == nil ? L10n.text("Not reported") : nil)
            case "output":
                return .init(text: Fmt.int(sample.output), alignment: .right, monospaced: true,
                             emphasized: false, muted: false, dotColor: nil, tooltip: nil)
            default:
                return nil
            }

        case .byDay:
            guard speedDayRows.indices.contains(row) else { return nil }
            let item = speedDayRows[row]
            switch columnIdentifier {
            case "date":
                return .init(text: Self.dateOnlyFormatter.string(from: item.day), alignment: .left,
                             monospaced: true, emphasized: false, muted: false, dotColor: nil, tooltip: item.dayKey)
            case "basisGroup":
                return .init(text: item.basisGroup.label, alignment: .left, monospaced: false, emphasized: false,
                             muted: false, dotColor: HistoryChartPalette.basisColor(for: item.basisGroup), tooltip: nil)
            case "count":
                return .init(text: Fmt.int(Int64(item.count)), alignment: .right, monospaced: true,
                             emphasized: false, muted: false, dotColor: nil, tooltip: nil)
            case "median":
                return .init(text: Fmt.tps(item.median) + " tok/s", alignment: .right, monospaced: true,
                             emphasized: true, muted: false, dotColor: nil, tooltip: nil)
            case "mean":
                return .init(text: Fmt.tps(item.mean) + " tok/s", alignment: .right, monospaced: true,
                             emphasized: false, muted: false, dotColor: nil, tooltip: nil)
            case "p90":
                return .init(text: Fmt.tps(item.p90) + " tok/s", alignment: .right, monospaced: true,
                             emphasized: false, muted: false, dotColor: nil, tooltip: nil)
            default:
                return nil
            }
        }
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let columnID = tableColumn?.identifier.rawValue,
              let spec = cellSpec(tableView: tableView, columnIdentifier: columnID, row: row) else { return nil }
        let cell = (tableView.makeView(withIdentifier: Self.cellIdentifier, owner: self) as? HistoryTableCellView)
            ?? HistoryTableCellView(frame: .zero)
        cell.identifier = Self.cellIdentifier
        cell.configure(
            text: spec.text,
            alignment: spec.alignment,
            monospaced: spec.monospaced,
            emphasized: spec.emphasized,
            muted: spec.muted,
            dotColor: spec.dotColor,
            tooltip: spec.tooltip
        )
        return cell
    }
}
