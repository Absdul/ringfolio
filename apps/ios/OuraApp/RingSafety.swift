import Foundation

/// Actions that change the ring itself. Each is a deliberate source change.
enum RingSafety {
    /// Installing a new key on a ring that has just been reset. Approved by the owner on
    /// 2026-12-27. A ring that still holds another app's key refuses it and keeps its own.
    static let pairingEnabled = true
    /// Erasing a ring from this app. Not approved: the build workflow refuses to package it.
    static let eraseEnabled = false
    static let blockedMessage = "This is switched off in this build. Your ring has not been changed."
}
