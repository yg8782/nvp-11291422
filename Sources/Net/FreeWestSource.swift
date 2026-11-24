import Foundation

/// 欧美片的全网免账号来源：115 直链、115 浏览器播都接不住时用的最后一级。
///
/// 跟日本那批不一样：欧美片没有番号，只能按「厂牌 + 女优名 + 片名」这些词去搜，
/// 所以匹配要比番号严——宁可说「没找到」，也不能拿另一部顶上去让你看错片。
///
/// 画质只收 1080 及以上；站上给了 2160（4K）就先取 4K，没有就 1080，
/// 只有 720 的一律不返回（给你一条糊的，比明说没有更难受）。
/// AV1 编码的那几条也不收：老 iPad 没有硬解，软解 1080 的 AV1 会一卡一卡。
struct FreeWestHit: Codable, Hashable {
    var title: String
    var site: String
    var page: String
    var play: String        // 播放地址（hls 清单或 mp4）
    var res: String         // 4K / 1080P
    var referer: String
    var at: Double
}

final class FreeWestSource: @unchecked Sendable {
    static let shared = FreeWestSource()

    /// 送进播放内核的 UA：不能带逗号（mpv 拿逗号切请求头）
    static let playUA = "Mozilla/5.0 (iPad; CPU OS 16_5_1 like Mac OS X) "
        + "AppleWebKit/605.1.15 Version/16.5 Mobile/15E148 Safari/604.1"
    /// 抓网页用桌面 UA：移动版页面给的货少，很多片子搜不出来
    static let webUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
        + "(KHTML, like Gecko) Chrome/131.0 Safari/537.36"

    /// 设置里的开关：默认开。关了这条兜底就整段不跑，欧美区只走 115。
    private let enabledKey = "nv.west.freeweb.enabled"

    var enabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: enabledKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: enabledKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    /// 片名里这些词是标签不是内容：拿去搜只会把结果带偏
    private static let junk: Set<String> = [
        "xxx", "2160p", "1080p", "720p", "480p", "4k", "uhd", "hd", "sd",
        "mp4", "mkv", "wmv", "avi", "p2p", "wrb", "xc", "hdr", "hevc",
        "x264", "x265", "aac", "web", "dl", "part", "com", "www", "rip",
        // 连接词不带信息，搜的时候只会把结果带偏
        "and", "the", "of", "her", "his", "with", "for", "in", "to", "at",
        "on", "vs", "my", "is", "she", "he", "its", "an"
    ]

    private var cache: [String: FreeWestHit] = [:]
    private let lock = NSLock()

    /// 解析结果：hit 有值就能播；没有就是 note 说明为什么没有
    struct WestResult {
        var hit: FreeWestHit?
        var note: String
    }

    func hit(for title: String) -> FreeWestHit? {
        lock.lock(); defer { lock.unlock() }
        guard let h = cache[title.lowercased()] else { return nil }
        // 地址是带时效签名的，一小时以上的别再拿去喂内核
        guard Date().timeIntervalSince1970 - h.at < 3600 else { return nil }
        return h
    }

    private func remember(_ key: String, _ hit: FreeWestHit) {
        lock.lock()
        if cache.count > 60 { cache.removeAll() }
        cache[key.lowercased()] = hit
        lock.unlock()
    }

    /// 主入口：按片名去免账号站找一条 1080/4K 的流
    func resolve(title: String) async -> WestResult {
        guard enabled else {
            return WestResult(hit: nil, note: "全网欧美站这条兜底在设置里关着")
        }
        let words = Self.words(title)
        guard words.count >= 2 else {
            return WestResult(hit: nil, note: "片名太短，没法去全网搜")
        }
        if let cached = hit(for: title) {
            return WestResult(hit: cached, note: "用刚才找到的那条")
        }
        let wantDate = Self.dateOf(title)
        var tried: [String] = []
        for q in Self.queries(words) {
            tried.append(q)
            if let h = await searchEporner(query: q, words: words, date: wantDate) {
                remember(title, h)
                return WestResult(hit: h, note: "\(h.site) · \(h.res)")
            }
            if let h = await searchPornhub(query: q, words: words, date: wantDate) {
                remember(title, h)
                return WestResult(hit: h, note: "\(h.site) · \(h.res)")
            }
        }
        return WestResult(hit: nil,
                          note: "全网欧美站没找到这部（搜过：\(tried.joined(separator: " / "))）")
    }

    // MARK: - 片名切词

    /// 把 "Deeper.26.11.19.Liz.Jordan.Gear.Shift.XXX.2160p.MP4-P2P" 切成有意义的词
    private static func words(_ raw: String) -> [String] {
        var s = raw.lowercased()
            .replacingOccurrences(of: "&amp;", with: " ")
            .replacingOccurrences(of: "&#039;", with: "'")
            .replacingOccurrences(of: "·", with: " ")
            .replacingOccurrences(of: "[xc]", with: " ")
        s = s.replacingOccurrences(of: "'", with: "")
        // 日期那种纯数字段对搜索没帮助，反而拖累：整段剥掉 26.11.19 这种
        s = s.replacingOccurrences(of: #"\b(19|20)\d{2}[.\-_ ]\d{1,2}[.\-_ ]\d{1,2}\b"#,
                                   with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\b\d{1,2}[.\-_ ]\d{1,2}[.\-_ ]\d{1,2}\b"#,
                                   with: " ", options: .regularExpression)
        let parts = s.split(whereSeparator: { $0.isWhitespace || "._-+()[]/,:!?\"".contains($0) }).map(String.init)
        var out: [String] = []
        for p in parts {
            let w = p.trimmingCharacters(in: .whitespaces)
            guard w.count >= 2, !junk.contains(w) else { continue }
            guard w.rangeOfCharacter(from: .letters) != nil else { continue }
            if !out.contains(w) { out.append(w) }
        }
        return out
    }

    /// 搜索词从长到短试：先全名，再前四个词，再前三个
    private static func queries(_ words: [String]) -> [String] {
        var out: [String] = []
        if words.count >= 5 { out.append(words.prefix(5).joined(separator: " ")) }
        if words.count >= 4 { out.append(words.prefix(4).joined(separator: " ")) }
        if words.count >= 3 { out.append(words.prefix(3).joined(separator: " ")) }
        if words.count >= 4 { out.append(words.dropFirst().prefix(3).joined(separator: " ")) }
        if out.isEmpty { out.append(words.joined(separator: " ")) }
        return out
    }

    // MARK: - 匹配打分

    /// 候选片名跟要找的这部对得上多少。
    /// 规则卡得紧：厂牌必须出现 + 除厂牌外至少两个词重合 + 覆盖率过半。
    /// 不满足就宁可放过，也不给你放另一部。
    private static func score(candidate: String, want: [String],
                              wantDate: (y: Int, m: Int, d: Int)?) -> Int {
        guard let studio = want.first else { return 0 }
        let cand = Set(words(candidate))
        guard !cand.isEmpty, cand.contains(studio) else { return 0 }
        let hitWords = want.filter { cand.contains($0) }
        let nameHits = hitWords.filter { $0 != studio }
        guard nameHits.count >= 2 else { return 0 }

        // 日期必须对得上。同一家厂牌同一个女优，一个月里能出好几部，
        // 只按人名认就会把「另一部」当成这部放出来——那比没有更糟。
        if let wd = wantDate {
            if let cd = dateOf(candidate) {
                if abs(dayNo(cd) - dayNo(wd)) > 2 { return 0 }
            } else if nameHits.count < 3 {
                // 站上片名没写日期：只认词重合够多的，三个以上才算同片
                return 0
            }
        }

        // 两边的覆盖率取大的那个：站上常把片名缩写成「厂牌 + 女优 + 三个词」，
        // 只按我们要的那串算会被误杀；但厂牌、两个女优词、覆盖率这几道卡都还得过。
        let ratioWant = Double(hitWords.count) / Double(max(want.count, 1))
        let ratioCand = Double(hitWords.count) / Double(max(cand.count, 1))
        let ratio = max(ratioWant, ratioCand)
        guard ratio >= 0.5 else { return 0 }
        return Int(ratio * 100) + nameHits.count * 5
    }

    /// 从片名里抠出发布日期：26.11.19 / 2026-11-19 / 26 11 19 都认
    private static func dateOf(_ raw: String) -> (y: Int, m: Int, d: Int)? {
        let s = raw.lowercased()
        let patterns = [#"\b(20\d{2})[._\- ](\d{1,2})[._\- ](\d{1,2})\b"#,
                        #"\b(\d{2})[._\- ](\d{1,2})[._\- ](\d{1,2})\b"#]
        for pat in patterns {
            guard let re = try? NSRegularExpression(pattern: pat) else { continue }
            let ns = s as NSString
            guard let m = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { continue }
            let a = Int(ns.substring(with: m.range(at: 1))) ?? 0
            let mo = Int(ns.substring(with: m.range(at: 2))) ?? 0
            let d = Int(ns.substring(with: m.range(at: 3))) ?? 0
            let y = a < 100 ? 2000 + a : a
            if mo >= 1, mo <= 12, d >= 1, d <= 31 { return (y, mo, d) }
        }
        return nil
    }

    private static func dayNo(_ t: (y: Int, m: Int, d: Int)) -> Int {
        t.y * 400 + t.m * 32 + t.d
    }

    // MARK: - ePorner（搜索接口能按片名精确搜到，页面里直接给各档 mp4）

    private func searchEporner(query: String, words: [String],
                               date: (y: Int, m: Int, d: Int)?) async -> FreeWestHit? {
        guard var comps = URLComponents(string: SiteConfig.base("eporner.host") + "/api/v2/video/search/") else { return nil }
        comps.queryItems = [URLQueryItem(name: "query", value: query),
                            URLQueryItem(name: "per_page", value: "15"),
                            URLQueryItem(name: "thumbsize", value: "medium"),
                            URLQueryItem(name: "format", value: "json")]
        guard let api = comps.url, let data = await fetchData(api, referer: SiteConfig.base("eporner.host") + "/"),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let vids = root["videos"] as? [[String: Any]] else { return nil }

        var cands: [(page: String, title: String, score: Int)] = []
        for v in vids {
            guard let t = v["title"] as? String, let u = v["url"] as? String else { continue }
            let sc = Self.score(candidate: t, want: words, wantDate: date)
            if sc > 0 { cands.append((u, t, sc)) }
        }
        guard !cands.isEmpty else { return nil }
        cands.sort { $0.score > $1.score }

        for c in cands.prefix(3) {
            guard let page = URL(string: c.page),
                  let html = await fetchText(page, referer: SiteConfig.base("eporner.host") + "/") else { continue }
            guard let f = Self.epornerFile(html) else { continue }
            // /dload 这条会 302 到 CDN：先把落点问出来，直接喂 CDN 那条，
            // 内核就不用自己跟跳转（跟丢一次就是 403 黑屏）
            let final = await self.redirectTarget(f.url) ?? f.url
            return FreeWestHit(title: Self.unescape(c.title),
                               site: "ePorner",
                               page: c.page,
                               play: final,
                               res: f.res,
                               referer: SiteConfig.base("eporner.host") + "/",
                               at: Date().timeIntervalSince1970)
        }
        return nil
    }

    /// 从 ePorner 页面里挑最高一档的 mp4（只认 1080 以上、非 AV1）
    private static func epornerFile(_ html: String) -> (url: String, res: String)? {
        let pattern = #"/dload/[A-Za-z0-9]+/(\d+)/[^"'\s]+\.mp4"#
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = html as NSString
        var best: (h: Int, path: String)?
        for m in re.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            let path = ns.substring(with: m.range)
            let hStr = ns.substring(with: m.range(at: 1))
            guard let h = Int(hStr), h >= 1080 else { continue }
            guard !path.lowercased().contains("av1") else { continue }
            if best == nil || h > best!.h { best = (h, path) }
        }
        guard let b = best else { return nil }
        return (SiteConfig.base("eporner.host") + b.path, b.h >= 2000 ? "4K" : "1080P")
    }

    // MARK: - Pornhub（按片名搜结果页 → 视频页里挖清晰度清单）

    private func searchPornhub(query: String, words: [String],
                               date: (y: Int, m: Int, d: Int)?) async -> FreeWestHit? {
        guard var comps = URLComponents(string: SiteConfig.base("pornhub.host") + "/video/search") else { return nil }
        comps.queryItems = [URLQueryItem(name: "search", value: query)]
        guard let listURL = comps.url,
              let html = await fetchText(listURL, referer: SiteConfig.base("pornhub.host") + "/") else { return nil }

        // 结果卡：每张卡开头是 data-video-vkey="…"，同一段里带 title="…"
        var cands: [(vkey: String, title: String, score: Int)] = []
        for chunk in html.components(separatedBy: "data-video-vkey=\"").dropFirst() {
            guard let end = chunk.firstIndex(of: "\"") else { continue }
            let vkey = String(chunk[chunk.startIndex..<end])
            guard vkey.count >= 8 else { continue }
            guard let t = Self.attr(String(chunk.prefix(1400)), "title=\"") else { continue }
            let sc = Self.score(candidate: t, want: words, wantDate: date)
            if sc > 0 { cands.append((vkey, t, sc)) }
        }
        guard !cands.isEmpty else { return nil }
        cands.sort { $0.score > $1.score }

        for c in cands.prefix(3) {
            guard var comps = URLComponents(string: SiteConfig.base("pornhub.host") + "/view_video.php") else { continue }
            comps.queryItems = [URLQueryItem(name: "viewkey", value: c.vkey)]
            guard let page = comps.url,
                  let body = await fetchText(page, referer: SiteConfig.base("pornhub.host") + "/") else { continue }
            guard let stream = Self.phStream(from: body) else { continue }
            return FreeWestHit(title: Self.unescape(c.title),
                               site: "Pornhub",
                               page: page.absoluteString,
                               play: stream.url,
                               res: stream.res,
                               referer: SiteConfig.base("pornhub.host") + "/",
                               at: Date().timeIntervalSince1970)
        }
        return nil
    }

    /// 从视频页里把清晰度清单挖出来，挑最高的那档（有 4K 用 4K，否则 1080）
    private static func phStream(from html: String) -> (url: String, res: String)? {
        let marker = "\"mediaDefinitions\":"
        guard let r = html.range(of: marker) else { return nil }
        let rest = html[r.upperBound...]
        guard rest.first == "[" else { return nil }
        var depth = 0
        var endIdx: String.Index?
        var i = rest.startIndex
        while i < rest.endIndex {
            let ch = rest[i]
            if ch == "[" { depth += 1 }
            else if ch == "]" {
                depth -= 1
                if depth == 0 { endIdx = rest.index(after: i); break }
            }
            i = rest.index(after: i)
        }
        guard let stop = endIdx,
              let data = String(rest[rest.startIndex..<stop]).data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }

        var best: (url: String, h: Int, res: String)?
        for m in arr {
            guard let url = m["videoUrl"] as? String, url.contains(".m3u8") else { continue }
            let fmt = (m["format"] as? String) ?? ""
            guard fmt.isEmpty || fmt == "hls" else { continue }
            let h = Int((m["height"] as? String) ?? "") ?? (m["height"] as? Int) ?? 0
            guard h >= 1080 else { continue }
            if best == nil || h > best!.h {
                best = (url, h, h >= 2000 ? "4K" : "1080P")
            }
        }
        guard let b = best else { return nil }
        return (b.url, b.res)
    }

    // MARK: - 小工具

    private func fetchData(_ url: URL, referer: String?) async -> Data? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 20
        req.setValue(Self.webUA, forHTTPHeaderField: "User-Agent")
        req.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        if let referer { req.setValue(referer, forHTTPHeaderField: "Referer") }
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode >= 400 { return nil }
            return data
        } catch {
            return nil
        }
    }

    /// 问一下这条地址最终落到哪（只取一个字节，很轻）
    private func redirectTarget(_ urlString: String) async -> String? {
        guard let url = URL(string: urlString) else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue(Self.playUA, forHTTPHeaderField: "User-Agent")
        req.setValue(SiteConfig.base("eporner.host") + "/", forHTTPHeaderField: "Referer")
        req.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        guard let (_, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              http.statusCode < 400,
              let final = http.url?.absoluteString,
              final != urlString else { return nil }
        return final
    }

    private func fetchText(_ url: URL, referer: String?) async -> String? {
        guard let data = await fetchData(url, referer: referer) else { return nil }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    }

    private static func attr(_ s: String, _ key: String) -> String? {
        guard let r = s.range(of: key) else { return nil }
        let after = s[r.upperBound...]
        guard let q = after.firstIndex(of: "\"") else { return nil }
        let v = String(after[after.startIndex..<q])
        return v.isEmpty ? nil : v
    }

    private static func unescape(_ s: String) -> String {
        var t = s
        let map = ["&amp;": "&", "&#039;": "'", "&apos;": "'", "&quot;": "\"",
                   "&lt;": "<", "&gt;": ">", "&nbsp;": " "]
        for (k, v) in map { t = t.replacingOccurrences(of: k, with: v) }
        return t
    }
}
