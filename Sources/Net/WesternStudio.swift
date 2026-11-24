import Foundation

/// 欧美片「先认清是哪家厂、哪一场戏」。
///
/// 为什么要先认厂牌：字幕翻译最大的错不在词，在**人、系列、专有名词和口吻**。
/// 同一句 "Come here, stepmom." 在 Brazzers 的继母戏里是「过来，后妈」，
/// 在 Vixen 的文艺片里就是「过来，妈」；厂牌一错，称呼、语气、用词全套错。
/// 认出厂牌和场景名之后，这一整片的术语表就定死了（厂牌名、系列名、演员名、
/// 场景标题里的人名地名），翻译时逐条锁定，翻出来才像同一部片、同一个人在说话。
///
/// 识别是纯本地的：文件名 / 115 目录名里本来就把厂牌、日期、场景标题、演员
/// 都写在里面（`Blacked.24.05.12.Title.XXX.1080p`、`Brazzers - 2024-05-12 - Title - Actor`），
/// 不联网也能认，不占时间、不怕被墙。
enum WesternStudio {

    // MARK: - 识别结果

    struct Info: Equatable {
        /// 规范厂牌名（英文，字幕里人名牌也就这么写）
        var studio = ""
        /// 厂牌中文名（面板上给人看的）
        var studioZh = ""
        /// 母集团 / 站群（Vixen Media Group、Aylo 这些）
        var family = ""
        /// 具体系列（Blacked Raw、Big Wet Butts、My Friends Hot Mom…）
        var series = ""
        /// 场景标题（已经去掉厂牌、日期、分辨率）
        var sceneTitle = ""
        /// 演员（可能为空；从文件名结构能拆出来的才写）
        var actors: [String] = []
        /// 发行日期 yyyy-MM-dd（拿不到就空）
        var date = ""
        /// 0-100：文件名里厂牌是明确命中的 85-100，只靠西文片名猜的 40
        var confidence = 0

        var ok: Bool { !studio.isEmpty && confidence >= 40 }

        /// 面板上那一行
        var displayLine: String {
            var parts: [String] = []
            if !studio.isEmpty {
                parts.append(studioZh.isEmpty ? studio : "\(studioZh) \(studio)")
            }
            if !series.isEmpty, series.lowercased() != studio.lowercased() {
                parts.append(series)
            }
            if !sceneTitle.isEmpty { parts.append(sceneTitle) }
            if !actors.isEmpty { parts.append(actors.joined(separator: " / ")) }
            return parts.joined(separator: " · ")
        }

        /// 给字幕站 / 搜索用的查询词，越靠前越精确
        var searchQueries: [String] {
            var out: [String] = []
            func add(_ s: String) {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                guard t.count >= 3 else { return }
                guard !out.contains(where: { $0.caseInsensitiveCompare(t) == .orderedSame }) else { return }
                out.append(t)
            }
            let actor = actors.first ?? ""
            if !sceneTitle.isEmpty {
                add("\(sceneTitle) \(actor)")
                add("\(studio) \(sceneTitle)")
                add("\(series) \(sceneTitle)")
                add(sceneTitle)
            }
            if !actor.isEmpty { add("\(actor) \(studio)") }
            return out
        }
    }

    // MARK: - 厂牌库

    struct Entry {
        let name: String
        let zh: String
        let family: String
        let aliases: [String]
        let series: [String]
    }

    /// 按「别名有多长」优先匹配，避免 short alias（rk、dp）误吃别的词。
    static let entries: [Entry] = [
        Entry(name: "Brazzers", zh: "布拉泽斯", family: "Aylo",
              aliases: ["brazzers", "brazzersexxtra", "zzseries", "brazzers house"],
              series: ["Brazzers Exxtra", "ZZ Series", "Big Wet Butts", "Doctor Adventures",
                       "Milfs Like It Big", "Mommy Got Boobs", "Porn Stars Like It Big",
                       "Real Wife Stories", "Teens Like It Big", "Big Tits at School",
                       "Big Tits at Work", "Hot And Mean", "Moms in Control", "Dirty Masseur",
                       "Baby Got Boobs", "Day With A Pornstar", "Brazzers House", "Brazzers Network"]),
        Entry(name: "Reality Kings", zh: "现实之王", family: "Aylo",
              aliases: ["realitykings", "reality kings", "rk prime"],
              series: ["Big Naturals", "Street Blowjobs", "We Live Together", "Cum Fiesta",
                       "Round And Brown", "8th Street Latinas", "Happy Tugs", "Sneaky Sex",
                       "Money Talks", "In The VIP", "Crazy College GFs", "Euro Sex Parties",
                       "RK Prime", "First Time Auditions", "Tranny Surprise"]),
        Entry(name: "Mofos", zh: "Mofos", family: "Aylo",
              aliases: ["mofos", "mofos network"],
              series: ["Public Pickups", "Pervs On Patrol", "I Know That Girl", "Lets Try Anal",
                       "Share My BF", "Dont Break Me", "Busted Babysitters", "Latina Sex Tapes",
                       "Real Slut Party", "Girls Do Porn", "Shes A Freak"]),
        Entry(name: "Twistys", zh: "Twistys", family: "Aylo",
              aliases: ["twistys", "whengirlsplay", "when girls play"],
              series: ["When Girls Play", "Twistys Treat", "Turn On", "Twistys Hard"]),
        Entry(name: "Vixen", zh: "Vixen", family: "Vixen Media Group",
              aliases: ["vixen", "vixen media group", "vmg"],
              series: ["Vixen", "Vixen Plus"]),
        Entry(name: "Blacked", zh: "Blacked", family: "Vixen Media Group",
              aliases: ["blackedraw", "blacked raw", "blacked"],
              series: ["Blacked", "Blacked Raw"]),
        Entry(name: "Tushy", zh: "Tushy", family: "Vixen Media Group",
              aliases: ["tushyraw", "tushy raw", "tushy"],
              series: ["Tushy", "Tushy Raw"]),
        Entry(name: "Deeper", zh: "Deeper", family: "Vixen Media Group",
              aliases: ["deeper", "deeper.com"],
              series: ["Deeper"]),
        Entry(name: "Slayed", zh: "Slayed", family: "Vixen Media Group",
              aliases: ["slayed"], series: ["Slayed"]),
        Entry(name: "Milfy", zh: "Milfy", family: "Vixen Media Group",
              aliases: ["milfy"], series: ["Milfy"]),
        Entry(name: "Wifey", zh: "Wifey", family: "Vixen Media Group",
              aliases: ["wifey"], series: ["Wifey"]),
        Entry(name: "Naughty America", zh: "淘气美国", family: "Naughty America",
              aliases: ["naughtyamerica", "naughty america", "na"],
              series: ["My Friends Hot Mom", "My Dads Hot Girlfriend", "Tonights Girlfriend",
                       "Naughty Bookworms", "Seduced By A Cougar", "My Sisters Hot Friend",
                       "American Daydreams", "2 Chicks Same Time", "My Wifes Hot Friend",
                       "Naughty Office", "Housewife 1 on 1", "Neighbor Affair"]),
        Entry(name: "Evil Angel", zh: "邪恶天使", family: "Evil Angel",
              aliases: ["evilangel", "evil angel"],
              series: ["Evil Angel", "Anal Acrobats", "Hookup Hotshot", "Raw Fuck Club"]),
        Entry(name: "Jules Jordan", zh: "Jules Jordan", family: "Jules Jordan Video",
              aliases: ["julesjordan", "jules jordan", "jjv"],
              series: ["Jules Jordan", "Girl Girl", "Manuel Ferrara"]),
        Entry(name: "Private", zh: "Private", family: "Private Media Group",
              aliases: ["private.com", "private black label", "private gold", "private"],
              series: ["Private", "Private Black Label", "Private Gold"]),
        Entry(name: "Digital Playground", zh: "数字游乐场", family: "Aylo",
              aliases: ["digitalplayground", "digital playground", "dp xxx"],
              series: ["Digital Playground", "Babysitters", "Jack's Playground"]),
        Entry(name: "New Sensations", zh: "新感觉", family: "New Sensations",
              aliases: ["newsensations", "new sensations"],
              series: ["New Sensations", "Tales From The Edge", "The Black Widow"]),
        Entry(name: "Team Skeet", zh: "Team Skeet", family: "Team Skeet",
              aliases: ["teamskeet", "team skeet"],
              series: ["Family Strokes", "Sis Loves Me", "Free Use", "Daughter Swap",
                       "Exxxtra Small", "Bad MILFs", "Tiny 4K", "Black Valley Girls",
                       "BBC Pie", "Step Siblings Caught", "The Family Strand"]),
        Entry(name: "Bang Bros", zh: "Bang Bros", family: "Bang Bros Network",
              aliases: ["bangbros", "bang bros", "bangbus", "bang bus"],
              series: ["Bang Bus", "Ass Parade", "Big Mouthfuls", "Big Tits Round Asses",
                       "Brown Bunnies", "Backroom Facials", "Monsters of Cock", "Milf Soup",
                       "Pawg", "Stepmom Lessons", "Can She Take It", "Cum Hunters"]),
        Entry(name: "21Sextury", zh: "21Sextury", family: "21Sextury",
              aliases: ["21sextury", "21 sextury", "21naturals", "21 naturals"],
              series: ["21 Naturals", "21 Foot Art", "Asshole Fever", "DPFanatics",
                       "Anal Teen Angels", "21 Sextreme", "Pissing In Action"]),
        Entry(name: "LegalPorno", zh: "LegalPorno", family: "LegalPorno",
              aliases: ["legalporno", "legal porno", "analvids"],
              series: ["LegalPorno", "AnalVids", "Monsters of DAP", "GG Allstars"]),
        Entry(name: "Vivid", zh: "Vivid", family: "Vivid Entertainment",
              aliases: ["vivid", "vivid entertainment"], series: ["Vivid"]),
        Entry(name: "Wicked", zh: "Wicked", family: "Wicked Pictures",
              aliases: ["wicked", "wickedpictures"], series: ["Wicked", "Wicked Comix"]),
        Entry(name: "Hustler", zh: "Hustler", family: "Hustler",
              aliases: ["hustler", "hustlerhd"], series: ["Hustler", "Barely Legal"]),
        Entry(name: "Penthouse", zh: "阁楼", family: "Penthouse",
              aliases: ["penthouse", "penthousegold", "penthouse gold"],
              series: ["Penthouse", "Penthouse Gold", "Penthouse Pet"]),
        Entry(name: "Playboy Plus", zh: "Playboy", family: "Playboy",
              aliases: ["playboyplus", "playboy plus", "playboy"],
              series: ["Playboy Plus", "Playboy Cyber Girl"]),
        Entry(name: "Marc Dorcel", zh: "啄木鸟", family: "Dorcel",
              aliases: ["marcdorcel", "marc dorcel", "dorcel", "dorcelclub"],
              series: ["Dorcel", "Dorcel Club", "Russian Institute"]),
        Entry(name: "Rocco Siffredi", zh: "Rocco", family: "Rocco Siffredi Productions",
              aliases: ["roccosiffredi", "rocco siffredi", "rocco"],
              series: ["Rocco Siffredi", "Rocco's Initiations"]),
        Entry(name: "Harmony", zh: "Harmony", family: "Harmony Films",
              aliases: ["harmonyfilms", "harmony films", "harmonyvision"],
              series: ["Harmony", "Harmony Vision"]),
        Entry(name: "DDF Network", zh: "DDF", family: "DDF Network",
              aliases: ["ddfnetwork", "ddf network", "ddfbusty", "ddf busty", "houseofvoyeur"],
              series: ["DDF Busty", "DDF Network", "House of Voyeur"]),
        Entry(name: "SexArt", zh: "SexArt", family: "MetArt Network",
              aliases: ["sexart", "sex art"], series: ["SexArt"]),
        Entry(name: "MetArt", zh: "MetArt", family: "MetArt Network",
              aliases: ["metart", "met art", "metartx"], series: ["MetArt", "MetArtX"]),
        Entry(name: "The Life Erotic", zh: "TheLifeErotic", family: "MetArt Network",
              aliases: ["thelifeerotic", "the life erotic", "lifeerotic"],
              series: ["The Life Erotic"]),
        Entry(name: "X-Art", zh: "X-Art", family: "X-Art",
              aliases: ["xart", "x art", "x-art"], series: ["X-Art"]),
        Entry(name: "Babes", zh: "Babes", family: "Babes",
              aliases: ["babes.com", "babesnetwork", "babes"], series: ["Babes"]),
        Entry(name: "Elegant Angel", zh: "Elegant Angel", family: "Elegant Angel",
              aliases: ["elegantangel", "elegant angel"],
              series: ["Elegant Angel", "Big Wet Asses", "Facial Overload"]),
        Entry(name: "Adam & Eve", zh: "Adam & Eve", family: "Adam & Eve",
              aliases: ["adamandeve", "adam & eve", "adam and eve"],
              series: ["Adam & Eve"]),
        Entry(name: "Girlsway", zh: "Girlsway", family: "Girlsway",
              aliases: ["girlsway", "girl sway"],
              series: ["Girlsway", "Girlfriend Films", "Sweetheart Video", "Lesbian Family"]),
        Entry(name: "Kink", zh: "Kink", family: "Kink.com",
              aliases: ["kink.com", "kink", "publicdisgrace", "hogtied", "sexandsubmission"],
              series: ["Public Disgrace", "HogTied", "Sex and Submission", "Device Bondage"]),
        Entry(name: "Burning Angel", zh: "Burning Angel", family: "Burning Angel",
              aliases: ["burningangel", "burning angel"], series: ["Burning Angel"]),
        Entry(name: "Nubile Films", zh: "Nubile", family: "Nubiles",
              aliases: ["nubilefilms", "nubile films", "nubiles"],
              series: ["Nubile Films", "Nubiles", "Nubiles-Porn"]),
        Entry(name: "Cherry Pimps", zh: "Cherry Pimps", family: "Cherry Pimps",
              aliases: ["cherrypimps", "cherry pimps", "wildoncam"],
              series: ["Cherry Pimps", "WildOnCam"]),
        Entry(name: "PornPros", zh: "PornPros", family: "PornPros",
              aliases: ["pornpros", "porn pros", "cum4k", "tiny4k", "exotic4k", "passionhd"],
              series: ["Cum4K", "Tiny4K", "Exotic4K", "Passion HD", "Lubed", "SpyFam"]),
        Entry(name: "FakeHub", zh: "FakeHub", family: "FakeHub",
              aliases: ["fakehub", "fake agent", "fake taxi", "fake hospital", "publicagent"],
              series: ["Fake Agent", "Fake Taxi", "Fake Hospital", "Public Agent"]),
        Entry(name: "CzechAV", zh: "CzechAV", family: "CzechAV",
              aliases: ["czechav", "czech av", "czechcasting", "czech streets"],
              series: ["Czech Casting", "Czech Streets", "Czech Fantasy"]),
        Entry(name: "Amateur Allure", zh: "Amateur Allure", family: "Amateur Allure",
              aliases: ["amateurallure", "amateur allure"], series: ["Amateur Allure"]),
        Entry(name: "Lesbea", zh: "Lesbea", family: "Lesbea",
              aliases: ["lesbea", "the lesbian experience"], series: ["Lesbea"]),
        Entry(name: "TransAngels", zh: "TransAngels", family: "Aylo",
              aliases: ["transangels", "trans angels"], series: ["TransAngels"]),
        Entry(name: "WankzVR", zh: "WankzVR", family: "Wankz",
              aliases: ["wankzvr", "wankz vr"], series: ["WankzVR"]),
        Entry(name: "BadoinkVR", zh: "BadoinkVR", family: "Badoink",
              aliases: ["badoinkvr", "badoink"], series: ["BadoinkVR", "18VR"]),
        Entry(name: "VRBangers", zh: "VRBangers", family: "VRBangers",
              aliases: ["vrbangers", "vr bangers"], series: ["VRBangers"]),
        Entry(name: "VirtualRealPorn", zh: "VirtualRealPorn", family: "VirtualReal",
              aliases: ["virtualrealporn", "virtualreal"], series: ["VirtualRealPorn"]),
        Entry(name: "OnlyFans", zh: "OnlyFans", family: "OnlyFans",
              aliases: ["onlyfans", "only fans"], series: ["OnlyFans"])
    ]

    // MARK: - 片子是不是欧美（无番号那种）

    /// 没有番号、名字基本是拉丁字母 → 走欧美这条链。
    static func looksWestern(_ raw: String) -> Bool {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return false }
        var latin = 0
        var han = 0
        for ch in s {
            guard let v = ch.unicodeScalars.first?.value, ch.unicodeScalars.count == 1 else { continue }
            if (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v) { latin += 1 }
            if (0x4E00...0x9FFF).contains(v) { han += 1 }
        }
        if han > latin { return false }
        if hasJapaneseCode(s) { return false }
        return latin >= 6
    }

    /// 日式番号（ABC-123 / abc00123）判成日本片
    ///
    /// 字母和数字之间**不隔着空格**才算番号。以前允许隔空格，结果
    /// 「Summer 2024」「Vixen 25 02 07」这种全被判成番号 → 欧美片整条字幕链
    /// 只去日本站找，找不到就一条字幕都没有（2026-11-22 实测的根子之一）。
    static func hasJapaneseCode(_ raw: String) -> Bool {
        let stem = (raw as NSString).deletingPathExtension
        guard let re = try? NSRegularExpression(
            pattern: #"(?i)(^|[^a-z0-9])([a-z]{2,5})[-_]?(\d{2,5})([^0-9]|$)"#) else { return false }
        let ns = stem as NSString
        guard let m = re.firstMatch(in: stem, options: [], range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges >= 3 else { return false }
        let letters = ns.substring(with: m.range(at: 2)).lowercased()
        // 分辨率 / 编码这类不算番号
        let noise: Set<String> = ["mp4", "mkv", "avi", "mov", "wmv", "web", "dl", "hd",
                                  "fhd", "uhd", "xxx", "x264", "x265", "h264", "h265",
                                  "hevc", "avc", "aac", "ac3", "dts", "cd1", "cd2", "part"]
        return !noise.contains(letters)
    }

    // MARK: - 只认厂牌（卡片角标用）

    /// 只回一个厂牌名，不拆场景名、不认演员、不做日期归一化。
    ///
    /// 主屏上每张卡都要画一个厂牌角标，一屏二十来张、滚动时还会重建，
    /// 走 `identify` 那套（normalize + splitParts + sceneTitle + actors）太亏。
    /// 这里只做别名匹配，一次算完就进缓存（缓存那一层在 UI/BrandMark.swift）。
    ///
    /// 命中门槛：**在名字开头**，或者**别名够长**（≥8 字符，如 naughtyamerica /
    /// digitalplayground）。这样 `Private Lesson`、`Babes in Toyland` 这种片名里的
    /// 普通英文词不会被误当成厂牌。
    static func brandOnly(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= 3 else { return nil }
        let norm = normalize(text)
        guard !norm.isEmpty else { return nil }
        var best: (entry: Entry, alias: String, atStart: Bool)?
        for e in entries {
            for alias in e.aliases {
                let a = normalize(alias)
                guard a.count >= 3, containsWord(norm, a) else { continue }
                let atStart = norm.hasPrefix(a)
                guard atStart || a.count >= 8 else { continue }
                if let cur = best {
                    // 开头命中优先；同是开头就取更长的别名（blackedraw 胜过 blacked）
                    if atStart != cur.atStart {
                        if atStart { best = (e, alias, true) }
                        continue
                    }
                    if a.count > normalize(cur.alias).count { best = (e, alias, atStart) }
                } else {
                    best = (e, alias, atStart)
                }
            }
        }
        guard let b = best else { return nil }
        // 命中的别名本身就是个子系列（blackedraw / tushyraw）→ 标子系列，
        // 跟 item.studio 那条口子给的「Blacked Raw / Tushy Raw」一致
        let squashed = normalize(b.alias).replacingOccurrences(of: " ", with: "")
        if let series = b.entry.series.first(where: {
            normalize($0).replacingOccurrences(of: " ", with: "") == squashed
        }), normalize(series) != normalize(b.entry.name) {
            return series
        }
        return b.entry.name
    }

    // MARK: - 识别

    static func identify(_ raw: String, code: String = "") -> Info? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let norm = normalize(text)

        var best: (entry: Entry, alias: String, atStart: Bool)?
        for e in entries {
            for alias in e.aliases {
                let a = normalize(alias)
                guard !a.isEmpty, containsWord(norm, a) else { continue }
                let atStart = norm.hasPrefix(a)
                if let cur = best {
                    // 先看命中位置（开头更可信），再看别名长度（长别名更精确）
                    if atStart != cur.atStart {
                        if atStart { best = (e, alias, true) }
                        continue
                    }
                    if a.count > cur.alias.count { best = (e, alias, atStart) }
                } else {
                    best = (e, alias, atStart)
                }
            }
        }

        var info = Info()
        if let best {
            let e = best.entry
            info.studio = e.name
            info.studioZh = e.zh
            info.family = e.family
            info.confidence = best.atStart ? 96 : 84
            // 系列：别名直接命中的那一长串（Blacked Raw / My Friends Hot Mom）优先
            let aliasLower = best.alias.lowercased()
            if let hit = e.series.first(where: { normalize($0) == normalize(aliasLower) }),
               normalize(hit) != normalize(e.name) {
                info.series = hit
            } else if let hit = e.series.first(where: { containsWord(norm, normalize($0)) }) {
                info.series = hit
            } else {
                info.series = e.name
            }
        } else {
            guard looksWestern(text) else { return nil }
            info.confidence = 42
        }

        info.date = findDate(text)
        let parts = splitParts(text)
        info.sceneTitle = sceneTitle(parts: parts, date: info.date,
                                     studioAliases: best.map { [$0.alias] + $0.entry.aliases } ?? [])
        info.actors = actors(parts: parts, date: info.date, title: info.sceneTitle)
        if info.studio.isEmpty, let first = parts.first, first.count >= 3, !isNoise(first) {
            // 认不出厂牌时，文件名第一个词常常就是站名（小众站），把它当厂牌显示
            info.studio = titleCase(first)
            info.confidence = 50
        }
        guard info.ok else { return nil }
        return info
    }

    // MARK: - 拆名

    /// 把文件名拆成一段段：点、下划线、连字符、方括号都当分隔
    private static func splitParts(_ raw: String) -> [String] {
        var s = "\(raw as NSString).deletingPathExtension"
        s = s.replacingOccurrences(of: "_", with: ".")
        s = s.replacingOccurrences(of: "-", with: ".")
        s = s.replacingOccurrences(of: "|", with: ".")
        s = s.replacingOccurrences(of: "[", with: ".")
        s = s.replacingOccurrences(of: "]", with: ".")
        s = s.replacingOccurrences(of: "(", with: ".")
        s = s.replacingOccurrences(of: ")", with: ".")
        return s.components(separatedBy: ".")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private static let noiseWords: Set<String> = [
        "xxx", "xx", "x", "hd", "fhd", "uhd", "sd", "4k", "2k", "8k", "1080p", "720p",
        "2160p", "480p", "360p", "540p", "1440p", "web", "webdl", "webrip", "web-dl",
        "bluray", "bdrip", "dvdrip", "hdtv", "x264", "x265", "h264", "h265", "hevc",
        "avc", "aac", "ac3", "dts", "mp4", "mkv", "avi", "mov", "wmv", "mpg", "m4v",
        "hdr", "sdr", "10bit", "8bit", "60fps", "30fps", "hq", "remastered", "uncut",
        "uncensored", "leak", "leaked", "full", "scene", "clip", "part", "cd1", "cd2",
        "repack", "proper", "internal", "extended", "complete", "new", "hot", "sex",
        "porn", "video", "movie", "series", "vol", "ep", "episode", "official"
    ]

    private static func isNoise(_ word: String) -> Bool {
        let w = word.lowercased().trimmingCharacters(in: .whitespaces)
        if w.isEmpty { return true }
        if noiseWords.contains(w) { return true }
        if w.range(of: #"^\d{1,4}$"#, options: .regularExpression) != nil { return true }
        if w.range(of: #"^(x|h)26[45]$"#, options: .regularExpression) != nil { return true }
        return false
    }

    /// 场景标题：日期之后、XXX / 分辨率之前的那几段；没有日期就取厂牌之后的几段
    private static func sceneTitle(parts: [String], date: String, studioAliases: [String]) -> String {
        guard !parts.isEmpty else { return "" }
        var start = 0
        if !date.isEmpty {
            let dparts = date.split(separator: "-").map(String.init)
            if let idx = parts.firstIndex(where: { p in
                // 2024.05.12 / 24.05.12 / 2024-05-12 都认
                let nums = p.split(whereSeparator: { !$0.isNumber }).map(String.init)
                return nums.count >= 3 && nums.contains(dparts[1]) && nums.contains(dparts[2])
            }) {
                start = idx + 1
            }
        }
        if start == 0 {
            let normAliases = studioAliases.map { normalize($0) }
            if let idx = parts.firstIndex(where: { p in
                let n = normalize(p)
                return normAliases.contains { n == $0 || n.hasPrefix($0) }
            }) {
                start = idx + 1
            }
        }
        guard start < parts.count else { return "" }

        var out: [String] = []
        for p in parts[start...] {
            if isNoise(p) { break }
            if p.lowercased() == "xxx" { break }
            out.append(p)
            if out.count >= 12 { break }
        }
        while let last = out.last, isNoise(last) { out.removeLast() }
        return out.joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }

    /// 演员：标题之后剩下的段。只认 2~4 个「像人名」的词，宁缺勿错。
    private static func actors(parts: [String], date: String, title: String) -> [String] {
        guard !parts.isEmpty, !title.isEmpty else { return [] }
        let titleWords = Set(title.lowercased().split(separator: " ").map(String.init))
        guard let tStart = parts.firstIndex(where: { titleWords.contains($0.lowercased()) }) else { return [] }
        var tail = Array(parts[tStart...])
        // 把标题本身切掉
        let need = title.split(separator: " ").count
        if tail.count >= need { tail.removeFirst(need) }

        var out: [String] = []
        for p in tail {
            if isNoise(p) { break }
            if p.count < 2 { continue }
            if p.range(of: #"^\d"#, options: .regularExpression) != nil { continue }
            out.append(titleCase(p))
            if out.count >= 4 { break }
        }
        return out
    }

    private static func titleCase(_ s: String) -> String {
        s.split(separator: " ").map { word -> String in
            let w = String(word)
            guard let f = w.first else { return w }
            return String(f).uppercased() + String(w.dropFirst())
        }.joined(separator: " ")
    }

    /// 2024.05.12 / 24.05.12 / 2024-05-12 / 05.12.2024 都归一成 yyyy-MM-dd
    static func findDate(_ raw: String) -> String {
        guard let re = try? NSRegularExpression(pattern: #"(?<!\d)((?:19|20)\d{2})[.\-_/ ](\d{1,2})[.\-_/ ](\d{1,2})(?!\d)"#) else { return "" }
        let ns = raw as NSString
        if let m = re.firstMatch(in: raw, options: [], range: NSRange(location: 0, length: ns.length)),
           m.numberOfRanges >= 4 {
            return String(format: "%@-%02d-%02d",
                          ns.substring(with: m.range(at: 1)),
                          Int(ns.substring(with: m.range(at: 2))) ?? 0,
                          Int(ns.substring(with: m.range(at: 3))) ?? 0)
        }
        // 两位年份：Blacked.24.05.12
        guard let re2 = try? NSRegularExpression(pattern: #"(?<!\d)(\d{2})[.\-_](\d{2})[.\-_](\d{2})(?!\d)"#) else { return "" }
        guard let m2 = re2.firstMatch(in: raw, options: [], range: NSRange(location: 0, length: ns.length)),
              m2.numberOfRanges >= 4 else { return "" }
        let yy = Int(ns.substring(with: m2.range(at: 1))) ?? 0
        guard yy > 0, yy < 40 else { return "" }
        return String(format: "20%02d-%02d-%02d", yy,
                      Int(ns.substring(with: m2.range(at: 2))) ?? 0,
                      Int(ns.substring(with: m2.range(at: 3))) ?? 0)
    }

    // MARK: - 文本归一

    private static func normalize(_ s: String) -> String {
        let lower = s.lowercased()
        var out = ""
        var lastSpace = false
        for ch in lower {
            if ch.isLetter || ch.isNumber {
                out.append(ch)
                lastSpace = false
            } else {
                if !lastSpace { out.append(" ") }
                lastSpace = true
            }
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    /// 词边界包含（"private" 不会命中 "privately"，"rk" 不会命中 "dark"）
    private static func containsWord(_ hay: String, _ needle: String) -> Bool {
        guard !needle.isEmpty else { return false }
        if hay == needle { return true }
        let padded = " \(hay) "
        if padded.contains(" \(needle) ") { return true }
        // 站名常连写：brazzersexxtra / blackedraw
        if needle.count >= 6, hay.contains(needle) { return true }
        // 带空格别名去掉空格后再比一次
        let squashedNeedle = needle.replacingOccurrences(of: " ", with: "")
        let squashedHay = hay.replacingOccurrences(of: " ", with: "")
        if squashedNeedle.count >= 6, squashedHay.contains(squashedNeedle) { return true }
        return false
    }

    // MARK: - 术语表

    /// 内置的通用性用语对照（只作提示词里的「固定译法」，不做替换）。
    /// 这些词在成人片台词里出现频率最高，统一之后整片口径才不会一会儿一个说法。
    static let coreTerms: [(String, String)] = [
        ("cock", "鸡巴"), ("dick", "鸡巴"), ("pussy", "逼"), ("cunt", "逼"),
        ("tits", "奶子"), ("boobs", "奶子"), ("ass", "屁股"), ("asshole", "屁眼"),
        ("cum", "精液 / 射"), ("jizz", "精液"), ("blowjob", "舔鸡巴"), ("hand job", "撸管"),
        ("eat out", "舔"), ("lick", "舔"), ("suck", "吸 / 舔"), ("deep throat", "深喉"),
        ("fuck", "操"), ("screw", "操"), ("bang", "操"), ("ride", "骑"),
        ("doggy style", "后入"), ("missionary", "正常位"), ("cowgirl", "女上位"),
        ("reverse cowgirl", "反女上位"), ("creampie", "内射"), ("facial", "颜射"),
        ("anal", "肛交"), ("threesome", "三P"), ("gangbang", "群交"), ("orgy", "群交"),
        ("squirt", "潮吹"), ("swallow", "吞下去"), ("spank", "打屁股"), ("choke", "掐脖子"),
        ("stepmom", "后妈"), ("stepdad", "后爸"), ("stepsister", "继妹"),
        ("stepbrother", "继兄"), ("stepdaughter", "继女"), ("stepson", "继子"),
        ("milf", "熟女"), ("cougar", "熟女"), ("babe", "宝贝"), ("slut", "骚货"),
        ("whore", "婊子"), ("bitch", "婊子"), ("horny", "发骚 / 想要"),
        ("turn on", "撩起来"), ("wet", "湿了"), ("hard", "硬了"), ("close", "快到了"),
        ("cum inside", "射里面"), ("pull out", "拔出来"), ("swallow it", "吞下去")
    ]

    /// 拼成提示词里的一段
    static func termsBlock(_ extra: [String]) -> String {
        var lines: [String] = []
        if !extra.isEmpty {
            lines.append("本片专名（人名、厂牌、系列、片名）：一律保留英文原样，不要音译、不要意译、不要换字，全片写法统一：")
            lines.append(extra.joined(separator: "；"))
        }
        let core = coreTerms.map { "\($0.0) = \($0.1)" }.joined(separator: "，")
        lines.append("通用词固定译法：\(core)")
        return lines.joined(separator: "\n")
    }
}
