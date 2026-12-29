import ActivityKit
import Foundation

/// Live Activity payload shared by the app (writer) and `T3BridgeLiveActivity` (renderer).
struct T3BridgeActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var phase: BridgePhase
        var summary: String
        var action: String
        var wdaReady: Bool
        var rttMs: UInt64?
        var sessionEndsAt: Date?
    }
}
