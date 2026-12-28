import SwiftUI

/// Which optional sensors should record, and what the ring last said about them. A reset
/// leaves them as the ring likes, so they are checked during syncs and switched back on.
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

    /// Goes along with a sync, on its sign-in: the ring hangs up on a second one. Only the
    /// first attempt asks, so a sensor problem can never keep the data from arriving.
    func plan(source: String, attempt: Int) -> SensorPlan? {
        attempt == 1 && state.isDue(source: source) ? SensorPlan(unwanted: Data(state.unwanted.sorted())) : nil
    }

    func note(_ report: SyncReport, source: String) {
        state.note(sync: source)
        guard let ring = report.ring else { return }
        if let percent = ring.batteryPct { state.note(battery: Int(percent)) }
        state.sensors = ring.features.map { .init(id: $0.id, name: $0.name, mode: $0.mode) }
        // A ring that answered nothing is asked again next time.
        if state.sensors.contains(where: { $0.mode != nil }) { state.checked = Date() }
        dlog("sensors", state.sensors.map { "\($0.id):\($0.mode.map(String.init) ?? "-")" }.joined(separator: ","))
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
