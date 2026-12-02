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
            guard event.sessionID == "session-1" else { return }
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

        let approval = try run(fixture.installer.command, input: [
            "hook_event_name": "PermissionRequest", "session_id": "session-1", "turn_id": "turn-1",
            "tool_name": "Bash", "tool_input": privatePrompt
        ])
        XCTAssertEqual(approval, "{}\n")
        try await eventually { engine.status == .input }
        try await eventually { engine.status == .working }
        XCTAssertEqual(mock.commands.filter { $0.shows(.blue) && $0.dimming == 100 }.count, 3)
        XCTAssertEqual(mock.commands.filter { $0.state == false }.count, 3)

        let question = try run(fixture.installer.command, input: [
            "hook_event_name": "PreToolUse", "session_id": "session-1", "turn_id": "turn-1",
            "tool_name": "request_user_input_async", "tool_use_id": "call_question", "tool_input": privatePrompt
        ], originator: "codex_vscode")
        XCTAssertEqual(question, "{}\n")
        try await eventually { engine.status == .input }
        try await eventually { mock.commands.filter { $0.state == false }.count >= 6 }
        XCTAssertEqual(engine.status, .input)
        XCTAssertEqual(try run(fixture.installer.command, input: [
            "hook_event_name": "UserPromptSubmit", "session_id": "session-1", "turn_id": "turn-1"
        ], originator: "codex_vscode"), "{}\n")
        try await eventually { engine.status == .working }
        XCTAssertEqual(mock.commands.filter { $0.shows(.blue) && $0.dimming == 100 }.count, 6)
        XCTAssertEqual(mock.commands.filter { $0.state == false }.count, 6)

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
    func testPreviewsUseConfiguredEffectsWhileStatusLightIsOff() async throws {
        let original = Pilot(state: false, dimming: 48, sceneId: 0, temp: 3000)
        let mock = try MockWiZ(pilot: original)
        let wifi = client(mock)
        var timing = fastTiming()
        timing.holdOverride = nil
        let engine = LightingController(bulbs: wifi, defaults: try testDefaults(), timing: timing)
        engine.select(try await wifi.inspect("127.0.0.1"))
        var settings = engine.settings
        settings.workingBrightness = 60
        settings.holdSeconds = 1
        settings.finishedBrightness = 46
        settings.inputAlertEnabled = false
        settings.inputAlertBrightness = 85
        engine.setSettings(settings)

        engine.startPreview(.working)
        try await eventually { engine.status == .previewing }
        try await eventually { engine.status == .idle && engine.preview == nil }
        let dimming = mock.commands.filter { $0.state == nil && $0.temp == nil && $0.dimming != nil }
        XCTAssertEqual(dimming.map(\.dimming).compactMap { $0 }.max(), 60)
        XCTAssertLessThanOrEqual(dimming.count, 11)
        XCTAssertEqual(mock.pilot, original)

        engine.startPreview(.finished)
        try await eventually { engine.status == .previewing }
        XCTAssertTrue(mock.pilot.shows(.green))
        XCTAssertEqual(mock.pilot.dimming, 46)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNotNil(engine.preview)
        try await eventually { engine.status == .idle && engine.preview == nil }
        XCTAssertEqual(mock.pilot, original)

        let previousCount = mock.commands.count
        engine.startPreview(.input)
        try await eventually { engine.status == .previewing }
        try await eventually { engine.status == .idle && engine.preview == nil }
        let burst = mock.commands.dropFirst(previousCount).prefix(6)
        XCTAssertEqual(Array(burst), Array(repeating: [Pilot.color(.blue, dimming: 85), Pilot(state: false)], count: 3).flatMap { $0 })
        XCTAssertEqual(mock.pilot, original)
        XCTAssertFalse(engine.enabled)
        await engine.shutdown()
    }

    @MainActor
    func testStopPreviewAndLiveTurnKeepTheOriginalSnapshot() async throws {
        let lights = RecordingLights()
        let defaults = try testDefaults()
        let engine = LightingController(bulbs: lights, defaults: defaults, timing: fastTiming(green: .seconds(2)))
        engine.select(first)
        engine.setEnabled(true)
        engine.startPreview(.finished)
        try await eventually { engine.status == .previewing }
        engine.stopPreview()
        try await eventually { engine.status == .idle }
        XCTAssertNil(defaults.data(forKey: "originalBulbState"))

        engine.startPreview(.input)
        try await eventually { engine.status == .previewing }
        let snapshot = try XCTUnwrap(defaults.data(forKey: "originalBulbState"))
        engine.receive(event(.submitted))
        try await eventually { engine.status == .working }
        XCTAssertNil(engine.preview)
        XCTAssertEqual(defaults.data(forKey: "originalBulbState"), snapshot)
        engine.receive(event(.interrupted))
        try await eventually { engine.status == .idle }
        XCTAssertNil(defaults.data(forKey: "originalBulbState"))
        let commands = await lights.commands
        XCTAssertEqual(commands, ["capture First", "green First", "restore First",
                                  "capture First", defaultBurst[0], "blue First", "restore First"])
        await engine.shutdown()
    }

    @MainActor
    func testUnreachablePreviewEndsWithAShortMessage() async throws {
        let lights = RecordingLights()
        let engine = try controller(lights)
        await lights.refuseCapture()
        engine.startPreview(.working)
        try await eventually { engine.preview == nil && engine.previewMessage != nil }
        XCTAssertEqual(engine.previewMessage, "The WiZ light didn’t answer.")
        XCTAssertEqual(engine.status, .idle)
        await engine.shutdown()
    }

    @MainActor
    func testInputAlertTakesPriorityAndDeduplicatesWithinTheActiveTurn() async throws {
        let lights = RecordingLights()
        let engine = try controller(lights)
        await lights.delayDimming(.seconds(10))
        engine.receive(event(.submitted))
        try await eventually {
            let attempts = await lights.dimAttempts
            return engine.status == .working && attempts > 0
        }

        let first = event(.approval, request: "one")
        engine.receive(first)
        try await eventually { engine.status == .input }
        await lights.delayDimming(nil)
        let dimAttempts = await lights.dimAttempts
        engine.receive(first)
        try await eventually { await lights.alertAttempts == 5 }
        let duringAlert = await lights.dimAttempts
        XCTAssertEqual(duringAlert, dimAttempts)
        try await eventually { engine.status == .working }
        engine.receive(first)
        try await Task.sleep(for: .milliseconds(90))
        XCTAssertEqual(engine.status, .working)
        let afterFirst = await lights.commands
        XCTAssertEqual(afterFirst, ["capture First", "blue First"] + defaultBurst + ["blue First"])

        var settings = engine.settings
        settings.inputAlertColor = .init(red: 180, green: 40, blue: 240)
        settings.inputAlertBrightness = 80
        engine.setSettings(settings)
        let customBurst = Array(repeating: ["alert 180,40,240 80% First", "alert dark First"], count: 3).flatMap { $0 }
        let question = event(.question, request: "two")
        let approval = event(.approval, request: "three")
        engine.receive(question)
        try await eventually { engine.status == .input }
        engine.receive(approval)
        engine.receive(question)
        engine.receive(event(.questionAnswered, request: "wrong"))
        try await eventually { await lights.alertAttempts == 12 }
        engine.receive(event(.questionAnswered, request: "two"))
        try await eventually { engine.status == .working }
        engine.receive(event(.interrupted))
        try await eventually { engine.status == .idle }
        let commands = await lights.commands
        XCTAssertEqual(commands, afterFirst + customBurst + customBurst + ["blue First", "restore First"])
        await engine.shutdown()
    }

    @MainActor
    func testAsyncQuestionFlashesUntilInputEvenAfterItsTurnStops() async throws {
        let lights = RecordingLights()
        let engine = try controller(lights)
        let start = event(.submitted, session: "asking", submission: "original")
        engine.receive(start)
        try await eventually { engine.status == .working }
        engine.receive(event(.question, session: "asking", request: "question", mode: .asynchronous))
        try await eventually { engine.status == .input }
        engine.receive(start)
        engine.receive(event(.submitted, session: "other", submission: "other"))
        engine.receive(event(.stopped, session: "asking"))
        engine.receive(event(.stopped, session: "other"))
        try await eventually { await lights.alertAttempts >= 8 }
        XCTAssertEqual(engine.status, .input)

        engine.receive(event(.submitted, session: "asking", turn: "answer", submission: "answer"))
        try await eventually { engine.status == .working }
        let dimAttempts = await lights.dimAttempts
        let alertAttempts = await lights.alertAttempts
        try await Task.sleep(for: .milliseconds(200))
        let laterDimming = await lights.dimAttempts
        let laterAlerts = await lights.alertAttempts
        XCTAssertEqual(laterDimming, dimAttempts)
        XCTAssertEqual(laterAlerts, alertAttempts)
        engine.receive(event(.interrupted, session: "asking", turn: "answer"))
        try await eventually { engine.status == .idle }
        let commands = await lights.commands
        XCTAssertEqual(commands.filter { $0 == "capture First" }.count, 1)
        XCTAssertFalse(commands.contains("green First"))
        await engine.shutdown()
    }

    @MainActor
    func testCompletionAndCancellationStopInputAlerts() async throws {
        for terminal in [HookEvent.Kind.stopped, .interrupted] {
            let lights = RecordingLights()
            let engine = try controller(lights)
            engine.receive(event(.submitted))
            try await eventually { engine.status == .working }
            engine.receive(event(.approval, request: "first"))
            try await eventually { engine.status == .input }
            engine.receive(event(.approval, request: "queued"))
            engine.receive(event(terminal))
            engine.receive(event(.approval, request: "late"))
            engine.receive(event(.submitted))
            if terminal == .stopped { try await eventually { engine.status == .finished } }
            try await eventually { engine.status == .idle }
            let commands = await lights.commands
            let completion = terminal == .stopped ? ["green First"] : []
            XCTAssertEqual(commands, ["capture First", "blue First", defaultBurst[0]] + completion + ["restore First"])
            await engine.shutdown()
        }
    }

    @MainActor
    func testDisableDuringAlertCancelsOutstandingWriteAndRestores() async throws {
        let lights = RecordingLights()
        let engine = try controller(lights)
        engine.receive(event(.submitted))
        try await eventually { engine.status == .working }
        engine.receive(event(.approval, request: "disabled"))
        try await eventually { engine.status == .input }
        await lights.delayAlerts(.seconds(10))
        try await eventually { await lights.alertAttempts == 2 }
        engine.setEnabled(false)
        try await eventually { engine.status == .idle }
        var commands = await lights.commands
        XCTAssertEqual(commands, ["capture First", "blue First", defaultBurst[0], "restore First"])

        var settings = engine.settings
        settings.inputAlertEnabled = false
        engine.setSettings(settings)
        engine.setEnabled(true)
        try await eventually { engine.status == .working }
        engine.receive(event(.question, request: "alert-preference-disabled"))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(engine.status, .working)
        let attempts = await lights.alertAttempts
        XCTAssertEqual(attempts, 2)
        await engine.shutdown()
        commands = await lights.commands
        XCTAssertEqual(commands.suffix(3), ["capture First", "blue First", "restore First"])
    }

    @MainActor
    func testWorkHelperStaysNeutralAcrossObserverRelaunch() async throws {
        let fixture = try configurationFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try fixture.installer.install()
        let command = fixture.installer.command
        let source = "codex_work_desktop"
        let start = ["hook_event_name": "UserPromptSubmit", "session_id": "work", "turn_id": "missed"]
        XCTAssertEqual(try run(command, input: start, originator: source), "{}\n")

        let lights = RecordingLights()
        let engine = try controller(lights)
        let listener = try HookListener { event in
            guard event.sessionID == "work" else { return }
            MainActor.assumeIsolated { engine.receive(event) }
        }
        defer { withExtendedLifetime(listener) {} }
        XCTAssertThrowsError(try HookListener { _ in })
        XCTAssertEqual(try run(command, input: [
            "hook_event_name": "Stop", "session_id": "work", "turn_id": "missed"
        ], originator: source), "{}\n")

        XCTAssertEqual(try run(command, input: [
            "hook_event_name": "UserPromptSubmit", "session_id": "work", "turn_id": "fresh"
        ], originator: source), "{}\n")
        try await eventually { engine.status == .working }
        XCTAssertEqual(try run(command, input: [
            "hook_event_name": "PermissionRequest", "session_id": "work", "turn_id": "fresh",
            "tool_name": "Bash", "tool_input": "fixture"
        ], originator: source), "{}\n")
        try await eventually { engine.status == .input }
        XCTAssertEqual(try run(command, input: [
            "hook_event_name": "Stop", "session_id": "work", "turn_id": "fresh"
        ], originator: source), "{}\n")
        try await eventually { engine.status == .idle }
        let commands = await lights.commands
        XCTAssertEqual(commands, ["capture First", "blue First", defaultBurst[0], "restore First"])
        await engine.shutdown()
    }

    @MainActor
    func testWorkHooksShareTurnIdentityAndDoNotConfirmCompletion() async throws {
        let lights = RecordingLights()
        let engine = try controller(lights)
        engine.receive(event(.submitted))
        engine.receive(event(.submitted, source: .work))
        try await eventually { engine.status == .working }
        engine.receive(event(.question, request: "question", source: .work))
        engine.receive(event(.question, request: "question"))
        try await eventually { engine.status == .input }

        // A Stop can precede a failure or continuation. The source survives
        // duplicate deliveries that omit it.
        engine.receive(event(.stopped))
        engine.receive(event(.stopped, source: .work))
        engine.receive(event(.submitted, source: .work))
        engine.receive(event(.approval, request: "late", source: .work))
        try await eventually { engine.status == .idle }
        let commands = await lights.commands
        XCTAssertEqual(commands, ["capture First", "blue First", defaultBurst[0], "restore First"])
        await engine.shutdown()
    }

    @MainActor
    func testNativeDesktopExitOnlyEndsObservedWorkTurns() async throws {
        let lights = RecordingLights()
        let engine = try controller(lights)
        engine.receive(event(.submitted, session: "work", source: .work))
        engine.receive(event(.submitted, session: "codex"))
        try await eventually { engine.status == .working }
        engine.receive(event(.approval, session: "work", request: "pending", source: .work))
        try await eventually { engine.status == .input }
        engine.workConnectionEnded()
        engine.receive(event(.submitted, session: "work", source: .work))
        try await eventually { engine.status == .working }
        engine.receive(event(.stopped, session: "codex"))
        try await eventually { engine.status == .finished }
        try await eventually { engine.status == .idle }
        let commands = await lights.commands
        XCTAssertEqual(commands, ["capture First", "blue First", defaultBurst[0], "blue First", "green First", "restore First"])
        await engine.shutdown()
    }

    @MainActor
    func testCodexCompletionWhileWorkIsActiveAndWorkCancellation() async throws {
        let lights = RecordingLights()
        let engine = try controller(lights)
        engine.receive(event(.submitted, session: "codex"))
        engine.receive(event(.submitted, session: "work", source: .work))
        try await eventually { engine.status == .working }
        engine.receive(event(.stopped, session: "codex"))
        try await Task.sleep(for: .milliseconds(85))
        XCTAssertEqual(engine.status, .working)
        engine.receive(event(.interrupted, session: "work", source: .work))
        try await eventually { engine.status == .idle }
        let commands = await lights.commands
        XCTAssertEqual(commands, ["capture First", "blue First", "restore First"])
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
        edited.inputAlertColor = .init(red: 180, green: 40, blue: 240)
        edited.inputAlertEnabled = false
        edited.inputAlertBrightness = 80
        engine.setSettings(edited)
        XCTAssertEqual(engine.settings.workingBrightness, 100)
        XCTAssertEqual(engine.settings.finishedBrightness, 10)
        let relaunched = LightingController(bulbs: lights, defaults: defaults)
        XCTAssertEqual(relaunched.settings, edited.validated)
        relaunched.setSettings(.defaults)
        XCTAssertEqual(LightingController(bulbs: lights, defaults: defaults).settings, .defaults)
    }

    @MainActor
    func testUpgradeKeepsExistingEffectPreferences() throws {
        let defaults = try testDefaults()
        defaults.set(Data(#"""
        {
            "workingColor": {"red":50,"green":60,"blue":70}, "workingBrightness":42, "pulsePeriod":5.5,
            "finishedColor": {"red":90,"green":80,"blue":70}, "finishedBrightness":56, "holdSeconds":29
        }
        """#.utf8), forKey: "effectSettings")
        let engine = LightingController(bulbs: RecordingLights(), defaults: defaults)
        var expected = EffectSettings.defaults
        expected.workingColor = .init(red: 50, green: 60, blue: 70)
        expected.workingBrightness = 42
        expected.pulsePeriod = 5.5
        expected.finishedColor = .init(red: 90, green: 80, blue: 70)
        expected.finishedBrightness = 56
        expected.holdSeconds = 29
        XCTAssertEqual(engine.settings, expected)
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
        let legacy: [HookEvent.Kind] = [.submitted, .stopped, .interrupted]
        var events: [String: [[String: Any]]] = Dictionary(uniqueKeysWithValues: legacy.map {
            ($0.rawValue, [["hooks": [["type": "command", "command": originalCommand, "timeout": 3]]]])
        })
        let otherHandler: [String: Any] = ["type": "command", "command": "/usr/bin/true"]
        events["PermissionRequest"] = [["matcher": "Bash", "hooks": [otherHandler]]]
        let blockingQuestion: [String: Any] = [
            "matcher": "^request_user_input$", "hooks": [["type": "command", "command": originalCommand, "timeout": 3]]
        ]
        let otherQuestion: [String: Any] = ["matcher": "Bash", "hooks": [otherHandler]]
        events["PreToolUse"] = [blockingQuestion, otherQuestion]
        let config = try JSONSerialization.data(withJSONObject: ["hooks": events])
        try config.write(to: installer.configuration)
        try installer.updateHelper()

        XCTAssertEqual(try installer.status(), .partial)
        XCTAssertEqual(try installer.refresh(), .connected)
        let upgraded = try Data(contentsOf: installer.configuration)
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: upgraded) as? [String: Any])
        let installed = try XCTUnwrap(result["hooks"] as? [String: [[String: Any]]])
        for kind in legacy {
            XCTAssertEqual(installed[kind.rawValue]?.map(NSDictionary.init(dictionary:)),
                           events[kind.rawValue]?.map(NSDictionary.init(dictionary:)))
        }
        XCTAssertEqual(installed["PermissionRequest"]?.count, 2)
        XCTAssertEqual(installed["PreToolUse"]?.map { $0["matcher"] as? String },
                       ["^request_user_input$", "Bash", "^request_user_input_async$"])
        XCTAssertEqual(installed["PreToolUse"]?.prefix(2).map(NSDictionary.init(dictionary:)),
                       events["PreToolUse"]?.map(NSDictionary.init(dictionary:)))
        XCTAssertEqual(installed["PostToolUse"]?.first?["matcher"] as? String, "^request_user_input$")
        try installer.install()
        XCTAssertEqual(try installer.status(), .connected)
        XCTAssertEqual(try Data(contentsOf: installer.configuration), upgraded)
        try installer.disconnect()
        XCTAssertEqual(try installer.refresh(), .disconnected)
        XCTAssertEqual(try installer.status(), .disconnected)
        let cleaned = try JSONSerialization.jsonObject(with: Data(contentsOf: installer.configuration)) as? NSDictionary
        XCTAssertEqual(cleaned, ["hooks": ["PermissionRequest": events["PermissionRequest"]!,
                                          "PreToolUse": [otherQuestion]]] as NSDictionary)
        XCTAssertFalse(FileManager.default.fileExists(atPath: installer.installedHelper.path))
    }

    func testForwardedPayloadKeepsOnlyEventAndIDs() throws {
        let content = Data(#"{"hook_event_name":"Interrupt","session_id":"session","turn_id":"turn","transcript_path":"/private","prompt":"private","last_assistant_message":"also private"}"#.utf8)
        let event = try XCTUnwrap(HookEvent.fromCodex(content))
        let bytes = try JSONEncoder().encode(event)
        let forwarded = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: String])
        XCTAssertEqual(forwarded, ["kind": "Interrupt", "sessionID": "session", "turnID": "turn"])
        let work = try XCTUnwrap(HookEvent.fromCodex(content, originator: "codex_work_desktop"))
        XCTAssertEqual(work.source, .work)
        XCTAssertEqual(work.turn, event.turn)
        let workFields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(work)) as? [String: String])
        XCTAssertEqual(workFields, forwarded.merging(["source": "work"]) { _, new in new })
        XCTAssertEqual(HookEvent.fromCodex(content, originator: "unrecognized"), event)
        XCTAssertNil(HookEvent.fromCodex(Data(#"{"hook_event_name":"UserPromptSubmit","session_id":"session","turn_id":"turn","agent_id":"child"}"#.utf8)))
        XCTAssertNil(HookEvent.fromCodex(Data("{}".utf8)))

        let approval = Data(#"{"hook_event_name":"PermissionRequest","session_id":"session","turn_id":"turn","tool_name":"Bash","tool_input":{"command":"private","description":"reason"}}"#.utf8)
        let duplicate = Data(#"{"tool_input":{"description":"reason","command":"private"},"tool_name":"Bash","turn_id":"turn","session_id":"session","hook_event_name":"PermissionRequest","cwd":"/private"}"#.utf8)
        let distinct = Data(#"{"hook_event_name":"PermissionRequest","session_id":"session","turn_id":"turn","tool_name":"Bash","tool_input":{"command":"another","description":"reason"}}"#.utf8)
        let alert = try XCTUnwrap(HookEvent.fromCodex(approval))
        XCTAssertEqual(alert, HookEvent.fromCodex(duplicate))
        XCTAssertNotEqual(alert.requestID, try XCTUnwrap(HookEvent.fromCodex(distinct)).requestID)
        let approvalFields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(alert)) as? [String: String])
        XCTAssertEqual(approvalFields, ["kind": "PermissionRequest", "sessionID": "session", "turnID": "turn",
                                       "requestID": try XCTUnwrap(alert.requestID)])
        let question = #"{"hook_event_name":"PreToolUse","session_id":"session","turn_id":"turn","tool_name":"request_user_input","tool_use_id":"call_123","tool_input":{"questions":["private"]}}"#
        XCTAssertEqual(HookEvent.fromCodex(Data(question.utf8)),
                       self.event(.question, turn: "turn", request: "call_123"))
        XCTAssertEqual(HookEvent.fromCodex(Data(question.replacingOccurrences(of: "request_user_input", with: "request_user_input_async").utf8)),
                       self.event(.question, turn: "turn", request: "call_123", mode: .asynchronous))
        XCTAssertEqual(HookEvent.fromCodex(Data(question.replacingOccurrences(of: "PreToolUse", with: "PostToolUse").utf8)),
                       self.event(.questionAnswered, turn: "turn", request: "call_123"))
        XCTAssertNil(HookEvent.fromCodex(Data(question.replacingOccurrences(of: "request_user_input", with: "Bash").utf8)))
    }

    private var defaultBurst: [String] {
        Array(repeating: ["alert 0,0,255 100% First", "alert dark First"], count: 3).flatMap { $0 }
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
              flash: .milliseconds(140), alertStep: .milliseconds(70),
              retryWorking: .milliseconds(60), retryRestore: .milliseconds(350))
    }

    private func client(_ bulb: MockWiZ) -> WiZClient {
        WiZClient(udp: WiZUDP(port: bulb.port, requestTimeout: 250, discoveryTimeout: 150, discoveryAddresses: ["127.0.0.1"]))
    }

    private func event(_ kind: HookEvent.Kind, session: String = "session", turn: String = "turn",
                       request: String? = nil, source: HookEvent.Source? = nil, mode: HookEvent.QuestionMode? = nil,
                       submission: String? = nil) -> HookEvent {
        HookEvent(kind: kind, sessionID: session, turnID: turn, requestID: request, source: source,
                  questionMode: mode, submissionID: submission)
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

    private func run(_ command: String, input payload: [String: String], originator: String? = nil) throws -> String {
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        if let originator {
            var environment = ProcessInfo.processInfo.environment
            environment["CODEX_INTERNAL_ORIGINATOR_OVERRIDE"] = originator
            process.environment = environment
        }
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
