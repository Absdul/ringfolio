import HealthKit
import XCTest
@testable import OuraApp

final class CapabilityTests: XCTestCase {
    @MainActor func testThisBuildCannotChangeTheRing() async {
        XCTAssertFalse(RingSafety.ringSetupEnabled)
        let key = await RingSync.shared.pair()
        XCTAssertNil(key)
        let wiped = await RingSync.shared.factoryReset(keyHex: String(repeating: "0", count: 32), confirmSerial: "X")
        XCTAssertFalse(wiped)
    }

    func testReadsHealthPermissionOutOfASigningProfile() throws {
        func profile(_ entitlements: [String: Any]) throws -> Data {
            let plist: [String: Any] = ["Entitlements": entitlements, "ExpirationDate": Date(timeIntervalSince1970: 1_800_000_000)]
            var data = Data([0x30, 0x82, 0xff, 0x00])   // stand-in for the CMS wrapper
            data.append(try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0))
            data.append(Data([0x00, 0xa0]))
            return data
        }
        let with = try XCTUnwrap(SigningProfile.parse(profile(["com.apple.developer.healthkit": true])))
        XCTAssertTrue(with.hasHealthKit)
        XCTAssertEqual(with.expires, Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertFalse(try XCTUnwrap(SigningProfile.parse(profile([:]))).hasHealthKit)
        XCTAssertNil(SigningProfile.parse(Data("nonsense".utf8)))
    }

    func testProbeLogSurvivesReload() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        ProbeLog(directory: dir).set("a", "A", .pass, "fine")
        XCTAssertEqual(ProbeLog(directory: dir).results["a"]?.state, .pass)
    }

    /// Probe entries must be valid HealthKit objects: a bad unit raises an exception.
    func testProbeSamplesAreConstructible() {
        for s in HealthProbe.subjects {
            for v in 0...1 { XCTAssertEqual(s.make(v, Date(), [:]).sampleType, s.type, s.name) }
        }
        XCTAssertGreaterThanOrEqual(HealthProbe.subjects.count, 10)
    }
}
