import Foundation

/// 片源站「实时取源」：按番号直接问片源站要一条现的播放地址。
///
/// 为什么非要这一条：站上片单里存的播放地址是带分片签名的 m3u8，
/// 签几个小时就废。jasna / ltx / missav 这几个无码破解区，条目全是从站上那份
/// 片单来的，签名过期之后内核一拉就是 403，屏幕上的表现就是「一点就黑」，
/// 而且整区全黑、不是个别几部。站上那份清单刷新也不管用——它给出来的还是同一批。
///
/// 这里绕开站上缓存，拿番号去片源站现要一条：那边给的是按番号整理好的 m3u8，
/// 分片是现签的，取到就能播。取到的清单会先读一遍，读不出 #EXTM3U 的当死链丢掉。
final class RealtimeSource: @unchecked Sendable {
    static let shared = RealtimeSource()
    private init() {}

    struct Hit {
        var url: URL
        var res: String
        var provider: String
        /// 播放时要不要带特殊头。这几家不校验来源页，给 nil 就是默认 UA
        var headers: String?
    }

    private struct Cached { var hit: Hit; var at: Date }
    private var cache: [String: Cached] = [:]
    /// 三家里都没取到的番号：短时间别再问一遍，不然每次点都白等三趟
    private var miss: [String: Date] = [:]
    private let lock = NSLock()

    /// 三套域名同一份数据、各自收录不同，互为备份。
    /// 第一个是对标准番号命中最好的，后面两个补它没有的片。
    static let bases = ["https://lbapi9.com",
                        "https://slapibf.com",
                        "https://api.souavzy.vip"]

    static let ua = "Mozilla/5.0 (iPad; CPU OS 16_7 like Mac OS X) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.6 Mobile/15E148 Safari/604.1"

    /// 这一部值不值得去片源站问：认得出番号就去。
    /// 115 网盘里的原档和本地文件不走这条——它们是自家的流，跟片源站无关。
    static func wanted(code: String, source: String) -> Bool {
        if source == "115" || source == "local" { return false }
        return !FreeSource.norm(code).isEmpty
    }

    /// 按番号要一条现的流。四十分钟内同一个番号不重复问（来回点很常见）
    func resolve(code rawCode: String) async -> Hit? {
        let code = FreeSource.norm(rawCode)
        guard code.count >= 4 else { return nil }

        lock.lock()
        let c = cache[code]
        let m = miss[code]
        lock.unlock()
        if let c, Date().timeIntervalSince(c.at) < 40 * 60 { return c.hit }
        if let m, Date().timeIntervalSince(m) < 10 * 60 { return nil }

        // 三家一起问，谁先给出能用的就用谁：串着等三趟太慢，起播会卡出好几秒
        let hit = await withTaskGroup(of: Hit?.self) { group -> Hit? in
            for base in Self.bases {
                group.addTask { await RealtimeSource.query(base: base, code: code) }
            }
            var found: Hit?
            for await h in group {
                if found == nil, let h { found = h; group.cancelAll() }
            }
            return found
        }

        lock.lock()
        if let hit { cache[code] = Cached(hit: hit, at: Date()) } else { miss[code] = Date() }
        lock.unlock()
        return hit
    }

    /// 这一部现在有没有现成的流（只回能不能，不取地址，给界面判「这条该不该点亮」用）
    func available(code: String) async -> Bool {
        await resolve(code: code) != nil
    }

    // MARK: - 一家一问

    private static func query(base: String, code: String) async -> Hit? {
        let q = code.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? code
        guard let api = URL(string: "\(base)/api.php/provide/vod/?ac=detail&wd=\(q)"),
              let data = await get(api),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["list"] as? [[String: Any]], !list.isEmpty else { return nil }

        // 搜「SSIS-390」也会带出 SSIS-300 这种近似条目，所以名称里必须真有这个番号。
        // 排在前面的优先级：整片优先于「第 N 集」那种分段，然后再看画质。
        var cands: [(name: String, url: URL, res: String)] = []
        for row in list {
            let name = (row["vod_name"] as? String) ?? ""
            guard nameHas(name, code: code) else { continue }
            let play = (row["vod_play_url"] as? String) ?? ""
            guard let pick = pick(play, code: code) else { continue }
            let res = resOf(name)
            cands.append((name, pick.url, res))
        }
        guard !cands.isEmpty else { return nil }
        cands.sort { a, b in
            let ea = isEpisode(a.name), eb = isEpisode(b.name)
            if ea != eb { return !ea }
            let ra = rank(a.res), rb = rank(b.res)
            if ra != rb { return ra > rb }
            return a.name.count > b.name.count
        }

        for cand in cands.prefix(3) {
            guard await alive(cand.url) else { continue }
            return Hit(url: cand.url, res: cand.res,
                       provider: URL(string: base)?.host ?? base, headers: nil)
        }
        return nil
    }

    private static func rank(_ res: String) -> Int {
        switch res {
        case "4K": return 3
        case "1080P": return 2
        case "720P": return 1
        default: return 0
        }
    }

    /// 「第03集」「EP03」「part 2」这类分段：能避开就避开，播一段只有几分钟
    private static func isEpisode(_ name: String) -> Bool {
        if name.contains("第"), name.contains("集") { return true }
        let up = name.uppercased()
        return up.contains("EP") && up.contains(where: { $0.isNumber })
    }

    /// 名称里有没有这个番号：容忍写成 SSIS390 / SSIS_390 / ssis-00390 这几种
    static func nameHas(_ name: String, code: String) -> Bool {
        let target = FreeSource.norm(code)
        guard !target.isEmpty else { return false }
        if name.uppercased().contains(target) { return true }

        // 逐段抽「字母 + 数字」再归一化比一遍，前导零和分隔符的差别都在这里抹平
        let up = name.uppercased().replacingOccurrences(of: "_", with: "-")
        var alpha = "", digit = ""
        var bag = ""
        func flush() {
            if !alpha.isEmpty, !digit.isEmpty {
                bag += " " + FreeSource.norm(alpha + "-" + digit) + " "
            }
            alpha = ""; digit = ""
        }
        for ch in up {
            if ch.isLetter {
                if !digit.isEmpty { flush() }
                alpha.append(ch)
            } else if ch.isNumber {
                if alpha.isEmpty, digit.isEmpty { continue }
                digit.append(ch)
            } else {
                flush()
            }
        }
        flush()
        return bag.contains(" " + target + " ")
    }

    // MARK: - 解析

    /// 从 `vod_play_url` 里挑一条。格式：`第01集$http://…#第02集$http://…`
    /// 优先 m3u8（能拖、起播快），其次 mp4；一条都没有就 nil
    static func pick(_ play: String, code: String) -> (url: URL, res: String)? {
        let parts = play.split(separator: "#")
        var mp4: (URL, String)?
        for part in parts {
            let seg = String(part)
            guard let cut = seg.lastIndex(of: "$") else { continue }
            let name = String(seg[seg.startIndex..<cut])
            let tail = String(seg[seg.index(after: cut)...])
            guard let url = urlFrom(tail) else { continue }
            let res = resOf(name)
            if tail.lowercased().contains(".m3u8") { return (url, res) }
            if mp4 == nil { mp4 = (url, res) }
        }
        if let mp4 { return (mp4.0, mp4.1) }
        // 有些条目里就一条裸地址，没有 `名称$` 前缀
        for part in parts {
            if let url = urlFrom(String(part)), url.scheme != nil {
                return (url, resOf(String(part)))
            }
        }
        return nil
    }

    private static func urlFrom(_ s: String) -> URL? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.lowercased().hasPrefix("http"), let u = URL(string: t) else { return nil }
        return u
    }

    private static func resOf(_ s: String) -> String {
        let t = s.uppercased()
        if t.contains("4K") || t.contains("2160") || t.contains("UHD") { return "4K" }
        if t.contains("1080") { return "1080P" }
        if t.contains("720") { return "720P" }
        // 名称里没写画质，看地址里那串码率：/1000kb/ 这种给个大概
        if t.contains("2000KB") || t.contains("1500KB") { return "1080P" }
        if t.contains("1000KB") || t.contains("700KB") { return "720P" }
        return "原画"
    }

    // MARK: - 网络

    /// 清单能不能取到：m3u8 读头几百字节看有没有 #EXTM3U；mp4 只发 HEAD 看状态码
    static func alive(_ url: URL) async -> Bool {
        let s = url.absoluteString.lowercased()
        if s.contains(".m3u8") {
            guard let data = await get(url, extra: ["Range": "bytes=0-2047"]) else { return false }
            let head = String(data: data.prefix(2048), encoding: .utf8) ?? ""
            return head.contains("#EXTM3U") || head.contains("#EXTINF")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        req.timeoutInterval = 6
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        guard let (_, r) = try? await URLSession.shared.data(for: req),
              let http = r as? HTTPURLResponse else { return false }
        return (200..<400).contains(http.statusCode)
    }

    private static func get(_ url: URL, extra: [String: String] = [:]) async -> Data? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 7
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        for (k, v) in extra { req.setValue(v, forHTTPHeaderField: k) }
        guard let (d, r) = try? await URLSession.shared.data(for: req),
              let http = r as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else { return nil }
        return d
    }
}
