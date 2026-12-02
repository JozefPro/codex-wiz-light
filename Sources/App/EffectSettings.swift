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
    var inputAlertEnabled = true
    var inputAlertColor = Pilot.Color.blue
    var inputAlertBrightness = 100

    init() {}

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        workingColor = try values.decode(Pilot.Color.self, forKey: .workingColor)
        workingBrightness = try values.decode(Int.self, forKey: .workingBrightness)
        pulsePeriod = try values.decode(Double.self, forKey: .pulsePeriod)
        finishedColor = try values.decode(Pilot.Color.self, forKey: .finishedColor)
        finishedBrightness = try values.decode(Int.self, forKey: .finishedBrightness)
        holdSeconds = try values.decode(Int.self, forKey: .holdSeconds)
        inputAlertEnabled = try values.decodeIfPresent(Bool.self, forKey: .inputAlertEnabled) ?? inputAlertEnabled
        inputAlertColor = try values.decodeIfPresent(Pilot.Color.self, forKey: .inputAlertColor) ?? inputAlertColor
        inputAlertBrightness = try values.decodeIfPresent(Int.self, forKey: .inputAlertBrightness) ?? inputAlertBrightness
    }

    var validated: Self {
        var settings = self
        if !workingColor.valid { settings.workingColor = Self.defaults.workingColor }
        if !finishedColor.valid { settings.finishedColor = Self.defaults.finishedColor }
        if !inputAlertColor.valid { settings.inputAlertColor = Self.defaults.inputAlertColor }
        settings.workingBrightness = workingBrightness.clamped(to: Self.brightnessRange)
        settings.finishedBrightness = finishedBrightness.clamped(to: Self.brightnessRange)
        settings.inputAlertBrightness = inputAlertBrightness.clamped(to: Self.brightnessRange)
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
