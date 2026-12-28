import SwiftUI
import HealthKit

private struct EditableProfile {
    var sex: String
    var age: Double
    var heightCm: Double
    var weightKg: Double
    var ringSize: Double

    init(_ profile: Profile?) {
        sex = profile?.sex ?? "M"
        age = profile?.age ?? 30
        heightCm = (profile?.height_m ?? 1.78) * 100
        weightKg = profile?.weight_kg ?? 75
        ringSize = profile?.ring_size ?? 10
    }
}

private enum ProfileStore {
    static var url: URL { DB.url.deletingLastPathComponent().appendingPathComponent("profile.json") }

    static func save(_ p: EditableProfile) throws {
        let object: [String: Any] = [
            "sex": p.sex, "age": p.age, "height_m": p.heightCm / 100,
            "weight_kg": p.weightKg, "ring_size": p.ringSize,
        ]
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url, options: .atomic)
    }
}

private struct HealthProfile {
    var sex: String?
    var age: Double?
    var heightCm: Double?
    var weightKg: Double?
}

private enum HealthProfileImporter {
    static func load(completion: @escaping (Result<HealthProfile, Error>) -> Void) {
        guard HKHealthStore.isHealthDataAvailable() else {
            completion(.failure(NSError(domain: "open_oura", code: 1,
                                        userInfo: [NSLocalizedDescriptionKey: "Apple Health is unavailable on this device."])))
            return
        }
        let store = HKHealthStore()
        let dob = HKObjectType.characteristicType(forIdentifier: .dateOfBirth)!
        let biologicalSex = HKObjectType.characteristicType(forIdentifier: .biologicalSex)!
        let height = HKObjectType.quantityType(forIdentifier: .height)!
        let mass = HKObjectType.quantityType(forIdentifier: .bodyMass)!
        let read: Set<HKObjectType> = [dob, biologicalSex, height, mass]
        store.requestAuthorization(toShare: [], read: read) { granted, error in
            if let error { DispatchQueue.main.async { completion(.failure(error)) }; return }
            guard granted else {
                let e = NSError(domain: "open_oura", code: 2,
                                userInfo: [NSLocalizedDescriptionKey: "Apple Health access was not granted."])
                DispatchQueue.main.async { completion(.failure(e)) }
                return
            }

            var result = HealthProfile()
            if let birth = try? store.dateOfBirthComponents().date {
                result.age = Double(Calendar.current.dateComponents([.year], from: birth, to: Date()).year ?? 0)
            }
            if let value = try? store.biologicalSex().biologicalSex {
                switch value {
                case .female: result.sex = "F"
                case .male: result.sex = "M"
                case .other: result.sex = "O"
                default: break
                }
            }

            let group = DispatchGroup()
            func latest(_ type: HKQuantityType, unit: HKUnit, assign: @escaping (Double) -> Void) {
                group.enter()
                let sort = NSSortDescriptor(key: HKSampleSortIdentifierEndDate, ascending: false)
                let query = HKSampleQuery(sampleType: type, predicate: nil, limit: 1,
                                          sortDescriptors: [sort]) { _, samples, _ in
                    if let sample = samples?.first as? HKQuantitySample {
                        assign(sample.quantity.doubleValue(for: unit))
                    }
                    group.leave()
                }
                store.execute(query)
            }
            latest(height, unit: .meterUnit(with: .centi)) { result.heightCm = $0 }
            latest(mass, unit: .gramUnit(with: .kilo)) { result.weightKg = $0 }
            group.notify(queue: .main) { completion(.success(result)) }
        }
    }
}

struct ProfileSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var profile: EditableProfile
    @State private var importing = false
    @State private var message: String?
    @ObservedObject private var health = HealthExport.shared
    let onSaved: () -> Void

    init(profile: Profile?, onSaved: @escaping () -> Void) {
        _profile = State(initialValue: EditableProfile(profile))
        self.onSaved = onSaved
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Biological sex", selection: $profile.sex) {
                        Text("Female").tag("F")
                        Text("Male").tag("M")
                        Text("Other").tag("O")
                    }
                    TextField("Age", value: $profile.age, format: .number.precision(.fractionLength(0...1)))
                        .keyboardType(.decimalPad)
                    TextField("Height (cm)", value: $profile.heightCm, format: .number.precision(.fractionLength(0...1)))
                        .keyboardType(.decimalPad)
                    TextField("Weight (kg)", value: $profile.weightKg, format: .number.precision(.fractionLength(0...1)))
                        .keyboardType(.decimalPad)
                    TextField("Ring size", value: $profile.ringSize, format: .number.precision(.fractionLength(0...1)))
                        .keyboardType(.decimalPad)
                } header: {
                    Text("Your data")
                } footer: {
                    Text("Stored only on this iPhone and used by the cardiovascular and activity calculations.")
                }

                Section {
                    Button {
                        importing = true; message = nil
                        HealthProfileImporter.load { result in
                            importing = false
                            switch result {
                            case .success(let health):
                                if let v = health.sex { profile.sex = v }
                                if let v = health.age, v > 0 { profile.age = v }
                                if let v = health.heightCm { profile.heightCm = v }
                                if let v = health.weightKg { profile.weightKg = v }
                                message = "Imported available values from Apple Health."
                            case .failure(let error): message = error.localizedDescription
                            }
                        }
                    } label: {
                        HStack {
                            Label("Import from Apple Health", systemImage: "heart.text.square")
                            Spacer()
                            if importing { ProgressView() }
                        }
                    }
                    .disabled(importing)
                    if let message { Text(message).font(.footnote).foregroundStyle(Obs.ink2) }
                }

                Section {
                    Toggle("Write ring data to Apple Health", isOn: Binding(
                        get: { health.enabled },
                        set: { health.setEnabled($0) }
                    ))
                    if !health.status.isEmpty {
                        Text(health.status).font(.footnote).foregroundStyle(Obs.ink2)
                    }
                    if health.enabled {
                        Button("Remove Ringfolio entries from Health") {
                            Task { await health.removeExportedSamples() }
                        }
                        .foregroundStyle(Obs.bad)
                    }
                } header: {
                    Text("Apple Health")
                } footer: {
                    Text("Adds sleep, heart rate, breathing, blood oxygen, workouts, and estimated steps, distance and energy automatically. Skin temperature stays in Ringfolio because Health has no matching type apps can write. Nothing leaves this iPhone.")
                }

                BackupSection(onRestored: onSaved)
            }
            .scrollContentBackground(.hidden)
            .background(Obs.canvas.ignoresSafeArea())
            .navigationTitle("profile")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        do {
                            try ProfileStore.save(profile)
                            onSaved()
                            dismiss()
                        } catch { message = "Could not save: \(error.localizedDescription)" }
                    }
                }
            }
        }
    }
}

/// Passphrase-locked backup and restore, including the ring key.
struct BackupSection: View {
    var onRestored: () -> Void = {}
    var onSaved: () -> Void = {}
    @State private var repeated = ""
    @State private var saving = false
    @State private var copies: [String] = []
    @State private var passphrase = ""
    @State private var working = false
    @State private var message: String?
    @State private var file: URL?
    @State private var choosing = false

    var body: some View {
        Section {
            SecureField("Backup passphrase", text: $passphrase).textContentType(.newPassword)
            SecureField("Repeat it to create a backup", text: $repeated).textContentType(.newPassword)
            if !repeated.isEmpty, passphrase != repeated {
                Text("The two passphrases don’t match.").font(.footnote).foregroundStyle(Obs.bad)
            }
            Button("Create backup") {
                let secret = passphrase
                perform { file = try await Task.detached { try Backup.export(passphrase: secret) }.value; return "Backup ready. Choose where to keep it." }
            }
            .disabled(working || passphrase.count < Backup.minimumPassphrase || passphrase != repeated)
            // Kept off the section, which already presents the restore picker.
            .fileMover(isPresented: $saving, file: file) { result in
                guard case .success(let url) = result else { return }
                file = nil
                let secret = passphrase
                perform {
                    let hasKey = try await Task.detached { try Backup.verify(url, passphrase: secret) }.value
                    onSaved()
                    return hasKey ? "Saved and checked. It opens with your passphrase and contains your ring key."
                        : "Saved and checked. It opens with your passphrase. There is no ring key yet."
                }
            }
            if file != nil { Button("Save backup") { saving = true }.disabled(working) }
            Button("Restore from backup") { choosing = true }
                .disabled(working || passphrase.count < Backup.minimumPassphrase)
            if !copies.isEmpty {
                Menu("Go back to an automatic copy") {
                    ForEach(copies, id: \.self) { name in
                        Button(Self.title(name)) { restore { try Backup.restoreSnapshot(name) } }
                    }
                }
                .disabled(working)
            }
            if working { ProgressView() }
            if let message { Text(message).font(.footnote).foregroundStyle(Obs.ink2) }
        } header: {
            Text("Backup")
        } footer: {
            Text("Use at least \(Backup.minimumPassphrase) characters and keep the passphrase safe: it can’t be recovered. The backup includes your ring key and health data. Deleting the app deletes everything not backed up.")
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.data]) { result in
            guard case .success(let url) = result else { return }
            let secret = passphrase
            restore {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                return try Backup.restore(Backup.open(Data(contentsOf: url), passphrase: secret))
            }
        }
        .onAppear { copies = Backup.snapshots() }
    }

    static func title(_ name: String) -> String {
        let parts = name.split(separator: "-", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return name }
        if parts[0] == "upgrade" { return "Before version \(parts[1])" }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyyMMdd"
        return f.date(from: parts[1])?.formatted(date: .abbreviated, time: .omitted) ?? parts[1]
    }

    /// Waits for syncing and analysis to let go of the files before replacing them.
    private func restore(_ body: @escaping @Sendable () throws -> String) {
        perform {
            guard !RingSync.shared.busy else { throw Backup.Failure("Wait for the sync to finish, then try again.") }
            await WorkGate.shared.acquire()
            defer { Task { await WorkGate.shared.release() } }
            let text = try await Task.detached { try body() }.value
            onRestored()
            return text
        }
    }

    private func perform(_ body: @escaping @MainActor () async throws -> String) {
        working = true; message = nil
        Task { @MainActor in
            do { message = try await body() } catch { message = error.localizedDescription }
            working = false
        }
    }
}
