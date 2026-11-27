import UIKit
import AVFoundation
#if !canImport(Libmpv) && !canImport(MPVKit)
#error("MPVKit 没链上：找不到 Libmpv 模块")
#endif

#if canImport(Libmpv)
import Libmpv
#elseif canImport(MPVKit)
import MPVKit
#endif

/// 播放器状态，供界面绑定
struct PlayerState: Equatable {
    var time: Double = 0
    var duration: Double = 0
    var paused: Bool = true
    var buffering: Bool = false
    var ended: Bool = false
    var failed: String? = nil
    /// 解出来的画面宽度。0 = 内核还没拿到任何视频帧（这就是「黑屏但控制条在」的判据）
    var videoWidth: Int = 0
    var videoHeight: Int = 0
    /// 正在跳转：拖动松手之后、内核真正落到目标位置之前。界面靠它显示「正在跳 + 缓冲进度」
    var seeking: Bool = false
    /// 这次要跳到第几秒（拖动松手那一刻的目标，不是内核当前的实时位置）
    var seekTarget: Double = 0
    /// 已经下载/缓存到第几秒。进度条上那条浅色的「下到这儿了」就是它
    var cachedEnd: Double = 0
    /// 缓存填充百分比 0…100
    var bufferPercent: Int = 0
    /// 显示层丢帧数（跟不上就丢，画面看着一卡一卡就是它）
    var dropFrames: Int = 0
    /// 解码层丢帧数
    var decoderDropFrames: Int = 0
    /// 内核实际解出来的帧率 / 屏幕刷新率。俩数对不上就是渲染跟不上
    var vfFps: Double = 0
    var displayFps: Double = 0
    /// 片子里自带中文（内嵌）字幕轨：有这条就说明不用挂外挂字幕文件了
    var embeddedChineseSub: Bool = false
    /// 内核这一会儿到底让不让字幕上屏。屏幕上一个字都没有时，先看这一位。
    var subVisible: Bool = true
    /// 轨道表已经探过一遍（无内嵌中文的话，外挂字幕就是在这之后才挂的）
    var tracksProbed: Bool = false
}

/// 内核报出来的一条轨道（音轨 / 字幕轨 / 视频轨）。
///
/// 以前面板里只有「切换音轨」这种盲切：点一下换个下一条，不知道自己换到了哪条。
/// 本地 mkv 常常带四条音轨、六七条字幕，盲切根本没法用，所以把轨道表摊出来让用户直接点。
struct MPVTrackInfo: Identifiable, Equatable {
    let id: Int
    /// mpv 的轨道类型：video / audio / sub
    let kind: String
    var title: String
    var lang: String
    /// 外挂进来的（字幕文件 / 外部音轨），不是片子里自带的
    var external: Bool
    /// 内核当前选中的是不是这条
    var selected: Bool
    var isDefault: Bool

    var displayName: String {
        var parts: [String] = []
        if !title.isEmpty { parts.append(title) }
        if !lang.isEmpty { parts.append(lang.uppercased()) }
        if parts.isEmpty {
            parts.append(kind == "sub" ? "字幕轨 \(id)" : "音轨 \(id)")
        }
        if external { parts.append("外挂") }
        return parts.joined(separator: " · ")
    }
}

/// 片子里的一章（mkv 常见；本地文件里尤其多）
struct MPVChapterInfo: Identifiable, Equatable {
    let id: Int
    var title: String
    var time: Double

    var clock: String {
        let t = max(0, Int(time.rounded()))
        let h = t / 3600, m = (t % 3600) / 60, s = t % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s)
                     : String(format: "%02d:%02d", m, s)
    }
}

/// 解码/渲染方式。黑屏但没报错，多半是这条路不通，逐个换着试：
/// 硬解 → 软解 → 换渲染后端再软解。每一档都是完整重建内核，不靠原地改参数。
enum DecodeMode: Int, CaseIterable {
    case hardware = 0
    case software = 1
    case plainGPU = 2

    var title: String {
        switch self {
        case .hardware: return "硬解"
        case .software: return "软解"
        case .plainGPU: return "换渲染后端"
        }
    }
}

/// libmpv 内核。画面直接出到 CAMetalLayer，走 MoltenVK + VideoToolbox 硬解。
final class MPVPlayerController: UIViewController {

    let metalLayer = MetalLayer()

    private var mpv: OpaquePointer?
    private let eventQueue = DispatchQueue(label: "nv.mpv.events", qos: .userInitiated)
    private var tickTimer: Timer?

    private(set) var state = PlayerState()
    var onState: ((PlayerState) -> Void)?

    private var pendingURL: URL?
    /// 内核真正 loadfile 进去的那条地址（外站源会被换成 127.0.0.1 中转地址）。
    /// 自救重载、诊断面板都得认它，不然一重载又拿裸 https 去撞同一堵墙。
    private var loadedURL: URL?

    static func headerFields(from raw: String?) -> [String: String] {
        guard let raw, !raw.isEmpty else { return [:] }
        var out: [String: String] = [:]
        for line in raw.split(whereSeparator: { $0 == "\r" || $0 == "\n" }) {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let k = line[..<colon].trimmingCharacters(in: .whitespaces)
            let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if !k.isEmpty, !v.isEmpty { out[k] = v }
        }
        return out
    }
    private var pendingStart: Double = 0
    /// 载入成功后要落到的秒数（续播用）。走 seek，不走 loadfile 的选项参数。
    private var pendingSeekAfterLoad: Double?
    private var pendingHeaders: String?
    private var pendingMode: DecodeMode = .hardware
    /// 起播按省内存档缓存（4K 原档 / 上次死在起播时由外层置上）
    var lightCache = false
    private var didSetup = false
    private var didLoad = false
    private var shuttingDown = false
    private var speed: Double = 1.0
    private var subtitleCandidates: [String] = []

    /// 片子里那条内嵌字幕轨：内核每报出新的一句就回一次（精译拿它做「边看边译」）。
    /// 内嵌轨没法整条导出来，只能顺着时间轴一句句接——所以这条路比外挂字幕晚半拍，
    /// 但总比「这片没外挂字幕就彻底没中文」强。
    var onEmbeddedSubText: ((String, Double) -> Void)?
    private var captureEmbeddedSub = false
    private var lastCapturedSubText = ""
    /// 片子自带的那条中文轨的轨道号（nil = 这片没有内嵌中文字幕）
    private(set) var embeddedChineseTrackID: Int?
    /// 这次跳转是什么时候按下去的，用来收掉「正在跳」提示
    private var seekStartedAt = Date()
    /// 上一拍内核报的位置：位置开始往前走就说明跳转已经落地
    private var seekLastPos: Double = -1

    /// 内核日志尾巴。黑屏时把这几行贴出来，比任何猜测都准
    private let logLock = NSLock()
    private var logs: [String] = []
    /// 内核报出来的分片 403 条数。签名一过期，mpv 只会狂 skip，
    /// 进度条还在走、画面已经废了，光看「卡不卡」发现不了，得数这个
    private var forbiddenCount = 0
    /// 实际生效的硬解方式（videotoolbox / no / 空）
    private(set) var hwdecCurrent: String = ""
    /// 内核真起不来时把原因留下来，诊断里能直接看到是哪一步挂的
    private(set) var setupFailure: String = ""

    // MARK: - 全屏铺满 / 镜像（存储属性必须放类体里，扩展里只能放计算属性）

    /// 用户是不是点了「铺满」。换片、重建内核之后靠它自动铺回去
    private var fillOn = false
    /// 镜像开关。以前镜像和裁黑边都直接 vf set / vf clr，谁后设谁把对方顶掉，
    /// 现在两边都从 composeVideoFilters 走，能叠着用
    private var mirrorOn = false
    /// 量出来的内嵌黑边（视频原始像素）。nil = 还没量，或者这部压根没黑边
    private var bakedCrop: (w: Int, h: Int, x: Int, y: Int)?
    /// 正在等内核写截图，别叠着发第二次
    private var fillProbing = false
    /// 量黑边一律丢到这个后台队列：截图命令会阻塞调用线程，放主线程就是整页卡死
    private let probeQueue = DispatchQueue(label: "nv.fill.probe", qos: .utility)
    /// 自动量黑边的次数（每部片最多两次：一次起量、一次补量）
    private var autoMeasureTries = 0
    /// 当前挂上的滤镜链。跟目标一样就不再重设——反复设 vf 会不停重建链，画面一秒顿几下
    private var appliedChainCache: String?
    /// 画质增强是不是把硬解临时切到了 copy 档（只有切过才需要恢复）
    private var hwdecBoosted = false
    /// 量黑边一共试了几轮（v270 起不再「试三次就放弃」，一直试到量到为止，给个上限防死循环）
    private var fillAttempts = 0
    /// 下一次去量的时间点（时间戳）。失败也只是往后推，不是终点
    private var fillNextProbeAt: TimeInterval = 0
    /// 内核级黑边检测（cropdetect）是不是挂着
    private var cropDetectRunning = false
    /// cropdetect 连着报出来的结果，凑够 3 个一致的才认
    private var cropDetectHits: [(w: Int, h: Int, x: Int, y: Int)] = []
    /// cropdetect 这轮跑到什么时候收手
    private var cropDetectUntil: TimeInterval = 0
    /// 已经确认这部片是满帧（没有内嵌黑边），别反复量
    private var fillKnownFullFrame = false
    /// 视频原始尺寸（裁过之后 width/height 会变，手动裁边得按原始的算）
    private var fillNativeW = 0
    private var fillNativeH = 0
    /// 手动点铺满那次，量出结果要回话给界面
    private var fillDoneHint: ((String) -> Void)?
    /// 已经提示过「量不出来，去设置里手动选画幅」，别反复闪提示
    private var fillGaveUpNotified = false
    /// 手动裁边（每侧裁掉百分之几）。全 0 = 交给内核自己量。
    /// 有一类转录片的黑边里烧了站标和计时，自动怎么量都量不准，只能按眼睛看到的拖。
    private var cropTopPct: Double = 0
    private var cropBottomPct: Double = 0
    private var cropLRPct: Double = 0
    /// 一键满屏时的「拉伸填满」：keepaspect=no，不管量没量到黑边，画面都硬铺满整块屏。
    /// 光靠 crop 永远有一种片量不准（黑边里烧站标和计时），拉伸是最后那道保证。
    private var stretchOn = false
    /// 画质增强已下线，这个字段恒为 0（见 setEnhance 的说明）
    private var enhanceLevel = 0
    /// 额外放大百分比（0…40）。等比例整块放大（video-zoom），比例不变、人物不走型，
    /// 用来把量不掉的那条黑边整块推出屏幕。
    private var extraZoomPct: Double = 0
    /// 画质增强真的挂上去了没有（挂失败就不算开，界面上要能说清）
    private var enhanceApplied = false
    /// 等画面出来之后再挂增强链。起播前挂等于拿视频链赌博，v272 就是栽在这儿
    private var enhancePending = false
    /// 无画面自救：起播时刻、已经救到第几步（0 没救过 / 1 撤滤镜 / 2 改软解）
    private var loadStartedAt: Double = 0
    private var rescueStage = 0
    private var pictureSeen = false
    /// 量到（或手动裁）之后回话给界面，把设置里的那三根滑杆填成实际的数
    var fillCropReport: ((Double, Double, Double) -> Void)?

    // MARK: - 生命周期

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        metalLayer.frame = view.bounds
        metalLayer.contentsScale = UIScreen.main.nativeScale
        metalLayer.framebufferOnly = true
        metalLayer.backgroundColor = UIColor.black.cgColor
        view.layer.addSublayer(metalLayer)

        configureAudioSession()
        // ⚠️ 内核建立是起播这条路上最重的一下：MoltenVK 上下文、解码器、一圈 gpu 选项，
        // 全在这一步里跑完。以前它是 viewDidLoad 里同步跑完的，也就是跟全屏转场的
        // 首帧挤在同一帧上——主线程一口气被占死，系统看门狗（0x8BADF00D）五秒判死。
        // 11-24 17:39:59 那次异常退出就是：点播放之后整段记录停在 play-tap，
        // 详情页那三笔（detail-open / built / cover）都是好的，说明崩在起播这一下。
        //
        // 现在把黑底先铺出来、让这一帧过去，下一轮 runloop 再建内核。
        // 画面上看不出区别（本来就是黑底等首帧），主线程却不用在转场那一帧背这份活。
        NVTrace.mark("kernel-build-queued", pendingURL?.isFileURL == true ? "本地片" : "网络流")
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.didSetup else { return }
            // ⚠️ 整段建内核 = MoltenVK 上下文 + 解码器 + 一圈 gpu 选项，在 A10X 上要 2～4 秒。
            // 以前这段是压在主线程上的（只是从转场那一帧挪到了下一轮 runloop）——
            // 主线程一堵就是三四秒，系统的看门狗直接判死：表现就是「点视频就闪退」，
            // 留痕停在 player-body / kernel-build-start，mem 却只有 90M 左右。
            // 现在放到后台线程，主线程只负责在它建好之后接上播放。
            // mpv 的 create / initialize 本身线程安全；碰界面的一律回主线程（见 pushFailed）。
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else { return }
                NVTrace.mark("kernel-build-start")
                self.setupMPV()
                NVTrace.mark("kernel-build-done")
                DispatchQueue.main.async {
                    // 内核晚建了：viewDidAppear 那次 startIfReady 会因为 didSetup=false
                    // 直接 return，这里补一把，不然画面会一直停在黑底等下一次布局
                    self.startIfReady()
                    self.startTicker()
                }
            }
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.frame = view.bounds
        CATransaction.commit()
    }

    deinit {
        tickTimer?.invalidate()
        shutdown()
    }

    private func configureAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .moviePlayback, options: [.allowAirPlay])
            try session.setActive(true)
        } catch {
            // 声音设置失败不阻断播放
        }
    }

    // MARK: - mpv 初始化

    private func setupMPV() {
        guard !didSetup else { return }
        didSetup = true

        guard let handle = mpv_create() else {
            setupFailure = "mpv_create 返回空（mpv 运行库没链上）"
            pushFailed("播放内核没起来：初始化失败，点「诊断」看详情")
            return
        }
        mpv = handle

        mpv_set_option_string(handle, "config", "no")
        mpv_set_option_string(handle, "terminal", "no")

        // 渲染：Metal（经 MoltenVK）
        //
        // 后端两档由用户自己选（设置 → 播放内核），默认 gpu-next。
        // 诊断面板里那档「换渲染后端」优先级更高：那是黑屏排障用的应急档，
        // 一旦走到 .plainGPU 就强制老后端，不再看设置。
        switch pendingMode {
        case .hardware, .software:
            let want = (KernelSettings.renderBackend == .plainGPU || KernelSettings.forcePlainRenderer)
            ? "gpu" : "gpu-next"
            mpv_set_option_string(handle, "vo", want)
            mpv_set_option_string(handle, "gpu-api", "vulkan")
            mpv_set_option_string(handle, "gpu-context", "moltenvk")
        case .plainGPU:
            mpv_set_option_string(handle, "vo", "gpu")
            mpv_set_option_string(handle, "gpu-api", "vulkan")
            mpv_set_option_string(handle, "gpu-context", "moltenvk")
        }

        // 解码：A10X 走 VideoToolbox 硬解；硬解出不来画面就逐档退。
        // 设置里把硬解关掉的时候，.hardware 这一档也让内核软解——
        // 诊断那个「换解码」的循环语义不变，只是硬解档听用户的开关。
        switch pendingMode {
        case .hardware:
            if KernelSettings.hardwareDecoding {
                // 挂了画质增强（lavfi 滤镜）就不能用纯硬解：
                // VideoToolbox 解出来的帧在 GPU 上，libavfilter 拿不到，
                // 滤镜链建不起来会把整条视频链一起拖垮 —— 表现就是有声无画、所有片都放不了。
                // copy 档把帧拷回内存给滤镜用，比整片软解省得多。
                // 画质增强已下线（见 setEnhance）：硬解不再为滤镜降级成 copy 模式
                mpv_set_option_string(handle, "hwdec", "videotoolbox")
                mpv_set_option_string(handle, "hwdec-codecs", "h264,hevc,prores")
            } else {
                mpv_set_option_string(handle, "hwdec", "no")
            }
        case .software, .plainGPU:
            mpv_set_option_string(handle, "hwdec", "no")
        }
        // 软解时留出主线程和渲染线程的余量；A10X 六核全占反而会跟界面抢核
        mpv_set_option_string(handle, "vd-lavc-threads", "4")

        // 缓存：网络 HLS 稳一点。缓存给足，拖进度才不用每次都等上游
        // 三档由用户在「播放内核」里选：省内存 / 标准 / 多缓存。
        // 默认标准（向前 128MiB + 向后 32MiB）：iPad 2017 内存 4G 以内，
        // 再往上压 4K 长片容易吃满，一旦被系统压内存就跟着解码一起抖，表现同样是掉帧。
        let cacheLevel = KernelSettings.effectiveCacheLevel(heavy4K: lightCache)
        NVTrace.mark("kernel-cache", "\(cacheLevel.title)\(lightCache ? " · 4K 原档" : "")")
        mpv_set_option_string(handle, "cache", "yes")
        mpv_set_option_string(handle, "cache-secs", cacheLevel.seconds)
        mpv_set_option_string(handle, "demuxer-max-bytes", cacheLevel.forwardBytes)
        mpv_set_option_string(handle, "demuxer-max-back-bytes", cacheLevel.backwardBytes)
        mpv_set_option_string(handle, "demuxer-readahead-secs", cacheLevel.seconds)
        // 网络流也能在「已经缓存的那段」里秒拖：不加这个，每拖一次都要回去重新拉流
        mpv_set_option_string(handle, "demuxer-seekable-cache", "yes")
        // 一开播别因为缓存没满就黑屏等人（那几秒最像「卡死」）
        mpv_set_option_string(handle, "cache-pause-initial", "no")
        // 掉帧的关键：解码/渲染跟不上就丢帧继续，绝不让画面停在那儿等
        mpv_set_option_string(handle, "framedrop", "decoder+vo")
        mpv_set_option_string(handle, "hr-seek-framedrop", "yes")
        mpv_set_option_string(handle, "video-sync", "audio")
        mpv_set_option_string(handle, "interpolation", "no")
        // 每块多读一点，跨城/跨境取流时少绕几圈
        mpv_set_option_string(handle, "stream-buffer-size", "2MiB")

        // 一份清单里挂好几档时，别再让内核自己挑。
        // 它默认取「清单里排第一的那条」，而 115 的清单第一条常常是标清/高清——
        // 片名写着 2160p、画面却是 720/1080，就是这么来的。
        // 写死取最高码率：同一份清单里的 4K 那一档才会真被用上。
        mpv_set_option_string(handle, "hls-bitrate", "max")

        // 网络：分片断了立刻重连，别原地干等
        mpv_set_option_string(handle, "network-timeout", "30")
        mpv_set_option_string(handle, "cache-pause-wait", "2")
        mpv_set_option_string(handle, "stream-lavf-o",
                              "reconnect=1,reconnect_streamed=1,reconnect_delay_max=4")

        // 分片 CDN 认 Referer。注意：mpv 用逗号切分多个请求头，
        // UA 里带逗号（(KHTML, like Gecko)）会把头切坏，所以用无逗号 UA。
        // 已经拿到这条流的专用请求头（片源站要登录态）就用它，否则用默认
        if let pendingHeaders, !pendingHeaders.isEmpty {
            mpv_set_option_string(handle, "http-header-fields", pendingHeaders)
        } else {
            mpv_set_option_string(handle, "http-header-fields",
                                  "User-Agent: \(PlaybackTuning.noCommaUA)")
        }

        // 字幕：优先中文，字体用打包进来的中文字体
        mpv_set_option_string(handle, "subs-match-os-language", "yes")
        // 没有中文字幕轨时宁可不显示，也不要自动退到英文字幕轨上去。
        // 我们自己挂的中文轨是显式 select 的，不受这条影响。
        mpv_set_option_string(handle, "subs-fallback", "no")
        // 只认中文字幕轨：片子自带的英文字幕轨不再自动选中。
        // 以前这里带了 eng，115 原档大多内嵌英文轨，一开播字幕就是英文，
        // 看着像「客户端字幕全是英文」——其实是 mpv 自己挑的内嵌轨。
        mpv_set_option_string(handle, "slang", "zh-Hans,zh-Hant,zh,chi,chs,cht")
        mpv_set_option_string(handle, "sub-auto", "no")
        if let fontsDir = Bundle.main.path(forResource: "fonts", ofType: nil) {
            mpv_set_option_string(handle, "sub-fonts-dir", fontsDir)
        }
        mpv_set_option_string(handle, "sub-font", "Noto Sans CJK SC")
        // 字号由设置 → 播放内核那档决定（默认 42）
        mpv_set_option_string(handle, "sub-font-size", "\(KernelSettings.subFontSize)")
        mpv_set_option_string(handle, "sub-border-size", "2.4")
        mpv_set_option_string(handle, "sub-shadow-offset", "0")
        // 离底边的距离（scaled px）：原来 28 在 12.9 寸上等于又多抬了一截，
        // 收到 10，让「位置」那一档说了算。
        mpv_set_option_string(handle, "sub-margin-y", "10")
        // ASS/SSA 字幕以前按文件里自带的 MarginV 摆，sub-pos 对它完全没用——
        // 同一部片，SRT 在底下、ASS 却吊在半中腰，就是这个原因。
        // 打开这条以后两类字幕都听 sub-pos，位置只有一个来源。
        mpv_set_option_string(handle, "sub-ass-force-margins", "yes")
        mpv_set_option_string(handle, "sub-pos", "\(KernelSettings.subPos)")

        // 画质
        mpv_set_option_string(handle, "video-rotate", "no")
        // 渲染开销：A10X 上 4K→2732×2048 的缩放是掉帧的头号来源。
        // 默认「自动」：先按最省的 bilinear 起步，播起来拿到真实分辨率后再调一次，
        // 4K/2K 原档继续 bilinear（缩小最省），1080p 及以下换 bicubic（要放大，bilinear 会糊）。
        // 设置 → 播放内核里指定了具体算法（bilinear / bicubic / lanczos）就直接用它，不再自动切。
        let scalerChoice = KernelSettings.scaler
        let startScaler = scalerChoice == .auto ? "bilinear" : scalerChoice.rawValue
        mpv_set_option_string(handle, "scale", startScaler)
        mpv_set_option_string(handle, "cscale", startScaler)
        mpv_set_option_string(handle, "tscale", "oversample")
        mpv_set_option_string(handle, "scale-antiring", "0")
        mpv_set_option_string(handle, "cscale-antiring", "0")
        mpv_set_option_string(handle, "linear-downscaling", "no")
        mpv_set_option_string(handle, "correct-downscaling", "no")
        mpv_set_option_string(handle, "sigmoid-upscaling", "no")
        mpv_set_option_string(handle, "deband", "no")
        mpv_set_option_string(handle, "dither-depth", "no")
        mpv_set_option_string(handle, "temporal-dither", "no")
        // 4K10bit 硬解出来的帧是 10bit，gpu-next 默认会走 fbo 高精度链；
        // 关掉后直接按 8bit 送显示，A10X 的显存带宽省一大截
        mpv_set_option_string(handle, "fbo-format", "rgb8")

        // 输出目标：把 layer 指针交给 mpv
        var wid = Int64(bitPattern: UInt64(UInt(bitPattern: Unmanaged.passUnretained(metalLayer).toOpaque())))
        mpv_set_option(handle, "wid", MPV_FORMAT_INT64, &wid)

        let status = mpv_initialize(handle)
        if status < 0 {
            // 先自己救一次：默认那套（gpu-next + 硬解）起不来时，直接换最保守的
            // 「老渲染后端 + 软解」再建一个。以前这里只是把错误摆到界面上，
            // 用户得自己找到「换解码」那颗按钮点一下才继续 —— 很多人到这一步就退出了。
            if pendingMode != .plainGPU {
                appendLog("初始化失败（\(pendingMode.title)，返回 \(status)），自动换渲染后端再试一次")
                NVTrace.mark("kernel-retry-plain", "返回 \(status)")
                pendingMode = .plainGPU
                didSetup = false
                mpv = nil
                mpv_terminate_destroy(handle)
                setupMPV()
                return
            }
            setupFailure = "mpv_initialize 返回 \(status)（渲染后端 \(pendingMode.title) 没起来）"
            appendLog("初始化失败：\(setupFailure)")
            pushFailed("播放内核没起来：初始化返回 \(status)，点「换解码」再试一次")
            return
        }

        mpv_observe_property(handle, 1, "time-pos", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 2, "duration", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 3, "pause", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, 4, "paused-for-cache", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, 5, "eof-reached", MPV_FORMAT_FLAG)
        // 字幕层开关也要看得见：屏幕上「一个字都没有」的时候，
        // 到底是这段没对白，还是被哪条路径把字幕关掉了，面板得能直接读出来。
        mpv_observe_property(handle, 6, "sub-visibility", MPV_FORMAT_FLAG)

        // 开了日志才能看到「黑屏到底是什么原因」（解码失败 / 分片 403 / 渲染后端没起来）
        // 级别只到 warn：4K 播起来 info 级每秒能吐几十行，光打日志就够拖掉几帧
        mpv_request_log_messages(handle, "warn")

        mpv_set_wakeup_callback(handle, { ctx in
            guard let ctx else { return }
            let client = Unmanaged<MPVPlayerController>.fromOpaque(ctx).takeUnretainedValue()
            client.readEvents()
        }, Unmanaged.passUnretained(self).toOpaque())

        setVolume(100)
        setSpeed(speed)

        if let pendingHeaders, !pendingHeaders.isEmpty {
            applyHeaders(pendingHeaders)
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        startIfReady()
    }

    // MARK: - 播放入口

    func prepare(url: URL, startAt: Double, headers: String? = nil, mode: DecodeMode = .hardware) {
        pendingURL = url
        pendingStart = startAt
        pendingHeaders = headers
        pendingMode = mode
        if didSetup, let headers, !headers.isEmpty {
            applyHeaders(headers)
        }
    }

    /// 115 / 片源站这类源要带 Cookie / Referer 才能拉清单和分片
    private func applyHeaders(_ headers: String) {
        guard let mpv else { return }
        // 先试选项（部分版本只认初始化前设的值），再用 set 命令补一刀（运行时才能生效）
        mpv_set_option_string(mpv, "http-header-fields", headers)
        command("set", args: ["http-header-fields", headers])
    }

    func startIfReady() {
        guard didSetup, !didLoad, let url = pendingURL else { return }
        // 开播前再确认一次请求头，确保清单和分片请求都带着登录态
        if let h = pendingHeaders, !h.isEmpty { applyHeaders(h) }
        didLoad = true
        let start = pendingStart
        // 外站源（片源站 / 全网站那几家 CDN）不走内核的 TLS：
        // 内核那条栈跟它们握手就断，日志是
        //   `tls: Error decoding the received TLS packet` → `Empty segment`
        // 画面永远 0x0。改由系统网络栈取（同一份 UA / 来源页），内核只跟本机说 http。
        // 端口起不来 / 这条不值得中转 → 原样直连，跟以前一样。
        guard HLSRelay.relayable(url) else {
            loadFile(url, startAt: start)
            return
        }
        let headers = StreamProbe.headers(fromMpvField: pendingHeaders)
        Task { [weak self] in
            guard let self else { return }
            HLSRelay.shared.resetUpstreamState()
            let local = await HLSRelay.shared.kernelURL(for: url, headers: headers)
            // 先替内核把清单真取一遍：线路上首包要十几秒的时候，这一步把 DNS/TCP/TLS
            // 全热好，内核一开播就有数据，不会被「8 秒没画面」的自救当成卡死重载。
            // 取不到也照样播，只把结果记进日志。
            var warmNote = ""
            if local != nil {
                warmNote = await HLSRelay.shared.warmUpstream(url, headers: headers)
            }
            await MainActor.run {
                // 等的这一下用户可能已经换片 / 退出：这条过期就别往上盖
                guard self.pendingURL == url else { return }
                if !warmNote.isEmpty { self.appendLog("取流预热：\(warmNote)") }
                self.loadFile(local ?? url, startAt: start)
            }
        }
    }

    private func loadFile(_ url: URL, startAt: Double) {
        loadedURL = url
        // ⚠️ 千万别把 start 塞进 loadfile 的第三个参数（选项表）。
        // 带小数的值在部分内核版本上会被当成整数去解，整条命令直接拒收：
        //   The loadfile option must be an integer: start=7.9
        //   Command loadfile: argument index can't be parsed
        // 命令被拒 = 文件压根没载入 = 画面 0x0、进度 0.0/0.0，看着特别像「片源坏了」。
        // 现在：先干净地 loadfile，等内核报 file-loaded 再用 seek 落到续播点。
        pendingSeekAfterLoad = startAt > 1 ? startAt : nil
        // 换片：上一部量出来的黑边不能留着，不然新片会被裁错地方
        bakedCrop = nil
        fillProbing = false
        fillAttempts = 0
        fillKnownFullFrame = false
        fillNextProbeAt = 0
        fillNativeW = 0
        fillNativeH = 0
        // 画质增强不在起播前挂：先让画面出来，出来的那一帧确认没问题了再挂。
        // v272 就是起播前半路把滤镜链塞进去，链一崩整片就没画面。
        enhanceApplied = false
        enhancePending = false
        pictureSeen = false
        loadStartedAt = Date().timeIntervalSince1970
        rescueStage = 0
        if cropDetectRunning { stopCropDetect() }
        composeVideoFilters()
        applyFillGeometry()
        let rc = command("loadfile", args: [url.absoluteString, "replace"])
        if rc < 0 {
            // 加固：万一这一版内核连 flags 都不吃，剥到最裸的「url 一个参数」再试一次。
            // 宁可少一个 replace 标记，也不能因为格式问题整片载不进来。
            pendingSeekAfterLoad = startAt > 1 ? startAt : nil
            appendLog("载入被拒，去掉附加参数再试一次")
            command("loadfile", args: [url.absoluteString])
        }
        setPaused(false)
    }

    /// 自救用：保留当前位置重新载入同一个地址（换解码/撤滤镜之后要用）
    private func reloadKeepingPosition() {
        guard let url = loadedURL ?? pendingURL else { return }
        let pos = getDouble("time-pos")
        pendingSeekAfterLoad = pos.isFinite && pos > 1 ? pos : nil
        pictureSeen = false
        loadStartedAt = Date().timeIntervalSince1970
        command("loadfile", args: [url.absoluteString, "replace"])
        setPaused(false)
    }

    func setSubtitleCandidates(_ paths: [String]) {
        subtitleCandidates = paths
    }

    /// 打开 / 关掉「内嵌字幕轨逐句截获」（精译用）。
    /// 关掉时把上次的文本清掉，下次再开不会因为「这句跟上次一样」被误判成重复
    func setEmbeddedSubCapture(_ on: Bool) {
        captureEmbeddedSub = on
        lastCapturedSubText = ""
    }

    // MARK: - 控制

    func togglePause() {
        setPaused(!state.paused)
    }

    func setPaused(_ paused: Bool) {
        setFlagProperty("pause", paused)
        state.paused = paused
        emit()
    }

    func seek(to seconds: Double) {
        guard seconds.isFinite else { return }
        let clamped = max(0, min(seconds, state.duration > 0 ? state.duration : seconds))
        markSeeking(clamped)
        command("seek", args: [String(format: "%.3f", clamped), "absolute"])
    }

    func skip(_ delta: Double) {
        guard delta.isFinite else { return }
        let base = state.seeking ? state.seekTarget : state.time
        markSeeking(max(0, base + delta))
        command("seek", args: [String(format: "%.1f", delta), "relative"])
    }

    /// 松手那一刻就把状态摆出来：进度条停在你拖到的位置、上面那行写「正在跳到 12:34」。
    /// 以前不给这个反馈，内陆找位置要两三秒，看着就像「按住没反应 / 拖不动」。
    private func markSeeking(_ target: Double) {
        state.seeking = true
        state.seekTarget = target
        state.ended = false
        seekStartedAt = Date()
        seekLastPos = -1
        emit()
    }

    /// 跳转真正落地了没有：位置到了就收掉进度提示；卡太久也别一直挂着
    /// （有的流跳到一半失败，提示挂在那儿比不显示更糟）
    private func settleSeek(_ position: Double, buffering: Bool) {
        guard state.seeking else { return }
        let far = abs(position - state.seekTarget)
        // 秒跳到关键帧上会差几秒，这时候位置会开始往前走，一样算落地
        let moving = seekLastPos >= 0 && abs(position - seekLastPos) > 0.2
        seekLastPos = position
        let stuck = Date().timeIntervalSince(seekStartedAt) > 10
        if (!buffering && (far < 4 || moving)) || stuck {
            state.seeking = false
            state.time = position > 0 ? position : state.time
            emit()
        }
    }

    func setSpeed(_ value: Double) {
        speed = value
        setDoubleProperty("speed", value)
    }

    func setVolume(_ value: Double) {
        setDoubleProperty("volume", max(0, min(100, value)))
    }

    /// 加载外部字幕文件
    /// - Parameter replace: true = 先把之前挂的外部字幕轨摘掉再挂。
    ///   「英文字幕垫底 → 中文到了替换」会调用两次，不摘的话字幕菜单里会堆一串。
    func addSubtitle(path: String, replace: Bool = false) {
        guard FileManager.default.fileExists(atPath: path) else { return }
        if replace {
            // 只摘当前选中的那条（正常就是上一版外部字幕）；
            // 选中的是内嵌轨时这条会失败，无副作用
            command("sub-remove", args: [])
        }
        command("sub-add", args: [path, "select"])
    }

    /// 把片内第 id 条字幕轨整条导成字幕文件。
    ///
    /// 原厂做好的英文字幕轨本身就带整片对白和
    /// 原生时间轴，导出来就能整片一起翻，比顺着播放头一句句听快得多、也准得多。
    /// 内核不支持这个命令（老版本）时返回 false，上层会退回字幕站那条路。
    @discardableResult
    func exportSubtitle(id: Int, to path: String) -> Bool {
        guard mpv != nil, id > 0 else { return false }
        try? FileManager.default.removeItem(atPath: path)
        let rc = command("sub-extract", args: ["\(id)", path])
        guard rc >= 0 else { return false }
        return FileManager.default.fileExists(atPath: path)
    }

    /// 抓当前这一帧，存成 jpg。
    ///
    /// 用来认画面上烧着的厂牌水印（MILFY.COM / BRAZZERS.COM 这种）：
    /// 文件名靠不住的时候（115 里常常是中文名），画面本身是最后一道能用的证据。
    /// 命令是排进渲染队列的，文件要等下一帧才落盘，所以最多等 2 秒。
    ///
    /// 注意：会阻塞调用线程最多 2 秒，只许在后台队列里调。
    @discardableResult
    func snapshot(to path: String) -> Bool {
        guard mpv != nil else { return false }
        try? FileManager.default.removeItem(atPath: path)
        setStringProperty("screenshot-format", "jpg")
        let rc = command("screenshot-to-file", args: [path, "video"])
        guard rc >= 0 else { return false }
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline {
            if let attrs = try? FileManager.default.attributesOfItem(atPath: path),
               let size = (attrs[.size] as? NSNumber)?.intValue, size > 1024 {
                return true
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return FileManager.default.fileExists(atPath: path)
    }

    /// 把已经挂上去的外挂字幕撤掉，回到片子里自带的那条中文轨。    /// 用在「先按老规矩挂了一条外挂，结果发现这片自带中文字幕」这种情况。
    func removeExternalSubtitle() {
        command("sub-remove", args: [])
        if let id = embeddedChineseTrackID {
            setStringProperty("sid", "\(id)")
        } else {
            command("set", args: ["sid", "no"])
        }
    }

    /// 彻底停掉当前这条流：断连、不缓存、不占带宽。
    ///
    /// 只有一个用途：把画面交给网页播放器（115 浏览器播 / missav 站内播）时，
    /// 原生内核必须先真的停下来。以前只是把网页叠在上面，内核还在底下接着拉流，
    /// 同一部片两条线路同时在跑——带宽双份、声音还可能叠着，看着就是「两边抢」。
    func stopPlayback() {
        guard mpv != nil else { return }
        command("stop", args: [])
        setPaused(true)
        state.time = 0
        state.duration = 0
        state.buffering = false
        state.seeking = false
        state.ended = false
        state.failed = nil
        state.embeddedChineseSub = false
        emit()
        appendLog("内核已停机：画面交给网页播放器，同一时刻只走一条线路")
    }

    func shutdown() {
        guard !shuttingDown else { return }
        shuttingDown = true
        tickTimer?.invalidate()
        tickTimer = nil
        eventQueue.async { [weak self] in
            guard let self, let handle = self.mpv else { return }
            self.mpv = nil
            mpv_terminate_destroy(handle)
        }
    }

    // MARK: - mpv 底层

    @discardableResult
    private func command(_ name: String, args: [String?] = []) -> Int32 {
        guard let mpv else { return -1 }
        var list = args
        list.insert(name, at: 0)
        list.append(nil)

        var cArgs: [UnsafePointer<CChar>?] = list.map { item in
            guard let s = item, let dup = strdup(s) else { return nil }
            return UnsafePointer(dup)
        }
        defer {
            for ptr in cArgs {
                if let ptr { free(UnsafeMutablePointer(mutating: ptr)) }
            }
        }
        var pointer = cArgs
        let rc = mpv_command(mpv, &pointer)
        // 命令被拒以前是静默的：内核只回一句含糊的日志，界面上就是「一帧不出」。
        // 现在把失败连同原始参数一起记进诊断，下次一眼就能看到是哪条命令、错在哪。
        if rc < 0 {
            let why = mpv_error_string(rc).map { String(cString: $0) } ?? "未知错误"
            let shown = ([name] + args.compactMap { $0 }).joined(separator: " ")
            appendLog("命令被拒：\(shown) —— \(why)")
        }
        return rc
    }

    private func setFlagProperty(_ name: String, _ value: Bool) {
        guard let mpv else { return }
        var data: Int32 = value ? 1 : 0
        mpv_set_property(mpv, name, MPV_FORMAT_FLAG, &data)
    }

    private func setDoubleProperty(_ name: String, _ value: Double) {
        guard let mpv else { return }
        var data = value
        mpv_set_property(mpv, name, MPV_FORMAT_DOUBLE, &data)
    }

    private func setStringProperty(_ name: String, _ value: String) {
        guard let mpv else { return }
        _ = mpv_set_property_string(mpv, name, value)
    }

    /// 跟上面一样，但把内核认不认这个属性/这个值回给调用方（滤镜链要靠它决定走哪条路）
    @discardableResult
    private func setStringPropertyOK(_ name: String, _ value: String) -> Bool {
        guard let mpv else { return false }
        return mpv_set_property_string(mpv, name, value) >= 0
    }

    /// 按实际分辨率挑缩放算法：
    /// · 4K / 2K 原档 → bilinear（大幅缩小，最省，画质损失看不出来）
    /// · 1080p 及以下 → bicubic（要放大到 2K 屏，bilinear 会糊）
    /// 只在第一次拿到画面尺寸、以及换片时改一次，不在每帧里来回切。
    /// 设置里手动指定了算法（bilinear / bicubic / lanczos）就不再做这个自动判断，
    /// 用户选什么就是什么——选了 lanczos 就是明知道费性能也要锐。
    private var scalerApplied = ""
    private func applyScalerIfNeeded(width: Int) {
        guard width > 0 else { return }
        let manual = KernelSettings.scaler
        let want = manual == .auto ? (width >= 1800 ? "bilinear" : "bicubic") : manual.rawValue
        guard want != scalerApplied else { return }
        scalerApplied = want
        setStringProperty("scale", want)
        setStringProperty("cscale", want)
    }

    private func getDouble(_ name: String) -> Double {
        guard let mpv else { return 0 }
        var data = Double()
        mpv_get_property(mpv, name, MPV_FORMAT_DOUBLE, &data)
        return data
    }

    private func getInt(_ name: String) -> Int64 {
        guard let mpv else { return 0 }
        var data: Int64 = 0
        mpv_get_property(mpv, name, MPV_FORMAT_INT64, &data)
        return data
    }

    private func getString(_ name: String) -> String {
        guard let mpv else { return "" }
        guard let raw = mpv_get_property_string(mpv, name) else { return "" }
        defer { mpv_free(raw) }
        return String(cString: raw)
    }

    // MARK: - 诊断

    private func appendLog(_ line: String) {
        let clean = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let low = clean.lowercased()
        let forbidden = low.contains("403")
            && (low.contains("forbidden") || low.contains("error") || low.contains("segment") || low.contains("http"))
        logLock.lock()
        logs.append(clean)
        if logs.count > 40 { logs.removeFirst(logs.count - 40) }
        if forbidden { forbiddenCount += 1 }
        logLock.unlock()
        // 滤镜初始化失败往往只在日志里吭一声，屏幕上就是一片黑。
        // 看到这类报错立刻把增强撤掉，画面优先。
        if (low.contains("filter") || low.contains("lavfi")),
           (low.contains("error") || low.contains("fail") || low.contains("cannot")
            || low.contains("not supported") || low.contains("unsupported")) {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if self.enhanceApplied {
                    self.killEnhanceAfterFilterError(clean)
                }
            }
        }
    }

    /// 内核报滤镜错误 → 立刻关掉画质增强，退回原画（并记住这台机器上别再用）
    private func killEnhanceAfterFilterError(_ line: String) {
        guard enhanceApplied else { return }
        enhanceLevel = 0
        enhancePending = false
        enhanceApplied = false
        KernelSettings.enhanceLevel = 0
        restoreHWDecIfNeeded()
        composeVideoFilters()
        logLock.lock()
        logs.append("画质增强：内核报滤镜错误，已自动关掉退回原画（\(line.prefix(50))）")
        logLock.unlock()
    }

    /// 最近几条内核日志。
    /// 播不动的时候屏幕上只有一句「这条流打不开」，这里把内核自己说的话掏出来，
    /// 失败卡片的「检测详情」照着写：到底是分片 403、格式不认识，还是解不出来。
    func recentLogs(_ n: Int = 10) -> [String] {
        logLock.lock()
        defer { logLock.unlock() }
        return Array(logs.suffix(n))
    }

    /// 取走这段时间内核报的分片 403 次数（取完清零）。
    /// 只要出现就说明手上这条清单的签名不新鲜了，前几段能放、后面整片 403。
    func takeForbiddenCount() -> Int {
        logLock.lock()
        defer { logLock.unlock() }
        let n = forbiddenCount
        forbiddenCount = 0
        return n
    }

    /// 给界面看的现场：解码方式、有没有解出画面、内核最后几行说了什么
    func diagnostics() -> String {
        var out: [String] = []
        if !setupFailure.isEmpty { out.append("启动失败：\(setupFailure)") }
        out.append("解码方式：\(pendingMode.title)")
        out.append("硬解实际：\(hwdecCurrent.isEmpty ? "—" : hwdecCurrent)")
        out.append("画面尺寸：\(state.videoWidth)x\(state.videoHeight)")
        out.append("进度：\(String(format: "%.1f", state.time)) / \(String(format: "%.1f", state.duration))")
        out.append("缓冲等待：\(state.buffering ? "是" : "否")")
        // 掉帧这一行是这版新加的：以后说「卡」，看这两个数就知道卡在哪一层
        var dropLine = "掉帧：显示 \(state.dropFrames) · 解码 \(state.decoderDropFrames)"
        if state.vfFps > 0 {
            dropLine += String(format: " · 解出 %.1f 帧/秒", state.vfFps)
        }
        if state.displayFps > 0 {
            dropLine += String(format: " · 屏幕 %.0f Hz", state.displayFps)
        }
        out.append(dropLine)
        if let u = loadedURL ?? pendingURL {
            if u.host == "127.0.0.1" {
                let src = pendingURL?.host ?? "?"
                if src.hasSuffix("115.com") || src.contains("115.") {
                    out.append("地址：本机中转 127.0.0.1:\(u.port ?? 0)（115 那头看到的是同一个人）")
                } else {
                    out.append("取流：本机中转（原站 \(src)）—— 内核只跟本机说话，TLS 由系统网络栈代取")
                }
            } else {
                out.append("地址：外部直连 \(u.host ?? "?")\(u.path.isEmpty ? "" : "…" + String(u.path.suffix(28)))")
                let up = u.absoluteString.lowercased()
                if up.contains("115.") {
                    out.append("注意：内核拿到的是 115 裸地址 —— 内核带不了签名那份 UA，分片必然 Empty segment")
                }
            }
            if let q = u.query, !q.isEmpty {
                out.append("参数：\(String(q.prefix(40)))")
            }
        }
        out.append("")
        out.append("内核日志：")
        logLock.lock()
        let tail = Array(logs.suffix(14))
        logLock.unlock()
        if tail.isEmpty {
            out.append("（内核还没输出日志）")
        } else {
            out.append(contentsOf: tail)
        }
        return out.joined(separator: "\n")
    }

    // MARK: - 状态更新

    private func startTicker() {
        tickTimer?.invalidate()
        tickTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            guard let self, self.mpv != nil else { return }
            let t = self.getDouble("time-pos")
            let d = self.getDouble("duration")
            var changed = false
            if t.isFinite, t >= 0, abs(t - self.state.time) > 0.15 {
                self.state.time = t
                changed = true
            }
            if d.isFinite, d > 0, abs(d - self.state.duration) > 0.5 {
                self.state.duration = d
                changed = true
            }
            // 有没有真的解出画面：宽度一直是 0 就说明内核压根没拿到视频帧
            var w = Int(self.getInt("width"))
            var h = Int(self.getInt("height"))
            if w <= 0 { w = Int(self.getInt("dwidth")) }
            if h <= 0 { h = Int(self.getInt("dheight")) }
            if w != self.state.videoWidth || h != self.state.videoHeight {
                self.state.videoWidth = w
                self.state.videoHeight = h
                changed = true
            }
            // 拿到真实尺寸后按分辨率定一次缩放算法（4K 省算力，1080p 保锐度）
            self.applyScalerIfNeeded(width: w)
            // 画面真出来了没有
            if w > 0, h > 0 {
                if !self.pictureSeen {
                    self.pictureSeen = true
                    self.rescueStage = 0
                    // 真出画面了：把「这台机器老黑屏」的账抹平，别再背着最保守那档
                    KernelSettings.clearBlackScreenRecord()
                    // 首帧留痕：下次异常退出时，从「建内核完成」到「真有画面」
                    // 中间卡没卡、卡多久，一眼能分开
                    NVTrace.mark("first-frame", "\(w)x\(h)")
                    // 真出画面了：起播这一关过了，下一部不用再背「省内存起步」这份保守
                    PlayGuard.arm(false)
                    PlayGuard.armSafe(false)
                    PlayGuard.leavePlayer()
                    // 画质增强已下线：画面出来之后不再补挂任何滤镜
                }
            } else if self.loadStartedAt > 0 {
                // 无画面自救：v272 那种「所有片都有声没画」的兜底。
                // 不等用户来问，自己先撤滤镜、再退软解，两次都记进诊断。
                //
                // ⚠️ v287：走本机中转的片，上游一个字节都还没交出来时，绝对不许重载。
                // 重载 = 内核重新连中转、中转重新连上游，已经握了半天的那条 TLS 全白干；
                // 线路慢的时候会变成「8 秒重载一次」的死循环，永远出不来画面
                //（上一版诊断里那句「8 秒没有画面：先撤掉所有滤镜重新载入」就是这个坑）。
                let waited = Date().timeIntervalSince1970 - self.loadStartedAt
                let relayWaiting = self.loadedURL?.host == "127.0.0.1" && HLSRelay.shared.upstreamStillWaiting
                let firstStop: TimeInterval = relayWaiting ? 60 : 8
                if self.rescueStage == 0, waited > firstStop {
                    self.rescueStage = 1
                    if relayWaiting {
                        self.appendLog("\(Int(firstStop)) 秒还没从上游拿到一个字节：这条线路不通，重连一次")
                    } else {
                        self.appendLog("8 秒没有画面：先撤掉所有滤镜重新载入")
                    }
                    self.enhanceLevel = 0
                    self.enhancePending = false
                    self.enhanceApplied = false
                    self.cropDetectRunning = false
                    _ = self.applyFilterChain("", expect: "")
                    self.reloadKeepingPosition()
                } else if self.rescueStage == 1, waited > firstStop + 10 {
                    self.rescueStage = 2
                    self.appendLog("撤掉滤镜还是没画面：切软件解码再试")
                    self.setStringProperty("hwdec", "no")
                    self.reloadKeepingPosition()
                } else if self.rescueStage == 2, waited > firstStop + 22 {
                    self.rescueStage = 3
                    self.appendLog("软解也没画面：多半是分片被挡或格式解不出来，点「诊断」看详情")
                }
            }
            // 铺满开着、这部还没量过黑边：隔一会儿量一轮。
            // v270：以前量三次量不到就永久放弃，片头黑场一来必然废；
            // 现在一直重试（每轮两条路都走一遍），直到量到或者明确没有内嵌黑边为止
            if self.bakedCrop == nil { self.fillNativeW = w; self.fillNativeH = h }
            // ⚠️ v274 起这里不再有任何自动探测。
            // 老版本在这每隔 1.5 秒截一次图、还顺手挂 cropdetect，最多截 24 次：
            // 截图要阻塞调用线程（放在主线程 = 整个界面顿住），cropdetect 又是 CPU 滤镜。
            // 「点一键满屏就卡」主要就是这段造成的。现在改成：用户按下按钮那一瞬间，
            // 在后台队列截一次量一量（见 measureBarsOnce），量到就裁，量不到就问用户。
            // 播放过程中一律不测量、不截图、不挂 CPU 滤镜。
            if self.hwdecCurrent.isEmpty {
                let hw = self.getString("hwdec-current")
                if !hw.isEmpty { self.hwdecCurrent = hw }
            }
            // 掉帧实况：显示层丢了几帧、解码层丢了几帧、实际解出多少帧/秒。
            // 以前只能靠「看着卡不卡」猜，现在数字摆在那儿，是解码跟不上还是渲染跟不上一眼就分得清
            let df = Int(self.getInt("frame-drop-count"))
            let ddf = Int(self.getInt("decoder-frame-drop-count"))
            if df != self.state.dropFrames || ddf != self.state.decoderDropFrames {
                self.state.dropFrames = df
                self.state.decoderDropFrames = ddf
                changed = true
            }
            let vf = self.getDouble("estimated-vf-fps")
            if vf.isFinite, vf > 0, abs(vf - self.state.vfFps) > 0.5 {
                self.state.vfFps = vf
                changed = true
            }
            let dp = self.getDouble("display-fps")
            if dp.isFinite, dp > 0, abs(dp - self.state.displayFps) > 0.5 {
                self.state.displayFps = dp
                changed = true
            }
            // 已经下载到哪儿了 + 缓冲百分比：界面拿它画浅色进度和「正在缓冲 62%」
            let cacheEnd = self.getDouble("demuxer-cache-time")
            if cacheEnd.isFinite, cacheEnd > 0, abs(cacheEnd - self.state.cachedEnd) > 1 {
                self.state.cachedEnd = cacheEnd
                changed = true
            }
            let bp = Int(self.getInt("cache-buffering-state"))
            let pct = max(0, min(100, bp))
            if pct != self.state.bufferPercent, !t.isNaN {
                self.state.bufferPercent = pct
                changed = true
            }
            if self.state.seeking {
                self.settleSeek(t, buffering: self.state.buffering)
            }
            // 内嵌英文字幕轨：读到一句新的话就交给精译。
            // 用 sub-text（纯文本）而不是 sub-text-ass：后者带一堆排版标记，
            // 拿去翻译只会把 {\an8} 这种东西也塞进译文里
            if self.captureEmbeddedSub {
                let line = self.getString("sub-text")
                if !line.isEmpty, line != self.lastCapturedSubText {
                    self.lastCapturedSubText = line
                    let at = self.state.time > 0 ? self.state.time : t
                    self.onEmbeddedSubText?(line, at)
                }
            }
            if changed { self.emit() }
        }
    }

    private func emit() {
        let snapshot = state
        if Thread.isMainThread {
            onState?(snapshot)
        } else {
            DispatchQueue.main.async { [weak self] in self?.onState?(snapshot) }
        }
    }

    private func pushFailed(_ message: String) {
        // 建内核现在跑在后台线程上，失败时这几行状态必须回主线程改
        let apply = { [weak self] in
            guard let self else { return }
            self.state.failed = message
            self.state.paused = true
            self.emit()
        }
        if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
    }

    // MARK: - 事件

    private func readEvents() {
        eventQueue.async { [weak self] in
            guard let self else { return }
            while let handle = self.mpv {
                guard let event = mpv_wait_event(handle, 0) else { break }
                if event.pointee.event_id == MPV_EVENT_NONE { break }

                switch event.pointee.event_id {
                case MPV_EVENT_PROPERTY_CHANGE:
                    self.handlePropertyChange(event)

                case MPV_EVENT_FILE_LOADED:
                    self.handleFileLoaded()

                case MPV_EVENT_END_FILE:
                    if let data = event.pointee.data {
                        let end = data.assumingMemoryBound(to: mpv_event_end_file.self).pointee
                        if end.error == 0 {
                            self.state.ended = true
                            self.state.paused = true
                            self.emit()
                        } else if end.error != 0 {
                            let desc = mpv_error_string(end.error).map { String(cString: $0) } ?? "未知错误"
                            let low = desc.lowercased()
                            let human: String
                            if low.contains("format") || low.contains("格式") {
                                human = "这条流打不开（地址失效或被挡了）"
                            } else if low.contains("not found") || low.contains("no such") {
                                human = "片源找不到了"
                            } else if low.contains("timed out") || low.contains("timeout") {
                                human = "连片源超时了"
                            } else if low.contains("protocol") || low.contains("whitelist") {
                                human = "播放内核不允许拉这条流"
                            } else {
                                human = "这条流打不开，换一条再试"
                            }
                            self.pushFailed(human)
                        }
                    }

                case MPV_EVENT_SHUTDOWN:
                    return

                case MPV_EVENT_LOG_MESSAGE:
                    if let data = event.pointee.data {
                        let m = data.assumingMemoryBound(to: mpv_event_log_message.self).pointee
                        var line = ""
                        if let p = m.prefix {
                            let s = String(cString: p)
                            if !s.isEmpty { line += s + ": " }
                        }
                        if let t = m.text { line += String(cString: t) }
                        self.appendLog(line)
                        // 量黑边时内核会把 cropdetect 的结论打在日志里，这里顺手收下
                        if self.cropDetectRunning { self.handleCropDetectLog(line) }
                    }

                default:
                    break
                }
            }
        }
    }

    private func handlePropertyChange(_ event: UnsafeMutablePointer<mpv_event>?) {
        guard let event, let raw = event.pointee.data else { return }
        let property = raw.assumingMemoryBound(to: mpv_event_property.self).pointee
        guard let namePtr = property.name else { return }
        let name = String(cString: namePtr)

        switch name {
        case "time-pos":
            if let p = property.data?.assumingMemoryBound(to: Double.self) {
                let v = p.pointee
                if v.isFinite, v >= 0 {
                    state.time = v
                    emit()
                }
            }
        case "duration":
            if let p = property.data?.assumingMemoryBound(to: Double.self) {
                let v = p.pointee
                if v.isFinite, v > 0 {
                    state.duration = v
                    emit()
                }
            }
        case "pause":
            if let p = property.data?.assumingMemoryBound(to: Int32.self) {
                state.paused = p.pointee != 0
                emit()
            }
        case "sub-visibility":
            if let p = property.data?.assumingMemoryBound(to: Int32.self) {
                let v = p.pointee != 0
                if v != state.subVisible {
                    state.subVisible = v
                    emit()
                }
            }
        case "paused-for-cache":
            if let p = property.data?.assumingMemoryBound(to: Int32.self) {
                let v = p.pointee != 0
                if v != state.buffering {
                    state.buffering = v
                    emit()
                }
            }
        case "eof-reached":
            if let p = property.data?.assumingMemoryBound(to: Int32.self) {
                let v = p.pointee != 0
                if v != state.ended {
                    state.ended = v
                    emit()
                }
            }
        default:
            break
        }
    }

    private func handleFileLoaded() {
        setSpeed(speed)
        // 续播点在这里落位：文件真载入之后 seek 才有效（放在 loadfile 参数里会被内核拒收）
        if let target = pendingSeekAfterLoad {
            pendingSeekAfterLoad = nil
            let limit = state.duration
            let dest = limit > 1 ? min(target, max(0, limit - 1)) : target
            if dest > 1 {
                command("seek", args: [String(format: "%.3f", dest), "absolute"])
            }
        }
        // 先别急着挂外挂字幕：片子自己带中文轨的，就不该再叠一层。
        // 轨道表一报出来就做决定（下面 probeEmbeddedTracks）。
        state.embeddedChineseSub = false
        state.tracksProbed = false
        embeddedChineseTrackID = nil
        probeEmbeddedTracks(attempt: 0)
        state.paused = false
        state.failed = nil
        emit()
    }

    /// 探片子自带的字幕轨。
    ///
    /// 以前是一开播就把本地/站上那份外挂字幕挂上去，结果片子里本来就有的中文字幕
    /// 和外挂那条一起出来（或外挂那条轴不对，看着像字幕错位）。
    /// 现在的顺序：先等内核报出 track-list →
    /// · 有中文内嵌轨：选中它，一条外挂都不挂；
    /// · 没有：才挂外挂字幕（跟以前一样）。
    private func probeEmbeddedTracks(attempt: Int = 0) {
        guard mpv != nil else { return }
        let raw = getString("track-list")
        var tracks: [[String: Any]] = []
        if let data = raw.data(using: .utf8),
           let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            tracks = arr
        }
        // 网络流刚起播那几百毫秒里轨道表常常还是空的，再等两拍
        if tracks.isEmpty, attempt < 6 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.probeEmbeddedTracks(attempt: attempt + 1)
            }
            return
        }

        var zhID: Int?
        for t in tracks where (t["type"] as? String) == "sub" {
            let external: Bool
            if let b = t["external"] as? Bool {
                external = b
            } else {
                external = ((t["external"] as? NSNumber)?.intValue ?? 0) != 0
            }
            if external { continue }
            guard Self.isChineseSubTrack(t) else { continue }
            zhID = (t["id"] as? NSNumber)?.intValue
            break
        }

        embeddedChineseTrackID = zhID
        state.embeddedChineseSub = (zhID != nil)
        state.tracksProbed = true
        if let id = zhID {
            // 显式选中这条：mpv 的 sub-auto=no 只管外部字幕文件，内嵌轨还是得点名
            setStringProperty("sid", "\(id)")
            appendLog("片子自带中文轨（id \(id)）：不挂外挂字幕")
        }
        // 只有「片子里没有中文轨」或者「用户把这条规则关了」才挂外挂字幕。
        // 但本机已经存着一份中文字幕文件时，它比片子里那条"标着中文"的轨可信得多——
        // 4K 原盘里那条所谓中字，错标 / 空轨 / 图形字幕太常见，选它等于屏幕上一条字都没有。
        // 所以本机有中文字幕就外挂优先，内嵌那条让位。
        let haveLocalChinese = subtitleCandidates.first != nil
        let skipExternal = (zhID != nil) && Defaults.skipExternalWhenEmbedded && !haveLocalChinese
        if !skipExternal, let first = subtitleCandidates.first {
            addSubtitle(path: first)
        }
        emit()
    }

    /// 这条内嵌轨是不是中文
    static func isChineseSubTrack(_ t: [String: Any]) -> Bool {
        let lang = (t["lang"] as? String) ?? ""
        let title = (t["title"] as? String) ?? ""
        return EmbeddedSubProbe.looksChinese(lang: lang, title: title)
    }
}

// MARK: - 进阶控制（音轨 / 画面 / 字幕 / 循环）

extension MPVPlayerController {

    /// 音轨：拿当前音轨号和总数，循环切到下一条
    /// （老接口，保留给「手感式盲切」；本地多音轨片走下面的列表直选）
    func cycleAudio() {
        command("cycle", args: ["aid"])
    }

    // MARK: - 轨道表（音轨 / 字幕轨）

    /// 内核现在认得的全部轨道。内核没起来 / 还没解析出轨道表时返回空数组。
    func trackList() -> [MPVTrackInfo] {
        guard mpv != nil else { return [] }
        guard let data = getString("track-list").data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        return arr.compactMap { t in
            guard let id = (t["id"] as? NSNumber)?.intValue,
                  let kind = t["type"] as? String else { return nil }
            return MPVTrackInfo(
                id: id,
                kind: kind,
                title: (t["title"] as? String) ?? "",
                lang: (t["lang"] as? String) ?? "",
                external: Self.flagValue(t["external"]),
                selected: Self.flagValue(t["selected"]),
                isDefault: Self.flagValue(t["default"])
            )
        }
    }

    /// 选一条音轨。id <= 0 表示关掉声音。
    func selectAudio(_ id: Int) {
        setStringProperty("aid", id > 0 ? "\(id)" : "no")
        appendLog("选中音轨 \(id)")
    }

    /// 选一条字幕轨。id <= 0 表示关字幕。
    func selectSubtitle(_ id: Int) {
        setStringProperty("sid", id > 0 ? "\(id)" : "no")
        appendLog("选中字幕轨 \(id)")
    }

    /// 本机那条中文字幕优先。
    /// 内核报告「片子里自带中文轨」时会把那条选走；可那条常常是错标 / 空的 / 图形字幕，
    /// 屏幕上一个字都没有，而外挂那条明明是可读的文本。这里把外挂重新选回来。
    /// 没有外挂轨就什么都不做，别乱动用户手动挑的轨。
    func preferExternalSubtitle() {
        let subs = trackList().filter { $0.kind == "sub" && $0.external }
        guard let t = subs.max(by: { $0.id < $1.id }) else { return }
        setStringProperty("sid", "\(t.id)")
        appendLog("本机字幕优先：重新选中外挂字幕轨 \(t.id)，片内那条内嵌中字让位")
    }

    // MARK: - 章节

    /// 片子里带的章节表（mkv 常见）。没有章节就返回空。
    func chapterList() -> [MPVChapterInfo] {
        guard mpv != nil else { return [] }
        guard let data = getString("chapter-list").data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        var out: [MPVChapterInfo] = []
        for (i, c) in arr.enumerated() {
            let time = (c["time"] as? NSNumber)?.doubleValue ?? 0
            let title = (c["title"] as? String) ?? ""
            out.append(MPVChapterInfo(id: i, title: title, time: time))
        }
        return out
    }

    /// 跳到第几章（0 起）
    func seekToChapter(_ index: Int) {
        setStringProperty("chapter", "\(max(0, index))")
    }

    private static func flagValue(_ v: Any?) -> Bool {
        if let n = v as? NSNumber { return n.boolValue }
        if let b = v as? Bool { return b }
        return false
    }

    // 画面比例：auto / 16:9 / 4:3 / 2.35:1 / 拉伸
    func setAspect(_ v: String) {
        setPropertyString("video-aspect-override", v)
    }

    /// 旋转角度（0/90/180/270）
    func setRotation(_ deg: Int) {
        setDoubleProperty("video-rotate", Double(deg))
    }

    /// 水平镜像
    func setMirror(_ on: Bool) {
        mirrorOn = on
        composeVideoFilters()
    }

    // 画面调节（mpv 的 video equalizer）
    func setBrightness(_ v: Double) { setDoubleProperty("brightness", v) }
    func setContrast(_ v: Double)   { setDoubleProperty("contrast", v) }
    func setSaturation(_ v: Double) { setDoubleProperty("saturation", v) }
    func setGamma(_ v: Double)      { setDoubleProperty("gamma", v) }
    func setHue(_ v: Double)        { setDoubleProperty("hue", v) }

    /// 填满屏幕（panscan 0–1）
    func setPanscan(_ v: Double) { setDoubleProperty("panscan", v) }

    // MARK: - 全屏铺满（裁黑边）

    // 存储属性已经放在类体里（扩展不能放存储属性），这里只留计算属性与逻辑。

    var fillScreenOn: Bool { fillOn }

    // MARK: - 拉伸填满 / 画质增强

    /// 拉伸填满：开了之后 keepaspect=no，画面按屏幕的宽高硬铺满，四边不留一条黑。
    /// 关掉回到 keepaspect=yes（保持比例，边上有黑边是正常的）。
    func setStretch(_ on: Bool) {
        stretchOn = on
        applyFillGeometry()
        appendLog("拉伸填满：\(on ? "开" : "关")")
    }

    /// 额外放大：等比例（video-zoom 是对数刻度，2^zoom 倍），不变形。
    /// 0 就是原样；拖到 15~25 % 足够把烧在底边的那条黑带挤出屏幕。
    func setExtraZoom(_ pct: Double) {
        extraZoomPct = max(0, min(40, pct))
        applyExtraZoom()
        appendLog("额外放大：\(Int(extraZoomPct))%")
    }

    private func applyExtraZoom() {
        guard mpv != nil else { return }
        let z = fillOn ? log2(1.0 + extraZoomPct / 100.0) : 0
        setDoubleProperty("video-zoom", z)
    }

    /// 画质增强已整体下线（v274）。
    ///
    /// 它靠的是给画面挂锐化 / 降噪滤镜——而滤镜只能吃 CPU 帧：硬解的帧在显卡上，
    /// 挂上滤镜就得每帧拷回内存过一遍，4K 上直接把播放拖成幻灯片。用户明确的取舍
    /// 是「别卡」，那这套就一个都不留。这里保留空壳只为兼容旧调用，做什么都不做。
    func setEnhance(_ level: Int) {
        enhanceLevel = 0
        enhanceApplied = false
        enhancePending = false
    }

    /// 兼容空实现：不再为了滤镜把硬解降级成拷回内存的模式
    private func applyEnhanceHWDecIfNeeded() {}

    /// 兼容空实现：已经没有滤镜要撤，不去重设解码器（重设会重建解码器、画面顿一下）
    private func restoreHWDecIfNeeded() {}

    /// 一键满屏：等比例铺满（+ 已量到的黑边），一次全给。
    /// 界面上那颗按钮就走这里，不再让用户先去设置里翻三个开关。
    ///
    /// 默认走「不变形」那条：先裁黑边，再等比例放大到铺满（panscan=1）。
    /// 放大是整块画面一起放大，宽高比一点没改，人物不会走型；
    /// 只有用户在设置里手动开了「硬拉伸」才会动比例，那条默认是关的。
    func oneKeyFill(stretch: Bool, enhance: Int, done: ((String) -> Void)? = nil) {
        stretchOn = stretch
        if !stretch { _ = setStringPropertyOK("keepaspect", "yes") }
        setFillScreen(true, done: done)
    }

    /// 裁黑边唯一出口：走渲染层的 `video-crop`，**不碰滤镜链**。
    ///
    /// 为什么非它不可：`lavfi crop` / `cropdetect` 都是 CPU 滤镜，硬解的帧还在显卡上，
    /// 挂上滤镜就得每帧把画面拷回内存跑一遍，4K 在 A10X 上直接卡成幻灯片
    /// （v273「一点一键满屏就卡死」真身）。渲染层的裁切只影响最后出图取哪块区域，
    /// 帧根本不用下显卡：设下去立刻生效、可以随时改，也不重建解码器。
    private func applyVideoCrop() {
        guard mpv != nil else { return }
        guard fillOn, let c = bakedCrop else {
            // 空串 = 撤掉裁切，回到整幅画面
            if getString("video-crop") != "" { setStringProperty("video-crop", "") }
            return
        }
        let rect = "\(c.w)x\(c.h)+\(c.x)+\(c.y)"
        if getString("video-crop") == rect { return }
        if !setStringPropertyOK("video-crop", rect) {
            // 内核不认这个属性就别硬撑：清干净退回不裁，绝不偷偷挂 CPU 滤镜
            appendLog("裁剪：内核不认 video-crop，退回不裁（保证不卡）")
            bakedCrop = nil
        } else {
            appendLog("裁剪：video-crop = \(rect)")
        }
    }

    /// panscan / keepaspect 只管「画面怎么铺」，和裁剪分开算：
    /// · 拉伸关（默认）：keepaspect=yes + panscan=1 —— 等比例撑满，人物不走型
    /// · 拉伸开：keepaspect=no —— 四边一条黑都不留，但会走型
    /// 每次都显式设一遍，换片、重建内核之后状态才一致。
    private func applyFillGeometry() {
        guard mpv != nil else { return }
        if fillOn {
            if stretchOn {
                _ = setStringPropertyOK("keepaspect", "no")
                setDoubleProperty("panscan", 0)
            } else {
                _ = setStringPropertyOK("keepaspect", "yes")
                setDoubleProperty("panscan", 1)
            }
        } else {
            _ = setStringPropertyOK("keepaspect", "yes")
            setDoubleProperty("panscan", 0)
        }
        applyExtraZoom()
    }

    /// 一键铺满：先把画面撑满屏幕，再把片子自带的黑边找出来裁掉。
    ///
    /// 为什么要两步：欧美片很多是 2.35:1 塞在 1920×1080 的框里，画面上下自带黑边。
    /// 光设 panscan 只是把「播放器自己加的黑边」吃掉，片子里那条黑边还在，
    /// 看着还是上下两条黑。所以再量一次真实画面范围，按量出来的结果裁。
    ///
    /// v274 重做（v273「一点就卡死、卡到画面没了」）：
    /// · 裁切改走渲染层的 `video-crop`，彻底不用滤镜 —— 卡顿的根就在这里（见 applyVideoCrop）。
    /// · 播放过程中不再有任何自动截图 / 自动重试，按下按钮只改渲染参数，立刻返回。
    /// · 要量黑边就量一次，全程在后台队列里做（见 measureBarsOnce）。
    /// · 量不出来的片子，用手动裁边三根滑杆或按 2.39 / 2.35 / 2.00 / 1.85 手动裁，同样不卡。
    func setFillScreen(_ on: Bool, done: ((String) -> Void)? = nil) {
        fillOn = on
        fillDoneHint = done
        guard mpv != nil else {
            reportFill(on ? "画面出来再点" : "已还原")
            fillDoneHint = nil
            return
        }
        if !on {
            bakedCrop = nil
            fillProbing = false
            fillAttempts = 0
            fillKnownFullFrame = false
            fillNextProbeAt = 0
            autoMeasureTries = 0
            stopCropDetect()
            applyVideoCrop()
            applyFillGeometry()
            reportFill("已还原，黑边回来了")
            fillDoneHint = nil
            return
        }
        // 每次手动点开都从头算
        fillAttempts = 0
        fillKnownFullFrame = false
        fillGaveUpNotified = false
        fillNextProbeAt = 0
        autoMeasureTries = 0
        applyFillGeometry()
        // 已经量到过（或手动裁过）的黑边，直接把裁切套上——这一步就是设个渲染参数
        if bakedCrop != nil { applyVideoCrop() }
        // 拉伸开着的时候每次点都先给一句实在话：屏幕已经是满的了
        if stretchOn {
            reportFill("已满屏（等比例，不变形）")
        }
        // 手动裁边开着：直接按手动的数裁
        if cropTopPct + cropBottomPct + cropLRPct > 0.01 {
            applyCropPct()
            return
        }
        // ⚠️ 一键满屏到此为止：绝不在这一下里截图或挂 cropdetect。
        //
        // v273 及以前，按下按钮会立刻同步截一帧（阻塞到写盘完成，4K 硬解还要先把
        // GPU 帧拷回来），再挂上 CPU 滤镜 cropdetect 连量十几秒。
        // 两样都直接压在播放线程上——用户看到的就是「一用就卡，卡到画面没了」。
        // 现在满屏只改渲染参数（panscan / video-crop），设完立刻返回，一帧都不用等。
        // 片子里自带的那两条黑边，用设置 → 画面比例 → 手动裁边拖一下，同样不卡。
        reportFill("已满屏（等比例，不变形）")
        fillDoneHint = nil
    }

    /// 手动按常见宽银幕比例裁黑边。自动量不出来的片子（暗场多、片头帧、转录片）用这条兜底。
    /// aspect 传 nil = 回到自动量。
    func setManualCrop(_ aspect: Double?, done: ((String) -> Void)? = nil) {
        fillDoneHint = done
        guard mpv != nil else { reportFill("画面还没出来"); return }
        guard let aspect, aspect > 1.01 else {
            bakedCrop = nil
            fillKnownFullFrame = false
            fillAttempts = 0
            fillNextProbeAt = 0
            autoMeasureTries = 0
            applyVideoCrop()
            reportFill("已恢复未裁切")
            return
        }
        let fw = fillNativeW > 0 ? fillNativeW : state.videoWidth
        let fh = fillNativeH > 0 ? fillNativeH : state.videoHeight
        guard fw > 32, fh > 32 else { reportFill("画面还没出来"); return }
        var w = fw
        var h = Int((Double(fw) / aspect).rounded())
        if h > fh {
            h = fh
            w = Int((Double(fh) * aspect).rounded())
        }
        w -= w % 2; h -= h % 2
        guard w > 16, h > 16, w <= fw, h <= fh else { reportFill("这个比例裁不了"); return }
        let x = max(0, (fw - w) / 2)
        let y = max(0, (fh - h) / 2)
        bakedCrop = (w: w, h: h, x: x, y: y)
        fillKnownFullFrame = false
        stopCropDetect()
        applyVideoCrop()
        applyFillGeometry()
        reportFill(String(format: "按 %.2f:1 裁好", aspect))
        appendLog("手动裁边：\(w)×\(h)+\(x)+\(y)")
    }

    /// 手动裁边：按百分比从四边各裁掉一条。自动量不准时（黑边里有台标、计时，
    /// 或者整部片都偏暗）用这条保底，拖到黑边看不见为止就行。
    /// 三个都为 0 = 回到自动量。
    func setCropPct(top: Double, bottom: Double, lr: Double, done: ((String) -> Void)? = nil) {
        cropTopPct = max(0, min(25, top))
        cropBottomPct = max(0, min(25, bottom))
        cropLRPct = max(0, min(25, lr))
        fillDoneHint = done
        fillOn = true
        applyCropPct()
    }

    /// 按当前这三根滑杆真正裁画面
    private func applyCropPct() {
        guard mpv != nil else { return }
        let manual = cropTopPct + cropBottomPct + cropLRPct > 0.01
        guard manual else {
            bakedCrop = nil
            fillKnownFullFrame = false
            fillAttempts = 0
            fillNextProbeAt = 0
            autoMeasureTries = 0
            stopCropDetect()
            applyVideoCrop()
            reportFill("手动裁边归零，已恢复整幅画面")
            return
        }
        let fw = fillNativeW > 0 ? fillNativeW : state.videoWidth
        let fh = fillNativeH > 0 ? fillNativeH : state.videoHeight
        guard fw > 32, fh > 32 else { reportFill("画面还没出来，等它有画面再裁"); return }
        var x = Int((Double(fw) * cropLRPct / 100).rounded())
        var y = Int((Double(fh) * cropTopPct / 100).rounded())
        var w = fw - x * 2
        var h = fh - y - Int((Double(fh) * cropBottomPct / 100).rounded())
        x -= x % 2; y -= y % 2; w -= w % 2; h -= h % 2
        guard w > 32, h > 32 else { reportFill("裁得太狠了，往回拉一点"); return }
        bakedCrop = (w: w, h: h, x: x, y: y)
        fillKnownFullFrame = false
        fillAttempts = 0
        fillNextProbeAt = 0
        stopCropDetect()
        applyVideoCrop()
        applyFillGeometry()
        appendLog("手动裁边：\(w)×\(h)+\(x)+\(y)"
                  + "（上 \(String(format: "%.1f", cropTopPct))% 下 "
                  + "\(String(format: "%.1f", cropBottomPct))% 左右 "
                  + "\(String(format: "%.1f", cropLRPct))%）")
        reportFill("手动裁边：画面 \(w)×\(h)")
    }

    /// 把结果回话给界面（提示条）。可能是事件队列线程调进来的，统一回主线程。
    private func reportFill(_ msg: String) {
        guard let hint = fillDoneHint else { return }
        DispatchQueue.main.async { hint(msg) }
    }

    /// 画面滤镜统一从这里拼：**只拼镜像和画质增强**。
    ///
    /// 裁黑边从这里彻底搬走了：以前拼的是 `lavfi=[crop=...]`，那是 CPU 滤镜，
    /// 硬解的帧在 GPU 上，挂上去每帧都要拷回内存跑滤镜，4K 上直接把播放拖死。
    /// 现在裁边走 VO 的 `video-crop`（见 applyVideoCrop），跟这条路互不相干。
    ///
    /// 另外：目标链跟已经挂上的一样就直接返回。反复设 vf 会不停重建滤镜链，
    /// 每重建一次画面都要顿一下，用户看到的就是「卡」。
    private func composeVideoFilters() {
        guard mpv != nil else { return }
        var extras: [String] = []
        if mirrorOn { extras.append("hflip") }
        // 画质增强已下线：这里只可能剩下镜像
        let chain = extras.joined(separator: ",")
        _ = applyFilterChain(chain, expect: "")
    }

    /// 设 vf 并回读核对。expect 是要在回读结果里看到的字样（空 = 只要设成功）。
    /// 目标跟上次挂上的一模一样，或者回读已经对得上，就不再动手——避免无谓重建。
    @discardableResult
    private func applyFilterChain(_ chain: String, expect: String) -> Bool {
        if appliedChainCache == chain {
            let back = getString("vf")
            if chain.isEmpty ? (back.isEmpty || back == "no") : (expect.isEmpty || back.contains(expect)) {
                return true
            }
        }
        _ = setStringPropertyOK("vf", chain)
        let back = getString("vf")
        if chain.isEmpty {
            let ok = back.isEmpty || back == "no"
            if ok { appliedChainCache = chain }
            return ok
        }
        if expect.isEmpty {
            let ok = !back.isEmpty
            if ok { appliedChainCache = chain }
            return ok
        }
        let ok = back.contains(expect)
        if ok { appliedChainCache = chain }
        return ok
    }

    // MARK: 内核级黑边检测（cropdetect）

    /// v274 起这里什么都不挂了。
    ///
    /// 以前走的是「给内核挂一条 cropdetect 滤镜让它自己量」——可在硬解上，滤镜意味着
    /// 每帧都要把画面从显卡拷回内存过一遍 CPU，4K 立刻掉成幻灯片。这就是「一点铺满
    /// 就卡死」的主因。这条保留成入口，只是转身去后台量一帧，绝不动滤镜链。
    private func startCropDetect() {
        guard mpv != nil else { return }
        measureBarsOnce()
    }

    /// 停止测量：没有滤镜要摘，只把日志级别降回正常，免得日志越攒越多。
    private func stopCropDetect() {
        cropDetectRunning = false
        cropDetectHits.removeAll()
        if let handle = mpv { mpv_request_log_messages(handle, "warn") }
    }

    /// 日志里那一行（形如 "crop=1920:800:0:140"）拆成四个数
    static func parseCropLine(_ line: String) -> (w: Int, h: Int, x: Int, y: Int)? {
        guard let r = line.range(of: "crop=") else { return nil }
        var nums: [Int] = []
        var cur = ""
        for ch in line[r.upperBound...].prefix(40) {
            if ch.isNumber {
                cur.append(ch)
            } else if !cur.isEmpty {
                nums.append(Int(cur) ?? 0)
                cur = ""
                if nums.count == 4 { break }
            }
        }
        if nums.count < 4, !cur.isEmpty, let v = Int(cur) { nums.append(v) }
        guard nums.count >= 4 else { return nil }
        return (w: nums[0], h: nums[1], x: nums[2], y: nums[3])
    }

    /// cropdetect 每报一行就走一次（事件队列线程）
    private func handleCropDetectLog(_ line: String) {
        guard cropDetectRunning, let c = Self.parseCropLine(line) else { return }
        let fw = max(fillNativeW, state.videoWidth)
        let fh = max(fillNativeH, state.videoHeight)
        guard fw > 32, fh > 32 else { return }
        // 报的尺寸不合常理（黑场、转场）直接丢
        guard c.w > 16, c.h > 16, c.w <= fw + 2, c.h <= fh + 2 else { return }
        // 连着三次说的一致才认：单帧不作数
        if let last = cropDetectHits.last,
           abs(last.w - c.w) <= 4, abs(last.h - c.h) <= 4,
           abs(last.x - c.x) <= 4, abs(last.y - c.y) <= 4 {
            cropDetectHits.append(c)
        } else {
            cropDetectHits = [c]
        }
        guard cropDetectHits.count >= 3 else { return }
        let mine = cropDetectHits[cropDetectHits.count - 1]
        cropDetectHits.removeAll()

        if mine.w >= fw - 4 && mine.h >= fh - 4 {
            // 内核说整帧都是画面：这部片没有内嵌黑边，panscan 已经够
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.fillKnownFullFrame = true
                self.stopCropDetect()
                self.reportFill("没量到黑边（满帧或黑边里有台标）：没有再想裁就用手动裁边")
            }
            return
        }
        guard plausibleCrop(mine, fw: fw, fh: fh) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.applyCrop(mine, from: "内核检测")
        }
    }

    // MARK: 截图测量（第二条路）

    /// 在后台量一次黑边：截一帧、解码、扫描像素全在后台队列里做，
    /// 主线程一秒都不占。每部片最多自动来两次，量不到就交给手动裁边。
    ///
    /// v273 及以前是「主线程截图 + 每 1.5 秒重来一轮」，4K 上等于把 App 焊死。
    private func measureBarsOnce() {
        guard mpv != nil, fillOn, bakedCrop == nil else { return }
        guard !fillProbing else { return }
        guard autoMeasureTries < 2 else { return }
        autoMeasureTries += 1
        fillProbing = true
        let path = NSTemporaryDirectory() + "/nv-fill-probe-\(autoMeasureTries).jpg"
        try? FileManager.default.removeItem(atPath: path)
        probeQueue.async { [weak self] in
            guard let self else { return }
            self.setStringProperty("screenshot-format", "jpg")
            // 只要画面本身，不带字幕，省一半解码
            let rc = self.command("screenshot-to-file", args: [path, "video"])
            guard rc >= 0 else {
                DispatchQueue.main.async {
                    self.fillProbing = false
                    self.appendLog("量黑边：截图被内核拒绝，改用手动裁边")
                    self.reportFill("这部片量不出来，用设置里的手动裁边拖一下就行")
                }
                return
            }
            // 等文件落地（内核写盘是异步的），最多等 1.2 秒，全程后台轮询
            var ready = false
            for _ in 0..<12 {
                if let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                   let size = (attrs[.size] as? NSNumber)?.intValue, size > 2000 {
                    ready = true
                    break
                }
                Thread.sleep(forTimeInterval: 0.1)
            }
            guard ready, let img = UIImage(contentsOfFile: path) else {
                try? FileManager.default.removeItem(atPath: path)
                DispatchQueue.main.async {
                    self.fillProbing = false
                    self.appendLog("量黑边：截图没落盘，改用手动裁边")
                    self.reportFill("这部片量不出来，用设置里的手动裁边拖一下就行")
                }
                return
            }
            // 解码后的像素扫描也留在后台
            let m = Self.measure(img)
            let fw = img.cgImage?.width ?? self.state.videoWidth
            let fh = img.cgImage?.height ?? self.state.videoHeight
            try? FileManager.default.removeItem(atPath: path)
            DispatchQueue.main.async {
                self.fillProbing = false
                guard self.fillOn, self.bakedCrop == nil else { return }
                switch m {
                case .bars(let w, let h, let x, let y):
                    if self.plausibleCrop((w: w, h: h, x: x, y: y), fw: fw, fh: fh) {
                        self.applyCrop((w: w, h: h, x: x, y: y), from: "截图")
                    } else {
                        self.reportFill("没量准，用设置里的手动裁边拖一下")
                    }
                case .fullFrame:
                    self.fillKnownFullFrame = true
                    self.reportFill("没量到黑边：画面本来就是满的")
                case .notReady:
                    self.reportFill("没量准，用设置里的手动裁边拖一下")
                }
            }
        }
    }

    /// 量到的裁剪真正落到画面：偶数对齐、记下来、交给渲染层裁（不碰滤镜）
    private func applyCrop(_ c: (w: Int, h: Int, x: Int, y: Int), from: String) {
        guard fillOn, bakedCrop == nil else { return }
        var w = c.w, h = c.h, x = c.x, y = c.y
        // 4:2:0 的帧按偶数裁最稳：奇数边会让色度错半格，个别片子直接拒收
        x -= x % 2; y -= y % 2; w -= w % 2; h -= h % 2
        guard w > 16, h > 16 else { return }
        bakedCrop = (w: w, h: h, x: x, y: y)
        fillKnownFullFrame = false
        stopCropDetect()
        applyVideoCrop()
        applyFillGeometry()
        appendLog("量黑边：裁到 \(w)×\(h)+\(x)+\(y)（\(from)）")
        // 把量出来的比例回给界面，下次自动量不准时滑杆上已经有接近的数，
        // 你只需要微调一两下
        let fw = fillNativeW > 0 ? fillNativeW : (x + w + x)
        let fh = fillNativeH > 0 ? fillNativeH : (y + h + y)
        if fw > 0, fh > 0 {
            let t = Double(y) / Double(fh) * 100
            let b = Double(fh - (y + h)) / Double(fh) * 100
            let l = Double(x) / Double(fw) * 100
            cropTopPct = t; cropBottomPct = b; cropLRPct = l
            let rep = fillCropReport
            DispatchQueue.main.async { rep?(t, b, l) }
        }
        if h > 0 {
            reportFill("铺满了，黑边已裁掉（\(w)×\(h)）")
        }
    }

    /// 量出来的这块像不像真的内嵌黑边。宁可不裁，也别把画面裁错。
    private func plausibleCrop(_ c: (w: Int, h: Int, x: Int, y: Int), fw: Int, fh: Int) -> Bool {
        guard fw > 32, fh > 32, c.w > 16, c.h > 16, c.x >= 0, c.y >= 0,
              c.x + c.w <= fw, c.y + c.h <= fh else { return false }
        let top = c.y, bottom = fh - (c.y + c.h)
        let left = c.x, right = fw - (c.x + c.w)
        let vBars = top + bottom
        let hBars = left + right
        // 四边都没黑边 = 这部片本来就不需要裁
        if vBars < fh / 50 && hBars < fw / 50 { return false }
        // 裁掉一半以上 = 多半量错了（暗场、片头）
        if Double(c.h) < Double(fh) * 0.45 || Double(c.w) < Double(fw) * 0.45 { return false }
        // 上下/左右差得太多 = 多半量错了（暗场、片头）。但不能要求严格对称：
        // 转录片常见「站标和计时只烧在底边那条黑带上」，量出来本来就是上 0 下 13%。
        // 所以只要一侧是 0（黑边全在某一边），就只要求那条黑边别超过 22%；
        // 两边都有黑边时仍然要求大致对称。
        let vSmall = Int(Double(fh) * 0.03)
        let vDiffOK: Bool
        if min(top, bottom) <= vSmall {
            // 一侧基本没有黑边：转录片常见，只要那条黑边别超过 26% 就认
            vDiffOK = Double(vBars) <= Double(fh) * 0.26
        } else {
            vDiffOK = abs(top - bottom) <= max(fh / 6, 16)
        }
        if vBars > 0 && !vDiffOK { return false }
        let hSmall = Int(Double(fw) * 0.03)
        let hDiffOK: Bool
        if min(left, right) <= hSmall {
            hDiffOK = Double(hBars) <= Double(fw) * 0.26
        } else {
            hDiffOK = abs(left - right) <= max(fw / 6, 16)
        }
        if hBars > 0 && !hDiffOK { return false }
        let ar = Double(c.w) / Double(c.h)
        if ar < 1.05 || ar > 3.2 { return false }
        return true
    }

    private enum BarMeasure {
        case bars(w: Int, h: Int, x: Int, y: Int)
        case fullFrame
        case notReady
    }

    /// 从整帧图里量出「真正有画面」的那块（原始像素）。
    ///
    /// v271 重写。以前要求「一行里 99% 的像素全黑」才算黑边，于是**黑边里烧了站标、
    /// 水印、计时**的那种转录片永远量不出来：一行只要有百分之一的亮点，整行就不算黑边，
    /// 于是从边上扫第一行就停了，一个像素都裁不掉，点了「铺满」看着完全没反应。
    ///
    /// 现在按人眼那套判：
    ///   · 这一行 ≥82% 的像素够暗、平均亮度也低、几乎没有真正发亮的点 → 算黑边
    ///     （台标那种小块亮区容忍得下）
    ///   · 从边上往里扫的时候允许跳过最多 3 行「不像黑边」的（台标横穿、细亮线）
    ///   · 黑边必须连着长进来，各自不超过半帧（防片头黑场把整帧吃掉）
    ///   · 最后还要核一遍亮度反差：黑边得明显比画面暗。暗场景的边过不了这关，
    ///     所以不会把夜景当成黑边裁掉
    /// 量不到就宁可不裁，绝不裁错。
    private static func measure(_ image: UIImage) -> BarMeasure {
        guard let cg = image.cgImage, cg.width > 32, cg.height > 32 else { return .notReady }
        let W = 256
        let H = max(8, Int((Double(cg.height) / Double(cg.width) * Double(W)).rounded()))
        var buf = [UInt8](repeating: 0, count: W * H * 4)
        guard let ctx = CGContext(data: &buf, width: W, height: H,
                                  bitsPerComponent: 8, bytesPerRow: W * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return .notReady }
        // 翻一次，让内存第一行就是画面最上面那行（不然上下黑边不对称时会裁反）
        ctx.translateBy(x: 0, y: CGFloat(H))
        ctx.scaleBy(x: 1, y: -1)
        ctx.interpolationQuality = .low
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: W, height: H))

        func lum(_ x: Int, _ y: Int) -> Int {
            let i = (y * W + x) * 4
            return max(Int(buf[i]), max(Int(buf[i + 1]), Int(buf[i + 2])))
        }

        /// 一行/一列的统计量
        struct Line {
            var darkFrac: Double = 0     // 暗像素占比（<32）
            var brightFrac: Double = 0   // 真正发亮的像素占比（>90）
            var mean: Double = 0
        }
        func stats(_ vals: () -> Int, count: Int) -> Line {
            var dark = 0, bright = 0, sum = 0
            for _ in 0..<count {
                let v = vals()
                if v < 32 { dark += 1 }
                if v > 90 { bright += 1 }
                sum += v
            }
            let n = Double(max(1, count))
            return Line(darkFrac: Double(dark) / n,
                        brightFrac: Double(bright) / n,
                        mean: Double(sum) / n)
        }

        var rows = [Line](repeating: Line(), count: H)
        for y in 0..<H {
            var i = 0
            rows[y] = stats({ defer { i += 1 }; return lum(i, y) }, count: W)
        }
        var cols = [Line](repeating: Line(), count: W)
        for x in 0..<W {
            var i = 0
            cols[x] = stats({ defer { i += 1 }; return lum(x, i) }, count: H)
        }

        func isBar(_ l: Line) -> Bool {
            l.darkFrac >= 0.82 && l.mean <= 40 && l.brightFrac <= 0.16
        }

        // 从一条边往里扫。允许跳过最多 3 行/列「不像黑边」的（台标横穿、细亮线），
        // 不然台标只要压在最边上，整条黑边就量不出来了。
        func scan(from start: Int, to limit: Int, step: Int, bar: (Int) -> Bool) -> Int {
            var edge = start
            var skipped = 0
            var i = start
            while step > 0 ? i < limit : i > limit {
                if bar(i) {
                    edge = i + step
                    skipped = 0
                } else if skipped < 3 {
                    skipped += 1
                } else {
                    break
                }
                i += step
            }
            return edge
        }

        // top/bottom/left/right 是「画面」在采样图里的闭区间边界
        var top = scan(from: 0, to: H / 2, step: 1) { isBar(rows[$0]) }
        var bottom = scan(from: H - 1, to: H / 2, step: -1) { isBar(rows[$0]) }
        var left = scan(from: 0, to: W / 2, step: 1) { isBar(cols[$0]) }
        var right = scan(from: W - 1, to: W / 2, step: -1) { isBar(cols[$0]) }
        top = max(0, min(top, H - 1))
        left = max(0, min(left, W - 1))
        bottom = max(0, min(bottom, H - 1))
        right = max(0, min(right, W - 1))
        guard bottom > top, right > left else { return .notReady }

        let cw = right - left + 1
        let ch = bottom - top + 1
        // 剩下的不到半帧 = 这一帧本身就是黑的（片头、转场、暗场），别瞎裁
        guard ch >= H / 2, cw >= W / 2 else { return .notReady }
        // 四边都没黑边 = 满帧，交给 panscan 就够
        guard top > 0 || bottom < H - 1 || left > 0 || right < W - 1 else { return .fullFrame }

        // 黑边得明显比画面暗。暗场景的边、片头淡入都过不了这一关，
        // 所以宁可这一轮不裁，也不会把夜景当地面裁掉。
        if top > 0 || bottom < H - 1 || left > 0 || right < W - 1 {
            var barSum = 0, barN = 0
            for y in 0..<top { for x in 0..<W { barSum += lum(x, y); barN += 1 } }
            if bottom < H - 1 { for y in (bottom + 1)..<H { for x in 0..<W { barSum += lum(x, y); barN += 1 } } }
            for y in top...bottom { for x in 0..<left { barSum += lum(x, y); barN += 1 } }
            if right < W - 1 { for y in top...bottom { for x in (right + 1)..<W { barSum += lum(x, y); barN += 1 } } }
            var cSum = 0, cN = 0
            var yy = top
            while yy <= bottom {
                var xx = left
                while xx <= right {
                    cSum += lum(xx, yy); cN += 1
                    xx += 2
                }
                yy += 2
            }
            if barN > 0 && cN > 0 {
                let barMean = Double(barSum) / Double(barN)
                let contentMean = Double(cSum) / Double(cN)
                if contentMean < barMean * 1.5 + 6 { return .notReady }
            }
        }

        let fw = cg.width, fh = cg.height
        var x = Int((Double(left) / Double(W) * Double(fw)).rounded())
        var y = Int((Double(top) / Double(H) * Double(fh)).rounded())
        var w = Int((Double(cw) / Double(W) * Double(fw)).rounded())
        var h = Int((Double(ch) / Double(H) * Double(fh)).rounded())
        if x + w > fw { w = fw - x }
        if y + h > fh { h = fh - y }
        guard w > 16, h > 16 else { return .notReady }
        return .bars(w: w, h: h, x: x, y: y)
    }

    // 字幕微调
    func setSubFontSize(_ size: Int) { setDoubleProperty("sub-font-size", Double(size)) }
    func setSubDelay(_ sec: Double)  { setDoubleProperty("sub-delay", sec) }
    func setSubPosition(_ pos: Int)  { setDoubleProperty("sub-pos", Double(pos)) }
    func setSubVisible(_ on: Bool) {
        setFlagProperty("sub-visibility", on)
        // 内核那边回调不一定每次都到（同一个值重复设时 mpv 不回声），这里先自己记一份
        if state.subVisible != on { state.subVisible = on; emit() }
    }
    func setSubScale(_ v: Double)    { setDoubleProperty("sub-scale", v) }

    // 循环 / 连播
    func setLoopFile(_ on: Bool) {
        setPropertyString("loop-file", on ? "inf" : "no")
    }

    func setLoopPlaylist(_ on: Bool) {
        setPropertyString("loop-playlist", on ? "inf" : "no")
    }

    /// A-B 循环
    func setABLoop(a: Double?, b: Double?) {
        setPropertyString("ab-loop-a", a.map { String(format: "%.3f", $0) } ?? "no")
        setPropertyString("ab-loop-b", b.map { String(format: "%.3f", $0) } ?? "no")
    }

    /// 逐帧
    func frameStep() { command("frame-step") }
    func frameBackStep() { command("frame-back-step") }

    /// 音量上限（默认 100，开到 200 可以推大声）
    func setVolumeMax(_ v: Int) { setDoubleProperty("volume-max", Double(v)) }

    /// 音频延迟
    func setAudioDelay(_ sec: Double) { setDoubleProperty("audio-delay", sec) }

    private func setPropertyString(_ name: String, _ value: String) {
        command("set", args: [name, value])
    }
}
