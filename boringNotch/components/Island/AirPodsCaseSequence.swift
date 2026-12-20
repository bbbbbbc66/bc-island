//
//  AirPodsCaseSequence.swift
//  boringNotch
//
//  Pre-rendered 3D AirPods case turn for the connect notice.
//
//  The animation is a frame sequence rendered offline (24 frames, 192×192, with alpha). The app
//  never runs 3D at runtime: it loads the PNGs once and steps through them a single time.
//
//  Rules this file enforces:
//  - the sequence plays once and then holds its last frame; it never loops
//  - "Reduce Motion" or a missing/incomplete sequence shows a static image instead
//  - no substitute asset is ever used: when the frames are absent the notice falls back to the
//    system SF Symbol that the rest of the app already uses
//

import AppKit
import CoreBluetooth
import IOBluetooth
import Security
import SwiftUI

// MARK: - Battery

/// Reads the battery level of a connected AirPods device.
///
/// The levels live in undocumented `IOBluetoothDevice` properties (`batteryPercentLeft`,
/// `batteryPercentRight`, `batteryPercentCase`, `batteryPercentSingle`,
/// `batteryPercentCombined`). They are only ever read: when nothing can be read the caller shows
/// no ring at all, never an invented number.
///
/// Bluetooth access needs BOTH the `com.apple.security.device.bluetooth` entitlement and an
/// `NSBluetoothAlwaysUsageDescription` string in Info.plist. Missing either one makes macOS abort
/// the process on the first Bluetooth call, so both are checked before anything touches
/// IOBluetooth.
@MainActor
final class AirPodsBattery: NSObject, ObservableObject, @preconcurrency CBCentralManagerDelegate {
    static let shared = AirPodsBattery()

    @Published private(set) var authorization: CBManagerAuthorization = .notDetermined
    private var central: CBCentralManager?

    private override init() {
        super.init()
        refreshAuthorization()
    }

    func refreshAuthorization() {
        let status: CBManagerAuthorization = Self.hasBluetoothConfiguration ? CBManager.authorization : .restricted
        if status != authorization { authorization = status }
    }

    /// Only called by the enable button in Media settings. The OS owns the decision.
    func requestAuthorization() {
        refreshAuthorization()
        guard authorization == .notDetermined, central == nil else { return }
        central = CBCentralManager(delegate: self, queue: .main, options: [CBCentralManagerOptionShowPowerAlertKey: false])
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        refreshAuthorization()
    }

    /// Level shown in the ring: the earbuds, i.e. the lower of left and right, because that is what
    /// decides how long you can keep listening. Falls back to the single/Combined readings.
    func earbudsLevel(deviceUID: String?, name: String) -> Int? {
        // Preflight never creates a manager or starts an authorization request.
        refreshAuthorization()
        guard authorization == .allowedAlways,
              let device = Self.connectedDevice(deviceUID: deviceUID, name: name) else { return nil }

        let left = Self.percent(device, "batteryPercentLeft")
        let right = Self.percent(device, "batteryPercentRight")
        if let left, let right { return min(left, right) }
        return Self.percent(device, "batteryPercentSingle")
            ?? Self.percent(device, "batteryPercentCombined") ?? left ?? right
    }

    // MARK: Lookup

    private static func connectedDevice(deviceUID: String?, name: String) -> IOBluetoothDevice? {
        guard let devices = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] else { return nil }
        let connected = devices.filter { $0.isConnected() }
        guard !connected.isEmpty else { return nil }

        // The Core Audio UID carries the Bluetooth address; matching on it is exact.
        if let deviceUID {
            let wanted = hexDigits(deviceUID)
            if wanted.count == 12,
               let match = connected.first(where: { hexDigits($0.addressString ?? "") == wanted }) {
                return match
            }
        }
        let matches = connected.filter { ($0.name ?? "").caseInsensitiveCompare(name) == .orderedSame }
        return matches.count == 1 ? matches.first : nil
    }

    private static func percent(_ device: IOBluetoothDevice, _ key: String) -> Int? {
        guard device.responds(to: NSSelectorFromString(key)),
              let value = device.value(forKey: key) as? NSNumber else { return nil }
        let level = value.intValue
        guard (0...100).contains(level) else { return nil }
        return level
    }

    private static func hexDigits(_ text: String) -> String {
        String(text.uppercased().filter { $0.isHexDigit })
    }

    private static var hasBluetoothEntitlement: Bool {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        let value = SecTaskCopyValueForEntitlement(
            task, "com.apple.security.device.bluetooth" as CFString, nil
        )
        return (value as? Bool) == true
    }

    /// True only when the process can legally touch IOBluetooth: entitlement present AND the
    /// Info.plist carries a non-empty usage description. macOS aborts the process on the first
    /// Bluetooth call when either is missing, so this gate must stay in front of every call.
    private static let hasBluetoothConfiguration: Bool = {
        guard hasBluetoothEntitlement else { return false }
        let usage = Bundle.main.object(forInfoDictionaryKey: "NSBluetoothAlwaysUsageDescription") as? String
        return !(usage?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }()
}

// MARK: - Battery ring

/// A ring with no visible text. Nothing is drawn without a valid reading.
struct IslandBatteryRing: View {
    let level: Int?
    var side: CGFloat = 20

    private var lineWidth: CGFloat { max(2, side * 0.13) }

    /// Three-band tint: red at a fifth or below, yellow up to half, green above that.
    private func tint(for level: Int) -> Color {
        if level <= 20 { return Color(red: 1.0, green: 0.23, blue: 0.19) }
        if level <= 50 { return Color(red: 1.0, green: 0.80, blue: 0.0) }
        return Color(red: 0.20, green: 0.78, blue: 0.35)
    }

    var body: some View {
        if let level, (0...100).contains(level) {
            ZStack {
                Circle()
                    .stroke(.white.opacity(0.18), lineWidth: lineWidth)
                if level > 0 {
                    Circle()
                        .trim(from: 0, to: CGFloat(level) / 100)
                        .stroke(tint(for: level), style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
            }
            .frame(width: side, height: side)
            .accessibilityHidden(true)
        }
    }
}

// MARK: - Bundled sequence

enum AirPodsCaseSequence {
    /// Frames the renderer is expected to produce.
    static let frameCount = 24
    /// Nominal length of the turn: 24 frames at ~24 fps.
    static let duration: TimeInterval = 1.0
    /// Edge of the source frames in pixels. Frames are square and carry an alpha channel.
    static let frameEdge: CGFloat = 192
    /// Folder reference copied into the bundle by the Resources build phase.
    static let folderName = "AirPodsCaseSequence"

    /// Every frame, or an empty array when the bundle does not hold a complete sequence.
    /// A partial sequence is treated as missing: half a turn is worse than a static image.
    @MainActor static let frames: [NSImage] = load()

    static func frameFileName(_ index: Int) -> String {
        String(format: "frame_%02d.png", index)
    }

    @MainActor
    private static func load() -> [NSImage] {
        guard let folder = Bundle.main.url(forResource: folderName, withExtension: nil) else { return [] }

        var loaded: [NSImage] = []
        loaded.reserveCapacity(frameCount)
        for index in 0..<frameCount {
            let url = folder.appendingPathComponent(frameFileName(index))
            guard let image = NSImage(contentsOf: url) else { return [] }
            loaded.append(image)
        }
        return loaded
    }
}

// MARK: - Playback

/// Steps through the pre-rendered turn exactly once and then holds the last frame.
///
/// With "Reduce Motion" enabled, or when the sequence is missing, the settled front view (or the
/// caller's static glyph) is shown directly and nothing is scheduled.
struct AirPodsCaseTurnView: View {
    let frames: [NSImage]

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var index = 0
    @State private var playback: Task<Void, Never>?

    var body: some View {
        Image(nsImage: frames[min(index, frames.count - 1)])
            .resizable()
            .interpolation(.high)
            .aspectRatio(1, contentMode: .fit)
            // Frames must never be tweened by the notice transition around them.
            .transaction { $0.animation = nil }
            .onAppear(perform: playOnce)
            .onDisappear {
                playback?.cancel()
                playback = nil
            }
    }

    private func playOnce() {
        guard playback == nil else { return }
        guard !reduceMotion, frames.count > 1 else {
            // Static image: the settled front view, no playback at all.
            index = frames.count - 1
            return
        }

        let step = AirPodsCaseSequence.duration / Double(frames.count)
        playback = Task { @MainActor in
            for next in 1..<frames.count {
                try? await Task.sleep(for: .seconds(step))
                guard !Task.isCancelled else { return }
                index = next
            }
            // Last frame stays on screen until the notice itself is retracted.
        }
    }
}

// MARK: - Notice content

/// The headset artwork stays on the left and the optional battery ring on the right.
struct HeadphoneNoticeContent: View {
    let symbol: String
    let playsCaseTurn: Bool
    /// Edge of the artwork square in points, derived from the closed pill height.
    let side: CGFloat
    /// Edge of the battery ring in points. Kept well below the artwork so it reads as a gauge.
    var ringSide: CGFloat = 20
    /// Real battery reading, or `nil` when none could be read.
    let battery: Int?
    /// Leading inset used by the legacy notch layout. Floating pills already provide their own
    /// balanced outer inset.
    var leadingInset: CGFloat = 10

    private var frames: [NSImage] { playsCaseTurn ? AirPodsCaseSequence.frames : [] }

    var body: some View {
        HStack(spacing: 6) {
            // Left: the case turn, or the static system glyph when the sequence is missing.
            if frames.isEmpty {
                IslandNoticeSymbol(symbol: symbol, size: 15, animated: false)
            } else {
                AirPodsCaseTurnView(frames: frames)
                    .frame(width: side, height: side)
            }

            Spacer(minLength: 0)

            IslandBatteryRing(level: battery, side: ringSide)
        }
        .foregroundStyle(.white)
        .padding(.leading, leadingInset)
    }
}
