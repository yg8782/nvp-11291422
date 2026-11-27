import Foundation

/// 站点配置 —— 整个客户端里「外部站点长什么样」只认这一处。
///
/// 为什么要有这一层：
/// 这类站换域名、换分类路径、加备用后缀是常态。以前每换一次就得从头发一版、
/// 云端重新编、再装一遍；改的那个人还得会改 Swift。现在把「能写死的东西」
/// 集中到这份表里 —— 内置一份默认值跟着客户端走，设置页粘一句 `键 = 值` 就覆盖，
/// 改完立刻生效，不用重装。
///
/// 这里管的是**地址、备用后缀、分类名、兜底顺序**这类死数据。
/// 站点把页面结构改了（正则对不上了），那还是得改代码 —— 这种靠配置救不了，
/// 所以下面那个「检测连通」只回答「这个域名还活着吗」，不假装能修好解析。
enum SiteConfig {

    // MARK: - 内置默认

    struct Item {
        let key: String
        let title: String
        let note: String
        let values: [String]

        /// 值是网址的（要补协议、要能解析出 host、探活时要真发请求）
        var isAddress: Bool {
            key.hasSuffix(".host") || key.hasSuffix(".hosts")
        }
    }

    /// 内置配置的版本。改这里任何一个默认值就加一档 ——
    /// 设置页「关于」那一行会跟着变，一眼看出手上这份是哪一代。
    static let builtinVersion = "2026.11.27.2"

    static let catalog: [Item] = [
        Item(key: "xxxclub.hosts", title: "片墙 · XXXClub",
             note: "主站 + 备用后缀，按顺序试，第一个能出片的就是这次的源",
             values: ["https://xxxclub.to"]),
        Item(key: "xxxclub.feed", title: "片墙 · 离线索引",
             note: "服务器每天抓好的片单，客户端只读这一份（搜片、看墙都不再看站上脸色）",
             values: ["https://magnet-vault.web.zaka.live/nv-xxxclub.json"]),
        Item(key: "xxxclub.ingest", title: "片墙 · 抓取中转",
             note: "手机/iPad 用本机网络抓到的新片送到这里存着；读片单时自动把这里的增量并进片墙（留空 = 只用服务器那份）",
             values: ["https://nv-ingest-k7m3.web.zaka.live"]),
        Item(key: "xxxclub.ingestkey", title: "片墙 · 中转钥匙",
             note: "往中转站写数据要带的钥匙；只用于发送，读不需要。不再随包内置——在这一行整个贴上你自己的钥匙，只存本机钥匙串，装包解开也看不到",
             values: []),
        Item(key: "vixen.catalog", title: "Vixen Group · 官方总账",
             note: "八个系列站抓下来的真实场景（系列 / 发片日期 / 官方封面）；片区只认这份里有的片子",
             values: ["https://magnet-vault.web.zaka.live/nv-vixengroup.json"]),
        Item(key: "cover.mirror", title: "Vixen Group · 官图镜像",
             note: "八个系列的官网封面（官网那张横版原图）在咱们这台站上的副本目录，官网 CDN 连不上时自动改走这里",
             values: ["https://magnet-vault.web.zaka.live/vg"]),
        Item(key: "cover.mirror.dmm", title: "FANZA / DMM · 官图镜像",
             note: "日本片商官网的 package 大图（800×538）在咱们这台站上的副本目录；pics.dmm.co.jp 直连不通，一律走这里",
             values: ["https://magnet-vault.web.zaka.live/dmm"]),
        Item(key: "missav.hosts", title: "MissAV 破解源",
             note: "按顺序试，第一个能打开的就是这次的源",
             values: ["https://missav.ws", "https://missav.live", "https://missav.ai"]),

        Item(key: "sehuatang.host", title: "色花堂",
             note: "欧美片中字版那个站；登录态和抓取共用这一个地址",
             values: ["https://sehuatang.net"]),
        Item(key: "subtitle.zipPassword", title: "字幕包解压密码",
             note: "有些站给的字幕是加了密的压缩包，这里填密码，多个用逗号隔开；换站换密码只改这里",
             values: ["www.98t.la@4YoZgmo79s", "98t.la@4YoZgmo79s", "www.98t.la@Milfy251022"]),
        Item(key: "sehuatang.board", title: "色花堂 · 欧美中字版块",
             note: "版块路径，如 forum-36-1.html；空着就自己去首页认一块",
             values: []),

        Item(key: "javtiful.host", title: "JavTiful",
             note: "无码破解免账号站",
             values: ["https://javtiful.com"]),
        Item(key: "javmix.host", title: "JavMix", note: "免账号站",
             values: ["https://javmix.tv"]),
        Item(key: "javhdporn.host", title: "JavHDporn", note: "免账号站 · 主打无码破解",
             values: ["https://javhdporn.net"]),
        Item(key: "njav.host", title: "NJAV", note: "免账号站",
             values: ["https://njav.tv"]),
        Item(key: "supjav.host", title: "SupJav", note: "免账号站",
             values: ["https://supjav.com"]),
        Item(key: "sevenmm.host", title: "7MMTV", note: "免账号站",
             values: ["https://7mmtv.tv"]),
        Item(key: "javguru.host", title: "JavGuru", note: "免账号站",
             values: ["https://jav.guru"]),
        Item(key: "hhd800.host", title: "HHD800", note: "免账号站",
             values: ["https://hhd800.com"]),
        Item(key: "javgg.host", title: "JavGG", note: "免账号站",
             values: ["https://javgg.com"]),
        Item(key: "sextb.host", title: "SexTB", note: "免账号站",
             values: ["https://sextb.net"]),
        Item(key: "javdoe.host", title: "JavDoe", note: "免账号站",
             values: ["https://javdoe.com"]),
        Item(key: "javmost.host", title: "JavMost", note: "免账号站",
             values: ["https://www.javmost.com"]),

        Item(key: "eporner.host", title: "Eporner", note: "欧美免账号源",
             values: ["https://www.eporner.com"]),
        Item(key: "pornhub.host", title: "PornHub", note: "欧美免账号源",
             values: ["https://www.pornhub.com"]),

        Item(key: "subtitlecat.host", title: "SubtitleCat",
             note: "英文字幕搜索站",
             values: ["https://www.subtitlecat.com"]),

        Item(key: "cover.hosts", title: "封面图床（自建）",
             note: "片单预置封面走这两个域名，国内直连不受墙和人机校验影响",
             values: ["https://nightvault-img.web.zaka.live",
                      "https://nightvault-9k2d.web.zaka.live"]),
        Item(key: "vault.host", title: "片单库（自建）",
             note: "片单和封面索引的那个站，换域名就在这儿改",
             values: ["https://nightvault-9k2d.web.zaka.live"]),

        Item(key: "play.freeWebOrder", title: "免账号站兜底顺序",
             note: "填站 id，写在前面先试；删掉一家就不试它",
             values: ["javhdporn", "njav", "supjav", "javmix", "sevenmm", "javguru",
                      "hhd800", "javgg", "sextb", "javdoe", "javmost", "javtiful"])
    ]

    // MARK: - 覆盖的读写

    private static let overrideKey = "nv.siteConfig.overrides.v1"
    private static let probeKey = "nv.siteConfig.lastProbe"

    static func item(_ key: String) -> Item? {
        // 键名比较不认大小写：粘贴时打成 Play.freeWebOrder 也得认出来
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return catalog.first { $0.key.lowercased() == k }
    }

    /// 把用户写的键对到表里那一份的规范写法上（写覆盖时用这个，免得一份值存出两个键）
    private static func canonical(_ key: String) -> String {
        item(key)?.key ?? key
    }

    /// 用户粘贴的那份覆盖。空着 = 全按内置。
    static var overrides: [String: String] {
        get {
            guard let d = UserDefaults.standard.data(forKey: overrideKey),
                  let m = try? JSONDecoder().decode([String: String].self, from: d) else { return [:] }
            return m
        }
        set {
            if newValue.isEmpty {
                UserDefaults.standard.removeObject(forKey: overrideKey)
            } else if let d = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(d, forKey: overrideKey)
            }
            UserDefaults.standard.synchronize()
            NotificationCenter.default.post(name: .nvSiteConfigChanged, object: nil)
        }
    }

    /// 老版本那两处输入框存的位置。还在用以前那版配置的人不能因为这次改动丢地址。
    private static func legacy(_ key: String) -> String? {
        let defaults = UserDefaults.standard
        switch key {
        case "xxxclub.hosts":
            let s = (defaults.string(forKey: "nv.weekly.site") ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return s.isEmpty ? nil : s
        case "sehuatang.host":
            let s = (defaults.string(forKey: "nv.sht.host") ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return s.isEmpty ? nil : s
        case "sehuatang.board":
            let s = (defaults.string(forKey: "nv.sht.board") ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return s.isEmpty ? nil : s
        default:
            return nil
        }
    }

    // MARK: - 取值

    static func defaults(_ key: String) -> [String] {
        item(key)?.values ?? []
    }

    /// 当前生效的那一行原始写法（覆盖 > 老设置 > 内置）
    static func raw(_ key: String) -> String {
        let k = canonical(key)
        // 凭据类：优先本机钥匙串；本机没设过才回落内置（中转钥匙内置是空的）
        if isSecret(k) {
            let s = secret(k)
            return s.isEmpty ? defaults(k).joined(separator: ", ") : s
        }
        if let v = overrides[k], !v.isEmpty { return v }
        if let v = legacy(k), !v.isEmpty { return v }
        return defaults(k).joined(separator: ", ")
    }

    // MARK: - 凭据（钥匙 / 口令）

    /// 值是凭据的键：不进安装包、不落 UserDefaults、不写进导出的配置文本。
    /// 只存本机钥匙串，卸载即失效，别人拿到 ipa 也解不出来。
    static func isSecret(_ key: String) -> Bool {
        let k = key.lowercased()
        return k.hasSuffix("key") || k.contains("password") || k.contains("token") || k.hasSuffix("secret")
    }

    private static func secretAccount(_ key: String) -> String { "site." + canonical(key) }

    /// 本机有没有配过（设置页只显示「已设置 / 没设置」，不显示原值）
    static func hasSecret(_ key: String) -> Bool { !secret(key).isEmpty }

    static func secret(_ key: String) -> String {
        (CredentialVault.string(secretAccount(key)) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func setSecret(_ key: String, _ value: String) {
        let acc = secretAccount(canonical(key))
        let t = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { CredentialVault.remove(acc) } else { CredentialVault.set(t, key: acc) }
        NotificationCenter.default.post(name: .nvSiteConfigChanged, object: nil)
    }


    /// 拆成一组值。地址类会补协议、去尾斜杠、丢掉解析不出域名的；
    /// 非地址类（分类名 / 站 id 顺序）原样保留。
    static func values(_ key: String) -> [String] {
        let isAddr = item(key)?.isAddress ?? false
        let list = split(raw(key), address: isAddr)
        if !list.isEmpty { return list }
        // 用户填的东西整行都不成样子 → 回落内置，别让人把功能配没了
        return defaults(key)
    }

    static func first(_ key: String) -> String {
        values(key).first ?? ""
    }

    /// 只要主机名（拼 cookie 域、拼水印过滤那类地方用）
    static func hosts(_ key: String) -> [String] {
        values(key).compactMap { URL(string: $0)?.host?.lowercased() }
    }

    /// `xxxclub.hosts` 这种键的偏好地址：第一个
    static func base(_ key: String) -> String {
        var s = first(key)
        while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
        return s
    }

    // MARK: - 写

    static func set(_ key: String, _ value: String) {
        let k = canonical(key)
        // 凭据不进偏好文件：直接进钥匙串
        if isSecret(k) { setSecret(k, value); return }
        var m = overrides
        let t = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { m.removeValue(forKey: k) } else { m[k] = t }
        overrides = m
    }

    static func resetAll() {
        overrides = [:]
        // 老的输入框也一起清掉，不然「恢复内置」后地址还是老的
        UserDefaults.standard.removeObject(forKey: "nv.weekly.site")
        UserDefaults.standard.removeObject(forKey: "nv.sht.host")
        UserDefaults.standard.removeObject(forKey: "nv.sht.board")
        UserDefaults.standard.synchronize()
    }

    // MARK: - 清洗

    private static let addressSeparators = CharacterSet(charactersIn: ",;，； \n\r\t|")
    /// 非地址项（分类名 / 站顺序）不按空格拆：那种值里有空格是正常的，拆开就毁了
    private static let plainSeparators = CharacterSet(charactersIn: ",;，；\n\r\t|")

    static func split(_ raw: String, address: Bool) -> [String] {
        var out: [String] = []
        for part in raw.components(separatedBy: address ? addressSeparators : plainSeparators) {
            let s = clean(part, address: address)
            if s.isEmpty { continue }
            if !out.contains(s) { out.append(s) }
        }
        return out
    }

    static func clean(_ raw: String, address: Bool) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return "" }
        guard address else { return s }

        let low = s.lowercased()
        if !low.hasPrefix("http://") && !low.hasPrefix("https://") { s = "https://" + s }
        while s.count > 1 && s.hasSuffix("/") { s.removeLast() }

        // 解析不出域名的当无效值丢掉：宁可回落到内置，也别让一个手抖的地址把整条链带死
        guard let u = URL(string: s), let h = u.host?.lowercased(), !h.isEmpty else { return "" }
        // 主机名只认真实的域名字符。全角问号、中文、括号这些手抖打进去的东西
        // 有的 URL 也肯认，存下来就是一条永远连不上的地址，回头还得猜是哪儿错了。
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789.-")
        guard h.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return "" }
        return s
    }

    // MARK: - 粘贴文本 ↔ 配置

    /// 一行一条：`键 = 值`。`#` 或 `//` 开头的当注释。
    /// 也认 JSON：`{"xxxclub.hosts": "https://..."}`。
    /// 值清空（`xxxclub.host =`）= 这一项回内置。
    struct ApplyReport {
        var applied = 0
        var cleared = 0
        /// 粘进来的值本来就等于内置默认：不算改动，别把 22 项都记成「改过」
        var unchanged = 0
        var errors: [String] = []
        var unknown: [String] = []

        var ok: Bool { errors.isEmpty }

        var text: String {
            var parts: [String] = []
            if applied > 0 { parts.append("已应用 \(applied) 项") }
            if cleared > 0 { parts.append("已恢复 \(cleared) 项内置值") }
            if unchanged > 0 { parts.append("\(unchanged) 项与内置一致，没记成改动") }
            if !unknown.isEmpty {
                parts.append("不认识的键 \(unknown.count) 个：" + unknown.prefix(4).joined(separator: "、"))
            }
            if !errors.isEmpty {
                parts.append("没写进去 \(errors.count) 行：" + errors.prefix(4).joined(separator: "；"))
            }
            return parts.isEmpty ? "没有识别到可用的配置行" : parts.joined(separator: " · ")
        }
    }

    static func apply(_ text: String) -> ApplyReport {
        var report = ApplyReport()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            report.errors = ["配置是空的"]
            return report
        }

        var pairs: [(String, String)] = []

        if trimmed.hasPrefix("{") {
            guard let data = trimmed.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                report.errors = ["JSON 没解出来（检查引号和大括号）"]
                return report
            }
            for (k, v) in obj {
                if let arr = v as? [Any] {
                    pairs.append((k, arr.map { "\($0)" }.joined(separator: ", ")))
                } else if let s = v as? String {
                    pairs.append((k, s))
                } else if let n = v as? NSNumber {
                    pairs.append((k, n.stringValue))
                }
            }
        } else {
            for line in trimmed.components(separatedBy: .newlines) {
                let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if t.isEmpty || t.hasPrefix("#") || t.hasPrefix("//") { continue }

                var key = ""
                var value = ""
                if let r = t.range(of: "=") {
                    key = String(t[t.startIndex..<r.lowerBound])
                    value = String(t[r.upperBound...])
                } else if let r = t.range(of: "：") {
                    key = String(t[t.startIndex..<r.lowerBound])
                    value = String(t[r.upperBound...])
                } else if let r = t.range(of: ":") {
                    let k = String(t[t.startIndex..<r.lowerBound])
                    // 冒号只在「左边看着像键」时才算分隔，别把 https://… 拆了
                    if k.range(of: #"^[A-Za-z0-9_.\-]+$"#, options: .regularExpression) != nil {
                        key = k
                        value = String(t[r.upperBound...])
                    }
                }

                key = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                value = value.trimmingCharacters(in: .whitespacesAndNewlines)

                guard !key.isEmpty else {
                    report.errors.append("「\(t.prefix(24))」看不出是键 = 值")
                    continue
                }
                pairs.append((key, value))
            }
        }

        var m = overrides
        for (key, value) in pairs {
            guard let it = item(key) else {
                report.unknown.append(key)
                continue
            }
            // 凭据：值原样进钥匙串，不做地址清洗、不写进覆盖表
            if isSecret(it.key) {
                if value.isEmpty {
                    setSecret(it.key, "")
                    report.cleared += 1
                } else {
                    setSecret(it.key, value)
                    report.applied += 1
                }
                continue
            }
            if value.isEmpty {
                m.removeValue(forKey: it.key)
                report.cleared += 1
                continue
            }
            let cleaned = split(value, address: it.isAddress)
            if cleaned.isEmpty {
                report.errors.append("\(key)：这一行没认出有效地址")
                continue
            }
            if cleaned == it.values {
                // 跟内置一模一样：不记成覆盖，否则以后内置升级会被这份旧值挡住
                m.removeValue(forKey: it.key)
                report.unchanged += 1
                continue
            }
            m[it.key] = cleaned.joined(separator: ", ")
            report.applied += 1
        }

        overrides = m
        return report
    }

    /// 把当前生效的配置整份导成文本，用户改一行再贴回来就能用。
    static func exportText() -> String {
        var lines: [String] = []
        lines.append("# 夜匣 · 站点配置（内置 \(builtinVersion)）")
        lines.append("# 一行一条：键 = 值。多个地址用逗号隔开，写在前面先试。")
        lines.append("# 想恢复某一项的内置值：把那行的值清空，或者删掉那一行。")
        lines.append("")
        for it in catalog {
            // 凭据一律不导出原值：这份文本会被复制、粘贴、截图发出去
            if isSecret(it.key) {
                lines.append("# \(it.title) —— \(it.note)")
                lines.append("# 本机：\(hasSecret(it.key) ? "已设置（原值不显示）" : "还没设置")")
                lines.append("# 要换钥匙：删掉下面这行前面的 # ，把新钥匙贴在等号后面")
                lines.append("# \(it.key) = ")
                lines.append("")
                continue
            }
            let v = raw(it.key)
            lines.append("# \(it.title) —— \(it.note)")
            lines.append("\(it.key) = \(v)")
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - 版本号 / 指纹

    private static var fingerprint: String {
        let s = overrides.keys.sorted().map { "\($0)=\(overrides[$0] ?? "")" }.joined(separator: "|")
        var h: UInt32 = 2166136261
        for b in s.utf8 { h = (h ^ UInt32(b)) &* 16777619 }
        return String(format: "%06x", h & 0xFFFFFF)
    }

    /// 「关于」那一行显示用：内置版本 + 有没有被改过
    static var badge: String {
        let n = overrides.count
        if n == 0 { return "\(builtinVersion) · 内置" }
        return "\(builtinVersion) · 改过 \(n) 项 (\(fingerprint))"
    }

    // MARK: - 连通自检

    struct ProbeResult: Identifiable {
        let key: String
        let title: String
        let url: String
        let state: String
        let detail: String
        let ms: Int

        var id: String { key + "|" + url }
        var ok: Bool { state == "通" || state == "慢" || state == "被挡" }

        var line: String {
            var s = "\(title)\t\(url)\t\(state)\t\(ms)ms"
            if !detail.isEmpty { s += "\t\(detail)" }
            return s
        }
    }

    /// 上次检测的原样文本（设置页「复制检测结果」直接拿它，老 iPad 上复制长文本要稳）
    static var lastProbeText: String {
        get { UserDefaults.standard.string(forKey: probeKey) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: probeKey) }
    }

    /// 逐个站真发一次请求。并发跑，最慢那个决定总耗时。
    /// 只回答「域名还活着吗」，不碰解析规则 —— 403 也算活着（站还在，只是不让抓）。
    static func probeAll() async -> [ProbeResult] {
        let items = catalog.filter { $0.isAddress }
        var out: [ProbeResult] = []
        await withTaskGroup(of: ProbeResult.self) { group in
            for it in items {
                group.addTask { await probeItem(it) }
            }
            for await r in group { out.append(r) }
        }
        let order = items.map { $0.key }
        out.sort { a, b in
            (order.firstIndex(of: a.key) ?? 99) < (order.firstIndex(of: b.key) ?? 99)
        }

        var lines: [String] = []
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        lines.append("夜匣 · 站点连通检测  \(f.string(from: Date()))")
        lines.append("配置 \(badge)")
        lines.append("")
        for r in out { lines.append(r.line) }
        lastProbeText = lines.joined(separator: "\n")
        return out
    }

    private static func probeItem(_ it: Item) async -> ProbeResult {
        let list = values(it.key)
        guard let first = list.first else {
            return ProbeResult(key: it.key, title: it.title, url: "—",
                               state: "没配", detail: "这一项是空的", ms: 0)
        }
        var last = ProbeResult(key: it.key, title: it.title, url: first,
                               state: "不通", detail: "", ms: 0)
        for (i, addr) in list.prefix(3).enumerated() {
            let (state, detail, ms) = await probeOne(addr)
            var note = detail
            if i > 0 { note = (detail.isEmpty ? "" : detail + " · ") + "主站不通，试的是第 \(i + 1) 个" }
            last = ProbeResult(key: it.key, title: it.title, url: addr,
                               state: state, detail: note, ms: ms)
            if state == "通" || state == "慢" || state == "被挡" { return last }
        }
        return last
    }

    static func probeOne(_ raw: String) async -> (String, String, Int) {
        let t0 = Date()
        guard let u = URL(string: raw) else { return ("地址不合法", raw, 0) }

        var req = URLRequest(url: u)
        req.httpMethod = "GET"
        req.timeoutInterval = 9
        req.setValue("Mozilla/5.0 (iPad; CPU OS 16_5_1 like Mac OS X) AppleWebKit/605.1.15 "
                     + "(KHTML, like Gecko) Version/16.5 Mobile/15E148 Safari/604.1",
                     forHTTPHeaderField: "User-Agent")
        req.setValue("bytes=0-1024", forHTTPHeaderField: "Range")

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            guard let http = resp as? HTTPURLResponse else {
                return (ms > 6000 ? "慢" : "通", "收到 \(data.count) 字节", ms)
            }
            let code = http.statusCode
            switch code {
            case 200...299:
                return (ms > 6000 ? "慢" : "通", "HTTP \(code) · \(data.count)B", ms)
            case 401, 402, 403, 429:
                return ("被挡", "HTTP \(code) · 站还在，只是要验证或不给抓", ms)
            case 404, 410:
                return ("通", "HTTP \(code) · 域名在，这个路径没东西", ms)
            case 500...599:
                return ("站有问题", "HTTP \(code)", ms)
            default:
                return ("通", "HTTP \(code)", ms)
            }
        } catch {
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            let ns = error as NSError
            if ns.code == NSURLErrorTimedOut {
                return ("超时", "\(max(1, ms / 1000)) 秒没回应", ms)
            }
            return ("不通", shortError(ns), ms)
        }
    }

    private static func shortError(_ e: NSError) -> String {
        switch e.code {
        case NSURLErrorCannotFindHost:      return "域名不存在（查不到这个域名）"
        case NSURLErrorCannotConnectToHost: return "连不上（域名在，端口/线路不通）"
        case NSURLErrorNotConnectedToInternet: return "这台设备现在没网"
        case NSURLErrorNetworkConnectionLost:  return "连接被中途掐断"
        case NSURLErrorDNSLookupFailed:     return "DNS 查不到"
        case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted:
            return "证书/握手被拦"
        default:
            return "网络层失败（\(e.code)）"
        }
    }
}

extension Notification.Name {
    /// 站点配置改过了：正在用这些地址的地方该重新读一遍了。
    static let nvSiteConfigChanged = Notification.Name("nv.site.config.changed")
}
