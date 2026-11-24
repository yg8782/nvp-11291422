import SwiftUI

/// 清理面板：先扫描 → 列清单（每一项占多大）→ 勾选 → 清 → 报「共清出多少」。
///
/// 刻意不做「点了就清全机」：老机器上一键下去删错东西，是找不回来的。
/// 所以这里永远是三步，勾选这一步留给你。
/// 片子不在这张清单里——清理只清 App 自己的缓存，删片在「本地已存」那一栏。
struct CleanerView: View {

    @ObservedObject private var cleaner = StorageCleaner.shared
    @ObservedObject private var vault = LocalVault.shared

    @Environment(\.presentationMode) private var presentation

    @State private var picked = Set<String>()
    /// 第一次扫完自动把默认项勾上
    @State private var autoPicked = false
    @State private var confirming = false
    @State private var resultFreed: Int?

    private var pickedItems: [CleanItem] {
        cleaner.items.filter { picked.contains($0.id) && !$0.isEmpty }
    }

    private var pickedBytes: Int {
        pickedItems.reduce(0) { $0 + $1.bytes }
    }

    var body: some View {
        NavigationView {
            ZStack {
                Theme.bg.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        headline
                        listBlock
                        honestBlock
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 10)
                    .padding(.bottom, 90)
                }
                .safeAreaInset(edge: .bottom) { bottomBar }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text("清理")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundColor(Theme.text)
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { presentation.wrappedValue.dismiss() }
                        .foregroundColor(Theme.gold)
                }
            }
        }
        .navigationViewStyle(.stack)
        .preferredColorScheme(.dark)
        .onAppear {
            cleaner.scan(force: cleaner.items.isEmpty)
            autoPickIfNeeded()
        }
        .onChange(of: cleaner.items) { _ in autoPickIfNeeded() }
        .confirmationDialog("清理选中的 \(pickedItems.count) 项？",
                            isPresented: $confirming,
                            titleVisibility: .visible) {
            Button("清掉，腾出 \(LocalVault.sizeText(pickedBytes))", role: .destructive) {
                runClean()
            }
            Button("先不清", role: .cancel) {}
        } message: {
            Text("清的是 App 自己的缓存和临时文件，片子一个都不动。\n清完这些会自己长回来（要联网的那几项下次用到会重新下）。")
        }
    }

    // MARK: - 顶部

    private var headline: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(LocalVault.sizeText(cleaner.allTotal))
                    .font(.system(size: 30, weight: .bold))
                    .foregroundColor(Theme.gold)
                Text("可以清出来")
                    .font(.system(size: 12))
                    .foregroundColor(Theme.dim)
                Spacer(minLength: 6)
                if cleaner.scanning {
                    HStack(spacing: 6) {
                        ProgressView().scaleEffect(0.6).tint(Theme.gold)
                        Text("扫描中…").font(.system(size: 11)).foregroundColor(Theme.dim)
                    }
                } else {
                    Button {
                        cleaner.scan(force: true)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.clockwise").font(.system(size: 10.5, weight: .semibold))
                            Text("重扫").font(.system(size: 11.5, weight: .semibold))
                        }
                        .foregroundColor(Theme.dim)
                        .padding(.horizontal, 9).padding(.vertical, 5)
                        .background(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }

            Text("本地片 \(LocalVault.sizeText(vault.localBytes)) · 设备还剩 \(LocalVault.sizeText(vault.freeBytes))。下面这些都是 App 自己攒下来的缓存和临时文件。")
                .font(.system(size: 11.5))
                .foregroundColor(Theme.dim.opacity(0.85))
                .fixedSize(horizontal: false, vertical: true)

            if let freed = resultFreed, freed > 0 {
                HStack(spacing: 7) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(Theme.gold)
                    Text("刚清出 \(LocalVault.sizeText(freed))")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(Theme.gold)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 8).fill(Theme.gold.opacity(0.1)))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(Color.white.opacity(0.045)))
    }

    // MARK: - 清单

    @ViewBuilder
    private var listBlock: some View {
        if cleaner.items.isEmpty {
            VStack(spacing: 8) {
                ProgressView().tint(Theme.gold)
                Text(cleaner.scanning ? "正在数…" : "点右上「重扫」再看一遍")
                    .font(.system(size: 12))
                    .foregroundColor(Theme.dim)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 40)
        } else {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 8) {
                    Text("能清的")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(Theme.dim)
                    Spacer(minLength: 6)
                    Button {
                        picked = Set(cleaner.items.filter { !$0.isEmpty }.map { $0.id })
                    } label: {
                        Text("全选").font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(Theme.gold)
                            .padding(.horizontal, 9).padding(.vertical, 4)
                            .background(Capsule().fill(Theme.gold.opacity(0.12)))
                    }
                    .buttonStyle(.plain)

                    Button {
                        picked = Set(cleaner.items.filter { $0.onByDefault && !$0.isEmpty }.map { $0.id })
                    } label: {
                        Text("只清垃圾")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(Theme.dim)
                            .padding(.horizontal, 9).padding(.vertical, 4)
                            .background(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }

                VStack(spacing: 0) {
                    ForEach(Array(cleaner.items.enumerated()), id: \.element.id) { idx, item in
                        row(item)
                        if idx < cleaner.items.count - 1 {
                            Rectangle().fill(Color.white.opacity(0.05))
                                .frame(height: 1).padding(.leading, 44)
                        }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.white.opacity(0.025)))
            }
        }
    }

    private func row(_ item: CleanItem) -> some View {
        let on = picked.contains(item.id)
        let dead = item.isEmpty
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: on ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 19))
                .foregroundColor(dead ? Theme.dim.opacity(0.25)
                                      : (on ? Theme.gold : Theme.dim.opacity(0.55)))
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    Text(item.title)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundColor(dead ? Theme.dim.opacity(0.5) : Theme.text)
                    Spacer(minLength: 6)
                    Text(dead ? "没有" : item.sizeText)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(dead ? Theme.dim.opacity(0.45) : Theme.gold.opacity(0.9))
                }
                Text(item.detail)
                    .font(.system(size: 10.8))
                    .foregroundColor(Theme.dim.opacity(dead ? 0.45 : 0.8))
                    .fixedSize(horizontal: false, vertical: true)
                if !dead {
                    Text("\(item.count) \(item.unit)")
                        .font(.system(size: 10))
                        .foregroundColor(Theme.dim.opacity(0.5))
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .contentShape(Rectangle())
        .onTapGesture {
            guard !dead else { return }
            if on { picked.remove(item.id) } else { picked.insert(item.id) }
        }
    }

    // MARK: - 实话

    private var honestBlock: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("清不到的部分")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(Theme.dim)
            Text("别的 App 的缓存、相册、Safari 的历史与网站数据，系统不让任何 App 碰，得自己在「设置 → 通用 → iPad 储存空间」里删。\n另外：清缓存对卡顿的帮助有限。你这台还剩几百 G，不是空间不足导致的卡；真正管用的是重启，以及列表本身别一次渲染太多 —— 后一项这次已经改了。")
                .font(.system(size: 11))
                .foregroundColor(Theme.dim.opacity(0.7))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 4)
        .padding(.top, 2)
    }

    // MARK: - 底栏

    private var bottomBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text("选了 \(pickedItems.count) 项")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(Theme.text)
                Text(LocalVault.sizeText(pickedBytes))
                    .font(.system(size: 11))
                    .foregroundColor(Theme.dim)
            }

            Spacer(minLength: 6)

            Button {
                if pickedItems.isEmpty {
                    ToastHub.shared.show("先勾上要清的")
                    return
                }
                confirming = true
            } label: {
                HStack(spacing: 5) {
                    if cleaner.closing {
                        ProgressView().scaleEffect(0.6).tint(.black)
                    } else {
                        Image(systemName: "sparkles").font(.system(size: 11, weight: .bold))
                    }
                    Text(cleaner.closing ? "清理中…" : "清理选中")
                        .font(.system(size: 13, weight: .bold))
                }
                .foregroundColor(.black)
                .padding(.horizontal, 18).padding(.vertical, 10)
                .background(Capsule().fill(pickedItems.isEmpty
                                           ? Color.white.opacity(0.18)
                                           : Theme.gold))
            }
            .buttonStyle(.plain)
            .disabled(cleaner.closing)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(Color.white.opacity(0.06))
        .overlay(Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1), alignment: .top)
    }

    // MARK: - 动作

    private func autoPickIfNeeded() {
        guard !autoPicked, !cleaner.items.isEmpty else { return }
        autoPicked = true
        picked = Set(cleaner.items.filter { $0.onByDefault && !$0.isEmpty }.map { $0.id })
    }

    private func runClean() {
        let targets = pickedItems
        guard !targets.isEmpty else { return }
        cleaner.markClosing()
        Task { @MainActor in
            let r = await StorageCleaner.shared.clean(targets)
            // 本地库那边的数字不用在这儿重算：缩略图重建会刷新 LocalLibrary.items，
            // 本地库面板订阅着它，自己会重跑一遍核对。
            picked.removeAll()
            resultFreed = r.freed
            var text = r.freed > 0 ? "已清出 \(LocalVault.sizeText(r.freed))" : "清完了，没腾出多少"
            if r.failed > 0 { text += "；\(r.failed) 个没删成（可能正被占用）" }
            ToastHub.shared.show(text)
        }
    }
}
