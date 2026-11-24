import Foundation
import CoreFoundation

/// 按番号找中文字幕。
///
/// 115 库里的片子文件名基本都带番号（`ABC-123 标题 1080p.mkv`），
/// 拿番号去公开字幕库搜，命中的直接下 srt 落到 App 里，播放时自动挂上。
/// 这条是纯客户端行为，不走站上，也不花 115 的请求额度。
enum SubtitleSearch {

    struct Hit {
        let title: String          // 字幕条目名（subtitlecat 上的原名）
        let pagePath: String       // /subs/230/NTRD-056-CN.html
        let srtPath: String        // /subs/230/NTRD-056-CN-zh-CN.srt
        let lang: String           // zh-CN / zh-TW / cn ...
        var score: Int = 0
    }

    static let ua = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
    private static var host: String { SiteConfig.base("subtitlecat.host") }

    // MARK: - 番号

    /// 从文件名里抠番号，统一成 `ABC-123` 的形状。
    /// 认不出来就返回空串（欧美片很多没有番号，那就按片名搜）。
    /// 规则统一放在 JavCode：网盘里那批超长转存名的番号，播放页兜底、
    /// 免登录索引、字幕搜索都用同一份，免得三处各认出一个不同的番号。
    static func code(from raw: String) -> String {
        JavCode.extract(from: raw)
    }

    /// 番号归一：`ABC123` / `abc-123` / `ABC_123` 都认成 `ABC-123`
    static func normalize(_ code: String) -> String {
        let up = code.uppercased().replacingOccurrences(of: "_", with: "-")
            .replacingOccurrences(of: " ", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if up.contains("-") { return up }
        // 没有分隔符的，从尾巴切出数字
        let digits = up.reversed().prefix { $0.isNumber }.reversed()
        let num = String(digits)
        guard !num.isEmpty, num.count < up.count else { return up }
        let head = String(up.dropLast(num.count))
        return head + "-" + num
    }

    // MARK: - 搜索

    /// 搜中文字幕。命中不了就返回 nil，别猜。
    /// 返回里带上字幕的末句时间，用来跟视频时长核对匹配度。
    /// - Parameter maxTries: 最多进几个条目页找中文版本。欧美片实测一个条目下
    ///   十几种语言里往往没有中文，逐个进去纯属白等，所以那边只试 2 个。
    static func chineseSRT(query rawQuery: String, maxTries: Int = 6) async -> (text: String, name: String, endTime: Double, lang: String)? {
        let q = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q.count >= 3 else { return nil }

        var hits = await search(q)
        if hits.isEmpty {
            // 番号去掉连字符再搜一次（有些库只收 ABC123 这种写法）
            let compact = q.replacingOccurrences(of: "-", with: "")
            if compact != q { hits = await search(compact) }
        }
        guard !hits.isEmpty else { return nil }

        let want = normalize(q)
        hits.sort { a, b in a.score > b.score }
        // 只认跟番号对得上的条目；对不上的宁可不下（挂错字幕比没字幕更糟）
        let tight = hits.filter { h in
            let name = h.title.uppercased()
            let compactWant = want.replacingOccurrences(of: "-", with: "")
            let compactName = name.replacingOccurrences(of: "-", with: "")
            return compactName.contains(compactWant)
        }
        let pool = tight.isEmpty ? hits : tight

        for hit in pool.prefix(max(1, maxTries)) {
            if let sub = await download(hit: hit) { return sub }
        }
        return nil
    }

    /// 抓 subtitlecat 的搜索结果页
    static func search(_ query: String) async -> [Hit] {
        guard let enc = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "\(host)/index.php?search=\(enc)") else { return [] }
        guard let html = await get(url) else { return [] }

        // 结果行：<a href="subs/230/NTRD-056-CN.html">…</a>
        var seen = Set<String>()
        var out: [Hit] = []
        let pattern = "href=\"subs/([0-9]+)/([^\"]+?)\\.html\""
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        let ns = html as NSString
        let compactWant = normalize(query).replacingOccurrences(of: "-", with: "").uppercased()

        for m in re.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            let sid = ns.substring(with: m.range(at: 1))
            let raw = ns.substring(with: m.range(at: 2))
            guard let name = raw.removingPercentEncoding, !name.isEmpty else { continue }
            let key = sid + "/" + name
            if seen.contains(key) { continue }
            seen.insert(key)

            let up = name.uppercased()
            let compact = up.replacingOccurrences(of: "-", with: "")
                .replacingOccurrences(of: "_", with: "")
                .replacingOccurrences(of: " ", with: "")
            var score = 0
            if compact.contains(compactWant) {
                score += 100
            } else {
                // 没有番号的（欧美片）走片名：词对得上才有资格进候选
                let overlap = wordOverlap(name, query)
                if overlap == 0 { continue }
                score += overlap
            }
            // 条目本身就是中文的（-CN / cn / 中文 结尾）加分
            let lower = name.lowercased()
            if lower.hasSuffix("-cn") || lower.hasSuffix(" cn") || lower.hasSuffix("_cn") { score += 40 }
            if lower.contains("zh") || lower.contains("中文") || lower.contains("chs")
                || lower.contains("cht") || lower.contains("chi") { score += 30 }
            if lower.contains("eng") || lower.hasSuffix("-en") { score -= 5 }
            guard score > 0 else { continue }

            out.append(Hit(title: name,
                           pagePath: "/subs/\(sid)/\(raw).html",
                           srtPath: "",
                           lang: "",
                           score: score))
        }
        return out
    }

    /// 片名的词重合度（只看长度 > 2 的词）
    static func wordOverlap(_ a: String, _ b: String) -> Int {
        func words(_ t: String) -> Set<String> {
            let base = (t as NSString).deletingPathExtension.lowercased()
            let parts = base.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            return Set(parts.map(String.init).filter { $0.count > 2 })
        }
        let x = words(a), y = words(b)
        guard !x.isEmpty, !y.isEmpty else { return 0 }
        let common = x.intersection(y).count
        if common >= 3 { return 50 }
        if common == 2 { return 35 }
        if common == 1 { return 18 }
        return 0
    }

    /// 进条目页挑中文字幕文件
    static func download(hit: Hit) async -> (text: String, name: String, endTime: Double, lang: String)? {
        guard let url = URL(string: host + hit.pagePath) else { return nil }
        guard let html = await get(url) else { return nil }

        // 条目页里列着各语言版本：/subs/230/XXX-zh-CN.srt
        let pattern = "href=\"(/subs/[0-9]+/[^\"]+?\\.(?:srt|ass|ssa|vtt))\""
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let ns = html as NSString
        var files: [(path: String, lang: String, score: Int)] = []

        for m in re.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            let path = ns.substring(with: m.range(at: 1))
            let lower = path.lowercased()
            var score = 0
            var lang = ""
            if lower.contains("zh-cn") || lower.contains("-chs") || lower.contains("-cn.srt")
                || lower.contains("-cn.ass") || lower.contains("-cn.vtt") {
                score = 100; lang = "简体"
            } else if lower.contains("zh-tw") || lower.contains("-cht") {
                score = 80; lang = "繁体"
            } else if lower.contains("-zh.") || lower.contains("chinese") || lower.contains("中文") {
                score = 90; lang = "中文"
            } else if lower.contains("-cn-") {
                // 中文原条目被翻成其它语言，这类跳过
                score = 0
            }
            guard score > 0 else { continue }
            files.append((path, lang, score))
        }
        // 没有 zh 版本，但条目本身就是中文原件：直接下它自己
        if files.isEmpty {
            let selfPath = hit.pagePath.replacingOccurrences(of: ".html", with: ".srt")
            let lower = selfPath.lowercased()
            if lower.contains("zh") || lower.contains("-cn.srt") { files.append((selfPath, "中文", 60)) }
        }
        guard let best = files.max(by: { $0.score < $1.score }) else { return nil }
        guard let srtURL = URL(string: host + best.path) else { return nil }
        guard let data = await getData(srtURL) else { return nil }
        let text = decode(data)
        guard !text.isEmpty, text.contains("-->") else { return nil }
        let name = (best.path as NSString).lastPathComponent
        return (text, name, lastCueEnd(text), best.lang)
    }

    /// 字幕最后一句结束在多少秒（判断跟视频时长对不对得上）
    static func lastCueEnd(_ text: String) -> Double {
        parseCues(text).map { $0.end }.max() ?? 0
    }

    /// 字幕第一句从多少秒开始（正常片子不会好几分钟才出第一句）
    static func firstCueStart(_ text: String) -> Double {
        parseCues(text).map { $0.start }.min() ?? 0
    }

    // MARK: - 网络

    private static func get(_ url: URL) async -> String? {
        guard let data = await getData(url) else { return nil }
        return decode(data)
    }

    private static func getData(_ url: URL) async -> Data? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 20
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("text/html,application/xhtml+xml,*/*", forHTTPHeaderField: "Accept")
        req.setValue("zh-CN,zh;q=0.9,en;q=0.7", forHTTPHeaderField: "Accept-Language")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return nil }
        return data
    }

    // MARK: - 编码

    /// srt 的编码五花八门：UTF-8 / UTF-16 / GBK / GB18030 都见过
    static func decode(_ data: Data) -> String {
        if let s = String(data: data, encoding: .utf8) { return s }
        if let s = String(data: data, encoding: .utf16) { return s }
        if let s = String(data: data, encoding: .utf16LittleEndian) { return s }
        let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        if let s = String(data: data, encoding: gb18030) { return s }
        if let s = String(data: data, encoding: .isoLatin1) { return s }
        return ""
    }

    // MARK: - 给网页播放器用的字幕轨

    /// srt/ass 文本 → `[{s,e,t}]` 的 JSON 字符串，直接嵌进网页播的那层字幕
    static func cuesJSON(_ text: String) -> String {
        let cues = parseCues(text)
        guard !cues.isEmpty else { return "[]" }
        return "[" + cues.map { c in
            "{\"s\":\(c.start),\"e\":\(c.end),\"t\":\"\(jsEscape(c.text))\"}"
        }.joined(separator: ",") + "]"
    }

    struct Cue { let start: Double; let end: Double; let text: String }

    static func parseCues(_ text: String) -> [Cue] {
        var out: [Cue] = []
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let blocks = normalized.components(separatedBy: "\n\n")
        for block in blocks {
            let lines = block.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            guard let tIdx = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let timeLine = lines[tIdx]
            let parts = timeLine.components(separatedBy: "-->")
            guard parts.count == 2,
                  let s = parseTime(parts[0]), let e = parseTime(parts[1]) else { continue }
            let body = lines.dropFirst(tIdx + 1)
                .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                .joined(separator: "\n")
                .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                .replacingOccurrences(of: "{\\[^}]*\\}", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { continue }
            out.append(Cue(start: s, end: e, text: body))
        }
        return out
    }

    private static func parseTime(_ raw: String) -> Double? {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
        let parts = t.components(separatedBy: ":")
        guard parts.count >= 2 else { return nil }
        var sec: Double = 0
        for p in parts {
            guard let v = Double(p) else { return nil }
            sec = sec * 60 + v
        }
        return sec
    }

    private static func jsEscape(_ s: String) -> String {
        var out = s
        out = out.replacingOccurrences(of: "\\", with: "\\\\")
        out = out.replacingOccurrences(of: "\"", with: "\\\"")
        out = out.replacingOccurrences(of: "\n", with: "\\n")
        out = out.replacingOccurrences(of: "</", with: "<\\/")
        out = out.replacingOccurrences(of: "\t", with: " ")
        return out
    }
}
