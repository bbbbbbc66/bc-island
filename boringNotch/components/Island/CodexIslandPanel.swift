import SwiftUI

@MainActor
struct CodexIslandPanel: View {
    @ObservedObject private var activity = CodexIslandActivity.shared
    @ObservedObject private var usageCache = CodexUsageCache.shared

    private let accent = Color(red: 0.48, green: 0.50, blue: 0.96)
    private let usageGradient = LinearGradient(
        stops: [
            .init(color: Color(red: 0.56, green: 0.62, blue: 0.99), location: 0),
            .init(color: Color(red: 0.77, green: 0.55, blue: 0.88), location: 0.34),
            .init(color: Color(red: 0.78, green: 0.31, blue: 0.66), location: 0.65),
            .init(color: Color(red: 0.52, green: 0.23, blue: 0.55), location: 1)
        ],
        startPoint: .leading,
        endPoint: .trailing
    )

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            header
            Rectangle().fill(Color.primary.opacity(0.14))
                .frame(height: 0.5)
                .accessibilityHidden(true)
            if let usage = usageCache.windows, !usage.isEmpty {
                HStack(alignment: .top, spacing: 16) {
                    ForEach(usage, content: usageMeter)
                }
                .accessibilityElement(children: .contain)
            } else {
                Text(usageCache.windows == nil ? "Loading usage…" : "Usage unavailable")
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundStyle(Color.primary.opacity(0.67))
                    .frame(maxWidth: .infinity, minHeight: 45, alignment: .leading)
            }
        }
        .padding(.horizontal, 6)
        .padding(.top, 15.5)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: Text("Open Codex")) { activity.open() }
        .task {
            while !Task.isCancelled {
                await usageCache.refreshIfNeeded {
                    await XPCHelperClient.shared.readCodexUsage()
                }
                do { try await Task.sleep(for: CodexUsageCache.refreshInterval) } catch { return }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 9) {
            ChatGPTMark()
                .foregroundStyle(Color.primary)
                .frame(width: 31, height: 31)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Codex")
                    .font(.system(size: 16, weight: .bold, design: .rounded))
                    .foregroundStyle(Color.primary)
                HStack(spacing: 5) {
                    Circle().fill(statusColor)
                        .frame(width: 5, height: 5)
                        .accessibilityHidden(true)
                    Text(activity.current?.phase.label ?? "Idle")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.primary.opacity(0.8))
                    if activity.activeCount > 1 {
                        Text("\(activity.activeCount) active")
                            .font(.system(size: 10, weight: .semibold, design: .rounded))
                            .foregroundStyle(Color.primary.opacity(0.65))
                    }
                }
            }
            if usageCache.isShowingPreviousUsage {
                Spacer(minLength: 0)
                Text("Last known usage")
                    .font(.system(size: 10, weight: .medium, design: .rounded))
                    .foregroundStyle(Color.primary.opacity(0.65))
            }
        }
    }

    private var statusColor: Color {
        switch activity.current?.phase {
        case .working: return accent
        case .needsInput, .needsReply: return .orange
        case .finished: return .green
        default: return .primary.opacity(0.4)
        }
    }

    private func usageMeter(_ window: CodexUsageWindow) -> some View {
        let label = window.minutes == 10_080 ? "Weekly" : window.minutes == 300 ? "5 hours" : "\(window.minutes) min"
        let proportion = Double(window.remainingPercent) / 100
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(label)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(Color.primary.opacity(0.76))
                Spacer(minLength: 0)
                Text("\(proportion, format: .percent.precision(.fractionLength(0))) left")
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                    .monospacedDigit()
            }
            GeometryReader { geometry in
                let fillWidth = geometry.size.width * proportion
                Capsule().fill(Color.primary.opacity(0.13))
                    .overlay(alignment: .leading) {
                        if fillWidth > 0 {
                            Capsule().fill(usageGradient)
                                .frame(width: fillWidth)
                                .overlay(alignment: .trailing) {
                                    Circle().fill(.white)
                                        .frame(width: min(8, fillWidth), height: min(8, fillWidth))
                                        .shadow(color: .black.opacity(0.18), radius: 1.5, y: 0.5)
                                }
                        }
                    }
            }
            .frame(height: 6)
            .accessibilityHidden(true)
            if let reset = window.resetAt {
                Text("Resets \(resetLabel(reset))")
                    .font(.system(size: 10, weight: .medium, design: .rounded))
                    .foregroundStyle(Color.primary.opacity(0.65))
                    .lineLimit(1)
            }
        }
        .foregroundStyle(Color.primary)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text("\(label) remaining"))
        .accessibilityValue(Text(proportion, format: .percent.precision(.fractionLength(0))))
        .accessibilityHint(Text(window.resetAt.map { "Resets \(resetLabel($0))" } ?? ""))
    }

    private func resetLabel(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
        return date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }
}

@MainActor
final class CodexUsageCache: ObservableObject {
    static let shared = CodexUsageCache()
    static let refreshInterval: Duration = .seconds(60)
    private static let storageKey = "codex.usage.lastSuccessful.v1"

    @Published private(set) var windows: [CodexUsageWindow]?
    @Published private(set) var isShowingPreviousUsage = false

    private let defaults: UserDefaults
    private var nextRefresh: ContinuousClock.Instant?
    private var isRefreshing = false

    private init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        guard let data = defaults.data(forKey: Self.storageKey),
              let cached = try? JSONDecoder().decode([CodexUsageWindow].self, from: data),
              !cached.isEmpty else {
            return
        }
        windows = cached
        isShowingPreviousUsage = true
    }

    func refreshIfNeeded(
        at now: ContinuousClock.Instant = .now,
        read: @escaping @MainActor () async -> [CodexUsageWindow]
    ) async {
        guard !isRefreshing, now >= (nextRefresh ?? now) else { return }
        isRefreshing = true
        nextRefresh = now + Self.refreshInterval

        // A quick close cancels the view's polling task, but the shared read can still finish.
        await Task {
            defer { isRefreshing = false }
            let latest = await read()
            if latest.isEmpty {
                if windows == nil { windows = [] }
            } else {
                if windows != latest {
                    windows = latest
                }
                persist(latest)
            }
            let showingPreviousUsage = latest.isEmpty && windows?.isEmpty == false
            if isShowingPreviousUsage != showingPreviousUsage {
                isShowingPreviousUsage = showingPreviousUsage
            }
        }.value
    }

    private func persist(_ windows: [CodexUsageWindow]) {
        guard let data = try? JSONEncoder().encode(windows) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }
}

/// A single petal repeated around the centre. The six counters and the hexagon
/// are transparent, so the mark needs neither a background nor a bitmap mask.
struct ChatGPTMark: View {
    var body: some View {
        Blossom().fill(style: FillStyle(eoFill: true))
    }

    private struct Blossom: Shape {
        private static let outline: Path = {
            var flower = Path()
            var hexagon = Path()
            let centre = CGPoint(x: -1.25, y: -5.94)
            for index in 0..<6 {
                let turn = CGAffineTransform(rotationAngle: CGFloat(index) * .pi / 3)
                flower.addArc(center: centre, radius: 6.06,
                              startAngle: .degrees(198), endAngle: .degrees(318),
                              clockwise: false, transform: turn)
                let vertex = CGPoint(x: 0, y: -3).applying(turn)
                if index == 0 { hexagon.move(to: vertex) }
                else { hexagon.addLine(to: vertex) }
            }
            flower.closeSubpath()
            hexagon.closeSubpath()
            flower.addPath(hexagon)

            var petal = Path()
            petal.addArc(center: centre, radius: 4.49, startAngle: .degrees(180),
                         endAngle: .degrees(310), clockwise: false)
            petal.addLine(to: CGPoint(x: -3.30, y: -6.54))
            petal.addQuadCurve(to: CGPoint(x: -3.70, y: -5.86),
                               control: CGPoint(x: -3.70, y: -6.31))
            petal.addLine(to: CGPoint(x: -3.70, y: 0.86))
            petal.addLine(to: CGPoint(x: -5.74, y: -0.32))
            petal.closeSubpath()
            for index in 0..<6 {
                flower.addPath(petal, transform: .init(rotationAngle: CGFloat(index) * .pi / 3))
            }
            return flower
        }()

        func path(in rect: CGRect) -> Path {
            let scale = min(rect.width, rect.height) / 24
            return Self.outline.applying(CGAffineTransform(translationX: rect.midX, y: rect.midY)
                .scaledBy(x: scale, y: scale))
        }
    }
}
