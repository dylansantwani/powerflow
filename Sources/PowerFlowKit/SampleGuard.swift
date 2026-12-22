import Foundation

/// Rejects readings that cannot be true.
///
/// Sensors occasionally drop a sample. On its own that is harmless, but the
/// diagram's whole shape depends on which way the battery is flowing: one
/// spurious zero from the adapter makes the panel redraw as though the cable
/// had been pulled out, then snap back a moment later. Holding the previous
/// value for one reading is far closer to the truth than believing the glitch.
///
/// One reading only. An adapter can be attached and really deliver nothing, and
/// a caller that passes the guard's own output back as `previous` would
/// otherwise see the last good value repeated for as long as that lasts. So the
/// guard remembers that it has already held once, and believes what the sensors
/// say until a plausible reading shows the zero was a glitch after all.
public struct SampleGuard {
    /// Below this a flow counts as absent.
    private static let negligible = 0.01

    /// The hold has been spent and no plausible reading has restored it.
    private var hasHeld = false

    public init() {}

    /// Returns `fresh`, with implausible flows replaced by the previous ones.
    public mutating func reconcile(_ fresh: PowerSnapshot, previous: PowerSnapshot?) -> PowerSnapshot {
        // An attached adapter normally delivers something.
        let lostAdapter = fresh.externalConnected && fresh.adapterPower <= Self.negligible
        // A running machine always consumes something.
        let lostLoad = fresh.systemLoad <= Self.negligible

        guard lostAdapter || lostLoad else {
            hasHeld = false
            return fresh
        }
        // A zero that follows a zero is not a dropped sample.
        guard !hasHeld, let previous,
              // Flows from the other side of a cable change describe another state.
              previous.externalConnected == fresh.externalConnected,
              (lostAdapter && previous.adapterPower > Self.negligible)
                || (lostLoad && previous.systemLoad > Self.negligible)
        else { return fresh }

        hasHeld = true
        var out = fresh
        // All three together, or they would no longer add up.
        out.adapterPower = previous.adapterPower
        out.batteryPower = previous.batteryPower
        out.systemLoad = previous.systemLoad
        return out
    }

    /// Forgets the last hold, for when readings resume after a break.
    public mutating func reset() {
        hasHeld = false
    }
}
