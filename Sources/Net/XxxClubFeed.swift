import Foundation

/// 片墙的「离线索引」：服务器每天抓好的那份片单。
///
/// 为什么要有这一层：以前片墙和搜索都是**在手机里现场打开网页抓**。
/// 站点一回 502、或者撞上人机验证，页面就是空的 —— 表现出来就是
/// 「搜什么都说没搜到」「墙上永远是那两个旧的」。
///
/// 现在改成：抓取在服务器上做，客户端只读这一份 JSON（几 MB，走系统缓存），
/// 搜索直接在这份索引里做，断网也能搜、也不用等网页慢慢渲染。
/// 现场抓仍然保留，作为「索引里没有这部片」时的兜底。
struct XxxClubFeedItem: Decodable {
    let infohash: String
    let title: String
    let magnet: String
    let poster: String
    let shots: [String]
    let quality: String
    let size: String
    let date: String
    let cast: [String]
    let page: String
    /// 站上什么时候上的（和老记录里的 date 分开：date 是发行日期）
    let added: String
    /// Vixen Group 官网核过的系列（空 = 没核过，不进系列片区）
    let series: String
    /// 官网场景 id / 官网场景名
    let vg: String
    let vgTitle: String
    /// 站上原来那张图（封面换成官网之后，想回看还能用）
    let sitePoster: String

    enum CodingKeys: String, CodingKey {
        case infohash, title, magnet, poster, shots, quality, size, date, cast, page, added
        case series, vg, vgTitle = "vgtitle", sitePoster = "site_poster"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        infohash = (try? c.decode(String.self, forKey: .infohash)) ?? ""
        title = (try? c.decode(String.self, forKey: .title)) ?? ""
        magnet = (try? c.decode(String.self, forKey: .magnet)) ?? ""
        poster = (try? c.decode(String.self, forKey: .poster)) ?? ""
        shots = (try? c.decode([String].self, forKey: .shots)) ?? []
        quality = (try? c.decode(String.self, forKey: .quality)) ?? ""
        size = (try? c.decode(String.self, forKey: .size)) ?? ""
        date = (try? c.decode(String.self, forKey: .date)) ?? ""
        cast = (try? c.decode([String].self, forKey: .cast)) ?? []
        page = (try? c.decode(String.self, forKey: .page)) ?? ""
        added = (try? c.decode(String.self, forKey: .added)) ?? ""
        series = (try? c.decode(String.self, forKey: .series)) ?? ""
        vg = (try? c.decode(String.self, forKey: .vg)) ?? ""
        vgTitle = (try? c.decode(String.self, forKey: .vgTitle)) ?? ""
        sitePoster = (try? c.decode(String.self, forKey: .sitePoster)) ?? ""
    }
}

enum XxxClubFeed {

    /// 索引地址（设置页「站点配置」里能改，留空就用内置那一份）。
    static var url: URL? {
        let s = SiteConfig.base("xxxclub.feed")
        guard !s.isEmpty else { return nil }
        return URL(string: s)
    }

    /// 分块索引的清单（几 KB）：先问它「服务器上有几条、最新到哪天」，
    /// 只有真的比本地新，才去下真正的内容块。
    ///
    /// 为什么非要多这一层：整份索引 3.8MB，国内网络抖一下就 30 秒超时，
    /// 超时以后客户端只能拿旧缓存 —— 用户看到的就是「新片日期永远停在 11-24」。
    /// 切块之后最坏的情况也只是少拿最后几块（块是「新的在前」排的），
    /// 不会再出现「一条新的都没有」。
    static var manifestURL: URL? {
        guard let u = url else { return nil }
        var s = u.absoluteString
        if let r = s.range(of: "/", options: .backwards) {
            s = String(s[s.startIndex..<r.lowerBound])
        }
        return URL(string: s + "/nvxc/nv-xxxclub-manifest.json")
    }

    /// 落盘位置：取不到网络时拿上次那份顶上，别让片墙空着。
    private static var cacheFile: URL? {
        guard let dir = FileManager.default.urls(for: .cachesDirectory,
                                                 in: .userDomainMask).first else { return nil }
        return dir.appendingPathComponent("nv-xxxclub-feed.json")
    }

    /// 本地这份是哪一版（拿 name/count/maxAdded 对服务器那份）。
    private enum MetaKey {
        static let count = "nv.xc.feed.count"
        static let max = "nv.xc.feed.max"
        static let fp = "nv.xc.feed.fp"
    }

    private struct Envelope: Decodable {
        // 服务器那份是裸数组；以后要是包成 {"items": [...]} 也能认
        let items: [XxxClubFeedItem]

        init(from decoder: Decoder) throws {
            if let arr = try? decoder.singleValueContainer().decode([XxxClubFeedItem].self) {
                items = arr
                return
            }
            let c = try decoder.container(keyedBy: CodingKeys.self)
            items = (try? c.decode([XxxClubFeedItem].self, forKey: .items)) ?? []
        }

        enum CodingKeys: String, CodingKey { case items }
    }

    struct Chunk: Decodable {
        let url: String
        let n: Int
        let last: String
    }

    struct Manifest: Decodable {
        let count: Int
        let maxAdded: String
        let builtAt: Int
        let chunkSize: Int
        let chunks: [Chunk]
        let fingerprint: String
    }

    /// 取索引。返回 (条目, 说明, 是不是真从网上取到的)。
    ///
    /// 第三个值很重要：以前不管取到的是网络还是旧缓存，都把「上次抓取时间」
    /// 往前推 6 小时 —— 于是某一次超时之后，接下来 6 小时都不会再试，
    /// 片墙就死死卡在那一天。现在只有真正从网上取到才记时间。
    static func load(force: Bool = false) async -> (items: [XxxClubFeedItem], note: String, fresh: Bool) {
        let cached = await cachedOffMain()
        let cachedNote = cached.isEmpty ? "" : "上次那份 \(cached.count) 部"

        guard url != nil else {
            return (cached, "没配索引地址，先用上次那份", false)
        }

        // ── 第一优先：manifest + 分块 ──────────────────────────
        if let man = await fetchManifest(force: force) {
            let localCount = UserDefaults.standard.integer(forKey: MetaKey.count)
            let localMax = UserDefaults.standard.string(forKey: MetaKey.max) ?? ""
            let upToDate = !force && man.count == localCount && man.maxAdded == localMax
                && (localCount == cached.count || cached.isEmpty)
            if upToDate {
                return (cached, "索引 \(cached.count) 部 · 最新 \(man.maxAdded)", false)
            }
            let got = await fetchChunks(man, cached: cached)
            if !got.items.isEmpty {
                let day = got.items.compactMap { $0.added.isEmpty ? nil : $0.added }.max() ?? man.maxAdded
                let tail = got.complete ? "" : "（增量 \(got.done)/\(man.chunks.count) 块）"
                return (got.items, "索引 \(got.items.count) 部 · 最新 \(day)\(tail)", got.complete)
            }
            // 块全挂了：退回整份（有些网络环境反而是整份能下来）
        }

        // ── 第二优先：整份索引（老路，兼容自建/改过的地址）──────
        if let whole = await fetchWhole(force: force) {
            return (whole.items, "索引 \(whole.items.count) 部 · 最新 \(whole.maxAdded)", true)
        }

        if cached.isEmpty {
            return ([], "索引没取到（网络不通），等会儿再试", false)
        }
        return (cached, "索引没取到，先用\(cachedNote)", false)
    }

    // MARK: - manifest

    private static func fetchManifest(force: Bool) async -> Manifest? {
        guard let mu = manifestURL else { return nil }
        for attempt in 0..<2 {
            var u = mu
            if force || attempt > 0 {
                let t = Int(Date().timeIntervalSince1970)
                if let v = URL(string: mu.absoluteString + "?t=\(t)\(attempt)") { u = v }
            }
            var req = URLRequest(url: u, timeoutInterval: attempt == 0 ? 15 : 25)
            req.cachePolicy = .reloadIgnoringLocalCacheData
            req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  (resp as? HTTPURLResponse)?.statusCode == 200,
                  !data.isEmpty,
                  let man = try? JSONDecoder().decode(Manifest.self, from: data),
                  !man.chunks.isEmpty else { continue }
            return man
        }
        return nil
    }

    // MARK: - 分块

    /// 按「新的在前」逐块取。任何一块挂了就停（后面的块更旧，没意义），
    /// 已经拿到的照样返回 —— 至少最新那一批进来了。
    private static func fetchChunks(_ man: Manifest,
                                    cached: [XxxClubFeedItem]) async -> (items: [XxxClubFeedItem], done: Int, complete: Bool) {
        var acc: [XxxClubFeedItem] = []
        var seen = Set<String>()
        var done = 0
        for (i, ch) in man.chunks.enumerated() {
            guard let cu = URL(string: ch.url) else { break }
            var part: [XxxClubFeedItem]? = nil
            for attempt in 0..<2 {
                var req = URLRequest(url: cu, timeoutInterval: attempt == 0 ? 25 : 40)
                req.cachePolicy = .reloadIgnoringLocalCacheData
                req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
                guard let (data, resp) = try? await URLSession.shared.data(for: req),
                      (resp as? HTTPURLResponse)?.statusCode == 200, !data.isEmpty else { continue }
                if let list = try? JSONDecoder().decode([XxxClubFeedItem].self, from: data), !list.isEmpty {
                    part = list
                    break
                }
            }
            guard let list = part else {
                // 第一块就挂了 = 这次什么都没拿到，交给整份那条路
                if i == 0 { return ([], 0, false) }
                break
            }
            for it in list where !it.infohash.isEmpty && !seen.contains(it.infohash) {
                seen.insert(it.infohash)
                acc.append(it)
            }
            done += 1
            // 拿到一半就先落盘：中途退出（切页面/杀进程）也不白跑
            if done % 3 == 0 { saveChunksProgress(acc) }
        }
        guard !acc.isEmpty else { return ([], 0, false) }
        saveChunksProgress(acc)
        if done == man.chunks.count {
            UserDefaults.standard.set(acc.count, forKey: MetaKey.count)
            UserDefaults.standard.set(man.maxAdded, forKey: MetaKey.max)
            UserDefaults.standard.set(man.fingerprint, forKey: MetaKey.fp)
        }
        return (acc, done, done == man.chunks.count)
    }

    /// 分块拼起来的这份直接覆盖本地缓存（它比旧缓存新，块也是全量）。
    private static func saveChunksProgress(_ items: [XxxClubFeedItem]) {
        guard let f = cacheFile else { return }
        // 写回和服务器同构的数组，下次启动 cachedItems() 能直接解出来
        let enc = items.map { it -> [String: Any] in
            [
                "infohash": it.infohash, "title": it.title, "magnet": it.magnet,
                "poster": it.poster, "shots": it.shots, "quality": it.quality,
                "size": it.size, "date": it.date, "cast": it.cast, "page": it.page,
                "added": it.added, "series": it.series, "vg": it.vg,
                "vgtitle": it.vgTitle, "site_poster": it.sitePoster
            ]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: enc, options: []) else { return }
        try? data.write(to: f, options: .atomic)
    }

    // MARK: - 整份（老路）

    private static func fetchWhole(force: Bool) async -> (items: [XxxClubFeedItem], maxAdded: String)? {
        guard var u = url else { return nil }
        if force {
            let t = Int(Date().timeIntervalSince1970)
            let sep = (u.query?.isEmpty == false) ? "&" : "?"
            if let v = URL(string: u.absoluteString + sep + "t=\(t)") { u = v }
        }
        for attempt in 0..<2 {
            var req = URLRequest(url: u, timeoutInterval: attempt == 0 ? 45 : 70)
            req.cachePolicy = force || attempt > 0 ? .reloadIgnoringLocalCacheData : .useProtocolCachePolicy
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            req.setValue("no-cache", forHTTPHeaderField: "Pragma")
            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  (resp as? HTTPURLResponse)?.statusCode == 200, !data.isEmpty,
                  let env = try? JSONDecoder().decode(Envelope.self, from: data),
                  !env.items.isEmpty else { continue }
            if let f = cacheFile { try? data.write(to: f, options: .atomic) }
            let maxAdded = env.items.compactMap { $0.added.isEmpty ? nil : $0.added }.max() ?? ""
            UserDefaults.standard.set(env.items.count, forKey: MetaKey.count)
            UserDefaults.standard.set(maxAdded, forKey: MetaKey.max)
            UserDefaults.standard.set("whole", forKey: MetaKey.fp)
            return (env.items, maxAdded)
        }
        return nil
    }

    /// 上次落盘那份（进页面先上屏用，不等网络）。
    ///
    /// ⚠️ 解码放后台：这份索引 1.6~3.8MB、四千多条，在主线程上解一遍就是一两秒，
    /// 「切到片墙要卡好一阵」有一半是这儿。界面这边只等结果，不占主线程。
    static func cachedItems() async -> [XxxClubFeedItem] { await cachedOffMain() }

    private static func cachedOffMain() async -> [XxxClubFeedItem] {
        await Task.detached(priority: .utility) { cached() }.value
    }

    private static func cached() -> [XxxClubFeedItem] {
        guard let f = cacheFile, let d = try? Data(contentsOf: f),
              let env = try? JSONDecoder().decode(Envelope.self, from: d) else { return [] }
        return env.items
    }
}
