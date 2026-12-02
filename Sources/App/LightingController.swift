import Combine
import Foundation

@MainActor
final class LightingController: ObservableObject {
    struct Timing {
        var holdOverride: Duration?
        var settle = Duration.milliseconds(350)
        var pulseStepOverride: Duration?
        var flash = Duration.milliseconds(850)
        var alertStep = Duration.milliseconds(250)
        var retryWorking = Duration.seconds(2)
        var retryRestore = Duration.seconds(8)
    }

    enum Status: String {
        case idle = "Ready"
        case working = "Working"
        case input = "Needs input"
        case finished = "Reply finished"
        case identifying = "Identifying light…"
        case previewing = "Previewing light…"
        case restoring = "Restoring light…"
    }

    @Published private(set) var status: Status = .idle
    @Published private(set) var message: String?
    @Published private(set) var selected: WiZBulb?
    @Published private(set) var enabled: Bool
    @Published private(set) var settings: EffectSettings
    @Published private(set) var preview: Preview?
    @Published private(set) var previewMessage: String?

    struct Preview {
        enum Kind { case working, finished, input }
        let kind: Kind
        let settings: EffectSettings
        let id = UUID()
    }

    private enum Effect: Equatable {
        case working, steadyWorking, workingPreview, alert(UUID), finished(UUID), identify(UUID)

        var isLiveWorking: Bool { self == .working || self == .steadyWorking }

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
        let event: HookEvent
        let id = UUID()
        var turn: HookEvent.Turn { event.turn }
    }
    private struct Activity {
        var source: HookEvent.Source?
        var requests = Set<String>()
        var answeredQuestion = false
    }

    private let bulbs: any LightControlling
    private let defaults: UserDefaults
    private let timing: Timing
    private let clock = ContinuousClock()
    private let recoveryKey = "originalBulbState"
    private var active = [HookEvent.Turn: Activity]()
    private var alerts = [InputAlert]()
    private var nextAlertFrame: ContinuousClock.Instant?
    private var alertPhase = 0
    private var effectWrite: Task<Void, Error>?
    private var terminalTurns = Set<HookEvent.Turn>()
    private var recentTerminals = [HookEvent.Turn]()
    private var recentSubmissions = [String]()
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
        selected != nil && original == nil && identification == nil && preview == nil
            && (!enabled || (active.isEmpty && alerts.isEmpty && completion == nil)) && !shuttingDown
    }

    var canPreview: Bool { canIdentify }

    func startPreview(_ kind: Preview.Kind) {
        guard canPreview else { return }
        preview = Preview(kind: kind, settings: settings)
        previewMessage = nil
        idleRestoreReason = "preview ended"
        retry()
    }

    func stopPreview() {
        guard preview != nil else { return }
        preview = nil
        wake()
    }

    func select(_ bulb: WiZBulb?) {
        let changed = bulb?.id != selected?.id
        selected = bulb
        defaults.set(bulb.flatMap { try? JSONEncoder().encode($0) }, forKey: "selectedBulb")
        if changed {
            if original != nil { releaseReason = "bulb changed" }
            completion = nil
            identification = nil
            preview = nil
            previewMessage = nil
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
        preview = nil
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
        if workingChanged && desired?.isLiveWorking == true {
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
        preview = nil
        wake()
    }

    func receive(_ event: HookEvent) {
        guard !shuttingDown, event.isValid else { return }
        HookTrace.record("controller received", event: event)
        if let source = event.source { active[event.turn]?.source = source }
        switch event.kind {
        case .submitted:
            guard !terminalTurns.contains(event.turn), rememberSubmission(event.submissionID) else { return }
            let previousAlertCount = alerts.count
            // VS Code can submit an asynchronous card answer to the same turn.
            alerts.removeAll {
                $0.turn.session == event.sessionID && $0.event.questionMode == .asynchronous
                    && (event.submissionID != nil || $0.turn != event.turn)
            }
            let answered = alerts.count != previousAlertCount
            if active[event.turn] == nil {
                active[event.turn] = Activity(source: event.source, answeredQuestion: answered)
            } else {
                guard answered else { return }
                active[event.turn]?.answeredQuestion = true
            }
            completion = nil
            preview = nil
            if enabled { identification = nil }
            retry()
        case .approval, .question:
            guard let requestID = event.requestID, active[event.turn] != nil else {
                HookTrace.record("input ignored without an active turn", event: event)
                return
            }
            guard active[event.turn]?.requests.insert(event.kind.rawValue + ":" + requestID).inserted == true else {
                HookTrace.record("duplicate input ignored", event: event)
                return
            }
            guard enabled, settings.inputAlertEnabled, selected != nil else {
                HookTrace.record("input alert unavailable", event: event)
                return
            }
            alerts.append(InputAlert(event: event))
            HookTrace.record("input alert queued", event: event)
            wake()
        case .questionAnswered:
            let previousAlertCount = alerts.count
            alerts.removeAll {
                $0.turn == event.turn && $0.event.kind == .question && $0.event.questionMode == nil
                    && $0.event.requestID == event.requestID
            }
            guard alerts.count != previousAlertCount else { return }
            active[event.turn]?.answeredQuestion = true
            HookTrace.record("input alert resolved", event: event)
            retry()
        case .stopped:
            let isWork = event.source == .work || active[event.turn]?.source == .work
            let awaitsAnswer = alerts.contains { $0.turn == event.turn && $0.event.questionMode == .asynchronous }
            if isWork && !awaitsAnswer {
                // Stop runs before the final Work outcome is known.
                endWithoutCompletion(event.turn)
                return
            }
            rememberTerminal(event.turn)
            guard active.removeValue(forKey: event.turn) != nil else { return }
            alerts.removeAll { $0.turn == event.turn && $0.event.questionMode != .asynchronous }
            if !isWork && active.isEmpty && alerts.isEmpty && enabled && selected != nil {
                completion = Completion(turn: event.turn, readyAt: clock.now.advanced(by: timing.settle))
            }
            wake()
        case .interrupted:
            endWithoutCompletion(event.turn)
        }
    }

    func workConnectionEnded() {
        let turns = Set(active.filter { $0.value.source == .work }.keys)
            .union(alerts.filter { $0.event.source == .work }.map(\.turn))
        for turn in turns {
            endWithoutCompletion(turn)
        }
    }

    private func endWithoutCompletion(_ turn: HookEvent.Turn) {
        rememberTerminal(turn)
        let wasActive = active.removeValue(forKey: turn) != nil
        let previousAlertCount = alerts.count
        alerts.removeAll { $0.turn == turn }
        let removedAlert = alerts.count != previousAlertCount
        let finishingTurnWasInterrupted = completion.map {
            $0.turn == turn && clock.now < $0.readyAt
        } ?? false
        if finishingTurnWasInterrupted || ((wasActive || removedAlert) && active.isEmpty) {
            idleRestoreReason = "last turn interrupted"
            completion = nil
        }
        if wasActive || removedAlert || finishingTurnWasInterrupted { wake() }
    }

    private func rememberSubmission(_ id: String?) -> Bool {
        guard let id else { return true }
        guard !recentSubmissions.contains(id) else { return false }
        recentSubmissions.append(id)
        if recentSubmissions.count > 512 { recentSubmissions.removeFirst() }
        return true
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
        if enabled {
            if let alert = alerts.first { return .alert(alert.id) }
            if !active.isEmpty {
                return active.values.contains { $0.answeredQuestion } ? .steadyWorking : .working
            }
            if let completion { return .finished(completion.id) }
        }
        return previewEffect
    }

    private var previewEffect: Effect? {
        guard let preview else { return nil }
        switch preview.kind {
        case .working: return .workingPreview
        case .finished: return .finished(preview.id)
        case .input: return .alert(preview.id)
        }
    }

    private var effectSettings: EffectSettings { preview?.settings ?? settings }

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
        if (effect.isLiveWorking || isQuestionAlert(effect)), let retryWorkingAfter, clock.now < retryWorkingAfter {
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
            case .working, .steadyWorking, .workingPreview:
                let color = effectSettings.workingColor
                let brightness = effect == .steadyWorking ? effectSettings.workingBrightness : effectSettings.workingBrightness(at: 0)
                try await performWrite { [bulbs] in
                    try await bulbs.show(color, dimming: brightness, on: original.bulb)
                }
                guard desired == effect, applied == effect else { return }
                pulseStart = clock.now
                retryWorkingAfter = nil
                message = nil
                status = previewEffect == effect ? .previewing : .working
                if effect.isLiveWorking { HookTrace.record("working effect acknowledged") }
            case .alert:
                retryWorkingAfter = nil
                alertPhase = 0
                try await advanceAlert(effect, on: original.bulb)
            case .finished:
                let finished = effectSettings
                try await performWrite { [bulbs] in
                    try await bulbs.show(finished.finishedColor, dimming: finished.finishedBrightness, on: original.bulb)
                }
                guard desired == effect else { return }
                finishedUntil = clock.now.advanced(by: timing.holdOverride ?? .seconds(finished.holdSeconds))
                message = nil
                status = previewEffect == effect ? .previewing : .finished
                if status == .finished { HookTrace.record("finished effect acknowledged") }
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
        timing.pulseStepOverride ?? .seconds(effectSettings.pulsePeriod / 12)
    }

    private func pulseSlot(at instant: ContinuousClock.Instant) -> Int {
        guard let pulseStart else { return 0 }
        return max(0, Int((pulseStart.duration(to: instant) / pulseStep).rounded(.down)))
    }

    private func continueEffect(_ effect: Effect) async {
        guard let original else { return }
        do {
            switch effect {
            case .working, .workingPreview:
                let slot = pulseSlot(at: clock.now)
                if effect == .workingPreview && slot >= 12 {
                    stopPreview()
                    return
                }
                let brightness = effectSettings.workingBrightness(at: slot % 12)
                try await performWrite { [bulbs] in try await bulbs.dim(brightness, on: original.bulb) }
            case .steadyWorking:
                break
            case .alert:
                // Another request can wake the worker before this frame is due.
                if let nextAlertFrame, clock.now < nextAlertFrame { schedule(at: nextAlertFrame); return }
                if alertPhase >= 6 && !isQuestionAlert(effect) {
                    if previewEffect == effect { stopPreview() }
                    else {
                        alerts.removeFirst()
                        pending = true
                    }
                    return
                }
                try await advanceAlert(effect, on: original.bulb)
            case .finished:
                if let finishedUntil, clock.now >= finishedUntil {
                    if previewEffect == effect {
                        stopPreview()
                        return
                    }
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
        let color = alertPhase.isMultiple(of: 2) ? effectSettings.inputAlertColor : nil
        let brightness = effectSettings.inputAlertBrightness
        try await performWrite { [bulbs] in try await bulbs.setAlert(color, brightness: brightness, on: bulb) }
        guard desired == effect else { return }
        status = previewEffect == effect ? .previewing : .input
        message = nil
        retryWorkingAfter = nil
        alertPhase += 1
        nextAlertFrame = clock.now.advanced(by: timing.alertStep)
        if alertPhase == 1 && status == .input { HookTrace.record("input alert acknowledged", event: alerts.first?.event) }
    }

    private func isQuestionAlert(_ effect: Effect) -> Bool {
        guard case .alert(let id) = effect, let alert = alerts.first else { return false }
        return alert.id == id && alert.event.kind == .question
    }

    private func performWrite(_ operation: @escaping @Sendable () async throws -> Void) async throws {
        let write = Task(operation: operation)
        effectWrite = write
        defer { effectWrite = nil }
        try await write.value
    }

    private func scheduleNext(for effect: Effect) {
        switch effect {
        case .working, .workingPreview:
            if let pulseStart {
                let nextSlot = pulseSlot(at: clock.now) + 1
                let slot = effect == .workingPreview ? min(12, nextSlot) : nextSlot
                schedule(at: pulseStart.advanced(by: pulseStep * slot))
            }
        case .steadyWorking:
            break
        case .alert:
            if let nextAlertFrame { schedule(at: nextAlertFrame) }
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
        if previewEffect == effect {
            previewMessage = (error as? WiZError) == .notFound ? "The WiZ light didn’t answer." : error.localizedDescription
            stopPreview()
            return
        }
        if case .alert = effect, !isQuestionAlert(effect) {
            alerts.removeFirst()
            pending = true
            return
        }
        message = error.localizedDescription
        if effect.isLiveWorking || isQuestionAlert(effect) {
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
