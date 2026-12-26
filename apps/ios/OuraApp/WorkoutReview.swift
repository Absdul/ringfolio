import SwiftUI

/// A workout found by the shared core, with the person's decision applied.
struct DetectedWorkout: Codable, Identifiable, Equatable {
    var id: String
    var status: String
    var kind: String
    var suggestion: String?
    var start_unix: Int64
    var end_unix: Int64
    var duration_min: Int
    var intensity: String?
    var active_kcal: Double?
    var hr_mean: Double?
    var hr_max: Double?
    var steps: Double?

    var start: Date { Date(timeIntervalSince1970: Double(start_unix)) }
    var end: Date { Date(timeIntervalSince1970: Double(end_unix)) }
    var needsReview: Bool { status == "review" }

    static let kinds = ["walking", "running", "cycling", "strength", "hiking", "swimming", "rowing", "elliptical", "hiit",
                        "yoga", "pilates", "dance", "climbing", "tennis", "soccer", "basketball", "golf", "workout"]
    static func title(_ kind: String) -> String {
        switch kind { case "hiit": "HIIT"; case "strength": "Strength training"; default: kind.capitalized }
    }
    static func symbol(_ kind: String) -> String {
        switch kind {
        case "walking": "figure.walk"; case "running": "figure.run"; case "cycling": "figure.outdoor.cycle"
        case "strength": "dumbbell"; case "hiking": "figure.hiking"; case "swimming": "figure.pool.swim"
        case "rowing": "figure.rower"; case "yoga": "figure.yoga"; default: "figure.mixed.cardio"
        }
    }

    /// The older day views read this shape.
    var session: WorkoutSession {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH:mm"
        return WorkoutSession(start: f.string(from: start), end: f.string(from: end), durationMin: duration_min,
                              label: Self.title(kind), isWorkout: 1)
    }
}

struct WorkoutsView: View {
    let workouts: [DetectedWorkout]
    let onChange: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var editing: DetectedWorkout?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                let review = workouts.filter(\.needsReview)
                if !review.isEmpty {
                    Section("Was this a workout?") { ForEach(review) { reviewRow($0) } }
                }
                let kept = workouts.filter { $0.status == "saved" || $0.status == "confirmed" }
                Section("Workouts") {
                    if kept.isEmpty { Text("Workouts appear here after a sync.").foregroundStyle(Obs.muted) }
                    ForEach(kept) { w in
                        Button { editing = w } label: { summary(w) }.foregroundStyle(Obs.ink)
                    }
                }
                if let error { Text(error).foregroundStyle(Obs.bad) }
            }
            .navigationTitle("Workouts")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
            .sheet(item: $editing) { w in
                WorkoutEditor(workout: w) { decision, kind, span in decide(w, decision, kind, span) }
            }
        }
        .tint(Obs.ink)
    }

    private func summary(_ w: DetectedWorkout) -> some View {
        HStack(spacing: 12) {
            Image(systemName: DetectedWorkout.symbol(w.kind)).frame(width: 26).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(DetectedWorkout.title(w.kind)).font(.body.weight(.medium))
                Text(detail(w)).font(.footnote).foregroundStyle(Obs.ink2)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func detail(_ w: DetectedWorkout) -> String {
        var parts = [w.start.formatted(date: .abbreviated, time: .shortened), "\(w.duration_min) min"]
        if let i = w.intensity { parts.append(i) }
        if let k = w.active_kcal, k > 0 { parts.append("about \(Int(k)) kcal") }
        if let h = w.hr_mean { parts.append("\(Int(h)) bpm average") }
        return parts.joined(separator: " · ")
    }

    private func reviewRow(_ w: DetectedWorkout) -> some View {
        let guess = w.suggestion ?? w.kind
        return VStack(alignment: .leading, spacing: 10) {
            summary(w)
            if let s = w.suggestion {
                Text("Looks like \(DetectedWorkout.title(s).lowercased())").font(.footnote).foregroundStyle(Obs.ink2)
            }
            HStack {
                Button("Save as \(DetectedWorkout.title(guess).lowercased())") { decide(w, "confirmed", guess, nil) }
                    .buttonStyle(.borderedProminent)
                Button("Edit") { editing = w }.buttonStyle(.bordered)
                Button("Not a workout") { decide(w, "dismissed", nil, nil) }.buttonStyle(.bordered)
            }
            .font(.footnote)
        }
        .padding(.vertical, 4)
    }

    private func decide(_ w: DetectedWorkout, _ decision: String, _ kind: String?, _ span: (Date, Date)?) {
        do {
            try decideWorkout(dbPath: DB.url.path, id: w.id, decision: decision, kind: kind,
                              startUnix: span.map { Int64($0.0.timeIntervalSince1970) },
                              endUnix: span.map { Int64($0.1.timeIntervalSince1970) })
            error = nil
            onChange()
            let from = min(w.start, span?.0 ?? w.start)
            Task { await HealthExport.shared.export(changedFrom: from) }
        } catch { self.error = "Couldn’t save that change. Try again." }
    }
}

private struct WorkoutEditor: View {
    let workout: DetectedWorkout
    let save: (String, String?, (Date, Date)?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var kind = ""
    @State private var start = Date()
    @State private var end = Date()

    var body: some View {
        NavigationStack {
            Form {
                Picker("Activity", selection: $kind) {
                    ForEach(DetectedWorkout.kinds, id: \.self) { Text(DetectedWorkout.title($0)).tag($0) }
                }
                DatePicker("Start", selection: $start)
                DatePicker("End", selection: $end, in: start.addingTimeInterval(60)...)
                Button("Not a workout", role: .destructive) { save("dismissed", nil, nil); dismiss() }
            }
            .navigationTitle("Edit workout")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let moved = start != workout.start || end != workout.end
                        save("confirmed", kind, moved ? (start, end) : nil); dismiss()
                    }
                    .disabled(end <= start)
                }
            }
        }
        .onAppear { kind = workout.suggestion ?? workout.kind; start = workout.start; end = workout.end }
    }
}

// MARK: scores

struct DailyScores: Codable {
    struct Component: Codable, Identifiable {
        var key: String; var score: Double; var weight: Double
        var id: String { key }
        var title: String {
            ["hrv": "Heart rate variability", "resting_hr": "Overnight heart rate", "sleep": "Last night’s sleep",
             "sleep_balance": "Sleep balance", "skin_temp": "Skin temperature", "yesterday_load": "Yesterday’s activity",
             "goal": "Daily goal", "weekly_minutes": "Active minutes this week", "hourly_movement": "Moving each hour"][key] ?? key
        }
    }
    struct Score: Codable { var score: Double?; var status: String; var components: [Component]?; var nights: Int?; var nights_needed: Int? }
    struct Stress: Codable { var status: String; var stressed_min: Int?; var restored_min: Int?; var measured_min: Int? }
    struct Resilience: Codable { var status: String; var level: String?; var days: Int?; var days_needed: Int? }
    var date: String?
    var readiness: Score?
    var activity: Score?
    var stress: Stress?
    var resilience: Resilience?
}

struct ScoresCard: View {
    let scores: DailyScores
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ObsTag("today, estimated")
            row("Readiness", scores.readiness)
            row("Activity", scores.activity)
            line("Daytime stress", stressText)
            line("Resilience", resilienceText)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func row(_ title: String, _ s: DailyScores.Score?) -> some View {
        if let s, let value = s.score {
            DisclosureGroup {
                ForEach(s.components ?? []) { c in
                    LabeledContent(c.title, value: "\(Int(c.score))").font(.footnote).foregroundStyle(Obs.ink2)
                }
            } label: { line(title, "\(Int(value))") }
        } else { line(title, waiting(s)) }
    }
    private func line(_ title: String, _ value: String) -> some View {
        LabeledContent(title, value: value).font(.subheadline).foregroundStyle(Obs.ink)
    }
    private func waiting(_ s: DailyScores.Score?) -> String {
        guard let s, s.status == "learning" else { return "No data yet" }
        return "Learning, night \(s.nights ?? 0) of \(s.nights_needed ?? 3)"
    }
    private var stressText: String {
        guard let s = scores.stress, s.status == "ready" else { return scores.stress?.status == "learning" ? "Learning" : "No data yet" }
        return "\(s.stressed_min ?? 0) min raised, \(s.restored_min ?? 0) min calm"
    }
    private var resilienceText: String {
        guard let r = scores.resilience else { return "No data yet" }
        return r.level?.capitalized ?? "Learning, day \(r.days ?? 0) of \(r.days_needed ?? 14)"
    }
}
