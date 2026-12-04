import AppKit

// No NSMenu items, card frames, or menu windows are moved during menu tracking.
// A lightweight image follows the pointer; only a successful drop changes order.
enum MenuCardReorder {
    struct Destination: Equatable {
        let index: Int
        let slot: Int
        /// In a horizontal multi-row grid, distinguishes the trailing edge of a non-final
        /// row (`rowEnd + 1`, `atRowEnd == true`) from the leading edge of the next row
        /// (`nextRowStart`, `atRowEnd == false`), which share the same insertion slot index.
        let atRowEnd: Bool

        init(index: Int, slot: Int, atRowEnd: Bool = false) {
            self.index = index
            self.slot = slot
            self.atRowEnd = atRowEnd
        }
    }

    static func hasMultipleRows(frames: [NSRect]) -> Bool {
        guard let firstMidY = frames.first?.midY else { return false }
        return frames.dropFirst().contains { abs($0.midY - firstMidY) > 4 }
    }

    private static func visualRows(for frames: [NSRect]) -> [[Int]] {
        var groups: [(midY: CGFloat, indices: [Int])] = []
        for (index, frame) in frames.enumerated() {
            if let existing = groups.firstIndex(where: { abs($0.midY - frame.midY) <= 4 }) {
                groups[existing].indices.append(index)
            } else {
                groups.append((midY: frame.midY, indices: [index]))
            }
        }
        // AppKit screen and unflipped view coordinates increase Y upwards: sort top-to-bottom.
        groups.sort { $0.midY > $1.midY }
        return groups.map { group in
            group.indices.sorted { frames[$0].midX < frames[$1].midX }
        }
    }

    static func destination(at point: NSPoint, frames: [NSRect], from index: Int, vertical: Bool = false) -> Destination? {
        guard frames.count > 1, frames.indices.contains(index),
              frames.dropFirst().reduce(frames[0], { $0.union($1) }).contains(point) else { return nil }
        if vertical {
            // Screen Y increases upwards; vertical slots run top to bottom.
            let slot = frames.firstIndex { point.y >= $0.midY } ?? frames.count
            let destination = slot > index ? slot - 1 : slot
            return destination == index ? nil : Destination(index: destination, slot: slot)
        }

        let rows = visualRows(for: frames)
        guard !rows.isEmpty else { return nil }

        let targetRow: [Int]
        if rows.count == 1 {
            targetRow = rows[0]
        } else if let containing = rows.first(where: { row in
            let minY = row.map { frames[$0].minY }.min() ?? 0
            let maxY = row.map { frames[$0].maxY }.max() ?? 0
            return point.y >= minY && point.y <= maxY
        }) {
            targetRow = containing
        } else {
            // Inside an inter-row gap: pick the vertically closest row so the indicator never flickers.
            targetRow = rows.min { lhs, rhs in
                let lhsMidY = lhs.map { frames[$0].midY }.reduce(0, +) / CGFloat(lhs.count)
                let rhsMidY = rhs.map { frames[$0].midY }.reduce(0, +) / CGFloat(rhs.count)
                return abs(point.y - lhsMidY) < abs(point.y - rhsMidY)
            } ?? rows[0]
        }

        guard let rowEnd = targetRow.last else { return nil }
        let slot: Int
        let atRowEnd: Bool
        if let match = targetRow.first(where: { point.x < frames[$0].midX }) {
            slot = match
            atRowEnd = false
        } else {
            slot = rowEnd + 1
            atRowEnd = slot < frames.count
        }
        let destination = slot > index ? slot - 1 : slot
        return destination == index ? nil : Destination(index: destination, slot: slot, atRowEnd: atRowEnd)
    }

    static func insertionLineFrame(for target: Destination, cardFrames: [NSRect], vertical: Bool, isFlipped: Bool) -> NSRect {
        guard !cardFrames.isEmpty else { return .zero }
        if vertical {
            let atBottom = target.slot >= cardFrames.count
            let frame = cardFrames[min(target.slot, cardFrames.count - 1)]
            let y = isFlipped == atBottom ? frame.maxY - 2 : frame.minY
            return NSRect(x: frame.minX, y: y, width: frame.width, height: 2)
        } else {
            let atTrailing = target.atRowEnd || target.slot >= cardFrames.count
            let cardIndex = atTrailing
                ? max(0, min(target.slot - 1, cardFrames.count - 1))
                : max(0, min(target.slot, cardFrames.count - 1))
            let frame = cardFrames[cardIndex]
            let x = atTrailing ? frame.maxX - 2 : frame.minX
            return NSRect(x: x, y: frame.minY + 8, width: 2, height: frame.height - 16)
        }
    }

    static func trackClick(_ card: SummaryMenuView, event: NSEvent,
                           onTrackingChange: ((Bool) -> Void)? = nil,
                           onClick: () -> Void) {
        guard let window = card.window else { return }
        onTrackingChange?(true)
        defer { onTrackingChange?(false) }
        while card.window === window && window.isVisible {
            guard let next = NSApp.nextEvent(matching: [.leftMouseDragged, .leftMouseUp, .keyDown],
                until: Date(timeIntervalSinceNow: 0.1), inMode: .eventTracking, dequeue: true) else { continue }
            if next.type == .keyDown {
                if next.keyCode == 53 { continue }
                NSApp.sendEvent(next)
                continue
            }
            if next.type == .leftMouseUp {
                let local = card.convert(next.locationInWindow, from: nil)
                if next.window === window && card.bounds.contains(local) {
                    onClick()
                }
                return
            }
        }
    }

    static func track(_ card: SummaryMenuView, event: NSEvent, cards: [SummaryMenuView], vertical: Bool,
                      onTrackingChange: ((Bool) -> Void)? = nil,
                      onClick: (() -> Void)? = nil,
                      onDrop: (Int) -> Void) {
        guard cards.count > 1, let from = cards.firstIndex(where: { $0 === card }),
              let window = card.window, let root = window.contentView,
              cards.allSatisfy({ $0.window === window }) else { return }
        onTrackingChange?(true)
        let frames = cards.map { window.convertToScreen($0.convert($0.bounds, to: nil)) }
        let rootFrames = cards.map { $0.convert($0.bounds, to: root) }
        let isMultiRow = !vertical && hasMultipleRows(frames: frames)
        let start = window.convertPoint(toScreen: event.locationInWindow)
        let originalFrame = card.convert(card.bounds, to: root)
        var preview: NSImageView?
        var insertionLine: NSView?
        var dragging = false
        var cancelled = false
        var pushedCursor = false
        defer {
            preview?.removeFromSuperview()
            insertionLine?.removeFromSuperview()
            card.isDragging = false
            if pushedCursor { NSCursor.pop() }
            onTrackingChange?(false)
        }

        while card.window === window && window.isVisible {
            guard let next = NSApp.nextEvent(matching: [.leftMouseDragged, .leftMouseUp, .keyDown],
                until: Date(timeIntervalSinceNow: 0.1), inMode: .eventTracking, dequeue: true) else { continue }
            if next.type == .keyDown {
                if next.keyCode == 53 {
                    cancelled = true
                    preview?.removeFromSuperview()
                    preview = nil
                    insertionLine?.removeFromSuperview()
                    insertionLine = nil
                    card.isDragging = false
                    if pushedCursor { NSCursor.pop(); pushedCursor = false }
                    // Consume the eventual release too; otherwise NSMenu treats it as a menu click.
                    continue
                }
                NSApp.sendEvent(next)
                continue
            }
            if cancelled {
                if next.type == .leftMouseUp { return }
                continue
            }
            let point = next.window.map { $0.convertPoint(toScreen: next.locationInWindow) } ?? NSEvent.mouseLocation
            let dragDistance = vertical ? abs(point.y - start.y) : hypot(point.x - start.x, point.y - start.y)
            if !dragging && next.type == .leftMouseDragged && dragDistance >= 5 {
                dragging = true
                preview = makePreview(card, in: root, frame: originalFrame)
                let line = NSView()
                line.wantsLayer = true
                line.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
                line.layer?.cornerRadius = 1
                // Keep the insertion line above the floating card, not hidden behind it.
                root.addSubview(line)
                insertionLine = line
                card.isDragging = true
                NSCursor.closedHand.push()
                pushedCursor = true
            }
            let target = dragging ? destination(at: point, frames: frames, from: from, vertical: vertical) : nil
            insertionLine?.isHidden = target == nil
            if let target {
                insertionLine?.frame = insertionLineFrame(
                    for: target,
                    cardFrames: rootFrames,
                    vertical: vertical,
                    isFlipped: root.isFlipped
                )
            }
            if let preview {
                let dx = vertical ? 0 : (point.x - start.x)
                let dy = (vertical || isMultiRow) ? (root.isFlipped ? -1 : 1) * (point.y - start.y) : 0
                preview.setFrameOrigin(NSPoint(x: originalFrame.minX + dx, y: originalFrame.minY + dy))
            }
            if next.type == .leftMouseUp {
                if !dragging {
                    let local = card.convert(next.locationInWindow, from: nil)
                    if next.window === window && card.bounds.contains(local) {
                        onClick?()
                    }
                } else if let target {
                    onDrop(target.index)
                }
                return
            }
        }
    }

    private static func makePreview(_ card: NSView, in root: NSView, frame: NSRect) -> NSImageView? {
        guard let bitmap = card.bitmapImageRepForCachingDisplay(in: card.bounds) else { return nil }
        card.cacheDisplay(in: card.bounds, to: bitmap)
        let image = NSImage(size: card.bounds.size)
        image.addRepresentation(bitmap)
        let preview = NSImageView(frame: frame)
        preview.image = image
        preview.imageScaling = .scaleNone
        preview.alphaValue = 0.5
        preview.wantsLayer = true
        preview.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        preview.layer?.cornerRadius = 6
        preview.layer?.shadowColor = NSColor.black.cgColor
        preview.layer?.shadowOpacity = 0.15
        preview.layer?.shadowRadius = 5
        preview.layer?.shadowOffset = NSSize(width: 0, height: -2)
        root.addSubview(preview)
        return preview
    }
}
