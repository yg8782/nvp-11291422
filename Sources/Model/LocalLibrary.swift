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

    private init() {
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

    func refresh() {
        guard !scanning else { return }
        scanning = true
        defer { scanning = false }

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

        var seen = Set<String>()
        var out: [VideoItem] = []
        for u in found {
            guard let it = VideoItem(local: u, thumb: thumbPath(for: u).path) else { continue }
            guard seen.insert(it.id).inserted else { continue }
            out.append(it)
        }
        out.sort { $0.date > $1.date }
        items = out

        // 缺封面的后台补，补完再刷一次
        let need = out.filter { !fm.fileExists(atPath: $0.coverPath) }
        for it in need {
            guard !thumbPending.contains(it.id), !thumbTried.contains(it.id) else { continue }
            thumbPending.insert(it.id)
            thumbTried.insert(it.id)
            let url = URL(fileURLWithPath: it.playPath)
            let dest = URL(fileURLWithPath: it.coverPath)
            thumbQueue.async { [weak self] in
                Self.makeThumb(video: url, to: dest)
                DispatchQueue.main.async {
                    self?.thumbPending.remove(it.id)
                    self?.refresh()
                }
            }
        }
    }

    private func thumbPath(for video: URL) -> URL {
        thumbsDir.appendingPathComponent(Self.stableKey(video.path) + ".jpg")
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

    /// 从「文件」App / 其它 App 选进来的文件，拷进 App 自己的目录（外部目录一拔就找不到）
    @discardableResult
    func importURLs(_ urls: [URL]) -> (added: Int, failed: Int) {
        var added = 0, failed = 0
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }

            if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                // 选了整个文件夹：里面的视频全搬进来
                if let e = fm.enumerator(at: url, includingPropertiesForKeys: nil,
                                         options: [.skipsHiddenFiles]) {
                    for case let f as URL in e where Self.videoExts.contains(f.pathExtension.lowercased()) {
                        if copyIn(f) {
                            added += 1
                            copySideSubtitles(for: f)
                        } else { failed += 1 }
                    }
                }
                continue
            }
            guard Self.videoExts.contains(url.pathExtension.lowercased()) else {
                failed += 1
                continue
            }
            if copyIn(url) {
                added += 1
                copySideSubtitles(for: url)
            } else { failed += 1 }
        }
        refresh()
        return (added, failed)
    }

    private func copyIn(_ src: URL) -> Bool {
        let dest = uniqueDest(for: src.lastPathComponent)
        do {
            try fm.copyItem(at: src, to: dest)
            return true
        } catch {
            // 跨盘拷贝有时要先读数据
            if let data = try? Data(contentsOf: src, options: .mappedIfSafe) {
                return (try? data.write(to: dest)) != nil
            }
            return false
        }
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
