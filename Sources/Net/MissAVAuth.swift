import Foundation
import UIKit
import WebKit

/// missav 登录状态
enum MissAVAuthState: String {
    case unknown
    case checking
    case loggedIn
    case loggedOut
    case failed

    var label: String {
        switch self {
        case .unknown:   return "还没检查"
        case .checking:  return "正在检查…"
        case .loggedIn:  return "已登录"
        case .loggedOut: return "未登录"
        case .failed:    return "登录失效"
        }
    }
}

/// missav 的登录/会话管理。
///
/// 为什么这一套和片源站那边不一样：
/// missav 整站挂在 Cloudflare 后面，直接发 HTTP 请求会被挡（403 挑战页），
/// 所以「登录」这件事只能在真浏览器内核里做——加载页面、把账号密码填进表单、点提交，
/// 然后把站点发下来的会话 cookie 存起来，播放时带给播放内核和抓流用的浏览器。
///
/// 登录一次，之后：抓片源页的浏览器、播放器的分片请求，都带着这份会话。
@MainActor
final class MissAVAuth: ObservableObject {

    static let shared = MissAVAuth()

    @Published private(set) var state: MissAVAuthState = .unknown
    @Published private(set) var statusText: String = "还没检查过"
    @Published private(set) var busy = false
    @Published private(set) var currentEmail: String?

    /// 登录页候选：先按首页上真实找到的入口走，找不到才用这些兜底
    private static let loginPaths = ["/cn/users/sign_in", "/users/sign_in", "/cn/login", "/login"]
    private static let homePath = "/cn"

    private var lastVerified = Date.distantPast
    private var lastAttempt = Date.distantPast
    private var loginInFlight: Task<Bool, Never>?
    private var launchChecked = false

    private init() {
        // 随包那个号：第一次启动塞进池子，密码进钥匙串，后面自动登录就靠它
        MissAVSeed.applyIfNeeded()
        currentEmail = MissAVAccountPool.shared.activeAccount?.email
        if MissAVAccountPool.shared.liveCookie.isEmpty {
            state = .unknown
            statusText = "还没登录过"
        } else {
            state = .unknown
            statusText = "已存着一次登录，待确认"
        }
    }

    // MARK: - 对外

    /// 当前会话 cookie（播放请求、抓流都用它）
    var cookie: String { MissAVAccountPool.shared.liveCookie }

    var isLoggedIn: Bool { state == .loggedIn }

    var hasSession: Bool { !cookie.isEmpty }

    /// 一句话说明，给设置页和诊断用
    var summary: String {
        if let e = currentEmail, !e.isEmpty, state == .loggedIn {
            return "已登录 \(e)"
        }
        return statusText
    }

    /// App 启动时调用：有记住的号就悄悄确认一下，没会话就自动登一个。
    /// 只跑一次，失败也不打扰用户。
    func autoLoginOnLaunch() async {
        guard !launchChecked else { return }
        launchChecked = true
        guard MissAVAccountPool.shared.autoLoginEnabled else { return }
        _ = await ensureLoggedIn(force: false, quiet: true)
    }

    /// 确保手上有一份可用会话。
    /// - force: 忽略「刚查过」的缓存，强制去站上问一次
    /// - quiet: 静默模式，不驱动界面上的忙碌状态（启动时用）
    @discardableResult
    func ensureLoggedIn(force: Bool = false, quiet: Bool = false) async -> Bool {
        if !force {
            if state == .loggedIn, Date().timeIntervalSince(lastVerified) < 300 { return true }
            // 刚失败过就别一进来就去撞一次，省得把配额耗在没用的检查上
            if state == .loggedOut || state == .failed, Date().timeIntervalSince(lastAttempt) < 120 { return false }
        }
        lastAttempt = Date()
        // 同一个时间只跑一条登录链，别几个页面同时开浏览器
        if let t = loginInFlight { return await t.value }

        let task = Task<Bool, Never> { [weak self] in
            guard let self else { return false }
            return await self.runEnsure(force: force, quiet: quiet)
        }
        loginInFlight = task
        let ok = await task.value
        loginInFlight = nil
        return ok
    }

    private func runEnsure(force: Bool, quiet: Bool) async -> Bool {
        if !quiet { busy = true }
        defer { if !quiet { busy = false } }

        // 1｜手上有会话：先去站上确认还活着
        if !cookie.isEmpty {
            if await verify() { return true }
        } else {
            state = .loggedOut
            statusText = "还没登录"
        }

        guard MissAVAccountPool.shared.autoLoginEnabled else {
            state = .loggedOut
            statusText = "未登录（自动登录已关）"
            return false
        }

        // 账号防护：冷却中 / 今天自动重登到顶，就停手，别一遍遍去撞 Cloudflare
        let gate = AccountShield.shared.canAutoLogin(.missav)
        guard gate.ok else {
            state = .loggedOut
            statusText = gate.reason
            AccountShield.shared.log("MissAV", "自动重登被挡：\(gate.reason)", level: "block")
            return false
        }
        AccountShield.shared.noteAttempt(.missav)

        // 2｜池里有记住密码的号：按「最久没用」挨个试
        var tried = Set<UUID>()
        while let acc = MissAVAccountPool.shared.nextCandidate(excluding: tried) {
            tried.insert(acc.id)
            guard let pass = MissAVAccountPool.shared.password(for: acc.id), !pass.isEmpty else { continue }
            if await login(email: acc.email, password: pass, remember: true, quiet: true) {
                return true
            }
            if !MissAVAccountPool.shared.autoSwitchEnabled { break }
        }

        // 3｜池是空的但有记住的号（老版本迁移过来的那种）
        if tried.isEmpty,
           let acc = MissAVAccountPool.shared.accounts.first,
           let pass = MissAVAccountPool.shared.password(for: acc.id), !pass.isEmpty {
            if await login(email: acc.email, password: pass, remember: true, quiet: true) {
                return true
            }
        }

        if state != .failed {
            state = .loggedOut
            statusText = "未登录：没有能自动登的号，去「MissAV 账号」里加一个"
        }
        return false
    }

    /// 去站上确认这份会话还在不在
    @discardableResult
    func verify() async -> Bool {
        guard !cookie.isEmpty else {
            state = .loggedOut
            statusText = "还没登录"
            return false
        }
        let browser = MissAVBrowser()
        defer { browser.close() }

        for host in MissAVSource.hosts {
            guard let url = URL(string: host + Self.homePath) else { continue }
            guard await browser.load(url, timeout: 22) else {
                state = .failed
                statusText = browser.lastGuardError.isEmpty ? "missav 这会儿打不开" : browser.lastGuardError
                return false
            }
            let info = await waitForState(browser, seconds: 18) { $0.settled }
            guard let info else { continue }
            if info.loggedIn {
                lastVerified = Date()
                state = .loggedIn
                statusText = "已登录"
                let live = await browser.cookieHeader()
                if !live.isEmpty {
                    MissAVAccountPool.shared.stashCurrentSession()
                    if let id = MissAVAccountPool.shared.activeID {
                        MissAVAccountPool.shared.setCookies(live, for: id)
                        MissAVAccountPool.shared.markSuccess(id)
                    }
                    CredentialVault.set(live, key: MissAVAccountPool.liveCookieKey)
                }
                return true
            }
            // 明确是未登录，就不用再换域名了
            if info.settled { break }
        }
        state = .loggedOut
        statusText = "登录态没了，要用账号密码重登一次"
        return false
    }

    /// 账号密码登录（走真浏览器内核，能过站点的人机校验）
    @discardableResult
    func login(email: String, password: String, remember: Bool = true, quiet: Bool = false) async -> Bool {
        let mail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !mail.isEmpty, !password.isEmpty else { return false }
        if !quiet {
            busy = true
            state = .checking
            statusText = "正在登录…"
        }
        defer { if !quiet { busy = false } }

        let account = MissAVAccountPool.shared.add(email: mail, password: remember ? password : "", source: "账号密码")

        // 登录要从干净状态开始：旧会话先存回它自己的号上，再从浏览器里清掉。
        // 不清的话，一个已登录的旧号会让「拿新号登录」直接判成功，把会话记错人。
        MissAVAccountPool.shared.stashCurrentSession()
        await MissAVBrowser.clearCookies()

        let browser = MissAVBrowser()
        defer { browser.close() }

        var entry: String?
        var usedHost = MissAVSource.hosts.first ?? "https://missav.ws"

        // ① 先开首页，从页面里找真实的登录入口；顺带看是不是本来就已经登着了
        for host in MissAVSource.hosts {
            guard let url = URL(string: host + Self.homePath) else { continue }
            guard await browser.load(url, timeout: 22) else {
                state = .failed
                statusText = browser.lastGuardError.isEmpty ? "missav 这会儿打不开" : browser.lastGuardError
                return false
            }
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            let home = await waitForState(browser, seconds: 20)
            guard let home else { continue }
            if home.loggedIn {
                return await finishLogin(browser, accountID: account?.id, email: mail, remember: remember, password: password)
            }
            if !home.loginHref.isEmpty { entry = home.loginHref }
            usedHost = host
            break
        }

        // ② 登录页：先用页面上找到的，找不到用兜底路径
        var candidates: [String] = []
        if let e = entry, e.lowercased().hasPrefix("http") { candidates.append(e) }
        for p in Self.loginPaths { candidates.append(usedHost + p) }

        var formReady = false
        for page in candidates {
            guard let url = URL(string: page) else { continue }
            guard await browser.load(url, timeout: 20) else {
                state = .failed
                statusText = browser.lastGuardError.isEmpty ? "missav 这会儿打不开" : browser.lastGuardError
                return false
            }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if let info = await waitForState(browser, seconds: 12, test: { $0.pwd == 1 || $0.settled }) {
                if info.loggedIn {
                    return await finishLogin(browser, accountID: account?.id, email: mail, remember: remember, password: password)
                }
                if info.pwd == 1 { formReady = true; break }
            }
        }

        guard formReady else {
            state = .failed
            statusText = "没找到登录表单：可能是站点改了登录方式，或者这会儿在过人机校验"
            markFail(account?.id, "没找到登录表单")
            return false
        }

        // ③ 填表 + 提交
        let filled = await browser.fillLogin(email: mail, password: password)
        guard filled.user > 0, filled.pwd > 0 else {
            state = .failed
            statusText = "登录表单的结构没认出来，换「网页登录」手动登一次"
            markFail(account?.id, "表单没认出来")
            return false
        }
        await browser.submitLogin()

        // ④ 等结果
        let deadline = Date().addingTimeInterval(30)
        var lastInfo: MissAVPageInfo?
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let info = await browser.pageInfo() else { continue }
            lastInfo = info
            if info.loggedIn {
                return await finishLogin(browser, accountID: account?.id, email: mail, remember: remember, password: password)
            }
            if !info.err.isEmpty {
                // 有明确的报错：密码不对这类，直接结束，别在这儿空等
                break
            }
        }

        let reason = (lastInfo?.err.isEmpty == false) ? (lastInfo?.err ?? "") : "站点没给会话，可能账号密码不对，或在过人机校验"
        state = .failed
        statusText = "登录没成功：\(reason)"
        markFail(account?.id, reason, hard: !(lastInfo?.err.isEmpty ?? true))
        return false
    }

    /// 网页登录：用户在打开的浏览器里自己登，登完抓会话
    @discardableResult
    func adopt(from web: WKWebView, email: String? = nil) async -> Bool {
        let cookies = await MissAVBrowser.cookies(of: web)
        let header = MissAVBrowser.cookieHeader(from: cookies)
        guard !header.isEmpty else {
            state = .failed
            statusText = "没抓到会话：是不是还没登进去？"
            return false
        }
        let browser = MissAVBrowser(attach: web)
        let info = await browser.pageInfo()
        let stillLoginPage = info?.onLoginPage ?? true
        let hasPwdField = (info?.pwd ?? 0) == 1
        guard !stillLoginPage, !hasPwdField else {
            state = .loggedOut
            statusText = "还停在登录页，登进去之后再来点完成"
            return false
        }
        let guess = email ?? info?.email ?? self.currentEmail
        let acc = MissAVAccountPool.shared.commitWebLogin(email: guess, cookie: header)
        currentEmail = acc?.email ?? guess
        lastVerified = Date()
        state = .loggedIn
        statusText = "已登录"
        return true
    }

    /// 网页登录完成后，从网页里读到的邮箱（站点页面上那个）
    func noteEmail(_ mail: String?) {
        guard let mail, !mail.isEmpty else { return }
        currentEmail = mail
    }

    /// 切到池里某个号：把它自己的会话灌回浏览器
    func activate(_ id: UUID) async {
        MissAVAccountPool.shared.stashCurrentSession()
        guard let acc = MissAVAccountPool.shared.accounts.first(where: { $0.id == id }) else { return }
        MissAVAccountPool.shared.setActiveID(id)
        currentEmail = acc.email

        let saved = MissAVAccountPool.shared.cookies(for: id)
        if saved.isEmpty {
            // 这个号还没会话：有密码就直接登
            if let pass = MissAVAccountPool.shared.password(for: id), !pass.isEmpty {
                _ = await login(email: acc.email, password: pass, remember: true)
            } else {
                state = .loggedOut
                statusText = "这个号还没登录过，点「重新登录」或用网页登录"
            }
            return
        }
        await MissAVBrowser.installCookies(saved)
        CredentialVault.set(saved, key: MissAVAccountPool.liveCookieKey)
        CredentialVault.set(id.uuidString, key: MissAVAccountPool.liveAccountKey)
        _ = await verify()
    }

    /// 退出：清会话 + 清站点的 cookie（记住的密码保留，方便再登）
    func signOut(clearPassword: Bool = false) async {
        MissAVAccountPool.shared.clearLiveSession()
        await MissAVBrowser.clearCookies()
        if clearPassword, let id = MissAVAccountPool.shared.activeID {
            MissAVAccountPool.shared.setPassword("", for: id)
        }
        state = .loggedOut
        statusText = "已退出登录"
        currentEmail = MissAVAccountPool.shared.activeAccount?.email
        lastVerified = .distantPast
    }

    // MARK: - 内部

    /// 登录成功后的收尾：登记会话、存密码（要记的话）
    private func finishLogin(_ browser: MissAVBrowser, accountID: UUID?, email: String, remember: Bool, password: String) async -> Bool {
        let header = await browser.cookieHeader()
        guard !header.isEmpty else {
            state = .failed
            statusText = "登进去了但没拿到会话，再试一次"
            return false
        }
        let existing: MissAVAccount? = accountID.flatMap { id in
            MissAVAccountPool.shared.accounts.first(where: { $0.id == id })
        }
        let acc = existing
            ?? MissAVAccountPool.shared.add(email: email, password: remember ? password : "", source: "账号密码")
        if let acc {
            if remember, !password.isEmpty { MissAVAccountPool.shared.setPassword(password, for: acc.id) }
            MissAVAccountPool.shared.commitLogin(id: acc.id, cookie: header)
        } else {
            CredentialVault.set(header, key: MissAVAccountPool.liveCookieKey)
        }
        currentEmail = acc?.email ?? email
        CredentialVault.set(header, key: MissAVAccountPool.liveCookieKey)
        lastVerified = Date()
        state = .loggedIn
        statusText = "已登录"
        AccountShield.shared.noteSuccess(.missav)
        return true
    }

    private func markFail(_ id: UUID?, _ reason: String, hard: Bool = false) {
        AccountShield.shared.noteFailure(.missav, error: reason, hard: hard)
        guard let id else { return }
        MissAVAccountPool.shared.markFailure(id, error: reason, hard: hard)
    }

    /// 轮询页面状态，直到 test 通过或超时
    private func waitForState(_ browser: MissAVBrowser,
                              seconds: Double,
                              test: (MissAVPageInfo) -> Bool = { $0.settled }) async -> MissAVPageInfo? {
        let deadline = Date().addingTimeInterval(seconds)
        var last: MissAVPageInfo?
        while Date() < deadline {
            if let info = await browser.pageInfo() {
                last = info
                if info.loggedIn { return info }
                if test(info) { return info }
            }
            try? await Task.sleep(nanoseconds: 1_200_000_000)
        }
        return last
    }
}

/// 页面状态快照
struct MissAVPageInfo {
    var url: String = ""
    var title: String = ""
    var pwd: Int = 0
    var logout: Int = 0
    var loginHref: String = ""
    var challenge: Int = 0
    var err: String = ""
    var email: String = ""
    var fav: Int = 0

    /// 停在登录页（这种页面上出现收藏入口很正常，不能当已登录）
    var onLoginPage: Bool {
        let u = url.lowercased()
        return u.contains("sign_in") || u.contains("/login") || u.contains("sign_up")
    }

    /// 页面已经稳定下来了（不是人机校验中转页）
    var settled: Bool { challenge == 0 && !url.isEmpty }

    /// 已登录：出现登出入口，或者既没有密码框也没有登录入口
    var loggedIn: Bool {
        guard challenge == 0, !onLoginPage else { return false }
        if logout == 1 { return true }
        if pwd == 0 && loginHref.isEmpty && !title.isEmpty { return true }
        return false
    }
}

/// 一个藏在内存里的浏览器：加载页面、读状态、填表、抽 cookie。
/// 登录和确认登录态都用它——missav 只认真浏览器。
@MainActor
final class MissAVBrowser: NSObject, WKNavigationDelegate {

    private var web: WKWebView?
    private var external = false
    private var loadCont: CheckedContinuation<Void, Never>?
    private var timer: Timer?

    override init() {
        super.init()
        let cfg = WKWebViewConfiguration()
        // 用默认存储：和抓片源页的那个浏览器共享同一份 cookie，
        // 这里登好了，那边抓流就自带登录态。
        cfg.websiteDataStore = .default()
        if #available(iOS 14.0, *) {
            cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        }
        // 语义伪装：语言 / 平台 / 屏幕跟当前这套身份对上
        cfg.userContentController.addUserScript(WKUserScript(
            source: MissAVFingerprint.injectionSource,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ))
        let w = WKWebView(frame: CGRect(x: 0, y: 0, width: 400, height: 720), configuration: cfg)
        w.customUserAgent = MissAVFingerprint.ua
        w.navigationDelegate = self
        web = w
    }

    /// 挂到一个已经存在的网页上（网页登录完成后抓会话用）
    init(attach web: WKWebView) {
        super.init()
        self.web = web
        external = true
    }

    func close() {
        timer?.invalidate(); timer = nil
        finishLoad()
        guard !external else { return }
        web?.stopLoading()
        web?.navigationDelegate = nil
        web = nil
    }

    // MARK: - 加载

    /// 最近一次被防封拦住的原因（冷却中 / 配额用完），给界面显示
    private(set) var lastGuardError: String = ""

    /// 加载一个页面。返回 false 表示没发出去——被防封挡了，原话在 lastGuardError 里。
    func load(_ url: URL, timeout: Double = 22) async -> Bool {
        guard let web else { return false }
        do {
            try await MissAVGuard.shared.permit(.page)
        } catch {
            lastGuardError = error.localizedDescription
            return false
        }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            loadCont = c
            var req = URLRequest(url: url)
            req.timeoutInterval = timeout
            req.setValue(MissAVFingerprint.ua, forHTTPHeaderField: "User-Agent")
            req.setValue(MissAVFingerprint.acceptLanguage, forHTTPHeaderField: "Accept-Language")
            req.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
                         forHTTPHeaderField: "Accept")
            web.load(req)
            timer?.invalidate()
            timer = Timer.scheduledTimer(withTimeInterval: timeout, repeats: false) { [weak self] _ in
                Task { @MainActor in self?.finishLoad() }
            }
        }
        // 撞上人机校验就记一笔，让后续请求退避；正常就慢慢把计数退回去
        if let info = await pageInfo() {
            if info.challenge == 1 {
                await MissAVGuard.shared.noteBlocked()
            } else {
                await MissAVGuard.shared.noteOK()
            }
        }
        return true
    }

    private func finishLoad() {
        timer?.invalidate(); timer = nil
        if let c = loadCont { loadCont = nil; c.resume() }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finishLoad() }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finishLoad() }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finishLoad()
    }

    // MARK: - 读页面

    func pageInfo() async -> MissAVPageInfo? {
        let raw = await eval(Self.infoJS)
        guard let raw, let data = raw.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        var i = MissAVPageInfo()
        i.url = obj["url"] as? String ?? ""
        i.title = obj["title"] as? String ?? ""
        i.pwd = obj["pwd"] as? Int ?? 0
        i.logout = obj["logout"] as? Int ?? 0
        i.loginHref = obj["loginHref"] as? String ?? ""
        i.challenge = obj["challenge"] as? Int ?? 0
        i.err = obj["err"] as? String ?? ""
        i.email = obj["email"] as? String ?? ""
        i.fav = obj["fav"] as? Int ?? 0
        return i
    }

    /// 填表。返回填进去的字段数
    func fillLogin(email: String, password: String) async -> (user: Int, pwd: Int) {
        let e = Self.jsString(email)
        let p = Self.jsString(password)
        let js = """
        (function(){
          function visible(el){
            if (!el) return false;
            var r = el.getBoundingClientRect();
            return el.offsetParent !== null && r.width > 8 && r.height > 8;
          }
          function setVal(el, v){
            try {
              var proto = Object.getPrototypeOf(el);
              var d = Object.getOwnPropertyDescriptor(proto, 'value');
              if (d && d.set) d.set.call(el, v); else el.value = v;
            } catch (e) { el.value = v; }
            el.dispatchEvent(new Event('input', {bubbles:true}));
            el.dispatchEvent(new Event('change', {bubbles:true}));
            el.dispatchEvent(new Event('blur', {bubbles:true}));
          }
          function first(list){
            for (var i=0;i<list.length;i++){ if (visible(list[i])) return list[i]; }
            return list[0] || null;
          }
          var pwd = first(document.querySelectorAll('input[type=password]'));
          var cands = [];
          ['input[type=email]','input[name*=email i]','input[id*=email i]',
           'input[name*=user i]','input[id*=user i]','input[name*=login i]',
           'input[name*=account i]','input[autocomplete=username]'].forEach(function(s){
            document.querySelectorAll(s).forEach(function(el){ cands.push(el); });
          });
          if (!cands.length) {
            document.querySelectorAll('form input[type=text]').forEach(function(el){ cands.push(el); });
          }
          var user = first(cands);
          var n = 0;
          if (user) { setVal(user, \(e)); n++; }
          if (pwd) { setVal(pwd, \(p)); }
          return JSON.stringify({user: n, pwd: pwd ? 1 : 0});
        })();
        """
        let raw = await eval(js)
        guard let raw, let data = raw.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return (0, 0) }
        return (obj["user"] as? Int ?? 0, obj["pwd"] as? Int ?? 0)
    }

    /// 点提交：先点按钮（走站点自己的 JS 校验），没反应再直接提交表单
    func submitLogin() async {
        _ = await eval(Self.submitJS)
    }

    // MARK: - cookie

    func cookieHeader() async -> String {
        guard let web else { return "" }
        let list = await Self.cookies(of: web)
        return Self.cookieHeader(from: list)
    }

    static func cookies(of web: WKWebView) async -> [HTTPCookie] {
        await withCheckedContinuation { (c: CheckedContinuation<[HTTPCookie], Never>) in
            web.configuration.websiteDataStore.httpCookieStore.getAllCookies { c.resume(returning: $0) }
        }
    }

    /// 只留 missav 自己域的 cookie，会话排最前面
    static func cookieHeader(from list: [HTTPCookie]) -> String {
        let mine = list.filter { $0.domain.contains("missav") }
        guard !mine.isEmpty else { return "" }
        var parts: [String] = []
        var seen = Set<String>()
        let sorted = mine.sorted { a, b in
            let sa = a.name.contains("session") || a.name.contains("remember") || a.name.contains("token")
            let sb = b.name.contains("session") || b.name.contains("remember") || b.name.contains("token")
            if sa != sb { return sa && !sb }
            return a.name < b.name
        }
        for c in sorted {
            guard !c.value.isEmpty, !seen.contains(c.name) else { continue }
            seen.insert(c.name)
            parts.append("\(c.name)=\(c.value)")
        }
        return parts.joined(separator: "; ")
    }

    /// 切号时把某个号的会话灌回共享浏览器
    static func installCookies(_ header: String) async {
        await clearCookies()
        guard !header.isEmpty else { return }
        let store = WKWebsiteDataStore.default().httpCookieStore
        let pairs = parse(header)
        // 站点换过好几次域名，几个都塞上，哪个活着都能用
        let domains = SiteConfig.hosts("missav.hosts")
        for (name, value) in pairs {
            for d in domains {
                let props: [HTTPCookiePropertyKey: Any] = [
                    .name: name,
                    .value: value,
                    .path: "/",
                    .domain: "." + d,
                    .expires: Date().addingTimeInterval(14 * 86400)
                ]
                if let c = HTTPCookie(properties: props) {
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        store.setCookie(c) { cont.resume() }
                    }
                }
                // 宿主域也来一份，有的站点只认精确域
                var hostProps = props
                hostProps[.domain] = d
                if let c = HTTPCookie(properties: hostProps) {
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        store.setCookie(c) { cont.resume() }
                    }
                }
            }
        }
    }

    static func clearCookies() async {
        let store = WKWebsiteDataStore.default().httpCookieStore
        let all = await withCheckedContinuation { (c: CheckedContinuation<[HTTPCookie], Never>) in
            store.getAllCookies { c.resume(returning: $0) }
        }
        for c in all where c.domain.contains("missav") {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                store.delete(c) { cont.resume() }
            }
        }
    }

    static func parse(_ header: String) -> [(String, String)] {
        var out: [(String, String)] = []
        for piece in header.split(separator: ";") {
            let kv = piece.split(separator: "=", maxSplits: 1).map(String.init)
            guard kv.count == 2 else { continue }
            let k = kv[0].trimmingCharacters(in: .whitespaces)
            let v = kv[1].trimmingCharacters(in: .whitespaces)
            if !k.isEmpty, !v.isEmpty { out.append((k, v)) }
        }
        return out
    }

    // MARK: - JS

    private func eval(_ js: String) async -> String? {
        guard let web else { return nil }
        return await withCheckedContinuation { (c: CheckedContinuation<String?, Never>) in
            web.evaluateJavaScript(js) { value, _ in
                if let s = value as? String { c.resume(returning: s) }
                else if let v = value { c.resume(returning: "\(v)") }
                else { c.resume(returning: nil) }
            }
        }
    }

    private static func jsString(_ s: String) -> String {
        let data = try? JSONSerialization.data(withJSONObject: [s], options: [.fragmentsAllowed])
        // 直接编成 JSON 数组再取中间那段，避免手写转义出错
        if let data, let arr = String(data: data, encoding: .utf8), arr.count >= 2 {
            return String(arr.dropFirst().dropLast())
        }
        let escaped = s
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
        return "\"\(escaped)\""
    }

    private static let infoJS = """
    (function(){
      var html = document.documentElement ? document.documentElement.outerHTML : '';
      var body = document.body ? (document.body.innerText || '') : '';
      var t = body.slice(0, 6000);
      var out = {
        url: location.href,
        title: document.title || '',
        pwd: document.querySelector('input[type=password]') ? 1 : 0,
        logout: 0,
        loginHref: '',
        challenge: 0,
        err: '',
        email: '',
        fav: 0
      };
      if (/Just a moment|Checking your browser|cf-challenge|challenge-platform|Verify you are human|人机验证|正在验证/i.test(html)) {
        out.challenge = 1;
      }
      var links = document.querySelectorAll('a');
      for (var i = 0; i < links.length; i++) {
        var href = links[i].getAttribute('href') || '';
        var txt = (links[i].innerText || '').trim();
        if (/sign_out|logout|登出|ログアウト|退出登录/i.test(href + ' ' + txt)) out.logout = 1;
        if (!out.loginHref && /(sign_in|signin|\\/login)/i.test(href)) {
          out.loginHref = links[i].href || href;
        }
        if (/(favorite|mylist|bookmark|collection)/i.test(href)) out.fav = 1;
      }
      var m = t.match(/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}/);
      if (m) out.email = m[0];
      var err = t.match(/(密码|密碼|password|邮箱|郵箱|email)[^\\n]{0,24}(错误|不正確|不正确|无效|無效|invalid|incorrect|wrong)[^\\n]{0,24}/i)
             || t.match(/(invalid|incorrect|wrong)[^\\n]{0,24}(password|email|credentials)/i)
             || t.match(/(验证码|captcha)[^\\n]{0,24}(错误|不正确|invalid)/i);
      if (err) out.err = err[0].slice(0, 120);
      return JSON.stringify(out);
    })();
    """

    private static let submitJS = """
    (function(){
      function visible(el){
        var r = el.getBoundingClientRect();
        return el.offsetParent !== null && r.width > 6 && r.height > 6;
      }
      var btns = document.querySelectorAll('button, input[type=submit], [role=button]');
      for (var i = 0; i < btns.length; i++) {
        var b = btns[i];
        if (!visible(b)) continue;
        var t = ((b.innerText || b.value || '') + '').trim();
        if (/^(登录|登入|登錄|登陆|Sign in|Log in|Login|Submit)$/i.test(t) ||
            /登录|登入|登錄|登陆|sign in|log in/i.test(t)) {
          b.click();
          return 'click';
        }
      }
      var form = document.querySelector('form');
      if (form) {
        if (form.requestSubmit) { try { form.requestSubmit(); return 'submit'; } catch(e) {} }
        form.submit();
        return 'native';
      }
      return 'none';
    })();
    """
}
