import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 本地库面板。
///
/// 三件事，按你要的顺序：
///   1. 占了多少 G、设备还剩多少 G、按现在这个平均体积还能再存多少部
///   2. 按番号（没番号的按片名人名）跟片墙对一遍：谁在、谁缺、缺多少
///   3. 「只留本地」开关：打开之后一条联网请求都不发
///
/// 这一页是纯本地计算的，跟「只留本地」模式无关——开着也能进、也能算。
struct LocalVaultView: View {

    @EnvironmentObject var store: AppStore
    @ObservedObject private var vault = LocalVault.shared
    @ObservedObject private var mode = LocalOnlyMode.shared
    @ObservedObject private var library = LocalLibrary.shared
    @ObservedObject private var cleaner = StorageCleaner.shared

    private enum Tab: String, CaseIterable {
        case stored, missing
        var title: String {
            switch self {
            case .stored:  return "本地已存"
            case .missing: return "片墙有 · 本地没有"
            }
        }
    }

    @State private var tab: Tab = .stored
    @State private var largestFirst = true
    @State private var importing = false
    /// 导入进度 0...1，-1 表示还没开始（按钮上显示「导入中…」而不显示百分比）
    @State private var importPct: Double = -1
    @State private var pendingDelete: VideoItem?
    @State private var opened: VideoItem?
    @State private var compareRan = false
    /// 批量删：勾选模式 / 勾中了哪些 / 确认弹窗
    @State private var selecting = false
    @State private var picked = Set<String>()
    @State private var pendingBulk = false
    /// 清理面板
    @State private var showCleaner = false
    /// 本地列表一次显示多少条（几百部时别一次全建）
    @State private var listCap = 200

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                statRow
                capacityBar
                cleanCard
                modeCard
                tabBar
                listBlock
                footerBlock
            }
            .padding(.horizontal, 22)
            .padding(.top, 14)
            .padding(.bottom, 40)
        }
        .background(Theme.bg)
        .safeAreaInset(edge: .bottom) {
            if selecting && tab == .stored { bulkBar }
        }
        .onAppear {
            runCompare()
            cleaner.scan()
        }
        .onChange(of: library.items) { _ in runCompare() }
        .sheet(item: $opened) { item in
            DetailView(item: item).environmentObject(store)
        }
        .confirmationDialog("删掉这一部？",
                            isPresented: Binding(get: { pendingDelete != nil },
                                                 set: { if !$0 { pendingDelete = nil } }),
                            presenting: pendingDelete) { item in
            Button("从本地删除", role: .destructive) {
                LocalLibrary.shared.delete(item)
                pendingDelete = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    store.refreshLocal()
                    runCompare()
                }
            }
            Button("留着", role: .cancel) { pendingDelete = nil }
        } message: { item in
            Text("删的是 iPad 上这份文件，115 / 片墙那边不动。\n\(item.displayTitle)")
        }
        .confirmationDialog("删掉选中的 \(pickedItems.count) 部？",
                            isPresented: $pendingBulk,
                            titleVisibility: .visible) {
            Button("删掉，腾出 \(LocalVault.sizeText(pickedBytes))", role: .destructive) {
                deletePicked()
            }
            Button("先不删", role: .cancel) {}
        } message: {
            Text("删的是 iPad 上这几个文件，删了找不回来；115 / 片墙那边不动。\n一共 \(pickedItems.count) 部 · \(LocalVault.sizeText(pickedBytes))。")
        }
    }

    // MARK: - 批量删

    private var pickedItems: [VideoItem] {
        library.items.filter { picked.contains($0.id) }
    }

    private var pickedBytes: Int {
        pickedItems.reduce(0) { $0 + $1.sizeBytes }
    }

    /// 能删的（在 App 自己目录里的）；「用夜匣打开」那种外部文件删不了，单独报出来
    private var pickedDeletable: [VideoItem] {
        pickedItems.filter { library.isInsideApp($0) }
    }

    private func deletePicked() {
        let targets = pickedDeletable
        guard !targets.isEmpty else {
            ToastHub.shared.show("选中的都在别的 App 里，这边删不到")
            return
        }
        let r = LocalLibrary.shared.delete(targets)
        picked.removeAll()
        selecting = false
        store.refreshLocal()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { runCompare() }
        var text = "已删 \(r.deleted) 部，腾出 \(LocalVault.sizeText(r.bytes))"
        if r.failed > 0 { text += "；\(r.failed) 个没删成（文件可能已被移走）" }
        ToastHub.shared.show(text)
    }

    private var bulkBar: some View {
        HStack(spacing: 12) {
            Button {
                if picked.count == vault.rows.count { picked.removeAll() }
                else { picked = Set(vault.rows.map { $0.id }) }
            } label: {
                Text(picked.count == vault.rows.count ? "全不选" : "全选")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(Theme.dim)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 1))
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 1) {
                Text("已选 \(pickedItems.count) 部")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(Theme.text)
                Text(LocalVault.sizeText(pickedBytes))
                    .font(.system(size: 11))
                    .foregroundColor(Theme.dim)
            }

            Spacer(minLength: 6)

            Button {
                if pickedItems.isEmpty { ToastHub.shared.show("先勾上要删的片") }
                else { pendingBulk = true }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "trash.fill").font(.system(size: 11, weight: .bold))
                    Text("删除选中").font(.system(size: 13, weight: .bold))
                }
                .foregroundColor(.black)
                .padding(.horizontal, 16).padding(.vertical, 9)
                .background(Capsule().fill(pickedItems.isEmpty ? Color.white.opacity(0.18) : Color(red: 0.86, green: 0.32, blue: 0.28)))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 10)
        .background(Color.white.opacity(0.06))
        .overlay(Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1), alignment: .top)
    }

    // MARK: - 核对

    private func runCompare() {
        let remote = store.items.filter { $0.source != "local" }
        vault.refresh(local: library.items, remote: remote)
        compareRan = true
    }

    // MARK: - 概览

    private var statRow: some View {
        HStack(spacing: 12) {
            statCard(title: "本地存了",
                     value: "\(vault.rows.count) 部",
                     sub: LocalVault.sizeText(vault.localBytes),
                     accent: true)
            statCard(title: "设备还能用",
                     value: LocalVault.sizeText(vault.freeBytes),
                     sub: vault.totalBytes > 0 ? "共 \(LocalVault.sizeText(vault.totalBytes))" : "读不到容量",
                     accent: false)
            statCard(title: "片墙覆盖（确定）",
                     value: vault.remoteTotal > 0
                        ? "\(Int(Double(vault.pairedFirm) / Double(vault.remoteTotal) * 100))%"
                        : "—",
                     sub: vault.remoteTotal > 0
                        ? "确定 \(vault.pairedFirm) · 可能 \(vault.pairedSoft)"
                        : "还没取到片单",
                     accent: false)
        }
    }

    private func statCard(title: String, value: String, sub: String, accent: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11))
                .foregroundColor(Theme.dim)
            Text(value)
                .font(.system(size: 22, weight: .bold))
                .foregroundColor(accent ? Theme.gold : Theme.text)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(sub)
                .font(.system(size: 11))
                .foregroundColor(Theme.dim.opacity(0.8))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous)
            .fill(Color.white.opacity(0.045))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous)
                .stroke(accent ? Theme.gold.opacity(0.35) : Color.white.opacity(0.07), lineWidth: 1)))
    }

    /// 一条占用横条：本地片 / 字幕缩略图 / 剩余，按设备总容量铺。
    private var capacityBar: some View {
        let total = max(vault.totalBytes, 1)
        let videoShare = min(1, Double(vault.localBytes) / Double(total))
        let otherShare = min(1 - videoShare, Double(vault.otherBytes) / Double(total))
        return VStack(alignment: .leading, spacing: 7) {
            GeometryReader { geo in
                HStack(spacing: 2) {
                    Rectangle()
                        .fill(Theme.gold)
                        .frame(width: max(0, geo.size.width * videoShare))
                    Rectangle()
                        .fill(Color.white.opacity(0.22))
                        .frame(width: max(0, geo.size.width * otherShare))
                    Rectangle()
                        .fill(Color.white.opacity(0.06))
                }
                .clipShape(Capsule())
            }
            .frame(height: 7)

            HStack(spacing: 14) {
                legend(color: Theme.gold, text: "片子 \(LocalVault.sizeText(vault.localBytes))")
                legend(color: Color.white.opacity(0.25), text: "字幕·缩略图 \(LocalVault.sizeText(vault.otherBytes))")
                legend(color: Color.white.opacity(0.1), text: "剩余 \(LocalVault.sizeText(vault.freeBytes))")
                Spacer(minLength: 0)
            }

            if vault.rows.count > 0 {
                let avg = vault.localBytes / max(1, vault.rows.count)
                let more = avg > 0 ? Int(vault.freeBytes) / max(1, avg) : 0
                Text("按本地这些片的平均体积（\(LocalVault.sizeText(avg))）算，剩下的空间还能再放 \(more) 部。")
                    .font(.system(size: 11.5))
                    .foregroundColor(Theme.dim)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.white.opacity(0.03)))
    }

    private func legend(color: Color, text: String) -> some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 8, height: 8)
            Text(text).font(.system(size: 10.5)).foregroundColor(Theme.dim)
        }
    }

    // MARK: - 清理

    /// 本地库里的清理入口：扫一遍、看清单、勾着清。
    /// 放在占用横条下面——你看完「还剩多少 G」，下一句想问的多半就是「那能清出多少」。
    private var cleanCard: some View {
        Button { showCleaner = true } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(Theme.gold.opacity(0.14))
                        .frame(width: 34, height: 34)
                    Image(systemName: "sparkles")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(Theme.gold)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("清理")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(Theme.text)
                    Text(cleanerSubtitle)
                        .font(.system(size: 11))
                        .foregroundColor(Theme.dim)
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                }
                Spacer(minLength: 8)
                Text("清一下")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(.black)
                    .padding(.horizontal, 13).padding(.vertical, 6)
                    .background(Capsule().fill(Theme.gold))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color.white.opacity(0.03))
                .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(Theme.gold.opacity(0.18), lineWidth: 1)))
        }
        .buttonStyle(.plain)
        // 清理面板挂在卡片自己身上：这一页已经有一个「详情」的 sheet，
        // 两个 sheet 挂在同一个 View 上在老系统上会互相顶掉。
        .sheet(isPresented: $showCleaner, onDismiss: {
            // 清完回来：占用量、缩略图那些数要跟着变
            cleaner.scan(force: true)
            store.refreshLocal()
            runCompare()
        }) {
            CleanerView()
        }
    }

    private var cleanerSubtitle: String {
        if cleaner.scanning && cleaner.items.isEmpty { return "正在扫封面缓存、缩略图、临时文件…" }
        if cleaner.items.isEmpty { return "扫一遍缓存和临时文件，看能清出多少" }
        let total = cleaner.allTotal
        if total <= 0 { return "暂时没什么可清的（缓存还是干净的）" }
        return "现在能清出 \(LocalVault.sizeText(total)) · 封面缓存 / 缩略图 / 临时文件"
    }

    // MARK: - 只留本地

    private var modeCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 10) {
                Image(systemName: mode.enabled ? "wifi.slash" : "wifi")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(mode.enabled ? Theme.gold : Theme.dim)
                VStack(alignment: .leading, spacing: 2) {
                    Text("只留本地（断网也能看）")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(Theme.text)
                    Text(mode.enabled ? "开着：一条联网请求都不发" : "关着：正常联网抓片")
                        .font(.system(size: 11))
                        .foregroundColor(mode.enabled ? Theme.gold.opacity(0.9) : Theme.dim)
                }
                Spacer(minLength: 8)
                Toggle("", isOn: Binding(get: { mode.enabled },
                                         set: { on in
                    mode.set(on)
                    if on { store.stopMissAVWatch() }
                    ToastHub.shared.show(on ? "只留本地已开，联网全部停" : "只留本地已关，恢复联网")
                }))
                .labelsHidden()
                .tint(Theme.gold)
            }

            Text("开着的时候：抓片单、搜女优、在线字幕、封面抓图、115 续期、各站探测全部停。\n本地片、收藏、历史、播放器设置照常用，飞行模式下也是完整能用的。\n注意：远程片要联网才能放，开着的时候点了会提示你。")
                .font(.system(size: 11.5))
                .foregroundColor(Theme.dim)
                .fixedSize(horizontal: false, vertical: true)

            if mode.enabled {
                HStack(spacing: 8) {
                    Text("本次已拦下 \(mode.blocked) 次联网")
                        .font(.system(size: 11))
                        .foregroundColor(Theme.gold.opacity(0.85))
                    Button("清零") { mode.resetCounter() }
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(Theme.dim)
                        .buttonStyle(.plain)
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous)
            .fill(mode.enabled ? Theme.gold.opacity(0.07) : Color.white.opacity(0.03))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous)
                .stroke(mode.enabled ? Theme.gold.opacity(0.4) : Color.white.opacity(0.07), lineWidth: 1)))
    }

    // MARK: - 两段

    private var tabBar: some View {
        HStack(spacing: 8) {
            ForEach(Tab.allCases, id: \.rawValue) { t in
                let n = t == .stored ? vault.rows.count : vault.missingTotal
                Button {
                    tab = t
                } label: {
                    HStack(spacing: 6) {
                        Text(t.title).font(.system(size: 12.5, weight: tab == t ? .bold : .regular))
                        Text("\(n)")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(tab == t ? Theme.gold : Theme.dim.opacity(0.8))
                    }
                    .foregroundColor(tab == t ? Theme.gold : Theme.dim)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Capsule()
                        .fill(tab == t ? Theme.gold.opacity(0.12) : Color.white.opacity(0.04))
                        .overlay(Capsule().stroke(tab == t ? Theme.gold.opacity(0.4) : Color.white.opacity(0.06),
                                                  lineWidth: 1)))
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 6)

            if tab == .stored && !vault.rows.isEmpty {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        selecting.toggle()
                        if !selecting { picked.removeAll() }
                    }
                } label: {
                    Text(selecting ? "完成" : "选择")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(selecting ? Theme.gold : Theme.dim)
                        .padding(.horizontal, 9).padding(.vertical, 5)
                        .background(Capsule().stroke(selecting ? Theme.gold.opacity(0.45) : Color.white.opacity(0.14),
                                                     lineWidth: 1))
                }
                .buttonStyle(.plain)
            }

            if tab == .stored {
                Button {
                    largestFirst.toggle()
                } label: {
                    Text(largestFirst ? "按体积" : "按日期")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(Theme.dim)
                        .padding(.horizontal, 9).padding(.vertical, 5)
                        .background(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 1))
                }
                .buttonStyle(.plain)
            }

            // 从「文件」App 把片子拖进「夜匣」文件夹之后，点这一下重新扫一遍。
            // 选择器在无签名装法下有时不把文件交回来，这条路是不依赖它的。
            Button {
                LocalLibrary.shared.refresh()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { store.refreshLocal() }
                ToastHub.shared.show("正在重扫「夜匣」文件夹…")
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.clockwise").font(.system(size: 11, weight: .semibold))
                    Text("扫描").font(.system(size: 11.5, weight: .semibold))
                }
                .foregroundColor(Theme.dim)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 1))
            }
            .buttonStyle(.plain)

            Button {
                if importing { return }
                presentImporter()
            } label: {
                HStack(spacing: 5) {
                    if importing { ProgressView().tint(Theme.gold).scaleEffect(0.65) }
                    else { Image(systemName: "plus.circle.fill").font(.system(size: 12, weight: .semibold)) }
                    Text(importing ? importLabel : "导入").font(.system(size: 11.5, weight: .semibold))
                }
                .foregroundColor(Theme.gold)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Capsule().fill(Theme.gold.opacity(0.12)))
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private var listBlock: some View {
        if tab == .stored {
            storedList
        } else {
            missingList
        }
    }

    private var sortedRows: [LocalVaultRow] {
        var list = vault.rows
        if largestFirst {
            list.sort { $0.bytes > $1.bytes }
        } else {
            list.sort { $0.item.date > $1.item.date }
        }
        return list
    }

    /// 一次只铺这么多行。本地存几百部时，一次把整串交给 LazyVStack，
    /// 光数据准备就够老机器顿一下；分批铺，滑到底再放下一批。
    private var shownRows: [LocalVaultRow] {
        let all = sortedRows
        return all.count > listCap ? Array(all.prefix(listCap)) : all
    }

    @ViewBuilder
    private var storedList: some View {
        if vault.rows.isEmpty {
            emptyBox(icon: "folder.badge.plus",
                     title: "本地还没有片",
                     detail: "点右上「导入」从「文件」里挑片子，或者用文件 App 把视频拖进「夜匣」文件夹。\n扫的是整个夜匣文件夹（含所有子文件夹），放在哪一层都能扫到。")
        } else {
            if selecting {
                HStack(spacing: 6) {
                    Image(systemName: "hand.tap").font(.system(size: 11))
                    Text("点一行勾上，勾完在下面按「删除选中」。按体积排的，先删大的最省空间。")
                        .font(.system(size: 11))
                    Spacer(minLength: 0)
                }
                .foregroundColor(Theme.dim)
                .padding(.bottom, 2)
            }
            LazyVStack(spacing: 0) {
                ForEach(Array(shownRows.enumerated()), id: \.element.id) { idx, row in
                    storedRow(row)
                    if idx < shownRows.count - 1 {
                        Rectangle().fill(Color.white.opacity(0.05)).frame(height: 1)
                            .padding(.leading, selecting ? 88 : 62)
                    }
                }
            }
            .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.white.opacity(0.025)))

            if sortedRows.count > shownRows.count {
                Button {
                    listCap += 200
                } label: {
                    Text("显示更多（还有 \(sortedRows.count - shownRows.count) 部）")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(Theme.gold)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(Capsule().stroke(Theme.gold.opacity(0.4), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity)
                .padding(.top, 4)
            }
        }
    }

    private func storedRow(_ row: LocalVaultRow) -> some View {
        HStack(spacing: 10) {
            if selecting {
                Image(systemName: picked.contains(row.id) ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 19))
                    .foregroundColor(picked.contains(row.id) ? Theme.gold : Theme.dim.opacity(0.55))
                    .padding(.trailing, 2)
            }
            CoverImage(url: CoverStore.shared.cover(for: row.item), corner: 6, fallback: "本", maxPixel: 220)
                .frame(width: 46, height: 46)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    if !row.code.isEmpty {
                        Text(row.code)
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(Theme.gold)
                    }
                    Text(row.item.displayTitle)
                        .font(.system(size: 13))
                        .foregroundColor(Theme.text)
                        .lineLimit(1)
                }
                HStack(spacing: 6) {
                    Text(row.sizeText)
                        .font(.system(size: 11))
                        .foregroundColor(Theme.dim)
                    if !row.item.res.isEmpty {
                        Text(row.item.res)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(Theme.dim.opacity(0.9))
                    }
                    pairBadge(row)
                }
                // 它在哪个文件夹里：你自己塞进来的片子常常记不住路径
                HStack(spacing: 4) {
                    Image(systemName: "folder").font(.system(size: 9))
                    Text(library.folderLabel(of: row.item))
                        .font(.system(size: 10))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .foregroundColor(Theme.dim.opacity(0.62))
            }
            Spacer(minLength: 6)

            if !selecting {
                Button {
                    opened = row.item
                } label: {
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 20))
                        .foregroundColor(Theme.gold)
                }
                .buttonStyle(.plain)

                Button {
                    pendingDelete = row.item
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 14))
                        .foregroundColor(Theme.dim.opacity(0.8))
                        .padding(.leading, 4)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .contentShape(Rectangle())
        .onTapGesture {
            if selecting {
                if picked.contains(row.id) { picked.remove(row.id) } else { picked.insert(row.id) }
            } else {
                opened = row.item
            }
        }
    }

    @ViewBuilder
    private func pairBadge(_ row: LocalVaultRow) -> some View {
        if row.firm {
            Text("片墙上也有")
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(Theme.gold.opacity(0.9))
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Capsule().fill(Theme.gold.opacity(0.13)))
        } else if row.soft {
            Text("片名对上（可能）")
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(Theme.dim)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 1))
        } else {
            Text("只有本地有")
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(Theme.dim.opacity(0.85))
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 1))
        }
    }

    @ViewBuilder
    private var missingList: some View {
        if vault.missing.isEmpty {
            emptyBox(icon: "checkmark.circle",
                     title: vault.remoteTotal > 0 ? "片墙上的片，本地都齐了" : "还没取到片单",
                     detail: vault.remoteTotal > 0
                        ? "按番号 / 片名对下来，一条缺口都没有。"
                        : "片单还没拉下来。关掉「只留本地」、联网之后再来核对一次。")
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text("对缺口的口径：番号相同算确定；没番号的按「片名里的人名」比，那种会标「可能」。软对上的不会算进这一栏——宁可多算一条缺口，也不会把没下过的片说成下过了。")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.dim.opacity(0.85))
                    .fixedSize(horizontal: false, vertical: true)

                LazyVStack(spacing: 0) {
                    ForEach(Array(vault.missing.enumerated()), id: \.element.id) { idx, item in
                        missingRow(item)
                        if idx < vault.missing.count - 1 {
                            Rectangle().fill(Color.white.opacity(0.05)).frame(height: 1).padding(.leading, 12)
                        }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.white.opacity(0.025)))

                if vault.missingTotal > vault.missing.count {
                    Text("只列了前 \(vault.missing.count) 条，一共 \(vault.missingTotal) 条缺口。")
                        .font(.system(size: 11))
                        .foregroundColor(Theme.dim.opacity(0.8))
                }
            }
        }
    }

    private func missingRow(_ item: VideoItem) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    if !item.code.isEmpty {
                        Text(item.code)
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(Theme.gold.opacity(0.9))
                    }
                    Text(item.displayTitle)
                        .font(.system(size: 13))
                        .foregroundColor(Theme.text)
                        .lineLimit(1)
                }
                HStack(spacing: 8) {
                    if !item.date.isEmpty {
                        Text(item.date).font(.system(size: 10.5)).foregroundColor(Theme.dim.opacity(0.85))
                    }
                    if !item.res.isEmpty {
                        Text(item.res).font(.system(size: 10.5, weight: .semibold)).foregroundColor(Theme.dim)
                    }
                    if item.sizeBytes > 0 {
                        Text(LocalVault.sizeText(item.sizeBytes))
                            .font(.system(size: 10.5)).foregroundColor(Theme.dim.opacity(0.85))
                    }
                    if !item.source.isEmpty {
                        Text(item.source).font(.system(size: 10)).foregroundColor(Theme.dim.opacity(0.6))
                    }
                }
            }
            Spacer(minLength: 6)
            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(Theme.dim.opacity(0.5))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .contentShape(Rectangle())
        .onTapGesture { opened = item }
    }

    private func emptyBox(icon: String, title: String, detail: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 28, weight: .light))
                .foregroundColor(Theme.gold.opacity(0.7))
            Text(title).font(.system(size: 15, weight: .semibold)).foregroundColor(Theme.text)
            Text(detail)
                .font(.system(size: 12))
                .foregroundColor(Theme.dim)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 34)
        .padding(.horizontal, 20)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.white.opacity(0.025)))
    }

    // MARK: - 底部

    private var footerBlock: some View {
        VStack(alignment: .leading, spacing: 9) {
            if !vault.note.isEmpty {
                Text(vault.note)
                    .font(.system(size: 11))
                    .foregroundColor(Theme.dim.opacity(0.8))
            }
            Text("扫描范围：夜匣文件夹整棵树（含所有子文件夹）。放在 App 外面（别的 App 的文件夹 / iCloud）的片子这边扫不到、也删不了，那种要在「文件」里删。")
                .font(.system(size: 10.5))
                .foregroundColor(Theme.dim.opacity(0.6))
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button {
                    UIPasteboard.general.string = vault.report(localOnlyMode: mode.enabled)
                    ToastHub.shared.show("清单已复制，可以直接发我")
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "doc.on.doc").font(.system(size: 11, weight: .semibold))
                        Text("复制清单").font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundColor(Theme.gold)
                    .padding(.horizontal, 11).padding(.vertical, 6)
                    .background(Capsule().stroke(Theme.gold.opacity(0.4), lineWidth: 1))
                }
                .buttonStyle(.plain)

                Button {
                    store.refreshLocal()
                    runCompare()
                    ToastHub.shared.show("已重新核对一遍")
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.clockwise").font(.system(size: 11, weight: .semibold))
                        Text("重新核对").font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundColor(Theme.dim)
                    .padding(.horizontal, 11).padding(.vertical, 6)
                    .background(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 1))
                }
                .buttonStyle(.plain)

                // 一键清空：点一下把全部片都勾上，再走那道确认框（框里写明几部、多少 G）。
                // 不做「点了就删」——这种东西不该有第二次机会。
                if !vault.rows.isEmpty {
                    Button {
                        picked = Set(vault.rows.map { $0.id })
                        selecting = true
                        pendingBulk = true
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "trash").font(.system(size: 10.5, weight: .bold))
                            Text("清空本地片（\(vault.rows.count) 部 · \(LocalVault.sizeText(vault.localBytes))）")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        .foregroundColor(Color(red: 0.86, green: 0.42, blue: 0.38))
                        .padding(.horizontal, 11).padding(.vertical, 6)
                        .background(Capsule().stroke(Color(red: 0.86, green: 0.42, blue: 0.38).opacity(0.45),
                                                     lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }

                Spacer(minLength: 0)

                Text("删除只删 iPad 上这份，云端不动")
                    .font(.system(size: 10.5))
                    .foregroundColor(Theme.dim.opacity(0.6))
            }
        }
        .padding(.top, 4)
    }

    // MARK: - 导入

    private var videoTypes: [UTType] {
        var types: [UTType] = [.movie, .video, .mpeg4Movie, .quickTimeMovie]
        for ext in LocalLibrary.videoExts {
            if let t = UTType(filenameExtension: ext) { types.append(t) }
        }
        types.append(.item)
        return Array(Set(types))
    }

    /// 按钮上那行字：有百分比就报百分比，没有就报「导入中…」
    private var importLabel: String {
        if importPct >= 0 { return "导入中 \(Int(importPct * 100))%" }
        return "导入中…"
    }

    private func presentImporter() {
        NVTrace.mark("import-tap", "点了导入（本地视频页）")
        // 原位打开（asCopy: false）：立刻回调，不在这儿等系统拷完整个文件。
        // 拷进片库由 LocalLibrary 自己做（分块 + 进度 + 失败原因），
        // 网盘里那种「不支持拷贝一份」的提供者也能正常选。详见 RootView 同名方法的注释。
        FilePickerPresenter.present(types: videoTypes, allowsMultiple: true, asCopy: false) { urls in
            guard !urls.isEmpty else { importing = false; return }
            importing = true
            importPct = 0
            NVTrace.mark("import-picked", "\(urls.count) 个 · \(urls.first?.lastPathComponent ?? "")")
            ToastHub.shared.show("收到 \(urls.count) 个，开始导入…")
            DispatchQueue.global(qos: .userInitiated).async {
                let r = LocalLibrary.shared.importURLs(urls) { _, p in
                    DispatchQueue.main.async { importPct = p }
                }
                DispatchQueue.main.async {
                    importing = false
                    importPct = -1
                    store.refreshLocal()
                    runCompare()
                    ToastHub.shared.show(r.summary)
                }
            }
        } onCancel: {
            importing = false
            importPct = -1
        }
    }
}
