import CoreBluetooth
import XCTest
@testable import OuraApp

/// Key custody around pairing. All keys here are made up.
final class PairingTests: XCTestCase {
    private final class Box { var current: String?; var pending: String?; var refuses = false; var forgets = false }
    private let made = String(repeating: "5c", count: 16)

    private func vault(_ b: Box) -> RingKeyVault {
        RingKeyVault(load: { b.forgets ? nil : b.current }, save: { if b.refuses { return false }; b.current = $0; return true },
                     loadPending: { b.forgets ? nil : b.pending }, savePending: { if b.refuses { return false }; b.pending = $0; return true },
                     clearPending: { b.pending = nil })
    }

    func testTheKeyIsStoredBeforeTheRingHearsOfIt() throws {
        let b = Box(), got = try XCTUnwrap(vault(b).prepare { self.made })
        XCTAssertEqual(got.key, made)
        XCTAssertFalse(got.mayBeInstalled)
        XCTAssertEqual(b.pending, made)
        XCTAssertNil(b.current)
    }

    func testPairingStopsIfTheKeyCannotBeKept() {
        let refuses = Box(), forgets = Box()
        refuses.refuses = true; forgets.forgets = true
        XCTAssertNil(vault(refuses).prepare { self.made })
        XCTAssertNil(vault(forgets).prepare { self.made })
        XCTAssertNil(vault(Box()).prepare { nil })
        XCTAssertNil(vault(Box()).prepare { "short" })
    }

    func testAnInterruptedPairingContinuesWithTheSameKey() throws {
        let b = Box()
        _ = vault(b).prepare { self.made }
        let again = try XCTUnwrap(vault(b).prepare { XCTFail("must not make a second key"); return nil })
        XCTAssertEqual(again.key, made)
        XCTAssertTrue(again.mayBeInstalled)
    }

    func testTheSpareCopyStaysUntilTheMainOneIsSafe() {
        let b = Box()
        b.pending = made; b.refuses = true
        XCTAssertFalse(vault(b).commit(made))
        XCTAssertEqual(b.pending, made)
        b.refuses = false
        XCTAssertTrue(vault(b).commit(made))
        XCTAssertEqual(b.current, made)
        XCTAssertNil(b.pending)
    }

    func testNewKeysAreRandomAndWellFormed() {
        let keys = Set((0..<50).compactMap { _ in RingKeyVault.random() })
        XCTAssertEqual(keys.count, 50)
        XCTAssertTrue(keys.allSatisfy(RingKeyVault.isValid))
    }

    func testAKeyOnlyBackupIsCheckedAndRestoresTheKey() throws {
        let b = Box(), d = try XCTUnwrap(UserDefaults(suiteName: "pairing-test"))
        b.current = made
        Backup.keys = .init(load: { b.current }, save: { b.current = $0; return true })
        defer { Backup.keys = .keychain; d.removePersistentDomain(forName: "pairing-test") }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("key-only.ringfolio-backup")
        defer { try? FileManager.default.removeItem(at: url) }
        try Backup.seal(.init(ringKey: made, ringSerial: "SIM-1"), passphrase: "correct horse").write(to: url)

        XCTAssertFalse(KeyBackup.isDone(made, d))
        XCTAssertThrowsError(try Backup.verify(url, passphrase: "wrong horse!", defaults: d))
        XCTAssertFalse(KeyBackup.isDone(made, d))
        XCTAssertTrue(try Backup.verify(url, passphrase: "correct horse", defaults: d))
        XCTAssertTrue(KeyBackup.isDone(made, d))
        XCTAssertFalse(d.dictionaryRepresentation().values.contains { "\($0)".contains(made) }, "only a fingerprint is kept")

        // An old backup does not count for a newer key.
        b.current = String(repeating: "77", count: 16)
        XCTAssertThrowsError(try Backup.verify(url, passphrase: "correct horse", defaults: d))
        XCTAssertFalse(KeyBackup.isDone(b.current, d))

        b.current = nil   // a new phone
        XCTAssertTrue(try Backup.restore(Backup.open(Data(contentsOf: url), passphrase: "correct horse")).contains("ring key"))
        XCTAssertEqual(b.current, made)
    }

    func testProblemsAreExplained() {
        XCTAssertEqual(PairingProblem(SyncError.Failed("auth: set_auth_key status 0x01 — is the ring factory-reset?")), .refused)
        XCTAssertEqual(PairingProblem(CBError(.peerRemovedPairingInformation)), .staleBond)
        XCTAssertEqual(PairingProblem(CBATTError(.insufficientEncryption)), .staleBond)
        XCTAssertEqual(PairingProblem(BLEError.poweredOff), .bluetoothOff)
        XCTAssertEqual(PairingProblem(BLEError.disconnected), .other)
        XCTAssertEqual(PairingProblem(BLEError.timedOut(stage: "x")), .unreachable)
    }
}
