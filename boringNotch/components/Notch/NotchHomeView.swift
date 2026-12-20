//
//  NotchHomeView.swift
//  boringNotch
//
//  Created by Hugo Persson on 2024-08-18.
//  Modified by Harsh Vardhan Goswami & Richard Kunkli & Mustafa Ramadan
//

import Combine
import Defaults
import SwiftUI

// MARK: - Music Player Components

struct MusicPlayerView: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject var musicManager = MusicManager.shared
    let albumArtNamespace: Namespace.ID

    var body: some View {
        if musicManager.isCurrentSourceExcluded {
            // Excluded sources are hidden from the expanded player as well, not just from the title.
            EmptyView()
        } else if vm.isFloatingIsland {
            MusicControlsView(floatingAlbumArtNamespace: albumArtNamespace)
        } else {
            HStack {
                AlbumArtView(vm: vm, albumArtNamespace: albumArtNamespace).padding(.all, 5)
                MusicControlsView().drawingGroup().compositingGroup()
            }
        }
    }
}

struct AlbumArtView: View {
    @ObservedObject var musicManager = MusicManager.shared
    @ObservedObject var vm: BoringViewModel
    let albumArtNamespace: Namespace.ID

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            if Defaults[.lightingEffect] {
                albumArtBackground
            }
            albumArtButton
        }
    }

    private var albumArtBackground: some View {
        Image(nsImage: musicManager.albumArt)
            .resizable()
            .clipped()
            .clipShape(
                RoundedRectangle(
                    cornerRadius: Defaults[.cornerRadiusScaling]
                        ? MusicPlayerImageSizes.cornerRadiusInset.opened
                        : MusicPlayerImageSizes.cornerRadiusInset.closed)
            )
            .aspectRatio(1, contentMode: .fit)
            .scaleEffect(x: 1.3, y: 1.4)
            .rotationEffect(.degrees(92))
            .blur(radius: 40)
            .opacity(musicManager.isPlaying ? 0.5 : 0)
    }

    private var albumArtButton: some View {
        ZStack {
            Button {
                musicManager.openMusicApp()
            } label: {
                ZStack(alignment:.bottomTrailing) {
                    albumArtImage
                    appIconOverlay
                }
            }
            .buttonStyle(PlainButtonStyle())
            .scaleEffect(musicManager.isPlaying ? 1 : 0.85)
            
            albumArtDarkOverlay
        }
    }

    private var albumArtDarkOverlay: some View {
        Rectangle()
            .aspectRatio(1, contentMode: .fit)
            .foregroundColor(Color.black)
            .opacity(musicManager.isPlaying ? 0 : 0.8)
            .blur(radius: 50)
    }
                

    private var albumArtImage: some View {
        Image(nsImage: musicManager.albumArt)
            .resizable()
            .aspectRatio(1, contentMode: .fit)
            .matchedGeometryEffect(id: "albumArt", in: albumArtNamespace)
            .clipped()
            .clipShape(
                RoundedRectangle(
                    cornerRadius: Defaults[.cornerRadiusScaling]
                        ? MusicPlayerImageSizes.cornerRadiusInset.opened
                        : MusicPlayerImageSizes.cornerRadiusInset.closed)
            )
    }

    @ViewBuilder
    private var appIconOverlay: some View {
        if vm.notchState == .open && !musicManager.usingAppIconForArtwork {
            AppIcon(for: musicManager.bundleIdentifier ?? "com.apple.Music")
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: 30, height: 30)
                .offset(x: 10, y: 10)
                .transition(.scale.combined(with: .opacity))
                .zIndex(2)
        }
    }
}

struct MusicControlsView: View {
    @Environment(\.colorScheme) private var scheme
    @ObservedObject var musicManager = MusicManager.shared
        @EnvironmentObject var vm: BoringViewModel
        @ObservedObject var webcamManager = WebcamManager.shared
    @ObservedObject private var coordinator = BoringViewCoordinator.shared
    @ObservedObject private var shelf = ShelfStateViewModel.shared
    @State private var sliderValue: Double = 0
    @State private var dragging: Bool = false
    @State private var lastDragged: Date = .distantPast
    @State private var showsFloatingOptions = false
    @Default(.musicControlSlots) private var slotConfig
    @Default(.musicControlSlotLimit) private var slotLimit
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var floatingAlbumArtNamespace: Namespace.ID? = nil

    var body: some View {
        Group {
            if let namespace = floatingAlbumArtNamespace {
                floatingPlayer(namespace: namespace)
            } else {
                VStack(alignment: .leading) {
                    songInfoAndSlider
                    slotToolbar
                }
            }
        }
        .buttonStyle(PlainButtonStyle())
    }

    private func floatingPlayer(namespace: Namespace.ID) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 16) {
                floatingArtwork(namespace: namespace)
                GeometryReader { geometry in
                    floatingMetadata(width: geometry.size.width)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                }
                .frame(height: 60)
                // Track swipes stay on the playback area so the slider and calendar keep their own gestures.
                .swipeGesture { direction in
                    handleTrackSwipe(direction)
                }

                floatingPlaybackIndicator(namespace: namespace)
            }

            musicSlider(isFloating: true)
                .padding(.top, 5)

            floatingControls
                .frame(height: 40)
                .padding(.top, 5)
        }
        .padding(.horizontal, 4)
        .padding(.top, 12)
    }

    private func handleTrackSwipe(_ direction: PanDirection) {
        guard Defaults[.enableGestures], vm.notchState == .open else { return }
        switch direction {
        case .left:
            MusicManager.shared.nextTrack()
        case .right:
            MusicManager.shared.previousTrack()
        default:
            break
        }
    }

    @ViewBuilder
    private func floatingPlaybackIndicator(namespace: Namespace.ID) -> some View {
        let type = coordinator.sneakPeek.type
        let isSystemHUD = type == .volume || type == .brightness || type == .backlight || type == .mic
        if coordinator.sneakPeek.show && Defaults[.showOpenNotchHUD] && isSystemHUD {
            OpenNotchHUD(type: $coordinator.sneakPeek.type, value: $coordinator.sneakPeek.value,
                         icon: $coordinator.sneakPeek.icon)
        } else {
            FloatingMusicSpectrum(isPlaying: musicManager.isPlaying, artworkColor: musicManager.avgColor,
                                  sourceBundleIdentifier: musicManager.bundleIdentifier, namespace: namespace, isExpanded: true)
        }
    }

    private func floatingArtwork(namespace: Namespace.ID) -> some View {
        Button {
            musicManager.openMusicApp()
        } label: {
            FloatingMusicArtwork(image: musicManager.albumArt, size: 60,
                                 cornerRadius: Defaults[.cornerRadiusScaling] ? 18 : 9, namespace: namespace,
                                 isPlaying: musicManager.isPlaying)
        }
        .accessibilityLabel("Open music app")
        .background {
            if Defaults[.lightingEffect] {
                Image(nsImage: musicManager.albumArt)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 70, height: 70)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .blur(radius: 18)
                    .opacity(musicManager.isPlaying ? 0.15 : 0)
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
            }
        }
    }

    private func floatingMetadata(width: CGFloat) -> some View {
        let artistColor = Defaults[.playerColorTinting]
            ? Color(nsColor: musicManager.avgColor.blended(withFraction: 0.5, of: scheme == .light ? .black : .white) ?? musicManager.avgColor)
            : .primary.opacity(0.68)
        return VStack(alignment: .leading, spacing: 1) {
            floatingTrackText($musicManager.songTitle, width: width,
                              font: .system(size: 17, weight: .bold, design: .rounded),
                              color: .primary, height: 21)
            if !Defaults[.hideMediaSecondaryText] {
                floatingTrackText($musicManager.artistName, width: width,
                                  font: .system(size: 13.5, weight: .medium, design: .rounded),
                                  color: artistColor, height: 17)
            }
            if Defaults[.enableLyrics] {
                lyricsLine(width: width)
                    .frame(height: 15)
            }
        }
        .opacity(musicManager.isPlaying || !Defaults[.pauseDimming] ? 1 : 0.6)
        .animation(.smooth(duration: 0.28), value: musicManager.isPlaying)
    }

    private func floatingTrackText(_ text: Binding<String>, width: CGFloat, font: Font, color: Color, height: CGFloat) -> some View {
        let label = Text(text.wrappedValue).font(font).foregroundStyle(color).lineLimit(1)
        return ViewThatFits(in: .horizontal) {
            label.fixedSize(horizontal: true, vertical: false)
            if !reduceMotion && Defaults[.scrollLongTitles] {
                MarqueeText(text, font: font, textColor: color, frameWidth: width)
            }
            label.truncationMode(.tail)
        }
        .frame(height: height)
        .accessibilityLabel(Text(text.wrappedValue))
    }

    private var floatingControls: some View {
        let slots = activeSlots.filter { $0 != .none }
        let primary = slots.filter { $0 == .previous || $0 == .playPause || $0 == .next }
        let secondary = slots.filter { !primary.contains($0) }
        let allowsShelf = Defaults[.boringShelf] && (!shelf.isEmpty || coordinator.alwaysShowTabs)
        let allowsCamera = Defaults[.showMirror]

        return ZStack(alignment: .trailing) {
            if showsFloatingOptions {
                floatingControlOptions(secondary, allowsShelf: allowsShelf, allowsCamera: allowsCamera)
                    .padding(.trailing, 36)
                    .frame(maxWidth: .infinity)
                    .transition(.opacity)
            } else {
                floatingButtons(primary, spacing: 26)
                    .frame(maxWidth: .infinity)
                    .transition(.opacity)
            }
            if allowsShelf || allowsCamera || !secondary.isEmpty {
                HoverButton(icon: showsFloatingOptions ? "xmark" : "ellipsis",
                            iconColor: .primary.opacity(0.65), iconSize: 18) {
                    withAnimation(.smooth(duration: 0.22)) {
                        showsFloatingOptions.toggle()
                    }
                }
                .accessibilityLabel(showsFloatingOptions ? "Back to playback controls" : "More controls")
            }
        }
    }

    private func floatingControlOptions(_ slots: [MusicControlButton], allowsShelf: Bool, allowsCamera: Bool) -> some View {
        HStack(spacing: 4) {
            floatingButtons(slots, spacing: 4, isSecondary: true)
            if allowsShelf {
                HoverButton(icon: "tray", iconColor: .primary.opacity(0.7), iconSize: 18) {
                    withAnimation(.smooth) {
                        coordinator.currentView = .shelf
                    }
                }
                .accessibilityLabel("Shelf")
            }
            if allowsCamera {
                HoverButton(icon: "web.camera", iconColor: .primary.opacity(0.7), iconSize: 18) {
                    showsFloatingOptions = false
                    vm.toggleCameraPreview()
                }
                .accessibilityLabel("Camera")
            }
        }
    }

    private func floatingButtons(_ slots: [MusicControlButton], spacing: CGFloat, isSecondary: Bool = false) -> some View {
        HStack(spacing: spacing) {
            ForEach(Array(slots.enumerated()), id: \.offset) { _, slot in
                slotView(for: slot, iconSize: floatingIconSize(for: slot, isSecondary: isSecondary))
                    .scaleEffect(isSecondary && slot != .volume ? 0.85 : 1)
                    .opacity(isSecondary ? 0.68 : 1)
                    .accessibilityLabel(slot == .playPause ? (musicManager.isPlaying ? "Pause" : "Play") : slot.label)
            }
        }
    }

    /// Chunky glyph sizes for the floating island: a large solid play/pause, smaller transport keys.
    private func floatingIconSize(for slot: MusicControlButton, isSecondary: Bool) -> CGFloat? {
        if isSecondary { return slot == .volume ? nil : 18 }
        return slot == .playPause ? 30 : 22
    }

    private var songInfoAndSlider: some View {
        GeometryReader { geo in
            VStack(alignment: .leading, spacing: 4) {
                songInfo(width: geo.size.width)
                musicSlider()
            }
        }
        .padding(.top, 10)
        .padding(.leading, 5)
    }

    private func songInfo(width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            MarqueeText(
                $musicManager.songTitle, font: .headline, nsFont: .headline, textColor: .white,
                frameWidth: width)
            MarqueeText(
                $musicManager.artistName,
                font: .headline,
                nsFont: .headline,
                textColor: Defaults[.playerColorTinting]
                    ? Color(nsColor: musicManager.avgColor)
                        .ensureMinimumBrightness(factor: 0.6) : .gray,
                frameWidth: width
            )
            .fontWeight(.medium)
            if Defaults[.enableLyrics] {
                lyricsLine(width: width)
            }
        }
    }

    private func lyricsLine(width: CGFloat) -> some View {
        TimelineView(.animation(minimumInterval: 0.25)) { timeline in
            let currentElapsed: Double = {
                guard musicManager.isPlaying else { return musicManager.elapsedTime }
                let delta = timeline.date.timeIntervalSince(musicManager.timestampDate)
                let progressed = musicManager.elapsedTime + (delta * musicManager.playbackRate)
                return min(max(progressed, 0), musicManager.songDuration)
            }()
            let line: String = {
                if musicManager.isFetchingLyrics { return "Loading lyrics…" }
                if !musicManager.syncedLyrics.isEmpty {
                    return musicManager.lyricLine(at: currentElapsed)
                }
                let trimmed = musicManager.currentLyrics.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? "No lyrics found" : trimmed.replacingOccurrences(of: "\n", with: " ")
            }()
            let isPersian = line.unicodeScalars.contains { scalar in
                let v = scalar.value
                return v >= 0x0600 && v <= 0x06FF
            }
            MarqueeText(
                .constant(line),
                font: .subheadline,
                nsFont: .subheadline,
                textColor: musicManager.isFetchingLyrics ? .gray.opacity(0.7) : .gray,
                frameWidth: width
            )
            .font(isPersian ? .custom("Vazirmatn-Regular", size: NSFont.preferredFont(forTextStyle: .subheadline).pointSize) : .subheadline)
            .lineLimit(1)
            .opacity(musicManager.isPlaying ? 1 : 0)
            .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }

    private func musicSlider(isFloating: Bool = false) -> some View {
        TimelineView(.animation(minimumInterval: musicManager.playbackRate > 0 ? 0.1 : nil)) { timeline in
            MusicSliderView(
                sliderValue: $sliderValue,
                duration: $musicManager.songDuration,
                lastDragged: $lastDragged,
                color: musicManager.avgColor,
                dragging: $dragging,
                currentDate: timeline.date,
                timestampDate: musicManager.timestampDate,
                elapsedTime: musicManager.elapsedTime,
                playbackRate: musicManager.playbackRate,
                isPlaying: musicManager.isPlaying,
                isFloating: isFloating
            ) { newValue in
                MusicManager.shared.seek(to: newValue)
            }
            .padding(.top, isFloating ? 0 : 5)
            .frame(height: isFloating ? 20 : 36)
        }
    }

    private var slotToolbar: some View {
        let slots = activeSlots
        return HStack(spacing: 6) {
            ForEach(Array(slots.enumerated()), id: \.offset) { index, slot in
                slotView(for: slot)
                    .frame(alignment: .center)
            }
        }
        .frame(maxWidth: .infinity, alignment: .center)
    }

    private var activeSlots: [MusicControlButton] {
        let sanitizedLimit = min(
            max(slotLimit, MusicControlButton.minSlotCount),
            MusicControlButton.maxSlotCount
        )
        let padded = slotConfig.padded(to: sanitizedLimit, filler: .none)
        let result = Array(padded.prefix(sanitizedLimit))
        // If calendar and camera are both visible alongside music, hide the edge slots
        let shouldHideEdges = Defaults[.showCalendar] && Defaults[.showMirror] && webcamManager.cameraAvailable && vm.isCameraExpanded
        if shouldHideEdges && result.count >= 5 {
            return Array(result.dropFirst().dropLast())
        }

        return result
    }

    @ViewBuilder
    private func slotView(for slot: MusicControlButton, iconSize: CGFloat? = nil) -> some View {
        switch slot {
        case .shuffle:
            HoverButton(icon: "shuffle", iconColor: musicManager.isShuffled ? .red : .primary, scale: .medium, iconSize: iconSize) {
                MusicManager.shared.toggleShuffle()
            }
        case .previous:
            HoverButton(icon: "backward.fill", scale: .medium, iconSize: iconSize) {
                MusicManager.shared.previousTrack()
            }
        case .playPause:
            HoverButton(icon: musicManager.isPlaying ? "pause.fill" : "play.fill", scale: .large, iconSize: iconSize) {
                MusicManager.shared.togglePlay()
            }
        case .next:
            HoverButton(icon: "forward.fill", scale: .medium, iconSize: iconSize) {
                MusicManager.shared.nextTrack()
            }
        case .repeatMode:
            HoverButton(icon: repeatIcon, iconColor: repeatIconColor, scale: .medium, iconSize: iconSize) {
                MusicManager.shared.toggleRepeat()
            }
        case .volume:
            VolumeControlView()
        case .favorite:
            FavoriteControlButton(iconSize: iconSize)
        case .goBackward:
            HoverButton(icon: "gobackward.15", scale: .medium, iconSize: iconSize) {
                MusicManager.shared.skip(seconds: -15)
            }
        case .goForward:
            HoverButton(icon: "goforward.15", scale: .medium, iconSize: iconSize) {
                MusicManager.shared.skip(seconds: 15)
            }
        case .none:
            Color.clear.frame(height: 1)
        }
    }

    private var repeatIcon: String {
        switch musicManager.repeatMode {
        case .off:
            return "repeat"
        case .all:
            return "repeat"
        case .one:
            return "repeat.1"
        }
    }

    private var repeatIconColor: Color {
        switch musicManager.repeatMode {
        case .off:
            return .primary
        case .all, .one:
            return .red
        }
    }
}

struct FavoriteControlButton: View {
    @ObservedObject var musicManager = MusicManager.shared
    var iconSize: CGFloat? = nil

    var body: some View {
        HoverButton(icon: iconName, iconColor: iconColor, scale: .medium, iconSize: iconSize) {
            MusicManager.shared.toggleFavoriteTrack()
        }
        .disabled(!musicManager.canFavoriteTrack)
        .opacity(musicManager.canFavoriteTrack ? 1 : 0.35)
    }

    private var iconName: String {
        musicManager.isFavoriteTrack ? "heart.fill" : "heart"
    }

    private var iconColor: Color {
        musicManager.isFavoriteTrack ? .red : .primary
    }
}

private extension Array where Element == MusicControlButton {
    func padded(to length: Int, filler: MusicControlButton) -> [MusicControlButton] {
        if count >= length { return self }
        return self + Array(repeating: filler, count: length - count)
    }
}

// MARK: - Volume Control View

struct VolumeControlView: View {
    @ObservedObject var musicManager = MusicManager.shared
    @State private var volumeSliderValue: Double = 0.5
    @State private var dragging: Bool = false
    @State private var showVolumeSlider: Bool = false
    @State private var lastVolumeUpdateTime: Date = Date.distantPast
    private let volumeUpdateThrottle: TimeInterval = 0.1
    
    var body: some View {
        HStack(spacing: 4) {
            Button(action: {
                if musicManager.volumeControlSupported {
                    withAnimation(.easeInOut(duration: 0.12)) {
                        showVolumeSlider.toggle()
                    }
                }
            }) {
                Image(systemName: volumeIcon)
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .foregroundColor(musicManager.volumeControlSupported ? .primary : .gray)
            }
            .buttonStyle(PlainButtonStyle())
            .disabled(!musicManager.volumeControlSupported)
            .frame(width: 24)

            if showVolumeSlider && musicManager.volumeControlSupported {
                CustomSlider(
                    value: $volumeSliderValue,
                    range: 0.0...1.0,
                    color: .white,
                    dragging: $dragging,
                    lastDragged: .constant(Date.distantPast),
                    onValueChange: { newValue in
                        MusicManager.shared.setVolume(to: newValue)
                    },
                    onDragChange: { newValue in
                        let now = Date()
                        if now.timeIntervalSince(lastVolumeUpdateTime) > volumeUpdateThrottle {
                            MusicManager.shared.setVolume(to: newValue)
                            lastVolumeUpdateTime = now
                        }
                    }
                )
                .frame(width: 48, height: 8)
                .transition(.scale.combined(with: .opacity))
            }
        }
        .clipped()
        .onReceive(musicManager.$volume) { volume in
            if !dragging {
                volumeSliderValue = volume
            }
        }
        .onReceive(musicManager.$volumeControlSupported) { supported in
            if !supported {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showVolumeSlider = false
                }
            }
        }
        .onChange(of: showVolumeSlider) { _, isShowing in
            if isShowing {
                // Sync volume from app when slider appears
                Task {
                    await MusicManager.shared.syncVolumeFromActiveApp()
                }
            }
        }
        .onDisappear {
            // volumeUpdateTask?.cancel() // No longer needed
        }
    }
    
    
    private var volumeIcon: String {
        if !musicManager.volumeControlSupported {
            return "speaker.slash"
        } else if volumeSliderValue == 0 {
            return "speaker.slash.fill"
        } else if volumeSliderValue < 0.33 {
            return "speaker.1.fill"
        } else if volumeSliderValue < 0.66 {
            return "speaker.2.fill"
        } else {
            return "speaker.3.fill"
        }
    }
}

// MARK: - Main View

struct NotchHomeView: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject var webcamManager = WebcamManager.shared
    @ObservedObject var batteryModel = BatteryStatusViewModel.shared
    @ObservedObject var coordinator = BoringViewCoordinator.shared
    let albumArtNamespace: Namespace.ID

    var body: some View {
        Group {
            if !coordinator.firstLaunch {
                mainContent
            }
        }
        // simplified: use a straightforward opacity transition
        .transition(vm.isFloatingIsland ? .identity : .opacity)
    }

    private var shouldShowCamera: Bool {
        Defaults[.showMirror] && webcamManager.cameraAvailable && vm.isCameraExpanded
    }

    private var mainContent: some View {
        HStack(alignment: .top, spacing: (shouldShowCamera && Defaults[.showCalendar]) ? 10 : 15) {
            MusicPlayerView(albumArtNamespace: albumArtNamespace)

            if Defaults[.showCalendar] {
                CalendarView()
                    .frame(width: shouldShowCamera ? 170 : 215)
                    .onHover { isHovering in
                        vm.isHoveringCalendar = isHovering
                    }
                    .environmentObject(vm)
                    .transition(.opacity)
            }

            if shouldShowCamera {
                CameraPreviewView(webcamManager: webcamManager)
                    .scaledToFit()
                    .opacity(vm.notchState == .closed ? 0 : 1)
                    .blur(radius: vm.notchState == .closed ? 20 : 0)
                    .animation(.interactiveSpring(response: 0.32, dampingFraction: 0.76, blendDuration: 0), value: shouldShowCamera)
            }
        }
        .transition(vm.isFloatingIsland ? .identity :
            .asymmetric(insertion: .opacity.combined(with: .move(edge: .top)), removal: .opacity))
        .blur(radius: !vm.isFloatingIsland && vm.notchState == .closed ? 30 : 0)
    }
}

struct MusicSliderView: View {
    @Environment(\.colorScheme) private var scheme
    @Binding var sliderValue: Double
    @Binding var duration: Double
    @Binding var lastDragged: Date
    var color: NSColor
    @Binding var dragging: Bool
    let currentDate: Date
    let timestampDate: Date
    let elapsedTime: Double
    let playbackRate: Double
    let isPlaying: Bool
    var isFloating = false
    var onValueChange: (Double) -> Void


    var body: some View {
        Group {
            if isFloating {
                floatingPlaybackProgress
            } else {
                VStack {
                    playbackTrack
                    HStack {
                        Text(timeString(from: sliderValue))
                        Spacer()
                        Text(timeString(from: duration))
                    }
                    .fontWeight(.medium)
                    .foregroundColor(
                        Defaults[.playerColorTinting]
                            ? Color(nsColor: color).ensureMinimumBrightness(factor: 0.6) : .gray
                    )
                    .font(.caption)
                }
            }
        }
        .onChange(of: currentDate) {
           guard !dragging, timestampDate.timeIntervalSince(lastDragged) > -1 else { return }
            sliderValue = MusicManager.shared.estimatedPlaybackPosition(at: currentDate)
        }
    }

    private var floatingPlaybackProgress: some View {
        HStack(spacing: 8) {
            Text(timeString(from: sliderValue))
                .frame(minWidth: 30, alignment: .leading)
            playbackTrack
            if Defaults[.showTotalDuration] {
                Text(timeString(from: duration))
                    .frame(minWidth: 36, alignment: .trailing)
            } else {
                Text("−\(timeString(from: max(0, duration - sliderValue)))")
                    .frame(minWidth: 36, alignment: .trailing)
            }
        }
        .font(.system(size: 12.5, weight: .semibold, design: .rounded).monospacedDigit())
        .foregroundStyle(
            Defaults[.playerColorTinting]
                ? Color(nsColor: color.blended(withFraction: 0.45, of: scheme == .light ? .black : .white) ?? color) : .primary.opacity(0.65)
        )
    }

    private var playbackTrack: some View {
        CustomSlider(
            value: $sliderValue,
            range: 0...duration,
            color: Defaults[.sliderColor] == SliderColorEnum.albumArt
                ? Color(nsColor: color).ensureMinimumBrightness(factor: 0.8)
                : Defaults[.sliderColor] == SliderColorEnum.accent ? .effectiveAccent : (isFloating && scheme == .light ? .blue : .white),
            dragging: $dragging,
            lastDragged: $lastDragged,
            onValueChange: onValueChange,
            compactTrack: isFloating
        )
        .frame(height: 12, alignment: .center)
    }

    func timeString(from seconds: Double) -> String {
        let totalMinutes = Int(seconds) / 60
        let remainingSeconds = Int(seconds) % 60
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60

        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, remainingSeconds)
        } else {
            return String(format: "%d:%02d", minutes, remainingSeconds)
        }
    }
}

struct CustomSlider: View {
    @Binding var value: Double
    var range: ClosedRange<Double>
    var color: Color = .white
    @Binding var dragging: Bool
    @Binding var lastDragged: Date
    var onValueChange: ((Double) -> Void)?
    var onDragChange: ((Double) -> Void)?
    var compactTrack = false

    /// The floating island track fades in from the left; other tracks keep the flat fill.
    private var filledTrackStyle: AnyShapeStyle {
        if compactTrack && Defaults[.floatingProgressGradient] {
            return AnyShapeStyle(
                LinearGradient(
                    colors: [color.opacity(0.45), color],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            )
        }
        return AnyShapeStyle(color)
    }

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let height: CGFloat = compactTrack ? (dragging ? 8 : 6) : (dragging ? 9 : 5)
            let rangeSpan = range.upperBound - range.lowerBound

            let progress = rangeSpan == .zero ? 0 : (value - range.lowerBound) / rangeSpan
            let filledTrackWidth = min(max(progress, 0), 1) * width

            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(compactTrack ? Color.primary.opacity(0.13) : .gray.opacity(0.3))
                    .frame(height: height)

                Rectangle()
                    .fill(filledTrackStyle)
                    .frame(width: filledTrackWidth, height: height)
                    .conditionalModifier(compactTrack) { $0.clipShape(Capsule()) }
            }
            .cornerRadius(height / 2)
            .overlay(alignment: .leading) {
                if compactTrack && rangeSpan > 0 {
                    Capsule()
                        .fill(.white)
                        .frame(width: 19, height: 15)
                        .shadow(color: .black.opacity(0.18), radius: 3, y: 1)
                        .offset(x: max(0, min(width - 19, filledTrackWidth - 9.5)))
                        .allowsHitTesting(false)
                }
            }
            .frame(height: 12)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        withAnimation {
                            dragging = true
                        }
                        let newValue = range.lowerBound + Double(gesture.location.x / width) * rangeSpan
                        value = min(max(newValue, range.lowerBound), range.upperBound)
                        onDragChange?(value)
                    }
                    .onEnded { _ in
                        onValueChange?(value)
                        dragging = false
                        lastDragged = Date()
                    }
            )
            .animation(.spring(response: 0.35, dampingFraction: 0.7), value: dragging)
        }
    }
}
