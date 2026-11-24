import Foundation
import Security

/// 池子里的一个 missav 账号。
/// 密码单独放系统钥匙串（按账号 id 存），这里只存状态，不存密码。
struct MissAVAccount: Codable, Identifiable, Equatable {
    enum Health: String, Codable {
        /// 能用，最近一次检查是好的
        case healthy
        /// 刚加进来还没试过
        case untested
        /// 登录失败过，歇一会儿再试
        case cooling
        /// 密码错了或号被封，别再用
        case dead

        var label: String {
            switch self {
            case .healthy:  return "已登录"
            case .untested: return "待验证"
            case .cooling:  return "冷却中"
            case .dead:     return "失效"
            }
        }
    }

    var id: UUID = UUID()
    var email: String
    var note: String = ""
    var createdAt: Date = Date()
    var lastUsedAt: Date?
    var health: Health = .untested
    var failCount: Int = 0
    var usedCount: Int = 0
    var lastError: String = ""
    var cooldownUntil: Date?
    var source: String = "手动"

    /// 冷却还剩几秒
    var coolLeft: Int {
        guard let until = cooldownUntil else { return 0 }
        return max(0, Int(until.timeIntervalSinceNow))
    }

    /// 现在能不能拿来用
    var isUsable: Bool { health != .dead && coolLeft == 0 }
}

/// missav 的账号池。
///
/// 和片源站那边一个思路：多个号各持一份会话（cookie 快照），互不污染，
/// 一个号被站点踢了或者被风控，就换下一个顶上。
/// 有差别的地方在于 missav 整站挂在 Cloudflare 后面，
/// 所以这里的「登录」只能靠真浏览器内核完成，原生请求一律 403。
final class MissAVAccountPool {

    static let shared = MissAVAccountPool()

    private let lock = NSLock()
    private let listKey = "nv.msv.pool.list"
    private let activeKey = "nv.msv.pool.active"
    private let autoLoginKey = "nv.msv.pool.autologin"
    private let autoSwitchKey = "nv.msv.pool.autoswitch"
    private let cookiePrefix = "nv.msv.pool.cookie."
    private let passService = "com.nightvault.missav.pool"
    /// 当前活动账号的会话就放这里，播放取头、界面显示都读它
    static let liveCookieKey = "nv.msv.login"
    /// 当前会话属于哪个号（界面判断「登的是哪个号」用）
    static let liveAccountKey = "nv.msv.login.account"

    private init() {}

    // MARK: - 读列表

    private func readList() -> [MissAVAccount] {
        guard let data = UserDefaults.standard.data(forKey: listKey) else { return [] }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .secondsSince1970
        return (try? dec.decode([MissAVAccount].self, from: data)) ?? []
    }

    private func writeList(_ list: [MissAVAccount]) {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .secondsSince1970
        if let data = try? enc.encode(list) {
            UserDefaults.standard.set(data, forKey: listKey)
        }
    }

    var accounts: [MissAVAccount] {
        lock.lock(); defer { lock.unlock() }
        return readList()
    }

    var activeID: UUID? {
        let s = UserDefaults.standard.string(forKey: activeKey) ?? ""
        return UUID(uuidString: s)
    }

    var activeAccount: MissAVAccount? {
        guard let id = activeID else { return nil }
        return accounts.first { $0.id == id }
    }

    /// 界面显示用：这个号是不是当前正在用的
    func isActive(_ id: UUID) -> Bool { activeID == id }

    /// 只改「当前用哪个号」，不动会话（切号流程里由 MissAVAuth 负责灌 cookie）
    func setActiveID(_ id: UUID) {
        UserDefaults.standard.set(id.uuidString, forKey: activeKey)
    }

    var summary: String {
        let all = accounts
        if all.isEmpty { return "还没有号，登录一次就自动收进来" }
        let ok = all.filter { $0.health == .healthy }.count
        var s = "池里 \(all.count) 个号，已登录 \(ok) 个"
        if let a = activeAccount { s += "，当前 \(a.email)" }
        return s
    }

    // MARK: - 开关

    /// 开着的话：进 App、开播、网页登录失效时，自动拿记住的号去登
    var autoLoginEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: autoLoginKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: autoLoginKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: autoLoginKey) }
    }

    /// 当前号登不上就自动换池里下一个
    var autoSwitchEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: autoSwitchKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: autoSwitchKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: autoSwitchKey) }
    }

    // MARK: - 增删

    @discardableResult
    func add(email: String, password: String, note: String = "", source: String = "手动") -> MissAVAccount? {
        let mail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !mail.isEmpty else { return nil }
        lock.lock()
        var list = readList()
        if let i = list.firstIndex(where: { $0.email.lowercased() == mail.lowercased() }) {
            // 已经在了：更新密码和备注，不重复加
            var old = list[i]
            if !password.isEmpty { keychainSet(password, for: old.id) }
            if !note.isEmpty { old.note = note }
            old.health = .untested
            old.failCount = 0
            old.cooldownUntil = nil
            old.lastError = ""
            list[i] = old
            writeList(list)
            lock.unlock()
            return old
        }
        var a = MissAVAccount(email: mail, note: note, source: source)
        if !password.isEmpty { keychainSet(password, for: a.id) }
        list.append(a)
        writeList(list)
        if activeID == nil { UserDefaults.standard.set(a.id.uuidString, forKey: activeKey) }
        lock.unlock()
        return a
    }

    /// 一行一个：`邮箱:密码`、`邮箱----密码`、`邮箱 密码`、`邮箱,密码` 都认
    @discardableResult
    func importText(_ text: String) -> (added: Int, updated: Int, bad: Int) {
        var added = 0, updated = 0, bad = 0
        let lines = text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }).map(String.init)
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            guard let pair = Self.split(line) else { bad += 1; continue }
            let existed = accounts.contains { $0.email.lowercased() == pair.0.lowercased() }
            if add(email: pair.0, password: pair.1, source: "导入") != nil {
                if existed { updated += 1 } else { added += 1 }
            } else {
                bad += 1
            }
        }
        return (added, updated, bad)
    }

    private static func split(_ line: String) -> (String, String)? {
        let seps = ["----", "|", "\t", ",", ":", " ", "："]
        for sep in seps {
            if let r = line.range(of: sep) {
                let mail = String(line[line.startIndex..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
                let pass = String(line[r.upperBound...]).trimmingCharacters(in: .whitespaces)
                if mail.contains("@"), mail.count >= 5, !pass.isEmpty { return (mail, pass) }
            }
        }
        return nil
    }

    func remove(id: UUID) {
        lock.lock()
        var list = readList()
        list.removeAll { $0.id == id }
        writeList(list)
        keychainDelete(id)
        CredentialVault.remove(cookiePrefix + id.uuidString)
        if activeID == id {
            if let next = list.first(where: { $0.isUsable }) ?? list.first {
                UserDefaults.standard.set(next.id.uuidString, forKey: activeKey)
            } else {
                UserDefaults.standard.removeObject(forKey: activeKey)
            }
            CredentialVault.remove(Self.liveCookieKey)
            CredentialVault.remove(Self.liveAccountKey)
        }
        lock.unlock()
    }

    func removeAll() {
        lock.lock()
        for a in readList() {
            keychainDelete(a.id)
            CredentialVault.remove(cookiePrefix + a.id.uuidString)
        }
        writeList([])
        UserDefaults.standard.removeObject(forKey: activeKey)
        CredentialVault.remove(Self.liveCookieKey)
        CredentialVault.remove(Self.liveAccountKey)
        lock.unlock()
    }

    // MARK: - 密码 / 会话

    func password(for id: UUID) -> String? { keychainGet(id) }

    func setPassword(_ pass: String, for id: UUID) { keychainSet(pass, for: id) }

    func hasPassword(for id: UUID) -> Bool {
        (password(for: id)?.isEmpty == false)
    }

    func cookies(for id: UUID) -> String {
        CredentialVault.string(cookiePrefix + id.uuidString) ?? ""
    }

    func setCookies(_ cookie: String, for id: UUID) {
        CredentialVault.set(cookie, key: cookiePrefix + id.uuidString)
    }

    /// 当前正在用的那条会话
    var liveCookie: String {
        CredentialVault.string(Self.liveCookieKey) ?? ""
    }

    /// 当前会话是不是这个号的
    func liveBelongsTo(_ id: UUID) -> Bool {
        CredentialVault.string(Self.liveAccountKey) == id.uuidString
    }

    /// 切号前把内存里正在用的会话存回它自己的号上（否则就丢了）
    func stashCurrentSession() {
        let live = liveCookie
        guard !live.isEmpty,
              let s = CredentialVault.string(Self.liveAccountKey),
              let id = UUID(uuidString: s) else { return }
        setCookies(live, for: id)
    }

    /// 登录成功：登记会话、设成当前号
    func commitLogin(id: UUID, cookie: String) {
        setCookies(cookie, for: id)
        CredentialVault.set(cookie, key: Self.liveCookieKey)
        CredentialVault.set(id.uuidString, key: Self.liveAccountKey)
        UserDefaults.standard.set(id.uuidString, forKey: activeKey)
        markSuccess(id)
    }

    /// 网页里手登成功后也要登记（没有账号条目时顺手建一个）
    @discardableResult
    func commitWebLogin(email: String?, cookie: String) -> MissAVAccount? {
        let mail = (email ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !mail.isEmpty {
            if let a = accounts.first(where: { $0.email.lowercased() == mail.lowercased() }) {
                commitLogin(id: a.id, cookie: cookie)
                return a
            }
            if let a = add(email: mail, password: "", note: "网页登录", source: "网页登录") {
                commitLogin(id: a.id, cookie: cookie)
                return a
            }
        }
        // 不知道邮箱：先只把会话挂上，池里不留条目
        CredentialVault.set(cookie, key: Self.liveCookieKey)
        CredentialVault.remove(Self.liveAccountKey)
        return nil
    }

    /// 退出：把当前号上的会话清掉
    func clearLiveSession() {
        if let s = CredentialVault.string(Self.liveAccountKey),
           let id = UUID(uuidString: s) {
            CredentialVault.remove(cookiePrefix + id.uuidString)
            lock.lock()
            var list = readList()
            if let i = list.firstIndex(where: { $0.id == id }) {
                list[i].health = .untested
                list[i].lastError = ""
                writeList(list)
            }
            lock.unlock()
        }
        CredentialVault.remove(Self.liveCookieKey)
        CredentialVault.remove(Self.liveAccountKey)
    }

    // MARK: - 状态记账

    func markSuccess(_ id: UUID) {
        lock.lock()
        var list = readList()
        if let i = list.firstIndex(where: { $0.id == id }) {
            list[i].health = .healthy
            list[i].failCount = 0
            list[i].lastError = ""
            list[i].cooldownUntil = nil
            list[i].lastUsedAt = Date()
            list[i].usedCount += 1
            writeList(list)
        }
        lock.unlock()
    }

    /// 失败：轻的歇一会儿（1 分 → 5 分 → 15 分 → 1 小时），密码错了这种重的直接标失效
    func markFailure(_ id: UUID, error: String, hard: Bool = false) {
        lock.lock()
        var list = readList()
        if let i = list.firstIndex(where: { $0.id == id }) {
            list[i].failCount += 1
            list[i].lastError = error
            list[i].lastUsedAt = Date()
            if hard || list[i].failCount >= 4 {
                list[i].health = .dead
                list[i].cooldownUntil = nil
            } else {
                let steps: [Double] = [60, 300, 900, 3600]
                let step = steps[min(list[i].failCount - 1, steps.count - 1)]
                list[i].health = .cooling
                list[i].cooldownUntil = Date().addingTimeInterval(step)
            }
            writeList(list)
        }
        lock.unlock()
    }

    func clearCooling() {
        lock.lock()
        var list = readList()
        for i in list.indices {
            list[i].cooldownUntil = nil
            list[i].failCount = 0
            if list[i].health == .cooling { list[i].health = .untested }
        }
        writeList(list)
        lock.unlock()
    }

    func resetHealth(_ id: UUID) {
        lock.lock()
        var list = readList()
        if let i = list.firstIndex(where: { $0.id == id }) {
            list[i].health = .untested
            list[i].failCount = 0
            list[i].cooldownUntil = nil
            list[i].lastError = ""
            writeList(list)
        }
        lock.unlock()
    }

    // MARK: - 挑号

    /// 下一个该试的号：跳过失效和冷却中的，按「最久没用」排
    func nextCandidate(excluding: Set<UUID> = []) -> MissAVAccount? {
        let all = accounts
        let pool = all.filter { !excluding.contains($0.id) && $0.isUsable }
        let sorted = pool.sorted { a, b in
            let ta = a.lastUsedAt?.timeIntervalSince1970 ?? 0
            let tb = b.lastUsedAt?.timeIntervalSince1970 ?? 0
            if ta == tb {
                return (a.health == .untested ? 0 : 1) < (b.health == .untested ? 0 : 1)
            }
            return ta < tb
        }
        return sorted.first
    }

    func hasUsable() -> Bool { accounts.contains { $0.isUsable } }

    // MARK: - 钥匙串

    private func keychainSet(_ value: String, for id: UUID) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: passService,
            kSecAttrAccount as String: id.uuidString
        ]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }

    private func keychainGet(_ id: UUID) -> String? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: passService,
            kSecAttrAccount as String: id.uuidString,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data,
              let s = String(data: data, encoding: .utf8) else { return nil }
        return s
    }

    private func keychainDelete(_ id: UUID) {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: passService,
            kSecAttrAccount as String: id.uuidString
        ]
        SecItemDelete(q as CFDictionary)
    }
}
