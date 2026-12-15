import Foundation

// MARK: - Status

/// Pipeline / stage / job status as returned by the GitLab GraphQL API.
public enum PipelineStatus: String, Codable, Sendable, CaseIterable {
    case created = "CREATED"
    case waitingForCallback = "WAITING_FOR_CALLBACK"
    case waitingForResource = "WAITING_FOR_RESOURCE"
    case preparing = "PREPARING"
    case pending = "PENDING"
    case running = "RUNNING"
    case success = "SUCCESS"
    case failed = "FAILED"
    case canceling = "CANCELING"
    case canceled = "CANCELED"
    case skipped = "SKIPPED"
    case manual = "MANUAL"
    case scheduled = "SCHEDULED"
    case unknown = "UNKNOWN"

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        // Permission-limited tokens (Guest) can get `null` statuses back.
        guard !container.decodeNil() else { self = .unknown; return }
        let raw = try container.decode(String.self)
        self = PipelineStatus(rawValue: raw.uppercased()) ?? .unknown
    }

    /// Active means "this pipeline is going somewhere" — poll fast.
    public var isActive: Bool {
        switch self {
        case .created, .pending, .running, .waitingForResource, .preparing:
            return true
        case .success, .failed, .canceling, .waitingForCallback, .canceled, .skipped, .manual,
             .scheduled, .unknown:
            return false
        }
    }

    /// A finished pipeline that will not change again.
    public var isTerminal: Bool {
        switch self {
        case .success, .failed, .canceled, .skipped:
            return true
        default:
            return false
        }
    }
}

// MARK: - Domain models

public struct Job: Codable, Sendable, Hashable, Identifiable {
    public struct StageRef: Codable, Sendable, Hashable {
        public let name: String
    }

    public let name: String
    public let status: PipelineStatus
    public let stage: StageRef?

    public var id: String { "\(stage?.name ?? "")/\(name)" }
    public var stageName: String? { stage?.name }
}

public struct Stage: Codable, Sendable, Hashable, Identifiable {
    public let name: String
    public let status: PipelineStatus

    public var id: String { name }
}

public struct Pipeline: Codable, Sendable, Hashable, Identifiable {
    public struct DetailedStatus: Codable, Sendable, Hashable {
        public let text: String?
    }

    /// GitLab returns `iid` as a string in GraphQL — keep it a string.
    public let iid: String
    /// Server-supplied path, e.g. `/acme/web-app/-/pipelines/2783269154`.
    ///
    /// Load-bearing: GitLab's pipeline URLs use the pipeline's **global id**, not
    /// its `iid`. Building a URL from `iid` yields a 404 (measured: iid 438 vs id
    /// 2783269154). Always prefer this value; the `iid` fallback in `webURL()`
    /// exists only for fixtures that predate this field.
    public let path: String?
    public let status: PipelineStatus
    public let ref: String?
    public let source: String?
    public let duration: Int?
    public let startedAt: Date?
    public let finishedAt: Date?
    public private(set) var detailedStatus: DetailedStatus?
    public private(set) var stages: Connection<Stage>?
    public private(set) var jobs: Connection<Job>?
    /// Who triggered this run. Nil for schedules and some system triggers.
    public let user: UserRef?

    public init(
        iid: String,
        path: String? = nil,
        status: PipelineStatus,
        ref: String? = nil,
        source: String? = nil,
        duration: Int? = nil,
        startedAt: Date? = nil,
        finishedAt: Date? = nil,
        detailedStatus: DetailedStatus? = nil,
        stages: Connection<Stage>? = nil,
        jobs: Connection<Job>? = nil,
        user: UserRef? = nil,
        projectPath: String = ""
    ) {
        self.iid = iid
        self.path = path
        self.status = status
        self.ref = ref
        self.source = source
        self.duration = duration
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.detailedStatus = detailedStatus
        self.stages = stages
        self.jobs = jobs
        self.user = user
        self.projectPath = projectPath
    }

    /// Stamped by `GitLabClient` after decoding: GraphQL nests pipelines under the project.
    public var projectPath: String = ""

    public var id: String { "\(projectPath)#\(iid)" }

    private enum CodingKeys: String, CodingKey {
        case iid, path, status, ref, source, duration, startedAt, finishedAt
        case detailedStatus, stages, jobs, user
    }

    /// True when this run was triggered by `username`.
    public func wasTriggered(by username: String) -> Bool {
        user?.username == username
    }

    public var stageList: [Stage] { stages?.nodes ?? [] }
    public var jobList: [Job] { jobs?.nodes ?? [] }
    public var isActive: Bool { status.isActive }
    // Some newer server states cannot be requested as filters on older instances.
    var requiresFollowUp: Bool { isActive || status == .canceling || status == .waitingForCallback }

    public var runningJobs: [Job] { jobList.filter { $0.status == .running } }
    public var failedJobs: [Job] { jobList.filter { $0.status == .failed } }

    /// Stable identity for one pipeline run.
    public var identity: String { "\(projectPath)#\(iid)" }

    /// Jobs grouped by stage, in the pipeline's own stage order.
    public var jobsByStage: [(stage: Stage, jobs: [Job])] {
        let grouped = Dictionary(grouping: jobList) { $0.stageName ?? "" }
        var result = stageList.map { stage in
            (stage: stage, jobs: grouped[stage.name] ?? [])
        }
        // Any job referencing a stage the stages list didn't include.
        let known = Set(stageList.map(\.name))
        for (name, jobs) in grouped where !name.isEmpty && !known.contains(name) {
            result.append((stage: Stage(name: name, status: jobs.first?.status ?? .created), jobs: jobs))
        }
        return result
    }

    /// Seconds since the pipeline started, for live elapsed display while `duration` is still nil.
    public var elapsed: TimeInterval? {
        if let duration { return TimeInterval(duration) }
        guard let startedAt else { return nil }
        return Date().timeIntervalSince(startedAt)
    }

    /// The GitLab path contains a global ID. A local iid cannot replace it.
    public func webURL(host: String) -> URL? {
        guard let origin = GitLabHost(host)?.origin, let path,
              path.hasPrefix("/"), !path.hasPrefix("//") else { return nil }
        return URL(string: origin + path)
    }

    /// Change signature for animating pipeline content.
    public var signature: String {
        String(hashValue)
    }

    func isVisible(at date: Date) -> Bool {
        if isActive { return true }
        guard let finishedAt else { return false }
        let linger: TimeInterval = status == .failed ? 600 : 30
        return date.timeIntervalSince(finishedAt) < linger
    }

    func withDetails(from previous: Pipeline) -> Pipeline {
        var result = self
        result.detailedStatus = previous.detailedStatus
        result.stages = previous.stages
        result.jobs = previous.jobs
        return result
    }
}

/// The user who triggered a pipeline.
public struct UserRef: Codable, Sendable, Hashable {
    public let username: String
    public let name: String?

    public init(username: String, name: String? = nil) {
        self.username = username
        self.name = name
    }
}

public struct Project: Codable, Sendable, Hashable, Identifiable {
    /// Owning group, or nil for a project in a personal namespace.
    public struct GroupRef: Codable, Sendable, Hashable {
        public let fullPath: String
        public init(fullPath: String) { self.fullPath = fullPath }
    }
    /// Owning namespace — a group path OR a user's personal namespace.
    public struct NamespaceRef: Codable, Sendable, Hashable {
        public let fullPath: String
        public init(fullPath: String) { self.fullPath = fullPath }
    }

    public let fullPath: String
    public let pipelines: Connection<Pipeline>?
    public let group: GroupRef?
    public let namespace: NamespaceRef?

    public init(
        fullPath: String,
        pipelines: Connection<Pipeline>?,
        group: GroupRef? = nil,
        namespace: NamespaceRef? = nil
    ) {
        self.fullPath = fullPath
        self.pipelines = pipelines
        self.group = group
        self.namespace = namespace
    }

    public var id: String { fullPath }
    public var pipelineList: [Pipeline] { pipelines?.nodes ?? [] }

    /// Group path when the project belongs to a group, else nil.
    public var groupPath: String? { group?.fullPath }

    /// True when this project lives in `username`'s personal namespace.
    public func isPersonal(of username: String) -> Bool {
        group == nil && namespace?.fullPath == username
    }

    func withPipelines(_ pipelines: [Pipeline]) -> Project {
        Project(
            fullPath: fullPath,
            pipelines: Connection(nodes: pipelines.map { pipeline in
                var stamped = pipeline
                stamped.projectPath = fullPath
                return stamped
            }),
            group: group,
            namespace: namespace
        )
    }

    /// Last path component — what the island pill shows.
    public var shortName: String {
        fullPath.split(separator: "/").last.map(String.init) ?? fullPath
    }
}

// MARK: - GraphQL envelope

/// Generic `{ nodes: [...] }` wrapper used everywhere in GitLab's GraphQL schema.
public struct Connection<T: Codable & Sendable>: Codable, Sendable {
    public let nodes: [T]
    let pageInfo: PageInfo?

    public init(nodes: [T]) {
        self.nodes = nodes
        self.pageInfo = nil
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // `nodes` — and individual entries — can come back null on
        // permission-limited connections. Drop entries that don't decode.
        let raw = try container.decodeIfPresent([Lenient<T>].self, forKey: .nodes) ?? []
        self.nodes = raw.compactMap(\.value)
        self.pageInfo = try container.decodeIfPresent(PageInfo.self, forKey: .pageInfo)
    }

    private enum CodingKeys: String, CodingKey { case nodes, pageInfo }
}

extension Connection: Hashable where T: Hashable {}
extension Connection: Equatable where T: Equatable {}

struct PageInfo: Codable, Sendable, Hashable {
    let hasNextPage: Bool
    let endCursor: String?
}

/// Decodes `T`, or nil when the element is null or malformed.
struct Lenient<T: Decodable>: Decodable {
    let value: T?

    init(from decoder: any Decoder) throws {
        value = try? decoder.singleValueContainer().decode(T.self)
    }
}

/// Top-level GraphQL response: `{ "data": ..., "errors": [...] }`.
public struct GraphQLResponse<T: Codable & Sendable>: Codable, Sendable {
    public struct GraphQLError: Codable, Sendable {
        public let message: String
    }

    public let data: T?
    public let errors: [GraphQLError]?
}

/// The `data` payload of the project-centric pipeline query.
public struct ProjectsPayload: Codable, Sendable {
    public let projects: Connection<Project>?
}

/// Payload for the groups query used by Settings.
public struct CurrentUserGroupsPayload: Codable, Sendable {
    public struct User: Codable, Sendable {
        public let username: String
        public let groups: Connection<GitLabGroup>?
    }
    public let currentUser: User?
}
