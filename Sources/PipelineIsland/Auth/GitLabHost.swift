import Darwin
import Foundation

/// A validated HTTPS origin for GitLab API requests and stored credentials.
public struct GitLabHost: Hashable, Sendable {
    public let origin: String
    public let endpoint: URL

    public init?(_ raw: String) {
        let input = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty,
              input.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              !input.contains("\\"), !input.contains("%")
        else { return nil }

        let address = input.contains("://") ? input : "https://\(input)"
        guard var components = URLComponents(string: address),
              components.scheme?.lowercased() == "https",
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.percentEncodedPath.isEmpty || components.percentEncodedPath == "/",
              !address.trimmingCharacters(in: CharacterSet(charactersIn: "/")).hasSuffix(":"),
              let encodedHost = components.encodedHost,
              let host = Self.normalizedHost(encodedHost)
        else { return nil }

        if let port = components.port {
            guard (1...65535).contains(port) else { return nil }
            components.port = port == 443 ? nil : port
        } else if components.rangeOfPort != nil {
            return nil
        }

        components.scheme = "https"
        components.host = host
        components.path = ""
        guard let origin = components.url else { return nil }

        self.origin = origin.absoluteString
        components.path = "/api/graphql"
        guard let endpoint = components.url else { return nil }
        self.endpoint = endpoint
    }

    private static func normalizedHost(_ host: String) -> String? {
        if host.hasPrefix("[") && host.hasSuffix("]") {
            let literal = String(host.dropFirst().dropLast())
            var address = in6_addr()
            guard inet_pton(AF_INET6, literal, &address) == 1 else { return nil }

            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &address, &buffer, socklen_t(buffer.count)) != nil else { return nil }
            let bytes = buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
            return "[\(String(decoding: bytes, as: UTF8.self))]"
        }

        let host = host.lowercased()
        let domain = host.hasSuffix(".") ? host.dropLast() : host[...]
        let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
        guard !domain.isEmpty, domain.utf8.count <= 253,
              labels.allSatisfy({ label in
                  (1...63).contains(label.utf8.count)
                      && label.first != "-" && label.last != "-"
                      && label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
              })
        else { return nil }
        return host
    }
}
