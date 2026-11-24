import Foundation
import SwiftUI

/// 账号防护：115 网盘 / MissAV 两个账号共用一套保护规则。
///
/// 干四件事：
/// 1. 失败保护——连续登录失败按 2 分钟 → 10 分钟 → 30 分钟 → 2 小时退避；
///    密码不对、被站点风控这类硬失败直接压 6 小时，免得 App 一遍遍去试，
///    把好好的号试成风控号、甚至锁死。
/// 2. 自动重登限次——每个号每天自动重登有上限，用完就停手，等你手动点。
///    后台任务再急也不越过这条线。
/// 3. 账号脱敏——界面上只露打码后的账号，密码和登录态只走钥匙串 / 本地加密文件。
/// 4. 事件留痕——最近 24 条防护动作，能查到是哪个号、为什么被挡下来。
final class AccountShield: ObservableObject {

    static let shared = AccountShield()

    // MARK: - 两个号

    enum Site: String, CaseIterable, Identifiable {
        case cloud115
        case missav

        var id: String { rawValue }

        var title: String {
            switch self {
            case .cloud115: return "115 网盘"
            case .missav:   return "MissAV"
            }
        }

        var short: String {
            switch self {
            case .cloud115: return "115"
            case .missav:   return "MSV"
            }
        }

        var icon: String {
            switch self {
            case .cloud115: return "externaldrive.connected.to.line.below.fill"
            case .missav:   return "play.rectangle.on.rectangle.fill"
            }
        }

        /// 每天允许自动重登几次。
        ///
        /// 115 不再设上限：这个号是「打开客户端就已经登好」的那一个，次数用完就躺平
        /// 等于又要人手动点一次，跟我们要的东西正好相反。它照样受退避管，
        /// 不会连着猛撞——防的是风控，防的不是「次数」。
        var dailyCap: Int {
            switch self {
            case .cloud115: return 240
            case .missav:   return 6
            }
        }

        /// 这个号不吃「每天几次」这条线
        var capUnlimited: Bool { self == .cloud115 }

        /// 硬失败后压多久（秒）
        var hardLock: TimeInterval {
            switch self {
            case .cloud115: return 30 * 60
            case .missav:   return 2 * 3600
            }
        }
    }

    // MARK: - 内存快照

    struct Snapshot: Codable {
        var failCount: Int = 0
        var cooldownUntil: Date?
        var day: String = ""
        var autoLogins: Int = 0
        var lastError: String = ""
        var lastFailAt: Date?
        var lastSuccessAt: Date?
        var lockedUntil: Date?
    }

    struct Event: Codable, Identifiable {
        var id: String = UUID().uuidString
        var at: Date = Date()
        var site: String = ""
        var level: String = "info"      // info / warn / block
        var text: String = ""
    }

    // MARK: - 开关

    /// 总开关。关掉之后不做退避、不做限次，但脱敏照旧。
    @Published var isOn: Bool {
        didSet { defaults.set(isOn, forKey: K.on) }
    }

    /// 失败退避
    @Published var failShield: Bool {
        didSet { defaults.set(failShield, forKey: K.fail) }
    }

    /// 每天自动重登限次
    @Published var dailyCapOn: Bool {
        didSet { defaults.set(dailyCapOn, forKey: K.cap) }
    }

    /// 账号脱敏显示
    @Published var maskOn: Bool {
        didSet { defaults.set(maskOn, forKey: K.mask) }
    }

    @Published private(set) var states: [String: Snapshot] = [:]
    @Published private(set) var events: [Event] = []

    // MARK: - 内部

    private enum K {
        static let on = "nv.shield.on"
        static let fail = "nv.shield.fail"
        static let cap = "nv.shield.cap"
        static let mask = "nv.shield.mask"
        static let states = "nv.shield.states"
        static let events = "nv.shield.events"
    }

    private let defaults = UserDefaults.standard
    private let lock = NSLock()

    private init() {
        let d = UserDefaults.standard
        isOn = d.object(forKey: K.on) as? Bool ?? true
        failShield = d.object(forKey: K.fail) as? Bool ?? true
        dailyCapOn = d.object(forKey: K.cap) as? Bool ?? true
        maskOn = d.object(forKey: K.mask) as? Bool ?? true
        states = Self.readStates()
        events = Self.readEvents()
        rollDayIfNeeded()
    }

    // MARK: - 查询

    func snapshot(_ site: Site) -> Snapshot {
        lock.lock()
        let s = states[site.rawValue] ?? Snapshot()
        lock.unlock()
        return s
    }

    /// 还要冷却多少秒
    func cooldownLeft(_ site: Site) -> Int {
        let s = snapshot(site)
        let now = Date()
        var until: Date?
        if let l = s.lockedUntil, l > now { until = l }
        if let c = s.cooldownUntil, c > now, until == nil || c > (until ?? now) { until = c }
        guard let u = until else { return 0 }
        return max(0, Int(u.timeIntervalSince(now).rounded(.up)))
    }

    func autoLoginsToday(_ site: Site) -> Int {
        let s = snapshot(site)
        // 只读判断，不写盘：不是今天的计数就当 0，免得 App 一直开着不重启、次数永远不归零
        return s.day == Self.dayKey() ? s.autoLogins : 0
    }

    /// 今天还能自动重登几次
    func autoLoginsLeft(_ site: Site) -> Int {
        if site.capUnlimited { return site.dailyCap }
        return max(0, site.dailyCap - autoLoginsToday(site))
    }

    /// 现在允许自动登录吗？不允许就把人话原因带出来。
    func canAutoLogin(_ site: Site) -> (ok: Bool, reason: String) {
        guard isOn else { return (true, "") }
        let left = cooldownLeft(site)
        if left > 0 {
            return (false, "\(site.title) 冷却中，还要 \(Self.durationText(left))")
        }
        if dailyCapOn, !site.capUnlimited, autoLoginsLeft(site) <= 0 {
            return (false, "\(site.title) 今天自动重登已到 \(site.dailyCap) 次上限，歇到明天")
        }
        return (true, "")
    }

    /// 卡片上那句状态
    func statusText(_ site: Site) -> String {
        let s = snapshot(site)
        let left = cooldownLeft(site)
        if left > 0 { return "冷却中 · 还剩 \(Self.durationText(left))" }
        if dailyCapOn, !site.capUnlimited, autoLoginsLeft(site) <= 0 { return "今日自动重登已用完" }
        if s.failCount > 0 { return "上次失败 · 已连续 \(s.failCount) 次" }
        if s.lastSuccessAt != nil { return "正常" }
        return "还没记录"
    }

    /// 状态色：ok / warn / block / idle
    func statusLevel(_ site: Site) -> String {
        let s = snapshot(site)
        if cooldownLeft(site) > 0 { return "block" }
        if dailyCapOn, !site.capUnlimited, autoLoginsLeft(site) <= 0 { return "warn" }
        if s.failCount > 0 { return "warn" }
        if s.lastSuccessAt != nil { return "ok" }
        return "idle"
    }

    /// 有没有号被挡着（主屏提示用）
    var blockedSites: [Site] {
        Site.allCases.filter { cooldownLeft($0) > 0 || (dailyCapOn && !$0.capUnlimited && autoLoginsLeft($0) <= 0) }
    }

    var blockedSummary: String {
        let list = blockedSites
        guard !list.isEmpty else { return "" }
        return list.map { "\($0.title)：\(statusText($0))" }.joined(separator: "；")
    }

    // MARK: - 记账

    /// 记一次自动重登（真正开始登之前调）
    func noteAttempt(_ site: Site) {
        lock.lock()
        var s = states[site.rawValue] ?? Snapshot()
        rollDay(&s)
        s.autoLogins += 1
        states[site.rawValue] = s
        lock.unlock()
        publish()
        persistStates()
    }

    func noteSuccess(_ site: Site) {
        lock.lock()
        var s = states[site.rawValue] ?? Snapshot()
        rollDay(&s)
        s.failCount = 0
        s.lastError = ""
        s.cooldownUntil = nil
        s.lastSuccessAt = Date()
        states[site.rawValue] = s
        lock.unlock()
        publish()
        persistStates()
    }

    /// 记一次失败。hard = 密码不对 / 被风控，直接长压。
    func noteFailure(_ site: Site, error: String, hard: Bool = false) {
        let now = Date()
        lock.lock()
        var s = states[site.rawValue] ?? Snapshot()
        rollDay(&s)
        s.failCount += 1
        s.lastError = error
        s.lastFailAt = now
        if isOn, failShield {
            if hard {
                s.lockedUntil = now.addingTimeInterval(site.hardLock)
                s.cooldownUntil = s.lockedUntil
            } else {
                // 115 走短档：它要的是「打开就登好」，压太久等于又要人手动点一次
                let steps: [TimeInterval] = site == .cloud115 ? [60, 180, 600, 1800] : [120, 600, 1800, 7200]
                let step = steps[min(max(0, s.failCount - 1), steps.count - 1)]
                s.cooldownUntil = now.addingTimeInterval(step)
            }
        }
        states[site.rawValue] = s
        let cool = s.cooldownUntil
        lock.unlock()
        publish()
        persistStates()

        if let cool = cool, cool > now {
            log(site.title,
                hard ? "\(error)，按硬失败压 \(Self.durationText(Int(cool.timeIntervalSince(now))))"
                     : "\(error)，冷却 \(Self.durationText(Int(cool.timeIntervalSince(now))))",
                level: "block")
        } else {
            log(site.title, error, level: "warn")
        }
    }

    /// 手动解除某个号的冷却（改完密码之后用）
    func resetSite(_ site: Site) {
        lock.lock()
        var s = states[site.rawValue] ?? Snapshot()
        s.failCount = 0
        s.cooldownUntil = nil
        s.lockedUntil = nil
        s.lastError = ""
        s.autoLogins = 0
        states[site.rawValue] = s
        lock.unlock()
        publish()
        persistStates()
        log(site.title, "手动解除冷却", level: "info")
    }

    func resetAll() {
        for s in Site.allCases { resetSite(s) }
    }

    // MARK: - 脱敏

    func mask(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, maskOn else { return s }
        if let at = s.firstIndex(of: "@") {
            let head = String(s[s.startIndex..<at])
            let domain = String(s[at...])
            let keep = head.count <= 2 ? String(head.prefix(1)) : String(head.prefix(2))
            return keep + "***" + domain
        }
        if s.count <= 4 { return String(s.prefix(1)) + "***" }
        return String(s.prefix(3)) + "****" + String(s.suffix(2))
    }

    /// 两个号当前在用的账号（已经过脱敏）
    func maskedAccount(_ site: Site) -> String {
        switch site {
        case .cloud115:
            let m = Cloud115Account.shared.masked
            return m.isEmpty ? "未保存账号" : m
        case .missav:
            if let e = MissAVAccountPool.shared.activeAccount?.email { return mask(e) }
            return MissAVAccountPool.shared.accounts.isEmpty ? "未登录" : "池里 \(MissAVAccountPool.shared.accounts.count) 个号"
        }
    }

    // MARK: - 事件

    func log(_ site: String, _ text: String, level: String) {
        lock.lock()
        var list = events
        list.insert(Event(site: site, level: level, text: text), at: 0)
        if list.count > 24 { list = Array(list.prefix(24)) }
        events = list
        lock.unlock()
        publish()
        if let data = try? JSONEncoder().encode(events) {
            defaults.set(data, forKey: K.events)
        }
    }

    func clearEvents() {
        lock.lock()
        events = []
        lock.unlock()
        publish()
        defaults.removeObject(forKey: K.events)
    }

    // MARK: - 持久化

    private func publish() {
        let s = states
        let e = events
        if Thread.isMainThread {
            self.states = s
            self.events = e
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.states = s
                self?.events = e
            }
        }
    }

    private func persistStates() {
        lock.lock()
        let snapshot = states
        lock.unlock()
        if let data = try? JSONEncoder().encode(snapshot) {
            defaults.set(data, forKey: K.states)
        }
    }

    private static func readStates() -> [String: Snapshot] {
        guard let data = UserDefaults.standard.data(forKey: K.states),
              let m = try? JSONDecoder().decode([String: Snapshot].self, from: data) else { return [:] }
        return m
    }

    private static func readEvents() -> [Event] {
        guard let data = UserDefaults.standard.data(forKey: K.events),
              let list = try? JSONDecoder().decode([Event].self, from: data) else { return [] }
        return list
    }

    // MARK: - 跨天

    private static func dayKey(_ d: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd"
        return f.string(from: d)
    }

    private func rollDay(_ s: inout Snapshot) {
        let today = Self.dayKey()
        if s.day != today {
            s.day = today
            s.autoLogins = 0
            // 冷却跨天了也不留过期的锁
            if let c = s.cooldownUntil, c < Date() { s.cooldownUntil = nil }
            if let l = s.lockedUntil, l < Date() { s.lockedUntil = nil }
        }
    }

    private func rollDayIfNeeded() {
        lock.lock()
        var changed = false
        var copy = states
        for site in Site.allCases {
            var s = copy[site.rawValue] ?? Snapshot()
            let before = s
            rollDay(&s)
            if before.day != s.day || before.autoLogins != s.autoLogins {
                copy[site.rawValue] = s
                changed = true
            }
        }
        states = copy
        lock.unlock()
        if changed { persistStates() }
    }

    /// 启动 / 回前台时调一下，跨天自动清零
    func refresh() {
        rollDayIfNeeded()
        publish()
    }

    // MARK: - 人话时长

    static func durationText(_ seconds: Int) -> String {
        if seconds <= 0 { return "0 秒" }
        if seconds < 60 { return "\(seconds) 秒" }
        if seconds < 3600 {
            let m = seconds / 60
            let s = seconds % 60
            return s == 0 ? "\(m) 分钟" : "\(m) 分 \(s) 秒"
        }
        let h = seconds / 3600
        let m = (seconds % 3600) / 60
        return m == 0 ? "\(h) 小时" : "\(h) 小时 \(m) 分"
    }
}
