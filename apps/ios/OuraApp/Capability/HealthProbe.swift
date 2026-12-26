import Foundation
import HealthKit

/// Tests Apple Health for real: each type is saved, corrected and removed using HealthKit's
/// own sync identifier and version, exactly as the exporter relies on. Every test entry is
/// a harmless placeholder dated a few minutes ago and is deleted again at the end.
final class HealthProbe {
    struct Subject {
        let name: String
        let type: HKSampleType
        /// `variant` 0 and 1 give two different values, to prove a correction took effect.
        let make: (_ variant: Int, _ start: Date, _ metadata: [String: Any]) -> HKSample
    }

    static let idPrefix = "ringfolio.probe."
    private let store = HKHealthStore()

    static var subjects: [Subject] {
        let bpm = HKUnit.count().unitDivided(by: .minute())
        var list: [Subject] = []
        func quantity(_ name: String, _ type: HKQuantityType?, _ unit: HKUnit, _ a: Double, _ b: Double, duration: TimeInterval = 0) {
            guard let type else { return }
            list.append(Subject(name: name, type: type) { variant, start, meta in
                HKQuantitySample(type: type, quantity: HKQuantity(unit: unit, doubleValue: variant == 0 ? a : b),
                                 start: start, end: start.addingTimeInterval(duration), metadata: meta)
            })
        }
        func q(_ id: HKQuantityTypeIdentifier) -> HKQuantityType? { HKObjectType.quantityType(forIdentifier: id) }
        quantity("Heart rate", q(.heartRate), bpm, 60, 61)
        quantity("Resting heart rate", q(.restingHeartRate), bpm, 60, 61)
        quantity("HRV (SDNN)", q(.heartRateVariabilitySDNN), .secondUnit(with: .milli), 50, 51)
        quantity("HRV (RMSSD, iOS 27)", HealthExport.ringHRVType, .secondUnit(with: .milli), 50, 51)
        quantity("Steps", q(.stepCount), .count(), 1, 2, duration: 60)
        quantity("Walking + running distance", q(.distanceWalkingRunning), .meter(), 1, 2, duration: 60)
        quantity("Active energy", q(.activeEnergyBurned), .kilocalorie(), 0.1, 0.2, duration: 60)
        quantity("Resting energy", q(.basalEnergyBurned), .kilocalorie(), 0.1, 0.2, duration: 60)
        quantity("Blood oxygen", q(.oxygenSaturation), .percent(), 0.97, 0.98)
        quantity("Respiratory rate", q(.respiratoryRate), bpm, 14, 15)
        if let sleep = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) {
            list.append(Subject(name: "Sleep", type: sleep) { variant, start, meta in
                HKCategorySample(type: sleep, value: (variant == 0 ? HKCategoryValueSleepAnalysis.asleepCore : .asleepDeep).rawValue,
                                 start: start, end: start.addingTimeInterval(60), metadata: meta)
            })
        }
        return list
    }

    static var shareTypes: Set<HKSampleType> { Set(subjects.map(\.type)).union([HKObjectType.workoutType()]) }

    func run() async {
        let log = ProbeLog.shared
        guard HKHealthStore.isHealthDataAvailable() else {
            return log.set("10-health", "Apple Health access", .fail, "Health is not available on this device.")
        }
        do {
            try await store.requestAuthorization(toShare: Self.shareTypes, read: [])
        } catch {
            return log.set("10-health", "Apple Health access", .fail, error.localizedDescription)
        }
        let denied = Self.shareTypes.filter { store.authorizationStatus(for: $0) != .sharingAuthorized }
        log.set("10-health", "Apple Health access", denied.isEmpty ? .pass : .fail,
                denied.isEmpty ? "Permission granted for \(Self.shareTypes.count) types."
                               : "\(denied.count) of \(Self.shareTypes.count) types are not allowed. Turn them all on in Health › Sharing › Apps.")

        for (index, subject) in Self.subjects.enumerated() {
            let key = String(format: "11-%02d", index)
            do {
                log.set(key, "Health: \(subject.name)", .pass, try await exercise(subject))
            } catch {
                log.set(key, "Health: \(subject.name)", .fail, "\(error.localizedDescription)")
            }
        }
        do {
            log.set("12-workout", "Health: Workout", .pass, try await exerciseWorkout())
        } catch {
            log.set("12-workout", "Health: Workout", .fail, error.localizedDescription)
        }
    }

    struct ProbeError: LocalizedError { let errorDescription: String? }

    /// Save v1, correct with v2, replay v1, then delete. Health must end up holding exactly
    /// one entry at each step.
    private func exercise(_ s: Subject) async throws -> String {
        let id = Self.idPrefix + UUID().uuidString
        let start = Date().addingTimeInterval(-600)
        func meta(_ version: Int) -> [String: Any] {
            [HKMetadataKeySyncIdentifier: id, HKMetadataKeySyncVersion: version]
        }
        do {
            try await store.save(s.make(0, start, meta(1)))
            try await expect(s.type, id, version: 1, "after saving")
            try await store.save(s.make(1, start, meta(2)))
            try await expect(s.type, id, version: 2, "after correcting")
            // Health may ignore or reject an older version; both are fine if v2 remains.
            try? await store.save(s.make(0, start, meta(1)))
            try await expect(s.type, id, version: 2, "after replaying an old version")
        } catch {
            _ = try? await delete(s.type, id)
            throw error
        }
        try await delete(s.type, id)
        guard try await find(s.type, id).isEmpty else { throw ProbeError(errorDescription: "Test entry could not be removed.") }
        return "Saved, corrected, no duplicates, removed."
    }

    private func exerciseWorkout() async throws -> String {
        let id = Self.idPrefix + UUID().uuidString
        let start = Date().addingTimeInterval(-900)
        do {
            for (version, kind) in [(1, HKWorkoutActivityType.other), (2, .walking)] {
                let config = HKWorkoutConfiguration()
                config.activityType = kind
                let builder = HKWorkoutBuilder(healthStore: store, configuration: config, device: nil)
                try await builder.beginCollection(at: start)
                try await builder.addMetadata([HKMetadataKeySyncIdentifier: id, HKMetadataKeySyncVersion: version])
                try await builder.endCollection(at: start.addingTimeInterval(60))
                _ = try await builder.finishWorkout()
                try await expect(HKObjectType.workoutType(), id, version: version, "after version \(version)")
            }
        } catch {
            _ = try? await delete(HKObjectType.workoutType(), id)
            throw error
        }
        try await delete(HKObjectType.workoutType(), id)
        return "Saved, relabelled, no duplicates, removed."
    }

    private func expect(_ type: HKSampleType, _ id: String, version: Int, _ step: String) async throws {
        let found = try await find(type, id)
        let versions = found.compactMap { ($0.metadata?[HKMetadataKeySyncVersion] as? NSNumber)?.intValue }
        guard versions == [version] else {
            throw ProbeError(errorDescription: "Expected one entry at version \(version) \(step), found versions \(versions).")
        }
    }

    private func predicate(_ id: String) -> NSPredicate {
        HKQuery.predicateForObjects(withMetadataKey: HKMetadataKeySyncIdentifier, allowedValues: [id])
    }

    private func find(_ type: HKSampleType, _ id: String) async throws -> [HKSample] {
        try await withCheckedThrowingContinuation { c in
            store.execute(HKSampleQuery(sampleType: type, predicate: predicate(id), limit: HKObjectQueryNoLimit,
                                        sortDescriptors: nil) { _, samples, error in
                if let error { c.resume(throwing: error) } else { c.resume(returning: samples ?? []) }
            })
        }
    }

    private func delete(_ type: HKSampleType, _ id: String) async throws {
        _ = try await store.deleteObjects(of: type, predicate: predicate(id))
    }

    // MARK: locked-screen

    /// One resting-energy entry written while locked and checked after unlocking.
    static let lockedID = idPrefix + "locked"
    func saveLocked() async -> String? {
        guard let type = HKObjectType.quantityType(forIdentifier: .basalEnergyBurned) else { return "type missing" }
        let start = Date().addingTimeInterval(-120)
        let sample = HKQuantitySample(type: type, quantity: HKQuantity(unit: .kilocalorie(), doubleValue: 0.1),
                                      start: start, end: start.addingTimeInterval(60),
                                      metadata: [HKMetadataKeySyncIdentifier: Self.lockedID,
                                                 HKMetadataKeySyncVersion: Int(Date().timeIntervalSince1970)])
        do { try await store.save(sample); return nil } catch { return error.localizedDescription }
    }
    func confirmAndRemoveLocked() async -> Bool {
        guard let type = HKObjectType.quantityType(forIdentifier: .basalEnergyBurned),
              let found = try? await find(type, Self.lockedID) else { return false }
        try? await delete(type, Self.lockedID)
        return found.count == 1
    }
}
