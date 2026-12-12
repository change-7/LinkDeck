import AppKit
import XCTest
@testable import ChatGPTMicroLaunchpad

@MainActor
final class MainWindowPositionTests: XCTestCase {
    private let primary = NSRect(x: 0, y: 0, width: 1440, height: 880)
    private let secondary = NSRect(x: -1200, y: 0, width: 1200, height: 900)
    private let size = NSSize(width: 360, height: 300)

    func testRestoresPositionOnSecondaryDisplay() {
        let frame = AppDelegate.restoredMainWindowFrame(
            size: size, topLeft: NSPoint(x: -800, y: 790), defaultScreen: primary, screens: [primary, secondary]
        )
        XCTAssertEqual(frame, NSRect(x: -800, y: 490, width: 360, height: 300))
    }

    func testClampsPositionToVisibleArea() {
        let frame = AppDelegate.restoredMainWindowFrame(
            size: size, topLeft: NSPoint(x: 1300, y: 930), defaultScreen: primary, screens: [primary]
        )
        XCTAssertEqual(frame, NSRect(x: 1080, y: 580, width: 360, height: 300))
    }

    func testCentersWindowWhenSavedDisplayIsDisconnected() {
        let frame = AppDelegate.restoredMainWindowFrame(
            size: size, topLeft: NSPoint(x: -800, y: 790), defaultScreen: primary, screens: [primary]
        )
        XCTAssertEqual(frame, NSRect(x: 540, y: 290, width: 360, height: 300))
    }

    func testAPIPositionFollowsTheSameDisplayWhenDisplaysAreRearranged() {
        let placement = APIAppsWindowPosition(windowFrame: NSRect(x: -1110, y: 545, width: 360, height: 300),
                                              displayID: 42, visibleFrame: secondary)
        let relocated = NSRect(x: 1440, y: 120, width: 1200, height: 900)
        let frame = placement.restoredFrame(size: size, defaultScreen: primary,
                                            displays: [(id: 7, visibleFrame: primary), (id: 42, visibleFrame: relocated)])
        XCTAssertEqual(frame, NSRect(x: 1530, y: 665, width: 360, height: 300))
    }

    func testAPIModeReturnsToItsLastPositionAfterPhoneModeMoves() throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.main?.visibleFrame else { throw XCTSkip("Requires a macOS display") }
        let window = NSWindow(contentRect: NSRect(x: screen.minX + 30, y: screen.minY + 30, width: 1100, height: 640),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = MainWindowModeSize.WindowView()
        window.contentView?.addSubview(view)
        view.applySize()

        view.compact = true
        view.translucent = true
        view.applySize()
        let apiPosition = NSPoint(x: screen.minX + 55, y: screen.maxY - 40)
        window.setFrameTopLeftPoint(apiPosition)
        view.placement.captureAPIAppsPosition()

        view.compact = false
        view.translucent = false
        view.applySize()
        window.setFrameTopLeftPoint(NSPoint(x: screen.minX + 140, y: screen.maxY - 65))

        view.compact = true
        view.translucent = true
        view.applySize()
        XCTAssertEqual(NSPoint(x: window.frame.minX, y: window.frame.maxY), apiPosition)
    }

    func testAPIModeReturnsToItsMonitorAfterEarlyWindowMoveDuringModeSwitch() throws {
        _ = NSApplication.shared
        let screens = NSScreen.screens
        guard screens.count >= 2 else { throw XCTSkip("Requires two macOS displays") }
        let phone = screens[0].visibleFrame
        let api = screens[1].visibleFrame
        let window = NSWindow(contentRect: NSRect(x: phone.minX + 30, y: phone.minY + 30, width: 1100, height: 640),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = MainWindowModeSize.WindowView()
        window.contentView?.addSubview(view)
        view.applySize()

        view.compact = true
        view.translucent = true
        view.applySize()
        let saved = NSPoint(x: api.minX + 55, y: api.maxY - 40)
        window.setFrameTopLeftPoint(saved)
        view.placement.captureAPIAppsPosition()

        view.compact = false
        view.translucent = false
        // SwiftUI can move the old compact window before the deferred AppKit resize.
        window.setFrameTopLeftPoint(NSPoint(x: phone.minX + 30, y: phone.maxY - 45))
        view.applySize()

        view.compact = true
        view.translucent = true
        view.applySize()
        XCTAssertEqual(NSPoint(x: window.frame.minX, y: window.frame.maxY), saved)
        XCTAssertTrue(api.contains(NSPoint(x: window.frame.midX, y: window.frame.midY)))
    }
}
