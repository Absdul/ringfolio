import Foundation

/// Actions that change the ring itself (installing a key, factory reset) are compiled out
/// until the owner has approved the reset gate. `RING_SETUP` is not defined by any project
/// spec or workflow; turning it on is a deliberate source change.
enum RingSafety {
    #if RING_SETUP
    static let ringSetupEnabled = true
    #else
    static let ringSetupEnabled = false
    #endif
    static let blockedMessage = "Pairing and reset are switched off in this build. Your ring has not been changed."
}
