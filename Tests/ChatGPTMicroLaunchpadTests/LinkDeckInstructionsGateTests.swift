import XCTest
@testable import ChatGPTMicroLaunchpad

@MainActor
final class LinkDeckInstructionsGateTests: XCTestCase {
    func testMalformedEnvelopesNeverReachBridgedTools() async throws {
        let gate = LinkDeckInstructionsGate()
        var calls = 0
        for envelope: [String: Any] in [
            ["id": 1, "method": "tools/call", "params": ["name": "linkdeck_start_subtitle_batch"]],
            ["jsonrpc": "1.0", "id": 1, "method": "tools/call"],
            ["jsonrpc": "2.0", "id": [1], "method": "tools/call"],
            ["jsonrpc": "2.0", "method": "tools/call"]
        ] {
            let response = await gate.response(to: try JSONSerialization.data(withJSONObject: envelope),
                instructions: CustomInstructions(), revision: UUID()) { _ in
                    calls += 1
                    return (200, Data())
                }
            XCTAssertFalse(response.body.isEmpty)
        }
        XCTAssertEqual(calls, 0)
    }

    func testHTTPEntryGuardsAppToolsAndPublishesReceiptSchemaWithoutChangingAppArguments() async throws {
        let server = LinkDeckMCPServer()
        var preferences = CustomInstructions(text: "実機接続の確認", isEnabled: true)
        var revision = UUID()
        server.instructionsProvider = { (preferences, revision) }
        var appCalls = 0
        server.handle = { data in
            let request = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
            let params = request["params"] as? [String: Any] ?? [:]
            let name = params["name"] as? String ?? ""
            if request["method"] as? String == "tools/list" {
                return (200, try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1,
                    "result": ["tools": [["name": "linkdeck_app_test", "inputSchema": ["type": "object",
                        "properties": ["value": ["type": "string"]], "required": ["value"], "additionalProperties": false]]]]]))
            }
            if name == "linkdeck_app_test" {
                // The bridge must receive only its original, validated arguments.
                let arguments = params["arguments"] as? [String: String]
                XCTAssertEqual(arguments, ["value": "test"])
                appCalls += 1
                return (200, try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "result": ["content": []]]))
            }
            return LinkDeckMCPHandler.response(to: data, buttons: [], customInstructions: preferences) { _ in
                XCTFail("No button should execute"); return ""
            }
        }
        let url = try await server.start()
        defer { server.stop() }
        func send(_ method: String, _ params: [String: Any] = [:], authenticated: Bool = true) async throws -> [String: Any] {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 5
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if authenticated { request.setValue("Bearer " + server.token, forHTTPHeaderField: "Authorization") }
            request.httpBody = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": method, "params": params])
            let (data, response) = try await URLSession.shared.data(for: request)
            if !authenticated {
                XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 401)
                return [:]
            }
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        let catalog = try await send("tools/list")
        let tools = try XCTUnwrap((catalog["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        let schema = try XCTUnwrap(tools.first?["inputSchema"] as? [String: Any])
        XCTAssertEqual(schema["required"] as? [String], ["value"])
        XCTAssertNotNil((schema["properties"] as? [String: Any])?["instructions_receipt"])
        let blocked = try await send("tools/call", ["name": "linkdeck_app_test", "arguments": ["value": "test"]])
        XCTAssertEqual((blocked["result"] as? [String: Any])?["isError"] as? Bool, true)
        XCTAssertEqual(appCalls, 0)
        let read = try await send("tools/call", ["name": "linkdeck_list_buttons"])
        let content = try XCTUnwrap((read["result"] as? [String: Any])?["content"] as? [[String: Any]])
        let text = try XCTUnwrap(content.first?["text"] as? String)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let receipt = try XCTUnwrap((payload["custom_instructions"] as? [String: Any])?["instructions_receipt"] as? String)
        let params: [String: Any] = ["name": "linkdeck_app_test", "arguments": ["value": "test", "instructions_receipt": receipt]]
        _ = try await send("tools/call", params, authenticated: false)
        XCTAssertEqual(appCalls, 0)
        _ = try await send("tools/call", params)
        XCTAssertEqual(appCalls, 1)
        let replay = try await send("tools/call", params)
        XCTAssertEqual((replay["result"] as? [String: Any])?["isError"] as? Bool, true)
        XCTAssertEqual(appCalls, 1)
        // Even saving identical content invalidates all previously issued receipts.
        revision = UUID()
        _ = try await send("tools/call", params)
        XCTAssertEqual(appCalls, 1)

        preferences.isEnabled = false
        revision = UUID()
        let initialized = try await send("initialize")
        let guidance = try XCTUnwrap((initialized["result"] as? [String: Any])?["instructions"] as? String)
        XCTAssertFalse(guidance.contains("linkdeck_get_custom_instructions"))
        XCTAssertFalse(guidance.contains("instructions_receipt"))

        let disabledCatalog = try await send("tools/list")
        let disabledTools = try XCTUnwrap((disabledCatalog["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        let disabledSchema = try XCTUnwrap(disabledTools.first?["inputSchema"] as? [String: Any])
        XCTAssertEqual(disabledSchema["required"] as? [String], ["value"])
        XCTAssertEqual(disabledSchema as NSDictionary, schema as NSDictionary)
        _ = try await send("tools/call", ["name": "linkdeck_app_test", "arguments": ["value": "test"]])
        _ = try await send("tools/call", params)
        XCTAssertEqual(appCalls, 3)
        _ = try await send("tools/call", params, authenticated: false)
        XCTAssertEqual(appCalls, 3)
    }

    func testRevisionReceiptWorksAcrossConnectedAppsUntilPreferencesAreSaved() async throws {
        var gate = LinkDeckInstructionsGate()
        var instructions = CustomInstructions(text: "한국어로 답변", isEnabled: true)
        var revision = UUID()
        let appTools = ["linkdeck_app_first__status", "linkdeck_app_second__status",
                        "linkdeck_whisper_get_transcription_status"]
        var forwardedTools: [String] = []

        func send(_ name: String, receipt: String? = nil) async throws -> [String: Any] {
            let arguments = receipt.map { ["instructions_receipt": $0] } ?? [:]
            let request = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1,
                "method": "tools/call", "params": ["name": name, "arguments": arguments]])
            let response = await gate.response(to: request, instructions: instructions, revision: revision) { forwarded in
                if name == "linkdeck_get_custom_instructions" || name == "linkdeck_list_buttons" {
                    return LinkDeckMCPHandler.response(to: forwarded, buttons: [], customInstructions: instructions) { _ in "" }
                }
                let object = try? JSONSerialization.jsonObject(with: forwarded) as? [String: Any]
                let params = object?["params"] as? [String: Any]
                XCTAssertEqual(params?["arguments"] as? [String: String], [:])
                forwardedTools.append(name)
                return (200, Data(#"{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"ready"}]}}"#.utf8))
            }
            let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
            return try XCTUnwrap(reply["result"] as? [String: Any])
        }

        func payload(_ result: [String: Any]) throws -> [String: Any] {
            let content = try XCTUnwrap(result["content"] as? [[String: Any]])
            let text = try XCTUnwrap(content.first?["text"] as? String)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        }

        let initial = try await send("linkdeck_get_custom_instructions")
        let receipt = try XCTUnwrap(payload(initial)["instructions_revision_receipt"] as? String)
        for tool in appTools + [appTools[0]] {
            let result = try await send(tool, receipt: receipt)
            XCTAssertNotEqual(result["isError"] as? Bool, true)
        }
        let unrelated = try await send("linkdeck_press_button", receipt: receipt)
        XCTAssertEqual(unrelated["isError"] as? Bool, true)
        let unacknowledged = try await send(appTools[0])
        XCTAssertEqual(unacknowledged["isError"] as? Bool, true)
        XCTAssertEqual(forwardedTools, appTools + [appTools[0]])

        instructions.text = "짧게 답변"
        revision = UUID()
        let stale = try await send(appTools[1], receipt: receipt)
        XCTAssertEqual(stale["isError"] as? Bool, true)
        XCTAssertEqual(forwardedTools, appTools + [appTools[0]])
        let latest = try payload(stale)
        XCTAssertEqual(latest["instructions"] as? String, "짧게 답변")
        let replacement = try XCTUnwrap(latest["instructions_revision_receipt"] as? String)
        let retry = try await send(appTools[1], receipt: replacement)
        XCTAssertNotEqual(retry["isError"] as? Bool, true)
        XCTAssertEqual(forwardedTools, appTools + [appTools[0], appTools[1]])

        let modified = try await send(appTools[0], receipt: replacement + "x")
        XCTAssertEqual(modified["isError"] as? Bool, true)
        gate = LinkDeckInstructionsGate()
        let beforeRestart = try await send(appTools[0], receipt: replacement)
        XCTAssertEqual(beforeRestart["isError"] as? Bool, true)
        XCTAssertEqual(forwardedTools, appTools + [appTools[0], appTools[1]])
    }

    func testSingleUseReceiptsCannotBeReplayedAndChangesInvalidateOutstandingReceipts() async throws {
        let gate = LinkDeckInstructionsGate()
        var instructions = CustomInstructions(text: "한국어로 답변", isEnabled: true)
        var revision = UUID()
        var executions = 0
        let button = LinkDeckMCPButton(id: "test", title: "test", page: "test", device: "Mac", press: "short",
            action: PadAction(kind: .app, value: "test.app"), commandFileID: "test")
        func send(_ name: String, _ arguments: [String: Any] = [:]) async throws -> [String: Any] {
            let data = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1,
                "method": "tools/call", "params": ["name": name, "arguments": arguments]])
            let response = await gate.response(to: data, instructions: instructions, revision: revision) { forwarded in
                LinkDeckMCPHandler.response(to: forwarded, buttons: [button], customInstructions: instructions) { _ in
                    executions += 1
                    return "executed"
                }
            }
            return try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        }
        func receipt(_ name: String = "linkdeck_get_custom_instructions") async throws -> String {
            let response = try await send(name)
            let result = try XCTUnwrap(response["result"] as? [String: Any])
            let content = try XCTUnwrap(result["content"] as? [[String: Any]])
            let text = try XCTUnwrap(content.first?["text"] as? String)
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
            let preferences = name == "linkdeck_list_buttons" ? try XCTUnwrap(payload["custom_instructions"] as? [String: Any]) : payload
            XCTAssertEqual(preferences["instructions"] as? String, instructions.isEnabled ? instructions.text : "")
            return try XCTUnwrap(preferences["instructions_receipt"] as? String)
        }
        let blocked = try await send("linkdeck_press_button", ["button_id": "test"])
        XCTAssertEqual((blocked["result"] as? [String: Any])?["isError"] as? Bool, true)
        XCTAssertEqual(executions, 0)
        // A different client cannot execute merely because another client read preferences.
        let first = try await receipt()
        _ = try await send("linkdeck_press_button", ["button_id": "test"])
        XCTAssertEqual(executions, 0)
        _ = try await send("linkdeck_press_button", ["button_id": "test", "instructions_receipt": first])
        XCTAssertEqual(executions, 1)
        _ = try await send("linkdeck_press_button", ["button_id": "test", "instructions_receipt": first])
        XCTAssertEqual(executions, 1)
        let stale = try await receipt("linkdeck_list_buttons")
        instructions.text = "変更済み"
        revision = UUID()
        _ = try await send("linkdeck_press_button", ["button_id": "test", "instructions_receipt": stale])
        XCTAssertEqual(executions, 1)
        let fresh = try await receipt("linkdeck_list_buttons")
        _ = try await send("linkdeck_press_button", ["button_id": "test", "instructions_receipt": fresh])
        XCTAssertEqual(executions, 2)
        instructions.isEnabled = false
        revision = UUID()
        for name in ["linkdeck_get_custom_instructions", "linkdeck_list_buttons"] {
            let response = try await send(name)
            let content = try XCTUnwrap((response["result"] as? [String: Any])?["content"] as? [[String: Any]])
            let text = try XCTUnwrap(content.first?["text"] as? String)
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
            let preferences = name == "linkdeck_list_buttons" ? try XCTUnwrap(payload["custom_instructions"] as? [String: Any]) : payload
            XCTAssertEqual(preferences["enabled"] as? Bool, false)
            XCTAssertEqual(preferences["instructions"] as? String, "")
            XCTAssertNil(preferences["instructions_receipt"])
            XCTAssertNil(preferences["instructions_revision_receipt"])
        }
        _ = try await send("linkdeck_press_button", ["button_id": "test"])
        XCTAssertEqual(executions, 3)

        instructions.isEnabled = true
        revision = UUID()
        _ = try await send("linkdeck_press_button", ["button_id": "test"])
        XCTAssertEqual(executions, 3)
    }
}
