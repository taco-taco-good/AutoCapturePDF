import Cocoa
import UniformTypeIdentifiers

// MARK: - Main Window Controller

final class MainWindowController: NSWindowController, NSWindowDelegate {
    // MARK: State & Dependencies

    private let configURL: URL
    private let defaultOutputDir: URL

    private var config = AppConfig()
    private var runner: CaptureRunner?
    private var overlayController: RegionOverlayController?
    private let guideController = GuideOverlayController()

    private var isRunning = false
    private var isBusyWithAction = false
    private var lastPDFURL: URL?
    private var terminateWhenFinished = false
    private var appTerminateReplyPending = false
    private var forceQuitGeneration = 0
    private var globalEscMonitor: Any?
    private var localEscMonitor: Any?

    // MARK: UI Controls

    private let permBar = NSView()
    private let permLabel = NSTextField(labelWithString: "")

    private let capXField = NSTextField()
    private let capYField = NSTextField()
    private let capWField = NSTextField()
    private let capHField = NSTextField()

    private let clkXField = NSTextField()
    private let clkYField = NSTextField()
    private let clkWField = NSTextField()
    private let clkHField = NSTextField()

    private let showGuideCheck = NSButton(
        checkboxWithTitle: "화면에 영역 테두리 표시",
        target: nil,
        action: nil
    )
    private let testCaptureBtn = NSButton(title: "🔍 캡처 테스트", target: nil, action: nil)
    private let testClickBtn = NSButton(title: "🖱️ 클릭 테스트", target: nil, action: nil)

    private let maxPagesField = NSTextField()
    private let delayClickField = NSTextField()
    private let initialDelayField = NSTextField()
    private let pdfDpiField = NSTextField()

    private let stopDuplicateCheck = NSButton(
        checkboxWithTitle: "끝 페이지(동일 화면) 자동 종료",
        target: nil,
        action: nil
    )
    private let hideWindowCheck = NSButton(
        checkboxWithTitle: "실행 중 이 창 최소화",
        target: nil,
        action: nil
    )
    private let doubleClickCheck = NSButton(
        checkboxWithTitle: "더블 클릭 사용",
        target: nil,
        action: nil
    )
    private let keepImagesCheck = NSButton(
        checkboxWithTitle: "PDF 생성 후 개별 PNG 보관",
        target: nil,
        action: nil
    )

    private let outputPathField = NSTextField()
    private let startBtn = NSButton(title: "▶ 캡처 시작", target: nil, action: nil)
    private let stopBtn = NSButton(title: "⏹ 중지 (ESC)", target: nil, action: nil)
    private let forceQuitBtn = NSButton(title: "⚡ 강제 종료", target: nil, action: nil)
    private let openDirBtn = NSButton(title: "📁 폴더", target: nil, action: nil)
    private let openPdfBtn = NSButton(title: "📄 PDF 열기", target: nil, action: nil)

    private let progressBar = NSProgressIndicator()
    private let statusLabel = NSTextField(wrappingLabelWithString: "준비 완료. 캡처 영역과 클릭 위치를 지정하세요.")
    private let previewImageView = NSImageView()
    private let previewPlaceholder = NSTextField(labelWithString: "캡처 미리보기")

    // MARK: Lifecycle

    init(configURL: URL, defaultOutputDir: URL) {
        self.configURL = configURL
        self.defaultOutputDir = defaultOutputDir

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 615),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "AutoCapturePDF"
        window.minSize = NSSize(width: 530, height: 580)
        window.center()

        super.init(window: window)
        window.delegate = self

        loadConfig()
        buildUI()
        syncFieldsFromConfig()
        refreshPermissions()

        if config.showGuideOverlay {
            guideController.show(captureRect: config.captureRect, clickRect: config.clickRect)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard isRunning else { return true }
        if terminateWhenFinished {
            forceTerminateApp()
            return true
        }
        beginGracefulStopAndExit(fromAppTermination: false)
        return false
    }

    func windowWillClose(_ notification: Notification) {
        removeEscapeMonitors()
        guideController.hide()
        NSApp.terminate(nil)
    }

    func handleAppTermination() -> NSApplication.TerminateReply {
        guard isRunning else { return .terminateNow }
        if terminateWhenFinished {
            forceTerminateApp()
            return .terminateNow
        }
        beginGracefulStopAndExit(fromAppTermination: true)
        return .terminateLater
    }

    private func beginGracefulStopAndExit(fromAppTermination: Bool) {
        terminateWhenFinished = true
        appTerminateReplyPending = fromAppTermination
        runner?.requestStop()
        statusLabel.stringValue = "PDF 저장 후 종료 중... (안 멈추면 닫기/Cmd+Q 재시도 또는 ⚡ 강제 종료)"

        forceQuitGeneration += 1
        let expectedGen = forceQuitGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
            guard let self,
                  self.isRunning,
                  self.terminateWhenFinished,
                  self.forceQuitGeneration == expectedGen else {
                return
            }
            self.forceTerminateApp()
        }
    }

    private func forceTerminateApp() {
        removeEscapeMonitors()
        runner?.requestForceStop()
        NativeServices.terminateAllActiveProcesses()
        guideController.hide()
        overlayController?.cancel()
        if appTerminateReplyPending {
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        exit(0)
    }

    private func installEscapeMonitors() {
        removeEscapeMonitors()
        globalEscMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                DispatchQueue.main.async {
                    self?.onStopCapture()
                }
            }
        }
        localEscMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53, let self, self.isRunning {
                self.onStopCapture()
                return nil
            }
            return event
        }
    }

    private func removeEscapeMonitors() {
        if let global = globalEscMonitor {
            NSEvent.removeMonitor(global)
            globalEscMonitor = nil
        }
        if let local = localEscMonitor {
            NSEvent.removeMonitor(local)
            localEscMonitor = nil
        }
    }

    // MARK: UI Construction

    private func buildUI() {
        guard let contentView = window?.contentView else { return }

        let rootStack = NSStackView()
        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 8
        rootStack.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 12, right: 14)
        rootStack.translatesAutoresizingMaskIntoConstraints = false

        contentView.addSubview(rootStack)
        NSLayoutConstraint.activate([
            rootStack.topAnchor.constraint(equalTo: contentView.topAnchor),
            rootStack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            rootStack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            rootStack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
        ])

        addSection(buildPermissionStrip(), to: rootStack)
        addSection(buildRegionSection(), to: rootStack)
        addSection(buildOptionsSection(), to: rootStack)
        addSection(buildOutputSection(), to: rootStack)
        addSection(buildExecutionSection(), to: rootStack)
    }

    private func addSection(_ section: NSView, to rootStack: NSStackView) {
        rootStack.addArrangedSubview(section)
        section.widthAnchor.constraint(equalTo: rootStack.widthAnchor, constant: -28).isActive = true
    }

    private func makeCard(title: String) -> (card: NSView, content: NSStackView) {
        let card = NSView()
        card.wantsLayer = true
        card.layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.55).cgColor
        card.layer?.borderColor = NSColor.separatorColor.cgColor
        card.layer?.borderWidth = 1.0
        card.layer?.cornerRadius = 10.0
        card.translatesAutoresizingMaskIntoConstraints = false

        let header = NSTextField(labelWithString: title)
        header.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        header.textColor = .labelColor
        header.translatesAutoresizingMaskIntoConstraints = false

        let divider = NSBox()
        divider.boxType = .separator
        divider.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 7
        stack.translatesAutoresizingMaskIntoConstraints = false

        card.addSubview(header)
        card.addSubview(divider)
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: card.topAnchor, constant: 8),
            header.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            header.trailingAnchor.constraint(lessThanOrEqualTo: card.trailingAnchor, constant: -12),
            divider.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 5),
            divider.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            divider.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: divider.bottomAnchor, constant: 7),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -10),
        ])
        return (card, stack)
    }

    private func makeHorizontalRow(spacing: CGFloat = 6) -> NSStackView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = spacing
        row.translatesAutoresizingMaskIntoConstraints = false
        return row
    }

    private func configureNumericField(_ field: NSTextField, width: CGFloat = 52) {
        field.alignment = .right
        field.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        field.translatesAutoresizingMaskIntoConstraints = false
        field.widthAnchor.constraint(equalToConstant: width).isActive = true
    }

    private func buildPermissionStrip() -> NSView {
        permBar.wantsLayer = true
        permBar.layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.45).cgColor
        permBar.layer?.borderColor = NSColor.separatorColor.cgColor
        permBar.layer?.borderWidth = 1.0
        permBar.layer?.cornerRadius = 8.0
        permBar.translatesAutoresizingMaskIntoConstraints = false

        let row = makeHorizontalRow(spacing: 6)
        permLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        permLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let scrBtn = NSButton(title: "화면 기록", target: self, action: #selector(onOpenScreenSettings))
        let accBtn = NSButton(title: "손쉬운 사용", target: self, action: #selector(onOpenAccSettings))
        let refBtn = NSButton(title: "↻", target: self, action: #selector(onRefreshPermissions))
        for btn in [scrBtn, accBtn, refBtn] {
            btn.controlSize = .small
            btn.font = NSFont.systemFont(ofSize: 11)
        }
        refBtn.toolTip = "권한 상태 새로고침"

        row.addArrangedSubview(permLabel)
        row.addArrangedSubview(scrBtn)
        row.addArrangedSubview(accBtn)
        row.addArrangedSubview(refBtn)

        permBar.addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: permBar.topAnchor, constant: 6),
            row.leadingAnchor.constraint(equalTo: permBar.leadingAnchor, constant: 10),
            row.trailingAnchor.constraint(equalTo: permBar.trailingAnchor, constant: -10),
            row.bottomAnchor.constraint(equalTo: permBar.bottomAnchor, constant: -6),
        ])
        return permBar
    }

    private func makeCoordinateRow(
        buttonTitle: String,
        action: Selector,
        fields: [(String, NSTextField)]
    ) -> NSStackView {
        let row = makeHorizontalRow(spacing: 6)
        let button = NSButton(title: buttonTitle, target: self, action: action)
        button.bezelStyle = .rounded
        button.widthAnchor.constraint(equalToConstant: 144).isActive = true
        row.addArrangedSubview(button)

        for (labelText, field) in fields {
            let label = NSTextField(labelWithString: labelText)
            label.font = NSFont.systemFont(ofSize: 11)
            label.textColor = .secondaryLabelColor
            row.addArrangedSubview(label)
            configureNumericField(field)
            row.addArrangedSubview(field)
        }
        return row
    }

    private func buildRegionSection() -> NSView {
        let section = makeCard(title: "1. 캡처 영역 & 클릭 대상")

        let capRow = makeCoordinateRow(
            buttonTitle: "📐 캡처 영역 선택",
            action: #selector(onSelectCaptureRegion),
            fields: [("X", capXField), ("Y", capYField), ("W", capWField), ("H", capHField)]
        )
        let clkRow = makeCoordinateRow(
            buttonTitle: "🖱️ 클릭 위치/영역",
            action: #selector(onSelectClickTarget),
            fields: [("X", clkXField), ("Y", clkYField), ("W", clkWField), ("H", clkHField)]
        )

        let helperRow = makeHorizontalRow(spacing: 10)
        testCaptureBtn.target = self
        testCaptureBtn.action = #selector(onTestCapture)
        testClickBtn.target = self
        testClickBtn.action = #selector(onTestClick)
        showGuideCheck.target = self
        showGuideCheck.action = #selector(onToggleGuide)

        testCaptureBtn.controlSize = .small
        testClickBtn.controlSize = .small
        showGuideCheck.controlSize = .small

        helperRow.addArrangedSubview(testCaptureBtn)
        helperRow.addArrangedSubview(testClickBtn)
        helperRow.addArrangedSubview(showGuideCheck)

        section.content.addArrangedSubview(capRow)
        section.content.addArrangedSubview(clkRow)
        section.content.addArrangedSubview(helperRow)
        return section.card
    }

    private func buildOptionsSection() -> NSView {
        let section = makeCard(title: "2. 반복 & PDF 옵션")

        let numRow = makeHorizontalRow(spacing: 8)
        configureNumericField(maxPagesField, width: 50)
        configureNumericField(delayClickField, width: 46)
        configureNumericField(initialDelayField, width: 44)
        configureNumericField(pdfDpiField, width: 46)

        for (title, field) in [
            ("페이지(0=무제한)", maxPagesField),
            ("클릭후(초)", delayClickField),
            ("시작대기", initialDelayField),
            ("DPI", pdfDpiField),
        ] {
            let lbl = NSTextField(labelWithString: title)
            lbl.font = NSFont.systemFont(ofSize: 11.5)
            lbl.textColor = .secondaryLabelColor
            numRow.addArrangedSubview(lbl)
            numRow.addArrangedSubview(field)
        }

        let chkRow1 = makeHorizontalRow(spacing: 14)
        let chkRow2 = makeHorizontalRow(spacing: 14)
        for chk in [stopDuplicateCheck, hideWindowCheck, doubleClickCheck, keepImagesCheck] {
            chk.controlSize = .small
            chk.font = NSFont.systemFont(ofSize: 11.5)
        }
        chkRow1.addArrangedSubview(stopDuplicateCheck)
        chkRow1.addArrangedSubview(hideWindowCheck)

        chkRow2.addArrangedSubview(keepImagesCheck)
        chkRow2.addArrangedSubview(doubleClickCheck)

        section.content.addArrangedSubview(numRow)
        section.content.addArrangedSubview(chkRow1)
        section.content.addArrangedSubview(chkRow2)
        return section.card
    }

    private func buildOutputSection() -> NSView {
        let section = makeCard(title: "3. PDF 저장 경로")
        let row = makeHorizontalRow(spacing: 6)
        outputPathField.font = NSFont.systemFont(ofSize: 11.5)
        outputPathField.lineBreakMode = .byTruncatingMiddle
        outputPathField.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let browseBtn = NSButton(title: "변경...", target: self, action: #selector(onBrowseOutput))
        let newNameBtn = NSButton(title: "새 이름", target: self, action: #selector(onNewTimestampFilename))
        browseBtn.controlSize = .small
        newNameBtn.controlSize = .small

        row.addArrangedSubview(outputPathField)
        row.addArrangedSubview(browseBtn)
        row.addArrangedSubview(newNameBtn)
        section.content.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: section.content.widthAnchor).isActive = true
        return section.card
    }

    private func buildExecutionSection() -> NSView {
        let section = makeCard(title: "4. 실행 및 미리보기")

        let btnRow = makeHorizontalRow(spacing: 8)
        startBtn.target = self
        startBtn.action = #selector(onStartCapture)
        startBtn.bezelColor = .controlAccentColor

        stopBtn.target = self
        stopBtn.action = #selector(onStopCapture)
        stopBtn.isEnabled = false

        forceQuitBtn.target = self
        forceQuitBtn.action = #selector(onForceQuit)
        forceQuitBtn.bezelColor = .systemRed
        forceQuitBtn.isEnabled = false

        openDirBtn.target = self
        openDirBtn.action = #selector(onOpenOutputDir)

        openPdfBtn.target = self
        openPdfBtn.action = #selector(onOpenLastPDF)
        openPdfBtn.isEnabled = false

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        btnRow.addArrangedSubview(startBtn)
        btnRow.addArrangedSubview(stopBtn)
        btnRow.addArrangedSubview(forceQuitBtn)
        btnRow.addArrangedSubview(spacer)
        btnRow.addArrangedSubview(openDirBtn)
        btnRow.addArrangedSubview(openPdfBtn)
        section.content.addArrangedSubview(btnRow)
        btnRow.widthAnchor.constraint(equalTo: section.content.widthAnchor).isActive = true

        // Prominent shortcut & emergency stop callout banner
        let tipBanner = buildShortcutBanner()
        section.content.addArrangedSubview(tipBanner)
        tipBanner.widthAnchor.constraint(equalTo: section.content.widthAnchor).isActive = true

        // Progress + Status + Preview side-by-side layout
        let bottomRow = makeHorizontalRow(spacing: 12)
        bottomRow.alignment = .top

        let statusCol = NSStackView()
        statusCol.orientation = .vertical
        statusCol.alignment = .leading
        statusCol.spacing = 6
        statusCol.translatesAutoresizingMaskIntoConstraints = false

        progressBar.isIndeterminate = false
        progressBar.minValue = 0
        progressBar.maxValue = 10
        progressBar.doubleValue = 0
        progressBar.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        statusLabel.maximumNumberOfLines = 4
        statusLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        statusCol.addArrangedSubview(progressBar)
        statusCol.addArrangedSubview(statusLabel)
        progressBar.widthAnchor.constraint(equalTo: statusCol.widthAnchor).isActive = true
        statusLabel.widthAnchor.constraint(equalTo: statusCol.widthAnchor).isActive = true

        let previewContainer = buildPreviewContainer()
        bottomRow.addArrangedSubview(statusCol)
        bottomRow.addArrangedSubview(previewContainer)

        section.content.addArrangedSubview(bottomRow)
        bottomRow.widthAnchor.constraint(equalTo: section.content.widthAnchor).isActive = true
        return section.card
    }

    private func buildShortcutBanner() -> NSView {
        let banner = NSView()
        banner.wantsLayer = true
        banner.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.11).cgColor
        banner.layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.35).cgColor
        banner.layer?.borderWidth = 1.0
        banner.layer?.cornerRadius = 7.0
        banner.translatesAutoresizingMaskIntoConstraints = false

        let text = NSTextField(
            wrappingLabelWithString:
                "💡 중지 방법: 실행 중 언제든 [ESC] 키 또는 마우스를 화면 좌상단 (0, 0)으로 옮기면 현재까지 찍은 PDF를 저장하고 멈춥니다.\n" +
                "⚡ 강제 종료: 응답이 없을 때는 [⚡ 강제 종료] 버튼 또는 [Cmd + Q] / 창 닫기를 두 번 누르세요."
        )
        text.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        text.textColor = .labelColor
        text.translatesAutoresizingMaskIntoConstraints = false

        banner.addSubview(text)
        NSLayoutConstraint.activate([
            text.topAnchor.constraint(equalTo: banner.topAnchor, constant: 6),
            text.leadingAnchor.constraint(equalTo: banner.leadingAnchor, constant: 9),
            text.trailingAnchor.constraint(equalTo: banner.trailingAnchor, constant: -9),
            text.bottomAnchor.constraint(equalTo: banner.bottomAnchor, constant: -6),
        ])
        return banner
    }

    private func buildPreviewContainer() -> NSView {
        let previewContainer = NSView()
        previewContainer.wantsLayer = true
        previewContainer.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        previewContainer.layer?.borderColor = NSColor.separatorColor.cgColor
        previewContainer.layer?.borderWidth = 1.0
        previewContainer.layer?.cornerRadius = 6.0
        previewContainer.translatesAutoresizingMaskIntoConstraints = false

        previewContainer.widthAnchor.constraint(equalToConstant: 140).isActive = true
        previewContainer.heightAnchor.constraint(equalToConstant: 100).isActive = true

        previewImageView.imageScaling = .scaleProportionallyDown
        previewImageView.translatesAutoresizingMaskIntoConstraints = false
        previewImageView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        previewImageView.setContentHuggingPriority(.defaultLow, for: .vertical)
        previewImageView.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        previewImageView.setContentCompressionResistancePriority(.init(1), for: .vertical)

        previewPlaceholder.textColor = .secondaryLabelColor
        previewPlaceholder.font = NSFont.systemFont(ofSize: 10.5)
        previewPlaceholder.alignment = .center
        previewPlaceholder.translatesAutoresizingMaskIntoConstraints = false

        previewContainer.addSubview(previewImageView)
        previewContainer.addSubview(previewPlaceholder)
        NSLayoutConstraint.activate([
            previewImageView.topAnchor.constraint(equalTo: previewContainer.topAnchor, constant: 4),
            previewImageView.leadingAnchor.constraint(equalTo: previewContainer.leadingAnchor, constant: 4),
            previewImageView.trailingAnchor.constraint(equalTo: previewContainer.trailingAnchor, constant: -4),
            previewImageView.bottomAnchor.constraint(equalTo: previewContainer.bottomAnchor, constant: -4),
            previewPlaceholder.centerXAnchor.constraint(equalTo: previewContainer.centerXAnchor),
            previewPlaceholder.centerYAnchor.constraint(equalTo: previewContainer.centerYAnchor),
        ])
        return previewContainer
    }

    // MARK: Config Persistence

    private func refreshPermissions() {
        let perms = NativeServices.checkPermissions()
        let scr = perms.screenRecording ? "허용 ✅" : "필요 ⚠️"
        let acc = perms.accessibility ? "허용 ✅" : "필요 ⚠️"
        permLabel.stringValue = "권한  ·  화면 기록: \(scr)   |   손쉬운 사용: \(acc)"

        let allGranted = perms.screenRecording && perms.accessibility
        permBar.layer?.borderColor = allGranted
            ? NSColor.separatorColor.cgColor
            : NSColor.systemOrange.withAlphaComponent(0.75).cgColor
    }

    private func parseInt(_ field: NSTextField, name: String, min minValue: Int? = nil, max maxValue: Int? = nil) throws -> Int {
        let cleaned = field.stringValue
            .replacingOccurrences(of: ",", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Int(cleaned) else {
            throw NSError(domain: "AutoCapturePDF", code: 100, userInfo: [
                NSLocalizedDescriptionKey: "'\(name)' 값이 올바른 정수가 아닙니다."
            ])
        }
        if let minValue, value < minValue {
            throw NSError(domain: "AutoCapturePDF", code: 101, userInfo: [
                NSLocalizedDescriptionKey: "'\(name)' 값은 \(minValue) 이상이어야 합니다."
            ])
        }
        if let maxValue, value > maxValue {
            return maxValue
        }
        return value
    }

    private func parseDouble(_ field: NSTextField, name: String, min minValue: Double, max maxValue: Double) throws -> Double {
        let cleaned = field.stringValue
            .replacingOccurrences(of: ",", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Double(cleaned), value.isFinite else {
            throw NSError(domain: "AutoCapturePDF", code: 102, userInfo: [
                NSLocalizedDescriptionKey: "'\(name)' 값이 올바른 숫자가 아닙니다."
            ])
        }
        guard value >= minValue && value <= maxValue else {
            throw NSError(domain: "AutoCapturePDF", code: 103, userInfo: [
                NSLocalizedDescriptionKey: "'\(name)' 값은 \(minValue) ~ \(maxValue) 범위여야 합니다."
            ])
        }
        return value
    }

    private func expandedPath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed as NSString).expandingTildeInPath
    }

    private func readConfigFromFieldsStrict() throws -> AppConfig {
        var cfg = config
        cfg.captureRect = CaptureRect(
            x: try parseInt(capXField, name: "캡처 X"),
            y: try parseInt(capYField, name: "캡처 Y"),
            width: try parseInt(capWField, name: "캡처 너비 W", min: 5),
            height: try parseInt(capHField, name: "캡처 높이 H", min: 5)
        ).normalized
        cfg.clickRect = CaptureRect(
            x: try parseInt(clkXField, name: "클릭 X"),
            y: try parseInt(clkYField, name: "클릭 Y"),
            width: try parseInt(clkWField, name: "클릭 너비 W", min: 1),
            height: try parseInt(clkHField, name: "클릭 높이 H", min: 1)
        ).normalized
        cfg.maxPages = try parseInt(maxPagesField, name: "페이지", min: 0, max: 100_000)
        cfg.delayAfterClick = try parseDouble(delayClickField, name: "클릭후(초)", min: 0.0, max: 300.0)
        cfg.initialDelay = try parseDouble(initialDelayField, name: "시작대기", min: 0.0, max: 300.0)
        cfg.pdfDpi = try parseDouble(pdfDpiField, name: "DPI", min: 72.0, max: 600.0)
        cfg.stopOnDuplicate = (stopDuplicateCheck.state == .on)
        cfg.hideWindowDuringCapture = (hideWindowCheck.state == .on)
        cfg.doubleClick = (doubleClickCheck.state == .on)
        cfg.keepTempImages = (keepImagesCheck.state == .on)
        cfg.showGuideOverlay = (showGuideCheck.state == .on)

        let outPath = expandedPath(outputPathField.stringValue)
        if !outPath.isEmpty {
            cfg.outputDir = URL(fileURLWithPath: outPath).deletingLastPathComponent().path
        }
        return cfg
    }

    private func readConfigFromFields() -> AppConfig {
        if let strict = try? readConfigFromFieldsStrict() {
            return strict
        }
        var cfg = config
        cfg.stopOnDuplicate = (stopDuplicateCheck.state == .on)
        cfg.hideWindowDuringCapture = (hideWindowCheck.state == .on)
        cfg.doubleClick = (doubleClickCheck.state == .on)
        cfg.keepTempImages = (keepImagesCheck.state == .on)
        cfg.showGuideOverlay = (showGuideCheck.state == .on)
        return cfg
    }

    private func syncFieldsFromConfig() {
        capXField.integerValue = config.captureRect.x
        capYField.integerValue = config.captureRect.y
        capWField.integerValue = config.captureRect.width
        capHField.integerValue = config.captureRect.height

        clkXField.integerValue = config.clickRect.x
        clkYField.integerValue = config.clickRect.y
        clkWField.integerValue = config.clickRect.width
        clkHField.integerValue = config.clickRect.height

        maxPagesField.integerValue = config.maxPages
        delayClickField.stringValue = String(format: "%.1f", config.delayAfterClick)
        initialDelayField.stringValue = String(format: "%.1f", config.initialDelay)
        pdfDpiField.stringValue = String(format: "%.0f", config.pdfDpi)

        stopDuplicateCheck.state = config.stopOnDuplicate ? .on : .off
        hideWindowCheck.state = config.hideWindowDuringCapture ? .on : .off
        doubleClickCheck.state = config.doubleClick ? .on : .off
        keepImagesCheck.state = config.keepTempImages ? .on : .off
        showGuideCheck.state = config.showGuideOverlay ? .on : .off

        if outputPathField.stringValue.isEmpty {
            outputPathField.stringValue = makeTimestampPDFPath().path
        }
    }

    private func makeTimestampPDFPath() -> URL {
        let dirPath = config.outputDir.isEmpty ? defaultOutputDir.path : config.outputDir
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        return URL(fileURLWithPath: dirPath, isDirectory: true)
            .appendingPathComponent("capture_\(formatter.string(from: Date())).pdf")
    }

    private func saveConfig() {
        let current = readConfigFromFields()
        config = current
        try? FileManager.default.createDirectory(
            at: configURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if let data = try? JSONEncoder().encode(current) {
            try? data.write(to: configURL)
        }
    }

    private func loadConfig() {
        guard let data = try? Data(contentsOf: configURL),
              let loaded = try? JSONDecoder().decode(AppConfig.self, from: data) else {
            return
        }
        config = loaded
    }

    // MARK: Actions

    @objc private func onRefreshPermissions() {
        refreshPermissions()
    }

    @objc private func onOpenAccSettings() {
        NativeServices.openAccessibilitySettings()
    }

    @objc private func onOpenScreenSettings() {
        NativeServices.openScreenRecordingSettings()
    }

    @objc private func onToggleGuide() {
        let cfg = readConfigFromFields()
        if showGuideCheck.state == .on {
            guideController.show(captureRect: cfg.captureRect, clickRect: cfg.clickRect)
        } else {
            guideController.hide()
        }
        saveConfig()
    }

    @objc private func onSelectCaptureRegion() {
        beginOverlaySelection(mode: .captureRegion)
    }

    @objc private func onSelectClickTarget() {
        beginOverlaySelection(mode: .clickTarget)
    }

    private func beginOverlaySelection(mode: SelectionMode) {
        guard !isRunning, !isBusyWithAction else { return }
        isBusyWithAction = true
        let cfg = readConfigFromFields()
        guideController.hide()
        window?.orderOut(nil)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
            guard let self else { return }
            let selector = RegionOverlayController(
                mode: mode,
                existingCaptureRect: cfg.captureRect,
                existingClickRect: cfg.clickRect
            )
            self.overlayController = selector
            selector.beginSelection { [weak self] selected in
                guard let self else { return }
                self.overlayController = nil
                self.isBusyWithAction = false
                self.window?.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)

                if let rect = selected {
                    switch mode {
                    case .captureRegion:
                        self.capXField.integerValue = rect.x
                        self.capYField.integerValue = rect.y
                        self.capWField.integerValue = rect.width
                        self.capHField.integerValue = rect.height
                        self.statusLabel.stringValue = "캡처 영역 설정됨: (\(rect.x), \(rect.y)) \(rect.width)×\(rect.height)"
                    case .clickTarget:
                        self.clkXField.integerValue = rect.x
                        self.clkYField.integerValue = rect.y
                        self.clkWField.integerValue = rect.width
                        self.clkHField.integerValue = rect.height
                        let center = rect.center
                        self.statusLabel.stringValue = "클릭 위치 설정됨: (\(Int(round(center.x))), \(Int(round(center.y)))) [\(rect.width)×\(rect.height)]"
                    }
                    self.saveConfig()
                }

                if self.showGuideCheck.state == .on {
                    let updated = self.readConfigFromFields()
                    self.guideController.show(captureRect: updated.captureRect, clickRect: updated.clickRect)
                }
            }
        }
    }

    @objc private func onTestCapture() {
        guard !isRunning, !isBusyWithAction else { return }
        let cfg: AppConfig
        do {
            cfg = try readConfigFromFieldsStrict()
        } catch {
            showAlert(title: "설정 오류", message: error.localizedDescription)
            return
        }

        isBusyWithAction = true
        let wasGuideVisible = guideController.isVisible
        guideController.hide()
        window?.orderOut(nil)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { [weak self] in
            guard let self else { return }
            let previewURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("autocapturepdf_test_preview_\(UUID().uuidString).png")
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let captureResult: Result<NSImage, Error>
                do {
                    try NativeServices.captureRegion(cfg.captureRect, to: previewURL)
                    if let img = NSImage(contentsOf: previewURL) {
                        captureResult = .success(img)
                    } else {
                        captureResult = .failure(CaptureError.imageDecodeFailed)
                    }
                } catch {
                    captureResult = .failure(error)
                }
                try? FileManager.default.removeItem(at: previewURL)

                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.isBusyWithAction = false
                    self.window?.makeKeyAndOrderFront(nil)
                    NSApp.activate(ignoringOtherApps: true)
                    switch captureResult {
                    case let .success(img):
                        self.updatePreview(image: img)
                        self.statusLabel.stringValue = "테스트 캡처 성공 (\(cfg.captureRect.width)×\(cfg.captureRect.height))"
                    case let .failure(err):
                        self.showAlert(title: "캡처 실패", message: err.localizedDescription)
                    }
                    if wasGuideVisible {
                        self.guideController.show(captureRect: cfg.captureRect, clickRect: cfg.clickRect)
                    }
                }
            }
        }
    }

    @objc private func onTestClick() {
        guard !isRunning, !isBusyWithAction else { return }
        let perms = NativeServices.checkPermissions()
        refreshPermissions()
        if !perms.accessibility {
            let alert = NSAlert()
            alert.messageText = "손쉬운 사용(접근성) 권한 필요"
            alert.informativeText = "자동 클릭 기능을 사용하려면 '시스템 설정 > 개인정보 보호 및 보안 > 손쉬운 사용'에서 이 앱(또는 터미널)을 허용해야 합니다."
            alert.addButton(withTitle: "설정 열기")
            alert.addButton(withTitle: "취소")
            if alert.runModal() == .alertFirstButtonReturn {
                NativeServices.openAccessibilitySettings()
            }
            return
        }

        let cfg: AppConfig
        do {
            cfg = try readConfigFromFieldsStrict()
        } catch {
            showAlert(title: "설정 오류", message: error.localizedDescription)
            return
        }

        isBusyWithAction = true
        let center = cfg.clickRect.center
        let wasGuideVisible = guideController.isVisible
        guideController.hide()
        window?.orderOut(nil)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.20) { [weak self] in
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                NativeServices.clickAt(x: center.x, y: center.y, doubleClick: cfg.doubleClick)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) { [weak self] in
                    guard let self else { return }
                    self.isBusyWithAction = false
                    self.window?.makeKeyAndOrderFront(nil)
                    NSApp.activate(ignoringOtherApps: true)
                    self.statusLabel.stringValue = "클릭 테스트 완료: (\(Int(round(center.x))), \(Int(round(center.y))))"
                    if wasGuideVisible {
                        self.guideController.show(captureRect: cfg.captureRect, clickRect: cfg.clickRect)
                    }
                }
            }
        }
    }

    func updatePreview(image: NSImage) {
        previewImageView.image = image
        previewPlaceholder.isHidden = true
    }

    func updatePreview(url: URL) {
        if let image = NSImage(contentsOf: url) {
            updatePreview(image: image)
        }
    }

    @objc private func onBrowseOutput() {
        let panel = NSSavePanel()
        panel.title = "PDF 저장 위치 선택"
        panel.allowedContentTypes = [.pdf]
        let current = URL(fileURLWithPath: outputPathField.stringValue)
        panel.directoryURL = current.deletingLastPathComponent()
        panel.nameFieldStringValue = current.lastPathComponent.isEmpty ? "capture.pdf" : current.lastPathComponent
        if panel.runModal() == .OK, let url = panel.url {
            outputPathField.stringValue = url.path
            saveConfig()
        }
    }

    @objc private func onNewTimestampFilename() {
        outputPathField.stringValue = makeTimestampPDFPath().path
    }

    @objc private func onStartCapture() {
        guard !isRunning, !isBusyWithAction else { return }
        refreshPermissions()
        let perms = NativeServices.checkPermissions()
        if !perms.accessibility {
            let alert = NSAlert()
            alert.messageText = "손쉬운 사용(접근성) 권한이 없습니다"
            alert.informativeText = "손쉬운 사용 권한이 없으면 다음 페이지 자동 클릭이 동작하지 않아 1페이지에서 멈출 수 있습니다. 설정을 여시겠습니까?"
            alert.addButton(withTitle: "설정 열기")
            alert.addButton(withTitle: "그냥 시작")
            alert.addButton(withTitle: "취소")
            let response = alert.runModal()
            if response == .alertFirstButtonReturn {
                NativeServices.openAccessibilitySettings()
                return
            } else if response == .alertThirdButtonReturn {
                return
            }
        }

        var cfg: AppConfig
        do {
            cfg = try readConfigFromFieldsStrict()
        } catch {
            showAlert(title: "설정 오류", message: error.localizedDescription)
            return
        }

        if cfg.maxPages == 0 && !cfg.stopOnDuplicate {
            let alert = NSAlert()
            alert.messageText = "자동 종료 옵션 확인"
            alert.informativeText = "페이지가 '0(무제한)'으로 설정되어 있는데 '끝 페이지 자동 종료'가 꺼져 있습니다. 끝까지 갔을 때 자동으로 멈추도록 켤까요?"
            alert.addButton(withTitle: "자동 종료 켜고 시작")
            alert.addButton(withTitle: "그냥 시작 (ESC로 수동 중지)")
            alert.addButton(withTitle: "취소")
            let response = alert.runModal()
            if response == .alertFirstButtonReturn {
                stopDuplicateCheck.state = .on
                cfg.stopOnDuplicate = true
            } else if response == .alertThirdButtonReturn {
                return
            }
        }

        var rawOut = expandedPath(outputPathField.stringValue)
        if rawOut.isEmpty {
            rawOut = makeTimestampPDFPath().path
            outputPathField.stringValue = rawOut
        }
        var outURL = URL(fileURLWithPath: rawOut)
        if outURL.pathExtension.lowercased() != "pdf" {
            outURL = outURL.appendingPathExtension("pdf")
        }
        outputPathField.stringValue = outURL.path

        saveConfig()
        guideController.hide()

        isRunning = true
        terminateWhenFinished = false
        appTerminateReplyPending = false
        startBtn.isEnabled = false
        stopBtn.isEnabled = true
        forceQuitBtn.isEnabled = true
        openPdfBtn.isEnabled = false
        installEscapeMonitors()

        if cfg.maxPages > 0 {
            progressBar.isIndeterminate = false
            progressBar.maxValue = Double(cfg.maxPages)
            progressBar.doubleValue = 0
        } else {
            progressBar.isIndeterminate = true
            progressBar.startAnimation(nil)
        }

        if cfg.hideWindowDuringCapture {
            window?.miniaturize(nil)
        }

        let job = CaptureRunner()
        self.runner = job

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = job.run(config: cfg, outputPDF: outURL) { progress in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.statusLabel.stringValue = progress.message
                    if progress.maxPages > 0 {
                        self.progressBar.doubleValue = Double(min(progress.currentPage, progress.maxPages))
                    }
                    if let previewImg = progress.previewImage {
                        self.updatePreview(image: previewImg)
                    } else if let imgURL = progress.latestImageURL {
                        self.updatePreview(url: imgURL)
                    }
                }
            }
            DispatchQueue.main.async {
                self?.onFinished(result: result, cfg: cfg)
            }
        }
    }

    @objc private func onStopCapture() {
        guard isRunning else { return }
        runner?.requestStop()
        statusLabel.stringValue = "중지 요청 중... (현재까지 PDF 저장 중, 안 멈추면 ⚡ 강제 종료)"
    }

    @objc private func onForceQuit() {
        forceTerminateApp()
    }

    private func onFinished(result: CaptureResult, cfg: AppConfig) {
        removeEscapeMonitors()
        isRunning = false
        progressBar.stopAnimation(nil)
        progressBar.isIndeterminate = false
        startBtn.isEnabled = true
        stopBtn.isEnabled = false
        forceQuitBtn.isEnabled = false

        if terminateWhenFinished {
            if appTerminateReplyPending {
                NSApp.reply(toApplicationShouldTerminate: true)
            } else {
                NSApp.terminate(nil)
            }
            return
        }

        if cfg.hideWindowDuringCapture {
            window?.deminiaturize(nil)
            window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }

        if showGuideCheck.state == .on {
            guideController.show(captureRect: cfg.captureRect, clickRect: cfg.clickRect)
        }

        if result.success, let pdfURL = result.outputPDF {
            lastPDFURL = pdfURL
            openPdfBtn.isEnabled = true
            statusLabel.stringValue = "\(result.stopReason) → \(pdfURL.path)"
            showAlert(
                title: "완료",
                message: "PDF 생성이 완료되었습니다.\n\n파일: \(pdfURL.path)\n총 페이지: \(result.totalPages)"
            )
        } else {
            statusLabel.stringValue = result.stopReason
            if result.isError {
                showAlert(title: "실행 오류", message: result.stopReason)
            }
        }
    }

    @objc private func onOpenLastPDF() {
        if let url = lastPDFURL, FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func onOpenOutputDir() {
        let rawOut = expandedPath(outputPathField.stringValue)
        let dir = rawOut.isEmpty ? defaultOutputDir : URL(fileURLWithPath: rawOut).deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    private func showAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "확인")
        if let window {
            alert.beginSheetModal(for: window, completionHandler: nil)
        } else {
            alert.runModal()
        }
    }
}
