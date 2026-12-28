import SwiftUI

/// The number shown while measuring: the middle of the last few beats, so that one missed
/// beat doesn't make it jump. The final result comes from the core, over every beat.
struct PulseMeter {
    private(set) var recent: [UInt16] = []
    private(set) var startedAt: Date?
    var bpm: Int? {
        guard recent.count >= 3 else { return nil }
        return Int((60_000 / Double(recent.sorted()[recent.count / 2])).rounded())
    }
    mutating func beat(_ intervalMs: UInt16, at now: Date = Date()) {
        if startedAt == nil { startedAt = now }
        recent = (recent + [intervalMs]).suffix(7)
    }
}

final class PulseListener: HeartRateListener, @unchecked Sendable {
    private let beat: @MainActor (UInt16) -> Void
    init(_ beat: @escaping @MainActor (UInt16) -> Void) { self.beat = beat }
    func onBeat(bpm: UInt16, ibiMs: UInt16) { Task { @MainActor in self.beat(ibiMs) } }
}

/// The last result, kept so it can be shown under the button.
struct PulseReading: Codable, Equatable {
    var bpm: Int
    var at: Date
    private static let key = "pulse.last"
    static func load() -> PulseReading? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
    }
    func save() { UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: Self.key) }
}

/// Opens the check. Sits under heart rate.
struct PulseButton: View {
    @State private var open = false
    @State private var last = PulseReading.load()
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { open = true } label: {
                Label("Measure now", systemImage: "heart.fill")
                    .font(.subheadline.weight(.medium)).foregroundStyle(Obs.ink)
                    .lineLimit(1).minimumScaleFactor(0.8)
                    .padding(.horizontal, 12).frame(minHeight: 44)
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Obs.rule))
            }
            .buttonStyle(.plain)
            .accessibilityHint("Measures your heart rate with the ring for 30 seconds")
            if let last {
                Text("\(last.bpm) bpm, \(last.at.formatted(.relative(presentation: .named)))")
                    .font(Obs.mono(10)).foregroundStyle(Obs.ink2)
            }
        }
        .sheet(isPresented: $open, onDismiss: { last = PulseReading.load() }) { PulseCheckView(ring: .shared) }
    }
}

struct PulseCheckView: View {
    @ObservedObject var ring: RingSync
    @Environment(\.dismiss) private var dismiss
    @State private var meter = PulseMeter()
    @State private var outcome: RingSync.PulseOutcome?
    @State private var run = 0

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Spacer()
                Image(systemName: "heart.fill").font(.system(size: 40)).foregroundStyle(Obs.bad)
                    .symbolEffect(.pulse, isActive: outcome == nil && meter.bpm != nil)
                    .accessibilityHidden(true)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(number).font(Obs.mono(64, .medium)).monospacedDigit().foregroundStyle(Obs.ink)
                    Text("bpm").font(Obs.mono(16)).foregroundStyle(Obs.ink2)
                }
                .accessibilityElement(children: .combine)
                if outcome == nil, let start = meter.startedAt {
                    ProgressView(timerInterval: start...start.addingTimeInterval(Double(RingSync.pulseSeconds)), countsDown: true)
                        .tint(Obs.ink).frame(maxWidth: 240)
                } else if outcome == nil { ProgressView() }
                Text(caption).font(.callout).foregroundStyle(Obs.ink2)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                if outcome != nil {
                    Button("Measure again") { meter = PulseMeter(); outcome = nil; run += 1 }
                        .font(.subheadline.weight(.medium)).frame(minHeight: 44)
                }
                Spacer()
            }
            .padding(24).frame(maxWidth: .infinity).background(Obs.paper)
            .navigationTitle("Heart rate").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button(outcome == nil ? "Stop" : "Done") { dismiss() } } }
        }
        .task(id: run) {
            let found = await ring.measurePulse { meter.beat($0) }
            if case .measured(let bpm) = found { PulseReading(bpm: bpm, at: Date()).save() }
            outcome = found
        }
        .onDisappear { ring.stopPulse() }
    }

    private var number: String {
        if let outcome { if case .measured(let bpm) = outcome { return "\(bpm)" }; return "–" }
        return meter.bpm.map(String.init) ?? "–"
    }
    private var caption: String {
        switch outcome {
        case .measured: "Your average over \(RingSync.pulseSeconds) seconds."
        case .unclear: "No steady pulse. Wear the ring snugly with its sensors on the palm side, rest your hand and try again."
        case .failed(let why): why
        case nil: meter.startedAt == nil ? ring.status : "Keep your hand still."
        }
    }
}
