import AppKit

// Indented sub-row shown under an agent in classic list view when it has >= 2 concurrent sessions.
final class ClassicSessionRowView: NSView {
    static let height: CGFloat = 24
    static let indentX: CGFloat = 26
    let titleLabel = NSTextField(labelWithString: "")
    let speedLabel = NSTextField(labelWithString: "—")
    private var active = false
    override var allowsVibrancy: Bool { false }

    override init(frame: NSRect) {
        super.init(frame: frame)
        titleLabel.frame = NSRect(x: Self.indentX + 12, y: 4, width: max(0, bounds.width - Self.indentX - 80), height: 16)
        titleLabel.font = .systemFont(ofSize: 11.5, weight: .regular)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setAccessibilityElement(false)
        addSubview(titleLabel)

        speedLabel.frame = NSRect(x: max(0, bounds.width - 66), y: 4, width: 66, height: 16)
        speedLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        speedLabel.alignment = .right
        speedLabel.lineBreakMode = .byTruncatingTail
        speedLabel.setAccessibilityElement(false)
        addSubview(speedLabel)
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        titleLabel.frame = NSRect(x: Self.indentX + 12, y: 4, width: max(0, newSize.width - Self.indentX - 80), height: 16)
        speedLabel.frame = NSRect(x: max(0, newSize.width - 66), y: 4, width: 66, height: 16)
    }

    func update(_ session: SessionSummary, now: Date = Date()) {
        active = session.active
        titleLabel.stringValue = session.title
        speedLabel.stringValue = session.speedText(now: now)
        let speedColor = PanelStyle.color(active: session.active)
        titleLabel.textColor = session.active ? speedColor.withAlphaComponent(0.86) : speedColor
        speedLabel.textColor = speedColor
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let dotRect = NSRect(x: Self.indentX, y: (bounds.height - 5) / 2, width: 5, height: 5)
        let dotColor = PanelStyle.color(active: active)
        dotColor.withAlphaComponent(active ? 0.9 : 0.45).setFill()
        NSBezierPath(ovalIn: dotRect).fill()
    }
}

// Custom views keep live values aligned without treating summaries as commands.
// Their slots stay fixed while NSMenu tracks; a drop rebinds the sources in place.
final class SummaryMenuView: NSView {
    static let sessionsBottomPadding: CGFloat = 6
    private(set) var source: SourceMode
    let layout: PanelLayout
    var onDrag: ((SummaryMenuView, NSEvent) -> Void)? {
        didSet {
            updateDetailHelp()
            window?.invalidateCursorRects(for: self)
            needsDisplay = true
        }
    }
    var onClick: ((SourceMode) -> Void)?
    var onHoverChange: ((SourceMode, Bool) -> Void)?
    var isPinned = false {
        didSet {
            if oldValue != isPinned { needsDisplay = true }
        }
    }
    var isDragging = false {
        didSet { subviews.forEach { $0.alphaValue = isDragging ? 0.35 : 1 }; needsDisplay = true }
    }
    private var hovered = false
    private var hoverTracking: NSTrackingArea?
    private var measurementDetails: String?
    private let valueLabel = NSTextField(labelWithString: "—")
    private let icon = NSImageView()
    private let classicName: NSTextField?
    private let classicTrend: ClassicTrendView?
    private(set) var sessionRows: [ClassicSessionRowView] = []
    private(set) var displayedSessions: [SessionSummary] = []
    override var allowsVibrancy: Bool { false }

    var preferredHeight: CGFloat {
        guard layout == .classic, !displayedSessions.isEmpty else { return SpeedPanelView.legendHeight }
        return SpeedPanelView.legendHeight + CGFloat(displayedSessions.count) * ClassicSessionRowView.height + Self.sessionsBottomPadding
    }

    init(source: SourceMode, frame: NSRect, layout: PanelLayout = .chart) {
        self.source = source
        self.layout = layout
        classicName = layout == .classic ? NSTextField(labelWithString: source.label) : nil
        classicTrend = layout == .classic ? ClassicTrendView(frame: NSRect(x: 158, y: 14, width: 94, height: 24)) : nil
        super.init(frame: frame)
        let idleColor = PanelStyle.color(active: false)
        icon.frame = NSRect(x: bounds.midX - 9, y: 29, width: 18, height: 18)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.contentTintColor = idleColor
        addSubview(icon)
        valueLabel.frame = NSRect(x: 2, y: 3, width: bounds.width - 4, height: 22)
        valueLabel.font = .monospacedDigitSystemFont(ofSize: 17, weight: .semibold)
        valueLabel.alignment = .center
        valueLabel.lineBreakMode = .byTruncatingTail
        valueLabel.textColor = idleColor
        valueLabel.setAccessibilityElement(false)
        addSubview(valueLabel)
        if let classicName, let classicTrend {
            classicName.font = .systemFont(ofSize: 13, weight: .medium)
            classicName.lineBreakMode = .byTruncatingTail
            classicName.textColor = idleColor
            classicName.setAccessibilityElement(false)
            addSubview(classicName)
            addSubview(classicTrend)
            valueLabel.alignment = .right
            layoutClassicSubviews()
        }
        icon.setAccessibilityElement(false)
        bind(source)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    required init?(coder: NSCoder) { nil }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if layout == .classic {
            layoutClassicSubviews()
        } else {
            layoutChartSubviews()
        }
    }

    private func layoutChartSubviews() {
        icon.frame = NSRect(x: bounds.midX - 9, y: 29, width: 18, height: 18)
        valueLabel.frame = NSRect(x: 2, y: 3, width: max(0, bounds.width - 4), height: 22)
    }

    private func layoutClassicSubviews() {
        let topY = bounds.height - SpeedPanelView.legendHeight
        let rowMidY = topY + SpeedPanelView.legendHeight / 2
        icon.frame = NSRect(x: 0, y: round(rowMidY - 9), width: 18, height: 18)
        if let classicName {
            let nameHeight = ceil(classicName.fittingSize.height)
            classicName.frame = NSRect(x: 26, y: round(rowMidY - nameHeight / 2), width: 124, height: nameHeight)
        }
        classicTrend?.frame = NSRect(x: 158, y: round(rowMidY - 12), width: 94, height: 24)
        let valueHeight = ceil(valueLabel.fittingSize.height)
        valueLabel.frame = NSRect(x: 258, y: round(rowMidY - valueHeight / 2), width: bounds.width - 258, height: valueHeight)
        for (index, row) in sessionRows.enumerated() {
            row.frame = NSRect(x: 0, y: topY - CGFloat(index + 1) * ClassicSessionRowView.height,
                width: bounds.width, height: ClassicSessionRowView.height)
        }
    }

    func bind(_ source: SourceMode) {
        self.source = source
        classicName?.stringValue = source.label
        icon.image = ProviderLogo.image(source) ?? NSImage(systemSymbolName: source.symbol, accessibilityDescription: nil)
        needsDisplay = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Labels and the logo must behave like the rest of the card.
        let hit = super.hitTest(point)
        return (onDrag != nil || onClick != nil) && hit != nil ? self : hit
    }

    override func mouseDown(with event: NSEvent) {
        if let onDrag {
            onDrag(self, event)
        } else if let onClick {
            MenuCardReorder.trackClick(self, event: event) { [weak self] in
                guard let self else { return }
                onClick(self.source)
            }
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if onDrag != nil { addCursorRect(bounds, cursor: .openHand) }
        else if onClick != nil { addCursorRect(bounds, cursor: .pointingHand) }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTracking { removeTrackingArea(hoverTracking) }
        let area = NSTrackingArea(rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverTracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        needsDisplay = true
        onHoverChange?(source, true)
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        needsDisplay = true
        onHoverChange?(source, false)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if hovered {
            hovered = false
            onHoverChange?(source, false)
        }
        isDragging = false
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if hovered && (onDrag != nil || onClick != nil) && !isDragging {
            NSColor.labelColor.withAlphaComponent(0.07).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2),
                xRadius: 7, yRadius: 7).fill()
        }
        if layout == .chart && summary?.active == true && !isDragging {
            PanelStyle.traceColor(for: source).setFill()
            NSBezierPath(ovalIn: NSRect(x: icon.frame.maxX + 2, y: icon.frame.maxY - 4, width: 4, height: 4)).fill()
        }
        if isPinned && !isDragging {
            NSColor.controlAccentColor.setFill()
            if layout == .chart {
                NSBezierPath(roundedRect: NSRect(x: bounds.midX - 9, y: 0, width: 18, height: 2),
                    xRadius: 1, yRadius: 1).fill()
            } else {
                let topY = bounds.height - SpeedPanelView.legendHeight
                NSBezierPath(roundedRect: NSRect(x: 2, y: topY + 6, width: 14, height: 2),
                    xRadius: 1, yRadius: 1).fill()
            }
        }
    }

    private(set) var summary: SpeedSummary?

    private func updateDetailHelp() {
        let reorder = onDrag == nil ? nil : L10n.text("Drag to reorder")
        let help = [measurementDetails, reorder].compactMap { $0 }.joined(separator: "\n")
        setAccessibilityHelp(help.isEmpty ? nil : help)
    }

    func update(_ summary: SpeedSummary, now: Date = Date()) {
        let wasActive = self.summary?.active
        if self.summary != summary {
            measurementDetails = summary.measurementDetails
            toolTip = measurementDetails.map { summary.tooltip(details: $0) }
            updateDetailHelp()
        }
        self.summary = summary
        let color = PanelStyle.color(active: summary.active)
        icon.contentTintColor = color
        valueLabel.textColor = color
        classicName?.textColor = color
        classicTrend?.update(summary.recent, active: summary.active, source: source)
        valueLabel.stringValue = summary.value
        if wasActive != summary.active {
            needsDisplay = true
        }
        if layout == .classic {
            let visible = summary.visibleSessions(now: now)
            displayedSessions = visible
            while sessionRows.count < visible.count {
                let row = ClassicSessionRowView(frame: NSRect(x: 0, y: 0, width: bounds.width, height: ClassicSessionRowView.height))
                addSubview(row)
                sessionRows.append(row)
            }
            while sessionRows.count > visible.count {
                sessionRows.removeLast().removeFromSuperview()
            }
            for (row, session) in zip(sessionRows, visible) {
                row.update(session, now: now)
            }
            layoutClassicSubviews()
        }
        let state = summary.active ? L10n.text("Active") : L10n.text("Idle")
        let usesRecordedCaption = SourceRegistry.descriptor(for: source)?.usesRecordedLiveCaption == true
        let caption = usesRecordedCaption && summary.current != nil ? L10n.text("Recorded") : summary.caption(now: now)
        setAccessibilityLabel(summary.value == "—"
            ? L10n.text("%@, %@, %@", summary.name, state, caption)
            : L10n.text("%@, %@, %@, %@ tokens per second", summary.name, state, caption, summary.value))
    }
}

struct CardGridLayout: Equatable {
    static let maxColumns = 5
    static let rowSpacing: CGFloat = 4

    let count: Int
    let width: CGFloat
    let rowHeight: CGFloat
    let xOffset: CGFloat
    let rows: Int
    let columns: Int
    let slotWidth: CGFloat
    let totalHeight: CGFloat

    init(count: Int, width: CGFloat, rowHeight: CGFloat, xOffset: CGFloat) {
        let clampedCount = max(0, count)
        self.count = clampedCount
        self.width = width
        self.rowHeight = rowHeight
        self.xOffset = xOffset
        if clampedCount == 0 {
            self.rows = 0
            self.columns = 0
            self.slotWidth = 0
            self.totalHeight = rowHeight
        } else if clampedCount <= Self.maxColumns {
            self.rows = 1
            self.columns = clampedCount
            self.slotWidth = width / CGFloat(clampedCount)
            self.totalHeight = rowHeight
        } else {
            let computedRows = (clampedCount + Self.maxColumns - 1) / Self.maxColumns
            let computedColumns = (clampedCount + computedRows - 1) / computedRows
            self.rows = computedRows
            self.columns = computedColumns
            self.slotWidth = width / CGFloat(computedColumns)
            self.totalHeight = CGFloat(computedRows) * rowHeight + CGFloat(computedRows - 1) * Self.rowSpacing
        }
    }

    func row(of index: Int) -> Int {
        guard columns > 0, index >= 0 else { return 0 }
        return index / columns
    }

    func column(of index: Int) -> Int {
        guard columns > 0, index >= 0 else { return 0 }
        return index % columns
    }

    func frame(at index: Int) -> NSRect {
        guard columns > 0, index >= 0 else { return .zero }
        let r = row(of: index)
        let c = column(of: index)
        let x = xOffset + CGFloat(c) * slotWidth
        let y = CGFloat(rows - 1 - r) * (rowHeight + Self.rowSpacing)
        return NSRect(x: x, y: y, width: slotWidth, height: rowHeight)
    }
}

final class SpeedPanelView: NSView {
    static let legendHeight: CGFloat = 52
    static let chartSpacing: CGFloat = 8
    static let readoutHeight: CGFloat = 28
    static let chartY = legendHeight + chartSpacing
    static let height = height(for: 1, layout: .chart)

    static func cardGrid(for count: Int) -> CardGridLayout {
        CardGridLayout(
            count: count,
            width: PanelStyle.plotWidth,
            rowHeight: legendHeight,
            xOffset: PanelStyle.inset
        )
    }

    static func height(for count: Int, layout: PanelLayout) -> CGFloat {
        switch layout {
        case .classic:
            return CGFloat(count) * legendHeight + 8
        case .chart:
            let grid = cardGrid(for: count)
            return grid.totalHeight + chartSpacing + PanelStyle.plotHeight + readoutHeight
        }
    }

    let cardGrid: CardGridLayout
    let chart: CallHistoryView
    let cards: [SummaryMenuView]
    let layout: PanelLayout
    var onHeightChange: (() -> Void)?
    private let readout = NSTextField(labelWithString: "")
    private let readoutFormatter = ChartReadoutFormatter(locale: Locale(identifier: L10n.language))
    private var hoveredCardSource: SourceMode?
    private var lastNow = Date()
    var hoverText: String { readout.stringValue }
    override var allowsVibrancy: Bool { false }

    init(sources: [SourceMode], layout: PanelLayout = .chart) {
        self.layout = layout
        let grid = Self.cardGrid(for: sources.count)
        self.cardGrid = grid
        let resolvedChartY = grid.totalHeight + Self.chartSpacing
        chart = CallHistoryView(frame: NSRect(x: PanelStyle.inset, y: resolvedChartY,
            width: PanelStyle.plotWidth, height: PanelStyle.plotHeight))
        cards = sources.enumerated().map { index, source in
            let frame = layout == .classic
                ? NSRect(x: PanelStyle.inset, y: CGFloat(sources.count - index - 1) * Self.legendHeight,
                    width: PanelStyle.plotWidth, height: Self.legendHeight)
                : grid.frame(at: index)
            return SummaryMenuView(source: source, frame: frame, layout: layout)
        }
        let panelHeight = Self.height(for: sources.count, layout: layout)
        super.init(frame: NSRect(x: 0, y: 0, width: PanelStyle.width, height: panelHeight))
        cards.forEach { card in
            card.onHoverChange = { [weak self] source, inside in
                guard let self else { return }
                if inside {
                    self.hoveredCardSource = source
                } else if self.hoveredCardSource == source {
                    self.hoveredCardSource = nil
                }
                self.chart.highlightedSource = self.hoveredCardSource
                self.refreshReadout()
            }
            addSubview(card)
        }
        guard layout == .chart else { return }
        readout.frame = NSRect(x: PanelStyle.inset, y: chart.frame.maxY + 2,
            width: PanelStyle.plotWidth, height: 18)
        readout.alignment = .center
        readout.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        readout.textColor = .labelColor
        readout.lineBreakMode = .byTruncatingTail
        readout.setAccessibilityElement(false)
        addSubview(readout)
        addSubview(chart)
        chart.onHover = { [weak self] _ in
            self?.refreshReadout()
        }
    }

    required init?(coder: NSCoder) { nil }

    func update(_ summaries: [SourceMode: SpeedSummary], pinnedSource: SourceMode? = nil, now: Date = Date()) {
        lastNow = now
        let series: [CallHistoryView.Series] = cards.compactMap { card in
            card.isPinned = (pinnedSource == card.source)
            guard let summary = summaries[card.source] else { return nil }
            card.update(summary, now: now)
            return CallHistoryView.Series(source: card.source, active: summary.active, samples: summary.recent)
        }
        if layout == .chart {
            chart.update(series)
            refreshReadout()
        } else {
            relayoutClassic()
        }
    }

    func clearHover() {
        hoveredCardSource = nil
        chart.highlightedSource = nil
        chart.track(at: nil)
        refreshReadout()
    }

    private func refreshReadout() {
        guard layout == .chart else { return }
        if let reading = chart.hoveredReading {
            readout.stringValue = L10n.text("%@ · %@ · %@ tok/s", reading.source.label,
                readoutFormatter.timestamp(reading.sample.completedAt, now: lastNow),
                readoutFormatter.speed(reading.sample.speed))
            return
        }
        if let hovered = hoveredCardSource,
           let card = cards.first(where: { $0.source == hovered }),
           let summary = card.summary {
            var parts = [summary.name]
            if !summary.model.isEmpty { parts.append(summary.model) }
            parts.append(summary.caption(now: lastNow))
            if card.isPinned { parts.append(L10n.text("Pinned")) }
            readout.stringValue = parts.joined(separator: " · ")
            return
        }
        readout.stringValue = ""
    }

    private func relayoutClassic() {
        var y: CGFloat = 0
        for card in cards.reversed() {
            let height = card.preferredHeight
            let nextFrame = NSRect(x: PanelStyle.inset, y: y, width: PanelStyle.plotWidth, height: height)
            if card.frame != nextFrame { card.frame = nextFrame }
            y += height
        }
        let targetHeight = y + 8
        if frame.height != targetHeight {
            setFrameSize(NSSize(width: PanelStyle.width, height: targetHeight))
            onHeightChange?()
        }
    }
}

final class PanelActionButton: NSButton {
    static let side: CGFloat = 32
    private let menuAction: NSMenuItem?
    private let onClick: (() -> Void)?
    private let dismissMenu: Bool
    private var hoverTracking: NSTrackingArea?
    private var hovered = false
    override var allowsVibrancy: Bool { false }

    init(item: NSMenuItem, symbol: String, shortcut: String) {
        menuAction = item
        onClick = nil
        dismissMenu = true
        super.init(frame: NSRect(x: 0, y: 0, width: Self.side, height: Self.side))
        commonInit(symbol: symbol, title: item.title, shortcut: shortcut)
    }

    init(symbol: String, title: String, shortcut: String = "", dismissMenu: Bool = false, onClick: @escaping () -> Void) {
        menuAction = nil
        self.onClick = onClick
        self.dismissMenu = dismissMenu
        super.init(frame: NSRect(x: 0, y: 0, width: Self.side, height: Self.side))
        commonInit(symbol: symbol, title: title, shortcut: shortcut)
    }

    required init?(coder: NSCoder) { nil }

    private func commonInit(symbol: String, title: String, shortcut: String) {
        isBordered = false
        self.title = ""
        imageScaling = .scaleNone
        setButtonType(.momentaryChange)
        imagePosition = .imageOnly
        target = self
        action = #selector(activateItem(_:))
        setAccessibilityRole(.button)
        configure(symbol: symbol, title: title, shortcut: shortcut)
    }

    func configure(symbol: String, title: String, shortcut: String = "") {
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .medium))
        image?.isTemplate = true
        toolTip = shortcut.isEmpty ? title : "\(title) (\(shortcut))"
        setAccessibilityLabel(title)
        needsDisplay = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTracking { removeTrackingArea(hoverTracking) }
        let area = NSTrackingArea(rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverTracking = area
    }

    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        hovered = false
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        if hovered || isHighlighted {
            NSColor.labelColor.withAlphaComponent(isHighlighted ? 0.17 : 0.09).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 6, yRadius: 6).fill()
        }
        super.draw(dirtyRect)
    }

    @objc private func activateItem(_ sender: Any?) {
        if let menuAction {
            guard let action = menuAction.action else { return }
            if dismissMenu { menuAction.menu?.cancelTracking() }
            NSApp.sendAction(action, to: menuAction.target, from: menuAction)
        } else if let onClick {
            if dismissMenu { enclosingMenuItem?.menu?.cancelTracking() }
            onClick()
        }
    }
}

private final class SilentButtonCell: NSButtonCell {
    override func drawBezel(withFrame frame: NSRect, in controlView: NSView) {}
    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {}
}

final class PanelTodayUsageButton: NSButton {
    private static let horizontalPadding: CGFloat = 6
    private static let iconSide: CGFloat = 13
    private static let iconGap: CGFloat = 5

    private let iconView = NSImageView()
    private let labelView = NSTextField(labelWithString: "")
    private var hoverTracking: NSTrackingArea?
    private var hovered = false
    var onClick: (() -> Void)?
    override var allowsVibrancy: Bool { false }

    init(todayUsage: TodayUsageTotal? = nil, onClick: (() -> Void)? = nil) {
        self.onClick = onClick
        super.init(frame: NSRect(x: 0, y: 0, width: 120, height: PanelActionButton.side))
        cell = SilentButtonCell()
        isBordered = false
        setButtonType(.momentaryChange)
        target = self
        action = #selector(activate(_:))
        setAccessibilityRole(.button)

        let symbol = NSImage(systemSymbolName: "chart.bar", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .medium))
        symbol?.isTemplate = true
        image = symbol
        iconView.image = symbol
        iconView.imageScaling = .scaleProportionallyDown
        iconView.setAccessibilityElement(false)
        addSubview(iconView)

        labelView.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        labelView.lineBreakMode = .byTruncatingTail
        labelView.setAccessibilityElement(false)
        addSubview(labelView)

        updateAppearance()
        update(todayUsage)
    }

    required init?(coder: NSCoder) { nil }

    func preferredWidth(maxWidth: CGFloat) -> CGFloat {
        let textWidth = ceil(labelView.fittingSize.width)
        let needed = Self.horizontalPadding + Self.iconSide + Self.iconGap + textWidth + Self.horizontalPadding + 2
        return min(maxWidth, max(64, needed))
    }

    func update(_ usage: TodayUsageTotal?) {
        let compactValue: String
        let exactValue: String
        if let usage {
            compactValue = Fmt.compact(usage.total)
            exactValue = Fmt.int(usage.total)
        } else {
            compactValue = "—"
            exactValue = "—"
        }
        let displayTitle = L10n.text("Today · %@", compactValue)
        title = displayTitle
        labelView.stringValue = displayTitle

        var tipLines = [L10n.text("Today’s tokens: %@", exactValue)]
        if let usage, usage.count > 0 {
            var breakdown: [String] = [
                usage.input.map { L10n.text("Input: %@", Fmt.int($0)) } ?? L10n.text("Input: missing"),
                L10n.text("Output: %@", Fmt.int(usage.output))
            ]
            if let cached = usage.cachedInput {
                breakdown.append(L10n.text("Cached: %@", Fmt.int(cached)))
            }
            if usage.reasoning > 0 {
                breakdown.append(L10n.text("Reasoning: %@", Fmt.int(usage.reasoning)))
            }
            tipLines.append(breakdown.joined(separator: " · "))
        }
        tipLines.append(L10n.text("Open today’s token usage"))
        toolTip = tipLines.joined(separator: "\n")
        setAccessibilityLabel(L10n.text("Today’s tokens: %@", exactValue))
        setAccessibilityHelp(L10n.text("Open today’s token usage"))
        layoutContents()
        needsDisplay = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layoutContents()
    }

    private func layoutContents() {
        let iconY = round((bounds.height - Self.iconSide) / 2)
        iconView.frame = NSRect(x: Self.horizontalPadding, y: iconY, width: Self.iconSide, height: Self.iconSide)
        let labelX = Self.horizontalPadding + Self.iconSide + Self.iconGap
        let labelHeight = ceil(labelView.fittingSize.height)
        let labelY = round((bounds.height - labelHeight) / 2)
        let labelWidth = max(0, bounds.width - labelX - Self.horizontalPadding)
        labelView.frame = NSRect(x: labelX, y: labelY, width: labelWidth, height: labelHeight)
    }

    private func updateAppearance() {
        let color = PanelStyle.color(active: hovered || isHighlighted)
        iconView.contentTintColor = color
        labelView.textColor = color
    }

    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTracking { removeTrackingArea(hoverTracking) }
        let area = NSTrackingArea(rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverTracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        updateAppearance()
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        updateAppearance()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        hovered = false
        updateAppearance()
        needsDisplay = true
    }

    override var isHighlighted: Bool {
        didSet {
            updateAppearance()
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        if hovered || isHighlighted {
            NSColor.labelColor.withAlphaComponent(isHighlighted ? 0.17 : 0.09).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 0, dy: 2), xRadius: 6, yRadius: 6).fill()
        }
    }

    @objc private func activate(_ sender: Any?) {
        enclosingMenuItem?.menu?.cancelTracking()
        onClick?()
    }
}

final class PanelFooterView: NSView {
    static let bottomPadding: CGFloat = 2
    static func topPadding(for layout: PanelLayout) -> CGFloat {
        layout == .classic ? 2 : 14
    }
    static func height(for layout: PanelLayout) -> CGFloat {
        PanelActionButton.side + topPadding(for: layout) + bottomPadding
    }
    static let topPadding: CGFloat = topPadding(for: .chart)
    static let height = height(for: .chart)
    override var allowsVibrancy: Bool { false }

    let todayUsageButton: PanelTodayUsageButton
    let layoutToggleButton: PanelActionButton
    let historyButton: PanelActionButton
    let settingsButton: PanelActionButton
    let quitButton: PanelActionButton
    var actionButtons: [PanelActionButton] {
        [layoutToggleButton, historyButton, settingsButton, quitButton]
    }

    init(history: NSMenuItem,
         settings: NSMenuItem,
         quit: NSMenuItem,
         layout: PanelLayout = .chart,
         todayUsage: TodayUsageTotal? = nil,
         onOpenTodayUsage: (() -> Void)? = nil,
         onToggleLayout: (() -> Void)? = nil) {
        todayUsageButton = PanelTodayUsageButton(todayUsage: todayUsage, onClick: onOpenTodayUsage)
        layoutToggleButton = PanelActionButton(
            symbol: Self.toggleSymbol(for: layout),
            title: Self.toggleTitle(for: layout),
            dismissMenu: false,
            onClick: { onToggleLayout?() }
        )
        historyButton = PanelActionButton(item: history, symbol: "clock.arrow.circlepath", shortcut: "⌘Y")
        settingsButton = PanelActionButton(item: settings, symbol: "gearshape", shortcut: "⌘,")
        quitButton = PanelActionButton(item: quit, symbol: "power", shortcut: "⌘Q")
        super.init(frame: NSRect(x: 0, y: 0, width: PanelStyle.width, height: Self.height(for: layout)))
        autoresizingMask = [.width]
        setAccessibilityElement(false)
        addSubview(todayUsageButton)
        actionButtons.forEach { addSubview($0) }
        layoutButtons()
    }

    required init?(coder: NSCoder) { nil }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layoutButtons()
    }

    func update(layout: PanelLayout, todayUsage: TodayUsageTotal?) {
        layoutToggleButton.configure(symbol: Self.toggleSymbol(for: layout), title: Self.toggleTitle(for: layout))
        todayUsageButton.update(todayUsage)
        let targetHeight = Self.height(for: layout)
        if frame.height != targetHeight {
            setFrameSize(NSSize(width: frame.width, height: targetHeight))
        } else {
            layoutButtons()
        }
    }

    private func layoutButtons() {
        let gap: CGFloat = 4
        var right = bounds.maxX - PanelStyle.inset
        for button in actionButtons.reversed() {
            right -= button.frame.width
            button.frame.origin = NSPoint(x: right, y: Self.bottomPadding)
            button.autoresizingMask = [.minXMargin]
            right -= gap
        }
        let maxLeftWidth = max(0, layoutToggleButton.frame.minX - PanelStyle.inset - 8)
        let todayWidth = todayUsageButton.preferredWidth(maxWidth: maxLeftWidth)
        todayUsageButton.frame = NSRect(x: PanelStyle.inset, y: Self.bottomPadding, width: todayWidth, height: PanelActionButton.side)
    }

    private static func toggleSymbol(for layout: PanelLayout) -> String {
        layout == .chart ? "list.bullet" : "chart.xyaxis.line"
    }

    private static func toggleTitle(for layout: PanelLayout) -> String {
        layout == .chart ? L10n.text("Switch to detailed list") : L10n.text("Switch to trend chart")
    }
}
