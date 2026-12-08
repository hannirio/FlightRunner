import AppKit
import Combine
import SwiftUI

// MARK: - 4-Corner Resize Geometry & Native Cursors

enum ResizeCorner: CaseIterable, Equatable {
    case topLeft
    case topRight
    case bottomLeft
    case bottomRight

    var adjustsLeft: Bool { self == .topLeft || self == .bottomLeft }
    var adjustsRight: Bool { self == .topRight || self == .bottomRight }
    var adjustsTop: Bool { self == .topLeft || self == .topRight }
    var adjustsBottom: Bool { self == .bottomLeft || self == .bottomRight }
}

private enum ResizeCursorFactory {
    static let nwseFallback: NSCursor = makeDiagonalCursor(nwToSe: true)
    static let neswFallback: NSCursor = makeDiagonalCursor(nwToSe: false)

    static func cursor(for corner: ResizeCorner) -> NSCursor {
        if #available(macOS 15.0, *) {
            switch corner {
            case .topLeft:
                return .frameResize(position: .topLeft, directions: .all)
            case .topRight:
                return .frameResize(position: .topRight, directions: .all)
            case .bottomLeft:
                return .frameResize(position: .bottomLeft, directions: .all)
            case .bottomRight:
                return .frameResize(position: .bottomRight, directions: .all)
            }
        }

        switch corner {
        case .topLeft, .bottomRight:
            return nwseFallback
        case .topRight, .bottomLeft:
            return neswFallback
        }
    }

    /// Crisp HiDPI vector diagonal double-arrow cursor fallback for macOS 14.
    private static func makeDiagonalCursor(nwToSe: Bool) -> NSCursor {
        let size = NSSize(width: 20, height: 20)
        let image = NSImage(size: size, flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.translateBy(x: rect.midX, y: rect.midY)
            ctx.rotate(by: nwToSe ? -.pi / 4 : .pi / 4)

            let arrowPath = CGMutablePath()
            arrowPath.move(to: CGPoint(x: -7.5, y: 0))
            arrowPath.addLine(to: CGPoint(x: -3.2, y: 3.6))
            arrowPath.addLine(to: CGPoint(x: -3.2, y: 1.3))
            arrowPath.addLine(to: CGPoint(x: 3.2, y: 1.3))
            arrowPath.addLine(to: CGPoint(x: 3.2, y: 3.6))
            arrowPath.addLine(to: CGPoint(x: 7.5, y: 0))
            arrowPath.addLine(to: CGPoint(x: 3.2, y: -3.6))
            arrowPath.addLine(to: CGPoint(x: 3.2, y: -1.3))
            arrowPath.addLine(to: CGPoint(x: -3.2, y: -1.3))
            arrowPath.addLine(to: CGPoint(x: -3.2, y: -3.6))
            arrowPath.closeSubpath()

            ctx.setLineJoin(.round)
            ctx.setLineWidth(2.2)
            ctx.setStrokeColor(NSColor.white.cgColor)
            ctx.addPath(arrowPath)
            ctx.strokePath()

            ctx.setFillColor(NSColor.black.cgColor)
            ctx.addPath(arrowPath)
            ctx.fillPath()
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: 10, y: 10))
    }
}

// MARK: - Isolated Corner Resize Handle (keeps 99%+ of window natively draggable!)

final class CornerResizeHandleView: NSView {
    static let handleSpan: CGFloat = 20.0

    let corner: ResizeCorner

    var isLocked: Bool = false {
        didSet {
            isHidden = isLocked
            if isLocked {
                clearHoverAndCursor()
            }
        }
    }

    var cornerRadius: CGFloat = 20 {
        didSet {
            if abs(cornerRadius - oldValue) > 0.5 {
                needsDisplay = true
            }
        }
    }

    var onBeginResize: ((ResizeCorner) -> Void)?
    var onContinueResize: ((ResizeCorner) -> Void)?
    var onEndResize: ((ResizeCorner, Bool) -> Void)?
    var onDoubleClickReset: (() -> Void)?

    private var isHovered: Bool = false
    private var isDragging: Bool = false
    private var hasDraggedBeyondThreshold: Bool = false
    private var dragStartScreenPoint: NSPoint = .zero
    private var trackingAreaRef: NSTrackingArea?

    // Chamfered corner limit keeps clear of interior circular buttons even in compact density
    private let diagonalSumLimit: CGFloat = 26.5

    init(corner: ResizeCorner) {
        self.corner = corner
        super.init(frame: NSRect(x: 0, y: 0, width: Self.handleSpan, height: Self.handleSpan))
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override var isOpaque: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        !isLocked
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .cursorUpdate, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    private func isInsideCornerZone(_ local: NSPoint) -> Bool {
        guard bounds.contains(local) else { return false }
        let dx = corner.adjustsLeft ? local.x : (bounds.width - local.x)
        let dy = corner.adjustsBottom ? local.y : (bounds.height - local.y)
        return (dx + dy) <= diagonalSumLimit
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isLocked, !isHidden else { return nil }
        let local = convert(point, from: superview)
        return isInsideCornerZone(local) ? self : nil
    }

    override func cursorUpdate(with event: NSEvent) {
        guard !isLocked, (isDragging || isHovered) else { return }
        ResizeCursorFactory.cursor(for: corner).set()
    }

    override func mouseEntered(with event: NSEvent) {
        guard !isLocked, !isDragging else { return }
        updateHover(for: event)
    }

    override func mouseMoved(with event: NSEvent) {
        guard !isLocked, !isDragging else { return }
        updateHover(for: event)
    }

    override func mouseExited(with event: NSEvent) {
        guard !isDragging else { return }
        clearHoverAndCursor()
    }

    override func mouseDown(with event: NSEvent) {
        guard !isLocked else {
            super.mouseDown(with: event)
            return
        }
        let local = convert(event.locationInWindow, from: nil)
        guard isInsideCornerZone(local) else {
            super.mouseDown(with: event)
            return
        }

        if event.clickCount == 2 {
            isDragging = false
            onDoubleClickReset?()
            return
        }

        isDragging = true
        isHovered = true
        hasDraggedBeyondThreshold = false
        dragStartScreenPoint = NSEvent.mouseLocation
        ResizeCursorFactory.cursor(for: corner).set()
        needsDisplay = true
        onBeginResize?(corner)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging else {
            super.mouseDragged(with: event)
            return
        }
        let nowPt = NSEvent.mouseLocation
        if !hasDraggedBeyondThreshold {
            if hypot(nowPt.x - dragStartScreenPoint.x, nowPt.y - dragStartScreenPoint.y) >= 2.0 {
                hasDraggedBeyondThreshold = true
            }
        }
        ResizeCursorFactory.cursor(for: corner).set()
        onContinueResize?(corner)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard isDragging else {
            super.mouseUp(with: event)
            return
        }
        let didDrag = hasDraggedBeyondThreshold
        isDragging = false
        hasDraggedBeyondThreshold = false
        onEndResize?(corner, didDrag)

        let local = convert(event.locationInWindow, from: nil)
        if !isLocked && isInsideCornerZone(local) {
            isHovered = true
            ResizeCursorFactory.cursor(for: corner).set()
        } else {
            isHovered = false
            NSCursor.arrow.set()
        }
        needsDisplay = true
    }

    private func updateHover(for event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let inside = isInsideCornerZone(local)
        if inside != isHovered {
            isHovered = inside
            if inside {
                ResizeCursorFactory.cursor(for: corner).set()
            } else {
                NSCursor.arrow.set()
            }
            needsDisplay = true
        } else if inside {
            ResizeCursorFactory.cursor(for: corner).set()
        }
    }

    private func clearHoverAndCursor() {
        let hadHover = isHovered
        isHovered = false
        isDragging = false
        if hadHover {
            NSCursor.arrow.set()
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !isLocked, (isDragging || isHovered) else { return }

        let inset: CGFloat = 2.2
        let span = min(bounds.width, bounds.height)
        let arcR = max(8, cornerRadius - inset)
        let strokeWidth: CGFloat = isDragging ? 3.0 : 2.2

        let color: NSColor = isDragging
            ? NSColor.controlAccentColor.withAlphaComponent(0.92)
            : NSColor.labelColor.withAlphaComponent(0.46)

        // Trim arc smoothly if large cornerRadius exceeds handle bounds so rounded caps never clip
        let overhang = max(0, (inset + arcR) - (span - 2.0))
        let trimDeg = overhang > 0 ? asin(min(0.85, overhang / arcR)) * 180.0 / .pi : 0.0

        let center: NSPoint
        let startAngle: CGFloat
        let endAngle: CGFloat

        switch corner {
        case .topRight:
            center = NSPoint(x: bounds.maxX - inset - arcR, y: bounds.maxY - inset - arcR)
            startAngle = 0 + trimDeg
            endAngle = 90 - trimDeg
        case .topLeft:
            center = NSPoint(x: inset + arcR, y: bounds.maxY - inset - arcR)
            startAngle = 90 + trimDeg
            endAngle = 180 - trimDeg
        case .bottomLeft:
            center = NSPoint(x: inset + arcR, y: inset + arcR)
            startAngle = 180 + trimDeg
            endAngle = 270 - trimDeg
        case .bottomRight:
            center = NSPoint(x: bounds.maxX - inset - arcR, y: inset + arcR)
            startAngle = 270 + trimDeg
            endAngle = 360 - trimDeg
        }

        let path = NSBezierPath()
        path.lineWidth = strokeWidth
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        path.appendArc(
            withCenter: center,
            radius: arcR,
            startAngle: startAngle,
            endAngle: endAngle,
            clockwise: false
        )

        color.setStroke()
        path.stroke()
    }
}

// MARK: - Window Container (Hosts SwiftUI Card + 4 Small Corner Handles + Hover Tracking)

final class CardWindowContainerView: NSView {
    let hostingView: NSView
    let cornerHandles: [CornerResizeHandleView]
    var onHoverChanged: ((Bool) -> Void)?

    private var hoverTrackingArea: NSTrackingArea?

    init(hostingView: NSView) {
        self.hostingView = hostingView
        self.cornerHandles = ResizeCorner.allCases.map { CornerResizeHandleView(corner: $0) }
        super.init(frame: .zero)

        hostingView.translatesAutoresizingMaskIntoConstraints = true
        hostingView.autoresizingMask = [.width, .height]
        addSubview(hostingView)

        for handle in cornerHandles {
            handle.translatesAutoresizingMaskIntoConstraints = true
            addSubview(handle)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isOpaque: Bool { false }
    override var mouseDownCanMoveWindow: Bool { true }

    override func layout() {
        super.layout()
        hostingView.frame = bounds
        let s = CornerResizeHandleView.handleSpan
        for handle in cornerHandles {
            switch handle.corner {
            case .topLeft:
                handle.frame = NSRect(x: 0, y: bounds.height - s, width: s, height: s)
            case .topRight:
                handle.frame = NSRect(x: bounds.width - s, y: bounds.height - s, width: s, height: s)
            case .bottomLeft:
                handle.frame = NSRect(x: 0, y: 0, width: s, height: s)
            case .bottomRight:
                handle.frame = NSRect(x: bounds.width - s, y: 0, width: s, height: s)
            }
        }
    }

    func setResizeLocked(_ locked: Bool) {
        for handle in cornerHandles {
            handle.isLocked = locked
        }
    }

    func setCornerRadius(_ radius: CGFloat) {
        for handle in cornerHandles {
            handle.cornerRadius = radius
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChanged?(false)
    }

    func refreshPointerPresence() {
        guard let win = window else { return }
        let screenPt = NSEvent.mouseLocation
        let winPt = win.convertPoint(fromScreen: screenPt)
        let localPt = convert(winPt, from: nil)
        onHoverChanged?(bounds.contains(localPt))
    }
}

// MARK: - Desktop Card Panel

@MainActor
final class DesktopCardPanel: NSPanel {
    static let twoColumnWidth: CGFloat = 636
    static let threeColumnWidth: CGFloat = 916
    static let cardWidth: CGFloat = threeColumnWidth

    static let minTwoColumnWidth: CGFloat = 468
    static let minThreeColumnWidth: CGFloat = 676
    static let minCardHeight: CGFloat = 240

    private let posXKey = "FlightRunner.CardOriginX"
    private let posYKey = "FlightRunner.CardOriginY"
    private let pinnedKey = "FlightRunner.PinnedOnTop"

    private let appearanceSettings: AppearanceSettings
    private let containerView: CardWindowContainerView

    private var currentIsThreeColumn: Bool
    private var lastNaturalHeight: CGFloat = 540
    private var isActivelyResizing: Bool = false
    private var resizeStartFrame: NSRect = .zero
    private var resizeStartMouse: NSPoint = .zero
    private var isPointerInside: Bool = false

    init(hostingView: NSView, appearanceSettings: AppearanceSettings, initialThreeColumn: Bool) {
        self.appearanceSettings = appearanceSettings
        self.currentIsThreeColumn = initialThreeColumn
        self.containerView = CardWindowContainerView(hostingView: hostingView)

        let initW = appearanceSettings.customWidth(isThreeColumn: initialThreeColumn)
            ?? (initialThreeColumn ? appearanceSettings.density.defaultThreeColumnWidth : appearanceSettings.density.defaultTwoColumnWidth)
        let initH = appearanceSettings.customHeight ?? 540
        let initialFrame = NSRect(x: 0, y: 0, width: initW, height: initH)

        super.init(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.contentView = containerView
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = true
        self.isMovable = !appearanceSettings.isLocked
        self.isMovableByWindowBackground = !appearanceSettings.isLocked
        self.hidesOnDeactivate = false
        self.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]

        wireContainerCallbacks()
        applyAppearanceSettings(animated: false)
        applyLayer(pinnedOnTop: UserDefaults.standard.bool(forKey: pinnedKey))
        restoreOrPlaceDefaultPosition()
        appearanceSettings.currentCardSize = frame.size

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleWindowMoved),
            name: NSWindow.didMoveNotification,
            object: self
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenParamsChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    private func wireContainerCallbacks() {
        containerView.onHoverChanged = { [weak self] inside in
            Task { @MainActor in
                guard let self else { return }
                self.isPointerInside = inside
                self.updateWindowAlpha(animated: true)
            }
        }

        for handle in containerView.cornerHandles {
            handle.onBeginResize = { [weak self] corner in
                Task { @MainActor in
                    self?.beginResize(corner: corner)
                }
            }
            handle.onContinueResize = { [weak self] corner in
                Task { @MainActor in
                    self?.continueResize(corner: corner)
                }
            }
            handle.onEndResize = { [weak self] corner, didDrag in
                Task { @MainActor in
                    self?.endResize(corner: corner, didDrag: didDrag)
                }
            }
            handle.onDoubleClickReset = { [weak self] in
                Task { @MainActor in
                    self?.resetToDefaultSize()
                }
            }
        }
    }

    // MARK: - Appearance & Opacity Sync

    func applyAppearanceSettings(animated: Bool = true) {
        self.appearance = appearanceSettings.themeMode.nsAppearance
        self.isMovable = !appearanceSettings.isLocked
        self.isMovableByWindowBackground = !appearanceSettings.isLocked
        containerView.setResizeLocked(appearanceSettings.isLocked)
        containerView.setCornerRadius(appearanceSettings.cornerStyle.outerRadius)
        updateWindowAlpha(animated: animated)
        invalidateShadow()
    }

    func updateWindowAlpha(animated: Bool) {
        let shouldDim = appearanceSettings.idleDimmingEnabled
            && !isPointerInside
            && !isActivelyResizing
            && !appearanceSettings.isPreviewingActiveOpacity
            && !appearanceSettings.isOriginPopoverOpen

        let targetAlpha: CGFloat
        if shouldDim {
            targetAlpha = CGFloat(min(appearanceSettings.windowOpacity, appearanceSettings.idleOpacity))
        } else {
            targetAlpha = CGFloat(appearanceSettings.windowOpacity)
        }

        if abs(alphaValue - targetAlpha) < 0.005 { return }

        if animated {
            let brightening = targetAlpha > alphaValue
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = brightening ? 0.16 : 0.30
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                self.animator().alphaValue = targetAlpha
            }
        } else {
            self.alphaValue = targetAlpha
        }
    }

    // MARK: - Layer & Positioning

    func applyLayer(pinnedOnTop: Bool) {
        UserDefaults.standard.set(pinnedOnTop, forKey: pinnedKey)
        if pinnedOnTop {
            self.level = .floating
        } else {
            let desktopLevel = Int(CGWindowLevelForKey(.desktopIconWindow)) + 1
            self.level = NSWindow.Level(rawValue: desktopLevel)
        }
    }

    func resetToTopRight() {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let vis = screen.visibleFrame
        let x = max(vis.minX + 16, vis.maxX - frame.width - 20)
        let y = max(vis.minY + 16, vis.maxY - frame.height - 16)
        setFrameOrigin(NSPoint(x: x, y: y))
        saveCurrentPosition()
    }

    func restoreOrPlaceDefaultPosition() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: posXKey) != nil && defaults.object(forKey: posYKey) != nil {
            let x = defaults.double(forKey: posXKey)
            let y = defaults.double(forKey: posYKey)
            let candidate = NSPoint(x: x, y: y)
            if let hostScreen = NSScreen.screens.first(where: {
                $0.visibleFrame.insetBy(dx: -160, dy: -160).contains(candidate)
            }) {
                let clamped = clampedOrigin(for: candidate, size: frame.size, in: hostScreen.visibleFrame)
                setFrameOrigin(clamped)
                saveCurrentPosition()
                return
            }
        }
        resetToTopRight()
    }

    private func clampedOrigin(for origin: NSPoint, size: NSSize, in vis: NSRect) -> NSPoint {
        let margin: CGFloat = 12
        let maxX = max(vis.minX + margin, vis.maxX - size.width - margin)
        let maxY = max(vis.minY + margin, vis.maxY - size.height - margin)
        let clampedX = min(max(origin.x, vis.minX + margin), maxX)
        let clampedY = min(max(origin.y, vis.minY + margin), maxY)
        return NSPoint(x: clampedX, y: clampedY)
    }

    // MARK: - Responsive Auto-Fit & Custom Sizing

    private func activeVisibleFrame() -> NSRect {
        (screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    }

    private func minWidth(forThreeColumn: Bool) -> CGFloat {
        forThreeColumn ? Self.minThreeColumnWidth : Self.minTwoColumnWidth
    }

    private func defaultWidth(forThreeColumn: Bool) -> CGFloat {
        forThreeColumn ? appearanceSettings.density.defaultThreeColumnWidth : appearanceSettings.density.defaultTwoColumnWidth
    }

    private func preferredWidth(forThreeColumn: Bool, screenMaxW: CGFloat) -> CGFloat {
        let minW = minWidth(forThreeColumn: forThreeColumn)
        let maxW = max(minW, min(forThreeColumn ? 1680 : 1480, screenMaxW - 24))
        if let customW = appearanceSettings.customWidth(isThreeColumn: forThreeColumn) {
            return min(max(customW, minW), maxW)
        }
        if let otherCustomW = appearanceSettings.customWidth(isThreeColumn: !forThreeColumn) {
            let ratio = defaultWidth(forThreeColumn: forThreeColumn) / max(1, defaultWidth(forThreeColumn: !forThreeColumn))
            let scaled = (otherCustomW * ratio).rounded()
            return min(max(scaled, minW), maxW)
        }
        return min(max(defaultWidth(forThreeColumn: forThreeColumn), minW), maxW)
    }

    private func preferredHeight(naturalHeight: CGFloat, screenMaxH: CGFloat) -> CGFloat {
        let maxAllowedH = max(Self.minCardHeight, screenMaxH - 36)
        if let customH = appearanceSettings.customHeight {
            return min(max(customH, Self.minCardHeight), maxAllowedH)
        }
        let autoCapH = min(760, max(380, screenMaxH - 56))
        return max(Self.minCardHeight, min(autoCapH, naturalHeight))
    }

    func updateLayoutMetrics(naturalHeight: CGFloat, isThreeColumn: Bool) {
        self.lastNaturalHeight = naturalHeight
        self.currentIsThreeColumn = isThreeColumn
        guard !isActivelyResizing else { return }
        refitWindow(animated: true)
    }

    func refitWindow(animated: Bool) {
        guard !isActivelyResizing else { return }
        let vis = activeVisibleFrame()
        let targetW = preferredWidth(forThreeColumn: currentIsThreeColumn, screenMaxW: vis.width)
        let targetH = preferredHeight(naturalHeight: lastNaturalHeight, screenMaxH: vis.height)

        if abs(frame.width - targetW) < 2 && abs(frame.height - targetH) < 2 {
            if abs(appearanceSettings.currentCardSize.width - frame.width) >= 1
                || abs(appearanceSettings.currentCardSize.height - frame.height) >= 1 {
                appearanceSettings.currentCardSize = frame.size
            }
            return
        }

        var newFrame = frame
        let topY = frame.maxY
        let rightX = frame.maxX
        newFrame.size.width = targetW
        newFrame.size.height = targetH
        newFrame.origin.x = rightX - targetW
        newFrame.origin.y = topY - targetH
        newFrame.origin = clampedOrigin(for: newFrame.origin, size: newFrame.size, in: vis)
        setFrame(newFrame, display: true, animate: animated)
        appearanceSettings.currentCardSize = newFrame.size
        invalidateShadow()
    }

    func resetToDefaultSize() {
        appearanceSettings.clearCustomSize()
        refitWindow(animated: true)
        saveCurrentPosition()
    }

    // MARK: - Interactive 4-Corner Drag Resizing

    private func beginResize(corner: ResizeCorner) {
        guard !appearanceSettings.isLocked else { return }
        isActivelyResizing = true
        resizeStartFrame = frame
        resizeStartMouse = NSEvent.mouseLocation
        updateWindowAlpha(animated: true)
    }

    private func continueResize(corner: ResizeCorner) {
        guard isActivelyResizing else { return }
        let nowMouse = NSEvent.mouseLocation
        let dx = nowMouse.x - resizeStartMouse.x
        let dy = nowMouse.y - resizeStartMouse.y

        let vis = activeVisibleFrame()
        let margin: CGFloat = 10
        let minW = minWidth(forThreeColumn: currentIsThreeColumn)
        let globalMaxW = max(minW, min(currentIsThreeColumn ? 1680 : 1480, vis.width - margin * 2))
        let minH = Self.minCardHeight
        let globalMaxH = max(minH, vis.height - margin * 2)

        var newFrame = resizeStartFrame

        if corner.adjustsRight {
            let maxWByScreen = max(minW, (vis.maxX - margin) - resizeStartFrame.minX)
            let maxW = min(globalMaxW, maxWByScreen)
            let w = min(max(resizeStartFrame.width + dx, minW), maxW).rounded()
            newFrame.size.width = w
            newFrame.origin.x = resizeStartFrame.minX
        } else if corner.adjustsLeft {
            let maxWByScreen = max(minW, resizeStartFrame.maxX - (vis.minX + margin))
            let maxW = min(globalMaxW, maxWByScreen)
            let w = min(max(resizeStartFrame.width - dx, minW), maxW).rounded()
            newFrame.size.width = w
            newFrame.origin.x = resizeStartFrame.maxX - w
        }

        if corner.adjustsTop {
            let maxHByScreen = max(minH, (vis.maxY - margin) - resizeStartFrame.minY)
            let maxH = min(globalMaxH, maxHByScreen)
            let h = min(max(resizeStartFrame.height + dy, minH), maxH).rounded()
            newFrame.size.height = h
            newFrame.origin.y = resizeStartFrame.minY
        } else if corner.adjustsBottom {
            let maxHByScreen = max(minH, resizeStartFrame.maxY - (vis.minY + margin))
            let maxH = min(globalMaxH, maxHByScreen)
            let h = min(max(resizeStartFrame.height - dy, minH), maxH).rounded()
            newFrame.size.height = h
            newFrame.origin.y = resizeStartFrame.maxY - h
        }

        setFrame(newFrame, display: true, animate: false)
        appearanceSettings.currentCardSize = newFrame.size
    }

    private func endResize(corner: ResizeCorner, didDrag: Bool) {
        guard isActivelyResizing else { return }
        isActivelyResizing = false

        let widthChanged = abs(frame.width - resizeStartFrame.width) >= 2
        let heightChanged = abs(frame.height - resizeStartFrame.height) >= 2

        if didDrag {
            if widthChanged {
                appearanceSettings.setCustomWidth(frame.width.rounded(), isThreeColumn: currentIsThreeColumn)
            }
            if heightChanged {
                appearanceSettings.customHeight = frame.height.rounded()
            }
            appearanceSettings.currentCardSize = frame.size
            saveCurrentPosition()
            invalidateShadow()
        }

        containerView.refreshPointerPresence()
        updateWindowAlpha(animated: true)
    }

    // MARK: - Window Notifications

    @objc private func handleWindowMoved() {
        guard !isActivelyResizing else { return }
        saveCurrentPosition()
    }

    @objc private func handleScreenParamsChanged() {
        let vis = activeVisibleFrame()
        var adjusted = frame
        let minW = minWidth(forThreeColumn: currentIsThreeColumn)
        let maxW = max(minW, vis.width - 24)
        let maxH = max(Self.minCardHeight, vis.height - 36)
        adjusted.size.width = min(max(adjusted.size.width, minW), maxW)
        adjusted.size.height = min(max(adjusted.size.height, Self.minCardHeight), maxH)
        adjusted.origin = clampedOrigin(for: adjusted.origin, size: adjusted.size, in: vis)

        if abs(adjusted.origin.x - frame.origin.x) > 1
            || abs(adjusted.origin.y - frame.origin.y) > 1
            || abs(adjusted.width - frame.width) > 1
            || abs(adjusted.height - frame.height) > 1 {
            setFrame(adjusted, display: true, animate: false)
            appearanceSettings.currentCardSize = adjusted.size
            saveCurrentPosition()
        }
    }

    private func saveCurrentPosition() {
        UserDefaults.standard.set(frame.origin.x, forKey: posXKey)
        UserDefaults.standard.set(frame.origin.y, forKey: posYKey)
    }
}

// MARK: - Desktop Card Window Controller

@MainActor
final class DesktopCardWindowController {
    let panel: DesktopCardPanel
    private let bridge: EngineBridge
    private let appearance: AppearanceSettings
    private var cancellables = Set<AnyCancellable>()

    init(
        bridge: EngineBridge,
        appearance: AppearanceSettings,
        onOpenSettings: @escaping () -> Void
    ) {
        self.bridge = bridge
        self.appearance = appearance

        let initialBargainsEnabled = bridge.config?.effectiveBargains.enabled
            ?? bridge.snapshot?.bargains?.effectiveEnabled
            ?? true
        let initialHasFixed = !(bridge.config?.fixed.routes.isEmpty ?? true)
            || !(bridge.snapshot?.fixed.items.isEmpty ?? true)
        let initialThreeCol = initialBargainsEnabled && initialHasFixed

        var panelRef: DesktopCardPanel?
        let rootView = CardView(
            bridge: bridge,
            appearance: appearance,
            onOpenSettings: onOpenSettings,
            onTogglePin: { pinned in
                panelRef?.applyLayer(pinnedOnTop: pinned)
            },
            onLayoutMetrics: { naturalHeight, isThreeCol in
                panelRef?.updateLayoutMetrics(naturalHeight: naturalHeight, isThreeColumn: isThreeCol)
            }
        )
        let hosting = NSHostingView(rootView: rootView)
        hosting.translatesAutoresizingMaskIntoConstraints = true
        let created = DesktopCardPanel(
            hostingView: hosting,
            appearanceSettings: appearance,
            initialThreeColumn: initialThreeCol
        )
        panelRef = created
        self.panel = created

        observeAppearanceChanges()
    }

    private func observeAppearanceChanges() {
        appearance.$themeMode
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.panel.applyAppearanceSettings(animated: true)
            }
            .store(in: &cancellables)

        appearance.$materialStyle
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.panel.invalidateShadow()
            }
            .store(in: &cancellables)

        appearance.$cornerStyle
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.panel.applyAppearanceSettings(animated: false)
            }
            .store(in: &cancellables)

        appearance.$isLocked
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.panel.applyAppearanceSettings(animated: false)
            }
            .store(in: &cancellables)

        appearance.$density
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.panel.refitWindow(animated: true)
            }
            .store(in: &cancellables)

        Publishers.CombineLatest4(
            appearance.$windowOpacity,
            appearance.$idleDimmingEnabled,
            appearance.$idleOpacity,
            appearance.$isPreviewingActiveOpacity
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] _ in
            self?.panel.updateWindowAlpha(animated: false)
        }
        .store(in: &cancellables)

        appearance.$isOriginPopoverOpen
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.panel.updateWindowAlpha(animated: true)
            }
            .store(in: &cancellables)
    }

    var isVisible: Bool { panel.isVisible }

    func showCard() {
        panel.orderFront(nil)
    }

    func toggleVisibility() {
        if panel.isVisible {
            panel.orderOut(nil)
        } else {
            panel.orderFront(nil)
        }
    }

    func applyPlacementLevel(pinnedOnTop: Bool) {
        panel.applyLayer(pinnedOnTop: pinnedOnTop)
    }

    func resetToTopRight() {
        panel.resetToTopRight()
    }

    func resetToDefaultSize() {
        panel.resetToDefaultSize()
    }
}

// MARK: - Configurable Visual Effect Background

struct VisualEffectBackground: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow
    var cornerRadius: CGFloat = 20
    var alphaValue: CGFloat = 1.0

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        view.wantsLayer = true
        view.layer?.cornerRadius = cornerRadius
        view.layer?.masksToBounds = true
        view.alphaValue = alphaValue
        view.isHidden = alphaValue <= 0.01
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        if nsView.material != material {
            nsView.material = material
        }
        if nsView.blendingMode != blendingMode {
            nsView.blendingMode = blendingMode
        }
        nsView.layer?.cornerRadius = cornerRadius
        nsView.alphaValue = alphaValue
        nsView.isHidden = alphaValue <= 0.01
    }
}
