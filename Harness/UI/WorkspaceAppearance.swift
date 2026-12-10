import SwiftUI
import UIKit
import HarnessCore

/// Shared presentation helpers owned by the UI layer.
enum WorkspaceAppearance {
    static let themeKey = "harness.theme"
    static let backgroundKey = "harness.background"
    static let accentKey = "harness.accent"

    enum Theme: String, CaseIterable, Identifiable, Sendable {
        case system, light, dark
        var id: String { rawValue }
        var title: String { rawValue.capitalized }

        var colorScheme: ColorScheme? {
            switch self {
            case .system: return nil
            case .light: return .light
            case .dark: return .dark
            }
        }
    }

    enum Background: String, CaseIterable, Identifiable, Sendable {
        case system, midnight, charcoal, slate, warm
        var id: String { rawValue }
        var title: String { rawValue.capitalized }
    }

    enum Accent: String, CaseIterable, Identifiable, Sendable {
        case mint, blue, violet, orange, rose
        var id: String { rawValue }
        var title: String { rawValue.capitalized }
    }

    /// A value in the SwiftUI environment so preference changes invalidate consumers
    /// without recreating the workspace or losing a draft, selection, or navigation.
    struct Palette: Equatable, Sendable {
        var theme: Theme = .system
        var backgroundChoice: Background = .system
        var accentChoice: Accent = .mint

        init(theme: String = "system", background: String = "system", accent: String = "mint") {
            self.theme = Theme(rawValue: theme) ?? .system
            self.backgroundChoice = Background(rawValue: background) ?? .system
            self.accentChoice = Accent(rawValue: accent) ?? .mint
        }

        var preferredColorScheme: ColorScheme? { theme.colorScheme }
        var canvas: Color { WorkspaceAppearance.canvas(backgroundChoice) }
        var surface: Color { WorkspaceAppearance.surface(backgroundChoice) }
        var accent: Color { WorkspaceAppearance.accent(accentChoice) }
    }

    /// Compatibility helpers for views that have not yet adopted the environment.
    /// Reactive views should read `@Environment(\.workspaceAppearance)` instead.
    static var savedPalette: Palette {
        Palette(
            theme: UserDefaults.standard.string(forKey: themeKey) ?? "system",
            background: UserDefaults.standard.string(forKey: backgroundKey) ?? "system",
            accent: UserDefaults.standard.string(forKey: accentKey) ?? "mint"
        )
    }

    static var preferredColorScheme: ColorScheme? { savedPalette.preferredColorScheme }
    static var accent: Color { savedPalette.accent }
    static var canvas: Color { savedPalette.canvas }
    static var surface: Color { savedPalette.surface }

    static func canvas(_ background: Background) -> Color {
        switch background {
        case .system: return Color(uiColor: .systemBackground)
        case .midnight: return adaptive(light: 0xF4F7FC, dark: 0x080D18)
        case .charcoal: return adaptive(light: 0xF5F5F6, dark: 0x171719)
        case .slate: return adaptive(light: 0xEDF2F6, dark: 0x18232F)
        case .warm: return adaptive(light: 0xFAF6EF, dark: 0x221D19)
        }
    }

    static func surface(_ background: Background) -> Color {
        switch background {
        case .system: return Color(uiColor: .secondarySystemBackground)
        case .midnight: return adaptive(light: 0xE8EEF7, dark: 0x141E30)
        case .charcoal: return adaptive(light: 0xE9E9EC, dark: 0x242427)
        case .slate: return adaptive(light: 0xDFE7EF, dark: 0x263545)
        case .warm: return adaptive(light: 0xEEE6DA, dark: 0x342B24)
        }
    }

    static func accent(_ accent: Accent) -> Color {
        switch accent {
        case .mint: return adaptive(light: 0x21805F, dark: 0x54C99B)
        case .blue: return adaptive(light: 0x2266CC, dark: 0x6CA8FF)
        case .violet: return adaptive(light: 0x7950C7, dark: 0xB398F5)
        case .orange: return adaptive(light: 0xAD5B14, dark: 0xF5AC61)
        case .rose: return adaptive(light: 0xBB4267, dark: 0xF38DAA)
        }
    }

    private static func adaptive(light: UInt32, dark: UInt32) -> Color {
        Color(uiColor: UIColor { traits in
            let value = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(
                red: CGFloat((value >> 16) & 0xFF) / 255,
                green: CGFloat((value >> 8) & 0xFF) / 255,
                blue: CGFloat(value & 0xFF) / 255,
                alpha: 1
            )
        })
    }
}

private struct WorkspaceAppearanceKey: EnvironmentKey {
    static let defaultValue = WorkspaceAppearance.Palette()
}

extension EnvironmentValues {
    var workspaceAppearance: WorkspaceAppearance.Palette {
        get { self[WorkspaceAppearanceKey.self] }
        set { self[WorkspaceAppearanceKey.self] = newValue }
    }
}

extension View {
    @ViewBuilder
    func workspaceGlass() -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: .rect(cornerRadius: 24))
        } else {
            self.background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24))
        }
    }
}

struct FileChangeDisclosure: View {
    let change: FileChange
    @Environment(\.workspaceAppearance) private var appearance

    private var addedLines: Int { change.after.split(separator: "\n", omittingEmptySubsequences: false).count }
    private var removedLines: Int { change.before?.split(separator: "\n", omittingEmptySubsequences: false).count ?? 0 }

    var body: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 12) {
                if let before = change.before {
                    codeBlock(before, title: "Before", color: .red)
                }
                codeBlock(change.after, title: change.before == nil ? "New file" : "After", color: appearance.accent)
            }
            .padding(.vertical, 8)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: change.before == nil ? "doc.badge.plus" : "doc.text")
                    .foregroundStyle(appearance.accent)
                VStack(alignment: .leading, spacing: 3) {
                    Text(change.path).font(.subheadline.monospaced()).lineLimit(2)
                    Text(change.before == nil ? "Created" : "Modified")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                // Counts describe complete snapshots, rather than claiming a line diff.
                Text("\(removedLines) → \(addedLines) lines")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .tint(.primary)
    }

    private func codeBlock(_ text: String, title: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(color)
            ScrollView(.horizontal) {
                Text(text.isEmpty ? "(empty file)" : text)
                    .font(.caption.monospaced()).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
    }
}

struct ChangeReviewView: View {
    let changes: [FileChange]
    @Environment(\.dismiss) private var dismiss
    @Environment(\.workspaceAppearance) private var appearance

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(changes) { FileChangeDisclosure(change: $0) }
                        .listRowBackground(appearance.surface)
                } header: {
                    Text("\(changes.count) file changes")
                } footer: {
                    Text("Before and after show complete file snapshots. Changes are already saved in the workspace.")
                }
            }
            .overlay {
                if changes.isEmpty {
                    ContentUnavailableView("No changes yet", systemImage: "doc.text.magnifyingglass", description: Text("Files created or edited in this workspace appear here."))
                }
            }
            .scrollContentBackground(.hidden)
            .background(appearance.canvas)
            .tint(appearance.accent)
            .navigationTitle("Changes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}
