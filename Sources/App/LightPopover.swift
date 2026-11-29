import SwiftUI

struct LightPopover: View {
    @ObservedObject var model: AppModel
    @ObservedObject var lighting: LightingController
    @State private var showManualIP = false
    @State private var ipAddress = ""
    @FocusState private var ipFocused: Bool
    var openSettings: () -> Void
    var quit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("Codex WiZ Light").font(.headline)
                .accessibilityAddTraits(.isHeader)

            Toggle("Status light", isOn: Binding(get: { lighting.enabled }, set: lighting.setEnabled))
                .toggleStyle(.switch)
                .controlSize(.small)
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
        .padding(15)
        .frame(width: 336, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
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
