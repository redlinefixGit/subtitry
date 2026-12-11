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

    var inCall: Bool { current != nil }

    private override init() {
        let cfg = CXProviderConfiguration()
        cfg.supportsVideo = true
        cfg.maximumCallGroups = 1
        cfg.maximumCallsPerCallGroup = 1
        cfg.supportedHandleTypes = [.generic]
        cfg.includesCallsInRecents = true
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

    /// Страница сообщает состояние разговора: по нему завершаем системный вызов.
    private func pageCallState(_ state: String, why: String?) {
        guard let id = current, answered else { return }
        if state == "idle" {
            guard sawActive || why != nil else { return }
            provider.reportCall(with: id, endedAt: nil, reason: why == nil ? .remoteEnded : .failed)
            clear()
        } else {
            sawActive = true
            if state == "live" { provider.reportOutgoingCall(with: id, connectedAt: nil) }
        }
    }

    private func clear() {
        ringTimeout?.cancel()
        ringTimeout = nil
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
        let who = (payload.dictionaryPayload["who"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Дед"
        let id = UUID()
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: who)
        update.localizedCallerName = who
        update.hasVideo = true
        update.supportsHolding = false
        update.supportsGrouping = false
        update.supportsUngrouping = false
        update.supportsDTMF = false
        let busy = current != nil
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
            let timeout = DispatchWorkItem { [weak self] in
                guard let self, self.current == id, !self.answered else { return }
                self.provider.reportCall(with: id, endedAt: nil, reason: .unanswered)
                self.clear()
            }
            self.ringTimeout = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + 50, execute: timeout)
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
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playAndRecord, mode: .videoChat, options: [.allowBluetooth, .defaultToSpeaker])
        AppModel.shared.answered()
        action.fulfill()
    }

    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        AppModel.shared.hangup()
        clear()
        action.fulfill()
    }

    func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        action.fulfill()
    }
}
