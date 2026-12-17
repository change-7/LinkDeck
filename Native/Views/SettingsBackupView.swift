import SwiftUI
import UniformTypeIdentifiers

struct SettingsBackupView: View {
    let store: FolderPairStore

    @State private var includeKey = false
    @State private var includeLogs = true
    @AppStorage(SettingsBackupStore.directoryKey) private var path = ""

    var body: some View {
        Form {
            Section("설정 내보내기") {
                Toggle("키체인의 터널 API 키 포함", isOn: $includeKey)
                Toggle("진단 기록 · MCP 도구 호출 · 동기화 로그 전체 포함", isOn: $includeLogs)
                Text("버튼, 명령어, API 앱 등록, 터널, 동기화 설정, 지침, 테마와 알림음을 암호화합니다. GitHub 로그인과 외부 파일은 제외됩니다.")
                    .font(.callout).foregroundStyle(.secondary)
                Button("설정 내보내기…", systemImage: "square.and.arrow.up") {
                    SettingsTransfer.exportFile(options: (includeKey, includeLogs))
                }
            }
            Section("복원 전 자동 백업 폴더") {
                Text(path.isEmpty ? SettingsTransfer.storage.directory.path : path)
                    .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                HStack {
                    Button("폴더 지정…") { SettingsTransfer.chooseDirectory() }
                    Button("폴더 열기") { SettingsTransfer.showBackups() }
                    Button("기본값으로") { path = "" }.disabled(path.isEmpty)
                }
            }
            Section("설정 가져오기") {
                Text("현재 설정과 로그를 같은 암호로 자동 백업한 뒤 복원하고 앱을 다시 시작합니다.")
                    .font(.callout).foregroundStyle(.secondary)
                Button("설정 가져오기…", systemImage: "square.and.arrow.down") { SettingsTransfer.importFile(store) }
            }
        }
        .formStyle(.grouped)
    }
}

@MainActor
enum SettingsTransfer {
    static var storage: SettingsBackupStore {
        let path = UserDefaults.standard.string(forKey: SettingsBackupStore.directoryKey) ?? ""
        return SettingsBackupStore(diagnostics: .shared, customDirectory: path.isEmpty ? nil : URL(fileURLWithPath: path))
    }

    static func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.title = "복원 전 자동 백업 폴더 지정"
        panel.prompt = "지정"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = storage.directory
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard FileManager.default.isWritableFile(atPath: url.path) else {
            message("폴더를 지정할 수 없습니다", "쓰기 가능한 폴더를 선택하세요.")
            return
        }
        UserDefaults.standard.set(url.path, forKey: SettingsBackupStore.directoryKey)
    }

    private static func message(_ title: String, _ detail: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: "확인")
        alert.runModal()
    }

    static func showBackups() {
        do {
            if storage.customDirectory == nil {
                try FileManager.default.createDirectory(at: storage.directory, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
            }
            if !NSWorkspace.shared.open(storage.directory) { throw CocoaError(.fileNoSuchFile) }
        } catch { message("폴더를 열 수 없습니다", error.localizedDescription) }
    }

    private static func credentials(exporting: Bool, showOptions: Bool = false) -> (String, Bool, Bool)? {
        let alert = NSAlert()
        alert.messageText = exporting ? "백업 암호 설정" : "백업 암호 입력"
        alert.informativeText = exporting ? "8자 이상 입력하세요. 암호를 잊으면 백업을 복원할 수 없습니다." : "내보낼 때 설정한 암호를 입력하세요."
        let password = NSSecureTextField()
        password.placeholderString = "암호"
        let repeatField = NSSecureTextField()
        repeatField.placeholderString = "암호 확인"
        let toggle = NSButton(checkboxWithTitle: "키체인의 터널 API 키 포함", target: nil, action: nil)
        let logs = NSButton(checkboxWithTitle: "진단 기록 · MCP 도구 호출 · 동기화 로그 전체 포함", target: nil, action: nil)
        logs.state = .on
        let fields: [NSView] = showOptions ? [password, repeatField, toggle, logs] : (exporting ? [password, repeatField] : [password])
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 350, height: fields.count * 32))
        for (index, field) in fields.enumerated() {
            field.frame = NSRect(x: 0, y: (fields.count - 1 - index) * 32, width: 350, height: 26)
            accessory.addSubview(field)
        }
        alert.accessoryView = accessory
        alert.window.initialFirstResponder = password
        alert.addButton(withTitle: "계속")
        alert.addButton(withTitle: "취소")
        while alert.runModal() == .alertFirstButtonReturn {
            if password.stringValue.count >= 8 && (!exporting || password.stringValue == repeatField.stringValue) {
                return (password.stringValue, toggle.state == .on, logs.state == .on)
            }
            alert.informativeText = "암호는 8자 이상이어야 하며 확인란과 일치해야 합니다."
        }
        return nil
    }

    static func exportFile(options: (Bool, Bool)? = nil) {
        guard let (password, key, logs) = credentials(exporting: true, showOptions: options == nil) else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "LinkDeck-\(Date.now.ISO8601Format().prefix(10)).linkdeck"
        panel.allowedContentTypes = [UTType(filenameExtension: "linkdeck") ?? .data]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let (includeKey, includeLogs) = options ?? (key, logs)
            let backup = try storage.capture(includeKey: includeKey, includeLogs: includeLogs)
            if includeKey && backup.tunnelKey == nil {
                message("저장된 터널 API 키가 없습니다", "키 포함을 해제하거나 터널 설정에서 키를 저장한 뒤 다시 시도하세요.")
                return
            }
            try backup.encrypted(password: password).write(to: url, options: .atomic)
            message("설정을 내보냈습니다", url.path)
        } catch { message("내보내기 실패", error.localizedDescription) }
    }

    static func importFile(_ store: FolderPairStore) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "linkdeck") ?? .data]
        guard panel.runModal() == .OK, let url = panel.url,
              let (password, _, _) = credentials(exporting: false) else { return }
        do {
            let backup = try SettingsBackup.open(Data(contentsOf: url), password: password)
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "현재 설정을 교체하고 다시 시작할까요?"
            alert.informativeText = try backup.summary() + """


            명령어와 자동 동기화 설정이 포함될 수 있습니다. 직접 만든 신뢰할 수 있는 백업만 가져오세요. API 앱 실행은 다시 승인해야 합니다.

            현재 설정은 같은 암호로 \(storage.directory.path)에 저장합니다.
            """
            alert.addButton(withTitle: "취소")
            alert.addButton(withTitle: "복원 및 재시작")
            guard alert.runModal() == .alertSecondButtonReturn else { return }
            guard !store.states.values.contains(.syncing), !store.gitSyncStore.jobs.contains(where: { !$0.isFinished }) else {
                message("동기화 진행 중", "동기화가 끝난 뒤 다시 시도하세요.")
                return
            }
            let restart = Process()
            restart.executableURL = URL(fileURLWithPath: "/bin/sh")
            restart.arguments = ["-c", #"while kill -0 "$1" 2>/dev/null; do sleep 0.2; done; exec /usr/bin/open "$2""#,
                                 "linkdeck-restart", String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundleURL.path]
            _ = try storage.restore(backup, password: password)
            do { try restart.run() } catch { message("복원이 완료되었습니다", "LinkDeck을 다시 열어 주세요.") }
            NSApp.terminate(nil)
        } catch { message("가져오기 실패", error.localizedDescription) }
    }
}
