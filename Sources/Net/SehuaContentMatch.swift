import Foundation

/// 色花堂「同片中字版」的内容比对。
///
/// 为什么不能只按片名搜：色花堂里同一家厂牌一次能搜出几百条帖子，
/// 光靠几个词命中，很容易把同厂牌的另一场戏当成本片——那等于看错片，
/// 比没字幕糟糕得多。所以这里做的是逐项比对：
///
///   厂牌 / 日期 / 演员 / 场景名 / 分辨率
///
/// 任何一项两边都说得清却互相打架，就直接判死（block）；
/// 全对上才给高置信度。只有「日期 + 厂牌」这种硬依据齐了，才允许自动切。
/// 只对上厂牌和片名的，一律只给一颗「切过去看」的按钮，由人点。
enum SehuaContentMatch {

    // MARK: - 本片指纹

    struct Fingerprint {
        var studio = ""
        var studioZh = ""
        var family = ""
        var series = ""
        /// 场景标题（去掉厂牌、日期、分辨率之后的片名本体）
        var sceneTitle = ""
        var actors: [String] = []
        /// yyyy-MM-dd，没有就空
        var date = ""
        /// 秒，0 = 不知道
        var duration: Double = 0
        var res = ""
        /// 片名里的实词，场景名认不出时用它兜底
        var words: [String] = []
        /// 原始片名（诊断面板上要看）
        var title = ""
        /// **本片在网盘里的文件名**（去掉扩展名）。比对的主依据就是它——
        /// 站上解析出来的片名、标签、分类都可能跟真实文件对不上，
        /// 只有文件名是他自己看到的那一串。
        var fileName = ""
        /// 文件名拆出来的词（英文按词、中日文按整段）
        var fileNameTokens: [String] = []
        /// 文件名里有没有中日文字（两边语言不一样时名字没法直比，改走厂牌 / 日期）
        var fileIsCJK = false

        /// 诊断面板上那一行：本片到底按哪个名字去比的
        var fileLabel: String {
            let f = fileName.trimmingCharacters(in: .whitespacesAndNewlines)
            if f.isEmpty { return "不知道" }
            if f == title.trimmingCharacters(in: .whitespacesAndNewlines) { return f + "（站上片名）" }
            return f
        }

        /// 有一项硬依据才值得去比
        var meaningful: Bool { !studio.isEmpty || !date.isEmpty || !actors.isEmpty }

        /// 光凭文件名就能去比（厂牌 / 日期 / 演员都认不出的中文文件名也走这条路）
        var searchable: Bool {
            if !fileNameTokens.isEmpty { return true }
            return meaningful
        }

        var displayLine: String {
            var parts: [String] = []
            if !studio.isEmpty { parts.append(studioZh.isEmpty ? studio : "\(studioZh) \(studio)") }
            if !date.isEmpty { parts.append(date) }
            if !actors.isEmpty { parts.append(actors.joined(separator: " / ")) }
            if !sceneTitle.isEmpty { parts.append(sceneTitle) }
            return parts.isEmpty ? (title.isEmpty ? "片名信息不足" : title) : parts.joined(separator: " · ")
        }
    }

    /// - Parameters:
    ///   - item: 片单里这一条
    ///   - runtimeDuration: 内核报的真实片长（比片库里的准），0 = 还没有
    ///   - fileName: 本片在网盘里那个文件的**真实名字**（`CloudRealName` 拿到的）。
    ///     站上的片名是加工过的——有的小写、有的把画质和组名抹了、有的拼成一句中文，
    ///     拿它去比必然认错片。所以比对的主依据一律是真文件名；实在拿不到才退回站上名字。
    static func fingerprint(item: VideoItem, runtimeDuration: Double = 0,
                            fileName: String = "") -> Fingerprint {
        // 站上那份：标题 + 番号 + 分类 + 标签。文件名认不出厂牌时拿它补齐
        var hay: [String] = [item.title, item.code, item.label]
        hay.append(contentsOf: item.tags)
        let haystack = hay
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        var fp = Fingerprint()
        fp.title = item.title
        let real = fileName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !real.isEmpty {
            fp.fileName = real
        } else if !item.fileName.isEmpty {
            fp.fileName = item.fileName
        } else {
            fp.fileName = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        fp.fileNameTokens = nameTokens(fp.fileName)
        fp.fileIsCJK = containsCJK(fp.fileName)
        fp.res = item.res
        let dur = runtimeDuration > 1 ? runtimeDuration : Double(item.duration)
        fp.duration = dur > 0 ? dur : 0

        // 厂牌 / 日期 / 演员 / 场景名：文件名优先，文件名里认不出的再拿站上那堆补齐
        // （115 那批真名常常是纯英文原名，厂牌明明写在里面；站上那份反而被洗掉了）
        let fromName = WesternStudio.identify(fp.fileName, code: item.code)
        let fromHay = WesternStudio.identify(haystack, code: item.code)
        if var info = fromName ?? fromHay {
            if fromName != nil, let other = fromHay {
                if info.studio.isEmpty {
                    info.studio = other.studio
                    info.studioZh = other.studioZh
                    info.family = other.family
                    info.series = other.series
                }
                if info.date.isEmpty { info.date = other.date }
                if info.actors.isEmpty { info.actors = other.actors }
                if info.sceneTitle.isEmpty { info.sceneTitle = other.sceneTitle }
            }
            fp.studio = info.studio
            fp.studioZh = info.studioZh
            fp.family = info.family
            fp.series = info.series
            fp.sceneTitle = info.sceneTitle
            fp.actors = info.actors
            fp.date = info.date
        }
        // 日期只认「从文件名 / 片名里拆出来的发行日期」。
        // 片单里那个 date 字段对 115 条目来说是文件日期、对专区条目来说是发帖日期，
        // 拿它当发行日期去当硬门槛，会把本来对的帖子全误杀掉，所以这里不用。
        if fp.sceneTitle.isEmpty { fp.sceneTitle = sceneWords(from: fp.fileName) }
        if fp.sceneTitle.isEmpty { fp.sceneTitle = sceneWords(from: item.title) }
        fp.words = words(of: "\(fp.fileName) \(item.title) \(item.code) \(fp.sceneTitle)")
        return fp
    }

    // MARK: - 候选帖子

    struct Candidate {
        var tid = ""
        var title = ""
        var url = ""
        var studio = ""
        var family = ""
        var series = ""
        var sceneTitle = ""
        var date = ""
        var actors: [String] = []
        /// 中字强度：2 = 内嵌 / 硬字幕 / 熟肉，1 = 只写中文字幕，0 = 没写
        var chineseMark = 0
        var res = ""
        var durationHint = 0.0
        var score = 0
        var confidence = 0
        /// 帖子的标题跟本片文件名对得上多少（0~1）。这是主依据。
        var nameScore: Double = 0
        /// 日期 / 厂牌各自对不对上、演员中了几个：自动切就靠这三位数说话
        var dateMatched = false
        var studioMatched = false
        var nameMatched = false
        var actorHitCount = 0
        /// 两边都拆得出演员、却一个都没撞上：不判死（站里标题写法太野），
        /// 但封顶、而且不给自动切
        var actorMismatch = false
        /// 比对了哪些项，给人看的
        var basis: [String] = []
        /// 硬门槛拦下来的原因，空 = 没被拦
        var block = ""

        var chineseSub: Bool { chineseMark > 0 }
        /// 高置信度：够格「自动切」。
        /// 主依据是文件名——帖子里写的片子名要跟本片文件名对得上。
        /// 文件名对上一半以上、再加日期或厂牌任一项硬依据，才敢自己切。
        var high: Bool {
            guard block.isEmpty, chineseSub, confidence >= 78, !actorMismatch else { return false }
            guard nameScore >= 0.6 else { return false }
            if dateMatched && studioMatched { return true }
            if nameScore >= 0.85 { return true }
            return false
        }
        /// 能不能拿来用（给用户一颗按钮）：门槛过了、有中字、置信度及格。
        /// 文件名只有中文名、日期厂牌都拆不出来的那种，只要文件名本身对得上也摆按钮，
        /// 但绝不自动切。
        var usable: Bool {
            guard block.isEmpty, chineseSub else { return false }
            if nameScore >= 0.45, confidence >= 50 { return true }
            if studioMatched, dateMatched, confidence >= 60 { return true }
            return false
        }

        var line: String {
            var s = "\(confidence)%"
            if !basis.isEmpty { s += "（" + basis.joined(separator: "、") + "）" }
            return s
        }
    }

    // MARK: - 打分

    static func evaluate(title raw: String, url: String, fp: Fingerprint) -> Candidate {
        let title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var c = Candidate()
        c.title = title
        c.url = url
        c.tid = tidOf(url)
        c.chineseMark = chineseMark(in: title)
        c.res = resIn(title)
        c.durationHint = durationHint(title)

        let info = WesternStudio.identify(title)
        if let info {
            c.studio = info.studio
            c.family = info.family
            c.series = info.series
            c.sceneTitle = info.sceneTitle
            c.actors = info.actors
            c.date = info.date
        }
        if c.date.isEmpty { c.date = normalizeDate(title) }
        // 厂牌库拆不出演员（中文标题常见），就按本片演员名在标题里直接找
        if c.actors.isEmpty, !fp.actors.isEmpty {
            c.actors = fp.actors.filter { containsPhrase(title, $0) }
        }

        // —— 先看文件名对不对得上：这是主依据 ——
        // 比对的是「帖子标题」跟「本片文件名」。帖子标题只是人家发帖写的名字，
        // 真正能确认是不是同一部的，是本机这个文件叫什么。
        let fileScore = nameScore(fp.fileNameTokens, haystack: title)
        let sceneScore = overlap(fp: fp, c: c)
        c.nameScore = max(fileScore, sceneScore)
        let crossLang = fp.fileIsCJK != containsCJK(title)
        let dateSame = (!fp.date.isEmpty && !c.date.isEmpty && sameDay(fp.date, c.date))
        let studioSame = (!fp.studio.isEmpty && !c.studio.isEmpty && sameStudio(fp, c))

        // —— 硬门槛：两边都说得清、却对不上的，一律判死 ——
        if c.chineseMark == 0 {
            c.block = "没写中字"
        }
        if c.block.isEmpty, !fp.date.isEmpty, !c.date.isEmpty, !dateSame {
            c.block = "日期对不上（\(fp.date) ≠ \(c.date)）"
        }
        if c.block.isEmpty, !fp.studio.isEmpty, !c.studio.isEmpty, !studioSame {
            c.block = "厂牌对不上（\(fp.studio) ≠ \(c.studio)）"
        }
        // 名字对不上就是另一部片，不认。
        // 例外：两边语言不一样（文件名是中文、帖子是英文名，或反过来），
        // 名字本来就比不出来——这时交给日期 / 厂牌判断，只封顶不给自动切。
        if c.block.isEmpty, c.nameScore < 0.30, !(crossLang && (dateSame || studioSame)) {
            c.block = "文件名对不上（帖子写的是「\(title.prefix(26))」）"
        }
        guard c.block.isEmpty else { c.confidence = 0; return c }

        // —— 加分项：文件名最重，日期厂牌次之 ——
        var s = 0
        s += Int(42 * min(1.0, c.nameScore))
        if c.nameScore >= 0.5 {
            c.nameMatched = true
            c.basis.append("文件名对得上 \(Int(c.nameScore * 100))%")
        }
        if dateSame {
            s += 24
            c.dateMatched = true
            c.basis.append("日期 \(c.date)")
        }
        if studioSame {
            s += 19
            c.studioMatched = true
            c.basis.append("厂牌 \(c.studio)")
        } else if !fp.family.isEmpty, !c.family.isEmpty,
                  norm(fp.family) == norm(c.family) {
            s += 10
            c.studioMatched = true
            c.basis.append("同一站群 \(c.family)")
        }
        let hits = actorHits(fp.actors, c.actors)
        c.actorHitCount = hits
        if hits > 0 {
            s += 12 + min(6, (hits - 1) * 6)
            c.basis.append("演员 \(c.actors.prefix(2).joined(separator: " / "))")
        } else if !fp.actors.isEmpty, !c.actors.isEmpty {
            // 站里标题的演员段经常拆不干净（中文标题、只有编号、名字顺序不一），
            // 所以这里不判死，只记一笔 + 封顶，让这颗按钮只给「由你点」。
            c.actorMismatch = true
            c.basis.append("演员没对上（帖子里是 \(c.actors.prefix(2).joined(separator: " / "))）")
        }
        if !fp.res.isEmpty, !c.res.isEmpty, fp.res.uppercased() == c.res.uppercased() {
            s += 3
        }
        if c.chineseMark >= 2 { s += 5 }

        // —— 置信度封顶：依据不够就不许给高分 ——
        var cap = 100
        if !c.nameMatched { cap = min(cap, 62) }
        if c.nameScore < 0.45 { cap = min(cap, 58) }
        if crossLang { cap = min(cap, 74) }
        if !dateSame && !studioSame { cap = min(cap, 66) }
        if c.actorMismatch { cap = min(cap, 72) }
        c.score = s
        c.confidence = max(0, min(cap, s))
        return c
    }

    /// 批量比一遍，能用的排前面；用不了但拦得明白的也带回去（诊断面板要看）
    static func rank(_ threads: [(title: String, url: String)], fp: Fingerprint) -> [Candidate] {
        var out: [Candidate] = []
        var seen = Set<String>()
        for t in threads {
            let key = t.url.isEmpty ? t.title : t.url
            guard seen.insert(key).inserted else { continue }
            let c = evaluate(title: t.title, url: t.url, fp: fp)
            out.append(c)
        }
        return out.sorted { a, b in
            // 先按「有没有被拦」，再按置信度
            if a.block.isEmpty != b.block.isEmpty { return a.block.isEmpty }
            return a.confidence > b.confidence
        }
    }

    // MARK: - 搜索词

    /// 站内搜索用哪几句。**先按本片文件名自己的词去搜**——
    /// 帖子标题就是他看到的那串名字，用文件名的词去搜最可能直接撞上。
    /// 文件名词太少（只有编号 / 只有中文短名）时，再补厂牌 + 日期。
    static func queries(for fp: Fingerprint) -> [String] {
        var out: [String] = []
        func add(_ raw: String) {
            let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard t.count >= 4 else { return }
            guard !out.contains(where: { $0.caseInsensitiveCompare(t) == .orderedSame }) else { return }
            out.append(t)
        }
        // 一、文件名里最像片名本体的那几个词，按原顺序拼
        if fp.fileNameTokens.count >= 2 {
            add(fp.fileNameTokens.prefix(3).joined(separator: " "))
            add(fp.fileNameTokens.prefix(2).joined(separator: " "))
        }
        // 二、文件名里最长的那个词（场名 / 系列名往往就这一个词能搜到）
        if let longest = fp.fileNameTokens.max(by: { $0.count < $1.count }), longest.count >= 5 {
            add(longest)
        }
        // 三、厂牌 + 日期（文件名里没写日期时这条最准）
        let dotted = fp.date.replacingOccurrences(of: "-", with: ".")
        let short = String(dotted.dropFirst(2))
        if !fp.studio.isEmpty, !fp.date.isEmpty {
            add("\(fp.studio) \(short)")
            add("\(fp.studio) \(dotted)")
        }
        if let a = fp.actors.first, !fp.date.isEmpty {
            add("\(a) \(short)")
        }
        if let a = fp.actors.first { add(a) }
        if !fp.sceneTitle.isEmpty { add(fp.sceneTitle) }
        if out.count < 3, fp.words.count >= 3 {
            add(fp.words.prefix(4).joined(separator: " "))
        }
        return Array(out.prefix(5))
    }

    // MARK: - 文件名比对

    /// 把文件名 / 帖子标题拆成能比的词。
    /// 英文按词（丢掉画质、编码、格式这些噪音），中日文按连续的一整段算一个词
    /// （中文没有空格，切开反而对不上）。
    static func nameTokens(_ raw: String) -> [String] {
        let noise: Set<String> = [
            "xxx", "mp4", "mkv", "avi", "wmv", "mov", "m4v", "ts", "rmvb", "flv",
            "2160p", "1080p", "720p", "480p", "4k", "8k", "uhd", "fhd", "hdr", "hdr10",
            "x264", "x265", "h264", "h265", "hevc", "avc", "aac", "ac3", "dts", "10bit",
            "web", "webrip", "webdl", "bluray", "bdrip", "remux", "hdtv", "uncensored",
            "censored", "leak", "repack", "proper", "60fps", "part", "cd1", "cd2",
            "com", "www", "net", "org", "la", "mm", "cg", "hhd800", "98t", "489155",
            "无码", "有码", "流出", "字幕", "中字", "中文字幕", "合集", "完整版", "高清",
            "原档", "内嵌", "硬字", "熟肉", "中文", "简中", "繁中", "双字"
        ]
        var s = raw
        if let dot = s.lastIndex(of: "."), s.distance(from: s.startIndex, to: dot) > 3 {
            let ext = s[s.index(after: dot)...].lowercased()
            if ["mp4", "mkv", "avi", "wmv", "mov", "ts", "m4v", "rmvb", "flv"].contains(ext) {
                s = String(s[..<dot])
            }
        }
        var out: [String] = []
        var buf = ""
        var cjk = false
        func flush() {
            let t = buf.lowercased()
            buf = ""
            guard !t.isEmpty else { return }
            if cjk {
                if t.count >= 2, !noise.contains(t) { out.append(t) }
                return
            }
            // 英文：短词和纯数字都不要（日期另有比对）
            guard t.count >= 2, !noise.contains(t), Int(t) == nil, Double(t) == nil else { return }
            out.append(t)
        }
        for ch in s {
            if ch.isLetter || ch.isNumber {
                let isCJK = ch.unicodeScalars.contains { $0.value >= 0x2E80 }
                if buf.isEmpty { cjk = isCJK; buf.append(ch) }
                else if isCJK == cjk, !ch.isNumber || cjk { buf.append(ch) }
                else { flush(); cjk = isCJK; buf.append(ch) }
            } else {
                flush()
            }
        }
        flush()
        var uniq: [String] = []
        for t in out where !uniq.contains(t) { uniq.append(t) }
        return Array(uniq.prefix(12))
    }

    /// 文件名那批词，有多少出现在帖子里（按词权重算，长词更值钱）。
    /// 中文按「去空格后整串包含」判，英文要求整词出现。
    static func nameScore(_ tokens: [String], haystack title: String) -> Double {
        guard !tokens.isEmpty else { return 0 }
        let hay = norm(title)
        let haySquash = hay.replacingOccurrences(of: " ", with: "")
        let hayPad = " " + hay + " "
        var total = 0.0
        var got = 0.0
        for t in tokens {
            let nt = norm(t)
            guard !nt.isEmpty else { continue }
            let weight = nt.count >= 6 ? 1.6 : (nt.count >= 4 ? 1.2 : 1.0)
            total += weight
            var ok = hayPad.contains(" \(nt) ")
            if !ok, containsCJK(nt) { ok = haySquash.contains(nt.replacingOccurrences(of: " ", with: "")) }
            if !ok, nt.count >= 6 { ok = haySquash.contains(nt) }
            if ok { got += weight }
        }
        guard total > 0 else { return 0 }
        return got / total
    }

    // MARK: - 判定小工具

    /// 中字强度：2 = 内嵌 / 硬字幕 / 熟肉 / 双字，1 = 只写中文字幕，0 = 没写
    static func chineseMark(in title: String) -> Int {
        let t = title.lowercased()
        let hard = ["中字内嵌", "内嵌中字", "内嵌字幕", "硬字幕", "硬字", "熟肉", "双字",
                    "中文内嵌", "内嵌中文", "简体硬字", "中英双字", "简中硬"]
        if hard.contains(where: { t.contains($0) }) { return 2 }
        let soft = ["中字", "中文字幕", "中文", "字幕", "简中", "繁中", "chs", "chi"]
        if soft.contains(where: { t.contains($0) }) { return 1 }
        return 0
    }

    static func resIn(_ title: String) -> String {
        let t = title.lowercased()
        if t.contains("2160") || t.contains("4k") { return "4K" }
        if t.contains("1080") { return "1080P" }
        if t.contains("720") { return "720P" }
        return ""
    }

    /// 帖子里写了的时长（"01:52:30" / "112分钟"），没有就 0
    static func durationHint(_ title: String) -> Double {
        guard let re = try? NSRegularExpression(pattern: #"(?<!\d)(\d{1,2}):([0-5]\d):([0-5]\d)(?!\d)"#) else { return 0 }
        let ns = title as NSString
        if let m = re.firstMatch(in: title, options: [], range: NSRange(location: 0, length: ns.length)),
           m.numberOfRanges >= 4 {
            let h = Double(ns.substring(with: m.range(at: 1))) ?? 0
            let mi = Double(ns.substring(with: m.range(at: 2))) ?? 0
            let se = Double(ns.substring(with: m.range(at: 3))) ?? 0
            let total = h * 3600 + mi * 60 + se
            if total > 300 { return total }
        }
        guard let re2 = try? NSRegularExpression(pattern: #"(\d{2,3})\s*(?:分钟|min|mins)"#) else { return 0 }
        if let m2 = re2.firstMatch(in: title, options: [], range: NSRange(location: 0, length: ns.length)),
           m2.numberOfRanges >= 2 {
            let mi = Double(ns.substring(with: m2.range(at: 1))) ?? 0
            if mi > 5 { return mi * 60 }
        }
        return 0
    }

    static func tidOf(_ url: String) -> String {
        if let r = url.range(of: #"thread-(\d+)"#, options: .regularExpression),
           let n = String(url[r]).split(separator: "-").last {
            return String(n)
        }
        if let r = url.range(of: #"tid=(\d+)"#, options: .regularExpression),
           let n = String(url[r]).split(separator: "=").last {
            return String(n)
        }
        return ""
    }

    /// 2024.05.12 / 24.05.12 / 2024-05-12 / 2024/5/12 都归一成 yyyy-MM-dd
    static func normalizeDate(_ raw: String) -> String {
        let d = WesternStudio.findDate(raw)
        if !d.isEmpty { return d }
        // 中文写法：2024年5月12日
        guard let re = try? NSRegularExpression(pattern: #"(20\d{2})\s*年\s*(\d{1,2})\s*月\s*(\d{1,2})\s*日"#) else { return "" }
        let ns = raw as NSString
        guard let m = re.firstMatch(in: raw, options: [], range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges >= 4 else { return "" }
        return String(format: "%@-%02d-%02d",
                      ns.substring(with: m.range(at: 1)),
                      Int(ns.substring(with: m.range(at: 2))) ?? 0,
                      Int(ns.substring(with: m.range(at: 3))) ?? 0)
    }

    /// 同一天，允许差一天（欧美和国内发帖有时差）
    static func sameDay(_ a: String, _ b: String) -> Bool {
        guard let da = Self.day(a), let db = Self.day(b) else { return false }
        return abs(da.timeIntervalSince(db)) <= 36 * 3600
    }

    private static func day(_ s: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.date(from: s)
    }

    static func sameStudio(_ fp: Fingerprint, _ c: Candidate) -> Bool {
        let a = norm(fp.studio)
        let b = norm(c.studio)
        if a.isEmpty || b.isEmpty { return false }
        if a == b { return true }
        if a.count >= 4, b.count >= 4, a.contains(b) || b.contains(a) { return true }
        let fa = norm(fp.family)
        let fb = norm(c.family)
        if fa.count >= 4, fa == fb { return true }
        return false
    }

    static func actorHits(_ fpActors: [String], _ cand: [String]) -> Int {
        var n = 0
        for a in fpActors {
            let na = norm(a)
            guard na.count >= 4 else { continue }
            if cand.contains(where: { other in
                let nb = norm(other)
                guard nb.count >= 4 else { return false }
                return nb == na || nb.contains(na) || na.contains(nb)
            }) {
                n += 1
            }
        }
        return n
    }

    /// 片名本体命中率：英文按词，中文按整串包含
    private static func overlap(fp: Fingerprint, c: Candidate) -> Double {
        var probes: [String] = []
        probes.append(contentsOf: words(of: fp.sceneTitle))
        if probes.isEmpty { probes = Array(fp.words.prefix(5)) }
        guard !probes.isEmpty else { return 0 }
        let hay = norm(c.title)
        let haySquashed = hay.replacingOccurrences(of: " ", with: "")
        var hit = 0
        for p in probes {
            let np = norm(p)
            guard np.count >= 3 else { continue }
            if hay.contains(np) { hit += 1; continue }
            // 中文没有词边界，整串包含就算
            if containsCJK(np), haySquashed.contains(np.replacingOccurrences(of: " ", with: "")) {
                hit += 1
            }
        }
        return Double(hit) / Double(probes.count)
    }

    static func words(of raw: String) -> [String] {
        let noise: Set<String> = [
            "xxx", "mp4", "mkv", "avi", "wmv", "mov", "m4v", "ts",
            "2160p", "1080p", "720p", "480p", "4k", "8k", "uhd", "fhd", "hdr", "hdr10",
            "x264", "x265", "h264", "h265", "hevc", "avc", "aac", "ac3", "dts", "10bit",
            "web", "webrip", "webdl", "bluray", "bdrip", "remux", "hdtv", "uncensored",
            "censored", "leak", "repack", "proper", "60fps", "part", "cd1", "cd2",
            "无码", "有码", "流出", "字幕", "中字", "中文字幕", "合集", "完整版", "高清", "原档"
        ]
        var s = raw
        if let dot = s.lastIndex(of: "."), s.distance(from: s.startIndex, to: dot) > 3 {
            let ext = s[s.index(after: dot)...].lowercased()
            if ["mp4", "mkv", "avi", "wmv", "mov", "ts", "m4v"].contains(ext) {
                s = String(s[..<dot])
            }
        }
        let parts = s.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
            .filter { $0.count >= 3 && !noise.contains($0) && Int($0) == nil && Double($0) == nil }
        var out: [String] = []
        for p in parts where !out.contains(p) { out.append(p) }
        return Array(out.prefix(10))
    }

    /// 场景名：把厂牌、日期、分辨率、番号这些去掉，剩下的就是片名本体
    static func sceneWords(from raw: String) -> String {
        var s = raw
        let strips = ["2160p", "1080p", "720p", "4k", "uhd", "x264", "x265", "h265", "h264",
                      "web-dl", "webdl", "web", "bluray", "mp4", "mkv", "中文字幕", "中字",
                      "无码", "有码", "流出", "高清", "原档"]
        for w in strips {
            s = s.replacingOccurrences(of: w, with: " ", options: .caseInsensitive)
        }
        let wordsList = s.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        // 日期和三位以上纯数字当噪音
        let kept = wordsList.filter { w in
            if w.count >= 8, w.allSatisfy({ $0.isNumber }) { return false }
            if w.count == 4, w.allSatisfy({ $0.isNumber }) { return false }
            return true
        }
        return kept.joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }

    static func norm(_ s: String) -> String {
        let lower = s.lowercased()
        var out = ""
        var lastSpace = false
        for ch in lower {
            if ch.isLetter || ch.isNumber {
                out.append(ch)
                lastSpace = false
            } else if !lastSpace {
                out.append(" ")
                lastSpace = true
            }
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    static func containsCJK(_ s: String) -> Bool {
        s.unicodeScalars.contains { $0.value >= 0x4E00 && $0.value <= 0x9FFF }
    }

    private static func containsPhrase(_ hay: String, _ needle: String) -> Bool {
        let h = norm(hay)
        let n = norm(needle)
        guard n.count >= 4 else { return false }
        if h.contains(n) { return true }
        let hs = h.replacingOccurrences(of: " ", with: "")
        let ns = n.replacingOccurrences(of: " ", with: "")
        return ns.count >= 6 && hs.contains(ns)
    }
}
