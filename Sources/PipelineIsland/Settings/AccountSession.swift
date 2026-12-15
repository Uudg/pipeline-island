import Foundation
import Observation

/// An authenticated client never changes its origin or credential mid-request.
@MainActor
@Observable
final class AccountSession {
    enum Source {
        case saved
        case pasted(String)
        case legacy
    }

    struct Storage: Sendable {
        var load: @Sendable (GitLabHost) throws -> String? = { try Keychain.load(for: $0) }
        var save: @Sendable (String, GitLabHost) throws -> Void = { try Keychain.store($0, for: $1) }
        var remove: @Sendable (GitLabHost) throws -> Void = { try Keychain.delete(for: $0) }
        var legacy: @Sendable () throws -> String? = { try Keychain.loadLegacy() }
        var retireLegacy: @Sendable () throws -> Void = { try Keychain.deleteLegacy() }
    }

    private let preferences: Preferences
    private let storage: Storage
    private let session: URLSession?
    private(set) var client: GitLabClient?
    private(set) var busy = false
    private(set) var message: String?
    var onChange: ((GitLabClient?) -> Void)?

    init(preferences: Preferences = .shared, storage: Storage = Storage(), session: URLSession? = nil) {
        self.preferences = preferences
        self.storage = storage
        self.session = session
    }

    private func makeClient(host: GitLabHost, token: String) -> GitLabClient {
        if let session {
            return GitLabClient(endpoint: host.endpoint, session: session, tokenProvider: { token })
        }
        return GitLabClient(endpoint: host.endpoint, tokenProvider: { token })
    }

    /// The monitor performs the first authenticated poll. Never guess which
    /// host owns an unscoped token saved by a previous version.
    func restore() async {
        guard !busy, client == nil else { return }
        guard let host = GitLabHost(preferences.host) else {
            message = "Check your GitLab API host in Settings."
            return
        }
        busy = true
        defer { busy = false }
        do {
            guard let token = try await Task.detached(operation: { [storage] in
                try storage.load(host)
            }).value else { return }
            client = makeClient(host: host, token: token)
            onChange?(client)
        } catch {
            message = error.localizedDescription
        }
    }

    /// Draft edits leave the running monitor alone until verification succeeds.
    @discardableResult
    func connect(host: GitLabHost, webHost: GitLabHost?, source: Source) async -> Bool {
        guard !busy else { return false }
        busy = true
        message = nil
        defer { busy = false }
        do {
            let token: String?
            switch source {
            case .pasted(let value):
                token = value.trimmingCharacters(in: .whitespacesAndNewlines)
            case .saved:
                token = try await Task.detached { [storage] in try storage.load(host) }.value
            case .legacy:
                token = try await Task.detached { [storage] in try storage.legacy() }.value
            }
            guard let token, !token.isEmpty else {
                message = "No matching token found. Paste a GitLab token with read_api access."
                return false
            }
            let candidate = makeClient(host: host, token: token)
            let username = try await candidate.verifyToken()
            if case .saved = source {
                // A verified, scoped token already exists.
            } else {
                try await Task.detached { [storage] in try storage.save(token, host) }.value
            }
            if GitLabHost(preferences.host) != host ||
                (preferences.username != nil && preferences.username != username) {
                preferences.resetAccount()
            }
            preferences.host = host.origin
            preferences.webHostOverride = webHost?.origin ?? ""
            preferences.username = username
            client = candidate
            onChange?(candidate)
            if case .legacy = source {
                do {
                    try await Task.detached { [storage] in try storage.retireLegacy() }.value
                } catch {
                    message = "Connected, but the old Keychain entry could not be removed. \(error.localizedDescription)"
                }
            }
            return true
        } catch {
            message = error.localizedDescription
            return false
        }
    }

    func removeLegacy() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            try await Task.detached { [storage] in try storage.retireLegacy() }.value
            message = nil
        } catch {
            message = error.localizedDescription
        }
    }

    func disconnect() async {
        guard !busy, let host = GitLabHost(preferences.host) else { return }
        busy = true
        defer { busy = false }
        do {
            try await Task.detached { [storage] in try storage.remove(host) }.value
            client = nil
            preferences.resetAccount()
            message = nil
            onChange?(nil)
        } catch {
            message = error.localizedDescription
        }
    }
}
