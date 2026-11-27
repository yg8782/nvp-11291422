import Foundation
import WebKit

/// MissAV 无码破解「实时更新」。
///
/// 站上那格片单是人手推上去的，不可能跟着源站每分钟刷新；这个 feeder 让 App 自己
/// 去 missav 的无码破解列表看最新几页，把站上还没有的番号补进本地片单，
/// 于是「MissAV 无码破解」那一格不用等站更新也能出当天的新片。
///
/// 两条抓取通道：
///   1. 直连（URLSession）—— 快，正常时就走这条；
///   2. 真浏览器内核（WKWebView）—— missav 整站挂在 Cloudflare 后面，
///      直连经常只拿回「Just a moment…」挑战页；这一条走真内核过挑战，
///      再按 DOM 里的列表链接把条目抠出来。片源页那条抓流用的也是这个思路。
///
/// 「实时」的落点：
///   · 超过 3 分钟没看过 → 下次进这一区 / App 回前台，自动再拉一次；
///   · App 开着并停在这一区时，每 3 分钟自己轮询一次；
///   · 下拉随便一拉 = 立刻强制拉，不看时间窗；
///   · 跟上次比新冒出来的番号单独标出来，卡片上挂 NEW。
enum MissAVFeed {

    /// missav 换过几次域名，按顺序试。值在 SiteConfig 里，设置页能改。
    static var hosts: [String] { SiteConfig.values("missav.hosts") }

    /// 直连成功时抓最新几页。
    /// 这一区的片单是按发行日期倒序铺的，所以要保证「比站上镜像新的那几天」都抓得到；
    /// 6 页够盖住一次站上同步之间的空档，再多翻对「新片」没意义，还白占 missav 的配额。
    static let pages = 6

    /// 多久算过期。要「有新资源就实时跟着变」，这个窗口就不能太长。
    static let ttl: TimeInterval = 3 * 60

    /// 停在 MissAV 区时的轮询间隔
    static let pollInterval: TimeInterval = 3 * 60

    private static let stampKey = "nv.msv.feed.at"
    private static let cacheKey = "nv.msv.feed.cache"
    private static let seenKey = "nv.msv.feed.seen"

    static var ua: String {
        "Mozilla/5.0 (iPad; CPU OS 16_5 like Mac OS X) AppleWebKit/605.1.15 "
        + "(KHTML, like Gecko) Version/16.5 Mobile/15E148 Safari/604.1"
    }

    /// 一次检查的结果
    struct Update {
        let items: [VideoItem]
        /// 这一轮新冒出来的番号。第一次拉（手上没有旧名单）时为空：
        /// 否则一装好就整屏 90 个 NEW，等于没有 NEW。
        let newCodes: [String]
        let at: Date
        /// 这次有没有真去站点拉（false = 还在时间窗内，拿的是上次那份）
        let fetched: Bool
        /// 给界面看的结论，人话
        let note: String
    }

    /// 最近一次拿到的条目（内存里留一份，主屏刷新直接并进去）
    private(set) static var lastBatch: [VideoItem] = []

    // MARK: - 对外

    /// 老的调用点要的只是这一批条目
    static func latest(force: Bool = false) async -> [VideoItem] {
        await check(force: force).items
    }

    /// - Parameter force: 用户主动点刷新 / 下拉刷新时传 true，忽略时间窗
    static func check(force: Bool = false) async -> Update {
        let defaults = UserDefaults.standard
        let last = defaults.double(forKey: stampKey)
        let lastAt = Date(timeIntervalSince1970: last)

        if !force, last > 0, Date().timeIntervalSince1970 - last < ttl {
            let cached = cachedItems()
            if !cached.isEmpty {
                lastBatch = cached
                return Update(items: cached, newCodes: [], at: lastAt, fetched: false,
                              note: "刚刚检查过")
            }
        }

        // 站点有节奏管控：正在退避 / 当天配额用完了就别硬撞，直接给上次那份
        do {
            try await MissAVGuard.shared.permit(.feed)
        } catch {
            let cached = cachedItems()
            lastBatch = cached
            return Update(items: cached, newCodes: [], at: lastAt, fetched: false,
                          note: "missav 这会儿在退避，先用上次那份")
        }

        var out: [VideoItem] = []
        var seen = Set<String>()
        var gotAny = false

        for page in 1...pages {
            var batch: [VideoItem] = []
            if let html = await fetchPage(page) {
                gotAny = true
                batch = parse(html)
                await MissAVGuard.shared.noteOK()
            } else if page == 1 {
                // 直连被挑战页挡住：换真浏览器内核过。
                // 抓前三页就够——这一区靠日期排序，前三页盖住这两天的新片；
                // 再往后翻对"新片"没意义，还白占 missav 的配额。
                for p in 1...min(3, pages) {
                    let items = await webItems(page: p)
                    if !items.isEmpty {
                        gotAny = true
                        batch.append(contentsOf: items)
                    }
                }
                if batch.isEmpty {
                    await MissAVGuard.shared.noteBlocked()
                } else {
                    await MissAVGuard.shared.noteOK()
                }
            }
            for it in batch where !seen.contains(it.code) {
                seen.insert(it.code)
                out.append(it)
            }
            // 后几页拿不到就别再往下折腾，第一页已经够判断有没有新片
            if batch.isEmpty { break }
        }

        guard gotAny, !out.isEmpty else {
            let cached = cachedItems()
            lastBatch = cached
            return Update(items: cached, newCodes: [], at: lastAt, fetched: true,
                          note: "这次没拉到，先用上次那份")
        }

        // 新片 = 这次有、上次没有的番号
        var seenList = defaults.stringArray(forKey: seenKey) ?? []
        var fresh: [String] = []
        if seenList.isEmpty {
            // 第一次：全部记成旧的。装完 App 不该整屏 NEW
            seenList = out.map { $0.code }
        } else {
            let old = Set(seenList)
            fresh = out.map { $0.code }.filter { !old.contains($0) }
            for c in out.map({ $0.code }) where !seenList.contains(c) { seenList.append(c) }
            if seenList.count > 600 { seenList = Array(seenList.suffix(600)) }
        }
        defaults.set(seenList, forKey: seenKey)

        lastBatch = out
        saveCache(out)
        defaults.set(Date().timeIntervalSince1970, forKey: stampKey)

        let note: String
        if fresh.isEmpty {
            note = "已是最新 · 没有新片"
        } else {
            note = "更新了 \(fresh.count) 部新片"
        }
        return Update(items: out, newCodes: fresh, at: Date(), fetched: true, note: note)
    }

    // MARK: - 本地缓存

    private static func saveCache(_ items: [VideoItem]) {
        let rows: [[String: String]] = items.compactMap { it in
            guard let slug = it.pageURL.split(separator: "/").last else { return nil }
            var s = String(slug)
            if let r = s.range(of: "-uncensored-leak") { s = String(s[..<r.lowerBound]) }
            guard !s.isEmpty else { return nil }
            return ["slug": s, "title": it.title, "date": it.date]
        }
        guard !rows.isEmpty, let data = try? JSONSerialization.data(withJSONObject: rows) else { return }
        UserDefaults.standard.set(data, forKey: cacheKey)
    }

    private static func cachedItems() -> [VideoItem] {
        guard let data = UserDefaults.standard.data(forKey: cacheKey),
              let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: String]] else {
            return lastBatch
        }
        return rows.compactMap {
            makeItem(slug: $0["slug"] ?? "", title: $0["title"] ?? "", date: $0["date"] ?? "")
        }
    }

    // MARK: - 直连抓取

    private static func fetchPage(_ page: Int) async -> String? {
        for host in hosts {
            guard let url = URL(string: "\(host)/cn/uncensored-leak?page=\(page)") else { continue }
            var req = URLRequest(url: url)
            req.timeoutInterval = 15
            req.setValue(ua, forHTTPHeaderField: "User-Agent")
            req.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
            req.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else { continue }
            let text = String(data: data, encoding: .utf8) ?? ""
            // 挑战页也返 200，靠特征话术和真条目认
            if text.contains("Just a moment") || text.contains("captcha") { continue }
            if text.contains("-uncensored-leak") { return text }
        }
        return nil
    }

    private static func parse(_ html: String) -> [VideoItem] {
        let pattern = #"<a[^>]+href="([^"]*?-uncensored-leak)"[^>]*>\s*([^<]{1,240})</a>"#
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        let ns = html as NSString
        var out: [VideoItem] = []
        var seen = Set<String>()
        for m in re.matches(in: html, options: [], range: NSRange(location: 0, length: ns.length)) {
            guard m.numberOfRanges >= 3 else { continue }
            let href = ns.substring(with: m.range(at: 1))
            let title = ns.substring(with: m.range(at: 2))
            // 列表卡片里每条都印着发行日期（2026-11-18 这种）；整区按日期倒序就靠它
            let date = releaseDate(in: ns, near: m.range)
            guard let item = makeItem(slug: href, title: title, date: date) else { continue }
            guard !seen.contains(item.code) else { continue }
            seen.insert(item.code)
            out.append(item)
        }
        return out
    }

    /// 在这条链接前后找它所属卡片的发行日期。
    ///
    /// 不写死标签名：missav 隔一阵就换版式，认「20xx-xx-xx」这种日期本身最稳。
    /// 先紧着链接后面找（卡片里日期一般跟在标题下面），再往前找，
    /// 最后才放宽到整段范围——宁可这一段没日期，也不要把隔壁卡片的日期安到它头上。
    private static func releaseDate(in ns: NSString, near range: NSRange) -> String {
        let datePattern = #"(20\d{2})[-/.年](\d{1,2})[-/.月](\d{1,2})"#
        guard let re = try? NSRegularExpression(pattern: datePattern) else { return "" }

        func pick(_ from: Int, _ to: Int) -> String? {
            let lo = max(0, from)
            let hi = min(ns.length, to)
            guard hi > lo else { return nil }
            let window = NSRange(location: lo, length: hi - lo)
            guard let m = re.firstMatch(in: ns as String, options: [], range: window),
                  m.numberOfRanges >= 4 else { return nil }
            var mo = ns.substring(with: m.range(at: 2))
            var day = ns.substring(with: m.range(at: 3))
            if mo.count == 1 { mo = "0" + mo }
            if day.count == 1 { day = "0" + day }
            return "\(ns.substring(with: m.range(at: 1)))-\(mo)-\(day)"
        }

        let tail = NSMaxRange(range)
        if let d = pick(tail, tail + 420) { return d }
        if let d = pick(range.location - 420, range.location) { return d }
        return pick(range.location - 900, tail + 900) ?? ""
    }

    // MARK: - 真浏览器内核抓取（过 Cloudflare）

    @MainActor
    private static func webItems(page: Int) async -> [VideoItem] {
        let scraper = MissAVListWebScraper()
        let rows = await scraper.fetch(page: page)
        return rows.compactMap { makeItem(slug: $0.slug, title: $0.title, date: $0.date) }
    }

    // MARK: - 条目构造

    static func makeItem(slug rawSlug: String, title rawTitle: String, date rawDate: String = "") -> VideoItem? {
        var slug = rawSlug.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let r = slug.range(of: "-uncensored-leak") { slug = String(slug[..<r.lowerBound]) }
        // href 可能是完整地址、也可能带 /cn/ 或 dm12/ 前缀，取最后一段当 slug
        if let slash = slug.lastIndex(of: "/") { slug = String(slug[slug.index(after: slash)...]) }
        slug = slug.trimmingCharacters(in: CharacterSet(charactersIn: "/?#"))
        guard slug.count > 3 else { return nil }

        let code = slug.uppercased()
        var title = rawTitle
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // 标题开头通常自带番号，去掉之后更像站上的写法
        if title.uppercased().hasPrefix(code) {
            title = String(title.dropFirst(code.count)).trimmingCharacters(in: .whitespaces)
        }
        if title.isEmpty { title = code }

        let json: [String: Any] = [
            "id": "msv-" + code,
            "title": title,
            "code": code,
            // 用 cover-n（800×538 的官方原图），不用 cover-t（330×222 的缩略图）：
            // 这两个都是「封面+封底」拼一张，卡片要取右半正面（395×538），
            // 330 那张裁完只剩 163 宽，铺到卡片上就是糊的 —— 用户说的「大小不一致」。
            "cover": "https://fourhoi.com/\(slug)/cover-n.jpg",
            "date": rawDate.trimmingCharacters(in: .whitespacesAndNewlines),
            "tags": ["MissAV", "MissAV破解", "无码破解"],
            "res": "",
            "play": "",
            "page": "/cn/\(slug)-uncensored-leak",
            "source": "missav",
            "label": "MissAV 破解",
            "dur": 0
        ]
        return VideoItem(json: json)
    }
}

/// 用真浏览器内核打开 missav 的无码破解列表，等 DOM 长出条目后把链接抠出来。
///
/// 为什么非得走这一步：missav 全站挂在 Cloudflare 后面，直连拿回来的是
/// 「Just a moment…」挑战页（实测 403 / 5KB 挑战页），静态解析一条都拿不到。
/// 真内核会把挑战跑完，页面上就是正常的列表。
@MainActor
private final class MissAVListWebScraper {

    struct Row {
        let slug: String
        let title: String
        /// 这张卡片上印的发行日期（2026-11-18 这种）。抓不到就是空串。
        let date: String
    }

    private var web: WKWebView?

    func fetch(page: Int, timeout: Double = 26) async -> [Row] {
        for host in MissAVFeed.hosts {
            guard let url = URL(string: "\(host)/cn/uncensored-leak?page=\(page)") else { continue }
            if let rows = await load(url: url, timeout: timeout), !rows.isEmpty { return rows }
        }
        return []
    }

    private func load(url: URL, timeout: Double) async -> [Row]? {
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

        let countJS = "document.querySelectorAll('a[href*=\"-uncensored-leak\"]').length"
        // 同一个 href 在页面里会出现好几次（封面链接、时长、「无码影片」标签…），
        // 只留文字最长的那条 = 真正的标题；时长 / 短标签一律丢掉。
        let listJS = """
        (function(){
          var best = {};
          function cardDate(a){
            var n = a;
            for (var i = 0; i < 4 && n; i++) {
              n = n.parentElement;
              if (!n) break;
              var m = (n.textContent || '').match(/20\\d{2}[-\\/.]\\d{1,2}[-\\/.]\\d{1,2}/);
              if (m) return m[0];
            }
            return '';
          }
          document.querySelectorAll('a[href*="-uncensored-leak"]').forEach(function(a){
            var h = a.getAttribute('href') || '';
            if (h.indexOf('-uncensored-leak') < 0) return;
            var t = (a.textContent || '').replace(/\\s+/g, ' ').trim();
            if (!t) return;
            if (/^\\d{1,2}:\\d{2}(:\\d{2})?$/.test(t)) return;
            if (t.length < 6) return;
            if (t === '无码影片' || t === '中文字幕' || t === '高清' || t === '播放') return;
            if (!best[h] || best[h].t.length < t.length) best[h] = { t: t, d: cardDate(a) };
          });
          var out = [];
          for (var k in best) out.push([k, best[k].t, best[k].d]);
          return JSON.stringify(out.slice(0, 150));
        })()
        """

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            let n = await evalInt(web, countJS)
            if n > 0 {
                guard let json = await evalString(web, listJS),
                      let data = json.data(using: .utf8),
                      let arr = try? JSONSerialization.jsonObject(with: data) as? [[String]] else {
                    return nil
                }
                var rows: [Row] = []
                for pair in arr where pair.count >= 2 {
                    var slug = pair[0].lowercased()
                    if let r = slug.range(of: "-uncensored-leak") { slug = String(slug[..<r.lowerBound]) }
                    if let slash = slug.lastIndex(of: "/") { slug = String(slug[slug.index(after: slash)...]) }
                    guard slug.count > 3 else { continue }
                    var date = pair.count >= 3 ? pair[2] : ""
                    date = date.replacingOccurrences(of: "/", with: "-")
                        .replacingOccurrences(of: ".", with: "-")
                    rows.append(Row(slug: slug, title: pair[1], date: date))
                }
                return rows
            }
        }
        return nil
    }

    private func evalString(_ web: WKWebView, _ js: String) async -> String? {
        await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            web.evaluateJavaScript(js) { value, _ in
                if let s = value as? String { cont.resume(returning: s) }
                else { cont.resume(returning: nil) }
            }
        }
    }

    private func evalInt(_ web: WKWebView, _ js: String) async -> Int {
        await withCheckedContinuation { (cont: CheckedContinuation<Int, Never>) in
            web.evaluateJavaScript(js) { value, _ in
                if let n = value as? NSNumber { cont.resume(returning: n.intValue) }
                else if let n = value as? Int { cont.resume(returning: n) }
                else { cont.resume(returning: 0) }
            }
        }
    }
}
