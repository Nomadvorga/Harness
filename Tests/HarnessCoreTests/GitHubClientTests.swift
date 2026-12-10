import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import HarnessCore

final class GitHubClientTests: XCTestCase {
    private var sessions: [URLSession] = []
    private var registrations: [String] = []

    override func tearDown() {
        sessions.forEach { $0.invalidateAndCancel() }
        registrations.forEach { GitHubURLProtocol.unregister($0) }
        sessions = []
        registrations = []
        super.tearDown()
    }

    private func makeClient(token: String = "test-pat", handler: @escaping (URLRequest) throws -> GitHubURLProtocol.Stub) -> GitHubClient {
        GitHubClient(token: token, session: makeSession(handler: handler))
    }

    private func makeSession(handler: @escaping (URLRequest) throws -> GitHubURLProtocol.Stub) -> URLSession {
        let id = GitHubURLProtocol.register(handler)
        registrations.append(id)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GitHubURLProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Harness-Test-ID": id]
        let session = URLSession(configuration: configuration)
        sessions.append(session)
        return session
    }

    private func body(_ request: URLRequest) throws -> [String: Any] {
        var data = request.httpBody
        if data == nil, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var collected = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count < 0 { throw stream.streamError ?? CocoaError(.fileReadUnknown) }
                if count == 0 { break }
                collected.append(contentsOf: buffer.prefix(count))
            }
            data = collected
        }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(data)) as? [String: Any])
    }

    private func repository(_ id: Int, name: String) -> String {
        """
        {"id":\(id),"name":"\(name)","full_name":"octocat/\(name)","owner":{"login":"octocat"},"default_branch":"main","private":true}
        """
    }

    func testCurrentUserUsesPATOnlyInHeaderAndDecodesUser() async throws {
        let client = makeClient(token: " test-pat\n") { request in
            XCTAssertEqual(request.url?.absoluteString, "https://api.github.com/user")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-pat")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/vnd.github+json")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-GitHub-Api-Version"), "2022-11-28")
            XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "Harness")
            XCTAssertNil(request.httpBody)
            return .init(json: #"{"id":7,"login":"octocat","name":null,"avatar_url":"https://avatars.githubusercontent.com/u/7"}"#)
        }
        let user = try await client.currentUser()
        XCTAssertEqual(user.id, 7)
        XCTAssertEqual(user.login, "octocat")
        XCTAssertNil(user.name)
    }

    func testRepositoryPaginationAndWireFormatRoundTrip() async throws {
        let first = repository(1, name: "first")
        let second = repository(2, name: "second")
        var requests = 0
        let client = makeClient { request in
            requests += 1
            if requests == 1 {
                let query = URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false)?.queryItems
                XCTAssertTrue(query?.contains(URLQueryItem(name: "per_page", value: "100")) == true)
                return .init(json: "[\(first)]", headers: ["Link": "<https://api.github.com/user/repos?per_page=100&page=2>; rel=\"next\", <https://api.github.com/user/repos?page=2>; rel=\"last\""])
            }
            XCTAssertEqual(request.url?.query, "per_page=100&page=2")
            return .init(json: "[\(first),\(second)]")
        }
        let repositories = try await client.repositories()
        XCTAssertEqual(requests, 2)
        XCTAssertEqual(repositories.map(\.id), [1, 2])
        XCTAssertEqual(repositories[0].fullName, "octocat/first")
        XCTAssertEqual(repositories[0].ownerLogin, "octocat")
        XCTAssertEqual(repositories[0].defaultBranch, "main")
        XCTAssertTrue(repositories[0].isPrivate)
        let encoded = try JSONEncoder().encode(repositories[0])
        let roundTrip = try JSONDecoder().decode(GitHubRepository.self, from: encoded)
        XCTAssertEqual(roundTrip.ownerLogin, "octocat")
    }

    func testPaginationRejectsForeignHostBeforeSendingToken() async throws {
        var requests = 0
        let client = makeClient { _ in
            requests += 1
            return .init(json: "[]", headers: ["Link": "<https://attacker.invalid/user/repos?page=2>; rel=\"next\""])
        }
        do {
            _ = try await client.repositories()
            XCTFail("Expected unsafe pagination rejection")
        } catch GitHubClientError.invalidResponse { }
        XCTAssertEqual(requests, 1)
    }

    func testContentsSupportsDirectoryAndFileResponses() async throws {
        var requests = 0
        let client = makeClient { request in
            requests += 1
            if requests == 1 {
                XCTAssertEqual(request.url?.path, "/repos/octocat/repo/contents")
                return .init(json: #"[{"path":"src","name":"src","type":"dir"},{"path":"README.md","name":"README.md","type":"file"}]"#)
            }
            return .init(json: #"{"path":"README.md","name":"README.md","type":"file"}"#)
        }
        let directory = try await client.contents(owner: "octocat", repo: "repo", path: "", ref: "main")
        XCTAssertEqual(directory.map(\.isDirectory), [true, false])
        let file = try await client.contents(owner: "octocat", repo: "repo", path: "README.md", ref: "main")
        XCTAssertEqual(file.first?.id, "README.md")
    }

    func testReadFileDecodesWrappedUnicodeBase64AndEncodesPathAndRef() async throws {
        let text = "Hello, 世界 👋\n"
        let encoded = Data(text.utf8).base64EncodedString()
        let client = makeClient { request in
            let url = try XCTUnwrap(request.url)
            XCTAssertTrue(url.absoluteString.contains("a%20%23%3F%25.txt"))
            XCTAssertTrue(url.absoluteString.contains("%2B"))
            XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems, [URLQueryItem(name: "ref", value: "feature/docs+draft")])
            let payload: [String: String] = ["path": "a #?%.txt", "name": "a #?%.txt", "type": "file", "encoding": "base64", "content": "\n" + encoded + "\r\n"]
            return .init(data: try JSONSerialization.data(withJSONObject: payload))
        }
        let result = try await client.readFile(owner: "octocat", repo: "repo", path: "a #?%.txt", ref: "feature/docs+draft")
        XCTAssertEqual(result, text)
    }

    func testReadFileRejectsMalformedBase64AndBinaryUTF8() async throws {
        for (encoded, expectedBase64Error) in [("%%%%", true), ("/w==", false)] {
            let client = makeClient { _ in
                .init(json: "{\"path\":\"file\",\"name\":\"file\",\"type\":\"file\",\"encoding\":\"base64\",\"content\":\"\(encoded)\"}")
            }
            do {
                _ = try await client.readFile(owner: "octocat", repo: "repo", path: "file", ref: "main")
                XCTFail("Expected text decoding failure")
            } catch GitHubClientError.invalidBase64 {
                XCTAssertTrue(expectedBase64Error)
            } catch GitHubClientError.invalidUTF8 {
                XCTAssertFalse(expectedBase64Error)
            }
        }
    }

    func testReadFileSupportsEmptyTextAndRejectsOmittedLargeContent() async throws {
        let empty = makeClient { _ in
            .init(json: #"{"path":"file","name":"file","type":"file","encoding":"base64","content":""}"#)
        }
        let text = try await empty.readFile(owner: "octocat", repo: "repo", path: "file", ref: "main")
        XCTAssertEqual(text, "")
        let omitted = makeClient { _ in
            .init(json: #"{"path":"file","name":"file","type":"file","encoding":"none","content":""}"#)
        }
        do {
            _ = try await omitted.readFile(owner: "octocat", repo: "repo", path: "file", ref: "main")
            XCTFail("Expected unavailable content error")
        } catch GitHubClientError.unsupportedContent { }
    }

    func testValidationFailsBeforeNetworkForUnsafePathsAndToken() async throws {
        var requests = 0
        let client = makeClient { _ in requests += 1; return .init(json: "{}") }
        for path in ["", "../secret", "/absolute", "a//b", "a/./b", "a\\b", "a/.GiT/config", "a\u{0}b"] {
            do {
                _ = try await client.readFile(owner: "octocat", repo: "repo", path: path, ref: "main")
                XCTFail("Expected unsafe path rejection: \(path)")
            } catch GitHubClientError.unsafePath { }
        }
        let invalidToken = self.makeClient(token: "secret\r\ninjected") { _ in requests += 1; return .init(json: "{}") }
        do {
            _ = try await invalidToken.currentUser()
            XCTFail("Expected invalid token rejection")
        } catch GitHubClientError.invalidToken { }
        XCTAssertEqual(requests, 0)
    }

    func testPrimaryAndSecondaryRateLimitsExposeRetryTimeWithoutRetrying() async throws {
        for status in [403, 429] {
            var requests = 0
            let client = makeClient { _ in
                requests += 1
                return .init(json: #"{"message":"API rate limit exceeded"}"#, status: status,
                             headers: ["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "2000000000", "X-GitHub-Request-Id": "test-id"])
            }
            do {
                _ = try await client.currentUser()
                XCTFail("Expected rate limit error")
            } catch GitHubClientError.rateLimited(let message, let retryAt, let requestID) {
                XCTAssertTrue(message.contains("rate limit"))
                XCTAssertEqual(retryAt, Date(timeIntervalSince1970: 2_000_000_000))
                XCTAssertEqual(requestID, "test-id")
            }
            XCTAssertEqual(requests, 1)
        }
    }

    func testHTTPErrorIncludesValidationDetailsAndRedactsPAT() async throws {
        let client = makeClient { _ in
            .init(json: #"{"message":"Rejected test-pat","errors":[{"resource":"Reference","field":"ref","code":"already_exists"}]}"#, status: 422)
        }
        do {
            _ = try await client.currentUser()
            XCTFail("Expected API rejection")
        } catch GitHubClientError.http(let status, let message, _) {
            XCTAssertEqual(status, 422)
            XCTAssertTrue(message.contains("already_exists"))
            XCTAssertFalse(message.contains("test-pat"))
        }
    }

    func testPublishCreatesOnlyFeatureRefAndPreservesModeAndFinalDuplicateEdit() async throws {
        var calls = 0
        let client = makeClient { request in
            calls += 1
            let path = request.url?.path
            switch calls {
            case 1:
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertEqual(path, "/repos/octocat/repo/git/ref/heads/main")
                return .init(json: #"{"ref":"refs/heads/main","object":{"sha":"base-sha","type":"commit"}}"#)
            case 2:
                XCTAssertEqual(path, "/repos/octocat/repo/git/commits/base-sha")
                return .init(json: #"{"tree":{"sha":"base-tree"}}"#)
            case 3:
                XCTAssertEqual(path, "/repos/octocat/repo/git/trees/base-tree")
                XCTAssertEqual(request.url?.query, "recursive=1")
                return .init(json: #"{"truncated":false,"tree":[{"path":"script.sh","mode":"100755","type":"blob"}]}"#)
            case 4:
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertEqual(path, "/repos/octocat/repo/git/refs")
                let payload = try self.body(request)
                XCTAssertEqual(payload["ref"] as? String, "refs/heads/feature/update")
                XCTAssertEqual(payload["sha"] as? String, "base-sha")
                return .init(json: #"{"ref":"refs/heads/feature/update","object":{"sha":"base-sha","type":"commit"}}"#, status: 201)
            case 5:
                XCTAssertEqual(path, "/repos/octocat/repo/git/trees")
                let payload = try self.body(request)
                XCTAssertEqual(payload["base_tree"] as? String, "base-tree")
                let entries = try XCTUnwrap(payload["tree"] as? [[String: Any]])
                XCTAssertEqual(entries.count, 2)
                XCTAssertEqual(entries[0]["path"] as? String, "empty.txt")
                XCTAssertEqual(entries[0]["content"] as? String, "")
                XCTAssertEqual(entries[1]["content"] as? String, "final 👋")
                XCTAssertEqual(entries[1]["mode"] as? String, "100755")
                return .init(json: #"{"sha":"new-tree"}"#, status: 201)
            case 6:
                XCTAssertEqual(path, "/repos/octocat/repo/git/commits")
                let payload = try self.body(request)
                XCTAssertEqual(payload["parents"] as? [String], ["base-sha"])
                XCTAssertEqual(payload["tree"] as? String, "new-tree")
                return .init(json: #"{"sha":"new-commit"}"#, status: 201)
            case 7:
                XCTAssertEqual(request.httpMethod, "PATCH")
                XCTAssertEqual(path, "/repos/octocat/repo/git/refs/heads/feature/update")
                let payload = try self.body(request)
                XCTAssertEqual(payload["force"] as? Bool, false)
                XCTAssertEqual(payload["sha"] as? String, "new-commit")
                return .init(json: #"{"ref":"refs/heads/feature/update","object":{"sha":"new-commit","type":"commit"}}"#)
            case 8:
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertEqual(path, "/repos/octocat/repo/pulls")
                let payload = try self.body(request)
                XCTAssertEqual(payload["head"] as? String, "feature/update")
                XCTAssertEqual(payload["base"] as? String, "main")
                XCTAssertEqual(payload["title"] as? String, "Update files")
                XCTAssertEqual(payload["body"] as? String, "Review these changes")
                return .init(json: #"{"html_url":"https://github.com/octocat/repo/pull/1"}"#, status: 201)
            default:
                XCTFail("Unexpected request")
                return .init(json: "{}", status: 500)
            }
        }
        let url = try await client.publishChanges(owner: "octocat", repo: "repo", base: "main", branch: "feature/update", changes: [
            FileChange(path: "script.sh", before: "old", after: "intermediate"),
            FileChange(path: "script.sh", before: "intermediate", after: "final 👋"),
            FileChange(path: "empty.txt", before: nil, after: "")
        ], title: "Update files", body: "Review these changes")
        XCTAssertEqual(url.absoluteString, "https://github.com/octocat/repo/pull/1")
        XCTAssertEqual(calls, 8)
    }

    func testPublishRejectsBaseBranchUnsafeRefsEmptyAndConflictingChangesBeforeNetwork() async throws {
        var calls = 0
        let client = makeClient { _ in calls += 1; return .init(json: "{}") }
        let edit = FileChange(path: "file", before: "old", after: "new")
        let inputs: [(String, [FileChange])] = [
            ("main", [edit]), ("bad..ref", [edit]), ("refs/heads/test", [edit]),
            ("feature/.hidden", [edit]), ("feature/a.lock", [edit]), ("test@{1}", [edit]),
            ("feature", []), ("feature", [FileChange(path: "file", before: "same", after: "same")]),
            ("feature", [edit, FileChange(path: "file/child", before: nil, after: "new")])
        ]
        for (branch, changes) in inputs {
            do {
                _ = try await client.publishChanges(owner: "octocat", repo: "repo", base: "main", branch: branch,
                                                    changes: changes, title: "Title", body: "")
                XCTFail("Expected publish validation failure for \(branch)")
            } catch is GitHubClientError { }
        }
        XCTAssertEqual(calls, 0)
    }

    func testPublishRejectsSymlinkAndTruncatedTreesBeforeCreatingBranch() async throws {
        for truncated in [true, false] {
            var calls = 0
            let client = makeClient { request in
                calls += 1
                XCTAssertEqual(request.httpMethod, "GET")
                switch calls {
                case 1: return .init(json: #"{"ref":"refs/heads/main","object":{"sha":"base","type":"commit"}}"#)
                case 2: return .init(json: #"{"tree":{"sha":"tree"}}"#)
                default: return .init(json: "{\"truncated\":\(truncated),\"tree\":[{\"path\":\"file\",\"type\":\"blob\",\"mode\":\"120000\"}]}")
                }
            }
            do {
                _ = try await client.publishChanges(owner: "octocat", repo: "repo", base: "main", branch: "feature/update",
                    changes: [FileChange(path: "file", before: nil, after: "text")], title: "Title", body: "")
                XCTFail("Expected unsafe tree rejection")
            } catch GitHubClientError.unsupportedContent { }
            XCTAssertEqual(calls, 3)
        }
    }

    func testExistingFeatureBranchFailsWithoutUpdatingItOrOpeningPR() async throws {
        var calls = 0
        let client = makeClient { request in
            calls += 1
            switch calls {
            case 1: return .init(json: #"{"ref":"refs/heads/main","object":{"sha":"base","type":"commit"}}"#)
            case 2: return .init(json: #"{"tree":{"sha":"tree"}}"#)
            case 3: return .init(json: #"{"truncated":false,"tree":[]}"#)
            default:
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertEqual(request.url?.path, "/repos/octocat/repo/git/refs")
                return .init(json: #"{"message":"Reference already exists"}"#, status: 422)
            }
        }
        do {
            _ = try await client.publishChanges(owner: "octocat", repo: "repo", base: "main", branch: "feature/update",
                changes: [FileChange(path: "file", before: nil, after: "text")], title: "Title", body: "")
            XCTFail("Expected existing branch rejection")
        } catch GitHubClientError.http(let status, _, _) {
            XCTAssertEqual(status, 422)
        }
        XCTAssertEqual(calls, 4)
    }
}

final class GitHubURLProtocol: URLProtocol, @unchecked Sendable {
    struct Stub {
        let data: Data
        let status: Int
        let headers: [String: String]
        let redirect: URL?
        init(data: Data, status: Int = 200, headers: [String: String] = [:], redirect: URL? = nil) {
            self.data = data; self.status = status; self.headers = headers; self.redirect = redirect
        }
        init(json: String, status: Int = 200, headers: [String: String] = [:], redirect: URL? = nil) {
            self.init(data: Data(json.utf8), status: status, headers: headers, redirect: redirect)
        }
    }
    private static let lock = NSLock()
    private static var handlers: [String: (URLRequest) throws -> Stub] = [:]

    static func register(_ handler: @escaping (URLRequest) throws -> Stub) -> String {
        lock.lock()
        defer { lock.unlock() }
        let id = UUID().uuidString
        handlers[id] = handler
        return id
    }

    static func unregister(_ id: String) {
        lock.lock()
        defer { lock.unlock() }
        handlers[id] = nil
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        let handler = request.value(forHTTPHeaderField: "X-Harness-Test-ID").flatMap { Self.handlers[$0] }
        Self.lock.unlock()
        do {
            let handler = try XCTUnwrap(handler)
            let stub = try handler(request)
            let response = try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: stub.status,
                                                        httpVersion: "HTTP/1.1", headerFields: stub.headers))
            if let destination = stub.redirect {
                var redirected = request
                redirected.url = destination
                client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: response)
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: stub.data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
    override func stopLoading() {}
}
