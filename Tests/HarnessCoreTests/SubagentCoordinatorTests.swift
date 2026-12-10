import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import HarnessCore

final class SubagentCoordinatorTests: XCTestCase {
    private func setup(
        holding: Bool = false, toolLoop: Bool = false, attemptWrite: Bool = false,
        requestedTool: String? = nil, maximumConcurrent: Int = 3, maximumRuns: Int = 9,
        onEvent: @escaping @Sendable (AgentEvent) async -> Void = { _ in },
        onUsage: @escaping @Sendable (TokenUsage) async -> Void = { _ in },
        onSnapshot: @escaping @Sendable (SubagentCoordinator.Snapshot) async -> Void = { _ in }
    ) throws -> (SubagentCoordinator, ChildFixture, WorkspaceService) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("subagent-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let workspace = try WorkspaceService(root: root)
        let host = "child-\(UUID().uuidString.lowercased()).invalid"
        let fixture = ChildFixture(holding: holding, toolLoop: toolLoop, attemptWrite: attemptWrite, requestedTool: requestedTool)
        ChildFixtures.shared.install(fixture, host: host)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ChildFixtureProtocol.self]
        let client = ProviderClient(session: URLSession(configuration: configuration))
        let provider = ProviderConfig(name: "Child fixture", kind: .openAIChat, baseURL: "https://\(host)/v1", model: "fixture", requiresAPIKey: false)
        let coordinator = SubagentCoordinator(provider: provider, apiKey: "", workspace: workspace, client: client, maximumConcurrent: maximumConcurrent, maximumRuns: maximumRuns, onEvent: onEvent, onUsage: onUsage, onSnapshot: onSnapshot)
        addTeardownBlock {
            // Keep the URLProtocol fixture alive until every launched request has unwound.
            // Separate sync/async teardown blocks can otherwise remove it first.
            await coordinator.cancelAll()
            await coordinator.finishAll()
            ChildFixtures.shared.remove(host: host)
            try? FileManager.default.removeItem(at: root)
        }
        return (coordinator, fixture, workspace)
    }

    private func object(_ json: String) throws -> [String: JSONValue] {
        try JSONDecoder().decode([String: JSONValue].self, from: Data(json.utf8))
    }

    private func start(_ coordinator: SubagentCoordinator, prompt: String = "Inspect the workspace", type: String = "general") async throws -> String {
        let result = try object(await coordinator.execute(name: "subagent", arguments: ["prompt": .string(prompt), "agent_type": .string(type)]))
        XCTAssertEqual(result["status"], .string("running"))
        return try XCTUnwrap(result["id"]?.stringValue)
    }

    private func wait(_ coordinator: SubagentCoordinator, _ id: String) async throws -> [String: JSONValue] {
        try object(await coordinator.execute(name: "wait_agent", arguments: ["id": .string(id)]))
    }

    func testCatalogHasBoundedWorkersAndExactArguments() throws {
        let definitions = SubagentCoordinator.definitions
        XCTAssertEqual(Set(definitions.map(\.name)), Set(["subagent", "list_agents", "wait_agent", "send_message", "cancel_agent"]))
        for definition in definitions {
            XCTAssertEqual(definition.parameters["additionalProperties"], .bool(false))
            XCTAssertEqual(definition.parameters["type"], .string("object"))
        }
        let launch = try XCTUnwrap(definitions.first { $0.name == "subagent" })
        let properties = try XCTUnwrap(launch.parameters["properties"]?.objectValue)
        XCTAssertEqual(properties["agent_type"]?.objectValue?["enum"], .array([.string("explore"), .string("review"), .string("general")]))
        XCTAssertTrue(launch.description.contains("3"))
        XCTAssertTrue(launch.description.contains("9"))
        XCTAssertTrue(launch.description.contains("8"))
    }

    func testRealChildUsesFreshReadOnlyHistoryAndReturnsResult() async throws {
        let (coordinator, fixture, _) = try setup()
        let id = try await start(coordinator, prompt: "Only this task", type: "explore")
        let result = try await wait(coordinator, id)
        XCTAssertEqual(result["status"], .string("completed"))
        XCTAssertEqual(result["result"], .string("Answer: Only this task"))
        let bodies = fixture.requests()
        XCTAssertEqual(bodies.count, 1)
        let messages = try XCTUnwrap(bodies.first?["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.filter { $0["role"] as? String == "user" }.compactMap { $0["content"] as? String }, ["Only this task"])
        XCTAssertTrue(messages.contains { ($0["content"] as? String ?? "").contains("strictly read-only") })
        let tools = try XCTUnwrap(bodies.first?["tools"] as? [[String: Any]])
        let names = tools.compactMap { ($0["function"] as? [String: Any])?["name"] as? String }
        XCTAssertEqual(Set(names), Set(["read_file", "list_files", "search_files", "glob", "grep", "list_skills", "skill", "skill_resource"]))
        let listing = try object(await coordinator.execute(name: "list_agents", arguments: [:]))
        XCTAssertEqual(listing["runs_used"], .number(1))
        XCTAssertEqual(listing["agents"], .array([.object(result)]))
        await coordinator.cancelAll()
    }

    func testChildForwardsUsageAndNamedEvents() async throws {
        let recorder = ChildCallbackRecorder()
        let (coordinator, _, _) = try setup(onEvent: { await recorder.event($0) }, onUsage: { await recorder.usage($0) })
        let id = try await start(coordinator)
        _ = try await wait(coordinator, id)
        let snapshot = await recorder.snapshot()
        XCTAssertEqual(snapshot.usageCount, 1)
        XCTAssertTrue(snapshot.events.contains { $0.title.hasPrefix("\(id):") })
    }

    func testUnadvertisedWriteCallCannotChangeWorkspace() async throws {
        let (coordinator, fixture, workspace) = try setup(attemptWrite: true)
        _ = try await workspace.write(path: "keep.txt", content: "original")
        let id = try await start(coordinator)
        let result = try await wait(coordinator, id)
        XCTAssertEqual(result["status"], .string("completed"))
        let content = try await workspace.read(path: "keep.txt")
        XCTAssertEqual(content, "original")
        let secondRequest = try XCTUnwrap(fixture.requests().last)
        let turns = try XCTUnwrap(secondRequest["messages"] as? [[String: Any]])
        XCTAssertTrue(turns.contains { $0["role"] as? String == "tool" && ($0["content"] as? String ?? "").contains("error") })
        await coordinator.cancelAll()
    }

    func testFollowupRetainsOnlyItsOwnHistoryAndDoesNotAddAgent() async throws {
        let (coordinator, fixture, _) = try setup()
        let id = try await start(coordinator, prompt: "First task", type: "review")
        _ = try await wait(coordinator, id)
        let otherID = try await start(coordinator, prompt: "Unrelated private task")
        _ = try await wait(coordinator, otherID)
        let sent = try object(await coordinator.execute(name: "send_message", arguments: ["id": .string(id), "message": .string("Follow up")]))
        XCTAssertEqual(sent["status"], .string("running"))
        XCTAssertEqual(sent["id"], .string(id))
        let result = try await wait(coordinator, id)
        XCTAssertEqual(result["result"], .string("Answer: Follow up"))
        let requests = fixture.requests()
        let turns = try XCTUnwrap(requests.last?["messages"] as? [[String: Any]])
        let users = turns.filter { $0["role"] as? String == "user" }.compactMap { $0["content"] as? String }
        XCTAssertEqual(users, ["First task", "Follow up"])
        XCTAssertTrue(turns.contains { $0["role"] as? String == "assistant" && $0["content"] as? String == "Answer: First task" })
        let listing = try object(await coordinator.execute(name: "list_agents", arguments: [:]))
        guard case .array(let agents) = listing["agents"] else { return XCTFail("Missing agent list") }
        XCTAssertEqual(agents.count, 2)
        XCTAssertEqual(listing["runs_used"], .number(3))
        await coordinator.cancelAll()
    }

    func testConcurrentLimitRejectsFourthAndRunningFollowup() async throws {
        let (coordinator, _, _) = try setup(holding: true)
        let first = try await start(coordinator)
        _ = try await start(coordinator)
        _ = try await start(coordinator)
        do {
            _ = try await start(coordinator)
            XCTFail("Expected concurrent limit")
        } catch SubagentCoordinator.CoordinatorError.concurrentLimit { }
        do {
            _ = try await coordinator.execute(name: "send_message", arguments: ["id": .string(first), "message": .string("More")])
            XCTFail("Running workers must not accept follow-ups")
        } catch SubagentCoordinator.CoordinatorError.notCompleted { }
        let listing = try object(await coordinator.execute(name: "list_agents", arguments: [:]))
        XCTAssertEqual(listing["runs_used"], .number(3))
        await coordinator.cancelAll()
        let stopped = try await wait(coordinator, first)
        XCTAssertEqual(stopped["status"], .string("cancelled"))
    }

    func testTotalLimitIncludesCompletedFollowups() async throws {
        let (coordinator, fixture, _) = try setup()
        let id = try await start(coordinator)
        _ = try await wait(coordinator, id)
        for index in 1...8 {
            _ = try await coordinator.execute(name: "send_message", arguments: ["id": .string(id), "message": .string("Follow-up \(index)")])
            _ = try await wait(coordinator, id)
        }
        do {
            _ = try await start(coordinator)
            XCTFail("Expected total run limit")
        } catch SubagentCoordinator.CoordinatorError.totalLimit { }
        do {
            _ = try await coordinator.execute(name: "send_message", arguments: ["id": .string(id), "message": .string("Tenth request")])
            XCTFail("Expected follow-up run limit")
        } catch SubagentCoordinator.CoordinatorError.totalLimit { }
        XCTAssertEqual(fixture.requests().count, 9)
        await coordinator.cancelAll()
    }

    func testEightStepLimitEndsWorkerAndRejectsFailedFollowup() async throws {
        let (coordinator, fixture, _) = try setup(toolLoop: true)
        let id = try await start(coordinator)
        let result = try await wait(coordinator, id)
        XCTAssertEqual(result["status"], .string("failed"))
        XCTAssertTrue(result["error"]?.stringValue?.contains("8") == true)
        XCTAssertEqual(fixture.requests().count, 8)
        do {
            _ = try await coordinator.execute(name: "send_message", arguments: ["id": .string(id), "message": .string("Continue")])
            XCTFail("Failed workers must not accept follow-ups")
        } catch SubagentCoordinator.CoordinatorError.notCompleted { }
        await coordinator.cancelAll()
    }

    func testCancellationClosesCoordinatorAndKeepsCompletedResults() async throws {
        let (coordinator, fixture, _) = try setup()
        let id = try await start(coordinator)
        _ = try await wait(coordinator, id)
        await coordinator.cancelAll()
        let result = try await wait(coordinator, id)
        XCTAssertEqual(result["status"], .string("completed"))
        do {
            _ = try await start(coordinator)
            XCTFail("Cancelled coordinator must not start new work")
        } catch SubagentCoordinator.CoordinatorError.cancelled { }
        XCTAssertEqual(fixture.requests().count, 1)
    }

    func testFinishAllJoinsEveryWorker() async throws {
        let (coordinator, fixture, _) = try setup()
        for _ in 0..<3 { _ = try await start(coordinator) }
        await coordinator.finishAll()
        let listing = try object(await coordinator.execute(name: "list_agents", arguments: [:]))
        guard case .array(let agents) = listing["agents"] else { return XCTFail("Missing agents") }
        XCTAssertEqual(agents.count, 3)
        XCTAssertTrue(agents.allSatisfy { $0.objectValue?["status"] == .string("completed") })
        XCTAssertEqual(fixture.requests().count, 3)
    }

    func testCancelledFinishAllCancelsAndJoinsHeldWorkers() async throws {
        let (coordinator, _, _) = try setup(holding: true)
        _ = try await start(coordinator)
        _ = try await start(coordinator)
        let finishing = Task { await coordinator.finishAll() }
        finishing.cancel()
        await finishing.value
        let listing = try object(await coordinator.execute(name: "list_agents", arguments: [:]))
        guard case .array(let agents) = listing["agents"] else { return XCTFail("Missing agents") }
        XCTAssertTrue(agents.allSatisfy { $0.objectValue?["status"] == .string("cancelled") })
    }

    func testSnapshotsRetainRealToolTranscriptAndUsageAcrossFollowups() async throws {
        let recorder = ChildSnapshotRecorder()
        let (coordinator, fixture, _) = try setup(requestedTool: "list_skills", onSnapshot: { await recorder.append($0) })
        let id = try await start(coordinator, prompt: "Discover available skills")
        _ = try await wait(coordinator, id)
        let firstHistory = try await coordinator.history(for: id)
        XCTAssertEqual(firstHistory.map(\.role), [.system, .user, .assistant, .tool, .assistant])
        let call = try XCTUnwrap(firstHistory[2].toolCalls.first)
        XCTAssertEqual(call.name, "list_skills")
        XCTAssertEqual(firstHistory[3].toolCallID, call.id)
        XCTAssertTrue(firstHistory[3].content.contains("skills"))
        XCTAssertFalse(firstHistory[3].content.contains("Unknown"))
        _ = try await coordinator.execute(name: "send_message", arguments: ["id": .string(id), "message": .string("Follow up")])
        await coordinator.finishAll()
        let snapshots = await coordinator.snapshots()
        let snapshot = try XCTUnwrap(snapshots.first)
        XCTAssertEqual(snapshot.status, .completed)
        XCTAssertEqual(snapshot.generation, 2)
        XCTAssertEqual(Array(snapshot.history.prefix(firstHistory.count)), firstHistory)
        XCTAssertEqual(snapshot.usage, TokenUsage(inputTokens: 9, outputTokens: 6))
        XCTAssertEqual(fixture.requests().count, 3)
        XCTAssertGreaterThanOrEqual(snapshot.updatedAt, snapshot.createdAt)
        let encoded = try JSONEncoder().encode(snapshot)
        XCTAssertEqual(try JSONDecoder().decode(SubagentCoordinator.Snapshot.self, from: encoded), snapshot)
        let published = await recorder.values()
        XCTAssertTrue(published.contains { $0.id == id && $0.status == .running })
        XCTAssertEqual(published.last, snapshot, "finishAll must flush the final snapshot callback")
    }

    func testChildCannotRecursivelyDispatchSubagents() async throws {
        let (coordinator, fixture, _) = try setup(requestedTool: "subagent")
        let id = try await start(coordinator)
        _ = try await wait(coordinator, id)
        let history = try await coordinator.history(for: id)
        let result = try XCTUnwrap(history.first { $0.role == .tool })
        XCTAssertTrue(result.content.contains("Unknown"))
        let snapshots = await coordinator.snapshots()
        XCTAssertEqual(snapshots.count, 1)
        XCTAssertEqual(fixture.requests().count, 2)
    }

    func testCancelOneChildPreservesOtherWorkerAndFreesSlotAfterJoin() async throws {
        let (coordinator, _, _) = try setup(holding: true, maximumConcurrent: 2)
        let first = try await start(coordinator)
        let second = try await start(coordinator)
        let cancelled = try await coordinator.cancel(id: first)
        XCTAssertEqual(cancelled.status, .cancelled)
        _ = try await wait(coordinator, first)
        let current = await coordinator.snapshots()
        XCTAssertEqual(current.first { $0.id == second }?.status, .running)
        let third = try await start(coordinator)
        XCTAssertNotEqual(first, third)
        let stopped = try object(await coordinator.execute(name: "cancel_agent", arguments: ["id": .string(second)]))
        XCTAssertEqual(stopped["status"], .string("cancelled"))
        await coordinator.cancelAll()
        await coordinator.finishAll()
        let final = await coordinator.snapshots()
        XCTAssertTrue(final.allSatisfy { $0.status == .cancelled })
    }

    func testCancellingCompletedChildIsIdempotentAndPreservesAnswer() async throws {
        let (coordinator, _, _) = try setup()
        let id = try await start(coordinator, prompt: "Done")
        _ = try await wait(coordinator, id)
        let original = try await coordinator.cancel(id: id)
        let again = try await coordinator.cancel(id: id)
        XCTAssertEqual(original, again)
        XCTAssertEqual(again.status, .completed)
        XCTAssertEqual(again.result, "Answer: Done")
        do {
            _ = try await coordinator.cancel(id: "missing")
            XCTFail("Unknown worker must be rejected")
        } catch SubagentCoordinator.CoordinatorError.unknownAgent { }
    }

    func testConcurrentLaunchesReserveSlotsAtomically() async throws {
        let (coordinator, _, _) = try setup(holding: true)
        let launched = await withTaskGroup(of: Bool.self, returning: [Bool].self) { group in
            for _ in 0..<12 {
                group.addTask {
                    do {
                        _ = try await coordinator.execute(name: "subagent", arguments: ["prompt": .string("Concurrent research")])
                        return true
                    } catch { return false }
                }
            }
            var accepted: [Bool] = []
            for await value in group { accepted.append(value) }
            return accepted
        }
        XCTAssertEqual(launched.filter { $0 }.count, 3)
        let snapshots = await coordinator.snapshots()
        XCTAssertEqual(snapshots.count, 3)
        XCTAssertEqual(Set(snapshots.map(\.id)).count, 3)
        XCTAssertTrue(snapshots.allSatisfy { $0.status == .running })
    }

    func testConfiguredLimitsAreReportedAndEnforced() async throws {
        let (coordinator, _, _) = try setup(holding: true, maximumConcurrent: 1, maximumRuns: 2)
        let first = try await start(coordinator)
        do {
            _ = try await start(coordinator)
            XCTFail("Expected configured concurrency limit")
        } catch SubagentCoordinator.CoordinatorError.concurrentLimit { }
        _ = try await coordinator.cancel(id: first)
        _ = try await wait(coordinator, first)
        _ = try await start(coordinator)
        let listing = try object(await coordinator.execute(name: "list_agents", arguments: [:]))
        XCTAssertEqual(listing["concurrent_limit"], .number(1))
        XCTAssertEqual(listing["run_limit"], .number(2))
        XCTAssertEqual(listing["runs_used"], .number(2))
        do {
            _ = try await start(coordinator)
            XCTFail("Expected configured total limit")
        } catch SubagentCoordinator.CoordinatorError.totalLimit { }
    }

    func testCancelledWaitPropagatesToChildrenAndPreservesHistories() async throws {
        let (coordinator, _, _) = try setup(holding: true)
        let id = try await start(coordinator, prompt: "Keep task history")
        let waiting = Task { try await coordinator.execute(name: "wait_agent", arguments: ["id": .string(id)]) }
        waiting.cancel()
        do {
            _ = try await waiting.value
            XCTFail("Waiting task must throw cancellation")
        } catch is CancellationError { }
        // A wait cancelled before entering execute cannot install its cancellation handler;
        // the parent's cancellation path always calls cancelAll as well.
        await coordinator.cancelAll()
        await coordinator.finishAll()
        let snapshots = await coordinator.snapshots()
        let snapshot = try XCTUnwrap(snapshots.first)
        XCTAssertEqual(snapshot.status, .cancelled)
        XCTAssertEqual(snapshot.history.first { $0.role == .user }?.content, "Keep task history")
    }

    func testInvalidArgumentsAndUnknownIDsNeverSendRequests() async throws {
        let (coordinator, fixture, _) = try setup()
        let invalid: [(String, [String: JSONValue])] = [
            ("subagent", [:]), ("subagent", ["prompt": .string(" \n")]),
            ("subagent", ["prompt": .string("Hi"), "agent_type": .string("writer")]),
            ("subagent", ["prompt": .string("Hi"), "agent_type": .bool(true)]),
            ("subagent", ["prompt": .string(String(repeating: "x", count: 32_001))]),
            ("subagent", ["prompt": .string("Hi"), "unknown": .bool(true)]),
            ("wait_agent", ["id": .string("missing")]),
            ("send_message", ["id": .string("missing"), "message": .string("Hi")]),
            ("list_agents", ["unknown": .string("bad")]), ("unknown_tool", [:])
        ]
        for (name, arguments) in invalid {
            do {
                _ = try await coordinator.execute(name: name, arguments: arguments)
                XCTFail("Expected rejection: \(name)")
            } catch { }
        }
        XCTAssertTrue(fixture.requests().isEmpty)
        await coordinator.cancelAll()
    }
}

private actor ChildSnapshotRecorder {
    private var snapshots: [SubagentCoordinator.Snapshot] = []
    func append(_ snapshot: SubagentCoordinator.Snapshot) { snapshots.append(snapshot) }
    func values() -> [SubagentCoordinator.Snapshot] { snapshots }
}

private actor ChildCallbackRecorder {
    private var events: [AgentEvent] = []
    private var usageCount = 0
    func event(_ event: AgentEvent) { events.append(event) }
    func usage(_ usage: TokenUsage) { usageCount += 1 }
    func snapshot() -> (events: [AgentEvent], usageCount: Int) { (events, usageCount) }
}

private final class ChildFixtures: @unchecked Sendable {
    static let shared = ChildFixtures()
    private let lock = NSLock()
    private var fixtures: [String: ChildFixture] = [:]
    func install(_ fixture: ChildFixture, host: String) {
        lock.lock(); defer { lock.unlock() }
        fixtures[host] = fixture
    }
    func remove(host: String) {
        lock.lock(); defer { lock.unlock() }
        fixtures.removeValue(forKey: host)
    }
    func fixture(host: String) -> ChildFixture? {
        lock.lock(); defer { lock.unlock() }
        return fixtures[host]
    }
}

private final class ChildFixture: @unchecked Sendable {
    let holding: Bool
    let toolLoop: Bool
    let attemptWrite: Bool
    let requestedTool: String?
    private let lock = NSLock()
    private var bodies: [[String: Any]] = []
    init(holding: Bool, toolLoop: Bool, attemptWrite: Bool, requestedTool: String?) {
        self.holding = holding; self.toolLoop = toolLoop; self.attemptWrite = attemptWrite
        self.requestedTool = requestedTool
    }
    func record(_ body: [String: Any]) -> Int {
        lock.lock(); defer { lock.unlock() }
        bodies.append(body)
        return bodies.count
    }
    func requests() -> [[String: Any]] {
        lock.lock(); defer { lock.unlock() }
        return bodies
    }
}

private final class ChildFixtureProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            let url = try XCTUnwrap(request.url)
            guard let fixture = ChildFixtures.shared.fixture(host: url.host ?? "") else {
                // URLSession may deliver a queued protocol callback after cancellation
                // and teardown have retired this fixture. It is a cancelled request.
                client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
                return
            }
            var data = request.httpBody ?? Data()
            if data.isEmpty, let stream = request.httpBodyStream {
                stream.open(); defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { break }
                    data.append(contentsOf: buffer.prefix(count))
                }
            }
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let sequence = fixture.record(body)
            if fixture.holding { return }
            let message: [String: Any]
            if fixture.attemptWrite && sequence == 1 {
                message = ["content": NSNull(), "tool_calls": [["id": "forbidden_write", "type": "function", "function": ["name": "write_file", "arguments": "{\"path\":\"keep.txt\",\"content\":\"modified\"}"]]]]
            } else if let tool = fixture.requestedTool, sequence == 1 {
                message = ["content": NSNull(), "tool_calls": [["id": "requested_read", "type": "function", "function": ["name": tool, "arguments": "{}"]]]]
            } else if fixture.toolLoop {
                message = ["content": NSNull(), "tool_calls": [["id": "call_\(sequence)", "type": "function", "function": ["name": "list_files", "arguments": "{}"]]]]
            } else {
                let turns = body["messages"] as? [[String: Any]] ?? []
                let prompt = turns.last(where: { $0["role"] as? String == "user" })?["content"] as? String ?? ""
                message = ["content": "Answer: \(prompt)"]
            }
            let responseData = try JSONSerialization.data(withJSONObject: ["choices": [["message": message]], "usage": ["prompt_tokens": 3, "completion_tokens": 2, "total_tokens": 5]])
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: responseData)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
