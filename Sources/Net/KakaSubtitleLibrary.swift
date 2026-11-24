import Foundation
import UIKit

/// 卡卡字幕组（@kakasp）这类「按季在电报里发字幕文件」的字幕库。
///
/// 为什么不是直接去频道里抓：电报的频道 / 群附件在网页版里根本列不出来
/// （t.me/s/ 只给文字和预览，文件列表要登录客户端才看得到），
/// 所以这里不装能直连，改成一条真能用的路——**一次建库，以后每部自动挂**：
///
/// 1. 你在 115 里建个专门放字幕的目录（卡卡发的字幕存进去就行），
///    App 把这个目录（含子目录两层）里的 .srt/.ass/.ssa/.vtt 全部同步进本机字幕库；
/// 2. 也可以直接从「文件」App 批量导入（分享面板 / 文件里选中多个）；
/// 3. 播放时按片名自动匹配，命中的那条直接挂上，不需要你手动点。
///
/// 同步只拉**还没下过的**那批，断了重来不用从头再下。
@MainActor
final class KakaSubtitleLibrary: ObservableObject {
    static let shared = KakaSubtitleLibrary()

    /// 卡卡字幕组的电报入口：要现拿新发的片/字幕，点这个直接跳进去
    static let channelURL = URL(string: "https://t.me/kakasp")!

    private enum Key {
        static let enabled = "nv.kaka.enabled"
        static let cid = "nv.kaka.cid"
        static let folder = "nv.kaka.folder"
        static let syncedAt = "nv.kaka.syncedAt"
        static let count = "nv.kaka.count"
        static let note = "nv.kaka.note"
    }

    /// 播放时自动挂（关掉就只用你手动导入的）
    @Published var enabled: Bool {
        didSet { UserDefaults.standard.set(enabled, forKey: Key.enabled) }
    }

    /// 115 里放字幕的那个目录
    @Published private(set) var folderCID: String
    @Published private(set) var folderName: String

    @Published private(set) var syncing = false
    @Published private(set) var status: String = ""
    /// 已同步进本机的字幕条数
    @Published private(set) var syncedCount: Int

    private var lastSyncedAt: Date?

    init() {
        let d = UserDefaults.standard
        enabled = d.object(forKey: Key.enabled) as? Bool ?? true
        folderCID = d.string(forKey: Key.cid) ?? ""
        folderName = d.string(forKey: Key.folder) ?? ""
        syncedCount = d.integer(forKey: Key.count)
        let ts = d.double(forKey: Key.syncedAt)
        lastSyncedAt = ts > 0 ? Date(timeIntervalSince1970: ts) : nil
        status = Self.statusText(count: syncedCount, at: lastSyncedAt,
                                 note: d.string(forKey: Key.note) ?? "")
    }

    var hasFolder: Bool { !folderCID.isEmpty && folderCID != "0" }

    func setFolder(cid: String, name: String) {
        folderCID = cid
        folderName = name.isEmpty ? cid : name
        UserDefaults.standard.set(cid, forKey: Key.cid)
        UserDefaults.standard.set(folderName, forKey: Key.folder)
        refreshStatus()
    }

    /// 启动时顺手补一次（十二小时内同步过就不动，省流量也省电）
    func syncIfStale(hours: Double = 12) async {
        guard enabled, hasFolder, !syncing else { return }
        if let at = lastSyncedAt, Date().timeIntervalSince(at) < hours * 3600 { return }
        await sync()
    }

    /// 把字幕目录里的字幕全部同步进本机字幕库
    func sync() async {
        guard !syncing else { return }
        guard hasFolder else {
            note("还没选字幕目录：先在 115 里建个放字幕的文件夹，再点「选字幕目录」")
            return
        }
        syncing = true
        defer { syncing = false }

        let existing = Set(SubtitleStore.all().map { $0.lastPathComponent.lowercased() })
        var added = 0
        var scanned = 0
        var failedDirs = 0

        // 目录本身 + 里面一层子目录（卡卡一般按季/按片分文件夹）
        var queue: [(cid: String, name: String)] = [(folderCID, folderName)]
        var visited = Set<String>()
        var depth = 0

        while !queue.isEmpty, depth < 3, added < 400 {
            depth += 1
            var next: [(cid: String, name: String)] = []
            for dir in queue {
                guard !visited.contains(dir.cid) else { continue }
                visited.insert(dir.cid)
                note("正在同步「\(dir.name)」里的字幕…")

                if let r = try? await Cloud115.shared.listFolder(cid: dir.cid) {
                    for sub in r.folders where !sub.name.hasPrefix(".") {
                        next.append((sub.pickcode, sub.name))
                    }
                } else {
                    failedDirs += 1
                }

                let subs = (try? await Cloud115.shared.listSubtitles(cid: dir.cid)) ?? []
                for f in subs {
                    guard added < 400 else { break }
                    scanned += 1
                    // 115 里的文件名偶尔会带 / : 这类字符，落盘前清掉，不然写不进去
                    let name = f.name
                        .replacingOccurrences(of: "/", with: "_")
                        .replacingOccurrences(of: ":", with: "-")
                    guard !name.isEmpty, !existing.contains(name.lowercased()) else { continue }
                    guard let data = await Cloud115.shared.downloadRaw(pickcode: f.pickcode),
                          !data.isEmpty else { continue }
                    let text = SubtitleSearch.decode(data)
                    guard !text.isEmpty,
                          text.contains("-->") || name.lowercased().hasSuffix(".ass")
                            || name.lowercased().hasSuffix(".ssa") else { continue }
                    let dest = SubtitleStore.subtitleDir.appendingPathComponent(name)
                    do {
                        try text.write(to: dest, atomically: true, encoding: .utf8)
                        added += 1
                    } catch {
                        try? data.write(to: dest)
                        added += 1
                    }
                }
                // 115 会掐频繁请求：每个目录之间歇一下
                try? await Task.sleep(nanoseconds: 350_000_000)
            }
            queue = next
        }

        syncedCount = SubtitleStore.all().filter {
            ["srt", "ass", "ssa", "vtt"].contains($0.pathExtension.lowercased())
        }.count
        lastSyncedAt = Date()
        let d = UserDefaults.standard
        d.set(syncedCount, forKey: Key.count)
        d.set(lastSyncedAt!.timeIntervalSince1970, forKey: Key.syncedAt)

        var tail = added > 0 ? "这次新进来 \(added) 条" : "没有新的字幕"
        if scanned == 0 { tail = "这个目录里没扫到字幕文件" }
        if failedDirs > 0 { tail += "（有 \(failedDirs) 个目录没列出来，稍后再试）" }
        note(tail + " · 本机字幕库共 \(syncedCount) 条")
    }

    /// 从「文件」App 批量导入字幕（一次可以选多个）
    @discardableResult
    func importFiles(_ urls: [URL]) -> Int {
        var ok = 0
        for url in urls {
            if SubtitleStore.importFile(url) != nil { ok += 1 }
        }
        syncedCount = SubtitleStore.all().filter {
            ["srt", "ass", "ssa", "vtt"].contains($0.pathExtension.lowercased())
        }.count
        UserDefaults.standard.set(syncedCount, forKey: Key.count)
        if ok > 0 { note("导进来 \(ok) 条字幕 · 本机字幕库共 \(syncedCount) 条") }
        else { note("字幕没导进来，看看选的是不是 .srt / .ass 文件") }
        return ok
    }

    /// 这个目录里有多少条已经在本机了（用来给设置页显示个数字）
    func rescanCount() {
        syncedCount = SubtitleStore.all().filter {
            ["srt", "ass", "ssa", "vtt"].contains($0.pathExtension.lowercased())
        }.count
    }

    private func refreshStatus() {
        status = Self.statusText(count: syncedCount, at: lastSyncedAt,
                                 note: UserDefaults.standard.string(forKey: Key.note) ?? "")
    }

    private func note(_ s: String) {
        status = s
        UserDefaults.standard.set(s, forKey: Key.note)
    }

    private static func statusText(count: Int, at: Date?, note: String) -> String {
        if !note.isEmpty { return note }
        guard count > 0 else { return "字幕库还是空的：选一个 115 字幕目录，或者从文件里导入" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "MM-dd HH:mm"
        if let at = at {
            return "本机字幕库 \(count) 条 · 上次同步 \(f.string(from: at))"
        }
        return "本机字幕库 \(count) 条"
    }
}
