import SwiftUI
import UIKit
import WebKit
import UniformTypeIdentifiers
import AVFoundation

/// 一部片手上的一条可播档位（画质面板里一行一条）。
///
/// `raw` 是 115 给的原始地址；原档那条得现取（签名会过期），所以只标记出来、
/// 点下去的时候再问 115 要一次。
private struct QualityOption: Identifiable {
    let id: String
    let title: String
    let detail: String
    let raw: String
    let isOrigin: Bool
    let active: Bool
}

/// 画质档位的刻度：片名里写的档、115 报的分辨率、内核解出来的真实高度，
/// 三样都换成同一条刻度来比，才谈得上「该不该往上爬一档」。
enum QualityRank {
    /// 从一段文字里认档位（片名 / 115 的 res / 转码档名都能用）
    static func claim(_ text: String) -> Int {
        let t = text.lowercased()
        if t.contains("2160") || t.contains("4k") || t.contains("uhd") { return 4 }
        if t.contains("1080") { return 3 }
        if t.contains("720") { return 2 }
        if t.contains("480") { return 1 }
        return 0
    }
    /// 从画面真实高度认档位
    static func height(_ h: Int) -> Int {
        if h >= 2000 { return 4 }
        if h >= 1000 { return 3 }
        if h >= 700 { return 2 }
        if h > 0 { return 1 }
        return 0
    }
    static func label(_ rank: Int) -> String {
        switch rank {
        case 4: return "4K"
        case 3: return "1080P"
        case 2: return "720P"
        case 1: return "480P"
        default: return "未知"
        }
    }
}

/// 记住哪几部片「自动往上爬一档」试过但 115 没放行，六小时内不再重复试。
/// 不记的话同一部片每次点开都要先黑九秒，比不换还烦。
enum QualityLadderMemo {
    private static let key = "nv.115.ladderBlocked"
    // v4.276：以前是 6 小时。撞一次 115 没放行，这部片半天以内都不许再自动升档，
    // 用户手动点「1080P」也还是 480，看着就是「升档根本没修好」。
    // 现在 25 分钟：够久，不会每次点开都先黑九秒；又不至于一天之内彻底试不动。
    private static let gap: Double = 25 * 60

    static func blocked(_ pick: String) -> Bool {
        guard !pick.isEmpty else { return false }
        guard let until = table()[pick] else { return false }
        return until > Date().timeIntervalSince1970
    }

    /// 手动解禁：面板里点「再试一次」时清掉这一部片的暂停记录
    static func clear(_ pick: String) {
        guard !pick.isEmpty else { return }
        var t = table()
        t.removeValue(forKey: pick)
        UserDefaults.standard.set(t, forKey: key)
    }

    static func markBlocked(_ pick: String) {
        guard !pick.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        // 顺手清掉过期的，别让这张表越攒越大
        var t = table().filter { $0.value > now }
        t[pick] = now + gap
        UserDefaults.standard.set(t, forKey: key)
    }

    private static func table() -> [String: Double] {
        let raw = UserDefaults.standard.dictionary(forKey: key) ?? [:]
        var out: [String: Double] = [:]
        for (k, v) in raw {
            if let d = v as? Double { out[k] = d }
            else if let i = v as? Int { out[k] = Double(i) }
        }
        return out
    }
}

/// 把播放内核的控制器暴露给 SwiftUI
final class PlayerEngine: ObservableObject {
    /// 起播档位：默认硬解；上一轮整个进程死在起播、而且是被信号打死的，
    /// 这一次先走「老渲染后端 + 软解」——这条路能出画面，问题就锁在 gpu-next/硬解那一层了。
    init() {
        if PlayGuard.safe { decodeMode = .plainGPU }
    }

    @Published var state = PlayerState()
    @Published var speed: Double = Defaults.preferredSpeed
    /// 当前解码/渲染档位。黑屏没画面时逐档往上换
    @Published var decodeMode: DecodeMode = PlayGuard.safe ? .plainGPU : .hardware
    /// 开播前探针问了什么
    @Published var probeLines: [String] = []
    @Published var probeReachable: Bool? = nil
    /// 首个分片的签名签了多久（秒）。403 基本都是它过期了
    @Published var probeSignatureAge: TimeInterval? = nil
    /// 上面那个年龄是什么时候量到的。签名会随着时间变老，
    /// 光存当时的值会一直显示「刚签的」，得加上量完到现在的时间
    @Published var probeRanAt: Date? = nil
    @Published var probeRan = false
    /// 探针撞上的是「这台设备到那个域名握手就断」，不是签名过期也不是没货
    @Published var probeTransportBlocked = false
    /// 连着两次都超时。超时不等于握手被掐——慢线路上首包十几秒很常见，
    /// 以前把超时也写成「握手阶段就断了」，结论直接是错的
    @Published var probeTimedOut = false
    /// 探针拿回来的那句话是「这个号要验证一下」（115 换过说法，别只认 code 911）
    @Published var probeNeedsVerify = false
    /// 探针从回包里挖出来的原话，已经解好转义
    @Published var probeSaid = ""
    /// 当前这条是不是刚从片源站换来的新签名（false = 用的是站上那份老清单）
    @Published var streamIsFresh = false
    /// 用户就是要拿老清单试播，别拦
    @Published var forcePlay = false
    /// 音量 0...100，跟内核同步。不加 @Published：拖动时每帧都发通知会让整页重绘，画面容易顿。
    private(set) var volume: Double = 100
    weak var controller: MPVPlayerController?

    func bind(_ controller: MPVPlayerController?) {
        self.controller = controller
        controller?.setSpeed(speed)
        controller?.setVolume(volume)
        // 量到黑边之后把比例回填到滑杆上，方便下一部片微调
        controller?.fillCropReport = { [weak self] t, b, l in
            guard let self else { return }
            self.cropTopPct = (t * 10).rounded() / 10
            self.cropBottomPct = (b * 10).rounded() / 10
            self.cropLRPct = (l * 10).rounded() / 10
            KernelSettings.cropTopPct = self.cropTopPct
            KernelSettings.cropBottomPct = self.cropBottomPct
            KernelSettings.cropLRPct = self.cropLRPct
        }
        // 拉伸全屏 / 铺满一律「手动开启」：进播放页不自动放大、不自动裁边。
        // 以前上次开着铺满，这一部一进来画面就自己变、还先黑一下，看着像出了 bug。
        // 现在要用户自己在控制条上点那颗「拉伸全屏」才生效。
        stretchFill = false
        fillScreen = false
        controller?.setStretch(false)
        controller?.setExtraZoom(0)
    }

    /// 把原生这条流彻底停掉（不是暂停）。
    /// 画面交给网页播放器（115 浏览器播 / missav 站内播）时必须先走这一下：
    /// 同一部片只允许一条线路在跑，不然底下内核还在拉流，带宽和声音都双份。
    func stopNativePlayback() {
        controller?.stopPlayback()
    }

    /// 控制条那颗「一键拉伸全屏」：按一下画面硬铺满整块屏，再按一下还原。
    /// 这是手动开关——不记忆、不自动，每次进播放页都是原样，用户点了才动。
    func toggleStretchFull(done: ((String) -> Void)? = nil) {
        let on = !stretchFill
        stretchFill = on
        fillScreen = on
        if on {
            // 先把上一部留下的等比例放大归零，再纯拉伸（keepaspect=no）
            extraZoomPct = 0
            controller?.setExtraZoom(0)
            controller?.setFillScreen(true, done: nil)
            controller?.setStretch(true)
            done?("已拉伸全屏（点一下还原）")
        } else {
            controller?.setStretch(false)
            controller?.setFillScreen(false, done: nil)
            done?("已还原画面比例")
        }
    }

    func togglePause() {
        controller?.togglePause()
    }

    func seek(to t: Double) {
        controller?.seek(to: t)
    }

    func skip(_ d: Double) {
        controller?.skip(d)
    }

    func setSpeed(_ v: Double) {
        speed = v
        Defaults.preferredSpeed = v
        controller?.setSpeed(v)
    }

    func addSubtitle(path: String, replace: Bool = false) {
        controller?.addSubtitle(path: path, replace: replace)
    }

    /// 精译用：打开内嵌字幕轨的逐句截获
    func setEmbeddedSubCapture(_ on: Bool) {
        controller?.setEmbeddedSubCapture(on)
    }

    /// 撤掉外挂字幕，切回片子里自带的中文轨
    func removeExternalSubtitle() {
        controller?.removeExternalSubtitle()
    }

    /// 本机那份中文字幕优先，把外挂轨重新选回来（顶掉片内那条"标着中文"的轨）
    func preferExternalSubtitle() {
        controller?.preferExternalSubtitle()
    }

    /// 取走内核报的分片 403 次数（取完清零）。内核没起来就返回 0
    func takeForbiddenCount() -> Int { controller?.takeForbiddenCount() ?? 0 }

    /// 内核最近几条日志。黑屏时贴出来比任何猜测都准
    func recentLogs(_ n: Int = 10) -> [String] { controller?.recentLogs(n) ?? [] }

    /// 范围 0...100
    func setVolume(_ v: Double) {
        let clamped = max(0, min(100, v))
        guard abs(clamped - volume) > 0.001 else { return }
        volume = clamped
        controller?.setVolume(clamped)
    }

    // MARK: - 进阶操作（音轨 / 画面 / 字幕 / 循环）

    func cycleAudio() { controller?.cycleAudio() }

    /// 轨道表：音轨 / 字幕轨。本地 mkv 多音轨就靠它直选，不再盲切。
    func trackList() -> [MPVTrackInfo] { controller?.trackList() ?? [] }
    func selectAudio(_ id: Int) { controller?.selectAudio(id) }
    func selectSubtitle(_ id: Int) { controller?.selectSubtitle(id) }

    /// 章节表（mkv 自带的那种）
    func chapterList() -> [MPVChapterInfo] { controller?.chapterList() ?? [] }
    func seekToChapter(_ index: Int) { controller?.seekToChapter(index) }
    func setAspect(_ v: String) { controller?.setAspect(v) }
    func setRotation(_ d: Int) { controller?.setRotation(d) }
    func setMirror(_ on: Bool) { controller?.setMirror(on) }
    func setPanscan(_ v: Double) { controller?.setPanscan(v) }

    /// 铺满（裁黑边）。默认关，且不再从本机记忆里自动恢复——要用户手动开
    @Published var fillScreen: Bool = false

    /// 一键满屏时的档位：额外放大 %（等比例，不变形）、硬拉伸（默认关）
    @Published var extraZoomPct: Double = KernelSettings.extraZoomPct
    /// 画质增强已下线，恒为 0（老代码里还有引用，保留占位）
    @Published var enhanceLevel: Int = 0
    /// 拉伸全屏。默认关，只在控制条那颗按钮上手动切换
    @Published var stretchFill: Bool = false

    /// 控制条「音轨」按钮用的轨道表：内核报出来的音轨（哪条在听看 selected）。
    /// 欧美片不少是双音轨（英文原声 + 别的），以前只能进设置面板里翻，现在控制条上直接选。
    @Published var audioTracks: [MPVTrackInfo] = []

    /// 按钮上显示的那几个字：不到两条就只写「音轨」，两条以上写「音轨 1/2」
    var audioTrackLabel: String {
        guard audioTracks.count >= 2 else { return "音轨" }
        if let i = audioTracks.firstIndex(where: { $0.selected }) {
            return "音轨 \(i + 1)/\(audioTracks.count)"
        }
        return "音轨 \(audioTracks.count)"
    }

    /// 从内核重新读一遍音轨表（轨道表没出来时空数组，不算错）
    func refreshAudioTracks() {
        let list = (controller?.trackList() ?? []).filter { $0.kind == "audio" }
        if list != audioTracks { audioTracks = list }
    }

    /// 选一条音轨。选中状态先就地改掉（内核是异步生效的），
    /// 过一拍再按内核的真值对一次，免得按钮上显示的和耳朵听到的对不上。
    func selectAudioTrack(_ id: Int) {
        controller?.selectAudio(id)
        audioTracks = audioTracks.map { t in
            var c = t
            c.selected = (t.id == id)
            return c
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.refreshAudioTracks()
        }
    }

    /// 控制条那颗「铺满」：等比例放大到铺满整块屏（片子自带黑边一并裁掉），再按一下还原。
    /// 和「拉伸」互斥——铺满不动宽高比（人物不走型），拉伸是硬拉长。
    func toggleFillCrop(done: ((String) -> Void)? = nil) {
        let on = !(fillScreen && !stretchFill)
        guard on else {
            fillScreen = false
            KernelSettings.fillScreen = false
            controller?.setFillScreen(false, done: nil)
            done?("已还原画面比例")
            return
        }
        // 从硬拉伸切过来：先把拉伸撤掉，不然接着拉长的比例就白铺了
        if stretchFill {
            stretchFill = false
            controller?.setStretch(false)
        }
        oneKeyFullscreen(done: done)
    }

    /// 手动裁边（每侧裁百分之几）。0 = 交给内核自己量
    @Published var cropTopPct: Double = KernelSettings.cropTopPct
    @Published var cropBottomPct: Double = KernelSettings.cropBottomPct
    @Published var cropLRPct: Double = KernelSettings.cropLRPct

    /// 一键满屏：等比例铺满（黑边量到就裁），一颗按钮全干完。
    /// 全程不改宽高比（走裁切 + 等比例放大），人物不会走型。
    func oneKeyFullscreen(done: ((String) -> Void)? = nil) {
        fillScreen = true
        KernelSettings.fillScreen = true
        KernelSettings.extraZoomPct = extraZoomPct
        guard let c = controller else {
            done?("网页播放：已铺满")
            return
        }
        c.setExtraZoom(extraZoomPct)
        c.oneKeyFill(stretch: false, enhance: 0, done: done)
    }

    /// 额外放大（等比例，不变形）：量不准的黑边靠它整块推出屏幕
    func setExtraZoom(_ pct: Double) {
        extraZoomPct = max(0, min(40, pct))
        KernelSettings.extraZoomPct = extraZoomPct
        controller?.setExtraZoom(extraZoomPct)
    }

    /// 画质增强已下线（v274），保留空实现只为兼容老调用
    func setEnhanceLevel(_ lv: Int) {
        enhanceLevel = 0
        KernelSettings.enhanceLevel = 0
    }

    /// 拉伸全屏开关（设置面板那颗也走这里）。手动开的，不记忆、不自动恢复
    func setStretchFill(_ on: Bool) {
        stretchFill = on
        fillScreen = on
        controller?.setStretch(on)
        controller?.setFillScreen(on, done: nil)
    }

    /// on = true：撑满并自动裁掉片子自带的内嵌黑边；false：还原
    func setFillScreen(_ on: Bool, done: ((String) -> Void)? = nil) {
        fillScreen = on
        KernelSettings.fillScreen = on
        guard let c = controller else {
            // 网页那条路（115 浏览器播放）：没有内核，铺满靠页面里的 CSS。
            // 以前这里一声不响，按钮点了没反应，看着像坏了。
            done?(on ? "网页播放：已尽力铺满" : "网页播放：已还原")
            return
        }
        c.setFillScreen(on, done: done)
    }

    /// 手动裁边改了：记下来 + 立刻裁
    func applyCropPct(done: ((String) -> Void)? = nil) {
        KernelSettings.cropTopPct = cropTopPct
        KernelSettings.cropBottomPct = cropBottomPct
        KernelSettings.cropLRPct = cropLRPct
        if cropTopPct + cropBottomPct + cropLRPct > 0.01, let c = controller {
            fillScreen = true
            KernelSettings.fillScreen = true
            c.setCropPct(top: cropTopPct, bottom: cropBottomPct, lr: cropLRPct, done: done)
        } else {
            controller?.setCropPct(top: 0, bottom: 0, lr: 0, done: done)
        }
    }

    /// 手动按固定比例裁黑边（2.35:1 这类）。自动量不出来的片子走这条兜底
    func setManualCrop(_ aspect: Double?, done: ((String) -> Void)? = nil) {
        if aspect != nil {
            fillScreen = true
            KernelSettings.fillScreen = true
        }
        controller?.setManualCrop(aspect, done: done)
    }

    func setBrightness(_ v: Double) { controller?.setBrightness(v) }
    func setContrast(_ v: Double) { controller?.setContrast(v) }
    func setSaturation(_ v: Double) { controller?.setSaturation(v) }
    func setGamma(_ v: Double) { controller?.setGamma(v) }
    func setHue(_ v: Double) { controller?.setHue(v) }

    func setSubFontSize(_ v: Int) { controller?.setSubFontSize(v) }
    func setSubDelay(_ v: Double) { controller?.setSubDelay(v) }
    func setSubPosition(_ v: Int) { controller?.setSubPosition(v) }
    func setSubVisible(_ on: Bool) { controller?.setSubVisible(on) }
    /// 字幕整体缩放。1.0 = 原始大小，精译接管画面时把内核那条外文轨缩到 0.62
    func setSubScale(_ v: Double) { controller?.setSubScale(max(0.2, min(2.0, v))) }

    func setLoopFile(_ on: Bool) { controller?.setLoopFile(on) }
    func setLoopPlaylist(_ on: Bool) { controller?.setLoopPlaylist(on) }
    func setABLoop(_ a: Double?, _ b: Double?) { controller?.setABLoop(a: a, b: b) }
    func frameStep() { controller?.frameStep() }
    func frameBackStep() { controller?.frameBackStep() }
    func setAudioDelay(_ v: Double) { controller?.setAudioDelay(v) }
    func setVolumeMax(_ v: Int) { controller?.setVolumeMax(v) }
}

/// 本地字幕：放进 App 的「文件」目录就能自动认领
enum SubtitleStore {
    static var documents: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    static var subtitleDir: URL {
        let d = documents.appendingPathComponent("Subtitles", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    static let extensions = ["srt", "ass", "ssa", "vtt"]

    /// 这条字幕是中文吗——按内容判，不看文件名。
    /// 老版本把英文字幕也存成 `<番号>.zh.srt`，所以文件名「带 zh」根本不能信；
    /// 结果就是一部片永远认成「本地已有 · 直接挂」，字幕永远是英文。
    private static var langCache: [String: Bool] = [:]
    private static let langLock = NSLock()

    static func isChineseSubtitle(_ path: String) -> Bool {
        let stamp = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        let key = path + "#" + String(Int(stamp?.timeIntervalSince1970 ?? 0))
        langLock.lock()
        if let hit = langCache[key] { langLock.unlock(); return hit }
        langLock.unlock()
        let text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        let ok = SubtitleAuto.looksChinese(text)
        langLock.lock()
        if langCache.count > 600 { langCache.removeAll() }
        langCache[key] = ok
        langLock.unlock()
        return ok
    }

    /// 把库里那些「名字写着 zh、内容其实是英文」的旧字幕挪到 Subtitles/en/。
    /// 不删——留作机翻底稿；只是不再当字幕挂出去。每个版本跑一次就够。
    static func repairForeignSubtitlesIfNeeded() {
        let flag = "nv.subtitle.quarantine.v155"
        guard !UserDefaults.standard.bool(forKey: flag) else { return }
        UserDefaults.standard.set(true, forKey: flag)
        let dir = subtitleDir
        DispatchQueue.global(qos: .utility).async {
            let files = (try? FileManager.default.contentsOfDirectory(at: dir,
                                                                     includingPropertiesForKeys: nil)) ?? []
            let enDir = dir.appendingPathComponent("en", isDirectory: true)
            try? FileManager.default.createDirectory(at: enDir, withIntermediateDirectories: true)
            for f in files where extensions.contains(f.pathExtension.lowercased()) {
                let text = (try? String(contentsOf: f, encoding: .utf8)) ?? ""
                guard !text.isEmpty, !SubtitleAuto.looksChinese(text) else { continue }
                let dest = enDir.appendingPathComponent(f.lastPathComponent)
                try? FileManager.default.removeItem(at: dest)
                try? FileManager.default.moveItem(at: f, to: dest)
            }
        }
    }

    /// 把一条彻底坏掉（一句正文都解析不出来）的字幕挪进 Subtitles/bad/。
    /// 不删——万一还想捞回来看看；只是不再进候选表，免得它一次次被挂上去撑门面。
    static func quarantine(_ path: String) {
        langLock.lock()
        langCache.removeValue(forKey: path)
        langLock.unlock()
        // 只挪 Subtitles 目录里的那种「放进来的字幕文件」。
        guard path.hasPrefix(subtitleDir.path + "/") else { return }
        let fm = FileManager.default
        guard fm.fileExists(atPath: path) else { return }
        let badDir = subtitleDir.appendingPathComponent("bad", isDirectory: true)
        try? fm.createDirectory(at: badDir, withIntermediateDirectories: true)
        let name = URL(fileURLWithPath: path).lastPathComponent
        var dest = badDir.appendingPathComponent(name)
        if fm.fileExists(atPath: dest.path) {
            dest = badDir.appendingPathComponent("bad-\(Int(Date().timeIntervalSince1970))-\(name)")
        }
        try? fm.moveItem(at: URL(fileURLWithPath: path), to: dest)
    }

    /// 找出跟这部片匹配的字幕
    /// 站上的片按番号 / pickcode 认，本地片按**视频同名**认（video.mp4 ↔ video.srt / video.zh.srt）
    static func candidates(for item: VideoItem) -> [String] {
        var keys: [String] = [item.id]
        if !item.code.isEmpty { keys.append(item.code) }

        var base = ""
        if item.source == "local" {
            base = URL(fileURLWithPath: item.playPath)
                .deletingPathExtension().lastPathComponent.lowercased()
            if !base.isEmpty { keys.append(base) }
        }
        let lowered = keys.map { $0.lowercased() }.filter { !$0.isEmpty }

        var exact: [String] = []
        var loose: [String] = []

        var dirs: [URL] = [subtitleDir, documents]
        // 本地片：视频自己所在的目录也算一份。
        // 把片子跟 .srt 一起丢进「文件」传进来的人不少，那些字幕不在 Subtitles 目录里，
        // 以前永远挂不上，看着就像「本地片没字幕」。
        if item.source == "local", !item.playPath.isEmpty {
            let vdir = URL(fileURLWithPath: item.playPath).deletingLastPathComponent()
            if !dirs.contains(where: { $0.standardizedFileURL == vdir.standardizedFileURL }) {
                dirs.append(vdir)
            }
        }

        for dir in dirs {
            guard let files = try? FileManager.default.contentsOfDirectory(at: dir,
                                                                          includingPropertiesForKeys: nil) else { continue }
            for f in files where extensions.contains(f.pathExtension.lowercased()) {
                let name = f.deletingPathExtension().lastPathComponent.lowercased()
                // 内容不是中文的一律不算候选：老库里混着英文却叫 .zh.srt 的文件
                guard isChineseSubtitle(f.path) else { continue }

                // 1) 跟本地视频同名（含 .zh / .chs / .chi / 中文 / .简体 这类后缀）
                if !base.isEmpty {
                    if name == base { exact.append(f.path); continue }
                    if name.hasPrefix(base + ".") || name.hasPrefix(base + "_")
                        || name.hasPrefix(base + " ") || name.hasPrefix(base + "-") {
                        exact.append(f.path)
                        continue
                    }
                }
                // 2) 文件名里带番号 / pickcode
                if lowered.contains(where: { !$0.isEmpty && name.contains($0) }) {
                    loose.append(f.path)
                }
            }
        }
        return exact + loose
    }

    /// 带缓存的候选表：同一部片算过就不再翻目录。
    ///
    /// `candidates(for:)` 要列两个目录、再逐份把字幕文件整份读出来判中文，
    /// 之前它是挂在 SwiftUI 的 body 上的——播放中 body 跟着 0.4 秒一次的进度
    /// 反复重算，等于一直在主线程扫盘读文件，起播那几秒还要和建内核抢线程。
    /// 现在同一部片只算一次，两个调用点（起播后台那趟、远程字幕那趟）共用一份。
    static func cachedCandidates(for item: VideoItem) -> [String] {
        let key = "\(item.source)#\(item.id)#\(item.code)#\(item.playPath)"
        candLock.lock()
        let hit = candCache[key]
        candLock.unlock()
        if let hit { return hit }
        let fresh = candidates(for: item)
        candLock.lock()
        if candCache.count > 40 { candCache.removeAll() }
        candCache[key] = fresh
        candLock.unlock()
        return fresh
    }

    private static var candCache: [String: [String]] = [:]
    private static let candLock = NSLock()

    /// 把用户选的字幕拷进 App，下次自动加载
    static func importFile(_ url: URL) -> String? {
        let needsScope = url.startAccessingSecurityScopedResource()
        defer { if needsScope { url.stopAccessingSecurityScopedResource() } }

        let dest = subtitleDir.appendingPathComponent(url.lastPathComponent)
        try? FileManager.default.removeItem(at: dest)
        do {
            try FileManager.default.copyItem(at: url, to: dest)
            return dest.path
        } catch {
            return nil
        }
    }

    static func all() -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: subtitleDir,
                                                      includingPropertiesForKeys: nil)) ?? []
    }
}

// MARK: - libmpv 画面

struct MPVSurface: UIViewControllerRepresentable {
    let url: URL
    let startAt: Double
    let subtitleCandidates: [String]
    let engine: PlayerEngine
    var extraHeaders: String? = nil
    var mode: DecodeMode = .hardware
    /// 片内字幕轨每出一句就回一次（精译「边看边译」用）
    var onEmbeddedSubText: ((String, Double) -> Void)? = nil
    /// 要不要开始截获那句字幕
    var captureEmbeddedSub: Bool = false
    /// 起播按省内存档缓存（4K 原档用）：4K 一份 demuxer 缓存就能吃掉一屏封面那么多内存
    var lightCache: Bool = false

    func makeUIViewController(context: Context) -> MPVPlayerController {
        // 内核是在这一下建起来的：内存真正开始吃的地方就是这里。
        // 留一笔，万一系统在这一步收掉进程，下次启动能指到这儿。
        NVTrace.mark("mpv-surface", url.isFileURL ? "本地片" : "网络流")
        let vc = MPVPlayerController()
        vc.lightCache = lightCache
        vc.setSubtitleCandidates(subtitleCandidates)
        vc.onEmbeddedSubText = onEmbeddedSubText
        vc.setEmbeddedSubCapture(captureEmbeddedSub)
        vc.prepare(url: url, startAt: startAt, headers: extraHeaders, mode: mode)
        vc.onState = { [weak engine] newState in
            DispatchQueue.main.async {
                engine?.state = newState
            }
        }
        engine.bind(vc)
        return vc
    }

    func updateUIViewController(_ uiViewController: MPVPlayerController, context: Context) {
        uiViewController.setEmbeddedSubCapture(captureEmbeddedSub)
        uiViewController.startIfReady()
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {}

    static func dismantleUIViewController(_ uiViewController: MPVPlayerController,
                                          coordinator: Coordinator) {
        uiViewController.onState = nil
        uiViewController.onEmbeddedSubText = nil
        uiViewController.shutdown()
    }
}

// MARK: - 外站源兜底

struct WebEmbedView: UIViewRepresentable {
    let url: URL
    /// 同一条页面在别的域名上的备用地址：这个域名打不开就自动换下一个，
    /// 不让你盯着一张白屏
    var alternates: [URL] = []
    /// 已经配好的中文字幕（cues JSON）。网页那条路也叠一层字幕，
    /// 拿不到 video 的跨域 iframe 里就自然不显示，不会挡画面
    var subtitleCuesJSON: String = "[]"
    /// 页面本身能打开、里面的播放器却起不来（片子那条流挂了）：
    /// 先自动换下一个域名；备用域名都换完了还不行，就回一句给你，不让你盯着黑屏
    var onDead: (String) -> Void = { _ in }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        cfg.allowsAirPlayForMediaPlayback = true
        if #available(iOS 14.0, *) {
            cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        }
        context.coordinator.onDead = onDead
        cfg.userContentController.add(context.coordinator, name: "nvpagefail")
        // 页头、广告框、推广条统统压掉，把可视区域尽量让给视频。
        // 跨域 iframe 里的全屏键在 iOS 上点不动，这是「能播但全不了屏」的常态；
        // 真想全屏就走「换服务器播」，那是顶层打开，全屏是网页自己的，能用。
        let js = """
        (function(){
          var s=document.createElement('style');
          s.innerHTML='header,.header,.site-header,.navbar,.footer,.ad,.ads,.adbox,.advert,[class*="ad-"],[id*="ad-"],[class*="banner"]{display:none!important}html,body{margin:0!important;padding:0!important;background:#000!important;overflow:hidden!important}#video,#player,.player,.video-player,.jw-wrapper{position:fixed!important;inset:0!important;width:100vw!important;height:100vh!important;z-index:99999!important}';
          (document.head||document.documentElement).appendChild(s);
          function fit(){
            document.querySelectorAll('video').forEach(function(v){
              v.style.width='100%'; v.style.height='100%';
              v.setAttribute('playsinline',''); v.setAttribute('webkit-playsinline','');
              v.controls=true;
            });
            document.querySelectorAll('iframe').forEach(function(f){
              f.setAttribute('allowfullscreen','');
              f.setAttribute('allow','autoplay; fullscreen; encrypted-media; picture-in-picture');
              f.style.width='100%'; f.style.height='100%';
            });
          }
          fit(); setInterval(fit,1500);
        })();
        (function(){
          var box=null;
          window.__nvSub = \(subtitleCuesJSON);
          window.__nvSetSub = function(a){ window.__nvSub = a || []; };
          function build(){
            if(box) return;
            box=document.createElement('div');
            box.id='__nvsub';
            box.style.cssText='position:fixed;left:0;right:0;bottom:8vh;text-align:center;z-index:2147483646;pointer-events:none;padding:0 6vw;font-weight:600;font-size:20px;line-height:1.36;color:#fff;text-shadow:0 2px 5px rgba(0,0,0,.95),0 0 3px rgba(0,0,0,.95);white-space:pre-wrap;';
            (document.body||document.documentElement).appendChild(box);
          }
          function pickVideo(){
            var vs=document.getElementsByTagName('video');
            for(var i=0;i<vs.length;i++){
              if(vs[i].currentTime>0 || vs[i].readyState>0) return vs[i];
            }
            return vs.length?vs[0]:null;
          }
          function tick(){
            try{
              if(!box || !document.body) build();
              var v=pickVideo(), arr=window.__nvSub||[], s='';
              if(v && arr.length){
                var t=v.currentTime;
                for(var i=0;i<arr.length;i++){
                  var c=arr[i];
                  if(t>=c.s && t<=c.e){ s=(c.t||'').replace(/<[^>]+>/g,''); break; }
                  if(c.s>t) break;
                }
              }
              if(box && box.textContent!==s) box.textContent=s;
            }catch(e){}
          }
          setInterval(tick,200);
        })();
        (function(){
          // 页面能开、里面的播放器却挂了：先自己换下一个域名，换完还不行才回上层
          var reported=false;
          function report(why){
            if(reported) return; reported=true;
            try{
              if(window.webkit && window.webkit.messageHandlers
                 && window.webkit.messageHandlers.nvpagefail){
                window.webkit.messageHandlers.nvpagefail.postMessage(String(why||''));
              }
            }catch(e){}
          }
          function alive(v){ return v.currentTime>1 || v.readyState>2; }
          function scan(){
            try{
              var vs=document.getElementsByTagName('video'), ok=false;
              for(var i=0;i<vs.length;i++){ if(alive(vs[i])){ ok=true; break; } }
              if(ok) return;
              for(var j=0;j<vs.length;j++){
                var v=vs[j];
                if(!v.error || v.error.code===1) continue;
                if(!(v.currentSrc || v.src)) continue;
                report('page-video-error:'+v.error.code);
                return;
              }
            }catch(e){}
          }
          setInterval(scan,2500);
        })();
        """
        cfg.userContentController.addUserScript(
            WKUserScript(source: js, injectionTime: .atDocumentEnd, forMainFrameOnly: false))
        let web = WKWebView(frame: .zero, configuration: cfg)
        web.backgroundColor = .black
        web.isOpaque = false
        web.scrollView.backgroundColor = .black
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.customUserAgent = EmbedUA.player
        web.navigationDelegate = context.coordinator
        context.coordinator.web = web
        web.load(URLRequest(url: url))
        return web
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.configuration.userContentController
            .removeScriptMessageHandler(forName: "nvpagefail")
        uiView.stopLoading()
    }

    func makeCoordinator() -> Coordinator { Coordinator(alternates: alternates) }

    /// 换服务器之后必须重新加载：只建一次视图的话，地址变了页面还停在上一个。
    /// 字幕晚到就只更新字幕，不重载页面（重载会把进度弄丢）
    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.onDead = onDead
        // 页面自己换过备用域名了：别把地址又拨回原来那个，不然就是来回跳
        if uiView.url?.absoluteString != url.absoluteString, !context.coordinator.hasRotated {
            context.coordinator.cues = subtitleCuesJSON
            uiView.load(URLRequest(url: url))
            return
        }
        guard context.coordinator.cues != subtitleCuesJSON else { return }
        context.coordinator.cues = subtitleCuesJSON
        uiView.evaluateJavaScript(
            "window.__nvSetSub && window.__nvSetSub(\(subtitleCuesJSON))",
            completionHandler: nil)
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var cues: String = ""
        var onDead: (String) -> Void = { _ in }
        /// 还没试过的备用地址
        private var alternates: [URL]
        /// 已经自动换过域名（换过就别让上层把地址拨回去）
        private(set) var hasRotated = false

        init(alternates: [URL]) {
            self.alternates = alternates
        }

        /// 页面里那个播放器起不来：这个域名换下一个，换完了就回一句实话
        func userContentController(_ userContentController: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            guard message.name == "nvpagefail" else { return }
            let why = (message.body as? String) ?? ""
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if let web = self.web, self.rotate(web) { return }
                self.onDead(why)
            }
        }

        /// 当前这页挂在哪台 webview 上（换域名要从它身上 load）
        weak var web: WKWebView?

        func webView(_ webView: WKWebView,
                     didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: Error) {
            rotate(webView)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            rotate(webView)
        }

        /// 这个域名打不开：换下一个，换到没有为止（不再死循环重试同一个）。
        /// 返回 true 表示还有备用域名、已经换过去了
        @discardableResult
        private func rotate(_ web: WKWebView) -> Bool {
            guard !alternates.isEmpty else { return false }
            let next = alternates.removeFirst()
            hasRotated = true
            web.load(URLRequest(url: next))
            return true
        }
    }
}

/// 115 网页播放页已经下线，改成在 115 域名下用系统原生 HLS 放官方播放清单：
/// 清单和分片都交给系统播放器去拉（4K 走硬解），登录态和身份跟扫码那次完全一致。
/// 这条也不通时，页面会回话给原生层，直接交给 missav 网站接着播——
/// 不再停在「去 115 App 里搜」那句死路上。
struct Cloud115HLSView: UIViewRepresentable {
    let pickcode: String
    var title: String = ""
    /// 已经配好的字幕（srt 原文）。空 = 这条片子没找到中文字幕
    var subtitleSRT: String = ""
    /// 从第几秒起播：原源播到一半挂了切过来的，接着刚才那一秒看
    var startAt: Double = 0
    /// 重载令牌：变一次就把页面从当前位置重开一遍（登录完 / 手动再试一次时用）
    var reloadToken: Int = 0
    /// 免登录：按游客身份开这一页——一个 115 登录 cookie 都不灌，
    /// 只留设备身份。通不通看 115 放不放这部，客户端这边不再拿登录当前提。
    var guest: Bool = false
    /// 115 这条流在页面里自己播挂了（清单取不到 / 分片断了 / 二十秒没画面）：
    /// 交给上层往下一级走，不把黑屏和手动搜索留给用户
    var onFail: (String) -> Void = { _ in }
    /// 页面里的探测进度：115 原档接口回了什么、播放器报的错是几号。
    /// 只给诊断面板看——出问题的时候，这一行是唯一能说清「115 到底在哪一步拦的」。
    var onDiag: (String) -> Void = { _ in }
    /// 这页自己的兜底提示语。欧美区不该提 missav（那边没有欧美片），由上层传。
    var tip: String = ""
    /// 115 网页播的实时进度（当前秒 / 总秒）。网页里是原生 video，进度只有页面自己知道，
    /// 隔一秒读一次交回上层——不然网页一铺满，我们的进度条整个被盖在下面找不着。
    var onProgress: (Double, Double) -> Void = { _, _ in }
    /// 第二条地址：115 的原档 MP4 直链。转码清单取不到时（4K 刚离线完还没转码），
    /// 页面自己换成这一条接着播，免得直接在黑屏上判死。
    var altSrc: String = ""
    /// 拖进度：令牌 +1 时把页面里的 video 跳到 seekTo 这一秒。
    /// 页内的系统控件条已经关掉了，进度只能由 App 这一条说了算。
    var seekToken: Int = 0
    var seekTo: Double = 0
    /// 播放 / 暂停：令牌 +1 时切一次
    var playPauseToken: Int = 0
    /// 页面里单点了一下画面：让 App 那条控制条出 / 收
    var onTap: () -> Void = {}
    /// 页面里的 video 现在是暂停还是在播（按钮图标跟着变）
    var onPaused: (Bool) -> Void = { _ in }
    /// 铺满：页面里那条 video 用 cover 撑满（裁掉上下黑边）；false = contain 还原
    var fillCrop: Bool = false
    /// 手动裁边（网页这条路不能量黑边：片不在同源域名下，canvas 读不了像素）。
    /// 只能按设置里那三根滑杆的百分比放大裁掉。
    var fillTopPct: Double = 0
    var fillBottomPct: Double = 0
    var fillLRPct: Double = 0
    /// 网页这条路的放大百分比（已不参与渲染：CSS 的缩放/滤镜会让 4K 掉进软件合成）
    var fillZoomPct: Double = 0
    /// 页面此刻的真实状态：readyState / 画面宽高 / 放的是清单还是原档。
    /// 光有「地址拿到了」看不出到底出没出画面，面板里得能分清这两件事。
    var onState: (Int, Int, Int, String) -> Void = { _, _, _, _ in }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        cfg.allowsAirPlayForMediaPlayback = true
        cfg.websiteDataStore = .default()                 // 跟扫码登录共用同一份 cookie
        cfg.defaultWebpagePreferences.preferredContentMode = .desktop
        if #available(iOS 14.0, *) {
            cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        }
        context.coordinator.onFail = onFail
        context.coordinator.onDiag = onDiag
        context.coordinator.onProgress = onProgress
        context.coordinator.onTap = onTap
        context.coordinator.onPaused = onPaused
        context.coordinator.onState = onState
        context.coordinator.fillCrop = fillCrop
        context.coordinator.fillTopPct = fillTopPct
        context.coordinator.fillBottomPct = fillBottomPct
        context.coordinator.fillLRPct = fillLRPct
        context.coordinator.fillZoomPct = fillZoomPct
        cfg.userContentController.add(context.coordinator, name: "nv115fail")
        cfg.userContentController.add(context.coordinator, name: "nv115diag")
        cfg.userContentController.add(context.coordinator, name: "nv115tap")
        let web = WKWebView(frame: .zero, configuration: cfg)
        web.backgroundColor = .black
        web.isOpaque = false
        web.scrollView.backgroundColor = .black
        web.scrollView.isScrollEnabled = false
        web.customUserAgent = guest ? Cloud115.desktopUA : Cloud115.shared.loginUA     // 游客态用桌面 UA，登录态用登录那一刻的身份
        context.coordinator.web = web
        context.coordinator.startTicking()

        // 把存下来的登录态灌一份进网页的 cookie 仓库。
        //
        // 两个坑都在这一小段里：
        // ① setCookie 是异步的：以前写完就立刻加载页面，第一次拉清单的请求还没带上
        //    登录态，115 回登录页 → 视频立刻报错 → 被误判成「115 播不了」。
        // ② 这个仓库是共享的、会一直攒：扫码页、以前的播放页都往 .115.com 下种过，
        //    而页面里那条 m3u8 请求会把这些全带上。攒够了几十个字段之后，
        //    115 的网关直接回 `400 Request Header Or Cookie Too Large`，满屏白。
        //
        // 所以顺序改成：先把这个域下的旧 cookie 清干净 → 再灌一份精简过的
        // （核心四项 + 预算内捎带的）→ 全部落盘了才加载页面。
        let store = cfg.websiteDataStore.httpCookieStore

        let cues = subtitleSRT.isEmpty ? "[]" : SubtitleSearch.cuesJSON(subtitleSRT)
        context.coordinator.onProgress = onProgress
        context.coordinator.sub = subtitleSRT
        context.coordinator.pickcode = pickcode
        let html = Cloud115.hlsPageHTML(pickcode: pickcode, title: title,
                                        subtitleCuesJSON: cues, startAt: startAt, guest: guest,
                                        tip: tip, altSrc: altSrc)
        let base = URL(string: "https://115.com/")!

        Self.prepareCookies(store, guest: guest) {
            web.loadHTMLString(html, baseURL: base)
        }
        return web
    }

    /// 清干净这个域下的旧 cookie，再灌一份精简的，落盘完成后回调。
    ///
    /// 每次开播、每次重载都走这一条，保证网页那条 m3u8 请求带出去的 Cookie 头
    /// 永远是「核心四项 + 一点点」，不会随着用得越久越长，最后被网关顶回 400。
    /// guest = true 时一个登录字段都不灌：这一页就是游客身份，通不通由 115 说了算。
    static func prepareCookies(_ store: WKHTTPCookieStore,
                              guest: Bool = false,
                              done: @escaping () -> Void) {
        let pairs: [(String, String)] = guest ? [] : Cloud115.shared.webCookiePairs()
        let group = DispatchGroup()

        func inject() {
            for (k, v) in pairs {
                let props: [HTTPCookiePropertyKey: Any] = [
                    .name: k,
                    .value: v,
                    .domain: ".115.com",
                    .path: "/",
                    .secure: "TRUE",
                    // 灌进来这份的有效期给足一年：网页仓库自己也会按这个时间丢 cookie，
                    // 写 30 天等于给「退出再打开还能用」埋了个到期日。
                    // 每次开播都会重灌，但中间那段时间不该因为仓库先过期而变成游客。
                    .expires: Date(timeIntervalSinceNow: 60 * 60 * 24 * 400)
                ]
                if let c = HTTPCookie(properties: props) {
                    group.enter()
                    store.setCookie(c) { group.leave() }
                }
            }
        }

        group.enter()
        store.getAllCookies { cookies in
            // 设备身份那几项不删：删了 115 就当这台机器是全新的
            let keep = Cloud115Session.deviceKeys
            let stale = cookies.filter {
                $0.domain.contains("115.com") && !(keep.contains($0.name) && $0.value.count <= 128)
            }
            guard !stale.isEmpty else {
                DispatchQueue.main.async { inject(); group.leave() }
                return
            }
            let sub = DispatchGroup()
            for c in stale {
                sub.enter()
                store.delete(c) { sub.leave() }
            }
            sub.notify(queue: .main) {
                inject()
                group.leave()
            }
        }

        group.notify(queue: .main) { done() }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    /// 字幕经常比流晚一两秒到：到了就把页面重画一遍，并从当前位置接着播，
    /// 不用你手动拖回去。
    func updateUIView(_ uiView: WKWebView, context: Context) {
        // 闭包每次重建都是新的，得一直同步给 coordinator，不然回调还停在上一次
        context.coordinator.onFail = onFail
        context.coordinator.onDiag = onDiag
        context.coordinator.onTap = onTap
        context.coordinator.onPaused = onPaused
        context.coordinator.onState = onState
        context.coordinator.fillCrop = fillCrop
        context.coordinator.fillTopPct = fillTopPct
        context.coordinator.fillBottomPct = fillBottomPct
        context.coordinator.fillLRPct = fillLRPct
        context.coordinator.fillZoomPct = fillZoomPct

        // 拖进度 / 暂停：只发一条指令给页面，不重载（重载会把位置和缓冲全丢）
        if context.coordinator.seekToken != seekToken {
            context.coordinator.seekToken = seekToken
            let t = max(0, seekTo)
            uiView.evaluateJavaScript(
                "window.__nvSeek && window.__nvSeek(\(String(format: "%.2f", t)))",
                completionHandler: nil)
        }
        if context.coordinator.playToken != playPauseToken {
            context.coordinator.playToken = playPauseToken
            uiView.evaluateJavaScript("window.__nvPlayPause && window.__nvPlayPause()",
                                      completionHandler: nil)
        }
        // 重载令牌变了：登录完了 / 手动再试一次，从当前位置重开一遍，
        // 顺手把「这一页已经报过挂」的清掉，不然重开后它再也报不上来
        if context.coordinator.reloadToken != reloadToken {
            context.coordinator.reloadToken = reloadToken
            context.coordinator.resetReport()
            // 新页面是一张白纸：铺满得重新设一次
            context.coordinator.appliedFill = nil
            let t = startAt > 1 ? startAt : 0
            let cues = subtitleSRT.isEmpty ? "[]" : SubtitleSearch.cuesJSON(subtitleSRT)
            let html = Cloud115.hlsPageHTML(pickcode: pickcode, title: title,
                                            subtitleCuesJSON: cues, startAt: t, guest: guest,
                                            tip: tip, altSrc: altSrc)
            // 重开这一页前也清一遍：上一次播的时候 115 又往仓库里种了一批，
            // 不清的话重开几次 cookie 就长回去了
            Self.prepareCookies(uiView.configuration.websiteDataStore.httpCookieStore, guest: guest) {
                uiView.loadHTMLString(html, baseURL: URL(string: "https://115.com/")!)
            }
            return
        }
        guard context.coordinator.sub != subtitleSRT
                || context.coordinator.pickcode != pickcode else { return }
        context.coordinator.sub = subtitleSRT
        context.coordinator.pickcode = pickcode

        let load: (Double) -> Void = { t in
            let cues = subtitleSRT.isEmpty ? "[]" : SubtitleSearch.cuesJSON(subtitleSRT)
            let html = Cloud115.hlsPageHTML(pickcode: pickcode, title: title,
                                            subtitleCuesJSON: cues, startAt: t, guest: guest,
                                            tip: tip, altSrc: altSrc)
            Self.prepareCookies(uiView.configuration.websiteDataStore.httpCookieStore, guest: guest) {
                uiView.loadHTMLString(html, baseURL: URL(string: "https://115.com/")!)
            }
        }

        uiView.evaluateJavaScript("(function(){var v=document.getElementById('v');return v?Math.floor(v.currentTime):0})()") { value, _ in
            let t = (value as? NSNumber)?.doubleValue ?? 0
            DispatchQueue.main.async { load(t) }
        }
    }

    /// 页面自己播挂了会往这儿回一条消息：一页只认一次，然后把层级往下交
    final class Coordinator: NSObject, WKScriptMessageHandler {
        var sub: String = ""
        var pickcode: String?
        var reloadToken: Int = 0
        var seekToken: Int = 0
        var playToken: Int = 0
        var onFail: (String) -> Void = { _ in }
        var onDiag: (String) -> Void = { _ in }
        var onProgress: (Double, Double) -> Void = { _, _ in }
        var onTap: () -> Void = {}
        var onPaused: (Bool) -> Void = { _ in }
        /// 页面此刻的真实状态：有没有帧、分辨率、放的是清单还是原档
        var onState: (Int, Int, Int, String) -> Void = { _, _, _, _ in }
        weak var web: WKWebView?
        private var ticker: Timer?
        private var reported = false
        /// 铺满开关（页面里的 video 用 cover 还是 contain）
        var fillCrop = false
        /// 手动裁边百分比（网页这条路没法量黑边，只能按这个比例放大裁掉）
        var fillTopPct: Double = 0
        var fillBottomPct: Double = 0
        var fillLRPct: Double = 0
        /// 网页这条路的放大百分比（已不参与渲染，原因见上面 ticker 里的说明）
        var fillZoomPct: Double = 0
        /// 上一次真给页面设过的值。nil = 这个页面还没设过（重载之后要重设一遍）
        var appliedFill: Bool?
        /// 上一次设过的裁边比例，变了才重设
        var appliedCropKey = ""

        /// 一秒问一次页面播到哪了。页面里的播放器是 iOS 原生 video，
        /// 只有它自己知道 currentTime / duration。
        func startTicking() {
            ticker?.invalidate()
            let js = "(function(){var v=document.getElementById('v');"
                + "if(!v)v=document.querySelector('video');"
                + "if(!v)return [0,0,0];"
                + "return [v.currentTime||0,v.duration||0,v.paused?1:0,"
                + "v.readyState||0,v.videoWidth||0,v.videoHeight||0,"
                + "(window.__nvSrcKind||'')]})()"
            ticker = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                guard let self, let web = self.web else { return }
                // 铺满：页面里的 video 默认是 contain（上下留黑边），
                // 开了就改 cover —— 等于把黑边裁掉、画面撑满整块屏。
                // 每秒对一次，页面重载、内核换源之后也能自己补上
                let cropKey = String(format: "%d", self.fillCrop ? 1 : 0)
                if self.appliedCropKey != cropKey {
                    self.appliedCropKey = cropKey
                    // 不变形：网页里用 cover（等比例放大铺满、溢出的裁掉）
                    // 只有用户明确开了硬拉伸（fillStretch）才用 fill —— 那个会走型，默认不给
                    let css = self.fillCrop ? "cover" : "contain"
                    // ⚠️ 这里只动 object-fit，绝不加 transform / filter。
                    // 在 iOS 的 WKWebView 里给 <video> 套 CSS transform 或 filter，
                    // 会强制 4K 画面走软件合成（WebKit 不给带滤镜的 video 走硬件层），
                    // 表现就是「一点就卡死 / 画面直接黑掉」——这一条踩过。
                    // cover 本身就是等比例放大 + 裁切，视觉上就是满屏且人物不走型，
                    // 而且切一次样式就完事，不产生每帧开销。
                    let js2 = "(function(){var v=document.getElementById('v')||document.querySelector('video');"
                        + "if(!v){return;}"
                        + "v.style.objectFit='" + css + "';"
                        + "v.style.transform='none';"
                        + "v.style.filter='none';"
                        + "document.documentElement.style.overflow='hidden';"
                        + "if(document.body){document.body.style.overflow='hidden';}"
                        + "})()"
                    web.evaluateJavaScript(js2, completionHandler: nil)
                }
                web.evaluateJavaScript(js) { value, _ in
                    guard let arr = value as? [Any], arr.count >= 2 else { return }
                    func num(_ i: Int) -> Double {
                        guard i < arr.count else { return 0 }
                        return (arr[i] as? NSNumber)?.doubleValue ?? 0
                    }
                    let t = num(0), d = num(1)
                    guard t.isFinite, d.isFinite else { return }
                    self.onProgress(t, d)
                    if arr.count >= 3 { self.onPaused(num(2) > 0.5) }
                    if arr.count >= 6 {
                        let kind = (arr.count >= 7 ? (arr[6] as? String) : nil) ?? ""
                        self.onState(Int(num(3)), Int(num(4)), Int(num(5)), kind)
                    }
                }
            }
        }

        func stopTicking() { ticker?.invalidate(); ticker = nil }

        func resetReport() { reported = false }

        func userContentController(_ userContentController: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            // 页面里单点了一下画面：控制条的显隐交给上层
            if message.name == "nv115tap" {
                DispatchQueue.main.async { [weak self] in self?.onTap() }
                return
            }
            // 页内探测的每一句都往上报（原档接口 HTTP 码、播放器错误码），
            // 不参与「一页只报一次」的那套，出问题时按顺序看就知道卡在哪
            if message.name == "nv115diag" {
                let note = (message.body as? String) ?? ""
                guard !note.isEmpty else { return }
                DispatchQueue.main.async { [weak self] in self?.onDiag(note) }
                return
            }
            guard message.name == "nv115fail" else { return }
            guard !reported else { return }
            reported = true
            let reason = (message.body as? String) ?? ""
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.onFail(reason)
            }
        }
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        // handler 是强引用，拆视图时得摘掉，不然每开一次就多留一份
        coordinator.stopTicking()
        uiView.configuration.userContentController
            .removeScriptMessageHandler(forName: "nv115fail")
        uiView.configuration.userContentController
            .removeScriptMessageHandler(forName: "nv115diag")
        uiView.configuration.userContentController
            .removeScriptMessageHandler(forName: "nv115tap")
        uiView.stopLoading()
    }
}

/// 播不出来时兜到的那一级源。
/// none = 还在用原源；cloud = 115 网盘里同一个番号；missav = missav 上同一个番号；
/// web = 全网免账号站按番号现抓（只认 1080 / 4K）。
enum FallbackKind: String {
    case none, cloud, missav, web, west, live

    var badge: String {
        switch self {
        case .none:   return ""
        case .cloud:  return "115 兜底"
        case .missav: return "missav 兜底"
        case .web:    return "全网抓源"
        case .west:   return "欧美站兜底"
        case .live:   return "实时源"
        }
    }
}

/// 兜底链一共几级：115 → missav → 全网免账号站
enum FallbackChain {
    static let levels = 3
}

/// 这一轮 App 里兜底成功过的片（番号 → 兜底那条流）。
/// 同一部片再点开，原源既然已经试过不行，就直接切上次那条，不用再等一遍。
/// 只放内存，杀掉 App 就没了；六小时以上的记录自动作废（别拿过期的地址硬顶）。
enum FallbackMemo {
    struct Entry {
        var kind: FallbackKind
        var url: URL
        var pick: CloudLibrary.Node?
        var at: Date
        var fresh: Bool { Date().timeIntervalSince(at) < 6 * 3600 }
    }

    private static var map: [String: Entry] = [:]

    static func get(_ code: String) -> Entry? {
        let k = FreeSource.norm(code)
        guard !k.isEmpty, let e = map[k], e.fresh else { return nil }
        return e
    }

    static func set(_ code: String, _ entry: Entry) {
        let k = FreeSource.norm(code)
        guard !k.isEmpty else { return }
        map[k] = entry
    }

    static func clear() { map = [:] }

    /// 清掉某一部：色花堂那条是中字版的临时地址，不能存着下次直接用——
    /// 有效期短、还要带它自己的 Referer，存下来下次打开只会拿一条死链接干等。
    static func remove(_ code: String) {
        let k = FreeSource.norm(code)
        guard !k.isEmpty else { return }
        map[k] = nil
    }
}

/// 起播外壳：先把一张「极轻」的黑底页铺上来，等全屏转场这一帧过去，
/// 再把真正的播放页建出来。
///
/// 为什么这么做：11-24 连着两次异常退出都停在「点播放之后、播放页露面之前」。
/// 那一段里两件事挤在同一帧上——全屏转场的动画，加上一整页播放界面的首次布局。
/// 这台是 2017 款 iPad，主线程一口气顶不住，系统的看门狗五秒就判死。
///
/// 现在拆成两段：
/// · 第 0 段（转场那一帧）：只有一个黑底 + 一行字，布局几乎不花时间；
/// · 第 1 段（转场结束后 0.45 秒）：才建播放页、才去取流、才建内核。
/// 视觉上看到的还是「点下去就黑屏等画面」，但主线程不再在那一帧背一整页的活。
struct PlayerLaunch: View {
    let item: VideoItem

    /// 0 = 过渡页，1 = 播放页
    @State private var stage = 0
    @State private var work: DispatchWorkItem?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if stage == 0 {
                VStack(spacing: 12) {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .tint(Theme.gold)
                    Text("正在起播")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(Theme.dim)
                    Text("夜匣 " + PlayerScreen.buildTag)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(Theme.dim.opacity(0.55))
                }
            } else {
                PlayerScreen(item: item)
            }
        }
        .onAppear {
            NVTrace.mark("player-present", item.displayTitle)
            // 全屏转场这一帧先过去：把一个只画黑底和一行的页面交给转场，
            // 等它落定，再建播放页
            let w = DispatchWorkItem {
                NVTrace.mark("player-build", "转场已落定，开始建播放页")
                // 建页之前再放一次封面内存：转场这一小段时间里可能又解了几张图
                ImageStore.shared.trimMemory()
                // 这一进程已经占得很多了：起播直接按省内存档来，别再往里加
                let mem = NVTrace.footprintMB()
                if mem > 0, mem >= 850 {
                    PlayGuard.arm(true)
                    NVTrace.mark("play-mem-high", "起播前已占 \(mem)M，这一次走省内存档")
                }
                // 绝对占用不高、系统给的额度却快没了（老机型上常见）：
                // 一样按省内存档起步，别等它被收掉才发现。
                let avail = NVTrace.availableMB()
                if avail > 0, avail < 420, !PlayGuard.slim {
                    PlayGuard.arm(true)
                    NVTrace.mark("play-mem-low", "起播前只剩 \(avail)M 余量，这一次走省内存档")
                }
                stage = 1
            }
            work = w
            let stageDelay: Double = PlayGuard.slim ? 0.75 : 0.45
            DispatchQueue.main.asyncAfter(deadline: .now() + stageDelay, execute: w)
        }
        .onDisappear {
            work?.cancel()
            work = nil
        }
    }
}

struct PlayerScreen: View {
    let item: VideoItem

    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    @StateObject private var engine = PlayerEngine()
    /// 已经不再相信「片里自带中文」这个判定了（那条轨是空的 / 名不副实）
    @State private var ignoreEmbeddedClaim = false
    /// 控制条先不建。老机型上它是一整块两百多行的重视图，跟画面层挤在同一帧里，
    /// 起播那一下内存峰值会顶到系统上限（留痕：player-body 之后 1.76 秒进程就被收掉）。
    /// 现在等首帧落定（见 onAppear）再亮出来。
    @State private var controlsVisible = false
    /// 整棵播放页要不要建。首帧先只铺黑底（见 bootVeil）：
    /// 转场那一帧就把控制条 / 面板 / 手势层 / 封面全建出来，老机型背不动，
    /// 系统会直接把进程收掉——留痕停在 player-body 之后、player-appear 之前（2026-11-24 实测）。
    @State private var uiReady = false
    /// 335：第二波。手势层（那一大坨手势）先不建，等画面层稳住半秒再挂。
    /// 334 的留痕把死点锁在 ui-build-start 之后、ui-build-done 之前的那一下，
    /// 也就是「整棵树一次性建完」这一下；先把手势层这一坨摘出去，看它是不是凶手。
    @State private var layerB = false
    /// 337：轻量播放页。上一次是被信号打死在「建树」那一段（.ips 里是主线程栈溢出），
    /// 这一轮就先只挂画面 + 细进度 + 返回键，完整控制条用那颗键手动升上去。
    /// 开关存在 NVLiteUI 里，跨进程有效；完整版撑过 8 秒才会被收掉。
    @State private var liteUI: Bool = NVLiteUI.on
    /// 起播那几秒左上角显示构建号：出问题时截个图，一眼就知道装的是哪一版。
    /// 以前连着几轮都在拿旧版的截图推新代码，白折腾。
    @State private var showBuildTag = true
    /// 屏幕上那一行「正在搜字幕 / 正在认厂牌 / 正在匹配 37%」。
    /// 只在字幕这条路真跑起来时才有值，出结果后留几秒再消失。
    @State private var liveStage: String?

    /// 构建号：画面角标和诊断面板共用一份，别两处各写一遍
    static var buildTag: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "v\(v) (\(b))"
    }
    @State private var hideWorkItem: DispatchWorkItem?
    /// 控制条收起后底部那条细进度条是不是还亮着。
    /// 以前这条是常显的，看片时画面下沿永远压着一条线和两个时间；
    /// 现在跟着控制条一起收，点画面 / 从底部上划立刻回来。
    @State private var miniBarVisible = true
    @State private var miniBarHideWork: DispatchWorkItem?
    @State private var scrubbing = false
    @State private var scrubTime: Double = 0
    /// 进度条粗细（设置里能调，播放页的设置面板里也能当场调）
    @State private var barSize: KernelSettings.BarSize = KernelSettings.barSize
    @State private var showSpeedMenu = false
    @State private var showOptions = false
    /// 控制条「音轨」按钮弹出的音轨选择面板
    @State private var showAudioPanel = false
    /// 控制条「画质」按钮弹出的画质面板（115 的各档 + 原档）
    @State private var showQualityPanel = false
    @State private var qualityOptions: [QualityOption] = []
    @State private var qualityNote = ""
    @State private var qualityBusy = ""
    @State private var qualityPickcode = ""
    /// 正在换哪一档（行上转圈用）
    @State private var qualityPicking = ""
    /// 试原档那一趟的令牌：换了档、退了档就作废，免得旧计时器回来乱动画面
    @State private var qualityTrialToken = 0
    /// 试原档失败时退回用的那一条
    @State private var qualityBackURL: URL?
    @State private var qualityBackAt: Double = 0
    /// 画质面板上照实写一句「115 这次到底给了什么」——只有 480 的时候，
    /// 人得能一眼看出是它手里没有更高的，还是它手里有、我们没取到
    @State private var qualityAnswer = ""
    /// 面板里「重问 115 档位」那颗按钮的转圈
    @State private var qualityReloading = false

    /// 起播后自动往上爬一档
    @State private var ladderPick = ""
    @State private var ladderBusy = false
    /// 这一趟只爬一次，别来回换
    @State private var ladderTried = false
    @State private var ladderTargetName = ""
    @State private var remoteSub: String?
    /// 字幕（全分区共用一套：自动匹配 → 校验 → 挂上）
    @State private var subConf: Int = 0
    @State private var subNote: String = ""
    @State private var subBusy = false
    /// 这次匹配是什么时候开始的：卡太久就判它废了，别让按钮看着像没反应
    @State private var subBusyAt: Date?
    @State private var subMissed = false
    @State private var showSubPanel = false
    @State private var subQuery = ""
    @State private var subTip: String?
    @State private var subOff = false
    /// 115 网页播的实时进度（秒）。网页层铺在最上面，内核自己的进度是空的，
    /// 只有页面里的 video 知道播到哪——这一份专门用来画那条进度条。
    @State private var web115Cur: Double = 0
    @State private var web115Dur: Double = 0
    /// 115 内核播只剩一条控制条：页内那个 video 的系统控件已经关掉，
    /// 暂停 / 拖进度全走这一条。拖动时本地先跟手，松手才真跳。
    @State private var web115Paused = false
    @State private var web115BarVisible = true
    @State private var web115Scrubbing = false
    @State private var web115ScrubTo: Double = 0
    @State private var web115SeekToken = 0
    @State private var web115SeekTo: Double = 0
    @State private var web115PlayToken = 0
    @State private var web115HideWork: DispatchWorkItem?
    /// 115 网页播时，控制条收起后底部那条细线是不是还亮着（跟内核那条一个规矩）
    @State private var web115ThinVisible = true
    @State private var web115ThinHideWork: DispatchWorkItem?
    /// 已经等过一轮「内核把字幕轨道表报出来」。只等一次，别每次补查都干等四秒
    @State private var tracksWaited = false
    /// 这条字幕是你自己手动挂的（导入文件 / 面板里搜出来的）：
    /// 片子自带中文轨那条规则只拦「自动挂」，你点的就留着
    @State private var manualSub = false
    /// 流地址定下来之后，有没有补查过一次字幕
    @State private var subRetriedAfterResolve = false
    /// 内核报出真实时长之后，有没有拿它补查过一次字幕
    @State private var subRetriedWithDuration = false
    /// 上一次已经按哪条字幕设过偏移。换字幕时要重新按新的那条设，
    /// 不然上一条的偏移会串到这一条上。
    @State private var lastOffsetPath = ""
    /// 字幕对时：正数 = 字幕往后推（人还没开口就有字，就是字幕跑早了，往 + 调）。
    /// 挂在「这部片」上记，不按每次新生成的临时文件名记——以前那套重开一次就归零了。
    @State private var subOffsetSec: Double = 0
    /// 当前字幕原文 + 网页播放层用的 cues
    @State private var subText: String = ""
    /// 现在挂着的这条外挂字幕本身是不是中文（是的话就不用再听了）
    @State private var subIsChinese = false
    /// 本地已有字幕的体检结果：能不能撑到片尾。半份存档以前被当成整片挂上，
    /// 后面那一个小时屏幕上就是空的——这是「丢字幕」最硬的一个来源。
    @State private var localSubHealth: SubtitleHealth?
    /// 本地那条字幕覆盖不到片尾时，只提示一次
    @State private var localSubHandedOver = false
    @State private var webSubCues: String = "[]"
    @State private var toast: String?
    @State private var cloudURL: URL?
    @State private var cloudError: String?
    /// 115 说这个号要验证（code 911）：错误卡片换成「去 115 验证」
    @State private var cloudNeedsVerify = false
    @State private var show115Verify = false
    @State private var cloudResolving = false
    /// 这一趟取地址是什么时候开始的：超过 25 秒就按「卡住」算，
    /// 不然网络那边一直不回，「重试」会被 cloudResolving 静默挡掉（点了没反应）
    @State private var cloudResolveAt: Date?
    /// 免登录那条流：公开源上同一部片的地址。这条通了就不碰 115 登录。
    @State private var freeURL: URL?
    @State private var freeHit: FreeSource.Hit?
    @State private var freeTrying = false
    @State private var freeNote = ""
    /// 115 这份登录态还算不算数：本地写着「已登录」但 115 已经说失效时也算失效。
    /// 判播放能不能走 115，一律看这个，不看 isLoggedIn。
    private var cloudLoginBroken: Bool { !Cloud115AutoLogin.shared.ready }
    @State private var diagText: String = ""
    /// 取证这个动作本身要发几次网络请求，同一轮失败里只跑一次就够
    @State private var evidenceBusy: Bool = false
    /// 中转自检结果：从内核那条本地地址真走一遍「清单→子清单→首段」
    @State private var relayCheck: String = ""
    @State private var showDiag = false
    /// 黑屏自救：画幅一直是 0 的时候计秒（进度那条看门狗对这种「压根没解出帧」不生效）
    @State private var blackTicks = 0
    /// 黑屏自救已经兜过一轮了吗（第二轮不再换源，直接把诊断摊开）
    @State private var blackRescued = false
    @State private var showCloudLogin = false
    @State private var liveURL: URL?
    /// 这条流是什么时候换回来的。分片 URL 里带 t= 签名时间时以它为准，
    /// 读不出来就按这个时刻算年龄，用来判断「手上这条是不是签太久了」。
    @State private var liveURLAt: Date?
    @State private var liveError: String?
    @State private var liveDiag: String = ""
    @State private var usedStationList = false
    @State private var liveTried = false
    @State private var liveQuality: String?
    @State private var autoRetried = false
    /// 115 这条：清单通了、可本机没提前验通分片。这种时候探针不许下最终判决，
    /// 先让播放内核自己拉（内核不带 Range、不带 115 的 cookie，常常它反而能拉通）
    @State private var cloudUnverifiedStream = false
    /// 已经让内核白试过一回了，别再拖
    @State private var cloudUnverifiedTried = false
    /// 站上直链这类「没有别的源可换」的流：探针没验通时，允许把这条流原样交给内核真拉一次。
    /// 只给一次，拉不动就照旧进兜底链，不会打转。
    @State private var plainUnverifiedTried = false
    /// 这条片已经换过几条新流。115 的签名一分钟就过期，真过期了换一条就好；
    /// 但要是一直换还是取不动，就说明不是签名的事，别再拿它当提款机反复打接口。
    @State private var cloudRefreshCount = 0
    @State private var cloudRefreshAt: Date?
    /// 自动换流的记录。「一屏只给 3 次」对两小时的片子太抠了，改成时间窗限流：
    /// 10 分钟内最多 5 次，既防被片源站逗着来回换，又不至于看一半就再也不自救了
    @State private var autoRefreshAt: [Date] = []
    /// 内核连续报分片 403 的累计，攒够就换流
    @State private var forbiddenStreak = 0
    @State private var usedLocalList = false
    @State private var showWebFallback = false
    /// libmpv 一条画面都不出的时候，改用系统播放器放同一部（完全独立的一条链）
    @State private var showAVFallback = false
    /// 系统播放器那边回报的一句话（出画面 / 报错原因）
    @State private var avFallbackNote = ""
    /// 交给 missav 网站接管时用的页面：115 里没有这部，或者手上没存它的片源页，
    /// 就按番号现摸一条，存这儿
    @State private var missavWebURLOverride = ""
    /// 115 取不到原生流时的网页兜底（App 内的 WKWebView 跟扫码登录共用同一份 cookie）
    @State private var show115Web = false
    /// 欧美区：115 原档直链没给、全网欧美站也还没轮到之前，先拿 115 自己的网页播放器顶一次。
    /// 只顶一次，避免直链和网页来回踢
    @State private var westWebTried = false
    /// 115 浏览器播这一级已经试过并且挂过了：别在同一个坑里来回试，
    /// 这一级算走完，往下交给 missav
    @State private var web115Failed = false
    /// 这一页是按游客身份开的（没登录态 / 开了免登录优先）：不灌登录 cookie
    @State private var web115Guest = false
    /// 这一部片 115 那页总共挂过几次。挂到第二次就说明 115 和 missav 在互相踢皮球，
    /// 直接收手给结论，不让你看着屏幕来回跳
    @State private var web115FailCount = 0
    /// 浏览器播用哪个 115 文件：115 条目是自己，别的分区从库里按番号找出来
    @State private var web115Pick: String = ""
    /// 115 网页播的第二条地址：原档 MP4 直链（清单取不到时页面自己换上这一条）
    @State private var web115Alt: String = ""
    /// 115 的网关已经按住原生这条路（403 空包）——本片这轮就别再拿直链空转了。
    @State private var westNativeKnownBlocked = false
    /// 115 浏览器播从哪一秒接着放：原源看到一半挂了，切过去别从头再来
    @State private var web115StartAt: Double = 0
    /// 115 页面重载令牌：登录完了 / 需要再试一次时 +1，页面就从当前位置重开一遍
    @State private var web115ReloadToken = 0
    /// 内核播页面最近的探测结论（115 原档接口 HTTP 码 / 播放器错误码）。
    /// 只进诊断面板：115 到底在哪一步把这部拦了，有这一行才说得清。
    @State private var web115DiagNote = ""
    /// 页内最近几条结论（只留最后四条，按顺序看就是一条链路）：
    /// 以前只留最后一句，于是面板上永远只有一个「原档接口 HTTP 200」，
    /// 到底出没出画面反而看不出来。
    @State private var web115DiagLog: [String] = []
    /// 页面此刻的真实状态：readyState / 分辨率 / 放的是清单还是原档。
    /// 每秒由页内 video 自报一次，只在诊断面板里显示。
    @State private var web115PageState = ""
    /// 页内 video 的 readyState（2 以上才算真有当前帧）和画面宽高
    @State private var web115ReadyState = 0
    @State private var web115VideoWidth = 0
    /// 内核播里画面是真出来了（不是「地址拿到了」）
    private var kernelShowsPicture: Bool {
        show115Web && web115ReadyState >= 2 && web115VideoWidth > 0
    }
    /// 这一部在内核播里试过几次。以前失败一次就永久封死，
    /// 于是「点多少次重试都是同一屏」——现在给足次数，每次重开都换一条时间戳重拉。
    @State private var web115Attempts = 0
    /// 用户自己点过「重新取 115 直链」：清掉内核播的失败态，允许它再试
    @State private var web115UserRetried = false
    /// 专线这条会话整条没接住（所有上游都取不到清单）：记住它，解析地址时直接走原路。
    /// 内核手里那条 127.0.0.1 地址会一直 502，不主动换掉就是全黑屏。
    @State private var lineDownSid: String?
    /// 网页兜底那条路上自动配好的中文字幕
    @State private var web115Sub: String = ""
    @State private var web115SubBusy = false
    /// 欧美区 / 115 库：115 网页播没画面时，已经回头试过一次原档直链了（只试一次，别来回踢）
    @State private var westDirectRetried = false
    /// 欧美区：115 直链没接住时，已经清缓存重要过一次（115 的签名 / CDN 线路偶尔抽，
    /// 重取一条常常就通了。只重取一次，不行才进兜底链）
    @State private var westStreamRetried = false
    /// 欧美区自动重取直链的次数：只在自动兜底时累加，防止网络反复抽时无限重取；
    /// 用户自己点「重新取 115 直链」会清零。
    @State private var westRefillCount = 0
    /// 欧美区：这一部已经去色花堂问过同片中字版没有（一部只问一趟，别来回翻站）
    @State private var shtFor = ""
    /// 已经成功换成色花堂那条中字流了：换了之后就别再让 115 那几条路把它顶掉
    @State private var shtApplied = false
    /// 色花堂这一趟的结论（一句话），诊断面板里直接看
    @State private var shtNote = ""
    /// 本片在网盘里那个文件的真名。比对就是拿它去的，诊断面板里也列出来
    @State private var shtFileName = ""
    /// 内容比对正在跑（一部只跑一趟）
    @State private var shtBusy = false
    /// 比对出来的那一条（按钮要拿它去切）
    @State private var shtOfferBest: SehuaContentMatch.Candidate?
    @State private var shtOfferLink: SehuaPlaySource.Link?
    @State private var shtOfferLeads: [String] = []
    /// 顶部条这一行写什么 / 给哪颗按钮（switch / copy / revert / 空）
    @State private var shtBarText = ""
    @State private var shtBarKind = ""
    /// 切到色花堂之前那条流，随时能切回来
    @State private var shtRevertKind: FallbackKind = .none
    @State private var shtRevertURL: URL?
    @State private var shtRevertHeaders: String?
    @State private var shtRevertPick: CloudLibrary.Node?
    @State private var shtCanRevert = false
    /// 原版片长：切过去之后用它核对「接上的是不是同一部」
    @State private var shtExpectDuration: Double = 0

    // 断流自愈：播着不动就自己换一条新流，从当前位置接着播
    @State private var sessionID = 0
    @State private var resumeAt: Double = 0
    @State private var stallTicks = 0
    @State private var lastPos: Double = -1
    /// 本地已有字幕的候选表。
    /// 以前这一份是直接在 body 里调 `SubtitleStore.candidates(for:)` 现算的：
    /// 那函数要列目录、还要把每个字幕文件整份读出来判中文。body 在播放中
    /// 每 0.4 秒跟着进度重算一次，等于反复扫盘读文件，全压在主线程上——
    /// 起播那几秒本来就要建内核，再叠这一层，看门狗很容易判死。
    /// 现在起播时在后台算一次，结果放这儿给内核用。
    @State private var localSubCandidates: [String] = []

    // 黑屏自查：有没有画面、要不要换解码、探针问了什么
    @State private var frameCheck: DispatchWorkItem?
    /// 首帧自查里「一直缓冲」又等了几轮：等太久说明这条流就是出不来画面
    @State private var firstFrameBufferWaits = 0
    @State private var showDiagPanel = false
    /// 网络自检：把 DNS / TCP 443 / TLS+HTTP 三段分开量一遍。
    /// 「所有片都没画面」时，这是唯一能把「域名解析不了、端口连不上、握手被掐、只是慢」
    /// 四件事分开的东西——光看内核日志这四种长得一模一样
    @State private var netCheckLines: [String] = []
    @State private var netCheckRunning = false
    @State private var netCheckDone = false
    @State private var reconnecting = false
    @State private var watchdog: Timer?

    // 原站页直链解析：全网无码那些「只能内嵌网页」的条目，解开原站的播放服务器，
    // 拿到真正的 mp4 就切内核硬解，省掉那一堆广告 iframe
    @State private var embedResolved: URL?
    @State private var embedQuality = ""
    @State private var embedVia = ""
    @State private var embedNote = ""
    @State private var embedResolving = false
    @State private var embedTried = false
    /// 原站页里那几台播放托管站：直链解不出来时，直接顶层打开它们播，能全屏
    @State private var embedMirrors: [URL] = []
    @State private var pickServer = false
    @State private var mirrorURL: URL?

    // 三级兜底：原源播不了 → 115 网盘里同一番号 → missav 上同一番号。
    // 这条链是自动走的，走的哪一级在标题旁边标出来，你一眼能看见现在看的是谁家的流。
    @State private var chainKind: FallbackKind = .none
    @State private var chainURL: URL?
    @State private var chainPick: CloudLibrary.Node?
    /// 第四级（全网免账号站）那条流要带的头：UA + 来源页 + 站给的 cookie
    @State private var chainWebHeaders: String?
    @State private var chainWebHit: FreeWebHit?
    @State private var chainBusy = false
    /// 已经试到第几级：0 还没试 / 1 试过 115 / 2 试过 missav
    @State private var chainStep = 0
    @State private var chainNote = ""
    /// 115 里这一部的 pickcode。别的路全断了，就上 115 自己的播放器，用 App 那份登录播
    @State private var pending115Pick = ""
    /// 这一部两级都试完了：别再让界面上的按钮 / 回调把它重新拉起来，
    /// 否则一次播不了会连着去 missav 抓好几遍
    @State private var chainDone = false
    /// 首帧自查已经触发过兜底没有（同一轮别重复兜，免得来回拉三次流）
    @State private var firstFrameRescued = false
    /// 普通直链条目原地重连的次数：先给一次机会，第二次起才换源
    @State private var plainReconnects = 0
    @State private var plainReconnectAt: Date?

    /// 现在这条流是不是走本机中转（127.0.0.1）。
    /// 走了中转就一个 115 的头都不用带：中转那头自己带着原身份去取，
    /// 而且内核的 UA 一过逗号就被切残，带了反而更容易坏事。
    private var cloudViaRelay: Bool {
        if chainURL?.host == "127.0.0.1" { return true }
        if cloudURL?.host == "127.0.0.1" { return true }
        return false
    }

    /// 送进播放内核的请求头。片源站的清单和分片都要带登录态，
    /// 不带就会被 302 到登录页、内核读到的是网页，报「不是视频格式」。
    /// 注意：mpv 用逗号切分多个头，所以值里不能出现逗号。
    private var liveHeaders: String? {
        if cloudViaRelay { return nil }
        // 兜底换上来的源：头必须跟着换，拿 115 的 cookie 去拉 missav 的分片就是 403
        switch chainKind {
        case .cloud:  return Cloud115.shared.playbackHeaders
        case .missav: return MissAVSource.shared.mpvHeaders
        case .web:    return chainWebHeaders ?? MPVHeader.field("User-Agent", FreeWebSource.playUA)
        case .west:   return chainWebHeaders ?? MPVHeader.field("User-Agent", FreeWestSource.playUA)
        case .live:   return MPVHeader.field("User-Agent", RealtimeSource.ua)
        case .none:   break
        }
        // 从原站页解出来的直链（vsembed / javtiful 那两家 CDN）：认 UA 就行，
        // 别带 115 或片源站的 cookie，带了反而被判成盗链
        if embedResolved != nil {
            return MPVHeader.field("User-Agent", EmbedUA.player)
        }
        // 免登录那条走的是公开源（surrit 这类 CDN），认 missav 的来源页，不认 115 的登录态
        if freeHit != nil || item.tags.contains("免登录") { return MissAVSource.shared.mpvHeaders }
        if isMissAV { return MissAVSource.shared.mpvHeaders }
        return isCloudItem ? Cloud115.shared.playbackHeaders : nil
    }

    private var playURL: URL? { store.playURL(for: item) }

    /// 本地文件（导入进 App、或者从「文件」里直接打开的那部）。
    /// 本地片跟网上流是两套东西：不用探针、不用换源、不用看门狗，
    /// 内核直接把文件读出来解就行——以前把它们混在同一条流程里，
    /// 探针拿 file:// 去请求必然失败，接着就把它当成「这条流废了」去 115 / 外站找同一部，
    /// 表现就是本地片点开转半天、或者莫名其妙跳到别的源上。
    private var isLocalItem: Bool { item.source == "local" }
    private var embedURL: URL? { item.isEmbedOnly ? URL(string: item.embedURL) : nil }
    /// 片源站那份「可续期地址」已经跟着源一起下线了。
    /// 留着这个名字是因为播放器里处处在问「这条流能不能自己续」——
    /// 现在答案恒为否，那些分支自然落空，走 115 / missav / 全网那几条真在的源。
    private var renewable: Bool { false }
    /// missav 那条源：片单里带现成地址，失效了就去片源页重新抓
    private var isMissAV: Bool { item.source == "missav" }

    /// 欧美区：所有欧美片。没有番号，封面在 /eu/，或者挂着欧美 tag / 落在欧美专区里。
    /// 按你的要求：欧美片区一律走 115 直链播。
    /// 这里特意不按 source 卡——片单里欧美条目的 source 不一定是 "115"，
    /// 一卡就会漏到 missav / 全网源那两级去，那两条对欧美片基本是白跑（转半天再黑屏）。
    private var westZone: Bool {
        if item.coverPath.hasPrefix("/eu/") { return true }
        if item.label.contains("欧美") { return true }
        return item.tags.contains { $0.contains("欧美") }
    }
    /// 要不要去色花堂比同一部的中字版：欧美区都算；另外站上那批「纯英文名的 115 条目」
    /// 也算——知名女优 / MELISSA / MILFY 那几类封面没落在 /eu/ 下、标签只有女优名，
    /// 但片子本身就是欧美片。日系那批标题带假名汉字，不掺和。
    private var compareZone: Bool {
        if westZone { return true }
        guard item.source == "115" else { return false }
        if !item.studio.isEmpty { return true }
        let t = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !SehuaContentMatch.containsCJK(t) else { return false }
        return t.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).count >= 2
    }

    /// 欧美区不走外部片源：直链优先（本机内核硬解），原生这条路被 115 网关按住时
    /// 改由「115 内核播」放同一部（见 westKernelPlay）。missav、全网欧美站、
    /// 色花堂换流一律不参与——那才是真的换源。
    private var westDirectOnly: Bool { westZone }

    /// 播不动时还有救的路子（115 也能清缓存重取一条新流）。
    /// 「播不出来」这件事不分哪种源：站上直链、内嵌页、外站源一样会失效，
    /// 所以它们都进这套自愈 + 兜底，不再只有特定几类片子才有人管。
    private var canReflow: Bool {
        renewable || isMissAV || isCloudItem || freeHit != nil || embedResolved != nil
            || chainKind != .none || item.isNativePlayable || item.isEmbedOnly
    }

    /// 原源自己还有没有现成的补救路子（重取签名、重解直链、换免登录源、回帖子页找）。
    /// 一条都没有的普通直链条目，失败就直接进兜底链，不在原地空转。
    private var hasOwnRepairPath: Bool {
        renewable || isMissAV || isCloudItem || freeHit != nil || embedResolved != nil
            || item.source == "wumaweb"
    }

    /// 这部是 Lada / LTX 那批无码破解：有公开源就先用公开源，不登 115 也能看
    private var freeZone: Bool {
        FreeSource.isFreeZone(tags: item.tags, cat: item.label)
    }
    /// 「4K 原档」那一区：画质优先，登着 115 就直接走原档，免登录只当兜底
    private var is4KZone: Bool { item.label.contains("4K") }
    /// 只有「没登 115」时才让公开源打头；登着 115 一律 115 原档优先
    /// 登录态不认了就别死磕 115：先走公开源，能免登录播就直接播。
    /// 以前只看 isLoggedIn，115 已经判失效时还往 115 上撞，一路撞到黑屏。
    private var freeFirst: Bool { freeZone && !is4KZone && cloudLoginBroken }

    /// 该不该先问 115 要：登着 115、库也扫过、这是日本无码破解那批
    private var wantsCloudFirst: Bool {
        guard !cloudLoginBroken, CloudLibrary.shared.count > 0 else { return false }
        guard !westZone, !item.code.isEmpty else { return false }
        // 三大日本区（Jasna / LTX / MissAV）现在站上那几条流基本都死了，
        // 而这三批片子在你自己的 115 里大多有同一部——所以只要有番号，
        // 就先去 115 里对一部：对上了直接用 115 那套播放器，别再等站上黑屏。
        let jp = item.tags.contains("Jasna无码破解") || item.tags.contains("LTX无码破解")
            || item.tags.contains { $0.contains("无码破解") }
        // ⚠️ MissAV 专区**不算**在这一条里：用户的口径是「这一区播放线路只走 missav
        // 网站的线路，不能播就自动切它网站上另一条能播的」。以前这里把 missav 也
        // 一并丢给 115，点开一部 missav 的片先去网盘里找、找不找得到都先等一轮；
        // 现在 missav 只走它自己的源（见 runMissAVOnlyChain）。
        if item.source == "missav" || item.tags.contains("MissAV") { return false }
        return jp && chainKind == .none
    }

    /// 115 里已经扫到同一部：先取它那条流，取到了就顶上，取不到安静地留在原源
    private func preferCloudFirst() async {
        guard chainKind == .none, chainURL == nil else { return }

        // ① 扫过的库里已经对上这部：老路子，先取 115 原档直链
        if let node = findIn115() {
            flash("115 里有这部，先取 115 原档…")
            if let url = await cloudStream(node) {
                applyChain(.cloud, url: url, pick: node)
                flash("115 原档 · 已切到网盘源")
                return
            }
            // 直链没给（风控 / 还没转码）：直接交给 115 自己的播放器，
            // 走 App 里那份登录，常常照样能看
            if engine.probeReachable == false || chainKind == .none {
                web115Pick = node.id
                if open115WebPlayer("115 直链没给，改用 115 播放器播") { return }
            }
            return
        }

        // ② 库里还没索引到（刚丢进那个文件夹、还没扫）：去 115 里按番号搜一次。
        //    三区现在站上的流基本都死了，这一步是它们能不能看的关键。
        guard Cloud115.shared.isLoggedIn else { return }
        guard let pick = await findIn115Online() else { return }
        pending115Pick = pick
        flash("115 里搜到了这部，用 115 播放器开…")
        // 已经转好码的直接开网页播（最稳），没转码才回头试直链
        if await Cloud115.shared.hasPlayableHLS(pickcode: pick),
           open115WebPlayer("115 里搜到这部，用 115 播放器播") {
            return
        }
        if let url = try? await cloudStream(pickcode: pick, skipCache: true) {
            applyChain(.cloud, url: url, pick: findIn115())
            flash("改走 115 原档直链，接着播")
            return
        }
        _ = open115WebPlayer("115 里搜到这部，用 115 播放器播")
    }

    /// 扫过的库里没对上这部时，直接去 115 搜一次：没扫库、刚下完的新片也能落到浏览器播
    private func findIn115Online() async -> String? {
        guard Cloud115.shared.isLoggedIn else { return nil }
        let raw = item.code.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        var keys: [String] = []
        if !raw.isEmpty { keys.append(raw) }
        if title.count >= 6 { keys.append(title) }
        for k in keys {
            guard let files = try? await Cloud115.shared.searchFiles(keyword: k, limit: 60) else { continue }
            let videos = files.filter { $0.isVideo }
            if !raw.isEmpty {
                let target = FreeSource.norm(raw)
                for f in videos {
                    let n = FreeSource.norm(f.code)
                    guard !n.isEmpty else { continue }
                    if n == target || n.contains(target) || target.contains(n) { return f.pickcode }
                }
            }
            if title.count >= 6 {
                let key = CloudLibrary.searchKey(title)
                for f in videos {
                    let k2 = CloudLibrary.searchKey(f.name)
                    guard k2.count >= 6 else { continue }
                    if k2.contains(key) || key.contains(k2) { return f.pickcode }
                    if k2.count >= 8, key.count >= 8, k2.hasPrefix(String(key.prefix(8))) { return f.pickcode }
                }
            }
        }
        return nil
    }

    /// 这部在 115 里的 pickcode：115 片库出来的条目自带（item.id 就是 pickcode，
    /// 不用再查库），别的分区按番号 / 片名在扫过的库里对一部。
    private var cloudPickcode: String {
        if item.source == "115", !item.id.isEmpty { return item.id }
        if !pending115Pick.isEmpty { return pending115Pick }
        return findIn115()?.id ?? ""
    }

    /// 这部能不能在 115 自己的播放器里播。
    /// 不再要求登录：免登录模式下先按游客身份播，通不通由 115 说了算，
    /// 客户端这边不再替它把门关上。
    private var canPlayIn115Web: Bool {
        !cloudPickcode.isEmpty
    }

    /// 别的路全断了：只要 115 里有这部，就直接用 115 自己的播放器播这一部。
    /// 不取直链、不靠签名，走的是 App 里那份登录，115 风控拦直链也照样能看。
    /// 返回 false 表示这条路也走不了（115 没登录 / 库里没对上这部）。
    @discardableResult
    private func open115WebPlayer(_ note: String) -> Bool {
        // 欧美区已经定死只走 115 直链：网页播这一级不再参与，
        // 所有「直链没给就开网页播」的老调用点到这儿自然落空，往下走直链重取。
        if westDirectOnly { return false }
        let pick = cloudPickcode
        guard !pick.isEmpty else { return false }
        web115Pick = pick
        pending115Pick = pick
        web115Alt = ""            // 别的区不预置原档，免得把上一部片留下的地址带过来
        web115Alt = ""            // 别的区不预置原档，免得把上一部片留下的地址带过来
        engine.state.failed = nil
        web115Failed = false
        // 有没有登录态都开：没有就按游客身份开这一页（一个 115 登录 cookie 都不灌），
        // 让 115 自己决定放不放——公开的那批直接就能播。
        web115Guest = !Cloud115.shared.isLoggedIn
        // 原源看到一半挂了：切到 115 从刚才那一秒接着看，别从头再来
        web115StartAt = max(engine.state.time, store.record(for: item)?.position ?? 0)
        // 单线路铁律：网页播接手之前，先把原生内核这条彻底停掉，
        // 顺手把 missav 网页那层关掉——屏幕上只允许一个播放器在跑。
        showWebFallback = false
        missavWebURLOverride = ""
        stopWatchdog()
        engine.stopNativePlayback()
        show115Web = true
        chainDone = true
        loadWeb115Subtitle()
        flash(web115Guest ? "按免登录身份开 115 播这一部…" : note)
        return true
    }

    // MARK: - 欧美区：115 只认浏览器那条网络栈

    /// 原生这条路（App 自己的请求 / 本机中转）是不是已经被 115 的网关按住。
    ///
    /// 现在 115 对 URLSession 发来的取流请求回 `403 · text/plain · 0 字节`，
    /// 转码清单和原档直链一起挡；同一份登录态、同一条地址，交给浏览器内核去取就 200。
    /// 这一条就是那个分水岭：探到 403 空包，就别再把死地址交给播放内核空转三十秒。
    private func westNativeBlocked(_ url: URL) async -> Bool {
        let note = await Cloud115.shared.probeAddress(url)
        guard Cloud115.isBlockedNote(note) else { return false }
        westNativeKnownBlocked = true
        Cloud115.nativeBlockedThisRun = true
        return true
    }

    /// 终态门禁：手上这条地址（可能是本机中转那条 127.0.0.1）现在探一次。
    ///
    /// 244 只拦了「主取流」那一处，重取、诊断兜回来那两条路都没拦——
    /// 结果就是屏幕上那条 403 空包地址照样塞给播放内核，白等十几秒再弹错误卡。
    /// 这里做成一个入口，凡是准备交给播放器的 115 地址都过它一遍。
    private func addressBlocked(_ url: URL) async -> Bool {
        let note = await Cloud115.shared.probeAddress(url)
        guard Cloud115.isBlockedNote(note) else { return false }
        westNativeKnownBlocked = true
        Cloud115.nativeBlockedThisRun = true
        return true
    }

    /// 欧美区最后那一级：改由「115 网页内核播」放这一部。
    ///
    /// 为什么需要它：欧美区以前把网页播整级关掉了（只走 115 直链），可 115 现在
    /// 只给浏览器那条网络栈放流，原生请求一律 403 空包。于是「只走直链」的实际结果
    /// 是这一区一部都播不了，屏幕上只剩一句「这条流本身取不到」。
    /// 换的只是谁来发这个请求，片子还是 115 里同一部、同一个账号，不算换源。
    ///
    /// 返回 false 表示这部在 115 里没对上具体文件，调用方照原样往下走。
    @discardableResult
    private func westKernelPlay(_ why: String) async -> Bool {
        guard westDirectOnly else { return false }
        // 以前这里是 `!web115Failed`：只要挂过一次，这一部就再也进不来内核播，
        // 屏幕从此锁死在黑屏上——点多少次「重新取 115 直链」都是同一屏。
        // 现在按次数给机会，每次重开都换一条带时间戳的地址重拉。
        if web115Failed {
            guard web115Attempts < 3 else { return false }
            web115Failed = false
        }
        let pick = await resolve115Pick()
        guard !pick.isEmpty else {
            flash("\(why)，这部在 115 里没对上具体文件")
            return false
        }
        // 原档那条地址顺手先要到：原生探它必然 403，但地址本身是对的，
        // 交给页面当第二条就行。4K 刚离线完还没转码时，能放的反而是它。
        web115Alt = (await Cloud115.shared.rawOriginURL(pickcode: pick)?.absoluteString) ?? ""
        web115Pick = pick
        pending115Pick = pick
        web115Guest = !Cloud115.shared.isLoggedIn
        web115StartAt = max(engine.state.time, store.record(for: item)?.position ?? 0)
        web115ReloadToken += 1
        web115Attempts += 1
        web115DiagNote = ""
        web115DiagLog.removeAll()
        web115PageState = ""
        web115ReadyState = 0
        web115VideoWidth = 0
        engine.state.failed = nil
        liveError = nil
        cloudError = nil
        showWebFallback = false
        show115Web = true
        chainDone = true
        loadWeb115Subtitle()
        flash("\(why)，改由内核播这一部（还是 115 同一个文件）")
        return true
    }

    /// 115 浏览器播自己在那页里播挂了（清单取不到 / 分片断 / 二十秒没画面）。
    /// 这一级就算走完了，按你的规矩往下走：把这一部交给 missav 网站，
    /// 由它自己的播放器接手，不再弹「去 115 App 里搜」让人自己折腾。
    private func handle115WebFail(_ reason: String) {
        guard show115Web, !web115Failed else { return }
        web115Failed = true
        web115FailCount += 1
        // 原生那条路已经被 403 按住的时候，内核播是唯一还可能通的一条。
        // 它这一趟没起画面，就换一条地址再开一次（最多三次），
        // 而不是立刻判死、回头再被 403 挡一遍、最后把黑屏留在屏幕上。
        if westDirectOnly, westNativeKnownBlocked, web115Attempts < 3 {
            web115Failed = false
            web115ReloadToken += 1
            web115Attempts += 1
            web115DiagNote = ""
            web115DiagLog.removeAll()
            web115PageState = ""
            web115ReadyState = 0
            web115VideoWidth = 0
            show115Web = true
            chainDone = true
            engine.state.failed = nil
            flash("115 内核这一趟没起画面，换一条地址再试一次…")
            return
        }
        show115Web = false
        chainDone = false
        if chainStep < 1 { chainStep = 1 }     // 115 这级已经试过：下一站是 missav
        let why = reason.isEmpty ? "115 这条流没接住" : reason
        // 欧美区 / 115 库：115 网页播接不住（没转码 / 分片断 / 二十秒没画面），
        // 先回头走 115 原档直链——磁力离线的 4K 原档常常还没转码，网页播一定黑，
        // 但直链照样能拉。直链也拿不到才往下走。
        if directFirstZone, !westDirectRetried,
           !(westDirectOnly && westNativeKnownBlocked) {
            westDirectRetried = true
            Task { @MainActor in
                flash("115 网页这条没画面，改走 115 原档直链…")
                let pick = pending115Pick.isEmpty ? item.id : pending115Pick
                do {
                    let u = try await cloudStream(pickcode: pick, skipCache: true)
                    pending115Pick = pick
                    westWebTried = true
                    web115Failed = false
                    web115FailCount = 0
                    cloudURL = u
                    // 一定要走 applyChain：它会把 chainKind 从色花堂 / 全网站那几条
                    // 清成 .cloud，不然 resolvedURL 还认着那条已经死掉的 chainURL。
                    applyChain(.cloud, url: u, pick: findIn115())
                    flash("改走 115 原档直链，接着播")
                    return
                } catch {
                    proceed115WebFail(why)
                }
            }
            return
        }
        // 游客态（本机没登录态）：不拿登录当唯一出路，直接按顺序往 missav 走
        guard !web115Guest else {
            proceed115WebFail(why)
            return
        }
        // 先问一句 115「我这份登录还能用吗」：登录过期 / 被要求验证这两种情况，
        // 换 missav 常常也没这部，让你重新登一下就又能在这儿看，比瞎换源管用
        Task { @MainActor in
            let chk = await Cloud115.shared.checkLogin()
            if !chk.ok, chk.verdict == .expired || chk.verdict == .verify {
                web115Failed = false            // 留着这一页，登完接着用
                show115Web = true
                chainDone = true
                // 先让后台用包里那组账号自己登，实在没有账号才弹页面
                ask115Login("\(chk.message)，正在用这台设备存的账号重新登录…")
                return
            }
            proceed115WebFail(why)
        }
    }

    /// 欧美区 115 网页播这条走不通时，直接落到第三级「全网欧美站」。
    ///
    /// 以前这儿是接着往 missav 送：missav 上根本没有欧美片，结果就是
    /// 「交给 missav → 摸不到这部剧 → 把 115 那张黑页放回来」，
    /// 你看到的就是黑屏 + 一句「正在自动换 missav」然后就没有下文了。
    /// 欧美区真正的第三级是全网友好站，这一步必须真的走到。
    /// 欧美区没有「全网站」这一级（不换源）。万一还有老路径摸到这儿：
    /// 就地重取一条 115 直链，取不到就把原因摆出来，不落全网欧美站。
    private func westToThirdLevel(_ why: String) {
        web115Failed = true
        show115Web = false
        showWebFallback = false
        web115FailCount = 0
        chainDone = false
        // 原生这条路已经被 115 按住（403 空包）：再重取一次直链只是让人多等十几秒
        if westNativeKnownBlocked {
            // 原因别一律写成「还没转完」：没登录 / 页面里被 115 拦了，是另一码事，
            // 提示得能指到真该动手的那一步，不然怎么点都是同一句。
            var tail = "多半还没转完，过几分钟点「重新取 115 直链」再试一次。"
            if web115Guest {
                tail = "这一部要 115 登录态才给流，先把 115 登录上，再点「重新取 115 直链」。"
            } else if web115DiagNote.contains("HTTP 4") || web115DiagNote.contains("拒了") {
                tail = "115 那边这条流还是不给（\(web115DiagNote)），过几分钟点「重新取 115 直链」。"
            }
            liveError = "\(why)。115 这边整条只认浏览器内核，内核也试了 \(web115Attempts) 次没接住——" + tail
            return
        }
        flash("\(why)，重取一条 115 直链…")
        Task { @MainActor in
            if await backTo115Direct(why) { return }
            liveError = "\(why)。115 直链没接上，点下面「重新取 115 直链」再试一次。"
        }
    }

    /// 跳过 missav 这一级、直接落到下一级（全网欧美站 / 全网免账号站）。
    ///
    /// 两种片子才走这儿：① 欧美片——missav 上根本没有；② 115 库里的自制条目——
    /// 没番号也没片源页，missav 上同样搜不到。以前这两种都会被送去 missav，
    /// 拿回一张空页再把 115 那张黑页摆回来，屏幕上就只剩一句「交给 missav」。
    private func skipMissavLevel(_ why: String) {
        web115Failed = true
        show115Web = false
        showWebFallback = false
        web115FailCount = 0
        chainDone = false
        chainStep = max(chainStep, 2)
        flash(westZone ? "\(why)，改去全网欧美站找这部…"
                       : "\(why)，missav 上没有这部，改去全网源找…")
        Task { @MainActor in
            await runFallbackChain()
        }
    }

    /// 115 浏览器播确实接不住（登录也没问题）：这一部交给 missav 网站，
    /// 由它自己的播放器接手，不再弹「去 115 App 里搜」让人自己折腾。
    private func proceed115WebFail(_ why: String) {
        // 欧美区没有 missav 这一站，别往那儿送
        if westZone {
            westToThirdLevel(why)
            return
        }
        // 这部手上既没有番号、也没有 missav 的片源页：那一站上不可能有它。
        // 送过去只会拿回一张黑页，再补一句「missav 上也没摸到」——直接跳过这一级。
        if !canHandoffMissAVWeb {
            skipMissavLevel(why)
            return
        }
        // 115 和 missav 已经互相踢过一轮了：别再折腾，直接把结论摆出来
        if web115FailCount >= 2 {
            chainDone = true
            liveError = "\(why)。115 浏览器播和 missav 都接不住这部，换一部试试，或者过一会儿点「再找一次」。"
            flash("115 和 missav 都接不住这部")
            return
        }
        flash("\(why)，改由 missav 网站接着播…")
        Task { @MainActor in
            if await openMissavWebPlayer(note: "115 浏览器播没接住，已交给 missav 网站播") { return }
            // missav 那边也没摸到这部：把 115 那页放回来，至少它自己会把情况写在屏幕上
            web115Failed = true
            show115Web = true
            chainDone = true
            flash("missav 上也没摸到这部，先回 115 那边再挑一部")
        }
    }

    /// missav 那几台域名都试过了、页里的播放器还是起不来：
    /// 别让你对着一张黑页等，明说一句，同时把手上能走的路重新摆出来
    private func handleWebPageDead(_ why: String) {
        guard showWebFallback else { return }
        showWebFallback = false
        chainDone = true
        if canPlayIn115Web, !web115Failed {
            flash("missav 这几台域名都没起来，退回 115 浏览器播")
            _ = open115WebPlayer("改用 115 浏览器播")
        } else if Cloud115.shared.isLoggedIn, !web115Failed {
            // 库里没对上但可能 115 里有：在线搜一次，搜到就直接浏览器播
            Task { @MainActor in
                if let pc = await findIn115Online() {
                    pending115Pick = pc
                    if open115WebPlayer("missav 没起来，改用 115 浏览器播") { return }
                }
                flash("missav 这几台域名这次都没起来，稍后再点「再找一次」")
            }
        } else {
            flash("missav 这几台域名这次都没起来，稍后再点「再找一次」")
        }
    }

    /// 播不出时界面上该给的那颗兜底按钮：
    /// 115 里有这部 -> 115 浏览器播；没对上但能按番号搜 -> 去 115 里找这部；
    /// 115 里没有 -> 交给 missav 网站
    private var fallbackActionTitle: String? {
        // 欧美区只走 115 直链：这颗按钮就是重取一条直链，别写换源那套。
        if westDirectOnly { return "重新取 115 直链" }
        // MissAV 专区只用 missav 自己的源：兜底也只给这一条路，
        // 不把「用 115 浏览器播」摆在它前面（那不是这一区该走的源）。
        if isMissAV { return "回 missav 换一条源" }
        if canPlayIn115Web { return "用 115 浏览器播" }
        if Cloud115.shared.isLoggedIn,
           !item.code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || item.title.count >= 6 {
            return "去 115 里找这部"
        }
        if canHandoffMissAVWeb { return "交给 missav 网站播" }
        if !Cloud115.shared.isLoggedIn { return "登录 115" }
        return nil
    }

    /// 要登录的时候先让后台自己登，别一上来就把登录页糊人脸上。
    /// 只有包里连账号都没有、或者自动登录被关掉，才真的弹页面。
    private func ask115Login(_ note: String = "") {
        // 这个号开了短信验证：自动登这条路走不通，直接把登录页给他，让他自己过一次
        if Cloud115AutoLogin.shared.twoStep {
            flash(note.isEmpty ? "115 这个号开了短信验证：在登录页输一次短信码（或扫码一次）就好" : note)
            showCloudLogin = true
            return
        }
        if Cloud115Account.shared.hasSaved, Cloud115AutoLogin.shared.enabled {
            if !Cloud115AutoLogin.shared.running {
                Cloud115AutoLogin.shared.startNow()
            }
            flash(note.isEmpty ? "正在用这台设备存的账号登录 115，马上就好…" : note)
            return
        }
        showCloudLogin = true
    }

    private func fallbackActionTap() {
        if westDirectOnly {
            // 欧美区：只重取 115 直链这一条。清掉失败态、重新对一次真文件，
            // 拿一条新签发的直链接着播；不开网页播、不落全网欧美站。
            showWebFallback = false
            show115Web = false
            web115Failed = false
            web115FailCount = 0
            westDirectRetried = false
            westWebTried = false
            westStreamRetried = false
            westRefillCount = 0
            westNativeKnownBlocked = false   // 手动再试一次：重新探一遍（115 转完了可能就通了）
            web115Attempts = 0               // 内核播也重新给满次数（以前这里没清，等于一次就永久封死）
            web115DiagNote = ""
            web115DiagLog.removeAll()
            web115PageState = ""
            web115ReadyState = 0
            web115VideoWidth = 0
            web115UserRetried = true
            Cloud115.nativeBlockedThisRun = false   // 上面那条也一起清，重新从直链这条路探起
            firstFrameRescued = false
            chainDone = false
            chainStep = 0
            chainNote = ""
            liveError = nil
            cloudError = nil
            engine.state.failed = nil
            flash("重新取 115 直链…")
            pending115Pick = ""
            Task { @MainActor in
                let pick = await resolve115Pick()
                if !pick.isEmpty { pending115Pick = pick }
                await resolveCloud(fresh: true)
            }
            return
        }
        // MissAV 专区：这颗按钮只回 missav 换源，不去 115、不落全网站
        if isMissAV {
            chainDone = false
            liveTried = false
            autoRetried = false
            firstFrameRescued = false
            liveError = nil
            engine.state.failed = nil
            setLive(nil)
            flash("回 missav 换一条能播的源…")
            Task { await runMissAVOnlyChain(force: true) }
            return
        }
        if canPlayIn115Web {
            _ = open115WebPlayer("改用 115 浏览器播")
        } else if Cloud115.shared.isLoggedIn,
                  !item.code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || item.title.count >= 6 {
            // 扫过的库里没对上：去 115 在线搜一次，搜到了直接浏览器播
            Task { @MainActor in
                if let pc = await findIn115Online() {
                    pending115Pick = pc
                    if open115WebPlayer("115 里有这部，改用 115 浏览器播") { return }
                }
                if await openMissavWebPlayer() { return }
                flash("115 里没搜到这部，missav 那边也没接上")
            }
        } else if canHandoffMissAVWeb {
            Task { await openMissavWebPlayer() }
        } else if !Cloud115.shared.isLoggedIn {
            // 不直接把登录页弹出来：先用包里那组账号后台登，登不上再说
            ask115Login("正在用这台设备存的账号登录 115…")
        }
    }

    /// 这条地址是不是 missav 自己给的流。
    /// 站上片单里那批是本站代理地址（/msv/...），本机中转是 127.0.0.1——
    /// 这两种都不算 missav 的源，MissAV 专区不拿它们凑数。
    static func isMissAVOwnStream(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased(), !host.isEmpty else { return false }
        if host == "127.0.0.1" || host == "localhost" { return false }
        if let siteHost = URL(string: Defaults.site)?.host?.lowercased(), !siteHost.isEmpty {
            if host == siteHost || host.hasSuffix("." + siteHost) { return false }
        }
        return true
    }

    /// missav 的片源页，实在播不了就用网页那条兜底
    private var missavPageURL: URL? {
        guard isMissAV, !item.pageURL.isEmpty else { return nil }
        let p = item.pageURL
        return URL(string: SiteConfig.base("missav.hosts") + (p.hasPrefix("/") ? p : "/" + p))
    }

    /// 交给 missav 网站播时真正要打开的页面：优先用片单里存的片源页，
    /// 没有就用按番号现摸到那条
    private var missavWebPageURL: URL? {
        // 现摸到、验过能通的那条优先，其次是片单里存的
        if !missavWebURLOverride.isEmpty, let u = URL(string: missavWebURLOverride) { return u }
        return missavPageURL
    }

    /// 这一页在别的 missav 域名上的同一份地址：那个域名打不开就自动换下一个
    private func missavAlternates(_ page: URL) -> [URL] {
        guard let host = page.host?.lowercased(),
              MissAVSource.hosts.contains(where: { $0.contains(host) }) else { return [] }
        let path = page.path + (page.query.map { "?" + $0 } ?? "")
        return MissAVSource.hosts.compactMap { h in
            guard !h.contains(host), let u = URL(string: h + path) else { return nil }
            return u
        }
    }

    /// 能不能把这部交给 missav 网站：有片源页，或者有番号可以去它站上摸
    private var canHandoffMissAVWeb: Bool {
        if missavPageURL != nil { return true }
        return !item.code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 115 里没有这部（或者 115 也播不了）：把这一部交给 missav 网站，
    /// 由站上自己的播放器接手，不取直链、不猜签名
    @discardableResult
    private func openMissavWebPlayer(note: String = "115 里没有这部，交给 missav 网站播") async -> Bool {
        var page: URL?
        // 有片源页：几个域名自动验一遍，用能打开的那个，别死磕一个域名
        if isMissAV, !item.pageURL.isEmpty {
            page = await MissAVSource.shared.livePage(for: item)
        }
        if page == nil {
            let code = item.code.trimmingCharacters(in: .whitespacesAndNewlines)
            if !code.isEmpty { page = await MissAVSource.shared.resolvePage(forCode: code) }
        }
        guard let page else { return false }
        missavWebURLOverride = page.absoluteString
        engine.state.failed = nil
        // 单线路铁律：missav 站内播接手前，原生内核和 115 网页都先退场。
        // 以前这两层可以同时挂着，一部片两条线一起拉，带宽和声音都叠在一起。
        show115Web = false
        stopWatchdog()
        engine.stopNativePlayback()
        showWebFallback = true
        chainDone = true
        flash(note)
        return true
    }

    /// 手上这条流最多认多久。签名本身能撑十几小时，但播放中途过期最难受，
    /// 所以到点就提前换一条，不等分片 403。
    private static let liveMaxAge: TimeInterval = 30 * 60

    /// 这条流「签了多久」。探针实测的第一个分片签名最准——m3u8 地址本身常常
    /// 不带 t=，那样只能按取回时刻算，会永远显示「刚换的」，实际分片早过期了
    private var liveAge: TimeInterval? {
        if let a = engine.probeSignatureAge, a > 0 {
            // 探针量完到现在又过了多久，签名跟着一起变老
            let since = engine.probeRanAt.map { Date().timeIntervalSince($0) } ?? 0
            return a + max(0, since)
        }
        if renewable, let liveURL, let age = StreamProbe.signatureAge(liveURL.absoluteString) { return age }
        if let at = liveURLAt { return Date().timeIntervalSince(at) }
        return nil
    }

    private var liveIsStale: Bool {
        guard let age = liveAge else { return false }
        return age > Self.liveMaxAge
    }

    /// 现在还能不能自动换流：10 分钟内最多 5 次。
    /// 不封总次数，是因为一部两小时的片中途可能真的要换好几次；
    /// 留个时间窗只是防被片源站逗着来回换
    private func canAutoRefresh() -> Bool {
        let now = Date()
        autoRefreshAt = autoRefreshAt.filter { now.timeIntervalSince($0) < 600 }
        return autoRefreshAt.count < 5
    }

    /// 换流成功/清空都走这里，顺手把时刻记上，别让年龄算空
    private func setLive(_ url: URL?) {
        // 换了一条新地址：探针「没验通也先交给内核拉一次」这个额度重新给一次。
        // 同一地址反复探不给，免得探针一直不过、内核一直被叫起来空转。
        if let u = url, u != liveURL { plainUnverifiedTried = false }
        liveURL = url
        liveURLAt = url == nil ? nil : Date()
        // 换了地址，上一轮探针的结论就作废，不然会拿旧年龄判新流
        engine.probeSignatureAge = nil
        engine.probeRanAt = nil
    }

    /// 手上这条签太久了：别喂给内核（分片必然 403），先回去换一条新的。
    /// 换的那一下会短暂显示「正在换最新播放地址」，比黑屏转圈强。
    private func refreshIfStale(_ reason: String) {
        guard renewable || isMissAV, !reconnecting else { return }
        guard liveURL != nil, liveIsStale else { return }
        guard canAutoRefresh() else {
            // 十分钟内自动换满五次还没换到新鲜的：原源这条路今天不通，
            // 别再原地打转，直接把 115 → missav 那条链接上
            enterFallbackChain(why: "这条流已经签了 \(StreamProbe.ageText(liveAge ?? 0))")
            return
        }
        autoRefreshAt.append(Date())
        liveTried = false
        autoRetried = true
        usedStationList = false
        liveError = nil
        liveDiag = ""
        engine.streamIsFresh = false
        setLive(nil)
        flash(reason)
        if isMissAV { Task { await refreshMissAV(force: true) } }
    }

    /// 夜匣专线：喂给内核的地址。
    ///
    /// 原源（115 / missav / 免登录站 / 直链）先算出来，再交给专线包一层：
    /// 内核从起播到退出始终只认 127.0.0.1 这一条，中途换源发生在专线里面，
    /// 播放页不重建、进度不丢、也不会黑一下再转圈。
    private var resolvedURL: URL? {
        guard let base = rawResolvedURL else { return nil }
        guard NVPlayLine.enabled, !isLocalItem, !NVPlayLine.isLineURL(base) else { return base }
        guard HLSRelay.shared.readyPort != nil else { return base }
        // 这条会话整条没接住：别再喂内核那条死地址了，直接走原路
        let line = NVPlayLine.shared.entry(primary: base,
                                           alternates: lineAlternates,
                                           title: item.code.isEmpty ? item.title : item.code)
        if let line, let sid = NVPlayLine.shared.sessionID(for: line), sid == lineDownSid {
            return base
        }
        return line ?? base
    }

    /// 同一部片的其它候选上游：专线在分片取不到时按这个顺序顶替。
    /// missav 专区只补它自己那几条（用户的口径是这一区只走 missav 的源），
    /// 其余分区把 115、免登录站、原站直连都放进池子里。
    private var lineAlternates: [NVPlayLine.Candidate] {
        var out: [NVPlayLine.Candidate] = []
        var seen = Set<String>()
        func add(_ u: URL?) {
            guard let u, let scheme = u.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else { return }
            let real: URL
            if u.host == "127.0.0.1" {
                guard let up = HLSRelay.upstreamOf(u) else { return }
                real = up
            } else {
                real = u
            }
            guard seen.insert(real.absoluteString).inserted else { return }
            let kind: NVPlayLine.Kind =
                real.absoluteString.lowercased().contains(".m3u8") ? .hls : .file
            out.append(.init(url: real, headers: nil,
                             label: NVPlayLine.label(for: real), kind: kind))
        }
        if isMissAV {
            add(liveURL)
            add(playURL)
        } else {
            add(cloudURL)
            add(liveURL)
            add(freeURL)
            add(embedResolved)
            add(playURL)
            add(chainURL)
        }
        return out
    }

    /// 专线包之前那条原源（各专区的取流优先级都在这，一行没动）
    private var rawResolvedURL: URL? {
        // 欧美区：只认 115 直链。片单里那些外站地址（色花堂 / 全网站抓来的）
        // 一律不喂内核，免得把刚取到的 115 直链顶掉。
        if westDirectOnly {
            if chainKind == .cloud, let u = chainURL { return u }
            return cloudURL
        }
        // 三级兜底换上来的那条最优先：它存在的意义就是顶掉播不了的原源
        if let chainURL { return chainURL }
        if isMissAV {
            // MissAV 专区只用 missav 自己的源：免登录源、原站页解出来的那条、
            // 站上代理地址（/msv/…）一律不喂内核。手上没有 missav 的清单就让上层现抓。
            if let liveURL, Self.isMissAVOwnStream(liveURL) { return liveURL }
            if let playURL, Self.isMissAVOwnStream(playURL) { return playURL }
            return nil
        }
        if let freeURL { return freeURL }
        // 原站页解出来的直链（1080/4K mp4）：比内嵌网页强，优先喂内核
        if let embedResolved { return embedResolved }
        if renewable {
            // 站上那条清单里的分片签名早就过期了，拿它喂播放器只会得到
            // 「不是视频格式」。所以只认现换的这条，换不到就明说。
            return liveURL
        }
        return playURL ?? cloudURL
    }

    /// 115 片库里的条目。欧美区一律算进来：它们本来就在 115 上，
    /// 走的就是「取 115 直链」这条路。
    private var isCloudItem: Bool { (item.source == "115" || westZone) && playURL == nil }

    /// 现在喂给内核的这条，是不是 115 网盘直链。
    /// 起播那条直链是 resolveCloud 直接塞进 cloudURL 的，chainKind 还是 .none，
    /// 所以这里不能只看 chainKind。
    private var onCloudDirect: Bool {
        if chainKind == .cloud { return true }
        if chainKind != .none { return false }
        return cloudURL != nil
    }

    /// 「欧美区 / 115 库」这两类片子：放不出来时第一件事是回 115 网盘直链。
    /// 欧美区——全网的活流（色花堂中字版、欧美站抓来的）随时会断，115 里既然有原档，
    /// 断了就该立刻回到那条稳的，而不是先塞网页播放器。
    /// 115 库——本来就是网盘里的文件，直链才是原档。
    private var directFirstZone: Bool { westZone || item.source == "115" }

    /// 这一部在 115 里的 pickcode。115 区出来的条目 id 就是 pickcode；
    /// 别的分区先按番号 / 片名在扫过的库里对一部，对不上再去 115 在线搜一次。
    private func resolve115Pick() async -> String {
        // 用户在错误卡上点过「换另一份播」时，pending 才是这一趟要播的那份
        if !pending115Pick.isEmpty { return pending115Pick }
        if item.source == "115", !item.id.isEmpty { return item.id }
        if let node = findIn115() { return node.id }
        guard Cloud115.shared.isLoggedIn else { return "" }
        if let pc = await findIn115OnlineSmart() { return pc }
        return ""
    }

    /// 这条流放不出来 → 自动切回 115 网盘直链（内核硬解，从刚才那一秒接着播）。
    /// 返回 true 表示已经接上；false 表示直链这次也不通，让调用方继续往下兜
    /// （115 浏览器播 → 全网欧美站）。
    @discardableResult
    private func backTo115Direct(_ why: String) async -> Bool {
        // 本地文件跟 115 没关系：不拿它去换源
        if isLocalItem { return false }
        guard !cloudLoginBroken else { return false }
        // 自动重取限次：网络反复抽的时候别无限重取；用户手点按钮会清零
        if westDirectOnly {
            // 这一轮已经探到 115 把原生请求按住了（403 空包）：四档一档档换下去，
            // 每一档回来都还是同一个 403，白等三四十秒。直接把这一部交给内核播。
            if Cloud115.nativeBlockedThisRun { return false }
            guard westRefillCount < 4 else { return false }
            westRefillCount += 1
        }
        // 别的区：已经在 115 直链上了就交给上层往下一级走。
        // 欧美区：115 直链是唯一的路，已经在直链上但播不动（签名过期 / CDN 抽风），
        // 也得重取一条新的，不能原地空转、更不能换源。
        if onCloudDirect, !westDirectOnly { return false }
        let pick = await resolve115Pick()
        guard !pick.isEmpty else { return false }
        // 欧美区这条路是唯一的（不换源），所以重取更得换点真东西：
        // 以前每次都走同一个 playURLCore，问的还是那批接口，来回要到的还是同一条死地址，
        // 试到第 8 次当然还是一模一样的结果。现在按地址类型一档一档往下换：
        // 原档直链 → 官方下载直链 → 115 自己的清单 → 借 115 网页内核问一次。
        if westDirectOnly {
            // .web 这一档取到的地址最后还是要原生去拉，115 一旦按住原生请求，
            // 它给出来的照样是同一个 403——列出来只是多等一轮，去掉。
            let kinds: [Cloud115.StreamKind] = [.origin, .download, .manifest]
            let idx = min(max(westRefillCount - 1, 0), kinds.count - 1)
            var order = [kinds[idx]]
            order.append(contentsOf: kinds.filter { $0 != kinds[idx] })
            var got: URL?
            var gotKind: Cloud115.StreamKind?
            for k in order {
                flash("\(why)，换\(k.title)重取…")
                if let u = await Cloud115.shared.forcedStream(pickcode: pick, kind: k) {
                    got = u
                    gotKind = k
                    break
                }
            }
            guard let url = got else {
                // 三档全空：把每一档回了什么都留在检测详情里，别让人对着黑屏猜
                await captureCloudEvidence()
                return false
            }
            // 最后一关：这条地址（含本机中转）此刻再探一次。403 空包就说明 115
            // 按住的是「App 发请求」这件事本身，换哪一档都是死路——交给内核播。
            if await addressBlocked(url) {
                await captureCloudEvidence()
                return false
            }
            show115Web = false
            showWebFallback = false
            web115Failed = false
            web115FailCount = 0
            westWebTried = false
            pending115Pick = pick
            chainDone = false
            applyChain(.cloud, url: url, pick: findIn115())
            flash("\(why)，已换成\(gotKind?.title ?? "新")这条流")
            return true
        }
        do {
            let url = try await cloudStream(pickcode: pick, skipCache: true)
            // 网页播那层先收掉，别让两层画面叠在一起
            show115Web = false
            showWebFallback = false
            web115Failed = false
            web115FailCount = 0
            westWebTried = false
            pending115Pick = pick
            chainDone = false
            applyChain(.cloud, url: url, pick: findIn115())
            flash("\(why)，已取到 115 直链")
            return true
        } catch {
            return false
        }
    }

    /// 放不出来的统一入口：先回 115 直链。
    /// 欧美区到此为止——直链重取不到就把原因摆出来，不再往 115 网页播 / 全网欧美站走。
    private func directFirstRescue(_ why: String) {
        if isLocalItem { return }
        Task { @MainActor in
            if await backTo115Direct(why) { return }
            if westDirectOnly {
                // 直链这一档彻底空：115 只给浏览器那条网络栈放流，
                // 直接交给内核播这一部，别在屏幕上留一句「取不到」让人干瞪眼
                if await westKernelPlay("115 直链这次没取到") { return }
                liveError = "\(why)。115 直链这次没取到，点下面「重新取 115 直链」再试一次。"
                flash("115 直链这次没取到")
                // 四档都试空了：把每一档的真实回执留在「检测详情」里
                await captureCloudEvidence()
                return
            }
            guard !chainBusy, chainStep < FallbackChain.levels else { return }
            await runFallbackChain()
        }
    }

    /// 这部片在 115 里所在的目录 id。压制组常把 .srt/.ass 跟片放同一个目录，
    /// 播放页拿它去找「同目录配套字幕」——这是最准的一条路。
    /// 不是 115 条目、或者这部的片单还是老版本扫的（没存目录 id），就返回 nil，退回在线找。
    private var cloudFolderID: String? {
        // 115 条目：item.id 就是 pickcode，直接查目录
        if item.source == "115",
           let f = CloudLibrary.shared.folderID(of: item.id), !f.isEmpty {
            return f
        }
        // 别的分区进来的（欧美TVB / 4K / 破解 / 全网无码…）只要这部在扫过的
        // 115 库里对得上，同目录字幕这条路照样该能走。
        // 以前这里一句 `guard item.source == "115"` 就把别处进来的全挡了，
        // 于是「115 同目录中文字幕优先」这条最准的路实际只在 115 专区生效。
        let pick = cloudPickcode
        guard !pick.isEmpty else { return nil }
        return CloudLibrary.shared.folderID(of: pick)
    }

    /// 这部播的是不是「中字译本」（画面自带中文字幕的成品）。
    /// 是的话只查本机 + 同目录，不去外网机翻——成品本身的中文比机翻准，也省十几秒。
    private var isChineseEdition: Bool {
        let pick = isCloudItem ? item.id : cloudPickcode
        guard !pick.isEmpty else { return false }
        return CloudLibrary.shared.isChineseVersion(pick)
    }

    /// 换到的新流万一也开不了，自动往下兜：先换一条全新的，再不行就改喂本地清单
    private func autoHealIfNeeded(_ message: String?) {
        guard message != nil, !reconnecting else { return }
        // 本地文件没有「换源」这回事：报错就是这档解码 / 这个容器开不开。
        // 直接把内核给的原文留在卡片上，配一个「换解码再开一次」就行。
        if isLocalItem { return }
        // 115 网盘这一类，播不动的时候先取证再自愈：屏幕上只剩一句「打不开」，
        // 谁知道死在哪。取证是后台跑的，不挡自愈那一步。
        if directFirstZone, onCloudDirect, !evidenceBusy {
            evidenceBusy = true
            Task {
                await captureCloudEvidence()
                evidenceBusy = false
            }
        }
        // 欧美区 / 115 库：任何一条非 115 直链的流播不动了（色花堂中字版、全网欧美站、
        // missav 换过来的…），第一件事就是回 115 网盘直链，别先去塞网页播放器。
        if directFirstZone, !onCloudDirect {
            directFirstRescue("这条流播不动了")
            return
        }
        // 已经在兜底源上了还播不了：接着往下走一级（115 的下一级是 missav）
        if chainKind != .none {
            guard !chainBusy else { return }
            // 现在放的就是 115 那条直链，它断了
            if chainKind == .cloud, !web115Failed {
                if westDirectOnly {
                    directFirstRescue("115 直链播不动了")
                    return
                }
                // 别的区：直接用 115 自己的播放器播这一部（115 里有这部，浏览器播最稳）
                if open115WebPlayer("115 这条流播不了，改用 115 浏览器播") { return }
            }
            if chainKind == .web {
                Task { await refreshWebChain() }
                return
            }
            if chainStep >= FallbackChain.levels {
                flash("这家兜底源也失效了，点「换源再找一遍」再找一次")
                return
            }
            Task { await runFallbackChain() }
            return
        }
        // 原源连一条补救路子都没有（站上直链、普通外链这种），
        // 或者这部压根没有可自救的源：在这儿等只会一直黑屏，
        // 直接进兜底链，115 浏览器播 → missav 自动换
        if !hasOwnRepairPath || !canReflow {
            guard !chainBusy, !chainDone, chainStep < FallbackChain.levels else { return }
            flash("这条源播不了，正在按 115 → missav 的顺序找这部…")
            Task { await runFallbackChain() }
            return
        }
        // 免登录那条流开不了：先去片源页重取一条；取不到再退回 115（如果登着）
        // 下面每条都只给一次机会：救过一次还不行，就继续往最后的兜底链走，
        // 不再「第二次失败直接返回」把你晾在黑屏里
        if freeHit != nil, !autoRetried {
            autoRetried = true
            flash("这条免登录流开不了，去片源页重取…")
            Task { await refreshFree() }
            return
        }
        if isCloudItem, !autoRetried {
            autoRetried = true
            flash("这条流开不了，正在自检修复…")
            Task { await repairCloud() }
            return
        }
        // 原站解出来的直链有 40 分钟寿命，过期就重解一次；解不到会自己退回内嵌页
        if (embedResolved != nil || item.source == "wumaweb"), !autoRetried {
            autoRetried = true
            flash("这条直链失效了，回原站重新解一次…")
            Task { await resolveEmbed(fresh: true) }
            return
        }
        if !autoRetried {
            autoRetried = true
            flash(isMissAV ? "这条流开不了，去 missav 重新取一次…" : "这条流开不了，正在换一条新的…")
            Task { await renewStream(force: true) }
            return
        }
        // 本机上的自救全试过了还播不出来：走三级兜底（115 → missav），不让你自己去找
        if chainStep < FallbackChain.levels {
            Task { await runFallbackChain() }
        }
    }

    /// 115 亲口说这部文件没了（删掉 / 不存在）。这是最硬的证据——
    /// 扫盘对账撞不上它（目录里条目还在，只是文件被删了），只能靠播放时问出来。
    private func isGoneTalk(_ s: String) -> Bool {
        s.contains("不存在") || s.contains("已删除") || s.contains("已过期") || s.contains("找不到")
    }

    /// 屏幕上这张卡对应的条目是不是 115 里已经没了
    /// 这一趟正在播的那份在 115 里的编号（点过「换另一份播」就听 pending 的）
    private var current115Pick: String {
        if !pending115Pick.isEmpty { return pending115Pick }
        return item.id
    }

    /// 同一部片在网盘里还存着的其它份（换一份播用）。115 的片才有。
    private var otherCloudCopies: [(id: String, title: String, res: String, cn: Bool)] {
        guard item.source == "115" else { return [] }
        let cur = current115Pick
        guard !cur.isEmpty else { return [] }
        return CloudLibrary.shared.otherCopies(of: cur, title: item.title)
    }

    /// 换另一份播：把这一份记成「播不动」，改成播另一份，重新取一次流。
    private func switchToAnotherCopy() {
        guard let other = otherCloudCopies.first else {
            flash("这部在网盘里没有别的份了")
            return
        }
        // 这里不把这一份记成「115 里已删」：播不动不一定是文件没了
        // （离线还没落地、CDN 抽风都这样），记错了卡片会误挂「已删」。
        // 只是这一趟改播另一份；下次点开要是还从那份进来，再点一次这颗按钮就行。
        pending115Pick = other.id
        cloudURL = nil
        cloudError = nil
        cloudNeedsVerify = false
        engine.state.failed = nil
        web115Failed = false
        westDirectRetried = false
        westStreamRetried = false
        flash("换另一份（\(other.res.isEmpty ? "原画质" : other.res)\(other.cn ? "·中字" : "")）再试…")
        Task { await resolveCloud(fresh: true) }
    }

    private var cloudGone: Bool {
        guard !freeFirst, !cloudNeedsVerify, let e = cloudError else { return false }
        return isGoneTalk(e)
    }

    /// 报错文案跟卡片上真有的按钮对得上。
    /// 以前 115 回一句「文件不存在或已删除」也会被接上「点『去 115 验证』走一遍」，
    /// 可那颗按钮只在 cloudNeedsVerify 时才出现——屏幕上让人去点一颗不存在的按钮。
    private func cloudErrorText(_ message: String) -> String {
        let verifyHint = "。这多半是这个号要验证一次，点「去 115 验证」走一遍最直接"
        if cloudNeedsVerify && !freeFirst { return message }
        var t = message.replacingOccurrences(of: verifyHint, with: "")
        // 文件已经从 115 删掉：验证也变不出文件，把话说清，并给出真正的清法
        if isGoneTalk(t), !t.contains("对账") {
            t += "。这张卡是本机片单里的快照，115 那边删了它不会自己消失——点下面那颗「从片库清掉」，一下就没了"
        }
        return t
    }

    /// 115 取地址失败：说清楚原因，给重试和重新登录两条路
    private func cloudErrorCard(_ message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: freeFirst ? "magnifyingglass" : "icloud.slash")
                .font(.system(size: 30))
                .foregroundColor(Theme.gold)
            Text(freeFirst ? "这部还没找到免登录源"
                 : (cloudNeedsVerify ? "115 要验证一下这个号"
                    : (cloudLoginBroken ? "115 登录失效了" : "115 这条没给流")))
                .font(.system(size: 15, weight: .bold))
                .foregroundColor(.white)
            if cloudNeedsVerify && !freeFirst {
                Text("115 把这个号标成「账号异常」了，验证一次就恢复。下面那颗按钮打开的就是 115 自己的验证页，在这个 App 里直接做，不用跑去别的设备")
                    .font(.system(size: 12))
                    .foregroundColor(Theme.gold.opacity(0.9))
                    .multilineTextAlignment(.center)
            } else if cloudLoginBroken && !freeFirst {
                Text("用手机 115 App 扫下面的码、点一下确认就好，登录完自动接着播")
                    .font(.system(size: 12))
                    .foregroundColor(Theme.gold.opacity(0.9))
                    .multilineTextAlignment(.center)
            }
            Text(cloudErrorText(message))
                .font(.system(size: 12))
                .foregroundColor(Theme.dim)
                .multilineTextAlignment(.center)

            HStack(spacing: 10) {
                if cloudNeedsVerify && !freeFirst {
                    Button {
                        show115Verify = true
                    } label: {
                        Text("去 115 验证")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(.black)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 9)
                            .background(Capsule().fill(Theme.gold))
                    }
                    .buttonStyle(.plain)
                }
                Button {
                    // 上一趟还在取（网络卡住时能挂十几秒）就别让它静默吞掉这一下：
                    // 以前这里直接 return，「重试」看着像没有接线
                    // 25 秒还没回来就按「卡住」算，直接放行这一下重试，
                    // 不然按钮会一直停在「还在取地址」，看着像没接线
                    let hung = cloudResolveAt.map { Date().timeIntervalSince($0) > 25 } ?? false
                    if cloudResolving && !hung {
                        flash("还在取地址，这一下先等着…")
                    } else {
                        if hung { cloudResolving = false }
                        flash(freeFirst ? "再去找一次免登录源…" : "重新要一条播放地址…")
                        Task { await resolveCloud(fresh: true) }
                    }
                } label: {
                    Text(freeFirst ? "再找一次" : (cloudNeedsVerify ? "验证完了，重试" : "重试"))
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(.black)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 9)
                        .background(Capsule().fill(Theme.gold))
                }
                .buttonStyle(.plain)

                // 同一部片在网盘里还存着别的版本（4K / 1080P / 中字版，或另一个目录里的同名那份）：
                // 这一份取不出流 / 115 说文件没了，就直接换那一份播，不用退出去翻片库。
                // 实测同一天同一部片，一份播得动、一份播不动——多一条能走的路，人就少一次干瞪眼。
                if !otherCloudCopies.isEmpty {
                    Button {
                        switchToAnotherCopy()
                    } label: {
                        Text("换另一份播")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(Theme.gold)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 9)
                            .background(Capsule().stroke(Theme.gold.opacity(0.7), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }

                // 登录态判断统一走 cloudLoginBroken：本地写着「已登录」但 115 已经说失效时
                // 以前这里不给按钮，人就只能看着「没给流」发愣——现在这种时候最该出来
                if cloudLoginBroken {
                    Button {
                        showCloudLogin = true
                    } label: {
                        Text("扫码登录 115")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(Theme.gold)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 9)
                            .background(Capsule().stroke(Theme.gold.opacity(0.7), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 4)

            HStack(spacing: 10) {
                if canPlayIn115Web || westDirectOnly {
                    Button {
                        // 欧美区这条路以前是空的：open115WebPlayer 在欧美区一律直接
                        // return false，按钮点下去一点反应都没有（2026-11-24 实测）。
                        // 欧美区该走的是 115 内核播那一条。
                        if westDirectOnly {
                            flash("改用 115 内核播这一部…")
                            Task {
                                if !(await westKernelPlay("改用 115 内核播")) {
                                    flash("115 这一页开不起来，点左上角退出，过会儿再点这部")
                                }
                            }
                        } else if !open115WebPlayer("改用 115 浏览器播") {
                            flash("这部在 115 里没对上具体文件，先退出再从片库点一次")
                        }
                    } label: {
                        Text("浏览器播")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(Theme.gold)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .background(Capsule().stroke(Theme.gold.opacity(0.45), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                } else if !Cloud115.shared.isLoggedIn {
                    Button {
                        showCloudLogin = true
                    } label: {
                        Text("登录 115 再用浏览器播")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(Theme.gold)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .background(Capsule().stroke(Theme.gold.opacity(0.45), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }

                if cloudGone {
                    Button {
                        // 115 自己说文件不存在：这张卡留着只会每次点进来都撞同一堵墙
                        var ids = [item.id]
                        let pick = pending115Pick.isEmpty ? cloudPickcode : pending115Pick
                        if !pick.isEmpty { ids.append(pick) }
                        let n = CloudLibrary.shared.remove(ids: ids)
                        store.refreshCloud()
                        flash(n > 0 ? "已从片库清掉，网盘文件没动" : "这部不在片库里")
                        exitToHome()
                    } label: {
                        Text("从片库清掉")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.black)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .background(Capsule().fill(Theme.gold.opacity(0.9)))
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    UIPasteboard.general.string = item.code.isEmpty ? item.title : item.code
                    flash("片名已复制，去 115 App 里搜它")
                } label: {
                    Text("复制片名")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(Theme.gold)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(Capsule().stroke(Theme.gold.opacity(0.45), lineWidth: 1))
                }
                .buttonStyle(.plain)

                // 这一颗是「怎么都退不出去」那次留下的保险：
                // 报错卡上的按钮各管各的，有的还要等网络回话，但退出必须一下就生效
                Button {
                    exitToHome()
                } label: {
                    Text("退出")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(Theme.dim)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(Capsule().stroke(Theme.dim.opacity(0.35), lineWidth: 1))
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 4)
        }
        .padding(26)
        .background(RoundedRectangle(cornerRadius: 16).fill(Color.black.opacity(0.85)))
        .padding(.horizontal, 50)
    }

    private var liveErrorCard: some View {
        VStack(spacing: 12) {
            Image(systemName: "antenna.radiowaves.left.and.right.slash")
                .font(.system(size: 30))
                .foregroundColor(Theme.gold)
            Text(liveError?.contains("正在自动换到") == true || liveError?.contains("接着往下找") == true
                 ? "正在换源…"
                 : "这部这会儿播不出来")
                .font(.system(size: 15, weight: .bold))
                .foregroundColor(.white)
            Text(liveError ?? "片源站那边没给地址。")
                .font(.system(size: 12))
                .foregroundColor(Theme.dim)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            if chainStep > 0, !chainNote.isEmpty {
                Text(chainNote)
                    .font(.system(size: 11))
                    .foregroundColor(Theme.gold.opacity(0.9))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !liveDiag.isEmpty {
                Text(liveDiag)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Theme.dim.opacity(0.75))
            }

            HStack(spacing: 10) {
                Button {
                    retryEverything()
                } label: {
                    Text("重新找一遍")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(.black)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 9)
                        .background(Capsule().fill(Theme.gold))
                }
                .buttonStyle(.plain)

                Button {
                    Task { await runFallbackChain(force: true) }
                } label: {
                    Text("换源再找一遍")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(Theme.gold)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(Capsule().stroke(Theme.gold.opacity(0.45), lineWidth: 1))
                }
                .buttonStyle(.plain)

                if playURL != nil {
                    Button {
                        playStationList()
                    } label: {
                        Text("用站上那份")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(Theme.gold)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 9)
                            .background(Capsule().stroke(Theme.gold.opacity(0.45), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }

                // 115 里有这部就把这条路摊出来：直链取不到、片源站换流也不行，
                // 直接用它自己的播放器，走 App 里那份登录，风控拦了也能看。
                // MissAV 专区不摆这一颗：那一区只用 missav 自己的源。
                if canPlayIn115Web, !isMissAV {
                    Button {
                        _ = open115WebPlayer("改用 115 浏览器播")
                    } label: {
                        Text("115 浏览器播")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(Theme.gold)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 9)
                            .background(Capsule().stroke(Theme.gold.opacity(0.45), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }

            }
            .padding(.top, 2)

            Button {
                showDiagPanel = true
            } label: {
                Text("看诊断")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.gold.opacity(0.9))
            }
            .buttonStyle(.plain)

            Button {
                UIPasteboard.general.string = item.code.isEmpty ? item.title : item.code
                flash("片名已复制，去 115 App 里搜它")
            } label: {
                Text("复制片名")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.dim)
            }
            .buttonStyle(.plain)
        }
        .padding(26)
        .background(RoundedRectangle(cornerRadius: 16).fill(Color.black.opacity(0.85)))
        .padding(.horizontal, 50)
    }

    /// 播不动时改喂站上那份现成清单。这是你自己点的，不拦，
    /// 但先验一眼分片签名：过期的话播到中段照样断，说清楚比让人再看一次黑屏强
    private func playStationList() {
        guard playURL != nil else { return }
        Task { @MainActor in
            let fresh = await stationListUsable()
            guard let st = playURL else { return }
            usedStationList = true
            engine.state.failed = nil
            engine.forcePlay = true
            engine.streamIsFresh = false
            liveError = nil
            liveDiag = ""
            setLive(st)
            sessionID += 1
            flash(fresh ? "改用站上那份试试" : "站上那份签名也旧了，能放多少算多少")
        }
    }

    /// 本地字幕候选：起播时在后台算一次，算完回主线程放进状态里。
    /// 扫目录 + 逐份读文件判中文这件事本身不重，重的是它以前挂在 body 上——
    /// 播放中 body 跟着进度反复重算，等于在主线程一遍遍扫盘。
    private func loadLocalSubtitleCandidates() {
        let it = item
        DispatchQueue.global(qos: .userInitiated).async {
            let list = SubtitleStore.cachedCandidates(for: it)
            DispatchQueue.main.async {
                guard list != localSubCandidates else { return }
                localSubCandidates = list
                // 内核可能已经建好了：把候选补给它，别让这趟白算
                engine.controller?.setSubtitleCandidates(list)
            }
        }
    }

    /// 屏幕上有没有在出画面。
    /// 没有画面的时候（正在起播 / 正在取地址 / 报错卡挂着 / 换源失败），
    /// 播放页必须一直留一个能退出去的键 —— 见下面 blankExit 和 scheduleHide。
    private var blankStage: Bool {
        resolvedURL == nil && !show115Web && !showWebFallback
    }

    /// 首帧的替身：黑底 + 一行字 + 一个永远走得通的返回键。
    /// 它要干的事只有一件——先把这一页稳稳地送上去（player-appear 能落笔），
    /// 整棵树等转场落定之后再建。
    @ViewBuilder
    private var bootVeil: some View {
        let _ = NVTrace.markOnce("player-veil", "player-veil", "首帧只铺黑底")
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 12) {
                ProgressView()
                    .progressViewStyle(.circular)
                    .tint(Theme.gold)
                Text("正在起播")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Theme.dim)
            }
            VStack {
                HStack {
                    Button {
                        exitToHome()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 22, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: 52, height: 52)
                            .background(Circle().fill(Color.black.opacity(0.62)))
                            .overlay(Circle().stroke(Color.white.opacity(0.25), lineWidth: 1))
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    Spacer(minLength: 0)
                }
                Spacer(minLength: 0)
            }
            .padding(.top, 14)
            .padding(.leading, 18)
        }
    }

    /// 整棵播放页（控制条 / 面板 / 手势层 / 封面全在这）。
    /// 首帧不建它：见 body 里的 uiReady 和 bootVeil 的说明。
    private var playContent: some View {
        // 335：这一页每重算一次 body 都会走这儿，markOnce 只记第一次落进哪条分支。
        // 要是下一轮留痕连这一笔都没有，就说明死点还在更外层，别再来回猜树里哪块。
        let _ = NVTrace.markOnce("l0-branch",
                                 "ui-l0",
                                 resolvedURL == nil
                                   ? (isCloudItem ? "取地址中（115）" : "取地址中（别的路）")
                                   : "地址到手，直接建画面")
        let _ = NVTrace.markOnce("l0-lite-flag", liteUI ? "ui-lite" : "ui-full")

        // 338：整棵树的装配挪到 playerTree()（普通函数），这一层只剩一个 AnyView。
        let treeView = playerTree()

        // 335：到这儿说明这棵树的值建出来了（还没摆上屏）。
        // 只有 ui-l0、没有这一笔 = 死在"建这棵树"的过程里；
        // 有这一笔、没有 ui-build-done = 树建出来了，死在摆上屏/布局那一步。
        let _ = NVTrace.markOnce("l0-end", "ui-l0-end")
        return treeView
            .task {
                // 完整版撑过 8 秒才认为「这一套过关」，把上一次留下的轻量旗收掉。
                // 撑不住（闪退）这行永远走不到，旗就留着，下次进来还是轻量版。
                guard !liteUI else { return }
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                NVLiteUI.survivedFull()
                NVTrace.markOnce("full-survived", "ui-full-survived", "完整控制条撑过 8 秒")
            }
    }

    /// 好几层视图直接叠起来，不动 ViewBuilder。
    ///
    /// ⚠️ 为什么不用 `ZStack { a(); b(); c() }`（2026-11-25，真机 .ips 逼出来的）：
    /// ViewBuilder 每多一个分支、多一个元素，编译器就给这一处拼出再深一层的类型
    /// （`TupleView<...>` / `_ConditionalContent<...>` 一层套一层）。
    /// 类型名深到一定程度，运行时为了把这个**匿名类型**造出来要走
    /// `__swift_instantiateConcreteTypeFromMangledName` → `decodeMangledType`
    /// 递归解析它的名字 —— 主线程那 1M 栈真能被吃穿。
    /// 337 和 345 两份 .ips 都是这个死法，一字不差：
    /// EXC_BAD_ACCESS / KERN_PROTECTION_FAILURE 落在 thread 0 的 STACK GUARD，
    /// 栈顶几十帧全是 decodeMangledType ⇄ decodeGenericArgs，底下挂着 playContent。
    ///
    /// 换成「数组 + ForEach」以后，这一处的类型永远只有
    /// `ZStack<ForEach<Range<Int>, Int, AnyView>>` 这一种，
    /// 跟里面塞了几层、每层多复杂完全无关。
    private struct NVLayerStack: View {
        let layers: [AnyView]
        var body: some View {
            ZStack {
                ForEach(layers.indices, id: \.self) { i in
                    layers[i]
                }
            }
        }
    }

    /// 播放页总装配：走普通 if，不进 ViewBuilder。
    @inline(never)
    private func playerTree() -> AnyView {
        var parts: [AnyView] = [AnyView(Color.black.ignoresSafeArea())]
        if liteUI {
            parts.append(liteStage())
        } else {
            parts.append(l0StageLayer())
            parts.append(l0ChromeLayer())
            parts.append(l0WebLayer())
            parts.append(l0PanelLayer())
            parts.append(l0ToastLayer())
        }
        return AnyView(NVLayerStack(layers: parts))
    }

    // MARK: - 337 分块（每块的类型各自擦掉）+ 338 去嵌套（分支判断不进 ViewBuilder）

    /// 第 1 块：原生画面层 + 各种占位/报错分支。
    ///
    /// ⚠️ 这一块以前是 `ZStack { if a { } else if b { } else if c { } … }`：
    /// 七个分支 = 七层 `_ConditionalContent` 直接套起来，再加上修饰符（frame/padding/
    /// background……）每一层又是一个 `ModifiedContent`，一个类型名就深得离谱。
    /// 现在改成「普通函数 + 提前 return」：每条路自己 return 一个 AnyView，
    /// 判断本身完全不产生 ViewBuilder 类型，谁也不套谁。
    @inline(never)
    private func l0StageLayer() -> AnyView {
        var parts: [AnyView] = []
        if blankStage { parts.append(stageBlankTap()) }
        parts.append(stageMainLayer())
        return AnyView(NVLayerStack(layers: parts).frame(maxWidth: .infinity, maxHeight: .infinity))
    }

    /// 没画面时整屏可点：点空白处就把控制条拉回来。
    /// 以前这种情况下画面层和手势层都没建，控制条一收，屏幕上就只剩一张报错卡，
    /// 点哪儿都没反应，只能杀进程才出得来（2026-11-24 实测）。
    @inline(never)
    private func stageBlankTap() -> AnyView {
        AnyView(Color.clear
            .contentShape(Rectangle())
            .onTapGesture { showControls() }
            .ignoresSafeArea())
    }

    /// 画面这一层到底铺什么：一条一条判，判到哪条就 return 哪条。
    @inline(never)
    private func stageMainLayer() -> AnyView {
        let _ = NVTrace.markOnce("chunk-stage", "ui-chunk-1")

        // ⚠️ 同一时刻只许一条线路在跑：网页播放器（115 浏览器播 / missav 站内播）
        // 一旦露脸，原生内核这一层直接不渲染 —— 视图一撤，内核就地 shutdown，
        // 流断开、带宽归零。以前只是把网页叠在上面，底下内核还在接着拉，
        // 结果同一部片两条线一起跑：双份带宽、还可能双份声音。
        if let url = resolvedURL, !show115Web, !showWebFallback {
            return stagePlayer(url)
        }
        // 网页播放器正在占屏幕：下面那几层（115 / missav 页面）自己会画，
        // 这里什么都不铺，免得再叠一张「正在换源」的空状态盖到网页上。
        if show115Web || showWebFallback { return AnyView(EmptyView()) }
        if (renewable || isMissAV) && liveURL == nil && liveError == nil { return stageRenewing() }
        if (renewable || isMissAV) && liveError != nil { return AnyView(liveErrorCard) }
        if let embedURL { return stageEmbed(embedURL) }
        if isCloudItem { return stageCloud() }
        if chainBusy || chainStep > 0 { return stageChain() }
        return stageNoSource()
    }

    /// 有地址：原生内核 + 手势层 + 跳转反馈 + 构建号角标 + 字幕进度行。
    @inline(never)
    private func stagePlayer(_ url: URL) -> AnyView {
        let _ = NVTrace.markOnce("surface-branch", "surface-branch",
                                 url.isFileURL ? "本地片" : "网络流")
        var parts: [AnyView] = []

        let surface = MPVSurface(url: url,
                   startAt: resumeAt > 1 ? resumeAt : (store.record(for: item)?.position ?? 0),
                   subtitleCandidates: localSubCandidates,
                   engine: engine,
                   extraHeaders: liveHeaders,
                   mode: engine.decodeMode,
                   captureEmbeddedSub: false,
                   // 4K 原档：缓存先按省内存档起步，把内存留给解码
                   lightCache: QualityRank.claim(item.title + " " + item.code) >= 4
                              || PlayGuard.slim)
            .id("\(sessionID)-\(engine.decodeMode.rawValue)")
            .ignoresSafeArea()
            // 内核那块画面只负责出图像，不接触摸：触摸全交给上面的手势层。
            // 不加这一条时，UIKit 那层会把落在画面上的点击吃掉，
            // 表现就是「点了/划了没反应、下方的进度条怎么都出不来」。
            .allowsHitTesting(false)
        parts.append(AnyView(surface))

        // libmpv 一直不出画面时叠上来这一层：系统播放器放同一条地址。
        // 放在 mpv 画面层上面（mpv 是黑的，不挡事），也不接触摸。
        if showAVFallback, let u = resolvedURL, !u.isFileURL {
            parts.append(AnyView(
                AVPlayerSurface(url: u,
                                headers: liveHeaders,
                                startAt: resumeAt > 1 ? resumeAt
                                    : (store.record(for: item)?.position ?? 0)) { note in
                    avFallbackNote = note
                    NVTrace.mark("av-fallback", note)
                }
                .ignoresSafeArea()
                .allowsHitTesting(false)
            ))
        }

        // 335：手势层这一步以后建（见 .onAppear 里的 ui-l1）。
        // 它是这一页里最重的一块：双击、单击、上下滑、左右滑、边缘返回全挂在一起，
        // 一次性跟画面层同时建，就是 334 留痕里「ui-build-start 之后一秒无声」的那一下。
        if layerB {
            let gestures = PlaybackGestureLayer(engine: engine,
                                 onSingleTap: { toggleControls() },
                                 onGestureEnded: { showControls() },
                                 onEdgeSwipeBack: {
                                     exitToHome()
                                 })
                .ignoresSafeArea()
                .onAppear { NVTrace.markOnce("l1-built", "gesture-built") }
            parts.append(AnyView(gestures))
        }

        // 跳转反馈：拖完松手，这里写「跳到 12:34」+ 缓冲百分比，
        // 到位置了自己消失。以前松手后屏幕一动不动，看着就像拖不动。
        if engine.state.seeking { parts.append(AnyView(seekHUD)) }
        // 起播几秒的构建号角标
        if showBuildTag { parts.append(buildTagBadge()) }
        // 字幕这条路在干嘛，屏幕上常显一行
        if let stage = liveStage { parts.append(stageHUD(stage)) }
        return AnyView(NVLayerStack(layers: parts))
    }

    /// 起播几秒的构建号角标：截图发过来就能确认装的是哪一版，
    /// 不用再靠文案去猜（之前连着两轮都在拿旧版的图推新代码）。
    @inline(never)
    private func buildTagBadge() -> AnyView {
        AnyView(Text("夜匣 " + PlayerScreen.buildTag)
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .foregroundColor(.white.opacity(0.62))
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Capsule().fill(Color.black.opacity(0.5)))
            .padding(.top, 10)
            .padding(.leading, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .allowsHitTesting(false)
            .transition(.opacity))
    }

    /// 字幕这条路在干嘛，屏幕上常显一行。
    /// 以前找字幕、认厂牌全靠面板里那一行小字，面板一收起屏幕上
    /// 就什么都没有——不出字也看不出卡在哪步（2026-11-22 实测：播到 53 秒
    /// 一条字幕都没有、一个提示也没有）。
    @inline(never)
    private func stageHUD(_ stage: String) -> AnyView {
        AnyView(Text(stage)
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(.white.opacity(0.9))
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(Capsule().fill(Color.black.opacity(0.55)))
            .padding(.top, 34)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .allowsHitTesting(false)
            .transition(.opacity))
    }

    @inline(never)
    private func stageRenewing() -> AnyView {
        AnyView(EmptyStateView(icon: "arrow.triangle.2.circlepath",
                       title: isMissAV ? "正在从 missav 取播放地址" : "正在换最新播放地址",
                       detail: isMissAV
                         ? "回 missav 的片源页取这一条现用的清单，几秒就好；拿不到就换它的另一个域名。"
                         : "现去片源站换一条新签发的流，几秒就好。")
            .task { await renewStream() })
    }

    @inline(never)
    private func stageEmbed(_ url: URL) -> AnyView {
        if embedResolved == nil, embedResolving || !embedTried {
            return AnyView(EmptyStateView(icon: "wand.and.stars",
                           title: "正在解原站播放地址",
                           detail: "从原站页里挖真正的高清直链，几秒就好；挖不到就退回网页播。")
                .task { await resolveEmbed() })
        }
        let embedPane = ZStack(alignment: .bottomLeading) {
            WebEmbedView(url: mirrorURL ?? url, subtitleCuesJSON: webSubCues)
                .ignoresSafeArea()
            embedPill
        }
        // 网页兜底一露面就去把原站那几台托管站捞出来，
        // 「换服务器播」那颗按钮当场能用，不用等用户先点一次解链失败
        .task {
            if embedMirrors.isEmpty {
                embedMirrors = await EmbedResolver.shared.playServers(page: url.absoluteString)
            }
        }
        return AnyView(embedPane)
    }

    @inline(never)
    private func stageCloud() -> AnyView {
        if let cloudError { return AnyView(cloudErrorCard(cloudError)) }
        return AnyView(EmptyStateView(icon: freeFirst ? "play.rectangle.on.rectangle" : "icloud",
                       title: freeFirst ? "正在找免登录源" : "正在从 115 取播放地址",
                       detail: freeZone
                         ? "先在公开源里找同一部，找到就播，不用登 115。"
                         : "取到了就自动开播。")
            .task {
                if cloudURL == nil, !show115Web { await resolveCloud() }
            })
    }

    @inline(never)
    private func stageChain() -> AnyView {
        AnyView(EmptyStateView(icon: chainDone ? "exclamationmark.triangle" : "arrow.triangle.2.circlepath",
                       title: chainDone ? "这几家都没找到能播的" : "正在 115 → missav → 全网 找这部",
                       detail: chainNote.isEmpty
                         ? "站上这条源放不了：先按同一个番号去你 115 库里找，再去 missav，最后去全网免账号站抓（只认 1080 / 4K）。"
                         : chainNote,
                       secondaryTitle: chainDone ? fallbackActionTitle : nil,
                       secondaryAction: chainDone ? { fallbackActionTap() } : nil,
                       actionTitle: chainDone ? "再找一次" : nil,
                       action: chainDone ? { Task { await runFallbackChain(force: true) } } : nil)
            .task {
                if !chainBusy, !chainDone, chainStep < FallbackChain.levels { await runFallbackChain() }
            })
    }

    @inline(never)
    private func stageNoSource() -> AnyView {
        AnyView(EmptyStateView(icon: "exclamationmark.triangle",
                       title: "这部没有可播的源",
                       detail: liveError ?? (westDirectOnly
                            ? "欧美区只走 115 直链，正在取这条片的直链…"
                            : "站上没给它配直链，正在自动按 115 → missav → 全网 找。"),
                       secondaryTitle: fallbackActionTitle,
                       secondaryAction: { fallbackActionTap() })
            .task {
                if !chainBusy, !chainDone, chainStep < FallbackChain.levels { await runFallbackChain() }
            })
    }

    /// 第 2 块：控制条 / 常驻返回键 / 底部细进度 / 缓冲圈 / 失败卡。
    private func l0ChromeLayer() -> AnyView {
        AnyView(ZStack {
            let _ = NVTrace.markOnce("chunk-chrome", "ui-chunk-2")
    if controlsVisible {
        controls
            .transition(.opacity)
    }

    // 没画面 + 控制条已经收起：左上角常驻一个返回键。
    // 这一条是这次「停在报错页、点什么都不动、也退不出来」的直接补丁：
    // 报错卡上的按钮各管各的（有的还会静默落空），但至少得有一条永远走得通的路。
    if blankStage, !controlsVisible {
        VStack {
            HStack {
                Button {
                    exitToHome()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 22, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 52, height: 52)
                        .background(Circle().fill(Color.black.opacity(0.62)))
                        .overlay(Circle().stroke(Color.white.opacity(0.25), lineWidth: 1))
                        .shadow(color: .black.opacity(0.45), radius: 6, y: 2)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                Spacer(minLength: 0)
            }
            Spacer(minLength: 0)
        }
        .padding(.top, 14)
        .padding(.leading, 18)
        .transition(.opacity)
    }

    // 控制条收起来以后，底部照样留一条进度：随时看得到放到哪一秒，
    // 点一下或者从底部往上划，完整控制条立刻出来。
    // （以前全靠单击画面唤出，画面层一吃触摸就彻底找不着进度条了）
    if !controlsVisible, resolvedURL != nil, engine.state.failed == nil {
        miniBar
            .opacity(miniBarVisible ? 1 : 0)
            .allowsHitTesting(miniBarVisible)
            .transition(.opacity)
    }

    if engine.state.buffering {
        ProgressView()
            .tint(.white)
            .scaleEffect(1.4)
            .allowsHitTesting(false)
    }

    if let msg = engine.state.failed {
        failureCard(msg)
    }
        }.frame(maxWidth: .infinity, maxHeight: .infinity))
    }

    /// 第 3 块：网页播放这两条路（115 浏览器播、missav 站内播）。
    private func l0WebLayer() -> AnyView {
        AnyView(ZStack {
            let _ = NVTrace.markOnce("chunk-web", "ui-chunk-3")
    if show115Web {
        ZStack(alignment: .topLeading) {
            Cloud115HLSView(pickcode: web115Pick.isEmpty ? item.id : web115Pick,
                            title: item.title, subtitleSRT: web115Sub,
                            startAt: web115StartAt,
                            reloadToken: web115ReloadToken,
                            guest: web115Guest,
                            onFail: { reason in handle115WebFail(reason) },
                            onDiag: { note in
                                self.web115DiagNote = note
                                if self.web115DiagLog.last != note {
                                    self.web115DiagLog.append(note)
                                    if self.web115DiagLog.count > 4 {
                                        self.web115DiagLog.removeFirst()
                                    }
                                }
                            },
                            tip: "",
                            onProgress: { t, d in
                                if d > 1 { self.web115Dur = d }
                                // 正在拖的时候别让每秒回报把手指顶回原位
                                if !self.web115Scrubbing { self.web115Cur = t }
                            },
                            altSrc: web115Alt,
                            seekToken: web115SeekToken,
                            seekTo: web115SeekTo,
                            playPauseToken: web115PlayToken,
                            onTap: { toggleWeb115Bar() },
                            onPaused: { p in
                                let wasPaused = self.web115Paused
                                self.web115Paused = p
                                if p {
                                    self.showWeb115Bar()
                                } else if wasPaused {
                                    // 从暂停回到播放：控制条开始重新倒计时
                                    self.scheduleWeb115Hide()
                                }
                            },
                            // 铺满 / 拉伸都走同一条 CSS（cover：等比例放大、溢出裁掉）。
                            // 网页这条路没法分辨「铺满」和「拉伸」的细节差别，视觉上就是满屏。
                            fillCrop: engine.stretchFill || engine.fillScreen,
                            fillTopPct: engine.cropTopPct,
                            fillBottomPct: engine.cropBottomPct,
                            fillLRPct: engine.cropLRPct,
                            fillZoomPct: engine.extraZoomPct,
                            onState: { rs, w, h, kind in
                                self.web115ReadyState = rs
                                self.web115VideoWidth = w
                                var s = "readyState \(rs)"
                                if w > 0 { s += " · \(w)x\(h)" }
                                if !kind.isEmpty { s += " · 放的是\(kind)" }
                                self.web115PageState = s
                            })
                .ignoresSafeArea()
            // 网页播时画面归网页管，我们的控制条点不出来，
            // 这两个键直接叠在网页上，不然一进网页播就只剩画面、连字幕都开不了
            HStack(spacing: 10) {
                Button {
                    exitToHome()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 25, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 58, height: 58)
                        .background(Circle().fill(Color.black.opacity(0.6)))
                        .overlay(Circle().stroke(Color.white.opacity(0.22), lineWidth: 1))
                        .shadow(color: .black.opacity(0.45), radius: 6, y: 2)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 0)

                Button {
                    showSubPanel = true
                } label: {
                    Image(systemName: "captions.bubble")
                        .font(.system(size: 19, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 52, height: 52)
                        .background(Circle().fill(Color.black.opacity(0.6)))
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 16)
            .padding(.horizontal, 20)

        }
    }

    if showWebFallback, let page = missavWebPageURL {
        ZStack(alignment: .topLeading) {
            WebEmbedView(url: page,
                         alternates: missavAlternates(page),
                         subtitleCuesJSON: webSubCues,
                         onDead: { why in handleWebPageDead(why) })
                .ignoresSafeArea()
                // 交给 missav 网站播时也别裸看：按番号去中文字幕站拿一条，
                // 挂在网页上层，跟着画面进度走
                .onAppear { loadMissavWebSubtitle() }
            Button {
                exitToHome()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 25, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 58, height: 58)
                    .background(Circle().fill(Color.black.opacity(0.6)))
                    .overlay(Circle().stroke(Color.white.opacity(0.22), lineWidth: 1))
                    .shadow(color: .black.opacity(0.45), radius: 6, y: 2)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .padding(.top, 14)
            .padding(.leading, 18)
        }
    }

    // 115 网页播时，网页把下面的控制层整个盖住了。
    // 所以只留这一条叠在网页之上：展开时能暂停、能拖；收起后只留一条细线。
    if show115Web, !showSubPanel, !showDiagPanel {
        if web115BarVisible {
            webControls
                .transition(.opacity)
        } else {
            // 网页这条路的时长是页面里那条 video 自己报的：4K 片子元数据
            // 常常要好几秒才读到。以前这里要求 web115Dur > 1 才画这条细线，
            // 于是「控制条已经收了、时长还没读到」的那几秒里屏幕上一条进度都没有；
            // 等时长真读到了，淡出计时早跑完，它也不会自己回来 —— 看着就是「没进度条」。
            // 现在这条细线永远占着位置：时长没读到先显示 --:--，读到了当场补上。
            // 而且它自己能点：点一下就把完整控制条拉出来，不用猜画面哪块能点。
            web115ThinBar
                .opacity(web115ThinVisible ? 1 : 0)
                .transition(.opacity)
                .allowsHitTesting(web115ThinVisible)
        }
    }
        }.frame(maxWidth: .infinity, maxHeight: .infinity))
    }

    /// 第 4 块：诊断 / 字幕 / 音轨 / 画质面板 + 色花堂那条横条。
    /// 同样改成数组分层：五个面板各是一个独立 AnyView，不靠 ViewBuilder 的条件套娃。
    private func l0PanelLayer() -> AnyView {
        let _ = NVTrace.markOnce("chunk-panel", "ui-chunk-4")
        var parts: [AnyView] = []
        if showDiagPanel { parts.append(AnyView(diagPanel)) }
        if showSubPanel { parts.append(AnyView(subtitlePanel)) }
        // 音轨面板：控制条上那颗「音轨」点开的就是它
        if showAudioPanel { parts.append(AnyView(audioPanel)) }
        // 画质面板：115 给了几档就列几档，另加一条原档
        if showQualityPanel { parts.append(AnyView(qualityPanel)) }
        if !shtBarText.isEmpty, !showSubPanel { parts.append(sehuaPanelBar()) }
        return AnyView(NVLayerStack(layers: parts).frame(maxWidth: .infinity, maxHeight: .infinity))
    }

    @inline(never)
    private func sehuaPanelBar() -> AnyView {
        AnyView(VStack {
            sehuaBar
                .padding(.horizontal, 16)
                .padding(.top, 60)
            Spacer(minLength: 0)
        }
        .transition(.opacity))
    }

    /// 第 5 块：toast。
    private func l0ToastLayer() -> AnyView {
        let _ = NVTrace.markOnce("chunk-toast", "ui-chunk-5")
        guard let text = toast else { return AnyView(EmptyView()) }
        return AnyView(VStack {
            Spacer()
            Text(text)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.black)
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .background(Capsule().fill(Theme.gold))
                .padding(.bottom, 120)
            Spacer().frame(height: 0)
        }
        .transition(.opacity))
    }

    /// 轻量播放页（337 保底）：只有画面 + 底部细进度 + 返回键 + 一颗「载入完整控制条」。
    /// 上一次是被信号打死在建树那一段，这一轮就先上这一套 —— 先让片能看，
    /// 完整控制条从那颗键手动升上去，升上去还撑不过 8 秒，下次进来还是这一套。
    private func liteStage() -> AnyView {
        AnyView(ZStack {
            if let resolvedURL, !show115Web, !showWebFallback {
                MPVSurface(url: resolvedURL,
                           startAt: resumeAt > 1 ? resumeAt : (store.record(for: item)?.position ?? 0),
                           subtitleCandidates: localSubCandidates,
                           engine: engine,
                           extraHeaders: liveHeaders,
                           mode: engine.decodeMode,
                           captureEmbeddedSub: false,
                           lightCache: true)
                    .id("\(sessionID)-\(engine.decodeMode.rawValue)")
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }

            if let msg = engine.state.failed {
                failureCard(msg)
            }

            VStack {
                HStack {
                    Button {
                        exitToHome()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 22, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: 52, height: 52)
                            .background(Circle().fill(Color.black.opacity(0.62)))
                            .overlay(Circle().stroke(Color.white.opacity(0.25), lineWidth: 1))
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    Spacer(minLength: 0)
                }
                Spacer(minLength: 0)
            }
            .padding(.top, 14)
            .padding(.leading, 18)

            VStack {
                Spacer(minLength: 0)
                miniBar
                    .allowsHitTesting(false)
                HStack {
                    Button {
                        NVTrace.mark("lite-escalate", "手动升完整控制条")
                        liteUI = false
                    } label: {
                        Text("轻量模式 · 载入完整控制条")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.black)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(Theme.gold.opacity(0.92)))
                    }
                    .buttonStyle(.plain)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 14)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity))
    }

    var body: some View {
        // 这一页第一次建出来时记一笔。它要是没出现，就说明死在上一步（转场 / 建页）里。
        let _ = NVTrace.markOnce("player-body",
                                 "player-body",
                                 "web115=\(show115Web) web兜底=\(showWebFallback) 地址=\(resolvedURL == nil ? "还没取到" : "有了")")
        Group {
            if uiReady {
                playContent
            } else {
                bootVeil
            }
        }
        .onChange(of: engine.state.failed) { msg in
            autoHealIfNeeded(msg)
        }
        .onChange(of: engine.state.embeddedChineseSub) { yes in
            // 内核报出「片子里自带中文轨」：把可能已经挂上的外挂字幕撤掉，
            // 用片子里那条。只在自动挂的情况下撤——你自己导入的字幕不动。
            if yes { markEmbeddedChinese() }
        }
        .onChange(of: engine.state.paused) { paused in
            if paused {
                // 用户自己按了暂停：控制条亮出来并留着
                showControls()
            } else {
                // 开播 / 继续播：重新计时，到点就收
                scheduleHide(force: true)
            }
        }
        .statusBarHidden(true)
        // 底下那条横条（Home indicator）也一起藏掉，全屏就真的只剩画面
        .persistentSystemOverlays(.hidden)
        .preferredColorScheme(.dark)
        .animation(.easeInOut(duration: 0.2), value: controlsVisible)
        // 控制条一展开/收起，字幕跟着挪一下。
        // 不挪的话：mpv 默认把字幕压在最底下（sub-pos 100），而底部那条常显的
        // 迷你进度条和展开后的按钮排正好占着那一块——字幕就在它后面，
        // 屏幕上看着就像「这一段没字幕」。这不是识别没出字，是被盖住了。
        .onChange(of: controlsVisible) { _ in
            applySubPosition()
            if controlsVisible {
                miniBarHideWork?.cancel()
                miniBarVisible = true
            }
        }
        .onAppear {
            NVTrace.mark("player-appear", westZone ? "欧美区" : item.sourceValue)
            // 这一轮进程里播放页真的建起来了：心跳探子从这儿才开始跳，
            // 进程一重启这个标记自动没了（334 拿落盘的旗当开关，重启后还在片墙上一路跳假心跳）。
            NVTrace.playerLive(true)
            // 进了播放页就先立旗：下次启动判定「上次是不是死在起播这一段」看它，
            // 不再指望最后一行里刚好有个 player-* 的字样。
            PlayGuard.enterPlayer()
            // 专线端口先起：起播时 resolvedURL 要同步拿到地址，不能等到取流那一刻
            if NVPlayLine.enabled { HLSRelay.shared.warmUp() }
            // 转场落定再把整棵播放页建起来：这一帧只背一个黑底，
            // 别让第一帧同时去建控制条、面板、手势层和封面。
            // 省内存档（上次死在起播 / 起播前就占得满）再往后多让一拍。
            let slimNow = PlayGuard.slim
            let buildDelay: Double = slimNow ? 0.95 : 0.35
            let controlsDelay: Double = slimNow ? 1.9 : 0.8
            // 335：手势层故意比画面层再晚半秒——334 的死点就在「一次建完」这一下。
            let layerBDelay: Double = buildDelay + (slimNow ? 1.6 : 0.6)
            DispatchQueue.main.asyncAfter(deadline: .now() + buildDelay) {
                guard !uiReady else { return }
                ImageStore.shared.trimMemory()
                NVTrace.mark("ui-build-start", slimNow ? "省内存档·晚建整棵树" : "常规建整棵树")
                uiReady = true
                // 这一帧是同步建树的：能走到下一轮 runloop，说明这棵树建完了。
                // 反过来，留痕里只有 ui-build-start、没有这一笔 = 主线程压根没回来 = 死在建树里。
                DispatchQueue.main.async {
                    NVTrace.mark("ui-build-done", controlsVisible ? "含控制条" : "先只画面层")
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + layerBDelay) {
                guard !layerB else { return }
                NVTrace.mark("ui-l1", "第二波：挂手势层")
                layerB = true
            }
            // 控制条比整棵树再晚一点亮：先把画面层稳稳送上去，再挂那两百多行。
            DispatchQueue.main.asyncAfter(deadline: .now() + controlsDelay) {
                if !controlsVisible {
                    NVTrace.mark("controls-build", "挂控制条")
                    showControls()
                }
            }
            // 只留本地开着：远程片一律不起播，别让它一头撞上去转圈。
            // 本地片不受影响（下面那条 isLocalItem 分支本来就是零网络）。
            if !isLocalItem, LocalOnlyMode.shared.enabled {
                flash("只留本地模式开着：远程片要联网才能放，本地片照常播")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { dismiss() }
                return
            }
            applySubPosition()
            // 字幕候选放后台算：这一下以前压在 body 上，跟建内核抢主线程
            loadLocalSubtitleCandidates()
            // 构建号角标：看一眼就够，8 秒自己淡掉，不碍事
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                withAnimation(.easeInOut(duration: 0.6)) { showBuildTag = false }
            }
            // 本地文件：整条路里不该有任何网络环节。
            // · 不跑探针（file:// 拿去请求必然失败，跑完还会被当成「这条流废了」去 115 / 外站找同一部）
            // · 不启换源看门狗（本地文件卡住只可能是解码跟不上，没有「换源」这回事）
            // · 字幕照旧：片子自带的中文轨优先，没有就挂同名字幕文件
            if isLocalItem {
                scheduleHide()
                showGestureTipIfNeeded()
                loadRemoteSubtitleIfNeeded()
                // 只留首帧自查：13 秒没画面说明这档解码啃不动，提示换解码
                scheduleFirstFrameCheck()
                return
            }
            if westZone {
                // 起播先把 pickcode 清空：这一步要按片名去 115 里对出真实文件，
                // 不能拿片单里的条目 id 先顶上（那是上一版的老毛病，对不上就一路取不到）。
                pending115Pick = ""
                // 115 要说失效了，就直接把码摆出来：以前是自己一头撞上去、
                // 转半天再甩一句「没给流」，人还得自己去设置里翻登录入口
                if cloudLoginBroken { showCloudLogin = true }
                // 欧美区起播：先在 115 里对出真实文件（pickcode），直链优先。
                // 直链没接住就清缓存重取一条新签名；原生这条路被 115 网关整条按住
                // （403 空包）时，改由「115 内核播」放同一部——换的是谁发请求，不是片源。
                // 不落全网欧美站；同片中字版另走内容比对那条旁路（见 startSehuaContentCompare）。
                westDirectRetried = false
                westWebTried = false
                westRefillCount = 0
                westNativeKnownBlocked = false
                Task { @MainActor in
                    NVTrace.mark("west-pick-start")
                    let pick = await resolve115Pick()
                    if !pick.isEmpty { pending115Pick = pick }
                    NVTrace.mark("west-pick-done", pick.isEmpty ? "没对上" : "对上了")
                    await resolveCloud()
                    NVTrace.mark("west-cloud-done", cloudURL == nil ? "没取到直链" : "直链到手")
                }
                // 115 直链照旧先上（主路不动）。同时在后台去色花堂比一遍同一部：
                // 比中了、日期和厂牌都对得上，就换成那份现成的中字版播。
                // 11-24：这一路以前跟取流同一秒起跑，两条网络流 + 两次全库比对挤在起播
                // 那一帧上；现在错开 1.2 秒，先让主路把直链取回来。
                // 334：留痕证明死点是「播放页建出来之后 2～3 秒」——正好压在这条比对上，
                // 再往后让开，省内存档让得更远。
                let sehuaDelay: Double = PlayGuard.slim ? 4.6 : 2.6
                DispatchQueue.main.asyncAfter(deadline: .now() + sehuaDelay) {
                    Task { @MainActor in
                        NVTrace.mark("sehua-start", "起播后 \(Int(sehuaDelay))s 才去比对")
                        await startSehuaContentCompare()
                    }
                }
                scheduleHide()
                startWatchdog()
                loadRemoteSubtitleIfNeeded()
                scheduleFirstFrameCheck()
                return
            }
            // 纯英文名的 115 条目（知名女优 / MELISSA / MILFY 那几类）就是欧美片，
            // 一样在后台比一遍同片中字版：比中了换，比不中当没发生，这条播放路不动。
            if compareZone {
                let d: Double = PlayGuard.slim ? 4.6 : 2.6
                DispatchQueue.main.asyncAfter(deadline: .now() + d) {
                    Task { @MainActor in
                        NVTrace.mark("sehua-start", "起播后 \(Int(d))s 才去比对")
                        await startSehuaContentCompare()
                    }
                }
            }
            // 115 库（日本区 / 破解区 / 4K 区这些非欧美条目）：按你的要求交给
            // 115 自己的网页播放器播（浏览器播方式）。它接不住（还没转码 / 分片断 /
            // 二十秒没画面）会自动回 115 原档直链，直链也不通才往下兜。
            // 设置里「115 库里的片：用 115 浏览器播」关掉就还按直链 + 内核硬解优先。
            if item.source == "115", !westZone, CloudLibrary.preferWeb115, !show115Web,
               !item.id.isEmpty {
                let pick = item.id
                pending115Pick = pick
                Task { @MainActor in
                    // 115 的网页播放器只认它自己转好码的那份清单：刚离线完的 4K 原档
                    // 常常还没转码，开进去就是一整张黑页干等二十秒。
                    // 先问一句「这边转好码没有」，有清单才走浏览器播，没有直接上直链。
                    let hlsOK = await Cloud115.shared.hasPlayableHLS(pickcode: pick)
                    if hlsOK, open115WebPlayer("115 库里的片，用 115 浏览器播") {
                        scheduleHide()
                        startWatchdog()
                        loadRemoteSubtitleIfNeeded()
                        scheduleFirstFrameCheck()
                        return
                    }
                    // 没转码 / 这一页开不起来：直接用 115 原档直链 + 内核硬解
                    await resolveCloud()
                    scheduleHide()
                    startWatchdog()
                }
                return
            }
            // 这部是免登录通道进来的（片单里已经填了公开源直链）：把索引那条挂上，
            // 直链失效时才知道回哪个片源页重取
            if item.tags.contains("免登录"), freeHit == nil,
               let hit = FreeSource.shared.hit(for: item.code) {
                freeHit = hit
                if freeURL == nil { freeURL = playURL }
            }
            // 全网无码专区进来的：先按番号去公开源找一条免登录直链（1080 原档最好），
            // 找不到就去原站页解一条直链；两条都不成，才老实待在内嵌页里播
            // 115 网盘第一优先：日本这批（站上 Jasna / LTX 两区）只要 115 里有同一部，
            // 就先取 115 原档，公开源只当兜底
            if wantsCloudFirst {
                Task { @MainActor in await preferCloudFirst() }
            }
            if item.source == "wumaweb" {
                Task { @MainActor in
                    if !item.code.isEmpty, await openFree() { return }
                    await resolveEmbed()
                }
            }
            scheduleHide()
            showGestureTipIfNeeded()
            loadRemoteSubtitleIfNeeded()
            startWatchdog()
            runProbe(resolvedURL)
            scheduleFirstFrameCheck()
        }
        .onChange(of: engine.state.time) { t in
            // 本地字幕覆盖不到片尾时，播到断口前提示一次
            localSubHandoverIfNeeded(t)
        }
        .onChange(of: engine.state.ended) { _ in }
        .onChange(of: engine.state.tracksProbed) { probed in
            _ = probed
            // 轨道表出来了：控制条那颗「音轨」才能显示这部有几条、现在听的是哪条
            engine.refreshAudioTracks()
        }
        .onChange(of: show115Web) { web in
            // 换到网页播这条线：内核那条轨已经不在了，音轨表跟着清空，
            // 免得按钮上还挂着上一部的条数，点开还列出上一部的轨
            if web { engine.audioTracks = [] }
        }
        .onChange(of: showWebFallback) { web in
            if web { engine.audioTracks = [] }
        }
        .onChange(of: engine.state.duration) { d in
            // 控制条收起来的那一刻内核还没报出时长：底部那条细进度条会一直空着，
            // 淡出计时又早跑完了，之后时长真到了它不会自己回来（看着就是没进度条）。
            // 这里补亮一次，让人看到「进度有了」再按设置淡掉。
            guard d > 1, !controlsVisible, !show115Web else { return }
            showMiniBar()
        }
        .onChange(of: engine.state.duration) { d in
            // 换成色花堂那条之后核对一次片长：对不上就是比错了片，自动退回
            checkSehuaDuration(d)
        }
        .onChange(of: engine.state.duration) { d in
            // 时长读到了 = 内核这边视口算好了，这时再落一次字幕位置最稳
            // （进页面那一瞬间 controller 可能还没建好，早设会被丢掉）
            if d > 1 { applySubPosition() }
        }
        .onChange(of: engine.state.duration) { d in
            // 115 直链起播那一刻内核还报不出时长，头一遍只能按片库时长核。
            // 真时长一出来就补一次（只补一次），免得好字幕卡在「时长对不上」这关
            guard d > 1, !subBusy, remoteSub == nil, !subRetriedWithDuration else { return }
            subRetriedWithDuration = true
            loadRemoteSubtitleIfNeeded()
        }
        .onChange(of: scenePhase) { phase in
            guard phase == .active else { return }
            // 正在正常播着就别动它；否则从后台回来先看一眼手上这条还新不新
            if engine.state.videoWidth > 0, !engine.state.paused, engine.state.failed == nil { return }
            if renewable, liveURL != nil, liveIsStale {
                refreshIfStale("这条流签了 \(StreamProbe.ageText(liveAge ?? 0))，正在换一条新的…")
            } else if resolvedURL != nil {
                runProbe(resolvedURL)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NVPlayLine.failedNote)
                    .receive(on: DispatchQueue.main)) { note in
            // 专线整条没接住：把地址换回原路，并让内核重来一次。
            // 不这么做的话内核攥着 127.0.0.1 那条 502 一直重试，屏幕上只剩黑。
            guard let sid = note.userInfo?["sid"] as? String else { return }
            guard lineDownSid != sid else { return }
            lineDownSid = sid
            flash("专线这条没接住，已经换回原来的线路")
            engine.state.failed = nil
            sessionID += 1
        }
        .onChange(of: sessionID) { _ in
            // 换了流 / 换了解码：内嵌字幕那条声明重新判一次
            ignoreEmbeddedClaim = false
        }
        .onChange(of: resolvedURL?.absoluteString) { value in
            guard let value, let u = URL(string: value) else { return }
            runProbe(u)
            scheduleFirstFrameCheck()
            if u.host == "127.0.0.1" {
                relayCheck = "在测…"
                Task { @MainActor in
                    relayCheck = await HLSRelay.shared.runSelfCheck(local: u)
                }
            } else if isCloudItem {
                relayCheck = "内核拿到的是直连地址（没走中转）"
            }
            // 第一次找字幕的时候，这部片在 115 里的位置可能还没定下来
            // （同目录字幕要目录 id，非 115 专区进来的还要先反查到 pickcode）。
            // 流确定了再补一次，别让最准的那条路因为时序错过就永远不试。
            if !subRetriedAfterResolve, remoteSub == nil, !subBusy {
                subRetriedAfterResolve = true
                loadRemoteSubtitleIfNeeded()
            }
        }
        .onDisappear {
            NVTrace.playerLive(false)
            stopWatchdog()
            frameCheck?.cancel()
            frameCheck = nil
            saveProgress()
        }
        .fullScreenCover(isPresented: $showCloudLogin) {
            Login115View()
        }
        // 115 说这个号要验证：把 115 自己的验证页直接开在这个 App 里，
        // 验完关掉就自动重取一次地址，不用退出去重进
        .fullScreenCover(isPresented: $show115Verify) {
            Cloud115VerifyView {
                show115Verify = false
                Task { await resolveCloud(fresh: true) }
            }
        }
        .onChange(of: show115Web) { on in
            // 进 115 内核播：控制条先亮出来，四秒后自己收
            web115HideWork?.cancel()
            web115Scrubbing = false
            web115Paused = false
            if on {
                web115Cur = 0
                web115Dur = 0
                web115BarVisible = true
                scheduleWeb115Hide()
            } else {
                web115BarVisible = true
            }
        }
        .onChange(of: web115Dur) { d in
            // 时长第一次真读到：这时候才谈得上「拖得动」。控制条要是已经收起来了，
            // 把底部那条细线补亮一次——不然它只在收那一刻亮过，早淡没了，
            // 用户看到的就是「播着播着进度条没了」。
            guard d > 1, !web115BarVisible else { return }
            showWeb115Thin()
        }
        .onChange(of: showCloudLogin) { open in
            guard !open else { return }
            // 登录回来就立刻重取一次地址
            if isCloudItem, cloudURL == nil {
                Task { await resolveCloud() }
            }
            guard Cloud115.shared.isLoggedIn else { return }
            if show115Web {
                // 115 播放页正开着：带着新的登录态从刚才那一秒重开一遍
                web115Failed = false
                web115FailCount = 0
                chainDone = true
                web115ReloadToken += 1
                return
            }
            // 刚才被挤到 missav 那边了：115 登上了就换回 115 浏览器播
            Task { @MainActor in
                if let pc = await findIn115Online() { pending115Pick = pc }
                if open115WebPlayer("115 登上了，改用 115 浏览器播") {
                    showWebFallback = false
                }
            }
        }
        .sheet(isPresented: $pickServer) {
            serverSheet
        }
        .sheet(isPresented: $showOptions) {
            PlaybackOptionsView(engine: engine,
                                item: item,
                                barSize: $barSize,
                                onPickSubtitle: { openLocalSubtitlePicker() },
                                onClose: { showOptions = false },
                                flash: { flash($0) })
        }
    }

    // MARK: - 黑屏自查

    /// 面板里的全部现场：探针问了什么 + 内核怎么说的。可以一键复制发我
    private var diagBody: String {
        var lines: [String] = []
        let vShort = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let vBuild = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        lines.append("构建：\(vShort) (\(vBuild))")
        lines.append("片名：\(item.displayTitle)")
        lines.append("来源：\(item.sourceValue) · 番号 \(item.code.isEmpty ? "—" : item.code)")
        lines.append("专线：\(NVPlayLine.shared.statusLine)")
        for l in NVPlayLine.shared.detailLines { lines.append("  " + l) }
        if subBusy {
            lines.append("字幕：正在匹配…")
        } else if subConf > 0, remoteSub != nil {
            lines.append("字幕：已挂 \(subConf)% · \(subNote)")
        } else if subMissed {
            lines.append("字幕：没找到匹配的（番号不对、时长对不上、或站里就没中文）")
        } else {
            lines.append("字幕：还没开始找")
        }
        let kind: String
        if isCloudItem { kind = "115 网盘" }
        else if isMissAV { kind = "missav" }
        else if item.source == "wumaweb" { kind = "全网无码（原站页 / 免登录源）" }
        else if renewable { kind = "片源站实时换流" }
        else { kind = "站上直链" }
        lines.append("播放方式：\(kind)")
        if show115Web {
            lines.append("现在走的是：115 浏览器播" + (web115Guest ? "（免登录身份）" : ""))
        } else if onCloudDirect {
            lines.append("现在走的是：115 网盘直链（内核硬解）")
        }
        if cloudViaRelay {
            lines.append("取流：本机中转（清单和分片同一个身份，115 那头看到的是同一个人）")
            lines.append("中转：\(HLSRelay.shared.statusLine)")
            if !relayCheck.isEmpty { lines.append("中转自检：\(relayCheck)") }
        } else if isCloudItem && show115Web {
            // 内核播这一趟根本不经过本机中转：流量是浏览器这条栈直接打给 115 的。
            // 以前这里会顺手打印一句「交给内核对直连必黑」的自检提示，
            // 可条件是「115 片 + 不走中转」——内核播正好满足，于是每次正常播放都误报一次。
            lines.append("取流：115 内核播（浏览器网络栈直接向 115 取，不走本机中转）")
        } else if isCloudItem {
            lines.append("取流：直连 115（原生请求；403 空包就自动换内核播，不用你动手）")
            lines.append("中转：\(HLSRelay.shared.statusLine)")
        }
        // 兜底那几条路各自通不通，一次摊开：省得每次都靠截图来回猜
        let c115 = Cloud115.shared
        lines.append("115：\(c115.isLoggedIn ? "已登录" : "没登录（兜底走不了网盘）") · 库里 \(CloudLibrary.shared.count) 部")
        if c115.isLoggedIn {
            if item.source == "115", !item.id.isEmpty {
                lines.append("115 里这部：条目自带 pickcode，能直接浏览器播")
            } else if let n = findIn115() {
                lines.append("115 里这部：有（\(n.cat)\(n.res.isEmpty ? "" : " · " + n.res)）")
            } else {
                lines.append("115 里这部：没匹配到")
            }
        }
        if westDirectOnly {
            // 欧美区只走 115 直链：网页播 / 全网站那几条不再列出来误导
            lines.append("欧美区播放：115 直链优先；原生请求被 403 时自动换「115 内核播」这一部")
            // 内核播的时候「直链没取到」是预期内的（原生请求被 403 按住），
            // 单写一句「还没取到」会让人以为片子取不到了，所以把两种情形分开写。
            if onCloudDirect {
                lines.append("115 直链：已用上")
            } else if cloudURL == nil {
                lines.append("115 直链：原生请求没取到（被 403 按住时正常，已经改内核播）")
            } else {
                lines.append("115 直链：取到了，但原生这条路没接住（已经改内核播）")
            }
            // 内核播这一级以前在诊断里是隐形的：屏幕上写着「已自动换内核播」，
            // 实际开没开、开过几次、页面里被哪一步拦住，一个字都看不到。
            var kernelLine = "试过 \(web115Attempts) 次"
            if show115Web { kernelLine += " · 正在这页里播" }
            if web115Failed { kernelLine += " · 最近一次没起画面" }
            if !web115DiagLog.isEmpty {
                let chainText = web115DiagLog.joined(separator: " → ")
                kernelLine += " · 页内：\(chainText)"
            } else if !web115DiagNote.isEmpty {
                kernelLine += " · 页内：\(web115DiagNote)"
            }
            if show115Web, !web115PageState.isEmpty {
                kernelLine += " · 页面状态：\(web115PageState)"
            }
            lines.append("115 内核播：\(kernelLine)")
        } else if !c115.isLoggedIn {
            lines.append("115 浏览器播：走不了（115 没登录，登一下就能用它播）")
        } else if canPlayIn115Web {
            lines.append("115 浏览器播：可用" + (show115Web ? "（正在用）" : "（直链取不到会自动切过来）"))
        } else {
            lines.append("115 浏览器播：库里没对上这部")
        }
        if chainKind != .none {
            lines.append("播放来源：\(chainKind.badge)\(chainNote.isEmpty ? "" : "（" + chainNote + "）")")
        }
        if compareZone {
            let note = shtNote.isEmpty ? SehuaPlaySource.lastNote : shtNote
            lines.append("色花堂同片中字版：\(note.isEmpty ? "还没比" : note)")
            if !shtFileName.isEmpty { lines.append("本片文件名：\(shtFileName)") }
            if shtApplied { lines.append("色花堂：正在用它播（\(chainURL?.host ?? "—")）") }
            if let b = shtOfferBest {
                lines.append("比对依据：\(b.basis.isEmpty ? "—" : b.basis.joined(separator: "、"))（置信度 \(b.confidence)%）")
            }
        }
        if item.source == "wumaweb" {
            if let u = embedResolved {
                lines.append("直链解析：已解到 \(embedQuality)（\(embedVia)），内核直接播")
                lines.append("直链：\(u.absoluteString)")
            } else {
                let state = embedResolving ? "正在解…" : (embedNote.isEmpty ? "还没解" : embedNote)
                lines.append("直链解析：\(state)")
                if !item.embedURL.isEmpty { lines.append("原站页：\(item.embedURL)") }
            }
        }
        let verdict: String
        if engine.state.videoWidth > 0 {
            verdict = "已经有画面：\(engine.state.videoWidth)×\(engine.state.videoHeight)"
        } else if show115Web, kernelShowsPicture {
            // 内核播里画面是真出来了：这时候最容易被上面那几句「探针 403」吓到，
            // 所以结论先把它说清楚——403 是 115 的规矩，不影响看片。
            verdict = "正常：这一部在 115 内核播里已经出画面（\(web115PageState)）。原生请求 403 是 115 只放浏览器那条网络栈，不影响播放"
        } else if engine.probeReachable == false {
            if engine.probeNeedsVerify {
                verdict = "115 是这个号要验证一下，不是片子坏了、也不是网络的事——探针拿回来的原话：「\(Cloud115.plain(engine.probeSaid))」"
            } else if engine.probeTimedOut {
                verdict = "取清单这一步两次都超时了——不是握手被掐、也不是签名或登录的事，是这条线路到站上的首包一直没回来（慢或被限速）"
            } else if engine.probeTransportBlocked {
                verdict = "你这条线路连到这个片源域名的服务器握不上手（传输层就断了）——签名、登录、片源有没有货都不相干，换签名没用"
            } else if let age = liveAge ?? engine.probeSignatureAge, age > PlaybackTuning.maxListAge {
                verdict = "这条流的分片签名签于 \(StreamProbe.ageText(age))，已经过期（403 就是它），不是播放器的事"
            } else if westDirectOnly {
                // 这条不是片源问题，也不是播放器问题：115 只给浏览器那条网络栈放流，
                // App 自己发请求（含本机中转）一律 403 空包。这一区已经改成自动换内核播。
                verdict = "115 只给浏览器那条网络栈放流：App 自己发请求一律 403 空包（下面探针就是这个）。这一区已经改成自动换「115 内核播」，不用你动手"
            } else {
                verdict = "这条流本身取不到（看下面探针），不是播放器的事"
            }
        } else if engine.probeReachable == true {
            verdict = "流是通的，画面没出来 → 播放内核的问题，点「换解码」"
        } else {
            verdict = "还在测，看下面结果"
        }
        lines.append("结论：\(verdict)")
        if engine.probeNeedsVerify {
            lines.append("怎么修：点下面「去 115 验证」，把 115 那一页走完，回来自己接着播。重扫码没用——它要的不是登录，是验证")
        } else if engine.probeReachable == false, engine.probeTimedOut {
            lines.append("怎么修：超时已经自动放宽时限重试过一轮。还超时就换 Wi-Fi / 蜂窝再点一次——换了网络就通，是这条线路的问题；换网络一样超时，是站那头慢")
            lines.append("网络自检：" + (netCheckDone ? "看下面「网络自检」那几段，DNS / TCP / TLS 哪一段卡住写得很清楚" : "正在跑，等一下会出现在下面"))
        } else if engine.probeReachable == false, engine.probeTransportBlocked {
            lines.append("怎么修：换 CDN 域名 / 回片源页重抓 / 接 115，这三步已经会自动跑。三条都不通就是这台设备到这家 CDN 被线路掐了，换网络（走代理）才会好")
        } else if engine.probeReachable == false, (liveAge ?? 0) > PlaybackTuning.maxListAge {
            lines.append("怎么修：签名到期会自动去片源站现换一条；换不到就直接接 115，再接 missav，不用你点。两级都没有才是这部真没源")
        }
        lines.append("")

        if engine.probeLines.isEmpty {
            lines.append("—— 探针 ——")
            if embedURL != nil, resolvedURL == nil {
                lines.append("没跑：这部要先解原站直链，解到了内核才启动、探针才开始；现在还没解到")
            } else {
                lines.append("还没跑（这台机器可能连不上片源站，或还没开始探）")
            }
        } else {
            lines.append("—— 探针 ——")
            lines.append(contentsOf: engine.probeLines)
        }
        lines.append("")
        lines.append("")
        lines.append("—— 播放内核 ——")
        if show115Web {
            // 内核播这一部时画面归网页，mpv 从头到尾没参与——
            // 以前这里照样打印「内核还没启动：这条流没过探针」，看着像出错，其实是正常的。
            lines.append("内核没启动：这一部交给 115 网页播放器在放，mpv 不参与（正常）")
        } else if let controller = engine.controller {
            lines.append(controller.diagnostics())
        } else if engine.probeReachable == false {
            lines.append("内核还没启动：这条流没过探针（分片取不到），播放器根本没打开——不是内核崩了，换到能用的流它自己就起来")
        } else if resolvedURL == nil {
            if embedURL != nil {
                lines.append("内核还没启动：原站直链没解到（\(embedNote.isEmpty ? "还在解" : embedNote)），现在显示的是内嵌网页，网页自己会播，内核不启动")
            } else {
                lines.append("内核还没启动：还没有可播的地址，播放器没打开")
            }
        } else {
            lines.append("内核还没启动：播放器这会儿没挂上，点「重开一次」")
        }

        // 中转这一层以前在诊断里是隐形的：屏幕上只写「取流：本机中转」，
        // 但中转到底有没有从上游拿到过一个字节，只有这一行说得清。
        // 「还在等首包」和「上游已经明确没给」是两件事，救法完全不同。
        lines.append("")
        lines.append("—— 中转上游 ——")
        lines.append(HLSRelay.shared.upstreamLine)

        if netCheckRunning {
            lines.append("")
            lines.append("—— 网络自检 ——")
            lines.append("正在量 DNS / TCP / TLS…")
        } else if !netCheckLines.isEmpty {
            lines.append("")
            lines.append("—— 网络自检 ——")
            lines.append(contentsOf: netCheckLines)
        }
        return lines.joined(separator: "\n")
    }

    /// 网络自检：把 DNS、TCP 443、TLS+HTTP 三段分开量一遍。
    /// 探针超时 / 握手断时自动跑一次，用户不用自己点。
    /// 之所以要分段：iOS 那边这四种失败（解析不了、端口连不上、握手被掐、只是慢）
    /// 在日志里长得一模一样，只有逐段量才分得开。
    @MainActor
    private func runNetCheck(auto: Bool = false) async {
        if netCheckRunning { return }
        var hosts: [String] = []
        for u in [liveURL, resolvedURL, chainURL] {
            if let h = u?.host, !h.isEmpty, h != "127.0.0.1", !hosts.contains(h) { hosts.append(h) }
        }
        if let h = URL(string: Defaults.site)?.host, !hosts.contains(h) { hosts.append(h) }
        // 同一套部署还有第二个域名（封面用的那个）：把它一起量，
        // 就能分出是「这台设备到这几个 IP 全断」还是「只有这一个域名不通」
        for h in SiteConfig.hosts("cover.hosts") where !hosts.contains(h) { hosts.append(h) }
        guard !hosts.isEmpty else { return }
        netCheckRunning = true
        netCheckDone = false
        if auto { netCheckLines = ["已自动开跑（探针超时 / 握手断触发），等几秒"] }
        let out = await StreamProbe.networkCheck(hosts: Array(hosts.prefix(3)))
        netCheckRunning = false
        netCheckDone = true
        netCheckLines = out
    }

    private var diagPanel: some View {
        ZStack {
            Color.black.opacity(0.94).ignoresSafeArea()

            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("播放诊断")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundColor(Theme.gold)
                    Spacer()
                    Button {
                        showDiagPanel = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: 34, height: 34)
                            .background(Circle().fill(Color.white.opacity(0.12)))
                    }
                    .buttonStyle(.plain)
                }

                ScrollView {
                    Text(diagBody)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.white.opacity(0.88))
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .textSelection(.enabled)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.06)))
                }

                HStack(spacing: 10) {
                    if engine.probeNeedsVerify {
                        Button {
                            showDiagPanel = false
                            show115Verify = true
                        } label: {
                            diagPill("去 115 验证", filled: true)
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        UIPasteboard.general.string = diagBody
                        flash("诊断已复制，发我就行")
                    } label: {
                        diagPill("复制诊断", filled: engine.probeNeedsVerify ? false : true)
                    }
                    .buttonStyle(.plain)

                    Button {
                        engine.decodeMode = .hardware
                        sessionID += 1
                        showDiagPanel = false
                        restartSelfCheck()
                        flash("重开一次")
                    } label: {
                        diagPill("重开一次", filled: false)
                    }
                    .buttonStyle(.plain)

                    Button {
                        if let next = DecodeMode(rawValue: engine.decodeMode.rawValue + 1) {
                            engine.decodeMode = next
                        } else {
                            engine.decodeMode = .hardware
                        }
                        sessionID += 1
                        showDiagPanel = false
                        restartSelfCheck()
                        flash("换成\(engine.decodeMode.title)再试")
                    } label: {
                        diagPill("换解码", filled: false)
                    }
                    .buttonStyle(.plain)

                    // 所有片都没画面时，最该先分清「是网络哪一段」——
                    // 以前只能靠人截图发我，现在自己点一下就把三段量给你看
                    Button {
                        Task { await runNetCheck() }
                    } label: {
                        diagPill(netCheckRunning ? "正在量…" : "网络自检", filled: false)
                    }
                    .buttonStyle(.plain)
                    .disabled(netCheckRunning)

                    if renewable || isMissAV {
                        Button {
                            showDiagPanel = false
                            autoRetried = false
                            autoRefreshAt.removeAll()
                            liveTried = false
                            Task { await renewStream(force: true) }
                        } label: {
                            diagPill("换一条新流", filled: false)
                        }
                        .buttonStyle(.plain)
                    }

                    if item.source == "wumaweb" {
                        Button {
                            autoRetried = false
                            Task { await resolveEmbed(fresh: true) }
                        } label: {
                            diagPill(embedResolving ? "正在解…" : "重新解直链", filled: false)
                        }
                        .buttonStyle(.plain)
                        .disabled(embedResolving)
                    }

                    Spacer()
                }
            }
            .padding(24)
        }
    }

    private func diagPill(_ text: String, filled: Bool) -> some View {
        Text(text)
            .font(.system(size: 12, weight: .bold))
            .foregroundColor(filled ? .black : Theme.gold)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Capsule().fill(filled ? Theme.gold : Color.black.opacity(0.4)))
            .overlay(Capsule().stroke(Theme.gold.opacity(filled ? 0 : 0.6), lineWidth: 1))
    }

    // MARK: - 中文字幕面板

    /// 面板里重新匹配一次（force = 忽略已挂的那条）
    @MainActor
    private func autoSubtitle(force: Bool = false) async {
        // 中字版正在播：自动链别动字幕（force = 用户自己点的那次，照做）
        if shtApplied, !force { return }
        // 上一次匹配卡住不动（网络半路断了）时，别让按钮看着像没反应：
        // 超过 70 秒就当它废了，直接重新来一次（一轮匹配本身 70 秒必收）
        if subBusy, let at = subBusyAt, Date().timeIntervalSince(at) < 70 { return }
        subBusy = false
        if remoteSub != nil && !force { return }
        // 自动这条路（点开面板时顺手找一次）先等轨道表、再看这片是不是自带中文字幕。
        // force = 你在面板里主动点「重新自动匹配」，那就照你的意思去找。
        if !force, Defaults.skipExternalWhenEmbedded {
            if !engine.state.tracksProbed, engine.controller != nil, !show115Web, !showWebFallback {
                for _ in 0..<16 {
                    if engine.state.tracksProbed { break }
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
            }
            if isEmbeddedChineseSubtitle() {
                markEmbeddedChinese()
                return
            }
        }
        subBusy = true
        subBusyAt = Date()
        subTip = "正在找匹配度最高的字幕…"
        let t0 = Date()
        let hit = await SubtitleAuto.auto(name: item.title, code: item.code,
                                          folderID: cloudFolderID,
                                          pickcode: isCloudItem ? item.id : "",
                                          durationHint: Double(item.duration),
                                          budget: 70,
                                          stage: { s in
                                              DispatchQueue.main.async { self.subTip = s }
                                          })
        subBusy = false
        let waited = Int(Date().timeIntervalSince(t0))
        guard let hit else {
            subMissed = true
            subConf = 0
            subNote = "这部没找到匹配的中文字幕"
            // 到点还没拿到的，别让面板再挂着「搜索中…」：
            // 明确告诉用户是「查过、没有」，不是「还在转」
            subTip = waited >= 62
                ? "查了 \(waited) 秒没拿到（字幕站里没收这部的中文）· 可导入本地字幕"
                : "没找到（字幕站里没收这部的中文）· 换番号或片名再搜一次"
            flash("这部没找到匹配的中文字幕，面板里能手动搜")
            return
        }
        apply(hit)
    }

    /// 字幕对时。网上另找的字幕不一定是跟你这部片同一个剪辑版本，
    /// 整条时间轴会整体偏移——这种只能手动推。以前没有这排按钮，
    /// 用户只能看着「人没开口字先出来」，没法自救。
    private var subTimingRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("对时")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(Theme.dim)
                Text(subOffsetSec == 0
                     ? "字幕和画面正对"
                     : (subOffsetSec > 0
                        ? "字幕往后推了 \(String(format: "%.1f", subOffsetSec)) 秒"
                        : "字幕往前拉了 \(String(format: "%.1f", -subOffsetSec)) 秒"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(subOffsetSec == 0 ? Theme.dim : Theme.gold)
                Spacer()
            }
            HStack(spacing: 6) {
                timingChip("−5s") { nudgeSub(-5) }
                timingChip("−0.5s") { nudgeSub(-0.5) }
                timingChip("归零") { setSubOffset(0) }
                timingChip("+0.5s") { nudgeSub(0.5) }
                timingChip("+5s") { nudgeSub(5) }
            }
            Text("人还没开口字幕就先冒出来 → 点 +；话都说完字才来 → 点 −。调一次就记住这部片，下次重开自动套上。")
                .font(.system(size: 10))
                .foregroundColor(Theme.dim.opacity(0.85))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.gold.opacity(0.22), lineWidth: 1))
    }

    private func timingChip(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .bold))
                .foregroundColor(Theme.gold)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.07)))
        }
        .buttonStyle(.plain)
    }

    // MARK: - 音轨面板

    /// 控制条「音轨」点开：先把内核的轨道表重读一遍（刚起播那几秒常常还是空的）
    private func openAudioPanel() {
        engine.refreshAudioTracks()
        showControls()
        showAudioPanel = true
        // 轨道表还没出来：面板开着的时候补几次，一出来就填上，不用关了再点一次
        guard engine.audioTracks.isEmpty, !show115Web, !showWebFallback else { return }
        for delay in [0.6, 1.5, 2.8] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                engine.refreshAudioTracks()
            }
        }
    }

    /// 读不到音轨表时说什么——分清楚是「网页播读不到」还是「还没解析出来」，
    /// 别让人以为是按钮坏了
    private var audioEmptyNote: String {
        if show115Web {
            return "这条是 115 网页内核播的：系统播放器只放第一条音轨、也读不到音轨表，所以这里一条都列不出来。同一部片要是能用内核播（115 直链那条路），音轨就能看到、也能切。"
        }
        if showWebFallback {
            return "网页播的时候音轨归网站那边管，App 这边读不到轨道表，切不了。"
        }
        return "轨道表还没出来——刚起播那几秒常常还是空的。等画面出来再点一次这颗按钮。"
    }

    private var audioPanel: some View {
        ZStack {
            Color.black.opacity(0.6).ignoresSafeArea()
                .onTapGesture { showAudioPanel = false }

            VStack(alignment: .leading, spacing: 13) {
                HStack(spacing: 8) {
                    Text("音轨")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(Theme.text)
                    if engine.audioTracks.count >= 2 {
                        Text("\(engine.audioTracks.count) 条")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(.black)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Theme.gold))
                    }
                    Spacer()
                    Button {
                        showAudioPanel = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(Theme.dim)
                            .frame(width: 30, height: 30)
                            .background(Circle().fill(Color.white.opacity(0.1)))
                    }
                    .buttonStyle(.plain)
                }

                if engine.audioTracks.isEmpty {
                    Text(audioEmptyNote)
                        .font(.system(size: 12))
                        .foregroundColor(Theme.dim)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    VStack(spacing: 8) {
                        ForEach(engine.audioTracks) { t in
                            audioTrackRow(t)
                        }
                    }
                    Text(engine.audioTracks.count >= 2
                         ? "点哪条就换到哪条，画面不断、不用重开这部片。"
                         : "这部片子里只有一条音轨，切开也不会有第二种声音。")
                        .font(.system(size: 10))
                        .foregroundColor(Theme.dim.opacity(0.85))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(18)
            .frame(maxWidth: 420)
            .background(RoundedRectangle(cornerRadius: 16).fill(Theme.card))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(Theme.gold.opacity(0.28), lineWidth: 1))
            .padding(.horizontal, 26)
        }
    }

    /// 一条音轨：选中的那条金圈 + 打勾，点一下切过去
    private func audioTrackRow(_ t: MPVTrackInfo) -> some View {
        var sub: [String] = []
        if !t.lang.isEmpty { sub.append(t.lang.uppercased()) }
        if t.external { sub.append("外挂") }
        if t.isDefault { sub.append("片子默认") }
        return Button {
            engine.selectAudioTrack(t.id)
            showAudioPanel = false
            flash("音轨：" + t.displayName)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: t.selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(t.selected ? Theme.gold : Theme.dim)
                VStack(alignment: .leading, spacing: 2) {
                    Text(t.title.isEmpty ? "音轨 \(t.id)" : t.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(Theme.text)
                        .lineLimit(1)
                    if !sub.isEmpty {
                        Text(sub.joined(separator: " · "))
                            .font(.system(size: 10))
                            .foregroundColor(Theme.dim)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(t.selected ? Theme.gold.opacity(0.16) : Theme.cardHi))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(t.selected ? Theme.gold.opacity(0.55) : Color.clear, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    // MARK: - 画质面板

    /// 这颗只对「115 那边真有文件」的片有意义：免账号站、本地文件没有档位可选
    private var showsQualitySwitch: Bool {
        if !qualityPickcode.isEmpty { return true }
        if !pending115Pick.isEmpty { return true }
        if chainKind == .cloud { return true }
        return directFirstZone
    }

    /// 手上正在播的那条 115 上游地址（本地中转地址要还原回上游，不然一条都对不上）
    private var currentUpstreamText: String {
        let s = (chainKind == .cloud ? chainURL?.absoluteString : cloudURL?.absoluteString) ?? ""
        guard !s.isEmpty, let u = URL(string: s) else { return s }
        return (HLSRelay.upstreamOf(u) ?? u).absoluteString
    }

    /// 画面真实分辨率——内核解出来多少报多少，不看文件名
    private var liveResLabel: String {
        let w = engine.state.videoWidth, h = engine.state.videoHeight
        guard w > 0, h > 0 else { return "" }
        if h >= 2000 || w >= 3800 { return "4K" }
        if h >= 1000 || w >= 1800 { return "1080P" }
        if h >= 700 || w >= 1200 { return "720P" }
        return "\(min(w, h))P"
    }

    /// 片名标着 2160p / 4K，画面却没到——这就是「播得动但不是 4K」的现场
    private var playingBelowClaim: Bool {
        let w = engine.state.videoWidth, h = engine.state.videoHeight
        guard w > 0, h > 0 else { return false }
        let t = (item.title + " " + item.code).lowercased()
        let claims = t.contains("2160") || t.contains("4k") || t.contains("uhd")
        return claims && h < 2000 && max(w, h) < 3800
    }

    /// 控制条那颗「画质」：现在放的是哪一档写在按钮上，点开就能换
    private var qualityButton: some View {
        let label = liveResLabel
        return Button {
            openQualityPanel()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "4k.tv")
                    .font(.system(size: 11, weight: .bold))
                Text(label.isEmpty ? "画质" : "画质 \(label)")
                    .font(.system(size: 12, weight: .bold))
            }
            .foregroundColor(playingBelowClaim ? .black : .white)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Capsule().fill(playingBelowClaim
                                       ? Theme.gold
                                       : Color.white.opacity(0.14)))
        }
        .buttonStyle(.plain)
    }

    /// 点开画质面板：现问 115 要这部片的档位表（档位地址带签名，不能预先存死）
    private func openQualityPanel() {
        showControls()
        showQualityPanel = true
        qualityOptions = []
        qualityNote = ""
        qualityAnswer = ""
        qualityBusy = "读 115 给的档位…"
        Task { @MainActor in
            var pick = qualityPickcode
            if pick.isEmpty { pick = await resolve115Pick() }
            qualityPickcode = pick
            await loadQualityOptions(pickcode: pick)
        }
    }

    private func loadQualityOptions(pickcode: String, fresh: Bool = false) async {
        guard !pickcode.isEmpty else {
            qualityBusy = ""
            qualityNote = "这一部还没在 115 里对上文件，拿不到档位表。等直链那一步跑通了再点这颗按钮。"
            return
        }
        guard let m = await Cloud115.shared.videoMeta(pickcode: pickcode, fresh: fresh) else {
            qualityBusy = ""
            qualityAnswer = ""
            qualityNote = "115 没回这部片的档位信息（可能还在转码，也可能这会儿被风控挡着）。过一会儿再点一次。"
            return
        }
        let playing = currentUpstreamText
        var out: [QualityOption] = []
        let origin = m.originURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if origin.lowercased().hasPrefix("http") {
            out.append(QualityOption(id: "origin",
                                     title: "原档 · 文件本体",
                                     detail: "\(m.res.isEmpty ? "115 没报分辨率" : m.res) · 不经过 115 转码，片名写的 4K 就是这一档",
                                     raw: origin,
                                     isOrigin: true,
                                     active: playing == origin))
        }
        let defs = m.definitions.sorted { Cloud115.defRank($0.key) > Cloud115.defRank($1.key) }
        for (name, addr) in defs {
            let rank = Cloud115.defRank(name)
            let tip: String
            if rank >= 4 { tip = "115 那边也转了 4K 档" }
            else if rank >= 3 { tip = "1080 档，画面最多到这个清晰度" }
            else if rank >= 2 { tip = "720 档，网慢的时候用它顶上" }
            else { tip = "低一档，兜底用的" }
            out.append(QualityOption(id: "def-\(name)",
                                     title: "115 转码 · \(name)",
                                     detail: tip,
                                     raw: addr,
                                     isOrigin: false,
                                     active: playing == addr))
        }
        qualityOptions = out
        qualityBusy = ""
        // 照实把 115 这次的答复写在面板上：画面只有 480 到底是因为
        // 「它手里就没有更高那一档」，还是「有、可这条没取到」——这两种解法完全不一样。
        let defTxt = defs.isEmpty ? "转码档一条都没给" : "转码档 " + defs.map { $0.key }.joined(separator: " / ")
        let originTxt = origin.lowercased().hasPrefix("http")
            ? ("原档直链有" + (m.res.isEmpty ? "" : "（\(m.res)）"))
            : "原档直链没给"
        let sizeTxt = (m.width > 0 && m.height > 0) ? "文件本体 \(m.width)×\(m.height)" : "文件本体还没解析出尺寸"
        qualityAnswer = "115 这次给的：\(defTxt) · \(originTxt) · \(sizeTxt)"
        let claim = QualityRank.claim(item.title + " " + item.code)
        if m.height > 0, claim >= 3, QualityRank.height(m.height) < claim {
            // 最要紧的一种：115 里那份文件本体就是小的。
            // 这种不是权限问题、不是 115 拦，是当初下下来的那一份就不是 4K。
            qualityNote = "115 里这份文件本体只有 \(m.width)×\(m.height)，片名写的 \(QualityRank.label(claim)) 并不在文件里——下载时抓的是小体积那一份。要真 4K 得回 115 把大体积原片换下来重下一次，换档换不出分辨率来。"
        } else if out.isEmpty {
            qualityNote = "115 这一部一条档位都没给（刚离线完还没转码的时候就这样），这会儿只能等它转完。"
        } else if !origin.lowercased().hasPrefix("http") && defs.count <= 1 {
            // 只有一条转码档、原档也没给：这不是我们没取到，是它手里就到这儿
            qualityNote = "这一部 115 手里就只有这一档（转码档只给了 \(defs.first?.key ?? "一条")、原档直链也没给），所以画面停在这儿。要更高的画质只有两条路：115 那边开「原画」档的权限，或者把这部先下载到本地——本地文件放出来就是原始画质。"
        } else {
            qualityNote = ""
        }
    }

    /// 换档：从这一刻接着放，进度不丢
    private func pickQuality(_ opt: QualityOption) {
        let pick = qualityPickcode
        guard !pick.isEmpty, qualityPicking.isEmpty else { return }
        qualityPicking = opt.id
        let back = chainKind == .cloud ? chainURL : cloudURL
        let backAt = engine.state.time
        showQualityPanel = false
        Task { @MainActor in
            var raw: URL?
            if opt.isOrigin {
                raw = await Cloud115.shared.rawOriginURL(pickcode: pick)
            } else if let u = URL(string: opt.raw) {
                raw = u
            }
            guard let r = raw else {
                qualityPicking = ""
                flash("这一档 115 这会儿没给地址")
                return
            }
            let final = await Cloud115.shared.relayed(r)
            qualityPicking = ""
            // 原档这一趟不走探测、直接上：115 常把 App 那边发的请求按 403，
            // 内核那条网络栈却过得去。所以给它自己一次机会，出不来画面再退。
            if opt.isOrigin, let b = back {
                qualityBackURL = b
                qualityBackAt = backAt
                beginOriginTrial()
            } else {
                qualityTrialToken += 1
            }
            applyChain(.cloud, url: final, pick: findIn115())
            flash("画质：" + opt.title)
        }
    }

    /// 原档这一趟盯着首帧：11 秒还没画面就退回上一档。
    /// 让人对着黑屏干等是最糟的，宁可自己退回来并把原因写清楚。
    private func beginOriginTrial() {
        qualityTrialToken += 1
        let token = qualityTrialToken
        let back = qualityBackURL
        let at = qualityBackAt
        DispatchQueue.main.asyncAfter(deadline: .now() + 11) {
            guard qualityTrialToken == token else { return }
            guard engine.state.videoWidth == 0, engine.state.time < 1, let b = back else { return }
            if at > 1 { resumeAt = at }
            applyChain(.cloud, url: b, pick: findIn115())
            flash("原档被 115 挡住了，已自动退回上一档")
        }
    }

    // MARK: - 起播后自动往上爬一档

    /// 画面已经在放、但离片名写的档差得远（片名 2160p、画面 480 这种）时，
    /// 再问 115 一遍：它手里到底有没有更高那一档？有就换上去试九秒。
    ///
    /// 为什么不在取流那一步就把最高的那条塞进内核——因为 115 常把高档的地址
    /// 对我们这边的请求回 403，探针通不过就会被跳过，最后落在 480 上。
    /// 可播起来之后内核那条链路有时候能过，所以值得再给高档一次机会；
    /// 出不来画面就当场退回，绝不停在黑屏上。
    private func startQualityLadder(pick: String) {
        ladderPick = pick
        ladderTried = false
        ladderBusy = false
        guard CloudLibrary.autoRaiseQuality, !pick.isEmpty else { return }
        guard !QualityLadderMemo.blocked(pick) else { return }
        ladderTick(step: 0)
    }

    /// 每隔 3 秒看一眼内核出画面了没，出画面了就做判断。
    /// 用一串延时不占运行循环，也免得 Timer 在后台被暂停后醒来乱动画面。
    private func ladderTick(step: Int) {
        guard step < 8 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            Task { @MainActor in
                if ladderTried || ladderBusy { return }
                guard !ladderPick.isEmpty else { return }
                // 内核还没出画面：这一跳不算，接着等
                if engine.state.videoHeight == 0 || engine.state.time <= 0.5 {
                    ladderTick(step: step + 1)
                    return
                }
                await ladderCheck()
            }
        }
    }

    private func ladderCheck() async {
        guard !ladderTried, !ladderBusy else { return }
        guard CloudLibrary.autoRaiseQuality else { return }
        if show115Web || showWebFallback { return }
        // 只认 115 直链这一条主线；换成公开源、色花之类的兜底源不归它管
        if chainKind != .none && chainKind != .cloud { return }
        let pick = ladderPick.isEmpty ? (pending115Pick.isEmpty ? item.id : pending115Pick) : ladderPick
        guard !pick.isEmpty, !QualityLadderMemo.blocked(pick) else { return }
        let claim = QualityRank.claim(item.title + " " + item.code)
        let nowRank = QualityRank.height(engine.state.videoHeight)
        // 什么时候值得折腾：差两档以上（4K 的片放成 480），或者片名写 4K 而现在只有 1080
        // （这一档是真·画质跳跃）。1080 的片放成 720 这种差一档的，不折腾。
        guard claim >= 3, nowRank > 0, claim > nowRank, (claim - nowRank >= 2 || claim == 4) else { return }
        guard let m = await Cloud115.shared.videoMeta(pickcode: pick, fresh: true), !m.flagged else { return }

        var target: URL?
        var targetName = ""
        // 原档最优先：片名写的 2160p 就是这一档，转码档怎么转都到不了
        let origin = m.originURL.trimmingCharacters(in: .whitespacesAndNewlines)
        // 比的是「115 报的文件本体分辨率」和「现在画面的真实高度」，
        // 不能拿 VideoMeta.resRank 直接比——那条刻度和画面刻度差一格（它 3 就是 4K）
        let originRank = QualityRank.height(m.height)
        if origin.lowercased().hasPrefix("http"), originRank > nowRank, let o = URL(string: origin) {
            target = o
            targetName = "原档" + (m.res.isEmpty ? "" : " · \(m.res)")
        }
        // 原档没给，就看 115 自己转的档里有没有更高一档
        if target == nil {
            let defs = m.definitions.sorted { Cloud115.defRank($0.key) > Cloud115.defRank($1.key) }
            if let top = defs.first, Cloud115.defRank(top.key) > nowRank, let u = URL(string: top.value) {
                target = u
                targetName = "115 转码 · \(top.key)"
            }
        }
        guard let t = target else {
            // 115 手里确实没有更高的那一档：说清楚一次，
            // 免得人以为是「我们没往上切」。这种情况再点一百次也是这个结果。
            let defTxt = m.definitions.isEmpty ? "没有转码档" : m.definitions.keys.joined(separator: " / ")
            let hasOrigin = m.originURL.lowercased().hasPrefix("http")
            let originTxt = hasOrigin ? "，原档那条也不比现在高" : "，原档直链也没给"
            if m.height > 0, QualityRank.height(m.height) < claim {
                // 115 里这份文件本体就是小的——跟权限、跟 115 放不放行都没关系，
                // 是下下来的那一份本身就不是 4K。这种情况只能换片源重下。
                flash("115 里这份文件本体只有 \(m.width)×\(m.height)，片名写的 \(QualityRank.label(claim)) 没进到文件里——这是下载时抓了小体积那份，得回 115 换成大体积的原片重下一遍", hold: 8)
            } else {
                flash("115 手里这部只有 \(defTxt)\(originTxt)。要更清楚的画质只有两条路：115 开原画权限，或先把这部下到本地播", hold: 6)
            }
            return
        }
        await ladderUpgrade(to: t, name: targetName, pick: pick, claim: claim)
    }

    /// 换到更高那一档，九秒没画面就退回原来那条，并记住这部片六小时内别再白等
    private func ladderUpgrade(to raw: URL, name: String, pick: String, claim: Int) async {
        ladderBusy = true
        ladderTried = true
        let back = chainKind == .cloud ? chainURL : cloudURL
        let at = engine.state.time
        guard let b = back else {
            ladderBusy = false
            return
        }
        let final = await Cloud115.shared.relayed(raw)
        ladderTargetName = name
        // 跟手动换档共用一套令牌：中途用户自己点了画质，这一趟就让位
        qualityTrialToken += 1
        let token = qualityTrialToken
        let beforeRank = QualityRank.height(engine.state.videoHeight)
        applyChain(.cloud, url: final, pick: findIn115())
        flash("片名写 \(QualityRank.label(claim))，画面只有 \(liveResLabel)，自动换成\(name)试试", hold: 4)
        DispatchQueue.main.asyncAfter(deadline: .now() + 9) {
            guard qualityTrialToken == token else {
                ladderBusy = false
                return
            }
            ladderBusy = false
            let gotW = engine.state.videoWidth
            let gotRank = QualityRank.height(engine.state.videoHeight)
            if gotW == 0 || engine.state.time < 1 {
                // 这一档 115 不放行（高档最常见的死法就是 403）：退回去，六小时别再白等
                QualityLadderMemo.markBlocked(pick)
                if at > 1 { resumeAt = at }
                applyChain(.cloud, url: b, pick: findIn115())
                flash("\(name) 115 那边没放行，已退回刚才那一档", hold: 4)
            } else if gotRank > beforeRank {
                flash("画质已升到 \(liveResLabel)", hold: 3)
            }
        }
    }

    private var qualityPanel: some View {
        ZStack {
            Color.black.opacity(0.6).ignoresSafeArea()
                .onTapGesture { showQualityPanel = false }

            VStack(alignment: .leading, spacing: 13) {
                HStack(spacing: 8) {
                    Text("画质")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(Theme.text)
                    if !liveResLabel.isEmpty {
                        Text("正在放 \(liveResLabel)")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(playingBelowClaim ? .black : Theme.text)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(playingBelowClaim
                                                       ? Theme.gold
                                                       : Color.white.opacity(0.12)))
                    }
                    Spacer()
                    Button {
                        guard !qualityReloading else { return }
                        qualityReloading = true
                        qualityBusy = "重新问 115 要档位…"
                        Task { @MainActor in
                            var pick = qualityPickcode
                            if pick.isEmpty { pick = await resolve115Pick() }
                            qualityPickcode = pick
                            await loadQualityOptions(pickcode: pick, fresh: true)
                            qualityReloading = false
                        }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(Theme.dim)
                            .frame(width: 30, height: 30)
                            .background(Circle().fill(Color.white.opacity(0.1)))
                    }
                    .buttonStyle(.plain)
                    Button {
                        showQualityPanel = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(Theme.dim)
                            .frame(width: 30, height: 30)
                            .background(Circle().fill(Color.white.opacity(0.1)))
                    }
                    .buttonStyle(.plain)
                }

                if !qualityBusy.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView().tint(Theme.gold).scaleEffect(0.8)
                        Text(qualityBusy)
                            .font(.system(size: 12))
                            .foregroundColor(Theme.dim)
                    }
                }

                if !qualityAnswer.isEmpty {
                    Text(qualityAnswer)
                        .font(.system(size: 10.5))
                        .foregroundColor(Theme.dim.opacity(0.9))
                        .fixedSize(horizontal: false, vertical: true)
                }

                // 自动升档在这部片上刚试失败过：以前是一声不吭地停六小时，
                // 用户点进来看到画质还是 480，只能以为是废的。现在把这件事摆出来，
                // 并且给一颗当场解禁的按钮（不用等冷却，也不用重开 App）。
                if !qualityPickcode.isEmpty, QualityLadderMemo.blocked(qualityPickcode) {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.up.right.circle")
                            .font(.system(size: 11))
                            .foregroundColor(Theme.gold.opacity(0.9))
                        Text("这部片刚才自动升档被 115 挡回来过，暂时没再自动试")
                            .font(.system(size: 10.5))
                            .foregroundColor(Theme.dim)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Button {
                            QualityLadderMemo.clear(qualityPickcode)
                            flash("已解禁，回到播放会自动再往上试一次")
                        } label: {
                            Text("再试一次")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(Theme.gold)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.top, 2)
                }

                if qualityOptions.isEmpty {
                    if qualityBusy.isEmpty {
                        Text(qualityNote.isEmpty ? "115 没给这部片的档位信息。" : qualityNote)
                            .font(.system(size: 12))
                            .foregroundColor(Theme.dim)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    ScrollView {
                        VStack(spacing: 8) {
                            ForEach(qualityOptions) { opt in
                                qualityRow(opt)
                            }
                        }
                        .padding(.vertical, 1)
                    }
                    .frame(maxHeight: 330)

                    Text("点哪一档都从这一刻接着放，进度不丢。\n115 的转码档最高只到 1080，片名写着 2160p 的那种，得点「原档」才是真 4K；原档万一被 115 挡住，11 秒没画面会自动退回上一档。")
                        .font(.system(size: 10))
                        .foregroundColor(Theme.dim.opacity(0.85))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(18)
            .frame(maxWidth: 440)
            .background(RoundedRectangle(cornerRadius: 16).fill(Theme.card))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(Theme.gold.opacity(0.28), lineWidth: 1))
            .padding(.horizontal, 26)
        }
    }

    private func qualityRow(_ opt: QualityOption) -> some View {
        let busy = qualityPicking == opt.id
        return Button {
            pickQuality(opt)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: opt.active ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(opt.active ? Theme.gold : Theme.dim)
                VStack(alignment: .leading, spacing: 2) {
                    Text(opt.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(Theme.text)
                    Text(opt.detail)
                        .font(.system(size: 10))
                        .foregroundColor(Theme.dim)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                if busy {
                    ProgressView().tint(Theme.gold).scaleEffect(0.75)
                } else if opt.active {
                    Text("正在放")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(Theme.gold)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(opt.active ? Theme.gold.opacity(0.16) : Theme.cardHi))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(opt.active ? Theme.gold.opacity(0.55) : Color.clear, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private var subtitlePanel: some View {
        ZStack {
            Color.black.opacity(0.6).ignoresSafeArea()
                .onTapGesture { showSubPanel = false }

            VStack(alignment: .leading, spacing: 13) {
                HStack(spacing: 8) {
                    Text("中文字幕")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(Theme.text)
                    if subConf > 0 {
                        Text("匹配度 \(subConf)%")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(.black)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Theme.gold))
                    }
                    Spacer()
                    Button {
                        showSubPanel = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(Theme.dim)
                            .frame(width: 30, height: 30)
                            .background(Circle().fill(Color.white.opacity(0.1)))
                    }
                    .buttonStyle(.plain)
                }

                if subBusy {
                    HStack(spacing: 8) {
                        ProgressView().tint(Theme.gold).scaleEffect(0.8)
                        Text(subTip ?? "正在找匹配度最高的字幕…")
                            .font(.system(size: 12))
                            .foregroundColor(Theme.dim)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else if let p = remoteSub {
                    VStack(alignment: .leading, spacing: 4) {
                        Text((p as NSString).lastPathComponent)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(Theme.gold)
                            .lineLimit(1)
                        Text(subNote)
                            .font(.system(size: 11))
                            .foregroundColor(Theme.dim)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    Text(subMissed
                         ? "这部没找到匹配的中文字幕。字幕已经下到本机的话，点下面「加载本地字幕」直接从「文件」里选，挂上就记住这部片了。"
                         : "进页面就自动找。已经下好字幕的，点「加载本地字幕」从「文件」里选一条，下次开播自动挂。")
                        .font(.system(size: 12))
                        .foregroundColor(Theme.dim)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if remoteSub != nil || subConf > 0 {
                    subTimingRow
                }

                HStack(spacing: 8) {
                    TextField("番号 / 片名", text: $subQuery)
                        .font(.system(size: 12))
                        .foregroundColor(Theme.text)
                        .autocorrectionDisabled(true)
                        .textInputAutocapitalization(.characters)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.07)))

                    Button {
                        let q = subQuery
                        Task { await searchSubtitle(q) }
                    } label: {
                        Text("搜")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(.black)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 8)
                            .background(Capsule().fill(Theme.gold))
                    }
                    .buttonStyle(.plain)
                }

                HStack(spacing: 9) {
                    Button {
                        Task { await autoSubtitle(force: true) }
                    } label: {
                        Text("重新自动匹配")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(Theme.gold)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Capsule().stroke(Theme.gold.opacity(0.7), lineWidth: 1))
                    }
                    .buttonStyle(.plain)

                    if remoteSub != nil {
                        Button {
                            subOff.toggle()
                            engine.setSubVisible(!subOff)
                            subTip = subOff ? "字幕已关" : "字幕已开"
                        } label: {
                            Text(subOff ? "开字幕" : "关字幕")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundColor(Theme.gold)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(Capsule().stroke(Theme.gold.opacity(0.4), lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        openLocalSubtitlePicker()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "folder.badge.plus").font(.system(size: 10, weight: .bold))
                            Text("加载本地字幕")
                        }
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(Theme.gold)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Capsule().fill(Theme.gold.opacity(0.16)))
                        .overlay(Capsule().stroke(Theme.gold.opacity(0.55), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }

                if let tip = subTipShown, !subBusy {
                    Text(tip)
                        .font(.system(size: 11))
                        .foregroundColor(Theme.gold.opacity(0.9))
                }
            }
            .padding(20)
            .frame(maxWidth: 430)
            .background(RoundedRectangle(cornerRadius: 16).fill(Color.black.opacity(0.94)))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(Theme.gold.opacity(0.35), lineWidth: 1))
            .padding(.horizontal, 40)
        }
    }

    /// 开播前问一遍片源站：清单在不在、第一个分片给不给。12 秒内出结论
    private func runProbe(_ url: URL?) {
        guard let url else { return }
        // 本地文件不探：探针是给网络流验分片签名的。
        // 以前拿 file:// 去 URLSession 请求，必然报「清单请求失败」，
        // 后面整条救援链就把这部本地片当成废流，跑去 115 / 外站找同名番号——
        // 转一圈还播不了，这就是本地片「有毛病」的主要来源。
        if url.isFileURL {
            engine.probeLines = ["本地文件 · 不走网络，无需探测"]
            engine.probeReachable = nil
            engine.probeSignatureAge = nil
            engine.probeRanAt = nil
            engine.probeRan = true
            engine.probeTransportBlocked = false
            engine.probeTimedOut = false
            engine.probeNeedsVerify = false
            engine.probeSaid = ""
            return
        }
        let headers = StreamProbe.headers(fromMpvField: liveHeaders)
        engine.probeLines = ["探测中…"]
        engine.probeReachable = nil
        engine.probeSignatureAge = nil
        engine.probeRanAt = nil
        engine.probeRan = false
        engine.probeTransportBlocked = false
        engine.probeTimedOut = false
        Task {
            let out = await StreamProbe.run(url: url, headers: headers)
            await MainActor.run {
                engine.probeLines = out.lines
                engine.probeReachable = out.reachable
                engine.probeSignatureAge = out.signatureAge
                engine.probeRanAt = out.signatureAge == nil ? nil : Date()
                engine.probeRan = true
                engine.probeTransportBlocked = out.transportBlocked
                engine.probeTimedOut = out.timedOut
                engine.probeNeedsVerify = out.needsVerify
                engine.probeSaid = out.detail
                // 超时 / 握手断：自动把 DNS、TCP、TLS 三段量一遍，
                // 用户复制诊断时这几行就已经在里面，不用他再点一次
                if out.timedOut || out.transportBlocked {
                    Task { await runNetCheck(auto: true) }
                }
                // 这个域名在这台设备上握手就断：记一笔，后面同批片子别再白等一遍探针
                if out.transportBlocked { BlockedCDNMemo.shared.mark(url.host) }
                // 探针证明当前这条流的第一个分片取不到：别喂给播放器转圈黑屏。
                // 从这里起一律自动处理，不再把「点重试」甩给用户：
                //   签名过期 / 分片被拒 → 先现换一条新签发的 → 换不到就直接进 115 → missav
                if out.reachable == false {
                    // 欧美区 / 115 库：探针都证明这条流本身取不到了 → 先回 115 网盘直链。
                    // engine.forcePlay 说明手上这条就是刚兜上来的那条，别再抢回去打转。
                    if directFirstZone, !onCloudDirect, !engine.forcePlay {
                        liveDiag = out.lines.last ?? ""
                        directFirstRescue(out.transportBlocked ? "你这条线路连不上这个片源域名"
                                                              : "这条流取不到了")
                        return
                    }
                    // 走的是中转，探针却说分片取不到：**绝不能因此退回直连**。
                    // 115 只有中转这一条活路（内核带不上它要的身份，直连必然
                    // `Input/output error` / `Empty segment`），退回直连等于当场判死。
                    // 而且探针不是播放器：它自己发 Range、带不带 cookie、走的 TLS 栈
                    // 都跟内核不一样，它验不通不代表内核拉不动。
                    // 所以这里先让内核真拉一次，拉不动再换一条新签名的流，仍然走中转。
                    if cloudViaRelay {
                        if cloudUnverifiedTried {
                            liveDiag = out.lines.last ?? ""
                            refresh115Stream("这条流取不动了")
                        } else {
                            cloudUnverifiedTried = true
                            flash("探针没验通，先交给播放器真拉一次")
                        }
                        return
                    }
                    // 115 这条清单是通的，只是本机提前验分片没验通：先让播放内核真拉一次。
                    // 探针在这台设备上验不出结论 ≠ 内核拉不动——内核既不发 Range，
                    // 也不带给 115 的 cookie，走的 TLS/HTTP2 栈都不一样。
                    // 真拉不动还有首帧看门狗（13 秒没画面）接手，那时候再去换源不迟。
                    if isCloudItem, cloudUnverifiedStream, !cloudUnverifiedTried {
                        cloudUnverifiedTried = true
                        flash("先直接交给播放器试一次，拉不动会自动换源")
                        return
                    }
                    let expired = out.segmentCode == 403
                        && (out.signatureAge ?? 0) > PlaybackTuning.maxListAge
                    if chainKind != .none {
                        // 现在放的已经是兜底那条了：别回头折腾原源，
                        // 直接从这一级接着往下走（115 的下一级就是 missav）。
                        // 注意这里必须排在 forcePlay 前面——换上兜底源时 forcePlay 就是 true，
                        // 排在后面这条分支永远进不来，等于兜底源废了没人管
                        if !chainBusy, !chainDone, chainStep < FallbackChain.levels {
                            liveDiag = out.lines.last ?? ""
                            liveError = "兜底这条也播不了，接着往下找…"
                            Task { await runFallbackChain() }
                        } else {
                            liveError = "这条兜底源也播不了，115、missav 和全网免账号站都试过了。点「重新找一遍」再试。"
                        }
                    } else if engine.forcePlay {
                        // 用户自己点了「用站上那份」，就按他的意思放着，不再插手
                    } else if renewable, canAutoRefresh() {
                        autoRefreshAt.append(Date())
                        autoRetried = true
                        liveTried = false
                        usedStationList = false
                        liveError = nil
                        liveDiag = ""
                        engine.state.failed = nil
                        setLive(nil)
                        if let age = out.signatureAge, expired {
                            flash("这条流签了 \(StreamProbe.ageText(age))，签名到期了，正在自动换一条…")
                        } else {
                            flash("这条流取不到了，正在自动换一条…")
                        }
                    } else if !plainUnverifiedTried, out.timedOut || out.transportBlocked {
                        // 站上直链、没有第二条可换的源：探针没验通，先让内核自己真拉一次。
                        // 探针走的是 App 自己那套请求（自己发 Range、自己的 TLS/HTTP2 栈），
                        // 内核走 ffmpeg/mpv 那一套，两者不是一回事——慢线路上探针首包超时、
                        // 内核照样能拉起来是常事。以前这儿直接进兜底链，等于播放器根本没打开，
                        // 进度永远是 0.0 / 0.0，一屏片点过去全是黑的。
                        // 现在先让内核试一次；真拉不动，13 秒首帧看门狗会接手换源。
                        plainUnverifiedTried = true
                        liveDiag = out.lines.last ?? ""
                        liveError = nil
                        engine.state.failed = nil
                        flash("探针没验通，先交给播放器真拉一次")
                    } else {
                        // 换不到新流、或者自动换的额度已经用完：直接走兜底链。
                        // 这也是 v78 之前最坑的一步——明明还有 115 和 missav 两条路，
                        // 却停在一句「点重试」上，等于让用户自己对着一部废片干瞪眼。
                        usedStationList = true
                        setLive(nil)
                        engine.state.failed = nil
                        liveDiag = out.lines.last ?? ""
                        enterFallbackChain(
                            why: out.transportBlocked ? "你这条线路连不上这个片源域名"
                                : (expired ? "这条流的签名过期了" : "这条流取不到了")
                        )
                    }
                }
            }
        }
    }

    private func restartSelfCheck() {
        frameCheck?.cancel()
        firstFrameBufferWaits = 0
        engine.state.videoWidth = 0
        engine.state.videoHeight = 0
        scheduleFirstFrameCheck()
    }

    /// 13 秒还没出画面就自动查：探针说流本身取不到 → 直接摊牌；
    /// 探针说流是通的 → 那问题在内核，换一种解码/渲染再试，最多三档
    private func scheduleFirstFrameCheck(delay: TimeInterval = 13) {
        frameCheck?.cancel()
        let work = DispatchWorkItem {
            // 现在是网页播（115 自己的播放器 / missav）：画面在内嵌页里，原生内核本来就是 0 帧，
            // 这时候换解码、换源只会把正在放的页面踢掉
            if show115Web || showWebFallback { return }
            if engine.state.videoWidth > 0 { return }
            if engine.state.failed != nil { return }
            if engine.probeReachable == false {
                let expired = (engine.probeSignatureAge ?? 0) > PlaybackTuning.maxListAge
                let chainable = !firstFrameRescued && !chainBusy && !chainDone
                    && chainStep < FallbackChain.levels
                // 签名过期 / 分片取不到都有明确的救法（换源），别拿一张诊断面板糊人一脸；
                // 真到没有备用源可走，才把面板摊开让人看现场
                if !chainable { showDiagPanel = true }
                // 探针都说这条流本身取不到了：原地换解码没意义，直接换源
                rescueFromFirstFrameCheck(expired ? "这条流的签名过期了" : "这条流本身取不到")
                return
            }
            // 还在缓冲就先等，别把正在下来的流掐了
            if engine.state.buffering {
                firstFrameBufferWaits += 1
                if firstFrameBufferWaits <= 3 {
                    scheduleFirstFrameCheck(delay: 10)
                    return
                }
                // 三十多秒一直缓着、一帧画面都没有：别再干等了，换下一档源
                rescueFromFirstFrameCheck("这条流一直缓冲，没出画面")
                return
            }
            if let next = DecodeMode(rawValue: engine.decodeMode.rawValue + 1) {
                engine.decodeMode = next
                flash("画面没出来，换\(next.title)再试一次")
                scheduleFirstFrameCheck()
            } else {
                showDiagPanel = true
                // 三档解码都试完还是没画面：多半是这家源的封装本机解不了，换一家
                rescueFromFirstFrameCheck("这家源在本机解不出画面")
            }
        }
        frameCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// 十几秒没画面、探针又不通 / 解码全试完 → 这条原源真废了，直接换源。
    /// 同一轮只兜一次：兜底链自己会按 115 → missav 往下走，不用这儿催第二遍。
    private func rescueFromFirstFrameCheck(_ why: String) {
        // 本地文件：没有源可换。三档解码都试完还没画面，把诊断摊开，让人看内核原话
        if isLocalItem {
            showDiagPanel = true
            flash("这个文件本机没解出画面，看诊断")
            return
        }
        // 欧美区：只走 115 直链。十几秒没画面 → 重取一条新直链（签名 / CDN 抽风），
        // 重取还不出画面就换「115 内核播」放同一部，不换网页播、不落全网欧美站。
        if westDirectOnly {
            guard !firstFrameRescued else { return }
            firstFrameRescued = true
            flash("\(why)，重取一条 115 直链…")
            Task { @MainActor in
                if await backTo115Direct(why) { return }
                // 重取到的地址还是没画面：115 只给浏览器那条网络栈放流，
                // 换内核播这一部。这条出口以前漏接了，屏幕上就只剩一句
                // 「点重新取 115 直链」让人一直点，怎么点都是同一屏。
                if await westKernelPlay("115 直链重取也没出画面") { return }
                liveError = "\(why)。115 直链重取也没出画面，点下面「重新取 115 直链」再试一次。"
                flash("115 直链没出画面")
            }
            return
        }
        // 欧美区 / 115 库：十几秒没画面、探针也不通 → 先回 115 网盘直链。
        // 直链这一次也不通，才顺着 115 浏览器播 → 全网欧美站 往下走。
        if directFirstZone, !onCloudDirect, !firstFrameRescued {
            firstFrameRescued = true
            flash("\(why)，回 115 网盘直链再试一次…")
            directFirstRescue(why)
            return
        }
        // 已经是全网抓来那条了：链走到头，只能回原来那家重抓，或者明说换一家
        if chainKind == .web, !chainBusy {
            firstFrameRescued = true
            Task { await refreshWebChain() }
            return
        }
        guard !firstFrameRescued, !chainBusy, !chainDone, chainStep < FallbackChain.levels else { return }
        firstFrameRescued = true
        flash("\(why)，正在自动往下换源…")
        Task { await runFallbackChain() }
    }

    /// 界面上唯一的「再来一次」：把整条链从头重跑一遍——原源现换一条，
    /// 换不到自动接 115 → missav。之前链跑完就锁死（chainDone），
    /// 这一键必须把锁解开，不然点了跟没点一样。
    private func retryEverything() {
        chainBusy = false
        chainDone = false
        chainStep = 0
        chainNote = ""
        chainKind = .none
        chainURL = nil
        chainPick = nil
        chainWebHit = nil
        chainWebHeaders = nil
        firstFrameRescued = false
        firstFrameBufferWaits = 0
        liveTried = false
        autoRetried = false
        usedStationList = false
        usedLocalList = false
        web115Failed = false
        web115FailCount = 0
        engine.state.failed = nil
        engine.forcePlay = false
        liveError = nil
        liveDiag = ""
        setLive(nil)
        Task {
            if isMissAV { await refreshMissAV(force: true) }
            else if renewable { await renewStream(force: true) }
            else { await runFallbackChain(force: true) }
        }
    }
    /// 直接按「115 里同一番号 → missav 上同一番号」往下换。
    /// 两级都试完还是没有，才把原因摊到界面上说清楚。
    private func enterFallbackChain(why: String) {
        guard !chainBusy else { return }
        // 本地文件不走兜底链
        if isLocalItem { return }
        // 欧美区：115 直链是唯一的路。先就地重取一条，重取还不行就换内核播同一部，
        // 不进兜底链、不换 115 网页播、不落全网欧美站。
        if westDirectOnly {
            firstFrameRescued = true
            liveError = "\(why)，正在重取 115 直链…"
            flash("\(why)，重取 115 直链…")
            Task { @MainActor in
                if await backTo115Direct(why) { return }
                // 重取不到：115 只认浏览器那条网络栈，换内核放同一份文件
                if await westKernelPlay("115 直链这次没接上") { return }
                liveError = "\(why)。115 直链没接上，点下面「重新取 115 直链」再试一次。"
                flash("115 直链没接上")
            }
            return
        }
        // 欧美区 / 115 库：往下兜的第一步不是网页播放器，而是回 115 网盘直链。
        if directFirstZone, !onCloudDirect {
            liveError = "\(why)，先回 115 网盘直链…"
            flash("\(why)，先回 115 网盘直链…")
            directFirstRescue(why)
            return
        }
        if chainDone || chainStep >= FallbackChain.levels {
            let tail = chainNote.isEmpty ? "" : "（\(chainNote)）"
            liveError = "\(why)\(tail)。115、missav 和全网免账号站都没找到这部，过会儿点「重新找一遍」再试。"
            return
        }
        firstFrameRescued = true
        liveError = "\(why)，正在自动往下换源…"
        flash("\(why)，正在一档一档往下找这部…")
        Task {
            await runFallbackChain()
            // 链跑完还空着：把每一级为什么没成才写出来，别让人只看到一句「播不了」
            await MainActor.run {
                if chainURL == nil, liveError == nil || (liveError?.contains("正在自动换到") ?? false) {
                    let tail = chainNote.isEmpty ? "" : "（\(chainNote)）"
                    let hint = Cloud115.shared.isLoggedIn
                        ? ""
                        : " 115 还没登录：登一下，就能在 App 里直接用 115 浏览器播这部。"
                    liveError = "\(why)\(tail)。115、missav 和全网免账号站里都没找到这部。\(hint)"
                }
            }
        }
    }

    // MARK: - 控制层

    private var controls: some View {
        VStack {
            topBar
            Spacer()
            bottomBar
        }
        .background(
            LinearGradient(colors: [.black.opacity(0.72), .clear, .clear, .black.opacity(0.82)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
                .allowsHitTesting(false)
        )
    }

    private var topBar: some View {
        HStack(spacing: 14) {
            Button {
                exitToHome()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 25, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 58, height: 58)
                    .background(Circle().fill(Color.black.opacity(0.58)))
                    .overlay(Circle().stroke(Color.white.opacity(0.22), lineWidth: 1))
                    .shadow(color: .black.opacity(0.45), radius: 6, y: 2)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 2) {
                Text(item.displayTitle)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                HStack(spacing: 7) {
                    if !item.code.isEmpty {
                        Text(item.code).font(.system(size: 11)).foregroundColor(Theme.gold)
                    }
                    if item.isNativePlayable {
                        Text("libmpv").font(.system(size: 11, weight: .semibold)).foregroundColor(Theme.dim)
                    } else {
                        Text("网页源").font(.system(size: 11, weight: .semibold)).foregroundColor(Theme.dim)
                    }
                    // 现在放的是兜底那条：标出来，你一眼知道这是谁家的流
                    if chainKind != .none {
                        Text(chainKind.badge)
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(.black)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Theme.gold))
                    }
                    // 画面真实分辨率（内核解出来多少就是多少）。
                    // 片名写着 2160p 这儿却写着 1080P，那就是在放转码档，点控制条那颗「画质」换原档。
                    if !liveResLabel.isEmpty {
                        Text(playingBelowClaim ? "\(liveResLabel) 转码档" : liveResLabel)
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(playingBelowClaim ? .black : Theme.dim)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(playingBelowClaim
                                                       ? Theme.gold
                                                       : Color.white.opacity(0.14)))
                    }
                }
            }

            Spacer()

            Button {
                if subQuery.isEmpty {
                    subQuery = SubtitleAuto.searchHint(item.title, code: item.code)
                }
                showSubPanel = true
                // 点开面板就顺手找一次：以前要再点「重新自动匹配」，
                // 点了没动静的话看着就是「字幕没反应」
                if remoteSub == nil, !subMissed, !subBusy {
                    Task { await autoSubtitle() }
                }
            } label: {
                HStack(spacing: 5) {
                    if subBusy {
                        ProgressView().tint(.black).scaleEffect(0.65)
                    } else {
                        Image(systemName: "text.bubble.fill")
                            .font(.system(size: 11, weight: .bold))
                    }
                    Text(subBusy ? "找字幕"
                         : (subOff ? "字幕关" : (subConf > 0 ? "中字 \(subConf)%" : "字幕")))
                        .font(.system(size: 12, weight: .bold))
                }
                .foregroundColor(subConf > 0 && !subOff ? .black : .white)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Capsule().fill(subConf > 0 && !subOff
                                           ? Theme.gold
                                           : Color.black.opacity(0.45)))
            }
            .buttonStyle(.plain)

            Button {
                openLocalSubtitlePicker()
            } label: {
                Image(systemName: "captions.bubble")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 50, height: 50)
                    .background(Circle().fill(Color.black.opacity(0.55)))
            }
            .buttonStyle(.plain)

            Button {
                engine.state.failed = nil
                showDiagPanel = true
            } label: {
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(Theme.gold)
                    .frame(width: 50, height: 50)
                    .background(Circle().fill(Color.black.opacity(0.55)))
            }
            .buttonStyle(.plain)

            Button {
                showOptions = true
            } label: {
                Image(systemName: "dial.max")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundColor(Theme.gold)
                    .frame(width: 50, height: 50)
                    .background(Circle().fill(Color.black.opacity(0.55)))
            }
            .buttonStyle(.plain)

            Button {
                exitToHome()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 19, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 52, height: 52)
                    .background(Circle().fill(Color.black.opacity(0.58)))
                    .overlay(Circle().stroke(Color.white.opacity(0.22), lineWidth: 1))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 22)
        .padding(.top, 10)
    }

    private var bottomBar: some View {
        VStack(spacing: 14) {
            // 进度
            HStack(spacing: 12) {
                Text(timeText(scrubbing ? scrubTime
                             : (engine.state.seeking ? engine.state.seekTarget : engine.state.time)))
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundColor(.white)
                    .frame(width: 62, alignment: .trailing)

                slider

                Text(timeText(engine.state.duration))
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundColor(Theme.dim)
                    .frame(width: 62, alignment: .leading)
            }
            .padding(.horizontal, 24)

            // 按钮排
            HStack(spacing: 16) {
                Spacer(minLength: 0)

                Button { engine.skip(-15) } label: {
                    Image(systemName: "gobackward.15")
                        .font(.system(size: 26, weight: .medium))
                        .foregroundColor(.white)
                }
                .buttonStyle(.plain)

                Button { engine.togglePause() } label: {
                    Image(systemName: engine.state.paused ? "play.fill" : "pause.fill")
                        .font(.system(size: 30, weight: .bold))
                        .foregroundColor(.black)
                        .frame(width: 62, height: 62)
                        .background(Circle().fill(Theme.gold))
                }
                .buttonStyle(.plain)

                Button { engine.skip(15) } label: {
                    Image(systemName: "goforward.15")
                        .font(.system(size: 26, weight: .medium))
                        .foregroundColor(.white)
                }
                .buttonStyle(.plain)

                Spacer(minLength: 0)

                // 右边这排都是「手动才生效」的开关：画质 / 音轨 / 铺满 / 拉伸 / 倍速
                HStack(spacing: 8) {
                    if showsQualitySwitch { qualityButton }
                    audioButton
                    fillModeButton
                    fillButton
                    speedButton
                }

                Text("\(item.isNativePlayable ? "原生" : "网页")")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(Theme.dim)
            }
            .padding(.horizontal, 22)
            .padding(.bottom, 26)
        }
    }

    /// 常显的迷你进度条：控制条收起时留在屏幕最底下。
    /// 点一下、或者从底部往上划，完整控制条立刻出来。
    private var miniBar: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)

            HStack(spacing: 10) {
                Text(timeText(engine.state.time))
                    .font(.system(size: barSize.timeFont, weight: .semibold).monospacedDigit())
                    .foregroundColor(.white.opacity(0.92))
                    .frame(width: 46, alignment: .trailing)

                GeometryReader { g in
                    let known = engine.state.duration > 1
                    let d = max(engine.state.duration, 0.01)
                    let ratio = known ? min(1, max(0, engine.state.time / d)) : 0
                    let cached = known ? min(1, max(ratio, engine.state.cachedEnd / d)) : 0
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.18))
                        if cached > ratio + 0.002 {
                            Capsule().fill(Color.white.opacity(0.32))
                                .frame(width: g.size.width * cached)
                        }
                        Capsule().fill(Theme.gold)
                            .frame(width: max(2, g.size.width * ratio))
                    }
                    .frame(height: barSize.thinHeight)
                    .frame(maxHeight: .infinity, alignment: .center)
                }
                .frame(height: barSize.thinTouchHeight)

                Text(engine.state.duration > 1 ? timeText(engine.state.duration) : "--:--")
                    .font(.system(size: barSize.timeFont, weight: .semibold).monospacedDigit())
                    .foregroundColor(Theme.dim)
                    .frame(width: 54, alignment: .leading)
            }
            .padding(.horizontal, 26)
            .padding(.top, 12)
            .padding(.bottom, 22)
            .background(
                LinearGradient(colors: [.clear, .black.opacity(0.55)],
                               startPoint: .top, endPoint: .bottom)
            )
            // 只有底部这一条吃触摸：点一下展开控制条，往上划也展开
            .contentShape(Rectangle())
            .onTapGesture { showControls() }
            .simultaneousGesture(
                DragGesture(minimumDistance: 10)
                    .onEnded { value in
                        if value.translation.height < -12 { showControls() }
                    }
            )
        }
        .ignoresSafeArea()
    }

    /// 115 内核播的控制条——全片只有这一条。
    ///
    /// 以前是两层：页面里的 video 自己带一条系统控件（能拖但看不清、点不准），
    /// 我们底下又叠了一条只读的进度条，两条几乎重合，拖起来得先猜哪条是真的。
    /// 现在系统那条已经在页面里关掉了，暂停、快进、拖进度都从这一条走。
    private var webControls: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)

            VStack(spacing: 12) {
                HStack(spacing: 12) {
                    Button {
                        web115PlayToken += 1
                        showWeb115Bar()
                    } label: {
                        Image(systemName: web115Paused ? "play.fill" : "pause.fill")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: 40, height: 40)
                            .background(Circle().fill(Color.white.opacity(0.16)))
                    }
                    .buttonStyle(.plain)

                    Button { stepWeb115(-15) } label: {
                        Image(systemName: "gobackward.15")
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 40, height: 40)
                    }
                    .buttonStyle(.plain)

                    Button { stepWeb115(15) } label: {
                        Image(systemName: "goforward.15")
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 40, height: 40)
                    }
                    .buttonStyle(.plain)

                    // 网页播的「音轨」：115 网页内核这条路上系统播放器只放第一条音轨、
                    // 读不到轨道表，点开就给一句实在话，不让按钮看着像坏的。
                    Button {
                        openAudioPanel()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "waveform")
                                .font(.system(size: 11, weight: .bold))
                            Text("音轨")
                                .font(.system(size: 11, weight: .bold))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 7)
                        .background(Capsule().fill(Color.white.opacity(0.16)))
                    }
                    .buttonStyle(.plain)

                    // 网页播的「铺满」：页面里那条 video 用 cover 撑满整块屏（裁掉上下黑边），
                    // 等比例、人物不走型。同一条路，跟「拉伸」自己挑。
                    Button {
                        engine.toggleFillCrop { flash($0) }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "aspectratio")
                                .font(.system(size: 11, weight: .bold))
                            Text(engine.fillScreen ? "已铺满" : "铺满")
                                .font(.system(size: 11, weight: .bold))
                        }
                        .foregroundColor(engine.fillScreen ? .black : .white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 7)
                        .background(Capsule().fill(engine.fillScreen
                                                   ? Theme.gold
                                                   : Color.white.opacity(0.16)))
                    }
                    .buttonStyle(.plain)

                    // 网页播的「拉伸全屏」：页面里那条 video 从 contain 换成 cover，
                    // 等比例撑满整块屏（黑边被裁掉）。同样手动开、再点还原。
                    Button {
                        engine.toggleStretchFull { flash($0) }
                    } label: {
                        Image(systemName: engine.stretchFill
                              ? "arrow.down.right.and.arrow.up.left"
                              : "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundColor(engine.stretchFill ? .black : .white)
                            .frame(width: 40, height: 40)
                            .background(Circle().fill(engine.stretchFill
                                                      ? Theme.gold
                                                      : Color.white.opacity(0.16)))
                    }
                    .buttonStyle(.plain)

                    Spacer(minLength: 0)

                    Text("\(timeText(web115Scrubbing ? web115ScrubTo : web115Cur)) / \(timeText(web115Dur))")
                        .font(.system(size: barSize.timeFont, weight: .semibold).monospacedDigit())
                        .foregroundColor(.white.opacity(0.9))
                }

                web115Slider
            }
            .padding(.horizontal, 24)
            .padding(.top, 16)
            .padding(.bottom, 22)
            .background(
                LinearGradient(colors: [.clear, .black.opacity(0.82)],
                               startPoint: .top, endPoint: .bottom)
            )
        }
        .ignoresSafeArea()
    }

    /// 唯一那条可拖的进度条：手指按哪就是哪，不等松手才动
    private var web115Slider: some View {
        GeometryReader { g in
            let d = max(web115Dur, 0.01)
            let cur = web115Scrubbing ? web115ScrubTo : web115Cur
            let ratio = min(1, max(0, cur / d))
            let w = g.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.2))
                Capsule().fill(Theme.gold).frame(width: max(2, w * ratio))
                Circle()
                    .fill(.white)
                    .frame(width: web115Scrubbing ? barSize.knobActive : barSize.knob,
                           height: web115Scrubbing ? barSize.knobActive : barSize.knob)
                    .offset(x: max(0, min(w - barSize.knob / 2,
                                        w * ratio - (web115Scrubbing ? barSize.knobActive / 2
                                                                     : barSize.knob / 2))))
            }
            .frame(height: barSize.thinHeight)
            .frame(maxHeight: .infinity, alignment: .center)
            // 触摸区给足 34pt：这条只有几像素高，贴着点很难点中
            .contentShape(Rectangle().inset(by: -12))
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        web115Scrubbing = true
                        let x = max(0, min(w, value.location.x))
                        web115ScrubTo = d * Double(x / max(w, 1))
                        showWeb115Bar()
                    }
                    .onEnded { _ in
                        let t = max(0, min(d, web115ScrubTo))
                        web115Cur = t
                        web115SeekTo = t
                        web115SeekToken += 1
                        web115Scrubbing = false
                        scheduleWeb115Hide()
                    }
            )
        }
        .frame(height: max(barSize.trackHeight, 34))
    }

    /// 控制条收起来以后底部留的那一条细线：只看得到进度，不吃触摸
    private var web115ThinBar: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)

            HStack(spacing: 10) {
                Text(timeText(web115Cur))
                    .font(.system(size: barSize.timeFont, weight: .semibold).monospacedDigit())
                    .foregroundColor(.white.opacity(0.92))
                    .frame(width: 46, alignment: .trailing)

                GeometryReader { g in
                    let known = web115Dur > 1
                    let d = max(web115Dur, 0.01)
                    let ratio = known ? min(1, max(0, web115Cur / d)) : 0
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.18))
                        Capsule().fill(Theme.gold)
                            .frame(width: max(2, g.size.width * ratio))
                    }
                    .frame(height: barSize.thinHeight)
                    .frame(maxHeight: .infinity, alignment: .center)
                }
                .frame(height: barSize.thinTouchHeight)

                // 时长还没读到就说 --:--，别拿 00:00 冒充：那看着像「这条片没长度」
                Text(web115Dur > 1 ? timeText(web115Dur) : "--:--")
                    .font(.system(size: barSize.timeFont, weight: .semibold).monospacedDigit())
                    .foregroundColor(Theme.dim)
                    .frame(width: 54, alignment: .leading)
            }
            .padding(.horizontal, 26)
            .padding(.top, 12)
            .padding(.bottom, 22)
            .background(
                LinearGradient(colors: [.clear, .black.opacity(0.55)],
                               startPoint: .top, endPoint: .bottom)
            )
            // 这条细线自己吃触摸：点一下、或者从底部往上划，完整控制条立刻出来
            .contentShape(Rectangle())
            .onTapGesture { showWeb115Bar() }
            .simultaneousGesture(
                DragGesture(minimumDistance: 10)
                    .onEnded { value in
                        if value.translation.height < -12 { showWeb115Bar() }
                    }
            )
        }
        .ignoresSafeArea()
    }

    /// 跳转中的那小块浮层
    private var seekHUD: some View {        let pct = engine.state.bufferPercent
        return VStack(spacing: 9) {
            HStack(spacing: 7) {
                Image(systemName: "goforward")
                    .font(.system(size: 15, weight: .semibold))
                Text("跳到 \(timeText(engine.state.seekTarget))")
                    .font(.system(size: 15, weight: .bold).monospacedDigit())
            }
            .foregroundColor(.white)
            ProgressView(value: Double(pct), total: 100)
                .progressViewStyle(.linear)
                .tint(Theme.gold)
                .frame(width: 150)
            Text(pct > 0 && pct < 100 ? "缓冲 \(pct)%" : (pct >= 100 ? "马上到" : "正在起流…"))
                .font(.system(size: 11))
                .foregroundColor(Color.white.opacity(0.7))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 13)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.black.opacity(0.74)))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.gold.opacity(0.35), lineWidth: 1))
        .allowsHitTesting(false)
    }

    private var slider: some View {
        GeometryReader { geo in
            let d = max(engine.state.duration, 0.01)
            let current = scrubbing ? scrubTime : engine.state.time
            let ratio = min(1, max(0, current / d))
            let w = geo.size.width

            let cached = min(1, max(ratio, engine.state.cachedEnd / d))

            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.18))
                // 已经下载/缓存到哪儿：拖着往前往后看，浅色条就是「前边还有多少是现成的」
                if cached > ratio {
                    Capsule().fill(Color.white.opacity(0.34)).frame(width: w * cached)
                }
                Capsule().fill(Theme.gold).frame(width: w * ratio)
                Circle()
                    .fill(.white)
                    .frame(width: scrubbing ? barSize.knobActive : barSize.knob,
                           height: scrubbing ? barSize.knobActive : barSize.knob)
                    .offset(x: max(0, min(w - barSize.knob / 2,
                                        w * ratio - (scrubbing ? barSize.knobActive / 2 : barSize.knob / 2))))
            }
            .frame(height: barSize.trackHeight)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        scrubbing = true
                        scrubTime = max(0, min(d, d * Double(value.location.x / max(w, 1))))
                        showControls()
                    }
                    .onEnded { _ in
                        engine.seek(to: scrubTime)
                        scrubbing = false
                        scheduleHide()
                    }
            )
        }
        .frame(height: barSize.trackHeight)
    }

    /// 控制条那颗「音轨」：这条片有几条音轨、现在听的是哪条，点开直接选。
    /// 欧美片不少是双音轨（英文原声 + 别的一条），以前只能进设置面板翻，现在点一下就换。
    /// 只有一条音轨时按钮不亮（灰的），点开也会说清楚「这部就一条」。
    private var audioButton: some View {
        Button {
            openAudioPanel()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "waveform")
                    .font(.system(size: 11, weight: .bold))
                Text(engine.audioTrackLabel)
                    .font(.system(size: 12, weight: .bold))
            }
            .foregroundColor(engine.audioTracks.count >= 2 ? .black : .white)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Capsule().fill(engine.audioTracks.count >= 2
                                       ? Theme.gold
                                       : Color.white.opacity(0.14)))
        }
        .buttonStyle(.plain)
    }

    /// 控制条那颗「铺满」：等比例放大到铺满整块屏、片子自带的黑边一并裁掉，人物不走型。
    /// 跟旁边的「拉伸」摆在一起，自己挑：铺满不变形，拉伸是硬拉长。
    private var fillModeButton: some View {
        let on = engine.fillScreen && !engine.stretchFill
        return Button {
            engine.toggleFillCrop { flash($0) }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "aspectratio")
                    .font(.system(size: 11, weight: .bold))
                Text(on ? "已铺满" : "铺满")
                    .font(.system(size: 12, weight: .bold))
            }
            .foregroundColor(on ? .black : .white)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Capsule().fill(on ? Theme.gold : Color.white.opacity(0.14)))
        }
        .buttonStyle(.plain)
    }

    /// 一键拉伸全屏（手动开）：按一下画面硬铺满整块屏，再按一下还原。
    /// 只在这一颗按钮上生效——不自动、不记忆，进页面永远是原比例。
    private var fillButton: some View {
        Button {
            engine.toggleStretchFull { flash($0) }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: engine.stretchFill
                      ? "arrow.down.right.and.arrow.up.left"
                      : "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 11, weight: .bold))
                Text(engine.stretchFill ? "已拉伸" : "拉伸")
                    .font(.system(size: 12, weight: .bold))
            }
            .foregroundColor(engine.stretchFill ? .black : .white)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Capsule().fill(engine.stretchFill
                                       ? Theme.gold
                                       : Color.white.opacity(0.14)))
        }
        .buttonStyle(.plain)
    }

    private var speedButton: some View {
        Menu {
            ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { v in
                Button {
                    engine.setSpeed(v)
                    flash("倍速 \(v == 1.0 ? "正常" : "\(v)x")")
                } label: {
                    if abs(engine.speed - v) < 0.01 {
                        Label(v == 1.0 ? "正常" : "\(v)x", systemImage: "checkmark")
                    } else {
                        Text(v == 1.0 ? "正常" : "\(v)x")
                    }
                }
            }
        } label: {
            Text(engine.speed == 1.0 ? "倍速" : "\(engine.speed)x")
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Capsule().fill(Color.white.opacity(0.14)))
        }
    }

    /// 失败卡片上面那句「点下面…」：按这部手上还有哪几条路来写，
    /// 走不通的那条（比如没番号却让人去 missav）不再往里写
    private var failureHint: String {
        if isLocalItem {
            return "本地文件不走网络。点下面「换解码再开一次」换一档试试；三档都不行，多半是这部片的编码本机啃不动，或者文件本身坏了。"
        }
        if isCloudItem { return "点下面自检修复，我重新取一次地址。" }
        if westDirectOnly { return "点下面「重新取 115 直链」：欧美区只走 115 直链这一条，重取一条新签发的就能接着播。" }
        if canHandoffMissAVWeb {
            return "点下面「再找一次」：115 里有这部就直接用 115 浏览器播，115 里没有就交给 missav。"
        }
        return "点下面「再找一次」：115 里有这部就直接用 115 浏览器播，没有再换全网源。"
    }

    /// 包内版本号：这张卡片底下印一行，截图发过来就能看出装的是哪一版
    /// （不用再猜「是不是老包」，也不用你去设置里翻）
    private static var buildStamp: String {
        let info = Bundle.main.infoDictionary
        let v = info?["CFBundleShortVersionString"] as? String ?? "—"
        let b = info?["CFBundleVersion"] as? String ?? ""
        return b.isEmpty ? "v\(v)" : "v\(v) (\(b))"
    }

    private func failureCard(_ message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 30))
                .foregroundColor(Theme.gold)
            Text(message)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.white)
                .multilineTextAlignment(.center)
            Text(failureHint)
                .font(.system(size: 12))
                .foregroundColor(Theme.dim)

            if isLocalItem {
                HStack(spacing: 10) {
                    Button {
                        resumeAt = engine.state.time > 1 ? engine.state.time : (store.record(for: item)?.position ?? 0)
                        engine.state.failed = nil
                        if let next = DecodeMode(rawValue: engine.decodeMode.rawValue + 1) {
                            engine.decodeMode = next
                        } else {
                            engine.decodeMode = .hardware
                        }
                        sessionID += 1
                        restartSelfCheck()
                        flash("换成\(engine.decodeMode.title)再开一次")
                    } label: {
                        Text("换解码再开一次")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(.black)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 9)
                            .background(Capsule().fill(Theme.gold))
                    }
                    .buttonStyle(.plain)

                    Button {
                        resumeAt = engine.state.time > 1 ? engine.state.time : 0
                        engine.state.failed = nil
                        sessionID += 1
                        restartSelfCheck()
                        flash("重开这一部")
                    } label: {
                        Text("重开一次")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(Theme.gold)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 9)
                            .background(Capsule().stroke(Theme.gold.opacity(0.6), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.top, 2)
            }

            if isCloudItem && !renewable {
                Button {
                    engine.state.failed = nil
                    cloudURL = nil
                    Task { await repairCloud() }
                } label: {
                    Text("自检修复")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(.black)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 9)
                        .background(Capsule().fill(Theme.gold))
                }
                .buttonStyle(.plain)
                .padding(.top, 2)

                if !diagText.isEmpty {
                    Button {
                        withAnimation { showDiag.toggle() }
                    } label: {
                        Text(showDiag ? "收起检测详情" : "看检测详情")
                            .font(.system(size: 11))
                            .foregroundColor(Theme.gold.opacity(0.9))
                    }
                    .buttonStyle(.plain)

                    if showDiag {
                        Text(diagText)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Theme.dim)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: 280, alignment: .leading)
                            .padding(10)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.06)))
                    }
                }
            }

            if canHandoffMissAVWeb {
                Button {
                    Task { await openMissavWebPlayer() }
                } label: {
                    Text("交给 missav 网站播")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(Theme.gold)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 9)
                        .background(Capsule().stroke(Theme.gold.opacity(0.7), lineWidth: 1))
                }
                .buttonStyle(.plain)
            }

            if renewable || isMissAV {
                Button {
                    setLive(nil)
                    liveError = nil
                    liveTried = false
                    engine.state.failed = nil
                    Task { await renewStream() }
                } label: {
                    Text("换一条新流再试")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(.black)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 9)
                        .background(Capsule().fill(Theme.gold))
                }
                .buttonStyle(.plain)
                .padding(.top, 2)
            }

            // 原源、站上那份、换流都试过了还播不了：直接往下一级兜（115 → missav）
            if !isCloudItem {
                Button {
                    engine.state.failed = nil
                    Task { await runFallbackChain(force: true) }
                } label: {
                    Text("去 115 / missav / 全网 找这部")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(Theme.gold)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 9)
                        .background(Capsule().stroke(Theme.gold.opacity(0.7), lineWidth: 1))
                }
                .buttonStyle(.plain)
            }

            // 只要 115 里有这部，就给一条浏览器播的路：直链取不到、风控拦了都照样能看
            if canPlayIn115Web {
                Button {
                    // 欧美区那颗以前点了没反应：open115WebPlayer 在欧美区直接返回 false
                    // （要的是「同一部交给内核」，不是换源）。这里接上内核播。
                    if westDirectOnly {
                        Task { @MainActor in
                            if await westKernelPlay("手动切内核播这一部") { return }
                            fallbackActionTap()
                        }
                    } else {
                        _ = open115WebPlayer("改用 115 浏览器播")
                    }
                } label: {
                    Text(show115Web
                         ? (westDirectOnly ? "正在用 115 内核播" : "正在用 115 浏览器播")
                         : (westDirectOnly ? "用 115 内核播这一部" : "用 115 浏览器播"))
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(Theme.gold)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 9)
                        .background(Capsule().stroke(Theme.gold.opacity(0.7), lineWidth: 1))
                }
                .buttonStyle(.plain)
            } else if !Cloud115.shared.isLoggedIn {
                Button {
                    engine.state.failed = nil
                    showCloudLogin = true
                } label: {
                    Text("登录 115 再用浏览器播")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(Theme.gold)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 9)
                        .background(Capsule().stroke(Theme.gold.opacity(0.7), lineWidth: 1))
                }
                .buttonStyle(.plain)
            }

            Text(Self.buildStamp)
                .font(.system(size: 9, weight: .regular))
                .foregroundColor(Theme.dim.opacity(0.75))
                .padding(.top, 4)
        }
        .padding(26)
        .background(RoundedRectangle(cornerRadius: 16).fill(Color.black.opacity(0.85)))
        .padding(.horizontal, 60)
    }

    // MARK: - 交互

    // MARK: - 115 内核播的控制条

    /// 拖进度 / 快进后退之后，把控制条亮出来并重新计时
    private func showWeb115Bar() {
        web115ThinHideWork?.cancel()
        web115ThinVisible = true
        withAnimation(.easeInOut(duration: 0.2)) { web115BarVisible = true }
        scheduleWeb115Hide()
    }

    private func toggleWeb115Bar() {
        if web115BarVisible {
            web115HideWork?.cancel()
            withAnimation(.easeInOut(duration: 0.2)) { web115BarVisible = false }
            showWeb115Thin()
        } else {
            showWeb115Bar()
        }
    }

    /// 控制条收起后底部那条细线：先亮着，过几秒也淡掉（跟内核那条一个规矩）
    private func showWeb115Thin() {
        web115ThinHideWork?.cancel()
        if !web115ThinVisible {
            withAnimation(.easeInOut(duration: 0.2)) { web115ThinVisible = true }
        }
        guard KernelSettings.miniBarAutoHide else { return }
        let delay: Double = web115Paused ? 5.0 : 2.8
        let work = DispatchWorkItem {
            withAnimation(.easeInOut(duration: 0.45)) { web115ThinVisible = false }
        }
        web115ThinHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// 放起来四秒后自己收：收起来只留底部一条细线，画面干净
    private func scheduleWeb115Hide() {
        web115HideWork?.cancel()
        if web115Paused { return }
        let work = DispatchWorkItem {
            withAnimation(.easeInOut(duration: 0.25)) { web115BarVisible = false }
            showWeb115Thin()
        }
        web115HideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: work)
    }

    /// -15 / +15 秒：走跟拖动同一条 seek 通路，不重开页面
    private func stepWeb115(_ delta: Double) {
        guard web115Dur > 1 else { return }
        let base = web115Scrubbing ? web115ScrubTo : web115Cur
        let t = max(0, min(web115Dur - 0.3, base + delta))
        web115Cur = t
        web115SeekTo = t
        web115SeekToken += 1
        flash(delta > 0 ? "快进 \(Int(delta)) 秒" : "后退 \(Int(-delta)) 秒")
        showWeb115Bar()
    }

    private func toggleControls() {
        if controlsVisible {
            controlsVisible = false
            hideWorkItem?.cancel()
            showMiniBar()
        } else {
            showControls()
        }
    }

    private func showControls() {
        controlsVisible = true
        miniBarHideWork?.cancel()
        miniBarVisible = true
        scheduleHide()
    }

    /// 字幕纵向位置：用户设的基准值（面板里「位置」那一项，存 UserDefaults）+ 控制条让位。
    /// 基准默认 100（贴底），收起时让 6 档（底部细进度条那一条），展开时让 13 档（按钮排）。
    /// 以前是按 92 再各抬 8/18，实际落到 84 —— 在 12.9 寸上就是「字幕吊在画面中下部」。
    private func applySubPosition() {
        let stored = Double(KernelSettings.subPos)
        let lift: Double = controlsVisible ? 13 : 6
        engine.setSubPosition(Int(max(55, min(100, stored - lift))))
    }

    /// 控制条收起后底部那条细进度条：先亮出来让人看到放到哪了，过几秒也收掉。
    /// 设置 → 进度条里能关掉自动收（关掉就回到以前的常显）。
    private func showMiniBar() {
        miniBarHideWork?.cancel()
        if !miniBarVisible {
            withAnimation(.easeInOut(duration: 0.2)) { miniBarVisible = true }
        }
        guard KernelSettings.miniBarAutoHide else { return }
        // 暂停着的时候多留一会儿：这时候人是在看进度、找位置的
        let delay: Double = engine.state.paused ? 5.0 : 2.8
        let work = DispatchWorkItem {
            withAnimation(.easeInOut(duration: 0.45)) { miniBarVisible = false }
        }
        miniBarHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func scheduleHide(force: Bool = false) {
        hideWorkItem?.cancel()
        // 屏幕上还没有画面：控制条一律不收。
        // 以前这里照收不误，收完屏幕上就只剩一张报错卡 / 一行「正在取地址」，
        // 没有任何可点的返回 —— 2026-11-24 实测「停在报错页点什么都不动、也退不出来」。
        if blankStage {
            controlsVisible = true
            return
        }
        // 设置里开了「控制条常显」：一直挂着，别自己收
        if !force, KernelSettings.controlsAlwaysOn { return }
        // 这里原来只写了 `guard !paused else { return }`，但进页面那一刻
        // 内核的 paused 初值就是 true（还没开始播），于是第一次自动隐藏直接被
        // 挡掉、之后没人再安排一次 —— 控制条就一直挂在屏幕顶上不收了。
        // 现在区分两种 paused：已经播起来又被用户按暂停 → 留着给人操作；
        // 刚进页面还没出画面（duration 还是 0）→ 照收，别挡画面。
        if !force, engine.state.paused, engine.state.duration > 1 { return }
        let work = DispatchWorkItem {
            // 到点了再看一眼：这会儿要是还没画面，就别收
            if resolvedURL == nil, !show115Web, !showWebFallback {
                controlsVisible = true
                return
            }
            withAnimation(.easeInOut(duration: 0.25)) { controlsVisible = false }
            // 控制条这一下收完，底部那条细进度条露出来，再过几秒自己淡掉
            showMiniBar()
        }
        hideWorkItem = work
        // 还没出画面时多给两秒，别让人刚进来就找不着按钮
        let delay: Double = engine.state.duration > 1 ? 3.6 : 5.0
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }


    /// 这一部是不是「片子里自带中文字幕」。
    /// 内核播的片（日本区 / 欧美区 / 115 直链）由内核报出来的轨道表说了算；
    /// 走了 115 网页播、内核没起来的时候看名字（115 里的中字译本都带中字标记）。
    private func isEmbeddedChineseSubtitle() -> Bool {
        guard Defaults.skipExternalWhenEmbedded else { return false }
        if engine.state.embeddedChineseSub { return true }
        // 115 里的片：中字译本的文件名都写着中字 / 简中 / 内封，
        // 这种（含硬字幕、内核报不出字幕轨的那类）也不再自动挂外挂字幕
        // ⚠️ 115 网页播放 / 网页兜底这条路上，我们看不到片内轨道，也挂不了外挂字幕，
        // 以前只看文件名写着「中字」就直接返回「自带中字」——于是外面不找了，
        // 屏幕上却一条字幕都没有（用户说的「字幕加载完了不显示」就是这一格）。
        // 现在只有真正走本地内核、能点到轨道表的时候才认这条捷径。
        if item.source == "115" || show115Web || showWebFallback {
            if show115Web || showWebFallback { return false }
            return EmbeddedSubProbe.titleSaysChineseSub(item.displayTitle)
        }
        return false
    }

    /// 片子里自带中文字幕轨：把手上的外挂字幕撤掉，交给片子里那条。
    /// 你自己从面板导入的字幕不动——那是你点的，不是自动挂的。
    private func markEmbeddedChinese() {
        // 本机已经挂了一条体检过、能撑到片尾的中文字幕：这时候不能听内核那句
        // "片子自带中文轨" 就把外挂撤了。那条轨错标 / 空轨 / 图形字幕太多，
        // 撤完屏幕上一条字都没有，用户看到的就是"字幕没了"。
        if !manualSub, remoteSub != nil, localSubHealth?.verdict == .good {
            engine.preferExternalSubtitle()
            engine.setSubVisible(true)
            ignoreEmbeddedClaim = true
            subOff = false
            subConf = 100
            subNote = "本机字幕整片可用 · 片内那条内嵌中字轨（疑似空轨）已让位"
            subTip = "字幕已开 · 用的是本机那份中文字幕"
            return
        }
        let hadExternal = !manualSub && (remoteSub != nil || subConf > 0 || !web115Sub.isEmpty)
        if hadExternal {
            engine.removeExternalSubtitle()
        }
        if !manualSub {
            remoteSub = nil
            subText = ""
            webSubCues = "[]"
            web115Sub = ""
            subConf = 0
        }
        subMissed = false
        subBusy = false
        subOff = false
        if !manualSub {
            subTip = "这部自带中文字幕，用片子里那条"
            subNote = "片子自带中文字幕轨 · 不挂外挂字幕"
        }
        engine.setSubVisible(true)
        if hadExternal {
            flash("这部自带中文字幕，外挂的已撤掉")
        }
    }

    /// 面板底下那句提示。历史遗留的坑：用户点过一次「关字幕」，那句「字幕已关」就写死在
    /// subTip 里再没人改回来，后来字幕明明重新挂上、屏幕上有字，它还是写着关着。
    /// 截图里「字幕已关 + 按钮写开字幕 + 画面上有字」的三处打架，就是从这儿来的。
    private var subTipShown: String? {
        guard let tip = subTip else { return nil }
        if tip == "字幕已关", !subOff, (subConf > 0 || remoteSub != nil) { return "字幕已开" }
        return tip
    }

    /// 本机那条中文字幕是不是撑不到片尾（半份 / 中间断了）
    private var localSubShort: Bool {
        localSubHealth?.shortOfWhole ?? false
    }

    /// 把本机那条中文字幕真的挂上，同时核对它撑不撑得到片尾。
    /// 返回 false = 这条不能用（空文件 / 时间轴全坏），调用方继续往下走别的路。
    @discardableResult
    private func mountLocalSubtitle(_ path: String, item: VideoItem) -> Bool {
        let dur = max(engine.state.duration, store.record(for: item)?.duration ?? 0)
        let health = SubtitleHealth.check(path: path, duration: dur)
        // 一句都解析不出来：别让它再挂上去撑门面。挪进 bad 子目录，
        // 后面重进这部片时内核的候选表就不会再把它捡起来。
        if health.verdict == .empty {
            SubtitleStore.quarantine(path)
            subNote = "本机那条中文字幕是空的（一句都没解析出来），已挪走，改走别的路"
            return false
        }
        remoteSub = path
        setSubText(from: path)
        applySubOffset(path)
        // 不指望内核进场那一下替我们挂：自己挂、自己打开显示。
        // 以前这里只写面板不改内核，面板写着 100%、屏幕上一个字都没有，就是这么来的。
        engine.addSubtitle(path: path, replace: true)
        engine.setSubVisible(true)
        subOff = false
        subIsChinese = true
        subConf = health.verdict == .good ? 100 : 70
        subNote = "本地已有 · 已挂上 · " + health.summary
        subMissed = false
        subBusy = false
        localSubHealth = health
        localSubHandedOver = false
        // 以前这儿的提示只写不改，用户点过一次「关字幕」之后那句"字幕已关"
        // 会一直留在面板底下，字幕其实开着他也不敢信。
        if health.shortOfWhole {
            subTip = "本地字幕只到 \(SubtitleHealth.clock(health.last))，后面那段没有字幕 · 字幕已开"
        } else {
            subTip = "字幕已开 · 本地字幕整片可用"
        }
        return true
    }

    /// 本地那条字幕覆盖不到片尾：播到断口前照实说一句。
    /// 客户端的翻译/听译已经移除，所以这里**不撤字幕**——半份也留着看，
    /// 撤掉只会从断口起一路空到片尾，比半份更糟。
    private func localSubHandoverIfNeeded(_ t: Double) {
        guard !localSubHandedOver, !show115Web, !showWebFallback else { return }
        // 真时长来得晚（115 直链起播那会儿内核还报不出来）：一到位就按真时长重算一次体检，
        // 免得把一条其实覆盖全片的字幕误判成半份、提前撤掉。
        if let old = localSubHealth, old.duration <= 1, engine.state.duration > 1,
           let p = remoteSub {
            let fresh = SubtitleHealth.check(path: p, duration: engine.state.duration)
            localSubHealth = fresh
            if fresh.verdict == .good { subConf = 100; subNote = "本地已有 · 已挂上 · " + fresh.summary }
        }
        guard let h = localSubHealth, h.shortOfWhole,
              t >= max(0, h.last - 10) else { return }
        localSubHandedOver = true
        subNote = "本地字幕只到 \(SubtitleHealth.clock(h.last))，后面这段没有字幕"
        subTip = "这份字幕只覆盖到 \(SubtitleHealth.clock(h.last))，后面的段落没有字幕；找一份完整的会更好"
        flash("本地字幕只覆盖到 \(SubtitleHealth.clock(h.last))")
    }

    /// 不管从哪个分区进来，进页面就把中文字幕配上：
    /// 站上生成过中文的用站上的，没有就按番号去 JAV 字幕站 + 通用库找，
    /// 拿片库自带时长核时间轴，达标才挂。找不到就老实说没找到。
    private func loadRemoteSubtitleIfNeeded() {
        // 已经切到色花堂那份中字版了：中文字是压进画面的（硬字幕），
        // 内核看不到字幕轨，这一条链还会再挂一份中文上来——两层叠在画面上，
        // 谁也不好看。所以这里直接收工；你手动点「重新自动匹配」照样能挂。
        if shtApplied { return }
        // 本机的候选字幕先算一次，后面几处都要用（算一次就够，别来回翻目录）
        let localCand = SubtitleStore.cachedCandidates(for: item).first
        // 本地片没番号：网上也帮不上忙，只看本机这条 .srt 够不够用。
        // 以前这里直接 return，全靠内核进场顺手挂——挂了也不核它是不是半份，
        // 于是本地片只翻到前十分钟的那种，后半段永远没有字幕。
        if item.source == "local", item.code.isEmpty {
            if let p = localCand { _ = mountLocalSubtitle(p, item: item) }
            return
        }
        // 字幕库里手动指定给这部片的那条最优先——用户明确点过，就别再猜
        if let bound = SubtitleLibrary.shared.entry(for: item), bound.isBound {
            remoteSub = bound.url.path
            setSubText(from: bound.url.path)
            applySubOffset(bound.url.path)
            engine.setSubVisible(true)
            engine.addSubtitle(path: bound.url.path)
            subConf = 100
            subNote = "字幕库里手动指定 · 直接挂"
            subMissed = false
            // 这条是你在字幕库里手动指给这部片的：片子自带中文轨也别撤
            manualSub = true
            return
        }
        // 本机存着一条体检过、真能撑到片尾的中文字幕：先用它。
        // 片内那条"自带中文轨"不能盲目信——错标 / 空轨 / 图形字幕太常见，
        // 让那条先兜走的话，本机这份明明可读的字幕就被埋掉了，
        // 屏幕上一条字没有，面板却写着"片子自带中文字幕"。
        if let p = localCand {
            let durNow = max(engine.state.duration, store.record(for: item)?.duration ?? 0)
            if !manualSub, SubtitleHealth.check(path: p, duration: durNow).verdict == .good,
               mountLocalSubtitle(p, item: item) {
                return
            }
        }
        // 片子里自带中文字幕轨的：不自动挂外挂字幕文件（用片子里那条）。
        // 这一条只管「自动」——面板里点「重新自动匹配」照样能手动配。
        if isEmbeddedChineseSubtitle() {
            markEmbeddedChinese()
            return
        }
        // 内核刚起播那几百毫秒还没报出轨道表：先等它报完再决定。
        // 不等的话，自带中文字幕的片子会先挂一条外挂、随后又得撤掉，看着就是闪一下。
        if !engine.state.tracksProbed, engine.controller != nil,
           !show115Web, !showWebFallback, !tracksWaited, Defaults.skipExternalWhenEmbedded,
           // MissAV 破解这批流基本不带内嵌中字轨，等这 4 秒纯属白等：
           // 起播就直接去字幕站按番号拿中文，字幕随进度对上
           item.source != "missav" {
            tracksWaited = true
            Task { @MainActor in
                for _ in 0..<16 {
                    if engine.state.tracksProbed { break }
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
                loadRemoteSubtitleIfNeeded()
            }
            return
        }
        // 本机已经有中文字幕：真的挂上去，再核对它够不够撑到片尾。
        // 以前这儿只往面板里写一句「本地已有 · 直接挂」，指望内核进场时自己加载；
        // 可内核那次挂载只是"顺手挂第一条候选"，候选传得晚、或者被内嵌轨规则拦掉时
        // 它压根没挂——面板一直写着 100%，屏幕上却一个字都没有。
        // 更糟的是半份存档也被当成"这部有字幕"，从断口一路空到片尾。
        if let localPath = localCand,
           mountLocalSubtitle(localPath, item: item) {
            return
        }
        let id = item.id
        let base = store.base
        let code = item.code
        let title = item.title
        // 片库没写时长时（115 直链这批常见），拿内核报出来的真实时长去核时间轴，
        // 不然「时长比对」这一关永远过不了，看着就像字幕匹配没反应
        let duration = Double(item.duration) > 1 ? Double(item.duration) : engine.state.duration
        // 只有 115 的条目 id 才是 pickcode，别的分区传进去只会白问一次
        let pickcode = isCloudItem ? item.id : ""
        // 中字译本：画面已经自带中文字幕，只查本机 + 同目录配套字幕这两条最准的，
        // 不再去外网抓英文机翻。找不到也不提示「没字幕」——本来就不需要。
        let cnEdition = isChineseEdition
        subBusy = true
        if cnEdition {
            subTip = "中字译本，先找同目录配套字幕…"
        } else if code.isEmpty {
            // 欧美片没番号：网上没中文时要现抓英文再翻，第一次十几秒，先说一声别让人干瞪眼
            subTip = "正在找字幕（没中文就抓英文翻，第一次约十几秒）"
        } else {
            subTip = "正在匹配中文字幕…"
        }
        Task { @MainActor in
            if item.source != "local", let path = await SubtitleRemote.fetch(id: id, base: base) {
                remoteSub = path
                setSubText(from: path)
                subConf = 100
                subNote = "站上中文字幕 · 直接挂"
                subMissed = false
                subBusy = false
                // 挂上就得保证它真在显示：以前漏了这一句，用户之前点过"关字幕"的话，
                // 字幕挂上了屏幕还是空的，面板却写着 100%
                subOff = false
                engine.setSubVisible(true)
                engine.addSubtitle(path: path)
                applySubOffset(path)
                flash("已加载中文字幕")
                return
            }
            // 网络流（missav 那批）起播的瞬间片长还没报出来，拿到的是 0。
            // 没有片长就没法核时间轴，只能「按番号认」挂上去——一旦挂错剪辑，
            // 整部片子的字都是错位的。这里最多等 6 秒等内核报出真实片长，
            // 等到就用它核对；等不到就照旧按番号挂，不干等。
            var dur = duration
            if dur <= 1, !cnEdition {
                subTip = "正在读片长核对时间轴…"
                for _ in 0..<12 {
                    if engine.state.duration > 1 { break }
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
                if engine.state.duration > 1 { dur = engine.state.duration }
            }
            let t0 = Date()
            let hit = await SubtitleAuto.auto(name: title, code: code,
                                              folderID: cloudFolderID,
                                              pickcode: pickcode, durationHint: dur,
                                              allowOnline: !cnEdition,
                                              budget: 70,
                                              stage: { s in
                                                  DispatchQueue.main.async { self.subTip = s }
                                              })
            subBusy = false
            let waited = Int(Date().timeIntervalSince(t0))
            guard let hit else {
                if cnEdition {
                    subConf = 100
                    subNote = "中字译本 · 画面自带字幕"
                    subMissed = false
                    subTip = "中字译本，不需要额外字幕"
                    stage("中字译本 · 画面自带中文字幕", keep: 8)
                    return
                }
                if remoteSub != nil {
                    subNote = subConf > 0 ? subNote : "只找到英文字幕"
                    subTip = "没有中文字幕；点字幕面板可以自己搜一次"
                    return
                }
                subMissed = true
                subConf = 0
                subNote = "这部没找到匹配的中文字幕，片内也没有英 / 日字幕轨"
                subTip = waited >= 62
                    ? "查了 \(waited) 秒没拿到（字幕站里没收这部的中文）· 可导入本地字幕"
                    : "没找到（字幕站里没收这部的中文）· 输番号或片名再搜一次"
                // 屏幕上给一句结论：以后再有这种截图，一眼就知道是「没片源」还是「没字幕」，
                // 不用靠面板里那行小字猜。
                stage("这部没中文字幕（片内也没有英文轨）", keep: 10)
                return
            }
            apply(hit)
        }
    }

    /// 欧美片专用的「先垫一层」：英文字幕先挂上，几秒就有字看；
    /// 挂上候选字幕，中文一到 `apply()` 就换上。
    /// 如果最后中文没翻出来，英文字幕就留着——总比一条字幕都没有强。
    private func preloadEnglishSubtitle(force: Bool = false) {
        guard force else { return }
        guard item.code.isEmpty, !isChineseEdition, remoteSub == nil else { return }
        let title = item.title
        Task { @MainActor in
            guard let en = await EnglishSubtitleSource.subtitle(queries: SubtitleAuto.westernQueries(title)) else { return }
            // 中文已经挂上了就别拿英文盖回去
            guard !en.isChinese, remoteSub == nil else { return }
            // 只写临时文件，**不进字幕库**：进了库下次开播会被 `localMatch`
            // 当「本地已有 · 直接挂」认成中文，机翻那条链就永远轮不到了。
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("nv-preview-\(UUID().uuidString).srt")
            do {
                try en.text.write(to: tmp, atomically: true, encoding: .utf8)
            } catch {
                return
            }
            remoteSub = tmp.path
            subText = en.text
            webSubCues = SubtitleSearch.cuesJSON(en.text)
            subConf = 55
            subNote = "英文字幕 · 正在翻中文…"
            subMissed = false
            subOff = false
            engine.setSubVisible(true)
            engine.addSubtitle(path: tmp.path)
            flash("先挂英文字幕垫着，正在翻中文…")
        }
    }

    /// 挂上一条匹配好的字幕，面板信息一起更新
    @MainActor
    private func apply(_ hit: SubtitleAuto.Match, manual: Bool = false) {
        // 之前可能垫着一条英文字幕，换成中文时把它摘掉，别在字幕菜单里堆两条
        let hadOther = remoteSub != nil && remoteSub != hit.path
        remoteSub = hit.path
        subConf = hit.confidence
        subNote = hit.note
        subMissed = false
        subOff = false
        subTip = "已挂上中文字幕"
        subText = hit.text
        webSubCues = SubtitleSearch.cuesJSON(hit.text)
        engine.setSubVisible(true)
        engine.addSubtitle(path: hit.path, replace: hadOther)
        applySubOffset(hit.path)
        manualSub = manual
        flash("已挂中文字幕 · 匹配度 \(hit.confidence)%")

    }

    /// 屏幕上那一行字幕进度：写完留 `keep` 秒自己消失（`keep: 0` = 一直留着等下一步覆盖）
    private func stage(_ text: String?, keep: Double = 6) {
        liveStage = text
        guard let text, keep > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + keep) {
            if self.liveStage == text { self.liveStage = nil }
        }
    }

    private func applySubOffset(_ path: String) {
        guard path != lastOffsetPath else { return }
        lastOffsetPath = path
        // 优先级：这部片你亲手调过的 > 字幕库里对这条文件记的 > 0
        let mine = SubOffsetStore.value(for: item)
        let lib = SubtitleLibrary.shared.offset(forPath: path)
        let off = abs(mine) > 0.01 ? mine : lib
        subOffsetSec = off
        engine.setSubDelay(off)
        if abs(off) > 0.01 {
            flash("这部片上次调过对时，套上 \(String(format: "%+.1f", off)) 秒")
        }
    }

    /// 对时微调。改完立刻生效，并且按片记住——下次重开这部片自动套回同一个偏移。
    private func nudgeSub(_ delta: Double) {
        setSubOffset(subOffsetSec + delta)
    }

    private func setSubOffset(_ v: Double) {
        let clamped = max(-120, min(120, (v * 10).rounded() / 10))
        subOffsetSec = clamped
        SubOffsetStore.save(clamped, for: item)
        engine.setSubDelay(clamped)
        flash(clamped == 0 ? "字幕对时已归零" : "字幕偏移 \(String(format: "%+.1f", clamped)) 秒")
    }

    /// 从字幕文件读回原文
    private func setSubText(from path: String) {
        let text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        guard !text.isEmpty else { return }
        subText = text
        subIsChinese = SubtitleAuto.looksChinese(text)
        webSubCues = SubtitleSearch.cuesJSON(text)
    }

    /// 面板里手动搜一次
    @MainActor
    private func searchSubtitle(_ q: String) async {
        let query = q.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.count >= 3 else {
            subTip = "至少输 3 个字"
            return
        }
        if subBusy, let at = subBusyAt, Date().timeIntervalSince(at) < 65 { return }
        subBusy = false
        subBusy = true
        subBusyAt = Date()
        subTip = "搜索中…"
        let t0 = Date()
        let hit = await SubtitleAuto.manual(query: query,
                                            code: item.code,
                                            pickcode: isCloudItem ? item.id : "",
                                            durationHint: Double(item.duration),
                                            budget: 65,
                                            stage: { s in
                                                DispatchQueue.main.async { self.subTip = s }
                                            })
        subBusy = false
        let waited = Int(Date().timeIntervalSince(t0))
        guard let hit else {
            subMissed = true
            subTip = waited >= 60
                ? "等了 \(waited) 秒没结果（几个字幕站都没这部的中文）· 可导入本地字幕"
                : "没搜到，换个番号试试"
            return
        }
        // 面板里手动搜出来的，是你自己点的：以后片子自带中文轨也别把它撤掉
        apply(hit, manual: true)
    }

    /// 115 浏览器播这条路上判断「片子里是不是自带中文字幕」。
    /// 先看名字（115 里的中字译本基本都带中字标记）；名字看不出来，
    /// 就拿这条片的直链问一次轨道表（mp4 / HLS 问得到，mkv 问不到）。
    /// 问不到就当不知道，照老规矩自动配字幕——宁可多挂一条，也别让人没字幕看。
    private func webSourceHasEmbeddedChinese() async -> Bool {
        guard Defaults.skipExternalWhenEmbedded else { return false }
        if EmbeddedSubProbe.titleSaysChineseSub(item.displayTitle) { return true }
        var link: URL? = cloudURL ?? liveURL
        if link == nil, !web115Pick.isEmpty {
            link = try? await Cloud115.shared.directPlayURL(pickcode: web115Pick)
        }
        guard let link else { return false }
        let v = await EmbeddedSubProbe.probe(url: link, timeout: 7)
        return v.chinese
    }

    /// 「浏览器播」那条兜底路也自动配中文字幕：跟原生播同一套匹配逻辑，
    /// 时长用片库自带的核，不是随便抓一条。字幕比流晚到也没关系，
    /// 播放页那边会接着当前进度重画。
    @MainActor
    private func loadWeb115Subtitle() {
        guard web115Sub.isEmpty, !web115SubBusy else { return }
        web115SubBusy = true
        Task {
            // 片子里自带中文字幕的：115 那页自己会把内嵌字幕放出来，
            // 再叠一层外挂就是两行字幕打架。这条不自动挂。
            if await webSourceHasEmbeddedChinese() {
                web115SubBusy = false
                subMissed = false
                subConf = 0
                subTip = "这部自带中文字幕，用 115 播放器里的内嵌字幕"
                subNote = "片子自带中文字幕轨 · 不挂外挂字幕"
                return
            }
            let hit = await SubtitleAuto.auto(name: item.title, code: item.code,
                                              folderID: cloudFolderID,
                                              pickcode: isCloudItem ? item.id : "",
                                              durationHint: Double(item.duration),
                                              allowOnline: !isChineseEdition,
                                              budget: 70)
            web115SubBusy = false
            if let hit {
                web115Sub = hit.text
                subConf = hit.confidence
                subNote = hit.note
                flash("已挂中文字幕 · 匹配度 \(hit.confidence)%")
            } else {
                flash("这部没找到匹配的中文字幕")
            }
        }
    }

    /// MissAV 网页兜底那条路的中文字幕：按番号去 JAV 中文字幕站拿，
    /// 拿到就叠在网页上层（WebEmbedView 的 subtitleCuesJSON），跟着播放进度走。
    /// 只要中文：字幕站给日文原版 / 英文的一律不要。
    @MainActor
    private func loadMissavWebSubtitle() {
        guard !isChineseEdition else { return }
        guard web115Sub.isEmpty, !web115SubBusy else { return }
        guard !item.code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        web115SubBusy = true
        Task {
            let hit = await SubtitleAuto.auto(name: item.title, code: item.code,
                                              folderID: nil,
                                              pickcode: "",
                                              durationHint: Double(item.duration),
                                              allowOnline: true,
                                              budget: 40)
            web115SubBusy = false
            guard let hit else {
                subMissed = true
                subNote = "这部没找到中文字幕"
                flash("这部没找到中文字幕")
                return
            }
            web115Sub = hit.text
            webSubCues = SubtitleSearch.cuesJSON(hit.text)
            subConf = hit.confidence
            subNote = hit.note
            subMissed = false
            flash("已加载中文字幕 · 匹配度 \(hit.confidence)%")
        }
    }

    // MARK: - 断流自愈

    /// 分片一断，mpv 会停在原地不报错。这里每 2.5 秒看一眼进度，
    /// 连着 7.5 秒没往前走就现换一条新流，从当前位置接着播。
    private func startWatchdog() {
        watchdog?.invalidate()
        stallTicks = 0
        lastPos = -1
        watchdog = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { _ in
            guard !reconnecting else { return }
            // 115 浏览器播 / missav 网页那两层由页面自己报挂，别拿原生内核的进度乱换流
            if show115Web || showWebFallback { return }
            let s = engine.state
            // ── 黑屏这条线单独数 ────────────────────────────────────────────
            // 下面「进度不走」那套只有在 duration 读得到的时候才动；而一条流压根
            // 没解出帧时 duration 一直是 0，直接被 return 掉 —— 屏幕就一直是黑的，
            // 谁也没管过。这里改成：画幅一直是 0 也照样数秒，数到就自救。
            if s.failed == nil, !s.ended, s.videoWidth == 0, !s.paused, !showAVFallback {
                blackTicks += 1
            } else {
                if s.videoWidth > 0 { blackRescued = false }
                blackTicks = 0
            }
            if blackTicks >= 8 {           // 2.5 秒一拍，约 20 秒一帧画面都没有
                blackTicks = 0
                rescueFromBlackScreen()
                return
            }
            if s.failed != nil || s.duration <= 1 || s.ended {
                forbiddenStreak = 0
                lastPos = -1
                stallTicks = 0
                return
            }
            // 分片 403：清单签名一过期，mpv 只会狂 skip，进度条还在走、
            // 画面已经废了。光看「卡不卡」抓不到，得数内核报了几次 403
            let forbidden = engine.takeForbiddenCount()
            if forbidden > 0 {
                forbiddenStreak += forbidden
                if forbiddenStreak >= 2 {
                    forbiddenStreak = 0
                    // 走本机中转还 403：说明问题不在「内核带不了身份」这一层，
                    // 中转这轮退出，换回直连那条老路重连一次，别在一条死路上反复试
                    if cloudViaRelay {
                        // 走中转还 403 = 清单签名过期（115 按分钟签）。
                        // 以前这里把中转整个停用、换回直连——那等于把这部片当场判死，
                        // 因为 115 直连必然被内核带不上的 UA 卡住。现在换新签名的流，仍走中转。
                        refresh115Stream("清单签名过期了")
                        return
                    }
                    reconnectStream(at: s.time)
                    return
                }
            } else if stallTicks == 0 && forbiddenStreak > 0 {
                forbiddenStreak = 0
            }
            if s.paused && !s.buffering {
                lastPos = s.time
                stallTicks = 0
                return
            }
            if abs(s.time - lastPos) < 0.35 {
                stallTicks += 1
            } else {
                stallTicks = 0
                lastPos = s.time
                // 正常往前走了两分钟：把「原地重连一次」的机会还回去，下回卡住还能先原地试
                if plainReconnects > 0,
                   Date().timeIntervalSince(plainReconnectAt ?? .distantPast) > 120 {
                    plainReconnects = 0
                }
                // 真放顺了两分钟：换流次数还回去，下次真过期还有四条额度
                if cloudRefreshCount > 0,
                   Date().timeIntervalSince(cloudRefreshAt ?? .distantPast) > 120 {
                    cloudRefreshCount = 0
                    cloudRefreshAt = nil
                }
            }
            if stallTicks >= 3 {
                reconnectStream(at: s.time)
            }
        }
    }

    private func stopWatchdog() {
        watchdog?.invalidate()
        watchdog = nil
        stallTicks = 0
        blackTicks = 0
    }

    /// 二十秒了还一帧画面都没有 —— 屏幕就在那儿黑着。
    ///
    /// 第一轮：先交给首帧那套去救（它会看探针、换解码/渲染、换源）；
    /// 第二轮还黑：别再来回试了，把诊断面板摊开，让人能一键换路/走网页播/退出。
    /// 顺手记一笔：这台机器连着两次这样，下次起播就直接用最保守的渲染后端。
    private func rescueFromBlackScreen() {
        if show115Web || showWebFallback { return }
        if engine.state.videoWidth > 0 { return }
        KernelSettings.noteBlackScreen()
        if blackRescued {
            // 第二轮还黑：libmpv 这条路已经试过换解码/换渲染/换源了。
            // 直接叠一层系统播放器放同一条地址 —— 它跟 libmpv 不共享任何代码，
            // 能出画面就说明片源没问题；还黑就说明这条流本机取不到。
            if !showAVFallback {
                showAVFallback = true
                NVTrace.mark("av-fallback", "二十秒没画面，叠系统播放器")
                flash("画面一直没出来，换系统播放器试一次", hold: 5)
                return
            }
            if !showDiagPanel { flash("画面一直没出来，诊断摊开了，换一条路试试", hold: 5) }
            showDiagPanel = true
            return
        }
        blackRescued = true
        rescueFromFirstFrameCheck("二十秒一帧画面都没有")
    }

    /// 这条流取不动了：**不退回直连**，就地重新向 115 要一条新签名的流。
    ///
    /// 以前这里回的是 `directPlayURL`（裸的 115 地址），也就是把播放内核直接怼到
    /// `cpats01.115.com/.../1920.m3u8` 上——而 115 只认签清单时那个人。
    /// 内核的 `http-header-fields` 按逗号切分，带不上它要的那份身份，
    /// 结果必然是 `Input/output error`、`Empty segment`、一帧画面都没有。
    /// 所以这条路是死的：真正的自救只有重新要一条新流，而且仍然走本机中转。
    private func refresh115Stream(_ why: String) {
        // 节流：新流要几十秒才放得出来，这中间别再连着要第二条；
        // 连续换四条还是取不动就不是签名的事了，别一直打 115 的接口，去兜底源。
        let now = Date()
        if let t = cloudRefreshAt, now.timeIntervalSince(t) < 10 { return }
        if cloudRefreshCount >= 4 {
            cloudRefreshCount = 0
            cloudRefreshAt = nil
            flash("115 这条一直取不动，去别的源找这部…")
            Task { @MainActor in await runFallbackChain() }
            return
        }
        cloudRefreshAt = now
        cloudRefreshCount += 1
        flash("\(why)，重新向 115 要一条…")
        Task { @MainActor in
            let pick = chainKind == .cloud ? (chainPick?.id ?? "")
                : (isCloudItem ? (pending115Pick.isEmpty ? item.id : pending115Pick) : "")
            guard !pick.isEmpty else {
                if isCloudItem {
                    cloudURL = nil
                    await resolveCloud(fresh: true)
                }
                return
            }
            // 先清掉旧清单缓存；中转的「停用」也一并清，否则新流还是会被按回直连
            HLSRelay.shared.reset()
            HLSRelay.shared.clearPlaylistCache()
            // freshStream 内部走 playURL → relayed，拿回来的已经是中转地址，别再套一层
            guard let fresh = await Cloud115.shared.freshStream(pickcode: pick) else {
                if isCloudItem {
                    cloudURL = nil
                    await resolveCloud(fresh: true)
                }
                return
            }
            if chainKind == .cloud {
                chainURL = fresh
            } else {
                cloudURL = fresh
            }
            engine.state.failed = nil
            engine.probeReachable = nil
            sessionID += 1
        }
    }

    private func reconnectStream(at pos: Double) {
        guard !reconnecting else { return }
        // 本地文件不换流：卡住是解码的事，换一条流无从换起
        if isLocalItem { return }
        reconnecting = true
        stallTicks = 0
        resumeAt = pos > 1 ? pos : (store.record(for: item)?.position ?? 0)
        flash("卡住了，正在换新流接上…")
        Task { @MainActor in
            // 欧美区 / 115 库：手上这条不是 115 直链（色花堂中字版、全网欧美站、missav…），
            // 卡住了就先换回 115 网盘直链，从刚才那一秒接着播。
            if directFirstZone, !onCloudDirect {
                if await backTo115Direct("这条流卡住了") {
                    reconnecting = false
                    lastPos = resumeAt
                    return
                }
            }
            // 现在放的是兜底那条：按它自己的源重取，别跳回原源那一套
            if chainKind == .cloud, let node = chainPick {
                if let u = await Cloud115.shared.freshStream(pickcode: node.id) {
                    chainURL = u
                    engine.state.failed = nil
                    sessionID += 1
                    lastPos = resumeAt
                    flash("已接上 · 115")
                } else {
                    // 115 这条直链断了 / 拿不到新签名
                    if westDirectOnly {
                        flash("115 直链断了，重取一条…")
                        let ok = await backTo115Direct("115 直链断了")
                        if !ok {
                            liveError = "115 直链断了，重取也没接上。点下面「重新取 115 直链」再试一次。"
                        }
                        reconnecting = false
                        return
                    }
                    // 别的区：直接用 115 自己的播放器播这一部
                    if !web115Failed, open115WebPlayer("115 直链断了，改用 115 浏览器播") {
                        reconnecting = false
                        return
                    }
                    reconnecting = false
                    await runFallbackChain()
                    return
                }
                reconnecting = false
                return
            }
            if chainKind == .web {
                await refreshWebChain(resume: resumeAt)
                reconnecting = false
                return
            }
            if chainKind == .missav {
                let got = await missavStream()
                if let u = got.url {
                    chainURL = u
                    engine.state.failed = nil
                    sessionID += 1
                    lastPos = resumeAt
                    flash("已接上 · \(got.res)")
                } else {
                    flash(got.err ?? "missav 这条也断了，过会儿再试")
                }
                reconnecting = false
                return
            }
            if isCloudItem {
                flash("卡住了，正在换新流接上…")
                let pick = pending115Pick.isEmpty ? item.id : pending115Pick
                HLSRelay.shared.reset()
                HLSRelay.shared.clearPlaylistCache()
                if let u = await Cloud115.shared.freshStream(pickcode: pick) {
                    cloudURL = u
                    cloudError = nil
                    sessionID += 1
                    lastPos = resumeAt
                    flash("已接上")
                } else if westDirectOnly {
                    let ok = await backTo115Direct("115 直链断了")
                    if !ok {
                        liveError = "115 直链断了，重取也没接上。点下面「重新取 115 直链」再试一次。"
                    }
                } else {
                    flash("115 这条也接不上，正在去 missav 找这部…")
                    await runFallbackChain()
                }
                reconnecting = false
                return
            }
            // 站上直链 / 内嵌页这种：没有现换的路。
            // 先原地重连一次（网络抖一下很常见），第二次起就换源，别一直黑着
            if !renewable, !isMissAV, freeHit == nil, embedResolved == nil {
                if plainReconnects < 1, resolvedURL != nil {
                    plainReconnects += 1
                    plainReconnectAt = Date()
                    engine.state.failed = nil
                    engine.forcePlay = true
                    sessionID += 1
                    lastPos = resumeAt
                    flash("已接上，继续播")
                } else {
                    flash("这条源接不上了，正在一档一档往下找这部…")
                    await runFallbackChain()
                }
                reconnecting = false
                return
            }
            if isMissAV {
                let (url, err) = await MissAVSource.shared.freshStream(for: item)
                if let url {
                    setLive(url)
                    liveError = nil
                    sessionID += 1
                    lastPos = resumeAt
                    flash("已接上")
                } else {
                    liveError = err
                    flash(err ?? "没取到新流")
                }
                reconnecting = false
                return
            }
            // 剩下这些（站上直链 / 免登录源 / 内嵌页解出来的那条）没有「现换一条」的路，
            // 卡住就直接进兜底链，一档一档往下找，不让画面一直黑着。
            if !chainDone, chainStep < FallbackChain.levels {
                await runFallbackChain()
            }
            reconnecting = false
        }
    }


    /// 点播时现换一条流。
    ///
    /// 以前这里走的是片源站「去站上现换一份清单」那条路，源下线之后
    /// 真正能现换的只剩 missav 一条；其余的直接进兜底链，不在这儿原地打转。
    private func renewStream(force: Bool = false) async {
        if isMissAV {
            await refreshMissAV(force: force)
            return
        }
        if force {
            engine.state.failed = nil
        }
        if !chainDone, chainStep < FallbackChain.levels {
            await runFallbackChain()
        }
    }

    /// 站上那份现成清单还能不能用：只认分片签名新鲜的。
    /// 读不出签名时间的一律当不可用——宁可说清楚，也不让人看一半崩掉
    private func stationListUsable() async -> Bool {
        guard let st = playURL else { return false }
        let headers = StreamProbe.headers(fromMpvField: liveHeaders)
        let out = await StreamProbe.run(url: st, headers: headers)
        guard out.reachable == true, let age = out.signatureAge else { return false }
        return age <= PlaybackTuning.maxListAge
    }

    /// missav 那条流播不动了：用真浏览器内核打开片源页，把播放器正在用的
    /// 那条清单地址抓回来换上。抓不到就明说，不无限转圈。
    private func refreshMissAV(force: Bool = false) async {
        if force {
            liveTried = false
            engine.state.failed = nil
        }
        guard !liveTried else {
            if !chainDone, chainStep < FallbackChain.levels { await runFallbackChain() }
            return
        }
        liveTried = true
        liveError = nil
        // 这条清单的 CDN 域名刚被判定「握手就断」：先换域名，换通了就不用再等片源页
        if let cur = liveURL ?? MissAVSource.shared.directURL(item),
           BlockedCDNMemo.shared.isFamilyBlocked(cur),
           let alt = await firstWorkingMissAVAlternate(cur) {
            setLive(alt)
            engine.streamIsFresh = true
            engine.forcePlay = false
            sessionID += 1
            flash("已换到能通的片源线路")
            return
        }
        flash("正在从 missav 取新的播放地址…")
        let (url, err) = await MissAVSource.shared.freshStream(for: item)
        if let url {
            setLive(url)
            engine.streamIsFresh = true
            engine.forcePlay = false
            sessionID += 1
            flash("已取到新流")
        } else {
            liveError = err
            // missav 自己这条取不到：去 115 看看有没有同一部
            if chainStep < FallbackChain.levels {
                await runFallbackChain()
            }
            if chainURL == nil {
                let tail = chainNote.isEmpty ? "" : "（\(chainNote)）"
                liveError = "\(err ?? "missav 没给出地址")\(tail)，115 和全网免账号站里也没找到这部。点「重新找一遍」再试。"
                engine.state.failed = nil
                setLive(nil)
            }
        }
    }

    /// 免登录这条流播不动：回片源页重新抓一条；抓不到、又登着 115，就退回 115 原档
    private func refreshFree() async {
        guard let hit = freeHit else { return }
        engine.state.failed = nil
        if let u = await FreeSource.shared.reacquire(hit), let url = URL(string: u) {
            freeHit = FreeSource.shared.hit(for: hit.code)
            freeURL = url
            engine.forcePlay = true
            sessionID += 1
            flash("已换到新的免登录流")
            return
        }
        if Cloud115.shared.isLoggedIn {
            freeHit = nil
            freeURL = nil
            flash("免登录源这会儿取不到，改用 115 原档")
            await resolveCloud(fresh: true)
        } else {
            liveError = "公开源这会儿给不了这部，过一会儿再点一次"
            if chainStep < FallbackChain.levels { await runFallbackChain() }
        }
    }

    /// 从 115 取播放地址。取不到就当场跑一遍自检，能修的自己修好再播。
    ///
    /// Lada / LTX 这两区先走免登录通道：公开源上有同一部就直接播，115 一个字都不用登。
    /// 4K 原档那区画质优先——登着 115 就走原档，免登录只在没登录时兜底。
    private func resolveCloud(fresh: Bool = false) async {
        guard !cloudResolving else { return }
        cloudResolving = true
        NVTrace.mark("cloud-fetch-start", fresh ? "手动重取" : "")
        cloudResolveAt = Date()
        defer {
            cloudResolving = false
            cloudResolveAt = nil
        }
        cloudError = nil
        cloudNeedsVerify = false
        diagText = ""
        cloudUnverifiedStream = false
        cloudUnverifiedTried = false
        cloudRefreshCount = 0
        cloudRefreshAt = nil
        // 新的一次取流：把上一部片留下的「中转停用」清掉。
        // 115 的清单只有走本机中转这一条活路（内核带不上它要的 UA/Cookie），
        // 被按住一次就等于后面点开的每一部都直连黑屏。
        HLSRelay.shared.reset()

        // 登录态已经不认了（本地写着「已登录」、115 那边说失效）：这条取流一定失败，
        // 以前还要白跑一圈、最后甩一句「清单被拒」——现在直接说清，并让扫码那颗按钮出来
        if !freeFirst, cloudLoginBroken {
            Cloud115AutoLogin.shared.ensureLater()
            // 欧美区只走 115 直链：登录失效就把登录入口摆出来，不再拿网页播顶着
            cloudError = "115 登录已失效，点边上那颗「扫码登录 115」，手机扫一下点确认就自动接着播"
            return
        }

        if freeFirst {
            // 没登 115：退到公开源，找到就免登录播
            if let hit = FreeSource.shared.hit(for: item.code),
               hit.play.lowercased().hasPrefix("http") {
                _ = await openFree(fresh: fresh)
                return
            }
            flash("没登 115，先去公开源找…")
            if await openFree(fresh: fresh) { return }
            cloudError = freeNote.isEmpty ? "公开源里还没收录这部，过几天再点（会自动重查）" : freeNote
            if chainStep < FallbackChain.levels { Task { await runFallbackChain() } }
            return
        }

        if fresh { Cloud115.shared.clearPlayCache() }
        // 这一轮里 115 已经把原生那条路按住了（已经探到过 403 空包）：这部不用再
        // 取一遍直链、再等探针六秒，直接进内核播。手动点重试会把标记清掉重探。
        if westDirectOnly, Cloud115.nativeBlockedThisRun, !web115Failed {
            if await westKernelPlay("115 只认浏览器那条路（这部直接走内核）") { return }
        }
        // 欧美区：item.id 不一定就是 115 里的文件（欧美TVB / 4K / 破解区进来的条目），
        // 先用 resolve115Pick 对出真正的 pickcode，再拿它取直链。
        let pick = pending115Pick.isEmpty ? item.id : pending115Pick
        do {
            let url = try await cloudStream(pickcode: pick, skipCache: fresh)
            NVTrace.mark("cloud-fetch-ok", "直链到手")
            cloudURL = url
            sessionID += 1
            // 欧美区：115 现在对 App 自己的请求（含本机中转）回 403 空包，
            // 只有浏览器那条网络栈能取到同一份文件。所以拿到地址先在原生这边探一次，
            // 被按住就立刻换内核播——而不是把这条死地址交给播放内核空转半分钟。
            if westDirectOnly, await westNativeBlocked(url) {
                cloudURL = nil
                westNativeKnownBlocked = true
                Cloud115.nativeBlockedThisRun = true
                if await westKernelPlay("115 只认浏览器那条路（原生请求被 403）") { return }
            }
            // 画面播起来之后再盯着真实分辨率：片名写着 2160p、画面却只有 480 时，
            // 自动去问 115 要更高那一档。取流那一步挑的是「探针能取到分片」的第一条，
            // 高档常被 403 跳过，所以这一步不能省。
            if cloudURL != nil { startQualityLadder(pick: pick) }
        } catch {
            NVTrace.mark("cloud-fetch-fail",
                         (error as? LocalizedError)?.errorDescription ?? "取流失败")
            // 欧美区先给「115 内核播」这一级一次机会：115 现在只给浏览器那条网络栈放流，
            // 原生这条取流（含本机中转）必然四档全空——再跑一轮诊断只是让人多等十几秒。
            if westDirectOnly, !web115Failed {
                westNativeKnownBlocked = true
                Cloud115.nativeBlockedThisRun = true
                if await westKernelPlay("115 只认浏览器那条路") { return }
            }
            // 取流那一步如果已经把这条纠正成了 115 里真正的视频文件，
            // 诊断就得看那个文件；拿着种子目录的 pickcode 去诊断，
            // 结论永远是「清单被拒」，白让人去重新扫码。
            let diagPick = pending115Pick.isEmpty ? item.id : pending115Pick
            let diag = await Cloud115.shared.diagnose(pickcode: diagPick)
            diagText = diag.text
            if let u = diag.url {
                do {
                    cloudURL = try await Cloud115.shared.relayedOrThrow(u)
                } catch {
                    cloudURL = nil
                    cloudError = (error as? LocalizedError)?.errorDescription ?? "本机中转没起来"
                    showDiag = true
                    return
                }
                // 诊断兜回来的这条同样要过门禁：它多是从 115 的清单接口另拿的一条，
                // 115 按住原生请求时它一样是 403 空包。不拦就又交给内核空转一轮。
                if westDirectOnly, let cu = cloudURL, await addressBlocked(cu) {
                    cloudURL = nil
                    if await westKernelPlay("115 只认浏览器那条路（诊断那条地址也是 403）") { return }
                }
                cloudUnverifiedStream = diag.unverified
                sessionID += 1
                flash(diag.message)
            } else {
                // 115 自己那句话翻成人话之后，比「没给出播放地址」有用得多
                let raw = (error as? LocalizedError)?.errorDescription ?? ""
                cloudError = diag.message.isEmpty
                    ? (raw.isEmpty ? "115 没给出播放地址" : raw)
                    : diag.message
                // 115 说这个号要验证：卡片上直接摆「去 115 验证」这颗按钮
                cloudNeedsVerify = diag.needsVerify
                // 115 亲口说文件没了：记进「已删」名单，清库页能一键剔掉
                if isGoneTalk(diag.message) {
                    CloudLibrary.shared.markGone(diagPick)
                    if !item.id.isEmpty { CloudLibrary.shared.markGone(item.id) }
                    // 片墙那边也退一条：本机记着「已下载完成」的这条，文件已经没了，
                    // 卡片得改回「115 里已删 · 点开重下」，不能再挂着已下载完成。
                    let gonePick = diagPick
                    Task { @MainActor in XxxClub.shared.noteGoneInCloud(pickcode: gonePick) }
                }
                // 欧美区：要的就是 115 直链这一条路。115 的签名 / 线路偶尔抽一下，
                // 先清缓存重取一条（顺带重新对一次真文件）；
                // 重取到了就直接接着播，重取不到就把原因留在屏幕上，不再换别的源。
                if westDirectOnly {
                    if !westStreamRetried, !cloudLoginBroken, Cloud115.shared.isLoggedIn {
                        westStreamRetried = true
                        flash("115 这条流没接住，重新要一条…")
                        Task { @MainActor in await resolveCloud(fresh: true) }
                        return
                    }
                    if await westKernelPlay("115 直链没取到") { return }
                    liveError = "\(cloudError ?? "115 直链没取到")。点「重新取 115 直链」再试一次。"
                    flash("115 直链没取到")
                    return
                }
                // 取不到流别就停在黑屏上，往下接着兜：
                //  · 别的区：115 → missav → 全网免账号站，一级一级试
                if chainKind == .none, chainStep < FallbackChain.levels {
                    Task { await runFallbackChain() }
                }
            }
        }
    }

    /// 115 取流：先按条目自带的 pickcode 取；取不到（比如这条 pickcode 其实是
    /// 种子的目录、不是视频文件，或者 115 那边文件名和片名对不上）
    /// 就按片名去 115 里搜一次真文件，搜到了拿它再取一遍。
    private func cloudStream(pickcode: String, skipCache: Bool) async throws -> URL {
        var pick = pickcode
        // 卡片上存的可能不是 pickcode，而是 115 的目录/任务 id（cid，纯数字）。
        // 拿 cid 去取流 115 一律回 404「不是视频文件」；欧美区又只走 115 直链，
        // 于是表现就是「离线完成了、卡片都在、点开就是播不了」。
        // 所以在取流之前先把 id 解析成真 pickcode（老卡片也不用重装，自己就修好了）。
        if !Cloud115.looksLikePickcode(pick) {
            flash("这条卡片存的是 115 的目录 id，先换成真文件…")
            if let real = await Cloud115.shared.pickcode(from: pick, name: item.title) {
                pick = real
                pending115Pick = real
            }
        }
        do {
            return try await Cloud115.shared.playURL(pickcode: pick, skipCache: skipCache)
        } catch {
            guard let pc = await findIn115OnlineSmart(),
                  pc != pick else { throw error }
            pending115Pick = pc
            return try await Cloud115.shared.playURL(pickcode: pc, skipCache: true)
        }
    }

    /// 欧美片在 115 里搜真文件用的关键词。
    /// 115 的搜索不认「Deeper.26.11.19.Liz.Jordan....XXX.2160p.MP4-P2P」这种整串，
    /// 得把尾巴上的画质 / 来源标签剁掉，按前几个词一段一段试。
    private var westSearchKeys: [String] {
        var s = item.title
        s = s.replacingOccurrences(of: "[XC]", with: " ")
        s = s.replacingOccurrences(of: "·", with: " ")
        let junk: Set<String> = ["xxx", "2160p", "1080p", "720p", "4k", "mp4", "mkv",
                                 "p2p", "wrb", "xc", "hdr", "hevc", "x264", "x265",
                                 "aac", "web", "dl", "re", "part"]
        let toks = s.split(whereSeparator: { "._- ()[]".contains($0) })
            .map(String.init)
            .filter { !junk.contains($0.lowercased()) }
        var keys: [String] = []
        // 真番号（AAA-123 / ABC123）先按番号搜
        let javLike = item.code.range(of: "^[A-Za-z]{2,6}-?[0-9]{2,5}$", options: .regularExpression) != nil
        if javLike { keys.append(item.code) }
        // 不管 code 里塞的是什么，都再按片名逐段搜一遍。
        // 以前只要 code 非空就不按片名搜了——欧美片偏偏没有真番号，
        // code 里塞的是内部编号，结果永远搜不到真文件，只能卡在「清单被拒」上。
        if toks.count >= 5 { keys.append(toks.prefix(5).joined(separator: " ")) }
        if toks.count >= 4 { keys.append(toks.prefix(4).joined(separator: " ")) }
        if toks.count >= 3 { keys.append(toks.prefix(3).joined(separator: " ")) }
        return keys
    }

    /// 按片名去 115 里搜这一部的真文件 pickcode（欧美片专用：没有番号可对，只能对片名）
    private func findIn115OnlineSmart() async -> String? {
        if !Cloud115.shared.isLoggedIn {
            _ = await Cloud115.shared.prepareCloud(wait: 6, reason: "搜网盘")
        }
        guard Cloud115.shared.isLoggedIn else { return nil }
        let want = CloudLibrary.searchKey(item.title)
        guard want.count >= 8 else { return nil }
        for k in westSearchKeys {
            guard let files = try? await Cloud115.shared.searchFiles(keyword: k, limit: 80) else { continue }
            var best: (pc: String, score: Int)?
            for f in files where f.isVideo {
                let n = CloudLibrary.searchKey(f.name)
                guard n.count >= 10 else { continue }
                var score = 0
                if n.hasPrefix(want) || want.hasPrefix(n) { score = 100 }
                else if want.count >= 12, n.contains(String(want.prefix(12))) { score = 80 }
                else if n.count >= 12, want.contains(String(n.prefix(12))) { score = 80 }
                else if want.count >= 8, n.contains(String(want.suffix(8))) { score = 60 }
                if score > (best?.score ?? 0) { best = (f.pickcode, score) }
            }
            if let b = best, b.score >= 60 { return b.pc }
        }
        return nil
    }


    /// 这条通了就完全不碰 115——不记 cookie、不取签名、不占 115 的流量。
    @discardableResult
    private func openFree(fresh: Bool = false) async -> Bool {
        let code = item.code
        if !fresh, let hit = FreeSource.shared.hit(for: code),
           hit.play.lowercased().hasPrefix("http"), let u = URL(string: hit.play) {
            freeHit = hit
            freeURL = u
            freeNote = "免登录源 · \(hit.res.isEmpty ? "公开源" : hit.res)"
            sessionID += 1
            flash("免登录播放，不占 115 登录")
            return true
        }
        guard !code.isEmpty, FreeSource.shared.canProbe(code: code) else {
            freeNote = "这部还没找到免登录源"
            return false
        }
        if freeTrying { return freeURL != nil }
        freeTrying = true
        defer { freeTrying = false }

        let r = await FreeSource.shared.probeLive(code: code)
        if let play = r.play, let u = URL(string: play) {
            freeHit = FreeSource.shared.hit(for: code)
            freeURL = u
            freeNote = "免登录源 · 刚在公开源找到"
            sessionID += 1
            flash("找到免登录源，不用登 115")
            return true
        }
        if let e = r.error { freeNote = e }
        return false
    }

    /// 内嵌页左下角那颗：解不到直链时把原因写出来，还能手动再解一次
    private var embedPill: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !embedNote.isEmpty {
                Text(embedNote)
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.9))
                    .lineLimit(3)
                    .frame(maxWidth: 240, alignment: .leading)
            }
            Button {
                Task { await resolveEmbed(fresh: true) }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "bolt.horizontal.circle")
                    Text(embedResolving ? "正在解…" : "解直链原画播")
                }
                .font(.system(size: 12, weight: .bold))
                .foregroundColor(.black)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Capsule().fill(Theme.gold))
            }
            .buttonStyle(.plain)
            .disabled(embedResolving)

            if !embedMirrors.isEmpty {
                Button {
                    pickServer = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.up.right.square")
                        Text("换服务器播（能全屏）")
                    }
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(Color.white.opacity(0.16)))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.black.opacity(0.72)))
        .padding(.leading, 16)
        .padding(.bottom, 26)
    }

    /// 换播放服务器：顶层打开原站的播放托管站，能全屏、也不带原站那堆广告框。
    /// 内嵌 iframe 里那颗全屏键在 iOS 上是死的，这就是「能播但全不了屏」的根源。
    private var serverSheet: some View {
        NavigationView {
            List {
                Section {
                    Button {
                        mirrorURL = nil
                        pickServer = false
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("原站页")
                                    .foregroundColor(.primary)
                                Text("内嵌在 App 里的小窗，全屏按钮可能点不动")
                                    .font(.system(size: 11))
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            if mirrorURL == nil {
                                Image(systemName: "checkmark").foregroundColor(Theme.gold)
                            }
                        }
                    }
                }
                if !embedMirrors.isEmpty {
                    Section {
                        ForEach(embedMirrors, id: \.absoluteString) { u in
                            Button {
                                mirrorURL = u
                                pickServer = false
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(serverName(u))
                                            .foregroundColor(.primary)
                                        Text(u.absoluteString)
                                            .font(.system(size: 10))
                                            .foregroundColor(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    if mirrorURL == u {
                                        Image(systemName: "checkmark").foregroundColor(Theme.gold)
                                    }
                                }
                            }
                        }
                    } header: {
                        Text("原站的播放服务器")
                    } footer: {
                        Text("直接打开这些站能全屏播，不带原站的广告框，也不会卡在小窗里。")
                    }
                }
            }
            .navigationTitle("选播放服务器")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { pickServer = false }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func serverName(_ u: URL) -> String {
        let h = (u.host ?? "").lowercased()
        if h.contains("vsembed") { return "vsembed · 有 1080 原档" }
        if h.contains("minochinos") || h.contains("vidhide") || h.contains("callistanise") {
            return "vidhide 系 · 1080 HLS"
        }
        if h.contains("streamtape") { return "streamtape" }
        if h.contains("dsvplay") { return "dsvplay" }
        return h.isEmpty ? "播放服务器" : h
    }

    /// 原站页解析：把「只能内嵌网页」的条目解成真直链。
    /// 解开就直接内核硬解（1080 原档），解不开才退回内嵌页，并把原因写给自己看。
    private func resolveEmbed(fresh: Bool = false) async {
        guard item.source == "wumaweb", !item.embedURL.isEmpty else { return }
        if embedResolving { return }
        if !fresh, embedResolved != nil { return }
        embedResolving = true
        if fresh { embedNote = "" }
        embedNote = "正在解原站的播放地址…"
        defer { embedResolving = false }

        let r = await EmbedResolver.shared.resolve(page: item.embedURL, fresh: fresh)
        embedTried = true
        guard let hit = r.hit, let u = URL(string: hit.url) else {
            embedNote = r.note.isEmpty ? "没解到直链" : r.note
            // 直链拿不到，但原站那几台托管站还在：拉出列表，让用户顶层打开，能全屏
            if embedMirrors.isEmpty {
                embedMirrors = await EmbedResolver.shared.playServers(page: item.embedURL)
            }
            return
        }
        embedResolved = u
        embedQuality = hit.quality
        embedVia = hit.via
        embedNote = "\(hit.via) · \(hit.quality)"
        engine.state.failed = nil
        sessionID += 1
        flash("解到 \(hit.quality) 直链，直接硬解")
    }

    /// 播放页里的「自检修复」：清缓存、重取签名、必要时改走直链
    private func repairCloud() async {
        engine.state.failed = nil
        cloudError = nil
        let pick = pending115Pick.isEmpty ? item.id : pending115Pick
        let diag = await Cloud115.shared.diagnose(pickcode: pick)
        diagText = diag.text
        if let u = diag.url {
            do {
                cloudURL = try await Cloud115.shared.relayedOrThrow(u)
            } catch {
                cloudURL = nil
                cloudError = (error as? LocalizedError)?.errorDescription ?? "本机中转没起来"
                showDiag = true
                return
            }
            sessionID += 1
            flash(diag.message)
        } else {
            cloudError = diag.message
            cloudNeedsVerify = diag.needsVerify
            if isGoneTalk(diag.message) {
                CloudLibrary.shared.markGone(pick)
                if !item.id.isEmpty { CloudLibrary.shared.markGone(item.id) }
            }
            showDiag = true
            // 旧地址留着只会继续黑屏：清掉，再按区走
            cloudURL = nil
            if westDirectOnly {
                // 欧美区只走 115 直链：就地重取一条新的，还不行就换内核播
                flash("115 这条直链修不好，重取一条新的…")
                if await backTo115Direct("115 直链修不好") { return }
                if await westKernelPlay("115 直链修不好") { return }
                liveError = "115 直链没接上，点下面「重新取 115 直链」再试一次。"
                return
            }
            if !chainDone, chainStep < FallbackChain.levels {
                flash("115 这条修不好，正在去 missav 找这部…")
                await runFallbackChain()
            }
        }
    }

    /// 播不动的时候把证据摊开写。
    ///
    /// 屏幕上只有一句「这条流打不开」，谁也判断不了是 115 还没转完、网关拦了、
    /// 还是取到的压根不是视频。这里取三样摆进「检测详情」：
    /// 115 这次给了哪几类地址（取流过程）、手上这条地址实际回什么码、
    /// 播放内核自己最后报了什么。一次截图就能定位。
    private func captureCloudEvidence() async {
        guard !isLocalItem else { return }
        var lines: [String] = []
        let trace = Cloud115.shared.streamTrace
        if !trace.isEmpty {
            lines.append("【115 取流】")
            lines.append(contentsOf: trace)
        }
        if let u = cloudURL ?? resolvedURL {
            lines.append("【现在这条地址】")
            lines.append(Cloud115.shortURL(u.absoluteString))
            lines.append(await Cloud115.shared.probeAddress(u))
        }
        let engineLog = engine.recentLogs(10)
        if !engineLog.isEmpty {
            lines.append("【播放内核】")
            lines.append(contentsOf: engineLog)
        }
        if !lines.isEmpty {
            lines.append("【包内版本】\(Self.buildStamp)")
            diagText = lines.joined(separator: "\n")
            showDiag = true
        }
    }

    private func flash(_ text: String, hold: Double = 1.4) {
        withAnimation { toast = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + hold) {
            withAnimation { toast = nil }
        }
    }

    // MARK: - 兜底：原源 → 115 浏览器播 → missav → 全网免账号站 → missav 网站

    /// 原源播不出来时按顺序往下兜，中间不用你插手：
    ///   1. 115 网盘里同一部（扫过的库里对得上，或者在线搜得到）就用 115 自己的播放器播，
    ///      不取直链、不靠签名，风控拦了也照样能看。没登 115 才跳过
    ///   2. missav 上同一个番号（公开源，免登录）
    ///   3. 全网免账号站按番号现抓：只收 1080 / 4K 的无码破解源
    ///   4. 115 里没有这部：整部交给 missav 网站，由它自己的播放器接着播
    /// 每一级换上都从刚才那一秒接着播，换成功了标题旁边会标出
    /// 「115 兜底 / missav 兜底 / 全网抓源」。
    /// 全都接不住就明说，不装死也不无限转圈。
    /// MissAV 专区专用兜底：**只用 missav 网站的源**。
    ///
    /// 顺序（每一步都还是 missav 自己家的流，一步都不借别家）：
    ///   1. 回片源页现抓一条（几个域名轮着试，谁先吐出清单用谁）；
    ///   2. 同一条清单换 CDN 前缀（签名是同一份，域名换对了照样能取）；
    ///   3. 都不行 → 交给 missav 站内播放器（还是 missav 自己的源）。
    ///
    /// 全程不碰片源站实时源、不碰 115、不碰全网抓源。
    /// 以前这部片是会一路往下兜的：去片源站要一条、再去 115 找同一部，
    /// 结果专区里播的常常不是 missav 的流，用户要的是「这个区就只用这一站」。
    private func runMissAVOnlyChain(force: Bool = false) async {
        guard !chainBusy else { return }
        if force {
            chainDone = false
            chainNote = ""
            liveError = nil
        }
        guard !chainDone else { return }
        chainBusy = true
        defer { chainBusy = false }

        chainStep = 2
        chainNote = "正在 missav 站内换一条能播的源…"
        flash("这条 missav 源播不了，回 missav 换一条…")

        // ① 片源页重抓 / 同清单换 CDN 前缀
        if let u = await reacquireMissAV() {
            applyChain(.missav, url: u, pick: nil)
            flash("已换到 missav 的另一条源")
            return
        }
        // ② missav 站内播放器：还是这一站的源，只是让它自己的页面来放
        if await openMissavWebPlayer(note: "改用 missav 站内播放器接着播") { return }

        chainDone = true
        liveError = "missav 站上这部暂时没给出能播的源。过一两分钟点「再找一次」，或者先看别的片。"
        flash("missav 这边暂时没源")
    }

    private func runFallbackChain(force: Bool = false) async {
        // 本地文件不参与兜底链
        if isLocalItem { return }
        // MissAV 专区：只认 missav 网站的源。
        // 不去片源站实时取、不去 115 找同一部、不落全网抓源——整条链只有 missav
        // 自己的几个域名和它自己的 CDN。播不出来就在 missav 站内换一条能播的。
        if isMissAV {
            await runMissAVOnlyChain(force: force)
            return
        }
        // 欧美区：只走 115 直链，兜底链整个不参与。
        // 走到这儿说明直链那边有问题，就地重取一条；重取不到就把原因摆出来。
        if westDirectOnly {
            chainDone = false
            chainNote = ""
            if await backTo115Direct("重取 115 直链") { return }
            chainDone = true
            liveError = "115 直链这次没取到，点下面「重新取 115 直链」再试一次。"
            flash("115 直链没取到")
            return
        }
        if force {
            chainStep = 0; chainNote = ""; chainDone = false
            chainWebHit = nil; chainWebHeaders = nil
        }
        guard !chainBusy, !chainDone, chainStep < FallbackChain.levels else { return }
        chainBusy = true
        defer { chainBusy = false }

        // 这一部刚才兜成功过：直接切那条，别让原源再失败一回。
        // 档位按上次兜到的级别记：上次是 115，这次它再失效还能往下一级走
        // 实时源那条不记在这里：它的地址是按分钟算的，六小时后拿出来必然死链，
        // 每次点开都重新问一遍才靠谱
        if !force, chainStep == 0, let m = FallbackMemo.get(item.code), m.kind != .live {
            switch m.kind {
            case .cloud:  chainStep = 1
            case .missav: chainStep = 2
            case .web:    chainStep = 3
            case .west:   chainStep = 3
            case .live:   chainStep = 0
            case .none:   chainStep = 0
            }
            var hdrs: String?
            if m.kind == .web, let h = FreeWebSource.shared.hit(for: item.code) {
                chainWebHit = h
                hdrs = FreeWebSource.headers(for: h)
            }
            // 存的如果是 115 那条清单，现在重新套上本机中转（本地端口每次启动都会变）
            var target = m.url
            if m.kind == .cloud {
                target = await Cloud115.shared.relayed(m.url)
            }
            applyChain(m.kind, url: target, pick: m.pick, headers: hdrs)
            flash("已切到 \(m.kind.badge)")
            return
        }

        // 第零级：片源站实时取源。
        // 站上那份片单里存的是带签名的分片地址，签几个小时就废；jasna / ltx / missav
        // 这几个无码破解区整区都是从站上那份来的，一过期就是「整片黑」而不是个别几部。
        // 这里拿番号去片源站现要一条，取到就直接播，比往下走去 115 / missav 快得多。
        if chainStep == 0, RealtimeSource.wanted(code: item.code, source: item.source) {
            flash(chainNote.isEmpty ? "这条播放地址过期了，去片源站要一条现的…"
                                    : "\(chainNote)，去片源站要一条现的…")
            if let hit = await RealtimeSource.shared.resolve(code: item.code) {
                applyChain(.live, url: hit.url, pick: nil, headers: hit.headers)
                flash("已切到实时源 · \(hit.res)")
                return
            }
            chainNote = "片源站上没取到这部"
        }

        // 第一级（第一优先）：115 网盘里有这部，就直接上 115 自己的播放器。
        // 走 App 里那份登录，不取直链、不猜签名，风控拦直链也照样能看。
        // 放在 missav / 全网抓源前面，是因为那两条都得现场搜、慢，而且换了 CDN 也不一定通；
        // 115 里有这部就该立刻让你看上，不该先白等十几秒再去 115。
        if chainStep == 0 {
            chainStep = 1
            if isCloudItem {
                // 115 片库里的条目：直链刚才已经试过、取不到才走到这儿，
                // 别再来一遍，直接用 115 浏览器播（没登录态就按游客身份开）
                pending115Pick = item.id
                // 欧美区先问一句「115 这边转好码没有」：网页播只认它自己的转码清单，
                // 刚离线完的 4K 原档常常还没转码，开了就是一整张黑屏白等二十秒。
                // 没清单就直接落第三级全网欧美站，别拿黑页拖着你。
                let hlsOK = westZone
                    ? await Cloud115.shared.hasPlayableHLS(pickcode: item.id)
                    : true
                if hlsOK, open115WebPlayer("115 直链取不到，改用 115 浏览器播") { return }
                chainNote = hlsOK ? "115 这条取不到地址" : "115 这边还没转好码（4K 原档要等它转）"
            } else if !Cloud115.shared.isLoggedIn {
                // 没登录态：只要手上有 pickcode，照样按游客身份开 115 播
                if !cloudPickcode.isEmpty, open115WebPlayer("免登录开 115 播这一部") { return }
                chainNote = "115 没登录，也没对到这部"
            } else {
                // 先在扫过的库里对一部；没扫过库 / 刚下完的新片，直接去 115 搜一次
                var pick = cloudPickcode
                if pick.isEmpty, !item.code.isEmpty || item.title.count >= 6 {
                    flash("去 115 里查这部…")
                    if let pc = await findIn115Online() { pick = pc }
                }
                if pick.isEmpty {
                    chainNote = "115 里没有这部"
                } else if let node = findIn115(), node.id == pick {
                    pending115Pick = node.id
                    flash("原源播不了，去 115 里找这部…")
                    if let url = await cloudStream(node) {
                        applyChain(.cloud, url: url, pick: node)
                        let q = node.res.isEmpty ? node.cat : "\(node.cat) · \(node.res)"
                        flash("已切到 115 · \(q)")
                        return
                    }
                    // 直链取不到（115 风控 / 签名不认）：别让黑屏挂着，
                    // 直接用 115 自己的播放器播这一部
                    if open115WebPlayer("115 直链没给，改用 115 浏览器播") { return }
                    chainNote = "115 这条取不到地址"
                } else {
                    // 库里没对上、但是 115 在线搜到了：直接浏览器播这一部
                    pending115Pick = pick
                    if open115WebPlayer("115 里有这部，改用 115 浏览器播") { return }
                    chainNote = "115 这条取不到地址"
                }
            }
        }

        // 第二级：missav 上同一个番号（免登录）
        // 欧美片在 missav 上根本没有——不进这一级，直接跳到全网欧美站
        if chainStep == 1, westZone {
            chainStep = 2
        }
        if chainStep == 1 {
            chainStep = 2
            if !isMissAV, !canHandoffMissAVWeb {
                // 没番号、也没 missav 片源页：那站上不可能有这部，别再白跑一趟网络
                chainNote = "missav 上没有这部（没番号、没片源页），跳过"
            } else if !isMissAV {
                flash(chainNote.isEmpty ? "原源播不了，去 missav 找这部…"
                                        : "\(chainNote)，去 missav 找这部…")
                let got = await missavStream()
                if let u = got.url {
                    applyChain(.missav, url: u, pick: nil)
                    flash("已切到 missav · \(got.res)")
                    return
                }
                chainNote = got.err ?? "115 和 missav 都没有这部"
            } else {
                // 手上这条本来就是 missav 的：别直接判死。
                // 片单里那条是早先抓的，多半过期 / 域名被线路掐了，
                // 回片源页现抓一条，或者换个 CDN 域名，常常就通了
                flash("missav 这条取不到，回片源页重新抓一条…")
                if let u = await reacquireMissAV() {
                    applyChain(.missav, url: u, pick: nil)
                    flash("已换到 missav 的新地址")
                    return
                }
                chainNote = "missav 这条连不上、重抓也没拿到"
            }
        }

        // 第三级：全网免账号站现抓（只认 1080 / 4K）
        if chainStep == 2 {
            chainStep = 3
            // 欧美片：没有番号，只能按厂牌 + 女优名 + 片名去欧美站搜
            if westZone {
                flash(chainNote.isEmpty ? "去全网欧美站找这部…"
                                        : "\(chainNote)，去全网欧美站找…")
                chainNote = "正在全网欧美站按片名搜（有 4K 取 4K，没有就 1080）"
                let got = await FreeWestSource.shared.resolve(title: item.title)
                if let h = got.hit, let u = URL(string: h.play) {
                    let hdrs = MPVHeader.join([MPVHeader.field("User-Agent", FreeWestSource.playUA),
                                               MPVHeader.field("Referer", h.referer)])
                    chainWebHeaders = hdrs
                    applyChain(.west, url: u, pick: nil, headers: hdrs)
                    flash("已切到 \(h.site) · \(h.res)")
                    return
                }
                chainNote = got.note
                chainDone = true
                liveError = "\(got.note)。115 直链、115 浏览器播、全网欧美站这三条都没接住这部。"
                flash("这几条都没接住这部")
                return
            }
            flash(chainNote.isEmpty ? "去全网免账号站找这部…"
                                    : "\(chainNote)，去全网免账号站找…")
            chainNote = "正在全网免账号站按番号搜（只认 1080 / 4K），这几家有人机校验，慢的话要半分钟"
            let got = await FreeWebSource.shared.resolve(code: item.code, title: item.title)
            if let h = got.hit, let u = URL(string: h.play) {
                chainWebHit = h
                applyChain(.web, url: u, pick: nil, headers: FreeWebSource.headers(for: h))
                flash("已切到全网抓源 · \(h.site) · \(h.res)")
                return
            }
            chainNote = got.note
            // 安全网：115 那一级因为刚登上 / 没扫库漏掉的，这里再补一次
            if !web115Failed, Cloud115.shared.isLoggedIn {
                if !cloudPickcode.isEmpty, open115WebPlayer("改用 115 浏览器播这一部") { return }
                chainNote = "115 里没有这部，交给 missav 网站"
            }

            // 115 里没有这部：按你的规矩，这一部交给 missav 网站，
            // 由站上自己的播放器接着播，别把黑屏留给你
            if await openMissavWebPlayer() { return }

            chainDone = true
            if !Cloud115.shared.isLoggedIn {
                flash("115 没登录，missav 那边也没打开；登一下 115 就能用浏览器播")
            } else {
                flash("115 和 missav 都没接上这部")
            }
        }
    }

    /// 在你扫过的 115 片库里找同一部：有番号按番号，没番号的（国产、欧美这类）按片名。
    /// 番号对不上就不算；片名只在高度重合时才认——宁可往下走 missav，
    /// 也不能随便拿一部不相干的顶上。
    private func findIn115() -> CloudLibrary.Node? {
        guard Cloud115.shared.isLoggedIn else { return nil }
        if let hit = findIn115ByCode() { return hit }
        return findIn115ByTitle()
    }

    private func findIn115ByCode() -> CloudLibrary.Node? {
        let raw = item.code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        let target = FreeSource.norm(raw)
        guard !target.isEmpty, target.contains("-") else { return nil }
        // search 已经按「番号全等 → 前缀 → 标题包含」排过序，取头一条能对上番号的
        return CloudLibrary.shared.search(raw, limit: 30).first { node in
            let n = FreeSource.norm(node.code)
            guard !n.isEmpty else { return false }
            if n == target { return true }
            // 文件名里番号有时候夹在标题里，退一步认「包含」
            return n.contains(target) || target.contains(n)
        }
    }

    /// 没番号那批按片名找。只在片名归一化之后互相包含（且够长）才认，
    /// 免得「人妻」两个字就乱配一部不相干的片子顶上。
    private func findIn115ByTitle() -> CloudLibrary.Node? {
        let raw = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.count >= 6 else { return nil }
        let key = CloudLibrary.searchKey(raw)
        guard key.count >= 6 else { return nil }
        for node in CloudLibrary.shared.search(raw, limit: 20) {
            let k = CloudLibrary.searchKey(node.title)
            guard k.count >= 6 else { continue }
            if k.contains(key) || key.contains(k) { return node }
            // 片名常常一边多一段后缀：前 8 个字对齐也算同一部
            if k.count >= 8, key.count >= 8, k.hasPrefix(String(key.prefix(8))) { return node }
        }
        return nil
    }

    /// 从 115 取这部片的播放地址（同一个番号、你库里那份）。
    /// 免登录优先开着时这条会先按游客态试，不要求登录。
    private func cloudStream(_ node: CloudLibrary.Node) async -> URL? {
        try? await Cloud115.shared.playURL(pickcode: node.id, skipCache: true)
    }

    /// missav 上同一个番号：先看索引里有没有现成的（快、不打扰片源站），
    /// 没有再现场去片源页抓一条。抓不到就把原因带出去，别一句「没找到」糊过去。
    private func missavStream() async -> (url: URL?, res: String, err: String?) {
        let raw = item.code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return (nil, "", "这部没番号，没法按番号找") }
        if let hit = FreeSource.shared.hit(for: raw),
           hit.play.lowercased().hasPrefix("http"), let u = URL(string: hit.play) {
            return (u, hit.res.isEmpty ? FreeSource.resOf(hit.play) : hit.res, nil)
        }
        let r = await FreeSource.shared.probeLive(code: raw)
        guard let play = r.play, let u = VaultAPI.absolute(play, base: Defaults.site) else {
            return (nil, "", r.error ?? "missav 上没找到这部")
        }
        return (u, FreeSource.resOf(play), nil)
    }

    /// missav 这条播不了：先换 CDN 域名（同一份签名，域名换对了照样能取），
    /// 再回片源页让播放器自己吐一条现用的地址。两条都拿不到才返回 nil。
    private func reacquireMissAV() async -> URL? {
        func hostKey(_ u: URL) -> String { u.host?.lowercased() ?? "" }
        var tried: Set<String> = []

        let current = liveURL ?? MissAVSource.shared.directURL(item)
        if let cur = current, BlockedCDNMemo.shared.isFamilyBlocked(cur) {
            tried.insert(hostKey(cur))
            if let alt = await firstWorkingMissAVAlternate(cur) { return alt }
        }
        let (fresh, _) = await MissAVSource.shared.freshStream(for: item)
        if let fresh {
            if BlockedCDNMemo.shared.isFamilyBlocked(fresh) {
                tried.insert(hostKey(fresh))
                if let alt = await firstWorkingMissAVAlternate(fresh) { return alt }
            } else {
                return fresh
            }
        }
        // 兜最后一手：原地址这个域名还没换过，就再试一遍（只试一次，别来回折腾）
        if let cur = current, !tried.contains(hostKey(cur)) {
            if let alt = await firstWorkingMissAVAlternate(cur) { return alt }
        }
        // 最后：回片源页把**整页所有清单**收回来，一条条试通。
        // 同一条片通常有 1080/720/480 好几条、还有几个 CDN 前缀，
        // 挑中的那条挂了不代表这部没得看 —— 用户要的就是「不能播就自动换一条能播的」。
        if let u = await firstWorkingMissAVPageStream() { return u }
        return nil
    }

    /// 片源页上的全部线路挨个探，谁能取到第一段分片就用谁。
    /// 只用 missav 站自己的清单（这一区的铁律：不掺别家源）。
    private func firstWorkingMissAVPageStream() async -> URL? {
        let pages = MissAVSource.shared.pageCandidates(item)
        guard !pages.isEmpty else { return nil }
        var candidates: [URL] = []
        for p in pages {
            let list = await MissAVSource.directCaptureAll(p)
            for s in list {
                guard let u = URL(string: s) else { continue }
                if !candidates.contains(u) { candidates.append(u) }
                if candidates.count >= 8 { break }
            }
            if !candidates.isEmpty { break }
        }
        guard !candidates.isEmpty else { return nil }
        // 每条再配一两个备用 CDN 前缀：同一份签名换个域名往往就通了
        var all: [URL] = []
        for c in candidates.prefix(4) {
            if !all.contains(c) { all.append(c) }
            for a in MissAVSource.alternateHosts(for: c).prefix(2) where !all.contains(a) {
                all.append(a)
            }
        }
        let probe = Array(all.prefix(8))
        let headers = StreamProbe.headers(fromMpvField: MissAVSource.shared.mpvHeaders)
        let hit = await withTaskGroup(of: (Int, Bool, Bool).self) { group -> Int? in
            for (i, u) in probe.enumerated() {
                group.addTask {
                    let out = await StreamProbe.run(url: u, headers: headers, timeout: 6)
                    return (i, out.reachable == true, out.transportBlocked)
                }
            }
            for await (i, ok, blocked) in group {
                if ok { group.cancelAll(); return i }
                if blocked { BlockedCDNMemo.shared.mark(probe[i].host) }
            }
            return nil
        }
        guard let hit, hit < probe.count else { return nil }
        return probe[hit]
    }

    /// 挨个试 CDN 的备用域名，谁的第一段分片真能取到就用谁。
    /// 不猜、不硬顶：探针说能取才算能取；同时只等 6 秒，别把人晾在那儿
    private func firstWorkingMissAVAlternate(_ url: URL) async -> URL? {
        let alts = Array(MissAVSource.alternateHosts(for: url).prefix(4))
        guard !alts.isEmpty else { return nil }
        let headers = StreamProbe.headers(fromMpvField: MissAVSource.shared.mpvHeaders)
        let hit = await withTaskGroup(of: (Int, Bool, Bool).self) { group -> Int? in
            for (i, alt) in alts.enumerated() {
                group.addTask {
                    let out = await StreamProbe.run(url: alt, headers: headers, timeout: 6)
                    return (i, out.reachable == true, out.transportBlocked)
                }
            }
            for await (i, ok, blocked) in group {
                if ok {
                    group.cancelAll()
                    return i
                }
                if blocked { BlockedCDNMemo.shared.mark(alts[i].host) }
            }
            return nil
        }
        guard let hit else { return nil }
        return alts[hit]
    }

    /// 全网抓来那条断了 / 播不了：回它原来那家站重抓一条新的，抓不到就明说换一家。
    /// （这条链已经走到最后一档，再往下没有级别了，所以只能原地重取。）
    private func refreshWebChain(resume: Double? = nil) async {
        guard !chainBusy else { return }
        chainBusy = true
        defer { chainBusy = false }
        guard let old = chainWebHit else {
            flash("这家源接不上了，点「重新找一遍」换一家")
            chainDone = true
            return
        }
        flash("这条源卡住了，回 \(old.site) 重抓一条…")
        guard let h = await FreeWebSource.shared.refresh(old), let u = URL(string: h.play) else {
            chainDone = true
            flash("\(old.site) 也接不上了，点「重新找一遍」换一家")
            return
        }
        chainWebHit = h
        chainWebHeaders = FreeWebSource.headers(for: h)
        chainURL = u
        FallbackMemo.set(item.code, .init(kind: .web, url: u, pick: nil, at: Date()))
        engine.state.failed = nil
        engine.streamIsFresh = true
        engine.forcePlay = true
        showDiagPanel = false
        firstFrameRescued = false
        plainReconnects = 0
        if let r = resume, r > 1 { resumeAt = r }
        lastPos = resumeAt
        sessionID += 1
        scheduleFirstFrameCheck()
        startWatchdog()
        flash("已接上 · \(h.site) · \(h.res)")
    }

    // MARK: - 色花堂同片中字版（内容比对）

    /// 欧美片起播后，在后台拿本片的厂牌 / 日期 / 演员 / 片名去色花堂比一遍：
    /// 只认同一部、而且带中字的帖子。比中了：
    ///   日期 + 厂牌都对上 → 自动切过去（片长还会事后核对一次）；
    ///   只对上厂牌 / 片名 → 顶上出一条，给一颗「切过去看」的按钮，由你点。
    /// 没比中就当没发生过：115 那条直链继续播，一个字都不改。
    @MainActor
    private func startSehuaContentCompare() async {
        guard compareZone, SehuaPlaySource.enabled, !shtBusy, !shtApplied else { return }
        guard shtFor != item.id else { return }
        shtBusy = true
        shtFor = item.id
        defer { shtBusy = false }

        // 比对只认「本片那个文件自己叫什么」。站上的片名是加工过的（有的小写、
        // 有的抹了画质组名、有的拼成中文），拿它去搜十有八九对不上号。
        shtNote = "色花堂：先看这部片子本身叫什么…"
        let realName = await CloudRealName.resolve(item: item)
        shtFileName = realName
        let fp = SehuaContentMatch.fingerprint(item: item,
                                               runtimeDuration: engine.state.duration,
                                               fileName: realName)
        guard fp.searchable else {
            shtNote = "色花堂：文件名「\(fp.fileName)」里认不出厂牌、日期、演员，没去比，不乱切"
            return
        }
        shtNote = "色花堂：按文件名「\(fp.fileName)」比同一部…"
        stage("色花堂 · 按文件名比对同片中字版…", keep: 0)

        let r = await SehuaPlaySource.matchContent(fp: fp, budget: 34)
        // 结论后面挂上「是按哪个文件名比的」——用户一眼能看出比的是不是这部本身
        let byName = "比对用文件名「\(fp.fileName)」"
        shtNote = r.note.isEmpty ? byName : r.note + " · " + byName
        guard let best = r.best else {
            if !r.blocked.isEmpty {
                shtNote += " ｜ " + r.blocked.prefix(2).joined(separator: "；")
            }
            return
        }

        if let link = r.link {
            shtOfferBest = best
            shtOfferLink = link
            shtOfferLeads = []
            // 色花堂的标题里会写档位（720P / 1080P 这种）。手上这部片名写的是 4K/1080，
            // 中字版标题却是 720 —— 自动换过去等于自己把画质往下砍，绝不这么干：
            // 摆一条提示让人自己决定，他不点就还是原来的画质。
            let claimRank = QualityRank.claim(item.title + " " + item.code)
            let linkRank = QualityRank.claim(link.title + " " + link.page)
            let wouldDrop = claimRank >= 3 && linkRank > 0 && linkRank < claimRank
            if best.high, SehuaPlaySource.autoSwitch, !wouldDrop {
                switchToSehuaContent(link: link, best: best)
            } else if wouldDrop {
                shtBarText = "找到同片中字版 · \(best.confidence)%（那条是 \(QualityRank.label(linkRank))，画质更低，没自动换；要中字点这里）"
                shtBarKind = "switch"
                scheduleShtBarHide(after: 20)
            } else {
                shtBarText = "找到同片中字版 · \(best.confidence)%（\(best.basis.joined(separator: "、")))"
                shtBarKind = "switch"
                scheduleShtBarHide(after: 20)
            }
        } else if !r.leads.isEmpty {
            shtOfferBest = best
            shtOfferLink = nil
            shtOfferLeads = r.leads
            shtBarText = "同片中字版只有磁力 · 复制去 115 离线"
            shtBarKind = "copy"
            scheduleShtBarHide(after: 20)
        }
    }

    /// 换成色花堂那一条。位置、解码、看护全按换流那套走，进度接着刚才的。
    @MainActor
    private func switchToSehuaContent(link: SehuaPlaySource.Link, best: SehuaContentMatch.Candidate) {
        guard !shtApplied else { return }
        // 记住原来那条，随时能切回去（原来没有额外流时也能退回 115 直链）
        shtRevertKind = chainKind
        shtRevertURL = chainURL
        shtRevertHeaders = chainWebHeaders
        shtRevertPick = chainPick
        shtCanRevert = true
        shtExpectDuration = engine.state.duration > 1 ? engine.state.duration : Double(item.duration)

        shtApplied = true
        // 115 那两条路到此收工：已经换成中字版了，别再让它们把它顶掉
        show115Web = false
        web115Failed = true
        westWebTried = true
        let headers = MPVHeader.join([
            MPVHeader.field("User-Agent", FreeWestSource.playUA),
            MPVHeader.field("Referer", link.page)
        ])
        applyChain(.west, url: link.url, pick: nil, headers: headers)
        FallbackMemo.remove(item.code)
        flash("已切同片中字版 · \(best.confidence)%")
        shtBarText = "正在播同片中字版 · \(best.confidence)%（\(best.basis.joined(separator: "、")))"
        shtBarKind = "revert"
        scheduleShtBarHide(after: 14)
    }

    /// 切回原来那条（用户点的，或者片长核对没过自动退回）
    @MainActor
    private func revertSehuaContent(auto: Bool = false) {
        guard shtApplied else { return }
        shtApplied = false
        shtExpectDuration = 0
        let now = engine.state.time
        if shtCanRevert, shtRevertURL != nil || shtRevertKind != .none {
            chainKind = shtRevertKind
            chainPick = shtRevertPick
            chainWebHeaders = shtRevertHeaders
            chainURL = shtRevertURL
            engine.state.failed = nil
            engine.streamIsFresh = true
            engine.forcePlay = true
            if now > 1 { resumeAt = now; lastPos = now }
            sessionID += 1
            scheduleFirstFrameCheck()
            startWatchdog()
            flash(auto ? "这条跟本片对不上，已退回原版" : "已切回原版")
        } else {
            // 原来就是 115 直链那条：清掉换流状态，让 115 重新取一条
            chainURL = nil
            chainKind = .cloud
            chainWebHeaders = nil
            if now > 1 { resumeAt = now }
            Task { @MainActor in await resolveCloud() }
            flash(auto ? "这条跟本片对不上，已退回 115 直链" : "已切回 115 直链")
        }
        shtBarKind = ""
        shtBarText = ""
    }

    /// 切过去之后核对片长：差太多说明比错了（同厂牌另一场戏），自动退回。
    /// 这是最后一道保险——比错一部片，用户是不会去查是哪一步错了的。
    @MainActor
    private func checkSehuaDuration(_ d: Double) {
        guard shtApplied, shtExpectDuration > 300, d > 300 else { return }
        let expect = shtExpectDuration
        let diff = abs(d - expect)
        guard diff > max(150, expect * 0.05) else { return }
        shtNote = String(format: "色花堂：接上的那条时长对不上（本片 %.0f 分 / 它 %.0f 分），已退回原版",
                         expect / 60, d / 60)
        revertSehuaContent(auto: true)
    }

    @MainActor
    private func scheduleShtBarHide(after seconds: Double) {
        let mark = shtBarText
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            guard self.shtBarText == mark else { return }
            withAnimation(.easeInOut(duration: 0.25)) {
                self.shtBarKind = ""
                self.shtBarText = ""
            }
        }
    }

    private var sehuaBar: some View {
        HStack(spacing: 10) {
            Image(systemName: shtBarKind == "revert" ? "captions.bubble.fill" : "arrow.triangle.2.circlepath")
                .font(.system(size: 12, weight: .bold))
                .foregroundColor(Theme.gold)
            Text(shtBarText)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundColor(.white)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 6)
            if shtBarKind == "switch", let link = shtOfferLink {
                Button {
                    switchToSehuaContent(link: link, best: shtOfferBest ?? SehuaContentMatch.Candidate())
                } label: {
                    Text("切过去看")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundColor(.black)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(Theme.gold))
                }
                .buttonStyle(.plain)
            } else if shtBarKind == "copy", let m = shtOfferLeads.first {
                Button {
                    UIPasteboard.general.string = m
                    flash("磁力已复制，去 115 离线好就能播")
                    shtBarKind = ""
                    shtBarText = ""
                } label: {
                    Text("复制磁力")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundColor(.black)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(Theme.gold))
                }
                .buttonStyle(.plain)
            } else if shtBarKind == "revert" {
                Button {
                    revertSehuaContent()
                } label: {
                    Text("切回原版")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundColor(Theme.gold)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(Capsule().stroke(Theme.gold.opacity(0.7), lineWidth: 1))
                }
                .buttonStyle(.plain)
            }
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    shtBarKind = ""
                    shtBarText = ""
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(Theme.dim)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.black.opacity(0.72))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Theme.gold.opacity(0.45), lineWidth: 1)
                )
        )
    }

    /// 换上兜底那条流：清掉失败态、接着刚才的进度、重新起自检和断流看护
    private func applyChain(_ kind: FallbackKind, url: URL, pick: CloudLibrary.Node?,
                            headers: String? = nil) {
        let now = engine.state.time
        if now > 1 {
            resumeAt = now
        } else if resumeAt <= 1 {
            resumeAt = store.record(for: item)?.position ?? 0
        }
        chainKind = kind
        chainPick = pick
        chainURL = url
        // 单线路铁律：换上原生这条流 = 画面回到内核，
        // 网页播放器那两层必须同时撤掉，绝不允许一页一内核同时跑。
        show115Web = false
        showWebFallback = false
        missavWebURLOverride = ""
        // 全网抓来那条要带它自己那家站的 UA / 来源页 / cookie，
        // 拿 115 或 missav 的头去拉别家的分片只会 403
        chainWebHeaders = headers
        // 记一笔：同一部片下次点开就不用再等一遍原源失败。
        // 115 那条存**上游地址**，不存本机中转地址——本地端口每次启动都变，
        // 存中转的等于存了个死端口，下次点开直接黑屏
        let memoURL = HLSRelay.upstreamOf(url) ?? url
        FallbackMemo.set(item.code, .init(kind: kind, url: memoURL, pick: pick, at: Date()))
        liveError = nil
        cloudError = nil
        liveDiag = ""
        engine.state.failed = nil
        engine.streamIsFresh = true
        engine.forcePlay = true
        // 换上能播的源了，之前那张「三档解码都试完」的诊断面板得收掉，
        // 不然画面上一直压着一块黑的
        showDiagPanel = false
        firstFrameRescued = false
        plainReconnects = 0
        sessionID += 1
        scheduleFirstFrameCheck()
        startWatchdog()
    }

    /// 第一次进播放页提一句手势怎么用，之后就靠屏幕中间的数值提示
    private func showGestureTipIfNeeded() {
        guard !Defaults.gestureTipShown else { return }
        Defaults.gestureTipShown = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            withAnimation { toast = "左半边上下滑 调亮度 · 右半边上下滑 调音量 · 中间横滑 拖进度" }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) {
                withAnimation { toast = nil }
            }
        }
    }

    private func saveProgress() {
        guard item.isNativePlayable else { return }
        let s = engine.state
        guard s.duration > 1, s.time > 0 else { return }
        store.updateProgress(item, position: s.time, duration: s.duration)
    }

    /// 一次退回主页：播放页是盖在详情页那张卡上的全屏层，以前这里只 dismiss()，
    /// 关掉的只是自己这层，落到详情页，得再点一下才回主页（连点两下，拖着还容易点空）。
    /// 现在先把详情页那张卡收掉，整棵树一起走；「用夜匣打开」那种根级进来的没有那张卡，
    /// 就靠后面那一下把自己这层关掉。
    private func exitToHome() {
        saveProgress()
        // 用户自己按返回走的：这不是「死在起播」，把旗收掉，别让下一次起播白背省内存档
        PlayGuard.leavePlayer()
        NVTrace.playerLive(false)
        NotificationCenter.default.post(name: .nvBackToHome, object: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            dismiss()
        }
    }

    // MARK: - 加载本地字幕

    /// 从「文件」里挑一条字幕，挂到正在播的这部片上。
    ///
    /// 面板里那颗「加载本地字幕」、控制条那颗字幕图标、播放设置里的「载入字幕」，
    /// 三处都走这一条路 —— 以前三处各弹各的（其中两处还是套在 sheet 里面再弹
    /// UIDocumentPicker），iPadOS 16 上经常点一下什么也不发生，选了文件也没回调。
    /// 现在统一：先把自己这些面板收掉，等转场走完再把系统文件选择器直接
    /// present 到最顶层控制器上。
    private func openLocalSubtitlePicker() {
        showSubPanel = false
        showOptions = false
        showAudioPanel = false
        subTip = "正在打开「文件」…"
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            LocalSubtitlePick.present { urls in
                self.handleSubtitlePick(urls)
            } onCancel: {
                self.subTip = nil
                self.flash("没选字幕文件")
            }
        }
    }

    private func handleSubtitlePick(_ urls: [URL]) {
        guard !urls.isEmpty else { subTip = nil; flash("没选字幕文件"); return }

        let lib = SubtitleLibrary.shared
        // 收进字幕库：顺手把 GBK / Big5 转成 UTF-8（不然挂上去是一屏乱码），
        // 站上下的那种 .zip 字幕包也在这里面直接拆开，不用先解压
        let r = lib.importLocalFiles(urls)

        guard let fallback = r.firstPath else {
            let why = r.errors.first ?? "这份认不出来"
            subTip = why + "。支持 .srt / .ass / .ssa / .vtt，带字幕的 .zip 也能直接选。"
            flash(why)
            return
        }

        // 一次选了好几条：优先挂跟当前这部片对得上的那条，别挂错
        let picked = Set(r.names)
        let imported = lib.entries.filter { picked.contains($0.id) }
        let matchedInPick = lib.entry(for: item).flatMap { e in imported.first(where: { $0.id == e.id }) }
        let target = matchedInPick?.url.path ?? fallback
        let entry = imported.first(where: { $0.url.path == target })

        // 挂载走跟自动匹配同一套（体检 → 挂 → 记偏移），
        // 别在这里另起一条只改面板不动内核的路
        guard mountLocalSubtitle(target, item: item) else {
            subTip = "这条字幕一句都解析不出来（时间轴坏了？），换一份再试。"
            flash("字幕解析不出来，换一份试试")
            return
        }
        // 你自己亲手选的这条：不许自动匹配回头把它抢掉
        manualSub = true

        // 记住「这条就是这部片的」：下次开播直接挂，不用再选一遍
        if let e = entry, e.boundItemID != item.id {
            lib.bind(e, to: item)
        }

        // 115 浏览器播那条路：同一份字幕也交给页面里的浮层，
        // 不然网页播还是没字（浮层吃的是 SRT 正文，.ass 那边解不出轴就不动它）
        if show115Web {
            let text = (try? String(contentsOfFile: target, encoding: .utf8)) ?? ""
            if text.contains("-->") { web115Sub = text }
        }

        let name = URL(fileURLWithPath: target).lastPathComponent
        let health = localSubHealth.map { " · " + $0.summary } ?? ""
        subTip = "已加载本地字幕：\(name)" + health + (r.ok > 1 ? "（这次一共进来 \(r.ok) 条）" : "")
        flash("本地字幕已挂上 · \(name)")
    }

    private func timeText(_ s: Double) -> String {
        guard s.isFinite, s >= 0 else { return "00:00" }
        let total = Int(s.rounded())
        let h = total / 3600, m = (total % 3600) / 60, sec = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%02d:%02d", m, sec)
    }
}

extension Notification.Name {
    /// 播放页那颗 ‹ 点了以后，让主屏把详情页那张卡收掉 —— 一次就回主页。
    static let nvBackToHome = Notification.Name("nv.backToHome")
}

// MARK: - 系统播放器兜底（AVPlayer）

/// libmpv 那条链一条画面都不出的时候，拿它放同一部片。
///
/// 为什么值得单开一条路：libmpv 在这台机器上是「MoltenVK 渲染 + 自己的解码器」，
/// 一旦这条链不出帧，屏幕就是全黑，而且没有任何错误可看。
/// AVPlayer 走的是 iOS 系统自己的硬解和渲染，跟 libmpv 完全不共享代码 ——
/// 它要是能出画面，就说明片源没问题，问题在 libmpv 那一层；
/// 它要也黑，就说明这条流本机根本取不到，跟解码无关。
///
/// 只做「能看见画面」这一件事：不能拖进度、不能挂外挂字幕 ——
/// 它是兜底，不是替代品。
struct AVPlayerSurface: UIViewRepresentable {
    let url: URL
    let headers: String?
    let startAt: Double
    var onResult: (String) -> Void = { _ in }

    final class PlayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    final class Coordinator {
        var player: AVPlayer?
        var timer: Timer?
        var onResult: (String) -> Void = { _ in }
        var reported = false

        @objc func tick() {
            guard !reported, let p = player, let it = p.currentItem else { return }
            if let e = it.error ?? p.error {
                reported = true
                onResult("系统播放器报错：\((e as NSError).localizedDescription)")
                return
            }
            let s = it.presentationSize
            if s.width > 1, s.height > 1 {
                reported = true
                onResult("系统播放器出画面 \(Int(s.width))×\(Int(s.height))")
            }
        }

        func stop() {
            timer?.invalidate()
            timer = nil
            player?.pause()
            player = nil
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> PlayerView {
        let v = PlayerView()
        v.backgroundColor = .black
        v.playerLayer.videoGravity = .resizeAspect

        var opts: [String: Any] = [:]
        let h = MPVPlayerController.headerFields(from: headers)
        if !h.isEmpty { opts["AVURLAssetHTTPHeaderFieldsKey"] = h }
        let asset = AVURLAsset(url: url, options: opts)
        let item = AVPlayerItem(asset: asset)
        let p = AVPlayer(playerItem: item)
        p.automaticallyWaitsToMinimizeStalling = true
        v.playerLayer.player = p

        context.coordinator.player = p
        context.coordinator.onResult = onResult
        if startAt > 1 {
            p.seek(to: CMTime(seconds: startAt, preferredTimescale: 600))
        }
        p.play()

        let t = Timer.scheduledTimer(timeInterval: 1.0, target: context.coordinator,
                                     selector: #selector(Coordinator.tick), userInfo: nil, repeats: true)
        context.coordinator.timer = t
        return v
    }

    func updateUIView(_ uiView: PlayerView, context: Context) {}

    static func dismantleUIView(_ uiView: PlayerView, coordinator: Coordinator) {
        coordinator.stop()
        uiView.playerLayer.player = nil
    }
}
