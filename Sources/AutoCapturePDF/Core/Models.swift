import Cocoa

// MARK: - Errors

enum CaptureError: LocalizedError {
    case invalidRegionSize(width: Int, height: Int)
    case screenCaptureFailed(detail: String)
    case imageDecodeFailed
    case noImagesToMerge
    case pdfCreationFailed(path: String)
    case pngDestinationFailed(path: String)
    case pngWriteFailed(path: String)
    case emptyScreenCaptureKitResult
    case screenCaptureKitTimedOut

    var errorDescription: String? {
        switch self {
        case let .invalidRegionSize(width, height):
            return "유효하지 않은 캡처 영역 크기입니다 (\(width)×\(height))."
        case let .screenCaptureFailed(detail):
            return "화면 캡처 실패 (\(detail)). '시스템 설정 > 개인정보 보호 및 보안 > 화면 기록' 권한을 확인하세요."
        case .imageDecodeFailed:
            return "캡처 이미지를 디코딩하지 못했습니다."
        case .noImagesToMerge:
            return "PDF로 합칠 캡처 이미지가 없습니다."
        case let .pdfCreationFailed(path):
            return "PDF 출력 파일을 생성할 수 없습니다: \(path)"
        case let .pngDestinationFailed(path):
            return "PNG 저장 대상을 생성할 수 없습니다: \(path)"
        case let .pngWriteFailed(path):
            return "PNG 저장에 실패했습니다: \(path)"
        case .emptyScreenCaptureKitResult:
            return "ScreenCaptureKit 이미지 캡처 결과가 비어 있습니다."
        case .screenCaptureKitTimedOut:
            return "ScreenCaptureKit 캡처 응답 시간이 초과되었습니다."
        }
    }
}

// MARK: - Geometry & Config

/// Screen rectangle in macOS global CoreGraphics logical coordinates (top-left origin).
struct CaptureRect: Codable, Equatable {
    var x: Int
    var y: Int
    var width: Int
    var height: Int

    var normalized: CaptureRect {
        let safeX = Int64(x)
        let safeY = Int64(y)
        let safeW = Int64(width)
        let safeH = Int64(height)

        let nx = safeW < 0 ? safeX + safeW : safeX
        let ny = safeH < 0 ? safeY + safeH : safeY
        let nw = safeW < 0 ? -safeW : safeW
        let nh = safeH < 0 ? -safeH : safeH

        return CaptureRect(
            x: Int(clamping: nx),
            y: Int(clamping: ny),
            width: Int(clamping: nw),
            height: Int(clamping: nh)
        )
    }

    var center: CGPoint {
        CGPoint(
            x: Double(x) + Double(width) / 2.0,
            y: Double(y) + Double(height) / 2.0
        )
    }

    func cgRect() -> CGRect {
        let r = normalized
        return CGRect(x: r.x, y: r.y, width: r.width, height: r.height)
    }
}

/// Persisted user settings for capture, click automation, and PDF output.
struct AppConfig: Codable {
    var captureRect = CaptureRect(x: 100, y: 100, width: 800, height: 600)
    var clickRect = CaptureRect(x: 950, y: 500, width: 1, height: 1)
    var maxPages: Int = 10
    var delayAfterClick: Double = 0.2
    var initialDelay: Double = 0.5
    var pdfDpi: Double = 144.0
    var doubleClick: Bool = false
    var stopOnDuplicate: Bool = true
    var keepTempImages: Bool = false
    var hideWindowDuringCapture: Bool = true
    var showGuideOverlay: Bool = true
    var outputDir: String = ""
}

// MARK: - Execution Progress & Result

enum CapturePhase: String {
    case countdown
    case capturing
    case clicking
    case waiting
    case merging
    case done
    case stopped
    case error
}

struct CaptureProgress {
    let phase: CapturePhase
    let currentPage: Int
    let maxPages: Int
    let message: String
    let latestImageURL: URL?
    let previewImage: NSImage?
}

struct CaptureResult {
    let success: Bool
    let stoppedEarly: Bool
    let stopReason: String
    let totalPages: Int
    let capturedImages: [URL]
    let outputPDF: URL?
    let isError: Bool
}
