import SwiftUI

/// Sophia Locke 专题页。
///
/// 这一格不读片单：条目全在 `SophiaSpecial` 那份内置表里（时长、画质、对手都核过）。
/// 播放走原站的网页播放器（`WebEmbedView`）—— 她的片高清档要登录才给直链，
/// 但内嵌播放器是公开的，而且在 App 里是全屏、没有地址栏。
struct SophiaSpecialView: View {

    /// 默认只看一对一：用户点这一格要的就是单男场，合演那几部想看再勾。
    @State private var filters: Set<SophiaSpecial.Filter> = [.solo]
    @State private var keyword = ""
    @State private var picked: SophiaScene?

    private var items: [SophiaScene] { SophiaSpecial.items(filters, keyword: keyword) }

    private let columns = [GridItem(.adaptive(minimum: 236, maximum: 340), spacing: 14)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header
                filterBar
                if items.isEmpty {
                    emptyBlock
                } else {
                    LazyVGrid(columns: columns, spacing: 14) {
                        ForEach(items) { s in
                            Button { picked = s } label: { card(s) }
                                .buttonStyle(.plain)
                        }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 40)
        }
        .scrollDismissesKeyboard(.immediately)
        .sheet(item: $picked) { s in
            SophiaSceneSheet(scene: s)
        }
    }

    // MARK: - 头

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(SophiaSpecial.title)
                    .font(.system(size: 22, weight: .bold))
                    .foregroundColor(Theme.text)

                Text(SophiaSpecial.subtitle)
                    .font(.system(size: 11.5))
                    .foregroundColor(Theme.gold.opacity(0.9))
            }

            Text(SophiaSpecial.bio)
                .font(.system(size: 12))
                .foregroundColor(Theme.dim)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                stat("\(SophiaSpecial.all.count)", "部")
                stat("\(SophiaSpecial.uhdCount)", "部 4K")
                stat("\(SophiaSpecial.soloCount)", "部一对一")
                stat(longestText, "最长一部")
            }
            .padding(.top, 2)
        }
    }

    private var longestText: String {
        let m = (SophiaSpecial.all.map(\.minutes).max() ?? 0)
        return "\(m) 分钟"
    }

    private func stat(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(Theme.gold)
            Text(label)
                .font(.system(size: 10))
                .foregroundColor(Theme.dim)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Theme.card)
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    // MARK: - 筛选

    private var filterBar: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(SophiaSpecial.Filter.allCases) { f in
                        let on = filters.contains(f)
                        Button {
                            if on { filters.remove(f) } else { filters.insert(f) }
                        } label: {
                            Text(f.title)
                                .font(.system(size: 12, weight: on ? .semibold : .regular))
                                .foregroundColor(on ? .black : Theme.dim)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                                .background(on ? Theme.gold : Theme.card)
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            // 关键词：片名 / 原名 / 对手名都能搜
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Theme.dim)
                TextField("搜片名/对手", text: $keyword)
                    .font(.system(size: 12))
                    .foregroundColor(Theme.text)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .frame(width: 104)
                if !keyword.isEmpty {
                    Button { keyword = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundColor(Theme.dim)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(Theme.card)
            .clipShape(Capsule())
        }
    }

    private var emptyBlock: some View {
        VStack(spacing: 10) {
            Image(systemName: "line.3.horizontal.decrease.circle")
                .font(.system(size: 26, weight: .ultraLight))
                .foregroundColor(Theme.dim.opacity(0.5))
            Text("这几个条件凑一起没有片")
                .font(.system(size: 13))
                .foregroundColor(Theme.dim)
            Button {
                filters.removeAll()
                keyword = ""
            } label: {
                Text("清空条件")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.black)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(Theme.gold)
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 60)
    }

    // MARK: - 卡片

    private func card(_ s: SophiaScene) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .topLeading) {
                // 封面框：先用一个 16:9 的空块把高度定下来，再把图铺进去。
                // CoverImage 内部是 GeometryReader，直接挂 aspectRatio 定不住高度。
                Color.black
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .overlay {
                        CoverImage(url: s.thumbURL, corner: 12, fallback: s.title, maxPixel: 720)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                // 画质角标：4K 用实心金，1080 用半透明黑，扫一眼就知道哪几部能上 4K
                Text(s.qualityText)
                    .font(.system(size: 9.5, weight: .heavy))
                    .foregroundColor(s.uhd ? .black : Theme.text)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(s.uhd ? Theme.gold : Color.black.opacity(0.62))
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .padding(7)

                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Text(s.durationText)
                            .font(.system(size: 10, weight: .semibold).monospacedDigit())
                            .foregroundColor(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2.5)
                            .background(Color.black.opacity(0.66))
                            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                }
                .padding(7)
            }

            Text(s.title)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundColor(Theme.text)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .padding(.top, 7)

            Text(s.scene + (s.partner.isEmpty ? "" : " · " + s.partner))
                .font(.system(size: 10.5))
                .foregroundColor(Theme.dim)
                .lineLimit(1)
                .padding(.top, 2)
        }
    }
}

// MARK: - 详情

private struct SophiaSceneSheet: View {
    let scene: SophiaScene

    @Environment(\.dismiss) private var dismiss
    @State private var playing = false

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ZStack(alignment: .topTrailing) {
                        Color.black
                            .aspectRatio(16.0 / 9.0, contentMode: .fit)
                            .overlay {
                                CoverImage(url: scene.heroURL ?? scene.thumbURL,
                                           corner: 0, fallback: scene.title, maxPixel: 1280)
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

                        Button { dismiss() } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundColor(.white)
                                .padding(8)
                                .background(Color.black.opacity(0.55))
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .padding(10)
                    }

                    Text(scene.title)
                        .font(.system(size: 19, weight: .bold))
                        .foregroundColor(Theme.text)

                    Text(scene.original)
                        .font(.system(size: 11.5))
                        .foregroundColor(Theme.dim)

                    HStack(spacing: 7) {
                        badge(scene.qualityText, gold: scene.uhd)
                        badge(scene.durationText + " 分钟", gold: false)
                        badge(scene.scene, gold: false)
                        if !scene.partner.isEmpty { badge(scene.partner, gold: false) }
                    }

                    Text(scene.note)
                        .font(.system(size: 12))
                        .foregroundColor(Theme.dim)
                        .fixedSize(horizontal: false, vertical: true)

                    Button { playing = true } label: {
                        HStack(spacing: 7) {
                            Image(systemName: "play.fill").font(.system(size: 13, weight: .bold))
                            Text("在线播放").font(.system(size: 14, weight: .semibold))
                        }
                        .foregroundColor(.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(Theme.gold)
                        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    if let page = scene.pageURL {
                        Link(destination: page) {
                            HStack(spacing: 6) {
                                Image(systemName: "safari").font(.system(size: 12))
                                Text("打开原站页面").font(.system(size: 12.5))
                            }
                            .foregroundColor(Theme.dim)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(Theme.card)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                    }

                    Text("这条高清档要原站登录才给直链，所以这里走的是原站播放器：一样全屏、进 App 里播，不给地址栏。")
                        .font(.system(size: 10.5))
                        .foregroundColor(Theme.dim.opacity(0.75))
                        .padding(.top, 2)
                }
                .padding(16)
            }
        }
        .fullScreenCover(isPresented: $playing) {
            SophiaPlayerScreen(scene: scene)
        }
    }

    private func badge(_ text: String, gold: Bool) -> some View {
        Text(text)
            .font(.system(size: 10.5, weight: gold ? .heavy : .medium))
            .foregroundColor(gold ? .black : Theme.text.opacity(0.9))
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(gold ? Theme.gold : Theme.cardHi)
            .clipShape(Capsule())
    }
}

// MARK: - 播放

private struct SophiaPlayerScreen: View {
    let scene: SophiaScene

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.ignoresSafeArea()

            if let url = scene.embedURL {
                WebEmbedView(url: url)
                    .ignoresSafeArea()
            } else {
                Text("这条地址没拼出来")
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            // 退出键一直留着：网页播放器全屏之后 iOS 的手势返回不一定可靠
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.white)
                    .padding(10)
                    .background(Color.black.opacity(0.5))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .padding(.leading, 16)
            .padding(.top, 8)
        }
        .statusBarHidden(true)
    }
}
