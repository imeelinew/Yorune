import CryptoKit
import Foundation
import OSLog

private let apiLogger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "Yorune",
    category: "NavidromeAPI"
)

enum StreamQuality: String, CaseIterable, Identifiable, Codable, Sendable {
    case original
    case high256
    case medium192
    case low128

    var id: String { rawValue }

    var isTranscoded: Bool { self != .original }

    var maxBitRate: Int? {
        switch self {
        case .original: nil
        case .high256: 256
        case .medium192: 192
        case .low128: 128
        }
    }

    var format: String? {
        switch self {
        case .original: nil
        case .high256, .medium192, .low128: "aac"
        }
    }

    var title: String {
        switch self {
        case .original: String(localized: "Original")
        case .high256: "256 kbps AAC"
        case .medium192: "192 kbps AAC"
        case .low128: "128 kbps AAC"
        }
    }
}

struct NavidromeServerInfo: Sendable, Equatable {
    let type: String?
    let serverVersion: String?
    let openSubsonic: Bool
    let latencyMilliseconds: Int
    let endpointURL: String
}

struct NavidromeScanStatus: Sendable, Equatable {
    let scanning: Bool
    let count: Int?
    let lastScan: Date?
}

/// Pure, synchronous Subsonic URL & request builder. Allocates no `URLSession`.
struct SubsonicRequestBuilder: Sendable, Equatable {
    let baseURL: String
    let username: String
    let password: String

    init(baseURL: String, username: String, password: String) {
        self.baseURL = baseURL
        self.username = username
        self.password = password
    }

    init(configuration: ServerConfiguration, baseURL: String? = nil) {
        self.baseURL = baseURL ?? configuration.serverURL
        self.username = configuration.username
        self.password = configuration.password
    }

    func apiURL(action: String, queryItems: [URLQueryItem] = []) throws -> URL {
        guard var components = URLComponents(string: baseURL),
              let scheme = components.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              let host = components.host, !host.isEmpty else {
            throw NavidromeError.invalidURL
        }

        let basePath = components.percentEncodedPath
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        components.percentEncodedPath = "/" + [
            basePath,
            "rest",
            "\(action).view"
        ]
        .filter { !$0.isEmpty }
        .joined(separator: "/")
        components.fragment = nil

        let salt = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let token = Self.md5(password + salt)

        components.queryItems = [
            URLQueryItem(name: "u", value: username),
            URLQueryItem(name: "t", value: token),
            URLQueryItem(name: "s", value: salt),
            URLQueryItem(name: "v", value: "1.16.1"),
            URLQueryItem(name: "c", value: "Yorune")
        ] + queryItems

        guard let url = components.url else {
            throw NavidromeError.invalidURL
        }
        return url
    }

    func streamURL(for songID: String, quality: StreamQuality = .original) throws -> URL {
        var items = [
            URLQueryItem(name: "id", value: songID),
            URLQueryItem(name: "f", value: "json")
        ]
        if let maxBitRate = quality.maxBitRate, let format = quality.format {
            items.append(URLQueryItem(name: "maxBitRate", value: String(maxBitRate)))
            items.append(URLQueryItem(name: "format", value: format))
            items.append(URLQueryItem(name: "estimateContentLength", value: "true"))
        }
        return try apiURL(action: "stream", queryItems: items)
    }

    func downloadURL(for songID: String) throws -> URL {
        try apiURL(
            action: "download",
            queryItems: [
                URLQueryItem(name: "id", value: songID),
                URLQueryItem(name: "f", value: "json")
            ]
        )
    }

    func coverArtURL(for coverArtID: String, size: Int) throws -> URL {
        try apiURL(
            action: "getCoverArt",
            queryItems: [
                URLQueryItem(name: "id", value: coverArtID),
                URLQueryItem(name: "size", value: String(size))
            ]
        )
    }

    private static func md5(_ value: String) -> String {
        Insecure.MD5.hash(data: Data(value.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

/// Parses Subsonic JSON or XML error payloads returned on binary endpoints (`/rest/download.view`, `/rest/stream.view`).
enum SubsonicErrorParser {
    static func parse(data: Data, mimeType: String?) -> NavidromeError? {
        guard !data.isEmpty else { return nil }
        let lowerMime = mimeType?.lowercased() ?? ""
        if lowerMime.contains("json") || data.first == UInt8(ascii: "{") {
            if let envelope = try? JSONDecoder().decode(SubsonicEnvelope.self, from: data),
               envelope.response.status != "ok" {
                return .server(
                    code: envelope.response.error?.code,
                    message: envelope.response.error?.message
                )
            }
        }
        if lowerMime.contains("xml") || data.first == UInt8(ascii: "<"),
           let text = String(data: data, encoding: .utf8),
           text.contains("<error") {
            let code = extractAttribute("code", in: text).flatMap(Int.init)
            let message = extractAttribute("message", in: text)
            return .server(code: code, message: message)
        }
        return nil
    }

    private static func extractAttribute(_ name: String, in text: String) -> String? {
        let pattern = #"\b\#(name)="([^"]*)""#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[range])
    }
}

/// Maintains one long-lived `NavidromeClient` + warm HTTP/2 `URLSession` per active configuration
/// so API calls, downloads, and artwork fetches reuse the same TLS 1.3 / HTTP/2 connection pool.
final class NavidromeClientPool: @unchecked Sendable {
    static let shared = NavidromeClientPool()

    private let lock = NSLock()
    private var activeConfiguration: ServerConfiguration?
    private var activeClient: NavidromeClient?

    func client(for configuration: ServerConfiguration) -> NavidromeClient {
        let normalized = configuration.normalized ?? configuration
        lock.lock()
        if activeConfiguration == normalized, let activeClient {
            lock.unlock()
            return activeClient
        }
        let previous = activeClient
        let client = NavidromeClient(configuration: normalized)
        activeConfiguration = normalized
        activeClient = client
        lock.unlock()

        if let previous {
            Task { await previous.invalidate() }
        }
        return client
    }

    func invalidateAll() {
        lock.lock()
        let previous = activeClient
        activeConfiguration = nil
        activeClient = nil
        lock.unlock()

        if let previous {
            Task { await previous.invalidate() }
        }
    }
}

actor NavidromeClient {
    let configuration: ServerConfiguration
    nonisolated let urlSession: URLSession

    private let ownsSession: Bool
    private var activeBaseURL: String
    private var activePathGeneration: UInt64

    static func shared(for configuration: ServerConfiguration) -> NavidromeClient {
        NavidromeClientPool.shared.client(for: configuration)
    }

    init(
        configuration: ServerConfiguration,
        session: URLSession? = nil,
        waitsForConnectivity: Bool = true
    ) {
        let normalized = configuration.normalized ?? configuration
        self.configuration = normalized
        self.activeBaseURL = normalized.serverURL
        self.activePathGeneration = NetworkMonitor.shared.currentSnapshot.pathGeneration

        if let session {
            self.urlSession = session
            self.ownsSession = false
        } else {
            let sessionConfiguration = URLSessionConfiguration.ephemeral
            sessionConfiguration.requestCachePolicy = .reloadIgnoringLocalCacheData
            sessionConfiguration.urlCache = nil
            sessionConfiguration.httpCookieStorage = nil
            sessionConfiguration.httpShouldSetCookies = false
            sessionConfiguration.httpMaximumConnectionsPerHost = 6
            sessionConfiguration.waitsForConnectivity = waitsForConnectivity
            sessionConfiguration.timeoutIntervalForRequest = 30
            sessionConfiguration.timeoutIntervalForResource = 60 * 60
            self.urlSession = URLSession(configuration: sessionConfiguration)
            self.ownsSession = true
        }
    }

    deinit {
        if ownsSession {
            urlSession.finishTasksAndInvalidate()
        }
    }

    func invalidate() {
        if ownsSession {
            urlSession.finishTasksAndInvalidate()
        }
    }

    func currentRequestBuilder() -> SubsonicRequestBuilder {
        refreshEndpointIfNetworkChanged()
        return SubsonicRequestBuilder(configuration: configuration, baseURL: activeBaseURL)
    }

    func ping() async throws -> NavidromeServerInfo {
        let start = ContinuousClock.now
        let (envelope, endpoint) = try await performEnvelopeRequest(action: "ping")
        let elapsed = start.duration(to: .now)
        let latencyMs = Int(
            Double(elapsed.components.seconds) * 1000
                + Double(elapsed.components.attoseconds) / 1e15
        )
        return NavidromeServerInfo(
            type: envelope.response.type,
            serverVersion: envelope.response.serverVersion,
            openSubsonic: envelope.response.openSubsonic ?? false,
            latencyMilliseconds: max(latencyMs, 0),
            endpointURL: endpoint
        )
    }

    func getScanStatus() async throws -> NavidromeScanStatus {
        let (envelope, _) = try await performEnvelopeRequest(action: "getScanStatus")
        guard let status = envelope.response.scanStatus else {
            throw NavidromeError.invalidResponse
        }
        return NavidromeScanStatus(
            scanning: status.scanning ?? false,
            count: status.count,
            lastScan: status.lastScan?.date
        )
    }

    func fetchAlbums() async throws -> [Album] {
        let pageSize = 500
        let maxPages = 200
        var offset = 0
        var albums: [Album] = []
        var seenIDs = Set<String>()

        for _ in 0..<maxPages {
            try Task.checkCancellation()
            let (envelope, _) = try await performEnvelopeRequest(
                action: "getAlbumList2",
                queryItems: [
                    URLQueryItem(name: "type", value: "alphabeticalByName"),
                    URLQueryItem(name: "size", value: String(pageSize)),
                    URLQueryItem(name: "offset", value: String(offset))
                ]
            )

            let page = envelope.response.albumList?.albums ?? []
            for album in page where seenIDs.insert(album.id).inserted {
                let trimmedGenre = album.genre?.trimmingCharacters(in: .whitespacesAndNewlines)
                albums.append(
                    Album(
                        id: album.id,
                        title: album.name,
                        artist: album.artist ?? "",
                        genre: trimmedGenre?.isEmpty == true ? nil : trimmedGenre,
                        year: album.year,
                        coverArtID: album.coverArt?.isEmpty == false ? album.coverArt : nil,
                        localArtworkURL: nil,
                        songCount: album.songCount,
                        duration: album.duration,
                        lastPlayed: album.played?.date
                    )
                )
            }

            guard page.count == pageSize else { break }
            offset += page.count
        }

        return albums
    }

    func fetchSongs(in albumID: String) async throws -> [Song] {
        let (envelope, _) = try await performEnvelopeRequest(
            action: "getAlbum",
            queryItems: [URLQueryItem(name: "id", value: albumID)]
        )
        guard let album = envelope.response.album else {
            throw NavidromeError.invalidResponse
        }

        let albumCoverArtID = album.coverArt?.isEmpty == false ? album.coverArt : nil
        return (album.songs ?? [])
            .map { song in
                let songCoverArtID = song.coverArt?.isEmpty == false ? song.coverArt : nil
                return Song(
                    id: song.id,
                    title: song.title,
                    artist: song.artist ?? "",
                    albumID: albumID,
                    albumTitle: song.album ?? album.name ?? "",
                    duration: song.duration ?? 0,
                    trackNumber: song.track,
                    discNumber: song.discNumber,
                    // 统一使用专辑封面 ID，避免同专辑歌曲反复缓存不同缩略图
                    coverArtID: albumCoverArtID ?? songCoverArtID,
                    localArtworkURL: nil,
                    size: song.size,
                    bitRate: song.bitRate,
                    suffix: song.suffix,
                    contentType: song.contentType
                )
            }
            .sorted(by: Self.songSort)
    }

    func scrobble(songID: String, submission: Bool, time: Date? = nil) async throws {
        var items = [
            URLQueryItem(name: "id", value: songID),
            URLQueryItem(name: "submission", value: submission ? "true" : "false")
        ]
        if let time {
            items.append(URLQueryItem(name: "time", value: String(Int64(time.timeIntervalSince1970 * 1000))))
        }
        _ = try await performEnvelopeRequest(action: "scrobble", queryItems: items)
    }

    func streamURL(for songID: String, quality: StreamQuality = .original) throws -> URL {
        try currentRequestBuilder().streamURL(for: songID, quality: quality)
    }

    func downloadURL(for songID: String) throws -> URL {
        try currentRequestBuilder().downloadURL(for: songID)
    }

    func coverArtURL(for coverArtID: String, size: Int) throws -> URL {
        try currentRequestBuilder().coverArtURL(for: coverArtID, size: size)
    }

    func download(songID: String) async throws -> NavidromeDownload {
        try await withEndpointFailover { baseURL in
            let builder = SubsonicRequestBuilder(configuration: self.configuration, baseURL: baseURL)
            let url = try builder.downloadURL(for: songID)
            var request = URLRequest(url: url)
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")

            let temporaryURL: URL
            let response: URLResponse
            do {
                (temporaryURL, response) = try await self.urlSession.download(for: request)
            } catch let error as URLError {
                if error.code == .cancelled { throw CancellationError() }
                throw NavidromeError.transport(error.code)
            }
            guard let response = response as? HTTPURLResponse else {
                try? FileManager.default.removeItem(at: temporaryURL)
                throw NavidromeError.invalidResponse
            }
            guard (200 ... 299).contains(response.statusCode) else {
                try? FileManager.default.removeItem(at: temporaryURL)
                throw NavidromeError.httpStatus(response.statusCode)
            }
            if response.mimeType?.localizedCaseInsensitiveContains("xml") == true
                || response.mimeType?.localizedCaseInsensitiveContains("json") == true {
                let payload = (try? Data(contentsOf: temporaryURL)) ?? Data()
                try? FileManager.default.removeItem(at: temporaryURL)
                if let subsonicError = SubsonicErrorParser.parse(data: payload, mimeType: response.mimeType) {
                    throw subsonicError
                }
                throw NavidromeError.invalidResponse
            }

            let ownedURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("yorune-download-\(UUID().uuidString)")
            do {
                try FileManager.default.moveItem(at: temporaryURL, to: ownedURL)
            } catch {
                do {
                    try FileManager.default.copyItem(at: temporaryURL, to: ownedURL)
                    try? FileManager.default.removeItem(at: temporaryURL)
                } catch {
                    try? FileManager.default.removeItem(at: temporaryURL)
                    throw NavidromeError.fileSystem(error.localizedDescription)
                }
            }

            return NavidromeDownload(
                temporaryURL: ownedURL,
                suggestedFilename: response.suggestedFilename,
                mimeType: response.mimeType
            )
        }
    }

    // MARK: - Internal Transport & Endpoint Failover

    private func performEnvelopeRequest(
        action: String,
        queryItems: [URLQueryItem] = []
    ) async throws -> (SubsonicEnvelope, String) {
        try await withEndpointFailover { baseURL in
            let builder = SubsonicRequestBuilder(configuration: self.configuration, baseURL: baseURL)
            let url = try builder.apiURL(
                action: action,
                queryItems: queryItems + [URLQueryItem(name: "f", value: "json")]
            )
            let data = try await self.fetchData(from: url)
            let envelope = try self.decode(data)

            guard envelope.response.status == "ok" else {
                throw NavidromeError.server(
                    code: envelope.response.error?.code,
                    message: envelope.response.error?.message
                )
            }
            return (envelope, baseURL)
        }
    }

    private func withEndpointFailover<T>(
        operation: (String) async throws -> T
    ) async throws -> T {
        refreshEndpointIfNetworkChanged()
        let candidates = orderedCandidateBaseURLs()
        var lastError: Error?

        for (index, baseURL) in candidates.enumerated() {
            do {
                let result = try await operation(baseURL)
                activeBaseURL = baseURL
                return result
            } catch let error as NavidromeError where index < candidates.count - 1 && error.isFailoverEligible {
                apiLogger.warning(
                    "Endpoint \(baseURL, privacy: .public) failed (\(String(describing: error), privacy: .public)); trying fallback"
                )
                lastError = error
            } catch {
                throw error
            }
        }

        throw lastError ?? NavidromeError.invalidURL
    }

    private func orderedCandidateBaseURLs() -> [String] {
        let all = configuration.candidateBaseURLs
        guard all.count > 1, let activeIndex = all.firstIndex(of: activeBaseURL), activeIndex > 0 else {
            return all
        }
        var reordered = all
        let current = reordered.remove(at: activeIndex)
        reordered.insert(current, at: 0)
        return reordered
    }

    private func refreshEndpointIfNetworkChanged() {
        let generation = NetworkMonitor.shared.currentSnapshot.pathGeneration
        if generation != activePathGeneration {
            activePathGeneration = generation
            activeBaseURL = configuration.serverURL
        }
    }

    private func fetchData(from url: URL) async throws -> Data {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await urlSession.data(from: url)
        } catch let error as URLError {
            if error.code == .cancelled { throw CancellationError() }
            throw NavidromeError.transport(error.code)
        }
        guard let response = response as? HTTPURLResponse else {
            throw NavidromeError.invalidResponse
        }
        guard (200 ... 299).contains(response.statusCode) else {
            throw NavidromeError.httpStatus(response.statusCode)
        }
        return data
    }

    private func decode(_ data: Data) throws -> SubsonicEnvelope {
        do {
            return try JSONDecoder().decode(SubsonicEnvelope.self, from: data)
        } catch {
            apiLogger.error("Subsonic JSON decode failed: \(String(describing: error), privacy: .public)")
            throw NavidromeError.invalidResponse
        }
    }

    private static func songSort(_ lhs: Song, _ rhs: Song) -> Bool {
        let lhsDisc = lhs.discNumber ?? 1
        let rhsDisc = rhs.discNumber ?? 1
        if lhsDisc != rhsDisc { return lhsDisc < rhsDisc }

        let lhsTrack = lhs.trackNumber ?? .max
        let rhsTrack = rhs.trackNumber ?? .max
        if lhsTrack != rhsTrack { return lhsTrack < rhsTrack }

        return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
    }
}

struct NavidromeDownload: Sendable {
    let temporaryURL: URL
    let suggestedFilename: String?
    let mimeType: String?
}

private struct SubsonicEnvelope: Decodable {
    let response: SubsonicResponse

    enum CodingKeys: String, CodingKey {
        case response = "subsonic-response"
    }
}

private struct SubsonicResponse: Decodable {
    let status: String
    let type: String?
    let serverVersion: String?
    let openSubsonic: Bool?
    let albumList: SubsonicAlbumList?
    let album: SubsonicAlbumDetail?
    let scanStatus: SubsonicScanStatus?
    let error: SubsonicResponseError?

    enum CodingKeys: String, CodingKey {
        case status
        case type
        case serverVersion
        case openSubsonic
        case albumList = "albumList2"
        case album
        case scanStatus
        case error
    }
}

private struct SubsonicScanStatus: Decodable {
    let scanning: Bool?
    let count: Int?
    let lastScan: SubsonicDate?
}

private struct SubsonicAlbumList: Decodable {
    let albums: [SubsonicAlbum]?

    enum CodingKeys: String, CodingKey {
        case albums = "album"
    }
}

private struct SubsonicResponseError: Decodable {
    let code: Int?
    let message: String?
}

private struct SubsonicAlbum: Decodable {
    let id: String
    let name: String
    let artist: String?
    let genre: String?
    let year: Int?
    let coverArt: String?
    let songCount: Int?
    let duration: Double?
    let played: SubsonicDate?
}

private struct SubsonicDate: Decodable {
    let date: Date?

    private static let fractionalStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let standardStyle = Date.ISO8601FormatStyle()

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        date = (try? container.decode(String.self)).flatMap(Self.parse)
    }

    private static func parse(_ raw: String) -> Date? {
        if let parsed = try? fractionalStyle.parse(raw) {
            return parsed
        }
        if let parsed = try? standardStyle.parse(raw) {
            return parsed
        }
        // Fallback for non-standard fractional precision (>3 digits) returned by some servers.
        if let dotIndex = raw.firstIndex(of: ".") {
            let afterDot = raw[raw.index(after: dotIndex)...]
            if let tzIndex = afterDot.firstIndex(where: { $0 == "Z" || $0 == "+" || $0 == "-" }) {
                let normalized = String(raw[..<dotIndex]) + String(raw[tzIndex...])
                return try? standardStyle.parse(normalized)
            }
        }
        return nil
    }
}

private struct SubsonicAlbumDetail: Decodable {
    let name: String?
    let coverArt: String?
    let songs: [SubsonicSong]?

    enum CodingKeys: String, CodingKey {
        case name
        case coverArt
        case songs = "song"
    }
}

private struct SubsonicSong: Decodable {
    let id: String
    let title: String
    let artist: String?
    let album: String?
    let coverArt: String?
    let duration: Double?
    let track: Int?
    let discNumber: Int?
    let size: Int64?
    let bitRate: Int?
    let suffix: String?
    let contentType: String?
}

enum NavidromeError: Error, Equatable, LocalizedError {
    case invalidURL
    case transport(URLError.Code)
    case httpStatus(Int)
    case server(code: Int?, message: String?)
    case invalidResponse
    case fileSystem(String)

    var isNotFound: Bool {
        if case .server(let code, _) = self, code == 70 { return true }
        if case .httpStatus(404) = self { return true }
        return false
    }

    var isAuthenticationFailure: Bool {
        if case .server(let code, _) = self, code == 40 { return true }
        if case .httpStatus(401) = self { return true }
        return false
    }

    var isFailoverEligible: Bool {
        switch self {
        case .transport(.timedOut),
             .transport(.cannotConnectToHost),
             .transport(.cannotFindHost),
             .transport(.dnsLookupFailed),
             .transport(.networkConnectionLost),
             .transport(.notConnectedToInternet):
            true
        case .httpStatus(let code) where (500 ... 599).contains(code):
            true
        default:
            false
        }
    }

    var isTransient: Bool {
        switch self {
        case .transport(.timedOut),
             .transport(.notConnectedToInternet),
             .transport(.dataNotAllowed),
             .transport(.cannotConnectToHost),
             .transport(.cannotFindHost),
             .transport(.dnsLookupFailed),
             .transport(.networkConnectionLost):
            true
        case .httpStatus(let code) where code == 429 || (500 ... 599).contains(code):
            true
        default:
            false
        }
    }

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            String(localized: "The server address is invalid.")
        case .transport(.timedOut):
            String(localized: "The connection timed out.")
        case .transport(.notConnectedToInternet),
             .transport(.dataNotAllowed),
             .transport(.internationalRoamingOff):
            String(localized: "Network access is unavailable.")
        case .transport(.cannotConnectToHost),
             .transport(.cannotFindHost),
             .transport(.dnsLookupFailed),
             .transport(.networkConnectionLost):
            String(localized: "Yorune could not reach the server.")
        case .transport(.appTransportSecurityRequiresSecureConnection):
            String(localized: "The insecure HTTP server connection was blocked.")
        case .transport(.secureConnectionFailed),
             .transport(.serverCertificateUntrusted),
             .transport(.serverCertificateHasBadDate),
             .transport(.serverCertificateHasUnknownRoot):
            String(localized: "The server's TLS certificate could not be verified.")
        case .transport:
            String(localized: "The network request failed.")
        case .httpStatus(let statusCode):
            String(
                format: String(localized: "The server returned HTTP %lld."),
                Int64(statusCode)
            )
        case .server(let code, let message):
            if code == 40 {
                String(localized: "Navidrome rejected the username or password.")
            } else if code == 50 {
                String(localized: "This account does not have permission for that action.")
            } else if code == 70 {
                String(localized: "The requested item was no longer found on the server.")
            } else if let message, !message.isEmpty {
                String(format: String(localized: "Navidrome: %@"), message)
            } else {
                String(localized: "Navidrome rejected the request.")
            }
        case .invalidResponse:
            String(localized: "Navidrome returned an invalid response.")
        case .fileSystem(let detail):
            String(format: String(localized: "Local storage error: %@"), detail)
        }
    }

    var recoverySuggestion: String? {
        switch self {
        case .transport(.notConnectedToInternet),
             .transport(.dataNotAllowed),
             .transport(.internationalRoamingOff):
            String(localized: "Check your internet connection and try again.")
        case .transport(.cannotConnectToHost),
             .transport(.cannotFindHost),
             .transport(.dnsLookupFailed),
             .transport(.networkConnectionLost):
#if os(iOS)
            String(localized: "Verify the server address, network/VPN connection, and Local Network permission in Settings.")
#else
            String(localized: "Verify the server address, network or VPN connection, and that the server is running.")
#endif
        case .transport(.timedOut):
            String(localized: "Verify the server address and port, then check your network connection.")
        case .transport(.appTransportSecurityRequiresSecureConnection):
            String(localized: "Use an https:// address for remote servers, or connect on a local network.")
        case .invalidURL:
            String(localized: "Enter a complete address beginning with http:// or https://.")
        case .server(let code, _) where code == 70:
            String(localized: "Refresh your library to sync updated tracks from Navidrome.")
        default:
            nil
        }
    }
}
