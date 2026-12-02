import Darwin
import Foundation

struct HookInstaller: Sendable {
    let codexHome: URL
    let supportDirectory: URL
    let bundledHelper: URL

    static func forCurrentUser() -> Self {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let override = ProcessInfo.processInfo.environment["CODEX_HOME"]
        let codexHome = override.flatMap { path in
            path.isEmpty ? nil : URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        } ?? home.appendingPathComponent(".codex", isDirectory: true)
        return Self(
            codexHome: codexHome,
            // Keep the installed command unchanged so existing hooks and approvals still work.
            supportDirectory: home.appendingPathComponent("Library/Application Support/Codex Light", isDirectory: true),
            bundledHelper: Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/codex-light-hook")
        )
    }

    var configuration: URL { codexHome.appendingPathComponent("hooks.json") }
    var installedHelper: URL { supportDirectory.appendingPathComponent("codex-light-hook") }

    // The fallback drains stdin for already-open Codex threads that cached a removed hook.
    var command: String {
        "\(Self.quote(installedHelper.path)) 2>/dev/null || { /bin/cat >/dev/null; /usr/bin/printf '{}\\n'; }"
    }

    enum Status: Sendable {
        case disconnected, partial, connected
    }

    private struct Registration {
        let kind: HookEvent.Kind
        let matcher: String?

        func matches(_ group: [String: Any]) -> Bool {
            matcher == nil || group["matcher"] as? String == matcher
        }
    }

    private static let registrations = HookEvent.Kind.allCases.flatMap { kind -> [Registration] in
        if kind == .question {
            return [HookEvent.Kind.blockingQuestionTool, HookEvent.Kind.asyncQuestionTool].map {
                Registration(kind: kind, matcher: "^" + $0 + "$")
            }
        }
        if kind == .questionAnswered {
            return [Registration(kind: kind, matcher: "^" + HookEvent.Kind.blockingQuestionTool + "$")]
        }
        return [Registration(kind: kind, matcher: nil)]
    }

    func status() throws -> Status {
        let document = try readConfiguration()
        let count = Self.registrations.count { contains($0, in: document) }
        if count == 0 { return .disconnected }
        return count == Self.registrations.count && FileManager.default.isExecutableFile(atPath: installedHelper.path)
            ? .connected : .partial
    }

    func refresh() throws -> Status {
        let document = try readConfiguration()
        let legacy = Self.registrations.filter { !$0.kind.requiresRequestID }
        if legacy.allSatisfy({ contains($0, in: document) }),
           FileManager.default.isExecutableFile(atPath: installedHelper.path) {
            try install(in: document)
        }
        return try status()
    }

    func install() throws {
        try install(in: readConfiguration())
    }

    private func install(in existing: Document) throws {
        var document = existing
        var changed = false
        for registration in Self.registrations where !contains(registration, in: document) {
            let handler: [String: Any] = ["type": "command", "command": command, "timeout": 3]
            var group: [String: Any] = ["hooks": [handler]]
            if let matcher = registration.matcher { group["matcher"] = matcher }
            document.hooks[registration.kind.rawValue, default: []].append(group)
            changed = true
        }

        try updateHelper()
        if changed { try writeConfiguration(document) }
    }

    func updateHelper() throws {
        let files = FileManager.default
        let helper = try Data(contentsOf: bundledHelper)
        try files.createDirectory(at: supportDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if (try? Data(contentsOf: installedHelper)) != helper {
            try helper.write(to: installedHelper, options: .atomic)
        }
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: installedHelper.path)
    }

    func disconnect() throws {
        var document = try readConfiguration()
        var changed = false
        for kind in HookEvent.Kind.allCases {
            let event = kind.rawValue
            guard let groups = document.hooks[event] else { continue }
            let registrations = Self.registrations.filter { $0.kind == kind }
            var remainingGroups = [[String: Any]]()
            for var group in groups {
                if registrations.contains(where: { $0.matches(group) }), let handlers = group["hooks"] as? [[String: Any]] {
                    let remainingHandlers = handlers.filter { !owns($0) }
                    if remainingHandlers.count != handlers.count {
                        changed = true
                        if remainingHandlers.isEmpty && group.keys.allSatisfy({ $0 == "hooks" || $0 == "matcher" }) {
                            continue
                        }
                        group["hooks"] = remainingHandlers
                    }
                }
                remainingGroups.append(group)
            }
            document.hooks[event] = remainingGroups.isEmpty && !groups.isEmpty ? nil : remainingGroups
        }
        if changed { try writeConfiguration(document) }
        if FileManager.default.fileExists(atPath: installedHelper.path) {
            try FileManager.default.removeItem(at: installedHelper)
        }
    }

    private func contains(_ registration: Registration, in document: Document) -> Bool {
        document.hooks[registration.kind.rawValue]?.contains { group in
            registration.matches(group) && (group["hooks"] as? [[String: Any]])?.contains(where: owns) == true
        } == true
    }

    private func owns(_ handler: [String: Any]) -> Bool {
        handler["type"] as? String == "command" && handler["command"] as? String == command
    }

    private struct Document {
        var root: [String: Any] = [:]
        var hooks: [String: [[String: Any]]] = [:]
        var original: Data?
    }

    private func readConfiguration() throws -> Document {
        guard let data = try readFile() else { return Document() }
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw SetupError.invalid(configuration.path)
        }
        var hooks: [String: [[String: Any]]] = [:]
        if let existing = root["hooks"] {
            guard let events = existing as? [String: [[String: Any]]] else {
                throw SetupError.invalid(configuration.path)
            }
            hooks = events
        }
        return Document(root: root, hooks: hooks, original: data)
    }

    private func readFile() throws -> Data? {
        do { return try Data(contentsOf: configuration) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            var info = stat()
            if lstat(configuration.path, &info) == 0 { throw error }
            return nil
        }
    }

    private func writeConfiguration(_ document: Document) throws {
        var root = document.root
        root["hooks"] = document.hooks
        var contents = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        contents.append(10)
        try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard try readFile() == document.original else { throw SetupError.changed }
        let target = configuration.resolvingSymlinksInPath()
        try contents.write(to: target, options: .atomic)
    }

    private static func quote(_ argument: String) -> String {
        "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private enum SetupError: LocalizedError {
        case invalid(String), changed
        var errorDescription: String? {
            switch self {
            case .invalid(let path): return "Codex WiZ Light could not read the hook configuration at \(path). Open it from Finder and correct its JSON, then try again."
            case .changed: return "The Codex hook configuration changed during setup. Try again."
            }
        }
    }
}
