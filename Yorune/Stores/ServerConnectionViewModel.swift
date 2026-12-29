import OSLog
import SwiftUI

private let connectionLogger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "Yorune",
    category: "ServerConnection"
)

struct ConnectionAlert: Identifiable {
    let id = UUID()
    let title: LocalizedStringKey
    let message: String?

    static let connected = ConnectionAlert(title: "Connected", message: nil)

    static func failure(_ error: Error) -> ConnectionAlert {
        let localizedError = error as? LocalizedError
        let description = localizedError?.errorDescription ?? error.localizedDescription
        let message = [description, localizedError?.recoverySuggestion]
            .compactMap { value in
                guard let value, !value.isEmpty else { return nil }
                return value
            }
            .joined(separator: "\n\n")
        return ConnectionAlert(
            title: "Connection Failed",
            message: message.isEmpty ? String(localized: "Unknown connection error.") : message
        )
    }
}

/// Shared Server Connection & Storage ViewModel used by both macOS `ServerSettingsView` and iOS `IOSSettingsView`.
@MainActor
final class ServerConnectionViewModel: ObservableObject {
    @Published var serverURL = ""
    @Published var fallbackURL = ""
    @Published var username = ""
    @Published var password = ""
    @Published private(set) var isTesting = false
    @Published private(set) var isConnecting = false
    @Published private(set) var probeSummary: String?
    @Published private(set) var probeIsError = false
    @Published private(set) var storageUsage: StorageUsageSnapshot?
    @Published var alert: ConnectionAlert?

    private let configurationStore: ServerConfigurationStore
    private let library: AlbumLibraryStore
    private let downloads: DownloadStore
    private let playback: PlaybackController
    private var activeTask: Task<Void, Never>?

    init(
        configurationStore: ServerConfigurationStore,
        library: AlbumLibraryStore,
        downloads: DownloadStore,
        playback: PlaybackController
    ) {
        self.configurationStore = configurationStore
        self.library = library
        self.downloads = downloads
        self.playback = playback
        loadConfiguration()
    }

    deinit {
        activeTask?.cancel()
    }

    var hasInput: Bool {
        !serverURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !password.isEmpty
    }

    var isBusy: Bool {
        isTesting || isConnecting
    }

    func loadConfiguration() {
        guard let configuration = configurationStore.configuration else { return }
        serverURL = configuration.serverURL
        fallbackURL = configuration.fallbackURL ?? ""
        username = configuration.username
        password = configuration.password
    }

    func refreshStorageUsage() {
        Task { [weak self] in
            guard let self else { return }
            storageUsage = await downloads.computeStorageUsage()
        }
    }

    func clearStreamCache() {
        downloads.clearStreamCache()
        refreshStorageUsage()
    }

    func clearArtworkCache() {
        Task { [weak self] in
            await ArtworkCache.shared.clearCache()
            self?.refreshStorageUsage()
        }
    }

    func removeAllDownloads() {
        downloads.removeAllDownloads()
        refreshStorageUsage()
    }

    func testConnection() {
        activeTask?.cancel()
        let configuration = currentDraftConfiguration()
        isTesting = true
        probeSummary = nil
        probeIsError = false

        activeTask = Task { [weak self] in
            guard let self else { return }
            defer { isTesting = false }
            do {
                let info = try await library.testConnection(using: configuration)
                guard !Task.isCancelled else { return }
                let versionPart = info.serverVersion.map { "Navidrome \($0)" } ?? "Server"
                probeSummary = "\(versionPart) · \(info.latencyMilliseconds) ms"
                probeIsError = false
            } catch {
                guard !Task.isCancelled else { return }
                let formatted = ConnectionAlert.failure(error).message ?? error.localizedDescription
                probeSummary = formatted
                probeIsError = true
                connectionLogger.error("Test connection failed: \(formatted, privacy: .public)")
            }
        }
    }

    func saveAndConnect() {
        activeTask?.cancel()
        let configuration = currentDraftConfiguration()
        let previousConfiguration = configurationStore.configuration

        isConnecting = true
        probeSummary = nil
        probeIsError = false

        activeTask = Task { [weak self] in
            guard let self else { return }
            defer { isConnecting = false }
            do {
                try await library.connect(using: configuration)
                guard !Task.isCancelled else { return }
                if let normalized = configuration.normalized,
                   previousConfiguration?.serverURL != normalized.serverURL
                    || previousConfiguration?.username != normalized.username {
                    playback.stopAndClearQueue()
                }
                loadConfiguration()
                refreshStorageUsage()
                alert = .connected
            } catch {
                guard !Task.isCancelled else { return }
                let result = ConnectionAlert.failure(error)
                connectionLogger.error("Connection failed: \(result.message ?? "Unknown error", privacy: .public)")
                alert = result
            }
        }
    }

    func cancelActiveTask() {
        activeTask?.cancel()
        activeTask = nil
    }

    private func currentDraftConfiguration() -> ServerConfiguration {
        let trimmedFallback = fallbackURL.trimmingCharacters(in: .whitespacesAndNewlines)
        return ServerConfiguration(
            serverURL: serverURL,
            username: username,
            password: password,
            fallbackURL: trimmedFallback.isEmpty ? nil : trimmedFallback
        )
    }

    static func formattedBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }
}
