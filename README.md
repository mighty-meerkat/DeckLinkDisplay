# DeckLink Display

Makes a Blackmagic DeckLink / UltraStudio output show up as a real display in
**System Settings → Displays**. Drag windows onto it, mirror to it, set it as
the Keynote presenter display. Whatever is on it goes out the SDI/HDMI port.

```
CGVirtualDisplay  ──►  ScreenCaptureKit  ──►  DeckLink SDK (scheduled playback)
 (macOS sees a         (GPU capture, BGRA,     (card's clock drives output,
  real monitor)         Rec.709)                last frame repeats when idle)
```

**Current build (0.3):**
- Any number of virtual displays, each with its own name and format. They stay in System Settings whether or not they're routed.
- A router with four looks you switch between: Buttons (source buttons lit in each display's color), Flow (displays and outputs joined by colored cables; drag to route), Panel (pick an output, then its source, like a hardware router panel) and Grid (the original crosspoint grid). Each output takes one display, and one display can feed several outputs.
- Every format the connected card reports. Crosspoints a card can't do are greyed out.
- Hot-plug. Routes to an unplugged device are kept and resume when it comes back.
- Displays and routes are saved and rebuilt on launch.
- Menu-bar app (no Dock icon) with quick routing per output, plus Launch at Login.
- Embedded audio per display: off (default), all Mac audio, or one app. 48 kHz stereo on every output the display feeds, kept about 50 ms behind the picture plus an adjustable per-display audio delay. It's captured separately from the picture, so audio problems never affect video.
- Optional 10-bit output per display: a GPU (Metal) shader converts each frame to 10-bit YUV (v210), with Rec.709/601 and field weave. Capture is 10-bit where macOS provides it.
- Clean output per display: keep the menu bar, Dock, notifications and/or desktop (black background) off the DeckLink output while the Mac still shows them. Updates live as apps launch and quit, with no restart.
- Identify outputs (⌘I): an ident overlay on every output with the display name, the outputs it feeds, format, bit depth, audio, a colored border and a frame clock. Each display has an identification color, shown on its card and router column too.
- Genlock status per output: a REF badge (genlocked / reference present but not locked / no reference), the detected reference format, and a "genlocked" count in the header.
- Lid-closed handling on MacBooks only, based on the hardware lid sensor; desktop Macs (mini, Studio, iMac) never use it.
- Sleep-safe. While anything is on air, the Mac's displays won't idle-sleep and the screen saver won't start (this can be turned off). Outputs pause cleanly on sleep and rebuild after wake. Late frames resync to the card's clock, and an output that stops advancing for 2 seconds restarts itself.

## Setup

1. **Install Blackmagic Desktop Video** (the driver), and check the device shows up in Desktop Video Setup.
2. **Download the Desktop Video SDK 14.3** (or 14.4) from Blackmagic's support downloads. Build with the oldest SDK that has what the app needs (14.3): the app then runs on any Mac with that Desktop Video version **or newer**. Building with a newer SDK raises the minimum driver every Mac needs. The app shows the installed and required versions in Settings, and warns if a Mac's driver is too old.
   Copy everything in the SDK's `Mac/include/` folder into `ThirdParty/DeckLinkSDK/include/`.
   You need `DeckLinkAPI.h`, `DeckLinkAPIDispatch.cpp` and the other headers next to them.
3. **Generate the Xcode project:**
   ```sh
   brew install xcodegen
   ./regen.sh
   open DeckLinkDisplay.xcodeproj
   ```
   Use `./regen.sh` rather than plain `xcodegen generate`. It keeps your signing team (saved in `.team`).
4. In Xcode → target → *Signing & Capabilities*, choose your **Team**.
   Without a team, macOS forgets the Screen Recording permission on every build.
5. Run from Xcode while developing. To install a proper copy in Applications (what Launch at Login should point to), run `./release.sh`.
   The first time, macOS asks for **Screen Recording** permission. Grant it, then quit and reopen the app.

## What to check in testing

- The display appears in System Settings → Displays with the name you set, at the exact format resolution.
- The **Scheduled** count climbs steadily at the format's rate (~60/s for 59.94).
- **Late** and **Dropped** stay at or near 0. Watch them while dragging windows around or playing video.
- **Path** says *Zero-copy*. If it says *Copy*, the driver refused to wrap ScreenCaptureKit's buffers directly. It still works, but uses more CPU at UHD.
- **Repeated** climbing on a static desktop is normal. ScreenCaptureKit only sends frames when something changes.
- Stop → the display disappears from System Settings and the card goes back to its idle output.

## Known limits (phase 1)

- 8-bit only. RGB to the card where it accepts it (the driver converts to YUV); otherwise the app converts to 8-bit YUV itself (Rec.709 for HD, Rec.601 for SD).
- Interlaced formats capture at the field rate and weave the two most recent captures, so they always take the copy path.
- SD virtual displays are 1024×768 (4:3), scaled down to 720×486 / 720×576. No 16:9 anamorphic SD yet.
- macOS may round a display's refresh rate (23.976 → 24). The card's clock still sets the real output timing.
- One route. The app has to stay open: quit it and the display goes away.
- `CGVirtualDisplay` is an Apple framework class with no public header. It can't ship on the Mac App Store and could change in a macOS update.
- Untested on hardware. Expect a fix-up pass the first time it builds against the real SDK headers.

## Roadmap

- **Next:** multiple displays and a routing matrix (display ↔ output), saved routes, and a menu-bar agent that starts at login.
- **Later:** a title-safe overlay on the Mac side only, key and fill, and a per-display audio delay.

## Files

| File | What it does |
|---|---|
| `Sources/App/Engine/Router.swift` | Saved state and live hardware; the reconcile loop that makes outputs match routes |
| `Sources/App/Engine/Runtimes.swift` | One runtime per display (virtual display, capture, frame fan-out) and per output |
| `Sources/App/Engine/VirtualDisplay.swift` | Creates and removes a display, with stable IDs so macOS remembers its arrangement |
| `Sources/App/Engine/DisplayCapture.swift` | ScreenCaptureKit stream of one display |
| `Sources/App/Engine/LoginItem.swift` | Launch at Login |
| `Sources/App/Engine/StayAwake.swift` | Blocks display sleep while on air |
| `Sources/App/Model/` | Format and saved-state types |
| `Sources/App/UI/` | Router window, matrix, display cards, Settings window, menu-bar menu, identify overlay |
| `Sources/Bridge/DLOutput.h/.mm` | DeckLink discovery, modes, scheduled playback, field weave, RGB→YUV |
| `Sources/Resources/Assets.xcassets` | App icon and menu-bar icons |
| `release.sh` | Builds Release and installs it in /Applications |
| `Sources/Bridge/CGVirtualDisplay.h` | Declarations for macOS's virtual display classes |
