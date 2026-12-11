import SwiftUI

/// Приложение — оболочка вокруг страницы say.html: показывает системный экран входящего
/// вызова, когда звонит дед, и открывает страницу звонка с субтитрами.
@main
struct SubtitryApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel.shared
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            Group {
                if model.configured {
                    WebScreen().ignoresSafeArea()
                } else {
                    SetupView()
                }
            }
            .environmentObject(model)
            .onChange(of: phase) { _, now in
                if now == .active { model.refreshIfStale() }
            }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // Регистрация для вызовов должна произойти при каждом запуске, в том числе когда
        // систему разбудило уведомление о звонке, а окна ещё нет.
        CallManager.shared.start()
        return true
    }
}
