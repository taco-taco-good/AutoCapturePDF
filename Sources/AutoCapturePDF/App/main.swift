import Cocoa
import Foundation

// MARK: - Application Delegate

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let configURL: URL
    private let defaultOutputDir: URL
    private var windowController: MainWindowController?

    init(configURL: URL, defaultOutputDir: URL) {
        self.configURL = configURL
        self.defaultOutputDir = defaultOutputDir
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = Self.buildMainMenu()
        let controller = MainWindowController(
            configURL: configURL,
            defaultOutputDir: defaultOutputDir
        )
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.windowController = controller
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // MainWindowController.windowWillClose handles termination when the main window closes.
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        windowController?.handleAppTermination() ?? .terminateNow
    }

    private static func buildMainMenu() -> NSMenu {
        let mainMenu = NSMenu()

        // App Menu (Cmd+Q)
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenu.addItem(
            withTitle: "AutoCapturePDF 종료",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appMenuItem.submenu = appMenu

        // Edit Menu (Cmd+Z/X/C/V/A)
        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "편집")
        editMenu.addItem(withTitle: "실행 취소", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "다시 실행", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "오려두기", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "복사", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "붙여넣기", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "전체 선택", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu

        // Window Menu (Cmd+M / Cmd+W)
        let windowMenuItem = NSMenuItem()
        mainMenu.addItem(windowMenuItem)
        let windowMenu = NSMenu(title: "윈도우")
        windowMenu.addItem(withTitle: "최소화", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "닫기", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenuItem.submenu = windowMenu
        NSApp.windowsMenu = windowMenu

        return mainMenu
    }
}

// MARK: - CLI & Signal Helpers

private enum CLIHelper {
    static func resolveAppPaths() -> (configURL: URL, defaultOutputDir: URL) {
        let fm = FileManager.default
        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
        if fm.fileExists(atPath: cwd.appendingPathComponent("Sources/AutoCapturePDF").path) {
            return (
                cwd.appendingPathComponent("config.json"),
                cwd.appendingPathComponent("output", isDirectory: true)
            )
        }

        let exeDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        if exeDir.lastPathComponent == "MacOS" {
            let bundleParent = exeDir
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
            if fm.fileExists(atPath: bundleParent.appendingPathComponent("Sources/AutoCapturePDF").path) {
                return (
                    bundleParent.appendingPathComponent("config.json"),
                    bundleParent.appendingPathComponent("output", isDirectory: true)
                )
            }
        }

        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        let supportDir = appSupport.appendingPathComponent("AutoCapturePDF", isDirectory: true)
        let downloadsDir = fm.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
        return (
            supportDir.appendingPathComponent("config.json"),
            downloadsDir
        )
    }

    static func parseRect(_ text: String) -> CaptureRect? {
        let rawTokens = text
            .split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard rawTokens.count == 2 || rawTokens.count == 4 else {
            return nil
        }
        let ints = rawTokens.compactMap(Int.init)
        guard ints.count == rawTokens.count else {
            return nil
        }
        if ints.count == 2 {
            return CaptureRect(x: ints[0], y: ints[1], width: 1, height: 1)
        }
        return CaptureRect(x: ints[0], y: ints[1], width: ints[2], height: ints[3]).normalized
    }

    static func argValue(_ flag: String, in args: [String]) -> String? {
        guard let index = args.firstIndex(of: flag), index + 1 < args.count else {
            return nil
        }
        return args[index + 1]
    }

    static func printHelp() {
        print("""
        사용법:
          AutoCapturePDF                   (GUI 실행)
          AutoCapturePDF --cli --region x,y,w,h --click x,y[,w,h] [옵션]
          AutoCapturePDF --merge-dir <폴더> [--output <pdf>]

        옵션:
          --pages <N>           최대 캡처 페이지 수 (0=무제한, 기본 10)
          --delay <초>          클릭 후 대기 시간 (기본 0.2)
          --initial-delay <초>  시작 전 대기 시간 (기본 0.5)
          --output <경로>       출력 PDF 경로
          --no-stop-duplicate   동일 화면 자동 종료 끄기
          --keep-images         PDF 생성 후 개별 PNG 유지
        """)
    }

    static func installForceQuitSignalHandlers(onSignal: @escaping () -> Void) -> [DispatchSourceSignal] {
        var sources: [DispatchSourceSignal] = []
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .global(qos: .userInteractive))
            source.setEventHandler(handler: onSignal)
            source.resume()
            sources.append(source)
        }
        return sources
    }
}

// MARK: - Entry Point

let args = Array(CommandLine.arguments.dropFirst())
let appPaths = CLIHelper.resolveAppPaths()

if args.contains("--help") || args.contains("-h") {
    CLIHelper.printHelp()
    exit(0)
}

if let mergeDirPath = CLIHelper.argValue("--merge-dir", in: args) {
    let expandedDir = (mergeDirPath as NSString).expandingTildeInPath
    let dirURL = URL(fileURLWithPath: expandedDir, isDirectory: true)
    let outURL: URL
    if let rawOut = CLIHelper.argValue("--output", in: args) {
        outURL = URL(fileURLWithPath: (rawOut as NSString).expandingTildeInPath)
    } else {
        outURL = dirURL.appendingPathComponent("merged.pdf")
    }

    let allowedExtensions: Set<String> = ["png", "jpg", "jpeg", "webp"]
    let files = (try? FileManager.default.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: [.isDirectoryKey]))?
        .filter { allowedExtensions.contains($0.pathExtension.lowercased()) }
        .sorted { $0.lastPathComponent < $1.lastPathComponent } ?? []

    do {
        let pageCount = try NativeServices.mergeImagesToPDF(files, outputURL: outURL)
        print("PDF 병합 완료 (\(pageCount)페이지): \(outURL.path)")
        exit(0)
    } catch {
        fputs("오류: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}

if args.contains("--cli") {
    guard let regionStr = CLIHelper.argValue("--region", in: args),
          let capRect = CLIHelper.parseRect(regionStr),
          let clickStr = CLIHelper.argValue("--click", in: args),
          let clickRect = CLIHelper.parseRect(clickStr) else {
        fputs("--cli 모드에서는 유효한 --region (x,y,w,h) 과 --click (x,y 또는 x,y,w,h) 이 필요합니다.\n", stderr)
        exit(1)
    }

    var cfg = AppConfig()
    cfg.captureRect = capRect
    cfg.clickRect = clickRect
    if let pages = CLIHelper.argValue("--pages", in: args).flatMap(Int.init) {
        cfg.maxPages = max(0, pages)
    }
    if let delay = CLIHelper.argValue("--delay", in: args).flatMap(Double.init), delay.isFinite {
        cfg.delayAfterClick = max(0.0, delay)
    }
    if let initialDelay = CLIHelper.argValue("--initial-delay", in: args).flatMap(Double.init), initialDelay.isFinite {
        cfg.initialDelay = max(0.0, initialDelay)
    }
    cfg.stopOnDuplicate = !args.contains("--no-stop-duplicate")
    cfg.keepTempImages = args.contains("--keep-images")

    let formatter = DateFormatter()
    formatter.dateFormat = "yyyyMMdd_HHmmss"
    let outURL: URL
    if let rawOut = CLIHelper.argValue("--output", in: args) {
        outURL = URL(fileURLWithPath: (rawOut as NSString).expandingTildeInPath)
    } else {
        outURL = appPaths.defaultOutputDir
            .appendingPathComponent("capture_\(formatter.string(from: Date())).pdf")
    }

    let runner = CaptureRunner()
    let signalSources = CLIHelper.installForceQuitSignalHandlers {
        runner.requestForceStop()
        exit(130)
    }

    let result = withExtendedLifetime(signalSources) {
        runner.run(config: cfg, outputPDF: outURL) { progress in
            print("[\(progress.phase.rawValue)] \(progress.message)")
        }
    }
    if result.success, let pdf = result.outputPDF {
        print("완료: \(pdf.path) (\(result.totalPages)페이지)")
        exit(0)
    }
    fputs("실패/중단: \(result.stopReason)\n", stderr)
    exit(1)
}

// Default: Launch native Cocoa GUI
let signalSources = CLIHelper.installForceQuitSignalHandlers {
    NativeServices.terminateAllActiveProcesses()
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate(
    configURL: appPaths.configURL,
    defaultOutputDir: appPaths.defaultOutputDir
)
app.delegate = delegate
withExtendedLifetime(signalSources) {
    app.run()
}
