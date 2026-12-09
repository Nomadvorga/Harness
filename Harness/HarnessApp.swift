import SwiftUI

@MainActor
@main
struct HarnessApp: App {
    @State private var store = AppStore()

    var body: some Scene {
        WindowGroup {
            RootView(store: store)
        }
    }
}
