import SwiftUI

/// Pairing a freshly reset ring, its first sync, and the backup of its key, in that order.
struct PairingGuide: View {
    @ObservedObject var ring: RingSync
    var onSynced: (SyncReport) -> Void
    @State private var confirming = false
    @State private var working = false
    @State private var paired = Keychain.loadKey() != nil
    @State private var synced = false
    @State private var backedUp = KeyBackup.isDone(Keychain.loadKey())

    var body: some View {
        Form {
            Section {
                step(paired, "Pair the ring")
                step(synced, "First sync")
                step(paired && backedUp, "Encrypted backup of the key")
            } footer: {
                if working || !ring.status.isEmpty {
                    HStack(spacing: 10) {
                        if working { ProgressView() }
                        Text(ring.status)
                    }
                    .font(.subheadline).foregroundStyle(Obs.ink).padding(.top, 6)
                }
            }
            if !paired {
                Section {
                    Text("The ring is reset, on its charger, beside this iPhone.")
                    Text("The app it was paired with can’t reach it: its Bluetooth access is off in Settings.")
                    Text("The ring is forgotten in Settings, Bluetooth, if it was listed there.")
                    Button("Pair ring") { confirming = true }.disabled(working || ring.busy)
                } header: { Text("Before you tap Pair") } footer: {
                    Text("A ring may accept a new key only the first time something connects after a reset. Pair before you open any other ring app.")
                }
            } else if !synced {
                Section {
                    Button("Start first sync") { Task { await sync() } }.disabled(working || ring.busy)
                } footer: { Text("Keep the app open and the ring on its charger.") }
            }
            if paired, !working {
                Section { Button("The ring was reset again") { paired = false; synced = false } }
            }
            if paired { BackupSection(onRestored: {}, onSaved: { backedUp = KeyBackup.isDone(Keychain.loadKey()) }) }
        }
        .navigationTitle("Pair a reset ring")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { BluetoothProbe.shared.letGo() }
        .interactiveDismissDisabled(working)
        .confirmationDialog("Has the ring been reset?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Yes, pair it now") { Task { await pair() } }
            Button("Not yet", role: .cancel) {}
        } message: { Text("Ringfolio will give the ring a new key. It never resets the ring.") }
    }

    private func pair() async {
        working = true
        defer { working = false }
        guard await ring.pair() else { return }
        paired = true
        backedUp = false
        // A new connection also proves that the ring kept the key.
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        await sync()
    }

    private func sync() async {
        guard let key = Keychain.loadKey() else { return }
        working = true
        defer { working = false }
        if let report = await ring.run(keyHex: key) { synced = true; onSynced(report) }
    }

    private func step(_ done: Bool, _ title: String) -> some View {
        Label(title, systemImage: done ? "checkmark.circle.fill" : "circle")
            .foregroundStyle(done ? Obs.ink : Obs.ink2)
            .accessibilityValue(done ? "Done" : "Not done")
    }
}
