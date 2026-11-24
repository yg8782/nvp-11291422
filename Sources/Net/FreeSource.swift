import Foundation

/// 115 库里「不用登录 115 也能看」的那部分。
///
/// 背景：115 的视频流是靠登录 cookie 鉴权的，不登录就取不到。
/// 但 Lada / LTX 这批无码破解片，在公开的破解源上有同一部（番号一致、已经破解成无码），
/// 那条流本身不需要任何登录。所以这块单独走一条通道：
///
///   免登录通道：公开源直链（surrit 这类）+ 片源页兜底
///   115 通道：只有公开源确实没有这部时才用（而且要你登录 115）
///
/// 索引三处来源：
///   1. 站上那份 `free-115.enc`（服务端按番号逐部核过，随包/随站更新，覆盖新片）
///   2. App 里已有的免登录片单（站上抓回来的 missav / lada / ltx 那些条目）
///   3. 本机现场补查：点开一部索引里没有的，用真浏览器去片源页把它抓出来，抓到就记住
///
/// 这三层叠起来，Lada / LTX 这两区绝大多数片都不用登 115。
@MainActor
final class FreeSource {
    static let shared = FreeSource()

    struct Hit: Codable, Hashable {
        var code: String
        var play: String        // 清单地址（有些是绝对地址，站内源是 /play/xxx.m3u8）
        var page: String        // 片源页，清单失效时用它现抓一条
        var res: String
        var at: Double          // 本机拿到这条的时刻
        var from: String        // site / feed / live
    }

    /// 番号 → 免登录源
    private(set) var hits: [String: Hit] = [:] { didSet { rev &+= 1 } }
    /// 索引动一下就 +1，列表那边拿它判断要不要重算
    private(set) var rev = 0
    private(set) var lastSync: Double = 0
    private(set) var syncing = false
    var lastError: String = ""

    private let storeKey = "nv.free.hits.v2"
    private let stampKey = "nv.free.stamp.v2"
    private let probeLogKey = "nv.free.probe.log.v2"

    /// 现场补查的节奏：一个号一小时别超过这个数，不然会被片源站当成爬虫
    private let probePerHour = 12
    private let probePerDay = 40

    private init() {
        load()
        lastSync = UserDefaults.standard.double(forKey: stampKey)
    }

    // MARK: - 番号

    /// 跟服务端那把尺子保持一致：大写、空格下划线都当连字符、去掉番号里的前导零。
    /// （ADN-00147 和 ADN-147 是同一部，不统一就会互相看不见）
    nonisolated static func norm(_ raw: String) -> String {
        var s = raw.uppercased()
            .replacingOccurrences(of: "_", with: "-")
            .replacingOccurrences(of: " ", with: "-")
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = s.split(separator: "-", omittingEmptySubsequences: true)
        guard parts.count == 2 else { return s }
        let head = String(parts[0])
        let tail = String(parts[1])
        guard head.count >= 2, head.count <= 8,
              !head.contains(where: { !$0.isLetter }),
              tail.allSatisfy({ $0.isNumber }), !tail.isEmpty else { return s }
        let trimmed = String(tail.drop(while: { $0 == "0" }))
        return head + "-" + (trimmed.isEmpty ? "0" : trimmed)
    }

    /// 这部片能不能走免登录通道：Lada / LTX / 4K 无码破解这几类
    nonisolated static func isFreeZone(tags: [String], cat: String = "") -> Bool {
        if cat.contains("Lada") || cat.contains("LTX") { return true }
        let hay = tags.joined(separator: " ").uppercased()
        return hay.contains("LADA") || hay.contains("LTX") || hay.contains("无码破解")
    }

    func hit(for code: String) -> Hit? {
        let k = Self.norm(code)
        guard !k.isEmpty else { return nil }
        return hits[k]
    }

    func hasHit(for code: String) -> Bool { hit(for: code) != nil }

    // MARK: - 存

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: storeKey),
              let list = try? JSONDecoder().decode([String: Hit].self, from: data) else { return }
        hits = list
    }

    private func save() {
        if let data = try? JSONEncoder().encode(hits) {
            UserDefaults.standard.set(data, forKey: storeKey)
        }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: stampKey)
    }

    func clear() {
        hits = [:]
        UserDefaults.standard.removeObject(forKey: storeKey)
        UserDefaults.standard.removeObject(forKey: stampKey)
        UserDefaults.standard.removeObject(forKey: probeLogKey)
        lastSync = 0
    }

    // MARK: - 第一层：站上那份索引

    /// 站上索引多久拉一次：12 小时。新片是每天加的，拉太勤没意义，拉一次也就 100 多 KB。
    var needsSync: Bool {
        if hits.isEmpty { return true }
        return Date().timeIntervalSince1970 - lastSync > 12 * 3600
    }

    func refreshIfNeeded(base: String) async {
        if hits.isEmpty { loadBundled() }
        guard needsSync else { return }
        await refresh(base: base)
    }

    /// 包里自带的那份：装好第一次打开就有，不用等网络。
    /// 站上那份更新过就会盖掉它（现场补到的条目除外）。
    func loadBundled() {
        guard let url = Bundle.main.url(forResource: "free-115", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return }
        apply(data)
    }

    /// 解析一份索引（包里那份和站上那份共用）
    @discardableResult
    func apply(_ data: Data) -> Int {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return 0 }
        let map = (obj["items"] as? [String: Any]) ?? obj
        var added = 0
        for (rawCode, value) in map {
            guard let d = value as? [String: Any] else { continue }
            let code = Self.norm(rawCode)
            guard !code.isEmpty, code.contains("-") else { continue }
            let play = (d["play"] as? String) ?? ""
            let page = (d["page"] as? String) ?? ""
            guard !play.isEmpty || !page.isEmpty else { continue }
            let res = (d["res"] as? String) ?? Self.resOf(play)
            if let old = hits[code], old.from == "live" { continue }
            if hits[code] == nil { added += 1 }
            hits[code] = Hit(code: code, play: play, page: page, res: res,
                             at: Date().timeIntervalSince1970, from: "site")
        }
        if added > 0 { save() }
        return added
    }

    func refresh(base: String) async {
        guard !syncing else { return }
        syncing = true
        defer { syncing = false }
        let root = VaultAPI.normalize(base)
        lastError = ""

        var payload: Data?
        // 优先拿加密那份（别人抓到也是一团乱码），解不开再退回明文
        if let enc = try? await Self.get(root + "/free-115.enc") {
            payload = try? VaultAPI.vaultDecrypt(enc)
        }
        if payload == nil {
            payload = try? await Self.get(root + "/free-115.json")
        }
        guard let data = payload, !data.isEmpty else {
            lastError = "站点上没有免登录索引"
            return
        }

        let added = apply(data)
        lastSync = Date().timeIntervalSince1970
        save()
        if added > 0 { lastError = "" }
    }

    private static func get(_ urlString: String) async throws -> Data {
        guard let url = URL(string: urlString) else { throw VaultError.badURL }
        var req = URLRequest(url: url)
        req.timeoutInterval = 25
        req.setValue("NightVault/2.0 (iPad)", forHTTPHeaderField: "User-Agent")
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        let (data, resp) = try await URLSession.shared.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw VaultError.badResponse(http.statusCode)
        }
        return data
    }

    // MARK: - 第二层：App 里现成的免登录片单

    /// 站上片单里那些本来就是公开源的条目（missav 破解 / lada / ltx / wuma / 4K 档），
    /// 按番号并进索引。这部片如果没有更靠谱的来源，就用它。
    func ingest(_ items: [VideoItem]) {
        let freeSources: Set<String> = ["missav", "lada", "ltx", "ltx4k", "wuma", "uhd4k", "jdbbase"]
        var changed = false
        for it in items {
            guard freeSources.contains(it.source), !it.isEmbedOnly else { continue }
            let code = Self.norm(it.code)
            guard !code.isEmpty, code.contains("-") else { continue }
            guard !it.playPath.isEmpty else { continue }
            if let old = hits[code] {
                // missav 的直链最稳（片源页也能兜底），别的源排后面
                if old.from == "site", it.source != "missav", !old.play.isEmpty { continue }
                if old.from == "live" { continue }
                if old.play == it.playPath { continue }
            }
            hits[code] = Hit(code: code,
                             play: it.playPath,
                             page: it.source == "missav" ? it.pageURL : "",
                             res: it.res,
                             at: Date().timeIntervalSince1970,
                             from: "feed")
            changed = true
        }
        if changed { save() }
    }

    // MARK: - 第三层：本机现场补查

    private var probeLog: [String: Double] {
        get { (UserDefaults.standard.dictionary(forKey: probeLogKey) as? [String: Double]) ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: probeLogKey) }
    }

    /// 现场补查还有配额吗
    func canProbe(code: String) -> Bool {
        let now = Date().timeIntervalSince1970
        var log = probeLog
        let recent = log.filter { now - $0.value < 3600 }
        let today = log.filter { now - $0.value < 86_400 }
        if recent.count >= probePerHour || today.count >= probePerDay { return false }
        if let last = log[Self.norm(code)], now - last < 6 * 3600 { return false }
        return true
    }

    var probeText: String {
        let now = Date().timeIntervalSince1970
        let log = probeLog
        let hour = log.filter { now - $0.value < 3600 }.count
        let day = log.filter { now - $0.value < 86_400 }.count
        return "本小时补查 \(hour)/\(probePerHour) · 今天 \(day)/\(probePerDay)"
    }

    private func noteProbe(_ code: String) {
        var log = probeLog
        let now = Date().timeIntervalSince1970
        log = log.filter { now - $0.value < 3 * 86_400 }   // 只留三天的记录，别越存越大
        log[Self.norm(code)] = now
        probeLog = log
    }

    /// 按番号现去片源页抓一条免登录流。抓到就写回索引，下次直接命中。
    /// 返回 (清单地址, 片源页路径)。
    func probeLive(code: String) async -> (play: String?, page: String?, error: String?) {
        let c = Self.norm(code)
        guard !c.isEmpty else { return (nil, nil, "这部没番号，没法按番号找") }
        guard canProbe(code: c) else { return (nil, nil, "补查太频繁了，等一会儿再说") }

        let path = "/cn/\(c.lowercased())-uncensored-leak"
        let probe = MissAVProbe()
        var found: String?
        for host in MissAVSource.hosts {
            noteProbe(c)
            if let u = await probe.capture(page: host + path, timeout: 12) {
                found = u
                break
            }
        }
        guard let play = found else {
            let msg = MissAVGuard.isCoolingDown
                ? "片源站在退避（防封保护），过一会儿再看"
                : "公开源里还没收录这部"
            return (nil, nil, msg)
        }
        let q = Self.resOf(play)
        guard q != "720P" else {
            return (nil, nil, "公开源只有 720 档，画质不够（你要的是 1080 / 4K）")
        }
        record(code: c, play: play, page: path, res: q)
        return (play, path, nil)
    }

    /// 从清单地址判断画质。playlist.m3u8 是主清单，里面分档、播放器自己挑最高一档，
    /// 这种按 1080P 算（实际能到 1080，有 4K 档时自己会上去）。
    nonisolated static func resOf(_ url: String) -> String {
        let l = url.lowercased()
        if l.contains("2160") || l.contains("/4k") { return "4K" }
        if l.contains("1080") { return "1080P" }
        if l.contains("720") || l.contains("480") || l.contains("360") { return "720P" }
        return "1080P"
    }

    func record(code: String, play: String, page: String, res: String) {
        let c = Self.norm(code)
        guard !c.isEmpty else { return }
        hits[c] = Hit(code: c, play: play, page: page,
                      res: res.isEmpty ? (hits[c]?.res ?? "") : res,
                      at: Date().timeIntervalSince1970, from: "live")
        save()
    }

    /// 直链播不动时，拿片源页重新抓一条（清单是长期有效的，但片源站偶尔换）
    func reacquire(_ hit: Hit) async -> String? {
        guard !hit.page.isEmpty else { return nil }
        let path = hit.page.hasPrefix("/") ? hit.page : "/" + hit.page
        let probe = MissAVProbe()
        for host in MissAVSource.hosts {
            if let u = await probe.capture(page: host + path, timeout: 12) {
                record(code: hit.code, play: u, page: path, res: hit.res)
                return u
            }
        }
        return nil
    }

    // MARK: - 新片自动补查

    private(set) var autoMatching = false
    private(set) var autoMatched = 0
    var autoText: String = ""

    /// 片单里新冒出来的 Lada / LTX（三个片源站一更新就会多出来），
    /// 后台一部部去公开源备用："能免登录的就不让你再登 115"。
    /// 只补索引里还没有的，受 probe 配额管着，不会把片源站打懵。
    func autoMatch(candidates: [(code: String, cat: String)], batch: Int = 6) async {
        guard !autoMatching else { return }
        var todo: [(String, String)] = []
        for c in candidates {
            let code = Self.norm(c.code)
            guard !code.isEmpty, hits[code] == nil, !pending.contains(code) else { continue }
            if !canProbe(code: code) { continue }
            todo.append((code, c.cat))
            if todo.count >= batch { break }
        }
        guard !todo.isEmpty else { return }
        autoMatching = true
        defer { autoMatching = false }
        for (code, _) in todo {
            pending.insert(code)
            let r = await probeLive(code: code)
            pending.remove(code)
            if r.play != nil {
                autoMatched += 1
                autoText = "刚给 \(code) 找到免登录源（今天累计 \(autoMatched) 部）"
            }
        }
        autoText = autoMatched > 0 ? "新片已补 \(autoMatched) 部的免登录源" : autoText
    }

    private var pending: Set<String> = []

    // MARK: - 统计

    struct Stats {
        var total = 0
        var covered = 0
        var updated: Date?
        var rate: Int { total == 0 ? 0 : Int(Double(covered) / Double(total) * 100) }
    }

    /// 115 库里这两类片的免登录覆盖情况
    func stats(of nodes: [(code: String, cat: String)]) -> Stats {
        var s = Stats()
        for n in nodes {
            guard n.cat.contains("Lada") || n.cat.contains("LTX") || n.cat.contains("4K无码") else { continue }
            s.total += 1
            if hasHit(for: n.code) { s.covered += 1 }
        }
        s.updated = lastSync > 0 ? Date(timeIntervalSince1970: lastSync) : nil
        return s
    }
}
