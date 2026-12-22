import XCTest
@testable import PowerFlowKit

private func sample(_ pid: Int32, _ ppid: Int32, _ name: String, _ nj: UInt64) -> ProcessSample {
    ProcessSample(pid: pid, ppid: ppid, name: name, energyNanojoules: nj)
}

private func index(_ s: [ProcessSample]) -> [Int32: ProcessSample] {
    Dictionary(uniqueKeysWithValues: s.map { ($0.pid, $0) })
}

final class AppPowerAggregatorTests: XCTestCase {

    /// A joule per second is a watt; the interval must actually divide.
    func testWattsAreEnergyOverTime() {
        let before = index([sample(10, 1, "App", 0)])
        let after = [sample(10, 1, "App", 4_000_000_000)]   // 4 J
        let rows = AppPowerAggregator.aggregate(previous: before, current: after, interval: 2)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].watts, 2.0, accuracy: 1e-9)
    }

    /// A browser's helpers must land on the browser, not bury everything else
    /// under twenty anonymous rows.
    func testHelpersFoldIntoTheOwningApp() {
        let before = index([
            sample(10, 1, "Google Chrome", 0),
            sample(11, 10, "Google Chrome Helper", 0),
            sample(12, 11, "Google Chrome Helper (Renderer)", 0),
            sample(20, 1, "Notes", 0),
        ])
        let after = [
            sample(10, 1, "Google Chrome", 1_000_000_000),
            sample(11, 10, "Google Chrome Helper", 2_000_000_000),
            sample(12, 11, "Google Chrome Helper (Renderer)", 3_000_000_000),
            sample(20, 1, "Notes", 500_000_000),
        ]
        let rows = AppPowerAggregator.aggregate(
            previous: before, current: after, interval: 1,
            appNames: [10: "Google Chrome", 20: "Notes"]
        )
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].name, "Google Chrome")
        // 1 + 2 + 3 joules in one second, including the grandchild.
        XCTAssertEqual(rows[0].watts, 6.0, accuracy: 1e-9)
        XCTAssertEqual(rows[1].name, "Notes")
        XCTAssertEqual(rows[1].watts, 0.5, accuracy: 1e-9)
    }

    /// Heaviest first, because only the top few are shown.
    func testSortedByWattsDescending() {
        let before = index([sample(1, 1, "A", 0), sample(2, 1, "B", 0), sample(3, 1, "C", 0)])
        let after = [
            sample(1, 1, "A", 1_000_000_000),
            sample(2, 1, "B", 9_000_000_000),
            sample(3, 1, "C", 5_000_000_000),
        ]
        let rows = AppPowerAggregator.aggregate(previous: before, current: after, interval: 1)
        XCTAssertEqual(rows.map(\.name), ["B", "C", "A"])
    }

    /// A recycled pid can present a counter lower than last time; treating that
    /// as a huge unsigned delta would invent an enormous phantom consumer.
    func testCounterGoingBackwardsIsIgnored() {
        let before = index([sample(10, 1, "App", 5_000_000_000)])
        let after = [sample(10, 1, "App", 1_000_000_000)]
        let rows = AppPowerAggregator.aggregate(previous: before, current: after, interval: 1)
        XCTAssertTrue(rows.isEmpty)
    }

    /// A process first seen in this sample has no baseline to subtract.
    func testProcessWithNoPreviousSampleIsSkipped() {
        let rows = AppPowerAggregator.aggregate(
            previous: [:], current: [sample(10, 1, "New", 9_000_000_000)], interval: 1
        )
        XCTAssertTrue(rows.isEmpty)
    }

    func testZeroIntervalProducesNothing() {
        let before = index([sample(10, 1, "App", 0)])
        let after = [sample(10, 1, "App", 1_000_000_000)]
        XCTAssertTrue(AppPowerAggregator.aggregate(previous: before, current: after, interval: 0).isEmpty)
    }

    /// A parent chain that loops must not spin forever.
    func testParentCycleTerminates() {
        let before = index([sample(10, 11, "A", 0), sample(11, 10, "B", 0)])
        let after = [sample(10, 11, "A", 1_000_000_000), sample(11, 10, "B", 1_000_000_000)]
        let rows = AppPowerAggregator.aggregate(previous: before, current: after, interval: 1)
        XCTAssertEqual(rows.reduce(0) { $0 + $1.watts }, 2.0, accuracy: 1e-9)
    }

    /// An orphan keeps its own name rather than being attributed to something
    /// it does not belong to.
    func testUnknownProcessKeepsItsOwnName() {
        let before = index([sample(99, 1, "some-daemon", 0)])
        let after = [sample(99, 1, "some-daemon", 2_000_000_000)]
        let rows = AppPowerAggregator.aggregate(
            previous: before, current: after, interval: 1, appNames: [10: "Chrome"]
        )
        XCTAssertEqual(rows.first?.name, "some-daemon")
    }
}

final class RuntimeEstimateTests: XCTestCase {

    /// 70 Wh at 20 W is three and a half hours.
    func testSecondsFromEnergyAndLoad() {
        let s = RuntimeEstimate.seconds(remainingWh: 70, load: 20)
        XCTAssertEqual(s ?? 0, 12600, accuracy: 1)
        XCTAssertEqual(RuntimeEstimate.format(s), "3h 30m")
    }

    /// The reference screenshot's state: a 104.69 W load empties 55.4 Wh fast.
    func testHeavyLoadGivesShortRuntime() {
        let s = RuntimeEstimate.seconds(remainingWh: 55.4, load: 104.69)
        XCTAssertEqual(RuntimeEstimate.format(s), "31m")
    }

    /// A load near zero would divide out to an absurd number of hours.
    func testNegligibleLoadHasNoAnswer() {
        XCTAssertNil(RuntimeEstimate.seconds(remainingWh: 70, load: 0))
        XCTAssertNil(RuntimeEstimate.seconds(remainingWh: 70, load: 0.2))
    }

    func testEmptyOrUnknownPackHasNoAnswer() {
        XCTAssertNil(RuntimeEstimate.seconds(remainingWh: nil, load: 20))
        XCTAssertNil(RuntimeEstimate.seconds(remainingWh: 0, load: 20))
    }

    func testFormatting() {
        XCTAssertNil(RuntimeEstimate.format(nil))
        XCTAssertNil(RuntimeEstimate.format(0))
        XCTAssertEqual(RuntimeEstimate.format(59 * 60), "59m")
        XCTAssertEqual(RuntimeEstimate.format(3600), "1h 0m")
        XCTAssertEqual(RuntimeEstimate.format(400 * 3600), "99h+")
    }
}

final class LoadAveragerTests: XCTestCase {

    /// Each reading stands for the time since the one before it, so the first
    /// opens the record without covering any of it.
    func testReadingsCoverTheTimeSinceThePreviousOne() {
        var a = LoadAverager(window: 60)
        a.add(10, at: 100)
        a.add(20, at: 101)
        a.add(30, at: 104)
        XCTAssertEqual(a.average ?? 0, (20 * 1 + 30 * 3) / 4, accuracy: 1e-9)
    }

    /// The case the time weighting exists for: a minute sampled slowly behind a
    /// closed panel, then quickly with it open. Counting readings would let the
    /// fifteen quick ones outvote the three slow ones.
    func testMixedCadenceWeighsByTime() {
        var a = LoadAverager(window: 60)
        a.add(10, at: 0)
        for t in [15.0, 30, 45] { a.add(10, at: t) }
        for t in 46...60 { a.add(50, at: TimeInterval(t)) }
        XCTAssertEqual(a.average ?? 0, (10 * 45 + 50 * 15) / 60, accuracy: 1e-9)
    }

    /// How often a steady stretch happens to be read must not change the answer.
    func testCadenceDoesNotChangeTheAverage() {
        var slow = LoadAverager(window: 60)
        var fast = LoadAverager(window: 60)
        slow.add(10, at: 0)
        slow.add(10, at: 30)
        slow.add(40, at: 45)
        fast.add(10, at: 0)
        for t in 1...30 { fast.add(10, at: TimeInterval(t)) }
        for t in 31...45 { fast.add(40, at: TimeInterval(t)) }
        XCTAssertEqual(slow.average ?? 0, 20, accuracy: 1e-9)
        XCTAssertEqual(fast.average ?? 0, 20, accuracy: 1e-9)
    }

    /// Only the window's worth of recent load counts, so the estimate follows
    /// a sustained change instead of being anchored to an old one.
    func testWindowDropsOldSamples() {
        var a = LoadAverager(window: 3)
        for (t, v) in [100.0, 100, 100, 10, 10, 10].enumerated() {
            a.add(v, at: TimeInterval(t))
        }
        XCTAssertEqual(a.count, 3)
        XCTAssertEqual(a.average ?? 0, 10, accuracy: 1e-9)
    }

    /// A reading that straddles the window's edge counts for the part inside.
    func testOldestReadingIsClippedAtTheEdge() {
        var a = LoadAverager(window: 20)
        a.add(100, at: 0)
        a.add(100, at: 15)
        a.add(10, at: 30)
        // Window 10...30: five seconds of 100 W, fifteen of 10 W.
        XCTAssertEqual(a.average ?? 0, (100 * 5 + 10 * 15) / 20, accuracy: 1e-9)
        a.add(10, at: 33)
        // Clipping an already clipped reading must not lose its wattage.
        XCTAssertEqual(a.average ?? 0, (100 * 2 + 10 * 18) / 20, accuracy: 1e-9)
    }

    func testSingleReadingIsItsOwnAverage() {
        var a = LoadAverager()
        a.add(17, at: 5000)
        XCTAssertEqual(a.average, 17)
        XCTAssertEqual(a.count, 1)
    }

    /// Readings at one instant cover no time; the latest is the best answer
    /// until some passes, and they carry no weight afterwards.
    func testIdenticalTimestamps() {
        var a = LoadAverager()
        a.add(10, at: 5)
        a.add(30, at: 5)
        XCTAssertEqual(a.average, 30)
        a.add(20, at: 6)
        a.add(500, at: 6)
        XCTAssertEqual(a.average ?? 0, 20, accuracy: 1e-9)
    }

    /// Times that run backwards must not produce negative weights, nor let the
    /// same stretch be counted twice.
    func testTimeRunningBackwardsCoversNothing() {
        var a = LoadAverager()
        a.add(10, at: 0)
        a.add(10, at: 10)
        a.add(500, at: 4)
        XCTAssertEqual(a.average ?? 0, 10, accuracy: 1e-9)
        a.add(30, at: 20)
        XCTAssertEqual(a.average ?? 0, 20, accuracy: 1e-9)
    }

    func testGapLongerThanTheWindowLeavesOnlyTheNewReading() {
        var a = LoadAverager(window: 60)
        a.add(100, at: 0)
        a.add(100, at: 10)
        a.add(12, at: 500)
        XCTAssertEqual(a.average ?? 0, 12, accuracy: 1e-9)
        a.add(24, at: 530)
        XCTAssertEqual(a.average ?? 0, 18, accuracy: 1e-9)
    }

    /// A burst of event-driven reads must not grow the record without limit,
    /// nor bend the average.
    func testFrequentReadsStayBounded() {
        var a = LoadAverager(window: 60)
        var most = 0
        for i in 0...20_000 {
            let t = TimeInterval(i) / 100
            a.add(t <= 170 ? 10 : 40, at: t)
            most = max(most, a.count)
        }
        XCTAssertLessThan(most, 300)
        XCTAssertEqual(a.average ?? 0, 25, accuracy: 0.05)
    }

    func testNoSamplesHasNoAverage() {
        XCTAssertNil(LoadAverager().average)
        XCTAssertEqual(LoadAverager().count, 0)
    }

    func testRejectsNonsense() {
        var a = LoadAverager()
        a.add(.nan, at: 0)
        a.add(-5, at: 1)
        a.add(10, at: .nan)
        XCTAssertNil(a.average)

        // Nor may a rejected reading take the time that belongs to the next.
        a.add(10, at: 2)
        a.add(10, at: 3)
        a.add(.nan, at: 4)
        a.add(40, at: 5)
        XCTAssertEqual(a.average ?? 0, 30, accuracy: 1e-9)
    }
}

final class AppEnergySamplerTests: XCTestCase {

    /// Stands in for the process table: one app whose counter the test sets,
    /// and a tally of how often it was read.
    private final class FakeProcesses {
        var joules: UInt64 = 0
        var reads = 0
        func read() -> [ProcessSample] {
            reads += 1
            return [sample(10, 1, "App", joules * 1_000_000_000)]
        }
    }

    private let start = Date(timeIntervalSinceReferenceDate: 0)

    func testMeasuresSinceThePreviousSample() {
        let processes = FakeProcesses()
        let sampler = AppEnergySampler(readProcesses: processes.read)
        XCTAssertTrue(sampler.sample(now: start).isEmpty)
        processes.joules = 6
        XCTAssertEqual(sampler.sample(now: start + 3).first?.watts ?? 0, 2, accuracy: 1e-9)
        processes.joules = 10
        XCTAssertEqual(sampler.sample(now: start + 4).first?.watts ?? 0, 4, accuracy: 1e-9)
    }

    /// Opening the panel right after a tick would measure over milliseconds,
    /// which is noise. The baseline has to survive so the next sample covers
    /// the whole stretch, and the costly scan is not worth doing at all.
    func testTooSoonKeepsTheBaselineWithoutScanning() {
        let processes = FakeProcesses()
        let sampler = AppEnergySampler(readProcesses: processes.read)
        sampler.rebaseline(now: start)
        processes.joules = 5
        XCTAssertTrue(sampler.sample(now: start + 0.02).isEmpty)
        XCTAssertTrue(sampler.sample(now: start + 0.99).isEmpty)
        XCTAssertEqual(processes.reads, 1)
        processes.joules = 8
        XCTAssertEqual(sampler.sample(now: start + 2).first?.watts ?? 0, 4, accuracy: 1e-9)
    }

    func testMinimumIntervalIsEnough() {
        let processes = FakeProcesses()
        let sampler = AppEnergySampler(readProcesses: processes.read)
        sampler.rebaseline(now: start)
        processes.joules = 5
        let rows = sampler.sample(now: start + AppEnergySampler.minimumInterval)
        XCTAssertEqual(rows.first?.watts ?? 0, 5, accuracy: 1e-9)
    }

    /// Energy spent before the new baseline is not charged to the time after.
    func testRebaselineStartsAFreshMeasurement() {
        let processes = FakeProcesses()
        let sampler = AppEnergySampler(readProcesses: processes.read)
        sampler.rebaseline(now: start)
        processes.joules = 100
        sampler.rebaseline(now: start + 60)
        processes.joules = 104
        XCTAssertEqual(sampler.sample(now: start + 62).first?.watts ?? 0, 2, accuracy: 1e-9)
    }

    /// The wall clock can be set back. Waiting for it to catch up would leave
    /// the rows frozen for hours.
    func testClockMovedBackRebaselines() {
        let processes = FakeProcesses()
        let sampler = AppEnergySampler(readProcesses: processes.read)
        sampler.rebaseline(now: start)
        processes.joules = 100
        XCTAssertTrue(sampler.sample(now: start - 3600).isEmpty)
        processes.joules = 106
        XCTAssertEqual(sampler.sample(now: start - 3597).first?.watts ?? 0, 2, accuracy: 1e-9)
    }
}

final class SampleGuardTests: XCTestCase {

    /// One dropped adapter reading must not redraw the panel as though the
    /// cable had been pulled out.
    func testZeroAdapterOnACIsRejected() {
        let good = PowerSnapshot(externalConnected: true, adapterPower: 46.8,
                                 batteryPower: 0, systemLoad: 46.8)
        let glitch = PowerSnapshot(externalConnected: true, adapterPower: 0,
                                   batteryPower: -31.8, systemLoad: 31.8)
        var sampleGuard = SampleGuard()
        let fixed = sampleGuard.reconcile(glitch, previous: good)
        XCTAssertEqual(fixed.adapterPower, 46.8, accuracy: 1e-9)
        XCTAssertEqual(fixed.systemLoad, 46.8, accuracy: 1e-9)
    }

    /// Actually unplugging must still come straight through.
    func testGenuineUnplugIsNotSuppressed() {
        let good = PowerSnapshot(externalConnected: true, adapterPower: 46.8,
                                 batteryPower: 0, systemLoad: 46.8)
        let unplugged = PowerSnapshot(externalConnected: false, adapterPower: 0,
                                      batteryPower: -14.3, systemLoad: 14.3)
        var sampleGuard = SampleGuard()
        let fixed = sampleGuard.reconcile(unplugged, previous: good)
        XCTAssertFalse(fixed.externalConnected)
        XCTAssertEqual(fixed.adapterPower, 0)
        XCTAssertEqual(fixed.systemLoad, 14.3, accuracy: 1e-9)
    }

    /// The flows held must belong to the same cable state. Pulling the cable
    /// while the battery sensor drops a sample must not leave the old adapter
    /// wattage arriving through a cable that is gone.
    func testNothingIsHeldAcrossACableChange() {
        var sampleGuard = SampleGuard()
        let plugged = PowerSnapshot(externalConnected: true, adapterPower: 18,
                                    batteryPower: 0, systemLoad: 18)
        let unplugged = PowerSnapshot(externalConnected: false, adapterPower: 0,
                                      batteryPower: 0, systemLoad: 0)
        XCTAssertEqual(sampleGuard.reconcile(unplugged, previous: plugged), unplugged)
    }

    /// A running machine always consumes something.
    func testZeroLoadIsRejected() {
        let good = PowerSnapshot(externalConnected: false, adapterPower: 0,
                                 batteryPower: -14.3, systemLoad: 14.3)
        let glitch = PowerSnapshot(externalConnected: false, adapterPower: 0,
                                   batteryPower: 0, systemLoad: 0)
        var sampleGuard = SampleGuard()
        XCTAssertEqual(sampleGuard.reconcile(glitch, previous: good).systemLoad, 14.3, accuracy: 1e-9)
    }

    /// With no history there is nothing to fall back on.
    func testFirstSamplePassesThrough() {
        let first = PowerSnapshot(externalConnected: true, adapterPower: 0, systemLoad: 0)
        var sampleGuard = SampleGuard()
        XCTAssertEqual(sampleGuard.reconcile(first, previous: nil).adapterPower, 0)
    }

    /// An adapter that is attached but really delivers nothing - a charger too
    /// weak to help, or one that has given up. The caller feeds the guard its
    /// own output back, so a held value must not become the evidence for
    /// holding it again.
    func testSustainedZeroAdapterIsHeldOnlyOnce() {
        let stalled = PowerSnapshot(externalConnected: true, adapterPower: 0,
                                    batteryPower: -31.8, systemLoad: 31.8)
        var sampleGuard = SampleGuard()
        var shown = PowerSnapshot(externalConnected: true, adapterPower: 46.8,
                                  batteryPower: 0, systemLoad: 46.8)
        var adapter: [Double] = []
        for _ in 0..<30 {
            shown = sampleGuard.reconcile(stalled, previous: shown)
            adapter.append(shown.adapterPower)
        }
        XCTAssertEqual(adapter, [46.8] + [Double](repeating: 0, count: 29))
        XCTAssertEqual(shown, stalled)
    }

    /// The caller smooths what the guard returns, so the previous adapter figure
    /// decays towards zero instead of reaching it. That tail must not earn a
    /// second hold.
    func testLingeringPreviousValueDoesNotRearm() {
        let good = PowerSnapshot(externalConnected: true, adapterPower: 20,
                                 batteryPower: 0, systemLoad: 20)
        let stalled = PowerSnapshot(externalConnected: true, adapterPower: 0,
                                    batteryPower: -20, systemLoad: 20)
        var sampleGuard = SampleGuard()
        _ = sampleGuard.reconcile(stalled, previous: good)
        for _ in 0..<5 {
            XCTAssertEqual(sampleGuard.reconcile(stalled, previous: good), stalled)
        }
    }

    /// Both rules draw on one budget: a zero adapter followed by a zero load is
    /// two bad readings in a row, not two first offences.
    func testRulesShareOneHold() {
        let good = PowerSnapshot(externalConnected: true, adapterPower: 46.8,
                                 batteryPower: 0, systemLoad: 46.8)
        let noAdapter = PowerSnapshot(externalConnected: true, adapterPower: 0,
                                      batteryPower: -31.8, systemLoad: 31.8)
        let noLoad = PowerSnapshot(externalConnected: true, adapterPower: 46.8,
                                   batteryPower: 46.8, systemLoad: 0)
        var sampleGuard = SampleGuard()
        XCTAssertEqual(sampleGuard.reconcile(noAdapter, previous: good).adapterPower, 46.8)
        XCTAssertEqual(sampleGuard.reconcile(noLoad, previous: good), noLoad)
    }

    /// Glitches that are separated by a good reading are each still hidden.
    func testGoodReadingRearms() {
        let good = PowerSnapshot(externalConnected: true, adapterPower: 46.8,
                                 batteryPower: 0, systemLoad: 46.8)
        let glitch = PowerSnapshot(externalConnected: true, adapterPower: 0,
                                   batteryPower: -31.8, systemLoad: 31.8)
        var sampleGuard = SampleGuard()
        var shown = good
        for reading in [glitch, good, glitch, good, glitch] {
            shown = sampleGuard.reconcile(reading, previous: shown)
            XCTAssertEqual(shown.adapterPower, 46.8, accuracy: 1e-9)
        }
        shown = sampleGuard.reconcile(glitch, previous: shown)
        XCTAssertEqual(shown.adapterPower, 0)
    }

    func testResetRearms() {
        let good = PowerSnapshot(externalConnected: true, adapterPower: 46.8,
                                 batteryPower: 0, systemLoad: 46.8)
        let glitch = PowerSnapshot(externalConnected: true, adapterPower: 0,
                                   batteryPower: -31.8, systemLoad: 31.8)
        var sampleGuard = SampleGuard()
        _ = sampleGuard.reconcile(glitch, previous: good)
        XCTAssertEqual(sampleGuard.reconcile(glitch, previous: good).adapterPower, 0)
        sampleGuard.reset()
        XCTAssertEqual(sampleGuard.reconcile(glitch, previous: good).adapterPower, 46.8)
    }
}
