import AppIntents

/// Compiled into both targets so the Live Activity can put these on buttons. iOS always runs a
/// `LiveActivityIntent` inside the app's process, where `T3PhoneBridgeApp` fills in the actions.
@MainActor
enum BridgeIntentActions {
    /// Returns false when there is no session to pause.
    static var togglePause: (() async -> Bool)?
    static var stop: (() async -> Void)?
}

/// Live Activity button, Shortcuts action, and Action Button target.
struct TogglePauseBridgeIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Pause or Resume T3 Bridge"
    static let description = IntentDescription("Takes the phone back from the agent, or hands it over again.")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult {
        guard await BridgeIntentActions.togglePause?() == true else { throw BridgeIntentError.off }
        return .result()
    }
}

struct StopBridgeIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Stop T3 Bridge"
    static let openAppWhenRun = false
    /// Shortcuts already lists Stop T3 Debug.
    static let isDiscoverable = false

    @MainActor
    func perform() async throws -> some IntentResult {
        await BridgeIntentActions.stop?()
        return .result()
    }
}

enum BridgeIntentError: Error, CustomLocalizedStringResourceConvertible {
    case off

    var localizedStringResource: LocalizedStringResource { "T3 Bridge is off" }
}
