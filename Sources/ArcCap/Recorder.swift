import Foundation
import AVFoundation
import ScreenCaptureKit

enum RecorderError: LocalizedError {
    case displayNotFound
    var errorDescription: String? {
        switch self {
        case .displayNotFound: return "Could not find the display to capture."
        }
    }
}

/// Captures a region of a display with ScreenCaptureKit and feeds frames to the GIF encoder.
final class Recorder: NSObject, SCStreamOutput, SCStreamDelegate {
    struct Config {
        var displayID: CGDirectDisplayID
        var sourceRect: CGRect // display-local coordinates, points, top-left origin
        var fps: Int
        var showsCursor: Bool
        var excludeWindowID: CGWindowID
        var outputURL: URL
    }

    private let config: Config
    private let encoder: GIFEncoder
    private var stream: SCStream?
    private var streamConfig: SCStreamConfiguration?
    private let sampleQueue = DispatchQueue(label: "com.arccap.samples", qos: .userInitiated)

    // Accessed only on sampleQueue.
    private var pausedFlag = false
    private var pauseGapPending = false
    private var timeOffset: Double = 0
    private var lastAcceptedTS: Double?

    /// Called on the main queue with the number of frames written so far.
    var onProgress: ((Int) -> Void)?
    /// Called on the main queue if the stream dies underneath us.
    var onStreamError: ((Error) -> Void)?

    init(config: Config) {
        self.config = config
        self.encoder = GIFEncoder(url: config.outputURL,
                                  defaultFrameDelay: 1.0 / Double(max(1, config.fps)))
        super.init()
    }

    func start() async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == config.displayID }) else {
            throw RecorderError.displayNotFound
        }
        let excluded = content.windows.filter { $0.windowID == config.excludeWindowID }
        let filter = SCContentFilter(display: display, excludingWindows: excluded)

        let cfg = SCStreamConfiguration()
        cfg.sourceRect = config.sourceRect
        cfg.width = Int(config.sourceRect.width.rounded())
        cfg.height = Int(config.sourceRect.height.rounded())
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, config.fps)))
        cfg.showsCursor = config.showsCursor
        cfg.queueDepth = 6
        streamConfig = cfg

        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        try await s.startCapture()
        stream = s
    }

    func setPaused(_ paused: Bool) {
        sampleQueue.async {
            if self.pausedFlag && !paused {
                self.pauseGapPending = true
            }
            self.pausedFlag = paused
        }
    }

    /// Follow the window while recording (LICEcap lets you pan mid-capture).
    /// Only honored while staying on the same display.
    func updateSourceRect(_ rect: CGRect) {
        guard let stream, let cfg = streamConfig else { return }
        cfg.sourceRect = rect
        Task {
            try? await stream.updateConfiguration(cfg)
        }
    }

    /// Stops the capture, finalizes the GIF, returns frames written.
    func stop() async -> Int {
        if let s = stream {
            try? await s.stopCapture()
            stream = nil
        }
        return await withCheckedContinuation { cont in
            sampleQueue.async {
                let frames = (try? self.encoder.finish()) ?? self.encoder.framesWritten
                cont.resume(returning: frames)
            }
        }
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let statusRaw = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: statusRaw) == .complete,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        if pausedFlag { return }

        var ts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        guard ts.isFinite else { return }
        if pauseGapPending, let last = lastAcceptedTS {
            // Collapse the paused gap down to one nominal frame interval.
            timeOffset += (ts - last) - 1.0 / Double(max(1, config.fps))
            pauseGapPending = false
        }
        lastAcceptedTS = ts
        ts -= timeOffset

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        let bpr = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard w > 0, h > 0 else { return }

        var pixels = [UInt32](repeating: 0, count: w * h)
        pixels.withUnsafeMutableBufferPointer { dst in
            for row in 0..<h {
                memcpy(dst.baseAddress! + row * w, base + row * bpr, w * 4)
            }
            // BGRA little-endian reads as 0xAARRGGBB; mask alpha so frame
            // comparison and quantization see clean 0x00RRGGBB values.
            for i in 0..<dst.count { dst[i] &= 0x00FF_FFFF }
        }

        do {
            try encoder.addFrame(pixels, width: w, height: h, at: ts)
        } catch {
            return
        }
        if let onProgress {
            let frames = encoder.framesWritten
            DispatchQueue.main.async { onProgress(frames) }
        }
    }

    // MARK: - SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        self.stream = nil
        if let onStreamError {
            DispatchQueue.main.async { onStreamError(error) }
        }
    }
}
