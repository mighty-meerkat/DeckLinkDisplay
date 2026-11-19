import Foundation
import IOKit.pwr_mgt

/// Keeps the displays (real and virtual) from idle-sleeping, which also stops the
/// screen saver from starting. Without this, macOS can sleep the displays mid-show
/// and every DeckLink output freezes or shows the lock screen.
final class StayAwake {
    private var assertionID: IOPMAssertionID = 0
    private(set) var isActive = false

    func set(_ active: Bool, reason: String = "DeckLink Display has outputs on air") {
        if active == isActive { return }
        if active {
            let result = IOPMAssertionCreateWithName("PreventUserIdleDisplaySleep" as CFString,
                                                     IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                     reason as CFString,
                                                     &assertionID)
            isActive = (result == kIOReturnSuccess)
        } else {
            IOPMAssertionRelease(assertionID)
            assertionID = 0
            isActive = false
        }
    }

    deinit { set(false) }
}
