import Foundation
import Compression

/// 字幕文本的通用处理：二进制（zip / gzip）-> SRT 文本、ASS 转 SRT、
/// 时间轴与句数统计、网页贴文里那份散字幕收成 SRT。
/// 只做格式转换，不联网、不猜内容。
enum SubtitleParsing {

    /// 加密字幕包要用的密码。
    ///
    /// 有些站给的字幕是加了密的 zip（里面就一个 srt）。密码跟「站点配置 → 字幕包解压密码」走，
    /// 换站换密码只改配置，不用重装。用户给的那个是 98t.la 那套。
    static var archivePasswords: [String] {
        var out = SiteConfig.values("subtitle.zipPassword")
        out.append(contentsOf: ["98t.la@4YoZgmo79s", "www.98t.la@4YoZgmo79s"])
        var seen = Set<String>()
        return out.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// 按包里那个 srt 的文件名反推密码。
    ///
    /// 站上的加密包密码是有规律的：`www.98t.la@` + 系列 + 年月日（六位）。
    /// 用户给的第二个例子就是 `www.98t.la@Milfy251022`，对应 `milfy.25.10.22.…`。
    /// 所以拿到包先自己推一遍，不用一个个来问密码。
    static func archivePasswords(forEntry name: String) -> [String] {
        var out = archivePasswords
        let lower = name.lowercased()
        let series: [(String, String)] = [
            ("milfty", "Milfy"), ("milfy", "Milfy"), ("vixen", "Vixen"),
            ("deeper", "Deeper"), ("tushy", "Tushy"), ("blacked", "Blacked"),
            ("wifey", "Wifey"),
        ]
        for (pat, cap) in series {
            guard let r = lower.range(of: pat) else { continue }
            if let d = yymmdd(String(lower[r.upperBound...])) {
                out.append("www.98t.la@\(cap)\(d)")
                out.append("98t.la@\(cap)\(d)")
                out.append("www.98t.la@\(cap.lowercased())\(d)")
            }
            break
        }
        var seen = Set<String>()
        return out.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// 从文件名里捞年月日，拼成 `251022` 这种六位。认 `25.10.22` / `25-10-22` / `251022`。
    private static func yymmdd(_ tail: String) -> String? {
        var digits = ""
        var groups: [String] = []
        for ch in tail {
            if ch.isNumber { digits.append(ch) }
            else if !digits.isEmpty { groups.append(digits); digits = "" }
            if groups.count == 3 { break }
        }
        if !digits.isEmpty, groups.count < 3 { groups.append(digits) }
        if groups.count >= 3, groups[0].count == 2, groups[1].count == 2, groups[2].count == 2 {
            return groups[0] + groups[1] + groups[2]
        }
        // 连写形态：251022
        if let g = groups.first, g.count == 6 { return g }
        return nil
    }

    // MARK: - 字幕文本

    /// 二进制 -> SRT 文本。认 zip 包里的 srt/ass、认直接的 srt/ass，别的（rar 之类）一律不碰。
    static func subtitleText(from data: Data) -> String? {
        guard data.count > 100 else { return nil }
        let head = [UInt8](data.prefix(4))
        var raw: Data? = data
        if head.count >= 2, head[0] == 0x50, head[1] == 0x4b {          // PK.. zip
            raw = unzipFirstSubtitle(data)
        } else if head.count >= 4, head[0] == 0x52, head[1] == 0x61,
                  head[2] == 0x72, head[3] == 0x21 {                    // Rar! 不支持
            return nil
        } else if head.count >= 2, head[0] == 0x1f, head[1] == 0x8b {   // gzip
            raw = gunzip(data)
        }
        guard let d = raw, d.count > 100 else { return nil }
        guard var text = decodeText(d) else { return nil }
        if text.contains("[Events]") || text.contains("[Script Info]") {
            text = assToSRT(text)
        }
        text = tidySRT(text)
        guard text.contains("-->") else { return nil }
        return text
    }

    /// 字幕的时间轴：末句结束时间 / 首句开始时间（打分要用）
    static func range(_ srt: String) -> (start: Double, end: Double) {
        var first = -1.0, last = 0.0
        for line in srt.split(separator: "\n") where line.contains("-->") {
            let parts = line.components(separatedBy: "-->")
            guard parts.count == 2 else { continue }
            let a = clock(String(parts[0]))
            let b = clock(String(parts[1]))
            if first < 0, a > 0 { first = a }
            if b > last { last = b }
        }
        return (first < 0 ? 0 : first, last)
    }

    static func cueCount(_ srt: String) -> Int {
        srt.split(separator: "\n").filter { $0.contains("-->") }.count
    }

    private static func clock(_ raw: String) -> Double {
        let s = raw.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: ",", with: ".")
        let parts = s.split(separator: ":")
        guard parts.count >= 3 else { return 0 }
        let h = Double(parts[0]) ?? 0
        let m = Double(parts[1]) ?? 0
        let sec = Double(parts[2].split(separator: " ").first.map(String.init) ?? "0") ?? 0
        return h * 3600 + m * 60 + sec
    }

    // MARK: - 编码

    private static func decodeText(_ data: Data) -> String? {
        if let s = String(data: data, encoding: .utf8), !s.isEmpty { return s }
        for enc in [gb18030, big5, .utf16, .utf16LittleEndian] {
            if let s = String(data: data, encoding: enc), !s.isEmpty { return s }
        }
        return String(data: data, encoding: .isoLatin1)
    }

    private static var gb18030: String.Encoding {
        let cf = CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        return String.Encoding(rawValue: cf)
    }

    private static var big5: String.Encoding {
        let cf = CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.big5.rawValue))
        return String.Encoding(rawValue: cf)
    }

    // MARK: - ASS -> SRT

    private static func assToSRT(_ text: String) -> String {
        func stamp(_ t: String) -> String? {
            // 0:00:12.34 -> 00:00:12,340
            let s = t.trimmingCharacters(in: .whitespaces)
            let parts = s.split(separator: ":")
            guard parts.count == 3 else { return nil }
            guard let h = Double(parts[0]), let m = Double(parts[1]) else { return nil }
            let secParts = parts[2].split(separator: ".")
            let sec = Double(secParts.first.map(String.init) ?? "0") ?? 0
            var cs = 0.0
            if secParts.count > 1 {
                let frac = String(secParts[1])
                cs = (Double(frac) ?? 0) / pow(10, Double(frac.count))
            }
            let total = h * 3600 + m * 60 + sec + cs
            let hh = Int(total) / 3600
            let mm = (Int(total) % 3600) / 60
            let ss = Int(total) % 60
            let ms = Int((total - Double(Int(total))) * 1000)
            return String(format: "%02d:%02d:%02d,%03d", hh, mm, ss, ms)
        }
        var out: [String] = []
        var idx = 0
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine).trimmingCharacters(in: .whitespaces)
            guard line.lowercased().hasPrefix("dialogue:") else { continue }
            var body = String(line.dropFirst("dialogue:".count))
            // 前 9 个字段是固定格式，正文从第 10 个开始
            var fields: [String] = []
            for _ in 0..<9 {
                guard let comma = body.firstIndex(of: ",") else { break }
                fields.append(String(body[body.startIndex..<comma]))
                body = String(body[body.index(after: comma)...])
            }
            guard fields.count >= 9, let a = stamp(fields[1]), let b = stamp(fields[2]) else { continue }
            var bodyText = body
            // 去掉 {\pos(..)} 这类样式指令
            while let l = bodyText.range(of: "{\\"), let r = bodyText.range(of: "}", range: l.upperBound..<bodyText.endIndex) {
                bodyText.removeSubrange(l.lowerBound..<r.upperBound)
            }
            bodyText = bodyText.replacingOccurrences(of: "\\N", with: "\n")
                .replacingOccurrences(of: "\\n", with: "\n")
                .replacingOccurrences(of: "\\h", with: " ")
            let clean = bodyText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { continue }
            idx += 1
            out.append("\(idx)")
            out.append("\(a) --> \(b)")
            out.append(clean)
            out.append("")
        }
        return out.joined(separator: "\n")
    }

    // MARK: - SRT 整理

    private static func tidySRT(_ raw: String) -> String {
        var s = raw
        if s.hasPrefix("\u{feff}") { s.removeFirst() }
        s = s.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        s = s.replacingOccurrences(of: #"<[^>]{1,40}>"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: "&nbsp;", with: " ")
        while s.contains("\n\n\n") { s = s.replacingOccurrences(of: "\n\n\n", with: "\n\n") }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 把网页里贴的字幕文本收成 SRT（去掉行号/html、压掉多余空行）
    static func srtFromLooseText(_ raw: String) -> String {
        var s = raw.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        s = s.replacingOccurrences(of: #"<[^>]{1,40}>"#, with: "", options: .regularExpression)
        var lines: [String] = []
        for line in s.split(separator: "\n", omittingEmptySubsequences: false) {
            let t = String(line).replacingOccurrences(of: "\u{00a0}", with: " ")
                .trimmingCharacters(in: .whitespaces)
            lines.append(t)
        }
        var out: [String] = []
        var i = 0
        while i < lines.count {
            let t = lines[i]
            if t.contains("-->") {
                out.append(t)
                i += 1
                while i < lines.count, !lines[i].contains("-->"), Int(lines[i]) == nil, !lines[i].isEmpty {
                    out.append(lines[i])
                    i += 1
                }
                out.append("")
            } else {
                i += 1
            }
        }
        return out.joined(separator: "\n")
    }

    // MARK: - zip / gzip

    /// 极简 zip 读取：只认 store / deflate，挑包里第一个 .srt（没有就 .ass）。
    static func unzipFirstSubtitle(_ data: Data) -> Data? {
        let b = [UInt8](data)
        guard b.count > 30 else { return nil }
        var eocd = -1
        var i = b.count - 22
        let floor = max(0, b.count - 66_000)
        while i >= floor {
            if b[i] == 0x50, b[i + 1] == 0x4b, b[i + 2] == 0x05, b[i + 3] == 0x06 {
                eocd = i
                break
            }
            i -= 1
        }
        guard eocd >= 0, eocd + 22 <= b.count else { return nil }
        func u16(_ o: Int) -> Int {
            guard o + 1 < b.count else { return 0 }
            return Int(b[o]) | (Int(b[o + 1]) << 8)
        }
        func u32(_ o: Int) -> Int {
            guard o + 3 < b.count else { return 0 }
            return Int(b[o]) | (Int(b[o + 1]) << 8) | (Int(b[o + 2]) << 16) | (Int(b[o + 3]) << 24)
        }
        let total = u16(eocd + 10)
        var p = u32(eocd + 16)
        var fallback: Data?
        var tried = 0
        for _ in 0..<total {
            tried += 1
            if tried > 200 { break }
            guard p + 46 <= b.count, b[p] == 0x50, b[p + 1] == 0x4b,
                  b[p + 2] == 0x01, b[p + 3] == 0x02 else { break }
            let method = u16(p + 10)
            let flag = u16(p + 8)
            let crcField = u32(p + 16)
            let csize = u32(p + 20)
            let nlen = u16(p + 28)
            let elen = u16(p + 30)
            let clen = u16(p + 32)
            let lho = u32(p + 42)
            guard p + 46 + nlen <= b.count else { break }
            let nameBytes = Array(b[(p + 46)..<(p + 46 + nlen)])
            let name = String(bytes: nameBytes, encoding: .utf8) ?? ""
            p = p + 46 + nlen + elen + clen
            let lower = name.lowercased()
            let isSRT = lower.hasSuffix(".srt")
            let isASS = lower.hasSuffix(".ass") || lower.hasSuffix(".ssa")
            guard isSRT || isASS else { continue }
            guard lho + 30 <= b.count, b[lho] == 0x50, b[lho + 1] == 0x4b,
                  b[lho + 2] == 0x03, b[lho + 3] == 0x04 else { continue }
            let lnlen = u16(lho + 26)
            let lelen = u16(lho + 28)
            let start = lho + 30 + lnlen + lelen
            guard csize > 0, start + csize <= b.count else { continue }
            let comp = Data(b[start..<(start + csize)])
            // 加了密的条目：flag bit0 置位，密文前面多 12 字节的校验头。
            // 站上那套字幕包就是这么给的，密码从「站点配置 → 字幕包解压密码」取。
            let encrypted = (flag & 0x01) != 0
            var comps: [Data] = []
            if encrypted {
                let crcCheck: Int? = (flag & 0x08) == 0 ? crcField : nil
                for pw in archivePasswords(forEntry: name) {
                    if let plain = ZipCrypto.decrypt(comp, password: pw, crc32: crcCheck) { comps.append(plain) }
                }
            } else {
                comps.append(comp)
            }
            var raw: Data?
            for c in comps {
                if method == 0 { raw = c }
                else if method == 8 { raw = inflate(c) }
                if let d = raw, d.count > 100 { break }
                raw = nil
            }
            guard let d = raw, d.count > 100 else { continue }
            if isSRT { return d }
            if fallback == nil { fallback = d }
        }
        return fallback
    }

    private static func inflate(_ data: Data) -> Data? {
        let src = [UInt8](data)
        var cap = max(src.count * 8, 64 * 1024)
        for _ in 0..<6 {
            var out = [UInt8](repeating: 0, count: cap)
            let n = out.withUnsafeMutableBufferPointer { dst -> Int in
                data.withUnsafeBytes { raw -> Int in
                    guard let d = dst.baseAddress,
                          let s = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                    return compression_decode_buffer(d, cap, s, src.count, nil, COMPRESSION_ZLIB)
                }
            }
            if n > 0 { return Data(out[0..<n]) }
            cap *= 4
        }
        return nil
    }

    private static func gunzip(_ data: Data) -> Data? {
        let bytes = [UInt8](data)
        guard bytes.count > 18, bytes[0] == 0x1f, bytes[1] == 0x8b else { return nil }
        let flg = bytes[3]
        var i = 10
        if flg & 0x04 != 0 {
            guard i + 1 < bytes.count else { return nil }
            let xlen = Int(bytes[i]) | (Int(bytes[i + 1]) << 8)
            i += 2 + xlen
        }
        if flg & 0x08 != 0 { while i < bytes.count && bytes[i] != 0 { i += 1 }; i += 1 }
        if flg & 0x10 != 0 { while i < bytes.count && bytes[i] != 0 { i += 1 }; i += 1 }
        if flg & 0x02 != 0 { i += 2 }
        guard i < bytes.count - 8 else { return nil }
        let body = Data(bytes[i..<(bytes.count - 8)])
        return inflate(body)
    }
}

/// 传统 ZipCrypto（PKWARE 加密）解密。
///
/// 只做这一种：站上那套加密字幕包用的就是它（method 仍是 8 的 deflate，
/// 只是前面套了一层自己滚的异或流）。AES 那种（method 99）不认，直接放弃。
enum ZipCrypto {

    private static let table: [UInt32] = {
        var t = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) == 1 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
            }
            t[i] = c
        }
        return t
    }()

    private static func update(_ k0: inout UInt32, _ k1: inout UInt32, _ k2: inout UInt32, _ byte: UInt8) {
        k0 = table[Int((k0 ^ UInt32(byte)) & 0xff)] ^ (k0 >> 8)
        k1 = (k1 &+ (k0 & 0xff)) &* 134775813 &+ 1
        k2 = table[Int((k2 ^ (k1 >> 24)) & 0xff)] ^ (k2 >> 8)
    }

    private static func streamByte(_ k2: UInt32) -> UInt8 {
        let temp = k2 | 2
        return UInt8(((temp &* (temp ^ 1)) >> 8) & 0xff)
    }

    /// 解一条加密条目。密码不对（或不是这种加密）返回 nil。
    /// `crc32` 给了就核校验头最后一个字节；没给（流式写入的 zip）只靠能不能解压来判。
    static func decrypt(_ blob: Data, password: String, crc32: Int?) -> Data? {
        guard !password.isEmpty, blob.count > 12 else { return nil }
        var k0: UInt32 = 0x12345678
        var k1: UInt32 = 0x23456789
        var k2: UInt32 = 0x34567890
        for c in [UInt8](password.utf8) { update(&k0, &k1, &k2, c) }
        var out = [UInt8]()
        out.reserveCapacity(blob.count)
        for (i, c) in [UInt8](blob).enumerated() {
            let b = c ^ streamByte(k2)
            update(&k0, &k1, &k2, b)
            out.append(b)
            if i == 11, let crc = crc32 {
                let want = UInt8((crc >> 24) & 0xff)
                // 校验位不符就当密码不对，省得拿一堆乱码去 inflate
                if b != want && b != 0x00 { return nil }
            }
        }
        guard out.count > 12 else { return nil }
        return Data(out[12...])
    }
}
