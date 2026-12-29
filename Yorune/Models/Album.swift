import Foundation

enum ArtworkReference: Hashable, Sendable {
    case coverArt(String)
    case file(URL)
    case remote(URL)

    var isFile: Bool {
        if case .file = self { return true }
        return false
    }
}

struct Album: Identifiable, Sendable, Hashable, Codable {
    let id: String
    let title: String
    let artist: String
    let genre: String?
    let year: Int?
    let coverArtID: String?
    let localArtworkURL: URL?
    let songCount: Int?
    let duration: Double?
    let lastPlayed: Date?

    /// Convenience accessor for legacy callers; returns local file URL when offline, nil for remote covers.
    var artworkURL: URL? { localArtworkURL }

    var artworkReference: ArtworkReference? {
        if let localArtworkURL { return .file(localArtworkURL) }
        if let coverArtID, !coverArtID.isEmpty { return .coverArt(coverArtID) }
        return nil
    }

    init(
        id: String,
        title: String,
        artist: String,
        genre: String? = nil,
        year: Int? = nil,
        coverArtID: String? = nil,
        localArtworkURL: URL? = nil,
        songCount: Int? = nil,
        duration: Double? = nil,
        lastPlayed: Date?
    ) {
        self.id = id
        self.title = title
        self.artist = artist
        self.genre = genre
        self.year = year
        self.coverArtID = coverArtID
        self.localArtworkURL = localArtworkURL
        self.songCount = songCount
        self.duration = duration
        self.lastPlayed = lastPlayed
    }

    /// Compatibility initializer accepting a legacy `artworkURL` (file URL or signed Subsonic URL).
    init(
        id: String,
        title: String,
        artist: String,
        genre: String? = nil,
        year: Int? = nil,
        artworkURL: URL?,
        lastPlayed: Date?
    ) {
        let extracted = Self.splitLegacyArtworkURL(artworkURL)
        self.init(
            id: id,
            title: title,
            artist: artist,
            genre: genre,
            year: year,
            coverArtID: extracted.coverArtID,
            localArtworkURL: extracted.localURL,
            songCount: nil,
            duration: nil,
            lastPlayed: lastPlayed
        )
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, artist, genre, year
        case coverArtID, localArtworkURL, songCount, duration, lastPlayed
        case artworkURL // Legacy read-only migration key
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        artist = try container.decodeIfPresent(String.self, forKey: .artist) ?? ""
        genre = try container.decodeIfPresent(String.self, forKey: .genre)
        year = try container.decodeIfPresent(Int.self, forKey: .year)
        songCount = try container.decodeIfPresent(Int.self, forKey: .songCount)
        duration = try container.decodeIfPresent(Double.self, forKey: .duration)
        lastPlayed = try container.decodeIfPresent(Date.self, forKey: .lastPlayed)

        let decodedCoverID = try container.decodeIfPresent(String.self, forKey: .coverArtID)
        let decodedLocalURL = try container.decodeIfPresent(URL.self, forKey: .localArtworkURL)
        if decodedCoverID != nil || decodedLocalURL != nil {
            coverArtID = decodedCoverID
            localArtworkURL = decodedLocalURL
        } else {
            let legacyURL = try container.decodeIfPresent(URL.self, forKey: .artworkURL)
            let extracted = Self.splitLegacyArtworkURL(legacyURL)
            coverArtID = extracted.coverArtID
            localArtworkURL = extracted.localURL
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(title, forKey: .title)
        try container.encode(artist, forKey: .artist)
        try container.encodeIfPresent(genre, forKey: .genre)
        try container.encodeIfPresent(year, forKey: .year)
        try container.encodeIfPresent(coverArtID, forKey: .coverArtID)
        try container.encodeIfPresent(localArtworkURL, forKey: .localArtworkURL)
        try container.encodeIfPresent(songCount, forKey: .songCount)
        try container.encodeIfPresent(duration, forKey: .duration)
        try container.encodeIfPresent(lastPlayed, forKey: .lastPlayed)
    }

    static func splitLegacyArtworkURL(_ url: URL?) -> (coverArtID: String?, localURL: URL?) {
        guard let url else { return (nil, nil) }
        if url.isFileURL { return (nil, url) }
        let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first(where: { $0.name == "id" })?
            .value
        return (id, nil)
    }
}

struct Song: Identifiable, Sendable, Hashable, Codable {
    let id: String
    let title: String
    let artist: String
    let albumID: String
    let albumTitle: String
    let duration: Double
    let trackNumber: Int?
    let discNumber: Int?
    let coverArtID: String?
    let localArtworkURL: URL?
    let size: Int64?
    let bitRate: Int?
    let suffix: String?
    let contentType: String?

    var artworkURL: URL? { localArtworkURL }

    var artworkReference: ArtworkReference? {
        if let localArtworkURL { return .file(localArtworkURL) }
        if let coverArtID, !coverArtID.isEmpty { return .coverArt(coverArtID) }
        return nil
    }

    var position: String {
        guard let trackNumber else { return "" }
        guard let discNumber, discNumber > 1 else { return String(trackNumber) }
        return "\(discNumber).\(trackNumber)"
    }

    init(
        id: String,
        title: String,
        artist: String,
        albumID: String,
        albumTitle: String,
        duration: Double,
        trackNumber: Int?,
        discNumber: Int?,
        coverArtID: String? = nil,
        localArtworkURL: URL? = nil,
        size: Int64? = nil,
        bitRate: Int? = nil,
        suffix: String? = nil,
        contentType: String? = nil
    ) {
        self.id = id
        self.title = title
        self.artist = artist
        self.albumID = albumID
        self.albumTitle = albumTitle
        self.duration = duration
        self.trackNumber = trackNumber
        self.discNumber = discNumber
        self.coverArtID = coverArtID
        self.localArtworkURL = localArtworkURL
        self.size = size
        self.bitRate = bitRate
        self.suffix = suffix
        self.contentType = contentType
    }

    /// Compatibility initializer accepting a legacy `artworkURL`.
    init(
        id: String,
        title: String,
        artist: String,
        albumID: String,
        albumTitle: String,
        duration: Double,
        trackNumber: Int?,
        discNumber: Int?,
        artworkURL: URL?
    ) {
        let extracted = Album.splitLegacyArtworkURL(artworkURL)
        self.init(
            id: id,
            title: title,
            artist: artist,
            albumID: albumID,
            albumTitle: albumTitle,
            duration: duration,
            trackNumber: trackNumber,
            discNumber: discNumber,
            coverArtID: extracted.coverArtID,
            localArtworkURL: extracted.localURL
        )
    }

    func withArtwork(coverArtID: String?, localArtworkURL: URL?) -> Song {
        Song(
            id: id,
            title: title,
            artist: artist,
            albumID: albumID,
            albumTitle: albumTitle,
            duration: duration,
            trackNumber: trackNumber,
            discNumber: discNumber,
            coverArtID: coverArtID ?? self.coverArtID,
            localArtworkURL: localArtworkURL,
            size: size,
            bitRate: bitRate,
            suffix: suffix,
            contentType: contentType
        )
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, artist, albumID, albumTitle, duration, trackNumber, discNumber
        case coverArtID, localArtworkURL, size, bitRate, suffix, contentType
        case artworkURL // Legacy read-only migration key
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        artist = try container.decodeIfPresent(String.self, forKey: .artist) ?? ""
        albumID = try container.decode(String.self, forKey: .albumID)
        albumTitle = try container.decodeIfPresent(String.self, forKey: .albumTitle) ?? ""
        duration = try container.decodeIfPresent(Double.self, forKey: .duration) ?? 0
        trackNumber = try container.decodeIfPresent(Int.self, forKey: .trackNumber)
        discNumber = try container.decodeIfPresent(Int.self, forKey: .discNumber)
        size = try container.decodeIfPresent(Int64.self, forKey: .size)
        bitRate = try container.decodeIfPresent(Int.self, forKey: .bitRate)
        suffix = try container.decodeIfPresent(String.self, forKey: .suffix)
        contentType = try container.decodeIfPresent(String.self, forKey: .contentType)

        let decodedCoverID = try container.decodeIfPresent(String.self, forKey: .coverArtID)
        let decodedLocalURL = try container.decodeIfPresent(URL.self, forKey: .localArtworkURL)
        if decodedCoverID != nil || decodedLocalURL != nil {
            coverArtID = decodedCoverID
            localArtworkURL = decodedLocalURL
        } else {
            let legacyURL = try container.decodeIfPresent(URL.self, forKey: .artworkURL)
            let extracted = Album.splitLegacyArtworkURL(legacyURL)
            coverArtID = extracted.coverArtID
            localArtworkURL = extracted.localURL
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(title, forKey: .title)
        try container.encode(artist, forKey: .artist)
        try container.encode(albumID, forKey: .albumID)
        try container.encode(albumTitle, forKey: .albumTitle)
        try container.encode(duration, forKey: .duration)
        try container.encodeIfPresent(trackNumber, forKey: .trackNumber)
        try container.encodeIfPresent(discNumber, forKey: .discNumber)
        try container.encodeIfPresent(coverArtID, forKey: .coverArtID)
        try container.encodeIfPresent(localArtworkURL, forKey: .localArtworkURL)
        try container.encodeIfPresent(size, forKey: .size)
        try container.encodeIfPresent(bitRate, forKey: .bitRate)
        try container.encodeIfPresent(suffix, forKey: .suffix)
        try container.encodeIfPresent(contentType, forKey: .contentType)
    }
}

extension [Album] {
    /// 按最近收听排序。`recentPlays` 是本机记录的专辑最近播放时间，
    /// 与服务器返回的 `lastPlayed` 取较新者，这样本机播放能立即影响排序。
    func sortedByLastPlayed(recentPlays: [String: Date] = [:]) -> [Album] {
        func effectiveDate(_ album: Album) -> Date? {
            switch (album.lastPlayed, recentPlays[album.id]) {
            case let (server?, local?): Swift.max(server, local)
            case let (server?, nil): server
            case let (nil, local?): local
            case (nil, nil): nil
            }
        }

        return sorted { lhs, rhs in
            switch (effectiveDate(lhs), effectiveDate(rhs)) {
            case let (lhsDate?, rhsDate?):
                if lhsDate != rhsDate {
                    return lhsDate > rhsDate
                }
                return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
            case (.some, .none):
                return true
            case (.none, .some):
                return false
            case (.none, .none):
                return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
            }
        }
    }
}
