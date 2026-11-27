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

    /// 落盘位置：取不到网络时拿上次那份顶上，别让片墙空着。
    private static var cacheFile: URL? {
        guard let dir = FileManager.default.urls(for: .cachesDirectory,
                                                 in: .userDomainMask).first else { return nil }
        return dir.appendingPathComponent("nv-xxxclub-feed.json")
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

    /// 取索引。返回 (条目, 说明)；网络不通但本地有缓存时也给缓存 + 一句实话。
    static func load(force: Bool = false) async -> (items: [XxxClubFeedItem], note: String) {
        guard var u = url else { return (await cachedOffMain(), "没配索引地址，先用上次那份") }
        // 用户点「更新片单」时再挂一个时间戳：这台站前面有一层 CDN，
        // 光靠请求头有时候还是拿到同一份（返回 304/命中边缘节点）。
        // 静态文件带个没用到的查询串照样是那份文件，但缓存键换了，一定回源。
        if force {
            let t = Int(Date().timeIntervalSince1970)
            let sep = (u.query?.isEmpty == false) ? "&" : "?"
            if let v = URL(string: u.absoluteString + sep + "t=\(t)") { u = v }
        }

        var req = URLRequest(url: u, timeoutInterval: 30)
        req.cachePolicy = force ? .reloadIgnoringLocalCacheData : .useProtocolCachePolicy
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        // 这份索引服务器每天重写一次，但前面还挂着一层 CDN：只按协议缓存策略问，
        // 很可能拿回昨天那份（用户看到的「8 系列新片一直不进来」有一半是这个）。
        // 明确要求中间缓存回源校验，语义上等于「给我最新的」，没更新的才用缓存。
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        req.setValue("no-cache", forHTTPHeaderField: "Pragma")

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200, !data.isEmpty else {
                return (await cachedOffMain(), "索引没取到（\(code)），先用上次那份")
            }
            let env = try JSONDecoder().decode(Envelope.self, from: data)
            guard !env.items.isEmpty else { return (await cachedOffMain(), "索引是空的，先用上次那份") }
            if let f = cacheFile { try? data.write(to: f, options: .atomic) }
            return (env.items, "索引 \(env.items.count) 部")
        } catch {
            let c = await cachedOffMain()
            return (c, c.isEmpty ? "索引没取到（网络不通），等会儿再试" : "网络不通，先用上次那份（\(c.count) 部）")
        }
    }

    /// 上次落盘那份（进页面先上屏用，不等网络）。
    ///
    /// ⚠️ 解码放后台：这份索引 1.6MB、四千多条，在主线程上解一遍就是一两秒，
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
