import CoreAudio
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

enum DisplayCaptureError: LocalizedError {
    case displayNotFound

    var errorDescription: String? {
        "The virtual display never showed up in ScreenCaptureKit. Check Screen Recording permission."
    }
}

/// Captures one display with ScreenCaptureKit and hands each new frame (32BGRA,
/// IOSurface-backed, Rec.709) to a handler. For interlaced modes it runs at the
/// field rate so DLOutput can weave fields from consecutive captures. Frames only arrive when the screen
/// changes; DLOutput repeats the last one to keep the SDI clock fed.
final class DisplayCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "DeckLinkDisplay.capture", qos: .userInteractive)
    private var handler: ((CVPixelBuffer) -> Void)?
    private var displayID: CGDirectDisplayID = 0
    private var cleanup = OutputCleanup()
    private var filterSignature = ""

    /// Called (on the capture queue) if macOS stops the stream on its own.
    var onUnexpectedStop: ((Error) -> Void)?

    func start(displayID: CGDirectDisplayID,
               width: Int,
               height: Int,
               frameDuration: CMTime,
               showsCursor: Bool,
               tenBit: Bool = false,
               cleanup: OutputCleanup = OutputCleanup(),
               handler: @escaping (CVPixelBuffer) -> Void) async throws {
        self.handler = handler
        self.displayID = displayID
        self.cleanup = cleanup

        let (display, content) = try await Self.waitForDisplay(displayID)
        let built = CleanupFilter.make(display: display, content: content, cleanup: cleanup)
        let filter = built.filter
        filterSignature = built.signature

        let config = SCStreamConfiguration()
        // Output raster. For SD this differs from the (square-pixel) display, and
        // ScreenCaptureKit stretches horizontally to the 720-wide signal.
        config.width = width
        config.height = height
        config.preservesAspectRatio = false
        config.minimumFrameInterval = frameDuration
        // 10-bit: ask for ARGB2101010 so nothing is rounded to 8 bits before the GPU
        // converts to v210. Falls back to BGRA below if the stream won't start that way.
        config.pixelFormat = tenBit ? kCVPixelFormatType_ARGB2101010LEPacked : kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.itur_709
        config.showsCursor = showsCursor
        config.queueDepth = 8          // DLOutput can hold a few buffers in flight
        config.backgroundColor = .black

        do {
            let stream = SCStream(filter: filter, configuration: config, delegate: self)
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            try await stream.startCapture()
            self.stream = stream
            if cleanup.isActive { print("Capture: display \(displayID) cleanup on (\(built.summary))") }
        } catch let error where tenBit {
            print("Capture: 10-bit capture failed (\(error.localizedDescription)); using 8-bit capture")
            config.pixelFormat = kCVPixelFormatType_32BGRA
            let stream = SCStream(filter: filter, configuration: config, delegate: self)
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            try await stream.startCapture()
            self.stream = stream
        }
    }

    func stop() async {
        guard let stream else { return }
        self.stream = nil
        try? await stream.stopCapture()
        handler = nil
    }

    /// Re-checks which system windows to leave out and updates the live stream if
    /// that changed. No restart: the output doesn't blink. A few ms of CPU when
    /// nothing changed (one window-list query), so it's cheap to call often.
    func applyCleanup(_ newCleanup: OutputCleanup) async {
        guard let stream else { return }
        guard newCleanup.isActive || cleanup.isActive else { return }   // nothing to hide, nothing hidden
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else { return }
            let built = CleanupFilter.make(display: display, content: content, cleanup: newCleanup)
            cleanup = newCleanup
            guard built.signature != filterSignature else { return }
            try await stream.updateContentFilter(built.filter)
            filterSignature = built.signature
            print("Capture: display \(displayID) cleanup updated (\(built.summary))")
        } catch {
            print("Capture: couldn't update cleanup for display \(displayID): \(error.localizedDescription)")
        }
    }

    /// A freshly created virtual display can take a moment to be listed.
    private static func waitForDisplay(_ id: CGDirectDisplayID) async throws -> (SCDisplay, SCShareableContent) {
        for _ in 0..<40 {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            if let display = content.displays.first(where: { $0.displayID == id }) {
                return (display, content)
            }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        throw DisplayCaptureError.displayNotFound
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: rawStatus),
              status == .complete,
              let pixelBuffer = sampleBuffer.imageBuffer
        else { return }

        handler?(pixelBuffer)
    }

    // MARK: SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onUnexpectedStop?(error)
    }
}

// MARK: - Audio

enum AudioCaptureError: LocalizedError {
    case appNotRunning(String)
    case displayNotFound

    var errorDescription: String? {
        switch self {
        case .appNotRunning(let name): return "\(name) isn't running"
        case .displayNotFound: return "Couldn't find the display to attach audio to"
        }
    }
}

/// Audio-only ScreenCaptureKit stream: either everything the Mac plays, or one app.
/// Kept separate from the video stream so a problem here never touches the picture.
/// Delivers 48 kHz stereo as interleaved Int32 (what the DeckLink expects).
final class AudioCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "DeckLinkDisplay.audio", qos: .userInteractive)
    private var handler: ((UnsafePointer<Int32>, Int) -> Void)?
    private var scratch: [Int32] = []
    private var warnedFormat = false

    var onUnexpectedStop: ((Error) -> Void)?

    func start(source: AudioSource,
               anchorDisplayID: CGDirectDisplayID,
               handler: @escaping (UnsafePointer<Int32>, Int) -> Void) async throws {
        self.handler = handler

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first(where: { $0.displayID == anchorDisplayID })
                ?? content.displays.first else {
            throw AudioCaptureError.displayNotFound
        }

        // A filter always names a display; for audio it only decides which apps are heard.
        let filter: SCContentFilter
        switch source {
        case .off:
            return
        case .system:
            filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        case .app(let bundleID, let name):
            guard let app = content.applications.first(where: { $0.bundleIdentifier == bundleID }) else {
                throw AudioCaptureError.appNotRunning(name)
            }
            filter = SCContentFilter(display: display, including: [app], exceptingWindows: [])
        }

        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2
        config.excludesCurrentProcessAudio = true
        // Video is required by the API but unused here: keep it tiny and slow.
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        config.queueDepth = 3

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)  // ignored; avoids "no output" log spam
        try await stream.startCapture()
        self.stream = stream
    }

    func stop() async {
        guard let stream else { return }
        self.stream = nil
        try? await stream.stopCapture()
        handler = nil
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, let handler, sampleBuffer.isValid,
              let format = sampleBuffer.formatDescription,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee
        else { return }

        let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        guard isFloat, asbd.mBitsPerChannel == 32 else {
            if !warnedFormat {
                warnedFormat = true
                print("AudioCapture: unexpected format (flags \(asbd.mFormatFlags), \(asbd.mBitsPerChannel) bit); expected 32-bit float")
            }
            return
        }

        let frames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frames > 0 else { return }

        // Get the samples as an AudioBufferList (one buffer per channel when non-interleaved).
        var listSize = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: &listSize, bufferListOut: nil, bufferListSize: 0,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil)
        guard listSize > 0 else { return }

        let listMemory = UnsafeMutableRawPointer.allocate(byteCount: listSize,
                                                          alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { listMemory.deallocate() }
        let list = listMemory.bindMemory(to: AudioBufferList.self, capacity: 1)

        var blockBuffer: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: nil, bufferListOut: list, bufferListSize: listSize,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer)
        guard status == noErr else { return }

        let buffers = UnsafeMutableAudioBufferListPointer(list)
        let channels = max(1, Int(asbd.mChannelsPerFrame))
        let nonInterleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0

        // Float [-1, 1] → Int32, interleaved L/R. Mono is copied to both sides.
        if scratch.count < frames * 2 { scratch = [Int32](repeating: 0, count: frames * 2) }
        for ch in 0..<2 {
            let src = min(ch, channels - 1)
            if nonInterleaved {
                guard src < buffers.count, let data = buffers[src].mData else { return }
                let samples = data.assumingMemoryBound(to: Float.self)
                for f in 0..<frames { scratch[f * 2 + ch] = Self.toInt32(samples[f]) }
            } else {
                guard let data = buffers.first?.mData else { return }
                let samples = data.assumingMemoryBound(to: Float.self)
                for f in 0..<frames { scratch[f * 2 + ch] = Self.toInt32(samples[f * channels + src]) }
            }
        }
        scratch.withUnsafeBufferPointer { handler($0.baseAddress!, frames) }
        _ = blockBuffer   // keeps the sample memory alive until we're done
    }

    private static func toInt32(_ sample: Float) -> Int32 {
        let clamped = max(-1.0, min(1.0, Double(sample)))
        return Int32(clamped * 2_147_483_647.0)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onUnexpectedStop?(error)
    }
}

// MARK: - Clean output

/// Builds the capture filter that leaves system UI out of a display's output.
///
/// System UI is recognised by window layer, which macOS fixes per kind of window:
/// the menu bar and its icons, open menus, the Dock, and the desktop (wallpaper and
/// desktop icons) each sit on their own layer. Notification banners are new windows
/// each time, so they're left out by app (Notification Center) instead, which also
/// covers banners that appear between checks.
enum CleanupFilter {
    static let notificationCenter = "com.apple.notificationcenterui"
    static let dock = "com.apple.dock"

    static func make(display: SCDisplay, content: SCShareableContent, cleanup: OutputCleanup)
        -> (filter: SCContentFilter, signature: String, summary: String) {
        guard cleanup.isActive else {
            return (SCContentFilter(display: display, excludingWindows: []), "none", "nothing hidden")
        }

        let menuLevel = Int(CGWindowLevelForKey(.mainMenuWindow))
        let statusLevel = Int(CGWindowLevelForKey(.statusWindow))
        let popUpLevel = Int(CGWindowLevelForKey(.popUpMenuWindow))
        let dockLevel = Int(CGWindowLevelForKey(.dockWindow))
        let desktopIconLevel = Int(CGWindowLevelForKey(.desktopIconWindow))

        let hidden = content.windows.filter { window in
            guard window.frame.intersects(display.frame) else { return false }
            let layer = window.windowLayer
            let owner = window.owningApplication?.bundleIdentifier ?? ""
            if cleanup.hideMenuBar, layer == menuLevel || layer == statusLevel || layer == popUpLevel { return true }
            if cleanup.hideDock, owner == dock, layer == dockLevel { return true }
            if cleanup.blackBackground, layer <= desktopIconLevel { return true }
            if cleanup.hideNotifications, owner == notificationCenter { return true }
            return false
        }

        var summary: [String] = []
        if cleanup.hideMenuBar { summary.append("menu bar") }
        if cleanup.hideDock { summary.append("Dock") }
        if cleanup.hideNotifications { summary.append("notifications") }
        if cleanup.blackBackground { summary.append("desktop") }
        let hiddenIDs = hidden.map { String($0.windowID) }.sorted().joined(separator: ",")

        if cleanup.hideNotifications {
            // Include every app except Notification Center, minus the hidden windows. A
            // banner that pops up later belongs to Notification Center, so it's never captured.
            // Apps launched later are added on the next check (app launches trigger one).
            let apps = content.applications.filter { $0.bundleIdentifier != notificationCenter }
            let appIDs = apps.map { String($0.processID) }.sorted().joined(separator: ",")
            return (SCContentFilter(display: display, including: apps, exceptingWindows: hidden),
                    "apps:\(appIDs)|windows:\(hiddenIDs)",
                    summary.joined(separator: ", ") + ", \(hidden.count) windows")
        }
        return (SCContentFilter(display: display, excludingWindows: hidden),
                "windows:\(hiddenIDs)",
                summary.joined(separator: ", ") + ", \(hidden.count) windows")
    }
}
