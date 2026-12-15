import Foundation

/// A snapshot of everything the UI needs to draw one frame.
public struct MonitorState: Sendable, Equatable {
    public var projects: [Project]
    public var lastUpdate: Date?
    public var error: String?
    public var detailError: String? = nil
    public var isPolling: Bool
    public var unfilteredProjects: [Project]
    public var username: String?

    public init(
        projects: [Project] = [],
        lastUpdate: Date? = nil,
        error: String? = nil,
        isPolling: Bool = false,
        unfilteredProjects: [Project] = [],
        username: String? = nil
    ) {
        self.projects = projects
        self.lastUpdate = lastUpdate
        self.error = error
        self.isPolling = isPolling
        self.unfilteredProjects = unfilteredProjects
        self.username = username
    }

    public var pipelines: [Pipeline] {
        projects.flatMap(\.pipelineList)
    }

    public var activePipelines: [Pipeline] {
        pipelines.filter(\.isActive)
    }

    public var failedPipelines: [Pipeline] {
        pipelines.filter { $0.status == .failed }
    }

    public var hasActivePipeline: Bool {
        pipelines.contains(where: \.isActive)
    }

    /// Content changes drive the UI's animation independently of poll timestamps.
    public var signature: String {
        let body = pipelines.map(\.signature).joined(separator: ";")
        return "\(body)|err:\(error ?? "")"
    }
}

/// Adaptive polling engine.
public actor PipelineMonitor {
    public struct Cadence: Sendable {
        public var active: TimeInterval = 5
        public var idle: TimeInterval = 10
        public var suspended: TimeInterval = 60
        public var backoffBase: TimeInterval = 5
        public var backoffCeiling: TimeInterval = 300

        public init() {}
    }

    private let client: GitLabClient
    private let cadence: Cadence
    private var state = MonitorState()

    private var scheduledPoll: Task<Void, Never>?
    private var inFlight: Task<Void, Never>?
    private var generation = UUID()
    private var acceptsRefreshes = true
    private var isSuspended = false

    private var failureCount = 0
    private var retryDeadline: Date?
    private var serverRetryDeadline: Date?
    private var credentialsRejected = false

    private var continuations: [UUID: AsyncStream<MonitorState>.Continuation] = [:]
    private var lastEmitted = MonitorState()

    private var scope: PipelineScope = .all
    private var selectedGroups: Set<String> = []
    private var selectedProjects: Set<String> = []
    private var authorScope: PipelineAuthorScope = .everyone

    public init(client: GitLabClient, cadence: Cadence = Cadence()) {
        self.client = client
        self.cadence = cadence
    }

    deinit {
        scheduledPoll?.cancel()
        inFlight?.cancel()
        for continuation in continuations.values {
            continuation.finish()
        }
    }

    public func stateStream() -> AsyncStream<MonitorState> {
        AsyncStream { continuation in
            let id = UUID()
            continuations[id] = continuation
            continuation.yield(state)

            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeContinuation(id) }
            }
        }
    }

    private func removeContinuation(_ id: UUID) {
        continuations[id] = nil
    }

    public func currentState() -> MonitorState { state }

    public func start() {
        guard !state.isPolling else { return }
        acceptsRefreshes = true
        state.isPolling = true
        emitIfChanged()
        scheduleNextPoll()
    }

    public func stop() {
        acceptsRefreshes = false
        generation = UUID()
        scheduledPoll?.cancel()
        scheduledPoll = nil
        inFlight?.cancel()
        resetRetry()
        state = MonitorState()
        emitIfChanged()
    }

    /// Slow the automatic cadence while the screen is asleep.
    public func setSuspended(_ suspended: Bool) {
        guard isSuspended != suspended else { return }
        isSuspended = suspended
        scheduleNextPoll()
    }

    /// Apply filters using the identity verified for this monitor's client.
    public func setScope(
        _ scope: PipelineScope,
        groups: Set<String>,
        author: PipelineAuthorScope = .everyone,
        username _: String?,
        projects: Set<String> = []
    ) {
        self.scope = scope
        selectedGroups = groups
        selectedProjects = projects
        authorScope = author
        state.projects = filtered(state.unfilteredProjects, username: state.username)
        emitIfChanged()
    }

    /// Explicit refreshes retry rejected credentials and skip local backoff.
    public func refreshNow(explicit: Bool = true) async {
        guard acceptsRefreshes else { return }
        if let inFlight {
            await inFlight.value
            return
        }

        let now = Date()
        if let deadline = serverRetryDeadline, deadline > now { return }
        if !explicit {
            if credentialsRejected { return }
            if let deadline = retryDeadline, deadline > now { return }
        }

        scheduledPoll?.cancel()
        scheduledPoll = nil
        let requestGeneration = generation
        let task = Task<Void, Never> { [weak self] in
            await self?.performPoll(generation: requestGeneration)
        }
        inFlight = task
        await task.value
    }

    private func scheduleNextPoll() {
        scheduledPoll?.cancel()
        scheduledPoll = nil
        guard state.isPolling, inFlight == nil, !credentialsRejected else { return }

        let delay: TimeInterval
        if let retryDeadline {
            delay = max(0, retryDeadline.timeIntervalSinceNow)
        } else if state.lastUpdate == nil, state.error == nil {
            delay = 0
        } else if isSuspended {
            delay = cadence.suspended
        } else {
            delay = state.hasActivePipeline ? cadence.active : cadence.idle
        }

        scheduledPoll = Task { [weak self] in
            do {
                // Recheck long server delays periodically without risking a duration overflow.
                try await Task.sleep(for: .seconds(min(delay, 86_400)))
                try Task.checkCancellation()
            } catch {
                return
            }
            await self?.runScheduledPoll()
        }
    }

    private func runScheduledPoll() async {
        scheduledPoll = nil
        await refreshNow(explicit: false)
        if scheduledPoll == nil {
            scheduleNextPoll()
        }
    }

    private func performPoll(generation requestGeneration: UUID) async {
        defer {
            inFlight = nil
            scheduleNextPoll()
        }

        do {
            let username: String
            if let verified = state.username {
                username = verified
            } else {
                username = try await client.verifyToken()
                try Task.checkCancellation()
            }
            let previous = state.unfilteredProjects
            let summaries = try await client.fetchSummaries(previous: previous)
            try Task.checkCancellation()

            let now = Date()
            let visible = filtered(summaries, username: username)
                .flatMap(\.pipelineList).filter { $0.isVisible(at: now) }
            let previousRuns = Dictionary(previous.flatMap(\.pipelineList).map { ($0.id, $0) },
                                          uniquingKeysWith: { first, _ in first })
            let needDetails = visible.filter { pipeline in
                pipeline.isActive || previousRuns[pipeline.id]?.status != pipeline.status
                    || previousRuns[pipeline.id]?.jobs == nil
            }
            let updates: [String: Pipeline]
            var detailError: String?
            do {
                updates = try await client.fetchRuns(needDetails, includeJobs: true)
            } catch let error as GitLabError {
                // A server can restrict the fields available in job detail queries.
                // Keep showing fresh run summaries while respecting transport failures.
                switch error {
                case .graphQL, .decoding:
                    updates = [:]
                    detailError = error.localizedDescription
                default:
                    throw error
                }
            }
            guard requestGeneration == generation, !Task.isCancelled else { return }
            state.detailError = detailError

            let result = summaries.map { project in
                project.withPipelines(project.pipelineList.map { pipeline in
                    if let updated = updates[pipeline.id] { return updated }
                    if let cached = previousRuns[pipeline.id], cached.status == pipeline.status,
                       pipeline.status.isTerminal, cached.jobs != nil {
                        return pipeline.withDetails(from: cached)
                    }
                    return pipeline
                })
            }
            resetRetry()
            state.username = username
            state.unfilteredProjects = result
            state.projects = filtered(result, username: username)
            state.lastUpdate = Date()
            state.error = nil
        } catch {
            guard requestGeneration == generation, !Task.isCancelled else { return }
            recordFailure(error)
        }
        emitIfChanged()
    }

    private func resetRetry() {
        failureCount = 0
        retryDeadline = nil
        serverRetryDeadline = nil
        credentialsRejected = false
    }

    private func recordFailure(_ error: Error) {
        state.error = error.localizedDescription
        state.detailError = nil
        credentialsRejected = false
        let now = Date()
        let gitLabError = error as? GitLabError
        switch gitLabError {
        case .unauthorized, .noToken:
            resetRetry()
            credentialsRejected = true
            state.username = nil
            state.unfilteredProjects = []
            state.projects = []
            state.lastUpdate = nil
        case .rateLimited(let seconds?) where seconds > 0:
            failureCount += 1
            serverRetryDeadline = now.addingTimeInterval(seconds)
            retryDeadline = serverRetryDeadline
        default:
            serverRetryDeadline = nil
            failureCount += 1
            let delay = min(cadence.backoffBase * pow(2, Double(failureCount - 1)), cadence.backoffCeiling)
            retryDeadline = now.addingTimeInterval(delay)
        }
    }

    private func filtered(_ projects: [Project], username: String?) -> [Project] {
        let matchingProjects = projects.filter {
            scope.includes($0, groups: selectedGroups, projects: selectedProjects, username: username)
        }

        guard authorScope == .me else { return matchingProjects }
        guard let username else { return [] }
        return matchingProjects.compactMap { project in
            let runs = project.pipelineList.filter { $0.wasTriggered(by: username) }
            return runs.isEmpty ? nil : project.withPipelines(runs)
        }
    }

    private func emitIfChanged() {
        guard state != lastEmitted else { return }
        lastEmitted = state
        for continuation in continuations.values {
            continuation.yield(state)
        }
    }
}
