import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 设置页里的「卡卡字幕组」那一段：选一个 115 字幕目录 → 同步进本机 → 播放时自动挂。
struct KakaLibraryCard: View {
    @ObservedObject private var lib = KakaSubtitleLibrary.shared
    @State private var pickingFolder = false
    @State private var importing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("字幕库 · 卡卡字幕组")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(Theme.gold)
                Spacer()
                Text(lib.hasFolder ? lib.folderName : "未选目录")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.dim)
                    .lineLimit(1)
            }

            Text(lib.status.isEmpty ? "选一个 115 字幕目录，同步进来以后每部片开播自动挂" : lib.status)
                .font(.system(size: 12))
                .foregroundColor(Theme.dim)
                .fixedSize(horizontal: false, vertical: true)

            Toggle(isOn: Binding(get: { lib.enabled }, set: { lib.enabled = $0 })) {
                Text("自动同步（12 小时一次）")
                    .font(.system(size: 13))
                    .foregroundColor(Theme.text)
            }
            .tint(Theme.gold)

            HStack(spacing: 10) {
                Button {
                    pickingFolder = true
                } label: {
                    Text("选字幕目录")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.black)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(Theme.gold))
                }
                .buttonStyle(.plain)

                Button {
                    Task { await lib.sync() }
                } label: {
                    HStack(spacing: 6) {
                        if lib.syncing {
                            ProgressView().scaleEffect(0.7).tint(Theme.gold)
                        }
                        Text(lib.syncing ? "同步中…" : "立即同步")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(Theme.text)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Capsule().stroke(Theme.gold.opacity(0.5), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(lib.syncing)

                Spacer()

                Button {
                    UIApplication.shared.open(KakaSubtitleLibrary.channelURL)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "paperplane.fill")
                        Text("卡卡")
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(Theme.gold)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Capsule().stroke(Theme.gold.opacity(0.35), lineWidth: 1))
                }
                .buttonStyle(.plain)
            }

            Button {
                importing = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "square.and.arrow.down")
                    Text("从「文件」导入字幕（可多选）")
                }
                .font(.system(size: 12))
                .foregroundColor(Theme.gold)
            }
            .buttonStyle(.plain)

            Text("说明：电报频道里的附件 App 拿不到，所以这里走「一次建库」——你把卡卡发的 srt/ass 存进 115 那个目录，同步一次，以后每部片按片名自动匹配，命中直接挂，不命中不挂错的。新片新字幕点「卡卡」跳频道拿，存进去再点「立即同步」。")
                .font(.system(size: 11))
                .foregroundColor(Theme.dim.opacity(0.85))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.white.opacity(0.045))
        )
        .sheet(isPresented: $pickingFolder) {
            CloudFolderPicker { cid, name in
                lib.setFolder(cid: cid, name: name)
                Task { await lib.sync() }
            }
        }
        .sheet(isPresented: $importing) {
            DocumentPicker(types: [.item], allowsMultiple: true) { urls in
                importing = false
                _ = lib.importFiles(urls)
            } onCancel: {
                importing = false
            }
        }
        .onAppear { lib.rescanCount() }
    }
}

/// 在 115 网盘里挑一个目录（从根目录一层层点进去）
struct CloudFolderPicker: View {
    @Environment(\.dismiss) private var dismiss
    var onPick: (String, String) -> Void

    private struct Node: Identifiable {
        let cid: String
        let name: String
        var id: String { cid }
    }

    @State private var stack: [Node] = [Node(cid: "0", name: "115 根目录")]
    @State private var folders: [Node] = []
    @State private var loading = false
    @State private var error = ""

    private var current: Node { stack.last ?? Node(cid: "0", name: "115 根目录") }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 8) {
                    if loading {
                        ProgressView().tint(Theme.gold).padding(.top, 40)
                    } else if !error.isEmpty {
                        Text(error)
                            .font(.system(size: 13))
                            .foregroundColor(Theme.dim)
                            .padding(.top, 30)
                    } else if folders.isEmpty {
                        Text("这个目录里没有子文件夹")
                            .font(.system(size: 13))
                            .foregroundColor(Theme.dim)
                            .padding(.top, 30)
                    } else {
                        ForEach(folders) { f in
                            Button {
                                stack.append(f)
                                Task { await load() }
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "folder.fill")
                                        .foregroundColor(Theme.gold)
                                    Text(f.name)
                                        .font(.system(size: 14))
                                        .foregroundColor(Theme.text)
                                        .lineLimit(1)
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundColor(Theme.dim)
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                                .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(Color.white.opacity(0.05)))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(14)
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle(current.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("选这个") {
                        onPick(current.cid, current.name)
                        dismiss()
                    }
                }
                if stack.count > 1 {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button {
                            stack.removeLast()
                            Task { await load() }
                        } label: {
                            Image(systemName: "chevron.left")
                        }
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .task { await load() }
    }

    private func load() async {
        loading = true
        error = ""
        defer { loading = false }
        do {
            let r = try await Cloud115.shared.listFolder(cid: current.cid)
            folders = r.folders
                .filter { !$0.name.hasPrefix(".") }
                .map { Node(cid: $0.pickcode, name: $0.name) }
        } catch {
            let msg = (error as? LocalizedError)?.errorDescription ?? "列不出来"
            self.error = msg
            folders = []
        }
    }
}
