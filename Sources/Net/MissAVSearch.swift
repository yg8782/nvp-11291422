import Foundation
import WebKit

/// MissAV 站内现搜：拿番号（或关键词）去 missav 站上搜，把结果变成标准条目。
///
/// 为什么非要现搜：App 里「MissAV 无码破解」那一格装的是两样东西——
/// 站上那份片单，加上 feeder 抓回来的最新三页。也就是说只在本地筛的话，
/// 永远只能翻到最近这一批；三天前、上个月、去年的片子按番号打进去一条都出不来，
/// 看着就像「这个区只有新片」。
///
/// 这一路的顺序：
///   1. 先猜那个「无码破解」详情页（`/cn/<番号>-uncensored-leak`）在不在——
///      命中就是最准的一条，不用等搜索结果渲染；
///   2. 直连站内搜索页 `/cn/search/<关键词>`，从 HTML 里抠条目；
///   3. 直连被 Cloudflare 挑战页挡住时，换真浏览器内核过挑战再抠。
/// 同一组关键词十分钟内只问一次，来回打字不会反复撞站。
@MainActor
final class MissAVSearch {
    static let shared = MissAVSearch()
    private init() {}

    private struct Cached {
        let items: [VideoItem]
        let at: Date
    }

    private var cache: [String: Cached] = [:]
    /// 同一个关键词正在搜：别让打字时的多次触发叠着跑
    private var running: [String: Task<[VideoItem], Never>] = [:]

    private static let ttl: TimeInterval = 10 * 60
    /// 太短的词不搜：一字两字既搜不准，又白撞站
    private static let minLength = 3

    /// 现搜。返回的条目 `source == "missav"`、带片源页路径，点开照旧走 missav 取流链。
    func search(_ raw: String) async -> [VideoItem] {
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q.count >= Self.minLength else { return [] }
        let key = Self.cacheKey(q)
        guard !key.isEmpty else { return [] }

        if let c = cache[key], Date().timeIntervalSince(c.at) < Self.ttl { return c.items }
        if let t = running[key] { return await t.value }

        let task = Task<[VideoItem], Never> { [weak self] in
            guard let self else { return [] }
            let list = await self.performSearch(q)
            // 空结果也记一小会儿，别因为一次被挡就每个字都重来
            self.cache[key] = Cached(items: list, at: Date())
            return list
        }
        running[key] = task
        let list = await task.value
        if running[key] != nil { running[key] = nil }
        return list
    }

    /// 手上有没有现成的结果（界面判断要不要显示「正在站内搜」）
    func cached(_ raw: String) -> [VideoItem]? {
        let key = Self.cacheKey(raw)
        guard let c = cache[key], Date().timeIntervalSince(c.at) < Self.ttl else { return nil }
        return c.items
    }

    private static func cacheKey(_ raw: String) -> String {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard t.count >= minLength else { return "" }
        // 番号统一成比对键（SSIS-001 / SSIS001 / ssis-1 都是同一个）
        if let c = JavCode.queryCode(t) { return "c:" + c }
        return "q:" + t.replacingOccurrences(of: " ", with: "-")
    }

    // MARK: - 搜索本体

    private func performSearch(_ raw: String) async -> [VideoItem] {
        var out: [VideoItem] = []
        var seen = Set<String>()

        func absorb(_ items: [VideoItem]) {
            for it in items {
                let k = JavCode.matchKey(it.code)
                guard !k.isEmpty, !seen.contains(k) else { continue }
                seen.insert(k)
                out.append(it)
            }
        }

        // ① 番号先直接试「无码破解」详情页：命中就是最准的那一条，
        //    而且不用等搜索页渲染（站上搜索结果经常把破解页排在后面）
        if let code = JavCode.queryCode(raw) {
            let slugCode = code.lowercased()          // 比对键是 SSIS-1，页面上是 ssis-001
            for host in MissAVFeed.hosts {
                for candidate in Self.slugVariants(slugCode) {
                    guard let u = URL(string: "\(host)/cn/\(candidate)-uncensored-leak") else { continue }
                    if let html = await Self.fetchDirectHTML(u), Self.looksLikeItemPage(html) {
                        if let it = MissAVFeed.makeItem(slug: candidate,
                                                        title: Self.itemTitle(html, fallback: candidate)) {
                            absorb([it])
                        }
                        break
                    }
                }
                if !out.isEmpty { break }
            }
        }

        // ② 站内搜索页：直连能拿就拿，拿不到走真内核过 Cloudflare
        let encoded = raw.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? raw
        let path = "/cn/search/" + encoded
        if let html = await Self.fetchDirect(path: path) {
            absorb(Self.parse(html))
        }
        if out.isEmpty {
            absorb(await MissAVSearchScraper().search(path: path))
        }

        // ③ 还是空：按番号在「无码破解」列表里翻两页兜底（老片也常常还在列表里）
        if out.isEmpty, let code = JavCode.queryCode(raw) {
            absorb(await MissAVSearchScraper().scanList(code: code, pages: 3))
        }

        return out
    }

    /// 同一个番号在站上有几种写法：SSIS-1 → ssis-1 / ssis-001 / ssis-01
    private static func slugVariants(_ key: String) -> [String] {
        let lowered = key.lowercased()
        let parts = lowered.split(separator: "-").map(String.init)
        guard parts.count == 2, let num = Int(parts[1]) else { return [lowered] }
        var out = [lowered]
        for width in [2, 3, 4] {
            let s = String(format: "%0\(width)d", num)
            let v = "\(parts[0])-\(s)"
            if !out.contains(v) { out.append(v) }
        }
        return out
    }

    // MARK: - 直连

    private static func fetchDirect(path: String) async -> String? {
        for host in MissAVFeed.hosts {
            guard let u = URL(string: host + path) else { continue }
            if let html = await fetchDirectHTML(u) {
                if html.contains("-uncensored-leak") { return html }
            }
        }
        return nil
    }

    private static func fetchDirectHTML(_ url: URL) async -> String? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 12
        req.setValue(MissAVFeed.ua, forHTTPHeaderField: "User-Agent")
        req.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        req.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else { return nil }
        let text = String(data: data, encoding: .utf8) ?? ""
        guard !text.isEmpty else { return nil }
        for bad in ["Just a moment", "Attention Required", "captcha", "Page not found"] {
            if text.contains(bad) { return nil }
        }
        return text
    }

    /// 这条页面是不是真的详情页（而不是站上的空壳 / 404 页）
    private static func looksLikeItemPage(_ html: String) -> Bool {
        html.contains("-uncensored-leak") && html.count > 3_000
    }

    /// 详情页里把标题抠出来：先用 og:title，退一步用 <title>
    private static func itemTitle(_ html: String, fallback: String) -> String {
        for pattern in [#"property="og:title"\s+content="([^"]+)""#,
                        #"<title[^>]*>([^<]{1,200})</title>"#] {
            if let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let ns = html as NSString
                if let m = re.firstMatch(in: html, options: [], range: NSRange(location: 0, length: ns.length)),
                   m.numberOfRanges >= 2 {
                    var t = ns.substring(with: m.range(at: 1))
                        .replacingOccurrences(of: "&amp;", with: "&")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    // 站上标题后面常挂一句站名 / 广告
                    for tail in [" | MissAV", " - MissAV", "｜MissAV", " MissAV"] {
                        if let r = t.range(of: tail, options: .caseInsensitive) { t = String(t[..<r.lowerBound]) }
                    }
                    if t.count >= 3 { return t }
                }
            }
        }
        return fallback
    }

    // MARK: - HTML 解析

    /// 从搜索页 / 列表页里抠出所有「无码破解」条目。
    /// 一个 href 在页面里会出现好几次（封面、时长、标签），只留文字最长的那条当标题。
    private static func parse(_ html: String) -> [VideoItem] {
        let pattern = #"<a[^>]+href="([^"]*?-uncensored-leak[^"]*)"[^>]*>\s*([^<]{1,240})</a>"#
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        let ns = html as NSString
        var best: [String: String] = [:]
        for m in re.matches(in: html, options: [], range: NSRange(location: 0, length: ns.length)) {
            guard m.numberOfRanges >= 3 else { continue }
            let href = ns.substring(with: m.range(at: 1))
            let title = ns.substring(with: m.range(at: 2))
                .replacingOccurrences(of: "&amp;", with: "&")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !href.isEmpty, title.count >= 3 else { continue }
            // 时长、纯标签这些不是标题
            if title.range(of: #"^\d{1,2}:\d{2}(:\d{2})?$"#, options: .regularExpression) != nil { continue }
            if ["无码影片", "中文字幕", "高清", "播放", "无码破解"].contains(title) { continue }
            if (best[href]?.count ?? 0) < title.count { best[href] = title }
        }
        var out: [VideoItem] = []
        for (href, title) in best {
            if let it = MissAVFeed.makeItem(slug: href, title: title) { out.append(it) }
        }
        return out
    }
}

/// 真浏览器内核版的站内搜索：missav 整站挂在 Cloudflare 后面，
/// 直连经常只拿回挑战页。这里让内核把挑战跑完，再从 DOM 里抠链接。
@MainActor
private final class MissAVSearchScraper {

    private var web: WKWebView?

    /// 搜索页 / 任意列表页
    func search(path: String, timeout: Double = 24) async -> [VideoItem] {
        for host in MissAVFeed.hosts {
            guard let u = URL(string: host + path) else { continue }
            if let rows = await load(url: u, timeout: timeout, needHrefFilter: nil), !rows.isEmpty {
                return rows
            }
        }
        return []
    }

    /// 在「无码破解」列表里按番号找：老片常常还在列表深处，不在第一页
    func scanList(code: String, pages: Int, timeout: Double = 20) async -> [VideoItem] {
        for page in 1...max(1, pages) {
            for host in MissAVFeed.hosts {
                guard let u = URL(string: "\(host)/cn/uncensored-leak?page=\(page)") else { continue }
                if let rows = await load(url: u, timeout: timeout, needHrefFilter: code), !rows.isEmpty {
                    return rows
                }
            }
        }
        return []
    }

    private func load(url: URL, timeout: Double, needHrefFilter: String?) async -> [VideoItem]? {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        if #available(iOS 14.0, *) {
            cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        }
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 1024, height: 1366), configuration: cfg)
        web.customUserAgent = MissAVFingerprint.ua
        self.web = web
        web.load(URLRequest(url: url))

        defer {
            web.stopLoading()
            web.loadHTMLString("", baseURL: nil)
            self.web = nil
        }

        let filter = needHrefFilter ?? ""
        let listJS = """
        (function(){
          var want = \(jsString(filter));
          function mkey(s){
            s = (s || '').toLowerCase().replace(/[^a-z0-9]/g, '');
            var m = s.match(/^([a-z]+)(\\d+)$/);
            return m ? (m[1] + parseInt(m[2], 10)) : s;
          }
          var wantKey = want ? mkey(want) : '';
          var best = {};
          document.querySelectorAll('a[href*="-uncensored-leak"]').forEach(function(a){
            var h = a.getAttribute('href') || '';
            if (h.indexOf('-uncensored-leak') < 0) return;
            if (wantKey) {
              var slug = h.split('-uncensored-leak')[0].split('/').pop();
              if (mkey(slug) !== wantKey) return;
            }
            var t = (a.textContent || '').replace(/\\s+/g, ' ').trim();
            if (!t || t.length < 6) return;
            if (/^\\d{1,2}:\\d{2}(:\\d{2})?$/.test(t)) return;
            if (t === '无码影片' || t === '中文字幕' || t === '高清' || t === '播放') return;
            if (!best[h] || best[h].length < t.length) best[h] = t;
          });
          var out = [];
          for (var k in best) out.push([k, best[k]]);
          return JSON.stringify(out.slice(0, 200));
        })()
        """

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            if let json = await evalString(web, listJS),
               let data = json.data(using: .utf8),
               let arr = try? JSONSerialization.jsonObject(with: data) as? [[String]],
               !arr.isEmpty {
                var out: [VideoItem] = []
                var seen = Set<String>()
                for pair in arr where pair.count >= 2 {
                    guard let it = MissAVFeed.makeItem(slug: pair[0], title: pair[1]) else { continue }
                    let k = JavCode.matchKey(it.code)
                    guard !k.isEmpty, !seen.contains(k) else { continue }
                    seen.insert(k)
                    out.append(it)
                }
                if !out.isEmpty { return out }
            }
        }
        return nil
    }

    private func jsString(_ s: String) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: [s]),
           let json = String(data: data, encoding: .utf8),
           json.count >= 2 {
            return String(json.dropFirst().dropLast())
        }
        return "\"\""
    }

    private func evalString(_ web: WKWebView, _ js: String) async -> String? {
        await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            web.evaluateJavaScript(js) { value, _ in
                if let s = value as? String { cont.resume(returning: s) }
                else { cont.resume(returning: nil) }
            }
        }
    }
}
