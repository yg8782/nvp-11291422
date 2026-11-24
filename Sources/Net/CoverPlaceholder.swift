import Foundation
import UIKit

/// 没有官方海报时的品牌占位卡。
///
/// 以前这一档是从 115 里抓一帧视频当封面：要拿登录态去调播放接口（一次开 App
/// 最多 90 次），抽出来的帧又糊、比例又乱，一屏里掺着官方海报、listing 图、
/// 视频截图三种东西，看着就是参差不齐。
///
/// 现在不碰 115 了：抓不到官方图就画一张同风格的卡——暗黑金底、片商名、
/// 片名、日期。整齐、能一眼认出是哪部片，也不会把 A 片的图贴到 B 片上。
enum CoverPlaceholder {

    /// 卡片尺寸跟站点那批封面一致（2:3），客户端存盘时还会再缩一次
    static let size = CGSize(width: 480, height: 720)

    /// 一条片子的占位卡。studio / sceneTitle / date 都从片名里就地拆。
    static func card(title: String, studioHint: String = "", dateHint: String = "") -> UIImage {
        let studio = name(from: studioHint.isEmpty ? title : studioHint + " " + title)
        let scene = sceneTitle(title, studio: studio)
        let date = dateHint.isEmpty ? dateOf(title) : dateHint
        return draw(studio: studio, scene: scene, date: date)
    }

    // MARK: - 画

    static func draw(studio: String, scene: String, date: String) -> UIImage {
        let w = size.width, h = size.height
        let fmt = UIGraphicsImageRendererFormat.default()
        fmt.scale = 1
        fmt.opaque = true
        return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            let cg = ctx.cgContext

            // 竖向渐变底（够亮，别让「纯色占位」那条判据把它当空图丢掉）
            let colors = [UIColor(red: 0.149, green: 0.129, blue: 0.102, alpha: 1).cgColor,
                          UIColor(red: 0.251, green: 0.216, blue: 0.165, alpha: 1).cgColor] as CFArray
            if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                     colors: colors, locations: [0, 1]) {
                cg.drawLinearGradient(grad, start: .zero, end: CGPoint(x: 0, y: h), options: [])
            } else {
                UIColor(red: 0.19, green: 0.17, blue: 0.14, alpha: 1).setFill()
                cg.fill(CGRect(origin: .zero, size: size))
            }

            // 斜向细纹：整张不至于太平，卡片上也有一点质感
            cg.setStrokeColor(UIColor(white: 1, alpha: 0.035).cgColor)
            cg.setLineWidth(1)
            var x = -h
            while x < w {
                cg.move(to: CGPoint(x: x, y: h))
                cg.addLine(to: CGPoint(x: x + h, y: 0))
                cg.strokePath()
                x += 26
            }

            let gold = UIColor(red: 0.92, green: 0.78, blue: 0.46, alpha: 1)
            let goldDim = UIColor(red: 0.59, green: 0.48, blue: 0.24, alpha: 1)
            let cream = UIColor(red: 0.91, green: 0.89, blue: 0.83, alpha: 1)
            let muted = UIColor(red: 0.69, green: 0.64, blue: 0.56, alpha: 1)

            // 双层细框
            goldDim.setStroke()
            let outer = UIBezierPath(rect: CGRect(x: 18, y: 18, width: w - 36, height: h - 36))
            outer.lineWidth = 2
            outer.stroke()
            UIColor(red: 0.38, green: 0.32, blue: 0.21, alpha: 1).setStroke()
            let inner = UIBezierPath(rect: CGRect(x: 24, y: 24, width: w - 48, height: h - 48))
            inner.lineWidth = 1
            inner.stroke()

            // 片商名
            let studioText = studio.uppercased()
            let studioFont = UIFont.systemFont(ofSize: 34, weight: .heavy)
            let studioAttrs: [NSAttributedString.Key: Any] = [
                .font: studioFont, .foregroundColor: gold, .kern: 1.2
            ]
            let sw = (studioText as NSString).size(withAttributes: studioAttrs).width
            (studioText as NSString).draw(at: CGPoint(x: (w - sw) / 2, y: 74), withAttributes: studioAttrs)

            gold.setFill()
            UIBezierPath(rect: CGRect(x: (w - 92) / 2, y: 122, width: 92, height: 2)).fill()

            // 片名（居中、自动换行，最多 6 行）
            if !scene.isEmpty {
                let p = NSMutableParagraphStyle()
                p.alignment = .center
                p.lineSpacing = 6
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 25, weight: .regular),
                    .foregroundColor: cream, .paragraphStyle: p
                ]
                let box = CGRect(x: 48, y: 176, width: w - 96, height: h - 320)
                let text = scene as NSString
                let rect = text.boundingRect(with: box.size, options: [.usesLineFragmentOrigin, .usesFontLeading],
                                             attributes: attrs, context: nil)
                let y = box.minY + max(0, (box.height - rect.height) / 2)
                text.draw(with: CGRect(x: box.minX, y: y, width: box.width, height: rect.height),
                          options: [.usesLineFragmentOrigin, .usesFontLeading],
                          attributes: attrs, context: nil)
            }

            // 底部：日期 + 标记
            let meta: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 17, weight: .regular), .foregroundColor: muted
            ]
            if !date.isEmpty {
                let dw = (date as NSString).size(withAttributes: meta).width
                (date as NSString).draw(at: CGPoint(x: (w - dw) / 2, y: h - 96), withAttributes: meta)
            }
            let mark = "N I G H T V A U L T"
            let markAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 14, weight: .bold), .foregroundColor: goldDim
            ]
            let mw = (mark as NSString).size(withAttributes: markAttrs).width
            (mark as NSString).draw(at: CGPoint(x: (w - mw) / 2, y: h - 66), withAttributes: markAttrs)
        }
    }

    // MARK: - 从片名拆

    /// 片商名：先查已知厂牌表，认不出就取开头第一个词
    static func name(from title: String) -> String {
        if let info = WesternStudio.identify(title, code: ""), !info.studio.isEmpty {
            return info.studio
        }
        let head = title.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).first.map(String.init) ?? ""
        let cleaned = head.trimmingCharacters(in: .whitespaces)
        guard cleaned.count >= 3, !cleaned.allSatisfy({ $0.isNumber }) else { return "NIGHTVAULT" }
        return cleaned
    }

    /// 场景名：抹掉厂牌、日期、画质和压制组尾巴
    static func sceneTitle(_ title: String, studio: String) -> String {
        var t = title
        if let dot = t.range(of: ".", options: .backwards), t.distance(from: dot.lowerBound, to: t.endIndex) <= 5 {
            t = String(t[..<dot.lowerBound])          // 去扩展名
        }
        for junk in ["2160p", "1080p", "720p", "480p", "4K", "UHD", "MP4-WRB", "MP4-FETiSH",
                     "MP4-NBQ", "MP4-P2P", "WRB", "FETiSH", "NBQ", "P2P", "XXX", "x264", "x265"] {
            t = t.replacingOccurrences(of: junk, with: " ", options: .caseInsensitive)
        }
        t = t.replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: ".", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "[", with: " ")
            .replacingOccurrences(of: "]", with: " ")
            .replacingOccurrences(of: "(", with: " ")
            .replacingOccurrences(of: ")", with: " ")
        t = t.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        if !studio.isEmpty, t.lowercased().hasPrefix(studio.lowercased()) {
            t = String(t.dropFirst(studio.count))
        }
        // 抹日期：2024 03 29 / 24 03 29
        t = t.replacingOccurrences(of: "\\b(20\\d{2}|\\d{2})\\s+\\d{2}\\s+\\d{2}\\b",
                                   with: " ", options: .regularExpression)
        t = t.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        return String(t.trimmingCharacters(in: CharacterSet(charactersIn: " -·|" )).prefix(96))
    }

    static func dateOf(_ title: String) -> String {
        let info = WesternScene.info(title)
        guard let d = info.date, d.count == 8 else { return "" }
        let y = d.prefix(4), m = d.dropFirst(4).prefix(2), dd = d.suffix(2)
        return "\(y)-\(m)-\(dd)"
    }
}
