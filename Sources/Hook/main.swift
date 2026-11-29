import Foundation

// Read Codex's stdin to EOF. Keep only the event name and turn identifiers.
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
if !oversized, let event = HookEvent.fromCodex(payload) {
    HookSocketAddress.currentUser.send(event)
}
// A neutral result for every hook, including when the listener is closed.
print("{}")
