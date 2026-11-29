import SwiftUI
import Combine
import UIKit
import UniformTypeIdentifiers

/// 这次装的到底是哪一版。
///
/// 用户连报两轮「跟老版本一样」，光靠设置里那一行对不上——那得点进去翻。
/// 现在首屏顶栏就挂一颗小标，眼睛扫一下就够：没这标 = 装的不是这版。
enum AppBuildStamp {
    static var version: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "?"
    }
    static var number: String {
        (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "?"
    }
    /// 顶栏那颗标念的东西（版本 + 构建号）
    static var short: String { "v\(version) · \(number)" }
    /// 「装完第一次打开」那条提示条的钥匙
    static let seenKey = "nv.seen.build"
}

/// 主屏。布局照网页夜匣来：顶栏（品牌 + 搜索 + 收藏/历史/排行）、分类条、
/// 筛选条、区块标题 + 卡片网格。iPad 横屏一行排开，竖屏分两行，四向旋转都跟着变。
struct RootView: View {
    @EnvironmentObject var store: AppStore
    /// 回到前台就顺手核对一次 missav 的新片（隔 3 分钟以上才真去拉）
    @Environment(\.scenePhase) private var scenePhase
    /// 补图信号不再挂在主屏上：每补到一张就整屏重算一次，一千多张卡挨个重建，
    /// 边滚边补就是一路卡。现在这一信号只在卡片自己那一格里生效（见 CardCover）。
    @State private var selected: VideoItem?
    @State private var showSettings = false
    /// 主屏封面大小（设置里能改）。用 @State 存一份：KernelSettings 不是可观察对象，
    /// 设置页里改完关掉，这里读一次新值才会重新算列数、重排一次网格。
    @State private var coverLevel = KernelSettings.coverSize.rawValue
    /// 专区列表不再常驻在主页上，点「切换」才弹出来
    @State private var showCats = false
    @State private var importing = false
    /// 导入进度 0...1，-1 表示还没开始
    @State private var importPct: Double = -1
    @State private var importMsg: String?
    /// 长按卡片「在 115 里删除」：先记下这一条，确认框里问一次
    @State private var pendingCloudDelete: VideoItem?
    /// 欧美 8 大厂周更的进度（跑的时候这一行会跟着变）
    @ObservedObject private var weekly = StudioWeekly.shared
    /// 欧美TVB 区顶上那排「官网新片」点开的那一场
    @State private var officialPick: VGScene?
    /// 官网总账读完 / 更新后把那一排刷一遍
    @State private var officialTick = 0
    /// 片墙（XXXClub）本体：只为了官网总账更新后这一排能刷出来
    @ObservedObject private var club = XxxClub.shared
    /// 磁力库：分类条上那一格的数字要跟着它更新（它自己的页里另有一份）
    @ObservedObject private var magnets = MagnetLibrary.shared
    /// 只留本地：开着的时候顶栏挂一个小标，别让人忘了自己在断网状态
    @ObservedObject private var localOnly = LocalOnlyMode.shared
    /// 片墙一次渲染多少张卡。滑到底部的哨兵再放下一批（见 renderedItems）。
    /// 一千多部一次交给 ForEach，光备数据在 A10X 上就是肉眼可见的一下卡。
    /// 4.338/388：一开始一条卡都不建，第一帧只有顶栏和背景，卡片随后分批铺上屏。
    /// 以前一上来就 150 张卡 + 150 次封面解码塞在首帧里，老 iPad 上能卡好几秒。
    @State private var renderCap = 0
    /// 上一轮整个进程被打死时留下的那一行（crash-signal 11 · 最后一步 xxx）。
    /// 装上新版还闪的话，顶上这条红条点一下就能复制发过来 —— 不用再翻设置、更不用猜。
    @State private var crashLine = ""
    /// 轻量模式（批活被掐过）：见 HeavyGuard
    @State private var lightModeOn = HeavyGuard.lightMode
    /// 刚装上新版、第一次打开时顶上那条「已更新到 4.359.0 · 409」。
    /// 用户连报两轮「跟老版本一样」，缺的就是这一条：装没装上，一眼就分得清。
    @State private var buildNote = ""
    /// 「欧美TVB 中文合集」那一格的封面体检结果（进来后后台算一次，不在渲染路径上）
    @State private var packSummary = ""
    @State private var packChecking = false
    /// 手动触发一次网盘全扫（周更目录那一行用）
    @State private var weeklyScanning = false

    var body: some View {
        GeometryReader { geo in
            let wide = geo.size.width >= 800
            ZStack {
                Theme.bg.ignoresSafeArea()

                VStack(spacing: 0) {
                    header(wide: wide)
                    if !buildNote.isEmpty { buildNoteBar }
                    if store.section == .home {
                        categoryBar
                    }
                    filterBar
                    // MissAV 区按番号搜索时，站上还在现搜：给一行实话，
                    // 免得用户以为「就这几条，搜不到」。
                    if store.section == .home, store.category == .missav, store.missavSearching {
                        HStack(spacing: 8) {
                            ProgressView()
                                .scaleEffect(0.7)
                                .tint(Theme.gold)
                            Text("正在 missav 站内搜（新旧一起翻）…")
                                .font(.system(size: 11))
                                .foregroundColor(Theme.dim)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 18)
                        .padding(.bottom, 6)
                    }
                    if store.section == .home && store.category == .eutvb {
                        weeklyBar
                        // 这一行以前「有话说」才出现，于是「没扫到」的时候整行消失，
                        // 用户根本不知道周更目录这一轮读没读到。现在常驻：没数就明写没扫。
                        weeklyNoteBar
                    }
                    if store.section == .home && store.category == .eutvbPack {
                        packCoverBar
                    }
                    if store.section == .favorite && store.hasFavStore {
                        favoriteFixBar
                    }
                    if store.section == .home && store.hiddenCardCount > 0
                        && store.category != .magnet {
                        hiddenBar
                    }
                    if lightModeOn {
                        lightModeBar
                    }
                    if !crashLine.isEmpty {
                        crashBar
                    }
                    content
                }
            }
        }
        .preferredColorScheme(.dark)
        // 播放页那颗 ‹ / × 点了直接回这儿：把详情页这张卡一起收掉，
        // 不用再从详情页点第二下（以前要连点两下才回得到主屏）。
        .onReceive(NotificationCenter.default.publisher(for: .nvBackToHome)) { _ in
            selected = nil
        }
        .sheet(isPresented: $showCats) {
            categoryPicker
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(item: $selected) { item in
            DetailCover(item: item)
                .environmentObject(store)
        }
        // 设置页走全屏，不再用 iPad 的那种卡片弹层：
        // 卡片弹层带拖拽手势，老机器上拖到一半卡住就整页点不动。
        .fullScreenCover(isPresented: $showSettings) {
            // 先铺一层底，等弹层动画走完再建设置页。老 iPad 上「弹层动画」和
            // 「一整页控件首次布局」撞在同一帧里，主线程容易直接堵死（表现就是闪退）。
            SettingsCover()
                .environmentObject(store)
        }
        // 长按卡片「在 115 里删除」：先说清是删网盘那份、进回收站能恢复
        .alert("在 115 里删掉这部？", isPresented: Binding(
            get: { pendingCloudDelete != nil },
            set: { if !$0 { pendingCloudDelete = nil } }
        ), presenting: pendingCloudDelete) { target in
            Button("删掉", role: .destructive) {
                pendingCloudDelete = nil
                Task { @MainActor in
                    ToastHub.shared.show("正在删…")
                    let msg = await CloudLibrary.shared.deleteInCloud(id: target.id)
                    ToastHub.shared.show(msg)
                }
            }
            Button("算了", role: .cancel) { pendingCloudDelete = nil }
        } message: { target in
            Text("会把这个文件从 115 里删掉(进回收站,30 天内能恢复)。\n\(target.displayTitle)")
        }
        .alert("本地视频", isPresented: Binding(
            get: { importMsg != nil },
            set: { if !$0 { importMsg = nil } }
        )) {
            Button("好", role: .cancel) { importMsg = nil }
        } message: {
            Text(importMsg ?? "")
        }
        .onAppear {
            if crashLine.isEmpty { crashLine = NVTrace.pendingCrash }
            NVTrace.markOnce("boot-root-appear", "boot-root-appear")
            // 装上新版第一次打开：顶上亮一条，把「这一版能一眼看到的差别」摆出来。
            // 没这条的时候，用户连着两轮都在用旧包自己却以为换了新包 —— 只能靠这条区分。
            let seen = UserDefaults.standard.string(forKey: AppBuildStamp.seenKey)
            if seen != AppBuildStamp.number {
                buildNote = "first-launch"
            }
            // 4.337/387：真界面在这一刻才算是挂上了 —— 启动闸门从这里放行重活。
            // 386 是「壳一出现就放行」，结果片墙那条重活抢在挂载前面把主线程按住，
            // 屏幕上就永远停在「正在打开…」。
            BootGate.shared.markUIUp()
        }
        // 进「欧美TVB 中文合集」自动体检一次封面：等 0.6 秒让卡片先铺上屏，
        // 再把三个数算出来写进顶上那行。用户不用点，也不占渲染路径。
        .task(id: store.category) {
            guard store.category == .eutvbPack else { return }
            try? await Task.sleep(nanoseconds: 600_000_000)
            packChecking = true
            packSummary = store.packCoverSummary
            packChecking = false
        }
        // 4.338/388：卡片分批放出去——0.45 秒先一小批，再 0.45 秒铺满。
        // 这样「界面出来了」这件事永远先发生，「卡片很多」永远在后面。
        .task {
            try? await Task.sleep(nanoseconds: 450_000_000)
            renderCap = NVDevice.compact ? 40 : 60
            try? await Task.sleep(nanoseconds: 450_000_000)
            renderCap = NVDevice.compact ? 90 : 150
        }
        .task {
            NVTrace.markOnce("boot-refresh-start", "boot-refresh-start")
            store.refreshLocal()
            // 打开 App 第一眼要立刻有东西：先把手上的片单铺上屏（纯内存 + 本机缓存），
            // 别等网络。以前这里是「先等 115 片单载入 → 再等免登录源索引 → 才拉站上片单」，
            // 全串在一条线上，网一慢就是十几秒空白转圈。
            store.refreshCloud()

            // 只留本地：这一段联网全跳过。手上那份片单 + 本地片照常铺上屏，
            // 一条请求都不发——不然「开了只留本地，一进主屏还在偷偷拉片单」就成假开关了。
            if localOnly.enabled {
                store.stopMissAVWatch()
                return
            }

            // 站上片单是本屏的主要内容，排第一
            NVTrace.markOnce("boot-site-load-start", "boot-site-load-start")
            await store.loadIfNeeded()
            NVTrace.markOnce("boot-site-load-done", "boot-site-load-done")

            // 115 片单：本机缓存没过期就直接用，过期才真去拉
            NVTrace.markOnce("boot-115-start", "boot-115-start")
            await CloudLibrary.shared.bootstrap()
            NVTrace.markOnce("boot-115-done", "boot-115-done")
            store.refreshCloud()
            NVTrace.markOnce("boot-second-rebuild", "boot-second-rebuild")

            // 4.329/378：轻量模式（上一轮批活把界面按死过）就到此为止 ——
            // 片单已经在屏上了，剩下的网络批活一条都不跑。顶栏有「恢复」。
            guard HeavyGuard.heavyAllowed else {
                NVTrace.step("")
                return
            }

            // 免登录源索引 + 自动配对：不挡首屏，丢到后台慢慢补，补完自己刷一次。
            // 4.329/378：先让首屏安静 12 秒，别一打开就跟主线程抢。
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 12_000_000_000)
                guard HeavyGuard.heavyAllowed else { return }
                NVTrace.step("免登录源索引")
                await FreeSource.shared.refreshIfNeeded(base: Defaults.site)
                store.refreshCloud()
                // 三个片源站新上的 Lada / LTX：后台一部部去公开源备用，
                // 能免登录的就别让你再登 115（受补查配额管着，不会把片源站打懵）
                guard HeavyGuard.heavyAllowed else { NVTrace.step(""); return }
                await FreeSource.shared.autoMatch(candidates: CloudLibrary.shared.freeCandidates)
                store.refreshCloud()
                NVTrace.step("")
            }

            // 每次冷启动都对一遍 115 网盘：你在「LTX与LADA无码破解合集」这类
            // 文件夹里刚丢进去的片，开 App 就自己出现在对应的区里，不用手动刷新。
            // 走快扫——只入档、不探分辨率，几秒出一版，不挡你打开就用。
            //
            // 4.329/378：这一遍以前是「一进主屏就扫」，几千个文件的标题清洗 / 认番号
            // 全在 CloudLibrary（@MainActor）上，扫的时候主线程一直被占着。
            // 现在先让首屏安静 20 秒再扫；批活被掐过就整个跳过。
            if Cloud115.shared.isLoggedIn {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                guard HeavyGuard.heavyAllowed else { NVTrace.step(""); return }
                NVTrace.step("115 冷启动快扫")
                _ = await CloudLibrary.shared.scan(quick: true)
                NVTrace.step("")
                await store.reload()
            }
        }
        .task {
            // 自检：云端 iPad 模拟器自动跑；真机只在带 -nvSelfCheck 时才跑。
            // 界面先上屏，等三秒再开始切区，免得把启动本身的耗时算进去。
            guard NVSelfCheck.autoOnLaunch else { return }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            await NVSelfCheck.shared.runTour(store: store, reason: "启动")
        }
        .onChange(of: showSettings) { open in
            // 设置页里可能刚改过「主屏封面大小」。关掉时读一次新值，网格当场重排，
            // 不用退出 App 再进。
            if !open { coverLevel = KernelSettings.coverSize.rawValue }
        }
        .onChange(of: store.section) { _ in renderCap = NVDevice.compact ? 90 : 150 }
        // 后台截到一帧视频画面（115 里那些生来没图的片）：把封面缓存作废一次，
        // 卡片当场换上这张。不订阅的话得等滚出去再滚回来才变。
        .onReceive(CloudFrameQueue.shared.$rev) { _ in
            store.refreshCoverCache()
        }
        .onChange(of: store.category) { cat in
            // 换区就回到第一批，别把上一区滑出来的页数带过来
            renderCap = 150
            // 进 MissAV 无码破解这一区就立刻核对一次（3 分钟内的不重复拉），
            // 停在这一区时每 3 分钟自己再看一眼
            if cat == .missav, store.section == .home {
                Task { await store.checkMissAV(force: false, silent: false) }
                store.startMissAVWatch()
            } else {
                store.stopMissAVWatch()
            }
        }
        .onChange(of: scenePhase) { phase in
            switch phase {
            case .active:
                // 回前台时对一下「轻量模式」这行要不要显示（批活可能刚被掐过）
                lightModeOn = HeavyGuard.lightMode
                // 只留本地：回前台也不去问任何人，本地片和收藏照样在
                if localOnly.enabled {
                    store.stopMissAVWatch()
                    break
                }
                // 回前台：网盘里刚丢进去的片补进来（时间窗内不重复扫）
                Task { @MainActor in
                    await CloudLibrary.shared.quickSyncIfStale()
                    await store.reload()
                }
                Task { await store.checkMissAV(force: false, silent: true) }
                // 回前台问一次 XXXClub 那边在下的片：下完了就能直接播
                Task { await XxxClub.shared.harvest() }
                if store.category == .missav, store.section == .home { store.startMissAVWatch() }
            case .background:
                store.stopMissAVWatch()
            default:
                break
            }
        }
    }

    // MARK: - 本地视频导入

    private var localVideoTypes: [UTType] {
        var types: [UTType] = [.movie, .video, .mpeg4Movie, .quickTimeMovie]
        for ext in LocalLibrary.videoExts {
            if let t = UTType(filenameExtension: ext) { types.append(t) }
        }
        // 有些容器系统不认，兜一个「任意文件」，选完靠扩展名过滤
        types.append(.item)
        return Array(Set(types))
    }

    /// 直接弹系统文件选择器（不经过 SwiftUI 的 sheet，iPadOS 16 上 sheet 里弹会没反应）
    /// 点卡片 → 打开详情。所有入口都走这里，好处是两件事不会漏：
    /// ① 留一笔「点到哪一部了」，闪退后能对上是哪一下；
    /// ② 进详情前把解出来的封面先放掉——详情页和播放器起来的时候内存最紧，
    ///    几张十几 MB 的位图躺在那儿，纯属给系统递刀。
    private func openDetail(_ item: VideoItem) {
        NVTrace.mark("tap-card", item.displayTitle)
        ImageStore.shared.trimMemory()
        selected = item
    }

    private func presentImporter() {
        // 点下去先留一笔：万一选择器根本没弹出来，日志里也能看出「点了」这一步到了。
        NVTrace.mark("import-tap", "点了导入（本地视频区）")
        // 2026-11-26：改回「原位打开」（asCopy: false）。
        //
        // 364 那版用的是 asCopy: true —— 系统会先把整个文件拷进 App 的 tmp 再交回来。
        // 几十 G 的片子拷几分钟，这期间选择器已经关了、界面没有任何变化，
        // 用户看到的就是「点了『打开』没反应」。而且有些网盘/文件提供者根本给不出
        // 「拷贝一份」这种能力，那一档在选择器里是灰的、右下角「打开」按不动。
        //
        // 原位打开是立刻回调（拿到的是安全作用域 URL），拷进片库由我们自己做：
        // 分块流式 + 进度百分比（按钮上直接显示「导入中 37%」）+ 失败原因可见。
        FilePickerPresenter.present(types: localVideoTypes, allowsMultiple: true, asCopy: false) { urls in
            handlePick(urls)
        } onCancel: {
            importing = false
            importPct = -1
        }
    }

    private func handlePick(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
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
                importMsg = r.summary
            }
        }
    }

    // MARK: - 顶栏

    @ViewBuilder
    private func header(wide: Bool) -> some View {
        if wide {
            HStack(alignment: .center, spacing: 18) {
                brand
                searchBar
                    .frame(maxWidth: 460)
                Spacer(minLength: 12)
                if localOnly.enabled { localOnlyChip }
                navButtons
            }
            .padding(.horizontal, 26)
            .padding(.top, 16)
            .padding(.bottom, 8)
        } else {
            VStack(spacing: 12) {
                HStack(alignment: .center, spacing: 12) {
                    brand
                    Spacer(minLength: 8)
                    if localOnly.enabled { localOnlyChip }
                    navButtons
                }
                searchBar
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)
            .padding(.bottom, 8)
        }
    }

    private var brand: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Theme.gold.opacity(0.14))
                    .frame(width: 34, height: 34)
                Image(systemName: "film")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(Theme.gold)
            }
            VStack(alignment: .leading, spacing: 0) {
                Text("夜匣")
                    .font(.system(size: 24, weight: .black))
                    .foregroundColor(Theme.text)
                Text("NIGHTVAULT")
                    .font(.system(size: 9, weight: .heavy))
                    .tracking(2.2)
                    .foregroundColor(Theme.gold.opacity(0.7))
            }
            buildChip
        }
    }

    /// 顶栏那顆版本小标：装的哪一版，第一眼就该看得见。
    private var buildChip: some View {
        Text(AppBuildStamp.short)
            .font(.system(size: 9.5, weight: .heavy))
            .foregroundColor(Theme.gold)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Capsule().fill(Theme.gold.opacity(0.14))
                .overlay(Capsule().stroke(Theme.gold.opacity(0.45), lineWidth: 1)))
            .padding(.leading, 2)
    }

    /// 只留本地挂着的时候顶栏那颗小标：点一下回到本地库去关掉
    private var localOnlyChip: some View {
        Button {
            store.section = .local
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "wifi.slash").font(.system(size: 10, weight: .bold))
                Text("只留本地").font(.system(size: 11, weight: .semibold))
            }
            .foregroundColor(Theme.gold)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Capsule().fill(Theme.gold.opacity(0.12))
                .overlay(Capsule().stroke(Theme.gold.opacity(0.4), lineWidth: 1)))
        }
        .buttonStyle(.plain)
    }

    private var searchBar: some View {
        SearchFieldBar()
            .environmentObject(store)
    }

    private var navButtons: some View {
        HStack(spacing: 9) {
            NavIconButton(icon: "square.grid.2x2",
                          active: store.section == .home) {
                store.section = .home
            }
            NavIconButton(icon: "heart",
                          active: store.section == .favorite,
                          badge: store.favorites.count) {
                store.section = .favorite
                // 进收藏页先自检一遍：老版本只留了 id 的、下完以后 id 变了的、
                // 快照和 ids 对不上的，都在这一步对齐，不用用户自己找按钮。
                store.repairFavorites()
                // 主库那会儿可能还在路上，落地之后再对一遍
                Task { await store.refillFavorites() }
            }
            NavIconButton(icon: "clock.arrow.circlepath",
                          active: store.section == .history) {
                store.section = .history
            }
            NavIconButton(icon: "chart.bar",
                          active: store.section == .rank) {
                store.section = .rank
            }
            NavIconButton(icon: "internaldrive",
                          active: store.section == .local) {
                store.section = .local
            }
            NavIconButton(icon: "arrow.clockwise") {
                // 只留本地开着的时候刷新是没意义的：与其让人看着转圈失败，
                // 不如直说现在断着网。
                if localOnly.enabled {
                    ToastHub.shared.show("只留本地开着，先到本地库关掉再刷新")
                    return
                }
                Task {
                    // 点刷新就顺手去 115 对一遍：网盘里新丢进去的 LTX / Jasna 新片，
                    // 扫完自动进主屏那两格，不用等下次冷启动
                    var added = 0
                    if Cloud115.shared.isLoggedIn { added = await CloudLibrary.shared.scan() }
                    await store.reload()
                    ToastHub.shared.show(added > 0
                        ? "115 同步到 \(added) 部新片，已进对应专区"
                        : "已经是最新的了")
                }
            }
            NavIconButton(icon: "slider.horizontal.3") {
                // 开设置前先把内存里那堆解出来的封面放掉：
                // 翻一会儿片单，内存里可能躺着上百张位图，再叠一个设置页就容易顶到天花板。
                // 下次滑回去会从磁盘缓存重新读，图不丢，只是重新解一遍。
                ImageStore.shared.trimMemory()
                showSettings = true
            }
        }
    }

    // MARK: - 分类条

    private var homeCategories: [VaultCategory] {
        // MILFY 已并入「欧美TVB」，不再单独占一格
        // 「无码破解」「中文字幕」「4K 原档」这三格已按你要求从客户端去掉
        // 日本区三个源：Jasna 无码破解 / LTX 无码破解 / MissAV 无码破解
        // 原来的 Lada / Lada4K / LTX4K / 115·Lada / 115·LTX / 115·4K无码 / 115·无码破解
        // 都并进这两格，画质（4K / 1080P）交给下面的筛选条
        // 「LTX&LADA 合集」紧跟 115 库：115 里那个合集文件夹的镜像，
        // 网盘里新丢进去的片扫一次就自己进这一格
        // 按你的要求：第一格「最新上架」整格拿掉，换成「磁力库」；
        // 「知名女优」「国产」这两格也一起撤了。
        // 2026-11-26：再撤两格 ——「欧美大厂」和「欧美 4K」。欧美那批现在只走
        // 「欧美TVB」（8 系列 4K 新片）和「欧美TVB 中文合集」两格，画质用筛选条管；
        // 这两格留着只是把同一批片再铺两遍，切换时还多算两次全库。
        // 2026-11-28：按用户要求拿掉「XXXClub 在线」这一格（tab 消失，不再进片墙页）。
        // 注意只删界面入口：片墙那份数据还在后台跑（`XxxClub.shared` 的封面预热），
        // 欧美区和片墙借封面的那几条路照旧能用。
        let list: [VaultCategory] = [.magnet, .jasna, .ltx, .missav,
                                     .kakaSub, .eutvb, .eutvbPack,
                                     .melissa, .jessi, .sophia, .ltxLadaPack, .local,
                                     .cloud115]
        return list
    }

    /// 周更落地目录（「2026欧美TVB4K合集」）这一轮的读取情况。
    /// 「欧美TVB 区怎么少了那批新片」先看这一行：是目录没扫到，还是扫到了没过区门槛。
    private var weeklyNoteBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "folder.badge.questionmark")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundColor(Theme.gold.opacity(0.85))
            Text(CloudLibrary.shared.weeklyScanNote.isEmpty
                 ? "周更目录「\(StudioWeekly.folderName)」这一轮还没扫过 —— 进「115 库」手动同步一次，回来这里就会写出读到几条"
                 : CloudLibrary.shared.weeklyScanNote)
                .font(.system(size: 10.5))
                .foregroundColor(Theme.dim)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 6)
            if CloudLibrary.shared.weeklyScanNote.isEmpty {
                Button {
                    weeklyScanning = true
                    Task { @MainActor in
                        _ = await CloudLibrary.shared.scan(quick: false)
                        store.refreshCloud()
                        weeklyScanning = false
                    }
                } label: {
                    Text(weeklyScanning ? "扫着…" : "现在扫一遍")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(weeklyScanning ? Theme.dim.opacity(0.6) : Theme.gold)
                }
                .buttonStyle(.plain)
                .disabled(weeklyScanning)
            }
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 6)
    }

    /// 「刚装上新版」那一刻顶上这条：把这一版能一眼看到的差别摆出来。
    /// 以前要证明「新版真装上了」只能翻设置→关于，用户根本不会去翻。
    private var buildNoteBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles")
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(Theme.gold)
            Text("已更新到 \(AppBuildStamp.short) —— 这一版四件事：① 网盘里找不到周更目录时，自动退回扫「云下载 / 最近接收」，8 大厂的片照样进欧美TVB（那行会写明是兜底扫的）② 索菲娅专区改成全盘按名字搜她的片，4K 与 1080 去重后全进这一格 ③ 磁力库隔天再点进来会自己重拉，不再停在昨天 ④ 她的片优先探真实画质")
                .font(.system(size: 11.5))
                .foregroundColor(Theme.text.opacity(0.9))
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 6)
            Button {
                UserDefaults.standard.set(AppBuildStamp.number, forKey: AppBuildStamp.seenKey)
                buildNote = ""
            } label: {
                Text("知道了")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(Theme.gold)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 26)
        .padding(.vertical, 8)
        .background(Theme.gold.opacity(0.08))
    }

    /// 「欧美TVB 中文合集」顶上那一行封面体检。
    /// 一进来先在后台算一次（不占渲染），算完直接写出三个数：
    /// 对上官网几部、有官图几部、还有几部只能摆占位卡 —— 不用再翻设置。
    private var packCoverBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(Theme.gold.opacity(0.85))
            Text(packSummary.isEmpty
                 ? (packChecking ? "正在核对这一区的封面…" : "封面体检：\(store.count(for: .eutvbPack)) 部")
                 : packSummary)
                .font(.system(size: 11))
                .foregroundColor(Theme.dim)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 6)
            if !packSummary.isEmpty {
                Button {
                    UIPasteboard.general.string = packDiagText
                    ToastHub.shared.show("体检结果已复制")
                } label: {
                    Text("复制")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(Theme.gold)
                }
                .buttonStyle(.plain)
            }
            Button {
                packChecking = true
                Task { @MainActor in
                    let s = store.packCoverSummary
                    packSummary = s
                    packChecking = false
                }
            } label: {
                Text(packChecking ? "算着…" : "重新体检")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(packChecking ? Theme.dim.opacity(0.6) : Theme.gold)
            }
            .buttonStyle(.plain)
            .disabled(packChecking)
        }
        .padding(.horizontal, 26)
        .padding(.vertical, 6)
        .background(Color.white.opacity(0.03))
    }

    /// 复制出去的那段：体检三个数 + 认不出的片名原样带三条。
    private var packDiagText: String {
        var ls = [packSummary]
        let miss = store.packCoverMissSamples
        if !miss.isEmpty {
            ls.append("对不上官网的片名（原样）：")
            ls.append(contentsOf: miss)
        }
        return ls.joined(separator: "\n")
    }

    /// 欧美 8 大厂那一区的状态条：上次什么时候核的、入库几部、离线中几部。
    /// 只在这个区出现，别的区不占地方。
    private var weeklyBar: some View {
        HStack(spacing: 10) {
            Image(systemName: weekly.running ? "arrow.triangle.2.circlepath" : "film.stack")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(Theme.gold.opacity(weekly.running ? 1 : 0.85))

            Text(weekly.running
                 ? (weekly.phase.isEmpty ? "正在跑…" : weekly.phase)
                 : (weekly.lastNote.isEmpty ? weekly.overview : weekly.lastNote))
                .font(.system(size: 11.5))
                .foregroundColor(Theme.dim)
                // 不跑的时候允许摆三行：每家抓了几条、哪几家 0 条要看得见，
                // 一行装不下（以前只给一行，后面的明细全被截掉了）
                .lineLimit(weekly.running ? 1 : 3)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 6)

            // 这一区就是「8 系列 · 只收 4K」，固定口径，不再给能关的开关。
            // 以前那颗「全部画质 / 只收 4K」的开关关过一次，这一区就整片铺出 1080，
            // 卡片上明写着 1080P 还躺在 4K 区里 —— 用户指的就是这个。
            Text("只收 4K")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundColor(Theme.gold)
                .padding(.horizontal, 9)
                .padding(.vertical, 3)
                .background(Capsule().stroke(Theme.gold.opacity(0.55), lineWidth: 1))

            Button {
                Task { await StudioWeekly.shared.runNow() }
            } label: {
                Text(weekly.running ? "跑着…" : "立即检查")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(weekly.running ? Theme.dim.opacity(0.6) : Theme.gold)
            }
            .buttonStyle(.plain)
            .disabled(weekly.running)
        }
        .padding(.horizontal, 26)
        .padding(.vertical, 6)
        .background(Color.white.opacity(0.03))
    }

    /// 收藏页顶上那条：还有几条只剩哈希、卡片信息没存下来时摆出来。
    /// 以前这几条就是几格「这一条的卡片信息没存下来」，摆到天荒地老也没人管。
    private var favoriteFixBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "heart.text.square")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(Theme.gold.opacity(0.85))
            Text(store.favFixing ? "正在按哈希去站上找…" : store.favCheckupText)
                .font(.system(size: 11.5))
                .foregroundColor(Theme.dim)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Spacer(minLength: 6)
            // 对不上的那几条（片库没这条、封面也空）：一键藏起来 / 放回来。
            // 收藏本身一条不动，只是这一页先不摆那些点不开的灰板。
            if store.favCheckup.missing > 0 {
                Button {
                    store.favHideMissing.toggle()
                } label: {
                    Text(store.favHideMissing ? "显示灰卡" : "隐藏灰卡")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(Theme.gold)
                }
                .buttonStyle(.plain)
            }
            if store.favMissingCount > 0 {
                Button {
                    Task { await store.fixOneMissingFavorite() }
                } label: {
                    Text(store.favFixing ? "找着…" : "联网补回来")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(store.favFixing ? Theme.dim.opacity(0.6) : Theme.gold)
                }
                .buttonStyle(.plain)
                .disabled(store.favFixing)
            }
        }
        .padding(.horizontal, 26)
        .padding(.vertical, 6)
        .background(Color.white.opacity(0.03))
    }

    /// 上次闪退留下的现场。红条显示 + 一键复制。
    /// 起播闪退这类问题，没有这一行只能靠猜；有了它「信号几 / 最后停在哪一步」
    /// 一眼就知道该往渲染、解码还是详情页那边查。
    private var crashBar: some View {
        HStack(spacing: 9) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12, weight: .bold))
                .foregroundColor(Color(red: 0.95, green: 0.42, blue: 0.35))
            VStack(alignment: .leading, spacing: 1) {
                Text("上次闪退：\(crashLine)")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Theme.text.opacity(0.92))
                    .lineLimit(2)
                Text("点右边「复制」，把这一行发我就能定位")
                    .font(.system(size: 10))
                    .foregroundColor(Theme.dim.opacity(0.85))
            }
            Spacer(minLength: 6)
            Button {
                UIPasteboard.general.string = crashLine
                ToastHub.shared.show("已复制，发我这一行就行")
            } label: {
                Text("复制")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(Theme.gold)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Theme.gold.opacity(0.14)))
            }
            .buttonStyle(.plain)
            Button {
                NVTrace.clearPendingCrash()
                crashLine = ""
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(Theme.dim)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 26)
        .padding(.vertical, 7)
        .background(Color(red: 0.55, green: 0.12, blue: 0.10).opacity(0.28))
    }

    /// 轻量模式那一行（4.329/378）。
    ///
    /// 上一轮批活把界面按住过，这一轮就只铺已经落盘的片单 —— 打开一定能点。
    /// 少了什么（新扫到的片、借来的封面）用户自己点一下就能放开，不用等下一版。
    private var lightModeBar: some View {
        HStack(spacing: 9) {
            Image(systemName: "hare.fill")
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(Theme.gold)
            VStack(alignment: .leading, spacing: 1) {
                Text("轻量模式：补图 / 扫盘这些后台活先停了")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Theme.text.opacity(0.92))
                Text("上次它们把界面卡住过，所以这次先保证能点能滑")
                    .font(.system(size: 10))
                    .foregroundColor(Theme.dim.opacity(0.85))
            }
            Spacer(minLength: 6)
            Button {
                store.resumeHeavyWork()
                lightModeOn = HeavyGuard.lightMode
            } label: {
                Text("恢复")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(Theme.gold)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Theme.gold.opacity(0.14)))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 26)
        .padding(.vertical, 7)
        .background(Theme.gold.opacity(0.08))
    }

    /// 「已隐藏 N 部」那一条。
    /// 移除改成全来源统一之后，一部片从哪条线来都不会再冒头；
    /// 但必须留一条回头路——不然手滑一下、移错了，就永远找不回来。
    private var hiddenBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "eye.slash")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(Theme.gold.opacity(0.85))
            Text("已隐藏 \(store.hiddenCardCount) 部（新片榜、最新上架、各专区都不再出现）")
                .font(.system(size: 11.5))
                .foregroundColor(Theme.dim)
                .lineLimit(1)
            Spacer(minLength: 6)
            Button {
                store.restoreHidden()
                ToastHub.shared.show("已恢复全部")
            } label: {
                Text("全部恢复")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(Theme.gold)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 26)
        .padding(.vertical, 6)
        .background(Color.white.opacity(0.03))
    }

    /// 主页横向分类条：一格一个专区，横着滑。留在顶栏下面，别动它。
    private var categoryBar: some View {
        VStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(homeCategories) { cat in
                        CategoryChip(title: cat.title,
                                     selected: store.category == cat,
                                     badge: cat == .missav ? store.missavNewIDs.count : 0) {
                            store.category = cat
                            store.studio = ""
                        }
                    }
                }
                .padding(.horizontal, 26)
            }
            Rectangle()
                .fill(Color.white.opacity(0.07))
                .frame(height: 1)
        }
    }

    /// 专区列表（点「切换」才出来）
    private var categoryPicker: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(homeCategories) { cat in
                    Button {
                        store.category = cat
                        store.studio = ""
                        showCats = false
                    } label: {
                        HStack(spacing: 10) {
                            // 跟分类条同一个口径：15 → 17，专区名字一眼看得清
                            Text(cat.title)
                                .font(.system(size: 17, weight: store.category == cat ? .bold : .medium))
                                .foregroundColor(store.category == cat ? Theme.gold : Theme.text)
                            if cat == .missav, !store.missavNewIDs.isEmpty {
                                Text("\(store.missavNewIDs.count) 新")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundColor(Theme.gold)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(Theme.gold.opacity(0.15)))
                            }
                            Spacer(minLength: 6)
                            let n = store.count(for: cat)
                            if n > 0 {
                                Text("\(n)")
                                    .font(.system(size: 12))
                                    .foregroundColor(Theme.dim.opacity(0.75))
                            }
                            if store.category == cat {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 12, weight: .bold))
                                    .foregroundColor(Theme.gold)
                            }
                        }
                        .padding(.horizontal, 22)
                        .padding(.vertical, 13)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Rectangle().fill(Color.white.opacity(0.06)).frame(height: 1)
                        .padding(.leading, 22)
                }
            }
            .padding(.vertical, 8)
        }
        .background(Theme.bg.ignoresSafeArea())
        .preferredColorScheme(.dark)
    }

    // MARK: - 筛选条

    private var showFilterBar: Bool {
        // 按你的要求：主页每个区顶上那一排（全部女优 / 画质 / N 部）整条撤掉了。
        // 只留本地视频那一格——那儿那一行不是筛选，是「导入视频」的唯一入口，
        // 撤了就没法往库里加片了。
        if store.section == .local { return false }
        if store.section == .home {
            return store.category == .local
        }
        return true
    }

    private var filterBar: some View {
        Group {
            if showFilterBar {
                HStack(spacing: 12) {
                    if store.section == .home {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 7) {
                                if (store.category == .western || store.category == .eutvb
                                    || store.category == .eutvbPack
                                    || store.category == .eu4k),
                                   !store.studiosInLibrary.isEmpty {
                                    FilterChip(title: "全部系列",
                                               selected: store.studio.isEmpty) {
                                        store.studio = ""
                                    }
                                    ForEach(store.studiosInLibrary, id: \.self) { name in
                                        FilterChip(title: name, selected: store.studio == name) {
                                            store.studio = (store.studio == name) ? "" : name
                                        }
                                    }
                                    // 欧美 4K 里清一色 4K，再摆画质条只会把自己筛成空白
                                    // （卡卡那一格 1080/4K 混着，画质条要留着）
                                    if store.category != .eu4k {
                                        ForEach(QualityFilter.allCases) { q in
                                            FilterChip(title: q.title, selected: store.quality == q) {
                                                store.quality = q
                                            }
                                        }
                                    }
                                } else if [.jasna, .ltx, .missav].contains(store.category) {
                                    // 日本区：女优是自动识别出来的，按她筛；画质跟在后面
                                    FilterChip(title: "全部女优", selected: store.actress.isEmpty) {
                                        store.actress = ""
                                    }
                                    ForEach(store.actressesInLibrary, id: \.self) { name in
                                        FilterChip(title: name, selected: store.actress == name) {
                                            store.actress = (store.actress == name) ? "" : name
                                        }
                                    }
                                    ForEach(QualityFilter.allCases) { q in
                                        FilterChip(title: q.title, selected: store.quality == q) {
                                            store.quality = q
                                        }
                                    }
                                } else {
                                    ForEach(QualityFilter.allCases) { q in
                                        FilterChip(title: q.title, selected: store.quality == q) {
                                            store.quality = q
                                        }
                                    }
                                }
                            }
                        }
                    } else {
                        Spacer(minLength: 0)
                    }

                    if store.section == .home && store.category == .local {
                        Button {
                            presentImporter()
                        } label: {
                            HStack(spacing: 5) {
                                if importing {
                                    ProgressView().tint(Theme.gold).scaleEffect(0.7)
                                } else {
                                    Image(systemName: "plus.circle.fill")
                                        .font(.system(size: 13, weight: .semibold))
                                }
                                Text(importing ? (importPct >= 0 ? "导入中 \(Int(importPct * 100))%" : "导入中…") : "导入视频")
                                    .font(.system(size: 12.5, weight: .semibold))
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

                        // 本地这一格是「往里加片」的地方；删片子、看占了多少 G 在本地库那一页。
                        // 放在这儿是为了好找：加了片之后下一步多半就是想清掉旧的。
                        Button {
                            store.section = .local
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "internaldrive")
                                    .font(.system(size: 12, weight: .semibold))
                                Text("管理 / 删片")
                                    .font(.system(size: 12.5, weight: .semibold))
                            }
                            .foregroundColor(Theme.dim)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .fill(Color.white.opacity(0.06))
                                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        .stroke(Color.white.opacity(0.14), lineWidth: 1))
                            )
                        }
                        .buttonStyle(.plain)
                    }

                    Text("\(visibleItems.count) 部")
                        .font(.system(size: 12))
                        .foregroundColor(Theme.dim.opacity(0.8))
                        .fixedSize()
                }
                .padding(.horizontal, 26)
                .padding(.vertical, 12)
            }
        }
    }

    private var headerCountText: String {
        if store.section == .rank { return "按上架时间排序 · \(visibleItems.count) 部" }
        // 专题这一格不读片单，计数得走它自己那份表，不然顶上是「共 0 部」
        if store.section == .home && store.category == .sophia {
            let list = SophiaVault.pickCached(from: store.items)
            let uhd = list.filter { SophiaVault.qualityRank($0) == 3 }.count
            return "共 \(list.count) 部 · 4K \(uhd) 部 · 走 115 直链"
        }
        return "共 \(visibleItems.count) 部"
    }

    // MARK: - 内容

    private var content: some View {
        Group {
            if store.section == .local {
                // 本地库：占用、按番号对缺口、只留本地开关，全在这一页
                LocalVaultView()
                    .environmentObject(store)
            } else if store.section == .home && store.category == .magnet {
                // 磁力库：原来「最新上架」那一整片的位置，现在归它。
                // 开 App 默认停在这一格，进来直接是一面封面墙，不是空白片单。
                MagnetLibraryView(embedded: true)
            } else if store.section == .home && store.category == .xxxclub {
                // XXXClub 在线：独立一页（片墙 / 演员合集 / 点开就下），
                // 数据不走 store，全在 XxxClub 自己那儿
                XxxClubView()
                    .environmentObject(store)
            } else if store.section == .home && store.category == .sophia {
                // Sophia Locke 专题：一对一长片，1080P 起、4K 优先。
                // 条目是内置表，不读片单，所以不经过 store 的筛选。
                SophiaSpecialView()
            } else if store.section == .home && store.category == .cloud115 {
                Cloud115LibraryView()
            } else if store.loading && store.items.isEmpty {
                VStack(spacing: 16) {
                    ProgressView().tint(Theme.gold).scaleEffect(1.3)
                    Text("正在取片单…").font(.system(size: 14)).foregroundColor(Theme.dim)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let err = store.errorText, store.items.isEmpty {
                EmptyStateView(icon: "antenna.radiowaves.left.and.right.slash",
                               title: "没连上",
                               detail: err + "\n检查一下网络，或到设置里换站点地址。",
                               actionTitle: "重试") {
                    Task { await store.reload() }
                }
            } else if visibleItems.isEmpty && store.section == .home && store.category == .local {
                EmptyStateView(icon: "folder.badge.plus",
                               title: "还没有本地视频",
                               detail: "点下面这个按钮从「文件」里挑片子，\n或者用文件 App 把视频拖进夜匣的文件夹。",
                               actionTitle: "导入视频") {
                    presentImporter()
                }
            } else if visibleItems.isEmpty && store.section == .home && store.category == .domestic {
                EmptyStateView(icon: "flag",
                               title: emptyTitle,
                               detail: emptyDetail,
                               actionTitle: "去 115 库扫一遍") {
                    store.category = .cloud115
                }
            } else if visibleItems.isEmpty && store.section == .home && store.hasItemsInCategory {
                // 这一区有片，只是被搜索词或画质条件筛掉了：给一颗按钮一键放开，
                // 别让人对着「这个筛选下没有片」干瞪眼
                EmptyStateView(icon: emptyIcon, title: emptyTitle, detail: emptyDetail,
                               actionTitle: store.query.isEmpty ? "切回全部画质" : "清空搜索") {
                    if store.query.isEmpty { store.quality = .all } else { store.setQuery("") }
                }
            } else if visibleItems.isEmpty && store.section == .favorite {
                EmptyStateView(icon: emptyIcon,
                               title: emptyTitle,
                               detail: favoriteEmptyDetail,
                               actionTitle: store.query.isEmpty ? "重新整理收藏" : "清空搜索") {
                    if store.query.isEmpty {
                        Task { ToastHub.shared.show(await store.refillFavorites()) }
                    } else {
                        store.setQuery("")
                    }
                }
            } else if visibleItems.isEmpty {
                EmptyStateView(icon: emptyIcon, title: emptyTitle, detail: emptyDetail)
            } else {
                grid
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var visibleItems: [VideoItem] {
        // store 那边带缓存，内容没变就原样返回，不再每次重绘全量 filter + sort
        let list = store.visibleList
        return store.section == .rank ? Array(list.prefix(60)) : list
    }

    /// 这一帧真正交给网格的条目。
    ///
    /// LazyVGrid 只建可见的那几格，但 ForEach 的数据得一次性备齐；一千多部片子时，
    /// 备份数据 + 网格做布局记账这两步在 A10X 上就是滑起来一顿一顿的来源之一。
    /// 现在一次只给 150 条，滑到末尾那格（哨兵）再放下一批。
    /// 榜单本来只取 60 条，不参与分页。
    private var renderedItems: [VideoItem] {
        let all = visibleItems
        if store.section == .rank { return all }
        return all.count > renderCap ? Array(all.prefix(renderCap)) : all
    }

    /// 还有多少条没交出去（界面底部那行提示用）
    private var hiddenItemCount: Int {
        max(0, visibleItems.count - renderedItems.count)
    }

    private var emptyIcon: String {
        if !store.query.isEmpty { return "magnifyingglass" }
        switch store.section {
        case .favorite: return "heart"
        case .history:  return "clock.arrow.circlepath"
        case .rank:     return "chart.bar"
        case .local:    return "internaldrive"
        case .home:     return "tray"
        }
    }

    private var emptyTitle: String {
        if !store.query.isEmpty { return "没搜到" }
        switch store.section {
        case .favorite: return "还没有收藏"
        case .history:  return "还没有观看记录"
        case .rank:     return "榜单暂时没有内容"
        case .local:    return "本地库还空着"
        case .home:
            switch store.category {
            case .domestic:  return "国产专区还空着"
            case .missav:    return "MissAV 这边还没取到片单"
            case .kakaSub:   return "卡卡欧美中文字幕还没收到片"
            case .eutvbPack: return "欧美TVB 中文合集还没收到片"
            case .cloudLada, .cloudLtx, .cloud4k, .cloudOther, .cloud115:
                if store.hasItemsInCategory { return "这个筛选下没有片" }
                return "这一类还没有片"
            default:         return "这一类还空着"
            }
        }
    }

    /// 收藏页空着的时候，把真实数字摆出来。
    /// 「心形亮了收藏页却空的」这种情况以前无从判断，现在一眼能看出是没存上还是没取出来。
    private var favoriteEmptyDetail: String {
        var s = ""
        // 搜过的词还挂在筛选里，收藏页就会被筛成空的。这一页以前只写「还没有收藏」，
        // 心形明明亮着，看着就像收藏丢了。现在把原因摆在第一行。
        if !store.query.isEmpty {
            s += "收藏被搜索词「\(store.query)」筛空了——收藏本身还在，点下面「清空搜索」就都回来了。\n\n"
        }
        s += "在片子上点心形，就会存到这里。"
        s += "\n\n收藏记录：\(store.favHealth)"
        if !store.favStoreNote.isEmpty {
            s += "\n\(store.favStoreNote)"
        }
        if store.section == .favorite && store.favorites.count > 0 {
            s += "\n心形已经亮着、这里还是空的，点下面「重新整理收藏」把它们捞回来。"
        }
        return s
    }

    private var emptyDetail: String {
        if !store.query.isEmpty { return "换个关键词试试，番号或片名都行。" }
        switch store.section {
        case .favorite: return "在片子上点心形，就会存到这里。"
        case .history:  return "点开任何一部片子，这里自动记录，能接着上次的进度看。"
        case .rank:     return "换个分类看看。"
        case .local:    return "点「导入」从「文件」里挑片子。"
        case .home:
            switch store.category {
            case .domestic:
                return "国产这一区收的是你 115 里名字带「国产 / 大陆 / 国内」的文件夹，扫到就自动进来，4K 也留在这儿。\n前提是 115 登着：点下面「去 115 库扫一遍」，登录还活着就直接扫；过期了先在那边重登一次。"
            case .missav:
                return "点一下刷新再试；还是空的，说明这次没拉到，过会儿再来。"
            case .eutvbPack:
                return "这一格收的是你 115 里「历年欧美TVB 4K 中文合集」那个文件夹里的片，别处的不混进来。\n去「115 库」点一次同步；扫到就自动进来，以后往里丢新片也是扫一次就进。\n目录改名了就把新名字发我，我把规则补上。"
            case .kakaSub:
                return "这一格收的是你 115 里「电报卡卡欧美中文字幕视频」那个文件夹里的片，别处的片不会混进来。\n去「115 库」点一次同步，扫到就自动进来；目录改名了就把新名字发我，我把规则补上。\n部数比网盘少，就去「115 库」看那行「卡卡目录列出 N 条」的自查，点一下能复制。"
            case .cloudLada, .cloudLtx, .cloud4k, .cloudOther, .cloud115:
                if store.hasItemsInCategory {
                    return "把筛选条切回「全部画质」，片子就出来了。"
                }
                return "这批片子来自你在客户端里挂载的 115 目录。先点一下左上角刷新；还是没有，去「115 库」看一眼登录和挂载目录。"
            default:
                return "换个分类看看。"
            }
        }
    }

    /// MissAV 无码破解区的实时状态条：上次什么时候核对的、这一轮多了几部、
    /// 以及一颗「立即检查」。自动更新平时自己跑，这个只是让人看得见它在跑。
    private var missavLiveBar: some View {
        HStack(spacing: 9) {
            Image(systemName: store.missavChecking
                  ? "arrow.triangle.2.circlepath" : "bolt.horizontal.circle")
                .font(.system(size: 12, weight: .bold))
                .foregroundColor(Theme.gold)
            Text(missavLiveText)
                .font(.system(size: 12))
                .foregroundColor(Theme.dim)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button {
                Task { await store.checkMissAV(force: true) }
            } label: {
                Text(store.missavChecking ? "核对中…" : "立即检查")
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundColor(store.missavChecking ? Theme.dim : Theme.gold)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule().stroke(Theme.gold.opacity(store.missavChecking ? 0.2 : 0.55),
                                                 lineWidth: 1))
            }
            .buttonStyle(.plain)
            .disabled(store.missavChecking)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 9).fill(Color.white.opacity(0.04)))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(Theme.gold.opacity(0.16), lineWidth: 1))
    }

    private static let missavClock: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private var missavLiveText: String {
        if store.missavChecking { return "正在核对 missav 最新无码破解…" }
        var parts: [String] = []
        if let at = store.missavCheckedAt {
            parts.append("上次核对 " + Self.missavClock.string(from: at))
        }
        if !store.missavNote.isEmpty { parts.append(store.missavNote) }
        parts.append(store.missavNewIDs.count > 0
                     ? "新片 \(store.missavNewIDs.count) 部（带 NEW）"
                     : "每 3 分钟自己看一次，有新片自动进来")
        return parts.joined(separator: " · ")
    }

    private var grid: some View {
        GeometryReader { geo in
            // 一列多宽由「封面大小」这档决定（设置 → 主屏封面）。以前写死 190，
            // 12.9 寸横屏一排挤 7 张，封面太小。
            let cover = KernelSettings.CoverSize(rawValue: coverLevel) ?? .medium
            let gap = cover.gap
            // 所有分区同一套卡片：同一列宽、同一个 2:3 竖框。
            //
            // 以前欧美TVB / 片墙单走 16:9 横框 + 宽列宽，日本区走 2:3 窄列宽——
            // 同一档「中」在两区出来的卡片一个大一个小，横屏切过去像换了个 App。
            // 现在只留一套尺寸，横版剧照在框里铺满（中间裁一条），大小跟别的区一模一样。
            let euZone = store.section == .home
                && (store.category == .eutvb || store.category == .eutvbPack
                    || store.category == .western || store.category == .eu4k
                    || store.category == .kakaSub)
            // 这四个欧美区（欧美TVB / 欧美4K / 欧美大厂 / 卡卡中字 + 中文合集）：
            // 卡框不再按官网横图摆 —— 见下面 zoneAspect 那段（86% 的条目只有竖版海报）。
            // 日系三个破解区（Jasna / LTX / LTX&LADA 合集）：按 FANZA 官网 package 图
            // 的原始规格 800×538 摆框，官图整张铺进去，不裁不变形。
            let japanWideZone = store.section == .home
                && (store.category == .jasna || store.category == .ltx
                    || store.category == .ltxLadaPack || store.category == .missav
                    || store.category == .cloudLada || store.category == .cloudLtx
                    || store.category == .cloud4k || store.category == .cloudOther)
            // 日系这三个区：官网那张 800×538 是「封面 + 封底」拼的一张横图，
            // 卡片框按**右半正面**的比例（147:200）摆，取图时按像素裁右半 ——
            // 这样整张铺满、不裁不变形，一屏也不再「这张露身子那张露脑袋」。
            // 合集区（LTXDA 合集）卡片上只写完整番号 —— 那一格片名拖得又长又乱，
            // 用户要的是「一眼看到番号」。番号认不出来的卡自己退回片名。
            let codeOnlyZone = store.section == .home && store.category == .ltxLadaPack
            // 卡框比例：日系那几格按 FANZA 正面 147:200；**欧美也回到 2:3 竖框**。
            //
            // 以前欧美按官网那张横图 1256×704 摆框，是想「跟官网一致」。可实测下来，
            // 能对上官网总账的只有 14%（3910 个场景 vs 1530 条欧美片，按标题比），
            // 其余 86% 手上只有站上那张 2:3 竖版海报。竖图塞进 1.78 的横框：
            // 铺满就把上下砍掉大半（歪），整张显示就缩成中间一小块（大小不一）——
            // 用户说的就是这两条。现在一屏全按图片自己的 2:3 走，张张铺满、一样大；
            // 官网那张横版 backdrop 仍原样存着，留给详情页看。
            // 卡框比例：日系那几格按 FANZA 正面 147:200；
            // 欧美那几格按官网竖版主图 640×724（0.884）——
            // 8 系列的卡片封面现在存的就是官网竖版原图（640×724），框按同一个比例摆，
            // 整张铺满、不裁不变形，一屏里每张卡一样大。
            // 以前这里不传（走 2:3），官网竖图 0.884 塞进 0.667 的框，左右各砍掉一截。
            let zoneAspect: CGFloat? = japanWideZone
                ? CoverStore.officialPosterAspect
                : (euZone ? VGScene.portraitAspect : nil)
            // 列宽也回到统一那一档：横版宽列宽配竖版海报，卡片会被拉得又扁又大。
            let columnWidth = cover.columnWidth
            let cols = max(2, Int((geo.size.width - 52 + gap) / columnWidth))
            // 一张卡在屏幕上实际多宽，换算成像素：小图档够不够大就照这个判。
            // 站上那档小图只有 360px 宽、官图小档 628px，可 12.9 寸横屏一排四张时
            // 一张卡有六百多像素——小图硬顶上去就是用户说的「封面不清楚」。
            // 卡比小图档大，就直接取原图那一档，别糊。
            let cardPx = ((geo.size.width - 52 - CGFloat(max(0, cols - 1)) * gap)
                          / CGFloat(max(1, cols))) * UIScreen.main.scale
            let wantBigCover = cardPx > 480
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    // 主页上分类条下面那条「分类名 + 共 N 部」整条不要了（你要求删的
                    // 就是这一条）。收藏 / 历史 / 排行这几页还留着，用来认页。
                    if store.section != .home {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(store.sectionTitle)
                                .font(.system(size: 22, weight: .bold))
                                .foregroundColor(Theme.text)
                            Text(headerCountText)
                                .font(.system(size: 12.5))
                                .foregroundColor(Theme.dim.opacity(0.75))
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 26)
                        .padding(.top, 4)
                        .padding(.bottom, 14)
                    }

                    if store.category == .missav && store.section == .home {
                        missavLiveBar
                            .padding(.horizontal, 26)
                            .padding(.bottom, 12)
                    }

                    if euZone {
                        officialNewBar
                    }

                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: gap),
                                             count: cols),
                              alignment: .leading,
                              spacing: 24) {
                        // 普通列表直接按 id 走，不再 Array(enumerated()) 造一份带序号的临时数组
                        // ——那是每次重绘都为一千多条各建一个元组，白烧 CPU。
                        // 只有榜单要序号，而榜单只取前 60 条，代价可以忽略。
                        if store.section == .rank {
                            ForEach(Array(renderedItems.enumerated()), id: \.element.id) { idx, item in
                                VideoCard(item: item,
                                          coverURL: store.coverURL(for: item, thumb: !wantBigCover),
                                          record: store.record(for: item),
                                          isFavorite: store.isFavorite(item),
                                          titleSize: cover.titleFont,
                                          coverWide: false,
                                          brand: euZone ? BrandMark.badge(for: item) : nil,
                                          zoneAspect: zoneAspect,
                                          zoneJacketCrop: japanWideZone,
                                          rankNo: idx + 1,
                                          isNew: store.isNewMissAV(item),
                                          codeOnlyTitle: codeOnlyZone,
                                          tapped: {
                                              store.markMissAVSeen(item)
                                              openDetail(item)
                                          },
                                          onFav: { store.toggleFavorite(item) },
                                          canRemove: true,
                                          onRemove: {
                                              guard store.hideEverywhere(item) > 0 else { return }
                                              ToastHub.shared.show("已移除（顶栏「已隐藏」那里能恢复）")
                                          },
                                          canDeleteInCloud: item.source == "115",
                                          onDeleteInCloud: { pendingCloudDelete = item })
                            }
                        } else {
                            ForEach(renderedItems) { item in
                                VideoCard(item: item,
                                          coverURL: store.coverURL(for: item, thumb: !wantBigCover),
                                          record: store.record(for: item),
                                          isFavorite: store.isFavorite(item),
                                          titleSize: cover.titleFont,
                                          coverWide: false,
                                          brand: euZone ? BrandMark.badge(for: item) : nil,
                                          zoneAspect: zoneAspect,
                                          zoneJacketCrop: japanWideZone,
                                          isNew: store.isNewMissAV(item),
                                          codeOnlyTitle: codeOnlyZone,
                                          tapped: {
                                              store.markMissAVSeen(item)
                                              openDetail(item)
                                          },
                                          onFav: { store.toggleFavorite(item) },
                                          canRemove: true,
                                          onRemove: {
                                              guard store.hideEverywhere(item) > 0 else { return }
                                              ToastHub.shared.show("已移除（顶栏「已隐藏」那里能恢复）")
                                          },
                                          canDeleteInCloud: item.source == "115",
                                          onDeleteInCloud: { pendingCloudDelete = item })
                                    .opacity(store.section == .favorite && store.isFavGrey(item) ? 0.42 : 1)
                            }

                            // 哨兵格：LazyVGrid 只在它快滑进屏幕时才会创建这一格，
                            // 所以它一出现就说明「快到底了」，这时候才放下一批。
                            // 不做「一次全渲染」——那一千多条的数据准备和布局记账，
                            // 在老机器上就是滑起来顿一下的直接原因。
                            if hiddenItemCount > 0 {
                                VStack(spacing: 6) {
                                    ProgressView().scaleEffect(0.6).tint(Theme.gold)
                                    Text("还有 \(hiddenItemCount) 部，往下滑自己接着加载")
                                        .font(.system(size: 10.5))
                                        .foregroundColor(Theme.dim.opacity(0.7))
                                        .lineLimit(1)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 18)
                                .onAppear {
                                    renderCap = min(renderCap + 90, visibleItems.count)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 26)
                    .padding(.bottom, 36)
                }
            }
            .refreshable {
                // 下拉 = 立刻让 missav 那边核对一次，不看 3 分钟的时间窗
                if store.category == .missav && store.section == .home {
                    await store.checkMissAV(force: true)
                } else {
                    await store.reload()
                }
            }
            .onAppear {
                CoverStore.shared.claimAll(Array(visibleItems.prefix(80)))
                // 收藏页：一进来就自己把缺的封面 / 缺的卡片补一遍，
                // 不用再让用户去点顶上那颗「联网补回来」
                if store.section == .favorite {
                    Task { await store.autoFillFavorites() }
                }
            }
            .onChange(of: store.listSignature) { _ in
                // 以前这里是拿整份 id 数组去比，一千多条每次重绘都重算一遍
                CoverStore.shared.claimAll(Array(visibleItems.prefix(120)))
            }
            .onChange(of: store.section) { now in
                // 从主屏切到收藏页时 onAppear 不一定再走一遍：这条兜住
                if now == .favorite { Task { await store.autoFillFavorites() } }
            }
            .onReceive(NotificationCenter.default.publisher(for: VixenGroupCatalog.readyNote)) { _ in
                // 官网总账是开机后异步读的：读完了把顶上那排「官网新片」刷出来
                officialTick &+= 1
            }
            .sheet(isPresented: Binding(get: { officialPick != nil },
                                        set: { if !$0 { officialPick = nil } })) {
                if let s = officialPick { officialNewDetail(s) }
            }
        }
    }

    // MARK: - 官网新片（官网已发、站上还没搬）

    /// 用户原话：「今天官网新片客户端上根本就没更新，你看看官网就知道了」。
    ///
    /// 站上（XXXClub）搬新片天生迟一两天：官网 11-25 发的，站上要等搬运。
    /// 等不到的这一两天，这一区看着就像停更。所以把官网总账里
    /// 官网最近两周发过的、站上还没搬的场次摆出来——官方封面、官方日期、官方演员，
    /// 日期一律按美国时间卡上限，官网预排的下一场不算「今天的新片」（用户点过这处）。
    /// 卡片上写清「站上还没资源」，不冒充当可播的片；今天官网发的那几场如果站上已经收了，
    /// 照样摆出来（标签改成「已在片墙」）—— 不然今天明明发了新片，这一排还是空的。
    private var officialNewBar: some View {
        let scenes = club.officialNewScenes
        return Group {
            if scenes.isEmpty {
                // 没有新片可摆（官网最近两周发的站上都收了）——不藏起来，
                // 摆一行状态：官网那边走到哪一天、下一场是哪天。
                // 藏起来用户就又以为「没更新」了。
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.seal")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(Theme.gold.opacity(0.75))
                    Text(officialBarStatus)
                        .font(.system(size: 10.5))
                        .foregroundColor(Theme.dim)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 26)
                .padding(.bottom, 10)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(Theme.gold)
                        Text(officialBarTitle(scenes))
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(Theme.gold)
                        Spacer(minLength: 6)
                        Text("站上搬来后点「更新片单」")
                            .font(.system(size: 10.5))
                            .foregroundColor(Theme.dim)
                            .lineLimit(1)
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(alignment: .top, spacing: 12) {
                            ForEach(scenes, id: \.id) { s in
                                Button { officialPick = s } label: { officialNewCell(s) }
                                    .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
                .padding(.horizontal, 26)
                .padding(.bottom, 14)
            }
        }
    }

    /// 顶上那句：站上还没收的有几部，今天官网发了几场。
    private func officialBarTitle(_ scenes: [VGScene]) -> String {
        let today = club.officialTodayCount
        // 片墙索引还没到（第一次装、网络没通、索引过期被清了）：
        // 这时候没法说「站上还没资源」，只能照实说索引还没到 ——
        // 但**这一排必须照样摆出来**。以前这里靠 `records.isEmpty` 把整排藏掉，
        // 用户看到的就是「官网今天发了新片、客户端里一张都没有」。
        if club.records.isEmpty {
            return today > 0
                ? "官网新片（美国时间）· 今天发了 \(today) 场 · 片墙索引还没到"
                : "官网新片（美国时间）· 片墙索引还没到"
        }
        let miss = scenes.filter { !club.officialOnWall($0) }.count
        if today > 0 {
            return "官网新片（美国时间）· 今天发了 \(today) 场 · 站上还没资源 \(miss) 部"
        }
        return "官网新片（美国时间）· 站上还没资源 \(miss) 部"
    }

    /// 没有新片时那一行：官网日期 + 下一场。
    private var officialBarStatus: String {
        let today = VixenGroupCatalog.usTodayString()
        var txt = "官网已同步到美国时间 \(today) · 没有站上还没收的场次"
        let t = club.officialTodayCount
        if t > 0 { txt = "官网已同步到美国时间 \(today) · 今天官网发了 \(t) 场，站上都收了" }
        if let n = club.officialNextScene {
            txt += " · 下一场 \(n.series) \(n.date)"
        }
        return txt
    }

    private func officialNewCell(_ s: VGScene) -> some View {
        // 官网这张现在用横版原图（1256×704），格子也按官网比例，
        // 图整张铺进去，一个像素都不裁。
        let cw: CGFloat = 168
        let ch = cw * 704 / 1256
        return VStack(alignment: .leading, spacing: 5) {
            ZStack(alignment: .bottomLeading) {
                CoverImage(url: URL(string: s.displayCover).map { CoverMirror.mapIfNeeded($0) },
                           corner: 9,
                           fallback: s.title,
                           vignette: true,
                           maxPixel: 380,
                           tallFit: true)
                    .frame(width: cw, height: ch)
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                Text(club.officialOnWall(s) ? "已在片墙" : "站上还没资源")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundColor(Theme.gold)
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(Capsule().fill(Color.black.opacity(0.62)))
                    .padding(5)
            }
            Text(s.series)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundColor(Theme.gold)
                .lineLimit(1)
            Text(s.title)
                .font(.system(size: 10.5))
                .foregroundColor(Theme.text.opacity(0.9))
                .lineLimit(2)
                .multilineTextAlignment(.leading)
            Text(s.date)
                .font(.system(size: 10))
                .foregroundColor(Theme.dim)
                .lineLimit(1)
        }
        .frame(width: cw, alignment: .leading)
    }

    /// 点开一场「官网新片」：官方封面 + 官方日期 + 演员，并说明站上还没有。
    private func officialNewDetail(_ s: VGScene) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(s.series)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(Theme.gold)
                Spacer(minLength: 0)
                Button { officialPick = nil } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(Theme.dim)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    CoverImage(url: URL(string: s.displayCover).map { CoverMirror.mapIfNeeded($0) },
                               corner: 12,
                               fallback: s.title,
                               maxPixel: 900,
                               tallFit: true)
                        .frame(width: 320, height: 320 * 704 / 1256)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    Text(s.title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(Theme.text)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("发片日期 \(s.date)")
                        .font(.system(size: 12.5))
                        .foregroundColor(Theme.gold)
                    if !s.models.isEmpty {
                        Text("演员 " + s.models.joined(separator: "、"))
                            .font(.system(size: 12))
                            .foregroundColor(Theme.dim)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text("这是官网已经发出的新片,站上(XXXClub)还没搬进来。站上一有资源,点主屏顶上「更新片单」就会进这一区。")
                        .font(.system(size: 12))
                        .foregroundColor(Theme.dim)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.bg.ignoresSafeArea())
    }
}

// MARK: - 卡片

/// 跟网页主屏的卡片同构：2:3 封面、左上番号、右上画质、右下心形、名称两行、底下一行分类和日期。
struct VideoCard: View {
    let item: VideoItem
    let coverURL: URL?
    let record: WatchRecord?
    let isFavorite: Bool
    /// 番号 + 片名这行的字号。跟着「主屏封面大小」走：封面放大，字也放大一点。
    var titleSize: CGFloat = 13.5
    /// 封面用横版框（16:9，欧美区那套）。默认竖版 2:3。
    var coverWide: Bool = false
    /// 封面左上角那枚厂牌记号（VIXEN / BLACKED…）。只给欧美TVB 区传，别处传 nil 就什么都不画。
    var brand: BrandMark.Badge? = nil
    /// 整格统一的封面框比例（按官网原图规格来）。
    /// 欧美四个区传 1256×704、日系三个破解区传 800×538 ——
    /// 官图整张铺满、一个像素都不裁；没对上官网的条目在同一个框里居中裁，
    /// 一屏出来大小完全一致，不会再有「有高有矮」。
    var zoneAspect: CGFloat? = nil
    /// 日系破解区：官网横图（800×538，封面+封底拼一张）取图时裁出右半正面。
    /// 只在这一区开，别的区照旧走原来的取图链。
    var zoneJacketCrop: Bool = false
    /// 兼容老调用：单条固定比例
    var fixedAspect: CGFloat? = nil
    var rankNo: Int? = nil
    /// 这一轮新上来的片（MissAV 破解区自动更新标出来的）
    var isNew: Bool = false
    /// 卡片上只显示**完整番号**，别的什么都不写（合集区用）。
    /// 用户原话：「这个区里显示的片子番号也有很多错误 应该只是完整番号 别的都没有」。
    var codeOnlyTitle: Bool = false
    let tapped: () -> Void
    let onFav: () -> Void
    /// 115 库扫进来的条目才给：长按「从库里移除」（只动本机片单，网盘文件不动）
    var canRemove: Bool = false
    var onRemove: () -> Void = {}
    /// 115 里的条目才给：长按「在 115 里删除」（真删网盘里那份，进回收站能恢复）
    var canDeleteInCloud: Bool = false
    var onDeleteInCloud: () -> Void = {}

    /// 当前封面的「刷新世代」。官网大图是后台一张张补的，补到之后这条的封面
    /// 就从站上那张缩略图换成了官网原图，框的比例也得跟着从 2:3 变成 800×538。
    /// item 是 struct，光靠它不会重算，所以订阅一下世代号。
    @State private var coverGen = 0

    /// 封面框的比例：
    /// - 官网原图 → 按官网自己的比例（Vixen 320×362、FANZA 800×538）
    /// - 欧美区 → 16:9 横框
    /// - 其余 → 2:3 竖框
    private var coverRatio: CGFloat {
        if let zoneAspect { return zoneAspect }
        if let fixedAspect { return fixedAspect }
        if coverWide { return 16.0 / 9.0 }
        // ⚠️ 以前这里是 item.officialCoverRatio：卡片按「这张图自己的高宽比」排，
        // 官网大图 800×538、javdb 竖图 2:3、抽帧 16:9 全混在一屏，
        // 一屏里卡片一高一矮，用户看到的就是「封面大小不一，跟原来一样」。
        // 现在竖版卡片一律 2:3，图在框里居中裁（官网那张原图仍原样存着，
        // 详情页看的是整张不裁）。
        return 2.0 / 3.0
    }

    /// 官网横图（FANZA 800×538 / Vixen 1256×704）：整张显示，一个像素都不裁。
    /// 用户要的是「封面和官网一致」——铺满模式比例差一点点就会切边。
    ///
    /// 按「这条到底有没有官图」分开处理：有官图 → 整张铺（比例已经跟框一样，正好填满）；
    /// 没有（站上那张竖版海报 / 抽帧）→ 居中裁，框的尺寸不变，一屏还是齐的。
    private var coverFitWhole: Bool {
        if let zoneAspect {
            // 日系那几格一律「铺满」：取图那一步已经把横版拼图裁成右半正面（147:200），
            // 跟框一模一样，铺满就是整张显示。以前这里还会因为「这条标过官网横图」
            // 走 `.fit`，竖图在竖框里留出上下黑边 —— 一屏里就那一张矮一截。
            if zoneJacketCrop { return false }
            // 只有「这一格的框就是按这张图的比例摆的」才整张显示。
            //
            // 以前只要是官图就走 `.fit`：官网竖图 0.884 塞进 2:3 的框，整张缩成
            // 中间一小块、四周全是黑边，一屏里别的卡都铺满，就它缩着 ——
            // 用户说的「封面大小不一 / 显示错误」有一半是这一条。
            let hasOfficial = (item.vixenScene.map { !$0.cover.isEmpty || !$0.displayCover.isEmpty } ?? false)
                || CoverStore.shared.hasOfficialWideCover(for: item)
            guard hasOfficial else { return false }
            let nearPortrait = abs(zoneAspect - VGScene.portraitAspect) / VGScene.portraitAspect < 0.10
            let nearWide = abs(zoneAspect - VGScene.wideAspect) / VGScene.wideAspect < 0.10
            return nearPortrait || nearWide
        }
        return !coverWide && fixedAspect == nil && coverRatio > 1.2
    }

    /// 这一格是不是要按「官网横图裁右半正面」来取图。
    /// 只对**确实拿到了官网那张横图**的条目开：站上那张竖版海报不裁，
    /// 不然一张竖图被当成横图去裁右半，就只剩个边角了。
    private var jacketFace: Bool {
        guard zoneJacketCrop else { return false }
        // 115 合集区（LTX&LADA 合集 / Lada / 4K / 其它 / 欧美中文合集）以前整块关掉，
        // 理由是「它们的封面是从视频里自己截的一帧，不是 FANZA 那种拼图」。
        // 那是这批还没有站上封面时候的事 —— 现在(4.36x)它们已经从片单里按番号借到了
        // `/jdb /jdbm` 那几张 800×538 的「封面 + 封底」拼图。整块关掉裁切的后果是：
        // 横图塞进 147:200 的竖框、`.fill` 居中一刀，正好切在封底和正面的交界上，
        // 屏幕上看到的就是封底那一片竖排日文 —— 用户说的「这个区封面还是不显示」。
        //
        // 现在不按来源一刀切了：是不是拼图由 `looksLikeJacketPair`（宽高比 1.34~1.62）
        // 在解码层和渲染层各判一次，16:9 的截帧比 1.78，两处都不会被切。
        return (zoneAspect ?? 1) < 1
    }

    /// 封面下面那一行：日本片是「番号 + 片名」，没番号的（欧美 / 素人）只给片名。
    /// 用 Text 拼接而不是两个 Text 并排，是为了长片名能自然折到第二行。
    private var titleLine: Text {
        // 合集区（LTXDA 合集）：只写完整番号，不拖片名、中字、画质那一串。
        // 认不出番号的那种，以前退回整条片名——那一格的名字又长又乱（几十个字带水印），
        // 一张卡上糊成一片，用户说的「别的都没有」就是这个。现在只写「无番号」。
        if codeOnlyTitle {
            if !item.code.isEmpty {
                return Text(item.code)
                    .font(.system(size: titleSize, weight: .semibold))
                    .foregroundColor(Theme.gold.opacity(0.95))
            }
            // 认不出番号的：这一行就空着。
            // 以前写「无番号」——一屏二十来张卡里有七八张顶着同样的三个字，
            // 扫过去全是噪音，反而看不出哪张有番号。空着跟有番号的卡一样对齐，
            // 详情页里还有完整文件名可看。
            return Text("")
        }
        let name = item.titleWithoutCode
        let base = Text(name.isEmpty ? item.displayTitle : name)
            .font(.system(size: titleSize))
            .foregroundColor(Theme.text)
        guard !item.code.isEmpty else { return base }
        return Text(item.code)
            .font(.system(size: titleSize, weight: .semibold))
            .foregroundColor(Theme.gold.opacity(0.92))
            + Text("  ")
            + base
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
                ZStack(alignment: .topLeading) {
                    // 整卡的点击区放在最底下这一层。
                    // 以前是套在整个 VStack 上的 `.onTapGesture`，它跟封面上那颗心形按钮
                    // 抢同一块地方：手指点心形偶尔被整卡手势吞掉，心形不变、收藏也没进库，
                    // 用户看到的就是「点了没反应、收藏页还是空的」。
                    // 现在封面这一格只有这一层透明视图接点击，心形按钮浮在它上面自己收自己的。
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { tapped() }

                    // 卡片不再挂投影：一屏十几张卡各算一次高斯模糊，滚动时全压在 GPU 上，
                    // A10X 这种老芯片最吃不消。立体感靠外面那圈一像素描边就够，几乎不要钱。
                    // 封面框的比例：Vixen Group 八个系列用官网那张的原始比例（320×362），
                    // 别的片照旧 2:3。官网主图是竖版但偏方，塞进 2:3 会被裁掉两边，
                    // 用户要的是「按官网的标准」——那就别裁、别变形。
                    CardCover(item: item, primary: coverURL,
                              // 卡片实际宽度就两百来点，@2x 也就四百多像素。以前按 760 解，
                   // 一屏十几张大图同时驻留内存，A10X 上光解码就能把滚动拖死。
                   // 横框（官网横图）卡片宽约 300pt，@2x 也就 600 出头；给 720 足够，
                   // 再大只是让 A10X 多解一遍、多占一份内存。
                   // 裁右半那一档还得再高一截:横图裁完只剩 0.735 的宽,
                   // 卡片 @2x 要 460 上下,给 520 才不至于放大发虚。
                   maxPixel: jacketFace ? 760
                                         : ((zoneAspect ?? 0) > 1.2 || coverWide ? 760 : 620),
                              wideFrame: coverWide || ((zoneAspect ?? 1) > 1.2),
                              fitWhole: coverFitWhole,
                              jacketCrop: jacketFace)
                        .aspectRatio(coverRatio, contentMode: .fit)
                        .allowsHitTesting(false)

                    // 左上角原来挂番号，现在番号挪到封面下面那一行（跟 missav 一样），
                    // 图片上不再重复一遍，画面干净点、也不挡封面。
                    // 欧美区在这挂一枚厂牌记号（VIXEN / BLACKED / TUSHY RAW…），
                    // 扫一眼就知道是哪家的片，不用翻到片名那行去找。
                    // 自动更新留意到的新片在同一行的右边挂 NEW，点开过一次就消。
                    if brand != nil || isNew {
                        VStack(alignment: .leading, spacing: 0) {
                            HStack(spacing: 5) {
                                if let brand {
                                    BrandChip(badge: brand)
                                }
                                if isNew {
                                    Text("NEW")
                                        .font(.system(size: 10, weight: .heavy))
                                        .foregroundColor(Color(red: 0.08, green: 0.06, blue: 0.03))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2.5)
                                        .background(Capsule().fill(Theme.gold))
                                }
                                Spacer(minLength: 0)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(7)
                    }

                    // 右上：画质 / 中字
                    VStack {
                        HStack {
                            Spacer()
                            VStack(alignment: .trailing, spacing: 4) {
                                if let badge = item.resolutionBadge {
                                    Text(badge)
                                        .font(.system(size: 10.5, weight: .bold))
                                        .foregroundColor(Color(red: 0.08, green: 0.06, blue: 0.03))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(RoundedRectangle(cornerRadius: 4)
                                            .fill(Theme.gold.opacity(0.92)))
                                }
                                // 这条播的是中字版：主屏上直接标出来，
                                // 不用点进去才知道这部有字幕
                                if item.hasChineseSubtitle {
                                    Text("中字")
                                        .font(.system(size: 10, weight: .heavy))
                                        .foregroundColor(Theme.gold)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(RoundedRectangle(cornerRadius: 4)
                                            .fill(Color.black.opacity(0.82)))
                                        .overlay(RoundedRectangle(cornerRadius: 4)
                                            .stroke(Theme.gold.opacity(0.7), lineWidth: 0.8))
                                }
                            }
                        }
                        Spacer()
                    }
                    .padding(7)

                    // 排行榜序号
                    if let rankNo {
                        VStack {
                            HStack {
                                Text("\(rankNo)")
                                    .font(.system(size: 26, weight: .bold))
                                    .foregroundColor(Theme.gold)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 3)
                                    .background(Color.black.opacity(0.82))
                                    .clipShape(RoundedCorner(radius: 8, corners: [.bottomRight]))
                                Spacer()
                            }
                            Spacer()
                        }
                    }

                    // 底部：时长 + 收藏心形
                    VStack {
                        Spacer()
                        HStack(alignment: .bottom) {
                            if !item.durationText.isEmpty {
                                Text(item.durationText)
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(RoundedRectangle(cornerRadius: 3)
                                        .fill(Color.black.opacity(0.7)))
                            }
                            Spacer()
                            Button(action: onFav) {
                                Image(systemName: isFavorite ? "heart.fill" : "heart")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundColor(isFavorite ? Theme.gold : Color(white: 0.82))
                                    .frame(width: 30, height: 30)
                                    .background(Circle().fill(Color.black.opacity(0.7)))
                                    .overlay(Circle().stroke(
                                        isFavorite ? Theme.gold.opacity(0.45) : Color.white.opacity(0.12),
                                        lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(7)

                    // 观看进度
                    if let record, record.progress > 0.01 {
                        VStack {
                            Spacer()
                            Rectangle()
                                .fill(Theme.gold)
                                .frame(height: 3)
                                .scaleEffect(x: min(max(record.progress, 0), 1), y: 1, anchor: .leading)
                        }
                    }
                }
                .overlay(
                    // 描边只是一根一像素的线，用纯色就够；以前这里是渐变，一千多张卡各算一遍没意义
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Theme.gold.opacity(0.2), lineWidth: 0.9)
                )

                // 跟 missav 一样：封面下面第一行是番号，紧接着是片名。
                // 番号用金色，一眼能认出是哪一部；片名里自带的番号先剥掉，不重复显示。
                titleLine
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(height: 36, alignment: .top)
                    .contentShape(Rectangle())
                    .onTapGesture { tapped() }

                HStack(spacing: 8) {
                    if !item.categoryText.isEmpty {
                        Text(item.categoryText)
                            .font(.system(size: 11.5))
                            .foregroundColor(Theme.gold.opacity(0.65))
                            .lineLimit(1)
                    }
                    if !item.date.isEmpty {
                        Text(item.date)
                            .font(.system(size: 11.5))
                            .foregroundColor(Theme.dim.opacity(0.6))
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
                .onTapGesture { tapped() }
            }
            .contextMenu {
                if canDeleteInCloud {
                    Button(role: .destructive) { onDeleteInCloud() } label: {
                        Label("在 115 里删除（进回收站，能恢复）", systemImage: "trash.slash")
                    }
                }
                if canRemove {
                    Button(role: .destructive) { onRemove() } label: {
                        Label("移除这部（新片榜 / 各专区都不再出现）", systemImage: "trash")
                    }
                }
                Button { onFav() } label: {
                    Label(isFavorite ? "取消收藏" : "收藏", systemImage: isFavorite ? "heart.slash" : "heart")
                }
            }
            .task(id: item.id) {
                // 站上没给封面（115 库整批、本地没抽到帧）：进视野就去公开站问一次。
                // claim 自己幂等，重复问不会重复排队。
                //
                // ⚠️ 「没图」和「只有一张占位卡」是两回事，以前只认前一种：
                // 占位卡也是本地文件、也是地址，`coverURL` 不为 nil，于是整个 guard
                // 直接 return —— 这一格的截帧从来没排上过，几百张卡就永远停在
                // 黑底那一行字上（用户反复说的「封面不显示」）。
                // 现在只要卡上显示的不是**真封面**，就排一次它自己的画面。
                let hasOwn = CloudFrameCover.existing(item.id) != nil
                let hasReal = hasOwn || CoverStore.shared.hasRealCover(item)
                let ownLocal = (coverURL?.isFileURL ?? true)
                if item.source == "115", !CoverStore.prefersVendorPoster(item),
                   !hasReal, ownLocal {
                    CloudFrameQueue.shared.request(item.id)
                }
                if coverURL == nil, !hasReal { CoverStore.shared.claim(item) }
            }
            .onReceive(CoverStore.shared.$rev) { g in
                // 官网大图是后台一张张补的。补到这一条之后，封面从站上那张缩略图
                // 换成官网原图，框的比例也要从 2:3 换成 800×538 —— 这里订阅一下
                // 世代号，让这张卡重算一次（不订阅的话要等滚动出去再回来才变）。
                coverGen = g
            }
    }
}

/// 卡片上那一格封面。
///
/// 站上自带封面的（大多数）直接用，什么信号都不订阅，滚动时零额外开销。
/// 只有「站上没图、等兜底补」的那些才在这一格里盯补图信号：
/// 补到一张只让这一格重画，主屏那一千多张卡不再跟着整屏重算。
struct CardCover: View {
    let item: VideoItem
    let primary: URL?
    /// 按目标尺寸解码的像素上限。竖版 560 够用；横版框更宽，给到 760。
    var maxPixel: Int = 560
    /// 框是横的（欧美区）：里面放竖版海报要居中，别裁。
    var wideFrame: Bool = false
    /// 官网横图（FANZA 800×538）：整张显示，一个像素都不裁。
    var fitWhole: Bool = false
    /// 官网那张横图里只取**右半正面**（147:200），铺进竖卡框。
    /// 不裁的话横图在竖框里只露中间窄窄一条 —— 用户说的「只放一半的一半」。
    var jacketCrop: Bool = false
    /// 日本带番号那批：官方大图补到以后换成本机这张。
    /// 只在这一格换，不牵动整屏的封面地址缓存。
    @State private var vendor: URL?
    /// 取图失败往后挪一格。顺序：镜像 → 官网原址 → 站上原图。
    ///
    /// 以前只留一个 `retried` 槽位，官图一挂就直接 claim，结果官网 CDN 连不上的
    /// 时候（国内网络很常见）整面墙全是空白胶片。现在一格一格退，退到底才算没图。
    @State private var step = 0

    /// 镜像没取到时才去总账里找官网原址（现算：滚一屏四十张卡，
    /// 不能每一帧都去总账里按片名匹配一次）。
    @State private var officialOriginal: URL?
    /// 日本片的两条官网原址（digital 那条是 800×538 的正主）。同样是失败后才现算。
    @State private var vendorFallbacks: [URL] = []

    /// 这一格能试的地址，按可信度排好。
    private var chain: [URL] {
        var out: [URL] = []
        if let p = primary, !out.contains(p) {
            out.append(p)
            // 原图还没搬上去时，同一张的卡片缩略图也认 —— 628 宽，铺大图略软，
            // 但总比退回一张不相干的站上图、或者干脆空白强。
            if let t = CoverMirror.thumbSibling(of: p) { out.append(t) }
        }
        if let o = officialOriginal, !out.contains(o) { out.append(o) }
        // 日本片：镜像没这张就往官网那几条原址退（digital → mono），再不行才轮到站上图。
        // 这一串是**第一次取图失败时才现算**（@State 存着），不是每帧算 ——
        // 一屏几十张卡，每帧都去归一化番号 + 拼地址，A10X 直接就拖滞了。
        for u in vendorFallbacks where !out.contains(u) { out.append(u) }
        // 官网彻底不通：退到站上那张原图，宁可换张图也别空着
        let sc = item.siteCover
        if sc.lowercased().hasPrefix("http"), let u = URL(string: sc), !out.contains(u) { out.append(u) }
        return out
    }

    private var shown: URL? {
        let c = chain
        guard !c.isEmpty else { return nil }
        if step == 0 { return vendor ?? c[0] }
        return c[min(step, c.count - 1)]
    }

    var body: some View {
        if let url = shown {
            // 站上这张图挂了也去问一次兜底，跟以前一样；
            // 卡片宽 170～330pt，用不着 800×1200 的原图：按 560px 解，一张 0.8MB 变 0.2MB。
            // 标题在封面下面，封面自己那层渐晕也去掉——一屏四十张卡，省的是四十次合成。
            CoverImage(url: url, corner: 12, fallback: item.displayTitle,
                       vignette: false, jacketCrop: jacketCrop,
                       onPrimaryFail: {
                           // 这一格挂了：往后挪一格（镜像 -> 官网 -> 站上原图），
                           // 全试完还没图才去问兜底补图。
                           if officialOriginal == nil,
                              let s = item.vixenScene?.displayCover,
                              let u = URL(string: s),
                              u.absoluteString != primary?.absoluteString {
                               officialOriginal = u
                           }
                           if vendorFallbacks.isEmpty {
                               let v = CoverStore.shared.vendorOriginals(for: item)
                               if !v.isEmpty { vendorFallbacks = v; return }
                           }
                           if step < chain.count - 1 { step += 1; return }
                           // 全试完还没图：115 里那批直接拿这条视频自己的画面补一帧
                           // （后台截、存本地，之后断网也有图）
                           if item.source == "115", !CoverStore.prefersVendorPoster(item) { CloudFrameQueue.shared.request(item.id) }
                           CoverStore.shared.claim(item)
                       },
                       maxPixel: maxPixel,
                       tallFit: wideFrame,
                       fitWhole: fitWhole,
                       autoJacket: jacketCrop)
                .onAppear { pickVendor() }
                .onReceive(CoverStore.shared.$rev) { _ in pickVendor() }
        } else {
            WaitingCover(item: item, maxPixel: maxPixel, wideFrame: wideFrame)
        }
    }

    /// 官方大图到了就换上来。没有就什么都不做，继续显示站上那张。
    private func pickVendor() {
        // 先查字典（便宜），有了才做番号判断；一千多张卡一起收信号时别每条都跑正则
        guard let u = CoverStore.shared.officialCover(for: item),
              CoverStore.prefersVendorPoster(item) else { return }
        if u != vendor { vendor = u }
    }
}

private struct WaitingCover: View {
    let item: VideoItem
    var maxPixel: Int = 560
    var wideFrame: Bool = false
    @State private var local: URL?

    var body: some View {
        CoverImage(url: local, corner: 12, fallback: item.displayTitle,
                   vignette: false,
                   onPrimaryFail: {
                       if item.source == "115", !CoverStore.prefersVendorPoster(item) { CloudFrameQueue.shared.request(item.id) }
                       CoverStore.shared.claim(item)
                   },
                   maxPixel: maxPixel,
                   tallFit: wideFrame,
                   // 卡片框已经统一成 2:3，这里不再按单张图的自身比例“整张塞进去”，
                   // 否则宽图会在框里留黑边、看着还是大小不一。整张不裁的看详情页。
                   fitWhole: false)
            .onAppear {
                local = CoverStore.shared.cover(for: item)
                // 这一格连"占位卡"都还没有（地址 nil）：115 的条目直接排一次自己的画面，
                // 别等公开站那一圈问完才轮到它。
                if item.source == "115", !CoverStore.prefersVendorPoster(item),
                   CloudFrameCover.existing(item.id) == nil,
                   !CoverStore.shared.hasRealCover(item) {
                    CloudFrameQueue.shared.request(item.id)
                }
            }
            .onReceive(CoverStore.shared.$rev) { _ in
                let u = CoverStore.shared.cover(for: item)
                if u != local { local = u }
            }
    }
}

/// 顶栏那颗搜索框。
///
/// 单独立出来，就是为了让打字的时候只有这一小块重画：
/// 文字存在它自己的 @State 里，往全局状态送的只是「停手之后的结果」。
/// 以前它直接绑 store.query，按一个键整屏连几千条卡一起重算，A10X 上肉眼可见地卡。
struct SearchFieldBar: View {
    @EnvironmentObject var store: AppStore
    @State private var text: String = ""

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(Theme.dim)
            TextField("搜番号 / 片名 / 女优，如 SSIS-001", text: $text)
                .font(.system(size: 15))
                .foregroundColor(Theme.text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)
                .submitLabel(.search)
                .onChange(of: text) { v in
                    store.setQuery(v)
                }
            if !text.isEmpty {
                Button {
                    text = ""
                    store.setQuery("")
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(Theme.dim)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color.white.opacity(0.06))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .stroke(Color.white.opacity(0.07), lineWidth: 1)
        )
        .onAppear { text = store.query }
        // 别处把搜索清掉（空状态那颗按钮）时，把框里的字也跟着清掉
        .onChange(of: store.appliedQuery.isEmpty) { empty in
            if empty, !text.isEmpty { text = "" }
        }
    }
}

/// 只给一角做圆角
struct RoundedCorner: Shape {
    var radius: CGFloat
    var corners: UIRectCorner

    func path(in rect: CGRect) -> Path {
        let p = UIBezierPath(roundedRect: rect,
                             byRoundingCorners: corners,
                             cornerRadii: CGSize(width: radius, height: radius))
        return Path(p.cgPath)
    }
}

/// 设置页的外壳：先把底铺上，等弹层动画走完再让真正的设置页出场。
/// 目的只有一个——别让「弹层动画」和「设置页首次布局」同时压在主线程上。
/// 老 iPad 上这两件事撞一起，主线程一堵，系统就当 App 卡死了。
/// 详情页的「先铺底、再建设」包装。
///
/// 老 iPad 上「卡片弹层动画」和「一整页控件首次布局」撞在同一帧里，主线程会被
/// 堵死，表现就是点一下、整个 App 直接没了。设置页当初就是这么修的（见下面的
/// SettingsCover），详情页一直还留着老写法——点卡片就闪退，多半就是这一下。
struct DetailCover: View {
    let item: VideoItem
    @EnvironmentObject var store: AppStore
    @State private var ready = false

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            if ready {
                DetailView(item: item)
                    .environmentObject(store)
            }
        }
        .task {
            NVTrace.mark("detail-cover", item.displayTitle)
            if !ready {
                // 等弹层动画走完再建详情页（280ms 差不多，和设置页一个节奏）
                try? await Task.sleep(nanoseconds: 280_000_000)
                ready = true
                NVTrace.mark("detail-built", item.displayTitle)
            }
        }
    }
}

struct SettingsCover: View {
    @EnvironmentObject var store: AppStore
    @State private var ready = false

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            if ready {
                SettingsView()
                    .environmentObject(store)
            }
        }
        .task {
            if !ready {
                // 等弹层动画基本走完再建设置页（260ms 差不多）
                try? await Task.sleep(nanoseconds: 260_000_000)
                ready = true
            }
        }
    }
}
