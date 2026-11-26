import SwiftUI

/// 设置页「自检」那张卡。
///
/// 为什么要有它：前面几轮改完，用户那边看到的还是「一样卡、一样没封面」，
/// 可这边拿不到任何数字——只能猜。这张卡把「猜」这件事掐掉：
/// 切每个区要多少毫秒、哪一次卡了多久、多少个条目根本拿不到封面地址，
/// 全在这儿写着，点一下就能复制发出来。
struct NVSelfCheckCard: View {

    @ObservedObject private var check = NVSelfCheck.shared
    @EnvironmentObject var store: AppStore
    @State private var copied = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("依次切过每个专区，量三件事：切过去要多久、主线程有几次卡过 300ms 以上、每个区有多少条能拿到封面地址。跑一次半分钟，跑的时候停在设置页别动。")
                .font(.system(size: 11.5))
                .foregroundColor(Theme.dim.opacity(0.85))
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                Button {
                    guard !check.running else { return }
                    Task { await check.runTour(store: store, reason: "设置页") }
                } label: {
                    HStack(spacing: 6) {
                        if check.running {
                            ProgressView().scaleEffect(0.6).tint(Theme.gold)
                        }
                        Text(check.running ? "正在跑…" : "跑一次自检")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundColor(check.running ? Theme.dim : Theme.gold)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(Theme.gold.opacity(check.running ? 0.06 : 0.12)))
                }
                .buttonStyle(.plain)

                Button {
                    UIPasteboard.general.string = check.text
                    copied = "已复制"
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { copied = "" }
                } label: {
                    Text(copied.isEmpty ? "复制结果" : copied)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(Theme.text.opacity(0.9))
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 1))
                }
                .buttonStyle(.plain)

                Spacer(minLength: 0)
            }

            ScrollView {
                Text(check.text)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(Theme.text.opacity(0.82))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 300)
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.white.opacity(0.04)))
        }
    }
}
