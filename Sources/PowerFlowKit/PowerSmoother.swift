import Foundation

/// Calms the jitter in the three power flows without unbalancing them.
///
/// Raw wattage wanders by a watt or so between readings, which makes ribbons
/// labelled to two decimals twitch constantly. A light exponential filter keeps
/// the numbers honest while the geometry stays readable.
///
/// The flows are always treated alike - all blended by the same weight, or all
/// replaced. That is what preserves `adapterPower - batteryPower == systemLoad`:
/// deciding flow by flow lets one snap while another glides, and the diagram
/// then shows ribbons that do not add up until the slow one arrives.
public struct PowerSmoother {
    /// Share of the old value that survives one second. Higher is calmer.
    private static let retentionPerSecond = 0.65
    /// A change this large, in watts, is an event rather than jitter.
    private static let snapThreshold = 25.0

    private var last: (output: PowerSnapshot, at: TimeInterval)?

    public init() {}

    /// Returns `fresh` with its three flows smoothed; nothing else is changed.
    ///
    /// The weight follows the time elapsed, not the number of calls, so the
    /// result is the same however often the sensors happen to be read.
    ///
    /// - Parameter now: monotonic seconds, from the same clock on every call.
    public mutating func smooth(_ fresh: PowerSnapshot, at now: TimeInterval) -> PowerSnapshot {
        var out = fresh
        if let (old, then) = last, !Self.isAbrupt(from: old, to: fresh) {
            let weight = 1 - pow(Self.retentionPerSecond, max(0, now - then))
            out.adapterPower = old.adapterPower + (fresh.adapterPower - old.adapterPower) * weight
            out.batteryPower = old.batteryPower + (fresh.batteryPower - old.batteryPower) * weight
            out.systemLoad = old.systemLoad + (fresh.systemLoad - old.systemLoad) * weight
        }
        last = (out, now)
        return out
    }

    /// Forgets the last reading, so the next one is taken as it is.
    public mutating func reset() {
        last = nil
    }

    /// Whether gliding would make the diagram lag reality. The cable counts
    /// whatever the wattage: a small adapter's loss is under the threshold, yet
    /// power must not appear to keep arriving through a cable that is gone.
    private static func isAbrupt(from old: PowerSnapshot, to fresh: PowerSnapshot) -> Bool {
        fresh.externalConnected != old.externalConnected
            || abs(fresh.adapterPower - old.adapterPower) > snapThreshold
            || abs(fresh.batteryPower - old.batteryPower) > snapThreshold
            || abs(fresh.systemLoad - old.systemLoad) > snapThreshold
    }
}
