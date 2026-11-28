import Foundation
import Combine

/// 磁力库里的一条。
///
/// 数据不是客户端自己爬的：站上每天把「无码高清」那批帖子抓成一份 json，
/// 客户端只负责拿下来按天摆开。这样片单更新不用重装 App。
struct MagnetItem: Identifiable, Hashable {
    let id: String
    let num: String
    let name: String
    let display: String
    let studio: String
    let actress: String
    let size: String
    let mb: Double
    let censored: String
    let seed: String
    let tools: String
    let date: String
    let day: String
    let magnet: String
    /// west / jp
    let region: String
    /// 站上存了这个帖子几张图
    let imgN: Int
    /// 站上没存图时退回原图床那一张
    let fallback: String
    let pageURL: String

    var isWest: Bool { region == "west" }

    var cardTitle: String {
        let d = display.trimmingCharacters(in: .whitespacesAndNewlines)
        return d.isEmpty ? name : d
    }

    /// 磁力尾巴那 6 位，卡片上代替一长串哈希
    var shortHash: String {
        guard let r = magnet.range(of: "btih:") else {
            return String(magnet.suffix(6)).lowercased()
        }
        return String(magnet[r.upperBound...].prefix(6)).lowercased()
    }

    /// 2026-11-24 → 11月24日
    var dayText: String {
        let parts = day.split(separator: "-")
        guard parts.count == 3,
              let m = Int(parts[1]), let d = Int(parts[2]) else { return day }
        return "\(m)月\(d)日"
    }

    var weekdayText: String {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd"
        fmt.locale = Locale(identifier: "zh_CN")
        guard let d = fmt.date(from: day) else { return "" }
        let names = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]
        let idx = Calendar(identifier: .gregorian).component(.weekday, from: d) - 1
        guard idx >= 0, idx < names.count else { return "" }
        return names[idx]
    }

    /// 发帖时间只留时分：2026-11-24 07:19:28 → 07:19
    var timeText: String {
        let parts = date.split(separator: " ")
        guard parts.count >= 2 else { return "" }
        return String(parts[1].prefix(5))
    }

    var coverURL: URL? { MagnetLibrary.imageURL(id: id, index: 0) }

    init?(json: [String: Any]) {
        func s(_ k: String) -> String {
            if let v = json[k] as? String { return v }
            if let v = json[k] as? NSNumber { return v.stringValue }
            return ""
        }
        let pid = s("id")
        if pid.isEmpty { return nil }
        id = pid
        num = s("num")
        name = s("name")
        display = s("display")
        studio = s("studio")
        actress = s("actress")
        size = s("size")
        if let v = json["mb"] as? Double { mb = v }
        else if let v = json["mb"] as? NSNumber { mb = v.doubleValue }
        else { mb = 0 }
        censored = s("censored")
        seed = s("seed")
        tools = s("tools")
        date = s("date")
        day = s("day")
        magnet = s("magnet")
        region = s("region")
        if let v = json["imgN"] as? Int { imgN = v }
        else if let v = json["imgN"] as? NSNumber { imgN = v.intValue }
        else { imgN = 0 }
        fallback = s("fallback")
        pageURL = s("url")
    }
}

/// 筛选条上一个厂牌
struct MagnetStudio: Identifiable, Hashable {
    let name: String
    let count: Int
    var id: String { name }
}

/// 一天一小堆
struct MagnetDay: Identifiable {
    let id: String
    let items: [MagnetItem]
    var count: Int { items.count }
}

/// 磁力库的取数与本地缓存。
///
/// 取一次整份（600 条约 450KB），存在 Caches 里；下次进来先用缓存秒开，
/// 网络那份回来了再换掉。断网也能翻上次看到的片单。
@MainActor
final class MagnetLibrary: ObservableObject {
    static let shared = MagnetLibrary()

    nonisolated static let site = "https://magnet-vault.web.zaka.live"
    /// 每小时换一个查询串：站上那份 json 由后台每天生成，CDN 会缓存旧的那份。
    /// 以前固定地址 + 缓存头一压，客户端拿到的就一直是几天前的内容
    /// （用户看到的「每天更新只更到 25 号」有这一半原因）。
    nonisolated static var dataURL: URL {
        let h = Int(Date().timeIntervalSince1970 / 3600)
        return URL(string: "https://magnet-vault.web.zaka.live/nv-magnets.json?h=\(h)")!
    }

    /// 图片地址带一个版本参数。
    ///
    /// 为什么必须带：那台站是单页站，请求一个还不存在的路径会回**首页 HTML**（状态 200），
    /// 边缘缓存把这份 HTML 一起缓存了。图后来补上去了，客户端拿到的还是那份 HTML
    /// ——「最新一天那批封面一直不显示」就是这个，跟图在不在站上没关系。
    /// 换一个版本参数就是换一套缓存键，脏缓存整批绕开。
    /// 图片内容整批更新过（补图、换尺寸）就抬一次这个号。
    nonisolated static let imageRev = "20261126b"

    nonisolated static func imageURL(id: String, index: Int) -> URL? {
        guard !id.isEmpty else { return nil }
        return URL(string: "\(site)/img/\(id)_\(index).webp?v=\(imageRev)")
    }

    @Published private(set) var items: [MagnetItem] = []
    @Published private(set) var days: [MagnetDay] = []
    @Published private(set) var loading = false
    @Published private(set) var note = ""
    @Published private(set) var updatedText = ""

    /// 最新一天（站上抓取时的最后一天）
    @Published private(set) var latestDay = ""
    @Published private(set) var latestCount = 0
    @Published private(set) var dayCount = 0

    private var started = false
    /// 上一次成功从站上拿到新数据的时刻。
    /// 以前只在进程第一次进这一页时拉一次，App 挂着不动、隔天再点进来，
    /// 看到的还是昨天那份（「最新一天一直停在昨天」就是这么来的，跟站上更没更无关）。
    private var lastLoadedAt: Date?
    private var reloadingNow = false
    private var cacheKey = "nv-magnet-library-v1"

    private var cacheFilePath: URL? {
        guard let dir = FileManager.default.urls(for: .cachesDirectory,
                                                 in: .userDomainMask).first else { return nil }
        return dir.appendingPathComponent("nv-magnets.json")
    }

    /// 进页面调一次：有缓存先上屏，随后再对一次网络
    func start() async {
        guard !started else {
            // 已经开着：回过这一页就看一眼是不是隔太久了，久了就顺手对一次网络
            await refreshIfStale()
            return
        }
        started = true
        NVTrace.step("磁力库·读本机缓存")
        loadCache()
        NVTrace.step("磁力库·拉新版")
        await reload(silent: true)
        NVTrace.step("")
    }

    /// 缓存超过 30 分钟就再对一次网络；不到就不动，免得每次翻页都打一趟请求
    func refreshIfStale(minutes: Double = 30) async {
        if let t = lastLoadedAt, Date().timeIntervalSince(t) < minutes * 60 { return }
        if reloadingNow { return }
        await reload(silent: true)
    }

    func reload(silent: Bool = false) async {
        if reloadingNow { return }
        reloadingNow = true
        defer { reloadingNow = false }
        if !silent { loading = true }
        defer { loading = false }

        var req = URLRequest(url: Self.dataURL)
        req.timeoutInterval = 25
        req.cachePolicy = .reloadRevalidatingCacheData
        req.setValue("NightVault/1.0", forHTTPHeaderField: "User-Agent")

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
                throw NSError(domain: "MagnetLibrary", code: http.statusCode,
                              userInfo: [NSLocalizedDescriptionKey: "服务器回了 \(http.statusCode)"])
            }
            guard let list = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                throw NSError(domain: "MagnetLibrary", code: -1,
                              userInfo: [NSLocalizedDescriptionKey: "数据不是列表"])
            }
            let parsed = list.compactMap { MagnetItem(json: $0) }
            guard !parsed.isEmpty else {
                throw NSError(domain: "MagnetLibrary", code: -2,
                              userInfo: [NSLocalizedDescriptionKey: "一条都没解出来"])
            }
            apply(parsed)
            // 只有真从网络上拿到的才算「刚更新过」；读本机缓存的那份不算，
            // 否则拿旧缓存上屏也会把时间戳刷新，隔天再进来看的还是旧的
            lastLoadedAt = Date()
            if let f = cacheFilePath {
                try? data.write(to: f, options: .atomic)
            }
            note = ""
        } catch {
            if items.isEmpty {
                note = "没能连上片单库：\(error.localizedDescription)"
            } else {
                note = "这次没更新上，先给你看上次那份"
            }
        }
    }

    private func loadCache() {
        guard items.isEmpty, let f = cacheFilePath,
              let data = try? Data(contentsOf: f) else { return }
        guard let obj = try? JSONSerialization.jsonObject(with: data),
              let list = obj as? [[String: Any]] else { return }
        let parsed = list.compactMap { MagnetItem(json: $0) }
        if !parsed.isEmpty { apply(parsed) }
    }

    private func apply(_ list: [MagnetItem]) {
        items = list
        var order: [String] = []
        var bucket: [String: [MagnetItem]] = [:]
        for it in list {
            let d = it.day.isEmpty ? "未知日期" : it.day
            if bucket[d] == nil { order.append(d) }
            bucket[d, default: []].append(it)
        }
        order.sort { $0 > $1 }
        days = order.map { MagnetDay(id: $0, items: bucket[$0] ?? []) }
        dayCount = order.count
        latestDay = order.first ?? ""
        latestCount = days.first?.count ?? 0
        if let first = list.first {
            updatedText = "\(first.dayText) \(first.timeText)"
        }
        UserDefaults.standard.set(list.count, forKey: cacheKey + ".count")
    }

    /// 站上热门厂牌（欧美那批），筛选条用
    func topStudios(_ limit: Int = 14) -> [MagnetStudio] {
        var m: [String: Int] = [:]
        for it in items where !it.studio.isEmpty { m[it.studio, default: 0] += 1 }
        let sorted = m.map { MagnetStudio(name: $0.key, count: $0.value) }
            .sorted { $0.count > $1.count }
        return Array(sorted.prefix(limit))
    }
}
