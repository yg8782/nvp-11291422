import Foundation

/// 日本片番号：从网盘里那种又脏又长的文件名里稳定抠出来，
/// 并给「搜番号」提供统一的比对键。
///
/// 为什么要单独一层：
///
///   115 里的转存名基本都长这样——
///     `1www.98t.la@JUFD-021濡れ透け婦人…restored_1_prob4.mp4`
///     `0625www.98t.la@adn00147hhb_000^WM.mp4`
///     `IPX-3271080P_000@BVPP^WM_iris2.mp4`
///     `259LUXU-1054.ラグジュTV.1036.逢沢まりあ.2018-12-10_000@BVPP^WM.mp4`
///
///   以前那套「字母 + 数字」的正则在这堆名字上有两个毛病：
///     1. 水印和封装标记被当成番号 —— `hhd800.com@fc4591021` 认成 `HHD-800`；
///     2. 画质数字被吃进番号 —— `IPX-3271080P` 认成 `IPX-32710`。
///   番号一错，同一部片在不同分区里就是两个身份：免登录索引对不上、
///   字幕按错的番号去搜、搜番号也搜不出来。
///
/// 这里改成分词 + 打分：
///   先抹掉水印和站点名，再把文件名切成一段段「字母数字」，
///   每段按 FC2 / 带连字符 / 带数字前缀 / 连写 四种形状去认，
///   认出来的候选按可信度打分，最高的那个胜出。
enum JavCode {

    /// 识别规则的版本号。
    /// 改过正则就抬一格，老库里的番号会按新规则重算一遍（见 CloudLibrary.refreshCodes）。
    ///
    /// v6（2026-11-26）：空格 / 下划线隔开的那条路，把英文常用词挡掉。
    /// 起因是用户报「LTXDA 合集番号错、封面按番号对不上」和「索菲娅专区去重没合并」——
    /// 查下来是同一件事：`Sophia Locke - First Time 1080P 中字` 被认成 `TIME-1080`、
    /// `Madrid Shoot BTS 1080p` 被认成 `BTS-1080`、`Vixen … Scene 01` 被认成 `SCENE-001`。
    /// 假番号一出来，同一部片的 4K 和 1080 两份就顶着两个不同番号（于是去重并不到一起），
    /// 封面也按这个假号去对（于是对不上、整片墙空白）。
    static let rulesVersion = "v6"

    // MARK: - 词表

    /// 封装、编码、画质、水印标记：这些当番号头一律不认
    private static let junkHeads: Set<String> = [
        "MP4", "MKV", "AVI", "MOV", "M2TS", "WMV", "FLV", "RMVB", "TS",
        "WEB", "WEBRIP", "WEBDL", "BLURAY", "BDRIP", "DVD", "BD", "NF",
        "X264", "X265", "H264", "H265", "HEVC", "AVC", "AAC", "AC3", "DTS",
        "UHD", "FHD", "HD", "SD", "FPS", "HDR", "FULLHD",
        "WM", "BVPP", "IRIS", "IRIS2", "IRIS3", "PROB", "PROB3", "PROB4",
        "HHB", "HHD", "HHD800", "TG", "KP", "PPV", "COM", "LA", "NET", "CN",
        "WWW", "98T", "TV", "MAIN", "AUDIO", "SUB", "SRT", "ASS", "ONLY",
        "CD", "CD1", "CD2", "CD3", "DISC", "PART", "VOL", "EP", "SP", "NO",
        "RESTORED", "REPACK", "BY", "XXX", "P2P", "MP",
    ]

    /// 欧美厂牌：这些出现在文件名里是片商，不是番号
    private static let brandHeads: Set<String> = [
        "VIXEN", "VIXENPLUS", "BLACKED", "BLACKEDRAW", "DEEPER",
        "TUSHY", "TUSHYRAW", "MILFY", "WIFEY", "SLAYED", "JASNA", "LADA", "LTX",
        "PORN", "FAMILY", "STROKES", "BRATTY", "SIS", "ENJOYX", "MYFANS",
        "CANDFANS", "SHINARYEN", "BRAZZERS", "REALITY", "NAUGHTY", "PASSION",
        "TEAM", "BANG", "BROTHERS", "BLACK", "WHITE", "RAW", "ORIGINAL",
    ]

    /// 英文常用词：出现在「用空格隔开」的那种写法里，是片名里的词，不是番号头。
    ///
    /// 只在 `spacedCode`（`SSIS 001` / `SSIS_001` / `SSIS.001` 那条路）里用：
    /// 那条路为了认出「空格写法」放宽到任意 2~6 个字母，英文片名就会撞上——
    /// `First Time 1080P` 里的 `Time 1080`、`Madrid Shoot BTS 1080p` 里的 `BTS 1080`。
    /// 带连字符 / 连写的真番号（`SSIS-001`、`ssis001`）不走这个词表，一点不受影响：
    /// 实测拿 1461 条真实 115 片名跑过，这个词表和真实番号头零交集。
    private static let englishHeads: Set<String> = [
        "TIME", "SHIFT", "DAY", "DAYS", "SCENE", "SCENES", "HOUR", "HOURS",
        "MIN", "MINUTES", "FIRST", "LAST", "NEXT", "SESSION", "SHOOT",
        "PHOTO", "CLIP", "VIDEO", "FULL", "BEST", "NEW", "HOT", "SEX", "SEXY",
        "HARD", "DEEP", "LOVE", "KISS", "DATE", "YEAR", "WEEK", "MONTH",
        "NIGHT", "MORNING", "EVENING", "PREVIEW", "TEASER", "TRAILER", "SAMPLE",
        "POOL", "BEACH", "GYM", "OFFICE", "HOTEL", "SPA", "SHOWER",
        "BEDROOM", "KITCHEN", "PARTY", "WORKOUT", "YOGA", "DANCE",
        "BABE", "BABES", "GIRL", "GIRLS", "TEEN", "TEENS", "MILF", "MOM",
        "WIFE", "WIVES", "COUPLE", "AMATEUR", "ANAL", "ASS", "PUSSY", "CUM",
        "ORGASM", "FUCK", "RIDE", "SQUIRT", "CREAMPIE", "THREESOME",
        "LESBIAN", "BDSM", "HARDCORE", "MASSAGE", "BLONDE", "BRUNETTE",
        "REDHEAD", "LATINA", "ASIAN", "EBONY", "PETITE", "BUSTY", "BIG",
        "SMALL", "TIGHT", "WET", "BOSS", "BOSSES", "BOMBSHELL", "ANGEL",
        "ANGELS", "DOLL", "DOLLS", "KITTEN", "KITTY", "BUNNY", "HONEY",
        "BABY", "PLAY", "PLAYING", "PLAYS", "FUCKED", "FUCKING", "SUCKS",
        "SUCKING", "LICKS", "LICKING", "TAKES", "GIVES", "GETS",
        "MORE", "MOST", "ONLY", "JUST", "LIKE", "WANT", "NEED", "MAKE",
        "MAKES", "GOT", "GIVE", "TAKE", "SCANDAL", "SECRET", "STORY",
        "STORIES", "TALE", "TALES", "EDITION", "SPECIAL", "COLLECTION",
        "LIVE", "SHOW", "SHOWS", "MOVIE", "MOVIES", "FILM", "FILMS",
        "SERIES", "SEASON", "EPISODE", "ROOM", "HOUSE", "HOME", "CAR",
        "OUTDOOR", "INDOOR", "PRIVATE", "PUBLIC", "FIRSTTIME",
        "CASTING", "AUDITION", "INTERVIEW", "BACKSTAGE", "BTS", "BEHIND",
        "XXX", "XXXX",
    ]

    private static let videoExts: Set<String> = [
        "mp4", "mkv", "ts", "mov", "avi", "m2ts", "wmv", "flv", "rmvb", "mpg", "mpeg",
    ]

    // MARK: - 正则

    private static let noisePatterns: [String] = [
        // 前面可能还挂着 1 / 0625 这类落盘序号
        #"\d{0,4}\s*1?www\.98t\.la\s*@?"#,
        #"hhd800\.com\s*@?"#,
        #"489155\.com\s*@?"#,
        #"www\.[a-z0-9]{2,14}\.(com|la|net|cc|tv|info)\s*@?"#,
        #"\(tg[^)]*\)"#,
        #"【tg[^】]*】"#,
        #"@[a-z0-9]{2,12}\^wm"#,
    ]

    private static let noiseRegex: [NSRegularExpression] = noisePatterns.compactMap {
        try? NSRegularExpression(pattern: $0, options: [.caseInsensitive])
    }

    private static func re(_ pattern: String, _ options: NSRegularExpression.Options = []) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: pattern, options: options)
    }

    private static let fc2Regex = re(#"FC2[-_ ]?(?:PPV[-_ ]?)?(\d{3,8})"#)
    private static let fcCompactRegex = re(#"(?<![A-Z0-9])FC(\d{5,8})(?![0-9])"#)
    private static let bracketRegex = re(#"\(([A-Z]{3,10})\)\s*\(?(\d{3,6})\)?"#)
    private static let tokenRegex = re(#"[A-Z0-9]+(?:-[A-Z0-9]+)*"#)

    /// 带连字符：ABC-123 / 259LUXU-1054 / IPZZ-214-4K-002 / STARS-818hhb
    private static let tokenHyphenLetterHead = re(#"^(\d{0,4})([A-Z]{2,6})-(\d{2,9})([A-Z]{0,6})(?:-[A-Z0-9]*)*$"#)
    /// 头里带数字：T28-123 / T28-1234
    private static let tokenHyphenDigitHead = re(#"^([A-Z]{1,4}\d{1,3})-(\d{2,6})([A-Z]{0,6})(?:-[A-Z0-9]*)*$"#)
    /// 连写：SSIS00715 / ADN00147HHB / 0625ADN00147HHB / IPX00461
    private static let tokenCompact = re(#"^(\d{0,4})([A-Z]{2,8})(\d{2,9})([A-Z]{0,6})$"#)
    /// 用空格 / 下划线 / 点隔开的：`SSIS 001`、`SSIS_001`、`SSIS.001`、`ABC 1234 中文字幕`。
    /// 115 里有一大批转存名就是这种写法，以前一串下来认不出番号 → 卡片上没番号、
    /// 封面按番号也对不上、详情页里连搜字幕都搜不到。
    private static let spacedCode = re(#"(?<![A-Z0-9])([A-Z]{2,6})[ _.\-·]{1,3}(\d{2,5})(?![0-9])"#)

    private struct Cand {
        let score: Int
        let pos: Int
        let code: String
    }

    // MARK: - 对外

    /// 这个词能不能当番号头。
    ///
    /// 给「快速认番号」用（`VideoItem.guessCode`）：那条路不跑正则、只做字符扫描，
    /// 但判断「这是不是片名里的普通英文词 / 厂牌 / 封装标记」得跟主规则用同一套表，
    /// 不然两条路给出的结果会打架。
    static func reservedHead(_ h: String) -> Bool {
        junkHeads.contains(h) || brandHeads.contains(h) || englishHeads.contains(h)
    }

    /// 去扩展名 + 抹水印（保留大小写，给「片名」显示用）
    static func stripNoise(_ raw: String) -> String {
        var s = raw
        if let dot = s.lastIndex(of: "."), s.distance(from: s.startIndex, to: dot) > 3 {
            let ext = s[s.index(after: dot)...].lowercased()
            if videoExts.contains(ext) { s = String(s[..<dot]) }
        }
        for re in noiseRegex {
            s = re.stringByReplacingMatches(in: s,
                                            range: NSRange(location: 0, length: (s as NSString).length),
                                            withTemplate: " ")
        }
        return s.trimmingCharacters(in: .whitespaces)
    }

    /// 认番号是个纯函数：同一个文件名进来，出去永远是同一个结果。
    /// 但它每次要跑七八条正则，而片库里有八千多个文件名，列一遍目录、
    /// 重排一次片单、换一次中字优先，都要把它们重新算一遍——手机上这就是实打实的卡。
    /// 结果按原串存一份，第二次起直接拿。
    private static let codeCache: NSCache<NSString, NSString> = {
        let c = NSCache<NSString, NSString>()
        c.countLimit = 60_000
        return c
    }()

    /// 从文件名 / 片名 / 长标题里认番号。认不出来返回空串。
    /// 返回形如 `SSIS-001`、`ADN-147`、`LUXU-1054`、`FC2-PPV-4591021`。
    static func extract(from raw: String) -> String {
        let key = raw as NSString
        if let hit = codeCache.object(forKey: key) { return hit as String }
        let out = extractUncached(from: raw)
        codeCache.setObject(out as NSString, forKey: key)
        return out
    }

    private static func extractUncached(from raw: String) -> String {
        let s = stripNoise(raw).uppercased()
        guard !s.isEmpty else { return "" }
        let ns = s as NSString
        let full = NSRange(location: 0, length: ns.length)
        var cands: [Cand] = []

        // 1) FC2：`FC2-4591021` / `FC2-PPV-4591021` / `fc4591021`
        if let re = fc2Regex {
            for m in re.matches(in: s, range: full) {
                let num = ns.substring(with: m.range(at: 1))
                let code = "FC2-PPV-" + bareNumber(num, width: 0)
                cands.append(Cand(score: 100, pos: m.range.location, code: code))
            }
        }
        if let re = fcCompactRegex {
            for m in re.matches(in: s, range: full) {
                let num = ns.substring(with: m.range(at: 1))
                cands.append(Cand(score: 95, pos: m.range.location,
                                  code: "FC2-PPV-" + bareNumber(num, width: 0)))
            }
        }

        // 2) 括号系列：`(Mywife)(00443)竹下彩`
        if let re = bracketRegex {
            for m in re.matches(in: s, range: full) {
                let head = ns.substring(with: m.range(at: 1))
                let num = trimRun(ns.substring(with: m.range(at: 2)))
                guard !junkHeads.contains(head), !brandHeads.contains(head) else { continue }
                cands.append(Cand(score: 60, pos: m.range.location, code: canon(head, num)))
            }
        }

        // 2½) 空格 / 下划线 / 点隔开的那种：`SSIS 001`、`SSIS_001`
        if let re = spacedCode {
            for m in re.matches(in: s, range: full) {
                let head = ns.substring(with: m.range(at: 1))
                let num = trimRun(ns.substring(with: m.range(at: 2)))
                guard !junkHeads.contains(head), !brandHeads.contains(head) else { continue }
                // 英文常用词 + 数字，是片名（`First Time 1080P`、`BTS 1080p`、`Scene 01`），
                // 不是番号。带连字符 / 连写的真番号不走这条路，不受影响。
                guard !englishHeads.contains(head) else { continue }
                guard num.count <= 5 else { continue }
                cands.append(Cand(score: 86, pos: m.range.location, code: canon(head, num)))
            }
        }

        // 3) 切词，一段段认。中文 / 日文 / 标点都是分隔符，所以再长的标题也不影响
        guard let tokRe = tokenRegex else { return "" }
        for m in tokRe.matches(in: s, range: full) {
            let tok = ns.substring(with: m.range)
            let pos = m.range.location

            if let c = matchHyphen(tok, pos: pos) { cands.append(c); continue }
            if let c = matchCompact(tok, pos: pos) { cands.append(c) }
        }

        // 同分取靠前的；不同分取分高的
        guard let best = cands.min(by: { a, b in
            if a.score != b.score { return a.score > b.score }
            return a.pos < b.pos
        }) else { return "" }
        return best.code
    }

    /// 单个番号归一：`ssis001` / `SSIS_001` / `SSIS-001-UC` → `SSIS-001`
    static func normalize(_ raw: String) -> String {
        let up = raw.uppercased()
            .replacingOccurrences(of: "_", with: "-")
            .replacingOccurrences(of: " ", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if up.hasPrefix("FC2") { return up }
        let parts = up.split(separator: "-").map(String.init).filter { !$0.isEmpty }
        guard parts.count == 2,
              !parts[0].isEmpty, parts[0].allSatisfy({ $0.isLetter }),
              parts[1].allSatisfy({ $0.isNumber }) else { return up }
        return canon(parts[0], parts[1])
    }

    /// 搜索 / 索引用的比对键：去掉番号里的前导零。
    /// 跟 FreeSource 那把尺子保持一致 —— `ADN-00147` 和 `ADN-147` 必须是同一个键，
    /// 不然同一部片在免登录索引里查不到自己。
    static func matchKey(_ raw: String) -> String {
        var s = raw.uppercased().trimmingCharacters(in: .whitespacesAndNewlines)
        s = s.replacingOccurrences(of: "_", with: "-")
            .replacingOccurrences(of: " ", with: "-")
        if s.hasPrefix("FC2") { return s }
        let parts = s.split(separator: "-").map(String.init).filter { !$0.isEmpty }
        guard parts.count == 2, parts[1].allSatisfy({ $0.isNumber }), !parts[1].isEmpty else {
            return s
        }
        let tail = String(parts[1].drop(while: { $0 == "0" }))
        return parts[0] + "-" + (tail.isEmpty ? "0" : tail)
    }

    /// 用户输进搜索框的那串东西是不是在找番号。
    /// 是就返回比对键（`SSIS-001` → `SSIS-1`，`SSIS001` → `SSIS-1`），不是返回 nil。
    /// 只认「基本就是番号」的输入，避免把正常片名（`Night Drive`）当成番号。
    static func queryCode(_ query: String) -> String? {
        let t = query.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard t.count >= 4, t.count <= 28 else { return nil }
        let bare = t.filter { $0.isLetter || $0.isNumber }
        guard bare.count >= 4, bare.count <= 16,
              bare.contains(where: { $0.isLetter }),
              bare.contains(where: { $0.isNumber }) else { return nil }

        // extract 返回空串表示认不出番号，认得出时直接比对（不是可选值，别用 if let）
        let c = extract(from: t)
        if !c.isEmpty {
            let key = matchKey(c)
            let keyBare = key.filter { $0.isLetter || $0.isNumber }
            // 输入基本就是这一个番号（允许后面带几个字，比如「SSIS-001 中字」）
            if abs(keyBare.count - bare.count) <= 4 { return key }
        }

        // 只打了半个番号（SSIS-0 / SSIS00）：当前缀用
        let ns = bare as NSString
        let full = NSRange(location: 0, length: ns.length)
        if let re = tokenCompact, let m = re.firstMatch(in: bare, range: full),
           m.range(at: 4).length == 0 {
            let head = ns.substring(with: m.range(at: 2))
            let num = ns.substring(with: m.range(at: 3))
            if junkHeads.contains(head) || brandHeads.contains(head) { return nil }
            return head + "-" + num
        }
        return nil
    }

    // MARK: - 单段匹配

    private static func matchHyphen(_ tok: String, pos: Int) -> Cand? {
        let ns = tok as NSString
        let full = NSRange(location: 0, length: ns.length)

        if let re = tokenHyphenLetterHead, let m = re.firstMatch(in: tok, range: full) {
            let head = ns.substring(with: m.range(at: 2))
            let num = trimRun(ns.substring(with: m.range(at: 3)))
            let tail = m.range(at: 4).length > 0 ? ns.substring(with: m.range(at: 4)) : ""
            if junkHeads.contains(head) || brandHeads.contains(head) { return nil }
            // `SSIS-001UC` 这种尾巴是封装标记，不影响番号本身
            if tail.count > 4 { return nil }
            guard num.count <= 6 else { return nil }
            let hasPrefixNumber = m.range(at: 1).length > 0
            return Cand(score: hasPrefixNumber ? 93 : 92, pos: pos, code: canon(head, num))
        }

        if let re = tokenHyphenDigitHead, let m = re.firstMatch(in: tok, range: full) {
            let head = ns.substring(with: m.range(at: 1))
            let num = trimRun(ns.substring(with: m.range(at: 2)))
            if junkHeads.contains(head) || brandHeads.contains(head) { return nil }
            guard num.count <= 6 else { return nil }
            return Cand(score: 88, pos: pos, code: canon(head, num))
        }
        return nil
    }

    private static func matchCompact(_ tok: String, pos: Int) -> Cand? {
        guard let re = tokenCompact else { return nil }
        let ns = tok as NSString
        let full = NSRange(location: 0, length: ns.length)
        guard let m = re.firstMatch(in: tok, range: full) else { return nil }
        let head = ns.substring(with: m.range(at: 2))
        let num = trimRun(ns.substring(with: m.range(at: 3)))
        let tail = m.range(at: 4).length > 0 ? ns.substring(with: m.range(at: 4)) : ""
        if junkHeads.contains(head) || brandHeads.contains(head) { return nil }
        // `BVPP` / `IRIS` / `PROB` 这类短尾巴在番号后面很常见（压制组标记）
        if tail.count > 4 { return nil }
        guard num.count <= 6 else { return nil }
        return Cand(score: 70, pos: pos, code: canon(head, num))
    }

    // MARK: - 数字整形

    /// 名画质数字被吃进番号时切回去：`IPX-3271080P` → `327`
    private static func trimRun(_ raw: String) -> String {
        var run = raw.filter { $0.isNumber }
        while run.count > 5 {
            var cut = false
            for tag in ["2160", "1080", "720", "480"] {
                if run.hasSuffix(tag), run.count - tag.count >= 2 {
                    run = String(run.dropLast(tag.count))
                    cut = true
                    break
                }
            }
            if !cut { break }
        }
        return run
    }

    /// 番号数字部分的规范写法：
    ///   · 前导零去掉不超过三位 → 补足三位（`001` 还是 `001`，`00715` → `715`）
    ///   · 本来就是四位的 `0250` 原样保留（SOD 那批 MD-0250 就是四位）
    private static func canon(_ head: String, _ numRaw: String) -> String {
        let num = trimRun(numRaw)
        if num.isEmpty { return head }
        let core = bareNumber(num, width: 0)
        if num.count == 4, num.hasPrefix("0") {
            return head + "-" + num
        }
        if core.count <= 3 { return head + "-" + String(repeating: "0", count: 3 - core.count) + core }
        return head + "-" + core
    }

    /// 去掉前导零；width > 0 时补足到该宽度
    private static func bareNumber(_ raw: String, width: Int) -> String {
        let digits = raw.filter { $0.isNumber }
        let trimmed = String(digits.drop(while: { $0 == "0" }))
        let core = trimmed.isEmpty ? "0" : trimmed
        if width > 0, core.count < width {
            return String(repeating: "0", count: width - core.count) + core
        }
        return core
    }
}
