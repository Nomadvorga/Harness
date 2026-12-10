import Foundation
import XCTest
@testable import HarnessCore

final class ExtendedToolsTests: XCTestCase {
    private func temporaryRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("extended-tools-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func decode(_ value: String) throws -> [String: JSONValue] {
        try JSONDecoder().decode([String: JSONValue].self, from: Data(value.utf8))
    }

    private func reject(_ action: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do { try await action(); XCTFail("Expected rejection", file: file, line: line) }
        catch { }
    }

    func testExactEditTracksChangeAndCanDelete() async throws {
        let workspace = try WorkspaceService(root: temporaryRoot())
        _ = try await workspace.write(path: "notes.txt", content: "Hello 🌍\nsecond line")
        let recorder = ExtendedChangeRecorder()
        let executor = ExtendedToolExecutor(workspace: workspace, onChange: { await recorder.append($0) })
        let output = try decode(await executor.execute(name: "edit_file", arguments: ["path": .string("notes.txt"), "old_string": .string("🌍"), "new_string": .string("world")]))
        XCTAssertEqual(output["written"], .bool(true))
        XCTAssertEqual(output["replacements"], .number(1))
        _ = try await executor.execute(name: "edit_file", arguments: ["path": .string("notes.txt"), "old_string": .string("\nsecond line"), "new_string": .string("")])
        let contents = try await workspace.read(path: "notes.txt")
        XCTAssertEqual(contents, "Hello world")
        let changes = await recorder.changes
        XCTAssertEqual(changes.count, 2)
        XCTAssertEqual(changes[0].before, "Hello 🌍\nsecond line")
        XCTAssertEqual(changes[0].after, "Hello world\nsecond line")
        XCTAssertEqual(changes[1].after, "Hello world")
    }

    func testAmbiguousMissingAndEmptyEditsDoNotMutateOrNotify() async throws {
        let workspace = try WorkspaceService(root: temporaryRoot())
        _ = try await workspace.write(path: "repeat.txt", content: "cat cat")
        let recorder = ExtendedChangeRecorder()
        let executor = ExtendedToolExecutor(workspace: workspace, onChange: { await recorder.append($0) })
        for old in ["cat", "dog", ""] {
            await reject { _ = try await executor.execute(name: "edit_file", arguments: ["path": .string("repeat.txt"), "old_string": .string(old), "new_string": .string("changed")]) }
        }
        await reject { _ = try await executor.execute(name: "edit_file", arguments: ["path": .string("missing.txt"), "old_string": .string("cat"), "new_string": .string("changed")]) }
        let contents = try await workspace.read(path: "repeat.txt")
        XCTAssertEqual(contents, "cat cat")
        let changes = await recorder.changes
        XCTAssertTrue(changes.isEmpty)
        let result = try decode(await executor.execute(name: "edit_file", arguments: ["path": .string("repeat.txt"), "old_string": .string("cat"), "new_string": .string("dog"), "replace_all": .bool(true)]))
        XCTAssertEqual(result["replacements"], .number(2))
        let edited = try await workspace.read(path: "repeat.txt")
        XCTAssertEqual(edited, "dog dog")
    }

    func testEditIsLiteralAndRejectsOversizedExpansion() async throws {
        let workspace = try WorkspaceService(root: temporaryRoot())
        _ = try await workspace.write(path: "literal.txt", content: "é e\u{301} $1")
        let executor = ExtendedToolExecutor(workspace: workspace)
        _ = try await executor.execute(name: "edit_file", arguments: ["path": .string("literal.txt"), "old_string": .string("é"), "new_string": .string("$2")])
        let literal = try await workspace.read(path: "literal.txt")
        XCTAssertEqual(literal, "$2 e\u{301} $1")
        _ = try await workspace.write(path: "expand.txt", content: "aaaa")
        await reject { _ = try await executor.execute(name: "edit_file", arguments: ["path": .string("expand.txt"), "old_string": .string("a"), "new_string": .string(String(repeating: "b", count: 3 * 1024 * 1024)), "replace_all": .bool(true)]) }
        let unchanged = try await workspace.read(path: "expand.txt")
        XCTAssertEqual(unchanged, "aaaa")
    }

    func testEditTraversalAndSymlinksCannotEscapeWorkspace() async throws {
        let root = try temporaryRoot()
        let outside = try temporaryRoot()
        let secret = outside.appendingPathComponent("secret.txt")
        try "private".write(to: secret, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("linked"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("secret-link"), withDestinationURL: secret)
        let workspace = try WorkspaceService(root: root)
        let executor = ExtendedToolExecutor(workspace: workspace)
        for path in ["../secret.txt", "/secret.txt", "linked/secret.txt", "secret-link", "bad\\path"] {
            await reject { _ = try await executor.execute(name: "edit_file", arguments: ["path": .string(path), "old_string": .string("private"), "new_string": .string("public")]) }
        }
        XCTAssertEqual(try String(contentsOf: secret, encoding: .utf8), "private")
    }

    func testGlobAndRegexSearchReturnStructuredBoundedResults() async throws {
        let root = try temporaryRoot()
        let workspace = try WorkspaceService(root: root)
        _ = try await workspace.write(path: "Root.swift", content: "let answer = 42\nNo match")
        _ = try await workspace.write(path: "nested/Other.swift", content: "LET answer = 24\nlet other = 5")
        _ = try await workspace.write(path: "nested/note.txt", content: "notes")
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("fake.swift"), withDestinationURL: root.appendingPathComponent("Root.swift"))
        let executor = ExtendedToolExecutor(workspace: workspace)
        let glob = try decode(await executor.execute(name: "glob", arguments: ["pattern": .string("**/*.swift")]))
        XCTAssertEqual(glob["files"], .array([.string("Root.swift"), .string("nested/Other.swift")]))
        XCTAssertEqual(glob["truncated"], .bool(false))
        let scoped = try decode(await executor.execute(name: "glob", arguments: ["pattern": .string("*.swift"), "path": .string("./nested")]))
        XCTAssertEqual(scoped["files"], .array([.string("nested/Other.swift")]))
        let question = try decode(await executor.execute(name: "glob", arguments: ["pattern": .string("Root.swif?")]))
        XCTAssertEqual(question["files"], .array([.string("Root.swift")]))
        let result = try decode(await executor.execute(name: "grep", arguments: ["pattern": .string("^let answer = [0-9]+$"), "case_sensitive": .bool(false)]))
        guard let value = result["matches"], case .array(let matches) = value else { return XCTFail("Missing matches") }
        XCTAssertEqual(matches.count, 2)
        XCTAssertEqual(matches[0].objectValue?["line"], .number(1))
        XCTAssertEqual(matches[1].objectValue?["path"], .string("nested/Other.swift"))
        await reject { _ = try await executor.execute(name: "grep", arguments: ["pattern": .string("[")]) }
        await reject { _ = try await executor.execute(name: "glob", arguments: ["pattern": .string("../*")]) }
        await reject { _ = try await executor.execute(name: "glob", arguments: ["pattern": .string("*"), "path": .string("../")]) }
        await reject { _ = try await executor.execute(name: "grep", arguments: ["pattern": .string(".*"), "path": .string("../")]) }
    }

    func testGrepCapsMatchCountAndMarksTruncation() async throws {
        let workspace = try WorkspaceService(root: temporaryRoot())
        _ = try await workspace.write(path: "many.txt", content: Array(repeating: "match", count: 150).joined(separator: "\n"))
        let executor = ExtendedToolExecutor(workspace: workspace)
        let result = try decode(await executor.execute(name: "grep", arguments: ["pattern": .string("match")]))
        guard let value = result["matches"], case .array(let matches) = value else { return XCTFail("Missing matches") }
        XCTAssertEqual(matches.count, 100)
        XCTAssertEqual(result["truncated"], .bool(true))
    }

    func testGlobTraversalCapsEntriesAt1000() async throws {
        let root = try temporaryRoot()
        for index in 0..<1005 {
            try "x".write(to: root.appendingPathComponent("\(index).txt"), atomically: true, encoding: .utf8)
        }
        let workspace = try WorkspaceService(root: root)
        let executor = ExtendedToolExecutor(workspace: workspace)
        let result = try decode(await executor.execute(name: "glob", arguments: ["pattern": .string("*.txt")]))
        guard let value = result["files"], case .array(let files) = value else { return XCTFail("Missing files") }
        XCTAssertEqual(files.count, 1000)
        XCTAssertEqual(result["truncated"], .bool(true))
    }

    func testSkillsPrecedenceLoadingAndSymlinkRejection() async throws {
        let root = try temporaryRoot()
        let outside = try temporaryRoot()
        let workspace = try WorkspaceService(root: root)
        _ = try await workspace.write(path: ".harness/skills/review/SKILL.md", content: "Harness review")
        _ = try await workspace.write(path: ".opencode/skills/review/SKILL.md", content: "OpenCode review")
        _ = try await workspace.write(path: ".opencode/skills/build/SKILL.md", content: "Build safely")
        _ = try await workspace.write(path: ".agents/skills/test/SKILL.md", content: "Test carefully")
        try "secret".write(to: outside.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent(".harness/skills/escape"), withDestinationURL: outside)
        let executor = ExtendedToolExecutor(workspace: workspace)
        let listing = try decode(await executor.execute(name: "list_skills", arguments: [:]))
        guard let value = listing["skills"], case .array(let skills) = value else { return XCTFail("Missing skills") }
        XCTAssertEqual(Set(skills.compactMap { $0.objectValue?["name"]?.stringValue }), Set(["review", "build", "test"] + BuiltInSkills.catalog.map(\.name)))
        let review = try decode(await executor.execute(name: "skill", arguments: ["name": .string("review")]))
        XCTAssertEqual(review["content"], .string("Harness review"))
        XCTAssertEqual(review["untrusted"], .bool(true))
        for name in ["../review", "/review", "escape", ".", "..", "bad\\name"] {
            await reject { _ = try await executor.execute(name: "skill", arguments: ["name": .string(name)]) }
        }
        let build = try decode(await executor.execute(name: "skill", arguments: ["name": .string("build")]))
        XCTAssertEqual(build["path"], .string(".opencode/skills/build/SKILL.md"))
    }

    func testSkillsRejectSymlinkRootsAndDocuments() async throws {
        let root = try temporaryRoot()
        let outside = try temporaryRoot()
        let workspace = try WorkspaceService(root: root)
        _ = try await workspace.write(path: ".agents/skills/linked/placeholder", content: "")
        let secret = outside.appendingPathComponent("SKILL.md")
        try "secret".write(to: secret, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent(".agents/skills/linked/SKILL.md"), withDestinationURL: secret)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent(".harness"), withDestinationURL: outside)
        let executor = ExtendedToolExecutor(workspace: workspace)
        let listing = try decode(await executor.execute(name: "list_skills", arguments: [:]))
        guard case .array(let skills)? = listing["skills"] else { return XCTFail("Missing skills") }
        XCTAssertEqual(skills.count, 6)
        await reject { _ = try await executor.execute(name: "skill", arguments: ["name": .string("linked")]) }
    }

    func testTodoReplacementIsStructuredAtomicAndExecutorLocal() async throws {
        let workspace = try WorkspaceService(root: temporaryRoot())
        let executor = ExtendedToolExecutor(workspace: workspace)
        let initial = try decode(await executor.execute(name: "todo_read", arguments: [:]))
        XCTAssertEqual(initial["todos"], .array([]))
        let todos: JSONValue = .array([
            .object(["content": .string("Read files"), "status": .string("completed")]),
            .object(["content": .string("Implement"), "status": .string("in_progress")]),
            .object(["content": .string("Verify"), "status": .string("pending")])
        ])
        let written = try decode(await executor.execute(name: "todo_write", arguments: ["todos": todos]))
        XCTAssertEqual(written["todos"], todos)
        let invalid: [JSONValue] = [
            .array([.object(["content": .string("valid"), "status": .string("pending")]), .object(["content": .string("bad"), "status": .string("done")])]),
            .array([.object(["content": .string("   "), "status": .string("pending")])]),
            .array([.object(["content": .string("bad"), "status": .string("pending"), "extra": .bool(true)])]),
            .string("not a list")
        ]
        for value in invalid { await reject { _ = try await executor.execute(name: "todo_write", arguments: ["todos": value]) } }
        let retained = try decode(await executor.execute(name: "todo_read", arguments: [:]))
        XCTAssertEqual(retained["todos"], todos)
        let other = ExtendedToolExecutor(workspace: workspace)
        let separate = try decode(await other.execute(name: "todo_read", arguments: [:]))
        XCTAssertEqual(separate["todos"], .array([]))
        _ = try await executor.execute(name: "todo_write", arguments: ["todos": .array([])])
        let cleared = try decode(await executor.execute(name: "todo_read", arguments: [:]))
        XCTAssertEqual(cleared["todos"], .array([]))
    }

    func testWebFetchRejectsUnsafeURLsBeforeNetwork() async throws {
        let workspace = try WorkspaceService(root: temporaryRoot())
        let executor = ExtendedToolExecutor(workspace: workspace)
        for url in ["file:///etc/passwd", "ftp://example.invalid/a", "https://user:password@example.invalid", "https://user@example.invalid", "https://example.invalid/#secret", "/relative", "https:///missing-host"] {
            await reject { _ = try await executor.execute(name: "web_fetch", arguments: ["url": .string(url)]) }
        }
    }

    func testSkillCatalogIncludesFlatGroupedAndClaudeSkillsWithMetadata() async throws {
        let workspace = try WorkspaceService(root: temporaryRoot())
        _ = try await workspace.write(path: ".opencode/skills/releases/publish/SKILL.md", content: """
            ---
            name: 'Publish Release'
            description: >-
              Prepare release notes
              and verify the release.
            disable-model-invocation: true
            metadata:
              opencode/autoinvoke: true
            ---
            Release instructions.
            """)
        _ = try await workspace.write(path: ".harness/skills/manual.md", content: """
            ---
            description: Explicit use only
            disable-model-invocation: true
            ---
            Manual instructions.
            """)
        _ = try await workspace.write(path: ".claude/skills/compat/SKILL.md", content: "Claude compatible skill")
        _ = try await workspace.write(path: ".opencode/skills/releases/publish/nested/SKILL.md", content: "Must not become another skill")
        _ = try await workspace.write(path: ".opencode/skills/.hidden/SKILL.md", content: "Hidden")
        _ = try await workspace.write(path: ".opencode/skills/node_modules/ignored/SKILL.md", content: "Dependency")
        let executor = ExtendedToolExecutor(workspace: workspace)
        let catalog = try await executor.listSkills()
        XCTAssertEqual(Set(catalog.map(\.name)), Set(["publish", "manual", "compat"] + BuiltInSkills.catalog.map(\.name)))
        let publish = try XCTUnwrap(catalog.first { $0.name == "publish" })
        XCTAssertEqual(publish.id, "publish")
        XCTAssertEqual(publish.displayName, "Publish Release")
        XCTAssertEqual(publish.description, "Prepare release notes and verify the release.")
        XCTAssertEqual(publish.baseDirectory, ".opencode/skills/releases/publish")
        XCTAssertTrue(publish.automaticInvocation, "OpenCode metadata takes precedence over the compatibility flag")
        let manual = try XCTUnwrap(catalog.first { $0.name == "manual" })
        XCTAssertFalse(manual.automaticInvocation)
        XCTAssertEqual(manual.baseDirectory, ".harness/skills")
        let explicit = try decode(await executor.execute(name: "skill", arguments: ["name": .string("manual")]))
        XCTAssertEqual(explicit["automatic_invocation"], .bool(false))
        XCTAssertEqual(explicit["untrusted"], .bool(true))
    }

    func testSkillReadsUseCharacterPaginationWithoutLosingUnicode() async throws {
        let workspace = try WorkspaceService(root: temporaryRoot())
        let content = "🌍éA\n" + String(repeating: "x", count: 24_010)
        _ = try await workspace.write(path: ".harness/skills/large/SKILL.md", content: content)
        let executor = ExtendedToolExecutor(workspace: workspace)
        let initial = try decode(await executor.execute(name: "skill", arguments: ["name": .string("large"), "limit": .number(3)]))
        XCTAssertEqual(initial["content"], .string("🌍éA"))
        XCTAssertEqual(initial["next_offset"], .number(3))
        XCTAssertEqual(initial["total_characters"], .number(Double(content.count)))
        XCTAssertEqual(initial["truncated"], .bool(true))
        let continuation = try decode(await executor.execute(name: "skill", arguments: ["name": .string("large"), "offset": .number(3), "limit": .number(2)]))
        XCTAssertEqual(continuation["content"], .string("\nx"))
        let end = try decode(await executor.execute(name: "skill", arguments: ["name": .string("large"), "offset": .number(Double(content.count))]))
        XCTAssertEqual(end["content"], .string(""))
        XCTAssertEqual(end["next_offset"], .null)
        XCTAssertEqual(end["truncated"], .bool(false))
        let invalid: [[String: JSONValue]] = [
            ["name": .string("large"), "offset": .number(-1)],
            ["name": .string("large"), "offset": .number(Double(content.count + 1))],
            ["name": .string("large"), "limit": .number(0)],
            ["name": .string("large"), "limit": .number(24_001)]
        ]
        for arguments in invalid { await reject { _ = try await executor.execute(name: "skill", arguments: arguments) } }
    }

    func testSearchFiltersAndLiteralModeRespectScopeAndLimits() async throws {
        let workspace = try WorkspaceService(root: temporaryRoot())
        _ = try await workspace.write(path: "src/a.swift", content: "a.b\naXb\na.b")
        _ = try await workspace.write(path: "src/nested/b.swift", content: "A.B")
        _ = try await workspace.write(path: "src/ignored.txt", content: "a.b")
        _ = try await workspace.write(path: "outside.swift", content: "a.b")
        let executor = ExtendedToolExecutor(workspace: workspace)
        let result = try decode(await executor.execute(name: "grep", arguments: ["path": .string("./src/"), "pattern": .string("a.b"), "literal": .bool(true), "case_sensitive": .bool(false), "include": .string("**/*.swift")]))
        guard case .array(let matches)? = result["matches"] else { return XCTFail("Missing matches") }
        XCTAssertEqual(matches.count, 3)
        XCTAssertEqual(matches.compactMap { $0.objectValue?["line"] }, [.number(1), .number(3), .number(1)])
        XCTAssertEqual(result["files_searched"], .number(2))
        let limited = try decode(await executor.execute(name: "grep", arguments: ["pattern": .string("a.b"), "limit": .number(1)]))
        guard case .array(let limitedMatches)? = limited["matches"] else { return XCTFail("Missing matches") }
        XCTAssertEqual(limitedMatches.count, 1)
        XCTAssertEqual(limited["truncated"], .bool(true))
        let glob = try decode(await executor.execute(name: "glob", arguments: ["pattern": .string("*.swift"), "limit": .number(1)]))
        guard case .array(let paths)? = glob["files"] else { return XCTFail("Missing files") }
        XCTAssertEqual(paths.count, 1)
        XCTAssertEqual(glob["truncated"], .bool(true))
        await reject { _ = try await executor.execute(name: "grep", arguments: ["pattern": .string("x"), "include": .string("../*.swift")]) }
        await reject { _ = try await executor.execute(name: "grep", arguments: ["pattern": .string("x"), "literal": .string("yes")]) }
        await reject { _ = try await executor.execute(name: "glob", arguments: ["pattern": .string("*"), "limit": .number(1.5)]) }
    }

    func testUnknownArgumentsAndNoOpEditsAreRejectedBeforeMutation() async throws {
        let workspace = try WorkspaceService(root: temporaryRoot())
        _ = try await workspace.write(path: "file.txt", content: "value")
        let recorder = ExtendedChangeRecorder()
        let executor = ExtendedToolExecutor(workspace: workspace, onChange: { await recorder.append($0) })
        await reject { _ = try await executor.execute(name: "todo_read", arguments: ["unexpected": .bool(true)]) }
        await reject { _ = try await executor.execute(name: "edit_file", arguments: ["path": .string("file.txt"), "old_string": .string("value"), "new_string": .string("value")]) }
        let changes = await recorder.changes
        XCTAssertTrue(changes.isEmpty)
        let content = try await workspace.read(path: "file.txt")
        XCTAssertEqual(content, "value")
    }

    func testCompareAndWriteRejectsStaleAndCanonicallyEquivalentSnapshots() async throws {
        let workspace = try WorkspaceService(root: temporaryRoot())
        _ = try await workspace.write(path: "snapshot.txt", content: "e\u{301}")
        await reject { _ = try await workspace.compareAndWrite(path: "snapshot.txt", expected: "é", content: "wrong") }
        let change = try await workspace.compareAndWrite(path: "snapshot.txt", expected: "e\u{301}", content: "updated")
        XCTAssertEqual(change.after, "updated")
        await reject { _ = try await workspace.compareAndWrite(path: "snapshot.txt", expected: "e\u{301}", content: "stale overwrite") }
        let contents = try await workspace.read(path: "snapshot.txt")
        XCTAssertEqual(contents, "updated")
    }

    func testConcurrentCompareAndWritesOnlyAcceptOneSnapshot() async throws {
        let workspace = try WorkspaceService(root: temporaryRoot())
        _ = try await workspace.write(path: "shared.txt", content: "initial")
        let first = Task { () -> Bool in
            do { _ = try await workspace.compareAndWrite(path: "shared.txt", expected: "initial", content: "first"); return true }
            catch { return false }
        }
        let second = Task { () -> Bool in
            do { _ = try await workspace.compareAndWrite(path: "shared.txt", expected: "initial", content: "second"); return true }
            catch { return false }
        }
        let outcomes = [await first.value, await second.value]
        XCTAssertEqual(outcomes.filter { $0 }.count, 1)
        let contents = try await workspace.read(path: "shared.txt")
        XCTAssertTrue(["first", "second"].contains(contents))
    }

    func testCommandToolsDiscoverAndPageTemplatesWithoutExecutingCode() async throws {
        let workspace = try WorkspaceService(root: temporaryRoot())
        _ = try await workspace.write(path: ".harness/commands/review.md", content: "---\ndescription: Inspect a diff\nargument-hint: <file>\n---\nRead $ARGUMENTS and `do not run this`." )
        _ = try await workspace.write(path: ".opencode/commands/review.md", content: "Lower priority")
        let executor = ExtendedToolExecutor(workspace: workspace)
        let catalog = try decode(await executor.execute(name: "list_commands", arguments: [:]))
        guard case .array(let commands)? = catalog["commands"] else { return XCTFail("Missing commands") }
        XCTAssertEqual(commands.count, 1)
        XCTAssertEqual(commands.first?.objectValue?["description"], .string("Inspect a diff"))
        XCTAssertEqual(commands.first?.objectValue?["path"], .string(".harness/commands/review.md"))
        let first = try decode(await executor.execute(name: "read_command", arguments: ["name": .string("review"), "limit": .number(5)]))
        XCTAssertEqual(first["template"], .string("Read "))
        XCTAssertEqual(first["next_offset"], .number(5))
        XCTAssertEqual(first["untrusted"], .bool(true))
        let remainder = try decode(await executor.execute(name: "read_command", arguments: ["name": .string("review"), "offset": .number(5)]))
        XCTAssertEqual(remainder["template"], .string("$ARGUMENTS and `do not run this`."))
        XCTAssertEqual(remainder["truncated"], .bool(false))
        await reject { _ = try await executor.execute(name: "read_command", arguments: ["name": .string("../review")]) }
        await reject { _ = try await executor.execute(name: "read_command", arguments: ["name": .string("review"), "offset": .number(1000)]) }
    }

    func testSkillCatalogCapsAndWindowsMetadata() async throws {
        let workspace = try WorkspaceService(root: temporaryRoot())
        _ = try await workspace.write(path: ".harness/skills/a-windows.md", content: "---\r\nname: Windows Skill\r\ndescription: |\r\n  First line\r\n  Second line\r\n---\r\nBody")
        for index in 0..<105 {
            _ = try await workspace.write(path: ".harness/skills/skill-\(index).md", content: "Skill \(index)")
        }
        let executor = ExtendedToolExecutor(workspace: workspace)
        let listing = try decode(await executor.execute(name: "list_skills", arguments: [:]))
        guard case .array(let skills)? = listing["skills"] else { return XCTFail("Missing skills") }
        XCTAssertEqual(skills.count, 106)
        XCTAssertEqual(listing["truncated"], .bool(true))
        let windows = try XCTUnwrap(skills.first { $0.objectValue?["name"] == .string("a-windows") }?.objectValue)
        XCTAssertEqual(windows["display_name"], .string("Windows Skill"))
        XCTAssertEqual(windows["description"], .string("First line Second line"))
    }

    func testDefinitionInventoryAndMutatingTools() {
        XCTAssertEqual(Set(ExtendedToolExecutor.definitions.map(\.name)), Set(["edit_file", "glob", "grep", "list_skills", "skill", "skill_resource", "list_commands", "read_command", "todo_write", "todo_read", "web_fetch"]))
        XCTAssertEqual(ExtendedToolExecutor.mutatingToolNames, Set(["edit_file", "todo_write"]))
        for definition in ExtendedToolExecutor.definitions {
            XCTAssertEqual(definition.parameters["additionalProperties"], .bool(false))
        }
    }
}

private actor ExtendedChangeRecorder {
    var changes: [FileChange] = []
    func append(_ change: FileChange) { changes.append(change) }
}
