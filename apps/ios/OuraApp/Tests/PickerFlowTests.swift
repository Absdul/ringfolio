import XCTest
@testable import OuraApp

/// Stands in for Apple's session. `script` runs when the picker is asked to open.
@MainActor
private final class FakePicker: PickerSource {
    var known: [UUID] = []
    var starts = true
    var script: (FakePicker) -> Void = { _ in }
    var closed = false, shown = 0
    private var handler: (@MainActor (PickerEvent) -> Void)?
    private var done: (@MainActor (Error?) -> Void)?

    func activate(_ handler: @escaping @MainActor (PickerEvent) -> Void) {
        self.handler = handler
        if starts { handler(.ready) }
    }
    func show(_ done: @escaping @MainActor (Error?) -> Void) { shown += 1; self.done = done; script(self) }
    var keeps = false
    func forgetAll() async -> Bool { if keeps { return false }; known = []; return true }
    func close() { closed = true }
    func send(_ e: PickerEvent) { handler?(e) }
    func fail(_ code: Int) { done?(NSError(domain: "test", code: code)) }
}

@MainActor
final class PickerFlowTests: XCTestCase {
    private var made: [FakePicker] = []

    private func flow(_ sources: [FakePicker]) -> PickerFlow {
        made = []
        var left = sources
        return PickerFlow(startLimit: 0.3, openLimit: 0.3) { [unowned self] in
            guard !left.isEmpty else { return nil }
            made.append(left.removeFirst())
            return made.last
        }
    }
    private func picker(_ script: @escaping (FakePicker) -> Void) -> FakePicker { let p = FakePicker(); p.script = script; return p }
    private func failure(_ f: PickerFlow, replacing: Bool = false) async -> PickerFlow.Failure? {
        do { _ = try await f.choose(replacing: replacing); return nil } catch { return error as? PickerFlow.Failure }
    }

    func testChoosingARing() async throws {
        let id = UUID()
        let f = flow([picker { p in p.send(.opened); p.send(.added(id)); p.send(.closed) }])
        let got = try await f.choose()
        XCTAssertEqual(got, id)
        XCTAssertEqual(f.status?.kind, .done)
        // Left open, Apple's session makes iOS report Bluetooth as off.
        XCTAssertTrue(made[0].closed)
    }

    func testASilentPickerIsRetriedOnceAndThenExplained() async {
        let silent = [picker { _ in }, picker { _ in }]
        let f = flow(silent)
        let start = Date()
        guard case .failed(let why)? = await failure(f) else { return XCTFail("expected a failure") }
        XCTAssertTrue(why.contains("didn’t open"))
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        XCTAssertEqual(made.count, 2)
        XCTAssertTrue(silent.allSatisfy(\.closed))
        XCTAssertEqual(f.status, .init(kind: .failed, text: why))
    }

    func testTheSecondTryCanSucceed() async throws {
        let id = UUID()
        let f = flow([picker { _ in }, picker { p in p.send(.opened); p.send(.added(id)); p.send(.closed) }])
        let got = try await f.choose()
        XCTAssertEqual(got, id)
    }

    func testASessionThatNeverStartsIsReported() async {
        let a = FakePicker(), b = FakePicker()
        a.starts = false; b.starts = false
        guard case .failed(let why)? = await failure(flow([a, b])) else { return XCTFail("expected a failure") }
        XCTAssertTrue(why.contains("Bluetooth"))
        XCTAssertEqual(a.shown + b.shown, 0)
    }

    func testAnOpenWindowIsNeverCutShortAndClosingItIsNotRetried() async {
        let slow = picker { p in
            p.send(.opened)
            Task { @MainActor in try? await Task.sleep(nanoseconds: 700_000_000); p.send(.closed) }
        }
        let f = flow([slow])
        let result = await failure(f)
        XCTAssertEqual(result, .cancelled)
        XCTAssertEqual(made.count, 1)
        XCTAssertTrue(slow.closed)
    }

    func testABlockedPickerSaysToRestart() async {
        let result = await failure(flow([picker { $0.fail(500) }, picker { $0.fail(500) }]))
        XCTAssertEqual(result, .stuck)
    }

    func testAKnownRingNeedsNoWindowUnlessReplacing() async throws {
        let old = UUID(), new = UUID()
        let p = picker { p in p.send(.opened); p.send(.added(new)); p.send(.closed) }
        p.known = [old]
        let f = flow([p, p])
        let first = try await f.choose()
        XCTAssertEqual(first, old)
        XCTAssertEqual(p.shown, 0)
        XCTAssertTrue(f.status?.text.contains("no window was needed") ?? false)
        let second = try await f.choose(replacing: true)
        XCTAssertEqual(second, new)
    }

    func testTheWindowWaitsUntilTheRemoveQuestionHasClosed() async throws {
        var steps: [String] = []
        let p = picker { p in steps.append("window"); p.send(.opened); p.send(.pairing); p.send(.added(UUID())); p.send(.closed) }
        p.known = [UUID()]
        let f = PickerFlow(startLimit: 0.3, openLimit: 0.3, settle: { steps.append("settled") }) { p }
        _ = try await f.choose(replacing: true)
        XCTAssertEqual(steps, ["settled", "window"])
    }

    func testKeepingTheOldRingOrFailingToPairIsExplainedOnce() async {
        let keeper = picker { _ in }
        keeper.known = [UUID()]; keeper.keeps = true
        let kept = await failure(flow([keeper]), replacing: true)
        XCTAssertEqual(kept, .kept)
        XCTAssertEqual(keeper.shown, 0)
        let unpaired = await failure(flow([picker { p in p.send(.opened); p.send(.setupFailed); p.send(.closed) }]))
        XCTAssertEqual(unpaired, .unpaired)
        XCTAssertEqual(made.count, 1)
    }

    func testTheReportNeverNamesTheRing() {
        let id = UUID()
        for e in [PickerEvent.added(id), .removed(id)] { XCTAssertFalse(e.text.contains(id.uuidString)) }
    }
}
