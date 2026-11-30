import Foundation

/// Where a display's embedded audio comes from.
enum AudioSource: Codable, Hashable {
    case off
    case system                                  // everything the Mac plays (except this app)
    case app(bundleID: String, name: String)     // one application, e.g. Keynote

    var isEnabled: Bool { self != .off }

    var title: String {
        switch self {
        case .off: return "None"
        case .system: return "All Mac audio"
        case .app(_, let name): return name
        }
    }

    /// Stable string for pickers.
    var tag: String {
        switch self {
        case .off: return "off"
        case .system: return "system"
        case .app(let bundleID, _): return "app:" + bundleID
        }
    }
}

/// Identification colors for displays: on the card, the router column and the overlay.
enum DisplayPalette {
    static let colors: [(name: String, hex: UInt32)] = [
        ("Blue", 0x3D8BFF), ("Orange", 0xFF9F1A), ("Green", 0x34C759), ("Purple", 0xAF52DE),
        ("Yellow", 0xFFD60A), ("Cyan", 0x32D2E6), ("Pink", 0xFF4F9A), ("Red", 0xFF453A),
    ]
    static func name(_ index: Int) -> String { colors[((index % colors.count) + colors.count) % colors.count].name }
}

/// What to leave out of a display's output. The Mac still shows all of it.
struct OutputCleanup: Codable, Hashable {
    var hideMenuBar = false        // menu bar, its icons, and menus opened from it
    var hideDock = false
    var hideNotifications = false  // banners, alerts and desktop widgets (Notification Center)
    var blackBackground = false    // wallpaper and desktop icons → pure black

    var isActive: Bool { hideMenuBar || hideDock || hideNotifications || blackBackground }
}

/// One virtual display the user has set up.
struct DisplayConfig: Codable, Identifiable, Hashable {
    var id: UUID
    var name: String
    var format: FormatSpec
    var showsCursor: Bool
    var audio: AudioSource = .off
    /// Convert to 10-bit YUV on the GPU (cleaner gradients). Off by default.
    var tenBit: Bool = false
    /// Extra audio delay (ms) for lining sound up with picture.
    var audioDelayMs: Int = 0
    /// System UI to keep off the output.
    var cleanup = OutputCleanup()
    /// Index into DisplayPalette (-1 = not assigned yet; the router assigns one).
    var colorIndex: Int = -1

    init(id: UUID, name: String, format: FormatSpec, showsCursor: Bool,
         audio: AudioSource = .off, tenBit: Bool = false, audioDelayMs: Int = 0) {
        self.id = id
        self.name = name
        self.format = format
        self.showsCursor = showsCursor
        self.audio = audio
        self.tenBit = tenBit
        self.audioDelayMs = audioDelayMs
    }

    // Saves from before audio existed have no "audio" key; read them as audio off.
    private enum CodingKeys: String, CodingKey { case id, name, format, showsCursor, audio, tenBit, audioDelayMs, cleanup, colorIndex }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        format = try c.decode(FormatSpec.self, forKey: .format)
        showsCursor = try c.decodeIfPresent(Bool.self, forKey: .showsCursor) ?? true
        audio = (try? c.decodeIfPresent(AudioSource.self, forKey: .audio)) ?? AudioSource.off
        tenBit = (try? c.decodeIfPresent(Bool.self, forKey: .tenBit)) ?? false
        audioDelayMs = (try? c.decodeIfPresent(Int.self, forKey: .audioDelayMs)) ?? 0
        cleanup = (try? c.decodeIfPresent(OutputCleanup.self, forKey: .cleanup)) ?? OutputCleanup()
        colorIndex = (try? c.decodeIfPresent(Int.self, forKey: .colorIndex)) ?? -1
    }

    /// Stable IDs handed to macOS so it remembers this display's arrangement,
    /// and which windows were on it, across launches and format changes.
    var productID: UInt32 {
        let b = id.uuid
        return UInt32(b.0) << 24 | UInt32(b.1) << 16 | UInt32(b.2) << 8 | UInt32(b.3)
    }
    var serialNumber: UInt32 {
        let b = id.uuid
        return UInt32(b.4) << 24 | UInt32(b.5) << 16 | UInt32(b.6) << 8 | UInt32(b.7)
    }
}

/// Everything that's saved between launches.
struct RouterState: Codable {
    var displays: [DisplayConfig] = []
    /// Destination → source: DeckLink output (persistent device ID) → display.
    /// Kept while a device is unplugged so the route comes back when it returns.
    var routes: [UInt64: UUID] = [:]
    /// Last-seen names of outputs, so offline ones can still be shown.
    var knownOutputs: [UInt64: String] = [:]
}

enum RouterStore {
    private static let key = "routerState.v1"

    static func load() -> RouterState {
        guard let data = UserDefaults.standard.data(forKey: key),
              let state = try? JSONDecoder().decode(RouterState.self, from: data)
        else { return RouterState() }
        return state
    }

    static func save(_ state: RouterState) {
        if let data = try? JSONEncoder().encode(state) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

/// What to do when the MacBook lid is closed and no real screen is left.
/// (macOS sees the virtual displays as external monitors and goes into clamshell mode.)
enum LidClosedBehavior: String, CaseIterable, Identifiable {
    case cleanOutputs
    case pauseAndSleep
    case clamshell

    var id: String { rawValue }

    var title: String {
        switch self {
        case .cleanOutputs: return "Keep outputs running, clean"
        case .pauseAndSleep: return "Pause outputs and let the Mac sleep"
        case .clamshell: return "Standard clamshell mode"
        }
    }

    var detail: String {
        switch self {
        case .cleanOutputs:
            return "Adds a hidden control display and makes it the main one, so the menu bar, Dock and desktop never land on an output."
        case .pauseAndSleep:
            return "Stops every output and removes the virtual displays so the Mac can sleep. Everything comes back when the lid opens."
        case .clamshell:
            return "Leaves it to macOS: one output becomes the main display, with the menu bar on it."
        }
    }
}
