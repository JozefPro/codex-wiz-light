import CryptoKit
import Foundation

struct HookEvent: Codable, Sendable, Equatable {
    enum Kind: String, Codable, Sendable, CaseIterable {
        case submitted = "UserPromptSubmit"
        case stopped = "Stop"
        case interrupted = "Interrupt"
        case approval = "PermissionRequest"
        case question = "PreToolUse"
        case questionAnswered = "PostToolUse"

        static let blockingQuestionTool = "request_user_input"
        static let asyncQuestionTool = "request_user_input_async"

        var requiresRequestID: Bool { self == .approval || self == .question || self == .questionAnswered }
    }

    struct Turn: Hashable, Sendable {
        let session: String
        let id: String
    }

    enum Source: String, Codable, Sendable {
        case work

        init?(originator: String?) {
            guard originator == "codex_work_desktop" else { return nil }
            self = .work
        }
    }

    let kind: Kind
    let sessionID: String
    let turnID: String
    let requestID: String?
    let source: Source?
    let questionMode: QuestionMode?
    let submissionID: String?

    enum QuestionMode: String, Codable, Sendable {
        case asynchronous
    }

    init(kind: Kind, sessionID: String, turnID: String, requestID: String? = nil, source: Source? = nil,
         questionMode: QuestionMode? = nil, submissionID: String? = nil) {
        self.kind = kind
        self.sessionID = sessionID
        self.turnID = turnID
        self.requestID = requestID
        self.source = source
        self.questionMode = questionMode
        self.submissionID = submissionID
    }

    var turn: Turn { Turn(session: sessionID, id: turnID) }
    var isValid: Bool {
        Self.validID(sessionID) && Self.validID(turnID)
            && (kind.requiresRequestID ? requestID.map(Self.validID) == true : requestID == nil)
            && (questionMode == nil || kind == .question)
            && (submissionID.map { kind == .submitted && Self.validID($0) } ?? true)
    }

    private static func validID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 200 && id.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                || $0 == 45 || $0 == 95 || $0 == 46 || $0 == 58
        }
    }

    static func fromCodex(_ data: Data, originator: String? = nil, submissionID: String? = nil) -> HookEvent? {
        guard let input = try? JSONDecoder().decode(CodexInput.self, from: data),
              input.agent_id == nil, input.agent_type == nil else { return nil }
        let requestID: String?
        var questionMode: QuestionMode?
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
            switch input.tool_name {
            case Kind.asyncQuestionTool: questionMode = .asynchronous
            case Kind.blockingQuestionTool: break
            default: return nil
            }
            requestID = input.tool_use_id
        case .questionAnswered:
            guard input.tool_name == Kind.blockingQuestionTool else { return nil }
            requestID = input.tool_use_id
        default:
            requestID = nil
        }
        let event = HookEvent(kind: input.hook_event_name, sessionID: input.session_id, turnID: input.turn_id,
                              requestID: requestID, source: Source(originator: originator), questionMode: questionMode,
                              submissionID: input.hook_event_name == .submitted ? submissionID : nil)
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
