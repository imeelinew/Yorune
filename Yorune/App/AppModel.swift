import AVFoundation
import Combine
import Foundation
import MediaPlayer
import OSLog

#if canImport(AppKit)
import AppKit
private typealias NowPlayingImage = NSImage
#elseif canImport(UIKit)
import UIKit
private typealias NowPlayingImage = UIImage
#endif

private let playbackLogger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "Yorune",
    category: "Playback"
)

struct PlaybackStateSnapshot: Codable, Equatable {
    let serverURL: String
    let username: String
    let queue: [Song]
    let currentIndex: Int
    let elapsedTime: Double

    func restored(for configuration: ServerConfiguration) -> RestoredPlaybackState? {
        guard serverURL == configuration.serverURL,
              username == configuration.username,
              queue.indices.contains(currentIndex) else { return nil }
        let song = queue[currentIndex]
        let duration = song.duration.isFinite ? max(song.duration, 0) : 0
        let elapsed = elapsedTime.isFinite ? max(elapsedTime, 0) : 0
        return RestoredPlaybackState(
            queue: queue,
            currentIndex: currentIndex,
            duration: duration,
            elapsedTime: duration > 0 ? min(elapsed, duration) : 0
        )
    }
}

struct RestoredPlaybackState: Equatable {
    let queue: [Song]
    let currentIndex: Int
    let duration: Double
    let elapsedTime: Double
}

struct PendingScrobble: Codable, Equatable {
    let songID: String
    let timestamp: Date
}

enum PlaybackURLResolver {
    static func resolve(
        localURL: URL?,
        remoteURL: () async throws -> URL
    ) async throws -> URL {
        if let localURL { return localURL }
        return try await remoteURL()
    }
}

@MainActor
final class PlaybackProgress: ObservableObject {
    @Published fileprivate(set) var elapsedTime = 0.0
}

@MainActor
final class PlaybackVolume: ObservableObject {
    @Published fileprivate(set) var value: Double

    init(value: Double) {
        self.value = value
    }
}

@MainActor
final class AppModel: ObservableObject {
    let settings: AppSettings
    let configurationStore: ServerConfigurationStore
    let library: AlbumLibraryStore
    let downloads: DownloadStore
    let playback: PlaybackController
#if os(macOS)
    let updateService: UpdateService
#endif

    private var cancellables = Set<AnyCancellable>()
    private var lifecycleObservers: [NSObjectProtocol] = []

#if os(macOS)
    private lazy var settingsWindowController = YoruneSettingsWindowController(
        settings: settings,
        configurationStore: configurationStore,
        library: library,
        downloads: downloads,
        playback: playback,
        updateService: updateService
    )
#endif

    init() {
        StoragePaths.performStartupMaintenance()

        let settings = AppSettings()
        let configurationStore = ServerConfigurationStore()
        ArtworkCache.shared.configure(with: configurationStore.configuration)

        let library = AlbumLibraryStore(configurationStore: configurationStore)
        let downloads = DownloadStore(configurationStore: configurationStore, settings: settings)
        let playback = PlaybackController(
            configurationStore: configurationStore,
            downloads: downloads,
            settings: settings
        )

        downloads.songReconciler = { [weak library] staleSong in
            await library?.reconcileStaleSong(staleSong)
        }
        playback.songReconciler = { [weak library] staleSong in
            await library?.reconcileStaleSong(staleSong)
        }

        self.settings = settings
        self.configurationStore = configurationStore
        self.library = library
        self.downloads = downloads
        self.playback = playback
#if os(macOS)
        let updateService = UpdateService()
        updateService.onWillRelaunch = { [weak playback] in
            playback?.persistPlaybackStateNow()
        }
        self.updateService = updateService
        updateService.start()
#endif

        configurationStore.$configuration
            .sink { config in
                ArtworkCache.shared.configure(with: config)
            }
            .store(in: &cancellables)

        settings.objectWillChange
            .sink { [weak self] in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        settings.$streamCacheLimitMB
            .dropFirst()
            .sink { [weak downloads] _ in
                downloads?.streamCache.evictIfNeeded()
            }
            .store(in: &cancellables)

#if os(macOS)
        updateService.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)
#endif

        playback.$currentSong
            .combineLatest(playback.$queue, playback.$repeatMode)
            .sink { [weak self] _, _, _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        // Root alerts read these nested stores through AppModel.
        playback.$failure
            .dropFirst()
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

        downloads.$failure
            .dropFirst()
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

        registerAppLifecycleObservers()
        settings.appearance.apply()
    }

    deinit {
        lifecycleObservers.forEach(NotificationCenter.default.removeObserver)
    }

    func showSettings() {
#if os(macOS)
        settingsWindowController.show()
#endif
    }

    func handleBackgroundTransition() {
        library.pausePrefetch()
        playback.persistPlaybackStateNow()
    }

    private func registerAppLifecycleObservers() {
#if os(macOS)
        let resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.playback.persistPlaybackStateNow()
            }
        }
        let activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.library.reload()
            }
        }
        lifecycleObservers = [resignObserver, activeObserver]
#elseif os(iOS)
        let resignObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.playback.persistPlaybackStateNow()
            }
        }
        let bgObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleBackgroundTransition()
            }
        }
        let terminateObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.playback.persistPlaybackStateNow()
            }
        }
        lifecycleObservers = [resignObserver, bgObserver, terminateObserver]
#endif
    }
}

@MainActor
final class PlaybackController: ObservableObject {
    enum RepeatMode: Int {
        case off
        case all
        case one
    }

    struct PlaybackFailure: Identifiable, Equatable {
        let id = UUID()
        let message: String?

        static let unableToPlay = PlaybackFailure(message: nil)

        static func from(_ error: Error?) -> PlaybackFailure {
            guard let error else { return .unableToPlay }
            let localized = error as? LocalizedError
            let combined = [localized?.errorDescription ?? error.localizedDescription, localized?.recoverySuggestion]
                .compactMap { value in
                    guard let value, !value.isEmpty else { return nil }
                    return value
                }
                .joined(separator: "\n\n")
            return PlaybackFailure(message: combined.isEmpty ? nil : combined)
        }
    }

    @Published private(set) var currentSong: Song?
    @Published private(set) var isPlaying = false
    @Published private(set) var isBuffering = false
    /// 播放进度单独发布：每 0.5 秒更新一次，避免整个视图树重绘。
    let progress = PlaybackProgress()
    /// 音量单独发布：避免拖动音量滑杆时重绘网格、详情页与队列栏。
    let volumeState: PlaybackVolume
    var volume: Double { volumeState.value }

    private(set) var elapsedTime: Double {
        get { progress.elapsedTime }
        set {
            guard progress.elapsedTime != newValue else { return }
            progress.elapsedTime = newValue
        }
    }
    @Published private(set) var duration = 0.0
    @Published private(set) var isShuffling: Bool
    @Published private(set) var repeatMode: RepeatMode
    @Published private(set) var queue: [Song] = []
    @Published private(set) var isQueuePresented = false
    /// 本机记录的专辑最近播放时间，用于"最近收听"排序。
    @Published private(set) var recentAlbumPlays: [String: Date] = [:]
    @Published var failure: PlaybackFailure?

    /// Optional callback wired by `AppModel` to reconcile stale song IDs on Subsonic `error=70`.
    var songReconciler: (@MainActor (Song) async -> Song?)?

    private let configurationStore: ServerConfigurationStore
    private let downloads: DownloadStore
    private let settings: AppSettings?
    private var player: AVPlayer?
    private var streamingCache: StreamingAudioCache?
    private var currentIndex: Int?
    private var loadingTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var artworkTask: Task<Void, Never>?
    private var endObserver: NSObjectProtocol?
    private var failureObserver: NSObjectProtocol?
    private var stallObserver: NSObjectProtocol?
    private var accessLogObserver: NSObjectProtocol?
    private var errorLogObserver: NSObjectProtocol?
    private var timeObserver: Any?
    private var playerStateCancellable: AnyCancellable?
    private var itemStateCancellable: AnyCancellable?
    private var networkCancellable: AnyCancellable?
    private var remoteCommandTargets: [(MPRemoteCommand, Any)] = []
    private var nowPlayingArtwork: MPMediaItemArtwork?
#if os(iOS)
    private var audioSessionObservers: [NSObjectProtocol] = []
    private var wasPlayingBeforeInterruption = false
    private var isAudioSessionInterrupted = false
    private var transitionBackgroundTaskID = UIBackgroundTaskIdentifier.invalid
#endif
    private var lastNowPlayingSecond = -1
    private var retryAttempt = 0
    private var isRetryScheduled = false
    private var waitingForNetworkRecovery = false
    private var reconciledCurrentSongID: String?
    private var pendingSeekOnReady = 0.0
    private var seekRequestID = 0
    private var pendingObservedSeek: (target: Double, requestID: Int)?
    private var playbackIntent = false
    /// Local files bypass AVPlayer's network-stall waiting state.
    private var currentPlaybackIsLocal = false
    private var isPreparingPlayerItem = false
    private var playbackRequestedAt: ContinuousClock.Instant?
    private var playbackStartPosition = 0.0
    private var currentSongScrobbleSubmitted = false
    private var currentSongAccumulatedSeconds = 0.0
    private var lastTimeSampleSeconds: Double?
    private var pendingScrobbles: [PendingScrobble] = []
    private let isMutedForUITesting = ProcessInfo.processInfo.environment["YORUNE_UI_TEST_MUTED"] == "1"

    private static let maxPlaybackRetries = 3
    private static let retryBackoffSeconds: [Double] = [1.0, 2.0, 4.0]

    private enum DefaultsKey {
        static let volume = "playback.volume"
        static let shuffle = "playback.shuffle"
        static let repeatMode = "playback.repeatMode"
        static let state = "playback.state"
        static let recentAlbumPlays = "playback.recentAlbumPlays"
        static let pendingScrobbles = "playback.pendingScrobbles"
    }

    /// macOS 直接使用应用内音量；iOS 交给系统音量控制，播放器保持满增益。
    private var playerGain: Float {
        if isMutedForUITesting { return 0 }
#if os(iOS)
        return 1
#else
        return Float(volumeState.value)
#endif
    }

    private var shouldPlayCurrentItem: Bool {
#if os(iOS)
        playbackIntent && !isAudioSessionInterrupted
#else
        playbackIntent
#endif
    }

    var canGoPrevious: Bool {
        currentSong != nil
    }

    var canGoPreviousTrack: Bool {
        guard let currentIndex else { return false }
        return currentIndex > queue.startIndex
    }

    var canGoNextTrack: Bool {
        guard let currentIndex else { return false }
        return queue.indices.contains(currentIndex + 1)
    }

    var canGoNext: Bool {
        guard let currentIndex else { return false }
        return queue.indices.contains(currentIndex + 1) || (repeatMode == .all && queue.count > 1)
    }

    var upcomingSongs: [Song] {
        guard let currentIndex, queue.indices.contains(currentIndex + 1) else { return [] }
        return Array(queue[(currentIndex + 1)...])
    }

    init(
        configurationStore: ServerConfigurationStore,
        downloads: DownloadStore,
        settings: AppSettings? = nil
    ) {
        self.configurationStore = configurationStore
        self.downloads = downloads
        self.settings = settings
        let defaults = UserDefaults.standard
        let savedVolume = defaults.object(forKey: DefaultsKey.volume) as? Double ?? 1
        let clampedVolume = savedVolume.isFinite ? min(max(savedVolume, 0), 1) : 1
        self.volumeState = PlaybackVolume(value: clampedVolume)
        self.isShuffling = defaults.bool(forKey: DefaultsKey.shuffle)
        self.repeatMode = RepeatMode(
            rawValue: defaults.integer(forKey: DefaultsKey.repeatMode)
        ) ?? .off
        restorePlaybackState(from: defaults)
        restoreRecentAlbumPlays(from: defaults)
        restorePendingScrobbles(from: defaults)
#if os(iOS)
        configureAudioSession()
#endif
        configureRemoteCommands()
        updateRemoteCommandModes()
        updateRemoteCommandAvailability()
        observeNetworkRecovery()
        if let currentSong, downloads.playableLocalURL(for: currentSong.id) != nil {
            loadCurrentSong(resumeAt: elapsedTime, shouldPlay: false)
        }
    }

    deinit {
        streamingCache?.releasePlayback()
        loadingTask?.cancel()
        retryTask?.cancel()
        artworkTask?.cancel()
        if let timeObserver {
            player?.removeTimeObserver(timeObserver)
        }
        [endObserver, failureObserver, stallObserver, accessLogObserver, errorLogObserver]
            .compactMap { $0 }
            .forEach(NotificationCenter.default.removeObserver)
        for (command, target) in remoteCommandTargets {
            command.removeTarget(target)
        }
#if os(iOS)
        audioSessionObservers.forEach(NotificationCenter.default.removeObserver)
#endif
    }

    func persistPlaybackStateNow() {
        persistPlaybackState()
    }

    func play(_ song: Song, in songs: [Song]) {
        guard let index = songs.firstIndex(where: { $0.id == song.id }) else {
            playbackLogger.error("Requested song is missing from the queue")
            return
        }
        playbackLogger.info("Playback requested")
        retryTask?.cancel()
        retryTask = nil
        isRetryScheduled = false
        waitingForNetworkRecovery = false
        if isShuffling {
            queue = [song] + songs.filter { $0.id != song.id }.shuffled()
            currentIndex = queue.startIndex
        } else {
            queue = songs
            currentIndex = index
        }
        retryAttempt = 0
        reconciledCurrentSongID = nil
        loadCurrentSong(resumeAt: 0)
        updateRemoteCommandAvailability()
    }

    func togglePlayback() {
        if isPlaying {
            pause()
        } else {
            resume()
        }
    }

    func resume() {
#if os(iOS)
        guard activateAudioSession() else {
            handleAudioActivationFailure()
            return
        }
#endif
        playbackIntent = true
        waitingForNetworkRecovery = false
        streamingCache?.setPaused(false)
        if duration > 0, elapsedTime >= duration {
            invalidatePendingObservedSeek()
            player?.seek(to: .zero)
            elapsedTime = 0
            pendingSeekOnReady = 0
        }
        guard let player, player.currentItem != nil,
              player.status != .failed, player.currentItem?.status != .failed else {
            if currentSong != nil {
                retryAttempt = 0
                loadCurrentSong(resumeAt: elapsedTime)
            }
            return
        }
        startPlayer()
        isPlaying = true
        updateNowPlayingInfo()
    }

    func pause() {
        playbackIntent = false
        waitingForNetworkRecovery = false
        streamingCache?.setPaused(true)
#if os(iOS)
        if isAudioSessionInterrupted {
            wasPlayingBeforeInterruption = false
        }
#endif
        player?.pause()
        isPlaying = false
        isBuffering = false
        updateNowPlayingInfo()
        persistPlaybackState()
    }

    func playPrevious() {
        playPrevious(restartCurrent: true)
    }

    /// Swiping changes tracks even when the current song has played for over three seconds.
    func playPreviousTrack() {
        guard canGoPreviousTrack else { return }
        playPrevious(restartCurrent: false)
    }

    func playNextTrack() {
        guard canGoNextTrack else { return }
        playNext()
    }

    private func playPrevious(restartCurrent: Bool) {
        guard let currentIndex else { return }
        if restartCurrent, elapsedTime > 3 {
            invalidatePendingObservedSeek()
            player?.seek(to: .zero)
            elapsedTime = 0
            pendingSeekOnReady = 0
            updateNowPlayingInfo()
            persistPlaybackState()
            return
        }

        if currentIndex == queue.startIndex {
            guard repeatMode == .all, queue.count > 1 else {
                invalidatePendingObservedSeek()
                player?.seek(to: .zero)
                elapsedTime = 0
                pendingSeekOnReady = 0
                updateNowPlayingInfo()
                persistPlaybackState()
                return
            }
            self.currentIndex = queue.index(before: queue.endIndex)
            retryAttempt = 0
            reconciledCurrentSongID = nil
            loadCurrentSong(resumeAt: 0)
            return
        }

        self.currentIndex = queue.index(before: currentIndex)
        retryAttempt = 0
        reconciledCurrentSongID = nil
        loadCurrentSong(resumeAt: 0)
    }

    func playNext() {
        guard let currentIndex else { return }
        if queue.indices.contains(currentIndex + 1) {
            self.currentIndex = queue.index(after: currentIndex)
        } else if repeatMode == .all, queue.count > 1 {
            self.currentIndex = queue.startIndex
        } else {
            return
        }
        retryAttempt = 0
        reconciledCurrentSongID = nil
        loadCurrentSong(resumeAt: 0)
    }

    func toggleShuffle() {
        isShuffling.toggle()
        UserDefaults.standard.set(isShuffling, forKey: DefaultsKey.shuffle)
        if isShuffling, let currentIndex, queue.indices.contains(currentIndex + 1) {
            let played = Array(queue[...currentIndex])
            let upcoming = Array(queue[(currentIndex + 1)...]).shuffled()
            queue = played + upcoming
        }
        updateRemoteCommandModes()
        persistPlaybackState()
    }

    func cycleRepeatMode() {
        switch repeatMode {
        case .off:
            repeatMode = .all
        case .all:
            repeatMode = .one
        case .one:
            repeatMode = .off
        }
        UserDefaults.standard.set(repeatMode.rawValue, forKey: DefaultsKey.repeatMode)
        updateRemoteCommandModes()
        updateRemoteCommandAvailability()
    }

    func seek(to time: Double) {
        let item = player?.currentItem
        performSeek(to: time) { [weak self, weak item] in
            guard let self, let item,
                  player?.currentItem === item,
                  playbackIntent else { return }
            startPlayer()
        }
    }

    private func performSeek(to time: Double, completion: (() -> Void)? = nil) {
        let target = min(max(time, 0), duration)
        lastTimeSampleSeconds = target
        if let player {
            seekRequestID &+= 1
            let requestID = seekRequestID
            pendingObservedSeek = (target, requestID)
            player.seek(
                to: CMTime(seconds: target, preferredTimescale: 600),
                toleranceBefore: .zero,
                toleranceAfter: .zero
            ) { [weak self] finished in
                Task { @MainActor [weak self] in
                    guard let self,
                          self.seekRequestID == requestID else { return }
                    self.pendingObservedSeek = nil
                    if finished {
                        self.elapsedTime = target
                    } else if let actual = self.player?.currentTime().seconds, actual.isFinite {
                        self.elapsedTime = max(actual, 0)
                    }
                    completion?()
                }
            }
        } else {
            pendingSeekOnReady = target
        }
        elapsedTime = target
        updateNowPlayingInfo()
        persistPlaybackState()
    }

    private func invalidatePendingObservedSeek() {
        seekRequestID &+= 1
        pendingObservedSeek = nil
    }

    func setVolume(_ value: Double) {
        guard value.isFinite else { return }
        let clamped = min(max(value, 0), 1)
        volumeState.value = clamped
        player?.volume = playerGain
        UserDefaults.standard.set(clamped, forKey: DefaultsKey.volume)
    }

    func playNext(_ song: Song) {
        guard let currentIndex else {
            play(song, in: [song])
            return
        }
        guard song.id != currentSong?.id else { return }
        queue.removeAll { $0.id == song.id }
        guard let currentSong,
              let refreshedIndex = queue.firstIndex(where: { $0.id == currentSong.id }) else {
            queue.insert(song, at: min(currentIndex + 1, queue.endIndex))
            updateRemoteCommandAvailability()
            persistPlaybackState()
            return
        }
        self.currentIndex = refreshedIndex
        queue.insert(song, at: queue.index(after: refreshedIndex))
        updateRemoteCommandAvailability()
        persistPlaybackState()
    }

    func addToQueue(_ song: Song) {
        guard currentSong != nil else {
            play(song, in: [song])
            return
        }
        guard !queue.contains(where: { $0.id == song.id }) else { return }
        queue.append(song)
        updateRemoteCommandAvailability()
        persistPlaybackState()
    }

    func playQueuedSong(_ song: Song) {
        guard let index = queue.firstIndex(where: { $0.id == song.id }) else { return }
        currentIndex = index
        retryAttempt = 0
        reconciledCurrentSongID = nil
        loadCurrentSong(resumeAt: 0)
    }

    func moveQueuedSong(_ songID: String, relativeTo destinationID: String, placeAfter: Bool) {
        guard songID != destinationID,
              let currentIndex,
              let sourceIndex = queue.firstIndex(where: { $0.id == songID }),
              sourceIndex > currentIndex,
              let initialDestinationIndex = queue.firstIndex(where: { $0.id == destinationID }),
              initialDestinationIndex > currentIndex else { return }

        let song = queue.remove(at: sourceIndex)
        guard let destinationIndex = queue.firstIndex(where: { $0.id == destinationID }) else {
            return
        }
        let insertionIndex = placeAfter
            ? queue.index(after: destinationIndex)
            : destinationIndex
        queue.insert(song, at: min(insertionIndex, queue.endIndex))
        updateRemoteCommandAvailability()
        persistPlaybackState()
    }

    func removeFromQueue(_ song: Song) {
        guard song.id != currentSong?.id else { return }
        guard let removedIndex = queue.firstIndex(where: { $0.id == song.id }) else { return }
        queue.remove(at: removedIndex)
        if let currentIndex, removedIndex < currentIndex {
            self.currentIndex = currentIndex - 1
        }
        updateRemoteCommandAvailability()
        persistPlaybackState()
    }

    func clearUpcoming() {
        guard let currentIndex else { return }
        queue = Array(queue[...currentIndex])
        updateRemoteCommandAvailability()
        persistPlaybackState()
    }

    func moveUpcoming(fromOffsets offsets: IndexSet, toOffset destination: Int) {
        guard let currentIndex, !offsets.isEmpty else { return }
        var upcoming = upcomingSongs
        let movingSongs = offsets.sorted().compactMap { index in
            upcoming.indices.contains(index) ? upcoming[index] : nil
        }
        guard !movingSongs.isEmpty else { return }

        for index in offsets.sorted(by: >) where upcoming.indices.contains(index) {
            upcoming.remove(at: index)
        }
        let removedBeforeDestination = offsets.filter { $0 < destination }.count
        let insertionIndex = min(
            max(destination - removedBeforeDestination, 0),
            upcoming.endIndex
        )
        upcoming.insert(contentsOf: movingSongs, at: insertionIndex)
        queue = Array(queue[...currentIndex]) + upcoming
        updateRemoteCommandAvailability()
        persistPlaybackState()
    }

    func stopAndClearQueue() {
        loadingTask?.cancel()
        loadingTask = nil
        retryTask?.cancel()
        retryTask = nil
        artworkTask?.cancel()
        artworkTask = nil
        itemStateCancellable = nil
        removeItemNotificationObservers()

        player?.pause()
        player?.replaceCurrentItem(with: nil)
        streamingCache?.releasePlayback()
        streamingCache = nil
        invalidatePendingObservedSeek()
        currentPlaybackIsLocal = false
        isPreparingPlayerItem = false
        waitingForNetworkRecovery = false
#if os(iOS)
        endTransitionBackgroundTask()
        wasPlayingBeforeInterruption = false
        try? AVAudioSession.sharedInstance().setActive(
            false,
            options: .notifyOthersOnDeactivation
        )
#endif
        currentSong = nil
        currentIndex = nil
        queue = []
        playbackIntent = false
        isPlaying = false
        isBuffering = false
        elapsedTime = 0
        duration = 0
        pendingSeekOnReady = 0
        failure = nil
        retryAttempt = 0
        isRetryScheduled = false
        reconciledCurrentSongID = nil
        currentSongScrobbleSubmitted = false
        currentSongAccumulatedSeconds = 0
        lastTimeSampleSeconds = nil
        nowPlayingArtwork = nil
        lastNowPlayingSecond = -1
        isQueuePresented = false
        UserDefaults.standard.removeObject(forKey: DefaultsKey.state)
        updateRemoteCommandAvailability()
    }

    func toggleQueueInspector() {
        isQueuePresented.toggle()
    }

    func retryPlayback() {
        failure = nil
        retryAttempt = 0
        waitingForNetworkRecovery = false
        reconciledCurrentSongID = nil
        loadCurrentSong(resumeAt: elapsedTime)
    }

    func dismissFailure() {
        failure = nil
    }

    private func loadCurrentSong(resumeAt time: Double, shouldPlay: Bool = true) {
        playbackRequestedAt = shouldPlay ? .now : nil
        playbackStartPosition = time
        loadingTask?.cancel()
        retryTask?.cancel()
        retryTask = nil
        isRetryScheduled = false
        waitingForNetworkRecovery = false
        invalidatePendingObservedSeek()
        guard let currentIndex, queue.indices.contains(currentIndex) else {
            playbackLogger.error("Playback queue position is invalid")
            return
        }
        let queuedSong = queue[currentIndex]
        let song = downloads.offlineSong(for: queuedSong.id) ?? queuedSong
        if song != queuedSong {
            queue[currentIndex] = song
        }

        let network = NetworkMonitor.shared.currentSnapshot
        let quality = settings?.effectiveStreamQuality(for: network) ?? .original
        let localURL = downloads.playableLocalURL(for: song.id, quality: quality)

#if os(iOS)
        if shouldPlay && localURL == nil {
            beginTransitionBackgroundTask()
        }
#endif

        detachCurrentPlayerItem()
        isPreparingPlayerItem = false
        guard localURL != nil || configurationStore.configuration != nil else {
            playbackLogger.error("Server configuration is unavailable")
            playbackIntent = false
            isPlaying = false
            isBuffering = false
            failure = PlaybackFailure.from(ServerConfigurationError.invalid)
#if os(iOS)
            endTransitionBackgroundTask()
#endif
            return
        }

        currentPlaybackIsLocal = localURL != nil
        isPreparingPlayerItem = localURL == nil
        currentSong = song
        elapsedTime = time
        duration = song.duration
        pendingSeekOnReady = time
        playbackIntent = shouldPlay
        currentSongScrobbleSubmitted = false
        currentSongAccumulatedSeconds = 0
        lastTimeSampleSeconds = time
#if os(iOS)
        if shouldPlay, !activateAudioSession() {
            handleAudioActivationFailure()
            return
        }
#endif
        let startsImmediately = shouldPlayCurrentItem
        if shouldPlay {
            recordAlbumPlay(song.albumID)
            sendNowPlayingScrobble(for: song)
        }
        isPlaying = startsImmediately
        isBuffering = startsImmediately && localURL == nil
        failure = nil
        lastNowPlayingSecond = -1
        loadNowPlayingArtwork(for: song)
        updateRemoteCommandAvailability()
        updateNowPlayingInfo()
        persistPlaybackState()

        if let localURL {
            installPlayerItem(at: localURL, isLocal: true)
            return
        }

        loadingTask = Task { [weak self] in
            guard let self else { return }

            do {
                guard let configuration = configurationStore.configuration else {
                    throw ServerConfigurationError.invalid
                }
                let client = NavidromeClient.shared(for: configuration)
                let url = try await client.streamURL(for: song.id, quality: quality)
                guard !Task.isCancelled else { return }
                let cache = try downloads.makeStreamingCache(for: song, url: url, quality: quality)
                if !playbackIntent {
                    cache.setPaused(true)
                }
                streamingCache = cache
                installPlayerItem(at: url, isLocal: false, asset: cache.asset)
            } catch {
                guard !Task.isCancelled else { return }
                isPreparingPlayerItem = false
                playbackLogger.error("Playback setup failed: \(String(describing: error), privacy: .public)")
                handlePlaybackFailure(error: error)
            }
        }
    }

    private func installPlayerItem(at url: URL, isLocal: Bool, asset: AVURLAsset? = nil) {
        currentPlaybackIsLocal = isLocal
        isPreparingPlayerItem = false
        let item = asset.map { AVPlayerItem(asset: $0) } ?? AVPlayerItem(url: url)
        if !isLocal {
#if os(iOS)
            // Generous forward buffer absorbs cellular jitter while playImmediately(atRate: 1) keeps instant start.
            item.preferredForwardBufferDuration = 12
#else
            item.preferredForwardBufferDuration = 2
#endif
        }
        if let player, player.status != .failed {
            player.automaticallyWaitsToMinimizeStalling = !isLocal
            player.replaceCurrentItem(with: item)
        } else {
            discardPlayer()
            let player = AVPlayer(playerItem: item)
            player.automaticallyWaitsToMinimizeStalling = !isLocal
            self.player = player
            observePlayer(player)
        }
        player?.volume = playerGain
        observeItem(item)
        if playbackIntent, pendingSeekOnReady <= 0 {
            startPlayer()
        } else {
            player?.pause()
        }
        playbackLogger.info("Player item installed from \(isLocal ? "local storage" : "the server")")
    }

    private func startPlayer() {
        guard shouldPlayCurrentItem,
              !isPreparingPlayerItem,
              pendingSeekOnReady <= 0,
              pendingObservedSeek == nil,
              let player else { return }
        // Bypass the initial 'can this play to the end without stalling?' wait.
        // Keep automaticallyWaitsToMinimizeStalling enabled for remote items so
        // buffering and resumption still work if the connection later runs dry.
        player.playImmediately(atRate: 1)
    }

    private func observePlayer(_ player: AVPlayer) {
        observeTime(player)
        playerStateCancellable = player.publisher(for: \.timeControlStatus)
            .receive(on: RunLoop.main)
            .sink { [weak self] status in
                Task { @MainActor [weak self] in
                    self?.handleTimeControlStatus(status)
                }
            }
    }

    private func removeItemNotificationObservers() {
        [endObserver, failureObserver, stallObserver, accessLogObserver, errorLogObserver]
            .compactMap { $0 }
            .forEach(NotificationCenter.default.removeObserver)
        endObserver = nil
        failureObserver = nil
        stallObserver = nil
        accessLogObserver = nil
        errorLogObserver = nil
    }

    private func detachCurrentPlayerItem() {
        itemStateCancellable = nil
        removeItemNotificationObservers()
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        streamingCache?.releasePlayback()
        streamingCache = nil
    }

    /// A failed player or a media-services reset needs a new AVPlayer instance.
    private func discardPlayer() {
        playerStateCancellable = nil
        if let timeObserver {
            player?.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
    }

    private func observeItem(_ item: AVPlayerItem) {
        removeItemNotificationObservers()

        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self, weak item] _ in
            Task { @MainActor [weak self, weak item] in
                guard let self, let item, player?.currentItem === item else { return }
                if let song = currentSong, !currentSongScrobbleSubmitted {
                    submitScrobble(for: song)
                }
                if repeatMode == .one {
                    invalidatePendingObservedSeek()
                    player?.seek(to: .zero)
                    elapsedTime = 0
                    currentSongScrobbleSubmitted = false
                    currentSongAccumulatedSeconds = 0
                    startPlayer()
                } else if canGoNext {
                    playNext()
                } else {
                    elapsedTime = duration
                    pause()
                }
            }
        }

        failureObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self, weak item] notification in
            let itemError = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            Task { @MainActor [weak self, weak item] in
                guard let self, let item, player?.currentItem === item else { return }
                let resolvedError = itemError ?? item.error
                playbackLogger.error(
                    "AVPlayerItem failed to play to end: \(String(describing: resolvedError), privacy: .public)"
                )
                handlePlaybackFailure(error: resolvedError)
            }
        }

        stallObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.playbackStalledNotification,
            object: item,
            queue: .main
        ) { [weak self, weak item] _ in
            Task { @MainActor [weak self, weak item] in
                guard let self, let item, player?.currentItem === item else { return }
                playbackLogger.warning("AVPlayerItem playback stalled at \(self.elapsedTime, privacy: .public)s")
            }
        }

        errorLogObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.newErrorLogEntryNotification,
            object: item,
            queue: .main
        ) { [weak item] _ in
            guard let item else { return }
            if #available(macOS 27.0, iOS 27.0, *) {
                item.fetchErrorLog { log in
                    if let event = log?.events.last {
                        playbackLogger.error(
                            "AVPlayerItem errorLog: domain=\(event.errorDomain, privacy: .public) code=\(event.errorStatusCode) comment=\(event.errorComment ?? "", privacy: .public)"
                        )
                    }
                }
            } else if let event = item.errorLog()?.events.last {
                playbackLogger.error(
                    "AVPlayerItem errorLog: domain=\(event.errorDomain, privacy: .public) code=\(event.errorStatusCode) comment=\(event.errorComment ?? "", privacy: .public)"
                )
            }
        }

        accessLogObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.newAccessLogEntryNotification,
            object: item,
            queue: .main
        ) { [weak item] _ in
            guard let item else { return }
            if #available(macOS 27.0, iOS 27.0, *) {
                item.fetchAccessLog { log in
                    if let event = log?.events.last, event.numberOfStalls > 0 {
                        playbackLogger.info(
                            "AVPlayerItem accessLog: stalls=\(event.numberOfStalls) observedBitrate=\(event.observedBitrate, privacy: .public)"
                        )
                    }
                }
            } else if let event = item.accessLog()?.events.last, event.numberOfStalls > 0 {
                playbackLogger.info(
                    "AVPlayerItem accessLog: stalls=\(event.numberOfStalls) observedBitrate=\(event.observedBitrate, privacy: .public)"
                )
            }
        }

        itemStateCancellable = item.publisher(for: \.status)
            .receive(on: RunLoop.main)
            .sink { [weak self, weak item] status in
                Task { @MainActor [weak self, weak item] in
                    guard let self, let item, player?.currentItem === item else { return }
                    switch status {
                    case .readyToPlay:
                        handleItemReady(item)
                    case .failed:
                        let itemError = item.error
                        playbackLogger.error(
                            "AVPlayerItem status failed: \(String(describing: itemError), privacy: .public)"
                        )
                        handlePlaybackFailure(error: itemError)
                    case .unknown:
                        break
                    @unknown default:
                        break
                    }
                }
            }
    }

    private func observeTime(_ player: AVPlayer) {
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let seconds = time.seconds
                if seconds.isFinite {
                    if let requestedAt = playbackRequestedAt,
                       shouldPlayCurrentItem,
                       pendingSeekOnReady <= 0,
                       pendingObservedSeek == nil,
                       seconds > playbackStartPosition + 0.05 {
                        let latency = requestedAt.duration(to: .now)
                        playbackLogger.info("Playback advanced after \(String(describing: latency), privacy: .public) from \(self.currentPlaybackIsLocal ? "local storage" : "the server")")
                        playbackRequestedAt = nil
#if os(iOS)
                        endTransitionBackgroundTask()
#endif
                    }
                    if let pendingObservedSeek {
                        let reachedTarget = abs(seconds - pendingObservedSeek.target) < 1
                        if reachedTarget {
                            elapsedTime = max(seconds, 0)
                        }
                    } else {
                        elapsedTime = max(seconds, 0)
                    }

                    // Track cumulative played time for Subsonic scrobbling (≥50% or ≥240s).
                    if isPlaying, let last = lastTimeSampleSeconds {
                        let delta = seconds - last
                        if delta > 0 && delta < 2.0 {
                            currentSongAccumulatedSeconds += delta
                        }
                    }
                    lastTimeSampleSeconds = seconds
                    if let song = currentSong,
                       !currentSongScrobbleSubmitted,
                       duration > 0,
                       (currentSongAccumulatedSeconds >= min(240, duration * 0.5)) {
                        submitScrobble(for: song)
                    }
                }

                if let itemDuration = player.currentItem?.duration.seconds,
                   itemDuration.isFinite,
                   itemDuration > 0 {
                    duration = itemDuration
                }

                let nowPlayingSecond = Int(seconds)
                if nowPlayingSecond != lastNowPlayingSecond, nowPlayingSecond.isMultiple(of: 2) {
                    lastNowPlayingSecond = nowPlayingSecond
                    updateNowPlayingInfo()
                }
            }
        }
    }

    private func handleItemReady(_ item: AVPlayerItem) {
        guard player?.currentItem === item else { return }
        let itemDuration = item.duration.seconds
        if itemDuration.isFinite, itemDuration > 0 {
            duration = itemDuration
        }
        let resumeTime = pendingSeekOnReady
        pendingSeekOnReady = 0
        isBuffering = false
        retryAttempt = 0
        waitingForNetworkRecovery = false
#if os(iOS)
        endTransitionBackgroundTask()
#endif
        if resumeTime > 0 {
            performSeek(to: resumeTime) { [weak self, weak item] in
                guard let self, let item,
                      player?.currentItem === item,
                      playbackIntent else { return }
                startPlayer()
            }
        } else if playbackIntent {
            startPlayer()
        }
        updateNowPlayingInfo()
    }

    private func handleTimeControlStatus(_ status: AVPlayer.TimeControlStatus) {
        switch status {
        case .paused:
            if !isPreparingPlayerItem {
                isBuffering = false
            }
            if !playbackIntent {
                isPlaying = false
            }
        case .waitingToPlayAtSpecifiedRate:
            isBuffering = shouldPlayCurrentItem && !currentPlaybackIsLocal
        case .playing:
            isBuffering = false
#if os(iOS)
            endTransitionBackgroundTask()
#endif
            if shouldPlayCurrentItem {
                isPlaying = true
            } else {
                player?.pause()
                isPlaying = false
            }
        @unknown default:
            break
        }
    }

    private func handlePlaybackFailure(error: Error? = nil) {
        isBuffering = false
#if os(iOS)
        endTransitionBackgroundTask()
#endif
        guard !isRetryScheduled else { return }

        // 1. Self-heal stale song IDs (Navidrome Subsonic error 70) by refreshing album tracks once.
        if let navError = Self.extractNavidromeError(from: error),
           navError.isNotFound,
           let song = currentSong,
           reconciledCurrentSongID != song.id {
            reconciledCurrentSongID = song.id
            isRetryScheduled = true
            let resumeTime = elapsedTime
            retryTask = Task { [weak self] in
                guard let self else { return }
                let reconciled = await songReconciler?(song)
                guard !Task.isCancelled else { return }
                retryTask = nil
                isRetryScheduled = false
                if let reconciled, reconciled.id != song.id, let idx = currentIndex, queue.indices.contains(idx) {
                    queue[idx] = reconciled
                    playbackLogger.info("Reconciled stale playback song ID \(song.id, privacy: .public) -> \(reconciled.id, privacy: .public)")
                    loadCurrentSong(resumeAt: resumeTime, shouldPlay: playbackIntent)
                } else {
                    failPlaybackPermanently(error: navError)
                }
            }
            return
        }

        // 2. Fail fast on authentication / permission errors.
        if let navError = Self.extractNavidromeError(from: error),
           navError.isAuthenticationFailure {
            failPlaybackPermanently(error: navError)
            return
        }

        // 3. If offline, preserve `playbackIntent` and auto-resume when NetworkMonitor reconnects.
        if !NetworkMonitor.shared.currentSnapshot.isConnected && !currentPlaybackIsLocal {
            waitingForNetworkRecovery = true
            isBuffering = playbackIntent
            playbackLogger.info("Network offline; deferring playback recovery until connectivity returns")
            return
        }

        // 4. Bounded exponential backoff retries for transient transport failures.
        guard retryAttempt < Self.maxPlaybackRetries else {
            failPlaybackPermanently(error: error)
            return
        }

        let delay = Self.retryBackoffSeconds[min(retryAttempt, Self.retryBackoffSeconds.count - 1)]
        retryAttempt += 1
        isRetryScheduled = true
        let resumeTime = elapsedTime
        playbackLogger.info("Retrying playback (attempt \(self.retryAttempt)/\(Self.maxPlaybackRetries)) in \(delay, privacy: .public)s")
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            guard let self else { return }
            retryTask = nil
            isRetryScheduled = false
            loadCurrentSong(resumeAt: resumeTime, shouldPlay: playbackIntent)
        }
    }

    private func failPlaybackPermanently(error: Error?) {
        playbackIntent = false
        isPlaying = false
        isBuffering = false
        waitingForNetworkRecovery = false
        failure = PlaybackFailure.from(error)
        updateNowPlayingInfo()
    }

    private static func extractNavidromeError(from error: Error?) -> NavidromeError? {
        if let navError = error as? NavidromeError { return navError }
        if let nsError = error as NSError?,
           let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return extractNavidromeError(from: underlying)
        }
        return nil
    }

    private func observeNetworkRecovery() {
        networkCancellable = NetworkMonitor.shared.$isConnected
            .combineLatest(NetworkMonitor.shared.$pathGeneration)
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isConnected, _ in
                guard let self, isConnected, !NetworkMonitor.shared.isSystemAsleep else { return }
                self.flushPendingScrobbles()
                if self.waitingForNetworkRecovery, self.playbackIntent, self.currentSong != nil {
                    self.waitingForNetworkRecovery = false
                    self.retryAttempt = 0
                    self.loadCurrentSong(resumeAt: self.elapsedTime, shouldPlay: true)
                }
            }
    }

    // MARK: - Subsonic Scrobbling (`scrobble.view`)

    private func sendNowPlayingScrobble(for song: Song) {
        guard let configuration = configurationStore.configuration,
              NetworkMonitor.shared.currentSnapshot.isConnected else { return }
        Task {
            try? await NavidromeClient.shared(for: configuration)
                .scrobble(songID: song.id, submission: false)
        }
    }

    private func submitScrobble(for song: Song) {
        currentSongScrobbleSubmitted = true
        let entry = PendingScrobble(songID: song.id, timestamp: .now)
        pendingScrobbles.append(entry)
        if pendingScrobbles.count > 200 {
            pendingScrobbles.removeFirst(pendingScrobbles.count - 200)
        }
        persistPendingScrobbles()
        flushPendingScrobbles()
    }

    private func flushPendingScrobbles() {
        guard !pendingScrobbles.isEmpty,
              let configuration = configurationStore.configuration,
              NetworkMonitor.shared.currentSnapshot.isConnected else { return }

        let batch = pendingScrobbles
        Task { [weak self] in
            let client = NavidromeClient.shared(for: configuration)
            var delivered = Set<Int>()
            for (index, item) in batch.enumerated() {
                do {
                    try await client.scrobble(
                        songID: item.songID,
                        submission: true,
                        time: item.timestamp
                    )
                    delivered.insert(index)
                } catch {
                    if let navError = error as? NavidromeError, navError.isNotFound {
                        delivered.insert(index) // Drop stale deleted IDs
                    } else {
                        break // Stop batch on transport/auth error; retry later
                    }
                }
            }
            guard let self, !delivered.isEmpty else { return }
            let remaining = batch.enumerated().compactMap { delivered.contains($0.offset) ? nil : $0.element }
            let newlyAdded = self.pendingScrobbles.dropFirst(min(batch.count, self.pendingScrobbles.count))
            self.pendingScrobbles = remaining + newlyAdded
            self.persistPendingScrobbles()
        }
    }

    private func restorePendingScrobbles(from defaults: UserDefaults) {
        guard let data = defaults.data(forKey: DefaultsKey.pendingScrobbles),
              let decoded = try? JSONDecoder().decode([PendingScrobble].self, from: data) else {
            return
        }
        pendingScrobbles = decoded
    }

    private func persistPendingScrobbles() {
        if pendingScrobbles.isEmpty {
            UserDefaults.standard.removeObject(forKey: DefaultsKey.pendingScrobbles)
            return
        }
        if let data = try? JSONEncoder().encode(pendingScrobbles) {
            UserDefaults.standard.set(data, forKey: DefaultsKey.pendingScrobbles)
        }
    }

#if os(iOS)
    private func beginTransitionBackgroundTask() {
        guard transitionBackgroundTaskID == .invalid else { return }
        transitionBackgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "YoruneTrackTransition") { [weak self] in
            Task { @MainActor [weak self] in
                self?.endTransitionBackgroundTask()
            }
        }
    }

    private func endTransitionBackgroundTask() {
        guard transitionBackgroundTaskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(transitionBackgroundTaskID)
        transitionBackgroundTaskID = .invalid
    }

    private func configureAudioSession() {
        configureAudioSessionCategory()
        let session = AVAudioSession.sharedInstance()

        let interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            Task { @MainActor [weak self] in
                self?.handleAudioInterruption(notification)
            }
        }
        let routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            Task { @MainActor [weak self] in
                self?.handleAudioRouteChange(notification)
            }
        }
        let resetObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: session,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                handleMediaServicesReset()
            }
        }
        audioSessionObservers = [interruptionObserver, routeObserver, resetObserver]
    }

    private func configureAudioSessionCategory() {
        do {
            try AVAudioSession.sharedInstance().setCategory(
                .playback,
                mode: .default,
                policy: .longFormAudio,
                options: []
            )
        } catch {
            playbackLogger.error(
                "Audio session configuration failed: \(String(describing: error), privacy: .public)"
            )
        }
    }

    @discardableResult
    private func activateAudioSession() -> Bool {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, policy: .longFormAudio, options: [])
            try session.setActive(true)
            isAudioSessionInterrupted = false
            wasPlayingBeforeInterruption = false
            return true
        } catch {
            playbackLogger.error(
                "Audio session activation failed: \(String(describing: error), privacy: .public)"
            )
            return false
        }
    }

    private func handleAudioActivationFailure() {
        endTransitionBackgroundTask()
        player?.pause()
        playbackIntent = false
        isPlaying = false
        isBuffering = false
        isPreparingPlayerItem = false
        failure = .unableToPlay
        updateNowPlayingInfo()
    }

    private func handleMediaServicesReset() {
        endTransitionBackgroundTask()
        playbackIntent = false
        isAudioSessionInterrupted = false
        wasPlayingBeforeInterruption = false
        isPlaying = false
        isBuffering = false
        loadingTask?.cancel()
        retryTask?.cancel()
        isRetryScheduled = false
        invalidatePendingObservedSeek()
        detachCurrentPlayerItem()
        discardPlayer()
        isPreparingPlayerItem = false
        configureAudioSessionCategory()
        updateNowPlayingInfo()
        playbackLogger.info("Media services reset; player discarded and waiting for user playback")
    }

    private func handleAudioInterruption(_ notification: Notification) {
        guard let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }

        switch type {
        case .began:
            if !isAudioSessionInterrupted {
                wasPlayingBeforeInterruption = playbackIntent
            }
            isAudioSessionInterrupted = true
            playbackIntent = false
            streamingCache?.setPaused(true)
            player?.pause()
            isPlaying = false
            isBuffering = false
            updateNowPlayingInfo()
        case .ended:
            guard isAudioSessionInterrupted else { return }
            let rawOptions = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
            isAudioSessionInterrupted = false
            let shouldResume = wasPlayingBeforeInterruption && options.contains(.shouldResume)
            wasPlayingBeforeInterruption = false
            guard shouldResume else {
                playbackIntent = false
                return
            }
            guard activateAudioSession() else {
                handleAudioActivationFailure()
                return
            }
            playbackIntent = true
            streamingCache?.setPaused(false)
            startPlayer()
            isPlaying = true
            updateNowPlayingInfo()
        @unknown default:
            break
        }
    }

    private func handleAudioRouteChange(_ notification: Notification) {
        guard let rawReason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason),
              reason == .oldDeviceUnavailable else { return }
        pause()
    }
#endif

    private func loadNowPlayingArtwork(for song: Song) {
        artworkTask?.cancel()
        guard let reference = song.artworkReference else {
            nowPlayingArtwork = nil
            return
        }
        if let image = ArtworkCache.shared.cachedImage(for: reference, tier: .hero) {
            nowPlayingArtwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            return
        }

        nowPlayingArtwork = nil
        artworkTask = Task { [weak self] in
            guard let image = await ArtworkCache.shared.image(for: reference, tier: .hero),
                  !Task.isCancelled,
                  let self,
                  currentSong?.id == song.id else { return }
            nowPlayingArtwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            updateNowPlayingInfo()
        }
    }

    private func recordAlbumPlay(_ albumID: String) {
        guard !albumID.isEmpty else { return }
        recentAlbumPlays[albumID] = .now
        if recentAlbumPlays.count > 500 {
            let sorted = recentAlbumPlays.sorted { $0.value > $1.value }
            recentAlbumPlays = Dictionary(uniqueKeysWithValues: sorted.prefix(500).map { ($0.key, $0.value) })
        }
        if let data = try? JSONEncoder().encode(recentAlbumPlays) {
            UserDefaults.standard.set(data, forKey: DefaultsKey.recentAlbumPlays)
        }
    }

    private func restoreRecentAlbumPlays(from defaults: UserDefaults) {
        guard let data = defaults.data(forKey: DefaultsKey.recentAlbumPlays),
              let plays = try? JSONDecoder().decode([String: Date].self, from: data) else { return }
        recentAlbumPlays = plays
    }

    private func restorePlaybackState(from defaults: UserDefaults) {
        guard let configuration = configurationStore.configuration,
              let data = defaults.data(forKey: DefaultsKey.state),
              let snapshot = try? JSONDecoder().decode(PlaybackStateSnapshot.self, from: data),
              let state = snapshot.restored(for: configuration) else {
            defaults.removeObject(forKey: DefaultsKey.state)
            return
        }

        queue = state.queue
        currentIndex = state.currentIndex
        currentSong = state.queue[state.currentIndex]
        duration = state.duration
        elapsedTime = state.elapsedTime
        pendingSeekOnReady = elapsedTime
        playbackIntent = false
        isPlaying = false
        isBuffering = false
    }

    private func persistPlaybackState() {
        let defaults = UserDefaults.standard
        guard let configuration = configurationStore.configuration,
              let currentIndex,
              queue.indices.contains(currentIndex),
              currentSong != nil else {
            defaults.removeObject(forKey: DefaultsKey.state)
            return
        }

        let state = PlaybackStateSnapshot(
            serverURL: configuration.serverURL,
            username: configuration.username,
            queue: queue,
            currentIndex: currentIndex,
            elapsedTime: elapsedTime.isFinite ? max(elapsedTime, 0) : 0
        )
        guard let data = try? JSONEncoder().encode(state) else { return }
        defaults.set(data, forKey: DefaultsKey.state)
    }

    private func configureRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        register(center.playCommand) { [weak self] _ in
            Task { @MainActor in self?.resume() }
            return .success
        }
        register(center.pauseCommand) { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }
        register(center.togglePlayPauseCommand) { [weak self] _ in
            Task { @MainActor in self?.togglePlayback() }
            return .success
        }
        register(center.previousTrackCommand) { [weak self] _ in
            Task { @MainActor in self?.playPrevious() }
            return .success
        }
        register(center.nextTrackCommand) { [weak self] _ in
            Task { @MainActor in self?.playNext() }
            return .success
        }
        register(center.changePlaybackPositionCommand) { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            Task { @MainActor in self?.seek(to: event.positionTime) }
            return .success
        }
        register(center.changeShuffleModeCommand) { [weak self] event in
            guard let event = event as? MPChangeShuffleModeCommandEvent else {
                return .commandFailed
            }
            Task { @MainActor in
                guard let self else { return }
                let shouldShuffle = event.shuffleType != .off
                if self.isShuffling != shouldShuffle {
                    self.toggleShuffle()
                }
            }
            return .success
        }
        register(center.changeRepeatModeCommand) { [weak self] event in
            guard let event = event as? MPChangeRepeatModeCommandEvent else {
                return .commandFailed
            }
            Task { @MainActor in
                guard let self else { return }
                self.repeatMode = switch event.repeatType {
                case .one: .one
                case .all: .all
                default: .off
                }
                UserDefaults.standard.set(self.repeatMode.rawValue, forKey: DefaultsKey.repeatMode)
                self.updateRemoteCommandModes()
                self.updateRemoteCommandAvailability()
            }
            return .success
        }
    }

    private func register(
        _ command: MPRemoteCommand,
        handler: @escaping (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus
    ) {
        command.isEnabled = true
        let target = command.addTarget(handler: handler)
        remoteCommandTargets.append((command, target))
    }

    private func updateRemoteCommandModes() {
        let center = MPRemoteCommandCenter.shared()
        center.changeShuffleModeCommand.currentShuffleType = isShuffling ? .items : .off
        center.changeRepeatModeCommand.currentRepeatType = switch repeatMode {
        case .off: .off
        case .all: .all
        case .one: .one
        }
    }

    private func updateRemoteCommandAvailability() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = currentSong != nil
        center.pauseCommand.isEnabled = currentSong != nil
        center.togglePlayPauseCommand.isEnabled = currentSong != nil
        center.previousTrackCommand.isEnabled = canGoPrevious
        center.nextTrackCommand.isEnabled = canGoNext
        center.changePlaybackPositionCommand.isEnabled = currentSong != nil && duration > 0
        updateNowPlayingInfo()
    }

    private func updateNowPlayingInfo() {
        let center = MPNowPlayingInfoCenter.default()
        guard let currentSong else {
            center.nowPlayingInfo = nil
            center.playbackState = .stopped
            return
        }

        var info: [String: Any] = [
            MPMediaItemPropertyTitle: currentSong.title,
            MPMediaItemPropertyArtist: currentSong.artist,
            MPMediaItemPropertyAlbumTitle: currentSong.albumTitle,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsedTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyPlaybackQueueCount: queue.count,
            MPNowPlayingInfoPropertyPlaybackQueueIndex: currentIndex ?? 0,
            MPNowPlayingInfoPropertyExternalContentIdentifier: currentSong.id,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue
        ]
        if duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        if let nowPlayingArtwork {
            info[MPMediaItemPropertyArtwork] = nowPlayingArtwork
        }

        center.nowPlayingInfo = info
        center.playbackState = isPlaying ? .playing : .paused
    }
}
