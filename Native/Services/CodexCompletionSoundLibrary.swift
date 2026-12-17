import AVFoundation
import Foundation
import Observation

enum CodexCompletionSoundOutputTarget: String, CaseIterable, Codable, Identifiable, Sendable {
    case phone
    case mac

    var id: Self { self }

    var title: String {
        switch self {
        case .phone: "휴대폰"
        case .mac: "Mac"
        }
    }
}

enum CodexApprovalSoundOutputTarget: String, CaseIterable, Codable, Identifiable, Sendable {
    case phone
    case mac

    var id: Self { self }

    var title: String {
        switch self {
        case .phone: "휴대폰"
        case .mac: "Mac"
        }
    }

    var playsOnMac: Bool { self == .mac }
    var playsOnPhone: Bool { self == .phone }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let value = try container.decode(String.self)
        if value == "both" { self = .phone; return }
        guard let target = Self(rawValue: value) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown approval sound output target")
        }
        self = target
    }
}

struct CodexCompletionSoundOption: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let detail: String
}

enum CodexCompletionSoundImportError: LocalizedError {
    case unsupportedFormat
    case emptyFile
    case fileTooLarge

    var errorDescription: String? {
        switch self {
        case .unsupportedFormat:
            "WAV, MP3, M4A, OGG 파일만 추가할 수 있습니다."
        case .emptyFile:
            "비어 있는 음성 파일은 추가할 수 없습니다."
        case .fileTooLarge:
            "음성 파일은 10MB 이하만 추가할 수 있습니다."
        }
    }
}

@Observable
final class CodexCompletionSoundLibrary {
    static let builtInID = "built-in"
    static let bundledVoiceID = "completion-voice"
    static let noSoundID = "none"

    struct ImportedSound: Codable, Equatable, Identifiable, Sendable {
        let id: String
        let title: String
        let fileName: String
        let mimeType: String
    }

    private let preferences: UserDefaults
    private let storageDirectory: URL
    private let recordsKey = "linkdeck.codex-completion-sounds"
    private let selectedSoundKey = "linkdeck.codex-completion-sound"
    private let selectedApprovalSoundKey = "linkdeck.codex-approval-sound"
    private let approvalSoundConfiguredKey = "linkdeck.codex-approval-sound-configured"
    private let approvalSoundOutputTargetKey = "linkdeck.codex-approval-sound-output-target"
    private let outputTargetKey = "linkdeck.codex-completion-sound-output-target"
    private let volumePercentKey = "linkdeck.codex-completion-sound-volume-percent"
    private let approvalVolumePercentKey = "linkdeck.codex-approval-sound-volume-percent"
    private var importedSounds: [ImportedSound]
    @ObservationIgnored private var completionPlayer: AVAudioPlayer?
    @ObservationIgnored private var approvalPlayer: AVAudioPlayer?

    private(set) var selectedSoundID: String
    private(set) var outputTarget: CodexCompletionSoundOutputTarget
    private(set) var volumePercent: Int
    private(set) var remoteSelection: CodexRemoteCompletionSound
    private(set) var selectedApprovalSoundID: String
    private(set) var approvalSoundConfigured: Bool
    private(set) var approvalSoundOutputTarget: CodexApprovalSoundOutputTarget
    private(set) var approvalVolumePercent: Int
    private(set) var remoteApprovalSelection: CodexRemoteApprovalSound

    static func availableRecords(_ records: [ImportedSound], in storageDirectory: URL) -> [ImportedSound] {
        var availableImportedSounds = records.filter {
            FileManager.default.fileExists(atPath: storageDirectory.appendingPathComponent($0.fileName).path)
        }
        // Imported files are stored by UUID. A lost preferences index must not hide them.
        let known = Set(records.map(\.fileName))
        let formats = ["wav": "audio/wav", "mp3": "audio/mpeg", "m4a": "audio/mp4", "ogg": "audio/ogg"]
        let files = (try? FileManager.default.contentsOfDirectory(at: storageDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])) ?? []
        for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let id = file.deletingPathExtension().lastPathComponent
            guard UUID(uuidString: id) != nil, !known.contains(file.lastPathComponent),
                  !availableImportedSounds.contains(where: { $0.id == id }),
                  let mime = formats[file.pathExtension.lowercased()],
                  let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  values.isRegularFile == true, values.isSymbolicLink == false,
                  let size = values.fileSize, (1...10_485_760).contains(size) else { continue }
            availableImportedSounds.append(ImportedSound(id: id, title: "복구된 음성 · " + String(id.prefix(6)),
                fileName: file.lastPathComponent, mimeType: mime))
        }
        return availableImportedSounds
    }

    init(
        preferences: UserDefaults = UserDefaults(suiteName: "com.pdg.chatgpt-micro-launchpad.native") ?? .standard,
        storageDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/LinkDeck/CompletionSounds", isDirectory: true)
    ) {
        self.preferences = preferences
        self.storageDirectory = storageDirectory
        let records = preferences.data(forKey: recordsKey)
            .flatMap { try? JSONDecoder().decode([ImportedSound].self, from: $0) } ?? []
        let availableImportedSounds = Self.availableRecords(records, in: storageDirectory)
        importedSounds = availableImportedSounds

        let bundledVoiceExists = Self.bundledVoiceURL != nil
        let availableIDs = Set(availableImportedSounds.map(\.id) + [Self.builtInID, Self.noSoundID] + (bundledVoiceExists ? [Self.bundledVoiceID] : []))
        let savedID = preferences.string(forKey: selectedSoundKey)
        selectedSoundID = savedID.flatMap { availableIDs.contains($0) ? $0 : nil }
            ?? (bundledVoiceExists ? Self.bundledVoiceID : Self.builtInID)
        let savedApprovalID = preferences.string(forKey: selectedApprovalSoundKey)
        selectedApprovalSoundID = savedApprovalID.flatMap { availableIDs.contains($0) ? $0 : nil }
            ?? Self.builtInID
        approvalSoundConfigured = preferences.bool(forKey: approvalSoundConfiguredKey)
        approvalSoundOutputTarget = CodexApprovalSoundOutputTarget(
            rawValue: preferences.string(forKey: approvalSoundOutputTargetKey) ?? ""
        ) ?? .phone
        if preferences.string(forKey: approvalSoundOutputTargetKey) == "both" {
            preferences.set("phone", forKey: approvalSoundOutputTargetKey)
        }
        approvalVolumePercent = min(max(preferences.object(forKey: approvalVolumePercentKey) as? Int ?? 100, 0), 100)
        outputTarget = CodexCompletionSoundOutputTarget(
            rawValue: preferences.string(forKey: outputTargetKey) ?? ""
        ) ?? .phone
        volumePercent = min(max(preferences.object(forKey: volumePercentKey) as? Int ?? 100, 0), 100)
        remoteSelection = .builtIn
        remoteApprovalSelection = .builtIn
        remoteSelection = makeRemoteSelection()
        remoteApprovalSelection = makeApprovalRemoteSelection()
    }

    var options: [CodexCompletionSoundOption] {
        var result = [
            CodexCompletionSoundOption(
                id: Self.noSoundID,
                title: "소리 없음",
                detail: "효과음을 재생하지 않음"
            ),
            CodexCompletionSoundOption(
                id: Self.builtInID,
                title: "기존 완료음",
                detail: "기본 알림음"
            )
        ]
        if Self.bundledVoiceURL != nil {
            result.append(
                CodexCompletionSoundOption(
                    id: Self.bundledVoiceID,
                    title: "작업완료! (음성)",
                    detail: "추가된 WAV 음성"
                )
            )
        }
        result.append(contentsOf: importedSounds.map {
            CodexCompletionSoundOption(
                id: $0.id,
                title: $0.title,
                detail: "추가한 파일 · \(URL(fileURLWithPath: $0.fileName).pathExtension.uppercased())"
            )
        })
        return result
    }

    func select(_ id: String) {
        guard options.contains(where: { $0.id == id }) else { return }
        selectedSoundID = id
        preferences.set(id, forKey: selectedSoundKey)
        remoteSelection = makeRemoteSelection()
    }

    func selectApprovalSound(_ id: String) {
        guard options.contains(where: { $0.id == id }) else { return }
        selectedApprovalSoundID = id
        approvalSoundConfigured = true
        preferences.set(id, forKey: selectedApprovalSoundKey)
        preferences.set(true, forKey: approvalSoundConfiguredKey)
        remoteApprovalSelection = makeApprovalRemoteSelection()
    }

    func setApprovalSoundOutputTarget(_ target: CodexApprovalSoundOutputTarget) {
        guard approvalSoundOutputTarget != target else { return }
        approvalSoundOutputTarget = target
        preferences.set(target.rawValue, forKey: approvalSoundOutputTargetKey)
        if target == .phone {
            approvalPlayer?.stop()
            approvalPlayer = nil
        }
        remoteApprovalSelection = makeApprovalRemoteSelection()
    }

    func setApprovalVolumePercent(_ value: Int) {
        let nextValue = min(max(value, 0), 100)
        guard approvalVolumePercent != nextValue else { return }
        approvalVolumePercent = nextValue
        preferences.set(nextValue, forKey: approvalVolumePercentKey)
        approvalPlayer?.volume = Float(nextValue) / 100
        remoteApprovalSelection = makeApprovalRemoteSelection()
    }

    func setOutputTarget(_ target: CodexCompletionSoundOutputTarget) {
        guard outputTarget != target else { return }
        outputTarget = target
        preferences.set(target.rawValue, forKey: outputTargetKey)
        if target == .phone {
            completionPlayer?.stop()
            completionPlayer = nil
        }
        remoteSelection = makeRemoteSelection()
    }

    func setNotificationSoundOutputTarget(_ target: CodexCompletionSoundOutputTarget) {
        setOutputTarget(target)
        setApprovalSoundOutputTarget(target == .mac ? .mac : .phone)
    }

    func setVolumePercent(_ value: Int) {
        let nextValue = min(max(value, 0), 100)
        guard volumePercent != nextValue else { return }
        volumePercent = nextValue
        preferences.set(nextValue, forKey: volumePercentKey)
        completionPlayer?.volume = Float(nextValue) / 100
        remoteSelection = makeRemoteSelection()
    }

    func playSelectedSoundOnMac() {
        guard outputTarget == .mac,
              selectedSoundID != Self.noSoundID,
              let url = previewURL(for: selectedSoundID),
              let player = try? AVAudioPlayer(contentsOf: url) else { return }
        completionPlayer?.stop()
        completionPlayer = player
        player.volume = Float(volumePercent) / 100
        player.play()
    }

    func playSelectedApprovalSoundOnMac() {
        guard approvalSoundOutputTarget.playsOnMac,
              selectedApprovalSoundID != Self.noSoundID else { return }
        guard let url = previewURL(for: selectedApprovalSoundID),
              let player = try? AVAudioPlayer(contentsOf: url) else { return }
        approvalPlayer?.stop()
        approvalPlayer = player
        player.volume = Float(approvalVolumePercent) / 100
        player.play()
    }

    func previewURL(for id: String) -> URL? {
        if id == Self.builtInID {
            return Bundle.module.url(forResource: "codex_completion_chime", withExtension: "mp3")
        }
        if id == Self.bundledVoiceID { return Self.bundledVoiceURL }
        guard let imported = importedSounds.first(where: { $0.id == id }) else { return nil }
        return storageDirectory.appendingPathComponent(imported.fileName)
    }

    @discardableResult
    func importSound(from sourceURL: URL, selectForCompletion: Bool = true) throws -> String {
        let fileExtension = sourceURL.pathExtension.lowercased()
        let mimeType: String
        switch fileExtension {
        case "wav": mimeType = "audio/wav"
        case "mp3": mimeType = "audio/mpeg"
        case "m4a": mimeType = "audio/mp4"
        case "ogg": mimeType = "audio/ogg"
        default: throw CodexCompletionSoundImportError.unsupportedFormat
        }

        let hasScopedAccess = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if hasScopedAccess { sourceURL.stopAccessingSecurityScopedResource() }
        }
        let data = try Data(contentsOf: sourceURL)
        guard !data.isEmpty else { throw CodexCompletionSoundImportError.emptyFile }
        guard data.count <= 10 * 1_024 * 1_024 else { throw CodexCompletionSoundImportError.fileTooLarge }

        try FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        let id = UUID().uuidString.lowercased()
        let fileName = "\(id).\(fileExtension)"
        try data.write(to: storageDirectory.appendingPathComponent(fileName), options: .atomic)
        importedSounds.append(ImportedSound(
            id: id,
            title: sourceURL.deletingPathExtension().lastPathComponent,
            fileName: fileName,
            mimeType: mimeType
        ))
        if let encoded = try? JSONEncoder().encode(importedSounds) {
            preferences.set(encoded, forKey: recordsKey)
        }
        if selectForCompletion { select(id) }
        return id
    }

    private func makeRemoteSelection() -> CodexRemoteCompletionSound {
        let selectedVolume = selectedSoundID == Self.noSoundID ? 0 : volumePercent
        if outputTarget == .mac {
            return CodexRemoteCompletionSound(
                id: selectedSoundID,
                outputTarget: .mac,
                volumePercent: selectedVolume
            )
        }
        if selectedSoundID == Self.builtInID {
            return CodexRemoteCompletionSound(id: selectedSoundID, volumePercent: selectedVolume)
        }
        if selectedSoundID == Self.noSoundID {
            return CodexRemoteCompletionSound(id: selectedSoundID, volumePercent: 0)
        }

        let fileURL: URL
        let fileName: String
        let mimeType: String
        if selectedSoundID == Self.bundledVoiceID, let bundledURL = Self.bundledVoiceURL {
            fileURL = bundledURL
            fileName = bundledURL.lastPathComponent
            mimeType = "audio/wav"
        } else if let imported = importedSounds.first(where: { $0.id == selectedSoundID }) {
            fileURL = storageDirectory.appendingPathComponent(imported.fileName)
            fileName = imported.fileName
            mimeType = imported.mimeType
        } else {
            return CodexRemoteCompletionSound(id: Self.builtInID, volumePercent: selectedVolume)
        }

        guard let data = try? Data(contentsOf: fileURL), data.count <= 10 * 1_024 * 1_024 else {
            return CodexRemoteCompletionSound(id: Self.builtInID, volumePercent: selectedVolume)
        }
        return CodexRemoteCompletionSound(
            id: selectedSoundID,
            fileName: fileName,
            mimeType: mimeType,
            data: data.base64EncodedString(),
            outputTarget: .phone,
            volumePercent: selectedVolume
        )
    }

    private func makeApprovalRemoteSelection() -> CodexRemoteApprovalSound {
        guard approvalSoundConfigured else {
            return CodexRemoteApprovalSound(
                id: Self.builtInID,
                configured: false,
                outputTarget: approvalSoundOutputTarget,
                volumePercent: approvalVolumePercent
            )
        }
        let selectedVolume = selectedApprovalSoundID == Self.noSoundID ? 0 : approvalVolumePercent
        guard selectedApprovalSoundID != Self.builtInID,
              selectedApprovalSoundID != Self.noSoundID else {
            return CodexRemoteApprovalSound(
                id: selectedApprovalSoundID,
                configured: true,
                outputTarget: approvalSoundOutputTarget,
                volumePercent: selectedVolume
            )
        }

        let fileURL: URL
        let fileName: String
        let mimeType: String
        let title = options.first(where: { $0.id == selectedApprovalSoundID })?.title
        if selectedApprovalSoundID == Self.bundledVoiceID, let bundledURL = Self.bundledVoiceURL {
            fileURL = bundledURL
            fileName = bundledURL.lastPathComponent
            mimeType = "audio/wav"
        } else if let imported = importedSounds.first(where: { $0.id == selectedApprovalSoundID }) {
            fileURL = storageDirectory.appendingPathComponent(imported.fileName)
            fileName = imported.fileName
            mimeType = imported.mimeType
        } else {
            return CodexRemoteApprovalSound(
                id: Self.builtInID,
                configured: true,
                outputTarget: approvalSoundOutputTarget,
                volumePercent: selectedVolume
            )
        }

        guard let data = try? Data(contentsOf: fileURL), data.count <= 10 * 1_024 * 1_024 else {
            return CodexRemoteApprovalSound(
                id: Self.builtInID,
                configured: true,
                outputTarget: approvalSoundOutputTarget,
                volumePercent: selectedVolume
            )
        }
        return CodexRemoteApprovalSound(
            id: selectedApprovalSoundID,
            title: title,
            fileName: fileName,
            mimeType: mimeType,
            data: data.base64EncodedString(),
            configured: true,
            outputTarget: approvalSoundOutputTarget,
            volumePercent: selectedVolume
        )
    }

    private static var bundledVoiceURL: URL? {
        Bundle.module.url(forResource: "codex_completion_voice", withExtension: "wav")
    }
}
