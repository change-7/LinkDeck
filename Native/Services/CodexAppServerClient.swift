import Foundation
import Observation

@MainActor
@Observable
final class CodexAppServerClient {
    static let usageRefreshInterval: TimeInterval = 30

    private(set) var activity: CodexActivity = .idle {
        didSet { if activity != oldValue { publishRemoteState() } }
    }
    private(set) var isConnected = false {
        didSet { if isConnected != oldValue { publishRemoteState() } }
    }
    private(set) var message = "Codex App Server에 연결하지 않았습니다." {
        didSet { if message != oldValue { publishRemoteState() } }
    }
    private(set) var weeklyUsage: CodexWeeklyUsage? {
        didSet { if weeklyUsage != oldValue { publishRemoteState() } }
    }
    private(set) var fiveHourUsage: CodexFiveHourUsage? {
        didSet { if fiveHourUsage != oldValue { publishRemoteState() } }
    }

    private let remoteBridge = CodexRemoteBridge()
    private var remoteSleepStatus = MacSleepStatus.current()
    private var lastIconPages: [SmartphonePage]?
    private var remoteIconAssets: [String: SmartphoneIconAsset] = [:]
    private var resetCredits: [CodexResetCredit]? {
        didSet { if resetCredits != oldValue { publishRemoteState() } }
    }
    private let phoneMicrophone = PhoneMicrophoneOutput()
    @ObservationIgnored var onPhoneMicrophoneActivityChanged: ((Bool) -> Void)?
    private var process: Process?
    private var connectionID: UUID?
    private var input: FileHandle?
    private var output: Pipe?
    private var errorOutput: Pipe?
    private var nextRequestID = 1
    private var pendingOutput = Data()
    private var pendingRequests: [Int: PendingRequest] = [:]
    private var requestTimeouts: [Int: Task<Void, Never>] = [:]
    private var activeThreadID: String?
    private var isUsingShellFallback = false
    private var desktopActivity: CodexActivity?
    private var pendingRemoteApproval: PendingRemoteApproval?
    private var desktopPendingApprovals: [CodexDesktopPendingApproval] = []
    private var desktopApprovalMonitorLastError: String?
    private var desktopApprovalResponseInFlightKey: String?
    private var remoteCompletionEventID = 0
    private var remoteActiveSessionCount = 0
    private var usageRefreshTask: Task<Void, Never>?
    private var remoteHeartbeatTask: Task<Void, Never>?
    private var desktopApprovalMonitorTask: Task<Void, Never>?
    private var adbReverseTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var automaticReconnectCount = 0
    private var lastUsageRefreshAt: Date?
    private var lastUsageResponseAt: Date?
    private var remoteSmartphonePagesProvider: () -> [SmartphonePage] = SmartphoneDefaults.persistedPages
    @ObservationIgnored private var remoteSmartphonePagesDidChangeHandler: (([SmartphonePage]) -> Void)?
    private var remoteCodexPhoneThemeProvider: () -> CodexPhoneTheme = { .classic }
    private var remoteCompletionSoundProvider: () -> CodexRemoteCompletionSound = { .builtIn }
    private var remoteApprovalSoundProvider: () -> CodexRemoteApprovalSound = { .builtIn }
    private var localCompletionSoundHandler: () -> Void = {}
    private var localApprovalSoundHandler: () -> Void = {}
    private let configuredLaunch: (executableURL: URL, arguments: [String])?
    private let requestTimeout: Duration

    init(
        launch: (executableURL: URL, arguments: [String])? = nil,
        requestTimeout: Duration = .seconds(15)
    ) {
        configuredLaunch = launch
        self.requestTimeout = requestTimeout
    }

    private struct PendingRemoteApproval {
        let requestID: Int
        let title: String
        let detail: String
        let responseKind: ResponseKind
        let requestedPermissions: [String: Any]?
        let decisions: [CodexApprovalDecision]

        enum ResponseKind: Equatable {
            case decision
            case permissions
            case unsupported
        }

        var canRespond: Bool { responseKind != .unsupported && !decisions.isEmpty }
    }

    func startRemoteBridge() {
        if adbReverseTask == nil {
            adbReverseTask = Task.detached(priority: .utility) {
                while !Task.isCancelled {
                    ADBBridgeReverse.configureConnectedPhones()
                    try? await Task.sleep(for: .seconds(15))
                }
            }
        }
        remoteBridge.onMicrophoneAudio = { [weak self] data in self?.phoneMicrophone.enqueue(data) }
        remoteBridge.onBeforePhoneCommand = { [weak self] in self?.publishRemoteState() }
        remoteBridge.onMicrophoneStop = { [weak self] in self?.phoneMicrophone.stop() }
        remoteBridge.onPhoneMicrophoneActivityChanged = { [weak self] active in
            self?.onPhoneMicrophoneActivityChanged?(active)
        }
        remoteBridge.start()
        publishRemoteState()
        startRemoteHeartbeatLoop()
        startDesktopApprovalMonitorLoop()
    }

    func setRemoteCommandHandler(_ handler: @escaping @MainActor (CodexRemoteCommand) async -> CodexRemoteCommandResult) {
        remoteBridge.onCommand = handler
    }

    func setRemoteSmartphonePagesProvider(_ provider: @escaping () -> [SmartphonePage]) {
        remoteSmartphonePagesProvider = provider
        publishRemoteState()
    }

    func setRemoteSmartphonePagesDidChangeHandler(_ handler: @escaping ([SmartphonePage]) -> Void) {
        remoteSmartphonePagesDidChangeHandler = handler
    }

    func remoteSmartphonePagesDidChange(_ pages: [SmartphonePage]) {
        remoteSmartphonePagesDidChangeHandler?(pages)
    }

    func setRemoteCodexPhoneThemeProvider(_ provider: @escaping () -> CodexPhoneTheme) {
        remoteCodexPhoneThemeProvider = provider
        publishRemoteState()
    }

    func setRemoteCompletionSoundProvider(_ provider: @escaping () -> CodexRemoteCompletionSound) {
        remoteCompletionSoundProvider = provider
        publishRemoteState()
    }

    func setRemoteApprovalSoundProvider(_ provider: @escaping () -> CodexRemoteApprovalSound) {
        remoteApprovalSoundProvider = provider
        publishRemoteState()
    }

    var onRemoteSoundOutputTarget: ((CodexCompletionSoundOutputTarget) -> Void)?

    func setRemoteSoundOutputTarget(_ target: CodexCompletionSoundOutputTarget) {
        onRemoteSoundOutputTarget?(target)
    }

    func setLocalCompletionSoundHandler(_ handler: @escaping () -> Void) {
        localCompletionSoundHandler = handler
    }

    func setLocalApprovalSoundHandler(_ handler: @escaping () -> Void) {
        localApprovalSoundHandler = handler
    }

    func stopRemoteBridge() {
        adbReverseTask?.cancel()
        adbReverseTask = nil
        phoneMicrophone.stop()
        remoteHeartbeatTask?.cancel()
        remoteHeartbeatTask = nil
        desktopApprovalMonitorTask?.cancel()
        desktopApprovalMonitorTask = nil
        desktopPendingApprovals = []
        remoteBridge.stop()
    }

    func startPhoneMicrophone() -> String? { phoneMicrophone.start() }

    func stopPhoneMicrophone() { phoneMicrophone.stop() }

    private func startRemoteHeartbeatLoop() {
        guard remoteHeartbeatTask == nil else { return }
        remoteHeartbeatTask = Task { @MainActor [weak self] in
            var heartbeatCount = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, let self else { return }
                self.remoteBridge.sendHeartbeat()
                heartbeatCount += 1
                if heartbeatCount % 5 == 0 {
                    let sleepStatus = MacSleepStatus.current()
                    if self.remoteSleepStatus != sleepStatus {
                        self.remoteSleepStatus = sleepStatus
                        self.publishRemoteState()
                    }
                }
            }
        }
    }

    private func startDesktopApprovalMonitorLoop() {
        guard desktopApprovalMonitorTask == nil else { return }
        let monitor = CodexDesktopApprovalIPC.Monitor()
        let approvalCards = CodexDesktopApprovalCardMonitor()
        desktopApprovalMonitorTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                let approvals: [CodexDesktopPendingApproval]
                do {
                    approvals = try await monitor.pendingApprovals()
                } catch {
                    guard !Task.isCancelled, let self else { return }
                    let message = error.localizedDescription
                    if self.desktopApprovalMonitorLastError != message {
                        NSLog("LinkDeck Codex approval monitor failed: %@", message)
                        self.desktopApprovalMonitorLastError = message
                    }
                    let active = self.remoteActiveSessionCount > 0 || self.desktopActivity == .running
                        || self.desktopActivity == .waitingForApproval
                    if await approvalCards.hasNewCard(activelyWorking: active), !Task.isCancelled {
                        self.localApprovalSoundHandler()
                    }
                    try? await Task.sleep(for: .seconds(self.desktopApprovalPollingInterval))
                    continue
                }
                guard !Task.isCancelled, let self else { return }
                self.desktopApprovalMonitorLastError = nil
                if self.desktopPendingApprovals != approvals {
                    let newRequestArrived = approvals.contains { next in
                        !self.desktopPendingApprovals.contains { $0.requestKey == next.requestKey }
                    }
                    self.desktopPendingApprovals = approvals
                    if newRequestArrived { self.localApprovalSoundHandler() }
                    self.publishRemoteState()
                }
                try? await Task.sleep(for: .seconds(self.desktopApprovalPollingInterval))
            }
        }
    }

    func publishRemoteActivity(_ activity: CodexActivity) {
        desktopActivity = activity == .idle ? nil : activity
        publishRemoteState()
    }

    private var desktopApprovalPollingInterval: Double {
        Self.desktopApprovalPollingInterval(
            activeSessionCount: remoteActiveSessionCount,
            activity: desktopActivity ?? activity,
            hasPendingApproval: pendingRemoteApproval != nil || !desktopPendingApprovals.isEmpty
        )
    }

    static func desktopApprovalPollingInterval(activeSessionCount: Int, activity: CodexActivity, hasPendingApproval: Bool) -> Double {
        activeSessionCount > 0 || activity == .running || activity == .waitingForApproval || hasPendingApproval ? 0.5 : 2
    }

    func publishRemoteCompletion(taskID: DesktopCodexTaskID) {
        remoteCompletionEventID += 1
        localCompletionSoundHandler()
        publishRemoteState()
    }

    func publishRemoteSessionCount(_ count: Int) {
        remoteActiveSessionCount = max(0, count)
        publishRemoteState()
    }

    func connect() {
        guard process == nil else { return }
        reconnectTask?.cancel()
        reconnectTask = nil

        activity = .connecting
        message = "Codex App Server를 시작하는 중…"

        let launchedProcess = Process()
        let inputPipe = Pipe()
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        let connectionID = UUID()
        self.connectionID = connectionID

        let command = configuredLaunch ?? Self.launchCommand { FileManager.default.isExecutableFile(atPath: $0) }
        isUsingShellFallback = command.executableURL.path == "/bin/zsh"
        launchedProcess.executableURL = command.executableURL
        launchedProcess.arguments = command.arguments
        launchedProcess.standardInput = inputPipe
        launchedProcess.standardOutput = outputPipe
        launchedProcess.standardError = errorPipe
        launchedProcess.terminationHandler = { [weak self] process in
            Task { @MainActor in
                guard let self, self.connectionID == connectionID else { return }
                self.handleTermination(
                    status: process.terminationStatus,
                    reason: process.terminationReason
                )
            }
        }

        outputPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            Task { @MainActor in
                guard let self, self.connectionID == connectionID else { return }
                self.consumeProtocolData(data)
            }
        }
        errorPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let text = String(data: data, encoding: .utf8), !text.isEmpty else { return }
            Task { @MainActor in
                guard let self, self.connectionID == connectionID else { return }
                self.consumeDiagnostic(text)
            }
        }

        do {
            try launchedProcess.run()
            process = launchedProcess
            input = inputPipe.fileHandleForWriting
            output = outputPipe
            errorOutput = errorPipe
            sendRequest(
                method: "initialize",
                params: [
                    "clientInfo": ["name": "LinkDeck", "version": "1.0"],
                    "capabilities": [:]
                ],
                kind: .initialize
            )
        } catch {
            activity = .failed
            message = "Codex를 시작하지 못했습니다: \(error.localizedDescription)"
            cleanUpProcess()
        }
    }

    func disconnect() {
        let wasConnecting = reconnectTask != nil
        reconnectTask?.cancel()
        reconnectTask = nil
        automaticReconnectCount = 0
        guard process != nil || wasConnecting else { return }
        message = "Codex 연결을 종료했습니다."
        cleanUpProcess()
        isConnected = false
        activity = .idle
        weeklyUsage = nil
        fiveHourUsage = nil
        resetCredits = nil
        lastUsageResponseAt = nil
    }

    func usageMCPPayload() -> [String: Any] {
        Self.usageMCPPayload(connected: isConnected, fiveHour: fiveHourUsage, weekly: weeklyUsage,
                             credits: resetCredits, lastResponseAt: lastUsageResponseAt)
    }

    static func usageMCPPayload(connected: Bool, fiveHour: CodexFiveHourUsage?, weekly: CodexWeeklyUsage?,
                                credits: [CodexResetCredit]?, lastResponseAt: Date?, now: Date = Date()) -> [String: Any] {
        func window(_ percent: Int?, resetsAt: Date?) -> Any {
            guard let percent else { return NSNull() }
            let used = min(max(percent, 0), 100)
            return [
                "used_percent": used,
                "remaining_percent": 100 - used,
                "resets_at": (resetsAt?.ISO8601Format() as Any?) ?? NSNull()
            ] as [String: Any]
        }
        let expirations = credits?.map(\.expiresAt)
            .filter { $0.isFinite && $0 > now.timeIntervalSince1970 }
            .sorted()
            .map { Date(timeIntervalSince1970: $0).ISO8601Format() }
        return [
            "codex_connected": connected,
            "last_rate_limits_response_at": (lastResponseAt?.ISO8601Format() as Any?) ?? NSNull(),
            "five_hour": window(fiveHour?.usedPercent, resetsAt: fiveHour?.resetsAt),
            "weekly": window(weekly?.usedPercent, resetsAt: weekly?.resetsAt),
            "reset_credits": expirations.map {
                ["available_count": $0.count, "expires_at": $0] as [String: Any]
            } as Any? ?? NSNull()
        ]
    }

    func startTask(prompt: String, workingDirectory: String) {
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedDirectory = workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isConnected else {
            message = "먼저 Codex App Server에 연결하세요."
            return
        }
        guard !trimmedPrompt.isEmpty else {
            message = "Codex에 보낼 작업 내용을 입력하세요."
            return
        }
        guard trimmedDirectory.hasPrefix("/"), FileManager.default.fileExists(atPath: trimmedDirectory) else {
            message = "작업 폴더의 절대 경로를 확인하세요."
            return
        }

        desktopActivity = nil
        activity = .running
        message = "Codex 작업을 시작하는 중…"
        if let activeThreadID {
            startTurn(threadID: activeThreadID, prompt: trimmedPrompt, workingDirectory: trimmedDirectory)
        } else {
            sendRequest(
                method: "thread/start",
                params: [
                    "cwd": trimmedDirectory,
                    "approvalPolicy": "on-request"
                ],
                kind: .threadStart(prompt: trimmedPrompt, workingDirectory: trimmedDirectory)
            )
        }
    }

    func refreshWeeklyUsage() {
        guard isConnected,
              !pendingRequests.values.contains(where: { request in
                  if case .weeklyUsage = request { return true }
                  return false
              }) else { return }
        lastUsageRefreshAt = Date()
        sendRequest(method: "account/rateLimits/read", params: [:], kind: .weeklyUsage)
    }

    private func startUsageRefreshLoop() {
        guard usageRefreshTask == nil else { return }
        usageRefreshTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(Self.usageRefreshInterval * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                guard self.isConnected,
                      Self.shouldRefreshUsage(lastRefreshAt: self.lastUsageRefreshAt, now: Date()) else { continue }
                self.refreshWeeklyUsage()
            }
        }
    }

    private func startTurn(threadID: String, prompt: String, workingDirectory: String) {
        sendRequest(
            method: "turn/start",
            params: [
                "threadId": threadID,
                "cwd": workingDirectory,
                "approvalPolicy": "on-request",
                "input": [["type": "text", "text": prompt]]
            ],
            kind: .turnStart
        )
    }

    private func sendRequest(method: String, params: [String: Any], kind: PendingRequest) {
        let requestID = nextRequestID
        nextRequestID += 1
        pendingRequests[requestID] = kind
        requestTimeouts[requestID] = Task { [weak self, requestTimeout] in
            do { try await Task.sleep(for: requestTimeout) } catch { return }
            self?.expireRequest(requestID)
        }
        write(["id": requestID, "method": method, "params": params])
    }

    private func expireRequest(_ id: Int) {
        requestTimeouts.removeValue(forKey: id)
        guard let request = pendingRequests.removeValue(forKey: id) else { return }
        switch request {
        case .weeklyUsage:
            // Leave the last good values visible. The next refresh can send a new read.
            break
        case .initialize:
            isConnected = false
            activity = .failed
            message = "Codex App Server가 연결 요청에 응답하지 않았습니다."
            cleanUpProcess()
            scheduleReconnect()
        case .threadStart:
            activity = .failed
            message = "Codex 작업 시작 응답을 받지 못했습니다. 다시 요청하기 전에 작업 상태를 확인하세요."
        case .turnStart:
            // The request may already have been accepted. Do not replay it.
            message = "Codex 작업 시작 응답을 받지 못했습니다. 다시 요청하기 전에 작업 상태를 확인하세요."
        }
    }

    private func finishInitialization() {
        let initializing = pendingRequests.first { request in
            if case .initialize = request.value { return true }
            return false
        }
        if let id = initializing?.key {
            pendingRequests.removeValue(forKey: id)
            requestTimeouts.removeValue(forKey: id)?.cancel()
        }
        guard !isConnected else { return }
        automaticReconnectCount = 0
        sendNotification(method: "initialized", params: [:])
        isConnected = true
        activity = .idle
        message = "Codex App Server 연결됨"
        refreshWeeklyUsage()
        startUsageRefreshLoop()
    }

    private func sendNotification(method: String, params: [String: Any]) {
        write(["method": method, "params": params])
    }

    private func write(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object), var line = String(data: data, encoding: .utf8) else { return }
        line.append("\n")
        input?.write(line.data(using: .utf8) ?? Data())
    }

    private func consumeProtocolData(_ data: Data) {
        pendingOutput.append(data)
        while let newlineIndex = pendingOutput.firstIndex(of: 10) {
            let line = pendingOutput.prefix(upTo: newlineIndex)
            pendingOutput.removeSubrange(...newlineIndex)
            guard !line.isEmpty,
                  let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            handleProtocolObject(object)
        }
    }

    private func handleProtocolObject(_ object: [String: Any]) {
        if let method = object["method"] as? String {
            if method == "initialize" {
                finishInitialization()
                return
            }
            if let requestID = object["id"] as? Int,
               Self.isRemoteApprovalRequest(method) {
                let params = object["params"] as? [String: Any] ?? [:]
                pendingRemoteApproval = PendingRemoteApproval(
                    requestID: requestID,
                    title: Self.remoteApprovalTitle(for: method),
                    detail: Self.remoteApprovalDetail(from: params),
                    responseKind: Self.remoteApprovalResponseKind(for: method),
                    requestedPermissions: params["permissions"] as? [String: Any],
                    decisions: Self.remoteApprovalDecisions(method: method, params: params)
                )
                localApprovalSoundHandler()
                if Self.shouldResetDesktopActivity(
                    for: .waitingForApproval,
                    desktopActivity: desktopActivity,
                    previousAppServerActivity: activity
                ) {
                    desktopActivity = nil
                }
                activity = .waitingForApproval
                message = "Codex 승인을 기다리는 중"
                return
            }
            if method == "serverRequest/resolved" {
                if let params = object["params"] as? [String: Any],
                   let requestID = params["requestId"] as? Int,
                   pendingRemoteApproval?.requestID == requestID {
                    pendingRemoteApproval = nil
                }
                return
            }
            if let eventActivity = CodexEventReducer.activity(for: method) {
                let previousAppServerActivity = activity
                if eventActivity != .waitingForApproval {
                    pendingRemoteApproval = nil
                }
                if Self.shouldResetDesktopActivity(
                    for: eventActivity,
                    desktopActivity: desktopActivity,
                    previousAppServerActivity: previousAppServerActivity
                ) {
                    // A new App Server turn supersedes the previous desktop completion.
                    // Without clearing this terminal value, the remote bridge can keep
                    // reporting COMPLETED until the transcript monitor catches up.
                    desktopActivity = nil
                }
                activity = eventActivity
                message = "Codex: \(eventActivity.title)"
            }
            return
        }

        guard let requestID = object["id"] as? Int,
              let request = pendingRequests.removeValue(forKey: requestID) else { return }
        requestTimeouts.removeValue(forKey: requestID)?.cancel()
        if let error = object["error"] as? [String: Any] {
            if case .weeklyUsage = request {
                // Rate-limit reads can fail transiently while a turn is
                // starting. Keep the last successful values for the remote UI.
                return
            }
            activity = .failed
            message = "Codex 오류: \((error["message"] as? String) ?? "알 수 없는 오류")"
            if case .initialize = request { cleanUpProcess() }
            return
        }

        switch request {
        case .initialize:
            finishInitialization()
        case let .threadStart(prompt, workingDirectory):
            guard let result = object["result"] as? [String: Any],
                  let thread = result["thread"] as? [String: Any],
                  let threadID = thread["id"] as? String else {
                activity = .failed
                message = "Codex 스레드를 만들지 못했습니다."
                return
            }
            activeThreadID = threadID
            startTurn(threadID: threadID, prompt: prompt, workingDirectory: workingDirectory)
        case .turnStart:
            desktopActivity = nil
            activity = .running
            message = "Codex 작업 중"
        case .weeklyUsage:
            let result = object["result"] as? [String: Any]
            let usage = Self.usage(from: result)
            let credits = Self.resetCredits(from: result)
            if usage.fiveHour != nil || usage.weekly != nil || credits != nil {
                lastUsageResponseAt = Date()
            }
            if let credits {
                resetCredits = credits
            }
            fiveHourUsage = Self.retainedUsage(existing: fiveHourUsage, refreshed: usage.fiveHour)
            weeklyUsage = Self.retainedUsage(existing: weeklyUsage, refreshed: usage.weekly)
        }
    }

    func respondToRemoteApproval(
        decision: String,
        requestKey: String? = nil
    ) async -> (success: Bool, message: String) {
        let normalizedDecision = decision.trimmingCharacters(in: .whitespacesAndNewlines)
        let requestCount = desktopPendingApprovals.count + (pendingRemoteApproval == nil ? 0 : 1)
        guard requestCount == 1 else {
            return (false, "현재 대기 중인 Codex 승인 요청이 없습니다.")
        }

        if let pendingApproval = pendingRemoteApproval {
            guard pendingApproval.canRespond else {
                return (false, "이 확인 요청은 Mac의 Codex 화면에서 응답해 주세요.")
            }
            let currentKey = "appServer:\(pendingApproval.requestID)"
            guard requestKey == currentKey else {
                return (false, "승인 요청이 바뀌었습니다. 현재 요청을 다시 확인해 주세요.")
            }
            guard isConnected else { return (false, "Codex App Server 연결이 끊겼습니다.") }
            guard let selected = pendingApproval.decisions.first(where: { $0.option.id == normalizedDecision }) else {
                return (false, "현재 승인 요청에 없는 선택지입니다.")
            }
            pendingRemoteApproval = nil
            let result: [String: Any]
            switch pendingApproval.responseKind {
            case .decision:
                result = ["decision": selected.value.foundationValue]
            case .permissions:
                let approved = normalizedDecision == "accept" || normalizedDecision == "acceptForSession"
                result = [
                    "scope": normalizedDecision == "acceptForSession" ? "session" : "turn",
                    "permissions": approved ? (pendingApproval.requestedPermissions ?? [:]) : [:]
                ]
            case .unsupported:
                return (false, "이 확인 요청은 Mac의 Codex 화면에서 응답해 주세요.")
            }
            write(["id": pendingApproval.requestID, "result": result])
            activity = .running
            message = normalizedDecision == "decline" || normalizedDecision == "cancel"
                ? "Codex 거부를 전송했습니다."
                : "Codex 승인을 전송했습니다."
            return (true, message)
        }

        guard let requestKey,
              let pendingApproval = desktopPendingApprovals.first,
              pendingApproval.requestKey == requestKey,
              desktopApprovalResponseInFlightKey == nil else {
            return (false, "승인 요청이 바뀌었거나 LinkDeck에서 처리할 수 없습니다.")
        }
        desktopApprovalResponseInFlightKey = requestKey
        let response = await Task.detached(priority: .userInitiated) {
            CodexDesktopApprovalIPC.respond(requestKey: requestKey, decision: normalizedDecision)
        }.value
        desktopApprovalResponseInFlightKey = nil
        if response.success {
            desktopPendingApprovals.removeAll { $0.requestKey == requestKey }
            message = response.message
            publishRemoteState()
        }
        return response
    }

    private func consumeDiagnostic(_ text: String) {
        guard !isConnected,
              Self.isMissingCLIDiagnostic(text, isUsingShellFallback: isUsingShellFallback) else { return }
        activity = .failed
        message = "Codex CLI가 설치되어 있지 않습니다. 터미널에서 npm install -g @openai/codex 를 실행하세요."
    }

    static func isMissingCLIDiagnostic(_ diagnostic: String, isUsingShellFallback: Bool) -> Bool {
        guard isUsingShellFallback else { return false }
        let normalizedDiagnostic = diagnostic.lowercased()
        return normalizedDiagnostic.contains("command not found: codex")
            || normalizedDiagnostic.contains("exec: codex: not found")
    }

    private func handleTermination(status: Int32, reason: Process.TerminationReason) {
        guard process != nil else { return }
        isConnected = false
        let shouldReconnect = Self.shouldAutomaticallyReconnect(
            status: status,
            reason: reason,
            retryCount: automaticReconnectCount
        )
        if activity != .failed {
            activity = .failed
            message = "Codex App Server가 종료되었습니다. (종료 코드 \(status))"
        }
        cleanUpProcess()
        if shouldReconnect { scheduleReconnect() }
    }

    private func scheduleReconnect() {
        guard reconnectTask == nil, automaticReconnectCount < 3 else { return }
        automaticReconnectCount += 1
        message = "Codex App Server에 자동으로 다시 연결하는 중…"
        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self else { return }
            self.reconnectTask = nil
            self.connect()
        }
    }

    static func shouldAutomaticallyReconnect(
        status: Int32,
        reason: Process.TerminationReason,
        retryCount: Int
    ) -> Bool {
        reason == .uncaughtSignal && status == SIGTERM && retryCount < 3
    }

    private func cleanUpProcess() {
        connectionID = nil
        for timeout in requestTimeouts.values { timeout.cancel() }
        requestTimeouts.removeAll()
        usageRefreshTask?.cancel()
        usageRefreshTask = nil
        lastUsageRefreshAt = nil
        output?.fileHandleForReading.readabilityHandler = nil
        errorOutput?.fileHandleForReading.readabilityHandler = nil
        if let process, process.isRunning { process.terminate() }
        process = nil
        input = nil
        output = nil
        errorOutput = nil
        pendingOutput.removeAll(keepingCapacity: false)
        pendingRequests.removeAll(keepingCapacity: false)
        activeThreadID = nil
        pendingRemoteApproval = nil
        isUsingShellFallback = false
    }

    static func retainedUsage<T>(existing: T?, refreshed: T?) -> T? {
        refreshed ?? existing
    }

    static func isRemoteApprovalRequest(_ method: String) -> Bool {
        let normalized = method.lowercased()
        return normalized.contains("requestapproval")
            || normalized.contains("confirmation")
            || normalized == "mcpserver/elicitation/request"
    }

    private static func remoteApprovalResponseKind(for method: String) -> PendingRemoteApproval.ResponseKind {
        switch method.lowercased() {
        case "item/commandexecution/requestapproval", "item/filechange/requestapproval":
            return .decision
        case "item/permissions/requestapproval":
            return .permissions
        default:
            return .unsupported
        }
    }

    static func remoteApprovalTitle(for method: String) -> String {
        let normalized = method.lowercased()
        if normalized.contains("filechange") {
            return "파일 변경 승인 필요"
        }
        if normalized.contains("permission") {
            return "권한 승인 필요"
        }
        if normalized == "mcpserver/elicitation/request" {
            return "Codex 확인 필요"
        }
        return "Codex 승인 필요"
    }

    static func remoteApprovalDecisions(method: String, params: [String: Any]) -> [CodexApprovalDecision] {
        guard let data = try? JSONSerialization.data(withJSONObject: params),
              let values = try? JSONDecoder().decode([String: CodexIPCJSONValue].self, from: data) else { return [] }
        return CodexApprovalDecision.options(method: method, params: values)
    }

    static func remoteApprovalDetail(from params: [String: Any]) -> String {
        var parts = [String]()
        if let message = params["message"] as? String, !message.isEmpty {
            parts.append(message)
        }
        if let serverName = params["serverName"] as? String, !serverName.isEmpty {
            parts.append("MCP 서버: \(serverName)")
        }
        if let reason = params["reason"] as? String, !reason.isEmpty {
            parts.append(reason)
        }
        if let command = params["command"] as? String, !command.isEmpty {
            parts.append(command)
        }
        if let cwd = params["cwd"] as? String, !cwd.isEmpty {
            parts.append("위치: \(cwd)")
        }
        return parts.isEmpty ? "Codex가 계속 진행하려면 확인이 필요합니다." : parts.joined(separator: "\n")
    }

    func publishRemoteState() {
        let smartphonePages = remoteSmartphonePagesProvider()
        if lastIconPages != smartphonePages {
            remoteIconAssets = SmartphoneIconAssetProvider.assets(for: smartphonePages)
            lastIconPages = smartphonePages
        }
        let completionSound = remoteCompletionSoundProvider()
        let approvalSound = remoteApprovalSoundProvider()
        let remoteActivity = Self.remoteActivity(
            desktopActivity: desktopActivity,
            appServerActivity: activity,
            hasPendingApproval: pendingRemoteApproval != nil || !desktopPendingApprovals.isEmpty
        )
        let remoteMessage = Self.remoteMessage(
            for: remoteActivity,
            activeSessionCount: remoteActiveSessionCount,
            fallbackMessage: message
        )
        let state = CodexRemoteState(
            macConnected: true,
            codexConnected: isConnected,
            activity: remoteActivity,
            message: remoteMessage,
            weeklyUsage: weeklyUsage,
            fiveHourUsage: fiveHourUsage,
            resetCredits: resetCredits,
            smartphonePages: smartphonePages,
            smartphoneIconAssets: remoteIconAssets,
            approval: remoteApprovalForPhone,
            completionEventID: remoteCompletionEventID,
            activeSessionCount: remoteActiveSessionCount,
            completionSoundVolumePercent: completionSound.volumePercent,
            approvalSoundVolumePercent: approvalSound.volumePercent,
            codexPhoneTheme: remoteCodexPhoneThemeProvider(),
            macSleepStatus: remoteSleepStatus
        )
        remoteBridge.publish(state, completionSound: completionSound, approvalSound: approvalSound)
    }

    private var remoteApprovalForPhone: CodexRemoteApproval? {
        var approvals = desktopPendingApprovals.map {
            CodexRemoteApproval(
                requestID: $0.numericRequestID,
                title: $0.title,
                detail: $0.detail,
                requestKey: $0.requestKey,
                source: "desktop",
                canRespond: $0.canRespond,
                options: $0.availableDecisions.map(\.option)
            )
        }
        if let appServerApproval = pendingRemoteApproval {
            approvals.append(CodexRemoteApproval(
                requestID: appServerApproval.requestID,
                title: appServerApproval.title,
                detail: appServerApproval.detail,
                requestKey: "appServer:\(appServerApproval.requestID)",
                source: "appServer",
                canRespond: appServerApproval.canRespond,
                options: appServerApproval.decisions.map(\.option)
            ))
        }
        guard !approvals.isEmpty else { return nil }
        guard approvals.count == 1 else {
            return CodexRemoteApproval(
                title: "승인 요청 여러 건",
                detail: "Codex에 대기 중인 승인 요청이 \(approvals.count)건 있습니다. Mac에서 확인해 주세요.",
                source: "multiple",
                canRespond: false
            )
        }
        return approvals[0]
    }

    static func remoteActivity(
        desktopActivity: CodexActivity?,
        appServerActivity: CodexActivity,
        hasPendingApproval: Bool
    ) -> CodexActivity {
        if hasPendingApproval { return .waitingForApproval }
        if let desktopActivity {
            switch desktopActivity {
            case .completed, .failed:
                // The app-server can remain on its last running notification
                // after the transcript monitor has observed the terminal event.
                return desktopActivity
            case .idle, .connecting, .running, .waitingForApproval:
                break
            }
        }
        switch appServerActivity {
        case .connecting, .running, .waitingForApproval:
            return appServerActivity
        case .idle, .completed, .failed:
            return desktopActivity ?? appServerActivity
        }
    }

    static func remoteMessage(
        for activity: CodexActivity,
        activeSessionCount: Int,
        fallbackMessage: String
    ) -> String {
        switch activity {
        case .connecting: "Codex App Server를 시작하는 중…"
        case .running:
            activeSessionCount > 1 ? "\(activeSessionCount)개 작업 중" : "Codex 작업 중"
        case .waitingForApproval:
            activeSessionCount > 1 ? "\(activeSessionCount)개 작업 중 · 승인 대기" : "Codex 승인을 기다리는 중"
        case .completed: "Codex 작업 완료"
        case .failed, .idle: fallbackMessage
        }
    }

    static func weeklyUsage(from result: [String: Any]?) -> CodexWeeklyUsage? {
        usage(from: result).weekly
    }

    static func shouldRefreshUsage(lastRefreshAt: Date?, now: Date, interval: TimeInterval = usageRefreshInterval) -> Bool {
        guard let lastRefreshAt else { return true }
        return now.timeIntervalSince(lastRefreshAt) >= interval
    }

    static func shouldResetDesktopActivity(
        for appServerActivity: CodexActivity,
        desktopActivity: CodexActivity?,
        previousAppServerActivity: CodexActivity? = nil
    ) -> Bool {
        guard desktopActivity == .completed else { return false }
        switch appServerActivity {
        case .connecting, .running, .waitingForApproval:
            switch previousAppServerActivity {
            case .connecting, .running, .waitingForApproval:
                return false
            case .idle, .completed, .failed, nil:
                return true
            }
        case .idle, .completed, .failed:
            return false
        }
    }

    static func usage(from result: [String: Any]?) -> (fiveHour: CodexFiveHourUsage?, weekly: CodexWeeklyUsage?) {
        guard let result else { return (fiveHour: nil, weekly: nil) }
        var candidates = [[String: Any]]()
        var preferredLimitID: String?
        if let rateLimits = result["rateLimits"] as? [String: Any] {
            preferredLimitID = rateLimits["limitId"] as? String ?? "codex"
            candidates.append(rateLimits)
        }
        if let rateLimitsByLimitID = result["rateLimitsByLimitId"] as? [String: [String: Any]] {
            let limitID = preferredLimitID ?? "codex"
            if let preferred = rateLimitsByLimitID[limitID] {
                candidates.append(preferred)
            }
        }
        var fiveHour: CodexFiveHourUsage?
        var weekly: CodexWeeklyUsage?
        for limit in candidates {
            for windowKey in ["primary", "secondary"] {
                guard let window = limit[windowKey] as? [String: Any],
                      let duration = number(window["windowDurationMins"]),
                      let usedPercent = number(window["usedPercent"]),
                      let roundedUsedPercent = Int(exactly: usedPercent.rounded()) else { continue }
                let resetsAt = number(window["resetsAt"]).flatMap {
                    $0.isFinite ? Date(timeIntervalSince1970: $0) : nil
                }
                if duration == 300 {
                    fiveHour = CodexFiveHourUsage(usedPercent: roundedUsedPercent, resetsAt: resetsAt)
                } else if duration == 10_080 {
                    weekly = CodexWeeklyUsage(usedPercent: roundedUsedPercent, resetsAt: resetsAt)
                }
            }
        }
        return (fiveHour: fiveHour, weekly: weekly)
    }

    static func resetCredits(from result: [String: Any]?) -> [CodexResetCredit]? {
        guard let payload = result?["rateLimitResetCredits"] as? [String: Any],
              let credits = payload["credits"] as? [[String: Any]] else { return nil }
        return credits.compactMap { credit in
            guard credit["status"] as? String == "available",
                  let id = credit["id"] as? String,
                  let expiresAt = number(credit["expiresAt"]), expiresAt.isFinite else { return nil }
            return CodexResetCredit(id: id, expiresAt: expiresAt)
        }.sorted { $0.expiresAt < $1.expiresAt }
    }

    private static func number(_ value: Any?) -> TimeInterval? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let string = value as? String { return Double(string) }
        return nil
    }

    static func launchCommand(isExecutable: (String) -> Bool) -> (executableURL: URL, arguments: [String]) {
        let supportDirectory = NSHomeDirectory() + "/Library/Application Support/마이크로 런치패드/codex-runtime/node_modules"
        let executablePaths = [
            supportDirectory + "/@openai/codex-darwin-arm64/vendor/aarch64-apple-darwin/bin/codex",
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
            "/Applications/ChatGPT.app/Contents/Resources/codex"
        ]
        if let executablePath = executablePaths.first(where: isExecutable) {
            return (URL(fileURLWithPath: executablePath), ["app-server"])
        }
        return (URL(fileURLWithPath: "/bin/zsh"), ["-lc", "exec codex app-server"])
    }

    private enum PendingRequest {
        case initialize
        case threadStart(prompt: String, workingDirectory: String)
        case turnStart
        case weeklyUsage
    }
}
