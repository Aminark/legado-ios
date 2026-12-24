import CoreText
import ImageIO
import SwiftUI
import UIKit

private struct ReaderPositionPreferenceKey: PreferenceKey {
    static let defaultValue: [Int: CGFloat] = [:]
    static func reduce(value: inout [Int: CGFloat], nextValue: () -> [Int: CGFloat]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

struct ReaderStylePreset: Identifiable {
    let id: String
    let name: String
    let background: UIColor
    let foreground: UIColor

    private init(id: String, name: String, background: UIColor, foreground: UIColor) {
        self.id = id
        self.name = name
        self.background = background
        self.foreground = foreground
    }

    static let legadoDefaults: [ReaderStylePreset] = [
        .init(id: "wechat", name: "微信读书", background: UIColor(hex: 0xC0EDC6), foreground: UIColor(hex: 0x0B0B0B)),
        .init(id: "preset1", name: "预设1", background: UIColor(hex: 0xFFFFFF), foreground: UIColor(hex: 0x000000)),
        .init(id: "preset2", name: "预设2", background: UIColor(hex: 0xDDC090), foreground: UIColor(hex: 0x3E3422)),
        .init(id: "preset3", name: "预设3", background: UIColor(hex: 0xC2D8AA), foreground: UIColor(hex: 0x596C44)),
        .init(id: "preset4", name: "预设4", background: UIColor(hex: 0xDBB8E2), foreground: UIColor(hex: 0x68516C)),
        .init(id: "preset5", name: "预设5", background: UIColor(hex: 0xABCEE0), foreground: UIColor(hex: 0x3D4C54)),
        .init(id: "night", name: "夜间", background: UIColor(hex: 0x000000), foreground: UIColor(hex: 0xADADAD))
    ]
    static let eInk = ReaderStylePreset(
        id: "eink",
        name: "E-Ink",
        background: UIColor(hex: 0xFFFFFF),
        foreground: UIColor(hex: 0x000000)
    )

    static func resolve(_ id: String) -> ReaderStylePreset {
        let migratedID = switch id {
        case "dark": "night"
        case "light": "preset1"
        case "paper": "preset2"
        default: id
        }
        return legadoDefaults.first(where: { $0.id == migratedID }) ?? legadoDefaults[0]
    }
}

private extension UIColor {
    convenience init(hex: UInt32) {
        self.init(
            red: CGFloat((hex >> 16) & 0xff) / 255,
            green: CGFloat((hex >> 8) & 0xff) / 255,
            blue: CGFloat(hex & 0xff) / 255,
            alpha: 1
        )
    }

    var readerRGB: UInt32? {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard getRed(&r, green: &g, blue: &b, alpha: &a) else { return nil }
        func byte(_ value: CGFloat) -> UInt32 { UInt32((min(max(value, 0), 1) * 255).rounded()) }
        return byte(r) << 16 | byte(g) << 8 | byte(b)
    }
}

enum ReaderBackgroundSlot: String, CaseIterable {
    case day, night

    var title: String { self == .day ? "日间" : "夜间" }

    func defaultStyle(for dayPreset: ReaderStylePreset) -> ReaderStylePreset {
        self == .night ? .resolve("night") : dayPreset
    }
}

struct ReaderBackgroundTarget: Hashable {
    let presetID: String
    let slot: ReaderBackgroundSlot

    // Only built-in preset IDs and slot names can become path components.
    init(_ preset: ReaderStylePreset, _ slot: ReaderBackgroundSlot) {
        self.presetID = preset.id
        self.slot = slot
    }
}

struct ReaderBackgroundFile: Equatable {
    let url: URL
    // Replacing a photo at the same path must also invalidate in-flight loads.
    let revision = UUID()
}

@MainActor
final class ReaderBackgroundStore: ObservableObject {
    static let shared = ReaderBackgroundStore()
    nonisolated static let maximumPixelSize = 2560
    private let defaults: UserDefaults
    private let directory: URL
    private static let settingsKey = "readerPresetBackgrounds"

    private struct Settings: Codable {
        var enabled = false
        var textRGB: [String: UInt32] = [:]
    }

    @Published private var settings: [String: Settings]
    @Published private var files: [ReaderBackgroundTarget: ReaderBackgroundFile] = [:]
    private var pendingImports: [ReaderBackgroundTarget: UUID] = [:]

    init(defaults: UserDefaults = .standard, directory: URL = url.deletingLastPathComponent()) {
        self.defaults = defaults
        self.directory = directory
        settings = defaults.data(forKey: Self.settingsKey).flatMap {
            try? JSONDecoder().decode([String: Settings].self, from: $0)
        } ?? [:]
        reloadBackgroundFiles()
        migrateLegacyImage()
    }

    private func reloadBackgroundFiles() {
        var found = [ReaderBackgroundTarget: ReaderBackgroundFile]()
        for preset in ReaderStylePreset.legadoDefaults {
            for slot in ReaderBackgroundSlot.allCases {
                let target = ReaderBackgroundTarget(preset, slot)
                let url = fileURL(for: target)
                if FileManager.default.fileExists(atPath: url.path) {
                    found[target] = ReaderBackgroundFile(url: url)
                }
            }
        }
        files = found
    }

    nonisolated static var url: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Legado/reader-background.jpg")
    }

    nonisolated static func load(from source: URL = url) -> UIImage? {
        guard let data = try? Data(contentsOf: source, options: .mappedIfSafe) else { return nil }
        return try? downsample(data)
    }

    nonisolated static func save(_ data: Data, to target: URL = url) throws -> UIImage {
        let (image, jpeg) = try prepare(data)
        try write(jpeg, to: target)
        return image
    }

    private nonisolated static func prepare(_ data: Data) throws -> (image: UIImage, jpeg: Data) {
        let image = try downsample(data)
        guard let encoded = image.jpegData(compressionQuality: 0.9) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return (image, encoded)
    }

    private nonisolated static func write(_ jpeg: Data, to target: URL) throws {
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try jpeg.write(to: target, options: .atomic)
    }

    private nonisolated static func downsample(_ data: Data) throws -> UIImage {
        // Decode only the size used by the reader, including backgrounds saved
        // by older versions. Full-resolution camera photos can exhaust memory.
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize
              ] as CFDictionary) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return UIImage(cgImage: image)
    }

    func file(for target: ReaderBackgroundTarget) -> ReaderBackgroundFile? { files[target] }

    func hasImages(for preset: ReaderStylePreset) -> Bool {
        ReaderBackgroundSlot.allCases.contains { files[ReaderBackgroundTarget(preset, $0)] != nil }
    }

    func isEnabled(for preset: ReaderStylePreset) -> Bool { settings[preset.id]?.enabled == true }

    func setEnabled(_ enabled: Bool, for preset: ReaderStylePreset) {
        settings[preset.id, default: Settings()].enabled = enabled
        persistSettings()
    }

    func textColor(for target: ReaderBackgroundTarget) -> UIColor? {
        settings[target.presetID]?.textRGB[target.slot.rawValue].map(UIColor.init(hex:))
    }

    func setTextColor(_ color: UIColor?, for target: ReaderBackgroundTarget) {
        settings[target.presetID, default: Settings()].textRGB[target.slot.rawValue] = color?.readerRGB
        persistSettings()
    }

    func saveImage(_ data: Data, for target: ReaderBackgroundTarget) async throws {
        let request = UUID()
        pendingImports[target] = request
        defer { if pendingImports[target] == request { pendingImports[target] = nil } }
        let jpeg = try await Task.detached(priority: .userInitiated) { try Self.prepare(data).jpeg }.value
        try Task.checkCancellation()
        guard pendingImports[target] == request else { throw CancellationError() }
        let url = fileURL(for: target)
        try Self.write(jpeg, to: url)
        files[target] = ReaderBackgroundFile(url: url)
        settings[target.presetID, default: Settings()].enabled = true
        persistSettings()
    }

    func removeImage(for target: ReaderBackgroundTarget) throws {
        pendingImports[target] = nil
        guard let file = files[target] else { return }
        do { try FileManager.default.removeItem(at: file.url) }
        catch CocoaError.fileNoSuchFile { /* Already removed from disk. */ }
        files[target] = nil
    }

    private func fileURL(for target: ReaderBackgroundTarget) -> URL {
        directory.appendingPathComponent("reader-backgrounds", isDirectory: true)
            .appendingPathComponent("\(target.presetID)-\(target.slot.rawValue).jpg")
    }

    private func persistSettings() {
        if let data = try? JSONEncoder().encode(settings) { defaults.set(data, forKey: Self.settingsKey) }
    }

    // Use the same allowlist on export and restore. Device paths, account details,
    // cloud folder bookmarks and unrelated defaults must never cross this boundary.
    private static let numberRanges: [String: ClosedRange<Double>] = [
        "textSize": 5...50, "letterSpacing": -0.5...0.5, "lineSpacingExtra": 0...50, "paragraphSpacing": 0...50,
        "titleSize": -10...30, "titleTopSpacing": 0...100, "titleBottomSpacing": 0...100,
        "paddingLeft": 0...100, "paddingRight": 0...100, "paddingTop": 0...100, "paddingBottom": 0...100,
        "headerPaddingLeft": 0...100, "headerPaddingRight": 0...100, "headerPaddingTop": 0...100, "headerPaddingBottom": 0...100,
        "footerPaddingLeft": 0...100, "footerPaddingRight": 0...100, "footerPaddingTop": 0...100, "footerPaddingBottom": 0...100
    ]
    private static let integerRanges: [String: ClosedRange<Int>] = [
        "textBold": 0...2, "titleMode": 0...2, "underlineMode": 0...2, "pageAnim": 0...4,
        "headerMode": 0...2, "footerMode": 0...1, "tipHeaderLeft": 0...11, "tipHeaderMiddle": 0...11,
        "tipHeaderRight": 0...11, "tipFooterLeft": 0...11, "tipFooterMiddle": 0...11, "tipFooterRight": 0...11
    ]
    private static let flagKeys = ["readerFullJustify", "showHeaderLine", "showFooterLine", "linkReadingAppearance",
                                   "readerHideStatusBar", "showBookshelfUnreadCount"]
    private static let stringKeys = ["readerTheme", "readerPreviousDayTheme", "readerManualAppearance",
                                     "readerPageLayoutMode", "paragraphIndent"]

    private static func filteredPreferences(_ input: [String: JSONValue]) -> [String: JSONValue] {
        var result = [String: JSONValue]()
        for (key, range) in numberRanges {
            if case let .number(value) = input[key], range.contains(value) { result[key] = .number(value) }
        }
        for (key, range) in integerRanges {
            if case let .number(value) = input[key], let integer = Int(exactly: value), range.contains(integer) {
                result[key] = .number(value)
            }
        }
        for key in flagKeys {
            if case .bool = input[key] { result[key] = input[key] }
        }
        for key in stringKeys {
            guard case let .string(value) = input[key] else { continue }
            var normalized = value
            switch key {
            case "readerTheme", "readerPreviousDayTheme":
                let migrated = switch value {
                case "dark": "night"
                case "light": "preset1"
                case "paper": "preset2"
                default: value
                }
                guard ReaderStylePreset.legadoDefaults.contains(where: { $0.id == migrated }) else { continue }
                normalized = migrated
            case "readerManualAppearance":
                guard value.isEmpty || ReaderBackgroundSlot(rawValue: value) != nil else { continue }
            case "readerPageLayoutMode":
                guard ReaderPageLayoutMode(rawValue: value) != nil else { continue }
            case "paragraphIndent":
                guard value.utf8.count <= 128 else { continue }
            default: continue
            }
            result[key] = .string(normalized)
        }
        return result
    }

    func backupAppearance() throws -> LibraryReaderAppearance {
        let keys = Array(Self.numberRanges.keys) + Array(Self.integerRanges.keys) + Self.flagKeys + Self.stringKeys
        var preferences = Self.filteredPreferences(Dictionary(uniqueKeysWithValues: keys.map {
            ($0, JSONValue.bridge(defaults.object(forKey: $0)))
        }))
        // Ensure active day/night appearance mode travels even when left at default
        // so restoring a day backup onto a night-mode device clears stale night state.
        if preferences["readerTheme"] == nil { preferences["readerTheme"] = .string("wechat") }
        if preferences["readerManualAppearance"] == nil { preferences["readerManualAppearance"] = .string("") }
        if preferences["linkReadingAppearance"] == nil { preferences["linkReadingAppearance"] = .bool(false) }
        preferences[Self.settingsKey] = try JSONValue.decode(data: JSONEncoder().encode(settings))
        var backgrounds = [String: URL]()
        for file in files.values { backgrounds[file.url.lastPathComponent] = file.url }
        return LibraryReaderAppearance(preferences: preferences, backgrounds: backgrounds)
    }

    /// Validate and stage the photos before touching either the database or live settings.
    /// Only matching slots are replaced. A failed library merge discards the staged files.
    func restoreLibrary(_ backup: PreparedLibraryBackup, using service: LibraryBackupService,
                        includeAppearance: Bool) async throws -> String? {
        guard includeAppearance, backup.manifest.includesReaderAppearance else {
            try await service.restore(backup)
            return nil
        }
        let preferences = backup.manifest.snapshot.preferences
        guard let rawSettings = preferences[Self.settingsKey],
              let presets = try? JSONDecoder().decode([String: Settings].self, from: JSONEncoder().encode(rawSettings)),
              presets.allSatisfy({ id, preset in
                  ReaderStylePreset.legadoDefaults.contains { $0.id == id }
                      && preset.textRGB.allSatisfy { ReaderBackgroundSlot(rawValue: $0.key) != nil && $0.value <= 0xffffff }
              }) else { throw LibraryBackupError.invalid("阅读配色设置无效") }

        let images = backup.manifest.attachments.filter { $0.path.hasPrefix("backgrounds/") }
        let manager = FileManager.default
        let live = directory.appendingPathComponent("reader-backgrounds", isDirectory: true)
        let staging = directory.appendingPathComponent(".reader-restore-" + UUID().uuidString, isDirectory: true)
        defer { try? manager.removeItem(at: staging) }
        if !images.isEmpty {
            try await Task.detached(priority: .userInitiated) {
                let manager = FileManager.default
                if manager.fileExists(atPath: live.path) {
                    try manager.copyItem(at: live, to: staging)
                } else {
                    try manager.createDirectory(at: staging, withIntermediateDirectories: true)
                }
                for file in images {
                    let url = backup.directory.appendingPathComponent(file.path)
                    let data = try Data(contentsOf: url, options: .mappedIfSafe)
                    guard data.starts(with: [0xff, 0xd8, 0xff]), (try? Self.downsample(data)) != nil else {
                        throw LibraryBackupError.invalid("阅读背景图片无效")
                    }
                    try data.write(to: staging.appendingPathComponent(url.lastPathComponent), options: .atomic)
                }
            }.value
        }
        try Task.checkCancellation()
        try await service.restore(backup)
        if !images.isEmpty {
            do {
                if manager.fileExists(atPath: live.path) {
                    _ = try manager.replaceItemAt(live, withItemAt: staging)
                } else {
                    try manager.moveItem(at: staging, to: live)
                }
            } catch {
                return "书库已合并，阅读外观未恢复。\(error.localizedDescription)"
            }
            pendingImports.removeAll()
            reloadBackgroundFiles()
        }
        settings.merge(presets) { _, restored in restored }
        persistSettings()
        for (key, value) in Self.filteredPreferences(preferences) {
            if case let .number(number) = value, Self.integerRanges[key] != nil {
                defaults.set(Int(number), forKey: key)
            } else {
                defaults.set(value.foundationObject, forKey: key)
            }
        }
        return nil
    }

    private func migrateLegacyImage() {
        let legacy = directory.appendingPathComponent("reader-background.jpg")
        guard FileManager.default.fileExists(atPath: legacy.path) else { return }
        // Pin the destination in case the import needs to retry after a preset change.
        let ownerKey = "readerLegacyBackgroundPreset"
        let preset = ReaderStylePreset.resolve(defaults.string(forKey: ownerKey) ?? defaults.string(forKey: "readerTheme") ?? "wechat")
        defaults.set(preset.id, forKey: ownerKey)
        let target = ReaderBackgroundTarget(preset, preset.id == "night" ? .night : .day)
        do {
            if files[target] == nil {
                let url = fileURL(for: target)
                _ = try Self.save(Data(contentsOf: legacy, options: .mappedIfSafe), to: url)
                files[target] = ReaderBackgroundFile(url: url)
            }
            if settings[preset.id] == nil {
                setEnabled(defaults.bool(forKey: "readerUseBackgroundImage"), for: preset)
            }
            try FileManager.default.removeItem(at: legacy)
            defaults.removeObject(forKey: "readerUseBackgroundImage")
            defaults.removeObject(forKey: ownerKey)
        } catch {
            // Keep the original available for another attempt on the next launch.
        }
    }
}

enum ReaderFontError: LocalizedError, Equatable {
    case invalidFontFile

    var errorDescription: String? {
        switch self {
        case .invalidFontFile:
            "所选文件不是有效的字体文件，请选择 .ttf、.otf 或 .ttc 字体文件。"
        }
    }
}

enum ReaderFontStore {
    static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Legado/fonts", isDirectory: true)
    }

    static func install(from source: URL) throws -> String {
        let file = SecurityScopedImportURL(url: source)
        guard !file.isDirectory else { throw ReaderFontError.invalidFontFile }
        let data = try file.readData()
        return try install(data: data, filename: source.lastPathComponent, sourceURL: source)
    }

    static func install(data: Data, filename: String, sourceURL: URL? = nil) throws -> String {
        let trimmedName = URL(fileURLWithPath: filename).lastPathComponent
        guard !trimmedName.isEmpty, trimmedName != "/",
              font(data: data, size: 20, weight: 0) != nil else {
            throw ReaderFontError.invalidFontFile
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent(trimmedName)
        if target != sourceURL {
            try data.write(to: target, options: .atomic)
        }
        return target.lastPathComponent
    }

    static func font(at path: String, size: CGFloat, weight: Int) -> UIFont? {
        guard !path.isEmpty else { return nil }
        // Older versions saved the absolute sandbox path. Resolve managed fonts
        // against the current container, including after an app update or restore.
        let url = directory.appendingPathComponent(URL(fileURLWithPath: path).lastPathComponent)
        if let provider = CGDataProvider(url: url as CFURL),
           let graphicsFont = CGFont(provider) {
            return styledFont(from: CTFontCreateWithGraphicsFont(graphicsFont, size, nil, nil) as UIFont, size: size, weight: weight)
        }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return collectionFont(from: data, size: size, weight: weight)
    }

    private static func font(data: Data, size: CGFloat, weight: Int) -> UIFont? {
        if let provider = CGDataProvider(data: data as CFData),
           let graphicsFont = CGFont(provider) {
            return styledFont(from: CTFontCreateWithGraphicsFont(graphicsFont, size, nil, nil) as UIFont, size: size, weight: weight)
        }
        return collectionFont(from: data, size: size, weight: weight)
    }

    private static func collectionFont(from data: Data, size: CGFloat, weight: Int) -> UIFont? {
        guard let descriptors = CTFontManagerCreateFontDescriptorsFromData(data as CFData) as? [CTFontDescriptor],
              let first = descriptors.first else { return nil }
        let base = CTFontCreateWithFontDescriptor(first, size, nil) as UIFont
        return styledFont(from: base, size: size, weight: weight)
    }

    private static func styledFont(from base: UIFont, size: CGFloat, weight: Int) -> UIFont {
        // Use the selected face even when its PostScript name matches an installed font.
        if weight == 1,
           let descriptor = base.fontDescriptor.withSymbolicTraits(.traitBold) {
            return UIFont(descriptor: descriptor, size: size)
        }
        if weight == 2 {
            let descriptor = base.fontDescriptor.addingAttributes([
                .traits: [UIFontDescriptor.TraitKey.weight: UIFont.Weight.light.rawValue]
            ])
            return UIFont(descriptor: descriptor, size: size)
        }
        return base
    }
}

struct ResolvedReadingPalette {
    let preset: ReaderStylePreset
    let slot: ReaderBackgroundSlot
    let base: ReaderStylePreset
    let foreground: UIColor
    let imageFile: ReaderBackgroundFile?
}

struct ReadingPaletteSelection {
    var presetID: String
    var previousDayID: String
    var manualSlot: ReaderBackgroundSlot?
    var linked: Bool
    var applicationMode: String

    private var preset: ReaderStylePreset { .resolve(presetID) }

    var defaultDayPreset: ReaderStylePreset {
        if preset.id != "night" { return preset }
        let previous = ReaderStylePreset.resolve(previousDayID)
        return previous.id == "night" ? .resolve("wechat") : previous
    }

    private func activeSlot(in scheme: ColorScheme) -> ReaderBackgroundSlot {
        if linked && applicationMode != "3" {
            return applicationMode == "2" || (applicationMode == "0" && scheme == .dark) ? .night : .day
        }
        return manualSlot ?? (preset.id == "night" ? .night : .day)
    }

    @MainActor
    private func owner(for slot: ReaderBackgroundSlot, backgrounds: ReaderBackgroundStore) -> ReaderStylePreset {
        guard preset.id == "night", slot == .day else { return preset }
        // An explicit night preset can supply its own day slot. Otherwise restore
        // the remembered day preset, including that preset's custom settings.
        let day = ReaderBackgroundTarget(preset, .day)
        if backgrounds.isEnabled(for: preset), backgrounds.file(for: day) != nil || backgrounds.textColor(for: day) != nil {
            return preset
        }
        return defaultDayPreset
    }

    @MainActor
    func resolve(in scheme: ColorScheme, backgrounds: ReaderBackgroundStore) -> ResolvedReadingPalette {
        let slot = activeSlot(in: scheme)
        let activePreset = owner(for: slot, backgrounds: backgrounds)
        let base = applicationMode == "3" ? ReaderStylePreset.eInk : slot.defaultStyle(for: defaultDayPreset)
        let target = ReaderBackgroundTarget(activePreset, slot)
        let customized = applicationMode != "3" && backgrounds.isEnabled(for: activePreset)
        return ResolvedReadingPalette(
            preset: activePreset, slot: slot, base: base,
            foreground: customized ? (backgrounds.textColor(for: target) ?? base.foreground) : base.foreground,
            imageFile: customized ? backgrounds.file(for: target) : nil
        )
    }

    mutating func choose(_ id: String, in scheme: ColorScheme) {
        let chosen = ReaderStylePreset.resolve(id)
        select(chosen)
        manualSlot = nil
        // Day swatches select a pair and continue following the linked appearance.
        if chosen.id == "night" { requestNight(true, in: scheme) }
    }

    @MainActor
    mutating func toggleNight(in scheme: ColorScheme, backgrounds: ReaderBackgroundStore) {
        guard applicationMode != "3" else { return }
        let next: ReaderBackgroundSlot = activeSlot(in: scheme) == .day ? .night : .day
        select(owner(for: .day, backgrounds: backgrounds))
        manualSlot = next
        requestNight(next == .night, in: scheme)
    }

    private mutating func select(_ chosen: ReaderStylePreset) {
        if chosen.id != "night" { previousDayID = chosen.id }
        else if preset.id != "night" { previousDayID = preset.id }
        presetID = chosen.id
    }

    private mutating func requestNight(_ night: Bool, in scheme: ColorScheme) {
        guard linked else { return }
        if applicationMode == "0" {
            if night != (scheme == .dark) { linked = false }
        } else if applicationMode != "3" {
            applicationMode = night ? "2" : "1"
        }
    }
}

@MainActor
struct ReadingPalettePreference: DynamicProperty {
    @Environment(\.colorScheme) private var systemAppearance
    @AppStorage("themeMode") private var applicationMode = "0"
    @AppStorage("readerTheme") private var preset = "wechat"
    @AppStorage("readerPreviousDayTheme") private var savedDay = "wechat"
    @AppStorage("readerManualAppearance") private var manualSlot = ""
    @AppStorage("linkReadingAppearance") var linked = false
    @ObservedObject var backgrounds: ReaderBackgroundStore
    @State private var loaded: (file: ReaderBackgroundFile, image: UIImage)?

    init(backgrounds: ReaderBackgroundStore = .shared) {
        self.backgrounds = backgrounds
    }

    private var selection: ReadingPaletteSelection {
        get {
            ReadingPaletteSelection(presetID: preset, previousDayID: savedDay, manualSlot: ReaderBackgroundSlot(rawValue: manualSlot),
                                    linked: linked, applicationMode: applicationMode)
        }
        nonmutating set {
            preset = newValue.presetID
            savedDay = newValue.previousDayID
            manualSlot = newValue.manualSlot?.rawValue ?? ""
            linked = newValue.linked
            applicationMode = newValue.applicationMode
        }
    }

    var resolved: ResolvedReadingPalette { selection.resolve(in: systemAppearance, backgrounds: backgrounds) }
    var defaultDayPreset: ReaderStylePreset { selection.defaultDayPreset }
    func choose(_ id: String) { selection.choose(id, in: systemAppearance) }
    func toggleNight() { selection.toggleNight(in: systemAppearance, backgrounds: backgrounds) }

    var backgroundImage: UIImage? {
        guard let loaded, loaded.file == resolved.imageFile else { return nil }
        return loaded.image
    }

    func loadBackground(_ file: ReaderBackgroundFile?) async {
        guard !Task.isCancelled else { return }
        guard let file else { loaded = nil; return }
        guard loaded?.file != file else { return }
        let image = await Task.detached(priority: .userInitiated) { ReaderBackgroundStore.load(from: file.url) }.value
        guard !Task.isCancelled else { return }
        loaded = image.map { (file, $0) }
    }
}
