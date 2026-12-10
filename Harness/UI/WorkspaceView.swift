import SwiftUI
import HarnessCore
import UniformTypeIdentifiers

@MainActor
struct WorkspaceView: View {
    @Bindable var store: AppStore
    @Environment(\.workspaceAppearance) private var appearance
    @Environment(\.dismiss) private var dismiss
    @State private var section = WorkspaceSection.files
    @State private var importing = false
    @State private var editingFile: WorkspaceFileReference?
    @State private var folder = ""
    @State private var showPublish = false
    @State private var showSettings = false

    private enum WorkspaceSection: String, CaseIterable, Identifiable {
        case files = "Files", github = "GitHub"
        var id: String { rawValue }
    }

    private var visibleEntries: [WorkspaceEntry] {
        let prefix = folder.isEmpty ? "" : folder + "/"
        var entries: [String: WorkspaceEntry] = [:]
        for entry in store.workspaceEntries where entry.path.hasPrefix(prefix) {
            let relative = String(entry.path.dropFirst(prefix.count))
            guard !relative.isEmpty else { continue }
            let parts = relative.split(separator: "/")
            guard let first = parts.first else { continue }
            let path = prefix + String(first)
            entries[path] = WorkspaceEntry(path: path, isDirectory: parts.count > 1 || entry.isDirectory)
        }
        return entries.values.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.path.localizedStandardCompare($1.path) == .orderedAscending
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Workspace source", selection: $section) {
                ForEach(WorkspaceSection.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).padding(.horizontal).padding(.vertical, 10)
            if section == .files { localFiles } else { repositories }
        }
        .navigationTitle("Workspace")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Import files", systemImage: "square.and.arrow.down") { importing = true }
                    Button("Refresh files", systemImage: "arrow.clockwise") { Task { await store.refreshFiles() } }
                    Button("Publish changes", systemImage: "arrow.triangle.pull") { showPublish = true }
                        .disabled(store.changes.isEmpty || !store.githubConnected)
                } label: { Image(systemName: "ellipsis.circle") }
                .accessibilityLabel("Workspace actions")
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): Task { await store.importFiles(urls) }
            case .failure(let error): store.errorMessage = error.localizedDescription
            }
        }
        .sheet(item: $editingFile) { WorkspaceFileEditor(store: store, path: $0.path) }
        .sheet(isPresented: $showPublish) { GitHubPublishView(store: store) }
        .sheet(isPresented: $showSettings) { NavigationStack { SettingsView(store: store) } }
        .task { await store.refreshFiles() }
        .tint(appearance.accent)
    }

    private var localFiles: some View {
        List {
            Section {
                if !folder.isEmpty {
                    Button {
                        folder = folder.split(separator: "/").dropLast().joined(separator: "/")
                    } label: { Label("Parent folder", systemImage: "arrow.turn.up.left") }
                }
                ForEach(visibleEntries) { entry in
                    Button {
                        if entry.isDirectory { folder = entry.path }
                        else { editingFile = WorkspaceFileReference(path: entry.path) }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: entry.isDirectory ? "folder.fill" : "doc.text")
                                .foregroundStyle(entry.isDirectory ? appearance.accent : Color.secondary)
                                .frame(width: 22)
                            Text(entry.path.split(separator: "/").last.map(String.init) ?? entry.path)
                                .font(.subheadline.monospaced()).foregroundStyle(.primary).lineLimit(2)
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                        }.padding(.vertical, 4)
                    }
                }
            } header: {
                Text(folder.isEmpty ? "Workspace files" : folder)
                    .textCase(nil)
            } footer: {
                Text("Imported files are copied into the workspace. Edits stay in the workspace until you export or publish them.")
            }
            if !store.changes.isEmpty {
                Section("Changes") {
                    ForEach(store.changes) { FileChangeDisclosure(change: $0) }
                    if store.githubConnected {
                        Button("Publish a pull request", systemImage: "arrow.triangle.pull") { showPublish = true }
                    }
                }
            }
            if visibleEntries.isEmpty {
                Section {
                    ContentUnavailableView {
                        Label(folder.isEmpty ? "Your workspace is ready" : "No files here", systemImage: "folder")
                    } description: {
                        Text("Import a file or bring one in from GitHub to get started.")
                    } actions: {
                        Button("Import files", systemImage: "plus") { importing = true }.buttonStyle(.bordered)
                    }
                    .listRowBackground(Color.clear)
                }
            }
        }
        .refreshable { await store.refreshFiles() }
    }

    private var repositories: some View {
        List {
            if store.githubConnected {
                Section {
                    ForEach(store.githubRepositories) { repo in
                        NavigationLink {
                            GitHubRepositoryBrowser(store: store, repo: repo)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: repo.isPrivate ? "lock" : "book.closed").foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(repo.name).font(.subheadline.weight(.medium))
                                    Text(repo.fullName).font(.caption).foregroundStyle(.secondary)
                                }
                            }.padding(.vertical, 4)
                        }
                    }
                } header: { Text(store.githubLogin) }
                if store.githubRepositories.isEmpty {
                    ContentUnavailableView("No repositories loaded", systemImage: "book.closed", description: Text("Refresh to load repositories available to your token."))
                }
                Button("Refresh repositories", systemImage: "arrow.clockwise") { Task { await store.loadGitHubRepositories() } }
            } else {
                ContentUnavailableView {
                    Label("Connect GitHub", systemImage: "network")
                } description: {
                    Text("Browse repository files and publish workspace changes as a pull request.")
                } actions: {
                    Button("Open settings") { showSettings = true }.buttonStyle(.borderedProminent)
                }
                .listRowBackground(Color.clear)
            }
        }
        .task { if store.githubConnected { await store.loadGitHubRepositories() } }
        .refreshable { if store.githubConnected { await store.loadGitHubRepositories() } }
    }
}

private struct WorkspaceFileReference: Identifiable {
    let path: String
    var id: String { path }
}

@MainActor
private struct WorkspaceFileEditor: View {
    @Bindable var store: AppStore
    let path: String
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var originalText = ""
    @State private var loading = true
    @State private var saving = false
    @State private var exportURL: URL?
    @State private var confirmDiscard = false
    @State private var loadFailed = false

    private var isDirty: Bool { text != originalText }

    var body: some View {
        NavigationStack {
            Group {
                if loading { ProgressView("Opening file…") }
                else if loadFailed {
                    ContentUnavailableView("Could not open file", systemImage: "exclamationmark.triangle", description: Text(store.errorMessage ?? "Try opening the file again."))
                } else {
                    VStack(spacing: 0) {
                        HStack {
                            Text(path).lineLimit(2)
                            Spacer()
                            Text(isDirty ? "Edited" : "Saved")
                        }
                        .font(.caption.monospaced()).foregroundStyle(.secondary).padding(12)
                        Divider()
                        TextEditor(text: $text)
                            .font(.system(.body, design: .monospaced))
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .padding(.horizontal, 8)
                            .accessibilityLabel("File contents")
                    }
                }
            }
            .navigationTitle(path.split(separator: "/").last.map(String.init) ?? "Editor")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { if isDirty { confirmDiscard = true } else { dismiss() } }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if let exportURL {
                        ShareLink(item: exportURL) { Image(systemName: "square.and.arrow.up") }
                            .accessibilityLabel("Share exported file")
                    } else {
                        Button {
                            Task { exportURL = await store.exportFile(path) }
                        } label: { Image(systemName: "square.and.arrow.up") }
                        .disabled(loading || saving || isDirty || loadFailed)
                        .accessibilityLabel("Prepare file export")
                    }
                    Button(saving ? "Saving…" : "Save") { Task { await save() } }
                        .disabled(loading || saving || !isDirty || loadFailed)
                }
            }
            .interactiveDismissDisabled(isDirty || saving)
            .confirmationDialog("Discard unsaved edits?", isPresented: $confirmDiscard, titleVisibility: .visible) {
                Button("Discard edits", role: .destructive) { dismiss() }
                Button("Keep editing", role: .cancel) {}
            }
            .task {
                store.errorMessage = nil
                await store.openFile(path)
                loadFailed = store.errorMessage != nil || store.selectedFilePath != path
                if !loadFailed { text = store.fileText; originalText = text }
                loading = false
            }
            .onChange(of: text) { _, _ in exportURL = nil }
        }
    }

    private func save() async {
        saving = true
        store.errorMessage = nil
        await store.saveFile(path, text: text)
        if store.errorMessage == nil { originalText = text }
        saving = false
    }
}

@MainActor
private struct GitHubRepositoryBrowser: View {
    @Bindable var store: AppStore
    @Environment(\.workspaceAppearance) private var appearance
    let repo: GitHubRepository
    @State private var path = ""
    @State private var ref = ""
    @State private var entries: [GitHubContent] = []
    @State private var loading = false
    @State private var error: String?
    @State private var preview: WorkspaceFileReference?
    @State private var requestID = UUID()

    var body: some View {
        List {
            Section {
                HStack {
                    Image(systemName: "arrow.triangle.branch").foregroundStyle(.secondary)
                    TextField("Branch or tag", text: $ref)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .onSubmit { Task { await load() } }
                    Button("Load") { Task { await load() } }.disabled(loading || ref.isEmpty)
                }
            } footer: { Text("Open a text file to preview and import it into the current workspace.") }
            Section {
                if !path.isEmpty {
                    Button {
                        path = path.split(separator: "/").dropLast().joined(separator: "/")
                        Task { await load() }
                    } label: { Label("Parent folder", systemImage: "arrow.turn.up.left") }
                }
                ForEach(entries.sorted { lhs, rhs in
                    lhs.isDirectory != rhs.isDirectory ? lhs.isDirectory : lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
                }) { entry in
                    Button {
                        if entry.isDirectory { path = entry.path; Task { await load() } }
                        else { preview = WorkspaceFileReference(path: entry.path) }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: entry.isDirectory ? "folder.fill" : "doc.text")
                                .foregroundStyle(entry.isDirectory ? appearance.accent : Color.secondary)
                            Text(entry.name).font(.subheadline.monospaced()).foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                        }.padding(.vertical, 3)
                    }.disabled(loading)
                }
                if loading { HStack { Spacer(); ProgressView(); Spacer() } }
                if let error { Text(error).font(.footnote).foregroundStyle(.red) }
                if entries.isEmpty && !loading && error == nil { Text("This directory is empty.").foregroundStyle(.secondary) }
            } header: { Text(path.isEmpty ? repo.fullName : path).textCase(nil) }
        }
        .navigationTitle(repo.name)
        .navigationBarTitleDisplayMode(.inline)
        .task { ref = repo.defaultBranch; await load() }
        .refreshable { await load() }
        .sheet(item: $preview) { GitHubFilePreview(store: store, repo: repo, path: $0.path, ref: ref) }
    }

    private func load() async {
        let currentRequest = UUID()
        requestID = currentRequest
        loading = true; error = nil; entries = []
        do {
            let client = try store.githubClient()
            let result = try await client.contents(owner: repo.ownerLogin, repo: repo.name, path: path, ref: ref)
            guard requestID == currentRequest else { return }
            entries = result
        } catch {
            guard requestID == currentRequest else { return }
            self.error = error.localizedDescription
        }
        if requestID == currentRequest { loading = false }
    }
}

@MainActor
private struct GitHubFilePreview: View {
    @Bindable var store: AppStore
    let repo: GitHubRepository
    let path: String
    let ref: String
    @Environment(\.dismiss) private var dismiss
    @State private var text: String?
    @State private var error: String?
    @State private var importing = false
    @State private var imported = false

    var body: some View {
        NavigationStack {
            Group {
                if let text {
                    ScrollView([.vertical, .horizontal]) {
                        Text(text).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .topLeading).padding()
                    }
                } else if let error {
                    ContentUnavailableView("Unable to preview file", systemImage: "doc.questionmark", description: Text(error))
                } else { ProgressView("Loading file…") }
            }
            .navigationTitle(path.split(separator: "/").last.map(String.init) ?? "Preview")
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("\(repo.fullName) · \(ref)").font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    Button {
                        Task {
                            importing = true
                            store.errorMessage = nil
                            await store.importGitHubFile(repo: repo, path: path, ref: ref)
                            if let message = store.errorMessage { error = message }
                            else { imported = true }
                            importing = false
                        }
                    } label: {
                        HStack { if importing { ProgressView() }; Label(imported ? "Imported to workspace" : "Import into workspace", systemImage: imported ? "checkmark" : "square.and.arrow.down") }
                            .frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(text == nil || importing || imported)
                    if let error, text != nil { Text(error).font(.caption).foregroundStyle(.red) }
                }.padding().background(.regularMaterial)
            }
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task {
                do {
                    let client = try store.githubClient()
                    text = try await client.readFile(owner: repo.ownerLogin, repo: repo.name, path: path, ref: ref)
                } catch { self.error = error.localizedDescription }
            }
        }
    }
}

@MainActor
private struct GitHubPublishView: View {
    @Bindable var store: AppStore
    @Environment(\.workspaceAppearance) private var appearance
    @Environment(\.dismiss) private var dismiss
    @State private var selectedRepoID: Int?
    @State private var base = ""
    @State private var branch = "harness/changes-" + String(UUID().uuidString.prefix(8)).lowercased()
    @State private var title = ""
    @State private var publishing = false
    @State private var publishedURL: URL?
    @State private var error: String?

    private var selectedRepo: GitHubRepository? { store.githubRepositories.first { $0.id == selectedRepoID } }
    private var canPublish: Bool {
        selectedRepo != nil && !store.changes.isEmpty && !base.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !branch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && branch != base && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !publishing
    }

    var body: some View {
        NavigationStack {
            Form {
                if let publishedURL {
                    Section {
                        Label("Pull request created", systemImage: "checkmark.circle.fill").foregroundStyle(appearance.accent)
                        Link("Open pull request", destination: publishedURL)
                        ShareLink(item: publishedURL)
                    }
                } else {
                    Section("Destination") {
                        Picker("Repository", selection: $selectedRepoID) {
                            Text("Choose a repository").tag(nil as Int?)
                            ForEach(store.githubRepositories) { Text($0.fullName).tag(Optional($0.id)) }
                        }
                        TextField("Base branch", text: $base)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        TextField("New branch", text: $branch)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                    }
                    Section {
                        TextField("Pull request title", text: $title, axis: .vertical).lineLimit(1...3)
                        Text("Creates a new branch, commits the listed workspace changes, and opens a pull request against the base branch.")
                            .font(.caption).foregroundStyle(.secondary)
                    } header: { Text("Pull request") }
                    Section("\(store.changes.count) file changes") {
                        ForEach(store.changes) { FileChangeDisclosure(change: $0) }
                    }
                    Section {
                        Button {
                            Task { await publish() }
                        } label: {
                            HStack { Spacer(); if publishing { ProgressView() }; Text(publishing ? "Publishing…" : "Create pull request"); Spacer() }
                        }.disabled(!canPublish)
                        if let error { Text(error).font(.footnote).foregroundStyle(.red) }
                    }
                }
            }
            .disabled(publishing)
            .navigationTitle("Publish changes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() }.disabled(publishing) } }
            .interactiveDismissDisabled(publishing)
            .task { await store.loadGitHubRepositories() }
            .onChange(of: selectedRepoID) { _, _ in base = selectedRepo?.defaultBranch ?? "" }
        }
    }

    private func publish() async {
        guard let repo = selectedRepo else { return }
        publishing = true; error = nil; store.errorMessage = nil
        publishedURL = await store.publishGitHub(repo: repo, base: base.trimmingCharacters(in: .whitespacesAndNewlines), branch: branch.trimmingCharacters(in: .whitespacesAndNewlines), title: title.trimmingCharacters(in: .whitespacesAndNewlines))
        if publishedURL == nil { error = store.errorMessage ?? "Publishing did not return a pull request URL. Try again." }
        publishing = false
    }
}
