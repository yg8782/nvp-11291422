import SwiftUI

enum Theme {
    static let gold = Color(red: 0.88, green: 0.75, blue: 0.35)
    static let bg = Color.black
    static let card = Color(white: 0.09)
    static let cardHi = Color(white: 0.14)
    static let text = Color.white
    static let dim = Color(white: 0.62)
}

/// 封面图：磁盘+内存缓存、渐进淡入、微光骨架、底部渐晕、金边、隐私打码
struct CoverImage: View {
    let url: URL?
    var corner: CGFloat = 12
    var fallback: String = "夜"
    /// 底部压暗（卡片标题压在上面时用）
    var vignette: Bool = true
    /// 强制打码（详情页大图等）
    var forcePrivacy: Bool = false
    /// 日本区那张官网横图（800×538，封面+封底拼一张）：
    /// 解码时按像素把**右半正面**裁出来，再铺进竖卡框。
    /// 不裁的话横图在竖框里只露中间窄窄一条，就是用户说的「只放一半的一半」。
    var jacketCrop: Bool = false
    /// 原图取不到时回一句，外面拿去补一张（比如 115 库那种生来没图的）
    var onPrimaryFail: (() -> Void)? = nil
    /// 要多大像素。0 = 原图（详情页那种大图用）；
    /// 列表卡片给个 560 就够——按目标尺寸直接解，省解码时间也省内存。
    var maxPixel: Int = 0
    /// 框是横的（欧美区 16:9）。这时候反过来：竖版海报不铺满（铺满会把上下裁掉大半），
    /// 改成整张居中、四周用同一张图压暗垫底；横版剧照才铺满。
    var tallFit: Bool = false
    /// 整张完整显示，一个像素都不裁。
    /// 只给「官网原图 + 卡片框同比例」那一种用（FANZA 800×538）：
    /// 用户要的是封面和官网一模一样，铺满模式哪怕比例只差一点也会切边。
    /// 别处仍走铺满，免得整面墙大小参差。
    var fitWhole: Bool = false
    /// 日系那三格（Jasna / LTX / MissAV）：手上这张要是横版拼图（封面+封底），
    /// **只画右半正面**。
    ///
    /// 为什么还要在渲染这一层兜一道：解码那一层的 jacketCrop 已经会裁，
    /// 但内存缓存里可能还躺着上一次按「不裁」解出来的位图（同一张图两个 key），
    /// 而且站上三种尺寸（800/480/330）混着来。只要拿到手的这张是横的，
    /// 就在这儿按框高把右边 147:200 那一条摆进去 —— 保证任何一条路都不会
    /// 再把整张拼图塞进竖框、只露中间一条。
    var autoJacket: Bool = false

    @ObservedObject private var security = VaultSecurity.shared
    @State private var image: UIImage?
    @State private var failed = false
    @State private var appeared = false
    @State private var notifiedFail = false

    private var blurred: Bool { forcePrivacy || security.privacyBlur }

    /// 占位卡上显示的片名：去掉扩展名和一堆点，太长的截断
    private var placeholderTitle: String {
        var t = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { t = "Night Vault" }
        for ext in [".mp4", ".mkv", ".ts", ".mov", ".avi", ".wmv"] where t.lowercased().hasSuffix(ext) {
            t = String(t.dropLast(ext.count))
        }
        t = t.replacingOccurrences(of: ".", with: " ")
        t = t.replacingOccurrences(of: "_", with: " ")
        return t
    }

    /// 明显横版（宽高比大于 1.18）就按横版摆，别硬裁
    private func isWide(_ img: UIImage) -> Bool {
        guard img.size.height > 1 else { return false }
        return img.size.width / img.size.height > 1.18
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                // 底：深色渐层，避免白屏
                LinearGradient(colors: [Color(white: 0.16), Color(white: 0.045)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)

                if let image {
                    // 框的比例、这张图自己的比例：差多少就决定怎么摆。
                    //
                    // 以前是靠参数猜（「这条标着有官网横图」就当横图、"日本区"就当拼图），
                    // 可实际入库的图未必是那张 —— 官网镜像没取到就退回了站上那张竖版，
                    // 结果判定和真图对不上：竖图在横框里 `.fit` 缩成一小块（大小不一），
                    // 在竖框里 `.fill` 又砍掉大半（歪）。现在只看这张图本身。
                    let frameRatio = geo.size.width / max(geo.size.height, 1)
                    let imgRatio = image.size.width / max(image.size.height, 1)
                    let drift = abs(imgRatio - frameRatio) / max(frameRatio, 0.001)

                    if autoJacket && CoverStore.looksLikeJacketPair(image) {
                        // 拼图（左封底 + 右封面）：按「框高」整张铺开（宽度照原比例），
                        // 再用一个只有 147:200 宽的窗口从**右边**看过去 —— 露出来的就是封面正面。
                        // 不这么摆的话，`.fill` 会把溢出的部分左右各切一半，
                        // 正好切到封底和正面的交界上，看着还是「歪的」。
                        let h = geo.size.height
                        let wholeW = h * (image.size.width / max(image.size.height, 1))
                        let panelW = min(h * (147.0 / 200.0), geo.size.width)
                        Image(uiImage: image)
                            .resizable()
                            .frame(width: wholeW, height: h)
                            .frame(width: panelW, height: h, alignment: .trailing)
                            .clipped()
                            .frame(width: geo.size.width, height: h)
                            .opacity(appeared ? 1 : 0)
                    } else if fitWhole {
                        // 详情页那种「官网原图 + 框同比例」：一个像素都不裁
                        Image(uiImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
                            .opacity(appeared ? 1 : 0)
                    } else if frameRatio >= 1.1 && drift > 0.08 {
                        // **横框 + 竖海报**（欧美 / 合集那些 16:9 的大图位）：
                        // 铺满会把上下砍掉大半，这张就只剩中间一条。改成整张居中、
                        // 四周用同一张图压暗垫底 —— 看着还是一整块，也不留死黑边。
                        Image(uiImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: geo.size.width, height: geo.size.height)
                            .overlay(Color.black.opacity(0.55))
                            .opacity(appeared ? 1 : 0)
                        Image(uiImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: geo.size.width, height: geo.size.height)
                            .opacity(appeared ? 1 : 0)
                    } else {
                        // 竖卡框（列表卡片）**一律铺满**。
                        //
                        // 以前这里还分「比例对得上就铺满、对不上就缩成中间一小块」，
                        // 结果同一屏里有的卡是贴满的、有的是缩着的，一眼看过去大小参差——
                        // 这就是用户说的「封面显示尺寸不一致」。现在竖框里不缩图：
                        // 竖海报几乎不裁，横图裁中间那一条，每张卡都是满的、一样大。
                        Image(uiImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: geo.size.width, height: geo.size.height, alignment: .center)
                            .opacity(appeared ? 1 : 0)
                    }
                } else if failed {
                    // 封面没取到：以前这里会甩一个巨大的首字母（b、B、0…），
                    // 一屏里几十个字母看着像界面坏了。现在只留一个安静的胶片图标。
                    ZStack {
                        LinearGradient(colors: [Color(white: 0.17), Color(white: 0.06)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                        VStack(spacing: 6) {
                            Image(systemName: "film.stack")
                                .font(.system(size: min(geo.size.width, geo.size.height) * 0.14,
                                              weight: .ultraLight))
                                .foregroundColor(Theme.dim.opacity(0.28))
                            // 没封面的时候别只写「暂无封面」——一屏几十张同样的灰字，
                            // 看着就像界面坏了。这里直接把片名压上去，卡片看着是张卡，
                            // 也还能一眼认出是哪一部。
                            if geo.size.width > 84 {
                                Text(placeholderTitle)
                                    .font(.system(size: geo.size.width > 150 ? 12 : 10, weight: .medium))
                                    .foregroundColor(Theme.gold.opacity(0.62))
                                    .multilineTextAlignment(.center)
                                    .lineLimit(2)
                                    .truncationMode(.tail)
                                    .padding(.horizontal, 8)
                            }
                        }
                    }
                } else {
                    // 骨架：以前这里是一条来回扫的微光，每张没加载完的卡各挂一个
                    // 永不停止的动画，一屏几十个一起跑，滚动直接掉帧。改成静态的淡淡一层。
                    Color.white.opacity(0.035)
                }

                // 底部渐晕，让标题/角标压上去读得清
                if vignette {
                    LinearGradient(colors: [.clear, .clear, Color.black.opacity(0.55)],
                                   startPoint: .top, endPoint: .bottom)
                        .allowsHitTesting(false)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .modifier(BlurIf(active: blurred, radius: 16))
            .overlay(
                // 顶部一点柔光。只在大图上开（详情页），列表里的卡片不开 ——
                // 一屏十几张卡各叠一层渐变，这点视觉效果不值那个开销
                Group {
                    if corner > 14 {
                        LinearGradient(colors: [Color.white.opacity(0.08), .clear],
                                       startPoint: .top, endPoint: .center)
                            .allowsHitTesting(false)
                    }
                }
            )
        }
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .stroke(Color.white.opacity(0.09), lineWidth: 0.8)
        )
        .task(id: (url?.absoluteString ?? "none") + (jacketCrop ? "|jc" : "")) {
            guard let url else { failed = true; return }
            failed = false
            // 换了一张地址（镜像 -> 官网 -> 站上原图）就得重新给一次失败回调，
            // 否则第二、第三档挂了不会再往后挪，卡在中间那档空着。
            notifiedFail = false
            // 快滚的时候先别取图：一秒内几十张一起解，老机器直接掉帧掉到滑不动。
            // 停下 0.45 秒后闸门自动放行，卡片接着补（图不会丢，这只是把活挪到不滚的时候干）。
            CoverDemandGate.shared.noteDemand()
            // 刚进首页那一下，几十张卡同时要图，网络稍微一抖就有几张挂掉。
            // 以前挂一次就直接躺成「暂无封面」，除非滑走再滑回来，不然永远不重试 ——
            // 满屏黑卡片有一半是这么来的，不是站上没图。
            // 现在自己隔几秒重试两次，实在取不到才落占位。
            var img: UIImage?
            // 重试窗口别拖太散：以前 0 / 3 / 9 秒，一张失败图要占着一个任务 12 秒，
            // 一屏 120 张全失败时就是几百个任务在后台排队 —— 老机器越滑越堵。
            for (i, wait) in [0.0, 2.0, 5.0].enumerated() {
                if wait > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                    if Task.isCancelled { return }
                }
                await CoverDemandGate.shared.waitForCalm()
                if Task.isCancelled { return }
                if let got = await ImageStore.shared.image(url: url, maxPixel: maxPixel,
                                                           jacketCrop: jacketCrop) {
                    img = got
                    break
                }
                _ = i
            }
            await MainActor.run {
                if let img {
                    image = img
                    appeared = true
                } else {
                    failed = true
                    // 只回一次，别让补图请求跟着界面重绘反复触发
                    if !notifiedFail {
                        notifiedFail = true
                        onPrimaryFail?()
                    }
                }
            }
        }
    }
}

/// 隐私打码：不用时干脆不加这一层，别让每张卡都挂一次模糊合成
private struct BlurIf: ViewModifier {
    let active: Bool
    let radius: CGFloat

    @ViewBuilder
    func body(content: Content) -> some View {
        if active {
            content.blur(radius: radius)
        } else {
            content
        }
    }
}

/// 小标签
struct TagChip: View {
    let text: String
    var hot: Bool = false

    var body: some View {
        Text(text)
            .font(.system(size: 12, weight: .semibold))
            .foregroundColor(hot ? .black : Theme.dim)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                Capsule().fill(hot ? Theme.gold : Color.white.opacity(0.09))
            )
    }
}

/// 分类条上的一个 tab，跟网页主屏一样：纯文字，选中是金色 + 下划线
struct CategoryChip: View {
    let title: String
    let selected: Bool
    /// 右上角的小红点数字：这一区里有几部新片（目前只有 MissAV 破解用）
    var badge: Int = 0
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 7) {
                HStack(spacing: 4) {
                    // 专区这一排字按你的要求放大了：15 → 18，选中加粗。
                    // iPad 上手指点这一格本来就容易点到隔壁，字大了顺手。
                    Text(title)
                        .font(.system(size: 18, weight: selected ? .bold : .medium))
                        .foregroundColor(selected ? Theme.gold : Theme.dim)
                        .fixedSize()
                    if badge > 0 {
                        Text(badge > 99 ? "99+" : "\(badge)")
                            .font(.system(size: 9, weight: .heavy))
                            .foregroundColor(Color(red: 0.08, green: 0.06, blue: 0.03))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(Theme.gold))
                    }
                }
                Rectangle()
                    .fill(Theme.gold)
                    .frame(height: 3)
                    .opacity(selected ? 1 : 0)
            }
            .padding(.horizontal, 18)
            .padding(.top, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// 筛选条上的小胶囊：全部画质 / 4K / 1080P / 各家厂牌
struct FilterChip: View {
    let title: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 14.5, weight: selected ? .semibold : .regular))
                .foregroundColor(selected ? Theme.gold : Theme.dim)
                .lineLimit(1)
                // 手指点得到的尺寸：整颗高 40，横向 16。
                // 老 iPad 上原来是 12.5 号字 + 7 的竖边距，整颗才 32 高，
                // 用户反馈「图标太小，手点不到」——尤其厂商那排一格挨一格。
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .frame(minHeight: 40)
                .contentShape(Rectangle())
                .background(
                    Capsule().fill(selected ? Theme.gold.opacity(0.14) : Color.clear)
                )
                .overlay(
                    Capsule().stroke(selected ? Theme.gold.opacity(0.45) : Color.white.opacity(0.12),
                                     lineWidth: 1)
                )
                .fixedSize()
        }
        .buttonStyle(.plain)
    }
}

/// 顶栏右侧的圆形图标按钮
struct NavIconButton: View {
    let icon: String
    var active: Bool = false
    var badge: Int = 0
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(active ? .black : Theme.dim)
                    .frame(width: 38, height: 38)
                    .background(Circle().fill(active ? Theme.gold : Color.white.opacity(0.07)))
                if badge > 0 {
                    Text("\(badge)")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(.black)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Theme.gold))
                        .offset(x: 4, y: -2)
                }
            }
        }
        .buttonStyle(.plain)
    }
}

/// 空状态 / 错误状态
struct EmptyStateView: View {
    let icon: String
    let title: String
    let detail: String
    /// 次要动作（描边那颗）：主按钮之外的另一条路，比如「去登录」
    var secondaryTitle: String? = nil
    var secondaryAction: (() -> Void)? = nil
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 48, weight: .thin))
                .foregroundColor(Theme.dim.opacity(0.6))
            Text(title)
                .font(.system(size: 20, weight: .bold))
                .foregroundColor(Theme.text)
            Text(detail)
                .font(.system(size: 13))
                .foregroundColor(Theme.dim)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)
                .fixedSize(horizontal: false, vertical: true)
                // 报错原文能长按复制：发我看的时候不用一个字一个字打
                .textSelection(.enabled)
            if let actionTitle, let action {
                Button(action: action) {
                    Text(actionTitle)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.black)
                        .padding(.horizontal, 22)
                        .padding(.vertical, 10)
                        .background(Capsule().fill(Theme.gold))
                }
                .buttonStyle(.plain)
                .padding(.top, 6)
            }
            if let secondaryTitle, let secondaryAction {
                Button(action: secondaryAction) {
                    Text(secondaryTitle)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(Theme.gold)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 9)
                        .background(Capsule().stroke(Theme.gold.opacity(0.55), lineWidth: 1))
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
