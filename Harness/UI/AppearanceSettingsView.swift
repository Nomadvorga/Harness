import SwiftUI

/// Standalone settings content; the presenting navigation stack owns dismissal.
struct AppearanceSettingsView: View {
    @AppStorage(WorkspaceAppearance.themeKey) private var theme = "system"
    @AppStorage(WorkspaceAppearance.backgroundKey) private var background = "system"
    @AppStorage(WorkspaceAppearance.accentKey) private var accent = "mint"

    private var appearance: WorkspaceAppearance.Palette {
        WorkspaceAppearance.Palette(theme: theme, background: background, accent: accent)
    }

    var body: some View {
        Form {
            Section {
                Picker("Theme", selection: $theme) {
                    ForEach(WorkspaceAppearance.Theme.allCases) { option in
                        Text(option.title).tag(option.rawValue)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityLabel("Theme")
            } header: {
                Text("Theme")
            } footer: {
                Text("System follows your device’s Light or Dark appearance.")
            }
            .listRowBackground(appearance.surface)

            Section {
                Picker("Background", selection: $background) {
                    ForEach(WorkspaceAppearance.Background.allCases) { option in
                        Text(option.title).tag(option.rawValue)
                    }
                }
                Picker("Accent color", selection: $accent) {
                    ForEach(WorkspaceAppearance.Accent.allCases) { option in
                        Label {
                            Text(option.title)
                        } icon: {
                            Image(systemName: "circle.fill")
                                .foregroundStyle(WorkspaceAppearance.accent(option))
                        }
                        .tag(option.rawValue)
                    }
                }
            } header: {
                Text("Colors")
            } footer: {
                Text("Background and accent colors adapt to both Light and Dark appearance.")
            }
            .listRowBackground(appearance.surface)

            Section("Preview") {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 10) {
                        Image(systemName: "sparkles")
                            .foregroundStyle(appearance.accent)
                        Text("Your workspace").font(.headline)
                        Spacer()
                    }
                    Text("A little more you.")
                        .font(.title3.weight(.semibold))
                    Text("Messages, files, and ideas in colors that feel right.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        Image(systemName: "folder")
                        Text("Explore workspace").font(.subheadline.weight(.medium))
                        Spacer()
                        Image(systemName: "arrow.right")
                    }
                    .foregroundStyle(appearance.accent)
                    .padding(14)
                    .background(appearance.surface, in: RoundedRectangle(cornerRadius: 14))
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(appearance.canvas, in: RoundedRectangle(cornerRadius: 20))
                .padding(.vertical, 4)
                .accessibilityElement(children: .combine)
            }
            .listRowBackground(appearance.surface)

            Section {
                Button("Reset appearance", systemImage: "arrow.counterclockwise") {
                    theme = "system"
                    background = "system"
                    accent = "mint"
                }
                .disabled(theme == "system" && background == "system" && accent == "mint")
            }
            .listRowBackground(appearance.surface)
        }
        .navigationTitle("Appearance")
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .background(appearance.canvas)
        .tint(appearance.accent)
        .preferredColorScheme(appearance.preferredColorScheme)
    }
}
