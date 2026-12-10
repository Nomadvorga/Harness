import Foundation

/// Shipped, read-only Harness adaptations. Workspace skills take precedence by ID.
public enum BuiltInSkills {
    private static let entries: [(String, String, [String])] = [
        ("dsh-doc", "Harness architecture, tool calling, provider settings and Fish Pocket compatibility.", ["references/architecture.md"]),
        ("goal-grill", "Clarify consequential choices, then plan and verify a sustained coding task.", ["references/acceptance.md"]),
        ("ios-environment", "Native iOS files, remote command execution, Python, Node and actual environment limits.", ["references/capabilities.md"]),
        ("mini-apps", "Create portable small web apps with a remote preview; describes unavailable Pocket integration.", ["references/web-apps.md"]),
        ("office", "Route Word, Excel, PowerPoint and PDF work to verified runtime dependencies.", ["references/formats.md"]),
        ("office-tools", "Inspect and validate Office ZIP/XML packages using Python on the connected runtime.", ["references/package-checks.md"])
    ]

    public static var catalog: [WorkspaceSkill] {
        entries.map { name, description, _ in
            WorkspaceSkill(name: name, displayName: name, description: description,
                           path: "builtin://\(name)/SKILL.md", baseDirectory: "builtin://\(name)", automaticInvocation: true)
        }
    }

    public static func contains(_ skill: WorkspaceSkill) -> Bool { skill.path == "builtin://\(skill.name)/SKILL.md" }

    public static func resources(name: String) throws -> [String] {
        guard let entry = entries.first(where: { $0.0 == name }) else {
            throw ExtendedToolExecutor.ToolError.invalidArguments("Unknown built-in skill.")
        }
        return ["SKILL.md"] + entry.2
    }

    public static func read(name: String, path: String = "SKILL.md") throws -> String {
        guard try resources(name: name).contains(path),
              let root = Bundle.module.url(forResource: "Skills", withExtension: nil) else {
            throw ExtendedToolExecutor.ToolError.invalidArguments("Unknown bundled skill resource. Use its listed resource paths.")
        }
        return try String(contentsOf: root.appendingPathComponent(name).appendingPathComponent(path), encoding: .utf8)
    }
}
