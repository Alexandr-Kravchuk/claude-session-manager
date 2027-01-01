import XCTest
@testable import ClaudeBar

final class PaceTests: XCTestCase {
    private func window(_ used: Double, elapsed: Double, hours: Double = 5) -> RateWindow {
        let duration = hours * 3600
        return RateWindow(usedPercent: used, windowDuration: duration,
                          resetsAt: Date().addingTimeInterval(duration * (1 - elapsed)))
    }

    private func evaluate(_ session: RateWindow, weekly: RateWindow? = nil,
                          model: RateWindow? = nil) -> Recommender {
        let snapshot = UsageSnapshot(session: session, weekly: weekly, scopedWeekly: model,
                                     scopedModelName: "Fable")
        return Recommender(snapshot: snapshot, newPaceUI: true)
    }

    func testHealthyWindows() {
        let session = window(7, elapsed: 0.4)
        let weekly = window(4, elapsed: 0.187, hours: 168)
        let model = window(0, elapsed: 0.187, hours: 168)
        XCTAssertEqual(session.projectedLeftAtReset ?? -1, 82.5, accuracy: 0.1)
        XCTAssertEqual(weekly.projectedLeftAtReset ?? -1, 78.6, accuracy: 0.1)
        XCTAssertEqual(model.remainingLabel, "100%")
        XCTAssertEqual(evaluate(session, weekly: weekly, model: model).recommend().urgency, .low)
    }

    func testSmallPositiveBalanceLastsUntilReset() {
        let session = window(96, elapsed: 0.98)
        let weekly = window(96, elapsed: 0.98, hours: 168)
        XCTAssertEqual(session.paceTier(kind: .session), .hot)
        XCTAssertEqual(weekly.paceTier(kind: .weekly), .hot)
        XCTAssertEqual(evaluate(session).recommend().urgency, .medium)
        XCTAssertEqual(evaluate(window(7, elapsed: 0.4), weekly: weekly).recommend().urgency, .medium)
        XCTAssertEqual(window(99.9, elapsed: 0.7).remainingLabel, "<1%")
    }

    func testWeeklyOverrunAfterWarmup() {
        XCTAssertEqual(window(8, elapsed: 0.04, hours: 168).paceTier(kind: .weekly), .early)
        let weekly = window(8, elapsed: 0.06, hours: 168)
        XCTAssertEqual(weekly.paceTier(kind: .weekly), .runsOut)
        XCTAssertTrue(weekly.runsOutCaption.hasPrefix("Runs out in"))
        XCTAssertEqual(evaluate(window(10, elapsed: 0.85), weekly: window(99, elapsed: 0.7, hours: 168))
            .recommend().urgency, .high)
    }

    func testModelOverrunOverridesHealthyGeneralLimits() {
        let rec = evaluate(window(7, elapsed: 0.4), weekly: window(30, elapsed: 0.4, hours: 168),
                           model: window(60, elapsed: 0.4, hours: 168))
        XCTAssertEqual(rec.windowUrgencies().weekly, .high)
        XCTAssertTrue(rec.recommend().headline.contains("Fable"))
        XCTAssertEqual(rec.recommend().urgency, .high)
    }

    func testExhaustionVersusForecast() {
        let empty = window(100, elapsed: 0.5)
        XCTAssertEqual(empty.runsOutCaption, "Exhausted")
        XCTAssertEqual(evaluate(empty).recommend().urgency, .critical)
        let fast = window(50, elapsed: 0.05)
        XCTAssertEqual(fast.paceTier(kind: .session), .runsOut)
        XCTAssertTrue(fast.runsOutCaption.hasPrefix("Runs out in"))
        XCTAssertEqual(evaluate(window(36, elapsed: 0.4)).recommend().urgency, .medium)
    }
}
