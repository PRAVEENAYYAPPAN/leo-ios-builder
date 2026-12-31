import AVFoundation
import SwiftUI
import UIKit

// MARK: - Zero-Chrome 60 FPS Hardware AVPlayerLayer Host (Audio-Free so GeminiLiveClient Mic/Voice Starts Concurrently at 0ms)

private final class LeoGlitchPlayerUIView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }

    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    private var player: AVPlayer?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isUserInteractionEnabled = false
        playerLayer.videoGravity = .resizeAspectFill
        playerLayer.backgroundColor = UIColor.black.cgColor
        setupAndPlay()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupAndPlay() {
        let videoURL =
            Bundle.main.url(forResource: "leo_lion_walk_intro", withExtension: "mp4") ??
            Bundle.main.url(forResource: "leo_lion_walk_intro", withExtension: "mp4", subdirectory: "Resources")
        guard let url = videoURL else { return }

        let asset = AVURLAsset(url: url)
        let item = AVPlayerItem(asset: asset)
        let avPlayer = AVPlayer(playerItem: item)
        avPlayer.isMuted = true
        avPlayer.automaticallyWaitsToMinimizeStalling = false
        playerLayer.player = avPlayer
        self.player = avPlayer
        avPlayer.playImmediately(atRate: 1.0)
    }

    func stop() {
        player?.pause()
        playerLayer.player = nil
        player = nil
    }

    deinit {
        player?.pause()
    }
}

private struct LeoGlitchVideoPlayerRepresentable: UIViewRepresentable {
    func makeUIView(context: Context) -> LeoGlitchPlayerUIView {
        LeoGlitchPlayerUIView(frame: .zero)
    }

    func updateUIView(_ uiView: LeoGlitchPlayerUIView, context: Context) {}

    static func dismantleUIView(_ uiView: LeoGlitchPlayerUIView, coordinator: ()) {
        uiView.stop()
    }
}

// MARK: - Bespoke South Indian / Tamil Blockbuster Vector Shapes (240x74 Design Space)

private enum KollywoodGlyphKind {
    case L, E, O
}

private struct KollywoodGlyphShape: Shape {
    let kind: KollywoodGlyphKind

    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 240.0
        let sy = rect.height / 74.0
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy)
        }

        var p = Path()
        switch kind {
        case .L:
            p.move(to: pt(15, 12))
            p.addLine(to: pt(42, 12))
            p.addLine(to: pt(38, 18))
            p.addLine(to: pt(38, 48))
            p.addLine(to: pt(70, 48))
            p.addLine(to: pt(78, 40))
            p.addLine(to: pt(74, 62))
            p.addLine(to: pt(19, 62))
            p.addLine(to: pt(22, 56))
            p.addLine(to: pt(22, 18))
            p.closeSubpath()

        case .E:
            p.move(to: pt(83, 12))
            p.addLine(to: pt(148, 12))
            p.addLine(to: pt(143, 24))
            p.addLine(to: pt(105, 24))
            p.addLine(to: pt(105, 31))
            p.addLine(to: pt(136, 31))
            p.addLine(to: pt(143, 36.5))
            p.addLine(to: pt(136, 42))
            p.addLine(to: pt(105, 42))
            p.addLine(to: pt(105, 49))
            p.addLine(to: pt(142, 49))
            p.addLine(to: pt(149, 41))
            p.addLine(to: pt(145, 62))
            p.addLine(to: pt(87, 62))
            p.addLine(to: pt(90, 56))
            p.addLine(to: pt(90, 18))
            p.closeSubpath()

        case .O:
            // Outer octagonal chiseled shield with sharp talon spurs
            p.move(to: pt(170, 11))
            p.addLine(to: pt(209, 11))
            p.addLine(to: pt(221, 23))
            p.addLine(to: pt(221, 51))
            p.addLine(to: pt(226, 57))
            p.addLine(to: pt(209, 63))
            p.addLine(to: pt(170, 63))
            p.addLine(to: pt(158, 51))
            p.addLine(to: pt(158, 23))
            p.addLine(to: pt(153, 17))
            p.closeSubpath()

            // Inner vertical diamond-octagon counter (even-odd cutout)
            p.move(to: pt(181, 23))
            p.addLine(to: pt(198, 23))
            p.addLine(to: pt(204, 29))
            p.addLine(to: pt(204, 45))
            p.addLine(to: pt(198, 51))
            p.addLine(to: pt(181, 51))
            p.addLine(to: pt(175, 45))
            p.addLine(to: pt(175, 29))
            p.closeSubpath()
        }
        return p
    }
}

private struct KollywoodSlashClipShape: Shape {
    let isUpperHalf: Bool

    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 240.0
        let sy = rect.height / 74.0
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy)
        }
        var p = Path()
        if isUpperHalf {
            p.move(to: pt(0, 0))
            p.addLine(to: pt(240, 0))
            p.addLine(to: pt(240, 21.8))
            p.addLine(to: pt(0, 50.2))
            p.closeSubpath()
        } else {
            p.move(to: pt(0, 50.2))
            p.addLine(to: pt(240, 21.8))
            p.addLine(to: pt(240, 74))
            p.addLine(to: pt(0, 74))
            p.closeSubpath()
        }
        return p
    }
}

private struct KollywoodKatanaBeamShape: Shape {
    let inset: CGFloat

    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 240.0
        let sy = rect.height / 74.0
        var p = Path()
        let x1: CGFloat = 8.0 + inset
        let y1: CGFloat = 50.4 - inset * 0.12
        let x2: CGFloat = 232.0 - inset
        let y2: CGFloat = 21.6 + inset * 0.12
        p.move(to: CGPoint(x: rect.minX + x1 * sx, y: rect.minY + y1 * sy))
        p.addLine(to: CGPoint(x: rect.minX + x2 * sx, y: rect.minY + y2 * sy))
        return p
    }
}

private struct KollywoodFlankBladesShape: Shape {
    let isLeft: Bool

    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 240.0
        let sy = rect.height / 74.0
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy)
        }
        var p = Path()
        if isLeft {
            p.move(to: pt(18, 68))
            p.addLine(to: pt(96, 66.8))
            p.addLine(to: pt(96, 69.4))
            p.closeSubpath()
        } else {
            p.move(to: pt(222, 68))
            p.addLine(to: pt(144, 66.8))
            p.addLine(to: pt(144, 69.4))
            p.closeSubpath()
        }
        return p
    }
}

// MARK: - Cold-Launch Fullscreen Intro View (Disappears 100% after 2.75s into Unchanged Normal Leo UI)

struct LeoColdLaunchIntroView: View {
    let onFinished: () -> Void

    @State private var startedAt = Date()
    @State private var didFinish = false

    private let totalDuration: Double = 2.70
    private let crimson = Color(red: 1.0, green: 0.1216, blue: 0.1804) // #FF1F2E
    private let deepCrimson = Color(red: 0.4706, green: 0.0, blue: 0.0392) // #78000A

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { timeline in
            let elapsed = max(0.0, timeline.date.timeIntervalSince(startedAt))
            let shake = computeBassShake(elapsed)
            let fadeOut = elapsed >= 2.34 ? max(0.0, 1.0 - (elapsed - 2.34) / 0.36) : 1.0

            ZStack(alignment: .bottom) {
                Color.black.ignoresSafeArea()

                // 1. 60 FPS Butter-Smooth Walking Lion (Strict Red / White / Black + Crisp OLED Clarity Boost)
                LeoGlitchVideoPlayerRepresentable()
                    .contrast(1.14)
                    .saturation(1.18)
                    .brightness(0.06)
                    .ignoresSafeArea()

                // 2. Compact Bottom Floor Vignette & Tamil Blockbuster Title Card Near the Lion's Front Paws/Feet
                VStack(spacing: 0) {
                    Spacer()

                    ZStack(alignment: .bottom) {
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0.0),
                                .init(color: Color.black.opacity(0.48), location: 0.46),
                                .init(color: Color.black.opacity(0.92), location: 0.90),
                                .init(color: .black, location: 1.0),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: 162)

                        // Anamorphic Red-White Cinema Horizon Laser Flare right under the Lion's feet (0.68s)
                        let flareState = computeHorizonFlare(elapsed)
                        if flareState.opacity > 0.005 {
                            ZStack {
                                Capsule()
                                    .fill(
                                        LinearGradient(
                                            stops: [
                                                .init(color: crimson.opacity(0.0), location: 0.0),
                                                .init(color: crimson, location: 0.24),
                                                .init(color: .white, location: 0.50),
                                                .init(color: crimson, location: 0.76),
                                                .init(color: crimson.opacity(0.0), location: 1.0),
                                            ],
                                            startPoint: .leading,
                                            endPoint: .trailing
                                        )
                                    )
                                    .frame(height: 3.5)
                                    .shadow(color: crimson.opacity(0.95), radius: 10, x: 0, y: 0)
                            }
                            .padding(.horizontal, 22)
                            .scaleEffect(x: flareState.scaleX, y: 1.0, anchor: .center)
                            .opacity(flareState.opacity)
                            .padding(.bottom, 64)
                        }

                        // Chiseled White & Crimson-Red South Indian / Tamil Cinema Title Card ("L · E · O")
                        kollywoodTitleCard(elapsed: elapsed)
                            .frame(width: 266, height: 82)
                            .padding(.bottom, 36)
                    }
                }
                .ignoresSafeArea(edges: .bottom)
            }
            .offset(x: shake.width, y: shake.height)
            .opacity(fadeOut)
            .background(Color.black.ignoresSafeArea())
        }
        .allowsHitTesting(false)
        .onAppear {
            startedAt = Date()
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(totalDuration * 1_000_000_000))
                guard !didFinish else { return }
                didFinish = true
                onFinished()
            }
        }
    }

    // MARK: - Title Card Vector Composite

    @ViewBuilder
    private func kollywoodTitleCard(elapsed: Double) -> some View {
        let master = computeMasterGlitchOut(elapsed)
        let shear = computeUpperBevelShear(elapsed)
        let slashProgress = computeBladeSlashTrim(elapsed)
        let flank = computeFlankScale(elapsed)
        let sheenX = computeMetallicSheenOffset(elapsed)

        ZStack {
            // Flanking Crimson & Stark-White Kollywood Accent Blades
            if flank.opacity > 0.01 {
                ZStack {
                    KollywoodFlankBladesShape(isLeft: true)
                        .fill(crimson)
                    KollywoodFlankBladesShape(isLeft: false)
                        .fill(crimson)
                    RoundedRectangle(cornerRadius: 1.2)
                        .fill(Color.white)
                        .frame(width: 31, height: 2.5)
                        .position(x: 124, y: 70.2)
                }
                .scaleEffect(x: flank.scaleX, y: 1.0, anchor: .center)
                .opacity(flank.opacity)
            }

            // AE RGB Glitch Echo Ghosts during mid-hold twitch (1.74s) & shatter-out (2.28s+)
            if abs(master.rgbSplitX) > 0.2 {
                threeGlyphGroup(elapsed: elapsed)
                    .colorMultiply(crimson)
                    .offset(x: -master.rgbSplitX, y: 0.5)
                    .opacity(0.75 * master.opacity)
                threeGlyphGroup(elapsed: elapsed)
                    .offset(x: master.rgbSplitX * 0.65, y: -0.5)
                    .opacity(0.55 * master.opacity)
            }

            // Lower Chiseled Half (Anchored solid on baseline)
            threeGlyphGroup(elapsed: elapsed)
                .clipShape(KollywoodSlashClipShape(isUpperHalf: false))

            // Upper Chiseled Half (Physically shears +3.3pt right & -1.1pt up along the katana cut at 1.14s!)
            threeGlyphGroup(elapsed: elapsed)
                .offset(x: shear.width, y: shear.height)
                .clipShape(KollywoodSlashClipShape(isUpperHalf: true))

            // Blazing Crimson + White-Hot Diagonal Katana Blade Slash Beam
            if slashProgress.opacity > 0.01 {
                KollywoodKatanaBeamShape(inset: 0)
                    .trim(from: 0, to: slashProgress.trimEnd)
                    .stroke(crimson, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                    .shadow(color: crimson, radius: 6)
                    .opacity(slashProgress.opacity)

                KollywoodKatanaBeamShape(inset: 4)
                    .trim(from: 0, to: slashProgress.trimEnd)
                    .stroke(Color.white, style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
                    .opacity(slashProgress.opacity)
            }

            // High-Intensity Specular Metallic Sheen Sweep across the Chiseled Letters
            if let sx = sheenX {
                LinearGradient(
                    stops: [
                        .init(color: crimson.opacity(0.0), location: 0.0),
                        .init(color: crimson.opacity(0.42), location: 0.35),
                        .init(color: Color.white.opacity(0.92), location: 0.54),
                        .init(color: Color.white.opacity(0.0), location: 1.0),
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(width: 54, height: 68)
                .rotationEffect(.degrees(-22))
                .offset(x: sx)
                .blendMode(.screen)
                .mask(threeGlyphGroup(elapsed: elapsed))
            }
        }
        .shadow(color: crimson.opacity(0.62 * master.opacity), radius: 10, x: 0, y: 3)
        .scaleEffect(x: master.scaleX, y: 1.0, anchor: .center)
        .offset(x: master.offsetX, y: master.offsetY)
        .opacity(master.opacity)
    }

    @ViewBuilder
    private func threeGlyphGroup(elapsed: Double) -> some View {
        ZStack {
            singleChiseledGlyph(.L, anchorX: 0.20, slamStart: 0.72, elapsed: elapsed)
            singleChiseledGlyph(.E, anchorX: 0.49, slamStart: 0.84, elapsed: elapsed)
            singleChiseledGlyph(.O, anchorX: 0.79, slamStart: 0.96, elapsed: elapsed)
        }
    }

    @ViewBuilder
    private func singleChiseledGlyph(
        _ kind: KollywoodGlyphKind,
        anchorX: CGFloat,
        slamStart: Double,
        elapsed: Double
    ) -> some View {
        let slam = computeLetterSlam(elapsed: elapsed, start: slamStart)
        let fillStyle = FillStyle(eoFill: kind == .O, antialiased: true)
        let faceGrad = LinearGradient(
            stops: [
                .init(color: .white, location: 0.0),
                .init(color: Color(white: 0.975), location: 0.48),
                .init(color: Color(white: 0.888), location: 0.54),
                .init(color: .white, location: 1.0),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        let red3DGrad = LinearGradient(
            colors: [crimson, Color(red: 0.82, green: 0.0, blue: 0.08), deepCrimson],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        let rimGrad = LinearGradient(
            stops: [
                .init(color: .white, location: 0.0),
                .init(color: crimson, location: 0.36),
                .init(color: Color(red: 0.72, green: 0.0, blue: 0.07), location: 1.0),
            ],
            startPoint: .top,
            endPoint: .bottom
        )

        if slam.opacity > 0.005 {
            ZStack {
                // Deep 3D Crimson-Red Block Extrusion
                KollywoodGlyphShape(kind: kind)
                    .fill(red3DGrad, style: fillStyle)
                    .offset(x: 3.5, y: 3.9)

                // Mid Crimson Bevel Wall
                KollywoodGlyphShape(kind: kind)
                    .fill(crimson, style: fillStyle)
                    .offset(x: 1.75, y: 1.95)

                // Crisp Stark-White Chiseled Cinema Face
                KollywoodGlyphShape(kind: kind)
                    .fill(faceGrad, style: fillStyle)

                // Razor White & Crimson Bevel Rim
                KollywoodGlyphShape(kind: kind)
                    .stroke(rimGrad, style: StrokeStyle(lineWidth: 1.2, lineJoin: .miter, miterLimit: 6))
            }
            .scaleEffect(slam.scale, anchor: UnitPoint(x: anchorX, y: 0.50))
            .opacity(slam.opacity)
        }
    }

    // MARK: - 60 FPS Keyframe Curves (100% Synced to Preview Choreography)

    private func computeLetterSlam(elapsed: Double, start: Double) -> (scale: CGFloat, opacity: Double) {
        if elapsed < start {
            return (2.45, 0.0)
        }
        let dt = elapsed - start
        if dt < 0.065 {
            let p = dt / 0.065
            let eased = 1.0 - pow(1.0 - p, 3.0)
            return (CGFloat(2.45 - (2.45 - 0.94) * eased), min(1.0, p * 1.8))
        } else if dt < 0.115 {
            let p = (dt - 0.065) / 0.050
            return (CGFloat(0.94 + (1.0 - 0.94) * p), 1.0)
        }
        return (1.0, 1.0)
    }

    private func computeUpperBevelShear(_ t: Double) -> CGSize {
        if t < 1.13 { return .zero }
        if t < 1.175 {
            let p = (t - 1.13) / 0.045
            return CGSize(width: 4.5 * p, height: -1.55 * p)
        }
        if t < 1.24 {
            let p = (t - 1.175) / 0.065
            return CGSize(width: 4.5 - 1.3 * p, height: -1.55 + 0.5 * p)
        }
        return CGSize(width: 3.2, height: -1.05)
    }

    private func computeBladeSlashTrim(_ t: Double) -> (trimEnd: CGFloat, opacity: Double) {
        if t < 1.12 { return (0.0, 0.0) }
        if t < 1.20 {
            let p = (t - 1.12) / 0.08
            return (CGFloat(min(1.0, p)), min(1.0, p * 2.2))
        }
        if t < 2.28 {
            return (1.0, 0.92)
        }
        if t < 2.58 {
            let p = (t - 2.28) / 0.30
            return (1.0, max(0.0, 0.92 * (1.0 - p)))
        }
        return (1.0, 0.0)
    }

    private func computeHorizonFlare(_ t: Double) -> (scaleX: CGFloat, opacity: Double) {
        if t < 0.63 { return (0.05, 0.0) }
        if t < 0.72 {
            let p = (t - 0.63) / 0.09
            return (CGFloat(0.05 + 1.07 * p), min(1.0, p * 1.5))
        }
        if t < 1.12 {
            return (1.0, 0.90)
        }
        if t < 1.20 {
            return (1.18, 1.0)
        }
        if t < 2.26 {
            return (0.96, 0.72)
        }
        if t < 2.62 {
            let p = (t - 2.26) / 0.36
            return (CGFloat(0.96 + 0.28 * p), max(0.0, 0.72 * (1.0 - p)))
        }
        return (1.24, 0.0)
    }

    private func computeFlankScale(_ t: Double) -> (scaleX: CGFloat, opacity: Double) {
        if t < 1.01 { return (0.01, 0.0) }
        if t < 1.20 {
            let p = (t - 1.01) / 0.19
            let eased = 1.0 - pow(1.0 - p, 3.0)
            return (CGFloat(eased), min(1.0, p * 1.6))
        }
        if t < 2.26 {
            return (1.0, 1.0)
        }
        if t < 2.60 {
            let p = (t - 2.26) / 0.34
            return (CGFloat(1.0 + 0.28 * p), max(0.0, 1.0 - p))
        }
        return (1.28, 0.0)
    }

    private func computeMetallicSheenOffset(_ t: Double) -> CGFloat? {
        if t < 1.21 || t > 2.10 { return nil }
        let p = (t - 1.21) / (2.10 - 1.21)
        return CGFloat(-165.0 + 330.0 * p)
    }

    private func computeBassShake(_ t: Double) -> CGSize {
        let impacts: [(Double, CGFloat, CGFloat)] = [
            (0.74, -2.6, 2.1),
            (0.86, 2.6, 2.1),
            (0.98, -3.1, 2.6),
            (1.14, 3.6, -2.2),
        ]
        for (start, dx, dy) in impacts {
            let dt = t - start
            if dt >= 0 && dt < 0.075 {
                let phase = dt / 0.075
                let decay = CGFloat(1.0 - phase)
                let flip: CGFloat = dt < 0.038 ? 1.0 : -0.78
                return CGSize(width: dx * flip * decay, height: dy * flip * decay)
            }
        }
        return .zero
    }

    private func computeMasterGlitchOut(_ t: Double) -> (
        opacity: Double,
        offsetX: CGFloat,
        offsetY: CGFloat,
        scaleX: CGFloat,
        rgbSplitX: CGFloat
    ) {
        // Synchronized 3-frame AE RGB micro-twitch at 1.72s-1.76s while keeping the title razor-crisp!
        if t >= 1.715 && t < 1.740 {
            return (1.0, -1.8, 0.4, 1.01, 2.8)
        }
        if t >= 1.740 && t < 1.765 {
            return (1.0, 2.1, -0.4, 1.0, -2.6)
        }
        if t < 2.28 {
            return (1.0, 0.0, 0.0, 1.0, 0.0)
        }
        // Synchronized AE Glitch Shatter-Out (2.28s -> 2.68s)
        if t < 2.34 {
            return (0.94, -3.2, 0.6, 1.02, 3.6)
        }
        if t < 2.68 {
            let p = (t - 2.34) / 0.34
            let eased = p * p
            let split: CGFloat = p < 0.35 ? 2.4 : 0.0
            return (max(0.0, 1.0 - eased), 0.0, 0.0, CGFloat(1.0 + 0.06 * eased), split)
        }
        return (0.0, 0.0, 0.0, 1.06, 0.0)
    }
}
