import Foundation

struct WiZBulb: Codable, Identifiable, Hashable, Sendable {
    var address: String
    let mac: String?
    var name: String?
    var supportsColor: Bool?

    var id: String { mac ?? "ip:\(address)" }
    var label: String { name ?? mac.map(Self.formattedMAC) ?? address }
    var detail: String { mac.map { "\(Self.formattedMAC($0)) · \(address)" } ?? address }

    static func macAddress(_ value: String?) -> String? {
        guard let value else { return nil }
        let normalized = value.lowercased().filter { $0 != ":" && $0 != "-" }
        guard normalized.utf8.count == 12, normalized != "000000000000", normalized != "ffffffffffff",
              normalized.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return normalized
    }

    private static func formattedMAC(_ value: String) -> String {
        let bytes = Array(value.uppercased())
        return stride(from: 0, to: bytes.count, by: 2).map { String(bytes[$0..<min($0 + 2, bytes.count)]) }.joined(separator: ":")
    }
}

struct Pilot: Codable, Equatable, Sendable {
    var state: Bool? = nil
    var dimming: Int? = nil
    var sceneId: Int? = nil
    var speed: Int? = nil
    var temp: Int? = nil
    var r: Int? = nil
    var g: Int? = nil
    var b: Int? = nil
    var c: Int? = nil
    var w: Int? = nil
    var ratio: Int? = nil

    var restoration: Pilot {
        var values = Pilot(state: true, dimming: dimming, ratio: ratio)
        if let sceneId, sceneId > 0 {
            values.sceneId = sceneId
            values.speed = speed
        } else if let temp, temp > 0, !hasRGB {
            values.temp = temp
        } else {
            values.r = r
            values.g = g
            values.b = b
            values.c = c
            values.w = w
        }
        return values
    }

    private var hasRGB: Bool { (r ?? 0) > 0 || (g ?? 0) > 0 || (b ?? 0) > 0 }

    struct Color: Codable, Equatable, Sendable {
        let red: Int
        let green: Int
        let blue: Int

        static let blue = Self(red: 0, green: 0, blue: 255)
        static let green = Self(red: 0, green: 255, blue: 0)

        var valid: Bool {
            channels.allSatisfy { (0...255).contains($0) } && peak >= 10
        }

        private var channels: [Int] { [red, green, blue] }
        private var peak: Int { max(red, green, blue) }

        func resembles(_ expected: Self) -> Bool {
            guard peak > 0, expected.peak > 0 else { return false }
            return zip(channels, expected.channels).allSatisfy { actual, target in
                abs(Double(actual) / Double(peak) - Double(target) / Double(expected.peak)) <= 0.22
            }
        }
    }

    static func color(_ color: Color, dimming: Int) -> Pilot {
        Pilot(state: true, dimming: dimming, r: color.red, g: color.green, b: color.blue, c: 0, w: 0)
    }

    func shows(_ color: Color) -> Bool {
        guard state == true, let r, let g, let b else { return false }
        return Color(red: r, green: g, blue: b).resembles(color)
    }

}

struct LightSnapshot: Codable, Equatable, Sendable {
    let bulb: WiZBulb
    let pilot: Pilot
}

protocol LightControlling: Sendable {
    func capture(_ bulb: WiZBulb, needsColor: Bool) async throws -> LightSnapshot
    func show(_ color: Pilot.Color, dimming: Int, on bulb: WiZBulb) async throws
    func dim(_ brightness: Int, on bulb: WiZBulb) async throws
    func flash(_ bulb: WiZBulb) async throws
    func setAlert(_ color: Pilot.Color?, brightness: Int, on bulb: WiZBulb) async throws
    func restore(_ snapshot: LightSnapshot) async throws
}

enum WiZError: LocalizedError {
    case invalidIP, notFound, denied, rejected, noColor, noLight, unreadable, changedIdentity

    var errorDescription: String? {
        switch self {
        case .invalidIP: return "Enter the bulb’s local IPv4 address, such as 192.168.1.20."
        case .notFound: return "The bulb did not answer. Check that it has power, is on the same network, and allows local communication. If “Only verified controls” is on, this app cannot send those controls."
        case .denied: return "Allow Codex WiZ Light in System Settings → Privacy & Security → Local Network, then try again."
        case .rejected: return "The bulb declined the command. Check WiZ → Settings → Security. Codex WiZ Light does not support “Only verified controls.”"
        case .noColor: return "This light did not show RGB color. Select a WiZ color bulb for status effects."
        case .noLight: return "This WiZ device does not report light brightness. Select a WiZ bulb."
        case .unreadable: return "The bulb did not report a power state. Check local communication in the WiZ app."
        case .changedIdentity: return "The selected bulb’s address now belongs to a different device. Use Find Lights to find it again."
        }
    }
}
