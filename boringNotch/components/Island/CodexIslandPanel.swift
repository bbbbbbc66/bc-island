import SwiftUI

@MainActor
struct CodexIslandPanel: View {
    @ObservedObject private var activity = CodexIslandActivity.shared
    @ObservedObject private var usageCache = CodexUsageCache.shared

    private let accent = Color(red: 0.56, green: 0.66, blue: 1)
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
            Rectangle().fill(.white.opacity(0.11))
                .frame(height: 1)
                .accessibilityHidden(true)
            if let usage = usageCache.windows, !usage.isEmpty {
                HStack(alignment: .top, spacing: 16) {
                    ForEach(usage, content: usageMeter)
                }
                .accessibilityElement(children: .contain)
            } else {
                Text(usageCache.windows == nil ? "Loading usage…" : "Usage unavailable")
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundStyle(.white.opacity(0.67))
                    .frame(maxWidth: .infinity, minHeight: 45, alignment: .leading)
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 13)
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
            Image("codexActivityLogo")
                .resizable()
                .interpolation(.high)
                .frame(width: 31, height: 31)
                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Codex")
                    .font(.system(size: 16, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                HStack(spacing: 5) {
                    Circle().fill(statusColor)
                        .frame(width: 5, height: 5)
                        .accessibilityHidden(true)
                    Text(activity.current?.phase.label ?? "Idle")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.8))
                    if activity.activeCount > 1 {
                        Text("\(activity.activeCount) active")
                            .font(.system(size: 10, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                }
            }
            if usageCache.isShowingPreviousUsage {
                Spacer(minLength: 0)
                Text("Last known usage")
                    .font(.system(size: 10, weight: .medium, design: .rounded))
                    .foregroundStyle(.white.opacity(0.55))
            }
        }
    }

    private var statusColor: Color {
        switch activity.current?.phase {
        case .working: return accent
        case .needsInput, .needsReply: return Color(red: 1, green: 0.78, blue: 0.38)
        case .finished: return Color(red: 0.48, green: 0.85, blue: 0.64)
        default: return .white.opacity(0.4)
        }
    }

    private func usageMeter(_ window: CodexUsageWindow) -> some View {
        let label = window.minutes == 10_080 ? "Weekly" : window.minutes == 300 ? "5 hours" : "\(window.minutes) min"
        let proportion = Double(window.remainingPercent) / 100
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(label)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.76))
                Spacer(minLength: 0)
                Text("\(proportion, format: .percent.precision(.fractionLength(0))) left")
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                    .monospacedDigit()
            }
            GeometryReader { geometry in
                let fillWidth = geometry.size.width * proportion
                Capsule().fill(Color(red: 0.18, green: 0.15, blue: 0.21))
                    .overlay(alignment: .leading) {
                        if fillWidth > 0 {
                            Capsule().fill(usageGradient)
                                .frame(width: fillWidth)
                                .overlay(alignment: .trailing) {
                                    Circle().fill(.white)
                                        .frame(width: min(8, fillWidth), height: min(8, fillWidth))
                                }
                        }
                    }
            }
            .frame(height: 6)
            .accessibilityHidden(true)
            if let reset = window.resetAt {
                Text("Resets \(resetLabel(reset))")
                    .font(.system(size: 10, weight: .medium, design: .rounded))
                    .foregroundStyle(.white.opacity(0.6))
                    .lineLimit(1)
            }
        }
        .foregroundStyle(.white)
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

    @Published private(set) var windows: [CodexUsageWindow]?
    @Published private(set) var isShowingPreviousUsage = false

    private var nextRefresh: ContinuousClock.Instant?
    private var isRefreshing = false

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
            } else if windows != latest {
                windows = latest
            }
            let showingPreviousUsage = latest.isEmpty && windows?.isEmpty == false
            if isShowingPreviousUsage != showingPreviousUsage {
                isShowingPreviousUsage = showingPreviousUsage
            }
        }.value
    }
}
