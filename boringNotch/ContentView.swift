//
//  ContentView.swift
//  boringNotchApp
//
//  Created by Harsh Vardhan Goswami  on 02/08/24
//  Modified by Richard Kunkli on 24/08/2024.
//

import AVFoundation
import Combine
import CoreGraphics
import Defaults
import KeyboardShortcuts
import SwiftUI
import SwiftUIIntrospect

@MainActor
struct ContentView: View {
    /// The Codex side capsule is icon-only, so it stays compact while matching the main
    /// capsule's height and centre line.
    private var codexSideCapsuleWidth: CGFloat {
        let height = floatingClosedSize.height
        return (height > 1 ? height : 28) * (45 / 36.67)
    }

    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject var webcamManager = WebcamManager.shared

    @ObservedObject var coordinator = BoringViewCoordinator.shared
    @ObservedObject var musicManager = MusicManager.shared
    @ObservedObject var batteryModel = BatteryStatusViewModel.shared
    @ObservedObject var brightnessManager = BrightnessManager.shared
    @ObservedObject var volumeManager = VolumeManager.shared
    @ObservedObject private var noticeCenter = IslandNoticeCenter.shared
    @ObservedObject private var timerManager = IslandTimerManager.shared
    @ObservedObject private var calendarDue = CalendarDueMonitor.shared
    @ObservedObject private var codexActivity = CodexIslandActivity.shared
    @ObservedObject private var secondaryState = IslandSecondaryState.shared
    @ObservedObject private var volumeHUD = VolumeHUDController.shared
    @State private var hoverTask: Task<Void, Never>?
    @State private var isHovering: Bool = false
    @State private var isHoveringMain = false
    @State private var isHoveringCodexSide = false
    @State private var anyDropDebounceTask: Task<Void, Never>?

    /// Side pill fade used when Reduce Motion replaces the split/merge travel.
    @State private var sideFade: Double = 1
    /// Keeps the side pill at its last width while it fades out under Reduce Motion.
    @State private var heldSideWidth: CGFloat = 0
    @State private var lastLiveSideWidth: CGFloat = 0
    @State private var sideFadeTask: Task<Void, Never>?

    /// Vertical slide offset (in points) applied to the island content while swiping vertically.
    /// The island never changes size: the content slides inside the existing shape and is clipped by it.
    @State private var activitySlide: CGFloat = .zero
    @State private var isSliding: Bool = false
    /// When the running swap started, so a swap whose completion never landed can be dropped.
    @State private var slideStartedAt: Date?
    @State private var didCycleActivity: Bool = false
    @State private var floatingSwipeStart: NotchState?
    @State private var activitySwapTask: Task<Void, Never>?

    /// Lock-screen indicator geometry: rest at the resident closed-island size, briefly
    /// expand to the legacy lock capsule length when unlocking, then settle back.
    @State private var lockIslandExpanded = false
    @State private var lockIslandSettleTask: Task<Void, Never>?

    @State private var haptics: Bool = false

    @Namespace var albumArtNamespace

    @Default(.useMusicVisualizer) var useMusicVisualizer

    @Default(.showNotHumanFace) var showNotHumanFace
    @Default(.floatingIslandShape) private var floatingIslandShape
    @Default(.floatingIslandOutline) private var floatingIslandOutline
    @Default(.floatingIslandShowIdle) private var floatingIslandShowIdle
    @Default(.enableGestures) private var enableGestures
    @Default(.closeGestureEnabled) private var closeGestureEnabled
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // Shared interactive spring for movement/resizing to avoid conflicting animations
    private let animationSpring = Animation.interactiveSpring(response: 0.38, dampingFraction: 0.8, blendDuration: 0)
    private let openAnimation = Animation.spring(response: 0.42, dampingFraction: 0.8, blendDuration: 0)
    private let floatingOpenAnimation = Animation.spring(response: 0.54, dampingFraction: 0.94)
    private let floatingCloseAnimation = Animation.spring(response: 0.48, dampingFraction: 1)
    private let lockExpandAnimation = Animation.spring(response: 0.32, dampingFraction: 0.82)
    private let lockCollapseAnimation = Animation.spring(response: 0.42, dampingFraction: 0.9)

    private let extendedHoverPadding: CGFloat = 30
    private let zeroHeightHoverPadding: CGFloat = 10

    private var topCornerRadius: CGFloat {
       ((vm.notchState == .open) && Defaults[.cornerRadiusScaling])
                ? cornerRadiusInsets.opened.top
                : cornerRadiusInsets.closed.top
    }

    private var currentNotchShape: AnyShape {
        if vm.isFloatingIsland {
            if let size = floatingMusicPanelSize {
                return AnyShape(FloatingMusicPanelShape(
                    openness: vm.notchState == .open ? 1 : 0,
                    openSize: size,
                    closedSize: CGSize(width: vm.closedNotchSize.width, height: vm.effectiveClosedNotchHeight),
                    isSimulatedNotch: floatingIslandShape == .simulatedNotch
                ))
            }
            if floatingIslandShape == .simulatedNotch {
                return AnyShape(NotchShape(
                    topCornerRadius: vm.notchState == .open ? cornerRadiusInsets.opened.top : cornerRadiusInsets.closed.top,
                    bottomCornerRadius: vm.notchState == .open ? cornerRadiusInsets.opened.bottom : cornerRadiusInsets.closed.bottom
                ))
            }
            if vm.notchState == .closed && !showsFloatingMusicPill {
                return AnyShape(Capsule())
            }
            return AnyShape(RoundedRectangle(
                cornerRadius: vm.notchState == .closed ? vm.effectiveClosedNotchHeight / 2 : 34,
                style: .continuous
            ))
        }
        return AnyShape(NotchShape(
            topCornerRadius: topCornerRadius,
            bottomCornerRadius: ((vm.notchState == .open) && Defaults[.cornerRadiusScaling])
                ? cornerRadiusInsets.opened.bottom
                : cornerRadiusInsets.closed.bottom
        ))
    }

    private var compactMusicPanelWidth: CGFloat? {
        guard vm.isFloatingIsland, vm.notchState == .open,
              coordinator.currentView == .home, !Defaults[.showCalendar],
              !(Defaults[.showMirror] && webcamManager.cameraAvailable && vm.isCameraExpanded)
        else { return nil }

        // Width of the player content before the existing horizontal padding.
        return 350
    }

    private var hasFloatingMusicActivity: Bool {
        vm.isFloatingIsland && !vm.hideOnClosed
            && coordinator.musicLiveActivityEnabled
            && (musicManager.isPlaying || !musicManager.isPlayerIdle)
            && !musicManager.isCurrentSourceExcluded
    }

    private var showsFloatingMusicSummary: Bool {
        hasFloatingMusicActivity && vm.notchState == .closed
            && (!coordinator.expandingView.show || coordinator.expandingView.type == .music)
    }

    private var showsFloatingMusicPill: Bool {
        showsFloatingMusicSummary && !coordinator.helloAnimationRunning
            && !(Defaults[.inlineHUD] && coordinator.sneakPeek.show
                 && coordinator.sneakPeek.type != .music && coordinator.sneakPeek.type != .battery)
    }

    /// The timer takes the main pill when it is running and no music summary owns it.
    private var showsFloatingTimerPill: Bool {
        vm.isFloatingIsland && vm.notchState == .closed && !vm.hideOnClosed
            && timerManager.timer.isActive && !showsFloatingMusicSummary
            && !coordinator.helloAnimationRunning
    }

    /// Dual-activity minimal state: music keeps the centred main pill, the timer splits out to the right.
    private var showsSecondaryIsland: Bool {
        showsFloatingMusicPill && timerManager.timer.isActive && secondaryCodexActivity == nil
    }

    private var visibleCodexActivity: CodexIslandActivity.Activity? {
        guard vm.isFloatingIsland, (vm.notchState == .open || !vm.hideOnClosed),
              !coordinator.helloAnimationRunning else { return nil }
        return codexActivity.current
    }

    private var secondaryCodexActivity: CodexIslandActivity.Activity? {
        if vm.notchState == .open && coordinator.currentView == .codex && !isHoveringCodexSide { return nil }
        guard vm.notchState == .open || showsFloatingMusicPill || showsFloatingTimerPill else { return nil }
        return visibleCodexActivity
    }

    private var secondaryCalendarEvent: EventModel? {
        guard secondaryCodexActivity == nil, !showsSecondaryIsland,
              showsFloatingMusicPill || showsFloatingTimerPill else { return nil }
        return calendarDue.upcomingEvent
    }

    /// The volume HUD borrows the same side slot. Only the closed floating island has one.
    private var showsVolumeHUD: Bool {
        vm.isFloatingIsland && vm.notchState == .closed && !vm.hideOnClosed && volumeHUD.isVisible
    }

    /// Width the side pill should have right now. Constant while the HUD is up: a level change
    /// never resizes the capsule.
    private var liveSideWidth: CGFloat {
        if showsVolumeHUD { return VolumeHUDCapsule.capsuleWidth }
        if secondaryCodexActivity != nil { return codexSideCapsuleWidth }
        if showsSecondaryIsland || secondaryCalendarEvent != nil { return IslandSecondaryCapsule.capsuleWidth }
        return 0
    }

    private var sideCapsuleWidth: CGFloat { max(liveSideWidth, heldSideWidth) }

    /// The iPhone-style side capsule owns the volume HUD, so the legacy sneak-peek volume overlay
    /// must never render on top of it.
    private var showsLegacyVolumeOverlay: Bool {
        coordinator.sneakPeek.show && coordinator.sneakPeek.type == .volume
    }

    private var showsFloatingCompactPill: Bool {
        showsFloatingMusicPill || showsFloatingTimerPill
    }

    /// Height of the island as actually drawn, used to place the notice below it.
    private var islandVisibleHeight: CGFloat {
        vm.notchState == .open
            ? (floatingMusicPanelSize?.height ?? openNotchSize.height)
            : floatingClosedSize.height
    }

    private var showsFloatingMusicPlayer: Bool {
        vm.isFloatingIsland && vm.notchState == .open && coordinator.currentView == .home
            && !coordinator.firstLaunch && !coordinator.helloAnimationRunning
    }

    /// Content width used while the floating island is open. Every activity shares the compact
    /// width so switching between music, calendar and shelf never resizes the island.
    private var floatingActivityContentWidth: CGFloat? {
        guard vm.isFloatingIsland, vm.notchState == .open else { return nil }
        if coordinator.currentView == .home { return compactMusicPanelWidth }
        return 350
    }

    /// The compact panel has no room for the header row, so activity pages fill the whole panel.
    private var hidesFloatingActivityHeader: Bool {
        vm.isFloatingIsland && coordinator.currentView != .home
    }

    /// Calendar and shelf fill the compact panel, so their layout box must match the visible island
    /// height. The default `openNotchSize.height` (190) is 34pt taller than the 156pt panel shape:
    /// anything laid out against that taller box (bottom-aligned text, vertically centred stacks)
    /// lands below the clip and gets cut off.
    private var usesCompactActivityLayout: Bool {
        vm.isFloatingIsland && vm.notchState == .open && coordinator.currentView != .home
    }

    private var floatingMusicPanelSize: CGSize? {
        let isCompactPlayer = showsFloatingMusicPlayer && compactMusicPanelWidth != nil
        let isCompactPill = showsFloatingCompactPill && coordinator.currentView == .home
            && !coordinator.firstLaunch && !Defaults[.showCalendar]
            && !(Defaults[.showMirror] && webcamManager.cameraAvailable && vm.isCameraExpanded)
        let isCompactActivity = vm.isFloatingIsland && vm.notchState == .open && coordinator.currentView != .home
        guard isCompactPlayer || isCompactPill || isCompactActivity else { return nil }

        let inset = Defaults[.cornerRadiusScaling] ? cornerRadiusInsets.opened.top : cornerRadiusInsets.opened.bottom
        return CGSize(width: (floatingActivityContentWidth ?? 350) + 2 * (inset + 12), height: 156)
    }

    private var isFloatingIdle: Bool {
        vm.isFloatingIsland && vm.notchState == .closed
            && !showsFloatingMusicSummary && !showsFloatingTimerPill && visibleCodexActivity == nil
            && noticeCenter.current == nil && !showsVolumeHUD && !coordinator.helloAnimationRunning
            && !coordinator.expandingView.show && !coordinator.sneakPeek.show
    }

    private var hidesFloatingIdlePill: Bool {
        isFloatingIdle && !floatingIslandShowIdle && !isHovering
    }

    private var floatingIdleSize: CGSize {
        let baseSize = CGSize(width: vm.closedNotchSize.width, height: vm.effectiveClosedNotchHeight)
        let screen = vm.screenUUID.flatMap { NSScreen.screen(withUUID: $0) } ?? NSScreen.main
        let displayID = screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        let isBuiltIn = displayID.map { CGDisplayIsBuiltin($0.uint32Value) != 0 } ?? false
        return IslandMotionGeometry.closedSize(baseSize, isIdle: true,
                                               referenceDisplayWidth: isBuiltIn ? screen?.frame.width : nil)
    }

    /// Every floating closed activity shares the music pill's compact footprint. The
    /// first-launch greeting is an intro animation rather than an activity, so it keeps the
    /// original geometry.
    private var hasFloatingCompactActivity: Bool {
        guard !coordinator.helloAnimationRunning else { return false }
        return hasFloatingMusicActivity
            || timerManager.timer.isActive
            || visibleCodexActivity != nil
            || noticeCenter.current != nil
            || showsVolumeHUD
    }

    private var floatingCompactActivitySize: CGSize {
        IslandMotionGeometry.compactActivitySize(relativeTo: floatingIdleSize)
    }

    /// Whether the compact music pill owns the closed main island.
    private var rendersFloatingMusicPill: Bool {
        vm.notchState == .closed && showsFloatingMusicPill && noticeCenter.current == nil
    }

    private var floatingClosedSize: CGSize {
        let baseSize = CGSize(width: vm.closedNotchSize.width, height: vm.effectiveClosedNotchHeight)
        guard vm.isFloatingIsland else { return baseSize }

        // The geometry also uses this height as the closed anchor for the paired side pill. Keep
        // it stable while the main pill is open so a split side does not shift during the spring.
        if vm.notchState == .closed && isFloatingIdle { return floatingIdleSize }
        if hasFloatingCompactActivity { return floatingCompactActivitySize }
        return baseSize
    }

    private var floatingOutline: (color: Color, width: CGFloat)? {
        guard !hidesFloatingIdlePill, floatingIslandOutline != .none else { return nil }
        let highContrast = colorSchemeContrast == .increased
        if floatingIslandOutline == .automatic && !highContrast && (showsFloatingCompactPill || showsFloatingMusicPlayer) {
            return nil
        }

        let width: CGFloat = highContrast ? 1.5 : (floatingIslandOutline == .compact ? 0.5 : 1)
        if floatingIslandOutline == .tinted {
            let color = musicManager.isPlayerIdle
                ? Color.effectiveAccent
                : Color(nsColor: musicManager.avgColor.blended(withFraction: 0.35, of: .white) ?? musicManager.avgColor)
            return (color.opacity(highContrast ? 0.95 : 0.62), width)
        }
        let opacity = floatingIslandOutline == .regular ? 0.23 : 0.09
        return ((usesLightGlass ? Color.black : .white).opacity(highContrast ? 0.72 : opacity), width)
    }

    private var computedChinWidth: CGFloat {
        var chinWidth: CGFloat = vm.closedNotchSize.width

        if coordinator.expandingView.type == .battery && coordinator.expandingView.show
            && vm.notchState == .closed && Defaults[.showPowerStatusNotifications]
        {
            chinWidth = 640
        } else if (!coordinator.expandingView.show || coordinator.expandingView.type == .music)
            && vm.notchState == .closed && (musicManager.isPlaying || !musicManager.isPlayerIdle)
            && !musicManager.isCurrentSourceExcluded
            && coordinator.musicLiveActivityEnabled && !vm.hideOnClosed
        {
            chinWidth += (2 * max(0, vm.effectiveClosedNotchHeight - 12) + 20)
        } else if !coordinator.expandingView.show && vm.notchState == .closed
            && (!musicManager.isPlaying && musicManager.isPlayerIdle) && Defaults[.showNotHumanFace]
            && !vm.hideOnClosed
        {
            chinWidth += (2 * max(0, vm.effectiveClosedNotchHeight - 12) + 20)
        }

        return chinWidth
    }

    private var floatingClosedContentInset: CGFloat {
        max(3, min(8, floatingClosedSize.height * 0.15))
    }

    /// Horizontal inset applied around the island content.
    private var horizontalContentInset: CGFloat {
        if vm.notchState == .open {
            return Defaults[.cornerRadiusScaling] ? cornerRadiusInsets.opened.top : cornerRadiusInsets.opened.bottom
        }
        if rendersFloatingMusicPill { return 0 }
        if vm.isFloatingIsland && !isFloatingIdle {
            return floatingClosedContentInset
        }
        return cornerRadiusInsets.closed.bottom
    }

    /// Target geometry of the floating island. Only this drives the shape animation.
    private var motionGeometry: IslandMotionGeometry {
        let closedWidth = floatingClosedSize.width
        let closedHeight = floatingClosedSize.height
        let isOpen = vm.notchState == .open
        let openSize = floatingMusicPanelSize ?? openNotchSize
        let paired = sideCapsuleWidth > 0
        return IslandMotionGeometry(
            width: isOpen ? openSize.width : closedWidth,
            height: isOpen ? openSize.height : closedHeight,
            radius: isOpen ? 34 : closedHeight / 2,
            sideWidth: paired ? sideCapsuleWidth : 0,
            // Every side capsule matches the main capsule's current compact height. The 28 pt
            // fallback only applies when the main pill has no closed height.
            sideHeight: paired ? (closedHeight > 1 ? closedHeight : 28) : 0,
            gap: paired ? 8 : -12,
            compactAnchorHeight: closedHeight > 1 ? closedHeight : 28,
            topRadius: isOpen ? cornerRadiusInsets.opened.top : cornerRadiusInsets.closed.top,
            bottomRadius: isOpen ? cornerRadiusInsets.opened.bottom : cornerRadiusInsets.closed.bottom
        )
    }

    /// Content box of the island. Not animated: the animated outline reveals it, exactly like the
    /// previous shape-based layout did.
    private var motionContentSize: CGSize {
        floatingMusicPanelSize ?? floatingClosedSize
    }

    private var motionShapeStyle: IslandMotionShapeStyle {
        floatingIslandShape == .simulatedNotch ? .simulatedNotch : .rounded
    }

    private var islandContent: some View {
        NotchLayout()
            // Vertical swipes slide the content; the shape stays put and clips it.
            .offset(y: activitySlide)
            .frame(width: floatingActivityContentWidth, alignment: .top)
            // Calendar and shelf must lay out against the visible panel height, not the
            // 190pt box: anything bottom-aligned or vertically centred inside a taller box
            // would land below the 156pt shape and get clipped.
            .frame(
                height: usesCompactActivityLayout
                    ? (floatingMusicPanelSize?.height ?? 156) - 12
                    : nil,
                alignment: .top
            )
            .padding(.horizontal, horizontalContentInset)
            .padding([.horizontal, .bottom], vm.notchState == .open ? 12 : 0)
            .conditionalModifier(vm.notchState == .open && coordinator.currentView == .codex) { view in
                view.contentShape(Rectangle())
            }
            .onHover { hovering in
                isHoveringMain = hovering
                if !isHoveringCodexSide { handleHover(hovering) }
            }
            .onTapGesture {
                openMainIslandActivity()
            }
            .conditionalModifier(vm.isFloatingIsland && enableGestures) { view in
                view.floatingIslandPanGesture { translation, phase in
                    handleFloatingIslandSwipe(translation: translation, phase: phase)
                }
            }
            .conditionalModifier(!vm.isFloatingIsland && enableGestures) { view in
                view
                    .panGesture(direction: .down) { translation, phase in
                        handleDownGesture(translation: translation, phase: phase)
                    }
            }
            .conditionalModifier(!vm.isFloatingIsland && closeGestureEnabled && enableGestures) { view in
                view
                    .panGesture(direction: .up) { translation, phase in
                        handleUpGesture(translation: translation, phase: phase)
                    }
            }
            .onReceive(NotificationCenter.default.publisher(for: .sharingDidFinish)) { _ in
                if vm.notchState == .open && !isHovering && !vm.isBatteryPopoverActive {
                    hoverTask?.cancel()
                    hoverTask = Task {
                        try? await Task.sleep(for: .milliseconds(100))
                        guard !Task.isCancelled else { return }
                        await MainActor.run {
                            if self.vm.notchState == .open && !self.isHovering && !self.vm.isBatteryPopoverActive && !SharingStateManager.shared.preventNotchClose {
                                self.vm.close()
                            }
                        }
                    }
                }
            }
            .onChange(of: vm.notchState) { _, newState in
                if newState == .closed && isHovering {
                    withAnimation {
                        isHovering = false
                    }
                }
            }
            .onChange(of: vm.isBatteryPopoverActive) {
                if !vm.isBatteryPopoverActive && !isHovering && vm.notchState == .open && !SharingStateManager.shared.preventNotchClose {
                    hoverTask?.cancel()
                    hoverTask = Task {
                        try? await Task.sleep(for: .milliseconds(100))
                        guard !Task.isCancelled else { return }
                        await MainActor.run {
                            if !self.vm.isBatteryPopoverActive && !self.isHovering && self.vm.notchState == .open && !SharingStateManager.shared.preventNotchClose {
                                self.vm.close()
                            }
                        }
                    }
                }
            }
            .sensoryFeedback(.alignment, trigger: haptics)
            .contextMenu {
                if vm.isFloatingIsland {
                    Button("Codex") { openCodexPanel() }
                }
                Button("Settings") {
                    DispatchQueue.main.async {
                        SettingsWindowController.shared.showWindow()
                    }
                }
                .keyboardShortcut(KeyEquivalent(","), modifiers: .command)
            }
    }

    /// Floating (no-notch) island: one animated surface owns the outline, the clip and the side pill.
    private var usesLightGlass: Bool {
        vm.notchState == .open && (coordinator.currentView == .codex ||
            (showsFloatingMusicPlayer && !Defaults[.showCalendar]))
    }

    private var floatingMotionIsland: some View {
        let geometry = motionGeometry
        return IslandMotionSurface(
            geometry: geometry,
            canvas: windowSize,
            top: 0,
            mainContentSize: motionContentSize,
            shapeStyle: motionShapeStyle,
            fillsBackground: !hidesFloatingIdlePill,
            liquidGlass: vm.isFloatingIsland && vm.notchState == .open,
            liquidGlassPrewarm: vm.isFloatingIsland && isHovering && vm.notchState == .closed,
            screenUUID: vm.screenUUID,
            outline: floatingOutline,
            shadow: ((vm.notchState == .open || isHovering) && Defaults[.enableShadow] && !hidesFloatingIdlePill)
                ? (.black.opacity(showsFloatingCompactPill || showsFloatingMusicPlayer ? 0.23 : 0.38),
                   Defaults[.cornerRadiusScaling] ? 6 : 4)
                : nil,
            sideFade: sideFade,
            onMainFrameChange: { rect in
                // The probe reports the content box; the visible island is a subset of it.
                let width = vm.notchState == .open
                    ? (floatingMusicPanelSize?.width ?? rect.width)
                    : geometry.width
                let height = islandVisibleHeight
                IslandHitRegions.shared.setMain(
                    CGRect(x: rect.midX - width / 2,
                           y: rect.maxY - height,
                           width: width,
                           height: height)
                )
            },
            mainContent: { islandContent },
            sideContent: {
                // The volume HUD borrows the slot only while it is up; afterwards the timer readout
                // comes back exactly as it was.
                if showsVolumeHUD {
                    VolumeHUDCapsule()
                } else if let activity = secondaryCodexActivity {
                    codexCapsule(activity, isSecondary: true)
                } else if showsSecondaryIsland {
                    IslandSecondaryCapsule {
                        coordinator.currentView = .timer
                        doOpen()
                    }
                } else if let event = secondaryCalendarEvent {
                    calendarActivityCapsule(event)
                } else {
                    Color.clear
                }
            }
        )
        .environment(\.colorScheme, usesLightGlass ? .light : .dark)
        .modifier(IslandMotionPolicy(
            geometry: geometry,
            animation: vm.notchState == .open ? floatingOpenAnimation : floatingCloseAnimation
        ))
    }

    private func calendarActivityCapsule(_ event: EventModel) -> some View {
        Button {
            openCalendarApp()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "calendar")
                Text(event.start, style: .time)
                    .monospacedDigit()
                    .minimumScaleFactor(0.8)
                    .lineLimit(1)
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 4)
            .contentShape(Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.16)).allowsHitTesting(false))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Open Calendar, \(event.title)"))
        .accessibilityValue(Text(event.start, style: .time))
        .background(ScreenRectProbe { IslandHitRegions.shared.setSecondary($0) })
    }

    private var showsMainCodexPill: Bool {
        vm.notchState == .closed && visibleCodexActivity != nil && noticeCenter.current == nil
            && !showsFloatingMusicSummary && !showsFloatingTimerPill
    }

    private var codexInset: CGFloat { floatingClosedContentInset }

    private func codexCapsule(_ activity: CodexIslandActivity.Activity, isSecondary: Bool) -> some View {
        let animating = activity.phase == .working && !reduceMotion
        let state = activity.phase.label

        return Button {
            activity.open()
        } label: {
            TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !animating)) { timeline in
                let seconds = timeline.date.timeIntervalSinceReferenceDate
                let rotation = animating ? seconds.truncatingRemainder(dividingBy: 4) * 90 : 0
                let shine = animating && !isSecondary
                    ? min(1, seconds.truncatingRemainder(dividingBy: 3) / 1.2)
                    : nil
                HStack(spacing: 0) {
                    codexLogo(rotation: rotation, size: max(0, floatingClosedSize.height - 2 * codexInset))
                    if !isSecondary {
                        Spacer(minLength: 2)
                        codexStatusLabel(state, shine: shine)
                    }
                }
            }
            .font(.system(size: 10.5, weight: .bold, design: .rounded))
            .foregroundStyle(activity.phase.waiting ? Color(red: 1, green: 0.81, blue: 0.42) : .white)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(isSecondary ? 0.16 : 0)).allowsHitTesting(false))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: "Codex, \(state)"))
        .onHover { hovering in
            guard isSecondary else { return }
            isHoveringCodexSide = hovering
            if hovering || !isHoveringMain {
                handleHover(hovering, prefersCodex: hovering)
            }
        }
        .onDisappear {
            guard isSecondary, isHoveringCodexSide else { return }
            isHoveringCodexSide = false
            if !isHoveringMain { handleHover(false) }
        }
        .background {
            if isSecondary { ScreenRectProbe { IslandHitRegions.shared.setSecondary($0) } }
        }
    }

    @ViewBuilder
    private func codexStatusLabel(_ state: String, shine: Double?) -> some View {
        let label = Text(state).minimumScaleFactor(0.75).lineLimit(1)
        if let shine {
            label.foregroundStyle(.white.opacity(0.83))
                .overlay {
                    GeometryReader { geometry in
                        let band = geometry.size.width * 0.65
                        LinearGradient(colors: [.clear, Color(red: 0.93, green: 0.96, blue: 1), .clear],
                                       startPoint: .leading, endPoint: .trailing)
                            .frame(width: band)
                            .offset(x: (geometry.size.width + band) * shine - band)
                    }
                    .mask { label.foregroundStyle(.white) }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
        } else {
            label
        }
    }

    private func codexLogo(rotation: Double, size: CGFloat) -> some View {
        ChatGPTMark()
            .frame(width: size, height: size)
            .rotationEffect(.degrees(rotation), anchor: .center)
            .accessibilityHidden(true)
    }

    /// Real-notch island: the original shape-driven layout is untouched.
    private var legacyNotchIsland: some View {
        islandContent
            .frame(width: floatingMusicPanelSize?.width,
                   height: floatingMusicPanelSize.map { _ in openNotchSize.height },
                   alignment: .top)
            .background(
                ScreenRectProbe { rect in
                    let width = vm.notchState == .open
                        ? (floatingMusicPanelSize?.width ?? rect.width)
                        : vm.closedNotchSize.width
                    let height = islandVisibleHeight
                    IslandHitRegions.shared.setMain(
                        CGRect(x: rect.midX - width / 2,
                               y: rect.maxY - height,
                               width: width,
                               height: height)
                    )
                }
            )
            .background(hidesFloatingIdlePill ? Color.clear : Color.black)
            .clipShape(currentNotchShape)
            .overlay(alignment: .top) {
                if vm.isFloatingIsland {
                    if let outline = floatingOutline {
                        currentNotchShape.stroke(outline.color, lineWidth: outline.width)
                            .allowsHitTesting(false)
                    }
                } else {
                    Rectangle()
                        .fill(.black)
                        .frame(height: 1)
                        .padding(.horizontal, topCornerRadius)
                }
            }
            .shadow(
                color: ((vm.notchState == .open || isHovering) && Defaults[.enableShadow] && !hidesFloatingIdlePill)
                    ? .black.opacity(showsFloatingCompactPill || showsFloatingMusicPlayer ? 0.23 : 0.38)
                    : .clear, radius: Defaults[.cornerRadiusScaling] ? 6 : 4
            )
            .padding(
                .bottom,
                vm.effectiveClosedNotchHeight == 0 ? 10 : 0
            )
            .frame(height: vm.notchState == .open ? vm.notchSize.height : nil,
                   alignment: showsFloatingMusicPlayer ? .top : .center)
            .conditionalModifier(true) { view in
                let closeAnimation = Animation.spring(response: 0.45, dampingFraction: 1.0, blendDuration: 0)
                let isFloatingMusic = floatingMusicPanelSize != nil || showsFloatingMusicPlayer || showsFloatingCompactPill
                let open = isFloatingMusic ? floatingOpenAnimation : openAnimation
                let close = isFloatingMusic ? floatingCloseAnimation : closeAnimation
                return view
                    .animation(vm.notchState == .open ? open : close, value: vm.notchState)
            }
            .contentShape(vm.isFloatingIsland ? currentNotchShape : AnyShape(Rectangle()))
    }

    var body: some View {
        Group {
            if let indicator = coordinator.lockIndicator {
                lockStatusIsland(indicator)
            } else {
                activityIsland
            }
        }
        .frame(maxWidth: windowSize.width, maxHeight: windowSize.height, alignment: .top)
        .onChange(of: coordinator.lockIndicator) { _, newValue in
            handleLockIndicatorChange(newValue)
        }
    }

    private func handleLockIndicatorChange(_ indicator: BoringViewCoordinator.LockIndicator?) {
        lockIslandSettleTask?.cancel()
        lockIslandSettleTask = nil
        guard indicator == .unlocked, vm.isFloatingIsland else {
            lockIslandExpanded = false
            return
        }
        withAnimation(reduceMotion ? .easeInOut(duration: 0.18) : lockExpandAnimation) {
            lockIslandExpanded = true
        }
        lockIslandSettleTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? .easeInOut(duration: 0.18) : lockCollapseAnimation) {
                lockIslandExpanded = false
            }
        }
    }

    /// The larger capsule length the lock indicator has always used. On floating displays this is
    /// the transient "unlocking" shape; the steady lock-screen shape matches the resident island.
    private var expandedLockIslandSize: CGSize {
        CGSize(width: max(100, vm.closedNotchSize.width + (vm.isFloatingIsland ? 0 : 64)),
               height: max(26, vm.closedNotchSize.height))
    }

    private var residentLockIslandSize: CGSize {
        vm.isFloatingIsland ? floatingClosedSize : expandedLockIslandSize
    }

    private func lockIslandSize(for indicator: BoringViewCoordinator.LockIndicator) -> CGSize {
        guard vm.isFloatingIsland, indicator == .unlocked, lockIslandExpanded else {
            return residentLockIslandSize
        }
        return expandedLockIslandSize
    }

    private func lockStatusIsland(_ indicator: BoringViewCoordinator.LockIndicator) -> some View {
        let locked = indicator == .locked
        let size = lockIslandSize(for: indicator)
        let shape = vm.isFloatingIsland
            ? AnyShape(Capsule())
            : AnyShape(NotchShape(topCornerRadius: cornerRadiusInsets.closed.top,
                                  bottomCornerRadius: cornerRadiusInsets.closed.bottom))
        return Image(systemName: locked ? "lock.fill" : "lock.open.fill")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.leading, 13)
            .frame(width: size.width, height: size.height, alignment: .leading)
            .background(.black, in: shape)
            .accessibilityLabel(locked ? "Screen locked" : "Screen unlocked")
            .allowsHitTesting(false)
    }

    private var activityIsland: some View {
        ZStack(alignment: .top) {
            VStack(spacing: 0) {
                if vm.isFloatingIsland {
                    floatingMotionIsland
                } else {
                    legacyNotchIsland
                }

                if vm.chinHeight > 0 {
                    Rectangle()
                        .fill(Color.black.opacity(0.01))
                        .frame(width: computedChinWidth, height: vm.chinHeight)
                }
            }

            // Expanded controls of the secondary island, positioned under the animated side pill.
            // Hidden while the volume HUD borrows the capsule: the controls belong to the timer.
            if showsSecondaryIsland && secondaryState.expanded && !showsVolumeHUD {
                let side = motionGeometry.layout(in: windowSize, top: 0).side
                ZStack(alignment: .topLeading) {
                    IslandSecondaryPanel()
                        .offset(x: side.minX, y: side.maxY + 8)
                }
                .frame(width: windowSize.width, height: windowSize.height, alignment: .topLeading)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: noticeCenter.current?.id)
        .onChange(of: liveSideWidth) { _, newValue in
            handleSideWidthChange(newValue)
        }
        .onAppear {
            CalendarDueMonitor.shared.start()
            VolumeHUDController.shared.start()
            #if DEBUG
            VolumeHUDDemo.startIfRequested()
            #endif
        }
        .padding(.bottom, 8)
        .frame(maxWidth: windowSize.width, maxHeight: windowSize.height, alignment: .top)
        .compositingGroup()
        .background(dragDetector)
        .preferredColorScheme(.dark)
        .environmentObject(vm)
        .onChange(of: vm.anyDropZoneTargeting) { _, isTargeted in
            // A live drop target must keep receiving events even outside the capsules.
            IslandHitRegions.shared.setForceInteractive(isTargeted)
            anyDropDebounceTask?.cancel()

            if isTargeted {
                if vm.notchState == .closed {
                    coordinator.currentView = .shelf
                    doOpen()
                }
                return
            }

            anyDropDebounceTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }

                if vm.dropEvent {
                    vm.dropEvent = false
                    return
                }

                vm.dropEvent = false
                if !SharingStateManager.shared.preventNotchClose {
                    vm.close()
                }
            }
        }
    }

    @ViewBuilder
    func NotchLayout() -> some View {
        VStack(alignment: .leading, spacing: (showsFloatingMusicPlayer || hidesFloatingActivityHeader) ? 0 : nil) {
            VStack(alignment: .leading) {
                if coordinator.helloAnimationRunning {
                    Spacer()
                    HelloAnimation(onFinish: {
                        vm.closeHello()
                    }).frame(
                        width: getClosedNotchSize().width,
                        height: 80
                    )
                    .padding(.top, 40)
                    Spacer()
                } else {
                    // The in-app battery expanding view was removed: power notices now go through
                    // the shared notice entry, so nothing here duplicates them.
                    if let notice = noticeCenter.current, vm.notchState == .closed {
                        noticePill(notice)
                            .id(notice.id)
                            .transition(.opacity)
                    } else if coordinator.sneakPeek.show && Defaults[.inlineHUD] && (coordinator.sneakPeek.type != .music) && (coordinator.sneakPeek.type != .battery) && !showsLegacyVolumeOverlay && vm.notchState == .closed {
                          InlineHUD(type: $coordinator.sneakPeek.type, value: $coordinator.sneakPeek.value, icon: $coordinator.sneakPeek.icon, hoverAnimation: $isHovering, gestureProgress: .constant(.zero))
                              .transition(.opacity)
                      } else if (!coordinator.expandingView.show || coordinator.expandingView.type == .music) && vm.notchState == .closed && (musicManager.isPlaying || !musicManager.isPlayerIdle) && !musicManager.isCurrentSourceExcluded && coordinator.musicLiveActivityEnabled && !vm.hideOnClosed {
                          if vm.isFloatingIsland {
                              FloatingMusicLiveActivity()
                                  .transition(.identity)
                          } else {
                              MusicLiveActivity()
                                  .frame(alignment: .center)
                          }
                      } else if showsFloatingTimerPill {
                          FloatingTimerLiveActivity()
                              .transition(.identity)
                      } else if vm.notchState == .closed, let activity = visibleCodexActivity {
                          codexCapsule(activity, isSecondary: false)
                              .frame(width: max(0, floatingClosedSize.width - 2 * horizontalContentInset),
                                     height: floatingClosedSize.height)
                      } else if !coordinator.expandingView.show && vm.notchState == .closed && (!musicManager.isPlaying && musicManager.isPlayerIdle) && Defaults[.showNotHumanFace] && !vm.hideOnClosed && !hidesFloatingIdlePill {
                          BoringFaceAnimation()
                       } else if vm.notchState == .open {
                           if !showsFloatingMusicPlayer && !hidesFloatingActivityHeader {
                               BoringHeader()
                                   .frame(height: max(24, vm.effectiveClosedNotchHeight))
                           }
                       } else {
                           let inset = vm.isFloatingIsland ? 2 * horizontalContentInset : 20
                           Rectangle().fill(.clear)
                               .frame(width: max(0, floatingClosedSize.width - inset), height: floatingClosedSize.height)
                       }

                      if coordinator.sneakPeek.show {
                          if (coordinator.sneakPeek.type != .music) && (coordinator.sneakPeek.type != .battery) && !Defaults[.inlineHUD] && !showsLegacyVolumeOverlay && vm.notchState == .closed {
                              SystemEventIndicatorModifier(
                                  eventType: $coordinator.sneakPeek.type,
                                  value: $coordinator.sneakPeek.value,
                                  icon: $coordinator.sneakPeek.icon,
                                  sendEventBack: { newVal in
                                      switch coordinator.sneakPeek.type {
                                      case .volume:
                                          VolumeManager.shared.setAbsolute(Float32(newVal))
                                      case .brightness:
                                          BrightnessManager.shared.setAbsolute(value: Float32(newVal))
                                      default:
                                          break
                                      }
                                  }
                              )
                              .padding(.bottom, 10)
                              .padding(.leading, 4)
                              .padding(.trailing, 8)
                          }
                          // Old sneak peek music
                          else if coordinator.sneakPeek.type == .music {
                              if !showsFloatingMusicSummary && vm.notchState == .closed && !vm.hideOnClosed && !musicManager.isCurrentSourceExcluded && Defaults[.sneakPeekStyles] == .standard {
                                  HStack(alignment: .center) {
                                      Image(systemName: "music.note")
                                      GeometryReader { geo in
                                          MarqueeText(.constant(musicManager.songTitle + " - " + musicManager.artistName),  textColor: Defaults[.playerColorTinting] ? Color(nsColor: musicManager.avgColor).ensureMinimumBrightness(factor: 0.6) : .gray, minDuration: 1, frameWidth: geo.size.width)
                                      }
                                  }
                                  .foregroundStyle(.gray)
                                  .padding(.bottom, 10)
                              }
                          }
                      }
                  }
              }
              .conditionalModifier((!showsFloatingMusicSummary && coordinator.sneakPeek.show && (coordinator.sneakPeek.type == .music) && vm.notchState == .closed && !vm.hideOnClosed && !musicManager.isCurrentSourceExcluded && Defaults[.sneakPeekStyles] == .standard) || (coordinator.sneakPeek.show && (coordinator.sneakPeek.type != .music) && !showsLegacyVolumeOverlay && (vm.notchState == .closed))) { view in
                  view
                      .fixedSize()
              }
              .zIndex(2)
            if vm.notchState == .open {
                VStack {
                    switch coordinator.currentView {
                    case .home:
                        NotchHomeView(albumArtNamespace: albumArtNamespace)
                    case .shelf:
                        ShelfView()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    case .calendar:
                        FloatingCalendarView()
                            .environmentObject(vm)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    case .timer:
                        FloatingTimerView()
                            .environmentObject(vm)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    case .codex:
                        CodexIslandPanel()
                            // The shell already supplies 12 points on each side.
                            .padding(.horizontal, vm.isFloatingIsland ? -horizontalContentInset : 0)
                    }
                }
                .transition(
                    vm.isFloatingIsland ? .identity :
                        .scale(scale: 0.8, anchor: .top)
                        .combined(with: .opacity)
                        .animation(.smooth(duration: 0.35))
                )
                .zIndex(1)
                .allowsHitTesting(vm.notchState == .open)
            }
        }
        .onDrop(of: [.fileURL, .url, .utf8PlainText, .plainText, .data], delegate: GeneralDropTargetDelegate(isTargeted: $vm.generalDropTargeting))
    }

    @ViewBuilder
    func BoringFaceAnimation() -> some View {
        if vm.isFloatingIsland {
            MinimalFaceFeatures()
                .frame(width: max(0, floatingClosedSize.width - 2 * cornerRadiusInsets.closed.bottom),
                       height: floatingClosedSize.height)
        } else {
            HStack {
                HStack {
                    Rectangle()
                        .fill(.clear)
                        .frame(
                            width: max(0, vm.effectiveClosedNotchHeight - 12),
                            height: max(0, vm.effectiveClosedNotchHeight - 12)
                        )
                    Rectangle()
                        .fill(.black)
                        .frame(width: vm.closedNotchSize.width - 20)
                    MinimalFaceFeatures()
                }
            }.frame(
                height: vm.effectiveClosedNotchHeight,
                alignment: .center
            )
        }
    }

    /// Timer shown in the main pill when no music summary owns it.
    private func FloatingTimerLiveActivity() -> some View {
        let pillSize = floatingClosedSize
        let fontSize = max(10, min(13, pillSize.height * 0.39))
        return TimelineView(.periodic(from: .now, by: 1)) { context in
            let seconds = timerManager.timer.seconds(at: context.date)
            HStack(spacing: 0) {
                Image(systemName: "timer")
                    .font(.system(size: fontSize, weight: .bold, design: .rounded))
                Spacer(minLength: 2)
                Text(String(format: "%02d:%02d", seconds / 60, seconds % 60))
                    .font(.system(size: fontSize, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .foregroundStyle(.white)
            .frame(width: max(0, pillSize.width - 2 * horizontalContentInset),
                   height: pillSize.height)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Timer")
            .accessibilityValue(Text(verbatim: "\(seconds) seconds"))
        }
    }

    /// Short notices render inside the closed main pill: no second island is ever added, the pill
    /// keeps its size, and the previous content comes back once the notice expires.
    @ViewBuilder
    private func noticePill(_ notice: IslandNoticeCenter.Notice) -> some View {
        Group {
            switch notice.media {
            case .headphones, .airpodsCase:
                HeadphoneNoticeContent(
                    symbol: notice.symbol,
                    playsCaseTurn: notice.media == .airpodsCase,
                    side: airpodsCaseSide,
                    ringSide: airpodsRingSide,
                    battery: notice.battery,
                    leadingInset: vm.isFloatingIsland ? 0 : 10
                )
            case .none:
                HStack(spacing: 6) {
                    Image(systemName: notice.symbol)
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                    Text(notice.title)
                        .font(.system(size: 12.5, weight: .bold, design: .rounded))
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
            }
        }
        .frame(width: noticePillWidth(notice), height: noticePillHeight)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(noticeAccessibilityLabel(notice))
    }

    /// The case notice parks a small ring against the right end of the pill, so it may use the pill
    /// width minus only the rounded end. Every other notice keeps the original corner inset.
    private func noticePillWidth(_ notice: IslandNoticeCenter.Notice) -> CGFloat {
        if vm.isFloatingIsland && !isFloatingIdle {
            return max(0, floatingClosedSize.width - 2 * horizontalContentInset)
        }
        switch notice.media {
        case .airpodsCase:
            return vm.closedNotchSize.width - 2 * airpodsPillEndInset
        case .headphones, .none:
            return vm.closedNotchSize.width - 2 * cornerRadiusInsets.closed.bottom
        }
    }

    private func noticeAccessibilityLabel(_ notice: IslandNoticeCenter.Notice) -> String {
        let base = notice.accessibilityText ?? notice.title
        guard let battery = notice.battery else { return base }
        return "\(base), battery \(battery) percent"
    }

    /// Side pill appearing / disappearing.
    ///
    /// Normally the geometry spring owns this and nothing else is needed. With Reduce Motion the
    /// geometry snaps, so the pill is held at its last width and cross-faded instead: no travel, no
    /// bounce. A width change between two live owners (timer ↔ volume) is not a visibility change
    /// and must not fade.
    private func handleSideWidthChange(_ newValue: CGFloat) {
        let previous = lastLiveSideWidth
        lastLiveSideWidth = newValue

        guard reduceMotion else {
            sideFadeTask?.cancel()
            heldSideWidth = 0
            sideFade = 1
            return
        }

        if newValue > 0 {
            sideFadeTask?.cancel()
            heldSideWidth = 0
            if previous == 0 {
                sideFade = 0
                withAnimation(.easeInOut(duration: 0.16)) { sideFade = 1 }
            } else {
                sideFade = 1
            }
        } else {
            heldSideWidth = previous
            withAnimation(.easeInOut(duration: 0.16)) { sideFade = 0 }
            sideFadeTask?.cancel()
            sideFadeTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled else { return }
                heldSideWidth = 0
            }
        }
    }

    /// Closed height shared by the notice artwork, battery ring and outer frame.
    private var noticePillHeight: CGFloat {
        vm.isFloatingIsland ? floatingClosedSize.height : vm.effectiveClosedNotchHeight
    }

    /// Artwork edge for the AirPods case turn, fitted to the closed pill.
    private var airpodsCaseSide: CGFloat {
        max(16, min(noticePillHeight - 4, 34))
    }

    /// Ring edge: clearly smaller than the artwork, so it reads as a gauge instead of filling the
    /// pill. Scales with the pill height and stays legible at the smallest setting.
    private var airpodsRingSide: CGFloat {
        max(14, min(noticePillHeight * 0.56, 22))
    }

    /// Distance kept from the pill ends for the case notice. The pill ends are semicircles of
    /// radius `height / 2`; a ring of this size stays inside the outline at this inset.
    private var airpodsPillEndInset: CGFloat {
        max(4, noticePillHeight * 0.14)
    }

    private func FloatingMusicLiveActivity() -> some View {
        let pillSize = floatingCompactActivitySize
        let slot = min(pillSize.height, pillSize.width / 2)
        let inset = slot * 0.12
        let diameter = slot - 2 * inset
        return HStack(spacing: 0) {
            FloatingMusicArtwork(image: musicManager.albumArt, size: diameter,
                                 namespace: albumArtNamespace, isPlaying: musicManager.isPlaying)
                .frame(width: slot, height: slot)
            Spacer(minLength: 0)
            FloatingMusicSpectrum(isPlaying: musicManager.isPlaying, artworkColor: musicManager.avgColor,
                                  sourceBundleIdentifier: musicManager.bundleIdentifier,
                                  namespace: albumArtNamespace, scale: diameter / 24)
                .frame(width: slot, height: slot)
        }
        .frame(width: pillSize.width, height: pillSize.height)
        .containerShape(Capsule(style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Open music app")
        .accessibilityValue(Text(verbatim: "\(musicManager.songTitle), \(musicManager.artistName)"))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { musicManager.openMusicApp() }
    }

    @ViewBuilder
    func MusicLiveActivity() -> some View {
        HStack {
            Image(nsImage: musicManager.albumArt)
                .resizable()
                .clipped()
                .clipShape(
                    RoundedRectangle(
                        cornerRadius: MusicPlayerImageSizes.cornerRadiusInset.closed)
                )
                .matchedGeometryEffect(id: "albumArt", in: albumArtNamespace)
                .frame(
                    width: max(0, vm.effectiveClosedNotchHeight - 12),
                    height: max(0, vm.effectiveClosedNotchHeight - 12)
                )

            Rectangle()
                .fill(.black)
                .overlay(
                    HStack(alignment: .top) {
                        if coordinator.expandingView.show
                            && coordinator.expandingView.type == .music
                        {
                            MarqueeText(
                                .constant(musicManager.songTitle),
                                textColor: Defaults[.coloredSpectrogram]
                                    ? Color(nsColor: musicManager.avgColor) : Color.gray,
                                minDuration: 0.4,
                                frameWidth: 100
                            )
                            .opacity(
                                (coordinator.expandingView.show
                                    && Defaults[.sneakPeekStyles] == .inline)
                                    ? 1 : 0
                            )
                            Spacer(minLength: vm.closedNotchSize.width)
                            // Song Artist
                            Text(musicManager.artistName)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .foregroundStyle(
                                    Defaults[.coloredSpectrogram]
                                        ? Color(nsColor: musicManager.avgColor)
                                        : Color.gray
                                )
                                .opacity(
                                    (coordinator.expandingView.show
                                        && coordinator.expandingView.type == .music
                                        && Defaults[.sneakPeekStyles] == .inline)
                                        ? 1 : 0
                                )
                        }
                    }
                )
                .frame(
                    width: (coordinator.expandingView.show
                        && coordinator.expandingView.type == .music
                        && Defaults[.sneakPeekStyles] == .inline)
                        ? 380
                        : vm.closedNotchSize.width
                            + -cornerRadiusInsets.closed.top
                )

            HStack {
                if useMusicVisualizer {
                    Rectangle()
                        .fill(
                            Defaults[.coloredSpectrogram]
                                ? Color(nsColor: musicManager.avgColor).gradient
                                : Color.gray.gradient
                        )
                        .frame(width: 50, alignment: .center)
                        .matchedGeometryEffect(id: "spectrum", in: albumArtNamespace)
                        .mask {
                            AudioSpectrumView(isPlaying: $musicManager.isPlaying)
                                .frame(width: 16, height: 12)
                        }
                } else {
                    LottieAnimationContainer()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(
                width: max(
                    0,
                    vm.effectiveClosedNotchHeight - 12
                ),
                height: max(
                    0,
                    vm.effectiveClosedNotchHeight - 12
                ),
                alignment: .center
            )
        }
        .frame(
            height: vm.effectiveClosedNotchHeight,
            alignment: .center
        )
    }

    @ViewBuilder
    var dragDetector: some View {
        if Defaults[.boringShelf] && vm.notchState == .closed {
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
        .onDrop(of: [.fileURL, .url, .utf8PlainText, .plainText, .data], isTargeted: $vm.dragDetectorTargeting) { providers in
            vm.dropEvent = true
            ShelfStateViewModel.shared.load(providers)
            return true
        }
        } else {
            EmptyView()
        }
    }

    private func openMainIslandActivity() {
        if vm.isFloatingIsland {
            if vm.notchState == .closed {
                if let notice = noticeCenter.current {
                    if notice.symbol == "calendar" {
                        openCalendarApp()
                        return
                    }
                } else if showsFloatingMusicPill, musicManager.bundleIdentifier != nil {
                    musicManager.openMusicApp()
                    return
                } else if showsFloatingTimerPill {
                    coordinator.currentView = .timer
                } else if let activity = visibleCodexActivity {
                    activity.open()
                    return
                }
            } else if coordinator.currentView == .codex {
                codexActivity.open()
                return
            } else if coordinator.currentView == .calendar {
                openCalendarApp()
                return
            } else if coordinator.currentView == .home,
                      musicManager.bundleIdentifier != nil, !musicManager.isCurrentSourceExcluded,
                      musicManager.isPlaying || !musicManager.isPlayerIdle {
                musicManager.openMusicApp()
                return
            }
        }
        doOpen()
    }

    private func openCalendarApp() {
        let workspace = NSWorkspace.shared
        if let url = workspace.urlForApplication(withBundleIdentifier: "com.apple.iCal"),
           workspace.open(url) {
            return
        }
        coordinator.currentView = .calendar
        doOpen()
    }

    private func doOpen() {
        withAnimation(showsFloatingMusicPill ? floatingOpenAnimation : animationSpring) {
            vm.open()
        }
    }

    // MARK: - Hover Management

    private func openCodexPanel() {
        withAnimation(floatingOpenAnimation) {
            coordinator.currentView = .codex
            if vm.notchState == .closed { vm.open() }
        }
    }

    private func handleHover(_ hovering: Bool, prefersCodex: Bool = false) {
        if coordinator.firstLaunch { return }
        hoverTask?.cancel()
        
        if hovering {
            withAnimation(animationSpring) {
                isHovering = true
            }
            
            if vm.notchState == .closed && Defaults[.enableHaptics] {
                haptics.toggle()
            }
            
            guard vm.notchState == .closed || (prefersCodex && coordinator.currentView != .codex),
                  !coordinator.sneakPeek.show,
                  Defaults[.openNotchOnHover] else { return }
            
            hoverTask = Task {
                try? await Task.sleep(for: .seconds(Defaults[.minimumHoverDuration]))
                guard !Task.isCancelled else { return }
                
                await MainActor.run {
                    guard self.isHovering, !self.coordinator.sneakPeek.show else { return }
                    let codexOwnsMain = self.visibleCodexActivity != nil
                        && !self.showsFloatingMusicPill && !self.showsFloatingTimerPill
                        && self.vm.notchState == .closed
                    if (prefersCodex && self.isHoveringCodexSide) || codexOwnsMain {
                        self.openCodexPanel()
                    } else if self.vm.notchState == .closed {
                        self.doOpen()
                    }
                }
            }
        } else {
            hoverTask = Task {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled else { return }
                
                await MainActor.run {
                    withAnimation(animationSpring) {
                        self.isHovering = false
                    }
                    
                    if self.vm.notchState == .open && !self.vm.isBatteryPopoverActive && !SharingStateManager.shared.preventNotchClose {
                        self.vm.close()
                    }
                }
            }
        }
    }

    // MARK: - Gesture Handling

    private var verticalSensitivity: CGFloat { max(1, Defaults[.gestureSensitivity]) }

    private func handleFloatingIslandSwipe(translation: CGFloat, phase: NSEvent.Phase) {
        IslandGestureTrace.log("host swipe phase=\(IslandGestureTrace.describe(phase)) t=\(Int(translation)) state=\(vm.notchState == .open ? "open" : "closed") view=\(coordinator.currentView) hoverCal=\(vm.isHoveringCalendar) drop=\(vm.anyDropZoneTargeting) sliding=\(isSliding) cycled=\(didCycleActivity) start=\(floatingSwipeStart.map { $0 == .open ? "open" : "closed" } ?? "nil")")
        if phase == .began { beginGesture() }
        if phase == .ended {
            endGesture()
            return
        }
        if floatingSwipeStart == nil {
            floatingSwipeStart = vm.notchState
        }
        // A swipe that began on the closed pill only opens it, even if hover opens it first.
        guard floatingSwipeStart == vm.notchState else {
            IslandGestureTrace.log("host BLOCKED swipeStart mismatch")
            settleSlide()
            return
        }
        if vm.notchState == .open {
            guard !(coordinator.currentView == .home && vm.isHoveringCalendar),
                  !vm.anyDropZoneTargeting else {
                IslandGestureTrace.log("host BLOCKED view=\(coordinator.currentView) hoverCal=\(vm.isHoveringCalendar) drop=\(vm.anyDropZoneTargeting)")
                return
            }
            handleActivitySwipe(translation: translation, phase: phase)
        } else if translation > 0 {
            handleDownGesture(translation: translation, phase: phase)
        } else {
            settleSlide()
        }
    }

    /// Every gesture starts from a clean slate.
    ///
    /// The latches below used to be cleared only by `.ended`. One lost end event — a monitor torn
    /// down mid-gesture, a sequence that turned out to be ignored, a phase that never arrived —
    /// left the island permanently dead, which is what "swipe three times and it stops" was.
    private func beginGesture() {
        IslandGestureTrace.log("host beginGesture sliding=\(isSliding) cycled=\(didCycleActivity)")
        didCycleActivity = false
        floatingSwipeStart = nil
        releaseStaleSlide()
    }

    private func endGesture() {
        IslandGestureTrace.log("host endGesture sliding=\(isSliding) cycled=\(didCycleActivity)")
        floatingSwipeStart = nil
        didCycleActivity = false
        settleSlide()
    }

    /// A swap whose completion never landed must not keep the island frozen: if it has been
    /// running for longer than the animation could possibly take, drop it.
    private func releaseStaleSlide() {
        guard isSliding else { return }
        guard let startedAt = slideStartedAt,
              Date().timeIntervalSince(startedAt) > Self.slideStaleTimeout else { return }
        IslandGestureTrace.log("host releaseStaleSlide age=\(Date().timeIntervalSince(startedAt))")
        activitySwapTask?.cancel()
        activitySwapTask = nil
        isSliding = false
        slideStartedAt = nil
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { activitySlide = .zero }
    }

    private func handleDownGesture(translation: CGFloat, phase: NSEvent.Phase) {
        if phase == .began { beginGesture() }
        if vm.notchState == .open {
            handleActivitySwipe(translation: translation, phase: phase)
            return
        }

        guard vm.notchState == .closed else { return }

        if phase == .ended {
            endGesture()
            return
        }

        dragSlide(along: translation, direction: 1)

        guard !didCycleActivity, translation > Defaults[.gestureSensitivity] else { return }
        didCycleActivity = true

        if Defaults[.enableHaptics] {
            haptics.toggle()
        }
        swapWithSlide(direction: 1) {
            doOpen()
        }
    }

    private func handleActivitySwipe(translation: CGFloat, phase: NSEvent.Phase) {
        if phase == .began { beginGesture() }
        if phase == .ended {
            endGesture()
            return
        }

        let floating = vm.isFloatingIsland
        let distance = abs(translation)
        let step = translation < 0 ? -1 : 1
        let threshold = floating ? verticalSensitivity / 4 : verticalSensitivity
        if !floating || !reduceMotion {
            dragSlide(along: distance, direction: CGFloat(step), threshold: threshold)
        }

        guard !isSliding, !didCycleActivity, distance > threshold else {
            IslandGestureTrace.log("host activity BLOCKED sliding=\(isSliding) cycled=\(didCycleActivity) dist=\(Int(distance)) thr=\(Int(threshold))")
            return
        }
        didCycleActivity = true
        IslandGestureTrace.log("host CYCLE from=\(coordinator.currentView) step=\(step) dist=\(Int(distance)) thr=\(Int(threshold))")

        if Defaults[.enableHaptics] {
            haptics.toggle()
        }
        let next = adjacentActivity(from: coordinator.currentView, step: step)
        if floating && reduceMotion {
            coordinator.currentView = next
        } else {
            swapWithSlide(direction: CGFloat(step)) {
                guard vm.notchState == .open else { return }
                coordinator.currentView = next
            }
        }
    }

    private func adjacentActivity(from view: NotchViews, step: Int) -> NotchViews {
        let order: [NotchViews] = [.home, .calendar, .shelf, .timer, .codex]
        guard let index = order.firstIndex(of: view) else { return .home }
        return order[(index + step + order.count) % order.count]
    }

    private func handleUpGesture(translation: CGFloat, phase: NSEvent.Phase) {
        if phase == .began { beginGesture() }
        guard vm.notchState == .open && !vm.isHoveringCalendar else { return }

        if phase == .ended {
            endGesture()
            return
        }

        dragSlide(along: translation, direction: -1)

        guard !didCycleActivity, translation > Defaults[.gestureSensitivity] else { return }
        didCycleActivity = true

        withAnimation(animationSpring) {
            isHovering = false
        }

        if Defaults[.enableHaptics] {
            haptics.toggle()
        }

        guard !SharingStateManager.shared.preventNotchClose else { return }
        swapWithSlide(direction: -1) {
            vm.close()
        }
    }

    // MARK: - Vertical slide

    /// The content follows the finger, but damped and capped so it always stays inside the island.
    private static let dragSlideCeiling: CGFloat = 44
    /// Distance used to push the old content out and bring the new content in.
    private static let slideDistance: CGFloat = 190
    private static let slideOutDuration: Double = 0.09
    /// Safety margin added to the wait so the swap never lands mid-animation.
    private static let slideMargin: Double = 0.01
    /// Longer than the slide itself: past this point the swap can only be a stranded one.
    private static let slideStaleTimeout: TimeInterval = 0.35

    /// Moves the content along with the finger. `direction` is 1 for a downward swipe, -1 for upward.
    /// Once this gesture has already triggered a swap, the content stops following: otherwise the
    /// incoming page would be dragged along and then snap back on release.
    private func dragSlide(along translation: CGFloat, direction: CGFloat, threshold: CGFloat? = nil) {
        guard !isSliding, !didCycleActivity else { return }
        let travel = min(1, max(0, translation / (threshold ?? verticalSensitivity)))
        activitySlide = direction * travel * Self.dragSlideCeiling
    }

    /// Released before the threshold: the content snaps straight back, with no animation at all.
    private func settleSlide() {
        guard !isSliding else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { activitySlide = .zero }
    }

    /// Slides the old content out in the swipe direction, swaps, and drops the new content
    /// straight into place — the incoming content never animates.
    private func swapWithSlide(direction: CGFloat, _ change: @escaping () -> Void) {
        isSliding = true
        slideStartedAt = Date()
        withAnimation(.smooth(duration: Self.slideOutDuration)) {
            activitySlide = direction * Self.slideDistance
        }
        activitySwapTask?.cancel()
        activitySwapTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(Int((Self.slideOutDuration + Self.slideMargin) * 1000)))
            // A cancelled swap was superseded by a newer one, which now owns `isSliding`.
            guard !Task.isCancelled else { return }
            change()
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { activitySlide = .zero }
            isSliding = false
            slideStartedAt = nil
        }
    }
}

private struct FloatingMusicPanelShape: Shape {
    var openness: CGFloat
    let openSize: CGSize
    let closedSize: CGSize
    let isSimulatedNotch: Bool

    var animatableData: CGFloat {
        get { openness }
        set { openness = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let progress = min(max(openness, 0), 1)
        let width = closedSize.width + (openSize.width - closedSize.width) * progress
        let height = closedSize.height + (openSize.height - closedSize.height) * progress
        let bounds = CGRect(x: rect.midX - width / 2, y: rect.minY, width: width, height: height)
        if isSimulatedNotch {
            let top = cornerRadiusInsets.closed.top + (cornerRadiusInsets.opened.top - cornerRadiusInsets.closed.top) * progress
            let bottom = cornerRadiusInsets.closed.bottom + (cornerRadiusInsets.opened.bottom - cornerRadiusInsets.closed.bottom) * progress
            return NotchShape(topCornerRadius: top, bottomCornerRadius: bottom).path(in: bounds)
        }
        let closedRadius = closedSize.height / 2
        let radius = closedRadius + (34 - closedRadius) * progress
        return RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: bounds)
    }
}

struct FloatingMusicArtwork: View {
    let image: NSImage
    let size: CGFloat
    var cornerRadius: CGFloat? = nil
    let namespace: Namespace.ID
    var isPlaying: Bool = true

    @Default(.artworkSheen) private var artworkSheen
    @Default(.pauseDimming) private var pauseDimming
    @Default(.pausedArtworkGrayscale) private var pausedArtworkGrayscale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shape = cornerRadius.map { AnyShape(RoundedRectangle(cornerRadius: $0, style: .continuous)) }
            ?? AnyShape(ContainerRelativeShape())
        shape.fill(.clear)
            .overlay {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            }
            .overlay {
                if artworkSheen && isPlaying && !reduceMotion {
                    sheen
                }
            }
            .clipShape(shape)
            .matchedGeometryEffect(id: "albumArt", in: namespace)
            .frame(width: size, height: size)
            .saturation(isPlaying || !pausedArtworkGrayscale ? 1 : 0)
            .opacity(isPlaying || !pauseDimming ? 1 : 0.55)
            .animation(.smooth(duration: 0.28), value: isPlaying)
            .accessibilityHidden(true)
    }

    /// Jelly-like highlight: a soft blob that bounces across the artwork with overshoot and squish.
    private var sheen: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60)) { timeline in
            let cycle = timeline.date.timeIntervalSinceReferenceDate
                .truncatingRemainder(dividingBy: 2.8) / 2.8
            GeometryReader { geometry in
                let width = geometry.size.width
                let height = geometry.size.height
                let travel = width * 1.75
                let squish = 1 + 0.32 * jellyWobble(cycle)
                Ellipse()
                    .fill(
                        RadialGradient(
                            colors: [.white.opacity(0.62), .white.opacity(0.24), .clear],
                            center: .center,
                            startRadius: 0,
                            endRadius: width * 0.36
                        )
                    )
                    .frame(width: width * 0.66 * squish, height: height * 1.3 / squish)
                    .rotationEffect(.degrees(18))
                    .offset(x: -width * 0.85 + travel * jellyEase(cycle))
                    .frame(width: width, height: height)
            }
        }
        .allowsHitTesting(false)
    }

    /// Overshooting ease so the highlight lands like jelly instead of sliding linearly.
    private func jellyEase(_ t: Double) -> Double {
        let c1 = 1.70158
        let c3 = c1 + 1
        return 1 + c3 * pow(t - 1, 3) + c1 * pow(t - 1, 2)
    }

    /// Damped wobble used to squash and stretch the highlight while it settles.
    private func jellyWobble(_ t: Double) -> Double {
        sin(t * .pi * 5) * (1 - t)
    }
}

struct FloatingMusicSpectrum: View {
    let isPlaying: Bool
    let artworkColor: NSColor
    let sourceBundleIdentifier: String?
    let namespace: Namespace.ID
    var isExpanded = false
    var scale: CGFloat = 1

    @Default(.useMusicVisualizer) private var useMusicVisualizer
    @Default(.coloredSpectrogram) private var coloredSpectrogram
    @Default(.qqMusicRealWaveform) private var qqMusicRealWaveform
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let restingHeights: [CGFloat] = [0.12, 0.22, 0.34, 0.40, 0.25, 0.14]

    private var playbackColors: [Color] {
        let tint = Color(nsColor: artworkColor.blended(withFraction: 0.28, of: .white) ?? artworkColor)
        let highlight = Color(nsColor: artworkColor.blended(withFraction: 0.69, of: .white) ?? artworkColor)
        return [tint.opacity(0.72), tint, highlight, tint]
    }

    private func spectrumStyle(at date: Date? = nil) -> AnyShapeStyle {
        guard isPlaying && coloredSpectrogram else {
            return AnyShapeStyle(Color.primary.opacity(0.85))
        }
        let colors = playbackColors
        guard let date else {
            return AnyShapeStyle(LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing))
        }

        let cycleDuration = 1.4
        let phase = date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: cycleDuration) / cycleDuration
        // The two identical repetitions meet at the same color when the phase wraps.
        return AnyShapeStyle(LinearGradient(
            colors: colors + colors + [colors[0]],
            startPoint: UnitPoint(x: phase - 1, y: 0.5),
            endPoint: UnitPoint(x: phase + 1, y: 0.5)
        ))
    }

    var body: some View {
        Group {
            if useMusicVisualizer {
                waveform
            } else {
                Image(systemName: "waveform")
                    .font(.system(size: (isExpanded ? 14 : 11) * scale, weight: .bold, design: .rounded))
                    .foregroundStyle(spectrumStyle())
            }
        }
        .matchedGeometryEffect(id: "spectrum", in: namespace)
        .frame(width: (isExpanded ? 30 : 24) * scale, height: (isExpanded ? 24 : 23) * scale)
        .accessibilityHidden(true)
    }

    private var waveform: some View {
        let animates = isPlaying && !reduceMotion
        let usesAudio = qqMusicRealWaveform && sourceBundleIdentifier == QQMusicWaveform.bundleIdentifier
        return TimelineView(.animation(minimumInterval: 1.0 / 24, paused: !animates)) { timeline in
            let levels = animates && usesAudio ? QQMusicWaveform.shared.levels : nil
            let mean = levels.map { $0.reduce(0, +) / Float(max(1, $0.count)) } ?? 0
            GeometryReader { geometry in
                let barCount = Self.restingHeights.count
                let barWidth = geometry.size.width / CGFloat(barCount * 2)
                Rectangle()
                    .fill(spectrumStyle(at: animates ? timeline.date : nil))
                    .frame(width: geometry.size.width - barWidth)
                    .mask {
                        HStack(spacing: barWidth) {
                            ForEach(0..<barCount) { index in
                                let fraction = levels.map { amplifiedHeight($0[index], mean: mean) }
                                    ?? barHeight(at: index, date: timeline.date, animates: animates && !usesAudio)
                                Capsule()
                                    .frame(width: barWidth, height: geometry.size.height * fraction)
                            }
                        }
                        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: animates)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    // Keep the six time slices in order. Boost differences without normalising
    // silence into a full-scale beat or flattening every loud passage.
    private func amplifiedHeight(_ level: Float, mean: Float) -> CGFloat {
        let signal = 1.38 * level + 1.7 * (level - mean) - 0.075
        return 0.045 + 0.955 * CGFloat(min(1, max(0, signal)))
    }

    private func barHeight(at index: Int, date: Date, animates: Bool) -> CGFloat {
        let rest = Self.restingHeights[index]
        guard animates else { return rest }

        let phase = Double(index)
        let time = date.timeIntervalSinceReferenceDate
        let pulse = 0.5 + 0.5 * sin(time * (5.2 + phase * 0.25) + phase * 1.25)
        let envelope = 0.75 + 0.25 * cos(time * 2.1 - phase)
        return 0.045 + 0.955 * min(1, pulse * envelope * 1.46)
    }
}

struct FullScreenDropDelegate: DropDelegate {
    @Binding var isTargeted: Bool
    let onDrop: () -> Void

    func dropEntered(info _: DropInfo) {
        isTargeted = true
    }

    func dropExited(info _: DropInfo) {
        isTargeted = false
    }

    func performDrop(info _: DropInfo) -> Bool {
        isTargeted = false
        onDrop()
        return true
    }

}

struct GeneralDropTargetDelegate: DropDelegate {
    @Binding var isTargeted: Bool

    func dropEntered(info: DropInfo) {
        isTargeted = true
    }

    func dropExited(info: DropInfo) {
        isTargeted = false
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        return DropProposal(operation: .cancel)
    }

    func performDrop(info: DropInfo) -> Bool {
        return false
    }
}

#Preview {
    let vm = BoringViewModel()
    vm.open()
    return ContentView()
        .environmentObject(vm)
        .frame(width: vm.notchSize.width, height: vm.notchSize.height)
}
