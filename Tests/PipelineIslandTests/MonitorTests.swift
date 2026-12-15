import Foundation
import Testing
@testable import PipelineIsland

@Test func filtersUseProjectMetadataAndVerifiedIdentity() async {
    let stub = MonitorStub { request, _ in
        if request.isSummary {
            return .data(["projects": page([
                project("dev/mine", namespace: "dev", runs: [run("1", author: "dev")]),
                project("team/sub/app", group: "team/sub", namespace: "team/sub",
                        runs: [run("2", author: "other")]),
                project("teamwork/app", group: "teamwork", runs: [run("3", author: "other")]),
            ])])
        }
        return reply(to: request)
    }
    let monitor = PipelineMonitor(client: stub.client)
    await monitor.refreshNow()
    let all = await monitor.currentState()
    #expect(all.username == "dev")
    #expect(all.projects.count == 3)
    #expect(all.pipelines.allSatisfy { !$0.projectPath.isEmpty })

    await monitor.setScope(.mine, groups: [], username: "stale")
    #expect(await monitor.currentState().projects.map(\.fullPath) == ["dev/mine"])
    await monitor.setScope(.groups, groups: ["team"], username: nil)
    #expect(await monitor.currentState().projects.map(\.fullPath) == ["team/sub/app"])
    await monitor.setScope(.projects, groups: [], username: nil, projects: ["teamwork/app"])
    #expect(await monitor.currentState().projects.map(\.fullPath) == ["teamwork/app"])
    await monitor.setScope(.all, groups: [], author: .me, username: "other")
    let authored = await monitor.currentState()
    #expect(authored.pipelines.map(\.iid) == ["1"])
    #expect(authored.unfilteredProjects.count == 3)
}

@Test func authorFilterWaitsForVerifiedIdentity() async {
    let stub = MonitorStub { _, _ in .data(["currentUser": NSNull()]) }
    let monitor = PipelineMonitor(client: stub.client)
    await monitor.setScope(.all, groups: [], author: .me, username: "stale")
    await monitor.refreshNow()
    let state = await monitor.currentState()
    #expect(state.username == nil)
    #expect(state.pipelines.isEmpty)
    #expect(stub.count("currentUser") == 1)
    #expect(stub.count("PipelineSummaries") == 0)
}

@Test func overlappingRefreshesShareOnePollAndStopClearsItsResult() async throws {
    let stub = MonitorStub { request, _ in
        if request.isSummary {
            Thread.sleep(forTimeInterval: 0.12)
            return .data(["projects": page([project("team/app", runs: [run("1")])])])
        }
        return reply(to: request)
    }
    let monitor = PipelineMonitor(client: stub.client)
    async let first: Void = monitor.refreshNow()
    try #require(await eventually { stub.count("PipelineSummaries") == 1 })
    async let second: Void = monitor.refreshNow()
    _ = await (first, second)
    #expect(stub.count("PipelineSummaries") == 1)

    async let next: Void = monitor.refreshNow()
    try #require(await eventually { stub.count("PipelineSummaries") == 2 })
    await monitor.stop()
    await next
    let stopped = await monitor.currentState()
    #expect(stopped == MonitorState())
}

@Test func rejectedCredentialsPauseUntilExplicitRetry() async throws {
    let stub = MonitorStub { request, count in
        if request.isSummary, count == 1 {
            return StubReply(status: 401)
        }
        return reply(to: request)
    }
    var cadence = PipelineMonitor.Cadence()
    cadence.idle = 0.02
    let monitor = PipelineMonitor(client: stub.client, cadence: cadence)
    await monitor.start()
    try #require(await eventually { await monitor.currentState().error != nil })
    await monitor.refreshNow(explicit: false)
    try await Task.sleep(for: .milliseconds(90))
    #expect(stub.count("PipelineSummaries") == 1)
    await monitor.refreshNow()
    let recovered = await monitor.currentState()
    await monitor.stop()
    #expect(recovered.error == nil)
    #expect(recovered.lastUpdate != nil)
    #expect(stub.count("currentUser") == 2)
}

@Test func serverRetryDeadlineOutlastsLocalBackoff() async throws {
    let stub = MonitorStub { request, count in
        if request.isSummary, count == 1 {
            return StubReply(status: 401)
        }
        if request.isSummary, count == 2 {
            return StubReply(status: 429, headers: ["Retry-After": "1"])
        }
        return reply(to: request)
    }
    var cadence = PipelineMonitor.Cadence()
    cadence.idle = 0.02
    cadence.backoffBase = 0.02
    let monitor = PipelineMonitor(client: stub.client, cadence: cadence)
    await monitor.start()
    try #require(await eventually { await monitor.currentState().error != nil })
    await monitor.refreshNow()
    #expect(await monitor.currentState().error?.contains("1s") == true)
    await monitor.refreshNow(explicit: false)
    await monitor.refreshNow()
    try await Task.sleep(for: .milliseconds(100))
    #expect(stub.count("PipelineSummaries") == 2)
    try #require(await eventually { await monitor.currentState().lastUpdate != nil })
    await monitor.stop()
    #expect(stub.count("PipelineSummaries") >= 3)
}

@Test func zeroRetryAfterUsesLocalBackoff() async throws {
    let stub = MonitorStub { request, count in
        if request.isSummary, count == 1 {
            return StubReply(status: 429, headers: ["Retry-After": "0"])
        }
        return reply(to: request)
    }
    var cadence = PipelineMonitor.Cadence()
    cadence.backoffBase = 0.25
    let monitor = PipelineMonitor(client: stub.client, cadence: cadence)
    await monitor.start()
    try #require(await eventually { await monitor.currentState().error != nil })
    #expect(await monitor.currentState().error?.contains("Backing off") == true)
    await monitor.refreshNow(explicit: false)
    #expect(stub.count("PipelineSummaries") == 1)
    try #require(await eventually { await monitor.currentState().lastUpdate != nil })
    await monitor.stop()
    #expect(stub.count("PipelineSummaries") == 2)
}

@Test func unchangedSuccessAndJobChangeBothReachObservers() async throws {
    let stub = MonitorStub { request, count in
        if request.isSummary {
            return .data(["projects": page([project("team/app", runs: [run("1")])])])
        }
        return reply(to: request, job: count == 1 ? "PENDING" : "FAILED")
    }
    let monitor = PipelineMonitor(client: stub.client)
    let stream = await monitor.stateStream()
    var updates = stream.makeAsyncIterator()
    _ = await updates.next()
    for _ in 0..<3 {
        await monitor.refreshNow()
    }
    await monitor.stop()
    var snapshots: [MonitorState] = []
    while let snapshot = await updates.next(), snapshot != MonitorState() {
        snapshots.append(snapshot)
    }
    try #require(snapshots.count == 3)
    let first = snapshots[0]
    let second = snapshots[1]
    let third = snapshots[2]
    let firstTime = try #require(first.lastUpdate)
    let secondTime = try #require(second.lastUpdate)
    let thirdTime = try #require(third.lastUpdate)
    #expect(first.pipelines.first?.jobList.first?.status == .pending)
    #expect(second.pipelines.first?.jobList.first?.status == .failed)
    #expect(first.signature != second.signature)
    #expect(second.signature == third.signature)
    #expect(firstTime < secondTime)
    #expect(secondTime < thirdTime)
}

@Test func pagesProjectsGroupsAndActiveRunsThenTracksCompletion() async throws {
    let stub = MonitorStub { request, count in
        if request.query.contains("MembershipProjects") {
            if request.variables["after"] == nil {
                return .data(["projects": page([project("team/app")], after: "more")])
            }
            return .data(["projects": page([project("other/app")])])
        }
        if request.query.contains("MembershipGroups") {
            let path = request.variables["after"] == nil ? "team" : "other"
            let cursor = path == "team" ? "more" : nil
            return .data(["currentUser": [
                "username": "dev",
                "groups": page([["fullPath": path, "name": path]], after: cursor),
            ]])
        }
        if request.query.contains("MoreActivePipelines") {
            return .data(["project": ["pipelines": page([run("1")])]])
        }
        if request.isSummary {
            if request.variables["after"] == nil {
                var busy = project("team/app", runs: [run("4"), run("3"), run("2")])
                if count == 1 {
                    busy["RUNNING"] = page([run("4"), run("3"), run("2")], after: "older")
                }
                return .data(["projects": page([busy], after: "more")])
            }
            let others = (5...7).map { project("team/app\($0)", runs: [run(String($0))]) }
            return .data(["projects": page(others)])
        }
        let completed = request.query.contains("TrackedPipelines")
            || (request.query.contains("PipelineDetails") && count > 2)
        return reply(to: request, completedRun: completed ? "1" : nil)
    }
    let projects = try await stub.client.fetchProjects()
    let groups = try await stub.client.fetchGroups()
    #expect(projects.map(\.fullPath) == ["team/app", "other/app"])
    #expect(groups.groups.map(\.fullPath) == ["team", "other"])

    let monitor = PipelineMonitor(client: stub.client)
    await monitor.refreshNow()
    let active = await monitor.currentState()
    try #require(active.error == nil)
    #expect(active.activePipelines.count == 7)
    #expect(active.pipelines.filter { $0.projectPath == "team/app" }.count == 4)
    #expect(stub.count("MoreActivePipelines") == 1)
    #expect(stub.count("PipelineDetails") == 2)

    await monitor.refreshNow()
    let completed = await monitor.currentState()
    #expect(completed.activePipelines.count == 6)
    #expect(completed.pipelines.first { $0.iid == "1" }?.status == .success)
    #expect(stub.count("TrackedPipelines") == 1)
}

private func eventually(_ condition: () async -> Bool) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(3)
    repeat {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    } while clock.now < deadline
    return false
}

private func page(_ nodes: [[String: Any]], after: String? = nil) -> [String: Any] {
    ["nodes": nodes, "pageInfo": ["hasNextPage": after != nil, "endCursor": (after as Any?) ?? NSNull()]]
}

private func project(_ path: String, group: String? = nil, namespace: String? = nil,
                     runs: [[String: Any]] = []) -> [String: Any] {
    var result: [String: Any] = ["fullPath": path, "pipelines": page(runs)]
    if let group { result["group"] = ["fullPath": group] }
    if let namespace { result["namespace"] = ["fullPath": namespace] }
    return result
}

private func run(_ iid: String, author: String = "dev", status: String = "RUNNING") -> [String: Any] {
    ["iid": iid, "status": status, "user": ["username": author]]
}

private func reply(
    to request: StubRequest, job: String = "PENDING", completedRun: String? = nil
) -> StubReply {
    if request.isSummary {
        return .data(["projects": page([])])
    }
    if request.query.contains("PipelineDetails") || request.query.contains("TrackedPipelines") {
        var payload: [String: Any] = [:]
        for (key, iid) in request.variables where key.hasPrefix("iid") {
            let completed = iid == completedRun
            var pipeline = run(iid, author: iid == "1" ? "dev" : "other",
                               status: completed ? "SUCCESS" : "RUNNING")
            if completed {
                pipeline["finishedAt"] = ISO8601DateFormatter().string(from: Date())
            }
            pipeline["jobs"] = page([["name": "build", "status": job]])
            payload["run" + key.dropFirst(3)] = ["pipeline": pipeline]
        }
        return .data(payload)
    }
    return .data(["currentUser": ["username": "dev"]])
}

private struct StubReply: Sendable {
    var status = 200
    var headers: [String: String] = [:]
    var body = Data()

    static func data(_ payload: [String: Any]) -> Self {
        Self(body: try! JSONSerialization.data(withJSONObject: ["data": payload]))
    }
}

private struct StubRequest: Sendable {
    let query: String
    let variables: [String: String]

    var isSummary: Bool { query.contains("PipelineSummaries") }

    var operation: String {
        String(query.split(whereSeparator: { $0 == " " || $0 == "(" })[1])
    }
}

private final class MonitorStub: @unchecked Sendable {
    private let host = "\(UUID().uuidString.lowercased()).invalid"
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    private let handler: @Sendable (StubRequest, Int) -> StubReply
    let client: GitLabClient

    init(handler: @escaping @Sendable (StubRequest, Int) -> StubReply) {
        self.handler = handler
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MonitorURLProtocol.self]
        client = GitLabClient(
            endpoint: URL(string: "https://\(host)/api/graphql")!,
            session: URLSession(configuration: config),
            tokenProvider: { "test-token" }
        )
        MonitorURLProtocol.register(self, host: host)
    }

    deinit {
        MonitorURLProtocol.unregister(host)
    }

    func count(_ operation: String) -> Int {
        let key = operation == "currentUser" ? "{" : operation
        return lock.withLock { counts[key, default: 0] }
    }

    func response(to request: StubRequest) -> StubReply {
        let count = lock.withLock {
            counts[request.operation, default: 0] += 1
            return counts[request.operation, default: 0]
        }
        return handler(request, count)
    }
}

private final class MonitorURLProtocol: URLProtocol, @unchecked Sendable {
    private struct WeakStub {
        weak var value: MonitorStub?
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var stubs: [String: WeakStub] = [:]

    static func register(_ stub: MonitorStub, host: String) {
        lock.withLock { stubs[host] = WeakStub(value: stub) }
    }

    static func unregister(_ host: String) {
        lock.withLock { stubs[host] = nil }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host,
              let stub = Self.lock.withLock({ Self.stubs[host]?.value }),
              let body = requestBody(),
              let payload = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let query = payload["query"] as? String else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let variables = (payload["variables"] as? [String: Any] ?? [:]).compactMapValues { $0 as? String }
        let reply = stub.response(to: StubRequest(query: query, variables: variables))
        let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: nil,
                                       headerFields: reply.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private func requestBody() -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

@Test func detailFailureKeepsTheLatestSummary() async {
    let stub = MonitorStub { request, _ in
        if request.isSummary {
            return .data(["projects": page([project("team/app", runs: [run("1")])])])
        }
        if request.query.contains("PipelineDetails") {
            return StubReply(body: Data(#"{"errors":[{"message":"Query exceeds limit"}]}"#.utf8))
        }
        return reply(to: request)
    }
    let monitor = PipelineMonitor(client: stub.client)
    await monitor.refreshNow()
    let state = await monitor.currentState()
    #expect(state.pipelines.first?.status == .running)
    #expect(state.error == nil)
    #expect(state.detailError?.contains("limit") == true)
}

@Test func transitionalStatusesKeepExistingRunsTracked() {
    for status in [PipelineStatus.canceling, .waitingForCallback] {
        #expect(Pipeline(iid: "1", status: status).requiresFollowUp)
    }
    #expect(!Pipeline(iid: "1", status: .canceled).requiresFollowUp)
}
