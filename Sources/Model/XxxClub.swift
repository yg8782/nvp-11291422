import Foundation
import Combine

/// XXXClub 专区。
///
/// 这个站只是磁力索引，没有能直接播的流。所以这里的「在线看」是这么走的：
/// 点一张卡 → 把它的 magnet 丢进 115 云下载 → 后台轮询 → 下完解析出 pickcode →
/// 立刻用现成的 115 直链播放链开播。用户感觉就是「点开就看」，其实后台在下。
///
/// 为什么不自己内嵌 BT：libtorrent 那套要 C++ 桥接，发热掉电明显，tracker/DHT 也得自己扛，
/// 体验大概率不如 115；而 115 的登录态本来就在用户设备上，播放链一行都不用重写。
@MainActor
final class XxxClub: ObservableObject {

    static let shared = XxxClub()

    // MARK: - 对外状态

    @Published private(set) var records: [Record] = [] {
        // 片墙数据一变（入索引 / 下载状态变了 / 清空），借封面的记忆化就整批作废。
        // 放在这儿而不是散在各处调用点：漏一处就是「新片的图永远借不出来」。
        didSet { dropCoverMemo() }
    }
    /// 片墙（records 转成 VideoItem：可播的 source=115，还没下的 source=xxxclub）
    @Published private(set) var cards: [VideoItem] = []
    @Published private(set) var running = false
    @Published private(set) var phase = ""
    @Published private(set) var lastNote = ""
    /// 站点体检的结果（点「查站」才有）。一行一个页面，抓不到片时照着看是哪种情况。
    @Published private(set) var diag: [String] = []
    /// 下完该自动开播的那一条（视图听完自己清掉）
    @Published var readyItem: VideoItem? = nil
    /// 搜索栏里那次搜索的词（空 = 没在搜索态，显示整面片墙）
    @Published private(set) var searchKeyword = ""
    /// 上次搜索命中的 infohash（按搜索结果的顺序）
    @Published private(set) var searchHashes: [String] = []
    /// 上次搜索是「找人」时，这个人名在站上的标准写法（空 = 不是找人 / 认不出来）
    @Published private(set) var searchName = ""
    /// 站上「关键词沾边、但不是这个人」的有多少条（默认不显示，只在说明里报个数）
    @Published private(set) var searchFiltered = 0
    /// 还有下一页可翻（界面上「再搜几页」跟着这个显示）
    @Published private(set) var canSearchMore = false
    /// 翻页用的现场：站点地址 / 模板 / 下一页地址 / 这轮用的几种写法
    private var searchSiteBase = ""
    private var searchTemplate = ""
    private var searchNextURL: String?
    private var searchQueries: [String] = []
    /// 上次合并留下的映射：落选的种子 hash → 片墙上留下的那条 hash
    /// 搜索结果按 hash 回查，合并后要跟着换，否则搜出来的卡片会凭空少几张。
    private var lastAlias: [String: String] = [:]

    /// 离线索引的状态（服务器抓好的那份片单）。空 = 还没取过。
    @Published private(set) var feedNote = ""
    @Published private(set) var feedLoading = false
    @Published private(set) var feedCount = 0

    /// 本机现场抓这一趟的结论（人话，摆一在片墙顶上）。
    /// 「站上没新片」和「App 没去取」以前在界面上长得一模一样，就靠这一行分开。
    @Published private(set) var siteNote = ""
    /// 片单里「站上收录日期」的最后一天（yyyy-MM-dd）。空 = 一条都没有收录日期。
    var newestSiteDay: String {
        records.compactMap { $0.addedAt }.filter { !$0.isEmpty }.max() ?? ""
    }
    /// 索引什么时候取过（秒）。超过 6 小时进页面就顺手更新一次。
    private static let feedAtKey = "nv.xc.feedAt"
    private static var feedAt: Double {
        get { UserDefaults.standard.double(forKey: feedAtKey) }
        set { UserDefaults.standard.set(newValue, forKey: feedAtKey) }
    }

    /// 主库（「欧美TVB」区）刷新通知：那边一变，片墙就重算一次「哪些已经在本地下好了」
    private var libSub: AnyCancellable?

    /// 片墙上「已经在本地（欧美TVB 区）下好、115 直链能播」的那批。
    ///
    /// 用户的口径：8 大厂的新片只要在「欧美TVB」区已经下好、转成 115 直链了，
    /// 就不该再留在 XXXClub 的片墙上当「点开就下」，而应该给一句汉字提示
    /// 「本地已下载完成」，片子本身归到「欧美TVB」区去看。
    /// 这份列表就是那条提示的数据来源，也是提示清单里点开直接播的那一条。
    @Published private(set) var localDone: [XxxClubLocalDone] = []

    /// 片墙的厂牌筛选：空 = 全部，否则只看这一家。
    /// 片墙是混排的（按厂轮转，免得一家刷满屏），想看「某一家这几天上了什么」靠这个。
    @Published var boardStudio: String = ""

    /// 片墙上 8 大厂各几部。固定按 8 家的顺序列，**没货的也列出来写 0** ——
    /// 少的那家就是要补的那家，别让它从界面上悄悄消失（v308 就是这样：
    /// 8 家只出 3 家的片，用户根本看不出另外 5 家是一条没有，还是被筛掉了）。
    private var studioCountStamp = ""
    private var studioCountCache: [XxxClubStudioCount] = []

    func studioCounts() -> [XxxClubStudioCount] {
        // 跟演员栏同一个道理：这是每帧都在算的全表遍历，缓存一份。
        let stamp = "\(cards.count)|\(cards.first?.id ?? "")|\(cards.last?.id ?? "")"
        if stamp == studioCountStamp { return studioCountCache }
        var m: [String: Int] = [:]
        for c in cards where !c.studio.isEmpty { m[c.studio, default: 0] += 1 }
        let out = VideoItem.studios.map { XxxClubStudioCount(studio: $0, count: m[$0] ?? 0) }
        studioCountCache = out
        studioCountStamp = stamp
        return out
    }

    /// 已经下好的那批记录的 infohash。
    /// 片墙渲染时拿它再挡一道 —— 顶栏说「N 部已下载」，墙上就不许还挂着那几条。
    @Published private(set) var localDoneHashes: Set<String> = []

    struct Record: Codable, Identifiable {
        var infohash: String
        var title: String
        var magnet: String
        var cover: String
        /// 详情页的全套截图（第一张通常就是 cover）。
        /// 以前只存 cover 一张，所以片子的图永远是那一张；离线索引里一页能给四五张。
        var imgs: [String]? = nil
        /// "4K" / "1080P" / ""（站上 4K 分类给的就是 4K，标题不写也按 4K 算）
        var quality: String
        var studio: String
        /// yyyy-MM-dd（从片名里认的，认不出就是空）
        var date: String
        /// 站上什么时候上的（yyyy-MM-dd）。片墙按它排，才不会把「今天刚上的一部老片」埋掉。
        var addedAt: String? = nil
        var size: String
        var page: String
        /// 详情页上的演员。空 = 站上没写，那这部就不进演员合集。
        var cast: [String]? = nil
        /// 0 没提交 · 1 离线中 · 2 可播 · -1 失败
        var status: Int
        /// 真 pickcode（可播才填）
        var fileID: String
        /// 网盘里那个文件的真名
        var fname: String? = nil
        /// 点过「现在就看」：下完自动开播
        var wanted: Bool
        var submittedAt: Double
        var note: String
        /// 115 那边这份文件被删了（本机这条「已下载完成」的旧账已经对不上了）。
        /// 卡片上不再写「本地已下载完成」，改写成「115 里已删 · 点开重下」。
        var deletedInCloud: Bool? = nil

        // MARK: - Vixen Group 官网核验
        // 这八个名字是**系列**，不是厂商；整组只有一个厂商 Vixen Group。
        // series 有值 = 这条对上了官网某一场真实场景，片区才认它。
        var series: String? = nil
        var vg: String? = nil
        var vgTitle: String? = nil
        /// 站上原来那张图（封面换官网之后留着回看）
        var sitePoster: String? = nil

        var id: String { infohash }
        var done: Bool { status == 2 && !fileID.isEmpty }
        var people: [String] { cast ?? [] }
    }

    // MARK: - 配置

    private enum Key {
        static let records = "nv.xc.records"
        static let lastFeed = "nv.xc.lastFeed"
        static let page = "nv.xc.page"
        static let only4K = "nv.xc.only4k"
        static let onlyStudios = "nv.xc.onlyStudios"
        /// 上一次「本机直连站点补最新」的时间（秒）。自动版靠它限流，别一进这一区就抓。
        static let deviceFeedAt = "nv.xc.deviceFeedAt"
    }

    /// 「过验证」那一页开哪个地址：用户在设置里粘的那个优先，没粘就用第一个候选。
    static var verifyBase: String {
        MagnetSites.list(from: StudioWeekly.siteRaw).first ?? MagnetSites.primary
    }

    /// 这一区默认只收 4K（用户的口径：只要 4K，别的不要）
    static var only4K: Bool {
        get {
            // 默认开。用户点名的口径是「画质只要 4K，别的厂商片子一律过滤」——
            // 以前默认关着，1080 的杂牌卡就会铺满墙，看起来像「8 系列的新片没进来」。
            if UserDefaults.standard.object(forKey: Key.only4K) == nil { return true }
            return UserDefaults.standard.bool(forKey: Key.only4K)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Key.only4K)
            XxxClub.shared.rebuildCards()
        }
    }

    /// 老版本把这个开关关过的人，装上新版也按新口径走一次（只走一次，之后随你改）
    static func migrateFiltersOnce() {
        let key = "nv.xc.filters.v2"
        guard UserDefaults.standard.string(forKey: key) != "1" else { return }
        UserDefaults.standard.set(true, forKey: Key.only4K)
        UserDefaults.standard.set(true, forKey: Key.onlyStudios)
        UserDefaults.standard.set("1", forKey: key)
    }

    /// 这一区默认只看这 8 家（用户的口径：欧美区只收 8 大厂 4K）。
    /// 名单跟主屏「欧美TVB」厂商筛选、磁力解析里的厂牌表是同一份，不另起一套。
    static let bigStudios: Set<String> = Set(MagnetParse.studioAliases.map { $0.name })

    /// 只看 8 大厂。默认开：站上 4K 最新那批混着各种工作室，
    /// 全倒进片墙会变成「什么片都有」，开着一趟就只留认得出厂牌的那几部。
    static var onlyStudios: Bool {
        get {
            // 默认只看 8 大厂（用户口径）。索引里这 8 家的片是按厂名单独搜过、
            // 抓全了 4K 的那一份，不再出现「整面墙只有几张」。
            if UserDefaults.standard.object(forKey: Key.onlyStudios) == nil { return true }
            return UserDefaults.standard.bool(forKey: Key.onlyStudios)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Key.onlyStudios)
            XxxClub.shared.rebuildCards()
        }
    }

    /// 这条算不算 4K。
    ///
    /// 用户点出来的是这一种：卡片角标明写 1080P，却躺在「只收 4K」的片区里。
    /// 根在这儿 —— 以前只认 `quality` 字段，而这个字段在入库时
    /// 「抓不到画质就一律写成 4K」（见 merge）。于是一堆 1080 的老片被盖上了 4K 章。
    /// 现在片名 / 文件名的证据优先：明写 1080p、720p 的一律不是 4K，不管字段怎么写。
    static func is4K(_ r: Record) -> Bool {
        let hay = (r.title + " " + (r.fname ?? "")).uppercased()
        if hay.contains("1080P") || hay.contains("1080I")
            || hay.contains("720P") || hay.contains("480P") { return false }
        let q = r.quality.uppercased()
        if q.contains("1080") || q.contains("720") || q.contains("480") { return false }
        if q.contains("4K") || q.contains("2160") || q == "UHD" { return true }
        // 字段空着（站上那页没写画质）就看片名：写着 2160p / 4K / UHD 的算
        return hay.contains("2160P") || hay.contains("2160") || hay.contains("4K") || hay.contains("UHD")
    }

    static func isBigStudio(_ name: String) -> Bool {
        !name.isEmpty && bigStudios.contains(name)
    }

    /// 这条记录属于哪个系列。
    ///
    /// 口径（用户亲自纠正过的）：`Vixen / Deeper / Tushy / …` 这八个是
    /// **Vixen Group 一家厂商旗下的八个系列**，不是八家厂。
    /// 「站上写着 Vixen」不算证据 —— 上传的人随手写一个系列名太容易了。
    ///
    /// 所以现在只认一种：`r.series` 有值，也就是这条按官网真实场景核过
    /// （系列 + 发片日期 + 演员/片名全对得上，见 `VixenGroupCatalog`）。
    /// 没核过的返回空，不进系列片区。
    static func studioName(_ r: Record) -> String {
        if let s = r.series, !s.isEmpty, bigStudios.contains(s) { return s }
        if VixenGroupCatalog.shared.ready { return "" }
        // 官网总账还没加载完（冷启动第一眼）：先按片名开头那段占位，
        // 加载完会重算并刷新，这一段只是不让页面空着。
        return MagnetParse.studioLeading(r.title).flatMap { bigStudios.contains($0) ? $0 : nil } ?? ""
    }

    /// 这条是不是官网核过的系列片（片区只认这种）
    static func isVerifiedSeries(_ r: Record) -> Bool {
        guard let s = r.series, bigStudios.contains(s) else { return false }
        return !(r.vg ?? "").isEmpty
    }

    static var lastFeed: Double {
        get { UserDefaults.standard.double(forKey: Key.lastFeed) }
        set { UserDefaults.standard.set(newValue, forKey: Key.lastFeed) }
    }

    private static var page: Int {
        get { max(1, UserDefaults.standard.integer(forKey: Key.page)) }
        set { UserDefaults.standard.set(max(1, newValue), forKey: Key.page) }
    }

    /// 本地最多留多少条（可播的和提交过的一条都不丢，只裁还没动过的）
    private static let maxRecords = 600
    /// 每一趟最多抓多少条详情页（多一条就多一次页面加载，抓太狠会被站拉黑）
    ///
    /// 注意这里是「条」不是「页」：`perRun` 只管这一趟进多少个详情页，
    /// 翻页由「再抓一批」往后推（`Self.page + 1`），本身没有页数上限。
    /// 开了「只看 8 大厂」就多进几个详情页——站上 4K 最新那批里杂牌占多数，
    /// 只取 24 条的话筛完可能只剩两三部，看着像没抓到。
    /// 44 是 v300 提的：同一部片的多个版本会合并成一条，多进几条才凑得出几张不同的卡。
    private static var perRun: Int { onlyStudios ? 44 : 26 }

    /// 搜索一趟最多取几条详情页。搜索结果用户是当场等着的，别拖太久。
    private static let searchDetail = 14

    // MARK: - 初始化

    private init() {
        // 片墙首建（四千多条：解码 → 同片合并 → 逐条建卡 → 建借图索引）
        // 全在这一次 init 里、全在主线程。留两笔痕，卡住时一眼看出是「没进来」
        // 还是「进来了出不去」。
        NVTrace.mark("boot-xxxclub-init-start")
        // 用户口径：这一区只更新 8 大系列、只要 4K、别的厂商一律过滤。
        // 老版本这两个开关是关着的，装上新版先把口径对齐一次。
        Self.migrateFiltersOnce()
        let raw = Self.load()
        let collapsed = Self.collapse(raw)
        records = collapsed.kept.sorted(by: Self.newer)

        // 老记录里厂牌字段可能是空的（抓的时候列表页没给），片名里其实写着厂牌。
        // 这里一次性补齐：否则「只看 8 大厂」会把这些片全挡在片墙外，
        // 看着就像「别的厂根本没抓到新片」。
        var fixed = false
        for i in records.indices where !Self.bigStudios.contains(records[i].studio) {
            let n = Self.studioName(records[i])
            if !n.isEmpty, n != records[i].studio {
                records[i].studio = n
                fixed = true
            }
        }
        // 老版本只按 hash 去重，库里可能已经躺着同片的多条；这次启动顺手合掉
        if fixed || records.count != raw.count { persist() }
        // 主库（「欧美TVB」区）刷新以后重算一次「哪些已经在本地下好了」：
        // 那边新下完一部，这边的片墙就要把对应那张撤下来、改成一句「本地已下载完成」。
        //
        // 4.335/384：首帧之前这条一律不跑。这是启动栈上最贵的一步 ——
        // 主库一千多条逐条问官网总账；377 的崩溃报告里，主线程正停在
        // refreshLocalDone → studioLookup → match → compute 这条链上。
        libSub = NotificationCenter.default.publisher(for: .nvLibraryChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard BootGate.shared.isReleased else { return }
                // 4.336/386：安全模式（上一轮崩过）下片墙这一侧一步都不跑。
                guard !BootGate.shared.safeMode else { return }
                self?.refreshLocalDone()
            }
        // 建卡 + 对齐本地状态，一起等首帧。
        // 用 `XxxClub.shared` 而不是 `self`：BootGate 的回调永远排到主队列下一拍，
        // 那时单例已经建好，不会在 init 里回调到自己身上。
        //
        // 4.339/389：**安全模式也照常排队**（BootGate 会把它扣住不放）。
        // 388 的做法是安全模式直接跳过这一段，结果用户点「进正常界面」之后
        // 主界面挂上了、片墙却永远不建卡 —— 看着就是「进去了，但什么都没有」。
        // 现在扣的是「放行」这一步，不是「排队」这一步。
        BootGate.shared.afterFirstFrame {
            Task { @MainActor in
                // 先让真界面那一帧提交出去，再回来建卡（抢在一起就是「界面先卡一下」）
                try? await Task.sleep(nanoseconds: 220_000_000)
                guard !BootGate.shared.safeMode else { return }
                NVTrace.step("片墙·首帧后建卡")
                XxxClub.shared.rebuildCards()
                NVTrace.step("片墙·本地对齐")
                XxxClub.shared.refreshLocalDone()
                NVTrace.step("片墙·总账核对")
                XxxClub.shared.applyVixenGroupCatalog()
                NVTrace.step("")
            }
        }
        NVTrace.mark("boot-xxxclub-init-done", "\(records.count) 条 · 建卡等首帧")

        // 官网总账加载完（或更新完）：把片墙里的记录按官网重核一遍。
        // 服务器索引带的那些不用重算，只补官方封面/日期；老缓存里没带的在这里补核。
        vgSub = NotificationCenter.default.publisher(for: VixenGroupCatalog.readyNote)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.applyVixenGroupCatalog() }

        // 总账是开机就加载的，可能比这个单例先就绪（缓存那份是同步读的）。
        // 那就现在核一遍，别等下一次通知。
        if VixenGroupCatalog.shared.ready { applyVixenGroupCatalog() }
    }

    private var vgSub: AnyCancellable?

    /// 拿官网总账把片墙记录核一遍。
    ///
    /// 为什么要在客户端再核一次：索引是几天前抓的，可能还是老格式（没有 series 字段）；
    /// 而且用户手上存着的记录更老。这里对不上的就保持「未核验」，
    /// 于是它进不了系列片区 —— 这正是用户要的：宁可少一部，别串系列。
    func applyVixenGroupCatalog() {
        guard VixenGroupCatalog.shared.ready else { return }
        // 这一段要在四千多条记录上逐条对官网（对不上的还要按片名比一轮）。
        // 以前它在主线程跑：总账一就绪、或者一进 XXXClub，界面就被按住几秒 ——
        // 「在线区卡得久、划都划不动」有它一大半。现在整段挪后台，
        // 算完再回主线程一次性落地（落地会顺带重建片墙和封面索引）。
        let snapshot = records
        let head = snapshot.first?.infohash ?? ""
        let tail = snapshot.last?.infohash ?? ""
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var out = snapshot
            var changed = false
            for i in out.indices {
                let r = out[i]
                if let s = r.series, !s.isEmpty, let id = r.vg, !id.isEmpty {
                    // 以前这里是 `guard let scene = scene(id:) else { continue }`：
                    // 总账换了一版、这条 id 在新区总账里已经不存在（或者本来就串进来的），
                    // 它就带着旧的 series 一直挂在片区里 —— 用户说的「不对的没过滤」。
                    // 现在：认不出来的按片名重认一次，重认还认不出就把系列身份撤掉，
                    // 只留在「所有厂商」里，不进八个系列。
                    if let scene = VixenGroupCatalog.shared.scene(id: id) {
                        if !scene.date.isEmpty, out[i].date != scene.date {
                            out[i].date = scene.date; changed = true
                        }
                        let card = scene.cover.isEmpty ? scene.displayCover : scene.cover
                        if !card.isEmpty, out[i].cover != card {
                            if out[i].sitePoster == nil { out[i].sitePoster = out[i].cover }
                            out[i].cover = card; changed = true
                        }
                        continue
                    }
                    if let again = VixenGroupCatalog.shared.match(title: r.title), again.series == s {
                        out[i].vg = again.id
                        out[i].vgTitle = again.title
                        if !again.date.isEmpty { out[i].date = again.date }
                        let card = again.cover.isEmpty ? again.displayCover : again.cover
                        if !card.isEmpty { out[i].cover = card }
                        changed = true
                        continue
                    }
                    // 对不上：撤掉系列身份（记录本身不删，115 已下好的照样能播）
                    out[i].series = nil
                    out[i].vg = nil
                    out[i].vgTitle = nil
                    changed = true
                    continue
                }
                guard let scene = VixenGroupCatalog.shared.match(title: r.title) else { continue }
                out[i].series = scene.series
                out[i].vg = scene.id
                out[i].vgTitle = scene.title
                if out[i].sitePoster == nil { out[i].sitePoster = out[i].cover }
                let card = scene.cover.isEmpty ? scene.displayCover : scene.cover
                if !card.isEmpty { out[i].cover = card }
                if !scene.date.isEmpty { out[i].date = scene.date }
                changed = true
            }
            guard changed else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                // 后台算的时候片单被换过（刷新了索引 / 用户动了状态）：这次结果作废
                guard self.records.count == snapshot.count,
                      self.records.first?.infohash == head,
                      self.records.last?.infohash == tail else { return }
                self.records = out
                // 封面可能整批换成了官网那张：借图索引要重建，不然别的区还借到旧图
                self.coverIndexStamp = ""
                self.save()
            }
        }
    }

    private static func load() -> [Record] {
        guard let d = UserDefaults.standard.data(forKey: Key.records),
              let list = try? JSONDecoder().decode([Record].self, from: d) else { return [] }
        return list.sorted(by: newer)
    }

    private func save() {
        persist()
        // 记录变了（新抓的片 / 状态变了）先重认一遍「哪些已经在本地下好」，
        // 再重建片墙 —— 顺序反了就会出现「明明已经下完，片墙还挂着『点开就下』」。
        refreshLocalDone()
        rebuildCards()
    }

    /// 只落盘、不重算卡片（初始化里用，那时卡片刚建过一遍）。
    ///
    /// 只存「有状态的」那几条（提交过 / 在离线 / 可播 / 点过想看的）。
    /// 片单本身有服务器那份索引兜底，没必要把两千多条目录塞进偏好设置 ——
    /// 两千多条 ≈ 1.7MB，每次都整份重写，老 iPad 上会卡一下。
    private func persist() {
        let keep = records.filter {
            $0.status != 0 || $0.wanted || !$0.fileID.isEmpty || $0.submittedAt > 0
                || $0.deletedInCloud == true
        }
        // 四千条记录的 JSON 编码在主线程上是实打实的几百毫秒，
        // 而 save() 在启动那几秒里会被连着调好几次（灌索引 / 对总账 / 扫本地状态），
        // 一次次摞起来就是「界面出来了、点哪都没反应」。
        // 现在只把最新一份交给后台串行写：不会旧数据盖新数据，也不占主线程。
        Self.persister.push(keep)
    }

    private static let persister = XxxClubPersister(key: Key.records)

    // MARK: - 片墙

    /// 记录 → 卡片。可播的走 115（点开就是现成的直链播放），
    /// 还没下的留在 xxxclub 这一路（点一下才开始离线）。
    /// 卡片缓存：片墙上四千多条，每来一批新片 / 每次本地状态变一下都要重建一遍。
    /// 以前是每条都重新拼一份字典 + 走一遍 VideoItem 解析，主线程上一两秒就没了。
    /// 现在按 infohash 缓存，字段没变直接拿上次那张卡。
    private var cardCache: [String: (sig: String, card: VideoItem)] = [:]

    private static func cardSig(_ r: Record) -> String {
        "\(r.title)|\(r.cover)|\(r.quality)|\(r.date)|\(r.status)|\(r.fileID)|\(r.note)|\(r.series ?? "")|\(r.vg ?? "")|\((r.imgs ?? []).count)|\(r.deletedInCloud == true)"
    }

    private var cardGen = 0

    private func rebuildCards() {
        // 只按日期倒序的话，一家厂牌一晚上连发几部，整屏就全是它
        // （TushyRaw 连着四张，看着像重复，其实是四部不同的片）。
        // 这里先按厂牌分桶，再轮流取：第一屏天然是各家最新一条。
        //
        // 但分桶之前**必须先按发行日期排一遍**：spreadStudios 是「按天切、天序照入参」，
        // 入参是记录数组原本的顺序（入库先后），不是日期顺序。以前漏了这一步，
        // 一部 2021 年的老片被站上今天重搬，天序就跟着它入库的位置往前插
        // —— 顶上一排看到 2021 年的片，就是这儿来的。
        //
        // 4.348/398：这一段也挪后台了。它要对**全部**记录逐条 makeCard（实机 14416 条），
        // 里面还有认厂牌/对官网总账的重活；以前整段压在主线程，和首帧、和播放器抢，
        // 就是「点哪都不动、片子一直加载」。主线程只装结果。
        let recs = records
        let cache = cardCache
        cardGen &+= 1
        let gen = cardGen
        DispatchQueue.global(qos: .userInitiated).async {
            var newCache = cache
            let ordered = recs.compactMap { r -> (record: Record, studio: String, card: VideoItem)? in
                // 已下载的也进 cards：选某一家时要看得见（卡片自己标「本地已下载完成」），
                // 「全部」那一档在视图里再滤掉，跟原来一样。
                let sig = Self.cardSig(r)
                if let hit = newCache[r.infohash], hit.sig == sig {
                    return (r, Self.studioBucket(r), hit.card)
                }
                guard let c = Self.makeCard(r, hideLocal: false) else { return nil }
                newCache[r.infohash] = (sig, c)
                return (r, Self.studioBucket(r), c)
            }
            .sorted { Self.newer($0.record, $1.record) }
            let spread = Self.spreadStudios(ordered.map { (studio: $0.studio, card: $0.card) })
            DispatchQueue.main.async { [weak self] in
                guard let self, gen == self.cardGen else { return }
                self.cardCache = newCache
                self.cards = spread
                self.rebuildCoverIndex()
            }
        }
    }

    // MARK: - 本地已下载（「欧美TVB」区里已经有 115 直链的）

    /// 主库里这条算不算「本地已经下好、能直接播」：
    /// 走 115 直链（id 就是 pickcode）+ 认得出是哪家大厂。
    ///
    /// 画质不在这里挡：「欧美TVB」那个「只收 4K」是给人临时放宽用的开关，
    /// 「已经下载完成」这件事不该跟着它变。
    static func isLocalPlayable(_ it: VideoItem) -> Bool {
        it.source == "115" && !it.id.isEmpty && !it.studio.isEmpty
    }

    /// 判定表：片墙记录 → 主库里那条能直接播的 115 条目。
    /// 做成 static 是因为 `makeCard` 也是 static，而它在 init 里就会被调到
    /// （那时 `shared` 还没造好，走单例会把自己绕进去）。
    private static var localByHash: [String: VideoItem] = [:]
    /// 第一道：厂牌 + 日期 + 片名主体（两边写法一致时直接命中）
    private static var localKeyIndex: [String: [(tokens: [String], item: VideoItem)]] = [:]
    /// 第二道：相邻词对 + 长单词（兜住两边词序、日期写法都不一样的情况）
    private static var localPairIndex: [String: [Int]] = [:]
    private static var localPool: [(tokens: [String], item: VideoItem)] = []
    /// 第三道：厂牌 + **从名字里抠出来的**发行日期。
    ///
    /// 115 条目自带的 `date` 是扫盘那一刻的文件修改时间，跟发行日期能差好几个月，
    /// 拿它去对「同厂同一天」永远对不上 —— 这里一律从片名 / 真名里解析。
    private static var localStudioDateIndex: [String: [(tokens: [String], item: VideoItem)]] = [:]

    /// 没对上的那几部：片墙顶上那句提示点开能看「哪部没认出来、为什么」。
    /// 不猜、不静默 —— 认不出来就让用户看得见，别让他对着「怎么还在墙上」干瞪眼。
    /// 它跟 localDone 是一对，都由这个对象发通知驱动界面；写成 static 的话
    /// 视图里 `club.matchMisses` 编译不过（v311 云端就炸在这里）。
    @Published private(set) var matchMisses: [XxxClubMatchMiss] = []

    static func isLocalDone(_ r: Record) -> Bool {
        localByHash[r.infohash] != nil
    }

    /// 给视图用的最后一道闸：哪怕 cards 因为时序还没重建，也能把已下载的挡在片墙外。
    static func isLocalDone(hash: String) -> Bool {
        localByHash[hash] != nil
    }

    /// 片墙这条对应的主库条目（「欧美TVB」区里那条能直接播的）
    static func localItem(for hash: String) -> VideoItem? {
        localByHash[hash]
    }

    // MARK: - 比对用的词与日期

    /// 只说明「怎么说话」不说明「哪一部」的词。留在里面只会把相似度拉垮或者搅晕。
    private static let matchStop: Set<String> = [
        "and", "the", "with", "for", "her", "his", "into", "from", "out", "off",
        "xxx", "full", "scene", "part", "vol", "new", "hot"
    ]

    /// 片名 → 用来比对的词（去掉单个字母、纯数字、停用词）
    nonisolated private static func matchTokens(_ s: String) -> [String] {
        guard !s.isEmpty else { return [] }
        return CoverStore.titleTokens(s).filter { t in
            if t.count < 2 { return false }
            if t.allSatisfy({ $0.isNumber }) { return false }
            return !matchStop.contains(t)
        }
    }

    /// 统一成 `yyyy-MM-dd`。已经是这个写法的直接收下，其余丢给 MagnetParse 去认。
    nonisolated private static func normDay(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespaces)
        if t.count == 10 {
            let c = Array(t)
            if c[4] == "-", c[7] == "-" { return t }
        }
        return MagnetParse.date(t)
    }

    /// 这部片的发行日期：从片名里解析，其次真名。
    /// **不用 `item.date`** —— 那是 115 里文件的修改时间，不是发行日期。
    nonisolated private static func issueDate(_ it: VideoItem) -> String {
        let a = normDay(it.title)
        if !a.isEmpty { return a }
        let b = normDay(it.fileName)
        if !b.isEmpty { return b }
        // 标题和真名里都抠不出日期时，只能退到扫盘时那个时间 —— 聊胜于无，
        // 但只在前两步都空的时候才用（否则「厂牌+日期」那道会被它带偏）。
        return normDay(it.date)
    }

    private static func issueDate(_ r: Record) -> String {
        let a = normDay(r.title)
        if !a.isEmpty { return a }
        return normDay(r.date)
    }

    private static func studioOf(_ r: Record) -> String {
        MagnetParse.flatLower(studioName(r))
    }

    /// 主库里那批「能直接播的 8 大厂片」→ 三套索引。
    ///
    /// 为什么不止一套：站上抓来的片名是 `Tushy 26 11 22 Jessi Rae …`，
    /// 115 库里同名那部可能是 `Tushy · 2026.11.22 · Jessi Rae …`，
    /// 也可能是 `Sonya Marmelade`（厂牌写在目录上、名字被砍得很短）。
    /// 只按「厂牌 + 日期 + 前两个词」定桶，第二种直接对不上。
    /// 三套索引 + 池子的一份快照。
    /// 4.337/387：建索引这件事在真机上要过一万多条，以前整段压在主线程上，
    /// 跟「壳 → 真界面」那一次挂载抢，抢输了屏幕就永远停在「正在打开…」。
    /// 现在拆成「纯函数算一份 → 回主线程安装」两步，算的那一半在后台队列上跑。
    struct LocalIndex {
        var keyIndex: [String: [(tokens: [String], item: VideoItem)]] = [:]
        var pairIndex: [String: [Int]] = [:]
        var studioDateIndex: [String: [(tokens: [String], item: VideoItem)]] = [:]
        var pool: [(tokens: [String], item: VideoItem)] = []
    }

    nonisolated private static func buildLocalIndex(_ lib: [VideoItem]) -> LocalIndex {
        var keyIdx: [String: [(tokens: [String], item: VideoItem)]] = [:]
        var pairIdx: [String: [Int]] = [:]
        var dateIdx: [String: [(tokens: [String], item: VideoItem)]] = [:]
        var pool: [(tokens: [String], item: VideoItem)] = []

        for it in lib {
            // 词取「片名」和「真名」里词多的那份：115 那条 title 常常是扫盘加工名，
            // 真名反而更接近站上的写法（反过来也一样，所以两个都看）。
            let nt = matchTokens(it.title)
            let nf = matchTokens(it.fileName)
            let tokens = nf.count > nt.count ? nf : nt

            let studio = MagnetParse.flatLower(it.studio)
            let day = issueDate(it)

            let key = filmKey(title: it.displayTitle, studio: it.studio,
                              date: day, fallback: it.id)
            let parts = key.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
            let head = parts.isEmpty ? "" : String(parts[0])
            let body = parts.count > 2 ? String(parts[2]) : ""
            let keyTokens = body.isEmpty ? [] : body.split(separator: "-").map(String.init)
            keyIdx[head + "|" + keyTokens.prefix(2).joined(separator: "-"), default: []]
                .append((keyTokens, it))

            if !studio.isEmpty, !day.isEmpty {
                dateIdx[studio + "|" + day, default: []].append((tokens, it))
            }

            if tokens.count >= 2 {
                let at = pool.count
                pool.append((tokens, it))
                for k in pairKeys(tokens) { pairIdx[k, default: []].append(at) }
            }
        }
        var idx = LocalIndex()
        idx.keyIndex = keyIdx
        idx.pairIndex = pairIdx
        idx.studioDateIndex = dateIdx
        idx.pool = pool
        return idx
    }

    /// 把算好的索引装回去（只在主线程调，主线程那边 `isLocalDone` 都在读它）
    private static func installLocalIndex(_ idx: LocalIndex) {
        localKeyIndex = idx.keyIndex
        localPairIndex = idx.pairIndex
        localStudioDateIndex = idx.studioDateIndex
        localPool = idx.pool
    }

    /// 两边的厂牌都认得出、而且不是同一家 → 一定不是同一部片。
    ///
    /// 站上「Tushy 26 11 02 Jessi Rae First Timer」和 115 里
    /// 「Blacked · 2026.10.01 · Jessi Rae First Timer」片名主体一样，
    /// 但那是两家厂的两部片；只按片名认会把它们并成一部，
    /// 于是片墙上那部还没下的会被误判成「已经下好」直接消失。宁可不认，也不能认错。
    private static func studioCompatible(_ r: Record, _ item: VideoItem) -> Bool {
        let a = studioOf(r)
        let b = MagnetParse.flatLower(item.studio)
        if a.isEmpty || b.isEmpty { return true }
        return a == b
    }

    /// 片墙上这条，在主库里能不能找到「已经下好、能直接播」的同一部片。
    private static func matchLocal(_ r: Record) -> VideoItem? {
        guard !localPool.isEmpty || !localKeyIndex.isEmpty || !localStudioDateIndex.isEmpty else {
            return nil
        }

        let q = matchTokens(r.title)
        let rDate = issueDate(r)
        let rStudio = studioOf(r)

        // 一、厂牌 + 日期 + 片名主体全对上（最硬的一道）。
        //     两边都用**归一后的发行日期**拼 key —— 索引那边也是这么拼的，
        //     直接用 `filmKey(r)` 的话，记录里的日期写法一变就整条对不上。
        let key = filmKey(title: r.title,
                          studio: r.studio.isEmpty ? MagnetParse.studio(r.title) : r.studio,
                          date: rDate,
                          fallback: r.infohash)
        let parts = key.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
        let head = parts.isEmpty ? "" : String(parts[0])
        let body = parts.count > 2 ? String(parts[2]) : ""
        let tokens = body.isEmpty ? [] : body.split(separator: "-").map(String.init)
        let lead = head + "|" + tokens.prefix(2).joined(separator: "-")
        for c in localKeyIndex[lead] ?? [] where sameFilm(c.tokens, tokens) {
            if studioCompatible(r, c.item) { return c.item }
        }

        // 二、厂牌 + 发行日期：同一家厂同一天发的片，库里就这一条 → 直接认。
        //     这一步专门兜「115 那边名字只剩演员名」的情况：
        //     站上 `TushyRaw 26 11 22 Sonya Marmelade Swing And Sweat`，
        //     115 里那条只叫 `Sonya Marmelade`，靠词对永远凑不够，但厂牌和日期是死的。
        if !rDate.isEmpty, !rStudio.isEmpty {
            let bucket = localStudioDateIndex[rStudio + "|" + rDate] ?? []
            if bucket.count == 1 { return bucket[0].item }
            if bucket.count > 1 {
                var best: (item: VideoItem, score: Double)?
                for c in bucket {
                    let s = coverage(q, c.tokens)
                    let score = q.isEmpty ? 0 : Double(s.hits) / Double(max(1, min(q.count, c.tokens.count)))
                    if best == nil || score > best!.score { best = (c.item, score) }
                }
                // 同厂同一天挂着好几部（4K/1080 两条也算），挑名字最像的那条；
                // 一点都对不上就不硬认，免得把没下的片吞掉。
                if let b = best, b.score >= 0.5 { return b.item }
            }
        }

        // 三、词对覆盖：谁把厂牌放前面、谁把人名放前面都能撞上
        guard q.count >= 2, !localPool.isEmpty else { return nil }
        var cands = Set<Int>()
        for k in pairKeys(q) {
            for i in localPairIndex[k] ?? [] { cands.insert(i) }
        }
        guard !cands.isEmpty else { return nil }

        var best: (item: VideoItem, score: Double)?
        for i in cands {
            // 4.336/386：钳位。倒排里存的是池子下标，两边必须是同一份快照；
            // 以后谁再改建法、或者池子在中间被换过，也不许一个坏下标把整个 App trap 掉
            // （383 修的就是这一类，代价是三版闪退）。
            guard i >= 0, i < localPool.count else { continue }
            let c = localPool[i]
            guard studioCompatible(r, c.item) else { continue }
            // 分母取两边较短的那个：115 那边名字常被砍短（只剩「演员 + 一句话」），
            // 拿站上长标题的总词数当分母，明明同一部也永远过不了线（v308 就死在这）。
            let cov = coverage(q, c.tokens)
            let back = coverage(c.tokens, q)
            let smaller = min(q.count, c.tokens.count)
            let need = min(3, smaller)
            guard cov.hits >= need, back.hits >= need else { continue }
            let score = max(cov.score, back.score)
            guard score >= 0.66 else { continue }
            // 候选只有一两个词（`Sonya Marmelade` 这种）时，必须再有日期做旁证：
            // 否则同一位演员的两部不同片只对上人名就被并成一部。
            if smaller < 3 {
                guard !rDate.isEmpty, rDate == issueDate(c.item) else { continue }
            }
            if best == nil || score > best!.score { best = (c.item, score) }
        }
        return best?.item
    }

    /// 某条片墙记录「为什么没认出来」：库里最像的那条 + 差在哪。
    /// 只给片墙顶上那张诊断卡用，不影响判定本身。
    private static func diagnoseMiss(_ r: Record) -> XxxClubMatchMiss {
        let q = matchTokens(r.title)
        let rDate = issueDate(r)
        let rStudio = studioOf(r)

        if localPool.isEmpty {
            return XxxClubMatchMiss(infohash: r.infohash, title: r.title,
                                    studio: r.studio, date: r.date,
                                    bestTitle: "", bestStudio: "", score: 0,
                                    reason: "主库里没扫到能直接播的 115 条目（可能还没加载完，或这部的厂牌没认出来）")
        }

        var best: (tokens: [String], item: VideoItem, score: Double)?
        for c in localPool {
            guard !q.isEmpty else { break }
            let cov = coverage(q, c.tokens)
            let back = coverage(c.tokens, q)
            let score = max(cov.score, back.score)
            if best == nil || score > best!.score { best = (c.tokens, c.item, score) }
        }
        guard let b = best else {
            return XxxClubMatchMiss(infohash: r.infohash, title: r.title,
                                    studio: r.studio, date: r.date,
                                    bestTitle: "", bestStudio: "", score: 0,
                                    reason: "片名里挑不出可比的词")
        }

        let bStudio = MagnetParse.flatLower(b.item.studio)
        if !rStudio.isEmpty, !bStudio.isEmpty, rStudio != bStudio {
            return XxxClubMatchMiss(infohash: r.infohash, title: r.title,
                                    studio: r.studio, date: r.date,
                                    bestTitle: b.item.title, bestStudio: b.item.studio,
                                    score: b.score,
                                    reason: "厂牌不同：站上是「\(r.studio.isEmpty ? rStudio : r.studio)」，115 里像的那条是「\(b.item.studio)」")
        }
        if b.score < 0.5 {
            return XxxClubMatchMiss(infohash: r.infohash, title: r.title,
                                    studio: r.studio, date: r.date,
                                    bestTitle: b.item.title, bestStudio: b.item.studio,
                                    score: b.score,
                                    reason: "115 里没有名字接近的；最像的一条相似度 \(Int(b.score * 100))%")
        }
        let bDate = issueDate(b.item)
        return XxxClubMatchMiss(infohash: r.infohash, title: r.title,
                                studio: r.studio, date: r.date,
                                bestTitle: b.item.title, bestStudio: b.item.studio,
                                score: b.score,
                                reason: "名字像但没过线：相似度 \(Int(b.score * 100))%，站上日期 \(rDate.isEmpty ? "没认出来" : rDate)，115 里那条日期 \(bDate.isEmpty ? "没认出来" : bDate)")
    }

    /// 重算「哪些片已经在本地下好了」。
    ///
    /// 主库（「欧美TVB」区）那条一变就调一次：新下完一部 → 片墙上对应那张撤下来，
    /// 顶栏那条「本地已下载完成」的数字跟着涨一格。
    private var lastLocalSig = ""
    /// 本地对齐的代数：后台算索引期间又来过一次，就用新的那一份，旧的直接丢掉
    private var localAlignGen = 0

    func refreshLocalDone() {
        // 安全模式下片墙这一侧一步都不跑（熔断就是熔断）
        guard !BootGate.shared.safeMode else { return }
        // 主库那份片单读的是 AppStore 每次重算后留下的快照（它没有单例，
        // 这里是 App 启动时建的唯一那一个 `@StateObject`，只能这么拿）。
        NVTrace.step("本地对齐·取快照")
        let lib = AppStore.librarySnapshot.filter { Self.isLocalPlayable($0) }
        let recs = records
        localAlignGen &+= 1
        let gen = localAlignGen
        NVTrace.step("本地对齐·后台建索引")
        // 4.337/387：建索引（真机上一万多条）挪到后台队列。这一步整段压在主线程上时，
        // 它跟「壳 → 真界面」那一次挂载抢，抢输了屏幕就停在「正在打开…」。
        // 算完回主线程装索引、再逐条匹配（片墙记录只有几条到几百条，很快）。
        DispatchQueue.global(qos: .utility).async {
            let idx = Self.buildLocalIndex(lib)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard gen == self.localAlignGen else { return }   // 期间又来过一次，以新的为准
                guard !BootGate.shared.safeMode else { return }
                Self.installLocalIndex(idx)
                self.finishLocalDone(recs)
            }
        }
    }

    /// 对齐的后半截：逐条匹配 + 落地刷新界面。
    ///
    /// 4.348/398：**整段挪到后台算**。真机崩溃报告（11-26、11-27 两份）写得很清楚：
    /// 主线程卡在 `refreshLocalDone → studioLookup → VixenGroupCatalog.match → compute`
    /// 这条链上，5 秒 / 12 秒没回来，被系统看门狗当场杀掉。
    /// 记录根本不是注释里写的「几百条」—— 实机上是 14416 条，逐条认厂牌、对官网总账，
    /// A10X 上就是几秒起步。播放器起不来只会一直「加载」、封面不铺、片单刷新被掐断，
    /// 全是它连带的。现在纯计算放后台，主线程只装结果、只做一次赋值。
    private func finishLocalDone(_ recs: [Record]) {
        let gen = localAlignGen
        DispatchQueue.global(qos: .userInitiated).async {
            let t0 = CFAbsoluteTimeGetCurrent()
            var byHash: [String: VideoItem] = [:]
            var out: [XxxClubLocalDone] = []
            var misses: [XxxClubMatchMiss] = []
            for r in recs {
                guard byHash[r.infohash] == nil else { continue }
                if let item = Self.matchLocal(r) {
                    // 撤卡要准：能对上的全记下来（localDoneHashes 靠它把墙上的卡撤掉）
                    byHash[r.infohash] = item
                    // 顶栏那条「N 部已下载完成 · 已收进『欧美TVB』区」只数 8 大厂 4K。
                    // 那个区本来就是照这个口径收的；以前把杂牌和 1080 也数进来，
                    // 608 这个数字里一大半不是那片区的片 —— 看着就像专区里混进了别家。
                    let st = Self.studioName(r)
                    guard Self.isBigStudio(st), Self.is4K(r) else { continue }
                    out.append(XxxClubLocalDone(infohash: r.infohash,
                                         title: r.title,
                                         studio: st,
                                         date: r.date.isEmpty ? item.date : r.date,
                                         cover: r.cover.isEmpty ? item.coverPath : r.cover,
                                         item: item))
                } else if misses.count < 12 {
                    // 认不出来的别静默丢掉：写进诊断，片墙顶上那张卡点开能看是哪几部、差在哪。
                    misses.append(Self.diagnoseMiss(r))
                }
            }
            out.sort { a, b in
                if a.date != b.date {
                    if a.date.isEmpty { return false }
                    if b.date.isEmpty { return true }
                    return a.date > b.date
                }
                return a.title.localizedStandardCompare(b.title) == .orderedAscending
            }
            // 下载进度（status 之和）也算进签名：不然下到 40% 之后卡片上的
            // 「下载中 x%」就不跟着动了。
            var statusSum = 0
            for r in recs { statusSum &+= r.status &+ (r.done ? 7 : 0) }
            let cost = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)

            DispatchQueue.main.async { [weak self] in
                guard let self, gen == self.localAlignGen else { return }
                guard !BootGate.shared.safeMode else { return }
                Self.localByHash = byHash
                if matchMisses.map(\.id) != misses.map(\.id) { matchMisses = misses }

                let hashes = Set(byHash.keys)
                if localDoneHashes != hashes { localDoneHashes = hashes }
                if localDone.count != out.count || localDone.first?.id != out.first?.id {
                    localDone = out
                }
                let sig = "\(hashes.count)|\(out.count)|\(recs.count)|\(statusSum)"
                NVTrace.step("本地对齐 \(recs.count) 条 · \(cost)ms")
                // 什么都没变就别重建片墙：进这一区那一下会连着调两三次，
                // 每次都把四千多条重排一遍、重算一遍厂牌轮转 —— 用户感觉就是「切进来卡半天」。
                if sig == lastLocalSig, !cards.isEmpty { NVTrace.step(""); return }
                lastLocalSig = sig
                rebuildCards()
                NVTrace.step("")
            }
        }
    }

    /// 已经下好、能直接播的那批（不看片墙上撤没撤）。
    ///
    /// 主库靠它把「在 XXXClub 点开下的」也并进「欧美TVB」区：
    /// 那边收的就是 8 大厂 4K，这批下完正好是同一批片 —— 下好了只在
    /// XXXClub 挂着、别处看不到，等于白下。并进主库之后，片墙这侧
    /// 会把它撤下来，改由「本地已下载完成」那条提示交代去处。
    var playableItems: [VideoItem] {
        // 只并 8 大厂 4K。
        // 以前是「能对上的全并」——杂牌片和 1080 版本也被塞进「欧美TVB」区，
        // 那个区本来是 8 大厂 4K 的地盘，混进来看着就不对。
        records.compactMap { r in
            guard Self.isBigStudio(Self.studioName(r)), Self.is4K(r) else { return nil }
            return Self.card(r)
        }
    }

    /// 官网已经发了、但片墙上还没有的那几场。
    ///
    /// 只拿来在「欧美TVB」区顶上摆一排提示，不进主库、不算可播片。
    /// 站上哪天一搬进来，这一排自然少一条。
    ///
    /// 用户原话：「今天官网新片客户端上根本就没更新，你看看官网就知道了」。
    /// 以前是拿「这一家手上最新到哪天」当基准去比：索引一滞后，官网今天发的那场
    /// 永远比墙上最新那条差一截，于是这一排永远是空的（看着就是客户端没更新）。
    /// 现在改成按日期开窗：官网最近两周发过的场次里，墙上还没有的就摆出来，
    /// 今天发的排最前面 —— 谁家今天发了新片，一眼能看见。
    var officialNewScenes: [VGScene] {
        // 这个计算要遍历全表四千多条 + 八个系列各扫两周，界面每画一次都算就是白烧
        // ——「切到 XXXClub 卡一下」里也有它一份。现在按「记录规模 + 今天」缓存。
        let today = VixenGroupCatalog.usTodayString()
        let stamp = "\(records.count)|\(records.first?.infohash ?? "")|\(records.last?.infohash ?? "")|\(today)"
        if stamp == newScenesStamp { return newScenesCache }
        let out = computeOfficialNewScenes(today: today)
        newScenesCache = out
        newScenesStamp = stamp
        return out
    }

    private var newScenesCache: [VGScene] = []
    private var newScenesStamp = ""

    private func computeOfficialNewScenes(today: String) -> [VGScene] {
        // 这里以前有一句 `guard !records.isEmpty else { return [] }`：
        // 片墙索引没拿到 / 还在加载时，这一排「官网今天发的」直接是空的。
        // 用户说的「8 大系列今天出的新片没出现在卡片中」有一半是它 ——
        // 官网总账是包里自带的，根本不需要等片墙索引。现在记录为空也照常算。
        // 墙上已经有的：官网场景 id 优先；没有 id 的老记录按「系列 + 发片日期」认
        var have = Set<String>()
        for r in records {
            let d = String((r.date.isEmpty ? (r.addedAt ?? "") : r.date).prefix(10))
            if let id = r.vg, !id.isEmpty { have.insert("id:" + id) }
            if let s = r.series, !s.isEmpty, d.count >= 10 {
                have.insert("sd:" + MagnetParse.flatLower(s) + "|" + d)
            }
            // 老索引里没有 series / vg（服务器那份还是旧格式，或者这一条没被官网核过）：
            // 拿片名去官网总账认一次。
            // 少了这一步，站上明明已经搬来的片，顶上那排还标着「站上还没资源」——
            // 用户点出来的「本来在线区已经有了的资源还提示站上没有资源」就是这条。
            if (r.series ?? "").isEmpty, (r.vg ?? "").isEmpty,
               Self.isBigStudio(Self.studioName(r)),
               let sc = VixenGroupCatalog.shared.match(title: r.title) {
                have.insert("id:" + sc.id)
                have.insert("sd:" + MagnetParse.flatLower(sc.series) + "|" + sc.date)
            }
        }
        // 官网的日期是美国时间。用北京日期卡上限，会把「官网预排的下一场」当成
        // 今天刚发的——用户点出来过：那部 Milfy 是 26 号的，不是今天。
        wallSceneKeys = have
        guard let startDate = Calendar.current.date(byAdding: .day, value: -14, to: Date()) else { return [] }
        let start = VideoItem.dayString(startDate)
        var out: [VGScene] = []
        var seen = Set<String>()
        for series in VixenGroupCatalog.seriesNames {
            var per = 0
            for s in VixenGroupCatalog.shared.scenes(series: series, from: start, through: today) {
                // 官网标了「还没发」= 预排，不摆出来；但**今天**这一场例外：
                // 总账是前一天抓的，那时候今天的片还挂着「未发布」标，
                // 到点了它其实已经上了。用户就是看着「今天官网发了、客户端没有」才火的。
                if s.up && s.date != today { continue }
                if s.date > today { continue }    // 美国时间还没到这一天
                let onWall = have.contains("id:" + s.id)
                    || have.contains("sd:" + MagnetParse.flatLower(s.series) + "|" + s.date)
                // 今天的这几场不管站上收没收都摆出来 —— 用户要看的就是「今天官网发没发」。
                // 以前站上一收就整条藏掉，于是今天明明发了新片，这一排还是空的，
                // 看着就像客户端停更。收了的卡片自己标「已在片墙」，没收的标「站上还没资源」。
                if onWall && s.date != today { continue }
                guard seen.insert(s.id).inserted else { continue }
                out.append(s)
                per += 1
                if per >= 4 { break }
            }
        }
        return out.sorted { $0.date > $1.date }
    }

    /// 片墙上已有的「系列 + 发片日期 / 官网场景 id」集合（officialNewScenes 顺手建的）。
    /// `officialOnWall` 以前是每次都把四千多条记录再扫一遍，一排 12 个卡片就是四万多次判断。
    private var wallSceneKeys: Set<String> = []

    func officialOnWall(_ s: VGScene) -> Bool {
        if !wallSceneKeys.isEmpty {
            if wallSceneKeys.contains("id:" + s.id) { return true }
            return wallSceneKeys.contains("sd:" + MagnetParse.flatLower(s.series) + "|" + s.date)
        }
        let flat = MagnetParse.flatLower(s.series)
        for r in records {
            if let id = r.vg, id == s.id { return true }
            if let rs = r.series, MagnetParse.flatLower(rs) == flat {
                let d = String((r.date.isEmpty ? (r.addedAt ?? "") : r.date).prefix(10))
                if d == s.date { return true }
            }
        }
        return false
    }

    /// 今天（美国时间）官网一共发了几场 —— 状态条上写一句，别让人以为没更新。
    var officialTodayCount: Int {
        let today = VixenGroupCatalog.usTodayString()
        var n = 0
        for series in VixenGroupCatalog.seriesNames {
            n += VixenGroupCatalog.shared.scenes(series: series, from: today, through: today).count
        }
        return n
    }

    /// 官网接下来那一场（美国时间还没到的）。
    /// 没新片可摆的时候，界面上用这一条告诉用户「客户端在看官网、下一场是哪天」，
    /// 免得一片空白又被当成「没更新」。
    var officialNextScene: VGScene? {
        let today = VixenGroupCatalog.usTodayString()
        var best: VGScene? = nil
        for series in VixenGroupCatalog.seriesNames {
            guard let s = VixenGroupCatalog.shared.nextScene(series: series, after: today) else { continue }
            if best == nil || s.date < best!.date { best = s }
        }
        return best
    }

    /// 分桶用的厂牌名：记录上有就用记录的，空着从片名里认，都认不出归到一堆。
    /// 只做归一化，不把 Tushy / TushyRaw 合成一家——它们是两个厂牌，合了又变成刷屏。
    private static func studioBucket(_ r: Record) -> String {
        let s = MagnetParse.flatLower(studioName(r))
        return s.isEmpty ? "~other" : s
    }

    /// 按厂牌轮转排序。入参必须已经是按日期倒序的（records 就是这样）。
    ///
    /// · 每轮把还有片的厂牌各取一条 → 第一屏是「8 大厂各一条最新」，不会一家刷满
    /// · 同一个厂牌不连着出现两条（除非只剩它还有片）
    /// · 桶内顺序不动，所以老片不会跑到新片前面
    static func spreadStudios(_ pairs: [(studio: String, card: VideoItem)]) -> [VideoItem] {
        guard pairs.count > 1 else { return pairs.map { $0.card } }
        // 用户口径是「按发行日期从新到旧」。
        // 以前这里是全局轮转，只保证「不连着出同一家」，日期是被牺牲掉的：
        // 11-20 的 Vixen 会排到 11-24 的 Blacked 前面，一屏看下去日期是跳的
        // —— 那就是「没按官网排」。
        // 现在按天切开（入参已按发行日期倒序，天序天然就是从新到旧），
        // 每天内部才做厂牌轮转，免得同一天被一家刷满。
        var days: [String] = []
        var byDay: [String: [(studio: String, card: VideoItem)]] = [:]
        for p in pairs {
            let d = p.card.date
            if byDay[d] == nil { days.append(d) }
            byDay[d, default: []].append(p)
        }
        var out: [VideoItem] = []
        out.reserveCapacity(pairs.count)
        for d in days { out.append(contentsOf: rotateByStudio(byDay[d] ?? [])) }
        return out
    }

    /// 同一天里的片按厂牌轮转：8 家各取一条，不会一家刷满一屏。
    private static func rotateByStudio(_ pairs: [(studio: String, card: VideoItem)]) -> [VideoItem] {
        guard pairs.count > 1 else { return pairs.map { $0.card } }
        var buckets: [String: [VideoItem]] = [:]
        var order: [String] = []
        for p in pairs {
            if buckets[p.studio] == nil { order.append(p.studio) }
            buckets[p.studio, default: []].append(p.card)
        }
        guard order.count > 1 else { return pairs.map { $0.card } }

        var index: [String: Int] = [:]
        var out: [VideoItem] = []
        out.reserveCapacity(pairs.count)
        var last = ""
        while out.count < pairs.count {
            var pick: String?
            for k in order {
                let i = index[k] ?? 0
                guard (buckets[k]?.count ?? 0) > i else { continue }
                // 上一张刚取过这家、别家还有货 → 先跳过它
                if k == last && order.contains(where: {
                    $0 != k && (index[$0] ?? 0) < (buckets[$0]?.count ?? 0)
                }) { continue }
                pick = k
                break
            }
            // 只剩一家还有片 → 按顺序接着取，别丢东西
            if pick == nil {
                pick = order.first { (index[$0] ?? 0) < (buckets[$0]?.count ?? 0) }
            }
            guard let k = pick, let arr = buckets[k] else { break }
            let i = index[k] ?? 0
            out.append(arr[i])
            index[k] = i + 1
            last = k
        }
        return out
    }

    // MARK: - 封面借用

    /// 片墙上这批片的封面，按「同一部片」的指纹索引一份。
    /// 主屏「欧美TVB」那一区放的就是这批片下完进 115 之后的样子，
    /// 那边没图的卡片来这儿借一张，两处看起来才是同一套图，不会一边剧照一边黑框。
    private var coverIndex: [String: [(tokens: [String], cover: String)]] = [:]
    /// 第二条索引：只按片名，不掺厂牌和日期。
    /// 115 那批散片里 `VideoItem.studio` 只认七大厂，Brazzers / RealityKings /
    /// NaughtyAmerica 这些全是空串；片墙那边厂牌写在 `studio` 字段里。
    /// 两边的 head（厂牌|日期）天然对不上，只走上面那条精确索引永远是空手而归
    /// ——v300「那几格封面看着没变」，卡的就是这儿。
    private var coverNameIndex: [String: [(tokens: [String], cover: String, day: String)]] = [:]

    /// 第三条索引：片名里的**每一个相邻词对**，外加每个够长的单词 → 候选下标。
    ///
    /// 前两条都是「片名头两个词」定一个桶，可两边的词序根本不一样：
    /// 站上是「Tushy 26 11 22 Jessi Rae Anal Craving J...」，
    /// 115 那边常常是「Jessi Rae Anal Craving ...」或者「Westcoastproductions · Melissa Stratton」。
    /// 头两个词一错位，桶就整个对不上，一次也命中不了 —— v300「那几格封面看着没变」就是死在这儿。
    /// 现在把每条片的所有词对都建进索引，查询时用自己的词对去撞，撞上了再算覆盖率选最像的那张。
    private var coverPairIndex: [String: [Int]] = [:]
    /// 与 coverPairIndex 同下标的候选（词表 + 词集合 + 封面）
    ///
    /// 那个 `set` 是 2026-11-26 加的：四千多条片、每张 115 卡片都要借一次图，
    /// 一条查询的候选能有几百上千个，每个候选都要跑一遍 `coverage`（逐词前缀比较），
    /// 一屏卡下来就是几秒 —— 自检里「Melissa Stratton 区卡 3853ms」就是这一坨。
    /// 先用集合粗筛掉「连 need 个词都撞不上」的，剩下几十个再算覆盖率。
    private var coverPool: [(tokens: [String], set: Set<String>, cover: String, day: String)] = []

    /// 词 → 候选下标（倒排）。
    ///
    /// 2026-11-26：`coverPairIndex` 那套是按「词对 + 够长的单词」建键，一条查询用自己
    /// 十几个键去撞，撞出来的候选经常上千个，然后每个候选都要跑一遍 `coverage`。
    /// 自检里「Melissa Stratton 区卡 3551ms」（那一格 132 张卡，每张借一次图）就是这一坨；
    /// 371 加的粗筛只把每条候选的代价降下来，候选数量还是上千。
    ///
    /// 现在按**每个词**建倒排：查询时先看每个词的候选有多少，只取最稀有的两三个词的候选
    /// （人名 / 片名实词的候选通常几十个，`sex`、`xxx` 这种才上千），候选直接少一个数量级。
    /// 键取词的前 5 个字母，兼容「一边连写一边分写」（Westcoastproductions / Westcoast）。
    private var coverWordIndex: [String: [Int]] = [:]

    /// 这份索引重建一次要把四千多条片名全部分词（`CoverStore.titleTokens`），
    /// 而 `refreshLocalDone()` 每次跑完都会 `rebuildCards()` —— 下片过程中每 15 秒一轮，
    /// 一卡就是几百毫秒。片单没变（条数 + 首尾 hash 一样）就跳过重建。
    private var coverIndexStamp = ""

    private func rebuildCoverIndex() {
        let stamp = "\(records.count)|\(records.first?.infohash ?? "")|\(records.last?.infohash ?? "")"
        if stamp == coverIndexStamp, !coverPool.isEmpty { return }
        coverIndexStamp = stamp
        var idx: [String: [(tokens: [String], cover: String)]] = [:]
        var byName: [String: [(tokens: [String], cover: String, day: String)]] = [:]
        var pool: [(tokens: [String], set: Set<String>, cover: String, day: String)] = []
        var pairs: [String: [Int]] = [:]
        var words: [String: [Int]] = [:]
        for r in records where !r.cover.isEmpty {
            let day = Self.dayKey(r.date.isEmpty ? MagnetParse.date(r.title) : r.date)
            let key = Self.filmKey(r)
            let parts = key.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
            let head = parts.isEmpty ? "" : String(parts[0])
            let body = parts.count > 2 ? String(parts[2]) : ""
            let tokens = body.isEmpty ? [] : body.split(separator: "-").map(String.init)
            let lead = head + "|" + tokens.prefix(2).joined(separator: "-")
            idx[lead, default: []].append((tokens, r.cover))

            let nt = CoverStore.titleTokens(r.title)
            if nt.count >= 2 {
                let nlead = CoverStore.posterBucket(nt)
                if !nlead.isEmpty {
                    byName[nlead, default: []].append((nt, r.cover, day))
                }
            }

            // 词对索引：日期那串数字先剔掉（两边写法不一样，带进去只会干扰）
            let ct = nt.filter { !$0.allSatisfy { $0.isNumber } }
            if ct.count >= 2 {
                let at = pool.count
                pool.append((ct, Set(ct), r.cover, day))
                for k in Self.pairKeys(ct) { pairs[k, default: []].append(at) }
                var seen: Set<String> = []
                for t in ct where t.count >= 3 && !seen.contains(t) {
                    seen.insert(t)
                    words[Self.wordKey(t), default: []].append(at)
                }
            }
        }
        coverIndex = idx
        coverNameIndex = byName
        coverPool = pool
        coverPairIndex = pairs
        coverWordIndex = words
    }

    /// 词表 → 索引键：每个相邻词对（最多取前 6 对）+ 每个够长的单词。
    /// 单词也建键是为了兜住「Westcoastproductions」对「Westcoast Productions」这种
    /// 一边连写一边分写的写法 —— 词对撞不上时还能靠人名把候选捞出来。
    nonisolated private static func pairKeys(_ tokens: [String]) -> [String] {
        var keys: [String] = []
        if tokens.count >= 2 {
            for i in 0..<min(6, tokens.count - 1) {
                keys.append(tokens[i] + " " + tokens[i + 1])
            }
        }
        for t in tokens where t.count >= 4 { keys.append(t) }
        return keys
    }

    /// 倒排键：5 个字母以上取前 5 个（兼容连写 / 分写），短的整词当键。
    private static func wordKey(_ t: String) -> String {
        t.count >= 5 ? "p:" + String(t.prefix(5)) : "e:" + t
    }

    /// 发行日期归一成 6 位（`26 11 22` / `2026.11.22` / `231122` 都成 `261122`）。
    /// 认不出返回空串 —— 认不出的一律不当依据，绝不用它否掉一部片。
    ///
    /// 为什么借封面非要认这个：片墙上那批是这两年的新片，115 里那批片名又常把
    /// 演员名写在最前面；只按片名撞词，同一个人的几部片会一起命中同一条记录，
    /// 四张卡贴同一张图就是这么来的。日期是硬的：同一个人同一天只出一部。
    nonisolated static func dayKey(_ s: String) -> String {
        var digits = ""
        for ch in s where ch.isNumber {
            digits.append(ch)
            if digits.count >= 8 { break }
        }
        if digits.count == 8 { return String(digits.suffix(6)) }
        if digits.count == 6 { return digits }
        return ""
    }

    /// 一个词在候选里算不算对上：完全相等，或者一方是另一方的前缀（够长才算）。
    private static func tokenHit(_ q: String, in cand: [String]) -> Bool {
        for c in cand {
            if c == q { return true }
            if q.count >= 4, c.count >= 4, c.hasPrefix(q) || q.hasPrefix(c) { return true }
        }
        return false
    }

    /// 覆盖率 = 查询里有多少词在候选里找得到 / 查询词数。
    /// 不用 Jaccard（交集/并集）：115 那边的标题常拖着一串杂词，并集一大分数就被拉垮，
    /// 明明是同一部片也过不了线 —— 这也是 v300 借不到图的第二个原因。
    private static func coverage(_ q: [String], _ cand: [String]) -> (score: Double, hits: Int) {
        guard !q.isEmpty else { return (0, 0) }
        var n = 0
        for t in q where tokenHit(t, in: cand) { n += 1 }
        return (Double(n) / Double(q.count), n)
    }

    /// 别处来借封面：片名 / 厂牌 / 发行日期对得上「同一部片」就还那张原图，
    /// 片墙上没有这部（或者它也没图）就返回 nil，调用方照自己的老路兜底。
    /// 只走「厂牌 + 日期 + 片名全对上」这一条，一点相似度都不掺。
    ///
    /// 给「欧美TVB 中文合集」那种老片格子用：那一格以前完全不借图，
    /// 结果九成卡片空着；可放开来借（下面那个 `cover` 的后两条路）又会
    /// 把 B 片的图贴到 A 片上。这里只留最硬的那条：厂牌、日期、片名
    /// 三样全对得上才算同一部，对不上宁可空着。
    func coverStrict(title: String, studio: String, date: String) -> String? {
        guard !coverIndex.isEmpty else { return nil }
        let key = Self.filmKey(title: title, studio: studio, date: date)
        let parts = key.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
        let head = parts.isEmpty ? "" : String(parts[0])
        let body = parts.count > 2 ? String(parts[2]) : ""
        guard !body.isEmpty else { return nil }
        let tokens = body.split(separator: "-").map(String.init)
        let lead = head + "|" + tokens.prefix(2).joined(separator: "-")
        var tried: Set<String> = []
        for c in coverIndex[lead] ?? [] where Self.sameFilm(c.tokens, tokens) {
            guard !tried.contains(c.cover) else { continue }
            tried.insert(c.cover)
            // 同一张图已经归了别的片就换下一条，别把这张又贴出去
            if claimCover(c.cover, owner: key) { return c.cover }
        }
        return nil
    }

    /// `cover(title:studio:date:)` 的记忆化。
    ///
    /// 为什么要这个：那是个「桶 + 相似度 + 词对」的模糊搜索，一条要扫几十上百个候选。
    /// 主屏一屏 120 张 115 卡片、每张都要走一遍（115 条目自己不带图），
    /// 片墙索引一就位（四千多条）这一圈就是实打实的几百毫秒——
    /// 用户说的「XXXClub 加载封面卡得要死、划不动」有它一大份。
    ///
    /// 键是「片名|厂牌|日期」，值是找到了的封面（找不到也记一个空串，别再白算）。
    /// 片墙一变（ingest / 抓新一批）就整批作废。
    private var coverMemo: [String: String] = [:]
    private var coverMemoLock = NSLock()

    /// 一张图只归一部片：封面 URL → 片身份（`filmKey`）。
    ///
    /// 光靠「日期 + 词表」还不够：片名撞词撞得狠的时候（同一个演员、同一句宣传语），
    /// 两条不同的片会先后从同一条记录上借到同一张图，屏幕上就是几张卡长得一模一样。
    /// 所以借到手之后在这里登记一次：同一张图，第一个借走的那部片归它，
    /// 别的片来要一律不给 —— **宁可这张卡空着，也不贴一张别人的图**。
    /// 同一部片的 4K / 1080 / 中字几份身份相同，共用一张图没问题。
    private var coverLease: [String: String] = [:]

    /// 申请把这张图给这部片用。已经归了别的片 → false。
    func claimCover(_ url: String, owner: String) -> Bool {
        let k = Self.leasable(url)
        guard !k.isEmpty, !owner.isEmpty else { return true }
        coverMemoLock.lock()
        defer { coverMemoLock.unlock() }
        if let cur = coverLease[k] {
            return cur == owner || Self.sameLeaseFilm(cur, owner)
        }
        if coverLease.count > 20_000 { coverLease.removeAll(keepingCapacity: true) }
        coverLease[k] = owner
        return true
    }

    /// 只锁外链原图；本地文件、相对路径不掺和。
    nonisolated private static func leasable(_ url: String) -> String {
        let low = url.lowercased()
        return low.hasPrefix("http") ? low : ""
    }

    /// 两个身份串是不是同一部片（同一部片的不同版本可以共用一张图）。
    nonisolated private static func sameLeaseFilm(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        func split(_ s: String) -> (head: String, tokens: [String]) {
            let p = s.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
            let head = p.isEmpty ? "" : String(p[0])
            let body = p.count > 2 ? String(p[2]) : ""
            return (head, body.isEmpty ? [] : body.split(separator: "-").map(String.init))
        }
        let pa = split(a), pb = split(b)
        guard !pa.tokens.isEmpty, !pb.tokens.isEmpty,
              sameFilm(pa.tokens, pb.tokens) else { return false }
        if pa.head == pb.head { return true }
        let da = dayKey(pa.head), db = dayKey(pb.head)
        if !da.isEmpty && !db.isEmpty { return da == db }
        return true
    }

    private func memoKey(_ title: String, _ studio: String, _ date: String) -> String {
        title.lowercased() + "|" + studio.lowercased() + "|" + date
    }

    func cover(title: String, studio: String, date: String) -> String? {
        if coverIndex.isEmpty && coverNameIndex.isEmpty && coverPool.isEmpty { return nil }
        let mk = memoKey(title, studio, date)
        coverMemoLock.lock()
        let memo = coverMemo[mk]
        coverMemoLock.unlock()
        if let memo { return memo.isEmpty ? nil : memo }
        let found = coverUncached(title: title, studio: studio, date: date)
            .flatMap { raw in
                // 这张图已经归了别的片就不给：宁可空着，也不贴错图
                claimCover(raw, owner: Self.filmKey(title: title, studio: studio, date: date))
                    ? raw : nil
            }
        coverMemoLock.lock()
        if coverMemo.count > 12_000 { coverMemo.removeAll(keepingCapacity: true) }
        coverMemo[mk] = found ?? ""
        coverMemoLock.unlock()
        return found
    }

    /// 预热进度号：每补上一批封面就 +1。
    /// 外面（AppStore）拿它当信号，把「这张卡确定没封面」的缓存作废一次，
    /// 卡片才会自己从占位图换成刚补上来的图。
    private(set) var borrowRev = 0

    /// 只查表、**绝不现算**的借封面。
    ///
    /// 卡片渲染走这条：命中就是一次字典查找（微秒级），没命中直接返回 nil，
    /// 卡片先画别的兜底 / 占位，等预热补上再换。
    ///
    /// 為什麼要拆开（4.328/377）：376 把预热推迟到启动静默期之后，结果首屏那
    /// 一百多张 115 卡全在渲染时现搜片墙 —— 实测单片约 26ms，一屏就是近 4 秒
    /// 主线程，「进去就点不动」一点没救到，反而更重。
    /// **渲染路径上不许出现任何搜索。**
    func coverIfCached(title: String, studio: String, date: String) -> String? {
        if coverIndex.isEmpty && coverNameIndex.isEmpty && coverPool.isEmpty { return nil }
        let mk = memoKey(title, studio, date)
        coverMemoLock.lock()
        let memo = coverMemo[mk]
        coverMemoLock.unlock()
        if let memo { return memo.isEmpty ? nil : memo }
        return nil
    }

    private var borrowWarmTask: Task<Void, Never>?

    /// 用户手动恢复批活时用：把「跑过了」的状态清掉，让预热能真的重新起一轮。
    func resetBorrowWarm() {
        borrowWarmTask?.cancel()
        borrowWarmTask = nil
        lastBorrowSig = ""
    }
    /// 上次交给预热的那份快照的指纹。启动时 applyMerged 会被连调好几次，
    /// 内容一样就别把上一轮取消重来（等于白算，图一直补不上）。
    private var lastBorrowSig = ""

    /// 后台（主线程上小口小口地）把「115 卡片去片墙借封面」这一圈先跑掉。
    ///
    /// 卡片是边滚边画的，封面要在主线程上现取；以前第一屏滚过去时，
    /// 每张 115 卡都要现场搜一遍片墙（自检里那一格卡了 3.5 秒）。
    /// 现在片单一落地就先在后台把这一圈算进记忆化里，用户滚到哪张都是查表。
    ///
    /// 每 12 张让一次 runloop：一旦用户在滚，手势优先，不会因为预热反而卡住。
    /// 每片最多占主线程 6ms，超了就主动让出并歇 8ms。
    /// （4.327/376：原来是「每 12 张让一次」，碰上模糊搜索慢的片子，
    ///  12 张够堵上几百毫秒——用户手指按下去没反应就是这么来的。）
    /// 另外启动静默期内直接推后：刚打开那几秒先让界面活着。
    func warmBorrow(_ snapshot: [(title: String, studio: String, date: String)]) {
        guard !snapshot.isEmpty else { return }
        // 4.329/378：闸一拉，这一整条预热线立刻不跑。
        guard HeavyGuard.heavyAllowed else { return }
        let sig = "\(snapshot.count)|\(snapshot.first?.title ?? "")|\(snapshot.last?.title ?? "")"
        if sig == lastBorrowSig, borrowWarmTask != nil { return }
        lastBorrowSig = sig
        borrowWarmTask?.cancel()
        borrowWarmTask = Task { @MainActor in
            NVTrace.step("借封面预热")
            // 4.329/378：这一圈是「模糊搜索」，单片约 26ms。
            // 377 让它首屏后 1.2 秒就开始、算全库一千多部 —— 那就是二十几秒的
            // 主线程占用，中间还每 200ms 发一次进度号让整屏重算一次。
            // 界面出来了、点哪都不动，主要就是它。现在三件事一起改：
            //   ① 等首屏彻底稳（16 秒）再动手；② 只算最前面 200 部（屏幕上那两屏多），剩下的
            //      用户滚到哪张、卡片自己没图时再补，不再提前把整库抢着算完；
            //   ③ 每部之间先查闸，卡住就整条退出。
            let wait = max(0.5, AppStore.launchQuietSeconds - AppStore.launchAge)
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard HeavyGuard.heavyAllowed else { NVTrace.step(""); return }
            var sliceStart = CFAbsoluteTimeGetCurrent()
            var lastPing = sliceStart
            var computed = 0
            let budget = 200
            for one in snapshot {
                if Task.isCancelled || HeavyGuard.aborted { NVTrace.step(""); return }
                if computed >= budget { break }
                let mk = memoKey(one.title, one.studio, one.date)
                coverMemoLock.lock()
                let known = coverMemo[mk] != nil
                coverMemoLock.unlock()
                if known { continue }
                _ = cover(title: one.title, studio: one.studio, date: one.date)
                computed += 1
                let now = CFAbsoluteTimeGetCurrent()
                // 600ms 一次（原来 200ms）：进度号一发，整屏卡片都要重算一遍封面地址，
                // 太密等于自己给自己加活。
                if now - lastPing > 0.6 {
                    lastPing = now
                    borrowRev &+= 1
                }
                if now - sliceStart > 0.004 {
                    await Task.yield()
                    try? await Task.sleep(nanoseconds: 12_000_000)
                    sliceStart = CFAbsoluteTimeGetCurrent()
                }
            }
            NVTrace.step("")
            if computed > 0 { borrowRev &+= 1 }
        }
    }

    /// 片墙数据换了：记忆化整批作废（不然新片的图永远借不出来）。
    private func dropCoverMemo() {
        // 正在跑的预热算的是旧片墙：一并取消，别把旧结果又写回新表。
        borrowWarmTask?.cancel()
        lastBorrowSig = ""
        coverMemoLock.lock()
        coverMemo.removeAll(keepingCapacity: true)
        coverMemoLock.unlock()
    }

    private func coverUncached(title: String, studio: String, date: String) -> String? {
        // 一、厂牌+日期+片名全对上，最可靠
        let key = Self.filmKey(title: title, studio: studio, date: date)
        let parts = key.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
        let head = parts.isEmpty ? "" : String(parts[0])
        let body = parts.count > 2 ? String(parts[2]) : ""
        let tokens = body.isEmpty ? [] : body.split(separator: "-").map(String.init)
        let lead = head + "|" + tokens.prefix(2).joined(separator: "-")
        for c in coverIndex[lead] ?? [] where Self.sameFilm(c.tokens, tokens) {
            return c.cover
        }
        // 二、厂牌对不上就只认片名。走的是工程里已经在用的那套分桶 + 相似度
        //     ——「找同片海报」那条路用的就是它，行为一致，不会冒出两套口径打架。
        let nt = CoverStore.titleTokens(title)
        guard nt.count >= 2 else { return nil }
        // 查询这边自己的日期（日期字段空就从片名里抠）
        let qDayRaw = date.isEmpty ? MagnetParse.date(title) : date
        let qDay = Self.dayKey(qDayRaw)
        // 日期那串数字（24 / 05 / 12）在两边写法不一样，算相似度时只会拖后腿，先滤掉
        let a = nt.filter { !$0.allSatisfy { $0.isNumber } }
        let nlead = CoverStore.posterBucket(nt)
        if !nlead.isEmpty {
            var best: (cover: String, sim: Double)?
            for c in coverNameIndex[nlead] ?? [] {
                // 日期两边都认得出却对不上 = 不是同一部，直接不要
                if !qDay.isEmpty, !c.day.isEmpty, qDay != c.day { continue }
                let b = c.tokens.filter { !$0.allSatisfy { $0.isNumber } }
                let sim = CoverStore.titleSimilarity(a, b)
                guard sim >= 0.6 else { continue }
                if best == nil || sim > best!.sim { best = (c.cover, sim) }
            }
            if let b = best { return b.cover }
        }

        // 三、词对索引：不管两边谁把厂牌放前面、谁把人名放前面，词对总能撞上几个。
        //     这是现在真正兜住「同一部片」的那条路（前两条要求词序接近，常常直接空手）。
        guard a.count >= 2, !coverPool.isEmpty else { return nil }
        var cands = Set<Int>()
        // 先走词倒排：按「这个词在多少条片名里出现过」排序，只取最稀有的两三个词。
        // 两个词的标题（`Melissa Stratton`）就是两个人名，各自几十条；
        // 十几个词的长片名取最稀有两三个也够把同一部片圈进来。
        let keyLists = a.map { Self.wordKey($0) }
            .compactMap { coverWordIndex[$0] }
            .sorted { $0.count < $1.count }
        if keyLists.isEmpty {
            // 兜底：词倒排还没建好（或者全是短词）就走老的词对索引
            for k in Self.pairKeys(a) {
                for i in coverPairIndex[k] ?? [] { cands.insert(i) }
            }
        } else {
            for l in keyLists.prefix(3) {
                for i in l { cands.insert(i) }
                if cands.count > 700 { break }
            }
        }
        guard !cands.isEmpty else { return nil }
        // 至少要命中几个词才算同一部：像「Melissa Stratton」这种只有演员名的两词标题，
        // 配上她任何一部片都说得通，只对上两个人名就认成同一部是要出错的。
        let need = min(3, a.count)
        let qset = Set(a)
        var bestPair: (cover: String, score: Double)?
        for i in cands {
            // 4.336/386：同上，池子和倒排必须同一份快照，坏下标一律跳过
            guard i >= 0, i < coverPool.count else { continue }
            let c = coverPool[i]
            if !qDay.isEmpty, !c.day.isEmpty, qDay != c.day { continue }
            // 粗筛：连 need 个词都撞不上，后面那套逐词前缀比较根本不用跑。
            // 这一句把「四千条里几百个候选 × 每条几十个词」降到「几十个候选」。
            // 留一格余量（need-1）：`coverage` 还认「一方是另一方的前缀」
            // （Westcoastproductions 对 Westcoast Productions 这种），
            // 粗筛只负责把明显不相干的刷掉，不能把这个能力也筛没了。
            let gate = max(1, need - 1)
            var quick = 0
            for t in qset where c.set.contains(t) {
                quick += 1
                if quick >= gate { break }
            }
            if quick < gate { continue }
            let ct = c.tokens
            let r = Self.coverage(a, ct)
            guard r.score >= 0.66, r.hits >= need else { continue }
            // 只有两个词的标题（常见「Lympho · Melissa Stratton」这种）要求全中才算，
            // 否则两部她演的片只对上人名就能配错
            if a.count < 3, r.score < 1.0 { continue }
            if bestPair == nil || r.score > bestPair!.score { bestPair = (c.cover, r.score) }
        }
        return bestPair?.cover
    }

    /// `filtered = false` 用于搜索结果：用户自己搜的东西不该被他没注意到的筛选挡掉
    /// （搜「Melissa Stratton」，结果却因为「只看 8 大厂」而空一片，那才莫名其妙）。
    /// - Parameters:
    ///   - filtered: 画质 / 8 大厂这两道筛选要不要过（搜索结果不过）
    ///   - hideLocal: 已经在本地（「欧美TVB」区）下好的要不要从片墙撤掉。
    ///     片墙主网格要撤（撤掉的位置由顶栏那条「本地已下载完成」交代），
    ///     演员作品墙不撤 —— 点进某位演员却少了几部，看着像片丢了。
    /// 卡片封面用哪一张。
    ///
    /// 站上列表页那张（`imgxclub` 的 `/p/…`）只有 499×281，卡片放到三百多点宽就发虚；
    /// 详情页那几张剧照是 **1920×1080** 的真横版大图。用户要「横版官方大图」，
    /// 那就优先用详情页那张，列表页那张退居兜底（大图挂了还能显示）。
    /// `/small/`那档是 120×228 的竖缩略图，直接跳过。
    static func wideCover(_ r: Record) -> String {
        let imgs = (r.imgs ?? []).filter { !$0.isEmpty }
        for u in imgs {
            let low = u.lowercased()
            if low.contains("/small/") { continue }
            if low.contains("imgtraffic") || low.contains("imgxclub") { return u }
        }
        for u in imgs where !u.lowercased().contains("/small/") { return u }
        return r.cover
    }

    static func makeCard(_ r: Record, filtered: Bool = true, hideLocal: Bool = true) -> VideoItem? {        let studioName = Self.studioName(r)
        if filtered {
            // 用户的口径：
            //   · 8 系列 —— 只要 4K（1080 的一律不上墙）
            //   · 其他厂 —— 不限画质，但同一部片的多个版本里取最高画质那一版
            //     （这一步在 collapse/better 里做：先比 4K、再比体积）
            //   · 顶栏那颗「只收 4K」是额外的一道全局过滤，默认关
            //
            // 8 系列这条是**无条件的**：以前它挂在「只看 8 系列」那颗开关下面，
            // 开关一关，1080 的卡就跟着铺上来（用户截图里那张 Deeper 1080P 就是）。
            // 八家的片只有 4K 才上墙，跟开关无关；开关管的是「别家要不要一起显示」。
            if isBigStudio(studioName), !is4K(r) { return nil }
            if onlyStudios && !isBigStudio(studioName) { return nil }
            if only4K && !is4K(r) { return nil }
            // 已经在本地（「欧美TVB」区）下好、115 直链能播的，片墙不再给「点开就下」的卡：
            // 这部不需要再下一次了，去处由顶栏那条「本地已下载完成」统一交代。
            // 搜索态（filtered = false）也不过这道 —— 用户主动搜的片，得让他看见、
            // 并且卡片上直接写清「本地已下载完成」，别让他对着个空结果发懵。
            if hideLocal && isLocalDone(r) { return nil }
        }
        let playable = r.done
        let downloaded = !playable && isLocalDone(r)
        var tags = ["XXXClub"]
        if !studioName.isEmpty { tags.append(studioName) }
        if !r.quality.isEmpty { tags.append(r.quality) }
        if r.quality == "4K" { tags.append("4K") }

        // 卡片下面那一行：可播的写「本地已下载完成」，没下的直接写进度——
        // 不用点进去也能看到「这部在下、下到哪了」。
        var label = "XXXClub"
        if playable {
            label = "本地已下载完成"
        } else if downloaded {
            label = "本地已下载完成 · 在欧美TVB区"
        } else if r.status == -1 {
            label = "没下成"
        } else if r.status == 1 {
            label = r.note.isEmpty ? "离线中" : r.note
        } else if r.deletedInCloud == true {
            // 上次下完过、后来在 115 里删了：别再说「已下载完成」，直说能重下
            label = "115 里已删 · 点开重下"
        } else {
            label = "点开就下"
        }

        let json: [String: Any] = [
            "id": playable ? r.fileID : "xc:" + r.infohash,
            "title": r.title,
            "fname": r.fname ?? "",
            "code": "",
            "cover": Self.wideCover(r),
            "date": r.date,
            "tags": tags,
            "res": r.quality,
            "play": "",
            "page": r.page,
            "source": playable ? "115" : "xxxclub",
            "label": label,
            "dur": 0,
            // 官网核过的身份直接带上：卡片不用再从片名里猜是哪家的，
            // 封面也能按 vg 直接取到官网那一张（不用靠片名撞词碰运气）。
            "series": r.series ?? "",
            "vg": r.vg ?? "",
            // 站上那张原图留一份：官网 CDN 抽风时卡片退到它，别整面墙黑着
            "sitecover": r.sitePoster ?? ""
        ]
        return VideoItem(json: json)
    }

    /// 卡片 → 记录（图集、详情用）。卡片 id 是 "xc:<hash>"，可播的是 115 的 pickcode。
    ///
    /// ⚠️ 以前这里是**线性扫全表**：片墙一屏 120 张卡、每张都要一次 record(for:)，
    /// 四千多条记录就是四十多万次 lowercased() 字符串比 —— 用户说的「划都划不动」
    /// 主要就是这么来的。现在建两张表（infohash / pickcode → 下标），查表 O(1)；
    /// 表里存的是**下标**不是副本，记录就地改字段也不会读到旧值。
    func record(for item: VideoItem) -> Record? {
        rebuildRecordIndexIfNeeded()
        var h = item.id
        if h.hasPrefix("xc:") { h = String(h.dropFirst(3)) }
        if let i = hashIndex[h.lowercased()], i < records.count { return records[i] }
        // 可播的卡 id 是 115 的 pickcode，不是 infohash
        if let i = fileIndex[item.id], i < records.count { return records[i] }
        return nil
    }

    private var hashIndex: [String: Int] = [:]
    private var fileIndex: [String: Int] = [:]
    private var indexStamp = ""

    private func rebuildRecordIndexIfNeeded() {
        let stamp = "\(records.count)|\(records.first?.infohash ?? "")|\(records.last?.infohash ?? "")"
        if stamp == indexStamp, !hashIndex.isEmpty { return }
        var h: [String: Int] = [:]
        var f: [String: Int] = [:]
        h.reserveCapacity(records.count)
        f.reserveCapacity(records.count / 4)
        for (i, r) in records.enumerated() {
            let k = r.infohash.lowercased()
            if !k.isEmpty, h[k] == nil { h[k] = i }
            if !r.fileID.isEmpty, f[r.fileID] == nil { f[r.fileID] = i }
        }
        hashIndex = h
        fileIndex = f
        indexStamp = stamp
    }

    /// 这一部的全套图（封面 + 详情页截图）。没有截图时至少给封面一张。
    static func pictures(of r: Record) -> [String] {
        var out: [String] = []
        if !r.cover.isEmpty { out.append(r.cover) }
        for u in (r.imgs ?? []) where !u.isEmpty && !out.contains(u) { out.append(u) }
        return out
    }

    private static func newer(_ a: Record, _ b: Record) -> Bool {
        // 用户口径：像官网那样「按发行日期从新到旧」。
        // 以前第一顺位是站上的收录日期(addedAt)，于是一部 23 年的老片
        // 被站上今天重新收录，就压在今天的新片前面了。
        // 现在发行日期说了算，没有发行日期的才退到收录日期。
        let aa = a.date.isEmpty ? (a.addedAt ?? "") : a.date
        let bb = b.date.isEmpty ? (b.addedAt ?? "") : b.date
        if aa != bb {
            if aa.isEmpty { return false }
            if bb.isEmpty { return true }
            return aa > bb
        }
        // 同一天：站上收录得晚的排前面（同一天内的新品）
        let ax = a.addedAt ?? ""
        let bx = b.addedAt ?? ""
        if ax != bx { return ax > bx }
        return a.submittedAt > b.submittedAt
    }

    // MARK: - 同一部片只留一条

    /// 站上同一部片常挂着好几个种子：不同发布组重打包、MP4 与 MKV、4K 与 1080 混排，
    /// 每个种子一个 infohash。只按 infohash 去重挡不住这种重复，片墙上就会出现
    /// 「Sonya Marmelade 两遍、Eve Sweet 两遍」。
    ///
    /// 这里再加一层「成片指纹」= 厂牌 + 发行日期 + 片名主体前三个词。
    /// 发布组、画质、容器、编码这些尾巴全部洗掉，所以点名的那两条
    /// `...2160p MP4-P2P XC` 和 `...2160p MP4-KTR` 会认成同一部。
    static func filmKey(_ r: Record) -> String {
        filmKey(title: r.title,
                studio: r.studio.isEmpty ? MagnetParse.studio(r.title) : r.studio,
                date: r.date.isEmpty ? MagnetParse.date(r.title) : r.date,
                fallback: r.infohash)
    }

    nonisolated static func filmKey(title: String, studio: String, date: String,
                        fallback: String = "") -> String {
        // 这些词只说明「哪个版本」，不说明「哪一部片」
        let junk: Set<String> = ["2160p", "1440p", "1080p", "720p", "480p", "4k", "uhd",
                                 "hdr", "hdr10", "dv", "dolby", "vision", "x264", "x265",
                                 "h264", "h265", "hevc", "avc", "av1", "10bit", "8bit",
                                 "6ch", "aac", "ac3", "eac3", "dts", "ddp", "dd", "mp4",
                                 "mkv", "mov", "avi", "wmv", "web", "webdl", "webrip",
                                 "bluray", "bdrip", "brrip", "dvdrip", "remux", "repack",
                                 "proper", "internal", "uncensored", "leak", "xxx",
                                 "p2p", "xc", "ktr", "rarbg", "scene", "hq", "fullhd"]

        // 先把发行日期整段抹掉（26 11 22 / 2024.05.12 这类）——日期已经单独进了 key，
        // 留在词里没意义。但 "Part 3" 这种序号必须保住，所以不能简单地「跳过所有纯数字」，
        // 否则 "Anal Loving 3" 和 "Anal Loving 4" 会被合上一部。
        var scrubbed = title
        let source = title as NSString
        let all = NSRange(location: 0, length: source.length)
        if let m = MagnetParse.date4RE.firstMatch(in: title, range: all), m.numberOfRanges >= 4,
           MagnetParse.validDate(source.substring(with: m.range(at: 2)),
                                 source.substring(with: m.range(at: 3))) {
            scrubbed = source.replacingCharacters(in: m.range, with: " ")
        } else {
            for m in MagnetParse.date2RE.matches(in: title, range: all) {
                let yy = Int(source.substring(with: m.range(at: 1))) ?? 0
                let mo = source.substring(with: m.range(at: 2))
                let dd = source.substring(with: m.range(at: 3))
                guard yy >= 10, yy <= 35, MagnetParse.validDate(mo, dd) else { continue }
                scrubbed = (scrubbed as NSString).replacingCharacters(in: m.range, with: " ")
                break
            }
        }

        var tokens: [String] = []
        var cur = ""
        for ch in scrubbed.lowercased() {
            if ch.isLetter || ch.isNumber {
                cur.append(ch)
            } else if !cur.isEmpty {
                tokens.append(cur)
                cur = ""
            }
        }
        if !cur.isEmpty { tokens.append(cur) }

        let studioFlat = MagnetParse.flatLower(studio)
        var body: [String] = []
        for t in tokens {
            // 单个字母不算信息；但一位数字（Part 3 / Vol 2）要留
            if t.count < 2 && !t.allSatisfy({ $0.isNumber }) { continue }
            if junk.contains(t) { continue }
            if t.count >= 4 && t.allSatisfy({ $0.isNumber }) { continue }   // 2160 / 1080 / 265
            // 厂牌本身不算片名：TushyRaw / Tushy Raw 两种写法都要跳过
            if !studioFlat.isEmpty && (studioFlat.contains(t) || t.contains(studioFlat)) { continue }
            if !MagnetParse.studio(t).isEmpty { continue }     // 片名里混进来的别家厂牌
            body.append(t)
            if body.count >= 4 { break }
        }

        let head = studioFlat + "|" + date
        if body.count >= 2 { return head + "|" + body.joined(separator: "-") }

        // 片名主体认不出来（只有一个词或全是杂词）：退回整条标题的归一化前缀，
        // 宁可合不上，也不把不相干的两部片塞成一条。
        let flat = MagnetParse.flatLower(title)
        if !flat.isEmpty { return head + "|" + String(flat.prefix(40)) }
        return head + "|" + fallback
    }

    /// 把同一部片的多个种子合成一条。返回保留的列表 + 「落选 infohash → 保留 infohash」映射
    /// （搜索结果按 hash 回查，合并后要跟着换，否则搜出来的卡片会凭空少几张）。
    ///
    /// 比对用的是「片名词前缀」而不是全等：站上有些标题会被截断
    /// （`Sonya Marmelade S...` 对 `Sonya Marmelade Swing And Sweat`），
    /// 全长相等反而合不上；而 `Part 2` / `Part 3` 这种卷号出现在第 4 个词上，
    /// 所以前缀至少要 2 个词、且必须逐词相同，卷号不同就不会被误合。
    static func collapse(_ list: [Record]) -> (kept: [Record], alias: [String: String]) {
        struct Group {
            var tokens: [String]
            var items: [Record]
        }
        var groups: [Group] = []
        var indexByLead: [String: [Int]] = [:]

        for r in list {
            let key = filmKey(r)
            let parts = key.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
            let head = parts.isEmpty ? "" : String(parts[0])
            let body = parts.count > 2 ? String(parts[2]) : ""
            let tokens = body.isEmpty ? [] : body.split(separator: "-").map(String.init)
            let lead = head + "|" + tokens.prefix(2).joined(separator: "-")

            var matched: Int? = nil
            for i in (indexByLead[lead] ?? []) where sameFilm(groups[i].tokens, tokens) {
                matched = i
                break
            }
            if let i = matched {
                groups[i].items.append(r)
                if tokens.count > groups[i].tokens.count { groups[i].tokens = tokens }
            } else {
                groups.append(Group(tokens: tokens, items: [r]))
                indexByLead[lead, default: []].append(groups.count - 1)
            }
        }

        var kept: [Record] = []
        var alias: [String: String] = [:]
        for g in groups {
            guard var main = g.items.first else { continue }
            for other in g.items.dropFirst() where better(other, main) { main = other }
            for other in g.items where other.infohash.lowercased() != main.infohash.lowercased() {
                fill(&main, from: other)
                alias[other.infohash.lowercased()] = main.infohash.lowercased()
            }
            kept.append(main)
        }
        return (kept, alias)
    }

    /// 两个片名主体是不是同一部：逐词比到较短的那个为止，至少要比 2 个词。
    /// 只有一个词（认不出片名时的兜底串）必须完全相等才算。
    private static func sameFilm(_ a: [String], _ b: [String]) -> Bool {
        if a == b { return true }
        let n = min(a.count, b.count)
        guard n >= 2 else { return false }
        for i in 0..<n where a[i] != b[i] { return false }
        return true
    }

    /// 两个种子留谁：能播的 > 正在离线的 > 还没动的 > 判过失败的；同档再看画质、体积。
    /// 末位用 hash 比大小兜底，保证同一批数据来回算结果一致，不会跳来跳去。
    /// 「标着 4K 但体积不像 4K」的一律不算数：612MB 的 90 分钟片子就是 480p。
    /// 体积没给的（站上不写）按标签信它，下完再拿 115 报的宽高核。
    static func real4K(_ r: Record) -> Bool {
        guard r.quality == "4K" else { return false }
        if MagnetParse.saysLowQuality(r.title) { return false }
        let b = MagnetParse.bytes(r.size)
        return b == 0 || b >= StudioWeekly.min4KBytes
    }

    static func better(_ a: Record, _ b: Record) -> Bool {
        let sa = statusRank(a), sb = statusRank(b)
        if sa != sb { return sa > sb }
        let qa = real4K(a) ? 1 : 0
        let qb = real4K(b) ? 1 : 0
        if qa != qb { return qa > qb }
        let va = gigaBytes(a.size), vb = gigaBytes(b.size)
        if abs(va - vb) > 0.01 { return va > vb }
        if a.cover.isEmpty != b.cover.isEmpty { return !a.cover.isEmpty }
        return a.infohash < b.infohash
    }

    private static func statusRank(_ r: Record) -> Int {
        if r.done { return 4 }
        if r.status == 1 { return 3 }
        if r.status == -1 { return 1 }
        return 2
    }

    /// "12.5 GB" → 12.5（只用来比大小，认不出就是 0）
    private static func gigaBytes(_ text: String) -> Double {
        var num = ""
        var unit = ""
        for ch in text.uppercased() {
            if ch.isNumber || ch == "." {
                if unit.isEmpty { num.append(ch) }
            } else if ch.isLetter {
                unit.append(ch)
            }
        }
        guard let v = Double(num) else { return 0 }
        if unit.hasPrefix("T") { return v * 1024 }
        if unit.hasPrefix("G") { return v }
        if unit.hasPrefix("M") { return v / 1024 }
        return v / (1024 * 1024)
    }

    /// 落选的那个种子别白抓：它有的字段补到留下的这条上
    private static func fill(_ r: inout Record, from o: Record) {
        if r.cover.isEmpty, !o.cover.isEmpty { r.cover = o.cover }
        if r.studio.isEmpty, !o.studio.isEmpty { r.studio = o.studio }
        if r.date.isEmpty, !o.date.isEmpty { r.date = o.date }
        if r.quality.isEmpty, !o.quality.isEmpty { r.quality = o.quality }
        if r.size.isEmpty, !o.size.isEmpty { r.size = o.size }
        if r.magnet.isEmpty, !o.magnet.isEmpty { r.magnet = o.magnet }
        if r.page.isEmpty, !o.page.isEmpty { r.page = o.page }
        if r.title.count < o.title.count { r.title = o.title }
        if (r.cast ?? []).isEmpty, let c = o.cast, !c.isEmpty { r.cast = c }
    }

    // MARK: - 演员合集

    struct Actor: Identifiable, Hashable {
        var name: String
        var count: Int
        /// 拿她某一部片的封面当头像
        var cover: String
        var id: String { name.lowercased() }
    }

    /// 专区里的演员。只留作品数 ≥ 2 的：
    /// 一条片一个名字的那种挂上去没意义，反而把横栏塞满。
    /// 演员栏。以前是**每次界面重绘都扫一遍全表**（四千多条 + 每条解析演员名），
    /// 一进这一区、每滑一下就重算一次 —— 这也是「划起来一顿一顿」的一份子。
    private var actorsStamp = ""
    private var actorsCache: [Actor] = []

    var actors: [Actor] {
        let stamp = "\(records.count)|\(records.first?.infohash ?? "")|\(Self.only4K)|\(Self.onlyStudios)"
        if stamp == actorsStamp { return actorsCache }
        let out = computeActors()
        actorsCache = out
        actorsStamp = stamp
        return out
    }

    private func computeActors() -> [Actor] {
        var map: [String: (name: String, count: Int, cover: String)] = [:]
        for r in records {
            if Self.only4K && r.quality == "1080P" { continue }
            // 这里以前比的是 r.studio 这个原始字段，跟片墙上认厂的口径不一致：
            // 标题开头明明写着 Blacked、字段却是空的那一批，演员栏里全被漏掉。
            if Self.onlyStudios && !Self.isBigStudio(Self.studioName(r)) { continue }
            for n in r.people {
                let key = Self.nameKey(n)
                guard !key.isEmpty else { continue }
                var e = map[key] ?? (n, 0, "")
                e.count += 1
                if e.cover.isEmpty { e.cover = r.cover }
                map[key] = e
            }
        }
        return map.values
            .filter { $0.count >= 2 }
            .sorted { a, b in
                if a.count != b.count { return a.count > b.count }
                return a.name.lowercased() < b.name.lowercased()
            }
            .map { Actor(name: $0.name, count: $0.count, cover: $0.cover) }
    }

    /// 某位演员的作品墙（按发行日期新到旧）
    func memberCards(for name: String) -> [VideoItem] {
        let key = Self.nameKey(name)
        guard !key.isEmpty else { return [] }
        return records
            .filter { r in r.people.contains { Self.nameKey($0) == key } }
            .sorted(by: Self.newer)
            .compactMap { Self.makeCard($0, hideLocal: false) }
    }

    /// 演员名归一：大小写、空格、点号、连字符都不算区别
    static func nameKey(_ raw: String) -> String {
        var out = ""
        for ch in raw.lowercased() where ch.isLetter || ch.isNumber { out.append(ch) }
        return out
    }

    // MARK: - 搜索（自己找片）

    /// 搜索结果转卡片。这里不过画质/厂牌筛选：
    /// 用户主动搜的东西，就按站上搜到的原样给他。
    var searchCards: [VideoItem] {
        guard !searchHashes.isEmpty else { return [] }
        var byHash: [String: Record] = [:]
        for r in records { byHash[r.infohash.lowercased()] = r }
        return searchHashes.compactMap { h in
            guard let r = byHash[h.lowercased()] else { return nil }
            return Self.makeCard(r, filtered: false)
        }
    }

    /// 搜索结果的顶栏说明：找人的时候说清「命中几部她的」「站上滤掉多少条无关的」。
    var searchSummary: String {
        let n = searchCards.count
        if !searchName.isEmpty {
            var s = "\(n) 部 · 名字对得上「\(searchName)」"
            if searchFiltered > 0 { s += " · 站上另有 \(searchFiltered) 条同词无关的已滤掉" }
            return s
        }
        return "\(n) 部 · 站上按关键词给的原样结果"
    }

    var searching: Bool { !searchKeyword.isEmpty || !searchHashes.isEmpty }

    func clearSearch() {
        searchKeyword = ""
        searchHashes = []
        searchName = ""
        searchFiltered = 0
        canSearchMore = false
        searchNextURL = nil
        searchQueries = []
        searchSiteBase = ""
        searchTemplate = ""
        lastNote = ""
    }

    // MARK: - 离线索引（服务器抓好的片单）

    /// 进页面顺手调一次：有缓存先上屏，超过 6 小时就后台更新。
    func refreshFeedIfStale() async {
        // 先把上次落盘那份读上来：磁盘里只存「有状态的几条」，
        // 目录本身在这里补回来，不然进页面会先看到一面空墙。
        if records.count < 80 {
            let c = await XxxClubFeed.cachedItems()
            if !c.isEmpty {
                ingest(c)
                feedCount = c.count
                feedNote = "索引 \(c.count) 部（上次那份）"
            }
        }
        if Date().timeIntervalSince1970 - Self.feedAt < 6 * 3600 { return }
        // 刚试过但没成功（网络差）的话别每一页都去撞一次，十分钟后再说
        if Date().timeIntervalSince1970 - Self.feedTryAt < 600 { return }
        await refreshFeed(force: false)
    }

    /// 自检专用：**只读本地那份索引**并进来，一步网络都不走。
    ///
    /// 为什么单独开这一条：自检跑在云端模拟器里，`refreshFeedIfStale` 会走网络
    /// （索引 1.6MB / 四千多条），拉完还要解析 + 重建卡片，全在自检那条链上。
    /// 主线程被占着的时候，外面套的超时也不管用——定时任务同样轮不上，
    /// 结果就是报告写不出来、云端只看到「没跑自检」。CI 那边已经把真索引塞进
    /// Caches 了，这里直接读它，既不依赖网络，也不会把自检拖死。
    /// 返回并进来的条数（读不到就是 0）。
    @discardableResult
    func nvIngestCachedFeed() async -> Int {
        let t0 = CFAbsoluteTimeGetCurrent()
        let c = await XxxClubFeed.cachedItems()
        let t1 = CFAbsoluteTimeGetCurrent()
        guard !c.isEmpty else { return 0 }
        // 四千多条的日期 / 厂牌解析以前全在主线程跑（自检里「并片墙」5.4 秒）。
        // 这一步是纯字符串正则，跟界面无关，先丢后台把缓存焐热，
        // 主线程再跑 ingest 时全是查表。
        await Task.detached(priority: .userInitiated) {
            for it in c {
                _ = MagnetParse.date(it.title)
                _ = MagnetParse.studioLeading(it.title)
            }
        }.value
        let t2 = CFAbsoluteTimeGetCurrent()
        ingest(c)
        let t3 = CFAbsoluteTimeGetCurrent()
        feedCount = c.count
        feedNote = "自检：本地索引 \(c.count) 部"
        NVTrace.mark("selfcheck-prep",
                     "片墙 读盘解码 \(Int((t1 - t0) * 1000))ms · 解析预热 \(Int((t2 - t1) * 1000))ms · 合并上屏 \(Int((t3 - t2) * 1000))ms")
        return c.count
    }

    /// 取服务器那份索引并并进片墙。
    ///
    /// 为什么不再让手机现场抓：站点一回 502 / 撞人机验证，现场抓就是白页，
    /// 表现成「搜不出东西」和「墙上永远是旧的」。索引在服务器上抓，客户端只读。
    func refreshFeed(force: Bool) async {
        guard !feedLoading else { return }
        feedLoading = true
        defer { feedLoading = false }
        phase = "取片单索引…"
        let r = await XxxClubFeed.load(force: force)
        phase = ""
        feedCount = r.items.count
        feedNote = r.note
        Self.feedTryAt = Date().timeIntervalSince1970
        guard !r.items.isEmpty else { return }
        // 跟自检那条一样：日期 / 厂牌解析先丢后台（主线程只管合并）
        if !r.items.isEmpty {
            let list = r.items
            await Task.detached(priority: .utility) {
                for it in list {
                    _ = MagnetParse.date(it.title)
                    _ = MagnetParse.studioLeading(it.title)
                }
            }.value
        }
        ingest(r.items)
        // 只有真从网上取到才记时间。以前不管拿到的是网络还是旧缓存都记，
        // 于是某次超时之后六小时都不再试 —— 片墙就死死卡在那一天。
        if r.fresh { Self.feedAt = Date().timeIntervalSince1970 }

        // 设备送回来的增量。服务器那份索引停在「机房还能抓动」的那天，
        // 新片全靠手机/iPad 用本机网络抓完送回中转站 —— 这里把它并进片墙，
        // 换设备、重装、别的口子打开，看到的都是同一批新片。
        let delta = await XxxClubIngest.recent()
        if !delta.isEmpty {
            let list = delta
            await Task.detached(priority: .utility) {
                for it in list {
                    _ = MagnetParse.date(it.title)
                    _ = MagnetParse.studioLeading(it.title)
                }
            }.value
            ingest(delta)
            feedNote = r.note + " · 设备补了 \(delta.count) 条"
        }
        // 上回没送出去的（在车上/网差的时候抓的），这会儿顺手补送
        Task { _ = await XxxClubIngest.retryPending() }

        // 服务器那份索引停在几天前（这个站给机房 IP 回 502，服务器抓不到新帖）：
        // 用户点「更新片单」是想看今天的新片，光拉这份旧的等于没更新。
        // 这里顺手用本机网络补一趟 —— 只有 force（用户亲手点的）才做，自动刷新不打扰。
        if force {
            let newest = r.items.compactMap { $0.added.isEmpty ? nil : $0.added }.max() ?? ""
            if newest < Self.todayText {
                feedNote = "服务器索引停在 \(newest.isEmpty ? "旧日期" : newest)，正在用本机网络补最新…"
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 400_000_000)
                    _ = await self.refreshFromDevice(quiet: false, detail: 27, budget: 150)
                }
            }
        }
    }

    // MARK: - 本机直连补最新（服务器被站点挡住时走这条）

    /// 上一次本机直连抓的时间（秒）。
    private static var deviceFeedAt: Double {
        get { UserDefaults.standard.double(forKey: Key.deviceFeedAt) }
        set { UserDefaults.standard.set(newValue, forKey: Key.deviceFeedAt) }
    }

    /// 上一次尝试取索引的时间（秒）——失败后用来做退避，别每页都撞。
    private static var feedTryAt: Double {
        get { UserDefaults.standard.double(forKey: "nv.xc.feed.tryAt") }
        set { UserDefaults.standard.set(newValue, forKey: "nv.xc.feed.tryAt") }
    }

    private static var todayText: String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date())
    }

    /// 用**用户自己的网络**去站上抓最新的一批。
    ///
    /// 为什么要有这条路：片单索引是服务器抓好、客户端只读的；而这站给机房 IP
    /// 回 502（服务器那边一条都抓不到），索引自然就停在抓得到的那天。
    /// 用户的 iPad 网络能进站 —— 那就让设备自己补，不再干等服务器。
    ///
    /// `quiet` 只在自动跑时用：不抢状态行（用户看不见它在那儿翻页），结论写 `siteNote`。
    @discardableResult
    func refreshFromDevice(quiet: Bool = false, detail: Int = 12, budget: Double = 80) async -> Int {
        guard !running, !feedLoading else { return 0 }
        running = true
        defer { running = false; if !quiet { phase = "" } }
        if !quiet { phase = "用本机连站点…" }
        Self.deviceFeedAt = Date().timeIntervalSince1970

        var hits: [MagnetHit] = []
        var notes: [String] = []
        var didAutoVerify = false
        // 手动点「更新片单」：8 个系列各搜一页、每页取 3 条详情。
        //
        // 以前这一趟只扫 4K 首页那 12 条详情。站上一天几十条，8 家的新片经常挤不进前 12，
        // 于是新片永远进不来 —— 用户看到的就是「站上明明有 26.11.25 的 Milfy，
        // 客户端最新还停在 11.18」。现在按系列名去站上搜，每家都能拿到自己最新的几条。
        let perPath = quiet ? 0 : 3
        let paths = quiet ? Self.listPaths(page: 1)
                          : (Self.seriesPaths() + Self.listPaths(page: 1))
        let detailCap = quiet ? detail : max(detail, 27)
        let bases = await MagnetSites.reachableFirst(MagnetSites.list(from: StudioWeekly.siteRaw))
        for base in bases {
            let host = URL(string: base)?.host ?? base
            var crawler = MagnetCrawler()
            crawler.onPhase = { [weak self] s in if !quiet { self?.phase = s } }
            hits = await crawler.browse(base: base, paths: paths,
                                        maxDetail: detailCap, budget: budget,
                                        perPath: perPath)
            // 撞上要真点一下的验证页：这一趟只过一次验证
            if hits.isEmpty, crawler.hitChallenge, SiteChallenge.autoVerify, !didAutoVerify {
                didAutoVerify = true
                let before = SiteChallenge.shared.verifiedAt
                SiteChallenge.shared.requestVerify()
                if !quiet { phase = "等你在验证页上点一下…" }
                if await Self.waitVerified(since: before, timeout: 120) {
                    crawler = MagnetCrawler()
                    crawler.onPhase = { [weak self] s in if !quiet { self?.phase = s } }
                    hits = await crawler.browse(base: base, paths: paths,
                                                maxDetail: detailCap, budget: budget,
                                                perPath: perPath)
                }
            }
            if !hits.isEmpty { break }
            if crawler.hitChallenge {
                notes.append("\(host) → 站上人机验证挡着（点顶栏「过验证」过一次就好）")
            } else if let first = crawler.pageNotes.first {
                notes.append("\(host) → \(first)")
            } else {
                notes.append("\(host) → 一个页面都没打开（超时 / 被挡 / 域名没解析）")
            }
        }

        guard !hits.isEmpty else {
            diag = notes
            let why = notes.first ?? ""
            siteNote = "本机直连：这趟没抓到。" + why
            return 0
        }
        diag = []
        let added = merge(hits)
        save()

        // 这一趟抓到的东西送回中转站：别的设备、以后重装的、手机上跑的那套，
        // 拿到的都是同一批新片（服务器那边抓不动这站，只能靠设备送）。
        let batch = hits
        Task { _ = await XxxClubIngest.push(batch) }

        // 站上「这批最新的片名日期」：片名里带日期（Tushy 26 11 24 …）认得出，
        // 认不出就空着，不瞎猜。有这个数就能一眼分清「站上真没新片」和「App 没去取」。
        let newest = records.compactMap { r -> String? in
            let d = Self.issueDate(r)
            return d.isEmpty ? nil : d
        }.max() ?? ""
        var note = "本机直连：站上给 \(hits.count) 部 · 新增 \(added) 部"
        if !newest.isEmpty { note += " · 这批最新片名日期 \(newest)" }
        if added == 0 { note += "（这一页都已在墙上，站上也没更新的）" }
        siteNote = note
        return added
    }

    /// 进这一区时顺手调一次：本地片单还停在前天以前、且 6 小时没本机抓过，就静默补一趟。
    ///
    /// 限流很要紧：这一趟要开 WebKit 翻列表、进详情页，抓太勤会被站拉黑，
    /// 而且老机型上连着翻页也抢 CPU。6 小时一次、只抓第一页（12 条详情）够了。
    func autoFillIfStale() async {
        guard !running, !feedLoading else { return }
        let now = Date().timeIntervalSince1970
        guard now - Self.deviceFeedAt > 6 * 3600 else { return }
        let newest = newestSiteDay
        if !newest.isEmpty, newest >= Self.todayText { return }
        // 先等首屏画完再开抓：这一趟要开网页容器翻页、进详情页，
        // 跟首屏抢 CPU 不值当（老机型上尤其）。8 秒后用户还在这一区、没在搜，就悄悄补。
        try? await Task.sleep(nanoseconds: 8_000_000_000)
        guard !running, !feedLoading, !searching else { return }
        await refreshFromDevice(quiet: true)
    }

    /// 把索引里的条目并进本地记录：同一条（infohash）只更新图和字段，
    /// 下载状态（status / fileID / note）一个都不动。
    private func ingest(_ list: [XxxClubFeedItem]) {
        var byHash: [String: Record] = [:]
        for r in records { byHash[r.infohash.lowercased()] = r }

        for it in list {
            let h = it.infohash.lowercased()
            guard !h.isEmpty, !it.magnet.isEmpty else { continue }
            let q = Self.qualityNorm(it.quality)
            let imgs = it.shots.filter { !$0.isEmpty }
            // 索引里那个 `date` 以前抓的是站上的 **Added Date**（收录时间），
            // 被一路当成发行日期用：卡片上写着 26-11，片名里其实是 23 年的片。
            // 发行日期只有片名里有（`Blacked 23 05 12 …` / `XVideosRED 21 10 2026 …`），
            // 所以这里以片名为准；片名里抠不出来的才留索引那个日期兜底。
            //
            // 例外（343 起）：服务器在索引里带了 `series` / `vg` 的，那是按
            // Vixen Group 官网核过的 —— 日期用官网的发片日期、封面用官网那张。
            // 站上写错的日期（比如整批 Wifey 都写成 3 月 9 日）以官网为准。
            let issue = MagnetParse.date(it.title)
            let verified = !it.series.isEmpty && !it.vg.isEmpty
            if var old = byHash[h] {
                if old.cover.isEmpty { old.cover = it.poster }
                if !imgs.isEmpty { old.imgs = imgs }
                if old.quality.isEmpty { old.quality = q }
                if old.studio.isEmpty { old.studio = MagnetParse.studioLeading(it.title) ?? "" }
                if verified {
                    old.series = it.series
                    old.vg = it.vg
                    old.vgTitle = it.vgTitle.isEmpty ? nil : it.vgTitle
                    if !it.poster.isEmpty {
                        if old.sitePoster == nil { old.sitePoster = old.cover }
                        old.cover = it.poster
                    }
                    old.date = it.date
                } else {
                    // 老记录里存的可能是收录日期：一律用片名里的发行日期覆盖掉
                    if !issue.isEmpty { old.date = issue } else if old.date.isEmpty { old.date = it.date }
                }
                if old.addedAt == nil, !it.added.isEmpty { old.addedAt = it.added }
                if old.size.isEmpty { old.size = it.size }
                if (old.cast ?? []).isEmpty, !it.cast.isEmpty { old.cast = it.cast }
                if old.page.isEmpty { old.page = it.page }
                if old.title.isEmpty { old.title = it.title }
                byHash[h] = old
            } else {
                var rec = Record(infohash: h,
                                 title: it.title,
                                 magnet: it.magnet,
                                 cover: it.poster,
                                 imgs: imgs.isEmpty ? nil : imgs,
                                 quality: q,
                                 studio: MagnetParse.studioLeading(it.title) ?? "",
                                 date: verified ? it.date : (issue.isEmpty ? it.date : issue),
                                 addedAt: it.added.isEmpty ? nil : it.added,
                                 size: it.size,
                                 page: it.page,
                                 cast: it.cast.isEmpty ? nil : it.cast,
                                 status: 0,
                                 fileID: "",
                                 wanted: false,
                                 submittedAt: 0,
                                 note: "")
                if verified {
                    rec.series = it.series
                    rec.vg = it.vg
                    rec.vgTitle = it.vgTitle.isEmpty ? nil : it.vgTitle
                    rec.sitePoster = it.sitePoster.isEmpty ? nil : it.sitePoster
                }
                byHash[h] = rec
            }
        }

        let merged = Array(byHash.values)
        let collapsed = Self.collapse(merged)
        lastAlias = collapsed.alias
        records = collapsed.kept.sorted(by: Self.newer)
        save()
    }

    private static func qualityNorm(_ s: String) -> String {
        let t = s.uppercased()
        if t.contains("2160") || t.contains("4K") { return "4K" }
        if t.contains("1080") { return "1080P" }
        if t.contains("720") { return "720P" }
        if t.contains("480") { return "480P" }
        return ""
    }

    /// 本地索引里搜：不等网页、断网也能搜。
    ///
    /// 返回命中的记录（新的在前）。`allTokens` 为真时要求每个词都出现，
    /// 否则按命中词数排序 —— 用户打「blacked blake」这种半截词也能找得到。
    static func localHits(_ raw: String, in list: [Record], limit: Int = 400) -> [Record] {
        let q = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard q.count >= 2 else { return [] }
        let tokens = q.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init).filter { $0.count >= 2 }
        let needles = tokens.isEmpty ? [q] : tokens

        var scored: [(Record, Int)] = []
        for r in list {
            var hay = r.title.lowercased() + " " + r.date + " " + r.size.lowercased()
            hay += " " + Self.studioName(r).lowercased()
            hay += " " + (r.cast ?? []).joined(separator: " ").lowercased()
            var hit = 0
            for n in needles where hay.contains(n) { hit += 1 }
            guard hit > 0 else { continue }
            // 整串命中（搜番号、整句片名）优先
            let bonus = hay.contains(q) ? 100 : 0
            scored.append((r, hit + bonus))
        }
        guard !scored.isEmpty else { return [] }
        let full = scored.filter { $0.1 >= needles.count }
        let pool = full.isEmpty ? scored : full
        return pool.sorted { a, b in
            if a.1 != b.1 { return a.1 > b.1 }
            return Self.newer(a.0, b.0)
        }.prefix(limit).map { $0.0 }
    }

    /// 在站上搜一批。
    ///
    /// 分两条路：
    /// - 关键词像人名（`Jessi Rae` / `jessirae`）→ 走「找人」：按名字核对 + 自动翻页，
    ///   站上那些「关键词沾边但不是她」的结果不往墙上摆（v309 之前就是原样全摆，
    ///   搜一个人只出来一部是她的，剩下全是别人的）。
    /// - 厂牌 / 片名片段 → 走原来的关键词搜索，原样给。
    func search(_ raw: String) async {
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !running else { return }

        // 先搜本地索引：服务器已经抓好的那份，秒出，不看站上脸色。
        // 以前这里一上来就现场开网页抓，站一挡（502 / 人机验证）就是「什么都搜不到」。
        let local = Self.localHits(q, in: records)
        if !local.isEmpty {
            clearSearchState()
            searchKeyword = q
            searchHashes = local.map { $0.infohash }
            searchFiltered = 0
            lastNote = "索引里搜到 \(local.count) 部（离线也能搜）"
                + (local.count >= 400 ? "，先给最近的 400 部" : "")
                + "；索引里没有的再点「站上再搜」"
            return
        }
        await searchSite(q)
    }

    /// 只去站上搜（本地索引没有时才走；界面上也能手动点）。
    func searchSite(_ raw: String) async {
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !running else { return }
        running = true
        defer { running = false; phase = "" }

        if MagnetParse.looksLikeName(q) {
            phase = "搜「\(q)」（按演员名核对）…"
            let r = await searchPerson(q)
            if r.hits > 0 { return }
            await searchRaw(q, because: r.why, sawEntries: r.seen)
        } else {
            await searchRaw(q, because: "", sawEntries: 0)
        }
    }

    /// 站上有没有叫这个名字的演员（从已经抓到的记录里认一下标准写法）。
    ///
    /// 用户常把名字连写成 `jessirae`，站上标题写的是 `Jessi Rae`：
    /// 把标准写法捞出来，搜索变体和界面展示都用真名，命中率高得多。
    private func knownName(for q: String) -> String? {
        let key = Self.nameKey(q)
        guard key.count >= 5 else { return nil }
        for r in records {
            for c in r.people where Self.nameKey(c) == key { return c }
        }
        return nil
    }

    private static func hashes(of hits: [MagnetHit], alias: [String: String]) -> [String] {
        var seen = Set<String>()
        return hits.compactMap { h -> String? in
            let kept = alias[h.infohash.lowercased()] ?? h.infohash.lowercased()
            if seen.contains(kept) { return nil }
            seen.insert(kept)
            return kept
        }
    }

    /// 按演员名搜：名字核对 + 翻页 + 几种写法都问一遍。
    /// 返回命中条数；0 条时把「为什么」带回去，让调用方好说实话。
    private func searchPerson(_ q: String) async -> (hits: Int, why: String, seen: Int) {
        let known = knownName(for: q)
        let name = known ?? q
        let variants = MagnetParse.nameVariants(q, known: known)

        var hits: [MagnetHit] = []
        var usedBase = ""
        var usedTpl = ""
        var seenTotal = 0
        var nextURL: String?
        var why = ""

        for base in MagnetSites.list(from: StudioWeekly.siteRaw) {
            let host = URL(string: base)?.host ?? base
            let crawler = MagnetCrawler()
            crawler.onPhase = { [weak self] s in self?.phase = s }

            var tpl = StudioWeekly.template
            if tpl.isEmpty {
                phase = "先认一下 \(host) 的搜索路径…"
                let p = await crawler.probe(base: base, query: variants[0], budget: 70)
                if p.ok {
                    tpl = p.template
                    StudioWeekly.template = p.template
                } else {
                    why = p.note
                    continue
                }
            }

            let r = await crawler.searchPages(base: base, template: tpl, queries: variants,
                                              nameQuery: name, pages: 3,
                                              detailPerPage: 8, maxDetail: 36, budget: 210)
            seenTotal += r.seen
            if !r.hits.isEmpty {
                hits = r.hits
                usedBase = base
                usedTpl = tpl
                nextURL = r.next
                break
            }
            why = r.note.isEmpty ? "\(host) 搜「\(variants[0])」没出条目" : "\(host)：\(r.note)"
        }

        guard !hits.isEmpty else { return (0, why, seenTotal) }

        merge(hits)
        save()
        searchKeyword = q
        searchName = name
        searchFiltered = max(0, seenTotal - hits.count)
        canSearchMore = nextURL != nil
        searchNextURL = nextURL
        searchQueries = variants
        searchSiteBase = usedBase
        searchTemplate = usedTpl
        searchHashes = Self.hashes(of: hits, alias: lastAlias)
        lastNote = "站上搜「\(name)」：\(hits.count) 部名字对得上"
            + (searchFiltered > 0 ? "，另有 \(searchFiltered) 条同词无关的已滤掉" : "")
            + (canSearchMore ? "；她的片可能还有，点「再搜几页」往下翻" : "")
        return (hits.count, "", seenTotal)
    }

    /// 「再搜几页」：从上次停下的下一页接着翻，新命中的并进当前结果。
    func searchMore() async {
        guard let next = searchNextURL, !running, !searchSiteBase.isEmpty,
              !searchName.isEmpty else { return }
        let name = searchName
        running = true
        phase = "往后翻页…"
        defer { running = false; phase = "" }

        let crawler = MagnetCrawler()
        crawler.onPhase = { [weak self] s in self?.phase = s }
        let r = await crawler.searchPages(base: searchSiteBase, template: searchTemplate,
                                          queries: searchQueries, nameQuery: name,
                                          startURL: next, pages: 3, detailPerPage: 8,
                                          maxDetail: 24, budget: 180)

        searchNextURL = r.next
        canSearchMore = (r.next != nil) && !r.hits.isEmpty
        guard !r.hits.isEmpty else {
            lastNote = "往后翻了几页，没有再出现「\(name)」的片（这一轮到底了）"
            return
        }
        merge(r.hits)
        save()
        let head = Self.hashes(of: r.hits, alias: lastAlias)
        var list = searchHashes
        for h in head where !list.contains(h) { list.append(h) }
        searchHashes = list
        searchFiltered += max(0, r.seen - r.hits.count)
        lastNote = "又翻到 \(head.count) 部「\(name)」的片，现在一共 \(list.count) 部"
            + (canSearchMore ? "；还能继续翻" : "（这轮翻到底了）")
    }

    /// 纯关键词搜索：站上给什么摆什么（厂牌 / 片名片段 / 认不出人名的词走这条）。
    private func searchRaw(_ q: String, because: String, sawEntries: Int) async {
        phase = "搜「\(q)」…"
        lastNote = ""
        clearSearchState()

        var hits: [MagnetHit] = []
        var usedHost = ""
        var why = ""

        for base in MagnetSites.list(from: StudioWeekly.siteRaw) {
            let host = URL(string: base)?.host ?? base
            let crawler = MagnetCrawler()
            crawler.onPhase = { [weak self] s in self?.phase = s }

            var tpl = StudioWeekly.template
            if tpl.isEmpty {
                phase = "先认一下 \(host) 的搜索路径…"
                let p = await crawler.probe(base: base, query: q, budget: 70)
                if p.ok {
                    tpl = p.template
                    StudioWeekly.template = p.template
                } else {
                    why = p.note
                    continue
                }
            }

            let found = await crawler.search(base: base, template: tpl, query: q,
                                             studios: [], allow4K: true, allow1080: true,
                                             maxDetail: Self.searchDetail, budget: 130)
            if !found.isEmpty {
                hits = found
                usedHost = host
                break
            }
            why = "\(host) 搜「\(q)」没出条目"
        }

        guard !hits.isEmpty else {
            searchKeyword = q
            searchHashes = []
            let extra = sawEntries > 0
                ? "站上按这个词给了 \(sawEntries) 条，但没有一条的名字对得上「\(q)」。"
                : ""
            lastNote = extra + (why.isEmpty
                ? "「\(q)」没搜到。换个写法再试：演员名照站上拼（如 Melissa Stratton），厂牌用英文（Blacked / Vixen）"
                : "「\(q)」没搜到：\(because.isEmpty ? why : because)")
            // 新片还没在站上架的时候，怎么搜都对不上。把片单里「站上收录到哪天」
            // 直接摆进结论里，一眼分得清是「搜索坏了」还是「站上还没发」。
            let newest = newestSiteDay
            if !newest.isEmpty {
                lastNote += "。片单里站上收录到 \(newest) —— 比这更新的片子得等站上先上架，进这一区会自动用本机网络补一趟"
            }
            return
        }

        merge(hits)
        save()
        searchKeyword = q
        searchHashes = Self.hashes(of: hits, alias: lastAlias)
        lastNote = "\(usedHost) 搜到 \(hits.count) 部（搜索结果不受画质/厂牌筛选影响）"
    }

    /// 只清搜索态那几个字段（不动正在跑的状态）
    private func clearSearchState() {
        searchHashes = []
        searchName = ""
        searchFiltered = 0
        canSearchMore = false
        searchNextURL = nil
        searchQueries = []
        searchSiteBase = ""
        searchTemplate = ""
    }

    /// 粘一条东西进来自己加片：详情页链接，或者一条 magnet。
    ///
    /// 详情页要开一次页面取磁力/封面/演员；magnet 不用联网，直接解析。
    /// 加完把视图切到「就这一条」，用户能立刻点它开始离线。
    func addLink(_ raw: String) async {
        let link = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !link.isEmpty, !running else { return }

        // 磁力：不用开网页，直接落一条记录
        if link.lowercased().hasPrefix("magnet:?") {
            guard let h = MagnetParse.hit(link: link, text: "", page: "") else {
                lastNote = "这条磁力看不懂：里面没有能认的 infohash"
                return
            }
            merge([h])
            save()
            searchKeyword = h.title.isEmpty ? "刚粘的磁力" : h.title
            // 这条要是站上已有同一部片的记录，会并到那一条上，hash 跟着换
            searchHashes = [lastAlias[h.infohash.lowercased()] ?? h.infohash]
            lastNote = "磁力已加入片墙，点一下就开始离线"
            return
        }

        running = true
        phase = "打开这条详情页…"
        lastNote = ""
        defer { running = false; phase = "" }

        var hit: MagnetHit? = nil
        for base in MagnetSites.list(from: StudioWeekly.siteRaw) {
            let crawler = MagnetCrawler()
            crawler.onPhase = { [weak self] s in self?.phase = s }
            hit = await crawler.single(link: link, base: base)
            if hit != nil { break }
        }

        guard let h = hit else {
            lastNote = "这条没抓到：页面没打开（挑战页 / 被挡 / 链接不对），或者那一页上没有磁力"
            return
        }
        merge([h])
        save()
        searchKeyword = h.title.isEmpty ? "刚粘的这条" : h.title
        searchHashes = [lastAlias[h.infohash.lowercased()] ?? h.infohash]
        let name = h.title.isEmpty ? h.infohash : h.title
        lastNote = "已加入片墙：\(name)\(h.studio.isEmpty ? "" : " · \(h.studio)")"
    }

    // MARK: - 抓片单

    var pendingCount: Int { records.filter { ($0.status == 0 && $0.submittedAt > 0) || $0.status == 1 }.count }
    var doneCount: Int { records.filter { $0.done }.count }

    var overview: String {
        if !phase.isEmpty { return phase }
        if feedLoading { return "取片单索引…" }
        // 「8 系列最新的那片到哪天」——这一区到底有没有新片，看这一个日期最直接。
        // 以前只有「索引 N 部」，用户看不出「是站上没新片」还是「App 没更新」。
        var tail = " · 可播 \(doneCount) 部 · 离线中 \(pendingCount) 部"
        // 官网哪天、墙上哪天，分开写。
        // 以前这里只写「8 系列最新」，取的是**片墙索引**里最新那一条的日期，
        // 于是官网天天更新、顶栏永远停在 11-24，看着就像客户端根本没连官网。
        if !VixenGroupCatalog.shared.newestReleasedDay.isEmpty {
            tail += " · 官网最新 \(VixenGroupCatalog.shared.newestReleasedDay)"
        }
        if !eightSeriesNewestDay.isEmpty {
            tail += " · 墙上到 \(eightSeriesNewestDay)"
            if recentEightCount > 0 { tail += "（近三天 \(recentEightCount) 部）" }
        }
        if !feedNote.isEmpty { return feedNote + tail }
        let last = Self.lastFeed
        guard last > 0 else { return "还没抓过片单" }
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        let when = f.string(from: Date(timeIntervalSince1970: last))
        return "上次更新 \(when)" + tail
    }

    /// 近三天上墙的 8 系列 4K 有几部。
    /// 用户问「新片到底进没进来」，看这个数最直接：0 就是真没进来，非 0 就是进来了。
    var recentEightCount: Int {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        guard let edge = Calendar.current.date(byAdding: .day, value: -3, to: Date()) else { return 0 }
        let from = f.string(from: edge)
        var n = 0
        for r in records {
            guard let st = r.series, Self.bigStudios.contains(st), Self.is4K(r) else { continue }
            let d = r.date.isEmpty ? (r.addedAt ?? "") : r.date
            if d >= from { n += 1 }
        }
        return n
    }

    /// 片墙上 8 大系列里最新的发行日期（yyyy-MM-dd）。空 = 墙上还没有这一批。
    var eightSeriesNewestDay: String {
        var newest = ""
        for r in records {
            guard let s = r.series, Self.bigStudios.contains(s) else { continue }
            let d = r.date.isEmpty ? (r.addedAt ?? "") : r.date
            if d > newest { newest = d }
        }
        return newest
    }

    /// 抓片单。`more = true` 时往后翻一页（「再抓一批」）。
    func feed(more: Bool = false) async {
        guard !running else { return }
        running = true
        phase = "连站点…"
        lastNote = ""
        defer { running = false; phase = "" }

        let page = more ? Self.page + 1 : 1
        let paths = Self.listPaths(page: page)
        var hits: [MagnetHit] = []
        var usedHost = ""
        // 每个候选域名这趟都留下了什么：抓空时原样报给用户，不再只给一句「站点没给片」
        var notes: [String] = []

        // 先探一下哪个域名这一刻能连上：能连的排前面，省得为一个连不上的域名白等几分钟。
        let bases = await MagnetSites.reachableFirst(MagnetSites.list(from: StudioWeekly.siteRaw))
        // 自动过验证这件事，一趟抓片只做一次，免得卡在验证上死循环
        var didAutoVerify = false
        for base in bases {
            let host = URL(string: base)?.host ?? base
            var crawler = MagnetCrawler()
            crawler.onPhase = { [weak self] s in self?.phase = s }
            hits = await crawler.browse(base: base, paths: paths,
                                        maxDetail: Self.perRun, budget: 175)
            // 撞上要真点一下的验证页：直接把验证页摆出来，过完自动接着抓这一站
            if hits.isEmpty, crawler.hitChallenge, SiteChallenge.autoVerify, !didAutoVerify {
                didAutoVerify = true
                let before = SiteChallenge.shared.verifiedAt
                SiteChallenge.shared.requestVerify()
                phase = "等你在验证页上点一下…"
                if await Self.waitVerified(since: before, timeout: 180) {
                    phase = "验证过了，接着抓…"
                    crawler = MagnetCrawler()
                    crawler.onPhase = { [weak self] s in self?.phase = s }
                    hits = await crawler.browse(base: base, paths: paths,
                                                maxDetail: Self.perRun, budget: 175)
                }
            }
            if !hits.isEmpty {
                usedHost = host
                break
            }
            if crawler.hitChallenge {
                // 这个不是「站挂了」也不是「改版了」：页面停在验证页，过一次就好
                notes.append("\(host) → 站上人机验证挡着（点顶栏「过验证」过一次就好）")
                continue
            }
            if let first = crawler.pageNotes.first {
                // 第一行是首页/列表页的真实样子，最关键；后面几行（翻列表、退回首页）一起带上，
                // 一次就能看出是「站改版了没认出来」还是「站把请求挡了」。
                notes.append("\(host) → \(first)")
                for extra in crawler.pageNotes.dropFirst().prefix(3) {
                    notes.append("\(host) · \(extra)")
                }
            } else {
                notes.append("\(host) → 一个页面都没打开（超时 / 被挡 / 域名没解析）")
            }
        }

        guard !hits.isEmpty else {
            diag = notes
            var msg: String
            if notes.contains(where: { $0.contains("人机验证") }) {
                msg = "站上有人机验证挡着。点顶栏「过验证」，过一次回来再抓"
            } else if notes.contains(where: { $0.contains("源站故障") }) {
                msg = "站点在故障：候选域名回的都是 5xx（站自己挂了，不是你这边的问题）"
            } else if notes.contains(where: { $0.contains("被挡") }) {
                msg = "站点把请求挡了（换网络或等一会儿再试）"
            } else {
                msg = "站点这次没给片（域名可能换了，或者页面结构改了）"
            }
            if let first = notes.first { msg += "。\(first)" }
            lastNote = msg
            return
        }

        diag = []

        // 4K 分类那一页常常整页都是同一家厂（一家连发好几部），别家一条没有。
        // 开了「只看 8 大厂」时，把片墙上还是 0 部的那几家各补搜一次 ——
        // 不补的话就是「8 个厂只有 3 家上新片」，剩下 5 家像没抓到（v308 就是这个观感）。
        var filled: [String] = []
        if Self.onlyStudios, let base = MagnetSites.list(from: StudioWeekly.siteRaw).first {
            let have = Set(cards.compactMap { $0.studio.isEmpty ? nil : $0.studio })
            let missing = VideoItem.studios.filter { !have.contains($0) }
            if !missing.isEmpty {
                let started = Date()
                var tpl = StudioWeekly.template
                let crawler = MagnetCrawler()
                crawler.onPhase = { [weak self] s in self?.phase = s }
                if tpl.isEmpty {
                    phase = "认一下搜索路径…"
                    let p = await crawler.probe(base: base, query: missing[0], budget: 60)
                    if p.ok {
                        tpl = p.template
                        StudioWeekly.template = p.template
                    }
                }
                if !tpl.isEmpty {
                    for st in missing.prefix(4) {
                        // 整趟别拖太久：前面翻列表已经花掉不少，这里给个总闸。
                        if Date().timeIntervalSince(started) > 210 { break }
                        phase = "补一下「\(st)」的新片…"
                        let more = await crawler.search(base: base, template: tpl, query: st,
                                                        studios: [st],
                                                        allow4K: Self.only4K,
                                                        allow1080: !Self.only4K,
                                                        maxDetail: 4, budget: 45)
                        if !more.isEmpty {
                            hits.append(contentsOf: more)
                            filled.append(st)
                        }
                    }
                }
            }
        }

        let added = merge(hits)
        if more { Self.page = page }
        Self.lastFeed = Date().timeIntervalSince1970
        save()

        if added == 0 {
            lastNote = "\(usedHost) 这页 \(hits.count) 部都在片墙上了；再点一次「再抓一批」往后翻"
        } else {
            // 开了厂牌筛选时，抓到 34 部可能只留下几部——把这两个数都说出来，
            // 免得看着「新增 2 部」以为是没抓到东西。
            let shown = records.filter { Self.makeCard($0) != nil }.count
            if Self.onlyStudios {
                var note = "\(usedHost) 这趟看了 \(hits.count) 部，合并同片多个版本后新增 \(added) 部（只留 8 大厂，片墙上现在 \(shown) 部）"
                if !filled.isEmpty {
                    note += "；另外补搜了 \(filled.joined(separator: "、"))"
                }
                lastNote = note
            } else {
                lastNote = "抓到 \(hits.count) 部，新增 \(added) 部"
            }
        }
    }

    /// 等用户在验证页上过完（`verifiedAt` 变了就算过完）。超时就当没等到。
    private static func waitVerified(since: Double, timeout: Double) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if SiteChallenge.shared.verifiedAt > since { return true }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        return SiteChallenge.shared.verifiedAt > since
    }

    /// 站点体检：不抓片，只把每个候选域名的首页和两个列表页各打开一次，看它们给什么。
    ///
    /// 「片墙还是那三部」这种问题，以前只能靠猜：域名换了？被挡了？站挂了？
    /// 现在跑一遍就有白纸黑字——页面标题、有几条详情链接、页面上写没写错误码。
    func diagnose() async {
        guard !running else { return }
        running = true
        diag = []
        phase = "查站点…"
        defer { running = false; phase = "" }

        let paths = Array(Self.listPaths(page: 1).prefix(2))
        let bases = MagnetSites.list(from: StudioWeekly.siteRaw)
        guard !bases.isEmpty else {
            diag = ["一个候选域名都没配。设置 →「站点配置」里填一个 XXXClub 地址。"]
            return
        }
        var out: [String] = []
        for base in bases {
            let host = URL(string: base)?.host ?? base
            phase = "看 \(host)…"
            let crawler = MagnetCrawler()
            // 每一页要真等它加载完，整个过程可能一两分钟：状态行得让人看见在动
            crawler.onPhase = { [weak self] s in self?.phase = s }
            let lines = await crawler.inspect(base: base, paths: paths, budget: 75)
            if lines.isEmpty {
                out.append("\(host)：连首页都没打开（超时 / 被挡 / 域名没解析）")
            } else {
                for l in lines { out.append("\(host) \(l)") }
            }
            if out.count >= 9 { break }
        }
        diag = out
        let homeLines = out.filter { $0.contains("首页：") }
        let deadHomes = homeLines.filter { $0.contains("源站故障") }.count
        if !homeLines.isEmpty, deadHomes == homeLines.count {
            lastNote = "候选域名全是 5xx：站点自己挂了，不是你这边的问题，过一阵再点一次「查站」"
        } else {
            lastNote = "体检完了，结果在上面（可复制发我）"
        }
    }


    /// 这类站的分类代号和分页写法换过几次，多试几种比死守一条强。
    /// 列表页候选。第一条是主路径（4K 分类 + 上传时间倒序），后面几条兜底：
    /// 8 大系列各搜一页：`/torrents/search/4/<系列>?order=desc&sort=uploaded`。
    ///
    /// 为什么要按系列搜，而不是只翻 4K 首页：站上 4K 首页一天几十条，八家的片
    /// 常常不在前几条；用户点「更新片单」就是想知道「官网昨天/今天发的，站上搬来了没有」。
    /// 按系列名搜，每家都能把自己最新的几条顶到前面来。
    static func seriesPaths() -> [String] {
        let order = "?order=desc&sort=uploaded"
        var out: [String] = []
        for s in VixenGroupCatalog.seriesNames {
            let q = s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? s
            out.append("/torrents/search/4/\(q)\(order)")
        }
        return out
    }

    static func listPaths(page: Int) -> [String] {
        let order = "?order=desc&sort=uploaded"
        let cat4K = "4"
        let catAll = "0,1,2,3,4"
        let p = max(1, page)
        if p == 1 {
            return ["/torrents/browse/\(cat4K)\(order)",
                    "/torrents/browse/\(cat4K)",
                    "/torrents/browse/\(catAll)\(order)",
                    "/torrents/search/\(cat4K)/"]
        }
        return ["/torrents/browse/\(cat4K)/\(p)\(order)",
                "/torrents/browse/\(cat4K)/\(p)",
                "/torrents/browse/\(catAll)/\(p)\(order)"]
    }

    /// 从外面找回来的一条（收藏里只剩哈希那种）：并进片单，返回它的卡片。
    /// 收藏页补卡走这里——补回来的标题 / 封面 / 磁力跟正常抓来的一模一样。
    func adopt(_ hit: MagnetHit) async -> VideoItem? {
        _ = merge([hit])
        save()
        guard let r = records.first(where: { $0.infohash.lowercased() == hit.infohash.lowercased() })
        else { return nil }
        return Self.makeCard(r, filtered: false)
    }

    @discardableResult
    private func merge(_ hits: [MagnetHit]) -> Int {
        var byHash: [String: Record] = [:]
        for r in records { byHash[r.infohash] = r }
        var added = 0

        for h in hits {
            // 画质字段的填法：片名里明写 1080p 的一律按 1080P 记（站上标签再写 4K 也不认，
            // 用户点出来的那批「角标 1080P 却躺在 4K 区」就是这么来的）；
            // 片名写 2160p/4K 或者确实从 4K 分类抓来的才算 4K；其它就按站上给的记，空着就空着。
            let hay = h.title.uppercased()
            var q = h.quality
            if hay.contains("1080P") || hay.contains("1080I") { q = "1080P" }
            else if hay.contains("720P") { q = "720P" }
            else if h.is4K || hay.contains("2160") || hay.contains("4K") || hay.contains("UHD") { q = "4K" }
            // 空画质 = 从 4K 分类里抓来的，按 4K 算：站上那一栏本身就只有 2160p，
            // 标题里不一定写 2160p，不这么算整区会空一片。
            // 列表页没给厂牌时，从片名里认一个写进记录：
            // 不写的话，这条记录永远是「无厂牌」，既进不了 8 大厂筛选，也排不进厂牌分桶。
            var st = h.studio
            if st.isEmpty { st = MagnetParse.studio(h.title) }

            if var old = byHash[h.infohash] {
                // 只补空字段，别把已经能播的记录冲掉
                if old.cover.isEmpty, !h.cover.isEmpty { old.cover = h.cover }
                if old.studio.isEmpty, !st.isEmpty { old.studio = st }
                if old.quality.isEmpty, !q.isEmpty { old.quality = q }
                if old.date.isEmpty, !h.date.isEmpty { old.date = h.date }
                if old.size.isEmpty, !h.sizeText.isEmpty { old.size = h.sizeText }
                if old.title.count < h.title.count { old.title = h.title }
                if (old.cast ?? []).isEmpty, !h.cast.isEmpty { old.cast = h.cast }
                byHash[h.infohash] = old
            } else {
                byHash[h.infohash] = Record(infohash: h.infohash, title: h.title,
                                            magnet: h.magnet, cover: h.cover,
                                            quality: q, studio: st, date: h.date,
                                            size: h.sizeText, page: h.page, cast: h.cast,
                                            status: 0, fileID: "", fname: nil,
                                            wanted: false, submittedAt: 0, note: "")
                added += 1
            }
        }

        // 同一个 hash 之外的重复：同一部片的多个种子（不同发布组/画质/容器）在这里合成一条。
        // 老版本存下来的重复记录也会被这一步顺手清掉。
        let beforeCount = Self.collapse(records).kept.count
        let collapsed = Self.collapse(Array(byHash.values))
        lastAlias = collapsed.alias

        var list = collapsed.kept.sorted(by: Self.newer)
        if list.count > Self.maxRecords {
            // 可播的、已经提交过的先留着；只裁「抓了但一直没动」的老条目
            let keep = list.filter { $0.done || $0.submittedAt > 0 }
            let idle = list.filter { !($0.done || $0.submittedAt > 0) }
            let room = max(0, Self.maxRecords - keep.count)
            list = (keep + idle.prefix(room)).sorted(by: Self.newer)
        }
        records = list
        // 「新增」按成片算：同一部片的第二个种子不再算新片
        added = max(0, list.count - beforeCount)
        return added
    }

    // MARK: - 「本地已下载完成」还作不作数

    /// 这一轮去 115 问过、结论是「文件还在」的 pickcode 与时间（秒）。
    /// 片墙上几百条记录，不能每刷新一次就全问一遍 —— 刚核过的半小时内不再问。
    private static var aliveCheckedAt: [String: Double] = [:]
    /// 正在核的那一批，别叠着跑
    private var verifyingStale = false

    /// 把「记录说已经下完、115 里其实已经删了」的那几条挑出来退回「没下过」。
    ///
    /// 为什么会走到这一步：`status == 2` 是当时下完留下的旧账，落本机以后不再变。
    /// 用户后来在 115 里把片删了（腾空间），本机这条记录不会自己知道 ——
    /// 卡片就一直挂着「本地已下载完成」，点开才发现文件没了（用户的原话：
    /// 「这个片我都删除了怎么还提示本地下载已完成呢，正常不是应该提示点开离线下载吗」）。
    ///
    /// 判据两层，都不靠猜：
    /// 1. 主库（「欧美TVB」区那份片单）里已经找不到这条 → 可疑；
    /// 2. 拿着 pickcode 去问 115：亲口回「不存在 / 已删除」才算没了，退回 `status = 0`，
    ///    卡片改回「点开就下」（顺带记一句「115 里已删」）。
    ///    断网、掉登录、接口抽风一律不动 —— 宁可一时不刷新，也不能把还在的文件判死。
    func verifyStaleDone(limit: Int = 20) async {
        guard !verifyingStale, Cloud115.shared.isLoggedIn, Cloud115.wafRemaining <= 0 else { return }
        // 片单还没对上过（冷启动第一下就是这种）：一张都对不上不代表文件都删了，
        // 这时候去问只会把一整屏正正常常的卡问一遍，白跑还容易误判 —— 直接不核。
        guard !Self.localByHash.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        let suspects = records.filter { r in
            guard r.done else { return false }
            // 主库里就有：文件确实在，「已下载完成」没写错
            if Self.isLocalDone(r) { return false }
            if let t = Self.aliveCheckedAt[r.fileID], now - t < 1800 { return false }
            return true
        }
        guard !suspects.isEmpty else { return }

        verifyingStale = true
        defer { verifyingStale = false }

        var demoted = 0
        var budget = max(1, limit)
        for r in suspects {
            guard budget > 0 else { break }
            budget -= 1
            let pc = r.fileID
            let alive = await Cloud115.shared.filePresence(pickcode: pc)
            // 等网络这段时间，这条记录可能已经被别的地方改过（重新下过、或者换了个 pickcode）
            guard let i = records.firstIndex(where: { $0.infohash == r.infohash }),
                  records[i].fileID == pc, records[i].status == 2 else { continue }
            switch alive {
            case .some(true):
                Self.aliveCheckedAt[pc] = Date().timeIntervalSince1970
            case .some(false):
                Self.demote(&records[i], markDeleted: true)
                Self.aliveCheckedAt.removeValue(forKey: pc)
                demoted += 1
            case .none:
                // 问不出来：保持原样，下次进页面再问
                continue
            }
        }

        guard demoted > 0 else { return }
        save()
        NotificationCenter.default.post(name: .nvXxxClubChanged, object: nil)
    }

    /// 115 亲口说「这个文件没了」（播放时问出来的那一路）。
    ///
    /// 播放失败那边本来就会往主库的「已删」名单里记一条；片墙这份记录也得跟着退，
    /// 否则卡片永远停在「本地已下载完成」，点一次报一次错。
    func noteGoneInCloud(pickcode: String) {
        let pc = pickcode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pc.isEmpty else { return }
        var hit = false
        for i in records.indices where records[i].fileID == pc && records[i].status == 2 {
            Self.demote(&records[i], markDeleted: true)
            hit = true
        }
        guard hit else { return }
        Self.aliveCheckedAt.removeValue(forKey: pc)
        save()
        NotificationCenter.default.post(name: .nvXxxClubChanged, object: nil)
    }

    /// 一条记录退回「没下过」：清掉旧账，卡片改回「点开就下」。
    /// 磁力链、片名、封面这些一个都不动 —— 下次点开还是同一部片。
    private static func demote(_ r: inout Record, markDeleted: Bool) {
        r.status = 0
        r.fileID = ""
        r.fname = nil
        r.wanted = false
        r.submittedAt = 0
        r.note = ""
        if markDeleted { r.deletedInCloud = true }
    }

    // MARK: - 点播即离线

    enum Outcome {
        /// 现在就能播（115 那边已经有文件了）
        case ready(VideoItem)
        /// 已经丢进 115 了，还在下
        case queued(String)
        case failed(String)
    }

    /// 点一张卡走这里。
    ///
    /// 三种情况：已经能播 → 直接给可播条目；提交过 → 当场问一次 115 的进度；
    /// 没提交过 → 提交，并把「下完自动播」记在这一条上。
    func request(infohash: String) async -> Outcome {
        guard let i = records.firstIndex(where: { $0.infohash == infohash }) else {
            return .failed("这条不在片单里，先更新一次片单")
        }
        if records[i].done, let item = Self.card(records[i]) {
            // 本机记的「下完了」可能是旧账：用户后来在 115 里把片删了。
            // 点开之前问一句 115，亲口说文件没了就退回「没下过」，接着往下走重新提交
            // （以前这里是直接 .ready，于是点开一路黑屏报错，回来卡片还写着「已下载完成」）。
            if !Cloud115.shared.isLoggedIn { return .ready(item) }
            if await Cloud115.shared.filePresence(pickcode: records[i].fileID) != false {
                return .ready(item)
            }
            Self.demote(&records[i], markDeleted: true)
            save()
        }
        guard Cloud115.shared.isLoggedIn else {
            return .failed("115 还没登录，先到设置里把网盘登上再来")
        }
        if Cloud115.wafRemaining > 0 {
            return .failed("115 这会儿在限流，等 \(Int(Cloud115.wafRemaining.rounded())) 秒再点")
        }
        // 没存到磁力也别急着报错：infohash 是好的就现场拼一条最干净的（115 只认 xt 也能建任务）
        let magnet = records[i].magnet.isEmpty && !records[i].infohash.isEmpty
            ? "magnet:?xt=urn:btih:" + records[i].infohash.lowercased()
            : records[i].magnet
        guard !magnet.isEmpty else { return .failed("这条没带磁力链") }

        // 提交过（或正在下、或上次判过失败）：先当场问一次，完成了立刻就能播。
        // 「上次失败」也要问 —— 失败可能是判定误伤，也可能用户已经手动把磁力粘到 115 了，
        // 只要 115 里真有这条，就该接上，不该让他再提交一次撞「重复任务」。
        if (records[i].submittedAt > 0 || records[i].status == -1), let t = await task(for: infohash) {
            if t.failed {
                records[i].status = -1
                records[i].note = t.note.isEmpty ? "115 那边下失败了" : t.note
                save()
                return .failed(records[i].note)
            }
            let finished = (t.status == 2 || t.percent >= 100)
            if !finished {
                records[i].status = 1
                records[i].wanted = true
                records[i].note = "下载中 \(Int(t.percent.rounded()))%"
                save()
                return .queued(records[i].note)
            }
            let raw = (t.pickcode?.isEmpty == false ? t.pickcode! : t.fileID)
            if !raw.isEmpty,
               await resolve(idx: i, rawID: raw, name: t.name.isEmpty ? records[i].title : t.name) {
                records[i].wanted = false
                save()
                if let item = Self.card(records[i]) { return .ready(item) }
            }
            // 下完了但还没转存好：留个「继续看着」，下一轮轮询会接上
            records[i].status = 1
            records[i].wanted = true
            records[i].note = "下完了，正在转存"
            save()
            return .queued(records[i].note)
        }

        // 没提交过：丢进 115 云下载
        let r = await Cloud115Offline.shared.submit(magnet: magnet,
                                                    cid: StudioWeekly.saveCid)
        if r.ok {
            // 115 回 state:true 不等于真建了任务，落记录前核一遍
            let check = await Cloud115Offline.shared.confirmInList(infohash: records[i].infohash)
            switch check {
            case .found:
                break
            case .unknown:
                // 列表接口没通，不敢推翻，按成功走，后面轮询接着核
                break
            case .missing where r.duplicate:
                // 115 回「任务已存在」：这条它早就收过了。
                // 任务列表只留最近的一批，早下完、任务被清掉的那条文件其实还在网盘里，
                // 按片名去盘里把它找出来直接接上，别让用户回网页版再粘一遍（粘了也是同样一句）。
                if let pc = await Cloud115.shared.searchPickcode(name: records[i].title) {
                    records[i].submittedAt = Date().timeIntervalSince1970
                    if await resolve(idx: i, rawID: pc, name: records[i].title) {
                        records[i].wanted = false
                        save()
                        if let item = Self.card(records[i]) { return .ready(item) }
                    }
                    records[i].status = 1
                    records[i].wanted = true
                    save()
                    return .queued(records[i].note.isEmpty ? "网盘里已经有这部了，正在接上" : records[i].note)
                }
                records[i].status = -1
                records[i].submittedAt = 0
                records[i].wanted = false
                records[i].note = "115 说这条它早就收过了（重复任务），但任务列表和网盘里都没找到现成的文件——"
                    + "要么还在排队，要么任务早被清了。过几分钟再点这张卡核一次；"
                    + "实在没有就点「复制磁力」挑另一条种子。"
                save()
                return .failed(records[i].note)
            case .missing:
                records[i].status = -1
                records[i].submittedAt = 0
                records[i].wanted = false
                records[i].note = "115 说收下了，可任务列表里查不到——这个磁力多半被屏蔽或解析不出。"
                    + "点「复制磁力」去 115 网页版手动粘一次，提交成功后回来再点这张卡就能接上"
                save()
                return .failed(records[i].note)
            }
            records[i].status = 1
            records[i].wanted = true
            records[i].submittedAt = Date().timeIntervalSince1970
            records[i].note = "刚提交到 115，排队中"
            save()
            return .queued(records[i].note)
        }

        records[i].status = -1
        let why = r.note.isEmpty ? "115 没收下这个磁力（没给原因）" : r.note
        records[i].note = why
        save()
        // 卡片上只留一句短的；弹窗里补一句能照着做的
        let hint: String
        if why.contains("链接形态") || why.contains("错误的链接") {
            hint = "\n\n115 认不出这条链接的形态（不是风控、也不是没种）。点「复制磁力」到 115 网页版粘一次：网页版能建任务，就是接口这边不认；网页版也报同样的话，说明这条 magnet 本身有问题，换一条同片的种子再试。"
        } else if why.contains("屏蔽") || why.contains("解析不出") || why.contains("没种") {
            hint = "\n\n这个多半是 115 侧的离线风控（成人向资源尤其严）。点「复制磁力」到 115 网页版手动粘一次，那边带完整验证，成功率比这里高；网页版也不行就是 115 拦了，换别的方式下。"
        } else if why.contains("验证") || why.contains("登录") {
            hint = "\n\n先把网盘登录态处理一下，回来再点这张卡。"
        } else {
            hint = "\n\n点「复制诊断」把回执发我，里面带 115 的原话。"
        }
        return .failed(why + hint)
    }

    private func task(for hash: String) async -> Cloud115OfflineTask? {
        let tasks = await Cloud115Offline.shared.tasks()
        return tasks.first { $0.infohash.lowercased() == hash.lowercased() }
    }

    /// 把 115 给的 id 解析成真能播的 pickcode，并把网盘里的真文件名带回来。
    @discardableResult
    private func resolve(idx: Int, rawID: String, name: String) async -> Bool {
        let id = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, records.indices.contains(idx) else { return false }

        var pc = id
        if !Cloud115.looksLikePickcode(id) {
            guard let real = await Cloud115.shared.pickcode(from: id, name: name) else {
                records[idx].status = 1
                records[idx].note = "115 还没转存好，下一轮再试"
                return false
            }
            pc = real
        }
        guard await Cloud115.shared.videoReady(pickcode: pc) else {
            records[idx].status = 1
            records[idx].note = "文件还在转移，下一轮再试"
            return false
        }

        records[idx].fileID = pc
        records[idx].status = 2
        records[idx].note = ""
        records[idx].deletedInCloud = nil      // 重新下好了：上次「115 里已删」那句作废
        if let n = await Cloud115.shared.fileName(pickcode: pc), !n.isEmpty {
            records[idx].fname = n
        } else if (records[idx].fname ?? "").isEmpty {
            records[idx].fname = name
        }
        // 下完拿 115 报的真实宽高核一遍：站上标着 4K、种子本身是 480p 的，
        // 以前会一路挂着「4K」标签，点开才发现糊成一团。
        if let m = await Cloud115.shared.videoMeta(pickcode: pc), m.height > 0 {
            let real = m.res.isEmpty ? "标清" : m.res
            if real == "4K" {
                records[idx].quality = "4K"
            } else {
                records[idx].quality = real
                records[idx].note = "115 报的是 \(m.width)×\(m.height)（\(real)），不是 4K —— 站上这条种子本身就是低画质"
            }
        }
        return true
    }

    // MARK: - 收割

    /// 问一遍 115：在下的到哪了、下完的能不能播了。
    /// 视图那边有没下完的条目时会定时调；App 回前台也会调一次。
    func harvest() async {
        guard Cloud115OfflineSelf.canRun else { return }
        let waiting = records.contains { ($0.status == 0 && $0.submittedAt > 0) || $0.status == 1 }
        guard waiting else { return }

        let tasks = await Cloud115Offline.shared.tasks()
        guard !tasks.isEmpty else { return }
        var byHash: [String: Cloud115OfflineTask] = [:]
        for t in tasks { byHash[t.infohash.lowercased()] = t }

        var changed = false
        var justReady: VideoItem? = nil
        // 每条都要问 115 两三次，一口气修几十条会被风控
        var budget = 4

        for i in records.indices {
            let r = records[i]
            guard let t = byHash[r.infohash.lowercased()] else { continue }

            if t.failed {
                if records[i].status != -1 {
                    records[i].status = -1
                    records[i].note = t.note.isEmpty ? "115 那边下失败了" : t.note
                    changed = true
                }
                continue
            }

            let finished = (t.status == 2 || t.percent >= 100)
            if !finished {
                let note = "下载中 \(Int(t.percent.rounded()))%"
                if records[i].status != 1 || records[i].note != note {
                    records[i].status = 1
                    records[i].note = note
                    changed = true
                }
                continue
            }

            if records[i].status == 2, Cloud115.looksLikePickcode(records[i].fileID) { continue }
            let raw = (t.pickcode?.isEmpty == false ? t.pickcode! : t.fileID)
            guard !raw.isEmpty, budget > 0 else { continue }
            budget -= 1

            let name = t.name.isEmpty ? r.title : t.name
            if await resolve(idx: i, rawID: raw, name: name) {
                changed = true
                if records[i].wanted, let item = Self.card(records[i]) {
                    records[i].wanted = false
                    justReady = item
                }
            } else {
                changed = true
            }
        }

        if changed {
            save()
            NotificationCenter.default.post(name: .nvXxxClubChanged, object: nil)
        }
        if let item = justReady {
            readyItem = item
            NotificationCenter.default.post(name: .nvXxxClubReady, object: item)
        }
    }

    /// 可播条目的卡片（走 115 播放链，id = pickcode）
    private static func card(_ r: Record) -> VideoItem? {
        guard r.done, !r.fileID.isEmpty else { return nil }
        // 这里以前写的是裸的 `studioName`，被当成「函数本身」而不是「函数结果」，
        // 云端直接报 `(Record) -> String has no member isEmpty`。先取出来再比。
        let studio = studioName(r)
        var tags = ["XXXClub"]
        if !studio.isEmpty { tags.append(studio) }
        if !r.quality.isEmpty { tags.append(r.quality) }
        if r.quality == "4K" { tags.append("4K") }
        let json: [String: Any] = [
            "id": r.fileID,
            "title": r.title,
            "fname": r.fname ?? "",
            "code": "",
            "cover": r.cover,
            "date": r.date,
            "tags": tags,
            "res": r.quality,
            "play": "",
            "page": r.page,
            "source": "115",
            "label": studio.isEmpty ? "XXXClub" : studio,
            "dur": 0
        ]
        return VideoItem(json: json)
    }

    // MARK: - 清理

    /// 只清本地片墙，网盘里的文件一个不动
    func clearAll() {
        records.removeAll()
        Self.page = 1
        Self.lastFeed = 0
        save()
    }

    func dropFailed() {
        records.removeAll { $0.status == -1 }
        save()
    }
}

extension Notification.Name {
    /// 片墙变了（进度 / 新片 / 可播）
    static let nvXxxClubChanged = Notification.Name("nv.xc.changed")
    /// 有一条下完、可以自动开播了
    static let nvXxxClubReady = Notification.Name("nv.xc.ready")
}

/// 一条「本地已下载完成」：片墙上这部，在「欧美TVB」区里已经能直接播了。
///
/// `item` 就是主库那条（source = 115、id 是 pickcode），点了直接接现有 115 播放链，
/// 不用再走一遍离线，也不会重复提交一遍磁力。
struct XxxClubLocalDone: Identifiable {
    let infohash: String
    let title: String
    let studio: String
    let date: String
    let cover: String
    let item: VideoItem
    var id: String { infohash }
}

/// 片墙上没对上「本地已下载」的那一部：库里最像的一条 + 差在哪。
///
/// 只用于诊断（片墙顶上那张卡），不参与判定 —— 认不出来就如实写出来，
/// 别让用户对着「明明下好了怎么还在墙上」自己猜。
struct XxxClubMatchMiss: Identifiable {
    let infohash: String
    let title: String
    let studio: String
    let date: String
    /// 115 库里最像的那条标题（空 = 一条都没扫到）
    let bestTitle: String
    let bestStudio: String
    /// 名字相似度 0…1
    let score: Double
    /// 一句人话：为什么没认成同一部
    let reason: String
    var id: String { infohash }
}

/// 片墙厂牌筛选条上的一格：这家有几部。
struct XxxClubStudioCount: Identifiable {
    let studio: String
    let count: Int
    var id: String { studio }
}


/// 片墙记录的落盘串行器：只保留最新一份快照，后台编码 + 写 UserDefaults。
///
/// 放在 XxxClub 外面是故意的：它不是 UI 状态，也不该跟主 actor 有任何关系；
/// 所有共享字段都由这把锁保护。
final class XxxClubPersister: @unchecked Sendable {
    private let key: String
    private let lock = NSLock()
    private var pending: [XxxClub.Record]?
    private var busy = false
    private let queue = DispatchQueue(label: "nv.xxxclub.persist", qos: .utility)

    init(key: String) { self.key = key }

    func push(_ list: [XxxClub.Record]) {
        lock.lock()
        pending = list
        let start = !busy
        if start { busy = true }
        lock.unlock()
        if start { drain() }
    }

    private func drain() {
        queue.async { [weak self] in
            guard let self else { return }
            while true {
                self.lock.lock()
                guard let list = self.pending else {
                    self.busy = false
                    self.lock.unlock()
                    return
                }
                self.pending = nil
                self.lock.unlock()
                if let d = try? JSONEncoder().encode(list) {
                    UserDefaults.standard.set(d, forKey: self.key)
                }
            }
        }
    }
}
