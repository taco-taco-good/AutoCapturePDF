import Cocoa

// MARK: - Selection Mode & Palette

enum SelectionMode {
    case captureRegion
    case clickTarget
}

private enum OverlayPalette {
    static let dimBackground = NSColor(calibratedWhite: 0.03, alpha: 0.36)
    static let captureAccent = NSColor(calibratedRed: 0.22, green: 0.74, blue: 0.97, alpha: 1.0)
    static let clickAccent = NSColor(calibratedRed: 0.98, green: 0.44, blue: 0.52, alpha: 1.0)
    static let guideCapture = NSColor(calibratedRed: 0.0, green: 0.78, blue: 1.0, alpha: 0.95)
    static let guideClick = NSColor(calibratedRed: 1.0, green: 0.25, blue: 0.40, alpha: 0.95)
    static let badgeBackground = NSColor(calibratedRed: 0.05, green: 0.09, blue: 0.16, alpha: 0.92)
    static let bannerBorder = NSColor(calibratedRed: 0.35, green: 0.45, blue: 0.60, alpha: 0.9)
}

// MARK: - Overlay Window & Canvas

private final class OverlayWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

private final class OverlayCanvasView: NSView {
    private weak var controller: RegionOverlayController?
    private let screenIndex: Int

    init(frame: NSRect, controller: RegionOverlayController, screenIndex: Int) {
        self.controller = controller
        self.screenIndex = screenIndex
        super.init(frame: frame)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func mouseDown(with event: NSEvent) {
        controller?.handleMouseDown(NSEvent.mouseLocation)
    }

    override func mouseDragged(with event: NSEvent) {
        controller?.handleMouseDragged(NSEvent.mouseLocation)
    }

    override func mouseUp(with event: NSEvent) {
        controller?.handleMouseUp(NSEvent.mouseLocation)
    }

    override func rightMouseDown(with event: NSEvent) {
        controller?.cancel()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            controller?.cancel()
        }
    }

    private func localRect(fromAppKitGlobal globalRect: NSRect) -> NSRect? {
        guard let window else { return nil }
        let localOrigin = CGPoint(
            x: globalRect.origin.x - window.frame.origin.x,
            y: globalRect.origin.y - window.frame.origin.y
        )
        return NSRect(origin: localOrigin, size: globalRect.size)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let controller, let window else { return }

        OverlayPalette.dimBackground.setFill()
        bounds.fill(using: .copy)

        drawReferenceShapes(controller: controller)
        drawActiveSelection(controller: controller)

        if screenIndex == 0 {
            drawInstructionBanner(text: controller.hintText, windowSize: window.frame.size)
        }
    }

    private func drawReferenceShapes(controller: RegionOverlayController) {
        if controller.mode == .clickTarget, let existingCap = controller.existingCaptureRect {
            let akRect = NativeServices.cgRectToAppKit(existingCap.cgRect())
            if let local = localRect(fromAppKitGlobal: akRect), local.intersects(bounds) {
                let path = NSBezierPath(rect: local)
                path.lineWidth = 2.0
                path.setLineDash([6, 4], count: 2, phase: 0)
                OverlayPalette.captureAccent.withAlphaComponent(0.85).setStroke()
                path.stroke()
                drawBadge("현재 캡처 영역", nearTopOf: local, accent: OverlayPalette.captureAccent)
            }
        }

        if controller.mode == .captureRegion, let existingClick = controller.existingClickRect {
            let akRect = NativeServices.cgRectToAppKit(existingClick.cgRect())
            if let local = localRect(fromAppKitGlobal: akRect) {
                let center = CGPoint(x: local.midX, y: local.midY)
                if bounds.insetBy(dx: -20, dy: -20).contains(center) {
                    let ring = NSBezierPath(ovalIn: NSRect(x: center.x - 8, y: center.y - 8, width: 16, height: 16))
                    ring.lineWidth = 2.0
                    OverlayPalette.clickAccent.withAlphaComponent(0.9).setStroke()
                    ring.stroke()
                }
            }
        }
    }

    private func drawActiveSelection(controller: RegionOverlayController) {
        guard let activeGlobal = controller.activeGlobalRect,
              let local = localRect(fromAppKitGlobal: activeGlobal),
              local.width > 1 || local.height > 1 else {
            return
        }

        // Cut out interior so underlying target window remains bright and sharp
        NSColor.clear.setFill()
        local.fill(using: .copy)

        let accent = controller.mode == .captureRegion
            ? OverlayPalette.captureAccent
            : OverlayPalette.clickAccent

        accent.withAlphaComponent(0.08).setFill()
        local.fill(using: .sourceOver)

        let border = NSBezierPath(rect: local)
        border.lineWidth = 2.5
        accent.setStroke()
        border.stroke()

        let cgRect = NativeServices.appKitRectToCG(activeGlobal)
        let label = String(
            format: "%d × %d  (%d, %d)",
            Int(round(cgRect.width)),
            Int(round(cgRect.height)),
            Int(round(cgRect.origin.x)),
            Int(round(cgRect.origin.y))
        )
        drawBadge(label, nearTopOf: local, accent: accent)
    }

    private func drawInstructionBanner(text: String, windowSize: CGSize) {
        let bannerWidth: CGFloat = 620
        let bannerHeight: CGFloat = 42
        let bannerRect = NSRect(
            x: (windowSize.width - bannerWidth) / 2.0,
            y: windowSize.height - 84,
            width: bannerWidth,
            height: bannerHeight
        )
        let background = NSBezierPath(roundedRect: bannerRect, xRadius: 10, yRadius: 10)
        OverlayPalette.badgeBackground.setFill()
        background.fill()
        OverlayPalette.bannerBorder.setStroke()
        background.lineWidth = 1.2
        background.stroke()

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 14, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let nsText = text as NSString
        let textSize = nsText.size(withAttributes: attrs)
        let textPoint = CGPoint(
            x: bannerRect.midX - textSize.width / 2.0,
            y: bannerRect.midY - textSize.height / 2.0
        )
        nsText.draw(at: textPoint, withAttributes: attrs)
    }

    private func drawBadge(_ text: String, nearTopOf rect: NSRect, accent: NSColor) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .bold),
            .foregroundColor: NSColor.white
        ]
        let nsText = text as NSString
        let textSize = nsText.size(withAttributes: attrs)
        let padX: CGFloat = 8
        let padY: CGFloat = 4
        let badgeWidth = textSize.width + padX * 2
        let badgeHeight = textSize.height + padY * 2

        var bx = max(10, rect.origin.x)
        var by = rect.maxY + 6
        if by + badgeHeight > bounds.height - 10 {
            by = max(10, rect.maxY - badgeHeight - 6)
        }
        if bx + badgeWidth > bounds.width - 10 {
            bx = max(10, bounds.width - badgeWidth - 10)
        }

        let pillRect = NSRect(x: bx, y: by, width: badgeWidth, height: badgeHeight)
        let pill = NSBezierPath(roundedRect: pillRect, xRadius: 6, yRadius: 6)
        OverlayPalette.badgeBackground.setFill()
        pill.fill()
        accent.setStroke()
        pill.lineWidth = 1.2
        pill.stroke()

        nsText.draw(at: CGPoint(x: bx + padX, y: by + padY), withAttributes: attrs)
    }
}

// MARK: - Interactive Region Selection Controller

final class RegionOverlayController {
    let mode: SelectionMode
    let existingCaptureRect: CaptureRect?
    let existingClickRect: CaptureRect?
    fileprivate(set) var hintText: String
    fileprivate(set) var activeGlobalRect: NSRect?

    private var startPoint: CGPoint?
    private var windows: [OverlayWindow] = []
    private var views: [OverlayCanvasView] = []
    private var completion: ((CaptureRect?) -> Void)?
    private var isFinished = false
    private var keyMonitor: Any?

    init(
        mode: SelectionMode,
        existingCaptureRect: CaptureRect? = nil,
        existingClickRect: CaptureRect? = nil
    ) {
        self.mode = mode
        self.existingCaptureRect = existingCaptureRect
        self.existingClickRect = existingClickRect
        self.hintText = mode == .captureRegion
            ? "캡처할 화면 영역을 마우스로 드래그하세요  (ESC / 우클릭: 취소)"
            : "자동 클릭할 위치(클릭) 또는 영역(드래그)을 지정하세요  (ESC / 우클릭: 취소)"
    }

    func beginSelection(completion: @escaping (CaptureRect?) -> Void) {
        self.completion = completion
        self.isFinished = false

        for (idx, screen) in NSScreen.screens.enumerated() {
            let win = OverlayWindow(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            win.level = .screenSaver
            win.isOpaque = false
            win.backgroundColor = .clear
            win.hasShadow = false
            win.isReleasedWhenClosed = false
            win.ignoresMouseEvents = false
            win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

            let view = OverlayCanvasView(
                frame: NSRect(origin: .zero, size: screen.frame.size),
                controller: self,
                screenIndex: idx
            )
            win.contentView = view
            win.makeKeyAndOrderFront(nil)
            win.invalidateCursorRects(for: view)
            windows.append(win)
            views.append(view)
        }

        NSApp.activate(ignoringOtherApps: true)
        windows.first?.makeKeyAndOrderFront(nil)

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                self?.cancel()
                return nil
            }
            return event
        }
    }

    func handleMouseDown(_ point: CGPoint) {
        startPoint = point
        activeGlobalRect = NSRect(origin: point, size: .zero)
        redrawAll()
    }

    func handleMouseDragged(_ point: CGPoint) {
        guard let start = startPoint else { return }
        activeGlobalRect = normalizedRect(from: start, to: point)
        redrawAll()
    }

    func handleMouseUp(_ point: CGPoint) {
        guard let start = startPoint else { return }
        let akRect = normalizedRect(from: start, to: point)
        let cgRect = NativeServices.appKitRectToCG(akRect)

        if mode == .captureRegion {
            guard cgRect.width >= 10, cgRect.height >= 10 else {
                startPoint = nil
                activeGlobalRect = nil
                hintText = "영역이 너무 작습니다. 10×10 이상 드래그하세요 (ESC / 우클릭: 취소)"
                redrawAll()
                return
            }
            finish(with: CaptureRect(
                x: Int(round(cgRect.origin.x)),
                y: Int(round(cgRect.origin.y)),
                width: Int(round(cgRect.width)),
                height: Int(round(cgRect.height))
            ))
            return
        }

        if cgRect.width >= 6 && cgRect.height >= 6 {
            finish(with: CaptureRect(
                x: Int(round(cgRect.origin.x)),
                y: Int(round(cgRect.origin.y)),
                width: Int(round(cgRect.width)),
                height: Int(round(cgRect.height))
            ))
        } else {
            let cgY = NativeServices.primaryScreenHeight() - point.y
            finish(with: CaptureRect(
                x: Int(round(point.x)),
                y: Int(round(cgY)),
                width: 1,
                height: 1
            ))
        }
    }

    func cancel() {
        finish(with: nil)
    }

    private func finish(with rect: CaptureRect?) {
        guard !isFinished else { return }
        isFinished = true

        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        for win in windows {
            win.orderOut(nil)
            win.close()
        }
        windows.removeAll()
        views.removeAll()

        let callback = completion
        completion = nil
        DispatchQueue.main.async {
            callback?(rect)
        }
    }

    private func redrawAll() {
        for view in views {
            view.needsDisplay = true
        }
    }

    private func normalizedRect(from a: CGPoint, to b: CGPoint) -> NSRect {
        NSRect(
            x: min(a.x, b.x),
            y: min(a.y, b.y),
            width: abs(a.x - b.x),
            height: abs(a.y - b.y)
        )
    }
}

// MARK: - Passive On-Screen Guide Overlay

private final class GuideCanvasView: NSView {
    var captureRect: CaptureRect?
    var clickRect: CaptureRect?

    override func draw(_ dirtyRect: NSRect) {
        guard let window else { return }
        NSColor.clear.setFill()
        bounds.fill(using: .copy)

        if let cap = captureRect, cap.width >= 2, cap.height >= 2 {
            let akRect = NativeServices.cgRectToAppKit(cap.cgRect())
            let local = NSRect(
                x: akRect.origin.x - window.frame.origin.x,
                y: akRect.origin.y - window.frame.origin.y,
                width: akRect.width,
                height: akRect.height
            )
            if local.intersects(bounds) {
                let path = NSBezierPath(rect: local)
                path.lineWidth = 2.5
                path.setLineDash([7, 4], count: 2, phase: 0)
                OverlayPalette.guideCapture.setStroke()
                path.stroke()
            }
        }

        if let click = clickRect {
            let akRect = NativeServices.cgRectToAppKit(click.cgRect())
            let local = NSRect(
                x: akRect.origin.x - window.frame.origin.x,
                y: akRect.origin.y - window.frame.origin.y,
                width: akRect.width,
                height: akRect.height
            )
            let center = CGPoint(x: local.midX, y: local.midY)
            if bounds.insetBy(dx: -20, dy: -20).contains(center) {
                if local.width >= 6 && local.height >= 6 {
                    let box = NSBezierPath(rect: local)
                    box.lineWidth = 2.0
                    OverlayPalette.guideClick.setStroke()
                    box.stroke()
                }
                let ring = NSBezierPath(ovalIn: NSRect(x: center.x - 9, y: center.y - 9, width: 18, height: 18))
                ring.lineWidth = 2.2
                OverlayPalette.guideClick.setStroke()
                ring.stroke()

                let dot = NSBezierPath(ovalIn: NSRect(x: center.x - 3, y: center.y - 3, width: 6, height: 6))
                OverlayPalette.guideClick.setFill()
                dot.fill()
            }
        }
    }
}

/// Non-interactive floating border showing configured capture region and click target.
final class GuideOverlayController {
    private var windows: [NSWindow] = []
    private var views: [GuideCanvasView] = []
    private var screenObserver: NSObjectProtocol?
    private var lastCaptureRect: CaptureRect?
    private var lastClickRect: CaptureRect?
    private(set) var isVisible = false

    deinit {
        if let observer = screenObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func show(captureRect: CaptureRect, clickRect: CaptureRect) {
        lastCaptureRect = captureRect
        lastClickRect = clickRect
        rebuildWindows(captureRect: captureRect, clickRect: clickRect)

        if screenObserver == nil {
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self, self.isVisible,
                      let cap = self.lastCaptureRect,
                      let click = self.lastClickRect else {
                    return
                }
                self.rebuildWindows(captureRect: cap, clickRect: click)
            }
        }
    }

    private func rebuildWindows(captureRect: CaptureRect, clickRect: CaptureRect) {
        clearWindows()
        isVisible = true

        for screen in NSScreen.screens {
            let win = NSWindow(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            win.level = .floating
            win.isOpaque = false
            win.backgroundColor = .clear
            win.hasShadow = false
            win.isReleasedWhenClosed = false
            win.ignoresMouseEvents = true
            win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

            let view = GuideCanvasView(frame: NSRect(origin: .zero, size: screen.frame.size))
            view.captureRect = captureRect
            view.clickRect = clickRect
            win.contentView = view
            win.orderFrontRegardless()

            windows.append(win)
            views.append(view)
        }
    }

    func hide() {
        isVisible = false
        if let observer = screenObserver {
            NotificationCenter.default.removeObserver(observer)
            screenObserver = nil
        }
        clearWindows()
    }

    private func clearWindows() {
        for win in windows {
            win.orderOut(nil)
            win.close()
        }
        windows.removeAll()
        views.removeAll()
    }
}
