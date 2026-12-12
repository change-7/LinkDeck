import AppKit
import Darwin

actor StableWhisperMCPClient {
    private let diagnosticLog: LinkDeckDiagnosticLog
    private var process: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private var buffer = Data()
    private var sequence = 0
    private struct ToolCatalogSource: Equatable {
        let executable: URL
        let arguments: [String]
        let binary: NSDictionary
        let manifest: NSDictionary?

        init?(executable: URL, arguments: [String]) {
            guard let binary = Self.identity(executable) else { return nil }
            self.executable = executable
            self.arguments = arguments
            self.binary = binary
            self.manifest = Self.identity(executable.deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Resources/linkdeck.json"))
        }

        private static func identity(_ url: URL) -> NSDictionary? {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path) else { return nil }
            let keys: [FileAttributeKey] = [.systemNumber, .systemFileNumber, .modificationDate, .size]
            return NSDictionary(dictionary: attributes.filter { keys.contains($0.key) })
        }
    }

    private var toolCatalog: (source: ToolCatalogSource, expires: ContinuousClock.Instant, data: Data)?
    private var catalogSourceAtLaunch: ToolCatalogSource?
    private var toolsCanChange = true
    private let jobsDirectory: URL
    private let idleTimeout: Duration
    private let repeatedCallIdleTimeout: Duration?
    private var lastToolCall: ContinuousClock.Instant?
    private var extendIdle = false
    private var idleTask: Task<Void, Never>?
    private var pendingJobs: [String: (tool: String, idArgument: String)] = [:]
    private var unknownJob = false
    private var settledJobs: Set<String> = []
    private let chatView: Bool
    private let activityStateTools: [String]
    private var chatViewTasks: Set<String> = []
    private var chatViewAnswerPending = false
    private var chatViewPendingPanels: Set<Int> = []
    private let terminateChatView: @Sendable () async -> Bool
    private let launchChatView: @Sendable (URL) async throws -> Void

    init(jobsDirectory: URL = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support/Stable Whisper/linkdeck-mcp-jobs"), idleTimeout: Duration = .seconds(300), repeatedCallIdleTimeout: Duration? = nil, chatView: Bool = false, activityStateTools: [String] = [], terminateChatView: @escaping @Sendable () async -> Bool = StableWhisperMCPClient.quitChatView, launchChatView: @escaping @Sendable (URL) async throws -> Void = StableWhisperMCPClient.launchChatView, diagnosticLog: LinkDeckDiagnosticLog = .shared) {
        self.diagnosticLog = diagnosticLog
        self.jobsDirectory = jobsDirectory
        self.idleTimeout = idleTimeout
        self.repeatedCallIdleTimeout = repeatedCallIdleTimeout
        self.chatView = chatView
        self.activityStateTools = activityStateTools
        self.terminateChatView = terminateChatView
        self.launchChatView = launchChatView
    }

    func stop() {
        toolCatalog = nil
        stopProcess()
    }

    private func stopProcess() {
        lastToolCall = nil
        extendIdle = false
        catalogSourceAtLaunch = nil
        toolsCanChange = true
        idleTask?.cancel()
        idleTask = nil
        pendingJobs.removeAll()
        unknownJob = false
        settledJobs.removeAll()
        try? input?.close()
        if let process, process.isRunning { process.terminate() }
        try? output?.close()
        process = nil
        input = nil
        output = nil
        buffer.removeAll()
    }

    func isRunning() -> Bool { process?.isRunning == true }

    func isWorking() async -> Bool {
        guard process?.isRunning == true else { return false }
        if hasActiveJobs() { return true }
        for tool in chatView ? ["chatgpt_state"] : activityStateTools {
            if let reply = try? exchange(["method": "tools/call", "params": ["name": tool, "arguments": [:]]]),
               let state = toolObject(reply), Self.chatViewIsWorking(state) { return true }
        }
        return false
    }

    func toolDefinitions(executable: URL, arguments: [String] = ["--mcp"]) async throws -> Data {
        let source = ToolCatalogSource(executable: executable, arguments: arguments)
        if let cached = toolCatalog, cached.source == source, cached.expires > .now {
            return cached.data
        }
        toolCatalog = nil
        var cursor: String?
        var definitions: [[String: Any]] = []
        for _ in 0..<20 {
            let request = try JSONSerialization.data(withJSONObject: [
                "method": "tools/list", "params": cursor.map { ["cursor": $0] } ?? [:]
            ])
            let response = try await self.request(request, executable: executable, arguments: arguments)
            guard let reply = try JSONSerialization.jsonObject(with: response) as? [String: Any],
                  let result = reply["result"] as? [String: Any],
                  let tools = result["tools"] as? [[String: Any]] else {
                throw failure("MCP 도구 목록을 읽지 못했습니다.")
            }
            definitions.append(contentsOf: tools)
            cursor = result["nextCursor"] as? String
            if cursor == nil {
                let data = try JSONSerialization.data(withJSONObject: definitions)
                if data.count <= 1_048_576, !toolsCanChange, let source, source == catalogSourceAtLaunch {
                    toolCatalog = (source, .now.advanced(by: .seconds(900)), data)
                }
                return data
            }
        }
        throw failure("도구 목록은 최대 20페이지까지 지원합니다.")
    }

    func request(_ data: Data, executable: URL, arguments: [String] = ["--mcp"]) async throws -> Data {
        try Task.checkCancellation()
        idleTask?.cancel()
        defer { scheduleIdleStop() }
        if process?.isRunning != true {
            stopProcess()
            catalogSourceAtLaunch = ToolCatalogSource(executable: executable, arguments: arguments)
            let child = Process()
            let stdin = Pipe()
            let stdout = Pipe()
            child.executableURL = executable
            child.arguments = arguments
            child.standardInput = stdin
            child.standardOutput = stdout
            child.standardError = FileHandle.nullDevice
            // Keep LinkDeck's API keys out of the child process.
            child.environment = ["HOME": NSHomeDirectory(), "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
                                 "STABLE_WHISPER_MCP_JOBS": jobsDirectory.path]
            let started = ContinuousClock.now
            do { try child.run() }
            catch {
                recordStage("spawn", executable: executable, since: started, outcome: "launch_failed", code: (error as NSError).code)
                throw error
            }
            recordStage("spawn", executable: executable, since: started, outcome: "success")
            process = child
            input = stdin.fileHandleForWriting
            output = stdout.fileHandleForReading
            let initializationStart = ContinuousClock.now
            do {
                let initialized = try exchange(["method": "initialize", "params": ["protocolVersion": "2025-06-18",
                    "capabilities": [:], "clientInfo": ["name": "LinkDeck", "version": "1.0.0"]]])
                let reply = try JSONSerialization.jsonObject(with: initialized) as? [String: Any]
                guard let result = reply?["result"] as? [String: Any] else { throw failure("위스퍼 MCP 초기화에 실패했습니다.") }
                let capabilities = result["capabilities"] as? [String: Any]
                let tools = capabilities?["tools"] as? [String: Any]
                toolsCanChange = tools?["listChanged"] as? Bool == true
                try write(["jsonrpc": "2.0", "method": "notifications/initialized"])
                recordStage("handshake", executable: executable, since: initializationStart, outcome: "success")
            } catch {
                recordStage("handshake", executable: executable, since: initializationStart,
                            outcome: "initialization_failed", code: (error as NSError).code)
                stop()
                throw error
            }
        }
        guard let request = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw failure("잘못된 위스퍼 요청입니다.")
        }
        do {
            if chatView, request["method"] as? String == "tools/call" {
                let readyStart = ContinuousClock.now
                var readiness = "launch_failed"
                defer { recordStage("chat_view_ready", executable: executable, since: readyStart, outcome: readiness) }
                try await launchChatView(executable)
                readiness = "readiness_failed"
                let deadline = ContinuousClock.now.advanced(by: .seconds(8))
                while true {
                    // Probe readiness before sending a task; retrying the task could duplicate work.
                    let state = try exchange(["method": "tools/call", "params": ["name": "chatgpt_state", "arguments": [:]]])
                    if toolObject(state) != nil {
                        readiness = "success"
                        break
                    }
                    guard ContinuousClock.now < deadline else {
                        readiness = "readiness_timeout"
                        throw failure("챗뷰를 실행했지만 API가 준비되지 않았습니다. 챗뷰의 연결 설정을 확인하세요.")
                    }
                    try await Task.sleep(for: .milliseconds(200))
                }
            }
            let reply = try exchange(request)
            if request["method"] as? String == "tools/call",
               let params = request["params"] as? [String: Any], let name = params["name"] as? String {
                // Internal status probes use exchange() directly and never extend the idle window.
                if repeatedCallIdleTimeout != nil, !activityStateTools.contains(name) {
                    let now = ContinuousClock.now
                    extendIdle = lastToolCall.map { $0.duration(to: now) <= idleTimeout } ?? false
                    lastToolCall = now
                }
                observeJob(reply, tool: name)
                if chatView { observeChatView(reply, tool: name, arguments: params["arguments"] as? [String: Any] ?? [:]) }
            }
            return reply
        }
        catch is CancellationError { throw CancellationError() }
        catch { stop(); throw error }
    }

    private func scheduleIdleStop() {
        guard process?.isRunning == true else { return }
        let timeout = extendIdle ? (repeatedCallIdleTimeout ?? idleTimeout) : idleTimeout
        idleTask = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.stopIfIdle()
        }
    }

    private func stopIfIdle() async {
        guard !Task.isCancelled else { return }
        if chatView {
            guard let reply = try? exchange(["method": "tools/call", "params": ["name": "chatgpt_state", "arguments": [:]]]),
                  let state = toolObject(reply) else {
                scheduleIdleStop()
                return
            }
            guard chatViewTasks.isEmpty, !chatViewAnswerPending, chatViewPendingPanels.isEmpty,
                  Self.chatViewCanQuit(state) else {
                scheduleIdleStop()
                return
            }
            let terminated = await terminateChatView()
            guard !Task.isCancelled else { return }
            if !terminated { scheduleIdleStop(); return }
        }
        for (id, status) in pendingJobs {
            if let reply = try? exchange(["method": "tools/call", "params": ["name": status.tool, "arguments": [status.idArgument: id]]]) {
                observeJob(reply, tool: status.tool)
            }
        }
        if pendingJobs.isEmpty && !unknownJob { stopProcess() }
        else { scheduleIdleStop() }
    }

    private func observeJob(_ data: Data, tool: String) {
        if let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           reply["error"] != nil || (reply["result"] as? [String: Any])?["isError"] as? Bool == true { return }
        let job = toolObject(data)
        let statusTool: (tool: String, idArgument: String)?
        switch tool {
        case "start_transcription": statusTool = ("get_transcription_status", "job_id")
        case "start_download": statusTool = ("get_download_status", "job_id")
        case "burn_subtitles": statusTool = ("get_subtitle_status", "job_id")
        case "create_miu_event", "update_miu_event", "sync_miu_calendar":
            if job?["dryRun"] as? Bool == true { return }
            statusTool = ("get_miu_job_status", "jobID")
        case "control_device", "start_status_read": statusTool = ("get_job_status", "jobID")
        case "receive_files", "receive_all", "cancel_inbox_files", "cancel_outbox_files", "send_text", "send_files", "add_inbox_files": statusTool = ("get_job", "id")
        default: statusTool = nil
        }
        guard let job, let id = (job["jobID"] ?? job["job_id"] ?? job["id"]) as? String else {
            if statusTool != nil { unknownJob = true }
            return
        }
        let state = (job["state"] ?? job["phase"] ?? job["status"]) as? String
        if ["completed", "succeeded", "partial_failure", "failed", "cancelled", "canceled", "interrupted"].contains(state ?? "") {
            pendingJobs.removeValue(forKey: id)
            settledJobs.insert(id)
        } else if let statusTool { pendingJobs[id] = statusTool }
    }

    func hasActiveJobs() -> Bool {
        guard process?.isRunning == true else { return false }
        for (id, status) in pendingJobs {
            if let reply = try? exchange(["method": "tools/call", "params": ["name": status.tool, "arguments": [status.idArgument: id]]]) {
                observeJob(reply, tool: status.tool)
            }
        }
        return unknownJob || !pendingJobs.isEmpty
    }

    func rotateSettledConnection(limit: Int) {
        if settledJobs.count >= limit && !hasActiveJobs() { stop() }
    }

    private func toolObject(_ data: Data) -> [String: Any]? {
        guard let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = reply["result"] as? [String: Any], result["isError"] as? Bool != true else { return nil }
        var job = result["structuredContent"] as? [String: Any]
        if job == nil, let content = result["content"] as? [[String: Any]] {
            job = content.compactMap { item -> [String: Any]? in
                guard let text = item["text"] as? String else { return nil }
                return (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
            }.first
        }
        return job
    }

    private func observeChatView(_ data: Data, tool: String, arguments: [String: Any]) {
        guard let result = toolObject(data) else {
            if ["chat_view_start_task", "chat_view_start_image_task", "chatgpt_send_text"].contains(tool) { chatViewAnswerPending = true }
            return
        }
        diagnosticLog.recordChatViewTask(result, tool: tool)
        if ["chat_view_start_task", "chat_view_start_image_task"].contains(tool) {
            if let id = result["taskId"] as? String { chatViewTasks.insert(id) }
            else { chatViewAnswerPending = true }
        }
        if ["chat_view_task_status", "chat_view_image_task_status", "chatgpt_cancel_task"].contains(tool),
           let id = result["taskId"] as? String,
           let status = result["status"] as? String,
           ["completed", "partial", "failed", "cancelled", "interrupted"].contains(status),
           (result["integration"] as? [String: Any])?["lateAnswerPossible"] as? Bool != true,
           (result["integration"] as? [String: Any])?["activeGeneration"] as? Bool != true,
           (result["failure"] as? [String: Any])?["lateAnswerPossible"] as? Bool != true {
            chatViewTasks.remove(id)
        }
        if tool == "chatgpt_send_text" {
            if let panels = result["panels"] as? [[String: Any]] {
                chatViewPendingPanels.formUnion(panels.compactMap { $0["ok"] as? Bool == true ? $0["panelIndex"] as? Int : nil })
            } else { chatViewAnswerPending = true }
        }
        if ["chatgpt_copy_latest_answer", "chatgpt_collect_latest_answer"].contains(tool),
           let index = arguments["panel_index"] as? Int, let answer = result["answer"] as? String, !answer.isEmpty {
            chatViewPendingPanels.remove(index)
        }
    }

    nonisolated static func chatViewCanQuit(_ state: [String: Any]) -> Bool {
        guard let presentation = state["presentation"] as? [String: Any],
              presentation["mode"] as? String == "codex",
              presentation["windowHidden"] as? Bool == true,
              presentation["humanInterventionRequired"] as? Bool == false,
              state["activeTaskCount"] as? Int == 0,
              let busy = state["busyPanelIndices"] as? [Int], busy.isEmpty,
              let panels = state["panels"] as? [[String: Any]] else { return false }
        return panels.allSatisfy {
            $0["taskBusy"] as? Bool == false && $0["promptBusy"] as? Bool == false
                && $0["isLoading"] as? Bool == false && $0["queuedTaskCount"] as? Int == 0
                && ["idle", "completed"].contains($0["state"] as? String ?? "")
        }
    }

    nonisolated static func chatViewIsWorking(_ state: [String: Any]) -> Bool {
        if (state["activeTaskCount"] as? Int ?? 0) > 0 { return true }
        if let busy = state["busyPanelIndices"] as? [Int], !busy.isEmpty { return true }
        return (state["panels"] as? [[String: Any]] ?? []).contains {
            $0["taskBusy"] as? Bool == true || $0["promptBusy"] as? Bool == true
                || $0["isLoading"] as? Bool == true || ($0["queuedTaskCount"] as? Int ?? 0) > 0
        }
    }

    static func quitChatView() async -> Bool {
        await MainActor.run {
            guard !Task.isCancelled else { return false }
            let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.pdg.ChatGPTSplitView")
            guard apps.allSatisfy({ !$0.isActive }) else { return false }
            return apps.allSatisfy { $0.terminate() }
        }
    }

    @MainActor
    static func launchChatView(_ executable: URL) async throws {
        if NSRunningApplication.runningApplications(withBundleIdentifier: "com.pdg.ChatGPTSplitView").contains(where: { !$0.isTerminated }) { return }
        let app = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.arguments = ["--automation-launch"]
        _ = try await NSWorkspace.shared.openApplication(at: app, configuration: configuration)
    }

    private func failure(_ text: String) -> NSError {
        NSError(domain: "LinkDeck.WhisperMCP", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
    }

    private func write(_ object: [String: Any]) throws {
        guard let input else { throw failure("위스퍼 MCP 연결이 없습니다.") }
        try input.write(contentsOf: JSONSerialization.data(withJSONObject: object) + Data([10]))
    }

    private func recordStage(_ method: String, executable: URL, since start: ContinuousClock.Instant,
                             outcome: String, code: Int? = nil) {
        let elapsed = start.duration(to: .now).components
        diagnosticLog.record("app.request.completed", method: method, app: executable.lastPathComponent,
                             outcome: outcome, code: code,
                             elapsedMS: Int(elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000))
    }

    private func exchange(_ request: [String: Any]) throws -> Data {
        // Once an app has received the request, read its reply so its job ID is still tracked.
        try Task.checkCancellation()
        let log = diagnosticLog
        let requestID = LinkDeckRequestContext.id ?? UUID().uuidString
        let method = request["method"] as? String
        let tool = (request["params"] as? [String: Any])?["name"] as? String
        let app = process?.executableURL?.lastPathComponent
        let started = ContinuousClock.now
        var outcome = "write_failed"
        var code: Int?
        log.record("app.request.started", requestID: requestID, method: method, tool: tool, app: app)
        defer {
            let elapsed = started.duration(to: .now).components
            log.record("app.request.completed", requestID: requestID, method: method, tool: tool, app: app,
                outcome: outcome, code: code, elapsedMS: Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000))
        }
        sequence += 1
        let id = sequence
        var request = request
        request["jsonrpc"] = "2.0"
        request["id"] = id
        do { try write(request) }
        catch {
            code = (error as NSError).code
            throw error
        }
        outcome = "connection_missing"
        guard let output else { throw failure("위스퍼 MCP 연결이 없습니다.") }
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while ContinuousClock.now < deadline {
            while let newline = buffer.firstIndex(of: 10) {
                let line = Data(buffer[..<newline])
                buffer.removeSubrange(...newline)
                guard let reply = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                    outcome = "invalid_response"
                    throw failure("위스퍼 MCP가 잘못된 응답을 반환했습니다.")
                }
                if reply["method"] as? String == "notifications/tools/list_changed" {
                    toolCatalog = nil
                    toolsCanChange = true
                }
                if reply["id"] as? Int == id {
                    outcome = LinkDeckDiagnosticLog.responseOutcome(line)
                    code = (reply["error"] as? [String: Any])?["code"] as? Int
                    return line
                }
            }
            var descriptor = pollfd(fd: output.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, 100)
            if ready < 0 {
                if errno == EINTR { continue }
                code = Int(errno)
                outcome = "read_failed"
                throw failure("위스퍼 MCP 응답을 읽지 못했습니다.")
            }
            if ready > 0 {
                let chunk = output.availableData
                guard !chunk.isEmpty else {
                    outcome = "app_exited"
                    throw failure("위스퍼 MCP가 종료되었습니다. 앱 설치와 엔진 설정을 확인하세요.")
                }
                buffer.append(chunk)
                guard buffer.count <= 4_194_304 else {
                    outcome = "response_too_large"
                    throw failure("위스퍼 MCP 응답이 너무 큽니다.")
                }
            }
        }
        outcome = "timeout"
        throw failure("위스퍼 MCP 응답 시간이 초과되었습니다. 작업 목록을 확인한 뒤 재시도하세요.")
    }
}

@MainActor
enum StableWhisperMCPBridge {
    static let prefix = "linkdeck_whisper_"
    static let allowedTools: Set<String> = ["start_transcription", "list_transcriptions", "get_transcription_status",
                                           "cancel_transcription", "get_subtitle", "save_translated_subtitle"]

    static func executable() -> URL? {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.pdg.stablewhisper"),
              let executable = Bundle(url: app)?.executableURL,
              FileManager.default.isExecutableFile(atPath: executable.path) else { return nil }
        return executable
    }

    static func response(to data: Data, client: StableWhisperMCPClient, executable: URL?,
                         fallback: () -> (status: Int, body: Data)) async -> (status: Int, body: Data) {
        guard let request = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let method = request["method"] as? String, let id = request["id"] else { return fallback() }
        let params = request["params"] as? [String: Any] ?? [:]
        let name = params["name"] as? String ?? ""
        guard method == "tools/list" || (method == "tools/call" && name.hasPrefix(prefix)) else { return fallback() }
        func encoded(_ object: [String: Any]) -> (status: Int, body: Data) {
            (200, (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
        }
        do {
            guard let executable else {
                if method == "tools/list" { return fallback() }
                throw NSError(domain: "LinkDeck.WhisperMCP", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "Stable Whisper 앱을 설치하세요."])
            }
            if method == "tools/list" {
                let upstream = try await client.toolDefinitions(executable: executable)
                guard let tools = try JSONSerialization.jsonObject(with: upstream) as? [[String: Any]] else {
                    throw NSError(domain: "LinkDeck.WhisperMCP", code: 1, userInfo: [NSLocalizedDescriptionKey: "위스퍼 도구 목록을 읽지 못했습니다."])
                }
                let forwarded = tools.compactMap { tool -> [String: Any]? in
                    guard let name = tool["name"] as? String, allowedTools.contains(name) else { return nil }
                    var tool = tool
                    tool["name"] = prefix + name
                    tool["description"] = "Stable Whisper via LinkDeck. " + (tool["description"] as? String ?? "")
                    return tool
                }
                var local = try JSONSerialization.jsonObject(with: fallback().body) as? [String: Any] ?? [:]
                var localResult = local["result"] as? [String: Any] ?? [:]
                localResult["tools"] = (localResult["tools"] as? [[String: Any]] ?? []) + forwarded
                local["result"] = localResult
                return encoded(local)
            }
            let upstreamName = String(name.dropFirst(prefix.count))
            guard allowedTools.contains(upstreamName), params["arguments"] == nil || params["arguments"] is [String: Any] else {
                return encoded(["jsonrpc": "2.0", "id": id, "error": ["code": -32602, "message": "Invalid Whisper tool or arguments"]])
            }
            let upstream = try await client.request(JSONSerialization.data(withJSONObject: ["method": "tools/call",
                "params": ["name": upstreamName, "arguments": params["arguments"] ?? [:]]]), executable: executable)
            var reply = try JSONSerialization.jsonObject(with: upstream) as? [String: Any] ?? [:]
            reply["id"] = id
            return encoded(reply)
        } catch {
            return encoded(["jsonrpc": "2.0", "id": id, "result": ["isError": true,
                "content": [["type": "text", "text": error.localizedDescription]]]])
        }
    }
}
