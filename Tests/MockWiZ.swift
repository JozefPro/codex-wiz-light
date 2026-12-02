import Darwin
import Dispatch
import Foundation

final class MockWiZ: @unchecked Sendable {
    private let fd: Int32
    private let source: DispatchSourceRead
    private let lock = NSLock()
    private var storedPilot: Pilot
    private var storedMAC = "aabbccddeeff"
    private var writes = [Pilot]()
    private var acceptsWrites = true
    private let firstPilotReplyDelay: TimeInterval?
    private var sentFirstPilot = false
    let port: UInt16

    init(pilot: Pilot, firstPilotReplyDelay: TimeInterval? = nil) throws {
        storedPilot = pilot
        self.firstPilotReplyDelay = firstPilotReplyDelay
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { target in
                bind(fd, target, size) == 0 && getsockname(fd, target, &size) == 0
            }
        }
        guard result else { close(fd); throw POSIXError(.EADDRINUSE) }
        self.fd = fd
        port = UInt16(bigEndian: address.sin_port)
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "MockWiZ"))
        source.setCancelHandler { close(fd) }
        source.setEventHandler { [weak self] in self?.readPacket() }
        source.resume()
    }

    deinit { source.cancel() }

    var pilot: Pilot { lock.withLock { storedPilot } }
    var commands: [Pilot] { lock.withLock { writes } }
    func changeMAC() { lock.withLock { storedMAC = "123456789abc" } }
    func refuseWrites() { lock.withLock { acceptsWrites = false } }

    private func readPacket() {
        var bytes = [UInt8](repeating: 0, count: 8192)
        var client = sockaddr_in()
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let count = withUnsafeMutablePointer(to: &client) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                recvfrom(fd, &bytes, bytes.count, MSG_DONTWAIT, address, &size)
            }
        }
        guard count > 0,
              let request = try? JSONSerialization.jsonObject(with: Data(bytes.prefix(count))) as? [String: Any],
              let method = request["method"] as? String else { return }
        if method == "getPilot", let firstPilotReplyDelay {
            guard !sentFirstPilot else { return }
            sentFirstPilot = true
            Thread.sleep(forTimeInterval: firstPilotReplyDelay)
        }
        var reply: [String: Any] = ["method": method]
        reply["id"] = request["id"]
        reply["result"] = lock.withLock { response(method, request: request) }
        guard let data = try? JSONSerialization.data(withJSONObject: reply) else { return }
        withUnsafePointer(to: &client) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                _ = data.withUnsafeBytes { sendto(fd, $0.baseAddress, $0.count, 0, address, size) }
            }
        }
    }

    private func response(_ method: String, request: [String: Any]) -> [String: Any] {
        switch method {
        case "getPilot":
            var report = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(storedPilot))) as? [String: Any] ?? [:]
            report["mac"] = storedMAC
            return report
        case "getSystemConfig": return ["mac": storedMAC, "name": "Mock Lamp", "moduleName": "ESP_RGBCTW_01"]
        case "registration": return ["mac": storedMAC, "success": true]
        case "setPilot":
            guard let params = request["params"], let json = try? JSONSerialization.data(withJSONObject: params),
                  let command = try? JSONDecoder().decode(Pilot.self, from: json) else { return ["success": false] }
            writes.append(command)
            guard acceptsWrites else { return ["success": false] }
            if let state = command.state { storedPilot.state = state }
            if let dimming = command.dimming { storedPilot.dimming = dimming }
            if let scene = command.sceneId {
                clearColor()
                storedPilot.sceneId = scene
                storedPilot.speed = command.speed
            } else if let temp = command.temp {
                clearColor()
                storedPilot.temp = temp
                storedPilot.sceneId = 0
            } else if command.r != nil || command.c != nil || command.w != nil {
                clearColor()
                storedPilot.r = command.r
                storedPilot.g = command.g
                storedPilot.b = command.b
                storedPilot.c = command.c
                storedPilot.w = command.w
                storedPilot.sceneId = 0
            }
            return ["success": true]
        default: return [:]
        }
    }

    private func clearColor() {
        storedPilot.r = nil
        storedPilot.g = nil
        storedPilot.b = nil
        storedPilot.c = nil
        storedPilot.w = nil
        storedPilot.temp = nil
        storedPilot.speed = nil
    }
}

actor RecordingLights: LightControlling {
    private(set) var commands = [String]()
    private var refusesCapture = false
    private var refusesRestore = false
    private var dimFailures = 0
    private var dimDelay: Duration?
    private(set) var dimAttempts = 0
    private(set) var alertAttempts = 0
    private var alertDelay: Duration?

    func capture(_ bulb: WiZBulb, needsColor: Bool) async throws -> LightSnapshot {
        commands.append("capture \(bulb.label)")
        if refusesCapture { throw WiZError.notFound }
        return LightSnapshot(bulb: bulb, pilot: Pilot(state: false, dimming: 55, temp: 2700))
    }

    func show(_ color: Pilot.Color, dimming: Int, on bulb: WiZBulb) async throws {
        let name = color == .blue ? "blue" : (color == .green ? "green" : "custom")
        commands.append("\(name) \(bulb.label)")
    }

    func dim(_ brightness: Int, on bulb: WiZBulb) async throws {
        dimAttempts += 1
        if let dimDelay { try await Task.sleep(for: dimDelay) }
        if dimFailures > 0 {
            dimFailures -= 1
            throw WiZError.notFound
        }
    }

    func failDimming(_ attempts: Int) { dimFailures = attempts }
    func delayDimming(_ delay: Duration?) { dimDelay = delay }

    func flash(_ bulb: WiZBulb) async throws { commands.append("flash \(bulb.label)") }

    func setAlert(_ color: Pilot.Color?, brightness: Int, on bulb: WiZBulb) async throws {
        alertAttempts += 1
        if let alertDelay { try await Task.sleep(for: alertDelay) }
        try Task.checkCancellation()
        if let color {
            commands.append("alert \(color.red),\(color.green),\(color.blue) \(brightness)% \(bulb.label)")
        } else {
            commands.append("alert dark \(bulb.label)")
        }
    }

    func delayAlerts(_ delay: Duration) { alertDelay = delay }

    func restore(_ snapshot: LightSnapshot) async throws {
        commands.append("restore \(snapshot.bulb.label)")
        if refusesRestore { throw WiZError.notFound }
    }

    func refuseRestore() { refusesRestore = true }
    func refuseCapture() { refusesCapture = true }
    func allowRestore() { refusesRestore = false }
}
