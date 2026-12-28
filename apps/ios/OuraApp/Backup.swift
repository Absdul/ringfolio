import CommonCrypto
import CryptoKit
import Foundation

/// Local safety copies, and a passphrase-locked file that can rebuild everything on a new
/// phone, including the ring key, which cannot be read back from the ring.
enum Backup {
    struct Failure: LocalizedError { let errorDescription: String?; init(_ s: String) { errorDescription = s } }
    struct Archive: Codable {
        var version = 1
        var created = Date()
        var files: [String: Data] = [:]
        var ringKey: String?
        var ringSerial: String?
    }

    /// Where the ring key lives. Tests swap this so they never touch a real key.
    struct KeyStore {
        var load: () -> String?
        var save: (String) -> Bool
        static let keychain = KeyStore(load: { Keychain.loadKey() }, save: { Keychain.saveKey($0) })
    }
    static var keys = KeyStore.keychain

    private static let magic = Data("RINGFOLIO1".utf8)
    static let minimumPassphrase = 10
    /// Files beside the database that hold decisions and cannot be rebuilt from the ring.
    private static let companions = ["workouts.json", "profile.json"]
    private static var home: URL { DB.url.deletingLastPathComponent() }
    static var directory: URL {
        let d = home.appendingPathComponent("Backups", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    // MARK: automatic copies

    /// Called at launch, before the new version touches the database.
    static func beforeUpgrade() {
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let last = UserDefaults.standard.string(forKey: "backup.build")
        guard last != build else { return }
        if last != nil, !snapshot("upgrade-\(build)", keep: 2) { return }   // try again next launch
        UserDefaults.standard.set(build, forKey: "backup.build")
    }

    static func daily() {
        let last = UserDefaults.standard.double(forKey: "backup.daily")
        guard Date().timeIntervalSince1970 - last > 86_400 else { return }
        Task.detached(priority: .utility) {
            let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyyMMdd"
            if snapshot("daily-\(f.string(from: Date()))", keep: 3) {
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "backup.daily")
            }
        }
    }

    /// The key stays in the Keychain; these copies hold data only.
    @discardableResult
    static func snapshot(_ name: String, keep: Int) -> Bool {
        guard FileManager.default.fileExists(atPath: DB.url.path) else { return true }
        let fm = FileManager.default, dir = directory.appendingPathComponent(name, isDirectory: true)
        let partial = directory.appendingPathComponent(name + ".partial", isDirectory: true)
        do {
            try? fm.removeItem(at: partial)
            try fm.createDirectory(at: partial, withIntermediateDirectories: true)
            _ = try backupDatabase(dbPath: DB.url.path, destPath: partial.appendingPathComponent("oura.db").path)
            for file in companions where fm.fileExists(atPath: home.appendingPathComponent(file).path) {
                try fm.copyItem(at: home.appendingPathComponent(file), to: partial.appendingPathComponent(file))
            }
            try? fm.removeItem(at: dir)
            try fm.moveItem(at: partial, to: dir)
        } catch {
            try? fm.removeItem(at: partial)
            dlog("backup", "failed: \((error as NSError).domain) \((error as NSError).code)")
            return false
        }
        // Prune only once the new copy is complete.
        let prefix = String(name.prefix { $0 != "-" }) + "-"
        let old = ((try? fm.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { $0.hasPrefix(prefix) && !$0.hasSuffix(".partial") }.sorted().dropLast(keep)
        old.forEach { try? fm.removeItem(at: directory.appendingPathComponent($0)) }
        return true
    }

    static func snapshots() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { !$0.hasSuffix(".partial") }.sorted().reversed()
    }

    /// Goes back to an automatic copy. The copy itself is kept.
    static func restoreSnapshot(_ name: String) throws -> String {
        let dir = directory.appendingPathComponent(name, isDirectory: true)
        let staged = home.appendingPathComponent("restore-candidate.db")
        defer { for s in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: staged.path + s) } }
        try? FileManager.default.removeItem(at: staged)
        try FileManager.default.copyItem(at: dir.appendingPathComponent("oura.db"), to: staged)
        var files: [String: Data] = [:]
        for f in companions { files[f] = try? Data(contentsOf: dir.appendingPathComponent(f)) }
        try install(staged, companions: files)
        return "Restored. The next sync continues where that copy stopped."
    }

    // MARK: encrypted export

    static func export(passphrase: String) throws -> URL {
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".db")
        defer { try? FileManager.default.removeItem(at: staging) }
        var archive = Archive(ringKey: keys.load(), ringSerial: UserDefaults.standard.string(forKey: "ring.serial"))
        if FileManager.default.fileExists(atPath: DB.url.path) {
            _ = try backupDatabase(dbPath: DB.url.path, destPath: staging.path)
            archive.files["oura.db"] = try Data(contentsOf: staging)
        }
        for file in companions { archive.files[file] = try? Data(contentsOf: home.appendingPathComponent(file)) }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("Ringfolio \(f.string(from: Date())).ringfolio-backup")
        try seal(archive, passphrase: passphrase).write(to: out, options: [.atomic, .completeFileProtection])
        return out
    }

    /// Opens a finished backup again from where it was saved. Returns whether it holds the
    /// ring key in use, and only then counts the key as backed up.
    static func verify(_ url: URL, passphrase: String, defaults: UserDefaults = .standard) throws -> Bool {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let archive = try open(Data(contentsOf: url), passphrase: passphrase)
        guard let key = keys.load() else { return false }
        guard archive.ringKey == key else { throw Failure("That backup doesn’t contain your current ring key. Create a new one.") }
        KeyBackup.markDone(key, defaults)
        return true
    }

    static func seal(_ archive: Archive, passphrase: String, rounds: UInt32 = 600_000) throws -> Data {
        guard passphrase.count >= minimumPassphrase else { throw Failure("Use at least \(minimumPassphrase) characters.") }
        let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
        let packed = try (encoder.encode(archive) as NSData).compressed(using: .lzfse) as Data
        var salt = Data(count: 16)
        guard salt.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }) == errSecSuccess
        else { throw Failure("This iPhone couldn’t create a secure key.") }
        var header = magic + salt
        withUnsafeBytes(of: rounds.littleEndian) { header.append(contentsOf: $0) }
        let box = try AES.GCM.seal(packed, using: key(passphrase, salt, rounds), authenticating: header)
        return header + box.combined!
    }

    static func open(_ data: Data, passphrase: String) throws -> Archive {
        let data = Data(data), size = magic.count + 20
        guard data.count > size, data.prefix(magic.count) == magic else { throw Failure("That isn’t a Ringfolio backup.") }
        let header = data.prefix(size)
        let salt = Data(header[magic.count..<magic.count + 16])
        let rounds = header.suffix(4).reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        guard (1...10_000_000).contains(rounds) else { throw Failure("That backup is damaged.") }
        guard let box = try? AES.GCM.SealedBox(combined: data.dropFirst(size)),
              let packed = try? AES.GCM.open(box, using: key(passphrase, salt, rounds), authenticating: header)
        else { throw Failure("Wrong passphrase, or the backup is damaged.") }
        let archive = try PropertyListDecoder().decode(Archive.self, from: (packed as NSData).decompressed(using: .lzfse) as Data)
        guard archive.version == 1 else { throw Failure("This backup needs a newer version of the app.") }
        return archive
    }

    private static func key(_ passphrase: String, _ salt: Data, _ rounds: UInt32) throws -> SymmetricKey {
        var out = [UInt8](repeating: 0, count: 32)
        let secret = Array(passphrase.precomposedStringWithCanonicalMapping.utf8CString)
        let status = CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), secret, secret.count - 1, Array(salt), salt.count,
                                          CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), rounds, &out, out.count)
        guard status == kCCSuccess else { throw Failure("This iPhone couldn’t create a secure key.") }
        return SymmetricKey(data: out)
    }

    // MARK: restore

    /// Replaces local data only after the backup has been opened and checked, and puts the
    /// old files back if anything fails. Returns a sentence for the person.
    static func restore(_ archive: Archive) throws -> String {
        guard let database = archive.files["oura.db"] else {
            guard adoptKey(archive) else { throw Failure("That backup contains no ring data.") }
            return "Restored the ring key. The backup had no ring data."
        }
        let staged = home.appendingPathComponent("restore-candidate.db")
        defer { for s in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: staged.path + s) } }
        try database.write(to: staged, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try install(staged, companions: archive.files.filter { companions.contains($0.key) })
        // Always try the key: on a new phone the backup holds the only copy.
        let hadKey = keys.load() != nil
        let matches = adoptKey(archive)
        if hadKey, !matches { return "Restored. This iPhone kept its current ring key." }
        if archive.ringKey != nil, !matches {
            return "Restored your data, but the ring key couldn’t be saved. Keep this backup and restore it again."
        }
        return "Restored. The next sync continues where the backup stopped."
    }

    /// The key already here may be newer than the backup's (each ring reset makes a new
    /// one), so it is never replaced. Returns true if the stored key now matches the backup.
    private static func adoptKey(_ archive: Archive) -> Bool {
        guard let key = archive.ringKey else { return false }
        if let current = keys.load() { return current == key }
        guard keys.save(key) else { return false }
        if let serial = archive.ringSerial { UserDefaults.standard.set(serial, forKey: "ring.serial") }
        return true
    }

    static func install(_ staged: URL, companions files: [String: Data] = [:]) throws {
        guard let verdict = try? databaseIntegrity(dbPath: staged.path), verdict.lowercased().contains("ok")
        else { throw Failure("That file isn’t a healthy ring database. Nothing changed.") }
        let fm = FileManager.default
        let aside = home.appendingPathComponent("before-restore", isDirectory: true)
        try? fm.removeItem(at: aside)
        try fm.createDirectory(at: aside, withIntermediateDirectories: true)
        let names = ["oura.db", "oura.db-wal", "oura.db-shm"] + files.keys
        var moved: [String] = []
        do {
            for name in names where fm.fileExists(atPath: home.appendingPathComponent(name).path) {
                try fm.moveItem(at: home.appendingPathComponent(name), to: aside.appendingPathComponent(name))
                moved.append(name)
            }
            try fm.moveItem(at: staged, to: DB.url)
            for (name, data) in files {
                try data.write(to: home.appendingPathComponent(name), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            }
        } catch {
            for name in names { try? fm.removeItem(at: home.appendingPathComponent(name)) }
            for name in moved { try? fm.moveItem(at: aside.appendingPathComponent(name), to: home.appendingPathComponent(name)) }
            throw Failure("Restore didn’t finish, so your previous data was put back.")
        }
        try? fm.removeItem(at: aside)
        SummaryCache.clear()
    }
}
