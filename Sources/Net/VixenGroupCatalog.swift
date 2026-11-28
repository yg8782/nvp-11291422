import Foundation

/// Vixen Group 官方总账。
///
/// 为什么要有这一层：用户点出来一个根本性的问题 ——
/// `Vixen / Deeper / Tushy / Tushy Raw / Blacked / Blacked Raw / Milfy / Wifey`
/// **不是八家厂商，是一家 Vixen Group 旗下的八个系列**。
/// 以前靠片名开头那段文字认「这一条属于哪一家」，只要上传的人把系列名写歪了、
/// 或者拿别家的片改了个名字，就会混进这个系列的片区里。
/// 「站上写着 Vixen」这件事本身不是证据。
///
/// 现在改成：拿官网（vixengroup 旗下八个系列站）的真实片单当底账。
/// 一条片只有对得上官网某一场**真实场景**（系列 + 发片日期 + 演员/片名），
/// 才算这个系列的人；封面也换成官网那张，日期用官网的发片日期。
/// 对不上的不进片区 —— 宁可少一部，也不让别家的片挂在这个系列下面。
///
/// 数据在服务器上抓（`nv-vixengroup.json`），客户端只读 + 落盘缓存，断网用上次那份。
struct VGScene: Decodable {
    let id: String
    let series: String
    let date: String       // yyyy-MM-dd（官网的发片日期）
    let title: String
    let models: [String]
    /// 官网**竖版**主图（640×724）
    let cover: String
    /// 官网**横版**那张（1256×704）—— 就是官网列表卡片上用的那张。
    /// 用户要的「封面和官网一致、规格也一致、都是横版」指的就是它。
    /// 老总账里没有这个字段，解不出来就退回竖版，不至于整片没图。
    let wide: String
    /// 官网自己标的「还没发」——预排的场次会提前几天出现在片单里。
    /// 用户原话:「Milfy 是 26 号发不是今天」。预排的不许当「今天的新片」摆出来。
    let up: Bool

    enum CodingKeys: String, CodingKey { case id, series, date, title, models, cover, wide, up }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? ""
        series = (try? c.decode(String.self, forKey: .series)) ?? ""
        date = (try? c.decode(String.self, forKey: .date)) ?? ""
        title = (try? c.decode(String.self, forKey: .title)) ?? ""
        models = (try? c.decode([String].self, forKey: .models)) ?? []
        cover = (try? c.decode(String.self, forKey: .cover)) ?? ""
        wide = (try? c.decode(String.self, forKey: .wide)) ?? ""
        up = (try? c.decode(Bool.self, forKey: .up)) ?? false
    }

    /// 要显示的那张：有官网横版就用横版，没有退回竖版。
    var displayCover: String { wide.isEmpty ? cover : wide }

    /// 官网横版原图的规格（1256 × 704）。卡片框、详情页都按这个比例摆，
    /// 这样官网那张图整张铺进去、一个像素都不裁。
    static let wideAspect: CGFloat = 1256.0 / 704.0

    /// 官网**竖版**主图的规格（640 × 724）。欧美那张卡片本来就是竖的，
    /// 拿竖版原图直接铺，不裁不变形。
    static let portraitAspect: CGFloat = 640.0 / 724.0
}

final class VixenGroupCatalog {

    static let shared = VixenGroupCatalog()

    /// 这八个是**系列**，不是厂商。整组只有一个厂商：Vixen Group。
    static let seriesNames = ["Blacked", "Blacked Raw", "Tushy", "Tushy Raw",
                              "Vixen", "Deeper", "Milfy", "Wifey"]

    /// 官网的日期按美国时间算。
    /// 北京这边 25 号早上，洛杉矶还在 24 号傍晚——拿北京日期去卡「今天发没发」，
    /// 就会把官网预排的下一场当成今天的新片。
    static func usTodayString() -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/Los_Angeles") ?? TimeZone(secondsFromGMT: -8 * 3600)!
        let c = cal.dateComponents([.year, .month, .day], from: Date())
        return String(format: "%04d-%02d-%02d", c.year ?? 1970, c.month ?? 1, c.day ?? 1)
    }

    static let readyNote = Notification.Name("nv.vixenCatalogReady")

    /// 官网那一份（缓存优先，进页面就能用）
    private(set) var ready = false
    private(set) var sceneCount = 0
    private(set) var updated = ""
    /// 官网**已经发布**的最新一场的日期（yyyy-MM-dd，美国时间口径）。
    ///
    /// 这一项是给顶栏用的：以前顶栏显示的是「片墙索引里 8 系列最新到哪天」，
    /// 索引天生滞后一两天，用户看到的就是「官网天天更新，客户端永远停在 11-24」。
    /// 现在官网日期和墙上日期分开写，一眼能看出是「站上还没搬」还是「客户端没更新」。
    private(set) var newestReleasedDay = ""
    /// 这份数据打哪来：「内置」/「联网更新」
    private(set) var source = ""

    private struct Entry {
        let scene: VGScene
        let nt: String            // 片名规范化（只留字母数字）
        let tokens: Set<String>   // 片名里长度 > 3 的词
        let models: [String]      // 演员名规范化
    }

    private var entries: [Entry] = []
    private var bySeries: [String: [Entry]] = [:]
    private var bySeriesDate: [String: [Entry]] = [:]
    /// 系列 → 片名里的词 → 这个系列里带这个词的场次下标。
    ///
    /// 2026-11-26 加的。`compute` 的第 ② 步（片名里的日期对不上官网时，退回整个系列找）
    /// 以前是把整个系列几百上千场**逐场打分**：Blacked 823 场、Tushy 681 场，
    /// 一场一场跑 `nt.contains(演员名)` + 词表比较，一条片就是 5 毫秒。
    /// 自检里「欧美TVB 区 去重 2448ms」就是这一坨 —— 那一格四百多条片，每条都要认厂牌。
    /// 现在先按词把候选缩到「跟这条片撞得上几个词的」，再打分（几十条而不是上千条）。
    private var bySeriesToken: [String: [String: [Int]]] = [:]
    private var byID: [String: VGScene] = [:]
    private var cache: [String: VGScene?] = [:]
    private let lock = NSLock()
    private var loading = false

    private init() {
        // 1.3MB / 3910 场的 JSON 解析 + 建索引要 400ms 左右。
        // 以前全压在 init 里，而 `shared` 是主线程第一次认厂牌时碰到的 ——
        // 模拟器实测：启动 0.5 秒那一下主线程被按了 400ms，就是它。
        // 现在解析挪到后台，界面先出来；装好了发 readyNote，
        // 主屏 / 片墙本来就在听这条通知，会自己重算一遍。
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.bootstrap()
        }
    }

    private func bootstrap() {
        // ① 包里自带那份（`Resources/vixen-group.json`）—— 永远都在。
        //    用户的要求：官网的数据、封面、发片日期全部写进客户端，
        //    这样以后忘了跑脚本、或者服务器那份地址换了，客户端照样认得这八个系列。
        if let url = Bundle.main.url(forResource: "vixen-group", withExtension: "json"),
           let d = try? Data(contentsOf: url),
           let env = try? JSONDecoder().decode(Envelope.self, from: d),
           !env.scenes.isEmpty {
            install(env.scenes, updated: env.updated ?? "", source: "内置")
        }
        // ② 本机缓存要是比内置的新（以前联网更新过），就用缓存那份
        if let (scenes, upd) = Self.loadCache(), upd > updated {
            install(scenes, updated: upd, source: "联网更新")
        }
        guard ready else { return }
        NotificationCenter.default.post(name: Self.readyNote, object: nil)
    }

    // MARK: - 落盘

    private static var cacheFile: URL? {
        guard let dir = FileManager.default.urls(for: .cachesDirectory,
                                                 in: .userDomainMask).first else { return nil }
        return dir.appendingPathComponent("nv-vixengroup.json")
    }

    private struct Envelope: Decodable {
        let group: String?
        let updated: String?
        let scenes: [VGScene]

        init(from decoder: Decoder) throws {
            // 服务器给的是 {"group":…,"scenes":[…]}；裸数组也认
            if let arr = try? decoder.singleValueContainer().decode([VGScene].self) {
                scenes = arr; group = nil; updated = nil
                return
            }
            let c = try decoder.container(keyedBy: CodingKeys.self)
            scenes = (try? c.decode([VGScene].self, forKey: .scenes)) ?? []
            group = try? c.decode(String.self, forKey: .group)
            updated = try? c.decode(String.self, forKey: .updated)
        }

        enum CodingKeys: String, CodingKey { case group, updated, scenes }
    }

    private static func loadCache() -> ([VGScene], String)? {
        guard let f = cacheFile, let d = try? Data(contentsOf: f),
              let env = try? JSONDecoder().decode(Envelope.self, from: d),
              !env.scenes.isEmpty else { return nil }
        return (env.scenes, env.updated ?? "")
    }

    // MARK: - 取数

    /// 进 App 调一次。有缓存先用着，再去服务器要最新那份。
    func loadIfNeeded(force: Bool = false) async {
        if ready && !force { return }
        lock.lock()
        if loading { lock.unlock(); return }
        loading = true
        lock.unlock()
        defer { lock.lock(); loading = false; lock.unlock() }

        let raw = SiteConfig.base("vixen.catalog")
        guard let u = URL(string: raw), !raw.isEmpty else { return }
        var req = URLRequest(url: u, timeoutInterval: 40)
        req.cachePolicy = force ? .reloadIgnoringLocalCacheData : .useProtocolCachePolicy
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode ?? 0 == 200, data.count > 1000 else { return }
            let env = try JSONDecoder().decode(Envelope.self, from: data)
            guard !env.scenes.isEmpty else { return }
            if let f = Self.cacheFile { try? data.write(to: f, options: .atomic) }
            // 服务器那份不比手上新就别覆盖（内置那份日期相同也算一样）
            guard (env.updated ?? "") >= self.updated || self.sceneCount == 0 else { return }
            install(env.scenes, updated: env.updated ?? "", source: "联网更新")
            NotificationCenter.default.post(name: Self.readyNote, object: nil)
        } catch {
            // 网络不通就用缓存那份，别把已经有的一屏清空
        }
    }

    private func install(_ scenes: [VGScene], updated: String, source: String) {
        var list: [Entry] = []
        list.reserveCapacity(scenes.count)
        var bs: [String: [Entry]] = [:]
        var bsd: [String: [Entry]] = [:]
        var bst: [String: [String: [Int]]] = [:]
        var ids: [String: VGScene] = [:]
        for s in scenes where !s.id.isEmpty && !s.series.isEmpty {
            let e = Entry(scene: s,
                          nt: Self.norm(s.title),
                          tokens: Set(s.title.lowercased()
                                        .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                                        .map(String.init)
                                        .filter { $0.count > 3 }),
                          models: s.models.map(Self.norm).filter { $0.count >= 4 })
            // 4.334/383：这里必须是「系列内下标」，不是全局 list 下标。
            // 372 那版写成了 `list.count`（全局），而 compute 里拿 tokenIndex 的下标去索引
            // `bySeries[series]`（系列内数组）——Blacked 823 场、Tushy 681 场，
            // 全局下标最高到 3087，一进 compute 就是数组越界，Swift 直接 trap。
            // 377 之后「进去就卡死/闪退」的真病根就是这一行。
            let at = bs[s.series]?.count ?? 0
            list.append(e)
            bs[s.series, default: []].append(e)
            bsd[s.series + "|" + s.date, default: []].append(e)
            // 每场按片名里的词建倒排：同一个词在这个系列里出现在哪几场
            var seen: Set<String> = []
            for t in e.tokens where t.count >= 4 && !seen.contains(t) {
                seen.insert(t)
                bst[s.series, default: [:]][t, default: []].append(at)
            }
            ids[s.id] = s
        }
        lock.lock()
        entries = list
        bySeries = bs
        bySeriesDate = bsd
        bySeriesToken = bst
        byID = ids
        cache.removeAll(keepingCapacity: true)
        sceneCount = list.count
        self.updated = updated
        self.source = source
        ready = !list.isEmpty
        // 最新「已经发出来」的那一天。预排的（还没到日期）不算 —— 官网会提前几天
        // 把下一场挂上去，拿它当「最新」就等于天天显示明天。
        let today = Self.usTodayString()
        var newest = ""
        for e in list where !e.scene.date.isEmpty && e.scene.date <= today {
            if e.scene.date > newest { newest = e.scene.date }
        }
        newestReleasedDay = newest
        lock.unlock()
    }

    /// 给设置页「关于」看的一句话：多少场、哪来的、更新到哪天
    var summary: String {
        guard sceneCount > 0 else { return "还没加载" }
        let src = source.isEmpty ? "内置" : source
        return "\(sceneCount) 场 · \(src) · \(updated)"
    }

    /// 按 id 取官方场景（有的记录只存了 id）
    /// 某一系列里、发片日期落在 [from, through] 这几天的场次，新的在前。
    ///
    /// 片墙顶上那条「官网新片」用它：按日期开窗，而不是拿「墙上最新到哪天」当基准。
    /// 用户点出来的问题就是基准法算不动 —— 索引滞后两天，官网今天发的那场就永远差一截，
    /// 结果是「今天官网新片客户端上根本没更新」。
    func scenes(series: String, from: String, through: String, limit: Int = 6) -> [VGScene] {
        guard !from.isEmpty, !through.isEmpty, from <= through else { return [] }
        lock.lock()
        let list = bySeries[series] ?? []
        lock.unlock()
        var out = list.map(\.scene).filter {
            !$0.cover.isEmpty && $0.date >= from && $0.date <= through
        }
        out.sort { $0.date > $1.date }
        // 一家最多几条就够摆一屏，别把这一排变成官网目录
        return Array(out.prefix(limit))
    }

    /// 某系列里严格晚于 `date` 的最近一场（官网预排的那一场就是它）。
    func nextScene(series: String, after date: String) -> VGScene? {
        lock.lock()
        let list = bySeries[series] ?? []
        lock.unlock()
        return list.map(\.scene).filter { $0.date > date }.sorted { $0.date < $1.date }.first
    }

    func scene(id: String) -> VGScene? {
        lock.lock(); defer { lock.unlock() }
        return byID[id]
    }

    // MARK: - 把一条片对到官网场景

    /// 拿片名（或文件名）对官网。对不上就是 nil —— 对不上不代表这片的系列写错了，
    /// 只代表「官网上没有这一场」，那种片不进系列片区。
    func match(title raw: String) -> VGScene? {
        let key = raw
        if !key.isEmpty {
            lock.lock()
            if let cached = cache[key] { lock.unlock(); return cached }
            lock.unlock()
        }
        let hit = compute(raw)
        if !key.isEmpty {
            lock.lock()
            if cache.count > 4000 { cache.removeAll(keepingCapacity: true) }
            cache[key] = hit
            lock.unlock()
        }
        return hit
    }

    private func compute(_ raw: String) -> VGScene? {
        guard !raw.isEmpty else { return nil }
        var foundSeries = Self.series(in: raw)
        if foundSeries == nil {
            // 片名开头没写厂牌（被字幕组改写过、或者厂牌写在中间）：
            // 整串再认一次。后面第②步的门槛（撞演员名 + 两个片名词 + 领先 3 分）
            // 会兜住误认，不会因为这里放宽就把别家的片挂进来。
            if let v = MagnetParse.studioVerdict(raw), !v.isEmpty { foundSeries = v }
        }
        guard let series = foundSeries else { return nil }
        lock.lock()
        let pool = bySeries[series] ?? []
        let index = bySeriesDate
        let tokenIndex = bySeriesToken[series] ?? [:]
        lock.unlock()
        guard !pool.isEmpty else { return nil }

        let nt = Self.norm(raw)
        let tt = Set(raw.lowercased()
                        .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                        .map(String.init)
                        .filter { $0.count > 2 })
        let day = MagnetParse.date(raw)

        //  ① 先在发行日期附近找（±1 天）
        //
        // 以前是 ±3 天、门槛 4 分：只要片名里碰上一个常见人名就能挂到隔壁那场上去。
        // 用户点出来的正是这个 ——「这个站上挂着 Milfy 的片，跟 Vixen 官网那个 Milfy
        // 系列根本不是一回事」（网上另有一家也叫 Milfy 的厂商）。
        // 现在收紧到 ±1 天，而且要真撞到片名里的词（或者两个演员名）才算。
        if !day.isEmpty, let d = Self.day(day) {
            var cands: [Entry] = []
            for k in -1...1 {
                guard let dd = Calendar(identifier: .gregorian)
                    .date(byAdding: .day, value: k, to: d) else { continue }
                cands += index[series + "|" + Self.stamp(dd)] ?? []
            }
            if let best = Self.best(cands, nt: nt, tt: tt, day: day),
               best.0 >= 6, best.1 >= 1 || best.0 >= 10 {
                return best.2.scene
            }
        }

        //  ①½ 「系列 + 发片日期」精确命中。
        //
        //  115 里的中文合集 / 字幕组文件名被改写过（`[中文字幕]Blacked.19.08.03.…`），
        //  片名词跟官网英文 title 撞不上两个，第①步虽然日期对得上、却过不了分数门槛，
        //  结果整区没有官图、只有抽帧甚至空白 —— 用户报的「欧美TVB 中文合集封面不显示」。
        //
        //  同一系列同一天，官网通常只有一场：日期本身就是硬证据，唯一一场直接用。
        //  同一天不止一场时，仍然要求片名 / 演员名有实打实的证据，宁缺勿错。
        if !day.isEmpty, let exact = index[series + "|" + day], !exact.isEmpty {
            if exact.count == 1 { return exact[0].scene }
            if let best = Self.best(exact, nt: nt, tt: tt, day: day),
               best.0 >= 6, best.1 >= 1 || best.0 >= 10 {
                return best.2.scene
            }
        }

        //  ② 日期对不上（站上写的日期和官网差得远、或者片子重命名过）：
        //     退回整个系列里找，但必须撞到官网写的演员名，而且只能有一个明显最像的。
        //     这一步是「宁可少一部，也别串系列」的最后一道，门槛比第①步更高。
        // 先按词倒排把候选缩下来：只扫「跟这条片至少撞上一个词」的场次。
        // 一个都撞不上就没必要打分（打出来也全是 0 分 / 只有日期分）。
        var seen = Set<Int>()
        var cand: [Entry] = []
        for t in tt {
            // 钳位是兜底：以后谁再改倒排的建法，也不许因为一个坏下标把整个 App trap 掉。
            for i in tokenIndex[t] ?? [] where i >= 0 && i < pool.count && seen.insert(i).inserted {
                cand.append(pool[i])
            }
        }
        guard !cand.isEmpty else { return nil }
        // 撞上的词特别多（比如满屏都是 amalia / davis 这种常见人名）时给个上限，
        // 别让一次查询又退化成全系列扫描；这种片第一步按日期基本都能命中。
        if cand.count > 900 { cand = Array(cand.prefix(900)) }
        var scored: [(Int, Int, Entry)] = []
        scored.reserveCapacity(cand.count)
        for e in cand {
            let s = Self.score(e, nt: nt, tt: tt, day: day)
            scored.append((s.0, s.1, e))
        }
        scored.sort { $0.0 > $1.0 }
        guard let top = scored.first else { return nil }
        let second = scored.count > 1 ? scored[1].0 : -1
        // 门槛 8 分 + 至少撞上两个片名词（或 10 分以上，等于两个演员名都对上），
        // 而且要领先第二名 3 分以上 —— 两条都不满足就宁可判「官网上没有这一场」。
        if top.0 >= 8, top.1 >= 2 || top.0 >= 10, top.0 >= second + 3 {
            return top.2.scene
        }
        return nil
    }

    /// (总分, 片名撞上的词数, 场景)。以前只回 (分, 场景)，调用处想按「撞了几个词」
    /// 卡一道就没得用 —— 现在一并带回来。
    private static func best(_ cands: [Entry], nt: String, tt: Set<String>, day: String) -> (Int, Int, Entry)? {
        var best: (Int, Int, Entry)?
        for e in cands {
            let s = score(e, nt: nt, tt: tt, day: day)
            if best == nil || s.0 > best!.0 { best = (s.0, s.1, e) }
        }
        return best
    }

    /// (总分, 片名撞上的词数)
    private static func score(_ e: Entry, nt: String, tt: Set<String>, day: String) -> (Int, Int) {
        var sc = 0
        for m in e.models where m.count >= 4 {
            if nt.contains(m) { sc += 5 }
        }
        var hit = 0
        for w in e.tokens where tt.contains(w) { hit += 1 }
        sc += hit
        if !day.isEmpty, e.scene.date == day { sc += 3 }
        return (sc, hit)
    }

    // MARK: - 小工具

    /// 片名开头那一段属于哪个系列（跟片墙的认厂口径同一套表）
    static func series(in raw: String) -> String? {
        if let s = MagnetParse.studioLeading(raw), !s.isEmpty { return s }
        return nil
    }

    /// 规范化：只留小写字母数字
    static func norm(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for ch in s.lowercased() where ch.isLetter || ch.isNumber { out.append(ch) }
        return out
    }

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static func day(_ s: String) -> Date? { dayFormatter.date(from: s) }

    static func stamp(_ d: Date) -> String { dayFormatter.string(from: d) }
}
