import SQLite3
import XCTest
@testable import OuraApp

final class BackgroundAndBackupTests: XCTestCase {
    func testSyncSpacingBacksOffAndRespectsALowBattery() {
        XCTAssertEqual(SyncSchedule.delay(failures: 0, battery: 80), 15 * 60)
        XCTAssertEqual(SyncSchedule.delay(failures: 1, battery: 80), 30 * 60)
        XCTAssertEqual(SyncSchedule.delay(failures: 50, battery: nil), 2 * 3600)
        XCTAssertEqual(SyncSchedule.delay(failures: 0, battery: 10), 3600)
    }

    func testBackupNeedsTheRightPassphraseAndDetectsDamage() throws {
        let archive = Backup.Archive(files: ["oura.db": Data("made-up".utf8)], ringKey: String(repeating: "a1", count: 16), ringSerial: "SIM")
        var sealed = try Backup.seal(archive, passphrase: "correct horse", rounds: 1000)
        XCTAssertNil(sealed.range(of: Data(archive.ringKey!.utf8)), "the key must not be readable in the file")
        let opened = try Backup.open(sealed, passphrase: "correct horse")
        XCTAssertEqual(opened.files, archive.files)
        XCTAssertEqual(opened.ringKey, archive.ringKey)
        XCTAssertThrowsError(try Backup.open(sealed, passphrase: "wrong horse!"))
        sealed[sealed.count - 1] ^= 1
        XCTAssertThrowsError(try Backup.open(sealed, passphrase: "correct horse"))
        XCTAssertThrowsError(try Backup.open(Data("hello".utf8), passphrase: "correct horse"))
        XCTAssertThrowsError(try Backup.seal(archive, passphrase: "short", rounds: 1000))
    }

    func testABadRestoreChangesNothing() throws {
        let home = DB.url.deletingLastPathComponent(), marker = home.appendingPathComponent("workouts.json")
        try Data(#"{"version":1,"workouts":[]}"#.utf8).write(to: marker)
        defer { try? FileManager.default.removeItem(at: marker) }
        let bad = home.appendingPathComponent("bad.db")
        try Data("not a database".utf8).write(to: bad)
        defer { try? FileManager.default.removeItem(at: bad) }
        let existed = FileManager.default.fileExists(atPath: DB.url.path)
        XCTAssertThrowsError(try Backup.install(bad, companions: ["workouts.json": Data("x".utf8)]))
        XCTAssertEqual(try Data(contentsOf: marker), Data(#"{"version":1,"workouts":[]}"#.utf8))
        XCTAssertEqual(FileManager.default.fileExists(atPath: DB.url.path), existed)
    }

    func testSummaryReadsWorkoutsAndScoresFromTheCore() throws {
        let json = #"{"workouts":[{"id":"w1","status":"review","kind":"workout","suggestion":"cycling","start_unix":1790000000,"end_unix":1790001800,"duration_min":30,"intensity":"vigorous","active_kcal":200}],"scores":{"date":"2026-09-21","readiness":{"score":null,"status":"learning","nights":1,"nights_needed":3},"activity":{"score":80,"status":"ready","components":[{"key":"goal","score":80,"weight":1,"detail":{}}]}}}"#
        let s = try JSONDecoder().decode(Summary.self, from: Data(json.utf8))
        XCTAssertEqual(s.detected.first?.needsReview, true)
        XCTAssertEqual(s.scores?.activity?.components?.first?.title, "Daily goal")
        XCTAssertNil(s.scores?.readiness?.score)
        let restored = try JSONDecoder().decode(Summary.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(restored.detected, s.detected)
    }

    // MARK: whole backup and restore, with made-up data

    private func sql(_ statement: String, at url: URL = DB.url) throws -> [String] {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        var out: [String] = []
        let ok = withUnsafeMutablePointer(to: &out) { p in
            sqlite3_exec(db, statement, { ctx, n, values, _ in
                if n > 0, let v = values?[0] { ctx!.assumingMemoryBound(to: [String].self).pointee.append(String(cString: v)) }
                return 0
            }, p, nil)
        }
        guard ok == SQLITE_OK else { throw Backup.Failure(String(cString: sqlite3_errmsg(db))) }
        return out
    }
    private var home: URL { DB.url.deletingLastPathComponent() }
    private func wipe() {
        for f in ["oura.db", "oura.db-wal", "oura.db-shm", "workouts.json", "profile.json", "before-restore", "Backups"] {
            try? FileManager.default.removeItem(at: home.appendingPathComponent(f))
        }
        UserDefaults.standard.removeObject(forKey: "ring.serial")
    }
    private func write(_ name: String, _ text: String) throws { try Data(text.utf8).write(to: home.appendingPathComponent(name)) }
    private func read(_ name: String) -> String? {
        (try? Data(contentsOf: home.appendingPathComponent(name))).map { String(decoding: $0, as: UTF8.self) }
    }
    /// Swaps in a stand-in for the Keychain and starts from an empty app.
    private func sandbox(key: String?) -> () -> String? {
        final class Box { var key: String?; init(_ k: String?) { key = k } }
        let box = Box(key)
        Backup.keys = .init(load: { box.key }, save: { box.key = $0; return true })
        wipe()
        addTeardownBlock { [self] in wipe(); Backup.keys = .keychain }
        return { box.key }
    }
    private let madeUpKey = String(repeating: "5c", count: 16)

    func testBackupRebuildsEverythingOnANewPhone() throws {
        _ = sandbox(key: madeUpKey)
        _ = try sql("PRAGMA journal_mode=WAL; CREATE TABLE t(v TEXT); INSERT INTO t VALUES('first'),('second')")
        try write("workouts.json", "decisions"); try write("profile.json", "profile")
        UserDefaults.standard.set("SIM-1", forKey: "ring.serial")
        let file = try Backup.export(passphrase: "correct horse")
        defer { try? FileManager.default.removeItem(at: file) }
        let data = try Data(contentsOf: file)
        for secret in [madeUpKey, "decisions", "first"] { XCTAssertNil(data.range(of: Data(secret.utf8))) }

        let key = sandbox(key: nil)   // a new phone: nothing here
        XCTAssertFalse(FileManager.default.fileExists(atPath: DB.url.path))
        let text = try Backup.restore(Backup.open(data, passphrase: "correct horse"))
        XCTAssertTrue(text.hasPrefix("Restored"))
        XCTAssertEqual(try sql("SELECT v FROM t ORDER BY v"), ["first", "second"])
        XCTAssertEqual(read("workouts.json"), "decisions")
        XCTAssertEqual(read("profile.json"), "profile")
        XCTAssertEqual(key(), madeUpKey)
        XCTAssertEqual(UserDefaults.standard.string(forKey: "ring.serial"), "SIM-1")
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent("restore-candidate.db").path))
    }

    func testRestoreNeverReplacesANewerRingKey() throws {
        _ = sandbox(key: madeUpKey)
        _ = try sql("CREATE TABLE t(v TEXT)")
        let file = try Backup.export(passphrase: "correct horse")
        defer { try? FileManager.default.removeItem(at: file) }
        let newer = String(repeating: "77", count: 16), key = sandbox(key: newer)
        let text = try Backup.restore(Backup.open(Data(contentsOf: file), passphrase: "correct horse"))
        XCTAssertEqual(key(), newer)
        XCTAssertTrue(text.contains("kept its current ring key"))
    }

    func testAKeyThatCannotBeSavedIsReported() throws {
        _ = sandbox(key: madeUpKey)
        _ = try sql("CREATE TABLE t(v TEXT)")
        let file = try Backup.export(passphrase: "correct horse")
        defer { try? FileManager.default.removeItem(at: file) }
        _ = sandbox(key: nil)
        Backup.keys = .init(load: { nil }, save: { _ in false })
        let text = try Backup.restore(Backup.open(Data(contentsOf: file), passphrase: "correct horse"))
        XCTAssertTrue(text.contains("couldn’t be saved"))
    }

    func testAnInterruptedRestorePutsEverythingBack() throws {
        _ = sandbox(key: nil)
        _ = try sql("CREATE TABLE t(v TEXT); INSERT INTO t VALUES('current')")
        try write("workouts.json", "current")
        let other = home.appendingPathComponent("other.db")
        defer { try? FileManager.default.removeItem(at: other) }
        _ = try sql("CREATE TABLE t(v TEXT); INSERT INTO t VALUES('incoming')", at: other)
        // the second file cannot be written, after the database has already been swapped
        XCTAssertThrowsError(try Backup.install(other, companions: ["missing-folder/x.json": Data("x".utf8)]))
        XCTAssertEqual(try sql("SELECT v FROM t"), ["current"])
        XCTAssertEqual(read("workouts.json"), "current")
    }

    func testAutomaticCopiesCanBeRestoredAndOldOnesAreRemoved() throws {
        _ = sandbox(key: nil)
        _ = try sql("PRAGMA journal_mode=WAL; CREATE TABLE t(v TEXT); INSERT INTO t VALUES('before')")
        try write("workouts.json", "before")
        XCTAssertTrue(Backup.snapshot("upgrade-2", keep: 2))
        _ = try sql("UPDATE t SET v='after'")
        try write("workouts.json", "after")
        for day in ["20261201", "20261202", "20261203", "20261204"] { XCTAssertTrue(Backup.snapshot("daily-\(day)", keep: 3)) }
        XCTAssertEqual(Backup.snapshots(), ["upgrade-2", "daily-20261204", "daily-20261203", "daily-20261202"])
        XCTAssertTrue(try Backup.restoreSnapshot("upgrade-2").hasPrefix("Restored"))
        XCTAssertEqual(try sql("SELECT v FROM t"), ["before"])
        XCTAssertEqual(read("workouts.json"), "before")
        XCTAssertTrue(Backup.snapshots().contains("upgrade-2"))
        XCTAssertThrowsError(try Backup.restoreSnapshot("no-such-copy"))
        XCTAssertEqual(try sql("SELECT v FROM t"), ["before"])
    }

    // MARK: Apple's accessory picker

    /// iOS ends the app if the picker asks for a service Info.plist does not list.
    @MainActor func testPickerServiceIsDeclared() throws {
        let info = try XCTUnwrap(Bundle.main.infoDictionary)
        XCTAssertEqual(info["NSAccessorySetupKitSupports"] as? [String], ["Bluetooth"])
        XCTAssertEqual(info["NSAccessorySetupBluetoothServices"] as? [String], [RingUUID.service.uuidString])
        // The ring's advert carries this too; without it the picker finds nothing.
        XCTAssertEqual(info["NSAccessorySetupBluetoothCompanyIdentifiers"] as? [String], ["0x02B2"])
        XCTAssertGreaterThan(RingPicker.productImage().size.width, 0)
    }

    func testARingFoundEarlierIsHandedOverOnce() throws {
        let d = try XCTUnwrap(UserDefaults(suiteName: "picker-test"))
        defer { d.removePersistentDomain(forName: "picker-test") }
        XCTAssertNil(RingPicker.earlierRing(d))
        let id = UUID()
        d.set(id.uuidString, forKey: "capability.ble.peripheral")
        XCTAssertEqual(RingPicker.earlierRing(d), id)
        d.set(true, forKey: "ring.picker.handover.tried")
        XCTAssertNil(RingPicker.earlierRing(d))
    }

    /// Without a chosen ring, nothing automatic may open the picker or start Bluetooth.
    @MainActor func testAutomaticSyncNeverOpensThePicker() async {
        RingSync.shared.forgetPeripheral()
        let report = await RingSync.shared.run(keyHex: madeUpKey, maxAttempts: 1, source: "automatic")
        XCTAssertNil(report)
        XCTAssertFalse(RingSync.shared.busy)
    }
}
