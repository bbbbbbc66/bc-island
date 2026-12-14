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

import SwiftUI

// MARK: - Geometry

struct IslandMotionGeometry: Equatable {
    var width: CGFloat
    var height: CGFloat
    var radius: CGFloat
    var sideWidth: CGFloat
    var sideHeight: CGFloat
    var gap: CGFloat
    /// Only used by the simulated-notch style.
    var topRadius: CGFloat
    var bottomRadius: CGFloat

    init(width: CGFloat, height: CGFloat, radius: CGFloat,
         sideWidth: CGFloat = 0, sideHeight: CGFloat = 0, gap: CGFloat = -12,
         topRadius: CGFloat = 0, bottomRadius: CGFloat = 0) {
        self.width = width
        self.height = height
        self.radius = radius
        self.sideWidth = sideWidth
        self.sideHeight = sideHeight
        self.gap = gap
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

    func layout(in canvas: CGSize, top: CGFloat = 0) -> IslandMotionLayout {
        // The main island stays centred on the canvas, never on the combined row.
        let w = max(0, min(width, canvas.width))
        let y = max(0, min(top, canvas.height))
        let h = max(0, min(height, canvas.height - y))
        let main = CGRect(x: (canvas.width - w) / 2, y: y, width: w, height: h)
        let centerY = y + min(h / 2, 18)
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

// MARK: - Surface

/// One stable surface. The host keeps its music/timer state, gestures, window positioning and
/// panel lifecycle; only the geometry is animated here.
struct IslandMotionSurface<MainContent: View, SideContent: View>: View, Animatable {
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
    let mainContentSize: CGSize
    let shapeStyle: IslandMotionShapeStyle
    let fillsBackground: Bool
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
         outline: (color: Color, width: CGFloat)? = nil,
         shadow: (color: Color, radius: CGFloat)? = nil,
         sideFade: Double = 1,
         onMainFrameChange: ((CGRect) -> Void)? = nil,
         @ViewBuilder mainContent: @escaping () -> MainContent,
         @ViewBuilder sideContent: @escaping () -> SideContent) {
        self.geometry = geometry
        self.canvas = canvas
        self.top = top
        self.mainContentSize = mainContentSize
        self.shapeStyle = shapeStyle
        self.fillsBackground = fillsBackground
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
        let sideReady = layout.side.width >= 48 && layout.side.height >= 24
            && layout.side.minX >= layout.main.maxX
        let sideContentOpacity = Double(max(0, min(1, (layout.side.width - 28) / 24)))

        return ZStack(alignment: .topLeading) {
            Color.clear.allowsHitTesting(false)

            // The small dark pill grows out from under the main one before separating.
            sideShape.fill(.black)
                .frame(width: layout.side.width, height: layout.side.height)
                .opacity(sideVisible ? sideFade : 0)
                .position(x: layout.side.midX, y: layout.side.midY)
                .allowsHitTesting(false)
                .animation(.easeInOut(duration: 0.16), value: sideFade)

            mainOutline
                .fill(fillsBackground ? Color.black : Color.clear)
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
