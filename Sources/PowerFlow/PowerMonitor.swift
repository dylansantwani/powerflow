import AppKit
import Combine
import Foundation
import IOKit.ps
import PowerFlowKit
import SwiftUI

/// Reads the sensors and hands out a smoothed snapshot.
///
/// Raw wattage readings jitter by a watt or so between samples. The diagram
/// shows two decimals, so an unfiltered feed makes the ribbons twitch
/// constantly; a light exponential filter keeps the numbers honest while the
/// geometry stays readable.
///
/// How often it reads follows what is on screen: see `SamplingCadence`.
@MainActor
final class PowerMonitor: ObservableObject {
    /// The latest reading, whether or not the panel is open.
    ///
    /// Deliberately not `@Published`: the panel observes this object, so
    /// publishing here would re-evaluate its whole view tree on every reading
    /// even with the popover closed. `onSnapshot` serves the menu-bar item.
    private(set) var snapshot = PowerSnapshot()

    /// Called after every reading.
    var onSnapshot: ((PowerSnapshot) -> Void)?

    // What the panel renders. Held still while the panel is closed: nothing is
    // published unless someone is looking at it.

    /// False on a machine with no battery, where the panel has nothing to draw.
    @Published private(set) var hasBattery = true
    @Published private(set) var panelSnapshot = PowerSnapshot()
    /// Per-app draw, heaviest first, with the system remainder appended.
    @Published private(set) var panelRows: [DrawRow] = []
    /// Runtime left at the averaged load, e.g. "2h 18m".
    @Published private(set) var panelRuntime: String?

    /// Whether the menu-bar item displays live watts, which need a faster feed
    /// than an icon does.
    var showsWattsInMenuBar = false {
        didSet { if showsWattsInMenuBar != oldValue { reschedule() } }
    }

    private var isPanelVisible = false
    private var isDisplayAsleep = false

    private let reader = PowerReader()
    private var sampleGuard = SampleGuard()
    private var smoother = PowerSmoother()
    /// What the guard falls back on. Nil after waking, when the last reading
    /// describes a machine that no longer exists.
    private var previous: PowerSnapshot?
    /// Runtime is quoted from an averaged load; an instantaneous reading swings
    /// the estimate between one hour and five.
    private var loadAverage = LoadAverager(window: 60)

    private let energy = AppEnergySampler()
    private var baselineAt: TimeInterval = 0
    /// Smoothed watts per pid. Raw per-sample values jitter enough to make rows
    /// trade places every few seconds, which is far more distracting than the
    /// small lag this introduces.
    private var appSmoothed: [Int32: Double] = [:]

    private var timer: Timer?
    /// Enumerating every process is far heavier than reading three sensors, so
    /// it runs on its own slower cadence, and only while the panel is open.
    private var appTimer: Timer?
    private var powerSource: CFRunLoopSource?

    /// Seconds that do not jump when the wall clock is corrected.
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init() {
        rebaselineApps()
        refresh()
        reschedule()
        observePowerSource()
        observeSleep()
    }

    deinit {
        timer?.invalidate()
        appTimer?.invalidate()
        if let powerSource { CFRunLoopSourceInvalidate(powerSource) }
    }

    // MARK: - panel

    /// Catches the panel up before it appears.
    ///
    /// The held values are stale by now, and gliding out of them would make the
    /// panel lurch from an old reading to the current one every time it opens,
    /// so this publish is instant and only later ones animate.
    func panelWillOpen() {
        guard !isPanelVisible else { return }
        isPanelVisible = true
        isDisplayAsleep = false     // someone is evidently looking at it
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) {
            refresh()
            refreshApps()
        }
        reschedule()
        // Opened within a moment of the last baseline there is nothing to
        // measure yet, so look again shortly rather than after a full interval.
        if panelRows.isEmpty { appTimer?.fireDate = Date(timeIntervalSinceNow: 1.1) }
    }

    func panelDidClose() {
        guard isPanelVisible else { return }
        isPanelVisible = false
        appSmoothed.removeAll()
        reschedule()
    }

    // MARK: - scheduling

    private func reschedule() {
        let interval = SamplingCadence.interval(
            panelVisible: isPanelVisible, showsWatts: showsWattsInMenuBar,
            displayAsleep: isDisplayAsleep
        )
        if timer?.timeInterval != interval {
            timer?.invalidate()
            timer = interval.map { repeating(every: $0) { $0.refresh() } }
        }

        let listsApps = isPanelVisible && !isDisplayAsleep
        if listsApps != (appTimer != nil) {
            appTimer?.invalidate()
            appTimer = listsApps ? repeating(every: Motion.appInterval) { $0.refreshApps() } : nil
        }
    }

    private func repeating(
        every interval: TimeInterval, _ action: @escaping @MainActor (PowerMonitor) -> Void
    ) -> Timer {
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { if let self { action(self) } }
        }
        t.tolerance = SamplingCadence.tolerance(for: interval, panelVisible: isPanelVisible)
        RunLoop.main.add(t, forMode: .common)
        return t
    }

    /// Cable and charge changes are announced by the system, so they show at
    /// once however slowly the sensors are being polled.
    private func observePowerSource() {
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let monitor = Unmanaged<PowerMonitor>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { monitor.powerSourceChanged() }
        }, context)?.takeRetainedValue() else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        powerSource = source
    }

    private func powerSourceChanged() {
        let wasConnected = snapshot.externalConnected
        refresh()
        // The wattage sensors trail the cable by a second or so. Without a
        // second look a closed panel would keep the in-between figures until
        // the next slow tick.
        if snapshot.externalConnected != wasConnected, !isPanelVisible {
            timer?.fireDate = Date(timeIntervalSinceNow: 2)
        }
    }

    private func observeSleep() {
        let center = NSWorkspace.shared.notificationCenter
        func observe(_ name: Notification.Name, _ action: @escaping @MainActor (PowerMonitor) -> Void) {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let self { action(self) } }
            }
        }
        observe(NSWorkspace.screensDidSleepNotification) {
            $0.isDisplayAsleep = true
            $0.reschedule()
        }
        observe(NSWorkspace.screensDidWakeNotification) {
            $0.isDisplayAsleep = false
            $0.resume()
        }
        // Waking is the one moment everything is guaranteed stale: the SMC
        // connection may be dead, the readings are minutes old, and the load
        // average describes a machine that was asleep.
        observe(NSWorkspace.didWakeNotification) {
            $0.reader.handleWake()
            $0.resume()
        }
    }

    /// Starts afresh after a pause, forgetting everything measured before it.
    private func resume() {
        previous = nil          // do not glide out of a stale reading
        sampleGuard.reset()
        smoother.reset()
        loadAverage = LoadAverager(window: 60)
        rebaselineApps()
        refresh()
        reschedule()
    }

    // MARK: - reading

    private func rebaselineApps() {
        energy.rebaseline()
        baselineAt = now
        appSmoothed.removeAll()
        // Rows from an earlier opening must not greet the next one.
        if !isPanelVisible, !panelRows.isEmpty { panelRows = [] }
    }

    /// Rebuilds the per-app rows: the heaviest applications, then everything
    /// the kernel does not attribute to one - display, GPU, background daemons
    /// and the idle floor - so the column accounts for the whole system load.
    private func refreshApps() {
        let measured = energy.sample(appNames: RunningApps.names())
        guard !measured.isEmpty else { return }
        baselineAt = now

        var seen = Set<Int32>()
        var smoothedRows: [AppPower] = []
        for app in measured {
            seen.insert(app.pid)
            let previous = appSmoothed[app.pid] ?? app.watts
            let value = previous + (app.watts - previous) * 0.4
            appSmoothed[app.pid] = value
            smoothedRows.append(AppPower(pid: app.pid, name: app.name, watts: value))
        }
        appSmoothed = appSmoothed.filter { seen.contains($0.key) }
        smoothedRows.sort { ($0.watts, $1.name) > ($1.watts, $0.name) }

        // Below this a row says nothing useful and just looks broken.
        let top = Array(smoothedRows.filter { $0.watts >= 0.05 }.prefix(Ref.appRowCount))
        var out = top.map {
            DrawRow(id: $0.pid, name: $0.name, watts: $0.watts,
                    icon: RunningApps.icon(for: $0.pid), isSystem: false)
        }
        let attributed = smoothedRows.reduce(0) { $0 + $1.watts }
        let remainder = max(0, snapshot.systemLoad - attributed)
        out.append(DrawRow(id: -1, name: "System & display", watts: remainder,
                           icon: nil, isSystem: true))
        if panelRows != out { panelRows = out }
    }

    private func refresh() {
        guard let raw = reader.read() else {
            if hasBattery { hasBattery = false }
            return
        }
        if !hasBattery { hasBattery = true }

        let time = now
        let plausible = sampleGuard.reconcile(raw, previous: previous)
        snapshot = smoother.smooth(plausible, at: time)
        previous = snapshot
        loadAverage.add(snapshot.systemLoad, at: time)

        if isPanelVisible {
            publishToPanel()
        } else if time - baselineAt >= SamplingCadence.baselineInterval {
            rebaselineApps()
        }
        onSnapshot?(snapshot)
    }

    private func publishToPanel() {
        if panelSnapshot != snapshot { panelSnapshot = snapshot }
        let runtime = RuntimeEstimate.format(RuntimeEstimate.seconds(
            remainingWh: snapshot.remainingWh,
            load: loadAverage.average ?? snapshot.systemLoad
        ))
        if panelRuntime != runtime { panelRuntime = runtime }
    }
}
