import SwiftUI

@main
struct T3PhoneBridgeApp: App {
    @StateObject private var controller = BridgeController.shared

    /// Runs even when iOS launches the app in the background just to perform an intent.
    init() {
        BridgeIntentActions.togglePause = {
            let toggled = BridgeController.shared.togglePause()
            await BridgeController.shared.feedback.flush()
            return toggled
        }
        BridgeIntentActions.stop = {
            BridgeController.shared.stopSession()
            await BridgeController.shared.feedback.flush()
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView(controller: controller)
                .onOpenURL { url in
                    controller.handleDeepLink(url)
                }
                .task {
                    await controller.autoStartIfEligible()
                }
        }
    }
}
