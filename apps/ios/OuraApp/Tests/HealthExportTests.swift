import HealthKit
import XCTest
@testable import OuraApp

/// Behaves like Health: one entry per id, and a lower or equal version never wins.
private final class FakeHealth: HealthSink {
    struct Failure: Error {}
    var entries: [String: (item: HealthItem, version: Int64)] = [:]
    var blocked: Set<String> = []
    var failAfter: Int?
    var locked = false
    var saves = 0

    func canWrite(_ type: String) -> Bool { !blocked.contains(type) }
    func save(_ batch: [(HealthItem, Int64)]) async throws {
        for (item, version) in batch {
            if let left = failAfter { if left == 0 { throw Failure() }; failAfter = left - 1 }
            saves += 1
            if let old = entries[item.id], old.version >= version { continue }
            entries[item.id] = (item, version)
        }
    }
    func delete(_ entry: HealthEntry) async throws { entries[entry.id] = nil }
    func existing() async throws -> [HealthEntry] {
        if locked { throw Failure() }
        return entries.map { HealthEntry(id: $0.key, type: $0.value.item.type, version: $0.value.version) }
    }
}

final class HealthExportTests: XCTestCase {
    private var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: dir) }

    private func sync(_ health: FakeHealth, ledger: String = "ledger.db") throws -> HealthSync {
        HealthSync(ledger: try HealthLedger(url: dir.appendingPathComponent(ledger)), sink: health)
    }
    private func hr(_ n: Int64, _ value: Double = 60) -> HealthItem {
        HealthItem(id: "hr.\(n)", type: "heart_rate", start: n * 60, end: n * 60, value: value, source: "measured")
    }
    private func stage(_ start: Int64, _ end: Int64, _ type: String) -> HealthItem {
        HealthItem(id: "sleep.1.\(start)", type: type, start: start, end: end, value: 0, source: "estimated", group: "sleep.1")
    }

    func testExportingTwiceWritesOnce() async throws {
        let health = FakeHealth(), s = try sync(health)
        let payload = HealthPayload(items: (0..<900).map { hr($0) })
        let first = try await s.export(payload)
        let second = try await s.export(payload)
        XCTAssertEqual(first.saved, 900)
        XCTAssertEqual(second, .init())
        XCTAssertEqual(health.entries.count, 900)
    }

    func testACorrectionReplacesTheOldEntryEvenInTheSameSecond() async throws {
        let health = FakeHealth(), s = try sync(health), now = Date(timeIntervalSince1970: 1_790_000_000)
        _ = try await s.export(HealthPayload(items: [hr(1, 60)]), now: now)
        _ = try await s.export(HealthPayload(items: [hr(1, 72)]), now: now)
        XCTAssertEqual(health.entries.count, 1)
        XCTAssertEqual(health.entries["hr.1"]?.item.value, 72)
        // a phone clock set backwards must not make a correction lose
        _ = try await s.export(HealthPayload(items: [hr(1, 75)]), now: now.addingTimeInterval(-90_000))
        XCTAssertEqual(health.entries["hr.1"]?.item.value, 75)
    }

    func testAnInterruptedExportFinishesWithoutDuplicates() async throws {
        let health = FakeHealth(), s = try sync(health)
        let payload = HealthPayload(items: (0..<1000).map { hr($0) })
        health.failAfter = 650
        do { _ = try await s.export(payload); XCTFail("expected the interruption") } catch {}
        health.failAfter = nil
        // a relaunch opens the same record again
        _ = try await sync(health).export(payload)
        XCTAssertEqual(health.entries.count, 1000)
        XCTAssertLessThan(health.saves, 1700, "finished batches are not sent again")
    }

    func testRestagedNightLeavesNoOldSegments() async throws {
        let health = FakeHealth(), s = try sync(health)
        _ = try await s.export(HealthPayload(items: [stage(0, 300, "sleep_core"), stage(300, 600, "sleep_deep"), hr(1)], groups: ["sleep.1"]))
        let out = try await s.export(HealthPayload(items: [stage(0, 600, "sleep_core")], groups: ["sleep.1"]))
        XCTAssertEqual(out, .init(saved: 1, deleted: 1))
        XCTAssertEqual(Set(health.entries.keys), ["sleep.1.0", "hr.1"])
        XCTAssertEqual(health.entries["sleep.1.0"]?.item.end, 600)
    }

    func testMissingLocalDataNeverDeletesHistory() async throws {
        let health = FakeHealth(), s = try sync(health)
        _ = try await s.export(HealthPayload(items: [hr(1), stage(0, 300, "sleep_core")], groups: ["sleep.1"]))
        let out = try await s.export(HealthPayload())
        XCTAssertEqual(out, .init())
        XCTAssertEqual(health.entries.count, 2)
    }

    func testALostRecordStillDoesNotDuplicateAndIsRefilled() async throws {
        let health = FakeHealth()
        let old = HealthPayload(items: [hr(1), stage(0, 300, "sleep_core"), stage(300, 600, "sleep_deep")], groups: ["sleep.1"])
        _ = try await sync(health).export(old)
        // the record is gone and the night has been re-staged since
        let fresh = try sync(health, ledger: "new.db")
        health.locked = true
        do { _ = try await fresh.export(old); XCTFail("must wait until Health can be read") } catch {}
        health.locked = false
        _ = try await fresh.export(HealthPayload(items: [hr(1, 61), stage(0, 600, "sleep_core")], groups: ["sleep.1"]))
        XCTAssertEqual(Set(health.entries.keys), ["hr.1", "sleep.1.0"])
        XCTAssertEqual(health.entries["hr.1"]?.item.value, 61)
    }

    func testDismissedWorkoutIsRemovedAndCanComeBack() async throws {
        let health = FakeHealth(), s = try sync(health)
        let w = HealthItem(id: "workout.w1", type: "workout", start: 0, end: 1800, value: 200, source: "estimated", kind: "running")
        _ = try await s.export(HealthPayload(items: [w]))
        _ = try await s.export(HealthPayload(remove: ["workout.w1"]))
        XCTAssertTrue(health.entries.isEmpty)
        let again = try await s.export(HealthPayload(remove: ["workout.w1"]))
        XCTAssertEqual(again, .init())
        _ = try await s.export(HealthPayload(items: [w]))
        XCTAssertEqual(health.entries.count, 1)
    }

    func testTypesSwitchedOffAreSentOnceAllowed() async throws {
        let health = FakeHealth(), s = try sync(health)
        health.blocked = ["heart_rate"]
        let off = try await s.export(HealthPayload(items: [hr(1)]))
        XCTAssertEqual(off, .init(skipped: 1))
        health.blocked = []
        let on = try await s.export(HealthPayload(items: [hr(1)]))
        XCTAssertEqual(on.saved, 1)
    }

    func testEveryItemBecomesAMatchingHealthObject() throws {
        let sdnn = try XCTUnwrap(HKObjectType.quantityType(forIdentifier: .heartRateVariabilitySDNN))
        XCTAssertFalse(HealthExport.shareTypes.contains(sdnn), "RMSSD must never be written as SDNN")
        for type in HealthKitSink.quantityNames + ["sleep_deep", "sleep_core", "sleep_rem", "sleep_awake"] {
            let item = HealthItem(id: "x", type: type, start: 100, end: 160, value: 0.5, source: "measured")
            guard let sample = HealthKitSink.sample(item, version: 1_790_000_000) else {
                XCTAssertEqual(type, "hrv_rmssd", "\(type) has no Health type")
                XCTAssertNil(HealthExport.ringHRVType)
                continue
            }
            XCTAssertEqual(sample.metadata?[HKMetadataKeySyncIdentifier] as? String, "ringfolio.x")
            XCTAssertEqual((sample.metadata?[HKMetadataKeySyncVersion] as? NSNumber)?.int64Value, 1_790_000_000)
            XCTAssertNotEqual(sample.sampleType, sdnn)
        }
        XCTAssertNil(HealthKitSink.sample(HealthItem(id: "x", type: "skin_temp", start: 0, end: 1, value: 34, source: "measured"), version: 1))
    }

    func testCoreErrorsAreNotReadAsAnEmptyExport() throws {
        let box = try JSONDecoder().decode(HealthPayloadBox.self, from: Data(#"{"error":"no decoded events"}"#.utf8))
        XCTAssertEqual(box.payload.error, "no decoded events")
        XCTAssertThrowsError(try JSONDecoder().decode(HealthPayloadBox.self, from: Data("{}".utf8)))
    }
}
