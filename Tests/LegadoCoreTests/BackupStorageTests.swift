import Foundation
import Testing
@testable import LegadoCore

struct BackupStorageTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var directory: DriveDirectory { DriveDirectory(root: root) }

    @Test func existingConfigurationKeepsPolicyAndSeparateStorageDates() throws {
        let old = Data(#"{"serverURL":"https://example.org","remoteDirectory":"dav","username":"reader","autoBackupEnabled":true,"autoBackupIntervalHours":12,"includeLocalBooks":false,"maxRetainedBackups":7}"#.utf8)
        var settings = try JSONDecoder().decode(WebDAVBackupSettings.self, from: old)
        #expect(settings.provider == .webDAV)
        #expect(!settings.includeReaderAppearance)
        settings.includeReaderAppearance = true
        let now = Date(timeIntervalSinceReferenceDate: 90_000)
        settings.lastBackupAt = now
        settings.provider = .iCloud
        #expect(settings.lastBackupAt == nil)
        #expect(!WebDAVAutoBackupPolicy.shouldRunAutomaticBackup(settings: settings, hasPassword: true, now: now))
        let folder = Data(#"{"bookmark":"AQ==","name":"books","id":"11111111-1111-1111-1111-111111111111"}"#.utf8)
        settings.driveFolder = try JSONDecoder().decode(DriveFolder.self, from: folder)
        #expect(WebDAVAutoBackupPolicy.shouldRunAutomaticBackup(settings: settings, hasPassword: false, now: now))
        settings.lastFailureAt = now
        #expect(!WebDAVAutoBackupPolicy.shouldRunAutomaticBackup(settings: settings, hasPassword: false, now: now.addingTimeInterval(1799)))
        #expect(WebDAVAutoBackupPolicy.shouldRunAutomaticBackup(settings: settings, hasPassword: false, now: now.addingTimeInterval(1800)))
        settings = try JSONDecoder().decode(WebDAVBackupSettings.self, from: JSONEncoder().encode(settings))
        #expect(settings.provider == .iCloud)
        #expect(settings.includeReaderAppearance)
        settings.provider = .webDAV
        #expect(settings.lastBackupAt == now)
        #expect(settings.lastFailureAt == nil)
        #expect(settings.username == "reader")
        #expect(settings.maxRetainedBackups == 7)
        #expect(!settings.includeLocalBooks)
        #expect(!WebDAVAutoBackupPolicy.shouldRunAutomaticBackup(settings: settings, hasPassword: true, now: now))
        #expect(WebDAVAutoBackupPolicy.shouldRunAutomaticBackup(settings: settings, hasPassword: true, now: now.addingTimeInterval(12 * 3600)))
        settings.provider = .iCloud
        #expect(settings.lastFailureAt == now)
    }

    @Test func nativeContainerUsesItsPublishedDocumentsFolder() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let documents = try DriveFolder.documents(in: root)
        #expect(documents == root.appendingPathComponent("Documents", isDirectory: true))
        #expect(try DriveFolder.documents(in: root) == documents)
        let file = root.appendingPathComponent("sample")
        try Data("backup".utf8).write(to: file)
        let name = WebDAVAutoBackupPolicy.makeBackupFileName()
        let drive = DriveDirectory(root: documents)
        try drive.upload(file, named: name)
        #expect(FileManager.default.fileExists(atPath: documents.appendingPathComponent("LegadoBackups/\(name)").path))
        #expect(try drive.list().first?.fileName == name)
    }

    @Test func archiveRoundTripUsesExistingRetentionAndRestore() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = root.appendingPathComponent("export")
        let downloaded = root.appendingPathComponent("download")
        var library = LibrarySnapshot()
        library.books = [Book(bookUrl: "https://example.org/book", name: "书", origin: "source")]
        try LibraryBackupArchive.write(snapshot: library, files: [:], to: archive)
        let first = WebDAVAutoBackupPolicy.makeBackupFileName()
        let second = WebDAVAutoBackupPolicy.makeBackupFileName()
        try directory.upload(archive, named: first)
        try directory.upload(archive, named: second)
        let unrelated = root.appendingPathComponent("LegadoBackups/private.legadobackup")
        try Data("keep".utf8).write(to: unrelated)
        let listed = try directory.list()
        #expect(listed.count == 2)
        let expired = WebDAVAutoBackupPolicy.backupsToPrune(from: listed, maxRetained: 1, keeping: second)
        #expect(expired.map(\.fileName) == [first])
        for item in expired { try directory.delete(item.fileName) }
        #expect(try directory.list().map(\.fileName) == [second])
        try directory.download(second, to: downloaded)
        let restored = try LibraryBackupArchive.prepare(downloaded)
        #expect(restored.manifest.snapshot == library)
        #expect(throws: CocoaError.self) { try directory.delete("../private.legadobackup") }
        #expect(FileManager.default.fileExists(atPath: unrelated.path))
    }

    @Test func progressKeepsWebDAVBaselineAndRejectsStaleWrites() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var book = Book(bookUrl: "https://example.org", name: "书/名", author: "甲", origin: "source")
        book.durChapterIndex = 99
        book.durChapterTime = 100
        let initial = BookProgress(book: book)
        #expect(try directory.readProgress(for: initial) == nil)
        try directory.writeProgress(initial, replacing: nil)
        let read = try #require(try directory.readProgress(for: initial))
        let baseline = BookProgress.SyncBaseline(local: initial, remote: read.progress)
        var reread = initial
        reread.durChapterIndex = 9
        reread.durChapterTime = 200
        #expect(reread.syncAction(remote: read.progress, since: baseline) == .upload)
        try directory.writeProgress(reread, replacing: read)
        for stale in [nil, read] {
            #expect(throws: WebDAVError.unexpectedStatus(412, "另一台设备已更新进度")) {
                try directory.writeProgress(initial, replacing: stale)
            }
        }
        let newest = try #require(try directory.readProgress(for: initial))
        #expect(newest.progress == reread)
        #expect(initial.syncAction(remote: newest.progress, since: baseline) == .choose)
        #expect(reread.syncAction(remote: newest.progress, since: baseline) == .synchronized)
        #expect(try directory.list().isEmpty)
    }

    @Test func icloudPlaceholdersAppearInListingsAndGuardProgressWrites() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let backupsDir = root.appendingPathComponent("LegadoBackups", isDirectory: true)
        try FileManager.default.createDirectory(at: backupsDir, withIntermediateDirectories: true)
        let backupName = WebDAVAutoBackupPolicy.makeBackupFileName()
        let backupPlaceholder = backupsDir.appendingPathComponent(".\(backupName).icloud")
        try Data("evicted".utf8).write(to: backupPlaceholder)

        let listed = try directory.list()
        #expect(listed.map(\.fileName) == [backupName])
        #expect(throws: DriveError.downloading) {
            try directory.download(backupName, to: root.appendingPathComponent("out.legadobackup"))
        }
        try directory.delete(backupName)
        #expect(try directory.list().isEmpty)

        let progressDir = root.appendingPathComponent("bookProgress", isDirectory: true)
        try FileManager.default.createDirectory(at: progressDir, withIntermediateDirectories: true)
        let book = Book(bookUrl: "https://example.org/b", name: "雪中", author: "烽火", origin: "source")
        let progress = BookProgress(book: book)
        let progressName = WebDAVClient.progressFilename(name: book.name, author: book.author)
        let progressPlaceholder = progressDir.appendingPathComponent(".\(progressName).icloud")
        try Data("evicted".utf8).write(to: progressPlaceholder)

        #expect(throws: DriveError.downloading) {
            _ = try directory.readProgress(for: progress)
        }
        #expect(throws: DriveError.downloading) {
            try directory.writeProgress(progress, replacing: nil)
        }
        #expect(!FileManager.default.fileExists(atPath: progressDir.appendingPathComponent(progressName).path))
    }
}
