import Combine
import CryptoKit
import UniformTypeIdentifiers
import XCTest
@testable import Legado

@MainActor
final class ReaderSpeechControllerTests: XCTestCase {
    func testEdgeVoiceCatalogHasDistinctPickerLabelsAndUsesTheReadAloudLocales() {
        let catalog = [
            ("zh-CN-XiaoxiaoNeural", "zh-CN", "晓晓（普通话女声）"),
            ("zh-CN-YunxiNeural", "zh-CN", "云希（普通话男声）"),
            ("zh-CN-YunyangNeural", "zh-CN", "云扬（普通话男声）"),
            ("zh-CN-XiaoyiNeural", "zh-CN", "晓伊（普通话女声）"),
            ("zh-CN-YunjianNeural", "zh-CN", "云健（普通话男声）"),
            ("zh-CN-YunxiaNeural", "zh-CN", "云夏（普通话男声）"),
            ("zh-CN-liaoning-XiaobeiNeural", "zh-CN-liaoning", "晓北（东北话女声）"),
            ("zh-CN-shaanxi-XiaoniNeural", "zh-CN-shaanxi", "晓妮（陕西话女声）"),
            ("zh-HK-HiuMaanNeural", "zh-HK", "晓曼（粤语女声）"),
            ("zh-HK-HiuGaaiNeural", "zh-HK", "晓佳（粤语女声）"),
            ("zh-HK-WanLungNeural", "zh-HK", "云龙（粤语男声）"),
            ("zh-TW-HsiaoChenNeural", "zh-TW", "晓臻（台湾国语女声）"),
            ("zh-TW-HsiaoYuNeural", "zh-TW", "晓雨（台湾国语女声）"),
            ("zh-TW-YunJheNeural", "zh-TW", "云哲（台湾国语男声）")
        ]
        XCTAssertEqual(EdgeSpeechVoice(rawValue: "zh-CN-XiaoxiaoNeural"), .xiaoxiao)
        XCTAssertEqual(EdgeSpeechVoice(rawValue: "zh-CN-YunxiNeural"), .yunxi)
        let voices = EdgeSpeechVoice.allCases
        XCTAssertEqual(Set(voices.map(\.id)), Set(catalog.map { $0.0 }))
        XCTAssertEqual(Set(voices.map(\.id)).count, voices.count)
        XCTAssertEqual(Set(voices.map(\.name)).count, voices.count)
        for (shortName, locale, label) in catalog {
            let voice = EdgeSpeechVoice(rawValue: shortName)
            XCTAssertEqual(voice?.locale, locale, shortName)
            XCTAssertEqual(voice?.name, label, shortName)
        }
    }

    func testEdgeSSMLUsesSelectedShortNameAndLocaleAndEscapesReaderText() {
        let examples: [(EdgeSpeechVoice, String, Int, String)] = [
            (.yunyang, "zh-CN", 10, "+10%"),
            (.hiuMaan, "zh-HK", -20, "-20%"),
            (.hsiaoChen, "zh-TW", 0, "+0%"),
            (.xiaoni, "zh-CN-shaanxi", 0, "+0%"),
            (.xiaobei, "zh-CN-liaoning", 0, "+0%")
        ]
        for (voice, locale, rate, speed) in examples {
            let messages = EdgeSpeechSynthesizer.ssmlParts(text: "云扬 & <朗读>\u{01}", voice: voice, rate: rate)
            XCTAssertEqual(messages, [
                "<speak version='1.0' xmlns='http://www.w3.org/2001/10/synthesis' xml:lang='\(locale)'>" +
                "<voice name='\(voice.rawValue)'><prosody pitch='+0Hz' rate='\(speed)' volume='+0%'>" +
                "云扬 &amp; &lt;朗读&gt;</prosody></voice></speak>"
            ])
        }
    }

    func testImportsPickedTextFileAndMergesOnlyActiveEnginesByID() async throws {
        XCTAssertEqual(HttpTTSLibraryModel.importContentTypes, [.item])
        for type in [UTType.json, .text, .plainText, .data] {
            XCTAssertTrue(HttpTTSLibraryModel.importContentTypes.contains { type.conforms(to: $0) })
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = try LegadoDatabase(url: directory.appendingPathComponent("reader.sqlite"))
        let existing = HttpTTS(id: 7, name: "保留", url: "https://tts.example/keep")
        try await db.replaceHttpTTS([
            existing, HttpTTS(id: 8, name: "旧名称", url: "old"),
            HttpTTS(id: 11, name: "Next 引擎", url: "old")
        ])
        let model = HttpTTSLibraryModel { db }
        let file = directory.appendingPathComponent("聊天附件.txt")
        let json = #"""
        [
            {"id":"8","name":"更新","url":"https://tts.example/update","concurrentRate":4,"header":{"Voice":"云扬"}},
            {"id":"1768175007437","name":"已改名的旧引擎","url":"old"},
            {"id":10,"name":"Ｎｅｘｔ 引擎 - 长按切换音色","url":"old"},
            {"id":9,"name":"新声音","url":"https://tts.example/new","enabledCookieJar":"1","lastUpdateTime":"123"}
        ]
        """#
        try Data(("\u{FEFF}\r\n" + json + "\t ").utf8).write(to: file)
        await model.importFile(SecurityScopedImportURL(url: file))
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(Set(model.engines.map(\.id)), [7, 8, 9])
        XCTAssertEqual(model.engines.first { $0.id == 7 }, existing)
        let updated = try XCTUnwrap(model.engines.first { $0.id == 8 })
        XCTAssertEqual(updated.name, "更新")
        XCTAssertEqual(updated.concurrentRate, "4")
        let header = try XCTUnwrap(updated.header)
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: Data(header.utf8)), ["Voice": "云扬"])
        let added = try XCTUnwrap(model.engines.first { $0.id == 9 })
        XCTAssertEqual(added.enabledCookieJar, true)
        XCTAssertEqual(added.lastUpdateTime, 123)
        let stored = try await db.loadHttpTTS()
        XCTAssertEqual(Set(stored), Set(model.engines))
    }

    func testEditingAndDeletingEnginesPreservesOtherChangesSinceLoading() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = try LegadoDatabase(url: directory.appendingPathComponent("reader.sqlite"))
        let existing = HttpTTS(id: 7, name: "原有", url: "https://tts.example/keep")
        try await db.replaceHttpTTS([existing])

        let editor = HttpTTSLibraryModel { db }
        let otherWindow = HttpTTSLibraryModel { db }
        await otherWindow.load()
        await editor.save(HttpTTS(id: 8, name: "新建", url: "https://tts.example/new"))
        XCTAssertNil(editor.errorMessage)
        XCTAssertEqual(Set(editor.engines.map(\.id)), [7, 8])

        await otherWindow.delete(ids: [7])
        XCTAssertNil(otherWindow.errorMessage)
        XCTAssertEqual(otherWindow.engines.map(\.id), [8])
        await editor.save(HttpTTS(id: 8, name: "改名", url: "https://tts.example/new"))
        let stored = try await db.loadHttpTTS()
        XCTAssertEqual(stored.map(\.name), ["改名"])
        XCTAssertEqual(editor.engines, stored)
    }

    func testImportReportsDirectoriesAndUnreadableFilesInChinese() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = HttpTTSLibraryModel {
            XCTFail("A file read failure must occur before opening the database")
            throw CocoaError(.fileReadUnknown)
        }
        await model.importFile(SecurityScopedImportURL(url: URL(fileURLWithPath: directory.path, isDirectory: false)))
        XCTAssertEqual(model.errorMessage, "所选项目是文件夹，请选择朗读引擎 JSON 文件。")
        await model.importFile(SecurityScopedImportURL(url: directory.appendingPathComponent("不存在.json")))
        XCTAssertTrue(model.errorMessage?.contains("无法读取朗读引擎文件“不存在.json”") == true)
    }

    func testInvalidEmptyAndRetiredImportsPreserveExistingEngines() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = try LegadoDatabase(url: directory.appendingPathComponent("reader.sqlite"))
        let model = HttpTTSLibraryModel { db }
        let valid = Data(#"{"id":"1","name":"保留","url":"https://tts.example","lastUpdateTime":123}"#.utf8)
        await model.importData(valid)
        let original = model.engines
        XCTAssertEqual(original.map(\.name), ["保留"])
        let failures = [
            ("  \n", "朗读引擎 JSON 为空"), ("[]", "朗读引擎 JSON 为空"), ("{", "无法解析朗读引擎 JSON"),
            (#"[{"id":2,"name":"新增","url":"ok"},{"name":"缺地址"}]"#, "第 2 个朗读引擎缺少"),
            (#"{"id":"1768175007437"}"#, "Next 引擎已停用")
        ]
        for (json, message) in failures {
            await model.importData(Data(json.utf8))
            XCTAssertTrue(model.errorMessage?.contains(message) == true, json)
            XCTAssertEqual(model.engines, original)
            let stored = try await db.loadHttpTTS()
            XCTAssertEqual(stored, original)
        }
        await model.importData(valid)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.engines, original)
    }

    func testRecoveryRejectsInvalidRequestsAndKeepsPlaybackTime() {
        var retry = SpeechRecovery()
        retry.remember(4.25)
        retry.remember(.nan)
        retry.remember(0.5)
        XCTAssertEqual(retry.elapsed, 4.25)
        XCTAssertNil(retry.nextDelay(for: URLError(.badURL)))
        XCTAssertNil(retry.nextDelay(for: URLError(.cancelled)))
        XCTAssertNil(retry.nextDelay(for: HTTPClientError.statusCode(401)))
        XCTAssertNil(retry.nextDelay(for: HTTPClientError.statusCode(429)))
        XCTAssertEqual(retry.nextDelay(for: URLError(.networkConnectionLost)), 0.6)
        XCTAssertEqual(retry.nextDelay(for: HTTPClientError.statusCode(503)), 1.5)
        XCTAssertEqual(retry.nextDelay(for: URLError(.timedOut)), 3.5)
        XCTAssertNil(retry.nextDelay(for: URLError(.timedOut)))
    }

    func testInterruptedStreamRecoversWithoutSkippingOrDuplicatingSegments() async {
        let transport = InterruptedVoiceTransport()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let controller = ReaderSpeechController(httpService: .init(transport: transport, cache: .init(directory: directory)))
        defer { controller.stop() }
        let retrying = expectation(description: "Recover the interrupted segment")
        let completed = expectation(description: "Both segments completed")
        let observation = controller.$playbackNotice.compactMap { $0 }.first().sink { _ in retrying.fulfill() }
        defer { observation.cancel() }
        controller.onPlaybackUnitFinished = { completed.fulfill() }
        let engine = HttpTTS(name: "语音", url: "https://tts.test/audio?line={{speakText}}")
        controller.speakHTTP(engine: engine, text: "first\nsecond", continuesAcrossChapters: true)
        await fulfillment(of: [retrying, completed], timeout: 12, enforceOrder: true)
        XCTAssertNil(controller.errorMessage)
        let urls = await transport.files
        XCTAssertEqual(urls.filter { $0.contains("first") }.count, 1)
        XCTAssertEqual(urls.filter { $0.contains("second") }.count, 1)
        let streams = await transport.streamCount
        XCTAssertEqual(streams, 1)
    }

    func testPauseThenStopDuringRecoveryDoesNotResurrectPlayback() async throws {
        let transport = InterruptedVoiceTransport()
        let controller = ReaderSpeechController(httpService: .init(transport: transport))
        defer { controller.stop() }
        let retrying = expectation(description: "Reconnecting")
        let observation = controller.$playbackNotice.compactMap { $0 }.first().sink { _ in retrying.fulfill() }
        defer { observation.cancel() }
        controller.speakHTTP(engine: HttpTTS(name: "语音", url: "https://tts.test/stop"), text: UUID().uuidString)
        await fulfillment(of: [retrying], timeout: 5)
        controller.togglePlaybackPause()
        XCTAssertTrue(controller.isPaused)
        controller.stop()
        try await Task.sleep(nanoseconds: 850_000_000)
        let files = await transport.files
        XCTAssertEqual(files, [])
        XCTAssertFalse(controller.hasActivePlayback)
        XCTAssertNil(controller.playbackNotice)
        XCTAssertNil(controller.errorMessage)
    }

    func testCastPersistsPerBookAndPinsCorrectionsToExactChapterContent() async throws {
        let suite = "cast-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let book = Book(bookUrl: "https://book.test/1", name: "山河", origin: "https://book.test")
        let chapter = "山谷里下起了雨。\n“别走。”"
        let cast = ReaderCast(defaults: defaults)
        cast.open(book)
        cast.setEnabled(true)
        cast.add("林秋", aliases: ["阿秋"])
        cast.assign(.http(17, "Lin"), to: .named("林秋"))
        await cast.prepare(content: chapter, chapter: "1")
        let cue = try XCTUnwrap(cast.script?.cues.last)
        cast.correct(.named("林秋"), for: cue)
        let restored = ReaderCast(defaults: defaults)
        restored.open(book)
        XCTAssertEqual(restored.profile, cast.profile)
        XCTAssertNotEqual(restored.profile.voice(for: .narration), restored.profile.voice(for: .dialogue))
        await restored.prepare(content: chapter, chapter: "1")
        let parts = restored.parts(range: nil, engines: [.init(id: 17, name: "在线", url: "https://tts.test")])
        XCTAssertEqual(parts.last?.line.role, .named("林秋"))
        XCTAssertEqual(parts.last?.voice, .http(17, "Lin"))
        XCTAssertEqual(parts.last?.engine?.id, 17)
        XCTAssertEqual(restored.profile.aliases["阿秋"], "林秋")
        await restored.prepare(content: chapter, chapter: "2")
        XCTAssertTrue(restored.overrides.isEmpty)
        await restored.prepare(content: chapter + "。", chapter: "1")
        XCTAssertTrue(restored.overrides.isEmpty)
        restored.setOnline(true)
        XCTAssertEqual(restored.profile.voice(for: .named("林秋")), .http(17, "Lin"))
        restored.open(Book(bookUrl: "https://book.test/2", name: "山河", origin: "https://book.test"))
        XCTAssertFalse(restored.profile.enabled)
        XCTAssertNil(restored.script)
        XCTAssertTrue(restored.profile.manual.isEmpty)
    }

    func testCastUsesSpeakerHintsForNewCharactersWithoutRecastingOnLaterChapters() {
        var profile = ReaderCastProfile()
        let male = CastVoice.edge(EdgeSpeechVoice.yunxi.rawValue)
        let female = CastVoice.edge(EdgeSpeechVoice.xiaoyi.rawValue)
        let voices = [male, female]
        profile.allocate(names: ["林雨", "周晨"], pool: voices, hints: ["林雨": "她", "周晨": "他"])
        XCTAssertEqual(profile.voice(for: .named("林雨")), female)
        XCTAssertEqual(profile.voice(for: .named("周晨")), male)
        profile.allocate(names: ["林雨"], pool: voices, hints: ["林雨": "他"])
        XCTAssertEqual(profile.voice(for: .named("林雨")), female)
        profile.manual[.named("周晨")] = female
        profile.allocate(names: ["周晨"], pool: voices)
        XCTAssertEqual(profile.voice(for: .named("周晨")), female)
    }

    func testCastVoiceReuseAndCorrectionLimit() {
        var profile = ReaderCastProfile()
        let pool: [CastVoice] = [.system("A", 100), .system("B", 100), .system("C", 100)]
        profile.allocate(names: ["小林"], pool: pool)
        let old = profile.automatic
        XCTAssertEqual(Set(old.values).count, 3)
        profile.allocate(names: ["小田", "小林", "小张"], pool: pool.reversed())
        for (role, voice) in old { XCTAssertEqual(profile.voice(for: role), voice) }
        for index in 0...100 { profile.correct(.dialogue, at: 42, chapter: "\(index)") }
        XCTAssertNil(profile.corrections["0"])
        XCTAssertEqual(profile.corrections.count, 100)
        profile.correct(nil, at: 42, chapter: "50")
        XCTAssertEqual(profile.editedChapters.count, 99)
    }

    func testCastPlaysTwoDistinctHTTPVoicesAndContinuesOnce() async throws {
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cache) }
        let transport = InterruptedVoiceTransport()
        let controller = ReaderSpeechController(httpService: .init(transport: transport, cache: .init(directory: cache)))
        defer { controller.stop() }
        let engine = HttpTTS(id: 71, name: "配音", url: "https://tts.test/sound?v={{speakVoice}}")
        let completed = expectation(description: "Only finish after the last role")
        controller.onPlaybackUnitFinished = { completed.fulfill() }
        var speakers: [String] = []
        let observation = controller.$speaker.compactMap { $0 }.sink { speakers.append($0) }
        defer { observation.cancel() }
        let parts = ["A", "B", "A"].enumerated().map { index, voice in
            CastPart(line: .init(text: "同样的台词", role: .named(voice), offset: index * 5),
                     voice: .http(engine.id, voice), engines: [engine])
        }
        controller.speakCast(parts, from: 0)
        await fulfillment(of: [completed], timeout: 10)
        let requests = await transport.files
        XCTAssertEqual(speakers, ["A", "B", "A"])
        XCTAssertEqual(requests.map { String($0.suffix(3)) }, ["v=A", "v=B"])
        XCTAssertTrue(controller.awaitsContinuation)
        XCTAssertNil(controller.errorMessage)
    }

    func testCastStartsInTheMiddleOfSpeechAndTransfersVoicesButNotCorrections() async throws {
        let suite = "read-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = Book(bookUrl: "https://source.test/1", name: "山河", origin: "first")
        let second = Book(bookUrl: "https://second.test/1", name: "山河", origin: "second")
        let cast = ReaderCast(defaults: defaults)
        cast.open(first)
        cast.setEnabled(true)
        cast.assign(.edge(EdgeSpeechVoice.yunxi.rawValue), to: .named("叶青"))
        let text = "风停了。\n叶青笑道：“我们一起去看日出吧。”"
        await cast.prepare(content: text, chapter: "1")
        let position = (text as NSString).range(of: "去看").location
        let parts = cast.parts(range: nil, engines: [], startAt: position)
        XCTAssertEqual(parts.last?.line.offset, position)
        XCTAssertEqual(parts.last?.line.role, .named("叶青"))
        XCTAssertTrue(parts.last?.line.text.hasPrefix("去看") == true)
        let last = try XCTUnwrap(cast.script?.cues.last)
        cast.correct(.dialogue, for: last)
        ReaderCast.transfer(from: first.bookUrl, to: second.bookUrl, defaults: defaults)
        cast.open(second)
        XCTAssertTrue(cast.profile.enabled)
        XCTAssertTrue(cast.profile.corrections.isEmpty)
        XCTAssertEqual(cast.profile.voice(for: .named("叶青")), .edge(EdgeSpeechVoice.yunxi.rawValue))
        cast.setEnabled(false)
        ReaderCast.transfer(from: first.bookUrl, to: second.bookUrl, defaults: defaults)
        cast.open(first)
        cast.open(second)
        XCTAssertFalse(cast.profile.enabled)
    }


    func testCastNavigationTracksTextOffsetsInsteadOfParagraphNumbers() {
        let controller = ReaderSpeechController(httpService: .init(transport: FailingStreamTransport()))
        defer { controller.stop() }
        let engine = HttpTTS(id: 25, name: "语音", url: "https://tts.test")
        let parts = [0, 13, 45].map { position in
            CastPart(line: .init(text: "下午好", role: .named("角色\(position)"), offset: position),
                     voice: .http(25, "v"), engines: [engine])
        }
        controller.speakCast(parts, from: 14)
        XCTAssertEqual(controller.speaker, "角色13")
        controller.previousSegment()
        XCTAssertEqual(controller.castPosition, 0)
        controller.nextSegment()
        controller.nextSegment()
        XCTAssertEqual(controller.castPosition, 45)
        controller.togglePlaybackPause()
        XCTAssertTrue(controller.isPaused)
        controller.togglePlaybackPause()
        XCTAssertEqual(controller.speaker, "角色45")
        controller.stop()
        XCTAssertNil(controller.castPosition)
        XCTAssertNil(controller.speaker)
    }


    func testPermanentFailureAfterReconnectionStopsAndReportsDismissibleError() async {
        let controller = ReaderSpeechController(httpService: .init(transport: FailingStreamTransport()))
        defer { controller.stop() }
        let failed = expectation(description: "Stream playback failed")
        let observation = controller.$errorMessage.compactMap { $0 }.sink { _ in failed.fulfill() }
        defer { observation.cancel() }

        let engine = HttpTTS(name: "测试", url: "https://tts.example/audio")
        controller.speakHTTP(engine: engine, text: "朗读")
        XCTAssertTrue(controller.isSpeaking)
        await fulfillment(of: [failed], timeout: 10)

        XCTAssertFalse(controller.isSpeaking)
        XCTAssertFalse(controller.isPaused)
        XCTAssertNotNil(controller.errorMessage)
        controller.clearError()
        XCTAssertNil(controller.errorMessage)
    }

    func testStartingInMiddleOfChapterCanSkipBackToEarlierParagraphs() {
        let controller = ReaderSpeechController(httpService: .init(transport: FailingStreamTransport()))
        defer { controller.stop() }
        let engine = HttpTTS(name: "测试", url: "https://tts.example/audio")
        var chapterChanges = 0
        controller.onPreviousChapter = { chapterChanges += 1 }
        controller.speakHTTP(engine: engine, text: "第一段\n\n第二段\n第三段", startSegment: 2)
        XCTAssertEqual(controller.currentSegmentIndex, 2)
        controller.previousSegment()
        XCTAssertEqual(controller.currentSegmentIndex, 1)
        controller.previousSegment()
        XCTAssertEqual(controller.currentSegmentIndex, 0)
        XCTAssertEqual(chapterChanges, 0)
        controller.previousSegment()
        XCTAssertEqual(chapterChanges, 1)
    }

    func testChangingReadingModeWhilePausedWaitsForResumeAndHonorsStop() {
        let controller = ReaderSpeechController(httpService: .init(transport: FailingStreamTransport()))
        defer { controller.stop() }
        let engine = HttpTTS(name: "测试", url: "https://tts.example/audio")
        controller.speakHTTP(engine: engine, text: "朗读")
        controller.togglePlaybackPause()
        var restarts = 0
        controller.restartWhenReady {
            restarts += 1
            controller.speakHTTP(engine: engine, text: "按页朗读")
        }
        XCTAssertTrue(controller.isPaused)
        XCTAssertEqual(restarts, 0)
        controller.togglePlaybackPause()
        XCTAssertTrue(controller.isSpeaking)
        XCTAssertEqual(restarts, 1)

        controller.togglePlaybackPause()
        controller.restartWhenReady { restarts += 1 }
        controller.stop()
        controller.togglePlaybackPause()
        XCTAssertFalse(controller.hasActivePlayback)
        XCTAssertEqual(restarts, 1)
    }

    func testPausedPreviewRemainsActiveUntilToggledOff() {
        let controller = ReaderSpeechController(httpService: .init(transport: FailingStreamTransport()))
        defer { controller.stop() }
        let engine = HttpTTS(name: "测试", url: "https://tts.example/audio")
        controller.toggleHTTP(engine: engine, text: "朗读")
        controller.togglePlaybackPause()
        XCTAssertFalse(controller.isSpeaking)
        XCTAssertTrue(controller.isPaused)
        XCTAssertTrue(controller.hasActivePlayback)

        controller.toggleHTTP(engine: engine, text: "朗读")
        XCTAssertFalse(controller.hasActivePlayback)
    }

    func testIsReadingByPageTracksActivePlaybackModeAcrossContinuationAndStop() {
        let controller = ReaderSpeechController(httpService: .init(transport: FailingStreamTransport()))
        defer { controller.stop() }
        let engine = HttpTTS(name: "测试", url: "https://tts.example/audio")
        XCTAssertFalse(controller.isReadingByPage)

        controller.configure(followsSystemRate: true, speechRate: 5, readByPage: true)
        controller.speakHTTP(engine: engine, text: "第一段\n第二段", continuesAcrossChapters: true)
        XCTAssertTrue(controller.isReadingByPage)

        // Background continuation switches to paragraph playback.
        controller.beginContinuation()
        XCTAssertFalse(controller.isReadingByPage)
        controller.configure(followsSystemRate: true, speechRate: 5, readByPage: false)
        controller.speakHTTP(engine: engine, text: "下一章第一段\n下一章第二段", continuesAcrossChapters: true)
        XCTAssertFalse(controller.isReadingByPage)

        controller.stop()
        XCTAssertFalse(controller.isReadingByPage)
    }

    private func makeListeningSessionFixture(
        directory: URL,
        transport: any StreamingHTTPTransport
    ) -> (
        manager: ListeningSessionManager,
        speech: ReaderSpeechController,
        book: Book,
        source: BookSource,
        chapters: [BookChapter],
        engine: HttpTTS,
        config: ListeningSessionManager.BackgroundContinuationConfig
    ) {
        let speech = ReaderSpeechController(
            httpService: .init(transport: transport, cache: .init(directory: directory.appendingPathComponent("tts")))
        )
        let book = Book(bookUrl: "https://book.test/handoff", name: "跨章测试", origin: "https://book.test")
        let source = BookSource(bookSourceUrl: book.origin, bookSourceName: "测试源")
        let chapters = [
            BookChapter(url: "https://book.test/c1", title: "第一章", bookUrl: book.bookUrl, index: 0),
            BookChapter(url: "https://book.test/c2", title: "第二章", bookUrl: book.bookUrl, index: 1)
        ]
        let coordinator = ChapterContentCoordinator(
            loader: StaticChapterLoader(contents: [
                chapters[0].url: "第一章第一页\n第一章剩余段",
                chapters[1].url: "第二章正文"
            ]),
            cache: .init(directory: directory.appendingPathComponent("chapters"))
        )
        let engine = HttpTTS(id: 91, name: "在线", url: "https://tts.test/audio?text={{speakText}}")
        let config = ListeningSessionManager.BackgroundContinuationConfig(
            engineKind: .http(engine),
            replaceRules: [],
            usesReplaceRules: false,
            chineseConverterMode: .off,
            followsSystemRate: true,
            speechRate: 5,
            streamsHTTPAudio: false,
            voiceIdentifier: "",
            ignoresAudioFocus: false,
            pausesForPhoneCalls: false,
            resumeTransientInterruptions: true,
            mediaButtonPerNext: false,
            remainingChapters: 0,
            library: nil
        )
        return (ListeningSessionManager(speech: speech, chapterCoordinator: coordinator), speech, book, source, chapters, engine, config)
    }

    func testReattachingReaderClearsBackgroundFinishHandlerAndPreservesConfig() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = makeListeningSessionFixture(directory: root, transport: TestWaveTransport())
        defer { fixture.manager.stopSession() }

        fixture.manager.updateForegroundSession(
            book: fixture.book, source: fixture.source, chapters: fixture.chapters,
            chapterIndex: 0, chapterTitle: fixture.chapters[0].title, spokenOffset: 0, engineLabel: fixture.engine.name
        )
        fixture.speech.configure(followsSystemRate: true, speechRate: 5, readByPage: false, streamsHTTPAudio: false)
        fixture.speech.speakHTTP(engine: fixture.engine, text: "第一章正文", continuesAcrossChapters: true)
        fixture.manager.detachReader(config: fixture.config)
        XCTAssertNotNil(fixture.speech.onPlaybackUnitFinished)

        let attached = try XCTUnwrap(fixture.manager.attachReader(bookURL: fixture.book.bookUrl))
        XCTAssertEqual(attached.remainingChapters, 0)
        if case .http(let restored)? = attached.engineKind {
            XCTAssertEqual(restored.id, fixture.engine.id)
        } else {
            XCTFail("Expected HTTP TTS engine fallback to be preserved across re-attach")
        }
        XCTAssertNil(fixture.speech.onPlaybackUnitFinished)

        let foregroundFinished = expectation(description: "Foreground finish handler fires after re-attach")
        fixture.speech.onPlaybackUnitFinished = { foregroundFinished.fulfill() }
        await fulfillment(of: [foregroundFinished], timeout: 10)
    }

    func testDetachingDuringContinuationResumesTargetChapterAndStopFromPauseClearsSession() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = TestWaveTransport()
        let fixture = makeListeningSessionFixture(directory: root, transport: transport)
        defer { fixture.manager.stopSession() }

        fixture.manager.updateForegroundSession(
            book: fixture.book, source: fixture.source, chapters: fixture.chapters,
            chapterIndex: 1, chapterTitle: fixture.chapters[1].title, spokenOffset: 0, engineLabel: fixture.engine.name
        )
        fixture.speech.beginContinuation()
        XCTAssertTrue(fixture.speech.awaitsContinuation)
        let resumedInBackground = expectation(description: "Background continuation starts chapter 2")
        let continuationObs = fixture.speech.$awaitsContinuation.dropFirst().filter { !$0 }.first().sink { _ in
            resumedInBackground.fulfill()
        }
        defer { continuationObs.cancel() }
        fixture.manager.detachReader(config: fixture.config)
        await fulfillment(of: [resumedInBackground], timeout: 10)
        XCTAssertTrue(fixture.speech.isSpeaking)
        let requests = await transport.requests
        XCTAssertTrue(requests.contains { $0.removingPercentEncoding?.contains("第二章正文") == true })

        fixture.speech.togglePlaybackPause()
        XCTAssertTrue(fixture.speech.isPaused)
        fixture.speech.stop()
        XCTAssertNil(fixture.manager.session)
    }

    func testDetachingPageModeSpeechContinuesRemainderOfChapterBeforeAdvancing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = TestWaveTransport()
        let fixture = makeListeningSessionFixture(directory: root, transport: transport)
        defer { fixture.manager.stopSession() }

        fixture.manager.updateForegroundSession(
            book: fixture.book, source: fixture.source, chapters: fixture.chapters,
            chapterIndex: 0, chapterTitle: fixture.chapters[0].title, spokenOffset: 0, engineLabel: fixture.engine.name
        )
        fixture.speech.configure(followsSystemRate: true, speechRate: 5, readByPage: true, streamsHTTPAudio: false)
        fixture.speech.speakHTTP(engine: fixture.engine, text: "第一章第一页", continuesAcrossChapters: true)

        var config = fixture.config
        config.remainingChapters = 1
        config.pendingPageEndOffset = ("第一章第一页\n" as NSString).length
        let stoppedAfterChapter = expectation(description: "Stops only after finishing remainder of chapter 1")
        let stopObs = fixture.manager.$session.dropFirst().filter { $0 == nil }.first().sink { _ in
            stoppedAfterChapter.fulfill()
        }
        defer { stopObs.cancel() }
        fixture.manager.detachReader(config: config)
        await fulfillment(of: [stoppedAfterChapter], timeout: 10)

        let spoken = await transport.requests.compactMap(\.removingPercentEncoding)
        XCTAssertTrue(spoken.contains { $0.contains("第一章剩余段") })
        XCTAssertFalse(spoken.contains { $0.contains("第二章正文") })
    }

    func testPausingAndResumingUnstartedHTTPStreamRestartsSegmentCleanly() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let transport = TestWaveTransport(stallsFirstStream: true)
        let controller = ReaderSpeechController(
            httpService: .init(transport: transport, cache: .init(directory: directory))
        )
        defer { controller.stop() }
        let completed = expectation(description: "Resumed segment finishes and advances")
        controller.onPlaybackUnitFinished = { completed.fulfill() }
        let engine = HttpTTS(id: 92, name: "流式", url: "https://tts.test/stream?line={{speakText}}")
        controller.configure(followsSystemRate: true, speechRate: 5, readByPage: false, streamsHTTPAudio: true)
        controller.speakHTTP(engine: engine, text: "新章节首段", continuesAcrossChapters: true)

        try await Task.sleep(nanoseconds: 150_000_000)
        controller.togglePlaybackPause()
        XCTAssertTrue(controller.isPaused)
        controller.togglePlaybackPause()
        XCTAssertTrue(controller.isSpeaking)

        await fulfillment(of: [completed], timeout: 10)
        let streamCalls = await transport.streamCalls
        XCTAssertGreaterThanOrEqual(streamCalls, 2)
    }

    func testIncrementalResourceLoaderMapsCommonAudioMimeAliases() {
        XCTAssertEqual(IncrementalAudioResourceLoader.resolvedContentTypeIdentifier(for: "audio/mp3"), UTType.mp3.identifier)
        XCTAssertEqual(
            IncrementalAudioResourceLoader.resolvedContentTypeIdentifier(for: "audio/mpeg; charset=utf-8"),
            UTType.mp3.identifier
        )
        XCTAssertEqual(IncrementalAudioResourceLoader.resolvedContentTypeIdentifier(for: "audio/x-wav"), UTType.wav.identifier)
        XCTAssertEqual(IncrementalAudioResourceLoader.resolvedContentTypeIdentifier(for: "audio/wav"), UTType.wav.identifier)
        XCTAssertEqual(IncrementalAudioResourceLoader.resolvedContentTypeIdentifier(for: "audio/aac"), "public.aac-audio")
        XCTAssertNil(IncrementalAudioResourceLoader.resolvedContentTypeIdentifier(for: "   "))
    }

    func testSleepTimerCanBeSetDuringActiveSpeechPausesCleanlyAndStopsAtWallClockDeadline() {
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let controller = ReaderSpeechController(
            httpService: .init(transport: HangingVoiceTransport()),
            now: { now }
        )
        defer { controller.stop() }
        var expiredCount = 0
        controller.onSleepTimerExpired = { expiredCount += 1 }

        let engine = HttpTTS(name: "语音", url: "https://tts.example/sleep")
        controller.speakHTTP(engine: engine, text: "第一段\n第二段")
        XCTAssertTrue(controller.isSpeaking)
        XCTAssertEqual(controller.sleepTimerRemainingSeconds, 0)

        // Issue #49: setting a 20-minute sleep timer while speech is already active must arm immediately.
        controller.setSleepTimer(minutes: 20)
        XCTAssertEqual(controller.sleepTimerRemainingSeconds, 1200)

        now.addTimeInterval(600)
        controller.refreshSleepTimer()
        XCTAssertEqual(controller.sleepTimerRemainingSeconds, 600)
        XCTAssertTrue(controller.isSpeaking)
        XCTAssertEqual(expiredCount, 0)

        // Pausing freezes the countdown regardless of wall-clock time passed while paused.
        controller.togglePlaybackPause()
        XCTAssertTrue(controller.isPaused)
        now.addTimeInterval(3600)
        controller.refreshSleepTimer()
        XCTAssertEqual(controller.sleepTimerRemainingSeconds, 600)
        XCTAssertEqual(expiredCount, 0)

        // Resuming restores the remaining 600s deadline; jumping past it stops playback immediately.
        controller.togglePlaybackPause()
        XCTAssertTrue(controller.isSpeaking)
        XCTAssertEqual(controller.sleepTimerRemainingSeconds, 600)
        now.addTimeInterval(605)
        controller.refreshSleepTimer()
        XCTAssertFalse(controller.hasActivePlayback)
        XCTAssertEqual(controller.sleepTimerRemainingSeconds, 0)
        XCTAssertEqual(expiredCount, 1)
    }

    func testSleepTimerStrictWallClockDeadlineFiresAutomaticallyAndCancelsCleanly() async {
        let controller = ReaderSpeechController(httpService: .init(transport: HangingVoiceTransport()))
        defer { controller.stop() }
        let expired = expectation(description: "Sleep timer stopped playback at deadline")
        controller.onSleepTimerExpired = { expired.fulfill() }

        let engine = HttpTTS(name: "语音", url: "https://tts.example/sleep-live")
        controller.speakHTTP(engine: engine, text: "第一段\n第二段")
        controller.setSleepTimer(minutes: 20)
        XCTAssertEqual(controller.sleepTimerRemainingSeconds, 1200)
        controller.setSleepTimer(minutes: 0)
        XCTAssertEqual(controller.sleepTimerRemainingSeconds, 0)
        XCTAssertTrue(controller.isSpeaking)

        controller.setSleepTimer(seconds: 0.2)
        XCTAssertGreaterThan(controller.sleepTimerRemainingSeconds, 0)
        await fulfillment(of: [expired], timeout: 3)
        XCTAssertFalse(controller.hasActivePlayback)
        XCTAssertEqual(controller.sleepTimerRemainingSeconds, 0)

        XCTAssertEqual(ReaderSpeechController.formattedSleepTimerClock(seconds: 45), "00:45")
        XCTAssertEqual(ReaderSpeechController.formattedSleepTimerClock(seconds: 1200), "20:00")
        XCTAssertEqual(ReaderSpeechController.formattedSleepTimerClock(seconds: 3661), "1:01:01")
        XCTAssertEqual(ReaderSpeechController.formattedSleepTimerCaption(seconds: 45), "45 秒")
        XCTAssertEqual(ReaderSpeechController.formattedSleepTimerCaption(seconds: 1200), "20 分 00 秒")
        XCTAssertEqual(ReaderSpeechController.formattedSleepTimerCaption(seconds: 1199), "19 分 59 秒")
        XCTAssertEqual(ReaderSpeechController.formattedSleepTimerCaption(seconds: 3661), "1 小时 1 分 01 秒")
    }

    func testSkippingSegmentWhilePausedResumesSleepTimer() {
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let controller = ReaderSpeechController(
            httpService: .init(transport: HangingVoiceTransport()),
            now: { now }
        )
        defer { controller.stop() }
        var expiredCount = 0
        controller.onSleepTimerExpired = { expiredCount += 1 }

        let engine = HttpTTS(name: "语音", url: "https://tts.example/sleep-skip")
        controller.speakHTTP(engine: engine, text: "第一段\n第二段\n第三段")
        controller.setSleepTimer(minutes: 10)
        XCTAssertEqual(controller.sleepTimerRemainingSeconds, 600)

        controller.togglePlaybackPause()
        XCTAssertTrue(controller.isPaused)
        now.addTimeInterval(1200)
        controller.refreshSleepTimer()
        XCTAssertEqual(controller.sleepTimerRemainingSeconds, 600)

        controller.nextSegment()
        XCTAssertTrue(controller.isSpeaking)
        XCTAssertFalse(controller.isPaused)
        XCTAssertEqual(controller.sleepTimerRemainingSeconds, 600)

        now.addTimeInterval(605)
        controller.refreshSleepTimer()
        XCTAssertFalse(controller.hasActivePlayback)
        XCTAssertEqual(controller.sleepTimerRemainingSeconds, 0)
        XCTAssertEqual(expiredCount, 1)
    }

    func testOfflineSynthesizerFallsBackAcrossMirrorsHandles200And206ResumeAndReportsProgress() async throws {
        let tokenData = Data("token-content".utf8)
        let modelData = Data((0..<4096).map { UInt8($0 & 0xff) })
        let files: [OfflineSpeechSynthesizer.ModelFile] = [
            .init(path: "tokens.txt", bytes: Int64(tokenData.count), checksum: sha256(tokenData)),
            .init(path: "dict/model.bin", bytes: Int64(modelData.count), checksum: sha256(modelData))
        ]
        let state = MockMeloServerState(tokenData: tokenData, modelData: modelData)
        MockMeloURLProtocol.state = state
        defer { MockMeloURLProtocol.state = nil }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockMeloURLProtocol.self]
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("melo-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let synthesizer = OfflineSpeechSynthesizer(
            directory: root.appendingPathComponent("model", isDirectory: true),
            mirrors: [
                URL(string: "https://broken.mirror.test/repo/")!,
                URL(string: "https://healthy.mirror.test/repo/")!
            ],
            files: files,
            sessionConfiguration: config
        )

        var observedStates: [OfflineSpeechSynthesizer.InstallationState] = []
        let observer = Task {
            for await item in await synthesizer.installationUpdates() {
                observedStates.append(item)
                if item == .installed { break }
            }
        }
        defer { observer.cancel() }

        try await synthesizer.install()
        _ = await observer.value

        let installed = await synthesizer.isInstalled
        XCTAssertTrue(installed)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("model/dict/model.bin")), modelData)
        XCTAssertTrue(observedStates.contains { if case .downloading(let bytes) = $0 { return bytes > 0 }; return false })
        XCTAssertEqual(observedStates.last, .installed)
        XCTAssertTrue(state.sawRangeRequest)
    }

    func testOfflineSynthesizerAccepts200FullResponseWhenProxyIgnoresRangeHeader() async throws {
        let modelData = Data((0..<4096).map { UInt8(($0 * 7) & 0xff) })
        let files: [OfflineSpeechSynthesizer.ModelFile] = [
            .init(path: "model.bin", bytes: Int64(modelData.count), checksum: sha256(modelData))
        ]
        let state = MockMeloServerState(tokenData: Data(), modelData: modelData, ignoreRangeWith200: true)
        MockMeloURLProtocol.state = state
        defer { MockMeloURLProtocol.state = nil }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockMeloURLProtocol.self]
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("melo-200-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let synthesizer = OfflineSpeechSynthesizer(
            directory: root.appendingPathComponent("model", isDirectory: true),
            mirrors: [URL(string: "https://healthy.mirror.test/repo/")!],
            files: files,
            sessionConfiguration: config
        )

        try await synthesizer.install()
        let installed = await synthesizer.isInstalled
        XCTAssertTrue(installed)
        XCTAssertTrue(state.sawRangeRequest)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("model/model.bin")), modelData)
    }

    func testOfflineSynthesizerCancellationResetsStateToUnavailable() async throws {
        let modelData = Data(repeating: 0x5A, count: 2048)
        let files: [OfflineSpeechSynthesizer.ModelFile] = [
            .init(path: "model.bin", bytes: Int64(modelData.count), checksum: sha256(modelData))
        ]
        let state = MockMeloServerState(tokenData: Data(), modelData: modelData, stallRequests: true)
        MockMeloURLProtocol.state = state
        defer { MockMeloURLProtocol.state = nil }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockMeloURLProtocol.self]
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("melo-cancel-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let synthesizer = OfflineSpeechSynthesizer(
            directory: root.appendingPathComponent("model", isDirectory: true),
            mirrors: [URL(string: "https://stalled.mirror.test/repo/")!],
            files: files,
            sessionConfiguration: config
        )

        let installTask = Task { try await synthesizer.install() }
        try await Task.sleep(nanoseconds: 50_000_000)
        await synthesizer.cancelInstallation()
        do {
            try await installTask.value
            XCTFail("Expected installation to be cancelled")
        } catch {
            // Cancelled cleanly.
        }
        let currentState = await synthesizer.currentInstallationState()
        XCTAssertEqual(currentState, .unavailable)
    }

    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

private final class MockMeloServerState: @unchecked Sendable {
    private let lock = NSLock()
    let tokenData: Data
    let modelData: Data
    let stallRequests: Bool
    let ignoreRangeWith200: Bool
    private var modelAttempts = 0
    private(set) var sawRangeRequest = false

    init(tokenData: Data, modelData: Data, stallRequests: Bool = false, ignoreRangeWith200: Bool = false) {
        self.tokenData = tokenData
        self.modelData = modelData
        self.stallRequests = stallRequests
        self.ignoreRangeWith200 = ignoreRangeWith200
    }

    func nextModelAttempt(hasRange: Bool) -> Int {
        lock.lock()
        defer { lock.unlock() }
        if hasRange { sawRangeRequest = true }
        modelAttempts += 1
        return modelAttempts
    }
}

private final class MockMeloURLProtocol: URLProtocol, @unchecked Sendable {
    private final class StateBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: MockMeloServerState?
        var current: MockMeloServerState? {
            get { lock.lock(); defer { lock.unlock() }; return value }
            set { lock.lock(); defer { lock.unlock() }; value = newValue }
        }
    }
    private static let stateBox = StateBox()
    static var state: MockMeloServerState? {
        get { stateBox.current }
        set { stateBox.current = newValue }
    }
    private let cancelLock = NSLock()
    private var isCancelled = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let state = Self.state, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        if state.stallRequests {
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self else { return }
                self.cancelLock.lock()
                let cancelled = self.isCancelled
                self.cancelLock.unlock()
                guard !cancelled else { return }
                self.client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            }
            return
        }
        if url.host == "broken.mirror.test" {
            let response = HTTPURLResponse(url: url, statusCode: 429, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        if url.lastPathComponent == "tokens.txt" {
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: state.tokenData)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        if url.lastPathComponent == "model.bin" {
            let range = request.value(forHTTPHeaderField: "Range")
            let attempt = state.nextModelAttempt(hasRange: range != nil)
            if attempt == 1 {
                // Simulate a real mid-stream connection drop after the first chunk arrives.
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.02) { [weak self] in
                    guard let self else { return }
                    self.client?.urlProtocol(self, didLoad: state.modelData.prefix(2048))
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.02) { [weak self] in
                        guard let self else { return }
                        self.client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                    }
                }
                return
            }
            if attempt == 2, let range, range == "bytes=2048-", !state.ignoreRangeWith200 {
                let headers = ["Content-Range": "bytes 2048-\(state.modelData.count - 1)/\(state.modelData.count)"]
                let response = HTTPURLResponse(url: url, statusCode: 206, httpVersion: "HTTP/1.1", headerFields: headers)!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: state.modelData.dropFirst(2048))
                client?.urlProtocolDidFinishLoading(self)
                return
            }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: state.modelData)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        cancelLock.lock()
        isCancelled = true
        cancelLock.unlock()
    }
}

private struct HangingVoiceTransport: StreamingHTTPTransport {
    func data(for request: URLRequest) async throws -> HTTPResponse {
        try await Task.sleep(nanoseconds: 30_000_000_000)
        throw CancellationError()
    }

    func stream(for request: URLRequest) async throws -> HTTPStreamResponse {
        try await Task.sleep(nanoseconds: 30_000_000_000)
        throw CancellationError()
    }
}

private struct FailingStreamTransport: StreamingHTTPTransport {
    func data(for request: URLRequest) async throws -> HTTPResponse {
        throw URLError(.unsupportedURL)
    }

    func stream(for request: URLRequest) async throws -> HTTPStreamResponse {
        .init(
            statusCode: 200,
            headers: ["Content-Type": "audio/mpeg"],
            finalURL: try XCTUnwrap(request.url),
            expectedContentLength: 4096,
            chunks: AsyncThrowingStream { $0.finish(throwing: URLError(.networkConnectionLost)) }
        )
    }
}

private actor InterruptedVoiceTransport: StreamingHTTPTransport {
    private(set) var files: [String] = []
    private(set) var streamCount = 0

    func data(for request: URLRequest) async throws -> HTTPResponse {
        guard let url = request.url else { throw URLError(.badURL) }
        files.append(url.absoluteString)
        return .init(data: wave, statusCode: 200, headers: ["Content-Type": "audio/wav"], finalURL: url)
    }

    func stream(for request: URLRequest) async throws -> HTTPStreamResponse {
        guard let url = request.url else { throw URLError(.badURL) }
        streamCount += 1
        let data = wave
        return .init(statusCode: 200, headers: ["Content-Type": "audio/wav"], finalURL: url,
                     expectedContentLength: Int64(data.count), chunks: AsyncThrowingStream {
            $0.yield(data.prefix(48))
            $0.finish(throwing: URLError(.networkConnectionLost))
        })
    }

    // A half second of 8 kHz mono PCM. AVAudioPlayer consumes the actual file.
    static var sampleWave: Data {
        var bytes = Data()
        func append(_ value: Int, length: Int = 4) {
            for offset in 0..<length { bytes.append(UInt8(truncatingIfNeeded: value >> (8 * offset))) }
        }
        bytes.append(Data("RIFF".utf8))
        append(8036)
        bytes.append(Data("WAVEfmt ".utf8))
        append(16)
        append(1, length: 2)
        append(1, length: 2)
        append(8000)
        append(16000)
        append(2, length: 2)
        append(16, length: 2)
        bytes.append(Data("data".utf8))
        append(8000)
        bytes.append(Data(repeating: 0, count: 8000))
        return bytes
    }

    private var wave: Data { Self.sampleWave }
}

private struct StaticChapterLoader: ChapterContentLoading {
    let contents: [String: String]

    func loadContent(
        book: Book,
        chapter: BookChapter,
        source: BookSource,
        nextChapterURL: String?,
        maxPages: Int
    ) async -> ChapterContentReport {
        .init(title: chapter.title, content: contents[chapter.url] ?? "")
    }
}

private actor TestWaveTransport: StreamingHTTPTransport {
    private let stallsFirstStream: Bool
    private let wave = InterruptedVoiceTransport.sampleWave
    private(set) var requests: [String] = []
    private(set) var streamCalls = 0

    init(stallsFirstStream: Bool = false) {
        self.stallsFirstStream = stallsFirstStream
    }

    func data(for request: URLRequest) async throws -> HTTPResponse {
        guard let url = request.url else { throw URLError(.badURL) }
        requests.append(url.absoluteString)
        return .init(data: wave, statusCode: 200, headers: ["Content-Type": "audio/wav"], finalURL: url)
    }

    func stream(for request: URLRequest) async throws -> HTTPStreamResponse {
        guard let url = request.url else { throw URLError(.badURL) }
        requests.append(url.absoluteString)
        streamCalls += 1
        let audio = wave
        if stallsFirstStream && streamCalls == 1 {
            return .init(
                statusCode: 200,
                headers: ["Content-Type": "audio/wav"],
                finalURL: url,
                expectedContentLength: Int64(audio.count),
                chunks: AsyncThrowingStream { continuation in
                    let sleeper = Task {
                        try? await Task.sleep(nanoseconds: 30_000_000_000)
                        continuation.finish()
                    }
                    continuation.onTermination = { _ in sleeper.cancel() }
                }
            )
        }
        return .init(
            statusCode: 200,
            headers: ["Content-Type": "audio/wav"],
            finalURL: url,
            expectedContentLength: Int64(audio.count),
            chunks: AsyncThrowingStream {
                $0.yield(audio)
                $0.finish()
            }
        )
    }
}

extension ReaderSpeechControllerTests {
    func testBankIdentitySurvivesCastStorageAndBounds() throws {
        XCTAssertEqual(VoiceBank.allCases.map(\.count), [5, 187, 804])
        for bank in VoiceBank.allCases {
            XCTAssertEqual(VoiceBank.named(bank.tag), bank)
            XCTAssertEqual(OfflineVoice(bank: bank, speaker: -1).speaker, 0)
            let voice = OfflineVoice(bank: bank, speaker: Int.max)
            XCTAssertEqual(voice.speaker, bank.count - 1)
            let cast = CastVoice.bank(voice)
            XCTAssertEqual(try JSONDecoder().decode(CastVoice.self, from: JSONEncoder().encode(cast)), cast)
            XCTAssertEqual(bank.files.count, Set(bank.files.map(\.path)).count)
            XCTAssertTrue(bank.files.allSatisfy { $0.bytes > 0 && $0.checksum.count == 64 })
        }
    }

    /// Optional local integration test. Place the three pinned repositories under Documents/TestVoices.
    func testDownloadedBanksProduceAudioAtBothEnds() async throws {
        let root = try XCTUnwrap(FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first)
            .appendingPathComponent("TestVoices")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: root.path), "需要下载离线语音测试数据")
        for bank in VoiceBank.allCases {
            let directory = root.appendingPathComponent(bank.rawValue)
            for file in bank.files {
                let data = try Data(contentsOf: directory.appendingPathComponent(file.path), options: .mappedIfSafe)
                let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                guard digest == file.checksum else { return XCTFail("Unexpected file: \(file.path)") }
            }
            let engine = OfflineSpeechSynthesizer(directory: directory, bank: bank)
            var previous = Data()
            for speaker in [0, bank.count - 1] {
                let start = Date()
                let audio = try await engine.audio(text: "清晨，窗外传来一阵清脆的鸟鸣。", rate: 5,
                                                   followsSystemRate: true, speaker: speaker)
                let elapsed = Date().timeIntervalSince(start)
                XCTAssertEqual(audio.prefix(4), Data("RIFF".utf8))
                XCTAssertGreaterThan(audio.count, 8044)
                XCTAssertTrue(audio.dropFirst(44).contains { $0 != 0 })
                XCTAssertNotEqual(audio, previous)
                previous = audio
                let rate = audio.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 24, as: UInt32.self)) }
                print("BankCheck \(bank.title) #\(speaker + 1) \(elapsed)s for \(Double(audio.count - 44) / Double(rate * 2))s")
            }
        }
        await OfflineSpeechSynthesizer.releaseIdleModel()
    }
}
