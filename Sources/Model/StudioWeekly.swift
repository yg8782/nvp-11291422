import Foundation
import Combine

/// 欧美 8 大厂 · 每周自动上新。
///
/// 一条龙：磁力站按厂抓新片（只要 4K，没有才退 1080）→ 丢进 115 云下载 →
/// 下完拿到文件 → 生成卡片，进「欧美TVB」区，点开就是 115 直链播放。
///
/// 触发方式：App 打开 / 回到前台时检查一次，距上次满 7 天才真跑。
/// 之所以不做后台常驻：iOS 的后台会被系统掐，写个「后台跑」等于骗人。
/// 前台跑最稳，一部片从提交到能播通常十几分钟到几小时（看 115 的离线速度）。
@MainActor
final class StudioWeekly: ObservableObject {

    static let shared = StudioWeekly()

    // MARK: - 对外状态（界面直接读）

    @Published private(set) var running = false
    @Published private(set) var phase = ""
    @Published private(set) var lastNote = ""
    /// 已提交 / 已完成的片
    @Published private(set) var records: [Record] = []
    /// 能进片库的（已经有 115 文件 id 的）
    @Published private(set) var items: [VideoItem] = []
    /// 最近一次检查新增了几部
    @Published private(set) var lastNewCount = 0
    /// 这一趟每家厂各抓到几条。设置页直接显示——哪家是 0 一眼看得出来，
    /// 不用再对着「抓到 24 部」猜「为什么只有 Tushy / Deeper 有新片」。
    @Published private(set) var studioStats: [String: Int] = [:]
    /// 按厂搜搜空以后，从「4K 最新列表」兜底补了几条
    @Published private(set) var lastBrowseNote = ""

    struct Record: Codable, Identifiable {
        var infohash: String
        var title: String
        var studio: String
        var quality: String
        var date: String
        var magnet: String
        var submittedAt: Double
        /// 0 已提交 · 1 下载中 · 2 已完成 · -1 失败
        var status: Int
        /// 115 那边完成后的文件 id（pickcode）。
        /// 老版本这里存的是 cid（纯数字），播不了——靠 harvest / 「修复入库」重解析成真 pickcode。
        var fileID: String
        /// 网盘里那个文件的真名（字幕匹配、卡片显示都靠它）
        var fname: String? = nil
        /// 磁力站详情页上那张封面大图的地址。
        /// 有了它，欧美这批入库后封面直接就能显示；老记录没有这个字段，走「补封面」补。
        var cover: String? = nil
        var note: String

        var id: String { infohash }
        var done: Bool { status == 2 && !fileID.isEmpty }

        var statusText: String {
            if done { return "可播放" }
            if status == -1 { return "失败" }
            if status == 1 { return "下载中" }
            return "排队中"
        }
    }

    // MARK: - 配置

    private enum Key {
        static let enabled = "nv.weekly.enabled"
        static let site = "nv.weekly.site"
        static let template = "nv.weekly.template"
        static let interval = "nv.weekly.interval"
        static let studios = "nv.weekly.studios"
        static let allow4K = "nv.weekly.allow4k"
        static let allow1080 = "nv.weekly.allow1080"
        static let cid = "nv.weekly.cid"
        static let folder = "nv.weekly.folder"
        static let folderCached = "nv.weekly.folderCached"
        static let min4KMB = "nv.weekly.min4kmb"
        static let maxPerRun = "nv.weekly.max"
        static let lastCheck = "nv.weekly.lastCheck"
        static let records = "nv.weekly.records"
        static let intervalMigrated = "nv.weekly.intervalMigrated"
    }

    static var enabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: Key.enabled) == nil { return true }
            return UserDefaults.standard.bool(forKey: Key.enabled)
        }
        set { UserDefaults.standard.set(newValue, forKey: Key.enabled) }
    }

    /// 磁力站地址（原始输入，可以逗号/换行分隔写多个）。
    /// 这类站三天两头换域名，写死一个等于每次换域名就得升一次客户端，所以做成可改 + 可配多个；
    /// 但「内置那一份」永远在 MagnetSites 里兜底：输入框被清空、或者手打串了，都会回落过去。
    static var siteRaw: String {
        get { SiteConfig.raw("xxxclub.hosts") }
        set {
            SiteConfig.set("xxxclub.hosts", newValue)
            // 老键清掉：只留一份配置，不然设置页「恢复内置」之后地址还是老的
            UserDefaults.standard.removeObject(forKey: Key.site)
            UserDefaults.standard.synchronize()
        }
    }

    /// 拆成地址列表。抓的时候按顺序逐个试，第一个能出片的就是这次的源。
    static var sites: [String] {
        SiteConfig.values("xxxclub.hosts")
    }

    /// 每个站验证过的搜索路径模板（站不同路径不同，「测一下」时会自动试出来）
    static var templates: [String: String] {
        get {
            guard let d = UserDefaults.standard.data(forKey: Key.template),
                  let m = try? JSONDecoder().decode([String: String].self, from: d) else { return [:] }
            return m
        }
        set {
            if let d = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(d, forKey: Key.template)
            }
        }
    }

    /// 界面上显示用的：第一个站的模板
    static var template: String {
        get { templates[normalized(sites.first ?? "")] ?? "" }
        set {
            var m = templates
            let key = normalized(sites.first ?? "")
            m[key] = newValue
            templates = m
        }
    }

    static func normalized(_ raw: String) -> String {
        guard let u = MagnetCrawler.normalizeBase(raw) else { return raw }
        return u.absoluteString
    }

    /// 拿一个 infohash 去站上把它找回来（收藏里只剩哈希的那种用）。
    ///
    /// 本地片单缓存里有的，调用方（收藏页那一套）早就认出来了；走到这儿
    /// 就是本地一张卡都翻不出来，只能按哈希去站上查一次详情页。
    /// 站点按配置的候选域名逐个试，第一个给出东西的就用。
    static func lookupHash(_ hash: String,
                           onPhase: @escaping (String) -> Void = { _ in }) async -> MagnetHit? {
        let raw = hash.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        let list = sites
        guard !list.isEmpty else { return nil }
        for base in list {
            let key = normalized(base)
            var tpl = templates[key] ?? ""
            if tpl.isEmpty {
                let c = MagnetCrawler()
                let r = await c.probe(base: base, query: "Blacked", budget: 60)
                if r.ok {
                    tpl = r.template
                    var m = templates
                    m[key] = tpl
                    templates = m
                }
            }
            guard !tpl.isEmpty else { continue }
            let crawler = MagnetCrawler()
            crawler.onPhase = onPhase
            if let h = await crawler.lookup(hash: raw, base: base, template: tpl) {
                return h
            }
        }
        return nil
    }

    /// 隔多久检查一次（天）。默认 1 天 = 每次打开 App 看到的是「今天的新片」。
    ///
    /// 以前默认 7 天，8 家厂一周下来攒二三十部，打开时还得等满 7 天才跑，
    /// 表现就是「新片老不来」。抓取本身走站上列表 + 只对要的那几条开详情页，
    /// 一天一次不会把站打懵。
    /// 老版本存过「7」（那是当时的默认值，不是用户选的）→ 升上来时迁一次到 1 天。
    static var intervalDays: Int {
        get {
            let v = UserDefaults.standard.integer(forKey: Key.interval)
            if !UserDefaults.standard.bool(forKey: Key.intervalMigrated) {
                UserDefaults.standard.set(true, forKey: Key.intervalMigrated)
                if v == 0 || v == 7 {
                    UserDefaults.standard.set(1, forKey: Key.interval)
                    return 1
                }
            }
            return v <= 0 ? 1 : v
        }
        set { UserDefaults.standard.set(max(1, newValue), forKey: Key.interval) }
    }

    /// 8 大厂。跟主屏「欧美TVB」那排厂商筛选同一份（VideoItem.studios）。
    static var studios: [String] {
        get { UserDefaults.standard.stringArray(forKey: Key.studios) ?? VideoItem.studios }
        set { UserDefaults.standard.set(newValue, forKey: Key.studios) }
    }

    /// 只收 4K。「欧美TVB」这一区的定位就是 8 大厂的新片 + 4K，所以默认只抓 4K，
    /// 不再拿 1080 兜底——否则抓一部 1080 进来，这一区（只放 4K）里又看不见它，
    /// 白白在 115 里占一份空间。想放宽就在设置里自己打开下面那条。
    static var allow4K: Bool {
        get {
            if UserDefaults.standard.object(forKey: Key.allow4K) == nil { return true }
            return UserDefaults.standard.bool(forKey: Key.allow4K)
        }
        set { UserDefaults.standard.set(newValue, forKey: Key.allow4K) }
    }

    /// 没有 4K 时收 1080P。默认关（v291 起）。
    static var allow1080: Bool {
        get {
            if UserDefaults.standard.object(forKey: Key.allow1080) == nil { return false }
            return UserDefaults.standard.bool(forKey: Key.allow1080)
        }
        set { UserDefaults.standard.set(newValue, forKey: Key.allow1080) }
    }

    /// 离线保存目录（"0" = 网盘根目录）
    static var saveCid: String {
        get { UserDefaults.standard.string(forKey: Key.cid) ?? "0" }
        set { UserDefaults.standard.set(newValue, forKey: Key.cid) }
    }

    /// 8 大厂新片在 115 里存到哪个文件夹（按名字找，找不到就自动新建）。
    /// 留空 = 存在网盘根目录。名字一改，之前解析出来的目录 id 就作废，下次跑的时候重新找。
    static var folderName: String {
        get {
            guard let s = UserDefaults.standard.string(forKey: Key.folder) else { return defaultFolderName }
            return s
        }
        set {
            let v = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            UserDefaults.standard.set(v, forKey: Key.folder)
            UserDefaults.standard.removeObject(forKey: Key.cid)
            UserDefaults.standard.removeObject(forKey: Key.folderCached)
        }
    }

    /// 当前 cid 对应的那个文件夹名（名字改了就不再认老 cid）
    static var cachedFolderName: String {
        get { UserDefaults.standard.string(forKey: Key.folderCached) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: Key.folderCached) }
    }

    /// 默认的存放文件夹名
    static let defaultFolderName = "2026欧美TVB4K合集"

    /// 「4K」的体积下限（MB）。低于这个数的一律不当 4K 收——几百兆的种子就是 480p 挂了张 4K 的皮。
    static var min4KMB: Int {
        get {
            let v = UserDefaults.standard.integer(forKey: Key.min4KMB)
            return v > 0 ? v : 1500
        }
        set { UserDefaults.standard.set(max(300, min(8000, newValue)), forKey: Key.min4KMB) }
    }

    /// 收 4K 时用的字节门槛
    static var min4KBytes: Int64 { Int64(min4KMB) * 1_048_576 }

    /// 一次最多提交几个任务（一次丢几十个进去容易被风控）
    static var maxPerRun: Int {
        get {
            let v = UserDefaults.standard.integer(forKey: Key.maxPerRun)
            return v <= 0 ? 24 : v
        }
        set { UserDefaults.standard.set(max(1, min(80, newValue)), forKey: Key.maxPerRun) }
    }

    static var lastCheck: Double {
        get { UserDefaults.standard.double(forKey: Key.lastCheck) }
        set { UserDefaults.standard.set(newValue, forKey: Key.lastCheck) }
    }

    // MARK: - 初始化

    private init() {
        records = Self.loadRecords()
        rebuildItems()
    }

    private static func loadRecords() -> [Record] {
        guard let d = UserDefaults.standard.data(forKey: Key.records),
              let list = try? JSONDecoder().decode([Record].self, from: d) else { return [] }
        return list
    }

    private func save() {
        if let d = try? JSONEncoder().encode(records) {
            UserDefaults.standard.set(d, forKey: Key.records)
        }
        rebuildItems()
    }

    private func rebuildItems() {
        var out: [VideoItem] = []
        for r in records where r.done {
            guard let it = Self.makeItem(r) else { continue }
            out.append(it)
        }
        items = out.sorted { $0.date > $1.date }
    }

    private static func makeItem(_ r: Record) -> VideoItem? {
        guard !r.fileID.isEmpty else { return nil }
        var tags = ["欧美TVB", "周更"]
        if !r.studio.isEmpty { tags.append(r.studio) }
        if !r.quality.isEmpty { tags.append(r.quality) }
        if r.quality == "4K" { tags.append("4K") }
        // 115 那边报的真实分辨率不是 4K 的，卡片上直接把「低画质」挂出来，
        // 不要再让一张标着 4K 的卡片点进去发现是 480
        if r.done, r.quality == "720P" || r.quality == "标清" { tags.append("低画质") }
        let json: [String: Any] = [
            "id": r.fileID,
            "title": r.title,
            "fname": r.fname ?? "",
            "code": "",
            "cover": r.cover ?? "",
            "date": r.date,
            "tags": tags,
            "res": r.quality,
            "play": "",
            "page": "",
            "source": "115",
            "label": "欧美TVB",
            "dur": 0
        ]
        return VideoItem(json: json)
    }

    // MARK: - 概览文案

    var overview: String {
        let last = Self.lastCheck
        guard last > 0 else { return "还没跑过" }
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        let when = f.string(from: Date(timeIntervalSince1970: last))
        let doneCount = records.filter { $0.done }.count
        let wait = records.filter { !$0.done && $0.status >= 0 }.count
        return "Vixen Group · 8 个系列（官网核验）· 上次检查 \(when) · 已入库 \(doneCount) 部 · 离线中 \(wait) 部"
    }

    var dueNow: Bool {
        guard Self.enabled else { return false }
        let last = Self.lastCheck
        if last <= 0 { return true }
        return Date().timeIntervalSince1970 - last >= Double(Self.intervalDays) * 86400
    }

    // MARK: - 触发

    /// App 打开 / 回前台时调。没到期就只把没下完的收割一下，绝不空跑抓取。
    func checkIfDue() async {
        guard Self.enabled else { return }
        if dueNow { await runNow() }
        else { await harvest() }
    }

    func runNow() async {
        guard !running else { return }
        guard Self.enabled else { lastNote = "周更已经关掉了"; return }
        guard Cloud115OfflineSelf.canRun else {
            lastNote = "115 还没登录，先登上网盘再跑"
            return
        }

        running = true
        defer { running = false }
        lastNote = ""
        let before = records.count

        // ① 抓
        phase = "去站点抓 8 大厂的新片…"
        let hits = await fetchAll()

        // ② 挑没提交过的
        let known = Set(records.map { $0.infohash })
        var fresh = hits.filter { !known.contains($0.infohash) }
        fresh.sort { a, b in
            if a.is4K != b.is4K { return a.is4K }
            return a.date > b.date
        }
        fresh = Array(fresh.prefix(Self.maxPerRun))

        if fresh.isEmpty {
            Self.lastCheck = Date().timeIntervalSince1970
            lastNewCount = 0
            phase = ""
            let detail = VideoItem.studios
                .map { "\($0) \(studioStats[$0] ?? 0)" }
                .joined(separator: " · ")
            let zeroOnes = VideoItem.studios.filter { (studioStats[$0] ?? 0) == 0 }
            var ls: [String] = []
            ls.append(hits.isEmpty
                      ? "站点这次没给新片（或抓取没通，看下面的自测）"
                      : "抓到的都已经在库里了")
            ls.append("各家抓到：\(detail)")
            if !lastBrowseNote.isEmpty { ls.append(lastBrowseNote) }
            if !zeroOnes.isEmpty {
                ls.append("这次 \(zeroOnes.joined(separator: "、")) 一台新片都没有——站上这会儿没这批 4K 片，或者搜索没覆盖到；过一天再点「现在就跑一次」看看")
            }
            lastNote = ls.joined(separator: "\n")
            return
        }

        // ③ 提交 115 云下载（落进「2026欧美TVB4K合集」，没有就当场建一个）
        phase = "在 115 里找存放文件夹…"
        let target = await ensureSaveFolder()
        var okCount = 0
        var failNote = ""
        for (i, h) in fresh.enumerated() {
            phase = "提交到 115 云下载 \(i + 1)/\(fresh.count)…"
            let r = await Cloud115Offline.shared.submit(magnet: h.magnet, cid: target.cid)
            if r.ok {
                okCount += 1
                records.append(Record(infohash: h.infohash, title: h.title,
                                      studio: h.studio, quality: h.quality, date: h.date,
                                      magnet: h.magnet,
                                      submittedAt: Date().timeIntervalSince1970,
                                      status: 0, fileID: "", cover: h.cover.isEmpty ? nil : h.cover,
                                      note: ""))
            } else {
                failNote = r.note
                // 同一个错连撞三个就别再打了，容易把账号打成风控
                if i >= 2 && okCount == 0 { break }
            }
            save()
        }

        Self.lastCheck = Date().timeIntervalSince1970
        lastNewCount = records.count - before
        phase = ""
        // 每家抓了几条写进状态里：一部都没抓到的厂单独点出来，
        // 免得又变成「看着有 8 大厂，实际只有 Tushy / Deeper 在更新」
        let detail = VideoItem.studios
            .map { "\($0) \(studioStats[$0] ?? 0)" }
            .joined(separator: " · ")
        let zeroOnes = VideoItem.studios.filter { (studioStats[$0] ?? 0) == 0 }
        var lines: [String] = []
        if okCount > 0 {
            lines.append("抓到 \(fresh.count) 部，已提交 \(okCount) 部到 115（\(target.note)），下完自动进「欧美TVB」")
        } else {
            lines.append("抓到了但没提交成功：" + (failNote.isEmpty ? "115 那边没接" : failNote))
        }
        lines.append("各家抓到：\(detail)")
        if !lastBrowseNote.isEmpty { lines.append(lastBrowseNote) }
        if !zeroOnes.isEmpty {
            lines.append("这次 \(zeroOnes.joined(separator: "、")) 一台新片都没有——站上这会儿没这批 4K 片，或者搜索没覆盖到；过一天再点「现在就跑一次」看看")
        }
        lastNote = lines.joined(separator: "\n")
        save()
    }

    // MARK: - 115 存放文件夹

    /// 8 大厂新片要落进 115 的哪个文件夹。名字在设置页能改；
    /// 找不到就在根目录按这个名字建一个，cid 存下来，之后直接用。
    func ensureSaveFolder() async -> (cid: String, note: String) {
        let name = Self.folderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            return (Self.saveCid.isEmpty ? "0" : Self.saveCid, "115 根目录")
        }
        // 已经解析过、而且名字没改过，就直接用（每跑一次都去列目录太慢）
        let cached = Self.saveCid
        if !cached.isEmpty, cached != "0", Self.cachedFolderName == name {
            return (cached, "115 / \(name)")
        }
        let r = await Cloud115.shared.folder(named: name)
        guard !r.cid.isEmpty else {
            // 建不出来也别把片丢了：退回原来的目录，把原因写在状态里
            return (Self.saveCid.isEmpty ? "0" : Self.saveCid,
                    "「\(name)」没建成（\(r.note)），这次先放原目录")
        }
        Self.saveCid = r.cid
        Self.cachedFolderName = name
        return (r.cid, "115 / \(name)\(r.created ? "（这次新建的）" : "")")
    }

    /// 已经知道、而且名字没改过的存放目录（不建、不列目录，纯粹读缓存）。
    /// 收割完要立刻把子文件夹拍平，用得上它。
    static func savedFolderCid() -> String? {
        let name = folderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, cachedFolderName == name else { return nil }
        let cid = saveCid
        guard !cid.isEmpty, cid != "0" else { return nil }
        return cid
    }

    /// 设置页那颗「建好 / 找出文件夹」：把结果原样给人看
    func prepareFolderNow() async -> String {
        let r = await ensureSaveFolder()
        let name = Self.folderName.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty {
            return "没填文件夹名，8 大厂新片会直接存进 115 根目录"
        }
        if r.cid.isEmpty || r.cid == "0" {
            return "\(r.note)。检查一下 115 是不是登着，或者换个文件夹名再试"
        }
        return "\(r.note)。以后 8 大厂的新片都往这里丢（网盘里每部片会是一个以片名命名的子文件夹，115 云下载本来就这么建）"
    }

    /// 设置页那颗「把已有的也挪进去」：库里已经下完的 8 大厂片，
    /// 在网盘里按片名找到、挪进那个合集文件夹。以前下的那些都在根目录散着。
    /// 找不到 / 挪不动的照实报数，不假装全挪了。
    func tidyLibrary(max count: Int = 40) async -> String {
        guard Cloud115OfflineSelf.canRun else { return "115 还没登录，先登上网盘再整理" }
        let name = Self.folderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return "先在上面把文件夹名填上（比如 \(Self.defaultFolderName)），再点这个" }
        let target = await ensureSaveFolder()
        guard !target.cid.isEmpty, target.cid != "0" else {
            return "\(target.note)。文件夹没拿到，先把 115 登录和文件夹名弄好"
        }
        let list = records.filter { $0.done }
        guard !list.isEmpty else { return "库里还没有下载完成的片" }

        var moved = 0, miss = 0, failed = 0, cleaned = 0
        var failNote = ""
        let batch = Array(list.prefix(max(1, count)))
        for (n, r) in batch.enumerated() {
            phase = "整理已入库的片 \(n + 1)/\(batch.count)…"
            if n > 0 { try? await Task.sleep(nanoseconds: 700_000_000) }
            let full = r.fname ?? r.title
            let found = await Cloud115.shared.fileIDs(matching: Self.shortQuery(full))
            let flatKey = MagnetParse.flatLower(full)
            var fids: [String] = []
            var oldParents = Set<String>()
            for f in found {
                let flat = MagnetParse.flatLower(f.name)
                guard flat.count > 8 else { continue }
                if flat.contains(String(flatKey.prefix(24))) || flatKey.contains(String(flat.prefix(24))) {
                    fids.append(f.fid)
                    if !f.parent.isEmpty, f.parent != "0", f.parent != target.cid { oldParents.insert(f.parent) }
                }
            }
            if fids.isEmpty { miss += 1; continue }
            let res = await Cloud115.shared.move(fids: fids, to: target.cid)
            moved += res.ok
            if res.ok < fids.count {
                failed += 1
                if failNote.isEmpty { failNote = res.note }
                continue
            }
            // 老的那层「一部片一个文件夹」里现在只剩说明 txt 和样图了，整层删掉
            for p in oldParents {
                cleaned += await cleanLeftoverFolder(p, keep: target.cid)
            }
        }
        phase = ""
        var ls = ["整理到「\(name)」：挪进去 \(moved) 个文件"]
        if miss > 0 { ls.append("\(miss) 部在网盘里没搜到（可能名字对不上，或者已经挪过了）") }
        if failed > 0 { ls.append("\(failed) 部没挪动：" + (failNote.isEmpty ? "115 没接" : failNote)) }
        if cleaned > 0 { ls.append("老的那 \(cleaned) 个空文件夹（只剩说明文件的）也删了") }
        if list.count > batch.count { ls.append("还有 \(list.count - batch.count) 部没整理，再点一次接着来") }
        lastNote = ls.joined(separator: "\n")
        return lastNote
    }

    /// 老的那层子文件夹：视频挪走以后只剩说明 txt / 样图，整层删掉。
    /// 只要里面还识别得出视频，或者东西太多（像是用户自己整理的目录），一律不碰。
    private func cleanLeftoverFolder(_ cid: String, keep: String, parent: String = "0") async -> Int {
        guard !cid.isEmpty, cid != "0", cid != keep else { return 0 }
        let items = await Cloud115.shared.rawItems(cid: cid, maxPages: 2)
        guard !items.isEmpty, items.count <= 20 else { return 0 }
        guard !items.contains(where: { !$0.isFolder && Cloud115.isVideoName($0.name) }) else { return 0 }
        guard !items.contains(where: { $0.isFolder }) else { return 0 }
        // 父目录要传对：老的那批在根上（"0"），合集里拍平出来的空壳在合集里。
        // 以前一律写 "0"，撞上合集里的空壳就可能删不掉。
        let d = await Cloud115.shared.deleteItems(fids: [cid], parent: parent)
        return d.ok > 0 ? 1 : 0
    }

    /// 设置页那颗「只留视频」：把合集的子文件夹拍平、说明 txt / 样图删掉，
    /// 让那个文件夹里一部片就是一个视频文件，别的什么都不剩。
    func tidyVideoOnly(maxFolders: Int = 10) async -> String {
        guard Cloud115OfflineSelf.canRun else { return "115 还没登录，先登上网盘再整理" }
        let target = await ensureSaveFolder()
        guard !target.cid.isEmpty, target.cid != "0" else {
            return "\(target.note)。文件夹没拿到，先把 115 登录和文件夹名弄好"
        }
        phase = "把文件夹清成只剩视频…"
        let r = await Cloud115.shared.flattenToVideos(cid: target.cid, maxFolders: maxFolders)
        phase = ""
        var ls = ["「\(Self.folderName)」里：挪出视频 \(r.videos) 个、删掉子文件夹 \(r.removedFolders) 个、清掉说明文件 \(r.removedFiles) 个"]
        if !r.note.isEmpty { ls.append("还有没弄干净的：" + r.note) }
        if r.videos == 0 && r.removedFolders == 0 && r.removedFiles == 0 {
            ls = ["「\(Self.folderName)」里本来就是干净的：没有多余文件夹，也没有说明文件"]
        }
        lastNote = ls.joined(separator: "\n")
        return lastNote
    }

    /// 设置页那颗「散片收进合集」：把落在网盘别处（根目录、老的空壳文件夹里）的
    /// 8 大厂片揪回「2026欧美TVB4K合集」。
    ///
    /// 为什么需要它：115 云下载和移动偶尔会把文件落到网盘根目录（或者旧版本挪错地方），
    /// 于是你打开合集是空的，片却躺在根上。这个按钮就是「按名字认片 → 挪回来 → 核一遍」。
    func gatherStrays(max count: Int = 30) async -> String {
        guard Cloud115OfflineSelf.canRun else { return "115 还没登录，先登上网盘再整理" }
        let target = await ensureSaveFolder()
        guard !target.cid.isEmpty, target.cid != "0" else {
            return "\(target.note)。文件夹没拿到，先把 115 登录和文件夹名弄好"
        }
        let goal = max(1, count)
        var cands: [(fid: String, name: String, parent: String)] = []
        var seen = Set<String>()
        func add(_ fid: String, _ name: String, _ parent: String) {
            guard !fid.isEmpty, !seen.contains(fid) else { return }
            guard parent != target.cid, Cloud115.isVideoName(name) else { return }
            guard Self.looksLikeOurs(name) else { return }
            seen.insert(fid)
            cands.append((fid, name, parent))
        }

        // ① 根目录上散着的视频
        phase = "看网盘根目录上散着的片…"
        let root = await Cloud115.shared.rawItems(cid: "0", maxPages: 3)
        for it in root where !it.isFolder { add(it.fid, it.name, "0") }

        // ② 根上那些「一部片一个文件夹」的壳里套着的视频
        if cands.count < goal {
            for f in root where f.isFolder {
                guard cands.count < goal else { break }
                let inside = await Cloud115.shared.rawItems(cid: f.fid, maxPages: 1)
                for v in inside where !v.isFolder { add(v.fid, v.name, f.fid) }
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
        }

        // ③ 还差得多就把 8 家名字挨个搜一遍（散得更深的也能捞到）
        if cands.count < goal {
            for studio in VideoItem.studios {
                guard cands.count < goal else { break }
                phase = "按厂名搜网盘：\(studio)…"
                let hits = await Cloud115.shared.fileIDs(matching: studio)
                for h in hits { add(h.fid, h.name, h.parent) }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }

        guard !cands.isEmpty else {
            phase = ""
            lastNote = "网盘里没找到散在外面的 8 大厂片：根目录、根上的子文件夹、按厂名搜都翻过了。"
                + "要是你在 115 里另建过同名文件夹，去设置里点「对一下合集」看看是不是用错了那个。"
            return lastNote
        }

        let batch = Array(cands.prefix(goal))
        phase = "往「\(Self.folderName)」里收回 \(batch.count) 个文件…"
        _ = await Cloud115.shared.move(fids: batch.map { $0.fid }, to: target.cid)
        let check = await Cloud115.shared.ensureLanded(names: batch.map { $0.name }, in: target.cid)

        // 挪空的壳文件夹清掉（只删确认里面没视频的，父目录按它真实所在那层传）
        var cleaned = 0
        phase = "清掉被搬空的壳文件夹…"
        for p in Set(batch.map { $0.parent }) where p != "0" && p != target.cid {
            cleaned += await cleanLeftoverFolder(p, keep: target.cid, parent: "0")
        }
        phase = ""

        var ls: [String] = []
        if check.landed > 0 { ls.append("收回 \(check.landed) 个文件到「\(Self.folderName)」") }
        if !check.missing.isEmpty {
            let one = String(check.missing[0].prefix(26))
            ls.append("\(check.missing.count) 个没挪动（\(one)…）：115 没接，过一会儿再点一次")
        }
        if cleaned > 0 { ls.append("顺手清掉 \(cleaned) 个被搬空的文件夹") }
        if cands.count > batch.count { ls.append("还有 \(cands.count - batch.count) 个在外头，再点一次接着收") }
        if ls.isEmpty { ls = ["这次一个也没挪动，115 全挡回来了，过一会儿再试"] }
        lastNote = ls.joined(separator: "\n")
        return lastNote
    }

    /// 只收 8 大厂的片：别把你自己网盘里别的片子也一起搬进合集
    static func looksLikeOurs(_ name: String) -> Bool {
        if VideoItem.studios.contains(MagnetParse.studio(name)) { return true }
        let low = name.lowercased()
        return VideoItem.studios.contains { low.contains($0.lowercased().replacingOccurrences(of: " ", with: "")) }
    }

    /// 设置页那颗「对一下合集」：把合集文件夹现在的真实状态念出来。
    /// 最有用的是最后那行——网盘里有几个同名文件夹，我到底在往哪个里放。
    func diagnoseSaveFolder() async -> String {
        guard Cloud115OfflineSelf.canRun else { return "115 还没登录，先登上网盘再查" }
        let name = Self.folderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return "文件夹名是空的，现在会直接存到网盘根目录" }
        let target = await ensureSaveFolder()
        guard !target.cid.isEmpty, target.cid != "0" else {
            return "\(target.note)。文件夹没拿到，先把 115 登录和文件夹名弄好"
        }
        phase = "点一遍合集的现状…"
        let items = await Cloud115.shared.rawItems(cid: target.cid, maxPages: 2)
        let vids = items.filter { !$0.isFolder && Cloud115.isVideoName($0.name) }
        let folders = items.filter { $0.isFolder }
        let junk = items.count - vids.count - folders.count
        let dups = await Cloud115.shared.sameNameFolders(named: name)
        phase = ""

        var ls = ["「\(name)」里现在：\(vids.count) 个视频、\(folders.count) 个子文件夹、\(max(0, junk)) 个说明/样图"]
        if let big = vids.max(by: { $0.name.count < $1.name.count }) {
            ls.append("最近一条：\(String(big.name.prefix(44)))")
        }
        if dups.count > 1 {
            ls.append("网盘里有 \(dups.count) 个叫这个名字的文件夹，我往存了东西多那个里放（\(target.note)）。你在 115 里打开的如果是另一个空的，就点「散片收进合集」再核一次")
        }
        if vids.isEmpty && folders.isEmpty {
            ls.append("这个是空的。点「散片收进合集」把躺在别处的片收回来")
        }
        lastNote = ls.joined(separator: "\n")
        return lastNote
    }

    /// 设置页那颗「核一遍画质」：拿 115 报的真实宽高把库里标着 4K 的片核一遍，
    /// 实际是 480/720 的当场降级，卡片上挂「低画质」——不再挂着 4K 骗人。
    func verifyQuality(max count: Int = 10) async -> String {
        guard Cloud115OfflineSelf.canRun else { return "115 还没登录，先登上网盘再核" }
        let targets = records.indices.filter {
            records[$0].done && records[$0].quality == "4K" && !records[$0].fileID.isEmpty
        }
        guard !targets.isEmpty else {
            return "库里没有挂着 4K 的片，或者都已经核过了（核过的会显示真实分辨率）"
        }
        var real4K = 0, down = 0, unknown = 0
        for (n, i) in targets.prefix(max(1, count)).enumerated() {
            phase = "核画质 \(n + 1)/\(min(count, targets.count))…"
            if n > 0 { try? await Task.sleep(nanoseconds: 500_000_000) }
            guard let m = await Cloud115.shared.videoMeta(pickcode: records[i].fileID), m.height > 0 else {
                unknown += 1
                continue
            }
            let real = m.res.isEmpty ? "标清" : m.res
            if real == "4K" {
                real4K += 1
            } else {
                down += 1
                records[i].quality = real
                records[i].note = "115 报的是 \(m.width)×\(m.height)（\(real)），不是 4K"
            }
            save()
        }
        phase = ""
        NotificationCenter.default.post(name: .nvWeeklyChanged, object: nil)
        var ls = ["核画质：这次核了 \(min(count, targets.count)) 条，真 4K \(real4K) 条"]
        if down > 0 { ls.append("\(down) 条实际不是 4K，已按真实分辨率改标签，卡片上会挂「低画质」") }
        if unknown > 0 { ls.append("\(unknown) 条 115 没给出分辨率，下次再核") }
        if targets.count > count { ls.append("还有 \(targets.count - count) 条没核，再点一次接着核") }
        lastNote = ls.joined(separator: "\n")
        return lastNote
    }

    /// 按厂逐个搜。网页内核只有一个，串行抓，慢一点但稳。
    ///
    /// v4.276：搜索这条路对某些厂经常是空的（站上的搜索索引没覆盖到那几家），
    /// 结果就永远是 Tushy / Deeper 那几家的新片，另外几家一部也不出。
    /// 所以补第二段：按厂搜完还有谁 0 条，就去翻「4K 最新列表」，
    /// 本地按片名分厂，缺哪家从里面捞哪家。每家抓了几条记在 `studioStats` 里。
    private func fetchAll() async -> [MagnetHit] {
        let crawler = MagnetCrawler()
        crawler.onPhase = { [weak self] s in self?.phase = s }
        let list = Self.studios
        var all: [MagnetHit] = []
        var stats: [String: Int] = [:]
        var usedBase = ""
        lastBrowseNote = ""

        for base in Self.sites {
            let key = Self.normalized(base)
            var tpl = Self.templates[key] ?? ""

            // 这个站还没验证过搜索路径：先自适应一次
            if tpl.isEmpty {
                phase = "连 \(key) 试搜索路径…"
                let r = await crawler.probe(base: base, query: "Blacked", budget: 75)
                if r.ok {
                    tpl = r.template
                    var m = Self.templates
                    m[key] = tpl
                    Self.templates = m
                } else {
                    lastNote = "\(key) 抓不动：" + r.note
                    continue
                }
            }

            var got: [MagnetHit] = []
            stats.removeAll()
            for (idx, studio) in list.enumerated() {
                phase = "抓 \(studio)（\(idx + 1)/\(list.count)）…"
                var mine: [MagnetHit] = []
                for q in MagnetParse.queries(for: studio) {
                    let hits = await crawler.search(base: base, template: tpl, query: q,
                                                    studios: Self.studios,
                                                    allow4K: Self.allow4K,
                                                    allow1080: Self.allow1080,
                                                    maxDetail: 6, budget: 50)
                    let good = hits.filter {
                        MagnetParse.accept($0, studios: Self.studios,
                                            allow4K: Self.allow4K, allow1080: Self.allow1080,
                                            minBytes4K: Self.min4KBytes)
                    }
                    // 搜索结果里常混着别家的：只留片名对得上这一家的那几条，
                    // 一条都对不上才原样收（站上片名没写厂牌的时候，别整批丢掉）
                    let only = good.filter { MagnetParse.studio($0.title) == studio }
                    mine.append(contentsOf: only.isEmpty ? good : only)
                    if !good.isEmpty { break }   // 这个词能出东西就不用再换写法
                }
                stats[studio] = mine.count
                got.append(contentsOf: mine)
            }
            if !got.isEmpty {
                all = got
                usedBase = base
                break          // 第一个有货的站就用它，别再多跑
            }
            lastNote = "\(key) 这次一部都没抓到"
        }

        // 第二段：列表兜底。缺哪家就从「4K 最新」里捞哪家。
        let missing = list.filter { (stats[$0] ?? 0) == 0 }
        if !usedBase.isEmpty, !missing.isEmpty {
            phase = "\(missing.count) 家按厂搜是空的（\(missing.joined(separator: "、"))），翻 4K 最新列表补…"
            let more = MagnetCrawler()
            more.onPhase = { [weak self] s in self?.phase = s }
            var extra: [MagnetHit] = []
            var still = missing
            for page in 1...2 {
                guard !still.isEmpty else { break }
                let hits = await more.browse(base: usedBase,
                                             paths: XxxClub.listPaths(page: page),
                                             maxDetail: 70, budget: 160)
                guard !hits.isEmpty else { break }
                var addedThisPage = 0
                for h in hits {
                    let s = h.studio.isEmpty ? MagnetParse.studio(h.title) : h.studio
                    guard still.contains(s) else { continue }
                    guard MagnetParse.accept(h, studios: Self.studios,
                                             allow4K: Self.allow4K, allow1080: Self.allow1080,
                                             minBytes4K: Self.min4KBytes) else { continue }
                    // 列表页没写厂牌，但片名认出来了：把认出来的写回去，
                    // 不然这条记录进库还是「无厂牌」，卡片上不会挂这家厂的角标
                    var hit = h
                    if hit.studio.isEmpty { hit.studio = s }
                    stats[s, default: 0] += 1
                    addedThisPage += 1
                    extra.append(hit)
                }
                if addedThisPage == 0 { break }
                still = list.filter { (stats[$0] ?? 0) == 0 }
            }
            if !extra.isEmpty {
                all.append(contentsOf: extra)
                lastBrowseNote = "列表兜底又补了 \(extra.count) 部"
            } else {
                lastBrowseNote = "列表兜底也没捞到那几家（站上这会儿确实没有它们的 4K 新片）"
            }
        }

        studioStats = stats
        return MagnetParse.dedupeByTitle(all)
    }

    /// 设置页「测一下」：按候选模板挨个试，第一个能出磁力的记下来。
    /// 返回一句人话结论。
    func probeSite(query: String = "Blacked") async -> String {
        phase = "正在测站点…"
        defer { phase = "" }
        let crawler = MagnetCrawler()
        guard let base = Self.sites.first else { return "先填一个站点地址" }
        let r = await crawler.probe(base: base, query: query, budget: 75)
        if r.ok {
            Self.template = r.template
            let s = r.hits.first?.studio ?? ""
            let q = r.hits.first?.quality ?? ""
            let two = MagnetSiteProfile.from(template: r.template).needsDetail
                ? "（列表页 → 详情页 两段式）" : ""
            return "通了：拿到 \(r.hits.count) 条磁力\(two)，路径 \(r.template)"
                + (s.isEmpty ? "" : "；第一条是 \(s) \(q)")
        }
        return r.note
    }

    /// 收割：查 115 任务，完成的那批拿文件 id，生成卡片。
    ///
    /// 这里最关键的一步不是「拿到 id」，而是**把 id 变成能播的 pickcode**：
    /// 115 的任务回包给的是文件/目录 cid（纯数字），取流只认 pickcode。
    /// 上一版直接把 cid 当 pickcode 存进卡片，结果就是「离线完成了、卡片也在、点开播不了」。
    func harvest() async {
        guard Cloud115OfflineSelf.canRun else { return }
        guard !records.isEmpty else { return }
        let tasks = await Cloud115Offline.shared.tasks()
        var changed = false
        var byHash: [String: Cloud115OfflineTask] = [:]
        for t in tasks { byHash[t.infohash] = t }

        if !tasks.isEmpty {
            // 一次最多解析几条：每解析一条都要问 115 两三次，一口气修几十条会被风控
            var budget = 6

            for i in records.indices {
                let r = records[i]
                guard let t = byHash[r.infohash] else { continue }
                if t.failed {
                    if records[i].status != -1 {
                        records[i].status = -1
                        records[i].note = t.note
                        changed = true
                    }
                    continue
                }
                // 任务自己带了真 pickcode 就先用它，否则用原始 id（cid）去解析
                let raw = (t.pickcode?.isEmpty == false ? t.pickcode! : t.fileID)
                let finished = (t.status == 2 || t.percent >= 100)
                guard finished, !raw.isEmpty else {
                    if t.status == 1, records[i].status != 1 {
                        records[i].status = 1
                        changed = true
                    }
                    continue
                }
                // 已经是真 pickcode 的不用再解析
                if records[i].status == 2, Cloud115.looksLikePickcode(records[i].fileID) { continue }
                guard budget > 0 else { continue }
                budget -= 1
                let name = t.name.isEmpty ? r.title : t.name
                if await resolveRecord(i, rawID: raw, name: name) { changed = true }
            }
        }

        // 老记录自愈：上一版已经标成「可播放」、但存的是 cid 的那批，
        // 就算 115 任务列表里对不上，也照修一次——不然它们永远点开就是播不了。
        let broken = records.indices.filter {
            records[$0].status == 2
                && !Cloud115.looksLikePickcode(records[$0].fileID)
                && byHash[records[$0].infohash] == nil
        }
        for i in broken.prefix(6) {
            let name = records[i].fname ?? records[i].title
            if await resolveRecord(i, rawID: records[i].fileID, name: name) { changed = true }
        }

        if changed {
            lastNote = "新入库 \(records.filter { $0.done }.count) 部"
            save()
            NotificationCenter.default.post(name: .nvWeeklyChanged, object: nil)
        }

        // 下完的那批，115 会在合集里给每部片建个子文件夹，里面还塞说明 txt / 样图。
        // 这里顺手拍平：视频挪到合集根上，子文件夹连里头的杂项一起删掉。
        if changed, let cid = Self.savedFolderCid() {
            let r = await Cloud115.shared.flattenToVideos(cid: cid, maxFolders: 4)
            if r.videos > 0 || r.removedFolders > 0 {
                let say = "顺带把新下完的理了一下：挪出视频 \(r.videos) 个，清掉子文件夹 \(r.removedFolders) 个"
                lastNote = lastNote.isEmpty ? say : lastNote + "\n" + say
            }
        }
    }

    /// 把一条记录的 115 id 解析成真正能播的 pickcode，并把真文件名带回来。
    /// 返回 true = 这条现在能播了。
    @discardableResult
    private func resolveRecord(_ idx: Int, rawID: String, name: String) async -> Bool {
        let id = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, records.indices.contains(idx) else { return false }

        var pc = id
        if !Cloud115.looksLikePickcode(id) {
            guard let real = await Cloud115.shared.pickcode(from: id, name: name) else {
                records[idx].status = 1
                records[idx].note = "115 给的还是目录/任务号，没解析出视频文件，下次再试"
                return false
            }
            pc = real
        }
        // 校验一遍：115 说这条 id 取不到视频，就别标「可播放」
        guard await Cloud115.shared.videoReady(pickcode: pc) else {
            records[idx].status = 1
            records[idx].note = "115 那边这条文件还取不到（可能还在转移 / 刚离线完没入库），下次再试"
            return false
        }

        records[idx].fileID = pc
        records[idx].status = 2
        records[idx].note = ""
        if let n = await Cloud115.shared.fileName(pickcode: pc), !n.isEmpty {
            records[idx].fname = n
        } else if records[idx].fname == nil, !name.isEmpty {
            records[idx].fname = name
        }
        // 下完立刻用 115 报的真实宽高核一遍：站上标着 4K、种子本身是 480p 的，
        // 以前会一路挂着「4K」进「欧美TVB」，点开才发现糊成一团。
        if let m = await Cloud115.shared.videoMeta(pickcode: pc), m.height > 0 {
            let real = m.res.isEmpty ? "标清" : m.res
            if real == "4K" {
                records[idx].quality = "4K"
            } else {
                records[idx].quality = real
                records[idx].note = "115 报的是 \(m.width)×\(m.height)（\(real)），不是 4K —— 这个种子本身就是低画质"
            }
        }
        return true
    }

    /// 给已经入库、但没存封面的那批补封面。
    ///
    /// 磁力站的详情页上本来就有这部片的封面图，回站上按片名搜一次就能拿回来。
    /// 这比拿片名去公开站瞎猜准得多——欧美这批片名里一堆 `Scene 4`、日期、组名，
    /// 公开站基本搜不到，之前就是这么一张张变成占位卡的。
    /// 一次补多少由调用方给，中间隔一下，别把站刷烦。
    func backfillCovers(max count: Int = 8) async -> String {
        guard !records.isEmpty else { return "库里还没片，先抓一轮再补封面" }
        let targets = records.indices.filter { (records[$0].cover ?? "").isEmpty }
        guard !targets.isEmpty else { return "库里的片都已经带封面了（新抓的会自己带）" }

        guard let base = Self.sites.first else { return "先填一个站点地址" }
        let key = Self.normalized(base)
        var tpl = Self.templates[key] ?? ""
        let crawler = MagnetCrawler()
        crawler.onPhase = { [weak self] s in self?.phase = s }

        if tpl.isEmpty {
            phase = "连 \(key) 试搜索路径…"
            let r = await crawler.probe(base: base, query: "Blacked", budget: 75)
            if r.ok {
                tpl = r.template
                var m = Self.templates
                m[key] = tpl
                Self.templates = m
            } else {
                phase = ""
                return "\(key) 抓不动：" + r.note
            }
        }

        var fixed = 0
        let batch = Array(targets.prefix(max(1, count)))
        for (n, i) in batch.enumerated() {
            phase = "补封面 \(n + 1)/\(batch.count)…"
            if n > 0 { try? await Task.sleep(nanoseconds: 800_000_000) }
            let full = records[i].fname ?? records[i].title
            let q = Self.shortQuery(full)
            let hits = await crawler.search(base: base, template: tpl, query: q,
                                            studios: records[i].studio.isEmpty ? [] : [records[i].studio],
                                            allow4K: true, allow1080: true,
                                            maxDetail: 2, budget: 45)
            guard let cover = hits.first(where: { !$0.cover.isEmpty })?.cover else { continue }
            records[i].cover = cover
            fixed += 1
            save()
        }
        phase = ""
        if fixed > 0 {
            NotificationCenter.default.post(name: .nvWeeklyChanged, object: nil)
            lastNote = "补封面：这次补到 \(fixed) 张，还有 \(targets.count - fixed) 条没找到"
        } else {
            lastNote = "补封面：这 \(batch.count) 条在站上都没找到封面"
        }
        return lastNote
    }

    /// 搜索用的短词。片名太长（几十个词、还带 Scene 号和组名）站上搜不到，取前四个有意义的词。
    private static func shortQuery(_ title: String) -> String {
        let words = title.split(whereSeparator: { !($0.isLetter || $0.isNumber) }).map(String.init)
        let junk: Set<String> = ["2160p", "1080p", "4k", "uhd", "x264", "x265", "h264", "h265",
                                 "web", "webrip", "webdl", "hdr", "dv", "aac", "scene",
                                 "mp4", "mkv", "com", "www"]
        let keep = words.filter { w in
            let l = w.lowercased()
            if l.count < 2 || junk.contains(l) { return false }
            return !(l.allSatisfy { $0.isNumber } && l.count <= 4)   // 纯日期/分辨率碎片
        }
        let q = keep.prefix(4).joined(separator: " ")
        return q.isEmpty ? String(title.prefix(40)) : q
    }

    /// 设置页那个「修复已入库」按钮：把库里所有「存的是 cid」的记录重解析一遍。    /// 一次最多修 12 条，中间隔一下，别把号打进 115 的风控。
    func repairLibrary() async -> String {
        guard Cloud115OfflineSelf.canRun else { return "115 还没登录，先登上网盘再修" }
        let targets = records.indices.filter {
            !records[$0].fileID.isEmpty && !Cloud115.looksLikePickcode(records[$0].fileID)
        }
        guard !targets.isEmpty else {
            return "入库的 \(records.filter { $0.done }.count) 条都已经是真的文件 id，没有要修的"
        }
        var ok = 0, fail = 0
        for (n, i) in targets.prefix(12).enumerated() {
            if n > 0 { try? await Task.sleep(nanoseconds: 600_000_000) }
            let name = records[i].fname ?? records[i].title
            if await resolveRecord(i, rawID: records[i].fileID, name: name) { ok += 1 } else { fail += 1 }
        }
        if ok > 0 {
            save()
            NotificationCenter.default.post(name: .nvWeeklyChanged, object: nil)
        }
        lastNote = "修复入库：成功 \(ok) 条，未解析 \(fail) 条"
        if fail > 0 {
            return "修好 \(ok) 条，还有 \(fail) 条没解析出来（115 那边可能还没转移完，或者网盘里文件名跟片名对不上）。再过一会儿点一次。"
        }
        return "修好 \(ok) 条，现在都能直接播了"
    }

    /// 用片名去 115 里找文件，拿到 pickcode。
    private func findPickcode(title: String) async -> String? {
        let words = title.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init).filter { $0.count >= 3 }
        let key = words.prefix(3).joined(separator: " ")
        guard key.count >= 3 else { return nil }
        guard let files = try? await Cloud115.shared.searchFiles(keyword: key, limit: 60) else { return nil }
        let flatKey = MagnetParse.flatLower(title)
        for f in files {
            let flat = MagnetParse.flatLower(f.name)
            guard flat.count > 8 else { continue }
            // 前后各 24 个字符能对上就算同一部（文件常有 -XXXCLUB 后缀）
            if flat.contains(String(flatKey.prefix(24))) || flatKey.contains(String(flat.prefix(24))) {
                return f.id
            }
        }
        return nil
    }

    // MARK: - 手动

    /// 设置页的「清掉失败记录」
    func dropFailed() {
        records.removeAll { $0.status == -1 }
        save()
    }

    /// 设置页的「清空周更入库」（只清本地清单，不动你网盘里的文件）
    func clearAll() {
        records.removeAll()
        Self.lastCheck = 0
        save()
    }
}

/// Cloud115 那边能不能跑的轻量判断（登录态 + 没在冷却）
enum Cloud115OfflineSelf {
    static var canRun: Bool {
        Cloud115.shared.isLoggedIn && Cloud115.wafRemaining <= 0
    }
}

extension Notification.Name {
    /// 周更库变了：主屏重算一次
    static let nvWeeklyChanged = Notification.Name("nv.weekly.changed")
}
