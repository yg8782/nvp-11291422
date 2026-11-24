import Foundation
import CryptoKit
import Security

/// 账号凭据的本地保险箱。
///
/// 以前 JavDB / MissAV 的会话串是明文塞在偏好设置里的，越狱设备或者备份一翻就全露；
/// 115 那份早就是加密的，三个号规矩不统一。这里统一收口：
/// - 密文 AES-GCM，密钥 32 字节随机生成一次、存钥匙串，只留在这台设备上；
/// - 老版本留下的明文，读到的那一次顺手加密迁移，不用用户重登；
/// - 密钥没了（换设备 / 重装）解不开，就当没登录，清掉旧密文重新登录，不会崩。
enum CredentialVault {

    private static let service = "com.nightvault.credvault"
    private static let account = "master-key"
    private static let prefix = "v1:"
    private static let lock = NSLock()
    private static var cachedKey: SymmetricKey?
    /// 钥匙串用不了时记一下，别每次读写都去试一遍
    private static var keyUnavailable = false

    // MARK: - 读

    static func string(_ key: String) -> String? {
        guard let raw = UserDefaults.standard.string(forKey: key), !raw.isEmpty else { return nil }

        // 老明文：就地迁移成密文，返回原文让调用方照常用
        guard raw.hasPrefix(prefix) else {
            set(raw, key: key)
            return raw
        }

        // 钥匙串拿不到（侧载环境可能没这个权限）：换本机派生的兜底密钥解，
        // 绝不写明文，也绝不因为读不到就把密文删掉
        guard let mk = masterKey() ?? fallbackKey() else { return nil }

        guard let data = Data(base64Encoded: String(raw.dropFirst(prefix.count))),
              let box = try? AES.GCM.SealedBox(combined: data),
              let plain = try? AES.GCM.open(box, using: mk),
              let text = String(data: plain, encoding: .utf8) else {
            // 密文本身坏了 / 密钥彻底对不上：留着不删，只当这次读不到
            return nil
        }
        return text
    }

    // MARK: - 写

    static func set(_ value: String, key: String) {
        guard !value.isEmpty else {
            remove(key)
            return
        }
        guard let mk = masterKey() ?? fallbackKey(),
              let plain = value.data(using: .utf8),
              let box = try? AES.GCM.seal(plain, using: mk),
              let combined = box.combined else {
            // 连兜底密钥都拿不到（极端情况）：这次就不存。
            // 宁可让用户重登一次，也绝不把明文写进偏好设置——那是整个加固里最脆的一环。
            return
        }
        UserDefaults.standard.set(prefix + combined.base64EncodedString(), forKey: key)
    }

    static func remove(_ key: String) {
        UserDefaults.standard.removeObject(forKey: key)
    }

    static func isEncrypted(_ key: String) -> Bool {
        (UserDefaults.standard.string(forKey: key) ?? "").hasPrefix(prefix)
    }

    // MARK: - 兜底密钥（钥匙串彻底用不了时）

    private static let seedName = ".vkseed"
    private static var cachedFallback: SymmetricKey?

    /// 钥匙串不可用时的兜底密钥：沙盒里一份 32 字节随机 seed，用 HKDF 派生。
    ///
    /// 这不是终点，但比「退回明文」强一大截：密文和 seed 都带文件保护，
    /// 单个文件被拷走解不开；而且 seed 放在 Application Support，
    /// 不在「文件」App 能翻到的目录里。
    private static func fallbackKey() -> SymmetricKey? {
        lock.lock()
        defer { lock.unlock() }
        if let k = cachedFallback { return k }

        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        try? fm.createDirectory(at: base, withIntermediateDirectories: true)
        let url = base.appendingPathComponent(seedName)

        var seed: Data
        if let d = try? Data(contentsOf: url), d.count == 32 {
            seed = d
        } else {
            var bytes = [UInt8](repeating: 0, count: 32)
            let ok = bytes.withUnsafeMutableBytes { buf -> Bool in
                guard let base = buf.baseAddress else { return false }
                return SecRandomCopyBytes(kSecRandomDefault, 32, base) == errSecSuccess
            }
            guard ok else { return nil }
            seed = Data(bytes)
            try? seed.write(to: url,
                            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }

        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: seed),
                                        salt: Data("nv.vault.fallback".utf8),
                                        info: Data("credvault".utf8),
                                        outputByteCount: 32)
        cachedFallback = key
        return key
    }

    // MARK: - 主密钥

    private static func masterKey() -> SymmetricKey? {
        lock.lock()
        defer { lock.unlock() }
        if let k = cachedKey { return k }
        if keyUnavailable { return nil }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var out: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
           let data = out as? Data, data.count == 32 {
            let k = SymmetricKey(data: data)
            cachedKey = k
            return k
        }

        var bytes = [UInt8](repeating: 0, count: 32)
        let ok = bytes.withUnsafeMutableBytes { buf -> Bool in
            guard let base = buf.baseAddress else { return false }
            return SecRandomCopyBytes(kSecRandomDefault, 32, base) == errSecSuccess
        }
        guard ok else { return nil }
        let data = Data(bytes)
        let add: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let status = SecItemAdd(add as CFDictionary, nil)
        // 密钥存不进钥匙串 = 重启就丢，那这份密文留着等于给用户埋雷，
        // 干脆整层退回明文，功能照旧能用
        guard status == errSecSuccess || status == errSecDuplicateItem else {
            keyUnavailable = true
            return nil
        }
        // 并发下别人先写进去了：以钥匙串里那份为准，不然后重启就解不开
        if status == errSecDuplicateItem {
            var again: CFTypeRef?
            if SecItemCopyMatching(query as CFDictionary, &again) == errSecSuccess,
               let d = again as? Data, d.count == 32 {
                let k2 = SymmetricKey(data: d)
                cachedKey = k2
                return k2
            }
        }
        let k = SymmetricKey(data: data)
        cachedKey = k
        return k
    }
}
