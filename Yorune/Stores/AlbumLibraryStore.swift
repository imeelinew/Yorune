import Combine
import CryptoKit
import Foundation
import OSLog
import UniformTypeIdentifiers

#if os(iOS)
import UIKit
#endif

private let libraryLogger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "Yorune",
    category: "LibraryStore"
)

private let downloadLogger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "Yorune",
    category: "DownloadStore"
)

// MARK: - Off-MainActor Disk Persistence

private actor LibraryDiskPersistence {
    private var pendingSaveTask: Task<Void, Never>?

    func load(from url: URL) -> LibraryDiskCache? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(LibraryDiskCache.self, from: data)
    }

    func saveDebounced(
        _ cache: LibraryDiskCache,
        to url: URL,
        delay: Duration = .milliseconds(400)
    ) {
        pendingSaveTask?.cancel()
        pendingSaveTask = Task {
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled else { return }
            Self.writeNow(cache, to: url)
        }
    }

    func saveImmediately(_ cache: LibraryDiskCache, to url: URL) {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        Self.writeNow(cache, to: url)
    }

    private static func writeNow(_ cache: LibraryDiskCache, to url: URL) {
        do {
            _ = StoragePaths.prepareDirectory(url.deletingLastPathComponent(), excludeFromBackup: true)
            let data = try JSONEncoder().encode(cache)
            try data.write(to: url, options: StoragePaths.atomicWriteOptions)
        } catch {
            libraryLogger.error("Failed to persist library cache: \(String(describing: error), privacy: .public)")
        }
    }
}

// MARK: - AlbumLibraryStore

@MainActor
final class AlbumLibraryStore: ObservableObject {
    enum State: Equatable {
        case initializing
        case needsConfiguration
        case loading
        case loaded
        case failed
    }

    @Published private(set) var albums: [Album] = []
    @Published private(set) var state: State = .initializing
    @Published private(set) var isSyncing = false
    @Published private(set) var lastError: Error?

    private let configurationStore: ServerConfigurationStore
    private let fileManager: FileManager
    private let persistence = LibraryDiskPersistence()
    private var songsByAlbumID: [String: [Song]] = [:]
    private var inFlightSongTasks: [String: Task<[Song], Error>] = [:]
    private var loadedProfileIdentifier: String?
    private var lastSuccessfulSyncDate: Date?
    private var lastFullSyncDate: Date?
    private var lastKnownScanDate: Date?
    private var lastKnownScanCount: Int?
    private var consecutiveFailures = 0
    private var nextAllowedRetryDate: Date = .distantPast
    private var prefetchTask: Task<Void, Never>?
    private var networkCancellable: AnyCancellable?
    private var wasConnected = true

    private static let automaticSyncInterval: TimeInterval = 120
    private static let fullSyncMaxAge: TimeInterval = 15 * 60
    private static let prefetchConcurrency = 4

    init(
        configurationStore: ServerConfigurationStore,
        fileManager: FileManager = .default
    ) {
        self.configurationStore = configurationStore
        self.fileManager = fileManager
        self.wasConnected = NetworkMonitor.shared.isConnected

        // Automatically trigger a coalesced sync when recovering from offline or macOS wake.
        networkCancellable = NetworkMonitor.shared.$isConnected
            .combineLatest(NetworkMonitor.shared.$pathGeneration)
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isConnected, _ in
                guard let self else { return }
                let recovered = !self.wasConnected && isConnected
                self.wasConnected = isConnected
                if recovered, !NetworkMonitor.shared.isSystemAsleep {
                    self.consecutiveFailures = 0
                    self.nextAllowedRetryDate = .distantPast
                    Task { [weak self] in
                        await self?.reload(ignoringAutomaticSyncThrottle: false)
                    }
                }
            }
    }

    func reload() async {
        await reload(ignoringAutomaticSyncThrottle: true)
    }

    func pausePrefetch() {
        prefetchTask?.cancel()
        prefetchTask = nil
    }

    func runAutomaticSync() async {
        while !Task.isCancelled {
            await reload(ignoringAutomaticSyncThrottle: false)

            let sleepSeconds: TimeInterval
            if consecutiveFailures > 0 {
                sleepSeconds = min(600, 60 * pow(2.0, Double(consecutiveFailures - 1)))
            } else {
                sleepSeconds = Self.automaticSyncInterval
            }

            do {
                try await Task.sleep(for: .seconds(sleepSeconds))
            } catch {
                return
            }
        }
    }

    /// Lightweight non-destructive connectivity + credential check via `/rest/ping.view`.
    func testConnection(using configuration: ServerConfiguration) async throws -> NavidromeServerInfo {
        guard let normalized = configuration.normalized else {
            throw ServerConfigurationError.invalid
        }
        let probeClient = NavidromeClient(configuration: normalized, waitsForConnectivity: false)
        defer { Task { await probeClient.invalidate() } }
        return try await probeClient.ping()
    }

    func connect(using configuration: ServerConfiguration) async throws {
        guard let normalized = configuration.normalized else {
            throw ServerConfigurationError.invalid
        }

        // Validate credentials cleanly before mutating live library UI or cancelling prefetch.
        let probeClient = NavidromeClient(configuration: normalized, waitsForConnectivity: false)
        _ = try await probeClient.ping()

        let previousState = state
        let previousAlbums = albums
        let previousSongs = songsByAlbumID
        let previousProfile = loadedProfileIdentifier

        prefetchTask?.cancel()
        prefetchTask = nil
        inFlightSongTasks.values.forEach { $0.cancel() }
        inFlightSongTasks.removeAll()

        state = .loading
        lastError = nil

        do {
            let fetchedAlbums = try await probeClient.fetchAlbums()
            await probeClient.invalidate()

            try configurationStore.save(normalized)
            ArtworkCache.shared.configure(with: normalized)

            loadedProfileIdentifier = normalized.profileIdentifier
            songsByAlbumID.removeAll()
            albums = fetchedAlbums
            lastKnownScanDate = nil
            lastKnownScanCount = nil
            lastSuccessfulSyncDate = .now
            lastFullSyncDate = .now
            consecutiveFailures = 0
            nextAllowedRetryDate = .distantPast
            state = .loaded

            persistLibraryCache(for: normalized, immediate: true)
            prefetchMissingSongs(using: normalized)
        } catch {
            await probeClient.invalidate()
            loadedProfileIdentifier = previousProfile
            albums = previousAlbums
            songsByAlbumID = previousSongs
            state = previousState == .loading ? (previousAlbums.isEmpty ? .needsConfiguration : .loaded) : previousState
            lastError = error
            throw error
        }
    }

    /// 同步返回已缓存的曲目列表，供详情页在首帧直接渲染，避免多余的加载态。
    func cachedSongs(in album: Album) -> [Song]? {
        guard let songs = songsByAlbumID[album.id], !songs.isEmpty else { return nil }
        return Self.unifyingArtwork(songs, with: album)
    }

    func fetchSongs(in album: Album, forceRefresh: Bool = false) async throws -> [Song] {
        if !forceRefresh, let songs = cachedSongs(in: album) {
            return songs
        }
        guard let configuration = configurationStore.configuration else {
            throw ServerConfigurationError.invalid
        }

        do {
            let songs = try await deduplicatedFetchSongs(in: album, configuration: configuration)
            songsByAlbumID[album.id] = songs
            persistLibraryCache(for: configuration, immediate: false)
            return songs
        } catch {
            if !forceRefresh,
               let cached = songsByAlbumID[album.id],
               !cached.isEmpty {
                return Self.unifyingArtwork(cached, with: album)
            }
            throw error
        }
    }

    /// Forces a fresh `getAlbum.view` fetch for an album ID (used to self-heal stale song IDs on Subsonic error 70).
    func refreshSongs(in albumID: String) async throws -> [Song] {
        guard let configuration = configurationStore.configuration else {
            throw ServerConfigurationError.invalid
        }
        let matchingAlbum = albums.first(where: { $0.id == albumID })
            ?? Album(id: albumID, title: "", artist: "", lastPlayed: nil)
        songsByAlbumID.removeValue(forKey: albumID)
        let songs = try await deduplicatedFetchSongs(in: matchingAlbum, configuration: configuration)
        songsByAlbumID[albumID] = songs
        persistLibraryCache(for: configuration, immediate: false)
        return songs
    }

    /// Reconciles a stale song (after Navidrome DB migration / rescan) to its current canonical Song.
    func reconcileStaleSong(_ staleSong: Song) async -> Song? {
        guard !staleSong.albumID.isEmpty else { return nil }
        do {
            let refreshed = try await refreshSongs(in: staleSong.albumID)
            if let exact = refreshed.first(where: { $0.id == staleSong.id }) {
                return exact
            }
            if let byTrack = refreshed.first(where: {
                $0.title == staleSong.title
                    && $0.trackNumber == staleSong.trackNumber
                    && $0.discNumber == staleSong.discNumber
            }) {
                return byTrack
            }
            return refreshed.first(where: { $0.title == staleSong.title })
        } catch {
            libraryLogger.warning("Failed to reconcile stale song \(staleSong.id, privacy: .public): \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    private func reload(ignoringAutomaticSyncThrottle: Bool) async {
        guard !isSyncing, state != .loading else { return }
        guard let configuration = configurationStore.configuration else {
            prefetchTask?.cancel()
            loadedProfileIdentifier = nil
            albums = []
            songsByAlbumID = [:]
            state = .needsConfiguration
            return
        }

        ArtworkCache.shared.configure(with: configuration)

        if !ignoringAutomaticSyncThrottle {
            let net = NetworkMonitor.shared.currentSnapshot
            if !net.isConnected || net.isSystemAsleep {
                await ensureDiskCacheLoaded(for: configuration)
                return
            }
            if Date.now < nextAllowedRetryDate {
                return
            }
            if let lastSuccessfulSyncDate,
               Date.now.timeIntervalSince(lastSuccessfulSyncDate) < Self.automaticSyncInterval {
                return
            }
        }

        isSyncing = true
        defer { isSyncing = false }

        if await load(using: configuration, forceFullSync: ignoringAutomaticSyncThrottle) {
            lastSuccessfulSyncDate = .now
            consecutiveFailures = 0
            nextAllowedRetryDate = .distantPast
        } else {
            consecutiveFailures = min(consecutiveFailures + 1, 5)
            let backoff = min(600, 60 * pow(2.0, Double(consecutiveFailures - 1)))
            nextAllowedRetryDate = Date.now.addingTimeInterval(backoff)
        }
    }

    private func load(using configuration: ServerConfiguration, forceFullSync: Bool) async -> Bool {
        await ensureDiskCacheLoaded(for: configuration)
        if albums.isEmpty {
            state = .loading
        }

        let client = NavidromeClient.shared(for: configuration)

        do {
            // Lightweight change check via `getScanStatus` before paginating the entire catalog.
            let scanStatus = try? await client.getScanStatus()
            let scanChanged = scanStatus != nil && (
                scanStatus?.lastScan != lastKnownScanDate
                    || scanStatus?.count != lastKnownScanCount
            )
            let fullSyncStale = lastFullSyncDate == nil
                || Date.now.timeIntervalSince(lastFullSyncDate!) >= Self.fullSyncMaxAge

            if !forceFullSync, !albums.isEmpty, !scanChanged, !fullSyncStale {
                lastError = nil
                state = .loaded
                prefetchMissingSongs(using: configuration)
                return true
            }

            let fetchedAlbums = try await client.fetchAlbums()
            let previousByID = Dictionary(uniqueKeysWithValues: albums.map { ($0.id, $0) })

            // Invalidate cached songs for removed albums, songCount/duration changes, or server rescans.
            let albumIDs = Set(fetchedAlbums.map(\.id))
            songsByAlbumID = songsByAlbumID.filter { albumID, cachedSongs in
                guard albumIDs.contains(albumID) else { return false }
                if scanChanged { return false }
                if let updated = fetchedAlbums.first(where: { $0.id == albumID }) {
                    if let expectedCount = updated.songCount, expectedCount != cachedSongs.count {
                        return false
                    }
                    if let previous = previousByID[albumID],
                       previous.duration != updated.duration || previous.songCount != updated.songCount {
                        return false
                    }
                }
                return true
            }

            if albums != fetchedAlbums {
                albums = fetchedAlbums
            }
            if let scanStatus {
                lastKnownScanDate = scanStatus.lastScan
                lastKnownScanCount = scanStatus.count
            }
            lastFullSyncDate = .now
            lastError = nil
            state = .loaded
            persistLibraryCache(for: configuration, immediate: false)
            prefetchMissingSongs(using: configuration)
            return true
        } catch {
            if Task.isCancelled || error is CancellationError {
                return false
            }
            lastError = error
            libraryLogger.warning("Library sync failed: \(String(describing: error), privacy: .public)")
            if albums.isEmpty {
                state = .failed
            }
            return false
        }
    }

    private func deduplicatedFetchSongs(
        in album: Album,
        configuration: ServerConfiguration
    ) async throws -> [Song] {
        if let existing = inFlightSongTasks[album.id] {
            return try await existing.value
        }

        let task = Task<[Song], Error> {
            let client = NavidromeClient.shared(for: configuration)
            return try await client.fetchSongs(in: album.id)
                .map { song in
                    song.withArtwork(
                        coverArtID: album.coverArtID ?? song.coverArtID,
                        localArtworkURL: nil
                    )
                }
        }
        inFlightSongTasks[album.id] = task
        defer { inFlightSongTasks[album.id] = nil }
        return try await task.value
    }

    /// 同步完成后在后台补齐尚未缓存的专辑曲目，让详情页打开时几乎总能直接命中缓存。
    private func prefetchMissingSongs(using configuration: ServerConfiguration) {
        let net = NetworkMonitor.shared.currentSnapshot
        // Avoid burning constrained (Low Data Mode) bandwidth on eager metadata prefetch.
        guard net.isConnected, !net.isConstrained, !net.isSystemAsleep else { return }

        prefetchTask?.cancel()
        let missingAlbums = albums.filter { songsByAlbumID[$0.id]?.isEmpty ?? true }
        guard !missingAlbums.isEmpty else { return }

        let concurrency = net.isExpensive ? 2 : Self.prefetchConcurrency
        let profileID = configuration.profileIdentifier

        prefetchTask = Task { [weak self] in
            await withTaskGroup(of: (String, [Song])?.self) { group in
                var iterator = missingAlbums.makeIterator()
                var pendingPersist = 0

                func enqueueNext() -> Bool {
                    guard let album = iterator.next() else { return false }
                    group.addTask { [weak self] in
                        guard let self, !Task.isCancelled else { return nil }
                        guard !NetworkMonitor.shared.currentSnapshot.isConstrained else { return nil }
                        let songs = try? await self.deduplicatedFetchSongs(
                            in: album,
                            configuration: configuration
                        )
                        guard let songs, !songs.isEmpty else { return nil }
                        return (album.id, songs)
                    }
                    return true
                }

                for _ in 0..<concurrency {
                    guard enqueueNext() else { break }
                }

                while let result = await group.next() {
                    guard let self,
                          !Task.isCancelled,
                          self.loadedProfileIdentifier == profileID else {
                        group.cancelAll()
                        return
                    }
                    if let (albumID, songs) = result, !songs.isEmpty,
                       self.songsByAlbumID[albumID]?.isEmpty ?? true {
                        self.songsByAlbumID[albumID] = songs
                        pendingPersist += 1
                        if pendingPersist >= 20 {
                            self.persistLibraryCache(for: configuration, immediate: false)
                            pendingPersist = 0
                        }
                    }
                    _ = enqueueNext()
                }

                if let self, pendingPersist > 0, !Task.isCancelled, self.loadedProfileIdentifier == profileID {
                    self.persistLibraryCache(for: configuration, immediate: false)
                }
            }
        }
    }

    private static func unifyingArtwork(_ songs: [Song], with album: Album) -> [Song] {
        guard album.coverArtID != nil || album.localArtworkURL != nil else { return songs }
        return songs.map { song in
            let targetCover = album.coverArtID ?? song.coverArtID
            let targetLocal = album.localArtworkURL ?? song.localArtworkURL
            guard song.coverArtID != targetCover || song.localArtworkURL != targetLocal else { return song }
            return song.withArtwork(coverArtID: targetCover, localArtworkURL: targetLocal)
        }
    }

    private func ensureDiskCacheLoaded(for configuration: ServerConfiguration) async {
        let profileID = configuration.profileIdentifier
        guard loadedProfileIdentifier != profileID else { return }
        loadedProfileIdentifier = profileID

        let cacheURL = Self.libraryCacheURL(for: configuration, fileManager: fileManager)
        guard let cache = await persistence.load(from: cacheURL),
              loadedProfileIdentifier == profileID else { return }
        if albums.isEmpty {
            albums = cache.albums
        }
        songsByAlbumID.merge(cache.songsByAlbumID) { current, _ in current }
        lastKnownScanDate = cache.lastScanDate
        lastKnownScanCount = cache.lastScanCount
        if !albums.isEmpty {
            state = .loaded
        }
    }

    private func persistLibraryCache(for configuration: ServerConfiguration, immediate: Bool) {
        let cacheURL = Self.libraryCacheURL(for: configuration, fileManager: fileManager)
        let snapshot = LibraryDiskCache(
            albums: albums,
            songsByAlbumID: songsByAlbumID,
            lastScanDate: lastKnownScanDate,
            lastScanCount: lastKnownScanCount
        )
        Task {
            if immediate {
                await persistence.saveImmediately(snapshot, to: cacheURL)
            } else {
                await persistence.saveDebounced(snapshot, to: cacheURL)
            }
        }
    }

    private static func libraryCacheURL(
        for configuration: ServerConfiguration,
        fileManager: FileManager
    ) -> URL {
        StoragePaths.libraryRoot(fileManager: fileManager)
            .appendingPathComponent(configuration.profileIdentifier, isDirectory: true)
            .appendingPathComponent("cache.json")
    }
}

private struct LibraryDiskCache: Codable, Sendable {
    var albums: [Album]
    var songsByAlbumID: [String: [Song]]
    var lastScanDate: Date?
    var lastScanCount: Int?
}

// MARK: - Bounded LRU Streaming Audio Cache Store (`Library/Caches/Yorune/StreamCache`)

private struct StreamCacheEntry: Codable, Sendable {
    let songID: String
    let qualityRawValue: String
    let filename: String
    let byteSize: Int64
    var lastAccessedAt: Date
}

private struct StreamCacheManifest: Codable, Sendable {
    var entries: [String: StreamCacheEntry] // keyed by "\(songID)#\(qualityRawValue)"
}

@MainActor
final class AudioStreamCacheStore {
    private let fileManager: FileManager
    private let rootURL: URL
    private let limitProvider: () -> Int64
    private var activeProfileID: String?
    private var activeDirectoryURL: URL?
    private var manifest = StreamCacheManifest(entries: [:])

    init(
        fileManager: FileManager = .default,
        rootURL: URL? = nil,
        limitProvider: @escaping () -> Int64 = { StoragePaths.defaultStreamCacheLimitBytes }
    ) {
        self.fileManager = fileManager
        self.rootURL = rootURL ?? StoragePaths.streamCacheRoot(fileManager: fileManager)
        self.limitProvider = limitProvider
    }

    func activate(profileID: String?) {
        guard activeProfileID != profileID else { return }
        activeProfileID = profileID
        guard let profileID else {
            activeDirectoryURL = nil
            manifest = StreamCacheManifest(entries: [:])
            return
        }
        let dir = StoragePaths.prepareDirectory(
            rootURL.appendingPathComponent(profileID, isDirectory: true),
            excludeFromBackup: true,
            fileManager: fileManager
        )
        activeDirectoryURL = dir
        loadManifest()
        evictIfNeeded()
    }

    func localURL(for songID: String, quality: StreamQuality) -> URL? {
        guard let dir = activeDirectoryURL else { return nil }
        // Prefer an original-quality cached file even if lower quality was requested.
        let keys = quality == .original
            ? [Self.key(songID: songID, quality: .original)]
            : [Self.key(songID: songID, quality: .original), Self.key(songID: songID, quality: quality)]

        for key in keys {
            guard var entry = manifest.entries[key] else { continue }
            let url = dir.appendingPathComponent(entry.filename)
            if fileManager.fileExists(atPath: url.path) {
                entry.lastAccessedAt = .now
                manifest.entries[key] = entry
                persistManifest()
                return url
            } else {
                manifest.entries.removeValue(forKey: key)
                persistManifest()
            }
        }
        return nil
    }

    func originalQualityEntry(for songID: String) -> (url: URL, filename: String)? {
        guard let dir = activeDirectoryURL,
              let entry = manifest.entries[Self.key(songID: songID, quality: .original)] else {
            return nil
        }
        let url = dir.appendingPathComponent(entry.filename)
        guard fileManager.fileExists(atPath: url.path) else {
            manifest.entries.removeValue(forKey: Self.key(songID: songID, quality: .original))
            persistManifest()
            return nil
        }
        return (url, entry.filename)
    }

    func store(
        _ download: NavidromeDownload,
        songID: String,
        quality: StreamQuality,
        fileExtension: String
    ) {
        guard let dir = activeDirectoryURL else { return }
        _ = StoragePaths.prepareDirectory(dir, excludeFromBackup: true, fileManager: fileManager)
        let key = Self.key(songID: songID, quality: quality)
        let filename = "\(Self.hash(key)).\(fileExtension)"
        let destination = dir.appendingPathComponent(filename)

        do {
            if fileManager.fileExists(atPath: destination.path) {
                try fileManager.removeItem(at: destination)
            }
            try fileManager.moveItem(at: download.temporaryURL, to: destination)
            let size = (try? fileManager.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value ?? 0
            manifest.entries[key] = StreamCacheEntry(
                songID: songID,
                qualityRawValue: quality.rawValue,
                filename: filename,
                byteSize: size,
                lastAccessedAt: .now
            )
            evictIfNeeded()
            persistManifest()
        } catch {
            downloadLogger.warning("Failed storing stream cache item: \(String(describing: error), privacy: .public)")
        }
    }

    func clearCache() {
        manifest.entries.removeAll()
        if let dir = activeDirectoryURL,
           let items = try? fileManager.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for item in items {
                try? fileManager.removeItem(at: item)
            }
        }
    }

    func evictIfNeeded() {
        guard let dir = activeDirectoryURL else { return }
        let limit = max(100 * 1_024 * 1_024, limitProvider())
        var total = manifest.entries.values.reduce(Int64(0)) { $0 + $1.byteSize }
        guard total > limit else { return }

        let ordered = manifest.entries.sorted { $0.value.lastAccessedAt < $1.value.lastAccessedAt }
        for (key, entry) in ordered where total > limit {
            try? fileManager.removeItem(at: dir.appendingPathComponent(entry.filename))
            manifest.entries.removeValue(forKey: key)
            total -= entry.byteSize
        }
        persistManifest()
    }

    private func loadManifest() {
        guard let dir = activeDirectoryURL,
              let data = try? Data(contentsOf: dir.appendingPathComponent("manifest.json")),
              let decoded = try? JSONDecoder().decode(StreamCacheManifest.self, from: data) else {
            manifest = StreamCacheManifest(entries: [:])
            return
        }
        let valid = decoded.entries.filter { _, entry in
            fileManager.fileExists(atPath: dir.appendingPathComponent(entry.filename).path)
        }
        manifest = StreamCacheManifest(entries: valid)
    }

    private func persistManifest() {
        guard let dir = activeDirectoryURL,
              let data = try? JSONEncoder().encode(manifest) else { return }
        try? data.write(
            to: dir.appendingPathComponent("manifest.json"),
            options: StoragePaths.atomicWriteOptions
        )
    }

    private static func key(songID: String, quality: StreamQuality) -> String {
        "\(songID)#\(quality.rawValue)"
    }

    private static func hash(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

// MARK: - iOS Background URLSession Download Coordinator

#if os(iOS)
final class IOSBackgroundDownloadCoordinator: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let shared = IOSBackgroundDownloadCoordinator()
    static let sessionIdentifier = "com.eli.Yorune.iOS.downloads"

    private let lock = NSLock()
    private var completions: [Int: (Result<NavidromeDownload, Error>) -> Void] = [:]
    private var systemCompletionHandler: (() -> Void)?
    private var backgroundSession: URLSession?

    private func session(allowsCellular: Bool) -> URLSession {
        lock.lock()
        defer { lock.unlock() }
        if let existing = backgroundSession {
            return existing
        }
        let config = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        config.waitsForConnectivity = true
        config.allowsExpensiveNetworkAccess = allowsCellular
        config.allowsConstrainedNetworkAccess = allowsCellular
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 60 * 60
        let created = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        backgroundSession = created
        return created
    }

    func handleBackgroundSessionEvents(identifier: String, completionHandler: @escaping () -> Void) {
        guard identifier == Self.sessionIdentifier else {
            completionHandler()
            return
        }
        lock.lock()
        systemCompletionHandler = completionHandler
        lock.unlock()
        _ = session(allowsCellular: true)
    }

    func download(
        url: URL,
        allowsCellular: Bool
    ) async throws -> NavidromeDownload {
        let activeSession = session(allowsCellular: allowsCellular)
        var request = URLRequest(url: url)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.allowsExpensiveNetworkAccess = allowsCellular
        request.allowsConstrainedNetworkAccess = allowsCellular

        let task = activeSession.downloadTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                completions[task.taskIdentifier] = { result in
                    continuation.resume(with: result)
                }
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let handler: ((Result<NavidromeDownload, Error>) -> Void)?
        lock.lock()
        handler = completions.removeValue(forKey: downloadTask.taskIdentifier)
        lock.unlock()

        guard let handler else { return }

        guard let http = downloadTask.response as? HTTPURLResponse else {
            handler(.failure(NavidromeError.invalidResponse))
            return
        }
        guard (200 ... 299).contains(http.statusCode) else {
            handler(.failure(NavidromeError.httpStatus(http.statusCode)))
            return
        }
        if http.mimeType?.localizedCaseInsensitiveContains("xml") == true
            || http.mimeType?.localizedCaseInsensitiveContains("json") == true {
            let payload = (try? Data(contentsOf: location)) ?? Data()
            if let subsonicError = SubsonicErrorParser.parse(data: payload, mimeType: http.mimeType) {
                handler(.failure(subsonicError))
            } else {
                handler(.failure(NavidromeError.invalidResponse))
            }
            return
        }

        let ownedURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("yorune-download-\(UUID().uuidString)")
        do {
            try FileManager.default.moveItem(at: location, to: ownedURL)
            handler(.success(NavidromeDownload(
                temporaryURL: ownedURL,
                suggestedFilename: http.suggestedFilename,
                mimeType: http.mimeType
            )))
        } catch {
            do {
                try FileManager.default.copyItem(at: location, to: ownedURL)
                handler(.success(NavidromeDownload(
                    temporaryURL: ownedURL,
                    suggestedFilename: http.suggestedFilename,
                    mimeType: http.mimeType
                )))
            } catch {
                handler(.failure(NavidromeError.fileSystem(error.localizedDescription)))
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let handler: ((Result<NavidromeDownload, Error>) -> Void)?
        lock.lock()
        handler = completions.removeValue(forKey: task.taskIdentifier)
        lock.unlock()

        guard let handler else { return }
        if let urlError = error as? URLError {
            if urlError.code == .cancelled {
                handler(.failure(CancellationError()))
            } else {
                handler(.failure(NavidromeError.transport(urlError.code)))
            }
        } else if let error {
            handler(.failure(error))
        } else {
            handler(.failure(NavidromeError.invalidResponse))
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        lock.lock()
        let completion = systemCompletionHandler
        systemCompletionHandler = nil
        lock.unlock()
        if let completion {
            DispatchQueue.main.async { completion() }
        }
    }
}
#endif

// MARK: - Offline Library Manifest & DownloadStore

struct OfflineLibraryManifest: Codable, Equatable {
    let version: Int
    var filenamesBySongID: [String: String]
    var songsBySongID: [String: Song]
    var artworkFilenamesByAlbumID: [String: String]

    static func decode(_ data: Data) throws -> OfflineLibraryManifest {
        let decoder = JSONDecoder()
        if let manifest = try? decoder.decode(OfflineLibraryManifest.self, from: data) {
            return manifest
        }
        return OfflineLibraryManifest(
            version: 1,
            filenamesBySongID: try decoder.decode([String: String].self, from: data),
            songsBySongID: [:],
            artworkFilenamesByAlbumID: [:]
        )
    }

    func validated(in directoryURL: URL, fileManager: FileManager) -> OfflineLibraryManifest {
        let validFilenames = filenamesBySongID.filter { _, filename in
            Self.isSafeFilename(filename)
                && fileManager.fileExists(
                    atPath: directoryURL.appendingPathComponent(filename).path
                )
        }
        let validSongs = songsBySongID.filter { validFilenames[$0.key] != nil }
        let validArtwork = artworkFilenamesByAlbumID.filter { _, filename in
            Self.isSafeFilename(filename)
                && fileManager.fileExists(
                    atPath: directoryURL.appendingPathComponent(filename).path
                )
        }
        return OfflineLibraryManifest(
            version: version,
            filenamesBySongID: validFilenames,
            songsBySongID: validSongs,
            artworkFilenamesByAlbumID: validArtwork
        )
    }

    private static func isSafeFilename(_ filename: String) -> Bool {
        filename == URL(fileURLWithPath: filename).lastPathComponent
    }
}

@MainActor
final class DownloadStore: ObservableObject {
    struct Failure: Identifiable {
        let id = UUID()
        let error: Error?

        var message: String {
            guard let error else { return "" }
            let localized = error as? LocalizedError
            return [localized?.errorDescription ?? error.localizedDescription, localized?.recoverySuggestion]
                .compactMap { value in
                    guard let value, !value.isEmpty else { return nil }
                    return value
                }
                .joined(separator: "\n\n")
        }
    }

    @Published private(set) var downloadedSongIDs: Set<String> = []
    @Published private(set) var downloadingSongIDs: Set<String> = []
    @Published private(set) var offlineAlbums: [Album] = []
    @Published var failure: Failure?

    /// Optional callback wired by `AppModel` to reconcile stale song IDs on Subsonic `error=70`.
    var songReconciler: (@MainActor (Song) async -> Song?)?

    let streamCache: AudioStreamCacheStore

    private let configurationStore: ServerConfigurationStore
    private let settings: AppSettings?
    private let fileManager: FileManager
    private let downloadsRootURL: URL
    private let usesCustomRootForTesting: Bool
    private let maximumConcurrentDownloads = 3
    private var activeProfileIdentifier: String?
    private var activeDirectoryURL: URL?
    private var filenamesBySongID: [String: String] = [:]
    private var songsBySongID: [String: Song] = [:]
    private var artworkFilenamesByAlbumID: [String: String] = [:]
    private var downloadingArtworkAlbumIDs: Set<String> = []
    private var pendingSongs: [Song] = []
    private var tasksBySongID: [String: Task<Void, Never>] = [:]
    private var configurationCancellable: AnyCancellable?
    private var generation = 0
    private var streamingTokens: [String: UUID] = [:]
    private var streamingCaches: [String: StreamingAudioCache] = [:]
    private var pinnedStreamingSongIDs: Set<String> = []
#if os(iOS)
    private var backgroundTaskID = UIBackgroundTaskIdentifier.invalid
#endif

    init(
        configurationStore: ServerConfigurationStore,
        settings: AppSettings? = nil,
        fileManager: FileManager = .default,
        downloadsRootURL: URL? = nil,
        streamCacheRootURL: URL? = nil
    ) {
        self.configurationStore = configurationStore
        self.settings = settings
        self.fileManager = fileManager
        self.usesCustomRootForTesting = downloadsRootURL != nil
        self.downloadsRootURL = downloadsRootURL ?? Self.downloadsRootURL(fileManager: fileManager)
        let resolvedStreamRoot = streamCacheRootURL ?? (
            downloadsRootURL?.appendingPathComponent(".stream-cache", isDirectory: true)
        )
        self.streamCache = AudioStreamCacheStore(
            fileManager: fileManager,
            rootURL: resolvedStreamRoot,
            limitProvider: { [weak settings] in
                settings?.streamCacheLimitBytes ?? StoragePaths.defaultStreamCacheLimitBytes
            }
        )
        activateCurrentProfile()
        configurationCancellable = configurationStore.objectWillChange
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.activateCurrentProfile(forceReload: true)
                }
            }
    }

    deinit {
        tasksBySongID.values.forEach { $0.cancel() }
        streamingCaches.values.forEach { $0.cancel() }
    }

    func isDownloaded(_ songID: String) -> Bool {
        downloadedSongIDs.contains(songID)
    }

    func isDownloading(_ songID: String) -> Bool {
        downloadingSongIDs.contains(songID)
    }

    func download(_ song: Song) {
        download([song])
    }

    func download(_ songs: [Song]) {
        activateCurrentProfile()
        guard let directoryURL = activeDirectoryURL,
              configurationStore.configuration != nil else {
            failure = Failure(error: ServerConfigurationError.invalid)
            return
        }

        for song in songs where !isDownloaded(song.id) && !isDownloading(song.id) {
            // Instant zero-network promotion if the original-quality track is already in LRU StreamCache!
            if let cached = streamCache.originalQualityEntry(for: song.id),
               promoteCachedFile(cached.url, filename: cached.filename, song: song, directoryURL: directoryURL) {
                let taskGeneration = generation
                Task { [weak self] in
                    await self?.cacheArtwork(for: song, directoryURL: directoryURL, generation: taskGeneration)
                }
                continue
            }

            downloadingSongIDs.insert(song.id)
            // Streaming already fetches this song; reuse that transfer without duplicating bandwidth.
            if let stream = streamingCaches[song.id], !stream.isTranscoded {
                pinnedStreamingSongIDs.insert(song.id)
                stream.retainForDownload()
            } else {
                pendingSongs.append(song)
            }
        }
        updateBackgroundTask()
        startPendingDownloads()
    }

    func cancel(_ songIDs: Set<String>) {
        guard !songIDs.isEmpty else { return }
        pendingSongs.removeAll { songIDs.contains($0.id) }
        for songID in songIDs {
            pinnedStreamingSongIDs.remove(songID)
            streamingCaches[songID]?.discardDownload()
            tasksBySongID[songID]?.cancel()
            tasksBySongID.removeValue(forKey: songID)
            downloadingSongIDs.remove(songID)
        }
        updateBackgroundTask()
        startPendingDownloads()
    }

    func remove(_ songs: [Song]) {
        activateCurrentProfile()
        let songIDs = Set(songs.map(\.id))
        cancel(songIDs)
        guard let directoryURL = activeDirectoryURL else { return }

        let albumIDs = Set(songs.map(\.albumID))
        for song in songs {
            if let filename = filenamesBySongID.removeValue(forKey: song.id) {
                try? fileManager.removeItem(
                    at: directoryURL.appendingPathComponent(filename)
                )
            }
            songsBySongID.removeValue(forKey: song.id)
            downloadedSongIDs.remove(song.id)
        }
        for albumID in albumIDs {
            removeArtworkIfUnused(albumID: albumID, directoryURL: directoryURL)
        }
        try? persistManifest()
        refreshOfflineLibrary()
    }

    func remove(albumID: String) {
        let songs = songsBySongID.values.filter { $0.albumID == albumID }
        remove(Array(songs))
    }

    func removeAllDownloads() {
        activateCurrentProfile()
        cancelDownloads()
        guard let directoryURL = activeDirectoryURL else { return }
        if let files = try? fileManager.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: nil) {
            for file in files {
                try? fileManager.removeItem(at: file)
            }
        }
        filenamesBySongID = [:]
        songsBySongID = [:]
        artworkFilenamesByAlbumID = [:]
        downloadedSongIDs = []
        offlineAlbums = []
    }

    func clearStreamCache() {
        streamCache.clearCache()
    }

    func remember(_ songs: [Song]) {
        activateCurrentProfile()
        var changed = false
        for song in songs where downloadedSongIDs.contains(song.id) {
            let stored = song.withArtwork(coverArtID: song.coverArtID, localArtworkURL: nil)
            if songsBySongID[song.id] != stored {
                songsBySongID[song.id] = stored
                changed = true
            }
        }
        guard changed else { return }
        try? persistManifest()
        refreshOfflineLibrary()
    }

    /// Returns a pinned offline file URL if explicitly downloaded.
    func localURL(for songID: String) -> URL? {
        guard let directoryURL = activeDirectoryURL,
              let filename = filenamesBySongID[songID] else { return nil }
        let url = directoryURL.appendingPathComponent(filename, isDirectory: false)
        guard fileManager.fileExists(atPath: url.path) else {
            filenamesBySongID.removeValue(forKey: songID)
            downloadedSongIDs.remove(songID)
            songsBySongID.removeValue(forKey: songID)
            try? persistManifest()
            refreshOfflineLibrary()
            return nil
        }
        return url
    }

    /// Returns a local file URL from either pinned offline Downloads OR the LRU streaming cache.
    func playableLocalURL(for songID: String, quality: StreamQuality = .original) -> URL? {
        if let pinned = localURL(for: songID) {
            return pinned
        }
        return streamCache.localURL(for: songID, quality: quality)
    }

    func offlineSongs(in albumID: String) -> [Song] {
        let localArt = localArtworkURL(for: albumID)
        return songsBySongID.values
            .filter { $0.albumID == albumID && downloadedSongIDs.contains($0.id) }
            .sorted(by: Self.songSort)
            .map { $0.withArtwork(coverArtID: $0.coverArtID, localArtworkURL: localArt) }
    }

    func offlineSong(for songID: String) -> Song? {
        guard downloadedSongIDs.contains(songID),
              let song = songsBySongID[songID] else { return nil }
        return song.withArtwork(coverArtID: song.coverArtID, localArtworkURL: localArtworkURL(for: song.albumID))
    }

    func dismissFailure() {
        failure = nil
    }

    func makeStreamingCache(
        for song: Song,
        url: URL,
        quality: StreamQuality = .original
    ) throws -> StreamingAudioCache {
        activateCurrentProfile()
        let token = UUID()
        let taskGeneration = generation
        let manuallyRequested = isDownloading(song.id) && !quality.isTranscoded
        if manuallyRequested {
            // Stop separate download task; the active stream takes over.
            pendingSongs.removeAll { $0.id == song.id }
            tasksBySongID[song.id]?.cancel()
            tasksBySongID.removeValue(forKey: song.id)
        }

        let cache = try StreamingAudioCache(url: url, isTranscoded: quality.isTranscoded) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self else {
                    if case .success(let download) = result {
                        try? FileManager.default.removeItem(at: download.temporaryURL)
                    }
                    return
                }
                let wasPinned = self.pinnedStreamingSongIDs.contains(song.id)
                defer {
                    if self.streamingTokens[song.id] == token {
                        self.streamingTokens.removeValue(forKey: song.id)
                        self.streamingCaches.removeValue(forKey: song.id)
                        self.pinnedStreamingSongIDs.remove(song.id)
                        self.downloadingSongIDs.remove(song.id)
                        self.updateBackgroundTask()
                    }
                }
                guard taskGeneration == self.generation,
                      self.streamingTokens[song.id] == token,
                      let directoryURL = self.activeDirectoryURL else {
                    if case .success(let download) = result {
                        try? FileManager.default.removeItem(at: download.temporaryURL)
                    }
                    return
                }

                switch result {
                case .success(let download):
                    defer { try? self.fileManager.removeItem(at: download.temporaryURL) }
                    if wasPinned && !quality.isTranscoded {
                        // User explicitly requested Download: promote into permanent offline Downloads/.
                        do {
                            try self.store(download, songID: song.id, song: song, directoryURL: directoryURL)
                            await self.cacheArtwork(for: song, directoryURL: directoryURL, generation: taskGeneration)
                        } catch {
                            self.failure = Failure(error: error)
                        }
                    } else {
                        // Unpinned playback: store in bounded LRU StreamCache without polluting Downloads/.
                        let ext = self.fileExtension(for: download)
                        self.streamCache.store(download, songID: song.id, quality: quality, fileExtension: ext)
                    }
                case .failure(let error):
                    if wasPinned, (error as? URLError)?.code != .cancelled {
                        self.failure = Failure(error: error)
                    }
                }
            }
        }

        if manuallyRequested {
            pinnedStreamingSongIDs.insert(song.id)
            downloadingSongIDs.insert(song.id)
            cache.retainForDownload()
        }
        streamingCaches[song.id] = cache
        streamingTokens[song.id] = token
        updateBackgroundTask()
        return cache
    }

    func computeStorageUsage() async -> StorageUsageSnapshot {
        let fm = fileManager
        return await Task.detached(priority: .utility) {
            StorageUsageSnapshot(
                downloadsBytes: StoragePaths.directorySizeBytes(at: StoragePaths.downloadsRoot(fileManager: fm), fileManager: fm),
                streamCacheBytes: StoragePaths.directorySizeBytes(at: StoragePaths.streamCacheRoot(fileManager: fm), fileManager: fm),
                artworkCacheBytes: StoragePaths.directorySizeBytes(at: StoragePaths.artworkCacheRoot(fileManager: fm), fileManager: fm),
                libraryCacheBytes: StoragePaths.directorySizeBytes(at: StoragePaths.libraryRoot(fileManager: fm), fileManager: fm)
            )
        }.value
    }

    // MARK: - Private Download Execution

    private func promoteCachedFile(
        _ sourceURL: URL,
        filename: String,
        song: Song,
        directoryURL: URL
    ) -> Bool {
        _ = StoragePaths.prepareDirectory(directoryURL, excludeFromBackup: true, fileManager: fileManager)
        let ext = URL(fileURLWithPath: filename).pathExtension
        let finalFilename = "\(Self.hash(song.id)).\(ext.isEmpty ? "audio" : ext)"
        let destination = directoryURL.appendingPathComponent(finalFilename)
        do {
            if fileManager.fileExists(atPath: destination.path) {
                try fileManager.removeItem(at: destination)
            }
            do {
                try fileManager.linkItem(at: sourceURL, to: destination)
            } catch {
                try fileManager.copyItem(at: sourceURL, to: destination)
            }
            filenamesBySongID[song.id] = finalFilename
            songsBySongID[song.id] = song.withArtwork(coverArtID: song.coverArtID, localArtworkURL: nil)
            try persistManifest()
            downloadedSongIDs.insert(song.id)
            refreshOfflineLibrary()
            return true
        } catch {
            return false
        }
    }

    private func startPendingDownloads() {
        while tasksBySongID.count < maximumConcurrentDownloads,
              !pendingSongs.isEmpty {
            let song = pendingSongs.removeFirst()
            let taskGeneration = generation
            let task = Task<Void, Never> { [weak self] in
                guard let self else { return }
                await self.performDownload(song, generation: taskGeneration)
            }
            tasksBySongID[song.id] = task
        }
        updateBackgroundTask()
    }

    private func performDownload(_ song: Song, generation taskGeneration: Int) async {
        defer {
            if !Task.isCancelled { finishDownload(songID: song.id, generation: taskGeneration) }
        }

        guard taskGeneration == generation,
              let configuration = configurationStore.configuration,
              let directoryURL = activeDirectoryURL else { return }

        var targetSong = song
        var didReconcile = false

        while true {
            do {
                let download = try await fetchDownloadFile(songID: targetSong.id, configuration: configuration)
                defer { try? fileManager.removeItem(at: download.temporaryURL) }
                try Task.checkCancellation()
                guard taskGeneration == generation else {
                    try? fileManager.removeItem(at: download.temporaryURL)
                    return
                }
                try store(
                    download,
                    songID: targetSong.id,
                    song: targetSong,
                    directoryURL: directoryURL
                )
                await cacheArtwork(
                    for: targetSong,
                    directoryURL: directoryURL,
                    generation: taskGeneration
                )
                return
            } catch let navError as NavidromeError where navError.isNotFound && !didReconcile {
                didReconcile = true
                if let reconciled = await songReconciler?(targetSong), reconciled.id != targetSong.id {
                    downloadLogger.info("Reconciled stale song ID \(targetSong.id, privacy: .public) -> \(reconciled.id, privacy: .public)")
                    targetSong = reconciled
                    continue
                }
                guard !Task.isCancelled, taskGeneration == generation else { return }
                failure = Failure(error: navError)
                return
            } catch {
                guard !Task.isCancelled,
                      !(error is CancellationError),
                      taskGeneration == generation else { return }
                failure = Failure(error: error)
                return
            }
        }
    }

    private func fetchDownloadFile(
        songID: String,
        configuration: ServerConfiguration
    ) async throws -> NavidromeDownload {
        let client = NavidromeClient.shared(for: configuration)
#if os(iOS)
        if !usesCustomRootForTesting {
            let allowsCellular = settings?.downloadOverCellular ?? false
            let url = try await client.downloadURL(for: songID)
            return try await IOSBackgroundDownloadCoordinator.shared.download(
                url: url,
                allowsCellular: allowsCellular
            )
        }
#endif
        return try await client.download(songID: songID)
    }

    private func finishDownload(songID: String, generation taskGeneration: Int) {
        guard taskGeneration == generation else { return }
        tasksBySongID.removeValue(forKey: songID)
        downloadingSongIDs.remove(songID)
        startPendingDownloads()
    }

    private func store(
        _ download: NavidromeDownload,
        songID: String,
        song: Song,
        directoryURL: URL
    ) throws {
        _ = StoragePaths.prepareDirectory(directoryURL, excludeFromBackup: true, fileManager: fileManager)
        let filename = "\(Self.hash(songID)).\(fileExtension(for: download))"
        let destinationURL = directoryURL.appendingPathComponent(filename)
        if fileManager.fileExists(atPath: destinationURL.path) {
            try fileManager.removeItem(at: destinationURL)
        }
        try fileManager.moveItem(at: download.temporaryURL, to: destinationURL)

        let previousFilename = filenamesBySongID.updateValue(filename, forKey: songID)
        let previousSong = songsBySongID.updateValue(
            song.withArtwork(coverArtID: song.coverArtID, localArtworkURL: nil),
            forKey: songID
        )
        do {
            try persistManifest()
            downloadedSongIDs.insert(songID)
            refreshOfflineLibrary()
        } catch {
            if let previousFilename {
                filenamesBySongID[songID] = previousFilename
            } else {
                filenamesBySongID.removeValue(forKey: songID)
            }
            if let previousSong {
                songsBySongID[songID] = previousSong
            } else {
                songsBySongID.removeValue(forKey: songID)
            }
            try? fileManager.removeItem(at: destinationURL)
            throw error
        }
    }

    private func cacheArtwork(
        for song: Song,
        directoryURL: URL,
        generation taskGeneration: Int
    ) async {
        guard artworkFilenamesByAlbumID[song.albumID] == nil,
              !downloadingArtworkAlbumIDs.contains(song.albumID),
              let reference = song.artworkReference else { return }

        downloadingArtworkAlbumIDs.insert(song.albumID)
        defer { downloadingArtworkAlbumIDs.remove(song.albumID) }

        do {
            guard let data = await ArtworkCache.shared.data(for: reference),
                  taskGeneration == generation,
                  !Task.isCancelled else { return }

            let filename = "artwork-\(Self.hash(song.albumID)).image"
            try data.write(
                to: directoryURL.appendingPathComponent(filename),
                options: StoragePaths.atomicWriteOptions
            )
            artworkFilenamesByAlbumID[song.albumID] = filename
            try persistManifest()
            refreshOfflineLibrary()
        } catch {
            return
        }
    }

    private func activateCurrentProfile(forceReload: Bool = false) {
        guard let configuration = configurationStore.configuration else {
            resetActiveProfile()
            return
        }
        let identifier = configuration.profileIdentifier
        guard forceReload || identifier != activeProfileIdentifier else { return }

        cancelDownloads()
        activeProfileIdentifier = identifier
        activeDirectoryURL = downloadsRootURL
            .appendingPathComponent(identifier, isDirectory: true)
        streamCache.activate(profileID: identifier)
        loadManifest()
    }

    private func resetActiveProfile() {
        guard activeProfileIdentifier != nil
                || !downloadedSongIDs.isEmpty
                || !downloadingSongIDs.isEmpty else { return }
        cancelDownloads()
        activeProfileIdentifier = nil
        activeDirectoryURL = nil
        streamCache.activate(profileID: nil)
        filenamesBySongID = [:]
        songsBySongID = [:]
        artworkFilenamesByAlbumID = [:]
        downloadingArtworkAlbumIDs = []
        downloadedSongIDs = []
        offlineAlbums = []
    }

    private func cancelDownloads() {
        streamingCaches.values.forEach { $0.cancel() }
        streamingCaches.removeAll()
        streamingTokens.removeAll()
        pinnedStreamingSongIDs.removeAll()
        generation += 1
        tasksBySongID.values.forEach { $0.cancel() }
        tasksBySongID = [:]
        pendingSongs = []
        downloadingSongIDs = []
        downloadingArtworkAlbumIDs = []
        updateBackgroundTask()
    }

    private func loadManifest() {
        guard let directoryURL = activeDirectoryURL else {
            filenamesBySongID = [:]
            songsBySongID = [:]
            artworkFilenamesByAlbumID = [:]
            downloadedSongIDs = []
            offlineAlbums = []
            return
        }
        guard let data = try? Data(
            contentsOf: directoryURL.appendingPathComponent("manifest.json")
        ) else {
            filenamesBySongID = [:]
            songsBySongID = [:]
            artworkFilenamesByAlbumID = [:]
            downloadedSongIDs = []
            offlineAlbums = []
            return
        }

        let manifest = (try? OfflineLibraryManifest.decode(data))?
            .validated(in: directoryURL, fileManager: fileManager)
            ?? OfflineLibraryManifest(
                version: 1,
                filenamesBySongID: [:],
                songsBySongID: [:],
                artworkFilenamesByAlbumID: [:]
            )

        filenamesBySongID = manifest.filenamesBySongID
        songsBySongID = manifest.songsBySongID
        artworkFilenamesByAlbumID = manifest.artworkFilenamesByAlbumID
        downloadedSongIDs = Set(filenamesBySongID.keys)
        refreshOfflineLibrary()
    }

    private func persistManifest() throws {
        guard let directoryURL = activeDirectoryURL else { return }
        _ = StoragePaths.prepareDirectory(directoryURL, excludeFromBackup: true, fileManager: fileManager)
        let data = try JSONEncoder().encode(
            OfflineLibraryManifest(
                version: 1,
                filenamesBySongID: filenamesBySongID,
                songsBySongID: songsBySongID,
                artworkFilenamesByAlbumID: artworkFilenamesByAlbumID
            )
        )
        try data.write(
            to: directoryURL.appendingPathComponent("manifest.json"),
            options: StoragePaths.atomicWriteOptions
        )
    }

    private func refreshOfflineLibrary() {
        let albumIDs = Set(
            songsBySongID.values
                .filter { downloadedSongIDs.contains($0.id) }
                .map(\.albumID)
        )
        offlineAlbums = albumIDs.compactMap { albumID in
            guard let song = songsBySongID.values.first(where: {
                $0.albumID == albumID && downloadedSongIDs.contains($0.id)
            }) else { return nil }
            return Album(
                id: albumID,
                title: song.albumTitle,
                artist: song.artist,
                coverArtID: song.coverArtID,
                localArtworkURL: localArtworkURL(for: albumID),
                lastPlayed: nil
            )
        }
        .sortedByLastPlayed()
    }

    private func localArtworkURL(for albumID: String) -> URL? {
        guard let directoryURL = activeDirectoryURL,
              let filename = artworkFilenamesByAlbumID[albumID] else { return nil }
        let url = directoryURL.appendingPathComponent(filename)
        return fileManager.fileExists(atPath: url.path) ? url : nil
    }

    private func removeArtworkIfUnused(albumID: String, directoryURL: URL) {
        let hasRemainingSongs = songsBySongID.values.contains {
            $0.albumID == albumID && downloadedSongIDs.contains($0.id)
        }
        guard !hasRemainingSongs,
              let filename = artworkFilenamesByAlbumID.removeValue(forKey: albumID) else {
            return
        }
        try? fileManager.removeItem(at: directoryURL.appendingPathComponent(filename))
    }

    private func fileExtension(for download: NavidromeDownload) -> String {
        if let mimeType = download.mimeType,
           let preferredExtension = UTType(mimeType: mimeType)?.preferredFilenameExtension,
           let fileExtension = Self.validatedFileExtension(preferredExtension) {
            return fileExtension
        }
        if let suggestedFilename = download.suggestedFilename,
           let fileExtension = Self.validatedFileExtension(
            URL(fileURLWithPath: suggestedFilename).pathExtension
           ),
           fileExtension != "view" {
            return fileExtension
        }
        return "audio"
    }

    private static func validatedFileExtension(_ value: String) -> String? {
        let value = value.lowercased()
        guard !value.isEmpty,
              value.count <= 10,
              value.unicodeScalars.allSatisfy(
                CharacterSet.alphanumerics.contains
              ) else { return nil }
        return value
    }

    private static func downloadsRootURL(fileManager: FileManager) -> URL {
        StoragePaths.downloadsRoot(fileManager: fileManager)
    }

    nonisolated static func profileIdentifier(for configuration: ServerConfiguration) -> String {
        configuration.profileIdentifier
    }

    private nonisolated static func hash(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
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

    private func updateBackgroundTask() {
#if os(iOS)
        let hasWork = !pendingSongs.isEmpty
            || !tasksBySongID.isEmpty
            || !downloadingSongIDs.isEmpty
        if hasWork {
            beginBackgroundTask()
        } else {
            endBackgroundTask()
        }
#endif
    }

#if os(iOS)
    private func beginBackgroundTask() {
        guard backgroundTaskID == .invalid else { return }
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "YoruneDownloads") { [weak self] in
            Task { @MainActor [weak self] in
                // Gracefully end assertion; background URLSession tasks continue in nsurlsessiond.
                self?.endBackgroundTask()
            }
        }
    }

    private func endBackgroundTask() {
        guard backgroundTaskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTaskID)
        backgroundTaskID = .invalid
    }
#endif
}
