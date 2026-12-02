import CryptoKit
import Foundation

struct HookEvent: Codable, Sendable, Equatable {
    enum Kind: String, Codable, Sendable, CaseIterable {
        case submitted = "UserPromptSubmit"
        case stopped = "Stop"
        case interrupted = "Interrupt"
        case approval = "PermissionRequest"
        case question = "PreToolUse"

        static let questionTool = "request_user_input"

        var requestsInput: Bool { self == .approval || self == .question }
    }

    struct Turn: Hashable, Sendable {
        let session: String
        let id: String
    }

    let kind: Kind
    let sessionID: String
    let turnID: String
    let requestID: String?

    init(kind: Kind, sessionID: String, turnID: String, requestID: String? = nil) {
        self.kind = kind
        self.sessionID = sessionID
        self.turnID = turnID
        self.requestID = requestID
    }

    var turn: Turn { Turn(session: sessionID, id: turnID) }
    var isValid: Bool {
        Self.validID(sessionID) && Self.validID(turnID)
            && (kind.requestsInput ? requestID.map(Self.validID) == true : requestID == nil)
    }

    private static func validID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 200 && id.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                || $0 == 45 || $0 == 95 || $0 == 46 || $0 == 58
        }
    }

    static func fromCodex(_ data: Data) -> HookEvent? {
        guard let input = try? JSONDecoder().decode(CodexInput.self, from: data),
              input.agent_id == nil, input.agent_type == nil else { return nil }
        let requestID: String?
        switch input.hook_event_name {
        case .approval:
            // PermissionRequest lacks a request ID. Fingerprint its canonical
            // tool input within this turn and discard the original arguments.
            guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let tool = input.tool_name, let arguments = object["tool_input"],
                  let key = try? JSONSerialization.data(
                    withJSONObject: [input.session_id, input.turn_id, tool, arguments], options: [.sortedKeys]
                  ) else { return nil }
            requestID = SHA256.hash(data: key).map { String(format: "%02x", $0) }.joined()
        case .question:
            guard input.tool_name == Kind.questionTool else { return nil }
            requestID = input.tool_use_id
        default:
            requestID = nil
        }
        let event = HookEvent(kind: input.hook_event_name, sessionID: input.session_id, turnID: input.turn_id,
                              requestID: requestID)
        return event.isValid ? event : nil
    }

    private struct CodexInput: Decodable {
        let hook_event_name: Kind
        let session_id: String
        let turn_id: String
        let agent_id: String?
        let agent_type: String?
        let tool_name: String?
        let tool_use_id: String?
    }
}
