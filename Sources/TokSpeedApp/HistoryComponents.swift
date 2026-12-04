import AppKit

enum HistoryChartPalette {
    static func dynamic(dark: (CGFloat, CGFloat, CGFloat, CGFloat),
                        light: (CGFloat, CGFloat, CGFloat, CGFloat)) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let c = isDark ? dark : light
            return NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: c.3)
        }
    }

    static let cardBackground = dynamic(
        dark: (1.0, 1.0, 1.0, 0.048),
        light: (1.0, 1.0, 1.0, 0.78)
    )

    static let cardBorder = dynamic(
        dark: (1.0, 1.0, 1.0, 0.10),
        light: (0.0, 0.0, 0.0, 0.09)
    )

    static let cardHoverBorder = dynamic(
        dark: (1.0, 1.0, 1.0, 0.22),
        light: (0.0, 0.0, 0.0, 0.20)
    )

    static let noticeBackground = dynamic(
        dark: (1.0, 1.0, 1.0, 0.036),
        light: (0.0, 0.0, 0.0, 0.032)
    )

    static let gridLine = dynamic(
        dark: (1.0, 1.0, 1.0, 0.09),
        light: (0.0, 0.0, 0.0, 0.08)
    )

    static let baseline = dynamic(
        dark: (1.0, 1.0, 1.0, 0.16),
        light: (0.0, 0.0, 0.0, 0.15)
    )

    static let hoverColumnFill = dynamic(
        dark: (1.0, 1.0, 1.0, 0.055),
        light: (0.0, 0.0, 0.0, 0.04)
    )

    static let hoverHairline = dynamic(
        dark: (1.0, 1.0, 1.0, 0.24),
        light: (0.0, 0.0, 0.0, 0.22)
    )

    static let tooltipBackground = dynamic(
        dark: (0.14, 0.14, 0.15, 0.96),
        light: (0.99, 0.99, 1.0, 0.97)
    )

    static let tooltipBorder = dynamic(
        dark: (1.0, 1.0, 1.0, 0.16),
        light: (0.0, 0.0, 0.0, 0.13)
    )

    static func sourceColor(_ source: SourceMode) -> NSColor {
        PanelStyle.traceColor(for: source)
    }

    static let modelColors: [NSColor] = [
        dynamic(dark: (0.37, 0.68, 1.00, 1), light: (0.13, 0.45, 0.86, 1)), // Blue
        dynamic(dark: (0.36, 0.80, 0.58, 1), light: (0.12, 0.56, 0.35, 1)), // Emerald
        dynamic(dark: (0.92, 0.58, 0.41, 1), light: (0.78, 0.36, 0.19, 1)), // Coral
        dynamic(dark: (0.70, 0.57, 1.00, 1), light: (0.45, 0.32, 0.84, 1)), // Violet
        dynamic(dark: (0.93, 0.75, 0.36, 1), light: (0.74, 0.50, 0.08, 1))  // Amber
    ]

    static let otherModelColor = dynamic(
        dark: (0.62, 0.65, 0.70, 0.85),
        light: (0.50, 0.53, 0.58, 0.85)
    )

    static func modelColor(at index: Int) -> NSColor {
        modelColors.indices.contains(index) ? modelColors[index] : otherModelColor
    }

    static func basisColor(for group: SpeedBasisGroup) -> NSColor {
        switch group {
        case .streaming:
            return dynamic(dark: (0.34, 0.82, 0.58, 1), light: (0.10, 0.57, 0.35, 1))
        case .endToEnd:
            return dynamic(dark: (0.40, 0.68, 1.00, 1), light: (0.13, 0.44, 0.86, 1))
        case .wholeTurn:
            return dynamic(dark: (0.93, 0.67, 0.34, 1), light: (0.77, 0.45, 0.08, 1))
        }
    }

    static func heatmapColor(level: Int, inActiveRange: Bool = true) -> NSColor {
        if level <= 0 {
            if !inActiveRange {
                return dynamic(dark: (1.0, 1.0, 1.0, 0.025), light: (0.0, 0.0, 0.0, 0.025))
            }
            return dynamic(dark: (1.0, 1.0, 1.0, 0.065), light: (0.0, 0.0, 0.0, 0.06))
        }
        switch min(4, level) {
        case 1:
            return dynamic(dark: (0.20, 0.54, 0.39, 0.45), light: (0.55, 0.85, 0.66, 0.75))
        case 2:
            return dynamic(dark: (0.24, 0.68, 0.48, 0.68), light: (0.32, 0.74, 0.49, 0.85))
        case 3:
            return dynamic(dark: (0.30, 0.79, 0.56, 0.86), light: (0.16, 0.62, 0.37, 0.92))
        default:
            return dynamic(dark: (0.42, 0.90, 0.66, 1.00), light: (0.08, 0.47, 0.27, 1.00))
        }
    }
}

class HistorySurfaceView: NSView {
    var cornerRadius: CGFloat = 10 {
        didSet { needsDisplay = true }
    }
    var fillColor: NSColor = HistoryChartPalette.cardBackground {
        didSet { needsDisplay = true }
    }
    var borderColor: NSColor = HistoryChartPalette.cardBorder {
        didSet { needsDisplay = true }
    }
    override var allowsVibrancy: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let inset = bounds.insetBy(dx: 0.5, dy: 0.5)
        guard inset.width > 0, inset.height > 0 else { return }
        let path = NSBezierPath(roundedRect: inset, xRadius: cornerRadius, yRadius: cornerRadius)
        fillColor.setFill()
        path.fill()
        borderColor.setStroke()
        path.lineWidth = 1
        path.stroke()
    }
}

struct HistoryKPICardModel: Equatable {
    let title: String
    let value: String
    let unitSuffix: String?
    let subtitle: String
    let tooltip: String
    let mutedValue: Bool

    init(title: String,
         value: String,
         unitSuffix: String? = nil,
         subtitle: String,
         tooltip: String,
         mutedValue: Bool = false) {
        self.title = title
        self.value = value
        self.unitSuffix = unitSuffix
        self.subtitle = subtitle
        self.tooltip = tooltip
        self.mutedValue = mutedValue
    }
}

final class HistoryKPICardView: HistorySurfaceView {
    private let titleLabel = NSTextField(labelWithString: "")
    private let valueLabel = NSTextField(labelWithString: "—")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private var trackingArea: NSTrackingArea?
    private var isHovered = false

    private(set) var model = HistoryKPICardModel(title: "", value: "—", subtitle: "", tooltip: "")

    var titleText: String { titleLabel.stringValue }
    var valueText: String { valueLabel.stringValue }
    var subtitleText: String { subtitleLabel.stringValue }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) { nil }

    private func setup() {
        cornerRadius = 10

        titleLabel.font = .systemFont(ofSize: 11, weight: .medium)
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        valueLabel.font = .monospacedDigitSystemFont(ofSize: 19, weight: .semibold)
        valueLabel.textColor = .labelColor
        valueLabel.lineBreakMode = .byTruncatingTail
        valueLabel.maximumNumberOfLines = 1
        valueLabel.allowsDefaultTighteningForTruncation = true
        valueLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        subtitleLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.maximumNumberOfLines = 1
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let stack = NSStackView(views: [titleLabel, valueLabel, subtitleLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 11),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -11),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -9),
            heightAnchor.constraint(equalToConstant: 76)
        ])
        setContentHuggingPriority(.required, for: .vertical)
    }

    func update(_ model: HistoryKPICardModel) {
        self.model = model
        titleLabel.stringValue = model.title
        if let suffix = model.unitSuffix, !suffix.isEmpty, model.value != "—" {
            let text = NSMutableAttributedString(
                string: model.value,
                attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 19, weight: .semibold),
                    .foregroundColor: model.mutedValue ? NSColor.secondaryLabelColor : NSColor.labelColor
                ]
            )
            text.append(NSAttributedString(
                string: " " + suffix,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
                    .foregroundColor: NSColor.secondaryLabelColor
                ]
            ))
            valueLabel.attributedStringValue = text
        } else {
            valueLabel.font = .monospacedDigitSystemFont(ofSize: 19, weight: .semibold)
            if model.value == "—" {
                valueLabel.textColor = .tertiaryLabelColor
            } else if model.mutedValue {
                valueLabel.textColor = .secondaryLabelColor
            } else {
                valueLabel.textColor = .labelColor
            }
            valueLabel.stringValue = model.value
        }
        subtitleLabel.stringValue = model.subtitle
        toolTip = model.tooltip.isEmpty ? nil : model.tooltip
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("\(model.title): \(valueLabel.stringValue)")
        setAccessibilityHelp(model.tooltip)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        borderColor = HistoryChartPalette.cardHoverBorder
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        borderColor = HistoryChartPalette.cardBorder
    }
}

final class HistoryKPIStripView: NSView {
    let cards: [HistoryKPICardView]
    private let stack: NSStackView

    var visibleCards: [HistoryKPICardView] {
        cards.filter { !$0.isHidden }
    }

    init(count: Int = 5) {
        self.cards = (0..<count).map { _ in HistoryKPICardView() }
        self.stack = NSStackView(views: self.cards)
        super.init(frame: .zero)
        stack.orientation = .horizontal
        stack.distribution = .fillEqually
        stack.alignment = .top
        stack.spacing = 10
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        setContentHuggingPriority(.required, for: .vertical)
    }

    required init?(coder: NSCoder) { nil }

    func update(_ models: [HistoryKPICardModel]) {
        stack.spacing = models.count >= 5 ? 8 : 10
        for (index, card) in cards.enumerated() {
            if models.indices.contains(index) {
                card.update(models[index])
                card.isHidden = false
            } else {
                card.isHidden = true
            }
        }
    }
}

struct HistoryLegendItem: Equatable {
    let id: String
    let label: String
    let color: NSColor
    let isLine: Bool

    init(id: String, label: String, color: NSColor, isLine: Bool = false) {
        self.id = id
        self.label = label
        self.color = color
        self.isLine = isLine
    }
}

final class HistoryLegendView: NSView {
    struct PlacedItem: Equatable {
        let item: HistoryLegendItem
        let frame: NSRect
        let row: Int
    }

    static let rowHeight: CGFloat = 18
    static let rowSpacing: CGFloat = 2
    static let itemSpacing: CGFloat = 12
    static let markerGap: CGFloat = 5
    static let defaultMaxWidth: CGFloat = 600

    private static let font = NSFont.systemFont(ofSize: 11, weight: .medium)

    var items: [HistoryLegendItem] = [] {
        didSet {
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }

    var preferredMaxLayoutWidth: CGFloat = 0 {
        didSet {
            if abs(oldValue - preferredMaxLayoutWidth) > 0.5 {
                invalidateIntrinsicContentSize()
                needsDisplay = true
            }
        }
    }

    private var lastLayoutWidth: CGFloat = 0
    override var allowsVibrancy: Bool { false }

    private var effectiveLayoutWidth: CGFloat {
        if preferredMaxLayoutWidth > 1 { return preferredMaxLayoutWidth }
        if bounds.width > 1 { return bounds.width }
        return Self.defaultMaxWidth
    }

    static func height(forRowCount rowCount: Int) -> CGFloat {
        let rows = max(1, rowCount)
        return CGFloat(rows) * rowHeight + CGFloat(rows - 1) * rowSpacing
    }

    private struct MeasuredEntry {
        let item: HistoryLegendItem
        let text: NSAttributedString
        let textSize: NSSize
        let markerWidth: CGFloat
        let width: CGFloat
    }

    private static func measuredEntries(for items: [HistoryLegendItem]) -> [MeasuredEntry] {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        return items.map { item in
            let text = NSAttributedString(string: item.label, attributes: attrs)
            let size = text.size()
            let markerWidth: CGFloat = item.isLine ? 12 : 7
            let width = markerWidth + markerGap + ceil(size.width)
            return MeasuredEntry(item: item, text: text, textSize: size, markerWidth: markerWidth, width: width)
        }
    }

    private static func wrappedRows(for entries: [MeasuredEntry], maxWidth: CGFloat) -> [[MeasuredEntry]] {
        guard !entries.isEmpty else { return [] }
        let limit = max(1, maxWidth)
        var rows: [[MeasuredEntry]] = []
        var currentRow: [MeasuredEntry] = []
        var currentWidth: CGFloat = 0

        for entry in entries {
            if currentRow.isEmpty {
                currentRow.append(entry)
                currentWidth = entry.width
            } else if currentWidth + itemSpacing + entry.width <= limit {
                currentRow.append(entry)
                currentWidth += itemSpacing + entry.width
            } else {
                rows.append(currentRow)
                currentRow = [entry]
                currentWidth = entry.width
            }
        }
        if !currentRow.isEmpty {
            rows.append(currentRow)
        }
        return rows
    }

    private static func rowWidth(_ row: [MeasuredEntry]) -> CGFloat {
        row.enumerated().reduce(CGFloat(0)) { partial, pair in
            partial + (pair.offset > 0 ? itemSpacing : 0) + pair.element.width
        }
    }

    func placedItems(in width: CGFloat? = nil, height: CGFloat? = nil) -> [PlacedItem] {
        guard !items.isEmpty else { return [] }
        let availableWidth = max(1, width ?? effectiveLayoutWidth)
        let entries = Self.measuredEntries(for: items)
        let rows = Self.wrappedRows(for: entries, maxWidth: availableWidth)
        let totalHeight = Self.height(forRowCount: rows.count)
        let canvasHeight = height ?? (bounds.height > 0 ? bounds.height : totalHeight)
        let blockTopY = (canvasHeight + totalHeight) / 2

        var placed: [PlacedItem] = []
        placed.reserveCapacity(items.count)
        for (rowIndex, row) in rows.enumerated() {
            let rowTotalWidth = Self.rowWidth(row)
            var x = max(0, availableWidth - rowTotalWidth)
            let rowMaxY = blockTopY - CGFloat(rowIndex) * (Self.rowHeight + Self.rowSpacing)
            let rowMinY = rowMaxY - Self.rowHeight
            for entry in row {
                let clampedWidth = min(entry.width, max(0, availableWidth - x))
                placed.append(PlacedItem(
                    item: entry.item,
                    frame: NSRect(x: x, y: rowMinY, width: clampedWidth, height: Self.rowHeight),
                    row: rowIndex
                ))
                x += entry.width + Self.itemSpacing
            }
        }
        return placed
    }

    override var intrinsicContentSize: NSSize {
        guard !items.isEmpty else { return NSSize(width: 0, height: Self.rowHeight) }
        let availableWidth = effectiveLayoutWidth
        let entries = Self.measuredEntries(for: items)
        let rows = Self.wrappedRows(for: entries, maxWidth: availableWidth)
        let maxRowWidth = rows.map(Self.rowWidth).max() ?? 0
        return NSSize(
            width: min(maxRowWidth, availableWidth),
            height: Self.height(forRowCount: rows.count)
        )
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if newSize.width > 1 && abs(newSize.width - lastLayoutWidth) > 0.5 {
            lastLayoutWidth = newSize.width
            if preferredMaxLayoutWidth <= 1 {
                invalidateIntrinsicContentSize()
            }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard !items.isEmpty, bounds.width > 0 else { return }
        let entries = Self.measuredEntries(for: items)
        let rows = Self.wrappedRows(for: entries, maxWidth: bounds.width)
        let totalHeight = Self.height(forRowCount: rows.count)
        let blockTopY = bounds.midY + totalHeight / 2

        for (rowIndex, row) in rows.enumerated() {
            let rowTotalWidth = Self.rowWidth(row)
            var x = max(0, bounds.width - rowTotalWidth)
            let midY = blockTopY - CGFloat(rowIndex) * (Self.rowHeight + Self.rowSpacing) - Self.rowHeight / 2

            for entry in row {
                guard x < bounds.maxX else { break }
                if entry.item.isLine {
                    let line = NSBezierPath()
                    line.move(to: NSPoint(x: x, y: midY))
                    line.line(to: NSPoint(x: min(bounds.maxX, x + entry.markerWidth), y: midY))
                    line.lineWidth = 2.4
                    line.lineCapStyle = .round
                    entry.item.color.setStroke()
                    line.stroke()
                } else {
                    let dotRect = NSRect(x: x, y: midY - 3.5, width: 7, height: 7)
                    entry.item.color.setFill()
                    NSBezierPath(ovalIn: dotRect).fill()
                }
                let textX = x + entry.markerWidth + Self.markerGap
                let maxTextW = max(0, bounds.maxX - textX)
                if maxTextW > 1 {
                    let drawRect = NSRect(
                        x: textX,
                        y: midY - entry.textSize.height / 2,
                        width: min(ceil(entry.textSize.width) + 1, maxTextW),
                        height: ceil(entry.textSize.height)
                    )
                    entry.text.draw(with: drawRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
                }
                x += entry.width + Self.itemSpacing
            }
        }
    }
}

final class HistoryBasisSummaryView: HistorySurfaceView {
    struct Entry: Equatable {
        let group: SpeedBasisGroup
        let text: String
    }

    private let prefixLabel = NSTextField(labelWithString: L10n.text("Basis breakdown"))
    private let itemsStack = NSStackView()
    private let hintLabel = NSTextField(labelWithString: L10n.text("Filter by basis to compare one measurement type"))
    private(set) var entries: [Entry] = []
    var onSelectGroup: ((SpeedBasisGroup) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        cornerRadius = 8
        fillColor = HistoryChartPalette.noticeBackground
        borderColor = HistoryChartPalette.cardBorder

        prefixLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        prefixLabel.textColor = .secondaryLabelColor
        prefixLabel.setContentHuggingPriority(.required, for: .horizontal)

        itemsStack.orientation = .horizontal
        itemsStack.alignment = .centerY
        itemsStack.spacing = 12

        hintLabel.font = .systemFont(ofSize: 10.5)
        hintLabel.textColor = .tertiaryLabelColor
        hintLabel.lineBreakMode = .byTruncatingTail
        hintLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let row = NSStackView(views: [prefixLabel, itemsStack, NSView(), hintLabel])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)

        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
            heightAnchor.constraint(equalToConstant: 30)
        ])
        setContentHuggingPriority(.required, for: .vertical)
    }

    required init?(coder: NSCoder) { nil }

    func update(byBasisGroup: [SpeedBasisGroup: SpeedBasisSummary]) {
        for view in itemsStack.arrangedSubviews {
            itemsStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        var nextEntries: [Entry] = []
        for group in SpeedBasisGroup.allCases {
            guard let summary = byBasisGroup[group], summary.count > 0 else { continue }
            let text = L10n.text(
                "%@: %@ tok/s (P90 %@ · %@)",
                group.label,
                Fmt.tps(summary.median),
                Fmt.tps(summary.p90),
                Fmt.compact(Int64(summary.count))
            )
            nextEntries.append(Entry(group: group, text: text))
            let button = HistoryBasisPillButton(group: group, text: text) { [weak self] selected in
                self?.onSelectGroup?(selected)
            }
            itemsStack.addArrangedSubview(button)
        }
        entries = nextEntries
        isHidden = nextEntries.count <= 1
    }
}

private final class HistoryBasisPillButton: NSView {
    private let group: SpeedBasisGroup
    private let label = NSTextField(labelWithString: "")
    private let onClick: (SpeedBasisGroup) -> Void
    private let dotView: HistoryColorDotView

    init(group: SpeedBasisGroup, text: String, onClick: @escaping (SpeedBasisGroup) -> Void) {
        self.group = group
        self.onClick = onClick
        self.dotView = HistoryColorDotView(color: HistoryChartPalette.basisColor(for: group))
        super.init(frame: .zero)

        label.stringValue = text
        label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingTail

        let row = NSStackView(views: [dotView, label])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 5
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)

        NSLayoutConstraint.activate([
            dotView.widthAnchor.constraint(equalToConstant: 7),
            dotView.heightAnchor.constraint(equalToConstant: 7),
            row.topAnchor.constraint(equalTo: topAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    required init?(coder: NSCoder) { nil }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if bounds.contains(point) {
            onClick(group)
        }
    }
}

final class HistoryColorDotView: NSView {
    var color: NSColor {
        didSet { needsDisplay = true }
    }
    override var allowsVibrancy: Bool { false }

    init(color: NSColor) {
        self.color = color
        super.init(frame: NSRect(x: 0, y: 0, width: 7, height: 7))
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let side = min(bounds.width, bounds.height)
        let rect = NSRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)
        color.setFill()
        NSBezierPath(ovalIn: rect).fill()
    }
}

final class HistoryCardContainerView: HistorySurfaceView {
    let titleLabel = NSTextField(labelWithString: "")
    let legendView = HistoryLegendView()
    let contentArea = NSView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        cornerRadius = 10

        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        legendView.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        legendView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        legendView.setContentHuggingPriority(.required, for: .vertical)
        legendView.setContentCompressionResistancePriority(.required, for: .vertical)

        let header = NSStackView(views: [titleLabel, spacer, legendView])
        header.orientation = .horizontal
        header.alignment = .top
        header.spacing = 10
        header.translatesAutoresizingMaskIntoConstraints = false

        contentArea.translatesAutoresizingMaskIntoConstraints = false

        addSubview(header)
        addSubview(contentArea)

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            header.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            header.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            header.heightAnchor.constraint(greaterThanOrEqualToConstant: HistoryLegendView.rowHeight),
            contentArea.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 6),
            contentArea.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            contentArea.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            contentArea.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8)
        ])
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        if bounds.width > 0 {
            let titleWidth = ceil(titleLabel.fittingSize.width)
            let available = max(140, bounds.width - 28 - titleWidth - 20)
            if abs(legendView.preferredMaxLayoutWidth - available) > 0.5 {
                legendView.preferredMaxLayoutWidth = available
            }
        }
        super.layout()
    }

    func installChart(_ chart: NSView) {
        chart.translatesAutoresizingMaskIntoConstraints = false
        contentArea.addSubview(chart)
        NSLayoutConstraint.activate([
            chart.topAnchor.constraint(equalTo: contentArea.topAnchor),
            chart.leadingAnchor.constraint(equalTo: contentArea.leadingAnchor),
            chart.trailingAnchor.constraint(equalTo: contentArea.trailingAnchor),
            chart.bottomAnchor.constraint(equalTo: contentArea.bottomAnchor)
        ])
    }
}

final class HistoryTableCellView: NSTableCellView {
    private let dotView = HistoryColorDotView(color: .clear)
    private let label = NSTextField(labelWithString: "")
    private var dotWidthConstraint: NSLayoutConstraint!
    private var stackSpacingConstraint: NSLayoutConstraint!

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        dotView.translatesAutoresizingMaskIntoConstraints = false
        dotView.isHidden = true
        label.translatesAutoresizingMaskIntoConstraints = false
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.allowsDefaultTighteningForTruncation = true
        textField = label

        addSubview(dotView)
        addSubview(label)

        dotWidthConstraint = dotView.widthAnchor.constraint(equalToConstant: 0)
        stackSpacingConstraint = label.leadingAnchor.constraint(equalTo: dotView.trailingAnchor, constant: 0)

        NSLayoutConstraint.activate([
            dotView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            dotView.centerYAnchor.constraint(equalTo: centerYAnchor),
            dotWidthConstraint,
            dotView.heightAnchor.constraint(equalToConstant: 7),
            stackSpacingConstraint,
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            label.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { nil }

    func configure(text: String,
                   alignment: NSTextAlignment = .left,
                   monospaced: Bool = false,
                   emphasized: Bool = false,
                   muted: Bool = false,
                   dotColor: NSColor? = nil,
                   tooltip: String? = nil) {
        label.stringValue = text
        label.alignment = alignment
        let size: CGFloat = 12
        let weight: NSFont.Weight = emphasized ? .semibold : .regular
        label.font = monospaced ? .monospacedDigitSystemFont(ofSize: size, weight: weight) : .systemFont(ofSize: size, weight: weight)
        label.textColor = muted ? .tertiaryLabelColor : (emphasized ? .labelColor : .labelColor)
        if let dotColor {
            dotView.color = dotColor
            dotView.isHidden = false
            dotWidthConstraint.constant = 7
            stackSpacingConstraint.constant = 6
        } else {
            dotView.isHidden = true
            dotWidthConstraint.constant = 0
            stackSpacingConstraint.constant = 0
        }
        toolTip = tooltip
    }
}
