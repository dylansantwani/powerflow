import Foundation

/// How often the sensors are worth reading, given what is actually on screen.
///
/// Reading faster than anything is displayed costs energy and shows nobody
/// anything, which is a poor habit for an app whose job is watching power.
/// Cable and charge changes arrive as notifications whatever the cadence, so a
/// slow one delays only the wattages.
public enum SamplingCadence {

    /// Seconds between sensor reads, or nil when there is nobody to read for.
    public static func interval(
        panelVisible: Bool, showsWatts: Bool, displayAsleep: Bool
    ) -> TimeInterval? {
        if displayAsleep { return nil }
        if panelVisible { return Motion.sampleInterval }
        // Closed, only the menu-bar item is left. Live watts there still need a
        // steady feed; an icon that changes every few percent does not.
        return showsWatts ? 3 : 15
    }

    /// Slack handed to the system so it can fold these wakeups into others.
    /// Kept small while the panel is open, where uneven spacing would show.
    public static func tolerance(for interval: TimeInterval, panelVisible: Bool) -> TimeInterval {
        interval * (panelVisible ? 0.1 : 0.3)
    }

    /// How stale the per-app energy baseline may get while the panel is closed.
    ///
    /// The list needs an earlier reading to subtract from. Keeping one no older
    /// than this means the rows are there the moment the panel opens, for the
    /// price of one pass over the process table a minute.
    public static let baselineInterval: TimeInterval = 60
}
