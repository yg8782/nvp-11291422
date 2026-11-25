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

    /// 需要走镜像的官网 CDN。命中这些主机的图一律换到镜像站。
    static let cdnHosts: Set<String> = [
        "cdn.vixen.com", "cdn.deeper.com", "cdn.tushy.com", "cdn.tushyraw.com",
        "cdn.blacked.com", "cdn.blackedraw.com", "cdn.milfy.com", "cdn.wifey.com",
        "cdn.vixengroup.com"
    ]

    static func isOfficialCDN(_ url: URL) -> Bool {
        guard let h = url.host?.lowercased() else { return false }
        if cdnHosts.contains(h) { return true }
        // 官网偶尔上新的子域（img.xxx / media.xxx 那种），按主域兜一层
        return h.hasSuffix(".vixen.com") || h.hasSuffix(".blacked.com")
            || h.hasSuffix(".tushy.com") || h.hasSuffix(".deeper.com")
            || h.hasSuffix(".milfy.com") || h.hasSuffix(".wifey.com")
    }

    /// 镜像上那张图的名字（和服务器上搬过去的那份一一对应）
    static func fileName(for original: URL) -> String {
        let s = original.absoluteString
        let digest = SHA256.hash(data: Data(s.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return String(hex.prefix(20)) + ".jpg"
    }

    /// 官图 → 镜像地址；不是官网 CDN 的返回 nil（别人的图别乱换）
    static func mirrorURL(for original: URL) -> URL? {
        guard isOfficialCDN(original) else { return nil }
        let root = base
        guard !root.isEmpty, var comps = URLComponents(string: root) else { return nil }
        comps.path = comps.path.hasSuffix("/") ? comps.path + fileName(for: original)
                                                : comps.path + "/" + fileName(for: original)
        return comps.url
    }

    /// 入口：能换就换成镜像，换不了原样返回
    static func mapIfNeeded(_ url: URL) -> URL {
        mirrorURL(for: url) ?? url
    }

    /// 是不是已经指向镜像了（避免重复套一层）
    static func isMirrored(_ url: URL) -> Bool {
        guard let h = url.host?.lowercased() else { return false }
        return h == URL(string: base)?.host?.lowercased()
    }
}
