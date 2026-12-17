import XCTest
@testable import ChatGPTMicroLaunchpad

final class SettingsBackupTests: XCTestCase {
    func testSharedPhoneFileOverridesStalePreferences() throws {
        let names = (0..<3).map { _ in "test.linkdeck.\(UUID())" }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = SettingsBackupStore(names: names, root: root)
        defer {
            names.forEach { UserDefaults.standard.removePersistentDomain(forName: $0) }
            try? FileManager.default.removeItem(at: root)
        }
        let stale = try JSONEncoder().encode(SmartphoneDefaults.pages())
        UserDefaults.standard.setPersistentDomain([SmartphoneDefaults.storageKey: stale], forName: names[1])
        try FileManager.default.createDirectory(at: store.mirror.deletingLastPathComponent(), withIntermediateDirectories: true)
        var pages = Array(SmartphoneDefaults.pages().prefix(2))
        pages[0].buttons[0].title = "내 버튼"
        let current = try JSONEncoder().encode(pages)
        try current.write(to: store.mirror)
        let values = try store.capture(includeKey: false).validated()
        XCTAssertEqual(values[1][SmartphoneDefaults.storageKey] as? Data, current)
    }

    func testRoundTripAndRollback() throws {
        let names = (0..<3).map { _ in "test.linkdeck.\(UUID())" }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let defaults = UserDefaults.standard
        defer {
            names.forEach { defaults.removePersistentDomain(forName: $0) }
            try? FileManager.default.removeItem(at: root)
        }
        var token: String? = "original"
        var store = SettingsBackupStore(names: names, root: root, readKey: { token }, writeKey: { token = $0 })
        defaults.setPersistentDomain(["macDarkModeEnabled": true, "linkdeck.app-api.foo": "approval"], forName: names[0])
        defaults.setPersistentDomain(["selectedFolderPairID": "selection"], forName: names[2])
        let file = store.audio.appendingPathComponent(UUID().uuidString + ".wav")
        try FileManager.default.createDirectory(at: store.audio, withIntermediateDirectories: true)
        try Data("sound".utf8).write(to: file)
        let password = "암호 테스트 123!"
        let saved = try store.capture(includeKey: true).encrypted(password: password)
        XCTAssertThrowsError(try SettingsBackup.open(saved, password: "wrong"))
        var tampered = saved
        tampered[tampered.count - 1] ^= 1
        XCTAssertThrowsError(try SettingsBackup.open(tampered, password: password))
        let backup = try SettingsBackup.open(saved, password: password)
        XCTAssertEqual(backup.sounds.count, 1)
        XCTAssertNil(try store.capture(includeKey: false).tunnelKey)
        try FileManager.default.removeItem(at: file)
        token = "new"
        defaults.setPersistentDomain(["other": 12], forName: names[0])
        defaults.removePersistentDomain(forName: names[2])
        store.writeKey = { if $0 == "original" { throw SettingsBackup.Failure.write }; token = $0 }
        XCTAssertThrowsError(try store.restore(backup, password: password))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.mirror.path))
        XCTAssertEqual(token, "new")
        store.writeKey = { token = $0 }
        let undo = try store.restore(backup, password: password)
        XCTAssertEqual(token, "original")
        XCTAssertEqual(try Data(contentsOf: file), Data("sound".utf8))
        let domain = defaults.persistentDomain(forName: names[0])
        XCTAssertEqual(domain?["other"] as? Int, 12)
        XCTAssertEqual(domain?["macDarkModeEnabled"] as? Bool, true)
        XCTAssertNil(domain?["linkdeck.app-api.foo"])
        XCTAssertEqual(defaults.persistentDomain(forName: names[2])?["selectedFolderPairID"] as? String, "selection")
        XCTAssertEqual(try Data(contentsOf: store.mirror), defaults.persistentDomain(forName: names[1])?[SmartphoneDefaults.storageKey] as? Data)
        let previous = try SettingsBackup.open(Data(contentsOf: undo), password: password)
        _ = try store.restore(previous, password: password)
        XCTAssertEqual(token, "new")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
}

extension SettingsBackupTests {
    func testLogsAndCustomDirectory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let names = (0..<3).map { _ in "test.linkdeck.\(UUID())" }
        defer {
            names.forEach { UserDefaults.standard.removePersistentDomain(forName: $0) }
            try? FileManager.default.removeItem(at: root)
        }
        let log = LinkDeckDiagnosticLog(directory: root.appendingPathComponent("logs"))
        let folder = root.appendingPathComponent("chosen", isDirectory: true)
        let store = SettingsBackupStore(names: names, root: root, diagnostics: log, customDirectory: folder)
        try log.prepare()
        let old = Data("older\n".utf8)
        try old.write(to: log.archiveFiles[1])
        log.record("tool.completed", tool: "example")
        let full = try store.capture(includeKey: false)
        XCTAssertEqual(full.events?.count, 2)
        let excluded = try store.capture(includeKey: false, includeLogs: false)
        XCTAssertNil(excluded.events)
        let password = "restore-test"
        let loaded = try SettingsBackup.open(full.encrypted(password: password), password: password)
        XCTAssertEqual(loaded.events, full.events)
        try FileManager.default.removeItem(at: log.archiveFiles[1])
        let newer = Data("new\n".utf8)
        try newer.write(to: log.archiveFiles[0])
        XCTAssertThrowsError(try store.restore(loaded, password: password))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        _ = try store.restore(excluded, password: password)
        XCTAssertEqual(try Data(contentsOf: log.archiveFiles[0]), newer)
        let undo = try store.restore(loaded, password: password)
        XCTAssertEqual(undo.deletingLastPathComponent().path, folder.path)
        XCTAssertEqual(try Data(contentsOf: log.archiveFiles[1]), old)
        XCTAssertEqual(try Data(contentsOf: log.archiveFiles[0]), full.events?["events.jsonl"])
        let previous = try SettingsBackup.open(Data(contentsOf: undo), password: password)
        XCTAssertEqual(previous.events?["events.jsonl"], newer)
        _ = try store.restore(previous, password: password)
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.archiveFiles[1].path))
    }
}
