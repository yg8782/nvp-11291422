import Foundation
import WebKit

enum MissAVError: LocalizedError {
    case noPage
    case blocked
    case noStream

    var errorDescription: String? {
        switch self {
        case .noPage:   return "这部没带 missav 的片源页，播不了"
        case .blocked:  return "missav 那边这会儿要过一下验证，等一会儿再点"
        case .noStream: return "missav 没给出可播的地址"
        }
    }
}

/// MissAV 片源。
///
/// 无码破解这一块，missav 那边的 1080P 比 javdb 多得多，所以单独接一条源：
/// 片单里每条都带着现成的播放清单地址，点开直接播；
/// 那条地址要是失效了，就用真浏览器内核打开片源页，
/// 把它自己正在用的那条清单地址抓出来换上，接着播。
final class MissAVSource {
    static let shared = MissAVSource()

    /// missav 换过好几次域名，按顺序试。值在 SiteConfig 里，设置页能改。
    static var hosts: [String] { SiteConfig.values("missav.hosts") }

    static var referer: String { SiteConfig.base("missav.hosts") + "/" }

    /// 请求头里的 Origin（跟当前主域走，不再写死 missav.ws）
    static var origin: String { SiteConfig.base("missav.hosts") }

    /// 浏览器身份跟着指纹走：每次启动一套，别老用一个固定 UA
    static var webUA: String { MissAVFingerprint.ua }

    /// 给播放内核的 UA：**不能带逗号**，mpv 用逗号切请求头
    static var mpvUA: String { MissAVFingerprint.mpvUA }

    func isMissAV(_ item: VideoItem) -> Bool { item.source == "missav" }

    func setCDNCookie(_ value: String) { cdnCookie = value }

    /// 抓片源页时顺手记下 CDN 给的 cookie。
    /// 分片 CDN 有时要这份 cookie 才肯给单片，带上更稳。
    private(set) var cdnCookie: String = ""

    /// 分片 CDN 认来源页，不带 Referer 就是 403；
    /// 登录之后的会话也一并带上——站点认得不认得，带上总比不带强。
    var mpvHeaders: String {
        var parts = ["User-Agent: \(Self.mpvUA)",
                     "Referer: \(Self.referer)",
                     "Origin: \(Self.origin)"]
        var cookies: [String] = []
        let live = MissAVAccountPool.shared.liveCookie
        if !live.isEmpty { cookies.append(live) }
        if !cdnCookie.isEmpty { cookies.append(cdnCookie) }
        if !cookies.isEmpty {
            // mpv 用逗号切请求头，cookie 里的逗号得换掉
            let merged = cookies.joined(separator: "; ").replacingOccurrences(of: ",", with: ";")
            parts.append("Cookie: " + merged)
        }
        return parts.joined(separator: ",")
    }

    /// 片单里带的清单地址（已经是绝对地址）
    func directURL(_ item: VideoItem) -> URL? {
        let p = item.playPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard p.lowercased().hasPrefix("http") else { return nil }
        return URL(string: p)
    }

    /// 手上存了片源页路径时也不认死域名：几个域名挨个验一遍，用第一个真能打开的
    /// （都不通就退回第一个，网页里还能自己过验证 / 跳转）
    func livePage(for item: VideoItem) async -> URL? {
        let candidates = pageCandidates(item)
        guard !candidates.isEmpty else { return nil }
        for s in candidates {
            guard let u = URL(string: s) else { continue }
            if await pageAlive(u) { return u }
        }
        return URL(string: candidates[0])
    }

    /// 播不出来时要把这一部交给 missav 网站：先按「破解页」的域名规则猜一条并验一下，
    /// 猜不中就用站内搜索页兜着（搜到再点也行，别给个死链）
    func resolvePage(forCode code: String) async -> URL? {
        let c = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard c.range(of: "^[a-z0-9]+(-[a-z0-9]+)*$", options: .regularExpression) != nil else { return nil }
        let slug = c + "-uncensored-leak"
        for host in Self.hosts {
            if let u = URL(string: "\(host)/cn/\(slug)"), await pageAlive(u) { return u }
        }
        for host in Self.hosts {
            if let u = URL(string: "\(host)/cn/search/\(c)") { return u }
        }
        return nil
    }

    /// 这条页面真的打得开吗（404 / 被人机校验拦了就别拿它当兜底）
    private func pageAlive(_ u: URL) async -> Bool {
        var req = URLRequest(url: u)
        req.timeoutInterval = 12
        req.setValue(Self.webUA, forHTTPHeaderField: "User-Agent")
        req.setValue(Self.referer, forHTTPHeaderField: "Referer")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else { return false }
        let text = String(data: data.prefix(150_000), encoding: .utf8) ?? ""
        guard !text.isEmpty else { return false }
        // 站上的 404 / 验证页都有特征话术，认出来就当没这条
        for bad in ["Page not found", "404 Not Found", "Just a moment", "captcha"] {
            if text.contains(bad) { return false }
        }
        return true
    }

    /// 片源页地址：片单里存的是站内路径，这里补上域名
    func pageCandidates(_ item: VideoItem) -> [String] {
        let p = item.pageURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.isEmpty else { return [] }
        if p.lowercased().hasPrefix("http") { return [p] }
        let path = p.hasPrefix("/") ? p : "/" + p
        return Self.hosts.map { $0 + path }
    }

    /// 直链播不动时，去片源页重新抓一条
    /// 刚抓到的清单：同一个番号二十分钟内再点开直接用。
    /// 抓一条要在真浏览器里把片源页跑一遍（十几秒），来回点开同一部没必要重跑。
    private var freshMemo: [String: (url: String, at: Date)] = [:]

    @MainActor
    func freshStream(for item: VideoItem) async -> (URL?, String?) {
        let memoKey = FreeSource.norm(item.code)
        if !memoKey.isEmpty,
           let m = freshMemo[memoKey],
           Date().timeIntervalSince(m.at) < 20 * 60,
           let u = URL(string: m.url) {
            return (u, nil)
        }
        // 手上没有会话、又开着自动登录：先悄悄登一个再抓，登录态下抓到的地址更稳
        if MissAVAccountPool.shared.liveCookie.isEmpty, MissAVAccountPool.shared.autoLoginEnabled {
            _ = await MissAVAuth.shared.ensureLoggedIn()
        }
        let pages = pageCandidates(item)
        guard !pages.isEmpty else { return (nil, MissAVError.noPage.errorDescription) }
        // 先直连试一遍：片源页 HTML 里常常直接写着那条清单地址（多数情况都有）。
        // 命中就省掉真内核那十几秒，点开能快一大截。
        // 前两个域名并着问，谁先给出清单用谁（串着等，三个域名最坏要三十秒）。
        let directPages = Array(pages.prefix(2))
        let direct = await withTaskGroup(of: String?.self) { group -> String? in
            for p in directPages {
                group.addTask { await MissAVSource.directCapture(p) }
            }
            for await r in group {
                if let r { group.cancelAll(); return r }
            }
            return nil
        }
        if let direct {
            if !memoKey.isEmpty { freshMemo[memoKey] = (direct, Date()) }
            return (URL(string: direct), nil)
        }
        let probe = MissAVProbe()
        for (i, page) in pages.enumerated() {
            // 第一条域名多等一会儿，后面的缩短，别让用户干等
            let wait: Double = i == 0 ? 14 : 8
            if let u = await probe.capture(page: page, timeout: wait) {
                if !memoKey.isEmpty { freshMemo[memoKey] = (u, Date()) }
                return (URL(string: u), nil)
            }
        }
        if MissAVGuard.isCoolingDown {
            let m = (MissAVGuard.cooldownRemaining + 59) / 60
            return (nil, "missav 这边在退避（防封保护），还有 \(m) 分钟。等一会儿再点，先用片单里的直链试试。")
        }
        return (nil, MissAVError.noStream.errorDescription)
    }
}

/// 用真浏览器内核打开片源页，把播放器自己正在用的那条清单地址抓出来。
/// 这样拿到的地址跟你在 Safari 里点开看的是同一条，不用猜、也不用自己算签名。
@MainActor
final class MissAVProbe {
    private var web: WKWebView?

    /// 只是存个字段，不碰 WebKit：从后台任务里直接造实例是安全的。
    nonisolated init() {}

    func capture(page: String, timeout: Double = 20) async -> String? {
        guard let url = URL(string: page) else { return nil }
        // 抓流也排队、也计入每日配额：这活儿一个号一小时抓几十次最容易被盯上
        do {
            try await MissAVGuard.shared.permit(.probe)
        } catch {
            return nil
        }

        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        if #available(iOS 14.0, *) {
            cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        }
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 720), configuration: cfg)
        web.customUserAgent = MissAVFingerprint.ua
        self.web = web
        web.load(URLRequest(url: url))

        defer {
            web.stopLoading()
            web.loadHTMLString("", baseURL: nil)
            self.web = nil
        }

        let js = """
        (function(){
          var out = [];
          try {
            performance.getEntriesByType('resource').forEach(function(e){
              if (e && e.name && e.name.indexOf('m3u8') >= 0) out.push(e.name);
            });
          } catch (e) {}
          try {
            var v = document.querySelector('video');
            if (v) { if (v.currentSrc) out.push(v.currentSrc); if (v.src) out.push(v.src); }
            document.querySelectorAll('source').forEach(function(s){ if (s.src) out.push(s.src); });
          } catch (e) {}
          // 页面里自己带地址的情况：播放器还没发请求（或者请求在握手就被掐了）
          // 也能把这条现成的清单地址翻出来，总比拿片单里那条过期的强
          try {
            var html = document.documentElement ? (document.documentElement.innerHTML || '') : '';
            var re = /https?:[^"'\\s<>]+?\\.m3u8[^"'\\s<>]*/g;
            var m;
            while ((m = re.exec(html)) !== null) { out.push(m[0]); }
          } catch (e) {}
          return JSON.stringify(out);
        })();
        """

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 700_000_000)
            let raw = await evaluate(js, in: web)
            if let best = Self.pick(raw) {
                await rememberCookies(from: web)
                await MissAVGuard.shared.noteOK()
                return best
            }
        }

        // 没抓到：看一眼是不是撞上人机校验，是的话记一笔，后面自动退避
        let title = await evaluate("document.title || ''", in: web) ?? ""
        if title.contains("Just a moment") || title.contains("Attention Required")
            || title.contains("人机验证") || title.contains("验证") {
            await MissAVGuard.shared.noteBlocked()
        }
        return nil
    }

    /// 把 CDN 那几个域的 cookie 记下来，播的时候一并带上
    private func rememberCookies(from web: WKWebView) async {
        let store = web.configuration.websiteDataStore.httpCookieStore
        let list: [HTTPCookie] = await withCheckedContinuation { cont in
            store.getAllCookies { cont.resume(returning: $0) }
        }
        let parts = list
            .filter { $0.domain.contains("surrit") }
            .map { "\($0.name)=\($0.value)" }
        if !parts.isEmpty {
            MissAVSource.shared.setCDNCookie(parts.joined(separator: "; "))
        }
    }

    private func evaluate(_ js: String, in web: WKWebView) async -> String? {
        await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            web.evaluateJavaScript(js) { value, _ in
                cont.resume(returning: value as? String)
            }
        }
    }

    /// 从抓到的地址里挑：1080 优先，其次 720，再其次任意一条
    static func pick(_ raw: String?) -> String? {
        guard let raw = raw, let data = raw.data(using: .utf8),
              let list = (try? JSONSerialization.jsonObject(with: data)) as? [String] else { return nil }

        var urls: [String] = []
        for u in list {
            let t = u.trimmingCharacters(in: .whitespacesAndNewlines)
            guard t.lowercased().contains(".m3u8"), !t.lowercased().hasPrefix("blob:") else { continue }
            if !urls.contains(t) { urls.append(t) }
        }
        guard !urls.isEmpty else { return nil }

        func rank(_ u: String) -> Int {
            let l = u.lowercased()
            if l.contains("/2160p/") || l.contains("/4k/") { return 5 }
            if l.contains("/1080p/") { return 4 }
            if l.contains("/720p/") { return 3 }
            if l.contains("/480p/") || l.contains("/360p/") { return 1 }
            if l.contains("playlist.m3u8") || l.contains("master") { return 2 }
            return 0
        }
        return urls.max { rank($0) < rank($1) }
    }
}

/// 这台设备连不上的 CDN 域名，记 20 分钟。
/// 一部片探一次要十几秒；一批片子都挂在同一个已经被线路掐掉的域名上时，
/// 每部都白等一遍太难受——记住它，后面直接跳到换域名 / 换源那一级。
final class BlockedCDNMemo {
    static let shared = BlockedCDNMemo()

    private var deadline: [String: Date] = [:]
    private let lock = NSLock()

    /// 同一家 CDN 的母域名也一起记上：母域名都断了，前面的前缀换不换都一样
    func mark(_ host: String?) {
        guard let host, !host.isEmpty else { return }
        let h = host.lowercased()
        lock.lock(); defer { lock.unlock() }
        let until = Date().addingTimeInterval(20 * 60)
        deadline[h] = until
        let parts = h.split(separator: ".")
        if parts.count >= 3 {
            deadline[parts.dropFirst().joined(separator: ".")] = until
        }
    }

    func isBlocked(_ host: String?) -> Bool {
        guard let host, !host.isEmpty else { return false }
        let h = host.lowercased()
        lock.lock(); defer { lock.unlock() }
        if let d = deadline[h] {
            if d > Date() { return true }
            deadline.removeValue(forKey: h)
        }
        return false
    }

    func isBlocked(_ url: URL?) -> Bool {
        isBlocked(url?.host)
    }

    /// 这条地址的域名（或同母域名的别的前缀）是不是已经被判死过
    func isFamilyBlocked(_ url: URL?) -> Bool {
        guard let host = url?.host else { return false }
        if isBlocked(host) { return true }
        let parts = host.lowercased().split(separator: ".")
        if parts.count >= 3, isBlocked(parts.dropFirst().joined(separator: ".")) { return true }
        return false
    }

    func clear() {
        lock.lock(); deadline.removeAll(); lock.unlock()
    }
}

extension MissAVSource {
    /// 直连抓片源页，把页面里现成写着的那条 m3u8 抠出来（不跑浏览器内核）。
    /// 1080 优先，其次 720，再次任意一条。拿不到就返回 nil，让调用方去走真内核。
    static func directCapture(_ page: String) async -> String? {
        guard let u = URL(string: page) else { return nil }
        var req = URLRequest(url: u)
        req.timeoutInterval = 8
        req.setValue(webUA, forHTTPHeaderField: "User-Agent")
        req.setValue(referer, forHTTPHeaderField: "Referer")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else { return nil }
        let html = String(data: data.prefix(600_000), encoding: .utf8) ?? ""
        guard !html.isEmpty else { return nil }
        for bad in ["Just a moment", "Attention Required", "captcha"] {
            if html.contains(bad) { return nil }
        }
        let pattern = #"https?:[^"'\s<>]+?\.m3u8[^"'\s<>]*"#
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = html as NSString
        var urls: [String] = []
        for m in re.matches(in: html, options: [], range: NSRange(location: 0, length: ns.length)) {
            let s = ns.substring(with: m.range).replacingOccurrences(of: "\\/", with: "/")
            if !urls.contains(s) { urls.append(s) }
        }
        guard !urls.isEmpty else { return nil }
        func rank(_ s: String) -> Int {
            let l = s.lowercased()
            if l.contains("/2160p/") || l.contains("/4k/") { return 5 }
            if l.contains("/1080p/") { return 4 }
            if l.contains("/720p/") { return 3 }
            if l.contains("/480p/") || l.contains("/360p/") { return 1 }
            if l.contains("playlist.m3u8") || l.contains("master") { return 2 }
            return 0
        }
        return urls.max { rank($0) < rank($1) }
    }

    /// 片源页上**所有**能播的清单地址（不是一个最优）。
    ///
    /// MissAV 专区的要求是「只走 missav 网站的线路，这条不能播就换它网站上另一条」。
    /// 一条播不动往往是那一个清晰度 / 那一个 CDN 的问题，同一页面上还有别的能播，
    /// 但以前 `directCapture` 只挑一条回来 —— 挑中的那条挂了，就只能退到网页播放器。
    /// 这里把整页的清单都收回来，按清晰度排好，让播放器一条条往下试。
    static func directCaptureAll(_ page: String) async -> [String] {
        guard let u = URL(string: page) else { return [] }
        var req = URLRequest(url: u)
        req.timeoutInterval = 10
        req.setValue(webUA, forHTTPHeaderField: "User-Agent")
        req.setValue(referer, forHTTPHeaderField: "Referer")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else { return [] }
        let html = String(data: data.prefix(600_000), encoding: .utf8) ?? ""
        guard !html.isEmpty else { return [] }
        for bad in ["Just a moment", "Attention Required", "captcha"] {
            if html.contains(bad) { return [] }
        }
        let pattern = #"https?:[^"'\s<>]+?\.m3u8[^"'\s<>]*"#
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = html as NSString
        var urls: [String] = []
        for m in re.matches(in: html, options: [], range: NSRange(location: 0, length: ns.length)) {
            let s = ns.substring(with: m.range).replacingOccurrences(of: "\\/", with: "/")
            if !urls.contains(s) { urls.append(s) }
        }
        func rank(_ s: String) -> Int {
            let l = s.lowercased()
            if l.contains("/2160p/") || l.contains("/4k/") { return 5 }
            if l.contains("/1080p/") { return 4 }
            if l.contains("/720p/") { return 3 }
            if l.contains("playlist.m3u8") || l.contains("master") { return 2 }
            if l.contains("/480p/") || l.contains("/360p/") { return 1 }
            return 0
        }
        return urls.sorted { rank($0) > rank($1) }
    }

    /// 同一条清单换个 CDN 域名再试。    /// missav 的片源 CDN 是「母域名 + 各种前缀」轮着给的，母域名被线路掐住、
    /// 别的前缀未必；签名是同一份，域名换对了照样能取。真能不能用由探针说了算，
    /// 这里只负责把候选列出来，不猜。
    static func alternateHosts(for url: URL) -> [URL] {
        guard let host = url.host?.lowercased(), !host.isEmpty else { return [] }
        let parts = host.split(separator: ".").map(String.init)
        var names: [String] = []
        let prefixes = ["b", "c", "d", "e", "n"]
        if parts.count >= 3 {
            let mother = parts.dropFirst().joined(separator: ".")
            for p in prefixes where p != parts[0] { names.append("\(p).\(mother)") }
            names.append(mother)
        } else if parts.count == 2 {
            for p in prefixes { names.append("\(p).\(host)") }
        }
        var out: [URL] = []
        var seen: Set<String> = [host]
        for n in names where !seen.contains(n) {
            seen.insert(n)
            guard var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { continue }
            c.host = n
            if let u = c.url { out.append(u) }
        }
        return out
    }
}
