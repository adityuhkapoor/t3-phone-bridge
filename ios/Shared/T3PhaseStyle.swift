import SwiftUI

/// The one state a person needs to read, resolved from core, auth, and agent status.
/// Shared by the app, the Dynamic Island, and the Lock Screen so all three always agree.
enum BridgePhase: String, Codable, Hashable, CaseIterable {
    case offline
    case connecting
    case reconnecting
    case authExpired = "auth_expired"
    case ready = "idle"
    case cooking
    case acting
    case needsUser = "needs_user"
    case done
    /// "My Turn": connected, but the agent cannot touch anything until the person resumes.
    case paused
    /// The phone is locked. Same guarantee as `paused`, and it ends by itself.
    case sleeping

    /// The agent is locked out, by the person or by the lock screen.
    var isHeld: Bool { self == .paused || self == .sleeping }

    /// Whether Pause or Resume means anything right now.
    var canTogglePause: Bool {
        switch self {
        case .offline, .authExpired, .sleeping: return false
        default: return true
        }
    }

    var label: String {
        switch self {
        case .offline: return "Off"
        case .connecting: return "Connecting"
        case .reconnecting: return "Reconnecting"
        case .authExpired: return "Sign in"
        case .ready: return "Live"
        case .cooking: return "Cooking"
        case .acting: return "Acting"
        case .needsUser: return "Check T3"
        case .done: return "Your turn"
        case .paused: return "Paused"
        case .sleeping: return "Sleeping"
        }
    }

    var tint: Color {
        switch self {
        case .offline, .connecting, .sleeping: return T3Palette.slate
        case .reconnecting: return T3Palette.orange
        // Amber belongs to Paused alone, so a glance never mistakes a request for a pause.
        case .authExpired, .needsUser: return T3Palette.coral
        case .cooking: return T3Palette.cyan
        case .ready, .acting, .done: return T3Palette.emerald
        case .paused: return T3Palette.amber
        }
    }

    func symbol(action: String = "") -> String {
        switch self {
        case .offline: return "power"
        case .connecting: return "ellipsis"
        case .reconnecting: return "wifi.slash"
        case .authExpired: return "key.fill"
        case .ready: return "dot.radiowaves.left.and.right"
        case .cooking: return "waveform"
        case .acting: return Self.actionSymbol(action)
        case .needsUser: return "exclamationmark.bubble.fill"
        case .done: return "checkmark"
        case .paused: return "pause.fill"
        case .sleeping: return "moon.fill"
        }
    }

    private static func actionSymbol(_ action: String) -> String {
        switch action {
        case "swipe": return "hand.draw.fill"
        case "screenshot": return "camera.viewfinder"
        case "source": return "text.viewfinder"
        case "launch": return "app.badge"
        case "type": return "keyboard"
        case "home": return "house.fill"
        default: return "hand.tap.fill"
        }
    }

    /// Main line. `needsUser` says what to check instead of a generic label when it can.
    func headline(summary: String) -> String {
        self == .needsUser && !summary.isEmpty ? summary : label
    }

    /// Second line, or nil when it would only repeat the headline.
    func detail(summary: String) -> String? {
        switch self {
        case .cooking, .acting, .done:
            return summary.isEmpty || summary == label ? nil : summary
        default:
            return nil
        }
    }
}

enum T3Palette {
    static let cyan = Color(red: 0.27, green: 0.78, blue: 1.00)
    static let emerald = Color(red: 0.22, green: 0.87, blue: 0.56)
    static let amber = Color(red: 1.00, green: 0.76, blue: 0.20)
    static let orange = Color(red: 1.00, green: 0.56, blue: 0.28)
    static let coral = Color(red: 1.00, green: 0.40, blue: 0.38)
    static let slate = Color(red: 0.60, green: 0.64, blue: 0.71)
}

/// State glyph sized by its box.
struct PhaseGlyph: View {
    let phase: BridgePhase
    var action: String = ""
    let size: CGFloat

    var body: some View {
        Image(systemName: phase.symbol(action: action))
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(phase.tint.gradient)
            .shadow(color: glow, radius: size * 0.28)
            .contentTransition(.symbolEffect(.replace))
            .accessibilityLabel(phase.label)
    }

    private var glow: Color {
        switch phase {
        case .cooking, .needsUser: return phase.tint.opacity(0.75)
        default: return .clear
        }
    }
}
