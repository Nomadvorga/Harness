import Foundation

/// Commands handled locally before ordinary chat text is sent to a model.
public enum ChatCommand: Equatable, Sendable {
    case help
    case models(String)
    case effort(String)
    case compact
    case newThread
    case clear
    case status
    case context
    case cost
    case autoCompact(String)
    case retry
    case rename(String)
    case export(String)
    case tools
    case skills
    case agents
    case theme(String)
    case stop
    /// The lowercased command name without its leading slash.
    case unknown(String)

    public static func parse(_ text: String) -> ChatCommand? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("/") else { return nil }
        let parts = text.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
        guard let token = parts.first else { return nil }
        let name = String(token.dropFirst()).lowercased()
        let argument = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines) : ""
        switch name {
        case "help", "commands": return .help
        case "model", "models": return .models(argument)
        case "effort": return .effort(argument)
        case "compact": return .compact
        case "new": return .newThread
        case "clear": return .clear
        case "status": return .status
        case "context": return .context
        case "cost": return .cost
        case "autocompact": return .autoCompact(argument)
        case "retry": return .retry
        case "rename": return .rename(argument)
        case "export": return .export(argument)
        case "tools": return .tools
        case "skills": return .skills
        case "agents": return .agents
        case "theme": return .theme(argument)
        case "stop", "cancel": return .stop
        default: return .unknown(name)
        }
    }
}

public struct ChatCommandSuggestion: Identifiable, Equatable, Sendable {
    /// Slash-prefixed text suitable for inserting into the composer.
    public let name: String
    public let description: String
    public let argumentHint: String
    public var id: String { name }
    public var usage: String { argumentHint.isEmpty ? name : "\(name) \(argumentHint)" }
    public var requiresArgument: Bool { name == "/rename" }
    public var acceptsFreeformArgument: Bool { ["/model", "/models", "/rename", "/autocompact"].contains(name) }
    public var argumentChoices: [String] {
        switch name {
        case "/effort": return ChatCommandCatalog.effortChoices
        case "/theme": return ["system", "light", "dark"]
        case "/export": return ["markdown", "json"]
        case "/autocompact": return ["on", "off", "50%", "70%", "80%", "90%"]
        default: return []
        }
    }

    public init(name: String, description: String, argumentHint: String = "") {
        self.name = name
        self.description = description
        self.argumentHint = argumentHint
    }
}

public enum ChatCommandCatalog {
    /// Accepted syntax; providers may support only a subset of reasoning levels.
    public static let effortChoices = ["default", "none", "minimal", "low", "medium", "high", "xhigh"]

    public static var helpText: String {
        all.map { "\($0.usage) — \($0.description)" }.joined(separator: "\n")
    }

    public static func suggestion(named name: String) -> ChatCommandSuggestion? {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return all.first { $0.name == (value.hasPrefix("/") ? value : "/" + value) }
    }

    /// Supply live model IDs with key `models` or `/models`. Completion remains
    /// pure: this catalog never performs networking or mutates application state.
    public static func completions(for draft: String, argumentValues: [String: [String]] = [:]) -> [ChatCommandSuggestion] {
        let draft = String(draft.drop(while: { $0.isWhitespace }))
        guard draft.hasPrefix("/") else { return [] }
        guard draft.contains(where: { $0.isWhitespace }) else { return matching(draft) }
        let parts = draft.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
        guard let token = parts.first, let suggestion = suggestion(named: String(token)) else { return [] }
        let name = String(token.dropFirst()).lowercased()
        let canonicalName = name == "model" ? "models" : name
        let supplied = argumentValues["/" + name] ?? argumentValues[name]
            ?? argumentValues["/" + canonicalName] ?? argumentValues[canonicalName]
        let values = supplied ?? suggestion.argumentChoices
        let prefix = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines).lowercased() : ""
        var seen = Set<String>()
        let matches = values.filter {
            !$0.isEmpty && $0.rangeOfCharacter(from: .controlCharacters) == nil
                && $0.lowercased().hasPrefix(prefix) && seen.insert($0).inserted
        }.map { ChatCommandSuggestion(name: suggestion.name + " " + $0, description: suggestion.description) }
        if !matches.isEmpty { return matches }
        return suggestion.argumentHint.isEmpty ? [] : [suggestion]
    }

    /// Call before execution. Unknown names return nil so the application can
    /// resolve workspace Markdown commands. Parsing itself retains invalid input.
    public static func validationError(for text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("/") else { return nil }
        let parts = text.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
        guard let token = parts.first, let suggestion = suggestion(named: String(token)) else { return nil }
        let argument = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
        if argument.isEmpty { return suggestion.requiresArgument ? "Usage: \(suggestion.usage)" : nil }
        if suggestion.argumentHint.isEmpty { return "\(suggestion.name) does not accept arguments. Usage: \(suggestion.usage)" }
        if argument.rangeOfCharacter(from: .controlCharacters) != nil { return "The argument for \(suggestion.name) must be on one line without control characters." }
        switch suggestion.name {
        case "/model", "/models": return argument.count > 256 ? "Model IDs must be at most 256 characters." : nil
        case "/rename": return argument.count > 120 ? "Conversation titles must be at most 120 characters." : nil
        case "/autocompact":
            let lower = argument.lowercased()
            if lower == "on" || lower == "off" || autoCompactThreshold(for: argument) != nil { return nil }
            return "Use /autocompact on, off, or a threshold from 10% to 95% (for example /autocompact 80%)."
        default:
            if !suggestion.argumentChoices.isEmpty, !suggestion.argumentChoices.contains(argument.lowercased()) { return "Usage: \(suggestion.usage)" }
            return nil
        }
    }

    /// Normalizes `80%`, `80`, and `0.8` to 0.8; reserves at least 5% headroom.
    public static func autoCompactThreshold(for text: String) -> Double? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let percent = text.hasSuffix("%")
        let valueText = percent ? String(text.dropLast()) : text
        guard valueText.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }),
              let value = Double(valueText), value.isFinite else { return nil }
        let fraction = percent || value > 1 ? value / 100 : value
        return (0.1...0.95).contains(fraction) ? fraction : nil
    }

    public static let all: [ChatCommandSuggestion] = [
        .init(name: "/help", description: "Show available chat commands."),
        .init(name: "/models", description: "List models or select a model.", argumentHint: "[model ID]"),
        .init(name: "/model", description: "List models or select a model.", argumentHint: "[model ID]"),
        .init(name: "/effort", description: "Show or change reasoning effort.", argumentHint: "[default|none|minimal|low|medium|high|xhigh]"),
        .init(name: "/compact", description: "Compact the current conversation."),
        .init(name: "/new", description: "Start a new conversation."),
        .init(name: "/clear", description: "Clear the current conversation."),
        .init(name: "/status", description: "Show the current session and context status."),
        .init(name: "/context", description: "Show the current context status."),
        .init(name: "/cost", description: "Show available usage and cost information."),
        .init(name: "/tools", description: "List available workspace tools."),
        .init(name: "/skills", description: "List available workspace skills."),
        .init(name: "/agents", description: "Show available agent capabilities."),
        .init(name: "/theme", description: "Show or change the app theme.", argumentHint: "[system|light|dark]"),
        .init(name: "/stop", description: "Stop the current run."),
        .init(name: "/cancel", description: "Stop the current run (alias of /stop)."),
        .init(name: "/commands", description: "Show available chat commands (alias of /help)."),
        .init(name: "/autocompact", description: "Show, enable, disable, or set the automatic compaction threshold.", argumentHint: "[on|off|10…95%]"),
        .init(name: "/retry", description: "Retry the last failed message."),
        .init(name: "/rename", description: "Rename the current conversation.", argumentHint: "<title>"),
        .init(name: "/export", description: "Export the current conversation.", argumentHint: "[markdown|json]")
    ]

    public static func matching(_ draft: String) -> [ChatCommandSuggestion] {
        let draft = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard draft.hasPrefix("/") else { return [] }
        let token = String(draft.prefix(while: { !$0.isWhitespace })).lowercased()
        // Once arguments have started, retain only the exact command's hint.
        if draft.contains(where: { $0.isWhitespace }) {
            return all.filter { $0.name == token }
        }
        return all.filter { $0.name.hasPrefix(token) }
    }
}

/// A Markdown prompt template. Parsing and expansion only manipulate strings;
/// backticks, command substitutions, and frontmatter never execute code.
public struct WorkspaceCommand: Identifiable, Equatable, Sendable {
    public let name: String
    public let description: String
    public let argumentHint: String
    public let template: String
    /// Workspace-relative Markdown source, when loaded from the workspace.
    public let path: String?
    public var id: String { name }
    public var suggestion: ChatCommandSuggestion {
        ChatCommandSuggestion(name: "/" + name, description: description, argumentHint: argumentHint)
    }

    /// `name` normally comes from the Markdown filename, without its extension.
    /// A closed leading `---` block may supply single-line description and
    /// argument-hint scalars. Unknown metadata is ignored, never evaluated.
    public init(name: String, markdown: String, path: String? = nil) {
        self.name = name
        self.path = path
        let normalized = markdown.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        var metadata: [String: String] = [:]
        if lines.first?.trimmingCharacters(in: .whitespaces) == "---",
           let end = lines.indices.dropFirst().first(where: { lines[$0].trimmingCharacters(in: .whitespaces) == "---" }) {
            for line in lines[1..<end] {
                guard !line.hasPrefix(" "), !line.hasPrefix("\t"), let colon = line.firstIndex(of: ":") else { continue }
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                metadata[key] = Self.scalar(value)
            }
            self.template = lines.dropFirst(end + 1).joined(separator: "\n").trimmingCharacters(in: .newlines)
        } else {
            // An unclosed delimiter is content, not a reason to discard the prompt.
            self.template = normalized
        }
        self.description = metadata["description"] ?? "Workspace command"
        self.argumentHint = metadata["argument-hint"] ?? metadata["argument_hint"] ?? ""
    }

    /// Discovers Markdown prompts through WorkspaceService's no-symlink API.
    /// Harness commands take precedence over OpenCode commands with the same
    /// case-insensitive name. Nested directories use `folder:command` names.
    /// Built-ins are reserved. Discovery is bounded to 256 directories/files,
    /// eight namespace levels, 128 KiB per prompt, and 8 MiB of retained text.
    /// Oversized prompts are skipped. WorkspaceService also caps transient reads.
    public static func loadAll(workspace: WorkspaceService) async throws -> [WorkspaceCommand] {
        let roots = try await workspace.list()
        var result: [String: WorkspaceCommand] = [:]
        var visitedDirectories = 0
        var visitedFiles = 0
        var retainedBytes = 0
        for configuration in [".harness", ".opencode"] {
            guard roots.contains(where: { $0.path == configuration && $0.isDirectory }) else { continue }
            let contents = try await workspace.list(path: configuration)
            let base = configuration + "/commands"
            guard contents.contains(where: { $0.path == base && $0.isDirectory }) else { continue }
            var pending: [(path: String, depth: Int)] = [(base, 0)]
            while let directory = pending.popLast(), visitedDirectories < 256, visitedFiles < 256 {
                try Task.checkCancellation()
                visitedDirectories += 1
                let entries = try await workspace.list(path: directory.path)
                for entry in entries.sorted(by: { $0.path < $1.path }) {
                    let relative = String(entry.path.dropFirst(base.count + 1))
                    let components = relative.split(separator: "/").map(String.init)
                    guard !components.contains(where: { $0.hasPrefix(".") }) else { continue }
                    if entry.isDirectory {
                        if directory.depth < 8 { pending.append((entry.path, directory.depth + 1)) }
                        continue
                    }
                    guard visitedFiles < 256, entry.path.lowercased().hasSuffix(".md") else { continue }
                    visitedFiles += 1
                    let name = String(relative.dropLast(3)).replacingOccurrences(of: "/", with: ":").lowercased()
                    guard isValidName(name), ChatCommandCatalog.suggestion(named: name) == nil, result[name] == nil else { continue }
                    let markdown: String
                    do {
                        try Task.checkCancellation()
                        markdown = try await workspace.read(path: entry.path)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        // A malformed, oversized, or concurrently removed prompt
                        // must not hide the remaining workspace command catalog.
                        try Task.checkCancellation()
                        continue
                    }
                    let bytes = markdown.utf8.count
                    guard bytes <= 128 * 1024, retainedBytes + bytes <= 8 * 1024 * 1024 else { continue }
                    retainedBytes += bytes
                    result[name] = WorkspaceCommand(name: name, markdown: markdown, path: entry.path)
                }
            }
        }
        return result.values.sorted { $0.name < $1.name }
    }

    private static func isValidName(_ name: String) -> Bool {
        let components = name.split(separator: ":", omittingEmptySubsequences: false)
        return !name.isEmpty && name.count <= 120 && components.allSatisfy { component in
            guard let first = component.first, first.isLetter || first.isNumber else { return false }
            return component.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        }
    }

    public static func parse(name: String, markdown: String) -> WorkspaceCommand {
        WorkspaceCommand(name: name, markdown: markdown)
    }

    /// Replaces $ARGUMENTS and one-based $1, $2, ... placeholders in one pass.
    /// Quotes group positional arguments; the highest position takes all remaining
    /// arguments, and missing positions expand to empty text. Without placeholders,
    /// nonempty arguments are appended after a blank line.
    /// Inserted arguments are never scanned again as template syntax.
    public func expand(arguments: String) -> String {
        let arguments = arguments.trimmingCharacters(in: .whitespacesAndNewlines)
        let positions = Self.positionalArguments(arguments)
        let characters = Array(template)
        var highestPosition = 0
        var cursor = 0
        while cursor < characters.count {
            guard characters[cursor] == "$" else { cursor += 1; continue }
            cursor += 1
            let start = cursor
            while cursor < characters.count, characters[cursor].isASCII, characters[cursor].isNumber { cursor += 1 }
            if cursor > start {
                highestPosition = max(highestPosition, Int(String(characters[start..<cursor])) ?? Int.max)
            }
        }
        var result = ""
        var hasPlaceholder = false
        var index = 0
        while index < characters.count {
            guard characters[index] == "$" else {
                result.append(characters[index]); index += 1; continue
            }
            let start = index
            index += 1
            let argumentToken = Array("ARGUMENTS")
            if index + argumentToken.count <= characters.count,
               Array(characters[index..<(index + argumentToken.count)]) == argumentToken {
                let end = index + argumentToken.count
                if end == characters.count || !Self.isIdentifierCharacter(characters[end]) {
                    hasPlaceholder = true
                    result += arguments
                    index = end
                    continue
                }
            }
            let digitStart = index
            while index < characters.count, characters[index].isASCII, characters[index].isNumber { index += 1 }
            if index > digitStart {
                hasPlaceholder = true
                let number = Int(String(characters[digitStart..<index])) ?? Int.max
                if number > 0, number <= positions.count {
                    result += number == highestPosition ? positions[(number - 1)...].joined(separator: " ") : positions[number - 1]
                }
                continue
            }
            result.append(characters[start])
        }
        if !hasPlaceholder, !arguments.isEmpty {
            return result.trimmingCharacters(in: .newlines) + "\n\n" + arguments
        }
        return result
    }

    private static func scalar(_ text: String) -> String {
        guard text.count >= 2, let first = text.first, text.last == first else { return text }
        if first == "\"" {
            // JSON string decoding handles common double-quoted scalar escapes.
            return (try? JSONDecoder().decode(String.self, from: Data(text.utf8))) ?? String(text.dropFirst().dropLast())
        }
        if first == "'" { return String(text.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'") }
        return text
    }

    private static func isIdentifierCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_"
    }

    private static func positionalArguments(_ text: String) -> [String] {
        var values: [String] = []
        var current = ""
        var quote: Character?
        var escaped = false
        var started = false
        for character in text {
            if escaped {
                current.append(character); escaped = false; started = true
            } else if character == "\\", quote != "'" {
                escaped = true; started = true
            } else if let active = quote {
                if character == active { quote = nil }
                else { current.append(character) }
            } else if character == "\"" || character == "'" {
                quote = character; started = true
            } else if character.isWhitespace {
                if started { values.append(current); current = ""; started = false }
            } else {
                current.append(character); started = true
            }
        }
        if escaped { current.append("\\") }
        if started { values.append(current) }
        return values
    }
}
