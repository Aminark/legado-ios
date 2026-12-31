import AVFoundation
import SwiftUI

/// Only stable voice identifiers are saved. In particular an imported HTTP
/// engine's request, headers and response are never copied into the cast.
enum CastVoice: Codable, Hashable, Sendable {
    case system(String, Int)
    case edge(String)
    case http(Int64, String)
    case offline
    case bank(OfflineVoice)

    static let standard = Self.system("", 100)

    // Used when casting a new role only. Never reassign an existing speaker
    // when another chapter introduces a different pronoun.
    var cueHint: String? {
        switch self {
        case .edge(let id):
            switch EdgeSpeechVoice(rawValue: id) {
            case .xiaoxiao, .xiaoyi, .xiaobei, .xiaoni, .hiuMaan, .hiuGaai, .hsiaoChen, .hsiaoYu: return "她"
            case .yunxi, .yunyang, .yunjian, .yunxia, .wanLung, .yunJhe: return "他"
            case nil: return nil
            }
        case .system(let id, _):
            guard !id.isEmpty, let voice = AVSpeechSynthesisVoice(identifier: id) else { return nil }
            switch voice.gender {
            case .male: return "他"
            case .female: return "她"
            default: return nil
            }
        default: return nil
        }
    }

    func label(engines: [HttpTTS]) -> String {
        switch self {
        case let .system(id, pitch):
            let name = id.isEmpty ? "系统中文" : AVSpeechSynthesisVoice(identifier: id)?.name ?? "系统中文"
            return pitch == 100 ? name : "\(name) · 音调 \(pitch)%"
        case let .edge(raw): return EdgeSpeechVoice(rawValue: raw)?.name ?? "默认中文"
        case let .http(id, voice):
            let name = engines.first { $0.id == id }?.name ?? "引擎已移除"
            return voice.isEmpty ? name : "\(name) · \(voice)"
        case .offline: return OfflineSpeechSynthesizer.engineName
        case .bank(let voice): return voice.name
        }
    }
}

struct CastPart: Sendable {
    let line: DialogueScript.Line
    let voice: CastVoice
    let engine: HttpTTS?

    init(line: DialogueScript.Line, voice: CastVoice, engines: [HttpTTS]) {
        self.line = line
        self.voice = voice
        if case .http(let id, _) = voice {
            engine = engines.first { $0.id == id }
        } else { engine = nil }
    }
}

struct ReaderCastProfile: Codable, Equatable {
    typealias Role = DialogueScript.Role
    var enabled = false
    var onlineVoices = false
    var manual: [Role: CastVoice] = [:]
    var automatic: [Role: CastVoice] = [:]
    var characters: [String] = []
    var aliases: [String: String] = [:]
    var voiceHints: [String: String]?
    var corrections: [String: [Int: Role]] = [:]
    var editedChapters: [String] = []

    func voice(for role: Role) -> CastVoice {
        manual[role] ?? automatic[role] ?? .standard
    }

    mutating func correct(_ role: Role?, at position: Int, chapter: String) {
        corrections[chapter, default: [:]][position] = role
        editedChapters.removeAll { $0 == chapter }
        if corrections[chapter]?.isEmpty == true { corrections[chapter] = nil }
        else { editedChapters.append(chapter) }
        while editedChapters.count > 100 { corrections[editedChapters.removeFirst()] = nil }
    }

    mutating func allocate(names: [String], pool: [CastVoice], hints: [String: String] = [:]) {
        var known = Set(characters)
        for name in names where known.insert(name).inserted && characters.count < 256 { characters.append(name) }
        if !hints.isEmpty {
            var saved = voiceHints ?? [:]
            for (name, hint) in hints where known.contains(name) && saved[name] == nil && saved.count < 256 {
                saved[name] = hint
            }
            voiceHints = saved
        }
        guard !pool.isEmpty else { return }
        let roles: [Role] = [.narration, .dialogue] + characters.map(Role.named)
        var counts: [CastVoice: Int] = [:]
        for role in roles {
            if let choice = manual[role] ?? automatic[role] { counts[choice, default: 0] += 1 }
        }
        // Existing roles never change when another chapter introduces a new character.
        var preferred: [String: [CastVoice]] = [:]
        for role in roles where manual[role] == nil && automatic[role] == nil {
            var choices = pool
            if case .named(let name) = role, let hint = voiceHints?[name] {
                if preferred[hint] == nil {
                    let matches = pool.filter { $0.cueHint == hint }
                    preferred[hint] = matches.isEmpty ? pool : matches
                }
                choices = preferred[hint] ?? pool
            }
            guard let choice = choices.min(by: { counts[$0, default: 0] < counts[$1, default: 0] }) else { continue }
            automatic[role] = choice
            counts[choice, default: 0] += 1
        }
    }
}

@MainActor
final class ReaderCast: ObservableObject {
    typealias Role = DialogueScript.Role
    @Published private(set) var profile = ReaderCastProfile()
    @Published private(set) var script: DialogueScript?
    private let defaults: UserDefaults
    private var storageKey = ""
    private var chapterKey = ""
    private var revision = 0
    private var analysis: Task<DialogueScript, Never>?
    private var pool: [CastVoice] = []

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    private static func key(_ address: String) -> String {
        var identity = address
        // The sandbox UUID may change on installation. Keep the path below
        // Documents, including its subfolders, so equal filenames stay distinct.
        if let file = URL(string: address), file.isFileURL,
           let root = file.path.range(of: "/Documents/") {
            identity = String(file.path[root.lowerBound...])
        }
        return "reader.voiceCast.v1." + DialogueScript.digest(identity)
    }

    static func transfer(from: String, to: String, defaults: UserDefaults = .standard) {
        let source = key(from), destination = key(to)
        guard source != destination, defaults.object(forKey: destination) == nil,
              let data = defaults.data(forKey: source),
              var profile = try? JSONDecoder().decode(ReaderCastProfile.self, from: data) else { return }
        // Text offsets are specific to one edition and source.
        profile.editedChapters = []
        profile.corrections = [:]
        if let data = try? JSONEncoder().encode(profile) { defaults.set(data, forKey: destination) }
    }

    func open(_ book: Book) {
        let key = Self.key(book.bookUrl)
        guard storageKey != key else { return }
        cancelAnalysis()
        storageKey = key
        script = nil
        profile = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(ReaderCastProfile.self, from: $0) } ?? .init()
    }

    var overrides: [Int: Role] { profile.corrections[chapterKey] ?? [:] }
    var roles: [Role] {
        [.narration, .dialogue] + profile.characters.filter { profile.aliases[$0] == nil }.map(Role.named)
    }

    func cancelAnalysis() {
        analysis?.cancel()
        analysis = nil
        revision &+= 1
    }

    private func change(_ update: (inout ReaderCastProfile) -> Void) {
        var next = profile
        update(&next)
        guard next != profile else { return }
        profile = next
        if !storageKey.isEmpty, let data = try? JSONEncoder().encode(next) {
            defaults.set(data, forKey: storageKey)
        }
    }

    private func voicePool(online: Bool) -> [CastVoice] {
        if online {
            return EdgeSpeechVoice.allCases.filter { $0.locale == "zh-CN" }.map { .edge($0.rawValue) }
        }
        if pool.isEmpty {
            let voices = AVSpeechSynthesisVoice.speechVoices().filter { voice in
                guard voice.language == "zh-CN" else { return false }
                if #available(iOS 17, *) { return voice.voiceTraits.isEmpty }
                return true
            }.sorted { lhs, rhs in
                if lhs.quality != rhs.quality { return lhs.quality.rawValue > rhs.quality.rawValue }
                return lhs.identifier < rhs.identifier
            }
            // Multiple quality tiers of one recorded speaker sound alike.
            var names = Set<String>()
            let identifiers = voices.filter { names.insert($0.name).inserted }.map(\.identifier)
            let available = identifiers.isEmpty ? [""] : identifiers
            pool = [100, 112, 88, 105, 94, 120, 83].flatMap { pitch in
                available.map { CastVoice.system($0, pitch) }
            }
        }
        return pool
    }

    func setEnabled(_ enabled: Bool) { change { $0.enabled = enabled } }

    func setOnline(_ enabled: Bool) {
        let choices = voicePool(online: enabled)
        change {
            $0.onlineVoices = enabled
            $0.automatic = [:]
            $0.allocate(names: [], pool: choices)
        }
    }

    func assign(_ voice: CastVoice?, to role: Role) {
        let choices = voicePool(online: profile.onlineVoices)
        change {
            $0.manual[role] = voice
            $0.allocate(names: [], pool: choices)
        }
    }

    func correct(_ role: Role?, for cue: DialogueScript.Cue) {
        guard script != nil else { return }
        change { $0.correct(role, at: cue.id, chapter: chapterKey) }
    }

    func add(_ name: String, aliases: [String]) {
        let choices = voicePool(online: profile.onlineVoices)
        change { next in
            next.allocate(names: [name], pool: choices)
            next.aliases = next.aliases.filter { $0.value != name && $0.key != name }
            for alias in aliases.prefix(32) where !alias.isEmpty && alias != name {
                guard next.aliases[alias] == nil else { continue }
                next.aliases[alias] = name
            }
        }
        cancelAnalysis()
        script = nil
    }

    func forget(_ name: String) {
        change { next in
            next.characters.removeAll { $0 == name }
            next.aliases = next.aliases.filter { $0.value != name && $0.key != name }
            next.voiceHints?[name] = nil
            next.manual[.named(name)] = nil
            next.automatic[.named(name)] = nil
            for chapter in next.editedChapters {
                next.corrections[chapter] = next.corrections[chapter]?.filter { $0.value != .named(name) }
            }
        }
        cancelAnalysis()
        script = nil
    }

    func isPrepared(content: String, chapter: String) -> Bool {
        guard let script, script.text == content else { return false }
        return DialogueScript.digest(chapter + script.fingerprint) == chapterKey
    }

    @discardableResult
    func prepare(content: String, chapter: String) async -> Bool {
        if let script, script.text == content {
            chapterKey = DialogueScript.digest(chapter + script.fingerprint)
            return true
        }
        cancelAnalysis()
        script = nil
        let version = revision
        let names = Set(profile.characters), aliases = profile.aliases
        let work = Task.detached(priority: .userInitiated) { DialogueScript(text: content, names: names, aliases: aliases) }
        analysis = work
        let parsed = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        guard !Task.isCancelled, !work.isCancelled, version == revision else { return false }
        analysis = nil
        chapterKey = DialogueScript.digest(chapter + parsed.fingerprint)
        let newNames = parsed.cues.compactMap { cue -> String? in
            guard case .named(let name) = cue.role else { return nil }
            return name
        }
        let choices = voicePool(online: profile.onlineVoices)
        change { $0.allocate(names: newNames, pool: choices, hints: parsed.voiceHints) }
        script = parsed
        return true
    }

    func parts(range: NSRange?, engines: [HttpTTS], startAt: Int = 0) -> [CastPart] {
        guard let script else { return [] }
        let corrections = overrides
        var lines = script.lines(in: range, overrides: corrections)
        if range == nil, startAt > 0, startAt < script.text.utf16.count,
           let index = lines.lastIndex(where: { $0.offset <= startAt }), lines[index].offset < startAt {
            // Keep prior lines for the back button, but do not replay text above the viewport.
            let end = lines.indices.contains(index + 1) ? lines[index + 1].offset : script.text.utf16.count
            let tail = script.lines(in: NSRange(location: startAt, length: end - startAt), overrides: corrections)
            lines.replaceSubrange(index...index, with: tail)
        }
        return lines.map { line in
            var role = line.role
            if case let .named(alias) = role, let name = profile.aliases[alias] { role = .named(name) }
            let part = DialogueScript.Line(text: line.text, role: role, offset: line.offset, length: line.length)
            return CastPart(line: part, voice: profile.voice(for: role), engines: engines)
        }
    }
}
