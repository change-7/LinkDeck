import AppKit
import Observation

struct LinkDeckTunnelLaunch {
    static func supervisedArguments(executable: String, arguments: [String], ownerPID: Int32 = getpid()) -> [String] {
        ["-c", """
        owner="$1"; shift
        "$@" & child=$!
        trap 'kill "$child" 2>/dev/null || true' EXIT
        trap 'exit 0' HUP INT TERM
        while kill -0 "$owner" 2>/dev/null && kill -0 "$child" 2>/dev/null; do sleep 1; done
        kill "$child" 2>/dev/null || true
        wait "$child"
        """, "linkdeck-tunnel", String(ownerPID), executable] + arguments
    }
    let arguments: [String]
    let environment: [String: String]

    init(tunnelID: String, apiKey: String, serverURL: URL, localToken: String, healthFile: String) {
        arguments = ["run", "--control-plane.tunnel-id", tunnelID,
                     "--control-plane.api-key", "env:LINKDECK_TUNNEL_API_KEY",
                     "--mcp.server-url", serverURL.absoluteString,
                     "--mcp.extra-headers", "Authorization: env:LINKDECK_MCP_AUTHORIZATION",
                     "--mcp.discovery-extra-headers", "Authorization: env:LINKDECK_MCP_AUTHORIZATION",
                     "--health.listen-addr", "127.0.0.1:0", "--health.url-file", healthFile]
        environment = ["HOME": FileManager.default.homeDirectoryForCurrentUser.path,
                       "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
                       "TMPDIR": FileManager.default.temporaryDirectory.path,
                       "LINKDECK_TUNNEL_API_KEY": apiKey,
                       "LINKDECK_MCP_AUTHORIZATION": "Bearer " + localToken]
    }
}

@MainActor
@Observable
final class ChatGPTTunnelController {
    var tunnelID: String
    var apiKey = ""
    var autoConnect: Bool {
        didSet { preferences.set(autoConnect, forKey: "linkdeck.chatgpt-auto-connect") }
    }
    private(set) var isActive = false
    private(set) var isReady = false
    private(set) var message = "연결 안 됨"
    private(set) var lastAction = ""
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var server: LinkDeckMCPServer?
    @ObservationIgnored private var process: Process?
    @ObservationIgnored private let preferences: UserDefaults
    @ObservationIgnored private let readCredential: () throws -> String?
    @ObservationIgnored private let saveCredential: (String) throws -> Void
    @ObservationIgnored private let deleteCredential: () throws -> Void
    @ObservationIgnored private var attemptedStartupConnection = false

    init(preferences: UserDefaults = UserDefaults(suiteName: "com.pdg.chatgpt-micro-launchpad.native") ?? .standard,
         readCredential: @escaping () throws -> String? = LinkDeckTunnelKeychain.read,
         saveCredential: @escaping (String) throws -> Void = LinkDeckTunnelKeychain.save,
         deleteCredential: @escaping () throws -> Void = LinkDeckTunnelKeychain.delete) {
        self.preferences = preferences
        self.readCredential = readCredential
        self.saveCredential = saveCredential
        self.deleteCredential = deleteCredential
        tunnelID = preferences.string(forKey: "linkdeck.chatgpt-tunnel-id") ?? ""
        autoConnect = preferences.object(forKey: "linkdeck.chatgpt-auto-connect") as? Bool ?? true
    }

    static var executable: URL? {
        ["/opt/homebrew/bin/tunnel-client", "/usr/local/bin/tunnel-client"]
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) }).map { URL(fileURLWithPath: $0) }
    }

    func connect(store: LaunchpadStore, folderSyncStore: FolderPairStore, codex: CodexAppServerClient, runner: MacActionRunner) {
        guard !isActive else { return }
        guard let executable = Self.executable else {
            message = "tunnel-client가 없습니다. 안내의 설치 명령을 먼저 실행하세요."
            return
        }
        let configuration: (id: String, key: String)
        do { configuration = try savedConfiguration() }
        catch { message = error.localizedDescription; return }
        let (id, key) = configuration
        connect {
            await self.run(
                executable: executable,
                tunnelID: id,
                apiKey: key,
                store: store,
                folderSyncStore: folderSyncStore,
                codex: codex,
                runner: runner
            )
        }
    }

    func connect(
        run: @escaping @MainActor () async -> Void,
        retrySleep: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        guard task == nil else { return }
        LinkDeckDiagnosticLog.shared.record("tunnel.connecting")
        isActive = true
        isReady = false
        message = "터널 연결 중…"
        task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.isActive = false
                self.isReady = false
                if Task.isCancelled { self.message = "연결 안 됨" }
                self.task = nil
            }
            var delay = 1
            while !Task.isCancelled {
                await run()
                guard self.autoConnect, !Task.isCancelled else { break }
                LinkDeckDiagnosticLog.shared.record("tunnel.reconnecting", code: delay)
                self.message = "터널 연결 끊김 · \(delay)초 후 다시 연결합니다."
                do { try await retrySleep(.seconds(delay)) }
                catch { break }
                guard self.autoConnect else { break }
                delay = min(delay * 2, 30)
                self.message = "터널 연결 중…"
            }
        }
    }

    func savedConfiguration() throws -> (id: String, key: String) {
        let id = tunnelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let enteredKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = try enteredKey.isEmpty ? (readCredential() ?? "") : enteredKey
        guard id.hasPrefix("tunnel_"), id.count <= 128,
              id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }), !key.isEmpty else {
            throw NSError(domain: "LinkDeck.Tunnel", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "터널 ID와 런타임 API 키를 입력하세요."])
        }
        if !enteredKey.isEmpty { try saveCredential(key) }
        tunnelID = id
        preferences.set(id, forKey: "linkdeck.chatgpt-tunnel-id")
        preferences.set(autoConnect, forKey: "linkdeck.chatgpt-auto-connect")
        apiKey = ""
        return (id, key)
    }

    func connectOnStartup(store: LaunchpadStore, folderSyncStore: FolderPairStore, codex: CodexAppServerClient, runner: MacActionRunner) {
        guard !attemptedStartupConnection else { return }
        attemptedStartupConnection = true
        guard autoConnect, !tunnelID.isEmpty else { return }
        connect(store: store, folderSyncStore: folderSyncStore, codex: codex, runner: runner)
    }

    func forgetCredential() {
        guard !isActive else { return }
        do {
            try deleteCredential()
            apiKey = ""
            autoConnect = false
            message = "저장된 API 키를 삭제했습니다."
        } catch { message = error.localizedDescription }
    }

    func disconnect(disableAutoConnect: Bool = false) {
        if disableAutoConnect { autoConnect = false }
        guard isActive else { return }
        LinkDeckDiagnosticLog.shared.record("tunnel.disconnect_requested")
        message = "연결 종료 중…"
        isReady = false
        task?.cancel()
        server?.stop()
        if let process, process.isRunning { process.terminate() }
    }

    nonisolated static func probeHealth(executable: URL, arguments: [String], timeout: Duration = .seconds(5)) async -> Bool {
        guard !Task.isCancelled else { return false }
        let (results, completion) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let probe = Process()
        probe.executableURL = executable
        probe.arguments = arguments
        probe.environment = ["PATH": "/usr/bin:/bin", "HOME": FileManager.default.homeDirectoryForCurrentUser.path]
        probe.standardInput = FileHandle.nullDevice
        probe.standardOutput = FileHandle.nullDevice
        probe.standardError = FileHandle.nullDevice
        probe.terminationHandler = { process in
            completion.yield(process.terminationStatus == 0)
            completion.finish()
        }
        do { try probe.run() } catch { return false }
        let deadline = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            completion.yield(false)
            completion.finish()
        }
        defer {
            deadline.cancel()
            if probe.isRunning { kill(probe.processIdentifier, SIGKILL) }
        }
        for await ready in results { return ready }
        return false
    }

    private func run(
        executable: URL,
        tunnelID: String,
        apiKey: String,
        store: LaunchpadStore,
        folderSyncStore: FolderPairStore,
        codex: CodexAppServerClient,
        runner: MacActionRunner
    ) async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("linkdeck-tunnel-\(UUID())")
        let healthFile = directory.appendingPathComponent("health.url")
        let diagnosticPipe = Pipe()
        diagnosticPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                LinkDeckDiagnosticLog.shared.finishTunnelOutput()
            }
            else { LinkDeckDiagnosticLog.shared.consumeTunnelOutput(data) }
        }
        defer {
            diagnosticPipe.fileHandleForReading.readabilityHandler = nil
            try? diagnosticPipe.fileHandleForReading.close()
            try? diagnosticPipe.fileHandleForWriting.close()
            LinkDeckDiagnosticLog.shared.finishTunnelOutput()
        }
        let server = LinkDeckMCPServer(connectionTimeout: .seconds(60))
        server.instructionsProvider = { (store.customInstructions, store.customInstructionsRevision) }
        let pipeline = SubtitlePipelineRuntime.shared
        let whisper = pipeline.whisper
        self.server = server
        let cache = AppAPICatalogCache()
        @MainActor func catalog(for tool: String?) -> AppAPICatalog {
            let start = ContinuousClock.now
            defer { LinkDeckDiagnosticLog.shared.recordTiming("timing.app.discovery", since: start) }
            return cache.resolve(tool: tool, pagesRevision: store.buttonRevision) {
                RegisteredAppAPI.discover(buttons: LinkDeckMCPHandler.buttons(macPages: store.pages, phonePages: store.smartphonePages))
            }
        }
        // Previously the first forwarded RPC also resumed unfinished subtitle jobs.
        var needsResume = pipeline.manager?.batches.contains { $0.jobs.contains { !$0.state.terminal } } == true
        server.handle = { [weak self] data in
            let request = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let method = request?["method"] as? String
            let name = (request?["params"] as? [String: Any])?["name"] as? String ?? ""
            @MainActor func local() -> (status: Int, body: Data) {
                let buttons = ["linkdeck_list_buttons", "linkdeck_press_button", "linkdeck_quit_app"].contains(name)
                    ? LinkDeckMCPHandler.buttons(macPages: store.pages, phonePages: store.smartphonePages) : []
                return LinkDeckMCPHandler.response(to: data, buttons: buttons, customInstructions: store.customInstructions, folderSyncStore: folderSyncStore, codexUsage: codex.usageMCPPayload) { button in
                    try Task.checkCancellation()
                    let result = try runner.execute(button.action, commandFileID: button.commandFileID)
                    self?.lastAction = button.title + ": " + result
                    return result
                }
            }
            if name.hasPrefix("memo_"), let memo = await LinkDeckMemoMCP.response(to: data) { return memo }
            let appTool = name.hasPrefix("linkdeck_app_") && name != "linkdeck_app_api_status"
            let needsPipeline = appTool || name == "linkdeck_app_api_status" || name.hasPrefix(StableWhisperMCPBridge.prefix)
                || SubtitlePipelineMCPBridge.names.contains { "linkdeck_" + $0 == name }
            guard method == "tools/list" || (method == "tools/call" && needsPipeline) else {
                if needsResume {
                    needsResume = false
                    pipeline.prepare(catalog(for: nil))
                }
                return local()
            }
            needsResume = false
            let snapshot = catalog(for: method == "tools/call" && appTool ? name : nil)
            return await pipeline.response(to: data, catalog: snapshot) {
                await StableWhisperMCPBridge.response(to: data, client: whisper, executable: StableWhisperMCPBridge.executable(), fallback: local)
            }
        }
        server.onFailure = { [weak self, weak server] in
            guard let self, let server, self.server === server else { return }
            self.isReady = false
            if let process = self.process, process.isRunning { process.terminate() }
        }
        server.onRequestRejected = { [weak self] reason in self?.lastAction = "연결 요청 거부: " + reason }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            let url = try await server.start()
            try Task.checkCancellation()
            let launch = LinkDeckTunnelLaunch(tunnelID: tunnelID, apiKey: apiKey, serverURL: url,
                                              localToken: server.token, healthFile: healthFile.path)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = LinkDeckTunnelLaunch.supervisedArguments(executable: executable.path, arguments: launch.arguments)
            process.environment = launch.environment
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = diagnosticPipe
            process.standardError = diagnosticPipe
            try process.run()
            self.process = process
            LinkDeckDiagnosticLog.shared.record("tunnel.started")
            var misses = 0
            var wasReady = false
            while !Task.isCancelled && process.isRunning {
                let pid = process.processIdentifier
                let ready = await Self.probeHealth(executable: executable,
                    arguments: ["health", "--url-file", healthFile.path, "--pid", String(pid), "--require-control-plane-poll"])
                try Task.checkCancellation()
                guard process.isRunning else { break }
                if ready != isReady || (!ready && misses == 0) {
                    LinkDeckDiagnosticLog.shared.record("tunnel.health", outcome: ready ? "ready" : "unavailable")
                }
                isReady = ready
                if ready {
                    wasReady = true
                    misses = 0
                    message = "터널 연결됨 · ChatGPT에서 사용할 준비가 됐습니다."
                }
                else {
                    misses += 1
                    message = misses < 10 ? "터널 연결 확인 중…" : "터널 응답 없음 · 키와 터널 권한, 네트워크를 확인하세요."
                    if wasReady, autoConnect, misses >= 10 {
                        LinkDeckDiagnosticLog.shared.record("tunnel.health", outcome: "restarting")
                        break
                    }
                }
                try await Task.sleep(for: .seconds(3))
            }
            if !process.isRunning {
                LinkDeckDiagnosticLog.shared.record("tunnel.exited", code: Int(process.terminationStatus))
            }
            if !Task.isCancelled, !process.isRunning {
                message = "터널 실행이 종료됐습니다. 키와 터널 ID·권한을 확인하세요."
            }
        } catch {
            LinkDeckDiagnosticLog.shared.record("tunnel.failed", outcome: Task.isCancelled ? "cancelled" : "error", code: (error as NSError).code)
            message = Task.isCancelled ? "연결 안 됨" : "터널을 시작하지 못했습니다. 설치 상태와 연결 정보를 확인하세요."
        }
        isReady = false
        server.onFailure = nil
        server.stop()
        if let process = self.process {
            if process.isRunning { process.terminate() }
            await Task.detached {
                if process.isRunning {
                    for _ in 0..<20 {
                        if !process.isRunning { break }
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                }
                process.waitUntilExit()
            }.value
        }
        self.process = nil
        self.server = nil
        try? FileManager.default.removeItem(at: directory)
    }
}
