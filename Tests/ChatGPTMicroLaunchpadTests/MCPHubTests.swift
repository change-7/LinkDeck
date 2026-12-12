import Foundation
import XCTest
@testable import ChatGPTMicroLaunchpad

@MainActor
final class MCPHubTests: XCTestCase {
    func testModernConnectionCanDiscoverListAndCallWithoutInitialize() async throws {
        let log = LinkDeckDiagnosticLog(isEnabled: { false })
        let server = LinkDeckMCPServer(log: log)
        let revision = UUID()
        let instructions = CustomInstructions(text: "Short replies", isEnabled: true)
        server.instructionsProvider = { (instructions, revision) }
        var forwarded = 0
        var executions = 0
        let saved = LinkDeckMCPButton(id: "saved", title: "Test", page: "Page", device: "Mac",
            press: "short", action: PadAction(kind: .url, value: "https://example.com"), commandFileID: "saved")
        server.handle = { body in
            forwarded += 1
            return LinkDeckMCPHandler.response(to: body, buttons: [saved], customInstructions: instructions) { _ in
                executions += 1
                return "done"
            }
        }
        let url = try await server.start()
        defer { server.stop() }
        let version = LinkDeckMCPHandler.modernVersion
        func send(_ method: String, name: String? = nil, arguments: [String: String] = [:],
                  headerName: String? = nil, headerVersion: String? = nil, expected: Int = 200) async throws -> [String: Any] {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 5
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer " + server.token, forHTTPHeaderField: "Authorization")
            request.setValue(headerVersion ?? version, forHTTPHeaderField: "MCP-Protocol-Version")
            request.setValue(method, forHTTPHeaderField: "Mcp-Method")
            request.setValue(headerName ?? name, forHTTPHeaderField: "Mcp-Name")
            var params: [String: Any] = ["_meta": ["io.modelcontextprotocol/protocolVersion": version,
                "io.modelcontextprotocol/clientCapabilities": [:]]]
            if let name { params["name"] = name; params["arguments"] = arguments }
            request.httpBody = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": "test", "method": method, "params": params])
            let (data, response) = try await URLSession.shared.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, expected)
            let rpc = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(rpc["id"] as? String, "test")
            if expected != 200 { return try XCTUnwrap(rpc["error"] as? [String: Any]) }
            let result = try XCTUnwrap(rpc["result"] as? [String: Any])
            XCTAssertEqual(result["resultType"] as? String, "complete")
            return result
        }
        let serverInfo = try await send("server/discover")
        XCTAssertTrue((serverInfo["supportedVersions"] as? [String])?.contains(version) == true)
        XCTAssertTrue((serverInfo["instructions"] as? String)?.contains("instructions_revision_receipt") == true)
        XCTAssertNotNil((serverInfo["capabilities"] as? [String: Any])?["tools"])
        let listed = try await send("tools/list")
        let tools = try XCTUnwrap(listed["tools"] as? [[String: Any]])
        let button = try XCTUnwrap(tools.first { $0["name"] as? String == "linkdeck_press_button" })
        XCTAssertTrue((button["description"] as? String)?.hasPrefix("Execute") == true)
        let blocked = try await send("tools/call", name: "linkdeck_press_button", arguments: ["button_id": "saved"])
        XCTAssertEqual(blocked["isError"] as? Bool, true)
        let read = try await send("tools/call", name: "linkdeck_get_custom_instructions")
        let text = try XCTUnwrap((read["content"] as? [[String: String]])?.first?["text"])
        let prefs = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let receipt = try XCTUnwrap(prefs["instructions_receipt"] as? String)
        let args = ["button_id": "saved", "instructions_receipt": receipt]
        let mismatch = try await send("tools/call", name: "linkdeck_press_button", arguments: args, headerName: "other", expected: 400)
        XCTAssertEqual(mismatch["code"] as? Int, -32020)
        let unsupported = try await send("server/discover", headerVersion: "2099-01-01", expected: 400)
        XCTAssertEqual(unsupported["code"] as? Int, -32022)
        XCTAssertEqual(forwarded, 3)
        XCTAssertEqual(executions, 0)
        let encoded = "=?base64?" + Data("linkdeck_press_button".utf8).base64EncodedString() + "?="
        _ = try await send("tools/call", name: "linkdeck_press_button", arguments: args, headerName: encoded)
        XCTAssertEqual(executions, 1)
        let missing = try await send("other/method", expected: 404)
        XCTAssertEqual(missing["code"] as? Int, -32601)
    }

    func testSimultaneousListsShareOnlyTheInFlightDiscovery() async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/app_api_mcp.py")
        let trace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let manifest = AppAPIManifest(schemaVersion: 1, id: "dynamic", name: "Echo", transport: "mcp_stdio",
            arguments: [fixture.path, "--dynamic-tools", "--list-trace", trace.path], tools: ["echo"])
        let app = RegisteredAppAPI(bundleID: "test.\(UUID())", appURL: fixture,
            executable: URL(fileURLWithPath: "/usr/bin/python3"), manifest: manifest, approvalKey: UUID().uuidString)
        let key = "linkdeck.app-api." + app.bundleID
        UserDefaults.standard.set(app.approvalKey, forKey: key)
        defer {
            UserDefaults.standard.removeObject(forKey: key)
            try? FileManager.default.removeItem(at: trace)
        }
        let bridge = AppAPIMCPBridge()
        @MainActor func list(_ id: Int) async throws -> Int {
            let data = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "method": "tools/list"])
            let reply = await bridge.response(to: data, apps: [app]) {
                LinkDeckMCPHandler.response(to: data, buttons: []) { _ in "" }
            }
            XCTAssertTrue(String(decoding: reply.body, as: UTF8.self).contains("linkdeck_app_dynamic__echo"))
            let rpc = try XCTUnwrap(JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
            return try XCTUnwrap(rpc["id"] as? Int)
        }
        async let first = list(1)
        async let second = list(2)
        let ids = try await [first, second]
        XCTAssertEqual(ids, [1, 2])
        XCTAssertEqual(try String(contentsOf: trace, encoding: .utf8), "list\n")
        _ = try await list(3)
        XCTAssertEqual(try String(contentsOf: trace, encoding: .utf8), "list\nlist\n")
        await bridge.stop()
    }

    func testCatalogReusesOnlyVerifiedTargetsAndPreservesOtherApps() throws {
        let url = URL(fileURLWithPath: "/tmp/fixture")
        func make(_ id: String, _ tool: String = "echo") -> RegisteredAppAPI {
            let manifest = AppAPIManifest(schemaVersion: 1, id: id, name: id, transport: "mcp_stdio", arguments: [], tools: [tool])
            return RegisteredAppAPI(bundleID: "test.\(UUID())", appURL: url, executable: url,
                                    manifest: manifest, approvalKey: UUID().uuidString)
        }
        let apps = [make("one"), make("two"), make("one__nested"), make("duplicate"), make("duplicate")]
        for app in apps { UserDefaults.standard.set(app.approvalKey, forKey: "linkdeck.app-api." + app.bundleID) }
        defer { for app in apps { UserDefaults.standard.removeObject(forKey: "linkdeck.app-api." + app.bundleID) } }
        var loads = 0
        var checked: [String] = []
        var valid = true
        let cache = AppAPICatalogCache { app in checked.append(app.manifest.id); return valid }
        var revision = UUID()
        let name = "linkdeck_app_two__echo"
        func resolve(_ tool: String?) -> AppAPICatalog {
            cache.resolve(tool: tool, pagesRevision: revision) { loads += 1; return apps }
        }
        let original = resolve(nil)
        XCTAssertEqual(original.apps.count, apps.count)
        XCTAssertNil(original.target("linkdeck_app_duplicate__echo"))
        XCTAssertNil(original.target("linkdeck_app_one__nested__echo"))
        XCTAssertNil(original.target("linkdeck_app_one__missing"))
        for _ in 0..<50 { XCTAssertTrue(resolve(name) === original) }
        XCTAssertEqual(checked, Array(repeating: "two", count: 50))
        XCTAssertEqual(loads, 1)
        revision = UUID()
        _ = resolve(name)
        RegisteredAppAPI.registrationChanged()
        _ = resolve(name)
        valid = false
        _ = resolve(name)
        XCTAssertEqual(loads, 4)
        UserDefaults.standard.removeObject(forKey: "linkdeck.app-api." + apps[1].bundleID)
        XCTAssertNil(resolve(name).target(name))
        XCTAssertEqual(loads, 5)
    }
}
