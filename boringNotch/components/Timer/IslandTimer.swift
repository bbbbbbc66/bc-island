//
//  IslandTimer.swift
//  boringNotch
//
//  Timer activity for the floating island.
//
//  The `IslandTimer` state layer is taken verbatim (logic unchanged) from the external
//  IslandExtras package: it derives the remaining seconds from the deadline instead of counting
//  ticks, so a missed tick never behaves like a pause, and finishing fires exactly once.
//

import AppKit
import Combine
import Defaults
import SwiftUI

// MARK: - State

struct IslandTimer: Equatable {
    enum Phase: Equatable {
        case idle, running(Date), paused(TimeInterval), finished
    }

    private(set) var phase: Phase = .idle

    init() {}

    var isActive: Bool {
        switch phase {
        case .running, .paused: return true
        default: return false
        }
    }

    func seconds(at now: Date) -> Int {
        let left: TimeInterval
        switch phase {
        case .running(let deadline): left = deadline.timeIntervalSince(now)
        case .paused(let remaining): left = remaining
        default: left = 0
        }
        return Int(ceil(max(0, left)))
    }

    mutating func start(seconds: Int, at now: Date) {
        guard (1...86_399).contains(seconds) else { return }
        phase = .running(now.addingTimeInterval(TimeInterval(seconds)))
    }

    /// Returns true exactly once, on the tick that observes the deadline passing.
    @discardableResult
    mutating func tick(at now: Date) -> Bool {
        guard case .running(let deadline) = phase, deadline <= now else { return false }
        phase = .finished
        return true
    }

    mutating func pause(at now: Date) {
        guard case .running(let deadline) = phase, deadline > now else { return }
        phase = .paused(deadline.timeIntervalSince(now))
    }

    mutating func resume(at now: Date) {
        guard case .paused(let remaining) = phase else { return }
        phase = .running(now.addingTimeInterval(remaining))
    }

    mutating func cancel() { phase = .idle }
}

// MARK: - Store

@MainActor
final class IslandTimerManager: ObservableObject {
    static let shared = IslandTimerManager()

    @Published private(set) var timer = IslandTimer()
    private var ticker: AnyCancellable?
    /// Makes every finished run its own event, so the finish notice shows once per run.
    private var finishCount = 0
    /// Length of the current run, kept so the restart control can run the same duration again.
    private var runDuration: Int?

    private init() {
        ticker = Timer.publish(every: 1, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.tick() }
            }
    }

    private func tick() {
        var next = timer
        let finished = next.tick(at: Date())
        if next != timer { timer = next }
        guard finished else { return }

        if Defaults[.enableHaptics] {
            NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
        }
        finishCount += 1
        IslandNoticeCenter.shared.post(
            key: "timer.finish.\(finishCount)",
            title: "Timer Finished",
            symbol: "timer"
        )
    }

    private func mutate(_ body: (inout IslandTimer) -> Void) {
        var next = timer
        body(&next)
        if next != timer { timer = next }
    }

    func start(_ seconds: Int) {
        runDuration = seconds
        mutate { $0.start(seconds: seconds, at: Date()) }
    }
    func pause() { mutate { $0.pause(at: Date()) } }
    func resume() { mutate { $0.resume(at: Date()) } }
    func cancel() { mutate { $0.cancel() } }
    /// Starts the current run again from its full length. Does nothing when no run was started.
    func restart() {
        guard let runDuration else { return }
        start(runDuration)
    }
}

// MARK: - Page

/// Compact timer page for the floating island activity switcher.
/// Sized for the 350×156 compact panel (144pt content box) so switching activities never resizes
/// the island: left column mirrors the calendar page (label, big readout, two status lines),
/// right column holds the controls.
struct FloatingTimerView: View {
    @EnvironmentObject var vm: BoringViewModel
    @StateObject private var manager = IslandTimerManager.shared

    @State private var isEditingCustom = false
    @State private var customMinutes = 10
    @State private var customSeconds = 0

    private static let accent = Color(red: 1.0, green: 0.58, blue: 0.0)
    /// Glyph tint and the two circular fills, taken from the reference artwork.
    private static let glyphOrange = Color(red: 0.922, green: 0.600, blue: 0.243)
    private static let warmFill = Color(red: 0.235, green: 0.165, blue: 0.200)
    private static let coolFill = Color(red: 0.235, green: 0.247, blue: 0.384)

    private static let pillHeight: CGFloat = 34
    private static let circleDiameter: CGFloat = 52
    private static let stepperDiameter: CGFloat = 34

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            leftColumn
                .frame(width: 150, alignment: .leading)
            controls
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        }
        .padding(.top, 8)
        .padding(.horizontal, 4)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onChange(of: manager.timer.phase) { _, _ in
            // Leaving the idle state always returns to the presets.
            isEditingCustom = false
        }
    }

    // MARK: Left column

    private var leftColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("TIMER")
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .foregroundStyle(Self.accent)

            TimelineView(.periodic(from: .now, by: 1)) { context in
                let seconds = manager.timer.seconds(at: context.date)
                Text(String(format: "%02d:%02d", seconds / 60, seconds % 60))
                    .font(.system(size: 42, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .padding(.top, -2)
            }

            Spacer(minLength: 4)

            Text(statusTitle)
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .foregroundStyle(.white.opacity(0.6))
            Text(statusSubtitle)
                .font(.system(size: 11, weight: .medium, design: .rounded))
                .foregroundStyle(.white.opacity(0.45))
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private var statusTitle: String {
        switch manager.timer.phase {
        case .idle: return "Ready"
        case .running: return "Running"
        case .paused: return "Paused"
        case .finished: return "Finished"
        }
    }

    private var statusSubtitle: String {
        if isEditingCustom { return "Set your own length" }
        switch manager.timer.phase {
        case .idle: return "Pick a duration"
        case .running: return "Ends automatically"
        case .paused: return "Tap Resume"
        case .finished: return "Start another"
        }
    }

    // MARK: Controls

    private var controls: some View {
        VStack(spacing: 8) {
            switch manager.timer.phase {
            case .running:
                HStack(spacing: 16) {
                    roundButton(.pause, fill: Self.warmFill, tint: Self.glyphOrange,
                                diameter: Self.circleDiameter, label: "Pause") { manager.pause() }
                    roundButton(.restart, fill: Self.coolFill, tint: .white,
                                diameter: Self.circleDiameter, label: "Restart") { manager.restart() }
                }
            case .paused:
                HStack(spacing: 16) {
                    roundButton(.play, fill: Self.warmFill, tint: Self.glyphOrange,
                                diameter: Self.circleDiameter, label: "Resume") { manager.resume() }
                    roundButton(.cancel, fill: Self.coolFill, tint: .white,
                                diameter: Self.circleDiameter, label: "Cancel") { manager.cancel() }
                }
            case .idle, .finished:
                if isEditingCustom {
                    customEditor
                } else {
                    presetGrid
                }
            }
        }
    }

    private var presetGrid: some View {
        LazyVGrid(
            columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)],
            spacing: 8
        ) {
            pillButton("1 min") { manager.start(60) }
            pillButton("5 min") { manager.start(300) }
            pillButton("25 min") { manager.start(1500) }
            pillButton("Custom") { isEditingCustom = true }
        }
    }

    private var customTotal: Int { customMinutes * 60 + customSeconds }

    private var customEditor: some View {
        VStack(spacing: 8) {
            stepperRow(title: "\(customMinutes) min", label: "Minutes") { adjustMinutes(-1) } plus: { adjustMinutes(1) }
            stepperRow(title: "\(customSeconds) sec", label: "Seconds") { adjustSeconds(-5) } plus: { adjustSeconds(5) }
            HStack(spacing: 8) {
                pillButton("Back") { isEditingCustom = false }
                pillButton("Start", prominent: true, enabled: customTotal >= 1) { startCustom() }
            }
        }
    }

    private func stepperRow(title: String, label: String,
                            minus: @escaping () -> Void, plus: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            roundButton(.minus, fill: Self.coolFill, tint: .white,
                        diameter: Self.stepperDiameter, label: "Decrease \(label)", action: minus)
            Text(title)
                .font(.system(size: 15, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
            roundButton(.plus, fill: Self.coolFill, tint: .white,
                        diameter: Self.stepperDiameter, label: "Increase \(label)", action: plus)
        }
        .frame(height: Self.stepperDiameter)
    }

    private func adjustMinutes(_ delta: Int) {
        customMinutes = min(180, max(0, customMinutes + delta))
    }

    private func adjustSeconds(_ delta: Int) {
        let next = customSeconds + delta
        // 5-second steps, wrapping inside one minute.
        customSeconds = ((next % 60) + 60) % 60
    }

    private func startCustom() {
        guard customTotal >= 1 else { return }
        isEditingCustom = false
        manager.start(customTotal)
    }

    // MARK: Buttons

    private func pillButton(_ title: String,
                            prominent: Bool = false,
                            enabled: Bool = true,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .bold, design: .rounded))
                .foregroundStyle(prominent ? Color(red: 0.11, green: 0.11, blue: 0.12) : .white)
                .frame(maxWidth: .infinity)
                .frame(height: Self.pillHeight)
                .background(
                    Capsule().fill(prominent ? Self.glyphOrange : Color.white.opacity(0.12))
                )
                .overlay(
                    Capsule().strokeBorder(.white.opacity(prominent ? 0 : 0.22))
                )
                .opacity(enabled ? 1 : 0.4)
        }
        .buttonStyle(TimerPressStyle())
        .disabled(!enabled)
        .accessibilityLabel(title)
    }

    private func roundButton(_ glyph: TimerGlyph.Kind,
                             fill: Color,
                             tint: Color,
                             diameter: CGFloat,
                             label: String,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack {
                Circle().fill(fill)
                TimerGlyph(kind: glyph, tint: tint, unit: diameter)
            }
            .frame(width: diameter, height: diameter)
            .contentShape(Circle())
        }
        .buttonStyle(TimerPressStyle())
        .accessibilityLabel(label)
    }
}

/// Press feedback shared by every timer control. Opacity only, so nothing moves.
private struct TimerPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.7 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// Control glyphs drawn as shapes so they match the reference artwork: round-ended pause bars, a
/// rounded play triangle, a round-capped circular arrow and a round-capped cross.
struct TimerGlyph: View {
    enum Kind { case pause, play, restart, cancel, minus, plus }

    let kind: Kind
    let tint: Color
    /// Diameter of the circle the glyph sits in; every measure below is relative to it.
    let unit: CGFloat

    var body: some View {
        ZStack {
            switch kind {
            case .pause: pauseBars
            case .play: playTriangle
            case .restart: restartArrow
            case .cancel: cross
            case .minus: bar
            case .plus: plusMark
            }
        }
        .frame(width: unit, height: unit)
    }

    private var pauseBars: some View {
        let width = unit * 0.125
        let height = unit * 0.46
        return HStack(spacing: unit * 0.135) {
            RoundedRectangle(cornerRadius: width * 0.45, style: .continuous)
                .frame(width: width, height: height)
            RoundedRectangle(cornerRadius: width * 0.45, style: .continuous)
                .frame(width: width, height: height)
        }
        .foregroundStyle(tint)
    }

    private var playTriangle: some View {
        let width = unit * 0.30
        let height = unit * 0.40
        let left = (unit - width) / 2 + unit * 0.03
        let path = Path { path in
            path.move(to: CGPoint(x: left, y: (unit - height) / 2))
            path.addLine(to: CGPoint(x: left, y: (unit + height) / 2))
            path.addLine(to: CGPoint(x: left + width, y: unit / 2))
            path.closeSubpath()
        }
        // Fill plus a round-joined stroke of the same colour rounds the three corners.
        return ZStack {
            path.fill(tint)
            path.stroke(tint, style: StrokeStyle(lineWidth: unit * 0.07, lineJoin: .round))
        }
    }

    private var restartArrow: some View {
        ZStack {
            restartArc()
                .stroke(tint, style: StrokeStyle(lineWidth: unit * 0.075, lineCap: .round))
            restartHead()
                .fill(tint)
            restartHead()
                .stroke(tint, style: StrokeStyle(lineWidth: unit * 0.03, lineJoin: .round))
        }
    }

    private static let arcStartDegrees: Double = 15
    private static let arcEndDegrees: Double = 315

    /// Clockwise on screen (y grows downward), leaving a gap on the right.
    private func restartArc() -> Path {
        let centerX: CGFloat = unit / 2
        let centerY: CGFloat = unit / 2
        let radius: CGFloat = unit * 0.25
        let steps: Int = 72
        let sweep: Double = Self.arcEndDegrees - Self.arcStartDegrees

        var path = Path()
        for step in 0...steps {
            let degrees: Double = Self.arcStartDegrees + sweep * Double(step) / Double(steps)
            let radians: Double = degrees * Double.pi / 180
            let x: CGFloat = centerX + radius * CGFloat(cos(radians))
            let y: CGFloat = centerY + radius * CGFloat(sin(radians))
            if step == 0 {
                path.move(to: CGPoint(x: x, y: y))
            } else {
                path.addLine(to: CGPoint(x: x, y: y))
            }
        }
        return path
    }

    /// Arrowhead sitting at the end of the arc, pointing along the direction of travel.
    private func restartHead() -> Path {
        let centerX: CGFloat = unit / 2
        let centerY: CGFloat = unit / 2
        let radius: CGFloat = unit * 0.25
        let radians: Double = Self.arcEndDegrees * Double.pi / 180

        let tipX: CGFloat = centerX + radius * CGFloat(cos(radians))
        let tipY: CGFloat = centerY + radius * CGFloat(sin(radians))
        let dirX: CGFloat = -CGFloat(sin(radians))
        let dirY: CGFloat = CGFloat(cos(radians))
        let normX: CGFloat = -dirY
        let normY: CGFloat = dirX

        let forward: CGFloat = unit * 0.13
        let back: CGFloat = unit * 0.02
        let halfWidth: CGFloat = unit * 0.105

        var path = Path()
        path.move(to: CGPoint(x: tipX + dirX * forward, y: tipY + dirY * forward))
        path.addLine(to: CGPoint(x: tipX - dirX * back + normX * halfWidth,
                                 y: tipY - dirY * back + normY * halfWidth))
        path.addLine(to: CGPoint(x: tipX - dirX * back - normX * halfWidth,
                                 y: tipY - dirY * back - normY * halfWidth))
        path.closeSubpath()
        return path
    }

    private var cross: some View {
        ZStack {
            Capsule()
                .frame(width: unit * 0.48, height: unit * 0.085)
                .rotationEffect(.degrees(45))
            Capsule()
                .frame(width: unit * 0.48, height: unit * 0.085)
                .rotationEffect(.degrees(-45))
        }
        .foregroundStyle(tint)
    }

    private var bar: some View {
        Capsule()
            .frame(width: unit * 0.38, height: unit * 0.075)
            .foregroundStyle(tint)
    }

    private var plusMark: some View {
        ZStack {
            Capsule().frame(width: unit * 0.38, height: unit * 0.075)
            Capsule().frame(width: unit * 0.075, height: unit * 0.38)
        }
        .foregroundStyle(tint)
    }
}
