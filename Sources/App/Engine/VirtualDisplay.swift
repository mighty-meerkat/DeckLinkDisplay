import CoreGraphics
import Foundation

enum VirtualDisplayError: LocalizedError {
    case creationFailed
    case settingsRejected

    var errorDescription: String? {
        switch self {
        case .creationFailed: return "macOS refused to create the virtual display."
        case .settingsRejected: return "macOS rejected the virtual display mode."
        }
    }
}

/// A display that macOS treats as a real monitor (System Settings → Displays,
/// arrangement, mirroring, window dragging). It exists for exactly as long as
/// this object does.
///
/// Identity: macOS identifies a display by vendor + product + serial. Two displays
/// with the same identity online at once confuse WindowServer (one display's picture
/// ends up on the other). So a display's format is changed in place with
/// `setMode`, and a display is only re-created after the old one is fully gone.
final class VirtualDisplay {
    static let vendorID: UInt32 = 0xD1C0

    private let display: CGVirtualDisplay
    let displayID: CGDirectDisplayID
    let productID: UInt32
    let serialNumber: UInt32
    let name: String
    private(set) var width: Int
    private(set) var height: Int
    /// The rate macOS actually accepted (may differ from the requested one, e.g. 24 for 23.976).
    private(set) var refreshRate: Double

    // Largest mode we allow switching to in place (8K DCI).
    private static let maxWidth = 8192
    private static let maxHeight = 4320

    init(name: String, width: Int, height: Int, refreshRate: Double,
         productID: UInt32, serialNumber: UInt32) throws {
        let descriptor = CGVirtualDisplayDescriptor()
        descriptor.queue = .main
        descriptor.name = name
        descriptor.maxPixelsWide = UInt32(max(width, Self.maxWidth))
        descriptor.maxPixelsHigh = UInt32(max(height, Self.maxHeight))

        // Physical size only affects what macOS thinks the DPI is. Pretend ~96 dpi
        // at 1080p so the UI isn't scaled oddly.
        let mmPerPixel = 25.4 / 96.0
        descriptor.sizeInMillimeters = CGSize(width: 1920 * mmPerPixel, height: 1080 * mmPerPixel)

        // Stable per display (from its saved UUID), so macOS remembers arrangement across launches.
        descriptor.vendorID = Self.vendorID
        descriptor.productID = productID
        descriptor.serialNum = serialNumber
        descriptor.terminationHandler = { _, _ in }

        guard let display = CGVirtualDisplay(descriptor: descriptor) else {
            throw VirtualDisplayError.creationFailed
        }
        guard let appliedRate = Self.apply(to: display, width: width, height: height, refreshRate: refreshRate) else {
            throw VirtualDisplayError.settingsRejected
        }
        guard display.displayID != 0 else {
            throw VirtualDisplayError.creationFailed
        }

        self.display = display
        self.displayID = display.displayID
        self.productID = productID
        self.serialNumber = serialNumber
        self.name = name
        self.width = width
        self.height = height
        self.refreshRate = appliedRate
        print("VirtualDisplay: created '\(name)' as display \(displayID), \(width)x\(height) @ \(appliedRate) Hz")
    }

    /// Changes resolution/refresh on the live display. Same display ID, same identity,
    /// so macOS keeps its arrangement and windows.
    func setMode(width: Int, height: Int, refreshRate: Double) throws {
        guard let rate = Self.apply(to: display, width: width, height: height, refreshRate: refreshRate) else {
            throw VirtualDisplayError.settingsRejected
        }
        self.width = width
        self.height = height
        self.refreshRate = rate
        print("VirtualDisplay: '\(name)' (display \(displayID)) now \(width)x\(height) @ \(rate) Hz")
    }

    /// The display's refresh rate is only nominal: the DeckLink card's clock drives the
    /// real output timing, and capture is paced to the exact format rate. So use whole
    /// numbers (59.94 → 60, 23.976 → 24). macOS rejects 23.976 outright, and at 59.94
    /// AppKit logs "Invalid new timing data … AppKit will assert", which we'd rather not risk.
    private static func apply(to display: CGVirtualDisplay, width: Int, height: Int, refreshRate: Double) -> Double? {
        var candidates: [Double] = []
        for rate in [refreshRate.rounded(), 60, 30] where !candidates.contains(rate) {
            candidates.append(rate)
        }
        for rate in candidates {
            let settings = CGVirtualDisplaySettings()
            settings.hiDPI = 0   // 1 pixel on the Mac = 1 pixel on the wire
            settings.modes = [CGVirtualDisplayMode(width: UInt(width),
                                                   height: UInt(height),
                                                   refreshRate: CGFloat(rate))]
            if display.applySettings(settings) { return rate }
            print("VirtualDisplay: \(width)x\(height) @ \(rate) Hz rejected")
        }
        return nil
    }

    /// Logs if macOS has put this display in a mirror set (it would show another display's picture).
    func checkMirroring() {
        let mirrored = CGDisplayMirrorsDisplay(displayID)
        if mirrored != kCGNullDirectDisplay {
            print("VirtualDisplay: '\(name)' (display \(displayID)) is MIRRORING display \(mirrored)")
        }
    }

    static func activeDisplays() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        return Array(ids.prefix(Int(count)))
    }

    /// Real screens: the built-in panel and physical monitors (anything that isn't one of ours).
    static func physicalDisplays() -> [CGDirectDisplayID] {
        activeDisplays().filter { CGDisplayVendorNumber($0) != vendorID }
    }

    /// Makes `id` the main display (menu bar, Dock, new windows) for this session by
    /// shifting every display so it lands at the origin. Relative arrangement is kept.
    static func makeMain(_ id: CGDirectDisplayID) {
        guard CGMainDisplayID() != id, activeDisplays().contains(id) else { return }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return }
        let anchor = CGDisplayBounds(id).origin
        for display in activeDisplays() {
            let origin = CGDisplayBounds(display).origin
            CGConfigureDisplayOrigin(config, display,
                                     Int32(origin.x - anchor.x),
                                     Int32(origin.y - anchor.y))
        }
        let result = CGCompleteDisplayConfiguration(config, .forSession)
        print("VirtualDisplay: make display \(id) main → \(result == .success ? "ok" : "failed (\(result.rawValue))")")
    }

    static func isOnline(_ id: CGDirectDisplayID) -> Bool {
        var count: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetOnlineDisplayList(count, &ids, &count)
        return ids.prefix(Int(count)).contains(id)
    }

    /// Waits (up to ~3 s) for a released display to actually leave macOS's display list.
    static func waitUntilOffline(_ id: CGDirectDisplayID) async {
        for _ in 0..<30 {
            if !isOnline(id) { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        print("VirtualDisplay: display \(id) still online after 3 s")
    }
}
