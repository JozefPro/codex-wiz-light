import Foundation

// Read Codex's stdin to EOF. Keep only the event name and correlation IDs.
let input = FileHandle.standardInput
let limit = 8 * 1024 * 1024
var payload = Data()
var oversized = false
while let chunk = try? input.read(upToCount: 65_536), !chunk.isEmpty {
    if oversized || payload.count + chunk.count > limit {
        oversized = true
        payload.removeAll(keepingCapacity: false)
    } else {
        payload.append(chunk)
    }
}
let originator = ProcessInfo.processInfo.environment["CODEX_INTERNAL_ORIGINATOR_OVERRIDE"]
let client: String
switch originator {
case "codex_vscode": client = "vscode"
case "Codex": client = "desktop"
case "codex_work_desktop": client = "work"
default: client = "unidentified client"
}
if !oversized, let event = HookEvent.fromCodex(payload, originator: originator, submissionID: UUID().uuidString) {
    HookTrace.record("helper received", event: event, detail: client)
    let sent = HookSocketAddress.currentUser.send(event)
    HookTrace.record(sent ? "helper sent" : "helper delivery failed", event: event, detail: client)
} else {
    HookTrace.record("helper ignored input", detail: client)
}
// A neutral result for every hook, including when the listener is closed.
print("{}")
