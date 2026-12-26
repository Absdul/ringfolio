import Combine
import Darwin
import Foundation
import HealthKit
import UIKit

/// The few things the exporter needs from Health, so tests can stand in for it.
protocol HealthSink {
    func canWrite(_ type: String) -> Bool
    func save(_ batch: [(HealthItem, Int64)]) async throws
    func delete(_ entry: HealthEntry) async throws
    /// Everything this app has written. Fails while the phone is locked.
    func existing() async throws -> [HealthEntry]
}

/// Makes Health match the core's item list, using HealthKit's sync identifier and version:
/// the same id at a higher version replaces the old entry, so nothing appears twice.
struct HealthSync {
    struct Outcome: Equatable { var saved = 0; var deleted = 0; var skipped = 0 }
    static let batchSize = 400
    let ledger: HealthLedger
    let sink: HealthSink

    func export(_ payload: HealthPayload, now: Date = Date()) async throws -> Outcome {
        if let error = payload.error { throw HealthLedger.LedgerError(errorDescription: error) }
        if try ledger.meta("adopted") == nil {
            try ledger.adopt(try await sink.existing())
            try ledger.setMeta("adopted", "1")
        }
        var allowed = payload
        // Items of a type the person switched off are left alone until it is allowed again.
        allowed.items = payload.items.filter { sink.canWrite($0.type) }
        var outcome = Outcome(skipped: payload.items.count - allowed.items.count)
        if payload.items.contains(where: { $0.group != nil && !sink.canWrite($0.type) }) { allowed.groups = [] }
        let plan = try ledger.plan(allowed, now: now)
        for start in stride(from: 0, to: plan.save.count, by: Self.batchSize) {
            try Task.checkCancellation()
            let batch = Array(plan.save[start..<min(start + Self.batchSize, plan.save.count)])
            try await sink.save(batch)
            try ledger.markSaved(batch)
            outcome.saved += batch.count
        }
        // Obsolete entries go last: a brief overlap is better than a hole if interrupted.
        for entry in plan.delete where sink.canWrite(entry.type) {
            try Task.checkCancellation()
            try await sink.delete(entry)
            try ledger.markDeleted(entry.id)
            outcome.deleted += 1
        }
        return outcome
    }
}

/// Maps core items onto HealthKit objects.
final class HealthKitSink: HealthSink {
    static let prefix = "ringfolio."
    private let store: HKHealthStore
    init(store: HKHealthStore) { self.store = store }

    static func sampleType(_ type: String) -> HKSampleType? {
        switch type {
        case "workout": return .workoutType()
        case "sleep_deep", "sleep_core", "sleep_rem", "sleep_awake": return HKObjectType.categoryType(forIdentifier: .sleepAnalysis)
        default: return quantity(type)?.0
        }
    }

    static func quantity(_ type: String) -> (HKQuantityType, HKUnit)? {
        let bpm = HKUnit.count().unitDivided(by: .minute())
        func q(_ id: HKQuantityTypeIdentifier, _ unit: HKUnit) -> (HKQuantityType, HKUnit)? {
            HKObjectType.quantityType(forIdentifier: id).map { ($0, unit) }
        }
        switch type {
        case "heart_rate": return q(.heartRate, bpm)
        case "resting_heart_rate": return q(.restingHeartRate, bpm)
        // Never SDNN: it is a different measurement. Older systems get no HRV at all.
        case "hrv_rmssd": return HealthExport.ringHRVType.map { ($0, .secondUnit(with: .milli)) }
        case "respiratory_rate": return q(.respiratoryRate, bpm)
        case "oxygen_saturation": return q(.oxygenSaturation, .percent())
        case "steps": return q(.stepCount, .count())
        case "distance": return q(.distanceWalkingRunning, .meter())
        case "active_energy": return q(.activeEnergyBurned, .kilocalorie())
        case "basal_energy": return q(.basalEnergyBurned, .kilocalorie())
        default: return nil
        }
    }

    static func metadata(_ id: String, _ version: Int64, source: String) -> [String: Any] {
        [HKMetadataKeySyncIdentifier: prefix + id, HKMetadataKeySyncVersion: NSNumber(value: version),
         "RingfolioQuality": source]
    }

    static func sample(_ item: HealthItem, version: Int64) -> HKSample? {
        let start = Date(timeIntervalSince1970: Double(item.start)), end = Date(timeIntervalSince1970: Double(item.end))
        guard end >= start else { return nil }
        let meta = metadata(item.id, version, source: item.source)
        let stage: HKCategoryValueSleepAnalysis
        switch item.type {
        case "sleep_deep": stage = .asleepDeep
        case "sleep_core": stage = .asleepCore
        case "sleep_rem": stage = .asleepREM
        case "sleep_awake": stage = .awake
        default:
            guard let (type, unit) = quantity(item.type) else { return nil }
            return HKQuantitySample(type: type, quantity: HKQuantity(unit: unit, doubleValue: item.value),
                                    start: start, end: end, metadata: meta)
        }
        guard let type = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) else { return nil }
        return HKCategorySample(type: type, value: stage.rawValue, start: start, end: end, metadata: meta)
    }

    func canWrite(_ type: String) -> Bool {
        Self.sampleType(type).map { store.authorizationStatus(for: $0) == .sharingAuthorized } ?? false
    }

    func save(_ batch: [(HealthItem, Int64)]) async throws {
        let samples = batch.filter { $0.0.type != "workout" }.compactMap { Self.sample($0.0, version: $0.1) }
        if !samples.isEmpty { try await store.save(samples) }
        for (item, version) in batch where item.type == "workout" { try await saveWorkout(item, version) }
    }

    private func saveWorkout(_ item: HealthItem, _ version: Int64) async throws {
        let start = Date(timeIntervalSince1970: Double(item.start)), end = Date(timeIntervalSince1970: Double(item.end))
        let config = HKWorkoutConfiguration()
        config.activityType = Self.activity(item.kind ?? "")
        let builder = HKWorkoutBuilder(healthStore: store, configuration: config, device: nil)
        do {
            try await builder.beginCollection(at: start)
            try await builder.addMetadata(Self.metadata(item.id, version, source: item.source))
            if item.value > 0, canWrite("active_energy") {
                let energy = HealthItem(id: item.id + ".energy", type: "active_energy", start: item.start, end: item.end,
                                        value: item.value, source: item.source)
                if let sample = Self.sample(energy, version: version) { try await builder.addSamples([sample]) }
            }
            try await builder.endCollection(at: end)
            _ = try await builder.finishWorkout()
        } catch { builder.discardWorkout(); throw error }
    }

    func delete(_ entry: HealthEntry) async throws {
        try await delete(Self.sampleType(entry.type), entry.id)
        if entry.type == "workout" { try await delete(Self.sampleType("active_energy"), entry.id + ".energy") }
    }

    private func delete(_ type: HKSampleType?, _ id: String) async throws {
        guard let type else { return }
        let mine = HKQuery.predicateForObjects(withMetadataKey: HKMetadataKeySyncIdentifier, allowedValues: [Self.prefix + id])
        do { _ = try await store.deleteObjects(of: type, predicate: mine) }
        catch let error as HKError where error.code == .errorNoData { return }   // already gone
    }

    func existing() async throws -> [HealthEntry] {
        var out: [HealthEntry] = []
        for type in HealthExport.shareTypes {
            let samples: [HKSample] = try await withCheckedThrowingContinuation { c in
                store.execute(HKSampleQuery(sampleType: type, predicate: HKQuery.predicateForObjects(from: HKSource.default()),
                                            limit: HKObjectQueryNoLimit, sortDescriptors: nil) { _, found, error in
                    if let error { c.resume(throwing: error) } else { c.resume(returning: found ?? []) }
                })
            }
            for s in samples {
                guard let id = s.metadata?[HKMetadataKeySyncIdentifier] as? String, id.hasPrefix(Self.prefix),
                      !id.hasSuffix(".energy"), let name = Self.name(of: s) else { continue }
                let version = (s.metadata?[HKMetadataKeySyncVersion] as? NSNumber)?.int64Value ?? 0
                out.append(HealthEntry(id: String(id.dropFirst(Self.prefix.count)), type: name, version: version))
            }
        }
        return out
    }

    static let quantityNames = ["heart_rate", "resting_heart_rate", "hrv_rmssd", "respiratory_rate", "oxygen_saturation",
                                "steps", "distance", "active_energy", "basal_energy"]
    private static func name(of s: HKSample) -> String? {
        if s is HKWorkout { return "workout" }
        if s is HKCategorySample { return "sleep_core" }   // all stages share one Health type
        return quantityNames.first { quantity($0)?.0 == s.sampleType }
    }

    static func activity(_ kind: String) -> HKWorkoutActivityType {
        switch kind {
        case "walking": return .walking
        case "running": return .running
        case "cycling": return .cycling
        case "hiking": return .hiking
        case "strength": return .traditionalStrengthTraining
        case "swimming": return .swimming
        case "rowing": return .rowing
        case "elliptical": return .elliptical
        case "yoga": return .yoga
        case "pilates": return .pilates
        case "hiit": return .highIntensityIntervalTraining
        case "dance": return .cardioDance
        case "climbing": return .climbing
        case "golf": return .golf
        case "tennis": return .tennis
        case "soccer": return .soccer
        case "basketball": return .basketball
        default: return .other
        }
    }
}

/// Automatic, on-device export to Apple Health. Off until the person turns it on.
@MainActor
final class HealthExport: ObservableObject {
    static let shared = HealthExport()
    private static let enabledKey = "health.export.enabled"
    private static let lastKey = "health.export.last"
    /// Look back this far before the last export: late ring data and re-analysis can
    /// still change recent days. Unchanged items cost nothing.
    private static let overlap: TimeInterval = 3 * 86_400

    /// RMSSD and SDNN are different measurements. SDKs before iOS 27 do not
    /// declare RMSSD, so resolve the public constant only on supporting systems.
    nonisolated static let ringHRVType: HKQuantityType? = {
        guard #available(iOS 27, *), let handle = dlopen(nil, RTLD_LAZY) else { return nil }
        defer { dlclose(handle) }
        guard let symbol = dlsym(handle, "HKQuantityTypeIdentifierHeartRateVariabilityRMSSD"),
              let value = symbol.assumingMemoryBound(to: UnsafeRawPointer?.self).pointee else { return nil }
        let identifier = Unmanaged<NSString>.fromOpaque(value).takeUnretainedValue() as String
        return HKObjectType.quantityType(forIdentifier: HKQuantityTypeIdentifier(rawValue: identifier))
    }()

    nonisolated static var shareTypes: Set<HKSampleType> {
        Set((HealthKitSink.quantityNames + ["workout", "sleep_core"]).compactMap(HealthKitSink.sampleType))
    }

    @Published private(set) var enabled = UserDefaults.standard.bool(forKey: enabledKey)
    @Published private(set) var status = ""
    private let store = HKHealthStore()
    private var running: Task<Bool, Never>?
    private var again: Date??

    private static var ledgerURL: URL { DB.url.deletingLastPathComponent().appendingPathComponent("health-ledger.db") }

    func setEnabled(_ on: Bool) {
        enabled = on
        UserDefaults.standard.set(on, forKey: Self.enabledKey)
        guard on else { status = "Export paused. Entries already in Health stay there."; return }
        Task {
            do {
                guard HKHealthStore.isHealthDataAvailable() else { status = "Apple Health isn’t available on this device."; return }
                try await store.requestAuthorization(toShare: Self.shareTypes, read: [])
                await export(everything: true)
            } catch { status = error.localizedDescription }
        }
    }

    /// Send what changed. Safe to call often, and while the phone is locked.
    /// `changedFrom` widens the range when something older was edited.
    @discardableResult
    func export(everything: Bool = false, changedFrom: Date? = nil) async -> Bool {
        guard enabled, FileManager.default.fileExists(atPath: DB.url.path) else { return false }
        if let running {
            again = .some(everything ? .distantPast : changedFrom)
            return await running.value
        }
        let last = UserDefaults.standard.double(forKey: Self.lastKey)
        var since = everything || last == 0 ? 0 : last - Self.overlap
        if let changedFrom { since = min(since, max(0, changedFrom.timeIntervalSince1970 - 86_400)) }
        let task = Task { await write(since: Int64(max(0, since))) }
        running = task
        let ok = await task.value
        running = nil
        if let next = again {
            again = nil
            return await export(everything: next == .distantPast, changedFrom: next)
        }
        return ok
    }

    private func write(since: Int64) async -> Bool {
        let background = UIApplication.shared.beginBackgroundTask(withName: "health-export") { [weak self] in
            Task { @MainActor in self?.running?.cancel() }
        }
        defer { UIApplication.shared.endBackgroundTask(background) }
        let started = Date(), store = store, url = Self.ledgerURL, path = DB.url.path
        let tz = Int64((Double(TimeZone.current.secondsFromGMT()) / 3600).rounded())
        let work = Task.detached(priority: .utility) { () throws -> HealthSync.Outcome in
            let json = healthItemsJson(dbPath: path, tzOffset: tz, sinceUnix: since)
            let payload = try JSONDecoder().decode(HealthPayloadBox.self, from: Data(json.utf8)).payload
            return try await HealthSync(ledger: HealthLedger(url: url), sink: HealthKitSink(store: store)).export(payload)
        }
        do {
            let o = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
            UserDefaults.standard.set(started.timeIntervalSince1970, forKey: Self.lastKey)
            status = o.saved + o.deleted == 0 ? "Apple Health is up to date." : "Updated \(o.saved) entries in Apple Health."
            if o.skipped > 0 { status += " Some types are switched off in Health." }
            dlog("health", "export saved=\(o.saved) deleted=\(o.deleted) notAllowed=\(o.skipped)")
            return true
        } catch {
            status = error is CancellationError ? "Health export paused. It will finish next time."
                                                : "Health export will retry: \(error.localizedDescription)"
            dlog("health", "export failed: \((error as NSError).domain) \((error as NSError).code)")
            return false
        }
    }

    /// Only on request: remove everything this app wrote, then stop exporting.
    func removeExportedSamples() async {
        enabled = false
        UserDefaults.standard.set(false, forKey: Self.enabledKey)
        running?.cancel()
        _ = await running?.value
        do {
            let mine = HKQuery.predicateForObjects(from: HKSource.default())
            for type in Self.shareTypes where store.authorizationStatus(for: type) == .sharingAuthorized {
                do { _ = try await store.deleteObjects(of: type, predicate: mine) }
                catch let error as HKError where error.code == .errorNoData { continue }
            }
            try HealthLedger(url: Self.ledgerURL).clear()
            UserDefaults.standard.removeObject(forKey: Self.lastKey)
            status = "Removed Ringfolio’s entries from Apple Health."
        } catch { status = error.localizedDescription }
    }
}

/// The core answers with either a payload or `{ "error": … }`.
struct HealthPayloadBox: Decodable {
    let payload: HealthPayload
    private enum Keys: String, CodingKey { case items, groups, remove, error }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        if let error = try c.decodeIfPresent(String.self, forKey: .error) {
            payload = HealthPayload(error: error)
        } else {
            payload = HealthPayload(items: try c.decode([HealthItem].self, forKey: .items),
                                    groups: try c.decode([String].self, forKey: .groups),
                                    remove: try c.decode([String].self, forKey: .remove))
        }
    }
}
