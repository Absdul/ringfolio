import CryptoKit
import Foundation
import Security

/// Keeps a new ring key safe through pairing. The ring never gives its key back, so the key
/// is stored and read back *before* the ring hears of it, and stays stored under a separate
/// name until the ring has accepted it.
struct RingKeyVault {
    var load: () -> String?
    var save: (String) -> Bool
    var loadPending: () -> String?
    var savePending: (String) -> Bool
    var clearPending: () -> Void

    static let keychain = RingKeyVault(load: { Keychain.loadKey() }, save: { Keychain.saveKey($0) },
                                       loadPending: { Keychain.loadKey(.pending) },
                                       savePending: { Keychain.saveKey($0, .pending) },
                                       clearPending: { Keychain.clearKey(.pending) })

    /// The key to pair with. `mayBeInstalled` means an earlier attempt was cut short and the
    /// ring might already hold it. Returns nil, having told the ring nothing, if it can't be kept.
    func prepare(random: () -> String? = RingKeyVault.random) -> (key: String, mayBeInstalled: Bool)? {
        if let waiting = loadPending(), Self.isValid(waiting) { return (waiting, true) }
        guard let new = random(), Self.isValid(new), savePending(new), loadPending() == new else { return nil }
        return (new, false)
    }

    /// The ring has accepted the key. The spare copy goes only once the main one reads back.
    func commit(_ key: String) -> Bool {
        guard save(key), load() == key else { return false }
        clearPending()
        return true
    }

    static func isValid(_ hex: String) -> Bool { hex.utf8.count == 32 && hex.allSatisfy(\.isHexDigit) }

    static func random() -> String? {
        var bytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}

/// Remembers which key was last seen inside a finished backup, by fingerprint only.
enum KeyBackup {
    private static let name = "ring.key.backed-up"
    static func fingerprint(_ key: String) -> String {
        SHA256.hash(data: Data(("ringfolio key backup " + key.lowercased()).utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
    static func markDone(_ key: String, _ d: UserDefaults = .standard) { d.set(fingerprint(key), forKey: name) }
    static func isDone(_ key: String?, _ d: UserDefaults = .standard) -> Bool {
        guard let key else { return true }
        return d.string(forKey: name) == fingerprint(key)
    }
}

/// Turns what went wrong while pairing into what to do about it.
enum PairingProblem: Equatable {
    case refused, staleBond, bluetoothOff, unreachable, other
    init(_ error: Error) {
        let e = error as NSError, text = String(describing: error)
        if case BLEError.poweredOff = error { self = .bluetoothOff }
        else if case BLEError.timedOut = error { self = .unreachable }
        else if text.contains("set_auth_key status") { self = .refused }
        else if (e.domain == "CBErrorDomain" && [14, 15].contains(e.code)) || (e.domain == "CBATTErrorDomain" && [5, 8, 15].contains(e.code)) { self = .staleBond }
        else { self = .other }
    }
    var advice: String {
        switch self {
        case .refused: "The ring refused a new key. It either wasn’t reset, or another app connected to it first. Nothing on the ring was changed."
        case .staleBond: "iPhone still remembers the ring from before the reset. In Settings, Bluetooth, tap the ring’s info button and choose Forget This Device. Then try again and accept the pairing request."
        case .bluetoothOff: "Bluetooth is unavailable. Check it in Settings, then try again."
        case .unreachable: "iPhone couldn’t connect to the ring. No key was sent. Lift the ring off its charger, put it back, and tap Pair again. Allow it if iPhone asks to remove the accessory, then choose the ring again."
        case .other: "The connection to the ring was lost. Keep it on its charger beside the iPhone and tap Pair again. The new key is saved, so nothing is lost."
        }
    }
}
