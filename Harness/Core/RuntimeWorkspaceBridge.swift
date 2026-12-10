import Foundation

/// Explicit text transfers between the device workspace and the runtime host.
/// Local and remote files never synchronize implicitly.
public actor RuntimeWorkspaceBridge {
    private let workspace: WorkspaceService
    private let runtime: RuntimeClient
    private let onChange: @Sendable (FileChange) async -> Void
    public static let mutatingToolNames: Set<String> = ["runtime_push_file", "runtime_pull_file"]

    public init(workspace: WorkspaceService, runtime: RuntimeClient,
                onChange: @escaping @Sendable (FileChange) async -> Void = { _ in }) {
        self.workspace = workspace
        self.runtime = runtime
        self.onChange = onChange
    }

    public static var definitions: [ToolDefinition] {
        ["runtime_push_file", "runtime_pull_file"].map { name in
            ToolDefinition(name: name, description: name == "runtime_push_file"
                ? "Copy one native UTF-8 workspace file to the same path on the runtime host. Maximum 24000 characters. Explicitly overwrites that remote file."
                : "Copy one complete runtime UTF-8 text file to the same path in the native workspace. Maximum 24000 characters; rejects truncated content. Required before github_commit of a remote edit.",
                parameters: ["type": .string("object"), "properties": .object(["path": .object(["type": .string("string"), "description": .string("Relative file path in both workspaces.")])]), "required": .array([.string("path")]), "additionalProperties": .bool(false)])
        }
    }

    public func execute(name: String, arguments: [String: JSONValue]) async throws -> String {
        guard Set(arguments.keys) == ["path"], let path = arguments["path"]?.stringValue else {
            throw AgentRunner.RunnerError.invalidArguments("Supply only a relative path.")
        }
        try Task.checkCancellation()
        switch name {
        case "runtime_push_file":
            let content = try await workspace.read(path: path)
            guard content.count <= 24_000 else { throw AgentRunner.RunnerError.invalidArguments("Text transfers are limited to 24000 characters.") }
            return try await runtime.execute(name: "runtime_write_file", arguments: ["path": .string(path), "content": .string(content)])
        case "runtime_pull_file":
            let result = try await runtime.execute(name: "runtime_read_file", arguments: ["path": .string(path)])
            let fields = try JSONDecoder().decode([String: JSONValue].self, from: Data(result.utf8))
            guard fields["truncated"] == .bool(false), let content = fields["content"]?.stringValue,
                  content.count <= 24_000 else {
                throw AgentRunner.RunnerError.invalidArguments("The runtime did not return a complete text file of at most 24000 characters; no native file was changed.")
            }
            try Task.checkCancellation()
            let change = try await workspace.write(path: path, content: content)
            await onChange(change)
            return String(decoding: try JSONEncoder().encode(["path": .string(path), "written": .bool(true), "source": .string("runtime"), "characters": .number(Double(content.count))] as [String: JSONValue]), as: UTF8.self)
        default: throw AgentRunner.RunnerError.unknownTool(name)
        }
    }
}
