import SwiftUI
import UIKit

/// 播放器「设置」面板：音轨、画面比例、旋转镜像、画质调节、字幕、循环、逐帧。
struct PlaybackOptionsView: View {
    let engine: PlayerEngine
    let item: VideoItem
    /// 进度条粗细：这里改当场生效，同时记进本机，下次进来还是这一档
    @Binding var barSize: KernelSettings.BarSize
    var onPickSubtitle: () -> Void
    var onClose: () -> Void
    var flash: (String) -> Void

    @State private var aspect = "auto"
    @State private var rotation = 0
    @State private var mirror = false
    @State private var panscan: Double = 0
    /// 拉伸全屏 / 铺满现在开没开。都改成手动开：进来一律是关的
    @State private var fillScreen = false
    /// 手动裁边（自动量不出来时用）。"auto" = 交给内核自己量
    @State private var manualCrop = "auto"
    /// 手动裁边滑杆：每侧裁掉百分之几，0 = 不裁
    @State private var cropTop: Double = KernelSettings.cropTopPct
    @State private var cropBottom: Double = KernelSettings.cropBottomPct
    @State private var cropLR: Double = KernelSettings.cropLRPct
    /// 一键满屏：额外放大 %（等比例，不变形）
    @State private var extraZoom: Double = KernelSettings.extraZoomPct

    /// 三根滑杆一动就立刻按新比例裁（不用再点确认）
    private func applyManualCrop() {
        engine.cropTopPct = cropTop
        engine.cropBottomPct = cropBottom
        engine.cropLRPct = cropLR
        engine.applyCropPct { flash($0) }
        if cropTop + cropBottom + cropLR > 0.01 {
            fillScreen = true
            panscan = 1
            manualCrop = "auto"
        }
    }
    /// 常见宽银幕画幅。欧美片基本落在这几档，自动量不到的片子按它直接裁
    private let cropAspects: [(String, String)] = [
        ("auto", "自动"),
        ("2.39", "2.39:1"),
        ("2.35", "2.35:1"),
        ("2.00", "2.00:1"),
        ("1.85", "1.85:1")
    ]

    @State private var brightness: Double = 0
    @State private var contrast: Double = 0
    @State private var saturation: Double = 0
    @State private var gamma: Double = 0

    @State private var subFont: Double = 42
    @State private var subDelay: Double = 0
    /// 字幕位置（越大越靠底，100 = 贴画面最底）。存起来，下次开播沿用；
    /// 底部那条进度条的让位由播放页按控制条状态临时减，不改这里存的基准值。
    @State private var subPos: Double = Double(KernelSettings.subPos)
    @State private var subOn = true

    @State private var loopOne = false
    @State private var loopList = false
    /// 控制条收起后底部那条细条要不要也自己收掉
    @State private var miniBarAutoHide = KernelSettings.miniBarAutoHide
    @State private var abA: Double?
    @State private var abB: Double?

    @State private var audioDelay: Double = 0
    @State private var volumeMax: Double = 100

    /// 内核报出来的轨道表 / 章节表。本地 mkv 常常几条音轨、好几条字幕，
    /// 光有「切换音轨」那种盲切根本不知道换到了哪条，所以直接把表摊出来点。
    @State private var tracks: [MPVTrackInfo] = []
    @State private var chapters: [MPVChapterInfo] = []

    private let aspects: [(String, String)] = [
        ("auto", "自动"), ("16:9", "16:9"), ("4:3", "4:3"),
        ("2.35:1", "宽银幕"), ("-1", "拉伸填满")
    ]

    var body: some View {
        NavigationView {
            ZStack {
                Theme.bg.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {

                        // ── 音轨 / 字幕轨 直选 ──
                        // 本地 mkv 常常几条音轨、好几条字幕轨，这里把内核报出来的表直接铺开点，
                        // 不用再靠「切换音轨」盲切到对为止。
                        if !tracks.isEmpty {
                            section("音轨 · 直接选") {
                                VStack(spacing: 8) {
                                    ForEach(tracks.filter { $0.kind == "audio" }) { t in
                                        trackRow(t) {
                                            engine.selectAudio(t.id)
                                            reloadTracks()
                                            flash("音轨：" + t.displayName)
                                        }
                                    }
                                }
                            }

                            if tracks.contains(where: { $0.kind == "sub" }) {
                                section("字幕轨 · 直接选") {
                                    VStack(spacing: 8) {
                                        ForEach(tracks.filter { $0.kind == "sub" }) { t in
                                            trackRow(t) {
                                                engine.selectSubtitle(t.id)
                                                reloadTracks()
                                                flash("字幕轨：" + t.displayName)
                                            }
                                        }
                                    }
                                    pill("关掉字幕", "captions.bubble") {
                                        engine.selectSubtitle(0)
                                        reloadTracks()
                                        flash("字幕已关")
                                    }
                                }
                            }

                            if !chapters.isEmpty {
                                section("章节") {
                                    VStack(spacing: 8) {
                                        ForEach(chapters) { c in
                                            Button {
                                                engine.seekToChapter(c.id)
                                                flash("跳到 " + (c.title.isEmpty ? c.clock : c.title))
                                            } label: {
                                                HStack(spacing: 10) {
                                                    Text(c.clock)
                                                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                                                        .foregroundColor(Theme.gold)
                                                        .frame(width: 52, alignment: .leading)
                                                    Text(c.title.isEmpty ? "第 \(c.id + 1) 章" : c.title)
                                                        .font(.system(size: 13))
                                                        .foregroundColor(Theme.text)
                                                        .lineLimit(1)
                                                    Spacer(minLength: 0)
                                                }
                                                .padding(.horizontal, 12)
                                                .padding(.vertical, 9)
                                                .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                    .fill(Theme.cardHi))
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                }
                            }
                        }

                        section("音轨微调") {
                            HStack(spacing: 10) {
                                pill("切下一条", "waveform") {
                                    engine.cycleAudio()
                                    reloadTracks()
                                    flash("换了一条音轨")
                                }
                                pill("音频延迟 -0.5s", "gobackward") {
                                    audioDelay = max(-10, audioDelay - 0.5)
                                    engine.setAudioDelay(audioDelay)
                                    flash("音频 −0.5s")
                                }
                                pill("+0.5s", "goforward") {
                                    audioDelay = min(10, audioDelay + 0.5)
                                    engine.setAudioDelay(audioDelay)
                                    flash("音频 +0.5s")
                                }
                            }
                        }

                        section("画面比例") {
                            Toggle(isOn: Binding(
                                get: { fillScreen },
                                set: { on in
                                    fillScreen = on
                                    panscan = on ? 1 : 0
                                    if !on { manualCrop = "auto" }
                                    engine.setFillScreen(on) { flash($0) }
                                }
                            )) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("全屏铺满（裁掉黑边）")
                                        .font(.system(size: 14))
                                        .foregroundColor(Theme.text)
                                    Text("欧美片自带的上/下黑边直接裁掉，画面撑满整块屏。只裁黑边、不拉变形；关掉就还原。")
                                        .font(.system(size: 11))
                                        .foregroundColor(Theme.dim)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .tint(Theme.gold)

                            // 一键：拉伸全屏（手动开，按一下才动）
                            HStack(spacing: 10) {
                                pill("一键拉伸全屏", "arrow.up.left.and.arrow.down.right") {
                                    fillScreen = true
                                    panscan = 1
                                    engine.setStretchFill(true)
                                    flash("已拉伸全屏（再点一次还原）")
                                }
                                pill("还原", "arrow.down.right.and.arrow.up.left") {
                                    fillScreen = false
                                    panscan = 0
                                    engine.setStretchFill(false)
                                    flash("已还原画面比例")
                                }
                            }
                            Text("一键拉伸全屏 = 画面直接铺满整块屏，一步到位（会略微走型，只在你就是要满屏时用）。这是手动开关，进页面不会自动生效。不想走型就用上面那个「全屏铺满（裁掉黑边）」。")
                                .font(.system(size: 11))
                                .foregroundColor(Theme.dim)
                                .fixedSize(horizontal: false, vertical: true)

                            // 等比例放大：黑边怎么都裁不掉时的无损兜底（推出去，不拉伸）
                            sliderRow("额外放大 %（等比例，不变形）", value: $extraZoom,
                                      range: 0...40, step: 2) { v in
                                engine.setExtraZoom(v)
                                if v > 0.5, !fillScreen {
                                    fillScreen = true
                                    panscan = 1
                                    engine.oneKeyFullscreen { _ in }
                                }
                            }
                            Text("黑边里烧了台标、自动裁不准的时候，往上拖到黑边看不见为止。整块画面等比例放大，人物比例不变。")
                                .font(.system(size: 11))
                                .foregroundColor(Theme.dim)
                                .fixedSize(horizontal: false, vertical: true)
                            HStack(spacing: 10) {
                                pill("再放大 +6%", "plus.magnifyingglass") {
                                    let v = min(40, extraZoom + 6)
                                    extraZoom = v
                                    engine.setExtraZoom(v)
                                    if !fillScreen {
                                        fillScreen = true
                                        panscan = 1
                                        engine.oneKeyFullscreen { _ in }
                                    }
                                    flash("额外放大 \(Int(v))%")
                                }
                                pill("放大归零", "arrow.counterclockwise") {
                                    extraZoom = 0
                                    engine.setExtraZoom(0)
                                    flash("放大已归零")
                                }
                            }

                            // 自动量不出来的兜底：片子本来的画幅一眼就能看出来，直接按它裁
                            Text("量不出黑边就手动指定画幅")
                                .font(.system(size: 11))
                                .foregroundColor(Theme.dim)
                            WrapChips(items: cropAspects, selected: manualCrop) { key in
                                manualCrop = key
                                if let v = Double(key) {
                                    fillScreen = true
                                    panscan = 1
                                    engine.setManualCrop(v) { flash($0) }
                                } else {
                                    engine.setManualCrop(nil) { flash($0) }
                                }
                            }

                            // 手动裁边：黑边里烧了站标/计时、或者整部片偏暗，自动怎么量都量不准，
                            // 这三根滑杆就是最后的保底——拖到黑边看不见为止
                            Text("手动裁边 · 自动量不准时拖这里")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(Theme.text.opacity(0.9))
                                .padding(.top, 4)
                            Text("有的片黑边里烧了站标和计时，自动量不出来。这里按眼睛看到的比例直接裁，拖一下立刻生效；0 = 不裁。")
                                .font(.system(size: 11))
                                .foregroundColor(Theme.dim)
                                .fixedSize(horizontal: false, vertical: true)
                            sliderRow("裁上边 %", value: $cropTop, range: 0...20, step: 0.5) { _ in applyManualCrop() }
                            sliderRow("裁下边 %", value: $cropBottom, range: 0...20, step: 0.5) { _ in applyManualCrop() }
                            sliderRow("左右各裁 %", value: $cropLR, range: 0...20, step: 0.5) { _ in applyManualCrop() }
                            HStack(spacing: 10) {
                                pill("归零（改回自动量）", "arrow.counterclockwise") {
                                    cropTop = 0; cropBottom = 0; cropLR = 0
                                    manualCrop = "auto"
                                    applyManualCrop()
                                    flash("手动裁边已归零，改回自动量")
                                }
                            }

                            WrapChips(items: aspects.map { ($0.0, $0.1) }, selected: aspect) { key in
                                aspect = key
                                engine.setAspect(key)
                                // 手动挑了比例：铺满那条路先退开，免得两套缩放打架
                                if fillScreen {
                                    fillScreen = false
                                    manualCrop = "auto"
                                    engine.setManualCrop(nil)
                                    engine.setFillScreen(false)
                                }
                                flash("比例：" + (aspects.first { $0.0 == key }?.1 ?? key))
                            }
                        }

                        section("旋转 / 镜像 / 填充") {
                            HStack(spacing: 10) {
                                pill("转 90°", "rotate.right") {
                                    rotation = (rotation + 90) % 360
                                    engine.setRotation(rotation)
                                }
                                pill("复位", "arrow.counterclockwise") {
                                    rotation = 0
                                    engine.setRotation(0)
                                }
                                pill(mirror ? "镜像 开" : "镜像 关",
                                     mirror ? "rectangle.lefthalf.filled" : "rectangle.righthalf.filled") {
                                    mirror.toggle()
                                    engine.setMirror(mirror)
                                }
                            }
                            sliderRow("画面填充", value: $panscan, range: 0...1) {
                                engine.setPanscan($0)
                            }
                        }

                        section("画质调节") {
                            sliderRow("亮度", value: $brightness, range: -100...100) { engine.setBrightness($0) }
                            sliderRow("对比度", value: $contrast, range: -100...100) { engine.setContrast($0) }
                            sliderRow("饱和度", value: $saturation, range: -100...100) { engine.setSaturation($0) }
                            sliderRow("伽马", value: $gamma, range: -100...100) { engine.setGamma($0) }
                            Button {
                                brightness = 0; contrast = 0; saturation = 0; gamma = 0; panscan = 0
                                engine.setBrightness(0); engine.setContrast(0)
                                engine.setSaturation(0); engine.setGamma(0); engine.setPanscan(0)
                                if fillScreen {
                                    fillScreen = false
                                    engine.setFillScreen(false)
                                }
                                manualCrop = "auto"
                                engine.setManualCrop(nil)
                                flash("画面已复位")
                            } label: {
                                Text("全部复位")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundColor(Theme.gold)
                            }
                            .buttonStyle(.plain)
                        }

                        section("字幕") {
                            Toggle(isOn: Binding(
                                get: { subOn },
                                set: { subOn = $0; engine.setSubVisible($0) }
                            )) {
                                Text("显示字幕").font(.system(size: 14)).foregroundColor(Theme.text)
                            }
                            .tint(Theme.gold)

                            sliderRow("字号", value: $subFont, range: 20...90, step: 1) {
                                engine.setSubFontSize(Int($0))
                            }
                            sliderRow("位置（越大越靠底）", value: $subPos, range: 50...100, step: 1) {
                                KernelSettings.subPos = Int($0)
                                engine.setSubPosition(Int($0))
                            }
                            sliderRow("时间偏移（秒）", value: $subDelay, range: -10...10, step: 0.1) {
                                engine.setSubDelay($0)
                                SubOffsetStore.save($0, for: item)
                            }
                            HStack(spacing: 10) {
                                pill("延迟 -0.3s", "minus.circle") {
                                    subDelay = max(-10, subDelay - 0.3)
                                    engine.setSubDelay(subDelay)
                                    SubOffsetStore.save(subDelay, for: item)
                                }
                                pill("+0.3s", "plus.circle") {
                                    subDelay = min(10, subDelay + 0.3)
                                    engine.setSubDelay(subDelay)
                                    SubOffsetStore.save(subDelay, for: item)
                                }
                                pill("加载本地字幕", "folder.badge.plus") { onPickSubtitle() }
                            }
                        }

                        section("进度条") {
                            WrapChips(items: KernelSettings.BarSize.allCases.map { ("\($0.rawValue)", $0.title) },
                                      selected: "\(barSize.rawValue)") { key in
                                guard let raw = Int(key),
                                      let v = KernelSettings.BarSize(rawValue: raw) else { return }
                                barSize = v
                                KernelSettings.barSize = v
                                flash("进度条：\(v.title)")
                            }
                            Text(barSize.detail)
                                .font(.system(size: 11.5))
                                .foregroundColor(Theme.dim.opacity(0.7))
                                .fixedSize(horizontal: false, vertical: true)
                            Text("屏幕底部那条细条、控制条展开后能拖的那条，一起按这档变粗。设置 → 进度条里也有同一个开关。")
                                .font(.system(size: 11.5))
                                .foregroundColor(Theme.dim.opacity(0.6))
                                .fixedSize(horizontal: false, vertical: true)

                            Toggle(isOn: Binding(
                                get: { miniBarAutoHide },
                                set: { v in
                                    miniBarAutoHide = v
                                    KernelSettings.miniBarAutoHide = v
                                    flash(v ? "全屏时进度条会自己收" : "进度条常显")
                                }
                            )) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("全屏时底部进度条自动消失")
                                        .font(.system(size: 14))
                                        .foregroundColor(Theme.text)
                                    Text("默认开。收起控制条后，底部那条细条亮几秒也淡掉，只剩画面；点画面就回来。")
                                        .font(.system(size: 11.5))
                                        .foregroundColor(Theme.dim.opacity(0.7))
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .tint(Theme.gold)
                        }

                        section("播放") {
                            Toggle(isOn: Binding(
                                get: { loopOne },
                                set: { loopOne = $0; engine.setLoopFile($0) }
                            )) {
                                Text("单片循环").font(.system(size: 14)).foregroundColor(Theme.text)
                            }
                            .tint(Theme.gold)

                            Toggle(isOn: Binding(
                                get: { loopList },
                                set: { loopList = $0; engine.setLoopPlaylist($0) }
                            )) {
                                Text("列表连播").font(.system(size: 14)).foregroundColor(Theme.text)
                            }
                            .tint(Theme.gold)

                            HStack(spacing: 10) {
                                pill("上一帧", "backward.frame") { engine.frameBackStep() }
                                pill("下一帧", "forward.frame") { engine.frameStep() }
                            }

                            HStack(spacing: 10) {
                                pill("A 点", "a.circle") {
                                    abA = engine.state.time
                                    engine.setABLoop(abA, abB)
                                    flash("A 点已记")
                                }
                                pill("B 点", "b.circle") {
                                    abB = engine.state.time
                                    engine.setABLoop(abA, abB)
                                    flash("B 点已记")
                                }
                                pill("清除 A-B", "xmark.circle") {
                                    abA = nil; abB = nil
                                    engine.setABLoop(nil, nil)
                                    flash("A-B 已清除")
                                }
                            }
                            if let a = abA, let b = abB {
                                Text(String(format: "A-B 循环中：%.1fs → %.1fs", a, b))
                                    .font(.system(size: 12))
                                    .foregroundColor(Theme.gold.opacity(0.8))
                            }
                        }

                        section("声音") {
                            sliderRow("音量上限", value: $volumeMax, range: 100...200, step: 10) {
                                engine.setVolumeMax(Int($0))
                            }
                        }

                        Text(item.displayTitle)
                            .font(.system(size: 11))
                            .foregroundColor(Theme.dim.opacity(0.5))
                            .padding(.top, 4)
                    }
                    .padding(.horizontal, 22)
                    .padding(.vertical, 18)
                }
            }
            .navigationTitle("播放设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { onClose() }
                        .foregroundColor(Theme.gold)
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            reloadTracks()
            // 这部片上次调过的对时偏移，进面板就摆出来，别显示成 0 让人以为没调过
            let saved = SubOffsetStore.value(for: item)
            if abs(saved) > 0.01 { subDelay = saved }
            // 设置页那边也可能改过这颗开关：进来先跟本机对齐，别一处开一处关
            miniBarAutoHide = KernelSettings.miniBarAutoHide
        }
        .onChange(of: engine.state.tracksProbed) { _ in reloadTracks() }
        .task {
            // 起播那几百毫秒里轨道表常常还是空的：追几拍，拿到就停
            for _ in 0..<8 {
                reloadTracks()
                if !tracks.isEmpty { break }
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
        }
    }

    // MARK: - 小组件

    /// 重新问内核要一次轨道表 / 章节表。
    /// 起播那几百毫秒里轨道表可能还是空的，所以进来先轮询几次。
    private func reloadTracks() {
        tracks = engine.trackList()
        chapters = engine.chapterList()
    }

    /// 一条轨道（音轨 / 字幕轨）：选中的那条高亮，点一下直接切过去
    private func trackRow(_ t: MPVTrackInfo, _ tap: @escaping () -> Void) -> some View {
        Button(action: tap) {
            HStack(spacing: 10) {
                Image(systemName: t.selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(t.selected ? Theme.gold : Theme.dim.opacity(0.55))
                Text(t.displayName)
                    .font(.system(size: 13, weight: t.selected ? .bold : .regular))
                    .foregroundColor(Theme.text)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if t.isDefault && !t.selected {
                    Text("默认")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(Theme.dim.opacity(0.7))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(t.selected ? Theme.gold.opacity(0.12) : Theme.cardHi)
            )
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func section<C: View>(_ title: String, @ViewBuilder content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.system(size: 12.5, weight: .bold))
                .foregroundColor(Theme.gold.opacity(0.85))
            content()
        }
    }

    private func pill(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon).font(.system(size: 12, weight: .semibold))
                Text(title).font(.system(size: 12.5, weight: .medium))
            }
            .foregroundColor(Theme.text)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Theme.cardHi)
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Color.white.opacity(0.08), lineWidth: 1))
            )
        }
        .buttonStyle(.plain)
    }

    private func sliderRow(_ title: String, value: Binding<Double>,
                           range: ClosedRange<Double>, step: Double = 1,
                           onChange: @escaping (Double) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.system(size: 13)).foregroundColor(Theme.text.opacity(0.9))
                Spacer()
                Text(String(format: step < 1 ? "%.1f" : "%.0f", value.wrappedValue))
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundColor(Theme.gold)
            }
            Slider(value: Binding(
                get: { value.wrappedValue },
                set: { v in
                    value.wrappedValue = v
                    onChange(v)
                }
            ), in: range, step: step)
            .tint(Theme.gold)
        }
    }
}

/// 横向可换行的选项按钮
struct WrapChips: View {
    let items: [(String, String)]
    let selected: String
    let onTap: (String) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Array(items.enumerated()), id: \.offset) { idx, pair in
                    Button { onTap(pair.0) } label: {
                        Text(pair.1)
                            .font(.system(size: 12.5, weight: selected == pair.0 ? .bold : .regular))
                            .foregroundColor(selected == pair.0 ? .black : Theme.text)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 8)
                            .background(
                                Capsule().fill(selected == pair.0 ? Theme.gold : Theme.cardHi)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}
