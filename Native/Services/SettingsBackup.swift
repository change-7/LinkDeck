import Foundation
import CryptoKit
import CommonCrypto

struct SettingsBackup: Codable {
    enum Failure: LocalizedError {
        case invalid, password, write, rollback(URL)
        var errorDescription: String? {
            switch self {
            case .invalid: "지원하지 않는 버전이거나 올바르지 않은 LinkDeck 백업입니다."
            case .password: "암호가 일치하지 않거나 파일이 손상되었습니다."
            case .write: "설정을 저장하지 못했습니다."
            case .rollback(let url): "자동 복구에 실패했습니다. 다음 파일로 복원하세요.\n" + url.path
            }
        }
    }

    private static let header = Data("LinkDeck-v1\n".utf8)
    let date: Date
    let domains: [Data]
    let sounds: [String: Data]
    let includesKey: Bool
    let tunnelKey: String?
    // nil is a pre-log backup or an explicit opt-out. An empty archive is intentional.
    let events: [String: Data]?

    private static func key(_ password: String, salt: Data) throws -> SymmetricKey {
        guard !password.isEmpty else { throw Failure.password }
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = password.withCString { pointer in
            salt.withUnsafeBytes { buffer in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), pointer, password.utf8.count,
                    buffer.bindMemory(to: UInt8.self).baseAddress, salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 600_000, &bytes, 32)
            }
        }
        guard status == kCCSuccess else { throw Failure.write }
        return SymmetricKey(data: bytes)
    }

    func encrypted(password: String) throws -> Data {
        let salt = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) })
        let box = try AES.GCM.seal(PropertyListEncoder().encode(self), using: Self.key(password, salt: salt))
        guard let combined = box.combined else { throw Failure.write }
        return Self.header + salt + combined
    }

    static func open(_ data: Data, password: String) throws -> Self {
        guard data.starts(with: header), data.count > header.count + 44 else { throw Failure.invalid }
        let body = data.dropFirst(header.count)
        let plain: Data
        do {
            plain = try AES.GCM.open(AES.GCM.SealedBox(combined: body.dropFirst(16)),
                                     using: key(password, salt: body.prefix(16)))
        } catch { throw Failure.password }
        let backup = try PropertyListDecoder().decode(Self.self, from: plain)
        _ = try backup.validated()
        return backup
    }

    typealias Domain = [String: Any]
    static let pageKey = "chatgpt-micro-launchpad.pages"
    static let soundKey = "linkdeck.codex-completion-sounds"
    static let historyKeys = ["syncLogs", "gitSyncJobs"]
    static let folderKeys = ["folderPairs", "appSettings", "selectedFolderPairID", "gitSyncConfigurations"]

    static func allowed(_ key: String, in index: Int) -> Bool {
        switch index {
        case 0: return ["macDarkModeEnabled", "folderSyncAppearance", "linkdeck.main-screen",
            "linkdeck.api-apps-position-locked", "linkdeck.folder-sync-compact", "linkdeck.main-window-top-left",
            "linkdeck.diagnostics.enabled", "linkdeck.api-app-paths", "linkdeck.excluded-api-apps",
            "linkdeck.chatgpt.external-tunnels"].contains(key)
        case 1: return key.hasPrefix("chatgpt-micro-launchpad.") || key.hasPrefix("linkdeck.")
        default: return folderKeys.contains(key) || historyKeys.contains(key)
        }
    }

    static func records(_ native: Domain) throws -> [CodexCompletionSoundLibrary.ImportedSound] {
        guard let value = native[soundKey] else { return [] }
        guard let data = value as? Data else { throw Failure.invalid }
        let records = try JSONDecoder().decode([CodexCompletionSoundLibrary.ImportedSound].self, from: data)
        for record in records {
            let ext = (record.fileName as NSString).pathExtension
            guard UUID(uuidString: record.id) != nil, ["mp3","wav","m4a","ogg"].contains(ext),
                  record.fileName == record.id + "." + ext else { throw Failure.invalid }
        }
        return records
    }

    func validated() throws -> [Domain] {
        guard domains.count == 3, includesKey || tunnelKey == nil else { throw Failure.invalid }
        let values = try domains.enumerated().map { index, data in
            guard let dict = try PropertyListSerialization.propertyList(from: data, format: nil) as? Domain,
                  dict.keys.allSatisfy({ Self.allowed($0, in: index) }) else { throw Failure.invalid }
            return dict
        }
        if let events {
            let allowed = Set(LinkDeckDiagnosticLog.shared.archiveFiles.map(\.lastPathComponent))
            guard Set(events.keys).isSubset(of: allowed) else { throw Failure.invalid }
            _ = try decode([SyncLogEntry].self, 2, "syncLogs")
            _ = try decode([GitSyncJob].self, 2, "gitSyncJobs")
        } else if Self.historyKeys.contains(where: { values[2][$0] != nil }) { throw Failure.invalid }
        let names = try Self.records(values[1]).map(\.fileName)
        guard Set(names) == Set(sounds.keys), names.count == sounds.count,
              sounds.values.allSatisfy({ !$0.isEmpty && $0.count <= 10 * 1024 * 1024 }) else { throw Failure.invalid }
        func decode<T: Decodable>(_ type: T.Type, _ index: Int, _ key: String) throws -> T? {
            guard let value = values[index][key] else { return nil }
            guard let data = value as? Data else { throw Failure.invalid }
            return try JSONDecoder().decode(type, from: data)
        }
        guard let mac = try decode([LaunchPage].self, 1, Self.pageKey),
              let phone = try decode([SmartphonePage].self, 1, SmartphoneDefaults.storageKey) else { throw Failure.invalid }
        try LaunchpadBackup.validatePages(mac, phone)
        _ = try decode([FolderPair].self, 2, "folderPairs")
        _ = try decode(AppSettings.self, 2, "appSettings")
        _ = try decode([GitSyncConfiguration].self, 2, "gitSyncConfigurations")
        _ = try decode([MotionPreset].self, 1, "chatgpt-micro-launchpad.motion-presets")
        _ = try decode([String: UUID].self, 1, "chatgpt-micro-launchpad.codex-motion-bindings")
        _ = try decode([String: CodexMotionPresentation].self, 1, "chatgpt-micro-launchpad.codex-motion-presentations")
        _ = try decode(CodexMotionDisplaySettings.self, 1, "chatgpt-micro-launchpad.codex-motion-display-settings")
        _ = try decode([ExternalTunnel].self, 0, "linkdeck.chatgpt.external-tunnels")
        _ = try decode(CustomInstructions.self, 1, "linkdeck.custom-instructions")
        return values
    }

    func summary() throws -> String {
        let values = try validated()
        let paths = values[0]["linkdeck.api-app-paths"] as? [String: String] ?? [:]
        var references = Set(paths.values)
        func collect(_ object: Any) {
            if let array = object as? [Any] { array.forEach(collect) }
            if let dict = object as? Domain {
                for (key, value) in dict {
                    if ["displayPath", "rootPath", "value", "appPath"].contains(key),
                       let path = value as? String, path.hasPrefix("/"), !path.contains("\n") {
                        references.insert(path)
                    }
                    collect(value)
                }
            }
        }
        for (index, key) in [(1, Self.pageKey), (1, SmartphoneDefaults.storageKey), (2, "folderPairs"), (2, "gitSyncConfigurations")] {
            if let data = values[index][key] as? Data { collect(try JSONSerialization.jsonObject(with: data)) }
        }
        let missing = references.filter { !FileManager.default.fileExists(atPath: $0) }.sorted()
        var result = "\(date.formatted()) · 설정 \(values.flatMap { $0.keys }.count)개 · API 앱 \(paths.count)개 · 알림음 \(sounds.count)개"
        if let events {
            let count = events.values.reduce(0) { $0 + $1.split(separator: 10).count }
            result += "\nMCP 진단·도구 호출 기록 \(count)건과 동기화 기록을 교체합니다."
        } else { result += "\n현재 진단 및 동기화 기록은 유지합니다." }
        result += includesKey ? "\n터널 API 키도 교체합니다." : "\n현재 터널 API 키는 유지합니다."
        if !missing.isEmpty { result += "\n찾을 수 없는 경로 \(missing.count)개\n" + missing.prefix(5).joined(separator: "\n") }
        return result
    }
}

struct SettingsBackupStore {
    var names = [Bundle.main.bundleIdentifier ?? "com.pdg.chatgpt-micro-launchpad",
                 "com.pdg.chatgpt-micro-launchpad.native", "com.pdg.FolderSync"]
    var root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    var readKey: () throws -> String? = LinkDeckTunnelKeychain.read
    var writeKey: (String?) throws -> Void = { key in
        if let key { try LinkDeckTunnelKeychain.save(key) } else { try LinkDeckTunnelKeychain.delete() }
    }
    static let directoryKey = "linkdeck.backup-directory"
    var diagnostics: LinkDeckDiagnosticLog?
    var customDirectory: URL?
    var directory: URL { customDirectory ?? root.appendingPathComponent("LinkDeck/Backups") }
    var audio: URL { root.appendingPathComponent("LinkDeck/CompletionSounds") }
    var mirror: URL { root.appendingPathComponent("Micro Launchpad/smartphone-pages.json") }

    func capture(includeKey: Bool, includeLogs: Bool = true) throws -> SettingsBackup {
        let events = includeLogs ? try diagnostics?.withArchiveLock { try diagnostics?.archivedEvents() } : nil
        return try capture(includeKey: includeKey, events: events)
    }

    private func capture(includeKey: Bool, events: [String: Data]?) throws -> SettingsBackup {
        var sounds = [String: Data]()
        let domains = try names.enumerated().map { index, name in
            let domain = UserDefaults.standard.persistentDomain(forName: name) ?? [:]
            var values = domain.filter { SettingsBackup.allowed($0.key, in: index) }
            if index == 2 && events == nil {
                for key in SettingsBackup.historyKeys { values.removeValue(forKey: key) }
            }
            if index == 1 {
                if values[SettingsBackup.pageKey] == nil { values[SettingsBackup.pageKey] = try JSONEncoder().encode(PadDefaults.pages()) }
                // The phone bridge reads the shared file first, even when the suite is empty or stale.
                if FileManager.default.fileExists(atPath: mirror.path) {
                    values[SmartphoneDefaults.storageKey] = try Data(contentsOf: mirror)
                } else if values[SmartphoneDefaults.storageKey] == nil {
                    values[SmartphoneDefaults.storageKey] = try JSONEncoder().encode(SmartphoneDefaults.pages())
                }
                let records = CodexCompletionSoundLibrary.availableRecords(try SettingsBackup.records(values), in: audio)
                values[SettingsBackup.soundKey] = try JSONEncoder().encode(records)
                for record in records {
                    let url = audio.appendingPathComponent(record.fileName)
                    guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw SettingsBackup.Failure.invalid }
                    sounds[record.fileName] = try Data(contentsOf: url)
                }
            }
            return try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
        }
        let snapshot = SettingsBackup(date: Date(), domains: domains, sounds: sounds, includesKey: includeKey,
                                      tunnelKey: includeKey ? try readKey() : nil, events: events)
        _ = try snapshot.validated()
        return snapshot
    }

    func restore(_ backup: SettingsBackup, password: String) throws -> URL {
        let values = try backup.validated()
        if let diagnostics {
            return try diagnostics.withArchiveLock {
                let previous = try capture(includeKey: backup.includesKey, events: diagnostics.archivedEvents())
                return try apply(backup, values: values, previous: previous, password: password)
            }
        }
        guard backup.events == nil else { throw SettingsBackup.Failure.invalid }
        return try apply(backup, values: values, previous: capture(includeKey: backup.includesKey), password: password)
    }

    private func apply(_ backup: SettingsBackup, values: [SettingsBackup.Domain],
                       previous: SettingsBackup, password: String) throws -> URL {
        let fm = FileManager.default
        if customDirectory != nil {
            guard fm.isWritableFile(atPath: directory.path) else { throw CocoaError(.fileWriteNoPermission) }
        } else {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let url = directory.appendingPathComponent("Before-\(Int(Date().timeIntervalSince1970))-\(UUID()).linkdeck")
        try previous.encrypted(password: password).write(to: url, options: .atomic)
        let defaults = UserDefaults.standard
        let originals = names.map { defaults.persistentDomain(forName: $0) ?? [:] }
        let oldMirror = fm.fileExists(atPath: mirror.path) ? try Data(contentsOf: mirror) : nil
        var changed = [URL: Data]()
        var created = [URL]()
        var keyAttempted = false
        do {
            try fm.createDirectory(at: audio, withIntermediateDirectories: true)
            try fm.createDirectory(at: mirror.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard let phone = values[1][SmartphoneDefaults.storageKey] as? Data else { throw SettingsBackup.Failure.invalid }
            var files = [mirror: phone]
            for (name, data) in backup.sounds { files[audio.appendingPathComponent(name)] = data }
            for (file, data) in files {
                let old = file == mirror ? oldMirror : (fm.fileExists(atPath: file.path) ? try Data(contentsOf: file) : nil)
                try data.write(to: file, options: .atomic)
                if let old { changed[file] = old } else { created.append(file) }
            }
            for (name, data) in previous.sounds where backup.sounds[name] == nil {
                let file = audio.appendingPathComponent(name)
                try fm.removeItem(at: file)
                changed[file] = data
            }
            if let events = backup.events, let diagnostics {
                for file in diagnostics.archiveFiles {
                    let old = previous.events?[file.lastPathComponent]
                    if let data = events[file.lastPathComponent] {
                        try data.write(to: file, options: .atomic)
                        if let old { changed[file] = old } else { created.append(file) }
                        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                    } else if let old {
                        try fm.removeItem(at: file)
                        changed[file] = old
                    }
                }
            }
            if backup.includesKey {
                keyAttempted = true
                try writeKey(backup.tunnelKey)
            }
            for index in names.indices {
                var domain = originals[index].filter { !SettingsBackup.allowed($0.key, in: index) }
                if index == 2 && backup.events == nil {
                    for key in SettingsBackup.historyKeys { domain[key] = originals[index][key] }
                }
                if index == 0 {
                    // Never transfer app execution approvals or resurrect legacy workspace settings.
                    domain = domain.filter { !$0.key.hasPrefix("linkdeck.app-api.") && !SettingsBackup.folderKeys.contains($0.key) }
                }
                domain.merge(values[index]) { _, new in new }
                defaults.setPersistentDomain(domain, forName: names[index])
            }
            guard defaults.synchronize() else { throw SettingsBackup.Failure.write }
            return url
        } catch {
            var failed = false
            for index in names.indices { defaults.setPersistentDomain(originals[index], forName: names[index]) }
            if !defaults.synchronize() { failed = true }
            for (file, data) in changed { do { try data.write(to: file, options: .atomic) } catch { failed = true } }
            for file in created { do { try fm.removeItem(at: file) } catch { failed = true } }
            if keyAttempted { do { try writeKey(previous.tunnelKey) } catch { failed = true } }
            if failed { throw SettingsBackup.Failure.rollback(url) }
            throw error
        }
    }
}
