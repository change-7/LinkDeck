import CryptoKit
import Foundation

@MainActor
final class LinkDeckInstructionsGate {
    private var currentRevision: UUID?
    private var receipts: Set<String> = []
    private var revisionReceiptKey = SymmetricKey(size: .bits256)
    private static let revisionReceiptPrefix = "ldrev."
    private let readers = ["linkdeck_get_custom_instructions", "linkdeck_list_buttons"]

    func response(to data: Data, instructions: CustomInstructions, revision: UUID,
                  forward: (Data) async -> (status: Int, body: Data)) async -> (status: Int, body: Data) {
        if currentRevision != revision {
            currentRevision = revision
            receipts.removeAll()
            revisionReceiptKey = SymmetricKey(size: .bits256)
        }
        guard var request = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              request["jsonrpc"] as? String == "2.0",
              let method = request["method"] as? String else { return invalidRequest() }
        if request["id"] == nil, method.hasPrefix("notifications/") { return (202, Data()) }
        guard let id = request["id"], id is String || id is NSNumber else { return invalidRequest() }
        var params = request["params"] as? [String: Any] ?? [:]
        let name = params["name"] as? String ?? ""
        var forwarded = data
        if method == "tools/call", !readers.contains(name) {
            var arguments = params["arguments"] as? [String: Any]
            let receipt = arguments?.removeValue(forKey: "instructions_receipt")
            if instructions.isEnabled {
                let canReuseReceipt = supportsRevisionReceipt(name)
                guard let receipt = receipt as? String else {
                    return instructionsRequired(id: id, canReuseReceipt: canReuseReceipt)
                }
                if canReuseReceipt, receipt.hasPrefix(Self.revisionReceiptPrefix) {
                    guard isValidRevisionReceipt(receipt) else {
                        var payload = preferencesWithReceipts(instructions)
                        payload["code"] = "instructions_refresh_required"
                        payload["message"] = "The app tool did not run. Read and apply these current preferences, then retry with the new instructions_revision_receipt as instructions_receipt."
                        return toolError(id: id, text: String(decoding: encode(payload), as: UTF8.self))
                    }
                } else if receipts.remove(receipt) == nil {
                    return instructionsRequired(id: id, canReuseReceipt: canReuseReceipt)
                }
            }
            if receipt != nil {
                params["arguments"] = arguments
                request["params"] = params
                forwarded = encode(request)
            }
        }
        let response = await forward(forwarded)
        let addGuidance = method == "initialize" && instructions.isEnabled && currentRevision == revision
        let addReceipts = method == "tools/call" && instructions.isEnabled && readers.contains(name) && currentRevision == revision
            && (params["arguments"] == nil || (params["arguments"] as? [String: Any])?.isEmpty == true)
        guard addGuidance || method == "tools/list" || addReceipts,
              response.status == 200,
              var object = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any],
              var result = object["result"] as? [String: Any] else { return response }
        if addGuidance {
            result["instructions"] = "Read linkdeck_get_custom_instructions or linkdeck_list_buttons before using LinkDeck. For connected app tools, reuse instructions_revision_receipt as instructions_receipt in the current conversation. Other tools require a fresh single-use instructions_receipt. If an app tool returns updated preferences, read and apply them before retrying with the new receipt. " + (result["instructions"] as? String ?? "")
        } else if method == "tools/list", let tools = result["tools"] as? [[String: Any]] {
            result["tools"] = tools.map { definition in
                var tool = definition
                let toolName = tool["name"] as? String ?? ""
                if readers.contains(toolName) { return tool }
                var schema = tool["inputSchema"] as? [String: Any] ?? ["type": "object"]
                var properties = schema["properties"] as? [String: Any] ?? [:]
                let guidance = supportsRevisionReceipt(toolName)
                    ? "If custom instructions are enabled, pass instructions_revision_receipt from the current conversation as instructions_receipt. Read linkdeck_get_custom_instructions or linkdeck_list_buttons once to get it."
                    : "If custom instructions are enabled, first read linkdeck_get_custom_instructions or linkdeck_list_buttons and pass the returned single-use instructions_receipt."
                properties["instructions_receipt"] = ["type": "string", "description": guidance]
                schema["properties"] = properties
                tool["inputSchema"] = schema
                tool["description"] = guidance + " " + (tool["description"] as? String ?? "")
                return tool
            }
        } else if addReceipts,
                  result["isError"] as? Bool != true,
                  var content = result["content"] as? [[String: Any]],
                  let text = content.first?["text"] as? String,
                  var payload = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] {
            let preferences = preferencesWithReceipts(instructions)
            if name == "linkdeck_list_buttons" { payload["custom_instructions"] = preferences }
            else { payload = preferences }
            content[0]["text"] = String(decoding: encode(payload), as: UTF8.self)
            result["content"] = content
        }
        object["result"] = result
        return (response.status, encode(object))
    }

    private func supportsRevisionReceipt(_ name: String) -> Bool {
        name.hasPrefix("linkdeck_app_") || name.hasPrefix(StableWhisperMCPBridge.prefix)
    }

    private func preferencesWithReceipts(_ instructions: CustomInstructions) -> [String: Any] {
        if receipts.count >= 256 { receipts.removeAll() }
        let receipt = UUID().uuidString + UUID().uuidString
        receipts.insert(receipt)

        // Sign each read's nonce without keeping a server-side table of reusable receipts.
        let nonce = UUID().uuidString
        let signature = HMAC<SHA256>.authenticationCode(for: Data(nonce.utf8), using: revisionReceiptKey)
        let revisionReceipt = Self.revisionReceiptPrefix + nonce + "." + Data(signature).base64EncodedString()

        var preferences = instructions.payload
        preferences["instructions_receipt"] = receipt
        preferences["instructions_revision_receipt"] = revisionReceipt
        preferences["receipt_usage"] = "Read and follow these preferences. For connected app tools, reuse instructions_revision_receipt as instructions_receipt in this conversation. For other tools, use instructions_receipt once. Saved changes and server restarts invalidate both. Permissions and approvals still apply."
        return preferences
    }

    private func isValidRevisionReceipt(_ receipt: String) -> Bool {
        let parts = receipt.split(separator: ".", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, parts[1].utf8.count == 36, parts[2].utf8.count == 44,
              let signature = Data(base64Encoded: String(parts[2])) else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(signature, authenticating: Data(parts[1].utf8), using: revisionReceiptKey)
    }

    private func instructionsRequired(id: Any, canReuseReceipt: Bool) -> (status: Int, body: Data) {
        let field = canReuseReceipt ? "instructions_revision_receipt" : "instructions_receipt"
        return toolError(id: id, text: "실행하지 않았습니다. linkdeck_get_custom_instructions 또는 linkdeck_list_buttons로 최신 사용자 지정 지침을 읽고, 응답의 \(field) 값을 instructions_receipt 인수로 전달하세요.")
    }

    private func toolError(id: Any, text: String) -> (status: Int, body: Data) {
        (200, encode(["jsonrpc": "2.0", "id": id, "result": ["isError": true,
            "content": [["type": "text", "text": text]]]]))
    }

    private func encode(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    private func invalidRequest() -> (status: Int, body: Data) {
        (200, encode(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32600, "message": "Invalid Request"]]))
    }
}
