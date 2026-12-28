import SwiftUI

/// Phase 1: proves what this install can do before the ring is touched.
struct CapabilityView: View {
    @ObservedObject private var log = ProbeLog.shared
    @ObservedObject private var picker = RingPicker.flow
    @Environment(\.scenePhase) private var phase
    @State private var testingHealth = false
    var openDashboard: () -> Void
    @State private var pairing = false

    private var results: [ProbeResult] { log.results.values.sorted { $0.id < $1.id } }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("These checks never pair with, reset or send commands to your ring.")
                        .font(.subheadline).foregroundStyle(Obs.ink2)
                }
                Section("Run in order") {
                    Button {
                        testingHealth = true
                        Task { await HealthProbe().run(); testingHealth = false }
                    } label: { step(1, "Test Apple Health", "Allow every type when asked. Test entries are removed.") }
                        .disabled(testingHealth)
                    Button { LockedProbe.shared.arm() } label: { step(2, "Test while locked", "Tap, then lock the phone straight away for 40 seconds.") }
                    Button { BluetoothProbe.shared.scan() } label: { step(3, "Find my ring", "Bluetooth only. Nothing is sent to it.") }
                        .disabled(picker.status?.kind == .working)
                    PickerStatusView(flow: picker)
                    Button { BluetoothProbe.shared.armWake() } label: { step(4, "Test background wake-up", "Move the ring away for a few minutes, then back.") }
                    Button { BluetoothProbe.shared.armRelaunch() } label: { step(5, "Test after swiping away", "Follow the instructions that appear under Results.") }
                    Button { MotionProbe.run() } label: { step(6, "Check motion history", "Optional.") }
                }
                Section("Results") {
                    if results.isEmpty { Text("Nothing tested yet.").foregroundStyle(Obs.muted) }
                    ForEach(results) { r in
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: symbol(r.state)).foregroundStyle(color(r.state)).frame(width: 20)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(r.title).font(.subheadline.weight(.medium))
                                Text(r.detail).font(.footnote).foregroundStyle(Obs.ink2)
                            }
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("\(r.title), \(r.state.rawValue). \(r.detail)")
                    }
                }
                Section {
                    ShareLink("Share report", item: log.report())
                    Button("Stop the wake-up test") { BluetoothProbe.shared.disarm() }
                    Button("Open dashboard", action: openDashboard)
                    if RingSafety.pairingEnabled { Button("Pair a freshly reset ring") { pairing = true } }
                } footer: { Text("The report contains test outcomes only, no health values or account details.") }
            }
            .navigationTitle("Capability check")
            .navigationDestination(isPresented: $pairing) { PairingGuide(ring: .shared) { _ in } }
        }
        .tint(Obs.ink)
        .task { refreshSigning(); await LockedProbe.shared.confirmIfNeeded() }
        .onChange(of: phase) { _, now in
            if now == .active { refreshSigning(); Task { await LockedProbe.shared.confirmIfNeeded() } }
        }
    }

    private func refreshSigning() {
        guard let p = SigningProfile.current() else {
            return log.set("00-signing", "Signing", .info, "No signing profile found (normal in a simulator).")
        }
        let until = p.expires?.formatted(date: .abbreviated, time: .shortened) ?? "unknown"
        log.set("00-signing", "Signing", p.hasHealthKit ? .pass : .fail,
                (p.hasHealthKit ? "Includes Apple Health." : "Apple Health permission was dropped when the app was signed.") + " Valid until \(until).")
    }

    private func step(_ n: Int, _ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(n). \(title)").font(.body.weight(.medium)).foregroundStyle(Obs.ink)
            Text(detail).font(.footnote).foregroundStyle(Obs.ink2)
        }
    }
    private func symbol(_ s: ProbeResult.State) -> String {
        switch s { case .pass: "checkmark.circle.fill"; case .fail: "xmark.octagon.fill"; case .info: "info.circle"; case .waiting: "clock" }
    }
    private func color(_ s: ProbeResult.State) -> Color {
        switch s { case .pass: .green; case .fail: Obs.bad; case .info, .waiting: Obs.muted }
    }
}
