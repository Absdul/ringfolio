import XCTest
@testable import OuraApp

final class SensorTests: XCTestCase {
    private func found(_ modes: [UInt8: UInt8?]) -> [SensorState.Sensor] {
        modes.sorted { $0.key < $1.key }.map { .init(id: $0.key, name: "Sensor \($0.key)", mode: $0.value) }
    }

    func testSensorsThatAreOffAreTurnedOnUnlessUnwanted() {
        var s = SensorState()
        let ring = found([2: 1, 3: 0, 4: 0, 8: nil, 11: 0, 13: 1, 9: 3])
        XCTAssertEqual(s.changes(for: ring).on, [3, 4, 11])
        XCTAssertEqual(s.changes(for: ring).off, [])
        s.unwanted = [4, 13, 8]
        XCTAssertEqual(s.changes(for: ring).on, [3, 11])
        XCTAssertEqual(s.changes(for: ring).off, [13])
    }

    func testBackgroundSyncsCheckOnlyEveryFewHours() {
        let now = Date()
        var s = SensorState()
        XCTAssertTrue(s.isDue(source: "background", now: now))
        s.checked = now.addingTimeInterval(-600)
        XCTAssertFalse(s.isDue(source: "background", now: now))
        XCTAssertTrue(s.isDue(source: "manual", now: now))
        s.checked = now.addingTimeInterval(-4 * 3600)
        XCTAssertTrue(s.isDue(source: "background", now: now))
    }

    func testTheReportHasCountsAndGapsAndSurvivesStorage() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000), start = now.addingTimeInterval(-86_400)
        var s = SensorState()
        s.sensors = found([3: 0, 4: 1]); s.unwanted = [3]
        s.note(battery: 90, at: start); s.note(battery: 70, at: now)
        s.note(sync: "manual", at: start); s.note(sync: "background", at: now)
        XCTAssertEqual(try JSONDecoder().decode(SensorState.self, from: JSONEncoder().encode(s)).sensors, s.sensors)
        let kind = RecordingReport.Kind(name: "motion", count: 20, first: 0, last: 1_800_000_000, typical_s: 30, longest_gap_s: 9000, gap_start: 1_799_990_000)
        let text = RecordingReport.text(s, kinds: [kind], since: start, now: now)
        for part in ["Sensor 3: off (you turned it off)", "Sensor 4: on", "90%", "70%", "2 in all, 1 in the background, longest gap 24.0h", "motion: 20, 30s, 2.5h"] {
            XCTAssertTrue(text.contains(part), part)
        }
        for i in 0..<2000 { s.note(sync: "background", at: now.addingTimeInterval(Double(i))) }
        XCTAssertEqual(s.syncs.count, 1500)
    }
}
