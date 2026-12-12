import Foundation

struct ExternalTunnel: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let name: String
    let address: URL?
    let launchCommand: ExternalTunnelCommand?

    init?(id: UUID = UUID(), name: String, address: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty,
              var components = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = components.host?.lowercased(), ["127.0.0.1", "localhost", "[::1]"].contains(host),
              let port = components.port, (1...65535).contains(port),
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              ["", "/", "/ui", "/ui/"].contains(components.percentEncodedPath) else { return nil }
        components.scheme = scheme
        components.host = host
        components.path = ""
        guard let url = components.url else { return nil }
        self.id = id
        self.name = name
        self.address = url
        launchCommand = nil
    }

    init?(id: UUID = UUID(), name: String, command: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let command = ExternalTunnelCommand(command) else { return nil }
        self.id = id
        self.name = name
        address = nil
        launchCommand = command
    }
}

enum ExternalTunnelStatus: String {
    case communicating = "OpenAI 통신 정상"
    case pollUnconfirmed = "터널 준비됨 · 최근 OpenAI 통신 확인 안 됨"
    case notReady = "터널 응답 있음 · 준비 안 됨"
    case unreachable = "터널 상태 응답 없음"
    case probeFailed = "터널 상태를 확인할 수 없음"
    case clientMissing = "tunnel-client가 설치되어 있지 않음"
    case stopped = "중지됨"
    case starting = "실행 중 · 연결 확인 중"
    case launchFailed = "터널 프로세스 종료 · 프로필 확인 필요"

    static let pollingWindowMinutes = 2

    private struct HealthReport: Decodable {
        struct Check: Decodable {
            let ok: Bool
            let value: Double?
        }
        struct ProcessCheck: Decodable { let running: Bool }
        let healthz: Check
        let readyz: Check
        let process: ProcessCheck?
        let controlPlanePoll: Check?

        enum CodingKeys: String, CodingKey {
            case healthz, readyz, process
            case controlPlanePoll = "control_plane_poll"
        }
    }

    init(healthOutput: Data, now: Date = Date()) {
        guard let report = try? JSONDecoder().decode(HealthReport.self, from: healthOutput) else {
            self = .probeFailed
            return
        }
        guard report.healthz.ok, report.process?.running != false else { self = .unreachable; return }
        guard report.readyz.ok else { self = .notReady; return }
        guard let poll = report.controlPlanePoll, poll.ok, let timestamp = poll.value, timestamp > 0 else {
            self = .pollUnconfirmed
            return
        }
        let age = now.timeIntervalSince1970 - timestamp
        self = (0...Double(Self.pollingWindowMinutes * 60)).contains(age) ? .communicating : .pollUnconfirmed
    }

    static func check(_ address: URL, using executable: URL?, pid: Int? = nil) async -> Self {
        guard let executable else { return .clientMissing }
        return await Task.detached(priority: .utility) {
            let process = Process()
            let output = Pipe()
            process.executableURL = executable
            process.arguments = ["health", "--url", address.absoluteString, "--require-control-plane-poll", "--json"]
            if let pid { process.arguments?.append(contentsOf: ["--pid", String(pid)]) }
            process.environment = ["PATH": "/usr/bin:/bin"]
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                let data = try output.fileHandleForReading.readToEnd() ?? Data()
                process.waitUntilExit()
                // The CLI also emits the JSON report when a health check exits unsuccessfully.
                return Self(healthOutput: data)
            } catch {
                return .probeFailed
            }
        }.value
    }
}
