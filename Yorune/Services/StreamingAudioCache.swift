import AVFoundation
import Foundation
import OSLog
import UniformTypeIdentifiers

private let streamingLogger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "Yorune",
    category: "StreamingAudioCache"
)

/// Shared pooled `URLSession` for all `StreamingAudioCache` instances so consecutive songs
/// reuse TCP, TLS 1.3, HTTP/2, and BBR congestion windows across RackNerd WAN links.
final class StreamingSessionPool: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = StreamingSessionPool()

    let queue = DispatchQueue(label: "Yorune.StreamingSessionPool", qos: .userInitiated)
    private var handlers: [Int: StreamingAudioCache] = [:]
    private let delegateQueue: OperationQueue
    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpMaximumConnectionsPerHost = 4
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60 * 60
        return URLSession(configuration: configuration, delegate: self, delegateQueue: delegateQueue)
    }()

    override init() {
        let opQueue = OperationQueue()
        opQueue.name = "Yorune.StreamingSessionPool.Delegate"
        opQueue.maxConcurrentOperationCount = 1
        opQueue.underlyingQueue = queue
        self.delegateQueue = opQueue
        super.init()
    }

    /// Must be called on `queue`.
    func startTask(for request: URLRequest, owner: StreamingAudioCache) -> URLSessionDataTask {
        dispatchPrecondition(condition: .onQueue(queue))
        let task = session.dataTask(with: request)
        task.priority = URLSessionTask.highPriority
        handlers[task.taskIdentifier] = owner
        task.resume()
        return task
    }

    /// Must be called on `queue`.
    func detachTask(_ task: URLSessionTask) {
        dispatchPrecondition(condition: .onQueue(queue))
        handlers.removeValue(forKey: task.taskIdentifier)
    }

    func detachTaskAsync(_ task: URLSessionTask) {
        let id = task.taskIdentifier
        queue.async { [weak self] in
            self?.handlers.removeValue(forKey: id)
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let owner = handlers[dataTask.taskIdentifier] else {
            completionHandler(.cancel)
            return
        }
        owner.handleResponse(dataTask: dataTask, response: response, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        handlers[dataTask.taskIdentifier]?.handleData(dataTask: dataTask, data: data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let owner = handlers.removeValue(forKey: task.taskIdentifier)
        owner?.handleComplete(task: task, error: error)
    }
}

/// One sparse temp file serves `AVPlayer` progressively and publishes a complete file once
/// every byte exists. Uses an initial 64 KiB probe to learn total length and container layout,
/// then switches to open-ended HTTP/2 streaming (`Range: bytes=<offset>-<holeEnd>`) to
/// saturate high-RTT WAN links (BBR + 32 MB buffers) in 1–2 RTTs instead of hundreds of chunks.
/// Transient chunk/transport failures retry in-place with exponential backoff without
/// discarding already-downloaded sparse ranges.
final class StreamingAudioCache: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    let asset: AVURLAsset
    let isTranscoded: Bool

    private let sourceURL: URL
    private let fileURL: URL
    private let file: FileHandle
    private let fileDescriptor: Int32
    private let queue: DispatchQueue
    private let pool: StreamingSessionPool
    private var task: URLSessionDataTask?
    private var taskCancelling = false
    private var retryWorkItem: DispatchWorkItem?
    private var networkObserverID: UUID?

    private var requests: [AVAssetResourceLoadingRequest] = []
    private var ranges: [Range<Int64>] = []
    private var length: Int64?
    private var mimeType: String?
    private var filename: String?
    private var writeOffset: Int64 = 0
    private var requestEnd: Int64 = 0
    private var requestedStart: Int64 = 0
    private var taskReceivedBytes = false
    private var receivesFullResponse = false
    private var playbackReleased = false
    private var playbackPaused = false
    private var keepDownloading = false
    private var strongETag: String?
    private var lastModified: String?
    private var errorBuffer: Data?
    private var errorMimeType: String?
    private var retryCount = 0
    private var stopped = false
    private var terminalError: Error?
    private var reportedCompletion = false
    private let completion: (Result<NavidromeDownload, Error>) -> Void

    private static let initialProbeSize: Int64 = 64 * 1024
    private static let maxTransientRetries = 4
    private static let seekCancelLeadThreshold: Int64 = 512 * 1024
    private static let retryDelays: [TimeInterval] = [0.3, 0.8, 2.0, 4.0]

    init(
        url: URL,
        isTranscoded: Bool = false,
        pool: StreamingSessionPool = .shared,
        completion: @escaping (Result<NavidromeDownload, Error>) -> Void
    ) throws {
        sourceURL = url
        self.isTranscoded = isTranscoded
        self.pool = pool
        self.queue = pool.queue
        self.completion = completion

        fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("yorune-stream-\(UUID().uuidString)")
        let attributes: [FileAttributeKey: Any]
#if os(iOS)
        attributes = [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
#else
        attributes = [:]
#endif
        guard FileManager.default.createFile(atPath: fileURL.path, contents: nil, attributes: attributes) else {
            throw CocoaError(.fileWriteUnknown)
        }
        file = try FileHandle(forUpdating: fileURL)
        fileDescriptor = file.fileDescriptor

        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            try? file.close()
            try? FileManager.default.removeItem(at: fileURL)
            throw NavidromeError.invalidURL
        }
        components.scheme = "yorune-audio"
        guard let customURL = components.url else {
            try? file.close()
            try? FileManager.default.removeItem(at: fileURL)
            throw NavidromeError.invalidURL
        }
        asset = AVURLAsset(url: customURL)
        super.init()

        asset.resourceLoader.setDelegate(self, queue: queue)
        networkObserverID = NetworkMonitor.shared.addObserver { [weak self] snapshot in
            guard snapshot.isConnected, !snapshot.isSystemAsleep else { return }
            self?.queue.async { [weak self] in
                guard let self, !self.stopped, self.terminalError == nil else { return }
                if self.retryWorkItem != nil {
                    self.retryWorkItem?.cancel()
                    self.retryWorkItem = nil
                    self.fetchNextRange()
                }
            }
        }
    }

    deinit {
        if let networkObserverID {
            NetworkMonitor.shared.removeObserver(networkObserverID)
        }
        retryWorkItem?.cancel()
        if let task {
            pool.detachTaskAsync(task)
            task.cancel()
        }
        try? file.close()
        try? FileManager.default.removeItem(at: fileURL)
    }

    func retainForDownload() {
        queue.async {
            self.keepDownloading = true
            if !self.stopped, self.terminalError == nil, self.task == nil, self.retryWorkItem == nil {
                self.fetchNextRange()
            }
        }
    }

    func setPaused(_ paused: Bool) {
        queue.async {
            guard self.playbackPaused != paused else { return }
            self.playbackPaused = paused
            if paused {
                // Stop background hole-filling while paused so iOS suspension doesn't kill an idle socket.
                if !self.keepDownloading, let task = self.task, !self.taskCancelling, self.requests.isEmpty {
                    self.taskCancelling = true
                    task.cancel()
                }
                if !self.keepDownloading {
                    self.retryWorkItem?.cancel()
                    self.retryWorkItem = nil
                }
            } else if !self.stopped, self.terminalError == nil {
                self.fetchNextRange()
            }
        }
    }

    func releasePlayback() {
        queue.async {
            self.playbackReleased = true
            if !self.keepDownloading || self.reportedCompletion { self.stop() }
        }
    }

    /// Cancelling/removing a download must not interrupt the song currently playing.
    func discardDownload() {
        queue.async {
            self.keepDownloading = false
            self.report(.failure(URLError(.cancelled)))
            if self.playbackReleased { self.stop() }
        }
    }

    func cancel() {
        queue.async { self.stop() }
    }

    private func stop() {
        guard !stopped else { return }
        stopped = true
        if let networkObserverID {
            NetworkMonitor.shared.removeObserver(networkObserverID)
            self.networkObserverID = nil
        }
        retryWorkItem?.cancel()
        retryWorkItem = nil
        if let task {
            pool.detachTask(task)
            task.cancel()
            self.task = nil
        }
        requests.forEach { $0.finishLoading(with: URLError(.cancelled)) }
        requests.removeAll()
        try? file.close()
        try? FileManager.default.removeItem(at: fileURL)
        report(.failure(URLError(.cancelled)))
    }

    // MARK: - AVAssetResourceLoaderDelegate

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard !stopped else {
            request.finishLoading(with: URLError(.cancelled))
            return true
        }
        requests.append(request)
        serveRequests()
        fetchNextRange()
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
        requests.removeAll { $0 === request }
    }

    // MARK: - Range Planning & Adaptive Streaming

    private struct PlannedRange {
        let offset: Int64
        let explicitEnd: Int64? // exclusive; nil means open-ended to EOF
    }

    /// Prefer the player's missing bytes (including MP4 tail metadata), then fill remaining holes.
    private func planNextRange() -> PlannedRange? {
        for request in requests.reversed() {
            guard let data = request.dataRequest else { continue }
            let offset = max(data.requestedOffset, data.currentOffset)
            guard length == nil || offset < length! else { continue }

            let nextHoleBound = ranges.first(where: { $0.lowerBound > offset })?.lowerBound
            if length == nil {
                // First probe: keep small (64 KiB) so slow links & non-fast-start ALAC/FLAC
                // learn total length and pivot to tail metadata quickly.
                let end = min(offset + Self.initialProbeSize, nextHoleBound ?? Int64.max)
                return PlannedRange(offset: offset, explicitEnd: end)
            }
            if !data.requestsAllDataToEndOfResource {
                // Bounded AVPlayer probe (e.g. tail moov atom): fetch the requested window
                // (at least 64 KiB) capped at next cached range and EOF.
                let requestedEnd = data.requestedOffset + Int64(data.requestedLength)
                var end = max(requestedEnd, offset + Self.initialProbeSize)
                if let length { end = min(end, length) }
                if let nextHoleBound { end = min(end, nextHoleBound) }
                return end > offset ? PlannedRange(offset: offset, explicitEnd: end) : nil
            }
            // Sequential playback to end: open-ended Range up to next cached range (or EOF)
            // so HTTP/2 + BBR saturates trans-Pacific WAN links in 1 RTT!
            if let nextHoleBound {
                return nextHoleBound > offset ? PlannedRange(offset: offset, explicitEnd: nextHoleBound) : nil
            }
            return PlannedRange(offset: offset, explicitEnd: length)
        }

        // No pending AVPlayer reads: fill remaining sparse holes unless paused without pin.
        if playbackPaused && !keepDownloading {
            return nil
        }

        var offset: Int64 = 0
        for range in ranges {
            if range.lowerBound > offset { break }
            offset = max(offset, range.upperBound)
        }
        guard length == nil || offset < length! else { return nil }
        let nextHoleBound = ranges.first(where: { $0.lowerBound > offset })?.lowerBound
        if length == nil {
            let end = min(offset + Self.initialProbeSize, nextHoleBound ?? Int64.max)
            return PlannedRange(offset: offset, explicitEnd: end)
        }
        if let nextHoleBound {
            return nextHoleBound > offset ? PlannedRange(offset: offset, explicitEnd: nextHoleBound) : nil
        }
        return PlannedRange(offset: offset, explicitEnd: length)
    }

    private func fetchNextRange() {
        guard !stopped, terminalError == nil else { return }
        guard let planned = planNextRange() else { return }

        if let task {
            if !receivesFullResponse, !taskCancelling {
                // Cancel the active stream only if the player jumped backwards or significantly ahead
                // of the current sequential cursor (or outside its bounded end).
                // Keep the task attached so URLSession drains already-buffered bytes before
                // handleComplete(.cancelled) triggers the next request.
                let behindCursor = planned.offset < writeOffset
                let pastBoundedEnd = planned.offset >= requestEnd
                let jumpedFarAhead = planned.offset > writeOffset + Self.seekCancelLeadThreshold
                if behindCursor || pastBoundedEnd || jumpedFarAhead {
                    taskCancelling = true
                    task.cancel()
                }
            }
            return
        }

        retryWorkItem?.cancel()
        retryWorkItem = nil

        var request = URLRequest(url: sourceURL)
        let rangeHeader: String
        let expectedEnd: Int64
        if let explicitEnd = planned.explicitEnd {
            guard explicitEnd > planned.offset else { return }
            if let length, explicitEnd >= length {
                rangeHeader = "bytes=\(planned.offset)-"
                expectedEnd = length
            } else {
                rangeHeader = "bytes=\(planned.offset)-\(explicitEnd - 1)"
                expectedEnd = explicitEnd
            }
        } else {
            rangeHeader = "bytes=\(planned.offset)-"
            expectedEnd = length ?? Int64.max
        }

        request.setValue(rangeHeader, forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let ifRange = strongValidatorForIfRange() {
            request.setValue(ifRange, forHTTPHeaderField: "If-Range")
        }

        receivesFullResponse = false
        taskCancelling = false
        taskReceivedBytes = false
        errorBuffer = nil
        errorMimeType = nil
        requestedStart = planned.offset
        writeOffset = planned.offset
        requestEnd = expectedEnd
        task = pool.startTask(for: request, owner: self)
    }

    // MARK: - StreamingSessionPool Delegate Forwarding

    fileprivate func handleResponse(
        dataTask: URLSessionDataTask,
        response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard !stopped, task === dataTask else {
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse else {
            scheduleRetryOrFail(URLError(.badServerResponse))
            completionHandler(.cancel)
            return
        }

        // Capture Subsonic JSON/XML error bodies (e.g. error=70 stale ID) instead of blind failure.
        let lowerMime = http.mimeType?.lowercased() ?? ""
        if lowerMime.contains("xml") || lowerMime.contains("json") {
            errorBuffer = Data()
            errorMimeType = http.mimeType
            completionHandler(.allow)
            return
        }

        if [429, 500, 502, 503, 504].contains(http.statusCode) {
            scheduleRetryOrFail(NavidromeError.httpStatus(http.statusCode))
            completionHandler(.cancel)
            return
        }
        if http.statusCode == 416 {
            if let total = Self.parseUnsatisfiableTotal(http.value(forHTTPHeaderField: "Content-Range")),
               length == nil {
                length = total
                completionHandler(.cancel)
                return
            }
            fail(NavidromeError.httpStatus(416))
            completionHandler(.cancel)
            return
        }
        guard [200, 206].contains(http.statusCode) else {
            fail(NavidromeError.httpStatus(http.statusCode))
            completionHandler(.cancel)
            return
        }

        if let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased(),
           !encoding.isEmpty, encoding != "identity" {
            fail(URLError(.cannotDecodeContentData))
            completionHandler(.cancel)
            return
        }

        let responseETag = http.value(forHTTPHeaderField: "ETag")
        let responseLastModified = http.value(forHTTPHeaderField: "Last-Modified")
        if let responseETag, !Self.isWeakETag(responseETag) {
            if let existing = strongETag, existing != responseETag {
                fail(URLError(.badServerResponse))
                completionHandler(.cancel)
                return
            }
            strongETag = responseETag
        }
        if let responseLastModified {
            if let existing = lastModified, existing != responseLastModified {
                fail(URLError(.badServerResponse))
                completionHandler(.cancel)
                return
            }
            lastModified = responseLastModified
        }

        if http.statusCode == 206 {
            guard let parsed = Self.parseContentRange(http.value(forHTTPHeaderField: "Content-Range")),
                  parsed.start == requestedStart,
                  parsed.end >= parsed.start,
                  parsed.end < parsed.total,
                  parsed.end + 1 <= requestEnd,
                  length == nil || length == parsed.total else {
                fail(URLError(.badServerResponse))
                completionHandler(.cancel)
                return
            }
            length = parsed.total
            requestEnd = parsed.end + 1
        } else {
            receivesFullResponse = true
            writeOffset = 0
            length = http.expectedContentLength > 0 ? http.expectedContentLength : nil
            requestEnd = length ?? Int64.max
        }

        mimeType = http.mimeType
        filename = http.suggestedFilename
        serveRequests()
        completionHandler(.allow)
    }

    fileprivate func handleData(dataTask: URLSessionDataTask, data: Data) {
        guard !stopped, terminalError == nil, task === dataTask else { return }

        if errorBuffer != nil {
            if (errorBuffer?.count ?? 0) < 32 * 1024 {
                errorBuffer?.append(data)
            }
            return
        }

        do {
            guard Int64(data.count) <= requestEnd - writeOffset else {
                throw URLError(.badServerResponse)
            }
            try pwriteAll(data, at: writeOffset)
            let start = writeOffset
            writeOffset += Int64(data.count)
            if !data.isEmpty {
                taskReceivedBytes = true
                retryCount = 0
            }
            addRange(start..<writeOffset)
            persistCompletedFileIfNeeded()
            if !stopped { serveRequests() }
        } catch {
            fail(error)
        }
    }

    fileprivate func handleComplete(task completedTask: URLSessionTask, error: Error?) {
        guard !stopped, task === completedTask else { return }
        task = nil
        taskCancelling = false

        if let errorBuffer {
            self.errorBuffer = nil
            if let subsonicError = SubsonicErrorParser.parse(data: errorBuffer, mimeType: errorMimeType) {
                fail(subsonicError)
            } else {
                fail(URLError(.badServerResponse))
            }
            return
        }

        if terminalError != nil { return }

        if let error {
            if (error as? URLError)?.code == .cancelled {
                if !isComplete { fetchNextRange() }
                return
            }
            if !isComplete {
                scheduleRetryOrFail(error)
                return
            }
        } else {
            if length == nil {
                length = writeOffset
            }
            if writeOffset < requestEnd && requestEnd != Int64.max {
                scheduleRetryOrFail(URLError(.networkConnectionLost))
                return
            }
        }

        serveRequests()
        persistCompletedFileIfNeeded()
        if playbackReleased, reportedCompletion {
            stop()
        } else {
            fetchNextRange()
        }
    }

    // MARK: - Retry Logic

    private func scheduleRetryOrFail(_ error: Error) {
        guard !stopped, terminalError == nil else { return }
        guard Self.isRetryable(error), retryCount < Self.maxTransientRetries else {
            fail(error)
            return
        }

        let delay = Self.retryDelays[min(retryCount, Self.retryDelays.count - 1)]
        retryCount += 1
        streamingLogger.warning(
            "Transient stream error (\(String(describing: error), privacy: .public)); retry \(self.retryCount)/\(Self.maxTransientRetries) in \(delay, privacy: .public)s at offset \(self.writeOffset)"
        )

        retryWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped, self.terminalError == nil else { return }
            self.retryWorkItem = nil
            self.fetchNextRange()
        }
        retryWorkItem = item
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private static func isRetryable(_ error: Error) -> Bool {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut,
                 .networkConnectionLost,
                 .notConnectedToInternet,
                 .cannotConnectToHost,
                 .cannotFindHost,
                 .dnsLookupFailed,
                 .dataNotAllowed:
                return true
            default:
                return false
            }
        }
        if let navError = error as? NavidromeError {
            return navError.isTransient
        }
        return false
    }

    // MARK: - Persistence & Request Fulfillment

    private var isComplete: Bool {
        guard let length, length > 0 else { return false }
        return ranges == [0..<length]
    }

    private func persistCompletedFileIfNeeded() {
        guard isComplete, !reportedCompletion else { return }
        let owned = FileManager.default.temporaryDirectory
            .appendingPathComponent("yorune-complete-\(UUID().uuidString)")
        do {
            // Keep the player's file readable while the cache/download store takes ownership.
            do { try FileManager.default.linkItem(at: fileURL, to: owned) }
            catch { try FileManager.default.copyItem(at: fileURL, to: owned) }
            report(.success(NavidromeDownload(temporaryURL: owned, suggestedFilename: filename, mimeType: mimeType)))
        } catch {
            try? FileManager.default.removeItem(at: owned)
            report(.failure(error))
        }
    }

    private func addRange(_ newRange: Range<Int64>) {
        guard !newRange.isEmpty else { return }
        var insertIndex = ranges.firstIndex(where: { $0.lowerBound >= newRange.lowerBound }) ?? ranges.count
        var mergedRange = newRange

        if insertIndex > 0, ranges[insertIndex - 1].upperBound >= mergedRange.lowerBound {
            insertIndex -= 1
            mergedRange = ranges[insertIndex].lowerBound..<max(ranges[insertIndex].upperBound, mergedRange.upperBound)
            ranges.remove(at: insertIndex)
        }
        while insertIndex < ranges.count, ranges[insertIndex].lowerBound <= mergedRange.upperBound {
            mergedRange = mergedRange.lowerBound..<max(mergedRange.upperBound, ranges[insertIndex].upperBound)
            ranges.remove(at: insertIndex)
        }
        ranges.insert(mergedRange, at: insertIndex)
    }

    private func serveRequests() {
        requests.removeAll { request in
            if let terminalError {
                request.finishLoading(with: terminalError)
                return true
            }
            if let info = request.contentInformationRequest {
                guard let mimeType else { return false }
                // Wait for length unless we already know the server sent an unknown-length chunked 200 stream.
                if let length {
                    info.contentLength = length
                    info.isByteRangeAccessSupported = !receivesFullResponse
                } else if receivesFullResponse {
                    info.isByteRangeAccessSupported = false
                } else {
                    return false
                }
                info.contentType = Self.resolveContentType(mimeType: mimeType, filename: filename)
            }
            guard let data = request.dataRequest else {
                request.finishLoading()
                return true
            }
            var offset = max(data.currentOffset, data.requestedOffset)
            let end = data.requestsAllDataToEndOfResource
                ? (length ?? Int64.max)
                : min(data.requestedOffset + Int64(data.requestedLength), length ?? Int64.max)
            while offset < end, let range = ranges.first(where: { $0.contains(offset) }) {
                do {
                    let count = Int(min(min(range.upperBound, end) - offset, 256 * 1024))
                    let bytes = try preadChunk(at: offset, count: count)
                    guard !bytes.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
                    data.respond(with: bytes)
                    let next = max(data.currentOffset, data.requestedOffset)
                    guard next > offset else { break }
                    offset = next
                } catch {
                    request.finishLoading(with: error)
                    return true
                }
            }
            if offset >= end {
                request.finishLoading()
                return true
            }
            return false
        }
    }

    // MARK: - POSIX Offset I/O (Zero Seek Cursor Contention)

    private func pwriteAll(_ data: Data, at offset: Int64) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var written = 0
            let total = rawBuffer.count
            while written < total {
                let result = pwrite(
                    fileDescriptor,
                    base.advanced(by: written),
                    total - written,
                    off_t(offset + Int64(written))
                )
                if result < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                if result == 0 {
                    throw CocoaError(.fileWriteUnknown)
                }
                written += result
            }
        }
    }

    private func preadChunk(at offset: Int64, count: Int) throws -> Data {
        var buffer = Data(count: count)
        let bytesRead: Int = try buffer.withUnsafeMutableBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return 0 }
            while true {
                let result = pread(fileDescriptor, base, count, off_t(offset))
                if result < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                return result
            }
        }
        if bytesRead < count {
            buffer.removeSubrange(bytesRead..<count)
        }
        return buffer
    }

    // MARK: - HTTP & UTType Helpers

    private func strongValidatorForIfRange() -> String? {
        if let strongETag { return strongETag }
        if let lastModified { return lastModified }
        return nil
    }

    private static func isWeakETag(_ etag: String) -> Bool {
        etag.trimmingCharacters(in: .whitespaces).hasPrefix("W/")
    }

    private static func parseContentRange(_ raw: String?) -> (start: Int64, end: Int64, total: Int64)? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes ") else { return nil }
        let spec = trimmed.dropFirst(6).trimmingCharacters(in: .whitespaces)
        let parts = spec.split(separator: "/")
        guard parts.count == 2, let total = Int64(parts[1]) else { return nil }
        let bounds = parts[0].split(separator: "-")
        guard bounds.count == 2,
              let start = Int64(bounds[0]),
              let end = Int64(bounds[1]) else { return nil }
        return (start, end, total)
    }

    private static func parseUnsatisfiableTotal(_ raw: String?) -> Int64? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes */") else { return nil }
        return Int64(trimmed.dropFirst(8).trimmingCharacters(in: .whitespaces))
    }

    private static func resolveContentType(mimeType: String, filename: String?) -> String? {
        if let type = UTType(mimeType: mimeType), !type.isDynamic {
            return type.identifier
        }
        if let filename {
            let ext = URL(fileURLWithPath: filename).pathExtension.lowercased()
            if !ext.isEmpty, ext != "view", let type = UTType(filenameExtension: ext) {
                return type.identifier
            }
        }
        return UTType(mimeType: mimeType)?.identifier
    }

    private func fail(_ error: Error) {
        terminalError = error
        retryWorkItem?.cancel()
        retryWorkItem = nil
        if let task {
            pool.detachTask(task)
            task.cancel()
            self.task = nil
        }
        serveRequests()
        report(.failure(error))
    }

    private func report(_ result: Result<NavidromeDownload, Error>) {
        guard !reportedCompletion else { return }
        reportedCompletion = true
        completion(result)
        if playbackReleased { stop() }
    }
}
