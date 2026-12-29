import SwiftUI
import UIKit

final class YoruneiOSAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        IOSBackgroundDownloadCoordinator.shared.handleBackgroundSessionEvents(
            identifier: identifier,
            completionHandler: completionHandler
        )
    }
}

@main
struct YoruneiOSApp: App {
    @UIApplicationDelegateAdaptor(YoruneiOSAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var appModel = AppModel()

    var body: some Scene {
        WindowGroup {
            IOSContentView()
                .environmentObject(appModel)
                .environment(\.locale, appModel.settings.language.locale)
                .preferredColorScheme(appModel.settings.appearance.colorScheme)
                .task(id: scenePhase) {
                    switch scenePhase {
                    case .active:
                        await appModel.library.runAutomaticSync()
                    case .background:
                        appModel.handleBackgroundTransition()
                    case .inactive:
                        appModel.playback.persistPlaybackStateNow()
                    @unknown default:
                        break
                    }
                }
        }
    }
}
