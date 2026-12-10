import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct GitHubUser: Identifiable, Codable, Sendable {
    public let id: Int
    public let login: String
    public let name: String?
    public let avatarURL: URL?

    private enum CodingKeys: String, CodingKey {
        case id, login, name
        case avatarURL = "avatar_url"
    }
}

public struct GitHubRepository: Identifiable, Codable, Sendable {
    public let id: Int
    public let name: String
    public let fullName: String
    public let ownerLogin: String
    public let defaultBranch: String
    public let isPrivate: Bool

    public init(id: Int, name: String, fullName: String, ownerLogin: String, defaultBranch: String, isPrivate: Bool) {
        self.id = id
        self.name = name
        self.fullName = fullName
        self.ownerLogin = ownerLogin
        self.defaultBranch = defaultBranch
        self.isPrivate = isPrivate
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, owner
        case fullName = "full_name"
        case defaultBranch = "default_branch"
        case isPrivate = "private"
    }
    private struct Owner: Codable { let login: String }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(Int.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        fullName = try values.decode(String.self, forKey: .fullName)
        ownerLogin = try values.decode(Owner.self, forKey: .owner).login
        defaultBranch = try values.decode(String.self, forKey: .defaultBranch)
        isPrivate = try values.decode(Bool.self, forKey: .isPrivate)
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(name, forKey: .name)
        try values.encode(fullName, forKey: .fullName)
        try values.encode(Owner(login: ownerLogin), forKey: .owner)
        try values.encode(defaultBranch, forKey: .defaultBranch)
        try values.encode(isPrivate, forKey: .isPrivate)
    }
}

public struct GitHubContent: Identifiable, Sendable {
    public let path: String
    public let name: String
    public let isDirectory: Bool
    public var id: String { path }

    public init(path: String, name: String, isDirectory: Bool) {
        self.path = path
        self.name = name
        self.isDirectory = isDirectory
    }
}

public struct GitHubReference: Codable, Sendable {
    public let ref: String
    public let sha: String
}

public struct GitHubCommitResult: Codable, Sendable {
    public let sha: String
    public let url: URL
}

public enum GitHubClientError: Error, LocalizedError, Sendable {
    case invalidToken
    case invalidInput(String)
    case unsafePath(String)
    case invalidBranch(String)
    case emptyChanges
    case invalidResponse(String)
    case unsupportedContent(String)
    case invalidBase64(String)
    case invalidUTF8(String)
    case staleHead(expected: String, actual: String)
    case rateLimited(message: String, retryAt: Date?, requestID: String?)
    case http(status: Int, message: String, requestID: String?)

    public var errorDescription: String? {
        switch self {
        case .invalidToken:
            return "Enter a valid GitHub personal access token."
        case .invalidInput(let message), .invalidResponse(let message), .unsupportedContent(let message):
            return message
        case .unsafePath(let path):
            return "Unsafe repository path: \(path). Use a relative path without empty, dot, parent, or .git components."
        case .invalidBranch(let branch):
            return "Invalid branch name: \(branch). Use a short Git branch name, such as feature/update."
        case .emptyChanges:
            return "There are no file changes to publish."
        case .invalidBase64(let path):
            return "GitHub returned invalid base64 content for \(path)."
        case .invalidUTF8(let path):
            return "\(path) is not a UTF-8 text file."
        case .staleHead(let expected, let actual):
            return "Branch head changed (expected \(expected), actual \(actual)). Read the ref and reconcile before committing; no GitHub writes were made."
        case .rateLimited(let message, let retryAt, let requestID):
            let retry = retryAt.map { " Retry after \(ISO8601DateFormatter().string(from: $0))." } ?? " Retry later."
            return "GitHub rate limit: \(message).\(retry)\(Self.requestSuffix(requestID))"
        case .http(let status, let message, let requestID):
            let hint: String
            switch status {
            case 401: hint = " Check that the token is valid and has not expired."
            case 403: hint = " Check repository permissions, organization token policy, and SSO authorization."
            case 404: hint = " Check the repository/ref and token access; GitHub also hides private resources with 404."
            case 409, 422: hint = " Check branch conflicts, repository rules, and request validation."
            default: hint = ""
            }
            return "GitHub HTTP \(status): \(message).\(hint)\(Self.requestSuffix(requestID))"
        }
    }

    private static func requestSuffix(_ requestID: String?) -> String {
        requestID.map { " (Request \($0))" } ?? ""
    }
}

/// GitHub.com REST client. The token is used only in Authorization headers.
/// Mutations never force-update refs or retry automatically. Failed mutations may leave
/// unreachable Git objects or a newly created feature branch for inspection/recovery.
public struct GitHubClient: Sendable {
    private let token: String
    private let session: URLSession

    public init(token: String, session: URLSession = .shared) {
        self.token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        self.session = session
    }

    public func currentUser() async throws -> GitHubUser {
        try await request(["user"])
    }

    public func repositories() async throws -> [GitHubRepository] {
        var next: URL? = try makeURL(["user", "repos"], query: [
            URLQueryItem(name: "per_page", value: "100"),
            URLQueryItem(name: "sort", value: "full_name"),
            URLQueryItem(name: "direction", value: "asc")
        ])
        var visited = Set<URL>()
        var repositoryIDs = Set<Int>()
        var repositories: [GitHubRepository] = []
        while let url = next {
            try Task.checkCancellation()
            guard visited.insert(url).inserted else {
                throw GitHubClientError.invalidResponse("GitHub returned a repeated repository pagination link.")
            }
            // Do not send a PAT to a host/path supplied by a pagination header.
            guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  components.scheme == "https", components.host == "api.github.com",
                  components.port == nil, components.user == nil, components.password == nil,
                  components.fragment == nil, components.path == "/user/repos" else {
                throw GitHubClientError.invalidResponse("GitHub returned an unsafe repository pagination link.")
            }
            let (data, response) = try await sendRequest(url: url)
            let page = try decode([GitHubRepository].self, from: data)
            repositories.append(contentsOf: page.filter { repositoryIDs.insert($0.id).inserted })
            next = try nextPage(response.value(forHTTPHeaderField: "Link"))
        }
        return repositories
    }

    public func contents(owner: String, repo: String, path: String, ref: String) async throws -> [GitHubContent] {
        let endpoint = try contentsEndpoint(owner: owner, repo: repo, path: path, ref: ref, allowRoot: true)
        let (data, _) = try await sendRequest(url: endpoint)
        let decoder = JSONDecoder()
        let entries: [ContentResponse]
        if let directory = try? decoder.decode([ContentResponse].self, from: data) {
            entries = directory
        } else {
            entries = [try decode(ContentResponse.self, from: data)]
        }
        return entries.map { GitHubContent(path: $0.path, name: $0.name, isDirectory: $0.type == "dir") }
    }

    public func readFile(owner: String, repo: String, path: String, ref: String) async throws -> String {
        let endpoint = try contentsEndpoint(owner: owner, repo: repo, path: path, ref: ref, allowRoot: false)
        let (data, _) = try await sendRequest(url: endpoint)
        let file = try decode(ContentResponse.self, from: data)
        guard file.path == path else {
            throw GitHubClientError.invalidResponse("GitHub returned content for an unexpected repository path.")
        }
        guard file.type == "file", file.submoduleGitURL == nil, file.target == nil else {
            throw GitHubClientError.unsupportedContent("\(path) is not a regular repository file.")
        }
        guard file.encoding == "base64", let content = file.content else {
            throw GitHubClientError.unsupportedContent("GitHub did not return base64 text for \(path). The Contents API may omit content for large files.")
        }
        // GitHub wraps base64 with line feeds. Strip ASCII whitespace only, reject all other invalid characters.
        let compact = String(String.UnicodeScalarView(content.unicodeScalars.filter { ![9, 10, 13, 32].contains(Int($0.value)) }))
        guard let bytes = Data(base64Encoded: compact) else { throw GitHubClientError.invalidBase64(path) }
        guard let text = String(data: bytes, encoding: .utf8) else { throw GitHubClientError.invalidUTF8(path) }
        return text
    }

    public func publishChanges(owner: String, repo: String, base: String, branch: String,
                               changes: [FileChange], title: String, body: String) async throws -> URL {
        let repository = try repositoryEndpoint(owner: owner, repo: repo)
        try validateBranch(base)
        try validateBranch(branch)
        guard base != branch else {
            throw GitHubClientError.invalidInput("The feature branch must differ from the base branch.")
        }
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw GitHubClientError.invalidInput("A pull request title is required.")
        }
        let changes = try coalescedChanges(changes)
        guard !changes.isEmpty else { throw GitHubClientError.emptyChanges }

        let baseRef: RefResponse = try await request(repository + ["git", "ref", "heads"] + base.components(separatedBy: "/"))
        guard baseRef.ref == "refs/heads/\(base)", baseRef.object.type == "commit" else {
            throw GitHubClientError.invalidResponse("GitHub did not return the requested base branch commit.")
        }
        let parent: CommitResponse = try await request(repository + ["git", "commits", baseRef.object.sha])
        let baseTree: TreeResponse = try await request(repository + ["git", "trees", parent.tree.sha],
                                                       query: [URLQueryItem(name: "recursive", value: "1")])
        guard !baseTree.truncated else {
            throw GitHubClientError.unsupportedContent("The repository tree is too large to validate safely. Publish a smaller repository or use a local Git client.")
        }
        let entries = try treeEntries(changes, existing: baseTree.tree)

        // POST fails if the branch already exists. Never reuse someone else's branch or retry mutations automatically.
        let created: RefResponse = try await request(repository + ["git", "refs"], method: "POST",
            body: encoded(CreateRef(ref: "refs/heads/\(branch)", sha: baseRef.object.sha)))
        guard created.ref == "refs/heads/\(branch)", created.object.sha == baseRef.object.sha else {
            throw GitHubClientError.invalidResponse("GitHub returned an unexpected feature branch reference.")
        }
        let tree: SHAResponse = try await request(repository + ["git", "trees"], method: "POST",
            body: encoded(CreateTree(base_tree: parent.tree.sha, tree: entries)))
        guard tree.sha != parent.tree.sha else { throw GitHubClientError.emptyChanges }
        let commit: SHAResponse = try await request(repository + ["git", "commits"], method: "POST",
            body: encoded(CreateCommit(message: title, tree: tree.sha, parents: [baseRef.object.sha])))
        let updated: RefResponse = try await request(repository + ["git", "refs", "heads"] + branch.components(separatedBy: "/"), method: "PATCH",
            body: encoded(UpdateRef(sha: commit.sha, force: false)))
        guard updated.ref == "refs/heads/\(branch)", updated.object.sha == commit.sha else {
            throw GitHubClientError.invalidResponse("GitHub did not confirm the feature branch update.")
        }
        let pull: PullResponse = try await request(repository + ["pulls"], method: "POST",
            body: encoded(CreatePull(title: title, body: body, head: branch, base: base)))
        return try pullURL(pull.html_url, owner: owner, repo: repo)
    }

    /// A single bounded page for model tools; unlike repositories(), this never walks pagination.
    public func repositories(page: Int, perPage: Int) async throws -> [GitHubRepository] {
        guard (1...10_000).contains(page), (1...100).contains(perPage) else {
            throw GitHubClientError.invalidInput("page must be 1–10000 and per_page 1–100.")
        }
        return try await request(["user", "repos"], query: [
            URLQueryItem(name: "per_page", value: String(perPage)),
            URLQueryItem(name: "page", value: String(page)),
            URLQueryItem(name: "sort", value: "full_name"),
            URLQueryItem(name: "direction", value: "asc")
        ])
    }

    public func readRef(owner: String, repo: String, branch: String) async throws -> GitHubReference {
        let repository = try repositoryEndpoint(owner: owner, repo: repo)
        try validateBranch(branch)
        let result: RefResponse = try await request(repository + ["git", "ref", "heads"] + branch.components(separatedBy: "/"))
        guard result.ref == "refs/heads/\(branch)", result.object.type == "commit" else {
            throw GitHubClientError.invalidResponse("GitHub did not return the requested branch commit.")
        }
        try validateSHA(result.object.sha)
        return GitHubReference(ref: result.ref, sha: result.object.sha)
    }

    public func createBranch(owner: String, repo: String, branch: String, sha: String) async throws -> GitHubReference {
        let repository = try repositoryEndpoint(owner: owner, repo: repo)
        try validateBranch(branch)
        try validateSHA(sha)
        let result: RefResponse = try await request(repository + ["git", "refs"], method: "POST",
            body: encoded(CreateRef(ref: "refs/heads/\(branch)", sha: sha)))
        guard result.ref == "refs/heads/\(branch)", result.object.sha == sha, result.object.type == "commit" else {
            throw GitHubClientError.invalidResponse("GitHub did not confirm the new branch reference.")
        }
        return GitHubReference(ref: result.ref, sha: result.object.sha)
    }

    public func createPullRequest(owner: String, repo: String, base: String, head: String, title: String, body: String) async throws -> URL {
        let repository = try repositoryEndpoint(owner: owner, repo: repo)
        try validateBranch(base)
        try validateBranch(head)
        guard base != head, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              title.count <= 1000, body.utf8.count <= 64 * 1024 else {
            throw GitHubClientError.invalidInput("Use distinct base/head branches, a title of 1–1000 characters, and a body at most 64 KiB.")
        }
        let pull: PullResponse = try await request(repository + ["pulls"], method: "POST",
            body: encoded(CreatePull(title: title, body: body, head: head, base: base)))
        return try pullURL(pull.html_url, owner: owner, repo: repo)
    }

    /// Writes a single atomic tree/commit, then advances only the explicitly named branch.
    /// The parent is always expectedHeadSHA: a concurrent advance is rejected by GitHub's
    /// non-force fast-forward check. Unreachable objects can remain after a rejected update.
    public func commit(owner: String, repo: String, branch: String, expectedHeadSHA: String,
                       message: String, changes: [FileChange]) async throws -> GitHubCommitResult {
        let repository = try repositoryEndpoint(owner: owner, repo: repo)
        try validateBranch(branch)
        try validateSHA(expectedHeadSHA)
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, message.utf8.count <= 16 * 1024 else {
            throw GitHubClientError.invalidInput("A commit message of 1–16384 UTF-8 bytes is required.")
        }
        guard changes.count <= 100, changes.reduce(0, { $0 + $1.after.utf8.count }) <= 8 * 1024 * 1024 else {
            throw GitHubClientError.invalidInput("A commit supports at most 100 files and 8 MiB of UTF-8 content.")
        }
        let changes = try coalescedChanges(changes)
        guard !changes.isEmpty else { throw GitHubClientError.emptyChanges }
        let head = try await readRef(owner: owner, repo: repo, branch: branch)
        guard head.sha == expectedHeadSHA else {
            throw GitHubClientError.staleHead(expected: expectedHeadSHA, actual: head.sha)
        }
        // All remote reads and tree safety checks precede the first POST.
        let parent: CommitResponse = try await request(repository + ["git", "commits", head.sha])
        try validateSHA(parent.tree.sha)
        let baseTree: TreeResponse = try await request(repository + ["git", "trees", parent.tree.sha],
            query: [URLQueryItem(name: "recursive", value: "1")])
        guard !baseTree.truncated else {
            throw GitHubClientError.unsupportedContent("The repository tree is too large to validate safely.")
        }
        let entries = try treeEntries(changes, existing: baseTree.tree)
        let tree: SHAResponse = try await request(repository + ["git", "trees"], method: "POST",
            body: encoded(CreateTree(base_tree: parent.tree.sha, tree: entries)))
        try validateSHA(tree.sha)
        guard tree.sha != parent.tree.sha else { throw GitHubClientError.emptyChanges }
        let commit: SHAResponse = try await request(repository + ["git", "commits"], method: "POST",
            body: encoded(CreateCommit(message: message, tree: tree.sha, parents: [head.sha])))
        try validateSHA(commit.sha)
        let updated: RefResponse = try await request(repository + ["git", "refs", "heads"] + branch.components(separatedBy: "/"), method: "PATCH",
            body: encoded(UpdateRef(sha: commit.sha, force: false)))
        guard updated.ref == "refs/heads/\(branch)", updated.object.type == "commit", updated.object.sha == commit.sha else {
            throw GitHubClientError.invalidResponse("GitHub did not confirm the branch update.")
        }
        guard let url = URL(string: "https://github.com/\(owner)/\(repo)/commit/\(commit.sha)") else {
            throw GitHubClientError.invalidResponse("Could not construct the commit URL.")
        }
        return GitHubCommitResult(sha: commit.sha, url: url)
    }

    private func validateSHA(_ sha: String) throws {
        let hex = CharacterSet(charactersIn: "0123456789abcdef")
        guard [40, 64].contains(sha.utf8.count), sha.unicodeScalars.allSatisfy({ hex.contains($0) }) else {
            throw GitHubClientError.invalidInput("A complete lowercase hexadecimal commit/tree SHA is required.")
        }
    }

    private func pullURL(_ value: String, owner: String, repo: String) throws -> URL {
        guard let url = URL(string: value), url.scheme == "https", url.host == "github.com",
              url.port == nil, url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.path.hasPrefix("/\(owner)/\(repo)/pull/"),
              let number = Int(url.lastPathComponent), number > 0 else {
            throw GitHubClientError.invalidResponse("GitHub returned an invalid pull request URL.")
        }
        return url
    }

    private func coalescedChanges(_ changes: [FileChange]) throws -> [FileChange] {
        var result: [String: FileChange] = [:]
        for change in changes {
            try validatePath(change.path, allowRoot: false)
            if let first = result[change.path] {
                result[change.path] = FileChange(path: change.path, before: first.before, after: change.after)
            } else {
                result[change.path] = change
            }
        }
        let paths = Set(result.keys)
        for path in paths {
            let components = path.components(separatedBy: "/")
            for length in 1..<components.count {
                if paths.contains(components.prefix(length).joined(separator: "/")) {
                    throw GitHubClientError.invalidInput("Changes contain both a file and a child of that file: \(path).")
                }
            }
        }
        return result.values.filter { $0.before != $0.after }.sorted { $0.path < $1.path }
    }

    private func treeEntries(_ changes: [FileChange], existing: [TreeItem]) throws -> [NewTreeItem] {
        // Avoid trapping on a malformed or duplicated remote path.
        var byPath: [String: TreeItem] = [:]
        for item in existing {
            try validatePath(item.path, allowRoot: false)
            guard byPath.updateValue(item, forKey: item.path) == nil else {
                throw GitHubClientError.invalidResponse("GitHub returned duplicate tree paths.")
            }
        }
        return try changes.map { change in
            let components = change.path.components(separatedBy: "/")
            for length in 1..<components.count {
                let ancestor = components.prefix(length).joined(separator: "/")
                if let item = byPath[ancestor], item.type != "tree" || item.mode != "040000" {
                    throw GitHubClientError.unsupportedContent("Cannot write beneath a file, symlink, or submodule: \(ancestor).")
                }
            }
            var mode = "100644"
            if let item = byPath[change.path] {
                guard item.type == "blob", ["100644", "100755"].contains(item.mode) else {
                    throw GitHubClientError.unsupportedContent("Cannot replace a directory, symlink, or submodule: \(change.path).")
                }
                mode = item.mode
            }
            return NewTreeItem(path: change.path, mode: mode, type: "blob", content: change.after)
        }
    }

    private func repositoryEndpoint(owner: String, repo: String) throws -> [String] {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        for value in [owner, repo] {
            guard !value.isEmpty, value.utf8.count <= 100, value != ".", value != "..", value.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
                throw GitHubClientError.invalidInput("Invalid GitHub owner or repository name.")
            }
        }
        return ["repos", owner, repo]
    }

    private func contentsEndpoint(owner: String, repo: String, path: String, ref: String, allowRoot: Bool) throws -> URL {
        let repository = try repositoryEndpoint(owner: owner, repo: repo)
        try validatePath(path, allowRoot: allowRoot)
        guard !ref.isEmpty, ref.utf8.count <= 1024, !ref.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw GitHubClientError.invalidInput("A repository branch, tag, or commit reference is required.")
        }
        return try makeURL(repository + ["contents"] + (path.isEmpty ? [] : path.components(separatedBy: "/")),
                           query: [URLQueryItem(name: "ref", value: ref)])
    }

    private func validatePath(_ path: String, allowRoot: Bool) throws {
        if path.isEmpty && allowRoot { return }
        let components = path.components(separatedBy: "/")
        guard !path.isEmpty, path.utf8.count <= 1024, !path.contains("\\"),
              !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.lowercased() != ".git" }) else {
            throw GitHubClientError.unsafePath(path)
        }
    }

    private func validateBranch(_ branch: String) throws {
        let forbidden = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
            .union(CharacterSet(charactersIn: "~^:?*[\\"))
        guard !branch.isEmpty, branch.utf8.count <= 255, branch != "@", !branch.hasPrefix("refs/"), !branch.hasPrefix("-"),
              !branch.contains(".."), !branch.contains("@{"), !branch.hasSuffix("."),
              !branch.unicodeScalars.contains(where: { forbidden.contains($0) }),
              branch.components(separatedBy: "/").allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") && !$0.hasSuffix(".lock") }) else {
            throw GitHubClientError.invalidBranch(branch)
        }
    }

    private func makeURL(_ segments: [String], query: [URLQueryItem] = []) throws -> URL {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.github.com"
        components.percentEncodedPath = "/" + segments.map { $0.addingPercentEncoding(withAllowedCharacters: allowed) ?? "" }.joined(separator: "/")
        if !query.isEmpty {
            components.queryItems = query
            // URLComponents permits literal '+', but form-style query parsers can treat it as a space.
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = components.url else { throw GitHubClientError.invalidInput("Could not construct a GitHub API URL.") }
        return url
    }

    private func request<T: Decodable>(_ endpoint: [String], method: String = "GET", query: [URLQueryItem] = [], body: Data? = nil) async throws -> T {
        let (data, _) = try await sendRequest(url: makeURL(endpoint, query: query), method: method, body: body)
        return try decode(T.self, from: data)
    }

    private func sendRequest(url: URL, method: String = "GET", body: Data? = nil) async throws -> (Data, HTTPURLResponse) {
        guard !token.isEmpty, !token.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) }) else {
            throw GitHubClientError.invalidToken
        }
        try Task.checkCancellation()
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        request.timeoutInterval = 60
        request.httpShouldHandleCookies = false
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("Harness", forHTTPHeaderField: "User-Agent")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await BoundedGitHubRequest.send(request, configuration: session.configuration)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw GitHubClientError.invalidResponse(redacted(error.localizedDescription))
        }
        guard response.url == url else {
            throw GitHubClientError.invalidResponse("GitHub response URL changed; redirects are not allowed.")
        }
        guard (200..<300).contains(response.statusCode) else {
            let payload = try? JSONDecoder().decode(APIError.self, from: data)
            var message = payload?.message ?? HTTPURLResponse.localizedString(forStatusCode: response.statusCode)
            if let details = payload?.errors, !details.isEmpty {
                message += " " + details.map(\.description).joined(separator: "; ")
            }
            // An API response must never reflect the PAT into logs or a user-visible error.
            message = redacted(message)
            let requestID = response.value(forHTTPHeaderField: "X-GitHub-Request-Id").map { redacted($0, limit: 200) }
            let retry = response.value(forHTTPHeaderField: "Retry-After")
            if response.statusCode == 429 || (response.statusCode == 403 && (
                response.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0" || retry != nil ||
                message.localizedCaseInsensitiveContains("rate limit") || message.localizedCaseInsensitiveContains("abuse detection"))) {
                throw GitHubClientError.rateLimited(message: message, retryAt: retryDate(response), requestID: requestID)
            }
            throw GitHubClientError.http(status: response.statusCode, message: message, requestID: requestID)
        }
        return (data, response)
    }

    private func redacted(_ value: String, limit: Int = 2000) -> String {
        String(decoding: value.replacingOccurrences(of: token, with: "[redacted]").utf8.prefix(limit), as: UTF8.self)
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) }
        catch { throw GitHubClientError.invalidResponse("GitHub returned an unexpected or malformed JSON response.") }
    }

    private func encoded<T: Encodable>(_ value: T) throws -> Data { try JSONEncoder().encode(value) }

    private func nextPage(_ header: String?) throws -> URL? {
        guard let header = header else { return nil }
        for part in header.components(separatedBy: ",") {
            let pieces = part.components(separatedBy: ";")
            guard pieces.dropFirst().contains(where: { $0.trimmingCharacters(in: .whitespaces) == "rel=\"next\"" }) else { continue }
            let link = pieces[0].trimmingCharacters(in: .whitespaces)
            guard link.hasPrefix("<"), link.hasSuffix(">"), let url = URL(string: String(link.dropFirst().dropLast())) else {
                throw GitHubClientError.invalidResponse("GitHub returned a malformed pagination link.")
            }
            return url
        }
        return nil
    }

    private func retryDate(_ response: HTTPURLResponse) -> Date? {
        if let retry = response.value(forHTTPHeaderField: "Retry-After") {
            if let seconds = TimeInterval(retry), seconds.isFinite, seconds >= 0 { return Date().addingTimeInterval(seconds) }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
            if let date = formatter.date(from: retry) { return date }
        }
        if let reset = response.value(forHTTPHeaderField: "X-RateLimit-Reset"), let seconds = TimeInterval(reset), seconds.isFinite {
            return Date(timeIntervalSince1970: seconds)
        }
        return nil
    }
}

private struct ContentResponse: Decodable {
    let path: String
    let name: String
    let type: String
    let content: String?
    let encoding: String?
    let target: String?
    let submoduleGitURL: String?
    private enum CodingKeys: String, CodingKey {
        case path, name, type, content, encoding, target
        case submoduleGitURL = "submodule_git_url"
    }
}
private struct SHAResponse: Decodable { let sha: String }
private struct RefResponse: Decodable {
    let ref: String
    let object: Object
    struct Object: Decodable { let sha: String; let type: String }
}
private struct CommitResponse: Decodable { let tree: SHAResponse }
private struct TreeResponse: Decodable { let tree: [TreeItem]; let truncated: Bool }
private struct TreeItem: Decodable { let path: String; let mode: String; let type: String }
private struct NewTreeItem: Encodable { let path: String; let mode: String; let type: String; let content: String }
private struct CreateRef: Encodable { let ref: String; let sha: String }
private struct UpdateRef: Encodable { let sha: String; let force: Bool }
private struct CreateTree: Encodable { let base_tree: String; let tree: [NewTreeItem] }
private struct CreateCommit: Encodable { let message: String; let tree: String; let parents: [String] }
private struct CreatePull: Encodable { let title: String; let body: String; let head: String; let base: String }
private struct PullResponse: Decodable { let html_url: String }
private struct APIError: Decodable {
    let message: String
    let errors: [JSONValue]?
}

/// Each request uses the injected session's configuration (including URLProtocol mocks),
/// but owns its delegate so neither redirects nor ambient cookies/credentials can send a PAT elsewhere.
private final class BoundedGitHubRequest: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private static let maximumBytes = 16 * 1024 * 1024
    private let lock = NSLock()
    private var continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var response: HTTPURLResponse?
    private var data = Data()
    private var finished = false

    static func send(_ request: URLRequest, configuration: URLSessionConfiguration) async throws -> (Data, HTTPURLResponse) {
        let transport = BoundedGitHubRequest()
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                transport.start(request, configuration: configuration, continuation: continuation)
            }
        }, onCancel: { transport.finish(.failure(CancellationError())) })
    }

    private func start(_ request: URLRequest, configuration: URLSessionConfiguration,
                       continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>) {
        lock.lock()
        guard !finished else { lock.unlock(); continuation.resume(throwing: CancellationError()); return }
        self.continuation = continuation
        let config = configuration.copy() as! URLSessionConfiguration
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 60
        // Discard inherited authentication/cookies, retaining test configuration and unrelated headers.
        config.httpAdditionalHeaders = config.httpAdditionalHeaders?.filter { key, _ in
            !["authorization", "cookie", "proxy-authorization"].contains(String(describing: key).lowercased())
        }
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        self.session = session
        let task = session.dataTask(with: request)
        self.task = task
        lock.unlock()
        task.resume()
    }

    private func finish(_ result: Result<(Data, HTTPURLResponse), Error>) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        let task = self.task
        let session = self.session
        self.task = nil
        self.session = nil
        lock.unlock()
        task?.cancel()
        session?.invalidateAndCancel()
        continuation?.resume(with: result)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
        finish(.failure(GitHubClientError.invalidResponse("GitHub redirects are not allowed (HTTP \(response.statusCode)).")))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            finish(.failure(GitHubClientError.invalidResponse("GitHub did not return an HTTP response.")))
            return
        }
        guard !(300..<400).contains(http.statusCode), http.expectedContentLength <= Int64(Self.maximumBytes) else {
            completionHandler(.cancel)
            finish(.failure(GitHubClientError.invalidResponse("GitHub redirects and responses larger than 16 MiB are not allowed (HTTP \(http.statusCode)).")))
            return
        }
        self.response = http
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard self.data.count + data.count <= Self.maximumBytes else {
            finish(.failure(GitHubClientError.invalidResponse("GitHub response exceeds 16 MiB.")))
            return
        }
        self.data.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error = error { finish(.failure(error)); return }
        guard let response = response else {
            finish(.failure(GitHubClientError.invalidResponse("GitHub did not return an HTTP response.")))
            return
        }
        finish(.success((data, response)))
    }
}

private extension JSONValue {
    var description: String {
        switch self {
        case .string(let value): return value
        case .object(let value):
            return [value["resource"]?.stringValue, value["field"]?.stringValue, value["code"]?.stringValue, value["message"]?.stringValue].compactMap { $0 }.joined(separator: ": ")
        default: return "Request validation failed"
        }
    }
}
