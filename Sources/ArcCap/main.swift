import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var controller: MainWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        buildMenu()
        let controller = MainWindowController()
        self.controller = controller
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    private func buildMenu() {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appItem.submenu = appMenu
        appMenu.addItem(withTitle: "About ArcCap",
                        action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
                        keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide ArcCap", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Quit ArcCap", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: "Edit")
        editItem.submenu = editMenu
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        NSApp.mainMenu = mainMenu
    }
}

// Hidden encoder self-test: `ArcCap --selftest /path/out.gif` writes a
// synthetic animation through GIFEncoder and exits (no screen capture needed).
if let idx = CommandLine.arguments.firstIndex(of: "--selftest"),
   CommandLine.arguments.count > idx + 1 {
    let path = CommandLine.arguments[idx + 1]
    let enc = GIFEncoder(url: URL(fileURLWithPath: path), defaultFrameDelay: 0.1)
    let w = 160, h = 120
    var t = 0.0
    do {
        for i in 0..<40 {
            var px = [UInt32](repeating: 0, count: w * h)
            for y in 0..<h {
                for x in 0..<w {
                    let r = UInt32((x * 255) / w)
                    let g = UInt32((y * 255) / h)
                    px[y * w + x] = (r << 16) | (g << 8) | 0x50
                }
            }
            // A square that moves every frame except a hold from frame 10-14
            // (exercises dedup + delay accumulation).
            let step = i >= 10 && i < 15 ? 10 : i
            let sx = (step * 4) % (w - 24)
            let sy = 20 + (step * 2) % (h - 44)
            for y in sy..<(sy + 24) {
                for x in sx..<(sx + 24) {
                    px[y * w + x] = 0x00FF_4020
                }
            }
            // Exercise the click-highlight rasterizer: a ripple over frames 5-9
            // (expanding + fading) and a steady held ring on every frame.
            if i >= 5 && i < 10 {
                let prog = Double(i - 5) / 5.0
                let eased = 1 - (1 - prog) * (1 - prog)
                ClickOverlay.drawHighlight(into: &px, width: w, height: h,
                                           center: CGPoint(x: 120, y: 40),
                                           radius: 10 + eased * 20, thickness: 3,
                                           alpha: 0.9 * (1 - eased))
            }
            ClickOverlay.drawHighlight(into: &px, width: w, height: h,
                                       center: CGPoint(x: 40, y: 90),
                                       radius: 16, thickness: 3, alpha: 0.85)

            try enc.addFrame(px, width: w, height: h, at: t)
            t += 0.1
        }
        let frames = try enc.finish()
        print("selftest: wrote \(frames) frames to \(path)")
        exit(0)
    } catch {
        print("selftest failed: \(error)")
        exit(1)
    }
}

// Hidden headless test: `ArcCap --autorecord /path/out.gif <seconds> [x y w h]`
// records a rect of the main display (CG top-left coords, default 300,300 360x240)
// and writes "ok <frames>" / an error to /path/out.gif.status. Exercises the real
// ScreenCaptureKit + encoder pipeline without the UI.
if let idx = CommandLine.arguments.firstIndex(of: "--autorecord"),
   CommandLine.arguments.count > idx + 2 {
    let args = CommandLine.arguments
    let path = args[idx + 1]
    let seconds = Double(args[idx + 2]) ?? 5
    var rect = CGRect(x: 300, y: 300, width: 360, height: 240)
    if args.count > idx + 6,
       let x = Double(args[idx + 3]), let y = Double(args[idx + 4]),
       let w = Double(args[idx + 5]), let h = Double(args[idx + 6]) {
        rect = CGRect(x: x, y: y, width: w, height: h)
    }
    let statusPath = path + ".status"
    func writeStatus(_ s: String) {
        try? s.write(toFile: statusPath, atomically: true, encoding: .utf8)
    }
    // Don't gate on CGPreflightScreenCaptureAccess here — it can lag reality on
    // recent macOS. Attempt the capture and report the real SCK error if any.
    let preflight = CGPreflightScreenCaptureAccess()
    let rec = Recorder(config: Recorder.Config(
        displayID: CGMainDisplayID(),
        sourceRect: rect,
        fps: 15,
        showsCursor: true,
        highlightClicks: true,
        excludeWindowID: 0,
        outputURL: URL(fileURLWithPath: path)
    ))
    // With --simclicks, synthesize clicks at known points inside the capture
    // rect so the click-highlight path can be verified headlessly. The cursor
    // is warped (no permission needed) and the event is posted into our own
    // queue, where ClickTracker's local monitor picks it up.
    let simClicks = args.contains("--simclicks")
    func simulateClick(atGlobalCG point: CGPoint) {
        CGWarpMouseCursorPosition(point)
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        let nsLocation = NSPoint(x: point.x, y: primaryHeight - point.y)
        func post(_ type: NSEvent.EventType) {
            guard let event = NSEvent.mouseEvent(
                with: type, location: nsLocation, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0
            ) else { return }
            NSApp.postEvent(event, atStart: false)
        }
        // Let the warp land before the press so mouseLocation reports the new spot.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            post(.leftMouseDown)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { post(.leftMouseUp) }
        }
    }

    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    DispatchQueue.main.async {
        Task { @MainActor in
            do {
                try await rec.start()
                if simClicks {
                    let a = CGPoint(x: rect.midX, y: rect.midY)
                    let b = CGPoint(x: rect.minX + rect.width * 0.25,
                                    y: rect.minY + rect.height * 0.75)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { simulateClick(atGlobalCG: a) }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { simulateClick(atGlobalCG: b) }
                }
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                let frames = await rec.stop()
                writeStatus("ok \(frames) preflight=\(preflight)")
            } catch {
                writeStatus("error preflight=\(preflight) \(error)")
            }
            exit(0)
        }
    }
    app.run()
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
