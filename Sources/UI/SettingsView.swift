import SwiftUI
import UIKit

@MainActor
struct SettingsView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State private var site: String = Defaults.site
    @State private var savedHint = false
    @State private var iconMode: String = UserDefaults.standard.string(forKey: "nv.icon.mode") ?? "default"
    @State private var jdbChecking = false
    @State private var c115Checking = false
    @State private var c115CheckText = ""
    @State private var c115LoginBusy = false
    @State private var c115LoginText = ""
    @State private var c115LoggedIn = false
    /// 115 免登录：直链和浏览器播先按游客态试，不拿登录当前提
    @State private var guestFirst = Cloud115.shared.guestFirst
    @State private var showMissAVAccount = false
    /// 色花堂:站换域名了直接在这儿改
    @State private var shtHost = SehuaSite.host
    /// 欧美版块地址：留空就自己去首页认一块「欧美…中字」的版。
    /// 免登全靠翻这个版块，认不对就什么都翻不到，所以给个手填的口子。
    @State private var shtBoard = SehuaSite.board
    @State private var shtSaved = false
    @State private var msvTick = 0
    /// 欧美区封面借片墙的命中情况，进这一页算一次就够
    @State private var coverBorrowText = "—"
    /// 「欧美TVB 中文合集」封面诊断（对上官网几部 / 有官图几部），进来时算一次
    @State private var packCoverText = "—"

    /// 共享单例本来就不归这个视图所有，用 ObservedObject 观察就够了。
    /// （以前写成 StateObject，相当于让一页设置去「持有」全局对象，
    ///  这一页被销毁时容易跟 App 根视图抢所有权，老机器上偶发闪退。）
    @ObservedObject private var security = VaultSecurity.shared
    @ObservedObject private var shield = AccountShield.shared
    @ObservedObject private var auto115 = Cloud115AutoLogin.shared
    /// 字幕库那行统计要跟着变（导入 / 指定之后回来能立刻看到数字）
    @ObservedObject private var subLib = SubtitleLibrary.shared

    /// MissAV 实时更新那一条的状态，人话
    private var missavFeedStatusText: String {
        if store.missavChecking { return "正在核对 missav 最新无码破解…" }
        var parts: [String] = []
        if let at = store.missavCheckedAt {
            let f = DateFormatter()
            f.dateFormat = "MM-dd HH:mm"
            parts.append("上次核对 " + f.string(from: at))
        } else {
            parts.append("还没核对过")
        }
        if !store.missavNote.isEmpty { parts.append(store.missavNote) }
        parts.append(store.missavNewIDs.count > 0
                     ? "新片 \(store.missavNewIDs.count) 部"
                     : "没有待看的新片")
        return parts.joined(separator: " · ")
    }
    /// 已存账号那两行只在进来时取一次：读钥匙串 + 解混淆是同步活儿，
    /// 放进 body 里就是每次状态变化都摸一次钥匙串（老 iPad 上会卡住主线程）。
    @State private var builtinAccountMasked = ""
    /// 封面统计不走实时订阅：补图时每补一张都会发一次变更，这一页就会整页重算，
    /// 老 iPad 上直接卡成点不动。改成两秒取一次快照。
    @State private var coverSnap = CoverSnapshot()
    @State private var showPinSheet = false
    @State private var showShield = false
    @State private var showSubtitleLib = false
    /// 115 库里中字版的统计（认出来多少部 / 规则换过来多少部 / 存了多版本多少部）
    @State private var cnStat: (cn: Int, picked: Int, multi: Int) = (0, 0, 0)
    @State private var newPin = ""
    @State private var pinMsg: String?
    /// 播放内核那几档（改一项就落一次本机，退出再进来还是这套）
    @State private var kernelHW = KernelSettings.hardwareDecoding
    @State private var kernelCache = KernelSettings.cacheLevel
    @State private var kernelSubFont = KernelSettings.subFontSize
    @State private var kernelScaler = KernelSettings.scaler
    @State private var kernelBackend = KernelSettings.renderBackend
    /// 夜匣专线（所有专区的片统一走一条本机线路）
    @State private var lineOn = NVPlayLine.enabled
    /// 进度条粗细
    @State private var barSize = KernelSettings.barSize
    /// 主屏封面大小（小／中／大）
    @State private var coverSize = KernelSettings.coverSize
    /// 控制条收起后底部那条细条要不要也自动收掉
    @State private var miniBarAutoHide = KernelSettings.miniBarAutoHide
    /// 播放时那条大进度条要不要一直挂着
    @State private var controlsAlwaysOn = KernelSettings.controlsAlwaysOn
    /// 默认全屏铺满（裁黑边）

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()

                ScrollView {
                    // LazyVStack：进来只算看得见的那几块。以前是 VStack，
                    // 一开设置就把一整页（几十张卡、上百个控件）全部建一遍，
                    // 老 iPad 上那一下主线程堵得死死的，系统一看不响应就把 App 收了，
                    // 表现出来就是「点设置偶发闪退」。
                    LazyVStack(alignment: .leading, spacing: 26) {
                        // 放在最上面:第二台 iPad 装完第一件事就是找它。
                        // 以前它排在「115 保管端」那一大张卡后面那一屏之外,
                        // 用户翻过去只看到「屏幕常亮」接着就是字幕库,以为这功能没做。
                        section("115 借票 · 加设备不用重登（这台当客户端）") {
                            Cloud115BorrowCard()
                        }

                        section("站点") {
                            VStack(alignment: .leading, spacing: 10) {
                                TextField("https://…", text: $site)
                                    .textFieldStyle(.plain)
                                    .font(.system(size: 14, design: .monospaced))
                                    .foregroundColor(Theme.text)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled(true)
                                    .padding(.horizontal, 13)
                                    .padding(.vertical, 11)
                                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.07)))

                                HStack(spacing: 10) {
                                    Button {
                                        Defaults.site = VaultAPI.normalize(site)
                                        site = Defaults.site
                                        savedHint = true
                                        Task { await store.reload() }
                                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                                            savedHint = false
                                        }
                                    } label: {
                                        Text("保存并刷新")
                                            .font(.system(size: 14, weight: .bold))
                                            .foregroundColor(.black)
                                            .padding(.horizontal, 18)
                                            .padding(.vertical, 10)
                                            .background(Capsule().fill(Theme.gold))
                                    }
                                    .buttonStyle(.plain)

                                    if savedHint {
                                        Text("已保存")
                                            .font(.system(size: 13))
                                            .foregroundColor(Theme.gold)
                                    }
                                    Spacer()
                                }

                                Text("片单和封面都直接从这儿取，改完点保存就换源。")
                                    .font(.system(size: 12))
                                    .foregroundColor(Theme.dim.opacity(0.75))
                            }
                        }

                        section("站点配置") {
                            SiteConfigCard()
                        }

                        section("115 网盘") {
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(Cloud115.shared.isLoggedIn ? Theme.gold : Color.orange.opacity(0.85))
                                    .frame(width: 7, height: 7)
                                Text(auto115.statusText)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundColor(Theme.text)
                                    .lineLimit(2)
                                Spacer(minLength: 0)
                            }

                            Text("打开客户端就用包里这组账号自己登，不扫码、不输密码 · 登录态在本机存四份（偏好/文稿/应用支持/钥匙串），每次用 115 时自动续期，掉了自己重登")
                                .font(.system(size: 12))
                                .foregroundColor(Theme.dim.opacity(0.75))

                            HStack(spacing: 10) {
                                Button {
                                    c115Checking = true
                                    c115CheckText = ""
                                    Task {
                                        let r = await Cloud115.shared.checkLogin()
                                        c115CheckText = r.verdict == .ok ? "115 认这份登录态 ✓" : r.message
                                        c115Checking = false
                                    }
                                } label: {
                                    Text(c115Checking ? "检查中…" : "检查登录态")
                                        .font(.system(size: 14, weight: .bold))
                                        .foregroundColor(.black)
                                        .padding(.horizontal, 18)
                                        .padding(.vertical, 10)
                                        .background(Capsule().fill(Theme.gold.opacity(c115Checking ? 0.5 : 1)))
                                }
                                .buttonStyle(.plain)
                                .disabled(c115Checking)

                                if !c115CheckText.isEmpty {
                                    Text(c115CheckText)
                                        .font(.system(size: 11.5))
                                        .foregroundColor(Theme.dim)
                                        .lineLimit(2)
                                }
                                Spacer(minLength: 0)
                            }

                            // 账号是打在包里的：这行只让人确认「号已经在包里」，不用自己填
                            if !builtinAccountMasked.isEmpty {
                                HStack(spacing: 7) {
                                    Image(systemName: "person.crop.circle.badge.checkmark")
                                        .font(.system(size: 12))
                                        .foregroundColor(Theme.gold.opacity(0.9))
                                    Text("已存账号：\(builtinAccountMasked)")
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundColor(Theme.text)
                                    Spacer(minLength: 0)
                                }
                            }

                            VStack(alignment: .leading, spacing: 5) {
                                Text("点一下登录")
                                    .font(.system(size: 14))
                                    .foregroundColor(Theme.text)
                                Text("打开客户端后到这儿点这一下就行：先用包里带着的那份登录态登上（不扫码、不输密码），它不行才退回账号密码。")
                                    .font(.system(size: 11.5))
                                    .foregroundColor(Theme.dim.opacity(0.75))
                                Text("登上以后登录态一直存在本机，每次跟 115 通信都顺手续期，不用每次打开都点；哪天掉了，回来再点这一下就回来了。")
                                    .font(.system(size: 11.5))
                                    .foregroundColor(Theme.dim.opacity(0.6))
                                if !c115LoginText.isEmpty {
                                    Text(c115LoginText)
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundColor(c115LoggedIn ? Theme.gold : Theme.dim)
                                        .padding(.top, 2)
                                }
                            }

                            HStack(spacing: 10) {
                                Button {
                                    guard !c115LoginBusy else { return }
                                    c115LoginBusy = true
                                    c115LoginText = "正在登录…"
                                    c115LoggedIn = false
                                    Task {
                                        let r = await Cloud115LoginOnce.run(onStage: { stage in
                                            c115LoginText = stage.rawValue
                                        })
                                        await MainActor.run {
                                            c115LoginBusy = r.pending
                                            c115LoggedIn = r.ok
                                            c115LoginText = r.message
                                        }
                                    }
                                } label: {
                                    Text(c115LoginBusy ? "正在登…" : (c115LoggedIn ? "已登录 ✓" : "登录"))
                                        .font(.system(size: 15, weight: .bold))
                                        .foregroundColor(.black)
                                        .padding(.horizontal, 26)
                                        .padding(.vertical, 11)
                                        .background(Capsule().fill(Theme.gold.opacity(c115LoginBusy ? 0.5 : 1)))
                                }
                                .buttonStyle(.plain)
                                .disabled(c115LoginBusy)

                                Text("账号密码存在本机钥匙串")
                                    .font(.system(size: 11.5))
                                    .foregroundColor(Theme.dim.opacity(0.7))
                                Spacer(minLength: 0)
                            }

                            Divider().background(Color.white.opacity(0.08))

                            Toggle(isOn: Binding(
                                get: { guestFirst },
                                set: { v in
                                    guestFirst = v
                                    Cloud115.shared.guestFirst = v
                                    Cloud115.shared.clearPlayCache()
                                }
                            )) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("115 免登录优先（直链 / 浏览器播 / 网盘挂载）")
                                        .font(.system(size: 14))
                                        .foregroundColor(Theme.text)
                                    Text("默认开。有登录态时直接用登录态取流（最快，打开就能播）；登录态不在时才先不带登录态试一次，公开分享 / 不设限的那批直接能用，不通再自动用包里存着的账号密码登（不扫码、不输密码）。关掉就恢复成必须先登录")
                                        .font(.system(size: 11.5))
                                        .foregroundColor(Theme.dim.opacity(0.75))
                                }
                            }
                        }

                        // iPad 当 115 保管端：登录票只在这一台刷新，安卓只来要票
                        section("115 保管端") {
                            Cloud115BridgeCard()
                        }

                        // 反过来（借票）那张卡已经挪到设置页最上面了：
                        // 它排在保管端那张长卡后面时，用户根本翻不到。

                        // 卡卡字幕组这类「按季发电报附件」的字幕库：
                        // 一次把 115 里的字幕目录同步进本机，之后每部片开播自动挂
                        KakaLibraryCard()

                        JavSubtitleCard()

                        JavZimaSubtitleCard()

                        SehuaSubtitleZoneCard()

                        StudioWeeklyCard()

                        section("MissAV 破解源") {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack(spacing: 8) {
                                    Circle()
                                        .fill(MissAVAuth.shared.state == .loggedIn ? Theme.gold : Color.orange.opacity(0.85))
                                        .frame(width: 7, height: 7)
                                    Text(missAVStatusTitle)
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundColor(Theme.text)
                                    Spacer()
                                }

                                Text("missav 整站挂在 Cloudflare 后面，登录只能借真浏览器内核完成。登好之后，抓播放地址和播放分片都带着这份会话。")
                                    .font(.system(size: 11))
                                    .foregroundColor(Theme.dim.opacity(0.75))
                                    .lineSpacing(2)

                                Text(MissAVAccountPool.shared.summary)
                                    .font(.system(size: 12))
                                    .foregroundColor(Theme.dim.opacity(0.8))
                                    .lineLimit(2)

                                Divider().background(Color.white.opacity(0.08))

                                // 无码破解区的实时更新：每 3 分钟自己去核对一次，
                                // 新上来的片在卡片上挂 NEW，下拉刷新 = 立刻核对
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack(spacing: 8) {
                                        Image(systemName: "bolt.horizontal.circle")
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundColor(Theme.gold)
                                        Text("无码破解 · 有新片自动跟进")
                                            .font(.system(size: 13.5, weight: .semibold))
                                            .foregroundColor(Theme.text)
                                        Spacer(minLength: 6)
                                        Button {
                                            Task { await store.checkMissAV(force: true) }
                                        } label: {
                                            Text(store.missavChecking ? "核对中…" : "立即核对")
                                                .font(.system(size: 12, weight: .bold))
                                                .foregroundColor(store.missavChecking ? Theme.dim : Theme.gold)
                                        }
                                        .buttonStyle(.plain)
                                        .disabled(store.missavChecking)
                                    }
                                    Text(missavFeedStatusText)
                                        .font(.system(size: 11.5))
                                        .foregroundColor(Theme.dim.opacity(0.8))
                                        .lineSpacing(2)
                                    Text("停在这一区时每 3 分钟自己核一次；平时回前台也会核一次。只在时间窗过了才真去拉，不会一直撞 missav。新片在封面上挂 NEW，点开过一次就消。")
                                        .font(.system(size: 11))
                                        .foregroundColor(Theme.dim.opacity(0.6))
                                        .lineSpacing(2)
                                }

                                HStack(spacing: 10) {
                                    Button {
                                        showMissAVAccount = true
                                    } label: {
                                        Text(MissAVAuth.shared.state == .loggedIn ? "管理账号" : "账号登录")
                                            .font(.system(size: 14, weight: .bold))
                                            .foregroundColor(.black)
                                            .padding(.horizontal, 18)
                                            .padding(.vertical, 10)
                                            .background(Capsule().fill(Theme.gold))
                                    }
                                    .buttonStyle(.plain)
                                    Spacer()
                                }

                                Divider().background(Color.white.opacity(0.08))

                                HStack(spacing: 8) {
                                    Image(systemName: "shield.lefthalf.filled")
                                        .font(.system(size: 11))
                                        .foregroundColor(MissAVGuard.isCoolingDown ? Color.orange : Theme.dim.opacity(0.8))
                                    Text(MissAVGuard.statusText)
                                        .font(.system(size: 12))
                                        .foregroundColor(MissAVGuard.isCoolingDown ? Color.orange : Theme.dim.opacity(0.8))
                                        .lineSpacing(2)
                                    Spacer(minLength: 6)
                                    if MissAVGuard.isCoolingDown {
                                        Button("马上重试") {
                                            MissAVGuard.resetNow()
                                            msvTick += 1
                                        }
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundColor(Theme.gold)
                                        .buttonStyle(.plain)
                                    }
                                }

                                Text("防封与伪装：页面请求串行排队、随机间隔；每日配额（页面 240 / 登录 8 / 抓流 300）；撞到人机校验自动退避 1 分半 → 5 分 → 15 分 → 30 分 → 1 小时；设备身份每次启动换一套，每个号独立会话。")
                                    .font(.system(size: 11))
                                    .foregroundColor(Theme.dim.opacity(0.65))
                                    .lineSpacing(2)
                            }
                        }

                        section("字幕") {
                            Button {
                                showSubtitleLib = true
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "text.bubble.fill")
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundColor(Theme.gold)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text("字幕库 · 管理 / 指定 / 调时间轴")
                                            .font(.system(size: 14, weight: .semibold))
                                            .foregroundColor(Theme.text)
                                        Text(subLib.statusText)
                                            .font(.system(size: 11.5))
                                            .foregroundColor(Theme.dim.opacity(0.8))
                                            .lineLimit(2)
                                    }
                                    Spacer(minLength: 6)
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundColor(Theme.dim.opacity(0.6))
                                }
                            }
                            .buttonStyle(.plain)

                            Divider().background(Color.white.opacity(0.08))

                            VStack(alignment: .leading, spacing: 8) {
                                Text("字幕都收在这儿：点上面那行进去，可以一次导入好几个 .srt / .ass（GBK / Big5 会自动转成正常中文），认不出片名的可以手动指定给某一部片，轴偏了的可以存一个默认偏移，以后开播自动对上。")
                                Text("播放时点右上角字幕按钮，也能当场选文件，选完自动进库。")
                            }
                            .font(.system(size: 13))
                            .foregroundColor(Theme.dim)
                            .lineSpacing(3)

                            Divider().background(Color.white.opacity(0.08))

                            Toggle(isOn: Binding(
                                get: { Defaults.skipExternalWhenEmbedded },
                                set: { v in Defaults.skipExternalWhenEmbedded = v }
                            )) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("片子里自带中文字幕：不自动挂外挂字幕")
                                        .font(.system(size: 14))
                                        .foregroundColor(Theme.text)
                                    Text("默认开。日本区、欧美区、115 库都按这条走：开播先看片子里有没有中文（内嵌）字幕轨，有就用它自己那条，不再挂外挂 .srt / .ass 文件，也不会两层字幕叠在一起。片子里没有中文的照旧自动匹配。你自己在面板里导入或搜出来的字幕不受这条影响。")
                                        .font(.system(size: 11.5))
                                        .foregroundColor(Theme.dim.opacity(0.75))
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .tint(Theme.gold)
                        }

                        section("播放") {
                            HStack {
                                Text("默认倍速")
                                    .font(.system(size: 14))
                                    .foregroundColor(Theme.text)
                                Spacer()
                                Text(Defaults.preferredSpeed == 1 ? "正常" : "\(Defaults.preferredSpeed)x")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundColor(Theme.gold)
                            }
                            Text("播放页里随时能改倍速，改了会记住。")
                                .font(.system(size: 12))
                                .foregroundColor(Theme.dim.opacity(0.75))
                                .padding(.top, 2)
                            Text("手势：左半边上下滑调亮度，右半边上下滑调音量，中间横滑拖进度，滑的时候屏幕中间会弹数值。")
                                .font(.system(size: 12))
                                .foregroundColor(Theme.dim.opacity(0.75))
                                .padding(.top, 2)
                        }
                        section("播放内核") {
                            Text("这几项直接改 libmpv 内核，不用再动代码。字幕字号、缩放算法当场生效；硬解、缓存、渲染后端属于内核创建时的参数，要等下一次起播（内核重建）才吃到——正在播的那部片关掉重开一次就成。")
                                .font(.system(size: 12))
                                .foregroundColor(Theme.dim.opacity(0.8))
                                .fixedSize(horizontal: false, vertical: true)

                            Toggle(isOn: Binding(
                                get: { lineOn },
                                set: { v in
                                    lineOn = v
                                    NVPlayLine.enabled = v
                                    if v { HLSRelay.shared.warmUp() }
                                }
                            )) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("夜匣专线")
                                        .font(.system(size: 14))
                                        .foregroundColor(Theme.text)
                                    Text("默认关。打开后所有专区的片都先收进一条本机线路（127.0.0.1）再交给内核：开播前先把这部片的几条源各探一遍、选最快的锁定；播放中途某条源断了，就在同一个分片位置换下一条接着取，地址不变，所以不会黑屏、不会退回换源提示、进度也不丢。这版先留开关，没把握就先别开——关着就是原来那套，各路各走。")
                                        .font(.system(size: 11.5))
                                        .foregroundColor(Theme.dim.opacity(0.75))
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .tint(Theme.gold)

                            Divider().overlay(Theme.cardHi)

                            Toggle(isOn: Binding(
                                get: { kernelHW },
                                set: { v in kernelHW = v; KernelSettings.hardwareDecoding = v }
                            )) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("硬解（VideoToolbox）")
                                        .font(.system(size: 14))
                                        .foregroundColor(Theme.text)
                                    Text("默认开。h264 / hevc / prores 交给 A10X 的硬解单元，4K 靠它才顶得住。关了就走纯软解：画质党偶尔这么用，代价是 4K 基本跟不上，会一直掉帧。")
                                        .font(.system(size: 11.5))
                                        .foregroundColor(Theme.dim.opacity(0.75))
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .tint(Theme.gold)

                            Divider().overlay(Theme.cardHi)

                            VStack(alignment: .leading, spacing: 8) {
                                Text("缓存")
                                    .font(.system(size: 14))
                                    .foregroundColor(Theme.text)
                                WrapChips(items: KernelSettings.CacheLevel.allCases.map { ("\($0.rawValue)", $0.title) },
                                          selected: "\(kernelCache.rawValue)") { key in
                                    guard let raw = Int(key),
                                          let v = KernelSettings.CacheLevel(rawValue: raw) else { return }
                                    kernelCache = v
                                    KernelSettings.cacheLevel = v
                                }
                                Text(kernelCache.detail)
                                    .font(.system(size: 11.5))
                                    .foregroundColor(Theme.dim.opacity(0.75))
                                    .fixedSize(horizontal: false, vertical: true)
                                Text("4K 原档起播会自动按「省内存」档走：内存先留给解码，拖进度多等一会儿，但不容易被系统收掉。")
                                    .font(.system(size: 11))
                                    .foregroundColor(Theme.dim.opacity(0.55))
                                    .fixedSize(horizontal: false, vertical: true)
                            }

                            Divider().overlay(Theme.cardHi)

                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text("字幕字号")
                                        .font(.system(size: 14))
                                        .foregroundColor(Theme.text)
                                    Spacer()
                                    Text("\(kernelSubFont)")
                                        .font(.system(size: 14, weight: .semibold).monospacedDigit())
                                        .foregroundColor(Theme.gold)
                                }
                                Slider(value: Binding(
                                    get: { Double(kernelSubFont) },
                                    set: { v in
                                        let n = Int(v.rounded())
                                        kernelSubFont = n
                                        KernelSettings.subFontSize = n
                                    }
                                ), in: 28...64, step: 1)
                                .tint(Theme.gold)
                                Text("每次起播的默认字号（42 是默认值）。正在播的片想临时调，播放页点右上角设置 → 字幕 → 字号，那个只改这一部片。")
                                    .font(.system(size: 11.5))
                                    .foregroundColor(Theme.dim.opacity(0.75))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }

                        section("播放内核 · 画质") {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("缩放算法")
                                    .font(.system(size: 14))
                                    .foregroundColor(Theme.text)
                                WrapChips(items: KernelSettings.Scaler.allCases.map { ($0.rawValue, $0.title) },
                                          selected: kernelScaler.rawValue) { key in
                                    guard let v = KernelSettings.Scaler(rawValue: key) else { return }
                                    kernelScaler = v
                                    KernelSettings.scaler = v
                                }
                                Text(kernelScaler.detail)
                                    .font(.system(size: 11.5))
                                    .foregroundColor(Theme.dim.opacity(0.75))
                                    .fixedSize(horizontal: false, vertical: true)
                            }

                            Divider().overlay(Theme.cardHi)

                            VStack(alignment: .leading, spacing: 8) {
                                Text("渲染后端")
                                    .font(.system(size: 14))
                                    .foregroundColor(Theme.text)
                                WrapChips(items: KernelSettings.RenderBackend.allCases.map { ($0.rawValue, $0.title) },
                                          selected: kernelBackend.rawValue) { key in
                                    guard let v = KernelSettings.RenderBackend(rawValue: key) else { return }
                                    kernelBackend = v
                                    KernelSettings.renderBackend = v
                                }
                                Text(kernelBackend.detail)
                                    .font(.system(size: 11.5))
                                    .foregroundColor(Theme.dim.opacity(0.75))
                                    .fixedSize(horizontal: false, vertical: true)
                            }

                            Divider().overlay(Theme.cardHi)

                            Toggle(isOn: Binding(
                                get: { CloudLibrary.autoRaiseQuality },
                                set: { v in CloudLibrary.autoRaiseQuality = v }
                            )) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("起播画质不够时，自动换更高那一档试试")
                                        .font(.system(size: 14))
                                        .foregroundColor(Theme.text)
                                    Text("默认开。片名写着 2160p、画面却只有 480 的时候，会再去问 115 要原档或更高那一档，换上去 9 秒没画面就自动退回，进度不丢。只想自己手动选画质的可以关掉——关掉后点控制条那颗「画质」照旧能换。")
                                        .font(.system(size: 11.5))
                                        .foregroundColor(Theme.dim.opacity(0.75))
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .tint(Theme.gold)

                            Button {
                                KernelSettings.resetToDefaults()
                                kernelHW = KernelSettings.hardwareDecoding
                                kernelCache = KernelSettings.cacheLevel
                                kernelSubFont = KernelSettings.subFontSize
                                kernelScaler = KernelSettings.scaler
                                kernelBackend = KernelSettings.renderBackend
                                barSize = KernelSettings.barSize
                                coverSize = KernelSettings.coverSize
                            } label: {
                                Text("全部恢复默认")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundColor(Theme.gold)
                            }
                            .buttonStyle(.plain)
                        }

                        section("进度条") {
                            Text("播放页那两条进度条的粗细：控制条收起时屏幕底部那条细的、展开后能拖的那条，两头的时长时间也跟着一起放大。这一项改完立刻生效，不用重开片。")
                                .font(.system(size: 12))
                                .foregroundColor(Theme.dim.opacity(0.8))
                                .fixedSize(horizontal: false, vertical: true)

                            WrapChips(items: KernelSettings.BarSize.allCases.map { ("\($0.rawValue)", $0.title) },
                                      selected: "\(barSize.rawValue)") { key in
                                guard let raw = Int(key),
                                      let v = KernelSettings.BarSize(rawValue: raw) else { return }
                                barSize = v
                                KernelSettings.barSize = v
                            }
                            Text(barSize.detail)
                                .font(.system(size: 11.5))
                                .foregroundColor(Theme.dim.opacity(0.75))
                                .fixedSize(horizontal: false, vertical: true)

                            Divider().overlay(Theme.cardHi)

                            Toggle(isOn: Binding(
                                get: { miniBarAutoHide },
                                set: { v in
                                    miniBarAutoHide = v
                                    KernelSettings.miniBarAutoHide = v
                                }
                            )) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("全屏时底部进度条自动消失")
                                        .font(.system(size: 14))
                                        .foregroundColor(Theme.text)
                                    Text("默认开。控制条收起以后，底部那条细进度条亮几秒也淡掉，屏幕上就只剩画面；点一下画面或者从底部往上划，完整控制条立刻回来。关掉就回到以前的样子：那条细条一直挂在最下面。")
                                        .font(.system(size: 11.5))
                                        .foregroundColor(Theme.dim.opacity(0.75))
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .tint(Theme.gold)

                            Divider().overlay(Theme.cardHi)

                            Toggle(isOn: Binding(
                                get: { controlsAlwaysOn },
                                set: { v in
                                    controlsAlwaysOn = v
                                    KernelSettings.controlsAlwaysOn = v
                                }
                            )) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("控制条常显（大进度条一直挂着）")
                                        .font(.system(size: 14))
                                        .foregroundColor(Theme.text)
                                    Text("默认关。开了以后播放中那条能拖的大进度条一直露在下面，想拖就拖，不用先点一下画面把它叫出来。看片时嫌挡画面就关掉。")
                                        .font(.system(size: 11.5))
                                        .foregroundColor(Theme.dim.opacity(0.75))
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .tint(Theme.gold)

                            Divider().overlay(Theme.cardHi)

                            VStack(alignment: .leading, spacing: 4) {
                                Text("拉伸全屏：在播放页手动开")
                                    .font(.system(size: 14))
                                    .foregroundColor(Theme.text)
                                Text("控制条上那颗「拉伸全屏」按一下，画面就铺满整块屏，再按一下还原。进播放页一律是原比例，不会自己变——这是手动开关，这里没有默认值。想只裁黑边、不走型，用播放页设置面板里的「全屏铺满（裁掉黑边）」。")
                                    .font(.system(size: 11.5))
                                    .foregroundColor(Theme.dim.opacity(0.75))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }

                        section("片源版本") {
                            Text("同一部片你在网盘里存了多个版本时（原版一份、中字一份、或者 4K 和 1080 各一份），只留一条在片库里。扫描时按下面的规则挑一条当「点开就播」的那条，其余版本不会丢，详情页点「版本」就能换着播。")
                                .font(.system(size: 12.5))
                                .foregroundColor(Theme.dim.opacity(0.8))
                                .fixedSize(horizontal: false, vertical: true)

                            Toggle(isOn: Binding(
                                get: { CloudLibrary.preferDirect115 },
                                set: { v in
                                    CloudLibrary.preferDirect115 = v
                                    store.refreshCloud()
                                }
                            )) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("115 里扫出来的片：只用 115 直链播")
                                        .font(.system(size: 14))
                                        .foregroundColor(Theme.text)
                                    Text("默认开。开着的时候，Jasna / LTX 这些网盘里的片一律用你自己的登录态直连 115 取流（libmpv 硬解，点开就播），不会拿公开站的免登录地址顶替。关掉的话，没登 115 时会退到公开源，画质和片源就不一定是你要的那份了。")
                                        .font(.system(size: 11.5))
                                        .foregroundColor(Theme.dim.opacity(0.75))
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .tint(Theme.gold)

                            .tint(Theme.gold)

                            Toggle(isOn: Binding(
                                get: { CloudLibrary.preferCN },
                                set: { v in
                                    CloudLibrary.preferCN = v
                                    _ = CloudLibrary.shared.reselect(preferCN: v)
                                    store.refreshCloud()
                                    refreshCNStat()
                                }
                            )) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("同一部片有中字版时，优先播中字版")
                                        .font(.system(size: 14))
                                        .foregroundColor(Theme.text)
                                    Text("默认开。中字版怎么认：文件名里带「中字 / 中文字幕 / 简中 / 繁中 / 熟肉 / 内封字幕 / CHS / CHT」这些都算；文件名没有就看它所在的目录名。中字版和原版都在时选中字那条，画质次一档也不换——看片的时候有没有字幕，比多那点清晰度要紧。关掉就回到「画质优先」。")
                                        .font(.system(size: 11.5))
                                        .foregroundColor(Theme.dim.opacity(0.75))
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .tint(Theme.gold)

                            HStack {
                                Text("认出的中字版")
                                    .font(.system(size: 13))
                                    .foregroundColor(Theme.dim.opacity(0.85))
                                Spacer()
                                Text("\(cnStat.cn) 部")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundColor(Theme.gold)
                            }
                            HStack {
                                Text("因中字版优先换掉原版")
                                    .font(.system(size: 13))
                                    .foregroundColor(Theme.dim.opacity(0.85))
                                Spacer()
                                Text("\(cnStat.picked) 部")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundColor(Theme.gold)
                            }
                            HStack {
                                Text("存了多个版本的片")
                                    .font(.system(size: 13))
                                    .foregroundColor(Theme.dim.opacity(0.85))
                                Spacer()
                                Text("\(cnStat.multi) 部")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundColor(Theme.gold)
                            }

                            Button {
                                _ = CloudLibrary.shared.reselect()
                                store.refreshCloud()
                                refreshCNStat()
                            } label: {
                                Text("照这个规则重排一遍")
                                    .font(.system(size: 14, weight: .bold))
                                    .foregroundColor(.black)
                                    .padding(.horizontal, 18)
                                    .padding(.vertical, 10)
                                    .background(Capsule().fill(Theme.gold))
                            }
                            .buttonStyle(.plain)

                            Text("重排只动客户端里的片单，不碰你网盘里的文件，也不会删任何东西。想在库里多认出中字版，就在 115 里扫一次网盘——同一部片的中字那份会被找出来并排到前面。")
                                .font(.system(size: 11.5))
                                .foregroundColor(Theme.dim.opacity(0.65))
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        section("主屏封面") {
                            Text("主屏网格里卡片的大小。封面放大，下面那行番号和片名也跟着放大；改完关掉这一页立刻重排，不用退出 App。")
                                .font(.system(size: 12))
                                .foregroundColor(Theme.dim.opacity(0.8))
                                .fixedSize(horizontal: false, vertical: true)

                            WrapChips(items: KernelSettings.CoverSize.allCases.map { ("\($0.rawValue)", $0.title) },
                                      selected: "\(coverSize.rawValue)") { key in
                                guard let raw = Int(key),
                                      let v = KernelSettings.CoverSize(rawValue: raw) else { return }
                                coverSize = v
                                KernelSettings.coverSize = v
                            }
                            Text(coverSize.detail)
                                .font(.system(size: 11.5))
                                .foregroundColor(Theme.dim.opacity(0.75))
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        section("封面") {
                            Text("所有专区里生来没图的条目都会自动补：先取本站预先备好的官方封面（115 库那一千多部就是这条，走自己的域名，国内直连不受墙和人机校验影响），没有再按番号去不用账号的公开站抓（fourhoi / DMM 官方图床 / missav / javtiful），没番号的用标题搜。115 盘里自己扫出来的那批（站上没有海报、片商官网也认不出片名）最后从片子本身抓一帧，抓的就是这部片，不会贴错。抓到就下载进客户端，之后列表直接读本地文件，断网也能看。")
                                .font(.system(size: 12.5))
                                .foregroundColor(Theme.dim.opacity(0.8))
                                .fixedSize(horizontal: false, vertical: true)

                            HStack {
                                Text("已装封面")
                                    .font(.system(size: 14))
                                    .foregroundColor(Theme.text)
                                Spacer()
                                Text("\(coverSnap.installed) 张")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundColor(Theme.gold)
                            }

                            // 这一版取图到底成没成、败在哪，摆在这儿。
                            // 以后再出现「满屏没封面」，看这两行就能分清是网络没通、
                            // 拿回来的是网页、还是图太小被拒了，不用再靠猜。
                            HStack {
                                Text("这一轮取图")
                                    .font(.system(size: 13))
                                    .foregroundColor(Theme.dim.opacity(0.85))
                                Spacer()
                                Text("成 \(ImageDiag.shared.hitCount)，败 \(ImageDiag.shared.missCount)")
                                    .font(.system(size: 12.5))
                                    .foregroundColor(Theme.gold.opacity(0.9))
                            }
                            if !ImageDiag.shared.summary.lastFail.isEmpty {
                                Text("最近一次没取到：" + ImageDiag.shared.summary.lastFail)
                                    .font(.system(size: 11.5))
                                    .foregroundColor(Theme.dim.opacity(0.7))
                                    .lineLimit(2)
                            }

                            Divider().background(Color.white.opacity(0.08))

                            HStack {
                                Text("没官方海报的片")
                                    .font(.system(size: 13))
                                    .foregroundColor(Theme.dim.opacity(0.85))
                                Spacer()
                                Text("画品牌占位卡 \(coverSnap.frameHitCount) 张")
                                    .font(.system(size: 12.5))
                                    .foregroundColor(Theme.gold.opacity(0.9))
                            }
                            Text("站上和片商官网都没有海报的（OnlyFans / P 站流出 / 小站无人机可抓的那批），改成画一张同风格的卡：片商名 + 片名 + 日期。不再从 115 里抓帧——那条会碰你的账号，抓出来的帧糊、比例也乱。")
                                .font(.system(size: 11.5))
                                .foregroundColor(Theme.dim.opacity(0.72))
                                .fixedSize(horizontal: false, vertical: true)

                            if coverSnap.tryCount > 0 {
                                HStack {
                                    Text("这一轮查了 \(coverSnap.tryCount) 条")
                                        .font(.system(size: 12.5))
                                        .foregroundColor(Theme.dim.opacity(0.8))
                                    Spacer()
                                    Text("补到 \(coverSnap.hitCount) 张（本站 \(coverSnap.siteHitCount)）")
                                        .font(.system(size: 12.5))
                                        .foregroundColor(Theme.dim.opacity(0.8))
                                }
                            }

                            if !coverSnap.lastFail.isEmpty {
                                Text("最近一条没补成：\(coverSnap.lastFail)。半小时后会自动再试一次，也可以点下面的按钮立刻重来。")
                                    .font(.system(size: 12))
                                    .foregroundColor(Theme.dim.opacity(0.65))
                                    .fixedSize(horizontal: false, vertical: true)
                            }

                            HStack(spacing: 12) {
                                Button {
                                    CoverStore.shared.refillAll(store.items)
                                } label: {
                                    Text(coverSnap.filling
                                         ? "补图中…还排 \(coverSnap.queueCount) 条"
                                         : "补全所有缺封面")
                                        .font(.system(size: 14, weight: .bold))
                                        .foregroundColor(.black)
                                        .padding(.horizontal, 18)
                                        .padding(.vertical, 10)
                                        .background(Capsule().fill(Theme.gold))
                                }
                                .buttonStyle(.plain)

                                // 115 那批（欧美TVB 合集 / 卡卡 / LTXDA 合集）的封面是从片子里截的，
                                // 以前截到暗场、标题卡、叠化帧也照样存下来。升级到 4.353 后
                                // 旧帧已经自动作废了，这颗键是给「想立刻全部重来一遍」用的。
                                Button {
                                    CloudFrameCover.clearAll()
                                    CloudFrameQueue.shared.resetAll()
                                } label: {
                                    Text("115 封面全部重截")
                                        .font(.system(size: 14, weight: .bold))
                                        .foregroundColor(Theme.gold)
                                        .padding(.horizontal, 16)
                                        .padding(.vertical, 10)
                                        .overlay(Capsule().stroke(Theme.gold.opacity(0.45), lineWidth: 1))
                                }
                                .buttonStyle(.plain)

                                if coverSnap.hitCount > 0 {
                                    Text("这一轮补了 \(coverSnap.hitCount) 张")
                                        .font(.system(size: 13))
                                        .foregroundColor(Theme.gold)
                                }
                                Spacer(minLength: 0)
                            }

                            Text("平时不用点：新片进来自动补，每天补一次缺的，每周把已有的再抓一遍。一条条串行、每条隔 0.36 秒，一千多部大概十几分钟，退出去看片它也接着跑。")
                                .font(.system(size: 12))
                                .foregroundColor(Theme.dim.opacity(0.7))
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        section("片单") {
                            statRow("总片数", "\(store.items.count)")
                            statRow("收藏", "\(store.favorites.count)")
                            statRow("看过", "\(store.history.count)")

                            Button {
                                store.clearHistory()
                            } label: {
                                Text("清空观看记录")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundColor(.red.opacity(0.9))
                            }
                            .buttonStyle(.plain)
                            .padding(.top, 6)
                        }

                        section("安全与隐私") {
                            // 两个号（115 / MissAV）的统一防护
                            Button { showShield = true } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "lock.shield.fill")
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundColor(Theme.gold)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text("账号防护")
                                            .font(.system(size: 14, weight: .semibold))
                                            .foregroundColor(Theme.text)
                                        Text(shieldHint)
                                            .font(.system(size: 11.5))
                                            .foregroundColor(shieldBlocked ? Color.orange.opacity(0.9) : Theme.dim.opacity(0.75))
                                            .lineLimit(2)
                                    }
                                    Spacer(minLength: 6)
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundColor(Theme.dim.opacity(0.6))
                                }
                            }
                            .buttonStyle(.plain)

                            Divider().background(Color.white.opacity(0.08))

                            Toggle(isOn: Binding(
                                get: { security.pinEnabled },
                                set: { on in
                                    if on {
                                        if security.hasPIN { security.pinEnabled = true }
                                        else { showPinSheet = true }
                                    } else {
                                        security.pinEnabled = false
                                    }
                                }
                            )) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("进 App 要验证").font(.system(size: 14)).foregroundColor(Theme.text)
                                    Text("打开后，第一次进来要输口令；之后靠下面那条「口令只输一次」决定还问不问")
                                        .font(.system(size: 11.5)).foregroundColor(Theme.dim.opacity(0.75))
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .tint(Theme.gold)

                            Toggle(isOn: Binding(
                                get: { security.rememberUnlock },
                                set: { v in security.rememberUnlock = v }
                            )) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("口令只输一次")
                                        .font(.system(size: 14)).foregroundColor(Theme.text)
                                    Text("默认开。解锁过一次就把这台设备记住，重开 App、切出去拿个东西回来都不用再输。关掉就回到以前每次都要输。想立刻上锁点下面「立即锁定」。")
                                        .font(.system(size: 11.5)).foregroundColor(Theme.dim.opacity(0.75))
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .tint(Theme.gold)

                            Button { showPinSheet = true } label: {
                                HStack {
                                    Text(security.hasPIN ? "修改口令" : "设置口令")
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundColor(Theme.gold)
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundColor(Theme.dim.opacity(0.6))
                                }
                            }
                            .buttonStyle(.plain)

                            Divider().background(Color.white.opacity(0.08))

                            VStack(alignment: .leading, spacing: 8) {
                                Text("桌面图标")
                                    .font(.system(size: 14)).foregroundColor(Theme.text)
                                Text("换成不起眼的图标，别人翻你 iPad 也不容易发现。桌面上的名字是「文件」。")
                                    .font(.system(size: 11.5)).foregroundColor(Theme.dim.opacity(0.75))
                                    .lineSpacing(2)
                                HStack(spacing: 10) {
                                    iconChip("夜匣", key: "default")
                                    iconChip("文件", key: "Files")
                                    iconChip("计算器", key: "Calc")
                                    Spacer()
                                }
                            }

                            if security.canUseBiometrics {
                                Toggle(isOn: Binding(
                                    get: { security.bioEnabled },
                                    set: { security.bioEnabled = $0 }
                                )) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text("用 \(security.biometricName) 解锁")
                                            .font(.system(size: 14)).foregroundColor(Theme.text)
                                        Text("不用每次敲口令")
                                            .font(.system(size: 11.5)).foregroundColor(Theme.dim.opacity(0.75))
                                    }
                                }
                                .tint(Theme.gold)
                            }

                            VStack(alignment: .leading, spacing: 8) {
                                Text("切出去多久后回来要重新验证")
                                    .font(.system(size: 13)).foregroundColor(Theme.text.opacity(0.9))
                                HStack(spacing: 8) {
                                    ForEach(Array([(0, "立即"), (30, "30 秒"),
                                                  (60, "1 分钟"), (300, "5 分钟")].enumerated()),
                                           id: \.offset) { _, pair in
                                        Button {
                                            security.autoLockSeconds = pair.0
                                        } label: {
                                            Text(pair.1)
                                                .font(.system(size: 12.5, weight: security.autoLockSeconds == pair.0 ? .bold : .regular))
                                                .foregroundColor(security.autoLockSeconds == pair.0 ? .black : Theme.text)
                                                .padding(.horizontal, 12)
                                                .padding(.vertical, 7)
                                                .background(Capsule().fill(security.autoLockSeconds == pair.0 ? Theme.gold : Color.white.opacity(0.08)))
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }

                            Toggle(isOn: Binding(
                                get: { security.privacyBlur },
                                set: { security.privacyBlur = $0 }
                            )) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("隐私模式（封面打码）")
                                        .font(.system(size: 14)).foregroundColor(Theme.text)
                                    Text("别人扫一眼只看到模糊图，看不出是什么片")
                                        .font(.system(size: 11.5)).foregroundColor(Theme.dim.opacity(0.75))
                                }
                            }
                            .tint(Theme.gold)

                            Text("切到后台会立刻盖住画面，任务切换器里截不到内容；检测到录屏 / 投屏时画面自动隐藏。")
                                .font(.system(size: 11.5))
                                .foregroundColor(Theme.dim.opacity(0.7))
                                .lineSpacing(2)

                            Button {
                                security.lockNow()
                                dismiss()
                            } label: {
                                Text("立即锁定")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundColor(.red.opacity(0.9))
                            }
                            .buttonStyle(.plain)
                            .padding(.top, 2)
                        }

                        section("关于") {
                            statRow("夜匣客户端", appVersion)
                            statRow("站点配置", SiteConfig.badge)
                            statRow("Vixen Group 总账", VixenGroupCatalog.shared.summary)
                            statRow("解码内核", "libmpv · Metal")
                            statRow("播放手势", "亮度 · 音量 · 拖进度")
                            statRow("欧美区封面", coverBorrowText)
                            statRow("中文合集封面", packCoverText)
                        }

                        section("崩溃留痕") {
                            NVTraceCard()
                        }

                        section("自检") {
                            NVSelfCheckCard()
                        }

                        Color.clear.frame(height: 30)
                    }
                    .padding(.horizontal, 26)
                    .padding(.top, 18)
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                        .foregroundColor(Theme.gold)
                }
            }
            .sheet(isPresented: $showPinSheet) { pinSheet }
            .sheet(isPresented: $showShield) { AccountShieldView() }
            .sheet(isPresented: $showSubtitleLib) {
                SubtitleLibraryView()
                    .environmentObject(store)
            }
            .sheet(isPresented: $showMissAVAccount) {
                MissAVAccountView()
                    .onDisappear { msvTick += 1 }
            }
        }
        .task {
            // 封面统计两秒取一次快照。以前是实时订阅：补图时每补一张发一次变更，
            // 这一整页跟着重算，老 iPad 上就是一直发烫、点了没反应。
            // 进来先让一让（这一页首屏要算的东西最多），半秒后再开始轮询。
            try? await Task.sleep(nanoseconds: 500_000_000)
            var tick = 0
            while !Task.isCancelled {
                if tick % 2 == 0 {
                    let c = CoverStore.shared
                    let s = CoverSnapshot(installed: c.installed,
                                          tryCount: c.tryCount,
                                          hitCount: c.hitCount,
                                          siteHitCount: c.siteHitCount,
                                          frameHitCount: c.frameHitCount,
                                          lastFail: c.lastFail,
                                          filling: c.filling,
                                          queueCount: c.queueCount)
                    if s != coverSnap { coverSnap = s }
                }
                tick += 1
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        .onAppear {
            // 崩溃留痕：进来先记一笔，正常退出这一页会擦掉。
            // 如果下次启动还看到它，说明上一次是在设置页被系统收掉的（闪退）。
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "nv.diag.settingsOpen")
            // 已存账号那两行只在这里取一次，别放进 body 里反复摸钥匙串
            builtinAccountMasked = Cloud115Account.shared.masked
            // 后台那个看不见的 115 登录页：只有它没在干活时才收掉它的定时脚本。
            // 正在登录的那一轮不能冻——以前打开设置看一眼，登录反而被冻在半路，
            // 非得退出去才继续，看起来就像「必须在设置里点一下再点完成才行」。
            if Cloud115AutoLogin.shared.running {
                Cloud115AutoLogin.shared.pauseRendering = false
            } else {
                Cloud115AutoLogin.shared.pauseRendering = true
            }
            // 进来顺手看一眼：登录态要是已经不在了，这一页自己就开始登，不用你点按钮
            if !Cloud115AutoLogin.shared.ready {
                Cloud115AutoLogin.shared.kick(reason: "打开设置")
            }
            // 播放页设置面板里也有一颗同样的开关：进来先跟本机对齐
            miniBarAutoHide = KernelSettings.miniBarAutoHide
            refreshCNStat()
            coverBorrowText = store.coverBorrowSummary
            packCoverText = store.packCoverSummary
        }
        .onDisappear {
            UserDefaults.standard.removeObject(forKey: "nv.diag.settingsOpen")
            Cloud115AutoLogin.shared.pauseRendering = false
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - 伪装图标

    private func iconChip(_ title: String, key: String) -> some View {
        let on = (iconMode == key)
        return Button {
            applyIcon(key)
        } label: {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(on ? .black : Theme.gold)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(
                    Capsule().fill(on ? Theme.gold : Color.clear)
                )
                .overlay(
                    Capsule().stroke(Theme.gold.opacity(on ? 0 : 0.45), lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
    }

    private func applyIcon(_ key: String) {
        guard UIApplication.shared.supportsAlternateIcons else { return }
        let target: String? = (key == "default") ? nil : key
        UIApplication.shared.setAlternateIconName(target) { err in
            DispatchQueue.main.async {
                if err == nil {
                    iconMode = key
                    UserDefaults.standard.set(key, forKey: "nv.icon.mode")
                }
            }
        }
    }

    // MARK: - 设口令

    private var pinSheet: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                VStack(alignment: .leading, spacing: 16) {
                    Text("设一个只有你知道的口令，至少 4 位。")
                        .font(.system(size: 13)).foregroundColor(Theme.dim)

                    SecureField("新口令", text: $newPin)
                        .textFieldStyle(.plain)
                        .font(.system(size: 16, design: .monospaced))
                        .foregroundColor(Theme.text)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 12)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.07)))

                    if let m = pinMsg {
                        Text(m).font(.system(size: 12.5)).foregroundColor(.red.opacity(0.85))
                    }

                    Button {
                        let code = newPin.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard code.count >= 4 else { pinMsg = "太短了，至少 4 位"; return }
                        // 算哈希要十几万轮，别把设置页卡住
                        DispatchQueue.global(qos: .userInitiated).async {
                            let ok = VaultSecurity.shared.setPIN(code)
                            DispatchQueue.main.async {
                                if ok {
                                    security.pinEnabled = true
                                    newPin = ""
                                    pinMsg = nil
                                    showPinSheet = false
                                } else {
                                    pinMsg = "没设上，换个口令再试"
                                }
                            }
                        }
                    } label: {
                        Text("保存口令")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundColor(.black)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(RoundedRectangle(cornerRadius: 12).fill(Theme.gold))
                    }
                    .buttonStyle(.plain)

                    if security.hasPIN {
                        Button {
                            security.clearPIN()
                            showPinSheet = false
                        } label: {
                            Text("清除口令（不再验证）")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(.red.opacity(0.85))
                        }
                        .buttonStyle(.plain)
                    }

                    Spacer()
                }
                .padding(22)
            }
            .navigationTitle("口令")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showPinSheet = false; newPin = ""; pinMsg = nil }
                        .foregroundColor(Theme.dim)
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func statRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).font(.system(size: 14)).foregroundColor(Theme.text)
            Spacer()
            Text(value).font(.system(size: 14, weight: .semibold)).foregroundColor(Theme.gold)
        }
    }

    /// missav 登录状态的一句话
    private var missAVStatusTitle: String {
        let a = MissAVAuth.shared
        switch a.state {
        case .loggedIn:
            if let e = a.currentEmail, !e.isEmpty { return "MissAV 已登录 \(e)" }
            return "MissAV 已登录"
        case .checking:
            return "MissAV 正在确认登录态…"
        case .failed:
            return "MissAV 登录失效，需要重登"
        case .loggedOut:
            return "MissAV 未登录"
        case .unknown:
            return "MissAV 登录态未确认"
        }
    }

    private var shieldBlocked: Bool { !shield.blockedSites.isEmpty }

    private var shieldHint: String {
        let s = shield.blockedSummary
        return s.isEmpty
            ? "115 / MissAV 两个号共用：失败退避、自动重登限次、凭据脱敏"
            : s
    }

    /// 跟着工程里的版本号走，不再写死
    private var appVersion: String {
        let info = Bundle.main.infoDictionary
        let v = info?["CFBundleShortVersionString"] as? String ?? "—"
        let b = info?["CFBundleVersion"] as? String ?? ""
        return b.isEmpty ? v : "\(v) (\(b))"
    }

    /// 115 库里中字版的三个数字，进页面和点重排后各取一次
    private func refreshCNStat() {
        let lib = CloudLibrary.shared
        let v = (cn: lib.cnTotalCount, picked: lib.cnPickedCount, multi: lib.multiVersionCount)
        if cnStat != v { cnStat = v }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.system(size: 13, weight: .bold))
                .tracking(1)
                .foregroundColor(Theme.gold.opacity(0.9))
            VStack(alignment: .leading, spacing: 12) {
                content()
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.white.opacity(0.045))
            )
        }
    }
}

/// 设置页里的「成人语言库」卡片。
/// 设置页用的封面统计快照（两秒一取，避免补图时整页跟着重算）
/// 崩溃留痕卡片。单独成一个视图，不塞进设置页主 body：
/// 主 body 里的表达式已经很长了，再往里加几层 HStack / Text，
/// 编译器就会在类型推断上打转（上一版就是这么超时的）。
private struct NVTraceCard: View {
    @State private var copied = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(NVTrace.lastLine)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(Theme.text.opacity(0.9))
                .frame(maxWidth: .infinity, alignment: .leading)
            Text("点卡片、开详情、起播各记一笔。上一回要是被系统直接收掉，这里就写着停在哪一步；复制发我就能对。")
                .font(.system(size: 11.5))
                .foregroundColor(Theme.dim.opacity(0.85))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(PlayGuard.slim ? "这一轮起播：省内存档（上次停在起播那一段）" : "这一轮起播：按你选的缓存档")
                .font(.system(size: 11))
                .foregroundColor(Theme.dim.opacity(0.6))
            HStack(spacing: 14) {
                Button {
                    UIPasteboard.general.string = NVTrace.report()
                    copied = "已复制"
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { copied = "" }
                } label: {
                    Text("复制留痕")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(Theme.gold.opacity(0.92))
                }
                .buttonStyle(.plain)
                if !copied.isEmpty {
                    Text(copied)
                        .font(.system(size: 11))
                        .foregroundColor(Theme.gold.opacity(0.85))
                }
                Spacer(minLength: 0)
            }
        }
    }
}

struct CoverSnapshot: Equatable {
    var installed: Int = 0
    var tryCount: Int = 0
    var hitCount: Int = 0
    var siteHitCount: Int = 0
    var frameHitCount: Int = 0
    var lastFail: String = ""
    var filling: Bool = false
    var queueCount: Int = 0
}

/// JAV 中文字幕站（javsubtitle.com）的卡片：显示它就是日本区/ missav 的字幕加载点，
/// 一个按钮就能当场测通不通。
///
/// 为什么单开一张：这家免码、按番号直接给简/繁中文 VTT，是 missav 无码破解那批片子
/// 实际用的字幕来源。以前它藏在别处，用户看不到「字幕从哪来」，出问题也无从下手。
@MainActor
private struct JavSubtitleCard: View {
    @State private var busy = false
    @State private var result = ""
    @State private var ok: Bool?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("JAV 中文字幕站")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(Theme.gold)
                Spacer()
                if let ok {
                    Text(ok ? "通" : "这次没通")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(ok ? Color.green.opacity(0.9) : Theme.dim)
                }
            }
            Text("免码，按番号直接查简体 / 繁体中文。日本区、missav 无码破解那批片子开播后就先来这家要字幕，拿到够准的立刻挂上，不再等第二家拖时间。\n用法：片名或番号能认出番号就行，不用配置。")
                .font(.system(size: 11.5))
                .foregroundColor(Theme.dim.opacity(0.75))
                .fixedSize(horizontal: false, vertical: true)

            Text("站点：\(JavSubtitleSource.host)")
                .font(.system(size: 11))
                .foregroundColor(Theme.dim.opacity(0.6))

            HStack(spacing: 10) {
                Button {
                    Task { await run() }
                } label: {
                    Text(busy ? "正在测…" : "测一下（拿 SSIS-001 试）")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(Theme.gold)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Capsule().stroke(Theme.gold.opacity(0.7), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(busy)
            }

            if !result.isEmpty {
                Text(result)
                    .font(.system(size: 11.5))
                    .foregroundColor(Theme.text.opacity(0.9))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.white.opacity(0.045))
        )
    }

    private func run() async {
        busy = true
        result = ""
        let p = await JavSubtitleSource.probe()
        ok = p.ok
        result = p.note
        busy = false
    }
}

/// 中文字幕站（javzimu）的设置卡片：开关 + 站点地址 + 连通性自测。
///
/// 这一层是日本区、欧美区、115 片库三处共用的中文字幕入口：日本区和 115 按番号查，
/// 欧美区按片名查。站上的图片验证码在客户端里自动过，用户不用管。
@MainActor
private struct JavZimaSubtitleCard: View {
    @State private var on = JavZimaSubtitle.enabled
    @State private var host = JavZimaSubtitle.host
    @State private var busy = false
    @State private var result = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("中文字幕站")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(Theme.gold)
                Spacer()
            }
            Text("日本区、115 片库按番号查，欧美区按片名查。查到的字幕先过严格自检（中文占比、时长吻合、时间轴不乱、不重复），再跟 JAV 字幕站给的那一份对一下是不是同一部——对得上就直接挂，不用你点。\n只挂中文字幕：日文原版、英文字幕一律不要，哪怕站上只有那一条也不挂。")
                .font(.system(size: 11.5))
                .foregroundColor(Theme.dim.opacity(0.75))
                .fixedSize(horizontal: false, vertical: true)

            Toggle(isOn: Binding(get: { on }, set: { v in
                on = v
                JavZimaSubtitle.enabled = v
            })) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("用中文字幕站当第一字幕源")
                        .font(.system(size: 14))
                        .foregroundColor(Theme.text)
                    Text("默认开。关掉就只走 JAV 字幕站 / 通用库。")
                        .font(.system(size: 11.5))
                        .foregroundColor(Theme.dim.opacity(0.75))
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("站点地址")
                    .font(.system(size: 12))
                    .foregroundColor(Theme.dim)
                TextField("https://javzimu.com", text: $host)
                    .font(.system(size: 13))
                    .foregroundColor(Theme.text)
                    .autocorrectionDisabled(true)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.07)))
            }

            HStack(spacing: 10) {
                Button {
                    save()
                    Task { await probe() }
                } label: {
                    Text(busy ? "正在测…" : "存下并测一下")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(Theme.gold)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Capsule().stroke(Theme.gold.opacity(0.7), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(busy)

                Button {
                    save()
                    result = "已存下。开播时会自动用。"
                } label: {
                    Text("只保存")
                        .font(.system(size: 12))
                        .foregroundColor(Theme.dim)
                }
                .buttonStyle(.plain)
            }

            if !result.isEmpty {
                Text(result)
                    .font(.system(size: 11.5))
                    .foregroundColor(Theme.text.opacity(0.9))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.white.opacity(0.045))
        )
        .onAppear {
            on = JavZimaSubtitle.enabled
            host = JavZimaSubtitle.host
        }
    }

    private func save() {
        JavZimaSubtitle.enabled = on
        JavZimaSubtitle.host = host
        host = JavZimaSubtitle.host
    }

    /// 拿一个真实番号去搜一趟：能拿到中文就当通路了。
    /// 搜不到也会说清卡在哪一步——是站点打不开、验证码没过、还是站里根本没这部。
    private func probe() async {
        busy = true
        result = "正在打开站点…"
        let hits = await JavZimaSubtitle.candidates(code: "SSIS-001", name: "SSIS-001",
                                                    duration: 0, budget: 30) { step in
            Task { @MainActor in result = step }
        }
        let note = JavZimaSubtitle.lastNote
        if hits.isEmpty {
            result = "没拿到字幕。\(note)。站点地址换了在这里改；站上要是加了别的人机校验，重启 App 再试一次。"
        } else {
            let best = hits.first
            let cues = best.map { SubtitleParsing.cueCount($0.text) } ?? 0
            result = "通了。\(note)。示例结果 \(cues) 条字幕。"
        }
        busy = false
    }
}






/// 站点配置卡片。
///
/// 「能写死的都写进客户端」这条的落点：外部站点的地址、备用后缀、分类名、兜底顺序
/// 全收进一份表（`SiteConfig`），内置一份默认值跟着客户端走，
/// 粘一行 `键 = 值` 就覆盖，改完立刻生效 —— 不用等新版本、不用重装。
///
/// 「检测各站连通」只回答「这个域名还活着吗」，不假装能修好解析规则：
/// 站点把页面结构改了（正则对不上），那还是得改代码。这一条在界面上写清楚，
/// 免得以后看到红点以为点一下就自动修好了。
@MainActor
private struct SiteConfigCard: View {

    @State private var text = ""
    @State private var note = ""
    @State private var noteOK = true
    @State private var probing = false
    @State private var results: [SiteConfig.ProbeResult] = []
    @State private var copiedNote = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Circle()
                    .fill(Theme.gold)
                    .frame(width: 6, height: 6)
                Text("配置版本 \(SiteConfig.badge)")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundColor(Theme.dim.opacity(0.9))
                Spacer()
            }

            Text("站换域名、改分类名、想调兜底顺序，都不用等新版本：先复制当前配置，改完贴回下面这个框，点保存立刻生效。\n能改的是地址和顺序这类死数据；站点改了页面结构（解析规则对不上），那种还得改代码。")
                .font(.system(size: 11.5))
                .foregroundColor(Theme.dim.opacity(0.75))
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)

            TextField("一行一条：xxxclub.hosts = https://xxxclub.to",
                      text: $text, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundColor(Theme.text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)
                .lineLimit(5...16)
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.07)))

            HStack(spacing: 10) {
                Button {
                    applyText()
                } label: {
                    Text("保存并生效")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(.black)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(Theme.gold))
                }
                .buttonStyle(.plain)

                Button {
                    guard !probing else { return }
                    Task { await runProbe() }
                } label: {
                    Text(probing ? "检测中…" : "检测各站连通")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(probing ? Theme.dim : Theme.gold)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Capsule().stroke(Theme.gold.opacity(probing ? 0.25 : 0.55),
                                                     lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(probing)

                Spacer()
            }

            HStack(spacing: 16) {
                smallButton("取出当前配置") { text = SiteConfig.exportText() }
                smallButton("复制当前配置") {
                    copyToPasteboard(SiteConfig.exportText(), "当前配置已复制")
                }
                smallButton("恢复内置", warn: true) { resetAll() }
                Spacer()
            }

            if !copiedNote.isEmpty {
                Text(copiedNote)
                    .font(.system(size: 11.5))
                    .foregroundColor(Theme.gold)
            }

            if !note.isEmpty {
                Text(note)
                    .font(.system(size: 11.5))
                    .foregroundColor(noteOK ? Theme.gold.opacity(0.9) : Color.orange.opacity(0.9))
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !results.isEmpty {
                Divider().background(Color.white.opacity(0.08))

                HStack(spacing: 10) {
                    Text("连通检测（刚跑的这一次，不代表以后一直好）")
                        .font(.system(size: 11))
                        .foregroundColor(Theme.dim.opacity(0.7))
                    Spacer()
                    smallButton("复制检测结果") {
                        copyToPasteboard(SiteConfig.lastProbeText, "检测结果已复制")
                    }
                }

                VStack(alignment: .leading, spacing: 7) {
                    ForEach(results) { r in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 7) {
                                Circle()
                                    .fill(stateColor(r.state))
                                    .frame(width: 6, height: 6)
                                Text(r.title)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundColor(Theme.text.opacity(0.9))
                                Text(r.state)
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundColor(stateColor(r.state))
                                if r.ms > 0 {
                                    Text("\(r.ms)ms")
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundColor(Theme.dim.opacity(0.6))
                                }
                                Spacer()
                            }
                            Text(r.url + (r.detail.isEmpty ? "" : " · " + r.detail))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundColor(Theme.dim.opacity(0.55))
                                .lineLimit(1)
                        }
                    }
                }
            }
        }
    }

    // MARK: - 小件

    private func smallButton(_ title: String, warn: Bool = false,
                             _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundColor(
                    warn ? Color.orange.opacity(0.9) : Theme.gold.opacity(0.92)
                )
        }
        .buttonStyle(.plain)
    }

    private func stateColor(_ state: String) -> Color {
        switch state {
        case "通":                 return Theme.gold
        case "慢":                 return Theme.gold.opacity(0.75)
        case "被挡":               return Color.orange.opacity(0.9)
        case "不通", "超时", "站有问题": return Color.red.opacity(0.85)
        default:                   return Theme.dim.opacity(0.7)
        }
    }

    // MARK: - 动作

    private func applyText() {
        let r = SiteConfig.apply(text)
        noteOK = r.ok
        note = r.text
        if r.ok {
            // 归一化一遍：让人看到实际生效的样子（补全协议、去掉多余空格）
            text = SiteConfig.exportText()
        }
    }

    private func resetAll() {
        SiteConfig.resetAll()
        text = SiteConfig.exportText()
        results = []
        noteOK = true
        note = "已恢复内置配置（\(SiteConfig.builtinVersion)）"
    }

    private func runProbe() async {
        probing = true
        note = "正在逐个试，慢的那个决定总耗时…"
        noteOK = true
        let out = await SiteConfig.probeAll()
        results = out
        probing = false
        let bad = out.filter { !$0.ok }.count
        noteOK = (bad == 0)
        note = bad == 0
            ? "\(out.count) 个站都有回应。"
            : "\(out.count) 个站里 \(bad) 个没通，下面标红了；「被挡」那几家是站还在、只是要验证。"
    }

    private func copyToPasteboard(_ s: String, _ msg: String) {
        UIPasteboard.general.string = s
        copiedNote = msg
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
            if copiedNote == msg { copiedNote = "" }
        }
    }
}

/// 色花堂字幕区核对卡片。
///
/// 这里不是「再找一个字幕源」，是给中文字幕站（javzimu）那份字幕当第三方凭证：
/// 色花堂自译区 / 自提区是真人译制、真人提取的字幕，帖子里写着番号和附件名。
/// 站上按番号去比，比得上才允许挂，比不上就宁可不挂。
@MainActor
private struct SehuaSubtitleZoneCard: View {
    @State private var on = SehuaSubtitleZone.enabled
    @State private var selfBoard = SehuaSubtitleZone.selfBoard
    @State private var grabBoard = SehuaSubtitleZone.grabBoard
    @State private var shareBoard = SehuaSubtitleZone.shareBoard
    @State private var pages = SehuaSubtitleZone.pages
    @State private var mode = SehuaSubtitleZone.mode
    @State private var busy = false
    @State private var result = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("色花堂字幕区核对")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(Theme.gold)
                Spacer()
                Text(mode == .off ? "未启用" : "已启用")
                    .font(.system(size: 10.5))
                    .foregroundColor(Theme.dim.opacity(0.7))
            }

            Text("中文字幕站按番号搜出来的那份，站上搜索是模糊的，同一个番号下也有挂着别人的条目。这里拿色花堂的自译区 / 自提区去比：那边是真人译制、真人提取的字幕，帖子里写着番号和附件名。\n比对得上才允许挂；比不上就这一部先不挂，也不拿别的凑。\n注：色花堂的附件正文要登录才给，没登录时只能核到「帖子和附件名」这一级——这也是默认档位选「凭证」的原因。")
                .font(.system(size: 11.5))
                .foregroundColor(Theme.dim.opacity(0.75))
                .fixedSize(horizontal: false, vertical: true)

            Toggle(isOn: Binding(get: { on }, set: { v in
                on = v
                SehuaSubtitleZone.enabled = v
            })) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("挂字幕前先跟色花堂对一遍")
                        .font(.system(size: 14))
                        .foregroundColor(Theme.text)
                    Text("默认开。关掉就只走本机的错误 / 无用质检。")
                        .font(.system(size: 11.5))
                        .foregroundColor(Theme.dim.opacity(0.75))
                }
            }

            // 三档：凭证 / 文本 / 不核对
            VStack(alignment: .leading, spacing: 6) {
                Text("核对档位")
                    .font(.system(size: 12))
                    .foregroundColor(Theme.dim)
                ForEach([SehuaSubtitleZone.Mode.attest, .text, .off], id: \.rawValue) { m in
                    Button {
                        mode = m
                        SehuaSubtitleZone.mode = m
                    } label: {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: mode == m ? "largecircle.fill.circle" : "circle")
                                .font(.system(size: 13))
                                .foregroundColor(mode == m ? Theme.gold : Theme.dim.opacity(0.5))
                                .padding(.top, 1)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(m.title)
                                    .font(.system(size: 13))
                                    .foregroundColor(Theme.text)
                                Text(m.hint)
                                    .font(.system(size: 11))
                                    .foregroundColor(Theme.dim.opacity(0.7))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 0)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }

            boardField("自译字幕区", text: $selfBoard, placeholder: "forum-146-1.html")
            boardField("自提字幕区", text: $grabBoard, placeholder: "forum-145-1.html")
            boardField("字幕分享区（补充）", text: $shareBoard, placeholder: "forum-121-1.html")

            HStack(spacing: 10) {
                Text("每区翻 \(pages) 页")
                    .font(.system(size: 12))
                    .foregroundColor(Theme.dim)
                Button {
                    pages = max(1, pages - 1)
                    SehuaSubtitleZone.pages = pages
                } label: {
                    Text("－").font(.system(size: 15, weight: .bold))
                        .foregroundColor(Theme.gold)
                }
                .buttonStyle(.plain)
                Button {
                    pages = min(12, pages + 1)
                    SehuaSubtitleZone.pages = pages
                } label: {
                    Text("＋").font(.system(size: 15, weight: .bold))
                        .foregroundColor(Theme.gold)
                }
                .buttonStyle(.plain)
                Spacer()
            }

            HStack(spacing: 10) {
                Button {
                    save()
                    Task { await probe() }
                } label: {
                    Text(busy ? "正在翻…" : "存下并测一下（SSIS-001）")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(Theme.gold)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Capsule().stroke(Theme.gold.opacity(0.7), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(busy)

                Button {
                    save()
                    result = "已存下。开播时按这个档位核对。"
                } label: {
                    Text("只保存")
                        .font(.system(size: 12))
                        .foregroundColor(Theme.dim)
                }
                .buttonStyle(.plain)
            }

            if !result.isEmpty {
                Text(result)
                    .font(.system(size: 11.5))
                    .foregroundColor(Theme.text.opacity(0.9))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.white.opacity(0.045))
        )
        .onAppear {
            on = SehuaSubtitleZone.enabled
            selfBoard = SehuaSubtitleZone.selfBoard
            grabBoard = SehuaSubtitleZone.grabBoard
            shareBoard = SehuaSubtitleZone.shareBoard
            pages = SehuaSubtitleZone.pages
            mode = SehuaSubtitleZone.mode
        }
    }

    @ViewBuilder
    private func boardField(_ title: String, text: Binding<String>, placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.system(size: 12))
                .foregroundColor(Theme.dim)
            TextField(placeholder, text: text)
                .font(.system(size: 13))
                .foregroundColor(Theme.text)
                .autocorrectionDisabled(true)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                .padding(.horizontal, 10)
                .padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.07)))
        }
    }

    private func save() {
        SehuaSubtitleZone.enabled = on
        SehuaSubtitleZone.selfBoard = selfBoard
        SehuaSubtitleZone.grabBoard = grabBoard
        SehuaSubtitleZone.shareBoard = shareBoard
        SehuaSubtitleZone.pages = pages
        SehuaSubtitleZone.mode = mode
        selfBoard = SehuaSubtitleZone.selfBoard
        grabBoard = SehuaSubtitleZone.grabBoard
        shareBoard = SehuaSubtitleZone.shareBoard
    }

    private func probe() async {
        busy = true
        result = "正在翻色花堂字幕区…（第一次要过站上的人机验证，慢一点）"
        let code = "SSIS-001"
        let text = await SehuaSubtitleZone.probe(code: code)
        result = "番号 \(code)：\n" + text
        busy = false
    }
}

/// 欧美 8 大厂 · 每周自动上新 卡片。
///
/// 一条龙：磁力站按厂抓 → 115 云下载 → 下完拿文件 → 进「欧美TVB」区。
/// 站点地址做成可改的：这类站三天两头换域名，写死一次就废一次。
@MainActor
private struct StudioWeeklyCard: View {
    @ObservedObject private var weekly = StudioWeekly.shared
    @State private var on = StudioWeekly.enabled
    @State private var site = StudioWeekly.siteRaw
    @State private var days = StudioWeekly.intervalDays
    @State private var allow4K = StudioWeekly.allow4K
    @State private var allow1080 = StudioWeekly.allow1080
    @State private var maxPerRun = StudioWeekly.maxPerRun
    @State private var picked = Set(StudioWeekly.studios)
    @State private var folderName = StudioWeekly.folderName
    @State private var minMB = StudioWeekly.min4KMB
    @State private var folderMsg = ""
    @State private var busy = false
    @State private var result = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("欧美 8 大厂 · 每周自动上新")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(Theme.gold)
                Spacer()
                Text(on ? "已启用" : "未启用")
                    .font(.system(size: 10.5))
                    .foregroundColor(Theme.dim.opacity(0.7))
            }

            Text("到点自己去磁力站按厂抓新片，只挑 4K（要放宽才收 1080），丢进 115 云下载；下完自动变成 115 直链，进「欧美TVB」那一区按发行日期新→旧排。\n抓法是两段：先按厂名搜列表（按上场时间倒序）→ 站上列表页只给详情页链接，客户端进详情页取磁力；厂牌和画质先在本地筛一遍，只对要的那几条开详情页。\n触发是打开 App 时检查：距上次满 \(days) 天就真跑，没到期只去 115 看看有没有下完的。\n「欧美TVB」这一区只放这 8 家的 4K 片；离线还没下完的时候，可以在那一区顶上那颗「只收 4K」临时放宽。")
                .font(.system(size: 11.5))
                .foregroundColor(Theme.dim.opacity(0.75))
                .fixedSize(horizontal: false, vertical: true)

            Toggle(isOn: Binding(get: { on }, set: { v in
                on = v
                StudioWeekly.enabled = v
            })) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("自动检查新片")
                        .font(.system(size: 14))
                        .foregroundColor(Theme.text)
                    Text("关掉就只保留已经入库的那些片。")
                        .font(.system(size: 11.5))
                        .foregroundColor(Theme.dim.opacity(0.75))
                }
            }

            field("磁力站地址（可以写多个，逗号分隔）", text: Binding(get: { site }, set: { v in
                site = v
                StudioWeekly.siteRaw = v
            }), placeholder: "https://xxxclub.to")

            // 内置站点：写死在客户端里的那一份，输入框清空也会回落到它。
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("内置站点 \(MagnetSites.title)")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(Theme.text.opacity(0.9))
                    Text(MagnetSites.summary)
                        .font(.system(size: 11))
                        .foregroundColor(Theme.gold.opacity(0.85))
                }
                Spacer()
                Button {
                    StudioWeekly.siteRaw = ""
                    site = ""
                } label: {
                    Text("恢复内置")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(Theme.gold)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 7)
                            .stroke(Theme.gold.opacity(0.5), lineWidth: 1))
                }
                .buttonStyle(.plain)
            }
            Text("地址清空、或者写成 xxxchub 这种记错的名字，都会自动回到内置的这个。站上详情页那张封面也会跟着片子一起存下来，入库后直接显示。")
                .font(.system(size: 10.5))
                .foregroundColor(Theme.dim.opacity(0.6))
                .fixedSize(horizontal: false, vertical: true)

            Text(StudioWeekly.template.isEmpty
                 ? "这个站的搜索路径还没测过。第一次跑会自动试几种，也可以在下面点「测一下站点」。"
                 : "搜索路径：\(StudioWeekly.template)")
                .font(.system(size: 10.5))
                .foregroundColor(Theme.dim.opacity(0.6))
                .fixedSize(horizontal: false, vertical: true)

            // 画质
            Toggle(isOn: Binding(get: { allow4K }, set: { v in
                allow4K = v
                StudioWeekly.allow4K = v
            })) {
                Text("收 4K")
                    .font(.system(size: 13.5))
                    .foregroundColor(Theme.text)
            }
            Toggle(isOn: Binding(get: { allow1080 }, set: { v in
                allow1080 = v
                StudioWeekly.allow1080 = v
            })) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("没有 4K 时收 1080P")
                        .font(.system(size: 13.5))
                        .foregroundColor(Theme.text)
                    Text("默认关。开着的话会抓一批 1080 进来，但「欧美TVB」只放 4K，那批在区里看不到。")
                        .font(.system(size: 11))
                        .foregroundColor(Theme.dim.opacity(0.7))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            // 4K 的体积门槛：几百兆的种子就是 480p 挂了张 4K 的皮
            HStack(spacing: 10) {
                Text("4K 至少 \(minMB) MB")
                    .font(.system(size: 12))
                    .foregroundColor(Theme.dim)
                Button {
                    minMB = max(300, minMB - 100)
                    StudioWeekly.min4KMB = minMB
                } label: {
                    Text("－").font(.system(size: 14, weight: .bold)).foregroundColor(Theme.gold)
                }
                .buttonStyle(.plain)
                Button {
                    minMB = min(8000, minMB + 100)
                    StudioWeekly.min4KMB = minMB
                } label: {
                    Text("＋").font(.system(size: 14, weight: .bold)).foregroundColor(Theme.gold)
                }
                .buttonStyle(.plain)
                Spacer()
            }
            Text("站上经常把 480p 的种子挂在「4K / 2160p」分类下面，下载完才发现是糊的。低于这个体积的一律不当 4K 收。")
                .font(.system(size: 10.5))
                .foregroundColor(Theme.dim.opacity(0.6))
                .fixedSize(horizontal: false, vertical: true)

            // 115 存放文件夹
            field("115 里存到哪个文件夹（8 大厂新片都往这里丢）", text: Binding(get: { folderName }, set: { v in
                folderName = v
                StudioWeekly.folderName = v
            }), placeholder: StudioWeekly.defaultFolderName)
            HStack(spacing: 10) {
                Button {
                    Task {
                        busy = true
                        folderMsg = "正在 115 里找这个文件夹，没有就建一个…"
                        folderMsg = await StudioWeekly.shared.prepareFolderNow()
                        busy = false
                    }
                } label: {
                    Text(busy ? "找着…" : "建好 / 找出来")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(busy ? Theme.dim.opacity(0.6) : Theme.gold)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 7)
                            .stroke(Theme.gold.opacity(busy ? 0.3 : 0.5), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(busy || weekly.running)

                Button {
                    folderName = StudioWeekly.defaultFolderName
                    StudioWeekly.folderName = StudioWeekly.defaultFolderName
                    folderMsg = "已改回 \(StudioWeekly.defaultFolderName)，跑的时候会自动建。"
                } label: {
                    Text("用默认名")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(Theme.dim.opacity(0.9))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 7)
                            .stroke(Color.white.opacity(0.15), lineWidth: 1))
                }
                .buttonStyle(.plain)
                Spacer()
            }
            Text("留空就存到网盘根目录。填了名字、网盘里又没有，第一次跑的时候自动建一个；网盘里每部片会是一个以片名命名的子文件夹（115 云下载本来就这么建）。")
                .font(.system(size: 10.5))
                .foregroundColor(Theme.dim.opacity(0.6))
                .fixedSize(horizontal: false, vertical: true)
            if !folderMsg.isEmpty {
                Text(folderMsg)
                    .font(.system(size: 11))
                    .foregroundColor(Theme.gold.opacity(0.9))
                    .fixedSize(horizontal: false, vertical: true)
            }

            // 间隔
            HStack(spacing: 10) {
                Text("每 \(days) 天跑一次")
                    .font(.system(size: 12))
                    .foregroundColor(Theme.dim)
                Button {
                    days = max(1, days - 1)
                    StudioWeekly.intervalDays = days
                } label: {
                    Text("－").font(.system(size: 15, weight: .bold)).foregroundColor(Theme.gold)
                }
                .buttonStyle(.plain)
                Button {
                    days = min(30, days + 1)
                    StudioWeekly.intervalDays = days
                } label: {
                    Text("＋").font(.system(size: 15, weight: .bold)).foregroundColor(Theme.gold)
                }
                .buttonStyle(.plain)
                Spacer()
                Text("一次最多 \(maxPerRun) 部")
                    .font(.system(size: 11.5))
                    .foregroundColor(Theme.dim.opacity(0.7))
                Button {
                    maxPerRun = max(4, maxPerRun - 4)
                    StudioWeekly.maxPerRun = maxPerRun
                } label: {
                    Text("－").font(.system(size: 14, weight: .bold)).foregroundColor(Theme.gold)
                }
                .buttonStyle(.plain)
                Button {
                    maxPerRun = min(60, maxPerRun + 4)
                    StudioWeekly.maxPerRun = maxPerRun
                } label: {
                    Text("＋").font(.system(size: 14, weight: .bold)).foregroundColor(Theme.gold)
                }
                .buttonStyle(.plain)
            }

            // 8 大厂
            Text("抓哪几家（跟「欧美TVB」那排厂商筛选同一份；这 8 个名字就是站上的搜索词）")
                .font(.system(size: 12))
                .foregroundColor(Theme.dim)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    ForEach(VideoItem.studios, id: \.self) { name in
                        FilterChip(title: name, selected: picked.contains(name)) {
                            if picked.contains(name) {
                                if picked.count > 1 { picked.remove(name) }
                            } else {
                                picked.insert(name)
                            }
                            StudioWeekly.studios = VideoItem.studios.filter { picked.contains($0) }
                        }
                    }
                }
            }

            Divider().background(Color.white.opacity(0.08))

            Text(weekly.overview)
                .font(.system(size: 11.5))
                .foregroundColor(Theme.text.opacity(0.85))
                .fixedSize(horizontal: false, vertical: true)

            if weekly.running, !weekly.phase.isEmpty {
                Text(weekly.phase)
                    .font(.system(size: 11.5))
                    .foregroundColor(Theme.gold.opacity(0.9))
            }
            if !weekly.lastNote.isEmpty {
                Text(weekly.lastNote)
                    .font(.system(size: 11.5))
                    .foregroundColor(Theme.dim)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                Button {
                    Task {
                        busy = true
                        result = "正在打开站点试搜索路径，会真的进详情页取一条磁力验证…（第一次要过站上的人机验证，慢一点）"
                        result = await StudioWeekly.shared.probeSite()
                        busy = false
                    }
                } label: {
                    Text(busy ? "测着…" : "测一下站点")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(busy ? Theme.dim.opacity(0.6) : Theme.gold)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Capsule().stroke(Theme.gold.opacity(busy ? 0.3 : 0.6), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(busy || weekly.running)

                Button {
                    Task {
                        result = "开始跑：抓片 → 提交 115 云下载。这一步要几分钟，进度看上面那行。"
                        await StudioWeekly.shared.runNow()
                        result = "跑完了。\(StudioWeekly.shared.lastNote)"
                    }
                } label: {
                    Text(weekly.running ? "跑着…" : "现在就跑一次")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(weekly.running ? Theme.dim.opacity(0.6) : Theme.text)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(weekly.running || busy)

                Button {
                    Task {
                        busy = true
                        result = "正在把已入库那批 115 文件 id 重新解析一遍…（每一条都要问 115，慢一点）"
                        result = await StudioWeekly.shared.repairLibrary()
                        busy = false
                    }
                } label: {
                    Text(busy ? "修着…" : "修复已入库")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(busy ? Theme.dim.opacity(0.6) : Theme.text)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(busy || weekly.running)

                Button {
                    Task {
                        busy = true
                        result = "正在网盘里按片名找已入库的片，挪进那个文件夹…（一部一部来，慢一点）"
                        result = await StudioWeekly.shared.tidyLibrary(max: 40)
                        busy = false
                    }
                } label: {
                    Text(busy ? "挪着…" : "老片也挪进去")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(busy ? Theme.dim.opacity(0.6) : Theme.text)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(busy || weekly.running)

                Button {
                    Task {
                        busy = true
                        result = "正在把那个文件夹清成只剩视频：子文件夹里的视频挪出来，说明 txt / 样图删掉…"
                        result = await StudioWeekly.shared.tidyVideoOnly(maxFolders: 10)
                        busy = false
                    }
                } label: {
                    Text(busy ? "清着…" : "只留视频")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(busy ? Theme.dim.opacity(0.6) : Theme.text)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(busy || weekly.running)

                Button {
                    Task {
                        busy = true
                        result = "正在网盘里找散在外面的 8 大厂片，收回合集…（根目录、子文件夹、按厂名搜三轮）"
                        result = await StudioWeekly.shared.gatherStrays(max: 30)
                        busy = false
                    }
                } label: {
                    Text(busy ? "收着…" : "散片收进合集")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(busy ? Theme.dim.opacity(0.6) : Theme.gold)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Capsule().stroke(Theme.gold.opacity(busy ? 0.3 : 0.6), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(busy || weekly.running)

                Button {
                    Task {
                        busy = true
                        result = await StudioWeekly.shared.diagnoseSaveFolder()
                        busy = false
                    }
                } label: {
                    Text(busy ? "看着…" : "对一下合集")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(busy ? Theme.dim.opacity(0.6) : Theme.text)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(busy || weekly.running)

                Button {
                    Task {
                        busy = true
                        result = "正在拿 115 报的真实分辨率核一遍，一次核 10 条…"
                        result = await StudioWeekly.shared.verifyQuality(max: 10)
                        busy = false
                    }
                } label: {
                    Text(busy ? "核着…" : "核一遍画质")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(busy ? Theme.dim.opacity(0.6) : Theme.text)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(busy || weekly.running)

                Button {
                    Task {
                        busy = true
                        result = "正在回站上按片名找封面，一次补 8 张…（每次开一个详情页，慢一点）"
                        result = await StudioWeekly.shared.backfillCovers(max: 8)
                        busy = false
                    }
                } label: {
                    Text(busy ? "补着…" : "补封面")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(busy ? Theme.dim.opacity(0.6) : Theme.text)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(busy || weekly.running)
            }

            if !result.isEmpty {
                Text(result)
                    .font(.system(size: 11.5))
                    .foregroundColor(Theme.text.opacity(0.9))
                    .fixedSize(horizontal: false, vertical: true)
            }

            // 哪几条还没解析出真文件 id：写出来，别让人对着「入库 8 部」猜是哪部播不了
            let pending = Array(weekly.records.filter {
                !$0.note.isEmpty && ($0.status == 1 || $0.status == 2)
            }.suffix(3))
            if !pending.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(pending) { r in
                        Text("· \(r.title.prefix(34))：\(r.note)")
                            .font(.system(size: 10.5))
                            .foregroundColor(Theme.dim)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            if weekly.records.contains(where: { $0.status == -1 }) {
                Button {
                    StudioWeekly.shared.dropFailed()
                } label: {
                    Text("清掉失败的记录")
                        .font(.system(size: 11.5))
                        .foregroundColor(Theme.dim.opacity(0.8))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.white.opacity(0.045))
        )
        .onAppear {
            on = StudioWeekly.enabled
            site = StudioWeekly.siteRaw
            days = StudioWeekly.intervalDays
            allow4K = StudioWeekly.allow4K
            allow1080 = StudioWeekly.allow1080
            maxPerRun = StudioWeekly.maxPerRun
            picked = Set(StudioWeekly.studios)
            folderName = StudioWeekly.folderName
            minMB = StudioWeekly.min4KMB
        }
    }

    @ViewBuilder
    private func field(_ title: String, text: Binding<String>, placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.system(size: 12))
                .foregroundColor(Theme.dim)
            TextField(placeholder, text: text)
                .font(.system(size: 13))
                .foregroundColor(Theme.text)
                .autocorrectionDisabled(true)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                .padding(.horizontal, 10)
                .padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.07)))
        }
    }
}

/// 115 保管端卡片。
///
/// 解决的问题很具体：115 一个账号同时只认一份登录票，iPad 扫了码，安卓再扫就把 iPad 挤掉，
/// 反过来也一样。打开这一层之后，票只在 iPad 上刷新，安卓向它要，两边都不用再各扫一次，
/// 以后加设备也不用。
///
/// 这一页只做四件事：开 / 关、把地址和口令交给人、看它活没活、看谁来过。
@MainActor
private struct Cloud115BridgeCard: View {

    @ObservedObject private var bridge = Cloud115Bridge.shared

    @State private var on   = Cloud115Bridge.shared.enabled
    @State private var keep = Cloud115Bridge.shared.screenAlwaysOn
    @State private var token = Cloud115Bridge.shared.token
    @State private var copied = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {

            HStack(spacing: 8) {
                Circle()
                    .fill(bridge.running ? Theme.gold : Color.orange.opacity(0.85))
                    .frame(width: 7, height: 7)
                Text(bridge.running ? "保管端在跑 · 局域网里能连" : "保管端没开")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Theme.text)
                Spacer(minLength: 0)
            }

            Text("iPad 扫一次码，之后就由它保管 115 的登录票；安卓（以及以后任何设备）不再自己登录，只向它要票。这样两个端能同时用，不会互相把对方挤下线。片子本身还是从 115 直连拉，不经过 iPad，占用只有几 KB。")
                .font(.system(size: 11.5))
                .foregroundColor(Theme.dim.opacity(0.8))
                .fixedSize(horizontal: false, vertical: true)

            Toggle(isOn: Binding(
                get: { on },
                set: { v in
                    on = v
                    bridge.enabled = v
                    if v { token = bridge.token }
                }
            )) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("打开保管端")
                        .font(.system(size: 14))
                        .foregroundColor(Theme.text)
                    Text("第一次打开时系统会问「是否允许夜匣访问本地网络」，选允许。iPad 和安卓要在同一个 Wi-Fi 下。")
                        .font(.system(size: 11.5))
                        .foregroundColor(Theme.dim.opacity(0.7))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Divider().background(Color.white.opacity(0.08))

            // 地址 + 口令：安卓那边就填这两样
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Text("地址")
                        .font(.system(size: 12))
                        .foregroundColor(Theme.dim)
                    Text(bridge.address)
                        .font(.system(size: 14, weight: .semibold, design: .monospaced))
                        .foregroundColor(Theme.text)
                    Spacer(minLength: 0)
                    Button {
                        UIPasteboard.general.string = bridge.address
                        flash("地址")
                    } label: {
                        Text(copied == "地址" ? "已复制" : "复制")
                            .font(.system(size: 11.5, weight: .bold))
                            .foregroundColor(Theme.gold)
                    }
                    .buttonStyle(.plain)
                }

                HStack(spacing: 10) {
                    Text("口令")
                        .font(.system(size: 12))
                        .foregroundColor(Theme.dim)
                    Text(token)
                        .font(.system(size: 14, weight: .semibold, design: .monospaced))
                        .foregroundColor(Theme.gold)
                        .tracking(2)
                    Spacer(minLength: 0)
                    Button {
                        UIPasteboard.general.string = token
                        flash("口令")
                    } label: {
                        Text(copied == "口令" ? "已复制" : "复制")
                            .font(.system(size: 11.5, weight: .bold))
                            .foregroundColor(Theme.gold)
                    }
                    .buttonStyle(.plain)
                }

                HStack(spacing: 10) {
                    Button {
                        token = bridge.rollToken()
                        UIPasteboard.general.string = token
                        flash("口令")
                    } label: {
                        Text("换一个口令")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(Theme.gold)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Capsule().stroke(Theme.gold.opacity(0.7), lineWidth: 1))
                    }
                    .buttonStyle(.plain)

                    Text("换完安卓那边要重填")
                        .font(.system(size: 11))
                        .foregroundColor(Theme.dim.opacity(0.6))
                    Spacer(minLength: 0)
                }
            }

            Divider().background(Color.white.opacity(0.08))

            Toggle(isOn: Binding(
                get: { keep },
                set: { v in
                    keep = v
                    bridge.screenAlwaysOn = v
                }
            )) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("屏幕常亮")
                        .font(.system(size: 14))
                        .foregroundColor(Theme.text)
                    Text("默认关。关着也能一直跑：这一版用后台音频保活，屏幕可以熄灭，锁屏后照样能连。开着的话屏幕一直亮着，更直观，但长时间亮屏对老电池不太好。")
                        .font(.system(size: 11.5))
                        .foregroundColor(Theme.dim.opacity(0.7))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if !bridge.note.isEmpty {
                Text(bridge.note)
                    .font(.system(size: 11.5))
                    .foregroundColor(Theme.dim.opacity(0.8))
            }

            HStack(spacing: 10) {
                Text("已服务 \(bridge.served) 次")
                    .font(.system(size: 11.5))
                    .foregroundColor(Theme.dim.opacity(0.75))
                if !bridge.lastClient.isEmpty, let at = bridge.lastAt {
                    Text("· 最近 \(Self.timeText(at)) 来自 \(bridge.lastClient)")
                        .font(.system(size: 11.5))
                        .foregroundColor(Theme.dim.opacity(0.6))
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }

            Text("提醒两件事：① iPad 别在后台把它划掉，划掉以后安卓就连不上了，重开一次 App 即可；② 系统更新重启之后要手动再打开一次夜匣。")
                .font(.system(size: 11))
                .foregroundColor(Theme.dim.opacity(0.55))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func flash(_ what: String) {
        copied = what
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if copied == what { copied = "" }
        }
    }

    private static func timeText(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: d)
    }
}

/// 115 借票卡片（这台当客户端）。
///
/// 跟上面那张「保管端」是一对：那台把票借出去，这台来借。
/// 解决的就是「第二台 iPad 也想用夜匣，但自己登一次会把第一台挤下线」。
@MainActor
struct Cloud115BorrowCard: View {

    @ObservedObject private var borrow = Cloud115Borrower.shared

    @State private var on = Cloud115Borrower.shared.isOn
    @State private var addr = ""
    @State private var token = ""
    @State private var testing = false
    @State private var result = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {

            HStack(spacing: 8) {
                Circle()
                    .fill(borrow.ok ? Theme.gold : Color.orange.opacity(0.85))
                    .frame(width: 7, height: 7)
                Text(borrow.statusText)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Theme.text)
                Spacer(minLength: 0)
            }

            Text("这台当「客户端」：不登录、不扫码，票从另一台开着「115 保管端」的 iPad 借。加第二台、第三台设备都走这条——每台自己扫一次码，会把别人挤下线；借票就不会。片子照旧从 115 直连拉，不经过那台 iPad。")
                .font(.system(size: 11.5))
                .foregroundColor(Theme.dim.opacity(0.8))
                .fixedSize(horizontal: false, vertical: true)

            Toggle(isOn: Binding(
                get: { on },
                set: { v in
                    on = v
                    borrow.setOn(v)
                }
            )) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("这台向 iPad 借票")
                        .font(.system(size: 14))
                        .foregroundColor(Theme.text)
                    Text("要跟那台 iPad 在同一个 Wi-Fi 下。第一次填地址和口令时，系统会问「是否允许夜匣访问本地网络」，选允许。")
                        .font(.system(size: 11.5))
                        .foregroundColor(Theme.dim.opacity(0.7))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if on {
                Divider().background(Color.white.opacity(0.08))

                field("那台 iPad 的地址", text: $addr, placeholder: "192.168.1.20:11515")

                field("口令", text: $token, placeholder: "六位 · 看那台 iPad 上显示的")

                HStack(spacing: 10) {
                    Button {
                        saveAndTest()
                    } label: {
                        Text(testing ? "正在测…" : "保存并测试")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(.black)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Capsule().fill(Theme.gold))
                    }
                    .buttonStyle(.plain)
                    .disabled(testing)

                    Button {
                        borrow.discover()
                    } label: {
                        Text(borrow.discovering ? "正在找…" : "自动找")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(Theme.gold)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Capsule().stroke(Theme.gold.opacity(0.7), lineWidth: 1))
                    }
                    .buttonStyle(.plain)

                    Spacer(minLength: 0)
                }

                if !borrow.peers.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(borrow.peers) { p in
                            Button {
                                borrow.adopt(p)
                                addr = "\(p.host):\(p.port)"
                            } label: {
                                HStack(spacing: 8) {
                                    Text(p.name)
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .foregroundColor(Theme.text)
                                    Text("\(p.host):\(p.port)")
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .foregroundColor(Theme.dim)
                                    Spacer(minLength: 0)
                                    Text("用这台")
                                        .font(.system(size: 11.5, weight: .bold))
                                        .foregroundColor(Theme.gold)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.05)))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                if !result.isEmpty {
                    Text(result)
                        .font(.system(size: 11.5))
                        .foregroundColor(Theme.dim.opacity(0.85))
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !borrow.note.isEmpty {
                    Text(borrow.note)
                        .font(.system(size: 11.5))
                        .foregroundColor(Theme.dim.opacity(0.7))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Text("两条要记住：① 开了借票就别在这台上扫码 / 用账号密码登录——那会把 iPad 那张票顶掉，两台一起掉线；② 这台别同时开上面的「保管端」，一台当保管端、其余当客户端就够了。")
                .font(.system(size: 11))
                .foregroundColor(Theme.dim.opacity(0.55))
                .fixedSize(horizontal: false, vertical: true)
        }
        .onAppear {
            on = Cloud115Borrower.shared.isOn
            let h = Cloud115Borrower.shared.host
            if !h.isEmpty {
                addr = "\(h):\(Cloud115Borrower.shared.port)"
            }
            token = Cloud115Borrower.shared.token
        }
    }

    private func saveAndTest() {
        guard let (h, p) = Self.parse(addr) else {
            result = "先填那台 iPad 设置里显示的地址，形如 192.168.1.20:11515"
            return
        }
        let tk = token.trimmingCharacters(in: .whitespaces).uppercased()
        guard tk.count == 6 else {
            result = "口令是六位（看那台 iPad 上那串，去掉容易看错的 0/1）"
            return
        }
        token = tk
        addr = "\(h):\(p)"
        borrow.save(host: h, port: p, token: tk)

        testing = true
        result = "正在测…"
        Task {
            let r = await borrow.probe(host: h, port: p, token: tk)
            let good = await borrow.sync(force: true)
            await MainActor.run {
                testing = false
                result = good ? "通了 · 票已拿到，也存进本机了" : r
            }
        }
    }

    private static func parse(_ s: String) -> (String, Int)? {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return nil }
        if let i = t.lastIndex(of: ":") {
            let h = String(t[..<i]).trimmingCharacters(in: .whitespaces)
            let ps = String(t[t.index(after: i)...]).trimmingCharacters(in: .whitespaces)
            guard !h.isEmpty else { return nil }
            let p = Int(ps) ?? 11515
            return (h, (p > 0 && p < 65536) ? p : 11515)
        }
        return (t, 11515)
    }

    @ViewBuilder
    private func field(_ title: String, text: Binding<String>, placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.system(size: 12))
                .foregroundColor(Theme.dim)
            TextField(placeholder, text: text)
                .font(.system(size: 13))
                .foregroundColor(Theme.text)
                .autocorrectionDisabled(true)
                .textInputAutocapitalization(.characters)
                .padding(.horizontal, 10)
                .padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.07)))
        }
    }
}

// MARK: - 借票面板（从 115 登录页直接叫出来）

/// 115 那边没登录时,这一屏只会催你扫码 —— 可加第二台设备本来不该扫码。
/// 所以在扫码页也放一个入口,点开就是同一张卡,不用先去设置里翻。
struct Cloud115BorrowSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text("加第二台、第三台 iPad 走这里:这台不登录、不扫码,票向已经登着的那台 iPad 借。")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(Theme.dim)
                            .fixedSize(horizontal: false, vertical: true)

                        Cloud115BorrowCard()
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 16)
                }
            }
            .navigationTitle("115 借票")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("关掉") { dismiss() }
                        .foregroundColor(Theme.gold)
                }
            }
        }
    }
}
