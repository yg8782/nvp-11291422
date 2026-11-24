import Foundation

/// 送进播放内核的 UA。vsembed / javtiful 都不校验 Referer，认这个 UA 就行。
/// 放在文件作用域（不挂在任何隔离的类上），播放页那侧任何上下文都能直接读。
///
/// 注意这里没有 "(KHTML, like Gecko)"：mpv 用逗号切分 http-header-fields，
/// UA 里带逗号会被切成「一个残头的 UA + 一段垃圾头」，CDN 认 UA 的直接 403。
enum EmbedUA {
    static let player = "Mozilla/5.0 (iPad; CPU OS 16_5_1 like Mac OS X) AppleWebKit/605.1.15 Version/16.5 Mobile/15E148 Safari/604.1"
}

/// 请求头拼装：所有要塞给 mpv 的 `http-header-fields` 都必须经过这里。
///
/// mpv 的这个选项是「逗号分隔多个头」，没有转义机制。值里只要有一个逗号，
/// 一个头就会被切成两个，后半段变成无效头——UA 尤其致命，115 的 HLS 分片
/// 就是这么被 403 的（清单能拿到、分片全 403，看着像签名过期，其实 UA 被切残了）。
enum MPVHeader {
    /// 值里不能有逗号，统一换成空格
    static func clean(_ value: String) -> String {
        value.replacingOccurrences(of: ",", with: " ")
    }

    static func field(_ name: String, _ value: String) -> String {
        "\(name): " + clean(value)
    }

    static func join(_ parts: [String]) -> String {
        parts.filter { !$0.isEmpty }.joined(separator: ",")
    }
}

/// 全网无码专区里那些「只能内嵌原站页」的条目，其实都能挖出真正的视频直链：
///
///   javmix.tv   —— 页面把播放服务器藏在 packer 混淆里，解开拿到 vsembed 的 slug，
///                  再调 /api/download/tiers 选档、/api/download/get 换一条 1080p mp4
///   javtiful.com —— 页面里嵌 watch-config，拿 ticket 去 POST /video/<id>/playback，
///                  返回 JSON 里就是源文件地址（匿名最高 720p）
///
/// 这条链打通以后，点开就是 libmpv 硬解，不用再看原站那一堆广告 iframe。
/// 解析结果按页面缓存（40 分钟），失效了再重新解析一次就行。
struct EmbedHit: Codable, Hashable {
    var page: String
    var url: String
    var quality: String
    var via: String
    var at: Double
    var expireAt: Double
}

/// 这个解析器刻意不放在主线程隔离上：播放页那边是非隔离的 async 上下文，
/// 主体隔离的类从那儿读 `shared` 会被编译器挡下来。缓存用一把锁守住就够。
final class EmbedResolver: @unchecked Sendable {
    static let shared = EmbedResolver()

    private let lock = NSLock()
    private(set) var hits: [String: EmbedHit] = [:]

    private let storeKey = "nv.embed.hits.v1"
    private let maxKeep = 240
    private let lifeSeconds: Double = 2400

    private init() {
        load()
    }

    // MARK: - 缓存

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: storeKey),
              let list = try? JSONDecoder().decode([EmbedHit].self, from: data) else { return }
        lock.lock(); defer { lock.unlock() }
        for h in list { hits[h.page] = h }
    }

    private func save() {
        lock.lock(); defer { lock.unlock() }
        var list = Array(hits.values).sorted { $0.at > $1.at }
        if list.count > maxKeep { list = Array(list.prefix(maxKeep)) }
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: storeKey)
        }
    }

    func cached(for page: String) -> EmbedHit? {
        lock.lock()
        let h = hits[page]
        let expired = h.map { Date().timeIntervalSince1970 > $0.expireAt } ?? false
        if expired { hits.removeValue(forKey: page) }
        lock.unlock()
        if h == nil { return nil }
        if expired {
            save()
            return nil
        }
        return h
    }

    func forget(page: String) {
        lock.lock()
        hits.removeValue(forKey: page)
        lock.unlock()
        save()
    }

    // MARK: - 对外

    /// 解析这条原站页的直链。拿不到就把原因写进 note，别让界面空转。
    func resolve(page pageString: String, fresh: Bool = false) async -> (hit: EmbedHit?, note: String) {
        let page = pageString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !page.isEmpty, let u = URL(string: page) else {
            return (nil, "这部没有原站页地址")
        }
        if fresh { forget(page: page) }
        if let h = cached(for: page) { return (h, "") }

        let host = (u.host ?? "").lowercased()
        var got: (url: String, quality: String, via: String)?
        var note = ""

        if host.contains("javmix") {
            let r = await Self.resolveJavmix(page: u)
            got = r.hit
            note = r.note
        } else if host.contains("javtiful") {
            let r = await Self.resolveJavtiful(page: u)
            got = r.hit
            note = r.note
        } else if host.contains("missav") {
            note = "missav 的片走番号补查那条路，不走原站页"
        } else {
            note = "这家原站还没接直链解析"
        }

        guard let g = got else {
            return (nil, note.isEmpty ? "没解析到直链" : note)
        }
        let now = Date().timeIntervalSince1970
        let h = EmbedHit(page: page, url: g.url, quality: g.quality, via: g.via,
                         at: now, expireAt: now + lifeSeconds)
        lock.lock()
        hits[page] = h
        lock.unlock()
        save()
        return (h, "")
    }

    /// 原站页里挂着的那几台播放托管站。
    /// 直链解不出来的时候，顶层打开它们（不是塞进 iframe）就能全屏播——
    /// 内嵌 iframe 里那颗全屏按钮在 iOS 上是死的，这是「能播但全不了屏」的根源。
    func playServers(page pageString: String) async -> [URL] {
        guard let u = URL(string: pageString) else { return [] }
        guard let html = await Self.httpText(u.absoluteString) else { return [] }
        return Self.embedServers(html)
    }

    // MARK: - javmix

    private static func resolveJavmix(page: URL) async -> (hit: (String, String, String)?, note: String) {
        guard let html = await httpText(page.absoluteString) else {
            return (nil, "原站页打不开（可能被挡了）")
        }
        let servers = embedServers(html)
        var notes: [String] = []

        // 一条路一条路试，谁先给出 1080/4K 就用谁
        for s in servers {
            let host = (s.host ?? "").lowercased()
            if host.contains("vsembed") {
                if let r = await vsembed(s) { return (r, "") }
                notes.append("vsembed 没给 1080/4K 档")
            } else if host.contains("streamtape") {
                // streamtape 会先过一道机器人校验，直连拿不到就跳过，别在这死磕
                if let r = await mirror(s) { return (r, "") }
                notes.append("streamtape 过不了校验")
            } else {
                if let r = await mirror(s) { return (r, "") }
                notes.append((s.host ?? "镜像") + " 没给 1080/4K 档")
            }
        }

        // 兜底：页面本身（含解包结果）里就有现成的 m3u8 / mp4
        if let r = await looseScan(html) { return (r, "") }

        if servers.isEmpty {
            return (nil, "这一页没解析出播放服务器")
        }
        notes.append("页面里也没有现成的 m3u8/mp4")
        return (nil, notes.joined(separator: " · "))
    }

    /// minochinos / vidhide 这一系：页面同样用 packer 混淆，解开就是 jwplayer 的源，
    /// 给的是带签名参数的 HLS 清单（1080 档，签名有效期两周），不用 Cookie 就能拉。
    private static func mirror(_ url: URL) async -> (String, String, String)? {
        guard let page = await httpPage(url) else { return nil }
        var merged = page.html
        for d in unpackAll(page.html) { merged += "\n" + d }

        // 页面把几条线路写成 links={"hls4":"...","hls3":"...","hls2":"..."}，
        // 数字大的线路通常最新、画质最高，按它排
        var candidates: [String] = []
        let keyed = allGroups(merged, "\"hls(\\d+)\"\\s*:\\s*\"([^\"]+)\"", group: 2)
        let keyedKeys = allGroups(merged, "\"hls(\\d+)\"\\s*:\\s*\"([^\"]+)\"", group: 1)
        var byKey: [(Int, String)] = []
        for (i, v) in keyed.enumerated() {
            let k = i < keyedKeys.count ? (Int(keyedKeys[i]) ?? 0) : 0
            byKey.append((k, v))
        }
        byKey.sort { $0.0 > $1.0 }
        candidates.append(contentsOf: byKey.map { $0.1 })

        // 再补上页面上其它零散的清单地址（绝对 / 相对都收）
        for u in allGroups(merged, "https?://[^\"'\\\\<> ]*(?:\\.m3u8|master\\.txt)[^\"'\\\\<> ]*", group: 0)
        where !candidates.contains(u) {
            candidates.append(u)
        }
        for rel in allGroups(merged, "\"(/[^\"'<> ]*(?:\\.m3u8|master\\.txt)[^\"]*)\"", group: 1)
        where !candidates.contains(rel) {
            candidates.append(rel)
        }

        var seen: Set<String> = []
        for raw in candidates {
            let s = raw.replacingOccurrences(of: "\\/", with: "/")
            guard !s.isEmpty, !seen.contains(s) else { continue }
            seen.insert(s)
            guard let abs = URL(string: s, relativeTo: page.url)?.absoluteURL else { continue }
            if let r = await hlsTier(abs) { return r }
        }
        return nil
    }

    /// 拉一份主清单，按里面的 RESOLUTION 挑最高档；低于 1080 的一律不收
    private static func hlsTier(_ url: URL) async -> (String, String, String)? {
        guard let text = await httpText(url.absoluteString), text.contains("#EXTM3U") else { return nil }

        // 主清单：挑分辨率最高的那一行
        var bestHeight = 0
        var bestURI = ""
        let lines = text.components(separatedBy: .newlines)
        var i = 0
        while i < lines.count {
            let line = lines[i].trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-STREAM-INF") {
                var h = 0
                if let m = try? NSRegularExpression(pattern: "RESOLUTION=\\d+x(\\d+)"),
                   let mm = m.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)),
                   mm.numberOfRanges > 1 {
                    h = Int((line as NSString).substring(with: mm.range(at: 1))) ?? 0
                }
                var j = i + 1
                while j < lines.count {
                    let nxt = lines[j].trimmingCharacters(in: .whitespaces)
                    if !nxt.isEmpty && !nxt.hasPrefix("#") {
                        if h > bestHeight {
                            bestHeight = h
                            bestURI = nxt
                        }
                        break
                    }
                    j += 1
                }
            }
            i += 1
        }

        let abs: URL
        let quality: String
        if bestURI.isEmpty {
            // 本身就是媒体清单（直接列分片），没有档位信息
            abs = url
            quality = ""
        } else {
            guard let u = URL(string: bestURI, relativeTo: url)?.absoluteURL else { return nil }
            abs = u
            quality = bestHeight >= 2160 ? "4K" : (bestHeight >= 1080 ? "1080P" : "720P")
        }

        // 画质规矩：只认 1080 / 4K。这里档位不明的（老式单清单）也放过，
        // 因为分片本身就是原档，拦了反而是丢片
        if !quality.isEmpty && bestHeight < 1080 { return nil }

        // 真去要一小段，确认没被挡
        var req = URLRequest(url: abs)
        req.timeoutInterval = 12
        req.setValue(EmbedUA.player, forHTTPHeaderField: "User-Agent")
        guard let (_, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              http.statusCode == 200 || http.statusCode == 206 else { return nil }

        return (abs.absoluteString, quality.isEmpty ? "1080P" : quality, url.host ?? "镜像")
    }

    /// 宽口径兜底：页面（含解包结果）里出现的现成 mp4 / m3u8，逐个探一次
    private static func looseScan(_ html: String) async -> (String, String, String)? {
        var merged = html
        for d in unpackAll(html) { merged += "\n" + d }
        var list = allGroups(merged, "https?://[^\"'\\\\<> ]*\\.(?:mp4|m3u8)[^\"'\\\\<> ]*", group: 0)
        var seen: Set<String> = []
        list = list.filter { seen.insert($0).inserted }
        for s in list.prefix(6) {
            if let f = await headFinal(s), looksLikeVideo(f.url) {
                let low = f.url.absoluteString.lowercased()
                let q = low.contains("2160") || low.contains("4k") ? "4K"
                    : (low.contains("1080") ? "1080P" : "原画")
                return (f.url.absoluteString, q, "页面直链")
            }
        }
        return nil
    }

    /// vsembed：档位清单 → 换一条真实 mp4（跟浏览器点下载是同一件事）
    private static func vsembed(_ url: URL) async -> (String, String, String)? {
        var slug = url.lastPathComponent
        if slug == "d" || slug == "download" || slug.isEmpty {
            let parts = url.path.split(separator: "/").map(String.init)
            slug = parts.last ?? ""
        }
        guard !slug.isEmpty, slug != "d", slug != "download" else { return nil }

        guard let tiersText = await httpText("https://vsembed.com/api/download/tiers?s=\(slug)"),
              let obj = try? JSONSerialization.jsonObject(with: Data(tiersText.utf8)) as? [String: Any],
              let data = obj["data"] as? [String: Any],
              let tiers = data["tiers"] as? [[String: Any]] else { return nil }

        var files: [String] = []
        for t in tiers {
            if let f = t["file"] as? String, !f.isEmpty { files.append(f) }
        }
        guard !files.isEmpty else { return nil }

        // 画质按定死的规矩来：只收 1080 / 4K，720 及以下一律不收
        var picked = ""
        for want in ["2160p", "4k", "1080p"] where files.contains(want) {
            picked = want
            break
        }
        guard !picked.isEmpty else { return nil }

        let quality = (picked == "2160p" || picked == "4k") ? "4K" : "1080P"

        let api = "https://vsembed.com/api/download/get?s=\(slug)&t=\(picked)&ab=1"
        guard let final = await headFinal(api), looksLikeVideo(final.url) else { return nil }
        return (final.url.absoluteString, quality, "vsembed")
    }

    // MARK: - javtiful

    private static func resolveJavtiful(page: URL) async -> (hit: (String, String, String)?, note: String) {
        guard let html = await httpText(page.absoluteString) else {
            return (nil, "原站页打不开（可能被挡了）")
        }
        guard let cfg = firstGroup(html, "<script id=\"watch-config\" type=\"application/json\"[^>]*>(.*?)</script>"),
              let obj = try? JSONSerialization.jsonObject(with: Data(cfg.utf8)) as? [String: Any],
              let pb = obj["playback"] as? [String: Any],
              let endpoint = pb["endpoint"] as? String,
              let ticket = pb["ticket"] as? String else {
            return (nil, "这一页没有播放配置（可能已经被下架）")
        }
        let abs = endpoint.hasPrefix("http") ? endpoint : (SiteConfig.base("javtiful.host") + endpoint)
        guard let apiURL = URL(string: abs) else { return (nil, "播放接口地址不对") }

        var req = URLRequest(url: apiURL)
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
        req.setValue(page.absoluteString, forHTTPHeaderField: "Referer")
        req.setValue(EmbedUA.player, forHTTPHeaderField: "User-Agent")
        let enc = ticket.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ticket
        req.httpBody = Data(("ticket=" + enc).utf8)

        guard let (respData, _) = try? await URLSession.shared.data(for: req),
              let o = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
              let srcs = o["sources"] as? [[String: Any]], !srcs.isEmpty else {
            return (nil, "播放接口没给源（原站风控或这条被限）")
        }

        var best: [String: Any] = srcs[0]
        for s in srcs {
            let size = (s["size"] as? Int) ?? 0
            let cur = (best["size"] as? Int) ?? 0
            if size > cur { best = s }
        }
        // javtiful 不登录最高只给 720 档；按你定的「只认 1080 / 4K」，这种不收，留内嵌页播
        guard ((best["size"] as? Int) ?? 0) >= 1080 else {
            return (nil, "原站只给 720 档，按定死的 1080/4K 规矩不收，这条走内嵌页")
        }
        guard let src = best["src"] as? String else { return (nil, "播放接口没给地址") }
        let sAbs = src.hasPrefix("http") ? src : (SiteConfig.base("javtiful.host") + src)
        guard let final = await headFinal(sAbs), looksLikeVideo(final.url) else {
            return (nil, "取到的地址打不开")
        }
        let raw = (best["size"] as? Int) ?? 0
        let quality = raw >= 2160 ? "4K" : "1080P"
        return ((final.url.absoluteString, quality, "javtiful"), "")
    }

    // MARK: - 网络

    /// 抓页面正文，同时把「跟完跳转以后的真实地址」带回来（相对路径要按它拼）
    private static func httpPage(_ url: URL) async -> (html: String, url: URL)? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue(EmbedUA.player, forHTTPHeaderField: "User-Agent")
        req.setValue("text/html,application/xhtml+xml,application/json;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        guard let (data, resp) = try? await URLSession.shared.data(for: req) else { return nil }
        let final = (resp as? HTTPURLResponse)?.url ?? url
        let text = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .isoLatin1)
            ?? ""
        guard !text.isEmpty else { return nil }
        return (text, final)
    }

    private static func httpText(_ urlString: String) async -> String? {
        guard let u = URL(string: urlString) else { return nil }
        var req = URLRequest(url: u)
        req.timeoutInterval = 15
        req.setValue(EmbedUA.player, forHTTPHeaderField: "User-Agent")
        req.setValue("text/html,application/xhtml+xml,application/json;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        guard let (data, _) = try? await URLSession.shared.data(for: req) else { return nil }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    }

    /// 跟着跳转走到真正的文件地址，不下载内容（HEAD 就够）
    private static func headFinal(_ urlString: String) async -> (url: URL, type: String)? {
        guard let u = URL(string: urlString) else { return nil }
        var req = URLRequest(url: u)
        req.httpMethod = "HEAD"
        req.timeoutInterval = 15
        req.setValue(EmbedUA.player, forHTTPHeaderField: "User-Agent")
        guard let (_, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse else { return nil }
        let code = http.statusCode
        guard code == 200 || code == 206 else { return nil }
        let final = http.url ?? u
        let type = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        return (final, type)
    }

    private static func looksLikeVideo(_ url: URL) -> Bool {
        let s = url.absoluteString.lowercased()
        if s.contains(".mp4") || s.contains(".m3u8") || s.contains(".mkv") { return true }
        if url.pathExtension.lowercased() == "mp4" { return true }
        return false
    }

    // MARK: - 页面解析

    private static func firstGroup(_ text: String, _ pattern: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else { return nil }
        let ns = text as NSString
        guard let m = re.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges > 1 else { return nil }
        let r = m.range(at: 1)
        guard r.location != NSNotFound else { return nil }
        return ns.substring(with: r)
    }

    private static func allGroups(_ text: String, _ pattern: String, group: Int) -> [String] {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else { return [] }
        let ns = text as NSString
        let ms = re.matches(in: text, range: NSRange(location: 0, length: ns.length))
        var out: [String] = []
        for m in ms {
            if group < m.numberOfRanges {
                let r = m.range(at: group)
                if r.location != NSNotFound { out.append(ns.substring(with: r)) }
            }
        }
        return out
    }

    /// 把页面里所有播放服务器地址找出来，按优先级排好（vsembed 最优先：有 1080 原档）
    static func embedServers(_ html: String) -> [URL] {
        var merged = html
        for d in unpackAll(html) { merged += "\n" + d }

        let raw = allGroups(merged, "https?://[A-Za-z0-9.\\-]*(?:vsembed|minochinos|streamtape|dsvplay)[^\\s\"'<>\\\\]*", group: 0)
        var seen: [String: URL] = [:]
        for r in raw {
            var s = r
            while let last = s.last, ").,;".contains(last) { s.removeLast() }
            guard let u = URL(string: s), let host = u.host?.lowercased(), !host.isEmpty else { continue }
            let key = host + "|" + u.lastPathComponent
            if let old = seen[key] {
                // /download/x 和 /x 是同一个，留短的那个
                if u.path.count < old.path.count { seen[key] = u }
                continue
            }
            seen[key] = u
        }
        var list = Array(seen.values)
        list.sort { serverRank($0.host?.lowercased() ?? "") < serverRank($1.host?.lowercased() ?? "") }
        return list
    }

    private static func serverRank(_ host: String) -> Int {
        if host.contains("vsembed") { return 0 }
        if host.contains("minochinos") { return 1 }
        if host.contains("dsvplay") { return 2 }
        return 9
    }

    /// javmix 把播放服务器写在 packer 混淆里，这里把每段都解开
    static func unpackAll(_ html: String) -> [String] {
        var out: [String] = []
        let marker = "eval(function(p,a,c,k,e,d)"
        var start = html.startIndex
        while let r = html.range(of: marker, range: start..<html.endIndex) {
            guard let split = html.range(of: ".split('|')", range: r.lowerBound..<html.endIndex) else { break }
            let seg = String(html[r.lowerBound..<split.lowerBound])
            start = split.upperBound
            if let decoded = unpackOne(seg) { out.append(decoded) }
        }
        return out
    }

    private static func unpackOne(_ seg: String) -> String? {
        // 参数起点一定是 `}('`（函数体结束 + 被混淆正文的开引号），拿它定界最稳
        guard let head = seg.range(of: "}('", options: .backwards) else { return nil }
        var i = head.upperBound
        var payload = ""
        var closed = false
        while i < seg.endIndex {
            let ch = seg[i]
            if ch == "\\" {
                let n = seg.index(after: i)
                if n < seg.endIndex {
                    let c2 = seg[n]
                    if c2 == "'" {
                        payload.append("'")
                    } else if c2 == "\\" {
                        payload.append("\\")
                    } else {
                        payload.append(c2)
                    }
                    i = seg.index(after: n)
                    continue
                }
            }
            if ch == "'" {
                closed = true
                break
            }
            payload.append(ch)
            i = seg.index(after: i)
        }
        guard closed else { return nil }

        // 2) 进制基数 a 与词表长度 c；3) 词表
        let tail = String(seg[seg.index(after: i)...])
        let numsA = allGroups(tail, ",\\s*(\\d+)\\s*,\\s*(\\d+)\\s*,", group: 1)
        let numsC = allGroups(tail, ",\\s*(\\d+)\\s*,\\s*(\\d+)\\s*,", group: 2)
        guard let aText = numsA.first, let a = Int(aText),
              let cText = numsC.first, let c = Int(cText), a > 1, c > 0 else { return nil }

        guard let q2 = tail.firstIndex(of: "'") else { return nil }
        var j = tail.index(after: q2)
        var dictString = ""
        while j < tail.endIndex {
            let ch = tail[j]
            if ch == "\\" {
                let n = tail.index(after: j)
                if n < tail.endIndex {
                    dictString.append(tail[n])
                    j = tail.index(after: n)
                    continue
                }
            }
            if ch == "'" { break }
            dictString.append(ch)
            j = tail.index(after: j)
        }
        let dict = dictString.components(separatedBy: "|")
        guard !dict.isEmpty else { return nil }
        return replaceTokens(payload, base: a, dict: dict)
    }

    /// 正文里的标识符都是 base-a 的数字串，按词表换成真名字
    private static func replaceTokens(_ p: String, base: Int, dict: [String]) -> String {
        let alphabet = Array("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")
        guard base <= alphabet.count else { return p }
        var out = ""
        var token = ""
        func flush() {
            guard !token.isEmpty else { return }
            if token.count > 6 {
                out += token
                token = ""
                return
            }
            var v = 0
            var ok = true
            for ch in token {
                guard let idx = alphabet.firstIndex(of: ch) else { ok = false; break }
                v = v * base + idx
            }
            if ok, v >= 0, v < dict.count, !dict[v].isEmpty {
                out += dict[v]
            } else {
                out += token
            }
            token = ""
        }
        for ch in p {
            if (ch.isLetter || ch.isNumber) && ch.isASCII {
                token.append(ch)
            } else {
                flush()
                out.append(ch)
            }
        }
        flush()
        return out
    }
}
