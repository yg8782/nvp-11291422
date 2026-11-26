import Foundation
import AVFoundation
import UIKit

/// 本地视频库：从「文件」App 导入、或者直接拷进 App 的片子，
/// 跟站上片单一起进列表，用 libmpv 播。
final class LocalLibrary: ObservableObject {

    static let shared = LocalLibrary()

    @Published private(set) var items: [VideoItem] = []
    @Published private(set) var scanning = false

    static let videoExts: Set<String> = [
        "mp4", "mkv", "mov", "m4v", "avi", "wmv", "flv", "webm",
        "ts", "m2ts", "mpg", "mpeg", "rmvb", "rm", "3gp", "ogv"
    ]

    private let fm = FileManager.default
    private var thumbQueue = DispatchQueue(label: "nv.local.thumbs", qos: .utility)
    private var thumbPending = Set<String>()
    /// 试过就记下，失败也别无限重试（不然每次刷新都重新截一遍）
    private var thumbTried = Set<String>()

    /// 扫盘专用队列：翻目录 + 读书属性全在这儿做，绝不占主线程。
    private let scanQueue = DispatchQueue(label: "nv.local.scan", qos: .utility)
    /// 扫描是不是已经排上了（同一次启动里可能被叫十几次，只排一趟）
    private var scanQueued = false
    /// 扫描进行中又有人叫刷新：跑完再来一遍，但只补一遍
    private var rescanWanted = false

    /// 一次扫描的产物：片单 + 还缺缩略图的那几条（缺哪条在后台就算好，别回主线程再挨个问磁盘）
    private struct ScanResult {
        let items: [VideoItem]
        let needThumb: [(id: String, video: URL, dest: URL)]
    }

    private init() {
        // 启动时不能同步扫盘：Documents 里躺着几百 G 片子的时候，
        // 这一下能把主线程按住好几秒（留痕里「卡在 launch」就是这么来的）。
        // 改成后台扫，扫完再铺上屏。
        refresh()
    }

    var documents: URL {
        fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    /// 导入的文件放这里
    var videosDir: URL {
        let d = documents.appendingPathComponent("Videos", isDirectory: true)
        try? fm.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    var thumbsDir: URL {
        let d = documents.appendingPathComponent("LocalThumbs", isDirectory: true)
        try? fm.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    // MARK: - 扫描

    /// 重新扫一遍本地库。
    ///
    /// 两条铁律（v329 修的就是这个）：
    /// 1. 翻目录、建条目全放后台队列，主线程一根手指都不碰；
    /// 2. 扫描期间再叫 refresh 只记一笔「跑完再来一次」，绝不再排一长串。
    ///
    /// 以前每补完一张缩略图就调一次 refresh，一次就是全盘重扫：
    /// 补十张图 = 十次全盘翻目录，主线程被按着一卡一卡的——
    /// 留痕里那些「卡在 launch / 卡在 detail-open」正是它。
    func refresh() {
        if Thread.isMainThread {
            beginScanIfIdle()
        } else {
            DispatchQueue.main.async { [weak self] in self?.beginScanIfIdle() }
        }
    }

    private func beginScanIfIdle() {
        guard !scanQueued, !scanning else {
            rescanWanted = true
            return
        }
        scanQueued = true
        scanning = true
        scanQueue.async { [weak self] in
            guard let self else { return }
            let result = self.scanDiskNow()
            DispatchQueue.main.async {
                self.items = result.items
                self.scanQueued = false
                self.scanning = false
                self.startMissingThumbs(result.needThumb)
                if self.rescanWanted {
                    self.rescanWanted = false
                    self.beginScanIfIdle()
                }
            }
        }
    }

    /// 真正的扫盘（只在后台队列里跑）。
    private func scanDiskNow() -> ScanResult {
        var found: [URL] = []
        // 整个 Documents 全翻一遍（含所有子文件夹）。
        //
        // 以前只翻 Videos/ 和 Documents 根：片子是你自己放进来的，
        // 可能是 Filza 拷的、文件 App 拖的、别的 App 分享进来的，
        // 落在 Inbox/、Downloads/、随便什么名字的文件夹里都正常。
        // 只翻两个地方的话，「我明明放了几百 G，客户端扫出来只有几部」就会一直发生。
        let docs = documents
        if let e = fm.enumerator(at: docs,
                                 includingPropertiesForKeys: [.isRegularFileKey],
                                 options: [.skipsHiddenFiles]) {
            for case let u as URL in e {
                guard Self.videoExts.contains(u.pathExtension.lowercased()) else { continue }
                let rel = Self.relativePath(u, under: docs)
                // 自己那几个目录不是片子（字幕、缩略图），万一里面混进同扩展名的也别当真
                if Self.internalFolders.contains(rel.split(separator: "/").first.map(String.init) ?? "") {
                    continue
                }
                found.append(u)
            }
        }

        // 缩略图目录只取一次（这个 getter 会顺手建目录，逐条调等于逐条建）
        let tdir = thumbsDir
        var seen = Set<String>()
        var out: [VideoItem] = []
        var need: [(id: String, video: URL, dest: URL)] = []
        for u in found {
            let dest = tdir.appendingPathComponent(Self.stableKey(u.path) + ".jpg")
            guard let it = VideoItem(local: u, thumb: dest.path) else { continue }
            guard seen.insert(it.id).inserted else { continue }
            out.append(it)
            if !fm.fileExists(atPath: dest.path) {
                need.append((id: it.id, video: u, dest: dest))
            }
        }
        out.sort { $0.date > $1.date }
        return ScanResult(items: out, needThumb: need)
    }

    /// 缺封面的排后台补。补好一张只换这一条的图，**不再回头全盘重扫**。
    private func startMissingThumbs(_ need: [(id: String, video: URL, dest: URL)]) {
        for n in need {
            guard !thumbPending.contains(n.id), !thumbTried.contains(n.id) else { continue }
            thumbPending.insert(n.id)
            thumbTried.insert(n.id)
            thumbQueue.async { [weak self] in
                Self.makeThumb(video: n.video, to: n.dest)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.thumbPending.remove(n.id)
                    self.noteThumb(n.id, n.dest.path)
                }
            }
        }
    }

    /// 缩略图补好了：先攒着，0.6 秒内的几十一百张合成一次发布。
    ///
    /// 以前是每补好一张就改一次 @Published 数组 —— 一次发布 = AppStore 那边
    /// 整份片单重建一遍（几千条合并 / 去重 / 借海报）。启动那几十秒补上百张图，
    /// 就等于在主屏背后连着做上百次重建，留痕里那串「卡在 launch 1～3 秒、松开又卡」
    /// 就是这么来的。现在只发一次。
    private var thumbUpdates: [String: String] = [:]
    private var thumbFlush: DispatchWorkItem?

    private func noteThumb(_ id: String, _ path: String) {
        thumbUpdates[id] = path
        thumbFlush?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, !self.thumbUpdates.isEmpty else { return }
            let batch = self.thumbUpdates
            self.thumbUpdates.removeAll(keepingCapacity: true)
            var list = self.items
            var hit = false
            for (tid, p) in batch {
                guard let i = list.firstIndex(where: { $0.id == tid }) else { continue }
                if list[i].coverPath != p {
                    list[i] = list[i].withCoverPath(p)
                    hit = true
                }
            }
            if hit { self.items = list }
        }
        thumbFlush = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: w)
    }

    /// 清理面板把缩略图删了之后叫一次：把「试过了」的记录清空，重新截一遍。
    /// 不清这两个集合的话，删掉的图会被当成「截过但截失败」，永远不再生成。
    func rebuildThumbs() {
        thumbTried.removeAll()
        thumbPending.removeAll()
        refresh()
    }

    static func stableKey(_ s: String) -> String {
        // FNV-1a，不求加密，只求稳定不撞车
        var h: UInt64 = 0xcbf29ce484222325
        for b in s.utf8 {
            h ^= UInt64(b)
            h = h &* 0x100000001b3
        }
        return String(h, radix: 16)
    }

    static func makeThumb(video: URL, to dest: URL) {
        let asset = AVURLAsset(url: video)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 720, height: 720)
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = CMTime(seconds: 3, preferredTimescale: 600)
        let t = CMTime(seconds: 8, preferredTimescale: 600)
        func save(_ img: CGImage) {
            guard let data = UIImage(cgImage: img).jpegData(compressionQuality: 0.82) else { return }
            try? data.write(to: dest)
        }
        if let img = try? gen.copyCGImage(at: t, actualTime: nil) {
            save(img)
            return
        }
        if let img = try? gen.copyCGImage(at: .zero, actualTime: nil) {
            save(img)
        }
    }

    // MARK: - 导入

    /// 一次导入的账。失败必须带得出原因——用户看不见原因，只能干瞪眼说「没反应」。
    struct ImportOutcome {
        var added = 0
        var failed = 0
        var bytes: Int64 = 0
        var reasons: [String] = []

        var summary: String {
            if added > 0 && failed == 0 { return "已导入 \(added) 部" }
            if added > 0 {
                let why = reasons.first.map { "（\($0)）" } ?? ""
                return "已导入 \(added) 部，\(failed) 个没成功\(why)"
            }
            if let why = reasons.first { return "没导进来：\(why)" }
            return "没导进来，看看选的是不是视频文件"
        }
    }

    /// 导入进度：后台线程写，界面自己回主线程刷。拷大文件时按 0.2 秒节流，别把主线程刷爆。
    final class ImportProgress {
        let total: Int64
        private(set) var done: Int64 = 0
        private(set) var name: String = ""
        private let cb: ((String, Double) -> Void)?
        private var last = Date.distantPast

        init(total: Int64, cb: ((String, Double) -> Void)?) {
            self.total = total
            self.cb = cb
        }

        func setName(_ n: String) {
            name = n
            emit()
        }

        func advance(_ n: Int64) {
            done &+= n
            let now = Date()
            guard now.timeIntervalSince(last) > 0.2 else { return }
            last = now
            emit()
        }

        func emit() {
            guard let cb = cb else { return }
            // 拿不到总量就给 -1：界面显示「导入中…」而不是一个永远不动的 0%
            let p: Double = total > 0 ? min(0.999, Double(done) / Double(total)) : -1
            cb(name, p)
        }
    }

    /// 从「文件」App / 其它 App 选进来的文件，拷进 App 自己的目录（外部目录一拔就找不到）。
    ///
    /// 这一版把三处一起修掉，全都是「点打开没反应」的根：
    /// ① 走 NSFileCoordinator 协调读：网盘 / SMB / 第三方文件提供者给的地址，裸 copyItem
    ///    经常直接抛错；旧代码失败后会拿 Data(contentsOf:) 把整部片读进内存，
    ///    6 个 G 的片子能把进程当场撑死，表现就是点了没反应、然后 App 没了。
    /// ② 改字节流分块拷（每块 4M），边拷边回进度，屏幕上一直有数在动。
    /// ③ 后缀不认识就读文件头认容器（下载器改过后缀的片子），认出来照样收。
    @discardableResult
    func importURLs(_ urls: [URL], onProgress: ((String, Double) -> Void)? = nil) -> ImportOutcome {
        var out = ImportOutcome()
        NVTrace.mark("import-start", "\(urls.count) 个")

        var total: Int64 = 0
        for u in urls { total &+= byteSize(u) }
        let prog = ImportProgress(total: total, cb: onProgress)

        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            importTree(url, out: &out, prog: prog)
        }

        prog.emit()
        refresh()
        NVTrace.mark("import-done", "成 \(out.added) 败 \(out.failed) · \(out.reasons.first ?? "-")")
        return out
    }

    private func importTree(_ url: URL, out: inout ImportOutcome, prog: ImportProgress) {
        if isDirectory(url) {
            guard let e = fm.enumerator(at: url,
                                        includingPropertiesForKeys: [.isDirectoryKey],
                                        options: [.skipsHiddenFiles]) else { return }
            for case let f as URL in e where !isDirectory(f) {
                importFile(f, out: &out, prog: prog)
            }
        } else {
            importFile(url, out: &out, prog: prog)
        }
    }

    private func importFile(_ src: URL, out: inout ImportOutcome, prog: ImportProgress) {
        prog.setName(src.lastPathComponent)

        guard let ext = detectVideoExt(src) else {
            out.failed += 1
            out.reasons.append("\(src.lastPathComponent) 不是能播的视频格式")
            return
        }

        let need = byteSize(src)
        let free = freeSpace()
        if need > 0, free > 0, need + 200 * 1024 * 1024 > free {
            out.failed += 1
            out.reasons.append("空间不够，要 \(Self.humanSize(need))，剩 \(Self.humanSize(free))")
            return
        }

        let dest = uniqueDest(for: destName(for: src, ext: ext))
        do {
            // 系统选择器用「拷贝到 App 自己的 tmp」那档给回来的文件，
            // 本来就在我们自己的容器里（同一个卷）→ 直接 move 进片库。
            // 这样几 G 的片子不用再原样拷一遍：用户点完「打开」马上就能看到片子进库，
            // 而不是先愣几十秒。外部卷（网盘/SMB）照旧走分块流式拷贝。
            if canMove(src) {
                try fm.moveItem(at: src, to: dest)
                prog.advance(need)
            } else {
                try copyStreaming(src, to: dest, prog: prog)
            }
            out.added += 1
            out.bytes &+= byteSize(dest)
            copySideSubtitles(for: src)
        } catch {
            out.failed += 1
            out.reasons.append("\(src.lastPathComponent) \(reasonText(error))")
            try? fm.removeItem(at: dest)
        }
    }

    /// 源文件是不是就在本 App 自己的容器里（选择器 asCopy 那一档给的就是这种）。
    /// 同一个容器必然是同一个卷，路径判断够了 —— 别用 volume 相关的 Key，
    /// 那几个在 iOS 上不一定有。
    private func canMove(_ src: URL) -> Bool {
        let root = documents.deletingLastPathComponent().standardizedFileURL.path   // …/<UUID>/
        let p = src.standardizedFileURL.path
        guard p.hasPrefix(root) else { return false }
        // 已经在片库目录里的（重复导入同一个文件）别 move，走拷贝那套的兜底逻辑
        return !p.hasPrefix(videosDir.standardizedFileURL.path + "/")
    }

    // MARK: 拷贝本体

    private func copyStreaming(_ src: URL, to dest: URL, prog: ImportProgress) throws {
        var coordError: NSError?
        var inner: Error?
        let coordinator = NSFileCoordinator()
        coordinator.coordinate(readingItemAt: src, options: .withoutChanges,
                               error: &coordError) { readable in
            do { try copyStream(readable, to: dest, prog: prog) }
            catch { inner = error }
        }
        if let e = inner { throw e }
        if let e = coordError, !fm.fileExists(atPath: dest.path) { throw e }
    }

    private func copyStream(_ src: URL, to dest: URL, prog: ImportProgress) throws {
        fm.createFile(atPath: dest.path, contents: nil)
        guard let reader = try? FileHandle(forReadingFrom: src) else {
            throw NSError(domain: "nv.import", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "读不到源文件"])
        }
        guard let writer = try? FileHandle(forWritingTo: dest) else {
            try? reader.close()
            throw NSError(domain: "nv.import", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "写不进 App 目录"])
        }
        defer { try? reader.close(); try? writer.close() }

        while true {
            let chunk = try reader.read(upToCount: 4 * 1024 * 1024) ?? Data()
            if chunk.isEmpty { break }
            try writer.write(contentsOf: chunk)
            prog.advance(Int64(chunk.count))
        }
    }

    // MARK: 认文件

    private func isDirectory(_ u: URL) -> Bool {
        (try? u.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
    }

    private func byteSize(_ u: URL) -> Int64 {
        if let v = try? u.resourceValues(forKeys: [.fileSizeKey, .totalFileSizeKey]) {
            if let t = v.totalFileSize { return Int64(t) }
            if let s = v.fileSize { return Int64(s) }
        }
        return 0
    }

    private func freeSpace() -> Int64 {
        if let v = try? documents.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let n = v.volumeAvailableCapacityForImportantUsage {
            return Int64(n)
        }
        if let a = try? fm.attributesOfFileSystem(forPath: documents.path),
           let n = a[.systemFreeSize] as? NSNumber {
            return n.int64Value
        }
        return 0
    }

    static func humanSize(_ n: Int64) -> String {
        if n <= 0 { return "0" }
        let g = Double(n) / 1_073_741_824.0
        if g >= 1 { return String(format: "%.1fG", g) }
        let m = Double(n) / 1_048_576.0
        return String(format: "%.0fM", m)
    }

    /// 先看后缀，后缀不认识就读文件头认容器
    private func detectVideoExt(_ u: URL) -> String? {
        let ext = u.pathExtension.lowercased()
        if Self.videoExts.contains(ext) { return ext }
        if let s = LocalLibrary.sniffHead(u) { return s }
        var s: String?
        let c = NSFileCoordinator()
        var err: NSError?
        c.coordinate(readingItemAt: u, options: .withoutChanges, error: &err) { readURL in
            s = LocalLibrary.sniffHead(readURL)
        }
        return s
    }

    /// 读头 64 字节认容器。下载器改过后缀、或网盘给的 .stored 这类，靠它认。
    static func sniffHead(_ u: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: u) else { return nil }
        defer { try? h.close() }
        guard let head = try? h.read(upToCount: 64), head.count >= 8 else { return nil }
        let b = [UInt8](head)

        func text(_ from: Int, _ to: Int) -> String {
            guard from >= 0, to <= b.count, from < to else { return "" }
            return String(bytes: b[from..<to], encoding: .ascii) ?? ""
        }

        if b.count >= 12, text(4, 8) == "ftyp" {
            let brand = text(8, 12)
            if brand.hasPrefix("qt") { return "mov" }
            if brand.hasPrefix("3g") { return "3gp" }
            if brand.hasPrefix("M4V") { return "m4v" }
            return "mp4"
        }
        if b[0] == 0x1A, b[1] == 0x45, b[2] == 0xDF, b[3] == 0xA3 { return "mkv" }
        if text(0, 4) == "RIFF", text(8, 12) == "AVI " { return "avi" }
        if text(0, 3) == "FLV" { return "flv" }
        if text(0, 4) == ".RMF" { return "rmvb" }
        if text(0, 4) == "OggS" { return "ogv" }
        if b[0] == 0x30, b[1] == 0x26, b[2] == 0xB2, b[3] == 0x75 { return "wmv" }
        if b[0] == 0x47 { return "ts" }
        if b[0] == 0x00, b[1] == 0x00, b[2] == 0x01, b[3] == 0xBA { return "mpg" }
        return nil
    }

    private func destName(for src: URL, ext: String) -> String {
        var base = src.deletingPathExtension().lastPathComponent
        if base.isEmpty { base = "video-\(Int(Date().timeIntervalSince1970))" }
        return base + "." + ext
    }

    private func reasonText(_ e: Error) -> String {
        let ns = e as NSError
        if ns.domain == NSCocoaErrorDomain {
            switch ns.code {
            case NSFileReadNoPermissionError: return "没有读权限"
            case NSFileReadNoSuchFileError: return "源文件读不到了（网盘/共享盘断开了？）"
            case NSFileWriteOutOfSpaceError: return "空间不够"
            default: break
            }
        }
        return "没拷进来（\(ns.localizedDescription)）"
    }

    // MARK: - 顺带把同名字幕搬进来

    static let subExts = ["srt", "ass", "ssa", "vtt"]

    /// video.mp4 旁边有 video.srt / video.zh.srt 就一起收，
    /// 这样导完片直接有中文字幕，不用再去播放页手动挑。
    private func copySideSubtitles(for videoSrc: URL) {
        let fmx = FileManager.default
        let base = videoSrc.deletingPathExtension().lastPathComponent
        let dir = videoSrc.deletingLastPathComponent()

        for ext in Self.subExts {
            let names = [base + "." + ext,
                         base + ".zh." + ext, base + ".chs." + ext, base + ".chi." + ext,
                         base + ".zh-CN." + ext, base + ".zh-cn." + ext,
                         base + ".中文." + ext, base + ".简体." + ext]
            for n in names {
                let f = dir.appendingPathComponent(n)
                if fmx.fileExists(atPath: f.path) { stashSubtitle(f, as: n) }
            }
        }

        // 目录里只有唯一一个字幕文件：基本就是这部片的，按视频名改名收下
        if let list = try? fmx.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            let subs = list.filter { Self.subExts.contains($0.pathExtension.lowercased()) }
            if subs.count == 1, let only = subs.first {
                stashSubtitle(only, as: base + "." + only.pathExtension.lowercased())
            }
        }
    }

    private func stashSubtitle(_ src: URL, as name: String) {
        let fmx = FileManager.default
        let destDir = documents.appendingPathComponent("Subtitles", isDirectory: true)
        try? fmx.createDirectory(at: destDir, withIntermediateDirectories: true)
        let dest = destDir.appendingPathComponent(name)
        try? fmx.removeItem(at: dest)
        try? fmx.copyItem(at: src, to: dest)
    }

    private func uniqueDest(for name: String) -> URL {
        var dest = videosDir.appendingPathComponent(name)
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var i = 2
        while fm.fileExists(atPath: dest.path) {
            let n = ext.isEmpty ? "\(base) (\(i))" : "\(base) (\(i)).\(ext)"
            dest = videosDir.appendingPathComponent(n)
            i += 1
        }
        return dest
    }

    // MARK: - 路径

    /// 这些目录是 App 自己用的，不算片子库
    static let internalFolders: Set<String> = ["LocalThumbs", "Subtitles", "bad", "nv-covers"]

    /// 相对 Documents 的路径，用来在界面上告诉你「这部在哪个文件夹」。
    /// 不在 Documents 里（比如用「用夜匣打开」从别的 App 直接播的）就只给文件名。
    static func relativePath(_ url: URL, under root: URL) -> String {
        let base = root.standardizedFileURL.path
        let p = url.standardizedFileURL.path
        if p.hasPrefix(base + "/") { return String(p.dropFirst(base.count + 1)) }
        return url.lastPathComponent
    }

    func relativePath(of item: VideoItem) -> String {
        guard !item.playPath.isEmpty else { return "" }
        return Self.relativePath(URL(fileURLWithPath: item.playPath), under: documents)
    }

    /// 这一部在哪个文件夹里。根目录就写「根目录」，外部文件单独标一下。
    func folderLabel(of item: VideoItem) -> String {
        guard !item.playPath.isEmpty else { return "" }
        let url = URL(fileURLWithPath: item.playPath)
        let base = documents.standardizedFileURL.path
        guard url.standardizedFileURL.path.hasPrefix(base + "/") else {
            return "用夜匣打开（在别的 App 里，删不了）"
        }
        let dir = (relativePath(of: item) as NSString).deletingLastPathComponent
        return dir.isEmpty ? "根目录" : dir
    }

    /// 这个文件是不是在我们自己的目录里（决定能不能删）
    func isInsideApp(_ item: VideoItem) -> Bool {
        guard !item.playPath.isEmpty else { return false }
        let base = documents.standardizedFileURL.path
        return URL(fileURLWithPath: item.playPath).standardizedFileURL.path.hasPrefix(base + "/")
    }

    // MARK: - 删除

    /// 批量删：一次挪走选中的几部，返回删掉多少、腾出多少字节、几个没删成。
    @discardableResult
    func delete(_ list: [VideoItem]) -> (deleted: Int, bytes: Int, failed: Int) {
        var deleted = 0, bytes = 0, failed = 0
        for item in list where item.source == "local" {
            let size = item.sizeBytes
            let path = item.playPath
            guard !path.isEmpty else { failed += 1; continue }
            do {
                try fm.removeItem(at: URL(fileURLWithPath: path))
                deleted += 1
                bytes += size
            } catch {
                failed += 1
            }
            if fm.fileExists(atPath: item.coverPath) {
                try? fm.removeItem(at: URL(fileURLWithPath: item.coverPath))
            }
            thumbTried.remove(item.id)
        }
        refresh()
        return (deleted, bytes, failed)
    }

    func delete(_ item: VideoItem) {
        guard item.source == "local" else { return }
        try? fm.removeItem(at: URL(fileURLWithPath: item.playPath))
        if fm.fileExists(atPath: item.coverPath) {
            try? fm.removeItem(at: URL(fileURLWithPath: item.coverPath))
        }
        thumbTried.remove(item.id)
        refresh()
    }
}
