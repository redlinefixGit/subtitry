import Foundation
import UIKit
import WebKit

/// Состояние приложения и мост к странице say.html.
final class AppModel: NSObject, ObservableObject {
    static let shared = AppModel()
    static let pageHost = "redlinefixgit.github.io"
    static let defaultPageURL = URL(string: "https://redlinefixgit.github.io/subtitry/say.html")!

    /// Адрес страницы. Отладочная сборка может открыть локальную копию: запуск с аргументом `-pageURL http://localhost:8791/say.html`.
    static var pageURL: URL {
        #if DEBUG
        if let s = UserDefaults.standard.string(forKey: "pageURL"), let u = URL(string: s), u.host == "localhost" { return u }
        #endif
        return defaultPageURL
    }

    static func isOurHost(_ host: String?) -> Bool {
        guard let host else { return false }
        if host == pageHost { return true }
        #if DEBUG
        if host == "localhost" { return true }
        #endif
        return false
    }

    @Published var configured = UserDefaults.standard.bool(forKey: "configured")
    @Published var setupError: String?
    @Published var importing = false
    @Published var pageReady = false

    /// Что сейчас происходит на странице: idle, ringing, connecting, live.
    private(set) var pageState = "idle"
    private(set) var voipToken: String? = UserDefaults.standard.string(forKey: "voipToken")
    private var loaded = false
    private var pending: [String] = []
    private var lastLoad = Date.distantPast
    private var importCode: String?
    private var importTimeout: DispatchWorkItem?
    private var retryWork: DispatchWorkItem?
    var onCallState: ((_ state: String, _ why: String?) -> Void)?

    /// Среда уведомлений Apple определяется подписью сборки: установленная из Xcode — «dev», из TestFlight — «prod».
    static let apnsEnv: String = {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .isoLatin1) else { return "prod" }
        let compact = text.replacingOccurrences(of: "\\s", with: "", options: .regularExpression)
        return compact.contains("<key>aps-environment</key><string>development</string>") ? "dev" : "prod"
    }()

    lazy var webView: WKWebView = {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        cfg.userContentController.add(WeakHandler(self), name: "subs")
        cfg.userContentController.addUserScript(WKUserScript(source: bootScript(), injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let view = WKWebView(frame: .zero, configuration: cfg)
        view.navigationDelegate = self
        view.uiDelegate = self
        view.scrollView.bounces = false
        view.scrollView.contentInsetAdjustmentBehavior = .never
        view.isOpaque = false
        view.backgroundColor = UIColor(red: 1, green: 0.992, blue: 0.969, alpha: 1)
        #if DEBUG
        view.isInspectable = true
        #endif
        return view
    }()

    private func bootScript() -> String {
        let token = voipToken.map { "'\($0)'" } ?? "null"
        return "window.SUBS_APP = {voip: \(token), env: '\(Self.apnsEnv)'};"
    }

    // MARK: Загрузка страницы

    func load() {
        loaded = false
        retryWork?.cancel()
        var url = Self.pageURL
        if let code = importCode, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            // Метка в адресе заставляет загрузить страницу заново, даже если она уже открыта.
            parts.queryItems = [URLQueryItem(name: "i", value: String(Int(Date().timeIntervalSince1970)))]
            parts.fragment = "import=" + code
            url = parts.url ?? url
        }
        lastLoad = Date()
        // Страница на GitHub Pages обновляется вместе с репозиторием: берём свежую версию, а не кеш.
        webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30))
    }

    func ensureLoaded() {
        if webView.url == nil && retryWork == nil { load() }
    }

    /// Раз в полчаса при возвращении в приложение подтягиваем свежую страницу — только когда нет звонка.
    func refreshIfStale() {
        guard configured, !CallManager.shared.inCall, pageState == "idle", !importing else { return }
        if webView.url == nil { ensureLoaded(); return }
        if Date().timeIntervalSince(lastLoad) > 30 * 60 { load() }
    }

    // MARK: Настройка

    func importSettings(_ raw: String) {
        // Подходит и сам код subs1:…, и «ссылка для другого устройства» (…say.html#import=subs1:…).
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = trimmed.range(of: "subs1:[A-Za-z0-9_-]+", options: .regularExpression).map { String(trimmed[$0]) } ?? trimmed
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        guard code.hasPrefix("subs1:"), code.count > 30, code.count < 4000,
              code.dropFirst(6).unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            setupError = "Это не похоже на настройки. На компьютере откройте страницу внука, нажмите кнопку настроек и «Скопировать настройки для iPhone»."
            return
        }
        setupError = nil
        importing = true
        importCode = code
        load()
        importTimeout?.cancel()
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.importing else { return }
            self.importing = false
            self.importCode = nil
            self.setupError = "Страница не ответила. Проверьте интернет и попробуйте ещё раз."
        }
        importTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 25, execute: timeout)
    }

    func reset() {
        configured = false
        UserDefaults.standard.set(false, forKey: "configured")
    }

    // MARK: Мост к странице

    func js(_ code: String) {
        if loaded { webView.evaluateJavaScript(code, completionHandler: nil) } else { pending.append(code) }
    }

    func setVoipToken(_ token: String) {
        guard token.allSatisfy({ $0.isHexDigit }) else { return }
        voipToken = token
        UserDefaults.standard.set(token, forKey: "voipToken")
        js("window.subsNative && subsNative({voip: '\(token)', env: '\(Self.apnsEnv)'})")
    }

    /// Внук ответил на системном экране вызова.
    func answered() {
        ensureLoaded()
        js("window.subsNative && subsNative({answer: true})")
    }

    func hangup() {
        js("window.subsHangup && subsHangup()")
    }

    func mute(_ on: Bool) {
        js("window.subsMute && subsMute(\(on ? "true" : "false"))")
    }

    private func setPageState(_ state: String) {
        pageState = state
        // Во время разговора экран не гаснет.
        UIApplication.shared.isIdleTimerDisabled = state != "idle"
    }
}

/// WKUserContentController держит обработчик сильной ссылкой; прослойка не даёт образоваться циклу.
private final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        target?.userContentController(c, didReceive: m)
    }
}

extension AppModel: WKScriptMessageHandler {
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame,
              Self.isOurHost(message.frameInfo.securityOrigin.host),
              let body = message.body as? [String: Any], let type = body["t"] as? String else { return }
        switch type {
        case "import":
            importTimeout?.cancel()
            importing = false
            importCode = nil
            if (body["ok"] as? Bool) == true {
                configured = true
                UserDefaults.standard.set(true, forKey: "configured")
            } else {
                setupError = "Настройки не подошли. Скопируйте их на компьютере заново."
            }
        case "call":
            let state = body["state"] as? String ?? ""
            setPageState(state)
            onCallState?(state, body["why"] as? String)
        case "release":
            CallManager.shared.release()
        case "incoming":
            // Дед перестал звонить (передумал или внук отклонил на странице): убираем системный звонок.
            if (body["on"] as? Bool) == false { CallManager.shared.incomingGone() }
        case "reset":
            reset()
        default:
            break
        }
    }
}

extension AppModel: WKNavigationDelegate, WKUIDelegate {
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loaded = true
        retryWork = nil
        pageReady = true
        if let token = voipToken {
            webView.evaluateJavaScript("window.subsNative && subsNative({voip: '\(token)', env: '\(Self.apnsEnv)'})", completionHandler: nil)
        }
        let queue = pending
        pending = []
        queue.forEach { webView.evaluateJavaScript($0, completionHandler: nil) }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(error) }

    /// Процесс страницы выгружен системой (бывает в фоне со звонком): загружаем заново,
    /// а если идёт системный звонок — повторяем ответ, когда страница откроется.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        loaded = false
        setPageState("idle")
        if CallManager.shared.answeredCall { pending.append("window.subsNative && subsNative({answer: true})") }
        load()
    }

    private func failed(_ error: Error) {
        let e = error as NSError
        // Отмена — это наша же новая загрузка поверх старой, а не ошибка сети.
        if e.domain == NSURLErrorDomain && e.code == NSURLErrorCancelled { return }
        if e.domain == "WebKitErrorDomain" && e.code == 102 { return }
        guard retryWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.retryWork = nil
            if !self.loaded { self.load() }
        }
        retryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    /// Внутри приложения открывается только наша страница; остальные ссылки уходят в Safari.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { return decisionHandler(.cancel) }
        if url.scheme == "about" || url.scheme == "blob" || Self.isOurHost(url.host) { return decisionHandler(.allow) }
        if action.targetFrame?.isMainFrame ?? true, url.scheme == "https" { UIApplication.shared.open(url) }
        decisionHandler(.cancel)
    }

    /// Камеру и микрофон странице разрешаем без повторного вопроса: системный запрос iOS уже был.
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(Self.isOurHost(origin.host) ? .grant : .deny)
    }
}
