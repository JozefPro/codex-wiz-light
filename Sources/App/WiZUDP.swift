import Darwin
import Dispatch
import Foundation
import os

struct WiZUDP: Sendable {
    var port: UInt16 = 38899
    var requestTimeout: UInt64 = 1_500 // milliseconds
    var discoveryTimeout: UInt64 = 1_400
    var discoveryAddresses: [String]? = nil

    struct Fields: Decodable, Sendable {
        let mac: String?
        let name: String?
        let deviceName: String?
        let lightName: String?
        let moduleName: String?
        let success: Bool?
        let pilot: Pilot

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            mac = try? fields.decode(String.self, forKey: .mac)
            name = try? fields.decode(String.self, forKey: .name)
            deviceName = try? fields.decode(String.self, forKey: .deviceName)
            lightName = try? fields.decode(String.self, forKey: .lightName)
            moduleName = try? fields.decode(String.self, forKey: .moduleName)
            success = try? fields.decode(Bool.self, forKey: .success)
            pilot = try Pilot(from: decoder)
        }

        var friendlyName: String? {
            [name, deviceName, lightName].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
        }

        private enum CodingKeys: String, CodingKey {
            case mac, name, deviceName, lightName, moduleName, success
        }
    }

    struct Reply: Decodable, Sendable {
        let method: String
        let id: Int?
        let result: Fields?
    }

    struct Packet: Sendable {
        let ip: String
        let reply: Reply
    }

    func request(_ method: String, to ip: String, pilot: Pilot? = nil) async throws -> Fields {
        let id = Int.random(in: 1...1_000_000_000)
        let data = try JSONEncoder().encode(Command(method: method, id: id, params: pilot))
        let matches: @Sendable (Packet) -> Bool = {
            $0.ip == ip && $0.reply.method == method && ($0.reply.id == nil || $0.reply.id == id)
        }
        let resendAfter = max(1, requestTimeout * 3 / 5)
        let packets = try await exchange([(ip, data)], window: requestTimeout, broadcast: false,
                                         resendAfter: resendAfter, matches: matches)
        guard let reply = packets.first?.reply else {
            HookTrace.record("WiZ reply timed out", detail: method)
            throw WiZError.notFound
        }
        guard let result = reply.result else { throw WiZError.rejected }
        return result
    }

    func scan() async throws -> [Packet] {
        var destinations = discoveryAddresses ?? Self.broadcastAddresses()
        if discoveryAddresses == nil { destinations.append("255.255.255.255") }
        let probe = Data(#"{"method":"getPilot"}"#.utf8)
        let registration = Data(#"{"method":"registration","params":{"phoneMac":"AAAAAAAAAAAA","register":false,"phoneIp":"1.2.3.4","id":"1"}}"#.utf8)
        let messages = Set(destinations).flatMap { [($0, probe), ($0, registration)] }
        return try await exchange(messages, window: discoveryTimeout, broadcast: true) {
            ["getPilot", "registration"].contains($0.reply.method) && $0.reply.result != nil
        }
    }

    private struct Command: Encodable {
        let method: String
        let id: Int
        let params: Pilot?
    }

    private func exchange(_ outgoing: [(String, Data)], window: UInt64, broadcast: Bool,
                          resendAfter: UInt64? = nil, matches: @escaping @Sendable (Packet) -> Bool) async throws -> [Packet] {
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result {
                        try transact(outgoing, window: window, broadcast: broadcast, resendAfter: resendAfter,
                                     cancelled: cancelled, matches: matches)
                    })
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    private func transact(_ outgoing: [(String, Data)], window: UInt64, broadcast: Bool,
                          resendAfter: UInt64?, cancelled: OSAllocatedUnfairLock<Bool>,
                          matches: (Packet) -> Bool) throws -> [Packet] {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw Self.networkError() }
        defer { close(fd) }
        if broadcast {
            var enabled: Int32 = 1
            guard setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                throw Self.networkError()
            }
            // Older bulbs send registration replies to 38899. An ephemeral port still works
            // for getPilot if another local integration is already using the WiZ port.
            if discoveryAddresses == nil, var local = endpoint("0.0.0.0", port: port) {
                _ = Self.withSocketAddress(&local) { bind(fd, $0, $1) }
            }
        }
        func transmit() throws {
            var sent = false
            var sendError: WiZError = .notFound
            for (ip, data) in outgoing {
                guard let target = endpoint(ip, port: port) else { continue }
                let count = try cancelled.withLock { cancelled in
                    if cancelled { throw CancellationError() }
                    var target = target
                    return Self.withSocketAddress(&target) { address, length in
                        data.withUnsafeBytes { sendto(fd, $0.baseAddress, $0.count, MSG_DONTWAIT, address, length) }
                    }
                }
                if count == data.count { sent = true }
                else if Self.networkError() == .denied { sendError = .denied }
            }
            guard sent else { throw sendError }
        }
        try transmit()

        let start = DispatchTime.now().uptimeNanoseconds
        let deadline = start + window * 1_000_000
        var resend = resendAfter.map { start + $0 * 1_000_000 }
        let decoder = JSONDecoder()
        var replies = [Packet]()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if cancelled.withLock({ $0 }) { throw CancellationError() }
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else { break }
            if let due = resend, now >= due {
                // Retain the source port so an in-flight reply to the first send
                // is still accepted after the retry.
                try? transmit()
                resend = nil
            }
            let nextWake = min(deadline, resend ?? deadline)
            let remaining = Int32((nextWake - now + 999_999) / 1_000_000)
            var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&event, 1, min(remaining, 25))
            if ready == 0 { continue }
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0 else { throw Self.networkError() }
            var sender = sockaddr_in()
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &sender) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                    buffer.withUnsafeMutableBytes { recvfrom(fd, $0.baseAddress, $0.count, MSG_DONTWAIT, address, &size) }
                }
            }
            guard count > 0, count < buffer.count, let ip = Self.string(sender.sin_addr),
                  let reply = try? decoder.decode(Reply.self, from: Data(buffer.prefix(count))) else { continue }
            let packet = Packet(ip: ip, reply: reply)
            guard matches(packet) else { continue }
            replies.append(packet)
            if !broadcast || replies.count == 256 { break }
        }
        return replies
    }

    static func validLocalAddress(_ ip: String) -> Bool {
        var address = in_addr()
        guard inet_pton(AF_INET, ip, &address) == 1 else { return false }
        let value = UInt32(bigEndian: address.s_addr)
        let first = value >> 24
        let second = (value >> 16) & 255
        guard first > 0, first < 224, !broadcastAddresses().contains(ip) else { return false }
        return first == 10 || first == 127 || (first == 169 && second == 254)
            || (first == 172 && (16...31).contains(second)) || (first == 192 && second == 168)
            || (first == 100 && (64...127).contains(second))
            || localSubnets().contains { value & $0.mask == $0.ip & $0.mask }
    }

    private static func broadcastAddresses() -> [String] {
        localSubnets().compactMap { string(in_addr(s_addr: ($0.ip | ~$0.mask).bigEndian)) }
    }

    private static func localSubnets() -> [(ip: UInt32, mask: UInt32)] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let list else { return [] }
        defer { freeifaddrs(list) }
        var subnets = [(UInt32, UInt32)]()
        var next: UnsafeMutablePointer<ifaddrs>? = list
        while let item = next?.pointee {
            next = item.ifa_next
            let required = UInt32(IFF_UP | IFF_BROADCAST)
            guard item.ifa_flags & required == required, let addr = item.ifa_addr, let mask = item.ifa_netmask,
                  addr.pointee.sa_family == AF_INET, mask.pointee.sa_family == AF_INET else { continue }
            let ip = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let networkMask = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            subnets.append((UInt32(bigEndian: ip), UInt32(bigEndian: networkMask)))
        }
        return subnets
    }

    private func endpoint(_ ip: String, port: UInt16) -> sockaddr_in? {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        guard inet_pton(AF_INET, ip, &address.sin_addr) == 1 else { return nil }
        return address
    }

    private static func withSocketAddress<T>(_ address: inout sockaddr_in,
                                             _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
    }

    private static func string(_ ip: in_addr) -> String? {
        var ip = ip
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &ip, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    private static func networkError() -> WiZError {
        errno == EACCES || errno == EPERM ? .denied : .notFound
    }
}
