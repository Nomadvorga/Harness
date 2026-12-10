import Foundation
import XCTest
@testable import HarnessCore

final class ChatCommandTests: XCTestCase {
    func testOrdinaryMessagesAreNotCommands() {
        for text in ["", "  \n", "hello", "Explain /models", "https://example.com/help", "`/stop`"] {
            XCTAssertNil(ChatCommand.parse(text), text)
        }
    }

    func testBuiltInCommandsAndAliasesAreCaseInsensitive() {
        let examples: [(String, ChatCommand)] = [
            ("/help", .help), ("/HELP", .help),
            ("/models", .models("")), ("/model", .models("")),
            ("/effort", .effort("")), ("/compact", .compact),
            ("/new", .newThread), ("/clear", .clear),
            ("/status", .status), ("/context", .context), ("/cost", .cost),
            ("/tools", .tools), ("/skills", .skills), ("/agents", .agents),
            ("/theme", .theme("")), ("/stop", .stop), ("/cancel", .stop),
            ("/commands", .help), ("/autocompact", .autoCompact("")),
            ("/retry", .retry), ("/rename", .rename("")), ("/export", .export(""))
        ]
        for (text, expected) in examples {
            XCTAssertEqual(ChatCommand.parse(text), expected, text)
            XCTAssertEqual(ChatCommand.parse("  \n" + text.uppercased() + " \n"), expected, text)
        }
    }

    func testArgumentsPreserveCaseAndInternalWhitespace() {
        XCTAssertEqual(ChatCommand.parse(" /MoDeL  Vendor/GPT-6.1-sol  \n"), .models("Vendor/GPT-6.1-sol"))
        XCTAssertEqual(ChatCommand.parse("/MODELS\tProvider Model"), .models("Provider Model"))
        XCTAssertEqual(ChatCommand.parse("/EFFORT High"), .effort("High"))
        XCTAssertEqual(ChatCommand.parse("/THEME\nDark"), .theme("Dark"))
        XCTAssertEqual(ChatCommand.parse("/model one  two"), .models("one  two"))
    }

    func testUnknownCommandsDoNotMatchKnownPrefixes() {
        XCTAssertEqual(ChatCommand.parse("/models-extra hi"), .unknown("models-extra"))
        XCTAssertEqual(ChatCommand.parse("/CUSTOM value"), .unknown("custom"))
        XCTAssertEqual(ChatCommand.parse("/"), .unknown(""))
        XCTAssertEqual(ChatCommand.parse("//help"), .unknown("/help"))
    }

    func testCatalogContainsUniqueParseableSuggestions() {
        let suggestions = ChatCommandCatalog.all
        XCTAssertEqual(Set(suggestions.map(\.id)).count, suggestions.count)
        XCTAssertEqual(Set(suggestions.map(\.name)), Set([
            "/help", "/models", "/model", "/effort", "/compact", "/new", "/clear",
            "/status", "/context", "/cost", "/tools", "/skills", "/agents", "/theme", "/stop",
            "/cancel", "/commands", "/autocompact", "/retry", "/rename", "/export"
        ]))
        for suggestion in suggestions {
            XCTAssertFalse(suggestion.description.isEmpty)
            guard let command = ChatCommand.parse(suggestion.name) else { return XCTFail(suggestion.name) }
            if case .unknown = command { XCTFail("Catalog entry must resolve: \(suggestion.name)") }
        }
        XCTAssertFalse(suggestions.first(where: { $0.name == "/models" })?.argumentHint.isEmpty ?? true)
    }

    func testSuggestionsMatchCommandPrefixAndKeepArgumentHint() {
        XCTAssertEqual(ChatCommandCatalog.matching("/").map(\.name), ChatCommandCatalog.all.map(\.name))
        XCTAssertEqual(ChatCommandCatalog.matching(" /MoD ").map(\.name), ["/models", "/model"])
        XCTAssertEqual(ChatCommandCatalog.matching("/model Vendor/GPT").map(\.name), ["/model"])
        XCTAssertEqual(ChatCommandCatalog.matching("/effort high").map(\.name), ["/effort"])
        XCTAssertTrue(ChatCommandCatalog.matching("ordinary text").isEmpty)
        XCTAssertTrue(ChatCommandCatalog.matching("").isEmpty)
        XCTAssertTrue(ChatCommandCatalog.matching("/missing").isEmpty)
    }

    func testValidationRejectsInvalidArgumentsAndPreservesCustomCommands() {
        for text in ["/effort turbo", "/theme black", "/export pdf", "/rename", "/stop now", "/compact please", "/models first\nsecond", "/rename " + String(repeating: "x", count: 121), "/model " + String(repeating: "x", count: 257)] {
            XCTAssertNotNil(ChatCommandCatalog.validationError(for: text), text)
        }
        for text in ["/effort XHIGH", "/effort DEFAULT", "/theme LIGHT", "/export JSON", "/rename Новый проект 🌍", "/model Vendor/GPT-6.1-sol", "/custom arbitrary\nmultiline input", "ordinary message"] {
            XCTAssertNil(ChatCommandCatalog.validationError(for: text), text)
        }
        XCTAssertEqual(ChatCommand.parse("/rename  Новый  проект 🌍 "), .rename("Новый  проект 🌍"))
        XCTAssertEqual(ChatCommand.parse("/autocompact 80%"), .autoCompact("80%"))
        XCTAssertEqual(ChatCommand.parse("/export JSON"), .export("JSON"))
        for suggestion in ChatCommandCatalog.all where !suggestion.requiresArgument {
            XCTAssertNil(ChatCommandCatalog.validationError(for: suggestion.name), suggestion.name)
        }
    }

    func testAutoCompactThresholdsNormalizeAndRejectUnsafeValues() {
        let examples: [(String, Double)] = [("80%", 0.8), ("80", 0.8), ("0.8", 0.8), (" 70.5% ", 0.705), ("10%", 0.1), ("95", 0.95)]
        for (text, value) in examples {
            XCTAssertEqual(ChatCommandCatalog.autoCompactThreshold(for: text) ?? -1, value, accuracy: 0.000001, text)
            XCTAssertNil(ChatCommandCatalog.validationError(for: "/autocompact " + text), text)
        }
        for text in ["", "0", "1", "9%", "96%", "100", "-80", "NaN", "infinity", "8e1", "80%%", "80  %", "０.８", "0.8%", "."] {
            XCTAssertNil(ChatCommandCatalog.autoCompactThreshold(for: text), text)
            if !text.isEmpty { XCTAssertNotNil(ChatCommandCatalog.validationError(for: "/autocompact " + text), text) }
        }
        XCTAssertNil(ChatCommandCatalog.validationError(for: "/autocompact ON"))
        XCTAssertNil(ChatCommandCatalog.validationError(for: "/autocompact off"))
    }

    func testMetadataGeneratesCompleteHelpAndArgumentCompletions() {
        for suggestion in ChatCommandCatalog.all {
            XCTAssertTrue(ChatCommandCatalog.helpText.contains(suggestion.usage), suggestion.name)
            XCTAssertEqual(ChatCommandCatalog.suggestion(named: suggestion.name.uppercased()), suggestion)
        }
        XCTAssertEqual(ChatCommandCatalog.suggestion(named: "MODELS")?.name, "/models")
        XCTAssertEqual(ChatCommandCatalog.suggestion(named: "/rename")?.requiresArgument, true)
        XCTAssertEqual(ChatCommandCatalog.suggestion(named: "/models")?.acceptsFreeformArgument, true)
        XCTAssertEqual(ChatCommandCatalog.completions(for: "/effort h").map(\.name), ["/effort high"])
        XCTAssertEqual(ChatCommandCatalog.completions(for: "/theme ").map(\.name), ["/theme system", "/theme light", "/theme dark"])
        XCTAssertEqual(ChatCommandCatalog.completions(for: "/THEME L").map(\.name), ["/theme light"])
        XCTAssertEqual(ChatCommandCatalog.completions(for: "/export j").map(\.name), ["/export json"])
        XCTAssertEqual(ChatCommandCatalog.completions(for: "/model Ven", argumentValues: ["models": ["Vendor/GPT", "Other/Model", "Vendor/GPT", "Vendor/Bad\nValue"]]).map(\.name), ["/model Vendor/GPT"])
        XCTAssertEqual(ChatCommandCatalog.completions(for: "/model no-match", argumentValues: ["models": ["Vendor/GPT"]]).map(\.name), ["/model"])
        XCTAssertTrue(ChatCommandCatalog.completions(for: "/stop ").isEmpty)
        XCTAssertTrue(ChatCommandCatalog.completions(for: "hello /theme").isEmpty)
        XCTAssertTrue(ChatCommandCatalog.completions(for: "/missing ").isEmpty)
    }

    func testPlainWorkspaceMarkdownAndUnclosedFrontmatterArePreserved() {
        let markdown = "Review this code.\n\nUse $ARGUMENTS.\n"
        let command = WorkspaceCommand(name: "review", markdown: markdown)
        XCTAssertEqual(command.id, "review")
        XCTAssertEqual(command.name, "review")
        XCTAssertEqual(command.template, markdown)
        XCTAssertEqual(command.description, "Workspace command")
        XCTAssertEqual(command.argumentHint, "")
        let unclosed = "---\ndescription: Not metadata without a closing delimiter\nKeep this text."
        XCTAssertEqual(WorkspaceCommand(name: "draft", markdown: unclosed).template, unclosed)
    }

    func testWorkspaceCommandDiscoveryUsesPrecedenceNamespacesAndMetadata() async throws {
        let (directory, workspace) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: directory) }
        let empty = try await WorkspaceCommand.loadAll(workspace: workspace)
        XCTAssertTrue(empty.isEmpty)
        _ = try await workspace.write(path: ".harness/commands/Review.md", content: "---\ndescription: Review safely\nargument-hint: <file>\n---\nReview $ARGUMENTS")
        _ = try await workspace.write(path: ".opencode/commands/review.md", content: "Lower priority")
        _ = try await workspace.write(path: ".opencode/commands/other.md", content: "Other command")
        _ = try await workspace.write(path: ".harness/commands/review/security.md", content: "Inspect security of $1")
        _ = try await workspace.write(path: ".harness/commands/help.md", content: "Reserved built-in")
        _ = try await workspace.write(path: ".harness/commands/.hidden.md", content: "Hidden")
        _ = try await workspace.write(path: ".harness/commands/invalid name.md", content: "Invalid")
        _ = try await workspace.write(path: ".harness/commands/readme.txt", content: "Not Markdown")
        let commands = try await WorkspaceCommand.loadAll(workspace: workspace)
        XCTAssertEqual(commands.map(\.name), ["other", "review", "review:security"])
        let review = try XCTUnwrap(commands.first(where: { $0.name == "review" }))
        XCTAssertEqual(review.path, ".harness/commands/Review.md")
        XCTAssertEqual(review.description, "Review safely")
        XCTAssertEqual(review.suggestion.usage, "/review <file>")
        XCTAssertEqual(review.expand(arguments: "Sources/App.swift"), "Review Sources/App.swift")
    }

    func testWorkspaceCommandDiscoveryDoesNotFollowFileOrDirectoryLinks() async throws {
        let (directory, workspace) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try await workspace.write(path: ".harness/commands/safe.md", content: "Safe command")
        let outside = directory.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try "Secret prompt".write(to: outside.appendingPathComponent("secret.md"), atomically: true, encoding: .utf8)
        let root = directory.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent(".harness/commands/linked.md"), withDestinationURL: outside.appendingPathComponent("secret.md"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent(".harness/commands/linked"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent(".opencode"), withDestinationURL: outside)
        let commands = try await WorkspaceCommand.loadAll(workspace: workspace)
        XCTAssertEqual(commands.map(\.name), ["safe"])
    }

    func testWorkspaceCommandDiscoveryBoundsPerPromptAndAggregateUTF8Bytes() async throws {
        let (directory, workspace) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: directory) }
        let maximumPrompt = String(repeating: "x", count: 128 * 1024)
        _ = try await workspace.write(path: ".harness/commands/oversized.md", content: maximumPrompt + "x")
        _ = try await workspace.write(path: ".harness/commands/unicode.md", content: String(repeating: "🌍", count: 32769))
        for index in 0..<65 {
            _ = try await workspace.write(path: ".harness/commands/prompt-\(index).md", content: maximumPrompt)
        }
        let commands = try await WorkspaceCommand.loadAll(workspace: workspace)
        XCTAssertEqual(commands.count, 64)
        XCTAssertFalse(commands.contains(where: { $0.name == "oversized" || $0.name == "unicode" }))
        XCTAssertEqual(commands.reduce(0) { $0 + $1.template.utf8.count }, 8 * 1024 * 1024)
    }

    func testWorkspaceCommandDiscoverySkipsUnreadablePromptsAndKeepsValidCommands() async throws {
        let (directory, workspace) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try await workspace.write(path: ".harness/commands/valid.md", content: "Keep this command")
        _ = try await workspace.write(path: ".opencode/commands/broken.md", content: "Fallback command")
        let commandsDirectory = directory.appendingPathComponent("workspace/.harness/commands", isDirectory: true)
        // Bypass WorkspaceService.write deliberately to exercise read-time errors
        // that imported or externally edited files can introduce.
        try Data([0xFF, 0xFE, 0xFF]).write(to: commandsDirectory.appendingPathComponent("broken.md"))
        try Data(repeating: 0x78, count: 8 * 1024 * 1024 + 1).write(to: commandsDirectory.appendingPathComponent("too-large.md"))
        let commands = try await WorkspaceCommand.loadAll(workspace: workspace)
        XCTAssertEqual(commands.map(\.name), ["broken", "valid"])
        XCTAssertEqual(commands.first(where: { $0.name == "broken" })?.path, ".opencode/commands/broken.md")
        XCTAssertEqual(commands.first(where: { $0.name == "valid" })?.template, "Keep this command")
    }

    func testWorkspaceCommandDiscoveryPropagatesCancellation() async throws {
        let (directory, workspace) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try await workspace.write(path: ".harness/commands/valid.md", content: "Valid command")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await WorkspaceCommand.loadAll(workspace: workspace)
        }
        do {
            _ = try await task.value
            XCTFail("Cancelled command discovery must not return a partial catalog")
        } catch is CancellationError {
            // Cancellation is intentionally not treated as a bad command file.
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
    }

    private func makeWorkspace() throws -> (URL, WorkspaceService) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("HarnessCommandTests-" + UUID().uuidString, isDirectory: true)
        let workspace = try WorkspaceService(root: directory.appendingPathComponent("workspace", isDirectory: true))
        return (directory, workspace)
    }

    func testBasicFrontmatterSeparatesMetadataFromPrompt() {
        let markdown = "---\r\ndescription: 'Review: selected code'\r\nargument-hint: \"<file> [focus]\"\r\nname: ignored-name\r\nunknown: ignored\r\n---\r\n\r\nReview $1 for $2.\r\n"
        let command = WorkspaceCommand.parse(name: "review", markdown: markdown)
        XCTAssertEqual(command.name, "review", "Command identity comes from the workspace filename")
        XCTAssertEqual(command.description, "Review: selected code")
        XCTAssertEqual(command.argumentHint, "<file> [focus]")
        XCTAssertEqual(command.template, "Review $1 for $2.")
        XCTAssertEqual(command.expand(arguments: "Sources/App.swift correctness"), "Review Sources/App.swift for correctness.")
    }

    func testFrontmatterQuotedScalarsAndUnknownKeysAreTextOnly() {
        let command = WorkspaceCommand(name: "check", markdown: "---\ndescription: 'Check user''s code'\nargument_hint: \"one\\ttwo\"\nrun: $(touch never)\n---\n!`touch never`\n$ARGUMENTS")
        XCTAssertEqual(command.description, "Check user's code")
        XCTAssertEqual(command.argumentHint, "one\ttwo")
        XCTAssertEqual(command.expand(arguments: "$(echo hello)"), "!`touch never`\n$(echo hello)")
    }

    func testWorkspaceExpansionUsesOneBasedPositionsAndCompleteArguments() {
        let command = WorkspaceCommand(name: "check", markdown: "all=[$ARGUMENTS] first=[$1] second=[$2] tenth=[$10] missing=[$20]")
        XCTAssertEqual(command.expand(arguments: "  a b c d e f g h i j  "), "all=[a b c d e f g h i j] first=[a] second=[b] tenth=[j] missing=[]")
        XCTAssertEqual(WorkspaceCommand(name: "empty", markdown: "$ARGUMENTS|$1|$2").expand(arguments: ""), "||")
    }

    func testHighestPositionConsumesRemainingArgumentsRegardlessOfTemplateOrder() {
        let command = WorkspaceCommand(name: "review", markdown: "$2 / $1 / $2")
        XCTAssertEqual(command.expand(arguments: #"first "two words" third fourth"#), "two words third fourth / first / two words third fourth")
        XCTAssertEqual(WorkspaceCommand(name: "all", markdown: "$1").expand(arguments: "one two three"), "one two three")
        XCTAssertEqual(WorkspaceCommand(name: "gaps", markdown: "$1|$3").expand(arguments: "a b c d e"), "a|c d e")
        XCTAssertEqual(WorkspaceCommand(name: "missing", markdown: "$1|$3").expand(arguments: "a b"), "a|")
        XCTAssertEqual(WorkspaceCommand(name: "tenth", markdown: "$1|$10").expand(arguments: "a b c d e f g h i j k l"), "a|j k l")
    }

    func testTemplateWithoutPlaceholdersAppendsArgumentsAfterBlankLine() {
        let command = WorkspaceCommand(name: "review", markdown: "Review the code.\n")
        XCTAssertEqual(command.expand(arguments: "  Sources/App.swift correctness  "), "Review the code.\n\nSources/App.swift correctness")
        XCTAssertEqual(command.expand(arguments: "  \n"), "Review the code.\n")
        let literal = WorkspaceCommand(name: "literal", markdown: "Keep $NAME and $(whoami) literal.")
        XCTAssertEqual(literal.expand(arguments: "$1"), "Keep $NAME and $(whoami) literal.\n\n$1")
        let metadata = WorkspaceCommand(name: "review", markdown: "---\ndescription: Review\n---\nInspect files.")
        XCTAssertEqual(metadata.expand(arguments: "one two"), "Inspect files.\n\none two")
    }

    func testPositionalArgumentsSupportQuotedSpacesEscapesAndEmptyArguments() {
        let command = WorkspaceCommand(name: "check", markdown: "$1|$2|$3|$4|$5")
        XCTAssertEqual(command.expand(arguments: #""two words" 'single quoted' escaped\ space "" final"#), "two words|single quoted|escaped space||final")
        XCTAssertEqual(WorkspaceCommand(name: "unicode", markdown: "$1|$2").expand(arguments: "\"Привет 🌍\" 文件.swift"), "Привет 🌍|文件.swift")
        XCTAssertEqual(WorkspaceCommand(name: "unfinished", markdown: "$1").expand(arguments: "\"unfinished argument"), "unfinished argument")
    }

    func testArgumentsAreNeverReexpandedAndOtherDollarSyntaxIsLiteral() {
        let command = WorkspaceCommand(name: "literal", markdown: "$1; $ARGUMENTS; $ARGUMENTS_SUFFIX; ${HOME}; $(whoami); $NAME")
        XCTAssertEqual(command.expand(arguments: "$2"), "$2; $2; $ARGUMENTS_SUFFIX; ${HOME}; $(whoami); $NAME")
        let hugePosition = WorkspaceCommand(name: "large", markdown: "before$999999999999999999999999999999999after")
        XCTAssertEqual(hugePosition.expand(arguments: "one"), "beforeafter")
    }
}
