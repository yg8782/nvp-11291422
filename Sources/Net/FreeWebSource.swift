import Foundation
import WebKit

/// 第四级兜底：全网免账号成人站按番号现抓一条能播的流。
///
/// 115 里没有、missav 上也没有这部时，拿番号去一批不用注册的片子站现场搜：
///   1. 普通 HTTP 拉搜索结果 → 挑出跟番号对得上的详情页 → 从页里挖 m3u8 / mp4
///      （javmix / javtiful 那两家把播放地址藏在混淆里，交给 EmbedResolver 解）
///   2. 上面挖不出来（这几家不少上了人机校验，纯 HTTP 只会拿到校验页），
///      再用真浏览器内核打开，把它自己请求的那条流和那几枚 cookie 一起截下来
///
/// 画质只认 1080 与 4K：抓到的清单先读一遍，看里面到底有几个档。
/// 只有 720 档的一律不返回——宁可告诉你「没有」，也不拿一条糊的顶上。
struct FreeWebHit: Codable, Hashable {
    var code: String
    var site: String
    var page: String        // 详情页（换流时回来重抓）
    var play: String        // m3u8 / mp4
    var res: String         // 4K / 1080P
    var referer: String     // 播放时要带的来源页
    var cookie: String      // 抓流时那家站给的 cookie（人机校验过掉之后才有）
    var at: Double
    var expireAt: Double
}

/// 这家免账号站怎么按番号搜
struct FreeWebSite {
    var id: String
    var name: String
    var decensored: Bool          // 主打无码破解（Lada / LTX / 4K 泄露）
    var search: (String) -> String
}

/// 刻意不放主线程隔离：播放页那边是非隔离的 async 上下文，
/// 主体隔离的类从那儿读 `shared` 会被编译器挡下来（同 EmbedResolver 的处理）。
final class FreeWebSource: @unchecked Sendable {
    static let shared = FreeWebSource()

    /// 顺序就是优先顺序：主打无码破解的排前面。
    /// 地址和顺序都走 SiteConfig —— 哪家换域名、想让谁先试，设置页里改，不用重装。
    static var sites: [FreeWebSite] {
        let all = builtins
        let order = SiteConfig.values("play.freeWebOrder").map { $0.lowercased() }
        guard !order.isEmpty else { return all }
        func rank(_ id: String) -> Int { order.firstIndex(of: id.lowercased()) ?? 999 }
        return all.enumerated()
            .sorted { a, b in
                let ra = rank(a.element.id), rb = rank(b.element.id)
                return ra == rb ? a.offset < b.offset : ra < rb
            }
            .map { $0.element }
    }

    private static var builtins: [FreeWebSite] {
        [
            FreeWebSite(id: "javhdporn", name: "JavHDporn", decensored: true) { c in
                SiteConfig.base("javhdporn.host") + "/?s=\(c)"
            },
            FreeWebSite(id: "njav", name: "NJAV", decensored: true) { c in
                SiteConfig.base("njav.host") + "/en/search?q=\(c)"
            },
            FreeWebSite(id: "supjav", name: "SupJav", decensored: true) { c in
                SiteConfig.base("supjav.host") + "/?s=\(c)"
            },
            FreeWebSite(id: "javmix", name: "JavMix", decensored: true) { c in
                SiteConfig.base("javmix.host") + "/?s=\(c)"
            },
            FreeWebSite(id: "sevenmm", name: "7MMTV", decensored: true) { c in
                SiteConfig.base("sevenmm.host") + "/search/\(c)"
            },
            FreeWebSite(id: "javguru", name: "JavGuru", decensored: true) { c in
                SiteConfig.base("javguru.host") + "/?s=\(c)"
            },
            FreeWebSite(id: "hhd800", name: "HHD800", decensored: true) { c in
                SiteConfig.base("hhd800.host") + "/search/\(c)"
            },
            FreeWebSite(id: "javgg", name: "JavGG", decensored: false) { c in
                SiteConfig.base("javgg.host") + "/search/\(c)/"
            },
            FreeWebSite(id: "sextb", name: "SexTB", decensored: false) { c in
                SiteConfig.base("sextb.host") + "/search/\(c)"
            },
            FreeWebSite(id: "javdoe", name: "JavDoe", decensored: false) { c in
                SiteConfig.base("javdoe.host") + "/?s=\(c)"
            },
            FreeWebSite(id: "javmost", name: "JavMost", decensored: false) { c in
                SiteConfig.base("javmost.host") + "/search/?q=\(c)"
            },
            FreeWebSite(id: "javtiful", name: "JavTiful", decensored: false) { c in
                SiteConfig.base("javtiful.host") + "/search/\(c)"
            }
        ]
    }

    /// 进播放内核的 UA：不能带逗号（mpv 用逗号切请求头）
    static let playUA = "Mozilla/5.0 (iPad; CPU OS 16_5_1 like Mac OS X) AppleWebKit/605.1.15 Version/16.5 Mobile/15E148 Safari/604.1"
    /// 拉网页用的 UA：带完整括号，装成真 Safari
    static let webUA = "Mozilla/5.0 (iPad; CPU OS 16_5_1 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.5 Mobile/15E148 Safari/604.1"

    private var hits: [String: FreeWebHit] = [:]
    private var misses: [String: Double] = [:]
    private let lock = NSLock()

    private let storeKey = "nv.freeweb.hits.v1"
    private let missKey = "nv.freeweb.miss.v1"
    private let dailyKey = "nv.freeweb.daily.v1"

    /// 一条抓到的流用多久：六小时。片源站的清单地址一般比这活得久，但也别拿太旧的。
    private let hitLife: Double = 6 * 3600
    /// 一次没搜到的记半小时：别让你点一次就把十家站全轰一遍
    private let missLife: Double = 30 * 60
    /// 整个第四级最多耗多久（秒）：太久了播放页一直转圈更难受
    private let budget: Double = 55
    /// 一天最多找多少部：十来家站一次十来个请求，找太勤容易被当成爬虫
    private let dailyCap = 80

    private init() { load() }

    // MARK: - 缓存

    private func load() {
        if let data = UserDefaults.standard.data(forKey: storeKey),
           let list = try? JSONDecoder().decode([String: FreeWebHit].self, from: data) {
            hits = list
        }
        if let m = UserDefaults.standard.dictionary(forKey: missKey) as? [String: Double] {
            misses = m
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(hits) {
            UserDefaults.standard.set(data, forKey: storeKey)
        }
        UserDefaults.standard.set(misses, forKey: missKey)
    }

    func clear() {
        lock.lock(); defer { lock.unlock() }
        hits = [:]
        misses = [:]
        UserDefaults.standard.removeObject(forKey: storeKey)
        UserDefaults.standard.removeObject(forKey: missKey)
    }

    /// 手上有没有这部现成的
    func hit(for code: String) -> FreeWebHit? {
        let k = FreeSource.norm(code)
        lock.lock(); defer { lock.unlock() }
        guard let h = hits[k] else { return nil }
        return h.expireAt > Date().timeIntervalSince1970 ? h : nil
    }

    /// 给播放页用的请求头：UA + 来源页 + 那家站给的 cookie
    static func headers(for hit: FreeWebHit) -> String {
        var parts = [MPVHeader.field("User-Agent", playUA)]
        if !hit.referer.isEmpty { parts.append(MPVHeader.field("Referer", hit.referer)) }
        if !hit.cookie.isEmpty {
            parts.append(MPVHeader.field("Cookie", hit.cookie.replacingOccurrences(of: ",", with: ";")))
        }
        return MPVHeader.join(parts)
    }

    // MARK: - 对外：按番号全网找一条

    /// 返回 (流, 说明)。找不到时说明里写清卡在哪，别只丢一句「没有」。
    func resolve(code: String, title: String = "") async -> (hit: FreeWebHit?, note: String) {
        let c = FreeSource.norm(code)
        guard !c.isEmpty, c.contains("-") else {
            return (nil, "这部没番号，免账号站只能按番号找")
        }
        if let h = hit(for: c) { return (h, "") }

        lock.lock()
        let missed = misses[c]
        lock.unlock()
        if let t = missed, Date().timeIntervalSince1970 - t < missLife {
            return (nil, "刚刚全网都没搜到这部（只认 1080 / 4K）")
        }

        guard chargeDaily() else {
            return (nil, "今天全网抓源的次数用完了（一天 \(dailyCap) 部），明天再来")
        }

        let started = Date()
        var found: [FreeWebHit] = []

        // 第一轮：普通 HTTP 并发扫，谁挖到算谁，都不挖到再进第二轮
        await withTaskGroup(of: FreeWebHit?.self) { group in
            for site in FreeWebSource.sites {
                group.addTask { await FreeWebSource.scanHTTP(site: site, code: c) }
            }
            for await r in group {
                if let r = r { found.append(r) }
            }
        }

        if let best = best(found) { return (remember(best), "") }

        // 第二轮：真浏览器内核。这几家大多挂了人机校验，纯 HTTP 只能拿到校验页，
        // 真内核能过，还能把 CDN 要的 cookie 一起带回来。
        // 只挑最靠前的两家，别一次开一堆内核把机器拖死。
        let left = budget - Date().timeIntervalSince(started)
        if left > 14 {
            for site in FreeWebSource.sites.prefix(2) {
                if Date().timeIntervalSince(started) > budget - 8 { break }
                if let h = await FreeWebSource.scanWithWebKit(site: site, code: c) {
                    return (remember(h), "")
                }
            }
        }

        lock.lock()
        misses[c] = Date().timeIntervalSince1970
        let cut = misses.filter { Date().timeIntervalSince1970 - $0.value > 3 * 86_400 }
        for k in cut.keys { misses.removeValue(forKey: k) }
        lock.unlock()
        save()
        return (nil, "全网 \(FreeWebSource.sites.count) 家免账号站都没有这部（只认 1080 / 4K 无码破解）")
    }

    /// 直链播不动时回来重抓一条
    func refresh(_ hit: FreeWebHit) async -> FreeWebHit? {
        lock.lock()
        hits[FreeSource.norm(hit.code)] = nil
        lock.unlock()
        guard let site = FreeWebSource.sites.first(where: { $0.id == hit.site }) else { return nil }
        if let h = await FreeWebSource.scanHTTP(site: site, code: hit.code) { return remember(h) }
        if let h = await FreeWebSource.scanWithWebKit(site: site, code: hit.code) { return remember(h) }
        return nil
    }

    private func remember(_ h: FreeWebHit) -> FreeWebHit {
        var v = h
        v.expireAt = Date().timeIntervalSince1970 + hitLife
        v.at = Date().timeIntervalSince1970
        lock.lock()
        hits[FreeSource.norm(v.code)] = v
        misses.removeValue(forKey: FreeSource.norm(v.code))
        lock.unlock()
        save()
        return v
    }

    /// 同时挖到好几家的：先看画质（4K > 1080），再看站点（无码破解站优先）
    private func best(_ list: [FreeWebHit]) -> FreeWebHit? {
        guard !list.isEmpty else { return nil }
        func resRank(_ s: String) -> Int {
            if s.uppercased().contains("4K") { return 3 }
            if s.contains("1080") { return 2 }
            return 1
        }
        func siteRank(_ id: String) -> Int {
            FreeWebSource.sites.firstIndex(where: { $0.id == id }) ?? 99
        }
        return list.max { a, b in
            let ra = resRank(a.res), rb = resRank(b.res)
            if ra != rb { return ra < rb }
            return siteRank(a.site) > siteRank(b.site)
        }
    }

    /// 记一次全网抓源，超过当日额度就返回 false
    private func chargeDaily() -> Bool {
        let key = FreeWebSource.dayKey()
        lock.lock(); defer { lock.unlock() }
        var map = (UserDefaults.standard.dictionary(forKey: dailyKey) as? [String: Int]) ?? [:]
        if map.count > 7 { map = map.filter { $0.key == key } }
        let n = map[key] ?? 0
        guard n < dailyCap else { return false }
        map[key] = n + 1
        UserDefaults.standard.set(map, forKey: dailyKey)
        return true
    }

    private static func dayKey() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.timeZone = TimeZone.current
        return f.string(from: Date())
    }

    // MARK: - 第一轮：纯 HTTP 抓

    static func scanHTTP(site: FreeWebSite, code: String) async -> FreeWebHit? {
        let searchURL = site.search(code)
        guard let sHTML = await httpText(searchURL, timeout: 12) else { return nil }

        let pages = candidatePages(html: sHTML, base: searchURL, code: code)
        guard !pages.isEmpty else { return nil }

        for page in pages.prefix(2) {
            guard let html = await httpText(page, timeout: 12) else { continue }
            if !site.decensored, !looksDecensored(html) { continue }
            let hint = pageHint(html)
            let now = Date().timeIntervalSince1970

            var raw = mediaURLs(in: html, base: page)
            if raw.isEmpty {
                // 混淆过的（javmix 那种）解开再找一遍
                for d in EmbedResolver.unpackAll(html) {
                    raw.append(contentsOf: mediaURLs(in: d, base: page))
                }
            }
            if raw.isEmpty {
                // 甩给专门的解析器：javmix / javtiful 那两家的取流逻辑都在它手里
                let r = await EmbedResolver.shared.resolve(page: page)
                if let h = r.hit, let res = await acceptable(h.url, pageHint: hint) {
                    return FreeWebHit(code: code, site: site.id, page: page, play: h.url,
                                      res: res, referer: page, cookie: "",
                                      at: now, expireAt: now + 6 * 3600)
                }
            }

            for cand in rankMedia(raw) {
                if let res = await acceptable(cand, pageHint: hint) {
                    return FreeWebHit(code: code, site: site.id, page: page, play: cand,
                                      res: res, referer: page, cookie: "",
                                      at: now, expireAt: now + 6 * 3600)
                }
            }
        }
        return nil
    }

    // MARK: - 第二轮：真浏览器内核

    @MainActor
    static func scanWithWebKit(site: FreeWebSite, code: String) async -> FreeWebHit? {
        let probe = FreeWebProbe()
        let searchURL = site.search(code)

        // 先开搜索页：既有机会把片子页链接摸出来，也顺便把人机校验过掉
        let first = await probe.capture(page: searchURL, timeout: 13, wantLinks: true)
        var page = searchURL
        var cookie = await probe.cookieHeader(for: searchURL)
        var pool = first.streams

        if first.streams.isEmpty {
            let key = code.lowercased()
            let keyFlat = key.replacingOccurrences(of: "-", with: "")
            let pick = first.links.first { a in
                let l = a.lowercased()
                return l.contains(key) || l.contains(keyFlat)
            }
            if let p = pick, p != searchURL {
                page = p
                let second = await probe.capture(page: p, timeout: 14, wantLinks: false)
                pool.append(contentsOf: second.streams)
                cookie = await probe.cookieHeader(for: p)
            }
        }
        guard !pool.isEmpty else { return nil }

        let hint = await probe.text(page: page)
        if !site.decensored, !looksDecensored(hint) { return nil }
        let now = Date().timeIntervalSince1970
        for cand in rankMedia(pool) {
            if let res = await acceptable(cand, pageHint: hint) {
                return FreeWebHit(code: code, site: site.id, page: page, play: cand,
                                  res: res, referer: page, cookie: cookie,
                                  at: now, expireAt: now + 6 * 3600)
            }
        }
        return nil
    }

    // MARK: - 画质把关

    /// 这条流到底是多少：读一遍清单看分档，只放行 1080 / 4K。
    static func acceptable(_ urlString: String, pageHint hint: String) async -> String? {
        guard let url = URL(string: urlString) else { return nil }
        let low = urlString.lowercased()

        // 1) mp4 这种单文件：地址里就写着档位，或者页面自己写了 1080 / 4K
        if low.contains(".mp4") {
            if low.contains("2160") || low.contains("4k") || low.contains("uhd") { return "4K" }
            if low.contains("1080") || low.contains("fhd") { return "1080P" }
            if low.contains("720") || low.contains("480") || low.contains("360") { return nil }
            if hint.contains("4K") { return "4K" }
            if hint.contains("1080") { return "1080P" }
            return nil
        }

        guard low.contains(".m3u8") else { return nil }

        // 2) m3u8：把清单拉下来，看里面最高那档是多少
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        req.setValue(webUA, forHTTPHeaderField: "User-Agent")
        if let host = url.host { req.setValue("https://\(host)/", forHTTPHeaderField: "Referer") }
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let text = String(data: data.prefix(200_000), encoding: .utf8) else {
            // 清单都拉不到：只能看地址本身的线索
            if low.contains("2160") || low.contains("4k") { return "4K" }
            if low.contains("1080") { return "1080P" }
            return nil
        }

        let heights = resolutionHeights(in: text)
        if let top = heights.max() {
            if top >= 2000 { return "4K" }
            if top >= 1000 { return "1080P" }
            return nil                       // 最高才 720 那种，不要
        }
        if low.contains("2160") || low.contains("4k") { return "4K" }
        if low.contains("1080") { return "1080P" }
        if text.contains("#EXT-X-STREAM-INF") {
            // 分档清单但没写分辨率：档位由播放器挑，按页面标注判断
            if hint.contains("4K") { return "4K" }
            if hint.contains("1080") { return "1080P" }
        }
        return nil
    }

    static func resolutionHeights(in text: String) -> [Int] {
        var out: [Int] = []
        let ns = text as NSString
        guard let re = try? NSRegularExpression(pattern: "RESOLUTION\\s*=\\s*\\d{2,5}x(\\d{2,5})",
                                               options: [.caseInsensitive]) else { return out }
        re.enumerateMatches(in: text, options: [], range: NSRange(location: 0, length: ns.length)) { m, _, _ in
            guard let m = m, m.numberOfRanges > 1 else { return }
            if let v = Int(ns.substring(with: m.range(at: 1))) { out.append(v) }
        }
        return out
    }

    /// 这页是不是无码破解那一路。主打无码的站直接放行；
    /// 综合站要页面上真写着 uncensored / leak / 无码 / 破解 才收——
    /// 你要的是 Jasna / LTX 那批破解片，混进来的有码原档不算。
    static func looksDecensored(_ text: String) -> Bool {
        let up = text.uppercased()
        let keys = ["UNCENSORED", "CENSORED LEAK", "LEAKED", "DECENSORED",
                    "无码", "無碼", "破解", "JASNA", "LTX"]
        return keys.contains { up.contains($0) }
    }

    /// 页面里有没有写 4K / 1080：没写分档的清单靠它兜底判断
    static func pageHint(_ html: String) -> String {
        let up = html.uppercased()
        if up.contains("4K") || up.contains("2160P") || up.contains("UHD") { return "4K" }
        if up.contains("1080P") || up.contains("FHD") || up.contains("1080") { return "1080P" }
        return ""
    }

    // MARK: - 页面里挖流

    /// 从 HTML 里挖 m3u8 / mp4。相对路径按详情页补全，转义过的 `\/`、`\u0026` 先还原。
    static func mediaURLs(in html: String, base: String) -> [String] {
        let text = html
            .replacingOccurrences(of: "\\/", with: "/")
            .replacingOccurrences(of: "\\u0026", with: "&")
            .replacingOccurrences(of: "&amp;", with: "&")

        var out: [String] = []
        func add(_ s: String) {
            var v = s.trimmingCharacters(in: .whitespacesAndNewlines)
            while let last = v.last, ").,;\\'\"".contains(last) { v.removeLast() }
            guard !v.isEmpty else { return }
            if v.hasPrefix("//") { v = "https:" + v }
            if !v.lowercased().hasPrefix("http") {
                guard v.hasPrefix("/"), let b = URL(string: base) else { return }
                v = (b.scheme ?? "https") + "://" + (b.host ?? "") + v
            }
            guard let low = URL(string: v)?.absoluteString.lowercased() else { return }
            guard low.contains(".m3u8") || low.contains(".mp4") else { return }
            guard !low.contains("preview"), !low.contains("thumb"), !low.contains("trailer") else { return }
            if !out.contains(v) { out.append(v) }
        }

        for m in regexAll(text, "https?://[^\"'\\s\\\\<>()]+\\.(?:m3u8|mp4)(?:\\?[^\"'\\s\\\\<>()]*)?") { add(m) }
        for m in regexAll(text, "\"(/[^\"'\\s\\\\<>]+\\.(?:m3u8|mp4)(?:\\?[^\"']*)?)\"") { add(m) }
        return out
    }

    /// 按画质线索排序：4K → 1080 → 分档主清单 → 其它
    static func rankMedia(_ list: [String]) -> [String] {
        func rank(_ s: String) -> Int {
            let l = s.lowercased()
            if l.contains("2160") || l.contains("4k") || l.contains("uhd") { return 6 }
            if l.contains("1080") || l.contains("fhd") { return 5 }
            if l.contains("playlist.m3u8") || l.contains("master") { return 4 }
            if l.contains(".m3u8") { return 3 }
            if l.contains("720") || l.contains("480") || l.contains("360") { return 0 }
            return 2
        }
        var seen = Set<String>()
        var uniq: [String] = []
        for s in list where !seen.contains(s) { seen.insert(s); uniq.append(s) }
        return uniq.sorted { rank($0) > rank($1) }
    }

    /// 搜索结果里跟番号对得上的详情页。href 里有番号，或链接文字里有番号，都算。
    static func candidatePages(html: String, base: String, code: String) -> [String] {
        let variants = codeVariants(code)
        func hit(_ s: String) -> Bool {
            let l = s.lowercased()
            return variants.contains { l.contains($0) }
        }

        var out: [String] = []
        // a 标签整段拿出来，href 和文字一起看
        for pair in regexPairs(html, "<a\\s[^>]*href\\s*=\\s*[\"']([^\"']+)[\"'][^>]*>(.{0,220}?)</a>",
                               group: 1, second: 2) {
            let href = pair.0
            let text = pair.1
            guard hit(href + " " + text) else { continue }
            guard let abs = absoluteURL(href, base: base) else { continue }
            let low = abs.lowercased()
            if low.contains("/search") { continue }
            if !out.contains(abs) { out.append(abs) }
        }
        if out.isEmpty {
            // 有些站结果卡片套了两层，退回只按 href 找
            for href in regexAll(html, "href\\s*=\\s*[\"']([^\"']+)[\"']") {
                guard hit(href) else { continue }
                guard let abs = absoluteURL(href, base: base) else { continue }
                if abs.lowercased().contains("/search") { continue }
                if !out.contains(abs) { out.append(abs) }
            }
        }
        return out
    }

    static func codeVariants(_ code: String) -> [String] {
        let c = code.lowercased()
        var v = [c,
                 c.replacingOccurrences(of: "-", with: ""),
                 c.replacingOccurrences(of: "-", with: "_")]
        v.removeAll { $0.count < 4 }
        return v
    }

    static func absoluteURL(_ href: String, base: String) -> String? {
        var h = href.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty, !h.hasPrefix("#"), !h.hasPrefix("javascript:"), !h.hasPrefix("mailto:") else { return nil }
        if h.hasPrefix("//") { h = "https:" + h }
        if !h.lowercased().hasPrefix("http") {
            guard let b = URL(string: base) else { return nil }
            if h.hasPrefix("/") { return (b.scheme ?? "https") + "://" + (b.host ?? "") + h }
            return base + (base.hasSuffix("/") ? "" : "/") + h
        }
        return h
    }

    // MARK: - 小工具

    static func httpText(_ urlString: String, timeout: Double) async -> String? {
        guard let url = URL(string: urlString) else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        req.setValue(webUA, forHTTPHeaderField: "User-Agent")
        req.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
                     forHTTPHeaderField: "Accept")
        req.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        guard let (data, resp) = try? await URLSession.shared.data(for: req) else { return nil }
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) { return nil }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    }

    /// 取所有匹配的第 1 个捕获组
    static func regexAll(_ text: String, _ pattern: String) -> [String] {
        regexPairs(text, pattern, group: 1, second: 0).map { $0.0 }
    }

    /// 取第 group 个捕获组，second 不为 0 时顺带取第二个（成对返回）
    static func regexPairs(_ text: String, _ pattern: String,
                           group: Int, second: Int) -> [(String, String)] {
        let ns = text as NSString
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        var out: [(String, String)] = []
        re.enumerateMatches(in: text, options: [], range: NSRange(location: 0, length: ns.length)) { m, _, _ in
            guard let m = m, m.numberOfRanges > group else { return }
            let a = ns.substring(with: m.range(at: group))
            var b = ""
            if second > 0, m.numberOfRanges > second {
                b = ns.substring(with: m.range(at: second))
                    .replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
            }
            out.append((a, b))
        }
        return out
    }
}

/// 真浏览器内核：打开页面，把它自己请求的那条流截下来，顺便把 cookie 带回来。
///
/// 这十来家免账号站大多挂了人机校验（Cloudflare 那套），纯 HTTP 只会拿到一张校验页；
/// 真内核会自己把校验跑完，跑完之后播放器请求的那条 m3u8 才是真地址。
@MainActor
final class FreeWebProbe {

    nonisolated init() {}

    func capture(page: String, timeout: Double = 14,
                 wantLinks: Bool) async -> (streams: [String], links: [String]) {
        guard let url = URL(string: page) else { return ([], []) }

        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        if #available(iOS 14.0, *) {
            cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        }
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 720), configuration: cfg)
        web.customUserAgent = FreeWebSource.webUA
        web.load(URLRequest(url: url))

        defer {
            web.stopLoading()
            web.loadHTMLString("", baseURL: nil)
        }

        let streamJS = """
        (function(){
          var out = [];
          try {
            performance.getEntriesByType('resource').forEach(function(e){
              if (e && e.name && (e.name.indexOf('m3u8') >= 0 || e.name.indexOf('.mp4') >= 0)) out.push(e.name);
            });
          } catch (e) {}
          var v = document.querySelector('video');
          if (v) { if (v.currentSrc) out.push(v.currentSrc); if (v.src) out.push(v.src); }
          document.querySelectorAll('source').forEach(function(s){ if (s.src) out.push(s.src); });
          return JSON.stringify(out);
        })();
        """

        let linksJS = """
        (function(){
          var out = [];
          document.querySelectorAll('a[href]').forEach(function(a){
            if (a.href && a.href.indexOf('http') === 0) out.push(a.href);
          });
          return JSON.stringify(out);
        })();
        """

        var streams: [String] = []
        var links: [String] = []
        let deadline = Date().addingTimeInterval(timeout)

        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 900_000_000)

            if let raw = await evaluate(streamJS, in: web),
               let data = raw.data(using: .utf8),
               let list = (try? JSONSerialization.jsonObject(with: data)) as? [String] {
                for u in list {
                    let low = u.lowercased()
                    guard low.contains(".m3u8") || low.contains(".mp4") else { continue }
                    guard !low.hasPrefix("blob:") else { continue }
                    guard !low.contains("thumb") else { continue }
                    if !streams.contains(u) { streams.append(u) }
                }
            }

            if wantLinks, links.isEmpty,
               let raw = await evaluate(linksJS, in: web),
               let data = raw.data(using: .utf8),
               let list = (try? JSONSerialization.jsonObject(with: data)) as? [String] {
                links = Array(list.prefix(150))
            }

            if !streams.isEmpty { break }
            if wantLinks, !links.isEmpty { break }
        }

        return (streams, links)
    }

    /// 页面里写的画质字眼（清单没写分档时靠它判断）
    func text(page: String) async -> String {
        guard let u = URL(string: page) else { return "" }
        guard let html = await FreeWebSource.httpText(u.absoluteString, timeout: 10) else { return "" }
        return String(html.prefix(120_000))
    }

    /// 这家站在这个域上的 cookie（人机校验过掉之后的 cf_clearance 这些），播的时候带上
    func cookieHeader(for page: String) async -> String {
        guard let host = URL(string: page)?.host?.lowercased() else { return "" }
        let store = WKWebsiteDataStore.default().httpCookieStore
        let list: [HTTPCookie] = await withCheckedContinuation { cont in
            store.getAllCookies { cont.resume(returning: $0) }
        }
        let parts = list.compactMap { c -> String? in
            var d = c.domain.lowercased()
            if d.hasPrefix(".") { d = String(d.dropFirst()) }
            guard !d.isEmpty, host == d || host.hasSuffix("." + d) || d.hasSuffix(host) else { return nil }
            return "\(c.name)=\(c.value)"
        }
        return parts.joined(separator: "; ")
    }

    private func evaluate(_ js: String, in web: WKWebView) async -> String? {
        await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            web.evaluateJavaScript(js) { value, _ in
                cont.resume(returning: value as? String)
            }
        }
    }
}
