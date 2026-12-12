import Foundation
import XCTest
@testable import ChatGPTMicroLaunchpad

final class ExternalTunnelTests: XCTestCase {
    func testAsideCommandRunsWithoutShellAndGetsPrivateHealthAddress() throws {
        let input = "/usr/bin/env -u OPENAI_API_KEY /opt/homebrew/bin/tunnel-client run --profile aside-chatgpt"
        let tunnel = try XCTUnwrap(ExternalTunnel(name: "어사이드", command: input))
        let command = try XCTUnwrap(tunnel.launchCommand)
        let arguments = command.programArguments(executable: URL(fileURLWithPath: "/opt/homebrew/bin/tunnel-client"),
                                                healthFile: URL(fileURLWithPath: "/tmp/health.url"))
        XCTAssertEqual(arguments, ["/usr/bin/env", "-u", "OPENAI_API_KEY", "/opt/homebrew/bin/tunnel-client",
                                   "run", "--profile", "aside-chatgpt", "--health.listen-addr", "127.0.0.1:0",
                                   "--health.unix-socket=", "--health.url-file", "/tmp/health.url"])
        XCTAssertNil(tunnel.address)
        XCTAssertEqual(try JSONDecoder().decode(ExternalTunnel.self, from: JSONEncoder().encode(tunnel)), tunnel)
    }

    func testCommandRegistrationAllowsOnlyProfileInvocations() {
        XCTAssertNotNil(ExternalTunnel(name: "Custom", command: "tunnel-client run --profile custom_2"))
        for command in ["tunnel-client run --profile ../private", "tunnel-client run --profile aside; open .",
                        "tunnel-client run --profile aside --open-web-ui", "/tmp/tunnel-client run --profile aside",
                        "env -u PATH tunnel-client run --profile aside"] {
            XCTAssertNil(ExternalTunnel(name: "Custom", command: command), command)
        }
    }

    func testBackgroundJobDistinguishesRunningStoppedAndFailed() {
        XCTAssertEqual(ExternalTunnelJob.status(from: Data("{\n \"PID\" = 1234;\n \"LastExitStatus\" = 0;\n};".utf8)), .running(1234))
        XCTAssertEqual(ExternalTunnelJob.status(from: Data("{\n \"LastExitStatus\" = 256;\n};".utf8)), .failed)
        XCTAssertEqual(ExternalTunnelJob.status(from: Data("{\n \"LastExitStatus\" = 0;\n};".utf8)), .stopped)
    }

    func testRegistrationNormalizesLocalDashboardAddress() throws {
        let tunnel = try XCTUnwrap(ExternalTunnel(name: "  어사이드  ", address: "http://127.0.0.1:18765/ui"))
        XCTAssertEqual(tunnel.name, "어사이드")
        XCTAssertEqual(tunnel.address?.absoluteString, "http://127.0.0.1:18765")
        XCTAssertEqual(tunnel.address?.appendingPathComponent("ui").absoluteString, "http://127.0.0.1:18765/ui")
        XCTAssertEqual(try JSONDecoder().decode(ExternalTunnel.self, from: JSONEncoder().encode(tunnel)), tunnel)
    }

    func testSavedAddressOnlyTunnelStillLoads() throws {
        let saved = #"{"id":"E8B840B9-51AD-4BB3-9274-05A4D4F3C107","name":"기존 터널","address":"http:\/\/127.0.0.1:18765"}"#
        let tunnel = try JSONDecoder().decode(ExternalTunnel.self, from: Data(saved.utf8))
        XCTAssertEqual(tunnel.address?.absoluteString, "http://127.0.0.1:18765")
        XCTAssertNil(tunnel.launchCommand)
    }

    func testRegistrationRejectsRemoteOrAmbiguousAddresses() {
        for address in ["http://example.com:18765", "http://127.0.0.1.example.com:18765", "http://127.0.0.1:18765/?secret=x",
                        "http://name:secret@127.0.0.1:18765", "http://127.0.0.1:18765/api", "http://127.0.0.1", "http://127.0.0.1:65536"] {
            XCTAssertNil(ExternalTunnel(name: "외부 터널", address: address), address)
        }
        XCTAssertNil(ExternalTunnel(name: " ", address: "http://127.0.0.1:18765"))
    }

    func testHealthRequiresBothReadinessAndSuccessfulControlPlanePoll() throws {
        let now = Date(timeIntervalSince1970: 1_795_839_000)
        let cases: [(String, ExternalTunnelStatus)] = [
            (#"{"healthz":{"ok":true},"readyz":{"ok":true},"control_plane_poll":{"ok":true,"value":1795838999.5},"result":"ok"}"#, .communicating),
            (#"{"process":{"pid":999999,"running":false},"healthz":{"ok":true},"readyz":{"ok":true},"control_plane_poll":{"ok":true,"value":1795838999.5},"result":"fail"}"#, .unreachable),
            (#"{"healthz":{"ok":true},"readyz":{"ok":true},"control_plane_poll":{"ok":true,"value":1795838400},"result":"ok"}"#, .pollUnconfirmed),
            (#"{"healthz":{"ok":true},"readyz":{"ok":true},"control_plane_poll":{"ok":true,"value":1795839001},"result":"ok"}"#, .pollUnconfirmed),
            (#"{"healthz":{"ok":true},"readyz":{"ok":true},"control_plane_poll":{"ok":true},"result":"ok"}"#, .pollUnconfirmed),
            (#"{"healthz":{"ok":true},"readyz":{"ok":true},"control_plane_poll":{"ok":false},"result":"fail"}"#, .pollUnconfirmed),
            (#"{"healthz":{"ok":true},"readyz":{"ok":false},"control_plane_poll":{"ok":true},"result":"fail"}"#, .notReady),
            (#"{"healthz":{"ok":false},"readyz":{"ok":false},"control_plane_poll":{"ok":false},"result":"fail"}"#, .unreachable),
            (#"{"healthz":{"ok":true},"readyz":{"ok":true},"result":"ok"}"#, .pollUnconfirmed),
            ("invalid output", .probeFailed)
        ]
        for (output, expected) in cases {
            XCTAssertEqual(ExternalTunnelStatus(healthOutput: Data(output.utf8), now: now), expected, output)
        }
    }
}
