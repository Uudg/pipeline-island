import Foundation
import Testing
@testable import PipelineIsland

@Test
func gitLabOriginsNormalizeBeforeCredentialLookup() throws {
    let host = try #require(GitLabHost(" HTTPS://GITLAB.EXAMPLE:00443/ "))
    #expect(host == GitLabHost("gitlab.example"))
    #expect(host.origin == "https://gitlab.example")
    #expect(host.endpoint.absoluteString == "https://gitlab.example/api/graphql")
    #expect(host != GitLabHost("gitlab.example:8443"))
    #expect(GitLabHost("gitlab.example:08443")?.endpoint.absoluteString == "https://gitlab.example:8443/api/graphql")
    #expect(GitLabHost("[0:0:0:0:0:0:0:1]:8443") == GitLabHost("[::1]:8443"))
}

@Test(arguments: [
    "", "http://gitlab.example", "//gitlab.example", "https://gitlab.example/group",
    "https://gitlab.example?query", "https://gitlab.example#", "https://user@gitlab.example",
    "https://@gitlab.example", "https://gitlab.example:0", "https://gitlab.example:65536",
    "https://gitlab.example:", "https://gitlab.example:99999999999999999999",
    "https://gitlab.example/%2f", "https://gitlab..example", "https://[invalid]",
    "https://git lab.example", "https://gitlab.example\\other.example",
])
func gitLabOriginsRejectInvalidInput(_ input: String) {
    #expect(GitLabHost(input) == nil)
}

@Test @MainActor
func browserHostFollowsCurrentAPIHostAfterClearingOverride() throws {
    let suite = "CredentialTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let preferences = Preferences(defaults: defaults)
    preferences.host = "https://api.example"
    #expect(preferences.webHost == "https://api.example")
    preferences.webHostOverride = "https://web.example"
    preferences.host = "https://other.example"
    #expect(preferences.webHost == "https://web.example")
    preferences.webHostOverride = "  "
    #expect(preferences.webHost == "https://other.example")
    #expect(Preferences(defaults: defaults).webHost == "https://other.example")
}

@Test @MainActor
func accountSessionKeepsCredentialsScopedThroughVerificationRefreshAndRelaunch() async throws {
    let first = try #require(GitLabHost("alpha.example"))
    let second = try #require(GitLabHost("beta.example:8443"))
    let suite = "CredentialTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let preferences = Preferences(defaults: defaults)
    preferences.host = first.origin
    let credentials = TestCredentials()
    let storage = AccountSession.Storage(
        load: { credentials.load($0) },
        save: { credentials.save($0, for: $1) },
        remove: { credentials.remove($0) },
        legacy: { credentials.readLegacy() },
        retireLegacy: { credentials.retireLegacy() }
    )
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [AccountTestProtocol.self]
    let transport = URLSession(configuration: configuration)
    defer { transport.invalidateAndCancel() }
    let account = AccountSession(preferences: preferences, storage: storage, session: transport)

    await account.restore()
    #expect(account.client == nil)
    #expect(credentials.legacyReads == 0)
    #expect(AccountTestProtocol.history.requests.isEmpty)

    #expect(await account.connect(host: first, webHost: nil, source: .legacy))
    #expect(credentials.legacyReads == 1)
    #expect(credentials.load(first) == "alpha-test-token")
    #expect(credentials.legacyToken == nil)
    let firstClient = try #require(account.client)
    let projects = try await firstClient.fetchProjects()
    #expect(projects.isEmpty)

    preferences.scope = .projects
    preferences.selectedProjects = ["alpha/one"]
    preferences.selectedGroups = ["alpha"]
    preferences.authorScope = .me
    preferences.webHostOverride = "https://web.alpha.example"

    #expect(await account.connect(host: second, webHost: nil, source: .pasted("beta-test-token")))
    #expect(preferences.username == "beta")
    #expect(preferences.selectedProjects.isEmpty)
    #expect(preferences.selectedGroups.isEmpty)
    #expect(preferences.scope == .all)
    #expect(preferences.authorScope == .everyone)
    #expect(preferences.webHost == second.origin)

    let relaunched = AccountSession(
        preferences: Preferences(defaults: defaults), storage: storage, session: transport
    )
    await relaunched.restore()
    let secondClient = try #require(relaunched.client)
    #expect(try await secondClient.verifyToken() == "beta")
    #expect(await relaunched.connect(host: first, webHost: nil, source: .saved))
    #expect(AccountTestProtocol.history.requests == [first.endpoint, first.endpoint, second.endpoint, second.endpoint, first.endpoint])

    await relaunched.disconnect()
    #expect(relaunched.client == nil)
    #expect(credentials.load(first) == nil)
    #expect(credentials.load(second) == "beta-test-token")
}

private final class TestCredentials: @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [GitLabHost: String] = [:]
    private var unscoped: String? = "alpha-test-token"
    private var reads = 0

    var legacyToken: String? { lock.withLock { unscoped } }
    var legacyReads: Int { lock.withLock { reads } }

    func readLegacy() -> String? {
        lock.withLock {
            reads += 1
            return unscoped
        }
    }

    func retireLegacy() {
        lock.withLock { unscoped = nil }
    }

    func load(_ host: GitLabHost) -> String? {
        lock.withLock { tokens[host] }
    }

    func save(_ token: String, for host: GitLabHost) {
        lock.withLock { tokens[host] = token }
    }

    func remove(_ host: GitLabHost) {
        lock.withLock { tokens[host] = nil }
    }
}

private final class AccountTestProtocol: URLProtocol, @unchecked Sendable {
    final class History: @unchecked Sendable {
        private let lock = NSLock()
        private var urls: [URL] = []

        var requests: [URL] { lock.withLock { urls } }

        func record(_ url: URL) {
            lock.withLock { urls.append(url) }
        }
    }

    static let history = History()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let client else { return }
        Self.history.record(url)
        let token = request.value(forHTTPHeaderField: "Authorization")
        let username: String?
        switch (url.absoluteString, token) {
        case ("https://alpha.example/api/graphql", "Bearer alpha-test-token"):
            username = "alpha"
        case ("https://beta.example:8443/api/graphql", "Bearer beta-test-token"):
            username = "beta"
        default:
            username = nil
        }

        let status = username == nil ? 401 : 200
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if let username {
            let body = #"{"data":{"currentUser":{"username":"\#(username)"},"projects":{"nodes":[]}}}"#
            client.urlProtocol(self, didLoad: Data(body.utf8))
        }
        client.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
