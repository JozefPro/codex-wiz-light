import AppKit
import SwiftUI

struct SettingsView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var lighting: LightingController
    @State private var advanced = false
    @State private var showManualIP = false
    @State private var ipAddress = ""
    @FocusState private var ipFocused: Bool

    var body: some View {
        Form {
            lightsSection
            codexSection
            if let issue = lighting.previewMessage {
                Text(issue).font(.caption).foregroundStyle(.secondary)
            }
            Section {
                ColorPicker("Color", selection: color(\.workingColor), supportsOpacity: false)
                Stepper("Peak brightness · \(lighting.settings.workingBrightness)%", value: setting(\.workingBrightness),
                        in: EffectSettings.brightnessRange)
                Slider(value: setting(\.pulsePeriod), in: EffectSettings.pulseRange, step: 0.1) {
                    Text("Pulse period · \(lighting.settings.pulsePeriod, format: .number.precision(.fractionLength(1))) s")
                }
            } header: { previewHeader("Working", kind: .working) }
            Section {
                ColorPicker("Color", selection: color(\.finishedColor), supportsOpacity: false)
                Stepper("Brightness · \(lighting.settings.finishedBrightness)%", value: setting(\.finishedBrightness),
                        in: EffectSettings.brightnessRange)
                Stepper("Hold time · \(lighting.settings.holdSeconds) s", value: setting(\.holdSeconds),
                        in: EffectSettings.holdRange)
            } header: { previewHeader("Finished", kind: .finished) }
            Section {
                Toggle("Flash for approvals and structured questions", isOn: setting(\.inputAlertEnabled))
                Group {
                    ColorPicker("Color", selection: color(\.inputAlertColor), supportsOpacity: false)
                    Stepper("Peak brightness · \(lighting.settings.inputAlertBrightness)%", value: setting(\.inputAlertBrightness),
                            in: EffectSettings.brightnessRange)
                }
                .disabled(!lighting.settings.inputAlertEnabled)
            } header: { previewHeader("Needs Input", kind: .input) }
            Button("Restore Defaults") { lighting.setSettings(.defaults) }
                .disabled(lighting.settings == .defaults)
        }
        .formStyle(.grouped)
    }

    private func previewHeader(_ title: String, kind: LightingController.Preview.Kind) -> some View {
        HStack {
            Text(title)
            Spacer()
            if lighting.preview?.kind == kind {
                Button("Stop Preview", action: lighting.stopPreview)
            } else {
                Button("Try") { lighting.startPreview(kind) }
                    .accessibilityLabel("Try \(title)")
                    .disabled(!lighting.canPreview)
            }
        }
        .controlSize(.small)
    }

    private var lightsSection: some View {
        Section("WiZ light") {
            Picker("Light", selection: Binding(get: { lighting.selected?.id ?? "" }, set: { id in
                lighting.select(model.lights.first { $0.id == id })
            })) {
                Text("Select a light").tag("")
                ForEach(model.lights) { bulb in Text(model.displayName(for: bulb)).tag(bulb.id) }
            }
            HStack {
                Button("Find lights", action: model.findLights)
                Button("Identify light", action: lighting.identify).disabled(!lighting.canIdentify)
                if model.findingLights {
                    ProgressView().controlSize(.small).accessibilityLabel("Contacting lights")
                }
            }
            .disabled(model.findingLights)
            if let issue = lighting.message {
                Text(issue).font(.caption)
                Button("Retry light", action: lighting.retry)
            }
            if let issue = model.networkMessage {
                Text(issue).font(.caption)
                Button("Open Local Network settings", action: model.openLocalNetworkSettings).buttonStyle(.link)
            }
            DisclosureGroup("Advanced", isExpanded: $advanced) {
                if let bulb = lighting.selected {
                    LabeledContent("Network details", value: bulb.detail).textSelection(.enabled)
                }
                if showManualIP {
                    HStack {
                        TextField("Bulb IP address", text: $ipAddress, prompt: Text("192.168.1.20"))
                            .focused($ipFocused)
                            .onSubmit(addIP)
                        Button("Add", action: addIP)
                            .disabled(ipAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.findingLights)
                        Button("Cancel") { showManualIP = false }
                    }
                } else {
                    Button("Enter IP address…") {
                        showManualIP = true
                        ipFocused = true
                    }.buttonStyle(.link).disabled(model.findingLights)
                }
            }
        }
    }

    private func addIP() {
        guard !model.findingLights, !ipAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        model.addLight(at: ipAddress)
    }

    private var codexSection: some View {
        Section("Codex connection") {
            if let issue = model.listenerError ?? model.hookError {
                Label(issue, systemImage: "exclamationmark.circle").font(.caption)
            }
            if model.hookStatus != .connected {
                Button(model.hookStatus == .partial ? "Repair Codex connection" : "Connect to Codex", action: model.connect)
                    .disabled(model.changingHooks || model.listenerError != nil)
            } else {
                Text(model.receivedEvent ? "Received a Codex hook event" : "Waiting for the first Codex hook event")
                LabeledContent("Local Work", value: model.receivedWorkEvent ? "Hook received" : "Waiting for a hook")
                Text("Choose Review hooks in the Codex composer, or open Settings → Hooks in Codex desktop. Review and trust the codex-light-hook entries, including any new question hooks after an upgrade.")
                    .foregroundStyle(.secondary).font(.caption)
                Link("Codex hook trust guide", destination: URL(string: "https://learn.chatgpt.com/docs/hooks#review-and-trust-hooks")!)
                    .font(.caption)
            }
            if model.hookStatus != .disconnected {
                Button("Disconnect from Codex", action: model.disconnect).disabled(model.changingHooks)
            }
        }
    }

    private func setting<Value>(_ path: WritableKeyPath<EffectSettings, Value>) -> Binding<Value> {
        Binding(get: { lighting.settings[keyPath: path] }, set: { value in
            var settings = lighting.settings
            settings[keyPath: path] = value
            lighting.setSettings(settings)
        })
    }

    private func color(_ path: WritableKeyPath<EffectSettings, Pilot.Color>) -> Binding<Color> {
        let value = setting(path)
        return Binding(get: {
            let rgb = value.wrappedValue
            return Color(red: Double(rgb.red) / 255, green: Double(rgb.green) / 255, blue: Double(rgb.blue) / 255)
        }, set: { selected in
            guard let color = NSColor(selected).usingColorSpace(.sRGB) else { return }
            let rgb = Pilot.Color(red: Int((color.redComponent * 255).rounded()),
                                  green: Int((color.greenComponent * 255).rounded()),
                                  blue: Int((color.blueComponent * 255).rounded()))
            value.wrappedValue = rgb
        })
    }
}
