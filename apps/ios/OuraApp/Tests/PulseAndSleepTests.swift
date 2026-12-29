import XCTest
@testable import OuraApp

final class PulseAndSleepTests: XCTestCase {
    func testTheLiveNumberNeedsAFewBeatsAndIgnoresAMissedOne() {
        var m = PulseMeter()
        let start = Date(timeIntervalSince1970: 1000)
        m.beat(1000, at: start); m.beat(1000, at: start.addingTimeInterval(1))
        XCTAssertNil(m.bpm)
        m.beat(1000, at: start.addingTimeInterval(2))
        XCTAssertEqual(m.bpm, 60)
        m.beat(1990)
        XCTAssertEqual(m.bpm, 60)
        XCTAssertEqual(m.startedAt, start, "the 30 seconds count from the first beat")
        for _ in 0..<20 { m.beat(500) }
        XCTAssertEqual(m.bpm, 120)
        XCTAssertEqual(m.recent.count, 7)
    }

    /// 100 minutes in 30-second epochs: awake 10, light 30, awake 2, deep 20, awake 0.5, rem 20, light 10, awake 7.5.
    private let night: [Int] = {
        let runs: [(code: Int, count: Int)] = [(4, 20), (2, 60), (4, 4), (1, 40), (4, 1), (3, 40), (2, 20), (4, 15)]
        var out: [Int] = []
        for run in runs { out += [Int](repeating: run.code, count: run.count) }
        return out
    }()

    func testTimeInEachStage() {
        let b = Sleep.breakdown(night, inBedS: 6000)
        XCTAssertEqual(b.map(\.code), [1, 3, 2, 4])
        XCTAssertEqual(b.map(\.minutes), [20, 20, 40, 20])
        XCTAssertEqual(b.map(\.pct), [20, 20, 40, 20])
        XCTAssertEqual(Sleep.duration(72), "1h 12m")
        XCTAssertEqual(Sleep.duration(9.6), "10m")
        // Unrecorded time is not counted as anything.
        XCTAssertEqual(Sleep.breakdown([0, 0, 2, 2], inBedS: 120).map(\.pct), [0, 0, 100, 0])
        XCTAssertTrue(Sleep.breakdown([0, 0], inBedS: 60).isEmpty)
    }

    func testANapIsShownBesideTheNightAndExplained() throws {
        var main = NightRow(ymd: "2026-10-10", start: "23:30", end: "06:30", in_bed_h: 7)
        main.start_ds = 1; main.wake_ymd = "2026-10-10"
        var nap = NightRow(ymd: "2026-10-10", start: "14:05", end: "15:10", in_bed_h: 1.1)
        nap.start_ds = 2; nap.wake_ymd = "2026-10-10"; nap.start_unix = 0; nap.end_unix = 3900
        let s = Summary(nights: [nap, main])
        XCTAssertEqual(s.night(forDay: "2026-10-10")?.start, "23:30")
        XCTAssertEqual(s.otherSleeps(forDay: "2026-10-10").map(\.start), ["14:05"])
        XCTAssertEqual(Sleep.napLine(nap), "14:05 → 15:10 · 1h 5m")
        XCTAssertTrue(s.otherSleeps(forDay: "2026-10-09").isEmpty)

        let json = #"{"nights":[],"sleep_evidence":{"declared":[[1,2,3]],"asleep":[[1,2]]}}"#
        let e = try XCTUnwrap(JSONDecoder().decode(Summary.self, from: Data(json.utf8)).sleepEvidence)
        XCTAssertEqual(e.declared, [[1, 2, 3]])
        XCTAssertTrue(DayExport.evidence(e, day: "2026-10-10").declared.isEmpty, "other days are left out")
    }

    func testOnlyRealWakeUpsAreCountedAndTheyMatchTheSummary() throws {
        let w = Sleep.wakeUps(night, inBedS: 6000)
        XCTAssertEqual(w, [.init(fraction: 0.4, minutes: 2)], "not falling asleep, half a minute, or the final waking")
        XCTAssertEqual(try XCTUnwrap(Sleep.metrics(night, inBedS: 6000)).awakenings, w.count)
        XCTAssertTrue(Sleep.wakeUps([4, 4, 4], inBedS: 90).isEmpty)
    }
}
