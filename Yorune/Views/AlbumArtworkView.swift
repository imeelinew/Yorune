import CryptoKit
import ImageIO
import OSLog
import SwiftUI

#if canImport(AppKit)
import AppKit
typealias PlatformImage = NSImage
#elseif canImport(UIKit)
import UIKit
typealias PlatformImage = UIImage
#endif

private let artworkLogger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "Yorune",
    category: "ArtworkCache"
)

enum ArtworkTier: Int, Hashable, Sendable {
    /// Blurred backdrop behind album details / now playing (~64 KB RAM).
    case blurBackground = 128
    /// Small thumbnails in player bar & queue rows (36–48pt @2x/@3x).
    case thumbnail = 160
    /// Album grid cards (150–210pt @2x/@3x).
    case card = 480
    /// Full detail headers, Now Playing hero artwork & lock-screen metadata.
    case hero = 1024

    var maxPixelSize: Int { rawValue }
}

struct AlbumArtworkView: View {
    let reference: ArtworkReference?
    let tier: ArtworkTier
    let cornerRadius: CGFloat
    let alignment: Alignment

    private let cacheKey: String?

    @State private var image: PlatformImage?
    @State private var displayedCacheKey: String?

    init(
        reference: ArtworkReference?,
        tier: ArtworkTier = .card,
        cornerRadius: CGFloat = 7,
        alignment: Alignment = .center
    ) {
        self.reference = reference
        self.tier = tier
        self.cornerRadius = cornerRadius
        self.alignment = alignment
        let key = reference.map { ArtworkCacheKey.memoryKey(for: $0, tier: tier) }
        self.cacheKey = key
        let cached = reference.flatMap { ArtworkCache.shared.cachedImage(for: $0, tier: tier) }
        _image = State(initialValue: cached)
        _displayedCacheKey = State(initialValue: cached == nil ? nil : key)
    }

    init(
        url: URL?,
        tier: ArtworkTier = .card,
        cornerRadius: CGFloat = 7,
        alignment: Alignment = .center
    ) {
        let ref: ArtworkReference?
        if let url {
            ref = url.isFileURL ? .file(url) : .remote(url)
        } else {
            ref = nil
        }
        self.init(
            reference: ref,
            tier: tier,
            cornerRadius: cornerRadius,
            alignment: alignment
        )
    }

    var body: some View {
        // Keep the complete cover visible at its original aspect ratio,
        // while the container owns the layout size.
        Color.clear
            .overlay(alignment: alignment) {
                if let image {
                    swiftUIImage(image)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                        .overlay {
                            if cornerRadius > 0 {
                                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                                    .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                            }
                        }
                } else {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(.quaternary)
                        .overlay {
                            Image(systemName: "music.note")
                                .font(.largeTitle)
                                .foregroundStyle(.secondary)
                        }
                }
            }
            .task(id: cacheKey) {
                await loadImage()
            }
    }

    private func loadImage() async {
        guard let reference, let cacheKey else {
            image = nil
            displayedCacheKey = nil
            return
        }

        if displayedCacheKey == cacheKey, image != nil {
            return
        }
        if let cached = ArtworkCache.shared.cachedImage(for: reference, tier: tier) {
            image = cached
            displayedCacheKey = cacheKey
            return
        }

        if displayedCacheKey != cacheKey {
            image = nil
            displayedCacheKey = nil
        }

        // Cooperative structured concurrency: SwiftUI `.task(id:)` cancellation
        // propagates directly into `ArtworkCache` waiter ref-counting.
        let loaded = await ArtworkCache.shared.image(for: reference, tier: tier)
        guard !Task.isCancelled, self.cacheKey == cacheKey else { return }
        if let loaded {
            image = loaded
            displayedCacheKey = cacheKey
        }
    }

    private func swiftUIImage(_ image: PlatformImage) -> Image {
#if canImport(AppKit)
        Image(nsImage: image)
#else
        Image(uiImage: image)
#endif
    }
}

enum ArtworkDecoder {
    static func decode(_ data: Data, maxPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    static func isValidImageData(_ data: Data) -> Bool {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return false
        }
        return CGImageSourceGetCount(source) > 0
    }

    static func platformImage(_ cgImage: CGImage) -> PlatformImage {
#if canImport(AppKit)
        NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
#else
        UIImage(cgImage: cgImage)
#endif
    }

    static func pixelByteCost(_ cgImage: CGImage) -> Int {
        max(cgImage.bytesPerRow * cgImage.height, 1)
    }
}

/// 专辑详情页顶部的封面色彩晕染背景，macOS 与 iOS 共用。
struct AlbumDetailBackground: View {
    let reference: ArtworkReference?
    var maxHeight: CGFloat = 440
    var lightOpacity: Double = 0.18
    var darkOpacity: Double = 0.38

    init(
        reference: ArtworkReference?,
        maxHeight: CGFloat = 440,
        lightOpacity: Double = 0.18,
        darkOpacity: Double = 0.38
    ) {
        self.reference = reference
        self.maxHeight = maxHeight
        self.lightOpacity = lightOpacity
        self.darkOpacity = darkOpacity
    }

    init(
        url: URL?,
        maxHeight: CGFloat = 440,
        lightOpacity: Double = 0.18,
        darkOpacity: Double = 0.38
    ) {
        let ref: ArtworkReference? = url.map { $0.isFileURL ? .file($0) : .remote($0) }
        self.init(
            reference: ref,
            maxHeight: maxHeight,
            lightOpacity: lightOpacity,
            darkOpacity: darkOpacity
        )
    }

    var body: some View {
        ArtworkTintBackground(
            maxHeight: maxHeight,
            lightOpacity: lightOpacity,
            darkOpacity: darkOpacity
        ) {
            AlbumArtworkView(reference: reference, tier: .blurBackground, cornerRadius: 0)
        }
    }
}

/// 共用图片色彩晕染，让封面和 App Icon 使用相同的模糊、透明度与渐隐效果。
struct ArtworkTintBackground<Artwork: View>: View {
    var maxHeight: CGFloat = 440
    var lightOpacity: Double = 0.18
    var darkOpacity: Double = 0.38
    @ViewBuilder var artwork: Artwork
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack(alignment: .top) {
            platformBackground

            GeometryReader { geometry in
                artwork
                    .frame(width: geometry.size.width, height: min(maxHeight, geometry.size.height))
                    .scaleEffect(1.15)
                    .blur(radius: 70)
                    .opacity(colorScheme == .dark ? darkOpacity : lightOpacity)
                    .mask {
                        LinearGradient(
                            colors: [.black, .black.opacity(0.55), .clear],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    }
                    // 把大半径模糊栅格化为一张静态位图，滚动时不再逐帧重新计算模糊。
                    .drawingGroup()
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var platformBackground: Color {
#if canImport(AppKit)
        Color.clear
#else
        Color(uiColor: .systemBackground)
#endif
    }
}

enum ArtworkCacheKey {
    private static let volatileQueryNames: Set<String> = [
        "c", "f", "s", "t", "u", "v", "size"
    ]

    static func diskKey(for reference: ArtworkReference, profileID: String?) -> String {
        switch reference {
        case .coverArt(let id):
            let scope = profileID ?? "default"
            return "cover:\(scope):\(id)"
        case .file(let url):
            return "file:\(url.standardizedFileURL.path)"
        case .remote(let url):
            return "remote:\(normalizedRemoteKey(for: url))"
        }
    }

    static func memoryKey(for reference: ArtworkReference, tier: ArtworkTier) -> String {
        switch reference {
        case .coverArt(let id):
            return "cover:\(id)#\(tier.maxPixelSize)"
        case .file(let url):
            return "file:\(url.standardizedFileURL.path)#\(tier.maxPixelSize)"
        case .remote(let url):
            return "remote:\(normalizedRemoteKey(for: url))#\(tier.maxPixelSize)"
        }
    }

    static func filename(for diskKey: String) -> String {
        SHA256.hash(data: Data(diskKey.utf8))
            .map { String(format: "%02x", $0) }
            .joined() + ".image"
    }

    private static func normalizedRemoteKey(for url: URL) -> String {
        guard var components = URLComponents(
            url: url,
            resolvingAgainstBaseURL: false
        ) else {
            return url.absoluteString
        }
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        components.fragment = nil
        let stableQueryItems = (components.queryItems ?? [])
            .filter { !volatileQueryNames.contains($0.name.lowercased()) }
            .sorted { lhs, rhs in
                if lhs.name != rhs.name { return lhs.name < rhs.name }
                return (lhs.value ?? "") < (rhs.value ?? "")
            }
        components.queryItems = stableQueryItems.isEmpty ? nil : stableQueryItems
        return components.string ?? url.absoluteString
    }
}

/// Unified thread-safe artwork pipeline:
/// - Single byte-cost-bounded decoded bitmap memory cache (64 MB iOS / 128 MB macOS)
/// - Bounded LRU disk cache in `Library/Caches/Yorune/Artwork` (200 MB cap)
/// - Shares `NavidromeClientPool`'s warm HTTP/2 `URLSession`
/// - Request/decode concurrency limits, deduplication, waiter-ref-counted cancellation, and retries
final class ArtworkCache: @unchecked Sendable {
    static let shared = ArtworkCache()

    private let imageCache: NSCache<NSString, PlatformImage> = {
        let cache = NSCache<NSString, PlatformImage>()
        cache.countLimit = 400
#if os(iOS)
        cache.totalCostLimit = 64 * 1_024 * 1_024
#else
        cache.totalCostLimit = 128 * 1_024 * 1_024
#endif
        return cache
    }()

    private let directoryURL: URL
    private let configLock = NSLock()
    private var activeConfiguration: ServerConfiguration?
    private let pipeline: ArtworkPipelineActor

    init(fileManager: FileManager = .default) {
        directoryURL = StoragePaths.prepareDirectory(
            StoragePaths.artworkCacheRoot(fileManager: fileManager),
            excludeFromBackup: true,
            fileManager: fileManager
        )
        pipeline = ArtworkPipelineActor(
            directoryURL: directoryURL,
            diskLimitBytes: StoragePaths.defaultArtworkCacheLimitBytes
        )
    }

    func configure(with configuration: ServerConfiguration?) {
        let normalized = configuration?.normalized
        configLock.lock()
        let changed = activeConfiguration?.profileIdentifier != normalized?.profileIdentifier
        activeConfiguration = normalized
        configLock.unlock()

        if changed {
            imageCache.removeAllObjects()
        }
    }

    private func currentConfiguration() -> ServerConfiguration? {
        configLock.lock()
        defer { configLock.unlock() }
        return activeConfiguration
    }

    /// Synchronous memory-cache-only lookup safe to invoke inside `View.init`.
    func cachedImage(for reference: ArtworkReference, tier: ArtworkTier) -> PlatformImage? {
        let key = ArtworkCacheKey.memoryKey(for: reference, tier: tier)
        return imageCache.object(forKey: key as NSString)
    }

    func image(for reference: ArtworkReference, tier: ArtworkTier) async -> PlatformImage? {
        let memKey = ArtworkCacheKey.memoryKey(for: reference, tier: tier)
        if let cached = imageCache.object(forKey: memKey as NSString) {
            return cached
        }

        let config = currentConfiguration()
        guard let decoded = await pipeline.loadDecodedImage(
            reference: reference,
            tier: tier,
            configuration: config
        ) else {
            return nil
        }

        let platformImage = ArtworkDecoder.platformImage(decoded.cgImage)
        imageCache.setObject(platformImage, forKey: memKey as NSString, cost: decoded.cost)
        return platformImage
    }

    func data(for reference: ArtworkReference) async -> Data? {
        let config = currentConfiguration()
        return await pipeline.loadRawData(reference: reference, configuration: config)
    }

    /// Legacy compatibility overload for callers holding a `URL`.
    func data(for url: URL) async -> Data? {
        let ref: ArtworkReference = url.isFileURL ? .file(url) : .remote(url)
        return await data(for: ref)
    }

    func clearCache() async {
        imageCache.removeAllObjects()
        await pipeline.clearDiskCache()
    }
}

private struct DecodedArtwork: Sendable {
    let cgImage: CGImage
    let cost: Int
}

private actor AsyncSemaphore {
    private var permits: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(value: Int) {
        self.permits = max(1, value)
    }

    func acquire() async {
        if permits > 0 {
            permits -= 1
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            permits += 1
        }
    }
}

private actor ArtworkPipelineActor {
    private struct InFlightDownload {
        let task: Task<Data?, Never>
        var waiters: Int
    }

    private let directoryURL: URL
    private let diskLimitBytes: Int64
    private let downloadLimiter = AsyncSemaphore(value: 6)
    private let decodeLimiter = AsyncSemaphore(value: 3)
    private let fallbackSession: URLSession
    private var downloads: [String: InFlightDownload] = [:]
    private var decodes: [String: Task<DecodedArtwork?, Never>] = [:]
    private var writesSincePrune = 0

    init(directoryURL: URL, diskLimitBytes: Int64) {
        self.directoryURL = directoryURL
        self.diskLimitBytes = diskLimitBytes

        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpMaximumConnectionsPerHost = 6
        configuration.timeoutIntervalForRequest = 30
        self.fallbackSession = URLSession(configuration: configuration)

        Task.detached(priority: .utility) { [directoryURL, diskLimitBytes] in
            Self.pruneDiskCache(directoryURL: directoryURL, limitBytes: diskLimitBytes)
        }
    }

    deinit {
        fallbackSession.finishTasksAndInvalidate()
    }

    func loadDecodedImage(
        reference: ArtworkReference,
        tier: ArtworkTier,
        configuration: ServerConfiguration?
    ) async -> DecodedArtwork? {
        let decodeKey = ArtworkCacheKey.memoryKey(for: reference, tier: tier)
        if let existing = decodes[decodeKey] {
            return await existing.value
        }

        let task = Task<DecodedArtwork?, Never> {
            guard let data = await self.loadRawData(reference: reference, configuration: configuration),
                  !Task.isCancelled else {
                return nil
            }
            await self.decodeLimiter.acquire()
            defer { Task { await self.decodeLimiter.release() } }
            guard !Task.isCancelled,
                  let cgImage = ArtworkDecoder.decode(data, maxPixelSize: tier.maxPixelSize) else {
                return nil
            }
            return DecodedArtwork(
                cgImage: cgImage,
                cost: ArtworkDecoder.pixelByteCost(cgImage)
            )
        }
        decodes[decodeKey] = task
        let result = await task.value
        if decodes[decodeKey] == task {
            decodes[decodeKey] = nil
        }
        return result
    }

    func loadRawData(
        reference: ArtworkReference,
        configuration: ServerConfiguration?
    ) async -> Data? {
        if case .file(let url) = reference {
            return try? Data(contentsOf: url)
        }

        let diskKey = ArtworkCacheKey.diskKey(for: reference, profileID: configuration?.profileIdentifier)
        let fileURL = directoryURL.appendingPathComponent(ArtworkCacheKey.filename(for: diskKey))
        if let cached = readDiskFile(at: fileURL) {
            return cached
        }

        return await fetchWithDeduplication(
            diskKey: diskKey,
            reference: reference,
            configuration: configuration,
            destinationURL: fileURL
        )
    }

    func clearDiskCache() {
        for entry in downloads.values {
            entry.task.cancel()
        }
        downloads.removeAll()
        decodes.values.forEach { $0.cancel() }
        decodes.removeAll()

        let fm = FileManager.default
        if let files = try? fm.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: nil) {
            for file in files {
                try? fm.removeItem(at: file)
            }
        }
    }

    private func fetchWithDeduplication(
        diskKey: String,
        reference: ArtworkReference,
        configuration: ServerConfiguration?,
        destinationURL: URL
    ) async -> Data? {
        let task: Task<Data?, Never>
        if var existing = downloads[diskKey] {
            existing.waiters += 1
            downloads[diskKey] = existing
            task = existing.task
        } else {
            let created = Task<Data?, Never> { [weak self] in
                guard let self else { return nil }
                return await self.performDownload(
                    reference: reference,
                    configuration: configuration,
                    destinationURL: destinationURL
                )
            }
            downloads[diskKey] = InFlightDownload(task: created, waiters: 1)
            task = created
        }

        return await withTaskCancellationHandler {
            let result = await task.value
            releaseWaiter(for: diskKey, task: task)
            return result
        } onCancel: {
            Task { await self.releaseWaiter(for: diskKey, task: task) }
        }
    }

    private func releaseWaiter(for diskKey: String, task: Task<Data?, Never>) {
        guard var entry = downloads[diskKey], entry.task == task else { return }
        entry.waiters -= 1
        if entry.waiters <= 0 {
            entry.task.cancel()
            downloads[diskKey] = nil
        } else {
            downloads[diskKey] = entry
        }
    }

    private func performDownload(
        reference: ArtworkReference,
        configuration: ServerConfiguration?,
        destinationURL: URL
    ) async -> Data? {
        await downloadLimiter.acquire()
        defer { Task { await downloadLimiter.release() } }
        guard !Task.isCancelled else { return nil }

        let session: URLSession
        let url: URL?
        switch reference {
        case .coverArt(let id):
            guard let configuration else { return nil }
            let client = NavidromeClient.shared(for: configuration)
            session = client.urlSession
            let constrained = NetworkMonitor.shared.currentSnapshot.isConstrained
            let requestedSize = constrained ? 300 : 1024
            url = try? await client.coverArtURL(for: id, size: requestedSize)
        case .remote(let remoteURL):
            if let configuration {
                session = NavidromeClient.shared(for: configuration).urlSession
            } else {
                session = fallbackSession
            }
            url = remoteURL
        case .file:
            return nil
        }

        guard let targetURL = url else { return nil }

        for attempt in 0..<2 {
            guard !Task.isCancelled else { return nil }
            do {
                var request = URLRequest(url: targetURL)
                request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse,
                      (200 ... 299).contains(http.statusCode),
                      ArtworkDecoder.isValidImageData(data) else {
                    if let http = response as? HTTPURLResponse,
                       (500 ... 599).contains(http.statusCode),
                       attempt == 0 {
                        try? await Task.sleep(for: .milliseconds(350))
                        continue
                    }
                    return nil
                }

                try? data.write(to: destinationURL, options: StoragePaths.atomicWriteOptions)
                writesSincePrune += 1
                if writesSincePrune >= 25 {
                    writesSincePrune = 0
                    let dir = directoryURL
                    let limit = diskLimitBytes
                    Task.detached(priority: .utility) {
                        Self.pruneDiskCache(directoryURL: dir, limitBytes: limit)
                    }
                }
                return data
            } catch {
                if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                    return nil
                }
                if attempt == 0 {
                    try? await Task.sleep(for: .milliseconds(350))
                    continue
                }
                artworkLogger.debug("Artwork fetch failed: \(String(describing: error), privacy: .public)")
                return nil
            }
        }
        return nil
    }

    private func readDiskFile(at url: URL) -> Data? {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else {
            return nil
        }
        // Throttled LRU mtime touch (only if older than 1 hour)
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let modDate = attrs[.modificationDate] as? Date,
           Date.now.timeIntervalSince(modDate) > 3600 {
            try? FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: url.path)
        }
        return data
    }

    private nonisolated static func pruneDiskCache(directoryURL: URL, limitBytes: Int64) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        var entries: [(url: URL, size: Int64, date: Date)] = []
        var totalSize: Int64 = 0
        for url in urls {
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                  let size = values.fileSize else { continue }
            let size64 = Int64(size)
            totalSize += size64
            entries.append((url, size64, values.contentModificationDate ?? .distantPast))
        }

        guard totalSize > limitBytes else { return }
        entries.sort { $0.date < $1.date }
        for entry in entries where totalSize > limitBytes {
            try? fm.removeItem(at: entry.url)
            totalSize -= entry.size
        }
    }
}
