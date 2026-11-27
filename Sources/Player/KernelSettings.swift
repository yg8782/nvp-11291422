import Foundation
import CoreGraphics

/// 播放内核（libmpv）里那几项放到界面上给用户自己调的参数。
///
/// 全部落在 UserDefaults：改完退出 App 再进来，还是这套。
///
/// 内核参数按生效方式分两类，界面上也是分开提示的：
/// · 字幕字号、缩放算法 —— 内核跑起来之后也能改，播放页里改立刻见效果；
/// · 硬解、缓存、渲染后端 —— 属于内核创建期的参数，mpv 初始化之后再改不动，
///   所以这几项在「下一次起播」（重建一次内核）时生效。
///
/// 这里只存值和档位说明，真正往 mpv 里塞的活儿在 MPVPlayerController.setupMPV。
enum KernelSettings {

    // MARK: - 硬解

    private static let hwdecKey = "nv.kernel.hwdec"

    /// 默认开：A10X 上 VideoToolbox 解 h264/hevc 是唯一顶得住 4K 的路子。
    /// 关掉之后一律软解——画质党爱用，但 4K 基本别指望跟得上。
    static var hardwareDecoding: Bool {
        get {
            let d = UserDefaults.standard
            if d.object(forKey: hwdecKey) == nil { return true }
            return d.bool(forKey: hwdecKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: hwdecKey) }
    }

    // MARK: - 缓存

    enum CacheLevel: Int, CaseIterable {
        /// 省内存：老 iPad 上被系统压内存压怕了用这档
        case light = 0
        /// 标准：默认
        case normal = 1
        /// 多缓存：网差、跨境取流老断的时候用
        case deep = 2

        var title: String {
            switch self {
            case .light: return "省内存"
            case .normal: return "标准"
            case .deep: return "多缓存"
            }
        }

        var detail: String {
            switch self {
            case .light:
                return "向前 64MiB / 15 秒。iPad 2017 内存紧、或者常一边看一边切应用，用这档最不容易被系统掐掉；代价是拖进度多等一会儿。"
            case .normal:
                return "向前 128MiB / 30 秒、向后 32MiB。默认档，拖进度基本不用等，4K 也不至于把内存吃满。"
            case .deep:
                return "向前 256MiB / 60 秒、向后 64MiB。网差、跨境老断流的时候用，缓冲更扛；4K 长时间播有被系统压内存的风险，掉了就退回标准。"
            }
        }

        /// 给 mpv 的 cache-secs / demuxer-readahead-secs
        var seconds: String {
            switch self {
            case .light: return "15"
            case .normal: return "30"
            case .deep: return "60"
            }
        }

        /// 给 mpv 的 demuxer-max-bytes
        var forwardBytes: String {
            switch self {
            case .light: return "64MiB"
            case .normal: return "128MiB"
            case .deep: return "256MiB"
            }
        }

        /// 给 mpv 的 demuxer-max-back-bytes
        var backwardBytes: String {
            switch self {
            case .light: return "16MiB"
            case .normal: return "32MiB"
            case .deep: return "64MiB"
            }
        }
    }

    private static let cacheKey = "nv.kernel.cache"

    static var cacheLevel: CacheLevel {
        get {
            let d = UserDefaults.standard
            if d.object(forKey: cacheKey) == nil { return .normal }
            return CacheLevel(rawValue: d.integer(forKey: cacheKey)) ?? .normal
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: cacheKey) }
    }

    /// 起播时真正用的档位（跟设置里选的那档是两件事）。
    ///
    /// 两个理由会让它比设置更保守：
    /// · 上一次异常退出停在起播那一段（PlayGuard.slim）——那一轮不管怎么死的，
    ///   下一轮先把内存收着用，等真出了画面再恢复；
    /// · 这一部是 4K 原档——一个 4K 的 demuxer 缓存能吃到 100MB 以上，
    ///   而这台机器（4GB）在起播那一刻可用内存只剩一两百兆，先按省内存档起步最稳。
    ///
    /// 用户自己选的档位仍然有效：省内存 / 多缓存照他选的走（4K 会被压到省内存）。
    static func effectiveCacheLevel(heavy4K: Bool = false) -> CacheLevel {
        if PlayGuard.slim || heavy4K { return .light }
        return cacheLevel
    }

    // MARK: - 字幕字号

    private static let subFontKey = "nv.kernel.subFontSize"

    /// 默认字号。42 是这块屏上实测看着最舒服的一档。
    /// 范围卡在 28…64：再小在 2732×2048 上基本看不清，再大一屏放不下两句。
    static var subFontSize: Int {
        get {
            let d = UserDefaults.standard
            if d.object(forKey: subFontKey) == nil { return 42 }
            let v = d.integer(forKey: subFontKey)
            return (28...64).contains(v) ? v : 42
        }
        set { UserDefaults.standard.set(min(64, max(28, newValue)), forKey: subFontKey) }
    }

    // MARK: - 字幕纵向位置

    private static let subPosKey = "nv.sub.pos"

    /// mpv 的 sub-pos：100 = 贴画面最底，数值越小字幕越往上。
    /// 默认给 100（贴底），底部那条细进度条的让位由播放页按控制条状态再减几档，
    /// 不再像以前那样一上来就固定抬 8% —— 那样在 12.9 寸屏上等于把字幕顶到画面下半中部。
    static var subPos: Int {
        get {
            let d = UserDefaults.standard
            guard let raw = d.object(forKey: subPosKey) as? Double else { return 100 }
            return min(100, max(50, Int(raw)))
        }
        set { UserDefaults.standard.set(Double(min(100, max(50, newValue))), forKey: subPosKey) }
    }

    // MARK: - 缩放算法

    enum Scaler: String, CaseIterable {
        /// 跟着分辨率走（原来是这么干的）
        case auto
        case bilinear
        case bicubic
        case lanczos

        var title: String {
            switch self {
            case .auto: return "自动"
            case .bilinear: return "bilinear"
            case .bicubic: return "bicubic"
            case .lanczos: return "lanczos"
            }
        }

        var detail: String {
            switch self {
            case .auto:
                return "默认。4K / 2K 原档用 bilinear（缩小最省），1080 及以下换 bicubic（放大不糊）。"
            case .bilinear:
                return "最省。缩放几乎不占渲染时间，A10X 上掉帧最少的档；放到 2K 屏上会略微发软。"
            case .bicubic:
                return "折中。1080 片源放大到这块屏最合适的一档，画面比 bilinear 清楚，开销也不高。"
            case .lanczos:
                return "最锐。细节最好，但一帧 4K 缩放就能吃掉几十毫秒——4K 片源上大概率掉帧，1080 片源开可以试试。"
            }
        }
    }

    private static let scalerKey = "nv.kernel.scaler"

    static var scaler: Scaler {
        get {
            let d = UserDefaults.standard
            guard let raw = d.string(forKey: scalerKey), let v = Scaler(rawValue: raw) else { return .auto }
            return v
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: scalerKey) }
    }

    // MARK: - 渲染后端

    enum RenderBackend: String, CaseIterable {
        /// gpu-next（默认，走 MoltenVK）
        case gpuNext = "gpu-next"
        /// 老后端 gpu：个别片子在新后端上出绿边、黑屏时退到这档
        case plainGPU = "gpu"

        var title: String {
            switch self {
            case .gpuNext: return "gpu-next"
            case .plainGPU: return "gpu"
            }
        }

        var detail: String {
            switch self {
            case .gpuNext:
                return "默认。新渲染链，缩放、色度、10bit 都走它，4K 硬解出来的帧全靠这条链出画面。"
            case .plainGPU:
                return "老渲染链。gpu-next 上出绿边、花屏、怎么都不出画面时换到这档；画质和锐度会退一点。"
            }
        }
    }

    private static let backendKey = "nv.kernel.backend"

    static var renderBackend: RenderBackend {
        get {
            let d = UserDefaults.standard
            guard let raw = d.string(forKey: backendKey), let v = RenderBackend(rawValue: raw) else { return .gpuNext }
            return v
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: backendKey) }
    }

    /// 这台机器上「画面一直出不来」记的账。连着两次黑屏就不再赌 gpu-next，
    /// 直接落到最保守的 `vo=gpu` 起播 —— 屏幕上一点画面都没有的时候，
    /// 画质退一点不算什么，能看见才要紧。用户自己在设置里选了档位就不插手。
    private static let blackKey = "nv.kernel.blackcount"
    private static let forcePlainKey = "nv.kernel.forceplain"

    static var forcePlainRenderer: Bool {
        UserDefaults.standard.bool(forKey: forcePlainKey)
    }

    /// 播放页那边黑屏自救跑到第二轮时调一次
    static func noteBlackScreen() {
        let d = UserDefaults.standard
        let n = d.integer(forKey: blackKey) + 1
        d.set(n, forKey: blackKey)
        if n >= 2, d.string(forKey: backendKey) == nil {
            d.set(true, forKey: forcePlainKey)
        }
    }

    /// 换回来了（出画面了）就把账抹平，别让一台好机器一直背着这档
    static func clearBlackScreenRecord() {
        let d = UserDefaults.standard
        d.set(0, forKey: blackKey)
        if d.string(forKey: backendKey) == nil { d.set(false, forKey: forcePlainKey) }
    }

    // MARK: - 进度条大小

    /// 播放页那两条进度条（控制条收起时屏幕底部那条细的、控制条展开后能拖的那条）的粗细。
    ///
    /// 以前这两条是写死的：底部细条 3pt、拖动的圆点 12pt。
    /// 在 2732×2048 上躺着看还行，拿近了看或者眼神不好的时候太细了，所以放开三档。
    /// 这一项不属于内核参数，改了立刻生效（播放页按它重画，不用重开这部片）。
    enum BarSize: Int, CaseIterable {
        case compact = 0
        case normal = 1
        case large = 2

        var title: String {
            switch self {
            case .compact: return "细"
            case .normal: return "标准"
            case .large: return "粗"
            }
        }

        var detail: String {
            switch self {
            case .compact: return "底部那条 2pt、拖动圆点 10pt。画面最干净，躺着远看刚好。"
            case .normal: return "默认。底部那条 3pt、拖动圆点 12pt，时间数字 11 号。"
            case .large: return "底部那条 6pt、拖动圆点 18pt，时间数字 13 号。老花眼、手大、或者隔着一米看用这档，好按也好认。"
            }
        }

        /// 底部常显那条细进度的高度（逻辑点）
        var thinHeight: CGFloat {
            switch self {
            case .compact: return 2
            case .normal: return 3
            case .large: return 6
            }
        }

        /// 细条外面那圈触摸区的高度：太窄了不好点，粗的档位一起放高
        var thinTouchHeight: CGFloat {
            switch self {
            case .compact: return 12
            case .normal: return 14
            case .large: return 20
            }
        }

        /// 控制条里可拖动那条的轨道高度
        var trackHeight: CGFloat {
            switch self {
            case .compact: return 18
            case .normal: return 22
            case .large: return 30
            }
        }

        /// 拖动用的圆点直径
        var knob: CGFloat {
            switch self {
            case .compact: return 10
            case .normal: return 12
            case .large: return 18
            }
        }

        /// 拖起来时放大的圆点直径
        var knobActive: CGFloat {
            switch self {
            case .compact: return 14
            case .normal: return 16
            case .large: return 24
            }
        }

        /// 进度两头那两个时间数字的字号
        var timeFont: CGFloat {
            switch self {
            case .compact: return 10
            case .normal: return 11
            case .large: return 13
            }
        }
    }

    private static let barSizeKey = "nv.kernel.barSize"

    static var barSize: BarSize {
        get {
            let d = UserDefaults.standard
            if d.object(forKey: barSizeKey) == nil { return .normal }
            return BarSize(rawValue: d.integer(forKey: barSizeKey)) ?? .normal
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: barSizeKey) }
    }

    private static let controlsAlwaysOnKey = "nv.kernel.controlsAlwaysOn"

    /// 播放时控制条（底下那条能拖的大进度条）一直挂着，不自动收。
    ///
    /// 关掉就是原来的样子：几秒后自己收起，点画面再叫出来。
    /// 开着就更省事——不用每次想拖都得先点一下屏幕，代价是画面下沿一直被压着。
    static var controlsAlwaysOn: Bool {
        get {
            let d = UserDefaults.standard
            if d.object(forKey: controlsAlwaysOnKey) == nil { return false }
            return d.bool(forKey: controlsAlwaysOnKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: controlsAlwaysOnKey) }
    }

    private static let miniBarAutoHideKey = "nv.kernel.miniBarAutoHide"

    /// 控制条收起以后，底部那条细进度条到点也淡出，全屏就只剩画面。
    ///
    /// 以前这条是常显的：本意是「随时看得到放到哪一秒」，但看片的时候
    /// 屏幕上永远挂着一条线和两个时间，画面下沿一直被压着。
    /// 现在默认改成跟控制条一样会自己收，点一下画面/从底部上划还能立刻叫回来；
    /// 想一直看着进度就在设置 → 进度条里关掉这个开关，回到常显。
    static var miniBarAutoHide: Bool {
        get {
            let d = UserDefaults.standard
            if d.object(forKey: miniBarAutoHideKey) == nil { return true }
            return d.bool(forKey: miniBarAutoHideKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: miniBarAutoHideKey) }
    }

    // MARK: - 主屏封面大小

    /// 主屏卡片（封面）的尺寸档位。
    ///
    /// 以前一列写死 190pt：12.9 寸横屏除下来一排挤 7 张，封面小到看不清人脸，
    /// 下面的番号和片名也费眼。现在给三档，默认「中」——同样的屏一排 5 张。
    enum CoverSize: Int, CaseIterable {
        case small = 0
        case medium = 1
        case large = 2

        var title: String {
            switch self {
            case .small:  return "小"
            case .medium: return "中"
            case .large:  return "大"
            }
        }

        /// 一列至少多宽（pt）。列数是用屏宽除它除出来的，屏幕越宽一排越多。
        var columnWidth: CGFloat {
            switch self {
            case .small:  return 190
            case .medium: return 232
            case .large:  return 290
            }
        }

        /// 横版封面（欧美区）用的一列宽度。
        ///
        /// 欧美片封面本来就是 16:9 的剧照，塞进 2:3 的竖框里只能整张缩小居中、
        /// 上下压一片黑，脸小得看不清。同样这一档，横框要宽一些：中号 300pt，
        /// 12.9 寸横屏一排 4 张，封面看得清，片名也不会比封面还高。
        var wideColumnWidth: CGFloat {
            switch self {
            case .small:  return 236
            case .medium: return 300
            case .large:  return 372
            }
        }

        /// 卡片之间横向留白，跟着封面一起放大
        var gap: CGFloat {
            switch self {
            case .small:  return 18
            case .medium: return 20
            case .large:  return 22
            }
        }

        /// 封面下面那行「番号 + 片名」的字号
        var titleFont: CGFloat {
            switch self {
            case .small:  return 13.5
            case .medium: return 15.5
            case .large:  return 17.5
            }
        }

        var detail: String {
            switch self {
            case .small:  return "一排挤得最多，扫片快，但封面小、番号和片名费眼。"
            case .medium: return "默认。12.9 寸横屏一排 5 张，封面看得清人脸，一屏也不止一两排。"
            case .large:  return "封面最大，一屏能看到的条数会少一半左右。"
            }
        }
    }

    private static let coverSizeKey = "nv.kernel.coverSize"

    /// 主屏封面大小。默认「大」——老的那档在 12.9 寸上确实太小。
    /// 2026-11-26：默认从「中」改成「大」（用户连着两版说「封面要求大封面还是没改」）。
    /// 只在没手动调过的时候生效，调过的那档照用户自己选的来。
    static var coverSize: CoverSize {
        get {
            let d = UserDefaults.standard
            if d.object(forKey: coverSizeKey) == nil { return .large }
            return CoverSize(rawValue: d.integer(forKey: coverSizeKey)) ?? .large
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: coverSizeKey) }
    }

    // MARK: - 铺满（裁黑边）

    private static let fillScreenKey = "nv.kernel.fillScreen"

    /// 播放页那颗「铺满」：把欧美片自带的上/下黑边裁掉，画面撑满整块屏。
    /// 默认关——不是每部都想裁（有的片构图贴着边，裁一点就少一点画面）。
    static var fillScreen: Bool {
        get {
            let d = UserDefaults.standard
            if d.object(forKey: fillScreenKey) == nil { return false }
            return d.bool(forKey: fillScreenKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: fillScreenKey) }
    }

    private static let cropTopKey = "nv.kernel.cropTopPct"
    private static let cropBottomKey = "nv.kernel.cropBottomPct"
    private static let cropLRKey = "nv.kernel.cropLRPct"

    /// 手动裁边：从画面上边裁掉百分之几。
    ///
    /// 为什么要手动的：有一类转录片，黑边里烧了站标和计时（底边一条黑带 +
    /// 一个台标 + 一个「47:28」），自动量黑边时那一行只要有亮点就不认，于是怎么点
    /// 「铺满」都纹丝不动。这种片子只能按眼睛看到的比例直接裁。
    static var cropTopPct: Double {
        get { UserDefaults.standard.object(forKey: cropTopKey) as? Double ?? 0 }
        set { UserDefaults.standard.set(max(0, min(25, newValue)), forKey: cropTopKey) }
    }
    /// 从画面下边裁掉百分之几
    static var cropBottomPct: Double {
        get { UserDefaults.standard.object(forKey: cropBottomKey) as? Double ?? 0 }
        set { UserDefaults.standard.set(max(0, min(25, newValue)), forKey: cropBottomKey) }
    }
    /// 左右各裁掉百分之几（对称裁，竖着的那种黑边）
    static var cropLRPct: Double {
        get { UserDefaults.standard.object(forKey: cropLRKey) as? Double ?? 0 }
        set { UserDefaults.standard.set(max(0, min(25, newValue)), forKey: cropLRKey) }
    }

    // MARK: - 一键满屏：拉伸 / 额外放大

    private static let stretchKey = "nv.kernel.stretchFill"
    private static let enhanceKey = "nv.kernel.enhanceLevel"
    private static let zoomKey = "nv.kernel.extraZoomPct"

    /// 一键满屏时，裁完黑边再把画面硬拉伸到铺满整块屏（keepaspect=no）。
    ///
    /// ⚠️ 默认**关**。开了会改变宽高比：圆脸变长脸、人物走型，看片不能这样。
    /// 真正「铺满又不变形」靠的是另一条路——等比例放大（panscan=1）+ 裁掉黑边，
    /// 这条是默认行为；这里只留给极少数「黑边怎么都裁不掉、宁可变形也要铺满」的片。
    static var stretchFill: Bool {
        get {
            let d = UserDefaults.standard
            if d.object(forKey: stretchKey) == nil { return false }
            return d.bool(forKey: stretchKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: stretchKey) }
    }

    /// 画质增强已下线（v274）：它是滤镜链，硬解上要走 CPU 帧，4K 上必然卡。
    /// 这个 key 留着只做一件事——把老用户机器里存的旧档位清成 0，其余地方恒读 0。

    static var enhanceLevel: Int {
        get { 0 }
        set { UserDefaults.standard.set(0, forKey: enhanceKey) }
    }

    /// 升级时把历史版本写进去的档位清掉，免得老配置残留在那边
    static func migrateEnhanceDefaultIfNeeded() {
        let d = UserDefaults.standard
        let flag = "nv.kernel.migrate274"
        guard !d.bool(forKey: flag) else { return }
        d.set(true, forKey: flag)
        d.set(0, forKey: enhanceKey)
    }

    /// 额外放大（0…40 %）。等比例整块放大，比例不变、人物不走型。
    ///
    /// 这是「去黑边铺满」最可靠的兜底：黑边里烧了站标、或者量不准的时候，
    /// 自动裁切可能只裁掉一部分，剩下一条黑边怎么都去不掉。
    /// 往上拖到 15~25 %，那条黑边就被整块放大挤出屏幕了，画面照样是等比例的。
    static var extraZoomPct: Double {
        get { UserDefaults.standard.object(forKey: zoomKey) as? Double ?? 0 }
        set { UserDefaults.standard.set(max(0, min(40, newValue)), forKey: zoomKey) }
    }

    // MARK: - 一键回到默认

    static func resetToDefaults() {
        let d = UserDefaults.standard
        d.removeObject(forKey: hwdecKey)
        d.removeObject(forKey: cacheKey)
        d.removeObject(forKey: subFontKey)
        d.removeObject(forKey: scalerKey)
        d.removeObject(forKey: backendKey)
        d.removeObject(forKey: barSizeKey)
        d.removeObject(forKey: coverSizeKey)
        d.removeObject(forKey: miniBarAutoHideKey)
        d.removeObject(forKey: fillScreenKey)
        d.removeObject(forKey: cropTopKey)
        d.removeObject(forKey: cropBottomKey)
        d.removeObject(forKey: cropLRKey)
        d.removeObject(forKey: stretchKey)
        d.removeObject(forKey: enhanceKey)
        d.removeObject(forKey: zoomKey)
    }
}
