import Foundation
import Security

/// 115 登录态保险箱。
///
/// 只有一个目标：扫一次二维码，之后一直用下去，别老让人重扫。
/// 三件事撑住它：
///
/// 1. **两处落地，都是加密的**：钥匙串一份（ThisDeviceOnly）+ 偏好设置一份（AES-GCM，
///    密钥在钥匙串里）。以前还在文稿目录、应用支持目录各放一份「异或 + base64」的副本——
///    那种东西等于明文，文稿目录还能在「文件」App 里翻出来，已经全部去掉，
///    老版本留下的那两份文件启动时顺手清掉。覆盖安装 / 升级都能接着用。
/// 2. **跟着请求续期**：115 每次回包都可能下发新 cookie，拿到就并进登录态。
///    登录寿命就这么跟着一次次使用往后滚，而不是躺在原地等它凉。
///    并号保护：UID 对不上的一律不采纳，绝不把两个号串在一起。
/// 3. **记时间**：最后一次「115 亲口说有效」的时刻存下来，给界面看，
///    也给保活做节流（启动、回前台、开播前按需静默续一次）。
/// 4. **来历与身份**：记下这份登录态是扫码来的还是密码来的、属于哪个号，
///    扫码来的那份会锁住当时那台设备身份（UA），不许别的登录方式顶掉。
final class Cloud115Session {

    static let shared = Cloud115Session()

    /// 115 登录态的关键字段，少一个都不当登录成功
    static let cookieKeys = ["UID", "CID", "SEID", "KID"]

    private let prefCookie = "nv.115.cookie"
    private let prefUA     = "nv.115.ua"
    private let prefLastOK = "nv.115.lastOK"
    private let prefOrigin = "nv.115.session.origin"
    private let prefUID    = "nv.115.session.uid"
    private let prefSaved  = "nv.115.session.savedAt"

    private let fileName = ".nv115.session"
    /// 老版本那份「异或 + base64」副本的掩码，只用于一次性迁移
    private static let legacyMask: [UInt8] = [0x6E, 0x76, 0x31, 0x31, 0x35, 0x53, 0x45, 0x53]
    private let keyService = "live.zaka.nightvault.115"
    private let keyAccount = "session"

    private let lock = NSLock()
    private var memory: String?

    private init() {}

    // MARK: - 读

    /// 现在的登录态。三层里哪层有就用哪层，顺手回填其它层。
    var cookie: String? {
        lock.lock()
        if let m = memory, !m.isEmpty { lock.unlock(); return m }
        lock.unlock()

        if let s = CredentialVault.string(prefCookie), !s.isEmpty {
            lock.lock(); memory = s; lock.unlock()
            return s
        }

        // 偏好设置没了（清过数据 / 覆盖安装）：翻钥匙串。
        // 侧载的 App 拿不到钥匙串权限时会失败，失败就往下走。
        if let s = keychainRead(), !s.isEmpty {
            adopt(s)
            return s
        }

        // 最后：老版本留在沙盒里的可逆副本。读出来迁移成密文，然后立刻删掉那份文件。
        if let s = migrateLegacyFile(), !s.isEmpty {
            adopt(s)
            return s
        }

        return nil
    }

    /// 登录态算不算数：UID / CID / SEID 三个在就行。
    /// KID 不是每一次下发都会有，以前把它也算进必要条件，结果扫码拿到的登录态
    /// 时好时坏地被判成「没登录」，人就被反复推去扫码——这次把这个坑填了。
    var isLoggedIn: Bool {
        guard let c = cookie else { return false }
        return Cloud115Session.requiredKeys.allSatisfy { c.contains("\($0)=") }
    }

    static let requiredKeys = ["UID", "CID", "SEID"]

    /// 有没有那四项齐全（扫码那一刻的判定用，比 isLoggedIn 严一点）
    static func looksComplete(_ raw: String) -> Bool {
        let map = parse(raw)
        return map["UID"] != nil && map["CID"] != nil && map["SEID"] != nil
    }

    // MARK: - 写

    /// 存一份登录态。origin 记下它是怎么来的：
    /// - "qr"       扫码登录（默认，最稳：身份就是这台 iPad）
    /// - "password" 账号密码页自动登录
    /// - "web"      网页登录页扫码
    func save(_ cookie: String, ua: String? = nil, origin: String? = nil) {
        let raw = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        // 落盘那一刻就先瘦身：核心四项照留，其余压到预算内。
        // 这一步挡的正是「攒了几十个字段 → 播放请求被顶回 400」。
        let cleaned = Cloud115Session.sanitize(raw)
        let trimmed = cleaned.isEmpty ? raw : cleaned
        lock.lock(); memory = trimmed; lock.unlock()
        writeAll(trimmed)
        if let ua, !ua.isEmpty {
            UserDefaults.standard.set(ua, forKey: prefUA)
        }
        if let origin, !origin.isEmpty {
            UserDefaults.standard.set(origin, forKey: prefOrigin)
        }
        if let uid = Cloud115Session.parse(trimmed)["UID"], !uid.isEmpty {
            UserDefaults.standard.set(uid, forKey: prefUID)
        }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: prefSaved)
    }

    /// 从别的备份里捞回来的那份，顺手把其余几处补齐
    private func adopt(_ s: String) {
        writeAll(s)
        if let uid = Cloud115Session.parse(s)["UID"], !uid.isEmpty {
            UserDefaults.standard.set(uid, forKey: prefUID)
        }
        if UserDefaults.standard.object(forKey: prefSaved) == nil {
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: prefSaved)
        }
        lock.lock(); memory = s; lock.unlock()
    }

    /// 两处一起写：偏好设置（AES-GCM）/ 钥匙串（ThisDeviceOnly）。
    /// 两份都只在本机可解，包里、文件 App 里都拿不到任何明文登录态。
    private func writeAll(_ s: String) {
        guard !s.isEmpty else { return }
        CredentialVault.set(s, key: prefCookie)
        keychainWrite(s)
        purgeLegacyFiles()
    }

    // MARK: - 打开即用 / 退出不掉

    /// App 起来第一件事：把本机任意一份备份读进内存，顺手把缺的那几处补齐。
    ///
    /// 以前是等第一次有人问「登录没有」才去摸磁盘，播放页、115 页、挂载页
    /// 各自摸一遍。现在启动就读完，后面任何界面判断都不用再碰 IO，
    /// 打开客户端的那一刻登录态就已经在了。
    @discardableResult
    func preload() -> Bool {
        lock.lock()
        let have = !(memory ?? "").isEmpty
        lock.unlock()
        if have { return true }
        guard let best = bestBackup() else { return false }
        adopt(best)
        return true
    }

    /// 本机现存几份可用备份（体检用，0～2）
    var backupCount: Int {
        var n = 0
        if let s = CredentialVault.string(prefCookie), !s.isEmpty { n += 1 }
        if let s = keychainRead(), !s.isEmpty { n += 1 }
        return n
    }

    /// 从两处里挑最靠得住的那一份：核心三项齐全的优先，其次字段更多的那份
    private func bestBackup() -> String? {
        var cands: [String] = []
        if let s = CredentialVault.string(prefCookie), !s.isEmpty { cands.append(s) }
        if let s = keychainRead(), !s.isEmpty { cands.append(s) }
        return cands.sorted { a, b in
            let ca = Cloud115Session.looksComplete(a)
            let cb = Cloud115Session.looksComplete(b)
            if ca != cb { return ca }
            return a.count > b.count
        }.first
    }

    /// 把内存里这份最新登录态重写回四处。
    ///
    /// 进后台 / 收到退出通知时调一次：115 在请求回包里续下来的 cookie
    /// 万一只落在内存（进程被系统顺手收掉就没了），这一下就全补进磁盘。
    /// 不重置「保存时间」，也不改动来历 / 身份这些旁注。
    func persist() {
        lock.lock()
        let s = memory
        lock.unlock()
        guard let s, !s.isEmpty else { return }
        writeAll(s)
    }

    /// 四处备份体检 + 修复：能读到哪份就把其余几处补齐，返回补齐后有几份。
    ///
    /// 覆盖安装、清缓存、钥匙串权限时有时无，这几种情况下备份会缺一角。
    /// 启动时补一次，下次再遇到同一种情况就不至于真的掉登录。
    @discardableResult
    func auditAndRepair() -> Int {
        if let best = bestBackup() { adopt(best) }
        return backupCount
    }

    /// 这份登录态是怎么来的（qr / password / web），老版本存下的按二维码算
    var origin: String {
        let o = UserDefaults.standard.string(forKey: prefOrigin) ?? ""
        return o.isEmpty ? "qr" : o
    }

    var originText: String {
        switch origin {
        case "qr": return "扫码登录"
        case "password": return "账号密码登录"
        case "web": return "网页扫码登录"
        case "bridge": return "借自 iPad 保管端"
        case "preset": return "随包登录态"
        default: return "登录"
        }
    }

    /// 这份登录态属于哪个号（UID），换号保护要用
    var accountUID: String? {
        guard let c = cookie else { return nil }
        return Cloud115Session.parse(c)["UID"]
    }

    var savedAt: Date? {
        let t = UserDefaults.standard.double(forKey: prefSaved)
        return t > 0 ? Date(timeIntervalSince1970: t) : nil
    }

    /// 是不是扫码来的（扫码这份锁设备身份，不许别的登录方式顶掉）
    var isQR: Bool { origin == "qr" }

    /// 只调过保存的 UA（登录那一刻的浏览器身份），115 认这个
    var storedUA: String? {
        let u = UserDefaults.standard.string(forKey: prefUA) ?? ""
        return u.isEmpty ? nil : u
    }

    func clear() {
        lock.lock(); memory = nil; lock.unlock()
        CredentialVault.remove(prefCookie)
        UserDefaults.standard.removeObject(forKey: prefLastOK)
        UserDefaults.standard.removeObject(forKey: prefOrigin)
        UserDefaults.standard.removeObject(forKey: prefUID)
        UserDefaults.standard.removeObject(forKey: prefSaved)
        purgeLegacyFiles()
        keychainDelete()
    }

    // MARK: - 续期：把 115 新下发的 cookie 并进来

    /// 并一批新 cookie。返回是否真的更新了。
    /// 换号保护：新 cookie 里的 UID 跟手上这份不是同一个号，直接不收——
    /// 宁可这次不更新，也不能把两个号的会话串成一锅。
    @discardableResult
    func absorb(_ incoming: [String: String]) -> Bool {
        guard !incoming.isEmpty else { return false }
        guard let cur = cookie, !cur.isEmpty else { return false }

        var map = Cloud115Session.parse(cur)
        if let mine = map["UID"], let other = incoming["UID"],
           !other.isEmpty, mine != other {
            return false
        }

        var changed = false
        // 只并清洗过的：埋点长串、带分号的值一概进不来，
        // 免得这条登录态每用一次就胖一圈
        let cleanPairs: [(String, String)] = Cloud115Session.sanitize(incoming)
        let clean = Dictionary(cleanPairs, uniquingKeysWith: { _, b in b })
        for (k, v) in clean where !k.isEmpty && !v.isEmpty {
            if map[k] != v {
                map[k] = v
                changed = true
            }
        }
        guard changed else { return false }
        guard map["UID"] != nil, map["CID"] != nil, map["SEID"] != nil else { return false }

        save(Cloud115Session.join(map))
        return true
    }

    static func parse(_ raw: String) -> [String: String] {
        var map: [String: String] = [:]
        for part in raw.split(separator: ";") {
            let t = part.trimmingCharacters(in: .whitespaces)
            guard let eq = t.firstIndex(of: "=") else { continue }
            let k = String(t[..<eq])
            let v = String(t[t.index(after: eq)...])
            guard !k.isEmpty, !v.isEmpty else { continue }
            map[k] = v
        }
        return map
    }

    static func join(_ map: [String: String]) -> String {
        sanitize(map).map { "\($0.0)=\($0.1)" }.joined(separator: "; ")
    }

    /// 登录态里那个数字 user_id（UID 是 `84678387_A1_1795147658` 这种形状，取头一段）。
    ///
    /// 115 现在这批接口（`/files/video`、`/files/download`）光带 cookie 已经不够，
    /// 少了 user_id 会回「登录超时」或一张 403 空包——看着像登录失效，
    /// 其实是少一个参数。能取到就一律带上。
    static func userID(from raw: String) -> String? {
        let uid = parse(raw)["UID"] ?? ""
        guard let head = uid.split(separator: "_").first else { return nil }
        let digits = String(head).trimmingCharacters(in: .whitespaces)
        guard !digits.isEmpty, digits.allSatisfy({ $0.isNumber }) else { return nil }
        return digits
    }

    /// 这句话是不是「115 不认这份登录态」的意思。
    ///
    /// 只要命中，就该拿包里那份预置登录态顶上——而不是把这句话甩给人看。
    /// 115 的原话五花八门：「登录超时，请重新登录」「请先登录」「登录已失效」
    /// 「get user info failed」……所以按关键词认，不认识的一律当网络问题（不折腾登录态）。
    static func isAuthError(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        let t = text.lowercased()
        let words = ["登录超时", "请先登录", "未登录", "登录失效", "登录已失效", "重新登录",
                     "登录过期", "账号登录", "not login", "login required", "not_login",
                     "get user info failed", "token expired", "401"]
        return words.contains { t.contains($0) }
    }

    // MARK: - 请求头预算（治 400 Request Header Or Cookie Too Large）

    /// 115 的网关对请求头长度有硬上限。整条登录态串一旦撑大，
    /// 播放页那条 m3u8 请求就会被直接顶回去，屏幕上出来一张白底报错页：
    /// `400 Bad Request · Request Header Or Cookie Too Large`。
    ///
    /// 根源不是「cookie 坏了」，而是这串登录态会随着使用一直长——115 每趟回包
    /// 都会下发一堆埋点、A/B 标记、语言偏好之类的字段，以前照单全收；
    /// 攒了几十上百个之后，随便一条请求的 Cookie 头就超了。
    ///
    /// 所以这里设个死线：核心四项一个不落，其余只在预算里挑短的捎带，
    /// 总长压死在 1800 字节以内。够 115 认身份，也绝不会再撑爆任何一个网关。
    static let maxTotalBytes = 1800
    /// 单个字段的值上限。超过这个长度基本不是鉴权用的，是埋点里的长串
    static let maxValueBytes = 512
    static let maxNameBytes  = 64

    /// 核心四项，永远留（UID/CID/SEID 是身份，KID 有就用）
    static let essentialKeys = ["UID", "CID", "SEID", "KID"]
    /// 还认得出跟 115 鉴权沾边的，预算够就带上
    static let helpfulKeys = ["PHPSESSID", "UID_", "CID_", "SEID_", "KID_", "acw_tc"]

    /// 设备类 cookie：跟登录态无关，是 115 认「这台设备」用的那几项。
    ///
    /// 清理登录态的时候必须留着——全删等于每轮都装成一台全新设备，
    /// 115 看到「新设备」就更容易甩安全验证过来。真正该清的是那些
    /// 埋点、A/B 分组、语言偏好，它们没有任何鉴权价值，只会把请求头撑大。
    static let deviceKeys = ["__snaker__id", "acw_tc", "acw_sc__v2", "nocase"]

    /// 清洗一份 cookie 字典 → 按优先级排好的 (名, 值) 列表。
    ///
    /// 三条：① 塞进 Cookie 头会把它撑坏的值直接扔（分号/逗号/换行）；
    /// ② 超长字段扔；③ 总长超预算的，先保核心，剩下的短字段优先。
    static func sanitize(_ map: [String: String]) -> [(String, String)] {
        var values: [String: String] = [:]
        for (rawK, rawV) in map {
            let k = rawK.trimmingCharacters(in: .whitespaces)
            let v = rawV.trimmingCharacters(in: .whitespaces)
            guard !k.isEmpty, !v.isEmpty else { continue }
            guard k.utf8.count <= maxNameBytes, v.utf8.count <= maxValueBytes else { continue }
            // 这些字符一进 Cookie 头，后面的字段全被解析坏，115 直接判请求非法
            guard !k.contains("="), !k.contains(";"), !k.contains(","),
                  !v.contains(";"), !v.contains(","),
                  !v.contains("\n"), !v.contains("\r"), !v.contains(" ") else { continue }
            values[k] = v
        }

        var out: [(String, String)] = []
        var used = 0
        func push(_ k: String, _ v: String, force: Bool = false) {
            let cost = k.utf8.count + v.utf8.count + 2     // "键=值; "
            guard force || used + cost <= maxTotalBytes else { return }
            out.append((k, v))
            used += cost
        }

        // 核心四项不参与预算判断：少一个 115 就不认这是登录态了
        for k in essentialKeys {
            if let v = values.removeValue(forKey: k) { push(k, v, force: true) }
        }
        for k in helpfulKeys {
            if let v = values.removeValue(forKey: k) { push(k, v) }
        }
        // 剩下的按值长度从短到长排：短的多半是鉴权链路里的，
        // 长的那批基本是埋点和 A/B 标记，扔了 115 也不会管
        for (k, v) in values.sorted(by: {
            $0.value.utf8.count != $1.value.utf8.count
                ? $0.value.utf8.count < $1.value.utf8.count
                : $0.key < $1.key
        }) {
            push(k, v)
        }
        return out
    }

    /// 一条现成的 cookie 串 → 清洗过、压到预算内的
    static func sanitize(_ raw: String) -> String {
        sanitize(parse(raw)).map { "\($0.0)=\($0.1)" }.joined(separator: "; ")
    }

    // MARK: - 最后一次确认有效的时间

    var lastVerified: Date? {
        get {
            let t = UserDefaults.standard.double(forKey: prefLastOK)
            return t > 0 ? Date(timeIntervalSince1970: t) : nil
        }
        set {
            if let d = newValue {
                UserDefaults.standard.set(d.timeIntervalSince1970, forKey: prefLastOK)
            } else {
                UserDefaults.standard.removeObject(forKey: prefLastOK)
            }
        }
    }

    func markVerified() { lastVerified = Date() }

    /// 距离上次确认过了多久（秒）。从没确认过就是很大一个数。
    var secondsSinceVerified: TimeInterval {
        guard let t = lastVerified else { return .greatestFiniteMagnitude }
        return Date().timeIntervalSince(t)
    }

    /// 给界面看的一句话
    var verifiedText: String {
        guard lastVerified != nil else { return "还没跟 115 对过" }
        let s = secondsSinceVerified
        if s < 120 { return "刚刚续过" }
        if s < 3600 { return "\(Int(s / 60)) 分钟前续过" }
        if s < 86400 { return "\(Int(s / 3600)) 小时前续过" }
        return "\(Int(s / 86400)) 天前续过"
    }

    // MARK: - 老版本留下的可逆副本（清掉，不再写）

    /// 老版本在文稿目录、应用支持目录各写过一份「异或 + base64」的登录态副本，
    /// 这里只用于升级时把它搬进保险箱，搬完立刻销毁。
    private func migrateLegacyFile() -> String? {
        let fm = FileManager.default
        var dirs: [URL] = []
        if let d = fm.urls(for: .documentDirectory, in: .userDomainMask).first { dirs.append(d) }
        if let d = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first { dirs.append(d) }
        for d in dirs {
            let f = d.appendingPathComponent(fileName)
            guard let data = try? Data(contentsOf: f),
                  let b64 = String(data: data, encoding: .utf8),
                  let raw = Data(base64Encoded: b64.trimmingCharacters(in: .whitespacesAndNewlines))
            else { continue }
            try? fm.removeItem(at: f)
            let arr = [UInt8](raw)
            guard !arr.isEmpty else { continue }
            var out = [UInt8](repeating: 0, count: arr.count)
            for i in 0..<arr.count { out[i] = arr[i] ^ Self.legacyMask[i % Self.legacyMask.count] }
            if let s = String(bytes: out, encoding: .utf8), !s.isEmpty { return s }
        }
        return nil
    }

    /// 老版本在文稿目录、应用支持目录各写过一份「异或 + base64」的登录态副本。
    /// 那两份等于明文，文稿目录还能被「文件」App 直接翻出来。现在一有写盘动作就顺手删掉，
    /// 只留钥匙串和保险箱这两份真正的密文。
    private func purgeLegacyFiles() {
        let fm = FileManager.default
        var dirs: [URL] = []
        if let d = fm.urls(for: .documentDirectory, in: .userDomainMask).first { dirs.append(d) }
        if let d = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first { dirs.append(d) }
        for d in dirs {
            let f = d.appendingPathComponent(fileName)
            if fm.fileExists(atPath: f.path) { try? fm.removeItem(at: f) }
        }
    }

    // MARK: - 钥匙串
    //
    // 侧载安装的包没有钥匙串权限时会直接返回失败，这里一律静默跳过，
    // 不能因为钥匙串写不进去就让整个登录流程失败。

    private func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keyService,
            kSecAttrAccount as String: keyAccount
        ]
    }

    private func keychainRead() -> String? {
        var q = baseQuery()
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let st = SecItemCopyMatching(q as CFDictionary, &out)
        guard st == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    private func keychainWrite(_ s: String) {
        let data = Data(s.utf8)
        let q = baseQuery()
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let st = SecItemUpdate(q as CFDictionary, attrs as CFDictionary)
        if st == errSecItemNotFound {
            var add = q
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(add as CFDictionary, nil)
        }
    }

    private func keychainDelete() {
        SecItemDelete(baseQuery() as CFDictionary)
    }
}
