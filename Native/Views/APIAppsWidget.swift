import AppKit
import SwiftUI

struct APIAppsWidget: View {
    private static let size = NSSize(width: 150, height: 300)

    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("macDarkModeEnabled") private var macDarkModeEnabled = true
    let store: LaunchpadStore
    let tunnel: ChatGPTTunnelController
    @State private var apps: [RegisteredAppAPI] = []
    @State private var lastDiscovery = Date.distantPast
    @State private var statuses: [String: AppAPIMCPBridge.ConnectionStatus] = [:]
    let onClose: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 20)
        widgetContent
            .frame(width: Self.size.width, height: Self.size.height)
            .task { await monitorApps() }
            .onChange(of: store.pages) { lastDiscovery = .distantPast }
            .onChange(of: store.smartphonePages) { lastDiscovery = .distantPast }
            .onReceive(NotificationCenter.default.publisher(for: RegisteredAppAPI.registrationDidChange)) { _ in
                lastDiscovery = .distantPast
            }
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
            .preferredColorScheme(macDarkModeEnabled ? .dark : .light)
    }

    private var widgetContent: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(apps) { app in
                    let status = statuses[app.id]
                    let approved = app.approved
                    HStack(spacing: 8) {
                        Text(app.manifest.name)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        APIActivityIndicator(status: status ?? .approvalRequired, approved: approved,
                                             unavailableColor: .orange)
                    }
                    .frame(height: 27)
                    .help(app.manifest.name)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(app.manifest.name)
                    .accessibilityValue(approved ? status?.rawValue ?? "상태 확인 중" : "연결 허용 필요")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
        }
        .scrollIndicators(.hidden)
    }

    private func monitorApps() async {
        while !Task.isCancelled {
            if Date().timeIntervalSince(lastDiscovery) >= 30 {
                let buttons = LinkDeckMCPHandler.buttons(macPages: store.pages, phonePages: store.smartphonePages)
                apps = RegisteredAppAPI.discover(buttons: buttons)
                    .sorted { $0.manifest.name.localizedStandardCompare($1.manifest.name) == .orderedAscending }
                lastDiscovery = Date()
            }
            var refreshed: [String: AppAPIMCPBridge.ConnectionStatus] = [:]
            for app in apps {
                refreshed[app.id] = await tunnel.appAPIs.connectionStatus(for: app)
            }
            statuses = refreshed
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
        }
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

private struct APIActivityIndicator: View {
    let status: AppAPIMCPBridge.ConnectionStatus
    let approved: Bool
    var unavailableColor: Color = .gray
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dimmed = false

    private var working: Bool { approved && status == .working }
    private var color: Color {
        guard approved else { return unavailableColor }
        switch status {
        case .working: return .orange
        case .idle, .connected: return Color(red: 39 / 255, green: 207 / 255, blue: 92 / 255)
        case .approvalRequired, .failed: return unavailableColor
        }
    }

    var body: some View {
        Circle().fill(color).frame(width: 8, height: 8)
            .opacity(working && !reduceMotion && dimmed ? 0.25 : 1)
            .task(id: working && !reduceMotion) {
                dimmed = false
                guard working && !reduceMotion else { return }
                while !Task.isCancelled {
                    withAnimation(.easeInOut(duration: 0.55)) { dimmed.toggle() }
                    do { try await Task.sleep(for: .milliseconds(550)) } catch { return }
                }
            }
    }
}

struct APIAppsBackdrop: NSViewRepresentable {
    let material: NSVisualEffectView.Material

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
    }
}
