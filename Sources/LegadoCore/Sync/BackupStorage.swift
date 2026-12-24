import CryptoKit
import Foundation

public enum BackupProvider: String, Codable, Sendable {
    case webDAV = "WebDAV"
    case iCloud = "iCloud Drive"
}

/// A signed iCloud Documents container is resolved afresh on every access.
/// Existing user-selected folders retain their security-scoped bookmarks.
public struct DriveFolder: Codable, Equatable, Sendable {
    let bookmark: Data?
    let name: String
    let id: UUID

    static let containerID = "iCloud.com.epiboly.legado"
    var isAutomatic: Bool { bookmark == nil }

    private init() {
        name = "Legado"
        id = UUID()
        bookmark = nil
    }

    static func automaticIfAvailable() async -> DriveFolder? {
        await Task.detached(priority: .utility) { () -> DriveFolder? in
            let manager = FileManager.default
            guard manager.ubiquityIdentityToken != nil,
                  manager.url(forUbiquityContainerIdentifier: containerID) != nil else { return nil }
            return DriveFolder()
        }.value
    }

    static func documents(in container: URL) throws -> URL {
        let directory = container.appendingPathComponent("Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    public init(selecting url: URL) throws {
        guard url.startAccessingSecurityScopedResource() else { throw DriveError.permission }
        defer { url.stopAccessingSecurityScopedResource() }
        guard try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { throw DriveError.permission }
        bookmark = try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        name = url.lastPathComponent
        id = UUID()
    }

    func access<T: Sendable>(_ operation: @escaping @Sendable (DriveDirectory) throws -> T) async throws -> T {
        let io = Task.detached(priority: .utility) {
            try Task.checkCancellation()
            guard let bookmark else {
                guard let container = FileManager.default.url(forUbiquityContainerIdentifier: Self.containerID) else {
                    throw DriveError.unavailable
                }
                return try operation(DriveDirectory(root: Self.documents(in: container)))
            }
            var stale = false
            let root = try URL(resolvingBookmarkData: bookmark, options: .withoutUI, relativeTo: nil, bookmarkDataIsStale: &stale)
            guard root.startAccessingSecurityScopedResource() else { throw DriveError.permission }
            defer { root.stopAccessingSecurityScopedResource() }
            guard FileManager.default.fileExists(atPath: root.path) else { throw DriveError.permission }
            return try operation(DriveDirectory(root: root))
        }
        return try await withTaskCancellationHandler { try await io.value } onCancel: { io.cancel() }
    }
}

enum DriveError: LocalizedError {
    case permission, downloading, conflict, unavailable
    var errorDescription: String? {
        switch self {
        case .unavailable: "无法访问 Legado 的 iCloud 容器，请检查 iCloud Drive 是否已开启及应用签名权限。"
        case .permission: "无法访问备份目录，请在「自动备份」中重新选择 iCloud Drive 文件夹。"
        case .downloading: "iCloud Drive 正在下载文件，请稍后重试。"
        case .conflict: "iCloud Drive 检测到多个文件版本，请先在「文件」中检查冲突。"
        }
    }
}

/// Only the transport varies. Scheduling, retention, archive validation and
/// the reading-progress baseline/choice state machine are shared.
enum BackupStorage: Equatable, Sendable {
    case webDAV(WebDAVCredentials)
    case iCloud(DriveFolder)

    func list(using client: WebDAVClient) async throws -> [WebDAVRemoteBackup] {
        switch self {
        case .webDAV(let credentials): try await client.listBackups(credentials: credentials)
        case .iCloud(let folder): try await folder.access { try $0.list() }
        }
    }

    func upload(_ file: URL, named name: String, using client: WebDAVClient) async throws {
        switch self {
        case .webDAV(let credentials): try await client.upload(fileURL: file, remoteFileName: name, credentials: credentials)
        case .iCloud(let folder): try await folder.access { try $0.upload(file, named: name) }
        }
    }

    func download(_ name: String, to file: URL, using client: WebDAVClient) async throws {
        switch self {
        case .webDAV(let credentials): _ = try await client.download(remoteFileName: name, credentials: credentials, to: file)
        case .iCloud(let folder): try await folder.access { try $0.download(name, to: file) }
        }
    }

    func delete(_ name: String, using client: WebDAVClient) async throws {
        switch self {
        case .webDAV(let credentials): try await client.delete(remoteFileName: name, credentials: credentials)
        case .iCloud(let folder): try await folder.access { try $0.delete(name) }
        }
    }

    func readProgress(for book: BookProgress, using client: WebDAVClient) async throws -> WebDAVClient.ProgressFile? {
        switch self {
        case .webDAV(let credentials): try await client.readProgress(for: book, credentials: credentials)
        case .iCloud(let folder): try await folder.access { try $0.readProgress(for: book) }
        }
    }

    func writeProgress(_ progress: BookProgress, replacing previous: WebDAVClient.ProgressFile?, using client: WebDAVClient) async throws {
        switch self {
        case .webDAV(let credentials): try await client.writeProgress(progress, replacing: previous, credentials: credentials)
        case .iCloud(let folder): try await folder.access { try $0.writeProgress(progress, replacing: previous) }
        }
    }
}

struct DriveDirectory {
    let root: URL
    private let manager = FileManager.default

    private func directory(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        if !manager.fileExists(atPath: url.path) {
            try manager.createDirectory(at: url, withIntermediateDirectories: false)
        }
        let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw DriveError.permission }
        return url
    }

    private func coordinated<T>(_ url: URL, writing: NSFileCoordinator.WritingOptions? = nil,
                                _ operation: (URL) throws -> T) throws -> T {
        var error: NSError?
        var result: Result<T, Error>?
        let coordinator = NSFileCoordinator()
        if let writing {
            coordinator.coordinate(writingItemAt: url, options: writing, error: &error) { target in
                result = Result { try operation(target) }
            }
        } else {
            coordinator.coordinate(readingItemAt: url, options: [], error: &error) { source in
                result = Result { try operation(source) }
            }
        }
        if let error { throw error }
        guard let result else { throw CocoaError(.fileReadUnknown) }
        return try result.get()
    }

    private func placeholderURL(for url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).icloud")
    }

    private func unwrappedPlaceholderName(_ name: String) -> String? {
        guard name.hasPrefix("."), name.hasSuffix(".icloud"), name.count > 8 else { return nil }
        return String(name.dropFirst().dropLast(7))
    }

    private func checkFile(_ url: URL) throws {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .ubiquitousItemDownloadingStatusKey,
                                                       .ubiquitousItemHasUnresolvedConflictsKey])
        guard values.isSymbolicLink != true else { throw DriveError.permission }
        if values.ubiquitousItemHasUnresolvedConflicts == true { throw DriveError.conflict }
        if let status = values.ubiquitousItemDownloadingStatus, status != .current {
            try manager.startDownloadingUbiquitousItem(at: url)
            throw DriveError.downloading
        }
        guard values.isRegularFile == true else { throw CocoaError(.fileReadCorruptFile) }
    }

    private func checkPlaceholderIfPresent(for url: URL) throws {
        let placeholder = placeholderURL(for: url)
        guard manager.fileExists(atPath: placeholder.path) else { return }
        _ = try? manager.startDownloadingUbiquitousItem(at: placeholder)
        throw DriveError.downloading
    }

    // Never let retention touch unrelated files in a user-selected folder.
    private func validArchive(_ name: String) -> Bool {
        name.range(of: #"^legado-[0-9]{8}-[0-9]{6}-[a-fA-F0-9-]{36}\.legadobackup$"#, options: .regularExpression) != nil
            && UUID(uuidString: String(name.dropFirst(23).prefix(36))) != nil
    }

    private func archive(_ name: String) throws -> URL {
        guard validArchive(name) else { throw CocoaError(.fileReadInvalidFileName) }
        return try directory("LegadoBackups").appendingPathComponent(name)
    }

    func list() throws -> [WebDAVRemoteBackup] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        return try coordinated(directory("LegadoBackups")) { folder in
            let urls = try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))
            var byName = [String: WebDAVRemoteBackup]()
            for url in urls {
                let rawName = url.lastPathComponent
                let logicalName: String
                let isPlaceholder: Bool
                if validArchive(rawName) {
                    logicalName = rawName
                    isPlaceholder = false
                } else if let unwrapped = unwrappedPlaceholderName(rawName), validArchive(unwrapped) {
                    logicalName = unwrapped
                    isPlaceholder = true
                } else {
                    continue
                }
                let values = try url.resourceValues(forKeys: keys)
                guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
                if isPlaceholder, byName[logicalName] != nil { continue }
                byName[logicalName] = .init(
                    fileName: logicalName,
                    href: logicalName,
                    sizeBytes: isPlaceholder ? 0 : Int64(values.fileSize ?? 0),
                    lastModified: values.contentModificationDate
                )
            }
            return byName.values.sorted { ($0.lastModified ?? .distantPast, $0.fileName) > ($1.lastModified ?? .distantPast, $1.fileName) }
        }
    }

    func upload(_ file: URL, named name: String) throws {
        try coordinated(archive(name), writing: []) { target in
            let stage = target.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
            defer { try? manager.removeItem(at: stage) }
            try manager.copyItem(at: file, to: stage)
            try manager.moveItem(at: stage, to: target)
        }
    }

    func download(_ name: String, to destination: URL) throws {
        let source = try archive(name)
        if !manager.fileExists(atPath: source.path) {
            try checkPlaceholderIfPresent(for: source)
        }
        try checkFile(source)
        try coordinated(source) { file in
            try checkFile(file)
            try manager.copyItem(at: file, to: destination)
        }
    }

    func delete(_ name: String) throws {
        let target = try archive(name)
        let resolved: URL
        if manager.fileExists(atPath: target.path) {
            resolved = target
        } else {
            let placeholder = placeholderURL(for: target)
            resolved = manager.fileExists(atPath: placeholder.path) ? placeholder : target
        }
        try coordinated(resolved, writing: .forDeleting) { url in
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else { throw DriveError.permission }
            try manager.removeItem(at: url)
        }
    }

    private func progressURL(_ book: BookProgress) throws -> URL {
        let name = WebDAVClient.progressFilename(name: book.name, author: book.author)
        return try directory("bookProgress").appendingPathComponent(name)
    }

    private func loadProgress(_ file: URL, for book: BookProgress) throws -> WebDAVClient.ProgressFile {
        try checkFile(file)
        guard let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 64 * 1024 else {
            throw CocoaError(.fileReadTooLarge)
        }
        let data = try Data(contentsOf: file)
        let value = try JSONDecoder().decode(BookProgress.self, from: data)
        guard value.name == book.name, value.author == book.author, value.durChapterIndex >= 0,
              value.durChapterPos >= 0, value.durChapterTime >= 0 else { throw CocoaError(.fileReadCorruptFile) }
        return .init(progress: value, etag: Data(SHA256.hash(data: data)).base64EncodedString(), modified: nil)
    }

    func readProgress(for book: BookProgress) throws -> WebDAVClient.ProgressFile? {
        let url = try progressURL(book)
        if !manager.fileExists(atPath: url.path) {
            try checkPlaceholderIfPresent(for: url)
            return nil
        }
        try checkFile(url)
        return try coordinated(url) { try loadProgress($0, for: book) }
    }

    func writeProgress(_ book: BookProgress, replacing previous: WebDAVClient.ProgressFile?) throws {
        let data = try JSONEncoder().encode(book)
        guard data.count <= 64 * 1024 else { throw LibraryBackupError.tooLarge }
        try coordinated(progressURL(book), writing: .forReplacing) { file in
            if !manager.fileExists(atPath: file.path) {
                try checkPlaceholderIfPresent(for: file)
            }
            let current = manager.fileExists(atPath: file.path) ? try loadProgress(file, for: book) : nil
            // Compare and replace in one local coordination block. iCloud may
            // still deliver offline edits later, unlike a server-side If-Match.
            guard current?.etag == previous?.etag else {
                throw WebDAVError.unexpectedStatus(412, "另一台设备已更新进度")
            }
            try Task.checkCancellation()
            try data.write(to: file, options: .atomic)
        }
    }
}
