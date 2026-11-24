import SwiftUI
import WebKit
import UIKit

// MARK: - 115 账号自动登录
//
// 填一次账号密码 → 存进钥匙串 → 之后 cookie 失效时 App 自己拿它重新登一次。
// 二维码不删，降成「备用方式」，主入口就是这一页。
//
// 为什么走官方登录页自动填表、而不是自己拼登录接口：
// 115 的密码登录带风控（协议勾选、滑块/短信验证、设备指纹），
// 自己拼接口在真机上十次有八次被判异常，还会把「需要验证」的锅甩给用户看不懂。
// 用官方页面填、官方页面提交，拿到的就是一份正常的网页登录态；
// 真弹验证时把页面亮出来过一次，之后又能长期自动。

struct Login115AccountView: View {

    /// 进来就自动跑（已保存账号密码时用）
    var autoRun: Bool = false
    var onUseQR: () -> Void = {}
    @Environment(\.dismiss) private var dismiss

    @State private var account: String = Cloud115Account.shared.account ?? ""
    @State private var password: String = ""
    @State private var editing = !Cloud115Account.shared.hasSaved
    @State private var phase: Phase = .idle
    @State private var lastFailText = ""
    @State private var tip = ""
    @State private var showWeb = false
    @State private var reloadKey = 0
    @State private var started = false

    private enum Phase: Equatable {
        case idle        // 填账号密码
        case running     // 正在自动登录
        case needUser    // 115 要验证，得他自己点一下
        case success
        case failed
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()

                ScrollView(showsIndicators: false) {
                    VStack(spacing: 16) {
                        header
                        form
                        // 登录一开始就把这个内嵌页挂上（收起只是缩到 1pt，不中断自动登录）
                        if phase == .running || phase == .needUser {
                            webArea
                                .frame(height: showWeb ? 400 : 1)
                                .opacity(showWeb ? 1 : 0.01)
                                .clipped()
                                .allowsHitTesting(showWeb)
                        }
                        statusArea
                        actions
                        qrHint
                        clearRow
                    }
                    .padding(.horizontal, 22)
                    .padding(.top, 8)
                    .padding(.bottom, 30)
                }
            }
            .navigationTitle("115 自动登录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("取消") { dismiss() }
                        .foregroundColor(Theme.dim)
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    if Cloud115Session.shared.isLoggedIn && phase != .running {
                        Button("已登录") { dismiss() }
                            .foregroundColor(Theme.gold)
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            guard !started else { return }
            started = true
            if password.isEmpty, let saved = Cloud115Account.shared.password, !saved.isEmpty {
                password = saved
            }
            // 进来先用包里那份登录态登一次。这个号有短信验证，密码那条路机器过不去，
            // 先走这一步，登上就直接收工，不让人对着密码框干等。
            if !Cloud115Session.shared.isLoggedIn {
                Task { @MainActor in
                    if await Cloud115PresetSession.shared.adopt(force: true) {
                        // 自动进来的（开机自动登）就直接关掉；人是来换账号的就留在这页，让他自己关
                        if autoRun { dismiss() }
                        return
                    }
                    if autoRun, Cloud115Account.shared.hasSaved {
                        start()
                    }
                }
            } else if autoRun {
                Task { @MainActor in
                    await Cloud115.shared.keepAlive(force: true)
                    if Cloud115.shared.isLoggedIn { dismiss() }
                }
            }
        }
    }

    // MARK: - 头部

    private var header: some View {
        VStack(spacing: 8) {
            HStack(spacing: 9) {
                Image(systemName: "key.horizontal.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(Theme.gold)
                Text("填一次，以后自动登")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(Theme.text)
                Spacer()
            }
            Text("账号密码存在这台设备的钥匙串里，只用来重新登录。登录态本身还在本机保险箱里跟着每次请求自动续期，正常用不用再填。")
                .font(.system(size: 12))
                .foregroundColor(Theme.dim)
                .lineSpacing(3)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14).fill(Theme.card))
    }

    // MARK: - 表单

    private var form: some View {
        VStack(spacing: 12) {
            if !editing {
                HStack(spacing: 10) {
                    Image(systemName: "person.crop.circle.badge.checkmark")
                        .font(.system(size: 16))
                        .foregroundColor(Theme.gold)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("已保存 \(Cloud115Account.shared.masked)")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(Theme.text)
                        Text("登录态失效时自动用这个账号重登")
                            .font(.system(size: 11))
                            .foregroundColor(Theme.dim)
                    }
                    Spacer()
                    Button("修改") {
                        editing = true
                        password = ""
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(Theme.gold)
                }
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 14).fill(Theme.card))
            } else {
                VStack(spacing: 10) {
                    field(icon: "person.fill", placeholder: "115 账号（手机号 / 邮箱）") {
                        TextField("", text: $account)
                            .keyboardType(.emailAddress)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .foregroundColor(Theme.text)
                            .font(.system(size: 14))
                    }
                    field(icon: "lock.fill", placeholder: "密码") {
                        SecureField("", text: $password)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .foregroundColor(Theme.text)
                            .font(.system(size: 14))
                    }
                }
            }
        }
    }

    private func field<Content: View>(icon: String, placeholder: String,
                                      @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 12))
                .foregroundColor(Theme.gold.opacity(0.85))
                .frame(width: 16)
            ZStack(alignment: .leading) {
                content()
            }
            .overlay(alignment: .leading) {
                if isFieldEmpty(placeholder) {
                    Text(placeholder)
                        .font(.system(size: 14))
                        .foregroundColor(Theme.dim.opacity(0.8))
                        .allowsHitTesting(false)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.card))
    }

    private func isFieldEmpty(_ placeholder: String) -> Bool {
        placeholder.contains("账号") ? account.isEmpty : password.isEmpty
    }

    // MARK: - 内嵌登录页（只在需要人工验证时露出来）

    private var webArea: some View {
        VStack(spacing: 6) {
            HStack {
                Text(phase == .needUser ? "115 要求验证 · 在下面完成一下" : "正在下面自动登录 · 不用你操作")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Theme.gold)
                Spacer()
                Button("收起") { showWeb = false }
                    .font(.system(size: 11))
                    .foregroundColor(Theme.dim)
            }
            LoginAutoWebView(account: account,
                             password: password,
                             reloadKey: reloadKey,
                             onStatus: { s in
                                 if !s.isEmpty { tip = s }
                                 // 账号防护：密码不对 / 要验证 / 连着两次没进去，都记下来，
                                 // 同一句只记一次，免得一次失败被回调刷成好几次
                                 let bad = s.contains("账号或密码") || s.contains("需要验证")
                                     || s.contains("登了两次没进去") || s.contains("账号异常")
                                 if bad, s != lastFailText {
                                     lastFailText = s
                                     let hard = s.contains("账号或密码") || s.contains("账号异常")
                                     AccountShield.shared.noteFailure(.cloud115, error: s, hard: hard)
                                 }
                             },
                             onLogin: { cookie in
                                 finish(cookie)
                             },
                             onNeedUser: {
                                 showWeb = true
                                 phase = .needUser
                             })
            .frame(height: 360)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.gold.opacity(0.35), lineWidth: 1))
        }
    }

    // MARK: - 状态

    private var statusArea: some View {
        Group {
            if phase == .running || phase == .needUser || phase == .success || phase == .failed {
                HStack(spacing: 8) {
                    if phase == .running { ProgressView().scaleEffect(0.6).frame(width: 14, height: 14) }
                    if phase == .success {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 12)).foregroundColor(.green)
                    }
                    if phase == .failed {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 12)).foregroundColor(.orange)
                    }
                    Text(tip.isEmpty ? defaultTip : tip)
                        .font(.system(size: 12))
                        .foregroundColor(phase == .success ? .green : (phase == .failed ? .orange : Theme.dim))
                        .lineSpacing(2)
                    Spacer(minLength: 0)
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 12).fill(Theme.card.opacity(0.7)))
            }
        }
    }

    private var defaultTip: String {
        switch phase {
        case .running: return "正在自动登录…"
        case .needUser: return "等你在下面完成验证"
        case .success: return "登录成功，登录态已存进本机"
        case .failed: return "没登上，检查下账号密码再试"
        case .idle: return ""
        }
    }

    // MARK: - 按钮

    private var actions: some View {
        VStack(spacing: 10) {
            Button {
                start()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "bolt.fill").font(.system(size: 12, weight: .semibold))
                    Text(phase == .running ? "登录中…" : "保存并自动登录")
                        .font(.system(size: 14, weight: .bold))
                }
                .foregroundColor(.black)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 13)
                .background(Capsule().fill(Theme.gold.opacity(canStart ? 1 : 0.4)))
            }
            .buttonStyle(.plain)
            .disabled(!canStart)

            if phase == .needUser || phase == .failed {
                Button {
                    reloadKey += 1
                    showWeb = true
                    phase = .running
                    tip = "重新走一遍…"
                } label: {
                    Text("重新打开登录页")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(Theme.gold)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(Capsule().stroke(Theme.gold.opacity(0.55), lineWidth: 1))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var canStart: Bool {
        phase != .running && !account.trimmingCharacters(in: .whitespaces).isEmpty
            && !password.isEmpty
    }

    private var clearRow: some View {
        Group {
            if Cloud115Account.shared.hasSaved {
                Button {
                    Cloud115Account.shared.clear()
                    account = ""
                    password = ""
                    editing = true
                    phase = .idle
                    tip = ""
                } label: {
                    Text("清除已保存的账号密码")
                        .font(.system(size: 11))
                        .foregroundColor(Theme.dim.opacity(0.7))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var qrHint: some View {
        HStack(spacing: 6) {
            Text("不想填密码？")
                .font(.system(size: 11))
                .foregroundColor(Theme.dim.opacity(0.8))
            Button("用二维码登录") { onUseQR() }
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(Theme.gold.opacity(0.9))
            Spacer()
        }
        .padding(.top, 2)
    }

    // MARK: - 动作

    private func start() {
        let a = account.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !a.isEmpty, !password.isEmpty else {
            phase = .failed
            tip = "账号和密码都得填上"
            return
        }
        // 账号防护：自动重登要过闸（冷却中 / 今天次数用完就别再往 115 撞）。
        // 手动点的放行，不然改完密码想立刻试一下还得先去解冷却，太绕。
        let gate = AccountShield.shared.canAutoLogin(.cloud115)
        if autoRun, !gate.ok {
            phase = .failed
            tip = "\(gate.reason)。不着急的话等一会儿，或者去「设置 → 账号防护」里手动解除。"
            AccountShield.shared.log("115 网盘", "自动重登被挡：\(gate.reason)", level: "block")
            return
        }
        if autoRun {
            AccountShield.shared.noteAttempt(.cloud115)
        }
        Cloud115Account.shared.save(account: a, password: password)
        editing = false
        phase = .running
        tip = "正在打开 115 登录页…"
        showWeb = true
        reloadKey += 1
    }

    private func finish(_ cookie: String) {
        // LoginAutoWebView 内部已经让 115 核对过一遍，这里只负责收尾
        Cloud115Account.shared.save(account: account.trimmingCharacters(in: .whitespacesAndNewlines),
                                    password: password)
        phase = .success
        tip = "登录成功 · 以后失效会自动用这个账号重登"
        AccountShield.shared.noteSuccess(.cloud115)
        AccountShield.shared.log("115 网盘", "登录成功，登录态已存进本机保险箱", level: "info")
        showWeb = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) { dismiss() }
    }
}

// MARK: - 内嵌自动登录页

/// 打开 115 官方登录页 → 自动切到「账号密码登录」→ 填表 → 提交 → 抓登录态。
/// 出现验证码 / 滑块就停下，把页面交给用户过一次。
struct LoginAutoWebView: UIViewRepresentable {
    let account: String
    let password: String
    let reloadKey: Int
    /// 设置页打开时置 true：页面留着（登录流程不中断），只是不再定时戳脚本、不再扫 cookie。
    /// 老 iPad 上这几秒一次的主线程脚本执行，能让整页按钮全部点不动。
    var paused: Bool = false
    var onStatus: ((String) -> Void)? = nil
    var onLogin: ((String) -> Void)? = nil
    var onNeedUser: (() -> Void)? = nil

    static let ua = Cloud115.desktopUA
    static let loginURL = "https://115.com/?ct=login&ac=web"
    /// 115 的登录入口不止一个。某一个入口被风控、或者页面改版填不进去，
    /// 就换下一个重来——比原地叫用户手动登要强。
    static let entries = [
        "https://115.com/?ct=login&ac=web",
        "https://passport.115.com/?ct=login&ac=web",
        "https://115.com/"
    ]
    /// 一轮最多试这么多个入口
    static let maxRounds = 3

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        cfg.defaultWebpagePreferences.preferredContentMode = .desktop
        let web = WKWebView(frame: .zero, configuration: cfg)
        web.backgroundColor = .black
        web.isOpaque = false
        web.customUserAgent = LoginAutoWebView.ua
        web.navigationDelegate = context.coordinator
        web.uiDelegate = context.coordinator
        context.coordinator.attach(web: web, account: account, password: password,
                                   reloadKey: reloadKey,
                                   onStatus: onStatus, onLogin: onLogin, onNeedUser: onNeedUser)
        context.coordinator.paused = paused
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.onStatus = onStatus
        context.coordinator.onLogin = onLogin
        context.coordinator.onNeedUser = onNeedUser
        context.coordinator.account = account
        context.coordinator.password = password
        context.coordinator.paused = paused
        guard context.coordinator.loadedKey != reloadKey else { return }
        context.coordinator.loadedKey = reloadKey
        context.coordinator.begin(web: uiView)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        coordinator.stop()
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var account = ""
        var password = ""
        var loadedKey = -1
        var onStatus: ((String) -> Void)?
        var onLogin: ((String) -> Void)?
        var onNeedUser: (() -> Void)?
        /// 设置页打开时置 true：页面留着（登录流程不中断），只是不再定时戳脚本、不再扫 cookie。
        var paused = false

        private var tick: Timer?
        private var scan: Timer?
        private var done = false
        private var candidate = ""
        private var checking = false
        private var nextTry = Date.distantPast
        private var warnedVerify = false
        private var revealed = false
        private var startedAt = Date()
        /// 已经换过几个入口（0 = 第一个）
        private var round = 0

        func attach(web: WKWebView, account: String, password: String, reloadKey: Int,
                    onStatus: ((String) -> Void)?, onLogin: ((String) -> Void)?,
                    onNeedUser: (() -> Void)?) {
            self.account = account
            self.password = password
            self.loadedKey = reloadKey
            self.onStatus = onStatus
            self.onLogin = onLogin
            self.onNeedUser = onNeedUser
            begin(web: web)
        }

        func begin(web: WKWebView) {
            stop()
            done = false
            candidate = ""
            checking = false
            warnedVerify = false
            revealed = false
            startedAt = Date()
            nextTry = .distantPast
            round = 0

            clear115Cookies {
                self.loadEntry(web: web)
            }

            // 页面里隔两秒多一点戳一次：切表单 / 填表 / 提交。
            // 以前是 1.3 秒一次，老 iPad 上等于一直在主线程跟界面抢时间。
            let t = Timer(timeInterval: 2.2, repeats: true) { [weak self, weak web] _ in
                guard let self, let web, !self.done else { return }
                if self.paused {
                    // 暂停期间把计时一起冻住，恢复后不会立刻报「没自动填进去」
                    self.startedAt = self.startedAt.addingTimeInterval(2.2)
                    return
                }
                // 25 秒没登上：先换下一个入口重来（115 偶尔只对某个入口放行，
                // 或者某个入口的页面结构变了填不进去）。三个入口都试完还没成，
                // 才叫用户出手。自动登录用的是隐形页（看不见也点不了），
                // 所以这里不能叫用户「在下面点」。
                if !self.revealed, Date().timeIntervalSince(self.startedAt) > 25 {
                    if self.round < LoginAutoWebView.maxRounds - 1 {
                        self.round += 1
                        self.startedAt = Date()
                        self.nextTry = .distantPast
                        self.candidate = ""
                        self.onStatus?("这个入口没填进去，换下一个再试（第 \(self.round + 1) 轮）…")
                        self.loadEntry(web: web)
                    } else {
                        self.revealed = true
                        self.onStatus?("115 没自动填进去：去「115 网盘」页点「重新登录」，在那边的页面上过一次")
                        self.onNeedUser?()
                    }
                }
                web.evaluateJavaScript(self.autoJS) { result, _ in
                    guard let s = result as? String else { return }
                    self.handle(script: s)
                }
            }
            RunLoop.main.add(t, forMode: .common)
            tick = t

            // 同时盯着 cookie：抓到就等它稳定，再让 115 认一次
            let s = Timer(timeInterval: 3.0, repeats: true) { [weak self] _ in
                guard let self, !self.done else { return }
                if self.paused { return }
                WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
                    guard let cookie = Cloud115.extractCookie(from: cookies) else { return }
                    DispatchQueue.main.async { self.consider(cookie) }
                }
            }
            RunLoop.main.add(s, forMode: .common)
            scan = s
        }

        /// 按当前轮次载入对应入口。带个时间戳避开缓存。
        private func loadEntry(web: WKWebView) {
            let idx = min(round, LoginAutoWebView.entries.count - 1)
            let base = LoginAutoWebView.entries[idx]
            let sep = base.contains("?") ? "&" : "?"
            let stamp = Int(Date().timeIntervalSince1970)
            guard let url = URL(string: "\(base)\(sep)nv=\(stamp)") else { return }
            web.load(URLRequest(url: url))
        }

        private func handle(script s: String) {
            switch s {
            case "SWITCH":
                onStatus?("正在切到账号密码登录…")
            case "ENTRY":
                onStatus?("正在打开登录框…")
            case "SUBMIT":
                onStatus?("已填好账号密码，正在提交…")
            case "ENTER":
                onStatus?("正在提交登录…")
            case "TWOSTEP":
                // 密码这关已经过了，115 又加了一道短信码。机器收不到短信，
                // 这时候别再自动提交了，把页面亮出来让人自己输一次（或者直接扫码）。
                if !warnedVerify {
                    warnedVerify = true
                    onStatus?("115 这个号开了两步验证：在下面的页面上输一次短信码（或者点扫码）就好，过了以后长期有效")
                    onNeedUser?()
                }
                Cloud115AutoLogin.shared.markTwoStep()
            case "VERIFY":
                if !warnedVerify {
                    warnedVerify = true
                    onStatus?("115 要安全验证：去「115 网盘」页点「重新登录」，在打开的页面上过一次")
                    onNeedUser?()
                }
            case "SUBMITTED":
                break
            case "STOP":
                if !warnedVerify {
                    warnedVerify = true
                    onStatus?("登了两次没进去：账号或密码可能不对，也可能 115 要个验证。去「115 网盘」页点「重新登录」改一下再过一次")
                    onNeedUser?()
                }
            case "NEED_QR":
                if !warnedVerify {
                    warnedVerify = true
                    onStatus?("115 这个页面只放行扫码登录，得改用扫码那一种")
                    onNeedUser?()
                }
            case "NOFORM", "NOACC", "FILLFAIL":
                if !warnedVerify {
                    warnedVerify = true
                    onStatus?("登录页还没加载完，稍等一下")
                }
            default:
                break
            }
        }

        private func consider(_ cookie: String) {
            guard !done, !checking, Date() >= nextTry else { return }
            if cookie != candidate {
                candidate = cookie
                onStatus?("已经拿到登录信息，正在让 115 确认…")
                return
            }
            checking = true
            Task { [weak self] in
                let r = await Cloud115.shared.checkLogin(cookie: cookie, ua: LoginAutoWebView.ua)
                await MainActor.run {
                    guard let self else { return }
                    self.checking = false
                    if r.verdict == .ok {
                        Cloud115.shared.saveCookie(cookie, ua: LoginAutoWebView.ua, origin: "password")
                        self.finish()
                    } else {
                        self.candidate = ""
                        self.nextTry = Date().addingTimeInterval(r.verdict == .unknown ? 4 : 6)
                        if r.verdict == .unknown {
                            self.onStatus?("网络没通，正在重试…")
                        } else if r.needVerify {
                            self.onStatus?("\(r.message)。去 115 App 把「账号异常 / 需要验证」点掉再来")
                            self.onNeedUser?()
                        } else {
                            self.onStatus?("\(r.message)。账号或密码可能不对，改一下再试")
                        }
                    }
                }
            }
        }

        private func finish() {
            guard !done else { return }
            done = true
            tick?.invalidate()
            scan?.invalidate()
            tick = nil
            scan = nil
            onStatus?("登录成功")
            onLogin?(candidate)
        }

        func stop() {
            tick?.invalidate()
            scan?.invalidate()
            tick = nil
            scan = nil
        }

        private func clear115Cookies(_ completion: @escaping () -> Void) {
            let store = WKWebsiteDataStore.default()
            store.httpCookieStore.getAllCookies { cookies in
                // 登录态那几项必须清，清了才能拿到这一次的新会话。
                // 设备类 cookie（115 认「这台设备」用的那几项）留着：全删等于每轮
                // 都装成一台全新设备，115 看到「新设备」就更容易甩安全验证过来。
                // 其余埋点、A/B 分组、语言偏好一并清掉——它们没有任何鉴权价值，
                // 只会一直往里攒，攒到几十个字段之后 115 网关直接顶回
                // `400 Request Header Or Cookie Too Large`，登录页就是一片白。
                let keep = Cloud115Session.deviceKeys
                let group = DispatchGroup()
                for c in cookies where c.domain.contains("115.com") {
                    if keep.contains(c.name) && c.value.count <= 128 { continue }
                    group.enter()
                    store.httpCookieStore.delete(c) { group.leave() }
                }
                group.notify(queue: .main) { completion() }
            }
        }

        // MARK: - 注入脚本
        //
        // 注意：这串要交给 JS 引擎执行，Swift 字符串里不能出现 \s \d 这类非法转义，
        // 所以全程不用正则，换行/空格都用 split + fromCharCode 处理。

        private var autoJS: String {
            let acc = Coordinator.jsLiteral(account)
            let pwd = Coordinator.jsLiteral(password)
            return """
            (function(){
              var ACC = \(acc);
              var PWD = \(pwd);
              var st = window.__nvAuto || (window.__nvAuto = {submitted:0, count:0});
              function vis(e){
                if(!e) return false;
                var s = window.getComputedStyle(e);
                if(!s) return false;
                if(s.display === 'none' || s.visibility === 'hidden') return false;
                if(parseFloat(s.opacity || '1') < 0.05) return false;
                var r = e.getBoundingClientRect();
                return r.width > 6 && r.height > 6;
              }
              function norm(t){
                t = (t === null || t === undefined) ? '' : (t + '');
                t = t.split(String.fromCharCode(10)).join('');
                t = t.split(String.fromCharCode(13)).join('');
                t = t.split(String.fromCharCode(9)).join('');
                t = t.split(String.fromCharCode(12288)).join('');
                t = t.split(' ').join('');
                return t;
              }
              function clickText(words){
                var all = document.querySelectorAll('a,button,span,div,li,label,p,strong');
                for (var pass = 0; pass < 2; pass++){
                  for (var i = 0; i < all.length; i++){
                    var e = all[i];
                    if(!vis(e)) continue;
                    if(e.querySelector('a,button')) continue;
                    var t = norm(e.innerText || e.textContent);
                    if(!t || t.length > 14) continue;
                    if(t.indexOf('扫码') >= 0 || t.indexOf('注册') >= 0 || t.indexOf('忘记') >= 0) continue;
                    for (var w = 0; w < words.length; w++){
                      var hit = (pass === 0) ? (t === words[w]) : (t.indexOf(words[w]) >= 0);
                      if(hit){ try { e.click(); return words[w]; } catch(err){} }
                    }
                  }
                }
                return '';
              }
              function setVal(el, v){
                try {
                  var d = Object.getOwnPropertyDescriptor(Object.getPrototypeOf(el), 'value');
                  if(d && d.set){ d.set.call(el, v); } else { el.value = v; }
                } catch(err){ el.value = v; }
                try { el.dispatchEvent(new Event('input', {bubbles:true})); } catch(err){}
                try { el.dispatchEvent(new Event('change', {bubbles:true})); } catch(err){}
                try { el.dispatchEvent(new KeyboardEvent('keyup', {bubbles:true, key:'x'})); } catch(err){}
                return true;
              }
              function curVal(el){
                try {
                  var d = Object.getOwnPropertyDescriptor(Object.getPrototypeOf(el), 'value');
                  return d && d.get ? d.get.call(el) : el.value;
                } catch(err){ return el.value; }
              }

              // ⓪ 115 的两步验证（短信验证码）：密码这一关后面还压着一道，机器收不到短信。
              // 撞上去只会一直卡在「正在提交…」，所以先认出来，把页面交给人过一次。
              var bodyText = norm(document.body ? document.body.innerText : '');
              if(bodyText.indexOf('两步验证') >= 0 || bodyText.indexOf('短信验证') >= 0
                 || bodyText.indexOf('手机短信验证') >= 0 || bodyText.indexOf('免费获取验证码') >= 0
                 || bodyText.indexOf('获取验证码') >= 0) return 'TWOSTEP';

              // ① 先看有没有验证码 / 短信验证挡着
              var marks = document.querySelectorAll('#js-mvcode,input[placeholder*="验证码"],input[id*="captcha"],input[name*="captcha"],.nc-container,#nc_1_wrapper,img[src*="verifycode"]');
              for (var v = 0; v < marks.length; v++){
                if(vis(marks[v])) return 'VERIFY';
              }

              // ② 115 的账号密码表单（桌面身份才有，移动身份会被强制切回扫码）
              var accEl = document.querySelector('input[name="account"],#js-account');
              var pwEl = document.querySelector('#js-passwd') || document.querySelector('input[type="password"]');
              var formShown = !!(accEl && pwEl && vis(pwEl));

              if(!formShown){
                var nav = document.querySelector('[lgb-nav="login"]');
                if(nav && vis(nav)){ try { nav.click(); } catch(err){} return 'SWITCH'; }
                var dl = document.querySelector('[lg_rel="download"]');
                if(dl && vis(dl)) return 'NEED_QR';
                var sw = clickText(['使用账号登录','账号密码登录','密码登录','切换为其他方式登录','其他方式登录']);
                if(sw) return 'SWITCH';
                var en = clickText(['登录/注册','立即登录','登录','登 录']);
                if(en) return 'ENTRY';
                return 'NOFORM';
              }

              if(curVal(accEl) !== ACC) setVal(accEl, ACC);
              if(curVal(pwEl) !== PWD) setVal(pwEl, PWD);

              // ③ 协议勾选（不勾会弹提示、提交不过去）
              var boxes = document.querySelectorAll('.login-agreement-checkbox,[role="checkbox"]');
              for (var n = 0; n < boxes.length; n++){
                if(!vis(boxes[n])) continue;
                if(boxes[n].getAttribute('aria-checked') !== 'true'){
                  try { boxes[n].click(); } catch(err){}
                }
              }

              // ④ 提交（9 秒内不重复点；最多两次，免得密码填错反复试把账号试锁了）
              if(st.submitted && (Date.now() - st.submitted) < 9000) return 'SUBMITTED';
              if(st.count >= 2) return 'STOP';
              var sub = document.querySelector('#js-submit');
              if(sub && vis(sub)){
                try { sub.click(); } catch(err){}
                st.submitted = Date.now();
                st.count = st.count + 1;
                return 'SUBMIT';
              }
              var btn = clickText(['立即登录','登录','登 录','确定登录']);
              if(btn){ st.submitted = Date.now(); st.count = st.count + 1; return 'SUBMIT'; }
              return 'READY';
            })();
            """
        }

        /// 把任意字符串安全地变成 JS 字符串字面量（走 JSON，引号/反斜杠/中文都不用自己处理）
        static func jsLiteral(_ s: String) -> String {
            guard let data = try? JSONSerialization.data(withJSONObject: [s], options: []),
                  let arr = String(data: data, encoding: .utf8)
            else { return "\"\"" }
            var body = arr
            if body.hasPrefix("[") { body.removeFirst() }
            if body.hasSuffix("]") { body.removeLast() }
            return body.isEmpty ? "\"\"" : body
        }

        // MARK: - WKNavigationDelegate

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            onStatus?("页面加载好了，正在自动填账号密码…")
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            onStatus?("登录页没打开，检查一下网络")
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            onStatus?("登录页没打开，检查一下网络")
        }

        func webView(_ webView: WKWebView,
                     createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction,
                     windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let url = navigationAction.request.url { webView.load(URLRequest(url: url)) }
            return nil
        }
    }
}
