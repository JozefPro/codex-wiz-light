import Foundation

actor WiZClient: LightControlling {
    private let udp: WiZUDP
    private var discoveredAddresses = [String: String]()

    init(udp: WiZUDP = WiZUDP()) { self.udp = udp }

    func findLights() async throws -> [WiZBulb] {
        let packets = try await udp.scan()
        let byAddress = Dictionary(grouping: packets, by: \.ip)
        let bulbs = await withTaskGroup(of: WiZBulb.self) { group in
            for (ip, packets) in byAddress {
                let found = packets.compactMap { $0.reply.result }
                let udp = self.udp
                group.addTask {
                    let config = try? await udp.request("getSystemConfig", to: ip)
                    return Self.info(ip: ip, fields: [config].compactMap { $0 } + found)
                }
            }
            var results = [WiZBulb]()
            for await bulb in group { results.append(bulb) }
            return results
        }
        var unique = [String: WiZBulb]()
        for bulb in bulbs.sorted(by: { $0.address < $1.address }) {
            unique[bulb.id] = bulb
            if let mac = bulb.mac { discoveredAddresses[mac] = bulb.address }
        }
        return unique.values.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
    }

    func inspect(_ address: String) async throws -> WiZBulb {
        let ip = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard WiZUDP.validLocalAddress(ip) else { throw WiZError.invalidIP }
        let pilot = try await udp.request("getPilot", to: ip)
        let config = try? await udp.request("getSystemConfig", to: ip)
        let bulb = Self.info(ip: ip, fields: [pilot] + [config].compactMap { $0 })
        if let mac = bulb.mac { discoveredAddresses[mac] = ip }
        return bulb
    }

    func capture(_ bulb: WiZBulb, needsColor: Bool) async throws -> LightSnapshot {
        if needsColor && bulb.supportsColor == false { throw WiZError.noColor }
        let (ip, pilot) = try await verifiedPilot(bulb)
        guard pilot.state != nil else { throw WiZError.unreadable }
        guard pilot.dimming != nil || pilot.temp != nil || pilot.r != nil || pilot.sceneId.map({ $0 > 0 }) == true else {
            throw WiZError.noLight
        }
        var resolved = bulb
        resolved.address = ip
        return LightSnapshot(bulb: resolved, pilot: pilot)
    }

    func show(_ color: Pilot.Color, dimming: Int, on bulb: WiZBulb) async throws {
        let (ip, _) = try await verifiedPilot(bulb)
        try await set(Pilot.color(color, dimming: dimming), to: ip)
        try await Task.sleep(for: .milliseconds(180))
        let visible: WiZUDP.Fields
        do {
            visible = try await udp.request("getPilot", to: ip)
        } catch WiZError.notFound {
            // setPilot already returned success, and its target was verified.
            // A lost readback must not end a confirmed effect early.
            HookTrace.record("WiZ color readback timed out after acknowledgement")
            return
        }
        if let mac = WiZBulb.macAddress(visible.mac), let expected = bulb.mac, mac != expected {
            throw WiZError.changedIdentity
        }
        guard visible.pilot.shows(color) else { throw WiZError.noColor }
    }

    func dim(_ brightness: Int, on bulb: WiZBulb) async throws {
        let (ip, _) = try await verifiedPilot(bulb)
        try await set(Pilot(dimming: brightness), to: ip)
    }

    func flash(_ bulb: WiZBulb) async throws {
        let (ip, original) = try await verifiedPilot(bulb)
        // Change brightness and power only, so this also identifies tunable white bulbs.
        let brightness = original.state == true && (original.dimming ?? 0) >= 55 ? 10 : 85
        try await set(Pilot(state: true, dimming: brightness), to: ip)
    }

    func setAlert(_ color: Pilot.Color?, brightness: Int, on bulb: WiZBulb) async throws {
        let (ip, _) = try await verifiedPilot(bulb)
        let pilot = color.map { Pilot.color($0, dimming: brightness) } ?? Pilot(state: false)
        try await set(pilot, to: ip)
    }

    func restore(_ snapshot: LightSnapshot) async throws {
        let (ip, _) = try await verifiedPilot(snapshot.bulb)
        let original = snapshot.pilot
        if original.state == false {
            var mode = original.restoration
            mode.state = nil
            let hasSettings = mode != Pilot()
            do {
                if hasSettings { try await set(mode, to: ip) }
            } catch {
                // Still try to switch an originally dark bulb off if restoring its mode failed.
                let (currentIP, _) = try await verifiedPilot(snapshot.bulb)
                try await set(Pilot(state: false), to: currentIP)
                throw error
            }
            let (currentIP, _) = try await verifiedPilot(snapshot.bulb)
            try await set(Pilot(state: false), to: currentIP)
        } else {
            try await set(original.restoration, to: ip)
        }
    }

    private func set(_ pilot: Pilot, to ip: String) async throws {
        do {
            let result = try await udp.request("setPilot", to: ip, pilot: pilot)
            guard result.success == true else { throw WiZError.rejected }
            HookTrace.record("WiZ setPilot acknowledged")
        } catch {
            HookTrace.record("WiZ setPilot unacknowledged")
            throw error
        }
    }

    private func verifiedPilot(_ bulb: WiZBulb) async throws -> (String, Pilot) {
        guard let expected = bulb.mac else {
            return (bulb.address, try await udp.request("getPilot", to: bulb.address).pilot)
        }
        let preferredIP = discoveredAddresses[expected] ?? bulb.address
        do { return (preferredIP, try await verify(expected, at: preferredIP)) }
        catch let initial as WiZError {
            if initial == .denied { throw initial }
            _ = try await findLights()
            guard let updated = discoveredAddresses[expected] else { throw initial }
            return (updated, try await verify(expected, at: updated))
        }
    }

    private func verify(_ mac: String, at ip: String) async throws -> Pilot {
        let report = try await udp.request("getPilot", to: ip)
        var reported = WiZBulb.macAddress(report.mac)
        if reported == nil {
            reported = WiZBulb.macAddress(try await udp.request("getSystemConfig", to: ip).mac)
        }
        guard reported == mac else { throw WiZError.changedIdentity }
        return report.pilot
    }

    private static func info(ip: String, fields: [WiZUDP.Fields]) -> WiZBulb {
        let mac = fields.compactMap { WiZBulb.macAddress($0.mac) }.first
        let name = fields.compactMap(\.friendlyName).first
        let model = fields.compactMap(\.moduleName).first?.uppercased()
        let modelType = model?.split(separator: "_").dropFirst().first.map(String.init) ?? model
        let supportsColor: Bool?
        if modelType?.contains("RGB") == true { supportsColor = true }
        else if let modelType, ["TW", "DW", "SH", "DIM", "SOCKET", "PLUG"].contains(where: { modelType.hasPrefix($0) }) {
            supportsColor = false
        } else if fields.contains(where: { $0.pilot.r != nil && $0.pilot.g != nil && $0.pilot.b != nil }) {
            supportsColor = true
        } else { supportsColor = nil }
        return WiZBulb(address: ip, mac: mac, name: name, supportsColor: supportsColor)
    }
}
