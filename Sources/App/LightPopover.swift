import SwiftUI

@MainActor
final class PopoverLayout: ObservableObject {
    @Published private(set) var maximumHeight: CGFloat = 440
    @Published private(set) var width: CGFloat = 336
    @Published private(set) var presentation = 0

    func fit(below anchor: CGRect, in visibleFrame: CGRect) {
        let top = panelTop(below: anchor, in: visibleFrame)
        let availableHeight = max(1, top - visibleFrame.minY - 8)
        let availableWidth = max(1, min(336, visibleFrame.width - 16))
        if maximumHeight != availableHeight { maximumHeight = availableHeight }
        if width != availableWidth { width = availableWidth }
    }

    func panelFrame(height requestedHeight: CGFloat, below anchor: CGRect, in visibleFrame: CGRect) -> CGRect {
        let height = min(max(1, requestedHeight), maximumHeight)
        let left = min(max(anchor.midX - width / 2, visibleFrame.minX + 8), visibleFrame.maxX - width - 8)
        return CGRect(x: left, y: panelTop(below: anchor, in: visibleFrame) - height, width: width, height: height)
    }

    private func panelTop(below anchor: CGRect, in visibleFrame: CGRect) -> CGFloat {
        // Use the lower edge of the bar and the actual button. They can differ
        // on a notched display or while an automatically hidden bar is shown.
        min(anchor.minY, visibleFrame.maxY) - 8
    }

    func reopen() { presentation += 1 }
}

struct LightPopover: View {
    @ObservedObject var model: AppModel
    @ObservedObject var lighting: LightingController
    @ObservedObject var layout: PopoverLayout
    @State private var contentHeight: CGFloat = 135
    var openSettings: () -> Void
    var quit: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("Status Light", isOn: Binding(get: { lighting.enabled }, set: lighting.setEnabled))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                Text(statusLine).font(.caption).foregroundStyle(.secondary)
                if let bulb = lighting.selected {
                    Label(model.displayName(for: bulb), systemImage: "lightbulb").font(.callout)
                }
                Divider()
                Button("Settings…", action: openSettings).controlSize(.small)
                Button("Quit Codex WiZ Light", action: quit)
                    .keyboardShortcut("q", modifiers: .command)
                    .controlSize(.small)
            }
            .padding(15)
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self, of: { ceil($0.size.height) }) { contentHeight = $0 }
        }
        .id(layout.presentation)
        .defaultScrollAnchor(.top)
        .frame(width: layout.width, height: min(contentHeight, layout.maximumHeight))
    }

    private var statusLine: String {
        if lighting.status == .restoring { return lighting.status.rawValue }
        if lighting.selected == nil { return "Open Settings to set up a WiZ light." }
        if lighting.message != nil || model.listenerError != nil { return "Open Settings to check the connection." }
        if lighting.status != .idle { return lighting.status.rawValue }
        if !lighting.enabled { return "Status light is off" }
        if model.hookStatus != .connected { return "Connect to Codex in Settings." }
        if !model.receivedEvent { return "Waiting for Codex" }
        return lighting.status.rawValue
    }
}
