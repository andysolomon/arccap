import AppKit
import UniformTypeIdentifiers

/// Content view: transparent capture "hole" surrounded by a thin frame,
/// with an opaque control bar along the bottom.
final class FrameView: NSView {
    static let barHeight: CGFloat = 56
    static let borderThickness: CGFloat = 5

    var isRecording = false {
        didSet { needsDisplay = true }
    }

    var holeRect: NSRect {
        let t = FrameView.borderThickness
        return NSRect(x: t,
                      y: FrameView.barHeight,
                      width: max(1, bounds.width - 2 * t),
                      height: max(1, bounds.height - FrameView.barHeight - t))
    }

    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        let t = FrameView.borderThickness
        let barH = FrameView.barHeight

        NSColor.windowBackgroundColor.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: barH).fill()

        let border = isRecording ? NSColor.systemRed : NSColor(white: 0.45, alpha: 0.95)
        border.setFill()
        NSRect(x: 0, y: barH, width: t, height: bounds.height - barH).fill()
        NSRect(x: bounds.width - t, y: barH, width: t, height: bounds.height - barH).fill()
        NSRect(x: 0, y: bounds.height - t, width: bounds.width, height: t).fill()
        // The hole itself stays undrawn (alpha 0): clicks pass through to the
        // content being recorded, exactly like LICEcap's cut-out.
    }
}

final class MainWindowController: NSWindowController, NSWindowDelegate {
    private let frameView = FrameView()
    private let widthField = NSTextField(string: "500")
    private let heightField = NSTextField(string: "300")
    private let fpsField = NSTextField(string: "12")
    private let cursorCheckbox = NSButton(checkboxWithTitle: "Cursor", target: nil, action: nil)
    private let clicksCheckbox = NSButton(checkboxWithTitle: "Clicks", target: nil, action: nil)
    private let pauseButton = NSButton(title: "Pause", target: nil, action: nil)
    private let recordButton = NSButton(title: "Record…", target: nil, action: nil)

    private var recorder: Recorder?
    private var recordingURL: URL?
    private var framesWritten = 0
    private var titleTimer: Timer?
    private var recordStart: Date?
    private var pausedAccum: TimeInterval = 0
    private var pauseStart: Date?
    private var moveDebounce: DispatchWorkItem?
    private var recordingDisplayID: CGDirectDisplayID = 0

    private var isRecording: Bool { recorder != nil }
    private var isPaused: Bool { pauseStart != nil }

    convenience init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 580, height: 380),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        self.init(window: window)
        window.title = "ArcCap"
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.isMovableByWindowBackground = false
        window.contentMinSize = NSSize(width: 545, height: FrameView.barHeight + 80)
        window.level = .floating
        window.delegate = self
        window.contentView = frameView
        window.center()
        buildControls()
        updateSizeFields()
    }

    private func buildControls() {
        for field in [widthField, heightField, fpsField] {
            field.alignment = .center
            field.target = self
            field.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        }
        widthField.action = #selector(applySizeFields)
        heightField.action = #selector(applySizeFields)
        fpsField.action = #selector(applyFPSField)

        cursorCheckbox.state = .on
        clicksCheckbox.state = .on
        clicksCheckbox.toolTip = "Draw a highlight ring where you click"

        recordButton.target = self
        recordButton.action = #selector(toggleRecord)
        recordButton.bezelStyle = .rounded

        pauseButton.target = self
        pauseButton.action = #selector(togglePause)
        pauseButton.bezelStyle = .rounded
        pauseButton.isEnabled = false

        let sizeLabel = makeLabel("Size:")
        let xLabel = makeLabel("×")
        let fpsLabel = makeLabel("FPS:")
        let spacer = NSView()
        spacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)

        let stack = NSStackView(views: [sizeLabel, widthField, xLabel, heightField,
                                        fpsLabel, fpsField, cursorCheckbox, clicksCheckbox,
                                        spacer, pauseButton, recordButton])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        frameView.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: frameView.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: frameView.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: frameView.bottomAnchor),
            stack.heightAnchor.constraint(equalToConstant: FrameView.barHeight),
            widthField.widthAnchor.constraint(equalToConstant: 56),
            heightField.widthAnchor.constraint(equalToConstant: 56),
            fpsField.widthAnchor.constraint(equalToConstant: 40),
        ])
    }

    private func makeLabel(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.textColor = .secondaryLabelColor
        return label
    }

    // MARK: - Size / FPS fields

    private func updateSizeFields() {
        let hole = frameView.holeRect
        widthField.stringValue = String(Int(hole.width))
        heightField.stringValue = String(Int(hole.height))
    }

    @objc private func applySizeFields() {
        guard !isRecording, let window else { return }
        let w = CGFloat(clampInt(widthField.integerValue, 50, 4000))
        let h = CGFloat(clampInt(heightField.integerValue, 50, 4000))
        let t = FrameView.borderThickness
        window.setContentSize(NSSize(width: w + 2 * t,
                                     height: h + FrameView.barHeight + t))
        updateSizeFields()
    }

    @objc private func applyFPSField() {
        fpsField.integerValue = clampInt(fpsField.integerValue, 1, 60)
    }

    private func clampInt(_ v: Int, _ lo: Int, _ hi: Int) -> Int {
        min(max(v, lo), hi)
    }

    // MARK: - Capture geometry

    /// The hole rect expressed in the coordinates ScreenCaptureKit wants:
    /// display-local points with a top-left origin.
    private func captureRectInfo() -> (displayID: CGDirectDisplayID, rect: CGRect)? {
        guard let window, let screen = window.screen,
              let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }
        let displayID = CGDirectDisplayID(truncating: num)
        let holeInWindow = frameView.convert(frameView.holeRect, to: nil)
        let holeNS = window.convertToScreen(holeInWindow)
        let primaryHeight = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? NSScreen.screens.first?.frame.height ?? 0
        let globalCG = CGRect(x: holeNS.minX,
                              y: primaryHeight - holeNS.maxY,
                              width: holeNS.width,
                              height: holeNS.height)
        let displayBounds = CGDisplayBounds(displayID)
        let local = CGRect(x: (globalCG.minX - displayBounds.minX).rounded(),
                           y: (globalCG.minY - displayBounds.minY).rounded(),
                           width: holeNS.width.rounded(),
                           height: holeNS.height.rounded())
        return (displayID, local)
    }

    // MARK: - Recording

    @objc private func toggleRecord() {
        if isRecording {
            stopRecording()
        } else {
            beginRecordFlow()
        }
    }

    private func beginRecordFlow() {
        guard let window else { return }
        if !CGPreflightScreenCaptureAccess() {
            CGRequestScreenCaptureAccess()
            let alert = NSAlert()
            alert.messageText = "Screen Recording permission needed"
            alert.informativeText = "Grant ArcCap access in System Settings → Privacy & Security → Screen Recording, then relaunch the app."
            alert.addButton(withTitle: "Open System Settings")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn,
               let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                NSWorkspace.shared.open(url)
            }
            return
        }

        let panel = NSSavePanel()
        panel.allowedContentTypes = [.gif]
        panel.canCreateDirectories = true
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        panel.nameFieldStringValue = "capture-\(stamp.string(from: Date())).gif"
        guard panel.runModal() == .OK, let url = panel.url else { return }

        window.makeKeyAndOrderFront(nil)
        guard let info = captureRectInfo() else { return }
        applyFPSField()
        let fps = clampInt(fpsField.integerValue, 1, 60)

        let rec = Recorder(config: Recorder.Config(
            displayID: info.displayID,
            sourceRect: info.rect,
            fps: fps,
            showsCursor: cursorCheckbox.state == .on,
            highlightClicks: clicksCheckbox.state == .on,
            excludeWindowID: CGWindowID(window.windowNumber),
            outputURL: url
        ))
        rec.onProgress = { [weak self] frames in
            self?.framesWritten = frames
        }
        rec.onStreamError = { [weak self] error in
            self?.handleStreamError(error)
        }
        recordingURL = url
        recordingDisplayID = info.displayID
        framesWritten = 0

        Task { @MainActor in
            do {
                try await rec.start()
                self.recorder = rec
                self.recordingDidStart()
            } catch {
                self.recordingURL = nil
                self.showError("Could not start recording", error)
            }
        }
    }

    private func recordingDidStart() {
        guard let window else { return }
        recordStart = Date()
        pausedAccum = 0
        pauseStart = nil
        frameView.isRecording = true
        recordButton.title = "Stop"
        pauseButton.isEnabled = true
        pauseButton.title = "Pause"
        for control in [widthField, heightField, fpsField, cursorCheckbox, clicksCheckbox] {
            control.isEnabled = false
        }
        window.styleMask.remove(.resizable)
        titleTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.refreshTitle()
        }
        refreshTitle()
    }

    private func stopRecording() {
        guard let rec = recorder else { return }
        recorder = nil
        titleTimer?.invalidate()
        titleTimer = nil
        recordButton.isEnabled = false
        Task { @MainActor in
            let frames = await rec.stop()
            self.recordingDidEnd(frames: frames)
        }
    }

    private func recordingDidEnd(frames: Int) {
        frameView.isRecording = false
        recordButton.isEnabled = true
        recordButton.title = "Record…"
        pauseButton.isEnabled = false
        pauseButton.title = "Pause"
        for control in [widthField, heightField, fpsField, cursorCheckbox, clicksCheckbox] {
            control.isEnabled = true
        }
        window?.styleMask.insert(.resizable)
        pauseStart = nil
        recordStart = nil
        if let url = recordingURL, frames > 0 {
            window?.title = "Saved \(url.lastPathComponent) (\(frames) frames)"
        } else {
            window?.title = "ArcCap — nothing captured"
        }
        recordingURL = nil
    }

    private func handleStreamError(_ error: Error) {
        guard isRecording else { return }
        stopRecording()
        showError("Recording stopped unexpectedly", error)
    }

    @objc private func togglePause() {
        guard let rec = recorder else { return }
        if let start = pauseStart {
            pausedAccum += Date().timeIntervalSince(start)
            pauseStart = nil
            rec.setPaused(false)
            pauseButton.title = "Pause"
        } else {
            pauseStart = Date()
            rec.setPaused(true)
            pauseButton.title = "Resume"
        }
        refreshTitle()
    }

    private func refreshTitle() {
        guard let start = recordStart else { return }
        var elapsed = Date().timeIntervalSince(start) - pausedAccum
        if let p = pauseStart {
            elapsed -= Date().timeIntervalSince(p)
        }
        elapsed = max(0, elapsed)
        let m = Int(elapsed) / 60
        let s = Int(elapsed) % 60
        let state = isPaused ? "⏸ Paused" : "● REC"
        window?.title = String(format: "%@  %d:%02d — %d frames", state, m, s, framesWritten)
    }

    private func showError(_ message: String, _ error: Error) {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = error.localizedDescription
        alert.runModal()
    }

    // MARK: - NSWindowDelegate

    func windowDidResize(_ notification: Notification) {
        updateSizeFields()
    }

    func windowDidMove(_ notification: Notification) {
        guard isRecording else { return }
        moveDebounce?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let rec = self.recorder,
                  let info = self.captureRectInfo(),
                  info.displayID == self.recordingDisplayID else { return }
            rec.updateSourceRect(info.rect)
        }
        moveDebounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
    }

    func windowWillClose(_ notification: Notification) {
        if isRecording {
            stopRecording()
        }
    }
}
