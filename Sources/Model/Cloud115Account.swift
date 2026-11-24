import Foundation
import Security

/// 115 账号密码的保管。
///
/// 规矩只有一条：**包里不带任何账号密码**。
/// 第一次自己填一次，之后靠钥匙串 + 自动重登，不用再填。
///
/// - 密码只进**钥匙串**（ThisDeviceOnly：不上 iCloud、不跟备份走、换设备带不走）。
/// - 侧载的包万一拿不到钥匙串，退到 `CredentialVault`（AES-GCM，密钥同样只留本机），
///   不再往沙盒里写「异或 + base64」那种一解就开的副本。
/// - 密码只用来「重新登录」，平时不参与任何请求；cookie 还在的时候一次都不会用到。
final class Cloud115Account {

    static let shared = Cloud115Account()

    private let service = "live.zaka.nightvault.115.cred"
    private let prefAccount = "nv.115.account"
    /// 钥匙串不可用时，整串（账号 + 密码）加密后放这里
    private let prefPair = "nv.115.pair"
    /// 老版本留下的可逆副本，启动时清掉
    private let legacyFileName = ".nv115.cred"

    private let lock = NSLock()
    private var cache: (account: String, password: String)?

    /// 老版本那份「异或 + base64」副本的掩码，只用于一次性迁移
    private static let legacyMask: [UInt8] = [0x43, 0x72, 0x65, 0x64, 0x31, 0x31, 0x35, 0x21]

    private init() {}

    // MARK: - 读

    var account: String? {
        if let c = pair() { return c.account }
        return nil
    }

    var password: String? {
        if let c = pair() { return c.password }
        return nil
    }

    var hasSaved: Bool {
        guard let c = pair() else { return false }
        return !c.account.isEmpty && !c.password.isEmpty
    }

    /// 界面显示用：138****8888 / 邮箱只留前两位
    var masked: String {
        guard let a = account, !a.isEmpty else { return "" }
        if a.contains("@") {
            let parts = a.split(separator: "@", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return "已保存" }
            let head = String(parts[0].prefix(2))
            return "\(head)***@\(parts[1])"
        }
        if a.count >= 11 {
            let head = String(a.prefix(3))
            let tail = String(a.suffix(4))
            return "\(head)****\(tail)"
        }
        if a.count >= 4 {
            return "\(String(a.prefix(1)))***\(String(a.suffix(1)))"
        }
        return "已保存"
    }

    private func pair() -> (account: String, password: String)? {
        lock.lock()
        if let c = cache, !c.account.isEmpty { lock.unlock(); return c }
        lock.unlock()

        // 一、钥匙串（最靠得住）
        if let raw = keychainRead(), let c = Cloud115Account.split(raw), !c.password.isEmpty {
            lock.lock(); cache = c; lock.unlock()
            return c
        }

        // 二、AES 保险箱（钥匙串权限时有时无的侧载环境）
        if let raw = CredentialVault.string(prefPair), let c = Cloud115Account.split(raw),
           !c.password.isEmpty {
            lock.lock(); cache = c; lock.unlock()
            // 顺手补回钥匙串，下次直接命中
            keychainWrite(raw)
            return c
        }

        // 三、老版本留在沙盒里的可逆副本：读出来迁移进钥匙串，然后立刻删掉那份文件
        if let c = migrateLegacyFile() {
            save(account: c.account, password: c.password)
            return c
        }

        // 四、只存了账号（老版本或用户只填了号）
        let acc = CredentialVault.string(prefAccount) ?? ""
        guard !acc.isEmpty else { return nil }
        return (acc, "")
    }

    private static func split(_ raw: String) -> (account: String, password: String)? {
        let parts = raw.components(separatedBy: "\u{1}")
        guard let a = parts.first, !a.isEmpty else { return nil }
        let p = parts.count > 1 ? parts[1] : ""
        return (a, p)
    }

    // MARK: - 写

    func save(account: String, password: String) {
        let a = account.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !a.isEmpty else { return }
        let p = password
        lock.lock(); cache = (a, p); lock.unlock()

        CredentialVault.set(a, key: prefAccount)
        let raw = "\(a)\u{1}\(p)"
        CredentialVault.set(raw, key: prefPair)
        keychainWrite(raw)
    }

    /// 只改密码（账号不动）
    func updatePassword(_ p: String) {
        if let a = account, !a.isEmpty { save(account: a, password: p) }
    }

    func clear() {
        lock.lock(); cache = nil; lock.unlock()
        CredentialVault.remove(prefAccount)
        CredentialVault.remove(prefPair)
        keychainDelete()
        purgeLegacyFile()
    }

    // MARK: - 老版本留下的可逆副本（迁移一次，然后删掉）

    private func migrateLegacyFile() -> (account: String, password: String)? {
        let fm = FileManager.default
        var dirs: [URL] = []
        if let d = fm.urls(for: .documentDirectory, in: .userDomainMask).first { dirs.append(d) }
        if let d = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first { dirs.append(d) }
        for d in dirs {
            let f = d.appendingPathComponent(legacyFileName)
            guard let data = try? Data(contentsOf: f),
                  let b64 = String(data: data, encoding: .utf8),
                  let raw = Data(base64Encoded: b64.trimmingCharacters(in: .whitespacesAndNewlines))
            else { continue }
            try? fm.removeItem(at: f)
            let arr = [UInt8](raw)
            guard !arr.isEmpty else { continue }
            var out = [UInt8](repeating: 0, count: arr.count)
            for i in 0..<arr.count { out[i] = arr[i] ^ Self.legacyMask[i % Self.legacyMask.count] }
            if let s = String(bytes: out, encoding: .utf8),
               let c = Self.split(s), !c.password.isEmpty {
                return c
            }
        }
        return nil
    }

    /// 清掉老版本留下的可逆副本（用户主动清账号时用）
    private func purgeLegacyFile() {
        let fm = FileManager.default
        var dirs: [URL] = []
        if let d = fm.urls(for: .documentDirectory, in: .userDomainMask).first { dirs.append(d) }
        if let d = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first { dirs.append(d) }
        for d in dirs {
            let f = d.appendingPathComponent(legacyFileName)
            if fm.fileExists(atPath: f.path) { try? fm.removeItem(at: f) }
        }
    }

    // MARK: - 钥匙串

    private func keyQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "115"
        ]
    }

    private func keychainRead() -> String? {
        var q = keyQuery()
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let st = SecItemCopyMatching(q as CFDictionary, &out)
        guard st == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    private func keychainWrite(_ s: String) {
        let data = Data(s.utf8)
        let q = keyQuery()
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
        SecItemDelete(keyQuery() as CFDictionary)
    }
}
