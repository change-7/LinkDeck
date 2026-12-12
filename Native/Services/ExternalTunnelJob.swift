import Foundation

struct ExternalTunnelCommand: Codable, Equatable, Sendable {
    static let asideExample = "/usr/bin/env -u OPENAI_API_KEY /opt/homebrew/bin/tunnel-client run --profile aside-chatgpt"

    let executable: String
    let profile: String
    let clearsOpenAIKey: Bool

    init?(_ input: String) {
        var tokens = input.split(whereSeparator: \.isWhitespace).map(String.init)
        let envPrefix = tokens.prefix(3)
        let clearsOpenAIKey = (envPrefix.first == "env" || envPrefix.first == "/usr/bin/env")
            && Array(envPrefix.dropFirst()) == ["-u", "OPENAI_API_KEY"]
        if clearsOpenAIKey { tokens.removeFirst(3) }
        guard tokens.count == 4, tokens[1] == "run", tokens[2] == "--profile",
              ["tunnel-client", "/opt/homebrew/bin/tunnel-client", "/usr/local/bin/tunnel-client"].contains(tokens[0]),
              tokens[3].range(of: #"\A[A-Za-z0-9][A-Za-z0-9_-]{0,79}\z"#, options: .regularExpression) != nil else { return nil }
        executable = tokens[0]
        profile = tokens[3]
        self.clearsOpenAIKey = clearsOpenAIKey
    }

    var text: String {
        (clearsOpenAIKey ? "/usr/bin/env -u OPENAI_API_KEY " : "") + executable + " run --profile " + profile
    }

    func resolvedExecutable(defaultExecutable: URL?) -> URL? {
        if executable == "tunnel-client" { return defaultExecutable }
        return FileManager.default.isExecutableFile(atPath: executable) ? URL(fileURLWithPath: executable) : nil
    }

    func programArguments(executable: URL, healthFile: URL) -> [String] {
        (clearsOpenAIKey ? ["/usr/bin/env", "-u", "OPENAI_API_KEY"] : [])
            + [executable.path, "run", "--profile", profile, "--health.listen-addr", "127.0.0.1:0",
               "--health.unix-socket=", "--health.url-file", healthFile.path]
    }
}

struct ExternalTunnelJob: Sendable {
    enum Status: Equatable {
        case stopped, running(Int), failed
    }

    enum Failure: LocalizedError {
        case clientMissing, launch, stop

        var errorDescription: String? {
            switch self {
            case .clientMissing: "등록한 경로에서 tunnel-client를 찾을 수 없습니다."
            case .launch: "백그라운드 터널을 시작하지 못했습니다."
            case .stop: "백그라운드 터널을 중지하지 못했습니다."
            }
        }
    }

    let command: ExternalTunnelCommand

    private var label: String { "com.pdg.linkdeck.external-tunnel." + command.profile }
    private var healthFile: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/com.pdg.chatgpt-micro-launchpad/external-tunnels", isDirectory: true)
            .appendingPathComponent(command.profile).appendingPathExtension("url")
    }

    static func status(from data: Data) -> Status {
        let output = String(decoding: data, as: UTF8.self)
        func value(for field: String) -> Int? {
            let pattern = #"(?m)^[ \t]*""# + field + #""[ \t]*=[ \t]*-?[0-9]+[ \t]*;"#
            guard let range = output.range(of: pattern, options: .regularExpression),
                  let number = output[range].split(separator: "=").last else { return nil }
            return Int(number.dropLast().trimmingCharacters(in: .whitespaces))
        }
        if let pid = value(for: "PID"), pid > 0 { return .running(pid) }
        if let exit = value(for: "LastExitStatus"), exit != 0 { return .failed }
        return .stopped
    }

    func snapshot(defaultExecutable: URL?) async -> ExternalTunnelSnapshot {
        let (status, address) = await Task.detached(priority: .utility) {
            let status = currentStatus()
            guard case .running = status,
                  let text = try? String(contentsOf: healthFile, encoding: .utf8) else { return (status, nil as URL?) }
            return (status, ExternalTunnel(name: command.profile, address: text)?.address)
        }.value
        switch status {
        case .stopped: return .init(status: .stopped)
        case .failed: return .init(status: .launchFailed)
        case .running(let pid):
            guard let address else { return .init(status: .starting, isRunning: true) }
            let health = await ExternalTunnelStatus.check(address, using: command.resolvedExecutable(defaultExecutable: defaultExecutable), pid: pid)
            return .init(status: health, address: address, isRunning: true)
        }
    }

    func start(defaultExecutable: URL?) async throws {
        guard let executable = command.resolvedExecutable(defaultExecutable: defaultExecutable) else { throw Failure.clientMissing }
        try await Task.detached(priority: .utility) {
            if case .running = currentStatus() { return }
            // launchctl retains a submitted job after its process exits.
            if try launchctl(["list", label]).code == 0 { try remove() }
            try FileManager.default.createDirectory(at: healthFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: healthFile.path) { try FileManager.default.removeItem(at: healthFile) }
            let arguments = ["submit", "-l", label, "-o", "/dev/null", "-e", "/dev/null", "--"]
                + command.programArguments(executable: executable, healthFile: healthFile)
            guard try launchctl(arguments).code == 0 else { throw Failure.launch }
        }.value
    }

    func stop() async throws {
        try await Task.detached(priority: .utility) { try remove() }.value
    }

    private func remove() throws {
        if try launchctl(["remove", label]).code != 0, try launchctl(["list", label]).code == 0 {
            throw Failure.stop
        }
    }

    private func currentStatus() -> Status {
        guard let result = try? launchctl(["list", label]), result.code == 0 else { return .stopped }
        return Self.status(from: result.data)
    }

    private func launchctl(_ arguments: [String]) throws -> (code: Int32, data: Data) {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = try output.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        return (process.terminationStatus, data)
    }
}

struct ExternalTunnelSnapshot: Sendable {
    let status: ExternalTunnelStatus
    var address: URL?
    var isRunning = false

    var dashboardURL: URL? { address?.appendingPathComponent("ui") }
}
