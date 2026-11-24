import SwiftUI

/// 欧美区封面上那枚厂牌记号（VIXEN / BLACKED / TUSHY RAW / BRAZZERS…）。
///
/// 为什么单独拎一层：
/// - 认厂牌要遍历几十家厂牌的上百个别名，卡片又是滚动里反复重建的视图，
///   每帧重算一遍在 A10X 上白烧 CPU，所以按片子 id 记一次结果，之后只读缓存。
/// - 颜色只跟厂牌走一张固定表，不跟封面色，保证同一家厂在任何片子上是同一个色，
///   扫一眼就能对上号。
enum BrandMark {

    struct Badge: Equatable {
        /// 已经转成大写的厂牌名，直接画在封面上
        let text: String
        /// 这一家的品牌色（文字 + 描边）
        let tint: Color
    }

    private final class Box {
        let badge: Badge?
        init(_ b: Badge?) { badge = b }
    }

    /// 片子 id → 角标。NSCache 自己管淘汰，也不会因为主线程/后台线程抢着算而崩。
    private static let cache: NSCache<NSString, Box> = {
        let c = NSCache<NSString, Box>()
        c.countLimit = 4000
        return c
    }()

    static func badge(for item: VideoItem) -> Badge? {
        let key = item.id as NSString
        if let hit = cache.object(forKey: key) { return hit.badge }
        let made = make(item)
        cache.setObject(Box(made), forKey: key)
        return made
    }

    private static func make(_ item: VideoItem) -> Badge? {
        // 圈定那八家先用 item.studio：这套口子跟分区分组、厂商筛选完全一致，
        // 也顺手把 Slayed / Vixen Plus 排除在外（跟主屏其余地方的规矩对齐）
        var name = item.studio
        if name.isEmpty {
            // 115 扫进来的散片（Brazzers、Reality Kings、Team Skeet…）没有厂牌字段，
            // 只能从片名 / 目录名 / 标签里认
            let hay = item.title + " " + item.label + " " + item.tags.joined(separator: " ")
            name = WesternStudio.brandOnly(hay) ?? ""
        }
        guard !name.isEmpty else { return nil }
        return Badge(text: name.uppercased(), tint: tint(for: name))
    }

    /// 品牌色。认得的给自家色，认不得的统一走金色，不花。
    static func tint(for name: String) -> Color {
        switch name.lowercased() {
        case "vixen":
            return Color(red: 0.74, green: 0.45, blue: 1.0)
        case "blacked", "blacked raw":
            return Color(white: 0.95)
        case "tushy", "tushy raw":
            return Color(red: 0.95, green: 0.87, blue: 0.72)
        case "deeper":
            return Color(red: 0.60, green: 0.46, blue: 1.0)
        case "milfy":
            return Color(red: 1.0, green: 0.57, blue: 0.78)
        case "wifey":
            return Color(red: 0.97, green: 0.36, blue: 0.40)
        case "brazzers":
            return Color(red: 1.0, green: 0.70, blue: 0.20)
        case "reality kings":
            return Color(red: 0.36, green: 0.64, blue: 1.0)
        case "mofos":
            return Color(red: 1.0, green: 0.48, blue: 0.32)
        case "twistys":
            return Color(red: 0.96, green: 0.62, blue: 0.86)
        case "naughty america":
            return Color(red: 0.99, green: 0.52, blue: 0.44)
        case "evil angel":
            return Color(red: 0.90, green: 0.28, blue: 0.36)
        case "jules jordan":
            return Color(red: 0.86, green: 0.72, blue: 0.36)
        case "bang bros":
            return Color(red: 1.0, green: 0.58, blue: 0.16)
        case "team skeet":
            return Color(red: 0.34, green: 0.84, blue: 0.86)
        case "21sextury":
            return Color(red: 0.97, green: 0.65, blue: 0.26)
        case "private":
            return Color(red: 0.82, green: 0.74, blue: 0.48)
        case "digital playground":
            return Color(red: 0.58, green: 0.82, blue: 0.97)
        case "kink", "burning angel":
            return Color(red: 0.78, green: 0.24, blue: 0.28)
        case "legalporno":
            return Color(red: 0.98, green: 0.52, blue: 0.20)
        case "marc dorcel":
            return Color(red: 0.88, green: 0.74, blue: 0.52)
        default:
            return Theme.gold
        }
    }
}

/// 封面上那枚厂牌角标本体。
///
/// 深底 + 品牌色描边 + 品牌色字：深色封面上任何一张都压得住，又不抢剧照。
/// 全大写、字距拉开，远看是一块「招牌」，不是一行小字。
struct BrandChip: View {
    let badge: BrandMark.Badge

    var body: some View {
        Text(badge.text)
            .font(.system(size: 9.5, weight: .heavy))
            .tracking(1.0)
            .foregroundColor(badge.tint)
            .lineLimit(1)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 2.5)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color.black.opacity(0.80))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .stroke(badge.tint.opacity(0.9), lineWidth: 1)
            )
            .accessibilityLabel(badge.text)
    }
}
