import Foundation

/// 欧美片「同一部片」的识别规则，专供列表去重、以及在 115 库里认欧美片用。
///
/// 日本片有番号，去重按番号走就行；欧美片没有番号，同一部片从 115 和站上进来
/// 常常是两条不同的写法，以前认不出来，于是同一部片 4K、1080P 各占一张卡：
///   · `blacked 26 10 05 jessi rae …`          空格分隔 + 两位年
///   · `Blacked · 2026.10.05 · Jessi Rae …`    点号 + 四位年
///   · `BLACKED-Brandi Love - … 4K-C`          尾巴挂着画质标记
///   · `deeper.19.03.30.nicole.aniston…`       点号改成空格后还是同一部
///   · `Blacked 23 10 14 Bonni Gee_kakasp-2`   115 下载器尾巴 + 1080P
///   · `blacked.23.10.14.bonni.gee.4k`         同一部的 4K 那份
///
/// 做法：先抹掉画质/封装尾巴、下载器尾巴和片名里的发行日期，再把词表拿出来比。
/// 厂牌词（Blacked / Tushy / Brazzers…）只用来分桶，不参与「是不是同一部片」的判断。
/// 认不准的一律不并——宁可留两条，也不能把两部不同的片合成一部。
enum WesternScene {

    /// 只说明画质/封装/组名/连接词的词，判同一部片时要抹掉
    private static let noise: Set<String> = [
        "mp4", "mkv", "avi", "wmv", "mov", "m4v", "wrb", "nfo", "torrent", "torr",
        "sample", "trailer", "1080p", "2160p", "720p", "480p", "4k", "uhd", "fhd", "hdr",
        "x264", "x265", "hevc", "h264", "aac", "web", "webdl", "dl", "uncensored",
        "leak", "www", "com", "hhd800", "la", "98t", "489155",
        // 115 下载/压制的尾巴：`_kakasp-2`、`[rarbg]`、`prob4`、`iris2`…
        "kakasp", "rarbg", "rbg", "xxx", "scene", "clip", "restored", "prob4", "prob3",
        "iris2", "iris3", "ixiume",
        // 压制组 / 发布标记：`MP4-WRB`、`MP4-FETiSH`、`MP4-NBQ`、`MP4-P2P[XC]`
        // 这几个不抹掉，同一部片的 1080 和 2160 两份永远落不进同一组
        "fetish", "p2p", "nbq", "wrb", "p2b", "xc", "ssa", "jpg", "png",
        "leaked", "full", "hq", "shq", "sub", "eng",
        // 连接词：`and / with / the` 抹掉之后「A and B」和「A B」才落到同一个词表
        "and", "with", "the", "of", "in", "on", "at", "to", "for", "feat", "ft"
    ]

    /// 欧美片厂牌 + 常见缩写。只用来分桶和认「这条是不是欧美片」，不参与同一部片的判断。
    static let brands: Set<String> = [
        "blacked", "blackedraw", "tushy", "tushyraw", "vixen", "vixenplus", "deeper",
        "milfy", "wifey", "slayed", "brazzers", "brazzersexxtra", "brazzersnetwork",
        "realitykings", "realityjunkies", "naughtyamerica", "mofos", "teamskeet",
        "teamskeetallstars", "bangbros", "julesjordan", "assparade", "assmasterpiece",
        "naughtyoffice", "naughtyrichgirls", "myfriendshotgirl", "pornfidelity", "babes",
        "bigtitsatwork", "2chickssametime", "whengirlsplay", "tonightsgirlfriend",
        "mysistershotfriend", "wivesonvacation", "sharemybf", "publichang", "rickysroom",
        "puba", "gush", "dwc", "nrg", "pornhub", "wicked", "evilangel",
        "digitalplayground", "twistys", "newsensations", "nubilefilms", "passionhd",
        "fantasyhd", "tiny4k", "perfectfuckingstrangers", "lesbiangirlongirl",
        "realwifetories", "blackedraw",
        // 115 库里那批小站 / OnlyFans 风格的厂牌。以前只在「有 studio 标签」时才去重，
        // 这些认不出来的整组被跳过，于是同一部片 4K、1080P 各占一张卡。
        "jeshbyjesh", "jbyj", "edgedandbound", "sexandsubmission", "kink", "manyvids",
        "legendaryx", "bellesa", "bellesafilms", "familyxxx",
        "filthymassage", "sweetsinner", "deeplush", "mypervyfamily", "dorcelclub",
        "prettyandraw", "onlyfans", "nubile", "passion", "allherluv",
        "girlfriendsfilms", "sweetheartvideo", "21naturals", "ddfbusty", "puretaboo",
        "adulttime", "brattysis", "sislovesme", "familystrokes", "exxxtrasmall",
        "pornstar", "vixenmedia", "blackedraw", "manyvids", "teamskeet",
        "sexart", "metart", "xart", "thelifeerotic", "playboyplus", "vivid",
        "hustler", "penthouse", "harmonyfilms", "roccosiffredi", "marcdorcel"
    ]

    struct Info {
        /// 抹掉发行日期和画质尾巴之后的词
        let tokens: [String]
        /// 片名里的发行日期，归一成 yyyymmdd；没有就是 nil
        let date: String?
        /// 认出来的厂牌（小写），空 = 没认出来
        let brand: String
        /// tokens 里的实词（去掉数字和厂牌本身），判定时反复要用，先算好
        let words: Set<String>
        /// tokens 里的数字（分集号、编号都算）
        let digits: Set<String>
        /// 这片名是不是个 sample / trailer 片段
        let sample: Bool

        init(tokens: [String], date: String?, brand: String, sample: Bool) {
            self.tokens = tokens
            self.date = date
            self.brand = brand
            self.sample = sample
            var w: Set<String> = []
            var d: Set<String> = []
            for t in tokens {
                if t.allSatisfy({ $0.isNumber }) {
                    d.insert(t)
                } else if t != brand {
                    w.insert(t)
                }
            }
            self.words = w
            self.digits = d
        }
    }

    // MARK: - 解析

    /// 四位年 + 月 + 日，或者两位年 + 月 + 日，分隔符可以是 . - _ 空格
    private static let dateRegexes: [NSRegularExpression] = {
        let patterns = [
            "(?<![0-9])(20[0-9]{2})[._\\- ]([0-9]{2})[._\\- ]([0-9]{2})(?![0-9])",
            "(?<![0-9])([0-9]{2})[._\\- ]([0-9]{2})[._\\- ]([0-9]{2})(?![0-9])"
        ]
        return patterns.compactMap { try? NSRegularExpression(pattern: $0) }
    }()

    private static let cache: NSCache<NSString, Box> = {
        let c = NSCache<NSString, Box>()
        c.countLimit = 20000
        return c
    }()

    private final class Box {
        let info: Info
        init(_ info: Info) { self.info = info }
    }

    static func info(_ title: String) -> Info {
        let key = title as NSString
        if let hit = cache.object(forKey: key) { return hit.info }
        let made = compute(title)
        cache.setObject(Box(made), forKey: key)
        return made
    }

    private static func compute(_ title: String) -> Info {
        let lower = title.lowercased()
        let full = NSRange(location: 0, length: (lower as NSString).length)

        var date: String? = nil
        var stripped = lower
        for (idx, re) in dateRegexes.enumerated() {
            guard let m = re.firstMatch(in: lower, options: [], range: full) else { continue }
            let g1 = (lower as NSString).substring(with: m.range(at: 1))
            let g2 = (lower as NSString).substring(with: m.range(at: 2))
            let g3 = (lower as NSString).substring(with: m.range(at: 3))
            if idx == 0 {
                date = g1 + g2 + g3
            } else if let y = Int(g1) {
                date = "\(y < 50 ? 2000 + y : 1900 + y)" + g2 + g3
            }
            // 日期本身不参与词表比较，不然「26 10 05」和「2026.10.05」永远是两把键
            let ns = lower as NSString
            stripped = ns.replacingCharacters(in: m.range, with: " ")
            break
        }

        let toks = tokens(stripped)
        var brand = ""
        for t in toks where !t.allSatisfy({ $0.isNumber }) {
            if brands.contains(t) { brand = t; break }
        }
        // `Blacked Raw` 和 `BlackedRaw` 是同一家，写法不同而已；Tushy Raw 同理
        if (brand == "blacked" || brand == "tushy"), toks.contains("raw") { brand += "raw" }
        // `Jbyj` 是 JeshByJesh 的官方缩写：站上写全名、115 里写缩写，两个名字归一
        if brand == "jbyj" { brand = "jeshbyjesh" }
        return Info(tokens: toks, date: date, brand: brand, sample: isSample(title: title))
    }

    /// 片名 → 比较用的词表（小写、抹掉画质/封装/组名尾巴）。
    /// 中日文字符保留成一个词：`初會篇` / `再會篇` 这种差别不能被抹平。
    static func tokens(_ s: String) -> [String] {
        let mapped = s.map { ch -> Character in
            (ch.isLetter || ch.isNumber) ? ch : " "
        }
        var out: [String] = []
        for w in String(mapped).split(separator: " ") {
            let t = String(w).lowercased()
            if noise.contains(t) { continue }
            // 「4K-C」抹掉 4k 之后会剩个孤零零的 c，单字母也算尾巴；但中日文单字要留着
            if t.count == 1,
               t.unicodeScalars.allSatisfy({ $0.isASCII }),
               !t.allSatisfy({ $0.isNumber }) { continue }
            out.append(t)
        }
        return out
    }

    /// 片名是不是 sample / trailer 片段（同一部片只留完整那份时要用）
    static func isSample(title: String) -> Bool {
        let low = title.lowercased()
        return low.contains("sample") || low.contains("trailer") || low.contains("-preview")
    }

    // MARK: - 判定

    /// 分桶用的键：片名里的厂牌（认不出就用调用方给的厂牌，再不行用第一个实词）+ 发行日期。
    /// 同一部片的不同写法一定落进同一个桶，才轮到 `same()` 逐词判。
    static func bucket(_ info: Info, studio: String = "") -> String {
        // 有发行日期就只按日期分桶。
        //
        // 以前桶名里还带着厂牌，而厂牌认不出来时会退成「片名第一个词」，
        // 于是同一部片「family 24 03 29 …」和「Familyxxx · 2024.03.29 · …」
        // 被拆进两个桶，永远比不到一起——那批小站（Familyxxx / FilthyMassage /
        // SweetSinner / JeshByJesh…）的 4K 和 1080P 就这么各占一张卡。
        // 同一天同厂牌的两场不同戏，由 same() 的词表复核挡住（厂牌不同直接否）。
        if let d = info.date, !d.isEmpty { return "D|" + d }
        if !info.brand.isEmpty { return "B|" + info.brand }
        let s = studio.lowercased().replacingOccurrences(of: " ", with: "")
        if !s.isEmpty { return "S|" + s }
        return "T|" + (info.tokens.prefix(2).joined(separator: " "))
    }

    /// 两条是不是同一部片的不同版本。
    /// - Parameters:
    ///   - a/b: 已经解析好的词表
    ///   - dated: 两边片名里都带发行日期（只抹日期没用，date 也一样才算数）
    static func same(_ a: Info, _ b: Info, dated: Bool) -> Bool {
        // 厂牌都认出来了却不是同一家，肯定不是同一部片
        if !a.brand.isEmpty, !b.brand.isEmpty, a.brand != b.brand { return false }

        let na = a.words, nb = b.words
        guard !na.isEmpty, !nb.isEmpty else { return false }

        // 片名里的数字（Part 1 / EP 2 / Crushin 3 / Mywife 00640）是分集号或编号：
        // 两边都带、却不一样，那就是两部，不能并
        if !a.digits.isEmpty, !b.digits.isEmpty, a.digits != b.digits { return false }

        // 两边开头那个词都像「站名」（厂牌认不出来的散片），又不相同、也不是彼此的缩写
        // ——那就不是同一部片的两份。实测截住的是 `btaw 17 01 26 …` 和 `dwc 17 01 26 …`
        // 这种：同一天、同一位女优、两家不同小站的两场戏，光看词表会被误并成一部。
        // 只在一句厂牌都没认出来时才用这条，认得出厂牌的是上面那条判据管。
        if a.brand.isEmpty, b.brand.isEmpty {
            let ha = a.tokens.first { !$0.allSatisfy { $0.isNumber } } ?? ""
            let hb = b.tokens.first { !$0.allSatisfy { $0.isNumber } } ?? ""
            if ha.count >= 3, hb.count >= 3, ha != hb,
               !ha.hasPrefix(hb), !hb.hasPrefix(ha) {
                return false
            }
        }

        if na == nb { return true }
        let shared = na.intersection(nb).count
        let union = na.union(nb).count
        let sim = Double(shared) / Double(max(1, union))
        let subset = na.isSubset(of: nb) || nb.isSubset(of: na)

        if dated {
            // 同一个厂牌 + 同一个发行日期，片名一个长一个短（「nicole aniston」
            // 对「nicole aniston muse episode 4」）就是同一部片的两种写法
            if subset, shared >= 2 { return true }
            // 不完全包含时，词得足够多才认（避免同一天同一位女优的两场不同戏被并掉）
            if shared >= 3, sim >= 0.7 { return true }
            // sample 片名是缩写版（`ktr.pfs.…` 对 `PerfectFuckingStrangers.…`），放宽一档
            if (a.sample || b.sample), shared >= 2 { return true }
            return false
        }

        if subset, shared >= 3 { return true }
        return shared >= 6 && sim >= 0.8
    }

    // MARK: - 认「这是不是欧美片」

    /// 有没有中日文字符。片名带中日文的（`mywifeNo.499保坂芽衣…`）一律不算欧美片，
    /// 哪怕它躺在「欧美系列4K」这种目录里。
    static func hasCJK(_ s: String) -> Bool {
        s.unicodeScalars.contains { sc in
            let v = sc.value
            return (0x3040...0x30FF).contains(v)      // 平假名 / 片假名
                || (0x3400...0x4DBF).contains(v)      // 汉字扩展
                || (0x4E00...0x9FFF).contains(v)      // 汉字
                || (0xAC00...0xD7AF).contains(v)      // 韩文
                || (0xFF66...0xFF9F).contains(v)      // 半角片假名
        }
    }

    /// 目录名像不像「欧美片目录」（`欧美系列4K RickysRoom` / `欧美4K中文` / `Tushy 2021`）
    static func westernFolder(_ name: String) -> Bool {
        let s = name.lowercased()
        if s.contains("欧美") { return true }
        if s.contains("有码") { return false }
        for b in brands where s.contains(b) { return true }
        return false
    }

    /// 115 里这一条是不是欧美片。
    ///
    /// 判据（从硬到软）：厂牌词 / `xxx` 标记 / 目录是欧美目录 / 片名带发行日期。
    /// 中日文片名一律否掉——「欧美系列4K RickysRoom」这个目录里混着一堆日文名文件，
    /// 只看目录会把它们全当欧美片塞进欧美区。
    static func isWestern(_ title: String, folder: String = "") -> Bool {
        let stem = (title as NSString).deletingPathExtension
        guard !stem.isEmpty, !hasCJK(stem) else { return false }
        let info = info(stem)
        if !info.brand.isEmpty { return true }
        if info.tokens.contains("xxx") { return true }
        if westernFolder(folder) { return true }
        // 片名里带「厂牌 + 发行日期」的散片（`brazzersexxtra.23.07.18.…`）。
        // 这条最软，所以放在最后，而且调用方会先用番号把日本片挡掉。
        return info.date != nil
    }
}
