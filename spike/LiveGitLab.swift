import Foundation

struct LiveGitLab {
    private let host: GitLabHost
    private let token: String
    private let session = URLSession(
        configuration: .ephemeral,
        delegate: RedirectBlockingDelegate(),
        delegateQueue: nil
    )

    init?() {
        let environment = ProcessInfo.processInfo.environment
        guard let input = environment["PIPELINE_ISLAND_SPIKE_HOST"],
              let host = GitLabHost(input),
              let token = environment["PIPELINE_ISLAND_SPIKE_TOKEN"],
              !token.isEmpty,
              token.utf8.allSatisfy({ (33...126).contains($0) })
        else {
            print("Set PIPELINE_ISLAND_SPIKE_HOST to the HTTPS origin and PIPELINE_ISLAND_SPIKE_TOKEN to a token for that origin.")
            return nil
        }
        self.host = host
        self.token = token
    }

    func request(_ query: String) async throws -> (Int, Data) {
        var request = URLRequest(url: host.endpoint, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["query": query])
        let (data, response) = try await session.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? -1, data)
    }
}

private final class RedirectBlockingDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
