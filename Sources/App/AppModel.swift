import AppKit
import Combine
import Foundation

@MainActor
final class AppModel: ObservableObject {
    let lighting: LightingController
    private let wifi: WiZClient
    private let installer: HookInstaller
    private var listener: HookListener?
    private var desktopTermination: AnyCancellable?
    private var acceptingEvents = !UserDefaults.standard.bool(forKey: "codexHooksExplicitlyDisconnected")

    @Published private(set) var lights: [WiZBulb] = []
    @Published private(set) var findingLights = false
    @Published private(set) var networkMessage: String?
    @Published private(set) var hookError: String?
    @Published private(set) var listenerError: String?
    @Published private(set) var hookStatus: HookInstaller.Status = .disconnected
    @Published private(set) var changingHooks = false
    @Published private(set) var receivedEvent = UserDefaults.standard.bool(forKey: "receivedCodexHook")
    @Published private(set) var receivedWorkEvent = false

    init() {
        let wifi = WiZClient()
        self.wifi = wifi
        lighting = LightingController(bulbs: wifi)
        installer = .forCurrentUser()
        if let saved = lighting.selected { lights = [saved] }
        do {
            listener = try HookListener { [weak self] event in
                // Reads and callbacks run on the main queue, retaining datagram order.
                MainActor.assumeIsolated { self?.receive(event) }
            }
        } catch { listenerError = error.localizedDescription }
        desktopTermination = NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.didTerminateApplicationNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                if application?.bundleIdentifier == "com.openai.codex" {
                    self?.lighting.workConnectionEnded()
                }
            }
        refreshHooks()
    }

    func shutdown() async {
        acceptingEvents = false
        desktopTermination?.cancel()
        listener = nil
        await lighting.shutdown()
    }

    func findLights() {
        guard !findingLights else { return }
        findingLights = true
        networkMessage = nil
        Task {
            defer { findingLights = false }
            do {
                let found = try await wifi.findLights()
                updateLights(found, replacing: true)
                if found.isEmpty {
                    networkMessage = "No WiZ lights found. Check local communication in the WiZ app, then try Find lights again or enter an IP address under Advanced."
                }
            } catch { networkMessage = error.localizedDescription }
        }
    }

    func addLight(at address: String) {
        guard !findingLights else { return }
        findingLights = true
        networkMessage = nil
        Task {
            defer { findingLights = false }
            do {
                let bulb = try await wifi.inspect(address)
                updateLights([bulb], replacing: false)
                lighting.select(lights.first { $0.id == bulb.id } ?? bulb)
            } catch { networkMessage = error.localizedDescription }
        }
    }

    func refreshHooks() { changeHooks(installing: nil) }
    func connect() { changeHooks(installing: true) }
    func disconnect() { changeHooks(installing: false) }

    func openLocalNetworkSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork") {
            NSWorkspace.shared.open(url)
        }
    }

    func displayName(for bulb: WiZBulb) -> String {
        let matching = lights.filter { $0.name == bulb.name }
        guard matching.count > 1, let index = matching.firstIndex(where: { $0.id == bulb.id }) else {
            return bulb.name ?? "WiZ light"
        }
        return "\(bulb.name ?? "WiZ light") \(index + 1)"
    }

    private func receive(_ event: HookEvent) {
        guard acceptingEvents else {
            HookTrace.record("app ignored event while disconnected", event: event)
            return
        }
        HookTrace.record("app received", event: event)
        if event.source == .work && !receivedWorkEvent { receivedWorkEvent = true }
        if !receivedEvent {
            receivedEvent = true
            UserDefaults.standard.set(true, forKey: "receivedCodexHook")
        }
        lighting.receive(event)
    }

    private func updateLights(_ found: [WiZBulb], replacing: Bool) {
        var merged = replacing ? [WiZBulb]() : lights
        for var bulb in found {
            if let old = lights.first(where: { $0.id == bulb.id }) {
                bulb.name = bulb.name ?? old.name
                bulb.supportsColor = bulb.supportsColor ?? old.supportsColor
            }
            merged.removeAll { $0.id == bulb.id }
            merged.append(bulb)
        }
        if let selected = lighting.selected {
            if let updated = merged.first(where: { $0.id == selected.id }) {
                lighting.select(updated)
            } else {
                merged.append(selected)
            }
        }
        lights = merged.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
    }

    private func changeHooks(installing: Bool?) {
        guard !changingHooks else { return }
        changingHooks = true
        hookError = nil
        let installer = self.installer
        Task {
            defer { changingHooks = false }
            do {
                hookStatus = try await Task.detached(priority: .userInitiated) {
                    if installing == true { try installer.install() }
                    if installing == false { try installer.disconnect() }
                    if installing == nil { return try installer.refresh() }
                    return try installer.status()
                }.value
                if let installing {
                    acceptingEvents = installing
                    UserDefaults.standard.set(!installing, forKey: "codexHooksExplicitlyDisconnected")
                    if !installing {
                        receivedEvent = false
                        receivedWorkEvent = false
                        UserDefaults.standard.removeObject(forKey: "receivedCodexHook")
                        lighting.resetTurns()
                    }
                }
            } catch { hookError = error.localizedDescription }
        }
    }
}
