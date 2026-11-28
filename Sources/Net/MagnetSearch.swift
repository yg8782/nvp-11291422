import Foundation
import WebKit

/// 一条磁力结果。
///
/// 这个站（XXXCLUB 这类 BT 索引站）给的东西很少：一个 magnet 链接 + 周围一行文字。
/// 所以「是哪家厂、是不是 4K、哪天的片」全部要从标题里读出来——读不出来就当没有，
/// 宁可少抓一部，也不能把《Deeper.24.05.12》认成别的厂塞进厂区。
struct MagnetHit: Hashable {
    /// 40 位小写 hex。用来去重（同一部片站上常挂三四个不同画质的种子）
    var infohash: String
    /// 片名（已经洗过水印、压缩过空白）
    var title: String
    var magnet: String
    var sizeText: String
    /// 8 大厂之一；认不出来就是空
    var studio: String
    /// "4K" / "1080P" / ""（认不出画质）
    var quality: String
    var is4K: Bool
    /// yyyy-MM-dd
    var date: String
    /// 出处（搜索页地址）
    var page: String
    /// 详情页上那张封面大图的绝对地址（og:image 首页图里最大的一张）。
    /// 磁力站的列表卡片本来就带封面，一起取回来，欧美那批就不用再靠片名去别处瞎猜封面。
    var cover: String = ""
    /// 详情页上写的演员（Cast / Actors / Starring，或演员链接的文字）。
    /// 空 = 站上没写。没写就不进「演员合集」，绝不拿片名瞎猜一个名字塞进去。
    var cast: [String] = []
}

/// 纯解析层：不联网、不碰 WebKit，随便单测。
enum MagnetParse {

    // MARK: - 磁力链

    /// 从一段文本里抠出磁力链。只认 btih，别的（ed2k / thunder）不碰。
    static let magnetRE = try! NSRegularExpression(
        pattern: "magnet:\\?xt=urn:btih:([A-Za-z0-9]{32,40})([^\"'\\s<>\\\\]*)",
        options: [.caseInsensitive])

    /// 40 位 hex 直接小写；32 位 base32 转成 hex，这样同一个种子两种写法能去重。
    static func infohash(_ raw: String) -> String? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.count == 40, s.allSatisfy({ $0.isHexDigit }) { return s.lowercased() }
        if s.count == 32 { return base32ToHex(s) }
        return nil
    }

    static func base32ToHex(_ s: String) -> String? {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var bits = 0
        var value = 0
        var bytes: [UInt8] = []
        for ch in s.uppercased() {
            guard let idx = alphabet.firstIndex(of: ch) else { return nil }
            value = (value << 5) | idx
            bits += 5
            if bits >= 8 {
                bits -= 8
                bytes.append(UInt8((value >> bits) & 0xFF))
            }
        }
        guard bytes.count == 20 else { return nil }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - 画质

    static func quality(_ text: String) -> (label: String, is4K: Bool) {
        let h = text.lowercased()
        if h.contains("2160p") || h.contains("2160") || h.contains("4k")
            || h.contains("uhd") || h.contains("3840x2160") {
            return ("4K", true)
        }
        if h.contains("1080p") || h.contains("1080") || h.contains("fhd") {
            return ("1080P", false)
        }
        if h.contains("720p") { return ("720P", false) }
        return ("", false)
    }

    // MARK: - 厂牌

    /// 8 大厂。顺序有讲究：带 Raw 的先判，否则 "Blacked.Raw" 会被认成 Blacked。
    /// 表本身用 `VideoItem.studios`，跟主屏「欧美TVB」那排厂商筛选是同一份，
    /// 不会出现「抓进来一部片，厂区筛选里却没这一家」。
    static let studioAliases: [(alias: String, name: String)] = [
        ("blackedraw", "Blacked Raw"),
        ("tushyraw", "Tushy Raw"),
        ("blacked", "Blacked"),
        ("tushy", "Tushy"),
        ("vixenplus", "Vixen"),
        ("vixen", "Vixen"),
        ("deeper", "Deeper"),
        ("milfty", "Milfy"),
        ("milfy", "Milfy"),
        ("wifey", "Wifey"),
    ]

    /// 明确**不**属于这 8 家的其他厂牌 / 系列名（全部小写、去分隔符）。
    ///
    /// 为什么要有这张表：只做 `contains` 判断时，标题里随便某个词撞上
    /// `deeper` / `tushy` 就会被认成那一家。实测就有
    /// `ExploitedTeens.26.11.21.Jojo.XXX.2160p` 被标成 Deeper 混进「只看 8 大厂」的
    /// 专区（片名里根本没有 Deeper，是厂牌字段被前一次抓取带歪了）。
    /// 见到这些名字，就按「认不出 8 大厂」处理，别硬塞给某一家。
    static let foreignStudios: [String] = [
        // 这两个是「明确不要」的老规矩：Slayed、Vixen Plus 不参与任何分组
        "slayed", "vixenplus",
        "exploitedteens", "teamskeet", "brazzers", "realitykings", "naughtyamerica",
        "mofos", "pornpros", "bangbros", "julesjordan", "trueanal", "analonly",
        "swallowed", "throated", "allanal", "digitalplayground", "21sextury",
        "evilangel", "filthyking", "adulttime", "legalporno", "hardx", "lesbianx",
        "tiny4k", "cum4k", "perfectgonzo", "passionhd", "nubilefilms", "sexart",
        "realityjunkies", "21naturals", "sweetsinner", "myfriendshotmom",
    ]

    /// 标题里认厂牌。把分隔符全去掉再比，`Blacked.24.05.12` / `BlackedRaw-2024` 都能认。
    static func studio(_ text: String) -> String {
        studioVerdict(text) ?? ""
    }

    /// 严格认厂：只认片名**开头**那一个厂牌位，不再整串 contains。
    ///
    /// 站上的种子命名是 `厂牌 YY MM DD 片名 XXX 2160p`，厂牌永远在第一段；
    /// 用整串 contains 的时候，演员名和片名里的普通单词全被当成厂牌 ——
    /// 实测被认错的：
    ///   `LegalPorno 26 08 06 Kate Vixen`（演员叫 Kate Vixen）→ 塞进 Vixen
    ///   `GlowingDesire … Harder Faster Deeper` → 塞进 Deeper
    ///   `LoveHerFeet … Lick My Wifey Feet` → 塞进 Wifey
    ///   `Milflicious … MILFy Teacher` → 塞进 Milfy
    /// 结果就是「点某家的图标，下面出来的不是这家的片」。
    ///
    /// 返回：厂名 / `""`（开头明确是别家）/ `nil`（开头没写厂牌，认不出）
    /// 厂牌 / 日期解析的缓存。
    ///
    /// 这两条在「并片墙」时对四千多条各跑一遍，一跑就是 5 秒多全压在主线程上
    /// （自检里「并片墙（本地索引）5.4s」就是它）。同一个片名在整轮里会被反复问
    /// （并索引 / 重修片墙 / 官网海报换代），算过就别再算一遍。
    private static var studioMemo: [String: String?] = [:]
    private static let studioMemoLock = NSLock()

    static func studioLeading(_ title: String) -> String? {
        studioMemoLock.lock()
        if let hit = studioMemo[title] { studioMemoLock.unlock(); return hit }
        studioMemoLock.unlock()
        let v = studioLeadingUncached(title)
        studioMemoLock.lock()
        if studioMemo.count > 30000 { studioMemo.removeAll(keepingCapacity: true) }
        studioMemo[title] = v
        studioMemoLock.unlock()
        return v
    }

    /// 片名开头常见的「不是厂牌」的噪声段。
    ///
    /// 115 里那批中文合集 / 字幕组的文件名长这样：
    ///   `[中文字幕]Blackedraw.26.11.12.Scarlet.Skies.4k-C`
    ///   `【中字】Tushy.2020.05.11.…2160p`
    ///   `4K Blacked 19 08 03 …`
    /// 以前只认**第一段**，于是第一段是「中文字幕」「4K」时厂牌直接认不出：
    ///   · 官网官图匹配不上 → 「欧美TVB 中文合集」整区没封面（主因）
    ///   · 严格厂牌为空 → 片子进不了「欧美TVB」区
    ///   · 同一部片两个版本分不到同一个桶 → 区里重复
    /// 现在先跳过这些前缀噪声，再在开头几段里找厂牌。
    static let leadingNoise: Set<String> = [
        "中文字幕", "中字", "中英", "中英字幕", "简繁", "简繁字幕", "字幕", "中文", "双语",
        "双语字幕", "内嵌字幕", "外挂字幕", "高清", "超清", "无码", "破解", "无码破解",
        "无修", "uncensored", "leak", "leaked", "xxx", "x", "18",
        "4k", "2160p", "1080p", "720p", "uhd", "hdr", "hdr10", "dv", "sdr",
        "x264", "x265", "h264", "h265", "hevc", "avc", "aac", "mp4", "mkv", "avi", "wmv",
        "web", "webrip", "webdl", "bluray", "bdrip", "remux", "repack", "proper",
        "batch", "part", "cd1", "cd2", "v2", "v3", "fhd", "hd", "sd", "c",
    ]

    private static func isLeadingNoise(_ s: String) -> Bool {
        if s.isEmpty { return true }
        if leadingNoise.contains(s) { return true }
        // 「中文字幕」「简繁中字」「4K中字」这类组合段
        if s.count <= 8, s.contains("字幕") || s.contains("中字") || s.contains("中英") {
            return true
        }
        // 纯数字（年份 / 分辨率尾巴 / 序号）也不是厂牌
        if s.allSatisfy({ $0.isNumber }) { return true }
        return false
    }

    /// `blacked261112` 这种「厂牌 + 年月日连写」：厂牌名开头、后面全是数字。
    private static func aliasPrefixHit(_ s: String) -> String? {
        for (alias, name) in studioAliases
        where s.count > alias.count && s.hasPrefix(alias) {
            let rest = s.dropFirst(alias.count)
            if rest.allSatisfy({ $0.isNumber }) { return name }
        }
        return nil
    }

    private static func studioLeadingUncached(_ title: String) -> String? {
        let parts = title.split(whereSeparator: { " ._-—–·[]()【】/\\|,;:".contains($0) })
        guard !parts.isEmpty else { return nil }
        let segs = parts.prefix(8).map { flatLower(String($0)) }
        guard !segs.isEmpty else { return nil }

        // 跳过开头那串噪声（[中文字幕] / 4K / 2160p …），从第一个「像名字」的段开始试。
        var start = 0
        while start < segs.count && isLeadingNoise(segs[start]) { start += 1 }
        guard start < segs.count else { return nil }

        for i in start..<min(start + 3, segs.count) {
            let one = segs[i]
            guard !one.isEmpty, !isLeadingNoise(one) else { continue }
            // 「Blacked Raw」被拆成两段写的：把下一段拼上来看一眼
            var two = one
            if i + 1 < segs.count, segs[i + 1].count <= 6 { two += segs[i + 1] }
            // 明确不要的老规矩（Slayed / Vixen Plus）和别家厂牌，先判掉
            if foreignStudios.contains(where: { $0 == one || $0 == two }) { return "" }
            if foreignStudios.contains(where: { one.hasPrefix($0) || two.hasPrefix($0) }) { return "" }
            for (alias, name) in studioAliases where one == alias || two == alias { return name }
            // 厂牌和日期连写、中间没分隔符的（blacked261112）
            if let hit = aliasPrefixHit(one) { return hit }
            if let hit = aliasPrefixHit(two) { return hit }
        }
        return nil
    }

    /// 认厂牌，但把「认不出」和「明确是别家」分开：
    ///   · `nil`  —— 这段文字里一个厂牌词都没出现（片名没写厂牌，可以去看别的字段）
    ///   · `""`   —— 出现了，但属于别家（Brazzers / ExploitedTeens…），别再猜成 8 大厂
    ///   · 厂名   —— 认出来了
    static func studioVerdict(_ text: String) -> String? {
        let flat = flatLower(text)
        guard !flat.isEmpty else { return nil }
        if foreignStudios.contains(where: { flat.contains($0) }) { return "" }
        for (alias, name) in studioAliases where flat.contains(alias) { return name }
        return nil
    }

    static func flatLower(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for ch in s.lowercased() where ch.isLetter || ch.isNumber {
            out.append(ch)
        }
        return out
    }

    /// 有些站把磁力链写在文本 / JSON 里，属性里是 `&#x3D;` 这种 HTML 实体。
    /// 浏览器 DOM 取 href 会自动解，但兜底解码一次不吃亏——解码后不匹配的还能匹配上。
    static func unescapeHTML(_ s: String) -> String {
        guard s.contains("&#") || s.contains("&amp;") else { return s }
        var t = s
        let map = ["&#x3D;": "=", "&#61;": "=", "&#x26;": "&", "&#38;": "&",
                   "&amp;": "&", "&quot;": "\"", "&#39;": "'", "&#x2F;": "/",
                   "&#47;": "/", "&colon;": ":", "&#58;": ":"]
        for (k, v) in map { t = t.replacingOccurrences(of: k, with: v, options: .caseInsensitive) }
        return t
    }

    // MARK: - 日期

    /// 四位年份：`2024.05.12`
    static let date4RE = try! NSRegularExpression(
        pattern: "(20\\d{2})[.\\-_ ](\\d{2})[.\\-_ ](\\d{2})", options: [])

    /// 两位年份：欧美片名的标准写法其实是 `Blacked.24.12.29`（年份只写两位）。
    /// 这条是拿真实站点的 320 条磁力数据试出来的——只认四位年份时，157 部里有日期的
    /// 一部都认不出来。
    static let date2RE = try! NSRegularExpression(
        pattern: "(?<!\\d)(\\d{2})[.\\-_ ](\\d{2})[.\\-_ ](\\d{2})(?!\\d)", options: [])

    /// 日在前、年在后的写法：`XVideosRED 21 10 2026` / `AltErotic 05 11 2026`。
    ///
    /// 不认这一条的话，`21 10 2026` 会被上面那条两位年份的规则先吃掉前三个数，
    /// 认成 2021-10-20；认不出来时又会退到站上的收录日期 —— 这就是
    /// 「标题写着 11 月、点开其实是 10 月」的来源。必须在两位年份那条**之前**判。
    static let dateDayFirstRE = try! NSRegularExpression(
        pattern: "(?<!\\d)(\\d{2})[.\\-_ ](\\d{2})[.\\-_ ](20\\d{2})(?!\\d)", options: [])

    private static var dateMemo: [String: String] = [:]
    private static let dateMemoLock = NSLock()

    static func date(_ text: String) -> String {
        dateMemoLock.lock()
        if let hit = dateMemo[text] { dateMemoLock.unlock(); return hit }
        dateMemoLock.unlock()
        let v = dateUncached(text)
        dateMemoLock.lock()
        if dateMemo.count > 30000 { dateMemo.removeAll(keepingCapacity: true) }
        dateMemo[text] = v
        dateMemoLock.unlock()
        return v
    }

    private static func dateUncached(_ text: String) -> String {
        let ns = text as NSString
        let all = NSRange(location: 0, length: ns.length)
        if let m = date4RE.firstMatch(in: text, range: all), m.numberOfRanges >= 4 {
            let y = ns.substring(with: m.range(at: 1))
            let mo = ns.substring(with: m.range(at: 2))
            let d = ns.substring(with: m.range(at: 3))
            if validDate(mo, d) { return "\(y)-\(mo)-\(d)" }
        }
        if let m = dateDayFirstRE.firstMatch(in: text, range: all), m.numberOfRanges >= 4 {
            let d = ns.substring(with: m.range(at: 1))
            let mo = ns.substring(with: m.range(at: 2))
            let y = ns.substring(with: m.range(at: 3))
            if validDate(mo, d) { return "\(y)-\(mo)-\(d)" }
        }
        for m in date2RE.matches(in: text, range: all) where m.numberOfRanges >= 4 {
            let yy = Int(ns.substring(with: m.range(at: 1))) ?? 0
            let mo = ns.substring(with: m.range(at: 2))
            let d = ns.substring(with: m.range(at: 3))
            // 两位年份只认 10–35：再往外就是「1080.24.5」这种分辨率串，不是日期
            guard yy >= 10, yy <= 35, validDate(mo, d) else { continue }
            return String(format: "20%02d-%@-%@", yy, mo, d)
        }
        return ""
    }

    static func validDate(_ mo: String, _ d: String) -> Bool {
        guard let m = Int(mo), let dd = Int(d) else { return false }
        return m >= 1 && m <= 12 && dd >= 1 && dd <= 31
    }

    // MARK: - 片名

    static let sizeRE = try! NSRegularExpression(
        pattern: "(\\d+(?:\\.\\d+)?)\\s*(GB|GiB|MB|MiB|TB)", options: [.caseInsensitive])

    static func size(_ text: String) -> String {
        let ns = text as NSString
        guard let m = sizeRE.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges >= 3 else { return "" }
        return ns.substring(with: m.range(at: 0)).replacingOccurrences(of: "  ", with: " ")
    }

    /// 「1.5 GB」/「700.4MB」→ 字节。认不出来给 0（当作站上没给体积）。
    static func bytes(_ text: String) -> Int64 {
        let ns = text as NSString
        guard let m = sizeRE.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges >= 3,
              let num = Double(ns.substring(with: m.range(at: 1))), num > 0 else { return 0 }
        switch ns.substring(with: m.range(at: 2)).lowercased() {
        case "tb": return Int64(num * 1_099_511_627_776)
        case "gb", "gib": return Int64(num * 1_073_741_824)
        case "mb", "mib": return Int64(num * 1_048_576)
        default: return 0
        }
    }

    /// 真 4K 的体积下限。一部真正的 4K 片不可能只有五六百兆——
    /// 那种是拿 480p 的片子挂了个「4K」标签（站上分类页写着 2160p/UHD 也算不上数）。
    static let min4KBytes: Int64 = 1_500_000_000

    /// 片名/分类文字里明写着低清。
    static func saysLowQuality(_ text: String) -> Bool {
        let h = text.lowercased()
        for k in ["480p", "480i", "360p", "240p", "xvid", "dvdrip", "sdrip", "hdtv"] where h.contains(k) {
            return true
        }
        return false
    }

    /// 这条「4K」到底靠不靠得住：名字里写着低清的一律不信；
    /// 站上给了体积、又明显不够 4K 的也不信；没给体积就先算可信，下载完再用 115 报的真实分辨率核一遍。
    static func credible4K(_ h: MagnetHit, minBytes: Int64 = min4KBytes) -> Bool {
        guard h.is4K else { return false }
        if saysLowQuality(h.title) { return false }
        let b = bytes(h.sizeText)
        guard b > 0 else { return true }
        return b >= minBytes
    }

    /// 站点域名水印（`bitsearch.to` / `hhd800.com` 这类）
    static let domainRE = try! NSRegularExpression(
        pattern: "\\b[a-z0-9][a-z0-9-]{0,20}\\.(to|com|net|org|cc|la|me|sx|info|pw|tv)\\b",
        options: [.caseInsensitive])

    /// 洗片名：`dn=` 优先，其次页面上的那行文字。
    /// 洗掉的东西：站点水印（xxxclub.to / [XXXCLUB] / www.xxx.com@）、前后引号。
    static func cleanTitle(_ raw: String) -> String {
        var s = raw
        for sep in ["\u{0001}", "\n", "\t"] { s = s.replacingOccurrences(of: sep, with: " ") }
        // HTML 实体（页面文字兜底时会有）
        s = s.replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&quot;", with: "\"")
        // 站点水印：以 @ 收尾的那串
        // 站换域名之后，新域名的水印也得洗；旧的那几个留着，老标题照样要洗
        // 长串在前：先洗 xxxclub.to 再洗 xxxclub，不然会留个 ".to" 尾巴
        let watermarks = MagnetSites.hosts + ["xxxclub", "t66y", "sehuatang", "98t.la"]
        for w in watermarks { s = s.replacingOccurrences(of: w, with: " ", options: .caseInsensitive) }
        // 通用域名水印：`[bitsearch.to]`、`hhd800.com@` 这类，去掉整段
        // （真实数据里 `[bitsearch.to] Blacked.24.12.29...` 就是这种，不去掉片名前面挂一串站名）
        s = domainRE.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length),
                                             withTemplate: " ")
        if let at = s.range(of: "@", options: .backwards),
           s.distance(from: at.upperBound, to: s.endIndex) <= 3 {
            s.removeSubrange(at.lowerBound...)
        }
        s = s.replacingOccurrences(of: "[", with: " ").replacingOccurrences(of: "]", with: " ")
        var parts = s.split(whereSeparator: { $0 == " " || $0 == "\u{00a0}" }).map(String.init)
        // 结尾那些「种子 / 下载 / 4K」的杂词去掉，别把界面上的按钮字当片名
        let tailJunk: Set<String> = ["下载", "种子", "磁力", "详情", "download", "torrent", "magnet", "↓"]
        while let last = parts.last, tailJunk.contains(last.lowercased()) { parts.removeLast() }
        s = parts.joined(separator: " ")
        while s.contains("  ") { s = s.replacingOccurrences(of: "  ", with: " ") }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - 主入口

    /// 从网页内核返回的 `[[magnet, 行文字], ...]` 里拼出完整结果。
    /// 这条路径是抓取的唯一入口：JS 那侧已经把「magnet + 它所在那一行」配好对，
    /// 这里只做纯文本判断，不再碰 DOM。
    static func hits(fromJSPairs pairs: [[String]], page: String) -> [MagnetHit] {
        var out: [MagnetHit] = []
        var seen = Set<String>()
        for pair in pairs {
            guard pair.count >= 1 else { continue }
            let link = pair[0]
            let text = pair.count >= 2 ? pair[1] : ""
            guard let h = hit(link: link, text: text, page: page) else { continue }
            guard !seen.contains(h.infohash) else { continue }
            seen.insert(h.infohash)
            out.append(h)
        }
        return out
    }

    static func hit(link rawLink: String, text: String, page: String) -> MagnetHit? {
        // 有的站把链接写成 HTML 实体，先解一层再匹配
        let link = unescapeHTML(rawLink)
        let ns = link as NSString
        guard let m = magnetRE.firstMatch(in: link, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges >= 2 else { return nil }
        let rawHash = ns.substring(with: m.range(at: 1))
        guard let hash = infohash(rawHash) else { return nil }

        // 标题优先 dn=（种子自带的显示名，最准），没有就用页面上那行字
        var title = ""
        let magnet = link.trimmingCharacters(in: .whitespacesAndNewlines)
        if let dn = dnParam(magnet), !dn.isEmpty { title = dn }
        if title.isEmpty { title = text }
        title = cleanTitle(title)
        guard title.count >= 3 else { return nil }

        let q = quality(title)
        return MagnetHit(infohash: hash,
                         title: title,
                         magnet: magnet,
                         sizeText: size(text.isEmpty ? title : text),
                         studio: studio(title),
                         quality: q.label,
                         is4K: q.is4K,
                         date: date(title),
                         page: page)
    }

    static func dnParam(_ magnet: String) -> String? {
        guard let r = magnet.range(of: "dn=") else { return nil }
        let rest = magnet[r.upperBound...]
        let end = rest.firstIndex(where: { $0 == "&" }) ?? rest.endIndex
        let raw = String(rest[..<end]).replacingOccurrences(of: "+", with: " ")
        return raw.removingPercentEncoding ?? raw
    }

    // MARK: - 过滤

    /// 要不要这一条。厂牌必须在名单里；画质 4K 优先、1080 兜底（都能关）。
    static func accept(_ h: MagnetHit, studios: [String], allow4K: Bool, allow1080: Bool,
                       minBytes4K: Int64 = 0) -> Bool {
        guard !h.studio.isEmpty else { return false }
        guard studios.contains(h.studio) else { return false }
        if h.is4K {
            guard allow4K else { return false }
            // 0 = 不设门（别的调用点照旧只看标签）
            if minBytes4K > 0 { return credible4K(h, minBytes: minBytes4K) }
            return true
        }
        if h.quality == "1080P" { return allow1080 }
        return false
    }

    /// 一部片只留一个种子：同片不同画质时 4K 优先，其次体积大的（通常码率高）。
    static func dedupeByTitle(_ list: [MagnetHit]) -> [MagnetHit] {
        var byKey: [String: MagnetHit] = [:]
        for h in list {
            let key = flatLower(cleanTitle(h.title)).prefix(48).description
            if let old = byKey[key] {
                if rank(h) > rank(old) { byKey[key] = h }
            } else {
                byKey[key] = h
            }
        }
        return Array(byKey.values)
    }

    private static func rank(_ h: MagnetHit) -> Int {
        var r = 0
        // 标着 4K、体积却不像 4K 的（几百兆的 90 分钟片），别让它挤掉真的好种子：
        // 只给 60 分，排在「真 4K」后面，也排在体积正常的 1080 后面看体积说话。
        if h.is4K && credible4K(h) { r += 100 }
        else if h.is4K { r += 60 }
        else if h.quality == "1080P" { r += 50 }
        r += min(30, h.sizeText.count)
        // 同一部片有好几个种子时，体积大的通常才是真高清
        let gb = bytes(h.sizeText) / 1_073_741_824
        r += Int(min(40, gb * 4))
        // 同片同画质时，明显更小的那个就是转码/压缩版，往下压
        if gb > 0 && gb < 2 { r -= 10 }
        return r
    }

    // MARK: - 人名（演员）匹配

    /// 名字归一：大小写、空格、点、连字符、逗号全不算区别。
    /// `Jessi Rae` / `jessi.rae` / `JessiRae` / `JESSI-RAE` 都会归一成 `jessirae`。
    static func nameKey(_ raw: String) -> String {
        var out = ""
        for ch in raw.lowercased() where ch.isLetter || ch.isNumber { out.append(ch) }
        return out
    }

    /// 这个词到底是不是在找人（演员名），而不是厂牌 / 画质 / 番号。
    ///
    /// 站上的搜索是「标题里出现这些词就给你」，所以搜 `jessirae` 会连
    /// 「Jessi Rae 的朋友们」「Rae 出演的另一部」一起倒出来 —— 只有本地再核一遍名字，
    /// 才能把「不是她的片」挡在外面。
    static func looksLikeName(_ raw: String) -> Bool {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return false }
        let low = s.lowercased()
        // 画质 / 格式 / 站点词：一眼不是人名
        let banned: Set<String> = ["2160p", "1080p", "720p", "480p", "4k", "uhd",
                                   "mp4", "mkv", "avi", "wmv", "xxx", "torrent",
                                   "magnet", "http", "https", "www", "com"]
        if banned.contains(low) { return false }
        if low.hasPrefix("magnet:") || low.contains("://") { return false }
        // 厂牌名不当人名（Blacked / Vixen / Tushy …）：那是「按厂找片」，不是「按人找片」
        if !studio(low).isEmpty { return false }
        let key = nameKey(s)
        if key.count < 5 || key.count > 24 { return false }
        let words = s.split(whereSeparator: { !$0.isLetter }).count
        // 两个词以上 = 典型姓名；一个词要够长（≥6）才当人名，短词（milf / anal）不当
        return words >= 2 || key.count >= 6
    }

    /// 这个名字是不是就是这位演员。
    ///
    /// 判定顺序：演员表里写着（最硬）→ 标题归一后包含这个名字。
    /// 因为两边都做了归一，`Jessi Rae` 能认 `Jessi.Rae`、`jessi-rae`、`JessiRae`。
    static func nameMatches(query: String, title: String, cast: [String]) -> Bool {
        let key = nameKey(query)
        guard key.count >= 5 else { return false }
        for c in cast where nameKey(c) == key { return true }
        if nameKey(title).contains(key) { return true }
        // 演员表里可能是「Jessi Rae & Someone」，按归一包含再兜一道
        for c in cast {
            let ck = nameKey(c)
            if ck.count >= key.count, ck.contains(key) { return true }
        }
        return false
    }

    /// 同一个人名在站上的几种写法。站内搜索是「所有词都要出现」，
    /// 所以 `Jessi Rae` 和 `Jessi.Rae` 常常出的是两批不同的片子，得都问一遍。
    static func nameVariants(_ raw: String, known: String? = nil) -> [String] {
        var out: [String] = []
        func add(_ s: String) {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { return }
            if !out.contains(where: { $0.lowercased() == t.lowercased() }) { out.append(t) }
        }
        add(raw)
        if let k = known, !k.isEmpty { add(k) }
        if raw.contains(" ") {
            add(raw.replacingOccurrences(of: " ", with: "."))
        } else if let k = known, k.contains(" ") {
            // 用户连写成 `jessirae`、站上是 `Jessi Rae`：再把连写的写法补一个，
            // 有些站的片名里就是 `JessiRae` 一个词
            add(k.replacingOccurrences(of: " ", with: ""))
        }
        return Array(out.prefix(3))
    }

    /// 搜索词：厂牌名 + 画质词。站上搜索框基本都吃这个。
    static func queries(for studio: String) -> [String] {
        // 这类索引站的搜索是「所有词都得出现」。多塞一个 4K 反而可能一条都不出
        // ——片名里写的是 2160p / UHD，不是 4K。所以纯厂名放第一位，带分隔符的写法兜底。
        var list = [studio]
        if studio.contains(" ") {
            list.append(studio.replacingOccurrences(of: " ", with: "."))
        }
        list.append("\(studio) 2160p")
        return list
    }
}

// MARK: - 抓取

/// BT 索引站的走法差得远，这一层负责「知道该点哪儿」。
///
/// 以这个站为例（结构是从它自己的页面上读出来的，不是猜的）：
/// - 搜索 `/torrents/search/<分类>/<词>`，分类 0=480p 1=720p 2=1080p 4=2160p/4K
/// - 也能 `/torrents/browse/4/<词>?order=desc&sort=uploaded` 直接按上传时间倒序
/// - **列表页上没有磁力链**，只有 `/torrents/details/<id>` 链接；磁力在详情页里
/// 所以抓取分两段：列表页先拿条目，本地筛过之后再逐条开详情页取磁力。
/// 好处是不用把整页几十条详情都点一遍，只点真想要的。
struct MagnetSiteProfile {

    /// 站点显示名（状态行里给人看）
    var name: String
    /// 搜索页模板，按顺序试，第一个出条目的就定下来
    var templates: [String]
    /// 列表页是不是只给详情链接（磁力要进详情页拿）
    var needsDetail: Bool

    /// 通用兜底：老式站列表页直接挂磁力链
    static let generic = MagnetSiteProfile(name: "通用", templates: [
        "{base}/search/{q}/1/",
        "{base}/search/{q}",
        "{base}/search?q={q}",
        "{base}/?s={q}",
        "{base}/torrents.php?search={q}",
        "{base}/browse?q={q}",
        "{base}/search/{q}/0/",
        "{base}/index.php?q={q}",
    ], needsDetail: false)

    /// 这类站（XXXCLUB 那一套）：4K 分类 + 按上传时间倒序 = 直接就是最新 4K 片
    static let torrentsStyle = MagnetSiteProfile(name: "磁力索引站", templates: [
        // 全部高清分类 + 按上传时间倒序：一次搜索就同时覆盖 4K 和 1080，
        // 画质在本地按设置筛，不用为 1080 再搜一遍。
        "{base}/torrents/browse/0,1,2,3,4/{q}?order=desc&sort=uploaded",
        "{base}/torrents/browse/4/{q}?order=desc&sort=uploaded",
        "{base}/torrents/search/0/{q}",
        "{base}/torrents/search/4/{q}",
        "{base}/torrents/search?q={q}",
    ], needsDetail: true)

    /// 从上次存下的模板反推该用哪套走法（不用每次重新认站）
    static func from(template: String) -> MagnetSiteProfile {
        if template.contains("/torrents/") {
            return MagnetSiteProfile(name: torrentsStyle.name,
                                     templates: [template],
                                     needsDetail: true)
        }
        return MagnetSiteProfile(name: generic.name, templates: [template], needsDetail: false)
    }
}

/// 列表页里的一条：详情页地址 + 标题
private struct ListEntry {
    var href: String
    var title: String
}

/// 记下每次导航真实返回的 HTTP 状态码和网络错误。
///
/// 为什么必须有这一层：站挂了的时候，网页内核交回来的是个空页面 —— 标题空、正文空，
/// 跟「被挡了」「域名没了」长得一模一样，体检报告只能写「标题（空）」。
/// 其实站那边回的是 502 / 520 纯文本错误页，只有状态码能把三种情况分开：
/// 5xx = 站那边故障（等它修）、403/503 + 挑战页 = 被挡、拿不到状态 = 根本没连上。
@MainActor
private final class CrawlNavWatcher: NSObject, WKNavigationDelegate {
    var status: Int?
    var failure: String?
    var finalURL: String?
    /// 页面最后真的停在哪个地址（didFinish 那一刻）
    private(set) var documentURL: String?

    /// 这一趟是哪个导航。换页时 stopLoading 会把上一趟掐掉，内核回一个 -999，
    /// 那个回调属于上一趟，不能记到这一页头上（以前就是这么串的：
    /// 报告里每一行都「没连上（-999）」，其实是上一页被自己停掉）。
    private var current: WKNavigation?
    private var expectHost = ""
    /// 这一趟加载完了
    private(set) var finished = false
    /// 这一趟真的开始渲染了（内核报 didCommit）。
    /// 只有它变成 true，页面上读到的东西才是「这一页」的，不是上一页的。
    private(set) var committed = false
    /// 这一趟是真失败（被取消不算）
    private(set) var hardFailed = false
    private var failureWasCancel = false

    /// 开始一趟新的导航，之后只认这一趟的回调。
    func arm(_ navigation: WKNavigation?, host: String?) {
        current = navigation
        expectHost = SiteChallenge.base(host ?? "")
        status = nil
        failure = nil
        finalURL = nil
        documentURL = nil
        finished = false
        committed = false
        hardFailed = false
        failureWasCancel = false
    }

    /// 页面已经读到内容了，把「被取消」这种假失败擦掉，别写进报告。
    func clearCancel() {
        guard failureWasCancel else { return }
        failure = nil
        failureWasCancel = false
    }

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if let r = navigationResponse.response as? HTTPURLResponse {
            status = r.statusCode
            finalURL = r.url?.absoluteString
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        // 这一页开始出内容了。换页时上一趟的 didCommit 早发生过了，
        // 这里按导航身份认，只认这一趟。
        if navigation === current { committed = true }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        documentURL = webView.url?.absoluteString
        if navigation === current {
            finished = true
            return
        }
        // 站点自己又跳了一层（JS 重定向 / meta refresh），内核会换一个新的导航对象。
        // 只要还停在这个站上，就照样算这一趟加载完了。
        if let d = documentURL, !expectHost.isEmpty,
           SiteChallenge.base(URL(string: d)?.host ?? "") == expectHost {
            finished = true
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        note(error, navigation)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        note(error, navigation)
    }

    private func note(_ error: Error, _ navigation: WKNavigation?) {
        guard navigation === current else { return }
        let e = error as NSError
        failure = e.localizedDescription
        // -999 ＝ 被我们自己停掉；102 ＝ 被站点自己的跳转打断。都不算这一页打不开。
        failureWasCancel = (e.code == NSURLErrorCancelled || e.code == 102)
        if !failureWasCancel { hardFailed = true }
    }
}

/// 在 App 自己的网页内核里打开站点搜索页，把磁力链捞回来。
///
/// 为什么必须在网页内核里做：这类站挂在 Cloudflare 后面，机房 IP / 直连拿到的
/// 是一张挑战页；网页内核是真实浏览器指纹，能过，而且用的是你自己的出口 IP。
@MainActor
final class MagnetCrawler {

    private var web: WKWebView?
    private let nav = CrawlNavWatcher()
    private var deadline = Date()
    /// 这一趟 load 要去的是哪个站（体检报告里用来判断「被领到别处去了」）
    private var navHost: String?
    private(set) var note = ""
    /// 这一趟每打开一个页面，页面本身到底长什么样（标题、有没有条目、是不是错误页）。
    ///
    /// 以前抓不到就只回一句「站点没给片」，域名换了 / 被挡了 / 站挂了三种情况长得一模一样，
    /// 用户和我都只能猜。现在每开一页记一行，抓空的时候原样摆出来。
    private(set) var pageNotes: [String] = []
    /// 状态回调（界面状态行用）
    var onPhase: (@MainActor (String) -> Void)?

    /// 这一趟有没有撞上人机验证页
    private(set) var hitChallenge = false

    /// 详情页取磁力这一趟的账（体检报告用）。
    /// 「磁力 0」到底是页面没打开、页面里根本没有 btih、还是磁力藏在脚本/按钮后面，
    /// 只有这几个数能把它们分开 —— 不然每轮都只能猜「是不是站改版了」。
    private var dgTried = 0
    private var dgFound = 0
    private var dgNoMag = 0
    private var dgChallenge = 0
    private var dgBytes = 0
    private var dgBtih = 0
    private var dgHow: [String: Int] = [:]
    private var dgSample = ""

    /// 和可见验证页同一份 UA（cf_clearance 绑 UA，两边不一致等于没过）
    private static let ua = SiteChallenge.ua

    private func say(_ s: String) {
        note = s
        onPhase?(s)
    }

    // MARK: 探测

    /// 试搜索路径：第一个能出条目的就记住。只开极少数详情页，避免一上手就慢。
    func probe(base rawBase: String, query: String,
               budget: Double) async -> (ok: Bool, template: String, hits: [MagnetHit], note: String) {
        deadline = Date().addingTimeInterval(max(20, budget))
        hitChallenge = false
        defer { close() }
        guard let base = Self.normalizeBase(rawBase) else {
            return (false, "", [], "站点地址不对（要 http:// 或 https:// 开头）")
        }
        say("打开 \(base.host ?? "") …")
        guard await openHome(base) else {
            return (false, "", [], "站打不开（可能被挡 / 域名不对 / 网络不通）")
        }

        let style = await detectStyle(base: base)
        say(style ? "认出来了：磁力索引站，试搜索路径…" : "试搜索路径…")

        for t in (style ? MagnetSiteProfile.torrentsStyle.templates : MagnetSiteProfile.generic.templates) {
            guard Date() < deadline else { break }
            guard let url = Self.searchURL(template: t, base: base, query: query) else { continue }
            guard await load(url, timeout: step(16)) else { continue }

            // 一：列表页直接给磁力
            let pairs = await grabMagents()
            if !pairs.isEmpty {
                let hits = MagnetParse.hits(fromJSPairs: pairs, page: url.absoluteString)
                if !hits.isEmpty {
                    say("通了（列表页直给磁力）")
                    return (true, t, hits, "")
                }
            }

            // 二：列表页只给详情页链接 → 挑最多 3 条进详情页看有没有磁力
            let entries = await grabEntries()
            if !entries.isEmpty {
                say("列表页有 \(entries.count) 条，进详情页取磁力…")
                var got: [MagnetHit] = []
                for e in entries.prefix(3) {
                    guard Date() < deadline else { break }
                    if let h = await detailHit(entry: e, base: base) { got.append(h) }
                    if got.count >= 2 { break }
                }
                if !got.isEmpty {
                    say("通了（详情页里取到磁力）")
                    return (true, t, got, "")
                }
            }
        }
        say("")
        return (false, "", [], "这个站没给出磁力：列表页没条目，或详情页里没有磁力链接")
    }

    // MARK: 正式抓取

    /// 用一个已验证的模板搜一次。`studios` 用来在本地预筛，只有真想要的条目才进详情页。
    /// `nameQuery` 非空时按演员名预筛（站内搜索是模糊匹配，不筛就会把别人的片一起捞回来）。
    func search(base rawBase: String, template: String, query: String,
                studios: [String], allow4K: Bool, allow1080: Bool,
                maxDetail: Int, budget: Double, nameQuery: String = "") async -> [MagnetHit] {
        deadline = Date().addingTimeInterval(max(15, budget))
        hitChallenge = false
        defer { close() }
        guard let base = Self.normalizeBase(rawBase) else { return [] }
        guard let url = Self.searchURL(template: template, base: base, query: query) else { return [] }
        guard await load(url, timeout: step(16)) else { return [] }

        // 列表页直接给磁力
        let pairs = await grabMagents()
        if !pairs.isEmpty {
            let hits = MagnetParse.hits(fromJSPairs: pairs, page: url.absoluteString)
            if !hits.isEmpty { return hits }
        }

        let entries = await grabEntries()
        guard !entries.isEmpty else { return [] }

        let nameKey = MagnetParse.nameKey(nameQuery)
        let nameMode = nameKey.count >= 5

        // 本地预筛：标题里认得出厂牌、画质对得上，才值得开详情页。
        // 这一步能把 50 条列表压到几条，省掉几十次页面加载。
        var picked: [ListEntry] = []
        for e in entries {
            if nameMode, !MagnetParse.nameKey(e.title).contains(nameKey) { continue }
            if !studios.isEmpty {
                let s = MagnetParse.studio(e.title)
                guard !s.isEmpty, studios.contains(s) else { continue }
            }
            let q = MagnetParse.quality(e.title)
            if q.label.isEmpty { picked.append(e); continue }        // 标题没写画质：4K 分类里来的，留着
            if q.is4K && allow4K { picked.append(e); continue }
            if q.label == "1080P" && allow1080 { picked.append(e); continue }
        }
        // 兜底：标题都认不出厂牌时，交给后面按磁力名再判。
        // 但「找人」这条不能兜底 —— 一兜就把别人的片全放进来（这版要修的就是这个）。
        if picked.isEmpty, !nameMode { picked = entries }

        var out: [MagnetHit] = []
        var seen = Set<String>()
        for e in picked.prefix(max(1, maxDetail)) {
            guard Date() < deadline else { break }
            guard let h = await detailHit(entry: e, base: base) else { continue }
            guard !seen.contains(h.infohash) else { continue }
            seen.insert(h.infohash)
            out.append(h)
        }
        return out
    }

    // MARK: 按关键词翻页搜（找人用）

    /// 翻页搜索的一批结果。
    struct PagedOutcome {
        /// 这一批真正收下的条目
        var hits: [MagnetHit] = []
        /// 列表页上一共看到多少条（不限名字）
        var seen = 0
        /// 其中标题/演员表里就是这个人的多少条
        var named = 0
        /// 下一页地址（空 = 到底了，或者这个站不认翻页）
        var next: String? = nil
        /// 出问题时的一句话（给状态行看）
        var note = ""
    }

    /// 按关键词翻页搜，并且（`nameQuery` 非空时）只收「标题/演员表对得上这个名字」的条目。
    ///
    /// 为什么必须自己翻页：站内搜索一页只给几十条，而且排序是「相关度」不是「同一个人」，
    /// 一个演员的作品常常散在好几页里。只抓一页就会变成「搜一个人只出几部」。
    ///
    /// `startURL` 给上时从那一页接着翻（界面上的「再搜几页」）。
    func searchPages(base rawBase: String, template: String, queries: [String],
                     nameQuery: String = "", startURL: String? = nil,
                     pages: Int, detailPerPage: Int, maxDetail: Int,
                     budget: Double) async -> PagedOutcome {
        deadline = Date().addingTimeInterval(max(25, budget))
        hitChallenge = false
        defer { close() }
        var out = PagedOutcome()
        guard let base = Self.normalizeBase(rawBase) else { out.note = "站点地址看不懂"; return out }

        let nameKey = MagnetParse.nameKey(nameQuery)
        let nameMode = nameKey.count >= 5

        var queue: [URL] = []
        if let s = startURL, let u = URL(string: s) {
            queue = [u]
        } else {
            for q in queries {
                if let u = Self.searchURL(template: template, base: base, query: q) { queue.append(u) }
            }
        }
        guard !queue.isEmpty else { out.note = "搜索地址拼不出来"; return out }

        var visited = Set<String>()
        var seenHash = Set<String>()
        var totalDetail = 0
        // 跨页共用：站上不认翻页时，第二页会拿到同一批条目 —— 这时候不能再为同一部开一次详情页
        var openedKeys = Set<String>()
        var countedKeys = Set<String>()

        while !queue.isEmpty, out.hits.count < maxDetail {
            var current = queue.removeFirst()
            var pageNo = 1
            while pageNo <= max(1, pages), out.hits.count < maxDetail {
                guard Date() < deadline else { out.note = "时间到，先给你这一批"; break }
                let cur = current.absoluteString
                if visited.contains(cur) { break }
                visited.insert(cur)
                say("第 \(pageNo) 页…")
                guard await load(current, timeout: step(18)) else {
                    out.note = "这一页没打开（挑战页 / 超时）"
                    break
                }

                // A. 列表页自己就挂磁力链的站：省掉详情页那一趟
                let pairs = await grabMagents()
                let direct = pairs.isEmpty ? [] : MagnetParse.hits(fromJSPairs: pairs, page: cur)
                if !direct.isEmpty {
                    for h in direct {
                        let ek = String(MagnetParse.flatLower(h.title).prefix(52))
                        if countedKeys.insert(ek).inserted { out.seen += 1 }
                        if nameMode,
                           !MagnetParse.nameMatches(query: nameQuery, title: h.title, cast: h.cast) { continue }
                        out.named += 1
                        if seenHash.insert(h.infohash).inserted { out.hits.append(h) }
                        if out.hits.count >= maxDetail { break }
                    }
                } else {
                    // B. 只有详情页才有磁力：先在列表页按名字筛，再逐个点进去
                    let entries = await grabEntries()
                    var picked: [ListEntry] = []
                    for e in entries {
                        let ek = String(MagnetParse.flatLower(e.title).prefix(52))
                        if countedKeys.insert(ek).inserted { out.seen += 1 }
                        if nameMode, !MagnetParse.nameKey(e.title).contains(nameKey) { continue }
                        picked.append(e)
                    }
                    if !nameMode { picked = entries }
                    if nameMode { out.named += picked.count }

                    var opened = 0
                    for e in picked {
                        guard Date() < deadline else { break }
                        if opened >= detailPerPage || totalDetail >= maxDetail * 3 { break }
                        // 同一部片的几个种子先在列表层并掉，别为同一个东西开三次详情页
                        let key = String(MagnetParse.flatLower(e.title).prefix(52))
                        if openedKeys.contains(key) { continue }
                        openedKeys.insert(key)
                        opened += 1
                        guard let h = await detailHit(entry: e, base: base) else { continue }
                        totalDetail += 1
                        // 详情页上有演员表：最后再核一次（列表页标题可能只截了半截）
                        if nameMode,
                           !MagnetParse.nameMatches(query: nameQuery, title: h.title, cast: h.cast) { continue }
                        if seenHash.insert(h.infohash).inserted { out.hits.append(h) }
                        if out.hits.count >= maxDetail { break }
                    }
                }

                if out.hits.count >= maxDetail { break }
                guard let next = await nextPageURL(current: current, page: pageNo + 1) else { break }
                if next.absoluteString == cur { break }
                out.next = next.absoluteString
                current = next
                pageNo += 1
            }
            // 续翻模式只做一页（下一页地址会重新存回去）
            if startURL != nil { break }
        }
        return out
    }

    /// 当前列表页的「下一页」地址。先认页面上的翻页链接，找不到就按老式 `?page=N` 兜一道。
    private func nextPageURL(current: URL, page: Int) async -> URL? {
        let js = """
        (function(){
          var cand='';
          var a=document.querySelector('a[rel="next"]')||document.querySelector('link[rel="next"]');
          if(a) cand=a.href||a.getAttribute('href')||'';
          if(!cand){
            var as=document.querySelectorAll('a[href]');
            for(var i=0;i<as.length;i++){
              var t=(as[i].textContent||'').replace(/\\s+/g,'').toLowerCase();
              if(t==='next'||t==='next>'||t==='>'||t==='›'||t==='»'||t==='下一页'||t==='下页'
                 ||t==='nextpage'||t==='older'){
                cand=as[i].getAttribute('href')||'';
                if(cand) break;
              }
            }
          }
          if(!cand) return '';
          try { return new URL(cand, location.href).href } catch(e){ return '' }
        })()
        """
        if let s = await jsString(js, timeout: 6), s.lowercased().hasPrefix("http") {
            // 有些站的「下一页」指到最后一页，第一页就看得到；只认比当前页码大的
            if let u = URL(string: s) { return u }
        }
        guard var comps = URLComponents(url: current, resolvingAgainstBaseURL: false) else { return nil }
        var items = comps.queryItems ?? []
        if let i = items.firstIndex(where: { $0.name.lowercased() == "page" }) {
            items[i] = URLQueryItem(name: items[i].name, value: "\(page)")
        } else {
            items.append(URLQueryItem(name: "page", value: "\(page)"))
        }
        comps.queryItems = items
        return comps.url
    }

    // MARK: 按分类翻页（专区用）

    /// 把当前页面读成一行：标题、有几条详情链接、几条磁力、页面是不是错误页/验证页。
    ///
    /// 只读页面自己写的东西，不猜：错误页会写着「error code: 520」，
    /// Cloudflare 挑战页写着「Just a moment」，停了域名的页会写「domain ... for sale」。
    /// 当前页里第一条详情链接。
    ///
    /// 体检必须进一次详情页才数得到磁力：本站列表页上一条磁力都不挂，
    /// 只在列表页数，永远显示「磁力 0」，看着像站废了，其实只是数错了地方。
    private func firstDetailURL() async -> URL? {
        let js = """
        (function(){
          var a=document.querySelector('a[href*="/torrents/details/"]')||document.querySelector('a[href*="details"]');
          if(!a) return '';
          try { return new URL(a.getAttribute('href'), location.href).href } catch(e){ return '' }
        })()
        """
        guard let s = await jsString(js, timeout: 6), s.lowercased().hasPrefix("http"),
              let u = URL(string: s) else { return nil }
        return u
    }

    private func snapshot(withLead: Bool = true) async -> String {
        let js = """
        (function(){
          var t=(document.title||'').replace(/\\s+/g,' ').trim();
          var b=document.body?document.body.innerText.replace(/\\s+/g,' ').trim():'';
          var n=document.querySelectorAll('a[href*="/torrents/details/"]').length;
          var m=document.querySelectorAll('a[href^="magnet:"]').length;
          var g=document.querySelectorAll('a[href*="details"],a[href*="torrent"],a[href*="/t/"],a[href$=".html"]').length;
          var h='';try{h=String(location.href||'')}catch(e){}
          // 磁力到底有没有：有的站不写成 <a>，只在源码里留一串 magnet:?xt=urn:btih:
          // 列表页本来就不挂磁力，所以这一项只在详情页上才有意义
          var src='';try{src=String(document.documentElement.outerHTML||'')}catch(e){}
          var sm=(src.match(/magnet:\\?xt=urn:btih:[a-zA-Z0-9]{32,40}/g)||[]).length;
          var th=(src.match(/[a-fA-F0-9]{40}/g)||[]).length;
          return JSON.stringify([t,b.slice(0,150),n,m,g,h,sm,th]);
        })()
        """
        guard let raw = await jsString(js, timeout: 8),
              let d = raw.data(using: .utf8),
              let a = (try? JSONSerialization.jsonObject(with: d)) as? [Any] else {
            return withLead ? "页面读不出内容" : ""
        }
        let title = (a.count > 0 ? (a[0] as? String) ?? "" : "")
        let body = (a.count > 1 ? (a[1] as? String) ?? "" : "")
        let links = (a.count > 2 ? ((a[2] as? NSNumber)?.intValue ?? 0) : 0)
        let mags = (a.count > 3 ? ((a[3] as? NSNumber)?.intValue ?? 0) : 0)
        let loose = (a.count > 4 ? ((a[4] as? NSNumber)?.intValue ?? 0) : 0)
        let href = (a.count > 5 ? (a[5] as? String) ?? "" : "")
        let srcMags = (a.count > 6 ? ((a[6] as? NSNumber)?.intValue ?? 0) : 0)
        var s = ""
        // 先报状态码：站挂了自己回 5xx 的时候，页面是空的，只有这一行说得清是谁的问题。
        if withLead {
            if let st = nav.status {
                s += "HTTP \(st)"
                if st >= 500 {
                    s += " · 源站故障（站点自己挂了，不是你的网络、也不是被挡）"
                } else if st == 403 || st == 429 {
                    s += " · 被挡（机房 IP / 地区限制，换网络再试）"
                }
                s += " · "
            } else if let f = nav.failure, !f.isEmpty {
                s += "没连上（\(String(f.prefix(34)))） · "
            }
        }
        s += "标题「\(title.isEmpty ? "(空)" : String(title.prefix(40)))」· 详情链接 \(links) 条 · 磁力 \(mags) · 疑似条目 \(loose)"
        // 列表页天生不挂磁力（本站的磁力在详情页里），所以「磁力 0」在列表页上是正常的，
        // 不能当成「站上没有磁力」。详情页上再报一次，才是真正能判断的那一行。
        if links == 0 && srcMags > 0 {
            s += " · 源码里有 \(srcMags) 条磁力"
        }
        // 实际停的地址和要的不一样（被领到别的站/别的页面），照实写出来
        if withLead, !href.isEmpty, let h = URL(string: href)?.host, let want = navHost,
           SiteChallenge.base(h) != SiteChallenge.base(want) {
            s += " · 实际停在「\(SiteChallenge.base(h))」"
        }
        let low = body.lowercased()
        if let r = body.range(of: "error code", options: .caseInsensitive) {
            s += " · 页面写着「\(String(body[r.lowerBound...]).prefix(22))」"
        } else if low.contains("just a moment") || body.contains("请稍候")
                    || low.contains("checking your browser") || low.contains("cf-chl") {
            s += " · 卡在验证页，点顶上「过验证」过一次再来"
        } else if links == 0, mags == 0, !body.isEmpty {
            s += " · 页面正文「\(String(body.prefix(40)))」"
        } else if links == 0, mags == 0, (nav.status ?? 200) >= 400 {
            s += " · 错误页没有正文（站点把状态码丢回来就断了）"
        }
        return s
    }

    /// 站点体检：不抓片，只把首页和两个列表页各打开一次，看它们到底给什么。
    ///
    /// 「片墙只有三部」这种问题，九成是站那边变了（域名换了 / 挡了机房 / 站挂了）。
    /// 跑一次这个就能分清是哪一种，不用来回猜。
    func inspect(base rawBase: String, paths: [String], budget: Double) async -> [String] {
        deadline = Date().addingTimeInterval(max(25, budget))
        hitChallenge = false
        defer { close() }
        guard let base = Self.normalizeBase(rawBase) else { return ["地址看不懂：\(rawBase)"] }
        var out: [String] = []
        say("打开 \(base.host ?? "") 首页…")
        guard await load(base, timeout: step(22)) else {
            if hitChallenge {
                return ["首页停在人机验证页 · 点顶上「过验证」过一次再来"]
            }
            let why = nav.failure.map { "（\(String($0.prefix(30)))）" } ?? ""
            return ["首页没打开（超时 / 被挡 / 域名没解析）\(why)"]
        }
        // 5xx 有时候只是那一下的后端抖动：等两秒再来一次，还是 5xx 才是真挂了。
        if let st = nav.status, st >= 500, Date() < deadline {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            _ = await load(base, timeout: step(16))
        }
        say("读首页…")
        out.append("首页：" + (await snapshot()))
        var detailProbed = false
        for path in paths.prefix(2) {
            guard Date() < deadline else { break }
            guard let url = URL(string: path, relativeTo: base)?.absoluteURL else { continue }
            say("打开列表 \(path)…")
            if await load(url, timeout: step(18)) {
                out.append("列表 \(path)：" + (await snapshot()))
                // 列表页看着「磁力 0」是正常的：真磁力在详情页里。进一条看看，才说得清是不是站变了。
                if !detailProbed, let d = await firstDetailURL(), Date() < deadline {
                    detailProbed = true
                    say("打开一条详情页…")
                    if await load(d, timeout: step(18)) {
                        out.append("详情页 \(d.path)：" + (await snapshot()))
                    } else {
                        out.append("详情页 \(d.path)：没打开（超时 / 被挡 / 那条片子被删了）")
                    }
                }
            } else {
                // 没打开也别只留一句「没打开」：能读到什么就读什么出来
                var line = "列表 \(path)：没打开"
                if hitChallenge {
                    line += " · 停在人机验证页，点顶上「过验证」过一次再来"
                } else if let f = nav.failure, !f.isEmpty {
                    line += "（\(String(f.prefix(30)))）"
                }
                let extra = await snapshot(withLead: false)
                if !extra.isEmpty { line += " · " + extra }
                out.append(line)
            }
        }
        return out
    }

    /// 直接翻某个分类的列表页，不按关键词搜。
    ///
    /// 「XXXClub 专区」要的是「站上 4K 最新的这一批」，不是「搜某个厂牌的结果」，
    /// 所以走这条：加载 `/torrents/browse/{分类}` → 逐条进详情页取磁力和封面。
    /// 列表页本身就把磁力挂在页面上的站（少数）就省掉详情页那一趟。
    func browse(base rawBase: String, paths: [String], maxDetail: Int,
                budget: Double, perPath: Int = 0) async -> [MagnetHit] {
        deadline = Date().addingTimeInterval(max(25, budget))
        hitChallenge = false
        defer { close() }
        guard let base = Self.normalizeBase(rawBase) else { return [] }
        say("打开 \(base.host ?? "") …")
        guard await openHome(base) else {
            if hitChallenge {
                pageNotes.append("首页停在人机验证页 · 要过一次验证（顶上「过验证」）")
            } else {
                let why = nav.failure.map { "（\(String($0.prefix(30)))）" } ?? ""
                pageNotes.append("首页没打开（超时 / 被挡 / 域名没解析）\(why)")
            }
            return []
        }

        var out: [MagnetHit] = []
        var seen = Set<String>()
        /// 详情页这一趟的账：试了几条、几条真没磁力。
        /// 抓空的时候，这几个数一比就知道是「站改结构、详情页没磁力」还是「详情页压根没打开」。
        var detailTried = 0
        var detailNoMag = 0

        for path in paths {
            guard Date() < deadline else { break }
            guard let url = URL(string: path, relativeTo: base)?.absoluteURL else { continue }
            say("翻列表：\(path)…")
            let opened = await load(url, timeout: step(18))
            var line = "列表 \(path)："
            if !opened {
                if hitChallenge {
                    line += "停在人机验证页 · "
                } else if let f = nav.failure, !f.isEmpty {
                    line += "没打开（\(String(f.prefix(30)))）· "
                }
            }
            line += await snapshot(withLead: opened)
            pageNotes.append(line)
            guard opened else { continue }

            // 一：列表页直接给磁力
            let pairs = await grabMagents()
            if !pairs.isEmpty {
                for h in MagnetParse.hits(fromJSPairs: pairs, page: url.absoluteString)
                where !seen.contains(h.infohash) {
                    seen.insert(h.infohash)
                    out.append(h)
                }
                if out.count >= maxDetail { break }
            }

            // 二：列表页只给详情页链接 → 一条条进详情页取
            let entries = await grabEntries()
            guard !entries.isEmpty else { continue }
            // perPath > 0：每个列表页各给几条详情配额。
            // 8 大系列各搜一页时用这个 —— 否则第一家就把配额吃光，
            // 剩下七家的新片一条都进不来（用户说的「只更新某几家」）。
            let quota = perPath > 0 ? perPath : (maxDetail - out.count)
            let need = min(entries.count, max(1, quota))
            say("这页 \(entries.count) 条，取前 \(need) 条的磁力…")
            for e in entries.prefix(need) {
                guard Date() < deadline else { break }
                detailTried += 1
                if let h = await detailHit(entry: e, base: base) {
                    if !seen.contains(h.infohash) {
                        seen.insert(h.infohash)
                        out.append(h)
                    }
                } else {
                    detailNoMag += 1
                }
                try? await Task.sleep(nanoseconds: 350_000_000)
            }
            if out.count >= maxDetail { break }
        }

        // 三：分类那几页一条条目都没认出来（站常把分类改成前端筛选、或者换了路径），
        // 就退回首页那一屏最新条目。宁可给「最新的一批」，也别空手回去。
        if out.isEmpty, Date() < deadline {
            say("分类页没条目，退回首页取最新…")
            if await load(base, timeout: step(16)) {
                pageNotes.append("首页：" + (await snapshot()))
                let pairs = await grabMagents()
                if !pairs.isEmpty {
                    for h in MagnetParse.hits(fromJSPairs: pairs, page: base.absoluteString)
                    where !seen.contains(h.infohash) {
                        seen.insert(h.infohash)
                        out.append(h)
                    }
                }
                if out.isEmpty {
                    let entries = await grabEntries()
                    say("首页 \(entries.count) 条…")
                    for e in entries.prefix(max(1, maxDetail)) {
                        guard Date() < deadline else { break }
                        if let h = await detailHit(entry: e, base: base), !seen.contains(h.infohash) {
                            seen.insert(h.infohash)
                            out.append(h)
                        }
                        if out.count >= maxDetail { break }
                        try? await Task.sleep(nanoseconds: 350_000_000)
                    }
                }
            }
        }

        // 体检这一行现在把「为什么是 0」也写出来：
        // 页面多大、页里有没有 btih、磁力用哪一路取到的、有没有撞验证页。
        // 抓空的时候光看「磁力 0」只能猜，看这一行就能直接定性。
        if detailTried > 0 {
            pageNotes.append("详情页取磁力：试了 \(detailTried) 条 · 取到 \(out.count) 条 · 没磁力 \(detailNoMag) 条")
            let diag = detailDiagLine
            if !diag.isEmpty { pageNotes.append(diag) }
        }
        say("")
        return out
    }

    // MARK: 按单条详情页抓（用户粘链接）

    /// 只开用户给的那一张详情页，把磁力/封面/演员取回来。
    ///
    /// 用途：站上自己翻到一条想要的，不用等客户端整页抓，
    /// 把详情页地址粘进搜索框就能把这一条加进片墙。
    /// 标题取页面自己的 `h1` / `<title>`——详情页上片名一般在这两处；
    /// 拼不出来就退回 URL，至少不会是一条没名字的记录。
    func single(link rawLink: String, base rawBase: String) async -> MagnetHit? {
        deadline = Date().addingTimeInterval(70)
        hitChallenge = false
        defer { close() }
        guard let base = Self.normalizeBase(rawBase) else { return nil }
        let trimmed = rawLink.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let u = URL(string: trimmed, relativeTo: base)?.absoluteURL else { return nil }
        say("打开详情页…")
        // 先过一遍首页把 Cookie / 挑战页处理掉，再直接开详情页；反过来常常撞一次挑战。
        _ = await openHome(base)
        guard await load(u, timeout: step(28)) else { return nil }

        let titleJS = """
        (function(){
          var pick=function(s){ return (s||'').replace(/\\s+/g,' ').trim(); };
          var h=document.querySelector('h1');
          if(h){ var t=pick(h.innerText||h.textContent); if(t.length>4) return t.slice(0,260); }
          var t=pick(document.title||'');
          t=t.replace(/\\s*[-|·]\\s*(XXXClub|Torrent|Download).*$/i,'');
          return t.slice(0,260);
        })()
        """
        let title = (await jsString(titleJS, timeout: 8)) ?? ""
        return await detailHit(entry: ListEntry(href: u.absoluteString, title: title), base: base)
    }

    /// 按 infohash 把一条片子找回来说明书（收藏里只剩个哈希时用）。
    ///
    /// 三条路依次试：
    ///   ① 站上的搜索页直接搜这串哈希（大多数站能命中）
    ///   ② 猜详情页地址 `<base>/torrents/<hash>`
    ///   ③ 猜 `<base>/torrent/<hash>`
    /// 命中一条就够了，取它的标题 / 封面 / 厂牌回来，收藏那张占位卡才有得救。
    func lookup(hash rawHash: String, base rawBase: String, template: String) async -> MagnetHit? {
        deadline = Date().addingTimeInterval(80)
        hitChallenge = false
        defer { close() }
        let hash = rawHash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard hash.count >= 16, let base = Self.normalizeBase(rawBase) else { return nil }
        _ = await openHome(base)

        // ① 搜索页
        if !template.isEmpty, let url = Self.searchURL(template: template, base: base, query: hash),
           await load(url, timeout: step(18)) {
            let entries = await grabEntries()
            var tries: [ListEntry] = []
            if let hit = entries.first(where: { $0.href.lowercased().contains(hash) }) {
                tries.append(hit)
            }
            tries.append(contentsOf: entries.prefix(2))
            for e in tries {
                guard Date() < deadline else { break }
                if let h = await detailHit(entry: e, base: base),
                   h.infohash.lowercased() == hash || h.infohash.lowercased().hasPrefix(String(hash.prefix(16))) {
                    return h
                }
            }
        }

        // ②③ 猜地址
        for path in ["torrents/\(hash)", "torrent/\(hash)", "t/\(hash)"] {
            guard Date() < deadline else { break }
            if let h = await single(link: path, base: base.absoluteString) { return h }
        }
        return nil
    }

    // MARK: 地址

    static func normalizeBase(_ raw: String) -> URL? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if !s.lowercased().hasPrefix("http") { s = "https://" + s }
        while s.hasSuffix("/") { s.removeLast() }
        guard let u = URL(string: s), u.host?.contains(".") == true else { return nil }
        return u
    }

    /// {q} 放路径里时 `+` 会变成字面加号，所以空格一律 %20。
    static func searchURL(template: String, base: URL, query: String) -> URL? {
        let q = query.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? query
        var s = template.replacingOccurrences(of: "{base}", with: base.absoluteString)
        s = s.replacingOccurrences(of: "{q}", with: q)
        return URL(string: s)
    }

    // MARK: 页面

    /// 先把首页打开一次：过 Cloudflare 挑战，攒 cookie。
    private func openHome(_ base: URL) async -> Bool {
        guard await load(base, timeout: step(18)) else { return false }
        // 有些站有「已满 18 岁」确认页
        let js = """
        (function(){
          var as=document.querySelectorAll('a,button');
          for(var i=0;i<as.length;i++){
            var t=(as[i].textContent||'').toLowerCase();
            if(t.indexOf('18')>=0 && (t.indexOf('进入')>=0||t.indexOf('enter')>=0||t.indexOf('agree')>=0)){
              as[i].click(); return '1';
            }
          }
          return '';
        })()
        """
        if (await jsString(js, timeout: 5) ?? "") == "1" {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            _ = await load(base, timeout: step(12))
        }
        return true
    }

    /// 认这个站是哪一套结构：首页有没有 `/torrents/...` 那套路径 / 搜索表单指向哪。
    private func detectStyle(base: URL) async -> Bool {
        let js = """
        (function(){
          var f=document.querySelector('form#search')||document.querySelector('form[action*="search"]');
          var action=f?(f.getAttribute('action')||''):'';
          var det=document.querySelectorAll('a[href*="/torrents/details/"]').length;
          var tor=document.querySelectorAll('a[href*="/torrents/"]').length;
          return JSON.stringify([action, det, tor]);
        })()
        """
        guard let raw = await jsString(js, timeout: 8),
              let d = raw.data(using: .utf8),
              let a = (try? JSONSerialization.jsonObject(with: d)) as? [Any], a.count >= 2 else {
            return false
        }
        let action = (a[0] as? String) ?? ""
        let det = (a[1] as? Int) ?? Int((a[1] as? String) ?? "") ?? 0
        return action.contains("/torrents/") || det > 0
    }

    /// 列表页里的条目：`/torrents/details/xxx` 链接 + 标题。
    /// 读列表里的条目。站有的一屏卡片是 JS 渲出来的，头一次读空就等一等再读，
    /// 别一读空就断定「站点没给片」。
    private func grabEntries() async -> [ListEntry] {
        for i in 0..<4 {
            let got = await grabEntriesOnce()
            if !got.isEmpty { return got }
            if i == 3 { break }
            try? await Task.sleep(nanoseconds: UInt64(700 + i * 700) * 1_000_000)
        }
        return []
    }

    private func grabEntriesOnce() async -> [ListEntry] {
        let js = """
        (function(){
          var out=[], seen={};
          var nav=/[/](login|logout|register|signup|user|users|search|browse|tag|tags|faq|rules|contact|donate|upload|assets|static)([/]|$|[?])/i;
          var push=function(a){
            var href=a.getAttribute('href')||'';
            if(!href||seen[href]) return;
            if(/^(javascript:|mailto:|#)/.test(href)) return;
            if(nav.test(href)) return;
            seen[href]=1;
            var t=(a.textContent||'').replace(/\\s+/g,' ').trim();
            if(!t){
              t=(a.getAttribute('title')||'');
              if(t.indexOf('Details Of ')==0) t=t.slice(11);
            }
            t=t.replace(/\\s+/g,' ').trim().slice(0,260);
            if(!t||t.length<4) return;
            out.push([href,t]);
          };
          var as=document.querySelectorAll('a[href*="/torrents/details/"]');
          for(var i=0;i<as.length && out.length<120;i++) push(as[i]);
          if(out.length) return JSON.stringify(out);
          var all=document.querySelectorAll('a[href]');
          for(var j0=0;j0<all.length && out.length<120;j0++){
            var h=all[j0].getAttribute('href')||'';
            if(!/(details|torrent|[/]t[/]|[/]p[/]|[.]html|video|movie)/i.test(h)) continue;
            push(all[j0]);
          }
          return JSON.stringify(out);
        })()
        """
        guard let raw = await jsString(js, timeout: 14),
              let data = raw.data(using: .utf8),
              let arr = (try? JSONSerialization.jsonObject(with: data)) as? [[String]] else { return [] }
        return arr.compactMap { p in
            guard p.count >= 2, !p[0].isEmpty, !p[1].isEmpty else { return nil }
            return ListEntry(href: p[0], title: p[1])
        }
    }

    /// 取「磁力链 + 它所在那一行」。在页面里先配好对，只回几百条短字符串，
    /// 不把整页 HTML 搬回内存。
    private func grabMagents() async -> [[String]] {
        let js = """
        (function(){
          var out=[];
          var as=document.querySelectorAll('a[href^="magnet:"]');
          for(var i=0;i<as.length && i<400;i++){
            var a=as[i];
            var box=a.closest('tr')||a.closest('li')||a.closest('div')||a.parentNode;
            var txt=(box&&box.innerText)||a.getAttribute('title')||a.textContent||'';
            txt=txt.replace(/\\s+/g,' ').slice(0,260);
            out.push([a.getAttribute('href')||'', txt]);
          }
          return JSON.stringify(out);
        })()
        """
        guard let raw = await jsString(js, timeout: 20),
              let data = raw.data(using: .utf8),
              let arr = (try? JSONSerialization.jsonObject(with: data)) as? [[String]] else { return [] }
        return arr
    }

    /// 开一条详情页，把磁力取出来。详情页里的「Category : 2160p/UHD/4K」用来补画质。
    private func detailHit(entry: ListEntry, base: URL) async -> MagnetHit? {
        guard let u = URL(string: entry.href, relativeTo: base)?.absoluteURL else { return nil }
        guard await load(u, timeout: step(14)) else { return nil }

        // 取磁力：三路轮流来。
        //  ① DOM 里找（<a href="magnet:">、data-*、隐藏 input）
        //  ② 页面上有「磁力 / 下载」入口就点进去再看一次（有的是 .torrent / 跳转页）
        //  ③ 把页面原始 HTML 整个拉回来扫（很多站把 magnet 塞在 <script> 的 data 块里，
        //     DOM 上根本没有这个节点 —— 这一条以前完全没有，是「磁力 0」最常见的来源）
        // 每一路之间留一点时间：有的站先出页面、再用 XHR 把种子信息补上来。
        var scan = await scanMagnet(tries: 3)

        if scan.mag.isEmpty {
            if let dl = await jsString(Self.downloadLinkJS, timeout: 6),
               !dl.isEmpty,
               let durl = URL(string: dl, relativeTo: u),
               durl.absoluteString != u.absoluteString {
                say("详情页有下载入口，进去看一眼…")
                if await load(durl, timeout: step(12)) {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    scan = await scanMagnet(tries: 2)
                }
            }
        }

        if scan.mag.isEmpty {
            if let raw = await jsAwait(Self.rawHTMLJS, timeout: 12), !raw.isEmpty {
                scan.mag = raw
                scan.how = "页面原始 HTML"
            }
        }

        noteDetailDiag(scan)
        guard !scan.mag.isEmpty else { return nil }
        let mag = scan.mag
        guard var hit = MagnetParse.hit(link: mag, text: entry.title, page: u.absoluteString) else { return nil }

        let catJS = """
        (function(){
          var lis=document.querySelectorAll('li');
          for(var i=0;i<lis.length;i++){
            var t=(lis[i].innerText||'').replace(/\\s+/g,' ');
            if(t.indexOf('Category')>=0 && t.length<160) return t;
          }
          return '';
        })()
        """
        if let cat = await jsString(catJS, timeout: 6) {
            let q = MagnetParse.quality(cat)
            if q.is4K { hit.is4K = true; hit.quality = "4K" }
            else if hit.quality.isEmpty, !q.label.isEmpty { hit.quality = q.label; hit.is4K = q.is4K }
        }

        // 封面：详情页上那张大图（og:image 优先，没有就挑页面里最大的一张图）。
        // 一起带回去存进记录，欧美那批入库后直接就能显示，不用再拿片名去别处猜。
        let imgJS = """
        (function(){
          var abs=function(s){
            try { var u=new URL(s, location.href); return u.href } catch(e){ return '' }
          };
          var m=document.querySelector('meta[property="og:image"]')
             || document.querySelector('meta[name="twitter:image"]');
          if(m){
            var c=m.getAttribute('content')||'';
            if(c && c.indexOf('data:')!==0) return abs(c);
          }
          var best='', area=0;
          var imgs=document.images||[];
          for(var i=0;i<imgs.length;i++){
            var im=imgs[i];
            var w=im.naturalWidth||im.width||0, h=im.naturalHeight||im.height||0;
            if(w<200||h<200) continue;
            if(w*h>area){ area=w*h; best=im.currentSrc||im.src||''; }
          }
          if(!best) return '';
          if(best.indexOf('data:')===0) return '';
          return abs(best);
        })()
        """
        if let cover = await jsString(imgJS, timeout: 6),
           cover.lowercased().hasPrefix("http") {
            hit.cover = cover
            // 图常常挂在另一个域名上，还带防盗链：把「这张图要带谁的 Referer」登记下来，
            // 卡片取图时才会带上，不然取回来是验证页。
            if let ih = URL(string: cover)?.host {
                SiteCookies.shared.setReferer(host: ih,
                                              origin: "https://\(base.host ?? "")/")
            }
        }
        // 演员：这一页已经打开了，顺手带回来，不额外多开一次页面。
        // 两条路：页面上写着 Cast / Actors / Starring 的那一行，或者演员页链接的文字。
        let castJS = """
        (function(){
          var out=[];
          var push=function(s){
            s=(s||'').replace(/\\s+/g,' ').trim();
            if(!s||s.length<2||s.length>40) return;
            if(/^(cast|actors?|starring|performers?)$/i.test(s)) return;
            for(var i=0;i<out.length;i++){ if(out[i].toLowerCase()===s.toLowerCase()) return; }
            out.push(s);
          };
          var t=document.body?document.body.innerText:'';
          var m=t.match(/(?:Cast|Actors?|Starring|Performers?)\\s*[:\\-]\\s*([^\\n]{2,200})/i);
          if(m){
            var parts=m[1].split(/[,،\\/&]|\\band\\b/i);
            for(var j=0;j<parts.length;j++) push(parts[j]);
          }
          var as=document.querySelectorAll('a[href*="/actor"],a[href*="/actors"],a[href*="/cast"],a[href*="/pornstar"],a[href*="/model"]');
          for(var k=0;k<as.length && out.length<12;k++) push(as[k].textContent||'');
          return JSON.stringify(out.slice(0,12));
        })()
        """
        if let raw = await jsString(castJS, timeout: 6),
           let data = raw.data(using: .utf8),
           let list = (try? JSONSerialization.jsonObject(with: data)) as? [String] {
            hit.cast = list
        }
        return hit
    }

    // MARK: - 详情页取磁力（多路 + 记账）

    /// 一次扫描的结论：拿到什么、用哪一路拿到的、页面多大、页里出现了几处 btih、是不是验证页。
    struct DetailScan {
        var mag = ""
        var how = ""
        var bytes = 0
        var btih = 0
        var challenge = 0
    }

    /// 在详情页上扫磁力。tries > 1 时，没扫到就等一等再来一次（页面常是异步补数据的）。
    private func scanMagnet(tries: Int) async -> DetailScan {
        var best = DetailScan()
        for i in 0..<max(1, tries) {
            if i > 0 { try? await Task.sleep(nanoseconds: UInt64(i) * 700_000_000) }
            guard let raw = await jsString(Self.magnetFindJS, timeout: 10),
                  let data = raw.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { continue }
            let cur = DetailScan(
                mag: (obj["mag"] as? String) ?? "",
                how: (obj["how"] as? String) ?? "",
                bytes: (obj["bytes"] as? Int) ?? 0,
                btih: (obj["btih"] as? Int) ?? 0,
                challenge: (obj["challenge"] as? Int) ?? 0)
            best.bytes = max(best.bytes, cur.bytes)
            best.btih = max(best.btih, cur.btih)
            best.challenge = max(best.challenge, cur.challenge)
            if !cur.mag.isEmpty {
                best.mag = cur.mag
                best.how = cur.how
                return best
            }
        }
        return best
    }

    private func noteDetailDiag(_ s: DetailScan) {
        dgTried += 1
        dgBytes = max(dgBytes, s.bytes)
        dgBtih = max(dgBtih, s.btih)
        if s.challenge > 0 { dgChallenge += 1 }
        if s.mag.isEmpty {
            dgNoMag += 1
            if dgSample.isEmpty { dgSample = "页面 \(s.bytes) 字符 · btih \(s.btih) 处" }
        } else {
            dgFound += 1
            dgHow[s.how.isEmpty ? "DOM" : s.how, default: 0] += 1
        }
    }

    /// 体检里那一行账：磁力 0 的时候，能一眼分清是「页面没打开 / 页面里根本没 btih /
    /// 有 btih 但藏在脚本里（这一版已经能取到） / 撞了验证页」。
    private var detailDiagLine: String {
        guard dgTried > 0 else { return "" }
        var s = "详情页取磁力：试了 \(dgTried) 条 · 取到 \(dgFound) 条 · 没磁力 \(dgNoMag) 条"
        s += " · 页面最大 \(dgBytes) 字符 · 页内 btih 最多 \(dgBtih) 处"
        if !dgHow.isEmpty {
            let how = dgHow.sorted { $0.value > $1.value }
                .map { "\($0.key)×\($0.value)" }.joined(separator: "、")
            s += " · 命中方式 \(how)"
        }
        if dgChallenge > 0 { s += " · 撞验证页 \(dgChallenge) 条" }
        if dgFound == 0, dgBtih == 0, dgBytes > 0 {
            s += " → 详情页里根本没有 btih，磁力不在这一层（要登录 / 换了版式），不是解析写漏"
        }
        if dgFound == 0, !dgSample.isEmpty {
            s += " · 样本[" + dgSample + "]"
        }
        return s
    }

    /// DOM 层面找磁力。返回 JSON：mag / how / bytes / btih / challenge。
    private static let magnetFindJS = #"""
    (function(){
      var MAG='magnet:?xt=urn:btih:';
      var out={mag:'',how:'',bytes:0,btih:0,challenge:0};
      var html='';
      try{ html=(document.documentElement?document.documentElement.outerHTML:'')||'' }catch(e){}
      out.bytes=html.length;
      try{ out.btih=(html.match(/urn:btih:/g)||[]).length }catch(e){}
      try{
        var tt=String(document.title||'');
        if(/just a moment|checking your browser|attention required|verify you are human|人机验证|请稍候/i.test(tt)) out.challenge=1;
      }catch(e){}
      function fix(s){ return String(s||'').replace(/&amp;/g,'&').replace(/&#38;/g,'&').trim() }
      function ok(h){ return h && h.indexOf('urn:btih:')>0 }
      function toMag(v){ v=String(v||'').trim(); return /^[A-Za-z0-9]{32,40}$/.test(v)?(MAG+v):'' }
      function done(m,how){ out.mag=fix(m); out.how=how; return JSON.stringify(out) }

      var as=document.querySelectorAll('a[href*="magnet:"]');
      for(var i=0;i<as.length;i++){
        var h=fix(as[i].getAttribute('href')||as[i].href||'');
        if(ok(h)) return done(h,'详情页磁力链接');
      }

      var attrs=['data-magnet','data-magneturi','data-magnet-uri','data-clipboard-text','data-clipboard','data-hash','data-infohash','data-btih','href'];
      var els=document.querySelectorAll('[data-magnet],[data-magneturi],[data-magnet-uri],[data-clipboard-text],[data-clipboard],[data-hash],[data-infohash],[data-btih]');
      for(var j=0;j<els.length;j++){
        for(var k=0;k<attrs.length;k++){
          var v=fix(els[j].getAttribute(attrs[k])||'');
          if(ok(v)) return done(v,'元素属性');
          var b=toMag(v); if(b) return done(b,'元素属性里的哈希');
        }
      }

      var ins=document.querySelectorAll('input,textarea');
      for(var n=0;n<ins.length;n++){
        var v2=String(ins[n].value||ins[n].textContent||'');
        if(ok(v2)) return done(v2,'输入框');
        var b2=toMag(v2); if(b2) return done(b2,'输入框里的哈希');
      }

      var m=html.match(/magnet:\?xt=urn:btih:[A-Za-z0-9]{32,40}[^"'\s<>]*/);
      if(m) return done(m[0],'页面源码');

      var hh=html.match(/urn:btih:([A-Za-z0-9]{32,40})/);
      if(hh) return done(MAG+hh[1],'页面源码里的哈希');

      try{
        var fr=document.querySelectorAll('iframe');
        for(var q=0;q<fr.length;q++){
          try{
            var d=fr[q].contentDocument;
            if(!d) continue;
            var t=d.documentElement?d.documentElement.outerHTML:'';
            var mm=t.match(/magnet:\?xt=urn:btih:[A-Za-z0-9]{32,40}[^"'\s<>]*/);
            if(mm) return done(mm[0],'内嵌页');
          }catch(e){}
        }
      }catch(e){}
      return JSON.stringify(out);
    })()
    """#

    /// 详情页上那个「下载 / 磁力 / 种子」入口（有的站磁力挂在下载页，要给一下才看得到）。
    private static let downloadLinkJS = #"""
    (function(){
      var as=document.querySelectorAll('a[href]');
      var best='';
      for(var i=0;i<as.length;i++){
        var h=String(as[i].getAttribute('href')||'');
        var t=String(as[i].textContent||'').replace(/\s+/g,' ').trim().toLowerCase();
        if(/^magnet:/i.test(h)) continue;
        if(/login|signup|register|premium|advert|广告/i.test(h)) continue;
        var looks=/download|\.torrent|磁力|种子|bt/i.test(h) || /^(download|torrent|磁力|种子|下载)/i.test(t);
        if(!looks) continue;
        if(/\.torrent(\?|$)/i.test(h)) return h;
        if(!best) best=h;
      }
      return best;
    })()
    """#

    /// 页面自己再请求一遍当前地址，拿回没被 JS 处理过的原始 HTML 再扫一次。
    /// 磁力常常只写在 <script> 的数据块里 —— DOM 上根本没有这个节点。
    private static let rawHTMLJS = #"""
    var r = await fetch(location.href, {credentials:'include', cache:'no-store'});
    if(!r.ok) return '';
    var t = await r.text();
    var m = t.match(/magnet:\?xt=urn:btih:[A-Za-z0-9]{32,40}[^"'\s<>]*/);
    if(m) return m[0].replace(/&amp;/g,'&');
    var hh = t.match(/urn:btih:([A-Za-z0-9]{32,40})/);
    if(hh) return 'magnet:?xt=urn:btih:'+hh[1];
    return '';
    """#

    /// 跑一段能 await 的 JS。普通 evaluateJavaScript 拿不到 Promise 的结果，
    /// 页面自己 fetch 原始 HTML 这一步就必须走这个。
    private func jsAwait(_ body: String, timeout: Double = 10) async -> String? {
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
            w.callAsyncJavaScript("return await (async function(){ \(body) })();",
                                  arguments: [:], in: nil, in: .page) { result in
                switch result {
                case .success(let v): finish(v as? String)
                case .failure: finish(nil)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { finish(nil) }
        }
    }

    private func ensureWeb() -> WKWebView {
        if let web { return web }
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        if #available(iOS 14.0, *) {
            cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        }
        // 挑战页会先问「这页看得见吗」，看不见就直接摆图不跑脚本。
        // 这里让它一律以为在可见前台上。
        cfg.userContentController.addUserScript(SiteChallenge.stealthScript())
        let w = WKWebView(frame: CGRect(x: 0, y: 0, width: 414, height: 900), configuration: cfg)
        w.customUserAgent = Self.ua
        w.navigationDelegate = nav
        // 关键：挂到离屏窗口上。以前这里只 isHidden = true，
        // 那一档 WebKit 会停掉 requestAnimationFrame，挑战页永远算不完。
        OffscreenWebHost.shared.attach(w)
        web = w
        return w
    }

    private func load(_ url: URL, timeout: Double) async -> Bool {
        let w = ensureWeb()
        if w.isLoading { w.stopLoading() }
        navHost = url.host
        nav.arm(w.load(URLRequest(url: url, timeoutInterval: timeout)), host: url.host)
        let began = Date()
        var end = Date().addingTimeInterval(timeout)
        var extended = false
        while Date() < end {
            try? await Task.sleep(nanoseconds: 300_000_000)
            if Task.isCancelled { return false }
            if nav.hardFailed { return false }
            guard let raw = await jsString(Self.stateJS, timeout: 5) else { continue }
            let f = raw.components(separatedBy: "\u{1}")
            guard f.count >= 3 else { continue }
            let ready = f[0].lowercased()
            let href = f[1]
            let title = f[2]
            // 还停在 about:blank（网页容器刚建出来那一刻就是它）：
            // 这一趟根本没提交，接着等 —— 以前这里被当成「加载完成」，
            // 结果整页读出来是空的，报告写「标题（空）」。
            guard href.lowercased().hasPrefix("http") else { continue }
            // 还停在上一页（或跳去了别的站）：也不能当成这一页。
            guard Self.sameSite(href, url) || nav.finished else { continue }
            // 这一趟导航还没提交，页面上读到的是上一页的东西 —— 接着等
            guard nav.committed || nav.finished else { continue }
            // 有的站会拖着脚本迟迟不落 complete：等过一阵，内核已经报「加载完」就先信它
            let lateEnough = Date().timeIntervalSince(began) > timeout * 0.7
            guard ready == "complete" || (lateEnough && nav.finished) else { continue }
            if Self.isChallenge(title) {
                // 撞上人机验证：多半在自动算，再多给一轮时间。
                noteChallenge()
                if !extended {
                    extended = true
                    end = Date().addingTimeInterval(14)
                    continue
                }
            }
            nav.clearCancel()
            return true
        }
        return false
    }

    /// 这一页此刻的状态：加载到哪一步、实际停在哪个地址、标题是什么。
    /// 分隔符用 U+0001：标题里可能有竖线、破折号这些，拿常见的符号当分隔符会串行。
    private static let stateJS = """
    (function(){
      var h='';try{h=String(location.href||'')}catch(e){}
      var t='';try{t=String(document.title||'')}catch(e){}
      return String(document.readyState||'') + '\\u0001' + h + '\\u0001' + t;
    })()
    """

    /// 两个地址是不是同一个站（忽略 www.、大小写、端口）。
    static func sameSite(_ href: String, _ url: URL) -> Bool {
        let a = SiteChallenge.base(URL(string: href)?.host ?? "")
        let b = SiteChallenge.base(url.host ?? "")
        guard !a.isEmpty, !b.isEmpty else { return false }
        return a == b
    }

    private func noteChallenge() {
        if !hitChallenge {
            hitChallenge = true
            SiteChallenge.shared.markChallenge()
        }
    }

    /// 这页是不是「人机验证 / 正在检查浏览器」那一类。
    static func isChallenge(_ s: String) -> Bool {
        let keys = ["Just a moment", "请稍候", "Attention Required", "Checking your browser",
                    "Verify you are human", "确认您是人类", "人机验证", "cf-challenge",
                    "Enable JavaScript and cookies", "DDoS protection"]
        for k in keys where s.localizedCaseInsensitiveContains(k) { return true }
        return false
    }

    private func jsString(_ js: String, timeout: Double = 18) async -> String? {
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

    private func step(_ want: Double) -> Double {
        min(want, max(4, deadline.timeIntervalSinceNow))
    }

    private func close() {
        web?.stopLoading()
        web?.configuration.userContentController.removeAllUserScripts()
        if let w = web { OffscreenWebHost.shared.detach(w) }
        web = nil
    }
}
