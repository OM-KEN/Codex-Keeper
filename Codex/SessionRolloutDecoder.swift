import Foundation

/// A small projection for the existing session state machine. Message bodies never leave this decoder.
enum SessionRolloutDecoder {
    static func decode(_ data: Data) -> [String: Any]? {
        guard let event = try? JSONDecoder().decode(Event.self, from: data) else { return nil }
        // Error payloads can carry quota evidence in arbitrary extension fields. Keep the
        // original parser on that uncommon path instead of narrowing its evidence surface.
        if event.fullPayload { return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] }
        return event.value
    }

    private struct Event: Decodable {
        enum Key: String, CodingKey { case type, timestamp, payload }
        let value: [String: Any]
        let fullPayload: Bool
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Key.self)
            let payload = try fields.decode(Payload.self, forKey: .payload)
            var value: [String: Any] = ["payload": payload.value]
            value["type"] = fields.string(.type); value["timestamp"] = fields.string(.timestamp)
            self.value = value; fullPayload = payload.fullPayload
        }
    }

    private struct Payload: Decodable {
        enum Key: String, CodingKey {
            case type, timestamp, id, cwd, source, role, content, summary, output, message, text, error
            case threadID = "thread_id", threadId, turnID = "turn_id", turnId
            case forkedFrom = "forked_from_id", historyBase = "history_base"
            case lastAgentMessage = "last_agent_message", limits = "rate_limits", info
            case metadata = "internal_chat_message_metadata_passthrough"
            case turnAttribution = "turn_attribution", item
            case callID = "call_id"
            case clientID = "client_id", textElements = "text_elements", images, fileIDs = "file_ids", localImages = "local_images"
            case audio, audioReferences = "audio_references", localAudio = "local_audio"
        }
        let value: [String: Any]
        let fullPayload: Bool
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Key.self)
            let type = try? fields.decode(String.self, forKey: .type)
            fullPayload = type == "error" || type == "turn_failed" ||
                (["task_complete", "turn_aborted"].contains(type ?? "") && fields.contains(.error) && (try? fields.decodeNil(forKey: .error)) != true)
            if fullPayload { value = [:]; return }
            var value: [String: Any] = [:]
            for key in [Key.type, .timestamp, .id, .cwd, .role, .threadID, .threadId, .turnID, .turnId] {
                value[key.stringValue] = fields.string(key)
            }
            if ["function_call", "custom_tool_call", "function_call_output", "custom_tool_call_output"].contains(type ?? "") {
                value["call_id"] = fields.string(.callID)
            }
            for key in [Key.forkedFrom, .historyBase, .error] where fields.contains(key) { value[key.stringValue] = NSNull() }
            if fields.contains(.source) {
                value["source"] = (try? fields.decode(Source.self, forKey: .source))?.value ?? NSNull()
            }
            for key in [Key.content, .summary] where fields.contains(key) {
                value[key.stringValue] = (try? fields.decode(TextContent.self, forKey: key))?.value ?? NSNull()
            }
            for key in [Key.message, .text, .lastAgentMessage] where fields.contains(key) {
                value[key.stringValue] = (try? fields.decode(VisibleText.self, forKey: key))?.value ?? NSNull()
            }
            if ["function_call_output", "custom_tool_call_output"].contains(type ?? ""), fields.contains(.output) {
                value["output"] = (try? fields.decode(ToolOutput.self, forKey: .output))?.value as Any? ?? NSNull()
            }
            if fields.contains(.limits) { value["rate_limits"] = (try? fields.decode(Limits.self, forKey: .limits))?.value ?? NSNull() }
            if fields.contains(.info) { value["info"] = (try? fields.decode(TokenInfo.self, forKey: .info))?.value ?? NSNull() }
            if fields.contains(.metadata) {
                value[Key.metadata.rawValue] = (try? fields.decode(MessageMetadata.self, forKey: .metadata))?.value ?? NSNull()
            }
            if type == "task_started",
               let attribution = try? fields.decode(TurnAttribution.self, forKey: .turnAttribution),
               attribution.turnTrigger == "queue" {
                value["queue_triggered"] = true
            }
            if type == "item_completed", let item = try? fields.decode(CompletedItem.self, forKey: .item) {
                value["queued_message"] = item.queuedMessage
                if let activity = item.activity {
                    value["model_activity"] = true
                    if activity == .tool { value["tool_result"] = true }
                }
            }
            if type == "user_message", let clientID = try? fields.decode(UUID.self, forKey: .clientID) {
                let hasAttachments = [Key.textElements, .images, .fileIDs, .localImages, .audio, .audioReferences, .localAudio]
                    .contains { fields.hasListValues($0) }
                let text = hasAttachments ? nil : try? fields.decode(String.self, forKey: .message)
                value["queued_message"] = ResumeQueuedMessageEvidence(clientID: clientID, promptDigest: text.map(ResumeQueuedSubmission.digest))
            }
            self.value = value
        }
    }

    private struct TurnAttribution: Decodable {
        enum CodingKeys: String, CodingKey { case turnTrigger = "turn_trigger" }
        let turnTrigger: String
    }

    private struct CompletedItem: Decodable {
        enum Key: String, CodingKey {
            case type, clientID = "client_id", content, summary = "summary_text", rawContent = "raw_content"
            case output, status, error, success, result
        }
        private struct TextInput: Decodable {
            enum Key: String, CodingKey { case type, text, elements = "text_elements" }
            let text: String
            init(from decoder: Decoder) throws {
                let fields = try decoder.container(keyedBy: Key.self)
                guard try fields.decode(String.self, forKey: .type) == "text", !fields.hasListValues(.elements) else {
                    throw CodexConnectionError.invalidResponse
                }
                text = try fields.decode(String.self, forKey: .text)
            }
        }
        private struct ToolResult: Decodable { let isError: Bool? }
        enum Activity { case reply, tool }
        let queuedMessage: ResumeQueuedMessageEvidence?
        let activity: Activity?

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Key.self)
            let type = try fields.decode(String.self, forKey: .type)
            if type == "UserMessage", let clientID = try? fields.decode(UUID.self, forKey: .clientID) {
                let content = try? fields.decode([TextInput].self, forKey: .content)
                let digest = content?.count == 1 ? content?.first.map { ResumeQueuedSubmission.digest($0.text) } : nil
                queuedMessage = ResumeQueuedMessageEvidence(clientID: clientID, promptDigest: digest)
            } else {
                queuedMessage = nil
            }
            switch type {
            case "AgentMessage":
                activity = (try? fields.decode(TextContent.self, forKey: .content))?.hasVisibleText == true ? .reply : nil
            case "Reasoning":
                let hasText = [Key.summary, .rawContent].contains {
                    (try? fields.decode(TextContent.self, forKey: $0))?.hasVisibleText == true
                }
                activity = hasText ? .reply : nil
            case "FunctionCallOutput":
                activity = (try? fields.decode(ToolOutput.self, forKey: .output))?.value == "output" ? .tool : nil
            case "CommandExecution", "FileChange", "McpToolCall", "DynamicToolCall":
                let succeeded = (try? fields.decode(String.self, forKey: .status)) == "completed" &&
                    (!fields.contains(.error) || (try? fields.decodeNil(forKey: .error)) == true) &&
                    (try? fields.decode(Bool.self, forKey: .success)) != false &&
                    (try? fields.decode(ToolResult.self, forKey: .result))?.isError != true
                activity = succeeded ? .tool : nil
            default:
                activity = nil
            }
        }
    }

    private struct Source: Decodable {
        enum Key: String, CodingKey { case subagent }
        let value: [String: Any]
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Key.self)
            value = fields.contains(.subagent) ? ["subagent": NSNull()] : [:]
        }
    }

    private struct MessageMetadata: Decodable {
        enum Key: String, CodingKey { case kinds = "content_item_kinds" }
        let value: [String: Any]
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Key.self)
            let kinds = try? fields.decode([String].self, forKey: .kinds)
            value = [Key.kinds.rawValue: kinds?.contains("user.text") == true ? ["user.text"] : []]
        }
    }

    private struct Limits: Decodable {
        enum Key: String, CodingKey { case limitID = "limit_id", limitId, reached = "rate_limit_reached_type", rateLimitReachedType, primary, secondary }
        let value: [String: Any]
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Key.self)
            var value: [String: Any] = [:]
            for key in [Key.limitID, .limitId, .reached, .rateLimitReachedType] { value[key.stringValue] = fields.string(key) }
            for key in [Key.primary, .secondary] where fields.contains(key) {
                value[key.stringValue] = (try? fields.decode(Window.self, forKey: key))?.value ?? NSNull()
            }
            self.value = value
        }
    }

    private struct Window: Decodable {
        enum Key: String, CodingKey { case usedPercent, used = "used_percent", windowDurationMins, minutes = "window_minutes", resetsAt, reset = "resets_at" }
        let value: [String: Any]
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Key.self)
            var value: [String: Any] = [:]
            for key in [Key.usedPercent, .used, .windowDurationMins, .minutes, .resetsAt, .reset] { value[key.stringValue] = fields.number(key) }
            self.value = value
        }
    }

    private struct TokenInfo: Decodable {
        enum Key: String, CodingKey { case total = "total_token_usage", last = "last_token_usage" }
        let value: [String: Any]
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Key.self)
            var value: [String: Any] = [:]
            for key in [Key.total, .last] where fields.contains(key) {
                value[key.stringValue] = (try? fields.decode(TokenTotal.self, forKey: key))?.value ?? NSNull()
            }
            self.value = value
        }
    }

    private struct TokenTotal: Decodable {
        enum Key: String, CodingKey { case total = "total_tokens" }
        let value: [String: Any]
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Key.self)
            var value: [String: Any] = [:]; value["total_tokens"] = fields.number(.total)
            self.value = value
        }
    }

    private struct VisibleText: Decodable {
        let value: Any
        init(from decoder: Decoder) throws {
            let text = try decoder.singleValueContainer().decode(String.self)
            value = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : "text"
        }
    }

    private struct ToolOutput: Decodable {
        private struct Piece: Decodable {
            enum Key: String, CodingKey { case type, text, imageURL = "image_url", audioURL = "audio_url", fileID = "file_id" }
            let value: String
            init(from decoder: Decoder) throws {
                let fields = try decoder.container(keyedBy: Key.self)
                switch try fields.decode(String.self, forKey: .type) {
                case "input_text":
                    value = ToolOutput.project(try fields.decode(String.self, forKey: .text))
                case "input_image", "input_audio":
                    value = [Key.imageURL, .audioURL, .fileID].contains {
                        (try? fields.decode(VisibleText.self, forKey: $0))?.value as? String == "text"
                    } ? "output" : ""
                default:
                    value = ""
                }
            }
        }
        let value: String

        init(from decoder: Decoder) throws {
            if let text = try? decoder.singleValueContainer().decode(String.self) {
                value = Self.project(text)
                return
            }
            var items = try decoder.unkeyedContainer()
            var output = ""
            while !items.isAtEnd {
                let item = try items.decode(Piece.self).value
                if item == "approval denied" { value = item; return }
                if item == "output" { output = item }
            }
            value = output
        }

        private static func project(_ text: String) -> String {
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "" }
            if ResumeModelActivity.rejectedToolOutput(text) { return "approval denied" }
            return "output"
        }
    }

    /// Preserve the joined-text prefix and emptiness separately from visible model text.
    /// Scalar prefixes keep even very long combining-character sequences bounded.
    private struct TextContent: Decodable {
        private struct Piece: Decodable {
            enum Key: String, CodingKey { case text }
            let kind: Int // 0 = other, 1 = string, 2 = object
            let hasText: Bool
            let empty: Bool
            let visible: Bool
            let prefix: String
            init(from decoder: Decoder) throws {
                let text: String?
                if let string = try? decoder.singleValueContainer().decode(String.self) { kind = 1; text = string }
                else if let object = try? decoder.container(keyedBy: Key.self) { kind = 2; text = try? object.decode(String.self, forKey: .text) }
                else { kind = 0; text = nil }
                hasText = text != nil; empty = text?.isEmpty ?? true
                visible = text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                var scalars = String.UnicodeScalarView()
                if let text { scalars.append(contentsOf: text.unicodeScalars.prefix(64)) }
                prefix = String(scalars)
            }
        }
        let value: Any
        let hasVisibleText: Bool
        init(from decoder: Decoder) throws {
            var pieces = try decoder.unkeyedContainer()
            var kind: Int?, valid = true, visible = false, seenText = false, nonempty = false
            var prefix = String.UnicodeScalarView()
            while !pieces.isAtEnd {
                let piece = try pieces.decode(Piece.self)
                if kind == nil { kind = piece.kind }
                valid = valid && piece.kind != 0 && kind == piece.kind
                visible = visible || piece.visible
                if piece.kind == 2, piece.hasText {
                    if seenText { nonempty = true; if prefix.count < 64 { prefix.append("\n") } }
                    nonempty = nonempty || !piece.empty; seenText = true
                    prefix.append(contentsOf: piece.prefix.unicodeScalars.prefix(max(0, 64 - prefix.count)))
                }
            }
            hasVisibleText = valid && visible
            if !valid { value = NSNull() }
            else if kind == 1 { value = visible ? ["text"] : [""] }
            else {
                var text = String(prefix)
                if nonempty && text.isEmpty { text = "\n" }
                if visible && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { text += "text" }
                value = [["text": text]]
            }
        }
    }
}

private extension KeyedDecodingContainer {
    func hasListValues(_ key: Key) -> Bool {
        contains(key) && (try? decodeNil(forKey: key)) != true &&
            (try? nestedUnkeyedContainer(forKey: key).isAtEnd) != true
    }

    func string(_ key: Key) -> Any? {
        guard contains(key) else { return nil }
        if let value = try? decode(String.self, forKey: key) { return value }
        return NSNull() // Preserve a present-but-wrong primary field before an alias fallback.
    }
    func number(_ key: Key) -> Any? {
        guard contains(key) else { return nil }
        if let value = try? decode(Bool.self, forKey: key) { return NSNumber(value: value) }
        if let value = try? decode(Int64.self, forKey: key) { return NSNumber(value: value) }
        if let value = try? decode(Double.self, forKey: key) { return NSNumber(value: value) }
        return NSNull()
    }
}
