import Foundation
import WebKit

/// 借 WKWebView 去问 115 的播放接口。
///
/// 为什么要有这一条：同一份登录态、同一个接口（`/files/video`），
/// 用 App 自己的 URLSession 去打，115 的网关回一张 403 空包 / 转码档里一个地址都不给；
/// 换成浏览器内核去问同一个接口，它就给 `video_url` 和 `definition_list`。
/// 差的那一层是浏览器指纹（TLS、请求头顺序、页面上下文），App 这边怎么补请求头都补不上，
/// 所以干脆借它自己的内核去问，拿到带签名的地址再交给播放器。
///
/// 只在原生那条链全失败之后才跑：它是兜底，不是主路——
/// 拉起来一次要一两秒，能不用就不用。
final class Cloud115WebFetch: @unchecked Sendable {

    static let shared = Cloud115WebFetch()

    struct PlayInfo {
        var videoURL: String = ""
        var originURL: String = ""
        var definitions: [String: String] = [:]
        /// 115 自己回的那句话（失败时用它说清楚，别再让人猜）
        var error: String = ""
        var raw: String = ""

        var hasAnything: Bool {
            !videoURL.isEmpty || !originURL.isEmpty || !definitions.isEmpty
        }
    }

    private let lock = NSLock()
    private var web: WKWebView?
    private var cookieSignature = ""

    private init() {}

    /// 问一次播放信息。返回 nil 只代表「这条路也没问到」，
    /// 不代表「这部片不能播」，上层该接着走别的兜底。
    func playInfo(pickcode: String, cookie: String, ua: String,
                  timeout: TimeInterval = 15) async -> PlayInfo? {
        let pc = pickcode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pc.isEmpty, !cookie.isEmpty else { return nil }
        let uid = Cloud115Session.userID(from: cookie) ?? ""
        guard await prepare(cookie: cookie, ua: ua) else { return nil }

        var path = "/files/video?pickcode=" + urlEncode(pc)
        if !uid.isEmpty { path += "&user_id=" + urlEncode(uid) }
        guard let body = await call(path: path, timeout: timeout) else { return nil }

        var info = PlayInfo()
        info.raw = String(body.prefix(400))
        guard let rd = body.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: rd) as? [String: Any] else {
            info.error = info.raw
            return info
        }
        if let state = root["state"] as? Bool, state == false {
            info.error = Cloud115.errorText(rd)
            if info.error.isEmpty { info.error = "115 回了 state:false" }
            return info
        }
        info.videoURL = (root["video_url"] as? String) ?? ""
        info.originURL = (root["origin_file_url"] as? String) ?? ""
        if let d = root["definition_list"] as? [String: String] { info.definitions = d }
        // 有的版本把档位放在数组里：[{name, url}]
        if info.definitions.isEmpty,
           let arr = root["definition_list"] as? [[String: Any]] {
            for row in arr {
                let name = (row["name"] as? String) ?? (row["definition"] as? String) ?? ""
                let u = (row["url"] as? String) ?? ""
                if !name.isEmpty, !u.isEmpty { info.definitions[name] = u }
            }
        }
        return info
    }

    /// 问一次官方直链（`/files/download`）。有些片转码档全被拦，直链还照样给。
    func downloadURL(pickcode: String, cookie: String, ua: String,
                     timeout: TimeInterval = 12) async -> String? {
        let pc = pickcode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pc.isEmpty, !cookie.isEmpty else { return nil }
        let uid = Cloud115Session.userID(from: cookie) ?? ""
        guard await prepare(cookie: cookie, ua: ua) else { return nil }

        var path = "/files/download?pickcode=" + urlEncode(pc)
        if !uid.isEmpty { path += "&user_id=" + urlEncode(uid) }
        guard let body = await call(path: path, timeout: timeout),
              let rd = body.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: rd) as? [String: Any] else { return nil }
        if let nested = root["url"] as? [String: Any], let s = nested["url"] as? String { return s }
        if let s = root["file_url"] as? String { return s }
        if let s = root["origin_file_url"] as? String { return s }
        return nil
    }

    // MARK: - 内核

    /// 把内核拉起来、灌上这份登录态。
    /// 登录态换过（cookie 签名不一样）就重灌一次——不重灌的话，
    /// 内核里带的还是上一个身份，问出来的东西对不上。
    private func prepare(cookie: String, ua: String) async -> Bool {
        let sig = cookieSignatureOf(cookie)
        lock.lock()
        let ok = (web != nil) && sig == cookieSignature
        lock.unlock()
        if ok { return true }

        let map = Cloud115Session.sanitize(Cloud115Session.parse(cookie))
        let built: WKWebView? = await MainActor.run {
            let cfg = WKWebViewConfiguration()
            cfg.websiteDataStore = .nonPersistent()
            let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844),
                                 configuration: cfg)
            view.customUserAgent = ua
            // 不显示、不真渲染：它只负责发请求
            view.isHidden = true
            return view
        }
        guard let view = built else { return false }

        await MainActor.run {
            let store = view.configuration.websiteDataStore.httpCookieStore
            for (k, v) in map {
                var props: [HTTPCookiePropertyKey: Any] = [
                    .name: k,
                    .value: v,
                    .domain: ".115.com",
                    .path: "/",
                    .secure: "TRUE",
                ]
                props[.expires] = Date().addingTimeInterval(7 * 24 * 3600)
                if let c = HTTPCookie(properties: props) { store.setCookie(c) }
            }
        }

        lock.lock()
        web = view
        cookieSignature = sig
        lock.unlock()
        return true
    }

    /// 拿一个接口的原始回包。
    ///
    /// 主路：让内核把这个接口地址当页面打开，读它的 `document.body.innerText`。
    /// 同源、不走 CORS、不依赖网页上下文，一次导航就拿到 JSON。
    /// 备路：主路被重定向到登录页 / 回 HTML 时，改成在内核里 fetch 一次。
    private func call(path: String, timeout: TimeInterval) async -> String? {
        guard let api = URL(string: "https://webapi.115.com" + path) else { return nil }
        var req = URLRequest(url: api)
        req.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        req.setValue("https://115.com/", forHTTPHeaderField: "Referer")
        req.timeoutInterval = timeout

        if let text = await navigate(req, timeout: timeout), looksJSON(text) {
            return text
        }

        // 备路：在内核里 fetch（绝对地址，跨子域但都是 115 自己域）
        let js = """
        const url = \(jsString(api.absoluteString));
        try {
            const r = await fetch(url, {
                credentials: 'include',
                headers: { 'Accept': 'application/json, text/plain, */*' }
            });
            const t = await r.text();
            return t.slice(0, 20000);
        } catch (e) {
            return '';
        }
        """
        if let text = await evaluate(js: js, timeout: timeout), looksJSON(text) {
            return text
        }
        return nil
    }

    /// 一次导航：先把地址当页面打开，开起来后读 body 文本。
    private func navigate(_ req: URLRequest, timeout: TimeInterval) async -> String? {
        lock.lock()
        let view = web
        lock.unlock()
        guard let view else { return nil }
        return await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            let box = OnceBox<String?> { cont.resume(returning: $0) }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { box.fire(nil) }
            DispatchQueue.main.async {
                let nav = NavHook { ok in
                    guard ok else { box.fire(nil); return }
                    view.evaluateJavaScript("(document.body && document.body.innerText) || ''") { r, _ in
                        box.fire(r as? String)
                    }
                }
                objc_setAssociatedObject(view, &navKey, nav, .OBJC_ASSOCIATION_RETAIN)
                view.navigationDelegate = nav
                view.load(req)
            }
        }
    }

    private func evaluate(js: String, timeout: TimeInterval) async -> String? {
        lock.lock()
        let view = web
        lock.unlock()
        guard let view else { return nil }
        return await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            let box = OnceBox<String?> { cont.resume(returning: $0) }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { box.fire(nil) }
            DispatchQueue.main.async {
                view.callAsyncJavaScript(js, arguments: [:], in: nil, in: .defaultClient) { result in
                    switch result {
                    case .success(let v): box.fire(v as? String)
                    case .failure: box.fire(nil)
                    }
                }
            }
        }
    }

    private func looksJSON(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.hasPrefix("{") || t.hasPrefix("[")
    }

    private func cookieSignatureOf(_ cookie: String) -> String {
        let map = Cloud115Session.parse(cookie)
        return [map["UID"] ?? "", map["CID"] ?? "", map["SEID"] ?? "", map["KID"] ?? ""]
            .joined(separator: "|")
    }

    private func jsString(_ s: String) -> String {
        let escaped = s
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
        return "\"\(escaped)\""
    }

    private func urlEncode(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }
}

// MARK: - 小工具

private var navKey: UInt8 = 0

private final class NavHook: NSObject, WKNavigationDelegate {
    private let done: (Bool) -> Void
    private var fired = false
    private let lock = NSLock()
    init(_ done: @escaping (Bool) -> Void) { self.done = done }

    private func finish(_ ok: Bool) {
        lock.lock()
        if fired { lock.unlock(); return }
        fired = true
        lock.unlock()
        done(ok)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish(true) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish(false) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) { finish(false) }
    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                 completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(.performDefaultHandling, nil)
    }
}

private final class OnceBox<T> {
    private var fn: ((T) -> Void)?
    private let lock = NSLock()
    init(_ fn: @escaping (T) -> Void) { self.fn = fn }
    func fire(_ v: T) {
        lock.lock(); defer { lock.unlock() }
        guard let f = fn else { return }
        fn = nil
        f(v)
    }
}
