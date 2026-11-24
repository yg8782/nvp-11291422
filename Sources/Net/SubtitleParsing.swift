import Foundation
import Compression

/// 字幕文本的通用处理：二进制（zip / gzip）-> SRT 文本、ASS 转 SRT、
/// 时间轴与句数统计、网页贴文里那份散字幕收成 SRT。
/// 只做格式转换，不联网、不猜内容。
enum SubtitleParsing {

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
            var raw: Data?
            if method == 0 { raw = comp }
            else if method == 8 { raw = inflate(comp) }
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
