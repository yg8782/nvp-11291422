import Foundation

/// 内置磁力站清单 —— 片墙这一路的地址只在这里取。
///
/// 真正的主子现在是 `SiteConfig`：设置页「站点配置」粘一行 `xxxclub.hosts = 新域名`
/// 就换源，不用重装。这里保留原来那几个名字，是因为工程里有十几处在用它，
/// 改成薄薄一层转发，调用点不用动、行为也不会变。
///
/// 历史教训写在下面，别删：这类站换域名是常态，可「主站叫什么」不该靠记忆——
/// 之前记成了 xxxchub（根本没这个域名，NXDOMAIN），白跑一整轮。
enum MagnetSites {

    /// 站名（界面上怎么称呼它）。
    static let title = "XXXClub"

    /// 主站。
    static var primary: String { SiteConfig.base("xxxclub.hosts") }

    /// 地址列表。按顺序试，第一个能出片的就是这次的源。
    static var mirrors: [String] { SiteConfig.values("xxxclub.hosts") }

    /// 按「这一刻哪个域名真能连上」排个序，能连的先试。
    ///
    /// 为什么要这一步：被网络层面挡掉（或者已经不解析）的域名，硬抓要白等好几分钟
    /// 才轮到下一个。先并发探一遍（每个就几秒、只取 1KB），把能连的排前面，
    /// 一次抓片的等待就短得多，也不用为了某一个域名去挂梯子。
    ///
    /// 判据来自 `SiteConfig.probeOne`：通/慢 → 最前；被挡（403 挑战页）→ 次之，
    /// 这种在 App 里能靠过验证解决；站有问题（5xx）/ 不通 / 超时 → 排到最后。
    static func reachableFirst(_ bases: [String]) async -> [String] {
        let list = bases
        guard list.count > 1 else { return list }
        var rank = [Int](repeating: 8, count: list.count)
        await withTaskGroup(of: (Int, Int).self) { group in
            for (i, b) in list.enumerated() {
                group.addTask {
                    let (state, _, _) = await SiteConfig.probeOne(b)
                    switch state {
                    case "通", "慢":  return (i, 1)
                    case "被挡":      return (i, 2)
                    case "站有问题":  return (i, 4)
                    default:          return (i, 8)
                    }
                }
            }
            for await (i, r) in group { rank[i] = r }
        }
        let pairs = zip(list, rank).map { (base: $0.0, rank: $0.1) }
        return pairs.sorted { a, b in a.rank == b.rank ? false : a.rank < b.rank }.map { $0.base }
    }

    /// 站上 4K 分类在页面上的写法（只用于显示；URL 里那一段是编号 4，
    /// 在 MagnetCrawler 的搜索模板里，那种改了要动代码，不放进可改配置里装作能改）。
    static let uhdCategory = "2160p/UHD/4K"

    /// 内置那一份（设置页「恢复内置」用的就是它）。
    static var defaultList: [String] { SiteConfig.defaults("xxxclub.hosts") }

    /// 界面上「内置站点」那一行。
    static var summary: String { "\(title) · \(primary)" }

    /// 常见的记错写法 → 真地址。只认「整串就是这个主机名」，不动用户写的别家站。
    private static var typoHosts: [String: String] {
        [
            "xxxchub": primary,
            "xxxchub.com": primary,
            "xxxclub": primary,
            "xxx-club": primary,
            "xxx-club.to": primary
        ]
    }

    /// 洗一遍：补协议、去掉尾巴斜杠、纠正记错的主机名。
    static func sanitize(_ raw: String) -> String {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return primary }

        var s = t
        let low = s.lowercased()
        if !low.hasPrefix("http://") && !low.hasPrefix("https://") { s = "https://" + s }

        guard let u = URL(string: s), var host = u.host?.lowercased(), !host.isEmpty else {
            return t           // 解析不出来就原样还回去，别把用户填的东西吞掉
        }
        if host.hasPrefix("www.") { host = String(host.dropFirst(4)) }
        if let fixed = typoHosts[host] { return fixed }

        while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
        return s
    }

    /// 地址列表：逗号/换行/空格/分号都能分隔；清空或全洗没了就回落到内置。
    static func list(from raw: String) -> [String] {
        let parts = raw.split(whereSeparator: {
            $0 == "," || $0 == "\n" || $0 == " " || $0 == "；" || $0 == ";"
        })
        var out: [String] = []
        for p in parts {
            let cleaned = sanitize(String(p))
            if cleaned.isEmpty { continue }
            if !out.contains(cleaned) { out.append(cleaned) }
        }
        return out.isEmpty ? defaultList : out
    }

    /// 内置站的域名（洗标题水印那类地方用）。
    static var hosts: [String] { SiteConfig.hosts("xxxclub.hosts") }
}
