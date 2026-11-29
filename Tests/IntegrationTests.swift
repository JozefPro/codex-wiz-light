import Foundation
import XCTest

final class IntegrationTests: XCTestCase {
    private let first = WiZBulb(address: "127.0.0.1", mac: "aabbccddeeff", name: "First", supportsColor: true)
    private let second = WiZBulb(address: "127.0.0.2", mac: "112233445566", name: "Second", supportsColor: true)

    @MainActor
    func testInstalledHelperToUnixSocketToWiZUDP() async throws {
        let original = Pilot(state: true, dimming: 49, sceneId: 8, speed: 55)
        let mock = try MockWiZ(pilot: original)
        let wifi = client(mock)
        let discovered = try await wifi.findLights()
        XCTAssertEqual(discovered.map(\.label), ["Mock Lamp"])
        let light = try await wifi.inspect(" 127.0.0.1 ")
        XCTAssertEqual(light, discovered.first)
        XCTAssertEqual(light.id, "aabbccddeeff")

        let defaults = try testDefaults()
        let engine = LightingController(bulbs: wifi, defaults: defaults, timing: fastTiming(green: .milliseconds(400)))
        engine.select(light)
        engine.setEnabled(true)
        let fixture = try configurationFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try fixture.installer.install()
        let listener = try HookListener { event in
            MainActor.assumeIsolated { engine.receive(event) }
        }
        defer { withExtendedLifetime(listener) {} }

        let privatePrompt = "Keep this prompt and answer out of the integration."
        let start = try run(fixture.installer.command, input: [
            "hook_event_name": "UserPromptSubmit", "session_id": "session-1", "turn_id": "turn-1", "prompt": privatePrompt
        ])
        XCTAssertEqual(start, "{}\n")
        try await eventually { engine.status == .working && mock.commands.contains { $0 == Pilot(dimming: 23) } }
        XCTAssertTrue(mock.pilot.shows(.blue))
        XCTAssertFalse(mock.commands.contains { $0.shows(.green) })

        let stop = try run(fixture.installer.command, input: [
            "hook_event_name": "Stop", "session_id": "session-1", "turn_id": "turn-1", "last_assistant_message": privatePrompt
        ])
        XCTAssertEqual(stop, "{}\n")
        try await eventually { engine.status == .finished }
        XCTAssertTrue(mock.pilot.shows(.green))
        try await eventually { engine.status == .idle }
        XCTAssertEqual(mock.pilot, original)
        XCTAssertEqual(mock.commands.last, original)
        XCTAssertNil(defaults.data(forKey: "originalBulbState"))

        let priorGreenCount = mock.commands.filter { $0.shows(.green) }.count
        XCTAssertEqual(try run(fixture.installer.command, input: [
            "hook_event_name": "UserPromptSubmit", "session_id": "session-1", "turn_id": "turn-2"
        ]), "{}\n")
        try await eventually { engine.status == .working }
        XCTAssertEqual(try run(fixture.installer.command, input: [
            "hook_event_name": "Interrupt", "session_id": "session-1", "turn_id": "turn-2"
        ]), "{}\n")
        try await eventually { engine.status == .idle }
        XCTAssertEqual(mock.pilot, original)
        XCTAssertEqual(mock.commands.filter { $0.shows(.green) }.count, priorGreenCount)
        await engine.shutdown()
    }

    @MainActor
    func testCancelOverlapDuplicateStartAndLateStop() async throws {
        let lights = RecordingLights()
        let engine = try controller(lights)
        engine.receive(event(.submitted, session: "a"))
        engine.receive(event(.submitted, session: "a"))
        engine.receive(event(.submitted, session: "b"))
        try await eventually { engine.status == .working }
        engine.receive(event(.interrupted, session: "a"))
        engine.receive(event(.stopped, session: "a"))
        try await Task.sleep(for: .milliseconds(85))
        XCTAssertEqual(engine.status, .working)
        engine.receive(event(.stopped, session: "b"))
        try await eventually { engine.status == .finished }
        try await eventually { engine.status == .idle }

        engine.receive(event(.submitted, session: "c"))
        try await eventually { engine.status == .working }
        engine.receive(event(.interrupted, session: "c"))
        engine.receive(event(.stopped, session: "c"))
        try await eventually { engine.status == .idle }
        let commands = await lights.commands
        XCTAssertEqual(commands, ["capture First", "blue First", "green First", "restore First",
                                  "capture First", "blue First", "restore First"])
        await engine.shutdown()
    }

    @MainActor
    func testNewPromptDuringGreenKeepsSnapshotAndDisableRestores() async throws {
        let lights = RecordingLights()
        let engine = try controller(lights, timing: fastTiming(green: .milliseconds(350)))
        engine.receive(event(.submitted))
        try await eventually { engine.status == .working }
        engine.receive(event(.stopped))
        try await eventually { engine.status == .finished }
        engine.receive(event(.submitted, turn: "next"))
        try await eventually { engine.status == .working }
        engine.receive(event(.stopped))
        engine.receive(event(.submitted))
        try await Task.sleep(for: .milliseconds(410))
        XCTAssertEqual(engine.status, .working)
        engine.setEnabled(false)
        try await eventually { engine.status == .idle }
        engine.receive(event(.stopped, turn: "next"))
        let commands = await lights.commands
        XCTAssertEqual(commands, ["capture First", "blue First", "green First", "blue First", "restore First"])
        await engine.shutdown()
    }

    @MainActor
    func testSwitchRestoresBeforeOtherLightAndQuitRestores() async throws {
        let lights = RecordingLights()
        let engine = try controller(lights)
        engine.receive(event(.submitted))
        try await eventually { engine.status == .working }
        engine.select(second)
        try await eventually { await lights.commands.contains("blue Second") }
        await engine.shutdown()
        let commands = await lights.commands
        XCTAssertEqual(commands, ["capture First", "blue First", "restore First", "capture Second", "blue Second", "restore Second"])
    }

    @MainActor
    func testIdentifyRestoresAnOffBulbAndPersistsSelection() async throws {
        let original = Pilot(state: false, dimming: 48, sceneId: 0, temp: 3000)
        let mock = try MockWiZ(pilot: original)
        let wifi = client(mock)
        let light = try await wifi.inspect("127.0.0.1")
        let defaults = try testDefaults()
        let engine = LightingController(bulbs: wifi, defaults: defaults, timing: fastTiming())
        engine.setEnabled(true)
        engine.select(light)
        engine.identify()
        try await eventually { engine.status == .identifying }
        XCTAssertEqual(mock.pilot.state, true)
        XCTAssertEqual(mock.pilot.dimming, 85)
        try await eventually { engine.status == .idle }
        XCTAssertEqual(mock.pilot, original)
        await engine.shutdown()
        let relaunched = LightingController(bulbs: wifi, defaults: defaults)
        XCTAssertTrue(relaunched.enabled)
        XCTAssertEqual(relaunched.selected, light)
        await relaunched.shutdown()
    }

    @MainActor
    func testWorkingSurvivesMultipleCyclesAndLostDimmingReplies() async throws {
        let lights = RecordingLights()
        let engine = try controller(lights)
        await lights.failDimming(2)
        engine.receive(event(.submitted))
        try await eventually { await lights.dimAttempts >= 6 }
        // Exercise several complete periods without a terminal notification.
        try await Task.sleep(for: .milliseconds(1_200))
        XCTAssertEqual(engine.status, .working)
        XCTAssertNil(engine.message)
        let duringTurn = await lights.commands
        XCTAssertEqual(duringTurn, ["capture First", "blue First", "blue First", "blue First"])

        engine.receive(event(.stopped))
        try await eventually { engine.status == .finished }
        try await eventually { engine.status == .idle }
        let afterTurn = await lights.commands
        XCTAssertEqual(afterTurn.suffix(2), ["green First", "restore First"])
        engine.receive(event(.submitted))
        engine.receive(event(.stopped))
        XCTAssertEqual(engine.status, .idle)
        await engine.shutdown()
    }

    @MainActor
    func testOutOfOrderTerminalDoesNotResurrectCancelledTurn() async throws {
        let lights = RecordingLights()
        let engine = try controller(lights)
        engine.receive(event(.interrupted, turn: "cancelled"))
        engine.receive(event(.submitted, turn: "cancelled"))
        engine.receive(event(.submitted, turn: "new"))
        try await eventually { engine.status == .working }
        engine.receive(event(.stopped, turn: "cancelled"))
        engine.receive(event(.interrupted, turn: "new"))
        try await eventually { engine.status == .idle }
        let commands = await lights.commands
        XCTAssertEqual(commands, ["capture First", "blue First", "restore First"])
        await engine.shutdown()
    }

    @MainActor
    func testLateInterruptDoesNotShortenConfirmedFinish() async throws {
        let lights = RecordingLights()
        let engine = try controller(lights, timing: fastTiming(green: .milliseconds(300)))
        engine.receive(event(.submitted))
        try await eventually { engine.status == .working }
        engine.receive(event(.stopped))
        try await eventually { engine.status == .finished }
        engine.receive(event(.interrupted))
        try await Task.sleep(for: .milliseconds(85))
        XCTAssertEqual(engine.status, .finished)
        try await eventually { engine.status == .idle }

        engine.receive(event(.submitted, turn: "racing"))
        try await eventually { engine.status == .working }
        engine.receive(event(.stopped, turn: "racing"))
        engine.receive(event(.interrupted, turn: "racing"))
        try await eventually { engine.status == .idle }
        let commands = await lights.commands
        XCTAssertEqual(commands.filter { $0 == "green First" }.count, 1)
        await engine.shutdown()
    }

    @MainActor
    func testRecoverySurvivesQuit() async throws {
        let lights = RecordingLights()
        let defaults = try testDefaults()
        let engine = LightingController(bulbs: lights, defaults: defaults, timing: fastTiming())
        engine.select(first)
        engine.setEnabled(true)
        engine.receive(event(.submitted))
        try await eventually { engine.status == .working }
        await lights.refuseRestore()
        await engine.shutdown()
        XCTAssertNotNil(defaults.data(forKey: "originalBulbState"))
        await lights.allowRestore()
        let relaunched = LightingController(bulbs: lights, defaults: defaults, timing: fastTiming())
        try await eventually { defaults.data(forKey: "originalBulbState") == nil }
        await relaunched.shutdown()
    }

    @MainActor
    func testEffectSettingsValidatePersistAndRestoreDefaults() async throws {
        let lights = RecordingLights()
        let defaults = try testDefaults()
        let engine = LightingController(bulbs: lights, defaults: defaults)
        XCTAssertEqual(engine.settings, .defaults)
        var edited = EffectSettings.defaults
        edited.workingColor = .init(red: 255, green: 70, blue: 0)
        edited.workingBrightness = 140
        edited.pulsePeriod = 4.5
        edited.finishedBrightness = 7
        edited.holdSeconds = 45
        engine.setSettings(edited)
        XCTAssertEqual(engine.settings.workingBrightness, 100)
        XCTAssertEqual(engine.settings.finishedBrightness, 10)
        let relaunched = LightingController(bulbs: lights, defaults: defaults)
        XCTAssertEqual(relaunched.settings, edited.validated)
        relaunched.setSettings(.defaults)
        XCTAssertEqual(LightingController(bulbs: lights, defaults: defaults).settings, .defaults)
    }

    func testUDPReadAcceptsLateFirstReplyAfterResending() async throws {
        let original = Pilot(state: true, dimming: 45, temp: 3200)
        let mock = try MockWiZ(pilot: original, firstPilotReplyDelay: 0.20)
        let udp = WiZUDP(port: mock.port, requestTimeout: 300)
        let received = try await udp.request("getPilot", to: "127.0.0.1")
        XCTAssertEqual(received.pilot, original)
    }

    func testMACMismatchPreventsWritesAndRejectedCommandIsReported() async throws {
        let mock = try MockWiZ(pilot: Pilot(state: true, dimming: 45, temp: 3200))
        let wifi = client(mock)
        let light = try await wifi.inspect("127.0.0.1")
        mock.changeMAC()
        do {
            try await wifi.dim(20, on: light)
            XCTFail("An address now used by another bulb should never receive setPilot")
        } catch let error as WiZError {
            XCTAssertEqual(error, .changedIdentity)
        }
        XCTAssertTrue(mock.commands.isEmpty)
        let replacement = try await wifi.inspect("127.0.0.1")
        mock.refuseWrites()
        do {
            try await wifi.show(.blue, dimming: 30, on: replacement)
            XCTFail("A rejected command should produce an error")
        } catch let error as WiZError {
            XCTAssertEqual(error, .rejected)
        }
    }

    func testHookConfigurationIdempotentAndPreservesOtherSettings() throws {
        let fixture = try configurationFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let installer = fixture.installer
        try FileManager.default.createDirectory(at: installer.codexHome, withIntermediateDirectories: true)
        let existing = Data(#"{"description":"Keep this","hooks":{"Stop":[{"matcher":".*","hooks":[{"type":"command","command":"/usr/bin/true"}]}],"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"/some/other-hook"}]}]}}"#.utf8)
        try existing.write(to: installer.configuration)
        let config = installer.codexHome.appendingPathComponent("config.toml")
        let originalConfig = Data("[features]\nmy_setting = true\n".utf8)
        try originalConfig.write(to: config)
        XCTAssertEqual(try installer.status(), .disconnected)
        try installer.install()
        XCTAssertEqual(try installer.status(), .connected)
        let installed = try Data(contentsOf: installer.configuration)
        try installer.install()
        XCTAssertEqual(try Data(contentsOf: installer.configuration), installed)
        try installer.disconnect()
        try installer.disconnect()
        XCTAssertEqual(try installer.status(), .disconnected)
        let cleaned = try JSONSerialization.jsonObject(with: Data(contentsOf: installer.configuration)) as? NSDictionary
        XCTAssertEqual(cleaned, try JSONSerialization.jsonObject(with: existing) as? NSDictionary)
        XCTAssertEqual(try Data(contentsOf: config), originalConfig)
        XCTAssertFalse(FileManager.default.fileExists(atPath: installer.installedHelper.path))
        XCTAssertEqual(try run(installer.command, input: ["hook_event_name": "Stop"]), "{}\n")
        let badJSON = Data("{ malformed".utf8)
        try badJSON.write(to: installer.configuration)
        XCTAssertThrowsError(try installer.install())
        XCTAssertEqual(try Data(contentsOf: installer.configuration), badJSON)
    }

    func testPreRenameHookCommandsSurviveUpgradeAndDisconnect() throws {
        let fixture = try configurationFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let support = fixture.root.appendingPathComponent("Library/Application Support/Codex Light")
        let installer = HookInstaller(codexHome: fixture.installer.codexHome, supportDirectory: support,
                                      bundledHelper: fixture.installer.bundledHelper)
        try FileManager.default.createDirectory(at: installer.codexHome, withIntermediateDirectories: true)
        let quotedRoot = fixture.root.path.replacingOccurrences(of: "'", with: "'\\''")
        let originalCommand = "'\(quotedRoot)/Library/Application Support/Codex Light/codex-light-hook' 2>/dev/null || { /bin/cat >/dev/null; /usr/bin/printf '{}\\n'; }"
        let events = Dictionary(uniqueKeysWithValues: HookEvent.Kind.allCases.map {
            ($0.rawValue, [["hooks": [["type": "command", "command": originalCommand, "timeout": 3]]]])
        })
        let config = try JSONSerialization.data(withJSONObject: ["hooks": events])
        try config.write(to: installer.configuration)

        XCTAssertEqual(try installer.status(), .partial)
        try installer.install()
        XCTAssertEqual(try installer.status(), .connected)
        XCTAssertEqual(try Data(contentsOf: installer.configuration), config)
        try installer.disconnect()
        XCTAssertEqual(try installer.status(), .disconnected)
        XCTAssertFalse(FileManager.default.fileExists(atPath: installer.installedHelper.path))
    }

    func testForwardedPayloadKeepsOnlyEventAndIDs() throws {
        let content = Data(#"{"hook_event_name":"Interrupt","session_id":"session","turn_id":"turn","transcript_path":"/private","prompt":"private","last_assistant_message":"also private"}"#.utf8)
        let event = try XCTUnwrap(HookEvent.fromCodex(content))
        let bytes = try JSONEncoder().encode(event)
        let forwarded = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: String])
        XCTAssertEqual(forwarded, ["kind": "Interrupt", "sessionID": "session", "turnID": "turn"])
        XCTAssertNil(HookEvent.fromCodex(Data(#"{"hook_event_name":"UserPromptSubmit","session_id":"session","turn_id":"turn","agent_id":"child"}"#.utf8)))
        XCTAssertNil(HookEvent.fromCodex(Data("{}".utf8)))
    }

    @MainActor
    private func controller(_ lights: RecordingLights, timing: LightingController.Timing? = nil) throws -> LightingController {
        let result = LightingController(bulbs: lights, defaults: try testDefaults(), timing: timing ?? fastTiming())
        result.select(first)
        result.setEnabled(true)
        return result
    }

    private func fastTiming(green: Duration = .milliseconds(170)) -> LightingController.Timing {
        .init(holdOverride: green, settle: .milliseconds(35), pulseStepOverride: .milliseconds(45),
              flash: .milliseconds(140), retryWorking: .milliseconds(60), retryRestore: .milliseconds(350))
    }

    private func client(_ bulb: MockWiZ) -> WiZClient {
        WiZClient(udp: WiZUDP(port: bulb.port, requestTimeout: 250, discoveryTimeout: 150, discoveryAddresses: ["127.0.0.1"]))
    }

    private func event(_ kind: HookEvent.Kind, session: String = "session", turn: String = "turn") -> HookEvent {
        HookEvent(kind: kind, sessionID: session, turnID: turn)
    }

    private func testDefaults() throws -> UserDefaults {
        try XCTUnwrap(UserDefaults(suiteName: "com.codexlight.tests.\(UUID().uuidString)"))
    }

    @MainActor
    private func eventually(_ predicate: () async -> Bool) async throws {
        let end = ContinuousClock.now.advanced(by: .seconds(4))
        while !Task.isCancelled && ContinuousClock.now < end {
            if await predicate() { return }
            try await Task.sleep(for: .milliseconds(12))
        }
        XCTFail("Expected condition within four seconds")
        throw POSIXError(.ETIMEDOUT)
    }

    private func configurationFixture() throws -> (root: URL, installer: HookInstaller) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Codex WiZ Light's tests \(UUID().uuidString)")
        let products = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let helper = products.appendingPathComponent("Codex WiZ Light.app/Contents/Helpers/codex-light-hook")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: helper.path))
        let installer = HookInstaller(codexHome: root.appendingPathComponent(".codex"),
                                      supportDirectory: root.appendingPathComponent("Application Support"), bundledHelper: helper)
        return (root, installer)
    }

    private func run(_ command: String, input payload: [String: String]) throws -> String {
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        try input.fileHandleForWriting.write(contentsOf: JSONEncoder().encode(payload))
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return String(decoding: try output.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self)
    }
}
