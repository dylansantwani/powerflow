import Foundation

/// How long the battery would last at a given draw.
public enum RuntimeEstimate {

    /// Seconds of runtime left, or nil when it cannot be known.
    ///
    /// The load is the machine's own consumption, which excludes any power
    /// going into charging the pack, so the answer is the same question whether
    /// or not a cable is currently attached: *if I unplugged right now, how
    /// long would this last?*
    public static func seconds(remainingWh: Double?, load: Double) -> Double? {
        guard let remainingWh, remainingWh > 0, load > 0.5 else { return nil }
        return remainingWh / load * 3600
    }

    /// "2h 18m", or "47m" under an hour.
    public static func format(_ seconds: Double?) -> String? {
        guard let seconds, seconds.isFinite, seconds > 0 else { return nil }
        let total = Int(seconds.rounded())
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        if hours >= 100 { return "99h+" }
        return hours > 0 ? "\(hours)h \(minutes)m" : "\(minutes)m"
    }
}

/// A rolling mean of the system load, weighted by time.
///
/// Load swings by tens of watts between samples, and an estimate computed from
/// an instantaneous reading jumps between one hour and five. Averaging over a
/// window makes the number stable enough to act on.
///
/// Readings do not arrive at a steady rate: every second while the panel is
/// open, many seconds apart while it is closed. Counting them equally would let
/// a few seconds of looking at the panel outweigh the minute before it, so each
/// one counts for the time since the reading before.
public struct LoadAverager {
    /// A stretch of time and the energy used during it.
    private struct Span {
        var end: TimeInterval
        var duration: TimeInterval
        var joules: Double
    }

    private var spans: [Span] = []
    private var latest: Double?
    private let window: TimeInterval
    /// Readings closer together than this share a span. It caps how much is
    /// stored however often the sensors are read, and costs nothing but a
    /// slightly coarser cut at the window's far edge.
    private let resolution: TimeInterval

    /// - Parameter window: seconds of history to average over.
    public init(window: TimeInterval = 60) {
        self.window = max(1, window)
        resolution = self.window / 120
    }

    /// - Parameter now: monotonic seconds, from the same clock on every call.
    public mutating func add(_ watts: Double, at now: TimeInterval) {
        guard watts.isFinite, watts >= 0, now.isFinite else { return }
        latest = watts

        guard let last = spans.last else {
            // Nothing came before, so there is no time for it to cover yet.
            spans.append(Span(end: now, duration: 0, joules: 0))
            return
        }
        let covered = now - last.end
        guard covered > 0 else { return }

        if last.duration + covered <= resolution {
            spans[spans.count - 1] = Span(end: now, duration: last.duration + covered,
                                          joules: last.joules + watts * covered)
        } else {
            spans.append(Span(end: now, duration: covered, joules: watts * covered))
        }
        trim(before: now - window)
    }

    /// Nil until there is at least one sample.
    public var average: Double? {
        let duration = spans.reduce(0) { $0 + $1.duration }
        // No time has passed since the first reading: it is all there is.
        guard duration > 0 else { return latest }
        return spans.reduce(0) { $0 + $1.joules } / duration
    }

    /// Entries held, which is one per reading unless they come in a rush.
    public var count: Int { spans.count }

    private mutating func trim(before edge: TimeInterval) {
        spans.removeAll { $0.end <= edge }
        // Only the oldest can straddle the edge; keep the share inside it.
        guard let oldest = spans.first, oldest.end - oldest.duration < edge else { return }
        let kept = oldest.end - edge
        spans[0].joules *= kept / oldest.duration
        spans[0].duration = kept
    }
}
