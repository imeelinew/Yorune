import Foundation

/// Centralizes Yorune's persistent & cache storage directories, iCloud backup exclusion,
/// lock-screen file protection, legacy cleanup, and disk usage inspection.
enum StoragePaths {
    static let defaultStreamCacheLimitBytes: Int64 = {
#if os(iOS)
        500 * 1_024 * 1_024 // 500 MB
#else
        2 * 1_024 * 1_024 * 1_024 // 2 GB
#endif
    }()

    static let defaultArtworkCacheLimitBytes: Int64 = 200 * 1_024 * 1_024 // 200 MB

    static func appSupportRoot(fileManager: FileManager = .default) -> URL {
        let base = fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? fileManager.temporaryDirectory
        return base.appendingPathComponent("Yorune", isDirectory: true)
    }

    static func cachesRoot(fileManager: FileManager = .default) -> URL {
        let base = fileManager.urls(
            for: .cachesDirectory,
            in: .userDomainMask
        ).first ?? fileManager.temporaryDirectory
        return base.appendingPathComponent("Yorune", isDirectory: true)
    }

    static func libraryRoot(fileManager: FileManager = .default) -> URL {
        appSupportRoot(fileManager: fileManager)
            .appendingPathComponent("Library", isDirectory: true)
    }

    static func downloadsRoot(fileManager: FileManager = .default) -> URL {
        appSupportRoot(fileManager: fileManager)
            .appendingPathComponent("Downloads", isDirectory: true)
    }

    static func streamCacheRoot(fileManager: FileManager = .default) -> URL {
        cachesRoot(fileManager: fileManager)
            .appendingPathComponent("StreamCache", isDirectory: true)
    }

    static func artworkCacheRoot(fileManager: FileManager = .default) -> URL {
        cachesRoot(fileManager: fileManager)
            .appendingPathComponent("Artwork", isDirectory: true)
    }

    static func legacyArtworkRoot(fileManager: FileManager = .default) -> URL {
        appSupportRoot(fileManager: fileManager)
            .appendingPathComponent("Artwork", isDirectory: true)
    }

    /// Creates a directory, marks it excluded from iCloud/Time Machine backup when requested,
    /// and ensures lock-screen-compatible file protection on iOS.
    @discardableResult
    static func prepareDirectory(
        _ url: URL,
        excludeFromBackup: Bool = true,
        fileManager: FileManager = .default
    ) -> URL {
        try? fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        if excludeFromBackup {
            var mutableURL = url
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? mutableURL.setResourceValues(values)
        }
#if os(iOS)
        try? fileManager.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
#endif
        return url
    }

    static var atomicWriteOptions: Data.WritingOptions {
#if os(iOS)
        [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
#else
        [.atomic]
#endif
    }

    /// Runs once on startup to mark directories non-backed-up, remove legacy Application Support artwork,
    /// and sweep orphaned streaming/download temporary files left behind by prior crashes.
    static func performStartupMaintenance(fileManager: FileManager = .default) {
        _ = prepareDirectory(appSupportRoot(fileManager: fileManager), excludeFromBackup: true, fileManager: fileManager)
        _ = prepareDirectory(libraryRoot(fileManager: fileManager), excludeFromBackup: true, fileManager: fileManager)
        _ = prepareDirectory(downloadsRoot(fileManager: fileManager), excludeFromBackup: true, fileManager: fileManager)
        _ = prepareDirectory(streamCacheRoot(fileManager: fileManager), excludeFromBackup: true, fileManager: fileManager)
        _ = prepareDirectory(artworkCacheRoot(fileManager: fileManager), excludeFromBackup: true, fileManager: fileManager)

        let legacyArtwork = legacyArtworkRoot(fileManager: fileManager)
        if fileManager.fileExists(atPath: legacyArtwork.path) {
            try? fileManager.removeItem(at: legacyArtwork)
        }

        sweepOrphanedTemporaryFiles(fileManager: fileManager)
    }

    static func sweepOrphanedTemporaryFiles(fileManager: FileManager = .default) {
        let tempDir = fileManager.temporaryDirectory
        let prefixes = ["yorune-stream-", "yorune-complete-", "yorune-download-"]
        guard let entries = try? fileManager.contentsOfDirectory(
            at: tempDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return }

        for entry in entries where prefixes.contains(where: { entry.lastPathComponent.hasPrefix($0) }) {
            try? fileManager.removeItem(at: entry)
        }
    }

    static func directorySizeBytes(
        at url: URL,
        fileManager: FileManager = .default
    ) -> Int64 {
        guard fileManager.fileExists(atPath: url.path),
              let enumerator = fileManager.enumerator(
                at: url,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
              ) else {
            return 0
        }

        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize else { continue }
            total += Int64(size)
        }
        return total
    }
}

struct StorageUsageSnapshot: Sendable, Equatable {
    let downloadsBytes: Int64
    let streamCacheBytes: Int64
    let artworkCacheBytes: Int64
    let libraryCacheBytes: Int64

    var totalBytes: Int64 {
        downloadsBytes + streamCacheBytes + artworkCacheBytes + libraryCacheBytes
    }
}
