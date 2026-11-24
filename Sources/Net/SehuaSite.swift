import Foundation

/// 色花堂的站点配置（就一处：域名 + 版块地址）。
///
/// 这站换过好几次域名，端口也不稳，所以地址一律放设置里，别写死在代码里——
/// 换域名不用重新出包。抓取层的 WebView 和给用户打开的那个浏览器共用这一份，
/// 保证「你登的」和「它抓的」是同一个站、同一份 cookie。
enum SehuaSite {

    static let hostKey = "nv.sht.host"
    static let boardKey = "nv.sht.board"

    /// 站点地址。真正的值在 `SiteConfig` 里（设置页「站点配置」也能改）；
    /// 老版本存在 `nv.sht.host` 的那份照样认，不会因为改了这一层就丢地址。
    static var host: String {
        get { SiteConfig.base("sehuatang.host") }
        set {
            var h = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            while h.count > 1 && h.hasSuffix("/") { h.removeLast() }
            SiteConfig.set("sehuatang.host", h)
            // 只留一份配置：老键清掉，不然「恢复内置」之后地址还是老的
            UserDefaults.standard.removeObject(forKey: hostKey)
            UserDefaults.standard.synchronize()
        }
    }

    /// 手填的版块地址（比如 forum-36-1.html）。空 = 自己去首页认「欧美…中文字幕」那块版面。
    static var board: String {
        get { SiteConfig.raw("sehuatang.board") }
        set {
            SiteConfig.set("sehuatang.board", newValue)
            // 老键清掉：只留一份配置
            UserDefaults.standard.removeObject(forKey: boardKey)
            UserDefaults.standard.synchronize()
        }
    }

    // MARK: - Discuz 版块翻页

    /// `forum-36-1.html` / `forum.php?mod=forumdisplay&fid=36` 两种写法都认
    static func pageURL(_ base: String, _ page: Int) -> String {
        if let r = base.range(of: #"forum-(\d+)-(\d+)\.html"#, options: .regularExpression) {
            let seg = String(base[r])
            let nums = seg.split(whereSeparator: { !$0.isNumber }).map(String.init)
            if let fid = nums.first {
                return base.replacingCharacters(in: r, with: "forum-\(fid)-\(page).html")
            }
        }
        if base.contains("mod=forumdisplay"), base.contains("fid=") {
            if base.contains("&page=") {
                return base.replacingOccurrences(of: #"&page=\d+"#, with: "&page=\(page)",
                                                 options: .regularExpression)
            }
            return base + "&page=\(page)"
        }
        if base.contains("forumdisplay.php") {
            return base + (base.contains("?") ? "&" : "?") + "page=\(page)"
        }
        return base
    }
}
