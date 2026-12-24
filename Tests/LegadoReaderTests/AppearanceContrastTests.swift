import SwiftUI
import UIKit
import WebKit
import XCTest
@testable import Legado

@MainActor
final class ReaderFontStoreTests: XCTestCase {
    func testSameFilenameUsesNewFontAndLegacyContainerPathStillLoads() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent(UUID().uuidString + ".ttf")
        let file = ReaderFontStore.directory.appendingPathComponent(source.lastPathComponent)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: file)
        }
        let bundle = try XCTUnwrap(Bundle.main.url(forResource: "Readium_ReadiumNavigator", withExtension: "bundle"))
        let assets = bundle.appendingPathComponent("Assets/Static")
        let oldPath = "/previous-container/Library/Application Support/Legado/fonts/" + source.lastPathComponent
        var names: [String] = []
        for sample in ["readium-css/fonts/iAWriterDuospace-Regular.ttf", "fonts/OpenDyslexic-Regular.otf"] {
            try Data(contentsOf: assets.appendingPathComponent(sample)).write(to: source)
            let key = try ReaderFontStore.install(from: source)
            let font = try XCTUnwrap(ReaderFontStore.font(at: key, size: 20, weight: 0))
            names.append(font.fontName)
            XCTAssertEqual(ReaderFontStore.font(at: oldPath, size: 20, weight: 0)?.fontName, font.fontName)
        }
        XCTAssertNotEqual(names.first, names.last)
    }

    func testInvalidFontDoesNotOverwriteExistingFileOrLeaveNewFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: ReaderFontStore.directory, withIntermediateDirectories: true)
        let source = root.appendingPathComponent(UUID().uuidString + ".ttf")
        let target = ReaderFontStore.directory.appendingPathComponent(source.lastPathComponent)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: target)
        }
        let previous = Data("previous font bytes".utf8)
        try Data("invalid font".utf8).write(to: source)
        try previous.write(to: target)

        XCTAssertThrowsError(try ReaderFontStore.install(from: source))
        XCTAssertEqual(try Data(contentsOf: target), previous)

        try FileManager.default.removeItem(at: target)
        XCTAssertThrowsError(try ReaderFontStore.install(from: source)) { error in
            XCTAssertEqual(error as? ReaderFontError, .invalidFontFile)
            XCTAssertEqual(error.localizedDescription, ReaderFontError.invalidFontFile.errorDescription)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    func testDirectoryIsRejectedAndFontCollectionLoadsWhenAvailable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        XCTAssertThrowsError(try ReaderFontStore.install(from: root)) { error in
            XCTAssertEqual(error as? ReaderFontError, .invalidFontFile)
        }

        // Verify TrueType Collection (.ttc) support using a system collection font when present in the simulator runtime.
        let candidates = [
            "/System/Library/Fonts/Core/Avenir.ttc",
            "/System/Library/Fonts/Core/HelveticaNeue.ttc",
            "/System/Library/Fonts/LanguageSupport/PingFang.ttc"
        ]
        if let systemPath = candidates.first(where: { FileManager.default.fileExists(atPath: $0) }) {
            let source = root.appendingPathComponent(UUID().uuidString + ".ttc")
            let installedFile = ReaderFontStore.directory.appendingPathComponent(source.lastPathComponent)
            defer { try? FileManager.default.removeItem(at: installedFile) }
            try Data(contentsOf: URL(fileURLWithPath: systemPath)).write(to: source)
            let key = try ReaderFontStore.install(from: source)
            let font = try XCTUnwrap(ReaderFontStore.font(at: key, size: 20, weight: 0))
            XCTAssertFalse(font.fontName.isEmpty)
        }
    }
}

@MainActor
final class AppearanceContrastTests: XCTestCase {
    private func backgroundFixture() throws -> (defaults: UserDefaults, directory: URL) {
        let suite = "AppearanceContrastTests." + UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try FileManager.default.removeItem(at: directory)
        }
        return (try XCTUnwrap(UserDefaults(suiteName: suite)), directory)
    }

    private func photo(width: Int = 20) -> Data {
        let size = CGSize(width: width, height: 10)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).pngData { context in
            UIColor.orange.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
    }

    private var linkedSelection: ReadingPaletteSelection {
        .init(presetID: "preset2", previousDayID: "wechat", manualSlot: nil, linked: true, applicationMode: "0")
    }

    func testReaderAppearanceBackupRequiresConsentAndOnlyRestoresAllowedSettings() async throws {
        let source = try backgroundFixture()
        let target = try backgroundFixture()
        let from = ReaderBackgroundStore(defaults: source.defaults, directory: source.directory)
        let to = ReaderBackgroundStore(defaults: target.defaults, directory: target.directory)
        let preset = ReaderStylePreset.resolve("preset2")
        let day = ReaderBackgroundTarget(preset, .day)
        let night = ReaderBackgroundTarget(preset, .night)
        source.defaults.set(26.0, forKey: "textSize")
        source.defaults.set(1, forKey: "headerMode")
        source.defaults.set(false, forKey: "showFooterLine")
        source.defaults.set(11, forKey: "tipFooterRight")
        source.defaults.set("preset2", forKey: "readerTheme")
        source.defaults.set("not portable", forKey: "webdavBackupSettingsV1")
        source.defaults.set("/device/font", forKey: "textFont")
        try await from.saveImage(photo(width: 31), for: day)
        try await from.saveImage(photo(width: 41), for: night)
        from.setTextColor(.blue, for: night)
        try await to.saveImage(photo(width: 12), for: day)
        target.defaults.set(18.0, forKey: "textSize")
        target.defaults.set(true, forKey: "showFooterLine")
        target.defaults.set("local", forKey: "webdavBackupSettingsV1")
        let exported = try from.backupAppearance()
        XCTAssertNil(exported.preferences["webdavBackupSettingsV1"])
        XCTAssertNil(exported.preferences["textFont"])
        var prefs = exported.preferences
        prefs["webdavBackupSettingsV1"] = .string("should be ignored")
        prefs["paddingTop"] = .number(1e20)
        let file = source.directory.appendingPathComponent("test.legadobackup")
        try LibraryBackupArchive.write(snapshot: LibrarySnapshot(), files: [:], to: file,
            appearance: LibraryReaderAppearance(preferences: prefs, backgrounds: exported.backgrounds))
        let database = try LegadoDatabase(url: target.directory.appendingPathComponent("test.sqlite3"))
        let service = LibraryBackupService(database: database, support: target.directory)
        let prepared = try await service.prepare(file)
        let declined = try await to.restoreLibrary(prepared, using: service, includeAppearance: false)
        XCTAssertNil(declined)
        XCTAssertEqual(target.defaults.double(forKey: "textSize"), 18)
        XCTAssertEqual(ReaderBackgroundStore.load(from: try XCTUnwrap(to.file(for: day)).url)?.size.width, 12)
        XCTAssertNil(to.file(for: night))
        let warning = try await to.restoreLibrary(prepared, using: service, includeAppearance: true)
        XCTAssertNil(warning)
        XCTAssertEqual(target.defaults.double(forKey: "textSize"), 26)
        XCTAssertEqual(target.defaults.integer(forKey: "headerMode"), 1)
        XCTAssertFalse(target.defaults.bool(forKey: "showFooterLine"))
        XCTAssertEqual(target.defaults.integer(forKey: "tipFooterRight"), 11)
        XCTAssertEqual(target.defaults.string(forKey: "readerTheme"), preset.id)
        XCTAssertEqual(target.defaults.string(forKey: "webdavBackupSettingsV1"), "local")
        XCTAssertNil(target.defaults.object(forKey: "paddingTop"))
        let reopened = ReaderBackgroundStore(defaults: target.defaults, directory: target.directory)
        for store in [to, reopened] {
            XCTAssertTrue(store.isEnabled(for: preset))
            XCTAssertEqual(store.textColor(for: night), .blue)
            XCTAssertEqual(ReaderBackgroundStore.load(from: try XCTUnwrap(store.file(for: day)).url)?.size.width, 31)
            XCTAssertEqual(ReaderBackgroundStore.load(from: try XCTUnwrap(store.file(for: night)).url)?.size.width, 41)
        }
    }

    func testLegacyThemeNormalizationAndDayBackupClearsStaleNightState() async throws {
        let source = try backgroundFixture()
        let target = try backgroundFixture()
        let from = ReaderBackgroundStore(defaults: source.defaults, directory: source.directory)
        let to = ReaderBackgroundStore(defaults: target.defaults, directory: target.directory)

        target.defaults.set("night", forKey: "readerTheme")
        target.defaults.set("night", forKey: "readerManualAppearance")
        target.defaults.set(true, forKey: "linkReadingAppearance")

        let exported = try from.backupAppearance()
        XCTAssertEqual(exported.preferences["readerTheme"], .string("wechat"))
        XCTAssertEqual(exported.preferences["readerManualAppearance"], .string(""))
        XCTAssertEqual(exported.preferences["linkReadingAppearance"], .bool(false))

        let dayFile = source.directory.appendingPathComponent("day.legadobackup")
        try LibraryBackupArchive.write(snapshot: LibrarySnapshot(), files: [:], to: dayFile, appearance: exported)
        let database = try LegadoDatabase(url: target.directory.appendingPathComponent("test.sqlite3"))
        let service = LibraryBackupService(database: database, support: target.directory)
        let preparedDay = try await service.prepare(dayFile)
        let dayWarning = try await to.restoreLibrary(preparedDay, using: service, includeAppearance: true)
        XCTAssertNil(dayWarning)
        XCTAssertEqual(target.defaults.string(forKey: "readerTheme"), "wechat")
        XCTAssertEqual(target.defaults.string(forKey: "readerManualAppearance"), "")
        XCTAssertFalse(target.defaults.bool(forKey: "linkReadingAppearance"))

        let legacyFile = source.directory.appendingPathComponent("legacy.legadobackup")
        try LibraryBackupArchive.write(
            snapshot: LibrarySnapshot(),
            files: [:],
            to: legacyFile,
            appearance: LibraryReaderAppearance(
                preferences: [
                    "readerPresetBackgrounds": .object([:]),
                    "readerTheme": .string("paper")
                ],
                backgrounds: [:]
            )
        )
        let preparedLegacy = try await service.prepare(legacyFile)
        let legacyWarning = try await to.restoreLibrary(preparedLegacy, using: service, includeAppearance: true)
        XCTAssertNil(legacyWarning)
        XCTAssertEqual(target.defaults.string(forKey: "readerTheme"), "preset2")
    }

    func testInvalidBackgroundDoesNotPartiallyRestoreSettingsOrBooks() async throws {
        let fixture = try backgroundFixture()
        let store = ReaderBackgroundStore(defaults: fixture.defaults, directory: fixture.directory)
        let photoURL = fixture.directory.appendingPathComponent("bad.jpg")
        try Data("not a JPEG".utf8).write(to: photoURL)
        let appearance = LibraryReaderAppearance(
            preferences: ["readerPresetBackgrounds": .object([:]), "textSize": .number(35)],
            backgrounds: ["wechat-day.jpg": photoURL]
        )
        let file = fixture.directory.appendingPathComponent("test.legadobackup")
        var library = LibrarySnapshot()
        library.books = [Book(bookUrl: "https://example.test/book", name: "测试书籍", origin: "fixture")]
        try LibraryBackupArchive.write(snapshot: library, files: [:], to: file, appearance: appearance)
        let database = try LegadoDatabase(url: fixture.directory.appendingPathComponent("test.sqlite3"))
        let service = LibraryBackupService(database: database, support: fixture.directory)
        let backup = try await service.prepare(file)
        do {
            _ = try await store.restoreLibrary(backup, using: service, includeAppearance: true)
            XCTFail("A corrupt photo must be rejected before merging")
        } catch LibraryBackupError.invalid { }
        let before = try await service.snapshot()
        XCTAssertTrue(before.books.isEmpty)
        XCTAssertNil(fixture.defaults.object(forKey: "textSize"))
        let warning = try await store.restoreLibrary(backup, using: service, includeAppearance: false)
        XCTAssertNil(warning)
        let after = try await service.snapshot()
        XCTAssertEqual(after.books.map(\.name), ["测试书籍"])
    }

    func testBackgroundFilesAreIsolatedByPresetAndSlotAcrossReplacementRemovalAndRelaunch() async throws {
        let (defaults, directory) = try backgroundFixture()
        let store = ReaderBackgroundStore(defaults: defaults, directory: directory)
        let targets = ["preset2", "wechat"].flatMap { id in
            ReaderBackgroundSlot.allCases.map { ReaderBackgroundTarget(.resolve(id), $0) }
        }
        for (index, target) in targets.enumerated() {
            try await store.saveImage(photo(width: 12 + index), for: target)
        }
        let files = try targets.map { try XCTUnwrap(store.file(for: $0)) }
        XCTAssertEqual(Set(files.map(\.url)).count, targets.count)
        for (index, file) in files.enumerated() {
            XCTAssertEqual(ReaderBackgroundStore.load(from: file.url)?.size.width, CGFloat(12 + index))
            XCTAssertEqual(file.url.deletingLastPathComponent().deletingLastPathComponent().path, directory.path)
        }

        try await store.saveImage(photo(width: 25), for: targets[0])
        let replacement = try XCTUnwrap(store.file(for: targets[0]))
        XCTAssertNotEqual(replacement, files[0])
        XCTAssertEqual(replacement.url, files[0].url)
        do {
            try await store.saveImage(Data("invalid image".utf8), for: targets[0])
            XCTFail("Corrupt replacement succeeded")
        } catch {
            XCTAssertEqual(store.file(for: targets[0]), replacement)
        }
        try store.removeImage(for: targets[1])
        try store.removeImage(for: targets[1])
        XCTAssertFalse(FileManager.default.fileExists(atPath: files[1].url.path))

        let restored = ReaderBackgroundStore(defaults: defaults, directory: directory)
        XCTAssertNil(restored.file(for: targets[1]))
        for index in [0, 2, 3] {
            let file = try XCTUnwrap(restored.file(for: targets[index]))
            XCTAssertEqual(ReaderBackgroundStore.load(from: file.url)?.size.width, CGFloat(index == 0 ? 25 : 12 + index))
        }
    }

    func testIndependentTextColorsPersistResolveAndResetWithoutImages() throws {
        let (defaults, directory) = try backgroundFixture()
        let store = ReaderBackgroundStore(defaults: defaults, directory: directory)
        let preset = ReaderStylePreset.resolve("preset2")
        let day = ReaderBackgroundTarget(preset, .day)
        let night = ReaderBackgroundTarget(preset, .night)
        store.setTextColor(.red, for: day)
        store.setTextColor(.blue, for: night)
        store.setEnabled(true, for: preset)

        let restored = ReaderBackgroundStore(defaults: defaults, directory: directory)
        let selection = linkedSelection
        XCTAssertEqual(selection.resolve(in: .light, backgrounds: restored).foreground, .red)
        XCTAssertEqual(selection.resolve(in: .dark, backgrounds: restored).foreground, .blue)
        XCTAssertNil(restored.textColor(for: .init(.resolve("wechat"), .day)))
        XCTAssertFalse(restored.isEnabled(for: .resolve("wechat")))

        restored.setEnabled(false, for: preset)
        XCTAssertEqual(selection.resolve(in: .light, backgrounds: restored).foreground, preset.foreground)
        restored.setEnabled(true, for: preset)
        restored.setTextColor(nil, for: night)
        let reset = ReaderBackgroundStore(defaults: defaults, directory: directory)
        XCTAssertEqual(selection.resolve(in: .light, backgrounds: reset).foreground, .red)
        XCTAssertEqual(selection.resolve(in: .dark, backgrounds: reset).foreground, ReaderStylePreset.resolve("night").foreground)
        reset.setTextColor(nil, for: day)
        XCTAssertEqual(selection.resolve(in: .light, backgrounds: reset).foreground, preset.foreground)
    }

    func testLinkedSystemForcedLightForcedDarkAndEInkResolveImagesAndColorsTogether() async throws {
        let (defaults, directory) = try backgroundFixture()
        let store = ReaderBackgroundStore(defaults: defaults, directory: directory)
        let preset = ReaderStylePreset.resolve("preset2")
        for slot in ReaderBackgroundSlot.allCases {
            let target = ReaderBackgroundTarget(preset, slot)
            try await store.saveImage(photo(), for: target)
            store.setTextColor(slot == .day ? .green : .blue, for: target)
        }
        var selection = linkedSelection
        for mode in ["0", "1", "2", "3"] {
            selection.applicationMode = mode
            for scheme in [ColorScheme.light, .dark] {
                let result = selection.resolve(in: scheme, backgrounds: store)
                XCTAssertEqual(result.preset.id, preset.id)
                if mode == "3" {
                    XCTAssertNil(result.imageFile)
                    XCTAssertEqual(result.base.id, "eink")
                    XCTAssertEqual(result.base.background, ReaderStylePreset.eInk.background)
                    XCTAssertEqual(result.foreground, ReaderStylePreset.eInk.foreground)
                } else {
                    let night = mode == "2" || (mode == "0" && scheme == .dark)
                    let expected = night ? ReaderStylePreset.resolve("night") : preset
                    XCTAssertEqual(result.slot, night ? .night : .day)
                    XCTAssertEqual(result.base.id, expected.id)
                    XCTAssertEqual(result.base.background, expected.background)
                    XCTAssertEqual(result.foreground, night ? .blue : .green)
                    let file = try XCTUnwrap(store.file(for: .init(preset, night ? .night : .day)))
                    XCTAssertEqual(result.imageFile, file)
                }
            }
        }
    }

    func testNightFallsBackToSolidEvenWithADayPhotoAndAnotherPresetsNightPhoto() async throws {
        let (defaults, directory) = try backgroundFixture()
        let store = ReaderBackgroundStore(defaults: defaults, directory: directory)
        let preset = ReaderStylePreset.resolve("preset2")
        try await store.saveImage(photo(), for: .init(preset, .day))
        try await store.saveImage(photo(), for: .init(.resolve("night"), .night))
        let selection = linkedSelection
        XCTAssertNotNil(selection.resolve(in: .light, backgrounds: store).imageFile)
        let dark = selection.resolve(in: .dark, backgrounds: store)
        XCTAssertNil(dark.imageFile)
        XCTAssertEqual(dark.base.background, ReaderStylePreset.resolve("night").background)
        XCTAssertEqual(dark.foreground, ReaderStylePreset.resolve("night").foreground)

        store.setEnabled(false, for: preset)
        XCTAssertNil(selection.resolve(in: .light, backgrounds: store).imageFile)
        XCTAssertTrue(store.hasImages(for: preset))
        store.setEnabled(true, for: preset)
        XCTAssertNotNil(selection.resolve(in: .light, backgrounds: store).imageFile)
    }

    func testSwatchesAndManualNightSwitchPreservePresetOwnershipAndLinkage() async throws {
        let (defaults, directory) = try backgroundFixture()
        let store = ReaderBackgroundStore(defaults: defaults, directory: directory)
        let dayPreset = ReaderStylePreset.resolve("preset3")
        let pairedNight = ReaderBackgroundTarget(dayPreset, .night)
        let explicitNight = ReaderBackgroundTarget(.resolve("night"), .night)
        try await store.saveImage(photo(), for: pairedNight)
        try await store.saveImage(photo(), for: explicitNight)
        var selection = linkedSelection
        selection.choose(dayPreset.id, in: .dark)
        XCTAssertTrue(selection.linked)
        XCTAssertEqual(selection.resolve(in: .dark, backgrounds: store).imageFile, store.file(for: pairedNight))
        selection.toggleNight(in: .dark, backgrounds: store)
        XCTAssertFalse(selection.linked)
        XCTAssertEqual(selection.resolve(in: .dark, backgrounds: store).base.id, dayPreset.id)
        selection.toggleNight(in: .light, backgrounds: store)
        XCTAssertEqual(selection.resolve(in: .light, backgrounds: store).imageFile, store.file(for: pairedNight))

        selection.choose("night", in: .light)
        XCTAssertEqual(selection.previousDayID, dayPreset.id)
        XCTAssertEqual(selection.resolve(in: .light, backgrounds: store).imageFile, store.file(for: explicitNight))
        selection.linked = true
        XCTAssertEqual(selection.resolve(in: .light, backgrounds: store).preset.id, dayPreset.id)
        XCTAssertEqual(selection.resolve(in: .dark, backgrounds: store).preset.id, "night")
        selection.applicationMode = "2"
        selection.toggleNight(in: .dark, backgrounds: store)
        XCTAssertEqual(selection.applicationMode, "1")
        XCTAssertTrue(selection.linked)
        XCTAssertEqual(selection.resolve(in: .dark, backgrounds: store).base.id, dayPreset.id)
        selection.toggleNight(in: .light, backgrounds: store)
        XCTAssertEqual(selection.applicationMode, "2")
        XCTAssertEqual(selection.resolve(in: .light, backgrounds: store).imageFile, store.file(for: pairedNight))
        selection.choose("preset1", in: .dark)
        XCTAssertNil(selection.resolve(in: .dark, backgrounds: store).imageFile)
        selection.choose(dayPreset.id, in: .dark)
        XCTAssertEqual(selection.resolve(in: .dark, backgrounds: store).imageFile, store.file(for: pairedNight))
    }

    func testExplicitNightPresetCanUseItsOwnDaySlotOrRestoreThePreviousDayPreset() async throws {
        let (defaults, directory) = try backgroundFixture()
        let store = ReaderBackgroundStore(defaults: defaults, directory: directory)
        let previous = ReaderStylePreset.resolve("preset2")
        let night = ReaderStylePreset.resolve("night")
        let previousDay = ReaderBackgroundTarget(previous, .day)
        let customDay = ReaderBackgroundTarget(night, .day)
        try await store.saveImage(photo(), for: previousDay)
        var selection = linkedSelection
        selection.choose("night", in: .dark)
        XCTAssertEqual(selection.resolve(in: .light, backgrounds: store).imageFile, store.file(for: previousDay))

        try await store.saveImage(photo(width: 30), for: customDay)
        store.setTextColor(.green, for: customDay)
        let light = selection.resolve(in: .light, backgrounds: store)
        XCTAssertEqual(light.preset.id, night.id)
        XCTAssertEqual(light.base.id, previous.id)
        XCTAssertEqual(light.foreground, .green)
        XCTAssertEqual(light.imageFile, store.file(for: customDay))
        XCTAssertNil(selection.resolve(in: .dark, backgrounds: store).imageFile)

        selection.toggleNight(in: .dark, backgrounds: store)
        XCTAssertFalse(selection.linked)
        XCTAssertEqual(selection.resolve(in: .dark, backgrounds: store).imageFile, light.imageFile)
        selection.toggleNight(in: .light, backgrounds: store)
        XCTAssertEqual(selection.resolve(in: .light, backgrounds: store).base.id, night.id)
        selection.linked = true
        try store.removeImage(for: customDay)
        XCTAssertNil(selection.resolve(in: .light, backgrounds: store).imageFile)
        XCTAssertEqual(selection.resolve(in: .light, backgrounds: store).foreground, .green)
        store.setTextColor(nil, for: customDay)
        XCTAssertEqual(selection.resolve(in: .light, backgrounds: store).imageFile, store.file(for: previousDay))
    }

    func testLegacyDayPhotoMigratesOnceToItsPresetAndNeverBecomesANightPhoto() throws {
        let (defaults, directory) = try backgroundFixture()
        let legacy = directory.appendingPathComponent("reader-background.jpg")
        try photo().write(to: legacy)
        defaults.set("paper", forKey: "readerTheme")
        defaults.set(true, forKey: "readerUseBackgroundImage")

        let store = ReaderBackgroundStore(defaults: defaults, directory: directory)
        let selection = linkedSelection
        let migrated = try XCTUnwrap(selection.resolve(in: .light, backgrounds: store).imageFile)
        XCTAssertEqual(ReaderBackgroundStore.load(from: migrated.url)?.size.width, 20)
        XCTAssertNil(selection.resolve(in: .dark, backgrounds: store).imageFile)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        defaults.set("wechat", forKey: "readerTheme")
        let restored = ReaderBackgroundStore(defaults: defaults, directory: directory)
        XCTAssertFalse(restored.hasImages(for: .resolve("wechat")))
        XCTAssertEqual(selection.resolve(in: .light, backgrounds: restored).imageFile?.url, migrated.url)
        try restored.removeImage(for: .init(.resolve("preset2"), .day))
        XCTAssertFalse(ReaderBackgroundStore(defaults: defaults, directory: directory).hasImages(for: .resolve("preset2")))
    }

    func testLegacyNightPhotoKeepsItsNightSlotAndDisabledPreference() throws {
        let (defaults, directory) = try backgroundFixture()
        try photo().write(to: directory.appendingPathComponent("reader-background.jpg"))
        defaults.set("dark", forKey: "readerTheme")
        defaults.set(false, forKey: "readerUseBackgroundImage")
        let store = ReaderBackgroundStore(defaults: defaults, directory: directory)
        let night = ReaderStylePreset.resolve("night")
        XCTAssertNotNil(store.file(for: .init(night, .night)))
        XCTAssertNil(store.file(for: .init(night, .day)))
        XCTAssertFalse(store.isEnabled(for: night))
        XCTAssertFalse(store.hasImages(for: .resolve("wechat")))
    }

    func testInterruptedMigrationRetriesForTheOriginalPreset() throws {
        let (defaults, directory) = try backgroundFixture()
        let legacy = directory.appendingPathComponent("reader-background.jpg")
        try photo().write(to: legacy)
        defaults.set("preset3", forKey: "readerTheme")
        defaults.set(true, forKey: "readerUseBackgroundImage")
        let blockedDirectory = directory.appendingPathComponent("reader-backgrounds")
        try Data().write(to: blockedDirectory)
        let first = ReaderBackgroundStore(defaults: defaults, directory: directory)
        XCTAssertFalse(first.hasImages(for: .resolve("preset3")))
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacy.path))

        try FileManager.default.removeItem(at: blockedDirectory)
        defaults.set("night", forKey: "readerTheme")
        let retry = ReaderBackgroundStore(defaults: defaults, directory: directory)
        XCTAssertNotNil(retry.file(for: .init(.resolve("preset3"), .day)))
        XCTAssertTrue(retry.isEnabled(for: .resolve("preset3")))
        XCTAssertFalse(retry.hasImages(for: .resolve("night")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
    }

    func testHostedPaletteDropsTheDayPhotoAndLoadsOnlyTheNightSlotInADarkWindow() async throws {
        struct Frame: Equatable {
            let slot: ReaderBackgroundSlot
            let width: CGFloat?
        }
        struct Probe: View {
            var palette: ReadingPalettePreference
            let observe: (Frame) -> Void

            var body: some View {
                let appearance = palette.resolved
                let image = palette.backgroundImage
                let frame = Frame(slot: appearance.slot, width: image?.size.width)
                ReaderPaperBackground(color: appearance.base.background, image: image)
                    .onAppear { observe(frame) }
                    .onChange(of: frame, perform: observe)
                    .task(id: appearance.imageFile) { await palette.loadBackground(appearance.imageFile) }
            }
        }

        let (defaults, directory) = try backgroundFixture()
        defaults.set("preset3", forKey: "readerTheme")
        defaults.set(true, forKey: "linkReadingAppearance")
        defaults.set("0", forKey: "themeMode")
        let store = ReaderBackgroundStore(defaults: defaults, directory: directory)
        try await store.saveImage(photo(), for: .init(.resolve("preset3"), .day))
        let dayLoaded = expectation(description: "Day photo displayed")
        let nightRendered = expectation(description: "Night fallback displayed")
        let nightLoaded = expectation(description: "Night photo displayed")
        let probe = Probe(palette: ReadingPalettePreference(backgrounds: store)) { frame in
            if frame.slot == .day, frame.width == 20 { dayLoaded.fulfill() }
            if frame.slot == .night {
                switch frame.width {
                case nil: nightRendered.fulfill()
                case 30: nightLoaded.fulfill()
                default: XCTFail("The previous day's decoded photo was still visible")
                }
            }
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = .light
        window.rootViewController = UIHostingController(rootView: probe.defaultAppStorage(defaults))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        await fulfillment(of: [dayLoaded], timeout: 5)
        window.overrideUserInterfaceStyle = .dark
        window.layoutIfNeeded()
        await fulfillment(of: [nightRendered], timeout: 5)
        try await store.saveImage(photo(width: 30), for: .init(.resolve("preset3"), .night))
        await fulfillment(of: [nightLoaded], timeout: 5)
    }

    func testLoginWebViewUsesAdaptiveBackgroundBeforeContentArrives() async throws {
        var source = BookSource(bookSourceUrl: "https://appearance.invalid", bookSourceName: "外观测试")
        source.loginUrl = "about:blank"
        let controller = UIHostingController(rootView: SourceLoginView(source: source))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.overrideUserInterfaceStyle = .dark
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        func webView(in view: UIView) -> WKWebView? {
            if let view = view as? WKWebView { return view }
            return view.subviews.lazy.compactMap { webView(in: $0) }.first
        }
        window.layoutIfNeeded()
        for _ in 0..<20 {
            if webView(in: controller.view) != nil { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let web = try XCTUnwrap(webView(in: controller.view))
        XCTAssertFalse(web.isOpaque)
        for style in [UIUserInterfaceStyle.dark, .light] {
            window.overrideUserInterfaceStyle = style
            window.layoutIfNeeded()
            let traits = UITraitCollection(userInterfaceStyle: style)
            let background = try XCTUnwrap(web.backgroundColor).resolvedColor(with: traits)
            let scroll = try XCTUnwrap(web.scrollView.backgroundColor).resolvedColor(with: traits)
            if style == .dark {
                XCTAssertLessThan(luminance(background), 0.15)
                XCTAssertLessThan(luminance(scroll), 0.15)
            } else {
                XCTAssertGreaterThan(luminance(background), 0.6)
                XCTAssertGreaterThan(luminance(scroll), 0.6)
            }
        }
    }

    func testSyntaxTokensHaveReadableContrastInBaseAndElevatedAppearances() {
        let samples: [(SyntaxCodeEditor.Language, String)] = [
            (.json, #"{"title":"正文","count":12,"enabled":true,"empty":null}"#),
            (.rule, "@css:div && $.title {{key}} ##"),
            (.regex, #"\d+.*(word){2,4}"#),
            (.javascript, "// comment\nconst value = 'text'; return 123; /* comment */")
        ]
        for style in [UIUserInterfaceStyle.light, .dark] {
            for level in [UIUserInterfaceLevel.base, .elevated] {
                let traits = UITraitCollection(traitsFrom: [
                    UITraitCollection(userInterfaceStyle: style),
                    UITraitCollection(userInterfaceLevel: level)
                ])
                for (language, text) in samples {
                    let editor = SyntaxCodeEditor(text: .constant(text), language: language)
                    let view = UITextView()
                    view.overrideUserInterfaceStyle = style
                    view.text = text
                    editor.makeCoordinator().highlight(view)
                    let background = UIColor.secondarySystemGroupedBackground.resolvedColor(with: traits)
                    view.textStorage.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: view.textStorage.length)) { color, _, _ in
                        guard let color = color as? UIColor else { return XCTFail("Missing syntax color") }
                        let foreground = color.resolvedColor(with: traits)
                        let values = [luminance(foreground), luminance(background)].sorted()
                        XCTAssertGreaterThanOrEqual((values[1] + 0.05) / (values[0] + 0.05), 4.5,
                                                    "Low contrast for \(language), \(style), \(level)")
                    }
                }
            }
        }
    }

    private func luminance(_ color: UIColor) -> Double {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        XCTAssertTrue(color.getRed(&r, green: &g, blue: &b, alpha: &a))
        func linear(_ value: CGFloat) -> Double {
            let value = Double(value)
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
    }
}

@MainActor
final class LegacyTabBarRestorationTests: XCTestCase {
    private func activeWindowScene() throws -> UIWindowScene {
        try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    }

    private func findTabBar(in controller: UIViewController) -> UITabBar? {
        if let tabs = controller as? UITabBarController { return tabs.tabBar }
        for child in controller.children {
            if let found = findTabBar(in: child) { return found }
        }
        return nil
    }

    private func findNavigationController(in controller: UIViewController) -> UINavigationController? {
        if let nav = controller as? UINavigationController { return nav }
        for child in controller.children {
            if let found = findNavigationController(in: child) { return found }
        }
        return nil
    }

    func testOverlappingHiddenTabBarHandoffRestoresTabBarOnPopAndRepeat() async throws {
        struct HandoffView: View {
            @State private var stage = 0
            var body: some View {
                ZStack {
                    if stage == 0 {
                        ProgressView("正在打开…")
                            .background(ReadingHiddenTabBar())
                    } else {
                        ZStack {
                            Text("Reader")
                                .background(ReadingHiddenTabBar())
                            if stage == 2 {
                                Text("Nested EPUB")
                                    .background(ReadingHiddenTabBar())
                            }
                        }
                    }
                }
                .task {
                    try? await Task.sleep(nanoseconds: 120_000_000)
                    stage = 1
                    try? await Task.sleep(nanoseconds: 120_000_000)
                    stage = 2
                }
            }
        }

        let scene = try activeWindowScene()
        let rootVC = UIViewController()
        let nav = UINavigationController(rootViewController: rootVC)
        let tabs = UITabBarController()
        tabs.viewControllers = [nav]
        let window = UIWindow(windowScene: scene)
        window.rootViewController = tabs
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }

        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertFalse(tabs.tabBar.isHidden)

        for cycle in 0..<2 {
            let pushed = UIHostingController(rootView: HandoffView())
            nav.pushViewController(pushed, animated: false)
            try await Task.sleep(nanoseconds: 450_000_000)
            XCTAssertTrue(tabs.tabBar.isHidden, "Cycle \(cycle): tab bar should stay hidden across loading/reader/nested handoffs")

            nav.popViewController(animated: false)
            try await Task.sleep(nanoseconds: 250_000_000)
            XCTAssertFalse(tabs.tabBar.isHidden, "Cycle \(cycle): tab bar must reappear after exiting reader")
        }
    }

    func testLocalBookBookshelfReadViewHandoffRestoresTabBarAfterExit() async throws {
        let previousOverride = ReadingCompatibility.legacyUIOverrideForTesting
        ReadingCompatibility.legacyUIOverrideForTesting = true
        defer { ReadingCompatibility.legacyUIOverrideForTesting = previousOverride }

        let scene = try activeWindowScene()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let txtURL = tempDir.appendingPathComponent("本地回归测试书.txt")
        let content = "前言\n测试书籍\n\n第一章 开始\n" + String(repeating: "正文内容段落。\n", count: 80)
        try Data(content.utf8).write(to: txtURL)

        let bookLibrary = BookLibraryModel.demo(books: [])
        let sourceLibrary = SourceLibraryModel.demo(sources: [])
        let replaceRules = ReplaceRuleLibraryModel.demo()
        let readingActivity = ReadingActivityModel.demo(bookmarks: [], records: [])
        let rssLibrary = RSSLibraryModel.live()
        let ruleSubs = RuleSubscriptionModel()

        await bookLibrary.importLocalFiles([txtURL])
        let importedBook = try XCTUnwrap(bookLibrary.books.first)

        let root = RootTabView()
            .environmentObject(sourceLibrary)
            .environmentObject(bookLibrary)
            .environmentObject(replaceRules)
            .environmentObject(readingActivity)
            .environmentObject(rssLibrary)
            .environmentObject(ruleSubs)

        let host = UIHostingController(rootView: root)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }

        try await Task.sleep(nanoseconds: 400_000_000)
        let tabBar = try XCTUnwrap(findTabBar(in: host))
        let nav = try XCTUnwrap(findNavigationController(in: host))
        XCTAssertFalse(tabBar.isHidden)

        let readerHost = UIHostingController(rootView:
            BookshelfReadView(book: importedBook, source: nil, coordinator: bookLibrary.updateCoordinator)
                .environmentObject(sourceLibrary)
                .environmentObject(bookLibrary)
                .environmentObject(replaceRules)
                .environmentObject(readingActivity)
        )
        nav.pushViewController(readerHost, animated: true)
        try await Task.sleep(nanoseconds: 1_200_000_000)
        XCTAssertTrue(tabBar.isHidden, "Tab bar should be hidden while reading in legacy compatibility mode")

        nav.popViewController(animated: true)
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertFalse(tabBar.isHidden, "Tab bar must be visible after exiting a local book")
    }
}
