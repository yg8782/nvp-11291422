import Foundation
import CryptoKit

/// Vixen Group 八个系列的官图镜像。
///
/// 为什么要有这一层：官图挂在各家官网的 CDN 上（`cdn.vixen.com` / `cdn.blacked.com` …），
/// 这些域名在国内网络里经常连不上、或者 TLS 直接被掐。表现就是用户看到的那样 ——
/// 八个系列的片**整面墙全是空白胶片占位**，而站上那批图（imgxclub）一直好好的。
///
/// 所以把官网那 3910 张图原样搬到咱们自己那台站上（同一份文件、同一个尺寸
/// 640×724，不压缩不改名），客户端优先取镜像；镜像万一没传上去，
/// 自动退回官网原址，再退站上原图 —— 一路挂着兜底，不让卡片黑着。
///
/// 文件名 = 原地址的 SHA-256 前 20 位 + `.jpg`：
/// 官网数据库里同一张图可能挂在两个系列站上（片名不同、地址不同），
/// 用地址哈希才不会撞车；客户端拿同一个算法现算，不需要额外查表。
enum CoverMirror {

    /// 镜像根地址。能在「设置 -> 站点配置」里改（`cover.mirror`），下次不用重装。
    static var base: String { SiteConfig.base("cover.mirror") }

    /// 日本片商官网（FANZA / DMM）那批官图的镜像根。
    ///
    /// 为什么单开一份：`pics.dmm.co.jp` 在国内网络里基本连不上，客户端自己去拿
    /// 十次有九次超时 —— 用户看到的就是「官网上新了一张也没看到」。
    /// 现在服务器那边按番号把 800×538 的官图抓下来存好，客户端直接读自家这台。
    static var dmmBase: String { SiteConfig.base("cover.mirror.dmm") }

    /// 需要走镜像的官网 CDN。命中这些主机的图一律换到镜像站。
    static let cdnHosts: Set<String> = [
        "cdn.vixen.com", "cdn.deeper.com", "cdn.tushy.com", "cdn.tushyraw.com",
        "cdn.blacked.com", "cdn.blackedraw.com", "cdn.milfy.com", "cdn.wifey.com",
        "cdn.vixengroup.com"
    ]

    /// 日本片商图库的主机（只放官方 package 大图那一批）。
    ///
    /// `awsimgsrc.dmm.co.jp` 是同一张官图的**原始大图**（2184×1468），
    /// 比 `pics.dmm.co.jp` 那档 800×538 大三倍多。日本区要「竖版大图」，
    /// 就从这张里裁右半正面（裁出来 1076×1468），比拿 800 宽的去撑卡片清楚得多。
    static let dmmHosts: Set<String> = ["awsimgsrc.dmm.co.jp", "pics.dmm.co.jp", "pics.dmm.com"]

    static func isDMM(_ url: URL) -> Bool {
        guard let h = url.host?.lowercased() else { return false }
        return dmmHosts.contains(h)
    }

    /// XXXClub 那批（站上自己的图床 imgxclub）。
    ///
    /// 这批图不是官网 CDN，也没登记在站点配置里，客户端以前是直连 imgxclub.com 去拿的 ——
    /// 国内网络到那台机器又慢又容易断，表现就是一整面墙的胶片占位。
    /// 现在服务器把它整批搬到自己的镜像上（同名规则：地址哈希），客户端零改动就能吃上。
    static let xcHosts: Set<String> = ["imgxclub.com", "www.imgxclub.com", "imgxclub.cc"]

    static func isXC(_ url: URL) -> Bool {
        guard let h = url.host?.lowercased() else { return false }
        return xcHosts.contains(h)
    }

    static func isOfficialCDN(_ url: URL) -> Bool {
        guard let h = url.host?.lowercased() else { return false }
        if cdnHosts.contains(h) { return true }
        // 官网偶尔上新的子域（img.xxx / media.xxx 那种），按主域兜一层
        return h.hasSuffix(".vixen.com") || h.hasSuffix(".blacked.com")
            || h.hasSuffix(".tushy.com") || h.hasSuffix(".deeper.com")
            || h.hasSuffix(".milfy.com") || h.hasSuffix(".wifey.com")
    }

    /// 镜像地址带一个版本参数。
    ///
    /// 为什么要带：那台站是单页站（找不到的路径回首页 HTML），CDN 又会把这个 HTML
    /// 缓存一段时间 —— 图后来传上去了，客户端还在拿那份缓存下来的 HTML，
    /// 表现为「图明明在站上，片子里就是不显示」。换一个版本号就是换一套缓存键，
    /// 旧的那批脏缓存直接绕开。镜像内容整批换过一次就抬一次这个号。
    static let mirrorRev = "20261127a"

    /// 镜像上那张图的名字（和服务器上搬过去的那份一一对应）
    static func fileName(for original: URL) -> String {
        let s = original.absoluteString
        let digest = SHA256.hash(data: Data(s.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return String(hex.prefix(20)) + ".jpg"
    }

    /// 官图 → 镜像地址；不是官网 CDN 的返回 nil（别人的图别乱换）
    ///
    /// - Parameter thumb: 卡片用的小图。官网横版原图 1256×704 有 150KB 左右，
    ///   一屏四十张就是 6MB；卡片实际只要 620px 宽。镜像那边同时存了一份
    ///   628×352 的（就是官网列表页自己用的那档），放在 `t/` 子目录里。
    ///   详情页仍取原图 —— 用户点开要看清楚，这条不省。
    static func mirrorURL(for original: URL, thumb: Bool = false) -> URL? {
        var root = ""
        let isVixen = isOfficialCDN(original)
        if isVixen { root = base }
        else if isDMM(original) { root = dmmBase }
        else if isXC(original) { root = base }
        else { return nil }
        guard !root.isEmpty, var comps = URLComponents(string: root) else { return nil }
        let name = fileName(for: original)
        var prefix = comps.path.hasSuffix("/") ? comps.path : comps.path + "/"
        // 只给 Vixen 那批出小图；DMM 的 800×538 本身就不大，没必要再切一档
        // 只给**横版**那张出小图：镜像那边 `t/` 目录里存的是官网列表页自己用的
        // 628×352（横版）。竖版 640×724 在 `t/` 里没有对应文件，取了会拿到
        // 单页站兜底的 HTML（1KB 一坨），解码失败 → 卡片空白。
        // 用户报的「有的封面永远不显示」，一部分就是这里取错了档。
        let isLandscape = original.absoluteString.contains("mainLandscape")
        if thumb && isVixen && isLandscape { prefix += "t/" }
        comps.path = prefix + name
        comps.query = "v=" + mirrorRev
        return comps.url
    }

    /// 入口：能换就换成镜像，换不了原样返回
    static func mapIfNeeded(_ url: URL, thumb: Bool = false) -> URL {
        guard let m = mirrorURL(for: url, thumb: thumb) else { return url }
        remember(mirror: m, original: url)
        return m
    }

    /// 官网 CDN 的防盗链要靠 Referer：不发就回 403，一张都出不来。
    ///
    /// 以前只在「站点配置里登记过这个域」时才带 Referer，官网那批没登记，
    /// 于是八个系列整墙空白。这里按域名直接算出该带的来源站。
    static func refererOrigin(for host: String) -> String? {
        let h = host.lowercased()
        guard isOfficialCDN(URL(string: "https://\(h)/")!) || dmmHosts.contains(h) else { return nil }
        if dmmHosts.contains(h) { return "https://www.dmm.co.jp/" }
        // cdn.vixen.com -> https://www.vixen.com/
        var site = h
        if site.hasPrefix("cdn.") { site = String(site.dropFirst(4)) }
        else if site.hasPrefix("img.") || site.hasPrefix("media.") { site = String(site.dropFirst(4)) }
        return "https://www.\(site)/"
    }

    /// 镜像地址 -> 原图地址。
    ///
    /// 存这一张表是为了「镜像上还没有这张图」时能自己退回原图，
    /// 而且带上防盗链 Referer —— 不靠上层界面再拼一次兜底链。
    /// 只在内存里放最近的一批，够用且不占空间。
    private static var originals: [String: URL] = [:]
    private static let originalsLock = NSLock()

    static func remember(mirror: URL, original: URL) {
        originalsLock.lock(); defer { originalsLock.unlock() }
        if originals.count > 4000 { originals.removeAll(keepingCapacity: true) }
        originals[mirror.absoluteString] = original
    }

    static func original(for mirror: URL) -> URL? {
        originalsLock.lock(); defer { originalsLock.unlock() }
        return originals[mirror.absoluteString]
    }

    /// 同一张官图的「卡片缩略图」地址（`/vg/x.jpg` → `/vg/t/x.jpg`）。
    /// 原图万一还没搬上去，卡片退到这一档也不会空着。
    static func thumbSibling(of url: URL) -> URL? {
        let s = url.absoluteString
        guard let r = s.range(of: "/vg/"), s.range(of: "/vg/t/") == nil else { return nil }
        var out = s
        out.replaceSubrange(r, with: "/vg/t/")
        return URL(string: out)
    }

    /// 是不是已经指向镜像了（避免重复套一层）
    static func isMirrored(_ url: URL) -> Bool {
        guard let h = url.host?.lowercased() else { return false }
        return h == URL(string: base)?.host?.lowercased()
            || h == URL(string: dmmBase)?.host?.lowercased()
    }
}
