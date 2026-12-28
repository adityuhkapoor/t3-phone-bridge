import SwiftUI

@main
struct T3PhoneBridgeApp: App {
    @StateObject private var controller = BridgeController.shared

    var body: some Scene {
        WindowGroup {
            ContentView(controller: controller)
                .onOpenURL { url in
                    controller.handleDeepLink(url)
                }
        }
    }
}
