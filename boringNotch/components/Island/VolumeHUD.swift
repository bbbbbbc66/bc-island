//
//  VolumeHUD.swift
//  boringNotch
//
//  iPhone-style volume HUD: a small capsule splits off the right side of the main island while the
//  user turns the volume, then retracts.
//
//  Rules this file enforces:
//  - one HUD only: repeated presses update the same capsule and only refresh the retract timer
//  - the capsule never pulses: only the bar fill and the icon change while it is visible
//  - the bar chases the newest value from whatever it is currently showing; it never restarts at 0
//  - mute is its own flag: it never overwrites the stored level with zero, so unmuting shows the
//    real volume again
//  - a device with no readable volume shows no number at all
//  - Reduce Motion swaps the split/merge travel for a short cross-fade (the geometry side of that
//    lives in `IslandMotionSurface.sideFade`)
//

import AppKit
import Combine
import SwiftUI

// MARK: - State

@MainActor
final class VolumeHUDController: ObservableObject {
    static let shared = VolumeHUDController()

    /// Seconds the capsule stays after the last adjustment.
    static let hold: TimeInterval = 1.2

    @Published private(set) var isVisible = false
    /// Latest real reading, 0...1. `nil` when the device exposes no readable volume.
    @Published private(set) var level: Double?
    @Published private(set) var isMuted = false

    private var hideTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()
    private var started = false

    private init() {}

    /// Subscribes to real adjustments. The first sample only seeds the state: it can never pop.
    func start() {
        guard !started else { return }
        started = true

        let manager = VolumeManager.shared
        level = manager.volumeReadable ? Double(manager.rawVolume) : nil
        isMuted = manager.isMuted

        manager.adjustments
            .receive(on: DispatchQueue.main)
            .sink { [weak self] reading in
                Task { @MainActor [weak self] in self?.apply(reading) }
            }
            .store(in: &cancellables)
    }

    /// Applies one real adjustment. Safe to call repeatedly: the same HUD is reused.
    func apply(_ reading: VolumeManager.Reading) {
        // Mute never zeroes the stored level; the level keeps whatever the device really reports.
        if let value = reading.level {
            level = Double(max(0, min(1, value)))
        } else {
            level = nil
        }
        isMuted = reading.isMuted

        // Re-opening while retracting simply flips the same flag back: the geometry spring reverses
        // from wherever it is, so nothing jumps and nothing flashes.
        isVisible = true
        scheduleHide()
    }

    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.hold))
            guard let self, !Task.isCancelled else { return }
            self.isVisible = false
        }
    }

    /// Preview / debug hook: feeds a reading without touching the real system volume.
    func simulate(level: Double?, muted: Bool) {
        apply(VolumeManager.Reading(level: level.map { Float($0) }, isMuted: muted))
    }

    /// Preview / debug hook: hides immediately.
    func hideNow() {
        hideTask?.cancel()
        hideTask = nil
        isVisible = false
    }
}

// MARK: - Capsule

/// Content of the side capsule while the volume HUD borrows it.
///
/// The black pill itself is drawn and animated by `IslandMotionSurface`; this view only supplies the
/// speaker icon and the short bar. Both sit in fixed-size boxes, so a level change can never move
/// or resize the capsule.
struct VolumeHUDCapsule: View {
    static let capsuleWidth: CGFloat = 96

    @ObservedObject private var hud = VolumeHUDController.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Fill drawn in the bar: empty while muted, but the stored level is untouched.
    private var fill: Double {
        guard !hud.isMuted, let level = hud.level else { return 0 }
        return max(0, min(1, level))
    }

    private var speakerSymbol: String {
        if hud.isMuted { return resolve("speaker.slash.fill", fallback: "speaker.slash") }
        guard let level = hud.level, level > 0.001 else {
            return resolve("speaker.fill", fallback: "speaker")
        }
        if level < 0.34 { return resolve("speaker.wave.1.fill", fallback: "speaker.fill") }
        if level < 0.67 { return resolve("speaker.wave.2.fill", fallback: "speaker.fill") }
        return resolve("speaker.wave.3.fill", fallback: "speaker.fill")
    }

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: speakerSymbol)
                .font(.system(size: 12.5, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                // Fixed box: swapping the glyph can never shift the bar.
                .frame(width: 17, height: 16)

            VolumeBar(fill: fill, animated: !reduceMotion)
        }
        .padding(.horizontal, 11)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(Capsule().strokeBorder(.white.opacity(0.16)).allowsHitTesting(false))
        .contentShape(Capsule())
        .background(
            ScreenRectProbe { IslandHitRegions.shared.setSecondary($0) }
        )
        .onDisappear {
            // The timer capsule re-registers itself when it comes back; when nothing takes the
            // slot, the stale rect must not keep an invisible area clickable.
            if !IslandTimerManager.shared.timer.isActive {
                IslandHitRegions.shared.setSecondary(nil)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Volume")
        .accessibilityValue(accessibilityValue)
    }

    private var accessibilityValue: Text {
        if hud.isMuted { return Text("Muted") }
        guard let level = hud.level else { return Text("Unknown") }
        return Text(verbatim: "\(Int((level * 100).rounded())) percent")
    }

    private func resolve(_ name: String, fallback: String) -> String {
        NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil ? name : fallback
    }
}

/// Short horizontal bar. The fill animates from whatever it currently shows to the newest value.
private struct VolumeBar: View {
    let fill: Double
    let animated: Bool

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.24))
                Capsule()
                    .fill(.white)
                    .frame(width: fillWidth(in: geo.size.width))
            }
        }
        .frame(height: 5)
        .animation(animated ? .easeOut(duration: 0.16) : nil, value: fill)
    }

    private func fillWidth(in total: CGFloat) -> CGFloat {
        guard fill > 0 else { return 0 }
        return max(5, total * CGFloat(fill))
    }
}

// MARK: - Debug preview

/// Standalone harness for tuning the feel: it drives the same controller the app uses, so the
/// timing, the bar chase and the retract all behave exactly as they do at runtime.
struct VolumeHUDPreview: View {
    @ObservedObject private var hud = VolumeHUDController.shared
    @State private var level: Double = 0.5

    var body: some View {
        VStack(spacing: 18) {
            ZStack {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(.black)
                    .frame(width: 125, height: 36)
                Text("main island")
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.5))
            }
            .frame(width: 260, height: 60, alignment: .leading)

            HStack(spacing: 8) {
                Button("−") { step(-1.0 / 16.0) }
                Button("+") { step(1.0 / 16.0) }
                Button(hud.isMuted ? "Unmute" : "Mute") {
                    hud.simulate(level: level, muted: !hud.isMuted)
                }
                Button("Rapid ×5") { rapid() }
                Button("Press mid-retract") { pressMidRetract() }
                Button("Unreadable") { hud.simulate(level: nil, muted: false) }
            }
            .buttonStyle(.bordered)

            Text("level \(Int((level * 100).rounded()))  ·  visible: \(hud.isVisible ? "yes" : "no")")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
        }
        .padding(24)
        .frame(width: 460, height: 220)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear { VolumeHUDController.shared.start() }
    }

    private func step(_ delta: Double) {
        level = max(0, min(1, level + delta))
        hud.simulate(level: level, muted: false)
    }

    private func rapid() {
        Task { @MainActor in
            for _ in 0..<5 {
                level = max(0, min(1, level + 1.0 / 16.0))
                hud.simulate(level: level, muted: false)
                try? await Task.sleep(for: .milliseconds(90))
            }
        }
    }

    private func pressMidRetract() {
        Task { @MainActor in
            hud.simulate(level: level, muted: false)
            // Land inside the retract travel, then press again: the capsule must reverse in place.
            try? await Task.sleep(for: .milliseconds(Int(VolumeHUDController.hold * 1000) + 120))
            level = max(0, min(1, level + 1.0 / 16.0))
            hud.simulate(level: level, muted: false)
        }
    }
}

#Preview("Volume HUD") {
    VolumeHUDPreview()
}

// MARK: - Debug driver

#if DEBUG
/// Scripted run for tuning the feel inside the real app, without touching the system volume.
/// Launch with `BORING_NOTCH_VOLUME_HUD_DEMO=1` to play: rapid presses, mute and restore, then a
/// press while the capsule is already retracting.
@MainActor
enum VolumeHUDDemo {
    static func startIfRequested() {
        guard ProcessInfo.processInfo.environment["BORING_NOTCH_VOLUME_HUD_DEMO"] == "1" else { return }
        let hud = VolumeHUDController.shared
        Task { @MainActor in
            var level = 0.4
            try? await Task.sleep(for: .seconds(2))
            for _ in 0..<6 {
                level = min(1, level + 1.0 / 16.0)
                hud.simulate(level: level, muted: false)
                try? await Task.sleep(for: .milliseconds(90))
            }
            try? await Task.sleep(for: .milliseconds(400))
            hud.simulate(level: level, muted: true)
            try? await Task.sleep(for: .milliseconds(900))
            hud.simulate(level: level, muted: false)
            try? await Task.sleep(for: .milliseconds(Int(VolumeHUDController.hold * 1000) + 120))
            level = max(0, level - 1.0 / 16.0)
            hud.simulate(level: level, muted: false)
        }
    }
}
#endif
