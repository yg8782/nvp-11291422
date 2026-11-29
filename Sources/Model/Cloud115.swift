import Foundation

/// 115 网盘里的一条视频
struct CloudFile: Identifiable, Hashable {
    let pickcode: String
    let name: String
    let size: Int64
    let isVideo: Bool
    /// 这个文件所在的目录 id（115 的 cid）。找同目录字幕要用它
    var folderID: String = ""

    var id: String { pickcode }

    /// 文件名里的番号，认不出来是空串
    var code: String { SubtitleSearch.code(from: name) }

    /// 从文件名里算得出来的东西（厂牌 / 是不是 4K）缓存一份。
    ///
    /// 一个 115 目录动辄几千条，界面每刷一次都要拿它们过一遍筛选，
    /// 而每算一条都要重新 lowercased、再跑十几遍 contains（每次都新建字符串）。
    /// A10X 上这一圈下来就是几十毫秒——「115 库那页滑一下卡一下」有一半是它。
    /// 算过一遍就存着，键就是文件名。
    struct NameFacts {
        let studio: String
        let is4K: Bool
    }

    private final class FactsBox {
        let facts: NameFacts
        init(_ f: NameFacts) { facts = f }
    }

    private static let factsCache = NSCache<NSString, FactsBox>()

    private var facts: NameFacts {
        let key = name as NSString
        if let hit = Self.factsCache.object(forKey: key) { return hit.facts }
        let n = name.lowercased()
        var st = ""
        if n.contains("blackedraw") || n.contains("blacked raw") || n.contains("blacked-raw") { st = "Blacked Raw" }
        else if n.contains("tushyraw") || n.contains("tushy raw") || n.contains("tushy-raw") { st = "Tushy Raw" }
        else if n.contains("blacked") { st = "Blacked" }
        else if n.contains("tushy") { st = "Tushy" }
        else if n.contains("vixen") { st = "Vixen" }
        else if n.contains("deeper") { st = "Deeper" }
        else if n.contains("milfy") { st = "Milfy" }
        let made = NameFacts(studio: st,
                             is4K: n.contains("4k") || n.contains("2160") || n.contains("uhd"))
        Self.factsCache.setObject(FactsBox(made), forKey: key)
        return made
    }

    /// 从文件名里猜厂牌，用来分组显示
    var studio: String { facts.studio }

    var is4K: Bool { facts.is4K }

    var sizeText: String {
        // 拿不到大小就老实说拿不到。以前这里会印「0 MB」，
        // 看着像文件是空的，其实只是 115 这一条没给大小。
        guard size > 0 else { return "—" }
        let gb = Double(size) / 1_073_741_824
        if gb >= 1 { return String(format: "%.2f GB", gb) }
        return String(format: "%.0f MB", Double(size) / 1_048_576)
    }

    var displayTitle: String {
        var t = name
        if let dot = t.lastIndex(of: "."), t.distance(from: t.startIndex, to: dot) > 3 {
            let ext = t[t.index(after: dot)...].lowercased()
            if ["mp4", "mkv", "ts", "mov", "avi", "m2ts", "wmv", "flv"].contains(ext) {
                t = String(t[..<dot])
            }
        }
        return t.replacingOccurrences(of: "_", with: " ")
    }
}

enum Cloud115Error: LocalizedError {
    case notLoggedIn
    case expired
    case transcoding
    case badResponse(String)
    case noLink
    case timedOut
    /// 免登录试过了、也没登录态：这部没对外开放
    case guestOnly
    /// 登录态正在后台用已存账号恢复，还没落定
    case autoLoginPending
    /// 115 把这个号标成「账号异常」：要验证一次才给流
    case accountVerify(String)
    /// 115 前面那层风控（WAF）把这次请求判成「自动程序」直接拦了：HTTP 码 + 要等几分钟
    case wafBlocked(Int, Int)
    /// 同一类拦截，但还在冷却里：这次根本没发请求，省得越点越久。参数是还要等几分钟
    case wafCooldown(Int)
    /// 本机中转没起来：115 的流只能经它出去，喂裸地址给内核必定 Empty segment
    case relayDown

    var errorDescription: String? {
        switch self {
        case .notLoggedIn:          return "115 正在用已存账号自动登录，稍等一下再点一次（不用你扫码）"
        case .expired:              return "115 登录态过期了，正在自动续上"
        case .transcoding:          return "115 还在转码这部片，转完就能看"
        case .badResponse(let m):   return m
        case .noLink:               return "这条取不到播放地址"
        case .timedOut:             return "115 迟迟没回音（网络慢或接口卡着），先走备用源"
        case .guestOnly:            return "免登录这条路试过了：115 这部没对外开放，私人文件得登录态才给流"
        case .autoLoginPending:     return "115 正在用已存账号自动登录（不用你扫码、不用输密码），登好了这一页自己就出来"
        case .accountVerify(let m): return m
        case .wafBlocked(let code, let mins):
            return "115 把这一趟请求挡了（HTTP \(code)），它说这次是「自动程序」发的。\n"
                + "这不是登录过期，也不是片源坏了——115 前面有一层风控，按请求像不像浏览器、"
                + "以及这台设备最近问得多不多来判。\n"
                + "先别连着点重试：它按次数加罚，点得越勤拦得越久。最省事的一招是换一条网络"
                + "（关掉 Wi-Fi 用蜂窝，或者反过来），再进来试一次。\n"
                + "冷却 \(mins) 分钟后这里自己会恢复。"
        case .relayDown:
            return "本机中转这次没起来（115 的流必须经它出去，直接喂内核必定是空分片）。\n"
                + "点一下「重新取 115 直链」再来一次；还不行就退出去重进这一部。"
        case .wafCooldown(let mins):
            return "115 还在拦这条网络，这次先不发请求了——接着点只会让它拦更久。\n"
                + "两条路，任选一条：\n"
                + "· 换一条网络（关掉 Wi-Fi 用蜂窝，或者反过来），回来点「换好网络后再试」\n"
                + "· 或者等 \(mins) 分钟，冷却完点「再试一次」"
        }
    }

    /// 这条错是「登录态不对」这一类：值得等一次自动重登再重试
    var isAuthIssue: Bool {
        switch self {
        case .notLoggedIn, .expired, .autoLoginPending:
            return true
        case .badResponse(let m):
            return m.contains("登录") || m.contains("未登录") || m.contains("过期")
                || m.contains("state") || m.contains("验证")
        default:
            return false
        }
    }
}

/// 115 接口封装。登录态从客户端的 WKWebView 里拿，存在本地。
/// 取播放地址要在任务组里跟计时器赛跑，所以标成 Sendable；
/// 内部该上锁的地方（缓存、登录态校验结果）都是真上锁的。
final class Cloud115: @unchecked Sendable {
    static let shared = Cloud115()

    /// 一条条目到底多大。115 的 `s` 字段平时是字符串（"1073741824"），
    /// 但网络层偶尔给成数字，个别接口连 `s` 都不给。
    /// 以前一律 `as? String`，给成数字就静默掉成 0 —— 界面上印一片「0 MB」，
    /// 看着像文件是空的，其实是没解析出来。三种都给吃下，实在没有才算 0。
    static func sizeOf(_ item: [String: Any]) -> Int64 {
        for key in ["s", "size", "fs"] {
            if let v = item[key] {
                if let s = v as? String {
                    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let n = Int64(t) { return n }
                    if let d = Double(t) { return Int64(d) }
                    continue
                }
                if let n = v as? Int64 { return n }
                if let n = v as? Int { return Int64(n) }
                if let n = v as? Double { return Int64(n) }
                if let n = v as? NSNumber { return n.int64Value }
            }
        }
        return 0
    }

    /// 这台设备这一轮里，115 是不是已经把「App 自己发请求」这条路整个按住了。
    ///
    /// 115 现在对 URLSession 发来的取流请求回 403 空包（含本机中转），同一份登录态
    /// 交给浏览器内核就 200。这件事是账号 + 设备级的，不是单片级的，所以记住一次
    /// 就够：后面每开一部不用再取一遍直链、再等六秒探针，直接进内核播。
    /// 只活在这次运行里（重启 App 重新探），115 哪天放开就自动恢复直链优先。
    private static let nativeBlockLock = NSLock()
    private static var _nativeBlockedThisRun = false
    static var nativeBlockedThisRun: Bool {
        get {
            nativeBlockLock.lock(); defer { nativeBlockLock.unlock() }
            return _nativeBlockedThisRun
        }
        set {
            nativeBlockLock.lock(); defer { nativeBlockLock.unlock() }
            _nativeBlockedThisRun = newValue
        }
    }

    private let session: URLSession
    /// 115 接口专用的一份 cookie 仓库。
    ///
    /// 以前用的是系统共享的那一份，网页登录页、115 播放页、账号密码登录页
    /// 全都往里塞 cookie。同一时刻池子里躺着好几个身份的同名 cookie，
    /// 收割续期字段时会把旧的那份（另一个身份下的 SEID/CID）并进登录态，
    /// 115 一看身份对不上，直接把会话掐了——表现就是「刚扫完码没多久又要扫」。
    /// 现在只认我们自己这些请求回包里带回来的，别的页面的 cookie 一概不碰。
    private let cookieJar = HTTPCookieStorage()
    /// 免登录那条路专用的一条会话：不带任何 cookie 仓库，也不存回包里的 cookie。
    /// 用它发出去的请求，115 那边看到的就是一个纯游客——有没有登录态都不影响，
    /// 这样「免登录能不能播」才验得准。
    private let guestSession: URLSession
    /// 取地址用的 UA。115 的登录态跟「是哪个浏览器登的」绑着：
    /// 扫码是在桌面版页面里扫的，取流却换成 iPad 的 UA，115 会当成另一台设备，
    /// 直接回「登录超时」。所以登录那一刻的 UA 存下来，之后全用它。
    /// 这条 UA 也送进播放内核，清单签名和分片要对得上同一个身份。
    private var ua: String { loginUA }

    private init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 25
        cfg.httpCookieStorage = cookieJar
        // 让系统把 115 回包里的续期字段也存进这份仓库（仓库是我们自己的，
        // 里面不会混进网页登录页的旧身份），另有一条 harvest 从回包头里再捞一遍兜底。
        cfg.httpShouldSetCookies = true
        LocalOnlyGate.install(into: cfg)
        session = URLSession(configuration: cfg)

        let gcfg = URLSessionConfiguration.ephemeral
        gcfg.timeoutIntervalForRequest = 10
        gcfg.timeoutIntervalForResource = 16
        gcfg.httpCookieStorage = nil
        gcfg.httpShouldSetCookies = false
        gcfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        gcfg.urlCache = nil
        LocalOnlyGate.install(into: gcfg)
        guestSession = URLSession(configuration: gcfg)
    }

    // MARK: - 登录态

    static let cookieKeys = ["UID", "CID", "SEID", "KID"]

    /// 登录态全交给保险箱管：偏好设置 / 沙盒文件 / 钥匙串三处互备，
    /// 覆盖安装、清缓存、重装都能找回来。
    var savedCookie: String? {
        guard let raw = Cloud115Session.shared.cookie, !raw.isEmpty else { return nil }
        // 读到就顺手瘦身：老版本存下来的那份可能已经攒了几十个字段，
        // 直接拿去当 Cookie 头发出去，115 网关一律回 400。
        let clean = Cloud115Session.sanitize(raw)
        return clean.isEmpty ? raw : clean
    }

    /// 扫码登录时那个浏览器身份。取流、列目录、拉分片都用它，保持同一个身份。
    var loginUA: String {
        get {
            let u = UserDefaults.standard.string(forKey: "nv.115.ua") ?? ""
            if !u.isEmpty { return u }
            // 没记下身份（比如从备份文件里把登录态捞回来的）：按来历推一个。
            // 扫码那份就是 iPad 端身份，这里要是退回桌面身份，115 立刻判成另一台设备。
            return Cloud115Session.shared.isQR ? Cloud115QRLogin.ua : Cloud115.desktopUA
        }
        set { UserDefaults.standard.set(newValue, forKey: "nv.115.ua") }
    }

    /// UID / CID / SEID 齐了就算登录着。KID 不是每次都有，不再拿它当门槛。
    var isLoggedIn: Bool {
        guard let c = savedCookie else { return false }
        return Cloud115Session.requiredKeys.allSatisfy { c.contains("\($0)=") }
    }

    /// 这份登录态是怎么来的（扫码 / 密码 / 网页）
    var sessionOrigin: String { Cloud115Session.shared.origin }

    /// 登录态还在本机（不看 115 认不认），界面用它决定要不要弹登录
    var hasSession: Bool { isLoggedIn }

    func saveCookie(_ cookie: String, ua: String? = nil, origin: String? = nil) {
        // 换了一份新登录态：先把旧身份的 cookie 从自己这个仓库里清掉，
        // 免得下一次请求把上一份的 SEID/CID 也带上，115 一核就说身份不对。
        clearJarCookies()
        Cloud115Session.shared.save(cookie, ua: ua, origin: origin)
        if let ua, !ua.isEmpty { loginUA = ua }
        cacheLock.lock(); playCache.removeAll(); cacheLock.unlock()
        loginCheckLock.lock()
        loginCachedResult = nil
        loginCheckedAt = .distantPast
        loginCheckLock.unlock()
        // 刚换了一份新的登录态：之前那句「115 说这份不行」就作废了。
        // 这一步不在登录页清，是因为登录可能来自扫码页 / 网页 / 密码三条路，
        // 统一在这里收口，任何一条路成功都算恢复。
        let how = "已登录 · " + Cloud115Session.shared.originText
        DispatchQueue.main.async {
            Cloud115AutoLogin.shared.markLoginRestored(how)
        }
    }

    func clearCookie() {
        clearJarCookies()
        Cloud115Session.shared.clear()
        UserDefaults.standard.removeObject(forKey: "nv.115.cid")
        cacheLock.lock(); playCache.removeAll(); cacheLock.unlock()
        loginCheckLock.lock()
        loginCachedResult = nil
        loginCheckedAt = .distantPast
        loginCheckLock.unlock()
    }

    /// 清掉自己这份 cookie 仓库里所有 115 的 cookie
    func clearJarCookies() {
        for c in cookieJar.cookies ?? [] where c.domain.contains("115.com") {
            cookieJar.deleteCookie(c)
        }
    }

    /// 从 WebView 的 cookie 仓库里拼出 115 登录态（关键四项排前面，其余一并带上）
    static func extractCookie(from cookies: [HTTPCookie]) -> String? {
        let relevant = cookies.filter { $0.domain.contains("115.com") }
        var map: [String: String] = [:]
        // 同名 cookie 谁说了算：域名更具体的优先（webapi.115.com > .115.com），
        // 同一层级的以后下发的为准。以前是按遍历顺序乱覆盖，可能捡到旧的 UID/CID。
        let ordered = relevant.sorted { a, b in
            let da = a.domain.count, db = b.domain.count
            if da != db { return da < db }
            return a.path.count < b.path.count
        }
        for c in ordered {
            if !c.value.isEmpty { map[c.name] = c.value }
        }
        guard map["UID"] != nil, map["CID"] != nil, map["SEID"] != nil else { return nil }

        var parts: [String] = []
        for k in cookieKeys {
            if let v = map[k], !v.isEmpty {
                parts.append("\(k)=\(v)")
                map.removeValue(forKey: k)
            }
        }
        for k in map.keys.sorted() where !(map[k] ?? "").isEmpty {
            parts.append("\(k)=\(map[k]!)")
        }
        guard !parts.isEmpty else { return nil }
        // 网页那头会把 115 自己种的几十个 cookie 一起捞出来（埋点、A/B、语言…）。
        // 就在这里瘦身：只留鉴权用得上的，别存进本机以后每趟请求都拖着走——
        // 拖到最后就是请求头超限，115 回 400。
        let clean = Cloud115Session.sanitize(parts.joined(separator: "; "))
        return clean.isEmpty ? nil : clean
    }

    // MARK: - 登录态到底算不算数（问 115 自己）

    struct LoginCheck {
        enum Verdict {
            case ok        // 115 明确说有效
            case expired   // 115 明确说没登录 / 登录超时
            case verify    // 账号要验证，重扫没用
            case unknown   // 网络不通 / 接口异常，判断不了
        }
        var ok: Bool
        var message: String
        var http: Int = 0
        var needVerify: Bool = false
        var verdict: Verdict = .unknown
    }

    private var loginCheckedAt: Date = .distantPast
    private var loginCachedResult: LoginCheck?
    private let loginCheckLock = NSLock()

    /// 拿 115 自己的 user/info 接口确认这份登录态能不能用。
    /// 只看「cookie 里有没有那四个字段」是不够的——扫完码字段齐了，
    /// 115 那边可能还判失效（换了设备身份、或者扫码没真正完成）。
    func checkLogin(cookie: String? = nil, ua: String? = nil) async -> LoginCheck {
        guard let ck = cookie ?? savedCookie, !ck.isEmpty else {
            return LoginCheck(ok: false, message: "115 正在用已存账号自动登录", verdict: .expired)
        }
        guard let url = URL(string: "https://webapi.115.com/user/info") else {
            return LoginCheck(ok: false, message: "地址拼错了", verdict: .unknown)
        }
        var req = URLRequest(url: url)
        Cloud115.applyBrowserHeaders(&req, cookie: ck, ua: ua ?? self.ua)
        req.timeoutInterval = 10
        // 这里必须只发我们手上这一份 cookie。
        //
        // 以前没关这个开关，系统会把本地 cookie 仓库里那份（旧身份 / 已被判死的）也并进
        // Cookie 头——同一个 UID 下混着两套 CID / SEID 发过去，115 一律回「登录超时，请重新登录」。
        // 结果就是：明明手上这份是好的，核出来却是坏的，包里带的登录态永远装不上，
        // 界面一直卡在「正在登录…」。关掉它，核哪份就只发哪份。
        req.httpShouldHandleCookies = false

        guard let (data, resp) = try? await session.data(for: req) else {
            return LoginCheck(ok: false, message: "连不上 115，检查一下网络再试", http: -1, verdict: .unknown)
        }
        // 不管这一趟结论是什么，115 回包里的续期字段先收进来（登录有效时尤其重要）
        harvest(resp as? HTTPURLResponse)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        // 接口本身没通（404/500/网关）：判断不了登录态，别冤枉说人家过期
        guard code == 200 else {
            return LoginCheck(ok: false, message: "115 接口暂时不通（HTTP \(code)）", http: code, verdict: .unknown)
        }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return LoginCheck(ok: false, message: "115 回了看不懂的内容", http: code, verdict: .unknown)
        }
        if let state = root["state"] as? Bool, state {
            // 115 亲口认了：记下这一刻，顺手把这一趟回下来的新 cookie 并进登录态
            Cloud115Session.shared.markVerified()
            return LoginCheck(ok: true, message: "登录有效", http: code, verdict: .ok)
        }
        let err = (root["error"] as? String) ?? (root["msg"] as? String) ?? ""
        let errNo = (root["errNo"] as? Int) ?? (root["errno"] as? Int) ?? 0
        // 账号被要求验证这类：不是过期，重扫也没用
        if err.contains("异常") || err.contains("验证") || errNo == 990002 {
            return LoginCheck(ok: false,
                              message: err.isEmpty ? "115 要求做账号验证" : "115 说：\(err)",
                              http: code, needVerify: true, verdict: .verify)
        }
        let expiredWord = err.contains("登录超时") || err.contains("请先登录") || err.contains("未登录") || err.contains("登录失效")
        if errNo == 990001 || expiredWord {
            return LoginCheck(ok: false,
                              message: "115 说：\(err.isEmpty ? "登录已失效" : err)",
                              http: code, verdict: .expired)
        }
        // state 明确给了 false 但没给原因：按失效处理
        if root["state"] != nil {
            return LoginCheck(ok: false,
                              message: err.isEmpty ? "115 说这份登录无效" : "115 说：\(err)",
                              http: code, verdict: .expired)
        }
        return LoginCheck(ok: false, message: "115 回了意料之外的格式", http: code, verdict: .unknown)
    }

    /// 同一份登录态 60 秒内只问一次 115，避免点一部片就问一次
    /// 换了登录态（比如装上包里那份预置的）：之前那份的核对结论作废，
    /// 否则 60 秒缓存里还留着「已失效」，界面照样说登录不上。
    func invalidateLoginCache() {
        loginCheckLock.lock()
        loginCachedResult = nil
        loginCheckedAt = .distantPast
        loginCheckLock.unlock()
    }

    func loginStatus(fresh: Bool = false) async -> LoginCheck {
        loginCheckLock.lock()
        if !fresh, let cached = loginCachedResult,
           Date().timeIntervalSince(loginCheckedAt) < 60 {
            loginCheckLock.unlock()
            return cached
        }
        loginCheckLock.unlock()
        let r = await checkLogin()
        loginCheckLock.lock()
        loginCachedResult = r
        loginCheckedAt = Date()
        loginCheckLock.unlock()
        return r
    }

    // MARK: - 续期（扫一次，之后一直用）

    /// 把这一趟请求里 115 新下发的 cookie 收进登录态。
    ///
    /// 115 的会话是「越用越新鲜」的：每次访问都可能刷新 CID/SEID 之类的字段，
    /// 收得住这些续期 cookie，登录就能跟着使用一直往后滚，而不是到点作废。
    /// 换号的 cookie 由保险箱那边挡掉（UID 对不上就不收）。
    func absorbCookies(for url: URL) {
        guard let host = url.host, host.contains("115.com") else { return }
        guard let jar = cookieJar.cookies(for: url), !jar.isEmpty else { return }
        var incoming: [String: String] = [:]
        for c in jar where c.domain.contains("115.com") && !c.value.isEmpty {
            if let exp = c.expiresDate, exp < Date() { continue }
            incoming[c.name] = c.value
        }
        Cloud115Session.shared.absorb(incoming)
    }

    /// 直接从回包的 Set-Cookie 头里捞续期字段。
    ///
    /// URLSession 会不会把 Set-Cookie 落到 cookie 仓库，跟具体系统版本有关；
    /// 这里自己解析一遍，保证 115 每次下发的 UID/CID/SEID/KID 都收得到。
    /// 只在同号（UID 对得上）时才会被采纳，换号的字段由保险箱那边挡掉。
    func harvest(_ resp: HTTPURLResponse?) {
        guard let resp else { return }
        var map: [String: String] = [:]
        var raws: [String] = []
        for (k, v) in resp.allHeaderFields {
            let name = String(describing: k).lowercased()
            guard name == "set-cookie" else { continue }
            if let list = v as? [String] { raws.append(contentsOf: list) }
            else { raws.append(String(describing: v)) }
        }
        guard !raws.isEmpty else { return }
        for raw in raws {
            for piece in raw.components(separatedBy: ";") {
                let kv = piece.split(separator: "=", maxSplits: 1).map(String.init)
                guard kv.count == 2 else { continue }
                let k = kv[0].trimmingCharacters(in: .whitespaces)
                let v = kv[1].trimmingCharacters(in: .whitespaces)
                let low = k.lowercased()
                guard !k.isEmpty, !v.isEmpty, !low.hasPrefix("expires"),
                      !low.hasPrefix("path"), !low.hasPrefix("domain"),
                      !low.hasPrefix("max-age"), low != "httponly", low != "secure" else { continue }
                map[k] = v
            }
        }
        guard !map.isEmpty else { return }
        Cloud115Session.shared.absorb(map)
    }

    /// 静默续一次登录态。App 启动、回到前台、进 115 库、开播前都调它。
    /// - 默认每 30 分钟跟 115 对一次：登录寿命是「用出来的」，长时间不碰才会凉。
    /// - 返回 nil = 这趟没必要问（没登录 / 刚续过）。
    @discardableResult
    func keepAlive(force: Bool = false, maxAge: TimeInterval = 30 * 60) async -> LoginCheck? {
        guard isLoggedIn else { return nil }
        // 不发请求也能续：自己这份 cookie 仓库里已经有 115 上一趟下发的续期字段
        if let u = URL(string: "https://webapi.115.com/user/info") { absorbCookies(for: u) }
        if !force, Cloud115Session.shared.secondsSinceVerified < maxAge { return nil }
        let r = await checkLogin()
        if r.verdict == .ok {
            Cloud115Session.shared.markVerified()
        }
        return r
    }

    /// 登录态就绪：直链是登录态派生出来的东西，登录没到位时取什么都是白取。
    ///
    /// 所以开播前先等一下——后台的恢复 / 自动重登可能正跑到一半，
    /// 这时候把「没登录」直接甩给用户，他会以为直链坏了。
    /// 等不到就照实返回现状，让上层去弹登录，不在这儿硬扛。
    private func readyCookie(wait: TimeInterval = 4) async -> String? {
        func complete(_ c: String?) -> Bool {
            guard let c, !c.isEmpty else { return false }
            return Cloud115Session.requiredKeys.allSatisfy { c.contains("\($0)=") }
        }
        if complete(savedCookie) { return savedCookie }
        // 本机压根没有登录态：不用等，等也不会自己长出来
        guard Cloud115Session.shared.cookie != nil else { return savedCookie }
        let deadline = Date().addingTimeInterval(wait)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 400 * 1_000_000)
            if complete(savedCookie) { return savedCookie }
        }
        return savedCookie
    }

    /// 确认登录态；115 说失效就先静默续一次再判。
    ///
    /// 续这一趟不只是「再问一遍」：回包里的续期字段会被收进登录态，
    /// 后面取直链用的就是这份新的——直链跟着登录态一起生效，
    /// 所以这里多花的一两秒，换来的是「不用重扫」。
    private func ensureLogin(onPhase: ((String) -> Void)? = nil) async -> LoginCheck {
        let r = await loginStatus()
        guard r.verdict != .ok, isLoggedIn else { return r }
        onPhase?("正在续 115 登录态…")
        // keepAlive 内部已经问过 115 一次，它给的结论就是最新的，
        // 不再补一遍请求——这一趟多问一次就是十秒，预算吃不住。
        if let renewed = await keepAlive(force: true) { return renewed }
        return await loginStatus(fresh: true)
    }

    // MARK: - 请求头 / 115 风控（WAF）

    /// 115 的接口前面挂着一层风控。它不只看 cookie，还看这趟请求像不像浏览器发出来的：
    /// 少了 Sec-Fetch-* / sec-ch-ua / Accept-Language 这一套，就判成「自动程序」，
    /// 直接回 405，包体里写着 `waf_agent_protection_triggered`。
    /// 这里把桌面 Chrome 那一套补齐，UA 仍用登录那一刻的身份，别让 115 当成另一台设备。
    static func applyBrowserHeaders(_ req: inout URLRequest, cookie: String?, ua: String) {
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        req.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        req.setValue("https://115.com/", forHTTPHeaderField: "Referer")
        req.setValue("https://115.com", forHTTPHeaderField: "Origin")
        req.setValue("same-site", forHTTPHeaderField: "Sec-Fetch-Site")
        req.setValue("cors", forHTTPHeaderField: "Sec-Fetch-Mode")
        req.setValue("empty", forHTTPHeaderField: "Sec-Fetch-Dest")
        req.setValue("?1", forHTTPHeaderField: "Sec-Fetch-User")
        req.setValue("1", forHTTPHeaderField: "Upgrade-Insecure-Requests")
        req.setValue("\"Google Chrome\";v=\"131\", \"Chromium\";v=\"131\", \"Not_A Brand\";v=\"24\"",
                     forHTTPHeaderField: "sec-ch-ua")
        req.setValue("?0", forHTTPHeaderField: "sec-ch-ua-mobile")
        req.setValue("\"macOS\"", forHTTPHeaderField: "sec-ch-ua-platform")
        if let cookie, !cookie.isEmpty { req.setValue(cookie, forHTTPHeaderField: "Cookie") }
        // 跟别人一样：核哪份就只发哪份，别让系统仓库里的旧身份混进 Cookie 头
        req.httpShouldHandleCookies = false
    }

    /// 这一趟回包是不是被 115 的风控挡了。
    ///
    /// 它挡人有两种脸：一种是一页 HTML（阿里的错误页），一种是 JSON
    /// `{"status":405,"code":"REQUEST_BLOCKED","error":"waf_agent_protection_triggered"}`。
    /// 后者偶尔还会带着 chunked 的长度前缀一起过来，所以按关键词认，不按 JSON 结构认。
    static func isWAFBlock(code: Int, data: Data) -> Bool {
        let head = String(decoding: data.prefix(4096), as: UTF8.self).lowercased()
        for k in ["waf_agent_protection", "request_blocked", "automated agent", "errors.aliyun.com"]
        where head.contains(k) { return true }
        // 我们只发 GET。403/405/406/412/418/429 这几种在这个接口上只可能是「被拦」，
        // 不可能是我们方法写错了——一律当风控处理，别当成普通错误接着重打。
        return [403, 405, 406, 412, 418, 429].contains(code)
    }

    private static let wafUntilKey = "nv.115.wafUntil"
    private static let wafHitsKey = "nv.115.wafHits"
    private static let wafHitsAtKey = "nv.115.wafHitsAt"

    /// 冷却还剩多少秒（0 = 没在冷却）
    static var wafRemaining: TimeInterval {
        let t = UserDefaults.standard.double(forKey: wafUntilKey)
        guard t > 0 else { return 0 }
        return max(0, t - Date().timeIntervalSince1970)
    }

    /// 被拦一次：记一笔，歇一段时间。短时间里连着被拦就一次比一次歇得久。
    /// 返回这次要歇多少秒。
    @discardableResult
    static func noteWAFBlock() -> TimeInterval {
        let last = UserDefaults.standard.double(forKey: wafHitsAtKey)
        var hits = UserDefaults.standard.integer(forKey: wafHitsKey)
        if last > 0, Date().timeIntervalSince1970 - last < 1800 {
            hits += 1                       // 半小时内又挨一次：加罚
        } else {
            hits = 1                        // 隔得久了，从头算
        }
        UserDefaults.standard.set(hits, forKey: wafHitsKey)
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: wafHitsAtKey)
        let wait: TimeInterval = hits <= 1 ? 300 : (hits == 2 ? 900 : 1800)
        UserDefaults.standard.set(Date().timeIntervalSince1970 + wait, forKey: wafUntilKey)
        return wait
    }

    /// 这一趟通了：把加罚计数清零，下次再挨拦只歇 5 分钟
    static func clearWAFPenalty() {
        guard UserDefaults.standard.integer(forKey: wafHitsKey) > 0 else { return }
        UserDefaults.standard.removeObject(forKey: wafHitsKey)
        UserDefaults.standard.removeObject(forKey: wafHitsAtKey)
        UserDefaults.standard.removeObject(forKey: wafUntilKey)
    }

    /// 用户自己动手了（换了网络 / 点了重试）：把这个冷却作废，让他试这一下
    static func clearWAFCooling() {
        UserDefaults.standard.removeObject(forKey: wafUntilKey)
    }

    /// 冷却里还剩几分钟（向上取整，最少 1）
    static var wafRemainingMinutes: Int {
        let s = wafRemaining
        guard s > 0 else { return 0 }
        return max(1, Int((s / 60).rounded(.up)))
    }

    private func request(_ url: URL, query: [String: String] = [:]) throws -> URLRequest {
        guard let cookie = savedCookie, !cookie.isEmpty else { throw Cloud115Error.notLoggedIn }
        var items = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        // 115 这批接口（/files/video、/files/download）要 user_id：只带 cookie
        // 会回「登录超时」或者一张 403 空包，看着像登录失效，其实少一个参数。
        if !items.contains(where: { $0.name == "user_id" }),
           let uid = Cloud115Session.userID(from: cookie) {
            items.append(URLQueryItem(name: "user_id", value: uid))
        }
        var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        if !items.isEmpty { comps?.queryItems = items }
        guard let final = comps?.url else { throw Cloud115Error.badResponse("地址拼错了") }
        var req = URLRequest(url: final)
        Cloud115.applyBrowserHeaders(&req, cookie: cookie, ua: ua)
        // 跟 checkLogin 一样必须关掉：开着的话 URLSession 会把本机 cookie 仓库里
        // 那份旧身份（同 UID、不同 CID/SEID）并进 Cookie 头，115 看到两套身份，
        // 回的就是「登录超时」或 403 空包。核哪份就只发哪份。
        req.httpShouldHandleCookies = false
        return req
    }

    // MARK: - 列目录

    /// 列出某个目录下的视频。cid 传 "0" 就是根目录。会自动翻页。
    ///
    /// 不用你登录：先不带登录态试一次（公开分享 / 不设限的目录这么列得出来），
    /// 拿不到就用本机存的账号密码在后台自己登，登好了接着列。
    /// 全程不弹扫码页、不要你输密码。
    ///
    /// 顺序按**加入网盘的时间**倒序：最后加入的排最前。
    /// 115 的排序参数有时候不按它承诺的来（尤其「有码破解合集」这种转存目录），
    /// 所以接口给什么顺序都不管，本地拿到每个文件的加入时间戳自己排一遍。
    func listFolder(cid: String) async throws -> (folders: [CloudFile], files: [CloudFile]) {
        // ⓪ 冷却里就别发请求了：115 那层风控按次数加罚，越点越久。
        //    直接把「还剩几分钟」交给界面，让用户去换网络，别在这儿硬打。
        let left = Cloud115.wafRemaining
        if left > 0 { throw Cloud115Error.wafCooldown(Cloud115.wafRemainingMinutes) }

        // ① 免登录先试：本机没登录态时才走，有登录态直接用登录态（更全）
        if !isLoggedIn, let g = await guestListFolder(cid: cid) {
            return g
        }

        // ② 没有登录态就先静默登，不等用户动手
        guard await prepareCloud(reason: "列目录") else {
            throw Cloud115Error.autoLoginPending
        }

        do {
            return try await listFolderAuthed(cid: cid)
        } catch {
            // ③ 登录态过期这种：续一次再来，这一下常常就通了
            if let e = error as? Cloud115Error, e.isAuthIssue,
               await prepareCloud(wait: 8, reason: "续期") {
                return try await listFolderAuthed(cid: cid)
            }
            throw error
        }
    }

    private func listFolderAuthed(cid: String) async throws -> (folders: [CloudFile], files: [CloudFile]) {
        var folders: [CloudFile] = []
        var rows: [(file: CloudFile, ts: Int)] = []
        var offset = 0
        var guardCount = 0

        while guardCount < 12 {
            guardCount += 1
            let url = URL(string: "https://webapi.115.com/files")!
            let req = try request(url, query: [
                "aid": "1", "cid": cid, "o": "user_ptime", "asc": "0",
                "offset": String(offset), "show_dir": "1", "limit": "500",
                "snap": "0", "natsort": "1"
            ])
            let data: Data
            let resp: URLResponse
            do {
                (data, resp) = try await session.data(for: req)
            } catch {
                // 网络这一层出错也要说人话，别一路空手走到界面上变成「取不到目录」
                throw Cloud115Error.badResponse(Cloud115.humanError(error))
            }
            let httpCode = (resp as? HTTPURLResponse)?.statusCode ?? 0
            // 被 115 的风控挡了：记一笔、进冷却，界面上给出「换网络 / 等几分钟」两条路。
            // 绝不能当成普通网络错误在这儿继续翻页、更不该让上层自动重试——越打越久。
            if Cloud115.isWAFBlock(code: httpCode, data: data) {
                let wait = Cloud115.noteWAFBlock()
                throw Cloud115Error.wafBlocked(httpCode, max(1, Int((wait / 60).rounded(.up))))
            }
            guard
                let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else {
                // 回的不是 JSON：绝大多数是 115 拿一张网页挡了这次请求。
                // 把 HTTP 码和它回的那段原文一起交给上层，卡片上就能照实写。
                let say = Cloud115.notJSONMessage(code: httpCode, data: data)
                if Cloud115.isVerifyTalk(say) {
                    throw Cloud115Error.accountVerify(Cloud115.verifyMessage(Cloud115.htmlToText(data)))
                }
                throw Cloud115Error.badResponse(say)
            }

            if let state = root["state"] as? Bool, state == false {
                // 115 有时把中文写成 \uXXXX 转义：不解开的话，屏幕上是一串乱码，
                // 上层按「验证 / 异常」判也判不出来。
                var msg = Cloud115.plain((root["msg"] as? String) ?? (root["error"] as? String) ?? "")
                if msg.isEmpty { msg = Cloud115.errorText(data) }
                let say = msg.isEmpty ? "登录可能过期了" : msg
                // 它要验证的时候，别让上层当成「登录过期」去重扫一百次码
                if Cloud115.isVerifyTalk(say) {
                    throw Cloud115Error.accountVerify(Cloud115.verifyMessage(say))
                }
                throw Cloud115Error.badResponse(say)
            }

            let arr = (root["data"] as? [[String: Any]]) ?? []
            if arr.isEmpty { break }
            let total = (root["count"] as? Int) ?? arr.count
            var newFiles = 0

            for item in arr {
                let name = (item["n"] as? String) ?? ""
                if let fid = item["fid"] as? String, !fid.isEmpty {
                    let pc = (item["pc"] as? String) ?? ""
                    let size = Cloud115.sizeOf(item)
                    if Cloud115.isVideoName(name) || (item["class"] as? String) == "AVI" {
                        var f = CloudFile(pickcode: pc, name: name, size: size, isVideo: true)
                        f.folderID = (item["cid"] as? String) ?? cid
                        rows.append((f, Cloud115.joinTime(item)))
                        newFiles += 1
                    }
                } else if let sub = item["cid"] as? String, !sub.isEmpty {
                    folders.append(CloudFile(pickcode: sub, name: name, size: 0, isVideo: false))
                }
            }

            if offset + arr.count >= total { break }
            offset += arr.count
            if newFiles == 0 && folders.count > 0 && offset > 2000 { break }
            // 翻页之间留点人味：原来是固定 200ms，一个大目录十几页连着打完，
            // 每页 500 条，节奏跟机器刷接口一模一样——正好撞在 115 风控的判定上。
            // 现在每次随机歇 0.4~1.0 秒，慢一点，但不至于被当成自动程序。
            let gap = UInt64(Double.random(in: 0.40...1.00) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: gap)
        }

        // 有加入时间的按时间倒序；一条时间都拿不到（老接口不给这字段）就保留接口原样，
        // 反正那时接口自己就是按 user_ptime 倒序给的。
        let hasTime = rows.contains { $0.ts > 0 }
        let files: [CloudFile]
        if hasTime {
            files = rows.sorted { a, b in
                if a.ts != b.ts { return a.ts > b.ts }
                return a.file.name.localizedStandardCompare(b.file.name) == .orderedAscending
            }.map { $0.file }
        } else {
            files = rows.map { $0.file }
        }
        // 一路走到底没被拦：说明这条网络已经通了，把加罚计数清零
        Cloud115.clearWAFPenalty()
        return (folders, files)
    }

    /// 一条文件在 115 里「加入网盘」的时间（unix 秒）。
    /// 115 的 upt 是加入时间，t 是最后修改时间——优先 upt，拿不到再退到 t。
    static func joinTime(_ item: [String: Any]) -> Int {
        if let v = item["upt"] as? Int, v > 0 { return v }
        if let v = item["upt"] as? String, let n = Int(v), n > 0 { return n }
        if let v = item["pt"] as? Int, v > 0 { return v }
        if let t = item["t"] as? String, !t.isEmpty {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = TimeZone(identifier: "Asia/Shanghai")
            for fmt in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm"] {
                f.dateFormat = fmt
                if let d = f.date(from: t) { return Int(d.timeIntervalSince1970) }
            }
        }
        return 0
    }

    /// 被拆成几段上传的视频：`01.ts`、`02.ts`、`01 + 02.ts`、`cd1.ts`、`part2.mkv` 这类。
    ///
    /// 一个文件夹里放着一部片被切成的几段，每段当成一条视频入库，片库里就多出一排
    /// 名字叫「01.ts / 02.ts」的假片——用户那边的原话是「从 01.ts 往后都不是这个
    /// 文件夹里的东西了」。真正的片名里一定带点有意义的词，纯卷标不算片子。
    static func isFragmentName(_ name: String) -> Bool {
        guard let dot = name.lastIndex(of: ".") else {
            // 没有扩展名（老库里存的是清过扩展名的标题）也照下面这套认
            return isFragmentStem(name, tsFamily: false)
        }
        let ext = String(name[name.index(after: dot)...]).lowercased()
        let stem = String(name[..<dot])
        let tsFamily = ["ts", "m2ts", "mts"].contains(ext)
        return isFragmentStem(stem, tsFamily: tsFamily)
    }

    /// 卷标本体：只留字母数字之后判断
    private static func isFragmentStem(_ stem: String, tsFamily: Bool) -> Bool {
        let squash = stem.lowercased().filter { $0.isLetter || $0.isNumber }
        guard !squash.isEmpty else { return false }
        let allDigits = squash.allSatisfy { $0.isNumber }
        // TS 流被切开的分段：名字里只有数字（`01`、`0102`、`1-2`）
        if tsFamily, allDigits { return true }
        // 任何扩展名的纯数字短名（`01.mp4` / `02.mkv`）：1~3 位才认，
        // 别把「2012」这种片名当成分段
        if allDigits, squash.count <= 3 { return true }
        // `cd1` / `part2` / `disc1` / `d1` 这种卷标，只在 TS 流上认
        if tsFamily {
            for pre in ["cd", "part", "pt", "disc", "disk", "d"] {
                guard squash.hasPrefix(pre) else { continue }
                let rest = squash.dropFirst(pre.count)
                if !rest.isEmpty, rest.count <= 2, rest.allSatisfy({ $0.isNumber }) {
                    return true
                }
            }
        }
        return false
    }

    static func isVideoName(_ name: String) -> Bool {
        let exts = ["mp4", "mkv", "ts", "mov", "avi", "m2ts", "wmv", "flv", "rmvb", "m4v", "mpg", "mpeg"]
        guard let dot = name.lastIndex(of: ".") else { return false }
        let ext = name[name.index(after: dot)...].lowercased()
        return exts.contains(ext)
    }

    // MARK: - 同目录字幕

    static let subtitleExts = ["srt", "ass", "ssa", "vtt", "sub", "idx"]

    static func isSubtitleName(_ name: String) -> Bool {
        guard let dot = name.lastIndex(of: ".") else { return false }
        let ext = name[name.index(after: dot)...].lowercased()
        return subtitleExts.contains(ext)
    }

    /// 列一个目录里的字幕文件（不翻太多页，字幕一般和视频在同一个文件夹里）
    func listSubtitles(cid: String) async throws -> [CloudFile] {
        guard !cid.isEmpty else { return [] }
        // 列字幕同样不用用户登录：没有登录态就用已存账号在后台登
        if !isLoggedIn { _ = await prepareCloud(wait: 8, reason: "列字幕") }
        let url = URL(string: "https://webapi.115.com/files")!
        let req = try request(url, query: [
            "aid": "1", "cid": cid, "o": "user_ptime", "asc": "0",
            "offset": "0", "show_dir": "0", "limit": "500",
            "snap": "0", "natsort": "1"
        ])
        let (data, _) = try await session.data(for: req)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        if let state = root["state"] as? Bool, state == false { return [] }
        let arr = (root["data"] as? [[String: Any]]) ?? []
        var out: [CloudFile] = []
        for item in arr {
            let name = (item["n"] as? String) ?? ""
            guard Cloud115.isSubtitleName(name) else { continue }
            let pc = (item["pc"] as? String) ?? ""
            guard !pc.isEmpty else { continue }
            let size = Cloud115.sizeOf(item)
            var f = CloudFile(pickcode: pc, name: name, size: size, isVideo: false)
            f.folderID = cid
            out.append(f)
        }
        return out
    }

    // MARK: - 文件 id → pickcode（cid 那个坑）

    /// 115 有两套 id，混用必死：
    /// - `cid`：文件、目录都有的数字 id；**云下载任务做完给的就是它**
    /// - `pickcode`：一串字母数字，取流 / 直链 / 转码清单**只认它**
    ///
    /// 把 cid 当 pickcode 去问 115，回的是 404「不是视频文件」；
    /// 而在客户端上一个卡片只要有 id 就会显示，于是表现成
    /// 「离线明明完成了、卡片也在，点开就是播不了」。
    static func looksLikePickcode(_ raw: String) -> Bool {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count >= 10, t.count <= 40 else { return false }
        guard t.rangeOfCharacter(from: .letters) != nil else { return false }   // 纯数字 = cid
        return t.allSatisfy { $0.isLetter || $0.isNumber }
    }

    /// 纯数字（cid / 任务号）
    static func isNumericID(_ raw: String) -> Bool {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.count <= 24 else { return false }
        return t.allSatisfy { $0.isNumber }
    }

    /// 片名归一化：只留字母数字，用来比「这条文件是不是那部片」
    static func matchKey(_ s: String) -> String {
        s.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// 这个 pickcode 在 115 里是不是一个真能取到数据的视频文件。
    ///
    /// 判据不能只看 `video_url`：磁力刚离线完的 4K 往往还没转码，
    /// 那时 `video_url` 是空的、`origin_file_url` 有值，照样能播。
    func videoReady(pickcode: String) async -> Bool {
        let pc = pickcode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pc.isEmpty, let url = URL(string: "https://webapi.115.com/files/video"),
              var req = try? request(url, query: ["pickcode": pc]) else { return false }
        req.timeoutInterval = 10
        guard let (data, _) = try? await session.data(for: req),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        if let st = root["state"] as? Bool, st == false {
            let msg = Cloud115.plain((root["error"] as? String) ?? (root["msg"] as? String) ?? "")
            // 这条 id 根本不对 → 假
            if msg.contains("不存在") || msg.contains("已删除") || msg.contains("没有找到") { return false }
            // 掉登录 / 要验证：这是号的事，不是 id 的事，别把卡片判死
            return true
        }
        let d = (root["data"] as? [String: Any]) ?? root
        func s(_ k: String) -> String {
            if let v = d[k] as? String { return v }
            if let v = d[k] as? Int { return String(v) }
            return ""
        }
        if !s("video_url").isEmpty || !s("origin_file_url").isEmpty { return true }
        if let list = d["definition_list"] as? [[String: Any]], !list.isEmpty { return true }
        if s("file_status") == "1" { return true }          // 转码中：文件是真在的
        return !s("file_name").isEmpty || !s("n").isEmpty
    }

    /// 这个 pickcode 在 115 里**还有没有**。
    ///
    /// 跟 `videoReady` 的区别是要点：那个是「能不能播」，网络一断、登录一掉它都会给 false，
    /// 拿它去判断「用户是不是在网盘里把片删了」就会误杀 —— 断一次网，一整屏卡片全被判成没下过。
    /// 这里只有 115 **亲口说**「不存在 / 已删除 / 没有找到」才返回 false；
    /// 返回 nil 表示「问不出来」，调用方不许据此改任何状态。
    func filePresence(pickcode: String) async -> Bool? {
        let pc = pickcode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pc.isEmpty, let url = URL(string: "https://webapi.115.com/files/video"),
              var req = try? request(url, query: ["pickcode": pc]) else { return nil }
        req.timeoutInterval = 10
        guard let (data, _) = try? await session.data(for: req),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let st = root["state"] as? Bool, st == false {
            let msg = Cloud115.plain((root["error"] as? String) ?? (root["msg"] as? String) ?? "")
            if msg.contains("不存在") || msg.contains("已删除") || msg.contains("没有找到") { return false }
            // 掉登录、要验证、接口抽风：都不是「文件没了」，别判死
            return nil
        }
        return true
    }

    /// 用 get_info 问一句「这个 id 对应哪个 pickcode」。
    /// 115 的这个接口两种 id 都吃（`pickcode` / `file_id`），两种都试一遍。
    func fileInfoPickcode(id: String) async -> String? {
        guard let url = URL(string: "https://webapi.115.com/files/get_info") else { return nil }
        for key in ["pickcode", "file_id"] {
            guard var req = try? request(url, query: [key: id]) else { continue }
            req.timeoutInterval = 10
            guard let (data, _) = try? await session.data(for: req),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            if let st = root["state"] as? Bool, st == false { continue }
            let dicts: [[String: Any]] = {
                if let d = root["data"] as? [String: Any] { return [d] }
                if let a = root["data"] as? [[String: Any]] { return a }
                return [root]
            }()
            for d in dicts {
                for k in ["pc", "pickcode"] {
                    if let v = d[k] as? String, Cloud115.looksLikePickcode(v) { return v }
                }
            }
        }
        return nil
    }

    /// 把一个「可能是 cid、可能是任务号」的 id 解析成真 pickcode。
    ///
    /// 顺序：本来就是 pickcode → 问 get_info → 当目录翻出最大的视频 → 按片名在网盘里搜。
    /// 每一步都用 115 自己的回包判，不靠猜。
    func pickcode(from rawID: String, name: String = "", depth: Int = 0) async -> String? {
        let id = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, depth <= 2 else { return nil }

        if Cloud115.looksLikePickcode(id), await videoReady(pickcode: id) { return id }
        if let pc = await fileInfoPickcode(id: id), await videoReady(pickcode: pc) { return pc }
        // 只有纯数字才当 cid 翻目录：别的 id 拿去列目录会落到根目录，一翻就挂错片
        if Cloud115.isNumericID(id),
           let pc = await biggestVideo(inCid: id, depth: depth, hint: name) {
            return pc
        }
        if let pc = await searchPickcode(name: name) { return pc }
        return nil
    }

    /// 翻一个目录，找出这部片对应的视频文件 pickcode。
    /// `hint` 是片名：给了片名就必须对得上，对不上宁可返回 nil 也不乱挂别的片。
    private func biggestVideo(inCid cid: String, depth: Int, hint: String) async -> String? {
        guard depth <= 2, Cloud115.isNumericID(cid) else { return nil }
        guard let res = try? await listFolder(cid: cid) else { return nil }
        let folders = res.folders
        // 分段文件（`01.ts` 那一排）不参与「挑这部片的主文件」：
        // 挑了它,一部片就只播开头那几十秒
        let videos = res.files.filter {
            $0.isVideo && !$0.pickcode.isEmpty && !Cloud115.isFragmentName($0.name)
        }
        if !videos.isEmpty {
            let key = Cloud115.matchKey(hint)
            if key.count >= 8 {
                for v in videos.sorted(by: { $0.size > $1.size }) {
                    let n = Cloud115.matchKey(v.name)
                    guard n.count >= 6 else { continue }
                    if n.contains(String(key.prefix(20))) || key.contains(String(n.prefix(20))) {
                        return v.pickcode
                    }
                }
                // 名字对不上：这个目录不是这部片（比如任务号被当成 cid 落到了根目录）
                return nil
            }
            return videos.max(by: { $0.size < $1.size })?.pickcode
        }
        for f in folders.prefix(8) {
            if let hit = await biggestVideo(inCid: f.pickcode, depth: depth + 1, hint: hint) {
                return hit
            }
        }
        return nil
    }

    /// 按片名在网盘里搜出真文件。云下载完成后文件被挪到保存目录、
    /// 任务那个 id 列不出来时，靠这条兜住。
    func searchPickcode(name: String) async -> String? {
        let key = Cloud115.matchKey(name)
        guard key.count >= 8 else { return nil }
        let words = name.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init).filter { $0.count >= 4 }
        var keys: [String] = []
        if words.count >= 4 { keys.append(words.prefix(4).joined(separator: " ")) }
        if words.count >= 3 { keys.append(words.prefix(3).joined(separator: " ")) }
        keys.append(String(key.prefix(14)))
        for k in keys {
            guard let files = try? await searchFiles(keyword: k, limit: 60) else { continue }
            for f in files where f.isVideo {
                let n = Cloud115.matchKey(f.name)
                guard n.count >= 10 else { continue }
                if n.contains(String(key.prefix(20))) || key.contains(String(n.prefix(20))) {
                    return f.pickcode
                }
            }
        }
        return nil
    }

    /// 取任意文件的原始地址（字幕文件用这个，不是视频的播放清单）
    func rawFileURL(pickcode: String) async -> URL? {
        if !isLoggedIn { _ = await prepareCloud(wait: 6, reason: "取字幕") }
        guard let cookie = savedCookie, !cookie.isEmpty else { return nil }
        return try? await directDownloadURL(pickcode: pickcode, cookie: cookie)
    }

    /// 下载一个非视频文件到内存
    func downloadRaw(pickcode: String) async -> Data? {
        guard let u = await rawFileURL(pickcode: pickcode) else { return nil }
        var req = URLRequest(url: u)
        req.timeoutInterval = 25
        Cloud115.applyBrowserHeaders(&req, cookie: savedCookie, ua: ua)
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              data.count > 20 else { return nil }
        return data
    }

    // MARK: - 单个文件的真名

    /// 只问「这个 pickcode 的文件叫什么名字」，不解直链、不下载。
    /// 比对同一部片要靠文件真名（站上的片名是加工过的），所以这一步单拎出来。
    /// 拿不到就返回 nil，上层退回站上的名字，不影响播放。
    func fileName(pickcode: String) async -> String? {
        let pc = pickcode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pc.isEmpty else { return nil }
        if !isLoggedIn { _ = await prepareCloud(wait: 8, reason: "读文件名") }
        guard let url = URL(string: "https://webapi.115.com/files/get_info") else { return nil }
        guard let req = try? request(url, query: ["pickcode": pc]) else { return nil }
        guard let (data, resp) = try? await session.data(for: req) else { return nil }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if Cloud115.isWAFBlock(code: code, data: data) {
            _ = Cloud115.noteWAFBlock()
            return nil
        }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return Cloud115.fileNameInInfo(root)
    }

    /// 各种返回形态里把文件名挖出来：data 是字典、是数组、或者干脆平铺在根上
    static func fileNameInInfo(_ root: [String: Any]) -> String? {
        func pick(_ d: [String: Any]) -> String? {
            for k in ["n", "file_name", "fname", "name"] {
                if let v = d[k] as? String {
                    let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !t.isEmpty { return t }
                }
            }
            return nil
        }
        if let d = root["data"] as? [String: Any] {
            if let n = pick(d) { return n }
            // 有的版本套一层 {data:{list:[...]}}
            if let list = d["list"] as? [[String: Any]] {
                for one in list { if let n = pick(one) { return n } }
            }
        }
        if let a = root["data"] as? [[String: Any]] {
            for one in a { if let n = pick(one) { return n } }
        }
        return pick(root)
    }

    // MARK: - 文件夹

    /// 在网盘的某个目录下按名字找一个文件夹，没有就当场建一个。
    /// 8 大厂新片要统一丢进「2026欧美TVB4K合集」这种目录里，就靠它。
    /// 返回的 cid 空 = 没成，`note` 照实说原因（建不出也不影响片本身，调用方会退回原目录）。
    func folder(named name: String, parent: String = "0") async -> (cid: String, created: Bool, note: String) {
        let target = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return ("", false, "文件夹名是空的") }
        if !isLoggedIn { _ = await prepareCloud(wait: 12, reason: "建文件夹") }
        guard let cookie = savedCookie, !cookie.isEmpty else {
            return ("", false, "115 还没登录")
        }
        // ① 先找：根目录那层不会太多，列一次就够
        let hits = await findFolders(parent: parent, name: target)
        if !hits.isEmpty {
            // 115 允许同名文件夹。以前撞上第二个同名空壳就会出大事：
            // 片被挪进 A，你在网盘里打开的是 B（空的），看着像「片全没了」。
            // 所以同名有多个时，挑里面东西最多的那个。
            if hits.count == 1 { return (hits[0], false, "网盘里已经有这个文件夹了") }
            var best = hits[0], bestCount = -1
            for c in hits {
                let n = await rawItems(cid: c, maxPages: 1).count
                if n > bestCount { bestCount = n; best = c }
            }
            return (best, false, "网盘里有 \(hits.count) 个同名文件夹，用的是存了 \(max(0, bestCount)) 项的那个")
        }
        // ② 没有就建
        if let made = await createFolder(name: target, parent: parent, cookie: cookie) {
            return (made, true, "已经在网盘根目录建好了")
        }
        // ③ 建完再列一次兜底确认（有的版本只回 state:true，不给 cid）
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        if let hit = await findFolders(parent: parent, name: target).first {
            return (hit, true, "建好了")
        }
        return ("", false, "115 没接这个新建请求（可能被风控挡了，过一会儿再试）")
    }

    /// 网盘根上叫这个名字的文件夹有几个（同名文件夹排查用）
    func sameNameFolders(named name: String) async -> [String] {
        await findFolders(parent: "0", name: name)
    }

    /// 在某个目录下按名字找文件夹，返回所有同名文件夹的 cid（目录的 pickcode 就是 cid）。
    private func findFolders(parent: String, name: String) async -> [String] {
        guard let res = try? await listFolder(cid: parent) else { return [] }
        let want = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var out: [String] = []
        for f in res.folders {
            let have = f.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if have == want, !f.pickcode.isEmpty { out.append(f.pickcode) }
        }
        return out
    }

    /// 真的去建。两种参数写法都试一遍（115 这套接口在网页版/APP 版上字段名不一样）。
    private func createFolder(name: String, parent: String, cookie: String) async -> String? {
        let uid = Cloud115Session.userID(from: cookie) ?? ""
        var bodies: [[String: String]] = [
            ["pid": parent, "cname": name, "aid": "1"],
            ["pid": parent, "file_name": name, "aid": "1"]
        ]
        for i in bodies.indices where !uid.isEmpty { bodies[i]["user_id"] = uid }

        for body in bodies {
            guard let url = URL(string: "https://webapi.115.com/files/add") else { continue }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.httpBody = body.map { k, v in k + "=" + Self.formEsc(v) }.joined(separator: "&").data(using: .utf8)
            req.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
            req.setValue("https://115.com/?ct=file&ac=add", forHTTPHeaderField: "Referer")
            Cloud115.applyBrowserHeaders(&req, cookie: cookie, ua: ua)
            req.timeoutInterval = 20
            guard let (data, _) = try? await session.data(for: req) else { continue }
            if let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let c = root["cid"] { let v = "\(c)"; if v != "0", !v.isEmpty { return v } }
                if let d = root["data"] as? [String: Any], let c = d["cid"] {
                    let v = "\(c)"; if v != "0", !v.isEmpty { return v }
                }
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        return nil
    }

    /// 表单值转义（中文名必须编码，不然 115 建成一串乱码）
    static func formEsc(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    // MARK: - 挪文件（把已有的片整理进某个目录）

    /// 按关键字搜网盘，返回 (fid, 文件名)。移动文件要用 fid，光有 pickcode 挪不了。
    func fileIDs(matching keyword: String) async -> [(fid: String, name: String, parent: String)] {
        let kw = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !kw.isEmpty else { return [] }
        if !isLoggedIn { _ = await prepareCloud(wait: 10, reason: "搜网盘") }
        guard let url = URL(string: "https://webapi.115.com/files/search"),
              let req = try? request(url, query: [
                "aid": "1", "cid": "0", "search_value": kw,
                "offset": "0", "limit": "30",
                "show_dir": "0", "format": "json", "natsort": "1"
              ]) else { return [] }
        guard let (data, _) = try? await session.data(for: req),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        var arr: [[String: Any]] = []
        if let a = root["data"] as? [[String: Any]] { arr = a }
        else if let d = root["data"] as? [String: Any] {
            arr = (d["data"] as? [[String: Any]]) ?? (d["list"] as? [[String: Any]]) ?? []
        }
        var out: [(fid: String, name: String, parent: String)] = []
        for item in arr {
            guard let fid = item["fid"] as? String, !fid.isEmpty else { continue }
            let name = (item["n"] as? String) ?? ""
            guard !name.isEmpty else { continue }
            let parent = (item["cid"] as? String) ?? ""
            out.append((fid: fid, name: name, parent: parent))
        }
        return out
    }

    /// 把一批文件挪到目标目录。返回挪成功几个 + 一句人话。
    func move(fids: [String], to cid: String) async -> (ok: Int, note: String) {
        guard !fids.isEmpty else { return (0, "没有要挪的文件") }
        guard !cid.isEmpty, cid != "0" else { return (0, "目标目录还不知道是哪个") }
        guard let cookie = savedCookie, !cookie.isEmpty else { return (0, "115 还没登录") }
        var ok = 0
        var note = ""
        var i = 0
        while i < fids.count {
            let batch = Array(fids[i..<min(i + 20, fids.count)])
            var parts = ["pid=" + Self.formEsc(cid), "aid=1"]
            for (n, f) in batch.enumerated() { parts.append("fid[" + String(n) + "]=" + Self.formEsc(f)) }
            guard let url = URL(string: "https://webapi.115.com/files/move") else { break }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.httpBody = parts.joined(separator: "&").data(using: .utf8)
            req.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
            req.setValue("https://115.com/?ct=file", forHTTPHeaderField: "Referer")
            Cloud115.applyBrowserHeaders(&req, cookie: cookie, ua: ua)
            req.timeoutInterval = 20
            if let (data, _) = try? await session.data(for: req),
               let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let st = root["state"] as? Bool, st {
                    ok += batch.count
                } else {
                    note = (root["msg"] as? String) ?? (root["error"] as? String) ?? "115 没接这个移动请求"
                }
            } else {
                note = "115 没回话"
            }
            i += 20
            try? await Task.sleep(nanoseconds: 700_000_000)
        }
        return (ok, note)
    }

    /// 文件名比对用的规整：小写、只留字母数字。
    static func landKey(_ name: String) -> String {
        name.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// 拿去 115 搜索的关键词：整条片名太长，取前 20 个字足够定位。
    static func searchKey(_ name: String) -> String {
        let t = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.count <= 20 ? t : String(t.prefix(20))
    }

    /// 目录里所有视频的文件名（规整过，用来核「到底挪进去没有」）
    func videoNameSet(cid: String) async -> Set<String> {
        let items = await rawItems(cid: cid, maxPages: 3)
        return Set(items.filter { !$0.isFolder && Cloud115.isVideoName($0.name) }
                        .map { Self.landKey($0.name) })
    }

    /// 挪完必须核一遍：这些文件名真的出现在目标目录里了吗？
    ///
    /// 只信 115 的 `state:true` 会出事——它偶尔回「成功」，文件却没落在 pid 指定的目录
    /// （跑到网盘根上去了）。结果就是：源文件夹里视频没了 → 我们把空壳删了 →
    /// 你打开合集是空的，片其实躺在根目录。所以这里按名字核，没到位的全盘搜回来再挪一次。
    func ensureLanded(names: [String], in cid: String) async -> (landed: Int, missing: [String]) {
        let wanted = names.filter { !$0.isEmpty }
        guard !wanted.isEmpty, !cid.isEmpty, cid != "0" else { return (0, wanted) }
        var have = await videoNameSet(cid: cid)
        var missing = wanted.filter { !have.contains(Self.landKey($0)) }
        var landed = wanted.count - missing.count
        guard !missing.isEmpty else { return (landed, []) }

        try? await Task.sleep(nanoseconds: 800_000_000)
        for name in missing.prefix(3) {
            let key = Self.landKey(name)
            let found = await fileIDs(matching: Self.searchKey(name))
            var fids = found.filter { Self.landKey($0.name) == key }.map { $0.fid }
            if fids.isEmpty {
                fids = found.filter { Self.landKey($0.name).contains(String(key.prefix(18))) }.map { $0.fid }
            }
            guard !fids.isEmpty else { continue }
            _ = await move(fids: fids, to: cid)
            try? await Task.sleep(nanoseconds: 700_000_000)
        }
        have = await videoNameSet(cid: cid)
        missing = missing.filter { !have.contains(Self.landKey($0)) }
        landed = wanted.count - missing.count
        return (landed, missing)
    }

    /// 删一批东西（文件或文件夹都行）。115 删文件夹是连里面的东西一起删的，
    /// 所以调它之前一定要先把要留的东西挪出去。
    func deleteItems(fids: [String], parent: String) async -> (ok: Int, note: String) {
        guard !fids.isEmpty else { return (0, "没有要删的") }
        guard let cookie = savedCookie, !cookie.isEmpty else { return (0, "115 还没登录") }
        var ok = 0
        var note = ""
        var i = 0
        while i < fids.count {
            let batch = Array(fids[i..<min(i + 20, fids.count)])
            var parts = ["pid=" + Self.formEsc(parent)]
            for (n, f) in batch.enumerated() { parts.append("fid[" + String(n) + "]=" + Self.formEsc(f)) }
            guard let url = URL(string: "https://webapi.115.com/files/delete") else { break }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.httpBody = parts.joined(separator: "&").data(using: .utf8)
            req.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
            req.setValue("https://115.com/?ct=file", forHTTPHeaderField: "Referer")
            Cloud115.applyBrowserHeaders(&req, cookie: cookie, ua: ua)
            req.timeoutInterval = 20
            if let (data, _) = try? await session.data(for: req),
               let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let st = root["state"] as? Bool, st {
                    ok += batch.count
                } else {
                    note = (root["msg"] as? String) ?? (root["error"] as? String) ?? "115 没接这个删除请求"
                }
            } else {
                note = "115 没回话"
            }
            i += 20
            try? await Task.sleep(nanoseconds: 700_000_000)
        }
        return (ok, note)
    }

    /// 目录里的原始条目：视频、说明 txt、样图、子文件夹全都在。
    /// `listFolder` 只回视频，清理用不上，得走这一份。
    func rawItems(cid: String, maxPages: Int = 4) async -> [(fid: String, isFolder: Bool, name: String)] {
        guard !cid.isEmpty else { return [] }
        if !isLoggedIn { _ = await prepareCloud(wait: 8, reason: "看目录里有什么") }
        var out: [(fid: String, isFolder: Bool, name: String)] = []
        var seen = Set<String>()
        var offset = 0
        var page = 0
        while page < maxPages {
            page += 1
            guard let url = URL(string: "https://webapi.115.com/files"),
                  let req = try? request(url, query: [
                    "aid": "1", "cid": cid, "offset": String(offset), "show_dir": "1",
                    "limit": "200", "snap": "0", "natsort": "1"
                  ]) else { break }
            guard let (data, _) = try? await session.data(for: req),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { break }
            let arr = (root["data"] as? [[String: Any]]) ?? []
            if arr.isEmpty { break }
            for item in arr {
                let name = (item["n"] as? String) ?? ""
                if let fid = item["fid"] as? String, !fid.isEmpty {
                    guard !seen.contains(fid) else { continue }
                    seen.insert(fid)
                    out.append((fid, false, name))
                } else if let sub = item["cid"] as? String, !sub.isEmpty {
                    guard !seen.contains(sub) else { continue }
                    seen.insert(sub)
                    out.append((sub, true, name))
                }
            }
            let total = (root["count"] as? Int) ?? arr.count
            if offset + arr.count >= total { break }
            offset += arr.count
            try? await Task.sleep(nanoseconds: 600_000_000)
        }
        return out
    }

    /// 这个文件是不是「跟磁力一起来的杂项」：说明 txt、nfo、样图、网址快捷方式这类。
    /// 字幕不算杂项，留着有用。
    static func isJunkName(_ name: String) -> Bool {
        let low = name.lowercased()
        let keep = [".srt", ".ass", ".ssa", ".vtt", ".sub", ".idx"]
        if keep.contains(where: { low.hasSuffix($0) }) { return false }
        if isVideoName(name) { return false }
        let junk = [".txt", ".nfo", ".sfv", ".md5", ".url", ".lnk", ".torrent", ".exe",
                    ".jpg", ".jpeg", ".png", ".gif", ".webp", ".bmp", ".db", ".ds_store",
                    ".htm", ".html", ".xml", ".json", ".!ut", ".parts"]
        if junk.contains(where: { low.hasSuffix($0) }) { return true }
        // 没有后缀的小文件（很多种子里的说明就是纯文本没后缀）也当杂项
        return !low.contains(".")
    }

    /// 把「一部片一个子文件夹 + 里头皮套说明文件」拍平，让这个目录里只剩视频。
    /// 只动传进来的这一个目录（cid）里的东西，别处一律不碰。
    ///
    /// 两步：① 子文件夹里的视频挪到目录根 → 整个子文件夹删掉（连带里面的说明/样图）；
    /// ② 目录根上散着的说明文件删掉。挪不动的、还有视频没挪走的文件夹，照实报，不硬删。
    func flattenToVideos(cid: String, maxFolders: Int = 8)
        async -> (videos: Int, removedFolders: Int, removedFiles: Int, note: String) {
        guard !cid.isEmpty, cid != "0" else { return (0, 0, 0, "还不知道是哪个文件夹") }
        guard savedCookie != nil else { return (0, 0, 0, "115 还没登录") }
        var videos = 0, folders = 0, files = 0
        var note = ""
        let top = await rawItems(cid: cid)
        var left = max(1, maxFolders)
        for f in top where f.isFolder {
            guard left > 0 else { note = note.isEmpty ? "这次先清这么多，剩下的下次接着清" : note; break }
            left -= 1
            let inside = await rawItems(cid: f.fid)
            // 里面还套着文件夹的不碰：那种结构看不准，宁可留着让人自己看一眼
            if inside.contains(where: { $0.isFolder }) { continue }
            let vids = inside.filter { !$0.isFolder && Self.isVideoName($0.name) }
            if !vids.isEmpty {
                _ = await move(fids: vids.map { $0.fid }, to: cid)
                // 挪完当场核：真有这些视频出现在目标目录里才算数。
                // 115 偶尔回「成功」却把文件丢到别处，信回执就会把带片的文件夹删掉。
                let check = await ensureLanded(names: vids.map { $0.name }, in: cid)
                videos += check.landed
                if !check.missing.isEmpty {
                    if note.isEmpty {
                        let one = String(check.missing[0].prefix(26))
                        note = "有 \(check.missing.count) 个视频没进到目标文件夹（\(one)…），这层先不删，片不会被带走"
                    }
                    continue   // 没到位就别删文件夹
                }
            }
            // 挪完再核一遍：里面只要还剩视频，这个文件夹就不删
            let again = await rawItems(cid: f.fid)
            if again.contains(where: { !$0.isFolder && Self.isVideoName($0.name) }) { continue }
            let d = await deleteItems(fids: [f.fid], parent: cid)
            if d.ok > 0 {
                folders += 1
                files += again.count
            } else if note.isEmpty {
                note = d.note
            }
            try? await Task.sleep(nanoseconds: 700_000_000)
        }
        // 根上散着的说明文件
        let top2 = await rawItems(cid: cid)
        let junk = top2.filter { !$0.isFolder && Self.isJunkName($0.name) }.map { $0.fid }
        if !junk.isEmpty {
            let d = await deleteItems(fids: junk, parent: cid)
            files += d.ok
            if d.ok < junk.count, note.isEmpty { note = d.note }
        }
        return (videos, folders, files, note)
    }

    // MARK: - 全盘搜索

    /// 用 115 自己的搜索接口按目录名搜**文件夹**（全盘，cid 传 "0"）。
    ///
    /// 为什么需要它：周更落地目录（`2026欧美TVB4K合集`）和她的文件夹
    /// （`Sophia Locke`）以前只靠「根目录 + 往下翻一层」认，被挪进更深的
    /// 合集大类里就永远认不到，界面只能写「没找到那个文件夹」。
    /// 整盘遍历太贵（115 按请求次数抽风控），搜索一次就能定位，稳得多。
    ///
    /// 返回的 `pickcode` 存的是目录的 cid，跟 `listFolder` 那边一致。
    func searchFolders(keyword: String, limit: Int = 40) async throws -> [CloudFile] {
        let kw = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !kw.isEmpty else { return [] }
        if !isLoggedIn { _ = await prepareCloud(wait: 10, reason: "搜网盘目录") }
        var out: [CloudFile] = []
        var seen = Set<String>()
        var offset = 0
        var pageCount = 0

        while pageCount < 2 {
            pageCount += 1
            let url = URL(string: "https://webapi.115.com/files/search")!
            let req = try request(url, query: [
                "aid": "1", "cid": "0", "search_value": kw,
                "offset": String(offset), "limit": "60",
                "show_dir": "1", "format": "json", "natsort": "1"
            ])
            let (data, _) = try await session.data(for: req)
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw Cloud115Error.badResponse("115 返回看不懂")
            }
            if let state = root["state"] as? Bool, state == false {
                let msg = (root["msg"] as? String) ?? (root["error"] as? String) ?? "登录可能过期了"
                throw Cloud115Error.badResponse(msg)
            }
            var arr: [[String: Any]] = []
            if let a = root["data"] as? [[String: Any]] {
                arr = a
            } else if let d = root["data"] as? [String: Any] {
                arr = (d["data"] as? [[String: Any]]) ?? (d["list"] as? [[String: Any]]) ?? []
            }
            if arr.isEmpty { break }

            for item in arr {
                // 文件带 fid / pc；目录只有 cid。靠这个区分，别把文件当成目录去列
                guard item["fid"] == nil, item["pc"] == nil,
                      let cid = item["cid"] as? String,
                      !cid.isEmpty, cid != "0" else { continue }
                let name = (item["n"] as? String) ?? ""
                guard !name.isEmpty, !seen.contains(cid) else { continue }
                seen.insert(cid)
                out.append(CloudFile(pickcode: cid, name: name, size: 0, isVideo: false))
                if out.count >= limit { break }
            }

            let total = (root["count"] as? Int) ?? arr.count
            if out.count >= limit || offset + arr.count >= total { break }
            offset += arr.count
            try? await Task.sleep(nanoseconds: 350_000_000)
        }
        return out
    }

    /// 用 115 自己的搜索接口按文件名搜（cid 传 "0" 就是全盘）。
    /// 只翻两页、每页之间停一下，不把号试进风控。
    func searchFiles(keyword: String, limit: Int = 150) async throws -> [CloudFile] {
        let kw = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !kw.isEmpty else { return [] }
        // 搜网盘也不用用户登录：没有登录态就用已存账号在后台登
        if !isLoggedIn { _ = await prepareCloud(wait: 10, reason: "搜网盘") }
        var out: [CloudFile] = []
        var seen = Set<String>()
        var offset = 0
        var pageCount = 0

        while pageCount < 3 {
            pageCount += 1
            let url = URL(string: "https://webapi.115.com/files/search")!
            let req = try request(url, query: [
                "aid": "1", "cid": "0", "search_value": kw,
                "offset": String(offset), "limit": "60",
                "show_dir": "0", "format": "json", "natsort": "1"
            ])
            let (data, _) = try await session.data(for: req)
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw Cloud115Error.badResponse("115 返回看不懂")
            }
            if let state = root["state"] as? Bool, state == false {
                let msg = (root["msg"] as? String) ?? (root["error"] as? String) ?? "登录可能过期了"
                throw Cloud115Error.badResponse(msg)
            }

            // 有的版本 data 是数组，有的套一层 {data:[...]/list:[...]}
            var arr: [[String: Any]] = []
            if let a = root["data"] as? [[String: Any]] {
                arr = a
            } else if let d = root["data"] as? [String: Any] {
                arr = (d["data"] as? [[String: Any]]) ?? (d["list"] as? [[String: Any]]) ?? []
            }
            if arr.isEmpty { break }

            for item in arr {
                guard let fid = item["fid"] as? String, !fid.isEmpty else { continue }
                let name = (item["n"] as? String) ?? ""
                guard Cloud115.isVideoName(name) || (item["class"] as? String) == "AVI" else { continue }
                let pc = (item["pc"] as? String) ?? ""
                guard !pc.isEmpty, !seen.contains(pc) else { continue }
                seen.insert(pc)
                let size = Cloud115.sizeOf(item)
                var f = CloudFile(pickcode: pc, name: name, size: size, isVideo: true)
                // 搜索回来的条目带父目录 cid：同目录找字幕、判断它在哪堆里都要用
                f.folderID = (item["cid"] as? String) ?? ""
                out.append(f)
                if out.count >= limit { break }
            }

            let total = (root["count"] as? Int) ?? arr.count
            if out.count >= limit || offset + arr.count >= total { break }
            offset += arr.count
            try? await Task.sleep(nanoseconds: 350_000_000)
        }
        return out
    }

    // MARK: - 免登录（游客态）

    /// 免登录模式：直链和浏览器播都不再把「登录」当成能不能用的前提。
    ///
    /// 打开时（默认就开着）两条路的顺序都是：**先不带登录态试一次**，
    /// 通了就直接播，一个 115 cookie 都不碰；不通才用本机存着的那份登录态。
    /// 关掉就恢复成老路子：必须先登录才会去取流。
    var guestFirst: Bool {
        get {
            let d = UserDefaults.standard
            if d.object(forKey: "nv.115.guestFirst") == nil { return true }
            return d.bool(forKey: "nv.115.guestFirst")
        }
        set { UserDefaults.standard.set(newValue, forKey: "nv.115.guestFirst") }
    }

    // MARK: - 网盘这类接口的「不用你登录」准备

    /// 列目录 / 搜文件 / 列字幕 / 取视频信息 / 挂载目录，动手前统一过这里。
    ///
    /// 顺序是固定的，全程不弹任何界面、不要用户点一下：
    /// 1. 本机有登录态 → 直接用（顺手等一下它从恢复里落定）
    /// 2. 没有 → 拿本机存的账号密码在后台静默登，等它登上来
    /// 3. 等不到 → 返回 false，上层给「重试」；绝不把人推去扫码或输密码
    ///
    /// 以前这几个接口是「没登录态就直接抛错」，所以挂载页一进去就写「还没登录」，
    /// 明明包里存着账号也不用。这里就是补上这一层。
    @discardableResult
    func prepareCloud(wait: TimeInterval = 14, reason: String = "网盘") async -> Bool {
        // 有登录态、而且 115 没说它不行 → 直接干。
        // 115 已经明说失效（sessionSuspect）时不能算「已登录」，得重新登一次，
        // 不然挂载 / 列目录拿到的是份死 cookie，列不出来还以为是别的毛病。
        if isLoggedIn, !Cloud115AutoLogin.shared.sessionSuspect { return true }

        // 保险箱里有一份但还没落定（刚启动、刚从备份恢复）：先等它，别当成没登录。
        // 115 已经判过它不行的（suspect）就别等了——那份是死的，等也等不活。
        if savedCookie != nil, !Cloud115AutoLogin.shared.sessionSuspect {
            if await readyCookie(wait: 2) != nil { return true }
        }

        let auto = Cloud115AutoLogin.shared
        guard auto.enabled, Cloud115Account.shared.hasSaved else { return isLoggedIn }

        // 只有「登录着、而且 115 没说它不行」才算就绪
        func usable() -> Bool { isLoggedIn && !auto.sessionSuspect }

        if !auto.running {
            await MainActor.run { auto.start(reason: reason) }
            // 没跑起来（冷却中 / 刚失败过）：别在这儿干等到超时，把原因留给界面说
            if !auto.running { return usable() }
        }

        let deadline = Date().addingTimeInterval(wait)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 500 * 1_000_000)
            if usable() { return true }
            if !auto.running {
                // 这一轮刚收尾：给它一点时间把登录态写进保险箱
                try? await Task.sleep(nanoseconds: 600 * 1_000_000)
                return usable()
            }
        }
        return usable()
    }

    /// 游客态列目录：公开分享 / 不设限的那些目录，不登录也能列出来。
    ///
    /// 115 对私有目录会回 state=false 或者干脆回个空壳，这两种都当「免登录拿不到」，
    /// 上层接着走登录态那条路——不是报错，是不作声地换一条。
    func guestListFolder(cid: String) async -> (folders: [CloudFile], files: [CloudFile])? {
        guard guestFirst else { return nil }
        guard var comps = URLComponents(string: "https://webapi.115.com/files") else { return nil }
        comps.queryItems = [
            URLQueryItem(name: "aid", value: "1"),
            URLQueryItem(name: "cid", value: cid),
            URLQueryItem(name: "o", value: "user_ptime"),
            URLQueryItem(name: "asc", value: "0"),
            URLQueryItem(name: "offset", value: "0"),
            URLQueryItem(name: "show_dir", value: "1"),
            URLQueryItem(name: "limit", value: "500"),
            URLQueryItem(name: "snap", value: "0"),
            URLQueryItem(name: "natsort", value: "1")
        ]
        guard let url = comps.url else { return nil }
        var req = URLRequest(url: url)
        Cloud115.applyBrowserHeaders(&req, cookie: nil, ua: Cloud115.desktopUA)
        req.timeoutInterval = 6

        guard let (data, resp) = try? await guestSession.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        if let state = root["state"] as? Bool, state == false { return nil }
        if let errno = root["errno"] as? Int, errno != 0 { return nil }

        let arr = (root["data"] as? [[String: Any]]) ?? []
        // 游客态拿到空列表多半是被降级成了登录页的壳，不能当成「这个目录是空的」
        guard !arr.isEmpty else { return nil }

        var folders: [CloudFile] = []
        var files: [CloudFile] = []
        for item in arr {
            let name = (item["n"] as? String) ?? ""
            if let fid = item["fid"] as? String, !fid.isEmpty {
                let pc = (item["pc"] as? String) ?? ""
                let size = Cloud115.sizeOf(item)
                if Cloud115.isVideoName(name) || (item["class"] as? String) == "AVI" {
                    var f = CloudFile(pickcode: pc, name: name, size: size, isVideo: true)
                    f.folderID = (item["cid"] as? String) ?? cid
                    files.append(f)
                }
            } else if let sub = item["cid"] as? String, !sub.isEmpty {
                folders.append(CloudFile(pickcode: sub, name: name, size: 0, isVideo: false))
            }
        }
        if folders.isEmpty && files.isEmpty { return nil }
        return (folders, files)
    }

    /// 游客态取一条能播的地址：不带任何 115 cookie，只带 UA / Referer。
    ///
    /// 115 对自己网盘里的私有文件是要登录态的，这条链真正吃的是「不设限」那批：
    /// 公开分享出来的、后台已经放开的、以及签名本身不校验身份的文件。
    /// 通就返回地址并记进播放缓存；不通返回 nil，让上层老实走登录态那条。
    func guestStream(pickcode: String, onPhase: ((String) -> Void)? = nil) async -> URL? {
        let pc = pickcode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pc.isEmpty, let hls = Cloud115.hlsURL(pickcode: pc) else { return nil }
        onPhase?("免登录先试这条…")
        if await guestProbe(hls) {
            remember(pc, hls)
            return hls
        }
        // 清单不行，再问一次官方直链：不带 cookie 去问，不给就是不给
        onPhase?("免登录再试官方直链…")
        if let u = await guestDirect(pickcode: pc), await guestProbe(u) {
            remember(pc, u)
            return u
        }
        return nil
    }

    /// 游客态问一次官方直链接口（不带 cookie）
    private func guestDirect(pickcode: String) async -> URL? {
        guard var comps = URLComponents(string: "https://webapi.115.com/files/download") else { return nil }
        comps.queryItems = [URLQueryItem(name: "pickcode", value: pickcode)]
        guard let url = comps.url else { return nil }
        var req = URLRequest(url: url)
        Cloud115.applyBrowserHeaders(&req, cookie: nil, ua: Cloud115.desktopUA)
        req.timeoutInterval = 5
        guard let (data, resp) = try? await guestSession.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let nested = root["url"] as? [String: Any],
           let s = nested["url"] as? String, let u = URL(string: s) { return u }
        if let s = root["file_url"] as? String, let u = URL(string: s) { return u }
        if let s = root["origin_file_url"] as? String, let u = URL(string: s) { return u }
        return nil
    }

    /// 游客态探一下这个地址到底给不给流：真给清单 / 视频才算通。
    /// 115 对没权限的请求会回 200 但内容是登录页，所以光看状态码不够。
    private func guestProbe(_ url: URL) async -> Bool {
        var req = URLRequest(url: url)
        Cloud115.applyBrowserHeaders(&req, cookie: nil, ua: Cloud115.desktopUA)
        req.setValue("bytes=0-2047", forHTTPHeaderField: "Range")
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        req.timeoutInterval = 5
        guard let (data, resp) = try? await guestSession.data(for: req),
              let http = resp as? HTTPURLResponse else { return false }
        guard http.statusCode == 200 || http.statusCode == 206 else { return false }
        let head = String(data: data.prefix(64), encoding: .utf8) ?? ""
        if head.contains("#EXTM3U") { return true }
        let mime = (http.mimeType ?? "").lowercased()
        if mime.contains("mpegurl") || mime.contains("mp4") { return true }
        // 直链常回 octet-stream：再看一眼前几个字节像不像媒体（mp4 的 ftyp / ts 的 0x47）
        if mime.contains("octet-stream"), let first = data.first {
            if first == 0x47 { return true }
            if data.count >= 8, String(data: data.prefix(8), encoding: .ascii)?.contains("ftyp") == true { return true }
        }
        return false
    }

    // MARK: - 取播放地址

    /// 115 视频的播放清单地址：pickcode 直接拼，不用再问接口要
    static func hlsURL(pickcode: String) -> URL? {
        let pc = pickcode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pc.isEmpty else { return nil }
        return URL(string: "https://115.com/api/video/m3u8/\(pc).m3u8")
    }

    /// 这条片 115 现在到底有没有可播的清单（转码好了没）。
    ///
    /// 115 的网页播放那条路只认它自己的转码清单：磁力转 115 离线刚下完的 4K 原档，
    /// 115 要过一阵才转码，这期间 m3u8 是空的 / 404。以前不问一声就开网页播，
    /// 结果就是一整张黑屏外加一句提示，白等二十秒。
    /// 这里先问一句：清单里真的有分片，才值得开那一页。
    func hasPlayableHLS(pickcode: String) async -> Bool {
        let pc = pickcode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pc.isEmpty, guestFirst || isLoggedIn || Cloud115Account.shared.hasSaved else { return true }
        // 登录态过期这种：续一次再问，别因为一次过期就把整条路判死
        if !isLoggedIn { _ = await prepareCloud(wait: 6, reason: "查转码清单") }
        guard let url = Cloud115.hlsURL(pickcode: pc) else { return true }
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        Cloud115.applyBrowserHeaders(&req, cookie: savedCookie,
                                     ua: isLoggedIn ? Cloud115.shared.loginUA : Cloud115.desktopUA)
        guard let (data, resp) = try? await session.data(for: req) else { return true }
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) { return false }
        guard !data.isEmpty, data.count < 200_000 else { return data.count > 0 }
        let text = String(data: data, encoding: .utf8) ?? ""
        return text.contains("#EXTM3U")
    }

    /// 115 的「网页播放页」已经下线了：`?ct=file&ac=play` 这类老地址现在会被直接
    /// 跳回官网首页（115 改版成新网页），所以在 App 里嵌它只会看到一张 115 的报错页。
    /// 兜底改成：在 115 的域名下用原生 HLS 播官方播放清单，由系统播放器自己去拉
    /// 清单和分片（4K 走硬解），cookie / UA 跟扫码登录那份完全一致。
    static func hlsPageHTML(pickcode: String, title: String = "",
                            subtitleCuesJSON: String = "[]", startAt: Double = 0,
                            guest: Bool = false, tip: String = "",
                            altSrc: String = "") -> String {
        let pc = pickcode.trimmingCharacters(in: .whitespacesAndNewlines)
        let src = "https://115.com/api/video/m3u8/\(pc).m3u8"
        // 第二条地址：115 的原档 MP4 直链。4K 刚离线完常常还没转码，
        // 转码清单 `.m3u8` 一律 403 空包，但原档那个文件已经能下了。
        // 这一页先试清单，清单不行就换这条，两条都由内核自己去取
        // （内核是浏览器的网络栈，115 的网关认它；App 自己的请求它回 403 空包）。
        let alt = altSrc.trimmingCharacters(in: .whitespacesAndNewlines)
        // 这一页先拿哪条起播：有原档直链就先用原档（同一个 115 文件的直链，
        // 浏览器这条栈能取，起画面也快）；没有才用转码清单。
        let primKind = alt.isEmpty ? "清单" : "原档"
        let altJS = alt
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "")
        let safeTitle = title
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        // 这一页自己的兜底提示：欧美区不再说「换 missav」——那片源上没有欧美片，
        // 说了也是骗人。上层不传就用默认那句。
        let tipText = tip.isEmpty ? "这条 115 流没接住，正在换下一条路接着播…" : tip
        let tipHTML = tipText
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        return """
        <!DOCTYPE html><html><head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no">
        <style>
          html,body{margin:0;padding:0;background:#000;height:100%;overflow:hidden;}
          #v{display:block;width:100vw;height:100vh;background:#000;object-fit:contain;}
          #tip{position:fixed;left:0;right:0;bottom:26px;text-align:center;color:#C9A227;
               font:13px -apple-system,sans-serif;line-height:1.6;padding:0 24px;display:none;}
          #name{position:fixed;left:0;right:0;top:14px;text-align:center;color:#fff;opacity:.55;
                font:11px -apple-system,sans-serif;padding:0 30px;}
          #sub{position:fixed;left:0;right:0;bottom:8%;text-align:center;pointer-events:none;
               font:600 clamp(16px,3.3vmin,34px)/1.45 -apple-system,"PingFang SC","Hiragino Sans GB",sans-serif;
               color:#fff;letter-spacing:.4px;white-space:pre-line;padding:0 6%;
               text-shadow:0 0 8px #000,0 0 3px #000,0 2px 5px #000;display:none;}
          #suboff{position:fixed;right:16px;bottom:16px;color:#C9A227;background:rgba(0,0,0,.55);
                  border-radius:14px;padding:6px 11px;font:11px -apple-system,sans-serif;display:none;}
        </style></head><body>
        <div id="name">\(safeTitle)</div>
        <!-- 这里故意不写 controls：iOS 上它会在画面底部拉出系统自己那条控件条，
             跟我们叠在上面的那条进度条是两层，拖起来点不准。控件全部由 App 那一条接管。 -->
        <video id="v" playsinline webkit-playsinline autoplay preload="auto"
               src="\(alt.isEmpty ? src : alt)"></video>
        <div id="sub"></div>
        <div id="suboff">字幕：无</div>
        <div id="tip">\(tipHTML)</div>
        <script>
          var v=document.getElementById('v'), tip=document.getElementById('tip');
          // 这一页是不是按游客身份开的（不带 115 登录态）
          var GUEST = \(guest ? "true" : "false");
          function whyFail(code){
            if (GUEST) {
              return '115 这部没对外开放（免登录播不了，错误码 ' + code + '）';
            }
            return '115 这条流取不到（错误码 ' + code + '）';
          }
          // 一页只汇报一次：报完上层就往下走（115 这级算走完，接 missav），
          // 不再把「去 115 App 里搜」这种死路留给你自己折腾
          var reported = false;
          function notify(why){
            if (reported) { return; }
            reported = true;
            try {
              if (window.webkit && window.webkit.messageHandlers
                  && window.webkit.messageHandlers.nv115fail) {
                window.webkit.messageHandlers.nv115fail.postMessage(String(why || ''));
              }
            } catch (e) {}
          }
          function bad(why){ tip.style.display='block'; notify(why); }
          var played = false;
          // 115 的边缘节点 / 风控偶发掐断一次：先别急着判死，加个时间戳绕缓存重拉一次，
          // 常常这一次就通了。真不通才往上汇报，交给下一级。
          var SRC = "\(src)", ALT = "\(altJS)", tries = 0, altTried = false;
          // 这一页先拿哪条起播：有原档直链就先用原档。
          // 转码清单要等 115 那边转完码，4K 新片常常是 403 空包；
          // 原档是同一个文件的直链，浏览器这条栈能取，起来就是原画、还快。
          var PRIM = "\(primKind)";
          // 现在这条地址是「转码清单」还是「原档 MP4」：诊断面板要能说清是哪条在放
          var srcKind = PRIM;
          window.__nvSrcKind = srcKind;
          // 这一页自己也能去 115 要一条原档地址。
          //
          // 为什么非要在页面里要：App 自己的请求（含本机中转）被 115 的网关回
          // 403 空包，所以原生那边常常拿不到 originURL，altSrc 是空的；
          // 可同一份登录态交给浏览器这条栈，`webapi.115.com/files/video`
          // 一般就正常回 JSON。4K 刚离线完还没转码时，转码清单 403、原档能放，
          // 这条 fetch 就是唯一能拿到那条原档的入口。
          var PC = "\(pc)";
          var ORIGIN = ALT, originPending = false;
          var lastDiag = '';
          function diag(m){
            var s = String(m || '');
            if (s === lastDiag) { return; }
            lastDiag = s;
            try {
              if (window.webkit && window.webkit.messageHandlers
                  && window.webkit.messageHandlers.nv115diag) {
                window.webkit.messageHandlers.nv115diag.postMessage(s);
              }
            } catch (e) {}
          }
          function pickOrigin(j){
            if (!j) { return ''; }
            var d = j.data || {};
            var u = d.url || (d.video && d.video.url) || (d.file && d.file.url) || '';
            if (typeof u !== 'string') { return ''; }
            return /^https?:/i.test(u) ? u : '';
          }
          function tryOrigin(){
            if (played) { return; }
            originPending = true;
            try {
              fetch('https://webapi.115.com/files/video?pickcode=' + encodeURIComponent(PC),
                    { method: 'GET', credentials: 'include',
                      headers: { 'Accept': 'application/json' } })
                .then(function(r){ diag('原档接口 HTTP ' + r.status); return r.text(); })
                .then(function(t){
                  var j = null;
                  try { j = JSON.parse(t); } catch (e) { return; }
                  if (j && j.state === false) {
                    diag('原档接口拒了 code ' + (j.code || j.errno || 0));
                    return;
                  }
                  var u = pickOrigin(j);
                  if (!u) { return; }
                  ORIGIN = u;
                  diag('原档地址到手');
                  // 清单还没起画面：直接换原档，别让人对着黑屏等
                  if (!played && v.readyState < 1) { playSrc(ORIGIN, '原档'); }
                })
                .catch(function(){ diag('原档接口请求失败'); })
                .finally(function(){ originPending = false; });
            } catch (e) {}
          }
          function playSrc(u, kind){
            srcKind = kind || '清单';
            window.__nvSrcKind = srcKind;
            v.src = u;
            v.load();
            var pp = v.play(); if (pp && pp.catch) { pp.catch(function(){}); }
          }
          // 换地址的顺序：115 的转码清单 -> 115 的原档 MP4（页内取到的优先）-> 清单带时间戳再拉一次。
          function retry(){
            // 主用原档：先退到 115 的转码清单，再带时间戳重拉一次
            if (PRIM === '原档') {
              if (!altTried) { altTried = true; playSrc(SRC, '清单'); return true; }
              if (tries >= 1) { return false; }
              tries++;
              playSrc(SRC + (SRC.indexOf('?') >= 0 ? '&' : '?') + 't=' + Date.now(), '清单');
              return true;
            }
            if (!altTried && (ORIGIN || ALT)) { altTried = true; playSrc(ORIGIN || ALT, '原档'); return true; }
            if (tries >= 1) { return false; }
            tries++;
            playSrc(SRC + (SRC.indexOf('?') >= 0 ? '&' : '?') + 't=' + Date.now(), '清单');
            return true;
          }
          v.addEventListener('timeupdate', function(){ if (v.currentTime > 3) { played = true; } });
          // 真出画面了才报这一句：诊断面板里「页内」那一段就能分清
          // 「地址拿到了」和「画面真起来了」——以前只有前一句，看着像卡住。
          v.addEventListener('playing', function(){
            var w = v.videoWidth || 0, h = v.videoHeight || 0;
            diag('起画面 · ' + srcKind + (w ? ' · ' + w + 'x' + h : ''));
          });
          // 给外面查一眼现在这一页到底什么状态（有没有帧、分辨率多少、放的是哪条）
          window.__nvState = function(){
            return [v.readyState || 0, v.videoWidth || 0, v.videoHeight || 0, srcKind];
          };
          // 游客态先探一下：115 直接回 401/403 就别等黑屏二十秒，立刻把原因报上去
          if (GUEST) {
            try {
              fetch(SRC, {method:'GET', credentials:'omit', headers:{'Range':'bytes=0-1023'}})
                .then(function(r){
                  if (r.status === 401 || r.status === 403) {
                    bad('115 这部要登录才给流（免登录播不了）');
                  }
                }).catch(function(){});
            } catch (e) {}
          }
          v.addEventListener('error', function(){
            var code = v.error ? v.error.code : 0;
            if (code === 1) { return; }          // 自己取消的那次不算
            diag('播放错误 code ' + code);
            if (!played) {
              if (retry()) { return; }
              // 清单 403 会立刻报错，可页内那条原档请求可能还没回来。
              // 这时候判死就等于「明明能放，却在地址到手前半秒放弃了」——
              // 等它一会儿，到手了就拿原档再试一次。
              if (originPending) {
                setTimeout(function(){
                  if (played) { return; }
                  if (retry()) { return; }
                  bad(whyFail(code));
                }, 1800);
                return;
              }
              bad(whyFail(code));
              return;
            }
            // 已经在看、播到一半断的：给六秒自己缓一下，缓不过来才换源，
            // 别为一次网络抖动把你从片子里踢出去
            setTimeout(function(){ if (v.readyState < 2) { bad('115 这条流播到一半断了'); } }, 6000);
          });
          v.addEventListener('stalled', function(){
            setTimeout(function(){ if (v.readyState < 2) { bad('115 这条流卡住不动'); } }, 12000);
          });
          // 二十秒还没起画面、也没有任何元数据：先自重试一次，还不行就是真不通
          function watchdog(){
            if (v.readyState >= 1) { return; }
            if (retry()) { setTimeout(watchdog, 18000); return; }
            bad(GUEST ? '115 这部要登录才给流（免登录播不了）' : '115 这条流一直没起来');
          }
          setTimeout(tryOrigin, 200);
          setTimeout(tryOrigin, 4500);   // 第一次被风控抽一下的：过几秒再要一次
          setTimeout(watchdog, 26000);
          var p=v.play(); if(p&&p.catch){ p.catch(function(){}); }
          var START = \(String(format: "%.2f", startAt));
          v.addEventListener('loadedmetadata', function(){
            if (START > 1 && Math.abs(v.currentTime - START) > 2) { v.currentTime = START; }
          });

          // 控件全部交给 App 那一条：页内不再有系统控件条（两层进度条就是它叠出来的）。
          // 拖进度、暂停 / 继续，都从原生这边调进来。
          window.__nvSeek = function(t){
            try {
              var d = (v.duration && isFinite(v.duration)) ? v.duration : 1e9;
              var x = Math.max(0, Math.min(d - 0.2, Number(t) || 0));
              v.currentTime = x;
            } catch (e) {}
          };
          window.__nvPlayPause = function(){
            try {
              if (v.paused) {
                var p = v.play(); if (p && p.catch) { p.catch(function(){}); }
              } else {
                v.pause();
              }
            } catch (e) {}
          };
          // 单点画面：回上层，让 App 那条控制条出 / 收。页面自己不弹任何控件。
          document.addEventListener('click', function(){
            try {
              if (window.webkit && window.webkit.messageHandlers
                  && window.webkit.messageHandlers.nv115tap) {
                window.webkit.messageHandlers.nv115tap.postMessage('tap');
              }
            } catch (e) {}
          }, true);

          // 字幕轨：开播前就塞进来，跟视频时间轴对上直接画
          var CUES = \(subtitleCuesJSON);
          var subBox = document.getElementById('sub'), off = document.getElementById('suboff'), lastIdx = -2;
          function findCue(t){
            var lo = 0, hi = CUES.length - 1;
            while (lo <= hi) {
              var mid = (lo + hi) >> 1, c = CUES[mid];
              if (t < c.s) { hi = mid - 1; }
              else if (t > c.e) { lo = mid + 1; }
              else { return mid; }
            }
            return -1;
          }
          function tick(){
            if (!CUES.length) { return; }
            var idx = findCue(v.currentTime);
            if (idx === lastIdx) { return; }
            lastIdx = idx;
            if (idx >= 0) {
              subBox.textContent = CUES[idx].t;
              subBox.style.display = 'block';
            } else {
              subBox.style.display = 'none';
            }
          }
          if (!CUES.length) {
            off.style.display = 'block';
            setTimeout(function(){ off.style.display = 'none'; }, 4000);
          } else {
            setInterval(tick, 120);
            tick();
          }
        </script>
        </body></html>
        """
    }

    /// 把本地存着的登录态拆成键值对，用来灌回 WKWebView 的 cookie 仓库。
    /// 已经是清洗 + 压过预算的（核心四项在前），不会把网页的请求头顶爆。
    func cookiePairs() -> [(String, String)] {
        guard let raw = savedCookie else { return [] }
        return Cloud115Session.sanitize(Cloud115Session.parse(raw))
    }

    /// 灌进播放页的那一份，预算比接口请求更紧。
    ///
    /// 网页不只是「带」cookie，115 页面自己还会往同一个仓库里种回一堆
    /// （语言、埋点、A/B 标记）。留给它们的余量得有，所以这边只放 1200 字节：
    /// 核心四项照留，其余能塞就塞，塞不下就算——多一个埋点换不回一次 400。
    func webCookiePairs(budget: Int = 1200) -> [(String, String)] {
        guard let raw = savedCookie else { return [] }
        var out: [(String, String)] = []
        var used = 0
        for (k, v) in Cloud115Session.sanitize(Cloud115Session.parse(raw)) {
            let cost = k.utf8.count + v.utf8.count + 2
            let essential = Cloud115Session.essentialKeys.contains(k)
            if !essential, used + cost > budget { continue }
            out.append((k, v))
            used += cost
        }
        return out
    }

    /// 拿 115 的视频播放地址。
    /// 115 的视频流本身就是一条固定的 m3u8（靠登录态鉴权），不需要先调接口换签名；
    /// 所以这里直接拼地址 → 验一下能不能拉 → 不行再退回官方直链。
    ///
    /// 这一版加了两件事：
    /// ① 整条链给 14 秒总预算。以前登录校验、接口取址、清单探测、分片探测一个个超时往上叠，
    ///    115 一慢就得挂着转两分多钟，屏幕上只有那个圈——现在到点就明说慢，交给备用源。
    /// ② 每一步往外报一句「现在在干嘛」，播放页照着显示，不用再猜是不是卡死了。
    func playURL(pickcode: String,
                 skipCache: Bool = false,
                 onPhase: ((String) -> Void)? = nil) async throws -> URL {
        let outcome = await withTaskGroup(of: PlayOutcome.self) { group -> PlayOutcome in
            group.addTask {
                do {
                    return .url(try await self.playURLCore(pickcode: pickcode,
                                                          skipCache: skipCache,
                                                          onPhase: onPhase))
                } catch {
                    return .failure(error)
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 14 * 1_000_000_000)
                return .slow
            }
            let first = await group.next() ?? .slow
            group.cancelAll()
            return first
        }
        switch outcome {
        case .url(let u):     return try await relayedOrThrow(u)
        case .failure(let e): throw e
        case .slow:
            onPhase?("115 这边迟迟没回音")
            throw Cloud115Error.timedOut
        }
    }

    /// 要一条**不走本机中转**的地址：中转这条路自己出问题时用（会退回直连）
    func directPlayURL(pickcode: String) async throws -> URL {
        try await playURLCore(pickcode: pickcode, skipCache: true, onPhase: nil)
    }

    // MARK: - 「听声音」专用的轻码流

    /// 语音识别只要声音，不要那张 4K 画面。
    ///
    /// 115 的 4K 是把画面和声音切在同一批分片里的：抽 18 秒音轨，实际得把 18 秒的
    /// 4K 画面一起下下来（几十兆）。于是每听一段要半分钟，听的速度永远追不上播放，
    /// 屏上就一句中文也出不来——这不是识别坏了，是根本来不及。
    ///
    /// 这里单独去要一条低码流（480P / 720P），分片小十几倍，抽音轨一两秒的事。
    /// 播放照旧走 4K，这条只喂给识别，画面质量一点不受影响。
    private var speechURLCache: [String: (u: URL, at: Date)] = [:]

    /// 抽音轨这条路连着不通时，把缓存的轻码流地址全清掉：
    /// 下次重新向 115 要一条，别死抱着同一条（同一条地址上的坏分片还是坏的）
    func forgetSpeechStreams() {
        cacheLock.lock()
        speechURLCache.removeAll()
        cacheLock.unlock()
    }

    /// 交给精译的那条地址：**必须是本机中转地址**。
    ///
    /// 这一层是 195 版留下的坑：画面那条在 195 已经全部换成中转，抽音轨这条
    /// 却还是把 115 的裸签名地址直接塞给内核。内核的 http-header-fields 按逗号切分，
    /// UA 里那个 `(KHTML, like Gecko)` 一带上去就被切坏，115 那头看到的不是签清单的人，
    /// 清单 200、分片一律 403 —— 抽 45 秒一个字节都解不出来，界面就是
    /// 「精译 · 抽音轨这条路卡住了 · 20 秒后接着听这一段」，而且会一直循环。
    ///
    /// 中转带着原封不动的 UA / Cookie 去取清单和分片，115 看到的是同一个人，
    /// 这条路才真的通。
    func speechStreamURL(pickcode: String) async -> URL? {
        await speechStreamURLDetail(pickcode: pickcode).url
    }

    /// 同一条轻码流，外加一份「断在哪一步」的记录。
    ///
    /// 截帧那一格以前只会报「失败 N」，三种完全不同的毛病混成一个数字：
    /// 没登录态 / 115 没回视频信息 / 探针全被拒 / 中转没起来 / 系统解不出画面。
    /// 现在把原因一路带回去，自检里直接能看出该修哪一条。
    func speechStreamURLDetail(pickcode: String) async -> (url: URL?, trace: String) {
        var notes: [String] = []
        guard let raw = await speechRawStreamURL(pickcode: pickcode, trace: { notes.append($0) }) else {
            return (nil, notes.isEmpty ? "115 没回可用清单" : notes.joined(separator: " · "))
        }
        if HLSRelay.wantsRelay(raw) {
            if let local = await HLSRelay.shared.playlistURL(upstream: raw) {
                notes.append("中转 \(HLSRelay.shared.statusLine)")
                return (local, notes.joined(separator: " · "))
            }
            notes.append("中转没起来")
        } else {
            notes.append("主机 \(raw.host ?? "?") 不在中转范围")
        }
        return (raw, notes.joined(separator: " · "))
    }

    private func speechRawStreamURL(pickcode: String,
                                    trace: ((String) -> Void)? = nil) async -> URL? {
        guard !pickcode.isEmpty else { return nil }
        cacheLock.lock()
        if let hit = speechURLCache[pickcode], Date().timeIntervalSince(hit.at) < 1800 {
            cacheLock.unlock()
            return hit.u
        }
        cacheLock.unlock()

        // 转码档可能一条都没给（刚离线完的 4K 原档），那种也要往下走，
        // 后面还有 115 自己的清单兜底
        guard let meta = await videoMeta(pickcode: pickcode) else {
            trace?("115 没回视频信息")
            return nil
        }
        if meta.flagged {
            trace?("115 要验证（\(meta.note.isEmpty ? "账号异常" : meta.note)）")
            return nil
        }
        guard let cookie = savedCookie, !cookie.isEmpty else {
            trace?("没有 115 登录态")
            return nil
        }

        // 低档优先：先 480，再 720、1080，最后才是不标码率的原档
        // （不标码率的那种往往就是原档，抽音轨一样慢，放到最后再试）
        func lightOrder(_ name: String) -> Int {
            switch Cloud115.defRank(name) {
            case 1: return 0   // 480
            case 2: return 1   // 720
            case 3: return 2   // 1080
            default: return 3  // 没标码率
            }
        }
        // 4K 排在最后当兜底：它慢，但至少是直连签名地址，比走本机中转去抽音轨快
        let ranked = meta.definitions
            .sorted { lightOrder($0.key) < lightOrder($1.key) }

        let started = Date()
        for (_, s) in ranked {
            if Date().timeIntervalSince(started) > 9 { break }
            guard let u = URL(string: s), u.scheme?.hasPrefix("http") == true else { continue }
            let p = await probePlaylist(u, cookie: cookie)
            if p.result == .ok {
                cacheLock.lock()
                speechURLCache[pickcode] = (u, Date())
                cacheLock.unlock()
                trace?("转码档 OK")
                return u
            }
            trace?("转码档探针：\(p.status == 0 ? "没回包" : "HTTP \(p.status)") \(p.note)")
        }
        // 连转码档都没给（常见于刚离线完的 4K 原档）：退到 115 自己的清单直连，
        // 这条不走本机中转，抽音轨总比从中转那头拖快
        if let h = Cloud115.hlsURL(pickcode: pickcode) {
            let p = await probePlaylist(h, cookie: cookie)
            if p.result == .ok {
                cacheLock.lock()
                speechURLCache[pickcode] = (h, Date())
                cacheLock.unlock()
                trace?("官方清单 OK")
                return h
            }
            trace?("官方清单探针：HTTP \(p.status) \(p.note)")
        } else {
            trace?("没有官方清单地址")
        }
        trace?("转码档 \(ranked.count) 条全没过")
        return nil
    }

    private enum PlayOutcome {
        case url(URL)
        case failure(Error)
        case slow
    }

    private func playURLCore(pickcode: String,
                             skipCache: Bool,
                             onPhase: ((String) -> Void)?) async throws -> URL {
        clearTrace()
        noteTrace("开始取流 · \(pickcode)")
        // ⓪ 免登录先试：这条不碰登录态，不设限的那批直接就能播。
        //    通了就返回，后面整套登录态校验一个都不跑（省时间，也不占 115 的登录）。
        //    单独给 6.5 秒预算：试不通就赶紧回到正常链路，别把整条取流的 14 秒吃掉。
        //    只在本机**没有**可用登录态时才先试这一条：有登录态就直接用登录态取，
        //    那才是「打开就能用」的正路；先拿游客身份试一遍纯属白等。
        //   115 已经明说这份登录态不行（suspect）时也先走这条：登录态是死的，
        //   拿它去取只会白等一趟，先把免登录能吃的那批吃下来。
        let sessionDead = Cloud115AutoLogin.shared.sessionSuspect
        if guestFirst, !isLoggedIn || sessionDead {
            let g: URL? = await withTaskGroup(of: URL?.self) { group -> URL? in
                group.addTask { await self.guestStream(pickcode: pickcode, onPhase: onPhase) }
                group.addTask {
                    try? await Task.sleep(nanoseconds: 6_500_000_000)
                    return nil
                }
                guard let picked = await group.next() else {
                    group.cancelAll()
                    return nil
                }
                group.cancelAll()
                return picked
            }
            if let g {
                onPhase?("免登录拿到流了")
                return g
            }
        }

        // 直链是登录态的产物：免登录没吃下来，就得有登录态才取得动。
        // 先等登录态就绪（后台的扫码恢复 / 自动重登可能正跑到一半）。
        if savedCookie == nil { onPhase?("免登录没通，正在等 115 登录态就绪…") }
        guard let cookie = await readyCookie(), !cookie.isEmpty else {
            throw guestFirst ? Cloud115Error.guestOnly : Cloud115Error.notLoggedIn
        }

        // 同一部片刚取过就直接复用，重复点开不再多问 115 一次（先看缓存，再决定要不要联网）
        cacheLock.lock()
        if !skipCache, let hit = playCache[pickcode], Date().timeIntervalSince(hit.at) < cacheLife {
            cacheLock.unlock()
            return hit.url
        }
        cacheLock.unlock()

        // 内部预算比外层略短：到点自己收手，把话说明白，别等外层来掐
        // 12.5 → 16：原档那条 4K 地址本身要两三秒才回包，以前卡着点收手，
        // 后面的官方直链和网页内核经常一秒都没分到，等于白排。
        let deadline = Date().addingTimeInterval(16)
        func outOfTime() -> Bool { Date() > deadline }
        // 网页那条兜底得先拉起一次 WKWebView（一两秒），再问一次接口，
        // 12.5 秒的原生预算根本不够。单独给它一段，别原生链跑完就把它一起掐了。
        let webDeadline = Date().addingTimeInterval(34)
        func webOutOfTime() -> Bool { Date() > webDeadline }

        // 这里不再「先问 115 一句我还算不算登录」再取流。
        // 本机登录态齐全就先去取：取得到就是能播，省掉一次往返；
        // 115 真不认，清单 / 直链那两步会直接回 401 / 403，到那时候再核、再续期，
        // 比开播前先押上最多十秒靠谱得多（user/info 抽一下风就被判成过期，
        // 以前就是这么把好好的登录态判死的）。真失败了下面会补一次核对。
        let login = LoginCheck(ok: true, message: "先按本机登录态取流", verdict: .unknown)

        // 0) 先问接口要播放信息：115 在 /files/video 里既给 video_url，
        //    也会把各档转码地址（definition_list）一起给出来。这些都是带签名的真地址，
        //    比硬拼的清单地址可靠得多，优先用它们。
        var meta: VideoMeta?
        if !outOfTime() {
            onPhase?("正在问 115 要播放地址…")
            meta = await videoMeta(pickcode: pickcode, fresh: true)
        }

        // 115 说这个号「账号异常」(code 911)：当场说清，别再往下探十几秒。
        // 以前不知道 911 这回事，一路探到清单全被拒，最后屏幕上只剩一句
        // 「115 这条没给流」，人只能干猜。
        if let meta, meta.flagged {
            throw Cloud115Error.accountVerify(Cloud115.verifyMessage(meta.note))
        }
        if let m = meta {
            let resText = m.res.isEmpty ? "未识别" : m.res
            noteTrace("115 口径：\(resText) · file_status \(m.status) · 转码档 \(m.definitions.count) 条 · 原档直链\(m.originURL.isEmpty ? "没有" : "有")")
            // 宽高都是 0、转码档一条没有、file_status 还是 0：这不是「取流方式不对」，
            // 是 115 那边压根还没把这个文件认成视频——刚离线完还没落地的片子就长这样。
            // 这种情况再怎么换地址都是 403，得先说清楚，别让人一直在自己身上找毛病。
            if m.width == 0, m.height == 0, m.definitions.isEmpty, m.status == 0 {
                noteTrace("⚠ 115 还没解析出这条片的画面尺寸（宽高 0）＝ 文件在 115 那边还没落地。"
                    + "刚离线完的片常见，等几分钟再点一次；一直在这样就去 115 任务列表看这条是不是失败/被清理了。")
            }
        } else {
            noteTrace("115 没回播放信息")
        }

        // 115 还没转码的新片（磁力刚离线完这种）：video_url 是空的，
        // 但接口会把原档直链 origin_file_url 给出来。这条不依赖转码，拿到就能播。
        //
        // 这一版加了两件事：
        // 1 加探针。以前拿到就塞给内核，地址其实是死的（刚离线完、签名没生效），
        //   屏幕上一句「打不开」，谁也不知道死在哪。
        // 2 原档优先的范围放宽。以前只有「转码档一条都没给」才走原档，
        //   可 4K 新片刚离线完最常见的样子是「转码档给了、地址全 404」(file_status=1)，
        //   于是整条链一路试着死，明明原档直链本来就能放。
        //   4K / 转码中 / 转码档空，这三类都先试原档。
        // 3 再加一类：文件本体本身就是 1080 以上、可 115 转码只给了低档。
        //   「片名写着 1080p、画面却只有 480」最常见的就是这一种：
        //   转码档里明明有一条 480 能拉通，一路试下来就落在它上面，原档直链
        //   反倒排到最后连一次都没试过。文件本体够大就先把原档试一遍。
        let bodyIsBig = meta.map { $0.height >= 1080 || $0.width >= 1920 } ?? false
        if let meta, !meta.originURL.isEmpty,
           let o = URL(string: meta.originURL), o.scheme?.hasPrefix("http") == true,
           meta.videoURL.isEmpty || meta.definitions.isEmpty || meta.status == 1
            || meta.res == "4K" || bodyIsBig {
            onPhase?("先试 115 原档直链…")
            let originNote = await probeAddress(o, cookie: cookie)
            noteTrace("原档直链：\(originNote)")
            // 探针本身就是拿 Range 真去取了一段：200/206 且实收不为 0 就是能放。
            // 以前这里还要再 headOK 一遍，等于同一条地址多问一次——
            // 那条 6～15 秒的空转，正是把后面的官方直链和网页内核饿死的原因。
            if Cloud115.probeIsAlive(originNote) {
                noteTrace("→ 用原档直链（\(meta.res)）")
                remember(pickcode, o)
                return o
            }
            noteTrace("原档直链取不到，继续试别的")
        }

        // 1) 手上有几个候选地址就挨个试，谁先「清单能拉 + 首条分片也能拉」就用谁。
        //    以前只试一个通用清单，4K 原档被拒就整条判死，其实低一档照样能放。
        var probe = ProbeResult.failed
        var lastDenied = false
        // 清单能拉、只是分片在本机没测通时先记下来：探针不是播放器，
        // CDN 不认范围请求、只认整段 GET 这类它根本看不出来。
        // 真放不出来，播放页的自愈链会在一两秒内接手，比在这儿直接判死靠谱。
        var bestPlaylist: URL?
        // 每个候选断法可能不一样，最后报原因要挑最说得清的那个
        var failNotFound: ProbeAttempt?
        var failBlocked: ProbeAttempt?
        var failDenied: ProbeAttempt?
        for cand in playlistCandidates(pickcode: pickcode, meta: meta) {
            if outOfTime() { break }
            onPhase?("正在试 \(cand.name)…")
            let p = await probePlaylist(cand.url, cookie: cookie)
            noteTrace("\(cand.name)：\(p.note.isEmpty ? "没回包" : Cloud115.plain(p.note))")
            probe = p.result
            if p.result == .ok {
                if await segmentProbe(cand.url, cookie: cookie) {
                    noteTrace("→ 用 \(cand.name)（清单和分片都能取）")
                    remember(pickcode, cand.url)
                    return cand.url
                }
                if bestPlaylist == nil { bestPlaylist = cand.url }
            }
            // 有的片 115 给的不是清单而是 mp4 直链，按普通文件探一下
            if p.result != .ok, !cand.url.absoluteString.contains(".m3u8"),
               await headOK(cand.url, cookie: cookie) {
                remember(pickcode, cand.url)
                return cand.url
            }
            switch p.result {
            case .notFound: if failNotFound == nil { failNotFound = p }
            case .blocked: if failBlocked == nil { failBlocked = p }
            case .denied: if failDenied == nil { failDenied = p }
            default: break
            }
            if p.result == .denied || p.result == .blocked { lastDenied = true }
        }

        // 转码档都不通，但 115 给了原档直链：这条不依赖转码，4K 原画质，
        // 转码档全被拒的时候它往往还能放。
        if let meta, !meta.originURL.isEmpty, let o = URL(string: meta.originURL),
           o.scheme?.hasPrefix("http") == true, !outOfTime() {
            let probeNote = await probeAddress(o, cookie: cookie)
            noteTrace("转码档不通，试原档直链：\(probeNote)")
            if Cloud115.probeIsAlive(probeNote) {
                onPhase?("转码档不通，改走 115 原档直链…")
                remember(pickcode, o)
                return o
            }
        }

        // 2) 清单拉不动（老格式 / 没转码 / 单集特殊），退回官方直链
        var deniedByDownload = false
        var realMsg = ""
        if !outOfTime() {
            onPhase?("正在要 115 的官方直链…")
        }
        do {
            var u = try await directDownloadURL(pickcode: pickcode, cookie: cookie)
            // 直链是拿登录态换的：先探一下它是不是真能用。
            // 不能用，多半是取址那一刻 115 刚把登录态续期过一次——
            // 换现在最新的登录态重取一条，别把旧签名的链丢给内核。
            if !outOfTime() {
                let alive = await headOK(u, cookie: cookie)
                if !alive {
                    onPhase?("直链换一份新签名…")
                    if let fresh = try? await directDownloadURL(pickcode: pickcode, cookie: cookie) {
                        u = fresh
                    }
                }
            }
            // 这条是要直接塞给内核的，它到底回的什么必须记下来：
            // 探得通就是真能放，探不通（刚离线完没转移完 / 落到网页）就是黑屏的真因
            let dlNote = await probeAddress(u, cookie: cookie)
            noteTrace("官方直链：\(dlNote)")
            remember(pickcode, u)
            return u
        } catch Cloud115Error.expired {
            deniedByDownload = true
        } catch Cloud115Error.badResponse(let m) {
            realMsg = m
        } catch {
            // 直链也拿不到，往下判断原因
        }

        // 2.5) 清单是好的、只有分片在本机没测通：别再往下判死了，直接交给播放内核。
        //      以前这里报「分片取不到」，把一条能正常放的流挡在门外。
        if let bp = bestPlaylist {
            remember(pickcode, bp)
            noteTrace("清单能拉、分片没测通，先交给内核试：\(Cloud115.shortURL(bp.absoluteString))")
            onPhase?("清单能拉，先交给播放器试")
            return bp
        }

        // 2.6) 原生这条链全断了：换 115 自己的浏览器内核去问同一批接口。
        //      同一个 pickcode、同一份登录态，App 直连回的是 403 空包 / 转码档里没地址，
        //      网页里 fetch 同一个接口它就给 video_url —— 差的是浏览器指纹那一层，
        //      请求头怎么补都补不上，只能借它自己的内核。
        if !webOutOfTime() {
            onPhase?("换 115 自己的浏览器内核再问一次…")
            do {
                if let u = try await webPlayURL(pickcode: pickcode, cookie: cookie, onPhase: onPhase) {
                    remember(pickcode, u)
                    onPhase?("浏览器内核问到了地址，交给播放器")
                    return u
                }
            } catch Cloud115Error.expired {
                throw Cloud115Error.expired
            } catch {
                // 这条路也走不通，接着往下判原因
            }
        }

        // 3) 两路都失败：先确认登录态还认不认，再分清是转码、账号验证、还是流被限。
        //    这一趟开头已经问过一次，结论相同就不再问第二遍——问一次要十秒，
        //    以前这十秒也是挂着转圈的。
        var again = login
        if login.verdict == .unknown, !outOfTime() {
            onPhase?("再跟 115 核一次登录态…")
            // 走 ensureLogin：它先核，不认就静默续一次再核，
            // 比单问一次多救一步（很多「过期」续一下就好了）
            again = await ensureLogin(onPhase: onPhase)
        }
        switch again.verdict {
        case .expired: throw Cloud115Error.expired
        // 账号要验证：抛专门的错，播放页才会摆「去 115 验证」那颗按钮；
        // 抛 badResponse 只会得到一张「没给出播放地址」的卡片，人干瞪着。
        case .verify: throw Cloud115Error.accountVerify(Cloud115.verifyMessage(again.message))
        default: break
        }
        if !outOfTime(),
           let status = try? await fileStatus(pickcode: pickcode, cookie: cookie), status == 1 {
            throw Cloud115Error.transcoding
        }
        // 这一步必须分清是哪一层断的：一句「清单被拒」既误导用户，也没法修。
        // 404 = 这个 pickcode 在 115 那边不是视频文件；403 空包 = 网关拦的，跟登录无关。
        if let d = failNotFound {
            throw Cloud115Error.badResponse("这条的 pickcode 在 115 里不是视频文件（\(d.note)）")
        }
        if let d = failBlocked {
            throw Cloud115Error.badResponse("115 的网关把这条流拦了，不是登录问题（\(d.note)）")
        }
        if let d = failDenied {
            throw Cloud115Error.badResponse(d.note.isEmpty ? "115 拒了这条流" : "115 拒了这条流：\(d.note)")
        }
        // 登录是好的，地址也拿到了，只是 115 不让拉：别说成「登录过期」误导人去重扫
        if lastDenied || deniedByDownload || probe == .denied || probe == .blocked {
            throw Cloud115Error.badResponse("115 拒绝了这条流（登录是有效的）。先点下面「浏览器播」试同一部：那条能播，就是主链路取流被限")
        }
        if !realMsg.isEmpty { throw Cloud115Error.badResponse(realMsg) }
        throw Cloud115Error.noLink
    }

    private var playCache: [String: (url: URL, at: Date)] = [:]
    private let cacheLife: TimeInterval = 300
    private let cacheLock = NSLock()

    /// 借 WKWebView 在 115 自己的页面里问一次播放地址。
    ///
    /// 原生那条链（/files/video → 转码清单 → 直链）全失败之后才走这里。
    /// 拿到的 `video_url` / `definition_list` 都是带签名的真地址，
    /// 跟原生问出来的是同一批，只是换了个「问的人」。
    private func webPlayURL(pickcode: String, cookie: String,
                            onPhase: ((String) -> Void)?) async throws -> URL? {
        let agent = ua
        let info = await Cloud115WebFetch.shared.playInfo(pickcode: pickcode, cookie: cookie, ua: agent)

        // 115 自己说「登录超时 / 请重新登录」：这是登录态的事，别再往下猜「片不能播」。
        if let info, !info.error.isEmpty, Cloud115Session.isAuthError(info.error) {
            throw Cloud115Error.expired
        }

        if let info {
            var cands: [URL] = []
            let defs = info.definitions.sorted { Cloud115.defRank($0.key) > Cloud115.defRank($1.key) }
            for (_, v) in defs {
                if let u = URL(string: v), u.scheme?.hasPrefix("http") == true { cands.append(u) }
            }
            if let u = URL(string: info.videoURL), info.videoURL.hasPrefix("http") { cands.append(u) }
            if let u = URL(string: info.originURL), info.originURL.hasPrefix("http") { cands.append(u) }

            // 先按顺序验：清单能拉、分片能取才交；mp4 直链探个头。
            for u in cands {
                if u.absoluteString.contains(".m3u8") {
                    let p = await probePlaylist(u, cookie: cookie)
                    if p.result == .ok, await segmentProbe(u, cookie: cookie) {
                        onPhase?("浏览器内核给的是清单，分片也通")
                        return u
                    }
                } else if await headOK(u, cookie: cookie) {
                    onPhase?("浏览器内核给的是直链，能用")
                    return u
                }
            }
            // 探针不是播放器：CDN 不认范围请求这类它看不出来。
            // 115 明确给了地址就先交给内核，别在门口拦——以前就是这么把能放的挡掉的。
            if let first = cands.first {
                onPhase?("地址拿到了，先交给播放器试")
                return first
            }
        }

        // 网页这条路也愿意给官方直链的话，再问一次
        if let s = await Cloud115WebFetch.shared.downloadURL(pickcode: pickcode,
                                                             cookie: cookie, ua: agent),
           s.hasPrefix("http"), let u = URL(string: s) {
            onPhase?("浏览器内核问到了官方直链")
            return u
        }

        let why = info?.error ?? ""
        if !why.isEmpty { onPhase?("网页这条路也没给：\(why)") }
        return nil
    }

    private func remember(_ pc: String, _ url: URL) {
        cacheLock.lock()
        if playCache.count > 80 { playCache.removeAll() }
        playCache[pc] = (url, Date())
        cacheLock.unlock()
    }

    private enum ProbeResult {
        case ok
        /// 401/403 且回包里有 115 自己的话：这是真拒了
        case denied
        /// 403 空包 / HTML：是网关（风控）拦的，不是登录问题，也不是文件问题
        case blocked
        /// 404/405：这个 pickcode 在 115 那边根本不是视频文件（常常是种子的目录）
        case notFound
        case failed
    }

    /// 探清单的结果。光有「行不行」不够——以前 404、网关 403、真拒绝全被写成
    /// 同一句「清单被拒」，于是明明是 pickcode 不对，也让人白去重新扫码。
    private struct ProbeAttempt {
        var result: ProbeResult = .failed
        var status: Int = 0
        /// 115 自己回的那句话，或者「空包 HTML」这类特征
        var note: String = ""
        /// 这句话的意思是「这个号要验证一下」（115 换过说法，别只认 code 911）
        var needsVerify: Bool = false
    }

    /// 115 播放链路要的请求头，照它网页播放器那一套给全。
    /// 少给就会撞上它的网关：回一张 403 空包，看着像「被拒」，其实是「不像浏览器」。
    private func applyPlayerHeaders(_ req: inout URLRequest, url: URL, cookie: String) {
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue(cookie, forHTTPHeaderField: "Cookie")
        req.setValue("https://115.com/", forHTTPHeaderField: "Referer")
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        req.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        req.setValue("empty", forHTTPHeaderField: "Sec-Fetch-Dest")
        req.setValue("cors", forHTTPHeaderField: "Sec-Fetch-Mode")
        req.setValue("same-origin", forHTTPHeaderField: "Sec-Fetch-Site")
        // Origin 只对 115 自己的接口有意义；CDN 那头见到 Origin 有时候直接拒
        if url.host?.hasSuffix("115.com") == true {
            req.setValue("https://115.com", forHTTPHeaderField: "Origin")
        }
        req.timeoutInterval = 12
    }

    /// 把任何底层错误翻成人能看懂的一句话。
    ///
    /// 以前首页只认 `LocalizedError.errorDescription`，网络层和解析层抛出来的错
    /// （URLError / NSError）一个都没有 errorDescription，于是屏幕上只剩一句
    /// 「取不到目录」——到底是被 115 挡了、断网了、还是回包不是数据，全看不出来。
    /// 这张截图就是这么来的：卡片上一句「取不到目录」，等于什么都没说。
    static func humanError(_ error: Error) -> String {
        if let e = error as? Cloud115Error {
            return e.errorDescription ?? "115 这边出了点问题"
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorTimedOut:
                return "连 115 超时了：请求发出去 20 秒没回音"
            case NSURLErrorNotConnectedToInternet:
                return "这台设备现在没网：看一下 Wi-Fi / 蜂窝数据有没有断"
            case NSURLErrorNetworkConnectionLost:
                return "网络中途断了：请求发到一半被掐掉"
            case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
                return "找不到 115 的服务器：域名没解析出来（DNS 这一层）"
            case NSURLErrorCannotConnectToHost:
                return "连不上 115 的服务器：端口不通，多半是当前网络把它拦了"
            case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted,
                 NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateHasUnknownRoot:
                return "跟 115 的加密连接没建起来（证书 / TLS 这一层）"
            case NSURLErrorAppTransportSecurityRequiresSecureConnection:
                return "系统挡了这次连接（ATS 这一层）"
            default:
                return "网络这一层报错了（URLError \(ns.code)）"
            }
        }
        if ns.domain == NSCocoaErrorDomain && (ns.code == 3840 || ns.code == 4864) {
            return "115 回的内容不是数据格式（解析失败）"
        }
        if let http = (error as? NSError), http.domain == "HTTPStatusError" {
            return "115 回的 HTTP 状态不对（\(http.code)）"
        }
        let d = ns.localizedDescription
        return d.isEmpty ? "出了个没见过的错（\(ns.domain) \(ns.code)）"
                   : "\(d)（\(ns.domain) \(ns.code)）"
    }

    /// 回包不是 JSON 的时候，把 HTTP 码和它回的那段原文一起包进错误里。
    /// 「115 没响应」这种笼统话，只能让人瞎猜；写上码和原文，一眼就知道是哪一层。
    static func notJSONMessage(code: Int, data: Data) -> String {
        let head = htmlToText(data)
        let body = head.isEmpty ? "回包是空的，什么都没给" : "它回的是：「\(head)」"
        switch code {
        case 403, 405, 406, 412, 418, 429:
            return "115 把这次请求挡了（HTTP \(code)）。\(body)\n这条是 115 那边拦的，不是登录过期——等一会儿再试，或者换一个网络（比如关掉 Wi-Fi 用蜂窝）试试。"
        case 200:
            return "115 回的是一页网页，不是数据（HTTP 200）。\(body)\n多半是登录态被它判成游客了，或者它把这一页换成了验证页。"
        case 0:
            return "115 这次没给正经回包。\(body)"
        default:
            return "115 回的状态是 HTTP \(code)，不是数据。\(body)"
        }
    }

    /// 把一段 HTML / 乱码里的可见文字抓出来（去标签、压空白、截断），给错误信息用。
    static func htmlToText(_ data: Data) -> String {
        guard !data.isEmpty else { return "" }
        var s = String(decoding: data.prefix(6000), as: UTF8.self)
        // 去掉 script / style 整段
        for tag in ["script", "style"] {
            while let a = s.range(of: "<\(tag)", options: .caseInsensitive),
                  let b = s.range(of: "</\(tag)>", options: .caseInsensitive, range: a.lowerBound..<s.endIndex) {
                s.removeSubrange(a.lowerBound..<b.upperBound)
            }
        }
        // 去标签
        var out = ""
        var inTag = false
        for ch in s {
            if ch == "<" { inTag = true; continue }
            if ch == ">" { inTag = false; out.append(" "); continue }
            if !inTag { out.append(ch) }
        }
        out = out.replacingOccurrences(of: "&nbsp;", with: " ")
             .replacingOccurrences(of: "&amp;", with: "&")
        out = out.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return String(out.prefix(160))
    }

    /// 从 115 的错误回包里把它自己那句话抠出来（{"state":false,"error":"..."}）
    static func errorText(_ data: Data) -> String {
        guard !data.isEmpty, data.count < 20_000 else { return "" }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            // 回包不是合法 JSON（被截断了 / 夹了别的字节）：也不要空手走，
            // 直接把原文里能看出来的那句话挖出来。
            return errorTextFromGarbage(String(data: data, encoding: .utf8) ?? "")
        }
        for k in ["error", "msg", "message", "errmsg"] {
            if let s = root[k] as? String, !s.isEmpty { return plain(s) }
        }
        if let n = root["errno"] as? Int, n != 0 { return "errno \(n)" }
        return ""
    }

    /// 从一段可能被截断的 JSON 文本里硬挖 `"error":"..."` 那一段。
    /// 探针只读回包开头 64KB、诊断只显示前几百字节，常常正好停在转义序列中间。
    static func errorTextFromGarbage(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        for key in ["\"error\"", "\"msg\"", "\"message\"", "\"errmsg\""] {
            guard let kr = raw.range(of: key) else { continue }
            let rest = raw[kr.upperBound...]
            guard let colon = rest.firstIndex(of: ":") else { continue }
            let after = rest[rest.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard after.hasPrefix("\"") else { continue }
            var body = String(after.dropFirst())
            if let end = body.firstIndex(of: "\"") { body = String(body[..<end]) }
            let s = plain(body)
            if !s.isEmpty { return s }
        }
        return ""
    }

    /// 115 有时把中文写成 `\u8bf7\u9a8c\u8bc1` 这种转义。
    /// 以前这串转义直接原样显示在屏幕上：一屏乱码，人根本不知道它在说「请验证你…」，
    /// 而且代码里按中文关键字做的判断（「验证」「异常」「登录」）也全都匹配不上。
    static func plain(_ s: String) -> String {
        guard s.contains("\\u") || s.contains("\\/") || s.contains("\\\"") else { return s }
        var out = ""
        out.reserveCapacity(s.count)
        var i = s.startIndex
        while i < s.endIndex {
            let c = s[i]
            if c == "\\", s.index(after: i) < s.endIndex {
                let n = s.index(after: i)
                let nx = s[n]
                if nx == "u" {
                    var j = s.index(after: n)
                    var hex = ""
                    var steps = 0
                    while j < s.endIndex, steps < 4 {
                        hex.append(s[j])
                        j = s.index(after: j)
                        steps += 1
                    }
                    if steps == 4, let v = UInt32(hex, radix: 16), let u = Unicode.Scalar(v) {
                        out.append(Character(String(u)))
                        i = j
                        continue
                    }
                } else if nx == "n" {
                    out.append(" "); i = s.index(after: n); continue
                } else if nx == "t" {
                    out.append(" "); i = s.index(after: n); continue
                } else if nx == "\"" || nx == "\\" || nx == "/" {
                    out.append(nx); i = s.index(after: n); continue
                }
            }
            out.append(c)
            i = s.index(after: i)
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 115 这句话是不是在说「这个号要验证一下」
    /// （它换过几种说法：请验证你的…／账号使用异常…／请先激活…）
    static func isVerifyTalk(_ s: String) -> Bool {
        let t = plain(s)
        if t.isEmpty { return false }
        for k in ["验证", "异常", "激活", "风控", "安全验证", "临时保护"] where t.contains(k) {
            return true
        }
        return false
    }

    /// 115 自己的账号验证页。它回包时有时给 data.url，没给就用这个标准入口。
    static let verifyPage = "https://captchaapi.115.com/?ac=security_code&client=web&type=web&ctype=web"

    /// 账号被 115 风控时给人看的一句话。
    /// 把 115 的原话带上，不自己编词——上一个版本正是把原因丢了才只剩一句笼统话。
    /// 也不硬写「code 911」：它现在换说法了，没给码的时候写出来反而让人对不上号。
    static func verifyMessage(_ note: String) -> String {
        let say = plain(note)
        let head = say.isEmpty ? "" : "115 原话：「\(say)」。"
        return "115 要这个号做一次验证才给流。\(head)这不是片子坏了，也不是登录过期——点下面「去 115 验证」，把那页走完，回来自己接着播。"
    }

    /// 拉一下清单看开头：真给播放清单（#EXTM3U）才算过。
    /// 403 空包先换一套请求头再试一次——网关拦的和真拒的不是一回事。
    private func probePlaylist(_ url: URL, cookie: String) async -> ProbeAttempt {
        var out = ProbeAttempt()
        for round in 0..<2 {
            // 登录态是活的：115 每趟回包都会续期，所以每次发请求都取现在这一刻的，
            // 不用调用方手上那份旧快照——直链和清单都靠它鉴权。
            let ck = savedCookie ?? cookie
            var req = URLRequest(url: url)
            applyPlayerHeaders(&req, url: url, cookie: ck)
            if round == 1 {
                // 第二趟反着来：把「像浏览器」的那些头撤掉，只留最朴素的几个。
                // 网关有时恰恰因为 Origin / Sec-Fetch 跟它对不上才拦，撤了反而通。
                req.setValue(nil, forHTTPHeaderField: "Origin")
                req.setValue(nil, forHTTPHeaderField: "Sec-Fetch-Dest")
                req.setValue(nil, forHTTPHeaderField: "Sec-Fetch-Mode")
                req.setValue(nil, forHTTPHeaderField: "Sec-Fetch-Site")
                req.setValue("bytes=0-65535", forHTTPHeaderField: "Range")
            }
            guard let (data, resp) = try? await session.data(for: req),
                  let http = resp as? HTTPURLResponse else {
                out.result = .failed
                out.note = "连不上 115"
                continue
            }
            out.status = http.statusCode
            let head = String(data: data.prefix(256), encoding: .utf8) ?? ""
            if (http.statusCode == 200 || http.statusCode == 206), head.contains("#EXTM3U") {
                out.result = .ok
                out.note = ""
                return out
            }
            // 115 自己的错误 JSON：原样带回去，比我们猜的准得多
            let msg = Cloud115.errorText(data)
            if !msg.isEmpty {
                out.note = msg
                out.needsVerify = Cloud115.isVerifyTalk(msg)
                if out.needsVerify {
                    // 验证类的回包：不管 HTTP 码是 200 还是 403，都不是签名或线路的事，
                    // 换头重试、换签名、换档位全都没用。
                    out.result = .denied
                    return out
                }
                out.result = (http.statusCode == 401 || http.statusCode == 403) ? .denied : .failed
                return out
            }
            switch http.statusCode {
            case 401:
                out.result = .denied
                out.note = "登录态没被认（401）"
            case 403:
                let emptyish = data.isEmpty || head.lowercased().contains("<html")
                out.result = emptyish ? .blocked : .denied
                out.note = emptyish ? "网关拦了（403 空包）" : "115 拒了（403）"
            case 404, 405, 410:
                out.result = .notFound
                out.note = "115 这边没这条（HTTP \(http.statusCode)）"
            case 200, 206:
                out.result = .failed
                out.note = head.isEmpty ? "回了空包" : "回的不是播放清单"
            default:
                out.result = .failed
                out.note = "HTTP \(http.statusCode)"
            }
            // 只有「403 空包」才值得换一套头再来一次，别的重试也是白费
            if out.result != .blocked { return out }
        }
        return out
    }

    /// 转码档的名字 → 高低排序用
    static func defRank(_ name: String) -> Int {
        let n = name.lowercased()
        if n.contains("4k") || n.contains("2160") { return 4 }
        if n.contains("1080") { return 3 }
        if n.contains("720") { return 2 }
        if n.contains("480") { return 1 }
        return 0
    }

    /// 一条片手上其实有好几个可能能播的地址，按「最可能成」的顺序排：
    /// 115 自己给的转码档（带签名，它最认）→ 接口给的 video_url → 通用清单 → 带时间戳的清单。
    /// 以前只试最后一个，403 一次就整条判死——4K 原档被拒，低一档往往照样能放。
    private func playlistCandidates(pickcode: String, meta: VideoMeta?) -> [(url: URL, name: String)] {
        var out: [(url: URL, name: String)] = []
        var seen = Set<String>()
        func add(_ s: String, _ name: String) {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty, t.lowercased().hasPrefix("http"), let u = URL(string: t) else { return }
            guard seen.insert(u.absoluteString).inserted else { return }
            out.append((u, name))
        }
        if let m = meta {
            let defs = m.definitions.sorted { Cloud115.defRank($0.key) > Cloud115.defRank($1.key) }
            for (k, v) in defs { add(v, "115 \(k) 转码档") }
            add(m.videoURL, "115 给的播放地址")
        }
        // 115 自己给过签名地址（转码档 / video_url）才说明这接口认这个号；
        // 一条都没有时，下面的清单基本是必死的，只探一条，不再拿同一个接口探第二次。
        let hasSigned = !out.isEmpty
        if let h = Cloud115.hlsURL(pickcode: pickcode) {
            add(h.absoluteString, "115 清单")
            // 「带时间戳」那条跟上面是同一个接口，前面被 403 空包挡一次，
            // 这条必然一样。以前两条各跑两轮 = 四条死请求，光在这儿就烧掉七八秒。
            if hasSigned {
                add("https://115.com/api/video/m3u8/\(pickcode).m3u8?t=\(Int(Date().timeIntervalSince1970))",
                    "115 清单（带时间戳）")
            }
        }
        return out
    }

    /// 官方直链（会员可用）：/files/download 给的签名地址
    private func directDownloadURL(pickcode: String, cookie: String) async throws -> URL {
        let url = URL(string: "https://webapi.115.com/files/download")!
        let req = try request(url, query: ["pickcode": pickcode])
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode == 401 || http.statusCode == 403 {
            throw Cloud115Error.expired
        }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Cloud115Error.noLink
        }
        if (root["state"] as? Bool) == false {
            let msg = (root["error"] as? String) ?? ""
            if msg.contains("登录") { throw Cloud115Error.expired }
            // 115 有时不说过期，只回「账号异常 / 请验证账号」这类，原样透出来才能定位
            if !msg.isEmpty { throw Cloud115Error.badResponse(msg) }
            throw Cloud115Error.noLink
        }
        // 两种返回形状都认：{url:{url:...}} 和 {file_url:...}
        if let nested = root["url"] as? [String: Any],
           let s = nested["url"] as? String, let u = URL(string: s) {
            return u
        }
        if let s = root["file_url"] as? String, let u = URL(string: s) { return u }
        if let s = root["origin_file_url"] as? String, let u = URL(string: s) { return u }
        throw Cloud115Error.noLink
    }

    /// 文件状态：1 = 转码中，2 = 可播
    private func fileStatus(pickcode: String, cookie: String) async throws -> Int? {
        let url = URL(string: "https://webapi.115.com/files/video")!
        let req = try request(url, query: ["pickcode": pickcode])
        let (data, _) = try await session.data(for: req)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return root["file_status"] as? Int
    }

    // MARK: - 视频信息（真分辨率）

    struct VideoMeta {
        var width: Int = 0
        var height: Int = 0
        var status: Int = 0          // 115 的 file_status
        var duration: Int = 0
        var definitions: [String: String] = [:]
        var videoURL: String = ""
        /// 还没转码的片子,115 只给这一条原档直链(不依赖转码)
        var originURL: String = ""
        /// 115 回的 `state:false` 那句话。以前这段直接丢掉,屏幕上只剩
        /// 「没给播放信息」这种笼统话,真正的原因(账号异常 / 要验证)看不见。
        var note: String = ""
        /// 115 的错误码。911 = 账号被风控,要验证一次才给流
        var code: Int = 0
        /// 115 自己给的那个验证页地址
        var verifyURL: String = ""
        /// 这个号被 115 标成「账号异常」了
        /// 这个号被 115 要求验证。
        /// 以前只认 code 911——115 现在常常不给码，只在 error 里写一句
        /// 「请验证你的…」，于是这一串全被判成「这部片没信息」，
        /// 屏幕上落到最后那句笼统的「没取到地址」，明明原因就摆在回包里。
        var flagged: Bool {
            if code == 911 { return true }
            return Cloud115.isVerifyTalk(note)
        }

        /// 以 115 报的真实宽高为准，文件名里的标签只当参考
        var res: String {
            if height >= 2000 || width >= 3800 { return "4K" }
            if height >= 1000 { return "1080P" }
            if height >= 700 { return "720P" }
            return ""
        }
        var resRank: Int {
            if height >= 2000 || width >= 3800 { return 3 }
            if height >= 1000 { return 2 }
            if height >= 700 { return 1 }
            return 0
        }
    }

    private var metaCache: [String: (m: VideoMeta, at: Date)] = [:]

    /// 探一部片的真实分辨率。115 这个接口顺带把可播状态、码率档位都给出来了。
    func videoMeta(pickcode: String, fresh: Bool = false) async -> VideoMeta? {
        cacheLock.lock()
        if !fresh, let hit = metaCache[pickcode], Date().timeIntervalSince(hit.at) < 1800 {
            cacheLock.unlock()
            return hit.m
        }
        cacheLock.unlock()

        // 探元数据也要登录态：没有就静默用已存账号登，别让上层以为这部探不出来
        if !isLoggedIn { _ = await prepareCloud(wait: 8, reason: "取视频信息") }
        guard let cookie = savedCookie, !cookie.isEmpty else { return nil }
        let url = URL(string: "https://webapi.115.com/files/video")!
        guard let req = try? request(url, query: ["pickcode": pickcode]) else { return nil }
        var r = req
        r.timeoutInterval = 12
        guard let (data, resp) = try? await session.data(for: r) else { return nil }
        // 被 115 的风控挡了：别写成「115 没给这部片的播放信息」——那会让人去查片源。
        // 照实说是「这次请求被当自动程序挡了」，并给出唯一管用的一招。
        if Cloud115.isWAFBlock(code: (resp as? HTTPURLResponse)?.statusCode ?? 0, data: data) {
            _ = Cloud115.noteWAFBlock()
            var blocked = VideoMeta()
            blocked.note = "115 把这次请求当「自动程序」挡了（不是片源问题）。\n"
                + "关掉 Wi-Fi 用蜂窝（或者反过来），换一条网络再点一次开播。"
            return blocked
        }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        _ = cookie
        var m = VideoMeta()

        // 115 说不行的时候,先把它的原话和错误码留下来(见下面 DiagResult)。
        // 以前这层只认宽高和地址,state:false 就被当成「这部片没信息」,
        // 于是在屏幕上写出「115 没给这部片的播放信息」——真实原因(账号异常 911)丢了。
        if let state = root["state"] as? Bool, state == false {
            m.code = (root["code"] as? Int) ?? (root["errno"] as? Int) ?? 0
            m.note = Cloud115.errorText(data)
            if let d = root["data"] as? [String: Any], let s = d["url"] as? String {
                m.verifyURL = s
            }
            if m.note.isEmpty { m.note = "115 回了 state:false(code \(m.code))" }
            cacheLock.lock()
            metaCache[pickcode] = (m, Date())
            cacheLock.unlock()
            return m
        }

        m.width = Int((root["width"] as? String) ?? "") ?? 0
        m.height = Int((root["height"] as? String) ?? "") ?? 0
        m.status = (root["file_status"] as? Int) ?? 0
        m.duration = Int((root["play_long"] as? String) ?? "") ?? 0
        m.videoURL = (root["video_url"] as? String) ?? ""
        m.originURL = (root["origin_file_url"] as? String) ?? ""
        if let d = root["definition_list"] as? [String: String] { m.definitions = d }
        cacheLock.lock()
        metaCache[pickcode] = (m, Date())
        cacheLock.unlock()
        return m
    }

    /// 只问一句「这个号现在还受不受限」（115 的 code 911）。
    ///
    /// 验证页那边靠它自动收工：拿一个不存在的 pickcode 去问，
    /// 没被限时 115 回的是「文件不存在」(20018)，被限时回的才是 911。
    /// 这样就不用等用户自己猜「到底验过了没有」。
    func accountFlagged() async -> Bool {
        guard let cookie = savedCookie, !cookie.isEmpty,
              let url = URL(string: "https://webapi.115.com/files/video"),
              var req = try? request(url, query: ["pickcode": "nvprobe0000000000"]) else { return false }
        req.timeoutInterval = 8
        guard let (data, _) = try? await session.data(for: req),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        let code = (root["code"] as? Int) ?? (root["errno"] as? Int) ?? 0
        return code == 911
    }

    // MARK: - 播放自检（在线检测 + 自动修复）

    struct DiagStep: Identifiable {
        let id = UUID()
        let name: String
        let ok: Bool
        let detail: String
    }

    struct DiagResult {
        var steps: [DiagStep] = []
        var url: URL?
        var repaired: Bool = false
        /// 清单通了、但本机没验通分片：地址可以交给播放器试，别把探针的结论当最终判决
        var unverified: Bool = false
        var message: String = ""
        /// 115 说这个号要验证（code 911）：界面上要摆「去 115 验证」那颗按钮
        var needsVerify: Bool = false
        /// 115 给的验证页地址
        var verifyURL: String = ""

        var ok: Bool { url != nil }
        var text: String {
            steps.map { "\($0.ok ? "✓" : "✕") \($0.name)：\(Cloud115.plain($0.detail))" }.joined(separator: "\n")
        }
    }

    /// 一条流从头到尾验一遍：登录态 → 视频信息 → 清单 → 子清单 → 分片。
    /// 哪层断了就地修：清单签名过期就重取，清单给的是网页就走直链，
    /// 分片 403 就换新签名。修好返回能播的地址，修不好说清是哪一层。
    func diagnose(pickcode: String, force: Bool = true) async -> DiagResult {
        var out = DiagResult()

        // 0) 免登录先验一遍：不设限的那批根本不用登录，验通了就直接给地址
        if guestFirst {
            if let g = await guestStream(pickcode: pickcode) {
                out.steps.append(.init(name: "免登录", ok: true, detail: "不带任何 115 cookie 就取到了"))
                out.url = g
                out.message = "免登录直接取到了这条流"
                return out
            }
            out.steps.append(.init(name: "免登录", ok: false, detail: "不带登录态没拿到，改走登录态继续验"))
        }

        // 1) 登录态：不光看 cookie 字段齐不齐，问 115 自己这份还认不认
        guard let cookie = savedCookie, !cookie.isEmpty else {
            out.steps.append(.init(name: "登录态", ok: false, detail: "没登录"))
            out.message = guestFirst
                ? "免登录和登录两条都没通：115 这部没对外开放（私人文件必须登录态才给流）"
                : "115 还没登录，正在用本机存的账号自动登，登好了再验一次"
            return out
        }
        var login = await loginStatus(fresh: true)
        // 跟主链路保持一致：115 说失效，先续一次再下结论。
        // 直链是登录态派生的，把「刚被续期掉的那一瞬间」当成没登录，
        // 就会出现「明明登着却说直链取不到」。
        if login.verdict != .ok, isLoggedIn {
            if let renewed = await keepAlive(force: true) { login = renewed }
        }
        switch login.verdict {
        case .ok:
            out.steps.append(.init(name: "登录态", ok: true, detail: "115 已确认有效"))
        case .expired:
            out.steps.append(.init(name: "登录态", ok: false, detail: login.message))
            out.message = "115 说登录失效了（\(login.message)）。去 115 网盘那页扫一次码，扫完登录态长期有效，直链跟着就能取"
            return out
        case .verify:
            out.steps.append(.init(name: "登录态", ok: false, detail: Cloud115.plain(login.message)))
            // 这里以前只写一句「115 说：请验证你…」就返回了，
            // 界面上却一颗按钮都没有——人看到一句要验证的提示，却没有任何地方能去验。
            out.needsVerify = true
            out.verifyURL = Cloud115.verifyPage
            out.message = Cloud115.verifyMessage(login.message)
            return out
        case .unknown:
            out.steps.append(.init(name: "登录态", ok: true, detail: "接口没通，先按有效继续试"))
        }

        // 2) 视频信息 + 真分辨率
        let meta = await videoMeta(pickcode: pickcode, fresh: force)
        if let m = meta {
            let sizeText = m.res.isEmpty ? "未知" : m.res
            let detail: String
            if m.height > 0 {
                detail = "\(m.width)×\(m.height) · \(sizeText)"
            } else if !m.note.isEmpty {
                // 115 自己回的那句话,比「没给分辨率」有用得多
                detail = m.note
            } else {
                detail = "115 没给分辨率"
            }
            out.steps.append(.init(name: "视频信息", ok: m.height > 0, detail: detail))
        } else {
            out.steps.append(.init(name: "视频信息", ok: false, detail: "取不到"))
        }

        // 3) 清单：转码档 → video_url → 通用清单 → 带时间戳清单，一个个试。
        //    以前只试一个，撞上 403 就整条判死，还说成「登录可能过期」。
        //    清单是好的就把候选都留着：几档清单的子清单 / 分片常常落在不同 CDN 上，
        //    第一档的分片被拦不等于整条流废了（以前只试第一档，一被拦就整条判死）。
        var playlists: [URL] = []
        var playlistURL: URL? = nil
        var probe = ProbeAttempt()
        for cand in playlistCandidates(pickcode: pickcode, meta: meta) {
            let p = await probePlaylist(cand.url, cookie: cookie)
            probe = p
            if p.result == .ok {
                if playlistURL == nil {
                    playlistURL = cand.url
                    out.steps.append(.init(name: "播放清单", ok: true, detail: "\(cand.name) 正常"))
                }
                playlists.append(cand.url)
            }
        }
        if playlistURL == nil {
            out.steps.append(.init(name: "播放清单", ok: false,
                                   detail: probe.note.isEmpty ? "没拿到清单" : probe.note))
        }

        // 4) 子清单 + 分片（真正决定能不能出画面）
        var segmentOK = false
        if !playlists.isEmpty {
            for (i, u) in playlists.enumerated() {
                let v = await segmentVerdict(u, cookie: cookie)
                if v == .ok {
                    segmentOK = true
                    playlistURL = u
                } else if v == .unknown {
                    if playlistURL == nil { playlistURL = u }
                }
                out.steps.append(.init(name: "分片", ok: v != .dead,
                                       detail: v == .ok ? "能取到"
                                           : (v == .unknown ? "本机没测出结论（交给播放器试）"
                                                            : "取不到（签名过期或被拦）")))
                if segmentOK { break }
                if i >= 2 { break }
            }
        }

        if segmentOK {
            out.url = playlistURL
            out.message = meta.map { "可播 · \($0.res)" } ?? "可播"
            return out
        }

        // 5) 修复一：清缓存重新取一次（签名过期最常见）
        clearPlayCache()
        if let u = Cloud115.hlsURL(pickcode: pickcode) {
            let p2 = await probePlaylist(u, cookie: cookie)
            if p2.result == .ok {
                let seg2 = await segmentVerdict(u, cookie: cookie) == .ok
                if seg2 {
                    out.steps.append(.init(name: "自动修复", ok: true, detail: "重新取了签名，现在能播"))
                    out.url = u
                    out.repaired = true
                    out.message = "已自动修复，可以播"
                    return out
                }
            }
        }

        // 6) 修复二：退回官方直链
        if let u = try? await directDownloadURL(pickcode: pickcode, cookie: cookie) {
            let head = await headOK(u, cookie: cookie)
            out.steps.append(.init(name: "自动修复", ok: head,
                                   detail: head ? "改用直链，能取到" : "直链也取不到"))
            if head {
                out.url = u
                out.repaired = true
                out.message = "已自动修复（直链）"
                remember(pickcode, u)
                return out
            }
        }

        // 6.5) 两条都修不好，但清单本身是通的：把这条流原样交给播放器试一次。
        //      本机 URLSession 验不通 ≠ 播放内核拉不动：内核不走 Range、
        //      不带给 115 的 cookie，TLS / HTTP2 栈也不一样，常常它反而能拉。
        //      真拉不动由播放页的首帧看门狗（13 秒无画面）自动换源，
        //      不再在这一步就把人挡在「点重试」上。
        let transcoding = (meta?.status == 1 && (meta?.height ?? 0) == 0)
        if let u = playlistURL, !transcoding {
            out.url = u
            out.unverified = true
            out.message = "清单是好的，只是本机提前验分片没验通（签名 / 线路）。先直接交给播放器试，13 秒还没画面会自动换源"
            return out
        }

        // 7) 修不了：登录已经确认有效，就别再让人去重扫，说清卡在哪一层
        //    注意顺序：115 说的那句「请验证你…」要排在前面判，
        //    否则会被后面的「没给播放信息」吃掉，最后只剩一句笼统话。
        let metaNote = Cloud115.plain(meta?.note ?? "")
        if let m = meta, m.flagged {
            out.needsVerify = true
            out.verifyURL = m.verifyURL.isEmpty ? Cloud115.verifyPage : m.verifyURL
            out.message = Cloud115.verifyMessage(m.note)
        } else if !metaNote.isEmpty, Cloud115.isVerifyTalk(metaNote) {
            out.needsVerify = true
            out.verifyURL = Cloud115.verifyPage
            out.message = Cloud115.verifyMessage(metaNote)
        } else if probe.needsVerify {
            // 元信息没拿到，但 115 在清单那一步已经把话说清楚了
            out.needsVerify = true
            out.verifyURL = Cloud115.verifyPage
            out.message = Cloud115.verifyMessage(probe.note)
        } else if let m = meta, m.status == 1 && m.height == 0 {
            out.message = "这部片 115 还在转码，过一会儿再看"
        } else if probe.result == .notFound {
            out.message = "这条的 pickcode 在 115 里不是视频文件（\(Cloud115.plain(probe.note))）。多半是种子的目录被当成了片，点「重试」会按片名在网盘里找真文件再取一次"
        } else if probe.result == .blocked {
            out.message = "115 的网关把这条流拦了，跟登录无关（\(Cloud115.plain(probe.note))）。点「浏览器播」试同一部：那条能播，就说明文件没问题，是主链路被拦"
        } else if probe.result == .denied {
            out.message = "登录是有效的，但 115 不给这条流（\(Cloud115.plain(probe.note))）。点「浏览器播」试同一部，那条能播就是主链路取流被限"
        } else if playlistURL != nil, !segmentOK {
            out.message = "清单拿到了，但分片在本机测不通（签名过期 / 这条线路不认）。点「重试」换一份新签名；还不行就点「浏览器播」，那条最稳"
        } else if meta == nil || (meta?.height == 0 && (meta?.videoURL.isEmpty ?? true)) {
            if !metaNote.isEmpty {
                // 「文件不存在或已删除」跟「这个号要验证」是两回事：
                // 文件没了验证也变不出来，以前一律接上「点『去 115 验证』」，
                // 屏幕上就让人去找一颗根本不存在的按钮（2026-11-24 实测）
                let gone = metaNote.contains("不存在") || metaNote.contains("已删除")
                    || metaNote.contains("已过期") || metaNote.contains("找不到")
                out.message = gone
                    ? "115 说：\(metaNote)。文件在 115 那边已经没了——片墙这张卡是本机缓存的快照，退出后去 115 片库点「对账」把它剔掉"
                    : "115 说：\(metaNote)。这多半是这个号要验证一次，点「去 115 验证」走一遍最直接"
            } else {
                out.message = "115 没给这部片的播放信息，先去 115 App 看看有没有「账号异常 / 需要验证」的提示"
            }
        } else {
            out.message = "这条流暂时取不到，稍后再试"
        }
        return out
    }

    /// 一条流到底能不能出画面的判定
    private enum SegmentVerdict: Equatable {
        /// 分片真取到了
        case ok
        /// 分片确实被拒（401/403/404 这类）：换签名也没用
        case dead
        /// 本机网络没测出结论（超时 / 空包）：交给播放内核去试，别替它判死
        case unknown
    }

    /// 拉清单 → 找子清单 → 拉子清单 → 抽分片取开头一小段
    ///
    /// 老写法只认「以 http 开头的子清单」和「不含 .m3u8 的分片行」。
    /// 115 的清单里子清单和分片都可能是相对路径，这猜法一撞上就把整条流判死——
    /// 播放页那句「清单拿到了，但里面的分片取不到」十有八九是这么误报出来的。
    private func segmentVerdict(_ master: URL, cookie: String) async -> SegmentVerdict {
        let ck = savedCookie ?? cookie
        guard let first = await fetchText(master, cookie: ck) else { return .unknown }
        var base = master
        var listText = first
        for _ in 0..<2 where HLSLadder.isMaster(listText) {
            let variants = HLSLadder.variants(in: listText, base: base)
            guard let best = variants.max(by: { $0.bandwidth < $1.bandwidth }),
                  let subText = await fetchText(best.url, cookie: ck) else { return .unknown }
            base = best.url
            listText = subText
        }
        let segs = HLSLadder.segments(in: listText, base: base)
        guard !segs.isEmpty else {
            // 一点分片都没有：转码还没完成那种是真没内容
            return listText.contains("#EXTINF") ? .ok : .dead
        }
        // 只探前 3 段：第一段常常落在另一台 CDN 上，盯着它一个容易冤枉整条流
        var sawUnknown = false
        for seg in segs.prefix(3) {
            switch await probeOneSegment(seg, cookie: ck) {
            case .ok: return .ok
            case .dead: continue
            case .unknown: sawUnknown = true
            }
        }
        return sawUnknown ? .unknown : .dead
    }

    /// 分片取开头 1KB。先按 115 网页播放器那套头发；被拒就换最朴素的一套再来一趟
    /// （CDN 见到 Origin / Cookie 有时反而拒，脾气跟 115 自己的网关正好相反）。
    private func probeOneSegment(_ url: URL, cookie: String) async -> SegmentVerdict {
        var sawUnknown = false
        // 三趟：① 照 115 网页播放器那套头 ② 只留 UA 的最朴素一套
        // ③ 连 Range 都不带（有的 CDN 见「范围请求」就回 403，播放器整段拉反而给）
        for round in 0..<3 {
            var req = URLRequest(url: url)
            if round == 0 {
                applyPlayerHeaders(&req, url: url, cookie: cookie)
            } else if round == 1 {
                req.setValue(Cloud115.desktopUA, forHTTPHeaderField: "User-Agent")
                req.setValue("https://115.com/", forHTTPHeaderField: "Referer")
                req.setValue("*/*", forHTTPHeaderField: "Accept")
                req.timeoutInterval = 10
            } else {
                req.setValue(Cloud115.desktopUA, forHTTPHeaderField: "User-Agent")
                req.setValue("*/*", forHTTPHeaderField: "Accept")
                req.timeoutInterval = 15
            }
            if round < 2 { req.setValue("bytes=0-1023", forHTTPHeaderField: "Range") }
            guard let (data, resp) = try? await session.data(for: req),
                  let http = resp as? HTTPURLResponse else {
                sawUnknown = true
                continue
            }
            switch http.statusCode {
            case 200, 206:
                // 空包不算通：有的 CDN 拿 200 + 0 字节糊弄范围请求
                if !data.isEmpty { return .ok }
                sawUnknown = true
            case 416:
                // 服务器不做范围请求，但文件在那儿：播放器整段拉就行
                return .ok
            case 401, 403, 404, 410:
                continue
            default:
                sawUnknown = true
            }
        }
        return sawUnknown ? .unknown : .dead
    }

    /// true = 这条流值得交给播放器；false = 分片确实被拒
    private func segmentProbe(_ master: URL, cookie: String) async -> Bool {
        await segmentVerdict(master, cookie: cookie) != .dead
    }

    private func fetchText(_ url: URL, cookie: String) async -> String? {
        let ck = savedCookie ?? cookie
        var req = URLRequest(url: url)
        applyPlayerHeaders(&req, url: url, cookie: ck)
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200 || http.statusCode == 206
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func headOK(_ url: URL, cookie: String) async -> Bool {
        let ck = savedCookie ?? cookie
        if await headOnce(url, cookie: ck) { return true }
        guard !ck.isEmpty else { return false }
        // 跟探针同一个道理：CDN 只认签名时不带 Cookie 就通，通一次就记住口径
        if await headOnce(url, cookie: "") {
            setRelayDropCookie(true)
            return true
        }
        return false
    }

    private func headOnce(_ url: URL, cookie: String) async -> Bool {
        var req = URLRequest(url: url)
        applyPlayerHeaders(&req, url: url, cookie: cookie)
        if cookie.isEmpty { req.setValue(nil, forHTTPHeaderField: "Cookie") }
        req.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
        // 这条以前没设超时，吃的是会话默认的 15 秒：
        // 一条死地址就能把整条取流链的 12.5 秒预算吃光，
        // 排在后面的官方直链和网页内核根本没机会跑。
        req.timeoutInterval = 6
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse else { return false }
        return (http.statusCode == 200 || http.statusCode == 206) && !data.isEmpty
    }

    func clearPlayCache() {
        cacheLock.lock()
        playCache.removeAll()
        cacheLock.unlock()
    }

    // MARK: - 取流过程记录（失败卡片上的「检测详情」照它写）

    /// 最近一次取流的真实过程。
    ///
    /// 播不动时屏幕上只有一句「这条流打不开」，人和我都只能猜。这里把
    /// 「115 给了哪几类地址、探针实际回了什么码、回包里是什么样的内容类型」
    /// 逐条记下来，播放页失败卡片把这段原文摊开——一眼能看出是转码还没完、
    /// 被网关拦了、还是取到的根本不是视频文件。
    private let traceLock = NSLock()
    private var traceLines: [String] = []

    func clearTrace() {
        traceLock.lock()
        traceLines.removeAll()
        traceLock.unlock()
    }

    func noteTrace(_ line: String) {
        let clean = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        traceLock.lock()
        traceLines.append(clean)
        if traceLines.count > 30 { traceLines.removeFirst(traceLines.count - 30) }
        traceLock.unlock()
    }

    var streamTrace: [String] {
        traceLock.lock()
        defer { traceLock.unlock() }
        return traceLines
    }

    /// 把一条地址缩成「域名 + 尾巴」：诊断要看得懂，又不能把整条带签名的地址贴出来
    static func shortURL(_ s: String) -> String {
        guard let u = URL(string: s), let h = u.host else { return s.hasPrefix("http") ? "（不是 http 地址）" : s }
        let p = u.path
        let tail = p.count > 30 ? "…" + String(p.suffix(26)) : p
        return h + tail + (u.query == nil ? "" : "?…")
    }

    /// 探一条地址到底回了什么：状态码 / 内容类型 / 拿到多少字节 / 有没有被跳到别处。
    /// 这是排查「打不开」最要紧的一条证据——`.m3u8` 被跳到网页、`text/html` 被当成
    /// 视频喂给内核、`application/x-bittorrent` 说明取到的是种子不是片，全都能看出来。
    func probeAddress(_ url: URL, cookie: String? = nil, range: String = "bytes=0-65535") async -> String {
        let ck = cookie ?? savedCookie ?? ""
        var s = await probeOnce(url, cookie: ck, range: range, dropCookie: false)
        // 115 的媒体 CDN 有个反直觉的脾气：它只核 URL 里那串签名（t= / s= / k=），
        // 见到 Cookie 反而当成「跨站请求」直接 403。表现是固定 4xx、回包只有几十到
        // 几百字节、Content-Type 还写着 video/mp4 —— 看着像「文件坏了」，其实是身份带多了。
        // 所以 4xx 先原样走一轮，不通就把 Cookie 摘掉再来一轮；通了就记住这套口径，
        // 后面本地中转也照这个去取，不然探通了、放的时候还是 403。
        if s.hasPrefix("HTTP 4"), !ck.isEmpty {
            let second = await probeOnce(url, cookie: "", range: range, dropCookie: true)
            if second.hasPrefix("HTTP 200") || second.hasPrefix("HTTP 206") {
                setRelayDropCookie(true)
                return second + " · 去掉 Cookie 才通"
            }
            s += " · 去 Cookie 重试：\(second)"
        }
        return s
    }

    /// 探一次的原始结果。dropCookie 那趟连 Cookie 头都不发。
    private func probeOnce(_ url: URL, cookie: String, range: String, dropCookie: Bool) async -> String {
        var req = URLRequest(url: url)
        applyPlayerHeaders(&req, url: url, cookie: cookie)
        if dropCookie { req.setValue(nil, forHTTPHeaderField: "Cookie") }
        req.setValue(range, forHTTPHeaderField: "Range")
        req.timeoutInterval = 6
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse else {
            return "连不上（超时 / 被掐）"
        }
        let type = http.value(forHTTPHeaderField: "Content-Type") ?? "?"
        let len = http.value(forHTTPHeaderField: "Content-Length") ?? "?"
        var s = "HTTP \(http.statusCode) · \(type) · 实收 \(data.count)B · 声明长 \(len)"
        if let final = http.url?.absoluteString, final != url.absoluteString {
            s += " · 跳到 \(Cloud115.shortURL(final))"
        }
        // 4xx 的小回包多半就是 115 写的一句话。以前这里只报状态码和字节数，
        // 屏幕上「HTTP 403 · video/mp4 · 83B」谁也看不懂那 83 字节是「文件不存在」
        // 还是「签名不对」，只能靠猜。现在原文带出来，一眼就能定性。
        if http.statusCode >= 400, !data.isEmpty, data.count <= 800,
           let raw = String(data: data, encoding: .utf8) {
            let body = Cloud115.plain(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty {
                s += " · 回包「\(body.prefix(160))」"
            }
        }
        return s
    }

    /// 一条探针回执是不是「真能取到东西」：200/206 且实收不为 0。
    static func probeIsAlive(_ note: String) -> Bool {
        guard note.hasPrefix("HTTP 200") || note.hasPrefix("HTTP 206") else { return false }
        return !note.contains("实收 0B")
    }

    /// 播不动时用来「换一类地址」重试的一档。
    ///
    /// 以前重试就是把同一批接口再问一遍，地址类型一个字没变，失败当然一模一样。
    /// 这里按类型分开取，每一档都是另一种地址：转码清单行不通就试原档，
    /// 原档探不通就试官方下载直链，再不行借 115 自己的页面内核问一次。
    enum StreamKind: String, Equatable {
        case origin    // 原档直链（不依赖转码，4K 原画质）
        case download  // 115 官方下载直链
        case manifest  // 115 自己的 HLS 清单
        case web       // 借 115 自己的网页内核问一次

        var title: String {
            switch self {
            case .origin: return "原档直链"
            case .download: return "官方直链"
            case .manifest: return "115 清单"
            case .web: return "115 网页内核"
            }
        }
    }

    /// 按指定类型取一条能播的地址；取不到返回 nil（过程写进 streamTrace）。
    func forcedStream(pickcode: String, kind: StreamKind) async -> URL? {
        guard !pickcode.isEmpty else { return nil }
        clearTrace()
        noteTrace("按类型重取：\(kind.rawValue)")
        guard let cookie = await readyCookie(), !cookie.isEmpty else {
            noteTrace("没有可用登录态")
            return nil
        }
        var raw: URL?
        switch kind {
        case .origin:
            let m = await videoMeta(pickcode: pickcode, fresh: true)
            if let m {
                noteTrace("115 口径：\(m.res) · file_status \(m.status) · 转码档 \(m.definitions.count) 条")
                if m.originURL.isEmpty {
                    noteTrace("115 没给原档直链")
                } else if let o = URL(string: m.originURL), o.scheme?.hasPrefix("http") == true {
                    let probe = await probeAddress(o, cookie: cookie)
                    noteTrace("原档直链：\(probe)")
                    if await headOK(o, cookie: cookie) { raw = o }
                }
            } else {
                noteTrace("115 没回播放信息")
            }
        case .download:
            if let u = try? await directDownloadURL(pickcode: pickcode, cookie: cookie) {
                let dlNote = await probeAddress(u, cookie: cookie)
                noteTrace("官方直链：\(dlNote)")
                if await headOK(u, cookie: cookie) { raw = u }
            } else {
                noteTrace("官方直链没换到")
            }
        case .manifest:
            if let h = Cloud115.hlsURL(pickcode: pickcode) {
                let p = await probePlaylist(h, cookie: cookie)
                noteTrace("清单：\(p.note.isEmpty ? "没回包" : Cloud115.plain(p.note))")
                if p.result == .ok { raw = h }
            }
        case .web:
            raw = (try? await webPlayURL(pickcode: pickcode, cookie: cookie, onPhase: nil)).flatMap { $0 }
        }
        guard let raw else {
            noteTrace("这一档没取到可用地址")
            return nil
        }
        remember(pickcode, raw)
        let final = await relayed(raw)
        // 终态门禁：交给播放内核的就是**这条**地址（多半是本机中转那条 127.0.0.1）。
        // 以前只探了上游裸地址，.web 这一档连探都不探——于是把一条对原生请求必然
        // 403 空包的地址当中转地址交出去，内核一开就是 `Failed to open`，
        // 屏幕上只剩一句「这条流打不开」。探到被按住就别交，交给上层换内核播。
        let gate = await probeAddress(final)
        noteTrace("终态探针：\(gate)")
        if Cloud115.isBlockedNote(gate) {
            noteTrace("这一档被 115 按住了（403 空包），换下一档")
            Cloud115.nativeBlockedThisRun = true
            return nil
        }
        return final
    }

    /// 探针回执是不是「115 把这条请求按住了」：4xx + 实收 0 字节。
    ///
    /// 只在两个条件同时成立时才认：115 拒绝时给的是 `403 · text/plain · 0 字节`；
    /// 真视频的 4xx（比如 416 越界）会带内容长度，不能一概当被拦。
    static func isBlockedNote(_ note: String) -> Bool {
        guard note.contains("HTTP 4") else { return false }
        return note.contains("实收 0B")
    }

    /// 播放中卡住时用：清缓存重取一条新流（115 的签名有时会中途失效）
    func freshStream(pickcode: String) async -> URL? {
        clearPlayCache()
        return try? await playURL(pickcode: pickcode, skipCache: true)
    }

    /// 播放 115 链接时要带的请求头（UA 里别放逗号，播放内核按逗号切头）
    static let playerUA = "Mozilla/5.0 (iPad; CPU OS 16_5 like Mac OS X) AppleWebKit/605.1.15 Version/16.5 Mobile/15E148 Safari/604.1"

    /// 扫码登录用的那个浏览器身份。115 把登录态跟它绑在一起，
    /// 所以取流、列目录、播放内核的 UA 全部沿用它，不能中途换成 iPad 的。
    /// 注意：mpv 按逗号切分请求头，这条 UA 里不能有逗号。
    static let desktopUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    /// 直连播放时要带的请求头。**只有中转起不来的时候才会用到**：
    /// 115 把清单签名绑在「要清单那个人」的身份上，而这里塞给内核的 UA 必然和
    /// 签清单时那份不完全一致（内核按逗号切头，逗号只能换成空格），
    /// 于是清单 200、分片全 403。所以正常路径已经改成走 HLSRelay。
    var playbackHeaders: String? {
        guard let cookie = savedCookie, !cookie.isEmpty else { return nil }
        let safeCookie = cookie.replacingOccurrences(of: ",", with: ";")
        // 不带 Origin：它是发给 115 接口的，CDN 那头见到跨源 Origin 会直接拒
        return MPVHeader.join([
            MPVHeader.field("User-Agent", ua),
            MPVHeader.field("Cookie", safeCookie),
            MPVHeader.field("Referer", "https://115.com/")
        ])
    }

    /// 本地中转取上游用的那份请求头。
    /// 这里是 URLSession 发请求，没有「逗号切头」这回事，
    /// UA 一律原封不动照登录那一刻的身份发——115 认的就是这个。
    ///
    /// 但媒体 CDN 是另一套：它只核 URL 里的签名，见到 Cookie 反而当成跨站请求
    /// 回 403。这个口径不能猜，由探针实际试出来（探到「去掉 Cookie 才通」就置位），
    /// 置位之后中转取上游也照这个来——不然探通了、放的时候照样黑。
    var relayHeaders: [String: String] {
        let cookie = (savedCookie ?? "").replacingOccurrences(of: ",", with: ";")
        var out: [String: String] = [
            "User-Agent": ua,
            "Referer": "https://115.com/",
            "Accept": "*/*",
            "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.8"
        ]
        if !cookie.isEmpty, !relayDropCookie { out["Cookie"] = cookie }
        return out
    }

    private let relayModeLock = NSLock()
    private var relayDropCookieValue = false
    /// 媒体 CDN 不认 Cookie：探针试出来的，不是写死的
    var relayDropCookie: Bool {
        relayModeLock.lock(); defer { relayModeLock.unlock() }
        return relayDropCookieValue
    }
    func setRelayDropCookie(_ on: Bool) {
        relayModeLock.lock(); relayDropCookieValue = on; relayModeLock.unlock()
    }

    /// 115 的 HLS / 原档一律改走本机中转。
    ///
    /// **中转被「停用」这一层不再拦取流**：115 的清单交给播放内核直连是必死的
    /// （内核的 http-header-fields 按逗号切分，带不上签清单那份 UA/Cookie，
    /// 表现就是 `Input/output error`、`mime type is not rfc8216 compliant`、
    /// `Empty segment`、一帧画面都没有）。再差的中转也比直连强，
    /// 所以停用只保留成诊断信息，不再影响这条判断。
    func relayed(_ url: URL) async -> URL {
        guard HLSRelay.wantsRelay(url) else { return url }
        if let local = await HLSRelay.shared.playlistURL(upstream: url) { return local }
        // 端口还没起来：再等一轮。这里宁可多等半秒，也别把裸地址交给内核。
        try? await Task.sleep(nanoseconds: 300_000_000)
        if let local = await HLSRelay.shared.playlistURL(upstream: url) { return local }
        return url
    }

    /// 硬版：只许出中转地址，中举起不来就报错。
    /// 取流主链走这条——把裸的 115 地址交给内核是必死（见上面那段注释），
    /// 宁可明说「中转没起来」，也不让它黑屏一次再让人猜。
    func relayedOrThrow(_ url: URL) async throws -> URL {
        guard HLSRelay.wantsRelay(url) else { return url }
        if let local = await HLSRelay.shared.playlistURL(upstream: url) { return local }
        try? await Task.sleep(nanoseconds: 400_000_000)
        if let local = await HLSRelay.shared.playlistURL(upstream: url) { return local }
        try? await Task.sleep(nanoseconds: 600_000_000)
        if let local = await HLSRelay.shared.playlistURL(upstream: url) { return local }
        throw Cloud115Error.relayDown
    }

    /// 只要一条「原档 MP4 的裸签名地址」，不做任何可用性探测。
    ///
    /// 原生这边探它一定是 403——115 的网关现在只认浏览器那条网络栈。可这条地址
    /// 本身是对的：同一个 cookie、同一个文件，交给 App 里的浏览器内核去取就 200。
    /// 所以这一条专门留给「115 网页内核播」当第二条地址用（4K 刚离线完还没转码时，
    /// 转码清单是空的，能放的反而是它）。
    func rawOriginURL(pickcode: String) async -> URL? {
        let pc = pickcode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pc.isEmpty else { return nil }
        guard let m = await videoMeta(pickcode: pc) else { return nil }
        guard m.originURL.lowercased().hasPrefix("http") else { return nil }
        return URL(string: m.originURL)
    }
}
