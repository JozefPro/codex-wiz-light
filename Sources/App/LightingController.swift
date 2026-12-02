import Combine
import Foundation

@MainActor
final class LightingController: ObservableObject {
    struct Timing {
        var holdOverride: Duration?
        var settle = Duration.milliseconds(350)
        var pulseStepOverride: Duration?
        var flash = Duration.milliseconds(850)
        var alertStep = Duration.milliseconds(500)
        var retryWorking = Duration.seconds(2)
        var retryRestore = Duration.seconds(8)
    }

    enum Status: String {
        case idle = "Ready"
        case working = "Codex is working"
        case input = "Codex needs input"
        case finished = "Reply finished"
        case identifying = "Identifying light…"
        case restoring = "Restoring light…"
    }

    @Published private(set) var status: Status = .idle
    @Published private(set) var message: String?
    @Published private(set) var selected: WiZBulb?
    @Published private(set) var enabled: Bool
    @Published private(set) var settings: EffectSettings

    private enum Effect: Equatable {
        case working, alert(UUID), finished(UUID), identify(UUID)

        var isIdentification: Bool {
            if case .identify = self { return true }
            return false
        }
    }
    private struct Completion {
        let turn: HookEvent.Turn
        let id = UUID()
        let readyAt: ContinuousClock.Instant
    }
    private struct InputAlert {
        let turn: HookEvent.Turn
        let id = UUID()
    }

    private let bulbs: any LightControlling
    private let defaults: UserDefaults
    private let timing: Timing
    private let clock = ContinuousClock()
    private let recoveryKey = "originalBulbState"
    private var active = [HookEvent.Turn: Set<String>]()
    private var alerts = [InputAlert]()
    private var alertStart: ContinuousClock.Instant?
    private var alertPhase = 0
    private var effectWrite: Task<Void, Error>?
    private var terminalTurns = Set<HookEvent.Turn>()
    private var recentTerminals = [HookEvent.Turn]()
    private var completion: Completion?
    private var identification: UUID?
    private var original: LightSnapshot?
    private var releaseReason: String?
    private var idleRestoreReason = "recovery"
    private var retryWorkingAfter: ContinuousClock.Instant?
    private var applied: Effect?
    private var finishedUntil: ContinuousClock.Instant?
    private var flashUntil: ContinuousClock.Instant?
    private var restoreAfter: ContinuousClock.Instant?
    private var restoreAttempts = 0
    private var pulseStart: ContinuousClock.Instant?
    private var pending = false
    private var shuttingDown = false
    private var worker: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var timerGeneration = 0

    init(bulbs: any LightControlling, defaults: UserDefaults = .standard, timing: Timing = Timing()) {
        self.bulbs = bulbs
        self.defaults = defaults
        self.timing = timing
        self.settings = defaults.data(forKey: "effectSettings").flatMap {
            try? JSONDecoder().decode(EffectSettings.self, from: $0).validated
        } ?? .defaults
        self.enabled = defaults.bool(forKey: "statusLightEnabled")
        self.selected = defaults.data(forKey: "selectedBulb").flatMap { try? JSONDecoder().decode(WiZBulb.self, from: $0) }
        self.original = defaults.data(forKey: recoveryKey).flatMap { try? JSONDecoder().decode(LightSnapshot.self, from: $0) }
        if original != nil { releaseReason = "recovery"; wake() }
    }

    var canIdentify: Bool {
        selected != nil && original == nil && identification == nil
            && (!enabled || (active.isEmpty && completion == nil)) && !shuttingDown
    }

    func select(_ bulb: WiZBulb?) {
        let changed = bulb?.id != selected?.id
        selected = bulb
        defaults.set(bulb.flatMap { try? JSONEncoder().encode($0) }, forKey: "selectedBulb")
        if changed {
            if original != nil { releaseReason = "bulb changed" }
            completion = nil
            identification = nil
            alerts.removeAll()
            retry()
        }
    }

    func setEnabled(_ enabled: Bool) {
        guard self.enabled != enabled else { return }
        self.enabled = enabled
        defaults.set(enabled, forKey: "statusLightEnabled")
        if !enabled && original != nil { releaseReason = "disabled" }
        completion = nil
        identification = nil
        alerts.removeAll()
        retry()
    }

    func setSettings(_ requested: EffectSettings) {
        let next = requested.validated
        guard settings != next else { return }
        let workingChanged = next.workingColor != settings.workingColor
            || next.workingBrightness != settings.workingBrightness || next.pulsePeriod != settings.pulsePeriod
        settings = next
        defaults.set(try? JSONEncoder().encode(next), forKey: "effectSettings")
        if !next.inputAlertEnabled && !alerts.isEmpty {
            alerts.removeAll()
            retry()
        }
        if workingChanged && desired == .working {
            applied = nil
            retry()
        }
    }

    func identify() {
        guard canIdentify else { return }
        identification = UUID()
        retry()
    }

    func retry() {
        message = nil
        retryWorkingAfter = nil
        restoreAfter = nil
        wake()
    }

    func resetTurns(reason: String = "disconnected") {
        if original != nil { releaseReason = reason }
        active.removeAll()
        alerts.removeAll()
        completion = nil
        identification = nil
        wake()
    }

    func receive(_ event: HookEvent) {
        guard !shuttingDown, event.isValid else { return }
        HookTrace.record("controller received", event: event)
        switch event.kind {
        case .submitted:
            guard !terminalTurns.contains(event.turn), active[event.turn] == nil else { return }
            active[event.turn] = []
            completion = nil
            if enabled { identification = nil }
            retry()
        case .approval, .question:
            guard let requestID = event.requestID, active[event.turn] != nil,
                  active[event.turn]?.insert(event.kind.rawValue + ":" + requestID).inserted == true,
                  enabled, settings.inputAlertEnabled, selected != nil else { return }
            alerts.append(InputAlert(turn: event.turn))
            wake()
        case .stopped:
            rememberTerminal(event.turn)
            guard active.removeValue(forKey: event.turn) != nil else { return }
            alerts.removeAll { $0.turn == event.turn }
            if active.isEmpty && enabled && selected != nil {
                completion = Completion(turn: event.turn, readyAt: clock.now.advanced(by: timing.settle))
            }
            wake()
        case .interrupted:
            rememberTerminal(event.turn)
            let wasActive = active.removeValue(forKey: event.turn) != nil
            alerts.removeAll { $0.turn == event.turn }
            let finishingTurnWasInterrupted = completion.map {
                $0.turn == event.turn && clock.now < $0.readyAt
            } ?? false
            if finishingTurnWasInterrupted || (wasActive && active.isEmpty) {
                idleRestoreReason = "last turn interrupted"
                completion = nil
            }
            if wasActive || finishingTurnWasInterrupted { wake() }
        }
    }

    private func rememberTerminal(_ turn: HookEvent.Turn) {
        guard terminalTurns.insert(turn).inserted else { return }
        recentTerminals.append(turn)
        if recentTerminals.count > 4096 {
            terminalTurns.remove(recentTerminals.removeFirst())
        }
    }

    func shutdown() async {
        shuttingDown = true
        resetTurns(reason: "quit")
        restoreAfter = nil
        restoreAttempts = 0
        while let current = worker { await current.value }
    }

    private var desired: Effect? {
        guard !shuttingDown, selected != nil else { return nil }
        if let identification { return .identify(identification) }
        guard enabled else { return nil }
        if let alert = alerts.first { return .alert(alert.id) }
        if !active.isEmpty { return .working }
        if let completion { return .finished(completion.id) }
        return nil
    }

    private func wake() {
        if applied != desired { effectWrite?.cancel() }
        timer?.cancel()
        timerGeneration += 1
        pending = true
        guard worker == nil else { return }
        worker = Task {
            while pending {
                pending = false
                await step()
            }
            worker = nil
        }
    }

    private func schedule(at instant: ContinuousClock.Instant) {
        timer?.cancel()
        timerGeneration += 1
        let generation = timerGeneration
        timer = Task { [weak self, clock] in
            do { try await clock.sleep(until: instant) } catch { return }
            guard !Task.isCancelled, let self, self.timerGeneration == generation else { return }
            self.wake()
        }
    }

    private func step() async {
        if let original, let reason = restorationReason(for: original) {
            await restore(original, reason: reason)
            return
        }
        guard let effect = desired, let bulb = selected else {
            if original == nil { status = .idle }
            return
        }
        if effect == .working, let retryWorkingAfter, clock.now < retryWorkingAfter {
            schedule(at: retryWorkingAfter)
            return
        }
        if case .finished = effect, let completion, clock.now < completion.readyAt {
            schedule(at: completion.readyAt)
            return
        }
        if applied == effect {
            await continueEffect(effect)
            return
        }
        do {
            if original == nil {
                let snapshot = try await bulbs.capture(bulb, needsColor: !effect.isIdentification)
                guard let next = desired, selected?.id == bulb.id,
                      next == effect || (!effect.isIdentification && !next.isIdentification) else {
                    pending = true
                    return
                }
                // Record the snapshot before the first packet that can change the light.
                defaults.set(try JSONEncoder().encode(snapshot), forKey: recoveryKey)
                original = snapshot
                guard next == effect else { pending = true; return }
            }
            guard let original else { return }
            applied = effect
            switch effect {
            case .working:
                let color = settings.workingColor
                let brightness = settings.workingBrightness(at: 0)
                try await performWrite { [bulbs] in
                    try await bulbs.show(color, dimming: brightness, on: original.bulb)
                }
                guard desired == effect, applied == effect else { return }
                pulseStart = clock.now
                retryWorkingAfter = nil
                message = nil
                status = .working
                HookTrace.record("working effect acknowledged")
            case .alert:
                retryWorkingAfter = nil
                alertStart = clock.now
                alertPhase = 0
                try await advanceAlert(effect, on: original.bulb)
            case .finished:
                let finished = settings
                try await bulbs.show(finished.finishedColor, dimming: finished.finishedBrightness, on: original.bulb)
                finishedUntil = clock.now.advanced(by: timing.holdOverride ?? .seconds(finished.holdSeconds))
                message = nil
                status = .finished
                HookTrace.record("finished effect acknowledged")
            case .identify:
                try await bulbs.flash(original.bulb)
                flashUntil = clock.now.advanced(by: timing.flash)
                status = .identifying
            }
            if !pending { scheduleNext(for: effect) }
        } catch {
            effectFailed(effect, on: bulb, error: error)
        }
    }

    private func restorationReason(for snapshot: LightSnapshot) -> String? {
        if let releaseReason { return releaseReason }
        if selected?.id != snapshot.bulb.id { return "bulb changed" }
        guard let next = desired else { return idleRestoreReason }
        if applied?.isIdentification == true && applied != next { return "identify ended" }
        return nil
    }

    private var pulseStep: Duration {
        timing.pulseStepOverride ?? .seconds(settings.pulsePeriod / 12)
    }

    private func pulseSlot(at instant: ContinuousClock.Instant) -> Int {
        guard let pulseStart else { return 0 }
        return max(0, Int((pulseStart.duration(to: instant) / pulseStep).rounded(.down)))
    }

    private func continueEffect(_ effect: Effect) async {
        guard let original else { return }
        do {
            switch effect {
            case .working:
                let brightness = settings.workingBrightness(at: pulseSlot(at: clock.now) % 12)
                try await performWrite { [bulbs] in try await bulbs.dim(brightness, on: original.bulb) }
            case .alert:
                guard let alertStart else { return }
                let next = alertStart.advanced(by: timing.alertStep * alertPhase)
                // Another request can wake the worker before this frame is due.
                guard clock.now >= next else { schedule(at: next); return }
                if alertPhase == 6 {
                    alerts.removeFirst()
                    pending = true
                    return
                }
                try await advanceAlert(effect, on: original.bulb)
            case .finished:
                if let finishedUntil, clock.now >= finishedUntil {
                    idleRestoreReason = "completion hold elapsed"
                    completion = nil
                    pending = true
                    return
                }
            case .identify:
                if let flashUntil, clock.now >= flashUntil {
                    idleRestoreReason = "identify ended"
                    identification = nil
                    pending = true
                    return
                }
            }
            if !pending { scheduleNext(for: effect) }
        } catch {
            effectFailed(effect, on: original.bulb, error: error)
        }
    }

    private func advanceAlert(_ effect: Effect, on bulb: WiZBulb) async throws {
        let color = alertPhase.isMultiple(of: 2) ? settings.inputAlertColor : nil
        let brightness = settings.inputAlertBrightness
        try await performWrite { [bulbs] in try await bulbs.setAlert(color, brightness: brightness, on: bulb) }
        guard desired == effect else { return }
        status = .input
        message = nil
        alertPhase += 1
        if alertPhase == 1 { HookTrace.record("input alert acknowledged") }
    }

    private func performWrite(_ operation: @escaping @Sendable () async throws -> Void) async throws {
        let write = Task(operation: operation)
        effectWrite = write
        defer { effectWrite = nil }
        try await write.value
    }

    private func scheduleNext(for effect: Effect) {
        switch effect {
        case .working:
            if let pulseStart { schedule(at: pulseStart.advanced(by: pulseStep * (pulseSlot(at: clock.now) + 1))) }
        case .alert:
            if let alertStart { schedule(at: alertStart.advanced(by: timing.alertStep * alertPhase)) }
        case .finished:
            if let finishedUntil { schedule(at: finishedUntil) }
        case .identify:
            if let flashUntil { schedule(at: flashUntil) }
        }
    }

    private func effectFailed(_ effect: Effect, on bulb: WiZBulb, error: Error) {
        if error is CancellationError {
            pending = true
            return
        }
        HookTrace.record("effect command failed")
        guard selected?.id == bulb.id, releaseReason == nil, desired == effect else {
            pending = true
            return
        }
        if case .alert = effect {
            alerts.removeFirst()
            pending = true
            return
        }
        message = error.localizedDescription
        if effect == .working {
            // A missed UDP reply is not a terminal Codex event. Keep the original
            // snapshot and reapply RGB on the next attempt, even if the dim reached the bulb.
            applied = nil
            retryWorkingAfter = clock.now.advanced(by: timing.retryWorking)
            if let retryWorkingAfter { schedule(at: retryWorkingAfter) }
            return
        }
        idleRestoreReason = "effect command failed"
        if effect.isIdentification { identification = nil }
        else { completion = nil }
        pending = true
    }

    private func restore(_ snapshot: LightSnapshot, reason: String) async {
        if let restoreAfter, clock.now < restoreAfter, !shuttingDown {
            schedule(at: restoreAfter)
            return
        }
        status = .restoring
        applied = nil
        HookTrace.record("restore requested", detail: reason)
        do {
            try await bulbs.restore(snapshot)
            HookTrace.record("restore acknowledged", detail: reason)
            // A prompt may arrive while the UDP restore is already in flight.
            // Keep the original snapshot across that handoff on the same bulb.
            if releaseReason != nil || !enabled || active.isEmpty || selected?.id != snapshot.bulb.id {
                original = nil
                defaults.removeObject(forKey: recoveryKey)
            }
            releaseReason = nil
            restoreAfter = nil
            restoreAttempts = 0
            status = .idle
            pending = true
        } catch {
            HookTrace.record("restore failed", detail: reason)
            let name = snapshot.bulb.name ?? "the selected WiZ light"
            message = "Couldn’t restore \(name). \(error.localizedDescription)"
            restoreAttempts += 1
            if shuttingDown {
                pending = restoreAttempts < 2
            } else {
                restoreAfter = clock.now.advanced(by: timing.retryRestore)
                if !pending, let restoreAfter { schedule(at: restoreAfter) }
            }
        }
    }
}
