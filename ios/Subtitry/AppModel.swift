import Foundation
import WebKit

/// Состояние приложения и мост к странице say.html.
final class AppModel: NSObject, ObservableObject {
    static let shared = AppModel()
    static let pageHost = "redlinefixgit.github.io"
    static let pageURL = URL(string: "https://redlinefixgit.github.io/subtitry/say.html")!

    @Published var configured = UserDefaults.standard.bool(forKey: "configured")
    @Published var setupError: String?
    @Published var importing = false

    private(set) var voipToken: String? = UserDefaults.standard.string(forKey: "voipToken")
    private var loaded = false
    private var pending: [String] = []
    private var lastLoad = Date.distantPast
    private var importTimeout: DispatchWorkItem?
    var onCallState: ((_ state: String, _ why: String?) -> Void)?

    #if DEBUG
    static let apnsEnv = "dev"
    #else
    static let apnsEnv = "prod"
    #endif

    lazy var webView: WKWebView = {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        cfg.userContentController.add(self, name: "subs")
        cfg.userContentController.addUserScript(WKUserScript(source: bootScript(), injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let view = WKWebView(frame: .zero, configuration: cfg)
        view.navigationDelegate = self
        view.uiDelegate = self
        view.scrollView.bounces = false
        view.scrollView.contentInsetAdjustmentBehavior = .never
        view.isOpaque = false
        view.backgroundColor = .systemBackground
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

    func load(importCode: String? = nil) {
        loaded = false
        var url = Self.pageURL
        if let code = importCode, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            parts.fragment = "import=" + code
            url = parts.url ?? url
        }
        lastLoad = Date()
        // Страница на GitHub Pages обновляется вместе с репозиторием: берём свежую версию, а не кеш.
        webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30))
    }

    func ensureLoaded() {
        if webView.url == nil { load() }
    }

    /// Раз в полчаса при возвращении в приложение подтягиваем свежую страницу (не во время звонка).
    func refreshIfStale() {
        guard configured, !CallManager.shared.inCall else { return }
        if webView.url == nil || Date().timeIntervalSince(lastLoad) > 30 * 60 { load() }
    }

    // MARK: Настройка

    func importSettings(_ raw: String) {
        let code = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        guard code.hasPrefix("subs1:"), code.count > 30, code.count < 4000,
              code.dropFirst(6).unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            setupError = "Это не похоже на настройки. На компьютере откройте страницу для внука и нажмите «Настройки для приложения на iPhone»."
            return
        }
        setupError = nil
        importing = true
        load(importCode: code)
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.importing else { return }
            self.importing = false
            self.setupError = "Страница не ответила. Проверьте интернет и попробуйте ещё раз."
        }
        importTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: timeout)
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
}

extension AppModel: WKScriptMessageHandler {
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame,
              message.frameInfo.securityOrigin.host == Self.pageHost,
              let body = message.body as? [String: Any], let type = body["t"] as? String else { return }
        switch type {
        case "import":
            importTimeout?.cancel()
            importing = false
            if (body["ok"] as? Bool) == true {
                configured = true
                UserDefaults.standard.set(true, forKey: "configured")
            } else {
                setupError = "Настройки не подошли. Скопируйте их на компьютере заново."
            }
        case "call":
            onCallState?(body["state"] as? String ?? "", body["why"] as? String)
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
        if let token = voipToken {
            webView.evaluateJavaScript("window.subsNative && subsNative({voip: '\(token)', env: '\(Self.apnsEnv)'})", completionHandler: nil)
        }
        let queue = pending
        pending = []
        queue.forEach { webView.evaluateJavaScript($0, completionHandler: nil) }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { retryLater() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { retryLater() }

    private func retryLater() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, !self.loaded else { return }
            self.load()
        }
    }

    /// Внутри приложения открывается только наша страница; остальные ссылки уходят в Safari.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { return decisionHandler(.cancel) }
        if url.scheme == "about" || url.scheme == "blob" || url.host == Self.pageHost { return decisionHandler(.allow) }
        if action.targetFrame?.isMainFrame ?? true, url.scheme == "https" { UIApplication.shared.open(url) }
        decisionHandler(.cancel)
    }

    /// Камеру и микрофон странице разрешаем без повторного вопроса: системный запрос iOS уже был.
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(origin.host == Self.pageHost ? .grant : .deny)
    }
}
