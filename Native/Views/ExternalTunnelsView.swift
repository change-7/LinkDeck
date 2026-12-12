import SwiftUI

struct ExternalTunnelsView: View {
    enum Presentation {
        case settings
        case apiApps(separatesFromApps: Bool)
    }

    static let storageKey = "linkdeck.chatgpt.external-tunnels"

    let presentation: Presentation
    @AppStorage(Self.storageKey) private var savedTunnels = Data()
    @State private var snapshots: [ExternalTunnel.ID: ExternalTunnelSnapshot] = [:]
    @State private var draft: TunnelDraft?
    @State private var busy: Set<ExternalTunnel.ID> = []
    @State private var error: String?
    @State private var refreshCount = 0

    private struct MonitorInput: Equatable {
        let tunnels: [ExternalTunnel]
        let refreshCount: Int
    }

    init(presentation: Presentation = .settings) {
        self.presentation = presentation
    }

    static func registrations(in data: Data) -> [ExternalTunnel] {
        (try? JSONDecoder().decode([ExternalTunnel].self, from: data)) ?? []
    }

    private var tunnels: [ExternalTunnel] { Self.registrations(in: savedTunnels) }

    var body: some View {
        let currentTunnels = tunnels
        Group {
            switch presentation {
            case .settings:
                settingsContent(currentTunnels)
            case .apiApps(let separatesFromApps):
                if !currentTunnels.isEmpty {
                    apiAppsContent(currentTunnels, separatesFromApps: separatesFromApps)
                }
            }
        }
        .task(id: MonitorInput(tunnels: currentTunnels, refreshCount: refreshCount)) { await monitor(currentTunnels) }
        .alert("외부 터널", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("확인") { error = nil }
        } message: { Text(error ?? "") }
        .sheet(item: $draft) { draft in
            TunnelEditor(draft: draft, tunnels: currentTunnels) { tunnel in
                var updated = tunnels
                if let index = updated.firstIndex(where: { $0.id == tunnel.id }) {
                    updated[index] = tunnel
                } else {
                    updated.append(tunnel)
                }
                save(updated)
            }
        }
    }

    private func settingsContent(_ currentTunnels: [ExternalTunnel]) -> some View {
        GroupBox("외부 터널") {
            VStack(alignment: .leading, spacing: 10) {
                if currentTunnels.isEmpty {
                    Text("어사이드 같은 터널 실행 명령을 등록하면 여기서 시작하고 연결 상태를 볼 수 있습니다.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                ForEach(currentTunnels) { tunnel in
                    tunnelRow(tunnel)
                    Divider()
                }
                Button("외부 터널 추가", systemImage: "plus") {
                    draft = TunnelDraft(tunnel: nil, suggestAside: currentTunnels.isEmpty)
                }
                if !currentTunnels.isEmpty {
                    Text("최근 \(ExternalTunnelStatus.pollingWindowMinutes)분 안에 OpenAI와 통신한 터널을 정상으로 표시합니다. 도구가 응답하는지는 ChatGPT에서 확인할 수 있습니다.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func apiAppsContent(_ currentTunnels: [ExternalTunnel], separatesFromApps: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if separatesFromApps {
                Divider().padding(.vertical, 5)
            }
            Text("외부 터널")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 9)
                .padding(.top, separatesFromApps ? 1 : 6)
            ForEach(currentTunnels) { tunnel in
                apiAppsRow(tunnel)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func apiAppsRow(_ tunnel: ExternalTunnel) -> some View {
        let snapshot = snapshots[tunnel.id]
        let status = snapshot?.status
        let statusText = status?.rawValue ?? "상태 확인 중"
        return HStack(spacing: 11) {
            Image(systemName: "network")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .frame(width: 16, height: 16)
                .accessibilityHidden(true)
            Text(tunnel.name)
                .font(.custom("Helvetica", size: 14))
                .lineLimit(1)
            Spacer(minLength: 4)
            HStack(spacing: 4.5) {
                Circle()
                    .fill(status == .communicating ? Color.green : snapshot?.isRunning == true ? Color.orange : Color.gray)
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)
                Text(statusText)
                    .font(.custom("AppleSDGothicNeo-Regular", size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .layoutPriority(1)
            .help(statusText)
        }
        .padding(.horizontal, 9)
        .frame(height: 28)
        .contentShape(Rectangle())
        .contextMenu {
            if let command = tunnel.launchCommand {
                jobButton(tunnel, command: command, snapshot: snapshot, startLabel: "시작")
            }
        }
    }

    private func tunnelRow(_ tunnel: ExternalTunnel) -> some View {
        let snapshot = snapshots[tunnel.id]
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                tunnelDetails(tunnel, status: snapshot?.status)
                Spacer()
                tunnelActions(tunnel, snapshot: snapshot)
            }
            VStack(alignment: .leading, spacing: 8) {
                tunnelDetails(tunnel, status: snapshot?.status)
                tunnelActions(tunnel, snapshot: snapshot)
            }
        }
    }

    private func tunnelDetails(_ tunnel: ExternalTunnel, status: ExternalTunnelStatus?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(tunnel.name).font(.headline)
            if let command = tunnel.launchCommand {
                Text("프로필 \(command.profile)").font(.caption).foregroundStyle(.secondary)
            } else if let address = tunnel.address {
                Text(address.absoluteString).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Label(status?.rawValue ?? "상태 확인 중",
                  systemImage: status == .communicating ? "checkmark.circle.fill" : "network")
                .font(.caption)
                .foregroundStyle(status == .communicating ? Color.green : Color.secondary)
        }
    }

    private func tunnelActions(_ tunnel: ExternalTunnel, snapshot: ExternalTunnelSnapshot?) -> some View {
        let isRunning = snapshot?.isRunning == true
        let canChange = tunnel.launchCommand == nil || (!isRunning && snapshot != nil && !busy.contains(tunnel.id))
        return HStack {
            if let command = tunnel.launchCommand {
                jobButton(tunnel, command: command, snapshot: snapshot, startLabel: "실행")
            }
            if let dashboard = snapshot?.dashboardURL ?? tunnel.address?.appendingPathComponent("ui") {
                Link("대시보드 열기", destination: dashboard)
            }
            Menu("관리") {
                Button("편집") { draft = TunnelDraft(tunnel: tunnel, suggestAside: false) }
                Button("목록에서 제거", role: .destructive) {
                    save(tunnels.filter { $0.id != tunnel.id })
                }
            }
            .fixedSize()
            .disabled(!canChange)
            .help(isRunning ? "실행 중인 터널을 중지한 후 편집하거나 제거할 수 있습니다." : "터널 편집 및 제거")
        }
    }

    private func jobButton(_ tunnel: ExternalTunnel, command: ExternalTunnelCommand,
                           snapshot: ExternalTunnelSnapshot?, startLabel: String) -> some View {
        let isRunning = snapshot?.isRunning == true
        return Button(isRunning ? "중지" : startLabel) {
            changeJob(tunnel, command: command, stop: isRunning)
        }
        .disabled(busy.contains(tunnel.id) || snapshot == nil)
    }

    private func changeJob(_ tunnel: ExternalTunnel, command: ExternalTunnelCommand, stop: Bool) {
        guard busy.insert(tunnel.id).inserted else { return }
        let job = ExternalTunnelJob(command: command)
        let executable = ChatGPTTunnelController.executable
        Task {
            defer {
                busy.remove(tunnel.id)
                refreshCount += 1
            }
            do {
                if stop { try await job.stop() }
                else { try await job.start(defaultExecutable: executable) }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func save(_ tunnels: [ExternalTunnel]) {
        if let data = try? JSONEncoder().encode(tunnels) { savedTunnels = data }
    }

    private func monitor(_ tunnels: [ExternalTunnel]) async {
        guard !Task.isCancelled else { return }
        snapshots = [:]
        guard !tunnels.isEmpty else { return }
        while !Task.isCancelled {
            let executable = ChatGPTTunnelController.executable
            await withTaskGroup(of: (ExternalTunnel.ID, ExternalTunnelSnapshot).self) { group in
                for tunnel in tunnels {
                    _ = group.addTaskUnlessCancelled {
                        let snapshot: ExternalTunnelSnapshot
                        if let command = tunnel.launchCommand {
                            snapshot = await ExternalTunnelJob(command: command).snapshot(defaultExecutable: executable)
                        } else if let address = tunnel.address {
                            snapshot = await .init(status: ExternalTunnelStatus.check(address, using: executable), address: address)
                        } else {
                            snapshot = .init(status: .probeFailed)
                        }
                        return (tunnel.id, snapshot)
                    }
                }
                for await (id, snapshot) in group where !Task.isCancelled && !busy.contains(id) {
                    snapshots[id] = snapshot
                }
            }
            do { try await Task.sleep(for: .seconds(5)) }
            catch { return }
        }
    }
}

private struct TunnelDraft: Identifiable {
    let id: UUID
    let name: String
    let address: String
    let command: String
    let usesCommand: Bool
    let isEditing: Bool

    init(tunnel: ExternalTunnel?, suggestAside: Bool) {
        id = tunnel?.id ?? UUID()
        name = tunnel?.name ?? (suggestAside ? "어사이드" : "")
        address = tunnel?.address?.absoluteString ?? ""
        command = tunnel?.launchCommand?.text ?? (suggestAside ? ExternalTunnelCommand.asideExample : "")
        usesCommand = tunnel == nil || tunnel?.launchCommand != nil
        isEditing = tunnel != nil
    }
}

private struct TunnelEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var address: String
    @State private var command: String
    @State private var usesCommand: Bool
    private let draft: TunnelDraft
    private let tunnels: [ExternalTunnel]
    private let onSave: (ExternalTunnel) -> Void

    init(draft: TunnelDraft, tunnels: [ExternalTunnel], onSave: @escaping (ExternalTunnel) -> Void) {
        self.draft = draft
        self.tunnels = tunnels
        self.onSave = onSave
        _name = State(initialValue: draft.name)
        _address = State(initialValue: draft.address)
        _command = State(initialValue: draft.command)
        _usesCommand = State(initialValue: draft.usesCommand)
    }

    var body: some View {
        let proposal = usesCommand ? ExternalTunnel(id: draft.id, name: name, command: command)
            : ExternalTunnel(id: draft.id, name: name, address: address)
        let duplicate = proposal.map { proposed in
            tunnels.contains { existing in
                guard existing.id != proposed.id else { return false }
                if let profile = proposed.launchCommand?.profile { return existing.launchCommand?.profile == profile }
                return existing.address == proposed.address
            }
        } ?? false
        return VStack(alignment: .leading, spacing: 14) {
            Text(draft.isEditing ? "외부 터널 편집" : "외부 터널 추가").font(.headline)
            Form {
                TextField("이름", text: $name)
                Picker("등록 방식", selection: $usesCommand) {
                    Text("실행 명령").tag(true)
                    Text("상태 주소").tag(false)
                }
                if usesCommand {
                    TextField("실행 명령", text: $command, prompt: Text("tunnel-client run --profile 이름"), axis: .vertical)
                        .font(.system(.body, design: .monospaced))
                        .lineLimit(2...4)
                } else {
                    TextField("상태 주소", text: $address, prompt: Text("http://127.0.0.1:18765"))
                }
            }
            .formStyle(.columns)
            Text(duplicate ? "이미 등록된 프로필 또는 상태 주소입니다."
                 : usesCommand ? "tunnel-client의 프로필 실행 명령을 입력하세요. 상태 주소는 실행 시 자동으로 설정됩니다."
                 : "이 Mac의 로컬 상태 주소와 포트를 입력하세요.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("취소") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(draft.isEditing ? "저장" : "추가") {
                    guard let proposal, !duplicate else { return }
                    onSave(proposal)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(proposal == nil || duplicate)
            }
        }
        .padding(20)
        .frame(width: 500)
    }
}
