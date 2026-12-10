import Foundation
import XCTest
@testable import HarnessCore

final class WorkspaceTests: XCTestCase {
    private func temporaryRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("harness-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func expectFailure(_ action: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do { try await action(); XCTFail("Expected rejection", file: file, line: line) }
        catch { }
    }

    func testWritesTrackBeforeAndListingsRemainRepeatable() async throws {
        let workspace = try WorkspaceService(root: temporaryRoot())
        let first = try await workspace.write(path: "notes/file.txt", content: "hello 🌍")
        XCTAssertNil(first.before)
        XCTAssertEqual(first.path, "notes/file.txt")
        let next = try await workspace.write(path: "./notes/file.txt", content: "updated")
        XCTAssertEqual(next.before, "hello 🌍")
        XCTAssertEqual(next.after, "updated")
        let text = try await workspace.read(path: next.path)
        XCTAssertEqual(text, "updated")
        let listing = try await workspace.list()
        let repeated = try await workspace.list()
        XCTAssertEqual(listing, repeated)
        XCTAssertEqual(listing, [WorkspaceEntry(path: "notes", isDirectory: true)])
        let children = try await workspace.list(path: "notes")
        XCTAssertEqual(children, [WorkspaceEntry(path: "notes/file.txt", isDirectory: false)])
        let url = try await workspace.exportURL(path: next.path)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "updated")
    }

    func testTraversalAndAbsolutePathsAreRejected() async throws {
        let workspace = try WorkspaceService(root: temporaryRoot())
        for path in ["../escape.txt", "folder/../../escape.txt", "/tmp/escape.txt", "folder\\escape.txt", "bad\0name"] {
            await expectFailure { _ = try await workspace.write(path: path, content: "bad") }
            await expectFailure { _ = try await workspace.read(path: path) }
            await expectFailure { _ = try await workspace.list(path: path) }
            await expectFailure { _ = try await workspace.exportURL(path: path) }
        }
        await expectFailure { _ = try await workspace.write(path: ".", content: "bad") }
    }

    func testSymlinkDirectoriesAndFilesCannotEscape() async throws {
        let root = try temporaryRoot()
        let outside = try temporaryRoot()
        let secret = outside.appendingPathComponent("secret.txt")
        try "untouched".write(to: secret, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("linked"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("file-link"), withDestinationURL: secret)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("dangling"), withDestinationURL: outside.appendingPathComponent("missing"))
        let workspace = try WorkspaceService(root: root)
        for path in ["linked/secret.txt", "file-link", "dangling/new.txt"] {
            await expectFailure { _ = try await workspace.read(path: path) }
            await expectFailure { _ = try await workspace.write(path: path, content: "bad") }
            await expectFailure { _ = try await workspace.exportURL(path: path) }
        }
        await expectFailure { _ = try await workspace.list(path: "linked") }
        let entries = try await workspace.list()
        XCTAssertTrue(entries.isEmpty)
        XCTAssertEqual(try String(contentsOf: secret, encoding: .utf8), "untouched")
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside.appendingPathComponent("missing").path))
    }

    func testImportPreservesExistingFileAndRejectsBinary() async throws {
        let root = try temporaryRoot()
        let sourceRoot = try temporaryRoot()
        let source = sourceRoot.appendingPathComponent("note.txt")
        try "imported".write(to: source, atomically: true, encoding: .utf8)
        let workspace = try WorkspaceService(root: root)
        _ = try await workspace.write(path: "note.txt", content: "original")
        let imported = try await workspace.importFile(from: source)
        XCTAssertEqual(imported, "note-2.txt")
        let original = try await workspace.read(path: "note.txt")
        let copy = try await workspace.read(path: imported)
        XCTAssertEqual(original, "original")
        XCTAssertEqual(copy, "imported")
        let binary = sourceRoot.appendingPathComponent("binary.dat")
        try Data([0xFF, 0xFE]).write(to: binary)
        await expectFailure { _ = try await workspace.importFile(from: binary) }
    }

    func testRunnerFeedsToolResultsBackAndStreamsChanges() async throws {
        let workspace = try WorkspaceService(root: temporaryRoot())
        let recorder = RuntimeRecorder()
        let script = RuntimeScript(responses: [
            ModelResponse(text: "Creating a file", toolCalls: [ToolCall(id: "write", name: "write_file", arguments: "{\"path\":\"answer.txt\",\"content\":\"42\"}")]),
            ModelResponse(text: "Reading it", toolCalls: [ToolCall(id: "read", name: "read_file", arguments: "{\"path\":\"answer.txt\"}")]),
            ModelResponse(text: "Done")
        ])
        let runner = AgentRunner(completion: { _, _, messages, tools in
            XCTAssertEqual(Set(tools.map(\.name)), Set(["list_files", "read_file", "write_file", "search_files"]))
            return await script.next(messages)
        })
        try await runner.run(provider: provider, apiKey: "", messages: [ChatMessage(role: .user, content: "Create an answer")], workspace: workspace, mode: .agent, approve: { _ in await recorder.approve(false) }, onEvent: { await recorder.event($0) }, onMessage: { await recorder.message($0) }, onChange: { await recorder.change($0) })
        let snapshot = await recorder.snapshot()
        XCTAssertEqual(snapshot.approvals, 0)
        XCTAssertEqual(snapshot.changes.count, 1)
        XCTAssertEqual(snapshot.messages.map(\.role), [.assistant, .tool, .assistant, .tool, .assistant])
        XCTAssertEqual(snapshot.messages[1].toolCallID, "write")
        XCTAssertEqual(snapshot.messages[3].toolCallID, "read")
        XCTAssertTrue(snapshot.events.contains { $0.title == "Finished" })
        let histories = await script.histories
        XCTAssertTrue(histories[1].contains { $0.role == .tool && $0.toolCallID == "write" })
        XCTAssertTrue(histories[2].contains { $0.role == .tool && $0.content.contains("42") })
    }

    func testRunnerKeepsResponsesItemsInHistoryAndPersistenceCallback() async throws {
        let workspace = try WorkspaceService(root: temporaryRoot())
        let recorder = RuntimeRecorder()
        let output: [JSONValue] = [
            .object(["type": .string("reasoning"), "encrypted_content": .string("opaque")]),
            .object(["type": .string("function_call"), "call_id": .string("list"), "name": .string("list_files"), "arguments": .string("{}")])
        ]
        var response = ModelResponse(text: "", toolCalls: [ToolCall(id: "list", name: "list_files", arguments: "{}")])
        response.responsesOutput = output
        let script = RuntimeScript(responses: [response, ModelResponse(text: "Done")])
        try await AgentRunner(completion: { _, _, messages, _ in await script.next(messages) }).run(provider: provider, apiKey: "", messages: [], workspace: workspace, mode: .agent, approve: { _ in false }, onEvent: { _ in }, onMessage: { await recorder.message($0) }, onChange: { _ in })
        let histories = await script.histories
        XCTAssertEqual(histories[1].first(where: { $0.role == .assistant })?.responsesOutput, output)
        let snapshot = await recorder.snapshot()
        XCTAssertEqual(snapshot.messages.first?.responsesOutput, output)
    }

    func testAskDenialDoesNotWriteAndReportsToolResult() async throws {
        let workspace = try WorkspaceService(root: temporaryRoot())
        let recorder = RuntimeRecorder()
        let script = RuntimeScript(responses: [
            ModelResponse(text: "", toolCalls: [ToolCall(id: "denied", name: "write_file", arguments: "{\"path\":\"blocked.txt\",\"content\":\"blocked\"}")]),
            ModelResponse(text: "The write was declined.")
        ])
        let runner = AgentRunner(completion: { _, _, messages, _ in await script.next(messages) })
        try await runner.run(provider: provider, apiKey: "", messages: [], workspace: workspace, mode: .ask, approve: { _ in await recorder.approve(false) }, onEvent: { await recorder.event($0) }, onMessage: { await recorder.message($0) }, onChange: { await recorder.change($0) })
        let snapshot = await recorder.snapshot()
        XCTAssertEqual(snapshot.approvals, 1)
        XCTAssertTrue(snapshot.changes.isEmpty)
        XCTAssertTrue(snapshot.messages.contains { $0.role == .tool && $0.content.contains("denied") })
        await expectFailure { _ = try await workspace.read(path: "blocked.txt") }
    }

    func testAskApprovalAllowsWrite() async throws {
        let workspace = try WorkspaceService(root: temporaryRoot())
        let recorder = RuntimeRecorder()
        let script = RuntimeScript(responses: [
            ModelResponse(text: "", toolCalls: [ToolCall(id: "approved", name: "write_file", arguments: "{\"path\":\"ok.txt\",\"content\":\"ok\"}")]), ModelResponse(text: "Done")
        ])
        try await AgentRunner(completion: { _, _, messages, _ in await script.next(messages) }).run(provider: provider, apiKey: "", messages: [], workspace: workspace, mode: .ask, approve: { _ in await recorder.approve(true) }, onEvent: { _ in }, onMessage: { _ in }, onChange: { await recorder.change($0) })
        let text = try await workspace.read(path: "ok.txt")
        XCTAssertEqual(text, "ok")
        let snapshot = await recorder.snapshot()
        XCTAssertEqual(snapshot.approvals, 1)
        XCTAssertEqual(snapshot.changes.count, 1)
    }

    func testSearchAndInvalidToolsReturnStructuredResults() async throws {
        let workspace = try WorkspaceService(root: temporaryRoot())
        _ = try await workspace.write(path: "nested/note.txt", content: "first\nNeedle here\nlast")
        let recorder = RuntimeRecorder()
        let script = RuntimeScript(responses: [ModelResponse(text: "", toolCalls: [
            ToolCall(id: "search", name: "search_files", arguments: "{\"query\":\"needle\"}"),
            ToolCall(id: "unknown", name: "shell", arguments: "{}"),
            ToolCall(id: "invalid", name: "read_file", arguments: "{\"path\":false}")
        ]), ModelResponse(text: "Done")])
        try await AgentRunner(completion: { _, _, messages, _ in await script.next(messages) }).run(provider: provider, apiKey: "", messages: [], workspace: workspace, mode: .ask, approve: { _ in XCTFail("Read-only tools must not request write approval"); return false }, onEvent: { _ in }, onMessage: { await recorder.message($0) }, onChange: { _ in })
        let snapshot = await recorder.snapshot()
        let results = snapshot.messages.filter { $0.role == .tool }
        XCTAssertEqual(results.count, 3)
        let search = try JSONDecoder().decode([String: JSONValue].self, from: Data(results[0].content.utf8))
        guard let value = search["matches"], case .array(let matches) = value else { return XCTFail("Missing matches") }
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches[0].objectValue?["path"], .string("nested/note.txt"))
        XCTAssertEqual(matches[0].objectValue?["line"], .number(2))
        XCTAssertTrue(results[1].content.contains("error"))
        XCTAssertTrue(results[2].content.contains("error"))
    }

    func testRunnerStopsAtStepLimitAndHonorsCancellation() async throws {
        let workspace = try WorkspaceService(root: temporaryRoot())
        let recorder = RuntimeRecorder()
        let runner = AgentRunner(completion: { _, _, _, _ in
            ModelResponse(text: "", toolCalls: [ToolCall(id: UUID().uuidString, name: "list_files", arguments: "{}")])
        })
        do {
            try await runner.run(provider: provider, apiKey: "", messages: [], workspace: workspace, mode: .agent, maxSteps: 2, approve: { _ in false }, onEvent: { await recorder.event($0) }, onMessage: { _ in }, onChange: { _ in })
            XCTFail("Expected a step limit error")
        } catch AgentRunner.RunnerError.stepLimitReached(let limit) { XCTAssertEqual(limit, 2) }
        let snapshot = await recorder.snapshot()
        XCTAssertEqual(snapshot.events.filter { $0.title == "Thinking" }.count, 2)
        let config = provider
        let task = Task {
            try await runner.run(provider: config, apiKey: "", messages: [], workspace: workspace, mode: .agent, approve: { _ in false }, onEvent: { _ in }, onMessage: { _ in }, onChange: { _ in })
        }
        task.cancel()
        do { try await task.value; XCTFail("Expected cancellation") }
        catch is CancellationError { }
    }

    func testReadToolPaginatesUnicodeContent() async throws {
        let workspace = try WorkspaceService(root: temporaryRoot())
        _ = try await workspace.write(path: "unicode.txt", content: "abc🌍def")
        let recorder = RuntimeRecorder()
        let script = RuntimeScript(responses: [ModelResponse(text: "", toolCalls: [
            ToolCall(id: "first", name: "read_file", arguments: "{\"path\":\"unicode.txt\",\"limit\":4}"),
            ToolCall(id: "second", name: "read_file", arguments: "{\"path\":\"unicode.txt\",\"offset\":4,\"limit\":4}")
        ]), ModelResponse(text: "Done")])
        try await AgentRunner(completion: { _, _, messages, _ in await script.next(messages) }).run(provider: provider, apiKey: "", messages: [], workspace: workspace, mode: .ask, approve: { _ in false }, onEvent: { _ in }, onMessage: { await recorder.message($0) }, onChange: { _ in })
        let snapshot = await recorder.snapshot()
        let results = try snapshot.messages.filter { $0.role == .tool }.map {
            try JSONDecoder().decode([String: JSONValue].self, from: Data($0.content.utf8))
        }
        XCTAssertEqual(results[0]["content"], .string("abc🌍"))
        XCTAssertEqual(results[0]["next_offset"], .number(4))
        XCTAssertEqual(results[0]["truncated"], .bool(true))
        XCTAssertEqual(results[1]["content"], .string("def"))
        XCTAssertEqual(results[1]["next_offset"], .null)
        XCTAssertEqual(results[1]["truncated"], .bool(false))
    }

    func testCancellationClosesPendingToolCallsWithoutWriting() async throws {
        let workspace = try WorkspaceService(root: temporaryRoot())
        let recorder = RuntimeRecorder()
        let config = provider
        let runner = AgentRunner(completion: { _, _, _, _ in
            ModelResponse(text: "", toolCalls: [
                ToolCall(id: "one", name: "write_file", arguments: "{\"path\":\"one.txt\",\"content\":\"one\"}"),
                ToolCall(id: "two", name: "list_files", arguments: "{}")
            ])
        })
        let task = Task {
            try await runner.run(provider: config, apiKey: "", messages: [], workspace: workspace, mode: .agent, approve: { _ in false }, onEvent: { _ in }, onMessage: { message in
                await recorder.message(message)
                if message.role == .assistant { withUnsafeCurrentTask { $0?.cancel() } }
            }, onChange: { await recorder.change($0) })
        }
        do { try await task.value; XCTFail("Expected cancellation") }
        catch is CancellationError { }
        let snapshot = await recorder.snapshot()
        XCTAssertEqual(snapshot.messages.filter { $0.role == .tool }.compactMap(\.toolCallID), ["one", "two"])
        XCTAssertTrue(snapshot.changes.isEmpty)
        let entries = try await workspace.list()
        XCTAssertTrue(entries.isEmpty)
    }

    private var provider: ProviderConfig {
        ProviderConfig(name: "Test", kind: .openAIChat, baseURL: "https://example.invalid", model: "test", requiresAPIKey: false)
    }
}

private actor RuntimeScript {
    var responses: [ModelResponse]
    var histories: [[ChatMessage]] = []
    init(responses: [ModelResponse]) { self.responses = responses }
    func next(_ messages: [ChatMessage]) -> ModelResponse {
        histories.append(messages)
        return responses.isEmpty ? ModelResponse(text: "Done") : responses.removeFirst()
    }
}

private actor RuntimeRecorder {
    struct Snapshot: Sendable {
        var events: [AgentEvent]
        var messages: [ChatMessage]
        var changes: [FileChange]
        var approvals: Int
    }
    private var events: [AgentEvent] = []
    private var messages: [ChatMessage] = []
    private var changes: [FileChange] = []
    private var approvals = 0
    func event(_ value: AgentEvent) { events.append(value) }
    func message(_ value: ChatMessage) { messages.append(value) }
    func change(_ value: FileChange) { changes.append(value) }
    func approve(_ value: Bool) -> Bool { approvals += 1; return value }
    func snapshot() -> Snapshot { Snapshot(events: events, messages: messages, changes: changes, approvals: approvals) }
}
