import Foundation
import WebKit

/// 借浏览器内核去问 115 的云下载接口（兜底通道）。
///
/// 为什么要有这条：115 的网页接口前面挂着网关，只认「像浏览器」的请求。
/// 原生 URLSession 那条偶尔会被判成脚本（403 / 回一张 HTML 错误页），
/// 但内核里发出的请求带着真实的 TLS 指纹、UA、来源，跟人在网页上点一下没区别。
///
/// 关键点：页面和接口必须是**同一个域名**（都是 115.com），
/// 这样 fetch 属于同源请求，不会有跨域拦截，也不用拼 CORS 那套。
/// 老版本之所以报 `TypeError: Load failed`，就是因为它在一个空内核里
/// 直接 fetch 别的域名，既没带 Cookie 也没等页面加载完。
final class Cloud115OfflineKernel {

    static let shared = Cloud115OfflineKernel()

    struct Reply {
        var code: Int
        var body: String
    }

    @MainActor private var web: WKWebView?
    @MainActor private var cookieSignature = ""
    @MainActor private var pageReady = false
    @MainActor private var navHook: OfflineNavOnce?

    private init() {}

    /// 发一次请求。form 为 nil 就是 GET。
    @MainActor
    func call(url: URL, form: [String: String]?, cookie: String, ua: String,
              timeout: TimeInterval = 20) async -> Reply? {
        guard let view = await prepare(cookie: cookie, ua: ua) else { return nil }
        guard await ensurePage(view) else { return nil }

        var script = """
        const target = \(Self.jsString(url.absoluteString));
        const opt = { method: \(Self.jsString(form == nil ? "GET" : "POST")), credentials: 'include', cache: 'no-store' };
        """
        if let form = form {
            script += """
            opt.headers = { 'Content-Type': 'application/x-www-form-urlencoded' };
            opt.body = \(Self.jsString(Self.formEncode(form)));
            """
        }
        script += """
        try {
          const r = await fetch(target, opt);
          const t = await r.text();
          return r.status + '\\u0001' + t;
        } catch (e) {
          return '0\\u0001' + String(e);
        }
        """

        guard let out = await run(script, in: view, timeout: timeout) else { return nil }
        let parts = out.components(separatedBy: "\u{1}")
        guard parts.count >= 2 else { return nil }
        let code = Int(parts[0]) ?? 0
        let body = parts.dropFirst().joined(separator: "\u{1}")
        if code == 0 { return nil }   // 连请求都没发出去（内核侧失败）
        return Reply(code: code, body: body)
    }

    /// 登录态换了就把旧内核扔掉，免得拿旧 Cookie 去问
    @MainActor
    func reset() {
        web?.stopLoading()
        web?.navigationDelegate = nil
        web = nil
        cookieSignature = ""
        pageReady = false
    }

    // MARK: - 内核

    @MainActor
    private func prepare(cookie: String, ua: String) async -> WKWebView? {
        let sig = "\(cookie.hashValue)-\(ua)"
        if let w = web, sig == cookieSignature { return w }

        reset()
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        let w = WKWebView(frame: CGRect(x: 0, y: 0, width: 414, height: 896), configuration: cfg)
        w.customUserAgent = ua
        w.isHidden = true

        let store = w.configuration.websiteDataStore.httpCookieStore
        for (k, v) in Cloud115Session.sanitize(Cloud115Session.parse(cookie)) {
            var props: [HTTPCookiePropertyKey: Any] = [
                .name: k, .value: v, .domain: ".115.com", .path: "/", .secure: "TRUE"
            ]
            props[.expires] = Date().addingTimeInterval(7 * 24 * 3600)
            guard let c = HTTPCookie(properties: props) else { continue }
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                store.setCookie(c) { cont.resume() }
            }
        }

        web = w
        cookieSignature = sig
        pageReady = false
        return w
    }

    /// 先把 115 的页面打开一次，让 Cookie 真的进到页面上下文里
    @MainActor
    private func ensurePage(_ view: WKWebView) async -> Bool {
        if pageReady { return true }
        guard let url = URL(string: "https://115.com/web/lixian/?ct=lixian&ac=space") else { return false }
        let ok = await load(view, url: url, timeout: 20)
        pageReady = ok
        return ok
    }

    @MainActor
    private func load(_ view: WKWebView, url: URL, timeout: TimeInterval) async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            let hook = OfflineNavOnce { cont.resume(returning: $0) }
            navHook = hook
            view.navigationDelegate = hook
            view.load(URLRequest(url: url))
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { hook.finish(false) }
        }
    }

    @MainActor
    private func run(_ script: String, in view: WKWebView, timeout: TimeInterval) async -> String? {
        await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            let box = OfflineOnce<String?> { cont.resume(returning: $0) }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { box.fire(nil) }
            view.callAsyncJavaScript(script, arguments: [:], in: nil, in: .defaultClient) { result in
                switch result {
                case .success(let value):
                    box.fire((value as? String) ?? "")
                case .failure:
                    box.fire(nil)
                }
            }
        }
    }

    // MARK: - 小工具

    static func formEncode(_ form: [String: String]) -> String {
        var pairs: [String] = []
        for (k, v) in form {
            pairs.append("\(k)=\(escape(v))")
        }
        return pairs.joined(separator: "&")
    }

    /// 拼参数用。115 的磁力链接里有冒号、问号、&，不转义过去会被截断
    static func escape(_ raw: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return raw.addingPercentEncoding(withAllowedCharacters: allowed) ?? raw
    }

    /// 塞进 JS 的字符串字面量
    static func jsString(_ raw: String) -> String {
        var out = "'"
        for ch in raw.unicodeScalars {
            switch ch {
            case "'": out += "\\'"
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if ch.value < 0x20 || ch.value > 0x7E {
                    out += String(format: "\\u%04x", ch.value)
                } else {
                    out.unicodeScalars.append(ch)
                }
            }
        }
        return out + "'"
    }
}

/// 导航只回一次（超时和历史重定向都会进来，多回一次就崩）
final class OfflineNavOnce: NSObject, WKNavigationDelegate {
    private var done = false
    private let callback: (Bool) -> Void

    init(_ callback: @escaping (Bool) -> Void) {
        self.callback = callback
    }

    func finish(_ ok: Bool) {
        guard !done else { return }
        done = true
        callback(ok)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // 页面加载完后给 Cookie 一点时间落地，别抢在同步前就 fetch
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.finish(true)
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finish(false)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finish(false)
    }
}

/// 一个值只交一次
final class OfflineOnce<T> {
    private var done = false
    private let callback: (T) -> Void

    init(_ callback: @escaping (T) -> Void) {
        self.callback = callback
    }

    func fire(_ value: T) {
        guard !done else { return }
        done = true
        callback(value)
    }
}
