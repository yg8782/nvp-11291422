import Foundation
import SwiftUI
import UIKit
import CoreImage
import CryptoKit

/// 封面总仓：没图的自己去公开站找，找到就**下载下来装进客户端**，
/// 之后列表直接读本地文件，不走网络，断网也能看。
///
/// 片单里有几类生来没封面：115 库（站上那份清单里 cover 是空的）、
/// 本地视频（没抽到帧）。
/// 这一层按番号去**不用账号**的公开站拿官方封面图：
/// fourhoi（missav 那套 800×538 原图）→ DMM 官方图床 → missav 搜索页 → javtiful。
/// 没番号的（国产中文名、欧美大厂）拿去掉水印和画质标记的标题去搜，搜到的必须对得上才算。
///
/// 更新节奏：每天补一次缺的（失败过的第二天再试一遍），
/// 每周把已有封面在后台悄悄重抓一遍（同文件名覆盖，界面不闪）。
final class CoverStore: ObservableObject {
    static let shared = CoverStore()

    /// 每补到一张 +1，界面靠它刷新
    @Published private(set) var rev = 0
    /// 刷新节流：补图是一条一条来的（每 0.36 秒一条），
    /// 以前每补一张就发一次变更，主屏上挂着的一千多张卡就整体重绘一遍——
    /// 补图那十几分钟里界面一直一卡一卡的。现在攒一小会儿统一发一次。
    private var revPending = false
    /// 后台还在补
    @Published private(set) var filling = false
    /// 这一轮补到几张 / 试着查了几条
    @Published private(set) var hitCount = 0
    @Published private(set) var tryCount = 0
    /// 客户端里一共装着多少张
    @Published private(set) var installed = 0
    /// 这一轮里有多少张是直接从自家站上拿到的
    @Published private(set) var siteHitCount = 0
    /// 最近一条没补成的原因（设置页里显示，方便排查是哪一步没通）
    @Published private(set) var lastFail = ""
    /// 这一轮里有多少张是从视频里抓帧来的
    @Published private(set) var frameHitCount = 0

    private let hitsKey = "nv.cover.local.v3"
    private let missKey = "nv.cover.local.miss.v3"
    /// 占位卡（画出来顶空的）单独记一份。
    /// 它不能混进 hits：混进去就等于"这部的封面已经有了"，以后补到真的也不再去取。
    /// 放这里，界面照样显示这张卡（不至于是一块黑），但只要条件具备就还会去问一次。
    private let softKey = "nv.cover.soft.v1"
    private var soft: [String: String] = [:]
    /// 哪些 key 存的是**官网原图**（FANZA / DMM 的 package 大图，800×538 横版）。
    ///
    /// 用户的原话是「封面和官网一致，规格也一致」——那卡片框就得按官网这张的
    /// 真实比例摆，不能再拿 2:3 的竖框去裁它。但站上那批 360×540 的缩略图
    /// 该走竖框，两者不能混，所以这里单独记一份（只记文件名，重启后仍然有效）。
    private let vendorWideKey = "nv.cover.vendorwide.v1"
    private var vendorWide: Set<String> = []
    private let sweepKey = "nv.cover.sweep.v2"
    private let fullKey = "nv.cover.full.v2"

    /// 同一条查失败之后，隔多久才值得再试（秒）。
    /// 以前是 20 小时 —— 一次网络抽风就得等一整天，界面上一直灰着。
    /// 现在半小时就能再试一次，但仍保留每日一次的整批重扫。
    private let retryAfter: Double = 30 * 60
    /// 每天补缺
    private let dailyGap: Double = 20 * 3600
    /// 先画了占位卡的那些，隔多久再回头问一次真封面（6 小时）
    static let softRetry: Double = 6 * 3600
    /// 每周整批重抓一遍（官方封面换图时能跟上）
    private let weeklyGap: Double = 7 * 24 * 3600
    private let maxHits = 6000
    private let maxMiss = 4000

    /// key → 本地文件名
    private var hits: [String: String] = [:]
    /// key → 上次失败时间
    private var miss: [String: Double] = [:]
    /// 本地真实存在的文件名
    private var ready: Set<String> = []

    private let dir: URL

    private struct Job {
        let key: String
        let code: String
        let title: String
        /// 已经有了也要重抓（每周刷新 / 手动补）
        let force: Bool
        /// 自家站上预先备好的封面（115 库那批），按顺序试，命中就不用去外面找
        let sites: [String]
        /// 按番号在自家站上取的封面（站内已有的官方海报按番号铺了一份）。
        /// 带番号的条目走这条，不用拼目录、不用去公网站撞墙。
        let codeSites: [String]
        /// 115 的 pickcode：站上没有、公开站也搜不到的条目，最后从视频里抓一帧
        let pickcode: String
        /// 先去片商官网 / 公开站拿官方大图，拿不到再退回自家站那批
        let vendorFirst: Bool
        /// 这条片在界面上用的卡片框比例（入库就按它裁好，卡片不用再硬塞）
        let aspect: CGFloat
    }

    private var jobs: [Job] = []
    private var queued: Set<String> = []
    private var active = 0
    /// 三路并行：既能把一千多部补完，又不会把人家站点刷烦
    private let maxParallel = 5

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask)[0]
        dir = base.appendingPathComponent("nv-covers", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // 这堆图几百兆，别跟着 iCloud 一起备份
        var vals = URLResourceValues()
        vals.isExcludedFromBackup = true
        var d = dir
        try? d.setResourceValues(vals)

        if let d = UserDefaults.standard.data(forKey: hitsKey),
           let m = try? JSONDecoder().decode([String: String].self, from: d) {
            hits = m
        }
        if let d = UserDefaults.standard.data(forKey: missKey),
           let m = try? JSONDecoder().decode([String: Double].self, from: d) {
            miss = m
        }
        if let d = UserDefaults.standard.data(forKey: softKey),
           let m = try? JSONDecoder().decode([String: String].self, from: d) {
            soft = m
        }
        if let d = UserDefaults.standard.data(forKey: vendorWideKey),
           let m = try? JSONDecoder().decode([String].self, from: d) {
            vendorWide = Set(m)
        }
        // 抓取规则升级过之后，以前判失败的那批要重新试一遍。
        // 不清这个，欧美那屏灰块得等半小时才轮得到重试。
        let ruleKey = "nv.cover.rule"
        if UserDefaults.standard.string(forKey: ruleKey) != CoverStore.ruleVersion {
            miss.removeAll()
            UserDefaults.standard.set(CoverStore.ruleVersion, forKey: ruleKey)
            UserDefaults.standard.removeObject(forKey: missKey)
        }
        // 以前那套「拿标题去公开站泛搜」搜回来的是同一张宣传图，
        // 一整个专区几十张卡全顶着同一张脸。那批图已经存在本机里，
        // 光改规则它们还在。升到这一版整库清一次，让它们按新规则重抓。
        let purgeKey = "nv.cover.purge.v4"
        if UserDefaults.standard.string(forKey: purgeKey) != "1" {
            if let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) {
                for n in names { try? FileManager.default.removeItem(at: dir.appendingPathComponent(n)) }
            }
            hits.removeAll()
            miss.removeAll()
            soft.removeAll()
            UserDefaults.standard.removeObject(forKey: hitsKey)
            UserDefaults.standard.removeObject(forKey: missKey)
            UserDefaults.standard.removeObject(forKey: softKey)
            UserDefaults.standard.set("1", forKey: purgeKey)
        }
        scanDisk()
    }

    /// 抓取规则版本：改一次，失败记录就作废一次
    static let ruleVersion = "2026-11-22-codeindex"
    /// 没有番号那批的 key 盐：站上换了封面就改一次
    static let euSalt = "|eu2"

    private func scanDisk() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        ready = Set(names.filter { $0.hasSuffix(".jpg") })
        installed = ready.count
    }

    // MARK: - 对外

    /// 本机这张图存的比例（读一次文件头就记住；卡片一屏几十张，开销可以忽略）
    private var shapeCache: [String: CGFloat] = [:]
    /// 已经因为「比例不对」重抓过一遍的，别反复删
    private var reshapeDone: Set<String> = []

    private func shapeRatio(of name: String) -> CGFloat? {
        if let r = shapeCache[name] { return r }
        guard let sz = pixelSize(of: name), sz.height > 1, sz.width > 1 else { return nil }
        let r = sz.width / sz.height
        shapeCache[name] = r
        return r
    }

    /// 作废一份存下来的封面：删文件、从索引里摘掉，再让 claim 按新规矩重抓。
    private func forget(_ name: String, key: String) {
        let u = dir.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: u)
        ready.remove(name)
        shapeCache.removeValue(forKey: name)
        hits.removeValue(forKey: key)
        soft.removeValue(forKey: key)
        ImageStore.shared.forget(u)
        saveHits()
    }

    /// 这条的封面（本地文件）。没有就返回 nil，界面显示占位、由 claim 去补。
    func cover(for item: VideoItem) -> URL? {
        let key = CoverStore.key(code: item.code, title: item.displayTitle)
        guard !key.isEmpty else { return nil }
        // 真封面优先；没有再退回上次画的那张占位卡（有它至少不是一块黑）
        if let name = hits[key], ready.contains(name) {
            // 老版本一律按 2:3 存的图：遇上横框（欧美 1.78）或日本区的 147:200 框，
            // 比例差得多，摆上去一定小一截。这里当场作废重抓，滚到哪修到哪，
            // 不用等「下次整库重刷」，也不会一次性把几千张全删掉。
            let target = CoverStore.targetAspect(for: item)
            if !reshapeDone.contains(key), let r = shapeRatio(of: name),
               abs(r - target) / target > 0.10 {
                reshapeDone.insert(key)
                forget(name, key: key)
                claim(item, force: true)
                return nil
            }
            // 4.345：入库不再留「模糊铺底 + 居中」那种图，一律裁满。老版本存下来的
            // 那批铺底图比例是对的（本来就是照框做的大小），上面那道比例检查拦不住，
            // 只能按文件时间认：这份图比本版发布早，就当作废、按新规矩重抓一次。
            // 只动竖框区（日本那几格）；欧美区一直是 2:3 贴合的，不用重刷。
            // 判据用文件修改时间，所以只会重刷一遍，不会来回折腾。
            if target < 1 {
                let u = dir.appendingPathComponent(name)
                let attrs = try? FileManager.default.attributesOfItem(atPath: u.path)
                let mtime = attrs?[.modificationDate] as? Date ?? .distantPast
                if mtime < CoverStore.posterCutoff {
                    forget(name, key: key)
                    claim(item, force: true)
                    return nil
                }
            }
            return dir.appendingPathComponent(name)
        }
        if let name = soft[key], ready.contains(name) {
            return dir.appendingPathComponent(name)
        }
        return nil
    }

    /// 这条片子手上有没有**真**封面（不算占位卡、不算品牌卡）。
    /// 专区那边用它判断「还要不要再去截自己的画面」——
    /// 以前判的是「地址是不是 nil」，可占位卡也是地址，一旦画了占位卡
    /// 就再也不去截帧了，那张卡就永远是占位。
    func hasRealCover(_ item: VideoItem) -> Bool {
        let key = CoverStore.key(code: item.code, title: item.displayTitle)
        guard !key.isEmpty else { return false }
        if let name = hits[key], ready.contains(name) { return true }
        // 115 库那批：条目自带 coverPath（站上的图）也算有
        return false
    }

    /// 排队补这一条。重复调用是幂等的，滚动时反复调也没关系。
    func claim(_ item: VideoItem, force: Bool = false) {
        // 本地视频自己抽到了帧就不用管，没抽到才去外面找
        if item.source == "local", !item.coverPath.isEmpty,
           FileManager.default.fileExists(atPath: item.coverPath) { return }

        let key = CoverStore.key(code: item.code, title: item.displayTitle)
        guard !key.isEmpty else { return }
        if !force {
            if let name = hits[key], ready.contains(name) { return }
            if queued.contains(key) { return }
            if let t = miss[key], Date().timeIntervalSince1970 - t < retryAfter { return }
        } else if queued.contains(key) {
            return
        }

        queued.insert(key)
        // 115 库那批：id 就是 115 的 pickcode。站上的图库里没有这张，
        // 片商官网也认不出片名，最后只能从这条视频里抓一帧。
        let pc = item.source == "115"
            ? item.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            : ""
        // 插队首：刚滚到眼前的那几条先补，别让你盯着一屏灰块等十分钟
        jobs.insert(Job(key: key,
                        code: item.code.trimmingCharacters(in: .whitespacesAndNewlines),
                        title: item.displayTitle,
                        force: force,
                        sites: CoverStore.siteCoverURLs(for: item),
                        codeSites: CoverStore.codeCoverURLs(
                            code: item.code.trimmingCharacters(in: .whitespacesAndNewlines),
                            title: item.displayTitle),
                        pickcode: pc,
                        vendorFirst: CoverStore.prefersVendorPoster(item),
                        aspect: CoverStore.targetAspect(for: item)), at: 0)
        pump()
    }

    /// 攒一会儿再发一次变更，别一张图一次
    private func bumpRev() {
        if revPending { return }
        revPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
            guard let self else { return }
            self.revPending = false
            self.rev &+= 1
        }
    }

    /// 自家站上预先备好的封面地址。
    /// 115 库那一千多部的条目 id 就是 115 的 pickcode，服务端按 `<pickcode>.jpg`
    /// 存了一份从官方图源抓来的封面（cv 是日本那批，eu 是欧美那批）。
    /// 走自己的域名取图，国内直连没有墙、没有 Cloudflare 人机校验，几乎必中；
    /// 拿到就落进客户端，后面断网也能看。
    ///
    /// 顺序：先缩略图（`_s`，每张十来 KB）再原图。
    /// 一千多部一次性重拉时，15MB 和 150MB 的差别就是「两分钟」和「二十分钟」，
    /// 而卡片上根本看不出这个差别。
    static func siteCoverURLs(for item: VideoItem) -> [String] {
        var out: [String] = []

        let base = Defaults.siteBase.hasSuffix("/") ? String(Defaults.siteBase.dropLast())
                                                    : Defaults.siteBase
        // 图在两个域名上各放一份，内容不全一致：先问主站（片单就是从它拉的，肯定通），
        // 再问图床，缺的互相补上。
        var bases: [String] = [base]
        for h in ImageStore.coverHosts where "https://\(h)" != base { bases.append("https://\(h)") }
        // 站上的图是同名覆盖的，前面还挂着一层 CDN 缓存；不带版本号会一直发回旧图，
        // 所以统一带上封面版本，补过图就换一个值。
        let v = "?v=\(Defaults.coverRev)"

        // 片单里写明了封面路径的，这个最准，别再去各专区猜目录。
        //
        // ⚠️ 这一步必须放在「pickcode 至少 15 位」那道检查**前面**：
        // 日本区（msv / jdb / jdbm）的条目 id 是站内的短 id（6~9 位，如 822W69），
        // 以前先过 pickcode 检查就直接 return 了，相对路径这条永远走不到 ——
        // 图上明明就在站上（实测 60 张全 200），客户端却一条都没去请求，
        // 用户看到的就是「日本区有的封面不显示」。
        let cp = item.coverPath
        if cp.hasPrefix("/"), cp.lowercased().hasSuffix(".jpg") {
            let thumb = String(cp.dropLast(4)) + "_s.jpg"
            for b in bases {
                out.append("\(b)\(thumb)\(v)")
                out.append("\(b)\(cp)\(v)")
            }
        }

        // 磁力站详情页上那张封面：抓片时就一起取回来了，最贴这部片，先试它。
        // （欧美这批片商官网常常认不出片名、站上图库里也没有，这张往往就是唯一能用的封面。）
        let ext = item.coverPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let extLow = ext.lowercased()
        if extLow.hasPrefix("http://") || extLow.hasPrefix("https://") { out.insert(ext, at: 0) }

        let pc = item.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // pickcode 是 17 位左右的字母数字，站上其它专区（javdb 那批六位 id）不会误撞。
        // 撞不上就到此为止：上面的相对路径已经是最准的那一条了。
        guard pc.count >= 15, pc.count <= 24,
              pc.allSatisfy({ ($0.isLetter && $0.isASCII) || ($0.isNumber && $0.isASCII) })
        else { return out }

        // 猜目录：欧美那批在 eu，日本在 cv / jp，Milfy 单独一格。
        // 认得出是欧美厂牌的，就别先去日系目录白问两轮——一张卡少四次无效请求。
        let western = !item.studio.isEmpty
            || item.tags.contains { $0.contains("欧美") }
            || item.label.contains("欧美")
        let dirs = western ? ["eu", "milfy", "cv", "jp"] : ["cv", "jp", "eu", "milfy"]
        for b in bases { out += dirs.map { "\(b)/\($0)/\(pc)_s.jpg\(v)" } }
        for b in bases { out += dirs.map { "\(b)/\($0)/\(pc).jpg\(v)" } }
        // 一张卡最多问这么多：再多也只是把同一个「没有」问上十几遍，
        // 一整屏卡都这么干，补图队列就彻底堵住了
        return out
    }

    /// 按番号在自家站上取封面。
    /// 服务端把站内已有的官方海报按 `<番号>_s.jpg` 又铺了一份（cvcode 目录），
    /// 客户端不用猜专区目录、不用去公网站撞墙，一个地址就命中。
    /// 115 库里那一大批中文名、原清单没写封面的条目，只要标题里带番号就能靠这条变现。
    static func codeCoverURLs(code: String, title: String) -> [String] {
        let codes = CoverNet.codeCandidates(code: code, title: title)
        guard !codes.isEmpty else { return [] }
        let base = Defaults.siteBase.hasSuffix("/") ? String(Defaults.siteBase.dropLast())
                                                    : Defaults.siteBase
        var out: [String] = []
        var seen = Set<String>()
        for c in codes.prefix(2) {
            let safe = c.uppercased()
            guard !safe.isEmpty,
                  safe.allSatisfy({ ($0.isLetter && $0.isASCII)
                                    || ($0.isNumber && $0.isASCII)
                                    || $0 == "-" || $0 == "_" }) else { continue }
            guard seen.insert(safe).inserted else { continue }
            // `?c=` 是这批按番号铺的图的版本号：以后补了新图就改这个值，
            // 不跟人家封面的 coverRev 混在一起，免得一改就把四千张全作废。
            out.append("\(base)/cvcode/\(safe)_s.jpg?c=1")
            out.append("\(base)/cvcode/\(safe).jpg?c=1")
        }
        return out
    }

    /// 一整批没封面的排队（片单重建 / 进专区时调）
    func claimAll(_ list: [VideoItem]) {
        for it in list {
            let k = CoverStore.key(code: it.code, title: it.displayTitle)
            // 只有占位卡的也算缺：它随时可能被真封面顶掉
            if k.isEmpty || hits[k] == nil { claim(it) }
        }
    }

    /// 每天补一次缺的、每周整批刷一遍。片单每次重建都会走一下，够用不了几毫秒。
    func sweepIfNeeded(_ list: [VideoItem]) {
        guard !list.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        let lastDaily = UserDefaults.standard.double(forKey: sweepKey)
        let lastFull = UserDefaults.standard.double(forKey: fullKey)

        if now - lastDaily > dailyGap {
            UserDefaults.standard.set(now, forKey: sweepKey)
            // 新的一天：昨天没搜到的再试一次（公开站偶发 403 / 抽风很常见）
            miss.removeAll()
            saveMiss()
            scanDisk()
            // 顺手把已经存进本地的「白板官图」剔掉（见 purgeWhitePosters 的说明）。
            // 只在新一天那一次跑，平时滚卡片完全不受影响。
            purgeWhitePosters(list)
            claimAll(list)
        }

        if now - lastFull > weeklyGap {
            UserDefaults.standard.set(now, forKey: fullKey)
            for it in list { claim(it, force: true) }
        }
    }

    /// 把本地库里那批「图还没印出来」的白板剔掉。
    ///
    /// 来路：片商官网有些片（还没正式开卖、或者干脆没这张图）给的是
    /// now_printing.jpg —— 白底、一行黑字、灰框，720×980、二十来 KB。
    /// 它尺寸合格、是正经 JPEG，以前照样入库，屏幕上就是一块白板。
    /// 4.355 起安装时已经拦掉了（`isBlank` 加了白底判据），这里清的是老版本存下来的那批。
    ///
    /// 只清「带番号的日本竖框」条目、只读 60KB 以下的文件（真官图都在 100KB 以上，
    /// 直接跳过不读盘），一天一次。
    private func purgeWhitePosters(_ list: [VideoItem]) {
        var n = 0
        for it in list where CoverStore.prefersVendorPoster(it) {
            let k = CoverStore.key(code: it.code, title: it.displayTitle)
            guard !k.isEmpty, let name = hits[k] else { continue }
            let u = dir.appendingPathComponent(name)
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: u.path),
                  let size = attrs[.size] as? Int, size > 2000, size < 60000,
                  let d = try? Data(contentsOf: u),
                  let img = UIImage(data: d),
                  CoverNet.isBlank(img) else { continue }
            forget(name, key: k)
            n += 1
            if n >= 300 { break }
        }
        if n > 0 { bumpRev() }
    }

    /// 手动「补全所有缺封面」：把失败冷却也一起清掉，整批从头再试一遍
    func refillAll(_ list: [VideoItem]) {
        miss.removeAll()
        saveMiss()
        hitCount = 0
        tryCount = 0
        siteHitCount = 0
        lastFail = ""
        // 注意别用 cover(for:) 判：现在它会连占位卡一起返回，
        // 「手动补全所有缺封面」要补的正是那些只有占位卡的。
        for it in list {
            let k = CoverStore.key(code: it.code, title: it.displayTitle)
            if k.isEmpty || hits[k] == nil { claim(it, force: false) }
        }
    }

    // MARK: - 官图竖版修复（Jasna / LTX / MissAV 那三格）

    /// 用户报的是这三件事：封面歪、大小不一致、不是官方原图。
    ///
    /// 三个其实是同一件事的三个症状：
    /// · 站上给的那份是 FANZA 的「封面+封底」横版拼图（800×538 / 480×323 / 330×222 混着来），
    ///   塞进 147:200 的竖卡框就成了「歪的」（渲染那边已经改成只取右半正面）；
    /// · 尺寸从 330 到 800 不等，卡片一屏里看着大小不一、还有的发虚；
    /// · 官网那张 720×980 的正面大图（自家镜像里就有）只有一部分条目换上了。
    ///
    /// 这条队列就是干第三件事：**只挑「现在那张不是竖版大图」的条目**，
    /// 一张一张换成官网 720×980 的正面图。换过的不再排队（记 14 天），
    /// 队列落盘、可续跑，一次 6 张、间隔 2 秒，不抢主线程也不刷人家站点。
    private let repairKey = "nv.cover.portraitRepair.v1"
    private let repairDoneKey = "nv.cover.portraitRepairDone.v1"
    private let repairTriesKey = "nv.cover.portraitRepairTries.v1"
    private var repairQueue: [String] = []
    private var repairMap: [String: VideoItem] = [:]
    private var repairDone: [String: Double] = [:]
    /// 每条试过几次（换不上就再来，三次算这条没有官图）
    private var repairTries: [String: Int] = [:]
    /// 本次启动已经修了几张（上限 200，剩下的下次启动接着来）
    private var repairSessionCount = 0
    private var repairLoaded = false
    private var repairPumping = false
    private var repairScanning = false

    private func loadRepair() {
        guard !repairLoaded else { return }
        repairLoaded = true
        if let d = UserDefaults.standard.data(forKey: repairKey),
           let a = try? JSONDecoder().decode([String].self, from: d) {
            repairQueue = a
        }
        if let d = UserDefaults.standard.data(forKey: repairDoneKey),
           let m = try? JSONDecoder().decode([String: Double].self, from: d) {
            repairDone = m
        }
        if let d = UserDefaults.standard.data(forKey: repairTriesKey),
           let m = try? JSONDecoder().decode([String: Int].self, from: d) {
            repairTries = m
        }
    }

    private func saveRepair() {
        if let d = try? JSONEncoder().encode(repairQueue) {
            UserDefaults.standard.set(d, forKey: repairKey)
        }
        if let d = try? JSONEncoder().encode(repairDone) {
            UserDefaults.standard.set(d, forKey: repairDoneKey)
        }
        if let d = try? JSONEncoder().encode(repairTries) {
            UserDefaults.standard.set(d, forKey: repairTriesKey)
        }
    }

    /// 本地这张封面的像素尺寸（只读文件头，不解整张图）
    private func pixelSize(of name: String) -> CGSize? {
        let u = dir.appendingPathComponent(name)
        guard let src = CGImageSourceCreateWithURL(u as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Double,
              let h = props[kCGImagePropertyPixelHeight] as? Double,
              w > 0, h > 0 else { return nil }
        return CGSize(width: w, height: h)
    }

    /// 片单到了之后调一次：把「还不是竖版大图」的那批排进修复队列。
    ///
    /// 只认日本带番号的那批（prefersVendorPoster 就是这个意思），欧美那张走官网横版，
    /// 不掺和。队列空着才扫，扫一次大概几百毫秒（读两千张图的文件头），放后台。
    func repairPortraitsIfNeeded(_ list: [VideoItem]) {
        guard !list.isEmpty else { return }
        loadRepair()
        if !repairQueue.isEmpty { pumpRepair(); return }
        guard !repairScanning else { return }
        repairScanning = true
        let now = Date().timeIntervalSince1970
        // 这几个字典在别的线程上读不安全：先在主线程拍一份快照，后台只读快照
        let hitsSnap = hits
        let readySnap = ready
        let doneSnap = repairDone
        let queuedSnap = Set(repairQueue)
        let scanned = list.filter { CoverStore.prefersVendorPoster($0) }
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            var need: [String] = []
            var map: [String: VideoItem] = [:]
            var doneUpdate: [String: Double] = [:]
            for it in scanned {
                // 这一队只管日系那几格（卡片框 147:200）。欧美是横框，把它也扫进来
                // 会被判成「不是竖版 → 不合格」，然后一直重取、一直不合格，白烧流量。
                guard CoverStore.isJapanPoster(it) else { continue }
                let k = CoverStore.key(code: it.code, title: it.displayTitle)
                guard !k.isEmpty, !queuedSnap.contains(k) else { continue }
                if let t = doneSnap[k], now - t < 14 * 24 * 3600 { continue }
                var bad = true
                if let name = hitsSnap[k], readySnap.contains(name),
                   let sz = self.pixelSize(of: name) {
                    // 竖的、而且够大：已经是官图那一版，不用动
                    let portrait = sz.height >= sz.width
                    bad = !portrait || sz.width < 600
                }
                if bad {
                    need.append(k)
                    map[k] = it
                } else {
                    doneUpdate[k] = now
                }
            }
            await MainActor.run {
                self.repairScanning = false
                for (k, t) in doneUpdate { self.repairDone[k] = t }
                if !need.isEmpty {
                    self.repairQueue.append(contentsOf: need)
                    for (k, v) in map { self.repairMap[k] = v }
                    self.saveRepair()
                    NVTrace.note("封面修复 · 排入 \(need.count) 张（竖版官图）")
                    self.pumpRepair()
                } else {
                    self.saveRepair()
                }
            }
        }
    }

    /// 一次装 6 张，20 秒后回来量一遍尺寸：真换成竖版大图了才算做完。
    ///
    /// 为什么非量一遍不可：官网镜像里并不是每一部都有（新片还没搬过去），
    /// 这时候 claim 会退回站上那张横版拼图 —— 直接标成「已修复」的话，
    /// 这张就再也不会重试了，用户看到的就是「说是修了，还是那张歪的」。
    private func pumpRepair() {
        guard !repairPumping, !repairQueue.isEmpty else { return }
        // 每次启动最多修 200 张：一张 150KB 上下，再多就是几百兆流量，
        // 没必要一口气跑完；队列落盘了，下次启动接着来。
        guard repairSessionCount < 200 else {
            repairPumping = false
            NVTrace.note("封面修复 · 本轮到 200 张，剩下的下次启动继续（还排着 \(repairQueue.count) 张）")
            return
        }
        repairPumping = true
        let batch = Array(repairQueue.prefix(6))
        repairQueue.removeFirst(min(6, repairQueue.count))
        saveRepair()
        var requeue: [String] = []
        var watching: [String] = []
        for k in batch {
            guard let it = repairMap[k] else {
                // 条目这次不在片单里（切过区 / 片单重建）：不判死，放回队尾
                requeue.append(k)
                continue
            }
            // force：本地已经有图也要重取，取到的同名覆盖，界面不闪
            claim(it, force: true)
            watching.append(k)
            repairSessionCount += 1
        }
        if !requeue.isEmpty { repairQueue.append(contentsOf: requeue) }
        saveRepair()
        DispatchQueue.main.asyncAfter(deadline: .now() + 20.0) { [weak self] in
            guard let self else { return }
            self.verifyRepair(watching)
        }
    }

    /// 装完 20 秒量一次：竖的、够大 → 收工；否则放回队里（最多试 3 次）
    private func verifyRepair(_ keys: [String]) {
        var requeue: [String] = []
        for k in keys {
            var ok = false
            if let name = hits[k], ready.contains(name), let sz = pixelSize(of: name) {
                // 判「比例跟框对不对」而不是「是不是竖的」：日本区的框是 147:200，
                // 2:3 的竖图也不算合格；反过来欧美区那条路根本不进这个队列。
                let target = repairMap[k].map { CoverStore.targetAspect(for: $0) }
                    ?? CoverStore.officialPosterAspect
                let r = sz.width / max(sz.height, 1)
                ok = abs(r - target) / target <= 0.10 && sz.width >= 500
            }
            if ok {
                repairDone[k] = Date().timeIntervalSince1970
                repairTries.removeValue(forKey: k)
                repairMap.removeValue(forKey: k)
            } else {
                let n = (repairTries[k] ?? 0) + 1
                repairTries[k] = n
                if n >= 3 {
                    // 三次都换不上（官网镜像里真没有这部）：14 天后再来，别每轮都撞
                    repairDone[k] = Date().timeIntervalSince1970
                    repairTries.removeValue(forKey: k)
                } else if let it = repairMap[k] {
                    requeue.append(k)
                    repairMap[k] = it
                }
            }
        }
        if !requeue.isEmpty { repairQueue.append(contentsOf: requeue) }
        saveRepair()
        repairPumping = false
        if !repairQueue.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                self?.pumpRepair()
            }
        }
    }

    /// 还有多少张排着（设置页 / 自检里看得见，别让用户对着「怎么还没换好」干等）
    var portraitRepairPending: Int {
        loadRepair()
        return repairQueue.count
    }

    /// 官方海报批次。站点把欧美片封面全换成片商官网竖版原图之后，
    /// 客户端里那些「抽帧 / 占位卡」来的老图不会自己更新 —— 本地有图就不再问站点。
    /// 抬一版这个数字，启动时把网盘条目 / 欧美条目的本地图作废，
    /// 重新排队拉一遍（站点优先），拿到的就是官网那张。
    private let posterGenKey = "nv.cover.posterGen"
    // 4：站上封面统一换成 2:3（480×720）并补了占位卡，客户端里那批抽帧老图整批作废重取
    static let posterGen = 5

    // MARK: - 官方竖版大图（封面参差 / 带水印 / 糊的那批）

    /// 世代号变了就把「官方大图」那一批整批重取一次。
    /// 只动日本带番号的条目，欧美那批仍走片墙借图，互不牵扯。
    private let vendorGenKey = "nv.cover.vendorGen"
    /// 1：第一版。把站上那批 360×540 / 拼图封面换成片商官网的大图。
    /// 2：官网大图**原样存**（800×538，不再裁成 2:3），卡片框跟官网一个规格。
    ///    抬这一版会把老客户端里那批「被裁过」的官图整批重取一次。
    /// 3：官图改从**自家镜像**取（`cover.mirror.dmm`）。以前这条链第一步是
    ///    `pics.dmm.co.jp`，国内基本连不上，十次九次超时 —— 用户装了几版都说
    ///    「官网更新的图一张也没看到」，根子就在这儿。抬这一版会把之前失败过的
    ///    那批全部重新问一遍（旧图不删，新的到了同名覆盖）。
    /// 4：日本区改成**官方竖版大图**：源换成 `awsimgsrc` 那张 2184×1468 原图，
    ///    取图时先裁右半正面、存成 720×980 的竖版（不是以前那张 800×538 横版），
    ///    卡片铺满整格、不裁不变形。抬这一版会把老客户端里那批横版官图作废重取。
    /// 5：抽帧不再压住官图（`AppStore.computeCoverURLRaw` 里那道顺序掰正了），
    ///    官方来源多了一个「白板占位图」判废（`isBlank` 白底判据）。
    ///    抬这一版会把这一批从头再问一遍：之前问空过、被记进 miss 的片子
    ///    （镜像那会儿抽风、或者片源刚补上）这次都能重新拿到图，旧的图一张不删。
    static let vendorGen = 5

    /// 这条该按「片商官网大图」取：日本片、认得出番号。
    /// 横版卡片框（欧美）不掺和——那边走的是片墙 / 片商官网另一条链。
    static func prefersVendorPoster(_ it: VideoItem) -> Bool {
        if it.source == "local" { return false }
        if it.isWesternContent { return false }
        let raw = it.code.isEmpty ? (CoverNet.strictCode(it.displayTitle) ?? "") : it.code
        let code = CoverNet.normalizeCode(raw)
        guard !code.isEmpty, !CoverNet.isJunkCode(code) else { return false }
        return true
    }

    /// 已经装进客户端的官方大图（**不含**占位卡）。
    /// 界面拿它把站上那张旧的顶掉；没有就返回 nil，照原来的路走。
    func officialCover(for item: VideoItem) -> URL? {
        let key = CoverStore.key(code: item.code, title: item.displayTitle)
        guard !key.isEmpty, let name = hits[key], ready.contains(name) else { return nil }
        return dir.appendingPathComponent(name)
    }

    /// FANZA / DMM 官方 package 大图的原始规格：**800 × 538**（横版）。
    /// 官网商品页主图就是这一张；它家竖版只有 147×200，放大就是糊的，不能拿来当封面。
    static let officialWideAspect: CGFloat = 800.0 / 538.0

    /// 那张 800×538 里,**右半边**才是封面正面(竖版 147×200 的等比)。
    /// 左半边是封底/内页,横着摆进竖卡框必然「只占一半」。
    /// 日本区卡片框就按这个比例走:把右半正面裁出来,整张铺满,横竖都不变形。
    static let officialPosterAspect: CGFloat = 147.0 / 200.0

    /// 封面入库改成「一律裁满、不留模糊边」的那一版的时间点。
    /// 比这个早存下来的封面是按老规矩做的（上下糊边 + 中间一条真图），
    /// 滚到眼前时当场作废重抓一次；新存下来的图时间晚于它，不会再动。
    static let posterCutoff = Date(timeIntervalSince1970: 1795651200) // 2026-11-26

    /// 这张图是不是 FANZA 那种「左封底 + 右封面」的横版拼图。
    ///
    /// 只按尺寸认，而且要把范围收窄：拼图的宽高比在 1.48 上下（800×538 / 480×323 / 840×568）。
    /// 以前的条件是「只要是横图就裁右半」，结果把 16:9 的剧照（960×540）也当成拼图，
    /// 一刀切掉左边那块 —— 日本区那几张「歪的」就是这么来的。
    ///
    /// 宽度门槛从 440 降到 240：站上小图档只有 360 宽、有的预置图 560 宽，
    /// 按 440 拦会把一堆拼图判成「普通横图」，整张（封底+封面）塞进竖卡框，
    /// 屏幕上就是「这张是半张脸、那张是整张纸」。
    static func looksLikeJacketPair(_ img: UIImage) -> Bool {
        let w = img.size.width, h = max(img.size.height, 1)
        let r = w / h
        return r > 1.34 && r < 1.62 && w >= 240
    }

    /// 这条片在界面上会用多大的卡片框（宽/高）。
    /// 必须和界面那套判定一致 —— 入库时按这个比例把图做好，卡片那头才是 1:1 贴合；
    /// 对不上的话，`.fill` 会裁掉大半（看着歪）、`.fit` 会缩成一小块（大小不一）。
    static func targetAspect(for item: VideoItem) -> CGFloat {
        if isJapanPoster(item) { return officialPosterAspect }
        // 欧美和其它区一样走 2:3：实测站上欧美封面 100% 是 2:3 竖版海报，
        // 按官网横图 1.78 摆框只有 14% 的条目填得满，其余一屏里一张满一张缩。
        // 官网那张横图仍原样存着，详情页照看。
        return 2.0 / 3.0
    }

    /// 日系那几格：卡片框按 FANZA 正面 147:200 摆
    static func isJapanPoster(_ item: VideoItem) -> Bool {
        if item.coverPath.hasPrefix("/msv/")
            || item.coverPath.hasPrefix("/jdb/")
            || item.coverPath.hasPrefix("/jdbm/") { return true }
        if item.source == "115" { return true }   // 115 合集区也是这套竖框
        if item.label.contains("无码破解") { return true }
        return item.tags.contains { tag in
            tag.contains("Jasna") || tag.contains("LTX")
                || tag.contains("MissAV") || tag.contains("无码破解")
        }
    }

    /// 欧美那几格：卡片框按官网横图 1256×704 摆
    static func isWestern(_ item: VideoItem) -> Bool {
        if item.coverPath.hasPrefix("/eu/") || item.coverPath.hasPrefix("/milfy/") { return true }
        if item.vixenScene != nil { return true }
        if item.tags.contains(where: { $0.contains("欧美") }) { return true }
        if item.label.contains("欧美") { return true }
        return !item.studio.isEmpty
    }

    /// 这一条存的是不是官网那张横版原图。
    /// 界面拿它决定卡片框按哪个比例摆：官网的按 800×538 原样摆（不裁），
    /// 其余（站上缩略图 / 占位卡）仍走 2:3 竖框。
    /// 日本片那条的「官网原址」候选，按可信度排好（800×538 的 digital 那条排第一）。
    ///
    /// 卡片取图是一条链：**自家镜像 → 官网原址 → 站上原图**。
    /// 镜像里万一没这张（新片还没搬过去），第一步挂了要能接着往下走，
    /// 不然就停在空白那张上了 —— 用户看到的就是「新片没封面」。
    func vendorOriginals(for item: VideoItem) -> [URL] {
        guard CoverStore.prefersVendorPoster(item) else { return [] }
        let raw = item.code.isEmpty ? (CoverNet.strictCode(item.displayTitle) ?? "") : item.code
        let code = CoverNet.normalizeCode(raw)
        guard !code.isEmpty else { return [] }
        return CoverNet.dmmURLs(code).filter { !CoverMirror.isMirrored($0) }
    }

    /// 卡片每帧要问两次「这条是不是官网横图」（框比例 + 要不要裁正面），
    /// 每次都现拼 key 再查两个 Set —— 一屏 120 张卡就是几百次字符串拼接。
    /// 这里按 id 缓存，封面世代变了自动作废。
    private var wideFlagCache: [String: Bool] = [:]
    private var wideFlagRev = -1

    func hasOfficialWideCover(for item: VideoItem) -> Bool {
        if wideFlagRev != rev { wideFlagCache.removeAll(keepingCapacity: true); wideFlagRev = rev }
        if let hit = wideFlagCache[item.id] { return hit }
        let key = CoverStore.key(code: item.code, title: item.displayTitle)
        let r = !key.isEmpty && vendorWide.contains(key)
            && (hits[key].map { ready.contains($0) } ?? false)
        wideFlagCache[item.id] = r
        return r
    }

    /// 记下「这条存的是官网原图」，顺手落盘（重启后卡片框不会突然变回竖的）
    fileprivate func markVendorWide(_ key: String) {
        guard !key.isEmpty, vendorWide.insert(key).inserted else { return }
        if let d = try? JSONEncoder().encode(Array(vendorWide)) {
            UserDefaults.standard.set(d, forKey: vendorWideKey)
        }
    }

    /// 记下「这条存的是**竖版正面**」：把横版标记撤掉。
    /// 卡片那边看到「不是横版官图」就不会再对这张竖图裁右半
    /// —— 以前存横图、卡片裁，是对的；现在存的就是裁好的竖图，再裁一次只剩一条边。
    fileprivate func markVendorPortrait(_ key: String) {
        guard !key.isEmpty, vendorWide.remove(key) != nil else { return }
        if let d = try? JSONEncoder().encode(Array(vendorWide)) {
            UserDefaults.standard.set(d, forKey: vendorWideKey)
        }
    }

    /// 整批换成官方大图：只在世代号变了的那一次动手，之后不再重来。
    ///
    /// 官图换代队列（可续跑）。
    ///
    /// **不删旧图、不清 hits**：升级是「后台一张张换」，旧封面一直顶在屏幕上，
    /// 新图下完同名覆盖、当场换过去。删了再补的话，用户装上新版会看到满屏空白，
    /// 以为封面全丢了。
    private let portraitKey = "nv.cover.portraitPending"
    private var portraitPending: [String] = []
    private var portraitLoaded = false
    private var portraitItems: [String: VideoItem] = [:]
    private var portraitPumping = false

    private func loadPortraitPending() {
        guard !portraitLoaded else { return }
        portraitLoaded = true
        if let d = UserDefaults.standard.data(forKey: portraitKey),
           let arr = try? JSONDecoder().decode([String].self, from: d) {
            portraitPending = arr
        }
    }

    private func savePortraitPending() {
        if let d = try? JSONEncoder().encode(portraitPending) {
            UserDefaults.standard.set(d, forKey: portraitKey)
        }
    }

    /// 片单到了之后接着换：每次取一批（24 张），取完隔一会儿再来下一批。
    /// 这样既不会一拥而上把并发占满，也不怕中途被杀 —— 队列在 UserDefaults 里。
    func resumePortrait(_ list: [VideoItem]) {
        guard !list.isEmpty else { return }
        loadPortraitPending()
        guard !portraitPending.isEmpty else { return }
        // 对照表建一次就够：三千多条每条算一遍 key 不便宜，而 applyMerged 会被调很多次
        if portraitItems.isEmpty {
            var map: [String: VideoItem] = [:]
            map.reserveCapacity(portraitPending.count)
            for it in list {
                let k = CoverStore.key(code: it.code, title: it.displayTitle)
                if !k.isEmpty { map[k] = it }
            }
            portraitItems = map
        }
        pumpPortraitPending()
    }

    private func pumpPortraitPending() {
        guard !portraitPumping else { return }
        loadPortraitPending()
        guard !portraitPending.isEmpty else { return }
        portraitPumping = true
        let batch = Array(portraitPending.prefix(24))
        portraitPending.removeFirst(min(24, portraitPending.count))
        savePortraitPending()
        for k in batch {
            if let it = portraitItems[k] {
                claim(it, force: true)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
            guard let self else { return }
            self.portraitPumping = false
            if !self.portraitPending.isEmpty { self.pumpPortraitPending() }
        }
    }

    func refreshVendorPosters(_ list: [VideoItem]) {
        let now = UserDefaults.standard.integer(forKey: vendorGenKey)
        guard now < CoverStore.vendorGen else { return }
        // ⚠️ 世代号要等**确认这一批真有东西要换**之后再记。
        // 以前是进门就记：冷启动第一帧片单还没到、list 是空的，号照样被记成新一版，
        // 等片单到了这道门就再也进不来 —— 用户装上新版发现「图还是老的」。

        // 换代：以前存的是「横版官图」（800×538），卡片靠现场裁右半；
        // 这一版开始统一存**裁好的竖版大图**（720×980，来自官网 2184×1468 原图）。
        //
        // 换法：不删旧图（删了就是满屏空白），而是把这一批的 key 记进一个**可续跑的队列**，
        // 一张张重取、同名覆盖。中途退出/被杀，下次启动接着换，不会停在半路。
        let targets = list.filter { CoverStore.prefersVendorPoster($0) }
        guard !targets.isEmpty else { return }
        UserDefaults.standard.set(CoverStore.vendorGen, forKey: vendorGenKey)

        loadPortraitPending()
        var keys: [String] = []
        keys.reserveCapacity(targets.count)
        for it in targets {
            let k = CoverStore.key(code: it.code, title: it.displayTitle)
            if !k.isEmpty { keys.append(k); miss.removeValue(forKey: k) }
        }
        // 只把「还标着横版」的和所有目标一起排进去；已经换好的（不在 vendorWide 里）也排一次，
        // 反正同名覆盖，取到就更新。
        portraitPending = keys
        savePortraitPending()
        saveMiss()
        // 先把 key→条目 的对照建好再开泵，否则第一批会因为查不到条目被白白跳过
        resumePortrait(list)
        // 不在这里一次性塞两千多条：交给 pumpPortraitPending，一次 24 张，
        // 滚到哪儿哪儿先换好，剩下的下一拍继续。
    }

    /// 这条的封面该不该按官网海报来。
    /// 115 库整批 + 欧美片（封面在 /eu/、挂着欧美标签）。
    /// 日本那批本来走的就是 javdb/DMM 官方图，不动。
    static func wantsOfficialPoster(_ it: VideoItem) -> Bool {
        // 欧美这批**不再**换成官网那张横图：卡片现在是 2:3 竖框，
        // 横的 backdrop 进去只能缩成中间一条（暗底 + 小图），比站上那张竖版海报差。
        // 官网横图仍保留在详情页用。
        if it.isWesternContent { return false }
        if it.coverPath.hasPrefix("/eu/") || it.coverPath.hasPrefix("/milfy/") { return false }
        if it.label.contains("欧美") { return false }
        if it.tags.contains(where: { $0.contains("欧美") }) { return false }
        return it.source == "115"
    }

    /// 一次性把老封面换掉。只在世代号变了的那一次动手，之后不再重来。
    func refreshOfficialPosters(_ list: [VideoItem]) {
        let now = UserDefaults.standard.integer(forKey: posterGenKey)
        guard now < CoverStore.posterGen else { return }
        UserDefaults.standard.set(CoverStore.posterGen, forKey: posterGenKey)

        var targets: [VideoItem] = []
        for it in list where CoverStore.wantsOfficialPoster(it) { targets.append(it) }
        guard !targets.isEmpty else { return }
        // ⚠️ 这一段原来的做法是「先把老封面全删掉，再全力去拉官网大图」。
        // 官方站一慢/一被挡，删掉的封面就再也补不回来 ——
        // 欧美 TVB 合集 99% 没封面、本地视频那区 70% 没封面，就是这么来的。
        // 现在的规矩：老封面一张都不删，新图取到了才 1:1 覆盖同名文件。
        let dead: [String] = []

        let d = dir
        DispatchQueue.global(qos: .utility).async {
            for name in dead {
                try? FileManager.default.removeItem(at: d.appendingPathComponent(name))
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                // 记录指向已删文件的那些一并清掉，这些片才会重新排队
                let alive = Set(self.hits.values.filter {
                    FileManager.default.fileExists(atPath: d.appendingPathComponent($0).path)
                })
                let gone = self.hits.filter { !alive.contains($0.value) }
                for (k, _) in gone { self.hits.removeValue(forKey: k) }
                self.hits = self.hits.filter { alive.contains($0.value) }
                self.ready = Set(self.hits.values)
                self.installed = self.ready.count
                // 以前「没找到」的冷却也清掉：这批片现在站上有官方图了
                self.miss.removeAll()
                // 画过的占位卡也一起作废，这批要按新顺序重新取真的
                self.soft.removeAll()
                self.saveHits()
                self.saveMiss()
                self.saveSoft()
                self.bumpRev()
                // 老封面仍然在，一律不删：只把「以前没找到」的冷却清掉，
                // 让卡片按需重问一次官网（取到了才覆盖，取不到就继续用老图）。
            }
        }
    }

    var queueCount: Int { jobs.count }

    // MARK: - 队列

    private func pump() {
        while active < maxParallel, !jobs.isEmpty {
            let job = jobs.removeFirst()
            active += 1
            filling = true
            Task { @MainActor [weak self] in
                let outcome = await CoverNet.install(key: job.key,
                                                     code: job.code,
                                                     title: job.title,
                                                     sites: job.sites,
                                                     dir: self?.dir,
                                                     codeSites: job.codeSites,
                                                     pickcode: job.pickcode,
                                                     vendorFirst: job.vendorFirst,
                                                     aspect: job.aspect)
                let saved = outcome.0
                let how = outcome.1

                guard let self else { return }
                self.queued.remove(job.key)
                self.tryCount += 1
                if saved != nil, how == "站点" {
                    self.siteHitCount += 1
                }
                if saved != nil, how == "占位卡" {
                    self.frameHitCount += 1
                }
                if let saved, how == "占位卡" {
                    // 占位卡只当"先顶一下"：界面照显示，但不写进 hits，
                    // 记一笔失败时间，过一阵还会再问一次真的。
                    self.soft[job.key] = saved
                    self.ready.insert(saved)
                    self.installed = self.ready.count
                    // 占位卡的重试别按半小时：那批几百条，半小时问一遍等于天天白跑。
                    // 这里把它压到 6 小时一次，既不堵队列，补上新图也能跟上。
                    self.miss[job.key] = Date().timeIntervalSince1970
                        + (CoverStore.softRetry - self.retryAfter)
                    ImageStore.shared.forget(self.dir.appendingPathComponent(saved))
                    self.bumpRev()
                    self.saveSoft()
                    self.saveMiss()
                } else if let saved {
                    self.hits[job.key] = saved
                    self.soft.removeValue(forKey: job.key)
                    self.ready.insert(saved)
                    self.hitCount += 1
                    self.installed = self.ready.count
                    self.miss.removeValue(forKey: job.key)
                    // 同名覆盖了，内存里那份旧图也得丢，不然还显示上一版
                    ImageStore.shared.forget(self.dir.appendingPathComponent(saved))
                    self.bumpRev()
                    self.saveHits()
                } else {
                    self.miss[job.key] = Date().timeIntervalSince1970
                    self.lastFail = how
                    self.saveMiss()
                }
                self.active -= 1
                // 补图过程中撞上「同一张图第二部片也拿到」的情况：这一轮把先拿到那张摘掉。
                self.dropEvicted()
                // 自家站上的图是我们的静态资源，不必留间隔；只有去公网站抓的时候
                // 才慢一点，别把人家站点刷烦。
                // 一千多部一次性换代时，这条决定是两分钟还是二十分钟。
                let gap: UInt64 = (saved != nil && how == "站点") ? 120_000_000 : 360_000_000
                try? await Task.sleep(nanoseconds: gap)
                self.filling = self.active > 0 || !self.jobs.isEmpty
                self.pump()
            }
        }
        if active == 0 && jobs.isEmpty { filling = false }
    }

    // MARK: - 存

    // [PERF] 以前每装好一张图就当场 JSON 编码整本 hits（几千条）再同步写 UserDefaults。
    // 一屏十几张、一划几十张，等于每帧都在主线程做几千条的序列化 + 磁盘写 ——
    // A10X 上就是用户说的「一划就卡死、像不动一样」。
    // 现在改成：装图只记账，攒 1 秒合并成一次；编码和写盘都挪到后台队列。
    private var savePending = false

    private func saveHits() { scheduleSave() }

    private func scheduleSave() {
        if savePending { return }
        savePending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self else { return }
            self.savePending = false
            if self.hits.count > self.maxHits {
                let drop = Array(self.hits.keys.prefix(self.hits.count - self.maxHits))
                for k in drop { self.hits.removeValue(forKey: k) }
            }
            let snapshotHits = self.hits
            let snapshotMiss = self.miss
            let hk = self.hitsKey
            let mk = self.missKey
            DispatchQueue.global(qos: .utility).async {
                if let d = try? JSONEncoder().encode(snapshotHits) {
                    UserDefaults.standard.set(d, forKey: hk)
                }
                if let d = try? JSONEncoder().encode(snapshotMiss) {
                    UserDefaults.standard.set(d, forKey: mk)
                }
            }
        }
    }

    private func saveSoft() {
        if soft.count > maxHits {
            let drop = Array(soft.keys.prefix(soft.count - maxHits))
            for k in drop { soft.removeValue(forKey: k) }
        }
        if let d = try? JSONEncoder().encode(soft) {
            UserDefaults.standard.set(d, forKey: softKey)
        }
    }

    /// 老版本会把站上那张纯色占位图当成真封面存下来（360×540 的正经 JPEG，
    /// 尺寸合格、只有一种颜色），于是卡片永远是黑的，重装都不换。
    /// 这里一次性把本地这种空图清掉，让它们重新走一遍补图（现在会落到抓帧）。
    func purgeBlanksIfNeeded() {
        let key = "nv.cover.blank.purge"
        let stamp = 1
        guard UserDefaults.standard.integer(forKey: key) < stamp else { return }
        UserDefaults.standard.set(stamp, forKey: key)

        let d = dir
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            guard let files = try? fm.contentsOfDirectory(at: d, includingPropertiesForKeys: nil) else { return }
            for f in files where f.pathExtension.lowercased() == "jpg" {
                autoreleasepool {
                    guard let img = UIImage(contentsOfFile: f.path) else { return }
                    if CoverNet.isBlank(img) {
                        try? fm.removeItem(at: f)
                    }
                }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                // 记录里指向已删文件的那些，一并清掉，这些片才会重新排队
                let alive = Set(self.hits.values.filter {
                    fm.fileExists(atPath: d.appendingPathComponent($0).path)
                })
                let dead = self.hits.filter { !alive.contains($0.value) }
                guard !dead.isEmpty else { return }
                for (k, _) in dead { self.hits.removeValue(forKey: k) }
                self.ready = Set(self.hits.values)
                self.installed = self.ready.count
                self.saveHits()
                self.bumpRev()
            }
        }
    }

    private func saveMiss() { scheduleSave() }

    /// 一张图被好几部**不同**的片共用 —— 全部删掉，让它们重新走一遍。
    ///
    /// 升级后跑一次就够（stamp 记在 UserDefaults 里）。
    /// 用户截图上的实例：DrDaddyPOV / ElegantAngel / MomDrips 三部不同的片，
    /// 卡片上是同一帧画面。这些图是旧版本装进来的，那时候没有判重，
    /// 光改 save() 拦不住**已经在库里**的错图 —— 这一趟就是清库存。
    ///
    /// 为什么「全删」而不是「留第一张」：同一张图能落到三部不同片上，
    /// 说明它本来就对不上其中任何一部（站上按片名模糊配对那一路的产物），
    /// 留哪张都是错。全删之后它们去截自己的画面，那才是不会错的。
    func purgeDuplicatesIfNeeded() {
        let k = "nv.cover.dup.purge"
        let stamp = 1
        guard UserDefaults.standard.integer(forKey: k) < stamp else { return }
        UserDefaults.standard.set(stamp, forKey: k)

        let d = dir
        let snap = hits
        guard snap.count > 1 else { return }

        DispatchQueue.global(qos: .utility).async {
            // 指纹 → 用到它的那些片
            var byHash: [String: [String]] = [:]
            for (key, name) in snap {
                let u = d.appendingPathComponent(name)
                autoreleasepool {
                    guard let img = UIImage(contentsOfFile: u.path),
                          let h = CoverDupGuard.dHash(img) else { return }
                    byHash[h, default: []].append(key)
                    // 顺手登记：老图之前没记过「主」，不补的话以后照样能再装一遍
                    _ = CoverDupGuard.claim(hash: h, owner: key)
                }
            }

            var dead: [String: String] = [:]   // key -> 文件名
            var badCount = 0
            for (h, keys) in byHash where keys.count > 1 {
                CoverDupGuard.markBad(hash: h, reason: "\(keys.count) 部片共用同一张")
                badCount += 1
                for key in keys {
                    if let n = snap[key] { dead[key] = n }
                }
            }

            guard !dead.isEmpty else { return }
            let fm = FileManager.default
            for (_, name) in dead {
                try? fm.removeItem(at: d.appendingPathComponent(name))
            }

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                for (key, _) in dead {
                    self.hits.removeValue(forKey: key)
                    self.soft.removeValue(forKey: key)
                }
                self.ready = Set(self.hits.values)
                self.installed = self.ready.count
                self.saveHits()
                self.bumpRev()
                // 这批片子摘掉封面之后要重新排队（截帧那条兜底会接住）
                self.lastFail = "清掉 \(dead.count) 张错图（\(badCount) 组重复）"
            }
        }
    }

    /// 运行期撞车：同一张图已经判给别的片时，把**先拿到它的那部片**手里那张也摘掉。
    ///
    /// 只拉黑不清理不行。用户截图那种「三张卡一模一样」，第一部片先存下这张图、
    /// 记在它名下；后两部被拦下来重新找。可第一部那张错图一直躺在库里，
    /// 库里就永远留着至少一张对不上的图。这一趟把它也摘掉，三部一起去重找。
    func dropEvicted() {
        let keys = CoverDupGuard.takeEvicted()
        guard !keys.isEmpty else { return }
        let d = dir
        var removed = 0
        for key in keys {
            if let name = hits[key] {
                try? FileManager.default.removeItem(at: d.appendingPathComponent(name))
                hits.removeValue(forKey: key)
                ready.remove(name)
                removed += 1
            }
            soft.removeValue(forKey: key)
            // 摘掉之后要让它马上能重排队，别再等那半小时的冷却
            miss.removeValue(forKey: key)
        }
        guard removed > 0 else { return }
        installed = ready.count
        saveHits()
        saveMiss()
        bumpRev()
        lastFail = "摘掉 \(removed) 张重复封面，重新找"
    }


    /// 而列表里每张卡片每次重绘都会问一次「这条的封面在哪」——
    /// 一千多张卡滚起来就是每帧上万次正则，iPad 上直接卡成幻灯片。
    /// 同一部的解析结果只算一次。
    private static let keyCache: NSCache<NSString, NSString> = {
        let c = NSCache<NSString, NSString>()
        c.countLimit = 12000
        return c
    }()

    /// 有番号按番号记（同一部不同来源共用一张图），没番号按标题记。
    /// 先看文件名里带分隔符的那个 —— 转存名常带 `hhd800.com@` 水印，
    /// 光按「字母+数字」切会把水印当番号，一库片全串成同一张图。
    static func key(code: String, title: String) -> String {
        let ck = (code + "\u{1}" + title) as NSString
        if let hit = keyCache.object(forKey: ck) { return hit as String }
        let v = computeKey(code: code, title: title)
        keyCache.setObject(v as NSString, forKey: ck)
        return v
    }

    // MARK: - 同一部片的判定键（列表去重用）

    /// 一千多条每次筛选都要问一遍，所以跟封面那把一样带缓存
    private static let identCache: NSCache<NSString, NSString> = {
        let c = NSCache<NSString, NSString>()
        c.countLimit = 12000
        return c
    }()

    /// 同一部片不管从哪个源进来（站上、115 库、javdb、missav），这个键都一样。
    /// 认得出番号的按番号走；认不出的才退回片名，而且片名这一路故意收得很紧——
    /// 太短的（国产那种「国产精品」）宁可不去重，也不能把两部不同的片并成一部。
    /// 返回空串 = 认不出，这条不参与去重。
    static func identityKey(code: String, title: String) -> String {
        let ck = (code + "\u{1}" + title) as NSString
        if let hit = identCache.object(forKey: ck) { return hit as String }
        let v = computeIdentity(code: code, title: title)
        identCache.setObject(v as NSString, forKey: ck)
        return v
    }

    // MARK: - 片名相似（同一部片在 115 里换了 pickcode，站上那份才有官方海报）

    private static let titleJunk: Set<String> = [
        "mp4", "mkv", "avi", "wmv", "mov", "m4v", "wrb", "nfo", "torrent", "torr",
        "sample", "1080p", "2160p", "720p", "480p", "4k", "uhd", "fhd", "hdr",
        "x264", "x265", "hevc", "h264", "aac", "web", "webdl", "dl", "uncensored",
        "leak", "www", "com", "la", "98t", "hhd800", "489155", "scene", "clip"
    ]

    /// 片名 → 词表（小写、只留字母数字、去掉格式/组名这类垃圾词）
    static func titleTokens(_ s: String) -> [String] {
        let mapped = s.lowercased().map { ch -> Character in
            (ch.isASCII && (ch.isLetter || ch.isNumber)) ? ch : " "
        }
        var out: [String] = []
        for w in String(mapped).split(separator: " ") {
            let t = String(w)
            // 纯数字留着：「Scene 1 / Scene 4」「Part 1 / Part 2」就是靠这个分开的
            if t.count < 2, !t.allSatisfy({ $0.isNumber }) { continue }
            if titleJunk.contains(t) { continue }
            out.append(t)
        }
        return out
    }

    /// 片商名，只用来分桶，不参与「是不是同一部片」的判断
    private static let brandTokens: Set<String> = [
        "milfy", "vixen", "vixenplus", "blacked", "blackedraw", "deeper", "tushy",
        "tushyraw", "wifey", "slayed", "julesjordan", "realitykings", "brazzers",
        "naughtyamerica", "mofos"
    ]

    /// 分桶用的键：跳过片商名和日期数字，取最先出现的两个人名/实词。
    /// 「blacked 26 10 05 jessi rae …」和「Blacked · 2026.10.05 · Jessi Rae …」落到同一个桶。
    static func posterBucket(_ tokens: [String]) -> String {
        var keep: [String] = []
        for t in tokens where !t.allSatisfy({ $0.isNumber }) {
            if brandTokens.contains(t) { continue }
            keep.append(t)
            if keep.count == 2 { break }
        }
        return keep.joined(separator: " ")
    }

    /// 词集合重合度，1 = 完全一样
    static func titleSimilarity(_ a: [String], _ b: [String]) -> Double {
        let sa = Set(a), sb = Set(b)
        guard !sa.isEmpty, !sb.isEmpty else { return 0 }
        let inter = Double(sa.intersection(sb).count)
        return inter / Double(sa.union(sb).count)
    }

    private static func computeIdentity(code: String, title: String) -> String {
        if let strict = CoverNet.strictCode(title) { return "c:" + strict }
        let norm = CoverNet.normalizeCode(code)
        if !norm.isEmpty, !CoverNet.isJunkCode(norm) { return "c:" + norm }
        var t = trimJunkTail(CoverNet.searchQuery(title)).lowercased()
        t = t.filter { $0.isLetter || $0.isNumber }
        guard t.count >= 6 else { return "" }
        return "t:" + String(t.prefix(60))
    }

    /// 片名末尾常挂着文件格式 / 打包标记（nfo、torrent、sample、mp4、wrb…）。
    /// 同一部片带上这些尾巴就成了两把不同的 key，于是两张卡、一张有图一张黑——
    /// 截图里那一对「GaggedFapping 26 04 26 Melissa Stratton」正是这么来的。
    private static let junkTail: Set<String> = [
        "nfo", "torrent", "torr", "sample", "jpg", "jpeg", "png", "webp",
        "mp4", "mkv", "avi", "wmv", "mov", "m4v", "wrb", "scene", "uncensored"
    ]

    private static func trimJunkTail(_ s: String) -> String {
        var parts = s.split(separator: " ").map(String.init)
        while let last = parts.last, isJunkToken(last) { parts.removeLast() }
        return parts.joined(separator: " ")
    }

    /// 「MP4-WRB」这种被兜底删掉连字符后粘成一坨的尾巴：把它拆成已知垃圾片段，
    /// 剥空了就算尾巴，剥完还剩字才当正常片名。
    private static func isJunkToken(_ s: String) -> Bool {
        var rest = s.lowercased()
        guard !rest.isEmpty else { return true }
        guard junkTail.contains(rest) == false else { return true }
        for w in junkTail.sorted(by: { $0.count > $1.count }) {
            while rest.contains(w) { rest = rest.replacingOccurrences(of: w, with: "") }
        }
        return rest.isEmpty
    }

    private static func computeKey(code: String, title: String) -> String {
        if let strict = CoverNet.strictCode(title) { return "c:" + strict }
        let norm = CoverNet.normalizeCode(code)
        if !norm.isEmpty, !CoverNet.isJunkCode(norm) { return "c:" + norm }
        var t = trimJunkTail(CoverNet.searchQuery(title)).lowercased()
        t = t.filter { $0.isLetter || $0.isNumber || $0 == " " }
        while t.contains("  ") { t = t.replacingOccurrences(of: "  ", with: " ") }
        t = t.trimmingCharacters(in: .whitespaces)
        guard t.count >= 3 else { return "" }
        // 没有番号的那批（欧美大厂、国产）站上已经换成官方海报了，
        // 加个盐让 key 变一次，手机上那批旧抽帧图才会被换掉；
        // 有番号的（c: 开头）不受影响，不用重下。
        return "t:" + String(t.prefix(60)) + euSalt
    }
}

// MARK: - 抓取、下载、落地（跟界面状态无关，单独一层）

private enum CoverNet {

    static let ua =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36"

    /// 官方 package 大图（800×538 / 2184×1468）里，**右半**才是封面正面（147:200）。
    /// 日本区卡片框就是照这个比例摆的，所以取图这一层先把正面裁出来，
    /// 存下来的直接是竖版大图 —— 卡片以后不用再裁，也不会「只露一半」。
    /// 本来就是竖图的（少数厂给竖版）原样返回 nil，交给调用方按竖图处理。
    static func portraitFace(_ img: UIImage) -> UIImage? {
        guard let cg = img.cgImage else { return nil }
        let w = cg.width, h = cg.height
        guard w > h else { return nil }
        let panel = Int((Double(h) * (147.0 / 200.0)).rounded())
        guard panel > 40, panel <= w,
              let cut = cg.cropping(to: CGRect(x: w - panel, y: 0, width: panel, height: h))
        else { return nil }
        // 卡宽最多三百多点，@2x 六百多；给到 800 宽就够，再大只是白占内存。
        if panel > 800 {
            let tw = 800
            let th = max(1, Int((Double(h) * Double(tw) / Double(panel)).rounded()))
            if let ctx = CGContext(data: nil, width: tw, height: th,
                                   bitsPerComponent: 8, bytesPerRow: 0,
                                   space: CGColorSpaceCreateDeviceRGB(),
                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                ctx.interpolationQuality = .high
                ctx.draw(cut, in: CGRect(x: 0, y: 0, width: tw, height: th))
                if let scaled = ctx.makeImage() { return UIImage(cgImage: scaled) }
            }
        }
        return UIImage(cgImage: cut)
    }

    // MARK: - 官方大图的熔断

    /// 片商官网 / DMM 在国内不是每条线路都通。一条一超时的话，
    /// 一千多部排下来就是几小时的空白，还会把自家站那批（本来就有图）堵在后面。
    /// 所以：连着 8 次没拿到就当这一轮不通，安静 10 分钟再试。
    /// 阈值不能太低——「这个番号 DMM 没有」和「线路不通」回的都是空，
    /// 卡在 3 次的话，几部冷门片就能把整批打回站上的缩略图。
    private static let vendorLock = NSLock()
    private static var vendorFailStreak = 0
    private static var vendorBlockUntil: Double = 0

    static func vendorAllowed() -> Bool {
        vendorLock.lock()
        defer { vendorLock.unlock() }
        return Date().timeIntervalSince1970 >= vendorBlockUntil
    }

    static func vendorOK() {
        vendorLock.lock()
        vendorFailStreak = 0
        vendorBlockUntil = 0
        vendorLock.unlock()
    }

    static func vendorFailed() {
        vendorLock.lock()
        vendorFailStreak += 1
        if vendorFailStreak >= 8 {
            // 10 分钟：够一次网络抽风过去，也不至于把这一批永远钉在旧图上
            vendorBlockUntil = Date().timeIntervalSince1970 + 10 * 60
            vendorFailStreak = 0
        }
        vendorLock.unlock()
    }

    static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 30
        cfg.httpAdditionalHeaders = ["Accept-Language": "en-US,en;q=0.9,ja;q=0.8"]
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        // 只留本地模式下这条会话也要断干净（ephemeral 不吃全局注册表）
        LocalOnlyGate.install(into: cfg)
        return URLSession(configuration: cfg)
    }()

    /// 找到 → 下载 → 缩放 → 存成本地 jpg。
    /// 返回 (文件名, 来自哪一级)；第二个值也当失败原因用，界面直接照抄。
    static func install(key: String, code: String, title: String,
                        sites: [String], dir: URL?, codeSites: [String] = [],
                        pickcode: String = "", vendorFirst: Bool = false,
                        aspect: CGFloat = 2.0 / 3.0) async -> (String?, String) {
        guard let dir else { return (nil, "存储目录不可用") }

        // 第 0 优先（只有日本带番号的条目走这条）：片商官网 / DMM 的大图。
        // 自家站那批是 360×540 的缩略图，大屏上看着就是糊；二手站转的还带着水印。
        // 官网大图起步 800 宽，裁成 2:3 之后同一屏摆着才齐。
        // 熔断由 CoverNet.vendorAllowed() 管：连不上就这一轮不再试，
        // 别让一千多部每部都白等一次超时（那会把整个补图队列堵死）。
        if vendorFirst, CoverNet.vendorAllowed() {
            var got: String? = nil
            var wide = false
            if let remote = await resolve(code: code, title: title),
               let url = URL(string: remote),
               let data = await download(url), let img = UIImage(data: data) {
                let bigEnough = img.size.width >= 480 && img.size.height >= 270 && !isBlank(img)
                // 官方图有两种规格：
                // · 横版拼图（800×538 / 2184×1468）—— 左半封底、右半才是封面正面
                // · 竖版正面（有些厂给的就是竖的）
                // 日本区卡片框是 147:200 的竖框，所以两种都**统一成竖版**再存：
                // 横图裁右半，竖图直接用。存的是「大图」，卡片铺满不糊、也不裁。
                let landscape = img.size.width > img.size.height * 1.15
                if bigEnough, landscape, aspect < 1.1, CoverStore.looksLikeJacketPair(img) {
                    if let face = CoverNet.portraitFace(img),
                       let name = save(face, key: key, dir: dir, keepOriginal: true, aspect: aspect) {
                        got = name
                    }
                } else if bigEnough, img.size.width >= 600 {
                    if let name = save(img, key: key, dir: dir, keepOriginal: true, aspect: aspect) {
                        got = name
                    }
                } else if bigEnough {
                    wide = img.size.width > img.size.height * 1.15 && img.size.width >= 700
                    if let name = save(img, key: key, dir: dir, keepOriginal: wide, aspect: aspect) {
                        got = name
                    }
                }
            }
            if let name = got {
                CoverNet.vendorOK()
                // 存的是竖版（已经裁好正面）：把「横版官图」这个标记撤掉，
                // 卡片就不会再拿这张竖图去裁一次右半。
                if wide {
                    CoverStore.shared.markVendorWide(key)
                } else {
                    CoverStore.shared.markVendorPortrait(key)
                }
                return (name, "官网")
            }
            CoverNet.vendorFailed()
        }

        // 第一优先：自家站上预先备好的官方封面。国内直连，没有墙也没有人机校验。
        // 以前这里有一条「连着问空一批就安静六小时」的保险，本意是别在空库上白跑；
        // 结果是站上明明有图，客户端也可能正处在静音期里，一张都不问，直接满屏占位。
        // 现在图上齐了，这条保险撤掉：每次该问就问。
        // 两路一起试：按 pickcode 的（115 库那批）、按番号铺好的（带番号就能取）。
        do {
            for raw in sites + codeSites {
                guard let url = URL(string: raw) else { continue }
                guard let data = await download(url), let img = UIImage(data: data) else { continue }
                // 站上给的图尺寸不一：自家那几个目录是 360×540 的竖图，
                // 磁力站搬来的剧照是 16:9 的横图、边长可能只有 300 出头。别再用 300×300 卡死它们。
                guard img.size.width >= 240, img.size.height >= 140 else { continue }
                // 站上给缺封面的片发的是整张纯色的占位图（实测 360×540、1.4KB、只有一种颜色），
                // 尺寸合格、也是正经 JPEG，卡片上就是一块黑。这种必须当"没有"。
                guard !isBlank(img) else { continue }
                // 日本那几格（vendorFirst）站上给的是「封面+封底」横版拼图。
                // 以前这里直接交给 poster() 按 2:3 居中裁 —— 横图中间那一条，
                // 一张一屏看着就是「歪的 / 只剩半张」。先把右半正面裁出来再存。
                // 拼图必须裁右半，否则卡片上就是「封底+封面」整张糊在一块。
                // 但只在竖框（日本区 147:200）裁：欧美横框拿到拼图时裁了反而错。
                if aspect < 1.1, CoverStore.looksLikeJacketPair(img),
                   let face = portraitFace(img) {
                    if let name = save(face, key: key, dir: dir, keepOriginal: true, aspect: aspect) {
                        return (name, "站点·正面")
                    }
                }
                if let name = save(img, key: key, dir: dir, aspect: aspect) {
                    return (name, "站点")
                }
            }
        }

        // 第二优先：公开站现抓（fourhoi / DMM / missav / javtiful）
        // vendorFirst 的那批在第 0 步已经问过一次，这里不再重复（一次 resolve 好几个请求，
        // 重复问等于把队列时间翻倍）
        if !vendorFirst,
           let remote = await resolve(code: code, title: title),
           let url = URL(string: remote),
           let data = await download(url), let img = UIImage(data: data),
           img.size.width >= 300, img.size.height >= 300, !isBlank(img),
           let name = save(img, key: key, dir: dir, aspect: aspect) {
            return (name, "公开站")
        }

        // 最后才画品牌占位卡（只对 115 库自己的条目）。
        //
        // 这里以前排在上面「公开站现抓」之前 —— 只要这条有 pickcode，就先画一张占位卡
        // 存进 hits 收工，公开站那一步永远轮不到。于是带番号的条目（国产区那一大批
        // 中文名、115 库里没写封面的）全被占位卡顶住，一张真图都不会去取。
        // 现在顺序掰正：自家站 → 公开站 → 实在没有才画卡。
        //
        // 这一档以前是「拿登录态调播放接口、从视频里抓一帧」（一次开 App 最多 90 次）。
        // 两个问题：一是不停地碰用户的 115 账号，二是抓出来的帧又糊、比例又乱，
        // 跟官方海报混在一屏里就是参差不齐的根源。现在整条砍掉：
        // 不碰 115、不解码，画一张同风格的卡（片商 + 片名 + 日期），整齐也能认出是哪部片。
        // 一步顺序之差，整格卡就能全是黑的：站上、公开站都没有这部的时候，
        // 以前这里直接画一张占位卡（黑底 + 一行字）收工 —— 可「这条视频自己的画面」
        // 早就截好躺在本地了，却没人在这条路上看一眼。用户截图里那一整格
        // 「黑底糊白字、几张还共用一张图」，根子就在这一步的顺序。
        if !pickcode.isEmpty, let frame = CloudFrameCover.existing(pickcode),
           let img = UIImage(contentsOfFile: frame.path),
           let name = save(img, key: key, dir: dir, aspect: aspect, allowDup: true) {
            return (name, "115画面")
        }

        if !pickcode.isEmpty {
            let img = CoverPlaceholder.card(title: title)
            // 占位卡是程序画的，不同片的占位卡长得几乎一样（黑底 + 一行字），
            // 要是走判重，第二部片就会被判成「这张归别人了」直接不存 ——
            // 结果就是用户看到的那种「只剩一块黑、连字都没了」。这条必须放过。
            if let name = save(img, key: key, dir: dir, aspect: aspect, allowDup: true) {
                // 占位卡只是「先顶一下」，别让它成为终点：立刻把这条排进截帧队列，
                // 截到自己的画面下一轮刷新就换上来。
                await CloudFrameQueue.shared.request(pickcode)
                return (name, "占位卡")
            }
        }
        return (nil, sites.isEmpty && codeSites.isEmpty ? "公开站没找到这部" : "站上和公开站都没有")
    }

    /// 整张一个颜色的图（纯黑占位块、纯白块）＝ 没有封面。
    /// 缩到 16×16 看亮度跨度，最简单也最够用。
    static func isBlank(_ img: UIImage) -> Bool {
        guard let cg = img.cgImage else { return true }
        var buf = [UInt8](repeating: 0, count: 16 * 16 * 4)
        buf.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress,
                                      width: 16, height: 16,
                                      bitsPerComponent: 8, bytesPerRow: 64,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return }
            ctx.interpolationQuality = .low
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 16, height: 16))
        }
        var lo = 255
        var hi = 0
        var sum = 0
        var bright = 0
        var total = 0
        for i in stride(from: 0, to: buf.count, by: 4) {
            let l = (Int(buf[i]) * 3 + Int(buf[i + 1]) * 6 + Int(buf[i + 2])) / 10
            lo = min(lo, l)
            hi = max(hi, l)
            sum += l
            if l > 90 { bright += 1 }
            total += 1
        }
        // 整张一个颜色：纯黑块 / 纯白块 → 就是没有封面
        if hi - lo < 12 { return true }
        // 黑底压一行小字的占位图（有的站缺图时发的就是这种，卡片上就是一块黑）：
        // 整张暗得几乎没有高光。真海报再暗也有脸/字/边框的亮部。
        let mean = total > 0 ? sum / total : 0
        let brightRatio = total > 0 ? Double(bright) / Double(total) : 0
        if mean < 34, brightRatio < 0.035 { return true }
        // 大片白底 + 一行黑字：片商官网那种「图还没印出来」的占位图
        // （DMM 的 now_printing.jpg：白底、黑字、灰框，720×980、二十来 KB）。
        // 它是张正经 JPEG、尺寸也够，只是根本不是封面 —— 4.355 起当「没有」处理，
        // 否则一片白板会长期占住那一格，看着就像加载失败。
        if mean > 218, brightRatio > 0.80 { return true }
        return false
    }

    /// 缩放 + 落盘：先裁成卡片那副 2:3，横图不再被硬塞成一条
    /// 用户**自己指定**的那一张（详情页「换封面」）。
    /// 这条故意跳过判重：他要哪张就是哪张，错了也是他挑的。
    static func saveAsCover(_ img: UIImage, key: String, dir: URL?) -> String? {
        guard let dir else { return nil }
        return save(img, key: key, dir: dir, allowDup: true)
    }

    /// - Parameter keepOriginal: 官网那张（FANZA / DMM 800×538）**原样保存**：
    ///   不裁 2:3、不缩成 600。用户要的是「封面和官网一致，规格也一致」——
    ///   以前所有图都过 `poster()` 裁成 2:3，官网横图左右各砍一截，
    ///   卡片上看到的和官网上的根本不是同一张构图。这一档只给官网原图走。
    /// - Parameter aspect: 卡片框的宽高比。入库就按它做好，卡片那头 1:1 贴合。
    static func save(_ img: UIImage, key: String, dir: URL, keepOriginal: Bool = false,
                     aspect: CGFloat = 2.0 / 3.0, allowDup: Bool = false) -> String? {
        // 判重要用**下载回来的原图**算指纹，不能等裁完再算：
        // 同一张源图在日本区被裁成 147:200、在欧美区裁成 1256:704，
        // 裁完再算就变成两张不同的图，判不出「这是同一张」——正是要拦的那种。
        var claimed: String? = nil
        if !allowDup, let h = CoverDupGuard.dHash(img) {
            switch CoverDupGuard.claim(hash: h, owner: key) {
            case .otherOwner:
                // 这张已经归别的片了（或者被判过不可信）。宁可不存，交给下一路来源。
                return nil
            case .fresh, .sameOwner:
                claimed = h
            }
        }

        // 480 → 600：iPad 上卡片能到 330pt，@2x 就是 660px，480 宽看着是糊的。
        // 2:3 存成 600×900，一张约 90KB，一千多部也就百来兆，值。
        // 官网原图给到 800 宽（官网本来就 800，等于不缩），jpeg 质量也高一点。
        var base = img
        if keepOriginal {
            // 原图档也要对一下框的比例：本来就接近（≤8%）的原样留，细节最全；
            // 差得远的（比如日本区拿到一张竖版官图、框却是 147:200）还是得按框做，
            // 不然「官网原图进了框照样歪」。
            let r = img.size.width / max(img.size.height, 1)
            if abs(r - aspect) / aspect > 0.08 { base = poster(img, target: aspect) }
        } else {
            base = poster(img, target: aspect)
        }
        let resized = keepOriginal ? shrink(base, maxWidth: 800)
                                   : shrink(base, maxWidth: 600)
        guard let jpeg = resized.jpegData(compressionQuality: keepOriginal ? 0.92 : 0.8) else { return nil }
        let name = fileName(for: key)
        let dest = dir.appendingPathComponent(name)
        do {
            try jpeg.write(to: dest, options: .atomic)
            // 同一部片换了新图：撤掉它名下旧图的占位，免得旧图一直挡着别的片。
            if let h = claimed { CoverDupGuard.releaseOthers(owner: key, keep: h) }
            return name
        } catch {
            if let h = claimed { CoverDupGuard.release(hash: h, owner: key) }
            return nil
        }
    }

    static func fileName(for key: String) -> String {
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return String(hex.prefix(32)) + ".jpg"
    }

    /// 把图裁/铺成「卡片框的那个比例」。
    ///
    /// - Parameter target: 目标宽高比。以前这里写死 2:3，可卡片框并不都是 2:3：
    ///   欧美区按官网横图 1256×704（1.784）、日本三区按 FANPA 正面 147:200（0.735）。
    ///   存的是 2:3、框是 1.784，竖图塞进横框只有两条路——`.fill` 砍掉上下大半（歪）、
    ///   `.fit` 缩成中间一小块（大小不一）。这就是用户看到的那两条。
    ///   现在入库就按「这条片会显示在哪个区的框」处理，卡片那头永远是 1:1 贴合。
    ///
    /// 不管差多少，一律**居中裁满**：宁可裁掉边上一点，也不能留模糊边。
    ///
    /// 以前这里分两档：差 ≤12% 居中裁，差得多就「同图模糊铺底 + 原图整张居中」。
    /// 那条路本意是"别裁掉画面"，实际出来的是一整屏大小参差的卡：
    /// 站上那批日本片封面是 360×197 / 360×254 的小横图，进 147:200 的竖框，
    /// 中间一条真图 + 上下两大块糊边，跟旁边整张铺满的卡摆一起，
    /// 一眼就是"大小不一样、还有的显示得不对"。整张铺满不裁不留边才是要的效果，
    /// 这条铺底路彻底删掉。
    static func poster(_ img: UIImage, target: CGFloat = 2.0 / 3.0) -> UIImage {
        let w = img.size.width, h = img.size.height
        guard w > 0, h > 0, target > 0 else { return img }
        let ratio = w / h

        var box = CGRect(origin: .zero, size: img.size)
        if ratio > target {
            let nw = (h * target).rounded()
            box = CGRect(x: ((w - nw) / 2).rounded(), y: 0, width: nw, height: h)
        } else if ratio < target {
            let nh = (w / target).rounded()
            box = CGRect(x: 0, y: ((h - nh) * 0.28).rounded(), width: w, height: nh)
        }
        guard let cg = img.cgImage?.cropping(to: CGRect(x: box.origin.x * img.scale,
                                                       y: box.origin.y * img.scale,
                                                       width: box.width * img.scale,
                                                       height: box.height * img.scale))
        else { return img }
        return UIImage(cgImage: cg, scale: img.scale, orientation: img.imageOrientation)
    }

    /// 横图当竖版卡片的底：同图按 2:3 裁着铺满 → 高斯模糊。
    /// 以前这块是纯黑，卡片上一眼就是「一条横图嵌在黑框里」；
    /// 换成糊过的同一张图之后，整块还是这张片的气味，跟竖版海报摆一排也不跳。
    private static let blurContext = CIContext(options: nil)

    static func blurredBackground(_ img: UIImage, size: CGSize) -> UIImage? {
        let w = img.size.width, h = img.size.height
        guard w > 0, h > 0, size.width > 0, size.height > 0 else { return nil }
        let scale = max(size.width / w, size.height / h)
        let drawSize = CGSize(width: w * scale, height: h * scale)
        let fmt = UIGraphicsImageRendererFormat.default()
        fmt.scale = 1
        fmt.opaque = true
        let filled = UIGraphicsImageRenderer(size: size, format: fmt).image { _ in
            img.draw(in: CGRect(x: (size.width - drawSize.width) / 2,
                                y: (size.height - drawSize.height) / 2,
                                width: drawSize.width, height: drawSize.height))
        }
        guard let ci = CIImage(image: filled) else { return filled }
        let sigma = max(8, min(size.width, size.height) / 16)
        let blurred = ci.clampedToExtent().applyingGaussianBlur(sigma: sigma)
        guard let out = blurContext.createCGImage(blurred, from: ci.extent) else { return filled }
        return UIImage(cgImage: out, scale: 1, orientation: .up)
    }

    /// 太大了占地方：横版 800 宽缩到 560，卡片上看着一样清楚，体积少一半多
    static func shrink(_ img: UIImage, maxWidth: CGFloat) -> UIImage {
        guard img.size.width > maxWidth, img.size.width > 0, img.size.height > 0 else { return img }
        let scale = maxWidth / img.size.width
        let size = CGSize(width: maxWidth, height: (img.size.height * scale).rounded())
        let fmt = UIGraphicsImageRendererFormat.default()
        fmt.scale = 1
        fmt.opaque = true
        return UIGraphicsImageRenderer(size: size, format: fmt).image { _ in
            img.draw(in: CGRect(origin: .zero, size: size))
        }
    }

    /// 一条条试下来，第一个能用的就是它。全部失败返回 nil。
    static func resolve(code: String, title: String) async -> String? {
        // 欧美大厂没有番号，DMM / fourhoi 那套对它们完全无效。
        // 直接去片商官网的搜索页，拿官方竖版海报（mainPortrait，640×724）。
        if let v = vendorQuery(title), let s = await vendorCover(v) { return s }

        let codes = codeCandidates(code: code, title: title)

        // 官方海报第一优先：DMM 的 package 大图（实测 800×538，无水印、比站上 360 宽的缩略图清楚一截）
        for c in codes {
            for u in dmmURLs(c) {
                if await usable(u, referer: nil) { return u.absoluteString }
            }
        }
        // 再退 fourhoi（免账号站的官方原图；带 Referer 反而被挡，别加）
        for c in codes {
            for u in fourhoiURLs(c) {
                if await usable(u, referer: nil) { return u.absoluteString }
            }
        }
        // 片源页 / 免账号站的搜索结果（只认对得上这一部的）
        for c in codes {
            if let s = await missavCover(c) { return s }
            if let s = await javtifulCover(query: c) { return s }
        }

        // 没番号的（国产、欧美大厂那批）：不再拿标题去公开站泛搜。
        // 那条路基本就是把搜索页的第一张图抓回来，几十部片顶着同一张脸；
        // 有官网的上面 vendorQuery 那一步已经试过了，剩下的宁可空着显示
        // 「暂无封面」，也不拿一张不相干的图糊上去。
        return nil
    }

    /// 可能的番号：文件名里带连字符的那个最可靠（转存名常带 `hhd800.com@` 这类水印，
    /// 光按「字母 + 数字」去切会把水印切成错番号），所以标题里认出来的排前面
    static func codeCandidates(code: String, title: String) -> [String] {
        var out: [String] = []
        if let s = strictCode(title), !s.isEmpty { out.append(s) }
        let n = normalizeCode(code)
        if !n.isEmpty, !isJunkCode(n), !out.contains(n) { out.append(n) }
        return out
    }

    /// 这两条正则以前是每次调用现编一次（try? NSRegularExpression(pattern:)），
    /// 卡片一多等于每帧编几十次，编译本身比匹配还贵。编译一次反复用。
    static let reFC2: NSRegularExpression? =
        try? NSRegularExpression(pattern: "FC2[-_ ]?PPV[-_ ]?(\\d{5,8})", options: [.caseInsensitive])
    static let reCode: NSRegularExpression? =
        try? NSRegularExpression(pattern: "([A-Za-z]{2,5})[-_ ](\\d{2,5})")
    static let reRawDate: NSRegularExpression? =
        try? NSRegularExpression(pattern: "\\b(\\d{2})[ _]+(\\d{2})[ _]+(\\d{2})\\b")

    // MARK: - 欧美大厂：片商官网的官方海报

    /// 片商 → 官网子域
    static let vendorHosts: [String: String] = [
        // Vixen Media Group（官网挂 Cloudflare 人机校验，认得出就试，拦了就冷却）
        "blacked": "blacked", "blackedraw": "blackedraw", "blacked raw": "blackedraw",
        "tushy": "tushy", "tushyraw": "tushyraw", "tushy raw": "tushyraw",
        "deeper": "deeper", "vixen": "vixen", "milfy": "milfy",
        "slayed": "slayed", "nympho": "vixen", "vixenplus": "vixenplus",
        // Aylo / MindGeek 系
        "brazzers": "brazzers", "brazzersexxtra": "brazzersexxtra",
        "realitykings": "realitykings", "mofos": "mofos", "twistys": "twistys",
        "digitalplayground": "digitalplayground", "transangels": "transangels",
        // 独立大厂 / 老牌
        "naughtyamerica": "naughtyamerica", "teamskeet": "teamskeet",
        "bangbros": "bangbros", "julesjordan": "julesjordan", "evilangel": "evilangel",
        "newsensations": "newsensations", "21sextury": "21sextury",
        "legalporno": "legalporno", "private": "private", "dorcelclub": "dorcelclub",
        "wicked": "wicked", "penthouse": "penthouse", "hustler": "hustler",
        "babes": "babes", "nubilefilms": "nubilefilms", "pornpros": "pornpros",
        "fakehub": "fakehub", "czechav": "czechav", "vivid": "vivid",
        "ddfnetwork": "ddfnetwork", "metart": "metart", "sexart": "sexart",
        "xart": "x-art", "amateurallure": "amateurallure", "lesbea": "lesbea",
        "girlsway": "girlsway", "burningangel": "burningangel",
        "elegantangel": "elegantangel", "rickysroom": "rickysroom",
        // 115 里那批小站 / 会员站（有官网页面的）
        "kink": "kink", "adulttime": "adulttime", "bellesa": "bellesa",
        "legendaryx": "legendaryx", "manyvids": "manyvids",
        "jeshbyjesh": "jeshbyjesh", "jbyj": "jeshbyjesh",
        "sweetsinner": "sweetsinner", "familyxxx": "familyxxx",
        "filthymassage": "filthymassage", "deeplush": "deeplush",
        "mypervyfamily": "mypervyfamily", "prettyandraw": "prettyandraw",
    ]

    struct VendorQuery {
        let host: String
        let text: String
        let date: String
    }

    /// 从标题里认出「哪家片商 + 片名 + 发布日期」。两种写法都认：
    ///   `Deeper · 2026.11.12 · Isa Bella Graceful Deportment`
    ///   `blacked 17 02 14 kelsi monroe`
    static func vendorQuery(_ title: String) -> VendorQuery? {
        let parts = title
            .replacingOccurrences(of: "|", with: "·")
            .components(separatedBy: "·")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if parts.count >= 3, let host = vendorHosts[parts[0].lowercased()] {
            let raw = parts[1].replacingOccurrences(of: ".", with: "-")
                .replacingOccurrences(of: "/", with: "-")
            return VendorQuery(host: host,
                               text: parts[2...].joined(separator: " "),
                               date: fixDate(raw))
        }

        var t = title.lowercased()
        for w in ["www.98t.la@", "www", "98t", "la@", "hhd800", "489155"] {
            t = t.replacingOccurrences(of: w, with: " ")
        }
        t = t.replacingOccurrences(of: "@", with: " ").replacingOccurrences(of: "_", with: " ")
        guard let re = reRawDate else { return nil }
        let ns = t as NSString
        guard let m = re.firstMatch(in: t, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges >= 4 else { return nil }

        let head = ns.substring(to: m.range.location).trimmingCharacters(in: .whitespaces)
        var vendor = ""
        for k in vendorHosts.keys.sorted(by: { $0.count > $1.count }) where head.hasPrefix(k) {
            vendor = k
            break
        }
        guard let host = vendorHosts[vendor] else { return nil }

        let yy = Int(ns.substring(with: m.range(at: 1))) ?? 0
        let year = yy < 70 ? 2000 + yy : 1900 + yy
        let mm = Int(ns.substring(with: m.range(at: 2))) ?? 0
        let dd = Int(ns.substring(with: m.range(at: 3))) ?? 0
        guard mm >= 1, mm <= 12, dd >= 1, dd <= 31 else { return nil }
        let date = String(format: "%04d-%02d-%02d", year, mm, dd)

        var text = ns.substring(from: m.range.location + m.range.length)
            .trimmingCharacters(in: .whitespaces)
        for junk in ["-sample", "sample", "1080p", "2160p", "4k", "mp4"] {
            text = text.replacingOccurrences(of: junk, with: " ")
        }
        text = text.trimmingCharacters(in: .whitespaces)
        guard text.count >= 3 else { return nil }
        return VendorQuery(host: host, text: text, date: date)
    }

    static func fixDate(_ raw: String) -> String {
        let bits = raw.components(separatedBy: "-")
        guard bits.count >= 3,
              let y = Int(bits[0]), let m = Int(bits[1]), let d = Int(String(bits[2].prefix(2)))
        else { return "" }
        return String(format: "%04d-%02d-%02d", y, m, d)
    }

    /// 搜片商官网 → 从页面数据里挑出「就是这一部」的那条 → 拿它的竖版海报。
    /// 这几家挂着人机校验，纯请求大多会拿到一个空壳页。同一个站被挡两次以后
    /// 就不再白试了，省下的时间让后面几级先用上。
    static func vendorCover(_ q: VendorQuery) async -> String? {
        let blockKey = "nv.vendor.block." + q.host
        if UserDefaults.standard.bool(forKey: blockKey) { return nil }

        let text = q.text.trimmingCharacters(in: .whitespaces)
        guard text.count >= 3,
              let enc = text.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
              let url = URL(string: "https://www.\(q.host).com/search?q=\(enc)") else { return nil }
        guard let html = await page(url, referer: nil, maxBytes: 1_400_000) else {
            let n = UserDefaults.standard.integer(forKey: blockKey + ".n") + 1
            UserDefaults.standard.set(n, forKey: blockKey + ".n")
            if n >= 2 { UserDefaults.standard.set(true, forKey: blockKey) }
            return nil
        }

        guard let mark = html.range(of: "id=\"__NEXT_DATA__\"") else { return nil }
        guard let gt = html.range(of: ">", range: mark.upperBound..<html.endIndex) else { return nil }
        guard let end = html.range(of: "</script>", range: gt.upperBound..<html.endIndex) else { return nil }
        var json = String(html[gt.upperBound..<end.lowerBound])
        json = json.replacingOccurrences(of: "&quot;", with: "\"")
        guard let data = json.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let props = root["props"] as? [String: Any],
              let pageProps = props["pageProps"] as? [String: Any],
              let scenes = pageProps["videos"] as? [[String: Any]], !scenes.isEmpty
        else { return nil }

        guard let pick = pickScene(scenes, text: text, date: q.date) else { return nil }
        return posterURL(pick)
    }

    static func wordSet(_ s: String) -> Set<String> {
        let ok = Set("abcdefghijklmnopqrstuvwxyz0123456789")
        let cleaned = String(s.lowercased().map { ok.contains($0) ? $0 : " " })
        return Set(cleaned.split(separator: " ").map(String.init))
    }

    static let skipWords: Set<String> = ["and", "with", "the", "feat", "ft", "part", "vs",
                                         "her", "his", "for", "of", "in", "on"]

    static func dayGap(_ a: String, _ b: String) -> Double {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.timeZone = TimeZone(identifier: "UTC")
        guard let da = f.date(from: a), let db = f.date(from: b) else { return 9999 }
        return abs(da.timeIntervalSince(db)) / 86400
    }

    /// 在搜索结果里挑真正这一部。宁可返回 nil，也不能把 A 片的图贴到 B 片上。
    /// 两条路：片名对得上；或者标题里只有女优名，那就靠官网的出演名单 + 发布日期。
    static func pickScene(_ scenes: [[String: Any]], text: String,
                          date: String) -> [String: Any]? {
        let rw = wordSet(text)
        let core = rw.subtracting(skipWords).filter { $0.count >= 3 }
        var best: [String: Any]?
        var bestScore = 0.0

        for v in scenes {
            let title = (v["title"] as? String) ?? ""
            let tw = wordSet(title)
            guard !tw.isEmpty else { continue }
            let vd = String(((v["releaseDate"] as? String) ?? "").prefix(10))
            var score = 0.0

            let r = rw.sorted().joined(separator: " ")
            let t = tw.sorted().joined(separator: " ")
            if !r.isEmpty, !t.isEmpty, r.contains(t) || t.contains(r) {
                score = 1.0
            } else {
                let common = rw.intersection(tw).count
                if common >= 2, Double(common) / Double(tw.count) >= 0.75,
                   Double(common) / Double(max(1, rw.count)) >= 0.5 {
                    score = 0.8
                }
            }

            if score == 0, !core.isEmpty {
                var models: Set<String> = []
                if let ms = v["modelsSlugged"] as? [[String: Any]] {
                    for m in ms { models.formUnion(wordSet((m["name"] as? String) ?? "")) }
                }
                if !models.isEmpty, core.allSatisfy({ models.contains($0) }) {
                    if date.isEmpty || vd.isEmpty {
                        score = 0.6
                    } else {
                        let gap = dayGap(vd, date)
                        score = gap <= 3 ? 0.9 : (gap <= 10 ? 0.7 : 0.3)
                    }
                }
            }

            if score == 0 { continue }
            if !date.isEmpty, !vd.isEmpty, dayGap(vd, date) > 20, score < 0.9 {
                score *= 0.4
            }
            if score > bestScore {
                best = v
                bestScore = score
            }
        }
        return bestScore >= 0.55 ? best : nil
    }

    /// 官方竖版海报。mainPortrait 高清（640×724）最好，实在没有再退回 src。
    static func posterURL(_ v: [String: Any]) -> String? {
        guard let imgs = v["images"] as? [String: Any] else { return nil }
        var fallback = ""
        for key in ["listing", "poster", "detail"] {
            guard let arr = imgs[key] as? [[String: Any]] else { continue }
            for it in arr {
                var cands: [String] = []
                if let hd = it["highdpi"] as? [String: Any] {
                    if let s = hd["double"] as? String { cands.append(s) }
                    if let d = hd["double"] as? [String: Any], let s = d["double"] as? String {
                        cands.append(s)
                    }
                }
                if let s = it["src"] as? String {
                    cands.append(s)
                    // 缩略图换成高清同款
                    for (a, b) in [("_320x362.", "_640x724."), ("_320x360.", "_640x724.")] {
                        if s.contains(a) {
                            cands.append(s.replacingOccurrences(of: a, with: b))
                        }
                    }
                }
                for c in cands where !c.isEmpty {
                    let low = c.lowercased()
                    if low.contains("portrait") || low.contains("poster") { return c }
                    if fallback.isEmpty { fallback = c }
                }
            }
        }
        return fallback.isEmpty ? nil : fallback
    }

    /// 只认带分隔符的番号：SSIS-001 / SSIS_001 / SSIS 001，排掉画质、封装这类字样
    static func strictCode(_ title: String) -> String? {
        var t = title
        for junk in ["hhd800.com@", "489155.com@", "www.98t.la@", "98t.la@", "www."] {
            t = t.replacingOccurrences(of: junk, with: " ", options: .caseInsensitive)
        }

        // FC2 是「FC2-PPV-七位数」这种三段式，单独认，别被下面切坏
        if let re2 = reFC2 {
            let ns2 = t as NSString
            if let m2 = re2.firstMatch(in: t, range: NSRange(location: 0, length: ns2.length)),
               m2.numberOfRanges > 1 {
                return "FC2-PPV-" + ns2.substring(with: m2.range(at: 1))
            }
        }

        guard let re = reCode else { return nil }
        let ns = t as NSString
        let bad: Set<String> = ["HD", "FHD", "UHD", "MP", "MKV", "MP4", "AV", "WEB", "COM",
                                "NET", "CC", "X", "H", "HEVC", "HDR", "TS", "BT", "CD",
                                "PART", "VOL", "EP", "SP", "NO", "P", "K",
                                // 欧美厂牌 + 后面的日期会被误当成番号：
                                // `Vixen · 2026.11.13` 认成 VIXEN-2026，
                                // 那一整年 Vixen 的片就全串成同一张图。
                                "VIXEN", "DEEPER", "TUSHY", "BLACKED", "BLACKEDRAW",
                                "TUSHYRAW", "MILFY", "SLAYED", "NYMPHO", "BRAZZERS",
                                "BRAZZERSEXXTRA", "ONLYFANS", "PENTHOUSE", "BABES",
                                "REALITYKINGS", "ASS", "PARADE", "ASSPARADE", "RAW",
                                "PLUS", "VIDEO", "SCENE", "UPDATE"]
        for m in re.matches(in: t, range: NSRange(location: 0, length: ns.length)) {
            guard m.numberOfRanges >= 3 else { continue }
            let head = ns.substring(with: m.range(at: 1)).uppercased()
            let tail = ns.substring(with: m.range(at: 2))
            if bad.contains(head) { continue }
            // 四位数又是年份的，那是日期不是番号
            if tail.count == 4, let y = Int(tail), y >= 1900, y <= 2100 { continue }
            // 前面紧贴字母数字的不要（比如 1080P 里的 1080）
            let before = m.range.location > 0
                ? ns.substring(with: NSRange(location: m.range.location - 1, length: 1))
                : ""
            if let ch = before.first, ch.isNumber || ch.isLetter { continue }
            return head + "-" + tail
        }
        return nil
    }

    /// 水印、站点名、封装名被误当成番号前缀的，一律不认
    static func isJunkCode(_ code: String) -> Bool {
        let head = code.split(separator: "-").first.map(String.init)?.uppercased() ?? ""
        let junk: Set<String> = ["HHD", "WWW", "COM", "NET", "CN", "LA", "KP", "HD", "FHD",
                                 "UHD", "MP", "MKV", "MP4", "AV", "WEB", "HEVC", "HDR",
                                 "X", "H", "TS", "BT", "CD", "PART", "VOL", "EP", "SP"]
        return junk.contains(head)
    }

    /// 番号归一：SSIS-001 / ssis001 / SSIS_001_4K / SSIS-001-UC 都收成 SSIS-001
    static func normalizeCode(_ raw: String) -> String {
        var s = raw.uppercased()
        s = s.replacingOccurrences(of: "_", with: "-")
        for junk in ["-UNCENSORED", "-LEAK", "-UC", "-4K", "-1080P", "-C"] {
            if s.hasSuffix(junk) { s = String(s.dropLast(junk.count)) }
        }
        var letters = ""
        var digits = ""
        var seenDigit = false
        for ch in s {
            if ch.isLetter {
                if !seenDigit { letters.append(ch) }
            } else if ch.isNumber {
                seenDigit = true
                digits.append(ch)
            }
        }
        guard !letters.isEmpty, !digits.isEmpty, letters.count <= 8, digits.count <= 6 else { return "" }
        return letters + "-" + digits
    }

    static func fourhoiURLs(_ code: String) -> [URL] {
        let dash = code.lowercased()                  // ssis-001
        let plain = dash.replacingOccurrences(of: "-", with: "")
        var out: [URL] = []
        for slug in [dash, plain] {
            if let u = URL(string: "https://fourhoi.com/\(slug)/cover-n.jpg") { out.append(u) }
        }
        return out
    }

    static func dmmURLs(_ code: String) -> [URL] {
        let parts = code.split(separator: "-")
        guard parts.count == 2 else { return [] }
        let head = String(parts[0]).lowercased()
        let tail = String(parts[1])
        var cids: [String] = []
        if tail.count < 5 {
            cids.append(head + String(repeating: "0", count: 5 - tail.count) + tail)
        }
        if tail.count < 3 {
            cids.append(head + String(repeating: "0", count: 3 - tail.count) + tail)
        }
        cids.append(head + tail)
        var out: [URL] = []
        var seen = Set<String>()
        for cid in cids where seen.insert(cid).inserted {
            // ① 官方**原始大图**（2184×1468）。这是唯一够得上「竖版大图」的源：
            //    右半正面裁出来还有 1076×1468，卡片铺满也不糊。
            //    服务器那边已经把这张裁好存成 720×980 的竖版（同一个哈希名），
            //    客户端取到的就是裁好的那张，不用自己再裁一遍。
            if let u = URL(string: "https://awsimgsrc.dmm.co.jp/pics_dig/digital/video/\(cid)/\(cid)pl.jpg") {
                out.append(u)
            }
            // ② 次一档：官方 package 图（800×538）。大图没搬上来时退这条。
            if let u = URL(string: "https://pics.dmm.co.jp/digital/video/\(cid)/\(cid)pl.jpg") {
                out.append(u)
            }
            if let u = URL(string: "https://pics.dmm.co.jp/mono/movie/adult/\(cid)/\(cid)pl.jpg") {
                out.append(u)
            }
            // 最后兜一层小图（147×200），总比一块黑强
            if let u = URL(string: "https://pics.dmm.co.jp/digital/video/\(cid)/\(cid)ps.jpg") {
                out.append(u)
            }
        }
        // 自家镜像排在最前面：pics.dmm.co.jp 在国内基本连不上，
        // 服务器那边已经把 800×538 的官图按番号抓好了，客户端先读自家这台，
        // 镜像里没有这张（新片还没搬过去）再退回官网原址。
        let mirrored = out.compactMap { CoverMirror.mirrorURL(for: $0) }
        return mirrored + out
    }

    /// missav 搜索页：只在页面里找「地址本身带着这个番号」的图。
    /// 不拿 og:image —— 那多半是站点自己的 logo，贴上去比空白还难看。
    static func missavCover(_ code: String) async -> String? {
        let slug = code.lowercased()
        guard slug.range(of: "^[a-z0-9]+(-[a-z0-9]+)*$", options: .regularExpression) != nil else {
            return nil
        }
        let q = code.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? code
        let escaped = NSRegularExpression.escapedPattern(for: slug)
        for host in SiteConfig.values("missav.hosts") {
            guard let u = URL(string: "\(host)/en/search/\(q)") else { continue }
            guard let html = await page(u, referer: nil, maxBytes: 900_000) else { continue }
            if let s = first(html, "(https?://[^\"'\\s]*\(escaped)[^\"'\\s]*?\\.(?:jpg|jpeg|webp))") {
                return s.replacingOccurrences(of: "&amp;", with: "&")
            }
        }
        return nil
    }

    /// javtiful：免账号，搜索页里一条一张卡。
    /// 只认「alt 里写着这一部」的那张，别把推荐位、广告位的图当封面。
    static func javtifulCover(query: String) async -> String? {
        guard let q = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let u = URL(string: SiteConfig.base("javtiful.host") + "/search?q=\(q)") else { return nil }
        guard let html = await page(u, referer: nil, maxBytes: 900_000) else { return nil }

        let pattern = #"data-front-lazy-src="([^"]+)"[^>]*alt="Thumbnail for ([^"]+)""#
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let ns = html as NSString
        let key = query.lowercased()
        for m in re.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            guard m.numberOfRanges >= 3 else { continue }
            let rel = ns.substring(with: m.range(at: 1))
            let alt = ns.substring(with: m.range(at: 2)).lowercased()
            guard alt.contains(key) else { continue }
            if rel.lowercased().hasPrefix("http") { return rel }
            return SiteConfig.base("javtiful.host") + (rel.hasPrefix("/") ? rel : "/" + rel)
        }
        return nil
    }

    /// 标题里能拿去搜的部分：去掉画质、后缀、中字标记、转存水印
    static func searchQuery(_ title: String) -> String {
        var t = title
        for junk in ["[", "]", "（", "）", "(", ")", "【", "】"] {
            t = t.replacingOccurrences(of: junk, with: " ")
        }
        for w in ["4k", "2160p", "1080p", "720p", "fhd", "uhd", "hdr", "x264", "x265",
                  "hevc", "aac", "h264", "中文字幕", "中字", "无码", "破解", "流出",
                  "lada", "ltx", "uncensored", "leak", "mp4", "mkv", "ts", "www",
                  "hhd800.com", "98t.la", "489155.com"] {
            t = t.replacingOccurrences(of: w, with: " ", options: .caseInsensitive)
        }
        t = t.replacingOccurrences(of: "_", with: " ")
                    .replacingOccurrences(of: ".", with: " ")
        while t.contains("  ") { t = t.replacingOccurrences(of: "  ", with: " ") }
        t = t.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.count > 48 { t = String(t.prefix(48)) }
        return t
    }

    /// 只取前 2KB 探一下：是不是真的图片、够不够大。
    /// DMM 那种「番号不存在」是 302 到一张占位小图，长度门槛能直接拦掉。
    static func usable(_ url: URL, referer: String?) async -> Bool {
        var req = URLRequest(url: url)
        req.setValue("bytes=0-2047", forHTTPHeaderField: "Range")
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("image/avif,image/webp,image/jpeg,image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")
        if let referer { req.setValue(referer, forHTTPHeaderField: "Referer") }

        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else { return false }

        if let final = resp.url?.absoluteString, final.contains("now_printing") { return false }

        let mime = (http.mimeType ?? resp.mimeType ?? "").lowercased()
        guard mime.hasPrefix("image/") else { return false }

        var total = http.expectedContentLength
        if let cr = http.value(forHTTPHeaderField: "Content-Range"),
           let slash = cr.lastIndex(of: "/"),
           let n = Int64(cr[cr.index(after: slash)...]) {
            total = n
        }
        if total > 0 && total < 5000 { return false }
        return data.count >= 512
    }

    static func download(_ url: URL) async -> Data? {
        var req = URLRequest(url: url)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        // 磁力站那类封面有防盗链：Referer 得是站自己，写成别的会直接回验证页。
        // 登记过的按登记的来，没登记的仍按老规矩带 missav（公开图床认这个）。
        req.setValue(SiteCookies.shared.refererOrigin(for: url) ?? (SiteConfig.base("missav.hosts") + "/"),
                     forHTTPHeaderField: "Referer")
        req.setValue("image/avif,image/webp,image/jpeg,*/*;q=0.8", forHTTPHeaderField: "Accept")
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              data.count > 4000, data.count < 8_000_000 else { return nil }
        return data
    }

    static func page(_ url: URL, referer: String?, maxBytes: Int) async -> String? {
        var req = URLRequest(url: url)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
        if let referer { req.setValue(referer, forHTTPHeaderField: "Referer") }
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              data.count > 400, data.count < maxBytes else { return nil }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    }

    static func first(_ hay: String, _ pattern: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let ns = hay as NSString
        guard let m = re.firstMatch(in: hay, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges > 1 else { return nil }
        let s = ns.substring(with: m.range(at: 1))
        return s.isEmpty ? nil : s
    }
}
