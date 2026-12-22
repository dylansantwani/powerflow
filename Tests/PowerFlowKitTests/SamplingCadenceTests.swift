import XCTest
@testable import PowerFlowKit

final class SamplingCadenceTests: XCTestCase {

    private func interval(panel: Bool = false, watts: Bool = false, asleep: Bool = false) -> TimeInterval? {
        SamplingCadence.interval(panelVisible: panel, showsWatts: watts, displayAsleep: asleep)
    }

    func testOpenPanelReadsAtTheSensorRate() {
        XCTAssertEqual(interval(panel: true), Motion.sampleInterval)
        XCTAssertEqual(interval(panel: true, watts: true), Motion.sampleInterval)
    }

    /// The whole point: a closed panel must not cost what an open one does.
    func testClosedPanelReadsLessOften() {
        XCTAssertEqual(interval(), 15)
        XCTAssertEqual(interval(watts: true), 3)
    }

    /// Nothing is visible with the display off, not even an open panel.
    func testNothingIsReadWhileTheDisplaySleeps() {
        for panel in [true, false] {
            for watts in [true, false] {
                XCTAssertNil(interval(panel: panel, watts: watts, asleep: true))
            }
        }
    }

    /// Slack must never let one reading drift into the next one's slot.
    func testToleranceIsAFractionOfTheInterval() {
        XCTAssertEqual(SamplingCadence.tolerance(for: 1, panelVisible: true), 0.1, accuracy: 1e-9)
        XCTAssertEqual(SamplingCadence.tolerance(for: 15, panelVisible: false), 4.5, accuracy: 1e-9)
    }
}
