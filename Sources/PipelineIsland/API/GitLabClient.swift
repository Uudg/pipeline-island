import Foundation

/// Errors surfaced to the UI. Never carries the token.
public enum GitLabError: Error, LocalizedError, Sendable, Equatable {
    case noToken
    case unauthorized
    case rateLimited(retryAfter: TimeInterval?)
    case serverError(status: Int)
    case network(String)
    case decoding(String)
    case graphQL([String])

    public var errorDescription: String? {
        switch self {
        case .noToken:
            return "No GitLab token. Add a read_api personal access token in Settings."
        case .unauthorized:
            return "Token rejected by GitLab. Check that it is valid and has read_api scope."
        case .rateLimited(let retryAfter):
            if let retryAfter, retryAfter > 0 {
                return "Rate limited by GitLab. Retrying in \(String(format: "%.0f", ceil(retryAfter)))s."
            }
            return "Rate limited by GitLab. Backing off."
        case .serverError(let status):
            return "GitLab returned HTTP \(status)."
        case .network(let message):
            return "Network error: \(message)"
        case .decoding(let message):
            return "Could not read GitLab's response: \(message)"
        case .graphQL(let messages):
            return "GitLab GraphQL error: \(messages.joined(separator: "; "))"
        }
    }

    /// Transient failures that deserve exponential backoff rather than a hard stop.
    public var isRetryable: Bool {
        switch self {
        case .rateLimited, .serverError, .network:
            return true
        case .noToken, .unauthorized, .decoding, .graphQL:
            return false
        }
    }
}

/// Talks to GitLab's GraphQL endpoint over URLSession. No `glab`, no subprocess.
public actor GitLabClient {
    private static let projectFields = "fullPath group { fullPath } namespace { fullPath }"
    private static let pageInfo = "pageInfo { hasNextPage endCursor }"
    private static let pipelineFields = """
    iid path status ref source duration startedAt finishedAt
    user { username name }
    """

    private static var summaryFragment: String {
        "fragment PipelineSummary on Pipeline { \(pipelineFields) }"
    }

    private static let activeStatuses = PipelineStatus.allCases.filter(\.isActive)

    private static let projectsQuery = """
    query MembershipProjects($after: String) {
      projects(membership: true, first: 100, after: $after) {
        \(pageInfo)
        nodes { \(projectFields) }
      }
    }
    """

    private static let pipelinesQuery = """
    query PipelineSummaries($after: String) {
      projects(membership: true, first: 50, after: $after) {
        \(pageInfo)
        nodes {
          \(projectFields)
          pipelines(first: 3) { nodes { ...PipelineSummary } }
          \(activeStatuses.map { status in
              "\(status.rawValue): pipelines(status: \(status.rawValue), first: 3) { \(pageInfo) nodes { ...PipelineSummary } }"
          }.joined(separator: "\n"))
        }
      }
    }
    \(summaryFragment)
    """

    private static let groupsQuery = """
    query MembershipGroups($after: String) {
      currentUser {
        username
        groups(first: 100, after: $after) {
          \(pageInfo)
          nodes { fullPath name projectsCount }
        }
      }
    }
    """

    private let endpoint: URL
    private let session: URLSession
    private let tokenProvider: @Sendable () -> String?

    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let raw = try decoder.singleValueContainer().decode(String.self)
            if let date = GitLabDate.parse(raw) { return date }
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath,
                      debugDescription: "Unrecognized date format: \(raw)")
            )
        }
        return decoder
    }()

    public init(
        endpoint: URL,
        session: URLSession = .shared,
        tokenProvider: @escaping @Sendable () -> String?
    ) {
        self.endpoint = endpoint
        self.session = session
        self.tokenProvider = tokenProvider
    }

    /// Fetch all project metadata for the Settings picker.
    public func fetchProjects() async throws -> [Project] {
        try await collectPages { after in
            let payload: ProjectsPayload = try await perform(
                query: Self.projectsQuery, variables: cursorVariables(after)
            )
            return payload.projects
        }
    }

    /// Fetch membership projects' recent and active pipelines.
    public func fetchPipelines() async throws -> [Project] {
        let projects = try await fetchSummaries(previous: [])
        let visible = projects.flatMap(\.pipelineList).filter { $0.isVisible(at: Date()) }
        let details = try await fetchRuns(visible, includeJobs: true)
        return projects.map { project in
            project.withPipelines(project.pipelineList.map { details[$0.id] ?? $0 })
        }
    }

    /// Fetch recent runs and all active runs, including ones behind recent pushes.
    func fetchSummaries(previous: [Project]) async throws -> [Project] {
        let projects: [ProjectPoll] = try await collectPages { after in
            let payload: ProjectPollPayload = try await perform(
                query: Self.pipelinesQuery, variables: cursorVariables(after)
            )
            return payload.projects
        }

        let previousRuns = Dictionary(previous.map { ($0.id, $0.pipelineList) },
                                      uniquingKeysWith: { first, _ in first })
        var summaries: [Project] = []
        var missing: [Pipeline] = []
        var seenProjects: Set<String> = []
        for project in projects where seenProjects.insert(project.fullPath).inserted {
            let activeConnections = project.active
            var runs = project.pipelines?.nodes ?? []
            for status in Self.activeStatuses {
                let active = try await collectPages(first: activeConnections[status]) { after in
                    let payload: PipelinePagePayload = try await perform(
                        query: Self.activePageQuery,
                        variables: ["path": project.fullPath, "status": status.rawValue, "after": after]
                    )
                    return payload.project?.pipelines
                }
                runs.append(contentsOf: active)
            }

            var seen: Set<String> = []
            runs = runs.filter { seen.insert($0.iid).inserted }
            for run in previousRuns[project.fullPath] ?? [] where !seen.contains(run.iid) {
                if run.requiresFollowUp {
                    missing.append(run)
                } else if run.isVisible(at: Date()) {
                    runs.append(run)
                }
            }

            let metadata = Project(fullPath: project.fullPath, pipelines: nil,
                                   group: project.group, namespace: project.namespace)
            summaries.append(metadata.withPipelines(runs))
        }

        // A previously active run can finish after newer pushes fill the recent window.
        let completed = try await fetchRuns(missing, includeJobs: false)
        let completionsByProject = Dictionary(grouping: completed.values, by: \.projectPath)
        return summaries.compactMap { project in
            let extra = (completionsByProject[project.fullPath] ?? [])
                .sorted { $0.iid.compare($1.iid, options: .numeric) == .orderedDescending }
            let runs = project.pipelineList + extra
            return runs.isEmpty ? nil : project.withPipelines(runs)
        }
    }

    private static let activePageQuery = """
    query MoreActivePipelines($path: ID!, $status: PipelineStatusEnum!, $after: String) {
      project(fullPath: $path) {
        pipelines(status: $status, first: 100, after: $after) {
          \(pageInfo)
          nodes { ...PipelineSummary }
        }
      }
    }
    \(summaryFragment)
    """

    /// Batch detail lookups without fetching jobs for hidden or expired runs.
    func fetchRuns(_ pipelines: [Pipeline], includeJobs: Bool) async throws -> [String: Pipeline] {
        var result: [String: Pipeline] = [:]
        // Ten detail aliases cost 260 on GitLab.com. Leave room below the query limit.
        let batchSize = includeJobs ? 6 : 10
        for offset in stride(from: 0, to: pipelines.count, by: batchSize) {
            let batch = pipelines[offset..<min(offset + batchSize, pipelines.count)]
            var variables: [String: Any] = [:]
            var declarations: [String] = []
            var fields: [String] = []
            for (index, run) in batch.enumerated() {
                let path = "path\(index)"
                let iid = "iid\(index)"
                variables[path] = run.projectPath
                variables[iid] = run.iid
                declarations.append("$\(path): ID!, $\(iid): ID!")
                fields.append("run\(index): project(fullPath: $\(path)) { pipeline(iid: $\(iid)) { ...RunFields } }")
            }
            let detailFields = includeJobs ? """
              detailedStatus { text }
              stages { nodes { name status } }
              jobs { nodes { name status stage { name } } }
              """ : ""
            let operation = includeJobs ? "PipelineDetails" : "TrackedPipelines"
            let query = """
            query \(operation)(\(declarations.joined(separator: ", "))) {
              \(fields.joined(separator: "\n"))
            }
            fragment RunFields on Pipeline { \(Self.pipelineFields) \(detailFields) }
            """
            let payload: [String: RunPayload?] = try await perform(query: query, variables: variables)
            for (index, run) in batch.enumerated() {
                if var resolved = payload["run\(index)", default: nil]?.pipeline {
                    resolved.projectPath = run.projectPath
                    result[run.id] = resolved
                }
            }
        }
        return result
    }

    /// The user's groups plus their username, for Settings.
    public func fetchGroups() async throws -> (username: String, groups: [GitLabGroup]) {
        let first = try await fetchGroupsPage(after: nil)
        let groups = try await collectPages(first: first.groups) { after in
            try await fetchGroupsPage(after: after).groups
        }
        return (first.username, groups)
    }

    private func fetchGroupsPage(after: String?) async throws -> CurrentUserGroupsPayload.User {
        let payload: CurrentUserGroupsPayload = try await perform(
            query: Self.groupsQuery, variables: cursorVariables(after)
        )
        guard let user = payload.currentUser else { throw GitLabError.unauthorized }
        return user
    }

    private func collectPages<T: Codable & Sendable>(
        _ fetch: (String?) async throws -> Connection<T>?
    ) async throws -> [T] {
        try await collectPages(first: fetch(nil), fetch)
    }

    private func collectPages<T: Codable & Sendable>(
        first: Connection<T>?,
        _ fetch: (String) async throws -> Connection<T>?
    ) async throws -> [T] {
        var page = first
        var nodes = first?.nodes ?? []
        var seen: Set<String> = []
        while let info = page?.pageInfo, info.hasNextPage {
            guard let cursor = info.endCursor, !cursor.isEmpty, seen.insert(cursor).inserted else {
                throw GitLabError.decoding("Invalid pagination cursor.")
            }
            page = try await fetch(cursor)
            nodes.append(contentsOf: page?.nodes ?? [])
        }
        return nodes
    }

    private func cursorVariables(_ after: String?) -> [String: Any] {
        ["after": after ?? NSNull()]
    }

    /// Cheap auth probe for Settings — validates the token without a full poll.
    public func verifyToken() async throws -> String {
        struct CurrentUserPayload: Codable, Sendable {
            struct User: Codable, Sendable { let username: String }
            let currentUser: User?
        }

        let payload: CurrentUserPayload = try await perform(
            query: "query { currentUser { username } }"
        )
        guard let username = payload.currentUser?.username else {
            throw GitLabError.unauthorized
        }
        return username
    }

    // MARK: - Transport

    private func perform<T: Codable & Sendable>(
        query: String, variables: [String: Any] = [:]
    ) async throws -> T {
        try Task.checkCancellation()
        guard let token = tokenProvider(), !token.isEmpty else {
            throw GitLabError.noToken
        }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 20
        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: ["query": query, "variables": variables])
        } catch {
            throw GitLabError.decoding("Could not encode query: \(error.localizedDescription)")
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request, delegate: RejectRedirects())
        } catch {
            try Task.checkCancellation()
            throw GitLabError.network(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw GitLabError.network("Non-HTTP response.")
        }

        switch http.statusCode {
        case 200:
            break
        case 401, 403:
            throw GitLabError.unauthorized
        case 429:
            let retryAfter = http.value(forHTTPHeaderField: "Retry-After")
                .flatMap(Self.retryDelay)
            throw GitLabError.rateLimited(retryAfter: retryAfter)
        case 500...599:
            throw GitLabError.serverError(status: http.statusCode)
        default:
            throw GitLabError.serverError(status: http.statusCode)
        }

        let envelope: GraphQLResponse<T>
        do {
            envelope = try decoder.decode(GraphQLResponse<T>.self, from: data)
        } catch let DecodingError.keyNotFound(key, context) {
            throw GitLabError.decoding("missing \(key.stringValue) at \(Self.path(context))")
        } catch let DecodingError.valueNotFound(_, context) {
            throw GitLabError.decoding("null value at \(Self.path(context))")
        } catch let DecodingError.typeMismatch(_, context) {
            throw GitLabError.decoding("unexpected type at \(Self.path(context))")
        } catch {
            throw GitLabError.decoding(error.localizedDescription)
        }

        // GitLab returns HTTP 200 with an `errors` array for query-level problems.
        if let errors = envelope.errors, !errors.isEmpty {
            let messages = errors.map { $0.message.replacingOccurrences(of: token, with: "[redacted]") }
            if messages.contains(where: {
                $0.localizedCaseInsensitiveContains("authenticate")
                    || $0.localizedCaseInsensitiveContains("unauthorized")
            }) {
                throw GitLabError.unauthorized
            }
            throw GitLabError.graphQL(messages)
        }

        guard let payload = envelope.data else {
            throw GitLabError.decoding("Response contained no data.")
        }
        return payload
    }
}

extension GitLabClient {
    private static func retryDelay(_ value: String) -> TimeInterval? {
        let header = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let seconds = TimeInterval(header), seconds.isFinite, seconds >= 0 {
            return seconds
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter.date(from: header).map { max(0, $0.timeIntervalSinceNow) }
    }

    static func path(_ context: DecodingError.Context) -> String {
        context.codingPath.map { $0.intValue.map(String.init) ?? $0.stringValue }
            .joined(separator: ".")
    }
}

/// Keep credentials at the configured API endpoint, including for redirects.
private final class RejectRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

private struct ProjectPollPayload: Codable, Sendable {
    let projects: Connection<ProjectPoll>?
}

private struct ProjectPoll: Codable, Sendable {
    let fullPath: String
    let group: Project.GroupRef?
    let namespace: Project.NamespaceRef?
    let pipelines: Connection<Pipeline>?
    let created: Connection<Pipeline>?
    let waitingForResource: Connection<Pipeline>?
    let preparing: Connection<Pipeline>?
    let pending: Connection<Pipeline>?
    let running: Connection<Pipeline>?

    var active: [PipelineStatus: Connection<Pipeline>] {
        [
            .created: created,
            .waitingForResource: waitingForResource,
            .preparing: preparing,
            .pending: pending,
            .running: running,
        ].compactMapValues { $0 }
    }

    private enum CodingKeys: String, CodingKey {
        case fullPath, group, namespace, pipelines
        case created = "CREATED"
        case waitingForResource = "WAITING_FOR_RESOURCE"
        case preparing = "PREPARING"
        case pending = "PENDING"
        case running = "RUNNING"
    }
}

private struct PipelinePagePayload: Codable, Sendable {
    struct Page: Codable, Sendable {
        let pipelines: Connection<Pipeline>?
    }
    let project: Page?
}

private struct RunPayload: Codable, Sendable {
    let pipeline: Pipeline?
}

// MARK: - Date parsing

/// GitLab timestamps arrive as ISO-8601, sometimes with fractional seconds.
enum GitLabDate {
    static func parse(_ raw: String) -> Date? {
        let formatter = ISO8601DateFormatter()

        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: raw) { return date }

        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: raw)
    }
}
