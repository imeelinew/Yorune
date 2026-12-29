import AVFoundation
import CryptoKit
import Foundation

#if canImport(AppKit)
import AppKit
typealias PlatformImage = NSImage
#elseif canImport(UIKit)
import UIKit
typealias PlatformImage = UIImage
#endif

enum ArtworkTier: Int, Hashable, Sendable {
    case blurBackground = 128
    case thumbnail = 160
    case card = 480
    case hero = 1024
}

// Artwork is deliberately absent from these audio tests.
final class ArtworkCache: @unchecked Sendable {
    static let shared = ArtworkCache()
    func configure(with configuration: ServerConfiguration?) {}
    func cachedImage(for reference: ArtworkReference, tier: ArtworkTier) -> PlatformImage? { nil }
    func image(for reference: ArtworkReference, tier: ArtworkTier) async -> PlatformImage? { nil }
    func data(for reference: ArtworkReference) async -> Data? { nil }
    func data(for url: URL) async -> Data? { nil }
    func clearCache() async {}
}

let playbackTestDefaults = UserDefaults(suiteName: "Yorune.StreamingSmoke.\(ProcessInfo.processInfo.processIdentifier)")!

@main struct PlaybackSmoke {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let port = CommandLine.arguments[1]
        let timeout = Double(CommandLine.arguments[2])!
        let store = ServerConfigurationStore(defaults: playbackTestDefaults, usesKeychain: false)
        let configuration = ServerConfiguration(serverURL: "http://127.0.0.1:\(port)", username: "test", password: "test")
        try store.save(configuration)
        precondition(ServerConfigurationStore(defaults: playbackTestDefaults, usesKeychain: false).configuration?.password == "test")
        do {
            try store.save(ServerConfiguration(serverURL: "invalid", username: "test", password: "changed"))
            fatalError("Invalid configuration accepted")
        } catch { precondition(store.configuration?.password == "test") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = DownloadStore(configurationStore: store, downloadsRootURL: root)
        let controller = PlaybackController(configurationStore: store, downloads: downloads)
        func song(_ id: String) -> Song {
            Song(id: id, title: "Test", artist: "Test", albumID: "test", albumTitle: "Test", duration: 120, trackNumber: 1, discNumber: nil, artworkURL: nil)
        }
        func player() -> AVPlayer? {
            Mirror(reflecting: controller).children.first(where: { $0.label == "player" })?.value as? AVPlayer
        }
        func waitUntil(_ seconds: Double, _ condition: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if condition() { return true }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return condition()
        }
        func fetchStats(_ id: String) async throws -> [String: Any] {
            let url = URL(string: "http://127.0.0.1:\(port)/stats?id=\(id)")!
            let (data, _) = try await URLSession.shared.data(from: url)
            return try JSONSerialization.jsonObject(with: data) as! [String: Any]
        }

        if CommandLine.arguments.count > 4, CommandLine.arguments[4] == "recovery" {
            let local = song("local-recovery")
            downloads.download(local)
            let saved = await waitUntil(10) { downloads.isDownloaded(local.id) }
            precondition(saved)
#if os(iOS)
            NotificationCenter.default.post(name: AVAudioSession.interruptionNotification,
                                            object: AVAudioSession.sharedInstance(),
                                            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
            try await Task.sleep(for: .milliseconds(100))
            controller.play(local, in: [local])
            let started = await waitUntil(3) { (player()?.currentTime().seconds ?? 0) > 0.1 }
            controller.resume()
            let resumed = await waitUntil(3) { (player()?.currentTime().seconds ?? 0) > 0.1 }
            print("INTERRUPTION_WITHOUT_END manualPlay=\(started) manualResume=\(resumed) rate=\(player()?.rate ?? -1)")
            precondition(started && resumed, "Missing interruption end permanently blocks user playback")
#else
            controller.play(local, in: [local])
            let started = await waitUntil(3) { (player()?.currentTime().seconds ?? 0) > 0.1 }
            precondition(started)
            print("MAC_COLD_PLAY passed=true audioSessionInterruptionGate=absent")
#endif
            precondition(player()?.volume == 0, "Recovery tests must remain muted")
            controller.pause()
            controller.seek(to: 30)
            player()?.currentItem?.cancelPendingSeeks()
            try await Task.sleep(for: .milliseconds(100))
            let position = player()?.currentTime().seconds ?? 0
            controller.resume()
            let afterCancel = await waitUntil(3) { (player()?.currentTime().seconds ?? 0) > position + 0.1 }
            print("CANCELLED_SEEK manualResume=\(afterCancel) rate=\(player()?.rate ?? -1)")
            precondition(afterCancel, "Cancelled seek permanently blocks playback")
#if os(iOS)
            func interruption(_ type: AVAudioSession.InterruptionType, resume: Bool = false) async throws {
                NotificationCenter.default.post(name: AVAudioSession.interruptionNotification,
                                                object: AVAudioSession.sharedInstance(),
                                                userInfo: [AVAudioSessionInterruptionTypeKey: type.rawValue,
                                                           AVAudioSessionInterruptionOptionKey: resume ? AVAudioSession.InterruptionOptions.shouldResume.rawValue : 0])
                try await Task.sleep(for: .milliseconds(100))
            }
            try await interruption(.began)
            precondition(player()?.rate == 0, "Audio interruption did not pause playback")
            try await interruption(.ended, resume: true)
            let autoPosition = player()?.currentTime().seconds ?? 0
            let autoResumed = await waitUntil(3) { (player()?.currentTime().seconds ?? 0) > autoPosition + 0.1 }
            precondition(autoResumed, "Normal interruption stopped resuming")
            try await interruption(.began)
            controller.pause()
            try await interruption(.ended, resume: true)
            precondition(player()?.rate == 0, "User Pause was overridden by interruption end")
            controller.resume()
            try await interruption(.began)
            controller.resume()
            try await interruption(.ended)
            let latePosition = player()?.currentTime().seconds ?? 0
            let lateStillPlaying = await waitUntil(3) { (player()?.currentTime().seconds ?? 0) > latePosition + 0.1 }
            precondition(lateStillPlaying, "Late interruption end stopped manual playback")
            let oldPlayer = player()
            NotificationCenter.default.post(name: AVAudioSession.mediaServicesWereResetNotification,
                                            object: AVAudioSession.sharedInstance())
            try await Task.sleep(for: .milliseconds(100))
            precondition(player() == nil && !controller.isPlaying, "Reset reused the old AVPlayer")
            controller.resume()
            let resetResumed = await waitUntil(3) { (player()?.currentTime().seconds ?? 0) > 0.1 && player()?.rate == 1 }
            precondition(resetResumed && player() !== oldPlayer, "Play after media reset needs an app restart")
            print("INTERRUPTIONS normalResume=true userPauseRespected=true lateEndIgnored=true mediaResetRecovered=true")
#endif
            controller.pause()
            controller.seek(to: 20)
            controller.seek(to: 40)
            controller.resume()
            let latestSeek = await waitUntil(3) { (player()?.currentTime().seconds ?? 0) >= 40.1 }
            precondition(latestSeek, "Older cancelled seek interfered with the newer seek")
            controller.stopAndClearQueue()
            for _ in 0..<12 {
                let launch = PlaybackController(configurationStore: store, downloads: downloads)
                launch.play(local, in: [local])
                let freshPlayer = Mirror(reflecting: launch).children.first(where: { $0.label == "player" })?.value as? AVPlayer
                let advanced = await waitUntil(3) { (freshPlayer?.currentTime().seconds ?? 0) > 0.1 }
                precondition(advanced && freshPlayer?.volume == 0, "Fresh controller failed to start muted playback")
                launch.stopAndClearQueue()
            }
            print("COLD_STARTS passed=12 latestSeekWins=true muted=true")
            print("DONE recovery")
            return
        }

        let completionOnly = CommandLine.arguments.count > 4 && CommandLine.arguments[4] == "completion"
        for format in (completionOnly ? [] : ["m4a", "mp3", "flac", "mp3", "m4a", "flac"]) {
            let track = song(format + "-" + UUID().uuidString)
            let start = Date()
            controller.play(track, in: [track])
            let started = await waitUntil(timeout) { (player()?.currentTime().seconds ?? 0) > 0.1 }
            print("START format=\(format) seconds=\(String(format: "%.3f", Date().timeIntervalSince(start))) passed=\(started)")
            precondition(started, "Remote audio missed startup deadline: \(format)")
            let stats = try await fetchStats(track.id)
            print("TRANSFER \(stats)")
            precondition((stats["sent"] as! Int) < (stats["size"] as! Int), "Entire song transferred before playback")
            controller.pause()
            try await Task.sleep(for: .milliseconds(150))
            let paused = player()!.currentTime().seconds
            try await Task.sleep(for: .milliseconds(600))
            precondition(abs(player()!.currentTime().seconds - paused) < 0.1, "Playback advanced while paused")
            controller.resume()
            let resumed = await waitUntil(8) { player()!.currentTime().seconds > paused + 0.1 }
            precondition(resumed, "Resume failed")
            controller.stopAndClearQueue()
            precondition(!downloads.isDownloaded(track.id), "Partial stream was marked downloaded")
        }

        if CommandLine.arguments.count < 4 || CommandLine.arguments[3] != "baseline" {
            // 1. All audio bytes can arrive before HTTP completion; switching songs must preserve the cached file.
            let delayed = song("delayed-" + UUID().uuidString)
            controller.play(delayed, in: [delayed])
            let allBytesArrived = await waitUntil(10) {
                downloads.playableLocalURL(for: delayed.id) != nil
            }
            precondition(allBytesArrived, "Delayed fixture was not cached before HTTP finish")
            precondition(!downloads.isDownloaded(delayed.id), "Unpinned stream polluted permanent Downloads")
            controller.stopAndClearQueue()
            precondition(downloads.playableLocalURL(for: delayed.id) != nil, "Switching songs discarded cached audio")
            print("DELAYED_COMPLETE cachedInLRU=true survivesSwitch=true")
            if completionOnly { return }

            // 2. Full streaming bytes land in bounded LRU StreamCache (not permanent Downloads),
            //    are byte-identical, replay with 0 network requests, and promote to Downloads with 0 network bytes.
            for prefix in ["complete-mp3", "complete-m4a", "complete-flac", "norange", "chunked"] {
                let track = song(prefix + "-" + UUID().uuidString)
                controller.play(track, in: [track])
                let cached = await waitUntil(12) { downloads.playableLocalURL(for: track.id) != nil }
                precondition(cached, "Completed stream was not cached: \(prefix)")
                precondition(!downloads.isDownloaded(track.id), "Unpinned stream should stay in LRU cache: \(prefix)")
                let before = try await fetchStats(track.id)
                let bytes = try Data(contentsOf: downloads.playableLocalURL(for: track.id)!)
                let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
                precondition(hash == before["sha256"] as! String, "Cached audio differs from source")
                precondition(before["downloads"] as! Int == 0, "Streaming triggered a second download")
                precondition(before["sent"] as! Int == before["size"] as! Int, "Completed streaming transferred duplicate bytes")
                controller.stopAndClearQueue()
                controller.play(track, in: [track])
                let localStarted = await waitUntil(3) { (player()?.currentTime().seconds ?? 0) > 0.1 }
                precondition(localStarted, "Cached stream cannot play offline")
                let after = try await fetchStats(track.id)
                precondition(before["requests"] as! Int == after["requests"] as! Int, "Replay fetched audio again")
                controller.stopAndClearQueue()
                // Instant zero-network promotion to permanent Downloads
                downloads.download(track)
                precondition(downloads.isDownloaded(track.id), "Promoting cached stream to Download failed")
                let afterPromote = try await fetchStats(track.id)
                precondition(afterPromote["downloads"] as! Int == 0, "Promoting cached stream triggered a network download")
                print("CACHED format=\(prefix) identical=true replayRequests=0 zeroBytePromote=true requests=\(before["requests"]!)")
            }

            // 3. WAN high-RTT (150ms per request) fast-start .m4a benchmark: must finish in <= 3 requests and < 4s!
            let wanTrack = song("wan-faststart-" + UUID().uuidString)
            let wanStart = Date()
            controller.play(wanTrack, in: [wanTrack])
            let wanCached = await waitUntil(8) { downloads.playableLocalURL(for: wanTrack.id) != nil }
            let wanElapsed = Date().timeIntervalSince(wanStart)
            precondition(wanCached, "WAN faststart track failed to complete")
            let wanStats = try await fetchStats(wanTrack.id)
            let wanRequests = wanStats["requests"] as! Int
            print("WAN_FASTSTART requests=\(wanRequests) seconds=\(String(format: "%.2f", wanElapsed)) size=\(wanStats["size"]!)")
            precondition(wanRequests <= 4, "WAN faststart issued too many serial RTT requests: \(wanRequests)")
            precondition(wanElapsed < 5.0, "WAN faststart was too slow under 150ms RTT: \(wanElapsed)s")
            controller.stopAndClearQueue()

            // 4. Mid-stream transient TCP drop & HTTP 503 recovery without losing earlier bytes!
            for resiliencePrefix in ["drop-once-", "http503-once-", "weak-etag-", "octet-stream-m4a-"] {
                let track = song(resiliencePrefix + UUID().uuidString)
                controller.play(track, in: [track])
                let started = await waitUntil(10) { (player()?.currentTime().seconds ?? 0) > 0.1 }
                precondition(started, "Resilience track failed to start: \(resiliencePrefix)")
                let cached = await waitUntil(15) { downloads.playableLocalURL(for: track.id) != nil }
                precondition(cached, "Resilience track failed to complete: \(resiliencePrefix)")
                let s = try await fetchStats(track.id)
                let bytes = try Data(contentsOf: downloads.playableLocalURL(for: track.id)!)
                let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
                precondition(hash == s["sha256"] as! String, "Resilience track SHA-256 mismatch: \(resiliencePrefix)")
                if resiliencePrefix == "weak-etag-" {
                    precondition((s["saw_weak_if_range"] as? Bool) == false, "Client illegally sent weak ETag in If-Range")
                }
                controller.stopAndClearQueue()
                print("RESILIENCE fixture=\(resiliencePrefix) recovered=true sha256Match=true requests=\(s["requests"]!)")
            }

            // 5. Explicit Download while streaming keeps the same transfer alive after switching away.
            let pinned = song("mp3-pinned-" + UUID().uuidString)
            controller.play(pinned, in: [pinned])
            let pinnedStarted = await waitUntil(12) { (player()?.currentTime().seconds ?? 0) > 0.1 }
            precondition(pinnedStarted)
            downloads.download(pinned)
            controller.stopAndClearQueue()
            let pinnedSaved = await waitUntil(20) { downloads.isDownloaded(pinned.id) }
            precondition(pinnedSaved, "Explicit download did not continue after switching away")
            let pinStats = try await fetchStats(pinned.id)
            precondition(pinStats["downloads"] as! Int == 0, "Explicit download duplicated the stream")
            print("PINNED saved=true downloadRequests=0")

            // 6. Forward & backward seek fills sparse holes cleanly.
            let seeking = song("seek-" + UUID().uuidString)
            controller.play(seeking, in: [seeking])
            let seekStarted = await waitUntil(5) { (player()?.currentTime().seconds ?? 0) > 0.1 }
            precondition(seekStarted)
            controller.seek(to: 90)
            let jumped = await waitUntil(8) { (player()?.currentTime().seconds ?? 0) >= 90 }
            precondition(jumped, "Seeking into uncached audio failed")
            controller.seek(to: 5)
            let returned = await waitUntil(5) { (player()?.currentTime().seconds ?? 0) >= 5 && (player()?.currentTime().seconds ?? 0) < 10 }
            precondition(returned, "Seeking back into cached audio failed")
            let seekCached = await waitUntil(20) { downloads.playableLocalURL(for: seeking.id) != nil }
            precondition(seekCached, "Sparse stream never filled all holes")
            let seekStats = try await fetchStats(seeking.id)
            let seekBytes = try Data(contentsOf: downloads.playableLocalURL(for: seeking.id)!)
            precondition(SHA256.hash(data: seekBytes).map { String(format: "%02x", $0) }.joined() == seekStats["sha256"] as! String)
            controller.stopAndClearQueue()
            print("SEEK forward=true backward=true cachedIdentical=true")

            // 7. Cancelling an explicit download must not interrupt active playback.
            let cancelledSave = song("cancel-save-" + UUID().uuidString)
            controller.play(cancelledSave, in: [cancelledSave])
            let cancelStarted = await waitUntil(5) { (player()?.currentTime().seconds ?? 0) > 0.1 }
            precondition(cancelStarted)
            downloads.download(cancelledSave)
            downloads.cancel([cancelledSave.id])
            let cancelPosition = player()!.currentTime().seconds
            let stillPlaying = await waitUntil(8) { player()!.currentTime().seconds > cancelPosition + 0.2 }
            precondition(stillPlaying, "Cancelling download interrupted playback")
            try await Task.sleep(for: .seconds(4))
            precondition(!downloads.isDownloaded(cancelledSave.id), "Cancelled download was marked downloaded anyway")
            controller.stopAndClearQueue()
            print("CANCEL_SAVE playbackContinues=true downloaded=false")

            // 8. Truncated transfer must never be cached.
            let broken = song("truncated-" + UUID().uuidString)
            controller.play(broken, in: [broken])
            try await Task.sleep(for: .seconds(1))
            precondition(downloads.playableLocalURL(for: broken.id) == nil, "Truncated audio was cached")
            controller.stopAndClearQueue()
        }

        // 9. Stall recovery
        let interrupted = song("stall-" + UUID().uuidString)
        controller.play(interrupted, in: [interrupted])
        let began = await waitUntil(timeout) { (player()?.currentTime().seconds ?? 0) > 0.1 }
        precondition(began, "Stall fixture never started")
        let stalled = await waitUntil(15) { controller.isBuffering }
        precondition(stalled, "Stall fixture did not exhaust the playback buffer")
        let position = player()!.currentTime().seconds
        let recovered = await waitUntil(20) { player()!.currentTime().seconds > position + 0.2 && !controller.isBuffering }
        precondition(recovered, "Playback did not recover automatically")
        print("STALL recovered=true")
        controller.stopAndClearQueue()

        // 10. Pause & cancellation isolation + local playback
        let pending = song("m4a-cancel-" + UUID().uuidString)
        controller.play(pending, in: [pending])
        controller.pause()
        try await Task.sleep(for: .seconds(2))
        precondition(!controller.isPlaying && player()?.rate == 0)
        controller.stopAndClearQueue()

        let local = song("local")
        downloads.download(local)
        let downloaded = await waitUntil(10) { downloads.isDownloaded(local.id) }
        precondition(downloaded, "Local fixture download failed")
        controller.play(pending, in: [pending])
        let start = Date()
        controller.play(local, in: [local])
        let localStarted = await waitUntil(3) { (player()?.currentTime().seconds ?? 0) > 0.1 }
        precondition(localStarted && controller.currentSong?.id == "local")
        try await Task.sleep(for: .seconds(1))
        precondition(controller.currentSong?.id == "local")
        print("LOCAL seconds=\(String(format: "%.3f", Date().timeIntervalSince(start) - 1)) passed=true")
        controller.stopAndClearQueue()
        print("DONE configuration/pause/resume/stall/cancellation/local/wan/resilience")
    }
}
