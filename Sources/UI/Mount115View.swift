import SwiftUI

/// 115 挂载目录：在客户端里挑自己网盘的哪些文件夹进片库。
///
/// 这一页只管「扫哪些目录」；登录、列目录、取播放地址本来就在 App 里做，
/// 不经过服务器。挂上之后「同步片库」只走这些目录，不会再去扫全盘。
struct Mount115View: View {
    @Environment(\.dismiss) private var dismiss

    @State private var mounts: [CloudLibrary.MountPoint] = CloudLibrary.shared.mounts
    @State private var folders: [CloudFile] = []
    @State private var path: [(name: String, cid: String)] = [("根目录", "0")]
    @State private var loading = false
    @State private var autoLogging = false
    @State private var error: String?
    @State private var showVerify = false

    /// 后台静默登录的状态：这一页只把它显示出来，不要用户点任何东西
    @ObservedObject private var auto115 = Cloud115AutoLogin.shared

    private var currentCID: String { path.last?.cid ?? "0" }

    var body: some View {
        NavigationStack {
            List {
                mountedSection
                browseSection
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("挂载 115 目录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .task { await load() }
            .fullScreenCover(isPresented: $showVerify, onDismiss: {
                Task { await load() }
            }) {
                Cloud115VerifyView { showVerify = false }
            }
            .onChange(of: auto115.running) { running in
                guard !running, Cloud115.shared.isLoggedIn else { return }
                // 后台那轮登录刚收尾：自己重列一次，不用人点「重试」
                Task { await load() }
            }
        }
    }

    // MARK: - 已挂载

    private var mountedSection: some View {
        Section {
            if mounts.isEmpty {
                Text("还没挂载任何目录。\n下面是 115 根目录，点文件夹进去，挑到你要扫的那层点「挂载」。\n不挂也行——那会按库里常见的目录名（Lada / LTX / 4K无码）自动认。")
                    .font(.system(size: 12))
                    .foregroundColor(Theme.dim)
            } else {
                ForEach(mounts) { m in
                    HStack(spacing: 10) {
                        Image(systemName: "externaldrive.fill.badge.checkmark")
                            .font(.system(size: 14))
                            .foregroundColor(Theme.gold)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(m.name)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(Theme.text)
                                .lineLimit(1)
                            Text(m.src.isEmpty ? "自动归类" : m.src)
                                .font(.system(size: 10))
                                .foregroundColor(Theme.dim)
                        }
                        Spacer()
                        Button {
                            CloudLibrary.shared.unmount(cid: m.cid)
                            mounts = CloudLibrary.shared.mounts
                        } label: {
                            Text("取消挂载")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(Theme.gold)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        } header: {
            Text("已挂载 \(mounts.count) 个 · 只扫这些目录")
        }
    }

    // MARK: - 浏览 + 挂载

    private var browseSection: some View {
        Section {
            breadcrumbRow

            if loading {
                HStack(spacing: 8) {
                    ProgressView().tint(Theme.gold)
                    Text(autoLogging
                         ? (auto115.lastMessage.isEmpty ? "正在用已存账号登录 115…" : auto115.lastMessage)
                         : "正在列目录…")
                        .font(.system(size: 12))
                        .foregroundColor(Theme.dim)
                }
            } else if let error {
                VStack(alignment: .leading, spacing: 6) {
                    Text(Cloud115.plain(error))
                        .font(.system(size: 12))
                        .foregroundColor(Theme.dim)
                    if Cloud115.isVerifyTalk(error) {
                        // 115 要验证：给个真能去处的地方，别只放一颗「重试」
                        Button("去 115 验证") { showVerify = true }
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(Theme.gold)
                    }
                    Button("重试") { Task { await load() } }
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(Theme.gold)
                }
            } else if folders.isEmpty {
                Text("这个目录下没有子文件夹。\n如果片子直接放在这里，就挂这一层。")
                    .font(.system(size: 12))
                    .foregroundColor(Theme.dim)
            } else {
                ForEach(folders) { f in
                    folderRow(f)
                }
            }
        } header: {
            Text("115 目录")
        } footer: {
            Text("不用你登录：公开分享 / 不设限的目录不登也能列；私有目录会自动用包里存着的账号在后台登（不扫码、不输密码）。\n挂载得越具体越好：只挂放着片子的那几层，扫一遍快，也不容易被 115 限流。")
                .font(.system(size: 11))
                .foregroundColor(Theme.dim.opacity(0.8))
        }
    }

    private var breadcrumbRow: some View {
        HStack(spacing: 8) {
            if path.count > 1 {
                Button {
                    path.removeLast()
                    Task { await load() }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 11, weight: .bold))
                        Text("上一级")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundColor(Theme.gold)
                }
                .buttonStyle(.plain)
            }

            Text(path.map { $0.name }.joined(separator: " / "))
                .font(.system(size: 12))
                .foregroundColor(Theme.dim)
                .lineLimit(1)

            Spacer()

            // 当前这一层也挂上（片子直接放在这层时用）
            if !CloudLibrary.shared.isMounted(cid: currentCID) {
                Button {
                    CloudLibrary.shared.mount(cid: currentCID, name: path.last?.name ?? "115 目录")
                    mounts = CloudLibrary.shared.mounts
                } label: {
                    Text("挂这一层")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.black)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(Theme.gold))
                }
                .buttonStyle(.plain)
            } else {
                Text("这一层已挂")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Theme.gold)
            }
        }
    }

    private func folderRow(_ f: CloudFile) -> some View {
        HStack(spacing: 10) {
            Button {
                path.append((f.name, f.pickcode))
                Task { await load() }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 13))
                        .foregroundColor(Theme.gold.opacity(0.85))
                    Text(f.name)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(Theme.text)
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(Theme.dim.opacity(0.6))
                }
            }
            .buttonStyle(.plain)

            Spacer(minLength: 8)

            if CloudLibrary.shared.isMounted(cid: f.pickcode) {
                Text("已挂载")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Theme.gold)
            } else {
                Button {
                    CloudLibrary.shared.mount(cid: f.pickcode, name: f.name)
                    mounts = CloudLibrary.shared.mounts
                } label: {
                    Text("挂载")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(Theme.gold)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Capsule().stroke(Theme.gold.opacity(0.7), lineWidth: 1))
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - 数据

    private func load() async {
        loading = true
        error = nil
        defer { loading = false; autoLogging = false }
        do {
            // 没登录态也不推人去扫码：本机存的账号密码在这儿直接顶上，后台自己登
            if !Cloud115.shared.isLoggedIn {
                autoLogging = true
                let ok = await Cloud115.shared.prepareCloud(wait: 12, reason: "网盘挂载")
                if !ok, auto115.running {
                    // 还在登（填表提交要一会儿）：再给一轮，别让人看到「失败」四个字
                    _ = await Cloud115.shared.prepareCloud(wait: 20, reason: "网盘挂载")
                }
            }
            let result = try await Cloud115.shared.listFolder(cid: currentCID)
            folders = result.folders
            error = nil
        } catch {
            self.error = Cloud115.humanError(error)
        }
    }
}
