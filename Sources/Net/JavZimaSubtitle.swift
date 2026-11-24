import Foundation
import WebKit

/// 「JAV 中文字幕下载」（javzimu.com）中文字幕源：日本区按番号、欧美区按片名、
/// 115 片库里的资源同样按番号，三处共用这一层。
///
/// 为什么只能在客户端里取：
///   · 机房 IP 一律被挡（Cloudflare 直接 403），服务端替不了用户；
///   · 搜索接口前面有一道图片验证码（`/api/captcha/challenge` 验完才放行搜索），
///     验证码是站上自己发的 SVG，图片里的字符就写在 SVG 的 <text> 里，本地能直接读出来；
///   · 接口只认同源的浏览器请求，所以整条链（验证 → 搜索 → 下载）都在这站的页面里跑，
///     用客户端自己的网页内核发请求，cookie / 证书 / UA 全都是真的。
///
/// 这一层只「取」，不猜：认不准宁可返回空，让后面的通用库继续上。
enum JavZimaSubtitle {

    struct Hit {
        let text: String
        let name: String
        let note: String
        let endTime: Double
        let startTime: Double
        /// 是不是按番号搜到的（日本区 / 115 库 true，欧美区 false）
        let byCode: Bool
    }

    // MARK: - 设置

    static let enabledKey = "nv.jzsub.on"
    static let hostKey = "nv.jzsub.host"

    /// 默认开：日本区、欧美区、115 库都拿它当第一道中文字幕源。
    static var enabled: Bool {
        get {
            let d = UserDefaults.standard
            if d.object(forKey: enabledKey) == nil { return true }
            return d.bool(forKey: enabledKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: enabledKey)
            UserDefaults.standard.synchronize()
        }
    }

    static var host: String {
        get {
            var h = (UserDefaults.standard.string(forKey: hostKey) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if h.isEmpty { h = "https://javzimu.com" }
            if !h.lowercased().hasPrefix("http") { h = "https://" + h }
            while h.hasSuffix("/") { h.removeLast() }
            return h
        }
        set {
            var h = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            while h.hasSuffix("/") { h.removeLast() }
            UserDefaults.standard.set(h, forKey: hostKey)
            UserDefaults.standard.synchronize()
        }
    }

    /// 最近一次的结论，诊断面板直接读
    @MainActor private(set) static var lastNote = ""

    // MARK: - 对外入口

    /// - Parameters:
    ///   - code: 番号（日本区 / 115 库）。欧美片传空串。
    ///   - name: 文件名或片名，欧美区靠它搜。
    ///   - duration: 已知片长（秒），0 = 不知道
    /// - Returns: 已解成 SRT 的候选，每一条都还要过一遍打分
    @MainActor
    static func candidates(code rawCode: String, name: String, duration: Double,
                           budget: Double = 24,
                           stage: ((String) -> Void)? = nil) async -> [Hit] {
        guard enabled else {
            lastNote = "字幕站：没开"
            return []
        }
        let base = host
        guard base.lowercased().hasPrefix("http") else {
            lastNote = "字幕站：地址没填对"
            return []
        }
        let code = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)
        var queries: [String] = []
        if !code.isEmpty { queries.append(code) }
        for q in SubtitleAuto.westernQueries(name) where !queries.contains(q) {
            queries.append(q)
        }
        guard !queries.isEmpty else {
            lastNote = "字幕站：认不出番号 / 片名"
            return []
        }
        stage?(code.isEmpty ? "正在查中文字幕站（按片名）…" : "正在查中文字幕站（番号 \(code)）…")

        let crawler = JavZimaCrawler(base: base)
        let hits = await crawler.run(queries: Array(queries.prefix(2)),
                                     code: code, name: name, duration: duration,
                                     budget: budget)
        if hits.isEmpty {
            lastNote = crawler.note.isEmpty ? "字幕站：没搜到这部的中文字幕" : crawler.note
        } else {
            lastNote = "字幕站：拿到 \(hits.count) 条中文" + (crawler.note.isEmpty ? "" : "（\(crawler.note)）")
        }
        return hits
    }
}

/// 在站点页面里发请求的取字层。整趟有硬预算，超时就是没找到，绝不把播放拖死。
/// WebKit 天然只跑主线程，所以整类标 MainActor。
@MainActor
final class JavZimaCrawler {

    /// 搜索接口返回的一条
    private struct Item {
        let cid: String
        let ext: String
        let name: String
        /// 字幕时长（毫秒，0 = 站上没报）
        let durationMs: Double
        let languages: [String]
        let ts: Int64
        let sig: String
    }

    private let base: String
    private var web: WKWebView?
    private var deadline = Date()
    /// 这一趟是否已经过掉验证码
    private var verified = false
    /// 给诊断面板的一句人话：卡在哪一步
    private(set) var note = ""

    nonisolated init(base: String) {
        self.base = base
    }

    private static let ua = "Mozilla/5.0 (iPad; CPU OS 16_5 like Mac OS X) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.5 Mobile/15E148 Safari/604.1"

    func run(queries: [String], code: String, name: String,
             duration: Double, budget: Double = 24) async -> [JavZimaSubtitle.Hit] {
        deadline = Date().addingTimeInterval(max(8, budget))
        defer { close() }
        guard let root = URL(string: base) else { return [] }

        // 页面先落地：后面所有请求都从这个源里发，cookie / 人机校验才算数
        guard await load(root, timeout: stepTimeout(14)) else {
            note = "站点打不开"
            return []
        }

        // 1) 过图片验证码（一个验证码管 5 次搜索）
        _ = await ensureVerified()

        // 2) 逐个查询词搜
        var items: [Item] = []
        var seenCID = Set<String>()
        for q in queries {
            if Date() >= deadline { break }
            var list = await search(q)
            if note.contains("限流") { break }
            if list.isEmpty, await ensureVerified() {
                // 验证码过期 / 次数用完：重验一次再搜
                list = await search(q)
            }
            for it in list where !seenCID.contains(it.cid) {
                seenCID.insert(it.cid)
                items.append(it)
            }
            if items.count >= 80 { break }
        }
        guard !items.isEmpty else {
            if note.isEmpty { note = "站里搜不到这部" }
            return []
        }

        // 3) 只留对得上这部片的条目：番号硬命中，或者片长对得上
        let ranked = rank(items, code: code, duration: duration, name: name)
        guard !ranked.isEmpty else {
            note = "搜到了条目，但没一条对得上这部"
            return []
        }

        // 4) 逐条下字幕、解成 SRT
        var hits: [JavZimaSubtitle.Hit] = []
        var usedTexts = Set<String>()
        for it in ranked.prefix(4) {
            guard Date() < deadline else { break }
            guard let data = await download(it), let text = SubtitleParsing.subtitleText(from: data) else { continue }
            guard SubtitleParsing.cueCount(text) >= 40 else { continue }
            let key = String(text.prefix(4000))
            if usedTexts.contains(key) { continue }
            usedTexts.insert(key)
            let r = SubtitleParsing.range(text)
            let lang = it.languages.isEmpty ? "中文" : it.languages.joined(separator: "/")
            hits.append(JavZimaSubtitle.Hit(text: text,
                                            name: "\(it.name)（\(lang)）",
                                            note: "字幕站 · JAV 中文字幕",
                                            endTime: r.end, startTime: r.start,
                                            byCode: !code.isEmpty))
            if hits.count >= 4 { break }
        }
        if hits.isEmpty, note.isEmpty {
            note = "条目里没挂出能下的字幕文件"
        }
        return hits
    }

    // MARK: - 预算

    private func stepTimeout(_ want: Double) -> Double {
        min(want, max(4, deadline.timeIntervalSinceNow))
    }

    // MARK: - 验证码

    /// 站上那道图片验证码：接口给的是一张 SVG，字符就在 <text> 元素里，
    /// 本地拼起来就是答案。验完一次能搜 5 次。
    @discardableResult
    private func ensureVerified() async -> Bool {
        if verified { return true }
        let js = """
        const c = await fetch('/api/captcha/challenge', {credentials:'include', headers:{'Accept':'application/json'}});
        const cj = await c.json().catch(()=>({}));
        if (!cj || !cj.image) { return JSON.stringify({ok:false, err:(cj && cj.error) || ('HTTP ' + c.status)}); }
        const b64 = String(cj.image).split(',').pop();
        const bin = atob(b64);
        const bytes = new Uint8Array(bin.length);
        for (let i = 0; i < bin.length; i++) { bytes[i] = bin.charCodeAt(i); }
        const svg = new TextDecoder('utf-8').decode(bytes);
        const tags = svg.match(/<text[^>]*>[^<]*<\\/text>/g) || [];
        let answer = '';
        for (let i = 0; i < tags.length; i++) { answer += tags[i].replace(/<[^>]*>/g, ''); }
        answer = answer.replace(/\\s+/g, '');
        if (!answer) { return JSON.stringify({ok:false, err:'验证码读不出来'}); }
        const v = await fetch('/api/captcha/verify', {method:'POST', credentials:'include',
            headers:{'Content-Type':'application/json'},
            body: JSON.stringify({captchaId: cj.captchaId, answer: answer})});
        const vj = await v.json().catch(()=>({}));
        return JSON.stringify({ok: !!(vj && vj.success), remaining: (vj && vj.remaining) || 0,
                               err: (vj && vj.error) || ''});
        """
        guard let json = await jsAsync(js, timeout: stepTimeout(16)),
              let obj = jsonObject(json) else {
            note = "验证码这一步没过去"
            return false
        }
        let ok = (obj["ok"] as? Bool) ?? (obj["ok"] as? NSNumber)?.boolValue ?? false
        if ok {
            verified = true
            return true
        }
        let err = (obj["err"] as? String) ?? ""
        note = err.isEmpty ? "验证码这一步没过去" : "验证码不过（\(err)）"
        return false
    }

    // MARK: - 搜索

    private func search(_ q: String) async -> [Item] {
        let js = """
        const r = await fetch('/api/search?name=' + encodeURIComponent(q),
                              {credentials:'include', headers:{'Accept':'application/json'}});
        const t = await r.text();
        return JSON.stringify({s: r.status, t: t.slice(0, 400000)});
        """
        guard let json = await jsAsync(js, arguments: ["q": q], timeout: stepTimeout(16)),
              let obj = jsonObject(json), let body = obj["t"] as? String else { return [] }
        let status = (obj["s"] as? Int) ?? Int((obj["s"] as? NSNumber)?.intValue ?? 0)
        if status == 429 {
            // 站上按时间窗限流：查得太勤了，歇一会儿再来
            note = "字幕站限流，过一会儿再试"
            return []
        }
        guard let data = body.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            if status == 403 { verified = false }
            return []
        }
        if status == 403 || (root["captcha_required"] as? Bool == true) {
            verified = false
            return []
        }
        guard let list = root["data"] as? [[String: Any]] else { return [] }
        var out: [Item] = []
        for d in list {
            let cid = (d["cid"] as? String) ?? ""
            guard !cid.isEmpty else { continue }
            let ext = ((d["ext"] as? String) ?? "").lowercased()
            guard ext == "srt" || ext == "ass" || ext == "ssa" else { continue }
            let name = (d["name"] as? String) ?? ""
            let dur = (d["duration"] as? NSNumber)?.doubleValue ?? 0
            let langs = (d["languages"] as? [String]) ?? []
            let ts = Int64((d["_ts"] as? NSNumber)?.doubleValue ?? 0)
            let sig = (d["_sig"] as? String) ?? ""
            out.append(Item(cid: cid, ext: ext, name: name, durationMs: dur,
                            languages: langs, ts: ts, sig: sig))
        }
        return out
    }

    // MARK: - 排序

    private func norm(_ s: String) -> String {
        var out = ""
        for u in s.uppercased().unicodeScalars {
            if (u.value >= 48 && u.value <= 57) || (u.value >= 65 && u.value <= 90) {
                out.unicodeScalars.append(u)
            }
        }
        return out
    }

    private func words(_ s: String) -> Set<String> {
        let base = (s as NSString).deletingPathExtension.lowercased()
        return Set(base.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init).filter { $0.count >= 3 })
    }

    /// 番号是硬条件；没有番号（欧美区）就看片长和片名实词。
    /// 站上的搜索是模糊的，同一个番号能搜出几十条不相干的条目，必须逐条筛。
    private func rank(_ items: [Item], code: String, duration: Double,
                      name: String) -> [Item] {
        let bare = norm(code)
        let want = words(name)
        var scored: [(item: Item, s: Int)] = []
        for it in items {
            var s = 0
            var codeHit = false
            if !bare.isEmpty, norm(it.name).contains(bare) {
                codeHit = true
                s += 90
            }
            var durHit = false
            let subDur = it.durationMs / 1000.0
            if duration > 8, subDur > 8 {
                // 字幕一般覆盖全片，差得多的就不是这部
                let tol = max(12, duration * 0.03)
                if abs(subDur - duration) <= tol {
                    durHit = true
                    s += 70
                } else if abs(subDur - duration) > max(120, duration * 0.15) {
                    s -= 40
                }
            }
            let common = words(it.name).intersection(want).count
            s += min(common, 4) * 8
            let langText = it.languages.joined(separator: "/")
            if langText.contains("简体") { s += 6 }

            if !bare.isEmpty {
                // 番号任务：既没有番号、片长也对不上 → 是别的片，直接扔
                guard codeHit || durHit else { continue }
            } else {
                // 欧美任务：片长对得上，或者片名实词重合够多
                guard durHit || common >= 2 else { continue }
            }
            scored.append((it, s))
        }
        return scored.sorted { $0.s > $1.s }.map { $0.item }
    }

    // MARK: - 取文件

    private func download(_ it: Item) async -> Data? {
        var url = base + "/api/download?cid=\(it.cid)&ext=\(it.ext)"
        url += "&name=" + (it.name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")
        if it.ts > 0 { url += "&_ts=\(it.ts)" }
        if !it.sig.isEmpty { url += "&_sig=\(it.sig)" }
        if let d = await fetchInPage(url) { return d }
        if let u = URL(string: url) { return await downloadDirect(u) }
        return nil
    }

    private func fetchInPage(_ abs: String) async -> Data? {
        let js = """
        const r = await fetch(url, {credentials:'include'});
        if (!r.ok) { return JSON.stringify({e: String(r.status)}); }
        const b = await r.arrayBuffer();
        if (b.byteLength > 6000000) { return JSON.stringify({e:'big'}); }
        const bytes = new Uint8Array(b);
        let s = '';
        for (let i = 0; i < bytes.length; i += 0x8000) {
            s += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
        }
        return JSON.stringify({b64: btoa(s)});
        """
        guard let json = await jsAsync(js, arguments: ["url": abs], timeout: stepTimeout(22)),
              let obj = jsonObject(json), let b64 = obj["b64"] as? String else { return nil }
        return Data(base64Encoded: b64, options: .ignoreUnknownCharacters)
    }

    /// 页面里 fetch 被挡时兜底：带着这站的 cookie 直接下
    private func downloadDirect(_ url: URL) async -> Data? {
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.setValue(JavZimaCrawler.ua, forHTTPHeaderField: "User-Agent")
        req.setValue(base + "/", forHTTPHeaderField: "Referer")
        for c in await cookies() {
            if let h = c.value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
                req.addValue("\(c.name)=\(h)", forHTTPHeaderField: "Cookie")
            }
        }
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              data.count > 100, data.count < 6_000_000 else { return nil }
        return data
    }

    private func cookies() async -> [HTTPCookie] {
        guard let store = web?.configuration.websiteDataStore else { return [] }
        return await withCheckedContinuation { (cont: CheckedContinuation<[HTTPCookie], Never>) in
            store.httpCookieStore.getAllCookies { list in cont.resume(returning: list) }
        }
    }

    // MARK: - WebKit

    private func ensureWeb() -> WKWebView {
        if let web { return web }
        let cfg = WKWebViewConfiguration()
        // 用默认的持久化数据仓：站上攒下的 cookie / 人机校验状态这里也带一份
        cfg.websiteDataStore = .default()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        if #available(iOS 14.0, *) {
            cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        }
        let w = WKWebView(frame: CGRect(x: 0, y: 0, width: 414, height: 900), configuration: cfg)
        w.customUserAgent = JavZimaCrawler.ua
        w.isHidden = true
        web = w
        return w
    }

    private func load(_ url: URL, timeout: Double) async -> Bool {
        let w = ensureWeb()
        if w.isLoading { w.stopLoading() }
        w.load(URLRequest(url: url, timeoutInterval: timeout))
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            try? await Task.sleep(nanoseconds: 350_000_000)
            if Task.isCancelled { return false }
            guard let s = await jsString(Self.pageStateJS, timeout: 5) else { continue }
            let f = s.components(separatedBy: "\u{1}")
            guard f.count >= 3, f[0].lowercased() == "complete" else { continue }
            // about:blank（容器刚建出来就是它）不算：它本来就是 complete，
            // 以前只看 readyState，于是空白页被当成「加载完成」，读出来全是空的。
            let href = f[1]
            let title = f[2]
            guard href.lowercased().hasPrefix("http") else { continue }
            // 同站、或者这一页已经有标题：都说明真渲染到东西了
            let sameHost = SiteChallenge.base(URL(string: href)?.host ?? "")
                == SiteChallenge.base(url.host ?? "")
            guard sameHost || !title.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            // 人机校验/跳转中转页：等它自己过
            if title.contains("Just a moment") || title.contains("请稍候") || title.contains("Attention Required") {
                continue
            }
            return true
        }
        return false
    }

    /// 这一页此刻：加载到哪一步、实际停在哪个地址、标题是什么（U+0001 分隔）
    private static let pageStateJS = """
    (function(){
      var h='';try{h=String(location.href||'')}catch(e){}
      var t='';try{t=String(document.title||'')}catch(e){}
      return String(document.readyState||'') + '\\u0001' + h + '\\u0001' + t;
    })()
    """

    private func jsString(_ js: String, timeout: Double = 20) async -> String? {
        let w = ensureWeb()
        return await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            var done = false
            let lock = NSLock()
            func finish(_ v: String?) {
                lock.lock()
                if done { lock.unlock(); return }
                done = true
                lock.unlock()
                cont.resume(returning: v)
            }
            w.evaluateJavaScript(js) { value, _ in finish(value as? String) }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { finish(nil) }
        }
    }

    /// 页面里跑一段 async 代码（能 await fetch），返回值必须是字符串
    private func jsAsync(_ body: String, arguments: [String: Any] = [:],
                         timeout: Double = 20) async -> String? {
        let w = ensureWeb()
        return await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            var done = false
            let lock = NSLock()
            func finish(_ v: String?) {
                lock.lock()
                if done { lock.unlock(); return }
                done = true
                lock.unlock()
                cont.resume(returning: v)
            }
            w.callAsyncJavaScript(body, arguments: arguments, in: nil, in: .page) { result in
                switch result {
                case .success(let v): finish(v as? String)
                case .failure: finish(nil)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { finish(nil) }
        }
    }

    private func jsonObject(_ s: String) -> [String: Any]? {
        guard let data = s.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private func close() {
        web?.stopLoading()
        web?.configuration.userContentController.removeAllUserScripts()
        web = nil
    }
}
