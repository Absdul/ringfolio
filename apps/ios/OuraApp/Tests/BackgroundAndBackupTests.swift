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
}
