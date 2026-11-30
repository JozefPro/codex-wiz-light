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
    @State private var headerHeight: CGFloat = 75
    @State private var contentHeight: CGFloat = 250
    @State private var showManualIP = false
    @State private var ipAddress = ""
    @FocusState private var ipFocused: Bool
    var openSettings: () -> Void
    var quit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .onGeometryChange(for: CGFloat.self, of: { ceil($0.size.height) }) { headerHeight = $0 }
            ScrollView {
                controls
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self, of: { ceil($0.size.height) }) { contentHeight = $0 }
            }
            .id(layout.presentation)
            .defaultScrollAnchor(.top)
            .frame(height: min(contentHeight, max(1, layout.maximumHeight - headerHeight)))
        }
        .frame(width: layout.width, alignment: .leading)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("Codex WiZ Light").font(.headline)
                .accessibilityAddTraits(.isHeader)

            Toggle("Status light", isOn: Binding(get: { lighting.enabled }, set: lighting.setEnabled))
                .toggleStyle(.switch)
                .controlSize(.small)
        }
        .padding([.top, .horizontal], 15)
        .padding(.bottom, 13)
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 13) {
            if lighting.status != .idle {
                Text(lighting.status.rawValue).foregroundStyle(.secondary).font(.caption)
            }
            if let issue = lighting.message {
                Label(issue, systemImage: "exclamationmark.circle").foregroundStyle(.primary).font(.caption)
                if lighting.status == .restoring || lighting.enabled {
                    Button("Retry light", action: lighting.retry).controlSize(.small)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Picker("WiZ bulb", selection: Binding(get: { lighting.selected?.id ?? "" }, set: { id in
                    lighting.select(model.lights.first { $0.id == id })
                })) {
                    Text("Select a light").tag("")
                    ForEach(model.lights) { bulb in
                        Text(optionLabel(bulb)).tag(bulb.id)
                    }
                }
                .pickerStyle(.menu)
                if let bulb = lighting.selected {
                    Text(bulb.detail).foregroundStyle(.secondary).font(.caption)
                }
                HStack(spacing: 8) {
                    Button("Find lights", action: model.findLights)
                    Button("Identify light", action: lighting.identify)
                        .disabled(!lighting.canIdentify)
                    if model.findingLights {
                        ProgressView().controlSize(.small).accessibilityLabel("Contacting lights")
                    }
                }.controlSize(.small)
                .disabled(model.findingLights)

                if showManualIP {
                    HStack {
                        TextField("Bulb IP address", text: $ipAddress, prompt: Text("192.168.1.20"))
                            .focused($ipFocused)
                            .onSubmit(addIP)
                        Button("Add", action: addIP)
                            .disabled(ipAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.findingLights)
                        Button("Cancel") { showManualIP = false }
                    }.controlSize(.small)
                } else {
                    Button("Enter IP address…") {
                        showManualIP = true
                        ipFocused = true
                    }.buttonStyle(.link).disabled(model.findingLights)
                }
                if let issue = model.networkMessage {
                    Text(issue).foregroundStyle(.secondary).font(.caption)
                    Button("Open Local Network settings", action: model.openLocalNetworkSettings)
                        .buttonStyle(.link).font(.caption)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 7) {
                if let listenerError = model.listenerError {
                    Label(listenerError, systemImage: "exclamationmark.circle").font(.caption)
                }
                if model.hookStatus == .connected {
                    let status = model.receivedEvent ? "Received a Codex hook event" : "Waiting for the first Codex hook event"
                    Label(status, systemImage: model.receivedEvent ? "checkmark.circle" : "clock")
                        .font(.callout)
                    if !model.receivedEvent {
                        Text("In ChatGPT’s Codex tab, open Settings → Hooks, or choose Review hooks in the composer. Trust the Codex WiZ Light hooks and send a prompt.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Button("Disconnect from Codex", action: model.disconnect).controlSize(.small)
                        .disabled(model.changingHooks)
                } else {
                    Button(model.hookStatus == .partial ? "Repair Codex connection" : "Connect to Codex", action: model.connect)
                        .controlSize(.small).disabled(model.changingHooks || model.listenerError != nil)
                    if model.hookStatus == .partial {
                        Button("Disconnect from Codex", action: model.disconnect).controlSize(.small)
                            .disabled(model.changingHooks)
                    }
                }
                if let issue = model.hookError {
                    Text(issue).foregroundStyle(.secondary).font(.caption)
                }
            }

            Divider()
            Button("Settings…", action: openSettings).controlSize(.small)
            Button("Quit Codex WiZ Light", action: quit)
                .keyboardShortcut("q", modifiers: .command)
                .controlSize(.small)
        }
        .padding([.horizontal, .bottom], 15)
    }

    private func addIP() {
        if !ipAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { model.addLight(at: ipAddress) }
    }

    private func optionLabel(_ bulb: WiZBulb) -> String {
        if model.lights.filter({ $0.label == bulb.label }).count > 1 {
            return "\(bulb.label) (\(bulb.address))"
        }
        return bulb.label
    }
}
