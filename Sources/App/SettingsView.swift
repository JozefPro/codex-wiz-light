import AppKit
import SwiftUI

struct SettingsView: View {
    @ObservedObject var lighting: LightingController

    var body: some View {
        Form {
            Section("Working") {
                ColorPicker("Color", selection: color(\.workingColor), supportsOpacity: false)
                Stepper("Peak brightness · \(lighting.settings.workingBrightness)%", value: setting(\.workingBrightness),
                        in: EffectSettings.brightnessRange)
                Slider(value: setting(\.pulsePeriod), in: EffectSettings.pulseRange, step: 0.1) {
                    Text("Pulse period · \(lighting.settings.pulsePeriod, format: .number.precision(.fractionLength(1))) s")
                }
            }
            Section("Finished") {
                ColorPicker("Color", selection: color(\.finishedColor), supportsOpacity: false)
                Stepper("Brightness · \(lighting.settings.finishedBrightness)%", value: setting(\.finishedBrightness),
                        in: EffectSettings.brightnessRange)
                Stepper("Hold time · \(lighting.settings.holdSeconds) s", value: setting(\.holdSeconds),
                        in: EffectSettings.holdRange)
            }
            Button("Restore Defaults") { lighting.setSettings(.defaults) }
                .disabled(lighting.settings == .defaults)
        }
        .formStyle(.grouped)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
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
