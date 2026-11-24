import Foundation

/// 「这部片本身的文件到底叫什么」——比对唯一能当依据的那一串。
///
/// 片单里的 title 是站上加工过的（有的被转成小写、有的把画质和组名抹掉、
/// 有的干脆拼成一句中文），拿它去色花堂搜，搜出来的常常不是同一部。
/// 真正靠得住的是网盘里那个文件的真名，所以这里按这个顺序去拿：
///
///   1. 网盘库（挂载过的目录）里挂着这一部 → 节点标题就是文件名
///   2. 站上 115 区条目的 id 本身就是 pickcode → 直接问 115 要这一个文件的名字
///   3. 剩下的按片名里最有辨识度那个词去 115 全盘搜，命中那个文件的名字拿来用
///   4. 都拿不到才退回站上的片名（总比不去比好）
///
/// 结果按 id 记一份，同一部片来回播不会重复去问。
enum CloudRealName {

    @MainActor private static var cache: [String: String] = [:]

    /// 拿本片的真实文件名（带不带扩展名都可能有，`nameTokens` 会自己剥）。
    @MainActor
    static func resolve(item: VideoItem) async -> String {
        let trimmedTitle = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        // 站上自己给了真名（有些条目带了 fname 之类的字段）就用它，省一次往返
        if !item.fileName.isEmpty { return item.fileName }

        let key = item.id.isEmpty ? trimmedTitle : item.id
        if let hit = cache[key], !hit.isEmpty { return hit }

        // 一、网盘库里挂着这一部：节点标题就是文件名
        if !item.id.isEmpty,
           let node = CloudLibrary.shared.nodes.first(where: { $0.id == item.id }),
           !node.title.isEmpty {
            cache[key] = node.title
            return node.title
        }

        // 二、pickcode 在手，直接问 115 这一个文件叫什么
        if let pc = pickcode(item), !pc.isEmpty {
            if let name = await Cloud115.shared.fileName(pickcode: pc), !name.isEmpty {
                cache[key] = name
                return name
            }
        }

        // 三、按片名里最能认人的那个词去全盘搜一遍
        if let name = await searchName(title: trimmedTitle) {
            cache[key] = name
            return name
        }

        // 四、实在没有：用站上的名字（比对时 filename 那套词还是能凑出搜索词）
        return trimmedTitle
    }

    /// 站上 115 区条目：id 就是 pickcode。播放地址里带 pickcode 的也算。
    static func pickcode(_ item: VideoItem) -> String? {
        let id = item.id.trimmingCharacters(in: .whitespacesAndNewlines)
        if item.source == "115", id.count >= 12, id.count <= 20,
           id.allSatisfy({ $0.isLetter || $0.isNumber }) {
            return id
        }
        for raw in [item.playPath, item.embedURL] {
            guard !raw.isEmpty else { continue }
            if let r = raw.range(of: #"[?&]pickcode=([A-Za-z0-9]+)"#, options: .regularExpression) {
                let seg = String(raw[r])
                if let eq = seg.firstIndex(of: "=") {
                    let pc = String(seg[seg.index(after: eq)...])
                    if pc.count >= 12 { return pc }
                }
            }
        }
        return nil
    }

    /// 用片名里最长的那个词搜，再把结果按词命中率挑一个最像的
    private static func searchName(title: String) async -> String? {
        let tokens = SehuaContentMatch.nameTokens(title)
        guard let probe = tokens.max(by: { $0.count < $1.count }), probe.count >= 4 else { return nil }
        guard let hits = try? await Cloud115.shared.searchFiles(keyword: probe, limit: 80),
              !hits.isEmpty else { return nil }
        var bestName = ""
        var bestScore = 0.0
        for f in hits {
            let s = SehuaContentMatch.nameScore(tokens, haystack: f.name)
            if s > bestScore {
                bestScore = s
                bestName = f.name
            }
        }
        return bestScore >= 0.6 ? bestName : nil
    }
}
