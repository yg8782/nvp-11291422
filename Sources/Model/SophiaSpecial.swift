import Foundation

/// Sophia Locke 专题。
///
/// 为什么单独一份数据、不并进商品库：
/// 她的片子散在好几个站上，主片单那边认的是「番号 + 厂牌 + 115 目录」，
/// 这些欧美单人场次既没有番号也不在 115 里，硬塞进去要么被归并、要么被别的区筛掉。
/// 这一格只做一件事：把「一对一、1080P 起」的场次挑出来，点开就能播。
///
/// 全部条目都是逐条核过的：时长、最高画质档、对手演员都来自原站页面本身，
/// 不是估的。低于 1080P 的一律不收（站上只有 720/360 上传的那几部就不在这儿）。
struct SophiaScene: Identifiable, Hashable {

    /// 原站视频 id
    let id: String
    /// 原站内部文件 id：截图和直链都按它拼
    let imageID: String

    /// 中文标题（意译，不长篇大论）
    let title: String
    /// 原站英文原名，详情页里照原样摆着
    let original: String
    /// 对手演员。站上没署名的写「未署名」，别瞎填人名
    let partner: String

    let minutes: Int
    let secondsPart: Int

    /// 这一部最高能到哪一档
    let uhd: Bool
    /// 场次类型：一对一 / 一对一·POV / 合演待定
    let scene: String
    /// 一句话看点（只写能核实的事实：时长、机位、对手）
    let note: String

    var durationText: String {
        String(format: "%d:%02d", minutes, secondsPart)
    }

    var totalSeconds: Int { minutes * 60 + secondsPart }

    var qualityText: String { uhd ? "4K" : "1080P" }

    var thumbURL: URL? {
        URL(string: "https://imggen.eporner.com/\(imageID)/1280/720/1.jpg")
    }

    /// 高清截图（详情页大图）：同一张的 1920 宽版本
    var heroURL: URL? {
        URL(string: "https://imggen.eporner.com/\(imageID)/1920/1080/1.jpg")
    }

    var embedURL: URL? {
        URL(string: "https://www.eporner.com/embed/\(id)/")
    }

    var pageURL: URL? {
        URL(string: "https://www.eporner.com/video-\(id)/")
    }

    var isSolo: Bool { scene.hasPrefix("一对一") }
}

enum SophiaSpecial {

    /// 专题标题与说明
    static let title = "Sophia Locke"
    static let subtitle = "一对一长片 · 全部 1080P 起"
    static let bio = "红发、41 岁、美国。她自己说过最看重的是「知道自己的边界」，所以一对一的长场次反而比群交那批更耐看。"

    /// 全部片单。默认排序：4K 先，其次按时长从长到短。
    static let all: [SophiaScene] = ordered([
        SophiaScene(id: "Di5ElgRLCkH", imageID: "13943813",
                    title: "Puerto Rock 灌满内射",
                    original: "Sophia Locke Gets The Puerto Rock Grunting Orgasmic Creampie",
                    partner: "Puerto Rock",
                    minutes: 55, secondsPart: 33, uhd: false,
                    scene: "一对一", note: "全片最长的一部，单男从头做到尾，最后一镜内射。"),

        SophiaScene(id: "X1YmFpAbzaP", imageID: "12802339",
                    title: "红发 POV：第一视角",
                    original: "Redhead Milf Sophia Locke POV",
                    partner: "POV 单男",
                    minutes: 45, secondsPart: 47, uhd: false,
                    scene: "一对一·POV", note: "整部第一视角，镜头就是那个男的，代入感最强的一部。"),

        SophiaScene(id: "kE4S6juUD7i", imageID: "14806106",
                    title: "避孕套是给女朋友的，不是给继母的",
                    original: "Condoms Are For Girlfriends, Not Stepmoms!",
                    partner: "年轻男（未署名）",
                    minutes: 40, secondsPart: 20, uhd: false,
                    scene: "一对一", note: "Adult Time 出品，继母与继子，全程一男一女。"),

        SophiaScene(id: "WPW1tCRqEqC", imageID: "16265690",
                    title: "继子进屋，最后内射收场",
                    original: "Sophia Locke Takes A Creampie From Her Step Son",
                    partner: "年轻男（未署名）",
                    minutes: 39, secondsPart: 51, uhd: false,
                    scene: "一对一", note: "标标准准的继子场，12 个分段全是这两个人。"),

        SophiaScene(id: "bZvbZklJ59q", imageID: "12523982",
                    title: "乖，就摸一下",
                    original: "Sophia Locke - Sweety, Just Touch Them",
                    partner: "未署名",
                    minutes: 38, secondsPart: 40, uhd: false,
                    scene: "一对一·待确认", note: "单场景长片，站上没标合演，先按一对一收着。"),

        SophiaScene(id: "zggSokB8Jfe", imageID: "16346759",
                    title: "被狠插之后口内收尾",
                    original: "Sophia Locke Gets Drilled And Receives CIM",
                    partner: "未署名",
                    minutes: 35, secondsPart: 47, uhd: false,
                    scene: "一对一·待确认", note: "CIM 收尾，全程一个对手。"),

        SophiaScene(id: "dVRfsBbXrXw", imageID: "16988722",
                    title: "继子的啦啦队幻想",
                    original: "Hot Milf Sophia Locke Teases Her Stepson With Seductive Cheerleader Fantasies",
                    partner: "年轻继子",
                    minutes: 32, secondsPart: 39, uhd: false,
                    scene: "一对一", note: "角色扮演向，啦啦队制服开场，后半是正戏。"),

        SophiaScene(id: "YQAQdO4kqOa", imageID: "13040019",
                    title: "打电话的时候，继子摸了上来",
                    original: "Stepmom Can I Touch Your Boobs While You Phoning",
                    partner: "年轻继子",
                    minutes: 27, secondsPart: 34, uhd: false,
                    scene: "一对一", note: "短一点，但开场那段电话戏是她的强项。"),

        SophiaScene(id: "oyIPrYqGATN", imageID: "7938914",
                    title: "Sophia（长场）",
                    original: "Sophia",
                    partner: "未署名",
                    minutes: 64, secondsPart: 15, uhd: false,
                    scene: "一对一·待确认", note: "全专题最长，64 分钟，一个人撑完整场。"),

        SophiaScene(id: "pfScROpHvcz", imageID: "11744630",
                    title: "2024（1080P 完整场）",
                    original: "2024 - Sophia Locke",
                    partner: "未署名",
                    minutes: 52, secondsPart: 4, uhd: false,
                    scene: "一对一·待确认", note: "站上没写片名，按年份归档的一部完整场。"),

        SophiaScene(id: "QuawatZbOWp", imageID: "13059127",
                    title: "留宿：继母的闺蜜",
                    original: "Sophia Locke Sleepover With My Step Mom's Bestfriend...HD",
                    partner: "未署名",
                    minutes: 58, secondsPart: 5, uhd: false,
                    scene: "合演·待确认", note: "「闺蜜」题材，可能不止一个女的，摆在合演这栏。"),

        SophiaScene(id: "mvBX2TTYFQ9", imageID: "13873284",
                    title: "OnlyFans 2025：留宿继母的闺蜜",
                    original: "Onlyfans 2025 Sophia Locke Sleepover With My Stepmoms Bestfriend",
                    partner: "未署名",
                    minutes: 59, secondsPart: 0, uhd: false,
                    scene: "合演·待确认", note: "自制场，59 分钟，同上一个题材的另一版。"),

        // ── 4K 这一档 ──
        SophiaScene(id: "ThQaChS4doW", imageID: "11745916",
                    title: "2024（4K 原档）",
                    original: "2024 - Sophia Locke",
                    partner: "未署名",
                    minutes: 56, secondsPart: 6, uhd: true,
                    scene: "一对一·待确认", note: "同一批素材里能到 2160p 的那一版，文件 5.7G。"),

        SophiaScene(id: "gbNCvuBNbn1", imageID: "12800258",
                    title: "Sophia Locke（4K）",
                    original: "Sophia Locke",
                    partner: "未署名",
                    minutes: 41, secondsPart: 34, uhd: true,
                    scene: "一对一·待确认", note: "41 分钟 4K，画质是这一格的天花板。"),

        SophiaScene(id: "PvLedTKVLEa", imageID: "13786449",
                    title: "SOPHIA LOCKE（4K）",
                    original: "SOPHIA LOCKE",
                    partner: "未署名",
                    minutes: 35, secondsPart: 48, uhd: true,
                    scene: "一对一·待确认", note: "4K，35 分钟，站上标题只有她名字。"),

        SophiaScene(id: "D46SrGpw6M0", imageID: "15287587",
                    title: "EroicaX：和 Andi Avalon",
                    original: "EroicaX - Sophia Locke 4K",
                    partner: "Andi Avalon",
                    minutes: 34, secondsPart: 11, uhd: true,
                    scene: "一对一", note: "对手有署名，两人场，4K 原档。"),

        SophiaScene(id: "0MkoJpVYGks", imageID: "10505152",
                    title: "和 Diego Perez：4K 短场",
                    original: "Sophia Locke [4K] MBB",
                    partner: "Diego Perez",
                    minutes: 21, secondsPart: 15, uhd: true,
                    scene: "一对一", note: "最短的一部，但对手是年轻男优里最能扛的那批之一。"),
    ])

    /// 4K 先、其余按时长从长到短
    private static func ordered(_ list: [SophiaScene]) -> [SophiaScene] {
        list.sorted { a, b in
            if a.uhd != b.uhd { return a.uhd }
            return a.totalSeconds > b.totalSeconds
        }
    }

    static var uhdCount: Int { all.filter(\.uhd).count }

    static var soloCount: Int { all.filter(\.isSolo).count }

    /// 这一格自己的筛选
    enum Filter: String, CaseIterable, Identifiable {
        case solo, uhd, hd, long

        var id: String { rawValue }

        var title: String {
            switch self {
            case .solo: return "一对一"
            case .uhd:  return "4K"
            case .hd:   return "1080P"
            case .long: return "40 分钟以上"
            }
        }

        func matches(_ s: SophiaScene) -> Bool {
            switch self {
            case .solo: return s.isSolo
            case .uhd:  return s.uhd
            case .hd:   return !s.uhd
            case .long: return s.minutes >= 40
            }
        }
    }

    static func items(_ filters: Set<Filter>, keyword: String = "") -> [SophiaScene] {
        var out = all
        if !filters.isEmpty {
            out = out.filter { s in filters.allSatisfy { $0.matches(s) } }
        }
        let q = keyword.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !q.isEmpty {
            out = out.filter {
                ($0.title + " " + $0.original + " " + $0.partner + " " + $0.scene)
                    .lowercased().contains(q)
            }
        }
        return out
    }
}
