import Foundation
import Testing
import LegadoCore
@testable import LegadoAppModels

@MainActor
struct BookLibraryRegressionTests {
    private let source = BookSource(bookSourceUrl: "https://source.test", bookSourceName: "测试源")

    private func fixture() -> (Book, [BookChapter]) {
        var book = Book(bookUrl: "https://source.test/book", name: "书", origin: source.bookSourceUrl)
        book.totalChapterNum = 2
        book.durChapterTitle = "第一章"
        let chapters = (0..<3).map {
            BookChapter(url: "https://source.test/\($0)", title: ["第一章", "第二章", "第三章"][$0], bookUrl: book.bookUrl, index: $0)
        }
        return (book, chapters)
    }

    @Test func unreadCountDistinguishesUnopenedBooksFromChapterZeroAndUpdates() {
        var (book, _) = fixture()
        book.lastCheckCount = 1
        #expect(book.unreadChapterCount == 2)
        book.durChapterPos = 5
        #expect(book.unreadChapterCount == 1)
        book.durChapterIndex = 1
        #expect(book.unreadChapterCount == 0)
        book.durChapterIndex = .max
        #expect(book.unreadChapterCount == 0)
        book.totalChapterNum = 0
        #expect(book.unreadChapterCount == nil)
    }

    @Test func addingBookBeforeInitialLoadPreservesExistingShelfAndDirectory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try LegadoDatabase(url: root.appendingPathComponent("books.sqlite3"))
        let shelf = SQLiteBookRepository(database: db)
        let directory = SQLiteBookChapterRepository(database: db)
        let (original, chapters) = fixture()
        try await shelf.save([original])
        try await directory.save(chapters, bookURL: original.bookUrl)
        let model = BookLibraryModel(repository: shelf, chapterRepository: directory)
        let incoming = Book(bookUrl: "new", name: "新书", origin: source.id)

        #expect(await model.addOrUpdate(incoming))

        #expect(model.books.map(\.bookUrl) == [original.bookUrl, incoming.bookUrl])
        #expect(try await shelf.load() == model.books)
        #expect(try await directory.load(bookURL: original.bookUrl) == chapters)
    }

    @Test func simultaneousInitialAdditionsKeepEveryBook() async {
        let (original, _) = fixture()
        let shelf = InMemoryBookRepository(books: [original])
        let model = BookLibraryModel(repository: shelf, chapterRepository: InMemoryBookChapterRepository())
        let first = Book(bookUrl: "first", name: "第一本")
        let second = Book(bookUrl: "second", name: "第二本")
        let additions = [first, second].map { book in Task { await model.addOrUpdate(book) } }
        for addition in additions { #expect(await addition.value) }
        #expect(Set(model.books.map(\.bookUrl)) == [original.bookUrl, first.bookUrl, second.bookUrl])
        #expect(await shelf.load() == model.books)
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["rename", "delete", "import"])
    func failedFileMutationCannotLeakIntoNextShelfWrite(operation: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let managed = root.appendingPathComponent("managed", isDirectory: true)
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let input = (operation == "import" ? root : managed).appendingPathComponent("书.txt")
        try Data("第一章\n正文内容".utf8).write(to: input)
        let local = try LocalBookService().openTextFile(at: input).book
        let original = operation == "import" ? [] : [local]
        let shelf = SuspendedFailOnceBookRepository(books: original)
        let model = BookLibraryModel(repository: shelf, localDirectory: managed, chapterRepository: InMemoryBookChapterRepository())
        await model.load()
        let change = Task {
            switch operation {
            case "rename": try? await model.renameLocalFile(at: input, to: "新名")
            case "delete": try? await model.deleteLocalFile(at: input)
            default: await model.importLocalFiles([input])
            }
        }
        await shelf.waitForSave()
        let other = Book(bookUrl: "other", name: "另一本")
        var adding = false
        let add = Task { adding = true; return await model.addOrUpdate(other) }
        while !adding { await Task.yield() }
        await shelf.finishSave()
        await change.value
        #expect(await add.value)
        #expect(model.books == original + [other])
        #expect(await shelf.load() == model.books)
        let fileURLs = try await model.localFiles.list().map(\.url.absoluteString)
        #expect(fileURLs == original.map(\.bookUrl))
    }

    @Test func delayedProgressFromPreviousSourceCannotOverwriteSameURLReplacement() async {
        let (original, chapters) = fixture()
        var replacement = original
        replacement.origin = "new-source"
        replacement.durChapterTitle = "新源第一章"
        replacement.durChapterPos = 42
        let repository = InMemoryBookRepository(books: [replacement])
        let model = BookLibraryModel(repository: repository, chapterRepository: InMemoryBookChapterRepository())
        await model.load()

        await model.updateProgress(for: original, chapter: chapters[1], position: 123)

        #expect(model.books == [replacement])
        #expect(await repository.load() == [replacement])
        #expect(model.pendingReadingProgress(for: replacement) == nil)
    }

    @Test func customCoverPersistsWithoutReplacingSourceOrReadingProgress() async {
        var (book, chapters) = fixture()
        book.coverUrl = "/original.jpg"
        let repository = InMemoryBookRepository(books: [book])
        let model = BookLibraryModel(repository: repository, chapterRepository: InMemoryBookChapterRepository())
        await model.load()
        await model.updateProgress(for: book, chapter: chapters[1], position: 42)
        var expected = model.books[0]
        let cover = "data:image/jpeg;base64,Y292ZXI="
        expected.customCoverUrl = cover
        #expect(await model.setCustomCover(cover, for: book))
        await model.load()
        #expect(model.books == [expected])
        #expect(model.books.first?.displayCoverURL == cover)
        #expect(await model.setCustomCover(nil, for: book))
        expected.customCoverUrl = nil
        #expect(await repository.load() == [expected])
        #expect(model.books.first?.displayCoverURL == book.coverUrl)
    }

    @Test func coverChangeRejectsStaleSourceAndRollsBackFailedWrite() async {
        let (book, _) = fixture()
        let model = BookLibraryModel(repository: FailingBookRepository(books: [book]), chapterRepository: InMemoryBookChapterRepository())
        await model.load()
        var stale = book
        stale.origin = "old"
        #expect(await model.setCustomCover("cover", for: stale) == false)
        #expect(model.errorMessage == nil)
        #expect(await model.setCustomCover("cover", for: book) == false)
        #expect(model.errorMessage != nil)
        #expect(model.books == [book])
    }

    @Test func remarkPersistsOnlyTheEditedFieldAndClearsWhitespace() async {
        let (snapshot, chapters) = fixture()
        let repository = InMemoryBookRepository(books: [snapshot])
        let model = BookLibraryModel(repository: repository, chapterRepository: InMemoryBookChapterRepository())
        await model.load()
        await model.updateProgress(for: snapshot, chapter: chapters[1], position: 42)
        var expected = model.books[0]
        expected.remark = "重读序章\n留意伏笔"
        #expect(await model.updateRemark(" \n重读序章\n留意伏笔\t ", for: snapshot))
        await model.load()
        #expect(model.books == [expected])
        #expect(await model.addOrUpdate(snapshot, chapters: chapters))
        #expect(await repository.load() == [expected])

        #expect(await model.updateRemark(" \t\n ", for: snapshot))
        #expect(model.books.first?.remark == nil)
        #expect(await model.addOrUpdate(expected))
        expected.remark = nil
        #expect(await repository.load() == [expected])
        #expect(await model.updateRemark("新备注", for: snapshot))
        #expect(await model.updateRemark(nil, for: snapshot))
        #expect(await repository.load() == [expected])
    }

    @Test func remarkRejectsStaleSourceAndRestoresPreviousValueOnFailure() async {
        var book = fixture().0
        book.remark = "已保存"
        let repository = FailingBookRepository(books: [book])
        let model = BookLibraryModel(repository: repository)
        await model.load()
        var stale = book
        stale.origin = "old"
        #expect(await model.updateRemark("过期", for: stale) == false)
        #expect(await model.updateRemark("未入架", for: Book(bookUrl: "other", name: "预览")) == false)
        #expect(model.errorMessage == nil)
        #expect(await model.updateRemark("修改", for: book) == false)
        #expect(model.errorMessage != nil)
        #expect(model.books == [book])
        #expect(await repository.load() == [book])
    }

    @Test(.timeLimit(.minutes(1))) func failedRemarkCannotLeakIntoConcurrentShelfWrite() async {
        let (book, _) = fixture()
        let repository = SuspendedFailOnceBookRepository(books: [book])
        let model = BookLibraryModel(repository: repository)
        await model.load()
        let edit = Task { await model.updateRemark("保存失败", for: book) }
        await repository.waitForSave()
        var groupStarted = false
        let group = Task { groupStarted = true; await model.setBook(book, groupIDs: [4]) }
        while !groupStarted { await Task.yield() }
        await repository.finishSave()
        #expect(await edit.value == false)
        await group.value
        #expect(model.books.first?.remark == nil)
        #expect(model.books.first?.group == 4)
        #expect(await repository.load() == model.books)
    }

    @Test func customCoverPersistsAcrossReloadAndCanBeRestoredToSourceCover() async throws {
        let (book, _) = fixture()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let databaseURL = directory.appendingPathComponent("books.sqlite")
        let repository = SQLiteBookRepository(database: try LegadoDatabase(url: databaseURL))
        try await repository.save([book])
        let model = BookLibraryModel(repository: repository, chapterRepository: InMemoryBookChapterRepository())
        await model.load()
        let selectedCover = "data:image/jpeg;base64,AA=="
        #expect(await model.setCustomCover(selectedCover, for: book))
        #expect(model.books.first?.customCoverUrl == selectedCover)
        #expect(try await repository.load().first?.customCoverUrl == selectedCover)

        let reopenedRepository = SQLiteBookRepository(database: try LegadoDatabase(url: databaseURL))
        let restored = BookLibraryModel(repository: reopenedRepository, chapterRepository: InMemoryBookChapterRepository())
        await restored.load()
        #expect(restored.books.first?.customCoverUrl == selectedCover)
        #expect(await restored.setCustomCover(nil, for: book))
        #expect(try await reopenedRepository.load().first?.customCoverUrl == nil)
    }

    @Test(arguments: [false, true]) func sourceSwitchKeepsLatestCustomCoverInsteadOfPreparedSnapshot(restoresSourceCover: Bool) async {
        var (book, chapters) = fixture()
        book.customCoverUrl = "data:image/jpeg;base64,old"
        let repository = InMemoryBookRepository(books: [book])
        let model = BookLibraryModel(repository: repository, chapterRepository: InMemoryBookChapterRepository())
        await model.load()
        let selectedCover = restoresSourceCover ? nil : "data:image/jpeg;base64,new"
        #expect(await model.setCustomCover(selectedCover, for: book))
        var replacement = book
        replacement.bookUrl += "/new-source"
        replacement.origin = "new-source"
        let replacementChapters = chapters.map { chapter in
            var value = chapter
            value.bookUrl = replacement.bookUrl
            return value
        }
        let report = BookSourceSwitchReport(book: replacement, chapters: replacementChapters, exactChapterMatch: true)

        #expect(await model.commitSourceSwitch(oldBookURL: book.bookUrl, report: report))
        #expect(model.books.first?.customCoverUrl == selectedCover)
        #expect(await repository.load().first?.customCoverUrl == selectedCover)
    }

    @Test func cancelledCustomCoverUpdateDoesNotMutateTheShelf() async {
        let (book, _) = fixture()
        let repository = InMemoryBookRepository(books: [book])
        let model = BookLibraryModel(repository: repository, chapterRepository: InMemoryBookChapterRepository())
        await model.load()
        let saving = Task { @MainActor in
            await model.setCustomCover("data:image/jpeg;base64,new", for: book)
        }
        saving.cancel()
        #expect(!(await saving.value))
        #expect(model.books == [book])
        #expect(await repository.load() == [book])
    }

    @Test func customCoverUpdateDoesNotInsertUnshelvedPreview() async {
        let (book, _) = fixture()
        let repository = InMemoryBookRepository()
        let model = BookLibraryModel(repository: repository, chapterRepository: InMemoryBookChapterRepository())
        await model.load()
        #expect(!(await model.setCustomCover("data:image/jpeg;base64,AA==", for: book)))
        #expect(await repository.load().isEmpty)
    }

    @Test func readerSettingSavesOnlyChangedFieldAndKeepsCurrentMetadataAndProgress() async {
        let (snapshot, chapters) = fixture()
        var current = snapshot
        current.name = "后台更新的名称"
        current.variable = "{\"token\":\"new\"}"
        current.readConfig = BookReadConfig()
        current.readConfig?.ttsEngine = "saved-engine"
        let repository = InMemoryBookRepository(books: [current])
        let model = BookLibraryModel(repository: repository, chapterRepository: InMemoryBookChapterRepository())
        await model.load()
        await model.updateProgress(for: current, chapter: chapters[1], position: 42)
        let saved = await model.updateReadConfig(for: snapshot) { $0.reSegment = true }
        #expect(saved)
        #expect(model.books.first?.name == current.name)
        #expect(model.books.first?.variable == current.variable)
        #expect(model.books.first?.durChapterPos == 42)
        #expect(model.books.first?.readConfig?.ttsEngine == "saved-engine")
        #expect(model.books.first?.readConfig?.reSegment == true)
        #expect(await repository.load() == model.books)
    }

    @Test func audioSettingsAndMillisecondProgressSurviveShelfReloadPerBook() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try LegadoDatabase(url: root.appendingPathComponent("books.sqlite3"))
        let repository = SQLiteBookRepository(database: database)
        let directory = SQLiteBookChapterRepository(database: database)
        var (book, chapters) = fixture()
        book.type = 1
        var other = Book(bookUrl: book.bookUrl + "/other", name: "另一本", origin: book.origin)
        other.type = 1
        try await repository.save([book, other])
        let model = BookLibraryModel(repository: repository, chapterRepository: directory)
        await model.load()

        var settings = model.audioConfig(for: book)
        settings.playSpeed = 1.75
        settings.playMode = AudioPlayMode.listLoop.rawValue
        #expect(await model.saveAudioConfig(settings, for: book))
        await model.updateProgress(for: book, chapter: chapters[1], position: 83_456)
        settings.openCredits = 25
        settings.closeCredits = 12
        #expect(await model.saveAudioConfig(settings, for: book))

        let restored = BookLibraryModel(repository: repository, chapterRepository: directory)
        await restored.load()
        let current = try #require(restored.books.first)
        let config = try #require(current.readConfig)
        #expect(config.playSpeed == 1.75)
        #expect(config.playMode == AudioPlayMode.listLoop.rawValue)
        #expect(config.openCredits == 25)
        #expect(config.closeCredits == 12)
        #expect(current.durChapterIndex == chapters[1].index)
        #expect(current.durChapterTitle == chapters[1].title)
        #expect(current.durChapterPos == 83_456)
        #expect(restored.books.last == other)
    }

    @Test func audioPreviewRemembersSettingsUntilAddedToShelf() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let repository = InMemoryBookRepository()
        let directory = InMemoryBookChapterRepository()
        var (book, chapters) = fixture()
        book.type = 1
        book.readConfig = BookReadConfig()
        book.readConfig?.reverseToc = true
        let model = BookLibraryModel(repository: repository, chapterRepository: directory, progressDefaults: defaults)
        await model.load()
        var settings = BookReadConfig()
        settings.playSpeed = 1.25
        settings.playMode = AudioPlayMode.singleLoop.rawValue
        settings.openCredits = 9
        settings.closeCredits = 16
        #expect(await model.saveAudioConfig(settings, for: book))
        await model.updateProgress(for: book, chapter: chapters[1], position: 26_789)
        #expect(await repository.load().isEmpty)

        let reopened = BookLibraryModel(repository: repository, chapterRepository: directory, progressDefaults: defaults)
        await reopened.load()
        var expected = settings
        expected.reverseToc = true
        #expect(reopened.audioConfig(for: book) == expected)
        var alternate = book
        alternate.origin = "https://another-source.test"
        #expect(reopened.audioConfig(for: alternate) == book.readConfig)
        #expect(await reopened.addOrUpdate(book, chapters: chapters))
        let stored = try #require(await repository.load().first)
        #expect(stored.readConfig == expected)
        #expect(stored.durChapterPos == 26_789)
        #expect(await reopened.saveAudioConfig(BookReadConfig(), for: alternate) == false)
        #expect(reopened.audioConfig(for: book) == expected)
    }

    @Test func readerSettingDoesNotInsertPreviewOrRestoreStaleSource() async {
        let (snapshot, _) = fixture()
        let repository = InMemoryBookRepository()
        let model = BookLibraryModel(repository: repository, chapterRepository: InMemoryBookChapterRepository())
        await model.load()
        let previewSave = await model.updateReadConfig(for: snapshot) { $0.reSegment = true }
        #expect(!previewSave)
        #expect(model.books.isEmpty)
        var switched = snapshot
        switched.origin = "new-source"
        await model.addOrUpdate(switched)
        let staleSave = await model.updateReadConfig(for: snapshot) { $0.reSegment = true }
        #expect(!staleSave)
        #expect(model.books == [switched])
        #expect(await repository.load() == [switched])
    }

    @Test func togglingUpdatesDoesNotShelvePreviewOrOverwriteCurrentMetadata() async {
        let (book, _) = fixture()
        let repository = InMemoryBookRepository()
        let model = BookLibraryModel(repository: repository, chapterRepository: InMemoryBookChapterRepository())
        await model.load()
        await model.toggleCanUpdate(for: book)
        #expect(await repository.load().isEmpty)

        var stored = book
        stored.name = "最新标题"
        await model.addOrUpdate(stored)
        await model.toggleCanUpdate(for: book)
        stored.canUpdate.toggle()
        #expect(await repository.load() == [stored])
    }

    @Test func preparedUpdateCountsNewChaptersAgainstStoredDirectoryWhenBookTotalIsStale() async {
        let (snapshot, chapters) = fixture()
        var book = snapshot
        book.totalChapterNum = 0
        let directory = InMemoryBookChapterRepository(values: [book.bookUrl: Array(chapters.prefix(2))])
        let repository = InMemoryBookRepository(books: [book])
        let model = BookLibraryModel(repository: repository, chapterRepository: directory)
        await model.load()
        #expect(await model.commitPreparedUpdate(requestedBook: book,
            report: .init(book: book, chapters: chapters, addedChapterCount: 1)))
        #expect(model.books.first?.totalChapterNum == 3)
        #expect(model.books.first?.lastCheckCount == 1)
        #expect(await repository.load() == model.books)
    }

    @Test func readerSettingPersistenceFailureKeepsSavedConfiguration() async {
        let (book, _) = fixture()
        let model = BookLibraryModel(repository: FailingBookRepository(books: [book]), chapterRepository: InMemoryBookChapterRepository())
        await model.load()
        let saved = await model.updateReadConfig(for: book) { $0.reSegment = true }
        #expect(!saved)
        #expect(model.books == [book])
        #expect(model.errorMessage != nil)
    }

    @Test(arguments: [false, true]) func preUpdateURLMigrationCommitsSafelyAndKeepsCacheOnFailure(fails: Bool) async throws {
        let (old, oldChapters) = fixture()
        var replacement = old
        replacement.bookUrl += "/rotated"
        replacement.name = "规则更名"
        replacement.tocUrl = replacement.bookUrl + "/toc"
        replacement.variable = "{\"token\":\"new\"}"
        let chapters = oldChapters.map { chapter in
            var value = chapter; value.bookUrl = replacement.bookUrl; value.url += "/rotated"; return value
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = ChapterContentCache(directory: directory)
        try await cache.save(.init(bookURL: old.bookUrl, chapterURL: oldChapters[0].url, content: "离线正文", sourceID: old.origin))
        let repository: any BookRepository = fails ? FailingBookRepository(books: [old]) : InMemoryBookRepository(books: [old])
        let directories = InMemoryBookChapterRepository(values: [old.bookUrl: oldChapters])
        let model = BookLibraryModel(repository: repository, chapterRepository: directories, chapterCache: cache)
        await model.load()
        let succeeded = await model.commitPreparedUpdate(requestedBook: old,
            report: .init(book: replacement, chapters: chapters, addedChapterCount: 1))
        #expect(succeeded == !fails)
        #expect(model.books.first?.bookUrl == (fails ? old.bookUrl : replacement.bookUrl))
        #expect(try await repository.load() == model.books)
        #expect(await directories.load(bookURL: old.bookUrl) == (fails ? oldChapters : []))
        #expect(await directories.load(bookURL: replacement.bookUrl) == (fails ? [] : chapters))
        #expect(try await cache.load(bookURL: old.bookUrl, chapterURL: oldChapters[0].url)?.content == "离线正文")
        if !fails {
            #expect(model.books.first?.name == replacement.name)
            #expect(model.books.first?.variable == replacement.variable)
            #expect(try await cache.load(bookURL: replacement.bookUrl, chapterURL: chapters[0].url)?.content == "离线正文")
        }
    }

    @Test func preUpdateURLCollisionPreservesBothShelfRecords() async {
        let (old, chapters) = fixture()
        let other = Book(bookUrl: "occupied", name: "另一作品", origin: source.id)
        var changed = old; changed.bookUrl = other.bookUrl
        let repository = InMemoryBookRepository(books: [old, other])
        let directories = InMemoryBookChapterRepository(values: [old.bookUrl: chapters])
        let model = BookLibraryModel(repository: repository, chapterRepository: directories)
        await model.load()
        #expect(await model.commitPreparedUpdate(requestedBook: old, report: .init(book: changed, chapters: chapters, addedChapterCount: 0)) == false)
        #expect(model.books == [old, other])
        #expect(await repository.load() == [old, other])
        #expect(await directories.load(bookURL: old.bookUrl) == chapters)
        #expect(model.errorMessage?.contains("另一条书架记录") == true)
    }

    @Test func preparedMetadataRetainsLatestShelfProgressAndUserEdits() async {
        let (old, chapters) = fixture()
        let repository = InMemoryBookRepository(books: [old])
        let model = BookLibraryModel(repository: repository, chapterRepository: InMemoryBookChapterRepository())
        await model.load()
        await model.updateProgress(for: old, chapter: chapters[1], position: 77)
        await model.setBook(old, groupIDs: [8])
        #expect(await model.updateRemark("更新发生时添加的备注", for: old))
        var prepared = old; prepared.name = "规则更名"; prepared.group = 4; prepared.bookUrl += "/new"
        let updated = chapters.map { chapter in var value = chapter; value.bookUrl = prepared.bookUrl; return value }
        #expect(await model.commitPreparedUpdate(requestedBook: old, report: .init(book: prepared, chapters: updated, addedChapterCount: 1)))
        #expect(model.books.first?.name == "规则更名")
        #expect(model.books.first?.group == 8)
        #expect(model.books.first?.durChapterIndex == 1)
        #expect(model.books.first?.durChapterPos == 77)
        #expect(model.books.first?.remark == "更新发生时添加的备注")
    }

    @Test func delayedOldSourceRefreshCannotOverwriteSameURLSourceSwitchDirectory() async {
        let (old, oldChapters) = fixture()
        let directories = InMemoryBookChapterRepository(values: [old.bookUrl: oldChapters])
        let repository = InMemoryBookRepository(books: [old])
        let loader = DelayedChapterLoader(chapters: oldChapters)
        let model = BookLibraryModel(repository: repository,
                                     updateCoordinator: .init(repository: directories, loader: loader),
                                     chapterRepository: directories)
        await model.load()
        let refresh = Task { await model.checkForUpdates(sources: [source]) }
        await loader.waitForRequest()
        var replacement = old
        replacement.origin = "new-source"
        replacement.durChapterPos = 42
        let newChapters = [BookChapter(url: "new/1", title: "新源章节", bookUrl: old.bookUrl, index: 0)]
        let switched = await model.commitSourceSwitch(oldBookURL: old.bookUrl,
            report: .init(book: replacement, chapters: newChapters, exactChapterMatch: true))
        #expect(switched)
        await loader.finish()
        await refresh.value
        #expect(model.books == [replacement])
        #expect(await repository.load() == [replacement])
        #expect(await directories.load(bookURL: old.bookUrl) == newChapters)
    }

    @Test func sourceSwitchCannotOverwriteAnEditionAddedDuringPreview() async {
        let (old, chapters) = fixture()
        var target = old
        target.origin = "other"
        target.bookUrl = "https://other.test/book"
        let preview = BookSourceSwitchReport(
            book: target, chapters: [.init(url: "new", title: "新版", bookUrl: target.bookUrl, index: 0)],
            exactChapterMatch: true)
        let repository = InMemoryBookRepository(books: [old])
        let directory = InMemoryBookChapterRepository(values: [old.bookUrl: chapters])
        let model = BookLibraryModel(repository: repository, chapterRepository: directory)
        await model.load()
        #expect(model.sourceSwitchConflict(oldBookURL: old.bookUrl, targetURL: target.bookUrl) == nil)
        target.durChapterPos = 57
        target.customTag = "单独收藏"
        let existing = [BookChapter(url: "saved", title: "原目录", bookUrl: target.bookUrl, index: 0)]
        #expect(await model.addOrUpdate(target, chapters: existing))
        #expect(await model.commitSourceSwitch(oldBookURL: old.bookUrl, report: preview) == false)
        #expect(model.errorMessage?.contains("已在书架") == true)
        #expect(model.books == [old, target])
        #expect(await repository.load() == model.books)
        #expect(await directory.load(bookURL: old.bookUrl) == chapters)
        #expect(await directory.load(bookURL: target.bookUrl) == existing)
    }

    @Test(arguments: [false, true]) func failedSourceSwitchRestoresTargetDirectoryAndKeepsOriginalBook(sameURL: Bool) async {
        let (old, oldChapters) = fixture()
        var replacement = old
        replacement.origin = "new-source"
        if !sameURL { replacement.bookUrl += "/new" }
        let newChapters = [BookChapter(url: "new/1", title: "新章节", bookUrl: replacement.bookUrl, index: 0)]
        let directories = InMemoryBookChapterRepository(values: [old.bookUrl: oldChapters])
        let model = BookLibraryModel(repository: FailingBookRepository(books: [old]), chapterRepository: directories)
        await model.load()
        let succeeded = await model.commitSourceSwitch(oldBookURL: old.bookUrl,
            report: .init(book: replacement, chapters: newChapters, exactChapterMatch: true))
        #expect(!succeeded)
        #expect(model.books == [old])
        #expect(await directories.load(bookURL: old.bookUrl) == oldChapters)
        if !sameURL { #expect(await directories.load(bookURL: replacement.bookUrl).isEmpty) }
        #expect(model.errorMessage != nil)
    }

    @Test(arguments: [false, true]) func successfulSourceSwitchCommitsDirectoryBeforeRemovingOldCache(sameURL: Bool) async {
        let (old, oldChapters) = fixture()
        var replacement = old
        replacement.origin = "new-source"
        if !sameURL { replacement.bookUrl += "/new" }
        let newChapters = [BookChapter(url: "new/1", title: "新章节", bookUrl: replacement.bookUrl, index: 0)]
        let repository = InMemoryBookRepository(books: [old])
        let directories = InMemoryBookChapterRepository(values: [old.bookUrl: oldChapters])
        let model = BookLibraryModel(repository: repository, chapterRepository: directories)
        await model.load()
        #expect(await model.updateRemark("预览后编辑", for: old))
        let succeeded = await model.commitSourceSwitch(oldBookURL: old.bookUrl,
            report: .init(book: replacement, chapters: newChapters, exactChapterMatch: true))
        #expect(succeeded)
        replacement.remark = "预览后编辑"
        #expect(await repository.load() == [replacement])
        #expect(model.books == [replacement])
        #expect(await directories.load(bookURL: replacement.bookUrl) == newChapters)
        if !sameURL { #expect(await directories.load(bookURL: old.bookUrl).isEmpty) }
    }

    @Test func failedSourceSwitchCannotLeakIntoConcurrentShelfSave() async {
        let (old, oldChapters) = fixture()
        var replacement = old
        replacement.origin = "new-source"
        let repository = SuspendedFailOnceBookRepository(books: [old])
        let directories = InMemoryBookChapterRepository(values: [old.bookUrl: oldChapters])
        let model = BookLibraryModel(repository: repository, chapterRepository: directories)
        await model.load()
        let commit = Task { await model.commitSourceSwitch(oldBookURL: old.bookUrl,
            report: .init(book: replacement, chapters: [.init(url: "new/1", title: "新章", bookUrl: old.bookUrl, index: 0)], exactChapterMatch: true)) }
        await repository.waitForSave()
        var groupStarted = false
        let group = Task { groupStarted = true; await model.setBook(old, groupIDs: [4]) }
        while !groupStarted { await Task.yield() }
        await repository.finishSave()
        #expect(await commit.value == false)
        await group.value
        #expect(model.books.first?.origin == old.origin)
        #expect(model.books.first?.group == 4)
        #expect(await repository.load() == model.books)
        #expect(await directories.load(bookURL: old.bookUrl) == oldChapters)
    }

    @Test func sourceSwitchReportsFailureWhenRollbackAlsoFails() async {
        let (old, chapters) = fixture()
        let directory = FailingSourceSwitchRestoreRepository(chapters: chapters)
        let model = BookLibraryModel(repository: FailingBookRepository(books: [old]), chapterRepository: directory)
        await model.load()
        let succeeded = await model.commitSourceSwitch(oldBookURL: old.bookUrl,
            report: .init(book: old, chapters: [.init(url: "new/1", title: "新章", bookUrl: old.bookUrl, index: 0)], exactChapterMatch: true))
        #expect(!succeeded)
        #expect(model.books == [old])
        #expect(model.errorMessage?.contains("原目录恢复也失败") == true)
    }

    @Test func staleReloadCannotOverwriteNewProgressOrGroupOptions() async {
        let (old, chapters) = fixture()
        let group = BookGroup(groupId: 4, groupName: "分组")
        let books = DelayedReloadBookRepository(books: [old])
        let groups = DelayedReloadGroupRepository(groups: [group])
        let model = BookLibraryModel(repository: books, groupRepository: groups)
        await model.load()
        let reload = Task { await model.load() }
        await books.waitForReload()
        await groups.waitForReload()
        await model.updateProgress(for: old, chapter: chapters[1], position: 84)
        await model.setGroupSort(group, sort: BookshelfSort.author.rawValue)
        await books.finishReload()
        await groups.finishReload()
        await reload.value
        #expect(model.books.first?.durChapterPos == 84)
        #expect(model.groups.first?.bookSort == BookshelfSort.author.rawValue)
        #expect(await books.load() == model.books)
        #expect(await groups.load() == model.groups)
    }

    @Test func earlierReloadCannotReplaceLaterLoadResult() async {
        let (old, _) = fixture()
        let repository = DelayedReloadBookRepository(books: [old])
        let model = BookLibraryModel(repository: repository)
        await model.load()
        let earlier = Task { await model.load() }
        await repository.waitForReload()
        var changed = old
        changed.name = "新载入的数据"
        await repository.save([changed])
        await model.load()
        await repository.finishReload()
        await earlier.value
        #expect(model.books == [changed])
    }

    @Test func onlyReadUpdateMeansNoUnreadChaptersIncludingZeroAndOneChapterBooks() async {
        var caughtUp = fixture().0
        caughtUp.bookUrl += "/caught-up"
        caughtUp.durChapterIndex = 1
        var stillReading = fixture().0
        stillReading.bookUrl += "/unread"
        stillReading.durChapterTime = 123
        var oneChapter = fixture().0
        oneChapter.bookUrl += "/one"
        oneChapter.totalChapterNum = 1
        var noChapters = fixture().0
        noChapters.bookUrl += "/empty"
        noChapters.totalChapterNum = 0
        let loader = RecordingShelfChapterLoader()
        let model = BookLibraryModel(repository: InMemoryBookRepository(books: [caughtUp, stillReading, oneChapter, noChapters]),
                                     updateCoordinator: .init(repository: InMemoryBookChapterRepository(), loader: loader),
                                     chapterRepository: InMemoryBookChapterRepository())
        await model.load()
        await model.checkForUpdates(sources: [source], onlyRead: true)
        #expect(Set(await loader.requestedURLs) == Set([caughtUp.bookUrl, oneChapter.bookUrl, noChapters.bookUrl]))
    }

    @Test func groupUpdateHonorsMembershipAndCaughtUpSetting() async {
        var caughtUp = fixture().0
        caughtUp.bookUrl += "/group"
        caughtUp.group = 4
        caughtUp.durChapterIndex = 1
        var stillReading = caughtUp
        stillReading.bookUrl += "/unread"
        stillReading.durChapterIndex = 0
        var other = caughtUp
        other.bookUrl += "/other"
        other.group = 8
        var local = caughtUp
        local.bookUrl += "/local"
        local.origin = "local"
        var disabled = caughtUp
        disabled.bookUrl += "/disabled"
        disabled.canUpdate = false
        let group = BookGroup(groupId: 4, groupName: "追更", onlyUpdateRead: true)
        let loader = RecordingShelfChapterLoader()
        let model = BookLibraryModel(repository: InMemoryBookRepository(books: [caughtUp, stillReading, other, local, disabled]),
                                     updateCoordinator: .init(repository: InMemoryBookChapterRepository(), loader: loader),
                                     chapterRepository: InMemoryBookChapterRepository(),
                                     groupRepository: InMemoryBookGroupRepository(groups: [group]))
        await model.load()
        await model.checkForUpdates(sources: [source], group: group)
        #expect(await loader.requestedURLs == [caughtUp.bookUrl])
    }

    @Test(arguments: [false, true])
    func updateOnlyDownloadsCommittedAppend(failsToSave: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let book = fixture().0
        let directory = InMemoryBookChapterRepository()
        let old = (0..<2).map { BookChapter(url: "\(book.id)/\($0)", title: "第\($0)章", bookUrl: book.id, index: $0) }
        await directory.save(old, bookURL: book.id)
        let service = UpdateContentRecorder()
        let files = OfflineEditionFiles(root: folder.appendingPathComponent("downloads"))
        let cache = ChapterContentCache(directory: folder.appendingPathComponent("reader"), offlineFiles: files)
        let queue = OfflineEditions(files: files, coordinator: .init(loader: service, cache: cache))
        await queue.configureAutomaticCaching(enabled: true, wifiOnly: false)
        try await queue.activate(sources: [source])
        let shelf: any BookRepository
        if failsToSave { shelf = FailingBookRepository(books: [book]) }
        else { shelf = InMemoryBookRepository(books: [book]) }
        let model = BookLibraryModel(repository: shelf,
                                     updateCoordinator: .init(repository: directory, loader: RecordingShelfChapterLoader()),
                                     chapterRepository: directory, chapterCache: cache, offlineEditions: queue)
        await model.load()
        await model.checkForUpdates(sources: [source])
        if failsToSave {
            #expect(await queue.progress.isEmpty)
            #expect(await service.downloads.isEmpty)
            #expect(await directory.load(bookURL: book.id) == old)
        } else {
            for _ in 0..<200 {
                if await queue.progress.first?.state == .finished { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            #expect(await queue.progress.first?.saved == 1)
            #expect(await service.downloads == [book.id + "/2"])
            #expect(await directory.load(bookURL: book.id).count == 3)
        }
    }

    @Test func failedShelfSaveIsNotReportedAsSuccessfulUpdate() async {
        let (book, _) = fixture()
        let model = BookLibraryModel(repository: FailingBookRepository(books: [book]),
                                     updateCoordinator: .init(repository: InMemoryBookChapterRepository(), loader: RecordingShelfChapterLoader()),
                                     chapterRepository: InMemoryBookChapterRepository())
        await model.load()
        await model.checkForUpdates(sources: [source])
        #expect(model.books == [book])
        #expect(model.updateMessage?.contains("1 本因") == true)
        #expect(model.updateMessage?.contains("发现 0 个新章节") == true)
        #expect(model.errorMessage != nil)
    }

    @Test func cancelledShelfRefreshDoesNotStartRemainingBooks() async {
        let (book, chapters) = fixture()
        var other = book
        other.bookUrl += "/other"
        var throttled = source
        throttled.concurrentRate = "1/1000"
        let loader = DelayedChapterLoader(chapters: chapters)
        let model = BookLibraryModel(repository: InMemoryBookRepository(books: [book, other]),
                                     updateCoordinator: .init(repository: InMemoryBookChapterRepository(), loader: loader),
                                     chapterRepository: InMemoryBookChapterRepository())
        await model.load()
        let update = Task { await model.checkForUpdates(sources: [throttled]) }
        await loader.waitForRequest()
        update.cancel()
        await loader.finish()
        await update.value
        #expect(model.books == [book, other])
        #expect(model.updateMessage?.hasPrefix("更新已取消") == true)
        #expect(!model.isCheckingUpdates)
        #expect(await loader.requests == 1)
    }

    @Test func directoryRequestsRotateSourcesAndShowCommittedProgressBeforeSlowBooksFinish() async {
        var limited = source
        limited.concurrentRate = "1/500"
        let other = BookSource(bookSourceUrl: "https://other.test", bookSourceName: "不限速")
        let books = (0..<10).map { index in
            Book(bookUrl: "book-\(index)", name: "书\(index)", origin: index < 3 ? limited.id : other.id)
        }
        let repository = InMemoryBookRepository(books: books)
        let directory = InMemoryBookChapterRepository()
        let loader = ControlledShelfLoader()
        let model = BookLibraryModel(repository: repository, updateCoordinator: .init(repository: directory, loader: loader),
                                     chapterRepository: directory)
        await model.load()
        let update = Task { await model.checkForUpdates(sources: [limited, other]) }
        await loader.waitForRequests(4)
        #expect(Set(await loader.requests) == ["book-0", "book-3", "book-4", "book-5"])
        #expect(model.shelfUpdate == ShelfUpdateProgress(total: 10))
        await loader.resume("book-4")
        await loader.waitForRequests(5)
        #expect(model.shelfUpdate?.checked == 1)
        #expect(model.shelfUpdate?.added == 1)
        #expect(await directory.load(bookURL: "book-4").count == 1)
        #expect(await directory.load(bookURL: "book-0").isEmpty)
        await loader.resumeAll()
        await update.value
        #expect(await loader.peak == 4)
        #expect(await loader.peakBySource[limited.id] == 1)
        #expect((await loader.requests).sorted() == books.map(\.id).sorted())
        #expect(model.shelfUpdate == nil)
        #expect(model.updateMessage?.contains("发现 10 个新章节") == true)
        #expect(await repository.load() == model.books)
    }

    @Test func cancellingFromShelfDiscardsLateCompletionsAndStopsRefilling() async {
        let books = (0..<9).map { Book(bookUrl: "book-\($0)", name: "书\($0)", origin: source.id) }
        let loader = ControlledShelfLoader()
        let directory = InMemoryBookChapterRepository()
        let model = BookLibraryModel(repository: InMemoryBookRepository(books: books),
                                     updateCoordinator: .init(repository: directory, loader: loader),
                                     chapterRepository: directory)
        await model.load()
        let update = Task { await model.checkForUpdates(sources: [source]) }
        await loader.waitForRequests(4)
        await loader.resume("book-1")
        await loader.waitForRequests(5)
        model.cancelShelfUpdate()
        #expect(model.shelfUpdate?.isCancelling == true)
        await loader.resumeAll()
        await update.value
        #expect(await loader.requests.count == 5)
        #expect(model.updateMessage?.contains("已取消，已检查 1 本") == true)
        #expect(model.books.filter { $0.totalChapterNum == 1 }.map(\.id) == ["book-1"])
        #expect(await directory.load(bookURL: "book-0").isEmpty)
        #expect(!model.isCheckingUpdates)
    }

    @Test(arguments: ["disable", "replace", "removeAndReadd", "newerDirectory", "disableSource"])
    func directoryRefreshIgnoresStaleResults(change: String) async {
        let (book, chapters) = fixture()
        let sources = SourceLibraryModel.demo(sources: [source])
        await sources.load()
        let directory = InMemoryBookChapterRepository()
        let loader = DelayedChapterLoader(chapters: chapters)
        let model = BookLibraryModel(repository: InMemoryBookRepository(books: [book]),
                                     updateCoordinator: .init(repository: directory, loader: loader),
                                     chapterRepository: directory)
        await model.load()
        let update = Task { await model.checkForUpdates(sourceLibrary: sources) }
        await loader.waitForRequest()
        switch change {
        case "disable": await model.toggleCanUpdate(for: book)
        case "replace":
            var replacement = book
            replacement.name = "新的书"
            await model.replace(oldBookURL: book.bookUrl, with: replacement)
        case "removeAndReadd":
            await model.remove(bookURL: book.bookUrl)
            await model.addOrUpdate(book)
        case "newerDirectory":
            var current = book
            current.lastCheckTime += 1
            #expect(await model.commitPreparedUpdate(requestedBook: book,
                report: .init(book: current, chapters: Array(chapters.prefix(2)), addedChapterCount: 0)))
        default:
            await sources.setEnabled(false, for: source.id)
        }
        let expectedBooks = model.books
        let expectedChapters = await directory.load(bookURL: book.bookUrl)
        await loader.finish()
        await update.value
        #expect(model.books == expectedBooks)
        #expect(await directory.load(bookURL: book.bookUrl) == expectedChapters)
        #expect(model.updateMessage?.contains("跳过") == true)
    }

    @Test func smartFiltersRespectReadingBoundariesAndGroupMembershipWithoutChangingMasks() async {
        let all = BookGroup(groupId: BookGroup.idAll, groupName: "全部")
        let custom = BookGroup(groupId: 4, groupName: "收藏")
        let other = BookGroup(groupId: 8, groupName: "备选")
        var unread = Book(bookUrl: "unread", name: "单章未读", origin: source.id)
        unread.totalChapterNum = 1
        unread.remark = "\t \n"
        unread.group = 4
        var indexed = Book(bookUrl: "index", name: "按章在读", origin: source.id)
        indexed.durChapterIndex = 1
        indexed.totalChapterNum = 3
        indexed.lastCheckCount = 2
        indexed.remark = "留着重读"
        indexed.group = 4 | 8
        var positioned = Book(bookUrl: "position", name: "本地未知总章数")
        positioned.durChapterPos = 8
        positioned.lastCheckCount = 9
        positioned.group = 4
        var timed = Book(bookUrl: "time", name: "仅有阅读时间", origin: source.id)
        timed.durChapterTime = 1
        timed.totalChapterNum = 2
        timed.group = 8
        var finished = Book(bookUrl: "end", name: "读到最后一章", origin: source.id)
        finished.durChapterIndex = 1
        finished.totalChapterNum = 2
        finished.lastCheckCount = 1
        finished.group = 8
        var single = Book(bookUrl: "single", name: "单章已读完")
        single.totalChapterNum = 1
        single.durChapterTime = 10
        single.remark = "短篇"

        var shelf = [unread, indexed, positioned, timed, finished, single]
        for index in shelf.indices { shelf[index].order = index }
        let stored = Array(shelf.reversed())
        let repository = InMemoryBookRepository(books: stored)
        let groups = InMemoryBookGroupRepository(groups: [custom, other])
        let model = BookLibraryModel(repository: repository, groupRepository: groups)
        await model.load()

        let expected: [BookshelfSmartFilter: [String]] = [
            .all: shelf.map(\.id), .reading: ["index", "position", "time"], .unread: ["unread"],
            .finished: ["end", "single"], .updated: ["index", "end"], .local: ["position", "single"],
            .remarked: ["index", "single"]
        ]
        #expect(BookshelfSmartFilter.allCases.count == expected.count)
        for group in [all, custom] {
            let counts = model.smartFilterCounts(in: group)
            for (filter, ids) in expected {
                let matches = group == all ? ids : ids.filter { ["unread", "index", "position"].contains($0) }
                let actual = model.books(in: group, smartFilter: filter, defaultSort: BookshelfSort.custom.rawValue)
                #expect(actual.map(\.id) == matches)
                #expect(counts[filter] == matches.count)
            }
        }
        #expect(model.books == stored)
        #expect(model.groups == [custom, other])
        #expect(await repository.load() == model.books)
        #expect(await groups.load() == model.groups)
    }

    @Test func groupSortingSupportsEveryAndroidModeAndGlobalFallback() async {
        var first = Book(bookUrl: "a", name: "乙", author: "张三")
        first.durChapterTime = 3; first.latestChapterTime = 1; first.order = 2
        var second = Book(bookUrl: "b", name: "丙", author: "李四")
        second.durChapterTime = 2; second.latestChapterTime = 4; second.order = 0
        var third = Book(bookUrl: "c", name: "甲", author: "王五")
        third.durChapterTime = 1; third.latestChapterTime = 2; third.order = 1
        let model = BookLibraryModel(repository: InMemoryBookRepository(books: [first, second, third]))
        await model.load()
        var group = BookGroup(groupId: BookGroup.idAll, groupName: "全部")
        let expected: [(BookshelfSort, [String])] = [
            (.recentRead, ["a", "b", "c"]), (.recentUpdate, ["b", "c", "a"]),
            (.name, ["b", "c", "a"]), (.custom, ["b", "c", "a"]),
            (.recentReadOrUpdate, ["b", "a", "c"]), (.author, ["b", "c", "a"])
        ]
        for (sort, ids) in expected {
            group.bookSort = sort.rawValue
            #expect(model.books(in: group).map(\.id) == ids)
        }
        group.bookSort = -1
        #expect(model.books(in: group, defaultSort: BookshelfSort.custom.rawValue).map(\.id) == ["b", "c", "a"])
    }

    @Test func groupOptionsPersistAndFailedWriteRollsBack() async {
        let group = BookGroup(groupId: 4, groupName: "分组")
        let repository = InMemoryBookGroupRepository(groups: [group])
        let model = BookLibraryModel(repository: InMemoryBookRepository(), groupRepository: repository)
        await model.load()
        await model.setGroupSort(group, sort: BookshelfSort.author.rawValue)
        await model.setGroupRefreshEnabled(group, enabled: false)
        await model.setGroupOnlyUpdateRead(group, enabled: true)
        let stored = await repository.load()
        #expect(stored.first?.bookSort == BookshelfSort.author.rawValue)
        #expect(stored.first?.enableRefresh == false)
        #expect(stored.first?.onlyUpdateRead == true)
        let reloaded = BookLibraryModel(repository: InMemoryBookRepository(), groupRepository: repository)
        await reloaded.load()
        #expect(reloaded.groups == stored)

        let failed = BookLibraryModel(repository: InMemoryBookRepository(), groupRepository: FailingGroupRepository(groups: [group]))
        await failed.load()
        await failed.setGroupSort(group, sort: 4)
        await failed.setGroupRefreshEnabled(group, enabled: false)
        await failed.setGroupOnlyUpdateRead(group, enabled: true)
        #expect(failed.groups == [group])
        #expect(failed.errorMessage != nil)
    }

    @Test func reorderWithinGroupKeepsOtherBooksAndPersistsGlobalCustomOrder() async {
        let group = BookGroup(groupId: 4, groupName: "分组", bookSort: BookshelfSort.custom.rawValue)
        let values = (0..<4).map { index in
            var book = Book(bookUrl: "\(index)", name: "书\(index)")
            book.group = index.isMultiple(of: 2) ? 4 : 8
            book.order = index
            return book
        }
        let repository = InMemoryBookRepository(books: values)
        let model = BookLibraryModel(repository: repository, groupRepository: InMemoryBookGroupRepository(groups: [group]))
        await model.load()
        await model.moveBooks(in: group, from: IndexSet(integer: 0), to: 2)
        #expect(model.books(in: group).map(\.id) == ["2", "0"])
        #expect(model.books.sorted { $0.order < $1.order }.map(\.id) == ["2", "1", "0", "3"])
        #expect(await repository.load() == model.books)
    }

    @Test func ungroupedBooksIgnoreMembershipBitsWithoutCurrentGroups() async {
        var book = fixture().0
        book.group = 8
        let current = BookGroup(groupId: 4, groupName: "当前分组")
        let model = BookLibraryModel(repository: InMemoryBookRepository(books: [book]),
                                     groupRepository: InMemoryBookGroupRepository(groups: [current]))
        await model.load()
        #expect(model.books(in: .init(groupId: BookGroup.idNetNone, groupName: "未分组")) == [book])
    }

    @Test func directoryRefreshPreservesConcurrentReadingAndGroupChanges() async throws {
        let (book, chapters) = fixture()
        let repository = InMemoryBookRepository(books: [book])
        let loader = DelayedChapterLoader(chapters: chapters)
        let model = BookLibraryModel(
            repository: repository,
            updateCoordinator: .init(repository: InMemoryBookChapterRepository(), loader: loader),
            chapterRepository: InMemoryBookChapterRepository()
        )
        await model.load()
        let update = Task { await model.checkForUpdates(sources: [source]) }
        await loader.waitForRequest()
        await model.updateProgress(for: book, chapter: chapters[1], position: 123)
        await model.setBook(book, groupIDs: [8])
        await loader.finish()
        await update.value

        let stored = try #require(model.books.first)
        #expect(stored.durChapterIndex == 1)
        #expect(stored.durChapterPos == 123)
        #expect(stored.group == 8)
        #expect(stored.totalChapterNum == 3)
        #expect(stored.latestChapterTitle == "第三章")
        #expect(try await repository.load() == model.books)
    }

    @Test func directoryRefreshDoesNotResurrectRemovedBooksOrDropNewBooks() async throws {
        let (book, chapters) = fixture()
        let repository = InMemoryBookRepository(books: [book])
        let loader = DelayedChapterLoader(chapters: chapters)
        let model = BookLibraryModel(
            repository: repository,
            updateCoordinator: .init(repository: InMemoryBookChapterRepository(), loader: loader),
            chapterRepository: InMemoryBookChapterRepository()
        )
        await model.load()
        let update = Task { await model.checkForUpdates(sources: [source]) }
        await loader.waitForRequest()
        await model.remove(bookURL: book.bookUrl)
        let added = Book(bookUrl: "local://new", name: "新增书")
        await model.addOrUpdate(added)
        await loader.finish()
        await update.value

        #expect(model.books == [added])
        #expect(try await repository.load() == [added])
    }

    @Test func overlappingShelfWritesKeepProgressAndGroupChanges() async throws {
        let (book, chapters) = fixture()
        let repository = SuspendedBookRepository(books: [book])
        let model = BookLibraryModel(repository: repository)
        await model.load()
        let progress = Task { await model.updateProgress(for: book, chapter: chapters[1], position: 42) }
        await repository.waitForSave()
        var groupStarted = false
        let group = Task {
            groupStarted = true
            await model.setBook(book, groupIDs: [4])
        }
        while !groupStarted { await Task.yield() }
        #expect(model.books.first?.group == 4)
        await repository.finishSave()
        await progress.value
        await group.value

        #expect(model.books.first?.durChapterPos == 42)
        #expect(model.books.first?.group == 4)
        #expect(try await repository.load() == model.books)
    }

    @Test func failedSaveRestoresLastPersistedShelf() async throws {
        let (book, _) = fixture()
        let repository = FailingBookRepository(books: [book])
        let model = BookLibraryModel(repository: repository)
        await model.load()
        await model.setBook(book, groupIDs: [4])
        #expect(model.books == [book])
        #expect(model.errorMessage != nil)
        #expect(try await repository.load() == [book])
    }

    @Test func failedRemovalKeepsStoredDirectory() async throws {
        let (book, chapters) = fixture()
        let directories = InMemoryBookChapterRepository(values: [book.bookUrl: chapters])
        let model = BookLibraryModel(repository: FailingBookRepository(books: [book]), chapterRepository: directories)
        await model.load()

        await model.remove(bookURL: book.bookUrl)

        #expect(model.books == [book])
        #expect(await directories.load(bookURL: book.bookUrl) == chapters)
    }

    @Test func failedReplacementWithExistingBookKeepsOriginalDirectory() async throws {
        let (book, chapters) = fixture()
        let replacement = Book(bookUrl: "https://other.test/book", name: book.name, origin: "other")
        let directories = InMemoryBookChapterRepository(values: [book.bookUrl: chapters])
        let model = BookLibraryModel(repository: FailingBookRepository(books: [book, replacement]), chapterRepository: directories)
        await model.load()

        let succeeded = await model.replace(oldBookURL: book.bookUrl, with: replacement)

        #expect(!succeeded)
        #expect(model.books == [book, replacement])
        #expect(await directories.load(bookURL: book.bookUrl) == chapters)
    }

    @Test func failedAddPreservesPendingReadingProgressForRetry() async throws {
        let book = Book(bookUrl: "pending://\(UUID().uuidString)", name: "未入架的书")
        let chapter = BookChapter(url: "chapter", title: "第二章", bookUrl: book.bookUrl, index: 1)
        let repository = FailOnceBookRepository()
        let defaultsName = "BookLibraryRegressionTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let model = BookLibraryModel(repository: repository, progressDefaults: defaults)
        await model.load()
        await model.updateProgress(for: book, chapter: chapter, position: 42)

        await model.addOrUpdate(book)
        #expect(model.books.isEmpty)
        // A fresh model simulates relaunching after the failed save.
        let retried = BookLibraryModel(repository: repository, progressDefaults: defaults)
        await retried.load()
        await retried.addOrUpdate(book)

        #expect(retried.books.first?.durChapterIndex == 1)
        #expect(retried.books.first?.durChapterPos == 42)
        await retried.remove(bookURL: book.bookUrl)
    }

    @Test func failedGroupSaveRestoresVisibleGroups() async {
        let groups = [BookGroup(groupId: BookGroup.idAll, groupName: "全部")]
        let model = BookLibraryModel(repository: InMemoryBookRepository(), groupRepository: FailingGroupRepository(groups: groups))
        await model.load()

        await model.createGroup(name: "没有保存成功")

        #expect(model.groups == groups)
        #expect(model.errorMessage != nil)
    }

    @Test func groupAllocationUsesAvailablePositiveBitsAndReportsExhaustion() async {
        let highest = BookGroup(groupId: Int64(1) << 62, groupName: "最高位")
        let model = BookLibraryModel(repository: InMemoryBookRepository(), groupRepository: InMemoryBookGroupRepository(groups: [highest]))
        await model.load()
        await model.createGroup(name: "新分组")
        #expect(model.groups.last?.groupId == 1)

        let full = (0..<63).map { BookGroup(groupId: Int64(1) << $0, groupName: "分组\($0)") }
        let fullModel = BookLibraryModel(repository: InMemoryBookRepository(), groupRepository: InMemoryBookGroupRepository(groups: full))
        await fullModel.load()
        await fullModel.createGroup(name: "超出上限")
        #expect(fullModel.groups == full)
        #expect(fullModel.errorMessage != nil)
    }

    @Test func failedGroupDeletionKeepsMembershipsAndDefinition() async throws {
        var book = fixture().0
        book.group = 4
        let group = BookGroup(groupId: 4, groupName: "保留的分组")
        let model = BookLibraryModel(repository: InMemoryBookRepository(books: [book]),
                                     groupRepository: FailingGroupRepository(groups: [group]))
        await model.load()
        await model.deleteGroup(group)
        #expect(model.books == [book])
        #expect(model.groups == [group])

        let groups = InMemoryBookGroupRepository(groups: [group])
        let failedShelf = BookLibraryModel(repository: FailingBookRepository(books: [book]), groupRepository: groups)
        await failedShelf.load()
        await failedShelf.deleteGroup(group)
        #expect(failedShelf.books == [book])
        #expect(failedShelf.groups == [group])
        #expect(await groups.load() == [group])
        #expect(failedShelf.errorMessage != nil)
    }

    @Test func overlappingGroupChangesPersistLatestOrder() async throws {
        let group = BookGroup(groupId: 1, groupName: "原分组")
        let repository = SuspendedGroupRepository(groups: [group])
        let model = BookLibraryModel(repository: InMemoryBookRepository(), groupRepository: repository)
        await model.load()
        let rename = Task { await model.renameGroup(group, name: "新名称") }
        await repository.waitForSave()
        let visibility = Task { await model.setGroupVisible(group, visible: false) }
        while model.groups.first?.show != false { await Task.yield() }
        await repository.finishSave()
        await rename.value
        await visibility.value

        #expect(model.groups.first?.groupName == "新名称")
        #expect(model.groups.first?.show == false)
        #expect(await repository.load() == model.groups)
    }

    @Test func bookshelfReadViewModelBackfillsZeroTotalChaptersAndPropagatesOnProgressUpdate() async throws {
        var book = Book(bookUrl: "https://zero-total.test/book", name: "未统计章节数", origin: "source")
        book.totalChapterNum = 0
        let chapters = (0..<5).map { BookChapter(url: "c\($0)", title: "第\($0 + 1)章", bookUrl: book.bookUrl, index: $0) }
        let restored = try #require(BookshelfReadViewModel.restoredBook(book, chapters: chapters))
        #expect(restored.totalChapterNum == 5)
        #expect(restored.latestChapterTitle == "第5章")

        let model = BookLibraryModel(repository: InMemoryBookRepository(books: [book]))
        await model.load()
        await model.updateProgress(for: restored, chapter: chapters[0], position: 10)
        #expect(model.books.first?.totalChapterNum == 5)
    }

    @Test func duplicateNameAndAuthorSQLiteErrorTranslatesToFriendlyMessage() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let database = try LegadoDatabase(url: root.appendingPathComponent("test.sqlite3"))
        let model = BookLibraryModel(
            repository: SQLiteBookRepository(database: database),
            chapterRepository: SQLiteBookChapterRepository(database: database)
        )
        await model.load()

        var first = Book(bookUrl: "https://a.test/book/1", name: "同名书", author: "同作者", origin: "https://a.test")
        first.originName = "源A"
        var second = Book(bookUrl: "https://b.test/book/1", name: "同名书", author: "同作者", origin: "https://b.test")
        second.originName = "源B"

        #expect(await model.addOrUpdate(first))
        #expect(await model.addOrUpdate(second) == false)
        #expect(model.errorMessage?.contains("换源") == true)
        #expect(model.errorMessage?.contains("UNIQUE constraint") == false)
        #expect(model.books == [first])
    }
}

private actor UpdateContentRecorder: ChapterContentLoading {
    private(set) var downloads: [String] = []
    func loadContent(book: Book, chapter: BookChapter, source: BookSource,
                     nextChapterURL: String?, maxPages: Int) async -> ChapterContentReport {
        downloads.append(chapter.url)
        return .init(content: "缓存：\(chapter.title)")
    }
}

private actor RecordingShelfChapterLoader: ChapterListLoading {
    private(set) var requestedURLs: [String] = []
    func loadChapters(book: Book, source: BookSource, maxPages: Int) async -> ChapterListReport {
        requestedURLs.append(book.bookUrl)
        return .init(chapters: (0..<3).map { BookChapter(url: "\(book.bookUrl)/\($0)", title: "第\($0)章", bookUrl: book.bookUrl, index: $0) })
    }
}

private actor ControlledShelfLoader: ChapterListLoading {
    private(set) var requests: [String] = []
    private(set) var peak = 0
    private(set) var peakBySource: [String: Int] = [:]
    private var running: [String: Int] = [:]
    private var waiting: [String: CheckedContinuation<Void, Never>] = [:]
    private var released = false

    func loadChapters(book: Book, source: BookSource, maxPages: Int) async -> ChapterListReport {
        requests.append(book.id)
        running[source.id, default: 0] += 1
        peakBySource[source.id] = max(peakBySource[source.id] ?? 0, running[source.id] ?? 0)
        peak = max(peak, running.values.reduce(0, +))
        if !released { await withCheckedContinuation { waiting[book.id] = $0 } }
        running[source.id, default: 0] -= 1
        return .init(chapters: [.init(url: book.id + "/1", title: "首章", bookUrl: book.id, index: 0)])
    }

    func waitForRequests(_ count: Int) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while requests.count < count, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(2)) }
        #expect(requests.count >= count)
    }

    func resume(_ id: String) { waiting.removeValue(forKey: id)?.resume() }

    func resumeAll() {
        released = true
        for continuation in waiting.values { continuation.resume() }
        waiting.removeAll()
    }
}

private actor SuspendedFailOnceBookRepository: BookRepository {
    private var books: [Book]
    private var started = false
    private var pending: CheckedContinuation<Void, Never>?
    init(books: [Book]) { self.books = books }
    func load() -> [Book] { books }
    func save(_ books: [Book]) async throws {
        if !started {
            started = true
            await withCheckedContinuation { pending = $0 }
            throw CocoaError(.fileWriteOutOfSpace)
        }
        self.books = books
    }
    func waitForSave() async { while !started { await Task.yield() } }
    func finishSave() { pending?.resume(); pending = nil }
}

private actor FailingSourceSwitchRestoreRepository: BookChapterRepository {
    private var chapters: [BookChapter]
    private var saves = 0
    init(chapters: [BookChapter]) { self.chapters = chapters }
    func load(bookURL: String) -> [BookChapter] { chapters }
    func save(_ chapters: [BookChapter], bookURL: String) throws {
        saves += 1
        if saves > 1 { throw CocoaError(.fileWriteNoPermission) }
        self.chapters = chapters
    }
    func remove(bookURL: String) { chapters = [] }
}

private actor DelayedReloadBookRepository: BookRepository {
    private var books: [Book]
    private var loads = 0
    private var pending: CheckedContinuation<Void, Never>?
    init(books: [Book]) { self.books = books }
    func load() async -> [Book] {
        loads += 1
        let snapshot = books
        if loads == 2 { await withCheckedContinuation { pending = $0 } }
        return snapshot
    }
    func save(_ books: [Book]) { self.books = books }
    func waitForReload() async { while pending == nil { await Task.yield() } }
    func finishReload() { pending?.resume(); pending = nil }
}

private actor DelayedReloadGroupRepository: BookGroupRepository {
    private var groups: [BookGroup]
    private var loads = 0
    private var pending: CheckedContinuation<Void, Never>?
    init(groups: [BookGroup]) { self.groups = groups }
    func load() async -> [BookGroup] {
        loads += 1
        let snapshot = groups
        if loads == 2 { await withCheckedContinuation { pending = $0 } }
        return snapshot
    }
    func save(_ groups: [BookGroup]) { self.groups = groups }
    func waitForReload() async { while pending == nil { await Task.yield() } }
    func finishReload() { pending?.resume(); pending = nil }
}

private actor DelayedChapterLoader: ChapterListLoading {
    let chapters: [BookChapter]
    private(set) var requests = 0
    private var continuation: CheckedContinuation<Void, Never>?
    init(chapters: [BookChapter]) { self.chapters = chapters }
    func loadChapters(book: Book, source: BookSource, maxPages: Int) async -> ChapterListReport {
        requests += 1
        await withCheckedContinuation { continuation = $0 }
        return .init(chapters: chapters)
    }
    func waitForRequest() async { while requests == 0 { await Task.yield() } }
    func finish() { continuation?.resume(); continuation = nil }
}

private actor SuspendedBookRepository: BookRepository {
    private var books: [Book]
    private var started = false
    private var continuation: CheckedContinuation<Void, Never>?
    init(books: [Book]) { self.books = books }
    func load() -> [Book] { books }
    func save(_ books: [Book]) async {
        if !started {
            started = true
            await withCheckedContinuation { continuation = $0 }
        }
        self.books = books
    }
    func waitForSave() async { while !started { await Task.yield() } }
    func finishSave() { continuation?.resume(); continuation = nil }
}

private actor FailingBookRepository: BookRepository {
    let books: [Book]
    init(books: [Book]) { self.books = books }
    func load() -> [Book] { books }
    func save(_ books: [Book]) throws { throw CocoaError(.fileWriteOutOfSpace) }
}

private actor FailOnceBookRepository: BookRepository {
    private var books: [Book] = []
    private var shouldFail = true
    func load() -> [Book] { books }
    func save(_ books: [Book]) throws {
        if shouldFail { shouldFail = false; throw CocoaError(.fileWriteOutOfSpace) }
        self.books = books
    }
}

private actor FailingGroupRepository: BookGroupRepository {
    let groups: [BookGroup]
    init(groups: [BookGroup]) { self.groups = groups }
    func load() -> [BookGroup] { groups }
    func save(_ groups: [BookGroup]) throws { throw CocoaError(.fileWriteOutOfSpace) }
}

private actor SuspendedGroupRepository: BookGroupRepository {
    private var groups: [BookGroup]
    private var started = false
    private var pending: CheckedContinuation<Void, Never>?
    init(groups: [BookGroup]) { self.groups = groups }
    func load() -> [BookGroup] { groups }
    func save(_ groups: [BookGroup]) async {
        if !started {
            started = true
            await withCheckedContinuation { pending = $0 }
        }
        self.groups = groups
    }
    func waitForSave() async { while !started { await Task.yield() } }
    func finishSave() { pending?.resume(); pending = nil }
}
