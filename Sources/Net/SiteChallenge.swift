import Foundation
import UIKit
import WebKit

/// 站点人机验证（Cloudflare 那一层）的统一处理。
///
/// 抓取本来就在 App 自己的 WKWebView 里跑，原则上能自己算完 JS 挑战。
/// 但片墙那套 WebView 是 `isHidden = true`、又没挂进任何视图层级 ——
/// 这种状态下 requestAnimationFrame 会被系统降频甚至直接停掉，
/// 挑战页的脚本算不完，于是永远停在「Just a moment…」，
/// 外面看到的就只有一句「标题（空）· 详情链接 0 条」。
///
/// 这里做两件事：
///   1. 把抓取用的 WebView 挂到一个离屏窗口上，让它**真的在渲染**（用户看不到）；
///   2. 万一站点要的是要点一下的那种，给一个可见的验证页；
///      过完 cookie 落在 App 的 WKWebsiteDataStore 里，抓取那边直接复用。
final class SiteChallenge: ObservableObject {
    static let shared = SiteChallenge()

    /// 抓取页和验证页必须用同一个 UA。
    /// cf_clearance 是跟 UA 绑定的，两边 UA 不一样，过了验证抓取那边照样被挡。
    static let ua = "Mozilla/5.0 (iPad; CPU OS 16_5 like Mac OS X) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.5 Mobile/15E148 Safari/604.1"

    private static let hostKey = "nv.site.verifiedHost"
    private static let atKey = "nv.site.verifiedAt"

    /// 上一次在哪个域名上过过验证
    @Published private(set) var verifiedHost: String =
        UserDefaults.standard.string(forKey: "nv.site.verifiedHost") ?? ""
    @Published private(set) var verifiedAt: Double =
        UserDefaults.standard.double(forKey: "nv.site.verifiedAt")

    /// 这次抓取撞上挑战页了 —— 界面据此把「过验证」摆得明显一点
    @Published var challengeSeen = false

    /// 抓取那边要求「现在就把验证页摆出来」：每要求一次 +1，界面据此弹一次。
    ///
    /// 以前只把顶栏那颗按钮点亮，得用户自己看见、自己点；现在撞上就直接弹，
    /// 过完自动接着抓，不用回头再点一次「更新片单」。
    @Published var verifyRequest = 0

    func requestVerify() {
        markChallenge()
        verifyRequest += 1
    }

    private static let autoKey = "nv.site.autoVerify"

    /// 撞上验证页要不要自动弹出来（默认开）。关掉就退回「只亮顶栏那颗按钮」。
    static var autoVerify: Bool {
        get {
            let d = UserDefaults.standard
            if d.object(forKey: autoKey) == nil { return true }
            return d.bool(forKey: autoKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: autoKey) }
    }

    /// 伪装成「这一页在前台、看得见」。挑战页会读这几个值，
    /// 读出来是 hidden 就直接摆一张图给你，连脚本都不跑。
    private static let stealthJS = """
    (function(){
      try{
        Object.defineProperty(document,'hidden',{get:function(){return false}});
        Object.defineProperty(document,'visibilityState',{get:function(){return 'visible'}});
        document.hasFocus=function(){return true};
      }catch(e){}
    })();
    """

    static func stealthScript() -> WKUserScript {
        WKUserScript(source: stealthJS, injectionTime: .atDocumentStart, forMainFrameOnly: false)
    }

    func markVerified(_ host: String) {
        let h = Self.base(host)
        guard !h.isEmpty else { return }
        verifiedHost = h
        verifiedAt = Date().timeIntervalSince1970
        UserDefaults.standard.set(h, forKey: Self.hostKey)
        UserDefaults.standard.set(verifiedAt, forKey: Self.atKey)
        challengeSeen = false
    }

    func markChallenge() {
        if !challengeSeen { challengeSeen = true }
    }

    var verifiedText: String {
        guard !verifiedHost.isEmpty else { return "还没过过验证" }
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        let d = Date(timeIntervalSince1970: verifiedAt)
        return "\(verifiedHost) · \(f.string(from: d))"
    }

    static func base(_ raw: String) -> String {
        var s = raw.lowercased()
        s = s.replacingOccurrences(of: "https://", with: "")
        s = s.replacingOccurrences(of: "http://", with: "")
        if let i = s.firstIndex(of: "/") { s = String(s[..<i]) }
        if let i = s.firstIndex(of: ":") { s = String(s[..<i]) }
        if s.hasPrefix("www.") { s = String(s.dropFirst(4)) }
        return s
    }

    /// App 的网页容器里现在存着哪些 cookie（按名字，不带值）。
    static func cookieNames() async -> [String] {
        let all = await allCookies()
        return all.map { $0.name }
    }

    static func allCookies() async -> [HTTPCookie] {
        await withCheckedContinuation { cont in
            WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cont.resume(returning: $0) }
        }
    }

    /// 有没有「已经过了验证」的痕迹。
    /// cf_clearance 是 Cloudflare 过的标记，__cf_bm 是机器判定那一步。
    static func hasClearance() async -> Bool {
        let names = Set(await cookieNames())
        return names.contains("cf_clearance") || names.contains("__cf_bm")
    }

    /// 只看这个域名自己的：别的站过的验证不算数。
    static func hasClearance(host: String) async -> Bool {
        let h = base(host)
        guard !h.isEmpty else { return await hasClearance() }
        let all = await allCookies()
        for c in all where c.name == "cf_clearance" || c.name == "__cf_bm" {
            let d = base(c.domain)
            if d.isEmpty { continue }
            if d == h || h.hasSuffix("." + d) || d.hasSuffix("." + h) || h.contains(d) { return true }
        }
        return false
    }

    /// 清掉某站相关的 cookie（验证一直过不了、或者站点换了域名时用）。
    static func clearCookies(host: String) async {
        let h = base(host)
        guard !h.isEmpty else { return }
        let all = await allCookies()
        let store = WKWebsiteDataStore.default().httpCookieStore
        for c in all where c.domain.lowercased().contains(h) || h.contains(base(c.domain)) {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                store.delete(c) { cont.resume() }
            }
        }
    }
}

/// 给抓取用的 WKWebView 找一个「看不见但在渲染」的家。
///
/// 只 `isHidden = true` 的 WebView 是不渲染的，挑战页里的计时器/动画全停，
/// 结果就是永远过不去。这里给它一个挂在屏幕外层的窗口：用户看不到，
/// 但它在渲染树里，rAF 正常跑。
@MainActor
final class OffscreenWebHost {
    static let shared = OffscreenWebHost()

    private var window: UIWindow?
    private var host: UIViewController?

    private func ensureHost() -> UIViewController? {
        if let host { return host }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        guard let scene else { return nil }

        let w = UIWindow(windowScene: scene)
        w.frame = scene.coordinateSpace.bounds
        // 压在所有窗口最底下：既在渲染，又不会被看到、不会接走触摸
        w.windowLevel = UIWindow.Level(rawValue: -1000)
        w.backgroundColor = .clear
        w.isUserInteractionEnabled = false
        w.isHidden = false

        let vc = UIViewController()
        vc.view.backgroundColor = .clear
        vc.view.isUserInteractionEnabled = false
        w.rootViewController = vc

        window = w
        host = vc
        return vc
    }

    func attach(_ web: WKWebView) {
        guard let host = ensureHost() else { return }
        if web.superview === host.view { return }
        let size = host.view.bounds.size
        web.frame = CGRect(x: 0, y: 0,
                           width: max(320, size.width),
                           height: max(480, size.height))
        // 不用 alpha = 0：那一档有些系统版本会整页跳绘制，rAF 反而不跑。
        web.alpha = 0.02
        web.isUserInteractionEnabled = false
        web.isHidden = false
        host.view.addSubview(web)
    }

    func detach(_ web: WKWebView) {
        guard web.superview != nil else { return }
        web.stopLoading()
        web.removeFromSuperview()
    }
}
