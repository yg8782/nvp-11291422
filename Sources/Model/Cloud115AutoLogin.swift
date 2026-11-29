import Foundation
import Combine

/// 115 登录态管家：**打开客户端就是登录状态，不用你点任何按钮**。
///
/// 现在的规矩（这条是重点）：
///
/// 1. **启动就把这事办完**：本机有登录态 → 真跟 115 对一次（不是看日志说「刚核对过」就算了）；
///    对不上或者本机压根没有 → 后台用包里那组账号自己登，界面上不弹任何东西。
/// 2. **一次不成会自己再来**：以前这里最大的毛病是「只试一次，没成就等 20 分钟」，
///    结果启动那一下网络/网页慢半拍，你就得自己进设置点一次。现在按
///    10s → 25s → 45s → 70s → 100s → 150s → 240s → 300s 的梯次一直补，
///    登上了就停，绝不让你去点按钮。
/// 3. **一直养着**：回前台、每 20 分钟各续一次；115 每次回包下发的新 cookie 都并进保险箱。
/// 4. **核不上也不扔**：115 偶尔抽风说「登录超时」，绝不清掉本机登录态，
///    隔一会儿自己再对一次——只有真的一点都走不通了才提示你扫一次。
/// 5. **115 亲口说失效了，界面就别再写「已登录」**（sessionSuspect），
///    免得你看着「已登录」去播却播不动。
final class Cloud115AutoLogin: ObservableObject {

    static let shared = Cloud115AutoLogin()

    // MARK: - 给界面看的状态

    /// 后台登录正在进行
    @Published private(set) var running = false
    /// 设置页打开时置 true：把那个看不见的登录页的定时脚本先收掉。
    /// 它在老 iPad 上每秒都在主线程跑一遍页面脚本，设置页那种整屏滚动最容易卡成点不动。
    /// 正在登录的那一轮不暂停——不然你打开设置看一眼，登录反而被冻住。
    @Published var pauseRendering = false
    /// 115 要人工过验证，静默这条路走不通了
    @Published private(set) var needsUser = false
    /// 这个号开了两步验证（短信/手机确认）：密码那一关自带第二道，机器过不去。
    /// 有它的时候就别再拿密码一遍遍撞了，直接告诉人「扫一次码」或者「在页面上输一次短信码」。
    @Published private(set) var twoStep = false
    /// 115 亲口说这份登录态不行，还没换回来。
    /// 有它的时候界面不能再写「已登录」，也不该让人以为能直接播。
    @Published private(set) var sessionSuspect = false
    /// 最近一句人话
    @Published private(set) var lastMessage = ""
    /// 喂给内嵌登录页的那一份
    @Published private(set) var account = ""
    @Published private(set) var password = ""
    /// 每开一轮 +1，内嵌页靠它重开
    @Published private(set) var token = 0

    /// 总开关（默认开）
    @Published var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: prefOn)
            if enabled {
                startTimer()
                kick(reason: "开关打开")
            } else {
                // 定时器不停：它管的是「有登录态就顺手续期 / 没有就静默装包里那份」，
                // 跟「拿密码去登」不是一回事。开关只决定要不要走密码那条路。
                cancelRetry()
            }
        }
    }

    private let prefOn = "nv.115.autoLogin.on"
    private let prefLastOK = "nv.115.autoLogin.lastOK"
    private let prefLastTry = "nv.115.autoLogin.lastTry"
    /// 上一次「判定要验证之后又主动试密码登录」的时间点
    private let prefVerifyRetry = "nv.115.autoLogin.verifyRetry"
    /// 115 说这个号开了两步验证（记下来，重启也别再拿密码白撞）
    private let prefTwoStep = "nv.115.autoLogin.twoStep"
    /// 判定开了两步验证之后，上一次允许再拿密码试一次的时刻
    private let prefTwoStepRetry = "nv.115.autoLogin.twoStepRetry"

    /// 失败之后至少隔这么久才再试一次，别跟 115 拉锯
    private let retryGap: TimeInterval = 45
    /// 判定「要账号验证」之后，隔这么久允许再自动试一次密码登录
    private let verifyRetryGap: TimeInterval = 20 * 60
    /// 一轮静默登录最多等这么久
    private let roundTimeout: TimeInterval = 150
    /// 前台保活间隔
    private let tickGap: TimeInterval = 20 * 60
    /// 没登上时的补登梯次：一步比一步宽，但一直不放弃
    private let retrySteps: [TimeInterval] = [10, 25, 45, 70, 100, 150, 240, 300]

    private var recoveryGeneration = 0
    private var sawNeedUser = false
    private var sawBadPassword = false
    private var timer: Timer?
    private var retryTask: Task<Void, Never>?
    private var retryStep = 0
    /// 有没有真跟 115 对过一次（本轮进程内）
    private var verifiedThisRun = false

    private init() {
        // 开关的语义，这一版改了：它只管「要不要在后台拿账号密码去登」。
        // 这个号有短信验证，密码这一关机器过不去，所以默认关掉，改成设置里点一下。
        // 装随包登录态、定时续期这两件事不受它影响，一直在跑。
        let revKey = "nv.115.autoLogin.rev"
        let rev = UserDefaults.standard.integer(forKey: revKey)
        if rev < 3 {
            // 这一版起：不再在启动时自己拿密码去撞（这号有短信验证，撞不过去只会干等）。
            // 改成设置里点一下「登录」，点一次成功，之后一直有效。
            enabled = false
            UserDefaults.standard.set(false, forKey: "nv.115.autoLogin.on")
            UserDefaults.standard.set(3, forKey: revKey)
        } else {
            enabled = UserDefaults.standard.bool(forKey: "nv.115.autoLogin.on")
        }
        twoStep = UserDefaults.standard.bool(forKey: prefTwoStep)
        // 一进来就把续期的心跳挂上：登录态是「一回回续着」才活得久的，
        // 这件事跟上面那个开关无关，关了也要续。
        startTimer()
    }

    // MARK: - 状态文案

    var lastOK: Date? {
        let t = UserDefaults.standard.double(forKey: prefLastOK)
        return t > 0 ? Date(timeIntervalSince1970: t) : nil
    }

    var accountText: String {
        Cloud115Account.shared.hasSaved ? Cloud115Account.shared.masked : "还没存账号密码"
    }

    /// 登录态能用吗（界面判断用，比自己去看 isLoggedIn 靠谱）
    var ready: Bool { Cloud115.shared.isLoggedIn && !sessionSuspect }

    var statusText: String {
        if running { return lastMessage.isEmpty ? "正在后台登录…" : lastMessage }
        if !Cloud115.shared.isLoggedIn || sessionSuspect {
            if needsUser, !lastMessage.isEmpty { return lastMessage }
            if Cloud115Account.shared.hasSaved && enabled {
                let cool = AccountShield.shared.cooldownLeft(.cloud115)
                if cool > 0 && lastMessage.isEmpty {
                    return "登录态没了 · 自动重登先歇一下，还要 \(Cloud115AutoLogin.durationText(cool))"
                }
                return lastMessage.isEmpty ? "登录态没了 · 正在用这台设备存的账号自动登录" : lastMessage
            }
            return lastMessage.isEmpty ? "正在用这台设备存的账号自动登录…" : lastMessage
        }
        let how = Cloud115Session.shared.originText
        return "已登录（\(how)） · \(Cloud115Session.shared.verifiedText)"
    }

    // MARK: - 触发点

    /// 「还有 1 小时 20 分」这种人话
    static func durationText(_ seconds: Int) -> String {
        if seconds < 60 { return "不到 1 分钟" }
        let m = seconds / 60
        if m < 60 { return "\(m) 分钟" }
        let h = m / 60
        let rest = m % 60
        return rest == 0 ? "\(h) 小时" : "\(h) 小时 \(rest) 分钟"
    }

    /// App 启动：这一趟必须真跟 115 对一次，然后该登就登
    func onLaunch() {
        startTimer()
        kick(reason: "启动", force: true)
    }

    /// 回到前台 / 定时器到点
    func onForeground() {
        kick(reason: "保活")
    }

    /// 别人（界面 / 播放页）催一把：立刻跑一轮 ensure，不阻塞调用方
    func kick(reason: String = "补登", force: Bool = false) {
        Task { await self.ensure(reason: reason, force: force) }
    }

    /// 界面那边判定登录态暂时没认上时调：走同一套后台复核，不清登录态。
    func ensureLater() {
        kick(reason: "复核")
    }

    /// 新登录态刚落库（扫码 / 密码 / 网页扫码）：立刻把「失效」这个标记撤掉。
    ///
    /// 4.341/391 补的：以前扫码页保存完 cookie 就关掉了，谁也没回来清 `sessionSuspect`，
    /// 于是明明刚扫完、取流也通了，播放页下一部片还是按「登录失效」处理，又弹扫码。
    /// 用户原话：「每个区看片都要扫码，看一个片扫一次」。
    func markLoginRestored(_ how: String = "") {
        let body = {
            self.sessionSuspect = false
            self.needsUser = false
            self.retryStep = 0
            self.recoveryGeneration = 0
            self.verifiedThisRun = true
            Cloud115Session.shared.markVerified()
            self.lastMessage = how.isEmpty ? "已登录" : how
        }
        if Thread.isMainThread { body() } else { DispatchQueue.main.async(execute: body) }
    }

    /// 核心：有登录态就续一下；真没了就用包里那组账号登。
    /// - force: 不管日志说多久以前核对过，都真去问 115 一次
    func ensure(reason: String, force: Bool = false) async {
        if running { return }

        if Cloud115.shared.isLoggedIn {
            // 启动这一趟必须真问：本机写的「20 分钟前核对过」不代表此刻还有效，
            // 115 的会话是会凉的。这一趟只花一两秒，换来的是「打开就能播」。
            //
            // 4.341/391：`sessionSuspect` 也照样进来复核。
            // 以前这里有个 `!sessionSuspect`：一旦 115 抽风说过一次「失效」，
            // 这个标记就再也救不回来 —— 后面的 ensure 全绕开复核，只剩 20s/90s/5min
            // 那三轮机会。三轮一过，界面永远认为「登录失效」，于是每部片都弹扫码，
            // 用户看到的就是「看一个片扫一次」。现在只要本机还有登录态就真问一次。
            let mustAsk = force || !verifiedThisRun || sessionSuspect
            let r = await Cloud115.shared.keepAlive(force: mustAsk)
            guard let r else {
                // 刚核对过、这趟没必要问
                verifiedThisRun = true
                return
            }
            verifiedThisRun = true
            switch r.verdict {
            case .ok:
                await MainActor.run {
                    self.sessionSuspect = false
                    self.needsUser = false
                    self.retryStep = 0
                }
                Cloud115Session.shared.markVerified()
                return

            case .expired:
                // 这台是「借票」的：票只从 iPad 保管端来。
                // 绝不能在这儿拿本机存的账号密码重登一次 —— 115 会顺手把保管端那张票
                // 一起作废，结果两台设备一起掉线（安卓当初就是这么被顶的）。
                if Cloud115Borrower.shared.isOn {
                    if await Cloud115Borrower.shared.sync(force: true) {
                        await MainActor.run {
                            self.sessionSuspect = false
                            self.needsUser = false
                            self.retryStep = 0
                            self.lastMessage = "票已从 iPad 重新借到"
                        }
                        return
                    }
                    await MainActor.run {
                        self.sessionSuspect = true
                        self.needsUser = false
                        self.lastMessage = "这台用 iPad 借来的票；现在连不上那台 iPad，把它上面的夜匣打开、确认两台同一个 Wi-Fi"
                    }
                    scheduleRetry(after: 30)
                    return
                }
                // 先试包里带的随包登录态：这份只要还有效，就是「打开即用」，密码和扫码都不用。
                if await Cloud115PresetSession.shared.adopt(force: true) {
                    await MainActor.run {
                        self.sessionSuspect = false
                        self.needsUser = false
                        self.retryStep = 0
                        self.lastMessage = "已登录 · 随包登录态（不用扫码）"
                    }
                    Cloud115Session.shared.markVerified()
                    return
                }
                // 115 亲口说不行：先别急着扔掉本机这份，隔 20 秒 / 90 秒 / 5 分钟各再对一次
                await MainActor.run {
                    self.sessionSuspect = true
                    if self.lastMessage.isEmpty { self.lastMessage = "登录态失效了，正在用这台设备存的账号重新登录…" }
                }
                scheduleRecovery()
                guard enabled, Cloud115Account.shared.hasSaved else {
                    scheduleRetry(after: 20)
                    return
                }
                await MainActor.run { self.start(reason: "登录过期（\(reason)）") }

            case .verify:
                let m = r.message
                await MainActor.run {
                    self.needsUser = true
                    self.lastMessage = m
                }
                // 你在手机 115 App 里把验证点掉之后，客户端这边隔一阵会自己再试一次，
                // 不用你回来手动点。
                let last = UserDefaults.standard.double(forKey: prefVerifyRetry)
                if Date().timeIntervalSince1970 - last > verifyRetryGap {
                    UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: prefVerifyRetry)
                    await MainActor.run { self.start(reason: "验证后重试") }
                } else {
                    scheduleRetry(after: 5 * 60)
                }

            case .unknown:
                // 网络不通 / 接口异常：跟登录态没关系，过一会儿再对一次，别判死
                if lastMessage.isEmpty {
                    await MainActor.run { self.lastMessage = "连不上 115，稍后自己再试（登录态还在本机）" }
                }
                scheduleRetry(after: 25)
            }
            return
        }

        // 借票模式：本机不该有「自己的登录」，票从 iPad 来。手上没票就去要一张，
        // 拿不到也只等下次，别自作主张用账号密码登（会把保管端那张顶掉）。
        if Cloud115Borrower.shared.isOn {
            if await Cloud115Borrower.shared.sync(force: force) { return }
            await MainActor.run {
                if self.lastMessage.isEmpty {
                    self.lastMessage = "这台用 iPad 借来的票；现在还没连上它，去设置 →「115 借票」填那台 iPad 的地址和六位口令"
                }
            }
            scheduleRetry(after: 45)
            return
        }

        // 本机没有登录态（或者 115 已经明说它不行了）：先把包里带的那份随包登录态装上，
        // 装上就能用——不扫码、不输密码，也不用等后台那个看不见的登录页。
        if await Cloud115PresetSession.shared.adopt(force: sessionSuspect || force) {
            await MainActor.run {
                self.sessionSuspect = false
                self.needsUser = false
                self.retryStep = 0
                self.lastMessage = "已登录 · 随包登录态（不用扫码）"
            }
            Cloud115Session.shared.markVerified()
            return
        }

        // 这个号开了两步验证：密码那一关后面还压着一道短信码，机器收不到短信，
        // 每轮都拿密码去撞只会一直卡在「正在提交…」。所以 20 分钟才允许白撞一次，
        // 其余时候直接说清楚该点哪儿。
        if twoStep {
            let last = UserDefaults.standard.double(forKey: prefTwoStepRetry)
            let left = verifyRetryGap - (Date().timeIntervalSince1970 - last)
            await MainActor.run {
                self.needsUser = true
                self.lastMessage = "115 这个号开了短信验证：密码这一关机器过不去。点「重新登录」在页面上输一次短信码，或者直接扫码一次，之后长期有效"
            }
            if left > 0 {
                scheduleRetry(after: min(left, 300))
                return
            }
            // left <= 0：这一轮允许真撞一次，时间戳交给 start() 去记，别在这儿先记了让它自己卡自己
        }

        // 本机没有登录态（或者 115 已经明说它不行了）：直接用包里存着的账号密码登，不等你动手
        guard enabled, Cloud115Account.shared.hasSaved else {
            await MainActor.run {
                if self.lastMessage.isEmpty {
                    self.lastMessage = self.enabled ? "正在自动登录 115…" : "自动登录关着，去「115 网盘」页打开它"
                }
            }
            return
        }
        await MainActor.run { self.start(reason: reason) }
    }

    /// 115 说登录态不行之后：隔 20 秒 / 90 秒 / 5 分钟各对一次。
    /// 只要有一次对上了，就把登录态认回来——绝大多数「过期」都是它抽一下风。
    private func scheduleRecovery() {
        guard recoveryGeneration == 0 else { return }
        recoveryGeneration += 1
        let gen = recoveryGeneration
        let waits: [TimeInterval] = [20, 90, 300]
        Task { [weak self] in
            for w in waits {
                try? await Task.sleep(nanoseconds: UInt64(w * 1_000_000_000))
                guard let self, self.recoveryGeneration == gen else { return }
                guard Cloud115.shared.isLoggedIn else { return }
                let r = await Cloud115.shared.checkLogin()
                if r.verdict == .ok {
                    await MainActor.run {
                        self.needsUser = false
                        self.sessionSuspect = false
                        self.lastMessage = "已登录 · 刚续上"
                        self.recoveryGeneration = 0
                        self.retryStep = 0
                    }
                    Cloud115Session.shared.markVerified()
                    return
                }
            }
            await MainActor.run {
                guard let self, self.recoveryGeneration == gen else { return }
                self.recoveryGeneration = 0
                if Cloud115.shared.isLoggedIn {
                    self.needsUser = true
                    self.sessionSuspect = true
                    self.lastMessage = "115 说登录态不行了，扫一次码就好（本机的还在）"
                }
            }
        }
    }

    /// 没登上就按梯次自己再来，直到登上去。
    /// 以前这里是「试一次就等 20 分钟」，启动那一下网络慢半拍就得人手点一次——现在不会了。
    private func scheduleRetry(after seconds: TimeInterval) {
        guard enabled else { return }
        retryTask?.cancel()
        let wait = max(6, min(seconds, 300))
        retryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard let self, !Task.isCancelled, self.enabled, !self.running else { return }
            guard !(Cloud115.shared.isLoggedIn && !self.sessionSuspect) else { return }
            await self.ensure(reason: "自动补登")
        }
    }

    private func nextRetryDelay() -> TimeInterval {
        let i = min(retryStep, retrySteps.count - 1)
        retryStep += 1
        return retrySteps[i]
    }

    private func cancelRetry() {
        retryTask?.cancel()
        retryTask = nil
        retryStep = 0
    }

    /// 开一轮静默登录。调用方保证在主线程。
    /// manual = true 是你自己点按钮触发的：账号冷却也放行，不然改完密码想立刻试一下还得先解冷却。
    func start(reason: String, manual: Bool = false) {
        // 借票模式：这台不登录、不扫码，票只在保管端那张。
        // 这里要是真拿账号密码登一次，115 会立刻把保管端那张作废，两台一起掉线。
        if Cloud115Borrower.shared.isOn {
            lastMessage = "这台是从 iPad 借票的，不会自己登录（会把 iPad 那张票顶掉）。要单独登录，先在设置里把「115 借票」关掉。"
            return
        }
        // manual = 人在设置页亲手点的那一下：总开关关着也照样跑。
        // 这一版把「自动」关掉了，登录一律靠手点，别让开关挡住手点。
        guard enabled || manual else {
            lastMessage = "自动登录关着，去设置里点一下「登录」"
            return
        }
        guard !running else { return }
        guard let acc = Cloud115Account.shared.account, !acc.isEmpty,
              let pwd = Cloud115Account.shared.password, !pwd.isEmpty else {
            lastMessage = "还没有保存的 115 账号密码"
            return
        }

        if !manual {
            // 这个号开了两步验证：密码这一关后面压着短信码，机器收不到短信。
            // 除了每 20 分钟允许试一次，其余时候别再把登录页拉起来空转——直接说清楚该点哪儿。
            if twoStep {
                let last = UserDefaults.standard.double(forKey: prefTwoStepRetry)
                let left = verifyRetryGap - (Date().timeIntervalSince1970 - last)
                if left > 0 {
                    running = false
                    needsUser = true
                    lastMessage = "115 这个号开了短信验证：密码这一关机器过不去，点「重新登录」在页面上输一次短信码（或直接扫码），过了以后长期有效"
                    scheduleRetry(after: min(left, 300))
                    return
                }
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: prefTwoStepRetry)
            }

            // 账号防护的闸：冷却中 / 今天次数用完就先不撞，但到点自己会接着来
            let gate = AccountShield.shared.canAutoLogin(.cloud115)
            guard gate.ok else {
                lastMessage = "\(gate.reason) · 到点自己接着登"
                let cool = AccountShield.shared.cooldownLeft(.cloud115)
                scheduleRetry(after: cool > 0 ? TimeInterval(min(cool, 120)) : 60)
                return
            }

            // 刚失败过就别连着撞
            if let t = UserDefaults.standard.object(forKey: prefLastTry) as? Date {
                let gap = Date().timeIntervalSince(t)
                if gap < retryGap {
                    let left = retryGap - gap
                    if lastMessage.isEmpty { lastMessage = "刚试过一次，\(Int(left.rounded(.up))) 秒后自己再登" }
                    scheduleRetry(after: left)
                    return
                }
            }
            AccountShield.shared.noteAttempt(.cloud115)
        }
        UserDefaults.standard.set(Date(), forKey: prefLastTry)

        account = acc
        password = pwd
        sawNeedUser = false
        sawBadPassword = false
        needsUser = false
        lastMessage = "正在后台自动登录 115…"
        running = true
        token += 1
        AccountShield.shared.log("115 网盘", "静默自动登录（\(reason)）", level: "info")
        armWatchdog(token: token)
    }

    /// 手动催一次（界面上的按钮）
    func startNow() {
        forceOnce(reason: "手动")
    }

    /// 人在设置里亲手点的那一下：总开关关着也真跑一轮密码登录。
    func forceOnce(reason: String) {
        UserDefaults.standard.removeObject(forKey: prefLastTry)
        retryStep = 0
        AccountShield.shared.resetSite(.cloud115)
        start(reason: reason, manual: true)
    }

    func cancel() {
        running = false
        lastMessage = "已停下"
    }

    // MARK: - 内嵌页回调

    func noteStatus(_ s: String) {
        guard running, !s.isEmpty else { return }
        if s.contains("账号或密码") { sawBadPassword = true }
        if s.contains("验证") || s.contains("账号异常") { sawNeedUser = true }
        // 115 的两步验证：密码这关过了还要短信码。机器收不到短信，得认下来别硬撞。
        if s.contains("两步验证") || s.contains("短信验证") || s.contains("短信码") {
            markTwoStep()
        }
        lastMessage = s
    }

    /// 记下「这个号要两步验证」，并且立刻把话说清楚（界面靠 needsUser 把页面亮出来给人过）。
    func markTwoStep() {
        if !twoStep { twoStep = true }
        UserDefaults.standard.set(true, forKey: prefTwoStep)
        sawNeedUser = true
        needsUser = true
    }

    func noteNeedUser() {
        sawNeedUser = true
    }

    func succeeded(cookie: String) {
        guard !cookie.isEmpty else { return }
        // 扫码那份锁着 iPad 身份，密码登录只在没有扫码会话时才会跑到这儿
        Cloud115.shared.saveCookie(cookie, ua: LoginAutoWebView.ua, origin: "password")
        Cloud115Session.shared.markVerified()
        // 刚拿到手就落一次盘：万一紧接着进程被系统收掉，这次登录也不会白登
        Cloud115Session.shared.persist()
        AccountShield.shared.noteSuccess(.cloud115)
        AccountShield.shared.log("115 网盘", "静默自动登录成功，登录态已存进本机", level: "info")
        UserDefaults.standard.set(Date(), forKey: prefLastOK)
        running = false
        needsUser = false
        sessionSuspect = false
        verifiedThisRun = true
        retryStep = 0
        retryTask?.cancel()
        // 密码或验证码这条真走通了，说明两步验证不再是拦路虎，把标记清掉
        if twoStep {
            twoStep = false
            UserDefaults.standard.set(false, forKey: prefTwoStep)
        }
        lastMessage = "已自动登录 · 登录态存在本机"
        ToastHub.shared.show("115 已自动登录 ✓")
    }

    func failed(_ msg: String) {
        guard running else { return }
        running = false
        lastMessage = msg.isEmpty ? "自动登录没走通" : msg
        let hard = msg.contains("账号或密码") || msg.contains("账号异常")
        AccountShield.shared.noteFailure(.cloud115, error: lastMessage, hard: hard)
        if !hard { scheduleRetry(after: nextRetryDelay()) }
    }

    // MARK: - 看门狗 / 定时器

    private func armWatchdog(token gen: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + roundTimeout) { [weak self] in
            guard let self, self.running, self.token == gen else { return }
            self.running = false
            // 顺序要紧：先认验证，再认密码。以前先看密码，而验证那轮的提示里也带「账号或密码」，
            // 结果一被 115 要验证就被当成密码错，白锁 6 小时。
            if self.sawNeedUser {
                self.needsUser = true
                if self.twoStep {
                    self.lastMessage = "115 这个号开了短信验证：在「重新登录」的页面上输一次短信码（或点扫码），过了以后长期有效"
                } else {
                    self.lastMessage = "115 要账号验证：去「115 网盘」页点「重新登录」，在那边的页面上过一次就行"
                }
                self.scheduleRetry(after: 5 * 60)
            } else if self.sawBadPassword {
                self.needsUser = true
                self.lastMessage = "115 账号或密码不对：进「115 网盘」点「重新登录」改一下密码，改完还是自动登"
                AccountShield.shared.noteFailure(.cloud115, error: "账号或密码不对", hard: true)
            } else {
                self.lastMessage = "这一轮没走通，过一会儿自己再试（登录态还在本机）"
                AccountShield.shared.noteFailure(.cloud115, error: "静默自动登录超时", hard: false)
                self.scheduleRetry(after: self.nextRetryDelay())
            }
        }
    }

    private func startTimer() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: tickGap, repeats: true) { [weak self] _ in
            self?.onForeground()
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }
}
