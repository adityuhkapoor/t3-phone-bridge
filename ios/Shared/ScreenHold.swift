import Foundation
import notify

/// Tells the broadcast extension, which runs in its own process, that the screen is private right
/// now. The flag lives in the system's notification daemon, so it needs no App Group and stays
/// readable however late the extension starts.
enum ScreenHold {
    private static let token: Int32? = {
        var token: Int32 = 0
        return notify_register_check("dev.t3bridge.screen.hold", &token) == UInt32(NOTIFY_STATUS_OK) ? token : nil
    }()

    /// Written by the app only.
    static func publish(_ held: Bool) {
        guard let token else { return }
        notify_set_state(token, held ? 1 : 0)
    }

    /// An unreadable flag counts as held: a missing frame is better than a leaked one.
    static var isHeld: Bool {
        guard let token else { return true }
        var state: UInt64 = 0
        return notify_get_state(token, &state) != UInt32(NOTIFY_STATUS_OK) || state != 0
    }
}
