import SwiftUI
import HarnessCore

/// Shared presentation helpers owned by the UI layer.
enum WorkspaceAppearance {
    static let accent = Color(red: 0.20, green: 0.64, blue: 0.49)
    static let canvas = Color(uiColor: .systemBackground)
    static let surface = Color(uiColor: .secondarySystemBackground)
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

    private var addedLines: Int { change.after.split(separator: "\n", omittingEmptySubsequences: false).count }
    private var removedLines: Int { change.before?.split(separator: "\n", omittingEmptySubsequences: false).count ?? 0 }

    var body: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 12) {
                if let before = change.before {
                    codeBlock(before, title: "Before", color: .red)
                }
                codeBlock(change.after, title: change.before == nil ? "New file" : "After", color: WorkspaceAppearance.accent)
            }
            .padding(.vertical, 8)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: change.before == nil ? "doc.badge.plus" : "doc.text")
                    .foregroundStyle(WorkspaceAppearance.accent)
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

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(changes) { FileChangeDisclosure(change: $0) }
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
            .navigationTitle("Changes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}
