import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import HarnessCore

final class GitHubToolExecutorTests: XCTestCase {
    private let head = String(repeating: "a", count: 40)
    private let tree = String(repeating: "b", count: 40)
    private let newTree = String(repeating: "c", count: 40)
    private let commit = String(repeating: "d", count: 40)
    private var sessions: [URLSession] = []
    private var registrations: [String] = []
    private var roots: [URL] = []

    override func tearDown() {
        sessions.forEach { $0.invalidateAndCancel() }
        registrations.forEach { GitHubURLProtocol.unregister($0) }
        roots.forEach { try? FileManager.default.removeItem(at: $0) }
        sessions = []; registrations = []; roots = []
        super.tearDown()
    }

    private func workspace() throws -> (WorkspaceService, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("github-tools-\(UUID().uuidString)", isDirectory: true)
        roots.append(root)
        return (try WorkspaceService(root: root), root)
    }

    private func session(_ handler: @escaping (URLRequest) throws -> GitHubURLProtocol.Stub) -> URLSession {
        let id = GitHubURLProtocol.register(handler)
        registrations.append(id)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [GitHubURLProtocol.self]
        config.httpAdditionalHeaders = ["X-Harness-Test-ID": id, "Cookie": "ambient=secret", "Proxy-Authorization": "ambient-secret"]
        let session = URLSession(configuration: config)
        sessions.append(session)
        return session
    }

    private func payload(_ request: URLRequest) throws -> [String: Any] {
        var data = request.httpBody
        if data == nil, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var bytes = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count < 0 { throw stream.streamError ?? CocoaError(.fileReadUnknown) }
                if count == 0 { break }
                bytes.append(contentsOf: buffer.prefix(count))
            }
            data = bytes
        }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(data)) as? [String: Any])
    }

    private func arguments(paths: [String] = ["script.sh"]) -> [String: JSONValue] {
        ["owner": .string("octocat"), "repo": .string("repo"), "branch": .string("feature/update"),
         "expected_head_sha": .string(head), "message": .string("Update files"), "paths": .array(paths.map(JSONValue.string))]
    }

    private func ref(_ sha: String) -> GitHubURLProtocol.Stub {
        .init(json: "{\"ref\":\"refs/heads/feature/update\",\"object\":{\"sha\":\"\(sha)\",\"type\":\"commit\"}}")
    }

    func testDefinitionsMarkOnlyNetworkMutationsAndRequireExplicitCommitTarget() throws {
        let names = Set(GitHubToolExecutor.definitions.map(\.name))
        XCTAssertEqual(names, ["github_user", "github_repositories", "github_list_files", "github_read_file", "github_read_ref", "github_commit", "github_create_branch", "github_create_pull_request"])
        XCTAssertEqual(GitHubToolExecutor.mutatingToolNames, ["github_commit", "github_create_branch", "github_create_pull_request"])
        let definition = try XCTUnwrap(GitHubToolExecutor.definitions.first { $0.name == "github_commit" })
        guard case .array(let required)? = definition.parameters["required"] else { return XCTFail("Missing required fields") }
        XCTAssertEqual(Set(required.compactMap(\.stringValue)), ["owner", "repo", "branch", "expected_head_sha", "message", "paths"])
    }

    func testCommitUsesWorkspaceSnapshotPreservesModeAndUpdatesNonforceOnce() async throws {
        let (workspace, _) = try workspace()
        _ = try await workspace.write(path: "script.sh", content: "echo hello 👋\n")
        _ = try await workspace.write(path: "empty.txt", content: "")
        var calls: [String] = []
        let session = session { request in
            calls.append("\(request.httpMethod ?? "") \(request.url?.path ?? "")")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-pat")
            XCTAssertFalse(request.url?.absoluteString.contains("test-pat") ?? true)
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            XCTAssertNil(request.value(forHTTPHeaderField: "Proxy-Authorization"))
            switch calls.count {
            case 1:
                XCTAssertEqual(request.url?.path, "/repos/octocat/repo/git/ref/heads/feature/update")
                return self.ref(self.head)
            case 2: return .init(json: "{\"tree\":{\"sha\":\"\(self.tree)\"}}")
            case 3:
                XCTAssertEqual(request.url?.query, "recursive=1")
                return .init(json: #"{"truncated":false,"tree":[{"path":"script.sh","mode":"100755","type":"blob"}]}"#)
            case 4:
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertEqual(request.url?.path, "/repos/octocat/repo/git/trees")
                let body = try self.payload(request)
                XCTAssertEqual(body["base_tree"] as? String, self.tree)
                let entries = try XCTUnwrap(body["tree"] as? [[String: Any]])
                XCTAssertEqual(entries.count, 2)
                XCTAssertEqual(entries[0]["path"] as? String, "empty.txt")
                XCTAssertEqual(entries[0]["content"] as? String, "")
                XCTAssertEqual(entries[1]["mode"] as? String, "100755")
                XCTAssertEqual(entries[1]["content"] as? String, "echo hello 👋\n")
                return .init(json: "{\"sha\":\"\(self.newTree)\"}", status: 201)
            case 5:
                XCTAssertEqual(request.url?.path, "/repos/octocat/repo/git/commits")
                let body = try self.payload(request)
                XCTAssertEqual(body["message"] as? String, "Update files")
                XCTAssertEqual(body["parents"] as? [String], [self.head])
                XCTAssertEqual(body["tree"] as? String, self.newTree)
                return .init(json: "{\"sha\":\"\(self.commit)\"}", status: 201)
            case 6:
                XCTAssertEqual(request.httpMethod, "PATCH")
                XCTAssertEqual(request.url?.path, "/repos/octocat/repo/git/refs/heads/feature/update")
                let body = try self.payload(request)
                XCTAssertEqual(body["sha"] as? String, self.commit)
                XCTAssertEqual(body["force"] as? Bool, false)
                return self.ref(self.commit)
            default: XCTFail("Unexpected write or retry"); return .init(json: "{}", status: 500)
            }
        }
        let executor = GitHubToolExecutor(token: "test-pat", workspace: workspace, session: session)
        let output = try await executor.execute(name: "github_commit", arguments: arguments(paths: ["script.sh", "empty.txt"]))
        let result = try JSONDecoder().decode([String: String].self, from: Data(output.utf8))
        XCTAssertEqual(result["sha"], commit)
        XCTAssertEqual(result["url"], "https://github.com/octocat/repo/commit/\(commit)")
        XCTAssertEqual(calls.count, 6)
    }

    func testStaleHeadStopsBeforeEveryGitHubWrite() async throws {
        let (workspace, _) = try workspace()
        _ = try await workspace.write(path: "script.sh", content: "new")
        var calls = 0
        let session = session { request in
            calls += 1
            XCTAssertEqual(request.httpMethod, "GET")
            return self.ref(self.commit)
        }
        let executor = GitHubToolExecutor(token: "test-pat", workspace: workspace, session: session)
        do {
            _ = try await executor.execute(name: "github_commit", arguments: arguments())
            XCTFail("Expected stale head rejection")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Branch head changed"))
            XCTAssertTrue(error.localizedDescription.contains("no GitHub writes"))
        }
        XCTAssertEqual(calls, 1)
    }

    func testConcurrentAdvanceFailsNonforceWithoutRetryOrPullRequest() async throws {
        let (workspace, _) = try workspace()
        _ = try await workspace.write(path: "script.sh", content: "new")
        var calls = 0
        let session = session { request in
            calls += 1
            switch calls {
            case 1: return self.ref(self.head)
            case 2: return .init(json: "{\"tree\":{\"sha\":\"\(self.tree)\"}}")
            case 3: return .init(json: #"{"truncated":false,"tree":[]}"#)
            case 4: return .init(json: "{\"sha\":\"\(self.newTree)\"}", status: 201)
            case 5: return .init(json: "{\"sha\":\"\(self.commit)\"}", status: 201)
            default:
                XCTAssertEqual(calls, 6)
                XCTAssertEqual(request.httpMethod, "PATCH")
                XCTAssertEqual(try self.payload(request)["force"] as? Bool, false)
                return .init(json: #"{"message":"Update is not a fast forward"}"#, status: 422)
            }
        }
        let executor = GitHubToolExecutor(token: "test-pat", workspace: workspace, session: session)
        do {
            _ = try await executor.execute(name: "github_commit", arguments: arguments())
            XCTFail("Expected race rejection")
        } catch { XCTAssertTrue(error.localizedDescription.contains("fast forward")) }
        XCTAssertEqual(calls, 6)
    }

    func testWorkspaceFileAndDirectorySymlinksAreRejectedBeforeNetwork() async throws {
        let (workspace, root) = try workspace()
        _ = try await workspace.write(path: "real/script.sh", content: "secret")
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: root.appendingPathComponent("real"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("script.sh"), withDestinationURL: root.appendingPathComponent("real/script.sh"))
        var calls = 0
        let executor = GitHubToolExecutor(token: "test-pat", workspace: workspace, session: session { _ in
            calls += 1
            return .init(json: "{}")
        })
        for path in ["script.sh", "link/script.sh", "../script.sh"] {
            do {
                _ = try await executor.execute(name: "github_commit", arguments: arguments(paths: [path]))
                XCTFail("Expected no-follow rejection for \(path)")
            } catch { }
        }
        XCTAssertEqual(calls, 0)
    }

    func testRemoteSymlinkSubmoduleAndTruncatedTreeFailBeforeWrites() async throws {
        for (path, treeJSON) in [
            ("script.sh", #"{"truncated":false,"tree":[{"path":"script.sh","mode":"120000","type":"blob"}]}"#),
            ("dir/script.sh", #"{"truncated":false,"tree":[{"path":"dir","mode":"120000","type":"blob"}]}"#),
            ("script.sh", #"{"truncated":false,"tree":[{"path":"script.sh","mode":"160000","type":"commit"}]}"#),
            ("script.sh", #"{"truncated":true,"tree":[]}"#)
        ] {
            let (workspace, _) = try workspace()
            _ = try await workspace.write(path: path, content: "new")
            var calls = 0
            let session = session { request in
                calls += 1
                XCTAssertEqual(request.httpMethod, "GET")
                switch calls {
                case 1: return self.ref(self.head)
                case 2: return .init(json: "{\"tree\":{\"sha\":\"\(self.tree)\"}}")
                default: return .init(json: treeJSON)
                }
            }
            let executor = GitHubToolExecutor(token: "test-pat", workspace: workspace, session: session)
            do {
                _ = try await executor.execute(name: "github_commit", arguments: arguments(paths: [path]))
                XCTFail("Expected unsafe remote tree rejection")
            } catch { }
            XCTAssertEqual(calls, 3)
        }
    }

    func testAuthenticationErrorsAndTransportErrorsNeverReflectToken() async throws {
        let (workspace, _) = try workspace()
        for transportFailure in [false, true] {
            let session = session { request in
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-pat")
                XCTAssertNil(request.httpBody)
                XCTAssertFalse(request.url?.absoluteString.contains("test-pat") ?? true)
                if transportFailure { throw NSError(domain: "Mock", code: 1, userInfo: [NSLocalizedDescriptionKey: "Transport rejected test-pat"]) }
                return .init(json: #"{"message":"Bad credentials test-pat"}"#, status: 401, headers: ["X-GitHub-Request-Id": "test-pat"])
            }
            let executor = GitHubToolExecutor(token: "test-pat", workspace: workspace, session: session)
            do {
                _ = try await executor.execute(name: "github_user", arguments: [:])
                XCTFail("Expected authentication/transport failure")
            } catch {
                XCTAssertFalse(error.localizedDescription.contains("test-pat"))
                XCTAssertTrue(error.localizedDescription.contains("[redacted]"))
            }
        }
    }

    func testEveryRedirectStatusIncluding307And308RejectsMutationWithoutForwarding() async throws {
        let (workspace, _) = try workspace()
        for status in [301, 302, 303, 307, 308] {
            var calls = 0
            let session = session { request in
                calls += 1
                XCTAssertEqual(request.url?.host, "api.github.com")
                XCTAssertEqual(request.httpMethod, "POST")
                return .init(json: "{}", status: status, headers: ["Location": "https://attacker.invalid/steal"])
            }
            let executor = GitHubToolExecutor(token: "test-pat", workspace: workspace, session: session)
            do {
                _ = try await executor.execute(name: "github_create_branch", arguments: ["owner": .string("octocat"), "repo": .string("repo"), "branch": .string("feature/update"), "sha": .string(head)])
                XCTFail("Expected redirect rejection")
            } catch { XCTAssertTrue(error.localizedDescription.contains("redirect")) }
            XCTAssertEqual(calls, 1)
        }
    }

    #if !canImport(FoundationNetworking)
    // FoundationNetworking's URLProtocol redirect callback traps on Linux. Exercise the
    // real URLSession redirection delegate on Apple platforms; raw 3xx coverage is portable above.
    func testRedirectDelegateRejects307And308BeforeForwardingPATAndBody() async throws {
        let (workspace, _) = try workspace()
        for status in [307, 308] {
            var calls = 0
            let session = session { request in
                calls += 1
                XCTAssertEqual(request.url?.host, "api.github.com")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-pat")
                XCTAssertNotNil(try self.payload(request)["sha"])
                let destination = try XCTUnwrap(URL(string: "https://attacker.invalid/steal"))
                return .init(json: "{}", status: status, headers: ["Location": destination.absoluteString], redirect: destination)
            }
            let executor = GitHubToolExecutor(token: "test-pat", workspace: workspace, session: session)
            do {
                _ = try await executor.execute(name: "github_create_branch", arguments: ["owner": .string("octocat"), "repo": .string("repo"), "branch": .string("feature/update"), "sha": .string(head)])
                XCTFail("Expected redirect delegate rejection")
            } catch { XCTAssertTrue(error.localizedDescription.contains("redirect")) }
            XCTAssertEqual(calls, 1)
        }
    }
    #endif

    func testFileReadIsPagedAndRedactsReflectedToken() async throws {
        let (workspace, _) = try workspace()
        let text = "test-pat" + String(repeating: "👋", count: 20_000)
        let session = session { request in
            XCTAssertEqual(URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false)?.queryItems, [URLQueryItem(name: "ref", value: self.head)])
            let response = ["path": "file", "name": "file", "type": "file", "encoding": "base64", "content": Data(text.utf8).base64EncodedString()]
            return .init(data: try JSONSerialization.data(withJSONObject: response))
        }
        let executor = GitHubToolExecutor(token: "test-pat", workspace: workspace, session: session)
        let output = try await executor.execute(name: "github_read_file", arguments: ["owner": .string("octocat"), "repo": .string("repo"), "path": .string("file"), "ref": .string(head), "limit": .number(100)])
        let result = try JSONDecoder().decode([String: JSONValue].self, from: Data(output.utf8))
        XCTAssertFalse(output.contains("test-pat"))
        XCTAssertEqual(result["truncated"], .bool(true))
        XCTAssertEqual(result["next_offset"], .number(100))
        XCTAssertTrue(result["content"]?.stringValue?.hasPrefix("[redacted]") == true)
        XCTAssertLessThan(output.utf8.count, 2000)
    }

    func testRefBranchAndPullToolsUseExplicitTargetsAndReturnJSON() async throws {
        let (workspace, _) = try workspace()
        var calls = 0
        let session = session { request in
            calls += 1
            switch calls {
            case 1:
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertEqual(request.url?.path, "/repos/octocat/repo/git/ref/heads/feature/update")
                return self.ref(self.head)
            case 2:
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertEqual(request.url?.path, "/repos/octocat/repo/git/refs")
                let body = try self.payload(request)
                XCTAssertEqual(body["ref"] as? String, "refs/heads/feature/update")
                XCTAssertEqual(body["sha"] as? String, self.head)
                return self.ref(self.head)
            case 3:
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertEqual(request.url?.path, "/repos/octocat/repo/pulls")
                let body = try self.payload(request)
                XCTAssertEqual(body["base"] as? String, "main")
                XCTAssertEqual(body["head"] as? String, "feature/update")
                XCTAssertEqual(body["body"] as? String, "")
                return .init(json: #"{"html_url":"https://github.com/octocat/repo/pull/42"}"#, status: 201)
            default: XCTFail("Unexpected request"); return .init(json: "{}", status: 500)
            }
        }
        let executor = GitHubToolExecutor(token: "test-pat", workspace: workspace, session: session)
        let target: [String: JSONValue] = ["owner": .string("octocat"), "repo": .string("repo"), "branch": .string("feature/update")]
        let read = try await executor.execute(name: "github_read_ref", arguments: target)
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: Data(read.utf8))["sha"], head)
        var create = target; create["sha"] = .string(head)
        let created = try await executor.execute(name: "github_create_branch", arguments: create)
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: Data(created.utf8))["ref"], "refs/heads/feature/update")
        let pull = try await executor.execute(name: "github_create_pull_request", arguments: ["owner": .string("octocat"), "repo": .string("repo"), "base": .string("main"), "head": .string("feature/update"), "title": .string("Changes")])
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: Data(pull.utf8))["url"], "https://github.com/octocat/repo/pull/42")
        XCTAssertEqual(calls, 3)
    }

    func testRepositoryAndDirectoryToolsReturnBoundedPages() async throws {
        let (workspace, _) = try workspace()
        var calls = 0
        let session = session { request in
            calls += 1
            if calls == 1 {
                let query = URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false)?.queryItems
                XCTAssertTrue(query?.contains(URLQueryItem(name: "page", value: "2")) == true)
                XCTAssertTrue(query?.contains(URLQueryItem(name: "per_page", value: "1")) == true)
                return .init(json: #"[{"id":1,"name":"repo","full_name":"octocat/repo","owner":{"login":"octocat"},"default_branch":"main","private":true}]"#,
                             headers: ["Link": "<https://attacker.invalid/user/repos>; rel=\"next\""])
            }
            XCTAssertEqual(request.url?.path, "/repos/octocat/repo/contents")
            return .init(json: #"[{"path":"first","name":"first","type":"file"},{"path":"second","name":"second","type":"dir"}]"#)
        }
        let executor = GitHubToolExecutor(token: "test-pat", workspace: workspace, session: session)
        let repositories = try await executor.execute(name: "github_repositories", arguments: ["page": .number(2), "per_page": .number(1)])
        let repos = try JSONDecoder().decode([String: JSONValue].self, from: Data(repositories.utf8))
        XCTAssertEqual(repos["may_have_more"], .bool(true))
        XCTAssertEqual(calls, 1) // A page tool never follows a server-provided Link.
        let files = try await executor.execute(name: "github_list_files", arguments: ["owner": .string("octocat"), "repo": .string("repo"), "ref": .string(head), "limit": .number(1)])
        let result = try JSONDecoder().decode([String: JSONValue].self, from: Data(files.utf8))
        XCTAssertEqual(result["truncated"], .bool(true))
        XCTAssertEqual(result["next_offset"], .number(1))
        guard case .array(let entries)? = result["entries"] else { return XCTFail("Expected directory entries") }
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(calls, 2)
    }

    func testOversizedHTTPResponseIsRejectedFromHeaders() async throws {
        let (workspace, _) = try workspace()
        var calls = 0
        let executor = GitHubToolExecutor(token: "test-pat", workspace: workspace, session: session { _ in
            calls += 1
            return .init(json: #"{"id":7,"login":"octocat","name":null}"#, headers: ["Content-Length": "16777217"])
        })
        do {
            _ = try await executor.execute(name: "github_user", arguments: [:])
            XCTFail("Expected response byte limit")
        } catch { XCTAssertTrue(error.localizedDescription.contains("16 MiB")) }
        XCTAssertEqual(calls, 1)
    }

    func testMissingTargetInvalidTypesAndUnknownFieldsFailBeforeNetwork() async throws {
        let (workspace, _) = try workspace()
        _ = try await workspace.write(path: "script.sh", content: "new")
        var calls = 0
        let executor = GitHubToolExecutor(token: "test-pat", workspace: workspace, session: session { _ in calls += 1; return .init(json: "{}") })
        var invalid: [[String: JSONValue]] = []
        for field in ["owner", "repo", "branch", "expected_head_sha", "message", "paths"] {
            var args = arguments()
            args[field] = nil
            invalid.append(args)
        }
        var extra = arguments(); extra["token"] = .string("test-pat"); invalid.append(extra)
        var duplicate = arguments(); duplicate["paths"] = .array([.string("script.sh"), .string("script.sh")]); invalid.append(duplicate)
        var unsafe = arguments(); unsafe["branch"] = .string("bad..branch"); invalid.append(unsafe)
        for args in invalid {
            do {
                _ = try await executor.execute(name: "github_commit", arguments: args)
                XCTFail("Expected strict argument validation")
            } catch { }
        }
        XCTAssertEqual(calls, 0)
    }
}
