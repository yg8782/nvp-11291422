import Foundation
import CryptoKit

enum VaultError: LocalizedError {
    case badURL
    case badResponse(Int)
    case emptyLibrary

    var errorDescription: String? {
        switch self {
        case .badURL:               return "站点地址不对"
        case .badResponse(let c):   return "站点没响应（\(c)）"
        case .emptyLibrary:         return "片单是空的"
        }
    }
}

/// 直接读站上的 JSON 片单，不依赖网页。
struct VaultAPI {
    /// 规范化站点地址
    static func normalize(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { s = Defaults.siteBase }
        if !s.lowercased().hasPrefix("http") { s = "https://" + s }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    static func absolute(_ path: String, base: String) -> URL? {
        let p = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.isEmpty else { return nil }
        if p.lowercased().hasPrefix("http") { return URL(string: p) }
        let b = normalize(base)
        let joined = p.hasPrefix("/") ? b + p : b + "/" + p
        return URL(string: joined)
    }

    /// 站点片单是加密的，只有客户端能解；陌生爬虫抓下来是乱码
    private static let vaultKeyText = "NightVault/v15/vault-secret/2026"

    static func vaultDecrypt(_ data: Data) throws -> Data {
        let key = SymmetricKey(data: SHA256.hash(data: Data(vaultKeyText.utf8)))
        let box = try AES.GCM.SealedBox(combined: data)
        return try AES.GCM.open(box, using: key)
    }

    private static func fetchData(_ path: String, root: String) async throws -> Data {
        guard let url = URL(string: root + path) else { throw VaultError.badURL }
        var req = URLRequest(url: url)
        req.timeoutInterval = 25
        req.setValue("NightVault/2.0 (iPad)", forHTTPHeaderField: "User-Agent")
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        let (data, response) = try await URLSession.shared.data(for: req)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw VaultError.badResponse(http.statusCode)
        }
        return data
    }

    static func fetchLibrary(base: String) async throws -> [VideoItem] {
        let root = normalize(base)

        // 先拿加密版；解不开再退老接口（兼容旧站点）
        var data: Data
        do {
            let enc = try await fetchData("/home-data.enc", root: root)
            data = try vaultDecrypt(enc)
        } catch {
            data = try await fetchData("/home-data.json", root: root)
        }

        guard
            let rootObj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let rawItems = rootObj["items"] as? [[String: Any]]
        else {
            throw VaultError.emptyLibrary
        }

        let all = rawItems.compactMap { VideoItem(json: $0) }
        // 不收录 Slayed、Vixen Plus 系列
        let items = all.filter { item in
            !item.tags.contains { tag in
                let t = tag.lowercased().replacingOccurrences(of: " ", with: "")
                return t == "slayed" || t == "vixenplus" || t == "vixen+"
            }
        }
        if items.isEmpty { throw VaultError.emptyLibrary }
        return items
    }
}

enum Defaults {
    /// 片单库那个站的地址。走 SiteConfig，换域名在设置页改，不用重装。
    static var siteBase: String { SiteConfig.base("vault.host") }

    /// 封面地址的版本号。补过图就改一下这个值，客户端会去拿新的一份。
    /// 20261121a：欧美区官方海报（片商官网竖版原图）上线，抬一版让 CDN 和客户端都重取。
    static let coverRev = "20261122a"

    private static let siteKey = "nv.site.base"
    private static let passKey = "nv.pass.ok"
    private static let speedKey = "nv.player.speed"

    static var site: String {
        get { UserDefaults.standard.string(forKey: siteKey) ?? siteBase }
        set { UserDefaults.standard.set(newValue, forKey: siteKey) }
    }

    static var unlocked: Bool {
        get { UserDefaults.standard.bool(forKey: passKey) }
        set { UserDefaults.standard.set(newValue, forKey: passKey) }
    }

    static var preferredSpeed: Double {
        get {
            let v = UserDefaults.standard.double(forKey: speedKey)
            return v > 0 ? v : 1.0
        }
        set { UserDefaults.standard.set(newValue, forKey: speedKey) }
    }

    private static let skipExternalForEmbeddedKey = "nv.sub.skipExternalIfEmbedded"

    /// 片子里自带中文（内嵌）字幕轨时，不自动挂外挂字幕文件。
    /// 默认开：内置中文字幕的片子（115 原档、破解版里封了中文轨的）就吃它自己那条，
    /// 不再叠一层外挂的上去。
    static var skipExternalWhenEmbedded: Bool {
        get {
            let d = UserDefaults.standard
            if d.object(forKey: skipExternalForEmbeddedKey) == nil { return true }
            return d.bool(forKey: skipExternalForEmbeddedKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: skipExternalForEmbeddedKey) }
    }

    private static let gestureTipKey = "nv.player.gestureTip"

    /// 手势说明只弹一次
    static var gestureTipShown: Bool {
        get { UserDefaults.standard.bool(forKey: gestureTipKey) }
        set { UserDefaults.standard.set(newValue, forKey: gestureTipKey) }
    }
}
