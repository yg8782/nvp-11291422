import Foundation
import UIKit

/// 一类可清理的东西。
///
/// 原则：**只收 App 自己的东西，而且尽量都是能自动长回来的**。
/// 片子（Documents 里的视频文件）永远不进这个清单——那是你花时间下回来的，
/// 清理跟删片是两件事，别在同一个按钮里混着办。
struct CleanItem: Identifiable, Equatable {
    let id: String
    let title: String
    /// 一句话说清「这是什么、删了会怎样」
    let detail: String
    let bytes: Int
    let count: Int
    /// 扫描完默认就勾上的（纯垃圾）；需要联网或耗时才长回来的默认不勾
    let onByDefault: Bool
    /// 具体要删的文件
    let urls: [URL]
    /// 清完之后要做的复位（比如让封面层丢掉内存里那份）
    let aftercare: CleanAftercare
    /// 数量后面那个量词（「个文件」/「个空目录」）
    let unit: String

    var sizeText: String { LocalVault.sizeText(bytes) }
    var isEmpty: Bool { urls.isEmpty }
}

enum CleanAftercare: Equatable {
    case none
    /// 封面缓存清了：内存里那批位图一起丢，下次滑到重新读/重新下
    case coverCache
    /// 本地片缩略图清了：把「试过了」的记录清掉，回去自己重新截
    case localThumbs
}

/// 清理面板背后的扫描 / 删除。
///
/// 为什么单独一层：扫一遍要遍历上千个小文件，放 View 的 body 里必卡；
/// 而且这份数字要在「本地库」入口卡片和面板里共用。
final class StorageCleaner: ObservableObject {

    static let shared = StorageCleaner()

    @Published private(set) var scanning = false
    @Published private(set) var cleaning = false
    @Published private(set) var items: [CleanItem] = []
    @Published private(set) var scannedAt: Date?
    /// 上一次清出多少（面板顶部那行大字）
    @Published private(set) var lastFreed: Int = 0

    private let fm = FileManager.default
    private let queue = DispatchQueue(label: "nv.clean", qos: .utility)

    private init() {}

    /// 能自动恢复的那几类的合计（入口卡片上那行小字用它）
    var cacheTotal: Int {
        items.filter { $0.onByDefault }.reduce(0) { $0 + $1.bytes }
    }

    var allTotal: Int {
        items.reduce(0) { $0 + $1.bytes }
    }

    // MARK: - 扫描

    /// force = false 时，20 秒内扫过的结果直接用，别每次进面板都重扫一遍。
    func scan(force: Bool = false) {
        if scanning { return }
        if !force, let t = scannedAt, Date().timeIntervalSince(t) < 20 { return }
        scanning = true
        queue.async { [weak self] in
            guard let self else { return }
            let out = self.build()
            DispatchQueue.main.async {
                self.items = out
                self.scannedAt = Date()
                self.scanning = false
            }
        }
    }

    private func build() -> [CleanItem] {
        var out: [CleanItem] = []

        // 1) 封面缓存（Caches/nv-covers）：片墙那些卡片图存在本机的那一份
        let coverDir = ImageStore.shared.diskCacheDirectory
        let coverFiles = files(in: coverDir)
        out.append(CleanItem(id: "covers",
                             title: "封面缓存",
                             detail: "片墙卡片图存在本机的那一份。删了不丢东西，下次滑到会重新下（要联网）。",
                             bytes: size(of: coverFiles),
                             count: coverFiles.count,
                             onByDefault: true,
                             urls: coverFiles,
                             aftercare: .coverCache,
                             unit: "个文件"))

        // 2) 本地片缩略图：按「还有没有这部片」拆成有效 / 孤儿两份，不重叠
        let thumbDir = LocalLibrary.shared.thumbsDir
        let thumbFiles = files(in: thumbDir)
        let aliveKeys = Set(LocalLibrary.shared.items.map {
            LocalLibrary.stableKey($0.playPath) + ".jpg"
        })
        var alive: [URL] = []
        var orphan: [URL] = []
        for u in thumbFiles {
            if aliveKeys.contains(u.lastPathComponent) { alive.append(u) } else { orphan.append(u) }
        }
        out.append(CleanItem(id: "orphanThumbs",
                             title: "孤儿缩略图",
                             detail: "片子已经删了，封面截图还留在这儿的那批。纯垃圾，删了不心疼。",
                             bytes: size(of: orphan),
                             count: orphan.count,
                             onByDefault: true,
                             urls: orphan,
                             aftercare: .none,
                             unit: "个文件"))
        out.append(CleanItem(id: "thumbs",
                             title: "本地片缩略图",
                             detail: "本地片的封面截图。删了不丢东西，回到本地库会自动重新截（不联网，但会费点时间）。",
                             bytes: size(of: alive),
                             count: alive.count,
                             onByDefault: false,
                             urls: alive,
                             aftercare: .localThumbs,
                             unit: "个文件"))

        // 3) 在线字幕缓存（Caches/nv-shtsub）
        let subCacheDir = caches.appendingPathComponent("nv-shtsub", isDirectory: true)
        let subFiles = files(in: subCacheDir)
        out.append(CleanItem(id: "subCache",
                             title: "在线字幕缓存",
                             detail: "从字幕站下来的那份。删了下次播同一部要重新下一次（要联网）。",
                             bytes: size(of: subFiles),
                             count: subFiles.count,
                             onByDefault: false,
                             urls: subFiles,
                             aftercare: .none,
                             unit: "个文件"))

        // 4) 坏字幕隔离区：加载失败的字幕会被挪到这里，留着只是占地方
        let badDir = LocalLibrary.shared.documents
            .appendingPathComponent("Subtitles", isDirectory: true)
            .appendingPathComponent("bad", isDirectory: true)
        let badFiles = files(in: badDir)
        out.append(CleanItem(id: "badSubs",
                             title: "坏字幕隔离区",
                             detail: "加载失败被挪进来的字幕。已经是坏的了，留着没用。",
                             bytes: size(of: badFiles),
                             count: badFiles.count,
                             onByDefault: true,
                             urls: badFiles,
                             aftercare: .none,
                             unit: "个文件"))

        // 5) 临时文件：只收 tmp 里 nv- 开头的（播放器截图探针、临时字幕预览）
        let tmpDir = fm.temporaryDirectory
        let tmpFiles = files(in: tmpDir).filter { $0.lastPathComponent.hasPrefix("nv-") }
        out.append(CleanItem(id: "tmp",
                             title: "临时文件",
                             detail: "播放时量黑边截的那几帧、临时挂的预览字幕。都是用完就该走的。",
                             bytes: size(of: tmpFiles),
                             count: tmpFiles.count,
                             onByDefault: true,
                             urls: tmpFiles,
                             aftercare: .none,
                             unit: "个文件"))

        // 6) 空文件夹：只清 Documents 里空掉的那层，App 自己用的几个目录不动
        let empties = emptyDirs()
        out.append(CleanItem(id: "emptyDirs",
                             title: "空文件夹",
                             detail: "片子删完之后空下来的那层目录。只清空的，里面有东西一律不动。",
                             bytes: 0,
                             count: empties.count,
                             onByDefault: true,
                             urls: empties,
                             aftercare: .none,
                             unit: "个空目录"))

        return out
    }

    // MARK: - 清理

    /// 删掉挑中的那几类，返回腾出多少、删掉几个文件、几个没删成。
    /// 片子在的目录一律不碰；每一类删完顺手把对应那层的缓存复位。
    func clean(_ picked: [CleanItem]) async -> (freed: Int, ok: Int, failed: Int) {
        await withCheckedContinuation { (cont: CheckedContinuation<(freed: Int, ok: Int, failed: Int), Never>) in
            queue.async { [weak self] in
                guard let self else {
                    cont.resume(returning: (0, 0, 0))
                    return
                }
                var freed = 0, ok = 0, failed = 0
                var needCoverReset = false
                var needThumbReset = false

                for item in picked {
                    for u in item.urls {
                        do {
                            try self.fm.removeItem(at: u)
                            ok += 1
                        } catch {
                            failed += 1
                        }
                    }
                    freed += item.bytes
                    if item.aftercare == .coverCache { needCoverReset = true }
                    if item.aftercare == .localThumbs { needThumbReset = true }
                }

                // 删完重新扫一遍：面板上的数字要跟着变，不能还挂着旧值
                let fresh = self.build()
                DispatchQueue.main.async {
                    self.items = fresh
                    self.scannedAt = Date()
                    if needCoverReset { ImageStore.shared.trimMemory() }
                    if needThumbReset { LocalLibrary.shared.rebuildThumbs() }
                    self.closing = false
                    self.lastFreed = freed
                    cont.resume(returning: (freed, ok, failed))
                }
            }
        }
    }

    /// 清理进行中（界面用它把按钮变成转圈）
    @Published private(set) var closing = false

    func markClosing() { closing = true }

    // MARK: - 文件工具

    private var caches: URL {
        fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    }

    private func files(in dir: URL) -> [URL] {
        let keys: [URLResourceKey] = [.isRegularFileKey]
        guard let e = fm.enumerator(at: dir,
                                    includingPropertiesForKeys: keys,
                                    options: [.skipsHiddenFiles]) else { return [] }
        var out: [URL] = []
        for case let u as URL in e {
            if (try? u.resourceValues(forKeys: Set(keys)))?.isRegularFile == true {
                out.append(u)
            }
        }
        return out
    }

    private func size(of urls: [URL]) -> Int {
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey]
        var total = 0
        for u in urls {
            guard let v = try? u.resourceValues(forKeys: keys) else { continue }
            total += v.totalFileAllocatedSize ?? v.fileAllocatedSize ?? v.fileSize ?? 0
        }
        return total
    }

    /// Documents 里空掉的叶子目录，深的先删。
    private func emptyDirs() -> [URL] {
        let root = LocalLibrary.shared.documents
        let skip = LocalLibrary.internalFolders
        guard let e = fm.enumerator(at: root,
                                    includingPropertiesForKeys: [.isDirectoryKey],
                                    options: [.skipsHiddenFiles]) else { return [] }
        var out: [URL] = []
        for case let u as URL in e {
            guard (try? u.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { continue }
            let name = u.lastPathComponent
            if skip.contains(name) { continue }
            // Subtitles 整个目录都是数据（放进去的字幕、en/ 里的机翻底稿），
            // 空不空的都不归清理管，别闯进去删目录
            if u.path.contains("/Subtitles/") { continue }
            // 只收空的；有东西的不动（哪怕里面全是子目录，也留给子目录那一层处理）
            let kids = (try? fm.contentsOfDirectory(atPath: u.path)) ?? []
            if kids.isEmpty { out.append(u) }
        }
        // 深的先删，不然父目录删完子目录就成孤儿了
        return out.sorted { $0.path.count > $1.path.count }
    }
}
