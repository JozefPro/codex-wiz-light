import Combine
import Foundation

@MainActor
final class LightingController: ObservableObject {
    struct Timing {
        var green = Duration.seconds(30)
        var settle = Duration.milliseconds(350)
        var pulse = Duration.milliseconds(650)
        var flash = Duration.milliseconds(850)
        var staleTurn = Duration.seconds(30 * 60)
        var retryRestore = Duration.seconds(8)
    }

    enum Status: String {
        case idle = "Ready"
        case working = "Codex is working · blue"
        case finished = "Reply finished · green"
        case identifying = "Identifying light…"
        case restoring = "Restoring light…"
    }

    @Published private(set) var status: Status = .idle
    @Published private(set) var message: String?
    @Published private(set) var selected: WiZBulb?
    @Published private(set) var enabled: Bool

    private enum Effect: Equatable {
        case blue, green(UUID), identify(UUID)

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

    private let bulbs: any LightControlling
    private let defaults: UserDefaults
    private let timing: Timing
    private let clock = ContinuousClock()
    private let recoveryKey = "originalBulbState"
    private var active = [HookEvent.Turn: ContinuousClock.Instant]()
    private var ignoredTurns = [HookEvent.Turn: ContinuousClock.Instant]()
    private var completion: Completion?
    private var identification: UUID?
    private var original: LightSnapshot?
    private var mustRelease = false
    private var applied: Effect?
    private var blocked: Effect?
    private var greenUntil: ContinuousClock.Instant?
    private var flashUntil: ContinuousClock.Instant?
    private var restoreAfter: ContinuousClock.Instant?
    private var restoreAttempts = 0
    private var pulseIndex = 0
    private var pending = false
    private var shuttingDown = false
    private var worker: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var expiration: Task<Void, Never>?
    private let brightness = [22, 23, 25, 28, 30, 32, 33, 32, 30, 28, 25, 23]

    init(bulbs: any LightControlling, defaults: UserDefaults = .standard, timing: Timing = Timing()) {
        self.bulbs = bulbs
        self.defaults = defaults
        self.timing = timing
        self.enabled = defaults.bool(forKey: "statusLightEnabled")
        self.selected = defaults.data(forKey: "selectedBulb").flatMap { try? JSONDecoder().decode(WiZBulb.self, from: $0) }
        self.original = defaults.data(forKey: recoveryKey).flatMap { try? JSONDecoder().decode(LightSnapshot.self, from: $0) }
        if original != nil { wake() }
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
            mustRelease = original != nil
            completion = nil
            identification = nil
            retry()
        }
    }

    func setEnabled(_ enabled: Bool) {
        guard self.enabled != enabled else { return }
        self.enabled = enabled
        defaults.set(enabled, forKey: "statusLightEnabled")
        if !enabled { mustRelease = original != nil }
        completion = nil
        identification = nil
        retry()
    }

    func identify() {
        guard canIdentify else { return }
        identification = UUID()
        retry()
    }

    func retry() {
        message = nil
        blocked = nil
        restoreAfter = nil
        wake()
    }

    func resetTurns() {
        mustRelease = original != nil
        active.removeAll()
        ignoredTurns.removeAll()
        completion = nil
        identification = nil
        expiration?.cancel()
        wake()
    }

    func receive(_ event: HookEvent) {
        guard !shuttingDown else { return }
        let now = clock.now
        ignoredTurns = ignoredTurns.filter { $0.value > now }
        switch event.kind {
        case .submitted:
            guard ignoredTurns[event.turn] == nil else { return }
            let isNew = active.updateValue(now.advanced(by: timing.staleTurn), forKey: event.turn) == nil
            completion = nil
            if enabled { identification = nil }
            if isNew { retry() }
        case .stopped:
            guard active.removeValue(forKey: event.turn) != nil else { return }
            if active.isEmpty && enabled && selected != nil && blocked != .blue {
                completion = Completion(turn: event.turn, readyAt: now.advanced(by: timing.settle))
            }
            wake()
        case .interrupted:
            ignoredTurns[event.turn] = now.advanced(by: timing.staleTurn)
            let wasActive = active.removeValue(forKey: event.turn) != nil
            if completion?.turn == event.turn { completion = nil; wake() }
            if wasActive && active.isEmpty {
                mustRelease = original != nil && applied?.isIdentification != true
                completion = nil
                wake()
            }
        }
        scheduleExpiration()
    }

    func shutdown() async {
        shuttingDown = true
        resetTurns()
        restoreAfter = nil
        restoreAttempts = 0
        while let current = worker { await current.value }
    }

    private var desired: Effect? {
        guard !shuttingDown, selected != nil else { return nil }
        if let identification { return .identify(identification) }
        guard enabled else { return nil }
        if !active.isEmpty { return .blue }
        if let completion { return .green(completion.id) }
        return nil
    }

    private func wake() {
        timer?.cancel()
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
        timer = Task { [weak self, clock] in
            do { try await clock.sleep(until: instant) } catch { return }
            self?.wake()
        }
    }

    private func scheduleExpiration() {
        expiration?.cancel()
        guard let next = active.values.min() else { return }
        expiration = Task { [weak self, clock] in
            do { try await clock.sleep(until: next) } catch { return }
            self?.expireTurns()
        }
    }

    private func expireTurns() {
        let now = clock.now
        for (turn, limit) in active where limit <= now {
            active.removeValue(forKey: turn)
            ignoredTurns[turn] = now.advanced(by: timing.staleTurn)
        }
        if active.isEmpty {
            completion = nil
            message = "Codex sent no end event within 30 minutes. The light is returning to its previous state."
            wake()
        }
        scheduleExpiration()
    }

    private func step() async {
        if let original, mustRestore(original) {
            await restore(original)
            return
        }
        guard let effect = desired, effect != blocked, let bulb = selected else {
            if original == nil { status = .idle }
            return
        }
        if case .green = effect, let completion, clock.now < completion.readyAt {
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
                guard desired == effect, selected?.id == bulb.id else { pending = true; return }
                // Record the snapshot before the first packet that can change the light.
                defaults.set(try JSONEncoder().encode(snapshot), forKey: recoveryKey)
                original = snapshot
            }
            guard let original else { return }
            applied = effect
            switch effect {
            case .blue:
                pulseIndex = 0
                try await bulbs.show(.blue, dimming: brightness[0], on: original.bulb)
                status = .working
            case .green:
                try await bulbs.show(.green, dimming: 30, on: original.bulb)
                greenUntil = clock.now.advanced(by: timing.green)
                status = .finished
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

    private func mustRestore(_ snapshot: LightSnapshot) -> Bool {
        guard !mustRelease, let next = desired, next != blocked, selected?.id == snapshot.bulb.id else { return true }
        return applied == nil || applied?.isIdentification == true && applied != next
    }

    private func continueEffect(_ effect: Effect) async {
        guard let original else { return }
        do {
            switch effect {
            case .blue:
                pulseIndex = (pulseIndex + 1) % brightness.count
                try await bulbs.dim(brightness[pulseIndex], on: original.bulb)
            case .green:
                if let greenUntil, clock.now >= greenUntil { completion = nil; pending = true; return }
            case .identify:
                if let flashUntil, clock.now >= flashUntil { identification = nil; pending = true; return }
            }
            if !pending { scheduleNext(for: effect) }
        } catch {
            effectFailed(effect, on: original.bulb, error: error)
        }
    }

    private func scheduleNext(for effect: Effect) {
        switch effect {
        case .blue: schedule(at: clock.now.advanced(by: timing.pulse))
        case .green: if let greenUntil { schedule(at: greenUntil) }
        case .identify: if let flashUntil { schedule(at: flashUntil) }
        }
    }

    private func effectFailed(_ effect: Effect, on bulb: WiZBulb, error: Error) {
        if selected?.id == bulb.id && !mustRelease && desired == effect {
            message = error.localizedDescription
            if case .identify = effect { identification = nil }
            if case .green = effect { completion = nil }
            blocked = effect
        }
        // Restore even if a command timed out after reaching the bulb.
        applied = nil
        pending = true
    }

    private func restore(_ snapshot: LightSnapshot) async {
        if let restoreAfter, clock.now < restoreAfter, !shuttingDown {
            schedule(at: restoreAfter)
            return
        }
        status = .restoring
        applied = nil
        do {
            try await bulbs.restore(snapshot)
            original = nil
            mustRelease = false
            defaults.removeObject(forKey: recoveryKey)
            restoreAfter = nil
            restoreAttempts = 0
            status = .idle
            pending = true
        } catch {
            message = "Couldn’t restore \(snapshot.bulb.label). \(error.localizedDescription)"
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
