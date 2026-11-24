import SwiftUI
import UIKit

/// 一条磁力的详情：封面 → 介绍图 → 磁力，三块按原站帖子的顺序摆。
struct MagnetDetailView: View {
    let item: MagnetItem

    @Environment(\.dismiss) private var dismiss
    @State private var shot = 0
    @State private var zoom: MLZoomTarget?
    @State private var sending = false
    @State private var sentNote = ""

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Theme.bg.ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        head
                        MLShotViewer(item: item, shot: $shot,
                                     width: max(220, geo.size.width - 32),
                                     onZoom: { zoom = $0 })
                        titleBlock
                        MLFieldTable(item: item)
                        introBlock(max(220, geo.size.width - 32))
                        magnetBlock
                        Color.clear.frame(height: 18)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                }
            }
        }
        .preferredColorScheme(.dark)
        .fullScreenCover(item: $zoom) { z in
            MLZoomView(url: z.url)
        }
    }

    // MARK: - 头

    private var head: some View {
        HStack(spacing: 8) {
            Text(item.num.isEmpty ? "磁力" : item.num)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundColor(Theme.gold)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 5).fill(Theme.gold.opacity(0.13)))

            Text(item.dayText)
                .font(.system(size: 11))
                .foregroundColor(Theme.dim)

            Spacer(minLength: 4)

            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(Theme.dim)
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(Color.white.opacity(0.07)))
            }
            .buttonStyle(.plain)
        }
    }

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(item.cardTitle)
                .font(.system(size: 16, weight: .bold))
                .foregroundColor(Theme.text)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                if !item.actress.isEmpty {
                    Text(item.actress)
                        .font(.system(size: 11))
                        .foregroundColor(Theme.dim)
                }
                if !item.studio.isEmpty {
                    Text(item.studio)
                        .font(.system(size: 11))
                        .foregroundColor(Theme.gold.opacity(0.8))
                }
                Text(item.size)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Theme.gold)
                Text(item.censored.isEmpty ? "无码" : item.censored)
                    .font(.system(size: 10))
                    .foregroundColor(.green.opacity(0.85))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.green.opacity(0.12)))
            }
        }
    }

    // MARK: - 介绍图（预览拼图）

    @ViewBuilder
    private func introBlock(_ width: CGFloat) -> some View {
        if item.imgN > 1 {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    Text("影片预览")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(Theme.text)
                    Text("点一下看大图")
                        .font(.system(size: 10))
                        .foregroundColor(Theme.dim)
                    Spacer(minLength: 0)
                }
                ForEach(1..<max(2, item.imgN), id: \.self) { i in
                    Button {
                        if let u = MagnetLibrary.imageURL(id: item.id, index: i) {
                            zoom = MLZoomTarget(url: u)
                        }
                    } label: {
                        MLRemoteImage(url: MagnetLibrary.imageURL(id: item.id, index: i),
                                      maxPixel: 1200, fill: false)
                            .frame(height: max(300, width * 0.92))
                            .background(RoundedRectangle(cornerRadius: 9).fill(Color(white: 0.1)))
                            .clipShape(RoundedRectangle(cornerRadius: 9))
                            .overlay(RoundedRectangle(cornerRadius: 9)
                                .stroke(Color.white.opacity(0.08), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }
        } else {
            Text("这一帖只带了一张封面，没有额外的介绍图。")
                .font(.system(size: 11))
                .foregroundColor(Theme.dim.opacity(0.75))
        }
    }

    // MARK: - 磁力

    private var magnetBlock: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Image(systemName: "link")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(Theme.gold)
                Text("磁力链接")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(Theme.text)
                Spacer(minLength: 4)
                Text(item.shortHash)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Theme.dim)
            }

            Text(item.magnet)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundColor(Theme.dim)
                .lineLimit(4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(9)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.45)))
                .textSelection(.enabled)

            HStack(spacing: 9) {
                Button {
                    UIPasteboard.general.string = item.magnet
                    ToastHub.shared.show("磁力已复制，丢进 115 离线就行")
                } label: {
                    MLButtonLabel(icon: "doc.on.doc", text: "复制磁力", filled: true)
                }
                .buttonStyle(.plain)

                Button {
                    submitTo115()
                } label: {
                    MLButtonLabel(icon: sending ? "hourglass" : "icloud.and.arrow.down",
                                  text: sending ? "提交中…" : "送 115 离线",
                                  filled: false)
                }
                .buttonStyle(.plain)
                .disabled(sending)
            }

            if !sentNote.isEmpty {
                Text(sentNote)
                    .font(.system(size: 11))
                    .foregroundColor(Theme.dim)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !item.pageURL.isEmpty, let u = URL(string: item.pageURL) {
                Button {
                    UIApplication.shared.open(u)
                } label: {
                    Text("打开原帖")
                        .font(.system(size: 11))
                        .foregroundColor(Theme.dim.opacity(0.8))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 11).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 11)
            .stroke(Theme.gold.opacity(0.22), lineWidth: 1))
    }

    private func submitTo115() {
        guard !sending else { return }
        sending = true
        sentNote = ""
        Task { @MainActor in
            let r = await Cloud115Offline.shared.submit(magnet: item.magnet)
            sending = false
            if r.ok {
                sentNote = "已丢进 115 云下载（根目录），下完在 115 库里就能看。"
                ToastHub.shared.show("已提交到 115 云下载")
            } else {
                sentNote = "没提交上：\(r.note)"
                ToastHub.shared.show(r.note)
            }
        }
    }
}

// MARK: - 封面 / 大图翻页

private struct MLShotViewer: View {
    let item: MagnetItem
    @Binding var shot: Int
    /// 详情页可用的宽度：封面按它铺满（横版图正好一格，不裁）
    var width: CGFloat
    var onZoom: (MLZoomTarget) -> Void

    private var total: Int { max(1, item.imgN) }
    private var shotH: CGFloat { max(220, width / 1.55) }

    var body: some View {
        VStack(spacing: 7) {
            ZStack(alignment: .topTrailing) {
                MLRemoteImage(url: MagnetLibrary.imageURL(id: item.id, index: shot),
                              maxPixel: 1200, fill: true)
                    .frame(height: shotH)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color(white: 0.1)))
                    .clipShape(RoundedRectangle(cornerRadius: 10))

                Text("\(shot + 1)/\(total)")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.white.opacity(0.9))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.black.opacity(0.55)))
                    .padding(8)

                if total > 1 {
                    HStack {
                        arrow("chevron.left") { shot = (shot - 1 + total) % total }
                        Spacer(minLength: 0)
                        arrow("chevron.right") { shot = (shot + 1) % total }
                    }
                    .frame(maxHeight: .infinity)
                    .padding(.horizontal, 6)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                if let u = MagnetLibrary.imageURL(id: item.id, index: shot) {
                    onZoom(MLZoomTarget(url: u))
                }
            }

            if total > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(0..<total, id: \.self) { i in
                            Button {
                                shot = i
                            } label: {
                                MLRemoteImage(url: MagnetLibrary.imageURL(id: item.id, index: i),
                                              maxPixel: 360, fill: true)
                                    .frame(width: 64, height: 42)
                                    .clipShape(RoundedRectangle(cornerRadius: 5))
                                    .overlay(RoundedRectangle(cornerRadius: 5)
                                        .stroke(shot == i ? Theme.gold : Color.white.opacity(0.08),
                                                lineWidth: shot == i ? 1.5 : 1))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }

    private func arrow(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(.white)
                .frame(width: 26, height: 26)
                .background(Circle().fill(Color.black.opacity(0.45)))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 字段表

private struct MLFieldTable: View {
    let item: MagnetItem

    private var rows: [(String, String)] {
        var out: [(String, String)] = []
        out.append(("影片名称", item.cardTitle))
        if !item.num.isEmpty { out.append(("番号", item.num)) }
        if !item.actress.isEmpty { out.append(("出演女优", item.actress)) }
        if !item.studio.isEmpty { out.append(("片厂 / 系列", item.studio)) }
        out.append(("影片容量", item.size))
        out.append(("是否有码", item.censored.isEmpty ? "无码" : item.censored))
        if !item.seed.isEmpty { out.append(("种子期限", item.seed)) }
        if !item.tools.isEmpty { out.append(("下载工具", item.tools)) }
        out.append(("发布日期", "\(item.dayText) \(item.timeText)"))
        return out
    }

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { pair in
                HStack(alignment: .top, spacing: 10) {
                    Text(pair.element.0)
                        .font(.system(size: 11))
                        .foregroundColor(Theme.dim)
                        .frame(width: 68, alignment: .leading)
                    Text(pair.element.1)
                        .font(.system(size: 11.5))
                        .foregroundColor(Theme.text.opacity(0.92))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                if pair.offset < rows.count - 1 {
                    Rectangle().fill(Color.white.opacity(0.05)).frame(height: 1)
                        .padding(.leading, 11)
                }
            }
        }
        .background(RoundedRectangle(cornerRadius: 11).fill(Theme.card))
    }
}

// MARK: - 小件

private struct MLButtonLabel: View {
    let icon: String
    let text: String
    let filled: Bool

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: icon).font(.system(size: 11, weight: .bold))
            Text(text).font(.system(size: 12, weight: .semibold))
        }
        .foregroundColor(filled ? .black : Theme.gold)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(filled ? Theme.gold : Theme.gold.opacity(0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Theme.gold.opacity(filled ? 0 : 0.35), lineWidth: 1)
        )
    }
}

struct MLZoomTarget: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}

/// 看图：双指放大 + 双击回到 1 倍
private struct MLZoomView: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.ignoresSafeArea()

                MLRemoteImage(url: url, maxPixel: 1800, fill: false)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .scaleEffect(scale)
                    .gesture(
                        MagnificationGesture()
                            .onChanged { v in
                                scale = min(5, max(1, lastScale * v))
                            }
                            .onEnded { _ in
                                lastScale = scale
                                if scale < 1.02 { scale = 1; lastScale = 1 }
                            }
                    )
                    .onTapGesture(count: 2) {
                        withAnimation(.easeOut(duration: 0.2)) {
                            scale = scale > 1 ? 1 : 2
                            lastScale = scale
                        }
                    }

                VStack {
                    HStack {
                        Spacer()
                        Button {
                            dismiss()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundColor(.white)
                                .frame(width: 36, height: 36)
                                .background(Circle().fill(Color.white.opacity(0.16)))
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                }
                .padding(16)
            }
        }
        .preferredColorScheme(.dark)
    }
}
