import Foundation
import Darwin

/// 「批活闸」：启动期那串整库批活（借封面预热 / 官图换代 / 补图排队 / 整库预热）
/// 只要把主线程按住过一次，就整串停下，而且**记住**，下一次启动干脆不进这条路。
///
/// 为什么要有它（4.329/378）：
/// 374 → 377 连着三版都在拆同一串活，每版只是把它往后推（8 秒静默期）、
/// 切小口（6ms 时间片）、拆成 7 步各让 80ms。可只要这串活还在主线程上跑，
/// A10X 上就还是老样子——界面出来了，点哪都不动。每一版都在赌「这次推迟得够了」，
/// 赌输一次用户就白装一次。
///
/// 现在不赌了：主线程只要被按住 2 秒，看门狗（独立线程）当场把闸拉下来——
/// 批活循环每一步都查这个闸，见到就立刻退出。旗子落盘，下次启动直接轻量：
/// 只铺已经落盘的片单 + 本地片，一张网络批活都不跑。
/// 顶栏会挂一行「轻量模式 · 点这里恢复」，用户自己点才重新放开。
///
/// 宁可少补几张封面，也不能点不动。
enum HeavyGuard {
    private static let key = "nv.heavy.lightmode.v1"
    private static let lock = NSLock()
    private static var _aborted = false
    /// 本进程起来多久了（跟 AppStore 那个分开，免得后台线程碰 @MainActor 的静态量）
    private static let bootAt = Date()
    static var bootAge: TimeInterval { Date().timeIntervalSince(bootAt) }

    /// 本轮进程里批活已经被掐掉
    static var aborted: Bool {
        lock.lock(); defer { lock.unlock() }
        return _aborted
    }

    /// 落盘的轻量模式：上一次被掐过 → 这一轮一条批活都不跑
    static var lightMode: Bool {
        get { UserDefaults.standard.bool(forKey: key) }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    /// 批活还准不准跑
    static var heavyAllowed: Bool { !aborted && !lightMode }

    /// 拉闸。只记第一次，别让日志被刷满。
    static func trip(_ step: String, stalled: Int) {
        lock.lock()
        let first = !_aborted
        _aborted = true
        lock.unlock()
        guard first else { return }
        lightMode = true
        NVTrace.note("heavy-abort · 批活卡住界面 \(stalled)s · 停在「\(step.isEmpty ? "启动" : step)」"
                     + " · 已停批活并切轻量模式（下次启动不再跑）")
    }

    /// 用户手动恢复（顶栏那一行点了走这里）
    static func reset() {
        lock.lock(); _aborted = false; lock.unlock()
        lightMode = false
        NVTrace.mark("heavy-resume", "用户手动恢复批活")
    }

    /// 启动时调一次：上一轮是「被掐/被杀」的话，这一轮先按轻量起
    /// —— 上次没走完正常退出流程，说明批活把这台机器按死过。
    ///
    /// 4.348/398：加一段**版本迁移**。轻量模式原来是永久落盘的，只靠用户自己点顶栏才恢复；
    /// 而它被拉下的原因（主线程逐条匹配 14416 条记录）这一版已经修掉了。
    /// 不迁移的话，升级上来的机器仍然一条批活都不跑 —— 片单永远停在旧日期，
    /// 用户看到的就是「装了新版，毛病一模一样」。所以换了版本号就作废一次。
    static func settleOnLaunch() {
        let cur = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? ""
        let seenKey = "nv.heavy.lightmode.ver"
        let seen = UserDefaults.standard.string(forKey: seenKey) ?? ""
        if seen != cur {
            if lightMode {
                lightMode = false
                NVTrace.mark("heavy-light-reset", "版本 \(cur)：清掉上一版留下的轻量模式（卡顿根因已修，重新放开批活）")
            }
            UserDefaults.standard.set(cur, forKey: seenKey)
        }
        if lightMode {
            NVTrace.mark("heavy-light-boot", "上一轮批活卡过界面，这一轮走轻量启动")
        }
    }
}

/// 起播保护：下一次起播要不要先按「省内存 + 轻量」起步。
///
/// 11-24 连着两次（17:39、17:54）都是「点播放之后整段记录断掉」，
/// 而详情页那几笔一直是好的。所以只要上次死在这一段（点播放 → 第一帧之间），
/// 下一次起播就先收着来：缓存按省内存档、封面内存先放掉、重活往后推。
/// 等真出了画面（first-frame）再解除，别一直背着这份保守。
enum PlayGuard {
    private static let key = "nv.play.slim"
    /// 「上一次进过播放页、没好好出来」的标记。
    /// 333 那次死点已经推进到 west-pick-done，而名单里只有 player-* 这几个词，
    /// 判定成「不是死在起播」，省内存档压根没开——所以这一版不再靠字面匹配。
    private static let enteredKey = "nv.play.entered"

    static var slim: Bool { UserDefaults.standard.bool(forKey: key) }

    /// 进播放页就立旗；正常退出/出画面再收旗。
    static func enterPlayer() { UserDefaults.standard.set(true, forKey: enteredKey) }
    static func leavePlayer() { UserDefaults.standard.set(false, forKey: enteredKey) }
    static var diedInPlayer: Bool { UserDefaults.standard.bool(forKey: enteredKey) }

    static func arm(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: key)
    }

    /// 「安全起播」：上次是整个进程被信号打死的（crash-signal 11 这类），
    /// 这一轮起播就别走默认那套（gpu-next + 硬解），改成最保守的组合：
    /// vo=gpu（老渲染后端）+ 软解 + 省内存缓存。
    ///
    /// 为什么这么干：起播闪退看不到堆栈，能动手的只有「换一条更保守的渲染/解码路」。
    /// 这条路要是能出画面，问题就锁在 gpu-next / VideoToolbox 那一层；
    /// 还是闪，下一条留痕会直接写着 crash-signal，我们照着那条降。
    private static let safeKey = "nv.play.safe"

    static var safe: Bool { UserDefaults.standard.bool(forKey: safeKey) }

    /// 上一次异常退出停在起播这一段吗？
    static func evaluate(lastLine line: String, crashLine: String = "") {
        let steps = ["play-tap", "play-present", "player-build", "player-body",
                     "player-veil", "player-appear", "player-alive", "mpv-surface",
                     "west-pick-start", "west-pick-done", "west-cloud-done",
                     "ui-build-start", "ui-build-done", "ui-l0", "ui-l1", "ui-l2",
                     "surface-branch", "gesture-built", "cloud-fetch-start",
                     "kernel-build-queued", "kernel-build-start", "kernel-build-done"]
        // 标记优先：进过播放页还没好好出来 = 就是死在起播这一段。
        // 字面匹配留着兜底（标记之前的老记录没有旗）。
        let inPlayer = diedInPlayer || steps.contains(where: { line.contains($0) })
        arm(inPlayer)
        // 信号打死 + 死在这一段 → 这一轮直接走安全起播
        let signalled = crashLine.contains("crash-signal") || crashLine.contains("crash-exception")
        UserDefaults.standard.set(inPlayer && signalled, forKey: safeKey)
        // 337：同一份现场也用来判断「要不要先上轻量播放页」
        NVLiteUI.evaluate(lastLine: line, crashLine: crashLine)
    }

    /// 出画面了就解除，别一直背着这份保守。
    static func armSafe(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: safeKey)
    }
}

/// 「轻量播放页」开关（337）。
///
/// 为什么要有它：310 那份 .ips 写得很清楚 —— EXC_BAD_ACCESS / KERN_PROTECTION_FAILURE
/// 落在主线程 STACK GUARD 上，线程 0 的栈从头到尾吃满 1M；
/// 栈顶那几十帧全是 Swift 运行时的类型名解析（decodeMangledType ⇄ decodeGenericArgs），
/// 底下挂着 PlayerScreen.playContent。也就是说：死点是「把这一页那一个巨大的视图类型
/// 在运行时造出来」这一下，跟取流、解码、内存、卡死都没关系。
///
/// 所以除了把树拆小（playContent 现在切成五块、各自擦成 AnyView），还要留一条保底：
/// 上一次就是死在这一段，这一轮先只挂最小的一层，让片先能看；
/// 完整控制条由用户手动升上去，升上去能撑过 8 秒才把旗收掉。
/// 撑不住 → 旗留着 → 下次进来还是轻量版，不会再出现「点一次闪一次」的死循环。
enum NVLiteUI {
    private static let key = "nv.ui.lite"

    /// 死在这一段才点亮。这些都是「播放页在造视图」的步骤，
    /// 取流那几条（cloud-fetch / west-pick / kernel-build）故意不算。
    private static let buildSteps = ["player-build", "player-body", "ui-build-start",
                                     "ui-l0", "l0-branch", "ui-build-done", "player-alive"]

    static var on: Bool {
        // 338：没记录过就先上轻量版。337 那份 .ips 说明完整版还可能把主线程栈吃穿，
        // 所以第一次进来先保证「能看片」，完整控制条由那颗金键手动升上去；
        // 升上去撑过 8 秒会写 false，从那以后就一直是完整版。
        if UserDefaults.standard.object(forKey: key) == nil { return true }
        return UserDefaults.standard.bool(forKey: key)
    }
    static func arm(_ on: Bool) { UserDefaults.standard.set(on, forKey: key) }

    /// 启动自检里调：上一次是被信号打死、而且停在造视图那一段 → 这一轮走轻量。
    static func evaluate(lastLine: String, crashLine: String) {
        let signalled = crashLine.contains("crash-signal") || crashLine.contains("crash-exception")
        guard signalled else { return }
        if buildSteps.contains(where: { lastLine.contains($0) }) {
            arm(true)
        }
    }

    /// 完整版撑过 8 秒：这一套是好的，把旗收掉。
    static func survivedFull() { arm(false) }
}

/// 崩溃留痕（耐久版）。
///
/// 系统把整个进程收掉时，App 自己来不及写任何东西——事后只能靠设置里的 .ips
/// 一条条猜。所以这里在关键跳转处各记一行到磁盘。
///
/// 这一版改三件事：
/// 1. **写盘改成同步 + fsync**。上一版是丢到后台队列异步写：进程被收掉的那一刻，
///    排队的写入跟着一起没了——11-24 两次都只留下 play-tap，就是丢在这儿。
///    一行几十字节 + fsync 在主线程只花一两毫秒，换的是「被杀也留得下」。
/// 2. **每笔都带内存占用**。phys_footprint 一读就知道当时占了多大；
///    要是被杀前那一笔写着「mem 1100M」，那就是内存被系统收掉，不是代码卡死。
/// 3. **加了主线程心跳看门狗**。主线程被卡死时，任何写在主线程上的东西都落不了盘；
///    所以这个探子跑在独立线程上，主线程 1.5 秒没回拍就自己写一笔「main-hang Ns」。
///    这样「看门狗判死（0x8BADF00D）」和「内存不够被收掉」两种情况能当场分开。
enum NVTrace {
    private enum K {
        static let alive = "nv.trace.alive"
        static let last = "nv.trace.last"
        static let pending = "nv.trace.pending"
        static let crash = "nv.trace.crash"
    }

    private static let fileQ = DispatchQueue(label: "nv.trace.file")
    private static var handle: FileHandle?
    private static var lineCount = 0
    private static let maxLines = 240

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss.SSS"
        return f
    }()

    static var fileURL: URL? {
        guard let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        else { return nil }
        return d.appendingPathComponent("nv-trace.log")
    }

    /// 「文件」App 里能看到的那一份（Documents 根目录）。
    ///
    /// 为什么需要：真机上主线程被按死的时候，用户什么也拿不到——日志躺在沙盒
    /// Caches 里，只有云端设备才取得到。用户在 iPad 上只能干看着「点不动」。
    /// 现在卡住的那一刻，看门狗线程（不在主线程）会把这份日志复制到 Documents，
    /// Info.plist 里也开了文件共享，用户到「文件 → 我的 iPad → 夜匣」就能拿到，
    /// 直接发过来。不用再靠猜。
    static var publicURL: URL? {
        guard let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        else { return nil }
        return d.appendingPathComponent("夜匣-诊断日志.txt")
    }

    private static let mirrorLock = NSLock()
    private static var lastMirror: Date = .distantPast

    /// 把主日志镜像到 Documents。节流 5 秒，卡死时每隔几秒就有一份最新的。
    static func mirrorToDocuments() {
        mirrorLock.lock()
        let now = Date()
        guard now.timeIntervalSince(lastMirror) >= 5 else { mirrorLock.unlock(); return }
        lastMirror = now
        mirrorLock.unlock()

        guard let src = fileURL, let dst = publicURL else { return }
        guard let text = try? String(contentsOf: src, encoding: .utf8) else { return }
        let head = "夜匣启动/卡顿诊断日志（自动镜像 · \(stamp.string(from: Date()))）\n"
                 + "下面这些行就是主线程卡住时留下的，直接整份发回来即可。\n\n"
        try? (head + text).write(to: dst, atomically: true, encoding: .utf8)
    }

    // MARK: - 记一笔

    /// 记一笔。step 用短词，extra 放片名这种一眼能认出来的东西。
    /// 同步落盘（见文件头注释），主线程代价一两毫秒。
    static func mark(_ step: String, _ extra: String = "") {
        let line = "\(stamp.string(from: Date()))  \(step)\(extra.isEmpty ? "" : " · \(extra)")  · mem \(footprintMB())M\(availSuffix())"
        setLastStep(step)
        UserDefaults.standard.set(line, forKey: K.last)
        write(line)
    }

    /// 同一件事只记一次（body 那种会被反复重算的地方用）。
    private static let onceLock = NSLock()
    private static var onceTokens: Set<String> = []

    static func markOnce(_ token: String, _ step: String, _ extra: String = "") {
        onceLock.lock()
        let fresh = onceTokens.insert(token).inserted
        onceLock.unlock()
        guard fresh else { return }
        mark(step, extra)
    }

    /// 后台线程/看门狗线程用：不经主线程，直接写。
    static func note(_ text: String) {
        write("\(stamp.string(from: Date()))  \(text)  · mem \(footprintMB())M\(availSuffix())")
    }

    /// 系统还肯给这个进程多少（os_proc_available_memory）。
    /// 和 phys_footprint 一起看才准：占的绝对值小、额度也快见底，
    /// 那就是被内存收掉的，不是代码卡死。
    static func availableMB() -> Int {
        let n = os_proc_available_memory()
        return n > 0 ? Int(n / 1024 / 1024) : -1
    }

    private static func availSuffix() -> String {
        let a = availableMB()
        return a > 0 ? " · 余量 \(a)M" : ""
    }

    /// 「文件」App → 我的 iPad → 夜匣 → 这个文件：**每一行都直接落到这儿**。
    ///
    /// 4.339/389 为什么要加它：
    /// 388 真机上是「一点直接退」，而原来主日志在 Caches、崩溃栈也在 Caches ——
    /// 这两处用户根本取不到；Documents 里那份要靠「活满 20 秒」或「卡满 1.5 秒」才镜像过去，
    /// 一点就退的机器上永远不会触发。于是每崩一版，用户手上都是空的，我又只能猜。
    ///
    /// 现在改成：每次记一笔，先直接追加到这里（Documents 根目录，文件共享开着的），
    /// 再走原来那套内部日志。App 崩在第几行，这文件就停在第几行 —— 用户不用等它跑起来。
    static var bootTraceURL: URL? {
        guard let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        else { return nil }
        return d.appendingPathComponent("夜匣-启动留痕.txt")
    }

    /// 崩溃那一下的调用栈，也直接落到 Documents（原来那份在 Caches，用户拿不到）。
    static var crashStackURL: URL? {
        guard let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        else { return nil }
        return d.appendingPathComponent("夜匣-崩溃栈.txt")
    }

    /// 裸 POSIX 追加写：不碰锁、不碰 Foundation，信号处理里也能用。
    private static func appendLine(_ text: String, to url: URL, limit: Int = 2_000_000) {
        let path = url.path
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        if let size = attrs?[.size] as? Int, size > limit {
            try? FileManager.default.removeItem(at: url)
        }
        var fd: Int32 = -1
        path.withCString { p in
            fd = Darwin.open(p, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        }
        guard fd >= 0 else { return }
        let s = text + "\n"
        s.withCString { p in
            _ = Darwin.write(fd, p, Darwin.strlen(p))
        }
        Darwin.close(fd)
    }

    private static func appendBootTrace(_ line: String) {
        guard let url = bootTraceURL else { return }
        appendLine(line, to: url)
    }

    private static func write(_ line: String) {
        // 4.339/389：先落一份到用户拿得到的地方（见 bootTraceURL 的注释），
        // 再走内部日志。两份都失败，至少还有 Caches 那份。
        appendBootTrace(line)
        fileQ.sync {
            guard let url = fileURL else { return }
            if handle == nil {
                if !FileManager.default.fileExists(atPath: url.path) {
                    FileManager.default.createFile(atPath: url.path, contents: nil)
                }
                // 4.329/378：老版本崩溃循环把这份日志写到过 **161MB**。
                // 这种文件绝不能整份读进来数行数（读 161MB 本身就能把启动按住几秒、
                // 顺带吃掉一百多兆内存）—— 超过 1.5MB 直接清掉重开。
                let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
                let size = (attrs?[.size] as? Int) ?? 0
                if size > 1_500_000 {
                    try? FileManager.default.removeItem(at: url)
                    FileManager.default.createFile(atPath: url.path, contents: nil)
                    lineCount = 0
                } else {
                    lineCount = (try? String(contentsOf: url, encoding: .utf8))?
                        .split(separator: "\n", omittingEmptySubsequences: true).count ?? 0
                }
                handle = try? FileHandle(forWritingTo: url)
                handle?.seekToEndOfFile()
            }
            guard let h = handle, let data = (line + "\n").data(using: .utf8) else { return }
            h.write(data)
            // 关键：不 fsync 的话，这一行还在内核缓冲区里，进程被收掉就没了
            fsync(h.fileDescriptor)
            lineCount += 1
            if lineCount > maxLines { compact(url) }
        }
    }

    /// 只留最后 160 行：排障用，不能越积越大拖慢启动
    private static func compact(_ url: URL) {
        handle?.closeFile()
        handle = nil
        // 同上：异常大的文件不读，直接重开
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? Int) ?? 0
        if size > 3_000_000 {
            try? FileManager.default.removeItem(at: url)
            FileManager.default.createFile(atPath: url.path, contents: nil)
            handle = try? FileHandle(forWritingTo: url)
            handle?.seekToEndOfFile()
            lineCount = 0
            return
        }
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        var lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        if lines.count > 160 { lines = Array(lines.suffix(160)) }
        try? (lines.joined(separator: "\n") + "\n")
            .write(to: url, atomically: true, encoding: .utf8)
        handle = try? FileHandle(forWritingTo: url)
        handle?.seekToEndOfFile()
        lineCount = lines.count
    }

    // MARK: - 内存

    /// 这个进程此刻占了多少 MB（phys_footprint，跟系统看的是同一个数）
    static func footprintMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return -1 }
        return Int(info.phys_footprint / 1024 / 1024)
    }

    // MARK: - 主线程看门狗

    private static let hangLock = NSLock()
    private static let lifeSync = NSLock()
    private static var lifeTick = 0
    private static var lastBeat = Date()
    private static var lastStepName = ""
    private static var hangReported = 0
    private static var watchStarted = false

    /// 这一轮进程里播放页真的建起来了没有（只在内存里，进程一重启就没了）。
    /// 心跳只在这上面写：落盘的旗子会跨进程活着，拿它当开关就会写出假心跳（334 的坑）。
    private static var playerLive = false
    private static func setPlayerLiveFlag(_ on: Bool) {
        hangLock.lock(); playerLive = on; hangLock.unlock()
    }
    static var isPlayerLive: Bool {
        hangLock.lock(); let v = playerLive; hangLock.unlock(); return v
    }

    /// 播放页建起来了 / 走掉了：给心跳探子用，界面层在 onAppear / 退出时各调一次。
    static func playerLive(_ on: Bool) { setPlayerLiveFlag(on) }

    private static func setLastStep(_ s: String) {
        hangLock.lock(); lastStepName = s; hangLock.unlock()
        nvCrashLock.lock(); nvCrashLastStep = s; nvCrashLock.unlock()
    }

    /// 只更新「现在正在干什么」，**不落盘**。
    ///
    /// 主线程真被按住的时候，看门狗写出来的那一行 `main-hang Ns · 卡在 xxx`
    /// 取的就是这里的值。以前只有 `mark`（要 fsync，不能每步都调），
    /// 于是卡住时只能看到「卡在启动」——4.328/377 之后关键路径上都插了这个，
    /// 下次的日志能直接指到「列表·去重」「整库批活·官网海报」这种粒度。
    /// 代价只有一次加锁，主线程随便调。
    static func step(_ s: String) {
        setLastStep(s)
    }

    /// 启动时调一次。主线程每 0.25 秒回一次拍；
    /// 独立线程盯着这个拍子，超过 1.5 秒没回就写一笔（它不在主线程上，主线程死着也写得动）。
    static func startWatch() {
        hangLock.lock()
        if watchStarted { hangLock.unlock(); return }
        watchStarted = true
        lastBeat = Date()
        hangLock.unlock()

        DispatchQueue.main.async { beat() }

        let t = Thread {
            while true {
                Thread.sleep(forTimeInterval: 0.5)
                hangLock.lock()
                let age = Date().timeIntervalSince(lastBeat)
                let step = lastStepName
                hangLock.unlock()
                // 在播放页里：每秒留一格心跳。进程是被系统瞬间收掉的时候，
                // 崩溃处理来不及跑，只有这几格能证明「最后活着到哪一秒、当时占了多少」。
                //
                // ⚠️ 334 这里用的是 PlayGuard.diedInPlayer —— 那是一个**落盘的、跨进程都在**的旗，
                // 只有用户正常退回主页才收。结果进程闪退重启之后，人还停在片墙上，
                // 这个探子照样每秒写一句「播放页还活着」，把整整 30 秒的空档全记成了播放页心跳
                // （21:19:50～21:20:19 那一段就是这么来的，全是假的）。
                // 现在只认「这一轮进程里，播放页真的建起来了」——重启就自动归零。
                if isPlayerLive {
                    lifeSync.lock(); lifeTick += 1; let tick = lifeTick; lifeSync.unlock()
                    if tick % 2 == 0 {
                        note("player-alive · 播放页还活着（最后一步 \(step.isEmpty ? "刚进页" : step)）")
                    }
                } else {
                    lifeSync.lock(); lifeTick = 0; lifeSync.unlock()
                }
                // 主线程被按住 2 秒：这就是「界面出得来、点哪都不动」。
                // 不管是被哪串批活按的，先把批活整串掐掉（见 HeavyGuard），
                // 界面才有可能松开。播放页里卡顿不归这条管（那儿是解码 / 建树，不掐）。
                if age >= 2.0, !step.hasPrefix("player"), !step.hasPrefix("ui-"),
                   !step.hasPrefix("surface") {
                    HeavyGuard.trip(step, stalled: Int(age))
                }
                if age >= 1.5 && age <= 20 {
                    let secs = Int(age)
                    // 卡住了：赶紧把日志镜像到「文件」App 能看见的地方。
                    // 这一步在这个独立线程上做，主线程死着也照做。
                    mirrorToDocuments()
                    // 每多卡一秒记一笔，别把整个文件刷满
                    if secs > hangReported {
                        hangReported = secs
                        note("main-hang \(secs)s · 卡在 \(step.isEmpty ? "启动" : step)")
                    }
                } else if age > 20 {
                    // 退到后台被挂起时线程一起停了，醒来会看到一大截空档——那不是卡死
                    hangReported = 0
                } else if hangReported > 0 {
                    note("main-ok · 松开了（刚才卡了 \(hangReported)s，卡在 \(step)）")
                    hangReported = 0
                }
            }
        }
        t.name = "nv.hangwatch"
        t.stackSize = 256 * 1024
        t.start()
    }

    private static func beat() {
        hangLock.lock(); lastBeat = Date(); hangLock.unlock()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { beat() }
    }

    // MARK: - 崩溃现场

    /// 装一层崩溃兜底：闪退时把「哪个信号 / 什么异常 + 最后一步」也写进留痕。
    ///
    /// 为什么需要：19:12 那次停在 player-body 就没了，文件里连 main-hang 都没有——
    /// 说明进程是被一下收掉的，不是主线程卡死。这一层能把「SIGSEGV 还是 SIGABRT」
    /// 以及最后落在哪一步留下来，下次就不用再猜。
    static func installCrashCapture() {
        guard nvCrashPath.isEmpty, let url = fileURL else { return }
        nvCrashPath = url.path
        if !FileManager.default.fileExists(atPath: nvCrashPath) {
            FileManager.default.createFile(atPath: nvCrashPath, contents: nil)
        }
        // 4.339/389：这里立刻落第一笔，而且落在「文件」App 看得见的 Documents。
        // 以前第一笔要等 boot-app-init-done —— 万一崩在更早的地方（比如某个单例的
        // 构造里），用户手上连「到底起没起来」都不知道。现在只要进到这一行，
        // 夜匣-启动留痕.txt 里就一定有 boot-enter。
        note("boot-enter · 进程起来 · \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?") / \(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?")")
        NSSetUncaughtExceptionHandler { ex in
            nvCrashWrite("crash-exception \(ex.name.rawValue) · \(ex.reason ?? "")")
        }
        for sig in [SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGTRAP] {
            signal(sig) { s in
                nvCrashWrite("crash-signal \(s)")
                // 4.336/386：光有「最后一步」不够 —— 383 那份日志停在「落地·广播」，
                // 但那只是主线程最后设的那个值，真正的 trap 可能在后台上万条的预热里。
                // 这里直接把调用栈写出来：下次崩了，日志里就是「哪个函数第几帧」，
                // 不用再靠猜。这是独立文件、独立 fd，不碰主日志的锁。
                nvCrashStackDump()
                // 4.329/378：记完必须让进程真的退出。
                // 以前处理完就直接 return —— 信号处理函数返回后会**回到出错那条指令**，
                // 于是同一个信号再触发一次，无限循环（377 那 337 万行就是这么来的）。
                // 现在把默认动作交回去、再发一次，进程按系统规矩结束。
                signal(s, SIG_DFL)
                raise(s)
            }
        }
    }

    // MARK: - 启动检查 / 正常退出

    /// 启动时调一次：上次没有「活着退出」的标记，就是被系统收掉的。
    static func launchCheck() {
        let d = UserDefaults.standard
        if d.bool(forKey: K.alive) {
            let last = d.string(forKey: K.last) ?? "（没留下记录）"
            d.set(last, forKey: K.pending)
            // 崩溃那一刻写进文件的那一行（crash-signal 11 · 最后一步 xxx）。
            // 首页顶上那条红条就显示它——用户点一下就能复制发过来，
            // 不用再去设置里翻、也不用再猜是怎么死的。
            let crash = lastCrashLine
            if crash.isEmpty { d.removeObject(forKey: K.crash) } else { d.set(crash, forKey: K.crash) }
            AccountShield.shared.log("夜匣", "上次异常退出，停在：\(last)", level: "warn")
            // 4.336/386：把上次崩的调用栈搬进主日志。
            // 主日志会镜像到 Documents（用户在「文件」里取得到），
            // `.stack` 那份在沙盒 Caches 里他拿不到 —— 搬过来才算真拿到现场。
            let stack = takeCrashStack()
            if !stack.isEmpty { note("上次崩溃调用栈：\n\(stack)") }
            // 死在这一段 → 下一次起播先按省内存 + 轻量来
            PlayGuard.evaluate(lastLine: last, crashLine: crash)
        } else {
            d.removeObject(forKey: K.pending)
            d.removeObject(forKey: K.crash)
        }
        d.set(true, forKey: K.alive)
        // 插一条分界线：下次报错时一眼看出哪些是这一轮留下的
        mark("launch", PlayGuard.slim ? "起播走省内存档" : "")
        startWatch()
        // 正常启动 20 秒后也镜像一份到 Documents：
        // 不卡的时候用户同样能到「文件 → 我的 iPad → 夜匣」把它取出来。
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 20) {
            mirrorToDocuments()
        }
    }

    /// 退到后台 / 正常收工时调。这一笔落下去，下次启动就不会误报异常。
    static func cleanExit() {
        UserDefaults.standard.set(false, forKey: K.alive)
        // 走开之前留一份最新的在 Documents 里
        DispatchQueue.global(qos: .utility).async { mirrorToDocuments() }
    }

    /// 文件里最近一条「崩溃现场」记录（crash-signal / crash-exception）。没有就是空。
    static var lastCrashLine: String {
        guard let url = fileURL,
              let text = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        return text.split(separator: "\n")
            .last { $0.contains("crash-signal") || $0.contains("crash-exception") }
            .map(String.init) ?? ""
    }

    /// 上一次进程崩时写下的调用栈（读完就清掉，别越积越大）。
    static func takeCrashStack() -> String {
        guard let url = fileURL else { return "" }
        let path = url.path + ".stack"
        guard let text = try? String(contentsOfFile: path, encoding: .utf8),
              !text.isEmpty else { return "" }
        try? FileManager.default.removeItem(atPath: path)
        // 只留最后 24 行：栈顶那几帧就够定位，多余的没必要塞进日志
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        return lines.suffix(24).joined(separator: "\n")
    }

    /// 上次启动留下的那条崩溃现场（首页红条显示 / 一键复制用）
    static var pendingCrash: String {
        UserDefaults.standard.string(forKey: K.crash) ?? ""
    }

    static func clearPendingCrash() {
        UserDefaults.standard.removeObject(forKey: K.crash)
    }

    /// 设置页那一行显示的短句
    static var lastLine: String {
        UserDefaults.standard.string(forKey: K.pending)
            ?? UserDefaults.standard.string(forKey: K.last)
            ?? "—"
    }

    /// 整份留痕（给「复制」按钮用）
    static func report() -> String {
        let head = "上次异常退出停在：\(lastLine)\n"
        let guardLine = PlayGuard.slim ? "这一轮起播：省内存档（上次死在起播）\n" : ""
        guard let url = fileURL,
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            return head + guardLine + "（本机没有留痕文件）"
        }
        return head + guardLine + "\n" + text
    }
}

// MARK: - 崩溃现场（文件级）

/// 信号处理与未捕获异常回调是 C 函数指针，Swift 不允许它们捕获上下文，
/// 所以这里用文件级变量 + 文件级函数，回调里只调这个函数，不碰任何实例/静态成员。
private var nvCrashPath = ""
private let nvCrashLock = NSLock()
private var nvCrashLastStep = ""
/// 本轮进程写过几行崩溃记录（见 nvCrashWrite 里的上限）
private var nvCrashWrites = 0

/// 信号里只做最原始的一件事：拼一行、写进文件、关掉。
/// 不用 Foundation，不碰队列 —— 崩溃那一刻这些都可能已经不可用了。
private func nvCrashWrite(_ text: String) {
    let path = nvCrashPath
    guard !path.isEmpty else { return }
    // 4.334/383：这里绝不能阻塞等锁。
    // mark() 是每走一步都调的，主线程时刻都在短暂持有这把锁；如果 trap 正好发生在
    // 主线程持锁的那一瞬（数组越界就在 mark 附近几百万分之一），信号处理函数再 lock
    // 就是「自己等自己」——进程永远退不出去，5 秒后被系统的「没有优雅退出」看门狗收掉。
    // 377 那份 .ips 写的正是 failed to terminate gracefully after 5.0s。
    // 现在拿不到就跳过，照样把这一行写下去（丢的是「最后一步」，不丢崩溃本身）。
    var step = ""
    var n = 0
    if nvCrashLock.try() {
        step = nvCrashLastStep
        n = nvCrashWrites
        nvCrashWrites += 1
        nvCrashLock.unlock()
    }
    // 4.329/378：一次进程最多写 40 行。
    // 377 的模拟器日志里这个函数被调了 **337 万次**，文件写到 161MB ——
    // 那时每写一行还 fsync 一次，磁盘和 CPU 全被它吃掉，界面自然点不动。
    // 宁可丢证据，也不能让记录本身变成卡死的原因。
    guard n < 40 else { return }
    let line = "\(text) · 最后一步 \(step.isEmpty ? "未知" : step)\n"
    let fd = Darwin.open(path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
    guard fd >= 0 else { return }
    line.withCString { p in
        _ = Darwin.write(fd, p, Darwin.strlen(p))
    }
    // 4.334/383：不再 fsync。
    // fsync 会把整个进程卡在磁盘上等落盘，崩溃那一刻正好是个「越界 trap 到处乱飞」的现场，
    // 好几个线程一起进来，一个 fsync 就能把退出流程拖过系统的 5 秒线。
    // 写进内核缓冲就够用了 —— 进程被收掉之后这段仍然会落盘，只丢断电那一种情况。
    Darwin.close(fd)
}

/// 崩溃那一刻的调用栈（独立文件、独立 fd、不碰主日志那把锁）。
///
/// 为什么非要有它：`crash-signal 5 · 最后一步 落地·广播` 只说明「主线程最后设的值」，
/// 真正 trap 的那一帧可能在后台上万条的预热里 —— 383 就是这样，知道停在哪，
/// 不知道死在哪一行。这里把栈直接写出来，下次一眼就能看到是哪个函数。
private var nvStackDumped = false

private func nvCrashStackDump() {
    if nvStackDumped { return }
    nvStackDumped = true
    let stackPath = nvCrashPath + ".stack"
    let fd = Darwin.open(stackPath, O_WRONLY | O_APPEND | O_CREAT, 0o644)
    guard fd >= 0 else { return }
    let onMain = pthread_main_np() != 0
    let head = "=== crash stack · \(onMain ? "主线程" : "后台线程") ===\n"
    head.withCString { _ = Darwin.write(fd, $0, Darwin.strlen($0)) }
    var frames = [UnsafeMutableRawPointer?](repeating: nil, count: 48)
    let n = backtrace(&frames, 48)
    if n > 0 { backtrace_symbols_fd(&frames, n, fd) }
    Darwin.close(fd)

    // 4.339/389：同一份栈再写一遍到「文件」App 能看见的地方。
    // 上面那份在 Caches，只有「下一次启动读到它」才可能搬进主日志 ——
    // 而 388 是一点就退，下一次启动同样死得更早，永远搬不出来。
    // 现在崩的那一刻就直接落到 Documents，用户重启一次手机就能取。
    if let pub = NVTrace.crashStackURL {
        var pfd: Int32 = -1
        pub.path.withCString { p in
            pfd = Darwin.open(p, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        }
        if pfd >= 0 {
            let mark = "=== \(Date()) · \(onMain ? "主线程" : "后台线程") · 最后一步 \(nvCrashLastStep) ===\n"
            mark.withCString { _ = Darwin.write(pfd, $0, Darwin.strlen($0)) }
            var f2 = [UnsafeMutableRawPointer?](repeating: nil, count: 48)
            let n2 = backtrace(&f2, 48)
            if n2 > 0 { backtrace_symbols_fd(&f2, n2, pfd) }
            Darwin.close(pfd)
        }
    }
}
