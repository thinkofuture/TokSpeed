import AppKit

enum SpeedChartMetric: Int, CaseIterable {
    case median
    case mean

    var label: String {
        switch self {
        case .median: return L10n.text("Median")
        case .mean: return L10n.text("Mean")
        }
    }
}

enum HistoryCalendarAxis {
    private static let lock = NSLock()
    private static let shortDayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: L10n.language)
        f.setLocalizedDateFormatFromTemplate("Md")
        return f
    }()
    private static let tooltipDayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: L10n.language)
        f.dateStyle = .medium
        f.timeStyle = .none
        return f
    }()
    private static let shortMonthFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: L10n.language)
        f.setLocalizedDateFormatFromTemplate("MMM")
        return f
    }()

    static func dayKey(for date: Date, calendar: Calendar = .current) -> String {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 0, comps.month ?? 1, comps.day ?? 1)
    }

    static func shortDayLabel(_ date: Date) -> String {
        lock.lock()
        defer { lock.unlock() }
        return shortDayFormatter.string(from: date)
    }

    static func tooltipDayLabel(_ date: Date) -> String {
        lock.lock()
        defer { lock.unlock() }
        return tooltipDayFormatter.string(from: date)
    }

    static func shortMonthLabel(_ date: Date) -> String {
        lock.lock()
        defer { lock.unlock() }
        return shortMonthFormatter.string(from: date)
    }

    static func daySequence(range: HistoryRange,
                            dataDays: [Date],
                            now: Date = Date(),
                            calendar: Calendar = .current) -> [Date] {
        let today = calendar.startOfDay(for: now)
        let startDay: Date
        let endDay: Date
        switch range {
        case .today:
            startDay = today
            endDay = today
        case .week:
            startDay = calendar.date(byAdding: .day, value: -6, to: today) ?? today
            endDay = today
        case .month:
            startDay = calendar.date(byAdding: .day, value: -29, to: today) ?? today
            endDay = today
        case .all:
            let normalized = dataDays.map { calendar.startOfDay(for: $0) }
            guard let earliest = normalized.min(), let latest = normalized.max() else {
                return []
            }
            let maxSpanStart = calendar.date(byAdding: .day, value: -729, to: latest) ?? earliest
            startDay = max(earliest, maxSpanStart)
            endDay = latest
        }

        var result: [Date] = []
        var cursor = startDay
        var guardCount = 0
        while cursor <= endDay && guardCount < 740 {
            result.append(cursor)
            guard let next = calendar.date(byAdding: .day, value: 1, to: cursor) else { break }
            cursor = next
            guardCount += 1
        }
        return result
    }

    static func niceUpperBound(maxValue: Double, steps: Int = 4) -> (top: Double, ticks: [Double]) {
        guard maxValue.isFinite, maxValue > 0 else {
            return (1, [0, 1])
        }
        let targetTop = maxValue * 1.04
        let niceFractions: [Double] = [1.0, 2.0, 2.5, 4.0, 5.0, 10.0]
        var bestTop = Double.greatestFiniteMagnitude
        var bestStep = maxValue
        var bestCount = max(1, steps)

        for count in 3...5 {
            let rawStep = targetTop / Double(count)
            let exponent = floor(log10(rawStep))
            let magnitude = pow(10, exponent)
            for fraction in niceFractions {
                let step = fraction * magnitude
                let top = step * Double(count)
                if top >= targetTop && top < bestTop {
                    bestTop = top
                    bestStep = step
                    bestCount = count
                    break
                }
            }
        }
        let ticks = (0...bestCount).map { Double($0) * bestStep }
        return (bestTop, ticks)
    }

    static func drawYAxisAndGrid(plotRect: NSRect,
                                 ticks: [Double],
                                 top: Double,
                                 formatter: (Double) -> String) {
        let labelAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        let safeTop = max(top, 0.0001)
        for (index, tick) in ticks.enumerated() {
            let fraction = CGFloat(tick / safeTop)
            let y = floor(plotRect.minY + plotRect.height * fraction) + 0.5

            let grid = NSBezierPath()
            grid.move(to: NSPoint(x: plotRect.minX, y: y))
            grid.line(to: NSPoint(x: plotRect.maxX, y: y))
            grid.lineWidth = index == 0 ? 1.0 : 0.75
            (index == 0 ? HistoryChartPalette.baseline : HistoryChartPalette.gridLine).setStroke()
            grid.stroke()

            let text = NSAttributedString(string: formatter(tick), attributes: labelAttrs)
            let size = text.size()
            let clampedY: CGFloat
            if index == 0 {
                clampedY = y - size.height * 0.45
            } else if index == ticks.count - 1 {
                clampedY = min(y - size.height / 2, plotRect.maxY - size.height + 3)
            } else {
                clampedY = y - size.height / 2
            }
            text.draw(at: NSPoint(x: plotRect.minX - size.width - 7, y: clampedY))
        }
    }

    static func drawXAxisLabels(days: [Date],
                                plotRect: NSRect,
                                centerX: (Int) -> CGFloat) {
        guard !days.isEmpty else { return }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        if days.count == 1 {
            let text = NSAttributedString(string: shortDayLabel(days[0]), attributes: attrs)
            let size = text.size()
            let x = max(plotRect.minX, min(plotRect.maxX - size.width, centerX(0) - size.width / 2))
            text.draw(at: NSPoint(x: x, y: plotRect.minY - size.height - 5))
            return
        }

        let sampleWidth = max(34, ceil(NSAttributedString(string: shortDayLabel(days.last!), attributes: attrs).size().width))
        let minGap = sampleWidth + 14
        let approxSlot = plotRect.width / CGFloat(days.count)
        let strideStep = max(1, Int(ceil(minGap / max(1, approxSlot))))

        var indices: [Int] = []
        var idx = 0
        while idx < days.count {
            indices.append(idx)
            idx += strideStep
        }
        let lastIndex = days.count - 1
        if let prev = indices.last, prev != lastIndex {
            if centerX(lastIndex) - centerX(prev) >= minGap * 0.85 {
                indices.append(lastIndex)
            }
        }

        var lastDrawnMaxX: CGFloat = -CGFloat.greatestFiniteMagnitude
        for index in indices {
            let text = NSAttributedString(string: shortDayLabel(days[index]), attributes: attrs)
            let size = text.size()
            let idealX = centerX(index) - size.width / 2
            let clampedX = max(plotRect.minX - 2, min(plotRect.maxX - size.width + 2, idealX))
            guard clampedX >= lastDrawnMaxX + 6 else { continue }
            text.draw(at: NSPoint(x: clampedX, y: plotRect.minY - size.height - 5))
            lastDrawnMaxX = clampedX + size.width
        }
    }
}

enum HistoryChartTooltipRenderer {
    struct Line {
        let color: NSColor?
        let label: String
        let value: String
        let emphasized: Bool

        init(color: NSColor? = nil, label: String, value: String, emphasized: Bool = false) {
            self.color = color
            self.label = label
            self.value = value
            self.emphasized = emphasized
        }
    }

    static func draw(title: String,
                     subtitle: String? = nil,
                     lines: [Line],
                     anchor: NSPoint,
                     in bounds: NSRect) {
        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.labelColor
        ]
        let subtitleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium),
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        let labelAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10.5, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        let valueAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium),
            .foregroundColor: NSColor.labelColor
        ]
        let strongValueAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold),
            .foregroundColor: NSColor.labelColor
        ]

        let titleStr = NSAttributedString(string: title, attributes: titleAttrs)
        let subtitleStr = subtitle.map { NSAttributedString(string: $0, attributes: subtitleAttrs) }
        let prepared: [(color: NSColor?, label: NSAttributedString, value: NSAttributedString)] = lines.map { line in
            (
                line.color,
                NSAttributedString(string: line.label, attributes: labelAttrs),
                NSAttributedString(string: line.value, attributes: line.emphasized ? strongValueAttrs : valueAttrs)
            )
        }

        let padX: CGFloat = 10
        let padY: CGFloat = 8
        let lineSpacing: CGFloat = 3
        let colGap: CGFloat = 14
        let multiColumnGap: CGFloat = 16
        let dotSpace: CGFloat = 12

        var headerWidth = ceil(titleStr.size().width)
        if let subtitleStr {
            headerWidth = max(headerWidth, ceil(subtitleStr.size().width))
        }
        func rowWidth(_ row: (color: NSColor?, label: NSAttributedString, value: NSAttributedString)) -> CGFloat {
            let dotW: CGFloat = row.color == nil ? 0 : dotSpace
            return dotW + ceil(row.label.size().width) + (row.value.length > 0 ? colGap + ceil(row.value.size().width) : 0)
        }
        func rowHeight(_ row: (color: NSColor?, label: NSAttributedString, value: NSAttributedString)) -> CGFloat {
            ceil(max(row.label.size().height, row.value.size().height))
        }

        var headerHeight = ceil(titleStr.size().height)
        if let subtitleStr {
            headerHeight += 2 + ceil(subtitleStr.size().height)
        }

        let singleColLinesHeight: CGFloat = prepared.enumerated().reduce(CGFloat(0)) { partial, pair in
            partial + (pair.offset > 0 ? lineSpacing : 0) + rowHeight(pair.element)
        }
        let singleColBoxHeight = headerHeight + (prepared.isEmpty ? 0 : 5 + singleColLinesHeight) + padY * 2
        let useTwoColumns = prepared.count > 4 && singleColBoxHeight > bounds.height - 16 && bounds.width >= 320

        let leftRows: [(color: NSColor?, label: NSAttributedString, value: NSAttributedString)]
        let rightRows: [(color: NSColor?, label: NSAttributedString, value: NSAttributedString)]
        let contentWidth: CGFloat
        let linesHeight: CGFloat

        if useTwoColumns {
            let split = (prepared.count + 1) / 2
            leftRows = Array(prepared.prefix(split))
            rightRows = Array(prepared.dropFirst(split))
            let leftW = leftRows.map(rowWidth).max() ?? 0
            let rightW = rightRows.map(rowWidth).max() ?? 0
            contentWidth = max(headerWidth, leftW + multiColumnGap + rightW)
            var h: CGFloat = 0
            for idx in 0..<leftRows.count {
                if idx > 0 { h += lineSpacing }
                let lh = rowHeight(leftRows[idx])
                let rh = idx < rightRows.count ? rowHeight(rightRows[idx]) : 0
                h += max(lh, rh)
            }
            linesHeight = h
        } else {
            leftRows = prepared
            rightRows = []
            contentWidth = max(headerWidth, prepared.map(rowWidth).max() ?? 0)
            linesHeight = singleColLinesHeight
        }

        let boxWidth = min(max(132, contentWidth + padX * 2), max(132, bounds.width - 16))
        let contentHeight = headerHeight + (prepared.isEmpty ? 0 : 5 + linesHeight)
        let boxHeight = contentHeight + padY * 2

        var originX = anchor.x + 12
        if originX + boxWidth > bounds.maxX - 8 {
            originX = anchor.x - 12 - boxWidth
        }
        originX = max(bounds.minX + 8, min(bounds.maxX - boxWidth - 8, originX))

        var originY = anchor.y - boxHeight / 2
        originY = max(bounds.minY + 8, min(bounds.maxY - boxHeight - 8, originY))

        let boxRect = NSRect(x: floor(originX) + 0.5, y: floor(originY) + 0.5, width: boxWidth, height: boxHeight)
        let boxPath = NSBezierPath(roundedRect: boxRect, xRadius: 7, yRadius: 7)

        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowOffset = NSSize(width: 0, height: -2)
        shadow.shadowBlurRadius = 8
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.22)
        shadow.set()
        HistoryChartPalette.tooltipBackground.setFill()
        boxPath.fill()
        NSGraphicsContext.restoreGraphicsState()

        HistoryChartPalette.tooltipBorder.setStroke()
        boxPath.lineWidth = 1
        boxPath.stroke()

        var cursorY = boxRect.maxY - padY
        let titleSize = titleStr.size()
        cursorY -= ceil(titleSize.height)
        titleStr.draw(in: NSRect(x: boxRect.minX + padX, y: cursorY, width: boxWidth - padX * 2, height: ceil(titleSize.height)))

        if let subtitleStr {
            let subSize = subtitleStr.size()
            cursorY -= 2 + ceil(subSize.height)
            subtitleStr.draw(in: NSRect(x: boxRect.minX + padX, y: cursorY, width: boxWidth - padX * 2, height: ceil(subSize.height)))
        }

        func drawRow(_ row: (color: NSColor?, label: NSAttributedString, value: NSAttributedString),
                     minX: CGFloat, maxX: CGFloat, y: CGFloat, rowH: CGFloat) {
            var textX = minX
            if let color = row.color {
                let dotRect = NSRect(x: textX, y: y + (rowH - 6) / 2, width: 6, height: 6)
                color.setFill()
                NSBezierPath(ovalIn: dotRect).fill()
                textX += dotSpace
            }
            let valW = ceil(row.value.size().width)
            let labelMaxW = max(10, maxX - valW - (valW > 0 ? 8 : 0) - textX)
            row.label.draw(with: NSRect(x: textX, y: y, width: labelMaxW, height: rowH),
                           options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            if valW > 0 {
                row.value.draw(at: NSPoint(x: maxX - valW, y: y))
            }
        }

        if !prepared.isEmpty {
            cursorY -= 5
            if useTwoColumns {
                let innerWidth = boxWidth - padX * 2
                let colWidth = max(40, (innerWidth - multiColumnGap) / 2)
                let leftMinX = boxRect.minX + padX
                let leftMaxX = leftMinX + colWidth
                let rightMinX = leftMaxX + multiColumnGap
                let rightMaxX = boxRect.maxX - padX
                for idx in 0..<leftRows.count {
                    if idx > 0 { cursorY -= lineSpacing }
                    let lh = rowHeight(leftRows[idx])
                    let rh = idx < rightRows.count ? rowHeight(rightRows[idx]) : 0
                    let rowH = max(lh, rh)
                    cursorY -= rowH
                    drawRow(leftRows[idx], minX: leftMinX, maxX: leftMaxX, y: cursorY, rowH: rowH)
                    if idx < rightRows.count {
                        drawRow(rightRows[idx], minX: rightMinX, maxX: rightMaxX, y: cursorY, rowH: rowH)
                    }
                }
            } else {
                for (idx, row) in prepared.enumerated() {
                    if idx > 0 { cursorY -= lineSpacing }
                    let rowH = rowHeight(row)
                    cursorY -= rowH
                    drawRow(row, minX: boxRect.minX + padX, maxX: boxRect.maxX - padX, y: cursorY, rowH: rowH)
                }
            }
        }
    }
}

// MARK: - Usage Stacked Bar Chart

final class UsageStackedBarChartView: NSView {
    struct Segment: Equatable {
        let id: String
        let label: String
        let color: NSColor
        let total: Int64
        let input: Int64?
        let cachedInput: Int64?
        let output: Int64
        let reasoning: Int64
        let count: Int
    }

    struct DaySlot: Equatable {
        let day: Date
        let dayKey: String
        let total: Int64
        let count: Int
        let segments: [Segment]
    }

    static let maxTooltipSegments = 10

    static func tooltipLines(for slot: DaySlot, maxItems: Int = maxTooltipSegments) -> [HistoryChartTooltipRenderer.Line] {
        slot.segments
            .sorted { $0.total > $1.total }
            .prefix(max(0, maxItems))
            .map { seg in
                HistoryChartTooltipRenderer.Line(
                    color: seg.color,
                    label: seg.label,
                    value: Fmt.compact(seg.total),
                    emphasized: false
                )
            }
    }

    private(set) var slots: [DaySlot] = []
    private(set) var legendItems: [HistoryLegendItem] = []
    private(set) var hasData = false
    private(set) var hoveredSlotIndex: Int?
    var emptyMessage: String = L10n.text("Local usage appears here after the collectors run") {
        didSet { needsDisplay = true }
    }

    private var trackingArea: NSTrackingArea?
    private var hoverPoint: NSPoint?
    override var allowsVibrancy: Bool { false }

    static func buildSlots(points: [UsageDailySeriesPoint],
                           groupBy: UsageDailyGroupBy,
                           range: HistoryRange,
                           now: Date = Date(),
                           calendar: Calendar = .current) -> (slots: [DaySlot], legend: [HistoryLegendItem], hasData: Bool) {
        let days = HistoryCalendarAxis.daySequence(range: range, dataDays: points.map(\.day), now: now, calendar: calendar)
        guard !points.isEmpty else {
            let emptySlots = days.map { DaySlot(day: $0, dayKey: HistoryCalendarAxis.dayKey(for: $0, calendar: calendar), total: 0, count: 0, segments: []) }
            return (emptySlots, [], false)
        }

        let byDayKey = Dictionary(grouping: points, by: \.dayKey)

        switch groupBy {
        case .source:
            let totalsBySource: [SourceMode: Int64] = points.reduce(into: [:]) { acc, pt in
                guard let src = pt.source else { return }
                acc[src] = clampedAdd(acc[src] ?? 0, pt.total)
            }
            let orderedSources = ToolOrder.popular.filter { (totalsBySource[$0] ?? 0) > 0 }
            let legend = orderedSources.map {
                HistoryLegendItem(id: $0.rawValue, label: $0.label, color: HistoryChartPalette.sourceColor($0))
            }
            let slots: [DaySlot] = days.map { day in
                let key = HistoryCalendarAxis.dayKey(for: day, calendar: calendar)
                let dayPoints = byDayKey[key] ?? []
                let bySource = Dictionary(uniqueKeysWithValues: dayPoints.compactMap { pt -> (SourceMode, UsageDailySeriesPoint)? in
                    guard let src = pt.source else { return nil }
                    return (src, pt)
                })
                var segments: [Segment] = []
                var total: Int64 = 0
                var count = 0
                for src in orderedSources {
                    guard let pt = bySource[src], pt.total > 0 else { continue }
                    total = clampedAdd(total, pt.total)
                    count += pt.count
                    segments.append(Segment(
                        id: src.rawValue,
                        label: src.label,
                        color: HistoryChartPalette.sourceColor(src),
                        total: pt.total,
                        input: pt.input,
                        cachedInput: pt.cachedInput,
                        output: pt.output,
                        reasoning: pt.reasoning,
                        count: pt.count
                    ))
                }
                return DaySlot(day: day, dayKey: key, total: total, count: count, segments: segments)
            }
            return (slots, legend, true)

        case .model:
            func normalizedModel(_ raw: String?) -> String {
                let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? L10n.text("Unknown") : trimmed
            }
            var totalsByModel: [String: Int64] = [:]
            for pt in points {
                let name = normalizedModel(pt.model)
                totalsByModel[name] = clampedAdd(totalsByModel[name] ?? 0, pt.total)
            }
            let sortedModels = totalsByModel
                .filter { $0.value > 0 }
                .sorted { lhs, rhs in
                    if lhs.value != rhs.value { return lhs.value > rhs.value }
                    return lhs.key < rhs.key
                }
            let topModels = Array(sortedModels.prefix(5).map(\.key))
            let topSet = Set(topModels)
            let hasOther = sortedModels.count > topModels.count
            let colorForModel: [String: NSColor] = Dictionary(uniqueKeysWithValues: topModels.enumerated().map { idx, model in
                (model, HistoryChartPalette.modelColor(at: idx))
            })

            var legend = topModels.map { model in
                HistoryLegendItem(id: model, label: model, color: colorForModel[model] ?? HistoryChartPalette.otherModelColor)
            }
            if hasOther {
                legend.append(HistoryLegendItem(id: "__other__", label: L10n.text("Other"), color: HistoryChartPalette.otherModelColor))
            }

            let slots: [DaySlot] = days.map { day in
                let key = HistoryCalendarAxis.dayKey(for: day, calendar: calendar)
                let dayPoints = byDayKey[key] ?? []
                var groupedTop: [String: (total: Int64, input: Int64?, cached: Int64?, output: Int64, reasoning: Int64, count: Int)] = [:]
                var otherTotal: Int64 = 0
                var otherInput: Int64?
                var otherCached: Int64?
                var otherOutput: Int64 = 0
                var otherReasoning: Int64 = 0
                var otherCount = 0

                for pt in dayPoints where pt.total > 0 {
                    let name = normalizedModel(pt.model)
                    if topSet.contains(name) {
                        var cur = groupedTop[name] ?? (0, nil, nil, 0, 0, 0)
                        cur.total = clampedAdd(cur.total, pt.total)
                        if let inp = pt.input { cur.input = clampedAdd(cur.input ?? 0, inp) }
                        if let cac = pt.cachedInput { cur.cached = clampedAdd(cur.cached ?? 0, cac) }
                        cur.output = clampedAdd(cur.output, pt.output)
                        cur.reasoning = clampedAdd(cur.reasoning, pt.reasoning)
                        cur.count += pt.count
                        groupedTop[name] = cur
                    } else {
                        otherTotal = clampedAdd(otherTotal, pt.total)
                        if let inp = pt.input { otherInput = clampedAdd(otherInput ?? 0, inp) }
                        if let cac = pt.cachedInput { otherCached = clampedAdd(otherCached ?? 0, cac) }
                        otherOutput = clampedAdd(otherOutput, pt.output)
                        otherReasoning = clampedAdd(otherReasoning, pt.reasoning)
                        otherCount += pt.count
                    }
                }

                var segments: [Segment] = []
                var total: Int64 = 0
                var count = 0
                for model in topModels {
                    guard let entry = groupedTop[model], entry.total > 0 else { continue }
                    total = clampedAdd(total, entry.total)
                    count += entry.count
                    segments.append(Segment(
                        id: model,
                        label: model,
                        color: colorForModel[model] ?? HistoryChartPalette.otherModelColor,
                        total: entry.total,
                        input: entry.input,
                        cachedInput: entry.cached,
                        output: entry.output,
                        reasoning: entry.reasoning,
                        count: entry.count
                    ))
                }
                if otherTotal > 0 {
                    total = clampedAdd(total, otherTotal)
                    count += otherCount
                    segments.append(Segment(
                        id: "__other__",
                        label: L10n.text("Other"),
                        color: HistoryChartPalette.otherModelColor,
                        total: otherTotal,
                        input: otherInput,
                        cachedInput: otherCached,
                        output: otherOutput,
                        reasoning: otherReasoning,
                        count: otherCount
                    ))
                }
                return DaySlot(day: day, dayKey: key, total: total, count: count, segments: segments)
            }
            return (slots, legend, true)

        case .day:
            let color = HistoryChartPalette.modelColor(at: 0)
            let slots: [DaySlot] = days.map { day in
                let key = HistoryCalendarAxis.dayKey(for: day, calendar: calendar)
                guard let pt = byDayKey[key]?.first, pt.total > 0 else {
                    return DaySlot(day: day, dayKey: key, total: 0, count: 0, segments: [])
                }
                let seg = Segment(id: "day", label: L10n.text("Total"), color: color,
                                  total: pt.total, input: pt.input, cachedInput: pt.cachedInput,
                                  output: pt.output, reasoning: pt.reasoning, count: pt.count)
                return DaySlot(day: day, dayKey: key, total: pt.total, count: pt.count, segments: [seg])
            }
            return (slots, [], true)
        }
    }

    func update(points: [UsageDailySeriesPoint],
                groupBy: UsageDailyGroupBy,
                range: HistoryRange,
                now: Date = Date(),
                calendar: Calendar = .current) {
        let built = Self.buildSlots(points: points, groupBy: groupBy, range: range, now: now, calendar: calendar)
        slots = built.slots
        legendItems = built.legend
        hasData = built.hasData
        hoveredSlotIndex = nil
        hoverPoint = nil
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(L10n.text("Daily token breakdown"))
        needsDisplay = true
    }

    private var plotRect: NSRect {
        NSRect(
            x: 52,
            y: 22,
            width: max(0, bounds.width - 62),
            height: max(0, bounds.height - 32)
        )
    }

    func slotCenter(at index: Int) -> NSPoint? {
        guard slots.indices.contains(index), plotRect.width > 0 else { return nil }
        let step = plotRect.width / CGFloat(slots.count)
        let x = plotRect.minX + (CGFloat(index) + 0.5) * step
        return NSPoint(x: x, y: plotRect.midY)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }

    override func mouseMoved(with event: NSEvent) {
        track(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        track(at: nil)
    }

    func track(at location: NSPoint?) {
        hoverPoint = location
        guard hasData, !slots.isEmpty, let location, plotRect.contains(location), plotRect.width > 0 else {
            if hoveredSlotIndex != nil {
                hoveredSlotIndex = nil
                needsDisplay = true
            }
            return
        }
        let step = plotRect.width / CGFloat(slots.count)
        let index = max(0, min(slots.count - 1, Int(floor((location.x - plotRect.minX) / step))))
        if hoveredSlotIndex != index {
            hoveredSlotIndex = index
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let plot = plotRect
        guard plot.width > 10, plot.height > 10 else { return }

        if !hasData || slots.isEmpty {
            drawEmptyMessage(in: bounds)
            return
        }

        let maxTotal = Double(slots.map(\.total).max() ?? 0)
        let axis = HistoryCalendarAxis.niceUpperBound(maxValue: maxTotal, steps: 4)
        HistoryCalendarAxis.drawYAxisAndGrid(plotRect: plot, ticks: axis.ticks, top: axis.top) { value in
            Fmt.compact(value)
        }

        let step = plot.width / CGFloat(slots.count)
        let barWidth: CGFloat
        if slots.count == 1 {
            barWidth = min(48, plot.width * 0.25)
        } else {
            let fillRatio: CGFloat = slots.count <= 7 ? 0.52 : (slots.count <= 31 ? 0.68 : 0.78)
            barWidth = min(42, max(2, step * fillRatio))
        }

        if let hovered = hoveredSlotIndex, slots.indices.contains(hovered) {
            let slotX = plot.minX + CGFloat(hovered) * step
            let highlightRect = NSRect(x: slotX + 1, y: plot.minY, width: max(2, step - 2), height: plot.height)
            HistoryChartPalette.hoverColumnFill.setFill()
            NSBezierPath(roundedRect: highlightRect, xRadius: 4, yRadius: 4).fill()

            let centerX = floor(slotX + step / 2) + 0.5
            let hairline = NSBezierPath()
            hairline.move(to: NSPoint(x: centerX, y: plot.minY))
            hairline.line(to: NSPoint(x: centerX, y: plot.maxY))
            hairline.lineWidth = 1
            HistoryChartPalette.hoverHairline.setStroke()
            hairline.stroke()
        }

        let safeTop = max(axis.top, 1)
        let corner = min(3.0, barWidth / 3.0)
        for (index, slot) in slots.enumerated() where slot.total > 0 {
            let totalHeight = max(2, CGFloat(Double(slot.total) / safeTop) * plot.height)
            let x = plot.minX + CGFloat(index) * step + (step - barWidth) / 2
            let fullBar = NSRect(x: x, y: plot.minY, width: barWidth, height: totalHeight)
            let alphaScale: CGFloat = (hoveredSlotIndex == nil || hoveredSlotIndex == index) ? 1.0 : 0.42

            NSGraphicsContext.saveGraphicsState()
            let clipPath = topRoundedBarPath(rect: fullBar, radius: corner)
            clipPath.addClip()

            var currentY = plot.minY
            for (segIdx, segment) in slot.segments.enumerated() {
                let isLast = segIdx == slot.segments.count - 1
                let segHeight: CGFloat
                if isLast {
                    segHeight = max(0, fullBar.maxY - currentY)
                } else {
                    segHeight = totalHeight * CGFloat(Double(segment.total) / Double(slot.total))
                }
                let segRect = NSRect(x: x, y: currentY, width: barWidth, height: segHeight)
                segment.color.withAlphaComponent(segment.color.alphaComponent * alphaScale).setFill()
                segRect.fill()
                currentY += segHeight
            }
            NSGraphicsContext.restoreGraphicsState()
        }

        HistoryCalendarAxis.drawXAxisLabels(days: slots.map(\.day), plotRect: plot) { index in
            plot.minX + (CGFloat(index) + 0.5) * step
        }

        if let hovered = hoveredSlotIndex, slots.indices.contains(hovered) {
            let slot = slots[hovered]
            let centerX = plot.minX + (CGFloat(hovered) + 0.5) * step
            let barTopY = plot.minY + CGFloat(Double(slot.total) / safeTop) * plot.height
            let anchor = NSPoint(x: centerX, y: min(plot.maxY - 24, max(plot.minY + 36, hoverPoint?.y ?? barTopY)))
            let title = HistoryCalendarAxis.tooltipDayLabel(slot.day)
            let subtitle: String
            if slot.total > 0 {
                subtitle = L10n.text("%@ · %@",
                                     L10n.text("Total: %@", Fmt.compact(slot.total)),
                                     L10n.text("%@ calls", Fmt.compact(Int64(slot.count))))
            } else {
                subtitle = L10n.text("No data")
            }
            let lines = Self.tooltipLines(for: slot)
            HistoryChartTooltipRenderer.draw(title: title, subtitle: subtitle, lines: lines, anchor: anchor, in: bounds)
        }
    }

    private func topRoundedBarPath(rect: NSRect, radius: CGFloat) -> NSBezierPath {
        let r = min(radius, rect.width / 2, rect.height / 2)
        guard r > 0.2 else { return NSBezierPath(rect: rect) }
        let path = NSBezierPath()
        path.move(to: NSPoint(x: rect.minX, y: rect.minY))
        path.line(to: NSPoint(x: rect.maxX, y: rect.minY))
        path.line(to: NSPoint(x: rect.maxX, y: rect.maxY - r))
        path.appendArc(withCenter: NSPoint(x: rect.maxX - r, y: rect.maxY - r), radius: r, startAngle: 0, endAngle: 90)
        path.line(to: NSPoint(x: rect.minX + r, y: rect.maxY))
        path.appendArc(withCenter: NSPoint(x: rect.minX + r, y: rect.maxY - r), radius: r, startAngle: 90, endAngle: 180)
        path.close()
        return path
    }

    private func drawEmptyMessage(in rect: NSRect) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12),
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        let str = NSAttributedString(string: emptyMessage, attributes: attrs)
        let size = str.size()
        str.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2))
    }
}

// MARK: - Usage Heatmap Chart

final class UsageHeatmapChartView: NSView {
    struct DayCell: Equatable {
        let day: Date
        let dayKey: String
        let total: Int64
        let count: Int
        let level: Int
        let inActiveRange: Bool
    }

    private(set) var weeks: [[DayCell?]] = []
    private(set) var cells: [DayCell] = []
    private(set) var hoveredCell: DayCell?
    private(set) var hasData = false
    var emptyMessage: String = L10n.text("Local usage appears here after the collectors run") {
        didSet { needsDisplay = true }
    }

    private var trackingArea: NSTrackingArea?
    private var cachedRects: [(cell: DayCell, rect: NSRect)] = []
    private var cachedBounds: NSRect = .zero
    override var allowsVibrancy: Bool { false }

    static func buildGrid(points: [UsageDailyPoint],
                          range: HistoryRange,
                          now: Date = Date(),
                          calendar: Calendar = .current) -> (weeks: [[DayCell?]], cells: [DayCell], hasData: Bool) {
        let today = calendar.startOfDay(for: now)
        let latestDataDay = points.map { calendar.startOfDay(for: $0.day) }.max()
        let endDay = max(today, latestDataDay ?? today)
        let activeStart = range.from(now: now, calendar: calendar)
            ?? (points.map { calendar.startOfDay(for: $0.day) }.min() ?? today)

        let defaultSpanWeeks = 20
        let minGridStart = calendar.date(byAdding: .day, value: -(defaultSpanWeeks * 7 - 1), to: endDay) ?? endDay
        let earliestDesired: Date
        switch range {
        case .today, .week, .month:
            earliestDesired = min(activeStart, minGridStart)
        case .all:
            let earliestData = points.map { calendar.startOfDay(for: $0.day) }.min() ?? minGridStart
            let capStart = calendar.date(byAdding: .day, value: -(52 * 7 - 1), to: endDay) ?? earliestData
            earliestDesired = min(minGridStart, max(earliestData, capStart))
        }

        // Align grid start to Monday (row 0 = Monday ... row 6 = Sunday).
        func mondayIndex(for date: Date) -> Int {
            let weekday = calendar.component(.weekday, from: date) // 1=Sun, 2=Mon...7=Sat
            return (weekday + 5) % 7
        }
        let leadingOffset = mondayIndex(for: earliestDesired)
        let gridStart = calendar.date(byAdding: .day, value: -leadingOffset, to: earliestDesired) ?? earliestDesired

        let pointMap = Dictionary(uniqueKeysWithValues: points.map { ($0.dayKey, $0) })
        let positiveTotals = points.map(\.total).filter { $0 > 0 }
        let minLog = positiveTotals.min().map { log1p(Double($0)) } ?? 0
        let maxLog = positiveTotals.max().map { log1p(Double($0)) } ?? 0

        func level(for total: Int64) -> Int {
            guard total > 0 else { return 0 }
            if maxLog <= minLog + 0.0001 { return 3 }
            let norm = (log1p(Double(total)) - minLog) / (maxLog - minLog)
            if norm < 0.25 { return 1 }
            if norm < 0.55 { return 2 }
            if norm < 0.80 { return 3 }
            return 4
        }

        var weeks: [[DayCell?]] = []
        var currentWeek = Array<DayCell?>(repeating: nil, count: 7)
        var allCells: [DayCell] = []
        var cursor = gridStart
        var guardDays = 0

        while cursor <= endDay && guardDays < 400 {
            let row = mondayIndex(for: cursor)
            if row == 0 && !currentWeek.allSatisfy({ $0 == nil }) {
                weeks.append(currentWeek)
                currentWeek = Array<DayCell?>(repeating: nil, count: 7)
            }
            let key = HistoryCalendarAxis.dayKey(for: cursor, calendar: calendar)
            let point = pointMap[key]
            let total = point?.total ?? 0
            let count = point?.count ?? 0
            let inRange = cursor >= activeStart && cursor <= endDay
            let cell = DayCell(day: cursor, dayKey: key, total: total, count: count,
                               level: level(for: total), inActiveRange: inRange)
            currentWeek[row] = cell
            allCells.append(cell)
            guard let next = calendar.date(byAdding: .day, value: 1, to: cursor) else { break }
            cursor = next
            guardDays += 1
        }
        if !currentWeek.allSatisfy({ $0 == nil }) {
            weeks.append(currentWeek)
        }
        return (weeks, allCells, !positiveTotals.isEmpty)
    }

    func update(points: [UsageDailyPoint],
                range: HistoryRange,
                now: Date = Date(),
                calendar: Calendar = .current) {
        let built = Self.buildGrid(points: points, range: range, now: now, calendar: calendar)
        weeks = built.weeks
        cells = built.cells
        hasData = built.hasData
        hoveredCell = nil
        cachedBounds = .zero
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(L10n.text("Daily activity heatmap"))
        needsDisplay = true
    }

    private func computeLayout() -> (rects: [(cell: DayCell, rect: NSRect)], cellSize: CGFloat, gap: CGFloat, gridOrigin: NSPoint, visibleWeeks: [[DayCell?]]) {
        let leftAxisWidth: CGFloat = 34
        let topMonthHeight: CGFloat = 18
        let bottomLegendHeight: CGFloat = 18
        let availWidth = max(0, bounds.width - leftAxisWidth - 12)
        let availHeight = max(0, bounds.height - topMonthHeight - bottomLegendHeight - 6)
        guard availWidth > 20, availHeight > 20, !weeks.isEmpty else {
            return ([], 0, 0, .zero, [])
        }
        let gap: CGFloat = 3
        let maxCellByHeight = floor((availHeight - gap * 6) / 7)
        let cellSize = max(8, min(16, maxCellByHeight))
        let maxVisibleCols = max(1, Int(floor((availWidth + gap) / (cellSize + gap))))
        let visibleWeeks = weeks.count > maxVisibleCols ? Array(weeks.suffix(maxVisibleCols)) : weeks

        let totalGridWidth = CGFloat(visibleWeeks.count) * cellSize + CGFloat(max(0, visibleWeeks.count - 1)) * gap
        let totalGridHeight = 7 * cellSize + 6 * gap
        let originX = leftAxisWidth + max(0, floor((availWidth - totalGridWidth) / 2))
        let originY = bottomLegendHeight + max(0, floor((availHeight - totalGridHeight) / 2))

        var rects: [(cell: DayCell, rect: NSRect)] = []
        for (col, week) in visibleWeeks.enumerated() {
            let x = originX + CGFloat(col) * (cellSize + gap)
            for row in 0..<7 {
                guard let cell = week[row] else { continue }
                // Row 0 (Monday) at top, row 6 (Sunday) at bottom.
                let y = originY + CGFloat(6 - row) * (cellSize + gap)
                rects.append((cell, NSRect(x: x, y: y, width: cellSize, height: cellSize)))
            }
        }
        return (rects, cellSize, gap, NSPoint(x: originX, y: originY), visibleWeeks)
    }

    private func resolvedRects() -> [(cell: DayCell, rect: NSRect)] {
        if cachedBounds != bounds {
            cachedBounds = bounds
            cachedRects = computeLayout().rects
        }
        return cachedRects
    }

    func cellRect(forDayKey dayKey: String) -> NSRect? {
        resolvedRects().first(where: { $0.cell.dayKey == dayKey })?.rect
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        cachedBounds = .zero
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }

    override func mouseMoved(with event: NSEvent) {
        track(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        track(at: nil)
    }

    func track(at location: NSPoint?) {
        guard hasData, let location else {
            if hoveredCell != nil {
                hoveredCell = nil
                needsDisplay = true
            }
            return
        }
        let hit = resolvedRects().first { $0.rect.insetBy(dx: -1.5, dy: -1.5).contains(location) }?.cell
        if hit != hoveredCell {
            hoveredCell = hit
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if !hasData {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 12),
                .foregroundColor: NSColor.secondaryLabelColor
            ]
            let str = NSAttributedString(string: emptyMessage, attributes: attrs)
            let size = str.size()
            str.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2))
            return
        }

        let layout = computeLayout()
        cachedBounds = bounds
        cachedRects = layout.rects
        guard !layout.rects.isEmpty else { return }

        let corner = min(3.0, layout.cellSize * 0.25)
        var hoveredRect: NSRect?
        for (cell, rect) in layout.rects {
            let color = HistoryChartPalette.heatmapColor(level: cell.level, inActiveRange: cell.inActiveRange)
            color.setFill()
            NSBezierPath(roundedRect: rect, xRadius: corner, yRadius: corner).fill()
            if cell == hoveredCell {
                hoveredRect = rect
            }
        }

        // Weekday labels (Mon, Wed, Fri -> rows 0, 2, 4).
        let labelAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 9.5, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        var cal = Calendar.current
        cal.locale = Locale(identifier: L10n.language)
        let symbols = cal.shortWeekdaySymbols // 0=Sun, 1=Mon, 2=Tue, 3=Wed, 4=Thu, 5=Fri, 6=Sat
        let rowToWeekday = [(0, 1), (2, 3), (4, 5)]
        for (row, weekdayIdx) in rowToWeekday where symbols.indices.contains(weekdayIdx) {
            let text = NSAttributedString(string: symbols[weekdayIdx], attributes: labelAttrs)
            let size = text.size()
            let y = layout.gridOrigin.y + CGFloat(6 - row) * (layout.cellSize + layout.gap) + (layout.cellSize - size.height) / 2
            text.draw(at: NSPoint(x: layout.gridOrigin.x - size.width - 7, y: y))
        }

        // Month labels across top with overlap prevention.
        let gridTopY = layout.gridOrigin.y + 7 * layout.cellSize + 6 * layout.gap + 4
        var lastMonth = -1
        var lastMonthMaxX: CGFloat = -CGFloat.greatestFiniteMagnitude
        for (col, week) in layout.visibleWeeks.enumerated() {
            guard let firstDay = week.compactMap({ $0?.day }).first else { continue }
            let month = cal.component(.month, from: firstDay)
            if month != lastMonth {
                let x = layout.gridOrigin.x + CGFloat(col) * (layout.cellSize + layout.gap)
                if x >= lastMonthMaxX + 10 {
                    let text = NSAttributedString(string: HistoryCalendarAxis.shortMonthLabel(firstDay), attributes: labelAttrs)
                    let size = text.size()
                    if x + size.width <= bounds.maxX - 4 {
                        text.draw(at: NSPoint(x: x, y: gridTopY))
                        lastMonthMaxX = x + size.width
                    }
                }
                lastMonth = month
            }
        }

        // Bottom-right scale legend: Less [0][1][2][3][4] More
        let moreText = NSAttributedString(string: L10n.text("More"), attributes: labelAttrs)
        let lessText = NSAttributedString(string: L10n.text("Less"), attributes: labelAttrs)
        let swatch: CGFloat = 9
        let swatchGap: CGFloat = 3
        let legendY: CGFloat = 2
        var cursorX = layout.gridOrigin.x + CGFloat(layout.visibleWeeks.count) * layout.cellSize +
            CGFloat(max(0, layout.visibleWeeks.count - 1)) * layout.gap
        let moreSize = moreText.size()
        cursorX -= ceil(moreSize.width)
        moreText.draw(at: NSPoint(x: cursorX, y: legendY))
        cursorX -= 5
        for level in stride(from: 4, through: 0, by: -1) {
            cursorX -= swatch
            let rect = NSRect(x: cursorX, y: legendY + (moreSize.height - swatch) / 2, width: swatch, height: swatch)
            HistoryChartPalette.heatmapColor(level: level, inActiveRange: true).setFill()
            NSBezierPath(roundedRect: rect, xRadius: 2, yRadius: 2).fill()
            cursorX -= swatchGap
        }
        let lessSize = lessText.size()
        cursorX -= 2 + ceil(lessSize.width)
        lessText.draw(at: NSPoint(x: cursorX, y: legendY))

        if let cell = hoveredCell, let rect = hoveredRect {
            NSColor.labelColor.withAlphaComponent(0.75).setStroke()
            let strokePath = NSBezierPath(roundedRect: rect.insetBy(dx: -0.5, dy: -0.5), xRadius: corner + 0.5, yRadius: corner + 0.5)
            strokePath.lineWidth = 1.4
            strokePath.stroke()

            let title = HistoryCalendarAxis.tooltipDayLabel(cell.day)
            let lines: [HistoryChartTooltipRenderer.Line]
            if cell.total > 0 {
                lines = [
                    .init(label: L10n.text("Total"), value: "\(Fmt.compact(cell.total)) (\(Fmt.int(cell.total)))", emphasized: true),
                    .init(label: L10n.text("Calls"), value: Fmt.int(Int64(cell.count)))
                ]
            } else {
                lines = [.init(label: L10n.text("No data"), value: "")]
            }
            HistoryChartTooltipRenderer.draw(
                title: title,
                lines: lines,
                anchor: NSPoint(x: rect.midX, y: rect.midY),
                in: bounds
            )
        }
    }
}

// MARK: - Speed Multi-Basis Trend Chart

final class SpeedTrendChartView: NSView {
    struct BasisSeries: Equatable {
        let group: SpeedBasisGroup
        let pointsByDayKey: [String: SpeedDailyPoint]
    }

    private(set) var days: [Date] = []
    private(set) var dayKeys: [String] = []
    private(set) var series: [BasisSeries] = []
    private(set) var legendItems: [HistoryLegendItem] = []
    private(set) var metric: SpeedChartMetric = .median
    private(set) var hasData = false
    private(set) var hoveredDayIndex: Int?
    var emptyMessage: String = L10n.text("No history samples yet") {
        didSet { needsDisplay = true }
    }

    private var trackingArea: NSTrackingArea?
    private var hoverPoint: NSPoint?
    override var allowsVibrancy: Bool { false }

    static func buildSeries(points: [SpeedDailyPoint],
                            range: HistoryRange,
                            now: Date = Date(),
                            calendar: Calendar = .current) -> (days: [Date], dayKeys: [String], series: [BasisSeries], legend: [HistoryLegendItem], hasData: Bool) {
        let days = HistoryCalendarAxis.daySequence(range: range, dataDays: points.map(\.day), now: now, calendar: calendar)
        let dayKeys = days.map { HistoryCalendarAxis.dayKey(for: $0, calendar: calendar) }
        guard !points.isEmpty else {
            return (days, dayKeys, [], [], false)
        }
        let grouped = Dictionary(grouping: points, by: \.basisGroup)
        var series: [BasisSeries] = []
        var legend: [HistoryLegendItem] = []
        for group in SpeedBasisGroup.allCases {
            guard let groupPoints = grouped[group], !groupPoints.isEmpty else { continue }
            let map = Dictionary(uniqueKeysWithValues: groupPoints.map { ($0.dayKey, $0) })
            series.append(BasisSeries(group: group, pointsByDayKey: map))
            legend.append(HistoryLegendItem(
                id: group.rawValue,
                label: group.label,
                color: HistoryChartPalette.basisColor(for: group),
                isLine: true
            ))
        }
        return (days, dayKeys, series, legend, !series.isEmpty)
    }

    func update(points: [SpeedDailyPoint],
                range: HistoryRange,
                metric: SpeedChartMetric,
                now: Date = Date(),
                calendar: Calendar = .current) {
        let built = Self.buildSeries(points: points, range: range, now: now, calendar: calendar)
        self.days = built.days
        self.dayKeys = built.dayKeys
        self.series = built.series
        self.legendItems = built.legend
        self.metric = metric
        self.hasData = built.hasData
        self.hoveredDayIndex = nil
        self.hoverPoint = nil
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(L10n.text("Speed trend by basis"))
        needsDisplay = true
    }

    private var plotRect: NSRect {
        NSRect(
            x: 52,
            y: 22,
            width: max(0, bounds.width - 66),
            height: max(0, bounds.height - 32)
        )
    }

    func dayCenterX(at index: Int) -> CGFloat? {
        guard days.indices.contains(index), plotRect.width > 0 else { return nil }
        if days.count == 1 { return plotRect.midX }
        return plotRect.minX + plotRect.width * CGFloat(index) / CGFloat(days.count - 1)
    }

    private func metricValue(for point: SpeedDailyPoint) -> Double {
        metric == .median ? point.median : point.mean
    }

    var visibleMaxValue: Double {
        let visibleValues = series.flatMap { entry in
            dayKeys.compactMap { entry.pointsByDayKey[$0].map(metricValue(for:)) }
        }
        return visibleValues.max() ?? 1
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }

    override func mouseMoved(with event: NSEvent) {
        track(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        track(at: nil)
    }

    func track(at location: NSPoint?) {
        hoverPoint = location
        guard hasData, !days.isEmpty, let location, plotRect.insetBy(dx: -8, dy: 0).contains(location), plotRect.width > 0 else {
            if hoveredDayIndex != nil {
                hoveredDayIndex = nil
                needsDisplay = true
            }
            return
        }
        let index: Int
        if days.count == 1 {
            index = 0
        } else {
            let fraction = (location.x - plotRect.minX) / plotRect.width
            index = max(0, min(days.count - 1, Int((fraction * CGFloat(days.count - 1)).rounded())))
        }
        if hoveredDayIndex != index {
            hoveredDayIndex = index
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let plot = plotRect
        guard plot.width > 10, plot.height > 10 else { return }

        if !hasData || days.isEmpty {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 12),
                .foregroundColor: NSColor.secondaryLabelColor
            ]
            let str = NSAttributedString(string: emptyMessage, attributes: attrs)
            let size = str.size()
            str.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2))
            return
        }

        let maxValue = visibleMaxValue
        let axis = HistoryCalendarAxis.niceUpperBound(maxValue: maxValue, steps: 4)
        let safeTop = max(axis.top, 0.1)

        HistoryCalendarAxis.drawYAxisAndGrid(plotRect: plot, ticks: axis.ticks, top: safeTop) { value in
            value == 0 ? "0" : Fmt.tps(value)
        }

        if let hovered = hoveredDayIndex, let hx = dayCenterX(at: hovered) {
            let hairline = NSBezierPath()
            hairline.move(to: NSPoint(x: floor(hx) + 0.5, y: plot.minY))
            hairline.line(to: NSPoint(x: floor(hx) + 0.5, y: plot.maxY))
            hairline.lineWidth = 1
            HistoryChartPalette.hoverHairline.setStroke()
            hairline.stroke()
        }

        // Draw each SpeedBasisGroup independently — never connect across different measurement bases.
        let maxBridgeDays = 7
        for entry in series {
            let color = HistoryChartPalette.basisColor(for: entry.group)
            var segments: [[NSPoint]] = []
            var allDots: [(index: Int, point: NSPoint, data: SpeedDailyPoint)] = []
            var lastDayIdx: Int?

            for (idx, key) in dayKeys.enumerated() {
                guard let daily = entry.pointsByDayKey[key], let x = dayCenterX(at: idx) else { continue }
                let val = metricValue(for: daily)
                let y = plot.minY + plot.height * CGFloat(val / safeTop)
                let pt = NSPoint(x: x, y: y)
                if let prev = lastDayIdx, idx - prev <= maxBridgeDays, !segments.isEmpty {
                    segments[segments.count - 1].append(pt)
                } else {
                    segments.append([pt])
                }
                lastDayIdx = idx
                allDots.append((idx, pt, daily))
            }

            let linePath = CallHistoryView.linePath(segments)
            linePath.lineWidth = 2.4
            linePath.lineCapStyle = .round
            linePath.lineJoinStyle = .round
            color.setStroke()
            linePath.stroke()

            let dotRadius: CGFloat = days.count <= 14 ? 3.2 : 2.5
            for dot in allDots {
                let isHovered = hoveredDayIndex == dot.index
                if isHovered {
                    let halo = NSRect(x: dot.point.x - 6.5, y: dot.point.y - 6.5, width: 13, height: 13)
                    color.withAlphaComponent(0.24).setFill()
                    NSBezierPath(ovalIn: halo).fill()
                }
                let r = isHovered ? 4.2 : dotRadius
                let rect = NSRect(x: dot.point.x - r, y: dot.point.y - r, width: r * 2, height: r * 2)
                color.setFill()
                NSBezierPath(ovalIn: rect).fill()
            }
        }

        HistoryCalendarAxis.drawXAxisLabels(days: days, plotRect: plot) { index in
            dayCenterX(at: index) ?? plot.minX
        }

        if let hovered = hoveredDayIndex, days.indices.contains(hovered), let hx = dayCenterX(at: hovered) {
            let key = dayKeys[hovered]
            let title = HistoryCalendarAxis.tooltipDayLabel(days[hovered])
            var lines: [HistoryChartTooltipRenderer.Line] = []
            for entry in series {
                guard let daily = entry.pointsByDayKey[key] else { continue }
                let color = HistoryChartPalette.basisColor(for: entry.group)
                let primary: String
                let otherMetric: String
                if metric == .median {
                    primary = L10n.text("Median: %@ tok/s", Fmt.tps(daily.median))
                    otherMetric = L10n.text("Mean: %@ tok/s", Fmt.tps(daily.mean))
                } else {
                    primary = L10n.text("Mean: %@ tok/s", Fmt.tps(daily.mean))
                    otherMetric = L10n.text("Median: %@ tok/s", Fmt.tps(daily.median))
                }
                let secondary = [
                    otherMetric,
                    L10n.text("P90: %@ tok/s", Fmt.tps(daily.p90)),
                    L10n.text("%@ samples", Fmt.compact(Int64(daily.count)))
                ].joined(separator: " · ")
                lines.append(.init(color: color, label: entry.group.label, value: primary, emphasized: true))
                lines.append(.init(color: nil, label: "  " + secondary, value: "", emphasized: false))
            }
            if lines.isEmpty {
                lines = [.init(label: L10n.text("No data"), value: "")]
            }
            let anchorY = hoverPoint?.y ?? plot.midY
            HistoryChartTooltipRenderer.draw(title: title, lines: lines, anchor: NSPoint(x: hx, y: anchorY), in: bounds)
        }
    }
}
