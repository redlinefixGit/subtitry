import AVFoundation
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
            // Страница живёт всё время (в ней хранятся настройки), экран настройки лежит поверх неё.
            ZStack {
                WebScreen().ignoresSafeArea()
                if model.configured && !model.pageReady {
                    LoadingView().transition(.opacity)
                }
                if !model.configured {
                    SetupView().transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.2), value: model.configured)
            .animation(.easeOut(duration: 0.2), value: model.pageReady)
            .environmentObject(model)
            .onChange(of: phase) { _, now in
                if now == .active { model.refreshIfStale() }
            }
            .onChange(of: model.configured) { _, on in if on { askMediaAccess() } }
            .onAppear { if model.configured { askMediaAccess() } }
        }
    }
}

/// Разрешения на микрофон и камеру спрашиваем заранее, при запуске, а не в разгар звонка.
private func askMediaAccess() {
    for type in [AVMediaType.audio, .video] where AVCaptureDevice.authorizationStatus(for: type) == .notDetermined {
        AVCaptureDevice.requestAccess(for: type) { _ in }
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
