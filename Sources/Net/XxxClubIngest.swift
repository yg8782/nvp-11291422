import Foundation
import UIKit

/// 抓取中转：**设备抓到的新片送回服务器**，别的设备（以及以后重装的）读片单时自动并进来。
///
/// 为什么要有这一层：片墙那份索引是服务器抓好、客户端只读的；可这个站给机房 IP
/// 回 502（服务器那边一条都抓不到），索引只能停在「服务器还抓得动」的那天。
/// 用户的网络能进站 —— 那就让设备把抓到的那批送回一个能持久存的地址，
/// 谁读片单谁合并。手机（家里常开的那台）和 iPad 走的是同一个入口。
///
/// 只用两个接口：
///   · POST  `/<集合>/records`      一批条目（要带钥匙）
///   · GET   `/<集合>/records`      最近若干批，拿去合并
enum XxxClubIngest {

    /// 中转站地址（设置页「站点配置」里能改；留空 = 不发也不读，跟以前一样）。
    static var url: URL? {
        let s = SiteConfig.base("xxxclub.ingest")
        guard !s.isEmpty, let u = URL(string: s) else { return nil }
        return u
    }

    /// 写入用的钥匙（读不用它 —— 读是公开的）。
    /// 不再随包内置：只在本机钥匙串里，设置 →「站点配置」贴一次就够，装包解开也看不到。
    private static var key: String { SiteConfig.secret("xxxclub.ingestkey") }

    /// 这一趟上传的结论，给状态行 / 自检用。
    private(set) static var lastNote = ""

    // MARK: - 设备名（中转页上看得出是谁送的）

    private static var deviceName: String {
        let k = "nv.ingest.device"
        if let s = UserDefaults.standard.string(forKey: k), !s.isEmpty { return s }
        var n = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if n.isEmpty || n.lowercased().contains("iphone") || n.lowercased().contains("ipad") {
            n = UIDevice.current.model   // 「iPad」也比空着强
        }
        if n.count > 24 { n = String(n.prefix(24)) }
        UserDefaults.standard.set(n, forKey: k)
        return n
    }

    /// 队列落盘：抓到了但没送上去的，下次再送（出门在路上抓的那批不至于白丢）。
    private static var pendingFile: URL? {
        guard let dir = FileManager.default.urls(for: .cachesDirectory,
                                                 in: .userDomainMask).first else { return nil }
        return dir.appendingPathComponent("nv-xc-pending.json")
    }

    // MARK: - 上传

    /// 把这一趟抓到的东西送回中转站。
    ///
    /// - Parameter hits: 本机直连刚抓到的条目（MagnetHit）。
    /// - Returns: 一句人话结论（成功/失败都写清楚）。
    @discardableResult
    static func push(_ hits: [MagnetHit], day: String = todayText) async -> String {
        guard let base = url else { lastNote = "没配中转地址，跳过"; return lastNote }
        guard !key.isEmpty else {
            lastNote = "没配中转钥匙，这趟不送（设置 → 站点配置里贴一次，存本机钥匙串）"
            return lastNote
        }
        let rows = hits.compactMap { dict(from: $0) }
        guard !rows.isEmpty else { lastNote = "这趟没有能送出去的条目"; return lastNote }

        // 先并上上回没送成功的
        var all = rows
        if let old = drainPending() { all = mergeRows(old, rows) }

        let ok = await post(base: base, rows: all, day: day)
        if ok {
            clearPending()
            lastNote = "已送回中转 \(all.count) 条"
        } else {
            stashPending(all)
            lastNote = "中转没送上去，先存在本机，下次再送（\(all.count) 条）"
        }
        return lastNote
    }

    /// 重试上回没送成功的那批（启动/进片墙时顺手调一次，别打扰用户）。
    @discardableResult
    static func retryPending() async -> String {
        guard let base = url, let rows = drainPending(), !rows.isEmpty else { return "" }
        let ok = await post(base: base, rows: rows, day: todayText)
        if ok { clearPending(); lastNote = "补送上次未送出的 \(rows.count) 条" }
        else { stashPending(rows); lastNote = "" }
        return lastNote
    }

    private static func post(base: URL, rows: [[String: Any]], day: String) async -> Bool {
        let u = base.appendingPathComponent("api/collections/xc_batches/records")
        var req = URLRequest(url: u, timeoutInterval: 45)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = [
            "day": day,
            "device": deviceName,
            "n": rows.count,
            "payload": rows,
        ]
        let k = key
        if !k.isEmpty { body["key"] = k }
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return false }
        req.httpBody = data

        // 分批发：一条记录别塞太大（几十条一批，写进去快、失败也只丢一批）
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            return code == 200 || code == 201 || code == 204
        } catch {
            return false
        }
    }

    // MARK: - 读增量

    /// 拉最近若干批，合并去重成一份「增量清单」。
    ///
    /// 只认 40 位小写 infohash 的条目：中转站是公开读的，脏数据（手滑发错的、
    /// 别人乱灌的）在这里挡掉，不让它进片墙。
    static func recent(maxBatches: Int = 40) async -> [XxxClubFeedItem] {
        guard let base = url else { return [] }
        var comps = URLComponents(
            url: base.appendingPathComponent("api/collections/xc_batches/records"),
            resolvingAgainstBaseURL: false)
        comps?.queryItems = [
            URLQueryItem(name: "perPage", value: String(maxBatches)),
            URLQueryItem(name: "sort", value: "-created"),
            URLQueryItem(name: "fields", value: "payload"),
        ]
        guard let u = comps?.url else { return [] }
        var req = URLRequest(url: u, timeoutInterval: 20)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let raw = try? JSONSerialization.jsonObject(with: data),
              let obj = raw as? [String: Any],
              let batches = obj["items"] as? [[String: Any]] else { return [] }

        var byHash: [String: XxxClubFeedItem] = [:]
        for b in batches {
            guard let arr = b["payload"] as? [Any] else { continue }
            for raw in arr {
                guard let d = try? JSONSerialization.data(withJSONObject: raw),
                      let it = try? JSONDecoder().decode(XxxClubFeedItem.self, from: d),
                      isClean(it) else { continue }
                let h = it.infohash.lowercased()
                if byHash[h] == nil { byHash[h] = it }
            }
        }
        return Array(byHash.values)
    }

    private static func isClean(_ it: XxxClubFeedItem) -> Bool {
        let h = it.infohash.lowercased()
        guard h.count == 40, h.allSatisfy({ $0.isHexDigit }) else { return false }
        guard !it.title.isEmpty, it.magnet.lowercased().hasPrefix("magnet:") else { return false }
        return true
    }

    // MARK: - MagnetHit → 索引条目（字段跟服务器那份 nv-xxxclub.json 一模一样）

    private static func dict(from h: MagnetHit) -> [String: Any]? {
        let hash = h.infohash.lowercased()
        guard hash.count == 40, hash.allSatisfy({ $0.isHexDigit }), !h.title.isEmpty else { return nil }
        guard h.magnet.lowercased().hasPrefix("magnet:") else { return nil }
        let q = quality(h)
        return [
            "infohash": hash,
            "title": h.title,
            "magnet": h.magnet,
            "poster": h.cover,
            "shots": [String](),
            "quality": q,
            "size": h.sizeText,
            "date": h.date,
            "cast": h.cast,
            "page": h.page,
            "added": todayText,
            "series": "",
            "vg": "",
            "vgtitle": "",
            "site_poster": "",
        ]
    }

    /// 画质归一：跟片墙 ingest 那条同一套口径（片名写 1080p 的一律按 1080P，
    /// 2160/4K/UHD 或从 4K 分类抓来的按 4K，其它照站上给的）。
    private static func quality(_ h: MagnetHit) -> String {
        let hay = h.title.uppercased()
        if hay.contains("1080P") || hay.contains("1080I") { return "1080P" }
        if hay.contains("720P") { return "720P" }
        if h.is4K || hay.contains("2160") || hay.contains("4K") || hay.contains("UHD") { return "4K" }
        return h.quality
    }

    // MARK: - 落盘队列

    private static func drainPending() -> [[String: Any]]? {
        guard let f = pendingFile, let d = try? Data(contentsOf: f),
              let raw = try? JSONSerialization.jsonObject(with: d),
              let arr = raw as? [[String: Any]],
              !arr.isEmpty else { return nil }
        return arr
    }

    private static func stashPending(_ rows: [[String: Any]]) {
        guard let f = pendingFile, !rows.isEmpty else { return }
        // 最多留 800 条，别让一个缓存文件无限长
        let keep = rows.count > 800 ? Array(rows.suffix(800)) : rows
        guard let d = try? JSONSerialization.data(withJSONObject: keep) else { return }
        try? d.write(to: f, options: .atomic)
    }

    private static func clearPending() {
        if let f = pendingFile { try? FileManager.default.removeItem(at: f) }
    }

    /// 按 infohash 合并两份，新的覆盖旧的。
    private static func mergeRows(_ a: [[String: Any]],
                                  _ b: [[String: Any]]) -> [[String: Any]] {
        var byHash: [String: [String: Any]] = [:]
        for r in a + b {
            guard let h = r["infohash"] as? String, !h.isEmpty else { continue }
            byHash[h] = r
        }
        return Array(byHash.values)
    }

    private static var todayText: String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date())
    }
}
