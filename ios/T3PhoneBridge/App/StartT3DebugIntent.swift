import AppIntents
import Foundation

struct StartT3DebugIntent: AppIntent {
    static var title: LocalizedStringResource = "Start T3 Debug"
    static var description = IntentDescription("Opens T3 Phone Bridge and starts a remote debug session.")
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        await BridgeController.shared.startSession()
        return .result()
    }
}

struct StopT3DebugIntent: AppIntent {
    static var title: LocalizedStringResource = "Stop T3 Debug"
    static var description = IntentDescription("Stops the active T3 Phone Bridge session immediately.")
    static var openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult {
        BridgeController.shared.stopSession()
        return .result()
    }
}

struct T3BridgeShortcutsProvider: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartT3DebugIntent(),
            phrases: [
                "Start T3 Debug with \(.applicationName)",
                "Connect \(.applicationName)"
            ],
            shortTitle: "Start T3 Debug",
            systemImageName: "antenna.radiowaves.left.and.right"
        )
        AppShortcut(
            intent: TogglePauseBridgeIntent(),
            phrases: [
                "Pause \(.applicationName)",
                "Resume \(.applicationName)"
            ],
            shortTitle: "Pause or Resume",
            systemImageName: "playpause.fill"
        )
        AppShortcut(
            intent: StopT3DebugIntent(),
            phrases: [
                "Stop T3 Debug with \(.applicationName)",
                "Disconnect \(.applicationName)"
            ],
            shortTitle: "Stop T3 Debug",
            systemImageName: "stop.circle"
        )
    }
}
