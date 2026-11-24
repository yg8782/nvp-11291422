import Foundation

/// JAV 中文字幕站（javsubtitle.com）的客户端。
///
/// 片子文件名里带番号 → 拿番号问这个站 → 它给简/繁中文 VTT → 下载直接挂到播放器。
/// 这是「JAV 专门」的那一路，命中率比通用字幕库高得多。
enum JavSubtitleSource {

    struct Sub {
        let text: String
        let name: String
        let lang: String
        /// 字幕最后一句的时间点，用来跟视频时长对匹配度
        let endTime: Double
        let startTime: Double
        /// 站点报的片长（秒）。它经常不给，0 = 不知道，改用片库自己的时长
        var durationHint: Double = 0
        /// 这条在站上的字幕 id，用来区分同语言的多个版本
        var subID: String = ""
    }

    static let host = "https://javsubtitle.com"
    private static let ua = "NightVault/4.0 (iPad; iOS 16)"

    // 同一次运行里别反复问同一部片
    private static var memo: [String: Sub] = [:]
    private static var misses: Set<String> = []
    private static let lock = NSLock()
    /// 连续切片时别把站问烦：两次请求之间至少隔 0.25 秒
    private static var nextSlot = Date.distantPast

    private static func throttle() async {
        lock.lock()
        let now = Date()
        var wait: TimeInterval = 0
        if nextSlot > now { wait = nextSlot.timeIntervalSince(now) }
        nextSlot = now.addingTimeInterval(wait + 0.25)
        lock.unlock()
        if wait > 0 {
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
        }
    }

    static func fetch(code raw: String) async -> Sub? {
        await candidates(code: raw).first
    }

    // MARK: - 自测（设置页那颗「测一下」按钮用）

    struct Probe {
        var ok: Bool
        var code: String
        var count: Int
        var langs: [String]
        var note: String
    }

    /// 拿一个已知有中文字幕的番号去问一次站，确认这条链路通不通。
    /// 返回里的 count 是「拿到的中文字幕条数」，不是「站上有几部片」。
    static func probe(code raw: String = "SSIS-001") async -> Probe {
        let c = SubtitleSearch.normalize(raw).lowercased()
        lock.lock()
        memo.removeValue(forKey: c)
        misses.remove(c)
        lock.unlock()
        let list = await candidates(code: c)
        if list.isEmpty {
            return Probe(ok: false, code: c, count: 0, langs: [],
                         note: "「\(c)」这次没拿到中文字幕：可能这部站上没收、也可能网络没通。换个番号再测一次看看。")
        }
        var langs: [String] = []
        for s in list where !langs.contains(s.lang) { langs.append(s.lang) }
        let note = "通。拿「\(c)」试到 \(list.count) 条中文字幕（\(langs.joined(separator: " / "))），开播就按这个挂。"
        return Probe(ok: true, code: c, count: list.count, langs: langs, note: note)
    }

    /// 这部片在站上的全部中文字幕（简/繁、可能有好几个版本）。
    /// 一次多拿几条，让上层用时长效验去挑——只拿第一条常常挑到时间轴对不上的那版。
    static func candidates(code raw: String) async -> [Sub] {
        let code = SubtitleSearch.normalize(raw).lowercased()
        // 以前这里要求「至少 4 位且有连字符」，把一整批片子挡在门外：
        // 素人/无码那批的番号常是 `259luxu1054`、`n1234`、`fc2ppv4591021` 这种形状，
        // 归一化后不一定带分隔符。现在只挡掉明显不是番号的短串，
        // 具体能不能查到交给下面几种写法轮着问。
        guard code.count >= 3, code.rangeOfCharacter(from: .decimalDigits) != nil else { return [] }

        lock.lock()
        if let hit = memo[code] { lock.unlock(); return [hit] }
        if misses.contains(code) { lock.unlock(); return [] }
        lock.unlock()

        await throttle()
        // 同一个番号在站上有好几种写法：`ssis-001` / `ssis001` / `ssis_001`、
        // 素人的 `259luxu-1054`、FC2 的 `fc2-ppv-4591021`。以前只问一种，
        // 写法差一个字就当成「站上没这部」，白丢一整批。
        var key = code
        var detail = await movie(key)
        for alt in altSpellings(code) where detail == nil {
            await throttle()
            detail = await movie(alt)
            if detail != nil { key = alt }
        }
        if detail == nil {
            if let alt = await firstMatch(query: code), alt != code {
                await throttle()
                if let d = await movie(alt) { key = alt; detail = d }
            }
        }

        guard let d = detail,
              let subs = d["subtitles"] as? [[String: Any]], !subs.isEmpty else {
            rememberMiss(code)
            return []
        }

        // 只要中文（简体 > 繁体），同分保持站上的原顺序。
        // 这个站不少番号只有英文 / 日文原版：那两种一律不收——
        // 挂上去屏幕上是有字，但一句都读不懂，比没字幕更糟。
        let ranked = subs.enumerated()
            .filter { score($0.element) >= 70 }
            .sorted { a, b in
                let sa = score(a.element), sb = score(b.element)
                if sa != sb { return sa > sb }
                return a.offset < b.offset
            }
            .map { $0.element }
        guard !ranked.isEmpty else {
            rememberMiss(code)
            return []
        }

        // 站点偶尔会给片长，能用就用上（多数时候它不给，靠上层传进来的时长）
        var durationHint = 0.0
        if let n = d["durationMinutes"] as? NSNumber { durationHint = n.doubleValue * 60 }

        var out: [Sub] = []
        for best in ranked.prefix(3) {
            guard let signed = best["vttUrlSigned"] as? String,
                  let url = URL(string: signed.hasPrefix("http") ? signed : host + signed) else { continue }
            guard let data = await getData(url), data.count > 50 else { continue }
            var text = SubtitleSearch.decode(data)
            if text.isEmpty { text = String(data: data, encoding: .utf8) ?? "" }
            // VTT 和 SRT 播放器都吃；有的条目给的是 srt，原样留着
            guard text.contains("-->") else { continue }

            let tag = (best["languageTag"] as? String) ?? "zh"
            let lowTag = tag.lowercased()
            let lowLang = ((best["lang"] as? String) ?? "").lowercased()
            let langText: String
            if lowTag.hasPrefix("ja") || lowLang.contains("japanese") {
                // 日文原版：不是中文字幕，挂不了，但能当精译底稿（日 → 中）
                langText = "日文"
            } else if tag.contains("Hans") || lowLang.contains("simplified") {
                langText = "简体"
            } else if tag.contains("Hant") || lowLang.contains("traditional") {
                langText = "繁体"
            } else {
                langText = "中文"
            }
            let ext = signed.lowercased().contains(".srt") ? "srt" : "vtt"
            out.append(Sub(text: text,
                           name: "\(code).zh.\(ext)",
                           lang: langText,
                           endTime: SubtitleSearch.lastCueEnd(text),
                           startTime: SubtitleSearch.firstCueStart(text),
                           durationHint: durationHint,
                           subID: (best["id"] as? String) ?? ""))
        }

        guard let first = out.first else {
            rememberMiss(code)
            return []
        }
        lock.lock(); memo[key] = first; lock.unlock()
        return out
    }

    // MARK: - 接口

    private static func movie(_ code: String) async -> [String: Any]? {
        guard let url = URL(string: "\(host)/api/movie/\(code)") else { return nil }
        guard let data = await getData(url) else { return nil }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        // 有些返回包了一层
        if let nested = obj["movie"] as? [String: Any] { return nested }
        return obj
    }

    /// 同一个番号在站上可能的几种写法，按「越像站上的写法越前」排。
    /// 只在第一种查不到时才往下试，命中率上去了，请求数也没多多少。
    private static func altSpellings(_ code: String) -> [String] {
        var out: [String] = []
        func add(_ s: String) {
            let v = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !v.isEmpty, v != code, !out.contains(v) else { return }
            out.append(v)
        }
        // 去分隔符 / 换分隔符
        add(code.replacingOccurrences(of: "-", with: ""))
        add(code.replacingOccurrences(of: "-", with: "_"))
        // 素人那批：`259luxu-1054` 站上也写成 `259luxu1054`
        if code.range(of: #"^\d{3}[a-z]+-\d+$"#, options: .regularExpression) != nil {
            add(code.replacingOccurrences(of: "-", with: ""))
        }
        // FC2：`fc2ppv-4591021` → `fc2-ppv-4591021`
        if code.hasPrefix("fc2"), let digits = code.split(separator: "-").last,
           digits.allSatisfy({ $0.isNumber }) {
            add("fc2-ppv-\(digits)")
            add("fc2ppv-\(digits)")
        }
        // 数字在前的番号：`123-abc` 这种反着写的也试一次
        let parts = code.split(separator: "-")
        if parts.count == 2, parts[0].allSatisfy({ $0.isNumber }) {
            add("\(parts[1])-\(parts[0])")
        }
        return out
    }

    private static func firstMatch(query: String) async -> String? {
        guard let enc = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "\(host)/api/movies?q=\(enc)") else { return nil }
        guard let data = await getData(url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = obj["items"] as? [[String: Any]], !items.isEmpty else { return nil }
        // 优先完全同番号的，其次第一个
        if let exact = items.first(where: { (($0["code"] as? String) ?? "").lowercased() == query }) {
            return (exact["code"] as? String)?.lowercased()
        }
        return (items.first?["code"] as? String)?.lowercased()
    }

    private static func getData(_ url: URL) async -> Data? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 18
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        req.setValue("https://javsubtitle.com/", forHTTPHeaderField: "Referer")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return nil }
        return data
    }

    private static func score(_ sub: [String: Any]) -> Int {
        let tag = ((sub["languageTag"] as? String) ?? "").lowercased()
        let lang = ((sub["lang"] as? String) ?? "").lowercased()
        if tag.contains("hans") { return 100 }
        if tag.contains("hant") { return 90 }
        if tag.contains("zh") { return 80 }
        if lang.contains("chinese") && lang.contains("simplified") { return 75 }
        if lang.contains("chinese") { return 70 }
        // 日文原版 / 英文：直接判 0，永远不会被挑中。
        // 客户端只挂中文字幕，日文和英文一律不碰（用户明确要求）。
        return 0
    }

    private static func rememberMiss(_ code: String) {
        lock.lock(); misses.insert(code); lock.unlock()
    }
}
