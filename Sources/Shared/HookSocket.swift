import Darwin
import Dispatch
import Foundation

struct HookSocketAddress: Sendable {
    let directory: String
    var socketPath: String { directory + "/events" }

    static var currentUser: Self {
        Self(directory: "/tmp/codex-light-\(getuid())")
    }

    func checkDirectory(create: Bool) throws {
        if create && mkdir(directory, 0o700) != 0 && errno != EEXIST {
            throw SocketError.unavailable
        }
        var info = stat()
        guard lstat(directory, &info) == 0, info.st_uid == getuid(),
              info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o077 == 0 else {
            throw SocketError.unavailable
        }
    }

    func withAddress<T>(_ body: (UnsafePointer<sockaddr>, socklen_t) -> T) throws -> T {
        var address = sockaddr_un()
        let bytes = Array(socketPath.utf8CString)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count <= capacity else { throw SocketError.unavailable }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size - capacity + bytes.count)
        let size = socklen_t(address.sun_len)
        bytes.withUnsafeBytes { source in
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyMemory(from: source) }
        }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, size) }
        }
    }

    @discardableResult
    func send(_ event: HookEvent) -> Bool {
        guard event.isValid, (try? checkDirectory(create: false)) != nil,
              let payload = try? JSONEncoder().encode(event) else { return false }
        let fd = socket(AF_UNIX, SOCK_DGRAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        for attempt in 0..<4 {
            let count = try? withAddress { address, length in
                payload.withUnsafeBytes { sendto(fd, $0.baseAddress, $0.count, MSG_DONTWAIT, address, length) }
            }
            if count == payload.count { return true }
            guard count == -1, [EINTR, EAGAIN, ENOBUFS].contains(errno), attempt < 3 else { return false }
            usleep(10_000)
        }
        return false
    }

    enum SocketError: LocalizedError {
        case unavailable
        var errorDescription: String? { "The local hook listener could not start. Quit any other copy of Codex WiZ Light and reopen this app." }
    }
}

final class HookListener {
    private let source: DispatchSourceRead
    private let address: HookSocketAddress

    init(address: HookSocketAddress = .currentUser, receive: @escaping @Sendable (HookEvent) -> Void) throws {
        try address.checkDirectory(create: true)
        let lock = open(address.directory + "/listener.lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw HookSocketAddress.SocketError.unavailable }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            close(lock)
            throw HookSocketAddress.SocketError.unavailable
        }
        let fd = socket(AF_UNIX, SOCK_DGRAM, 0)
        do {
            guard fd >= 0, fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else {
                throw HookSocketAddress.SocketError.unavailable
            }
            unlink(address.socketPath)
            guard try address.withAddress({ bind(fd, $0, $1) }) == 0 else {
                throw HookSocketAddress.SocketError.unavailable
            }
        } catch {
            if fd >= 0 { close(fd) }
            close(lock)
            throw error
        }
        self.address = address
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler {
            var buffer = [UInt8](repeating: 0, count: 1024)
            // Process a bounded batch so bursts cannot starve the UI.
            for _ in 0..<64 {
                let count = buffer.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
                if count <= 0 { break }
                if count < buffer.count,
                   let event = try? JSONDecoder().decode(HookEvent.self, from: Data(buffer.prefix(count))),
                   event.isValid {
                    receive(event)
                }
            }
        }
        source.setCancelHandler {
            close(fd)
            close(lock)
        }
        source.resume()
    }

    deinit {
        unlink(address.socketPath)
        source.cancel()
    }
}


// Opt in by creating a private diagnostics.log in the listener directory.
// Never record raw hook input, commands, network addresses, or bulb state.
enum HookTrace {
    static func record(_ stage: String, event: HookEvent? = nil, detail: String = "") {
        let address = HookSocketAddress.currentUser
        let path = address.directory + "/diagnostics.log"
        guard access(path, F_OK) == 0, (try? address.checkDirectory(create: false)) != nil else { return }
        let fd = open(path, O_WRONLY | O_APPEND | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG,
              info.st_mode & 0o077 == 0, info.st_size < 2_000_000 else { return }
        var line = "\(Date().timeIntervalSince1970) \(stage)"
        if let event, event.isValid {
            line += " \(event.kind.rawValue) session=\(event.sessionID) turn=\(event.turnID)"
            if let requestID = event.requestID { line += " request=\(requestID)" }
            if let submissionID = event.submissionID { line += " submission=\(submissionID)" }
        }
        if !detail.isEmpty { line += " \(detail)" }
        line += "\n"
        _ = line.utf8CString.withUnsafeBufferPointer { Darwin.write(fd, $0.baseAddress, $0.count - 1) }
    }
}
