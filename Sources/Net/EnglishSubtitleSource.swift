import Foundation
import CoreFoundation

/// 欧美片找字幕的最后一站：去通用字幕库找现成的中文字幕。
///
/// 客户端不机翻，所以这里只认「本来就带中文」的条目：
///   1. 条目页里如果带简体/繁体版本 → 直接用（真人译制）
///   2. 只有外文版的 → 判定成没有中文字幕，宁可不下，也不挂外文糊上去
///
/// 只认跟片名对得上的条目；认不出来的宁可不下。
/// 真正的错片防线在 SubtitleAuto 那边：字幕末句时间必须和视频真实时长吻合。
enum EnglishSubtitleSource {

    struct Picked {
        let text: String
        let name: String
        /// true = 条目页里拿到的就是中文版本（不用翻）
        let isChinese: Bool
        let endTime: Double
        let startTime: Double
    }

    static let ua = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
    private static var host: String { SiteConfig.base("subtitlecat.host") }

    /// 同一部片在一次播放里会被问两遍：一遍「先垫英文字幕」，一遍机翻那条链。
    /// 每次真去 subtitlecat 抓一遍要好几秒，所以按查询词缓存十分钟。
    private static var memo: [String: (at: Date, picked: Picked)] = [:]
    private static let memoLock = NSLock()

    static func subtitle(queries: [String]) async -> Picked? {
        let key = (queries.first ?? "").lowercased().trimmingCharacters(in: .whitespaces)
        if !key.isEmpty {
            memoLock.lock()
            let hit = memo[key]
            memoLock.unlock()
            if let hit, Date().timeIntervalSince(hit.at) < 600 { return hit.picked }
        }
        let result = await subtitleUncached(queries: queries)
        if let result, !key.isEmpty {
            memoLock.lock()
            memo[key] = (Date(), result)
            memoLock.unlock()
        }
        return result
    }

    private static func subtitleUncached(queries: [String]) async -> Picked? {
        var hits: [SubtitleSearch.Hit] = []
        var seenTitles = Set<String>()

        for q in queries {
            let found = await SubtitleSearch.search(q)
            for h in found where !seenTitles.contains(h.title) {
                seenTitles.insert(h.title)
                hits.append(h)
            }
            // 以前这里是「凑够 12 条就不再往下问」，但带厂牌那条查询一次就回 120 条
            // 同厂牌无关片 —— 后面的精确查询（去掉厂牌那版）根本没机会跑。
            // 现在每个查询都问，只用一个足够大的上限兜住请求量。
            if hits.count >= 60 { break }
        }
        guard !hits.isEmpty else { return nil }

        let words = queryWords(queries.joined(separator: " "))
        hits.sort { a, b in
            let oa = overlap(a.title, words)
            let ob = overlap(b.title, words)
            if oa != ob { return oa > ob }
            return a.score > b.score
        }

        // 最多翻 8 个条目，但「找到第一个能下的」不等于「找到最好的」：
        // 实测同一部片在站上有三四个同名片条目，中文版常常不在第一个里。
        // 所以先扫几条专门找中文，找到立刻用；一条中文都翻不出来，
        // 再把最先拿到的英文版交出去（不让人干等一下午）。
        var english: Picked?
        var scanned = 0
        for hit in hits.prefix(8) {
            guard let page = await fetchPage(hit: hit) else { continue }
            let versions = parseVersions(page)
            guard !versions.isEmpty else { continue }
            scanned += 1

            // 后缀只用来排先后，**真正的语种看内容**：
            // subtitlecat 上标着 -en 的文件里，经常装的是中文（原作者上传的中文版），
            // 也见过一版里混着俄语/阿拉伯语的机翻垃圾。照着后缀信它，
            // 中文版会被当英文送去翻（翻不动），垃圾版会把一屏对白污染掉。
            // 顺序：中文后缀的优先试，然后英文后缀的，最后试那些没标清楚的。
            let ordered = versions.sorted { a, b in
                if a.rank != b.rank { return a.rank > b.rank }
                return a.path.count < b.path.count
            }
            for v in ordered.prefix(4) {
                guard let p = await payload(path: v.path, name: hit.title) else { continue }
                if p.isChinese { return p }
                if english == nil { english = p }
            }
            // 连着翻三条都没中文，多半这部本来就没有中文版，别再拖着
            if scanned >= 3 { break }
        }
        return english
    }

    // MARK: - 条目页

    private struct Version {
        let path: String
        let lang: String     // zh / en / ""
        let rank: Int
    }

    /// 条目页里的文件名经常带空格（`MyPervyFamily - Melissa Stratton - ...-en.srt`），
    /// 直接拼进 URL() 会返回 nil，这条字幕就永远抓不到——必须按路径转义一次。
    private static func makeURL(_ path: String) -> URL? {
        let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        return URL(string: host + encoded)
    }

    private static func fetchPage(hit: SubtitleSearch.Hit) async -> String? {
        guard let url = makeURL(hit.pagePath) else { return nil }
        guard let data = await get(url) else { return nil }
        return SubtitleSearch.decode(data)
    }

    private static func parseVersions(_ html: String) -> [Version] {
        guard let re = try? NSRegularExpression(
            pattern: "href=\"(/subs/[0-9]+/[^\"]+?\\.(?:srt|ass|ssa|vtt))\"",
            options: [.caseInsensitive]) else { return [] }
        let ns = html as NSString
        var out: [Version] = []
        var seen = Set<String>()

        for m in re.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            let path = ns.substring(with: m.range(at: 1))
            guard !seen.contains(path) else { continue }
            seen.insert(path)
            let lower = path.lowercased()

            var lang = ""
            var rank = 0
            if lower.contains("-zh-cn") || lower.contains("-chs") || lower.contains("-cn.srt")
                || lower.contains("-cn.ass") || lower.contains("-cn.vtt") {
                lang = "zh"; rank = 100
            } else if lower.contains("-zh-tw") || lower.contains("-cht") {
                lang = "zh"; rank = 80
            } else if lower.contains("-zh.") || lower.contains("chinese") || lower.contains("中文") {
                lang = "zh"; rank = 90
            } else if lower.contains("-en.srt") || lower.contains("-en.ass") || lower.contains("-en.vtt")
                || lower.contains("-eng") || lower.contains("/en.") {
                lang = "en"; rank = 60
            }
            guard !lang.isEmpty else { continue }
            // 中文条目被翻成别语言的（-cn 开头那种）不要
            if lang == "zh", lower.contains("-cn-") { continue }
            out.append(Version(path: path, lang: lang, rank: rank))
        }
        return out
    }

    private static func payload(path: String, name: String) async -> Picked? {
        guard let url = makeURL(path) else { return nil }
        guard let data = await get(url) else { return nil }
        let text = SubtitleSearch.decode(data)
        guard text.count > 120, text.contains("-->") else { return nil }
        let cues = SubtitleAuto.cueCount(text)
        guard cues >= 10 else { return nil }
        let end = SubtitleSearch.lastCueEnd(text)
        guard end > 60 else { return nil }

        // 看内容判语种，不看后缀。判不出（俄语、阿拉伯语、几种语言混在一起）
        // 就整条丢掉——这种源挂上去比没字幕更糟。
        guard let lang = detectLanguage(text) else { return nil }
        return Picked(text: text,
                      name: (path as NSString).lastPathComponent,
                      isChinese: lang == "zh",
                      endTime: end,
                      startTime: SubtitleSearch.firstCueStart(text))
    }

    /// 返回 "zh" / "en"；判不出来返回 nil（混语言、乱码、别的语种）
    private static func detectLanguage(_ text: String) -> String? {
        var han = 0
        var latin = 0
        var foreign = 0
        for ch in text {
            guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { continue }
            let v = scalar.value
            if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) {
                han += 1
            } else if (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v) {
                latin += 1
            } else if (0x0400...0x04FF).contains(v)      // 西里尔
                || (0x0600...0x06FF).contains(v)         // 阿拉伯
                || (0x0590...0x05FF).contains(v)         // 希伯来
                || (0x0E00...0x0E7F).contains(v)         // 泰
                || (0xAC00...0xD7AF).contains(v) {       // 韩
                foreign += 1
            }
        }
        let total = han + latin + foreign
        guard total > 150 else { return nil }
        let hanRatio = Double(han) / Double(total)
        let latinRatio = Double(latin) / Double(total)
        // 别的文字超过一成 = 这条混了语言，不要
        if Double(foreign) / Double(total) > 0.10 { return nil }
        // 汉字占多数 = 中文；字母占多数 = 英文（名称、拟声词里夹几个汉字不算）
        if hanRatio >= 0.35 { return "zh" }
        if latinRatio >= 0.85 { return "en" }
        return nil
    }

    // MARK: - 网络

    private static func get(_ url: URL) async -> Data? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 18
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("text/html,application/xhtml+xml,*/*", forHTTPHeaderField: "Accept")
        req.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return nil }
        return data
    }

    // MARK: - 片名比对

    private static func queryWords(_ q: String) -> Set<String> {
        let parts = q.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        return Set(parts.map(String.init).filter { $0.count > 2 })
    }

    private static func overlap(_ title: String, _ words: Set<String>) -> Int {
        guard !words.isEmpty else { return 0 }
        let parts = title.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        let set = Set(parts.map(String.init).filter { $0.count > 2 })
        return set.intersection(words).count
    }
}
