import SwiftUI

struct DetailView: View {
    let item: VideoItem
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    /// 没封面的在这儿补，补到就换上新图
    @ObservedObject private var covers = CoverStore.shared

    @State private var playItem: VideoItem?
    /// 这部在 115 库里的所有版本。只算一次，别每帧去遍历全库。
    @State private var versions: [(id: String, title: String, res: String, cn: Bool, current: Bool)] = []
    /// 顶部那层模糊背景晚一拍再挂。它要整块做高斯模糊 + 8 倍放大铺回去，
    /// 首帧就和标题、按钮挤在一起算，老 iPad 上容易卡在那一帧。
    /// 先让文字和按钮落位，再把虚化底淡进来，看着一样，但首帧轻得多。
    @State private var bgReady = false
    /// 「在 115 里删除」的确认框
    @State private var showCloudDelete = false

    private var coverURL: URL? {
        _ = covers.rev
        return store.coverURL(for: item)
    }

    private var record: WatchRecord? { store.record(for: item) }

    /// 官网横图（FANZA / DMM 的 800×538）：详情页这格也按官网原规格摆，不裁。
    /// 用户要的是「封面和官网一致，规格也一致」，详情页是同一张图，不能这里又裁一刀。
    private var wideOfficialCover: Bool {
        (item.officialCoverRatio ?? 0) > 1.2
    }

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            backdrop

            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    topBar
                    mainInfo
                    actionRow
                    versionRow
                    if let record, record.progress > 0.01 {
                        resumeRow(record)
                    }
                    metaGrid
                    tagCloud
                }
                .padding(.horizontal, 28)
                .padding(.bottom, 40)
            }
        }
        .preferredColorScheme(.dark)
        .task(id: item.id) {
            NVTrace.mark("detail-open", item.displayTitle)
            loadVersions()
            if coverURL == nil { CoverStore.shared.claim(item) }
        }
        .task {
            if !bgReady {
                try? await Task.sleep(nanoseconds: 180_000_000)
                bgReady = true
            }
        }
        .alert("在 115 里删掉这部？", isPresented: $showCloudDelete) {
            Button("删掉", role: .destructive) {
                Task { @MainActor in
                    ToastHub.shared.show("正在删…")
                    let msg = await CloudLibrary.shared.deleteInCloud(id: item.id)
                    ToastHub.shared.show(msg)
                    if msg.hasPrefix("已删掉") {
                        store.refreshCloud()
                        dismiss()
                    }
                }
            }
            Button("算了", role: .cancel) {}
        } message: {
            Text("会把这个文件从 115 里删掉（进回收站，30 天内能恢复）。")
        }
        .fullScreenCover(item: $playItem) { target in
            // 起播走两段式：转场那一帧只铺黑底，落定之后才建播放页。
            // 11-24 两次异常退出都断在「点播放 → 播放页露面」这一段，
            // 见 PlayerLaunch 里的说明。
            PlayerLaunch(item: target)
                .environmentObject(store)
        }
    }

    private var backdrop: some View {
        VStack {
            ZStack {
                // 以前这里是「整块 1366×340 直接 blur(radius: 42)」。
                // 高斯模糊的代价跟面积×半径成正比，A10X 上这一下就是几十毫秒的
                // 全屏 GPU 运算，点进详情会明显顿一下。
                // 现在按 1/8 大小模糊完再放大 8 倍铺回去 —— 反正最后都是虚的，
                // 看着一模一样，开销只剩 1/64。
                if bgReady {
                    CoverImage(url: coverURL, corner: 0, fallback: item.displayTitle,
                               onPrimaryFail: { CoverStore.shared.claim(item) },
                               maxPixel: 200)
                        .frame(height: 44)
                        .blur(radius: 5)
                        .scaleEffect(8.0)
                        .frame(height: 340)
                        .clipped()
                        .opacity(0.42)
                        .transition(.opacity)
                }
                LinearGradient(colors: [.black.opacity(0.15), Theme.bg],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: 340)
            }
            Spacer()
        }
        .ignoresSafeArea()
    }

    private var topBar: some View {
        HStack {
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(Theme.text)
                    .frame(width: 40, height: 40)
                    .background(Circle().fill(Color.white.opacity(0.1)))
            }
            .buttonStyle(.plain)
            Spacer()
            Button {
                store.toggleFavorite(item)
            } label: {
                Image(systemName: store.isFavorite(item) ? "heart.fill" : "heart")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(store.isFavorite(item) ? Theme.gold : Theme.text)
                    .frame(width: 40, height: 40)
                    .background(Circle().fill(Color.white.opacity(0.1)))
            }
            .buttonStyle(.plain)
        }
        .padding(.top, 12)
    }

    private var mainInfo: some View {
        HStack(alignment: .top, spacing: 22) {
            CoverImage(url: coverURL, corner: 14, fallback: item.displayTitle,
                       onPrimaryFail: { CoverStore.shared.claim(item) },
                       fitWhole: wideOfficialCover)
                .frame(width: wideOfficialCover ? 300 : 210,
                       height: wideOfficialCover ? (300 / CoverStore.officialWideAspect) : 315)
                .shadow(color: .black.opacity(0.7), radius: 26, x: 0, y: 14)
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(LinearGradient(colors: [Theme.gold.opacity(0.35),
                                                        Color.white.opacity(0.06)],
                                               startPoint: .topLeading, endPoint: .bottomTrailing),
                                lineWidth: 1.1)
                )

            VStack(alignment: .leading, spacing: 12) {
                Text(item.titleWithoutCode.isEmpty ? item.displayTitle : item.titleWithoutCode)
                    .font(.system(size: 26, weight: .heavy))
                    .foregroundColor(Theme.text)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 10) {
                    if !item.code.isEmpty {
                        Text(item.code)
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(Theme.gold)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.gold.opacity(0.15)))
                    }
                    if !item.label.isEmpty {
                        Text(item.label)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(Theme.dim)
                    }
                    if !item.date.isEmpty {
                        Text(item.date)
                            .font(.system(size: 13))
                            .foregroundColor(Theme.dim.opacity(0.8))
                    }
                }

                HStack(spacing: 8) {
                    if item.isNativePlayable {
                        TagChip(text: "原生播放", hot: true)
                    } else if item.source == "115" {
                        TagChip(text: "115 直连", hot: true)
                    } else if item.isEmbedOnly {
                        TagChip(text: "外站源")
                    }
                    if let r = item.resolutionBadge { TagChip(text: r) }
                    if item.hasChineseSubtitle { TagChip(text: "中文字幕") }
                }
                .padding(.top, 2)

                Text(playerHint)
                    .font(.system(size: 13))
                    .foregroundColor(Theme.dim.opacity(0.9))
                    .padding(.top, 4)
            }
            Spacer(minLength: 0)
        }
    }

    private var playerHint: String {
        if item.isNativePlayable {
            return "libmpv 原生解码，4K / 1080P 直吃，硬解走 VideoToolbox。"
        }
        if item.source == "115" {
            return Cloud115.shared.isLoggedIn
                ? "直接在 115 里取流，libmpv 原生解码，点开就播。"
                : "这部在 115 网盘里，去「115 库」登录一次，回来点开就能播。"
        }
        return "这部暂时只有外站播放页，会在客户端内嵌打开。"
    }

    private var actionRow: some View {
        HStack(spacing: 12) {
            Button {
                startPlay(item)
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 15, weight: .bold))
                    Text(record.map { $0.progress > 0.01 ? "继续播放" : "开始播放" } ?? "开始播放")
                        .font(.system(size: 16, weight: .bold))
                }
                .foregroundColor(.black)
                .padding(.horizontal, 30)
                .padding(.vertical, 13)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.gold)
                )
            }
            .buttonStyle(.plain)

            Button {
                store.toggleFavorite(item)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: store.isFavorite(item) ? "heart.fill" : "heart")
                    Text(store.isFavorite(item) ? "已收藏" : "收藏")
                }
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(Theme.text)
                .padding(.horizontal, 22)
                .padding(.vertical, 13)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.white.opacity(0.08))
                )
            }
            .buttonStyle(.plain)

            // 115 的片才给：直接在这儿把网盘里那份删掉（进回收站，能恢复）。
            // 用户要的就是「不喜欢的新片，在它所在的文件夹里就能删」，
            // 不用再跑去 115 App 里翻目录。
            if item.source == "115" {
                Button {
                    showCloudDelete = true
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "trash")
                        Text("删除")
                    }
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(Color(red: 0.98, green: 0.45, blue: 0.42))
                    .padding(.horizontal, 20)
                    .padding(.vertical, 13)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.white.opacity(0.06))
                    )
                }
                .buttonStyle(.plain)
            }

            Spacer()
        }
    }

    /// 这一条在 115 库里一共有几个版本（原版 / 中字版 / 不同画质）。
    /// 只有 115 条目才有；站上或外站源条目这里是空。
    private func loadVersions() {
        versions = item.source == "115" ? CloudLibrary.shared.versions(of: item.id) : []
    }

    private var versionRow: some View {
        Group {
            if versions.count > 1 {
                HStack(spacing: 10) {
                    Menu {
                        ForEach(versions, id: \.id) { v in
                            Button {
                                if let target = CloudLibrary.shared.item(forVersionID: v.id, base: item) {
                                    playItem = target
                                }
                            } label: {
                                Text("\(v.cn ? "中字" : "无中字") · \(v.res.isEmpty ? "原画质" : v.res)\(v.current ? "（当前）" : "")")
                            }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Text(currentVersionText)
                                .font(.system(size: 13, weight: .bold))
                                .foregroundColor(Theme.gold)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundColor(Theme.gold.opacity(0.75))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Capsule().fill(Theme.gold.opacity(0.13)))
                    }
                    Text("网盘里这部存了 \(versions.count) 份，默认播中字那份，点这里换")
                        .font(.system(size: 12))
                        .foregroundColor(Theme.dim.opacity(0.8))
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 2)
            }
        }
    }

    private var currentVersionText: String {
        guard let v = versions.first(where: { $0.current }) else { return "当前版本" }
        return "\(v.cn ? "中字" : "无中字") · \(v.res.isEmpty ? "原画质" : v.res)"
    }

    /// 点播放时定播哪一份：
    /// 115 条目在库里已经按「中字优先」挑好了；站上 / 外站源的条目，
    /// 只要 115 里有同一部的中字版，就换成那个中字版播。
    private func startPlay(_ base: VideoItem) {
        // 播放器起来比详情页吃内存得多：先把封面位图全放掉，别让它在后面抢
        NVTrace.mark("play-tap", base.displayTitle)
        ImageStore.shared.trimMemory()
        if base.source != "115",
           CloudLibrary.preferCN,
           let twin = CloudLibrary.shared.cnTwin(for: base),
           let target = CloudLibrary.shared.makeItem(twin) {
            playItem = target
            return
        }
        playItem = base
    }

    private func resumeRow(_ record: WatchRecord) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("看到 \(timeText(record.position)) / \(timeText(record.duration))")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(Theme.dim)
                Spacer()
                Text("\(Int(record.progress * 100))%")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(Theme.gold)
            }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.1))
                    Capsule().fill(Theme.gold).frame(width: max(0, g.size.width * record.progress))
                }
            }
            .frame(height: 4)
        }
        .padding(.vertical, 2)
    }

    private var metaGrid: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("信息")
                .font(.system(size: 14, weight: .bold))
                .foregroundColor(Theme.dim)
            HStack(spacing: 26) {
                metaItem("来源", item.sourceValue)
                metaItem("画质", item.res.isEmpty ? "—" : item.res)
                metaItem("时长", item.durationText.isEmpty ? "—" : item.durationText)
                metaItem("上架", item.date.isEmpty ? "—" : item.date)
                Spacer()
            }
        }
    }

    private func metaItem(_ k: String, _ v: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(k).font(.system(size: 11)).foregroundColor(Theme.dim.opacity(0.7))
            Text(v).font(.system(size: 14, weight: .semibold)).foregroundColor(Theme.text)
        }
    }

    private var tagCloud: some View {
        Group {
            if !item.tags.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("标签")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundColor(Theme.dim)
                    FlowTags(tags: item.tags)
                }
            }
        }
    }

    private func timeText(_ s: Double) -> String {
        let total = Int(s.rounded())
        let h = total / 3600, m = (total % 3600) / 60, sec = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%02d:%02d", m, sec)
    }
}

/// 简单流式标签布局
struct FlowTags: View {
    let tags: [String]

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 74, maximum: 220), spacing: 8)],
                  alignment: .leading, spacing: 8) {
            ForEach(tags, id: \.self) { t in
                Text(t)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(Theme.dim)
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.06))
                    )
            }
        }
    }
}

extension VideoItem {
    var sourceValue: String {
        switch source {
        case "wuma":     return "无码破解"
        case "jdbbase":  return "站内破解库"
        case "uhd4k":    return "4K 原档"
        case "ltx":      return "LTX"
        case "ph":       return "欧美大厂"
        default:         return source.isEmpty ? "—" : source
        }
    }
}
