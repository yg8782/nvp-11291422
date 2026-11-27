import SwiftUI
import UIKit

/// XXXClub 专区页面。
///
/// 这一区不是「站上片单的镜像」，是「点开就看」的入口：
/// 卡片点一下 → 后台把 magnet 交给 115 离线 → 下完自动接上播放。
/// 顶上一排是演员合集（只列有 ≥2 部作品的），点一个就切到她的作品墙。
struct XxxClubView: View {
    @EnvironmentObject var store: AppStore
    @ObservedObject private var club = XxxClub.shared
    /// 站方人机验证状态（撞上挑战页时「过验证」那颗按钮会亮起来）
    @ObservedObject private var gate = SiteChallenge.shared

    @State private var playItem: VideoItem?
    /// 切到某位演员的作品墙（nil = 看整片墙）
    @State private var actorFilter: String?
    /// 正在提交/查询的那一条（防连点）
    @State private var busyHash: String?
    @State private var failure: String?
    /// 失败那条的磁力（弹窗里给「复制磁力」用，没下成时还能自己动手）
    @State private var failHash: String?
    @State private var only4K = XxxClub.only4K
    @State private var onlyStudios = XxxClub.onlyStudios
    /// 搜索框里的字（回车或点「搜索」才真去站上搜）
    @State private var query = ""
    @State private var coverLevel = KernelSettings.coverSize.rawValue
    /// 片墙一屏交给界面多少张。
    /// 以前是一次把四千多张卡全塞进 ForEach：光「备数据 + 网格记账」就要一两秒，
    /// 切进这一区那阵卡就是这么来的。现在先给 120 张，滑到底再要下一批。
    @State private var renderCap = NVDevice.compact ? 72 : 120
    /// 「本地已下载完成」那张清单
    @State private var showLocalDone = false
    /// 站点体检结果（「查站」那张纸）
    @State private var showDiag = false
    /// 人机验证页（站要你确认「是人类」时用）
    @State private var showVerify = false
    /// 图集（长按卡片看这一部的全套截图）
    @State private var gallery: XxxClub.Record? = nil
    /// 点开的「官网新片」（官网已发、站上还没搬来的那几场）
    @State private var officialPick: VGScene?

    var body: some View {
        VStack(spacing: 0) {
            topBar
            // 官网今天发的、站上还没搬来的片。
            // 以前这只是一条横向小缩略图条，用户说「新片根本没出现在卡片里」——
            // 现在并进片墙顶部，跟别的卡一样是大卡片（见 grid 里的 officialWall）。
            if actorFilter == nil, !club.searching, !club.actors.isEmpty { actorBar }
            content
        }
        .fullScreenCover(item: $playItem) { item in
            PlayerLaunch(item: item)
                .environmentObject(store)
        }
        .sheet(isPresented: $showLocalDone) {
            localDoneSheet
        }
        .sheet(isPresented: $showDiag) {
            diagSheet
        }
        .sheet(item: $gallery) { r in
            XxxClubGallery(record: r) { gallery = nil }
        }
        .sheet(isPresented: Binding(get: { officialPick != nil },
                                    set: { if !$0 { officialPick = nil } })) {
            if let s = officialPick { officialNewDetail(s) }
        }
        .sheet(isPresented: $showVerify) {
            SiteVerifyView(base: XxxClub.verifyBase) { ok in
                if ok { ToastHub.shared.show("验证过了，接着抓片") }
            }
        }
        // 抓取那边一撞上验证页，就把这一页自动摆出来（不用再自己去点顶栏那颗按钮）
        .onChange(of: gate.verifyRequest) { _ in
            if !showVerify { showVerify = true }
        }
        .alert("没下成", isPresented: Binding(
            get: { failure != nil },
            set: { if !$0 { failure = nil } }
        )) {
            Button("复制诊断") {
                UIPasteboard.general.string = diagnosticText()
                ToastHub.shared.show("诊断已复制，发给 Zaka 就能照着调")
                failure = nil
            }
            if let hash = failHash {
                Button("复制磁力") {
                    UIPasteboard.general.string = magnetText(hash)
                    ToastHub.shared.show("磁力已复制，可以自己粘到 115 云下载")
                    failure = nil
                }
            }
            Button("好", role: .cancel) { failure = nil }
        } message: {
            Text((failure ?? "") + "\n\n（点「复制诊断」把原文发我，我照着调）")
        }
        .task {
            // 进来的顺序很要紧：**先读服务器那份片单索引**（本地那份 JSON，几百毫秒上屏），
            // 只有索引也确实一条都没有，才去站上现场抓。
            // 以前是先看 cards 空不空、空了直接抓站 —— 索引还在读的时候 cards 当然是空的，
            // 于是每切进这一区都先跑一趟现场抓站，站又慢，就成了用户说的「切到这区卡很久」。
            await club.refreshFeedIfStale()
            club.refreshLocalDone()
            if club.cards.isEmpty { await club.feed() }
            // 服务器那份索引停在抓得到的那天（这站给机房 IP 回 502），
            // 用户的网络能进站 —— 所以再让本机自己补一趟。静默跑，6 小时最多一次。
            await club.autoFillIfStale()
            await club.harvest()
            // 收割完状态可能变了（刚下完一条），再对齐一次
            club.refreshLocalDone()
            // 主库里已经找不到、本机却记着「已下载完成」的那几条：去 115 问一句还在不在，
            // 在网盘里删掉的退回「点开就下」（不然卡片一辈子说已下载完成）
            await club.verifyStaleDone()
        }
        // 有没下完的条目就每 15 秒问一次 115；下完了这条 task 自己停
        .task(id: club.pendingCount) {
            guard club.pendingCount > 0 else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                if Task.isCancelled { break }
                await club.harvest()
            }
        }
        // 下完自动开播
        .onChange(of: club.readyItem?.id) { _ in
            guard let ready = club.readyItem else { return }
            club.readyItem = nil
            playItem = ready
        }
    }

    // MARK: - 官网新片（官网已发、站上还没搬）

    /// 用户原话：「今天官网新片客户端上根本就没更新，你看看官网就知道了」。
    ///
    /// 站上搬新片天生迟一两天。官网总账里已经有今天这场，就得先摆出来，
    /// 让人看见「今天确实有新片，只是站上还没资源」，而不是一片「停更」的样子。
    /// 官网新片那一排的标题（「今天官网发了 N 场 · 站上还没资源 M 部」）。
    /// 以前这里只有小缩略图，用户说「新片没出现在卡片里」——现在下面就是正经大卡。
    private func officialWallHeader(_ scenes: [VGScene]) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "sparkles")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(Theme.gold)
            Text("官网新片 \(scenes.count) 部 · 站上还没资源 \(scenes.filter { !club.officialOnWall($0) }.count) 部")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(Theme.gold)
            Spacer(minLength: 6)
            Text(club.officialTodayCount > 0 ? "今天官网发了 \(club.officialTodayCount) 场" : "官网今日已发")
                .font(.system(size: 10.5))
                .foregroundColor(Theme.dim)
                .lineLimit(1)
        }
    }

    /// 官网新片的卡片：跟片墙同一套横版大图规格（16:9），点开是这一场的详情。
    /// 这几部站上还没种子，点开只说明情况，不会假装能下。
    private func officialCard(_ s: VGScene) -> some View {
        Button { officialPick = s } label: {
            VStack(alignment: .leading, spacing: 7) {
                ZStack(alignment: .topLeading) {
                    CoverImage(url: URL(string: s.displayCover).map { CoverMirror.mapIfNeeded($0) },
                               corner: 12,
                               fallback: s.title,
                               vignette: true,
                               maxPixel: 900,
                               tallFit: true)
                        .aspectRatio(VGScene.wideAspect, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                    Text(club.officialOnWall(s) ? "已在片墙" : "站上还没资源")
                        .font(.system(size: 10, weight: .heavy))
                        .foregroundColor(club.officialOnWall(s) ? .black : Theme.text)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(club.officialOnWall(s)
                                    ? AnyView(Capsule().fill(Theme.gold))
                                    : AnyView(Capsule().fill(Color.black.opacity(0.72))))
                        .padding(7)
                }
                Text("\(s.series)  ·  \(s.date)")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Theme.gold.opacity(0.92))
                    .lineLimit(1)
                Text(s.title)
                    .font(.system(size: 13))
                    .foregroundColor(Theme.text)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .buttonStyle(.plain)
    }


    private func officialNewDetail(_ s: VGScene) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                CoverImage(url: URL(string: s.displayCover).map { CoverMirror.mapIfNeeded($0) },
                           corner: 10,
                           fallback: s.title,
                           vignette: false,
                           maxPixel: 500,
                           tallFit: true)
                    .frame(width: 96, height: 96 * 362 / 320)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                VStack(alignment: .leading, spacing: 5) {
                    Text(s.series)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(Theme.gold)
                    Text(s.title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(Theme.text)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("发行 \(s.date)")
                        .font(.system(size: 12))
                        .foregroundColor(Theme.dim)
                    if !s.models.isEmpty {
                        Text(s.models.joined(separator: " · "))
                            .font(.system(size: 11.5))
                            .foregroundColor(Theme.dim)
                            .lineLimit(3)
                    }
                }
                Spacer(minLength: 0)
            }
            Text("官网今天已经发了这一场，站上（XXXClub）还没搬资源，所以还下不了。搬来之后点顶栏「更新片单」，它就会进片墙。")
                .font(.system(size: 12))
                .foregroundColor(Theme.dim)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                officialPick = nil
            } label: {
                Text("知道了")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Theme.gold)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(RoundedRectangle(cornerRadius: 10).stroke(Theme.gold.opacity(0.5)))
            }
            .buttonStyle(.plain)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.bg.ignoresSafeArea())
    }

    // MARK: - 顶栏

    /// 顶栏那行小字：片单里站上收录到哪天 + 本机直连抓回来的结论。
    private var sourceLine: String {
        var parts: [String] = []
        if !club.newestSiteDay.isEmpty {
            parts.append("片单里站上收录到 \(club.newestSiteDay)")
        }
        if !club.siteNote.isEmpty { parts.append(club.siteNote) }
        return parts.joined(separator: " · ")
    }

    private var topBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                if let actor = actorFilter {
                    Button {
                        actorFilter = nil
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 12, weight: .bold))
                            Text("全部")
                                .font(.system(size: 12.5, weight: .medium))
                        }
                        .foregroundColor(Theme.gold)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(Theme.gold.opacity(0.12))
                        )
                    }
                    .buttonStyle(.plain)

                    Text(actor)
                        .font(.system(size: 16, weight: .bold))
                        .foregroundColor(Theme.text)
                        .lineLimit(1)
                    Text("\(shown.count) 部")
                        .font(.system(size: 12))
                        .foregroundColor(Theme.dim)
                } else {
                    Text(club.searching ? "搜索：\(club.searchKeyword)" : "XXXClub 4K 片墙")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundColor(Theme.text)
                        .lineLimit(1)
                    Text(club.searching
                         ? club.searchSummary
                         : club.overview)
                        .font(.system(size: 12))
                        .foregroundColor(Theme.dim)
                        .lineLimit(1)
                }

                Spacer(minLength: 0)

                if busyHash != nil {
                    HStack(spacing: 6) {
                        ProgressView().scaleEffect(0.7).tint(Theme.gold)
                        Text("提交中…")
                            .font(.system(size: 11.5))
                            .foregroundColor(Theme.dim)
                    }
                }

                FilterChip(title: only4K ? "只收 4K" : "全部画质", selected: only4K) {
                    only4K.toggle()
                    XxxClub.only4K = only4K
                }

                FilterChip(title: onlyStudios ? "只看 8 系列" : "所有厂商", selected: onlyStudios) {
                    onlyStudios.toggle()
                    XxxClub.onlyStudios = onlyStudios
                }

                Button {
                    Task { await club.refreshFeed(force: true) }
                } label: {
                    Text(club.feedLoading ? "更新中…" : "更新片单")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(Theme.gold)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(Theme.gold.opacity(0.12))
                                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .stroke(Theme.gold.opacity(0.28), lineWidth: 1))
                        )
                }
                .buttonStyle(.plain)
                .disabled(club.running)

                Button {
                    Task { await club.feed(more: true) }
                } label: {
                    Text("再抓一批")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundColor(Theme.dim)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(Color.white.opacity(0.06))
                        )
                }
                .buttonStyle(.plain)
                .disabled(club.running)

                // 服务器抓不到这个站（机房 IP 被挡），用户的网络能进 ——
                // 这颗按钮走的是本机直连，抓完把「站上这批最新日期」写在下面那行。
                Button {
                    Task { await club.refreshFromDevice(detail: 27, budget: 150) }
                } label: {
                    Text(club.running ? "抓取中…" : "本机补最新")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundColor(Theme.dim)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(Color.white.opacity(0.06))
                        )
                }
                .buttonStyle(.plain)
                .disabled(club.running)

                // 抓不到片时最需要的不是「再试一次」，而是「到底卡在哪」。
                // 这个按钮把每个候选域名打开一遍，把页面自己写的东西摆出来。
                Button {
                    Task {
                        await club.diagnose()
                        showDiag = true
                    }
                } label: {
                    Text(club.running ? "…" : "查站")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundColor(Theme.dim)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(Color.white.opacity(0.06))
                        )
                }
                .buttonStyle(.plain)
                .disabled(club.running)

                // Cloudflare 那种「确认一下是人类」：抓取容器是离屏的，
                // 要真点一下的页面在离屏容器里点不到，只能摆到台前来。
                Button {
                    showVerify = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark.shield")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text("过验证")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .foregroundColor(gate.challengeSeen ? Theme.gold : Theme.dim)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(gate.challengeSeen
                                  ? Theme.gold.opacity(0.14) : Color.white.opacity(0.06))
                            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .stroke(Theme.gold.opacity(gate.challengeSeen ? 0.34 : 0), lineWidth: 1))
                    )
                }
                .buttonStyle(.plain)
            }

            // 站上到底有没有新片。这行是本机直连抓回来的结论 ——
            // 「App 没去更」和「站上真的没发」以前在界面上长得一模一样，就靠它分开。
            if !club.siteNote.isEmpty || !club.newestSiteDay.isEmpty {
                HStack(spacing: 5) {
                    Image(systemName: "antenna.radiowaves.left.and.right")
                        .font(.system(size: 9.5))
                    Text(sourceLine)
                        .font(.system(size: 10.5))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .foregroundColor(Theme.dim.opacity(0.9))
            }

            searchRow

            // 找人时：她的片常散在好几页里，一页只能捞到几部。
            // 「再搜几页」从上次停下的下一页接着翻，不会把已经拿到的重来一遍。
            if club.searching, club.canSearchMore, !club.searchName.isEmpty {
                HStack(spacing: 8) {
                    Button {
                        Task { await club.searchMore() }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.down.circle")
                                .font(.system(size: 11.5, weight: .semibold))
                            Text(club.running ? "翻页中…" : "再搜几页")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundColor(Theme.gold)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(Theme.gold.opacity(0.12))
                                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .stroke(Theme.gold.opacity(0.28), lineWidth: 1))
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(club.running)

                    Text("她的片常散在后几页，翻到底为止")
                        .font(.system(size: 11))
                        .foregroundColor(Theme.dim.opacity(0.8))
                }
            }
            if !club.searching, actorFilter == nil, !club.cards.isEmpty {
                studioBar
            }

            // 已经在本地下好（「欧美TVB」区能直接播）的那批，片墙不再给「点开就下」的卡，
            // 位置就留这一条汉字说明 —— 不说明的话看着就像「片少了」。
            if !club.localDone.isEmpty, !club.searching, actorFilter == nil {
                localDoneBar
            }

            // 没对上的那几部：认不出来就摆明白，不让用户对着「明明下好了还挂在墙上」干瞪眼。
            if !club.matchMisses.isEmpty, !club.searching, actorFilter == nil {
                matchMissBar
            }

            if !club.lastNote.isEmpty {
                Text(club.lastNote)
                    .font(.system(size: 11.5))
                    .foregroundColor(Theme.dim.opacity(0.85))
            }
            if club.pendingCount > 0, actorFilter == nil {
                Text("有 \(club.pendingCount) 部在 115 离线中，下完会自动接上播放（离开这一页也会继续）")
                    .font(.system(size: 11.5))
                    .foregroundColor(Theme.gold.opacity(0.75))
            }
        }
        .padding(.horizontal, 26)
        .padding(.vertical, 12)
    }

    // MARK: - 本地已下载完成

    /// 一条汉字提示：这批已经下好了，不在片墙上再挂一遍「点开就下」。
    private var localDoneBar: some View {
        Button {
            showLocalDone = true
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(Theme.gold)
                Text("\(club.localDone.count) 部本地已下载完成 · 已收进「欧美TVB」区")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(Theme.gold.opacity(0.92))
                    .lineLimit(1)
                Spacer(minLength: 0)
                Text("查看")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(Theme.gold)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Theme.gold.opacity(0.10))
                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .stroke(Theme.gold.opacity(0.25), lineWidth: 1))
            )
        }
        .buttonStyle(.plain)
    }

    /// 「还有 N 部没对上」：片墙上这几部在主库里没认出来。
    /// 点开能看是哪几部、115 里最像的是哪条、差在哪 —— 认不出来要看得见原因。
    private var matchMissBar: some View {
        Button {
            showLocalDone = true
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Theme.dim.opacity(0.9))
                Text("还有 \(club.matchMisses.count) 部没对上本地库 · 点开看是哪几部")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.dim)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundColor(Theme.dim.opacity(0.6))
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color.white.opacity(0.04))
                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .stroke(Color.white.opacity(0.08), lineWidth: 1))
            )
        }
        .buttonStyle(.plain)
    }

    private var localDoneSheet: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("本地已下载完成")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundColor(Theme.text)
                    Text("这几部已经下到 115、转成直链了，所以从 XXXClub 片墙撤下来，收进「欧美TVB」区。点一下直接播。")
                        .font(.system(size: 11.5))
                        .foregroundColor(Theme.dim)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Button {
                    showLocalDone = false
                } label: {
                    Text("关闭")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundColor(Theme.dim)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 12)

            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(club.localDone) { row in
                        Button {
                            let item = row.item
                            showLocalDone = false
                            // 面板收掉之后再开播放 —— 同一帧里既关面板又弹全屏，
                            // 全屏那一下会被吞掉（面板正在消失，没接住这次 present）。
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                playItem = item
                            }
                        } label: {
                            localDoneRow(row)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 14)

                if !club.matchMisses.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("还有 \(club.matchMisses.count) 部没对上")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(Theme.dim)
                        Text("这几部在主库里没找到同一条，所以还挂在片墙上。看一下是不是片名或厂牌对不上 —— 确认是同一条的话，把下面这段发给 Zaka 就能调。")
                            .font(.system(size: 11))
                            .foregroundColor(Theme.dim.opacity(0.85))
                            .fixedSize(horizontal: false, vertical: true)
                        ForEach(club.matchMisses) { miss in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(miss.title)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundColor(Theme.text.opacity(0.9))
                                    .lineLimit(2)
                                Text(miss.reason)
                                    .font(.system(size: 10.5))
                                    .foregroundColor(Theme.dim.opacity(0.85))
                                    .fixedSize(horizontal: false, vertical: true)
                                if !miss.bestTitle.isEmpty {
                                    Text("115 里最像的：\(miss.bestTitle)")
                                        .font(.system(size: 10.5))
                                        .foregroundColor(Theme.dim.opacity(0.6))
                                        .lineLimit(2)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(9)
                            .background(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .fill(Color.white.opacity(0.035))
                            )
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 14)
                }
            }

            Button {
                goEuTVB()
            } label: {
                Text("去「欧美TVB」区看")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Theme.gold)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(Theme.gold.opacity(0.12))
                            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .stroke(Theme.gold.opacity(0.28), lineWidth: 1))
                    )
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 20)
            .padding(.bottom, 20)
        }
        .background(Theme.bg.ignoresSafeArea())
    }

    // MARK: - 站点体检

    /// 抓不到片时的那张纸：每个候选域名打开后是什么样，原样列出来，可一键复制。
    private var diagSheet: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("站点体检")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundColor(Theme.text)
                    Text("每一行都是一个候选地址打开后的真实情况。抓不到片常见的三种：域名换了、站把请求挡了、站自己挂了——这几种在页面上长得不一样，逐行看就知道是哪一种。")
                        .font(.system(size: 11.5))
                        .foregroundColor(Theme.dim)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Button {
                    showDiag = false
                } label: {
                    Text("关闭")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundColor(Theme.dim)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 12)

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if club.diag.isEmpty {
                        Text("还没跑过体检。关掉这张纸，点顶上的「查站」。")
                            .font(.system(size: 11.5))
                            .foregroundColor(Theme.dim)
                    } else {
                        ForEach(Array(club.diag.enumerated()), id: \.offset) { pair in
                            Text(pair.element)
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundColor(Theme.text.opacity(0.88))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 16)
            }

            HStack(spacing: 10) {
                Button {
                    UIPasteboard.general.string = diagText
                    ToastHub.shared.show("体检结果已复制，发我就照这个查")
                } label: {
                    Text("复制体检结果")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(Theme.gold)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .fill(Theme.gold.opacity(0.12))
                                .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .stroke(Theme.gold.opacity(0.28), lineWidth: 1))
                        )
                }
                .buttonStyle(.plain)

                Button {
                    Task { await club.diagnose() }
                } label: {
                    Text(club.running ? "查着…" : "再查一次")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(Theme.dim)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .fill(Color.white.opacity(0.06))
                        )
                }
                .buttonStyle(.plain)
                .disabled(club.running)
            }
            .padding(.horizontal, 20)
            .padding(.top, 10)
            .padding(.bottom, 22)
        }
        .background(Theme.bg.ignoresSafeArea())
    }

    private var diagText: String {
        var s = "【夜匣 · 站点体检】\n"
        s += club.diag.isEmpty ? "（没有结果）" : club.diag.joined(separator: "\n")
        return s
    }

    private func localDoneRow(_ row: XxxClubLocalDone) -> some View {
        HStack(spacing: 12) {
            CoverImage(url: URL(string: row.cover).map { CoverMirror.mapIfNeeded($0) },
                       corner: 8,
                       fallback: row.title,
                       vignette: false,
                       maxPixel: 220,
                       tallFit: false)
                .frame(width: 104, height: 59)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 4) {
                Text(row.title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(Theme.text)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                HStack(spacing: 6) {
                    Text(row.studio.isEmpty ? "欧美TVB" : row.studio)
                        .font(.system(size: 10.5))
                        .foregroundColor(Theme.dim)
                    if !row.date.isEmpty {
                        Text(row.date)
                            .font(.system(size: 10.5))
                            .foregroundColor(Theme.dim.opacity(0.75))
                    }
                }
                Text(row.item.source == "115" ? "本地已下载完成 · 点开直接播" : "本地已下载完成")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(Theme.gold.opacity(0.9))
            }
            Spacer(minLength: 0)
            Image(systemName: "play.circle.fill")
                .font(.system(size: 21))
                .foregroundColor(Theme.gold)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color.white.opacity(0.05))
                .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(Color.white.opacity(0.07), lineWidth: 1))
        )
    }

    /// 切去「欧美TVB」区。先把清单收掉再切 —— 直接切的话，
    /// 正在展示的这块面板会挂在一个已经不在屏幕上的页面里。
    private func goEuTVB() {
        showLocalDone = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            store.section = .home
            store.category = .eutvb
        }
    }

    // MARK: - 搜索行

    /// 站内搜索：直接问站上「有没有这个关键词」，不用在片墙里一行行翻。
    /// 演员名照站上拼写（Melissa Stratton），厂牌用英文（Blacked / Vixen），片名片段也行。
    private var searchRow: some View {
        HStack(spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(Theme.dim)
                TextField("搜演员名 / 厂牌 / 片名，也能粘详情页链接或磁力", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .foregroundColor(Theme.text)
                    .disabled(club.running)
                    .autocorrectionDisabled(true)
                    .textInputAutocapitalization(.never)
                    .submitLabel(.search)
                    .onSubmit { runSearch() }
                if !query.isEmpty {
                    Button {
                        query = ""
                        if club.searching { club.clearSearch() }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundColor(Theme.dim.opacity(0.8))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color.white.opacity(0.06))
                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .stroke(Theme.gold.opacity(0.18), lineWidth: 1))
            )

            Button {
                runSearch()
            } label: {
                Text(club.running ? "忙…" : searchActionTitle)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(Theme.gold)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(Theme.gold.opacity(0.12))
                    )
            }
            .buttonStyle(.plain)
            .disabled(club.running || query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            // 索引里搜到的是「本地的这份片单」；没在里面的，再点一下去站上找。
            if club.searching, club.lastNote.hasPrefix("索引里搜到") {
                Button {
                    let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !q.isEmpty else { return }
                    Task { await club.searchSite(q) }
                } label: {
                    Text("站上再搜")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(Theme.dim)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(Color.white.opacity(0.06))
                        )
                }
                .buttonStyle(.plain)
                .disabled(club.running)
            }

            if club.searching {
                Button {
                    query = ""
                    club.clearSearch()
                } label: {
                    Text("退出搜索")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(Theme.dim)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(Color.white.opacity(0.06))
                        )
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var searchActionTitle: String {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.lowercased().hasPrefix("magnet:?") { return "加这条磁力" }
        if Self.isDetailLink(q) { return "加这一条" }
        return "搜索"
    }

    private func runSearch() {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !club.running else { return }
        actorFilter = nil
        if Self.isDetailLink(q) || q.lowercased().hasPrefix("magnet:?") {
            Task { await club.addLink(q) }
        } else {
            Task { await club.search(q) }
        }
    }

    /// 粘的是链接就不是关键词：详情页链接只加那一条，不用整页去搜。
    private static func isDetailLink(_ s: String) -> Bool {
        let l = s.lowercased()
        guard l.hasPrefix("http://") || l.hasPrefix("https://") else { return false }
        return l.contains("/torrents/details/") || (l.contains("/torrents/") && l.contains("/details"))
    }

    // MARK: - 演员合集

    private var actorBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 14) {
                ForEach(club.actors) { actor in
                    Button {
                        actorFilter = actor.name
                    } label: {
                        VStack(spacing: 5) {
                            CoverImage(url: URL(string: actor.cover).map { CoverMirror.mapIfNeeded($0) },
                                       corner: 24,
                                       fallback: actor.name,
                                       vignette: false,
                                       maxPixel: 140,
                                       tallFit: true)
                                .frame(width: 48, height: 48)
                                .clipShape(Circle())
                                .overlay(Circle().stroke(Theme.gold.opacity(0.3), lineWidth: 1))
                            Text(actor.name)
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundColor(Theme.text.opacity(0.9))
                                .lineLimit(1)
                                .frame(maxWidth: 82)
                            Text("\(actor.count) 部")
                                .font(.system(size: 9.5))
                                .foregroundColor(Theme.dim.opacity(0.8))
                        }
                        .frame(width: 82)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 26)
            .padding(.bottom, 10)
        }
    }

    // MARK: - 网格

    private var shown: [VideoItem] {
        if let actor = actorFilter { return club.memberCards(for: actor) }
        if club.searching { return club.searchCards }
        // 最后一道闸：顶栏说「N 部本地已下载完成」，墙上就不许还挂着那几条。
        // 卡片本身已经在 makeCard 里滤过一遍，这里再挡一道 ——
        // 重建慢一拍、或者判等写漏一处，用户看到的就是「明明下好了还挂在墙上」（v308 就这样）。
        // 顶栏说「N 部本地已下载完成」，所以「全部」这一档不重复挂它们。
        // 但选了某一家（系列）就不躲：他点 Tushy 是想看这个系列都有什么，
        // 下过的更该在，卡片自己会写「本地已下载完成」。
        // 以前这里一律滤掉 —— 115 里下过的那批片一多，这一格就整片空白
        // （用户撞上的「Tushy 没片」就是这么来的）。
        let done = club.localDoneHashes
        var list = club.cards
        if !done.isEmpty, club.boardStudio.isEmpty {
            list = list.filter { item in
                let raw = item.id.hasPrefix("xc:") ? String(item.id.dropFirst(3)) : item.id
                return !done.contains(raw)
            }
        }
        // 按厂商看：片墙本来是混排的，选了某一家就只给这一家。
        if !club.boardStudio.isEmpty {
            list = list.filter { $0.studio == club.boardStudio }
        }
        // 用户在主屏「移除」过的片：墙上也不再挂（跟新片榜 / 各专区同一份名单）
        // 一条都没移除过的人(大多数)直接跳过这趟:这面墙四千多张卡,
        // 每张都算一次「藏没藏」,切进这区就是那阵卡。
        if store.hasHiddenAny { list = list.filter { !store.isHiddenItem($0) } }
        return list
    }

    /// 8 大厂筛选条。每家后面跟一个数字 —— 写着 0 的那家就是这趟没抓到新片的，
    /// 一眼能看出缺的是哪家，不用在混排的墙里数。
    private var studioBar: some View {
        let counts = club.studioCounts()
        let total = counts.reduce(0) { $0 + $1.count }
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                studioChip("全部", total, on: club.boardStudio.isEmpty) {
                    club.boardStudio = ""
                }
                ForEach(counts, id: \.studio) { row in
                    studioChip(row.studio, row.count, on: club.boardStudio == row.studio) {
                        club.boardStudio = (club.boardStudio == row.studio) ? "" : row.studio
                    }
                }
            }
            .padding(.horizontal, 1)
            .padding(.vertical, 2)
        }
    }

    private func studioChip(_ name: String, _ count: Int, on: Bool,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(name)
                    .font(.system(size: 15, weight: on ? .semibold : .regular))
                    .lineLimit(1)
                Text("\(count)")
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                    .foregroundColor(on ? Theme.gold : Theme.dim.opacity(count == 0 ? 0.5 : 0.8))
            }
            .foregroundColor(on ? Theme.gold : Theme.text.opacity(count == 0 ? 0.45 : 0.8))
            // 手指点得到的尺寸：横向 16、纵向 11，整颗高 ≈ 44（老 iPad 上原来只有 26 高，
            // 用户反馈「图标太小，手点不到」）。整块都要吃点击，不能只有字那一小块。
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(on ? Theme.gold.opacity(0.14) : Color.white.opacity(0.05))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(on ? Theme.gold.opacity(0.45) : Color.white.opacity(0.07), lineWidth: 1))
            )
        }
        .buttonStyle(.plain)
    }

    private var emptyTitle: String {
        if club.searching {
            if !club.searchName.isEmpty, club.searchFiltered > 0 {
                return "站上没有「\(club.searchName)」的片"
            }
            return "没搜到「\(club.searchKeyword)」"
        }
        if actorFilter == nil, !club.boardStudio.isEmpty {
            return "「\(club.boardStudio)」这边没片"
        }
        return actorFilter == nil ? "片墙还空着" : "这位还没有别的片"
    }

    private var emptyDetail: String {
        if club.searching {
            if !club.searchName.isEmpty, club.searchFiltered > 0 {
                return "站上按这个词给了 \(club.searchFiltered) 条，但没有一条的演员表 / 片名对得上「\(club.searchName)」——\n那些是别人主演、只有关键词沾边的，已经全部滤掉，没有硬塞给你。\n换个写法再试：名字照站上拼（Jessi Rae），或者干脆只搜姓氏 + 厂牌。"
            }
            return "站上这个关键词没出条目。换个写法试试：\n演员名照站上拼写（如 Melissa Stratton），厂牌用英文（Blacked / Vixen / Tushy），也可以只搜片名里的一两个词。"
        }
        if actorFilter != nil { return "她在这个站上目前只查到 1 部。" }
        if !club.boardStudio.isEmpty {
            return "索引里这个系列一条都没剩下（要么没抓到，要么对不上官网场景）。\n点顶栏「更新片单」刷一次；还空就点「再抓一批」去站上补。这个系列这几天确实没上新也有可能。"
        }
        if !club.localDone.isEmpty {
            return "片墙上这批都已经下载完成、收进「欧美TVB」区了（上面那条点开就能看）。\n想找新片就点「更新片单」再去站上抓一批。"
        }
        if onlyStudios {
            return "点上面的「更新片单」去站上抓一批 4K 新片。\n现在开着「只看 8 大厂」，杂牌会被滤掉；想连杂牌一起看，把那个开关关掉再抓。"
        }
        return "点上面的「更新片单」去站上抓一批 4K 新片。\n卡片点一下就会自动丢进 115 离线，下完接上播放。"
    }

    private var emptyAction: String {
        if club.searching { return "退出搜索" }
        return actorFilter == nil ? "更新片单" : "看全部"
    }

    private var content: some View {
        // 这一页每画一次 body，`shown` 以前会被问五六遍（三个 if 判断 + 网格 + 底部按钮），
        // 每一遍都是拿四千多条重筛一遍。A10X 上这就是「一进来先僵一下」。
        // 现在一次算好，往下传。
        let list = shown
        return Group {
            if club.running && list.isEmpty {
                VStack(spacing: 14) {
                    ProgressView().tint(Theme.gold).scaleEffect(1.2)
                    Text(club.phase.isEmpty ? "正在抓片单…" : club.phase)
                        .font(.system(size: 13))
                        .foregroundColor(Theme.dim)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if list.isEmpty {
                EmptyStateView(icon: "bolt.horizontal.circle",
                               title: emptyTitle,
                               detail: emptyDetail,
                               actionTitle: emptyAction) {
                    if club.searching {
                        query = ""
                        club.clearSearch()
                    } else if actorFilter == nil {
                        Task { await club.feed() }
                    } else {
                        actorFilter = nil
                    }
                }
            } else {
                grid(list)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func grid(_ list: [VideoItem]) -> some View {
        GeometryReader { geo in
            let cards = Array(list.prefix(renderCap))
            // 这一面墙至少按「大」档摆：用户连着两版说「封面要求大封面还是没改」，
            // 而他那台机器上存着的还是老默认「中」——不抬这一档，改多少遍他都看不见变化。
            // 手动挑过「大」的照旧；挑「小」也按大档摆，片墙本来就是看图的地方。
            let picked = KernelSettings.CoverSize(rawValue: coverLevel) ?? .large
            let cover: KernelSettings.CoverSize =
                picked.rawValue < KernelSettings.CoverSize.large.rawValue ? .large : picked
            let gap = cover.gap
            // 这一面墙全是欧美片：卡片按官网横版剧照的规格(1256×704 -> 16:9)摆。
            // 2026-11-26：列宽再放大一档（用户：「封面要求大封面还是没改」）——
            // 中号 300 → 344，12.9 寸横屏一排从 4 张变 3 张，封面明显大一圈。
            let columnWidth = cover.wideColumnWidth * 1.15
            let cols = max(2, Int((geo.size.width - 52 + gap) / columnWidth))
            let cardPx = ((geo.size.width - 52 - CGFloat(max(0, cols - 1)) * gap)
                          / CGFloat(max(1, cols))) * UIScreen.main.scale
            // 卡比小图档大就直接要原图（详情页那张 1920×1080），别糊。
            let wantBigCover = cardPx > 620
            // 官网已发、站上还没搬来的那几场：摆进片墙顶部当卡片（不是小缩略图）。
            let official: [VGScene] = (actorFilter == nil && !club.searching)
                ? Array(club.officialNewScenes.prefix(8)) : []
            ScrollView {
                VStack(spacing: 12) {
                    if !official.isEmpty {
                        officialWallHeader(official)
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: gap),
                                                 count: cols),
                                  alignment: .leading,
                                  spacing: 22) {
                            ForEach(official, id: \.id) { s in
                                officialCard(s)
                            }
                        }
                        .padding(.horizontal, 26)
                        .padding(.bottom, 4)
                    }
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: gap), count: cols),
                              alignment: .leading,
                              spacing: 24) {
                        ForEach(cards) { item in
                            VideoCard(item: item,
                                      coverURL: store.coverURL(for: item, thumb: !wantBigCover),
                                      record: store.record(for: item),
                                      isFavorite: store.isFavorite(item),
                                      titleSize: cover.titleFont,
                                      coverWide: false,
                                      brand: nil,
                                      zoneAspect: VGScene.portraitAspect,
                                      isNew: false,
                                      tapped: { tap(item) },
                                      onFav: { store.toggleFavorite(item) },
                                      canRemove: true,
                                      onRemove: {
                                          guard store.hideEverywhere(item) > 0 else { return }
                                          ToastHub.shared.show("已移除（顶栏「已隐藏」那里能恢复）")
                                      })
                                .contextMenu {
                                    if let r = club.record(for: item) {
                                        Button {
                                            gallery = r
                                        } label: {
                                            Label("看图集（\(XxxClub.pictures(of: r).count) 张）",
                                                  systemImage: "photo.on.rectangle.angled")
                                        }
                                    }
                                }
                        }
                    }
                    .padding(.horizontal, 26)

                    if list.count > cards.count {
                        Button {
                            renderCap = min(renderCap + 120, list.count)
                        } label: {
                            Text("再看一批（还有 \(list.count - cards.count) 部）")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(Theme.gold)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(Theme.card)
                                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .padding(.horizontal, 26)
                    }
                }
                .padding(.bottom, 36)
            }
            .refreshable { await club.feed(more: false) }
            // 片墙的图是站上详情页那张原图直链（imgxclub / imgtraffic），
            // 不用再走「站上封面目录」那套补图队列 —— 那套对这批 id（infohash）
            // 一定查不到，白占四个下载槽，别的区的图跟着一起慢。
            .onChange(of: club.boardStudio) { _ in renderCap = 120 }
            .onChange(of: actorFilter) { _ in renderCap = 120 }
        }
    }

    // MARK: - 点卡片

    private func tap(_ item: VideoItem) {
        // 已经在 115 里 → 直接用现成的 115 播放链开播
        if item.source == "115" {
            // 主库（「欧美TVB」区）里就有这份：直接开播，不为一张正常的卡多等一次请求。
            // 主库里找不到（片墙上这张是「本机说下完了、片单里却没它」）→ 先问一句 115：
            // 文件其实被删了就走重新下，别点开一路黑屏报错、回来还写着「已下载完成」。
            if let r = club.record(for: item), !XxxClub.isLocalDone(r) {
                guard busyHash == nil else { return }
                busyHash = r.infohash
                Task {
                    let outcome = await club.request(infohash: r.infohash)
                    busyHash = nil
                    switch outcome {
                    case .ready(let playable):
                        playItem = playable
                    case .queued(let note):
                        ToastHub.shared.show("115 里那份已经删了，重新下 · \(note)")
                    case .failed(let message):
                        failHash = r.infohash
                        failure = message
                    }
                }
                return
            }
            playItem = item
            return
        }
        guard busyHash == nil else { return }
        let hash = item.id.hasPrefix("xc:") ? String(item.id.dropFirst(3)) : item.id
        busyHash = hash

        Task {
            let outcome = await club.request(infohash: hash)
            busyHash = nil
            switch outcome {
            case .ready(let playable):
                playItem = playable
            case .queued(let note):
                ToastHub.shared.show("\(note) · 下完自动开播")
            case .failed(let message):
                failHash = hash
                failure = message
            }
        }
    }

    // MARK: - 诊断

    /// 失败的原始回执（哪个接口、HTTP 几、115 回了什么），一眼能看出卡在哪一层
    private func diagnosticText() -> String {
        var lines: [String] = []
        if let hash = failHash {
            lines.append("条目：\(hash)")
            if let r = XxxClub.shared.records.first(where: { $0.infohash.lowercased() == hash.lowercased() }) {
                lines.append("片名：\(r.title)")
                lines.append("提交时间：\(r.submittedAt > 0 ? "\(Int(r.submittedAt))" : "没提交上")")
            }
        }
        lines.append("报错：\(failure ?? "-")")
        // 提交和查列表是两次请求，回执分开列：提交被拒的证据别被后面的列表请求冲掉
        let submitTrace = Cloud115Offline.shared.lastSubmitTrace
        let listTrace = Cloud115Offline.shared.lastTrace
        lines.append("提交回执：\(submitTrace.isEmpty ? "没记录到" : submitTrace)")
        if !listTrace.isEmpty, listTrace != submitTrace {
            lines.append("列表回执：\(listTrace)")
        }
        lines.append("115 登录：\(Cloud115.shared.isLoggedIn ? "已登录" : "没登录")")
        let v = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "?"
        let b = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "?"
        lines.append("版本：\(v) (\(b))")
        return lines.joined(separator: "\n")
    }

    private func magnetText(_ hash: String) -> String {
        if let r = XxxClub.shared.records.first(where: { $0.infohash.lowercased() == hash.lowercased() }) {
            return r.magnet
        }
        return ""
    }
}

// MARK: - 图集

/// 一部片的整套图：封面 + 详情页那几张截图。
///
/// 以前的片墙一条只存一张封面，所以「点开永远是那张图」。
/// 索引里现在带的是详情页的全套截图，这里整张铺开看。
struct XxxClubGallery: View {
    let record: XxxClub.Record
    var close: () -> Void

    private var pics: [String] { XxxClub.pictures(of: record) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(record.title)
                        .font(.system(size: 14, weight: .bold))
                        .foregroundColor(Theme.text)
                        .lineLimit(2)
                    // 日期分两个说清楚：片名 / 站上标题里那串 "26 11 24" 是**站上收录的日子**，
                    // 不是片子哪年出的。以前只显示一个日期，用户就会觉得「写着 11 月，
                    // 点开怎么是 23 年的」。现在「发行」和「站上收录」各占一个位置，
                    // 差多少年一眼就看得出来。
                    Text("\(pics.count) 张 · \(XxxClub.studioName(record).isEmpty ? "XXXClub" : XxxClub.studioName(record))"
                         + (record.date.isEmpty ? "" : " · 发行 \(record.date)")
                         + ((record.addedAt ?? "").isEmpty ? "" : " · 站上收录 \(record.addedAt!)"))
                        .font(.system(size: 11.5))
                        .foregroundColor(Theme.dim)
                }
                Spacer(minLength: 0)
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(Theme.dim)
                        .padding(9)
                        .background(Circle().fill(Color.white.opacity(0.07)))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 10)

            ScrollView {
                VStack(spacing: 14) {
                    ForEach(Array(pics.enumerated()), id: \.offset) { i, url in
                        VStack(alignment: .leading, spacing: 5) {
                            AsyncImage(url: URL(string: url)) { phase in
                                switch phase {
                                case .success(let img):
                                    img.resizable().scaledToFit()
                                case .failure(_):
                                    ZStack {
                                        Color.white.opacity(0.05)
                                        Text("这张没取到")
                                            .font(.system(size: 12))
                                            .foregroundColor(Theme.dim)
                                    }
                                    .frame(height: 180)
                                default:
                                    ZStack {
                                        Color.white.opacity(0.04)
                                        ProgressView().scaleEffect(0.8).tint(Theme.gold)
                                    }
                                    .frame(height: 220)
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            Text(i == 0 ? "封面" : "截图 \(i)")
                                .font(.system(size: 10.5))
                                .foregroundColor(Theme.dim.opacity(0.8))
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 26)
            }
        }
        .background(Theme.bg.ignoresSafeArea())
    }
}
