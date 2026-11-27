import UIKit
import CryptoKit
import ImageIO

/// 机型分档。iPad Pro 2017（A10X）这一代清一色 4GB 内存，
/// 片单一铺开、封面一解码，内存就顶到天花板，系统开始反复清缓存、压后台线程，
/// 表现就是「越滑越顿、切出去回来白一下」。
/// 这里按物理内存分两档，缓存上限和取图并发跟着走。
enum NVDevice {
    static let ram = ProcessInfo.processInfo.physicalMemory
    /// 4GB / 3GB 那一代（iPad Pro 2017、iPad 6/7、iPad mini 5）
    static let compact = ram <= 5 * 1024 * 1024 * 1024
    /// 低电量模式：系统会压 CPU 主频，这时候更该少干活
    static var lowPower: Bool { ProcessInfo.processInfo.isLowPowerModeEnabled }
    static var activeCores: Int { ProcessInfo.processInfo.activeProcessorCount }
}

/// 少数站点的缩略图带防盗链：光有图片地址取不到，要带站内 Referer，
/// 有的还要求登录态。WebRunner 每轮抓完顺手把 cookie 存一份在这儿，图片加载时同步取用。
/// 没登记过的站一律不加这两个头，不影响其它图源。
final class SiteCookies {
    static let shared = SiteCookies()

    private let lock = NSLock()
    private var map: [String: String] = [:]
    /// 图片主机 → 要带的 Referer 源站。
    /// 磁力站那类是这样：图挂在 CDN 上，有防盗链、但没有登录态，
    /// 只登记「这个域名取图要带谁的 Referer」就够，不需要 cookie。
    private var referers: [String: String] = [:]

    func set(host: String, cookie: String) {
        let key = Self.base(host)
        guard !key.isEmpty, !cookie.isEmpty else { return }
        lock.lock()
        map[key] = cookie
        lock.unlock()
    }

    /// 登记一张图的防盗链来源（origin 形如 "https://xxxclub.to/"）。
    func setReferer(host: String, origin: String) {
        let key = Self.base(host)
        guard !key.isEmpty, !origin.isEmpty else { return }
        lock.lock()
        referers[key] = origin
        lock.unlock()
    }

    /// 这个图片主机要不要带 Referer；要就返回源站地址。
    func refererOrigin(for url: URL) -> String? {
        guard let h = url.host?.lowercased() else { return nil }
        lock.lock()
        defer { lock.unlock() }
        for (k, v) in referers where h == k || h.hasSuffix("." + k) { return v }
        return nil
    }

    func host(for url: URL) -> String? {
        guard let h = url.host?.lowercased() else { return nil }
        lock.lock()
        defer { lock.unlock() }
        for (k, _) in map where h == k || h.hasSuffix("." + k) { return h }
        return nil
    }

    func cookie(for url: URL) -> String? {
        guard let h = url.host?.lowercased() else { return nil }
        lock.lock()
        defer { lock.unlock() }
        for (k, v) in map where h == k || h.hasSuffix("." + k) { return v }
        return nil
    }

    static func base(_ raw: String) -> String {
        var s = raw.lowercased()
        s = s.replacingOccurrences(of: "https://", with: "")
        s = s.replacingOccurrences(of: "http://", with: "")
        if let i = s.firstIndex(of: "/") { s = String(s[..<i]) }
        if let i = s.firstIndex(of: ":") { s = String(s[..<i]) }
        if s.hasPrefix("www.") { s = String(s.dropFirst(4)) }
        return s
    }
}

/// 取图诊断：成功 / 失败各记多少次，最近一次失败是哪张、为什么。
/// 设置页的「封面」那块会把这几行显示出来 —— 以后再出「满屏没封面」，
/// 一眼能看出是网络没通、还是拿回来的是网页、还是尺寸不合格，不用再猜。
final class ImageDiag {
    static let shared = ImageDiag()

    private let lock = NSLock()
    private var hits = 0
    private var misses = 0
    private var lastFail = ""
    private var failKinds: [String: Int] = [:]

    private init() {}

    func hit() {
        lock.lock()
        hits += 1
        lock.unlock()
    }

    func miss(_ url: URL, _ why: String) {
        lock.lock()
        misses += 1
        lastFail = "\(url.lastPathComponent) · \(why)"
        failKinds[why, default: 0] += 1
        lock.unlock()
    }

    func reset() {
        lock.lock()
        hits = 0
        misses = 0
        lastFail = ""
        failKinds.removeAll()
        lock.unlock()
    }

    var hitCount: Int {
        lock.lock(); defer { lock.unlock() }
        return hits
    }

    var missCount: Int {
        lock.lock(); defer { lock.unlock() }
        return misses
    }

    /// 设置页那几行字（一次取完，别在界面上反复加锁）
    var summary: (hits: Int, misses: Int, lastFail: String, kinds: [(String, Int)]) {
        lock.lock(); defer { lock.unlock() }
        let sorted = failKinds.sorted { $0.value > $1.value }.map { ($0.key, $0.value) }
        return (hits, misses, lastFail, sorted)
    }
}

/// 取图并发闸。
/// 一屏几十张卡同时进视野，就是几十个请求一起挂出去；再划两下就上百个。
/// 老 iPad 上这几十上百条连接互相抢带宽，谁都下不完，全撞超时 ——
/// 表现就是「一屏全是暂无封面，过一会儿自己好一半」。
/// 这里限住同时在跑的取图数，多出来的排队等名额。
private actor ImageGate {
    private let limit: Int
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) { self.limit = limit }

    func acquire() async {
        if running < limit, waiters.isEmpty {
            running += 1
            return
        }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            waiters.append(c)
        }
        // 唤醒时名额由 release 直接转交过来，这里不用再加
    }

    func release() {
        if waiters.isEmpty {
            running = max(0, running - 1)
        } else {
            let c = waiters.removeFirst()
            c.resume()
        }
    }
}

/// 封面加载：内存 + 磁盘两级缓存。片单有上千张图，不做磁盘缓存每次进来都要重下。
/// 注意：只认真正能解码的图片。站点缺图时会退化成 200 的网页，这种必须当失败处理，
/// 既不能存进缓存，也不能让系统 URL 缓存把它留下来（否则补图之后仍然一直是空白）。
final class ImageStore {
    static let shared = ImageStore()

    private let memory = NSCache<NSString, UIImage>()
    private let session: URLSession
    private let dir: URL
    private var inflight: [String: Task<UIImage?, Never>] = [:]
    private let lock = NSLock()
    /// 同时在跑的取图数上限（见 ImageGate 注释）
    private let gate: ImageGate
    /// 图床健康：连续连不上的域名先压到队尾，别让每张卡都在它身上白等一轮超时
    private var hostStrikes: [String: Int] = [:]
    private var hostDead: [String: Date] = [:]

    private init() {
        // 4GB 那代按 96MB 收；几屏封面照样够，但不会顶到系统内存警告，
        // 也就不会出现「划过去又划回来，图全没了重新解一遍」那种越划越顿。
        let capMB = NVDevice.compact ? 96 : 180
        memory.totalCostLimit = capMB * 1024 * 1024
        memory.countLimit = NVDevice.compact ? 240 : 320
        // 取图并发：老机器开 4 条就够快，多了只是在抢带宽和 CPU
        gate = ImageGate(limit: NVDevice.compact ? 4 : 6)
        let cfg = URLSessionConfiguration.default
        // 18 秒对一张 30KB 的小图太长了：网络一抖，几十张卡各自挂半个小时，
        // 一屏就全空着等超时。10 秒取不回来基本就是取不回来了，早点失败早点让卡片走重试。
        cfg.timeoutIntervalForRequest = 7
        cfg.timeoutIntervalForResource = 14
        // 同一台图床最多开 6 条连接，多出来的排队，别自己把自己挤死
        cfg.httpMaximumConnectionsPerHost = 6
        // 缓存完全由自己管（内存 + 磁盘），系统那份不要参与，免得把坏响应固化住
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        LocalOnlyGate.install(into: cfg)
        session = URLSession(configuration: cfg)

        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        dir = caches.appendingPathComponent("nv-covers", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    /// 解出来的位图占多少字节（宽 × 高 × 4），用来给缓存算账
    private static func cost(of img: UIImage) -> Int {
        let w = Int(img.size.width * img.scale)
        let h = Int(img.size.height * img.scale)
        guard w > 0, h > 0 else { return 0 }
        return w * h * 4
    }

    private func hashKey(_ s: String) -> String {
        let digest = SHA256.hash(data: Data(s.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// 本地封面被换掉了（每周刷新会同名覆盖），把内存里那份旧图丢掉，
    /// 下次进列表读到的就是新图
    func forget(_ url: URL) {
        memory.removeObject(forKey: url.absoluteString as NSString)
    }

    /// 把内存里已经解出来的封面全放掉。
    ///
    /// 为什么要主动放：这张卡片的图一解出来就是好几 MB，翻一会儿片单，
    /// 内存里就躺着上百张解码后的位图（上限 180MB）。这时候再打开设置这种
    /// 要一次性建很多控件的大页面，内存一顶到天花板，系统就把整个 App 收掉——
    /// 用户看到的就是「点设置闪退」。磁盘那份缓存照旧，图下次滑到会重新读，不丢东西。
    func trimMemory() {
        memory.removeAllObjects()
    }

    /// 磁盘封面缓存目录。清理面板要扫它、算大小。
    /// 只读不写：删文件走面板那条路（它自己按文件删，删完再叫这里丢内存）。
    var diskCacheDirectory: URL { dir }

    /// **只查内存**，绝不读盘、绝不解码。
    ///
    /// 4.329/378 这一条是「进去就卡死」的真正病根：
    /// `cached` 以前在主线程上被每张卡各叫一次，里面有 `Data(contentsOf:)` + 整张解码，
    /// 一张 8~30ms。首屏磁力库一屏 600 张卡，加起来十几到二十几秒主线程全堵在这儿
    /// —— 界面画得出来（第一帧已经有了），手指按下去一点反应都没有，跟死机一样。
    /// 内存里没有就返回 nil，卡片先画占位，真图走 `image(url:)` 在后台取。
    func cachedMemory(_ url: URL, maxPixel: Int = 0, jacketCrop: Bool = false) -> UIImage? {
        memory.object(forKey: Self.memoryKey(url, maxPixel: maxPixel,
                                             jacketCrop: jacketCrop) as NSString)
    }

    /// 内存 + 磁盘。**只在后台调**（读盘 + 解码都在这里）。
    /// 界面/渲染路径一律用 `cachedMemory`。
    func cached(_ url: URL, maxPixel: Int = 0, jacketCrop: Bool = false) -> UIImage? {
        let key = Self.memoryKey(url, maxPixel: maxPixel, jacketCrop: jacketCrop) as NSString
        if let img = memory.object(forKey: key) { return img }
        let file = dir.appendingPathComponent(hashKey(url.absoluteString) + ".img")
        guard let data = try? Data(contentsOf: file),
              let img = Self.decoded(data, maxPixel: maxPixel, jacketCrop: jacketCrop) else {
            return nil
        }
        memory.setObject(img, forKey: key, cost: Self.cost(of: img))
        return img
    }

    /// 内存缓存按「地址 + 尺寸档」分开存：同一张图，卡片要的是 560px 的小份，
    /// 详情页要的是原图，两者不能互相顶掉（否则进详情页拿到一张糊图）。
    private static func memoryKey(_ url: URL, maxPixel: Int, jacketCrop: Bool = false) -> String {
        var k = maxPixel > 0 ? url.absoluteString + "#px\(maxPixel)" : url.absoluteString
        if jacketCrop { k += "#jc" }
        return k
    }

    /// 解码放在后台做。UIImage(data:) 是懒解码，真正解压发生在第一次画到屏幕上那一下，
    /// 也就是滚动最忙的时候在主线程干——一屏十几张大图同时进来，滚动就一顿一顿的。
    /// preparingForDisplay() 在这里（协同线程池，不在主线程）先把位图准备好，
    /// 画的时候直接拷给 GPU。
    ///
    /// 卡片这一层再往前走一步：站上的封面是 800×1200 的原图，解出来一张就是 3.8MB，
    /// 可卡片只有 170～330pt 宽，用不上那么多像素。maxPixel > 0 时直接用 ImageIO
    /// 按目标尺寸解（不是先解大图再缩小），解码时间、内存、贴图上传三样一起降下来。
    /// FANZA/DMM 那张 800×538 是「封面 + 封底」拼在一起的一张横图,
    /// 右边那一块才是封面正面(比例正好 147:200)。
    /// 以前整张横图塞进竖卡框,只露出中间窄窄一条 —— 用户说的「只放一半的一半」就是这儿。
    /// 这里按像素裁右半,卡框和画面对上,一个像素都不留黑边;本来就是竖图的不动。
    private static func jacketFace(_ cg: CGImage, maxPixel: Int) -> UIImage? {
        var out = cg
        // 只认 FANZA 那种「封面+封底」拼图（宽高比 1.48 上下）。
        // 以前是「只要是横图就裁右半」，16:9 的剧照、抽帧也被切掉左边一块，
        // 日本区那几张「歪的」就是在这儿被裁坏的。
        let pairRatio = Double(cg.width) / Double(max(cg.height, 1))
        if pairRatio > 1.34, pairRatio < 1.62, cg.width >= 240 {
            let panel = Int((Double(cg.height) * (147.0 / 200.0)).rounded())
            if panel > 40, panel <= cg.width,
               let cut = cg.cropping(to: CGRect(x: cg.width - panel, y: 0, width: panel, height: cg.height)) {
                out = cut
            }
        }
        if maxPixel > 0, out.width > maxPixel, let small = resized(out, width: maxPixel) {
            out = small
        } else if maxPixel > 0, out.width < maxPixel * 9 / 10, let big = resized(out, width: maxPixel) {
            // 裁完只有 394 宽，卡片 @2x 要 600+ —— 以前就这么把 394 拉伸到屏幕上，
            // 看着发虚。这里先在后台按目标尺寸做一次高质量放大（Lanczos 类似的高插值），
            // 由 GPU 拉伸改成 CPU 精细放大，同一张图在大屏上明显干净一点。
            out = big
        }
        let img = UIImage(cgImage: out)
        return img.preparingForDisplay() ?? img
    }

    /// 只是把裁出来的那一块缩到卡片档(在高斯之外的后台线程跑,不占主线程)
    private static func resized(_ cg: CGImage, width: Int) -> CGImage? {
        let h = max(1, Int((Double(cg.height) * Double(width) / Double(cg.width)).rounded()))
        guard let ctx = CGContext(data: nil, width: width, height: h,
                                  bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: h))
        return ctx.makeImage()
    }

    private static func decoded(_ data: Data, maxPixel: Int = 0, jacketCrop: Bool = false) -> UIImage? {
        // 要裁「右半正面」的时候,目标尺寸得按面板反着推:
        // 面板宽 = 高 × 0.735,而横版源图是按宽封顶的,所以先把源图按接近原生的尺寸解出来
        // (800 宽的源最多也就 800),裁完再缩到卡片要的档 —— 反过来先缩再裁会只剩一百多像素,放大更糊。
        let decodePixel = jacketCrop ? max(maxPixel, 1000) : maxPixel
        if decodePixel > 0, let src = CGImageSourceCreateWithData(data as CFData, nil) {
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: decodePixel
            ]
            if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) {
                guard jacketCrop else { return UIImage(cgImage: cg) }
                return jacketFace(cg, maxPixel: maxPixel)
            }
            return nil
        }
        guard let raw = UIImage(data: data) else { return nil }
        if let ready = raw.preparingForDisplay() { return ready }
        // 极少数图（超大/特殊色彩空间）准备不出来，退回原图，别让这张彻底显示不出
        return raw
    }

    func image(url: URL, maxPixel: Int = 0, jacketCrop: Bool = false) async -> UIImage? {
        // 4.329/378：这里以前调的是 `cached`（含读盘 + 解码）。
        // 卡片是从主线程 await 进来的，函数体前半段就在主线程上跑 ——
        // 等于每张卡都先在主线程解一次盘上的缓存图。现在前半段只查内存，
        // 读盘/解码/下载全部进下面那个 Task（协同线程池，不在主线程）。
        if let hit = cachedMemory(url, maxPixel: maxPixel, jacketCrop: jacketCrop) { return hit }

        // 装在本机的那批封面（file://）直接读，别再往缓存目录里复制一份
        if url.isFileURL {
            guard let data = try? Data(contentsOf: url),
                  let img = Self.decoded(data, maxPixel: maxPixel, jacketCrop: jacketCrop) else {
                return nil
            }
            memory.setObject(img,
                             forKey: Self.memoryKey(url, maxPixel: maxPixel, jacketCrop: jacketCrop) as NSString,
                             cost: Self.cost(of: img))
            return img
        }

        let key = Self.memoryKey(url, maxPixel: maxPixel, jacketCrop: jacketCrop)
        lock.lock()
        if let existing = inflight[key] {
            lock.unlock()
            return await existing.value
        }
        let task = Task<UIImage?, Never> { [weak self] () -> UIImage? in
            guard let self else { return nil }
            defer {
                self.lock.lock()
                self.inflight.removeValue(forKey: key)
                self.lock.unlock()
            }
            // 磁盘缓存也放后台读：先看盘上那份，没有再走网络
            if let onDisk = self.cached(url, maxPixel: maxPixel, jacketCrop: jacketCrop) {
                return onDisk
            }
            await self.gate.acquire()
            let got = await self.fetch(url, maxPixel: maxPixel, jacketCrop: jacketCrop)
            await self.gate.release()
            guard let (data, img) = got else { return nil }
            self.memory.setObject(img, forKey: key as NSString, cost: Self.cost(of: img))
            let file = self.dir.appendingPathComponent(self.hashKey(url.absoluteString) + ".img")
            try? data.write(to: file, options: .atomic)
            return img
        }
        inflight[key] = task
        lock.unlock()

        return await task.value
    }

    /// 静态图分别放在两个域名上，两边的图不一定齐全（谁先传过谁有）。
    /// 以前只认一个域名，那台上没传到的图，卡片就永远停在占位，换代也换不掉。
    static var coverHosts: [String] { SiteConfig.hosts("cover.hosts") }

    /// 同一个文件在另一台图床上的地址；不是图床域名就不换。
    static func alternateHost(_ url: URL) -> URL? {
        guard let host = url.host, coverHosts.contains(host) else { return nil }
        for h in coverHosts where h != host {
            guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { continue }
            comps.host = h
            if let u = comps.url { return u }
        }
        return nil
    }

    private func hostOK(_ host: String?) -> Bool {
        guard let host else { return true }
        lock.lock(); defer { lock.unlock() }
        if let until = hostDead[host], until > Date() { return false }
        return true
    }

    private func noteHost(_ host: String?, ok: Bool) {
        guard let host else { return }
        lock.lock(); defer { lock.unlock() }
        if ok {
            hostStrikes[host] = 0
            hostDead.removeValue(forKey: host)
            return
        }
        let n = (hostStrikes[host] ?? 0) + 1
        hostStrikes[host] = n
        // 以前连续两张连不上就把整台图床压 3 分钟：滑得快的时候网络一抖，
        // 两次就触发，然后整面墙 3 分钟一张图都出不来（用户看到的「99% 没封面」）。
        // 现在要连错 6 次才压，而且只压 30 秒，任何一张成功立刻解除。
        if n >= 6 { hostDead[host] = Date().addingTimeInterval(30) }
    }

    /// 取一张图：先按原地址取，不行再带一个一次性参数重试一次（绕开 CDN 上残留的坏缓存）；
    /// 还不行就换另一个图床域名再走一遍。
    private func fetch(_ url: URL, maxPixel: Int = 0, jacketCrop: Bool = false) async -> (Data, UIImage)? {
        var bases = [url]
        // 走的是镜像地址、而镜像上还没这张图（回 404）时，退回官网原图；
        // 原图那条路会自动带防盗链 Referer，见下面 probe。
        if let orig = CoverMirror.original(for: url) { bases.append(orig) }
        if let alt = Self.alternateHost(url) { bases.append(alt) }
        // 已知不通（连错 6 张）的域名**直接跳过**，不排到后面再试。
        // 以前是排到后面照样试：一台死图床就是 8 秒超时 × 2 次，一屏 120 张卡
        // 每张都白等一轮 —— 用户说的「封面长时间不加载、划都划不动」有一半是这个。
        // 现在跳过后这一条会很快落到占位卡，别的图床继续正常出图。
        let live = bases.filter { hostOK($0.host) }
        if live.isEmpty {
            // 全都被判死：这一轮直接放弃（hostDead 30 秒后自动解除，
            // 到时候卡片重试一次就能回来）
            ImageDiag.shared.miss(url, "域名临时不可用")
            return nil
        }
        bases = live
        var why = "连不上"
        for base in bases {
            var connectFailed = false
            for attempt in 0..<2 {
                let target = attempt == 0 ? base : busted(base)
                switch await probe(target, maxPixel: maxPixel, jacketCrop: jacketCrop) {
                case .ok(let data, let img):
                    noteHost(base.host, ok: true)
                    ImageDiag.shared.hit()
                    return (data, img)
                case .fail(let reason):
                    why = reason
                    // 连不上就别再套一次性参数重试了——那只是把超时又等一遍
                    if reason == "连不上" || reason == "无响应" {
                        connectFailed = true
                        break
                    }
                }
            }
            noteHost(base.host, ok: !connectFailed)
        }
        // 列表要的是 `xxx_s.jpg` 那种小图。万一某张还没生成（新加的片），
        // 别让卡片直接裂成占位——把 `_s` 去掉再拉一次原图。
        if url.path.hasSuffix("_s.jpg") {
            for base in bases {
                guard var comps = URLComponents(url: base, resolvingAgainstBaseURL: false) else { continue }
                comps.path = String(base.path.dropLast(6)) + ".jpg"
                guard let big = comps.url else { continue }
                switch await probe(big, maxPixel: maxPixel, jacketCrop: jacketCrop) {
                case .ok(let data, let img):
                    ImageDiag.shared.hit()
                    return (data, img)
                case .fail(let reason):
                    why = reason
                }
            }
        }
        ImageDiag.shared.miss(url, why)
        return nil
    }

    /// 单次取图的三种结果：拿到图 / 没拿到（带一句原因，排障时看得见）
    private enum Probe {
        case ok(Data, UIImage)
        case fail(String)
    }

    private func probe(_ url: URL, maxPixel: Int = 0, jacketCrop: Bool = false) async -> Probe {
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.timeoutInterval = 8
        req.setValue("NightVault/2.0 (iPad)", forHTTPHeaderField: "User-Agent")
        req.setValue("image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")
        // 防盗链的站：带上站内 Referer 和登录 cookie，否则取回来的是验证页/占位图
        if let ref = SiteCookies.shared.refererOrigin(for: url) {
            req.setValue(ref, forHTTPHeaderField: "Referer")
            if let ck = SiteCookies.shared.cookie(for: url) {
                req.setValue(ck, forHTTPHeaderField: "Cookie")
            }
        } else if let host = url.host, let ref = CoverMirror.refererOrigin(for: host) {
            // 官网 CDN（cdn.vixen.com 那一批）只认自己站的 Referer，不带就 403。
            // 这批域名没登记在站点配置里，以前一个 Referer 都不发 —— 整墙空白。
            req.setValue(ref, forHTTPHeaderField: "Referer")
        } else if let host = SiteCookies.shared.host(for: url) {
            req.setValue("https://\(host)/", forHTTPHeaderField: "Referer")
            if let ck = SiteCookies.shared.cookie(for: url) {
                req.setValue(ck, forHTTPHeaderField: "Cookie")
            }
        }
        guard let (data, response) = try? await session.data(for: req) else { return .fail("连不上") }
        guard let http = response as? HTTPURLResponse else { return .fail("无响应") }
        guard (200...299).contains(http.statusCode) else { return .fail("HTTP \(http.statusCode)") }
        let ct = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        // 站点缺图时返回的是网页，不是图，这种直接当失败。
        //
        // 但**不能只认 image/***：Vixen Group 那几家的官网 CDN（cdn.tushy.com 等）
        // 把竖版主图声明成 application/octet-stream —— 里面装的是正经 JPEG。
        // 以前这里一律当「不是图」丢掉，结果就是八个系列的片只要走官网封面，
        // 整面墙全变黑卡（用户看到的就是「全都没封面」）。
        // 现在只挡明确的网页/文本，到底是不是图交给下面的解码判定。
        if ct.hasPrefix("text/") || ct.contains("html") || ct.contains("json") || ct.contains("xml") {
            return .fail("不是图（\(ct)）")
        }
        guard let img = Self.decoded(data, maxPixel: maxPixel, jacketCrop: jacketCrop) else { return .fail("解不出图") }
        // 站点缺图时会甩一张「正在生成」的占位图（90×122 那种小方块），
        // 放大铺满卡片就是一片糊。尺寸这么小的当失败处理，宁可留骨架，不显示糊图。
        let minSide: CGFloat = jacketCrop ? 110 : 160
        guard img.size.width >= minSide, img.size.height >= minSide else {
            return .fail("图太小 \(Int(img.size.width))×\(Int(img.size.height))")
        }
        return .ok(data, img)
    }

    private func busted(_ url: URL) -> URL {
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        var qs = comps.queryItems ?? []
        qs.removeAll { $0.name == "nvc" }
        qs.append(URLQueryItem(name: "nvc", value: String(Int(Date().timeIntervalSince1970))))
        comps.queryItems = qs
        return comps.url ?? url
    }
}
