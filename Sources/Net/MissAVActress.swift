import Foundation

/// missav 条目的女优名。
///
/// 站上片单（home-data）每条都带 actress，missav 这一批没有 ——
/// 列表页只给番号、标题、发行日期，认不出是谁演的。
/// 做法只有一个：某部片的详情页真被打开时，顺手去片源页抓一次，
/// 抓到就按番号存下来，之后「女优收藏」那一格才认得这一部。
///
/// 几条纪律：
///   · 抓到抓不到都不影响播放，这一路是纯附加信息；
///   · 同一个番号只抓一次（成功就存，失败也记下，别每次打开都撞站）；
///   · 走 MissAVGuard 排队，不当成爬虫一样连点。
enum MissAVActress {

    private static let mapKey = "nv.msv.actress.map"
    private static let missKey = "nv.msv.actress.miss"
    /// 本地最多记这么多条，超了就不再往里塞（避免 UserDefaults 无限涨）
    private static let limit = 1500

    /// 已经认出来的女优名（按番号）
    static func cached(_ code: String) -> String? {
        let key = norm(code)
        guard !key.isEmpty else { return nil }
        return stored()[key]
    }

    static func remember(_ name: String, code: String) {
        let n = clean(name)
        let key = norm(code)
        guard !n.isEmpty, !key.isEmpty else { return }
        var map = stored()
        guard map.count < limit || map[key] != nil else { return }
        map[key] = n
        UserDefaults.standard.set(map, forKey: mapKey)
        var miss = missed()
        miss.remove(key)
        UserDefaults.standard.set(Array(miss), forKey: missKey)
    }

    /// 打开详情页时调一次：认过就直接给，没认过就去抓。
    static func fetch(page: String, code: String) async -> String? {
        let key = norm(code)
        guard !key.isEmpty else { return nil }
        if let hit = cached(code) { return hit }
        // 上次就抓空了的，别每次都再撞一遍站
        if missed().contains(key) { return nil }

        guard let html = await loadPage(page) else { return nil }
        guard let name = pick(in: html) else {
            var miss = missed()
            miss.insert(key)
            UserDefaults.standard.set(Array(miss.prefix(4000)), forKey: missKey)
            return nil
        }
        remember(name, code: code)
        return name
    }

    // MARK: - 存储

    private static func norm(_ code: String) -> String {
        code.uppercased().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stored() -> [String: String] {
        (UserDefaults.standard.dictionary(forKey: mapKey) as? [String: String]) ?? [:]
    }

    private static func missed() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: missKey) ?? [])
    }

    // MARK: - 抓页面

    /// 片源页地址：item.pageURL 一般就是站内路径（/cn/xxx-uncensored-leak）。
    /// 域名按 missav 现在这一套顺序试，哪个先给真页面就用哪个。
    private static func loadPage(_ page: String) async -> String? {
        let path: String
        if page.hasPrefix("http") {
            // 已经是完整地址：只取路径，域名照样按当前这套重试
            if let u = URL(string: page) {
                path = u.path.isEmpty ? page : u.path
            } else {
                path = page
            }
        } else {
            path = page.hasPrefix("/") ? page : "/" + page
        }

        for host in MissAVFeed.hosts {
            guard let u = URL(string: host + path) else { continue }
            do { try await MissAVGuard.shared.permit(.page) } catch { return nil }

            var req = URLRequest(url: u)
            req.timeoutInterval = 10
            req.setValue(MissAVSource.webUA, forHTTPHeaderField: "User-Agent")
            req.setValue(MissAVSource.referer, forHTTPHeaderField: "Referer")
            req.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
            req.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")

            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  let http = resp as? HTTPURLResponse,
                  (200...299).contains(http.statusCode) else { continue }
            let html = String(data: data.prefix(900_000), encoding: .utf8) ?? ""
            guard !html.isEmpty else { continue }
            // Cloudflare 挑战页也是 200，认特征话术，换下一个域名
            if html.contains("Just a moment") || html.contains("Attention Required")
                || html.contains("captcha") { continue }
            await MissAVGuard.shared.noteOK()
            return html
        }
        // 抓不到就当没这回事：不 noteBlocked，免得把退避状态带给正在播的片
        return nil
    }

    // MARK: - 从 HTML 里认女优

    /// 认两路：
    ///   1. 页面里女优页的链接（/cn/actress/xxx、/cn/actresses/xxx），取链接文字
    ///   2. meta description 里的「出演：xxx」「女优：xxx」
    /// 只认写字数像人名的（2～24 个字），防止把「女优一览」这种导航项当成名字。
    static func pick(in html: String) -> String? {
        let blocked: Set<String> = ["女优", "女优一览", "出演", "演员", "演出", "全部", "更多",
                                    "无码影片", "中文字幕", "高清", "播放", "详情"]

        let linkPatterns = [
            #"<a[^>]+href="[^"]*/actress(?:es)?/[^"]*"[^>]*>\s*([^<]{2,40})\s*</a>"#,
            #"<a[^>]+href="[^"]*/actress(?:es)?/[^"]*"[^>]*>\s*<(?:span|div|p)[^>]*>\s*([^<]{2,40})\s*<"#
        ]
        for pattern in linkPatterns {
            guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            let ns = html as NSString
            for m in re.matches(in: html, options: [], range: NSRange(location: 0, length: ns.length)) {
                guard m.numberOfRanges >= 2 else { continue }
                let raw = ns.substring(with: m.range(at: 1))
                let name = clean(raw)
                if isNameLike(name), !blocked.contains(name) { return name }
            }
        }

        let metaPatterns = [
            #"<meta[^>]+name="description"[^>]+content="([^"]{10,600})""#,
            #"<meta[^>]+content="([^"]{10,600})"[^>]+name="description""#
        ]
        for pattern in metaPatterns {
            guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            let ns = html as NSString
            guard let m = re.firstMatch(in: html, options: [], range: NSRange(location: 0, length: ns.length)),
                  m.numberOfRanges >= 2 else { continue }
            let desc = ns.substring(with: m.range(at: 1))
                .replacingOccurrences(of: "&amp;", with: "&")
            for mark in ["出演：", "出演:", "女优：", "女优:", "演員：", "演员："] {
                guard let r = desc.range(of: mark) else { continue }
                let rest = desc[r.upperBound...]
                let stop = CharacterSet(charactersIn: "，,。.|｜/、\n")
                let name = clean(String(rest.prefix(40)).components(separatedBy: stop).first ?? "")
                if isNameLike(name), !blocked.contains(name) { return name }
            }
        }
        return nil
    }

    /// 去掉包裹的空白、书名号、括号和常见的「女优」前缀
    private static func clean(_ raw: String) -> String {
        var s = raw
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: "【】[]<>《》()（）·-–—|｜:： "))
        for prefix in ["出演：", "出演:", "女优：", "女优:", "女優：", "女優:"] where s.hasPrefix(prefix) {
            s = String(s.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        }
        // 一行里混着「女优名 其他说明」时，只留最前面那一段
        if let cut = s.range(of: "  ") { s = String(s[..<cut.lowerBound]) }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isNameLike(_ s: String) -> Bool {
        guard s.count >= 2, s.count <= 24 else { return false }
        // 至少得有一个字或数字，纯标点不要
        guard s.rangeOfCharacter(from: .alphanumerics) != nil else { return false }
        // 一整句（带逗号句号）不是名字
        if s.contains("，") || s.contains(",") || s.contains("。") || s.contains("|") { return false }
        return true
    }
}
