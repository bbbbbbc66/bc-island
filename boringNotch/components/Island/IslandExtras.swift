//
//  IslandExtras.swift
//  boringNotch
//
//  iOS-style secondary island + one shared short-notice entry.
//
//  - `IslandNoticeCenter` is the single entry every short notice goes through (power, headphones,
//    calendar, timer finish). Notices never change `coordinator.currentView` and never steal focus.
//  - `IslandHitRegions` collects the screen-space rects that are allowed to receive mouse events so
//    the transparent window can let clicks through everywhere else.
//  - `IslandSecondaryCapsule` / `IslandSecondaryPanel` are the compact and expanded halves of the
//    secondary island; `IslandSecondaryState` is the flag they share.
//  - `AudioOutputMonitor` and `CalendarDueMonitor` only forward facts they can actually confirm.
//

import AppKit
import Combine
import CoreAudio
import Defaults
import EventKit
import SwiftUI

// MARK: - Shared notice entry

@MainActor
final class IslandNoticeCenter: ObservableObject {
    static let shared = IslandNoticeCenter()

    struct Notice: Identifiable, Equatable {
        /// Extra artwork the notice may carry. Text-only notices use `.none`.
        enum Media: Equatable {
            case none
            case headphones
            /// Pre-rendered 3D AirPods case turn. Connect notices only.
            case airpodsCase
        }

        let id = UUID()
        let key: String
        let title: String
        let symbol: String
        let duration: TimeInterval
        let media: Media
        /// Spoken label when the visible title is shorter than what should be announced.
        let accessibilityText: String?
        /// Real battery reading, filled in when one becomes available. Never invented.
        var battery: Int?
    }

    @Published private(set) var current: Notice?
    private var queue: [Notice] = []
    private var hideTask: Task<Void, Never>?
    /// Keys already shown, so the same event never pops twice.
    private var postedKeys: Set<String> = []

    private init() {}

    /// Queues a notice. `key` identifies the event: posting the same key again is ignored.
    func post(key: String,
              title: String,
              symbol: String,
              duration: TimeInterval = 5,
              media: Notice.Media = .none,
              accessibilityText: String? = nil,
              battery: Int? = nil) {
        guard !postedKeys.contains(key) else { return }
        postedKeys.insert(key)

        let notice = Notice(
            key: key, title: title, symbol: symbol, duration: duration,
            media: media, accessibilityText: accessibilityText, battery: battery
        )
        if current == nil {
            present(notice)
        } else {
            // Keep the queue short: stale notices are not worth showing late.
            if queue.count >= 2 { queue.removeFirst() }
            queue.append(notice)
        }
    }

    /// Fills in a value that was not available when the notice was posted or queued.
    /// The notice keeps its id, so artwork that is already playing does not restart.
    func updateBattery(key: String, _ level: Int?) {
        if var notice = current, notice.key == key {
            guard notice.battery != level else { return }
            notice.battery = level
            current = notice
        } else if let index = queue.firstIndex(where: { $0.key == key }) {
            queue[index].battery = level
        }
    }

    /// Allows the same logical event to notify again (used when the opposite transition happens).
    func forget(key: String) {
        postedKeys.remove(key)
    }

    func dismiss() {
        hideTask?.cancel()
        hideTask = nil
        current = nil
        presentNext()
    }

    private func present(_ notice: Notice) {
        current = notice
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(notice.duration))
            guard let self, !Task.isCancelled else { return }
            self.current = nil
            self.presentNext()
        }
    }

    private func presentNext() {
        guard current == nil, !queue.isEmpty else { return }
        present(queue.removeFirst())
    }
}

// MARK: - Icon-only notice

/// Icon-only notice content: the device symbol pops in and emits one pulse ring, the way a
/// headphone connect reads on iOS. The pill itself never changes size.
///
/// With `animated` off the same glyph is shown statically, which is what a notice falls back to
/// when its artwork is missing.
struct IslandNoticeSymbol: View {
    let symbol: String
    var size: CGFloat = 15
    var animated: Bool = true

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false
    @State private var pulse = false

    var body: some View {
        ZStack {
            Circle()
                .strokeBorder(.white.opacity(0.55), lineWidth: 1.5)
                .frame(width: size, height: size)
                .scaleEffect(pulse ? 1.5 : 0.8)
                .opacity(pulse ? 0 : (appeared ? 0.6 : 0))

            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(.white)
                .scaleEffect(appeared ? 1 : 0.45)
                .opacity(appeared ? 1 : 0)
        }
        .frame(width: size, height: size)
        .onAppear {
            guard animated, !reduceMotion else {
                appeared = true
                return
            }
            withAnimation(.spring(response: 0.36, dampingFraction: 0.58)) { appeared = true }
            withAnimation(.easeOut(duration: 0.9)) { pulse = true }
        }
    }
}

// MARK: - Mouse pass-through regions

/// Screen-space rects that may receive mouse events. Everything else in the transparent window is
/// click-through. When no rect is registered the window keeps its previous behaviour, so a probe
/// failure can never make the island unclickable.
@MainActor
final class IslandHitRegions: ObservableObject {
    static let shared = IslandHitRegions()

    @Published private(set) var rects: [CGRect] = []
    /// Set while a file drag is targeting the island: the drop target must stay live.
    @Published private(set) var forceInteractive = false

    private var main: CGRect?
    private var secondary: CGRect?
    private var secondaryExpanded: CGRect?

    private init() {}

    func setMain(_ rect: CGRect?) { main = rect; publish() }
    func setSecondary(_ rect: CGRect?) { secondary = rect; publish() }
    func setSecondaryExpanded(_ rect: CGRect?) { secondaryExpanded = rect; publish() }
    func setForceInteractive(_ value: Bool) { forceInteractive = value }

    private func publish() {
        rects = [main, secondary, secondaryExpanded].compactMap { $0 }
    }
}

/// Reports the view's own frame in screen coordinates, so the window can hit-test without having to
/// guess how SwiftUI flipped the coordinate space.
struct ScreenRectProbe: NSViewRepresentable {
    let onChange: (CGRect) -> Void

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        nsView.onChange = onChange
        nsView.report()
    }

    final class ProbeView: NSView {
        var onChange: ((CGRect) -> Void)?

        override func layout() {
            super.layout()
            report()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            report()
        }

        func report() {
            guard let window, bounds.width > 0, bounds.height > 0 else { return }
            let inWindow = convert(bounds, to: nil)
            let onScreen = window.convertToScreen(inWindow)
            let callback = onChange
            // Never mutate published state while SwiftUI is updating the view tree.
            DispatchQueue.main.async { callback?(onScreen) }
        }
    }
}

// MARK: - Secondary island

extension Notification.Name {
    static let islandSecondaryCollapse = Notification.Name("IslandSecondaryCollapse")
}

/// Shared expanded flag: the capsule lives inside `IslandMotionSurface` while the panel is an
/// overlay positioned by the host, so both halves need the same state.
@MainActor
final class IslandSecondaryState: ObservableObject {
    static let shared = IslandSecondaryState()
    @Published var expanded = false
    private init() {}
}

/// Capsule content of the secondary island.
///
/// The black pill itself is drawn and animated by `IslandMotionSurface`; this view only supplies
/// the icon, the readout and the gestures. Tap jumps to the timer page, long press opens the
/// controls, swipe up collapses them. The readout stays visible while paused and disappears once
/// the timer finishes (the finish notice is posted exactly once).
struct IslandSecondaryCapsule: View {
    static let capsuleWidth: CGFloat = 82

    @ObservedObject var manager = IslandTimerManager.shared
    @ObservedObject private var state = IslandSecondaryState.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let onTap: () -> Void

    private var animation: Animation? {
        reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.85)
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let seconds = manager.timer.seconds(at: context.date)
            HStack(spacing: 5) {
                Image(systemName: "timer")
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                Text(String(format: "%02d:%02d", seconds / 60, seconds % 60))
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .monospacedDigit()
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(Capsule().strokeBorder(.white.opacity(0.16)).allowsHitTesting(false))
            .contentShape(Capsule())
            .onTapGesture { onTap() }
            .onLongPressGesture(minimumDuration: 0.35) {
                withAnimation(animation) { state.expanded = true }
            }
            .gesture(
                DragGesture(minimumDistance: 10)
                    .onEnded { value in
                        guard state.expanded, value.translation.height < -12 else { return }
                        withAnimation(animation) { state.expanded = false }
                    }
            )
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Timer")
            .accessibilityValue(Text(verbatim: "\(seconds) seconds"))
            .accessibilityAddTraits(.isButton)
            .background(
                ScreenRectProbe { IslandHitRegions.shared.setSecondary($0) }
            )
        }
    }
}

/// Expanded controls of the secondary island. The host positions it under the capsule.
struct IslandSecondaryPanel: View {
    static let expandedWidth: CGFloat = 168

    @ObservedObject var manager = IslandTimerManager.shared
    @ObservedObject private var state = IslandSecondaryState.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var escMonitor: Any?

    private var animation: Animation? {
        reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.85)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Timer")
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .foregroundStyle(.white.opacity(0.6))

            TimelineView(.periodic(from: .now, by: 1)) { context in
                let seconds = manager.timer.seconds(at: context.date)
                Text(String(format: "%02d:%02d", seconds / 60, seconds % 60))
                    .font(.system(size: 26, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white)
            }

            HStack(spacing: 6) {
                switch manager.timer.phase {
                case .running:
                    controlButton("Pause") { manager.pause() }
                case .paused:
                    controlButton("Resume") { manager.resume() }
                case .idle, .finished:
                    EmptyView()
                }
                controlButton("Cancel") { manager.cancel() }
            }
        }
        .padding(12)
        .frame(width: Self.expandedWidth, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous).fill(.black)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(.white.opacity(0.16))
                .allowsHitTesting(false)
        )
        .background(
            ScreenRectProbe { IslandHitRegions.shared.setSecondaryExpanded($0) }
        )
        .onExitCommand { collapse() }
        .onReceive(NotificationCenter.default.publisher(for: .islandSecondaryCollapse)) { _ in
            collapse()
        }
        .onAppear(perform: installEscMonitor)
        .onDisappear {
            removeEscMonitor()
            IslandHitRegions.shared.setSecondaryExpanded(nil)
        }
    }

    private func controlButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .frame(height: 28)
                .background(Capsule().fill(.white.opacity(0.14)))
                .overlay(Capsule().strokeBorder(.white.opacity(0.14)))
        }
        .buttonStyle(.plain)
    }

    private func collapse() {
        withAnimation(animation) { state.expanded = false }
    }

    private func installEscMonitor() {
        // Esc only reaches a local monitor when the app is key; swipe up always works.
        escMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == 53 else { return event }
            NotificationCenter.default.post(name: .islandSecondaryCollapse, object: nil)
            return nil
        }
    }

    private func removeEscMonitor() {
        if let escMonitor { NSEvent.removeMonitor(escMonitor) }
        escMonitor = nil
    }
}

// MARK: - Audio output monitor

/// Forwards only what can actually be confirmed:
/// - a device that appeared in the hardware device list, is identifiable as AirPods and already has
///   a live output stream → "Connected", carrying the pre-rendered case turn
/// - the default output changed to an already known device → "Output switched to…"
///
/// Anything that cannot be confirmed as an AirPods connection is never called "Connected": a
/// generic Bluetooth headset only ever produces the output-switch notice, with a generic glyph.
/// AirPods battery readings are optional and go through the shared authorization service.
@MainActor
final class AudioOutputMonitor {
    static let shared = AudioOutputMonitor()

    private var knownDevices: Set<AudioObjectID> = []
    private var lastDefaultOutput: AudioObjectID = kAudioObjectUnknown
    private var recentlyConnected: [AudioObjectID: Date] = [:]
    private var eventSequence = 0
    private var started = false

    private init() {}

    func start() {
        guard !started else { return }
        started = true

        // Initial sample is silent: only later edges produce notices.
        knownDevices = Set(Self.currentDeviceIDs())
        lastDefaultOutput = Self.defaultOutputDevice()

        Self.addListener(selector: kAudioHardwarePropertyDevices) { [weak self] in
            Task { @MainActor in self?.devicesChanged() }
        }
        Self.addListener(selector: kAudioHardwarePropertyDefaultOutputDevice) { [weak self] in
            Task { @MainActor in self?.defaultOutputChanged() }
        }
    }

    private func devicesChanged() {
        let current = Set(Self.currentDeviceIDs())
        let appeared = current.subtracting(knownDevices)
        knownDevices = current

        let now = Date()
        for id in appeared where Self.looksLikeHeadphones(id) {
            guard let name = Self.deviceName(id) else { continue }
            // "Connected" is claimed only for a device we can positively identify as AirPods and
            // whose output stream is already live. Everything else waits for the output-switch edge.
            guard Self.isAirPods(name), Self.hasOutputStream(id) else { continue }

            recentlyConnected[id] = now
            postHeadphones(id: id, name: name, connected: true)
        }

        prune(now: now)
    }

    private func retryBattery(key: String, uid: String?, name: String) {
        Task { @MainActor in
            for delay in [0.4, 1.2] {
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return }
                if let level = AirPodsBattery.shared.earbudsLevel(deviceUID: uid, name: name) {
                    IslandNoticeCenter.shared.updateBattery(key: key, level)
                    return
                }
            }
        }
    }

    private func defaultOutputChanged() {
        let current = Self.defaultOutputDevice()
        defer { lastDefaultOutput = current }
        guard current != kAudioObjectUnknown, current != lastDefaultOutput else { return }
        guard Self.looksLikeHeadphones(current), let name = Self.deviceName(current) else { return }

        // A device that just produced a "Connected" notice must not double up.
        if let connectedAt = recentlyConnected[current], Date().timeIntervalSince(connectedAt) < 2 {
            return
        }

        postHeadphones(id: current, name: name, connected: false)
    }

    private func postHeadphones(id: AudioObjectID, name: String, connected: Bool) {
        let uid = Self.deviceUID(id)
        let key = nextEventKey("audio.\(connected ? "connect" : "output").\(uid ?? String(id))")
        let isAirPods = Self.isAirPods(name)
        let battery = AirPodsBattery.shared
        let level = isAirPods ? battery.earbudsLevel(deviceUID: uid, name: name) : nil
        IslandNoticeCenter.shared.post(
            key: key,
            title: connected ? "\(name) Connected" : "Output switched to \(name)",
            symbol: Self.symbol(for: name),
            media: connected && isAirPods && !Self.isAirPodsMax(name) ? .airpodsCase : .headphones,
            battery: level
        )
        if isAirPods && level == nil && battery.authorization == .allowedAlways {
            retryBattery(key: key, uid: uid, name: name)
        }
    }

    /// One edge, one notice: the sequence number keeps two edges in the same second apart while
    /// `IslandNoticeCenter` still refuses a repeated key.
    private func nextEventKey(_ base: String) -> String {
        eventSequence += 1
        return "\(base).\(eventSequence)"
    }

    private func prune(now: Date) {
        guard recentlyConnected.count > 32 else { return }
        recentlyConnected = recentlyConnected.filter { now.timeIntervalSince($0.value) < 60 }
    }

    /// Picks the closest SF Symbol for a device name, falling back to the generic headphones glyph
    /// whenever a symbol is unavailable on this system.
    private static func symbol(for name: String) -> String {
        let lowered = name.lowercased()
        let candidates: [String]
        if lowered.contains("max") {
            candidates = ["airpodsmax", "headphones"]
        } else if lowered.contains("pro") {
            candidates = ["airpodspro", "headphones"]
        } else if lowered.contains("airpods") {
            candidates = ["airpods", "headphones"]
        } else if lowered.contains("beats") {
            candidates = ["beats.headphones", "headphones"]
        } else {
            candidates = ["headphones"]
        }
        return candidates.first { NSImage(systemSymbolName: $0, accessibilityDescription: nil) != nil }
            ?? "headphones"
    }

    private static func isAirPods(_ name: String) -> Bool {
        name.lowercased().contains("airpods")
    }

    /// AirPods Max has no charging case, so the case turn would be wrong for it.
    private static func isAirPodsMax(_ name: String) -> Bool {
        let lowered = name.lowercased()
        return lowered.contains("airpods") && lowered.contains("max")
    }

    // MARK: Core Audio helpers

    private static func addListener(selector: AudioObjectPropertySelector, handler: @escaping () -> Void) {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, nil
        ) { _, _ in handler() }
    }

    private static func currentDeviceIDs() -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size
        ) == noErr, size > 0 else { return [] }

        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var ids = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids
        ) == noErr else { return [] }
        return ids
    }

    private static func defaultOutputDevice() -> AudioObjectID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var id = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id
        ) == noErr else { return kAudioObjectUnknown }
        return id
    }

    private static func deviceName(_ id: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var name: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        let status = withUnsafeMutablePointer(to: &name) { pointer in
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, pointer)
        }
        guard status == noErr else { return nil }
        let text = name as String
        return text.isEmpty ? nil : text
    }

    private static func deviceUID(_ id: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var uid: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        let status = withUnsafeMutablePointer(to: &uid) { pointer in
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, pointer)
        }
        guard status == noErr else { return nil }
        let text = uid as String
        return text.isEmpty ? nil : text
    }

    private static func transportType(_ id: AudioObjectID) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var type: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &type) == noErr else { return nil }
        return type
    }

    /// True when the device already exposes at least one output stream, i.e. audio can actually be
    /// routed to it. A device that is merely listed is not treated as connected.
    private static func hasOutputStream(_ id: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr else { return false }
        return size >= UInt32(MemoryLayout<AudioStreamID>.size)
    }

    private static func looksLikeHeadphones(_ id: AudioObjectID) -> Bool {
        if transportType(id) == kAudioDeviceTransportTypeBluetooth { return true }
        guard let name = deviceName(id)?.lowercased() else { return false }
        let hints = ["airpods", "headphone", "beats", "耳机", "earbuds", "buds"]
        return hints.contains { name.contains($0) }
    }
}

// MARK: - Codex activity

@MainActor
final class CodexIslandActivity: NSObject, ObservableObject {
    static let shared = CodexIslandActivity()

    enum Phase: String {
        case working, needsInput, needsReply, finished, interrupted

        var waiting: Bool { self == .needsInput || self == .needsReply }
        var label: String {
            switch self {
            case .working: "Working"
            case .needsInput, .needsReply: "Needs Input"
            case .finished: "Done"
            case .interrupted: "Stopped"
            }
        }
    }

    struct Activity: Equatable {
        let phase: Phase
        let session: UUID
        let canOpenChat: Bool

        @MainActor func open() {
            let workspace = NSWorkspace.shared
            if canOpenChat,
               let url = URL(string: "codex://threads/\(session.uuidString.lowercased())"),
               workspace.open(url) { return }
            CodexIslandActivity.openApp()
        }
    }

    @Published private(set) var current: Activity?
    private var active: [Activity] = []
    /// Working activities must receive periodic heartbeats from the Codex monitor.
    /// This lease prevents a missed completion event from leaving "Working" on screen forever.
    private static let workingLease: TimeInterval = 15
    private var workingHeartbeats: [UUID: Date] = [:]
    private var clearTask: Task<Void, Never>?
    private var workingLeaseTask: Task<Void, Never>?
    private var completionActivity: NSObjectProtocol?

    var activeCount: Int { active.count }

    func open() {
        if let current { current.open() } else { Self.openApp() }
    }

    private static func openApp() {
        let workspace = NSWorkspace.shared
        if let app = workspace.urlForApplication(withBundleIdentifier: "com.openai.codex") {
            workspace.open(app)
        }
    }

    private override init() {
        super.init()
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(receiveNotification(_:)),
            name: .init("theboringteam.boringnotch.codexActivity"), object: nil,
            suspensionBehavior: .deliverImmediately
        )
    }

    @objc nonisolated private func receiveNotification(_ notification: Notification) {
        guard let message = notification.object as? String else { return }
        Task { @MainActor [weak self] in self?.receive(message) }
    }

    private func receive(_ message: String) {
        let parts = message.split(separator: ":", maxSplits: 2)
        guard parts.count >= 2,
              let session = UUID(uuidString: String(parts[1])) else { return }
        let answered = parts[0] == "resume"
        guard let phase = answered ? .working : Phase(rawValue: String(parts[0])) else { return }
        let activity = Activity(phase: phase, session: session,
                                canOpenChat: parts.count == 3 && parts[2] == "local")
        let previous = active.first { $0.session == session }
        if previous?.phase == .needsReply, !answered, phase == .working || phase == .finished { return }
        if phase == .working {
            workingHeartbeats[session] = Date()
            startWorkingLeaseMonitorIfNeeded()
        }
        guard previous != activity else { return }
        guard current != activity else { return }
        clearTask?.cancel()
        endCompletionActivity()
        active.removeAll { $0.session == session }

        if phase == .working || phase.waiting {
            active.append(activity)
        } else {
            workingHeartbeats.removeValue(forKey: session)
            stopWorkingLeaseMonitorIfIdle()
        }
        if let next = active.last(where: { $0.phase.waiting }) ?? active.last {
            current = next
        } else {
            current = activity
            completionActivity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep,
                reason: "Dismiss the Codex completion indicator on time"
            )
            clearTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(phase == .finished ? 10 : 5))
                guard !Task.isCancelled, let self else { return }
                self.clearTerminalActivity(activity)
            }
        }
        NSLog("Codex island activity: %@", phase.rawValue)
    }

    private func clearTerminalActivity(_ activity: Activity) {
        guard current == activity else { return }
        current = nil
        clearTask = nil
        endCompletionActivity()
        NSLog("Codex island activity cleared: %@", activity.phase.rawValue)
    }

    private func startWorkingLeaseMonitorIfNeeded() {
        guard workingLeaseTask == nil else { return }
        workingLeaseTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                self.expireStaleWorkingActivities()
            }
        }
    }

    private func stopWorkingLeaseMonitorIfIdle() {
        guard !active.contains(where: { $0.phase == .working }) else { return }
        workingLeaseTask?.cancel()
        workingLeaseTask = nil
    }

    private func expireStaleWorkingActivities(now: Date = Date()) {
        let cutoff = now.addingTimeInterval(-Self.workingLease)
        let expired = active.filter { activity in
            guard activity.phase == .working else { return false }
            guard let heartbeat = workingHeartbeats[activity.session] else { return true }
            return heartbeat <= cutoff
        }
        for activity in expired {
            active.removeAll { $0.session == activity.session }
            workingHeartbeats.removeValue(forKey: activity.session)
            if current == activity {
                current = active.last(where: { $0.phase.waiting }) ?? active.last
            }
            NSLog("Codex island activity expired without heartbeat: %@", activity.session.uuidString)
        }
        stopWorkingLeaseMonitorIfIdle()
    }

    private func endCompletionActivity() {
        if let completionActivity {
            ProcessInfo.processInfo.endActivity(completionActivity)
            self.completionActivity = nil
        }
    }
}

// MARK: - Calendar due monitor

/// Fires a notice when an event from an already authorized and already selected calendar starts.
/// - "Due" means the event start time.
/// - Each event notifies once; rescheduling or cancelling changes the key, so it re-queues.
/// - No permission → nothing. Waking up never replays a backlog: only events that started within
///   the last two minutes are eligible. No system notification is ever sent.
@MainActor
final class CalendarDueMonitor: ObservableObject {
    static let shared = CalendarDueMonitor()

    @Published private(set) var upcomingEvent: EventModel?
    private let service = CalendarService()
    private var pollTimer: Timer?
    private var notified: [String: Date] = [:]
    private var started = false

    private init() {}

    func start() {
        guard !started else { return }
        started = true

        pollTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.check() }
        }
        NotificationCenter.default.addObserver(
            forName: .EKEventStoreChanged, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in await self?.check() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in await self?.check() }
        }

        Task { await check() }
    }

    func check() async {
        // Never request access here: without full access nothing is shown.
        let status = EKEventStore.authorizationStatus(for: .event)
        let authorized: Bool
        if #available(macOS 14.0, *) {
            authorized = status == .fullAccess
        } else {
            authorized = status == .authorized
        }
        guard authorized else {
            upcomingEvent = nil
            return
        }

        let ids = Array(CalendarManager.shared.selectedCalendarIDs)
        guard !ids.isEmpty else {
            upcomingEvent = nil
            return
        }

        let now = Date()
        let windowStart = now.addingTimeInterval(-120)
        let events = await service.events(from: windowStart, to: now.addingTimeInterval(30 * 60), calendars: ids)
        let eligible = events.filter { event in
            guard !event.isAllDay, case let .event(attendance) = event.type else { return false }
            return attendance != .declined
        }
        let upcoming = eligible.filter { $0.start > now }.min { $0.start < $1.start }
        if upcomingEvent != upcoming { upcomingEvent = upcoming }

        for event in eligible {
            guard event.start <= now, event.start > windowStart else { continue }
            let key = "calendar.\(event.id).\(Int(event.start.timeIntervalSince1970))"
            guard notified[key] == nil else { continue }
            notified[key] = now
            IslandNoticeCenter.shared.post(key: key, title: event.title, symbol: "calendar")
        }

        prune(now: now)
    }

    private func prune(now: Date) {
        guard notified.count > 200 else { return }
        notified = notified.filter { now.timeIntervalSince($0.value) < 86_400 }
    }
}
