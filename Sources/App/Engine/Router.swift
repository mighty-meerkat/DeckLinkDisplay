import AppKit
import Combine
import CoreGraphics
import Foundation
import IOKit
import os

/// The whole app's state: saved displays and routes, live hardware, and a
/// reconcile loop that makes reality match the saved state whenever anything
/// changes (route clicked, device plugged in, display edited, app launched).
@MainActor
final class Router: ObservableObject {

    // MARK: Published state for the UI

    struct OutputRow: Identifiable, Hashable {
        let id: UInt64          // persistent device ID
        let name: String
        let connected: Bool
    }

    enum OutputPhase: Equatable {
        case idle
        case onAir
        case offline              // routed, device unplugged
        case incompatible         // card can't do the display's format
        case error(String)
    }

    struct OutputStatus {
        var phase: OutputPhase = .idle
        var stats: DLOutputStats?
        var reference: DLReferenceStatus?
    }

    struct DisplayStatus {
        var cgDisplayID: CGDirectDisplayID?
        var refreshRate: Double?
        var capturing = false
        var error: String?
        var audio: AudioSource = .off     // what's actually being captured
        var audioError: String?
    }

    @Published private(set) var state: RouterState
    @Published private(set) var devices: [DLDevice] = []
    @Published private(set) var driverInstalled = true
    @Published private(set) var driverTooOld = false
    @Published private(set) var installedDriverVersion: String?
    let requiredDriverVersion = DLDeviceManager.shared.requiredDriverVersion
    @Published private(set) var needsScreenRecordingPermission = false
    @Published private(set) var outputStatus: [UInt64: OutputStatus] = [:]
    @Published private(set) var displayStatus: [UUID: DisplayStatus] = [:]
    /// True between the Mac going to sleep and everything being rebuilt after wake.
    @Published private(set) var isSuspended = false
    /// Stop display sleep and the screen saver while anything is on air.
    @Published var keepAwakeWhileOnAir: Bool {
        didSet {
            UserDefaults.standard.set(keepAwakeWhileOnAir, forKey: "keepAwakeWhileOnAir")
            updateStayAwake()
        }
    }
    @Published private(set) var isKeepingAwake = false
    @Published var lidClosedBehavior: LidClosedBehavior {
        didSet {
            UserDefaults.standard.set(lidClosedBehavior.rawValue, forKey: "lidClosedBehavior")
            setNeedsReconcile()
        }
    }
    /// The lid is shut and no external monitor is attached (MacBooks only; always
    /// false on a Mac mini, Studio or iMac).
    @Published private(set) var noPhysicalScreens = false

    /// Whether this Mac has a lid at all. Read once from the hardware: macOS only
    /// reports a clamshell state on laptops.
    let hasLid = Router.readClamshellState() != nil

    /// The laptop lid's hardware state: true = closed, false = open, nil = no lid (desktop Mac).
    static func readClamshellState() -> Bool? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let value = IORegistryEntryCreateCFProperty(service, "AppleClamshellState" as CFString,
                                                          kCFAllocatorDefault, 0)?.takeRetainedValue()
        else { return nil }
        return (value as? Bool) ?? (value as? NSNumber)?.boolValue
    }

    /// Stand-in main display used by `.cleanOutputs` while the lid is closed.
    private var controlDisplay: VirtualDisplay?
    private var screenCheckStreak = 0

    // Freeze-during-transition
    @Published private(set) var outputsFrozen = false
    private let reconfiguration = DisplayReconfigurationObserver()
    private var lastReconfiguration = Date.distantPast
    private var frozenSince: Date?
    private var settleTask: Task<Void, Never>?

    // Clean output: re-check hidden system windows when apps launch/quit or displays
    // change, plus a slow 5 s backup check.
    private var cleanupTask: Task<Void, Never>?
    private var cleanupTick = 0

    /// Ident overlay on every output (display name, outputs, format, color, frame clock).
    /// Always off at launch.
    @Published var identifyOutputs = false {
        didSet { updateOverlays() }
    }
    private let overlays = IdentifyOverlayController()

    /// macOS "Displays have separate Spaces". When on, every display gets its own menu
    /// bar and the Dock can move to any display, so they can briefly reach an output.
    @Published private(set) var separateSpacesOn = Router.readSeparateSpaces()

    static func readSeparateSpaces() -> Bool {
        let domain = "com.apple.spaces" as CFString
        CFPreferencesAppSynchronize(domain)
        // "spans-displays" = true means separate Spaces is OFF. Missing = macOS default (on).
        let spans = CFPreferencesCopyAppValue("spans-displays" as CFString, domain) as? Bool ?? false
        return !spans
    }

    // MARK: Real screen lost

    /// The Mac's real screen(s) vanished and a virtual display is all that's left (usually
    /// a monitor picked in Screen Mirroring). Warns on the outputs until it's back.
    @Published private(set) var realScreenLost = false
    /// The person hid the warning; it stays hidden until the screen comes back.
    @Published private(set) var screenLostWarningHidden = false
    private var sawRealScreen = !VirtualDisplay.physicalDisplays().isEmpty
    private var screenLostStreak = 0
    private let screenLostWarning = ScreenLostWarningController()
    private var lastMainDisplay: CGDirectDisplayID = CGMainDisplayID()
    private let log = Logger(subsystem: "com.jo.DeckLinkDisplay", category: "displays")

    func hideScreenLostWarning() {
        screenLostWarningHidden = true
        updateScreenLostWarning()
    }

    /// Needs two readings in a row (about a second), so a screen briefly missing while
    /// macOS rearranges displays doesn't trigger it.
    private func checkRealScreen() {
        let physical = VirtualDisplay.physicalDisplays()
        if !physical.isEmpty { sawRealScreen = true }
        let lidShut = hasLid && (Router.readClamshellState() ?? false)   // laptop lid has its own handling
        let lost = sawRealScreen && physical.isEmpty && !lidShut && !displayRuntimes.isEmpty
        guard lost != realScreenLost else { screenLostStreak = 0; return }
        screenLostStreak += 1
        guard screenLostStreak >= 2 else { return }
        screenLostStreak = 0
        realScreenLost = lost
        if lost {
            log.error("Real screen lost: only virtual displays are left; main display is \(CGMainDisplayID(), privacy: .public)")
            print("Router: real screen lost, warning on outputs")
        } else {
            screenLostWarningHidden = false
            log.notice("Real screen is back")
            print("Router: real screen is back")
        }
        updateScreenLostWarning()
        setNeedsReconcile()   // show / re-hide menu bar, Dock and pointer on the outputs
    }

    private func updateScreenLostWarning() {
        screenLostWarning.sync(show: realScreenLost && !screenLostWarningHidden,
                               displays: displayRuntimes.values.map { $0.display.displayID },
                               onHide: { [weak self] in self?.hideScreenLostWarning() })
    }

    /// While the real screen is lost the outputs are the only screen anyone can see, so
    /// the menu bar, Dock and pointer must be visible on them.
    private func effectiveCleanup(_ cleanup: OutputCleanup) -> OutputCleanup {
        guard realScreenLost else { return cleanup }
        var visible = cleanup
        visible.hideMenuBar = false
        visible.hideDock = false
        return visible
    }

    /// Records main-display changes in the macOS log, so they can be traced afterwards.
    private func logMainDisplayChange() {
        let main = CGMainDisplayID()
        guard main != lastMainDisplay else { return }
        let virtual = CGDisplayVendorNumber(main) == VirtualDisplay.vendorID
        log.notice("Main display changed \(self.lastMainDisplay, privacy: .public) -> \(main, privacy: .public) (\(virtual ? "virtual" : "real", privacy: .public))")
        lastMainDisplay = main
    }

    /// Whether any display is trying to hide the menu bar or Dock.
    var hidesMenuBarOrDock: Bool {
        state.displays.contains { $0.cleanup.hideMenuBar || $0.cleanup.hideDock }
    }

    /// Outputs and displays are torn down because the lid is closed in `.pauseAndSleep` mode.
    private var isLidPaused: Bool { noPhysicalScreens && lidClosedBehavior == .pauseAndSleep }

    // MARK: Live objects

    private var displayRuntimes: [UUID: DisplayRuntime] = [:]
    private var outputRuntimes: [UInt64: OutputRuntime] = [:]
    private var displayErrors: [UUID: String] = [:]
    private var audioErrors: [UUID: String] = [:]
    private var lastAudioRetry = Date.distantPast
    private var lastReferenceState: [UInt64: String] = [:]   // for logging lock changes
    private var outputErrors: [UInt64: String] = [:]

    private var deviceObserver: AnyCancellable?
    private var powerObservers: [NSObjectProtocol] = []
    private let stayAwake = StayAwake()
    private var restartCapturesOnNextPass = false
    private var resumeTask: Task<Void, Never>?
    private var statsTimer: Timer?
    private var reconciling = false
    private var reconcileAgain = false

    init() {
        keepAwakeWhileOnAir = UserDefaults.standard.object(forKey: "keepAwakeWhileOnAir") as? Bool ?? true
        lidClosedBehavior = UserDefaults.standard.string(forKey: "lidClosedBehavior")
            .flatMap(LidClosedBehavior.init(rawValue:)) ?? .cleanOutputs
        state = RouterStore.load()
        if state.displays.isEmpty {
            state.displays = [DisplayConfig(id: UUID(), name: "DeckLink Out 1",
                                            format: .hd1080p5994, showsCursor: true)]
        }
        assignMissingColors()
        save()

        deviceObserver = NotificationCenter.default
            .publisher(for: .DLDevicesDidChange)   // DLDevicesDidChangeNotification
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.devicesChanged() }
        DLDeviceManager.shared.start()
        // The driver version is known as soon as start() returns. Read it now: the
        // device-change notification only comes when a card is found or removed, so with
        // no card connected the version would otherwise never show.
        driverInstalled = DLDeviceManager.shared.driverInstalled
        driverTooOld = DLDeviceManager.shared.driverTooOld
        installedDriverVersion = DLDeviceManager.shared.installedDriverVersion

        observePower()
        reconfiguration.onBegin = { [weak self] in
            MainActor.assumeIsolated { self?.displaysWillReconfigure() }
        }
        reconfiguration.onChange = { [weak self] in
            MainActor.assumeIsolated { self?.displaysDidReconfigure() }
        }

        statsTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.publishStatus() }
        }

        setNeedsReconcile()
    }

    // MARK: Queries for the UI

    /// Connected outputs sorted by name ("Duo (1)" before "Duo (2)"), then unplugged routed ones.
    var outputRows: [OutputRow] {
        let byName: (OutputRow, OutputRow) -> Bool = {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        let rows = devices.map { OutputRow(id: $0.deviceID, name: $0.name, connected: true) }.sorted(by: byName)
        let connected = Set(rows.map(\.id))
        let offline = state.routes.keys
            .filter { !connected.contains($0) }
            .map { OutputRow(id: $0, name: state.knownOutputs[$0] ?? "Output \($0)", connected: false) }
            .sorted(by: byName)
        return rows + offline
    }

    /// Every format any connected card supports, de-duplicated, plus formats displays already use.
    var availableFormats: [FormatSpec] {
        var seen = Set<UInt32>()
        var formats: [FormatSpec] = []
        for device in devices {
            guard let runtime = outputRuntimes[device.deviceID] else { continue }
            for mode in runtime.output.supportedModes where seen.insert(mode.modeID).inserted {
                formats.append(FormatSpec(mode))
            }
        }
        for display in state.displays where seen.insert(display.format.modeID).inserted {
            formats.append(display.format)
        }
        return formats
    }

    var formatGroups: [FormatGroup] { FormatGroup.group(availableFormats) }

    func source(for outputID: UInt64) -> UUID? { state.routes[outputID] }

    /// Whether this output's card can play this display's format (unknown → true for offline outputs).
    func canRoute(outputID: UInt64, to displayID: UUID) -> Bool {
        guard let display = state.displays.first(where: { $0.id == displayID }) else { return false }
        guard let runtime = outputRuntimes[outputID] else { return true }
        return runtime.cardMode(for: display.format, tenBit: display.tenBit) != nil
    }

    /// Apps that can be picked as an audio source (regular apps with a Dock icon, except us).
    var audioSourceApps: [AudioSource] {
        NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != Bundle.main.bundleIdentifier }
            .compactMap { app -> AudioSource? in
                guard let id = app.bundleIdentifier else { return nil }
                return .app(bundleID: id, name: app.localizedName ?? id)
            }
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    var genlockedCount: Int {
        outputStatus.values.filter { $0.phase == .onAir && ($0.reference?.outputLocked ?? false) }.count
    }

    var onAirCount: Int {
        outputStatus.values.filter { $0.phase == .onAir }.count
    }

    func displayName(_ id: UUID) -> String? {
        state.displays.first { $0.id == id }?.name
    }

    // MARK: Edits

    func addDisplay() {
        let n = state.displays.count + 1
        var name = "DeckLink Out \(n)"
        var i = n
        while state.displays.contains(where: { $0.name == name }) { i += 1; name = "DeckLink Out \(i)" }

        // Prefer 1080p59.94 from a connected card, so it carries the card's exact details.
        let format = availableFormats.first { $0.modeID == FormatSpec.hd1080p5994.modeID } ?? .hd1080p5994
        state.displays.append(DisplayConfig(id: UUID(), name: name, format: format, showsCursor: true))
        assignMissingColors()
        commit()
    }

    func removeDisplay(_ id: UUID) {
        state.displays.removeAll { $0.id == id }
        state.routes = state.routes.filter { $0.value != id }
        commit()
    }

    func updateDisplay(_ id: UUID, _ change: (inout DisplayConfig) -> Void) {
        guard let index = state.displays.firstIndex(where: { $0.id == id }) else { return }
        var config = state.displays[index]
        change(&config)
        guard config != state.displays[index] else { return }
        state.displays[index] = config
        commit()
    }

    /// Click on a crosspoint: route it, or clear it if it's already routed.
    func toggleRoute(outputID: UInt64, displayID: UUID) {
        if state.routes[outputID] == displayID {
            state.routes[outputID] = nil
        } else {
            state.routes[outputID] = displayID
        }
        commit()
    }

    /// Disconnects a display from every output it feeds.
    func clearRoutes(forDisplay displayID: UUID) {
        let before = state.routes.count
        state.routes = state.routes.filter { $0.value != displayID }
        if state.routes.count != before { commit() }
    }

    func setRoute(outputID: UInt64, displayID: UUID?) {
        guard state.routes[outputID] != displayID else { return }
        state.routes[outputID] = displayID
        commit()
    }

    func forgetOutput(_ outputID: UInt64) {
        state.routes[outputID] = nil
        state.knownOutputs[outputID] = nil
        commit()
    }

    /// Gives every display without a color the first palette color nobody is using yet.
    private func assignMissingColors() {
        let count = DisplayPalette.colors.count
        for index in state.displays.indices where !(0..<count).contains(state.displays[index].colorIndex) {
            let used = Set(state.displays.map(\.colorIndex))
            state.displays[index].colorIndex = (0..<count).first { !used.contains($0) } ?? (index % count)
        }
    }

    private func updateOverlays() {
        var infos: [OverlayInfo] = []
        if identifyOutputs {
            for config in state.displays {
                guard let runtime = displayRuntimes[config.id] else { continue }
                let outputs = outputRows
                    .filter { state.routes[$0.id] == config.id }
                    .map { $0.connected ? $0.name : "\($0.name) (offline)" }
                var format = [config.format.name, config.tenBit ? "10-bit" : "8-bit"]
                if config.audio.isEnabled { format.append("Audio: \(config.audio.title)") }
                let hz = runtime.display.refreshRate
                let hzText = hz.rounded() == hz ? "\(Int(hz)) Hz" : String(format: "%.2f Hz", hz)
                infos.append(OverlayInfo(
                    id: config.id,
                    cgDisplayID: runtime.display.displayID,
                    name: config.name,
                    colorIndex: config.colorIndex,
                    outputs: outputs,
                    formatLine: format.joined(separator: " · "),
                    displayLine: "Display \(runtime.display.displayID) · \(runtime.display.width)×\(runtime.display.height) @ \(hzText)",
                    framesPerSecond: config.format.framesPerSecond))
            }
        }
        overlays.sync(enabled: identifyOutputs, infos: infos)
    }

    private func commit() {
        save()
        setNeedsReconcile()
    }

    private func save() { RouterStore.save(state) }

    // MARK: Devices

    private func devicesChanged() {
        let manager = DLDeviceManager.shared
        devices = manager.devices
        driverInstalled = manager.driverInstalled
        driverTooOld = manager.driverTooOld
        installedDriverVersion = manager.installedDriverVersion
        for device in devices where state.knownOutputs[device.deviceID] != device.name {
            state.knownOutputs[device.deviceID] = device.name
        }
        save()
        setNeedsReconcile()
    }

    private func logReferenceChange(row: OutputRow, reference: DLReferenceStatus, onAir: Bool) {
        guard reference.hasReferenceInput else { return }
        let signal = reference.signalName ?? "?"
        let state: String
        if !reference.signalPresent {
            state = "no reference"
        } else if !onAir {
            state = "reference \(signal) present"
        } else {
            state = reference.outputLocked ? "genlocked to \(signal)" : "NOT locked to \(signal)"
        }
        if lastReferenceState[row.id] != state {
            lastReferenceState[row.id] = state
            print("Reference: \(row.name): \(state)")
        }
    }

    // MARK: Sleep / wake

    private func observePower() {
        let center = NSWorkspace.shared.notificationCenter
        func on(_ name: Notification.Name, _ handler: @escaping @MainActor (Router) -> Void) {
            powerObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    if let self { handler(self) }
                }
            })
        }
        on(NSWorkspace.willSleepNotification) { $0.suspendForSleep() }
        on(NSWorkspace.didWakeNotification) { $0.resumeAfterWake(delay: 2.5) }
        // Displays slept/woke without the Mac sleeping (e.g. keep-awake turned off).
        // ScreenCaptureKit streams often die across this, so restart them.
        on(NSWorkspace.screensDidWakeNotification) { router in
            router.restartCapturesOnNextPass = true
            router.setNeedsReconcile()
        }
        // New apps bring new menu-bar icons (and, with notifications hidden, need adding to the capture).
        on(NSWorkspace.didLaunchApplicationNotification) { $0.scheduleCleanupRefresh() }
        // Switching apps is the most common cause of a new menu-bar window: react fast.
        on(NSWorkspace.didActivateApplicationNotification) { $0.scheduleCleanupRefresh(after: 0.05) }
        on(NSWorkspace.didTerminateApplicationNotification) { $0.scheduleCleanupRefresh() }
        on(NSWorkspace.activeSpaceDidChangeNotification) { $0.scheduleCleanupRefresh() }
    }

    /// Stop every output and capture cleanly before sleep. Displays and routes stay as they are.
    private func suspendForSleep() {
        print("Router: Mac going to sleep, pausing outputs")
        resumeTask?.cancel()
        isSuspended = true
        setNeedsReconcile()
    }

    /// After wake, give Thunderbolt devices a moment to re-enumerate, then rebuild everything.
    private func resumeAfterWake(delay: TimeInterval) {
        resumeTask?.cancel()
        resumeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            print("Router: Mac woke, rebuilding outputs")
            self.isSuspended = false
            self.restartCapturesOnNextPass = true
            self.setNeedsReconcile()
        }
    }

    // MARK: Display changes (freeze while macOS rearranges screens)

    /// macOS is about to change the display setup. Hold every output on its last
    /// frame before anything moves, so the menu bar never flashes onto an output.
    private func displaysWillReconfigure() {
        lastReconfiguration = Date()
        if onAirCount > 0, !outputsFrozen {
            FrameFanout.freeze.set(true)
            outputsFrozen = true
            frozenSince = Date()
            print("Router: display change, holding outputs")
        }
        scheduleSettle()
    }

    private func displaysDidReconfigure() {
        lastReconfiguration = Date()
        logMainDisplayChange()
        handBackMainIfLidOpened()
        scheduleSettle()
        scheduleCleanupRefresh()
    }

    /// Batches bursts of events (an app launching fires several) into one check, then
    /// checks once more shortly after, because macOS often builds the new menu bar or
    /// Dock window a moment after the event that caused it.
    private func scheduleCleanupRefresh(after delay: TimeInterval = 0.1) {
        guard state.displays.contains(where: { $0.cleanup.isActive }) else { return }
        cleanupTask?.cancel()
        cleanupTask = Task { [weak self] in
            for wait in [delay, 0.4] {
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                for display in self.displayRuntimes.values {
                    await display.refreshCleanup(self.effectiveCleanup(display.config.cleanup))
                }
            }
        }
    }

    /// Once macOS has finished, react right away (no polling delay), then release the
    /// hold when our own follow-up work is done and the main display is where it belongs.
    private func scheduleSettle() {
        settleTask?.cancel()
        settleTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard let self, !Task.isCancelled else { return }
            self.checkPhysicalScreens(immediate: true)

            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline, !self.isSettled {
                try? await Task.sleep(nanoseconds: 100_000_000)
                if Task.isCancelled { return }
            }
            // A couple of frames for the newly arranged displays to redraw.
            try? await Task.sleep(nanoseconds: 150_000_000)
            if Task.isCancelled { return }
            self.releaseHold()
        }
    }

    private var isSettled: Bool {
        guard !reconciling, !reconcileAgain,
              Date().timeIntervalSince(lastReconfiguration) > 0.3 else { return false }
        if wantsControlDisplay {
            guard let control = controlDisplay else { return false }
            return CGMainDisplayID() == control.displayID
        }
        return true
    }

    private func releaseHold() {
        guard outputsFrozen else { return }
        FrameFanout.freeze.set(false)
        outputsFrozen = false
        let held = frozenSince.map { Date().timeIntervalSince($0) } ?? 0
        frozenSince = nil
        print(String(format: "Router: outputs live again (held %.2f s)", held))
    }

    /// Polled twice a second as a backup; also called right after a display change.
    /// The poll needs two readings in a row, because the display list can be briefly
    /// empty mid-change.
    private func checkPhysicalScreens(immediate: Bool = false) {
        // Lid-closed handling only exists on laptops, and only for a lid that the
        // hardware says is shut. It never runs on a desktop Mac. (It used to guess from
        // "no screens in the display list", which is briefly true while macOS
        // reconfigures, and that could loop on a Mac mini.)
        guard hasLid else {
            if noPhysicalScreens { noPhysicalScreens = false; setNeedsReconcile() }
            return
        }
        let lidClosed = Router.readClamshellState() ?? false
        let externalScreens = VirtualDisplay.physicalDisplays().filter { CGDisplayIsBuiltin($0) == 0 }
        let none = lidClosed && externalScreens.isEmpty
        guard none != noPhysicalScreens else { screenCheckStreak = 0; return }
        // Going back to normal can be immediate; entering lid-closed mode always needs
        // two readings in a row (about a second), so a passing blip can't trigger it.
        if !immediate || none {
            screenCheckStreak += 1
            guard screenCheckStreak >= 2 else { return }
        }
        screenCheckStreak = 0
        noPhysicalScreens = none
        print(none ? "Router: no physical screens (lid closed)" : "Router: physical screen is back")
        setNeedsReconcile()
    }

    /// Anything actually going out a DeckLink right now.
    private var anyOutputRunning: Bool {
        outputRuntimes.values.contains { $0.output.isRunning }
    }

    /// The hidden control display is only worth having when the lid is shut in clean
    /// mode AND something is on air. With nothing going out there's nothing to keep
    /// clean, and leaving macOS alone means the lock screen comes back instantly.
    private var wantsControlDisplay: Bool {
        noPhysicalScreens && lidClosedBehavior == .cleanOutputs && anyOutputRunning
    }

    /// Fast path for opening the lid: the moment the built-in screen is back, make it
    /// the main display again (so the lock screen appears on it right away) instead of
    /// waiting for the poll, the reconcile and the control display to go away.
    private func handBackMainIfLidOpened() {
        guard hasLid, controlDisplay != nil || noPhysicalScreens,
              Router.readClamshellState() == false,
              let builtin = VirtualDisplay.physicalDisplays().first(where: { CGDisplayIsBuiltin($0) != 0 })
        else { return }
        if CGMainDisplayID() != builtin {
            VirtualDisplay.makeMain(builtin)
            print("Router: lid open, built-in screen is main again")
        }
        if noPhysicalScreens {
            noPhysicalScreens = false
            screenCheckStreak = 0
            setNeedsReconcile()
        }
    }

    /// Creates/removes the control display and keeps the main display off the outputs.
    private func updateLidHandling() async {
        let wantsControl = wantsControlDisplay
        if wantsControl, controlDisplay == nil {
            do {
                controlDisplay = try VirtualDisplay(name: "DeckLink Display Control",
                                                    width: 1920, height: 1080, refreshRate: 60,
                                                    productID: 0xC047_0001, serialNumber: 1)
                try? await Task.sleep(nanoseconds: 500_000_000)   // let macOS finish adding it
            } catch {
                print("Router: couldn't create control display: \(error.localizedDescription)")
            }
        } else if !wantsControl, let control = controlDisplay {
            let id = control.displayID
            // Put the main display back on a real screen FIRST, then remove the control
            // display, so macOS never has to pick a new main display on its own.
            if let physical = VirtualDisplay.physicalDisplays().first(where: { CGDisplayIsBuiltin($0) != 0 })
                ?? VirtualDisplay.physicalDisplays().first,
               CGMainDisplayID() != physical {
                VirtualDisplay.makeMain(physical)
            }
            controlDisplay = nil
            await VirtualDisplay.waitUntilOffline(id)
        }
        if wantsControl, let control = controlDisplay {
            VirtualDisplay.makeMain(control.displayID)
        }
    }

    private func updateStayAwake() {
        stayAwake.set(keepAwakeWhileOnAir && onAirCount > 0 && !isSuspended && !isLidPaused)
        if isKeepingAwake != stayAwake.isActive { isKeepingAwake = stayAwake.isActive }
    }

    // MARK: Reconcile

    func setNeedsReconcile() {
        if reconciling { reconcileAgain = true; return }
        reconciling = true
        Task {
            repeat {
                reconcileAgain = false
                await reconcileOnce()
            } while reconcileAgain
            reconciling = false
        }
    }

    private func reconcileOnce() async {
        // 1. Outputs: open newly connected devices, drop unplugged ones.
        let connectedIDs = Set(devices.map(\.deviceID))
        for (id, runtime) in outputRuntimes where !connectedIDs.contains(id) {
            runtime.stop()
            outputRuntimes[id] = nil
        }
        for device in devices where outputRuntimes[device.deviceID] == nil {
            do {
                outputRuntimes[device.deviceID] = try OutputRuntime(device: device)
                outputErrors[device.deviceID] = nil
            } catch {
                outputErrors[device.deviceID] = error.localizedDescription
            }
        }

        // 2. Displays. Deleted or renamed ones are destroyed first, and we wait for
        //    macOS to drop them before creating replacements: a renamed display keeps
        //    its identity, and two displays with the same identity online at once
        //    get their pictures crossed. Format changes are applied in place.
        let configs = Dictionary(uniqueKeysWithValues: state.displays.map { ($0.id, $0) })
        let doomed = displayRuntimes.compactMap { (id, runtime) -> UUID? in
            guard let config = configs[id], !isLidPaused else { return id }
            return runtime.needsRebuild(for: config) ? id : nil
        }
        var goneIDs: [CGDirectDisplayID] = []
        for id in doomed {
            if let cgID = await destroyDisplay(id) { goneIDs.append(cgID) }
        }
        for cgID in goneIDs { await VirtualDisplay.waitUntilOffline(cgID) }

        for (id, runtime) in displayRuntimes {
            guard let config = configs[id] else { continue }
            runtime.updateSettings(from: config)
            guard config.format != runtime.config.format else { continue }
            for output in outputRuntimes.values where output.source === runtime { output.stop() }
            do {
                try await runtime.applyFormat(config.format)
                displayErrors[id] = nil
            } catch {
                displayErrors[id] = error.localizedDescription
            }
        }

        for config in state.displays where displayRuntimes[config.id] == nil && !isLidPaused {
            do {
                let runtime = try DisplayRuntime(config: config)
                runtime.onCaptureStopped = { [weak self] message in
                    if message.hasPrefix("Audio:") {
                        self?.audioErrors[config.id] = message
                    } else {
                        self?.displayErrors[config.id] = "Capture stopped: \(message)"
                    }
                    self?.setNeedsReconcile()
                }
                displayRuntimes[config.id] = runtime
                displayErrors[config.id] = nil
            } catch {
                displayErrors[config.id] = error.localizedDescription
            }
        }

        await updateLidHandling()

        // 3. Crosspoints: each output plays its routed display, or stops.
        for (id, output) in outputRuntimes {
            guard !isSuspended,
                  let displayID = state.routes[id],
                  let display = displayRuntimes[displayID],
                  let mode = output.cardMode(for: display.config.format, tenBit: display.config.tenBit)
            else {
                output.stop()
                outputErrors[id] = nil
                continue
            }
            let audio = display.config.audio.isEnabled
            let tenBit = display.config.tenBit
            output.output.audioDelayMs = Int32(display.config.audioDelayMs)   // live, no restart
            if output.isPlaying(display, modeID: mode.modeID, audio: audio, tenBit: tenBit) { continue }
            do {
                try output.play(display, mode: mode, audio: audio, tenBit: tenBit)
                outputErrors[id] = nil
            } catch {
                output.stop()
                outputErrors[id] = error.localizedDescription
            }
        }

        // 4. Capture: only for displays that feed something.
        if restartCapturesOnNextPass {
            restartCapturesOnNextPass = false
            for display in displayRuntimes.values {
                await display.stopCapture()
                await display.stopAudio()
            }
        }
        for (id, display) in displayRuntimes {
            let showsCursor = (configs[id]?.showsCursor ?? true) || realScreenLost
            if display.fanout.isEmpty {
                await display.stopCapture()
                await display.stopAudio()
                audioErrors[id] = nil
                continue
            }
            guard ensureScreenRecordingPermission() else { continue }
            do {
                try await display.startCapture(showsCursor: showsCursor,
                                               tenBit: configs[id]?.tenBit ?? false,
                                               cleanup: effectiveCleanup(configs[id]?.cleanup ?? OutputCleanup()))
                if displayErrors[id]?.hasPrefix("Capture") == true { displayErrors[id] = nil }
            } catch {
                displayErrors[id] = "Capture failed: \(error.localizedDescription)"
            }

            // Audio runs in its own stream; a failure here never affects the picture.
            let audioSource = configs[id]?.audio ?? .off
            do {
                try await display.startAudio(audioSource)
                audioErrors[id] = nil
            } catch {
                await display.stopAudio()
                audioErrors[id] = "Audio: \(error.localizedDescription)"
            }
        }

        publishStatus()
    }

    /// Stops everything fed by a display and releases it. Returns its CG display ID so
    /// the caller can wait for macOS to finish removing it. The runtime is released when
    /// this returns (nothing else holds it strongly).
    private func destroyDisplay(_ id: UUID) async -> CGDirectDisplayID? {
        guard let runtime = displayRuntimes.removeValue(forKey: id) else { return nil }
        for output in outputRuntimes.values where output.source === runtime { output.stop() }
        await runtime.stopCapture()
        await runtime.stopAudio()
        audioErrors[id] = nil
        return runtime.display.displayID
    }

    private var askedForPermission = false

    private func ensureScreenRecordingPermission() -> Bool {
        if CGPreflightScreenCaptureAccess() {
            needsScreenRecordingPermission = false
            return true
        }
        if !askedForPermission {
            askedForPermission = true
            CGRequestScreenCaptureAccess()
        }
        needsScreenRecordingPermission = true
        return false
    }

    // MARK: Status

    private func publishStatus() {
        checkPhysicalScreens()
        checkRealScreen()
        if realScreenLost { updateScreenLostWarning() }   // follows displays being re-created
        // Lid shut in clean mode and an output started or stopped: add or drop the
        // control display to match.
        if noPhysicalScreens, lidClosedBehavior == .cleanOutputs,
           (controlDisplay != nil) != anyOutputRunning {
            setNeedsReconcile()
        }
        // Clean output backup check, in case something appeared without an event:
        // every 2 s while the menu bar or Dock is being hidden, else every 5 s.
        // Also re-reads the separate-Spaces setting.
        cleanupTick += 1
        if cleanupTick >= (hidesMenuBarOrDock ? 4 : 10) {
            cleanupTick = 0
            scheduleCleanupRefresh(after: 0)
            let spaces = Router.readSeparateSpaces()
            if spaces != separateSpacesOn { separateSpacesOn = spaces }
        }

        // Failsafe: never hold outputs for more than 5 seconds.
        if let since = frozenSince, Date().timeIntervalSince(since) > 5 {
            print("Router: hold timed out")
            releaseHold()
        }
        var stalled = false
        var outputs: [UInt64: OutputStatus] = [:]
        for row in outputRows {
            var status = OutputStatus()
            let routed = state.routes[row.id]
            if !row.connected {
                status.phase = routed != nil ? .offline : .idle
            } else if let error = outputErrors[row.id] {
                status.phase = .error(error)
            } else if let routed, !canRoute(outputID: row.id, to: routed) {
                status.phase = .incompatible
            } else if let runtime = outputRuntimes[row.id], runtime.output.isRunning {
                let stats = runtime.output.currentStats
                status.phase = .onAir
                status.stats = stats
                if runtime.isStalled(stats) {
                    // Playback stopped advancing. Restart this output; reconcile brings it back.
                    print("Router: \(row.name) stalled, restarting it")
                    runtime.stop()
                    stalled = true
                } else if let reason = runtime.unhealthyReason(stats) {
                    // Late/dropped frames climbing steadily. A restart has cleared this before.
                    print("Router: \(row.name) unhealthy (\(reason)), restarting it")
                    runtime.stop()
                    stalled = true
                }
            }
            if row.connected, let runtime = outputRuntimes[row.id] {
                let reference = runtime.output.currentReference
                status.reference = reference
                logReferenceChange(row: row, reference: reference, onAir: status.phase == .onAir)
            }
            outputs[row.id] = status
        }
        outputStatus = outputs

        var displays: [UUID: DisplayStatus] = [:]
        for config in state.displays {
            var status = DisplayStatus()
            if let runtime = displayRuntimes[config.id] {
                status.cgDisplayID = runtime.display.displayID
                status.refreshRate = runtime.display.refreshRate
                status.capturing = runtime.isCapturing
                status.audio = runtime.isCapturingAudio ? runtime.runningAudio : .off
            }
            status.error = displayErrors[config.id]
            status.audioError = audioErrors[config.id]
            displays[config.id] = status
        }
        displayStatus = displays

        updateStayAwake()
        updateOverlays()
        if stalled { setNeedsReconcile() }

        // Audio from an app that wasn't running yet: try again every 5 seconds.
        if !audioErrors.isEmpty, Date().timeIntervalSince(lastAudioRetry) > 5 {
            lastAudioRetry = Date()
            setNeedsReconcile()
        }

        // Keep polling permission until granted, then pick up waiting routes.
        if needsScreenRecordingPermission, CGPreflightScreenCaptureAccess() {
            needsScreenRecordingPermission = false
            setNeedsReconcile()
        }
    }
}
