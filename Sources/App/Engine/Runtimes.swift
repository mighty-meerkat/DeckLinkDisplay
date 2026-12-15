import CoreGraphics
import CoreVideo
import Foundation

/// App-wide "hold" switch. While frozen, captured frames are dropped, so every
/// output keeps repeating its last good frame (like a switcher's freeze).
final class FreezeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var frozen = false

    var isFrozen: Bool {
        lock.lock(); defer { lock.unlock() }
        return frozen
    }

    func set(_ value: Bool) {
        lock.lock(); frozen = value; lock.unlock()
    }
}

/// Hands each captured frame to every output routed to a display.
/// Called from ScreenCaptureKit's queue; outputs are added/removed on main.
final class FrameFanout: @unchecked Sendable {
    static let freeze = FreezeGate()

    private let lock = NSLock()
    private var outputs: [ObjectIdentifier: DLOutput] = [:]

    var isEmpty: Bool {
        lock.lock(); defer { lock.unlock() }
        return outputs.isEmpty
    }

    func add(_ output: DLOutput) {
        lock.lock(); outputs[ObjectIdentifier(output)] = output; lock.unlock()
    }

    func remove(_ output: DLOutput) {
        lock.lock(); outputs[ObjectIdentifier(output)] = nil; lock.unlock()
    }

    func submit(_ pixelBuffer: CVPixelBuffer) {
        if Self.freeze.isFrozen { return }
        lock.lock()
        let targets = Array(outputs.values)
        lock.unlock()
        for output in targets { output.submit(pixelBuffer) }
    }

    /// Audio isn't affected by the freeze: holding the picture shouldn't cut the sound.
    func submitAudio(_ samples: UnsafePointer<Int32>, frameCount: Int) {
        lock.lock()
        let targets = Array(outputs.values)
        lock.unlock()
        for output in targets { output.submitAudio(samples, frameCount: UInt32(frameCount)) }
    }
}

/// A live virtual display, plus its capture when something is routed from it.
/// Capture only runs while at least one output is fed, so idle displays cost nothing.
@MainActor
final class DisplayRuntime {
    private(set) var config: DisplayConfig   // what the live display currently reflects
    let display: VirtualDisplay
    let fanout = FrameFanout()

    private var capture: DisplayCapture?
    private var captureShowsCursor: Bool?
    private var captureTenBit: Bool?
    private var audioCapture: AudioCapture?
    private(set) var runningAudio: AudioSource = .off

    var isCapturing: Bool { capture != nil }
    var onCaptureStopped: ((String) -> Void)?

    init(config: DisplayConfig) throws {
        self.config = config
        display = try VirtualDisplay(name: config.name,
                                     width: config.format.displayWidth,
                                     height: config.format.displayHeight,
                                     refreshRate: config.format.captureRate,
                                     productID: config.productID,
                                     serialNumber: config.serialNumber)
    }

    /// A rename needs a brand-new virtual display (macOS reads the name only at creation).
    /// Format changes are applied in place with `applyFormat`.
    func needsRebuild(for newConfig: DisplayConfig) -> Bool {
        newConfig.name != config.name
    }

    func applyFormat(_ format: FormatSpec) async throws {
        guard format != config.format else { return }
        await stopCapture()
        try display.setMode(width: format.displayWidth,
                            height: format.displayHeight,
                            refreshRate: format.captureRate)
        config.format = format
    }

    /// Settings that don't need a new virtual display.
    func updateSettings(from newConfig: DisplayConfig) {
        config.showsCursor = newConfig.showsCursor
        config.audio = newConfig.audio
        config.tenBit = newConfig.tenBit
        config.audioDelayMs = newConfig.audioDelayMs
        config.cleanup = newConfig.cleanup
    }

    var isCapturingAudio: Bool { audioCapture != nil }

    /// Starts (or switches) the audio stream for this display. `.off` stops it.
    func startAudio(_ source: AudioSource) async throws {
        if source == runningAudio, audioCapture != nil || source == .off { return }
        await stopAudio()
        guard source.isEnabled else { return }

        let audio = AudioCapture()
        audio.onUnexpectedStop = { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                self.audioCapture = nil
                self.runningAudio = .off
                self.onCaptureStopped?("Audio: \(error.localizedDescription)")
            }
        }
        let fanout = self.fanout
        try await audio.start(source: source, anchorDisplayID: display.displayID) { samples, frames in
            fanout.submitAudio(samples, frameCount: frames)
        }
        audioCapture = audio
        runningAudio = source
        print("Audio: '\(config.name)' ← \(source.title)")
    }

    func stopAudio() async {
        guard let audioCapture else { runningAudio = .off; return }
        self.audioCapture = nil
        runningAudio = .off
        await audioCapture.stop()
    }

    func startCapture(showsCursor: Bool, tenBit: Bool, cleanup: OutputCleanup) async throws {
        if let capture, captureShowsCursor == showsCursor, captureTenBit == tenBit {
            // Same stream; cleanup changes apply live, no restart.
            await capture.applyCleanup(cleanup)
            return
        }
        await stopCapture()

        let capture = DisplayCapture()
        capture.onUnexpectedStop = { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                self.capture = nil
                self.captureShowsCursor = nil
                self.captureTenBit = nil
                self.onCaptureStopped?(error.localizedDescription)
            }
        }
        let fanout = self.fanout
        display.checkMirroring()
        print("Capture: '\(config.name)' → display \(display.displayID), \(config.format.width)x\(config.format.height) @ \(config.format.captureRate) Hz")
        try await capture.start(displayID: display.displayID,
                                width: config.format.width,
                                height: config.format.height,
                                frameDuration: config.format.captureInterval,
                                showsCursor: showsCursor,
                                tenBit: tenBit,
                                cleanup: cleanup) { pixelBuffer in
            fanout.submit(pixelBuffer)
        }
        self.capture = capture
        captureShowsCursor = showsCursor
        captureTenBit = tenBit
    }

    /// Re-check which system windows to leave out (new menu-bar icons, launched apps…).
    func refreshCleanup(_ cleanup: OutputCleanup) async {
        guard let capture, cleanup.isActive else { return }
        await capture.applyCleanup(cleanup)
    }

    func stopCapture() async {
        guard let capture else { return }
        self.capture = nil
        captureShowsCursor = nil
        captureTenBit = nil
        await capture.stop()
    }
}

/// One connected DeckLink output and what it's currently playing.
@MainActor
final class OutputRuntime {
    let device: DLDevice
    let output: DLOutput

    private(set) weak var source: DisplayRuntime?
    private(set) var runningModeID: UInt32?
    private(set) var runningWithAudio = false
    private(set) var runningTenBit = false

    // Stall watchdog: the card schedules a frame every frame period while running,
    // so `scheduled` not moving means playback has stopped advancing.
    private var lastScheduled: UInt64 = 0
    private var lastProgress = Date()

    // Health watchdog: late+dropped frames seen over a sliding window.
    private var errorSamples: [(time: Date, count: UInt64)] = []
    private var lastHealthRestart = Date.distantPast
    private(set) var startedAt = Date()
    private(set) var runningModeName = ""

    init(device: DLDevice) throws {
        self.device = device
        output = try DLOutput(device: device)
    }

    /// The card's own version of a format (it knows whether it needs RGB or YUV), if supported.
    /// With `tenBit`, the card must also take 10-bit YUV in that mode.
    func cardMode(for format: FormatSpec, tenBit: Bool = false) -> DLDisplayMode? {
        guard let mode = output.supportedModes.first(where: { $0.modeID == format.modeID }) else { return nil }
        return (!tenBit || mode.supports10Bit) ? mode : nil
    }

    func isPlaying(_ display: DisplayRuntime, modeID: UInt32, audio: Bool, tenBit: Bool) -> Bool {
        source === display && runningModeID == modeID && runningWithAudio == audio
            && runningTenBit == tenBit && output.isRunning
    }

    func play(_ display: DisplayRuntime, mode: DLDisplayMode, audio: Bool, tenBit: Bool) throws {
        stop()
        try output.start(mode: mode, audio: audio, tenBit: tenBit)
        display.fanout.add(output)
        print("Route: \(device.name) ← '\(display.config.name)' (\(mode.name)\(tenBit ? ", 10-bit" : "")\(audio ? ", audio" : ""))")
        source = display
        runningModeID = mode.modeID
        runningModeName = mode.name
        runningWithAudio = audio
        runningTenBit = tenBit
        lastScheduled = 0
        lastProgress = Date()
        errorSamples = []
        startedAt = Date()
    }

    /// True if this output is running but hasn't scheduled a frame for `timeout` seconds.
    func isStalled(_ stats: DLOutputStats, timeout: TimeInterval = 2) -> Bool {
        guard output.isRunning else { return false }
        if stats.scheduled != lastScheduled {
            lastScheduled = stats.scheduled
            lastProgress = Date()
            return false
        }
        return Date().timeIntervalSince(lastProgress) > timeout
    }

    /// If late+dropped frames keep climbing (more than `threshold` in `window` seconds),
    /// returns a description for the log; the caller restarts the output. At most one
    /// restart per 30 seconds per output, so a persistent problem can't loop.
    func unhealthyReason(_ stats: DLOutputStats, threshold: UInt64 = 30, window: TimeInterval = 5) -> String? {
        guard output.isRunning else { errorSamples = []; return nil }
        let now = Date()
        let errors = stats.late + stats.dropped
        errorSamples.append((now, errors))
        errorSamples.removeAll { now.timeIntervalSince($0.time) > window }
        guard let oldest = errorSamples.first, errors >= oldest.count,
              errors - oldest.count > threshold,
              now.timeIntervalSince(lastHealthRestart) > 30
        else { return nil }

        lastHealthRestart = now
        errorSamples = []
        let repeats = stats.scheduled > 0 ? Double(stats.repeated) / Double(stats.scheduled) * 100 : 0
        var details = "\(errors - oldest.count) late/dropped in \(Int(window)) s; \(runningModeName)"
        details += runningTenBit ? ", 10-bit" : ", 8-bit"
        if runningTenBit {
            details += String(format: ", GPU avg %.1f ms / max %.1f ms", stats.convertAverageMs, stats.convertMaxMs)
        }
        details += String(format: ", %.0f%% repeated frames, path %@", repeats, stats.path)
        details += String(format: ", running %.0f s", now.timeIntervalSince(startedAt))
        return details
    }

    func stop() {
        source?.fanout.remove(output)
        source = nil
        runningModeID = nil
        runningWithAudio = false
        runningTenBit = false
        if output.isRunning { output.stop() }
    }
}

/// Tells us the moment macOS starts and finishes changing the display setup
/// (lid closed, monitor plugged in, resolution changed, arrangement changed).
/// The "begin" notice arrives before anything moves, which is what makes a clean freeze possible.
final class DisplayReconfigurationObserver {
    var onBegin: (() -> Void)?
    var onChange: (() -> Void)?

    init() {
        CGDisplayRegisterReconfigurationCallback(Self.callback, Unmanaged.passUnretained(self).toOpaque())
    }

    deinit {
        CGDisplayRemoveReconfigurationCallback(Self.callback, Unmanaged.passUnretained(self).toOpaque())
    }

    private static let callback: CGDisplayReconfigurationCallBack = { _, flags, userInfo in
        guard let userInfo else { return }
        let observer = Unmanaged<DisplayReconfigurationObserver>.fromOpaque(userInfo).takeUnretainedValue()
        let isBegin = flags.contains(.beginConfigurationFlag)
        DispatchQueue.main.async {
            if isBegin { observer.onBegin?() } else { observer.onChange?() }
        }
    }
}
