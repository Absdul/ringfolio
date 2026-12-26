import Foundation
import Security
import SQLite3
import UIKit

/// What the check found for one capability. Never holds health values or identifiers.
struct ProbeResult: Codable, Identifiable, Equatable {
    enum State: String, Codable { case pass, fail, info, waiting }
    var id: String
    var title: String
    var state: State
    var detail: String
    var at: Date
}

/// Small on-disk record of probe results and background events. The file stays writable
/// while the phone is locked, which is exactly when the interesting events happen.
final class ProbeLog: ObservableObject, @unchecked Sendable {
    static let shared = ProbeLog()

    struct Event: Codable { var at: Date; var text: String; var locked: Bool }
    private struct Stored: Codable { var results: [String: ProbeResult] = [:]; var events: [Event] = [] }

    @Published private(set) var results: [String: ProbeResult] = [:]
    @Published private(set) var events: [Event] = []

    private let lock = NSLock()
    private var stored = Stored()
    private let url: URL

    init(directory: URL = ProbeLog.directory) {
        url = directory.appendingPathComponent("capability-log.json")
        if let data = try? Data(contentsOf: url), let s = try? JSONDecoder().decode(Stored.self, from: data) {
            stored = s
        }
        results = stored.results
        events = stored.events
    }

    static var directory: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("capability", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes:
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        return dir
    }

    func set(_ id: String, _ title: String, _ state: ProbeResult.State, _ detail: String) {
        mutate { $0.results[id] = ProbeResult(id: id, title: title, state: state, detail: detail, at: Date()) }
    }

    func event(_ text: String, locked: Bool) {
        mutate {
            $0.events.append(Event(at: Date(), text: text, locked: locked))
            if $0.events.count > 200 { $0.events.removeFirst($0.events.count - 200) }
        }
    }

    private func mutate(_ change: (inout Stored) -> Void) {
        lock.lock()
        change(&stored)
        let copy = stored
        if let data = try? JSONEncoder().encode(copy) {
            try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
        lock.unlock()
        DispatchQueue.main.async { self.results = copy.results; self.events = copy.events }
    }

    /// Plain-text report that is safe to paste into a chat or an issue.
    func report() -> String {
        lock.lock(); let copy = stored; lock.unlock()
        let time = DateFormatter()
        time.locale = Locale(identifier: "en_US_POSIX")
        time.dateFormat = "MM-dd HH:mm:ss"
        let info = Bundle.main.infoDictionary
        var lines = ["Ringfolio capability report",
                     "app \(info?["CFBundleShortVersionString"] ?? "?") (\(info?["CFBundleVersion"] ?? "?")) · iOS \(UIDevice.current.systemVersion)"]
        for r in copy.results.values.sorted(by: { $0.id < $1.id }) {
            lines.append("[\(r.state.rawValue.uppercased())] \(r.title): \(r.detail) (\(time.string(from: r.at)))")
        }
        lines.append("Background events:")
        lines += copy.events.suffix(60).map { "\(time.string(from: $0.at)) \($0.locked ? "locked" : "unlocked") \($0.text)" }
        return lines.joined(separator: "\n")
    }
}

/// The provisioning profile the signing tool embedded: what this install may really do.
struct SigningProfile: Equatable {
    var created: Date?
    var expires: Date?
    var hasHealthKit = false

    static func current() -> SigningProfile? {
        guard let path = Bundle.main.path(forResource: "embedded", ofType: "mobileprovision"),
              let data = FileManager.default.contents(atPath: path) else { return nil }
        return parse(data)
    }

    /// The profile is a signed CMS envelope around a plain XML property list.
    static func parse(_ data: Data) -> SigningProfile? {
        guard let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex),
              let plist = try? PropertyListSerialization.propertyList(
                from: data.subdata(in: start.lowerBound..<end.upperBound), format: nil) as? [String: Any]
        else { return nil }
        let entitlements = plist["Entitlements"] as? [String: Any]
        return SigningProfile(created: plist["CreationDate"] as? Date,
                              expires: plist["ExpirationDate"] as? Date,
                              hasHealthKit: entitlements?["com.apple.developer.healthkit"] as? Bool ?? false)
    }
}

/// Proves that files, SQLite, preferences and the Keychain survive updates and re-signing.
/// One random marker is written to all four on first launch and compared ever after.
enum PersistenceProbe {
    struct Install: Codable, Equatable { var build: String; var signed: Date?; var firstSeen: Date }
    private struct Marker: Codable { var token: String; var installs: [Install] }
    private static let account = "capability-marker"
    private static let defaultsKey = "capability.marker"
    private static var fileURL: URL { ProbeLog.directory.appendingPathComponent("marker.json") }
    private static var dbURL: URL { ProbeLog.directory.appendingPathComponent("marker.db") }

    static func runAtLaunch() {
        let profile = SigningProfile.current()
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let install = Install(build: build, signed: profile?.created, firstSeen: Date())
        let file = (try? Data(contentsOf: fileURL)).flatMap { try? JSONDecoder().decode(Marker.self, from: $0) }
        let keychain = readKeychain()
        let database = databaseToken(dbURL)
        let defaults = UserDefaults.standard.string(forKey: defaultsKey)

        guard var marker = file else {
            // The Keychain can outlive the app, so a lone Keychain marker means the app was
            // deleted (or its files were lost), not that this is a first install.
            let lost = [keychain, database, defaults].contains { $0 != nil }
            let fresh = Marker(token: UUID().uuidString, installs: [install])
            write(fresh)
            ProbeLog.shared.set("20-persistence", "Data survives updates", lost ? .fail : .waiting, lost
                ? "Earlier files are gone. Was the app deleted before installing?"
                : "Marker saved. Install an update over this app to test.")
            return
        }
        let missing = [("Keychain", keychain), ("database", database), ("preferences", defaults)]
            .filter { $0.1 != marker.token }.map(\.0)
        if let last = marker.installs.last, last.build != install.build || last.signed != install.signed {
            marker.installs.append(install)
            write(marker)
        }
        let updates = marker.installs.count - 1
        // A new signature on the same build is a re-sign rather than an update.
        let resigns = zip(marker.installs, marker.installs.dropFirst())
            .filter { $0.build == $1.build && $0.signed != $1.signed }.count
        if !missing.isEmpty {
            ProbeLog.shared.set("20-persistence", "Data survives updates", .fail, "Lost: \(missing.joined(separator: ", ")).")
        } else if updates == 0 {
            ProbeLog.shared.set("20-persistence", "Data survives updates", .waiting,
                                "Files, database, preferences and Keychain intact. Install an update over this app to test.")
        } else {
            ProbeLog.shared.set("20-persistence", "Data survives updates", .pass,
                                "Everything intact after \(updates) reinstall(s), \(resigns) of them re-signs of the same build.")
        }
    }

    private static func write(_ marker: Marker) {
        if let data = try? JSONEncoder().encode(marker) {
            try? data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
        UserDefaults.standard.set(marker.token, forKey: defaultsKey)
        _ = writeDatabase("token", marker.token)
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: account]
        SecItemDelete(base as CFDictionary)
        SecItemAdd(base.merging([kSecValueData as String: Data(marker.token.utf8),
                                 kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]) { $1 } as CFDictionary, nil)
    }

    static func readKeychain() -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: account,
                                kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    /// Also used by the locked-screen test: can SQLite commit while the phone is locked?
    static func writeDatabase(_ key: String, _ value: String) -> Bool {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FILEPROTECTION_COMPLETEUNTILFIRSTUSERAUTHENTICATION
        guard sqlite3_open_v2(dbURL.path, &db, flags, nil) == SQLITE_OK else { sqlite3_close(db); return false }
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, "CREATE TABLE IF NOT EXISTS kv(k TEXT PRIMARY KEY, v TEXT)", nil, nil, nil) == SQLITE_OK else { return false }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT INTO kv VALUES(?1,?2) ON CONFLICT(k) DO UPDATE SET v=?2", -1, &st, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(st) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(st, 1, key, -1, transient)
        sqlite3_bind_text(st, 2, value, -1, transient)
        return sqlite3_step(st) == SQLITE_DONE
    }

    private static func databaseToken(_ url: URL) -> String? {
        var db: OpaquePointer?
        guard FileManager.default.fileExists(atPath: url.path),
              sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { sqlite3_close(db); return nil }
        defer { sqlite3_close(db) }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT v FROM kv WHERE k='token'", -1, &st, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(st) }
        guard sqlite3_step(st) == SQLITE_ROW, let c = sqlite3_column_text(st, 0) else { return nil }
        return String(cString: c)
    }
}
