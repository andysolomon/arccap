import AppKit

/// Watches global mouse buttons so the recorder can draw LICEcap-style click
/// highlights into captured frames. NSEvent monitors need no special permission
/// for mouse events (unlike keyboard monitoring, which requires Accessibility).
final class ClickTracker {
    struct Ring {
        var location: CGPoint // global CG coords (top-left origin)
        var radius: Double
        var thickness: Double
        var alpha: Double
    }

    /// How long the expanding ripple lasts after a mousedown.
    static let rippleDuration: TimeInterval = 0.5
    private static let maxRipples = 16

    private var monitors: [Any] = []
    private let lock = NSLock()
    private var ripples: [(point: CGPoint, start: TimeInterval)] = []
    private var held = false

    /// Install the monitors. Must be called on the main thread.
    func start() {
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown,
                                           .leftMouseUp, .rightMouseUp, .otherMouseUp]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] event in
            self?.handle(event)
        }) {
            monitors.append(global)
        }
        // Global monitors skip events delivered to our own app, so mirror them locally.
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            self?.handle(event)
            return event
        }) {
            monitors.append(local)
        }
    }

    /// Remove the monitors. Must be called on the main thread.
    func stop() {
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        monitors.removeAll()
        lock.lock()
        ripples.removeAll()
        held = false
        lock.unlock()
    }

    private func handle(_ event: NSEvent) {
        let isDown: Bool
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: isDown = true
        default: isDown = false
        }
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        if isDown {
            ripples.append((Self.globalCGPoint(NSEvent.mouseLocation), now))
            if ripples.count > Self.maxRipples {
                ripples.removeFirst(ripples.count - Self.maxRipples)
            }
            held = true
        } else {
            held = false
        }
        lock.unlock()
    }

    /// Rings to composite into the frame being captured at `now`.
    /// Safe to call from the capture queue.
    func rings(now: TimeInterval) -> [Ring] {
        lock.lock()
        ripples.removeAll { now - $0.start > Self.rippleDuration }
        let active = ripples
        let isHeld = held
        lock.unlock()

        var rings: [Ring] = []
        rings.reserveCapacity(active.count + 1)
        for ripple in active {
            let t = max(0, min(1, (now - ripple.start) / Self.rippleDuration))
            let eased = 1 - (1 - t) * (1 - t) // ease-out
            rings.append(Ring(location: ripple.point,
                              radius: 10 + eased * 20,
                              thickness: 3,
                              alpha: 0.9 * (1 - eased)))
        }
        if isHeld, let pointer = currentPointer() {
            // Steady ring under the cursor so drags stay highlighted.
            rings.append(Ring(location: pointer, radius: 16, thickness: 3, alpha: 0.85))
        }
        return rings
    }

    /// Current cursor position in global CG coords. CGEvent is safe off the main thread.
    private func currentPointer() -> CGPoint? {
        CGEvent(source: nil)?.location
    }

    /// NSEvent.mouseLocation uses the primary display's bottom-left origin;
    /// convert to the top-left origin CG space the capture rects live in.
    private static func globalCGPoint(_ nsPoint: NSPoint) -> CGPoint {
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        return CGPoint(x: nsPoint.x, y: primaryHeight - nsPoint.y)
    }
}
