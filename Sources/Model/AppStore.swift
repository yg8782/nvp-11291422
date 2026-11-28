import Foundation
import SwiftUI
import Combine

/// 主屏视图：跟网页夜匣顶栏那几个入口一一对应
enum HomeSection: String, CaseIterable, Identifiable {
    case home, favorite, history, rank
    /// 本地库：不只是一格片单，是一整页面板（占用 / 按番号对缺口 / 只留本地开关）
    case local

    var id: String { rawValue }

    var title: String {
        switch self {
        case .home:     return "片库"
        case .favorite: return "收藏"
        case .history:  return "历史"
        case .rank:     return "排行"
        case .local:    return "本地库"
        }
    }

    var icon: String {
        switch self {
        case .home:     return "square.grid.2x2"
        case .favorite: return "heart"
        case .history:  return "clock.arrow.circlepath"
        case .rank:     return "chart.bar"
        case .local:    return "internaldrive"
        }
    }
}

/// 全局状态：片单、分类、搜索、收藏、观看记录。
@MainActor
final class AppStore: ObservableObject {
    @Published var items: [VideoItem] = [] {
        didSet {
            invalidateFilter()
            pickCoverBuilt = false
            codeCoverBuilt = false
            catCountCache.removeAll(keepingCapacity: true)
        }
    }
    @Published var loading = false
    @Published var errorText: String?
    @Published var lastUpdated: String = ""

    @Published var category: VaultCategory = .magnet {
        didSet {
            // 换专区就把画质 / 厂牌这两个筛选清掉。
            // 以前它们会跟着带过去：在别的区点了「1080P」，再点进「115·4K无码」，
            // 里面全是 4K，被 1080P 一筛就是 0 部，看着像「这一区没有片」。
            if oldValue != category {
                if quality != .all { quality = .all }
                if !studio.isEmpty { studio = "" }
                if !actress.isEmpty { actress = "" }
            }
            invalidateFilter()
            // 切进 MissAV 区、搜索框里又有词：让站上现搜一遍（别的区不搜）
            kickMissavSearch(appliedQuery)
        }
    }
    /// 输入框里正在打的字。
    ///
    /// 故意不是 @Published：它被 TextField 直接绑在全局状态上，
    /// 每按一个键都会发一次「对象变了」的通知 —— 整屏（连同几千条网格）跟着重算一遍，
    /// 这才是打字卡的真正原因。现在打字只动输入框自己那一小块，
    /// 停手之后由 appliedQuery 通知全屏刷一次。
    private(set) var query: String = ""
    /// 真正拿去筛的那份关键词（停手之后才更新）
    @Published private(set) var appliedQuery: String = ""
    private var queryDebounce: Task<Void, Never>?

    /// 输入框往这边送字
    func setQuery(_ s: String) {
        guard query != s else { return }
        query = s
        scheduleQueryApply()
    }

    /// 主屏当前视图：片库 / 收藏 / 历史 / 排行
    @Published var section: HomeSection = .home {
        didSet {
            // 收藏 / 历史这两页不认主屏的搜索词。
            // 以前搜完切过来，心形明明亮着，这一页却空的——搜的词还在筛，
            // 谁也想不到是搜索框还在起作用，只当收藏丢了。切过来就把它清掉。
            if oldValue != section, section == .favorite || section == .history {
                if !query.isEmpty { setQuery("") }
                if !appliedQuery.isEmpty {
                    appliedQuery = ""
                    missavSearchTask?.cancel()
                    missavSearching = false
                    missavHitQuery = ""
                }
            }
            invalidateFilter()
        }
    }
    /// 筛选条
    @Published var quality: QualityFilter = .all { didSet { invalidateFilter() } }
    @Published var studio: String = "" { didSet { invalidateFilter() } }
    /// 女优筛选（日本区三个专区的自动识别结果）
    @Published var actress: String = "" { didSet { invalidateFilter() } }

    @Published var favorites: Set<String> = [] { didSet { invalidateFilter() } }
    @Published var history: [String: WatchRecord] = [:] { didSet { invalidateFilter() } }

    /// 收藏卡片的快照：id → 那张卡的字段。
    ///
    /// 收藏页以前只拿 favorites 里的 id 去 `items` 里捞，可 XXXClub 片墙、各专区里
    /// 那批卡本来就不在 `items`（它们不是站上的片单），于是心形点了有反应、
    /// 收藏页永远显示「还没有收藏」——v301~v304 一直是这个毛病。
    /// 现在收藏那一刻把整张卡存下来，主库认不到就用它兜底。
    private var favCards: [String: VideoItem] = [:]

    /// 收藏到底存成什么样了，直接摆到收藏页上。
    /// 以前这事完全是黑箱：心形亮了、收藏页空着，只能靠猜。现在数字摆在明面上。
    /// 收藏里有几条只有 id、没有卡片（老版本留下的、或者写盘时丢了的）。
    /// 这几条在收藏页也要摆出来，不能因为「查不到卡」就整条消失。
    var favMissingCount: Int { favorites.filter { favCards[$0] == nil }.count }

    /// 收藏里有没有东西（收藏页那条体检栏要不要摆出来）。
    var hasFavStore: Bool { !favorites.isEmpty || !favCards.isEmpty }

    var favHealth: String {
        var s = "收藏 \(favorites.count) 条 · 卡片快照 \(favCards.count) 张"
        if favMissingCount > 0 {
            s += " · 待补 \(favMissingCount) 条"
        }
        // 顺带把盘上那份文件的情况说出来：文件在不在、多大。
        // 出问题的时候这三个数一比，就知道是没存上、存了没读出来、还是存了读出来了但没铺到页面上。
        if let attr = try? FileManager.default.attributesOfItem(atPath: favFileURL.path),
           let bytes = attr[.size] as? Int {
            s += " · 文件 \(max(1, bytes / 1024))K"
        } else {
            s += " · 文件还没生成"
        }
        return s
    }
    /// 上一次收藏写盘/读盘出的错。非空时收藏页会照实显示。
    @Published var favStoreNote: String = ""

    private let favKey = "nv.favorites"
    private let favCardKey = "nv.favCards"
    private let histKey = "nv.history"
    private var didLoadOnce = false

    /// 用户「移除」过的片：按番号 / infohash / 片名认，不认 id。
    ///
    /// 以前只有 115 那条线记 id，所以同一部片从 MissAV / 周更 / XXXClub 再进来一次，
    /// 新片榜、最新上架上又是它——删了跟没删一样。现在统一记一份，
    /// 合并片单的最后一步过一遍，哪条线来的都挡住。
    private let hiddenKey = "nv.hidden.v1"
    private var hiddenKeys: Set<String> = []
    /// 这一轮被名单挡掉的片子数（界面上显示「已隐藏 N 部」用）
    @Published private(set) var hiddenCardCount = 0

    /// 现在到底有没有「移除过的片」。
    ///
    /// 片墙一屏几千张卡，每张都要问一句「这条被藏了吗」。一条都没藏过的人
    /// （大多数）本来就不该付这份钱 —— 有了这个开关，整片墙那次过滤直接跳过。
    var hasHiddenAny: Bool { !hiddenKeys.isEmpty || !CloudLibrary.shared.removed.isEmpty }

    // MARK: - 每条的重活只算一次（切区不再重跑正则）
    //
    // 切一个区 = 整表过一遍：判「这算不算欧美片」（正则）、抠厂牌 / 日期（正则）、
    // 算「藏没藏」（片名切词）。几千条 × 每次切区，A10X 上就是那「卡一阵」。
    // 这里按 id 记住结果，条目内容真变了（stamp 不一样）才重算。

    /// 判定结果的「内容指纹」：影响结果的那几个字段变了，缓存就作废。
    private struct ItemStamp: Equatable {
        let title: String
        let file: String
        let code: String
        let studio: String
        let hint: String
        init(_ it: VideoItem) {
            title = it.title
            file = it.fileName
            code = it.code
            studio = it.studio
            hint = it.vgHint + "|" + it.seriesHint
        }
    }

    private var wLikeMemo: [String: (stamp: ItemStamp, value: Bool)] = [:]
    private var wInfoMemo: [String: (stamp: ItemStamp, value: WesternScene.Info)] = [:]
    private var dayKeyMemo: [String: (stamp: ItemStamp, value: Int)] = [:]
    private var hideMemo: [String: (stamp: ItemStamp, hit: Bool)] = [:]

    /// 这算不算欧美片（正则，贵）
    private func westernLikeCached(_ it: VideoItem) -> Bool {
        let s = ItemStamp(it)
        if let m = wLikeMemo[it.id], m.stamp == s { return m.value }
        let v = Self.westernLike(it)
        if wLikeMemo.count > 40000 { wLikeMemo.removeAll(keepingCapacity: true) }
        wLikeMemo[it.id] = (s, v)
        return v
    }

    /// 片名里抠出来的厂牌 / 日期 / 词表（正则，贵）
    private func westernInfoCached(_ it: VideoItem) -> WesternScene.Info {
        let s = ItemStamp(it)
        if let m = wInfoMemo[it.id], m.stamp == s { return m.value }
        let v = WesternScene.info(it.displayTitle)
        if wInfoMemo.count > 40000 { wInfoMemo.removeAll(keepingCapacity: true) }
        wInfoMemo[it.id] = (s, v)
        return v
    }

    /// 发行日期拍成 yyyymmdd（月份-日期那种还要问 Calendar，贵）
    private func dayKey(_ it: VideoItem) -> Int {
        let s = ItemStamp(it)
        if let m = dayKeyMemo[it.id], m.stamp == s { return m.value }
        let v = Self.dateKey(Self.releaseDate(it))
        if dayKeyMemo.count > 40000 { dayKeyMemo.removeAll(keepingCapacity: true) }
        dayKeyMemo[it.id] = (s, v)
        return v
    }

    /// 收藏的真正载体：一个 JSON 文件（Documents/nv-favorites.json）。
    ///
    /// 以前存在 UserDefaults 里，两处都很脆：
    ///   · 快照是 `[String: [String: Any]]` 嵌套字典，靠 JSONSerialization 来回转，
    ///     一旦某条字段被桥接成意外的类型，整批快照就静默变成空字典（try? 吞掉），
    ///     收藏页于是永远「还没有收藏」；
    ///   · UserDefaults 本身写失败也不报错。
    /// 现在换成写文件：真正的原子写 + 读失败会把原因摆到界面上，不再静默丢。
    private var favFileURL: URL {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return dir.appendingPathComponent("nv-favorites.json")
    }

    /// 筛选结果的缓存。以前主屏每重绘一次就把一千多条全量 filter + sort 三四遍
    /// （标题栏数字、筛选条数字、网格本身各问一遍），滚动时这个开销是卡顿的主要来源之一。
    /// 现在只在真正影响筛选的东西变了之后重算一次。
    private var filterCache: [VideoItem] = []
    private var filterDirty = true
    /// 本地封面文件的「在不在」也缓存一下：以前每张卡每帧都去碰一次文件系统
    private var localCoverExists: [String: Bool] = [:]
    /// 按「专区 + 筛选条件」分开缓存。
    ///
    /// 用户点分类条那几个按钮时，以前每次都把三千多条重新 filter 一遍再 sort，
    /// A10X 上这一下就是肉眼可见的一顿；切回上一个区也一样重算。
    /// 现在每个组合算一次就存着，来回切是直接拿现成的（最多留 10 组，超出整批丢掉）。
    private var filterCacheDict: [String: [VideoItem]] = [:]

    private func filterSignature() -> String {
        "\(section.rawValue)|\(category.rawValue)|\(quality.rawValue)|\(studio)|\(actress)|\(appliedQuery)|\(favorites.count)|\(hiddenKeys.count)|\(items.count)|\(missavHits.count)"
    }

    /// 列表签名（主屏靠它判断要不要重新排队补封面）
    private(set) var listSignature: String = ""

    /// 每条片子「可搜索的那一大串字」的缓存。
    /// 拼这串字要连着做六七次拼接 + 小写化，八千条就是几百万次字符操作；
    /// 打完一次就存着，下次按键只做 contains，快一到两个数量级。
    private struct SearchHay { let hay: String; let flat: String }
    private var searchHayCache: [String: SearchHay] = [:]

    /// 站上抓回来的原始片单（本地片每次重建时保留它）
    private var remoteItems: [VideoItem] = []
    /// 本地视频（Files 导入 / 拷进 App 的）
    @Published var localItems: [VideoItem] = [] { didSet { invalidateFilter() } }
    private var localSub: AnyCancellable?
    /// 欧美 8 大厂周更入库变动
    private var weeklySub: AnyCancellable?
    /// XXXClub 片墙变动（那几格的封面是上那儿借的，缓存要跟着作废）
    private var xcSub: AnyCancellable?
    /// Vixen Group 官方总账加载完 / 更新完（片区只认它，得重算一遍）
    private var vgSub: AnyCancellable?
    /// 每条的 facts 预热完了（冷启动降级去重要换成完整版）
    private var warmSub: AnyCancellable?
    /// 主库最近一次重算完的片单快照。
    ///
    /// 主库这个对象是 NightVaultApp 里 `@StateObject` 建出来的那一份，**没有单例**；
    /// XXXClub 判定「这部片是不是已经在本地（「欧美TVB」区）下好了」时又必须读主库，
    /// 所以每趟 `rebuild()` 完在这儿留一份最近的给它读。
    /// （v306 里那儿直接写了 `AppStore.shared.items`，编不过，v307 改成正路。）
    private(set) static var librarySnapshot: [VideoItem] = []

    init() {
        // 4.335/384：**init 里一行读盘都不许有。**
        //
        // 这个对象是 `@StateObject` 在首帧之前建出来的，凡是在这里干的活，
        // 全部算进 iOS 给「首个场景更新」的那 10 秒预算 —— 超了就是「打开就闪退」。
        // 以前这里要读收藏文件、解析包里 280KB 的免登录索引、起本地库扫描，
        // 再挂五条 Combine 订阅；模拟器上这一段是 2.4 秒，真机 A10X 上要翻倍。
        // 现在 init 只建对象，真正的初始化等第一帧出来再做（`bootstrap`）。
        BootGate.shared.afterFirstFrame { [weak self] in
            Task { @MainActor in
                // 先让壳换成真界面，再读盘/挂订阅（4.336/386）
                try? await Task.sleep(nanoseconds: 150_000_000)
                self?.bootstrap()
            }
        }
    }

    private var didBootstrap = false

    /// 首帧之后才做的初始化：读盘、解析内置索引、挂订阅。
    func bootstrap() {
        guard !didBootstrap else { return }
        didBootstrap = true
        NVTrace.mark("boot-store-bootstrap-start")
        loadPrefs()
        missavNewIDs = Set(UserDefaults.standard.stringArray(forKey: Self.missavNewIDKey) ?? [])
        // 免登录索引：Lada / LTX 番号一命中就直接给直链，点开就能播
        FreeSource.shared.loadBundled()
        localItems = LocalLibrary.shared.items
        localSub = LocalLibrary.shared.$items
            .receive(on: DispatchQueue.main)
            .sink { [weak self] list in
                guard let self else { return }
                self.localItems = list
                // 合并：扫描过程中会连着发好几次，全量重建一次够用
                self.scheduleRebuild()
            }
        // 欧美 8 大厂周更离线完的片：入库那一刻就刷进主屏，不用等冷启动
        weeklySub = NotificationCenter.default.publisher(for: .nvWeeklyChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.scheduleRebuild() }
        // XXXClub 片墙变了：欧美TVB / Melissa / Jessi 那几格的封面是上那儿借的，
        // 缓存的地址得作废重算，不然新片一直借不到图、老片也换不了图。
        xcSub = NotificationCenter.default.publisher(for: .nvXxxClubChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.coverURLCache.removeAll(keepingCapacity: true)
                self.coverURLNil.removeAll(keepingCapacity: true)
                // 片墙上下完一条：它就成了能直接播的 115 直链，得并进主库
                // （「欧美TVB」区），并进来的同时片墙那侧会把对应卡撤掉。
                self.scheduleRebuild(0.2)
                self.objectWillChange.send()
            }

        // 官网总账加载完：八个系列的归属、封面、发片日期全按它重算。
        // 不重算的话，冷启动那一眼还是按片名开头猜的旧结果。
        vgSub = NotificationCenter.default.publisher(for: VixenGroupCatalog.readyNote)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.coverURLCache.removeAll(keepingCapacity: true)
                self.coverURLNil.removeAll(keepingCapacity: true)
                self.scheduleRebuild(0.2)
                self.objectWillChange.send()
            }

        // 每条的 facts（身份 / 4K / 中字）预热完了：
        // 冷启动时为了不堵主线程，去重先用了便宜钥匙（只看番号），
        // 欧美无番号的同片可能暂时多几张。现在 identity 全在缓存里，
        // 重算一次完整去重只有几十毫秒，把那一屏换成干净的。
        warmSub = NotificationCenter.default.publisher(for: .nvWarmDone)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.filterDirty = true
                self.filterCacheDict.removeAll(keepingCapacity: true)
                self.objectWillChange.send()
            }

        // 这一轮已经错过了数据源开口的前几拍：先把手上有的合并一次
        scheduleRebuild(0.05)
        NVTrace.mark("boot-store-bootstrap-done", "\(localItems.count) 部本地")
    }

    /// 站上带官方海报的条目，按片名前两个词建索引：
    /// 用来给「自己 115 库里同一部片、但换了 pickcode 的那份」借海报
    private struct PosterHit {
        let id: String
        let tokens: [String]
        let cover: String
        let source: String
        /// 这条海报来源片自己的标签。「卡卡欧美中文字幕」靠目录标签归区，
        /// 判断要不要被吸收时必须同时看两边，缺这个字段编译直接过不去。
        let tags: [String]
    }

    private nonisolated static func posterIndex(_ list: [VideoItem]) -> [String: [PosterHit]] {
        var idx: [String: [PosterHit]] = [:]
        for it in list {
            guard it.coverPath.hasPrefix("/") else { continue }
            let t = CoverStore.titleTokens(it.title)
            guard t.count >= 2 else { continue }
            let k = t.prefix(2).joined(separator: " ")
            idx[k, default: []].append(PosterHit(id: it.id, tokens: t,
                                                 cover: it.coverPath, source: it.source,
                                                 tags: it.tags))
        }
        return idx
    }

    private nonisolated static func posterMatch(_ it: VideoItem,
                                    index: [String: [PosterHit]]) -> (PosterHit, Double)? {
        let t = CoverStore.titleTokens(it.title)
        guard t.count >= 2 else { return nil }
        let k = t.prefix(2).joined(separator: " ")
        var best: (PosterHit, Double)?
        for h in index[k] ?? [] {
            let sim = CoverStore.titleSimilarity(t, h.tokens)
            guard sim >= 0.7 else { continue }
            if best == nil || sim > best!.1 { best = (h, sim) }
        }
        return best
    }

    /// 「片单变了」的合并入口：0.45 秒内的多次信号只重建一次。
    ///
    /// 启动那几十秒里，本地库补缩略图、周更入库、片墙回调会连着发信号；
    /// 每来一个就整份重建一遍（几千条的合并 + 去重 + 借海报），主线程就被按住了——
    /// 留痕里「卡在 launch 1～3 秒、松开又卡」正是这个节奏。
    private func scheduleRebuild(_ delay: Double = 0.45) {
        rebuildDebounce?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.rebuild() }
        rebuildDebounce = w
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: w)
    }

    private var rebuildDebounce: DispatchWorkItem?

    /// 首帧放行只挂钩一次：启动那几秒 rebuild 会被连着叫好几次，
    /// 每次都挂一个回调，首帧一到就同时排进一堆重建，等于又自己给自己叠了一张账单。
    private var bootReleaseHooked = false

    private func hookBootReleaseOnce() {
        guard !bootReleaseHooked else { return }
        bootReleaseHooked = true
        BootGate.shared.afterFirstFrame { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                // 首帧之后还要再等一小拍：让第一屏的卡片先铺出去
                self.scheduleRebuild(0.12)
            }
        }
    }

    /// 上一次重建用的是什么输入。输入没变就直接跳过，别白算一遍。
    private var lastBuildSig = ""

    // MARK: - 启动静默期
    //
    // 4.327（376）：老 iPad 上「打开就点不动」。
    //
    // 片单落地那一刻，主线程原来要一口气干完一串整库批活：给几百张欧美卡
    // 逐张去片墙借封面、把合集卡一张张对官网总账、再连开六道封面队列。
    // 分开看每一步都不算久，摞在启动那几秒里就是「界面出来了、点哪都没反应」。
    //
    // 现在这几样统一挪到「启动静默期」之后：头几秒只让界面活着、能点能滑，
    // 批量活等静默期结束（或用户已经在用）再分片跑。
    static let launchStamp = Date()
    /// 静默期长度。够首屏出来 + 用户划两下，又不至于让人觉得「怎么一直不补图」。
    /// 4.329/378：8 秒 → 16 秒。377 把借封面预热提前到 1.2 秒开始，
    /// 结果首屏刚画出来就被一千多部片的模糊匹配占住了，等于没让。现在先把画面和人交出来，
    /// 批活等这一轮彻底稳下来再说（而且过闸，见 HeavyGuard）。
    static let launchQuietSeconds: TimeInterval = 16
    static var launchAge: TimeInterval { Date().timeIntervalSince(launchStamp) }
    static var inLaunchQuiet: Bool { launchAge < launchQuietSeconds }

    /// 上一次交给预热的那份片单的指纹（片单没变就不重跑）。
    private var lastWarmSig = ""

    /// 静默期里攒下来的最新一份片单（只留最新一份，前面的作废）。
    private var pendingHeavy: (list: [VideoItem], sameContent: Bool)?
    private var heavyScheduled = false

    /// 静默期结束（或用户已经在滑）之后，把攒着的那串批活跑一遍。
    private func runPendingHeavyIfAny() {
        guard let p = pendingHeavy else {
            heavyScheduled = false
            return
        }
        pendingHeavy = nil
        heavyScheduled = false
        runHeavy(p.list, sameContent: p.sameContent)
    }

    /// 排队到静默期结束再跑。多次调用只留最后一份快照。
    private func queueHeavyAfterLaunch(_ list: [VideoItem], sameContent: Bool) {
        pendingHeavy = (list, sameContent)
        guard !heavyScheduled else { return }
        heavyScheduled = true
        let wait = max(0.2, Self.launchQuietSeconds - Self.launchAge)
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard HeavyGuard.heavyAllowed else { self?.heavyScheduled = false; return }
            self?.runPendingHeavyIfAny()
        }
    }

    /// 重建世代号：后台算完回主线程时，只有最新那一次准许落地——
    /// 不然连着排几次重建，先发出去的慢的算完回来，会把新的盖成旧的。
    private var rebuildGen = 0

    /// 重建输入快照：主线程一次性取好，后台只吃这份拷贝，不碰任何单例状态。
    private struct RebuildInput {
        var remote: [VideoItem]
        var local: [VideoItem]
        var weekly: [VideoItem]
        var cloud: [VideoItem]
        var xxx: [VideoItem]
        var removed: Set<String>
        var hidden: Set<String>
    }

    /// 后台算完的结果。主线程只负责落地，不再参与计算。
    private struct RebuildOutcome {
        var items: [VideoItem]
        var hiddenCount: Int
    }

    /// 远程片单 / 115 自动片库 / 本地视频 合并成一份
    ///
    /// ⚠️ 拆成两段（2026-11-24 实测）：
    /// 留痕里 `rebuild-slow 11030 条 3633ms` 之后紧跟一串「卡在 launch 1～6 秒」，
    /// 根因就是整段合并压在主线程上——合并 / 去重 / 逐条比片名借海报，8 千到 1 万多条
    /// 要 1～4 秒，启动那几十秒里连着触发好几次，界面就一段段被按住。
    /// 现在主线程只读快照比签名，计算全在后台，算完回主线程赋值（`applyMerged`）。
    private func rebuild() {
        // 4.335/384：**首帧之前不合并片单。**
        //
        // 这一段看着只是读快照，但那几个快照分别来自云库 / 周更 / 片墙 / 本地库四个单例；
        // 片墙那个 init 要在几千条记录上建卡、还要算「哪些已经下好」——
        // 真机上光这一串就能把首个场景更新顶过 10 秒，系统当场收进程 =「打开就闪退」。
        // 现在先让界面出来，片单等首帧之后再算（差半秒，用户根本看不出来）。
        if !BootGate.shared.isReleased {
            hookBootReleaseOnce()
            return
        }
        if BootGate.shared.safeMode { return }

        // 主线程这一段：读快照 + 比签名，都是数组读取，不烧 CPU。
        let input = RebuildInput(remote: remoteItems,
                                 local: localItems,
                                 weekly: StudioWeekly.shared.items,
                                 cloud: CloudLibrary.shared.videoItems,
                                 xxx: XxxClub.shared.playableItems,
                                 removed: CloudLibrary.shared.removed,
                                 hidden: hiddenKeys)
        // 输入没变就别重建：光比几个数和首尾 id，比整份合并便宜得多。
        // （展示相关的筛选在 filtered() 里另算，不受这里影响。）
        let sig = [
            "\(input.remote.count)", "\(input.cloud.count)",
            "\(input.local.count)", "\(input.weekly.count)",
            "\(input.xxx.count)", "\(input.hidden.count)",
            input.local.first?.id ?? "", input.local.last?.id ?? "",
            input.remote.first?.id ?? "", input.remote.last?.id ?? ""
        ].joined(separator: "|")
        if sig == lastBuildSig, !items.isEmpty { return }
        lastBuildSig = sig

        rebuildGen &+= 1
        let gen = rebuildGen
        // 4.329/378：.userInitiated → .utility。这台机器两个核，合并这一趟是几千条
        // 字符串比对的纯 CPU 活，用 .userInitiated 会跟主线程抢同一颗核，
        // 表现就是「界面在，但按下去半天才动」。降一档，慢一点没关系，手指优先。
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let t0 = CFAbsoluteTimeGetCurrent()
            let out = Self.mergeAll(input)
            let ms = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
            DispatchQueue.main.async {
                // 算完之前片单又变了一次：这次结果已经过期，丢掉，让新的那一次落地。
                guard let self, gen == self.rebuildGen else { return }
                self.applyMerged(out, ms: ms)
            }
        }
    }

    /// 后台干的活：把几条线合成一份片单。
    /// 纯函数——只吃快照、不碰单例、不回写状态，所以可以放心在后台线程跑。
    private nonisolated static func mergeAll(_ input: RebuildInput) -> RebuildOutcome {
        // 周更抓进来的那批，如果 115 库扫描也扫到了同一个文件（同一个 pickcode），
        // 以 115 库那条为基础，但把「欧美TVB / 厂牌 / 4K」这些标补上——
        // 否则它在厂区里就成了普通 115 片，用户根本找不到。
        var weeklyByID: [String: VideoItem] = [:]
        for w in input.weekly { weeklyByID[w.id] = w }
        let cloudItems = input.cloud.map { raw -> VideoItem in
            guard let w = weeklyByID[raw.id] else { return raw }
            return Self.mergedTags(raw, w.tags)
        }

        // 同一个 pickcode 在「站上片单」和「115 库扫描」里各有一条时，以前直接把 115 那条丢掉。
        // 于是它只能按站上的老标签出现——后来才按目录加的「卡卡欧美中文字幕」这类格子
        // 会整整少掉这批片：网盘里 44 条，客户端只剩站上没有的那十几条。
        // 现在合成一条：卡片继续用站上那条（有官方封面 / 干净片名），标签和画质取并集。
        var cloudByID: [String: VideoItem] = [:]
        for c in cloudItems where cloudByID[c.id] == nil { cloudByID[c.id] = c }

        var merged = input.remote.filter { !Self.isJunkEntry($0) }.map { it -> VideoItem in
            guard let c = cloudByID[it.id] else { return it }
            return Self.mergedEntry(it, with: c)
        }
        var ids = Set(merged.map { $0.id })

        // 115 库里的同一部片常常是另一个 pickcode（重新离线/换过分目录），
        // 站上那一条有官方海报，自己这一条封面是空的 —— 以前两边各占一张卡，
        // 结果就是「有图的那张在站上、黑的那张是自己的」，整屏看着全是黑卡。
        // 现在按片名认同一部片：把官方海报借过来，几乎一模一样的两张卡只留一张。
        let posters = Self.posterIndex(merged)
        // 哪些是「卡卡欧美中文字幕」那一格的片，按 id 先算好。
        // 这里只用 VideoItem 自己的 tags 和 PosterHit 的 id（从第一版就有的两个东西），
        // 不再直接摸 PosterHit 里后加的字段 —— 那种「用的人改了、定义没同步」的包，
        // 一编译就是整包挂掉（v260 就栽在这上头）。
        let kakaIDs = Set(merged.filter { $0.tags.contains(VideoItem.kakaTag) }.map { $0.id })
        var absorb = Set<String>()

        for raw in cloudItems where !ids.contains(raw.id) && !Self.isJunkEntry(raw) {
            var it = raw
            if let (hit, sim) = Self.posterMatch(raw, index: posters) {
                if it.coverPath.isEmpty { it = it.withCoverPath(hit.cover) }
                // 「卡卡欧美中文字幕」那一格按 115 目录收，一条就是一张卡：
                // 不参与这里的同片吸收（否则跟站上那部片认成同一部就被吞掉一张），
                // 也不去吞别人。网盘 44 条，这一格就该是 44 张。
                let kaka = raw.tags.contains(VideoItem.kakaTag) || kakaIDs.contains(hit.id)
                if !kaka, sim >= 0.9, hit.source == "115", raw.source == "115" {
                    absorb.insert(hit.id)
                }
            }
            merged.append(it)
            ids.insert(it.id)
        }
        if !absorb.isEmpty { merged.removeAll { absorb.contains($0.id) } }
        for it in input.local where !ids.contains(it.id) {
            merged.append(it)
            ids.insert(it.id)
        }
        // 欧美 8 大厂周更：磁力 → 115 离线下完的那批。
        // 它们本身就是 115 文件（id = pickcode），所以直接走已有直链播放，
        // 不额外占一份空间，也不用等站上片单更新。
        for it in input.weekly where !ids.contains(it.id) {
            merged.append(it)
            ids.insert(it.id)
        }
        // XXXClub 里点开下的那批：下完就是 115 直链（id = pickcode），
        // 也并进主库 —— 它们就是 8 大厂 4K，本来就该出现在「欧美TVB」区。
        // 并进来之后，XXXClub 片墙那侧会把它们撤下来，改由
        // 「本地已下载完成 · 已收进「欧美TVB」区」那条提示交代去处。
        for it in input.xxx where !ids.contains(it.id) {
            merged.append(it)
            ids.insert(it.id)
        }
        // 兜底：「卡卡欧美中文字幕」这一格是 115 里那个目录的镜像，
        // 网盘里扫到几条，这里就必须能铺出几张卡。上面几道合并
        // （同 pickcode、封面相识吸收、欧美按厂牌+日期归并）只要有一道
        // 把某一条吞掉，就在这儿按 pickcode 补回来 —— 44 条不能变成 41 张。
        var present = Set(merged.map { $0.id })
        for it in cloudItems where it.tags.contains(VideoItem.kakaTag) {
            if present.insert(it.id).inserted { merged.append(it) }
        }

        // 最后一道闸：用户移除过的片，不管是从 115、MissAV、周更还是 XXXClub 进来的，
        // 到这一步一律挡掉——所以「新片榜删了没用」「新片上架删了没用」到这里才真正生效。
        var hiddenCount = 0
        if !input.hidden.isEmpty {
            let before = merged.count
            merged.removeAll { Self.isHidden($0, hidden: input.hidden, removed: input.removed) }
            hiddenCount = before - merged.count
        }

        return RebuildOutcome(items: merged, hiddenCount: hiddenCount)
    }

    /// 主线程落地：赋值、记账、发信号、排补图。全是轻活，不扫盘、不算相似度。
    private func applyMerged(_ out: RebuildOutcome, ms: Int) {
        NVTrace.markOnce("boot-first-apply", "boot-first-apply", "\(out.items.count) 条")
        NVTrace.step("落地·赋值片单")
        let merged = out.items
        if ms >= 800 { NVTrace.note("rebuild-slow \(ms)ms · \(merged.count) 条") }
        let sameContent = (merged.count == items.count
                           && merged.first?.id == items.first?.id
                           && merged.last?.id == items.last?.id)
        hiddenCardCount = out.hiddenCount
        items = merged
        searchHayCache.removeAll(keepingCapacity: true)

        // 先把这份快照留好，再发通知 —— 顺序反了，收通知那边会读到上一版，
        // 于是「刚下完的那部」要等下一次刷新才从片墙撤下来。
        Self.librarySnapshot = merged
        NVTrace.step("落地·广播")
        // 主库变了就说一声：XXXClub 片墙靠这条信号重算「哪些片已经在本地下好了」，
        // 已经下好的从片墙撤下来、改成「本地已下载完成」（v306）。
        NotificationCenter.default.post(name: .nvLibraryChanged, object: nil)

        // 切区要现算的重活（判 4K / 判中字 / 去重键 / 认厂牌）：**立刻**在后台分批跑。
        // 这件不能延后——没预热完，主屏每张卡都要现算专区归属，首屏反而更卡。
        //
        // 启动那几秒 applyMerged 会被连着调好几次：片单没变就别把预热从头再来一遍
        // （新一轮会把上一轮作废，等于白算前几块）。
        let warmSig = "\(merged.count)|\(merged.first?.id ?? "")|\(merged.last?.id ?? "")"
        if warmSig != lastWarmSig {
            lastWarmSig = warmSig
            VideoItem.warmFactsInBackground(merged)
        }

        // 剩下那串整库批活（逐张借封面 / 合集卡对总账 / 六道封面队列）
        // 一律推到静默期之后，或者至少下一帧：先把「能点能滑」交给用户。
        //
        // 4.329/378：以前是「推到 8 秒后」「切 6ms 时间片」「拆 7 步各让 80ms」，
        // 三版都在推迟，没一版真正保证「界面能点」。这一版加闸：
        // 只要批活把主线程按住过一次，看门狗当场拉闸，这里从此一步都不跑，
        // 而且旗子落盘、下次启动直接轻量。宁可少几张图，不能点不动。
        // 4.336/386：这段先算 14416 条的欧美筛选，再判断要不要跑 —— 顺序反了。
        // 批活已经被掐过（heavyAllowed=false）时，这一整笔在主线程上就是白烧。
        // 现在先过闸，真要跑才筛。
        guard HeavyGuard.heavyAllowed else {
            NVTrace.step("")
            return
        }
        let borrowSnap = merged.filter { $0.tags.contains("欧美") }
            .map { (title: $0.title, studio: $0.studio, date: $0.date) }
        lastBorrowSnap = borrowSnap
        XxxClub.shared.warmBorrow(borrowSnap)

        if Self.inLaunchQuiet {
            queueHeavyAfterLaunch(merged, sameContent: sameContent)
        } else {
            runHeavy(merged, sameContent: sameContent)
        }
    }

    /// 上一份交给「借封面预热」的片单快照：用户手动恢复批活时原样重放。
    private var lastBorrowSnap: [(title: String, studio: String, date: String)] = []

    /// 顶栏「轻量模式 · 点这里恢复」走这里：用户自己放开批活。
    func resumeHeavyWork() {
        HeavyGuard.reset()
        coverURLCache.removeAll(keepingCapacity: true)
        coverURLNil.removeAll(keepingCapacity: true)
        XxxClub.shared.resetBorrowWarm()
        if !lastBorrowSnap.isEmpty { XxxClub.shared.warmBorrow(lastBorrowSnap) }
        runHeavy(items, sameContent: false)
    }

    /// 整库批活。静默期过了以后跑，或者（非启动时）推一帧再跑。
    private func runHeavy(_ merged: [VideoItem], sameContent: Bool) {
        // 下面这些全是整库遍历（几千条对官网总账、六道封面队列一起开）。
        //
        // 4.328/377：以前这几步在一个 DispatchQueue.main.async 里一口气串完，
        // 静默期一结束就把主线程又按住好几秒（用户感觉是「刚能动一下又死了」）。
        // 现在一步一步分开跑，每步之间让出 80ms，手指随时接得住。
        //
        // 4.329/378：再给每一小步都套上闸。只要主线程被按住过一次，
        // 剩下的一步都不跑（HeavyGuard 由看门狗在独立线程上拉）。
        guard HeavyGuard.heavyAllowed else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, HeavyGuard.heavyAllowed else { return }
            self.runHeavySteps(merged, sameContent: sameContent, at: 0)
        }
    }

    /// 整库批活的第 `i` 步。每步跑完歇 80ms 再下一步，不一口气按住主线程。
    private func runHeavySteps(_ merged: [VideoItem], sameContent: Bool, at i: Int) {
        guard HeavyGuard.heavyAllowed else { NVTrace.step(""); return }
        switch i {
        case 0:
            NVTrace.step("整库批活·合集官图归属")
            resolvePackCoverOwners(merged)
        case 1:
            // 日本区官图换代（横版 → 官方竖版大图）必须**每次都过一下**：
            // 它自带世代号，第 4 代只跑一次，之后是空转。
            // 放在 `sameContent` 判断之后是不行的 —— 装上新版打开时片单跟上次
            // 一模一样，一进门就 return，换代永远不会触发，用户看到的还是老横图。
            NVTrace.step("整库批活·日本区官图换代")
            CoverStore.shared.refreshVendorPosters(merged)
        case 2:
            // 上次没换完的（中途退出、或者片单是分几次到的）：接着换
            NVTrace.step("整库批活·官图续换")
            CoverStore.shared.resumePortrait(merged)
        case 3:
            // 片单实际没变就别再来一遍：清封面地址缓存、八千条重新排队补图、
            // 走一遍周更/占位图体检——这几步以前每次刷新都会跑，
            // 启动那几秒里 refreshCloud 会被连着调三四次，等于白烧三四遍 CPU。
            guard !sameContent else { NVTrace.step(""); return }
            NVTrace.step("整库批活·补图排队")
            coverURLCache.removeAll(keepingCapacity: true)
            coverURLNil.removeAll(keepingCapacity: true)
            CoverStore.shared.claimAll(merged)
        case 4:
            guard !sameContent else { NVTrace.step(""); return }
            NVTrace.step("整库批活·周更体检")
            CoverStore.shared.sweepIfNeeded(merged)
        case 5:
            // 站点上的欧美封面已经换成片商官网海报了：客户端里那批抽帧老图不换，
            // 卡片上就永远是黑的/糊的
            guard !sameContent else { NVTrace.step(""); return }
            NVTrace.step("整库批活·官网海报换代")
            CoverStore.shared.refreshOfficialPosters(merged)
        case 6:
            // 老版本把站上那张纯色占位图当真封面存过，一次性清掉重补
            guard !sameContent else { NVTrace.step(""); return }
            NVTrace.step("整库批活·占位图清理")
            CoverStore.shared.purgeBlanksIfNeeded()
            // 还有一类更要命的库存：同一张图被好几部不同的片共用（用户截图里
            // DrDaddyPOV / ElegantAngel / MomDrips 三张卡是同一帧画面）。
            // 旧版本没有判重，这些图已经躺在库里了，光靠新加的 save() 拦不住 ——
            // 这一趟按画面指纹把重复的那批全清掉，让它们重新排队。
            CoverStore.shared.purgeDuplicatesIfNeeded()
        case 7:
            // 日系三格（Jasna / LTX / MissAV）那批封面：站上给的是「封面+封底」横版拼图，
            // 尺寸还从 330 到 800 混着来。这里挑出「还不是竖版大图」的，
            // 一张张换成官网 720×980 的正面图（队列落盘、可续跑，一次 6 张）。
            // 跟 other 一样跟片单变没变无关：换了版本、队列还留着，就该接着换。
            NVTrace.step("整库批活·官图竖版修复")
            CoverStore.shared.repairPortraitsIfNeeded(merged)
        default:
            NVTrace.step("")
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            self?.runHeavySteps(merged, sameContent: sameContent, at: i + 1)
        }
    }

    /// 官图能不能贴在这一条上。
    ///
    /// 「中文合集」那一格装的是按目录收来的老片，片名里的日期就是官网口径
    /// （`Blacked 15 05 11 …`）。官网总账里那一场如果正好是同一天，就是同一场，
    /// 图放心用；对不上就说明那条索引是靠片名相似度凑出来的，
    /// 这时候宁可不给官图 —— 用户要的是「封面不要错的」，没图比错图强。
    private static func sceneCoverTrusted(_ item: VideoItem, _ scene: VGScene) -> Bool {
        guard item.tags.contains(VideoItem.eutvbPackTag) else { return true }
        let d = dateFromName(item.displayTitle) ?? dateFromName(item.fileName)
        // 片名里压根没日期（老片转存名被改得只剩片名）：让官网总账说了算 ——
        // 总账认出这一场要求「撞到官网写的演员名 + 多个片名词，而且唯一最像」，
        // 这个证据已经够硬。以前这里一律 return false，于是那一格永远等不到官图，
        // 用户看到的就是「99% 不显示封面」。
        guard let d else { return true }
        guard !scene.date.isEmpty else { return false }
        if d == scene.date { return true }
        // 日期对不上但片名本身跟这一场撞得够狠：仍算可信。
        //
        // 合集里的文件名常被字幕组改过（日期被删掉、或者混进另一个日期串），
        // 以前一律拒 → 这一区永远等不到官图，用户看到的就是「整区没封面」。
        // 撞到演员名（算 2 分）或两个以上片名词才通过，宁缺勿错。
        let nt = VixenGroupCatalog.norm(item.displayTitle + " " + item.fileName)
        var hits = 0
        for m in scene.models where m.count >= 4 {
            if nt.contains(VixenGroupCatalog.norm(m)) { hits += 2 }
        }
        for w in scene.title.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber }) where w.count > 3 {
            if nt.contains(String(w)) { hits += 1 }
        }
        return hits >= 3
    }

    /// 中文合集那一格：同一条官网场景只留给一张卡。
    ///
    /// 这一格是按目录收的（不参与同一部片的多版本合并），所以同一部片的 4K / 1080P
    /// 可以是两张卡；两条卡都对上官网同一场时，官图就会被贴两次，一屏看着就是「重复」。
    /// 这里按证据强弱选一张留下，其余那张不走官网这条路。
    private func resolvePackCoverOwners(_ list: [VideoItem]) {
        var blocked = Set<String>()
        var owner: [String: (id: String, score: Int)] = [:]
        for it in list where it.tags.contains(VideoItem.eutvbPackTag) {
            guard let s = it.vixenScene, !s.cover.isEmpty,
                  Self.sceneCoverTrusted(it, s) else { continue }
            let score = Self.sceneEvidence(it, s)
            if let cur = owner[s.id] {
                if score > cur.score {
                    blocked.insert(cur.id)
                    owner[s.id] = (it.id, score)
                } else {
                    blocked.insert(it.id)
                }
            } else {
                owner[s.id] = (it.id, score)
            }
        }
        packCoverBlocked = blocked
    }

    /// 这条片跟官网那一场贴得多紧：撞到的演员名 + 片名撞上的词 + 画质档。
    /// 只用来在几张卡抢同一张图时挑一张，不参与「算不算同一部」的判断。
    private static func sceneEvidence(_ item: VideoItem, _ scene: VGScene) -> Int {
        let nt = VixenGroupCatalog.norm(item.title)
        var score = 0
        for m in scene.models where m.count >= 4 {
            if nt.contains(VixenGroupCatalog.norm(m)) { score += 5 }
        }
        if nt.count > 6 {
            for w in scene.title.lowercased()
                .split(whereSeparator: { !$0.isLetter && !$0.isNumber }) where w.count > 3 {
                if nt.contains(w) { score += 1 }
            }
        }
        score += CloudLibrary.qualityRank(item.res)
        // 片名越完整越可信：被截断的那种往往是同一部的另一个拷贝
        if item.title.count >= 25 { score += 1 }
        return score
    }

    /// 给一条片子补标签（不改别的字段）。周更入库和 115 库扫到的同一部片靠它合流。
    nonisolated static func mergedTags(_ item: VideoItem, _ extra: [String]) -> VideoItem {
        var tags = item.tags
        for t in extra where !tags.contains(t) { tags.append(t) }
        let json: [String: Any] = [
            "id": item.id, "title": item.title, "fname": item.fileName, "code": item.code,
            "cover": item.coverPath, "date": item.date, "tags": tags, "res": item.res,
            "play": item.playPath, "embed": item.embedURL, "source": item.source,
            "label": item.label, "dur": item.duration, "page": item.pageURL,
            "actress": item.actress, "actressAll": item.actressAll
        ]
        return VideoItem(json: json) ?? item
    }

    /// 两个画质字段里取高的那个（4K > 1080 > 720 > 空）。
    /// 认法跟 VideoItem.qualityRank 一套口径：写 4K / 2160 / UHD 都算 4K。
    nonisolated static func betterRes(_ a: String, _ b: String) -> String {
        func rank(_ s: String) -> Int {
            let t = s.uppercased()
            if t.contains("4K") || t.contains("2160") || t.contains("UHD") { return 3 }
            if t.contains("1080") { return 2 }
            if t.contains("720") { return 1 }
            return 0
        }
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        return rank(b) > rank(a) ? b : a
    }

    /// 同一个 pickcode 的两条记录合成一条：站上那条留标题 / 封面（官方图），
    /// 标签和画质取两边的并集。卡卡这类「按 115 目录归区」的专区全靠标签，
    /// 少了这一步，网盘扫到的片只要有同一个 pickcode 在站上，就进不了那一格。
    nonisolated static func mergedEntry(_ item: VideoItem, with cloud: VideoItem) -> VideoItem {
        var tags = item.tags
        for t in cloud.tags where !tags.contains(t) { tags.append(t) }
        // 画质别盲目留站上那条：站上写 1080、网盘里那份其实是 4K 的情况不少见
        // （重新离线换过版本）。欧美TVB 现在只收 4K，取错的这一条就直接被筛没了。
        let res = Self.betterRes(item.res, cloud.res)
        let json: [String: Any] = [
            "id": item.id, "title": item.title, "fname": item.fileName, "code": item.code,
            "cover": item.coverPath, "date": item.date, "tags": tags, "res": res,
            "play": item.playPath, "embed": item.embedURL, "source": item.source,
            "label": item.label, "dur": item.duration, "page": item.pageURL,
            "actress": item.actress, "actressAll": item.actressAll
        ]
        return VideoItem(json: json) ?? item
    }

    /// 115 网盘里混进片单的非视频条目：.nfo / 截图 / 种子 / 「Scene 1 - xxx mp4 jpg」这种。
    /// 它们没有封面，pickcode 也不是视频文件，点开一定播不动，
    /// 以前就是这么把欧美区和女优专区糊成一屏黑卡的。
    nonisolated static func isJunkEntry(_ it: VideoItem) -> Bool {
        guard it.source == "115" else { return false }
        // 「卡卡欧美中文字幕」那一格按 115 目录收，扫盘阶段只列视频文件，
        // 这里不必再按标题后缀剔一遍 —— 字幕组的文件名常带「 .mp4 jpg」这种尾巴，
        // 按下面那几条判就成了图片被丢掉
        if it.tags.contains(VideoItem.kakaTag) { return false }
        let t = it.title.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return true }
        for ext in [".nfo", ".jpg", ".jpeg", ".png", ".srt", ".ass", ".torrent", ".url", ".txt"]
        where t.hasSuffix(ext) { return true }
        for tail in [" nfo", " jpg", " jpeg", " png", " torrent", " srt"] where t.hasSuffix(tail) { return true }
        if t.contains(" mp4 jpg") || t.contains(" mp4 png") { return true }
        if t.contains(" torrent") { return true }
        if t.hasPrefix("scene ") && t.contains(" mp4") { return true }
        return false
    }

    func refreshLocal() {
        localCoverExists.removeAll()
        LocalLibrary.shared.refresh()
    }

    /// 本地封面在不在（带缓存，刷新本地片时整体清掉重算）
    private func localCoverExistsCached(_ path: String) -> Bool {
        if let hit = localCoverExists[path] { return hit }
        let exists = FileManager.default.fileExists(atPath: path)
        localCoverExists[path] = exists
        return exists
    }

    /// 115 片单变了（比如启动时把包内清单铺上、或同步完）之后，
    /// 不用重新联网取片单，直接把手上这份重建一次就行。
    func refreshCloud() {
        rebuild()
    }

    /// 把老版本「115 库 → 清理」里删过的片迁进新的统一名单。
    ///
    /// v329 换名单时新名单是空的，老名单（nv.115.removed.v1）里那批片一下就全回来了——
    /// 用户看到的就是「新片上架 / 新片榜压根没删」。这里开机迁一次，往后都走新名单。
    private func migrateLegacyRemovedIfNeeded() {
        let flag = "nv.hidden.migrated.v1"
        let d = UserDefaults.standard
        guard !d.bool(forKey: flag) else { return }
        d.set(true, forKey: flag)
        let legacy = CloudLibrary.shared.removed
        guard !legacy.isEmpty else { return }
        var added = 0
        var matched = 0
        for node in CloudLibrary.shared.nodes where legacy.contains(node.id) {
            matched += 1
            for k in Self.hideKeys(code: node.code, title: node.title, id: node.id)
            where hiddenKeys.insert(k).inserted {
                added += 1
            }
        }
        guard added > 0 else { return }
        d.set(Array(hiddenKeys), forKey: hiddenKey)
        hideMemo.removeAll(keepingCapacity: true)
        NVTrace.mark("hidden-migrated", "老清理名单 \(legacy.count) 部 · 认到 \(matched) 部 · 记下 \(added) 个键")
    }

    // MARK: - 移除（全来源统一）

    /// 一条片子在移除名单里用什么身份。
    ///
    /// 三路都记，认得出哪个用哪个：
    ///  · `c:` 番号 —— 日本片最硬的身份，换个源、换个发布组都还是同一个番号
    ///  · `h:` infohash —— 磁力站那批（XXXClub 点开下的）没有番号时的身份
    ///  · `t:` 片名词表 —— 欧美片没番号，按片名主体认；短于 10 个字符的不记，免得误伤
    nonisolated static func hideKeys(for item: VideoItem) -> [String] {
        hideKeys(code: item.code, title: item.title, id: item.id)
    }

    /// 同上，但直接给字段。老版本 115 清理名单里只有 pickcode + 文件名字符串，
    /// 迁移时用得上同一个口径，不然两边算出来的键对不上、删过的片又冒回来。
    nonisolated static func hideKeys(code rawCode: String, title: String, id: String) -> [String] {
        var keys: [String] = []
        let code = rawCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if code.count >= 4 { keys.append("c:" + code) }
        if id.hasPrefix("xc:") {
            keys.append("h:" + id.dropFirst(3).lowercased())
        }
        let t = CoverStore.titleTokens(title).joined(separator: " ")
        if t.count >= 10 { keys.append("t:" + t) }
        // 兜底：片名太短、又没番号的（本地文件、素人片）就按 id 记。
        // 不记这一条的话，这类卡片点「移除」会静默失败——按钮点了没反应。
        if !id.isEmpty { keys.append("i:" + id) }
        return keys
    }

    /// 这部该不该藏起来。
    ///
    /// 三路一起看：新名单（番号 / 哈希 / 片名）+ 老版本 115 清理面板记下的 pickcode。
    /// 老面板（115 库 → 清理）现在还在用，它只记 id；不认这一份的话，
    /// 从那儿删掉的片在主屏 / 新片榜上照样出现 —— 「删了没删」有一半是这么来的。
    private func isHiddenEverywhere(_ item: VideoItem) -> Bool {
        // 一条都没藏过（大多数人）：不用算，直接放行。片墙几千张卡，这一句省的是几万次切词。
        if hiddenKeys.isEmpty && CloudLibrary.shared.removed.isEmpty { return false }
        if CloudLibrary.shared.removed.contains(item.id) { return true }
        guard !hiddenKeys.isEmpty else { return false }
        let s = ItemStamp(item)
        if let m = hideMemo[item.id], m.stamp == s { return m.hit }
        let hit = Self.hideKeys(for: item).contains(where: { hiddenKeys.contains($0) })
        if hideMemo.count > 40000 { hideMemo.removeAll(keepingCapacity: true) }
        hideMemo[item.id] = (s, hit)
        return hit
    }

    /// 同一套判定，但两份名单直接给进来。
    /// 后台合并那一段碰不到单例（类整体是 @MainActor 隔离的），所以走这个版本。
    nonisolated static func isHidden(_ item: VideoItem, hidden: Set<String>,
                                     removed: Set<String>) -> Bool {
        if Self.hideKeys(for: item).contains(where: { hidden.contains($0) }) { return true }
        if removed.contains(item.id) { return true }
        return false
    }

    /// 外部列表（XXXClub 片墙、演员合集）也要用同一份名单：
    /// 在主屏删过的片，墙上不许再挂出来。
    func isHiddenItem(_ item: VideoItem) -> Bool { isHiddenEverywhere(item) }

    /// 从片墙移除：记住了就哪条线都别再冒出来。返回 1 表示记下了。
    @discardableResult
    func hideEverywhere(_ item: VideoItem) -> Int {
        let keys = Self.hideKeys(for: item)
        guard !keys.isEmpty else { return 0 }
        for k in keys { hiddenKeys.insert(k) }
        UserDefaults.standard.set(Array(hiddenKeys), forKey: hiddenKey)
        hideMemo.removeAll(keepingCapacity: true)
        rebuild()
        return 1
    }

    /// 一键把移除名单清空（藏在「已隐藏 N 部 · 恢复」那条上）
    func restoreHidden() {
        guard !hiddenKeys.isEmpty else { return }
        hiddenKeys.removeAll()
        UserDefaults.standard.removeObject(forKey: hiddenKey)
        hideMemo.removeAll(keepingCapacity: true)
        rebuild()
    }

    // MARK: - MissAV 无码破解 · 实时更新

    /// 这一轮新冒出来的番号（卡片上挂 NEW）
    @Published var missavNewCodes: Set<String> = []
    /// 新片的条目 id（站上原来就有、这次变新的也包进来）
    @Published var missavNewIDs: Set<String> = []
    /// 正在站点上核对
    @Published var missavChecking = false
    /// 上一次检查的结论，人话，主屏直接显示
    @Published var missavNote = ""
    /// 上一次真正拉过的时间
    @Published var missavCheckedAt: Date?
    /// 这次是不是真去拉了（false = 时间窗内，没必要跟用户说"检查过"）
    @Published var missavFetched = false

    private static let missavNewIDKey = "nv.msv.feed.newids"
    private var missavWatch: Task<Void, Never>?
    /// feed 这次的排列顺序（站点最新的在最前）。MissAV 区按它排，
    /// 新上来的片子才会出现在最上面，而不是沉到一千多条的后面去。
    private var missavFeedOrder: [String] = []

    // MARK: - MissAV 站内现搜

    /// 拿关键词去 missav 站上现搜回来的条目。
    /// 本地片单只有「站上那份 + 最近几页」，老片按番号在本地永远搜不出来；
    /// 这一批就是补那部分：站上「无码破解」版块有的，新旧都能搜到。
    @Published var missavHits: [VideoItem] = [] { didSet { invalidateFilter() } }
    @Published var missavSearching = false
    /// 最近一次站内搜索用的是什么词（空 = 还没搜过）
    private(set) var missavHitQuery: String = ""
    private var missavSearchTask: Task<Void, Never>?

    /// 在 missav 专区按关键词搜一次（其它专区不触发，免得白撞站）
    private func kickMissavSearch(_ raw: String) {
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard section == .home, category == .missav, q.count >= 3 else {
            if !missavHits.isEmpty { missavHits = [] }
            missavSearching = false
            missavHitQuery = ""
            return
        }
        missavSearchTask?.cancel()
        missavSearching = true
        missavHitQuery = q
        missavSearchTask = Task { @MainActor [weak self] in
            let hits = await MissAVSearch.shared.search(q)
            guard let self, !Task.isCancelled else { return }
            guard self.appliedQuery == q || self.query == q else { return }
            self.missavHits = hits
            self.missavSearching = false
        }
    }

    /// 这部是不是这一轮新上来的（只在 MissAV 破解区用）
    func isNewMissAV(_ item: VideoItem) -> Bool {
        item.source == "missav" && missavNewIDs.contains(item.id)
    }

    /// 用户点开过了：NEW 角标消掉，别一直挂着
    func markMissAVSeen(_ item: VideoItem) {
        guard missavNewIDs.contains(item.id) else { return }
        missavNewIDs.remove(item.id)
        missavNewCodes.remove(item.code)
        UserDefaults.standard.set(Array(missavNewIDs), forKey: Self.missavNewIDKey)
    }

    /// 去 missav 核对一次无码破解列表。force = 用户自己点刷新 / 下拉刷新。
    /// - Parameter silent: 后台轮询时为 true，不闪「检查中」，也不弹提示
    func checkMissAV(force: Bool, silent: Bool = false) async {
        guard !missavChecking else { return }
        missavChecking = true
        if !silent { missavNote = "正在让 missav 那边核对新片…" }
        defer { missavChecking = false }

        let upd = await MissAVFeed.check(force: force)
        missavFetched = upd.fetched
        if upd.fetched { missavCheckedAt = upd.at }
        if silent, !upd.fetched {
            // 时间窗内：什么都不用说，别每隔 3 分钟就闪一行字
        } else {
            missavNote = upd.note
        }
        guard !upd.items.isEmpty else { return }
        if upd.fetched {
            missavFeedOrder = upd.items.map { FreeSource.norm($0.code) }.filter { !$0.isEmpty }
            invalidateFilter()
        }
        mergeMissAV(upd.items, newCodes: upd.newCodes)
    }

    private func mergeMissAV(_ fresh: [VideoItem], newCodes: [String]) {
        var ids = Set(remoteItems.map { $0.id })
        var codes = Set(remoteItems.map { FreeSource.norm($0.code) })
        var add: [VideoItem] = []
        for it in fresh {
            let key = FreeSource.norm(it.code)
            if ids.contains(it.id) || (!key.isEmpty && codes.contains(key)) { continue }
            add.append(it)
            ids.insert(it.id)
            if !key.isEmpty { codes.insert(key) }
        }
        if !add.isEmpty {
            remoteItems.append(contentsOf: add)
            rebuild()
        }
        guard !newCodes.isEmpty else { return }
        let freshCodes = Set(newCodes)
        var marked = missavNewIDs
        for it in remoteItems where it.source == "missav" && freshCodes.contains(it.code) {
            marked.insert(it.id)
        }
        missavNewIDs = marked
        missavNewCodes.formUnion(freshCodes)
        UserDefaults.standard.set(Array(marked), forKey: Self.missavNewIDKey)
    }

    /// 停在 MissAV 区时的后台轮询：每 3 分钟自己去核对一次。
    /// 进后台就随任务一起停，不会在你看别的片时也在那儿刷站点。
    func startMissAVWatch() {
        guard missavWatch == nil else { return }
        missavWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(MissAVFeed.pollInterval * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                await self.checkMissAV(force: false, silent: true)
            }
        }
    }

    func stopMissAVWatch() {
        missavWatch?.cancel()
        missavWatch = nil
    }

    // MARK: - 片单

    func loadIfNeeded() async {
        guard !didLoadOnce else { return }
        didLoadOnce = true
        await reload()
    }

    func reload() async {
        guard !loading else { return }
        loading = true
        errorText = nil
        defer { loading = false }

        do {
            // 4.329/378：这几笔细粒度留痕是为了让「进去就卡死」一次就定位到段，
            // 别再靠 8 秒/16 秒这种猜测去推迟。
            NVTrace.step("片单·拉取")
            let list = try await VaultAPI.fetchLibrary(base: Defaults.site)
            NVTrace.step("片单·并入免登录源")
            self.remoteItems = list
            // 站上本来就带免登录源的那批（missav 破解 / lada / ltx / 4K 档），
            // 按番号并进免登录索引：115 库里能对上的就不用登 115 了
            FreeSource.shared.ingest(list)
            NVTrace.step("片单·本地库刷新")
            LocalLibrary.shared.refresh()
            NVTrace.step("片单·重建")
            rebuild()
            NVTrace.step("")
            self.lastUpdated = DateFormatter.localizedString(from: Date(),
                                                             dateStyle: .none,
                                                             timeStyle: .short)

            // MissAV 无码破解自动更新：源站最新几页里站上还没有的番号，补进本地片单。
            // 列表页不给直链，播放器会开内核现抓，所以不带 play 也能播。
            Task { @MainActor in
                await self.checkMissAV(force: false)
            }
        } catch {
            self.errorText = (error as? LocalizedError)?.errorDescription ?? "连不上站点"
            // 站点连不上也要把手上的东西铺出来
            if items.isEmpty {
                rebuild()
            }
        }
    }

    var base: String { VaultAPI.normalize(Defaults.site) }

    /// 封面图床。站上的封面文件（/eu /jdb /msv /cnph）原样放在这一台，
    /// 客户端取图只认这里，不再问主站要静态图。
    /// 走 SiteConfig：图床换域名在设置页改，不用重装
    static var coverHost: String { SiteConfig.base("cover.hosts") }

    /// 封面地址也缓存。以前每重绘一次就要对一千多条各跑一遍 URLComponents 解析 + 拼版本参数，
    /// 滚动/补图期间这是笔实打实的开销。补图进度（rev）一变就整体作废重算。
    private var coverURLCache: [String: URL] = [:]
    private var coverURLNil: Set<String> = []
    private var coverURLRev = -1
    private var coverURLBase = ""
    /// 上次算封面地址时片墙预热到了第几轮（见 XxxClub.borrowRev）。
    private var coverURLBorrowRev = -1

    /// 站上片单里「pickcode → 封面路径」的索引。
    ///
    /// 为什么要这张表：115 扫进来的条目（115 库、欧美TVB 中文合集、卡卡那几格）
    /// 自己**不带封面**，站上同一部却是带的（`/eu/<pickcode>.jpg`）。
    /// 以前这类条目只能去公开站猜、或者最后画一张占位卡 —— 用户看到的
    /// 「欧美TVB 合集 99% 封面不显示」就是这么来的。其实图一直都在站上，
    /// 只是客户端没把「同一个 pickcode」对上。这里建一张表，直接对上。
    private var pickCoverIndex: [String: String] = [:]
    private var pickCoverBuilt = false

    private func rebuildPickCoverIndex() {
        var idx: [String: String] = [:]
        idx.reserveCapacity(items.count)
        for it in items {
            let p = it.coverPath
            guard p.hasPrefix("/") else { continue }
            let k = it.id.lowercased()
            guard k.count >= 12 else { continue }
            if idx[k] == nil { idx[k] = p }
        }
        pickCoverIndex = idx
        pickCoverBuilt = true
    }

    /// 115 条目按 pickcode 从站上片单里对一张封面回来。
    private func pickCover(id: String, thumb: Bool) -> URL? {
        let k = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard k.count >= 12 else { return nil }
        if !pickCoverBuilt { rebuildPickCoverIndex() }
        guard let path = pickCoverIndex[k] else { return nil }
        guard var hosted = URL(string: Self.coverHost + path) else { return nil }
        if thumb { hosted = Self.thumbed(hosted) }
        return Self.withCoverRev(hosted)
    }

    /// 「番号 → 站上封面路径」。片单里同一部片常常有两份：站上那份带图，
    /// 115 里那份（4K 中文合集、卡卡、LTXDA 合集扫进来的）不带图。
    /// 以前只能靠 pickcode 对，pickcode 一变就断 —— 现在按番号再兜一层。
    private var codeCoverIndex: [String: String] = [:]
    private var codeCoverBuilt = false

    private func rebuildCodeCoverIndex() {
        var idx: [String: String] = [:]
        idx.reserveCapacity(items.count)
        for it in items {
            let p = it.coverPath
            guard p.hasPrefix("/"), p.lowercased().hasSuffix(".jpg") else { continue }
            let c = it.code.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !c.isEmpty else { continue }
            let k = JavCode.matchKey(c)
            guard k.count >= 4 else { continue }
            if idx[k] == nil { idx[k] = p }
        }
        codeCoverIndex = idx
        codeCoverBuilt = true
    }

    private func codeCover(for item: VideoItem, thumb: Bool) -> URL? {
        let c = item.code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !c.isEmpty else { return nil }
        if !codeCoverBuilt { rebuildCodeCoverIndex() }
        let k = JavCode.matchKey(c)
        guard let path = codeCoverIndex[k] else { return nil }
        guard var hosted = URL(string: Self.coverHost + path) else { return nil }
        if thumb { hosted = Self.thumbed(hosted) }
        return Self.withCoverRev(hosted)
    }

    /// 「欧美TVB 中文合集」那一格里，被判定「这张官图归别人」的条目。
    /// 同一条官网场景被几张卡同时认领时（同一部片存了两份、或者片名被截断撞上），
    /// 只让最像的那一张用官图，其余的去用自己的站上图或占位卡
    /// —— 用户那边的原话是「这个区里好多封面都是错误和重复的」。
    private var packCoverBlocked: Set<String> = []

    /// - Parameter thumb: 列表卡片要的是小图（站上每张封面旁边都放了一份 360px 的 `_s`），
    ///   一屏三十张就是 0.7MB 对 2.2MB 的差别；详情页要原图，别糊。
    func coverURL(for item: VideoItem, thumb: Bool = false) -> URL? {
        let rev = CoverStore.shared.rev
        if rev != coverURLRev || coverURLBase != base {
            coverURLCache.removeAll(keepingCapacity: true)
            coverURLNil.removeAll(keepingCapacity: true)
            coverURLRev = rev
            coverURLBase = base
        }
        // 片墙预热又补上一批封面了：把「确定没封面」那批重新问一遍。
        // 不这么做的话，首屏先把 nil 缓存下来，等预热算出图来卡片也不会变
        // —— 用户看到的就是「一堆卡永远占位图」。
        // 只清「没命中」表，命中表保留；重算时借封面已经是查表，一次几微秒。
        let brev = XxxClub.shared.borrowRev
        if brev != coverURLBorrowRev {
            coverURLBorrowRev = brev
            coverURLNil.removeAll(keepingCapacity: true)
        }
        let key = thumb ? "s|" + item.id : item.id
        if let hit = coverURLCache[key] { return hit }
        if coverURLNil.contains(key) { return nil }
        var r = computeCoverURL(for: item, thumb: thumb)
        // 同一张图只许给一部片（渲染层最后一道闸）。
        //
        // 上面几条借图的路各有各的判据：按番号借、按片名借、按官图场景借，
        // 它们只会问「我拿到没有」，从来不管「这张是不是已经在给别的片用了」。
        // 片名撞词撞得狠的时候（同一个演员、同一句宣传语、同一场的几张图），
        // 结果是屏幕上好几张卡长得一模一样 —— 用户截图里那四张就是。
        // 到了这里已经是最终要显示的那一个地址，在这儿锁一次：
        // 同一部片的不同版本共用（发片家同一部片的 4K / 1080 就是同一张原图），
        // 不同片来要就给 nil，让那张卡走自己的兜底，宁可空着也不贴错。
        if let u = r, !coverLeaseOK(u, for: item) { r = nil }
        if let r { coverURLCache[key] = r } else { coverURLNil.insert(key) }
        return r
    }

    /// 站上的封面路径换成小图路径：/eu/abc.jpg -> /eu/abc_s.jpg。
    /// 只动自家站的相对路径，外链（jdbstatic 那种）原样走。
    private static func thumbed(_ raw: URL) -> URL {
        let path = raw.path
        guard path.hasSuffix(".jpg"), !path.hasSuffix("_s.jpg") else { return raw }
        guard var comps = URLComponents(url: raw, resolvingAgainstBaseURL: false) else { return raw }
        comps.path = String(path.dropLast(4)) + "_s.jpg"
        return comps.url ?? raw
    }

    private func computeCoverURL(for item: VideoItem, thumb: Bool = false) -> URL? {
        // 官网那张图先换到咱们自己的镜像站再往下走：
        // 官网 CDN（cdn.vixen.com 那几家）在用户网络里连不上，直连就是整面墙空白。
        guard let raw = computeCoverURLRaw(for: item, thumb: thumb) else { return nil }
        return CoverMirror.mapIfNeeded(raw, thumb: thumb)
    }

    private func computeCoverURLRaw(for item: VideoItem, thumb: Bool = false) -> URL? {
        // Vixen Group 八个系列：封面用官网那张（用户要的「正规官图」）。
        // 只认官网核过的场景，没核过的不硬凑 —— 凑一张别片的图比没图更糟。
        // 用官网那张**横版**原图（1256×704）：用户要的就是「封面跟官网一致、规格也一致」。
        // 老总账没有 wide 字段时 displayCover 自动退回竖版，不会整条没图。
        // 八个系列：封面用官网那张**竖版**主图（640×724）。
        // 为什么不是横版 1256×704：卡片是竖框（欧美区、片墙都是竖卡），
        // 官网竖版图跟卡框同一个比例（0.884），整张铺进去、不裁不变形；
        // 以前这里取横版，竖框里塞横图，要么上下砍掉大半、要么缩成中间一小块 ——
        // 用户说的「封面歪 / 大小不一 / 显示错误」就是这条。
        // 横版那张仍原样留着：官网新片那一排、详情页大图用它（VGScene.displayCover）。
        // 4.357/407：这里不再看 `packCoverBlocked`。
        // 那个集合是「同一场只让一张卡用官图」用的，可它按全库算，
        // 显示层按区去重后留下的那一张经常不在集合里 —— 结果就是整区卡片空着。
        // 现在显示层已经保证「同一场只留一张卡」（dedupeSameScene），重复官图不会出现，
        // 这一道拦反而不让图出来，直接去掉。
        if let scene = item.vixenScene, !scene.cover.isEmpty,
           Self.sceneCoverTrusted(item, scene), let u = URL(string: scene.cover) {
            return u
        }
        if let scene = item.vixenScene, !scene.displayCover.isEmpty,
           Self.sceneCoverTrusted(item, scene), let u = URL(string: scene.displayCover) {
            return u
        }
        if item.source == "local" {
            // 本地视频先认自己抽出来的那帧；没抽到（或文件被删了）就走公开站兜底
            // 注意：别在这里直接 fileExists —— 列表里每张卡每帧都会问一次，一千多张就是每帧上千次系统调用
            if !item.coverPath.isEmpty, localCoverExistsCached(item.coverPath) {
                return URL(fileURLWithPath: item.coverPath)
            }
            return CoverStore.shared.cover(for: item)
        }
        // 115 扫进来的条目（115 库 / 欧美TVB 中文合集 / 卡卡 / Lada·LTX 合集）本身没封面：
        // 先在站上片单里按 **pickcode** 对同一部那张 —— 对上了当场就有图，
        // 不用等公开站猜、也不用等到画占位卡。这是「那几格九成空白」最直接的一刀。
        if item.coverPath.isEmpty, let hit = pickCover(id: item.id, thumb: thumb) {
            return hit
        }
        // 同一个番号在片单里另有「有封面的那一份」（最常见的：115 里 4K 中文合集那份
        // 和站上片单那份是同一部片，只是 pickcode 不同）—— 按番号把图借过来。
        // 这一条救的是「番号认得对、封面却空白」的那一大片。
        if item.coverPath.isEmpty, let hit = codeCover(for: item, thumb: thumb) {
            return hit
        }
        // 欧美TVB / Melissa Stratton / Jessi Rae 这几格：封面优先用 XXXClub 片墙上那张。
        // 这些区放的就是片墙那批片下完进 115 之后的样子，两边用同一张原图才不割裂；
        // 片墙上没有这部（或者它也没图）就走下面的老路，不硬凑。
        if Self.wantsXxxClubCover(item), let borrowed = Self.xxxClubCover(item) {
            return borrowed
        }
        // 「欧美TVB 中文合集」/「卡卡」这两格不走上一条（怕借错片），
        // 但完全不借就九成空白。这里只开最硬的那一条：厂牌 + 日期 + 片名
        // 三样全对上才借，对不上照旧留占位 —— 宁可少一张，不贴错一张。
        if (item.tags.contains(VideoItem.eutvbPackTag) || item.tags.contains(VideoItem.kakaTag)),
           let raw = XxxClub.shared.coverStrict(title: item.title,
                                                studio: item.studio,
                                                date: item.date),
           raw.lowercased().hasPrefix("http"),
           let u = URL(string: raw) {
            return u
        }
        // 硬口径借不到（那两格装的多是 2015~2020 的老片，片墙上是这两年的新片，
        // 厂牌 + 日期全对上几乎不可能）就退一步：只按片名借。
        // `coverIfCached` 那套要「至少撞上三个词、相似度过线」才给，宁缺勿错。
        //
        // 注意这里必须是 `coverIfCached`（只查表）：`cover` 是模糊搜索，单片约 26ms，
        // 一屏一百多张就是几秒主线程 —— 4.328/377 之前「进去就卡死」就是它。
        if (item.tags.contains(VideoItem.eutvbPackTag) || item.tags.contains(VideoItem.kakaTag)
            || item.tags.contains(VideoItem.packTag)),
           let raw = XxxClub.shared.coverIfCached(title: item.title,
                                                  studio: item.studio,
                                                  date: item.date),
           raw.lowercased().hasPrefix("http"),
           let u = URL(string: raw) {
            return CoverMirror.mapIfNeeded(u, thumb: thumb)
        }
        // 日本带番号的那批：官方大图到手就用本机这张（600×900、没水印），
        // 站上那份 360×540 的缩略图 / 二手站拼图只在还没补到的时候顶一下。
        // 补到以后不用重装、不用手动刷新，CoverStore 一发变更这里就换过来。
        if CoverStore.prefersVendorPoster(item),
           let vendor = CoverStore.shared.officialCover(for: item) {
            return vendor
        }
        // 站上自带的封面优先，别拿外站图把 javdb 原图顶掉。
        // 自家站的相对路径（/eu/ /jdb/ /msv/ /cnph/）改从图床取：路径一模一样、只换域名。
        // 主站那台机房对外拿静态图会被回落成首页（拿回来是一段 HTML，解不出图 = 满屏黑卡），
        // 图床这一台是单独放的，实测 image/jpeg 正常。
        if item.coverPath.hasPrefix("/"),
           let hosted = URL(string: Self.coverHost + item.coverPath) {
            return Self.withCoverRev(thumb ? Self.thumbed(hosted) : hosted)
        }
        if let raw = VaultAPI.absolute(item.coverPath, base: base) {
            // 外链封面（磁力站搬来的那张）：原样读。那是别人的 CDN，随手加参数有可能被拒。
            if item.coverPath.lowercased().hasPrefix("http") { return raw }
            let u = thumb && item.coverPath.hasPrefix("/") ? Self.thumbed(raw) : raw
            return Self.withCoverRev(u)
        }
        // 到这儿官图、站上封面、外链都试过了，手上还是什么都没有 —— 最后才拿**视频自己的画面**那一帧垫着。
        //
        // ⚠️ 4.355/405：这一段原来排在「官方大图」前面，一旦抽到帧就**永久压住**后来补到的官图。
        // 用户那批 LTXDA 合集在镜像上已经有 720×980 的真官图（100KB 以上、干净无字），
        // 屏幕上却还是视频水印帧/信息卡，根子就是这个顺序。
        // 现在只给**认不出番号**的条目用：有番号的日本片，宁可显示整齐的占位卡，
        // 也不把一张带压制组水印的画面当封面（那种图还带着 "489155"、"St698bs Com@..." 这类字）。
        if item.coverPath.isEmpty,
           !CoverStore.prefersVendorPoster(item),
           let f = CloudFrameCover.existing(item.id) {
            return f
        }
        // 生来没图的（115 库整批、本地没抽到帧）：走免账号兜底
        if let fallback = CoverStore.shared.cover(for: item) {
            return fallback
        }
        guard let raw = VaultAPI.absolute(item.coverPath, base: base) else { return nil }
        return Self.withCoverRev(raw)
    }

    /// 一张封面图只归一部片（渲染层）。
    /// 键是最终要显示的地址（小图/原图算两个地址，但同一个主人，互不影响）。
    private var coverURLLease: [String: String] = [:]

    private func coverLeaseOK(_ url: URL, for item: VideoItem) -> Bool {
        let u = url.absoluteString.lowercased()
        guard u.hasPrefix("http") else { return true }
        var owner = SophiaVault.dedupKey(item)
        if owner.isEmpty { owner = item.identityKey }
        if owner.isEmpty { owner = item.id }
        guard !owner.isEmpty else { return true }
        if let cur = coverURLLease[u] { return cur == owner }
        if coverURLLease.count > 30_000 { coverURLLease.removeAll(keepingCapacity: true) }
        coverURLLease[u] = owner
        return true
    }

    /// 哪些格子去 XXXClub 片墙借封面：欧美片全算——欧美大厂、欧美TVB、欧美 4K，
    /// 以及 Melissa Stratton / Jessi Rae 这两格（她们本来就是从欧美片里挑出来的）。
    /// 片墙上没这部就借不到，照自己的老路兜底，不会硬凑一张别片的图。
    /// 「卡卡欧美中文字幕」按 115 目录收，不掺和。
    ///
    /// 2026-11-25：「欧美TVB 中文合集」也不借了。
    /// 那一格裝的是 2015~2020 年的老片，片墙上全是最近两年的新片，
    /// 借图那条路是按片名相似度 + 词对撞的，老片名跟新片名撞上几个词就借回来一张
    /// ——用户看到的就是「好多封面都是错的，还几张卡用同一张图」。
    /// 宁可留一张品牌占位卡，也不把 B 片的图贴到 A 片上。
    private static func wantsXxxClubCover(_ item: VideoItem) -> Bool {
        if item.tags.contains(VideoItem.kakaTag) { return false }
        if item.tags.contains(VideoItem.eutvbPackTag) { return false }
        return item.isWesternContent
    }

    /// 去 XXXClub 片墙上借同一部片的封面（只认外链原图，别的形态当作没借到）
    ///
    /// 4.328/377：改走 `coverIfCached`——卡片渲染时只能查表。
    /// 以前这里是模糊搜索，一屏 132 张 115 卡就卡 3.5 秒（自检实测）。
    /// 真正的搜索交给预热（`warmBorrow`），算完发进度号，卡片自己换图。
    private static func xxxClubCover(_ item: VideoItem) -> URL? {
        guard let raw = XxxClub.shared.coverIfCached(title: item.title,
                                                    studio: item.studio,
                                                    date: item.date),
              raw.lowercased().hasPrefix("http"),
              let u = URL(string: raw) else { return nil }
        return u
    }

    /// 设置页「关于」里那一行：欧美区有多少条真能从片墙借到封面。
    /// 「封面还是原来的样子」这种问题，看这两个数就能分清是根本没命中，
    /// 还是命中了但图没刷过来——不用再靠猜。
    var coverBorrowSummary: String {
        var hit = 0
        var miss = 0
        // 这一条是用户主动点开才跑的统计，不在渲染路径上，所以照旧走真实搜索
        // （`coverIfCached` 只反映预热跑到哪儿，会统计成「借到 0 张」，误导）。
        for it in items where Self.wantsXxxClubCover(it) {
            if XxxClub.shared.cover(title: it.title, studio: it.studio, date: it.date) != nil {
                hit += 1
            } else {
                miss += 1
            }
        }
        guard hit + miss > 0 else { return "库里没有欧美片" }
        return "借到 \(hit) 张 · 没借到 \(miss) 张"
    }

    /// 「欧美TVB 中文合集」这一格的封面诊断（设置页点开才算，不在渲染路径上）。
    ///
    /// 一行三个数就能分清问题卡在哪：
    ///   · 对上官网 0 → 片名认不出厂牌 / 日期，官图这条路根本没走通
    ///   · 对上官网很多、官图地址少 → 总账里那几场本身没图
    ///   · 都有却还空着 → 图取不回来（图床/网络），不是匹配的事
    var packCoverSummary: String {
        let pack = items.filter { $0.tags.contains(VideoItem.eutvbPackTag) }
        guard !pack.isEmpty else { return "中文合集：还没有片（115 库里那个目录扫到就会进来）" }
        var scene = 0
        var hasURL = 0
        for it in pack {
            guard let s = it.vixenScene else { continue }
            scene += 1
            if !s.cover.isEmpty || !s.displayCover.isEmpty { hasURL += 1 }
        }
        return "中文合集 \(pack.count) 部 · 对上官网 \(scene) 部 · 有官图 \(hasURL) 部"
    }

    /// 这一区里「对不上官网」的片名举三条。
    ///
    /// 「封面还是不显示」这问题折腾了两轮，都是靠猜片名格式。把认不出的真名直接摆在屏上、
    /// 带一键复制，用户贴一次就能定位到底是没厂牌、日期格式怪、还是总账里就没这场。
    var packCoverMissSamples: [String] {
        var out: [String] = []
        for it in items where it.tags.contains(VideoItem.eutvbPackTag) {
            guard it.vixenScene == nil else { continue }
            let n = it.fileName.isEmpty ? it.title : it.fileName
            if !n.isEmpty, !out.contains(n) { out.append(n) }
            if out.count >= 3 { break }
        }
        return out
    }

    /// 带一个版本参数：补过图的地址跟旧地址不是同一个键，
    /// 免得 CDN 上那份「图还没传上去时留下的空页面」被一直交回来
    private static func withCoverRev(_ raw: URL) -> URL {
        guard var comps = URLComponents(url: raw, resolvingAgainstBaseURL: false) else { return raw }
        var qs = comps.queryItems ?? []
        qs.removeAll { $0.name == "v" }
        qs.append(URLQueryItem(name: "v", value: Defaults.coverRev))
        comps.queryItems = qs
        return comps.url ?? raw
    }

    func playURL(for item: VideoItem) -> URL? {
        if item.source == "local" {
            return URL(fileURLWithPath: item.playPath)
        }
        guard item.isNativePlayable else { return nil }
        return VaultAPI.absolute(item.playPath, base: base)
    }

    // MARK: - 筛选

    func invalidateFilter() {
        filterDirty = true
    }

    /// 截帧补上来一张：封面 URL 那层缓存整批作废，让卡片换成新图。
    /// 只在真的截到新图时调（一次启动最多几条到几十条），不会一直重算。
    /// 后台补到一张新图（115 截帧 / 补图队列）就要把封面地址缓存作废一次。
    ///
    /// 但截帧是一张一张回来的：一张就是「清空全表 + 通知整屏重算」，
    /// 一屏一百多张卡跟着抖一百多次，滑起来自然一顿一顿。
    /// 这里合并成「攒一小会儿、一次性刷」，一批新图一起上来，界面只重画一次。
    private var coverRefreshWork: DispatchWorkItem?

    func refreshCoverCache() {
        coverRefreshWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.coverURLCache.removeAll(keepingCapacity: true)
            self.coverURLNil.removeAll(keepingCapacity: true)
            self.coverURLRev = -1
            self.objectWillChange.send()
        }
        coverRefreshWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: w)
    }

    /// 搜索词去抖。停手 0.22 秒之后才把关键词交给筛选；
    /// 清空则当场生效（点那个小叉、或者切专区时不该还等半秒）。
    private func scheduleQueryApply() {
        queryDebounce?.cancel()
        let target = query
        if target.isEmpty {
            missavSearchTask?.cancel()
            missavSearching = false
            missavHitQuery = ""
            if !missavHits.isEmpty { missavHits = [] }
            if appliedQuery != target {
                invalidateFilter()
                appliedQuery = target
            }
            return
        }
        if appliedQuery == target { return }
        queryDebounce = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 220_000_000)
            guard !Task.isCancelled, let self else { return }
            guard self.appliedQuery != target else { return }
            self.invalidateFilter()
            self.appliedQuery = target
            // MissAV 专区：停手之后就顺带让站上现搜一遍，把本地没有的老片补出来
            self.kickMissavSearch(target)
        }
    }

    /// 主屏当前要铺出来的那批片。带缓存：内容没变就直接返回上一次算好的。
    var visibleList: [VideoItem] {
        filtered()
    }

    func filtered() -> [VideoItem] {
        NVTrace.step("列表·取缓存")
        let sig = filterSignature()
        if !filterDirty {
            if let hit = filterCacheDict[sig] {
                filterCache = hit
                return hit
            }
            return filterCache
        }
        let list = computeFiltered()
        filterCache = list
        // 缓存留 40 份：14 个专区 × 画质/厂牌几种组合，以前只留 10 份，
        // 翻两下就被清空 —— 切回去又得整库重筛一遍，这就是「切回来还是卡」。
        if filterCacheDict.count >= 40 { filterCacheDict.removeAll(keepingCapacity: true) }
        filterCacheDict[sig] = list
        // 签名便宜，用来判断主屏要不要重新排队补封面
        listSignature = "\(section.rawValue)|\(category.rawValue)|\(quality.rawValue)|\(studio)|\(actress)|\(appliedQuery.count)|\(list.count)"
        filterDirty = false
        return list
    }

    private func computeFiltered() -> [VideoItem] {
        // 分段计时（只给自检看）：切一个区到底贵在哪一步，别再靠猜
        var tLast = CFAbsoluteTimeGetCurrent()
        func mark(_ k: String) {
            let now = CFAbsoluteTimeGetCurrent()
            NVPerf.add(k, (now - tLast) * 1000)
            tLast = now
        }
        defer { mark("其它") }

        // 本地片单 + MissAV 站内现搜出来的那批。
        // 现搜的条目不写进 items（那会污染缓存、统计和去重），只在这一条计算里合并：
        // 搜索时能出来、点开能播（它带着片源页路径，走的还是 missav 取流链）。
        var pool = items
        if section == .home, !missavHits.isEmpty {
            let known = Set(items.map { JavCode.matchKey($0.code) })
            let extra = missavHits.filter {
                let k = JavCode.matchKey($0.code)
                return !k.isEmpty && !known.contains(k)
            }
            if !extra.isEmpty { pool = extra + items }
        }
        var list: [VideoItem]

        switch section {
        case .home:
            // 归属预先算成位图（后台预热），这里只做一次位与
            list = pool.filter { $0.inZone(category, favorites: favorites) }
        case .favorite:
            list = favoriteItems()
        case .history:
            let ids = history.sorted { $0.value.updated > $1.value.updated }.map { $0.key }
            // 别用 uniqueKeysWithValues：主库要是有两条 id 撞上，那一下是直接崩，不是少显示一条
            var map: [String: VideoItem] = [:]
            map.reserveCapacity(items.count)
            for it in items where map[it.id] == nil { map[it.id] = it }
            list = ids.compactMap { map[$0] }
        case .rank:
            list = items.sorted { $0.date > $1.date }
        case .local:
            // 本地库那一页自己算（占用、缺口、排序都在 LocalVaultView 里），
            // 这里只保证「有多少部」这个数对得上。
            list = localItems.sorted { $0.date > $1.date }
        }
        mark("分区筛选")

        // 移除名单：主屏各专区、新片榜、历史、收藏，连「站内现搜出来的那批」一起过一遍。
        // 以前只在 rebuild() 里过，而 missavHits 是算这一层时才并进 pool 的 ——
        // 于是刚删掉的片搜一下、或者专区刚刷到它，又原样冒出来了。
        // 本地库那一页不过滤：那一页本来就是用来管理片子（看占用、删文件）的。
        if section != .local, !hiddenKeys.isEmpty || !CloudLibrary.shared.removed.isEmpty {
            pool.removeAll { isHiddenEverywhere($0) }
            list.removeAll { isHiddenEverywhere($0) }
        }

        let raw = appliedQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        // 搜番号 = 硬条件：番号对得上就直接在全库里捞，不再先在「当前分区」里筛一遍。
        // 以前是在当前分区的结果上再过滤，于是同一部片在 LTX 区搜不到落在 4K 区的那份，
        // 在 Lada 区也搜不到 115 里那份——「番号对了却搜不出来」就是这么来的。
        var codeHit = false
        if !raw.isEmpty {
            if section == .home, let key = JavCode.queryCode(raw) {
                let hits = pool.filter { JavCode.matchKey($0.code) == key }
                if !hits.isEmpty {
                    list = hits.sorted { a, b in
                        let ua = (a.res.uppercased().contains("4K") || a.playPath.contains("/4k/")) ? 0 : 1
                        let ub = (b.res.uppercased().contains("4K") || b.playPath.contains("/4k/")) ? 0 : 1
                        if ua != ub { return ua < ub }
                        if a.date != b.date { return a.date > b.date }
                        return a.title < b.title
                    }
                    // 站上现搜出来的那条（本地片单里没有的）排最前：
                    // 用户是拿番号现查的，第一眼就该看到「站上有这部」
                    if !missavHits.isEmpty {
                        let ids = Set(missavHits.map { $0.id })
                        list = list.filter { ids.contains($0.id) } + list.filter { !ids.contains($0.id) }
                    }
                    codeHit = true
                }
            }
            if !codeHit {
                list = list.filter { matches($0, query: raw) }
                // 全库前缀兜底：只打了半个番号（SSIS-0），或者这部片落在别的分区
                if list.isEmpty, section == .home, let key = JavCode.queryCode(raw) {
                    list = pool.filter { JavCode.matchKey($0.code).hasPrefix(key) }
                }
            }
        }

        // 画质、厂牌筛选跟网页主屏的筛选条一致；历史里不筛，避免看完的片子被藏掉。
        // 收藏页也不筛：用户亲手点了心形，就不该因为筛选条还停在别的档位而看不见。
        // 番号硬命中的那次不筛画质——库里只剩 4K 一份时，筛着 1080P 就又把它藏没了。
        if section != .history, section != .favorite, !codeHit {
            list = list.filter { quality.matches($0) }
            if section == .home
                && (category == .western || category == .eutvb || category == .eutvbPack)
                && !studio.isEmpty {
                // 欧美TVB 的厂牌跟这一区的门槛同一套（只看片名自己说的身份），
                // 不然筛选条点进去会蹦出「区里有、但这条不算这家」的片。
                // 中文合集那一格是整块目录收的，片名写法不统一，按宽松的厂牌认。
                if category == .eutvb {
                    list = list.filter { $0.strictStudio == studio }
                } else {
                    list = list.filter { $0.studio == studio }
                }
            }
            if section == .home && !actress.isEmpty {
                list = list.filter { $0.actressAll.contains(actress) || $0.actress == actress }
            }
        }

        mark("画质厂牌筛")

        // 卡卡欧美中文字幕：按发行/上架日期 新 → 旧，最新的顶在最左边
        if section == .home && category == .kakaSub {
            list = sortedNewerFirst(list)
        }

        // 女优专区（Melissa / Jessi）：4K 排前面，其余按日期
        if section == .home && (category == .melissa || category == .jessi) {
            // 比较器里别现算：一次排序几万次比较，每次都 uppercased() + 拼一遍字符串，
            // A10X 上光这一步就能顿半秒。先把「是不是 4K」「日期键」算好，比较只做整数比。
            var uhd: [String: Bool] = [:]
            var dk: [String: Int] = [:]
            for it in list where dk[it.id] == nil {
                uhd[it.id] = it.res.uppercased().contains("4K")
                dk[it.id] = Self.dateKey(it.date)
            }
            list.sort { a, b in
                let ua = (uhd[a.id] ?? false) ? 0 : 1
                let ub = (uhd[b.id] ?? false) ? 0 : 1
                if ua != ub { return ua < ub }
                let ka = dk[a.id] ?? 0
                let kb = dk[b.id] ?? 0
                if ka != kb { return ka > kb }
                return a.title < b.title
            }
        }

        // 欧美大厂 / 欧美TVB：
        //   · 没选厂牌时先按 8 家厂商的顺序归堆（Blacked、Tushy、Vixen… 不混着铺）
        //   · 每一家自己的专区里，一律按发行/上架日期 新 → 旧 从左到右排
        // 以前欧美大厂那格是站上原顺序，翻半天找不到新片；欧美TVB 排过，但没管选中厂牌之后。
        if section == .home
            && (category == .western || category == .eutvb || category == .eutvbPack) {
            // 整区一条时间轴：一律按厂商发行日期 新 → 旧。
            // 以前没选厂牌时是先按 8 家归堆、堆内再按日期，翻起来像八条互不相干的时间线；
            // 现在就是一条：最新那部不管哪家都在最前面。选中某一家时自然是这家自己的时间轴。
            if studio.isEmpty {
                // 日期键先算一遍：一次排序几万次比较，每次都去扫日期字符串太亏。
                // 同一天的两部按厂牌顺序兜底，再按片名，保证每次打开顺序都一模一样。
                var rank: [String: Int] = [:]
                for (i, name) in VideoItem.studios.enumerated() { rank[name] = i }
                var st: [String: String] = [:]
                var dk: [String: Int] = [:]
                for it in list where dk[it.id] == nil {
                    st[it.id] = it.studio
                    dk[it.id] = Self.dateKey(Self.releaseDate(it))
                }
                list.sort { a, b in
                    let ka = dk[a.id] ?? 0
                    let kb = dk[b.id] ?? 0
                    if ka != kb { return ka > kb }
                    let ia = rank[st[a.id] ?? ""] ?? 99
                    let ib = rank[st[b.id] ?? ""] ?? 99
                    if ia != ib { return ia < ib }
                    return a.title < b.title
                }
            } else {
                // 选中了某一家（那就是这家厂商的专区）：按日期新→旧
                list = sortedNewerFirst(list)
            }
        }

        // MissAV 无码破解区：整区按发行日期 新 → 旧。
        // 片单本身来自 missav 站「无码流出」板块（每条都带 /cn/<番号>-uncensored-leak），
        // 所以这里跟欧美区一样按日期倒序就对了；具体排序放在去重之后做，
        // 免得「刚抓来的那几页硬顶到最前」把老片压在中间。

        // 所有专区统一去重：同一部片从站上、115 库、javdb、missav 各进来一份，
        // 在同一个专区里只留一条，别一样的东西铺两遍
        //
        // 「卡卡欧美中文字幕」例外：这一格就是 115 里那个文件夹的镜像，
        // 网盘里有几条就铺几张卡。以前这里照样按「厂牌 + 日期 + 词表」合并，
        // 44 条进来只剩 41 条 —— 扫盘、入库都对，卡在最后这一步。
        mark("排序")
        if section == .home && category == .kakaSub {
            UserDefaults.standard.set(list.count, forKey: CloudLibrary.kakaShownKey)
        } else {
            list = dedupe(list)
            // 欧美TVB / 欧美TVB 中文合集：再按「官网同一场」合并一次。
            // 同一部片存了 4K / 1080 / 中字几份时，以前会铺成几张卡，
            // 而官图只让其中一张用（`packCoverBlocked`），其余几张永远是空的 ——
            // 用户看到的「这个区好多封面不显示」，有一半就是这么来的。
            // 现在同一场只留一张卡（画质高的那份），其余文件还在 115 里，只是不再重复占位。
            if section == .home && (category == .eutvb || category == .eutvbPack) {
                list = dedupeSameScene(list)
            }
            // 欧美TVB 再来一道「同一部片只留一张卡」。
            //
            // 这一格按 115 目录收片：周更落地目录（2026欧美TVB4K合集）里落下来的那份，
            // 和区里原有的同一部片常常是两套文件名（一个带厂牌日期、一个只有人名），
            // 上面两套去重都认不出来，于是并排铺两张卡。
            // 用户的口径是「只进这一区里没有的片子」——同一部片已经有卡了，
            // 新下来的那份就只是多一个版本，不该再多一张卡。
            if section == .home && category == .eutvb {
                list = dedupeZoneFilms(list)
            }
        }
        mark("去重")

        // MissAV 无码破解区：去重之后统一按发行日期 新 → 旧
        if section == .home && category == .missav {
            list = Self.sortedByRelease(list, feedOrder: missavFeedOrder)
        }
        return list
    }

    /// 一条搜索词能不能命中这部片。
    ///
    /// 两路都试：
    ///   · 原文包含（片名、番号、标签、女优、片源分类）
    ///   · 抹掉分隔符后再比一次 —— 日本片名里夹着全角空格、连字符，
    ///     输「SSIS 001」也要能对上「SSIS-001」
    /// 多个词时要求全部命中，顺序无关。
    /// 带缓存的版本：那串「可搜索的字」每条只拼一次，之后按键就只做 contains。
    private func matches(_ item: VideoItem, query: String) -> Bool {
        let cached = searchHay(item)
        let tokens = query.lowercased()
            .split(whereSeparator: { $0.isWhitespace || $0 == "-" || $0 == "_" || $0 == "/" })
            .map(String.init)
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return true }
        return tokens.allSatisfy { t in
            if cached.hay.contains(t) { return true }
            let ft = t.filter { $0.isLetter || $0.isNumber }
            return !ft.isEmpty && cached.flat.contains(ft)
        }
    }

    private func searchHay(_ item: VideoItem) -> SearchHay {
        if let hit = searchHayCache[item.id] { return hit }
        var hay = item.title.lowercased() + " " + item.code.lowercased()
        hay += " " + item.label.lowercased() + " " + item.fileName.lowercased()
        hay += " " + item.actress.lowercased() + " " + item.tags.joined(separator: " ").lowercased()
        hay += " " + item.actressAll.joined(separator: " ").lowercased()
        if !item.code.isEmpty { hay += " " + JavCode.matchKey(item.code).lowercased() }
        let made = SearchHay(hay: hay, flat: hay.filter { $0.isLetter || $0.isNumber })
        // 片单一般一万条以内，一条两百来个字符，整体几 MB 封顶；
        // 真超了就整体丢掉重来，绝不无限涨
        if searchHayCache.count > 14_000 { searchHayCache.removeAll(keepingCapacity: true) }
        searchHayCache[item.id] = made
        return made
    }

    /// 同一部片只留一条，留画质最高、体积最大、有封面的那条；
    /// 判不出身份的（identityKey 是空串）一律原样留着，绝不乱并。
    /// 欧美TVB / 中文合集专用：同一「官网场景」只留一张卡。
    ///
    /// 为什么单独一层：这两格是按 115 目录收的，同一部片常存着 4K / 1080 / 中字几份。
    /// `dedupeWestern` 靠「厂牌 + 日期 + 词表」，片名被字幕组改过就认不出来，于是铺成几张卡；
    /// 而官图只让其中一张用（`packCoverBlocked`），其余几张永远是空的。
    /// 这里能对上官网场景的按场景 id 归并；对不上的退回「厂牌 + 日期 + 清洗后的词表」，
    /// 仍然认不准的一律不并 —— 宁可多一张，也不把两部不同的片合成一部。
    private func dedupeSameScene(_ list: [VideoItem]) -> [VideoItem] {
        guard list.count > 1 else { return list }
        var pos: [String: Int] = [:]
        var out: [VideoItem] = []
        out.reserveCapacity(list.count)
        for it in list {
            var key = ""
            if let s = it.vixenScene, !s.id.isEmpty {
                key = "s|" + s.id
            } else {
                let info = WesternScene.info(it.displayTitle)
                if let d = info.date, !d.isEmpty, info.words.count >= 2 {
                    let brand = info.brand.isEmpty ? it.studio.lowercased() : info.brand
                    let words = info.words.sorted().prefix(8).joined(separator: "+")
                    key = "w|" + brand + "|" + d + "|" + words
                }
            }
            if key.isEmpty {
                out.append(it)
                continue
            }
            if let at = pos[key] {
                // 谁能留：先看「官图归属」——`resolvePackCoverOwners` 只让一张卡用官图，
                // 如果这里留了另一张，那张会被 block 成空卡（用户看到的「好多封面不显示」）。
                // 所以优先留 owner，再比画质/体积。
                let keepOld = packCoverBlocked.contains(out[at].id)
                let keepNew = packCoverBlocked.contains(it.id)
                if keepOld && !keepNew {
                    out[at] = it
                } else if keepOld == keepNew, Self.keepBetter(it, than: out[at]) {
                    out[at] = it
                }
            } else {
                pos[key] = out.count
                out.append(it)
            }
        }
        return out
    }

    /// 「同一部片」的键（欧美TVB 整区去重用）：有番号用番号，
    /// 没番号就把文件名洗干净（画质 / 编码 / 压制组 / 站点水印全抹掉）再比。
    /// 一律带缓存：一区几百上千张卡，每次切区都重算字符串太亏。
    private var zoneFilmKeyCache: [String: String] = [:]

    private func zoneFilmKey(_ it: VideoItem) -> String {
        if let k = zoneFilmKeyCache[it.id] { return k }
        let k = SophiaVault.nameKey(it)
        if zoneFilmKeyCache.count > 20_000 { zoneFilmKeyCache.removeAll(keepingCapacity: true) }
        zoneFilmKeyCache[it.id] = k
        return k
    }

    /// 同一部片留一张卡：画质高的、中字的、体积大的那份优先；
    /// 两样一样好时留**本来就在区里**的那张（周更目录下来的只是补缺）。
    private func keepZoneBetter(_ a: VideoItem, than b: VideoItem) -> Bool {
        if Self.keepBetter(a, than: b) { return true }
        if Self.keepBetter(b, than: a) { return false }
        let wa = a.tags.contains(VideoItem.weeklyTag)
        let wb = b.tags.contains(VideoItem.weeklyTag)
        if wa != wb { return !wa }
        return a.id < b.id
    }

    private func dedupeZoneFilms(_ list: [VideoItem]) -> [VideoItem] {
        guard list.count > 1 else { return list }
        var pos: [String: Int] = [:]
        pos.reserveCapacity(list.count)
        var out: [VideoItem] = []
        out.reserveCapacity(list.count)
        for it in list {
            let k = zoneFilmKey(it)
            guard !k.isEmpty else { out.append(it); continue }
            if let at = pos[k] {
                if keepZoneBetter(it, than: out[at]) { out[at] = it }
            } else {
                pos[k] = out.count
                out.append(it)
            }
        }
        return out
    }

    private func dedupe(_ list: [VideoItem]) -> [VideoItem] {
        // 分段计时留在这儿：去重是整个切区里最贵的一步，但它里外两套规则
        // （按番号认同一部 / 欧美片按片名认同一部），慢的时候得知道是哪一套。
        NVTrace.step("列表·去重·身份")
        let t0 = CFAbsoluteTimeGetCurrent()
        let byIdentity = dedupeByIdentity(list)
        NVPerf.add("去重·身份", (CFAbsoluteTimeGetCurrent() - t0) * 1000)
        NVTrace.step("列表·去重·欧美")
        let t1 = CFAbsoluteTimeGetCurrent()
        let out = dedupeWestern(byIdentity)
        NVPerf.add("去重·欧美", (CFAbsoluteTimeGetCurrent() - t1) * 1000)
        return out
    }

    private func dedupeByIdentity(_ list: [VideoItem]) -> [VideoItem] {
        guard list.count > 1 else { return list }
        // 4.328/377：冷启动降级。
        //
        // `identityKey` 要「认番号 + 规范化片名」，一条不便宜；三千条一次性算
        // 就是自检里那条「去重·身份 2448ms」。而这段是**压在主线程上**的
        // —— 「进去就点不动」有一半是它。
        //
        // 预热（VideoItem.warmFactsInBackground）会把 identity 全算好塞进缓存，
        // 但它得跑一两秒。这中间先用便宜钥匙（番号；没番号就按 id 各自保留）
        // 去重：同番号的多版本当场就并掉了，只有「欧美无番号同片」会暂时多几张，
        // 预热一完成立刻重算一次完整版（那时全是查缓存，几十毫秒）。
        let cold = !VideoItem.factsWarmed && list.count > 1200
        var out: [VideoItem] = []
        out.reserveCapacity(list.count)
        var pos: [String: Int] = [:]
        pos.reserveCapacity(list.count)
        for it in list {
            let k = cold ? Self.cheapDedupeKey(it) : it.identityKey
            if k.isEmpty {
                out.append(it)
                continue
            }
            if let at = pos[k] {
                if Self.keepBetter(it, than: out[at]) { out[at] = it }
            } else {
                pos[k] = out.count
                out.append(it)
            }
        }
        return out
    }

    /// 冷启动用的便宜去重钥匙：只用现成字段，不做任何解析。
    private static func cheapDedupeKey(_ it: VideoItem) -> String {
        let c = it.code.trimmingCharacters(in: .whitespacesAndNewlines)
        if !c.isEmpty { return "c|" + JavCode.matchKey(c) }
        return "i|" + it.id
    }

    /// 欧美片没有番号，同一部片 4K、1080P 各占一张卡（片名写法还不一样，
    /// 「blacked 26 10 05 …」和「Blacked · 2026.10.05 · …」认不出来）。
    /// 这里按「厂牌 + 片名里的发行日期 + 词表」再认一遍，同一部片只留画质最高的那条。
    /// 只在欧美片之间做：日本片有番号，走上面那条路就够了。
    private func dedupeWestern(_ list: [VideoItem]) -> [VideoItem] {
        guard list.count > 1 else { return list }
        let tSetup = CFAbsoluteTimeGetCurrent()

        var infos: [Int: WesternScene.Info] = [:]
        var groups: [String: [Int]] = [:]
        // 七大厂的片 + 115 里扫出来的欧美片（Brazzers / RickysRoom / 按日期命名那批）
        // 一起进去重；日本片有番号，走上面那条路就够了
        for (i, it) in list.enumerated() where westernLikeCached(it) {
            let info = westernInfoCached(it)
            infos[i] = info
            // 桶 = 厂牌（认不出就用 studio，再不行用第一个实词）+ 发行日期，
            // 组里再靠词表判（没日期就只能靠片名逐词对上，绝不乱并）
            groups[WesternScene.bucket(info, studio: it.studio), default: []].append(i)
        }
        NVPerf.add("去重·解析", (CFAbsoluteTimeGetCurrent() - tSetup) * 1000)
        guard groups.contains(where: { $0.value.count > 1 }) else { return list }

        var drop = Set<Int>()
        var coverFix: [Int: String] = [:]

        for (_, idxs) in groups where idxs.count > 1 {
            var clusters: [[Int]] = []
            for i in idxs {
                guard let a = infos[i] else { continue }
                var placed = false
                for ci in clusters.indices {
                    guard let b = infos[clusters[ci][0]] else { continue }
                    let dated = (a.date != nil && b.date != nil)
                    if WesternScene.same(a, b, dated: dated) {
                        clusters[ci].append(i)
                        placed = true
                        break
                    }
                }
                if !placed { clusters.append([i]) }
            }

            for c in clusters where c.count > 1 {
                var keep = c[0]
                for i in c.dropFirst() where Self.keepBetter(list[i], than: list[keep]) {
                    keep = i
                }
                for i in c where i != keep {
                    drop.insert(i)
                    // 留下的那条没封面就把被并掉那条的官方海报借过来，别让卡片变黑
                    if list[keep].coverPath.isEmpty, !list[i].coverPath.isEmpty {
                        coverFix[keep] = list[i].coverPath
                    }
                }
            }
        }

        guard !drop.isEmpty else { return list }
        return list.enumerated().compactMap { (i, it) -> VideoItem? in
            if drop.contains(i) { return nil }
            if let cover = coverFix[i], it.coverPath.isEmpty { return it.withCoverPath(cover) }
            return it
        }
    }

    /// 这条该不该按「欧美片」去重。
    ///
    /// 以前只看 `isWesternContent`（= 认得出七大厂 studio，或者带「欧美」标），
    /// 115 里扫出来的那批散片厂牌是小站（Familyxxx / FilthyMassage / JeshByJesh…），
    /// studio 是空的 → 整组被跳过，同一部片的 4K 和 1080P 就各占一张卡。
    /// 现在补一条：片名是「厂牌/日期 + 拉丁片名」的也算欧洲片，只要是拉丁片名、
    /// 没有中日文字符、也不是日式番号。日式番号那条正则挡在前面，不会把日本片卷进来。
    static func westernLike(_ it: VideoItem) -> Bool {
        if it.isWesternContent { return true }
        let t = it.displayTitle
        guard !WesternScene.hasCJK(t) else { return false }
        if WesternStudio.hasJapaneseCode(t) { return false }
        return WesternScene.isWestern(t)
    }

    /// 日期新 → 旧（欧美厂商专区用）。
    ///
    /// 站上日期是 `2024-03-29`，115 那批常常写成 `23 10 14`、`2023.10.14`，也有空的。
    /// 统一拍成 yyyymmdd 再比：两位年份补成 20xx，空日期当 0 沉到最后，
    /// 绝不能让没日期的片排在最前面冒充新片。
    /// 当前年份：只在启动时问一次 Calendar（「月份-日期」这种日期要拿它补年份）
    private static let currentYear: Int = Calendar.current.component(.year, from: Date())

    /// 按「发行日期 新 → 旧」整表排一次。
    /// 以前是把 dateKey 塞在比较器里现算——一次排序几万次比较，
    /// 每次都扫一遍日期字符串、四位日期还要问一次 Calendar（系统里最慢的调用之一）。
    /// 现在每条只算一次，之后比较全是整数。
    private func sortedNewerFirst(_ list: [VideoItem]) -> [VideoItem] {
        guard list.count > 1 else { return list }
        var keys: [String: Int] = [:]
        keys.reserveCapacity(list.count)
        for it in list where keys[it.id] == nil { keys[it.id] = dayKey(it) }
        return list.sorted { a, b in
            let ka = keys[a.id] ?? 0
            let kb = keys[b.id] ?? 0
            if ka != kb { return ka > kb }
            return a.title < b.title
        }
    }

    /// MissAV 无码破解区：按发行日期 新 → 旧。
    ///
    /// 这一区的片单全部来自 missav 站「无码流出」板块，每条都带发行日期，
    /// 所以整区能干净地按日期倒序铺。
    /// 同一天的两部（板块里很常见）按板块列表里谁在前（= 刚抓的那页优先），
    /// 最后按番号兜底——保证每次打开顺序都一模一样，不会抖。
    private static func sortedByRelease(_ list: [VideoItem], feedOrder: [String]) -> [VideoItem] {
        guard list.count > 1 else { return list }
        var rank: [String: Int] = [:]
        for (i, c) in feedOrder.enumerated() where rank[c] == nil { rank[c] = i }
        var keys: [String: Int] = [:]
        keys.reserveCapacity(list.count)
        for it in list where keys[it.id] == nil { keys[it.id] = dateKey(it.date) }
        return list.sorted { a, b in
            let ka = keys[a.id] ?? 0
            let kb = keys[b.id] ?? 0
            if ka != kb { return ka > kb }
            let ra = rank[FreeSource.norm(a.code)] ?? Int.max
            let rb = rank[FreeSource.norm(b.code)] ?? Int.max
            if ra != rb { return ra < rb }
            return a.code < b.code
        }
    }

    /// 这条片的「厂商发行日期」。
    ///
    /// 站上片单里的欧美片自带日期（`2024-03-29`）；从 115 扫进来的那批 date 是空的
    /// （扫盘阶段只认文件、不认日期），但厂商发布时文件名本身就带发行日
    /// （`Blacked.24.11.15.xxx.2160p`、`Tushy 2024-11-15 ...`）。
    /// 欧美区要按发行日期从新到旧铺，就得先把这些从片名里认回来，
    /// 否则一整屏 115 片全是 0 分日期、挤在最后按片名顺序糊一堆，看着就是乱的。
    /// `releaseDate` 的记忆化。
    ///
    /// 它是排序时的逐条调用：每条要跑四条日期正则 + 认厂牌前缀（`isSeriesItem`）。
    /// 欧美TVB 只有 460 条，排一次就是 460 × 四条正则 —— 自检里「排序 264ms」就是它。
    /// 片名 / 日期 / 文件名这三样没变就直接取上次那份。
    private static var releaseDateCache: [String: (stamp: String, value: String)] = [:]

    private static func releaseDate(_ it: VideoItem) -> String {
        let stamp = it.title + "|" + it.date + "|" + it.fileName
        if let hit = releaseDateCache[it.id], hit.stamp == stamp { return hit.value }
        let value = releaseDateUncached(it)
        if releaseDateCache.count > 20_000 { releaseDateCache.removeAll(keepingCapacity: true) }
        releaseDateCache[it.id] = (stamp, value)
        return value
    }

    private static func releaseDateUncached(_ it: VideoItem) -> String {
        let raw = it.date.trimmingCharacters(in: .whitespacesAndNewlines)
        // 先认片名 / 文件名里的日期。
        //
        // `it.date` 这个字段在好几条来源上装的根本不是发行日期：115 扫盘给的是入库那天、
        // 磁力站给的是「站上收录」那天。用户核过：卡片上写着 26 年 11 月，片子是 23 年的。
        // 片名里那个日期才是官网口径，所以它优先；片名里没有日期的，才用字段兜底。
        // 八个系列(Vixen Group)的片再往前一步:片名里的日期也不算数,一律以官网为准。
        // 用户点出来过:一场 2021-09-13 的 Deeper,重传的人把片名改写成 26 11 20,
        // 于是被当成「今天刚发」排到这一区最上面,点开一看是五年前的片。
        // 官网总账里那一场有真实发片日期,排序和显示都用它。
        if isSeriesItem(it), let d = it.vixenScene?.date, dateKey(d) > 0 { return d }
        if let d = dateFromName(it.displayTitle) { return d }
        if let d = dateFromName(it.fileName) { return d }
        if !raw.isEmpty, dateKey(raw) > 0 { return raw }
        return raw
    }

    /// 这条是不是 Vixen Group 那八个系列的片。
    /// 先看索引里带过来的核验结果(便宜),没有再看片名开头写得像不像 -- 只认开头,不扫全名,
    /// 免得演员名、片名里的词又撞出假系列来(以前 Kate Vixen 被算成 Vixen 就是这个坑)。
    private static func isSeriesItem(_ it: VideoItem) -> Bool {
        if !it.vgHint.isEmpty || !it.seriesHint.isEmpty { return true }
        for name in [it.displayTitle, it.fileName] where !name.isEmpty {
            if let s = MagnetParse.studioLeading(name), XxxClub.bigStudios.contains(s) { return true }
        }
        return false
    }

    /// 欧美片名里常见三种写法，按可靠性从高到低认：
    ///   1. 四位年：`2024-11-15` / `2024.11.15` / `2024_11_15` / `2024 11 15`
    ///   2. 两位年：`24.11.15` / `24-11-15`（那年补成 20xx）
    ///   3. 连写八位：`20241115`；连写六位：`241115`
    /// 月日都要落在真实范围内，`2160p`、`1080`、`x264` 这些数字不会被误认成日期。
    private static let dateRegexes: [NSRegularExpression] = {
        let pats = [
            "(?<![0-9])(20[0-9]{2})[-._ ](0?[1-9]|1[0-2])[-._ ](0?[1-9]|[12][0-9]|3[01])(?![0-9])",
            "(?<![0-9])(1[5-9]|2[0-9]|3[0-5])[-._ ](0?[1-9]|1[0-2])[-._ ](0?[1-9]|[12][0-9]|3[01])(?![0-9])",
            "(?<![0-9])(20[0-9]{2})(0[1-9]|1[0-2])(0[1-9]|[12][0-9]|3[01])(?![0-9])",
            "(?<![0-9])(1[5-9]|2[0-9]|3[0-5])(0[1-9]|1[0-2])(0[1-9]|[12][0-9]|3[01])(?![0-9])"
        ]
        return pats.compactMap { try? NSRegularExpression(pattern: $0) }
    }()

    private static func dateFromName(_ raw: String) -> String? {
        guard raw.count >= 6, !dateRegexes.isEmpty else { return nil }
        let ns = raw as NSString
        let full = NSRange(location: 0, length: ns.length)
        for (i, re) in dateRegexes.enumerated() {
            guard let m = re.firstMatch(in: raw, options: [], range: full),
                  m.numberOfRanges >= 4 else { continue }
            var y = Int(ns.substring(with: m.range(at: 1))) ?? 0
            let mo = Int(ns.substring(with: m.range(at: 2))) ?? 0
            let d = Int(ns.substring(with: m.range(at: 3))) ?? 0
            if y < 100 { y += 2000 }   // 两位年（24 / 241115 这种）补成 20xx
            guard y >= 1990, (1...12).contains(mo), (1...31).contains(d) else { continue }
            return String(format: "%04d-%02d-%02d", y, mo, d)
        }
        return nil
    }

    private static func dateKey(_ raw: String) -> Int {
        let digits = raw.filter { $0.isNumber }
        guard !digits.isEmpty else { return 0 }
        if digits.count >= 8 { return Int(digits.prefix(8)) ?? 0 }
        if digits.count == 6 { return Int("20" + digits) ?? 0 }
        // 只有「月日」四位的（11-21 这种）：按当年补成 8 位，
        // 不然周更新片会被当成 1121 排到 2024 年的片后面
        if digits.count == 4,
           let m = Int(digits.prefix(2)), let d = Int(digits.suffix(2)),
           (1...12).contains(m), (1...31).contains(d) {
            // 年份取一次就够，别在每次比较里都问一遍 Calendar
            return currentYear * 10000 + m * 100 + d
        }
        return Int(digits) ?? 0
    }

    /// 冲突时谁留下：画质最高 > 体积最大（同画质里码率高） > 有封面 > 能直接播。
    /// 欧美区那些 4K / 1080P 成对的重复卡，就是靠这条只留 4K 那份。
    private static func keepBetter(_ a: VideoItem, than b: VideoItem) -> Bool {
        // sample / 预告片段不是完整的片，永远让位给完整那份
        let sa = WesternScene.isSample(title: a.displayTitle)
        let sb = WesternScene.isSample(title: b.displayTitle)
        if sa != sb { return sb }
        // 中字能顶掉一档画质：4K 原版 vs 1080P 中字版，留中字那份。
        // 这套客户端只为看片，中文字幕比多那一档清晰度值钱；差两档以上才让位给画质。
        if a.hasBuiltInCNSub != b.hasBuiltInCNSub {
            let qa = a.qualityRank, qb = b.qualityRank
            if a.hasBuiltInCNSub {
                if qa + 1 >= qb { return true }
            } else if qb + 1 >= qa {
                return false
            }
            return a.hasBuiltInCNSub
        }
        if a.qualityRank != b.qualityRank { return a.qualityRank > b.qualityRank }
        if a.sizeBytes != b.sizeBytes { return a.sizeBytes > b.sizeBytes }
        if a.coverPath.isEmpty != b.coverPath.isEmpty { return !a.coverPath.isEmpty }
        if a.playPath.isEmpty != b.playPath.isEmpty { return !a.playPath.isEmpty }
        return false
    }

    /// 当前分类下不考虑画质/搜索，本来有多少部。
    /// 用来区分「这一类真没片」和「片在、只是被筛选/搜索滤掉了」——两种情况提示不能一样。
    var hasItemsInCategory: Bool {
        guard section == .home else { return false }
        return items.contains { category.matches($0, favorites: favorites) }
    }

    /// 筛选条里的大厂：固定七家，顺序跟网页一样
    /// 当前分类下出现最多的女优，给筛选条用
    var actressesInLibrary: [String] {
        guard section == .home else { return [] }
        var cnt: [String: Int] = [:]
        for it in items where category.matches(it, favorites: favorites) {
            for a in (it.actressAll.isEmpty ? [it.actress] : it.actressAll) where !a.isEmpty {
                cnt[a, default: 0] += 1
            }
        }
        return cnt.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            .prefix(24).map { $0.key }
    }

    var studiosInLibrary: [String] {
        // 欧美TVB 只收 4K 时，某一家厂只有 1080 的片就别在筛选条上占一格——
        // 否则点进去一片空白，看着像「这家没资源」。别的区（欧美大厂 / 4K）照旧按全库算。
        let only4K = section == .home && category == .eutvb
        // 欧美TVB 用 strictStudio：筛选条上出现的每一家，点进去必须真有片
        let strict = section == .home && category == .eutvb
        return VideoItem.studios.filter { name in
            items.contains { it in
                (strict ? it.strictStudio : it.studio) == name && (!only4K || it.is4KQuality)
            }
        }
    }

    var sectionTitle: String {
        switch section {
        case .home:    return category.title
        case .favorite: return "我的收藏"
        case .history: return "观看历史"
        case .rank:    return "新片榜"
        case .local:   return "本地库"
        }
    }

    /// 每个专区有多少部。
    ///
    /// ⚠️ 这个数字以前是**每次调用都全库 filter 一遍**。分类选择面板一屏要画 25 个专区，
    /// 每画一次就是 25 × 三千多条 = 十万次匹配 —— 用户点「切换」那一下卡成不动，
    /// 主要就是这儿。现在按专区缓存一份，片子/收藏变了才重算。
    private var catCountCache: [String: Int] = [:]

    func count(for category: VaultCategory) -> Int {
        // 三格不吃主片单：磁力库、XXXClub 片墙、索菲娅专区各有自己的数据源。
        // 以前它们都走 `category.matches`（那三格故意 return false，别让主库筛一遍），
        // 结果分类条上永远是 0 —— 用户看到的「索菲娅专区一直 0」就是这个。
        switch category {
        case .sophia:
            return SophiaVault.pickCached(from: items).count
        case .magnet:
            return MagnetLibrary.shared.items.count
        case .xxxclub:
            return XxxClub.shared.cards.count
        default:
            break
        }
        if let hit = catCountCache[category.rawValue] { return hit }
        // 一次遍历把所有专区都数出来。
        //
        // 以前是「这个区没缓存就单独遍历一遍库」：分类面板一屏 25 个专区，
        // 打开面板那一下就是 25 遍全库（体验上就是「点切换先僵住」）。
        // 现在第一次问就全数完，其余 24 个区直接命中缓存。
        fillCatCounts()
        return catCountCache[category.rawValue] ?? 0
    }

    private func fillCatCounts() {
        guard !items.isEmpty else {
            catCountCache = [:]
            return
        }
        var counts: [String: Int] = [:]
        for c in VaultCategory.allCases { counts[c.rawValue] = 0 }
        for it in items {
            let m = it.zoneMask(favorites)
            if favorites.contains(it.id) {
                counts[VaultCategory.favorite.rawValue, default: 0] += 1
            }
            for c in VaultCategory.allCases where c != .favorite {
                if m & c.bit != 0 { counts[c.rawValue, default: 0] += 1 }
            }
        }
        catCountCache = counts
    }

    /// 最近看过的，按时间倒序
    func recentlyWatched(limit: Int = 20) -> [VideoItem] {
        let ids = history.sorted { $0.value.updated > $1.value.updated }.map { $0.key }
        let map = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        return ids.compactMap { map[$0] }.prefix(limit).map { $0 }
    }

    // MARK: - 收藏 / 记录

    func isFavorite(_ item: VideoItem) -> Bool { favorites.contains(item.id) }

    func toggleFavorite(_ item: VideoItem) {
        let removing = favorites.contains(item.id)
        if removing {
            favorites.remove(item.id)
            favCards.removeValue(forKey: item.id)
        } else {
            favorites.insert(item.id)
            // 整张卡一起存下来：片墙 / 专区那批不在主库里，只留 id 收藏页就是空的
            favCards[item.id] = item
        }
        saveFavoriteStore()
        // 点了必须有个准话：心形在封面上很小，没反馈就分不清是没点上还是没存上
        ToastHub.shared.show(removing ? "已取消收藏" : "已收藏 · 在「我的收藏」里")
    }

    /// 收藏页的数据。
    ///
    /// 取数顺序跟以前反过来了：以前是「先去主库捞，捞不到才看快照」，
    /// 主库一重组（下完的片 id 变了、片墙撤卡、扫盘换了 pickcode），收藏就整批消失。
    /// 现在**快照就是收藏本身** —— 收藏那一刻存下的整张卡，主库认得到就换成能播的那条，
    /// 认不到原样摆着。只要点过心形，这一页就一定看得见它。
    // MARK: - 收藏自愈（按番号接回 / 空封面标灰 / 收藏页体检）
    //
    // 用户 11-26 报的那 38 条收藏里有 11 条对不上：115 那边改了编号、换了目录，
    // 或者片子真没了。以前只能导文件给我人工对，App 里看不出来也处理不了。
    // 这一坨做三件事：
    //   1. 按番号把「换了编号的同一条片」自动接回（主库那条能播、有封面）
    //   2. 对不上的标记出来（卡片灰掉），可以一键隐藏
    //   3. 收藏页给一份体检数字：在库 / 已接回 / 不在库

    /// 收藏里「片库里找不到」的那几条是不是先藏起来（只影响收藏页显示，不取消收藏）
    @Published var favHideMissing: Bool = UserDefaults.standard.bool(forKey: "nv.fav.hideMissing") {
        didSet {
            UserDefaults.standard.set(favHideMissing, forKey: "nv.fav.hideMissing")
            invalidateFilter()
        }
    }

    struct FavCheckup {
        var total = 0
        var inLibrary = 0
        var healed = 0
        var missing = 0
    }

    private var favCodeIndexCache: [String: VideoItem] = [:]
    private var favCodeIndexKey = ""

    /// 片库按「番号 → 条目」建一份索引，收藏自愈 / 体检都查它。
    /// 只在片单真的变了（条数 / 首尾 id）才重建。
    private func favCodeIndex() -> [String: VideoItem] {
        let key = "\(items.count)|\(items.first?.id ?? "")|\(items.last?.id ?? "")"
        if key == favCodeIndexKey { return favCodeIndexCache }
        var m: [String: VideoItem] = [:]
        for it in items where it.isNativePlayable {
            let c = it.code.isEmpty
                ? VideoItem.guessCode(title: it.title, fileName: it.fileName)
                : it.code
            guard !c.isEmpty else { continue }
            let k = JavCode.matchKey(c)
            guard k.count >= 4 else { continue }
            // 同一番号有多版本时留能播优先的那条（115 > 本地 > 其他）
            if let old = m[k], old.source == "115" { continue }
            m[k] = it
        }
        favCodeIndexCache = m
        favCodeIndexKey = key
        return m
    }

    private var favLibIDCache: Set<String> = []
    private var favLibIDKey = ""

    /// 片库所有 id（收藏体检用）。三千多条每帧重建成 Set 太贵，缓存一份。
    private func favLibraryIDs() -> Set<String> {
        let key = "\(items.count)|\(items.first?.id ?? "")|\(items.last?.id ?? "")"
        if key == favLibIDKey { return favLibIDCache }
        favLibIDCache = Set(items.map { $0.id })
        favLibIDKey = key
        return favLibIDCache
    }

    private static func codeOf(_ it: VideoItem) -> String {
        it.code.isEmpty ? VideoItem.guessCode(title: it.title, fileName: it.fileName) : it.code
    }

    private static func codeMatch(_ it: VideoItem, in index: [String: VideoItem]) -> VideoItem? {
        let c = codeOf(it)
        guard !c.isEmpty else { return nil }
        return index[JavCode.matchKey(c)]
    }

    /// 收藏里「片库对不上」的那批 id（灰卡）。给界面用：网格里每张卡都要问一句，
    /// 所以整批算一次缓存起来 —— 单条现算就是每帧几千次字符串比较。
    private var favOrphanCache: Set<String> = []
    private var favOrphanKey = ""

    func favOrphans() -> Set<String> {
        let key = "\(items.count)|\(items.first?.id ?? "")|\(items.last?.id ?? "")|\(favorites.count)|\(favCards.count)"
        if key == favOrphanKey { return favOrphanCache }
        var s = Set<String>()
        for id in favorites {
            if let card = favCards[id], favIsOrphan(card) { s.insert(card.id) }
        }
        favOrphanCache = s
        favOrphanKey = key
        return s
    }

    func isFavGrey(_ card: VideoItem) -> Bool { favOrphans().contains(card.id) }

    /// 这条收藏现在在片库里还能不能找到（id / 番号 / 片名三条路）。
    /// 只用来做体检和「灰掉」，不影响收藏本身。
    func favIsOrphan(_ card: VideoItem) -> Bool {
        if card.source == "placeholder" { return true }
        if items.contains(where: { $0.id == card.id }) { return false }
        if Self.codeMatch(card, in: favCodeIndex()) != nil { return false }
        return Self.liveMatch(card, in: items) == nil
    }

    /// 这条收藏有没有封面（没有的那几条在收藏页只能看到一块灰板）
    func favHasCover(_ card: VideoItem) -> Bool {
        !card.coverPath.isEmpty || !card.siteCover.isEmpty || coverURL(for: card, thumb: true) != nil
    }

    /// 收藏体检：在库 / 换了编号已接回 / 片库对不上。
    var favCheckup: FavCheckup {
        var c = FavCheckup(total: favorites.count)
        guard !favorites.isEmpty else { return c }
        let idx = favCodeIndex()
        let ids = favLibraryIDs()
        for id in favorites {
            guard let card = favCards[id] else { c.missing += 1; continue }
            if ids.contains(card.id) {
                c.inLibrary += 1
                continue
            }
            if let hit = Self.codeMatch(card, in: idx) {
                c.inLibrary += 1
                if hit.id != card.id { c.healed += 1 }
            } else if Self.liveMatch(card, in: items) != nil {
                c.inLibrary += 1
            } else {
                c.missing += 1
            }
        }
        return c
    }

    /// 收藏页顶上那一行要显示的话。体检数字 + 隐藏开关的状态一句话说清。
    var favCheckupText: String {
        let c = favCheckup
        var s = "体检：在库 \(c.inLibrary) 条"
        if c.healed > 0 { s += " · 换编号接回 \(c.healed)" }
        if c.missing > 0 { s += " · 对不上 \(c.missing)" }
        return s
    }

    /// 进入收藏页时跑一次：把「换了编号的同一条片」按番号接回主库那条。
    /// 接回后卡片能播、有封面，心形还是原来那颗（收藏键不变）。
    @discardableResult
    func healFavoritesByCode() -> Int {
        guard !favorites.isEmpty else { return 0 }
        let idx = favCodeIndex()
        guard !idx.isEmpty else { return 0 }
        var healed = 0
        for id in favorites {
            guard let snap = favCards[id] else { continue }
            guard let hit = Self.codeMatch(snap, in: idx) else { continue }
            if hit.id != snap.id {
                favCards[id] = hit
                healed += 1
            }
        }
        if healed > 0 {
            saveFavoriteStore()
            invalidateFilter()
        }
        return healed
    }

    private func favoriteItems() -> [VideoItem] {
        guard !favorites.isEmpty || !favCards.isEmpty else { return [] }
        var out: [VideoItem] = []
        var seen = Set<String>()

        let codeIdx = favCodeIndex()
        for id in favorites {
            // 1) 快照优先
            if let snap = favCards[id] {
                // 下完的片会从「磁力卡」变成 115 上的另一条（pickcode 变了），
                // 按片名回主库认一遍，认到就把能播的那条摆上来；
                // 片名对不上的再按番号认（换编号那几条就走这条路）。
                var card = Self.liveMatch(snap, in: items) ?? snap
                if card.id == snap.id, let hit = Self.codeMatch(snap, in: codeIdx) {
                    card = hit
                }
                if seen.insert(id).inserted { out.append(card) }
                continue
            }
            // 2) 主库里有同一条
            if let it = items.first(where: { $0.id == id }) {
                if seen.insert(id).inserted { out.append(it) }
                continue
            }
            // 3) 老版本（v304 及以前）只留了 id：片墙那张卡按 infohash 现找回来
            if id.hasPrefix("xc:") {
                let h = String(id.dropFirst(3)).lowercased()
                if let r = XxxClub.shared.records.first(where: { $0.infohash.lowercased() == h }),
                   let card = XxxClub.makeCard(r, filtered: false) {
                    if seen.insert(id).inserted { out.append(card) }
                    continue
                }
            }
            // 4) 三条路都没认出来：也要摆一张占位卡。
            //    以前这里是 `continue`，于是「收藏 2 条」下面一片空白，
            //    看着就跟收藏全丢了没区别。现在至少看得见有这一条。
            if let ph = Self.placeholderCard(id), seen.insert(id).inserted {
                out.append(ph)
            }
        }

        // 快照里有、ids 里没有的（数据半残、或者老版本只写了一半）：也摆出来，别丢
        for (id, snap) in favCards where !favorites.contains(id) {
            if seen.insert(id).inserted { out.append(snap) }
        }

        out.sort { $0.date > $1.date }
        // 「片库里对不上 + 没封面」的那几条 = 收藏页一块打不开的灰板。
        // 用户要的是能一键藏起来（收藏本身不动，关掉开关就回来）。
        if favHideMissing {
            out = out.filter { !(favIsOrphan($0) && !favHasCover($0)) }
        }
        return out
    }

    /// 收藏自检：把 ids 和卡片快照对齐。
    ///
    /// 三种残缺都补：
    ///   · 有 id 没快照 → 去主库 / 片墙记录里按 id、infohash、片名找回来
    ///   · 有快照没 id → 把 id 补进 favorites（否则心形显示没收藏、收藏页却有片）
    ///   · 收藏的 id 是下完前的磁力卡 id，主库那条 id 已经变了 → 留着快照，播放时走 liveMatch
    @discardableResult
    func repairFavorites() -> String {
        var fixedCards = 0
        var fixedIDs = 0

        for id in favorites where favCards[id] == nil {
            if let it = items.first(where: { $0.id == id }) {
                favCards[id] = it
                fixedCards += 1
                continue
            }
            if id.hasPrefix("xc:") {
                let h = String(id.dropFirst(3)).lowercased()
                if let r = XxxClub.shared.records.first(where: { $0.infohash.lowercased() == h }),
                   let card = XxxClub.makeCard(r, filtered: false) {
                    favCards[id] = card
                    fixedCards += 1
                }
            }
        }

        for id in favCards.keys where !favorites.contains(id) {
            // 快照的 id 可能跟收藏键不同（下完以后重建过），以收藏键为准
            favorites.insert(id)
            fixedIDs += 1
        }

        saveFavoriteStore()
        if fixedCards == 0 && fixedIDs == 0 {
            favStoreNote = ""
            return "收藏都齐了：\(favHealth)"
        }
        let note = "修好了：补回 \(fixedCards) 张卡片 · 补回 \(fixedIDs) 条收藏"
        favStoreNote = note
        invalidateFilter()
        return note
    }

    /// 「重新整理收藏」：冷启动时主库还在路上，先等它落地再对齐，
    /// 不然刚打开就去捞，捞的是一张空表。
    ///
    /// v4.276：本地三路都翻不出来（只剩一个 infohash、站内片单里也没有）的，
    /// 再联网按哈希去站上找一次——以前到这一步就永远停在「这一条的卡片信息没存下来」。
    @discardableResult
    func refillFavorites() async -> String {
        if items.isEmpty {
            await loadIfNeeded()
            try? await Task.sleep(nanoseconds: 600_000_000)
        }
        var note = repairFavorites()
        invalidateFilter()
        if favMissingCount > 0 {
            let remote = await restoreMissingFavorites()
            if !remote.isEmpty { note += "\n" + remote }
        }
        return note
    }

    /// 正在按哈希联网补卡片（按钮上要显示「找着…」）
    @Published var favFixing = false

    /// 进收藏页自动补一次。以前全靠用户手点「联网补回来」，
    /// 占位卡就那样一直摆着——没人会天天去点那颗按钮。
    /// 节流 10 分钟，来回切页不会反复联网。
    private let favAutoKey = "nv.fav.autoFill"
    @Published private(set) var favAutoRunning = false

    func autoFillFavorites() async {
        guard !favorites.isEmpty || !favCards.isEmpty else { return }

        // 零、按番号自愈：115 那边换了编号 / 改名的，先把能接回的接回来。
        //     纯本机查表、幂等、不联网 —— 放在 10 分钟节流之前：
        //     每次进收藏页都先对齐一遍，看到的就是接回来以后的样子。
        _ = healFavoritesByCode()

        let now = Date().timeIntervalSince1970
        let last = UserDefaults.standard.double(forKey: favAutoKey)
        guard now - last > 10 * 60 else { return }
        UserDefaults.standard.set(now, forKey: favAutoKey)

        // 一、封面：收藏里没图的那批（片墙 / 专区进来的卡、115 库条目）
        //     直接排进补图队列，补到一张这一格就换一张。
        CoverStore.shared.claimAll(favoriteItems())

        // 二、卡片本身：只剩哈希、片名封面都没存下来的，
        //     去站上按哈希找回来（一次最多 4 条，别让人对着转圈等）。
        guard favMissingCount > 0, !favAutoRunning else { return }
        favAutoRunning = true
        defer { favAutoRunning = false }
        _ = await refillFavorites()
    }

    /// 补一条就行的那次：补一条少一条，不用等全补完。
    /// 收藏页顶上那条横幅点一下走这里。
    func fixOneMissingFavorite() async {
        guard !favFixing else { return }
        guard let id = favorites.first(where: { favCards[$0] == nil }) else { return }
        favFixing = true
        defer { favFixing = false }
        guard id.hasPrefix("xc:") else {
            favStoreNote = "这条不是磁力卡的 id，补不了"
            return
        }
        let hash = String(id.dropFirst(3))
        if let hit = await StudioWeekly.lookupHash(hash),
           let card = await XxxClub.shared.adopt(hit) {
            favCards[id] = card
            saveFavoriteStore()
            invalidateFilter()
            favStoreNote = "补回来了：\(card.title)"
        } else {
            favStoreNote = "这条站上也翻不到了（片子可能被删了），只剩哈希补不回片名"
        }
    }

    /// 收藏里只剩一个哈希、卡片快照没存下来的那几条：联网去站上找回片名 / 封面 / 磁力，
    /// 补进 `favCards` 写盘。补回来了那一格就从「这一条的卡片信息没存下来」换成真卡。
    ///
    /// 找不回来的（站上已经删了片子、或者本机根本没配站点）就照实说一句，
    /// 别让那两张占位卡一直摆着不说人话。
    @discardableResult
    func restoreMissingFavorites() async -> String {
        let missing = favorites.filter { favCards[$0] == nil }
        guard !missing.isEmpty else { return "" }
        // 一次最多补 4 条：一条要过一次详情页，等人时别没完没了地转
        var fixed = 0
        var failed = 0
        for id in missing.prefix(4) {
            guard id.hasPrefix("xc:") else { failed += 1; continue }
            let hash = String(id.dropFirst(3))
            if let hit = await StudioWeekly.lookupHash(hash),
               let card = await XxxClub.shared.adopt(hit) {
                favCards[id] = card
                fixed += 1
            } else {
                failed += 1
            }
        }
        if fixed > 0 {
            saveFavoriteStore()
            invalidateFilter()
            favStoreNote = "联网补回 \(fixed) 张卡片"
            return "又联网补回 \(fixed) 张卡片" + (failed > 0 ? "，还有 \(failed) 条站上也翻不到了" : "")
        }
        favStoreNote = "这 \(missing.count) 条站上也翻不到了（片子可能已经被站删掉），只剩哈希补不回片名"
        return favStoreNote
    }

    /// 只留了 id、卡片怎么都找不回来的那一条：摆一张「占位卡」。
    ///
    /// 目的只有一个——别让人看到「收藏 2 条」下面一片空白。
    /// 摆出来能看见是哪一条（磁力卡就把 infohash 前几位写上），
    /// 点开还是能照常复制磁力 / 去站上搜。
    static func placeholderCard(_ id: String) -> VideoItem? {
        let isHash = id.hasPrefix("xc:")
        let hash = isHash ? String(id.dropFirst(3)) : ""
        let short = String(hash.prefix(12))
        let title = isHash
            ? "这一条的卡片信息没存下来 · \(short)…"
            : "这一条的卡片信息没存下来"
        var json: [String: Any] = [
            "id": id,
            "title": title,
            "fname": "",
            "code": "",
            "cover": "",
            "date": "",
            "tags": ["待补全"],
            "res": "",
            "play": "",
            "embed": "",
            "source": "placeholder",
            "label": "待补全",
            "page": ""
        ]
        if isHash { json["code"] = short.uppercased() }
        return VideoItem(json: json)
    }

    /// 快照那条片在主库里有没有同一部。比的是「去掉标点、小写」的前 24 个字符，
    /// 片名被截断（`... Jessi Rae Anal Craving J...`）对完整的也能认上。
    private static func liveMatch(_ snap: VideoItem, in pool: [VideoItem]) -> VideoItem? {
        let key = flatTitle(snap.title)
        guard key.count >= 12 else { return nil }
        let head = String(key.prefix(24))
        var found: VideoItem?
        for it in pool where it.isNativePlayable {
            let k = flatTitle(it.title)
            if k.count < 12 { continue }
            if k.hasPrefix(head) || head.hasPrefix(String(k.prefix(24))) {
                if found == nil || it.source != "local" { found = it }
                if it.source == "115" { return it }
            }
        }
        return found
    }

    private static func flatTitle(_ s: String) -> String {
        s.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    func record(for item: VideoItem) -> WatchRecord? { history[item.id] }

    func updateProgress(_ item: VideoItem, position: Double, duration: Double) {
        guard duration > 0 else { return }
        // 快看完了就当看完，别下次续播到片尾
        let pos = position >= duration - 8 ? 0 : position
        history[item.id] = WatchRecord(position: pos, duration: duration, updated: Date())
        saveHistory()
    }

    func clearHistory() {
        history.removeAll()
        saveHistory()
    }

    // MARK: - 持久化

    private func loadPrefs() {
        loadFavoriteStore()
        // 用户移除过的片（全来源统一名单）
        hiddenKeys = Set(UserDefaults.standard.stringArray(forKey: hiddenKey) ?? [])
        migrateLegacyRemovedIfNeeded()
        // 老版本存下的收藏没有快照：片墙那批下次进收藏页时按 infohash 现找回来
        if let data = UserDefaults.standard.data(forKey: histKey),
           let map = try? JSONDecoder().decode([String: WatchRecord].self, from: data) {
            history = map
        }
    }

    /// 收藏的读：文件优先，UserDefaults 只当迁移来源。
    private func loadFavoriteStore() {
        var ids = Set<String>()
        var cards: [String: VideoItem] = [:]
        var readFromFile = false

        if let data = try? Data(contentsOf: favFileURL) {
            if let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                readFromFile = true
                if let arr = obj["ids"] as? [String] {
                    ids.formUnion(arr)
                } else if let arr = obj["ids"] as? [Any] {
                    for v in arr { if let s = v as? String { ids.insert(s) } }
                }
                if let raw = obj["cards"] as? [String: Any] {
                    for (k, v) in raw {
                        guard let dict = v as? [String: Any] else { continue }
                        if let it = VideoItem(json: dict) { cards[k] = it }
                    }
                }
            } else {
                favStoreNote = "收藏文件读不出来，先用本地缓存顶上"
            }
        }

        // 迁移 / 兜底：老版本在 UserDefaults 里那份
        if let data = UserDefaults.standard.data(forKey: favKey),
           let set = try? JSONDecoder().decode(Set<String>.self, from: data) {
            ids.formUnion(set)
            if !readFromFile { favStoreNote = "已从旧存储迁回 \(set.count) 条收藏" }
        }
        if let data = UserDefaults.standard.data(forKey: favCardKey),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            // 注意这里逐层取，不写 `as? [String: [String: Any]]`：
            // 那种嵌套泛型桥接偶尔整批失败，一失败就是「收藏页全空」。
            for (k, v) in obj {
                guard let dict = v as? [String: Any] else { continue }
                if cards[k] == nil, let it = VideoItem(json: dict) { cards[k] = it }
            }
        }

        // 最后一条后路：JSON 和 UserDefaults 都空着，但那份纯文本还在 → 按它把 id 捞回来。
        if ids.isEmpty,
           let txt = try? String(contentsOf: favMirrorURL, encoding: .utf8) {
            let lines = txt.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            let back = lines.filter { !$0.isEmpty }
            if !back.isEmpty {
                ids.formUnion(back)
                favStoreNote = "从备份清单捞回 \(back.count) 条收藏，正在补卡片"
            }
        }

        favorites = ids
        favCards = cards
    }

    /// 和 JSON 并排再存一份最朴素的：一行一个收藏 id。
    /// 它不是给人看的，是留条后路——JSON 那份万一被写坏，凭这份还能把 id 全捞回来。
    private var favMirrorURL: URL {
        favFileURL.deletingLastPathComponent().appendingPathComponent("nv-favorites.txt")
    }

    /// 收藏的写：整份写文件（原子替换），UserDefaults 再留一份给老版本兜底。
    private func saveFavoriteStore() {
        let payload: [String: Any] = [
            "ids": Array(favorites),
            "cards": favCards.mapValues { $0.snapshot }
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else {
            favStoreNote = "收藏序列化失败（这一条没法存）"
            return
        }
        do {
            try data.write(to: favFileURL, options: [.atomic])
            if favStoreNote.hasPrefix("收藏") { favStoreNote = "" }
        } catch {
            favStoreNote = "收藏写盘失败：\(error.localizedDescription)"
        }
        try? favorites.sorted().joined(separator: "\n").write(to: favMirrorURL, atomically: true, encoding: .utf8)
        // 老格式也同步一份，两个版本互相切换时不至于丢
        if let d = try? JSONEncoder().encode(favorites) {
            UserDefaults.standard.set(d, forKey: favKey)
        }
        if let legacy = try? JSONSerialization.data(withJSONObject: favCards.mapValues { $0.snapshot }) {
            UserDefaults.standard.set(legacy, forKey: favCardKey)
        }
    }

    private func saveHistory() {
        if let data = try? JSONEncoder().encode(history) {
            UserDefaults.standard.set(data, forKey: histKey)
        }
    }
}

extension Notification.Name {
    /// 主库（片单 + 115 库 + 周更 + 本地）重算完了。
    /// XXXClub 片墙靠它知道「哪部片已经在本地下好了」，从而把对应卡片撤下来。
    static let nvLibraryChanged = Notification.Name("nv.library.changed")

    /// 每条的 facts（身份 / 4K / 中字）预热完了。
    /// 冷启动时去重先用便宜钥匙顶上，收到这条就换成完整版。
    static let nvWarmDone = Notification.Name("nv.warm.done")
}
