import SwiftUI

/// Which optional sensors should record, and what the ring last said about them. A reset
/// leaves them as the ring likes, so they are checked after syncs and switched back on.
struct SensorState: Codable, Equatable {
    struct Sensor: Codable, Equatable, Identifiable { var id: UInt8; var name: String; var mode: UInt8? }
    struct Charge: Codable, Equatable { var at: Date; var percent: Int }
    struct Sync: Codable, Equatable { var at: Date; var source: String }
    var sensors: [Sensor] = []
    var checked: Date?
    /// Sensors the person switched off. Everything else is wanted.
    var unwanted: Set<UInt8> = []
    /// Battery and sync times for the recording report, oldest first.
    var charges: [Charge] = []
    var syncs: [Sync] = []

    /// Only what differs. A sensor that did not answer, or is in a live mode, is left alone.
    func changes(for found: [Sensor]) -> (on: [UInt8], off: [UInt8]) {
        (found.filter { $0.mode == 0 && !unwanted.contains($0.id) }.map(\.id),
         found.filter { $0.mode == 1 && unwanted.contains($0.id) }.map(\.id))
    }
    /// Background time is short, so an unchanged ring is asked only every few hours.
    func isDue(source: String, now: Date = Date()) -> Bool {
        guard source == "background", let checked else { return true }
        return now.timeIntervalSince(checked) > 3 * 3600
    }
    mutating func note(battery: Int, at now: Date = Date()) {
        charges = (charges + [.init(at: now, percent: battery)]).suffix(400)
    }
    mutating func note(sync source: String, at now: Date = Date()) {
        syncs = (syncs + [.init(at: now, source: source)]).suffix(1500)
    }
}

@MainActor
final class RingSensors: ObservableObject {
    static let shared = RingSensors()
    @Published var state: SensorState { didSet { save() } }
    private static let key = "ring.sensors"

    private init() {
        state = UserDefaults.standard.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(SensorState.self, from: $0) } ?? .init()
    }
    private func save() { UserDefaults.standard.set(try? JSONEncoder().encode(state), forKey: Self.key) }

    /// Runs on the link a sync has just finished with. The data is already saved by then, so
    /// nothing that goes wrong here can make that sync fail.
    func check(_ session: RingSession, key: String, source: String) async {
        state.note(sync: source)
        guard state.isDue(source: source) else { return }
        do {
            let status = try await session.status(keyHex: key)
            var found = Self.sensors(status.features)
            let change = state.changes(for: found)
            if !change.on.isEmpty || !change.off.isEmpty {
                found = Self.sensors(try await session.setFeatures(keyHex: key, on: Data(change.on), off: Data(change.off)))
            }
            state.note(battery: Int(status.batteryPct))
            state.sensors = found
            state.checked = Date()
            dlog("sensors", "on=\(change.on) off=\(change.off) now=" + found.map { "\($0.id):\($0.mode.map(String.init) ?? "-")" }.joined(separator: ","))
        } catch { dlog("sensors", "check failed: \(error)") }
    }

    private static func sensors(_ list: [RingFeature]) -> [SensorState.Sensor] {
        list.map { .init(id: $0.id, name: $0.name, mode: $0.mode) }
    }
}

/// How well the ring has been recording. Counts and times only, never a measured value.
struct RecordingReport {
    struct Kind: Decodable { let name: String; let count: Int; let first, last: Double; let typical_s, longest_gap_s, gap_start: Double? }
    private struct Answer: Decodable { let types: [Kind]? }

    static func text(_ s: SensorState, kinds: [Kind], since: Date, now: Date = Date()) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "MM-dd HH:mm"
        var out = ["Ringfolio recording report (no measured values)", "\(f.string(from: since)) to \(f.string(from: now))", "", "Sensors"]
        out += s.sensors.map { "\($0.name): \(label($0.mode))\(s.unwanted.contains($0.id) ? " (you turned it off)" : "")" }
        if s.sensors.isEmpty { out.append("Not checked yet. Sync once.") }
        let charges = s.charges.filter { $0.at >= since }
        out += ["", "Battery"]
        // One reading every few hours is enough to see the slope.
        var last = Date.distantPast
        for c in charges where c.at.timeIntervalSince(last) >= 3 * 3600 || c == charges.last {
            out.append("\(f.string(from: c.at)) \(c.percent)%"); last = c.at
        }
        let syncs = s.syncs.filter { $0.at >= since }
        let gap = zip(syncs, syncs.dropFirst()).map { $1.at.timeIntervalSince($0.at) }.max()
        out += ["", "Syncs", "\(syncs.count) in all, \(syncs.filter { $0.source == "background" }.count) in the background, longest gap \(gap.map(span) ?? "-")"]
        out += ["", "Records: count, usual spacing, longest gap (when it began), last"]
        for k in kinds.sorted(by: { $0.count > $1.count }) {
            let began = k.gap_start.map { f.string(from: Date(timeIntervalSince1970: $0)) } ?? "-"
            out.append("\(k.name): \(k.count), \(k.typical_s.map(span) ?? "-"), \(k.longest_gap_s.map(span) ?? "-") (\(began)), \(f.string(from: Date(timeIntervalSince1970: k.last)))")
        }
        return out.joined(separator: "\n")
    }

    static func kinds(since: Date) -> [Kind] {
        let json = coverageJson(dbPath: DB.url.path, sinceUnix: Int64(since.timeIntervalSince1970))
        return (try? JSONDecoder().decode(Answer.self, from: Data(json.utf8)))?.types ?? []
    }
    static func label(_ mode: UInt8?) -> String {
        switch mode { case 0: "off"; case 1: "on"; case nil: "no answer"; default: "live" }
    }
    static func span(_ s: Double) -> String {
        s < 120 ? "\(Int(s))s" : s < 7200 ? "\(Int(s / 60))m" : String(format: "%.1fh", s / 3600)
    }
}

struct RingSensorsView: View {
    @ObservedObject private var sensors = RingSensors.shared
    @ObservedObject var ring: RingSync
    let sync: () async -> Void
    @State private var report: String?

    var body: some View {
        Form {
            Section {
                if sensors.state.sensors.isEmpty { Text("Sync once to see the ring’s sensors.").foregroundStyle(Obs.ink2) }
                ForEach(sensors.state.sensors) { s in
                    Toggle(isOn: wanted(s.id)) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(s.name).foregroundStyle(Obs.ink)
                            Text(note(s)).font(.footnote).foregroundStyle(Obs.ink2)
                        }
                    }
                }
                Button("Apply and sync now") { Task { await sync(); await load() } }.disabled(ring.busy)
                if ring.busy { HStack(spacing: 10) { ProgressView(); Text(ring.status).font(.footnote) } }
            } header: { Text("Optional sensors") } footer: {
                Text("All are on unless you switch them off. More sensors use more battery.")
            }
            Section {
                if let report {
                    ShareLink("Share recording report", item: report)
                    Text(report).font(.caption.monospaced()).foregroundStyle(Obs.ink2).textSelection(.enabled)
                } else { ProgressView() }
            } header: { Text("Last 7 days") } footer: { Text("Counts and times only. It contains no measurements.") }
        }
        .navigationTitle("Sensors and recording")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private func wanted(_ id: UInt8) -> Binding<Bool> {
        Binding { !sensors.state.unwanted.contains(id) } set: { on in
            if on { sensors.state.unwanted.remove(id) } else { sensors.state.unwanted.insert(id) }
        }
    }
    private func note(_ s: SensorState.Sensor) -> String {
        guard let mode = s.mode else { return "The ring didn’t answer for this sensor" }
        let want = !sensors.state.unwanted.contains(s.id)
        if (mode != 0) == want { return want ? "Recording" : "Off" }
        return want ? "Off. The ring may not allow it" : "Turns off at the next sync"
    }
    private func load() async {
        let since = Date().addingTimeInterval(-7 * 86_400)
        let kinds = await Task.detached { RecordingReport.kinds(since: since) }.value
        report = RecordingReport.text(sensors.state, kinds: kinds, since: since)
    }
}
