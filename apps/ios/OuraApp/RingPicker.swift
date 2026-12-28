import AccessorySetupKit
import CoreBluetooth
import SwiftUI
import UIKit

/// Apple's accessory picker. From iOS 26, only apps that set up their accessory this way are
/// started again by Bluetooth after being swiped away. Declaring it in Info.plist also means
/// iOS shows this app no other Bluetooth device, so on iOS 18+ it replaces scanning entirely.
///
/// The ring's advert also carries Oura's company ID, 0x02B2. Info.plist has to list it or the
/// picker says "No Accessory Found", even though the service matches. It must not be set on
/// the descriptor as well: iOS 27 is reported to end the app for that.
///
/// Apple's session and ordinary Bluetooth exclude each other: while the session is open iOS can
/// report Bluetooth as off. So it is closed as soon as there is an answer; access is kept.
///
/// It always searches. iOS can also be asked to hand over a ring found by scanning, but that
/// request can be ignored without an error and leave the picker blocked.
///
/// Choosing a ring only grants access. It sends the ring nothing.
@MainActor
enum RingPicker {
    nonisolated static var isRequired: Bool {
        if #available(iOS 18, *) { return true } else { return false }
    }

    static let flow = PickerFlow(settle: { await settle() }, open: {
        if #available(iOS 18, *) { return ApplePicker() } else { return nil }
    })

    /// Lets iOS do the Bluetooth pairing inside its own window. Without it, iOS never linked to
    /// a ring that had just been reset. Some iOS versions are reported to fail that way round
    /// instead, so pairing switches between the two after a failed connection.
    static var pairsInWindow: Bool {
        get { !UserDefaults.standard.bool(forKey: "ring.picker.plain") }
        set { UserDefaults.standard.set(!newValue, forKey: "ring.picker.plain") }
    }

    /// iOS refuses to open the picker while its "remove accessory" question is still closing.
    private static func settle() async {
        var steady = 0
        for _ in 0..<50 where steady < 4 {
            try? await Task.sleep(nanoseconds: 200_000_000)
            steady = UIApplication.shared.applicationState == .active ? steady + 1 : 0
        }
    }

    /// `replacing` forgets the earlier choice first: a factory-reset ring can come back
    /// with a different Bluetooth identity.
    static func choose(replacing: Bool = false) async throws -> UUID {
        guard UIApplication.shared.applicationState == .active else {
            throw PickerFlow.Failure.failed("Ringfolio has to be open on screen.")
        }
        // The picker refuses to open while the app holds a Bluetooth manager.
        BackgroundSync.shared.letGo()
        BluetoothProbe.shared.letGo()
        return try await flow.choose(replacing: replacing)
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

enum PickerEvent: Equatable {
    case ready, opened, closed, ended, pairing, setupFailed
    case added(UUID?), removed(UUID?)
    case other(String)

    /// For the report. Never includes the ring's identifier.
    var text: String {
        switch self {
        case .ready: "iOS is ready"
        case .opened: "window opened"
        case .closed: "window closed"
        case .ended: "iOS ended the session"
        case .pairing: "iOS is pairing with the ring"
        case .setupFailed: "iOS couldn’t set the ring up"
        case .added(let id): id == nil ? "ring added without an identifier" : "ring added"
        case .removed: "ring removed"
        case .other(let what): what
        }
    }
}

/// The few things needed from Apple's session, so tests can stand in for it.
@MainActor
protocol PickerSource: AnyObject {
    var known: [UUID] { get }
    func activate(_ handler: @escaping @MainActor (PickerEvent) -> Void)
    func show(_ done: @escaping @MainActor (Error?) -> Void)
    /// False if the person chose to keep the ring.
    func forgetAll() async -> Bool
    func close()
}

/// Runs one choice from tap to answer. Every wait before the window is visible has a limit,
/// and what is happening is always in `status`.
@MainActor
final class PickerFlow: ObservableObject {
    enum Failure: LocalizedError, Equatable {
        case cancelled, busy, stuck, kept, unpaired, failed(String)
        var errorDescription: String? {
            switch self {
            case .cancelled: "No ring was chosen. Keep it on its charger beside the iPhone and try again."
            case .busy: "Apple’s ring picker is already being opened."
            case .stuck: "iOS thinks a picker is still open. Restart the iPhone, then try again."
            case .kept: "The ring has to be chosen again. Tap Pair again, and allow it when iPhone asks to remove the accessory."
            case .unpaired: "iPhone couldn’t finish Bluetooth pairing with the ring. No key was sent."
            case .failed(let why): why
            }
        }
        var worthRetrying: Bool { ![.cancelled, .kept, .unpaired].contains(self) }
    }
    struct Status: Equatable {
        enum Kind { case working, done, failed }
        var kind: Kind
        var text: String
    }

    @Published var status: Status?
    private let open: () -> PickerSource?
    private let settle: () async -> Void
    private var setupFailed = false
    private let startLimit: TimeInterval
    private let openLimit: TimeInterval
    private var source: PickerSource?
    private var session = 0
    private var attempt = 0
    private var ready = false
    private var opened = false
    private var busy = false
    private var reused = false
    private var picked: UUID?
    private var waiting: CheckedContinuation<UUID, Error>?

    init(startLimit: TimeInterval = 5, openLimit: TimeInterval = 8, settle: @escaping () async -> Void = {},
         open: @escaping () -> PickerSource?) {
        self.startLimit = startLimit
        self.openLimit = openLimit
        self.open = open
        self.settle = settle
    }

    func choose(replacing: Bool = false) async throws -> UUID {
        guard !busy else { throw Failure.busy }
        busy = true
        reused = false
        defer { busy = false }
        do {
            let id: UUID
            do {
                id = try await once(replacing: replacing)
            } catch let first as Failure where first.worthRetrying {
                // One more try with a new session, in case iOS lost track of the old one.
                note("first try failed: \(first.localizedDescription)")
                drop()
                say(.working, "That didn’t open. Trying again…")
                id = try await once(replacing: replacing)
            }
            drop()
            say(.done, reused ? "iOS already has your ring, so no window was needed." : "Ring chosen.")
            return id
        } catch {
            drop()
            note("gave up: \(error.localizedDescription)")
            say(.failed, error.localizedDescription)
            throw error
        }
    }

    func say(_ kind: Status.Kind, _ text: String) { status = Status(kind: kind, text: text) }

    private func note(_ text: String) {
        ProbeLog.shared.event("picker: " + text, locked: false)
        dlog("picker", text)
    }

    private func drop() {
        session += 1   // late events from the old session no longer count
        source?.close()
        source = nil
        ready = false
    }

    private func once(replacing: Bool) async throws -> UUID {
        say(.working, "Starting Apple’s ring picker…")
        if source == nil {
            guard let new = open() else { throw Failure.failed("This needs iOS 18 or later.") }
            session += 1
            let mine = session
            source = new
            new.activate { [weak self] event in
                guard let self, self.session == mine else { return }
                self.handle(event)
            }
        }
        let deadline = Date().addingTimeInterval(startLimit)
        while !ready, source != nil, Date() < deadline { try await Task.sleep(nanoseconds: 50_000_000) }
        guard ready, let source else { throw Failure.failed("iOS didn’t start its ring picker. Check that Bluetooth is on, then try again.") }

        if replacing {
            if !source.known.isEmpty {
                say(.working, "Allow iPhone to remove the ring, so it can be chosen again.")
                guard await source.forgetAll() else { throw Failure.kept }
                await settle()
            }
        } else if let known = source.known.first {
            note("iOS already has the ring, no window needed")
            reused = true
            return known
        }
        say(.working, "Opening Apple’s ring picker…")
        note("asking iOS to open it")
        picked = nil
        opened = false
        setupFailed = false
        attempt += 1
        let mine = attempt
        return try await withCheckedThrowingContinuation { c in
            waiting = c
            source.show { [weak self] error in
                guard let self, self.attempt == mine, let error else { return }   // success arrives as events
                // 500 is Apple's "picker already active".
                self.finish(.failure((error as NSError).code == 500 ? Failure.stuck
                    : Failure.failed("Apple’s ring picker didn’t open: \(error.localizedDescription)")))
            }
            Task { @MainActor [weak self, openLimit] in
                try? await Task.sleep(nanoseconds: UInt64(openLimit * 1_000_000_000))
                guard let self, self.attempt == mine, !self.opened else { return }
                self.finish(.failure(Failure.failed("iOS didn’t open its ring picker. Close and reopen Ringfolio, then try again.")))
            }
        }
    }

    private func handle(_ event: PickerEvent) {
        note(event.text)
        switch event {
        case .ready: ready = true
        case .opened:
            opened = true
            say(.working, "Choose your ring in Apple’s window.")
        case .added(let id):
            opened = true
            picked = id
        case .pairing: say(.working, "Pairing. Accept the request if iPhone shows one.")
        case .setupFailed: setupFailed = true
        case .closed: finish(picked.map(Result.success) ?? .failure(setupFailed ? Failure.unpaired : .cancelled))
        case .removed(let id):
            if let id, RingSync.savedPeripheralID == id { RingSync.shared.forgetPeripheral() }
        case .ended:
            source = nil
            ready = false
            finish(.failure(Failure.failed("iOS closed the ring picker.")))
        case .other: break
        }
    }

    private func finish(_ result: Result<UUID, Error>) {
        let c = waiting
        waiting = nil
        c?.resume(with: result)
    }
}

@available(iOS 18, *)
@MainActor
private final class ApplePicker: PickerSource {
    private let session = ASAccessorySession()

    var known: [UUID] { session.accessories.compactMap(\.bluetoothIdentifier) }

    func activate(_ handler: @escaping @MainActor (PickerEvent) -> Void) {
        session.activate(on: .main) { event in
            // Arrives several times a second and says nothing the app needs.
            if event.eventType == .accessoryChanged { return }
            let id = event.accessory?.bluetoothIdentifier
            let mapped: PickerEvent = switch event.eventType {
            case .activated: .ready
            case .pickerDidPresent: .opened
            case .pickerDidDismiss: .closed
            case .accessoryAdded: .added(id)
            case .accessoryRemoved: .removed(id)
            case .invalidated: .ended
            case .pickerSetupPairing: .pairing
            case .pickerSetupFailed: .setupFailed
            default: .other("event \(event.eventType.rawValue)")
            }
            MainActor.assumeIsolated { handler(mapped) }
        }
    }

    func show(_ done: @escaping @MainActor (Error?) -> Void) {
        let look = ASDiscoveryDescriptor()
        look.bluetoothServiceUUID = RingUUID.service
        if RingPicker.pairsInWindow { look.supportedOptions = [.bluetoothPairingLE] }
        let item = ASPickerDisplayItem(name: "Oura Ring", productImage: RingPicker.productImage(), descriptor: look)
        session.showPicker(for: [item]) { error in
            Task { @MainActor in done(error) }
        }
    }

    func forgetAll() async -> Bool {
        for old in session.accessories {
            do { try await session.removeAccessory(old) } catch { return false }
        }
        return true
    }

    func close() { session.invalidate() }
}

/// What the picker is doing, shown right where it was started.
struct PickerStatusView: View {
    @ObservedObject var flow: PickerFlow
    var body: some View {
        if let s = flow.status {
            HStack(spacing: 10) {
                switch s.kind {
                case .working: ProgressView()
                case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(Obs.bad)
                }
                Text(s.text).font(.footnote).foregroundStyle(Obs.ink)
            }
            .accessibilityElement(children: .combine)
        }
    }
}
