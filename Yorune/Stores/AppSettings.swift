import Foundation

@MainActor
final class AppSettings: ObservableObject {
    private enum Key {
        static let language = "appLanguage"
        static let appearance = "appAppearance"
        static let wifiStreamQuality = "network.wifiStreamQuality"
        static let cellularStreamQuality = "network.cellularStreamQuality"
        static let downloadOverCellular = "network.downloadOverCellular"
        static let streamCacheLimitMB = "storage.streamCacheLimitMB"
#if os(macOS)
        static let launchAtLogin = "launchAtLogin"
#endif
    }

    private let defaults: UserDefaults
#if os(macOS)
    private var reconcilingLaunchAtLogin = false
#endif

    @Published var language: AppLanguage {
        didSet {
            defaults.set(language.rawValue, forKey: Key.language)
        }
    }

    @Published var appearance: AppAppearance {
        didSet {
            defaults.set(appearance.rawValue, forKey: Key.appearance)
            appearance.apply()
        }
    }

    @Published var wifiStreamQuality: StreamQuality {
        didSet {
            defaults.set(wifiStreamQuality.rawValue, forKey: Key.wifiStreamQuality)
        }
    }

    @Published var cellularStreamQuality: StreamQuality {
        didSet {
            defaults.set(cellularStreamQuality.rawValue, forKey: Key.cellularStreamQuality)
        }
    }

    @Published var downloadOverCellular: Bool {
        didSet {
            defaults.set(downloadOverCellular, forKey: Key.downloadOverCellular)
        }
    }

    @Published var streamCacheLimitMB: Int {
        didSet {
            let clamped = max(100, streamCacheLimitMB)
            if clamped != streamCacheLimitMB {
                streamCacheLimitMB = clamped
                return
            }
            defaults.set(clamped, forKey: Key.streamCacheLimitMB)
        }
    }

    var streamCacheLimitBytes: Int64 {
        Int64(streamCacheLimitMB) * 1_024 * 1_024
    }

#if os(macOS)
    @Published var launchAtLogin: Bool {
        didSet {
            guard !reconcilingLaunchAtLogin else { return }

            let actualValue = LaunchAtLogin.set(launchAtLogin)
            defaults.set(actualValue, forKey: Key.launchAtLogin)

            guard actualValue != launchAtLogin else { return }
            reconcilingLaunchAtLogin = true
            launchAtLogin = actualValue
            reconcilingLaunchAtLogin = false
        }
    }
#endif

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.language = defaults.string(forKey: Key.language)
            .flatMap(AppLanguage.init(rawValue:)) ?? .system
        self.appearance = defaults.string(forKey: Key.appearance)
            .flatMap(AppAppearance.init(rawValue:)) ?? .system
        self.wifiStreamQuality = defaults.string(forKey: Key.wifiStreamQuality)
            .flatMap(StreamQuality.init(rawValue:)) ?? .original
        let defaultCellular: StreamQuality = {
#if os(iOS)
            .high256
#else
            .original
#endif
        }()
        self.cellularStreamQuality = defaults.string(forKey: Key.cellularStreamQuality)
            .flatMap(StreamQuality.init(rawValue:)) ?? defaultCellular
        self.downloadOverCellular = defaults.object(forKey: Key.downloadOverCellular) as? Bool ?? false
        let defaultLimitMB = Int(StoragePaths.defaultStreamCacheLimitBytes / (1_024 * 1_024))
        let storedLimit = defaults.integer(forKey: Key.streamCacheLimitMB)
        self.streamCacheLimitMB = storedLimit >= 100 ? storedLimit : defaultLimitMB
#if os(macOS)
        self.launchAtLogin = LaunchAtLogin.isEnabled
#endif
    }

    func effectiveStreamQuality(for network: NetworkStatusSnapshot) -> StreamQuality {
        if network.isConstrained {
            return .low128
        }
        return network.isExpensive ? cellularStreamQuality : wifiStreamQuality
    }

#if os(macOS)
    func refreshLaunchAtLogin() {
        let actualValue = LaunchAtLogin.isEnabled
        guard launchAtLogin != actualValue else { return }

        reconcilingLaunchAtLogin = true
        launchAtLogin = actualValue
        reconcilingLaunchAtLogin = false
    }
#endif
}
