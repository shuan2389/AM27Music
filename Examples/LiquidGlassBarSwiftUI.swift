//
//  LiquidGlassBarSwiftUI.swift
//  AM27 Music — 原生 SwiftUI 版「液态玻璃悬浮底栏」独立示例（iPadOS 16.4.1+）
//
//  与主工程 ObjC 版 (AM27LiquidGlassBar.m) 使用完全相同的数值常量：
//  - 不调用 iOS 26 的 .glassEffect / UIGlassEffect，只使用公开 API：
//    UIVisualEffectView(systemUltraThinMaterial) + SwiftUI 渐变/描边/阴影。
//  - 作为独立 Swift 文件交付（当前 Linux Theos 环境无 swiftc，不参与 deb 构建）；
//    接入 Xcode / Theos Swift 工程时直接加入 Sources，并保留本文件顶部的常量区。
//  - 若只需复刻主工程的 ObjC 交互（镜像原生按钮），优先调用 AM27LiquidBarApply(hostView)。
//

import SwiftUI
import Combine
import UIKit
import MediaPlayer
import AVKit

// MARK: - 1. 可微调常量（与 AM27LiquidGlassConfig.h 一一对应）

public enum LG {
    // 定位与尺寸
    public static let widthRatio: CGFloat = 0.92
    public static let maxWidth: CGFloat = 640
    public static let marginPortrait: CGFloat = 16
    public static let marginLandscape: CGFloat = 24
    public static let height: CGFloat = 64
    public static let heightWithProgress: CGFloat = 72
    public static let minHeight: CGFloat = 48
    public static let cornerRadius: CGFloat = 32
    public static let bottomOffset: CGFloat = 12
    public static let paddingH: CGFloat = 12
    public static let paddingV: CGFloat = 8

    // 材质
    public static let blurRadius: CGFloat = 30
    public static let blurSaturation: CGFloat = 1.8
    public static let tintLight = Color.white.opacity(0.55)
    public static let tintDark = Color(red: 0.1098, green: 0.1098, blue: 0.1176).opacity(0.42)
    public static let topHighlightLight: Double = 0.32
    public static let topHighlightDark: Double = 0.18
    public static let topHighlightRatio: CGFloat = 0.45
    public static let bottomReflectionLight: Double = 0.05
    public static let bottomReflectionDark: Double = 0.03
    public static let borderWidth: CGFloat = 0.75
    public static let borderTopLight: Double = 0.60
    public static let borderBottomLight: Double = 0.15
    public static let borderTopDark: Double = 0.35
    public static let borderBottomDark: Double = 0.08
    public static let innerHighlightLight: Double = 0.40
    public static let innerHighlightDark: Double = 0.25

    // 封面
    public static let artSize: CGFloat = 48
    public static let artMinSize: CGFloat = 36
    public static let artRadius: CGFloat = 10
    public static let artMinRadius: CGFloat = 8
    public static let artLeft: CGFloat = 12
    public static let artGap: CGFloat = 12

    // 文字
    public static let titleSize: CGFloat = 15
    public static let titleLineHeight: CGFloat = 18
    public static let titleTracking: CGFloat = -0.2
    public static let subSize: CGFloat = 13
    public static let subLineHeight: CGFloat = 16
    public static let subAlpha: Double = 0.60
    public static let textGap: CGFloat = 2
    public static let controlReserve: CGFloat = 150

    // 控件
    public static let iconTransport: CGFloat = 20
    public static let iconPlay: CGFloat = 22
    public static let iconSecondary: CGFloat = 18
    public static let hitTransport: CGFloat = 40
    public static let hitPlay: CGFloat = 44
    public static let hitSecondary: CGFloat = 36
    public static let spacingTransport: CGFloat = 4
    public static let spacingPlay: CGFloat = 6
    public static let spacingSecondary: CGFloat = 2
    public static let controlsRight: CGFloat = 12
    public static let secondaryAlpha: Double = 0.70

    // 进度条
    public static let progressHeight: CGFloat = 3
    public static let progressRadius: CGFloat = 1.5
    public static let progressTopGap: CGFloat = 6
    public static let progressSide: CGFloat = 12
    public static let progressTrackAlpha: Double = 0.20
    public static let progressFillAlpha: Double = 0.90
    public static let progressHitHeight: CGFloat = 24

    // 动效
    public static let pressScale: CGFloat = 0.92
    public static let pressDuration: Double = 0.15
    public static let expandDamping: CGFloat = 0.82
    public static let expandResponse: Double = 0.35
    public static let minimizeDuration: Double = 0.20
    public static let artCrossfade: Double = 0.25
}

// MARK: - 2. 公开 UIBlurEffect 包装（替代 iOS 26 UIGlassEffect）

public struct LGVisualEffectBlur: UIViewRepresentable {
    public var style: UIBlurEffect.Style = .systemUltraThinMaterial
    public init(style: UIBlurEffect.Style = .systemUltraThinMaterial) { self.style = style }

    public func makeUIView(context: Context) -> UIVisualEffectView {
        let view = UIVisualEffectView(effect: UIBlurEffect(style: style))
        view.isUserInteractionEnabled = false
        return view
    }
    public func updateUIView(_ uiView: UIVisualEffectView, context: Context) {
        if (uiView.effect as? UIBlurEffect)?.style != style {
            uiView.effect = UIBlurEffect(style: style)
        }
    }
}

// MARK: - 3. 播放状态模型（MPNowPlayingInfoCenter，0.5s 刷新）

@MainActor
public final class LGNowPlayingModel: ObservableObject {
    @Published public var title: String = "未播放"
    @Published public var subtitle: String = ""
    @Published public var artwork: UIImage?
    @Published public var artworkKey: String = ""
    @Published public var duration: Double = 0
    @Published public var elapsed: Double = 0
    @Published public var isPlaying: Bool = false

    private var observers: [NSObjectProtocol] = []
    private var lastSync = CACurrentMediaTime()

    public init() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: .MPMusicPlayerControllerNowPlayingItemDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        })
        observers.append(nc.addObserver(forName: .MPMusicPlayerControllerPlaybackStateDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        })
        observers.append(nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        })
    }

    deinit { observers.forEach { NotificationCenter.default.removeObserver($0) } }

    public func refresh() {
        let info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        let newTitle = (info[MPMediaItemPropertyTitle] as? String) ?? "未播放"
        let artist = (info[MPMediaItemPropertyArtist] as? String) ?? ""
        let album = (info[MPMediaItemPropertyAlbumTitle] as? String) ?? ""
        let sub = [artist, album].filter { !$0.isEmpty }.joined(separator: " — ")
        let dur = (info[MPMediaItemPropertyPlaybackDuration] as? Double) ?? 0
        let now = CACurrentMediaTime()
        let dt = max(0, now - lastSync)
        lastSync = now
        let rate = (info[MPNowPlayingInfoPropertyPlaybackRate] as? Double) ?? 0
        let rawElapsed = (info[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double) ?? 0

        if title != newTitle || duration != dur {
            title = newTitle
            duration = dur
            elapsed = rawElapsed
        } else if rate > 0.01 {
            elapsed = min(dur > 0 ? dur : elapsed + dt * rate, elapsed + dt * rate)
        }
        subtitle = sub
        isPlaying = rate > 0.01

        if let art = info[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork {
            let key = "\(newTitle)|\(sub)"
            if key != artworkKey {
                artworkKey = key
                let img = art.image(at: CGSize(width: 96, height: 96))
                withAnimation(.easeInOut(duration: LG.artCrossfade)) { artwork = img }
            }
        } else if !newTitle.isEmpty && artworkKey != newTitle {
            artworkKey = newTitle
            withAnimation(.easeInOut(duration: LG.artCrossfade)) { artwork = nil }
        }
    }
}

// MARK: - 4. 液态玻璃悬浮底栏（SwiftUI）

public struct LiquidGlassMiniPlayerBar: View {
    @ObservedObject var model: LGNowPlayingModel
    @State private var minimized: Bool = false
    @State private var seeking: Bool = false
    @State private var dragProgress: Double = 0
    @Environment(\.colorScheme) private var scheme

    public var onExpand: () -> Void
    public var onLyrics: () -> Void
    public var onQueue: () -> Void

    public init(model: LGNowPlayingModel,
                onExpand: @escaping () -> Void = {},
                onLyrics: @escaping () -> Void = {},
                onQueue: @escaping () -> Void = {}) {
        self.model = model
        self.onExpand = onExpand
        self.onLyrics = onLyrics
        self.onQueue = onQueue
    }

    private var dark: Bool { scheme == .dark }
    private var hasProgress: Bool { model.duration > 0.5 && !minimized }
    private var barHeight: CGFloat { minimized ? LG.minHeight : (hasProgress ? LG.heightWithProgress : LG.height) }

    public var body: some View {
        GeometryReader { geo in
            let safe = geo.safeAreaInsets
            let landscape = geo.size.width > geo.size.height
            let margin = landscape ? LG.marginLandscape : LG.marginPortrait
            let w = min(min(geo.size.width * LG.widthRatio, LG.maxWidth), geo.size.width - margin * 2)
            ZStack(alignment: .bottom) {
                Color.clear
                barContent(width: w)
                    .frame(width: w, height: barHeight)
                    .padding(.bottom, safe.bottom + LG.bottomOffset)
            }
        }
        .ignoresSafeArea()
        .onReceive(Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()) { _ in
            model.refresh()
        }
        .onAppear { model.refresh() }
    }

    @ViewBuilder
    private func barContent(width: CGFloat) -> some View {
        let radius = min(LG.cornerRadius, barHeight * 0.5)
        ZStack {
            glassBackground(radius: radius)
            HStack(spacing: 0) {
                artwork
                    .padding(.leading, LG.artLeft)
                VStack(alignment: .leading, spacing: LG.textGap) {
                    Text(model.title)
                        .font(.system(size: LG.titleSize, weight: .semibold))
                        .tracking(LG.titleTracking)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(height: LG.titleLineHeight, alignment: .leading)
                        .foregroundColor(.primary)
                    Text(model.subtitle)
                        .font(.system(size: LG.subSize, weight: .regular))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(height: LG.subLineHeight, alignment: .leading)
                        .foregroundColor(.primary.opacity(LG.subAlpha))
                }
                .padding(.leading, LG.artGap)
                .frame(maxWidth: .infinity, alignment: .leading)
                controls
            }
            .padding(.horizontal, LG.paddingH)
            .padding(.vertical, LG.paddingV)
            .frame(width: width, height: minimized ? barHeight : barHeight - (hasProgress ? (LG.progressTopGap + LG.progressHeight) : 0), alignment: .center)

            if hasProgress {
                progressBar(width: width)
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .padding(.bottom, LG.paddingV)
            }
        }
        .frame(width: width, height: barHeight)
        .contentShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .gesture(DragGesture(minimumDistance: 14).onEnded { v in
            if v.translation.height < -24 {
                if minimized {
                    withAnimation(.spring(response: LG.expandResponse, dampingFraction: LG.expandDamping)) { minimized = false }
                } else {
                    onExpand()
                }
            } else if v.translation.height > 24 {
                withAnimation(.easeOut(duration: LG.minimizeDuration)) { minimized = true }
            }
        })
        .onTapGesture(count: 2) {
            withAnimation(.spring(response: LG.expandResponse, dampingFraction: LG.expandDamping)) { minimized.toggle() }
        }
    }

    // 玻璃本体：模糊 + 浅/深 tint + 顶部高光 + 底部反光 + 0.75pt 渐变描边 + 内高光 + 双层投影
    @ViewBuilder
    private func glassBackground(radius: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        ZStack {
            // 两层柔和投影
            shape.fill(Color.clear)
                .shadow(color: .black.opacity(dark ? 0.45 : 0.18),
                        radius: dark ? 28 : 24, x: 0, y: dark ? 10 : 8)
            shape.fill(Color.clear)
                .shadow(color: .black.opacity(0.08), radius: 2, x: 0, y: 1)

            // 裁剪后的玻璃内容
            ZStack {
                LGVisualEffectBlur(style: .systemUltraThinMaterial)
                (dark ? LG.tintDark : LG.tintLight)
                LinearGradient(colors: [Color.white.opacity(dark ? LG.topHighlightDark : LG.topHighlightLight), .clear],
                               startPoint: .top, endPoint: .bottom)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .mask(GeometryReader { g in
                        LinearGradient(colors: [.black, .black, .clear],
                                       startPoint: .top, endPoint: .bottom)
                            .frame(height: g.size.height * LG.topHighlightRatio)
                            .frame(maxHeight: .infinity, alignment: .top)
                    })
                LinearGradient(colors: [.clear, Color.white.opacity(dark ? LG.bottomReflectionDark : LG.bottomReflectionLight)],
                               startPoint: .top, endPoint: .bottom)
                    .mask(VStack(spacing: 0) { Spacer(); Color.black.frame(height: barHeight * 0.28) })
            }
            .clipShape(shape)

            // 极细白色高光描边
            shape.strokeBorder(
                LinearGradient(colors: [
                    Color.white.opacity(dark ? LG.borderTopDark : LG.borderTopLight),
                    Color.white.opacity(((dark ? LG.borderTopDark : LG.borderTopLight) + (dark ? LG.borderBottomDark : LG.borderBottomLight)) * 0.5),
                    Color.white.opacity(dark ? LG.borderBottomDark : LG.borderBottomLight)
                ], startPoint: .top, endPoint: .bottom),
                lineWidth: LG.borderWidth
            )
            // 内阴影顶线 inset 0 1 0
            VStack {
                Rectangle()
                    .fill(Color.white.opacity(dark ? LG.innerHighlightDark : LG.innerHighlightLight))
                    .frame(height: 1)
                    .mask(LinearGradient(colors: [.clear, .black, .black, .clear], startPoint: .leading, endPoint: .trailing))
                Spacer()
            }
            .clipShape(shape)
        }
    }

    private var artwork: some View {
        let size = minimized ? LG.artMinSize : LG.artSize
        let radius = minimized ? LG.artMinRadius : LG.artRadius
        return ZStack {
            if let img = model.artwork {
                Image(uiImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .transition(.opacity)
            } else {
                Image(systemName: "music.note")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundColor(.white.opacity(0.75))
            }
        }
        .frame(width: size, height: size)
        .background(Color.white.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .shadow(color: .black.opacity(0.20), radius: 6, x: 0, y: 2)
        .animation(.easeInOut(duration: LG.artCrossfade), value: model.artworkKey)
    }

    private var controls: some View {
        HStack(spacing: 0) {
            LGPressButton(action: { MPMusicPlayerController.systemMusicPlayer().skipToPreviousItem() }) {
                Image(systemName: "backward.end.fill").font(.system(size: LG.iconTransport, weight: .semibold))
            }.frame(width: LG.hitTransport, height: LG.hitTransport)
            Spacer().frame(width: LG.spacingTransport)

            LGPressButton(action: togglePlay) {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: LG.iconPlay, weight: .semibold))
            }.frame(width: LG.hitPlay, height: LG.hitPlay)
            Spacer().frame(width: LG.spacingPlay)

            LGPressButton(action: { MPMusicPlayerController.systemMusicPlayer().skipToNextItem() }) {
                Image(systemName: "forward.end.fill").font(.system(size: LG.iconTransport, weight: .semibold))
            }.frame(width: LG.hitTransport, height: LG.hitTransport)

            if !minimized {
                Spacer().frame(width: 10)
                AirPlayRouteButton()
                    .frame(width: LG.hitSecondary, height: LG.hitSecondary)
                    .foregroundColor(.primary.opacity(LG.secondaryAlpha))
                Spacer().frame(width: LG.spacingSecondary)
                LGPressButton(action: onLyrics) {
                    Image(systemName: "quote.bubble").font(.system(size: LG.iconSecondary, weight: .semibold))
                }
                .frame(width: LG.hitSecondary, height: LG.hitSecondary)
                .foregroundColor(.primary.opacity(LG.secondaryAlpha))
                Spacer().frame(width: LG.spacingSecondary)
                LGPressButton(action: onQueue) {
                    Image(systemName: "list.bullet").font(.system(size: LG.iconSecondary, weight: .semibold))
                }
                .frame(width: LG.hitSecondary, height: LG.hitSecondary)
                .foregroundColor(.primary.opacity(LG.secondaryAlpha))
            }
        }
        .foregroundColor(.primary)
        .animation(.easeOut(duration: LG.minimizeDuration), value: minimized)
        .frame(minWidth: LG.controlReserve, alignment: .trailing)
    }

    private func togglePlay() {
        let p = MPMusicPlayerController.systemMusicPlayer()
        if p.playbackState == .playing { p.pause() } else { p.play() }
        model.refresh()
    }

    @ViewBuilder
    private func progressBar(width: CGFloat) -> some View {
        let progress = seeking ? dragProgress : (model.duration > 0 ? model.elapsed / model.duration : 0)
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(LG.progressTrackAlpha))
                    .frame(height: LG.progressHeight)
                Capsule().fill(Color.white.opacity(LG.progressFillAlpha))
                    .frame(width: max(LG.progressHeight, g.size.width * CGFloat(min(max(progress, 0), 1))),
                           height: LG.progressHeight)
            }
            .frame(maxHeight: .infinity, alignment: .center)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { v in
                    seeking = true
                    dragProgress = Double(min(max(v.location.x / max(1, g.size.width), 0), 1))
                }
                .onEnded { v in
                    let p = Double(min(max(v.location.x / max(1, g.size.width), 0), 1))
                    let target = p * model.duration
                    let mp = MPMusicPlayerController.systemMusicPlayer()
                    mp.currentPlaybackTime = target
                    model.elapsed = target
                    seeking = false
                })
        }
        .frame(height: LG.progressHitHeight)
        .padding(.horizontal, LG.progressSide)
    }
}

// MARK: - 5. 按钮按压缩放 0.92 / 0.15s ease-out

public struct LGPressButton<Label: View>: View {
    let action: () -> Void
    @ViewBuilder let label: () -> Label
    public init(action: @escaping () -> Void, @ViewBuilder label: @escaping () -> Label) {
        self.action = action
        self.label = label
    }
    public var body: some View {
        Button(action: action) { label() }
            .buttonStyle(LGPressStyle())
    }
}

public struct LGPressStyle: ButtonStyle {
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? LG.pressScale : 1.0)
            .animation(.easeOut(duration: LG.pressDuration), value: configuration.isPressed)
            .contentShape(Rectangle())
    }
}

// MARK: - 6. 隔空播放（AVRoutePickerView）

public struct AirPlayRouteButton: UIViewRepresentable {
    public func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.backgroundColor = .clear
        v.prioritizesVideoDevices = false
        v.tintColor = .label
        return v
    }
    public func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

// MARK: - 7. 挂载到 Music App：UIHostingController 示例
// 在 Logos 中 hook MusicApplication.MiniPlayerViewController，把该 controller 的 view 设为 hidden
// 后加到同一容器/窗口的底部；或直接使用主工程 ObjC 版 AM27LiquidBarApply(hostView)。

public final class LiquidGlassBarHostController: UIViewController {
    private let model = LGNowPlayingModel()
    private var hosting: UIHostingController<LiquidGlassMiniPlayerBar>?

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        let root = LiquidGlassMiniPlayerBar(model: model,
                                            onExpand: { [weak self] in self?.expandNowPlaying() },
                                            onLyrics: { [weak self] in self?.openLyrics() },
                                            onQueue: { [weak self] in self?.openQueue() })
        let h = UIHostingController(rootView: root)
        h.view.backgroundColor = .clear
        h.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(h)
        view.addSubview(h.view)
        NSLayoutConstraint.activate([
            h.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            h.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            h.view.topAnchor.constraint(equalTo: view.topAnchor),
            h.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        h.didMove(toParent: self)
        hosting = h
    }

    private func expandNowPlaying() {
        // 示例：向 Music 原生 MiniPlayer 的展开入口发通知/调用原生 VC；
        // 集成版由 AM27LiquidGlassBar 的 tryExpandNative 自动转发。
        NotificationCenter.default.post(name: Notification.Name("AM27LiquidBarExpandRequested"), object: nil)
    }
    private func openLyrics() {
        NotificationCenter.default.post(name: Notification.Name("AM27LiquidBarLyricsRequested"), object: nil)
    }
    private func openQueue() {
        NotificationCenter.default.post(name: Notification.Name("AM27LiquidBarQueueRequested"), object: nil)
    }
}
