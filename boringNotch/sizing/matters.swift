//
//  sizeMatters.swift
//  boringNotch
//
//  Created by Harsh Vardhan  Goswami  on 05/08/24.
//

import Defaults
import Foundation
import SwiftUI

let downloadSneakSize: CGSize = .init(width: 65, height: 1)
let batterySneakSize: CGSize = .init(width: 160, height: 1)

let shadowPadding: CGFloat = 20
let openNotchSize: CGSize = .init(width: 640, height: 190)
let windowSize: CGSize = .init(width: openNotchSize.width, height: openNotchSize.height + shadowPadding)
let cornerRadiusInsets: (opened: (top: CGFloat, bottom: CGFloat), closed: (top: CGFloat, bottom: CGFloat)) = (opened: (top: 19, bottom: 24), closed: (top: 6, bottom: 14))

// A real hardware notch keeps the original panel and screen-edge alignment.
@MainActor func usesFloatingIsland(on screen: NSScreen?) -> Bool {
    guard let screen else { return false }
    return screen.safeAreaInsets.top <= 0
}

@MainActor func notchPanelTop(on screen: NSScreen) -> CGFloat {
    guard usesFloatingIsland(on: screen) else { return screen.frame.maxY }

    let baseSize = getClosedNotchSize(screenUUID: screen.displayUUID)
    let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
    let isBuiltIn = displayID.map { CGDisplayIsBuiltin($0.uint32Value) != 0 } ?? false
    let idleSize = IslandMotionGeometry.closedSize(
        baseSize,
        isIdle: true,
        referenceDisplayWidth: isBuiltIn ? screen.frame.width : nil
    )
    let compactHeight = IslandMotionGeometry.compactActivitySize(relativeTo: idleSize).height
    // Keep the floating pill close to the top edge. WindowServer rounds the panel origin up to
    // the next point, so a strict third still leaves noticeably more than a third of the visible
    // pill height above it; a quarter gives the lighter top inset requested on this display.
    return screen.frame.maxY - compactHeight / 4
}

// Closed pill length: 120% of the previous 125 pt. The slider range is scaled by the same factor so
// the setting keeps its old proportions (previously 100...158).
let floatingMusicPillWidth: CGFloat = 150
let floatingIslandWidthRange: ClosedRange<CGFloat> = 120...190
let floatingIslandHeightRange: ClosedRange<CGFloat> = 36...52

enum MusicPlayerImageSizes {
    static let cornerRadiusInset: (opened: CGFloat, closed: CGFloat) = (opened: 17.0, closed: 6.0)
    static let size = (opened: CGSize(width: 90, height: 90), closed: CGSize(width: 20, height: 20))
}

@MainActor func getScreenFrame(_ screenUUID: String? = nil) -> CGRect? {
    var selectedScreen = NSScreen.main

    if let uuid = screenUUID {
        selectedScreen = NSScreen.screen(withUUID: uuid)
    }
    
    if let screen = selectedScreen {
        return screen.frame
    }
    
    return nil
}

@MainActor func getClosedNotchSize(screenUUID: String? = nil) -> CGSize {
    // Default notch size, to avoid using optionals
    var notchHeight: CGFloat = Defaults[.nonNotchHeight]
    var notchWidth: CGFloat = 185

    var selectedScreen = NSScreen.main

    if let uuid = screenUUID {
        selectedScreen = NSScreen.screen(withUUID: uuid)
    }

    // Check if the screen is available
    if let screen = selectedScreen {
        // Calculate and set the exact width of the notch
        if let topLeftNotchpadding: CGFloat = screen.auxiliaryTopLeftArea?.width,
           let topRightNotchpadding: CGFloat = screen.auxiliaryTopRightArea?.width
        {
            notchWidth = screen.frame.width - topLeftNotchpadding - topRightNotchpadding + 4
        }

        // Check if the Mac has a notch
        if screen.safeAreaInsets.top > 0 {
            // This is a display WITH a notch - use notch height settings
            notchHeight = Defaults[.notchHeight]
            if Defaults[.notchHeightMode] == .matchRealNotchSize {
                notchHeight = screen.safeAreaInsets.top
            } else if Defaults[.notchHeightMode] == .matchMenuBar {
                notchHeight = screen.frame.maxY - screen.visibleFrame.maxY
            }
        } else {
            // This is a display WITHOUT a notch - use non-notch height settings
            notchWidth = min(max(Defaults[.floatingIslandWidth], floatingIslandWidthRange.lowerBound),
                             floatingIslandWidthRange.upperBound)
            notchHeight = Defaults[.nonNotchHeight]
            if Defaults[.nonNotchHeightMode] == .matchMenuBar {
                notchHeight = screen.frame.maxY - screen.visibleFrame.maxY
            } else {
                notchHeight = min(notchHeight, floatingIslandHeightRange.upperBound)
            }
            notchHeight = max(floatingIslandHeightRange.lowerBound, notchHeight)
        }
    }

    return .init(width: notchWidth, height: notchHeight)
}
