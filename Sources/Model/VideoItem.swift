import Foundation
import CoreGraphics

/// 一部片子。字段来源是站上的 home-data.json，类型不完全统一，
/// 所以这里统一按宽松方式解析，缺字段也不至于整条丢掉。
struct VideoItem: Identifiable, Hashable {
    let id: String
    let title: String
    /// 这部片在网盘里那个文件的名字（含扩展名）。
    /// 站上的 title 是加工过的名字，跟真实文件常常对不上；拿真名去比对才不会认错片。
    /// 空 = 这一条不是从网盘文件来的，或者还没问到。
    let fileName: String
    let code: String
    let coverPath: String
    let date: String
    let tags: [String]
    let res: String
    let playPath: String
    let embedURL: String
    let source: String
    let label: String
    let duration: Int
    /// 片源页地址（missav 这类外站源换地址时要用到）
    let pageURL: String
    /// 女优（自动识别出来的，分类和筛选都靠它）
    let actress: String
    /// 一部片挂多个女优时全列出来
    let actressAll: [String]
    /// 文件体积（字节）。同一部片有 4K/1080P 两条时，同画质里留体积大的那份（码率高）。
    /// 0 = 站上没给。
    let sizeBytes: Int

    /// 站上那张原图（`site_poster`）。八个系列的封面走官网那张，
    /// 官网 CDN 抽风时用它顶上 —— 以前只在有官网图时整张换掉，一挂就是一片黑卡。
    var siteCover: String = ""

    /// 115 报回来的真实高度（像素）。0 = 不知道。
    ///
    /// 用户点出来过：「卡片写着 4K，点开片子是 1080」。原因是画质以前只看
    /// res 字符串、4K 标签、目录名 —— 115 里有些片躺在「4K」目录下、上游也打了 4K 标，
    /// 实际文件就是 1080。真高度在这儿，它说了算，谁标什么都不好使。
    var pxH: Int = 0

    /// 这条片在官网核过的系列名 / 官网场景 id（片墙索引给的）。
    /// 片子自己说得出身份，就不用再去片名里猜 —— 猜错了用户点 Vixen 会串进别家的片。
    var seriesHint: String = ""
    var vgHint: String = ""

    /// 有站内直链，可以走 libmpv 原生解码
    var isNativePlayable: Bool { !playPath.isEmpty }

    /// 画质档位：2160p/4K = 3，1080P = 2，720P = 1，认不出 = 0。
    /// res 字段偶尔是空的，所以退回片名里找一遍。
    var qualityRank: Int {
        let hay = (res + " " + title).uppercased()
        if hay.contains("4K") || hay.contains("2160") || hay.contains("UHD") { return 3 }
        if hay.contains("1080") || hay.contains("FHD") { return 2 }
        if hay.contains("720") { return 1 }
        return 0
    }

    /// 换一张封面（同一部片在 115 里可能是另一个 pickcode，站上那份才有官方海报）
    func withCoverPath(_ path: String) -> VideoItem {
        let json: [String: Any] = [
            "id": id, "title": title, "fname": fileName, "code": code, "cover": path, "date": date,
            "tags": tags, "res": res, "play": playPath, "embed": embedURL,
            "source": source, "label": label, "dur": duration, "page": pageURL,
            "actress": actress, "actressAll": actressAll, "size": sizeBytes,
            "sitecover": siteCover, "series": seriesHint, "vg": vgHint
        ]
        return VideoItem(json: json) ?? self
    }

    /// 把这条卡存成一份字典。收藏快照用它 —— 片墙 / 专区里那批卡不在主片库里，
    /// 只存 id 的话收藏页永远捞不到。
    var snapshot: [String: Any] {
        ["id": id, "title": title, "fname": fileName, "code": code, "cover": coverPath,
         "date": date, "tags": tags, "res": res, "play": playPath, "embed": embedURL,
         "source": source, "label": label, "dur": duration, "page": pageURL,
         "actress": actress, "actressAll": actressAll, "size": sizeBytes,
         "sitecover": siteCover, "series": seriesHint, "vg": vgHint]
    }

    /// 只有外站页面，只能内嵌播放
    var isEmbedOnly: Bool { playPath.isEmpty && !embedURL.isEmpty }

    /// 角标：4K / 1080P / 中字
    var resolutionBadge: String? {
        if res.uppercased().contains("4K") { return "4K" }
        if res.uppercased().contains("1080") { return "1080P" }
        return nil
    }

    var hasChineseSubtitle: Bool {
        tags.contains { $0.contains("中字") || $0.contains("中文字幕") }
    }

    // MARK: - 派生字段（每条只算一次）

    /// 一条片子上「算一次要跑正则/拼字符串」的那几样，打包缓存。
    ///
    /// 为什么：主屏每切一次区都要把整库过一遍（东京都三千多条 × 十四个区），
    /// 每条都要判 4K、判中字、算去重键 —— 这些以前每次现算，
    /// 切区那一下就是 0.5～1.6 秒的主线程卡死（模拟器实测）。
    /// 现在按「条目 id + 内容指纹」记住，主线程只做查表。
    struct Facts {
        let is4K: Bool
        let hasCN: Bool
        let identity: String
        /// 日本区两路来源的归属，切区时只看这两位，不再逐条翻标签数组。
        let isLTX: Bool
        let isJasna: Bool
    }

    private static let factsLock = NSLock()
    private static var factsCache: [String: (stamp: Int, facts: Facts)] = [:]

    /// 影响上面那几样结果的字段变了，缓存才作废（标题/文件名改了、画质字段变了）。
    private var factsStamp: Int {
        var h = Hasher()
        h.combine(title)
        h.combine(fileName)
        h.combine(code)
        h.combine(res)
        h.combine(pxH)
        h.combine(playPath)
        h.combine(tags.count)
        return h.finalize()
    }

    var facts: Facts {
        let stamp = factsStamp
        Self.factsLock.lock()
        if let hit = Self.factsCache[id], hit.stamp == stamp {
            Self.factsLock.unlock()
            return hit.facts
        }
        Self.factsLock.unlock()
        let f = computeFacts()
        Self.factsLock.lock()
        if Self.factsCache.count > 40_000 { Self.factsCache.removeAll(keepingCapacity: true) }
        Self.factsCache[id] = (stamp, f)
        Self.factsLock.unlock()
        return f
    }

    private func computeFacts() -> Facts {
        // LTX / Jasna 的归属规则跟 VaultCategory.matches 里那两条必须一字不差：
        // 以前是每次切区都对每条片跑两遍 `tags.contains { … }` 闭包，
        // 五千条 × 十四个区，光闭包和临时数组就够主线程喝一壶。
        let hasLTXTag = tags.contains("LTX") || tags.contains("LTX4K")
        let ltx = tags.contains("LTX无码破解") || hasLTXTag || playPath.contains("/ltx/")
        var jasna = tags.contains("Jasna无码破解")
        if !jasna {
            let anyWuma = tags.contains { $0.contains("无码破解") }
            let anyWestern = tags.contains { $0.contains("欧美") }
            jasna = !ltx && !anyWestern && anyWuma
        }
        return Facts(is4K: computeIs4K(), hasCN: computeHasCN(),
                     identity: CoverStore.identityKey(code: code, title: displayTitle),
                     isLTX: ltx, isJasna: jasna)
    }

    // MARK: - 「这条属于哪些区」的位图

    /// 一条片子属于哪些专区，预先算成位图。切区 / 数数时只做一次位与。
    /// 以前是每条片子 × 每个专区的 `matches`（里面还有闭包和字符串比较）。
    private static let maskLock = NSLock()
    private static var maskCache: [String: UInt64] = [:]
    /// 预热跑完了没有。自检要等它，不然量到的是冷缓存。
    private(set) static var warmFinished = false
    /// 每条的 facts（身份 / 4K / 中字）算完没有。
    ///
    /// 跟 `warmFinished` 分开（4.328/377）：facts 不依赖官网总账，总账没就绪也能先算；
    /// 去重只要能读 facts 就能走完整版，不用跟着总账一起等。
    private(set) static var factsWarmed = false

    /// 这条在不在某个专区。位图命中就直接给答案；没预热到（新条目）才退回真判定。
    func inZone(_ c: VaultCategory, favorites: Set<String>) -> Bool {
        if c == .favorite { return favorites.contains(id) }
        Self.maskLock.lock()
        let mask = Self.maskCache[id]
        Self.maskLock.unlock()
        if let mask { return mask & c.bit != 0 }

        // 预热还没跑完（刚启动、片单刚落地那一瞬）：**只算当前这一个区**就返回。
        //
        // 以前这里不分场合，一口气把 14 个区全算一遍再写回。首屏一屏三千张卡，
        // 那就是四万次 matches（里面还要认厂牌、查官网总账），老 iPad 上
        // 直接按死几秒 —— 「打开就点不动、滑不动」有它一大份。
        // 预热是分块边跑边写回的，等多跑几块，这里就自然全是查表了。
        if !Self.warmFinished {
            return c.matches(self, favorites: favorites)
        }

        // 预热已经跑完，说明这是后来才并进来的那一条（MissAV 现搜、115 刚扫完、
        // 片墙刚下完）：这时候算一次全量位图存回去，往后切区就只剩位与。
        var m: UInt64 = 0
        for cat in VaultCategory.allCases where cat != .favorite {
            if cat.matches(self, favorites: favorites) { m |= cat.bit }
        }
        Self.maskLock.lock()
        if Self.maskCache.count > 20_000 { Self.maskCache.removeAll(keepingCapacity: true) }
        Self.maskCache[id] = m
        Self.maskLock.unlock()
        return m & c.bit != 0
    }

    /// 这一条属于哪些专区（位图）。缓存里有就直接给；没有就算一次全量并写回。
    /// 分类面板要的是**所有**专区的数量，一次算全量比「每个区各遍历一遍库」便宜得多。
    func zoneMask(_ favorites: Set<String>) -> UInt64 {
        Self.maskLock.lock()
        let m = Self.maskCache[id]
        Self.maskLock.unlock()
        if let m { return m }
        var v: UInt64 = 0
        for c in VaultCategory.allCases where c != .favorite {
            if c.matches(self, favorites: favorites) { v |= c.bit }
        }
        Self.maskLock.lock()
        if Self.maskCache.count > 20_000 { Self.maskCache.removeAll(keepingCapacity: true) }
        Self.maskCache[id] = v
        Self.maskLock.unlock()
        return v
    }

    /// 后台预热：把重活提前在后台算完，主线程切区时就只剩查表。
    /// 由 `AppStore.mergeAll`（本来就在后台线程）调，界面完全感觉不到。
    static func warmFacts(_ list: [VideoItem]) {
        Self.warmFinished = false
        // 总账没就绪就先不算归属：「欧美TVB」那一格要靠官网核过才算数，
        // 这时候算出来的位图会把整区标成「不属于」。等 readyNote 之后
        // AppStore 会重建一次、再预热一次。
        guard VixenGroupCatalog.shared.ready else { return }
        var masks: [String: UInt64] = [:]
        masks.reserveCapacity(list.count)
        for it in list {
            _ = it.facts
            // 这两个也是「认一次就记住」的：厂牌要对着官网总账逐场比，
            // 不预热的话第一次点进欧美区就得现算几千条。
            _ = it.studio
            _ = it.strictStudio
            var m: UInt64 = 0
            for c in VaultCategory.allCases where c != .favorite {
                if c.matches(it, favorites: []) { m |= c.bit }
            }
            masks[it.id] = m
        }
        Self.maskLock.lock()
        Self.maskCache = masks
        Self.maskLock.unlock()
        Self.warmFinished = true
    }

    /// 预热代数：后一轮一起来，前一轮就作废（片单连着变的时候别让旧的盖新的）。
    private static var warmToken: UInt64 = 0

    private static func nextWarmToken() -> UInt64 {
        maskLock.lock(); defer { maskLock.unlock() }
        warmToken &+= 1
        return warmToken
    }

    private static func warmIsCurrent(_ t: UInt64) -> Bool {
        maskLock.lock(); defer { maskLock.unlock() }
        return warmToken == t
    }

    /// 预热的分块后台版：**边算边写回**，而且每块之间歇 6ms。
    ///
    /// 为什么不用上面那一口气整份的版本（4.327/376）：
    /// · 三千多条 × 14 个区，在 A10X 上要好几秒满负荷，后台跑也会把双核吃满，
    ///   主线程抢不到 CPU，手感就是「划一下卡一下」；
    /// · 整份算完才写回，意味着这几秒里主屏每张卡都在走单区兜底 —— 前后叠加更糟。
    /// 分块以后：每块 240 条，算完立刻写进缓存，主屏能查表的比例一路往上涨。
    static func warmFactsInBackground(_ list: [VideoItem]) {
        guard !list.isEmpty else { return }
        let token = nextWarmToken()
        Self.warmFinished = false
        Self.factsWarmed = false
        // 4.329/378：降到 .background —— 这台机器两个核，主线程要留给手指。
        // 以前 .utility + 每块只歇 6ms，等于跟主线程抢一半 CPU，
        // 「能点但每次点都慢半拍」有一份是它。
        DispatchQueue.global(qos: .background).async {
            // 总账没就绪就不再整段放弃（4.328/377）：以前这里直接 return，
            // 于是 warmFinished 永远是 false，主屏每张卡都走单区兜底、去重每次都现算身份
            // —— 整台机器一直卡着，还看不出原因。
            // 现在：facts（去重用的身份）照算，专区位图等总账就绪了再算。
            let catalogReady = VixenGroupCatalog.shared.ready
            let chunk = 240
            var i = 0
            while i < list.count {
                // 闸一拉（主线程被按住过）就别再算了：这时候少预热一点无所谓，
                // 界面点得动才是第一位的。
                if !Self.warmIsCurrent(token) || HeavyGuard.aborted { return }
                let end = min(i + chunk, list.count)
                var part: [String: UInt64] = [:]
                if catalogReady { part.reserveCapacity(end - i) }
                for it in list[i..<end] {
                    _ = it.facts
                    guard catalogReady else { continue }
                    _ = it.studio
                    _ = it.strictStudio
                    var m: UInt64 = 0
                    for c in VaultCategory.allCases where c != .favorite {
                        if c.matches(it, favorites: []) { m |= c.bit }
                    }
                    part[it.id] = m
                }
                if !catalogReady {
                    i = end
                    if i < list.count { Thread.sleep(forTimeInterval: 0.02) }
                    continue
                }
                let stillCurrent: Bool = {
                    Self.maskLock.lock(); defer { Self.maskLock.unlock() }
                    guard Self.warmToken == token else { return false }
                    if Self.maskCache.count > 20_000 { Self.maskCache.removeAll(keepingCapacity: true) }
                    for (k, v) in part { Self.maskCache[k] = v }
                    return true
                }()
                if !stillCurrent { return }
                i = end
                if i < list.count { Thread.sleep(forTimeInterval: 0.02) }
            }
            guard Self.warmIsCurrent(token) else { return }
            Self.factsWarmed = true
            if catalogReady { Self.warmFinished = true }
            // 去重那个降级版本（AppStore.dedupeByIdentity 冷启动用便宜钥匙）
            // 靠这条信号换成完整版；此刻 identity 全在缓存里，重算只有几十毫秒。
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .nvWarmDone, object: nil)
            }
        }
    }

    /// 真 4K：res、标签、片名、站内路径任一说得出 4K 就算。
    /// 「欧美 4K」这类按画质分的区靠它，不能只看 res 一个字段（115 转过来的条目常常 res 是空的）。
    var is4KQuality: Bool { facts.is4K }

    private func computeIs4K() -> Bool {
        // 文件名 / 片名里**明明白白写着 1080** 的，一律不算 4K —— 哪怕
        // 它躺在名字带 4K 的目录下、或者上游给它打了「4K」标。
        // 用户核过专区里混着的那几条 1080，就是这么被算成 4K 的。
        let hay = (title + " " + fileName).lowercased()
        if hay.contains("1080p") || hay.contains("1080i") { return false }
        // 画质字段（站上详情页那个分类）自己写明是 1080 / 720 / 480 的，同样不算 4K。
        // 用户点出来的就是这种：片名里没写 1080p，但站上把这条归在 1080 档，
        // 上游又给它打了「4K」标 —— 以前只看片名，于是它带着 1080P 角标混进 4K 区。
        let r = res.uppercased()
        if r.contains("1080") || r.contains("720") || r.contains("480") { return false }
        // 有真实分辨率就以它为准：115 报 1080 的，标签写 4K、躺在 4K 目录里也不算。
        if pxH > 0 { return pxH >= 2000 }
        if qualityRank == 3 { return true }
        if tags.contains("4K") { return true }
        return playPath.lowercased().contains("/4k/")
    }

    /// 这部片自己带着中文字幕（中字译本 / 内嵌字幕），不是开播后去网上找的外挂字幕。
    ///
    /// 两路认：
    ///   · 115 扫盘时已经按文件名/所在目录打过「中字」标
    ///   · 片名 / 真实文件名里写着中字标记（中字、简中、繁中、内嵌字幕、chs、cht…）
    ///
    /// 只认「确实是中文字幕」的写法，纯英文字幕（sub / eng sub）不算，
    /// 词表跟 115 那边同一份（CloudLibrary.hasCNMark），不另起一套。
    var hasBuiltInCNSub: Bool { facts.hasCN }

    private func computeHasCN() -> Bool {
        if hasChineseSubtitle { return true }
        if CloudLibrary.hasCNMark(title) { return true }
        return CloudLibrary.hasCNMark(fileName)
    }

    /// 「卡卡欧美中文字幕」这一格的标签：115 里那个文件夹扫进来的每一条都挂这个
    static let kakaTag = "卡卡欧美中文字幕"

    /// 「LTX&LADA 合集」这一格的标签：115 里那个合集文件夹下的每一条都挂这个
    static let packTag = "115·LTX&LADA合集"

    /// 「欧美TVB 中文合集」这一格的标签：115 里「历年欧美TVB 4K 中文合集」那个文件夹
    /// 扫进来的每一条都挂这个。只看目录，不看片名——以后往里丢什么，专区就多什么。
    static let eutvbPackTag = "欧美TVB·中文合集"

    /// 周更落地目录（「2026欧美TVB4K合集」）扫进来的条目标签。
    /// 用户要求这一格必须进「欧美TVB」区：只要文件躺在那个目录里，就算。
    static let weeklyTag = "欧美TVB·周更"

    /// 圈定的七家欧美大厂。Slayed、Vixen Plus 已经去掉，不参与任何分组。
    static let studios = ["Blacked", "Blacked Raw", "Tushy", "Tushy Raw",
                          "Vixen", "Deeper", "Milfy", "Wifey"]

    /// 这部片属于哪家厂。识别不出来就是空。
    ///
    /// 判定分两段，顺序有讲究：
    ///   ① 先看片名 / 真文件名 / 番号 —— 这是片子自己带的身份，最可信
    ///   ② 名字里一个厂牌词都没有，再去翻标签和目录名（115 扫盘那批会打厂牌标）
    ///
    /// 以前是三路和在一起 `contains`，于是「标签里被前一次抓取写歪了 Deeper」的片
    /// 会一路带着那个错厂牌进专区（实测 `ExploitedTeens 26 11 21` 就这么被当成 Deeper）。
    var studio: String { studioLookup(allowTags: true) }

    // MARK: - 厂牌判定缓存
    //
    // studioLookup 要跑正则、还要问官网总账。主屏每切一个区就把整库过一遍，
    // 两千多条 × 每次切区，这就是「点一下切换先僵半秒」的主因之一。
    // 结果按「条目 id + 内容指纹」记住，内容真变了才重算。
    private static let studioLock = NSLock()
    private static var studioCache: [String: (stamp: Int, value: String)] = [:]

    /// 内容指纹：影响判定结果的那几个字段变了，缓存就作废。
    /// 官网总账「加载完了没有」也要算进去 —— 冷启动第一眼总账还没到手，
    /// 这时严格口径会先给空串，不加这个的话空串会被一直缓存着。
    private var studioStamp: Int {
        var h = Hasher()
        h.combine(title)
        h.combine(fileName)
        h.combine(code)
        h.combine(label)
        h.combine(seriesHint)
        h.combine(vgHint)
        h.combine(tags.count)
        h.combine(VixenGroupCatalog.shared.ready)
        return h.finalize()
    }

    /// 只认片名 / 真文件名 / 番号，不看标签。
    /// 「只看 8 大厂」的专区用这个：那个区的门槛必须是片子自己说得清身份，
    /// 否则一条标签写错的杂牌片就能混进来。
    var strictStudio: String { studioLookup(allowTags: false) }

    private func studioLookup(allowTags: Bool) -> String {
        let key = id + (allowTags ? "|a" : "|s")
        let stamp = studioStamp
        Self.studioLock.lock()
        if let hit = Self.studioCache[key], hit.stamp == stamp {
            Self.studioLock.unlock()
            return hit.value
        }
        Self.studioLock.unlock()
        let v = computeStudio(allowTags)
        Self.studioLock.lock()
        if Self.studioCache.count > 40_000 { Self.studioCache.removeAll(keepingCapacity: true) }
        Self.studioCache[key] = (stamp, v)
        Self.studioLock.unlock()
        return v
    }

    private func computeStudio(_ allowTags: Bool) -> String {
        // ① 官网核过（Vixen Group 官方总账里真有这一场）：最硬，直接用它的系列名。
        //    这八个是**系列**不是厂商，一条片算不算这个系列，只有官网说得准。
        if let s = vixenScene?.series, !s.isEmpty { return s }
        // ①½ 片墙索引里服务器核过的那一栏：作者改片名也改不掉它。
        if !seriesHint.isEmpty, XxxClub.bigStudios.contains(seriesHint) { return seriesHint }
        if !allowTags {
            // ② 「欧美TVB」这种严格口径：官网总账已经加载完、却没这一场 → 不算系列片。
            //    以前这里退回「片名开头写着 Vixen 就算 Vixen」，上传的人随手一写就能混进来
            //    （用户点出来的就是这个问题：Vixen 和 Deeper 里串进别家的片）。
            //    总账还没加载完（冷启动第一眼）时，先按片名开头那段占位，加载完会重算。
            if VixenGroupCatalog.shared.ready { return "" }
            switch MagnetParse.studioLeading(title) {
            case .some(let s): return s
            case .none: break
            }
            return MagnetParse.studioLeading(fileName) ?? ""
        }
        // ③ 宽松口径（分组 / 标签那一路）保持原样：只看「是不是欧美片」，
        //    不能因为官网没收录就把整格弄空。
        switch MagnetParse.studioLeading(title) {
        case .some(let s): return s
        case .none: break
        }
        switch MagnetParse.studioLeading(fileName) {
        case .some(let s): return s
        case .none: break
        }
        let tagHay = label + " " + tags.joined(separator: " ")
        if case .some(let s) = MagnetParse.studioVerdict(tagHay) { return s }
        return ""
    }

    /// 这条片在 Vixen Group 官网上的那一场（对不上就是 nil）。
    ///
    /// 为什么本地库也要对官网：115 里那批片名是上传者自己写的，
    /// 「片名写着 Vixen，其实是别家」这种情况真实存在。用户要的是点 Vixen
    /// 只出 Vixen 系列，所以本地这片也得有官网这一场做背书。
    /// 官网竖版封面的原始比例 **320 × 362**。
    ///
    /// 用户的要求：这个厂商（Vixen Group）的片子，封面一律用官网官图，
    /// 而且**封面大小按官网的标准** —— 官网主图就是 320×362（2 倍 640×724），
    /// 所以卡片框也按这个比例摆，别拿 2:3 的框去裁它（裁掉的是官方构图的两边）。
    var officialCoverRatio: CGFloat? {
        // ① Vixen Group 八个系列：官网**横版**那张 1256×704
        //    （以前报的是竖版 320×362，卡片就按竖框裁 —— 官网的构图左右被切掉一截）
        if let s = vixenScene, !s.displayCover.isEmpty { return VGScene.wideAspect }
        // ② 日本带番号那批：封面换成 FANZA / DMM 官网那张之后，
        //    卡片框也按官网原规格 **800×538（横版）** 摆 —— 用户要的是
        //    「封面和官网一致，规格也一致」，那就不能再拿 2:3 的竖框去裁它。
        //    还没补到官图时返回 nil，走原来的 2:3 竖框（站上那张缩略图是竖的）。
        if CoverStore.shared.hasOfficialWideCover(for: self) {
            return CoverStore.officialWideAspect
        }
        return nil
    }

    var vixenScene: VGScene? {
        let cat = VixenGroupCatalog.shared
        guard cat.ready else { return nil }
        if !vgHint.isEmpty, let s = cat.scene(id: vgHint) { return s }
        if !title.isEmpty, let s = cat.match(title: title) { return s }
        if !fileName.isEmpty, fileName != title, let s = cat.match(title: fileName) { return s }
        return nil
    }

    /// 这条是不是欧美片。
    ///
    /// 七大厂的片靠 `studio` 就认出来了；115 网盘里那批（Brazzers、RickysRoom、
    /// 还有一堆按「厂牌 + 日期」命名的散片）没有番号也没有厂牌标签，
    /// 由扫网盘那一步打上「欧美」标，这里一并收进来，欧美区才装得全。
    var isWesternContent: Bool {
        !studio.isEmpty || tags.contains("欧美")
    }

    /// 分类副标题，跟网页主屏卡片下面那行一样
    var categoryText: String {
        // 自动识别出来的女优优先显示，比技术标签有用
        if !actress.isEmpty { return actress }
        if !label.isEmpty { return label }
        if let t = tags.first(where: { !$0.contains("1080") && !$0.contains("4K") && !$0.contains("中字") }) {
            return t
        }
        return ""
    }

    var durationText: String {
        guard duration > 0 else { return "" }
        let h = duration / 3600
        let m = (duration % 3600) / 60
        let s = duration % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%d:%02d", m, s)
    }

    /// 去重用的身份：同一部片不管从站上、115 库、javdb 还是 missav 进来，这个键都一样。
    /// 认不出来的是空串，空串不参与去重（宁可不合并，也不把两部片并成一部）。
    var identityKey: String { facts.identity }

    /// 来源片单没带番号时，从片名 / 真文件名里认一个。
    ///
    /// 只在这两种「一看就可能有番号」的字符串上跑，别让两千多条日文长片名每条都去跑七八条正则：
    ///   · 里面有连字符 / 下划线 / 点，且带数字（`SSIS-503-U-LTX-4K`、`MIAB-678_ltx`）
    ///   · 里面有 FC2
    /// 认不出来的照旧空着，宁可空着也不乱认。
    /// 那几个「按 115 目录名打上去」的欧美演员名。目录归错了就会串到日本番号片上。
    static let crossActorLabels: Set<String> = ["Melissa Stratton", "Jessi Rae", "Sophia Locke"]

    /// 日本番号片的错标自愈（见 init 里的调用）。
    ///
    /// 只动「认得出是日本番号」的条目：欧美片本来就没有 `XXX-123` 这种番号，
    /// 所以不会误伤。清掉的是那种「按目录串过来的」演员名 + 欧美区标，
    /// 顺手补回「无码破解」，免得它从原来那一区里也消失。
    static func fixCrossLabelledTags(code: String, tags: [String], label: String)
        -> (tags: [String], label: String) {
        guard isJapaneseCode(code) else { return (tags, label) }
        let actorHit = crossActorLabels.contains(label) || tags.contains { crossActorLabels.contains($0) }
        guard actorHit else { return (tags, label) }
        var out = tags.filter {
            !crossActorLabels.contains($0) && $0 != "欧美大厂" && $0 != "欧美" && $0 != "欧美TVB"
                && $0 != "欧美4K" && $0 != "卡卡欧美中文字幕"
        }
        // 原来靠「欧美」那套标进来的，清干净以后还得留在无码破解那一区，
        // 不然这几条会在所有区里都消失（用户要的是「标签对」，不是「片子没了」）。
        if !out.contains("无码破解") { out.append("无码破解") }
        return (out, crossActorLabels.contains(label) ? "" : label)
    }

    /// `DLDSS-504` / `WANZ-265` 这种（非欧美厂牌的「字母-数字」）。
    static func isJapaneseCode(_ code: String) -> Bool {
        let up = code.uppercased().trimmingCharacters(in: .whitespaces)
        guard let dash = up.firstIndex(of: "-") else { return false }
        let head = String(up[up.startIndex..<dash])
        let tail = String(up[up.index(after: dash)...])
        guard head.count >= 2, head.count <= 6, tail.count >= 2, tail.count <= 5,
              head.allSatisfy({ $0.isLetter }), tail.allSatisfy({ $0.isNumber }) else { return false }
        let western: Set<String> = [
            "BLACKED", "BLACKEDRAW", "TUSHY", "TUSHYRAW", "VIXEN", "DEEPER", "BRAZZERS",
            "MILFY", "WIFEY", "SLAYED", "REALITYKINGS", "PASSIONHD", "ADULTIME",
            "JULESJORDAN", "EVILANGEL", "BANGBROS", "PRIVATE", "PORNHUB", "XVIDEOS",
            "ONLYFANS", "MANYVIDS", "MOFOS", "FAKEHUB", "DORCEL", "DORCELCLUB"
        ]
        return !western.contains(head)
    }

    static func guessCode(title: String, fileName: String) -> String {
        for raw in [title, fileName] where !raw.isEmpty {
            if let c = fastCode(in: raw) { return c }
        }
        return ""
    }

    /// 快速认番号：只做一遍字符扫描，**不跑正则**。
    ///
    /// 为什么不用 `JavCode.extract`：那个函数一条要跑七八条正则，115 那批（一千多条）
    /// 在后台跑一次没问题，可片墙那三千多张卡是每张都要建一条 VideoItem 的。
    /// 2026-11-26 一上来就用 extract，结果模拟器里自检 110 秒都没跑完、报告都没写出来
    /// —— 三千多张卡 × 七八条正则，把主线程按死了。
    ///
    /// 这里认的是「一眼就是番号」的写法：`SSIS-503`、`MIAB-678`、`T28-123`，
    /// 出现在片名任何位置都认（`www 98t La@juq-773` 这种水印尾巴照样认得出来）。
    /// 认不出就空着——宁可空着，也不为了多认几个把主线程搭进去。
    private static func fastCode(in raw: String) -> String? {
        // 切成 token：字母 / 数字 / 连字符留着，其它（空格 . _ @ 【】等）都当分隔
        var tokens: [String] = []
        var cur = ""
        for ch in raw {
            if ch.isLetter || ch.isNumber || ch == "-" {
                cur.append(ch)
            } else if !cur.isEmpty {
                tokens.append(cur)
                cur = ""
            }
        }
        if !cur.isEmpty { tokens.append(cur) }
        guard !tokens.isEmpty else { return nil }

        for t in tokens {
            let parts = t.split(separator: "-", omittingEmptySubsequences: true).map(String.init)
            guard parts.count >= 2 else { continue }
            let head = parts[0]
            guard !head.isEmpty, head.count <= 8 else { continue }
            // 头有两种写法：
            //   · 字母开头：`SSIS` / `HND` / `T28`（字母里夹数字是厂牌自己的写法）
            //   · 数字开头：`1JUL-843` 这种是落盘序号挂在番号前面，把前导数字剥掉再认
            var name = head
            if name.first?.isNumber == true {
                name = String(name.drop { $0.isNumber })
            }
            guard name.count >= 2, name.count <= 6,
                  name.first?.isLetter == true,
                  name.contains(where: { $0.isLetter }) else { continue }
            let num = parts[1]
            guard num.count >= 2, num.count <= 5, num.allSatisfy({ $0.isNumber }) else { continue }
            let up = name.uppercased()
            if JavCode.reservedHead(up) { continue }
            return up + "-" + num
        }
        return nil
    }

    var displayTitle: String {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? code : t
    }

    /// 片名里已经带着番号时剥掉。
    /// 115 那批转存名本来就是「番号 + 片名」（`SSIS-001 長いタイトル…`），
    /// 卡片上番号已经单独显示一次，这里再去一遍才不重复。
    var titleWithoutCode: String {
        var t = displayTitle
        guard !code.isEmpty else { return t }
        let up = t.uppercased()
        let variants = [
            code,
            code.replacingOccurrences(of: "-", with: " "),
            code.replacingOccurrences(of: "-", with: ""),
            JavCode.matchKey(code),
            JavCode.matchKey(code).replacingOccurrences(of: "-", with: ""),
        ]
        for v in variants where !v.isEmpty {
            if up.hasPrefix(v.uppercased()) {
                t = String(t.dropFirst(v.count))
                break
            }
        }
        return t.trimmingCharacters(in: CharacterSet(charactersIn: " -_·|[]()【】"))
    }

    var coverURLString: String {
        coverPath
    }

    init?(json: [String: Any]) {
        guard let id = json["id"] as? String, !id.isEmpty else { return nil }
        self.id = id
        let rawTitle = (json["title"] as? String) ?? ""
        let rawFile = (json["fname"] as? String) ?? (json["file_name"] as? String) ?? ""
        self.title = rawTitle
        self.fileName = rawFile
        // 番号：来源给了就用来源的；没给（站上那几路片单经常不带）就从片名 / 真文件名里认。
        //
        // 2026-11-26：自检里 LTX 那一格 40 张卡有 6 张空着番号，写的是
        // `Ssis-503-u-ltx-4k`、`Miab-678 ltx`、`www 98t La@juq-773 Restored wm` 这种
        // ——名字里明明有番号，只是这一路片单没把 code 带过来。
        // 番号一空，卡片上就少一行字、封面按番号对不上、同一部片的 4K/1080 也并不到一起。
        let given = (json["code"] as? String) ?? ""
        let resolvedCode = given.isEmpty
            ? VideoItem.guessCode(title: rawTitle, fileName: rawFile)
            : given
        self.code = resolvedCode
        self.coverPath = (json["cover"] as? String) ?? ""
        self.date = (json["date"] as? String) ?? ""
        let givenTags = (json["tags"] as? [String]) ?? []
        let givenLabel = (json["label"] as? String) ?? ""
        // 标签自愈：日本番号的片被挂上欧美演员名（Melissa Stratton / Jessi Rae / Sophia Locke）。
        //
        // 这些条目都在 115 里那几个「演员名」文件夹下（LTX 破解的 DLDSS / WANZ / START 批量
        // 被塞进同一个目录），扫描按目录名打标，于是卡片上写着欧美演员、进了欧美区。
        // 认得出番号的是日本片，以番号为准：把演员名 / 欧美那套标清掉。
        let fixed = VideoItem.fixCrossLabelledTags(
            code: resolvedCode,
            tags: givenTags,
            label: givenLabel)
        self.tags = fixed.tags
        self.res = (json["res"] as? String) ?? ""
        self.playPath = (json["play"] as? String) ?? ""
        self.embedURL = (json["embed"] as? String) ?? ""
        self.source = (json["source"] as? String) ?? ""
        self.label = fixed.label
        self.duration = VideoItem.parseDuration(json["dur"])
        self.pageURL = (json["page"] as? String) ?? ""
        self.actress = (json["actress"] as? String) ?? ""
        self.actressAll = (json["actressAll"] as? [String]) ?? (((json["actress"] as? String) ?? "").isEmpty ? [] : [(json["actress"] as? String)!])
        self.sizeBytes = VideoItem.parseSize(json["size"])
        self.siteCover = (json["sitecover"] as? String) ?? ""
        self.seriesHint = (json["series"] as? String) ?? ""
        self.vgHint = (json["vg"] as? String) ?? ""
        self.pxH = VideoItem.parseSize(json["h"])
    }

    private static func parseSize(_ raw: Any?) -> Int {
        if let n = raw as? Int { return max(0, n) }
        if let d = raw as? Double { return max(0, Int(d)) }
        if let s = raw as? String { return max(0, Int(s) ?? 0) }
        return 0
    }

    private static func parseDuration(_ raw: Any?) -> Int {
        if let n = raw as? Int { return max(0, n) }
        if let d = raw as? Double { return max(0, Int(d)) }
        if let s = raw as? String {
            let parts = s.split(separator: ":").compactMap { Int($0) }
            guard !parts.isEmpty else { return 0 }
            var total = 0
            for p in parts { total = total * 60 + p }
            return total
        }
        return 0
    }
}

/// 分类。匹配规则贴着站上真实数据来，不瞎猜。
enum VaultCategory: String, CaseIterable, Identifiable {
    case latest
    /// 磁力库：独立一页（片单库每天抓的那批「无码高清」帖子），
    /// 排在主页第一格，进来的默认就是它，不再走「最新上架」那一大片。
    case magnet
    case western
    case star
    case jasna
    case lada
    case ltx
    case lada4k
    case ltx4k
    case missav
    case wumaweb
    case cloudLada
    case cloudLtx
    case cloud4k
    case cloudOther
    case domestic
    case cloud115
    case eu4k
    /// 115 里「电报卡卡欧美中文字幕视频」那个文件夹的资源，单独一格
    case kakaSub
    /// 115 里「LTX与LADA无码破解合集」那个文件夹的资源，单独一格
    case ltxLadaPack
    case eutvb
    /// 115 里「历年欧美TVB 4K 中文合集」那个文件夹的资源，单独一格
    case eutvbPack
    /// XXXClub：磁力站的 4K 片墙，点一下走 115 离线，下完直接播
    case xxxclub
    case melissa
    case jessi
    /// Sophia Locke 专题：一对一长片，全部 1080P 起，4K 优先。
    /// 条目不在片单里，在 `SophiaSpecial` 那份内置表里，走独立页面渲染。
    case sophia
    case milfy
    case local
    case favorite

    var id: String { rawValue }

    /// 这一格在「条目属于哪些区」那张位图里占的位。
    /// 一次切区要把整库过一遍，逐条跟十几个 case 比 `contains` 太贵；
    /// 先在后台把归属算成一张位图，主线程就只剩一次位与。
    var bit: UInt64 { VaultCategory.bitOf[self] ?? 0 }
    static let bitOf: [VaultCategory: UInt64] = {
        var out: [VaultCategory: UInt64] = [:]
        for (i, c) in VaultCategory.allCases.enumerated() { out[c] = 1 << UInt64(i) }
        return out
    }()

    var title: String {
        switch self {
        case .latest:      return "最新上架"
        case .magnet:      return "磁力库"
        case .western:     return "欧美大厂"
        case .star:        return "知名女优"
        case .jasna:       return "Jasna 无码破解"
        case .lada:        return "Lada 破解"
        case .ltx:         return "LTX 无码破解"
        case .lada4k:      return "Lada 4K 原档"
        case .ltx4k:       return "LTX 4K 原档"
        case .missav:      return "MissAV 无码破解"
        case .wumaweb:       return "全网无码"
        case .cloudLada:   return "115·Lada"
        case .cloudLtx:    return "115·LTX"
        case .cloud4k:     return "115·4K无码"
        case .cloudOther:  return "115·无码破解"
        case .domestic:    return "国产"
        case .cloud115:    return "115 库"
        case .eu4k:        return "欧美 4K"
        case .kakaSub:     return "卡卡欧美中文字幕"
        case .ltxLadaPack: return "LTXDA 合集"
        case .eutvb:       return "欧美TVB"
        case .eutvbPack:   return "欧美TVB 中文合集"
        case .xxxclub:     return "XXXClub 在线"
        case .melissa:     return "Melissa Stratton"
        case .jessi:       return "Jessi Rae"
        case .sophia:      return "Sophia Locke"
        case .milfy:       return "MILFY"
        case .local:       return "本地视频"
        case .favorite:    return "我的收藏"
        }
    }

    var icon: String {
        switch self {
        case .latest:      return "sparkles"
        case .magnet:      return "link"
        case .western:     return "globe.americas"
        case .star:        return "star.circle.fill"
        case .jasna:       return "flame.fill"
        case .lada:        return "flame"
        case .ltx:         return "bolt"
        case .lada4k:      return "4k.tv"
        case .ltx4k:       return "4k.tv"
        case .missav:      return "film.stack"
        case .wumaweb:       return "globe.asia.australia"
        case .cloudLada:   return "cloud"
        case .cloudLtx:    return "cloud.bolt"
        case .cloud4k:     return "cloud.fill"
        case .cloudOther:  return "cloud.fill"
        case .domestic:    return "flag"
        case .cloud115:    return "icloud"
        case .eu4k:        return "4k.tv"
        case .kakaSub:     return "captions.bubble"
        case .ltxLadaPack: return "square.stack.3d.up"
        case .eutvb:       return "tv"
        case .eutvbPack:   return "play.tv"
        case .xxxclub:     return "bolt.horizontal"
        case .melissa:     return "sparkles.rectangle.stack"
        case .jessi:       return "flame.fill"
        case .sophia:      return "heart.circle.fill"
        case .milfy:       return "crown.fill"
        case .local:       return "folder.badge.plus"
        case .favorite:    return "heart.fill"
        }
    }

    /// 收藏要看外部状态，单独处理
    func matches(_ item: VideoItem, favorites: Set<String>) -> Bool {
        switch self {
        case .latest:
            return true
        case .magnet:
            // 磁力库不在片单里，条目另有一份数据（MagnetLibrary），
            // 走独立视图渲染，所以这格按片单筛永远是 0，别去碰 items。
            return false
        case .western:
            // 七大厂 + 115 网盘里扫出来的欧美片（Brazzers / RickysRoom / 按日期命名那批）
            return item.isWesternContent
        case .star:
            // 站上预先筛过的那批：人气白人女优 + 熟女，黑人和大码的已经剔掉了
            return item.tags.contains("知名女优")
        case .jasna:
            // 日本区两大源之一：非 LTX 的那批无码破解（站上打的 Jasna 标）。
            // 判定结果在 facts 里按条目缓存，切区时不做闭包遍历。
            return item.facts.isJasna
        case .lada:
            return item.tags.contains("Lada") || item.playPath.contains("/lada")
        case .ltx:
            // 日本区两大源之一：LTX 系（含 LTX 4K）
            return item.facts.isLTX
        case .lada4k:
            return item.tags.contains("Lada4K")
        case .ltx4k:
            return item.tags.contains("LTX4K")
        case .missav:
            return item.source == "missav" || item.tags.contains("MissAV")
        case .wumaweb:
            // 全网无码专区：javmix モザイク除去 / javtiful Uncensored 这些公开专区抓来的
            return item.source == "wumaweb" || item.tags.contains("全网无码")
        case .cloudLada:
            return item.tags.contains("115·Lada")
        case .cloudLtx:
            return item.tags.contains("115·LTX")
        case .cloud4k:
            return item.tags.contains("115·4K无码")
        case .cloudOther:
            return item.tags.contains("115·无码破解")
        case .domestic:
            return item.tags.contains("国产")
        case .cloud115:
            return item.source == "115"
        case .eu4k:
            // 欧美 4K：欧美片里所有真 4K。
            // 以前只认老库迁移时补的「欧美4K」标签，站上那 800 多部 4K 全被挡在外面，
            // 这一格基本是空的；现在直接按画质判。
            return item.isWesternContent && item.is4KQuality
        case .kakaSub:
            // 卡卡欧美中文字幕：收的是 115 里「电报卡卡欧美中文字幕视频」那个文件夹的资源。
            // 扫网盘时按目录名给每一条打标，这里只认这个标——别区的片不会混进来。
            return item.tags.contains(VideoItem.kakaTag)
        case .ltxLadaPack:
            // LTX&LADA 合集：115 里那个合集文件夹的镜像。
            // 扫网盘时整块目录给了这个标，这里只认它——别的区的片不会混进来。
            return item.tags.contains(VideoItem.packTag)
        case .eutvb:
            // 欧美TVB = 8 大厂的新片专区，只放 4K。
            //
            // 以前这格是「标签里有 欧美TVB / MILFY 就收」，于是 115 扫进来的普通欧美片、
            // 别家厂牌、1080 的、甚至没厂牌的散片全挤在这儿，翻起来跟「欧美大厂」那格没区别。
            // 现在只认两件事：片名自己说得清是哪一家 + 是 4K。
            //   · 厂牌用的是 item.strictStudio（只看片名 / 真文件名 / 番号，不看标签）——
            //     标签那一路上游只要写错一次，杂牌片就会一路混进这个专区（实测
            //     `ExploitedTeens 26 11 21 Jojo` 被标成 Deeper 混了进来）。
            //   · 4K 用的是 is4KQuality（res 字段 + 4K 标签 + 4K 播放路径，三路认）
            // Slayed / Vixen Plus 照旧不算，别人家的厂牌名也算不出来。
            // 周更落地目录（2026欧美TVB4K合集）里的片：这是用户指定的来源目录，
            // 只要躺在里面、而且是 4K，就进这一区（不因为官网总账没收录而漏掉）。
            // 周更落地目录（2026欧美TVB4K合集）里的片：这是用户指定的来源目录，
            // 只要躺在里面就进这一区。
            //
            // 以前这里还要过一道「必须探到 4K」：目录里那些片 115 没报分辨率、
            // 片名也没写 2160p 的，就被判成「不是 4K」直接不进区 ——
            // 用户看到的就是「周更目录里的片一条都没多出来，跟老版本一样」。
            // 目录名本身已经写明是 4K 合集，这一道就不再当门用。
            if item.tags.contains(VideoItem.weeklyTag) { return true }
            guard !item.strictStudio.isEmpty else { return false }
            // 115 里「历年欧美TVB 4K 中文合集」那个文件夹的片有自己一格，
            // 不再同时挤进这儿（同一部片两处出现，翻起来会以为重复入库了）。
            if item.tags.contains(VideoItem.eutvbPackTag) { return false }
            // 这个区的定义就是「8 系列的 4K 新片」，只看 4K，不再挂开关。
            // 以前挂了个 `eutvbOnly4K` 的偏好：只要那个开关被关过一次（老版本默认 false），
            // 这一区就会连 1080 一起铺出来，卡片上明写着 1080P 还躺在 4K 区里。
            return item.is4KQuality
        case .eutvbPack:
            // 115 里「历年欧美TVB 4K 中文合集」那个文件夹：整块镜像成一格。
            // 只认扫盘时按目录打的那个标 —— 以后往文件夹里丢什么，这一格就多什么，
            // 不看片名、不按厂牌猜，别的区的片也不会混进来。
            return item.tags.contains(VideoItem.eutvbPackTag)
        case .xxxclub:
            // 这一区不吃商品库：片全在 XxxClub 自己的片墙里，主屏用专门页面渲染。
            // 这里返回 false 是为了别让 store 那边的筛选把它当普通区算一遍。
            return false
        case .melissa:            // 115 网盘里她的全部资源：4K 与 1080 都收。
            // 同一部片多版本在库里由 reconcile 归并成一条（中字 > 画质 > 体积），
            // 所以这里不再按 1080 挡，否则只有 1080 的新作会整条看不见。
            return item.tags.contains("Melissa Stratton")
        case .jessi:
            return item.tags.contains("Jessi Rae")
        case .sophia:
            // 跟磁力库 / XXXClub 一样：条目不在片单里，这一格有专门页面渲染。
            // 这里返回 false，别让 store 把整库片当她的片筛一遍。
            return false
        case .milfy:
            return item.tags.contains("MILFY") || item.label.uppercased() == "MILFY"
        case .local:
            return item.source == "local"
        case .favorite:
            return favorites.contains(item.id)
        }
    }
}

/// 主屏筛选条里的画质
enum QualityFilter: String, CaseIterable, Identifiable {
    case all
    case uhd
    case fhd

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return "全部画质"
        case .uhd: return "4K"
        case .fhd: return "1080P"
        }
    }

    func matches(_ item: VideoItem) -> Bool {
        switch self {
        case .all: return true
        case .uhd:
            return item.res.uppercased().contains("4K") || item.playPath.contains("/4k/")
        case .fhd:
            let hay = (item.res + " " + item.title + " " + item.tags.joined(separator: " ")).lowercased()
            return hay.contains("1080") || hay.contains("fhd")
        }
    }
}

/// 观看记录
struct WatchRecord: Codable, Hashable {
    var position: Double
    var duration: Double
    var updated: Date

    var progress: Double {
        guard duration > 0.5 else { return 0 }
        return min(1, max(0, position / duration))
    }
}

// MARK: - 本地视频

extension VideoItem {
    /// `yyyy-MM-dd` 那一个日期串。
    ///
    /// 以前每条本地片都现造一个 DateFormatter —— 一千条就是一千个，
    /// 建一个就得几百微秒，全砸在启动那几秒上。现在共用一个，加把锁就够。
    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()
    private static let dayLock = NSLock()

    static func dayString(_ d: Date) -> String {
        dayLock.lock()
        defer { dayLock.unlock() }
        return dayFormatter.string(from: d)
    }

    /// 本地文件（Files 导入 / Filza 拷进来的）转成片单条目
    init?(local url: URL, thumb: String? = nil) {
        let base = url.deletingPathExtension().lastPathComponent
        guard !base.isEmpty else { return nil }

        let hay = base.lowercased()
        var res = ""
        if hay.contains("2160") || hay.contains("4k") || hay.contains("uhd") {
            res = "4K"
        } else if hay.contains("1080") || hay.contains("fhd") {
            res = "1080P"
        } else if hay.contains("720") {
            res = "720P"
        }

        var title = base.replacingOccurrences(of: "_", with: " ")
                      .replacingOccurrences(of: ".", with: " ")
        title = title.replacingOccurrences(of: "  ", with: " ")
        if title.count > 90 { title = String(title.prefix(90)) + "…" }

        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let mdate = (attrs?[.modificationDate] as? Date) ?? Date()

        var tags = ["本地"]
        if !res.isEmpty { tags.append(res) }

        self.id = "local:" + LocalLibrary.stableKey(url.path)
        self.title = title
        self.fileName = url.lastPathComponent
        self.code = ""
        self.coverPath = thumb ?? ""
        self.date = Self.dayString(mdate)
        self.tags = tags
        self.res = res
        self.playPath = url.path
        self.embedURL = ""
        self.source = "local"
        self.label = "本地"
        self.duration = 0
        self.pageURL = ""
        self.actress = ""
        self.actressAll = []
        self.sizeBytes = (attrs?[.size] as? Int) ?? 0
    }
}
