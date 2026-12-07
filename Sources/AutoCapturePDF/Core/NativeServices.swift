import ApplicationServices
import Cocoa
import CoreGraphics
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

// MARK: - Child Process Registry

private final class ActiveProcessRegistry {
    static let shared = ActiveProcessRegistry()

    private let lock = NSLock()
    private var processes: [ObjectIdentifier: Process] = [:]

    func register(_ process: Process) {
        lock.lock()
        processes[ObjectIdentifier(process)] = process
        lock.unlock()
    }

    func unregister(_ process: Process) {
        lock.lock()
        processes.removeValue(forKey: ObjectIdentifier(process))
        lock.unlock()
    }

    func terminateAll() {
        lock.lock()
        let active = Array(processes.values)
        processes.removeAll()
        lock.unlock()

        for process in active where process.isRunning {
            process.terminate()
        }
    }
}

// MARK: - ScreenCaptureKit Fast Capturer

@available(macOS 14.0, *)
final class FastScreenCapturer {
    private let filter: SCContentFilter
    private let streamConfig: SCStreamConfiguration

    private init(filter: SCContentFilter, streamConfig: SCStreamConfiguration) {
        self.filter = filter
        self.streamConfig = streamConfig
    }

    /// Computes display backing scale via CoreGraphics only (thread-safe off main thread).
    private static func displayBackingScale(for displayID: CGDirectDisplayID) -> CGFloat {
        if let mode = CGDisplayCopyDisplayMode(displayID), mode.width > 0 {
            let ratio = CGFloat(mode.pixelWidth) / CGFloat(mode.width)
            if ratio >= 1.0 {
                return ratio
            }
        }
        let logicalWidth = CGDisplayBounds(displayID).width
        if logicalWidth > 0 {
            let pixelWidth = CGFloat(CGDisplayPixelsWide(displayID))
            let ratio = pixelWidth / logicalWidth
            if ratio >= 1.0 {
                return ratio
            }
        }
        return 1.0
    }

    static func prepare(for rect: CaptureRect) -> FastScreenCapturer? {
        let cgRect = rect.normalized.cgRect()
        let sem = DispatchSemaphore(value: 0)
        var built: FastScreenCapturer?

        Task.detached {
            defer { sem.signal() }
            guard let content = try? await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: true
            ) else {
                return
            }

            // Only use single-display SCK capture when rect is fully inside one display;
            // multi-display spanning rects fall back to `screencapture -R`.
            guard let disp = content.displays.first(where: { $0.frame.contains(cgRect) }) else {
                return
            }

            let localRect = CGRect(
                x: cgRect.origin.x - disp.frame.origin.x,
                y: cgRect.origin.y - disp.frame.origin.y,
                width: cgRect.width,
                height: cgRect.height
            )
            let scale = displayBackingScale(for: disp.displayID)

            let filter = SCContentFilter(display: disp, excludingWindows: [])
            let cfg = SCStreamConfiguration()
            cfg.sourceRect = localRect
            cfg.width = max(1, Int(round(localRect.width * scale)))
            cfg.height = max(1, Int(round(localRect.height * scale)))
            cfg.showsCursor = false

            built = FastScreenCapturer(filter: filter, streamConfig: cfg)
        }

        if sem.wait(timeout: .now() + 3.0) == .timedOut {
            return nil
        }
        return built
    }

    func captureCGImage() throws -> CGImage {
        let sem = DispatchSemaphore(value: 0)
        var outImage: CGImage?
        var outError: Error?
        let localFilter = self.filter
        let localConfig = self.streamConfig

        Task.detached {
            defer { sem.signal() }
            do {
                outImage = try await SCScreenshotManager.captureImage(
                    contentFilter: localFilter,
                    configuration: localConfig
                )
            } catch {
                outError = error
            }
        }

        if sem.wait(timeout: .now() + 3.0) == .timedOut {
            throw CaptureError.screenCaptureKitTimedOut
        }
        if let error = outError {
            throw error
        }
        guard let img = outImage else {
            throw CaptureError.emptyScreenCaptureKitResult
        }
        return img
    }
}

// MARK: - Streaming PDF Writer

final class PDFStreamWriter {
    private let pdfContext: CGContext
    private let effectiveDpi: Double
    private(set) var pageCount: Int = 0
    private var isClosed = false

    init(outputURL: URL, dpi: Double) throws {
        try FileManager.default.createDirectory(
            at: outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        self.effectiveDpi = max(72.0, dpi)

        var initialBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let ctx = CGContext(outputURL as CFURL, mediaBox: &initialBox, nil) else {
            throw CaptureError.pdfCreationFailed(path: outputURL.path)
        }
        self.pdfContext = ctx
    }

    func appendPage(_ cgImage: CGImage) {
        guard !isClosed else { return }
        let ptWidth = CGFloat(cgImage.width) * 72.0 / CGFloat(effectiveDpi)
        let ptHeight = CGFloat(cgImage.height) * 72.0 / CGFloat(effectiveDpi)
        var pageBox = CGRect(x: 0, y: 0, width: ptWidth, height: ptHeight)
        let pageInfo = [
            kCGPDFContextMediaBox as String: NSData(bytes: &pageBox, length: MemoryLayout<CGRect>.size)
        ] as CFDictionary

        pdfContext.beginPDFPage(pageInfo)
        pdfContext.setFillColor(NSColor.white.cgColor)
        pdfContext.fill(pageBox)
        pdfContext.draw(cgImage, in: pageBox)
        pdfContext.endPDFPage()
        pageCount += 1
    }

    func finish() {
        guard !isClosed else { return }
        isClosed = true
        pdfContext.closePDF()
    }
}

// MARK: - Native macOS Services

enum NativeServices {
    private static let kVK_Escape: CGKeyCode = 0x35

    // MARK: Permissions

    static func checkPermissions() -> (accessibility: Bool, screenRecording: Bool) {
        (AXIsProcessTrusted(), CGPreflightScreenCaptureAccess())
    }

    static func requestScreenRecordingPermission() {
        CGRequestScreenCaptureAccess()
    }

    static func openAccessibilitySettings() {
        openSystemSettings(pane: "Privacy_Accessibility")
    }

    static func openScreenRecordingSettings() {
        requestScreenRecordingPermission()
        openSystemSettings(pane: "Privacy_ScreenCapture")
    }

    private static func openSystemSettings(pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: Coordinates & Emergency Input

    static func primaryScreenHeight() -> CGFloat {
        CGDisplayBounds(CGMainDisplayID()).height
    }

    /// Converts CoreGraphics global rect (top-left origin) to AppKit global rect (bottom-left origin).
    static func cgRectToAppKit(_ cgRect: CGRect) -> NSRect {
        let primaryHeight = primaryScreenHeight()
        return NSRect(
            x: cgRect.origin.x,
            y: primaryHeight - (cgRect.origin.y + cgRect.size.height),
            width: cgRect.size.width,
            height: cgRect.size.height
        )
    }

    /// Converts AppKit global rect (bottom-left origin) to CoreGraphics global rect (top-left origin).
    static func appKitRectToCG(_ akRect: NSRect) -> CGRect {
        let primaryHeight = primaryScreenHeight()
        return CGRect(
            x: akRect.origin.x,
            y: primaryHeight - (akRect.origin.y + akRect.size.height),
            width: akRect.size.width,
            height: akRect.size.height
        )
    }

    static func currentMouseLocationCG() -> CGPoint {
        if let event = CGEvent(source: nil) {
            return event.location
        }
        let point = NSEvent.mouseLocation
        return CGPoint(x: point.x, y: primaryScreenHeight() - point.y)
    }

    static func isEscapePressed() -> Bool {
        CGEventSource.keyState(.hidSystemState, key: kVK_Escape)
    }

    /// Triggers only in the bounded top-left corner of the primary display (safe with left/above monitors).
    static func isFailsafeTriggered(threshold: CGFloat = 3.0) -> Bool {
        let point = currentMouseLocationCG()
        return point.x >= 0 && point.x <= threshold && point.y >= 0 && point.y <= threshold
    }

    // MARK: Process Lifecycle

    static func terminateAllActiveProcesses() {
        ActiveProcessRegistry.shared.terminateAll()
    }

    // MARK: Window Focus & Mouse Automation

    static func activateApplication(at cgPoint: CGPoint) {
        let selfPID = pid_t(ProcessInfo.processInfo.processIdentifier)
        guard let windowList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return
        }

        for info in windowList {
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != selfPID else { continue }
            let layer = info[kCGWindowLayer as String] as? Int ?? -1
            guard layer == 0 else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width > 20,
                  bounds.height > 20 else {
                continue
            }
            if bounds.contains(cgPoint) {
                if let app = NSRunningApplication(processIdentifier: pid), !app.isActive {
                    app.activate()
                    Thread.sleep(forTimeInterval: 0.10)
                }
                return
            }
        }
    }

    static func clickAt(x: Double, y: Double, doubleClick: Bool, activateTarget: Bool = true) {
        let point = CGPoint(x: x, y: y)
        if activateTarget {
            activateApplication(at: point)
        }

        let source = CGEventSource(stateID: .combinedSessionState)
        source?.localEventsSuppressionInterval = 0.0

        CGAssociateMouseAndMouseCursorPosition(boolean_t(1))
        CGWarpMouseCursorPosition(point)

        postMouseEvent(.mouseMoved, at: point, clickCount: 1, source: source)
        Thread.sleep(forTimeInterval: 0.04)

        performSingleClick(at: point, clickState: 1, source: source)

        if doubleClick {
            Thread.sleep(forTimeInterval: 0.04)
            performSingleClick(at: point, clickState: 2, source: source)
        }
    }

    private static func performSingleClick(
        at point: CGPoint,
        clickState: Int64,
        source: CGEventSource?
    ) {
        postMouseEvent(.leftMouseDown, at: point, clickCount: clickState, source: source)
        Thread.sleep(forTimeInterval: 0.04)
        postMouseEvent(.leftMouseUp, at: point, clickCount: clickState, source: source)
    }

    private static func postMouseEvent(
        _ type: CGEventType,
        at point: CGPoint,
        clickCount: Int64,
        source: CGEventSource?
    ) {
        guard let event = CGEvent(
            mouseEventSource: source,
            mouseType: type,
            mouseCursorPosition: point,
            mouseButton: .left
        ) else {
            return
        }
        if type != .mouseMoved {
            event.setIntegerValueField(.mouseEventClickState, value: clickCount)
            event.setIntegerValueField(.mouseEventButtonNumber, value: 0)
        }
        event.post(tap: .cghidEventTap)
    }

    // MARK: Screen Capture & Image I/O

    static func writePNG(_ cgImage: CGImage, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw CaptureError.pngDestinationFailed(path: url.path)
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        if !CGImageDestinationFinalize(destination) {
            throw CaptureError.pngWriteFailed(path: url.path)
        }
    }

    static func captureRegionCGImage(_ rect: CaptureRect, allowScreenCaptureKit: Bool = true) throws -> CGImage {
        if allowScreenCaptureKit, #available(macOS 14.0, *), let fast = FastScreenCapturer.prepare(for: rect) {
            if let image = try? fast.captureCGImage() {
                return image
            }
        }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("sc_tmp_\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        try captureRegion(rect, to: tempURL)
        guard let source = CGImageSourceCreateWithURL(tempURL as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw CaptureError.imageDecodeFailed
        }
        return cgImage
    }

    static func captureRegion(_ rect: CaptureRect, to outputURL: URL) throws {
        let normalized = rect.normalized
        guard normalized.width >= 1, normalized.height >= 1 else {
            throw CaptureError.invalidRegionSize(width: normalized.width, height: normalized.height)
        }
        try FileManager.default.createDirectory(
            at: outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = [
            "-x", "-t", "png",
            "-R", "\(normalized.x),\(normalized.y),\(normalized.width),\(normalized.height)",
            outputURL.path
        ]
        let errPipe = Pipe()
        process.standardError = errPipe

        ActiveProcessRegistry.shared.register(process)
        defer { ActiveProcessRegistry.shared.unregister(process) }

        try process.run()
        // Drain stderr before waitUntilExit to avoid pipe buffer deadlocks.
        let errData = (try? errPipe.fileHandleForReading.readToEnd()) ?? Data()
        process.waitUntilExit()

        if process.terminationStatus != 0 || !FileManager.default.fileExists(atPath: outputURL.path) {
            let errText = String(data: errData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let detail = errText.isEmpty ? "종료 코드 \(process.terminationStatus)" : errText
            throw CaptureError.screenCaptureFailed(detail: detail)
        }
    }

    // MARK: Similarity Detection & PDF Merging

    static func downsampledRGBABytes(
        from cgImage: CGImage,
        width: Int = 256,
        height: Int = 256
    ) -> [UInt8]? {
        let bytesPerPixel = 4
        let bytesPerRow = width * bytesPerPixel
        var buffer = [UInt8](repeating: 0, count: height * bytesPerRow)

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: &buffer,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: bytesPerRow,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }

        ctx.interpolationQuality = .low
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return buffer
    }

    static func bytesAreSimilar(
        _ a: [UInt8],
        _ b: [UInt8],
        changedPixelFractionThreshold: Double = 0.001
    ) -> Bool {
        guard a.count == b.count, !a.isEmpty else { return false }

        var changedPixels = 0
        var index = 0
        while index < a.count {
            let dr = abs(Int(a[index]) - Int(b[index]))
            let dg = abs(Int(a[index + 1]) - Int(b[index + 1]))
            let db = abs(Int(a[index + 2]) - Int(b[index + 2]))
            if dr + dg + db > 24 {
                changedPixels += 1
            }
            index += 4
        }

        let totalPixels = a.count / 4
        let changedFraction = Double(changedPixels) / Double(totalPixels)
        return changedFraction <= changedPixelFractionThreshold
    }

    @discardableResult
    static func mergeImagesToPDF(_ imageURLs: [URL], outputURL: URL, dpi: Double = 144.0) throws -> Int {
        let validURLs = imageURLs.filter { url in
            guard !url.hasDirectoryPath, FileManager.default.fileExists(atPath: url.path) else {
                return false
            }
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            return !isDir
        }
        guard !validURLs.isEmpty else {
            throw CaptureError.noImagesToMerge
        }

        let writer = try PDFStreamWriter(outputURL: outputURL, dpi: dpi)
        for url in validURLs {
            autoreleasepool {
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                    return
                }
                writer.appendPage(cgImage)
            }
        }
        writer.finish()

        guard writer.pageCount > 0 else {
            try? FileManager.default.removeItem(at: outputURL)
            throw CaptureError.noImagesToMerge
        }
        return writer.pageCount
    }
}
