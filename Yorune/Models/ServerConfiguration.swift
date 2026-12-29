import CryptoKit
import Foundation

struct ServerConfiguration: Sendable, Equatable, Hashable, Codable {
    let serverURL: String
    let fallbackURL: String?
    let username: String
    let password: String

    init(
        serverURL: String,
        username: String,
        password: String,
        fallbackURL: String? = nil
    ) {
        self.serverURL = serverURL
        self.fallbackURL = fallbackURL
        self.username = username
        self.password = password
    }

    var normalized: ServerConfiguration? {
        guard let canonicalPrimary = Self.canonicalEndpointString(from: serverURL) else {
            return nil
        }

        let trimmedUsername = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedUsername.isEmpty, !password.isEmpty else {
            return nil
        }

        let trimmedFallback = fallbackURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        let canonicalFallback: String?
        if let trimmedFallback, !trimmedFallback.isEmpty {
            guard let parsed = Self.canonicalEndpointString(from: trimmedFallback) else {
                return nil
            }
            canonicalFallback = parsed == canonicalPrimary ? nil : parsed
        } else {
            canonicalFallback = nil
        }

        return ServerConfiguration(
            serverURL: canonicalPrimary,
            username: trimmedUsername,
            password: password,
            fallbackURL: canonicalFallback
        )
    }

    /// Stable profile hash derived from canonical primary URL + username.
    /// Matches legacy `DownloadStore.profileIdentifier(for:)` for standard lowercase URLs.
    var profileIdentifier: String {
        let value = "\(serverURL)\n\(username)"
        return SHA256.hash(data: Data(value.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    var candidateBaseURLs: [String] {
        if let fallbackURL, !fallbackURL.isEmpty, fallbackURL != serverURL {
            return [serverURL, fallbackURL]
        }
        return [serverURL]
    }

    /// Normalizes a Navidrome base URL: lowercases scheme/host, strips default ports,
    /// strips query/fragment, and removes accidental trailing `/app` or `/rest` web paths.
    static func canonicalEndpointString(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              let host = components.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }

        components.scheme = scheme
        components.host = host
        components.query = nil
        components.fragment = nil

        if (scheme == "http" && components.port == 80)
            || (scheme == "https" && components.port == 443) {
            components.port = nil
        }

        var path = components.percentEncodedPath
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        // Strip accidental Navidrome Web UI or Subsonic API suffixes pasted from a browser.
        for suffix in ["/rest", "/app"] {
            if path.lowercased().hasSuffix(suffix) {
                path = String(path.dropLast(suffix.count))
                    .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            }
        }
        if ["rest", "app"].contains(path.lowercased()) {
            path = ""
        }
        components.percentEncodedPath = path.isEmpty ? "" : "/\(path)"

        guard let url = components.url else { return nil }
        return url.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
}
