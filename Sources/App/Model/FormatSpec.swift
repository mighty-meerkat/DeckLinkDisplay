import CoreMedia
import Foundation

/// A video format, independent of any particular DeckLink. Saved with each
/// display so the display can exist (and keep its size) even when no card is
/// connected. `modeID` is Blackmagic's BMDDisplayMode FourCC, which is the same
/// on every device, so it's how we match a format to what a card supports.
struct FormatSpec: Codable, Hashable {
    var modeID: UInt32
    var name: String
    var width: Int            // signal raster
    var height: Int
    var displayWidth: Int     // virtual display size (differs for SD)
    var displayHeight: Int
    var frameDuration: Int64
    var timeScale: Int64
    var interlaced: Bool

    var framesPerSecond: Double {
        frameDuration > 0 ? Double(timeScale) / Double(frameDuration) : 0
    }

    /// Field rate for interlaced formats, frame rate otherwise.
    var captureRate: Double { interlaced ? framesPerSecond * 2 : framesPerSecond }

    var captureInterval: CMTime {
        CMTime(value: frameDuration, timescale: CMTimeScale(interlaced ? timeScale * 2 : timeScale))
    }

    var family: String { formatFamily(width: width, height: height) }

    /// 'Hp59' — the default for new displays when no card is connected yet.
    static let hd1080p5994 = FormatSpec(modeID: 0x4870_3539, name: "1080p59.94",
                                        width: 1920, height: 1080,
                                        displayWidth: 1920, displayHeight: 1080,
                                        frameDuration: 1001, timeScale: 60000,
                                        interlaced: false)
}

extension FormatSpec {
    init(_ mode: DLDisplayMode) {
        self.init(modeID: mode.modeID, name: mode.name,
                  width: mode.width, height: mode.height,
                  displayWidth: mode.displayWidth, displayHeight: mode.displayHeight,
                  frameDuration: mode.frameDuration, timeScale: mode.timeScale,
                  interlaced: mode.interlaced)
    }
}

/// Menu section a format belongs to.
func formatFamily(width: Int, height: Int) -> String {
    switch (width, height) {
    case (720, 486), (720, 480): return "SD (NTSC)"
    case (720, 576): return "SD (PAL)"
    case (1280, 720): return "HD 720"
    case (1920, 1080): return "HD 1080"
    case (2048, 1080): return "2K DCI"
    case (3840, 2160): return "Ultra HD"
    case (4096, 2160): return "4K DCI"
    case (7680, 4320): return "8K"
    case (8192, 4320): return "8K DCI"
    default: return "\(width)×\(height)"
    }
}

struct FormatGroup: Identifiable {
    let name: String
    let formats: [FormatSpec]
    var id: String { name }

    /// Groups formats by family, keeping the order they first appear in.
    static func group(_ formats: [FormatSpec]) -> [FormatGroup] {
        var order: [String] = []
        var buckets: [String: [FormatSpec]] = [:]
        for format in formats {
            if buckets[format.family] == nil { order.append(format.family) }
            buckets[format.family, default: []].append(format)
        }
        return order.map { FormatGroup(name: $0, formats: buckets[$0] ?? []) }
    }
}
