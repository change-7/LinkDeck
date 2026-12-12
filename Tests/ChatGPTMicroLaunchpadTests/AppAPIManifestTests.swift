import Foundation
import XCTest
@testable import ChatGPTMicroLaunchpad

@MainActor
final class AppAPIManifestTests: XCTestCase {
    private func manifest(id: String = "fixture", tools: [String] = ["echo"]) -> AppAPIManifest {
        AppAPIManifest(schemaVersion: 1, id: id, name: "Fixture", transport: "mcp_stdio", arguments: ["--mcp"], tools: tools)
    }

    func testManifestValidatesVersionTransportNamesAndBounds() throws {
        XCTAssertEqual(try AppAPIManifest.decode(JSONEncoder().encode(manifest())), manifest())
        for value in [manifest(id: "../escape"), manifest(id: ""), manifest(tools: ["echo", "echo"]), manifest(tools: [])] {
            XCTAssertThrowsError(try AppAPIManifest.decode(JSONEncoder().encode(value)))
        }
        XCTAssertThrowsError(try AppAPIManifest.decode(Data(repeating: 32, count: 65_537)))
        let unsupported = AppAPIManifest(schemaVersion: 2, id: "test", name: "Test", transport: "http", arguments: [], tools: ["echo"])
        XCTAssertThrowsError(try AppAPIManifest.decode(JSONEncoder().encode(unsupported)))
        var unknown = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(manifest())) as? [String: Any])
        unknown["apiKey"] = "do-not-store-secrets"
        XCTAssertThrowsError(try AppAPIManifest.decode(JSONSerialization.data(withJSONObject: unknown)))
    }

    func testBundleManifestDetectionAndChangedManifestRequiresApproval() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("api-fixture-\(UUID()).app")
        let resources = directory.appendingPathComponent("Contents/Resources")
        let executable = directory.appendingPathComponent("Contents/MacOS/Fixture")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let bundleID = "test.linkdeck.\(UUID().uuidString)"
        let preference = "linkdeck.app-api." + bundleID
        defer { UserDefaults.standard.removeObject(forKey: preference) }
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": bundleID, "CFBundleExecutable": "Fixture", "CFBundlePackageType": "APPL"], format: .xml, options: 0).write(to: directory.appendingPathComponent("Contents/Info.plist"))
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/cat"), to: executable)
        let suite = "test.linkdeck.api-drop.\(UUID())"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        XCTAssertThrowsError(try RegisteredAppAPI.register(appURL: directory, preferences: preferences))
        XCTAssertTrue(RegisteredAppAPI.discover(buttons: [], preferences: preferences).isEmpty)
        XCTAssertNil(try RegisteredAppAPI.load(appURL: directory))
        let file = resources.appendingPathComponent("linkdeck.json")
        try JSONEncoder().encode(manifest()).write(to: file)
        let app = try XCTUnwrap(RegisteredAppAPI.load(appURL: directory))
        XCTAssertEqual(try RegisteredAppAPI.register(appURL: directory, preferences: preferences).bundleID, bundleID)
        _ = try RegisteredAppAPI.register(appURL: directory, preferences: preferences)
        let reloadedPreferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        XCTAssertEqual(RegisteredAppAPI.discover(buttons: [], preferences: reloadedPreferences).map(\.bundleID), [bundleID])
        let button = LinkDeckMCPButton(id: "keep-phone-button", title: "Fixture", page: "Phone", device: "스마트폰", press: "short",
            action: PadAction(kind: .app, value: bundleID), commandFileID: "keep-phone-button")
        app.removeFromAPIList(preferences: preferences)
        app.removeFromAPIList(preferences: preferences)
        XCTAssertTrue(RegisteredAppAPI.isExcluded(bundleID: bundleID, preferences: reloadedPreferences))
        XCTAssertTrue(RegisteredAppAPI.discover(buttons: [button], preferences: reloadedPreferences).isEmpty)
        XCTAssertEqual(button.action.value, bundleID)
        XCTAssertEqual(button.action.kind, .app)
        _ = try RegisteredAppAPI.register(appURL: directory, preferences: preferences)
        XCTAssertFalse(RegisteredAppAPI.isExcluded(bundleID: bundleID, preferences: preferences))
        XCTAssertEqual(RegisteredAppAPI.discover(buttons: [button], preferences: preferences).map(\.bundleID), [bundleID])
        XCTAssertFalse(app.approved)
        UserDefaults.standard.set(app.approvalKey, forKey: preference)
        XCTAssertTrue(app.approved)
        XCTAssertTrue(app.isCurrentRegistration(preferences: preferences))
        try JSONEncoder().encode(manifest(tools: ["other"])).write(to: file)
        XCTAssertFalse(try XCTUnwrap(RegisteredAppAPI.load(appURL: directory)).approved)
        XCTAssertFalse(app.isCurrentRegistration(preferences: preferences))
        try Data("invalid".utf8).write(to: file)
        XCTAssertThrowsError(try RegisteredAppAPI.load(appURL: directory))
        XCTAssertThrowsError(try RegisteredAppAPI.register(appURL: directory, preferences: preferences))
        XCTAssertTrue(RegisteredAppAPI.discover(buttons: [], preferences: preferences).isEmpty)
    }

    func testBridgeShowsWorkingUntilAsyncJobCompletesThenReturnsToConnected() async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/app_api_mcp.py")
        let configuration = AppAPIManifest(schemaVersion: 1, id: "fixture", name: "Fixture", transport: "mcp_stdio", arguments: [fixture.path], tools: ["start_download"])
        let app = RegisteredAppAPI(bundleID: "test.\(UUID())", appURL: fixture, executable: URL(fileURLWithPath: "/usr/bin/python3"), manifest: configuration, approvalKey: UUID().uuidString)
        let preference = "linkdeck.app-api." + app.bundleID
        UserDefaults.standard.set(app.approvalKey, forKey: preference)
        defer { UserDefaults.standard.removeObject(forKey: preference) }
        let bridge = AppAPIMCPBridge()
        let idle = await bridge.connectionStatus(for: app)
        XCTAssertEqual(idle, .idle)
        _ = try await bridge.call(app, tool: "start_download", arguments: [:])
        let working = await bridge.connectionStatus(for: app)
        XCTAssertEqual(working, .working)
        try await Task.sleep(for: .milliseconds(1300))
        let finished = await bridge.connectionStatus(for: app)
        XCTAssertEqual(finished, .connected)
        await bridge.stop()
        let stopped = await bridge.connectionStatus(for: app)
        XCTAssertEqual(stopped, .idle)
    }

    func testChatViewPlusShowsEitherServiceWorkingUntilItFinishes() async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/app_api_mcp.py")
        let configuration = AppAPIManifest(schemaVersion: 1, id: "chat_view_plus", name: "Fixture", transport: "mcp_stdio", arguments: [fixture.path], tools: ["chatgpt_state", "gemini_state", "set_chat_busy", "set_gemini_busy", "clear_busy"])
        let app = RegisteredAppAPI(bundleID: "test.\(UUID())", appURL: fixture, executable: URL(fileURLWithPath: "/usr/bin/python3"), manifest: configuration, approvalKey: UUID().uuidString)
        let preference = "linkdeck.app-api." + app.bundleID
        UserDefaults.standard.set(app.approvalKey, forKey: preference)
        defer { UserDefaults.standard.removeObject(forKey: preference) }
        let bridge = AppAPIMCPBridge()
        for tool in ["set_chat_busy", "set_gemini_busy"] {
            _ = try await bridge.call(app, tool: tool, arguments: [:])
            let working = await bridge.connectionStatus(for: app)
            XCTAssertEqual(working, .working)
            _ = try await bridge.call(app, tool: "clear_busy", arguments: [:])
            try await Task.sleep(for: .milliseconds(1300))
            let idle = await bridge.connectionStatus(for: app)
            XCTAssertEqual(idle, .connected)
        }
        await bridge.stop()
    }

    func testShortCallsRemainVisibleBriefly() async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/app_api_mcp.py")
        let configuration = manifest()
        let app = RegisteredAppAPI(bundleID: "test.\(UUID())", appURL: fixture, executable: URL(fileURLWithPath: "/usr/bin/python3"), manifest: AppAPIManifest(schemaVersion: 1, id: configuration.id, name: configuration.name, transport: configuration.transport, arguments: [fixture.path], tools: configuration.tools), approvalKey: UUID().uuidString)
        let preference = "linkdeck.app-api." + app.bundleID
        UserDefaults.standard.set(app.approvalKey, forKey: preference)
        defer { UserDefaults.standard.removeObject(forKey: preference) }
        let bridge = AppAPIMCPBridge()
        _ = try await bridge.call(app, tool: "echo", arguments: [:])
        let working = await bridge.connectionStatus(for: app)
        XCTAssertEqual(working, .working)
        try await Task.sleep(for: .milliseconds(1300))
        let idle = await bridge.connectionStatus(for: app)
        XCTAssertEqual(idle, .connected)
        await bridge.stop()
    }

    func testToolListReusesValidatedPagesAfterIdleWithoutStartingApp() async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/app_api_mcp.py")
        let executable = URL(fileURLWithPath: "/usr/bin/python3")
        let client = StableWhisperMCPClient(idleTimeout: .milliseconds(100))
        let app = RegisteredAppAPI(bundleID: "com.pdg.stablewhisper", appURL: fixture, executable: executable,
            manifest: AppAPIManifest(schemaVersion: 1, id: "fixture", name: "Fixture", transport: "mcp_stdio",
                arguments: [fixture.path], tools: ["echo"]), approvalKey: UUID().uuidString)
        let key = "linkdeck.app-api." + app.bundleID
        let original = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(app.approvalKey, forKey: key)
        defer { UserDefaults.standard.set(original, forKey: key) }
        let bridge = AppAPIMCPBridge(sharedWhisper: client)
        let request = Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8)
        func list() async -> Data {
            await bridge.response(to: request, apps: [app]) {
                LinkDeckMCPHandler.response(to: request, buttons: []) { _ in "" }
            }.body
        }

        let first = await list()
        XCTAssertTrue(String(decoding: first, as: UTF8.self).contains("linkdeck_app_fixture__echo"))
        let deadline = ContinuousClock.now + .seconds(3)
        while await client.isRunning(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let idle = await client.isRunning()
        XCTAssertFalse(idle)
        let cached = await list()
        XCTAssertTrue(String(decoding: cached, as: UTF8.self).contains("linkdeck_app_fixture__echo"))
        let restarted = await client.isRunning()
        XCTAssertFalse(restarted)
        UserDefaults.standard.removeObject(forKey: key)
        let revoked = await list()
        XCTAssertFalse(String(decoding: revoked, as: UTF8.self).contains("linkdeck_app_fixture__echo"))
        await client.stop()
    }

    func testDynamicToolListRefreshesAfterIdle() async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/app_api_mcp.py")
        let executable = URL(fileURLWithPath: "/usr/bin/python3")
        let client = StableWhisperMCPClient(idleTimeout: .milliseconds(100))
        let arguments = [fixture.path, "--dynamic-tools"]
        let first = try await client.toolDefinitions(executable: executable, arguments: arguments)
        let deadline = ContinuousClock.now + .seconds(3)
        while await client.isRunning(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let idle = await client.isRunning()
        XCTAssertFalse(idle)
        let refreshed = try await client.toolDefinitions(executable: executable, arguments: arguments)
        let restarted = await client.isRunning()
        await client.stop()
        let firstTools = try XCTUnwrap(JSONSerialization.jsonObject(with: first) as? NSArray)
        let refreshedTools = try XCTUnwrap(JSONSerialization.jsonObject(with: refreshed) as? NSArray)
        XCTAssertEqual(firstTools, refreshedTools)
        XCTAssertTrue(restarted)
    }

    func testBridgeDiscoversPagesForwardsAllowedToolsAndRevokesAccess() async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/app_api_mcp.py")
        let configuration = AppAPIManifest(schemaVersion: 1, id: "fixture", name: "Fixture", transport: "mcp_stdio", arguments: [fixture.path], tools: ["echo"])
        let app = RegisteredAppAPI(bundleID: "test.\(UUID())", appURL: fixture, executable: URL(fileURLWithPath: "/usr/bin/python3"), manifest: configuration, approvalKey: UUID().uuidString)
        let preference = "linkdeck.app-api." + app.bundleID
        defer { UserDefaults.standard.removeObject(forKey: preference) }
        let bridge = AppAPIMCPBridge()
        func invoke(_ method: String, _ params: [String: Any] = [:], apps: [RegisteredAppAPI]? = nil) async throws -> [String: Any] {
            let request = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": "original", "method": method, "params": params])
            let response = await bridge.response(to: request, apps: apps ?? [app]) {
                LinkDeckMCPHandler.response(to: request, buttons: []) { _ in XCTFail("Must not execute"); return "" }
            }
            return try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        }
        func toolNames(_ reply: [String: Any]) -> [String] { ((reply["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String } }
        let unapproved = try await invoke("tools/list")
        let approvalStatus = await bridge.connectionStatus(for: app)
        XCTAssertEqual(approvalStatus, .approvalRequired)
        XCTAssertFalse(toolNames(unapproved).contains(configuration.prefix + "echo"))
        UserDefaults.standard.set(app.approvalKey, forKey: preference)
        let idleStatus = await bridge.connectionStatus(for: app)
        XCTAssertEqual(idleStatus, .idle)
        let listed = try await invoke("tools/list")
        let connectedStatus = await bridge.connectionStatus(for: app)
        XCTAssertEqual(connectedStatus, .connected)
        XCTAssertTrue(toolNames(listed).contains(configuration.prefix + "echo"))
        XCTAssertFalse(toolNames(listed).contains(configuration.prefix + "hidden"))
        let called = try await invoke("tools/call", ["name": configuration.prefix + "echo", "arguments": ["text": "hello"]])
        XCTAssertEqual(called["id"] as? String, "original")
        XCTAssertTrue(String(describing: called).contains("hello"))
        let denied = try await invoke("tools/call", ["name": configuration.prefix + "hidden", "arguments": [:]])
        XCTAssertEqual((denied["result"] as? [String: Any])?["isError"] as? Bool, true)
        let duplicate = RegisteredAppAPI(bundleID: "test.\(UUID())", appURL: fixture, executable: app.executable, manifest: configuration, approvalKey: UUID().uuidString)
        let duplicatePreference = "linkdeck.app-api." + duplicate.bundleID
        UserDefaults.standard.set(duplicate.approvalKey, forKey: duplicatePreference)
        defer { UserDefaults.standard.removeObject(forKey: duplicatePreference) }
        let conflicts = try await invoke("tools/list", apps: [app, duplicate])
        XCTAssertFalse(toolNames(conflicts).contains(configuration.prefix + "echo"))
        XCTAssertTrue(toolNames(conflicts).contains("linkdeck_list_buttons"))
        let status = try await invoke("tools/call", ["name": "linkdeck_app_api_status", "arguments": [:]], apps: [app, duplicate])
        let statusResult = try XCTUnwrap(status["result"] as? [String: Any])
        let content = try XCTUnwrap(statusResult["content"] as? [[String: Any]])
        let statusText = try XCTUnwrap(content.first?["text"] as? String)
        let statusObject = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(statusText.utf8)) as? [String: Any])
        let statuses = try XCTUnwrap(statusObject["apps"] as? [[String: Any]])
        XCTAssertTrue(statuses.allSatisfy { ($0["error"] as? String ?? "").contains("중복") })
        let failureStatus = await bridge.connectionStatus(for: app)
        XCTAssertEqual(failureStatus, .failed)
        UserDefaults.standard.removeObject(forKey: preference)
        let revoked = try await invoke("tools/call", ["name": configuration.prefix + "echo", "arguments": [:]])
        XCTAssertEqual((revoked["result"] as? [String: Any])?["isError"] as? Bool, true)
        await bridge.stop()
        UserDefaults.standard.set(app.approvalKey, forKey: preference)
        let stoppedStatus = await AppAPIMCPBridge().connectionStatus(for: app)
        XCTAssertEqual(stoppedStatus, .idle)
    }
}
