//
//  PanGesture.swift
//  boringNotch
//
//  Created by Richard Kunkli on 21/08/2024.
//

import AppKit
import SwiftUI

// TEMP: gesture trace for the "swipes stop after N" diagnosis. Remove once the cause is confirmed.
enum IslandGestureTrace {
    static func log(_ message: @autoclosure () -> String) {
        NSLog("ISLAND_GESTURE %@", message())
    }

    static func describe(_ phase: NSEvent.Phase) -> String {
        var parts: [String] = []
        if phase.contains(.began) { parts.append("began") }
        if phase.contains(.changed) { parts.append("changed") }
        if phase.contains(.ended) { parts.append("ended") }
        if phase.contains(.cancelled) { parts.append("cancelled") }
        if phase.contains(.mayBegin) { parts.append("mayBegin") }
        return parts.isEmpty ? "none" : parts.joined(separator: "|")
    }
}

enum PanDirection {
    case left, right, up, down

    var isHorizontal: Bool { self == .left || self == .right }
    var sign: CGFloat { (self == .right || self == .down) ? 1 : -1 }

    func signed(from translation: CGSize) -> CGFloat { (isHorizontal ? translation.width : translation.height) * sign }
    func signed(deltaX: CGFloat, deltaY: CGFloat) -> CGFloat { (isHorizontal ? deltaX : deltaY) * sign }
}

extension View {
    func panGesture(direction: PanDirection, threshold: CGFloat = 4, action: @escaping (CGFloat, NSEvent.Phase) -> Void) -> some View {
        self
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let s = direction.signed(from: value.translation)
                        guard s > 0, s.magnitude >= threshold else { return }
                        action(s.magnitude, .changed)
                    }
                    .onEnded { _ in action(0, .ended) }
            )
            .background(ScrollMonitor(direction: direction, threshold: threshold, action: action))
    }

    func floatingIslandPanGesture(action: @escaping (CGFloat, NSEvent.Phase) -> Void) -> some View {
        modifier(FloatingIslandDragModifier(action: action))
            .background(FloatingIslandScrollMonitor(action: action))
    }
}

/// Mouse-drag half of the floating island gesture.
///
/// Every drag reports `.began` before its first `.changed` and `.ended` when it stops, so the host
/// can reset its per-gesture state at the *start* of a gesture instead of trusting the end. A
/// cancelled drag never fires `onEnded`, so a gap in `value.time` also counts as a new gesture.
private struct FloatingIslandDragModifier: ViewModifier {
    let action: (CGFloat, NSEvent.Phase) -> Void

    @State private var isTracking = false
    @State private var lastEventAt: Date?

    /// A drag that was cancelled without `onEnded` leaves `isTracking` set; this gap turns the next
    /// drag back into a fresh gesture.
    private static let restartGap: TimeInterval = 0.4

    func body(content: Content) -> some View {
        content.gesture(
            DragGesture(minimumDistance: 10)
                .onChanged { value in
                    let dx = value.translation.width
                    let dy = value.translation.height
                    guard abs(dy) > abs(dx) * 1.5 else { return }

                    let now = value.time
                    let restarted = !isTracking
                        || (lastEventAt.map { now.timeIntervalSince($0) > Self.restartGap } ?? false)
                    IslandGestureTrace.log("drag changed dx=\(Int(dx)) dy=\(Int(dy)) tracking=\(isTracking) restarted=\(restarted)")
                    if restarted {
                        isTracking = true
                        action(dy, .began)
                    }
                    lastEventAt = now
                    action(dy, .changed)
                }
                .onEnded { _ in
                    IslandGestureTrace.log("drag ended tracking=\(isTracking)")
                    lastEventAt = nil
                    guard isTracking else { return }
                    isTracking = false
                    action(0, .ended)
                }
        )
    }
}

private struct FloatingIslandScrollMonitor: NSViewRepresentable {
    let action: (CGFloat, NSEvent.Phase) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = BoundsView()
        context.coordinator.install(on: view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) { context.coordinator.action = action }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) { coordinator.remove() }

    func makeCoordinator() -> Coordinator { Coordinator(action: action) }

    private final class BoundsView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    @MainActor final class Coordinator {
        private enum Sequence {
            case idle, deciding, vertical, ignored
        }

        /// Silence after which a sequence is considered over. Wheel mice send unphased ticks, and a
        /// trackpad gesture whose `.ended` never arrived must not strand the host either.
        private static let unphasedTimeout: Duration = .milliseconds(200)
        private static let phasedTimeout: Duration = .milliseconds(400)

        var action: (CGFloat, NSEvent.Phase) -> Void
        private var monitor: Any?
        private var sequence: Sequence = .idle
        private var translation = CGSize.zero
        private var endTask: Task<Void, Never>?
        /// True between the `.began` and `.ended` of a sequence, so each one is closed exactly once
        /// — including when the monitor is torn down mid-gesture.
        private var isOpen = false

        init(action: @escaping (CGFloat, NSEvent.Phase) -> Void) {
            self.action = action
        }

        func install(on view: NSView) {
            IslandGestureTrace.log("monitor install")
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self, weak view] event in
                if let view, let window = view.window, event.window === window {
                    self?.handle(event, in: view)
                }
                return event
            }
        }

        func remove() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            // Teardown happens inside a SwiftUI update pass, so the closing `.ended` is deferred:
            // the host must still learn the gesture is over, but never mutate state mid-update.
            let wasOpen = isOpen
            IslandGestureTrace.log("monitor remove wasOpen=\(wasOpen) seq=\(sequence)")
            sequence = .idle
            translation = .zero
            endTask?.cancel()
            endTask = nil
            isOpen = false
            guard wasOpen else { return }
            let action = self.action
            Task { @MainActor in action(0, .ended) }
        }

        private func handle(_ event: NSEvent, in view: NSView) {
            IslandGestureTrace.log("monitor event phase=\(IslandGestureTrace.describe(event.phase)) momentum=\(IslandGestureTrace.describe(event.momentumPhase)) dx=\(Int(event.scrollingDeltaX)) dy=\(Int(event.scrollingDeltaY)) seq=\(sequence) open=\(isOpen)")
            guard event.momentumPhase.isEmpty, !event.phase.contains(.mayBegin) else { return }

            if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
                finish()
                return
            }
            if event.phase.contains(.began) { finish() }
            if sequence == .idle {
                let allowed = canStart(at: event.locationInWindow, in: view)
                IslandGestureTrace.log("monitor canStart=\(allowed) at=\(Int(event.locationInWindow.x)),\(Int(event.locationInWindow.y))")
                sequence = allowed ? .deciding : .ignored
                // Reported even for a sequence that turns out to be ignored: the host must always
                // learn that a new gesture started, otherwise a lost `.ended` latches it forever.
                begin()
            }
            if sequence != .ignored && NSEvent.pressedMouseButtons & 1 != 0 {
                finish()
                sequence = .ignored
            }
            scheduleEndTimeout(phased: !event.phase.isEmpty)
            guard sequence != .ignored else { return }

            let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 8
            translation.width += event.scrollingDeltaX * scale
            translation.height += event.scrollingDeltaY * scale

            if sequence == .deciding {
                let dx = abs(translation.width)
                let dy = abs(translation.height)
                if dx >= 4 && dx > dy * 1.5 { sequence = .ignored }
                if dy >= 4 && dy > dx * 1.5 { sequence = .vertical }
                IslandGestureTrace.log("monitor decided seq=\(sequence) tx=\(Int(translation.width)) ty=\(Int(translation.height))")
            }
            if sequence == .vertical {
                action(translation.height, .changed)
            }
        }

        private func canStart(at point: NSPoint, in view: NSView) -> Bool {
            guard view.bounds.contains(view.convert(point, from: nil)) else {
                IslandGestureTrace.log("canStart false: point outside monitor bounds \(view.bounds)")
                return false
            }
            guard let content = view.window?.contentView else { return true }
            var hit = content.hitTest(content.superview?.convert(point, from: nil) ?? point)
            while let current = hit {
                if let scroll = current as? NSScrollView,
                   (scroll.documentView?.frame.height ?? 0) > scroll.contentSize.height + 1 {
                    // Only a scroll view that can actually scroll vertically owns the gesture. A
                    // horizontal one (the shelf row) reports a scroller it never uses, and used to
                    // kill every swipe on that page.
                    IslandGestureTrace.log("canStart false: vertical NSScrollView doc=\(Int(scroll.documentView?.frame.height ?? 0)) content=\(Int(scroll.contentSize.height))")
                    return false
                }
                hit = current.superview
            }
            return true
        }

        private func begin() {
            guard !isOpen else {
                IslandGestureTrace.log("monitor begin SKIPPED already open")
                return
            }
            isOpen = true
            IslandGestureTrace.log("monitor BEGIN")
            action(0, .began)
        }

        private func scheduleEndTimeout(phased: Bool) {
            endTask?.cancel()
            let timeout = phased ? Self.phasedTimeout : Self.unphasedTimeout
            endTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                IslandGestureTrace.log("monitor timeout fired phased=\(phased)")
                self?.finish()
            }
        }

        private func finish() {
            IslandGestureTrace.log("monitor finish open=\(isOpen) seq=\(sequence)")
            sequence = .idle
            translation = .zero
            endTask?.cancel()
            endTask = nil
            guard isOpen else { return }
            isOpen = false
            action(0, .ended)
        }
    }
}

private struct ScrollMonitor: NSViewRepresentable {
    let direction: PanDirection
    let threshold: CGFloat
    let action: (CGFloat, NSEvent.Phase) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.installMonitor(on: view)
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) { coordinator.removeMonitor() }

    func makeCoordinator() -> Coordinator { 
        Coordinator(direction: direction, threshold: threshold, action: action) 
    }

    @MainActor final class Coordinator: NSObject {
        private let direction: PanDirection
        private let threshold: CGFloat
        private let action: (CGFloat, NSEvent.Phase) -> Void
        private var monitor: Any?
        private var accumulated: CGFloat = 0
        private var active = false
            private var endTask: Task<Void, Never>?
        private let noiseThreshold: CGFloat = 0.2
        /// True between the `.began` and `.ended` this monitor reported, so a gesture that never
        /// crossed the threshold stays silent instead of resetting the other direction's state.
        private var isOpen = false

        init(direction: PanDirection, threshold: CGFloat, action: @escaping (CGFloat, NSEvent.Phase) -> Void) {
            self.direction = direction
            self.threshold = threshold
            self.action = action
        }

        private func scheduleEndTimeout() {
            // Cancel any existing scheduled end and schedule a new one.
            endTask?.cancel()
            endTask = Task { @MainActor [weak self] in
                // If no new scroll event arrives within this window, consider the gesture ended.
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
                self?.finish()
            }
        }

        func installMonitor(on view: NSView) {
            removeMonitor()
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel]) { [weak self, weak view] event in
                guard let self = self, event.window === view?.window else { return event }
                self.handleScroll(event)
                return event
            }
        }

        func removeMonitor() {
            if let monitor = monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
            // Same deferral as the floating monitor: teardown runs inside a SwiftUI update pass.
            let wasOpen = isOpen
            active = false
            accumulated = 0
            endTask?.cancel()
            endTask = nil
            isOpen = false
            guard wasOpen else { return }
            let action = self.action
            Task { @MainActor in action(0, .ended) }
        }

        private func finish() {
            active = false
            accumulated = 0
            endTask?.cancel()
            endTask = nil
            guard isOpen else { return }
            isOpen = false
            action(0, .ended)
        }

        private func handleScroll(_ event: NSEvent) {
            // Momentum belongs to the gesture that already ended. Letting it through kept this
            // monitor "active" and the host latched, so the next swipe did nothing at all.
            guard event.momentumPhase.isEmpty else { return }

            if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
                finish()
                return
            }
            // A new gesture must never inherit the previous one's latch.
            if event.phase.contains(.began) { finish() }

            // Only consider scroll events that are primarily along the configured axis.
            let absDX = abs(event.scrollingDeltaX)
            let absDY = abs(event.scrollingDeltaY)
            // Require the movement along the gesture axis to be at least 1.5x the orthogonal axis.
            let axisDominanceFactor: CGFloat = 1.5
            let isAxisDominant: Bool = direction.isHorizontal ? (absDX >= axisDominanceFactor * absDY) : (absDY >= axisDominanceFactor * absDX)
            guard isAxisDominant else { return }

            // Scale non-precise (mouse wheel) scrolling deltas so they feel similar to
            // trackpad gestures.
            let raw = direction.signed(deltaX: event.scrollingDeltaX, deltaY: event.scrollingDeltaY)
            let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 8
            let s = raw * scale
            guard s.magnitude > noiseThreshold else { return }
            accumulated = s > 0 ? accumulated + s : 0

            if !active && accumulated >= threshold {
                active = true
                isOpen = true
                action(accumulated.magnitude, .began)
            } else if active {
                action(accumulated.magnitude, .changed)
            }
            // Schedule a timeout to end the gesture if no further scroll events arrive.
            scheduleEndTimeout()
        }
    }
}

// MARK: - Single-listener swipe

extension View {
    /// Reports one swipe per gesture along the dominant axis, for both trackpad scrolling and mouse drags.
    func swipeGesture(threshold: CGFloat = 24, onSwipe: @escaping (PanDirection) -> Void) -> some View {
        modifier(SwipeGestureModifier(threshold: threshold, onSwipe: onSwipe))
    }
}

private struct SwipeGestureModifier: ViewModifier {
    let threshold: CGFloat
    let onSwipe: (PanDirection) -> Void
    @State private var consumed = false

    func body(content: Content) -> some View {
        content
            .gesture(
                DragGesture(minimumDistance: 10)
                    .onChanged { value in
                        guard !consumed else { return }
                        let dx = value.translation.width
                        let dy = value.translation.height
                        guard abs(dx) > threshold, abs(dx) > abs(dy) * 1.5 else { return }
                        consumed = true
                        onSwipe(dx < 0 ? .left : .right)
                    }
                    .onEnded { _ in consumed = false }
            )
            .background(SwipeScrollMonitor(threshold: threshold, onSwipe: onSwipe))
    }
}

private struct SwipeScrollMonitor: NSViewRepresentable {
    let threshold: CGFloat
    let onSwipe: (PanDirection) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.install(on: view)
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
    static func dismantleNSView(_ nsView: NSView, context: Context) { context.coordinator.remove() }
    func makeCoordinator() -> Coordinator { Coordinator(threshold: threshold, onSwipe: onSwipe) }

    @MainActor final class Coordinator: NSObject {
        private let threshold: CGFloat
        private let onSwipe: (PanDirection) -> Void
        private var monitor: Any?
        private var accumulated: CGFloat = 0
        private var consumed = false
        private var endTask: Task<Void, Never>?

        init(threshold: CGFloat, onSwipe: @escaping (PanDirection) -> Void) {
            self.threshold = threshold
            self.onSwipe = onSwipe
        }

        func install(on view: NSView) {
            remove()
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel]) { [weak self, weak view] event in
                guard let self, event.window === view?.window else { return event }
                self.handle(event)
                return event
            }
        }

        func remove() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
            reset()
        }

        private func reset() {
            accumulated = 0
            consumed = false
            endTask?.cancel()
            endTask = nil
        }

        private func scheduleReset() {
            endTask?.cancel()
            endTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
                self.reset()
            }
        }

        private func handle(_ event: NSEvent) {
            if event.phase == .ended || event.momentumPhase == .ended {
                reset()
                return
            }

            let dx = event.scrollingDeltaX
            let dy = event.scrollingDeltaY
            // Only react when the gesture is clearly horizontal.
            guard abs(dx) > abs(dy) * 1.5 else { return }

            let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 8
            accumulated += dx * scale
            scheduleReset()

            guard !consumed, abs(accumulated) > threshold else { return }
            consumed = true
            onSwipe(accumulated < 0 ? .left : .right)
        }
    }
}
