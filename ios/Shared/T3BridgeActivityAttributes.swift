import ActivityKit
import Foundation

/// Live Activity payload shared by the app (writer) and `T3BridgeLiveActivity` (renderer).
struct T3BridgeActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var phase: BridgePhase
        var summary: String
        var action: String
        var wdaReady: Bool
        /// The span the ring drains over: the sign-in lease, or the Auto-Off wait while asleep.
        /// iOS animates it from these two dates, so the countdown itself never needs an update.
        var countdown: ClosedRange<Date>?
    }
}
