import XCTest

@MainActor
final class RuleEditorUITests: XCTestCase {
    func testOnlineSourceImportAndSearchPaginationReachReader() throws {
        let app = try openSearchFixtureBook(pageAnimation: "0")
        let reader = app.textViews["reader.text"]
        XCTAssertTrue(reader.waitForExistence(timeout: 15))
        XCTAssertTrue((reader.value as? String ?? "").contains("这是搜索分页回归的合成正文"))
        attach(app, name: "Online import, second search page, and chapter reading")
        checkChapterComments(in: app, reader: reader)
    }

    func testAutomaticBackupStoragePicker() {
        let app = XCUIApplication()
        app.launchArguments = ["-uiDemo", "-uiDemoTab", "settings", "-uiDemoOtherSettings"]
        app.launch()
        let entry = app.buttons["自动备份"]
        XCTAssertTrue(entry.waitForExistence(timeout: 10))
        entry.tap()
        let location = app.buttons["backup.location"]
        XCTAssertTrue(location.waitForExistence(timeout: 5))
        XCTAssertFalse(app.textFields["账号"].exists)
        let automatic = app.switches["开启自动备份"]
        let includeFiles = app.switches["包含本地 TXT 和 EPUB"]
        XCTAssertTrue(automatic.exists && includeFiles.exists)
        let initial = includeFiles.value as? String
        includeFiles.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        let changed = includeFiles.value as? String
        XCTAssertNotEqual(initial, changed)
        attach(app, name: "Shared backup policy")
        location.tap()
        XCTAssertTrue(app.buttons["iCloud Drive"].waitForExistence(timeout: 5))
        let original = app.buttons["WebDAV"].isSelected ? "WebDAV" : "iCloud Drive"
        app.buttons["iCloud Drive"].tap()
        let choose = app.buttons["选择 iCloud Drive 文件夹"]
        XCTAssertTrue(choose.waitForExistence(timeout: 5) || app.buttons["更换文件夹"].exists || app.staticTexts["iCloud Drive / Legado"].exists)
        XCTAssertFalse(automatic.exists)
        attach(app, name: "Storage location")
        app.navigationBars["存储位置"].buttons.firstMatch.tap()
        XCTAssertTrue(location.waitForExistence(timeout: 5))
        XCTAssertEqual(includeFiles.value as? String, changed)
        XCTAssertTrue(app.switches["同步单本阅读进度"].exists)
        location.tap()
        app.buttons["WebDAV"].tap()
        XCTAssertTrue(app.textFields["账号"].waitForExistence(timeout: 3))
        XCTAssertFalse(choose.exists)
        app.buttons[original].tap()
        app.navigationBars["存储位置"].buttons.firstMatch.tap()
        XCTAssertTrue(includeFiles.waitForExistence(timeout: 5))
        XCTAssertEqual(includeFiles.value as? String, changed)
        includeFiles.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertEqual(includeFiles.value as? String, initial)
    }

    func testCloudReadingUsesAndroidTitleThenSavesLocalReread() throws {
        guard let fixture = ProcessInfo.processInfo.environment["LEGADO_SEARCH_FLOW_FIXTURE_URL"],
              let url = URL(string: fixture), url.host == "127.0.0.1" else { throw XCTSkip("需要本地搜索回归服务") }
        let setup = XCUIApplication()
        setup.launchArguments = ["-uiDemo", "-uiDemoTab", "settings", "-uiDemoOtherSettings"]
        setup.launch()
        setup.buttons["自动备份"].tap()
        setup.buttons["backup.location"].tap()
        if !setup.buttons["WebDAV"].isSelected { throw XCTSkip("当前模拟器正在使用其他存储位置") }
        let address = setup.textFields.matching(NSPredicate(format: "placeholderValue BEGINSWITH %@", "服务器地址")).firstMatch
        XCTAssertTrue(address.waitForExistence(timeout: 10))
        let endpoint = url.deletingLastPathComponent().appendingPathComponent("dav").absoluteString
        if let value = address.value as? String, value != address.placeholderValue, !value.isEmpty, value != endpoint {
            throw XCTSkip("当前模拟器已连接其他 WebDAV 账号")
        }
        if address.value as? String != endpoint { address.tap(); address.typeText(endpoint + "\n") }
        let user = setup.textFields["账号"]
        if user.value as? String != "fixture" { user.tap(); user.typeText("fixture\n") }
        let password = setup.secureTextFields.firstMatch
        if password.value as? String == password.placeholderValue || (password.value as? String ?? "").isEmpty {
            password.tap(); password.typeText("fixture\n")
        }
        setup.navigationBars["存储位置"].buttons.firstMatch.tap()
        setup.navigationBars["自动备份"].buttons.element(boundBy: 0).tap()
        XCTAssertTrue(setup.navigationBars["其他设置"].waitForExistence(timeout: 5))
        setup.terminate()

        let app = try openSearchFixtureBook(pageAnimation: "0", addToShelf: true, extraArguments: ["-webdavReadingProgress", "YES"])
        let body = app.textViews["reader.text"]
        let banner = app.buttons["查看云端阅读位置"]
        XCTAssertTrue(banner.waitForExistence(timeout: 15))
        banner.tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "渡口")).firstMatch.exists)
        app.buttons["从云端位置继续"].tap()
        let arrived = NSPredicate { _, _ in (body.value as? String ?? "").contains("船家在渡口拾到了那枚铜钱") }
        wait(for: [expectation(for: arrived, evaluatedWith: nil)], timeout: 10)
        func showMenu() {
            if !app.buttons["更多"].isHittable { body.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.5)).tap() }
        }
        showMenu()
        let previous = app.buttons["上一章"]
        XCTAssertTrue(previous.waitForExistence(timeout: 5))
        XCTAssertTrue(previous.isEnabled, app.debugDescription)
        previous.tap()
        let reread = NSPredicate { _, _ in (body.value as? String ?? "").contains("这是搜索分页回归的合成正文") }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: reread, object: nil)], timeout: 10),
                       .completed, app.debugDescription)
        showMenu()
        app.buttons["更多"].tap()
        app.buttons["跨设备续读"].tap()
        XCTAssertTrue(app.staticTexts["已保存本机进度"].waitForExistence(timeout: 10))
    }

    func testChapterPreviewCanBeCancelledBeforeConfirmingSourceSwitch() throws {
        let app = try openSearchFixtureBook(pageAnimation: "0", addToShelf: true)
        let body = app.textViews["reader.text"]
        let change = app.buttons["reader.changeSource"]
        func openCandidate() {
            if !change.isHittable {
                body.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            }
            XCTAssertTrue(change.waitForExistence(timeout: 10))
            change.tap()
            let candidate = app.buttons.matching(NSPredicate(
                format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "sourceSwitch.candidate.", "搜索延迟回归源"
            )).firstMatch
            XCTAssertTrue(candidate.waitForExistence(timeout: 20))
            candidate.tap()
            let excerpt = app.staticTexts["sourceSwitch.excerpt"]
            XCTAssertTrue(excerpt.waitForExistence(timeout: 15))
            XCTAssertTrue(excerpt.label.contains("候选版本"))
        }
        XCTAssertTrue(body.waitForExistence(timeout: 15))
        openCandidate()
        app.buttons["取消"].tap()
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        XCTAssertFalse((body.value as? String ?? "").contains("候选版本"))
        openCandidate()
        app.buttons["sourceSwitch.confirm"].tap()
        let changed = NSPredicate { _, _ in (body.value as? String)?.contains("候选版本") == true }
        wait(for: [expectation(for: changed, evaluatedWith: nil)], timeout: 15)
    }

    func testContinuousReaderOpensCommentsForTappedChapter() throws {
        let app = try openSearchFixtureBook(pageAnimation: "3")
        XCTAssertTrue(app.collectionViews["reader.continuous"].waitForExistence(timeout: 15))
        let comments = app.buttons.matching(identifier: "reader.chapterEndComments")
        let first = comments.matching(NSPredicate(format: "value == %@", "分页回归第一章")).firstMatch
        let second = comments.matching(NSPredicate(format: "value == %@", "渡口")).firstMatch
        XCTAssertTrue(second.waitForExistence(timeout: 15))
        XCTAssertTrue(first.isHittable && second.isHittable)
        second.tap()
        let retry = app.buttons["reader.comments.retry"]
        XCTAssertTrue(retry.waitForExistence(timeout: 10))
        retry.tap()
        XCTAssertTrue(app.staticTexts["船家的动作正好呼应了第一章。"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["开头埋下的伏笔是那枚铜钱。"].exists)
        app.buttons["reader.comments.close"].tap()
        first.tap()
        XCTAssertTrue(app.staticTexts["开头埋下的伏笔是那枚铜钱。"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["船家的动作正好呼应了第一章。"].exists)
    }

    func testCachedOnlineBookResumesFromBookshelf() throws {
        let app = try openSearchFixtureBook(pageAnimation: "0", addToShelf: true)
        let body = app.textViews["reader.text"]
        XCTAssertTrue(body.waitForExistence(timeout: 15))
        body.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        app.buttons["下一章"].tap()
        let secondChapter = NSPredicate { _, _ in
            body.exists && (body.value as? String)?.contains("船家在渡口拾到了那枚铜钱。") == true
        }
        wait(for: [expectation(for: secondChapter, evaluatedWith: nil)], timeout: 15)
        body.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        app.buttons["返回"].tap()
        XCTAssertTrue(app.navigationBars["书籍详情"].waitForExistence(timeout: 10))

        app.terminate()
        app.launchArguments = ["-defaultHomePage", "bookshelf", "-pageAnim", "0"]
        app.launch()
        let resume = app.buttons["bookshelf.continue"]
        XCTAssertTrue(resume.waitForExistence(timeout: 15))
        resume.tap()
        wait(for: [expectation(for: secondChapter, evaluatedWith: nil)], timeout: 10)
    }

    private func openSearchFixtureBook(pageAnimation: String, addToShelf: Bool = false, extraArguments: [String] = []) throws -> XCUIApplication {
        guard let fixture = ProcessInfo.processInfo.environment["LEGADO_SEARCH_FLOW_FIXTURE_URL"] else {
            throw XCTSkip("Use LegadoSearchFlowUITests with scripts/fixtures/search-flow-server.py")
        }
        continueAfterFailure = false
        var deepLink = URLComponents(string: "legado://import/importonline")!
        deepLink.queryItems = [URLQueryItem(name: "src", value: fixture)]
        let app = XCUIApplication()
        app.launchArguments = ["-uiDemoTab", "search", "-uiLegacyCompatibility",
                               "-themeMode", "1", "-precisionSearch", "0", "-pageAnim", pageAnimation,
                               "-uiAutomationImportURL", deepLink.string!] + extraArguments
        app.launch()
        XCTAssertTrue(app.navigationBars["书源导入预检"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts["搜索分页回归源"].exists)
        // Re-running uses the same isolated simulator; unchanged existing
        // sources are deliberately unselected by the real import review.
        app.navigationBars["书源导入预检"].buttons["选择"].tap()
        app.buttons["全选"].tap()
        let importButton = app.navigationBars["书源导入预检"].buttons["导入"]
        XCTAssertTrue(importButton.isEnabled)
        importButton.tap()
        let imported = expectation(for: NSPredicate { _, _ in
            !app.navigationBars["书源导入预检"].exists
        }, evaluatedWith: nil)
        wait(for: [imported], timeout: 10)
        if app.alerts.firstMatch.waitForExistence(timeout: 3) { app.alerts.buttons.firstMatch.tap() }
        // Exercise both fixture sources without depending on the device's other subscriptions.
        app.buttons["search.options"].tap()
        app.buttons["分组或书源"].tap()
        let scopeBar = app.navigationBars["分组或书源"]
        XCTAssertTrue(scopeBar.waitForExistence(timeout: 10))
        let group = app.buttons["00 阅读回归"]
        for _ in 0..<30 {
            if group.exists && group.isHittable { break }
            app.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(group.exists && group.isHittable)
        group.tap()
        scopeBar.buttons["确定"].tap()
        let search = app.textFields["书名或作者"]
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        search.tap()
        // A fresh query prevents persisted search results masking pagination.
        search.typeText("迁移回归\(UUID().uuidString.prefix(6))\n")
        XCTAssertTrue(app.staticTexts["迁移回归第一页"].waitForExistence(timeout: 15))
        // The last row is already visible while the other source is pending.
        // Completion must recheck pagination without requiring it to reappear.
        let second = app.staticTexts["迁移回归第二页"].firstMatch
        XCTAssertTrue(second.waitForExistence(timeout: 20))
        second.tap()
        XCTAssertTrue(app.buttons["开始阅读"].waitForExistence(timeout: 15))
        if addToShelf {
            app.buttons["加入书架"].tap()
            XCTAssertTrue(app.buttons["已在书架"].waitForExistence(timeout: 10))
        }
        app.buttons["开始阅读"].tap()
        return app
    }

    private func checkChapterComments(in app: XCUIApplication, reader: XCUIElement) {
        let more = app.buttons["更多"]
        let next = app.buttons["下一章"]
        let close = app.buttons["reader.comments.close"]
        let endComments = app.buttons["reader.chapterEndComments"]
        let firstRows = app.staticTexts.matching(identifier: "开头埋下的伏笔是那枚铜钱。")
        let first = firstRows.firstMatch
        let firstNextPage = app.staticTexts["雨夜的细节让我记住了这个开头。"]
        let second = app.staticTexts["船家的动作正好呼应了第一章。"]
        let retry = app.buttons["reader.comments.retry"]
        let empty = app.descendants(matching: .any)["reader.comments.empty"]

        func showMenu() {
            if !next.isHittable {
                reader.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            }
            XCTAssertTrue(next.waitForExistence(timeout: 5))
        }
        func advance(to body: String) {
            showMenu()
            next.tap()
            let loaded = expectation(for: NSPredicate { _, _ in
                reader.exists && (reader.value as? String)?.contains(body) == true
            }, evaluatedWith: nil)
            wait(for: [loaded], timeout: 12)
        }

        showMenu()
        more.tap()
        app.buttons["reader.chapterComments"].tap()
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        XCTAssertFalse(second.exists)
        let moreComments = app.buttons["reader.comments.more"]
        moreComments.tap()
        let retryPage = app.buttons["reader.comments.retryMore"]
        XCTAssertTrue(retryPage.waitForExistence(timeout: 10))
        XCTAssertTrue(first.exists)
        XCTAssertFalse(firstNextPage.exists)
        retryPage.tap()
        XCTAssertTrue(firstNextPage.waitForExistence(timeout: 10))
        XCTAssertEqual(firstRows.count, 1)
        XCTAssertFalse(moreComments.exists)
        attach(app, name: "Read both pages of the first chapter's comments")
        close.tap()

        advance(to: "船家在渡口拾到了那枚铜钱。")
        XCTAssertTrue(endComments.waitForExistence(timeout: 5))
        endComments.tap()
        XCTAssertTrue(retry.waitForExistence(timeout: 10))
        XCTAssertFalse(empty.exists)
        XCTAssertFalse(first.exists)
        XCTAssertFalse(firstNextPage.exists)
        retry.tap()
        XCTAssertTrue(second.waitForExistence(timeout: 10))
        XCTAssertFalse(first.exists)
        attach(app, name: "Retry and read the second chapter's own comment")
        close.tap()

        advance(to: "旧渡口的太阳沉入了水中。")
        endComments.tap()
        XCTAssertTrue(empty.waitForExistence(timeout: 10))
        XCTAssertFalse(first.exists)
        XCTAssertFalse(second.exists)
        XCTAssertFalse(retry.exists)
        close.tap()
        XCTAssertTrue(reader.waitForExistence(timeout: 5))
    }

    func testBookshelfGroupSortingSettingsAndOrderEditorAreReachable() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-uiDemo", "-defaultHomePage", "bookshelf", "-themeMode", "1"]
        app.launch()
        let more = app.buttons["更多"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 20))
        more.tap()
        app.buttons["本分组设置"].tap()
        XCTAssertTrue(app.buttons["书名"].waitForExistence(timeout: 5))
        app.buttons["书名"].tap()
        more.tap()
        app.buttons["本分组设置"].tap()
        XCTAssertTrue(app.buttons["允许下拉更新"].exists)
        XCTAssertTrue(app.buttons["仅更新已读至最新章的书"].exists)
        app.buttons["调整书籍顺序"].tap()
        XCTAssertTrue(app.navigationBars["调整书籍顺序"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["拖动调整自定义顺序。书籍的自定义顺序在各分组间共用。"].exists)
        app.buttons["完成"].tap()
        XCTAssertTrue(more.waitForExistence(timeout: 5))
    }

    func testRSSSearchSubmissionPaginationAndFavorites() throws {
        guard let fixture = ProcessInfo.processInfo.environment["LEGADO_RSS_UI_FIXTURE_URL"] else {
            throw XCTSkip("Set LEGADO_RSS_UI_FIXTURE_URL to the local RSS fixture source URL")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-uiDemo", "-uiDemoTab", "rss", "-themeMode", "1"]
        app.launch()
        XCTAssertTrue(app.navigationBars["RSS"].waitForExistence(timeout: 20))
        // Replace an existing source in this launch, so a cached navigation
        // destination cannot silently keep using the previous content rules.
        for url in [fixture + "?legacy=1", fixture] {
            app.buttons["RSS操作"].tap()
            app.buttons["URL或粘贴JSON"].tap()
            let editor = app.textViews.firstMatch
            XCTAssertTrue(editor.waitForExistence(timeout: 5))
            editor.tap()
            editor.typeText(url)
            app.navigationBars["导入RSS源"].buttons["导入"].tap()
            let dismissed = expectation(for: NSPredicate { _, _ in !app.navigationBars["导入RSS源"].exists }, evaluatedWith: nil)
            wait(for: [dismissed], timeout: 10)
        }
        let source = app.staticTexts["RSS 全流程测试"]
        XCTAssertTrue(source.waitForExistence(timeout: 10))
        source.tap()
        XCTAssertTrue(app.staticTexts["首页文章"].waitForExistence(timeout: 10))
        let search = app.searchFields["源内搜索"]
        if !search.exists { app.swipeDown() }
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("needle\n")
        let result = app.staticTexts["搜索结果 needle 第1页"]
        XCTAssertTrue(result.waitForExistence(timeout: 10))
        let nextPage = app.buttons["加载下一页"]
        let ready = expectation(for: NSPredicate { _, _ in nextPage.exists && nextPage.isEnabled }, evaluatedWith: nil)
        wait(for: [ready], timeout: 10)
        nextPage.tap()
        XCTAssertTrue(app.staticTexts["搜索结果 needle 第2页"].waitForExistence(timeout: 10))
        result.tap()
        XCTAssertTrue(app.navigationBars["文章"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.webViews.staticTexts["第1次加载的订阅正文"].waitForExistence(timeout: 10))
        app.buttons["阅读操作"].tap()
        app.buttons["刷新"].tap()
        XCTAssertTrue(app.webViews.staticTexts["第2次加载的订阅正文"].waitForExistence(timeout: 10))
        if app.buttons["取消收藏"].exists { app.buttons["取消收藏"].tap() }
        XCTAssertTrue(app.buttons["收藏"].waitForExistence(timeout: 5))
        app.buttons["收藏"].tap()
        XCTAssertTrue(app.buttons["取消收藏"].waitForExistence(timeout: 5))
        app.navigationBars["文章"].buttons.element(boundBy: 0).tap()
        let cancelSearch = app.navigationBars["RSS 全流程测试"].buttons.matching(NSPredicate(
            format: "label IN %@", ["Cancel", "取消", "Close", "关闭"]
        )).firstMatch
        if cancelSearch.exists { cancelSearch.tap() }
        app.navigationBars["RSS 全流程测试"].buttons["RSS"].tap()
        XCTAssertTrue(app.navigationBars["RSS"].waitForExistence(timeout: 5))
        app.segmentedControls.buttons["收藏"].tap()
        XCTAssertTrue(result.waitForExistence(timeout: 5))
        attach(app, name: "RSS search article saved to favorites")
        app.terminate()
        app.launch()
        XCTAssertTrue(app.staticTexts["RSS 全流程测试"].waitForExistence(timeout: 10))
        app.segmentedControls.buttons["收藏"].tap()
        XCTAssertTrue(result.waitForExistence(timeout: 5))
    }

    func testBookshelfFilePickerImportsTXTAndEPUBAndDisablesJSON() throws {
        try exerciseLocalBookImport(fromFileManagement: false)
    }

    func testFileManagementFilePickerImportsTXTAndEPUBAndDisablesJSON() throws {
        try exerciseLocalBookImport(fromFileManagement: true)
    }

    func testTextReaderCanCollapseAndLocateNestedEPUBChapters() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-uiDemo", "-uiDemoTab", "settings", "-uiDemoFiles",
                               "-defaultEPUBReadingMode", "text", "-pageAnim", "0", "-bookshelfLayout", "grid3"]
        app.launch()
        let more = app.navigationBars["文件管理"].buttons["更多"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 15))
        more.tap()
        app.buttons["导入 TXT / EPUB"].firstMatch.tap()
        openImportFixtureFolder(in: app)
        let file = app.collectionViews["File View"].cells.matching(
            NSPredicate(format: "label BEGINSWITH %@", "EPUB-Book")
        ).firstMatch
        XCTAssertTrue(file.waitForExistence(timeout: 10))
        file.tap()
        app.buttons.matching(NSPredicate(format: "label IN %@", ["Open", "打开", "Import", "导入"])).firstMatch.tap()
        let book = app.buttons.matching(NSPredicate(
            format: "label BEGINSWITH %@ AND label CONTAINS %@", "EPUB-Book", "书架：EPUB 导入测试"
        )).firstMatch
        XCTAssertTrue(book.waitForExistence(timeout: 15))
        book.tap()

        let text = app.textViews["reader.text"]
        XCTAssertTrue(text.waitForExistence(timeout: 15))
        XCTAssertTrue((text.value as? String ?? "").contains("这是 EPUB 导入后的第一章正文"))
        func openContents() {
            text.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.4)).tap()
            app.buttons["目录"].tap()
            XCTAssertTrue(app.navigationBars["目录"].waitForExistence(timeout: 5))
        }
        let first = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "第一章 EPUB")).firstMatch
        let second = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "第二章 EPUB")).firstMatch
        openContents()
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        XCTAssertTrue(first.isHittable && first.isSelected)
        app.buttons["折叠正文篇"].tap()
        XCTAssertFalse(second.exists)
        app.buttons["折叠上卷"].tap()
        app.buttons["关闭"].tap()
        openContents()
        let expandVolume = app.buttons["展开上卷"]
        XCTAssertTrue(expandVolume.waitForExistence(timeout: 10))
        XCTAssertTrue(expandVolume.isHittable)
        expandVolume.tap()
        XCTAssertFalse(second.exists)
        app.buttons["展开正文篇"].tap()
        second.tap()
        let secondChapter = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value CONTAINS %@", "目录锚点跳转成功"), object: text
        )
        XCTAssertEqual(XCTWaiter.wait(for: [secondChapter], timeout: 10), .completed)

        openContents()
        XCTAssertTrue(second.waitForExistence(timeout: 10))
        XCTAssertTrue(second.isHittable && second.isSelected)
        app.buttons["折叠正文篇"].tap()
        app.buttons["折叠上卷"].tap()
        XCTAssertFalse(second.exists)
        app.buttons["定位当前章节"].tap()
        XCTAssertTrue(second.waitForExistence(timeout: 5))
        XCTAssertTrue(second.isHittable && second.isSelected)
    }

    private func exerciseLocalBookImport(fromFileManagement: Bool) throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-uiDemo", "-themeMode", "1", "-bookshelfLayout", "grid3", "-pageAnim", "0"]
        if fromFileManagement {
            app.launchArguments += ["-uiDemoTab", "settings", "-uiDemoFiles", "-defaultEPUBReadingMode", "original"]
        }
        app.launch()
        if !fromFileManagement {
            setEPUBMode("EPUB 原书排版", in: app)
            app.tabBars.buttons["书架"].tap()
        }
        let importTitle = fromFileManagement ? "导入 TXT / EPUB" : "本地书"
        let more = fromFileManagement
            ? app.navigationBars["文件管理"].buttons["更多"].firstMatch
            : app.buttons["更多"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 20))
        more.tap()
        app.buttons[importTitle].firstMatch.tap()
        let cancel = app.buttons.matching(NSPredicate(format: "label IN %@", ["Cancel", "取消"])).firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 10))
        cancel.tap()
        let closed = expectation(for: NSPredicate { _, _ in !cancel.exists }, evaluatedWith: nil)
        wait(for: [closed], timeout: 10)
        more.tap()
        app.buttons[importTitle].firstMatch.tap()
        XCTAssertTrue(cancel.waitForExistence(timeout: 10))

        let pickerFiles = app.collectionViews["File View"].cells
        let txt = pickerFiles.matching(NSPredicate(format: "label BEGINSWITH %@", "TXT-Book")).firstMatch
        openImportFixtureFolder(in: app)
        XCTAssertTrue(txt.waitForExistence(timeout: 10))
        let open = app.buttons.matching(NSPredicate(format: "label IN %@", ["Open", "打开", "Import", "导入"])).firstMatch
        for name in ["JSON-Source", "JSON-Uppercase"] {
            let json = pickerFiles.matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
            XCTAssertTrue(json.waitForExistence(timeout: 5))
            XCTAssertFalse(json.isEnabled)
            json.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            XCTAssertFalse(open.exists && open.isEnabled, "JSON must not be selectable as a local book")
        }
        let epub = pickerFiles.matching(NSPredicate(format: "label BEGINSWITH %@", "EPUB-Book")).firstMatch
        XCTAssertTrue(epub.waitForExistence(timeout: 5))
        XCTAssertTrue(epub.isEnabled)
        epub.tap()
        txt.tap()
        // Files exposes the last row to accessibility even when the floating
        // tab bar covers its icon. Bring it into view before selecting it.
        let uppercase = pickerFiles.matching(NSPredicate(format: "label BEGINSWITH %@", "TXT-Uppercase")).firstMatch
        XCTAssertTrue(uppercase.waitForExistence(timeout: 5))
        if !uppercase.isHittable || uppercase.frame.midY > app.frame.maxY - 100 {
            app.collectionViews["File View"].swipeUp()
        }
        XCTAssertTrue(uppercase.isEnabled && uppercase.isHittable)
        uppercase.tap()
        XCTAssertTrue(open.waitForExistence(timeout: 5))
        XCTAssertTrue(open.isEnabled)
        attach(app, name: "TXT selectable and JSON excluded")
        open.tap()

        if fromFileManagement {
            XCTAssertTrue(app.navigationBars["文件管理"].waitForExistence(timeout: 15))
            XCTAssertFalse(app.alerts["文件操作失败"].waitForExistence(timeout: 3), app.debugDescription)
            app.tabBars.buttons["书架"].tap()
        } else {
            XCTAssertTrue(app.navigationBars["导入本地书"].waitForExistence(timeout: 15))
            XCTAssertFalse(app.staticTexts["JSON-Source.json"].exists)
            XCTAssertFalse(app.staticTexts["JSON-Uppercase.JSON"].exists)
            XCTAssertTrue(app.staticTexts["TXT-Book.txt"].waitForExistence(timeout: 10), app.debugDescription)
            XCTAssertTrue(app.staticTexts["TXT-Uppercase.TXT"].waitForExistence(timeout: 10), app.debugDescription)
            app.buttons["导入"].tap()
        }
        // Repeated runs preserve managed files and correctly add a numeric suffix.
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "TXT-Book")).firstMatch.waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "TXT-Uppercase")).firstMatch.waitForExistence(timeout: 15))
        let epubBook = app.staticTexts["EPUB 导入测试"].firstMatch
        XCTAssertTrue(epubBook.waitForExistence(timeout: 15))
        attach(app, name: "Local TXT and EPUB books imported onto shelf")
        if !fromFileManagement {
            let txtBook = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "TXT-Book")).firstMatch
            txtBook.press(forDuration: 1)
            app.buttons["书籍信息"].tap()
            let operations = app.buttons["本地书操作"]
            XCTAssertTrue(operations.waitForExistence(timeout: 10))
            operations.tap()
            app.buttons["重新分章"].tap()
            XCTAssertTrue(app.navigationBars["重新分章"].waitForExistence(timeout: 5))
            app.buttons["localTocRule.none"].tap()
            app.buttons["重建目录"].tap()
            let completed = expectation(for: NSPredicate { _, _ in !app.navigationBars["重新分章"].exists }, evaluatedWith: nil)
            wait(for: [completed], timeout: 15)
            XCTAssertTrue(app.staticTexts["1 章"].waitForExistence(timeout: 10))
            attach(app, name: "TXT rebuilt on the same shelf entry")
            app.navigationBars.firstMatch.buttons.element(boundBy: 0).tap()
            XCTAssertTrue(epubBook.waitForExistence(timeout: 10))
        }
        epubBook.tap()
        let reader = app.webViews.firstMatch
        XCTAssertTrue(reader.waitForExistence(timeout: 20))
        XCTAssertTrue(reader.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "这是 EPUB 导入后的第一章正文")).firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(reader.images["测试插图"].waitForExistence(timeout: 10))
        attach(app, name: "EPUB original layout with inline illustration")
        app.buttons["目录"].tap()
        app.buttons["折叠正文篇"].tap()
        XCTAssertFalse(app.buttons["第二章 EPUB"].exists)
        app.buttons["折叠上卷"].tap()
        app.buttons["完成"].tap()
        app.buttons["目录"].tap()
        XCTAssertFalse(app.buttons["展开正文篇"].exists)
        app.buttons["展开上卷"].tap()
        XCTAssertFalse(app.buttons["第二章 EPUB"].exists)
        app.buttons["展开正文篇"].tap()
        app.buttons["第二章 EPUB"].firstMatch.tap()
        let secondChapter = reader.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "目录锚点跳转成功")).firstMatch
        XCTAssertTrue(secondChapter.waitForExistence(timeout: 10))
        attach(app, name: "EPUB original layout after TOC navigation")
        if !fromFileManagement {
            app.buttons["返回书架"].tap()
            setEPUBMode("文字阅读与朗读", in: app)
            app.tabBars.buttons["书架"].tap()
            epubBook.tap()
            let text = app.textViews["reader.text"]
            XCTAssertTrue(text.waitForExistence(timeout: 15))
            XCTAssertTrue((text.value as? String)?.contains("目录锚点跳转成功") == true)
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            app.buttons["更多"].tap()
            app.buttons["EPUB 原书排版"].tap()
            XCTAssertTrue(reader.waitForExistence(timeout: 15))
            app.buttons["EPUB 更多"].tap()
            app.buttons["文字阅读与朗读"].tap()
            XCTAssertTrue(text.waitForExistence(timeout: 15))
            XCTAssertTrue((text.value as? String)?.contains("目录锚点跳转成功") == true)
            app.terminate()
            app.launch()
            // A manual switch affects only the open book. Verify the saved preference after relaunch.
            setEPUBMode("EPUB 原书排版", in: app, expectedCurrent: "文字阅读与朗读")
        }
    }

    private func setEPUBMode(_ title: String, in app: XCUIApplication, expectedCurrent: String? = nil) {
        app.tabBars.buttons["我的"].tap()
        app.buttons["profile.textformat.size"].tap()
        let picker = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "默认 EPUB 阅读模式")).firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        if let expectedCurrent {
            XCTAssertTrue(picker.label.contains(expectedCurrent) || picker.value as? String == expectedCurrent)
        }
        picker.tap()
        app.buttons[title].firstMatch.tap()
        app.navigationBars["阅读设置"].buttons.element(boundBy: 0).tap()
    }

    func testEdgeVoiceSelectionFromProfile() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-edgeTtsVoice", "zh-CN-XiaoxiaoNeural"]
        app.launch()
        let profile = app.tabBars.buttons["我的"]
        XCTAssertTrue(profile.waitForExistence(timeout: 15))
        profile.tap()
        let settings = app.buttons["profile.waveform"]
        for _ in 0..<6 where !settings.isHittable { app.swipeUp() }
        settings.tap()

        let picker = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Edge 音色")).firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 10))
        picker.tap()
        XCTAssertTrue(app.navigationBars["Edge 音色"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["云扬（普通话男声）"].exists)
        let cantonese = app.buttons["晓曼（粤语女声）"]
        for _ in 0..<4 where !cantonese.isHittable { app.swipeUp() }
        XCTAssertTrue(cantonese.isHittable)
        cantonese.tap()
        XCTAssertTrue(app.navigationBars["在线朗读引擎"].waitForExistence(timeout: 5))
        XCTAssertTrue(picker.label.contains("晓曼"))
    }

    func testSpeechEngineToolbarImportsJSONAndPlainTextFiles() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-uiDemo", "-uiDemoTab", "settings"]
        app.launch()
        let settings = app.buttons["profile.waveform"]
        XCTAssertTrue(app.tabBars.buttons["我的"].waitForExistence(timeout: 15))
        for _ in 0..<6 where !settings.isHittable { app.swipeUp() }
        settings.tap()

        let more = app.navigationBars["在线朗读引擎"].buttons["更多"]
        for ext in ["json", "txt"] {
            XCTAssertTrue(more.waitForExistence(timeout: 10))
            more.tap()
            app.buttons["导入"].firstMatch.tap()
            openImportFixtureFolder(in: app)
            let file = app.collectionViews["File View"].cells.matching(
                NSPredicate(format: "label BEGINSWITH %@", "TTS-\(ext)")
            ).firstMatch
            XCTAssertTrue(file.waitForExistence(timeout: 10))
            XCTAssertTrue(file.isEnabled)
            file.tap()
            let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "文件导入语音（\(ext)）")).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 10), app.debugDescription)
        }
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "文件导入语音（json）")).firstMatch.exists)
        let imported = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "文件导入语音（txt）")).firstMatch
        imported.swipeLeft()
        app.buttons.matching(NSPredicate(format: "label IN %@", ["删除", "Delete"])).firstMatch.tap()
    }

    func testJSONFilePickerOffersOpenAndImportsSelectedFiles() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-uiDemo", "-uiDemoTab", "sources"]
        app.launch()
        XCTAssertTrue(app.navigationBars["书源"].waitForExistence(timeout: 20))
        app.buttons["更多"].firstMatch.tap()
        app.buttons["从文件导入"].tap()
        let cancel = app.buttons.matching(NSPredicate(format: "label IN %@", ["Cancel", "取消"])).firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 10))
        cancel.tap()
        let pickerClosed = expectation(for: NSPredicate { _, _ in
            !cancel.exists && app.navigationBars["书源"].buttons["更多"].isHittable
        }, evaluatedWith: nil)
        wait(for: [pickerClosed], timeout: 10)
        app.buttons["更多"].firstMatch.tap()
        app.buttons["从文件导入"].tap()
        XCTAssertTrue(cancel.waitForExistence(timeout: 10))

        let json = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "JSON-Source")).firstMatch
        let fixtures = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "书源导入测试")).firstMatch
        if !json.waitForExistence(timeout: 3) {
            if !fixtures.exists {
                let browse = app.buttons.matching(NSPredicate(format: "label IN %@", ["Browse", "浏览", "Locations", "位置"])).firstMatch
                if browse.exists { browse.tap() }
                if !fixtures.waitForExistence(timeout: 2) {
                    let local = app.descendants(matching: .any).matching(NSPredicate(
                        format: "label CONTAINS %@ OR label CONTAINS %@ OR label == %@", "我的 iPhone", "我的iPhone", "On My iPhone"
                    )).firstMatch
                    if !local.waitForExistence(timeout: 5) { print("[SourceFilePicker] \(app.debugDescription)") }
                    XCTAssertTrue(local.exists)
                    local.tap()
                }
            }
            XCTAssertTrue(fixtures.waitForExistence(timeout: 10), "Run sh scripts/prepare-source-import-fixture.sh <simulator-UUID> before this test")
            fixtures.tap()
        }
        XCTAssertTrue(json.waitForExistence(timeout: 10))
        json.tap()
        let uppercase = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "JSON-Uppercase")).firstMatch
        XCTAssertTrue(uppercase.waitForExistence(timeout: 5))
        uppercase.tap()
        let open = app.buttons.matching(NSPredicate(format: "label IN %@", ["Open", "打开", "Import", "导入"])).firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: 5))
        XCTAssertTrue(open.isEnabled)
        attach(app, name: "JSON files selected with Open available")
        open.tap()

        let reviewAppeared = app.navigationBars["书源导入预检"].waitForExistence(timeout: 15)
        if !reviewAppeared {
            print("[SourceFilePickerAfterOpen] \(app.debugDescription)")
            attach(app, name: "File picker after Open")
        }
        XCTAssertTrue(reviewAppeared)
        XCTAssertTrue(app.buttons["导入"].isEnabled)
        attach(app, name: "JSON import review after file picker dismissal")
        app.buttons["导入"].tap()
        if app.alerts.firstMatch.waitForExistence(timeout: 5) { app.alerts.buttons["好"].tap() }
        XCTAssertTrue(app.staticTexts["文件导入 JSON 测试"].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(app.staticTexts["文件导入大写扩展名测试"].exists)
    }

    func testSourceFormJSONSwitchKeepsHighlightedTextAndSaves() throws {
        try exerciseSourceEditor(usesLegacyUI: false)
    }

    func testLegacySourceFormJSONSwitchKeepsHighlightedTextAndSaves() throws {
        try exerciseSourceEditor(usesLegacyUI: true)
    }

    private func exerciseSourceEditor(usesLegacyUI: Bool) throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-uiDemo", "-uiDemoTab", "sources"]
        if usesLegacyUI { app.launchArguments.append("-uiLegacyCompatibility") }
        app.launch()
        XCTAssertTrue(app.navigationBars["书源"].waitForExistence(timeout: 20))
        app.buttons["更多"].firstMatch.tap()
        app.buttons["新建书源"].tap()
        XCTAssertTrue(app.navigationBars["新建书源"].waitForExistence(timeout: 10))
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "书源名称")).firstMatch.tap()
        let editor = app.textViews["syntaxCodeEditor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        editor.tap(); editor.typeText("UI Source")
        attach(app, name: "Typed source name")
        XCTAssertEqual(editor.value as? String, "UI Source")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "书源地址")).firstMatch.tap()
        editor.tap(); editor.typeText("https://ui-editor.test")
        XCTAssertEqual(editor.value as? String, "https://ui-editor.test")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.segmentedControls.buttons["JSON"].tap()
        attach(app, name: "Source JSON editor")
        let json = editor.value as? String ?? ""
        XCTAssertTrue(json.contains("UI Source"), "Actual JSON: \(json)")
        XCTAssertTrue(json.contains("https://ui-editor.test"), "Actual JSON: \(json)")
        app.segmentedControls.buttons["字段编辑"].tap()
        app.buttons["保存"].tap()
        if app.alerts.firstMatch.waitForExistence(timeout: 5) { app.alerts.buttons["好"].tap() }
        XCTAssertTrue(app.staticTexts["UI Source"].waitForExistence(timeout: 10))
    }

    func testPurificationDraftRunsThroughReaderPipeline() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-uiDemo", "-uiDemoTab", "settings", "-uiDemoRules"]
        app.launch()
        XCTAssertTrue(app.buttons["新建规则"].waitForExistence(timeout: 20))
        app.buttons["新建规则"].tap()
        app.textFields["名称"].tap(); app.textFields["名称"].typeText("UI Rule")
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "匹配内容")).firstMatch.tap()
        let editor = app.textViews["syntaxCodeEditor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        editor.tap(); editor.typeText(".")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.segmentedControls.buttons["测试规则"].tap()
        app.buttons["运行当前草稿"].tap()
        XCTAssertTrue(app.staticTexts["规则已生效"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["（正文为空）"].exists)
        attach(app, name: "Purification test result")
        app.buttons["保存"].tap()
        XCTAssertTrue(app.navigationBars["净化规则"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["UI Rule"].exists)
    }

    func testLegacySearchSubmitsAndFiltersSources() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-uiDemo", "-uiDemoTab", "search", "-uiLegacyCompatibility"]
        app.launch()
        let search = app.textFields["书名或作者"]
        XCTAssertTrue(search.waitForExistence(timeout: 20))
        app.buttons["搜索选项"].tap()
        app.buttons["分组或书源"].tap()
        XCTAssertTrue(app.navigationBars["分组或书源"].waitForExistence(timeout: 10))
        app.segmentedControls.buttons["书源"].tap()
        let filter = app.textFields["筛选书源"]
        XCTAssertTrue(filter.waitForExistence(timeout: 5))
        filter.tap()
        filter.typeText("no-match")
        XCTAssertFalse(app.staticTexts["经典文学馆"].exists)
        app.navigationBars["分组或书源"].buttons["取消"].tap()
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("legacy-probe\n")
        XCTAssertTrue(app.buttons["修改关键词"].waitForExistence(timeout: 30))
        app.buttons["修改关键词"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        attach(app, name: "Legacy search after keyboard submission")
    }

    func testLegacyAboutCanPresentSystemShareSheet() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-uiDemo", "-uiDemoTab", "settings", "-uiDemoAbout", "-uiLegacyCompatibility"]
        app.launch()
        let share = app.buttons["分享版本信息"]
        XCTAssertTrue(share.waitForExistence(timeout: 20))
        share.tap()
        let copy = app.descendants(matching: .any).matching(NSPredicate(format: "label IN %@", ["Copy", "拷贝", "复制"])).firstMatch
        let appeared = copy.waitForExistence(timeout: 10)
        if !appeared { print("[Share sheet hierarchy] \(app.debugDescription)") }
        XCTAssertTrue(appeared)
        attach(app, name: "Legacy system share sheet")
    }

    func testLegacyRuleMenuCanExportThroughSystemShareSheet() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-uiDemo", "-uiDemoTab", "settings", "-uiDemoRules", "-uiLegacyCompatibility"]
        app.launch()
        XCTAssertTrue(app.navigationBars["净化规则"].waitForExistence(timeout: 20))
        app.buttons["更多"].tap()
        app.buttons["导出全部规则"].tap()
        let copy = app.descendants(matching: .any).matching(NSPredicate(format: "label IN %@", ["Copy", "拷贝", "复制"])).firstMatch
        let appeared = copy.waitForExistence(timeout: 10)
        if !appeared { print("[Share sheet hierarchy] \(app.debugDescription)") }
        XCTAssertTrue(appeared)
        attach(app, name: "Legacy rule menu export")
    }

    func testChapterComparisonRequiresSampleAndHasNoDeleteAction() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-uiDemo", "-uiDemoTab", "sources"]
        app.launch()
        let more = app.navigationBars["书源"].buttons["更多"]
        XCTAssertTrue(more.waitForExistence(timeout: 20))
        more.tap()
        app.buttons["测试书源"].tap()
        let comparison = app.buttons["按同一章正文比对书源"]
        XCTAssertTrue(comparison.waitForExistence(timeout: 10))
        comparison.tap()
        let run = app.navigationBars["同章比对"].buttons["比对"]
        XCTAssertTrue(run.waitForExistence(timeout: 10))
        XCTAssertFalse(run.isEnabled)
        XCTAssertTrue(app.buttons["chapterComparison.selectAll"].exists)
        XCTAssertFalse(app.buttons["chapterComparison.deleteSelected"].exists)
        XCTAssertFalse(app.buttons["sourceCheck.deleteSelected"].exists)
        app.buttons["从书架缓存中选择章节"].tap()
        XCTAssertTrue(app.navigationBars["选择缓存书籍"].waitForExistence(timeout: 10))
    }

    func testSourceDeepCheckSelectAllAndDelete() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-uiDemo", "-uiDemoTab", "sources"]
        app.launch()
        XCTAssertTrue(app.navigationBars["书源"].waitForExistence(timeout: 20))
        app.navigationBars["书源"].buttons["更多"].tap()
        let batchTest = app.buttons["测试书源"]
        XCTAssertTrue(batchTest.waitForExistence(timeout: 5))
        batchTest.tap()
        XCTAssertTrue(app.navigationBars["书源测试"].waitForExistence(timeout: 10))
        let deepCheck = app.buttons["选择书源并深测"]
        XCTAssertTrue(deepCheck.waitForExistence(timeout: 5))
        deepCheck.tap()
        XCTAssertTrue(app.navigationBars["书源深测"].waitForExistence(timeout: 10))

        let selectAll = app.buttons["deepCheck.selectAll"]
        let deleteSelected = app.buttons["deepCheck.deleteSelected"]
        XCTAssertTrue(selectAll.waitForExistence(timeout: 5))
        XCTAssertTrue(deleteSelected.waitForExistence(timeout: 5))
        XCTAssertEqual(selectAll.label, "全选")
        XCTAssertFalse(deleteSelected.isEnabled)

        // Select all -> label flips to 取消全选 and Delete button enables with count > 0.
        selectAll.tap()
        XCTAssertEqual(selectAll.label, "取消全选")
        XCTAssertTrue(deleteSelected.isEnabled)
        XCTAssertFalse(deleteSelected.label.contains("（0）"))

        // Deselect all -> label flips back to 全选 and Delete disables.
        selectAll.tap()
        XCTAssertEqual(selectAll.label, "全选")
        XCTAssertFalse(deleteSelected.isEnabled)

        // Select all and delete -> confirmation alert removes all visible sources.
        selectAll.tap()
        deleteSelected.tap()
        let alert = app.alerts["删除所选书源？"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["删除"].tap()

        let emptySection = app.staticTexts["书源（0）"]
        XCTAssertTrue(emptySection.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertFalse(deleteSelected.isEnabled)
    }

    func testEPUBEdgeTapTurnsPageWithoutOpeningMenuAndShowsPagingSettings() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-uiDemo", "-uiDemoTab", "settings", "-uiDemoFiles", "-defaultEPUBReadingMode", "original", "-epubAnimatedPageTurn", "0"]
        app.launch()
        XCTAssertTrue(app.navigationBars["文件管理"].waitForExistence(timeout: 20))
        app.buttons["更多"].firstMatch.tap()
        app.buttons["导入 TXT / EPUB"].firstMatch.tap()
        openImportFixtureFolder(in: app)
        let epub = app.collectionViews["File View"].cells.matching(NSPredicate(format: "label BEGINSWITH %@", "EPUB-Book")).firstMatch
        XCTAssertTrue(epub.waitForExistence(timeout: 10))
        epub.tap()
        app.buttons.matching(NSPredicate(format: "label IN %@", ["Open", "打开", "Import", "导入"])).firstMatch.tap()
        XCTAssertTrue(app.navigationBars["文件管理"].waitForExistence(timeout: 15))
        app.tabBars.buttons["书架"].tap()
        let epubBook = app.staticTexts["EPUB 导入测试"].firstMatch
        XCTAssertTrue(epubBook.waitForExistence(timeout: 15))
        epubBook.tap()

        let web = app.webViews.firstMatch
        XCTAssertTrue(web.waitForExistence(timeout: 20))
        let firstChapter = web.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "这是 EPUB 导入后的第一章正文")).firstMatch
        XCTAssertTrue(firstChapter.waitForExistence(timeout: 10))

        // Dismiss initial controls by tapping the center of the reading area.
        let backButton = app.buttons["返回书架"]
        XCTAssertTrue(backButton.waitForExistence(timeout: 5))
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let controlsHidden = expectation(for: NSPredicate { _, _ in !backButton.exists }, evaluatedWith: nil)
        wait(for: [controlsHidden], timeout: 5)

        // Tap the far right edge through real WKWebView touch -> Readium gestures.js -> ActivatePointerObserver.
        // Page must advance and controls MUST NOT pop open (#46).
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.96, dy: 0.50)).tap()
        Thread.sleep(forTimeInterval: 0.8)
        XCTAssertFalse(backButton.exists, "Tapping the far right edge of EPUB must not open menu controls (#46)")
        XCTAssertFalse(app.buttons["排版"].exists, "Tapping the far right edge of EPUB must not open bottom toolbar (#46)")

        // Center tap opens controls cleanly.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let settingsButton = app.buttons["排版"]
        XCTAssertTrue(settingsButton.waitForExistence(timeout: 5))

        // Open EPUB 排版 sheet and verify paging parity controls (#46).
        settingsButton.tap()
        XCTAssertTrue(app.navigationBars["EPUB 排版"].waitForExistence(timeout: 5))
        let clickZones = app.buttons["点击区域设置"]
        for _ in 0..<4 where !clickZones.isHittable {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85))
                .press(forDuration: 0.02, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55)))
        }
        XCTAssertTrue(clickZones.waitForExistence(timeout: 5))
        XCTAssertTrue(app.switches["翻页动画"].exists || app.staticTexts["翻页动画"].exists)
        XCTAssertTrue(app.switches["外设翻页"].exists || app.staticTexts["外设翻页"].exists)
        XCTAssertTrue(app.switches["音量键翻页"].exists || app.staticTexts["音量键翻页"].exists)
        clickZones.tap()
        XCTAssertTrue(app.navigationBars["点击区域设置"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["固定：菜单"].waitForExistence(timeout: 5))
    }

    private func attach(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

@MainActor
func openImportFixtureFolder(in app: XCUIApplication) {
    let pickerFiles = app.collectionViews["File View"].cells
    let fixtureJSON = pickerFiles.matching(NSPredicate(format: "label BEGINSWITH %@", "JSON-Source")).firstMatch
    let fixtures = pickerFiles.matching(NSPredicate(format: "label BEGINSWITH %@", "书源导入测试")).firstMatch
    if !fixtureJSON.waitForExistence(timeout: 3) {
        if !fixtures.exists {
            let browse = app.buttons.matching(NSPredicate(format: "label IN %@", ["Browse", "浏览", "Locations", "位置"])).firstMatch
            if browse.exists { browse.tap() }
            if !fixtures.waitForExistence(timeout: 2) {
                let local = app.descendants(matching: .any).matching(NSPredicate(
                    format: "label CONTAINS %@ OR label CONTAINS %@ OR label == %@ OR label CONTAINS %@ OR label CONTAINS %@ OR label == %@",
                    "我的 iPhone", "我的iPhone", "On My iPhone", "我的 iPad", "我的iPad", "On My iPad"
                )).firstMatch
                XCTAssertTrue(local.waitForExistence(timeout: 5))
                local.tap()
            }
        }
        XCTAssertTrue(fixtures.waitForExistence(timeout: 10), "Run sh scripts/prepare-source-import-fixture.sh <simulator-UUID>")
        fixtures.tap()
    }
}
