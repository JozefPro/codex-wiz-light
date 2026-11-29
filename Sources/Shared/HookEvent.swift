import Foundation

struct HookEvent: Codable, Sendable, Equatable {
    enum Kind: String, Codable, Sendable, CaseIterable {
        case submitted = "UserPromptSubmit"
        case stopped = "Stop"
        case interrupted = "Interrupt"
    }

    struct Turn: Hashable, Sendable {
        let session: String
        let id: String
    }

    let kind: Kind
    let sessionID: String
    let turnID: String

    var turn: Turn { Turn(session: sessionID, id: turnID) }
    var isValid: Bool { Self.validID(sessionID) && Self.validID(turnID) }

    private static func validID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 200 && id.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                || $0 == 45 || $0 == 95 || $0 == 46 || $0 == 58
        }
    }

    static func fromCodex(_ data: Data) -> HookEvent? {
        guard let input = try? JSONDecoder().decode(CodexInput.self, from: data),
              input.agent_id == nil, input.agent_type == nil else { return nil }
        let event = HookEvent(kind: input.hook_event_name, sessionID: input.session_id, turnID: input.turn_id)
        return event.isValid ? event : nil
    }

    private struct CodexInput: Decodable {
        let hook_event_name: Kind
        let session_id: String
        let turn_id: String
        let agent_id: String?
        let agent_type: String?
    }
}
