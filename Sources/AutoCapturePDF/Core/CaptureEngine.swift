import Cocoa
import CoreGraphics
import Foundation

// MARK: - Capture Loop Engine

final class CaptureRunner {
    private let lock = NSLock()
    private var stopRequested = false
    private var forceStopRequested = false
    private var activeTempPDFURL: URL?

    func requestStop() {
        lock.lock()
        stopRequested = true
        lock.unlock()
    }

    func requestForceStop() {
        lock.lock()
        stopRequested = true
        forceStopRequested = true
        let tempURL = activeTempPDFURL
        lock.unlock()

        NativeServices.terminateAllActiveProcesses()
        if let tempURL {
            try? FileManager.default.removeItem(at: tempURL)
        }
    }

    private func isForceStopped() -> Bool {
        lock.lock()
        let value = forceStopRequested
        lock.unlock()
        return value
    }

    private func isStopRequested() -> Bool {
        lock.lock()
        let value = stopRequested
        lock.unlock()
        return value
    }

    private func checkAbort() -> String? {
        if isForceStopped() {
            return "강제 종료 요청으로 작업을 중단했습니다."
        }
        if isStopRequested() {
            return "사용자가 작업을 중지했습니다."
        }
        if NativeServices.isEscapePressed() {
            requestStop()
            return "ESC 키 입력으로 작업이 중지되었습니다."
        }
        if NativeServices.isFailsafeTriggered() {
            requestStop()
            return "마우스가 좌상단 안전 모서리(0, 0)로 이동하여 작업이 중지되었습니다."
        }
        return nil
    }

    private func responsiveWait(_ seconds: Double, onTick: ((Double) -> Void)? = nil) -> String? {
        if seconds <= 0 {
            return checkAbort()
        }
        let step = 0.015
        var elapsed = 0.0
        var lastReport = -1.0

        while elapsed < seconds {
            if let reason = checkAbort() {
                return reason
            }
            let remaining = seconds - elapsed
            if let onTick, (lastReport < 0 || elapsed - lastReport >= 0.2) {
                onTick(remaining)
                lastReport = elapsed
            }
            let chunk = min(step, remaining)
            Thread.sleep(forTimeInterval: chunk)
            elapsed += chunk
        }
        return checkAbort()
    }

    private func prepareFrameGrabber(for rect: CaptureRect) -> (() throws -> CGImage) {
        var cachedCapturer: AnyObject?
        if #available(macOS 14.0, *) {
            cachedCapturer = FastScreenCapturer.prepare(for: rect)
        }
        return {
            if #available(macOS 14.0, *), let fast = cachedCapturer as? FastScreenCapturer {
                if let image = try? fast.captureCGImage() {
                    return image
                }
                // Disable SCK after a failure to avoid repeating 3s timeouts on subsequent frames.
                cachedCapturer = nil
            }
            return try NativeServices.captureRegionCGImage(rect, allowScreenCaptureKit: false)
        }
    }

    private func pollUntilChanged(
        previousThumb: [UInt8],
        timeout: Double,
        grabFrame: () throws -> CGImage
    ) throws -> (changed: Bool, image: CGImage?, thumb: [UInt8]?, abortReason: String?) {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var latestImage: CGImage?
        var latestThumb: [UInt8]?

        while ProcessInfo.processInfo.systemUptime < deadline {
            if let abort = responsiveWait(0.08) {
                return (false, latestImage, latestThumb, abort)
            }
            let image = try grabFrame()
            let thumb = NativeServices.downsampledRGBABytes(from: image)
            latestImage = image
            latestThumb = thumb
            if let thumb, !NativeServices.bytesAreSimilar(previousThumb, thumb) {
                return (true, image, thumb, nil)
            }
        }
        return (false, latestImage, latestThumb, nil)
    }

    private func saveTempPNGIfNeeded(
        _ cgImage: CGImage,
        pageIndex: Int,
        sessionDir: URL,
        keepTempImages: Bool,
        capturedURLs: inout [URL]
    ) throws -> URL? {
        guard keepTempImages else { return nil }
        let fileURL = sessionDir.appendingPathComponent(String(format: "page_%04d.png", pageIndex))
        try NativeServices.writePNG(cgImage, to: fileURL)
        capturedURLs.append(fileURL)
        return fileURL
    }

    private func appendFrame(
        _ cgImage: CGImage,
        thumb: [UInt8]?,
        writer: PDFStreamWriter,
        recentThumbs: inout [[UInt8]],
        sessionDir: URL,
        keepTempImages: Bool,
        capturedURLs: inout [URL],
        emit: (CapturePhase, Int, String, URL?, NSImage?) -> Void
    ) throws {
        if let thumb {
            recentThumbs.append(thumb)
            if recentThumbs.count > 8 {
                recentThumbs.removeFirst()
            }
        }
        writer.appendPage(cgImage)

        let savedURL = try saveTempPNGIfNeeded(
            cgImage,
            pageIndex: writer.pageCount,
            sessionDir: sessionDir,
            keepTempImages: keepTempImages,
            capturedURLs: &capturedURLs
        )
        let preview = NSImage(
            cgImage: cgImage,
            size: NSSize(width: cgImage.width, height: cgImage.height)
        )
        emit(.capturing, writer.pageCount, "\(writer.pageCount)페이지 캡처 완료", savedURL, preview)
    }

    func run(
        config: AppConfig,
        outputPDF: URL,
        onProgress: @escaping (CaptureProgress) -> Void
    ) -> CaptureResult {
        lock.lock()
        stopRequested = false
        forceStopRequested = false
        lock.unlock()

        func emit(
            _ phase: CapturePhase,
            _ page: Int,
            _ message: String,
            _ latestURL: URL? = nil,
            _ preview: NSImage? = nil
        ) {
            onProgress(CaptureProgress(
                phase: phase,
                currentPage: page,
                maxPages: config.maxPages,
                message: message,
                latestImageURL: latestURL,
                previewImage: preview
            ))
        }

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let outputDir = outputPDF.deletingLastPathComponent()
        let sessionDir = outputDir.appendingPathComponent(
            "captures_\(formatter.string(from: Date()))",
            isDirectory: true
        )
        let tempPDFURL = outputDir.appendingPathComponent(
            ".\(outputPDF.lastPathComponent).tmp_\(UUID().uuidString).pdf"
        )

        lock.lock()
        activeTempPDFURL = tempPDFURL
        lock.unlock()

        var capturedURLs: [URL] = []
        var stoppedEarly = false
        var stopReason = "모든 페이지 캡처를 완료했습니다."
        var pdfWriter: PDFStreamWriter?
        var didMoveOutput = false

        defer {
            pdfWriter?.finish()
            if !didMoveOutput {
                try? FileManager.default.removeItem(at: tempPDFURL)
            }
            lock.lock()
            activeTempPDFURL = nil
            lock.unlock()
        }

        do {
            if config.keepTempImages {
                try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
            }

            let grabFrame = prepareFrameGrabber(for: config.captureRect)
            NativeServices.activateApplication(at: config.clickRect.normalized.center)

            if config.initialDelay > 0 {
                if let abort = responsiveWait(config.initialDelay, onTick: { remaining in
                    emit(.countdown, 0, String(format: "시작 대기 중... %.1f초", remaining))
                }) {
                    emit(.stopped, 0, abort)
                    return CaptureResult(
                        success: false,
                        stoppedEarly: true,
                        stopReason: abort,
                        totalPages: 0,
                        capturedImages: [],
                        outputPDF: nil,
                        isError: false
                    )
                }
            }

            let writer = try PDFStreamWriter(outputURL: tempPDFURL, dpi: config.pdfDpi)
            pdfWriter = writer

            // Page 1
            emit(.capturing, 1, "1페이지 캡처 중...")
            let firstCG = try grabFrame()
            let firstThumb = NativeServices.downsampledRGBABytes(from: firstCG)
            var recentThumbs: [[UInt8]] = []
            try appendFrame(
                firstCG,
                thumb: firstThumb,
                writer: writer,
                recentThumbs: &recentThumbs,
                sessionDir: sessionDir,
                keepTempImages: config.keepTempImages,
                capturedURLs: &capturedURLs,
                emit: emit
            )

            // Subsequent pages
            while config.maxPages == 0 || writer.pageCount < config.maxPages {
                if let abort = checkAbort() {
                    stoppedEarly = true
                    stopReason = abort
                    break
                }

                let pt = config.clickRect.normalized.center
                emit(.clicking, writer.pageCount, "클릭 중... (\(Int(round(pt.x))), \(Int(round(pt.y))))")
                NativeServices.clickAt(x: pt.x, y: pt.y, doubleClick: config.doubleClick)

                if let abort = responsiveWait(config.delayAfterClick, onTick: { remaining in
                    emit(.waiting, writer.pageCount, String(format: "대기 중... (%.1f초)", remaining))
                }) {
                    stoppedEarly = true
                    stopReason = abort
                    break
                }

                let nextNum = writer.pageCount + 1
                emit(.capturing, nextNum, "\(nextNum)페이지 캡처 중...")
                var nextCG = try grabFrame()
                var nextThumb = NativeServices.downsampledRGBABytes(from: nextCG)
                var extraVerifiedFrame: (image: CGImage, thumb: [UInt8]?)? = nil

                if config.stopOnDuplicate {
                    if let prev = recentThumbs.last,
                       let cur = nextThumb,
                       NativeServices.bytesAreSimilar(prev, cur) {
                        let pollResult = try pollUntilChanged(
                            previousThumb: prev,
                            timeout: 0.9,
                            grabFrame: grabFrame
                        )
                        if let abort = pollResult.abortReason {
                            stoppedEarly = true
                            stopReason = abort
                            break
                        }

                        var changed = pollResult.changed
                        if let img = pollResult.image { nextCG = img }
                        if let thm = pollResult.thumb { nextThumb = thm }

                        if !changed {
                            emit(.clicking, writer.pageCount, "화면 변화 없음 — 재클릭 시도...")
                            NativeServices.clickAt(x: pt.x, y: pt.y, doubleClick: config.doubleClick)
                            if let abort = responsiveWait(max(0.2, config.delayAfterClick)) {
                                stoppedEarly = true
                                stopReason = abort
                                break
                            }

                            let retryResult = try pollUntilChanged(
                                previousThumb: prev,
                                timeout: 0.9,
                                grabFrame: grabFrame
                            )
                            if let abort = retryResult.abortReason {
                                stoppedEarly = true
                                stopReason = abort
                                break
                            }
                            changed = retryResult.changed
                            if let img = retryResult.image { nextCG = img }
                            if let thm = retryResult.thumb { nextThumb = thm }
                        }

                        if changed {
                            if let abort = responsiveWait(0.06) {
                                stoppedEarly = true
                                stopReason = abort
                                break
                            }
                            nextCG = try grabFrame()
                            nextThumb = NativeServices.downsampledRGBABytes(from: nextCG)
                        } else {
                            stopReason = "화면이 더 이상 변하지 않아 \(writer.pageCount)페이지에서 자동 종료했습니다."
                            break
                        }
                    }

                    // Detect A <-> B (or multi-step) UI oscillation without appending duplicate pages
                    if let curThumb = nextThumb, recentThumbs.count >= 2 {
                        let earlierThumbs = recentThumbs.dropLast()
                        if earlierThumbs.contains(where: { NativeServices.bytesAreSimilar($0, curThumb) }) {
                            emit(.clicking, writer.pageCount, "이전 화면 재등장 — 끝 페이지 반복 확인 중...")
                            NativeServices.clickAt(x: pt.x, y: pt.y, doubleClick: config.doubleClick)
                            if let abort = responsiveWait(max(0.2, config.delayAfterClick)) {
                                stoppedEarly = true
                                stopReason = abort
                                break
                            }
                            let verifyCG = try grabFrame()
                            let verifyThumb = NativeServices.downsampledRGBABytes(from: verifyCG)
                            let stillRepeating = verifyThumb.map { vt in
                                NativeServices.bytesAreSimilar(vt, curThumb)
                                    || recentThumbs.contains(where: { NativeServices.bytesAreSimilar($0, vt) })
                            } ?? true
                            if stillRepeating {
                                stopReason = "동일 화면 반복(끝 페이지 토글/순환)이 감지되어 \(writer.pageCount)페이지에서 자동 종료했습니다."
                                break
                            }
                            // It actually moved onto a brand-new page; keep verifyCG so no page is skipped.
                            extraVerifiedFrame = (verifyCG, verifyThumb)
                        }
                    }
                }

                try appendFrame(
                    nextCG,
                    thumb: nextThumb,
                    writer: writer,
                    recentThumbs: &recentThumbs,
                    sessionDir: sessionDir,
                    keepTempImages: config.keepTempImages,
                    capturedURLs: &capturedURLs,
                    emit: emit
                )

                if let extra = extraVerifiedFrame,
                   (config.maxPages == 0 || writer.pageCount < config.maxPages) {
                    try appendFrame(
                        extra.image,
                        thumb: extra.thumb,
                        writer: writer,
                        recentThumbs: &recentThumbs,
                        sessionDir: sessionDir,
                        keepTempImages: config.keepTempImages,
                        capturedURLs: &capturedURLs,
                        emit: emit
                    )
                }
            }

            if isForceStopped() {
                emit(.stopped, writer.pageCount, stopReason)
                return CaptureResult(
                    success: false,
                    stoppedEarly: true,
                    stopReason: stopReason,
                    totalPages: 0,
                    capturedImages: [],
                    outputPDF: nil,
                    isError: false
                )
            }

            let totalPages = writer.pageCount
            writer.finish()

            if totalPages == 0 {
                emit(.stopped, 0, stopReason)
                return CaptureResult(
                    success: false,
                    stoppedEarly: true,
                    stopReason: stopReason,
                    totalPages: 0,
                    capturedImages: [],
                    outputPDF: nil,
                    isError: false
                )
            }

            emit(.merging, totalPages, "PDF 파일 저장 중...")
            if FileManager.default.fileExists(atPath: outputPDF.path) {
                _ = try FileManager.default.replaceItemAt(outputPDF, withItemAt: tempPDFURL)
            } else {
                try FileManager.default.moveItem(at: tempPDFURL, to: outputPDF)
            }
            didMoveOutput = true

            if !config.keepTempImages {
                for url in capturedURLs {
                    try? FileManager.default.removeItem(at: url)
                }
                try? FileManager.default.removeItem(at: sessionDir)
                capturedURLs.removeAll()
            }

            let doneMessage = stoppedEarly
                ? "\(stopReason) (\(totalPages)페이지 PDF 저장 완료)"
                : "완료! \(totalPages)페이지 PDF 저장: \(outputPDF.lastPathComponent)"
            emit(.done, totalPages, doneMessage)

            return CaptureResult(
                success: true,
                stoppedEarly: stoppedEarly,
                stopReason: stopReason,
                totalPages: totalPages,
                capturedImages: capturedURLs,
                outputPDF: outputPDF,
                isError: false
            )
        } catch {
            let message = "오류 발생: \(error.localizedDescription)"
            emit(.error, pdfWriter?.pageCount ?? 0, message)
            return CaptureResult(
                success: false,
                stoppedEarly: true,
                stopReason: message,
                totalPages: pdfWriter?.pageCount ?? 0,
                capturedImages: capturedURLs,
                outputPDF: nil,
                isError: true
            )
        }
    }
}
