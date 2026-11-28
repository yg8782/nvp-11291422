import SwiftUI

/// Sophia Locke 专区（115 直链版）。
///
/// 和上一版的区别：以前这一格是内置的「原站在线看」清单，点开嵌原站播放器。
/// 用户要的是**只看自己 115 里的片**、直接走 115 直链，所以那一整套在线条目删了：
/// 现在这一格的内容 = 115 网盘里她的片（4K / 1080P，去重取最高画质），
/// 点开就是 115 自己的播放链路，不经过任何第三方页面。
struct SophiaSpecialView: View {

    @EnvironmentObject var store: AppStore
    @ObservedObject private var frames = CloudFrameQueue.shared

    enum Filter: String, CaseIterable, Identifiable {
        case all, uhd, hd
        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: return "全部"
            case .uhd: return "4K"
            case .hd:  return "1080P"
            }
        }
    }

    @State private var filter: Filter = .all
    @State private var keyword = ""
    @State private var all: [VideoItem] = []
    @State private var playFile: CloudFile?
    @State private var loading = true

    private var shown: [VideoItem] {
        let k = keyword.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return all.filter { it in
            let rank = SophiaVault.qualityRank(it)
            switch filter {
            case .all: break
            case .uhd: if rank != 3 { return false }
            case .hd:  if rank != 2 { return false }
            }
            guard !k.isEmpty else { return true }
            return it.title.lowercased().contains(k) || it.fileName.lowercased().contains(k)
        }
    }

    private var uhdCount: Int { all.filter { SophiaVault.qualityRank($0) == 3 }.count }
    private var hdCount: Int { all.filter { SophiaVault.qualityRank($0) == 2 }.count }

    private let columns = [GridItem(.adaptive(minimum: 236, maximum: 340), spacing: 14)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header
                filterBar
                if shown.isEmpty {
                    emptyBlock
                } else {
                    LazyVGrid(columns: columns, spacing: 16) {
                        ForEach(shown) { it in
                            card(it)
                        }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 40)
        }
        .scrollDismissesKeyboard(.immediately)
        .task { rebuild() }
        .onChange(of: store.items.count) { _ in rebuild() }
        .fullScreenCover(item: $playFile) { file in
            CloudPlayerScreen(file: file)
        }
    }

    private func rebuild() {
        // 主片库把「同一部片的 4K / 1080 / 中字」合成了一条，专题这边看不到被合并掉的版本，
        // 也就挑不出最高画质。这里拿摊开后的全量版本再交给 SophiaVault 去重。
        let flat = CloudLibrary.shared.explodedVideoItems()
        let pool = flat.isEmpty ? store.items : flat
        let list = SophiaVault.pickCached(from: pool)
        all = list
        loading = list.isEmpty && store.items.isEmpty
    }

    // MARK: - 头

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("Sophia Locke")
                    .font(.system(size: 22, weight: .bold))
                    .foregroundColor(Theme.text)
                Text("你 115 里的片 · 走 115 直链")
                    .font(.system(size: 11.5))
                    .foregroundColor(Theme.gold.opacity(0.9))
            }

            Text("这一格只收你 115 网盘里她本人的片：4K 与 1080P，同片多版本只留画质最高那一份，"
                 + "720P 以下的低画质已经剔掉。点开直接走 115 播放，不经过任何原站页面。")
                .font(.system(size: 12))
                .foregroundColor(Theme.dim)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                stat("\(all.count)", "部")
                stat("\(uhdCount)", "部 4K")
                stat("\(hdCount)", "部 1080P")
                if loading {
                    Text("正在读 115 片库…")
                        .font(.system(size: 11))
                        .foregroundColor(Theme.dim.opacity(0.8))
                }
            }
            .padding(.top, 2)
        }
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
        VStack(alignment: .leading, spacing: 9) {
            // 搜索框单独占一整行、给足高度：用户要的是「搜索区要大」——
            // 以后她新片进来，直接搜片名/番号就能找到，不用在几百张卡里翻。
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(Theme.dim)
                TextField("搜她的片：片名 / 关键词", text: $keyword)
                    .font(.system(size: 14))
                    .foregroundColor(Theme.text)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                if !keyword.isEmpty {
                    Button { keyword = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundColor(Theme.dim)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Theme.card))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous)
                .stroke(Theme.gold.opacity(keyword.isEmpty ? 0.10 : 0.45), lineWidth: 1))

            HStack(spacing: 8) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Filter.allCases) { f in
                            let on = filter == f
                            Button {
                                filter = f
                            } label: {
                                Text(f.title)
                                    .font(.system(size: 12.5, weight: on ? .semibold : .regular))
                                    .foregroundColor(on ? .black : Theme.dim)
                                    .padding(.horizontal, 13)
                                    .padding(.vertical, 7)
                                    .background(on ? Theme.gold : Theme.card)
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                if !keyword.isEmpty {
                    Text("\(shown.count) 部命中")
                        .font(.system(size: 11.5))
                        .foregroundColor(Theme.gold.opacity(0.9))
                        .fixedSize()
                }
            }
        }
    }

    private var emptyBlock: some View {
        VStack(spacing: 10) {
            Image(systemName: "line.3.horizontal.decrease.circle")
                .font(.system(size: 26, weight: .ultraLight))
                .foregroundColor(Theme.dim.opacity(0.5))
            Text(emptyText)
                .font(.system(size: 12))
                .foregroundColor(Theme.dim)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                filter = .all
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
        .padding(.vertical, 50)
    }

    private var emptyText: String {
        if !keyword.isEmpty { return "搜不到这个关键词，换个写法试试。" }
        if store.items.isEmpty {
            return "还没读到 115 片库。\n去「115 库」点一次同步，扫到她那些片就会自动出现在这里。"
        }
        return "115 里没扫到她的片。\n片名里带 Sophia Locke / 索菲亚 的都会认；扫完还是空的，就去「115 库」再同步一次。"
    }

    // MARK: - 卡片

    private func card(_ it: VideoItem) -> some View {
        let rank = SophiaVault.qualityRank(it)
        return Button {
            playFile = CloudFile(pickcode: it.id,
                                 name: it.title,
                                 size: SophiaVault.sizeBytes(it),
                                 isVideo: true)
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                ZStack(alignment: .topLeading) {
                    Color.black
                        .aspectRatio(16.0 / 9.0, contentMode: .fit)
                        .overlay {
                            CoverImage(url: coverURL(it), corner: 12,
                                       fallback: it.title,
                                       // 地址有、图却下不下来（图床没有 / 返一段网页）：
                                       // 以前这种卡就永远是那块黑底 + 片名，因为地址不是 nil，
                                       // 谁也看不出它其实失败了。现在回来补一轮：先让封面库再找一次别的源，
                                       // 顺带排一次截帧。只回一次，不会跟着重绘反复触发。
                                       onPrimaryFail: {
                                           CoverStore.shared.claim(it, force: true)
                                           if needsFrame(it) { frames.request(it.id) }
                                       },
                                       maxPixel: 760, tallFit: true)
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                    Text(SophiaVault.qualityText(rank, it))
                        .font(.system(size: 9.5, weight: .heavy))
                        .foregroundColor(rank == 3 ? .black : Theme.text)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(rank == 3 ? Theme.gold : Color.black.opacity(0.62))
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                        .padding(7)

                    VStack {
                        Spacer()
                        HStack(spacing: 5) {
                            Image(systemName: "play.circle.fill")
                                .font(.system(size: 11))
                                .foregroundColor(Theme.gold.opacity(0.9))
                            Text("115 直链")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundColor(.white.opacity(0.9))
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 8)
                        .padding(.bottom, 7)
                    }
                }

                Text(it.title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(Theme.text)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .padding(.top, 7)

                HStack(spacing: 6) {
                    if !it.date.isEmpty {
                        Text(it.date)
                            .font(.system(size: 10.5))
                            .foregroundColor(Theme.dim)
                    }
                    Spacer(minLength: 0)
                    if SophiaVault.sizeBytes(it) > 0 {
                        Text(SophiaVault.sizeText(it))
                            .font(.system(size: 10.5))
                            .foregroundColor(Theme.dim.opacity(0.8))
                    }
                }
                .padding(.top, 2)
            }
        }
        .buttonStyle(.plain)
        .onAppear {
            // 厂商图拿不到的，用视频自己的画面补一张（后台截帧，一次两张）。
            //
            // 以前这里是 `coverURL(it) == nil` 才去截帧 —— 可占位卡也是「有地址」，
            // 一旦画了那张暗金占位卡，这行就永远为假，截帧再也不会发生，
            // 于是那一格就长期停在占位上（用户看就是「封面不显示」）。
            // 现在按「有没有真封面」判：占位卡照样去截，截到就自动顶掉。
            if needsFrame(it) { frames.request(it.id) }
        }
    }

    /// 还缺一张自己的画面吗？（本地已有截帧 / 已经有真封面都不缺）
    private func needsFrame(_ it: VideoItem) -> Bool {
        if CloudFrameCover.existing(it.id) != nil { return false }
        return !CoverStore.shared.hasRealCover(it)
    }

    /// 卡片封面：站上有官图就用官图；没有就用本地截好的那一帧（视频画面）。
    private func coverURL(_ it: VideoItem) -> URL? {
        if let u = store.coverURL(for: it, thumb: true) { return u }
        if let p = SophiaVault.existingFrame(for: it.id) { return URL(fileURLWithPath: p) }
        return nil
    }
}
