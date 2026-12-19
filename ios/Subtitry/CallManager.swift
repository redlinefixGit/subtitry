import AVFoundation
import CallKit
import PushKit

/// Входящие вызовы: уведомление от сервера (PushKit) → системный экран звонка (CallKit) →
/// по «Ответить» страница внутри приложения начинает видеозвонок.
final class CallManager: NSObject {
    static let shared = CallManager()

    private var registry: PKPushRegistry?
    private let provider: CXProvider
    private var current: UUID?
    private var answered = false
    private var sawActive = false
    private var ringTimeout: DispatchWorkItem?
    private var watchdog: DispatchWorkItem?

    /// Идёт системный звонок (звонит или уже отвечен).
    var inCall: Bool { current != nil }
    /// Системный звонок отвечен, страница должна его поддерживать.
    var answeredCall: Bool { current != nil && answered }

    private override init() {
        let cfg = CXProviderConfiguration()
        cfg.supportsVideo = true
        cfg.maximumCallGroups = 1
        cfg.maximumCallsPerCallGroup = 1
        cfg.supportedHandleTypes = [.generic]
        cfg.includesCallsInRecents = false
        provider = CXProvider(configuration: cfg)
        super.init()
        provider.setDelegate(self, queue: .main)
    }

    func start() {
        guard registry == nil else { return }
        let reg = PKPushRegistry(queue: .main)
        reg.delegate = self
        reg.desiredPushTypes = [.voIP]
        registry = reg
        AppModel.shared.onCallState = { [weak self] state, why in self?.pageCallState(state, why: why) }
    }

    /// Страница сообщает состояние разговора: по нему ведём системный звонок.
    private func pageCallState(_ state: String, why: String?) {
        guard let id = current else { return }
        if !answered {
            // Внук ответил кнопкой на самой странице (приложение было открыто), а системный
            // звонок ещё звонит: убираем его, разговор уже идёт на странице.
            if state != "idle" {
                provider.reportCall(with: id, endedAt: nil, reason: .answeredElsewhere)
                clear()
            }
            return
        }
        if state == "idle" {
            guard sawActive || why != nil else { return }
            provider.reportCall(with: id, endedAt: nil, reason: why == nil ? .remoteEnded : .failed)
            clear()
        } else {
            sawActive = true
            watchdog?.cancel()
            watchdog = nil
        }
    }

    /// Страница готова начать разговор сама: системный вызов больше не нужен. Пока он звонит
    /// или идёт, iOS держит звук за собой и не даёт странице микрофон, поэтому убираем его.
    func release() {
        guard let id = current else { return }
        provider.reportCall(with: id, endedAt: nil, reason: .answeredElsewhere)
        clear()
    }

    /// Дед отменил вызов, пока iPhone звонил.
    func incomingGone() {
        guard let id = current, !answered else { return }
        provider.reportCall(with: id, endedAt: nil, reason: .remoteEnded)
        clear()
    }

    private func clear() {
        if current != nil { AppModel.shared.js("window.subsNative && subsNative({ringing: false})") }
        ringTimeout?.cancel()
        ringTimeout = nil
        watchdog?.cancel()
        watchdog = nil
        current = nil
        answered = false
        sawActive = false
    }
}

extension CallManager: PKPushRegistryDelegate {
    func pushRegistry(_ registry: PKPushRegistry, didUpdate credentials: PKPushCredentials, for type: PKPushType) {
        guard type == .voIP else { return }
        AppModel.shared.setVoipToken(credentials.token.map { String(format: "%02x", $0) }.joined())
    }

    func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPush payload: PKPushPayload,
                      for type: PKPushType, completion: @escaping () -> Void) {
        // iOS требует показать вызов на каждое VoIP-уведомление, иначе перестаёт их доставлять.
        let who = (payload.dictionaryPayload["who"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(40)) } ?? "Дед"
        let id = UUID()
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: who)
        update.localizedCallerName = who
        update.hasVideo = true
        update.supportsHolding = false
        update.supportsGrouping = false
        update.supportsUngrouping = false
        update.supportsDTMF = false
        let busy = current != nil || AppModel.shared.pageState != "idle"
        provider.reportNewIncomingCall(with: id, update: update) { [weak self] error in
            defer { completion() }
            guard let self, error == nil else { return }
            if busy {
                // Уже звоним или разговариваем: второй вызов сразу закрываем.
                self.provider.reportCall(with: id, endedAt: nil, reason: .answeredElsewhere)
                return
            }
            self.current = id
            self.answered = false
            self.sawActive = false
            // Заранее загружаем страницу, чтобы после ответа звонок начался быстрее.
            AppModel.shared.ensureLoaded()
            AppModel.shared.js("window.subsNative && subsNative({ringing: true})")
            let timeout = DispatchWorkItem { [weak self] in
                guard let self, self.current == id, !self.answered else { return }
                self.provider.reportCall(with: id, endedAt: nil, reason: .unanswered)
                self.clear()
            }
            self.ringTimeout = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + 45, execute: timeout)
        }
    }

    func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {}
}

extension CallManager: CXProviderDelegate {
    func providerDidReset(_ provider: CXProvider) {
        AppModel.shared.hangup()
        clear()
    }

    func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        ringTimeout?.cancel()
        answered = true
        // Звуком управляет сам встроенный браузер: приложение настройки звука не трогает.
        AppModel.shared.answered()
        // Если страница так и не начала звонок (не открылась, нет связи, телефон не разблокировали),
        // системный звонок не должен висеть бесконечно.
        let id = action.callUUID
        let dog = DispatchWorkItem { [weak self] in
            guard let self, self.current == id, !self.sawActive else { return }
            self.provider.reportCall(with: id, endedAt: nil, reason: .failed)
            AppModel.shared.hangup()
            self.clear()
        }
        watchdog = dog
        DispatchQueue.main.asyncAfter(deadline: .now() + 90, execute: dog)
        action.fulfill()
    }

    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        AppModel.shared.hangup()
        clear()
        action.fulfill()
    }

    func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        AppModel.shared.mute(action.isMuted)
        action.fulfill()
    }
}
