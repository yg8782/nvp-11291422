import SwiftUI
import UIKit

/// 磁力库：片单库每天抓的那批「无码高清」帖子，在客户端里按天摆开。
///
/// 这一页是拿来「看见片长什么样 + 一键拿磁力」的，所以：
/// 卡片带封面、按天分组、页头直接写今天新增几条；
/// 点开一条是详情（大图 + 预览拼图 + 字段表 + 磁力复制 / 直接丢 115 离线）。
struct MagnetLibraryView: View {
    @ObservedObject private var lib = MagnetLibrary.shared
    @Environment(\.dismiss) private var dismiss
    /// 嵌在主页里当第一格（原来「最新上架」那一整片的位置）。
    /// 这样它不再是弹出的独立页：不要右上角那颗 ×，标题压小一点，
    /// 顶上也不会跟主页顶栏重复一层。
    var embedded: Bool = false

    @State private var query = ""
    @State private var region = "all"
    @State private var studio = ""
    @State private var dayLimit = 24
    @State private var active: MagnetItem?
    /// 封面档位：0 自动 / 2 大图两列 / 3 三列。老 iPad 上默认自动就是三列，
    /// 想要封面再大就点顶栏那颗，切到两列。
    @AppStorage("nv.magnet.cols") private var colsPref = 0

    var body: some View {
        GeometryReader { geo in
            let cols = MagnetLibraryView.columnCount(geo.size.width, pref: colsPref)
            let cardW = MagnetLibraryView.cardWidth(geo.size.width, cols: cols)
            let imgH = cardW / 1.5

            ZStack {
                Theme.bg.ignoresSafeArea()

                VStack(spacing: 0) {
                    MLHeadBar(lib: lib, colsPref: $colsPref, embedded: embedded) { dismiss() }
                    MLFilterBar(query: $query, region: $region, studio: $studio,
                                studios: lib.topStudios())
                    content(cols: cols, imgH: imgH)
                }
            }
        }
        .preferredColorScheme(.dark)
        .sheet(item: $active) { item in
            MagnetDetailView(item: item)
        }
        .task { await lib.start() }
    }

    // MARK: - 内容

    @ViewBuilder
    private func content(cols: Int, imgH: CGFloat) -> some View {
        if lib.items.isEmpty {
            MLEmptyView(loading: lib.loading, note: lib.note) {
                await lib.reload()
            }
        } else if filtered.isEmpty {
            MLEmptyView(loading: false, note: "这个条件下没有片，换个词或把筛选清掉。", retry: nil)
        } else if isFiltering {
            ScrollView {
                LazyVGrid(columns: grid(cols), spacing: 12) {
                    ForEach(filtered) { item in
                        card(item, imgH: imgH)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
        } else {
            dayList(cols: cols, imgH: imgH)
        }
    }

    private func dayList(cols: Int, imgH: CGFloat) -> some View {
        ScrollView {
            LazyVStack(spacing: 18, pinnedViews: []) {
                ForEach(shownDays) { day in
                    MLDayBlock(day: day, cols: cols, imgH: imgH,
                               onOpen: { active = $0 })
                }
                if shownDays.count < lib.days.count {
                    loadMore
                }
                MLFootNote(note: lib.note)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
    }

    private func card(_ item: MagnetItem, imgH: CGFloat) -> some View {
        MLCard(item: item, imgH: imgH) { active = item }
    }

    private var loadMore: some View {
        Button {
            dayLimit += 24
        } label: {
            Text("再往前翻 24 天")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(Theme.gold)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(RoundedRectangle(cornerRadius: 10)
                    .stroke(Theme.gold.opacity(0.35), lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    // MARK: - 数据切片

    private var isFiltering: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !studio.isEmpty || region != "all"
    }

    private var filtered: [MagnetItem] {
        let kw = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lib.items.filter { it in
            if region != "all" && it.region != region { return false }
            if !studio.isEmpty && it.studio != studio { return false }
            if kw.isEmpty { return true }
            if it.cardTitle.lowercased().contains(kw) { return true }
            if it.num.lowercased().contains(kw) { return true }
            if it.studio.lowercased().contains(kw) { return true }
            if it.actress.lowercased().contains(kw) { return true }
            return it.magnet.lowercased().contains(kw)
        }
    }

    private var shownDays: [MagnetDay] {
        Array(lib.days.prefix(max(1, dayLimit)))
    }

    private func grid(_ cols: Int) -> [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 12), count: max(1, cols))
    }

    // MARK: - 尺寸

    /// 列数。默认按屏宽给「大封面」：iPad 一律三列，手机上两列。
    /// 以前是五列，一屏全小图，封面根本看不清——这一版按「看得清」优先。
    static func columnCount(_ width: CGFloat, pref: Int = 0) -> Int {
        if pref >= 2 { return pref }
        if width >= 1200 { return 4 }
        if width >= 700 { return 3 }
        return 2
    }

    static func cardWidth(_ width: CGFloat, cols: Int) -> CGFloat {
        let pad: CGFloat = 32
        let gap = CGFloat(max(0, cols - 1)) * 12
        return max(120, (width - pad - gap) / CGFloat(max(1, cols)))
    }
}

// MARK: - 顶部

private struct MLHeadBar: View {
    @ObservedObject var lib: MagnetLibrary
    @Binding var colsPref: Int
    /// 嵌在主页里：不显示右上角 ×，标题小一号、上下留白收一点
    var embedded: Bool = false
    var onClose: () -> Void

    private var colsLabel: String {
        switch colsPref {
        case 2: return "大图"
        case 3: return "三列"
        default: return "自动"
        }
    }

    private func cycleCols() {
        switch colsPref {
        case 0: colsPref = 2      // 自动 → 大图（两列）
        case 2: colsPref = 3      // 大图 → 三列
        default: colsPref = 0     // 三列 → 回到自动
        }
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Image(systemName: "link")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(Theme.gold)
                    Text("磁力库")
                        .font(.system(size: embedded ? 17 : 21, weight: .black))
                        .foregroundColor(Theme.text)
                }
                Text("无码高清 · 每天抓一次 · 共 \(lib.items.count) 条 / \(lib.dayCount) 天")
                    .font(.system(size: 10.5))
                    .foregroundColor(Theme.dim)
            }

            Spacer(minLength: 6)

            if lib.latestCount > 0 {
                VStack(spacing: 1) {
                    Text("\(lib.latestCount) 条")
                        .font(.system(size: 15, weight: .heavy))
                        .foregroundColor(Theme.gold)
                    Text("\(MagnetLibraryView.dayLabel(lib.latestDay)) 新增")
                        .font(.system(size: 9))
                        .foregroundColor(Theme.dim)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Capsule().fill(Theme.gold.opacity(0.12)))
                .overlay(Capsule().stroke(Theme.gold.opacity(0.35), lineWidth: 1))
            }

            Button(action: cycleCols) {
                HStack(spacing: 3) {
                    Image(systemName: "rectangle.grid.2x2")
                        .font(.system(size: 12, weight: .semibold))
                    Text(colsLabel)
                        .font(.system(size: 10, weight: .semibold))
                }
                .foregroundColor(colsPref == 0 ? Theme.dim : Theme.gold)
                .padding(.horizontal, 9)
                .frame(height: 34)
                .background(Capsule().fill(Color.white.opacity(0.06)))
            }
            .buttonStyle(.plain)

            Button {
                Task { await lib.reload() }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(lib.loading ? Theme.dim.opacity(0.5) : Theme.gold)
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(Color.white.opacity(0.06)))
            }
            .buttonStyle(.plain)
            .disabled(lib.loading)

            if !embedded {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(Theme.dim)
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(Color.white.opacity(0.06)))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, embedded ? 6 : 14)
        .padding(.bottom, 8)
    }
}

// MARK: - 筛选

private struct MLFilterBar: View {
    @Binding var query: String
    @Binding var region: String
    @Binding var studio: String
    var studios: [MagnetStudio]

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(Theme.dim)
                    TextField("番号 / 片名 / 女优 / 厂牌", text: $query)
                        .font(.system(size: 13))
                        .foregroundColor(Theme.text)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                    if !query.isEmpty {
                        Button {
                            query = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 13))
                                .foregroundColor(Theme.dim)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 9).fill(Color.white.opacity(0.06)))

                regionChip("全部", "all")
                regionChip("欧美", "west")
                regionChip("日本", "jp")
            }
            .padding(.horizontal, 16)

            if !studios.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 7) {
                        ForEach(studios) { s in
                            studioChip(s.name, s.count)
                        }
                    }
                    .padding(.horizontal, 16)
                }
            }

            Rectangle()
                .fill(Color.white.opacity(0.07))
                .frame(height: 1)
        }
        .padding(.bottom, 2)
    }

    private func regionChip(_ title: String, _ value: String) -> some View {
        Button {
            region = value
        } label: {
            Text(title)
                .font(.system(size: 12, weight: region == value ? .bold : .regular))
                .foregroundColor(region == value ? .black : Theme.dim)
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background(
                    Capsule().fill(region == value ? Theme.gold : Color.white.opacity(0.06))
                )
        }
        .buttonStyle(.plain)
    }

    private func studioChip(_ name: String, _ count: Int) -> some View {
        let on = studio == name
        return Button {
            studio = on ? "" : name
        } label: {
            HStack(spacing: 4) {
                Text(name)
                    .font(.system(size: 11, weight: on ? .bold : .regular))
                Text("\(count)")
                    .font(.system(size: 9))
                    .opacity(0.65)
            }
            .foregroundColor(on ? Theme.gold : Theme.dim)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Capsule().fill(on ? Theme.gold.opacity(0.15) : Color.white.opacity(0.05)))
            .overlay(Capsule().stroke(on ? Theme.gold.opacity(0.5) : Color.clear, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 按天

private struct MLDayBlock: View {
    let day: MagnetDay
    let cols: Int
    let imgH: CGFloat
    var onOpen: (MagnetItem) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Text(MagnetLibraryView.dayLabel(day.id))
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(Theme.text)
                Text(MagnetLibraryView.weekdayLabel(day.id))
                    .font(.system(size: 10.5))
                    .foregroundColor(Theme.dim)
                Spacer(minLength: 4)
                Text("新增 \(day.count) 条")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(Theme.gold)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Theme.gold.opacity(0.12)))
            }

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: max(1, cols)),
                      spacing: 12) {
                ForEach(day.items) { item in
                    MLCard(item: item, imgH: imgH) { onOpen(item) }
                }
            }
        }
    }
}

// MARK: - 卡片

struct MLCard: View {
    let item: MagnetItem
    let imgH: CGFloat
    var onOpen: () -> Void

    @State private var copied = false

    var body: some View {
        VStack(spacing: 0) {
            cover
            info
        }
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 10)
            .stroke(Color.white.opacity(0.07), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
        .onTapGesture { onOpen() }
    }

    private var cover: some View {
        ZStack(alignment: .topLeading) {
            MLRemoteImage(url: item.coverURL, maxPixel: 800, fill: true)

            LinearGradient(colors: [.black.opacity(0.45), .clear, .black.opacity(0.25)],
                           startPoint: .top, endPoint: .bottom)

            HStack(spacing: 5) {
                if !item.num.isEmpty {
                    Text(item.num)
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundColor(Theme.gold)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 4).fill(.black.opacity(0.62)))
                }
                Spacer(minLength: 0)
                Button {
                    UIPasteboard.general.string = item.magnet
                    copied = true
                    ToastHub.shared.show("磁力已复制，丢进 115 离线就行")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { copied = false }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(copied ? .black : .white)
                        .padding(5)
                        .background(Circle().fill(copied ? Theme.gold : Color.black.opacity(0.55)))
                }
                .buttonStyle(.plain)
            }
            .padding(6)
        }
        .frame(height: imgH)
        .clipped()
    }

    private var info: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(item.cardTitle)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundColor(Theme.text)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                Text(item.size)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(Theme.gold.opacity(0.9))
                Text(item.dayText)
                    .font(.system(size: 10))
                    .foregroundColor(Theme.dim)
                Spacer(minLength: 0)
                Text(item.shortHash)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(Theme.dim.opacity(0.7))
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 8)
        .frame(height: 62, alignment: .top)
    }
}

// MARK: - 通用件

/// 磁力库自己的取图件：走 ImageStore（内存 + 磁盘两级缓存，限并发）
struct MLRemoteImage: View {
    let url: URL?
    var maxPixel: Int = 900
    var fill: Bool = false

    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            Rectangle().fill(Color(white: 0.11))
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: fill ? .fill : .fit)
            } else if failed {
                Image(systemName: "photo")
                    .font(.system(size: 18))
                    .foregroundColor(Theme.dim.opacity(0.4))
            } else {
                ProgressView().scaleEffect(0.7).tint(Theme.gold.opacity(0.7))
            }
        }
        .clipped()
        .task(id: url?.absoluteString ?? "") {
            await load()
        }
    }

    @MainActor
    private func load() async {
        guard let url else { failed = true; return }
        // 4.329/378：这里以前是 `cached` —— 主线程同步读盘 + 解码，一张 8~30ms。
        // 首屏六百张卡挨个走一遍，就是十几秒点不动。「进去就卡死」就是它。
        // 现在主线程只查内存，盘上那份由 image() 在后台读。
        if let hit = ImageStore.shared.cachedMemory(url, maxPixel: maxPixel) {
            image = hit
            return
        }
        image = nil
        failed = false
        let got = await ImageStore.shared.image(url: url, maxPixel: maxPixel)
        image = got
        failed = (got == nil)
    }
}

private struct MLEmptyView: View {
    let loading: Bool
    let note: String
    var retry: (() async -> Void)?

    var body: some View {
        VStack(spacing: 12) {
            Spacer()
            if loading {
                ProgressView().tint(Theme.gold)
                Text("正在取片单…").font(.system(size: 12)).foregroundColor(Theme.dim)
            } else {
                Image(systemName: "link")
                    .font(.system(size: 30))
                    .foregroundColor(Theme.gold.opacity(0.5))
                Text(note.isEmpty ? "片单还没过来" : note)
                    .font(.system(size: 12))
                    .foregroundColor(Theme.dim)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 30)
                if let retry {
                    Button {
                        Task { await retry() }
                    } label: {
                        Text("重试")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.black)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 8)
                            .background(Capsule().fill(Theme.gold))
                    }
                    .buttonStyle(.plain)
                }
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct MLFootNote: View {
    let note: String

    var body: some View {
        VStack(spacing: 6) {
            if !note.isEmpty {
                Text(note)
                    .font(.system(size: 11))
                    .foregroundColor(Theme.dim.opacity(0.8))
            }
            Text("片单由后台每天抓取；要更新跟我说一声「更新磁力库」。")
                .font(.system(size: 10.5))
                .foregroundColor(Theme.dim.opacity(0.6))
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 6)
    }
}

extension MagnetLibraryView {
    /// 2026-11-24 → 11月24日
    static func dayLabel(_ day: String) -> String {
        let parts = day.split(separator: "-")
        guard parts.count == 3, let m = Int(parts[1]), let d = Int(parts[2]) else { return day }
        return "\(m)月\(d)日"
    }

    static func weekdayLabel(_ day: String) -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd"
        fmt.locale = Locale(identifier: "zh_CN")
        guard let d = fmt.date(from: day) else { return "" }
        let names = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]
        let idx = Calendar(identifier: .gregorian).component(.weekday, from: d) - 1
        guard idx >= 0, idx < names.count else { return "" }
        return names[idx]
    }
}
