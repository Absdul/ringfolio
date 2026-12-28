import AccessorySetupKit
import CoreBluetooth
import UIKit

/// Apple's accessory picker. From iOS 26, only apps that set up their accessory this way are
/// started again by Bluetooth after being swiped away. Declaring it in Info.plist also means
/// iOS shows this app no other Bluetooth device, so on iOS 18+ it replaces scanning entirely.
///
/// The ring's advert also carries Oura's company ID, 0x02B2. Info.plist has to list it or the
/// picker says "No Accessory Found", even though the service matches. It must not be set on
/// the descriptor as well: iOS 27 is reported to end the app for that.
///
/// Choosing a ring only grants access. It sends the ring nothing.
@MainActor
enum RingPicker {
    enum Failure: LocalizedError {
        case cancelled, failed(String)
        var errorDescription: String? {
            switch self {
            case .cancelled: "No ring was chosen."
            case .failed(let why): "Apple’s ring picker didn’t open: \(why)"
            }
        }
    }

    nonisolated static var isRequired: Bool {
        if #available(iOS 18, *) { return true } else { return false }
    }

    /// `replacing` forgets the earlier choice first: a factory-reset ring can come back
    /// with a different Bluetooth identity.
    static func choose(replacing: Bool = false) async throws -> UUID {
        guard #available(iOS 18, *) else { throw Failure.failed("it needs iOS 18") }
        // The picker refuses to open while the app holds a Bluetooth manager.
        BackgroundSync.shared.letGo()
        BluetoothProbe.shared.letGo()
        return try await PickerSession.shared.choose(replacing: replacing)
    }

    /// A ring an earlier build found by scanning. iOS can hand it over without searching.
    nonisolated static func earlierRing(_ d: UserDefaults = .standard) -> UUID? {
        guard !d.bool(forKey: "ring.picker.handover.tried") else { return nil }
        return d.string(forKey: "capability.ble.peripheral").flatMap(UUID.init(uuidString:))
    }

    static func note(_ text: String) {
        ProbeLog.shared.event("picker: " + text, locked: false)
        dlog("picker", text)
    }

    static func productImage() -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 180, height: 120)).image { c in
            let ring = CGRect(x: 48, y: 18, width: 84, height: 84)
            c.cgContext.setLineWidth(15)
            c.cgContext.setStrokeColor(UIColor.systemGray.cgColor)
            c.cgContext.strokeEllipse(in: ring)
            c.cgContext.setLineWidth(3)
            c.cgContext.setStrokeColor(UIColor.systemGray3.cgColor)
            c.cgContext.strokeEllipse(in: ring.insetBy(dx: -4, dy: -4))
        }
    }
}

@available(iOS 18, *)
@MainActor
private final class PickerSession {
    static let shared = PickerSession()
    private let session = ASAccessorySession()
    private var ready = false
    private var broken = false
    private var picked: UUID?
    private var attempt = 0
    private var waiting: CheckedContinuation<UUID, Error>?

    private init() {
        session.activate(on: .main) { [weak self] event in
            let kind = event.eventType, id = event.accessory?.bluetoothIdentifier
            MainActor.assumeIsolated { self?.handle(kind, id) }
        }
    }

    private func handle(_ kind: ASAccessoryEventType, _ id: UUID?) {
        RingPicker.note(Self.name(kind) + (id == nil ? "" : ", ring identified"))
        switch kind {
        case .activated: ready = true
        case .migrationComplete:
            picked = id ?? session.accessories.compactMap(\.bluetoothIdentifier).first
            if let picked { finish(.success(picked)) }
        case .accessoryAdded: picked = id
        case .accessoryRemoved: if let id, RingSync.savedPeripheralID == id { RingSync.shared.forgetPeripheral() }
        case .pickerDidDismiss: finish(picked.map(Result.success) ?? .failure(RingPicker.Failure.cancelled))
        case .invalidated:
            broken = true
            finish(.failure(RingPicker.Failure.failed("the session ended")))
        default: break
        }
    }

    private static func name(_ kind: ASAccessoryEventType) -> String {
        switch kind {
        case .activated: "ready"
        case .accessoryAdded: "ring added"
        case .accessoryRemoved: "ring removed"
        case .accessoryChanged: "ring changed"
        case .migrationComplete: "handed over"
        case .pickerDidPresent: "opened"
        case .pickerDidDismiss: "closed"
        case .invalidated: "session ended"
        default: "event \(kind.rawValue)"
        }
    }

    private func finish(_ result: Result<UUID, Error>) {
        let c = waiting
        waiting = nil
        c?.resume(with: result)
    }

    func choose(replacing: Bool) async throws -> UUID {
        guard waiting == nil else { throw RingPicker.Failure.failed("it is already open") }
        for _ in 0..<50 where !ready && !broken { try await Task.sleep(nanoseconds: 100_000_000) }
        guard ready, !broken else { throw RingPicker.Failure.failed("iOS didn’t start it") }
        if replacing {
            for old in session.accessories { try await session.removeAccessory(old) }
        } else if let known = session.accessories.compactMap(\.bluetoothIdentifier).first {
            return known
        }
        let look = ASDiscoveryDescriptor()
        look.bluetoothServiceUUID = RingUUID.service
        let image = RingPicker.productImage()
        // Tried once. A hand-over that fails must not stand in the way of searching.
        if !replacing, let earlier = RingPicker.earlierRing() {
            UserDefaults.standard.set(true, forKey: "ring.picker.handover.tried")
            let known = ASMigrationDisplayItem(name: "Oura Ring", productImage: image, descriptor: look)
            known.peripheralIdentifier = earlier
            RingPicker.note("handing over the ring found earlier")
            do { return try await show(known) } catch { RingPicker.note("hand-over failed: \(error.localizedDescription)") }
            guard !broken else { throw RingPicker.Failure.failed("the session ended") }
        }
        RingPicker.note("searching")
        return try await show(ASPickerDisplayItem(name: "Oura Ring", productImage: image, descriptor: look))
    }

    private func show(_ item: ASPickerDisplayItem) async throws -> UUID {
        picked = nil
        attempt += 1
        return try await withCheckedThrowingContinuation { c in
            waiting = c
            // A hand-over has no list to choose from, so it should never keep anyone waiting.
            if item is ASMigrationDisplayItem {
                let mine = attempt
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 60_000_000_000)
                    if attempt == mine { finish(.failure(RingPicker.Failure.failed("no answer"))) }
                }
            }
            session.showPicker(for: [item]) { [weak self] error in
                guard let error else { return }   // success arrives as events
                Task { @MainActor in self?.finish(.failure(RingPicker.Failure.failed(error.localizedDescription))) }
            }
        }
    }
}
