import Foundation
import Combine

/// 本地库的一行：一条本地片，以及它跟片墙对没对上。
struct LocalVaultRow: Identifiable {
    let id: String
    let item: VideoItem
    /// 认出来的番号（认不出是空）
    let code: String
    let bytes: Int
    /// 精确对上：番号相同，或者文件名一模一样
    let firm: Bool
    /// 只是片名里的人名对上了（没番号那批欧美片只能这么对）
    let soft: Bool

    var sizeText: String { LocalVault.sizeText(bytes) }
}

/// 本地库的核算层：占多少、还剩多少、片墙上有哪些本地没有。
///
/// 为什么要单开一层：
///   · 磁盘占用要遍历文件、算容量，不能放在 View 的 body 里；
///   · 跟片墙对比要拿全库比（几千条），每次重绘都算一遍，老 iPad 上直接卡死；
///   · 这几个数还要在「只留本地」模式、设置页、面板里共用一份。
///
/// 对比口径（面板上也照这个说法写，别让人以为「对上了」是猜的）：
///   1. 精确：番号相同（`SSIS-001` / `ssis001` / `ADN-00147` 都算同一个），
///      或者文件名去掉扩展名后一模一样。
///   2. 软对：没番号的（欧美那批）按「片名里的人名」比——
///      `Blacked.26.10.05.Jessi.Rae.XXX.2160p` 和站上「Jessi Rae …」算同一桶。
///      软对单独统计，不混进「确定已存」，因为同一个女优可能有两场戏。
final class LocalVault: ObservableObject {

    static let shared = LocalVault()

    // MARK: - 对外状态

    @Published private(set) var scanning = false
    /// 本地片加起来多少字节
    @Published private(set) var localBytes: Int = 0
    /// 字幕、缩略图、其它文件占的字节
    @Published private(set) var otherBytes: Int = 0
    /// 设备还能用多少（系统给的「可用容量」，含可回收）
    @Published private(set) var freeBytes: Int64 = 0
    @Published private(set) var totalBytes: Int64 = 0

    /// 本地片（带配对结果）
    @Published private(set) var rows: [LocalVaultRow] = []
    /// 片墙上有、本地没有的（已经按番号去过重）
    @Published private(set) var missing: [VideoItem] = []
    /// 缺口总数（missing 只装前 800 条给界面用，数量按真的算）
    @Published private(set) var missingTotal: Int = 0

    @Published private(set) var remoteTotal: Int = 0
    /// 精确对上的片墙条目数
    @Published private(set) var pairedFirm: Int = 0
    /// 只软对上的片墙条目数
    @Published private(set) var pairedSoft: Int = 0
    /// 这次核对的结论（一行字，界面照抄）
    @Published private(set) var note: String = ""

    private let fm = FileManager.default
    private let work = DispatchQueue(label: "nv.localvault", qos: .utility)

    private init() {}

    // MARK: - 格式化

    static func sizeText(_ bytes: Int) -> String {
        guard bytes > 0 else { return "—" }
        let b = Double(bytes)
        let gb = b / 1_073_741_824
        if gb >= 1 { return String(format: "%.2f G", gb) }
        let mb = b / 1_048_576
        if mb >= 1 { return String(format: "%.0f M", mb) }
        return String(format: "%.0f K", b / 1024)
    }

    static func sizeText(_ bytes: Int64) -> String {
        sizeText(Int(min(bytes, Int64(Int.max))))
    }

    // MARK: - 一致性键

    /// 精确键：`c:` + 番号；没番号就用 `t:` + 归一化文件名。
    private static func firmKey(code: String, name: String) -> String {
        let found = JavCode.extract(from: name.isEmpty ? code : name)
        if !found.isEmpty {
            let k = JavCode.matchKey(found)
            if !k.isEmpty { return "c:" + k }
        }
        let norm = plainName(name)
        guard norm.count >= 6 else { return "" }
        return "t:" + String(norm.prefix(64))
    }

    /// 软键：片名里最先出现的两个人名（跳过厂牌和日期数字）。
    ///
    /// 只认「两个词以上」的桶。单个词那种（`ssis`、`bangbros`、`ipx`）根本分辨不出是哪一部片，
    /// 拿它去软对，等于把同一个系列的十几部全说成「已经下过了」——比不做对比更坏。
    private static func softKey(_ name: String) -> String {
        let words = CoverStore.titleTokens(name).filter { !genericWords.contains($0) }
        let bucket = CoverStore.posterBucket(words)
        guard bucket.contains(" "), bucket.count >= 7 else { return "" }
        return bucket
    }

    /// 这些词出现在片名里也不说明是哪一部片，不参与软对
    private static let genericWords: Set<String> = [
        "xxx", "porn", "sex", "video", "net", "org", "full", "new", "hot",
        "raw", "pro", "tv", "part", "vol", "cd", "scene", "clip", "trailer",
        "bonus", "extra", "edit",
    ]

    /// 只留字母数字 + 空格，小写，压空白。用来比「文件名是不是同一个」。
    private static func plainName(_ s: String) -> String {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        let noExt: String
        if let dot = trimmed.lastIndex(of: "."), trimmed.distance(from: trimmed.startIndex, to: dot) > 3 {
            noExt = String(trimmed[..<dot])
        } else {
            noExt = trimmed
        }
        let mapped = noExt.lowercased().map { ch -> Character in
            (ch.isASCII && (ch.isLetter || ch.isNumber)) ? ch : " "
        }
        // 去掉格式 / 版本这类尾巴词，不然同一部片两个封装就成两条
        let junk: Set<String> = ["mp4", "mkv", "mov", "avi", "ts", "m2ts", "webm",
                                 "1080p", "2160p", "720p", "4k", "uhd", "fhd",
                                 "x264", "x265", "h264", "h265", "hevc", "aac", "ac3", "dts"]
        let kept = String(mapped).split(separator: " ").map(String.init).filter { !junk.contains($0) }
        return kept.joined(separator: " ")
    }

    /// 这条片拿哪个名字去认番号：真实文件名 > 片名。
    private static func nameOf(_ item: VideoItem) -> String {
        let f = item.fileName.trimmingCharacters(in: .whitespacesAndNewlines)
        return f.isEmpty ? item.displayTitle : f
    }

    // MARK: - 核对

    /// 主入口。`remote` 传主库（不含本地片）那一批。
    ///
    /// 算一次要把几千条片名的键算出来，所以名字 → (精确键, 软键) 在这儿带一份便签：
    /// 同一个名字只算一次（115 里同一部片常常有三四个来源各一条），
    /// A10X 上这一点差别是「一点就出来」和「转两秒」的区别。
    func refresh(local: [VideoItem], remote: [VideoItem]) {
        let started = Date()
        scanning = true

        var memo: [String: (firm: String, soft: String)] = [:]
        memo.reserveCapacity(remote.count + local.count)

        func keys(name: String, code: String) -> (firm: String, soft: String) {
            let k = name + "\u{1}" + code
            if let hit = memo[k] { return hit }
            let firm = Self.firmKey(code: code, name: name)
            // 认得出番号的就不做软对了：番号已经足够确定，
            // 再加一层「片名人名」只会把同系列的别的片误判成已存。
            let soft = firm.hasPrefix("c:") ? "" : Self.softKey(name)
            let v = (firm: firm, soft: soft)
            memo[k] = v
            return v
        }

        // 1) 本地这一侧：键、体积。顺手记下每条的键，后面回填徽标不用再算一遍。
        var localFirm = Set<String>()
        var localSoft = Set<String>()
        var rowsOut: [LocalVaultRow] = []
        var rowKeys: [String: (firm: String, soft: String)] = [:]
        var totalLocal = 0

        for it in local {
            let name = Self.nameOf(it)
            let k = keys(name: name, code: it.code)
            if !k.firm.isEmpty { localFirm.insert(k.firm) }
            if !k.soft.isEmpty { localSoft.insert(k.soft) }
            rowKeys[it.id] = k
            let bytes = it.sizeBytes
            totalLocal += bytes
            rowsOut.append(LocalVaultRow(id: it.id, item: it,
                                         code: JavCode.extract(from: name),
                                         bytes: bytes, firm: false, soft: false))
        }

        // 2) 片墙这一侧：一条条对，一次遍历同时算出「缺多少」和「片墙这边的键集合」
        var remoteFirm = Set<String>()
        var remoteSoft = Set<String>()
        var seenMiss = Set<String>()
        var miss: [VideoItem] = []
        var missTotal = 0
        var firmHit = 0
        var softHit = 0
        var remoteCount = 0

        for it in remote where it.source != "local" {
            remoteCount += 1
            let name = Self.nameOf(it)
            let k = keys(name: name, code: it.code)
            if !k.firm.isEmpty { remoteFirm.insert(k.firm) }
            if !k.soft.isEmpty { remoteSoft.insert(k.soft) }

            if !k.firm.isEmpty, localFirm.contains(k.firm) {
                firmHit += 1
                continue
            }
            if !k.soft.isEmpty, localSoft.contains(k.soft) {
                softHit += 1
                continue
            }
            // 缺口：同一部片在不同来源各有一条，按身份键去重
            let idKey = k.firm.isEmpty ? (it.identityKey.isEmpty ? it.id : it.identityKey) : k.firm
            if !idKey.isEmpty, !seenMiss.insert(idKey).inserted { continue }
            missTotal += 1
            if miss.count < 800 { miss.append(it) }
        }

        // 3) 本地这一侧回填「对上了没有」：拿刚算好的键去片墙那两份集合里查
        rowsOut = rowsOut.map { row in
            let k = rowKeys[row.id] ?? (firm: "", soft: "")
            return LocalVaultRow(id: row.id, item: row.item, code: row.code, bytes: row.bytes,
                                 firm: !k.firm.isEmpty && remoteFirm.contains(k.firm),
                                 soft: !k.soft.isEmpty && remoteSoft.contains(k.soft))
        }
        rowsOut.sort { $0.bytes > $1.bytes }

        let elapsed = Date().timeIntervalSince(started)
        // 覆盖率只算「确定」那部分：软对是猜的，猜的不能当已存报给人看
        let percent = remoteCount > 0 ? Int((Double(firmHit) / Double(remoteCount)) * 100) : 0

        self.rows = rowsOut
        self.localBytes = totalLocal
        self.missing = miss
        self.missingTotal = missTotal
        self.remoteTotal = remoteCount
        self.pairedFirm = firmHit
        self.pairedSoft = softHit
        let cost = String(format: "%.2f", elapsed)
        self.note = "片墙 \(remoteCount) 部 · 确定对上 \(firmHit) 部（\(percent)%）· 片名软对 \(softHit) 部（单列，不算进覆盖）· 用时 \(cost) 秒"

        // 4) 磁盘：容量和「其它文件」都走后台，别卡住这一帧
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        if let v = try? docs.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey,
                                                      .volumeTotalCapacityKey]) {
            freeBytes = v.volumeAvailableCapacityForImportantUsage ?? 0
            totalBytes = Int64(v.volumeTotalCapacity ?? 0)
        }
        let videoBytes = totalLocal
        work.async { [weak self] in
            let others = Self.directoryBytes(docs) - videoBytes
            DispatchQueue.main.async {
                self?.otherBytes = max(0, others)
                self?.scanning = false
            }
        }
    }

    /// 目录总字节（含子目录）。缩略图、字幕这些小文件全算进去。
    private static func directoryBytes(_ root: URL) -> Int {
        let fm = FileManager.default
        guard let e = fm.enumerator(at: root,
                                    includingPropertiesForKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey,
                                                                 .fileAllocatedSizeKey, .fileSizeKey],
                                    options: [.skipsHiddenFiles]) else { return 0 }
        var total = 0
        for case let u as URL in e {
            guard let v = try? u.resourceValues(forKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey,
                                                          .fileAllocatedSizeKey, .fileSizeKey]),
                  v.isRegularFile == true else { continue }
            total += v.totalFileAllocatedSize ?? v.fileAllocatedSize ?? v.fileSize ?? 0
        }
        return total
    }

    // MARK: - 清单（可复制）

    /// 整个本地库的自查清单，一段纯文字：谁在、谁缺、缺的有多大。
    /// 面板上「复制清单」就是这个——出问题能直接把这段发过来，不用截图。
    func report(localOnlyMode: Bool) -> String {
        var out: [String] = []
        out.append("夜匣 · 本地库自查清单")
        out.append("本地 \(rows.count) 部 · \(Self.sizeText(localBytes))")
        out.append("设备可用 \(Self.sizeText(freeBytes)) / 共 \(Self.sizeText(totalBytes))")
        out.append("字幕与缩略图等 \(Self.sizeText(otherBytes))")
        out.append("只留本地模式：\(localOnlyMode ? "开着" : "关着")")
        out.append(note)
        out.append("")

        let paired = rows.filter { $0.firm || $0.soft }
        let lonely = rows.filter { !$0.firm && !$0.soft }
        out.append("【片墙上也有的】\(paired.count) 部")
        for r in paired.prefix(300) {
            let how = r.firm ? "确定" : "片名软对"
            out.append("  \(r.code.isEmpty ? "—" : r.code)  \(r.item.displayTitle)  \(r.sizeText)  [\(how)]")
        }
        if paired.count > 300 { out.append("  …还有 \(paired.count - 300) 部") }

        out.append("")
        out.append("【只有本地有的】\(lonely.count) 部")
        for r in lonely.prefix(300) {
            out.append("  \(r.code.isEmpty ? "—" : r.code)  \(r.item.displayTitle)  \(r.sizeText)")
        }
        if lonely.count > 300 { out.append("  …还有 \(lonely.count - 300) 部") }

        out.append("")
        out.append("【片墙有、本地没有】\(missingTotal) 部")
        for it in missing.prefix(200) {
            let size = it.sizeBytes > 0 ? "  \(Self.sizeText(it.sizeBytes))" : ""
            out.append("  \(it.code.isEmpty ? "—" : it.code)  \(it.displayTitle)\(size)")
        }
        if missingTotal > 200 { out.append("  …还有 \(missingTotal - 200) 部") }
        return out.joined(separator: "\n")
    }
}
