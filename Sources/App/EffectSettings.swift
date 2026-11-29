import Foundation

struct EffectSettings: Codable, Equatable, Sendable {
    static let brightnessRange = 10...100
    static let pulseRange = 3.0...30.0
    static let holdRange = 1...300
    static let defaults = Self()

    var workingColor = Pilot.Color.blue
    var workingBrightness = 33
    var pulsePeriod = 7.8
    var finishedColor = Pilot.Color.green
    var finishedBrightness = 30
    var holdSeconds = 30

    var validated: Self {
        var settings = self
        if !workingColor.valid { settings.workingColor = Self.defaults.workingColor }
        if !finishedColor.valid { settings.finishedColor = Self.defaults.finishedColor }
        settings.workingBrightness = workingBrightness.clamped(to: Self.brightnessRange)
        settings.finishedBrightness = finishedBrightness.clamped(to: Self.brightnessRange)
        settings.pulsePeriod = pulsePeriod.isFinite ? pulsePeriod.clamped(to: Self.pulseRange) : Self.defaults.pulsePeriod
        settings.holdSeconds = holdSeconds.clamped(to: Self.holdRange)
        return settings
    }

    func workingBrightness(at step: Int) -> Int {
        let low = max(Self.brightnessRange.lowerBound, Int((Double(workingBrightness) * 2 / 3).rounded()))
        let fraction = (1 - cos(Double(step) * .pi / 6)) / 2
        return low + Int((Double(workingBrightness - low) * fraction).rounded())
    }
}

private extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
