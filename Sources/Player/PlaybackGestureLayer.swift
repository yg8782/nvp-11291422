import SwiftUI
import UIKit

/// 手势层当前在调哪个量
enum PlaybackGestureZone: Equatable {
    case none
    case brightness
    case volume
    case seek
    /// 从屏幕最左边往右拖：退出播放（iPad 上没有系统边缘手势，自己接一个）
    case exit
}

/// 屏幕中间弹出的那一条数值提示
struct PlaybackHUD: Equatable {
    enum Kind: Equatable {
        case brightness
        case volume
        case seek
    }

    var kind: Kind
    /// 0...1，进度条填充比例
    var progress: Double
    var title: String
    var valueText: String
}

/// 播放手势层：盖在画面上，接点击和拖动
/// 左半边上下滑 = 亮度，右半边上下滑 = 音量，任意位置横滑 = 拖进度
struct PlaybackGestureLayer: View {

    let engine: PlayerEngine

    /// 单击（点一下显示 / 收起控制条）
    var onSingleTap: () -> Void = {}
    /// 手势结束（父视图拿去把控制条亮出来）
    var onGestureEnded: () -> Void = {}
    /// 从左边边缘往右滑：退出播放。控制条能全藏起来了，返回就靠这个手势
    var onEdgeSwipeBack: () -> Void = {}

    /// 拖动超过这个距离才算数，避免误触
    private let activateDistance: CGFloat = 12
    /// 上下滑多少距离走完 0 → 100%（按屏幕高度的比例）
    private let verticalTravel: CGFloat = 0.55

    @State private var zone: PlaybackGestureZone = .none
    @State private var baseValue: Double = 0
    @State private var seekBase: Double = 0
    @State private var seekTarget: Double = 0
    @State private var hud: PlaybackHUD?
    @State private var hudWork: DispatchWorkItem?

    var body: some View {
        ZStack {
            Color.clear
                .contentShape(Rectangle())
                .gesture(dragGesture)
                .onTapGesture { onSingleTap() }

            if let hud {
                hudCard(hud)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
    }

    // MARK: - 手势

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 6)
            .onChanged { value in handleChanged(value) }
            .onEnded { value in handleEnded(value) }
    }

    private func handleChanged(_ value: DragGesture.Value) {
        let screen = UIScreen.main.bounds.size
        let dx = value.translation.width
        let dy = value.translation.height

        if zone == .none {
            guard max(abs(dx), abs(dy)) > activateDistance else { return }

            // 最左边那条窄边往右拖 = 退出播放。
            // 这一条必须排在「横滑拖进度」前面，不然边缘一划就成了快进。
            if value.startLocation.x < 44, dx > 0, abs(dx) > abs(dy) * 1.2 {
                zone = .exit
                return
            }

            if abs(dx) > abs(dy) * 1.15 {
                // 横向为主 → 拖进度
                zone = .seek
                seekBase = engine.state.time
                seekTarget = seekBase
            } else if value.startLocation.x < screen.width * 0.45 {
                zone = .brightness
                baseValue = Double(UIScreen.main.brightness)
            } else {
                zone = .volume
                baseValue = engine.volume
            }
        }

        switch zone {
        case .exit:
            // 不显示进度 HUD，滑到够远就亮一条提示，让人知道松手就退
            let ready = dx > 80
            updateHUD(PlaybackHUD(kind: .seek,
                                  progress: min(1, max(0, Double(dx / 160))),
                                  title: ready ? "松手退出" : "继续往右滑",
                                  valueText: ""))
        case .brightness:
            let span = Double(screen.height) * Double(verticalTravel)
            let v = clamp(baseValue - Double(dy) / max(span, 1), low: 0, high: 1)
            UIScreen.main.brightness = CGFloat(v)
            updateHUD(PlaybackHUD(kind: .brightness,
                                  progress: v,
                                  title: "亮度",
                                  valueText: "\(Int((v * 100).rounded()))%"))

        case .volume:
            let span = Double(screen.height) * Double(verticalTravel)
            let v = clamp(baseValue - Double(dy) / max(span, 1) * 100, low: 0, high: 100)
            engine.setVolume(v)
            updateHUD(PlaybackHUD(kind: .volume,
                                  progress: v / 100,
                                  title: "音量",
                                  valueText: "\(Int(v.rounded()))%"))

        case .seek:
            let duration = engine.state.duration
            let span = max(60.0, min(240.0, duration * 0.12))
            let delta = Double(dx) / max(Double(screen.width), 1) * span
            let upper = duration > 0 ? duration : max(0, seekBase + delta)
            let target = clamp(seekBase + delta, low: 0, high: upper)
            seekTarget = target

            let sign = delta >= 0 ? "+" : "−"
            let progress = duration > 0 ? target / duration : 0
            updateHUD(PlaybackHUD(kind: .seek,
                                  progress: progress,
                                  title: "进度",
                                  valueText: "\(timeText(target))  \(sign)\(Int(abs(delta).rounded()))s"))

        case .none:
            break
        }
    }

    private func handleEnded(_ value: DragGesture.Value) {
        switch zone {
        case .seek:
            engine.seek(to: seekTarget)
        case .brightness, .volume:
            // 亮度是系统的，已经生效；音量已经逐步写给内核
            break
        case .exit:
            // 滑够距离才算退出，免得边缘误触一下就把片子关了
            if value.translation.width > 80 {
                hud = nil
                zone = .none
                onEdgeSwipeBack()
                return
            }
        case .none:
            break
        }

        zone = .none
        onGestureEnded()
        scheduleHUDHide()
    }

    // MARK: - HUD

    /// 数值没变就不重绘，拖动时省点力气
    private func updateHUD(_ new: PlaybackHUD) {
        if hud?.kind != new.kind || hud?.valueText != new.valueText || hud?.title != new.title {
            hud = new
        }
    }

    private func hudCard(_ hud: PlaybackHUD) -> some View {
        VStack(spacing: 10) {
            HStack(spacing: 9) {
                Image(systemName: symbol(for: hud))
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(Theme.gold)
                    .frame(width: 22)

                Text(hud.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Theme.dim)

                Text(hud.valueText)
                    .font(.system(size: 15, weight: .bold).monospacedDigit())
                    .foregroundColor(.white)
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.22))
                    Capsule()
                        .fill(Theme.gold)
                        .frame(width: CGFloat(max(0, min(1, hud.progress))) * geo.size.width)
                }
            }
            .frame(width: 210, height: 5)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.black.opacity(0.78))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.white.opacity(0.12), lineWidth: 1)
        )
        .allowsHitTesting(false)
        .transition(.opacity)
    }

    private func symbol(for hud: PlaybackHUD) -> String {
        switch hud.kind {
        case .brightness:
            return "sun.max.fill"
        case .volume:
            if hud.progress <= 0.001 { return "speaker.slash.fill" }
            if hud.progress < 0.34 { return "speaker.fill" }
            if hud.progress < 0.67 { return "speaker.wave.1.fill" }
            return "speaker.wave.3.fill"
        case .seek:
            return "arrow.left.and.right"
        }
    }

    private func scheduleHUDHide() {
        hudWork?.cancel()
        let work = DispatchWorkItem {
            withAnimation(.easeOut(duration: 0.18)) { hud = nil }
        }
        hudWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.85, execute: work)
    }

    // MARK: - 小工具

    private func clamp(_ v: Double, low: Double, high: Double) -> Double {
        guard v.isFinite else { return low }
        return max(low, min(high, v))
    }

    private func timeText(_ s: Double) -> String {
        guard s.isFinite, s >= 0 else { return "00:00" }
        let total = Int(s.rounded())
        let h = total / 3600, m = (total % 3600) / 60, sec = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%02d:%02d", m, sec)
    }
}
