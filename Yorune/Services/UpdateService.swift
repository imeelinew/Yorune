import Combine
import OSLog
import Sparkle

private let updateLogger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "Yorune",
    category: "SparkleUpdates"
)

/// Owns Sparkle for the lifetime of the app. Sparkle persists its own preferences.
@MainActor
final class UpdateService: NSObject, ObservableObject, SPUUpdaterDelegate {
    @Published private(set) var canCheckForUpdates = false
    @Published private(set) var automaticallyChecksForUpdates = false
    @Published private(set) var lastUpdateCheckDate: Date?

    var onWillRelaunch: (@MainActor () -> Void)?

    private var updaterController: SPUStandardUpdaterController!

    override init() {
        super.init()
        let controller = SPUStandardUpdaterController(
            startingUpdater: false,
            updaterDelegate: self,
            userDriverDelegate: nil
        )
        self.updaterController = controller
        let updater = controller.updater
        updater.publisher(for: \.canCheckForUpdates)
            .receive(on: RunLoop.main)
            .assign(to: &$canCheckForUpdates)
        updater.publisher(for: \.automaticallyChecksForUpdates)
            .receive(on: RunLoop.main)
            .assign(to: &$automaticallyChecksForUpdates)
        updater.publisher(for: \.lastUpdateCheckDate)
            .receive(on: RunLoop.main)
            .assign(to: &$lastUpdateCheckDate)
    }

    func start() {
        guard ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] != "1" else {
            return
        }
        updaterController.startUpdater()
    }

    func checkForUpdates() {
        guard canCheckForUpdates else { return }
        updaterController.checkForUpdates(nil)
    }

    func setAutomaticallyChecksForUpdates(_ enabled: Bool) {
        let updater = updaterController.updater
        guard updater.automaticallyChecksForUpdates != enabled else { return }
        updater.automaticallyChecksForUpdates = enabled
    }

    // MARK: - SPUUpdaterDelegate

    nonisolated func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        Task { @MainActor [weak self] in
            self?.onWillRelaunch?()
        }
    }

    nonisolated func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        updateLogger.warning("Sparkle update check aborted: \(String(describing: error), privacy: .public)")
    }

    nonisolated func updater(_ updater: SPUUpdater, failedToDownloadUpdate item: SUAppcastItem, error: Error) {
        updateLogger.error(
            "Sparkle failed downloading \(item.displayVersionString, privacy: .public): \(String(describing: error), privacy: .public)"
        )
    }
}
