import AppKit
import SwiftUI

struct APIAppsWidget: View {
    private static let size = NSSize(width: 150, height: 300)

    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(AppAppearanceMode.storageKey) private var appearanceMode = AppAppearanceMode.system.rawValue
    let store: LaunchpadStore
    let onClose: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 20)
        APIAppsView(store: store, isWidget: true)
            .frame(width: Self.size.width, height: Self.size.height)
            .background {
                APIAppsBackdrop(material: .hudWindow)
                    .overlay(MacAppearance(scheme: colorScheme).canvas.opacity(0.48))
                    .allowsHitTesting(false)
            }
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(.primary.opacity(0.12), lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .contentShape(shape)
            .contextMenu {
                Button("API 앱 상태창 닫기", action: onClose)
            }
            .preferredColorScheme(AppAppearanceMode(rawValue: appearanceMode)?.colorScheme)
    }

    static func makePanel(near screen: NSScreen?) -> NSPanel {
        let screen = screen ?? NSScreen.main
        let visibleFrame = screen?.visibleFrame ?? .zero
        let origin = NSPoint(x: max(visibleFrame.minX, visibleFrame.maxX - size.width - 20),
                             y: max(visibleFrame.minY, visibleFrame.maxY - size.height - 20))
        let panel = APIAppsWidgetPanel(contentRect: NSRect(origin: origin, size: size),
                                      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
                                      defer: false)
        panel.title = "LinkDeck API 앱 상태창"
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovable = true
        panel.collectionBehavior = [.stationary, .canJoinAllSpaces]
        panel.level = .normal
        panel.hidesOnDeactivate = false
        panel.isExcludedFromWindowsMenu = true
        let frameName = "LinkDeck API Apps Widget"
        _ = panel.setFrameUsingName(frameName, force: true)
        _ = panel.setFrameAutosaveName(frameName)
        return panel
    }
}

private final class APIAppsWidgetPanel: NSPanel {
    override func sendEvent(_ event: NSEvent) {
        // The status rows have no primary-click actions. Drag from anywhere,
        // including over the scrolling list, while keeping scrolling and context clicks.
        if event.type == .leftMouseDown, !event.modifierFlags.contains(.control) {
            performDrag(with: event)
        } else {
            super.sendEvent(event)
        }
    }
}
