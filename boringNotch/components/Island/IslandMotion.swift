//
//  IslandMotion.swift
//  boringNotch
//
//  Motion layer for the floating (no-notch) island. Adapted from the IslandMotionKit handover
//  package: one stable SwiftUI surface whose geometry is interpolated by a single spring, so an
//  open/close can be reversed mid-flight and the top-centre anchor never moves.
//
//  Adaptations for this project:
//  - geometry targets come from the host (real closed / paired / expanded sizes), not the package
//    defaults
//  - main content is laid out at its *target* size and revealed by the animated shape, so the four
//    activity pages never reflow per frame
//  - the simulated-notch style keeps NotchShape instead of a plain rounded rectangle
//  - outline, shadow and the screen-rect probe stay owned by the host
//

import AppKit
import SwiftUI

// MARK: - Geometry

struct IslandMotionGeometry: Equatable {
    /// Every compact floating activity is slightly larger than the idle capsule while staying
    /// tied to the same display-aware baseline.
    static let compactActivityScale: CGFloat = 1.10

    var width: CGFloat
    var height: CGFloat
    var radius: CGFloat
    var sideWidth: CGFloat
    var sideHeight: CGFloat
    var gap: CGFloat
    /// Stable vertical reference for a split side pill. It stays at the compact resident height
    /// while the main pill opens, and is intentionally excluded from `animatableData`.
    var compactAnchorHeight: CGFloat
    /// Only used by the simulated-notch style.
    var topRadius: CGFloat
    var bottomRadius: CGFloat

    init(width: CGFloat, height: CGFloat, radius: CGFloat,
         sideWidth: CGFloat = 0, sideHeight: CGFloat = 0, gap: CGFloat = -12,
         compactAnchorHeight: CGFloat = 0,
         topRadius: CGFloat = 0, bottomRadius: CGFloat = 0) {
        self.width = width
        self.height = height
        self.radius = radius
        self.sideWidth = sideWidth
        self.sideHeight = sideHeight
        self.gap = gap
        self.compactAnchorHeight = compactAnchorHeight
        self.topRadius = topRadius
        self.bottomRadius = bottomRadius
    }

    static func closedSize(_ baseSize: CGSize, isIdle: Bool, referenceDisplayWidth: CGFloat? = nil) -> CGSize {
        guard isIdle else { return baseSize }
        if let referenceDisplayWidth {
            // The reference capsule measures about 38 × 14 pixels on a 722-pixel display.
            let scale = referenceDisplayWidth / 722
            return CGSize(width: 38 * scale, height: baseSize.height > 0 ? 14 * scale : 0)
        }
        return CGSize(width: baseSize.width * 0.40, height: baseSize.height * 0.72)
    }

    static func compactActivitySize(relativeTo idleSize: CGSize) -> CGSize {
        CGSize(width: idleSize.width * compactActivityScale,
               height: idleSize.height * compactActivityScale)
    }

    func layout(in canvas: CGSize, top: CGFloat = 0) -> IslandMotionLayout {
        // The main island stays centred on the canvas, never on the combined row.
        let w = max(0, min(width, canvas.width))
        let y = max(0, min(top, canvas.height))
        let h = max(0, min(height, canvas.height - y))
        let main = CGRect(x: (canvas.width - w) / 2, y: y, width: w, height: h)
        // A split side pill follows the compact pill's centre, not the expanded panel's height.
        // The anchor is separate from the animated height so the side stays centred while the
        // main pill opens and closes.
        let anchorHeight = compactAnchorHeight > 1 ? compactAnchorHeight : max(sideHeight, 28)
        let compactCenterOffset = min(anchorHeight / 2, 18)
        let centerY = y + min(h / 2, compactCenterOffset)
        let sh = max(0, min(sideHeight, min(centerY * 2, (canvas.height - centerY) * 2)))
        // Keep the side pill a bounded distance from the main pill during an overshoot.
        let left = max(main.midX, min(main.maxX + gap, canvas.width))
        let sw = max(0, min(sideWidth, canvas.width - left))
        let side = CGRect(x: left, y: centerY - sh / 2, width: sw, height: sh)
        return IslandMotionLayout(
            main: main,
            side: side,
            mainRadius: max(0, min(radius, min(w, h) / 2)),
            topRadius: max(0, topRadius),
            bottomRadius: max(0, bottomRadius)
        )
    }
}

struct IslandMotionLayout: Equatable {
    let main: CGRect
    let side: CGRect
    let mainRadius: CGFloat
    let topRadius: CGFloat
    let bottomRadius: CGFloat
}

// MARK: - Shapes

enum IslandMotionShapeStyle: Equatable {
    case rounded
    case simulatedNotch
}

/// Draws the main island outline at an explicit rect inside a larger canvas.
private struct IslandMotionMainOutline: Shape {
    let rect: CGRect
    let radius: CGFloat
    let topRadius: CGFloat
    let bottomRadius: CGFloat
    let style: IslandMotionShapeStyle

    func path(in bounds: CGRect) -> Path {
        switch style {
        case .rounded:
            return RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: rect)
        case .simulatedNotch:
            return NotchShape(topCornerRadius: topRadius, bottomCornerRadius: bottomRadius).path(in: rect)
        }
    }
}

/// Desktop-backed material for the expanded floating island. AppKit's visual effect view is the
/// supported way to sample what is actually behind a transparent window without asking for screen
/// recording access.
private struct LiquidGlassBackdrop: NSViewRepresentable {
    @Environment(\.colorScheme) private var scheme

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = scheme == .light ? .menu : .hudWindow
        view.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
        view.blendingMode = .behindWindow
        view.state = .active
        view.isEmphasized = false
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = scheme == .light ? .menu : .hudWindow
        view.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
        view.blendingMode = .behindWindow
        view.state = .active
    }
}

/// A narrow neutral reflection follows the animated outline in both rendering paths.
private struct LiquidGlassFinish: View {
    let outline: IslandMotionMainOutline

    var body: some View {
        ZStack {
            outline.stroke(
                LinearGradient(colors: [.white.opacity(0.38), .white.opacity(0.04),
                                        .white.opacity(0.16)],
                               startPoint: .top, endPoint: .bottom),
                lineWidth: 5
            )
            .blur(radius: 2)
            outline.stroke(.black.opacity(0.34), lineWidth: 1)
        }
    }
}

// MARK: - Surface

/// One stable surface. The host keeps its music/timer state, gestures, window positioning and
/// panel lifecycle; only the geometry is animated here.
struct IslandMotionSurface<MainContent: View, SideContent: View>: View, Animatable {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    typealias AnimatableData = AnimatablePair<
        AnimatablePair<CGFloat, CGFloat>,
        AnimatablePair<
            AnimatablePair<CGFloat, CGFloat>,
            AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<CGFloat, CGFloat>>
        >
    >

    var geometry: IslandMotionGeometry
    let canvas: CGSize
    let top: CGFloat
    /// Target size of the main content. Not animated: the shape reveals it.
    let targetHeight: CGFloat
    let mainContentSize: CGSize
    let shapeStyle: IslandMotionShapeStyle
    let fillsBackground: Bool
    /// The expanded floating island uses translucent desktop-backed glass while every compact,
    /// split and physical-notch state keeps the original solid black surface.
    let liquidGlass: Bool
    /// Start desktop sampling during hover so the expand transition never waits for its first
    /// real background frame.
    let liquidGlassPrewarm: Bool
    let screenUUID: String?
    let outline: (color: Color, width: CGFloat)?
    let shadow: (color: Color, radius: CGFloat)?
    /// Opacity of the side pill. Stays 1 for the normal spring travel; Reduce Motion drives it so
    /// the pill cross-fades instead of splitting and merging.
    let sideFade: Double
    let onMainFrameChange: ((CGRect) -> Void)?
    private let mainContent: () -> MainContent
    private let sideContent: () -> SideContent

    init(geometry: IslandMotionGeometry,
         canvas: CGSize,
         top: CGFloat = 0,
         mainContentSize: CGSize,
         shapeStyle: IslandMotionShapeStyle = .rounded,
         fillsBackground: Bool = true,
         liquidGlass: Bool = false,
         liquidGlassPrewarm: Bool = false,
         screenUUID: String? = nil,
         outline: (color: Color, width: CGFloat)? = nil,
         shadow: (color: Color, radius: CGFloat)? = nil,
         sideFade: Double = 1,
         onMainFrameChange: ((CGRect) -> Void)? = nil,
         @ViewBuilder mainContent: @escaping () -> MainContent,
         @ViewBuilder sideContent: @escaping () -> SideContent) {
        self.geometry = geometry
        self.canvas = canvas
        self.top = top
        self.targetHeight = geometry.height
        self.mainContentSize = mainContentSize
        self.shapeStyle = shapeStyle
        self.fillsBackground = fillsBackground
        self.liquidGlass = liquidGlass
        self.liquidGlassPrewarm = liquidGlassPrewarm
        self.screenUUID = screenUUID
        self.outline = outline
        self.shadow = shadow
        self.sideFade = sideFade
        self.onMainFrameChange = onMainFrameChange
        self.mainContent = mainContent
        self.sideContent = sideContent
    }

    var animatableData: AnimatableData {
        get {
            .init(
                .init(geometry.width, geometry.height),
                .init(
                    .init(geometry.radius, geometry.sideWidth),
                    .init(.init(geometry.sideHeight, geometry.gap),
                          .init(geometry.topRadius, geometry.bottomRadius))
                )
            )
        }
        set {
            geometry.width = newValue.first.first
            geometry.height = newValue.first.second
            geometry.radius = newValue.second.first.first
            geometry.sideWidth = newValue.second.first.second
            geometry.sideHeight = newValue.second.second.first.first
            geometry.gap = newValue.second.second.first.second
            geometry.topRadius = newValue.second.second.second.first
            geometry.bottomRadius = newValue.second.second.second.second
        }
    }

    var body: some View {
        let layout = geometry.layout(in: canvas, top: top)
        let mainOutline = IslandMotionMainOutline(
            rect: layout.main,
            radius: layout.mainRadius,
            topRadius: layout.topRadius,
            bottomRadius: layout.bottomRadius,
            style: shapeStyle
        )
        let sideShape = Capsule(style: .continuous)
        let sideVisible = layout.side.width > 1 && layout.side.height > 1
        let revealWidth = min(52, max(1, layout.side.height))
        let sideReady = layout.side.width >= revealWidth * 0.92 && layout.side.height > 1
            && layout.side.minX >= layout.main.maxX
        let sideContentOpacity = Double(max(0, min(1, 2 * layout.side.width / revealWidth - 1)))
        // The black shell and every optical layer share one material clock. The shell fades over
        // the already-live glass, so the transition can never thin out or flash transparent
        // between two independently cross-faded materials.
        let materialAnimation: Animation? = reduceMotion
            ? nil
            : (liquidGlass
                ? .timingCurve(0.20, 0.72, 0.24, 1.0, duration: 0.56)
                : .easeOut(duration: 0.28))

        return ZStack(alignment: .topLeading) {
            Color.clear.allowsHitTesting(false)

            // The small dark pill grows out from under the main one before separating.
            sideShape.fill(.black)
                .frame(width: layout.side.width, height: layout.side.height)
                .opacity(sideVisible ? sideFade : 0)
                .position(x: layout.side.midX, y: layout.side.midY)
                .allowsHitTesting(false)
                .animation(.easeInOut(duration: 0.16), value: sideFade)

            ZStack {
                if fillsBackground {
                    // AppKit's supported behind-window blur stays underneath as the fallback when
                    // ScreenCaptureKit is not authorised or a capture frame has not arrived yet.
                    LiquidGlassBackdrop()
                        .frame(width: canvas.width, height: canvas.height)

                    LiquidGlassDesktopBackdrop(
                        canvas: canvas,
                        rect: layout.main,
                        radius: layout.mainRadius,
                        isActive: liquidGlass,
                        isPrewarming: liquidGlassPrewarm && !liquidGlass,
                        screenUUID: screenUUID
                    )
                    .frame(width: canvas.width, height: canvas.height)

                    LiquidGlassFinish(outline: mainOutline)
                    .opacity(liquidGlass ? 1 : 0)
                    .animation(materialAnimation, value: liquidGlass)

                    // This single shell sits above the complete glass stack. At rest it is pure
                    // black; opening continuously lowers its opacity to reveal the live material.
                    Color.black
                        .opacity(liquidGlass ? 0 : 1)
                        .animation(materialAnimation, value: liquidGlass)
                }
            }
            .mask(mainOutline.fill(.white))
            .compositingGroup()
            .shadow(
                color: shadow?.color ?? .clear,
                radius: shadow?.radius ?? 0
            )
            .allowsHitTesting(false)

            // Content is laid out at its target size and revealed by the animated outline, so the
            // activity pages never reflow while the island opens or closes.
            mainContent()
                .frame(width: mainContentSize.width, height: mainContentSize.height, alignment: .top)
                .frame(width: canvas.width, height: canvas.height, alignment: .top)
                // Centre the reveal on the moving pill without moving its screen hit probe.
                .offset(y: shapeStyle == .rounded ? layout.main.midY - targetHeight / 2 : 0)
                .clipShape(mainOutline)
                .contentShape(.interaction, mainOutline)
                .background(
                    ScreenRectProbe { rect in onMainFrameChange?(rect) }
                        .frame(width: mainContentSize.width, height: mainContentSize.height)
                        .frame(width: canvas.width, height: canvas.height, alignment: .top)
                )

            if let outline {
                mainOutline
                    .stroke(outline.color, lineWidth: outline.width)
                    .allowsHitTesting(false)
            }

            sideContent()
                .environment(\.colorScheme, .dark)
                .frame(width: layout.side.width, height: layout.side.height)
                .clipped()
                .clipShape(sideShape)
                .contentShape(.interaction, sideShape)
                .opacity(sideContentOpacity * sideFade)
                .position(x: layout.side.midX, y: layout.side.midY)
                .allowsHitTesting(sideReady)
                .accessibilityHidden(!sideReady)
                .animation(.easeInOut(duration: 0.16), value: sideFade)
        }
        .frame(width: canvas.width, height: canvas.height)
    }
}

/// Animates only a target geometry change, never the music clock or a timer tick.
struct IslandMotionPolicy: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    let geometry: IslandMotionGeometry
    let animation: Animation

    func body(content: Content) -> some View {
        content.animation(reducedMotion ? nil : animation, value: geometry)
    }
}
