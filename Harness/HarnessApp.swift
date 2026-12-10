import SwiftUI

@MainActor
@main
struct HarnessApp: App {
    @State private var store = AppStore()
    @AppStorage(WorkspaceAppearance.themeKey) private var theme = "system"
    @AppStorage(WorkspaceAppearance.backgroundKey) private var background = "system"
    @AppStorage(WorkspaceAppearance.accentKey) private var accent = "mint"

    private var appearance: WorkspaceAppearance.Palette {
        WorkspaceAppearance.Palette(theme: theme, background: background, accent: accent)
    }

    var body: some Scene {
        WindowGroup {
            RootView(store: store)
                .environment(\.workspaceAppearance, appearance)
                .preferredColorScheme(appearance.preferredColorScheme)
                .tint(appearance.accent)
        }
    }
}
