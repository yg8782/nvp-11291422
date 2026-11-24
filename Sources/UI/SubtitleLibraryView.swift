import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 字幕库管理页：看得见库里有什么，认不出的可以手动指定给某一部片，
/// 轴偏了的可以存一个默认偏移，以后开播自动对上。
struct SubtitleLibraryView: View {
    @ObservedObject private var lib = SubtitleLibrary.shared
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State private var importing = false
    @State private var query = ""
    @State private var binding: SubtitleLibrary.Entry?
    @State private var previewing: SubtitleLibrary.Entry?
    @State private var confirmClear = false

    private var filtered: [SubtitleLibrary.Entry] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return lib.entries }
        return lib.entries.filter {
            $0.id.lowercased().contains(q) || $0.stem.lowercased().contains(q)
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        header
                        searchBar
                        if let msg = lib.message.isEmpty ? nil : lib.message {
                            Text(msg)
                                .font(.system(size: 12))
                                .foregroundColor(Theme.gold.opacity(0.9))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if filtered.isEmpty {
                            emptyHint
                        } else {
                            ForEach(filtered) { entry in
                                row(entry)
                            }
                        }
                        howTo
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 16)
                }
            }
            .navigationTitle("字幕库")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                        .foregroundColor(Theme.gold)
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
            .sheet(item: $binding) { entry in
                SubtitleBindSheet(entry: entry)
                    .environmentObject(store)
            }
            .sheet(item: $previewing) { entry in
                SubtitlePreviewSheet(entry: entry, text: lib.preview(entry))
            }
            .confirmationDialog("把字幕库清空？文件会一起删掉", isPresented: $confirmClear) {
                Button("清空字幕库", role: .destructive) { lib.deleteAll() }
                Button("算了", role: .cancel) {}
            }
            .onAppear { lib.reload() }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - 顶部

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(lib.statusText)
                .font(.system(size: 13))
                .foregroundColor(Theme.dim)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                Button {
                    importing = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "square.and.arrow.down")
                        Text("从「文件」导入")
                    }
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.black)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Capsule().fill(Theme.gold))
                }
                .buttonStyle(.plain)

                Button {
                    lib.reload()
                } label: {
                    Text("重新扫一遍")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(Theme.text)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(Capsule().stroke(Theme.gold.opacity(0.45), lineWidth: 1))
                }
                .buttonStyle(.plain)

                if lib.count > 0 {
                    Button {
                        confirmClear = true
                    } label: {
                        Text("清空")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.red.opacity(0.85))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(Capsule().stroke(Color.red.opacity(0.3), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
                Spacer(minLength: 0)
            }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13))
                .foregroundColor(Theme.dim.opacity(0.7))
            TextField("按文件名 / 片名过滤", text: $query)
                .font(.system(size: 14))
                .foregroundColor(Theme.text)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(Theme.dim.opacity(0.7))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color.white.opacity(0.06)))
    }

    // MARK: - 单条

    private func row(_ entry: SubtitleLibrary.Entry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(entry.id)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(Theme.text)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    HStack(spacing: 8) {
                        if !entry.code.isEmpty {
                            Text(entry.code)
                                .font(.system(size: 11, weight: .bold))
                                .foregroundColor(Theme.gold)
                        }
                        Text("\(entry.cues) 条")
                            .font(.system(size: 11))
                            .foregroundColor(Theme.dim.opacity(0.8))
                        if !entry.encoding.isEmpty {
                            Text(entry.encoding)
                                .font(.system(size: 11))
                                .foregroundColor(Theme.dim.opacity(0.65))
                        }
                        Text(sizeText(entry.size))
                            .font(.system(size: 11))
                            .foregroundColor(Theme.dim.opacity(0.65))
                    }
                }
                Spacer(minLength: 0)
                if entry.isBound {
                    Text("已指定")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundColor(Theme.gold)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Theme.gold.opacity(0.15)))
                } else {
                    Text("待认领")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundColor(.orange.opacity(0.9))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.orange.opacity(0.12)))
                }
            }

            if let t = entry.boundTitle, !t.isEmpty {
                Text("挂到《\(t)》")
                    .font(.system(size: 11.5))
                    .foregroundColor(Theme.dim.opacity(0.85))
                    .lineLimit(1)
            }

            HStack(spacing: 8) {
                Button {
                    binding = entry
                } label: {
                    Text(entry.isBound ? "换个片" : "指定给某一部片")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(Theme.gold)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(Capsule().stroke(Theme.gold.opacity(0.45), lineWidth: 1))
                }
                .buttonStyle(.plain)

                if entry.isBound {
                    Button {
                        lib.unbind(entry)
                    } label: {
                        Text("取消指定")
                            .font(.system(size: 12))
                            .foregroundColor(Theme.dim)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }

                // 时间偏移：论坛下的字幕经常整体差几秒
                Button {
                    lib.setOffset(entry, entry.offset - 0.5)
                } label: {
                    Text("提前 0.5s")
                        .font(.system(size: 12))
                        .foregroundColor(Theme.text)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 1))
                }
                .buttonStyle(.plain)

                Button {
                    lib.setOffset(entry, entry.offset + 0.5)
                } label: {
                    Text("延后 0.5s")
                        .font(.system(size: 12))
                        .foregroundColor(Theme.text)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 1))
                }
                .buttonStyle(.plain)

                if abs(entry.offset) > 0.01 {
                    Text(String(format: "%+.1fs", entry.offset))
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(Theme.gold)
                }
                Spacer(minLength: 0)
            }

            HStack(spacing: 14) {
                Button {
                    previewing = entry
                } label: {
                    Text("看几眼内容")
                        .font(.system(size: 11.5))
                        .foregroundColor(Theme.dim.opacity(0.9))
                }
                .buttonStyle(.plain)

                Button {
                    lib.delete(entry)
                } label: {
                    Text("删除")
                        .font(.system(size: 11.5))
                        .foregroundColor(.red.opacity(0.8))
                }
                .buttonStyle(.plain)
                Spacer(minLength: 0)
            }
        }
        .padding(13)
        .background(RoundedRectangle(cornerRadius: 13, style: .continuous)
            .fill(Color.white.opacity(0.045)))
    }

    private func sizeText(_ b: Int64) -> String {
        if b >= 1_048_576 { return String(format: "%.1f MB", Double(b) / 1_048_576) }
        if b >= 1024 { return "\(b / 1024) KB" }
        return "\(b) B"
    }

    private var emptyHint: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(query.isEmpty ? "字幕库是空的" : "没有匹配的字幕")
                .font(.system(size: 14, weight: .bold))
                .foregroundColor(Theme.text)
            Text(query.isEmpty
                 ? "点上面「从「文件」导入」，一次可以选好几个 .srt / .ass。下好的字幕不用改文件名，导进来就能在这里认领给某一部片。"
                 : "换个关键词试试。")
                .font(.system(size: 12))
                .foregroundColor(Theme.dim)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 13).fill(Color.white.opacity(0.04)))
    }

    private var howTo: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("怎么用")
                .font(.system(size: 12, weight: .bold))
                .foregroundColor(Theme.gold.opacity(0.9))
            Text("· 从论坛下的 srt/ass 直接导进来，编码不管是 UTF-8 还是 GBK/Big5，都会自动转成正常中文（以前 GBK 的字幕导进来是一屏乱码）。")
            Text("· 文件名带番号、或者跟片名对得上的，开播自动挂，不用管。")
            Text("· 对不上的（论坛字幕经常只写「中字」两个字），点「指定给某一部片」，搜片名选中，以后这部片开播就自动挂它。")
            Text("· 轴偏了：点「提前 / 延后 0.5s」，存下来，以后开播自动按这个偏移走，不用每次手调。播放页右上角字幕面板里也能临时微调。")
        }
        .font(.system(size: 11.5))
        .foregroundColor(Theme.dim.opacity(0.7))
        .lineSpacing(2)
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 13).fill(Color.white.opacity(0.03)))
    }
}

// MARK: - 指定给哪部片

struct SubtitleBindSheet: View {
    let entry: SubtitleLibrary.Entry
    @ObservedObject private var lib = SubtitleLibrary.shared
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var candidates: [VideoItem] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let base = store.items
        guard !q.isEmpty else { return Array(base.prefix(60)) }
        let hit = base.filter {
            $0.displayTitle.lowercased().contains(q) || $0.code.lowercased().contains(q)
        }
        return Array(hit.prefix(120))
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                VStack(spacing: 12) {
                    Text("「\(entry.id)」要挂到哪一部片？")
                        .font(.system(size: 13))
                        .foregroundColor(Theme.dim)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 20)
                        .padding(.top, 8)

                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 13))
                            .foregroundColor(Theme.dim.opacity(0.7))
                        TextField("搜片名或番号", text: $query)
                            .font(.system(size: 14))
                            .foregroundColor(Theme.text)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.07)))
                    .padding(.horizontal, 16)

                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(candidates) { item in
                                Button {
                                    lib.bind(entry, to: item)
                                    dismiss()
                                } label: {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(item.displayTitle)
                                            .font(.system(size: 13.5, weight: .semibold))
                                            .foregroundColor(Theme.text)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.leading)
                                        HStack(spacing: 8) {
                                            if !item.code.isEmpty {
                                                Text(item.code)
                                                    .font(.system(size: 11, weight: .bold))
                                                    .foregroundColor(Theme.gold)
                                            }
                                            Text(item.sourceValue)
                                                .font(.system(size: 11))
                                                .foregroundColor(Theme.dim.opacity(0.75))
                                        }
                                    }
                                    .padding(11)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(RoundedRectangle(cornerRadius: 10)
                                        .fill(Color.white.opacity(0.05)))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 20)
                    }
                }
            }
            .navigationTitle("指定字幕")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("取消") { dismiss() }
                        .foregroundColor(Theme.gold)
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

// MARK: - 预览

struct SubtitlePreviewSheet: View {
    let entry: SubtitleLibrary.Entry
    let text: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                ScrollView {
                    Text(text.isEmpty ? "这条字幕读不出正文，可能是空文件或格式不对。" : text)
                        .font(.system(size: 14))
                        .foregroundColor(Theme.text)
                        .lineSpacing(5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(20)
                }
            }
            .navigationTitle(entry.id)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("关") { dismiss() }
                        .foregroundColor(Theme.gold)
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}
