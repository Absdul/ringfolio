import AccessorySetupKit
import CoreBluetooth
import UIKit

/// Apple's accessory picker. From iOS 26, only apps that set up their accessory this way are
/// started again by Bluetooth after being swiped away. Declaring it in Info.plist also means
/// iOS shows this app no other Bluetooth device, so on iOS 18+ it replaces scanning entirely.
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
    private var waiting: CheckedContinuation<UUID, Error>?

    private init() {
        session.activate(on: .main) { [weak self] event in
            let kind = event.eventType, id = event.accessory?.bluetoothIdentifier
            MainActor.assumeIsolated { self?.handle(kind, id) }
        }
    }

    private func handle(_ kind: ASAccessoryEventType, _ id: UUID?) {
        switch kind {
        case .activated: ready = true
        case .accessoryAdded: picked = id
        case .accessoryRemoved: if let id, RingSync.savedPeripheralID == id { RingSync.shared.forgetPeripheral() }
        case .pickerDidDismiss: finish(picked.map(Result.success) ?? .failure(RingPicker.Failure.cancelled))
        case .invalidated:
            broken = true
            finish(.failure(RingPicker.Failure.failed("the session ended")))
        default: break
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
        let item = ASPickerDisplayItem(name: "Oura Ring", productImage: RingPicker.productImage(), descriptor: look)
        picked = nil
        return try await withCheckedThrowingContinuation { c in
            waiting = c
            session.showPicker(for: [item]) { [weak self] error in
                guard let error else { return }   // success arrives as events
                Task { @MainActor in self?.finish(.failure(RingPicker.Failure.failed(error.localizedDescription))) }
            }
        }
    }
}
