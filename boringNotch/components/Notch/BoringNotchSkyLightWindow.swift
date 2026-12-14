//
//  BoringNotchSkyLightWindow.swift
//  boringNotch
//
//  Created by Alexander on 2025-10-20.
//

import Cocoa
import SkyLightWindow
import Defaults
import Combine

extension SkyLightOperator {
    func undelegateWindow(_ window: NSWindow) {
        typealias F_SLSRemoveWindowsFromSpaces = @convention(c) (Int32, CFArray, CFArray) -> Int32
        
        let handler = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/SkyLight", RTLD_NOW)
        guard let SLSRemoveWindowsFromSpaces = unsafeBitCast(
            dlsym(handler, "SLSRemoveWindowsFromSpaces"),
            to: F_SLSRemoveWindowsFromSpaces?.self
        ) else {
            return
        }
        
        // Remove the window from the SkyLight space
        _ = SLSRemoveWindowsFromSpaces(
            connection,
            [window.windowNumber] as CFArray,
            [space] as CFArray
        )
    }
}

class BoringNotchSkyLightWindow: NSPanel {
    private var isSkyLightEnabled: Bool = false
    private var passThroughTimer: Timer?
    private var hitRegionCancellable: AnyCancellable?
    private var forceInteractiveCancellable: AnyCancellable?
    private var dragMonitors: [Any] = []
    private var isDragging = false
    private var registeredRects: [CGRect] = []
    private var forceInteractive = false

    override init(
        contentRect: NSRect,
        styleMask: NSWindow.StyleMask,
        backing: NSWindow.BackingStoreType,
        defer flag: Bool
    ) {
        super.init(
            contentRect: contentRect,
            styleMask: styleMask,
            backing: backing,
            defer: flag
        )

        configureWindow()
        setupObservers()
        setupPassThrough()
    }

    // MARK: - Click-through

    /// The window is fully transparent but covers the whole 640×210 area, so without this every
    /// click in that area would be swallowed. Only the registered rects (main pill, secondary
    /// capsule, expanded panel) keep receiving mouse events; the gaps stay click-through.
    private func setupPassThrough() {
        hitRegionCancellable = IslandHitRegions.shared.$rects
            .receive(on: RunLoop.main)
            .sink { [weak self] rects in
                self?.registeredRects = rects
                self?.updateMouseTransparency()
            }
        forceInteractiveCancellable = IslandHitRegions.shared.$forceInteractive
            .receive(on: RunLoop.main)
            .sink { [weak self] value in
                self?.forceInteractive = value
                self?.updateMouseTransparency()
            }
        // Polling avoids depending on event monitors and works while the app is not frontmost.
        passThroughTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateMouseTransparency() }
        }

        // A drag session must still be able to reach the shelf drop target, so pass-through is
        // suspended for the whole duration of a mouse drag.
        let handler: (NSEvent) -> Void = { [weak self] event in
            switch event.type {
            case .leftMouseDown: self?.isDragging = true
            case .leftMouseUp: self?.isDragging = false
            default: break
            }
        }
        if let monitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp], handler: handler
        ) {
            dragMonitors.append(monitor)
        }
        let localMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp],
            handler: { event in
                handler(event)
                return event
            }
        )
        if let localMonitor { dragMonitors.append(localMonitor) }
    }

    @MainActor
    private func updateMouseTransparency() {
        if BoringViewCoordinator.shared.lockIndicator != nil {
            if !ignoresMouseEvents { ignoresMouseEvents = true }
            return
        }
        // Never make the island unclickable: with no registered rect we keep the old behaviour.
        guard !registeredRects.isEmpty else {
            if ignoresMouseEvents { ignoresMouseEvents = false }
            return
        }
        guard !forceInteractive, !isDragging else {
            if ignoresMouseEvents { ignoresMouseEvents = false }
            return
        }

        let mouse = NSEvent.mouseLocation
        guard frame.contains(mouse) else {
            if !ignoresMouseEvents { ignoresMouseEvents = true }
            return
        }

        // The probes report screen-space rects, so no coordinate conversion is needed here.
        let inside = registeredRects.contains { $0.contains(mouse) }
        let shouldIgnore = !inside
        if ignoresMouseEvents != shouldIgnore { ignoresMouseEvents = shouldIgnore }
    }
    
    private func configureWindow() {
        isFloatingPanel = true
        isOpaque = false
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        backgroundColor = .clear
        isMovable = false
        level = .mainMenu + 3
        hasShadow = false
        isReleasedWhenClosed = false
        
        // Force dark appearance regardless of system setting
        appearance = NSAppearance(named: .darkAqua)
        
        collectionBehavior = [
            .fullScreenAuxiliary,
            .stationary,
            .canJoinAllSpaces,
            .ignoresCycle,
        ]
        
        // Apply initial sharing type setting
        updateSharingType()
    }
    
    private func setupObservers() {
        // Listen for changes to the hideFromScreenRecording setting
        Defaults.publisher(.hideFromScreenRecording)
            .sink { [weak self] _ in
                self?.updateSharingType()
            }
            .store(in: &observers)
    }
    
    private func updateSharingType() {
        if Defaults[.hideFromScreenRecording] {
            sharingType = .none
        } else {
            sharingType = .readWrite
        }
    }
    
    func enableSkyLight() {
        if !isSkyLightEnabled {
            SkyLightOperator.shared.delegateWindow(self)
            isSkyLightEnabled = true
        }
    }
    
    func disableSkyLight() {
        if isSkyLightEnabled {
            SkyLightOperator.shared.undelegateWindow(self)
            isSkyLightEnabled = false
        }
    }
    
    private var observers: Set<AnyCancellable> = []
    
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
