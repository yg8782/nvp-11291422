import SwiftUI
import UIKit

@main
struct NightVaultApp: App {
    @StateObject private var store = AppStore()
    @StateObject private var security = VaultSecurity.shared
    @StateObject private var toast = ToastHub.shared
    @Environment(\.scenePhase) private var scenePhase

    /// 从「文件」App 或别的 App 点「用夜匣打开」进来的那部片。
    /// 有它就直接弹播放页，走 libmpv 内核。
    @State private var openedLocal: VideoItem?
    /// 4.339/389：安全模式那颗「直接进正常界面」按钮按过了。
    /// 只在本进程里有效；真崩了下一次还是回安全首屏。
    @State private var enterNormal = false
    /// 外部文件的安全作用域：拿到之后整个 App 生命周期都别收回，
    /// 不然播到一半文件就读不到了（尤其是「文件」里那份在 iCloud 上的）。
    @State private var externalScope: URL?

    /// 首帧壳：true = 屏幕上还只有那一层静态背景。
    /// 壳出现（onAppear）后下一拍置 false，再把真界面挂上去（4.336/386）。

    init() {
        // 闪退兜底：崩溃那一刻把信号 / 异常也写进留痕（原来只会停在最后一步，分不清是哪一种死法）
        NVTrace.installCrashCapture()
        // 「只留本地」的联网闸门先装上：这是个 URLProtocol，装晚了
        // 那些静态会话（封面、图床、115）已经建好，就漏了。
        LocalOnlyMode.bootstrap()
        // v272 把画质增强默认写成「中档」，导致每片起播就挂滤镜、全部有声无画。
        // 这一版把默认改回「关」，老机器上被写进去的 2 也一并归零，跑一次就够。
        KernelSettings.migrateEnhanceDefaultIfNeeded()
        // 冷启动第一件事：把本机那份 115 登录态读进内存，顺手把缺的备份补齐。
        // 纯本地、几十毫秒，不等网络、不等界面；
        // 这样打开客户端的那一刻就已经是登录状态，播放页 / 115 页 / 挂载页谁都不用再摸磁盘。
        // 4.335/384：115 登录态要读好几份文件（主份 + 几个备份互校），
        // 这笔磁盘 I/O 不再算进首帧预算，等第一帧出来再读。
        BootGate.shared.afterFirstFrame {
            Task { @MainActor in Cloud115Session.shared.preload() }
        }
        // 115 保管端：开了开关的话，App 一起来就得在跑（它是别的设备的取票口）。
        // 放到首帧之后再起，不抢启动那口气。
        BootGate.shared.afterFirstFrame {
            Cloud115Bridge.shared.ensureRunning()
        }
        // 115 借票（这台当客户端）：开了开关就把上次借到的那张票先塞回本机，
        // 界面立刻是登录态，然后后台跟保管端对一次拿新的。
        BootGate.shared.afterFirstFrame {
            Cloud115Borrower.shared.boot()
        }
        // 字幕库里那些「名字写着 zh、内容其实是英文」的老文件，开机挪到 en/ 去。
        // 不挪的话它们会被当成中文字幕挂上来，看着就是「字幕全是英文」。
        // 这件事要翻一遍目录，纯属维护活儿——放到后台队列去跑，别卡在启动那一下。
        DispatchQueue.global(qos: .utility).async {
            SubtitleStore.repairForeignSubtitlesIfNeeded()
        }
        // Vixen Group 官方总账：先读本机缓存（有的话立刻可用），再后台要最新那份。
        // 片区（欧美TVB / 片墙的八个系列）只认这份里核过的真实场景，
        // 所以这件事越早做完越好，但对启动不做阻塞。
        // 4.335/384：总账一就绪，主库要重算、片墙要把三千多条逐条对一遍。
        // 这条链在真机上曾经把首个场景更新顶过 10 秒（系统直接收进程 = 打开就闪退）。
        // 现在让它等首帧，而且安全模式下这一轮干脆不碰。
        if !BootGate.shared.safeMode {
            BootGate.shared.afterFirstFrame {
                Task.detached(priority: .utility) {
                    await VixenGroupCatalog.shared.loadIfNeeded()
                }
            }
        }

        // 自检黑匣子从这里就起来：它不依赖任何界面，也不碰主线程。
        // 上一轮云端拿不到任何文件，分不清「没跑自检」和「写不进去」——
        // 现在应用一起来就先写一笔，日志里也会有一行（NVPROBE ...）。
        if NVSelfCheck.autoOnLaunch {
            NSLog("NVPROBE app init · args %@", ProcessInfo.processInfo.arguments.joined(separator: " "))
            NVSelfCheckProbe.shared.start()
        }

        #if targetEnvironment(simulator)
        // 云端模拟器自检：跳过口令锁屏。
        // 全新容器第一次装，一进门就是「先设一个口令」那一屏，自检在它后面跑——
        // 卡片一张都没渲染，报告里那些「封面 0/60」「截帧 0」全是没界面时的数，
        // 等于没测。这里只在模拟器 + 带 -nvSelfCheck 时放行，真机一行都不走。
        if ProcessInfo.processInfo.arguments.contains("-nvSelfCheck") {
            VaultSecurity.shared.selfCheckUnlock()
        }
        #endif

        // 启动阶段留痕：真机上一旦「打开就点不动」，这几行能直接指出卡在哪一段
        // （App 起完 / 主屏出来 / 开始拉片单 / 片单落地 / 片墙首建）。
        NVTrace.mark("boot-app-init-done")
        // 4.329/378：上一轮要是批活把界面按死过（看门狗拉过闸，旗子落盘了），
        // 这一轮直接走轻量启动 —— 只铺已经落盘的片单，一条批活都不跑。
        // 顶栏会挂一行「轻量模式 · 恢复」，用户自己点才放开。
        HeavyGuard.settleOnLaunch()
    }

    var body: some Scene {
        WindowGroup {
            ZStack {
                Theme.bg.ignoresSafeArea()

                // 4.338/388：**第一帧就是真界面**（启动壳已删）。
                // 上一版那层壳是为了绕开「首个场景更新 10 秒预算」，但它本身
                // 引进了一个更糟的问题：壳换真界面这一步在真机上没发生，
                // 画面就永久停在「正在打开…」。宁可让第一帧轻一点，也不留这层翻不动的壳。
                ZStack {
                // 4.339/389：**安全模式先过一道极简首屏，不再直接画主界面。**
                //
                // 388 真机上是一点就退，而这一轮之前「安全模式」还是照画 RootView ——
                // 那一棵树上有十几个单例（片墙 / 磁力库 / 周更 / 115 / 封面）在属性里就建好了，
                // 熔断说好「一个数据源都不碰」，其实一个都没少。崩在哪个单例的构造里，
                // 用户就永远进不来、永远拿不到日志。
                //
                // 现在：安全模式只画这个屏（它只碰 BootGate 和 NVTrace 两个静态量），
                // 进得去、看得到上次停在哪一行、能把日志复制出来；要进正常界面自己点。
                if !security.unlocked {
                    LockScreenView()
                } else if BootGate.shared.safeMode && !enterNormal {
                    SafeBootScreen(enterNormal: $enterNormal)
                } else {
                    RootView()
                }

                // 切后台 / 录屏时盖住，任务切换器和录屏里都看不到内容
                if security.masking || security.recording {
                    PrivacyCurtain(recording: security.recording)
                        .transition(.opacity)
                }

                // 115 静默自动登录：看不见的内嵌页，登录态缺了自己补
                // 4.339/389：安全模式不挂 —— 它是 WKWebView，启动期最不该碰的就是它。
                if !BootGate.shared.safeMode || enterNormal {
                    Cloud115AutoLoginHost()
                }

                // 上一轮没走到首帧（死在启动路上）：这一轮走安全模式，顶部说清楚
                if BootGate.shared.safeMode {
                    VStack {
                        SafeBootBanner()
                        Spacer()
                    }
                    .padding(.top, 54)
                    .transition(.opacity)
                }

                if let text = toast.text {
                    VStack {
                        Spacer()
                        Text(text)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.black)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(Capsule().fill(Theme.gold))
                            .padding(.bottom, 40)
                    }
                    .transition(.opacity)
                    .allowsHitTesting(false)
                }
                }
            }
            .environmentObject(store)
            .preferredColorScheme(.dark)
            .task {
                // 自检：挂在这一层（而不是只挂主屏）——万一主屏那棵树因为别的原因没出现，
                // 自检也不会跟着一起不跑。两处都调，runTour 自己有 tourDone 闸。
                if NVSelfCheck.autoOnLaunch {
                    NSLog("NVSELFCHECK app-level task fired")
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    await NVSelfCheck.shared.runTour(store: store, reason: "启动(应用层)")
                }
            }
            .task {
                // 4.338/388：**启动壳整套删掉。**
                // 386 真机事故：屏幕上永远停在「正在打开…」——那层壳只是个临时画面，
                // 换成真界面要靠一次状态翻转；翻转在真机上没发生，就永远停在那儿。
                // 现在第一帧直接就是真界面（383 那版结构，真机上确实能挂上），
                // 「首帧太重」这件事改用「挂上之后 0.9 秒再放重活」来解决，不再靠壳垫。
                BootGate.shared.release()
                // 先让这一帧提交出去，再干启动期的杂活：
                // NVTrace/账号防护这些虽然不重，但都在主线程上，没必要跟第一帧抢。
                try? await Task.sleep(nanoseconds: 60_000_000)
                // 崩溃留痕：上一次要是没正常退到后台，说明是被系统收掉的，
                // 把「停在哪个动作」写进日志，设置页能一键复制。
                NVTrace.launchCheck()
                // 账号防护跨天清零（115 每天 3 次、JavDB / MissAV 各 6 次的自动重登额度）
                AccountShield.shared.refresh()
                // 打开客户端就该是登录状态：
                // · 登录态在本机 → 顺手静默续一次（不阻塞任何界面，也不让你看见转圈）
                // · 本机没有 → 立刻用包里那组账号自己登，不扫码、不输密码
                // 这两件事都在后台跑，不串在界面启动前面。
                // 4.335/384：安全模式下不自动登录 —— 这一轮的目标只有一个：
                // 让界面能开、能进设置、能把诊断日志导出来
                if !BootGate.shared.safeMode {
                    Cloud115AutoLogin.shared.onLaunch()
                }
                // 上次是不是在设置页被系统收掉的？查一下留痕，写进账号防护日志里，
                // 下次闪退的时候能拿这个判断到底是不是设置页的问题。
                if let t = UserDefaults.standard.object(forKey: "nv.diag.settingsOpen") as? Double {
                    UserDefaults.standard.removeObject(forKey: "nv.diag.settingsOpen")
                    let d = Date(timeIntervalSince1970: t)
                    let f = DateFormatter()
                    f.dateFormat = "MM-dd HH:mm"
                    AccountShield.shared.log("夜匣", "上次停在设置页时被系统终止（\(f.string(from: d))）", level: "warn")
                }
                // 登录态备份体检：缺哪份就从另外几份补回来（纯本地，几十毫秒）
                DispatchQueue.global(qos: .utility).async {
                    _ = Cloud115Session.shared.auditAndRepair()
                }
            }
            .task {
                // 片源站下线之后的一次性清理：那个源留在本机的账号池、会话、
                // cookie、退避计数全抹掉。幂等，没东西可清就空转一次。
                // 4.337/387：这一笔要翻目录删文件，别挂在主线程上——
                // 启动那几秒主线程一被按住，壳就换不成真界面。
                DispatchQueue.global(qos: .utility).async {
                    RetiredSourcePurge.run()
                }
            }
            .task {
                // 字幕库：十二小时以上没同步过就补一次（选了 115 字幕目录才动手）。
                // 等 20 秒再跑，别跟启动那几件登录的事抢。
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                await KakaSubtitleLibrary.shared.syncIfStale()
            }
            .task {
                // missav 那边同理：有记住的号就悄悄登一个，没会话就放着
                await MissAVAuth.shared.autoLoginOnLaunch()
            }
            .task {
                // 欧美 8 大厂周更：打开 App 时核一次，距上次满 1 天就真跑（v291 起每天看一眼）。
                // 没到期就只去 115 把没下完的那批收割一下（下完的立刻进厂区）。
                // 等 12 秒再动，别跟登录和片单抢那点网络；以前等 30 秒，急着看新片的人早退出了。
                try? await Task.sleep(nanoseconds: 12_000_000_000)
                await StudioWeekly.shared.checkIfDue()
            }
            .onChange(of: security.unlocked) { ok in
                // 开机停在锁屏上时也照样登；解锁那一刻再补一次，进主屏就已经是登录状态
                if ok { Cloud115AutoLogin.shared.onForeground() }
            }
            .onChange(of: scenePhase) { phase in
                switch phase {
                case .active:
                    // 每次回到前台补一次续期：用的次数越多，登录活得越久
                    AccountShield.shared.refresh()
                    // 借票的那台：先跟 iPad 对一次票（它那边续期了，这边要跟上），
                    // 再拿票去 115 续期
                    if Cloud115Borrower.shared.isOn {
                        Cloud115Borrower.shared.syncSoon()
                    }
                    Task { await Cloud115.shared.keepAlive() }
                    Cloud115AutoLogin.shared.onForeground()
                    // 保管端被系统收掉过的话，这一下自己起来
                    Cloud115Bridge.shared.ensureRunning()
                    // 顺手跟网盘对一遍：你刚在别处往 115 里丢进去的 LTX / Jasna 新片，
                    // 回到 App 就能在专区里看到，不用等下次冷启动
                    Task { @MainActor in
                        await CloudLibrary.shared.quickSyncIfStale()
                        if CloudLibrary.shared.lastAdded > 0 {
                            ToastHub.shared.show("115 同步到 \(CloudLibrary.shared.lastAdded) 部新片")
                        }
                        // 顺手对一遍片墙上的「本地已下载完成」：你在 115 里删掉的片，
                        // 卡片要退回「点开就下」，不能一直骗你说还在
                        await XxxClub.shared.verifyStaleDone()
                    }
                    // 周更那批磁力任务：回前台顺手看一眼下完没，下完的直接进「欧美TVB」
                    Task { await StudioWeekly.shared.harvest() }
                case .background:
                    // 这一笔落下去，下次启动就不会把「正常切后台」误报成闪退
                    NVTrace.cleanExit()
                    // 4.336/386：这一轮算「活下来了」。启动熔断只看这一笔 ——
                    // 没留下它（崩溃 / 被杀）才会让下一轮进安全模式。
                    BootGate.shared.markClean()
                    // 退出 / 切走之前把最新登录态写回本机四处。
                    // 115 在请求回包里续下来的 cookie 万一只落在内存，这一下就补进磁盘——
                    // 下次打开（哪怕进程已经被系统收掉）还是登录状态。
                    Cloud115Session.shared.persist()
                    // 走开的时候把解出来的封面先放掉：反正这会儿没人看，
                    // 留着只会让系统在后台把我们挤掉。回来滑到哪张再重新读，磁盘那份还在。
                    ImageStore.shared.trimMemory()
                default:
                    break
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willTerminateNotification)) { _ in
                // 系统真要把 App 关掉之前，再落一次盘
                Cloud115Session.shared.persist()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                // 系统喊内存紧了：把解出来的封面先放掉，别等到被系统直接收掉（那就是闪退）
                // 留一笔：下一次异常退出时，前面有没有这条「内存告警」，
                // 直接说明是内存不够被收掉，还是代码卡死。
                NVTrace.mark("memory-warning", "系统喊内存紧")
                ImageStore.shared.trimMemory()
                URLCache.shared.removeAllCachedResponses()
            }
            .animation(.easeInOut(duration: 0.15), value: security.masking)
            .animation(.easeInOut(duration: 0.15), value: security.recording)
            // 别的 App / 「文件」里点「用夜匣打开」：直接进播放页，用同一个 libmpv 内核
            .onOpenURL { url in
                openExternally(url)
            }
            .fullScreenCover(item: $openedLocal) { it in
                // 跟详情页一样走两段式：转场那一帧别让整页播放界面跟它挤在一起
                PlayerLaunch(item: it)
                    .environmentObject(store)
                    .environmentObject(security)
            }
        }
    }

    /// 「用夜匣打开」进来的视频：不复制进 App 目录（4K 一部几十 G，复制纯属白费），
    /// 直接拿这个路径播。安全作用域留着不收回，不然播到一半就读不到文件了。
    private func openExternally(_ url: URL) {
        guard url.isFileURL else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        if scoped { externalScope = url }
        guard let item = VideoItem(local: url) else {
            ToastHub.shared.show("这个文件不是能播的视频")
            return
        }
        openedLocal = item
    }
}

/// 4.339/389：**安全模式的极简首屏**。
///
/// 它故意什么单例都不碰（只读 BootGate 的一个静态量 + 一个文本文件），
/// 目的只有一个：上一轮崩了，这一轮无论如何要能进得来、能看到上次停在哪、
/// 能把日志弄出去。要进正常界面，自己点那颗按钮。
struct SafeBootScreen: View {
    @Binding var enterNormal: Bool
    @State private var copied = false
    @State private var tail = ""
    @State private var crashLine = ""

    private var versionText: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "\(v) / \(b)"
    }

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("夜匣 · 安全启动")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundColor(Theme.gold)
                    Text("上一轮没走完，这一轮只画界面：片单、片墙、115、封面一个都没加载。\n所以它一定能开 —— 也所以它里面是空的。")
                        .font(.system(size: 12))
                        .foregroundColor(Theme.dim)

                    Text("版本 \(versionText)")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(Theme.text)

                    if !crashLine.isEmpty {
                        Text("上一轮停在：\n\(crashLine)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(Theme.gold.opacity(0.9))
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.06)))
                            .textSelection(.enabled)
                    }

                    Text("日志就在这儿，不用等 App 打开：\n「文件」App → 我的 iPad → 夜匣 → 夜匣-启动留痕.txt\n崩溃栈在同目录的「夜匣-崩溃栈.txt」。")
                        .font(.system(size: 11))
                        .foregroundColor(Theme.dim)

                    if !tail.isEmpty {
                        Text(tail)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Theme.dim)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.04)))
                            .textSelection(.enabled)
                    }

                    HStack(spacing: 10) {
                        Button {
                            UIPasteboard.general.string = fullLog()
                            copied = true
                        } label: {
                            Text(copied ? "已复制" : "复制日志")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(.black)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 9)
                                .background(Capsule().fill(Theme.gold))
                        }

                        Button {
                            // 先告诉熔断「这次按正常来」，再把主界面挂上去。
                            // 崩了的话下一次启动照样回这个屏 —— 不会连累到进不来。
                            BootGate.shared.leaveSafeMode()
                            enterNormal = true
                        } label: {
                            Text("直接进正常界面")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(Theme.gold)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 9)
                                .overlay(Capsule().stroke(Theme.gold.opacity(0.6), lineWidth: 1))
                        }
                    }
                    .padding(.top, 4)
                }
                .padding(24)
            }
        }
        .task { reload() }
    }

    private func reload() {
        guard let u = NVTrace.bootTraceURL,
              let text = try? String(contentsOf: u, encoding: .utf8) else { return }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        // 上一轮那几个「crash」「最后一步」单独挑出来摆在顶上，不用用户自己翻
        crashLine = lines.last { $0.contains("crash-signal") || $0.contains("crash-exception") }
            .map(String.init) ?? ""
        tail = lines.suffix(26).joined(separator: "\n")
    }

    private func fullLog() -> String {
        var out = "夜匣 安全启动日志 · \(versionText)\n\n"
        if let u = NVTrace.bootTraceURL, let t = try? String(contentsOf: u, encoding: .utf8) {
            out += t
        }
        if let u = NVTrace.crashStackURL, let t = try? String(contentsOf: u, encoding: .utf8) {
            out += "\n\n=== 崩溃栈 ===\n" + t
        }
        return out
    }
}

/// 首帧壳：只画背景和一行字，保证「第一次画面更新」几十毫秒就完成。
///
/// 为什么要它（4.336/386）：iOS 给「首个场景更新」的预算是 **10 秒**，超了直接收进程，
/// 表现出来就是「点开闪一下回桌面」，连崩溃报告都不一定有。以前这一帧里摆的是
/// 整棵主界面 + 各种覆盖层，数据一多、机器一老就超。
/// 现在壳先上屏，真界面等下一拍再挂 —— 那时候看门狗已经不管首帧了。
struct BootShellView: View {
    @Binding var done: Bool

    var body: some View {
        ZStack {
            Theme.bg
            VStack(spacing: 9) {
                Text("夜匣")
                    .font(.system(size: 19, weight: .bold))
                    .foregroundColor(Theme.gold.opacity(0.85))
                Text("正在打开…")
                    .font(.system(size: 12))
                    .foregroundColor(Theme.dim.opacity(0.65))
            }
        }
        .ignoresSafeArea()
        .onAppear {
            // 首帧（这一层）已经画出来了，记一笔时间。
            // 注意：这里**不放行重活**，放行点在真界面挂上那一刻（BootGate.markUIUp）。
            NVTrace.markOnce("boot-shell-appear", "boot-shell-appear")
            BootGate.shared.release()
            // 再排一拍才把真界面挂上去：同一帧里既画壳又画主界面，等于白画。
            DispatchQueue.main.async { done = true }
        }
    }
}

/// 遮挡层
struct PrivacyCurtain: View {
    let recording: Bool

    var body: some View {
        ZStack {
            Theme.bg
            VStack(spacing: 14) {
                Image(systemName: recording ? "record.circle" : "lock.shield.fill")
                    .font(.system(size: 44, weight: .thin))
                    .foregroundColor(Theme.gold.opacity(0.75))

                Text(recording ? "检测到录屏 / 投屏" : "夜匣")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundColor(Theme.text)

                Text(recording ? "画面已隐藏，关掉录屏再继续" : "已锁屏")
                    .font(.system(size: 13))
                    .foregroundColor(Theme.dim)
            }
        }
        .ignoresSafeArea()
    }
}
