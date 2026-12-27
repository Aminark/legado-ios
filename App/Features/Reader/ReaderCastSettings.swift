import AVFoundation
import SwiftUI

enum CastStyle {
    static let tint = adaptive(0x116F64, 0x72DACA)
    static let paper = adaptive(0xF4F6F5, 0x17191A)
    static let muted = adaptive(0x5E6D6A, 0xB2C2BF)
    static let gold = adaptive(0x946024, 0xF3C178)
    private static let colors = [
        adaptive(0xA0474D, 0xF8A5A4), adaptive(0x445F9B, 0xABC2FF),
        adaptive(0x785194, 0xD7ADF4), adaptive(0x256C85, 0x85D5F2),
        adaptive(0x97552A, 0xFFC294), adaptive(0x62752E, 0xC0D983)
    ]

    static func color(_ role: DialogueScript.Role) -> Color {
        switch role {
        case .narration: return tint
        case .dialogue: return gold
        case .named(let name):
            // Stable across launches, book edits and reordering.
            let value = name.utf8.reduce(0) { ($0 &* 31) &+ Int($1) }
            return colors[Int(value.magnitude % UInt(colors.count))]
        }
    }

    private static func adaptive(_ light: Int, _ dark: Int) -> Color {
        Color(uiColor: UIColor { traits in
            let value = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat(value >> 16) / 255, green: CGFloat(value >> 8 & 255) / 255,
                           blue: CGFloat(value & 255) / 255, alpha: 1)
        })
    }
}

struct CastAvatar: View {
    let role: DialogueScript.Role
    let size: CGFloat

    var body: some View {
        let ink = CastStyle.color(role)
        ZStack {
            Circle().fill(ink.opacity(0.12))
            switch role {
            case .narration: Image(systemName: "waveform").font(.system(size: size * 0.48, weight: .medium))
            case .dialogue: Image(systemName: "ellipsis.bubble").font(.system(size: size * 0.46, weight: .medium))
            case .named(let name): Text(String(name.prefix(1))).font(.system(size: size * 0.45, weight: .semibold, design: .serif))
            }
        }
        .foregroundStyle(ink)
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

private struct CastWaveform: View {
    var body: some View {
        Canvas { context, size in
            let count = max(1, Int(size.width / 4))
            for i in 0...count {
                let t = Double(i) / Double(count)
                let level: Double = 0.46 + 0.28 * sin(t * 36) + 0.26 * cos(t * 89)
                let distance = (t - 0.65) * 6.0
                let amplitude = CGFloat(2.0 + (5.0 + 26.0 * exp(-distance * distance)) * level)
                let bar = CGRect(x: CGFloat(i) * 4, y: size.height - amplitude, width: 2, height: amplitude + 1)
                let color = Color.mint.opacity(0.23 + 0.2 * t)
                context.fill(Path(roundedRect: bar, cornerRadius: 1), with: .color(color))
            }
        }
    }
}

private struct CastBookHeader: View {
    let book: String
    let summary: String
    @Binding var enabled: Bool

    var body: some View {
        Toggle(isOn: $enabled) {
            VStack(alignment: .leading, spacing: 8) {
                Label(book.isEmpty ? "本书" : book, systemImage: "book.closed.fill")
                    .font(.headline).lineLimit(2)
                Text(summary).font(.subheadline).foregroundStyle(.white.opacity(0.86)).lineLimit(2)
            }
        }
        .toggleStyle(.switch)
        .tint(Color(red: 0.12, green: 0.72, blue: 0.56))
        .accessibilityIdentifier("cast.enabled")
        .accessibilityLabel("本书使用多人朗读")
        .foregroundStyle(.white)
        .padding(.horizontal, 19)
        .padding(.top, 18).padding(.bottom, 25)
        .background {
            LinearGradient(colors: [Color(red: 0.06, green: 0.24, blue: 0.24),
                                    Color(red: 0.09, green: 0.38, blue: 0.34)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
                .overlay {
                    CastWaveform().allowsHitTesting(false)
                }
        }
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}

struct ReaderCastSettings: View {
    typealias Role = DialogueScript.Role
    @ObservedObject var cast: ReaderCast
    let book: String
    let chapter: String
    let content: String
    let currentOffset: Int?
    let engines: [HttpTTS]
    let offlineInstalled: Bool
    let rate: Int
    let followSystem: Bool
    let onClose: (Bool) -> Void
    @StateObject private var sample = ReaderSpeechController(preview: true)
    @State private var initial: ReaderCastProfile?
    @State private var adding = false
    @State private var entry = ""
    @State private var tab = 0
    @State private var preparing = false
    @State private var refresh = 0
    @State private var unresolvedOnly = false
    @State private var suggestions: [Int: String] = [:]
    @State private var request: Task<Void, Never>?
    @State private var message: String?
    @State private var showHelp = false
    @State private var search = ""
    @State private var previewCue: Int?
    @State private var counts: [Role: Int] = [:]
    @FocusState private var entering: Bool
    @Environment(\.dismiss) private var dismiss

    private var summary: String {
        if !cast.profile.enabled { return "开启后，为旁白和人物分别配音" }
        if preparing { return "正在识别本章人物…" }
        let lines = counts.values.reduce(0, +) - (counts[.narration] ?? 0)
        let names = counts.keys.filter { if case .named = $0 { return true }; return false }.count
        if lines == 0 { return "本章暂无对白" }
        return "本章 \(names) 位角色  ·  \(lines) 句对白"
    }

    private var currentCue: DialogueScript.Cue? {
        guard let currentOffset else { return nil }
        return cast.script?.cues.first { NSLocationInRange(currentOffset, $0.range) }
    }

    var body: some View {
        ReadingNavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    CastBookHeader(book: book, summary: summary, enabled: Binding(
                        get: { cast.profile.enabled }, set: { cast.setEnabled($0) }
                    ))
                    .padding(.top, 12).padding(.bottom, 6)
                    if cast.profile.enabled {
                        Section {
                            if preparing {
                                ProgressView().frame(maxWidth: .infinity).padding()
                            } else if tab == 0 {
                                casting
                            } else if let script = cast.script {
                                review(script)
                            }
                        } header: { tabs }
                    } else {
                        introduction
                    }
                }
                .frame(maxWidth: 640)
                .padding(.horizontal, 16).padding(.bottom, 30)
                .frame(maxWidth: .infinity)
            }
            .background(CastStyle.paper.ignoresSafeArea())
            .navigationTitle("多人朗读")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { showHelp = true } label: {
                        Image(systemName: "questionmark.circle").accessibilityLabel("多人朗读帮助")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }.font(.body.weight(.semibold))
                }
            }
            .alert("多人朗读", isPresented: $showHelp) {
                Button("知道了", role: .cancel) {}
            } message: {
                Text("角色和音色按书保存在本机。轻点角色换声或设置别名，点播放键试听。在「本章台词」中点说话人可改正归属。\n\n系统和离线声音在本机合成，使用在线声音会把对应台词发给所选服务。")
            }
        }
        .tint(CastStyle.tint)
        .onAppear {
            if initial == nil { initial = cast.profile }
            sample.configure(followsSystemRate: followSystem, speechRate: rate, readByPage: false)
        }
        .onDisappear {
            sample.stop()
            request?.cancel()
            onClose(initial != cast.profile)
        }
        .onChange(of: tab) { _ in sample.stop(); entering = false }
        .onChange(of: cast.overrides) { _ in recount() }
        .task(id: "\(cast.profile.enabled)-\(refresh)") {
            sample.stop()
            request?.cancel()
            request = nil
            suggestions = [:]
            message = nil
            preparing = cast.profile.enabled
            guard cast.profile.enabled else {
                tab = 0
                unresolvedOnly = false
                return
            }
            _ = await cast.prepare(content: content, chapter: chapter)
            guard !Task.isCancelled else { return }
            recount()
            preparing = false
        }
    }

    private func recount() {
        let edits = cast.overrides
        counts = (cast.script?.cues ?? []).reduce(into: [:]) { result, cue in
            result[edits[cue.id] ?? cue.role, default: 0] += 1
        }
    }

    private var tabs: some View {
        VStack(spacing: 0) {
            Picker("分角色朗读", selection: $tab) {
                Text("角色与音色").tag(0)
                Text("本章台词").tag(1)
            }
            .pickerStyle(.segmented)
            .padding(.vertical, 12)
            if let message = sample.errorMessage ?? sample.playbackNotice {
                Text(message).foregroundStyle(CastStyle.muted).font(.footnote).padding(.bottom, 8)
            }
        }.background(CastStyle.paper)
    }


    private var introduction: some View {
        let lines = [
            DialogueScript.Line(text: "小船靠岸时，天刚刚亮。", role: .narration, offset: 0),
            DialogueScript.Line(text: "“前面就是你说的那座桥吗？”", role: .named("林秋"), offset: 1),
            DialogueScript.Line(text: "“对，过了桥就到家了。”", role: .named("叶青"), offset: 2)
        ]
        return VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("听一段示例").font(.headline)
                Spacer()
                Button {
                    if sample.hasActivePlayback { sample.stop(); return }
                    let pitches = [100, 115, 85]
                    let parts = zip(lines, pitches).map { CastPart(line: $0, voice: .system("", $1), engines: []) }
                    sample.speakCast(parts, from: 0, continues: false)
                } label: {
                    Label(sample.hasActivePlayback ? "停止" : "试听",
                          systemImage: sample.hasActivePlayback ? "stop.fill" : "play.fill")
                        .font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 16).padding(.vertical, 9)
                        .background(Color(red: 0.07, green: 0.43, blue: 0.38), in: Capsule())
                }
            }
            VStack(spacing: 0) {
                ForEach(lines, id: \.offset) { line in
                    let active = sample.speaker == line.role.label
                    HStack(alignment: .top, spacing: 12) {
                        CastAvatar(role: line.role, size: 36)
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Text(line.role.label).font(.subheadline.bold())
                                if active { Image(systemName: "waveform").font(.caption) }
                            }.foregroundStyle(CastStyle.color(line.role))
                            Text(line.text).font(.body)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(16)
                    .background(CastStyle.color(line.role).opacity(active ? 0.1 : 0))
                }
            }
            .background(ReadingTheme.surface, in: RoundedRectangle(cornerRadius: 18))
            Label("示例使用系统声音，不会修改本书设置。", systemImage: "iphone")
                .font(.footnote).foregroundStyle(CastStyle.muted)
        }.padding(.top, 16)
    }

    private var visibleCharacters: [Role] {
        let names = cast.roles.dropFirst(2).filter { role in
            search.isEmpty || role.label.localizedCaseInsensitiveContains(search)
                || cast.profile.aliases.contains { $0.value == role.label && $0.key.localizedCaseInsensitiveContains(search) }
        }
        return names.filter { counts[$0] != nil } + names.filter { counts[$0] == nil }
    }

    @ViewBuilder private var casting: some View {
        if let cue = currentCue, let script = cast.script {
            VStack(alignment: .leading, spacing: 6) {
                Label("刚才读到", systemImage: "waveform").font(.subheadline.weight(.medium))
                    .foregroundStyle(CastStyle.tint).padding(.horizontal, 2)
                cueRow(cue, script: script, compact: true)
                    .background(ReadingTheme.surface, in: RoundedRectangle(cornerRadius: 16))
            }.padding(.bottom, 16)
        }
        HStack {
            Text("默认配音").font(.headline)
            Spacer()
            Menu {
                Button { changePool(false) } label: {
                    Label("系统声音", systemImage: cast.profile.onlineVoices ? "iphone" : "checkmark")
                }
                Button { changePool(true) } label: {
                    Label("Edge 在线", systemImage: cast.profile.onlineVoices ? "checkmark" : "network")
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: cast.profile.onlineVoices ? "network" : "iphone")
                    Text(cast.profile.onlineVoices ? "Edge 在线" : "系统声音")
                    Image(systemName: "chevron.down").font(.caption2.bold())
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(CastStyle.tint)
                .frame(minHeight: 42)
            }
            .accessibilityLabel("自动分配声音")
        }
        .padding(.horizontal, 3)
        VStack(spacing: 0) {
            roleRow(.narration)
            rowDivider
            roleRow(.dialogue)
        }
        .background(ReadingTheme.surface, in: RoundedRectangle(cornerRadius: 18))
        if cast.profile.onlineVoices {
            Label("自动配音使用 Edge 在线语音，已指定的音色不变。", systemImage: "network")
                .font(.footnote).foregroundStyle(CastStyle.muted).padding(.top, 8)
        }

        HStack(spacing: 7) {
            Text("本书角色").font(.headline)
            Text("\(cast.roles.count - 2)").font(.subheadline.monospacedDigit()).foregroundStyle(CastStyle.muted)
            Spacer()
            Button {
                adding = true
                search = ""
                entering = true
            } label: {
                Label("添加角色", systemImage: "plus").font(.subheadline.weight(.semibold))
                    .foregroundStyle(CastStyle.tint).frame(minHeight: 44)
            }.disabled(cast.profile.characters.count >= 256 || adding)
        }.padding(.horizontal, 3).padding(.top, 12)
        if adding { newName }
        if cast.roles.count > 8 || !search.isEmpty {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索姓名或别名", text: $search).disableAutocorrection(true)
                if !search.isEmpty {
                    Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .accessibilityLabel("清空搜索")
                }
            }.padding(12).background(ReadingTheme.surface, in: RoundedRectangle(cornerRadius: 12)).padding(.bottom, 8)
        }
        let characters = visibleCharacters
        if characters.isEmpty && !adding {
            Text(search.isEmpty ? "识别到人物后会出现在这里，也可以手动添加角色。" : "没有匹配的角色")
                .font(.subheadline).foregroundStyle(CastStyle.muted)
                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                .background(ReadingTheme.surface, in: RoundedRectangle(cornerRadius: 16))
        } else {
            LazyVStack(spacing: 0) {
                ForEach(characters, id: \.self) { role in
                    roleRow(role)
                    if role != characters.last { rowDivider }
                }
            }.background(ReadingTheme.surface, in: RoundedRectangle(cornerRadius: 18))
        }
        if !characters.isEmpty {
            Text("点角色更换音色或设置别名，点播放键试听。")
                .font(.footnote).foregroundStyle(CastStyle.muted).padding(.top, 12).padding(.horizontal, 3)
        }
    }

    private var rowDivider: some View { Divider().padding(.leading, 68) }

    private func changePool(_ online: Bool) {
        guard cast.profile.onlineVoices != online else { return }
        sample.stop()
        cast.setOnline(online)
    }

    private func roleRow(_ role: Role) -> some View {
        let voice = cast.profile.voice(for: role)
        return HStack(spacing: 4) {
            NavigationLink {
                CastVoiceEditor(cast: cast, role: role, engines: engines, offlineInstalled: offlineInstalled,
                                sample: sample, preview: { preview(role, voice: $0) }, refresh: { refresh += 1 })
            } label: {
                HStack(spacing: 12) {
                    CastAvatar(role: role, size: 41)
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 6) {
                            Text(role.label).font(.body.weight(.semibold)).lineLimit(1).foregroundStyle(.primary)
                            if cast.profile.manual[role] != nil {
                                Image(systemName: "pin.fill").font(.caption2)
                                    .foregroundStyle(CastStyle.tint).accessibilityLabel("手动指定")
                            }
                            if case .named = role, let count = counts[role] {
                                Text("\(count) 句").font(.caption).foregroundStyle(CastStyle.muted)
                            }
                        }
                        Text(voice.label(engines: engines)).lineLimit(2)
                            .font(.subheadline).foregroundStyle(CastStyle.muted)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                }
                .padding(.vertical, 14).padding(.leading, 15).padding(.trailing, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("cast.edit.\(role.label)")
            playButton(role: role, cue: nil) { preview(role, voice: voice) }
                .padding(.trailing, 10)
        }
    }

    private func playButton(role: Role, cue: Int?, perform: @escaping () -> Void) -> some View {
        let active = sample.hasActivePlayback && sample.speaker == role.label && previewCue == cue
        let ink = CastStyle.color(role)
        return Button(action: perform) {
            Image(systemName: active ? "stop.fill" : "play.fill")
                .font(.system(size: 13, weight: .semibold)).offset(x: active ? 0 : 1)
                .foregroundStyle(ink).frame(width: 33, height: 33)
                .background(ink.opacity(active ? 0.22 : 0.09), in: Circle())
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(active ? "停止试听" : (cue == nil ? "试听\(role.label)" : "试听这句台词"))
    }

    private var trimmed: String { entry.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var duplicate: Bool {
        cast.profile.aliases[trimmed] != nil || cast.roles.contains { $0.label == trimmed }
    }

    private var newName: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                TextField("角色姓名或称呼", text: $entry).disableAutocorrection(true)
                    .focused($entering).onSubmit(addRole)
                Button("取消") { adding = false; entry = "" }.foregroundStyle(.secondary)
                Button("添加", action: addRole).font(.body.weight(.semibold))
                    .disabled(trimmed.isEmpty || trimmed.count > 24 || duplicate)
            }
            if duplicate || trimmed.count > 24 {
                Text(duplicate ? "这个姓名或别名已存在" : "最多可输入 24 个字")
                    .font(.footnote).foregroundStyle(.red)
            }
        }.padding(14).background(ReadingTheme.surface, in: RoundedRectangle(cornerRadius: 16)).padding(.bottom, 8)
    }

    private func addRole() {
        guard !duplicate, (1...24).contains(trimmed.count) else { return }
        cast.add(trimmed, aliases: [])
        entry = ""
        adding = false
        refresh += 1
    }


    private func preview(_ role: Role, voice: CastVoice, cue: DialogueScript.Cue? = nil) {
        let stop = sample.speaker == role.label && sample.hasActivePlayback && previewCue == cue?.id
        sample.stop()
        if stop { return }
        previewCue = cue?.id
        let lines: [DialogueScript.Line]
        if let cue, let script = cast.script {
            lines = script.lines(in: cue.range, overrides: cast.overrides)
        } else {
            lines = [.init(text: "天快亮了，我们沿着河岸，一起去看日出吧。", role: role, offset: 0)]
        }
        sample.speakCast(lines.map { CastPart(line: $0, voice: voice, engines: engines) }, from: 0, continues: false)
    }

    @ViewBuilder private func review(_ script: DialogueScript) -> some View {
        let unresolved = script.cues.filter { $0.role == .dialogue && cast.overrides[$0.id] == nil }
        let cues = unresolvedOnly ? unresolved : script.cues
        HStack {
            Text("共 \(script.cues.count) 句").font(.headline)
            Spacer(minLength: 4)
            Button { unresolvedOnly.toggle() } label: {
                HStack(spacing: 5) {
                    Image(systemName: unresolvedOnly ? "checkmark.circle.fill" : "line.3.horizontal.decrease.circle")
                    Text("只看未识别 · \(unresolved.count)")
                }.font(.subheadline.weight(.medium))
                    .foregroundStyle(unresolvedOnly ? CastStyle.tint : CastStyle.muted)
                    .frame(minHeight: 42)
            }
            .accessibilityAddTraits(unresolvedOnly ? .isSelected : [])
        }.padding(.horizontal, 3)
        if OnDeviceSpeaker.isAvailable && !cast.profile.characters.isEmpty && (!unresolved.isEmpty || request != nil) {
            VStack(alignment: .leading, spacing: 8) {
                if let request {
                    HStack {
                        ProgressView("正在判断对白")
                        Spacer()
                        Button("取消") { request.cancel(); self.request = nil }
                    }
                } else {
                    Button { analyze(script) } label: {
                        Label("用本机模型识别说话人", systemImage: "sparkles")
                    }.foregroundStyle(CastStyle.tint)
                }
                Text(message ?? "每次最多分析 24 句，逐句确认后保存。")
                    .font(.footnote).foregroundStyle(CastStyle.muted)
            }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
                .background(CastStyle.tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
                .padding(.bottom, 12)
        }
        if cues.isEmpty {
            Label(unresolvedOnly ? "没有待确认的对白" : "本章暂无台词", systemImage: "checkmark.circle")
                .foregroundStyle(CastStyle.muted).padding(.vertical, 28)
                .frame(maxWidth: .infinity)
        }
        LazyVStack(spacing: 0) {
            ForEach(cues) { cue in
                cueRow(cue, script: script, compact: false)
                if cue.id != cues.last?.id { Divider().padding(.horizontal, 16) }
            }
        }
        .background(ReadingTheme.surface, in: RoundedRectangle(cornerRadius: 18))
    }

    private func cueRow(_ cue: DialogueScript.Cue, script: DialogueScript, compact: Bool) -> some View {
        let role = cast.overrides[cue.id] ?? cue.role
        let color = CastStyle.color(role)
        let playing = sample.hasActivePlayback && previewCue == cue.id
        let isCurrent = currentOffset.map { NSLocationInRange($0, cue.range) } == true
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Menu {
                    Button("恢复自动判断") { sample.stop(); cast.correct(nil, for: cue) }
                    ForEach(cast.roles, id: \.self) { choice in
                        Button(choice.label) {
                            sample.stop()
                            suggestions[cue.id] = nil
                            cast.correct(choice, for: cue)
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        CastAvatar(role: role, size: 28)
                        Text(role.label).font(.subheadline.weight(.semibold)).lineLimit(1)
                        Image(systemName: "chevron.down").font(.caption2.bold())
                    }
                    .foregroundStyle(color)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityIdentifier("cast.cue.\(cue.id)")
                if cast.overrides[cue.id] != nil {
                    Text("已修改").font(.caption).foregroundStyle(CastStyle.muted)
                } else if isCurrent && !compact {
                    Text("刚才读到").font(.caption).foregroundStyle(CastStyle.tint)
                }
                Spacer(minLength: 0)
                playButton(role: role, cue: cue.id) {
                    preview(role, voice: cast.profile.voice(for: role), cue: cue)
                }
            }
            Text(script.excerpt(cue.range))
                .font(.body).lineSpacing(5).lineLimit(compact ? 3 : nil)
                .foregroundStyle(role == .narration ? CastStyle.muted : Color.primary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 1).padding(.trailing, 6)
            if let name = suggestions[cue.id], cast.overrides[cue.id] == nil {
                Button("采纳建议 · \(name)") {
                    sample.stop()
                    cast.correct(.named(name), for: cue)
                    suggestions[cue.id] = nil
                }
                .buttonStyle(.bordered).controlSize(.small).padding(.top, 8)
            }
        }
        .padding(.leading, 16).padding(.trailing, 10).padding(.top, 5).padding(.bottom, 16)
        .background(color.opacity(playing ? 0.09 : 0), in: RoundedRectangle(cornerRadius: 14))
    }

    private func analyze(_ script: DialogueScript) {
        suggestions = [:]
        message = nil
        let names = cast.roles.compactMap { role -> String? in
            if case .named(let name) = role { return name }
            return nil
        }
        let excluded = Set(cast.overrides.keys)
        request = Task {
            do {
                let result = try await OnDeviceSpeaker.suggestions(script: script, names: names, excluding: excluded)
                guard !Task.isCancelled else { return }
                suggestions = result
                message = result.isEmpty ? "没有可确认的新建议。" : "有 \(result.count) 条建议，请在下方核对。"
            } catch {
                guard !Task.isCancelled else { return }
                message = "设备模型暂时无法判断，仍可手动指定角色。"
            }
            request = nil
        }
    }
}

private struct CastVoiceEditor: View {
    typealias Role = DialogueScript.Role
    @ObservedObject var cast: ReaderCast
    let role: Role
    let engines: [HttpTTS]
    let offlineInstalled: Bool
    @ObservedObject var sample: ReaderSpeechController
    let preview: (CastVoice) -> Void
    let refresh: () -> Void

    private enum Source: String {
        case system = "系统", edge = "Edge", offline = "离线", http = "HTTP"
        init(_ voice: CastVoice) {
            switch voice {
            case .system: self = .system
            case .edge: self = .edge
            case .offline, .bank: self = .offline
            case .http: self = .http
            }
        }
    }

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var banks = VoiceBankLibrary.shared
    @State private var source = Source.system
    @State private var voices: [AVSpeechSynthesisVoice] = []
    @State private var audition: CastVoice?
    @State private var editingNames = false
    @State private var aliases = ""
    @State private var confirming = false
    private var selection: CastVoice { cast.profile.voice(for: role) }
    private var sources: [Source] {
        var result: [Source] = [.system, .edge]
        if offlineInstalled || !banks.installed.isEmpty { result.append(.offline) }
        if !engines.isEmpty { result.append(.http) }
        return result
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                identity
                Picker("音源", selection: $source) {
                    ForEach(sources, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("cast.sources")
                if source == .edge || source == .http {
                    Label("试听会发送示例句，正式朗读时仅发送这个角色的台词。", systemImage: "network")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if source == .system, case let .system(id, pitch) = selection {
                    Stepper(value: Binding(get: { pitch }, set: { select(.system(id, $0)) }), in: 70...135) {
                        HStack {
                            Image(systemName: "waveform").foregroundStyle(CastStyle.tint)
                            Text("音调")
                            Text("\(pitch)%").monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("cast.pitch")
                    .padding(.horizontal, 4)
                }
                choices
                if source == .http {
                    Text("引擎可用 speakVoice 读取声音 ID，留空时使用默认声音。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 18).padding(.vertical, 16)
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity)
        }
        .background(ReadingTheme.canvas.ignoresSafeArea())
        .navigationTitle("角色音色")
        .navigationBarTitleDisplayMode(.inline)
        .tint(CastStyle.tint)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                if case .named = role {
                    Menu {
                        Button("编辑别名", action: editNames)
                        Button("清除角色设置", role: .destructive) { confirming = true }
                    } label: {
                        Image(systemName: "ellipsis.circle").accessibilityLabel("管理角色")
                    }
                }
            }
        }
        .sheet(isPresented: $editingNames) { aliasEditor }
        .alert("清除「\(role.label)」的设置？", isPresented: $confirming) {
            Button("取消", role: .cancel) {}
            Button("清除", role: .destructive) {
                cast.forget(role.label)
                refresh()
                dismiss()
            }
        } message: { Text("将移除别名、指定音色和单句修改。正文里的名字仍可能被再次识别。") }
        .onAppear {
            sample.stop()
            sample.clearError()
            showSelection()
            voices = AVSpeechSynthesisVoice.speechVoices()
                .filter { $0.language.hasPrefix("zh") }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
        .onChange(of: source) { _ in sample.stop() }
        .onDisappear { sample.stop() }
    }

    private var identity: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                CastAvatar(role: role, size: 48)
                VStack(alignment: .leading, spacing: 4) {
                    Text(role.label).font(.headline).lineLimit(2)
                    Text(selection.label(engines: engines))
                        .font(.subheadline).lineLimit(2).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                playButton(selection, titled: true)
            }
            Divider()
            HStack {
                if case .named = role {
                    Button(action: editNames) {
                        Label("别名", systemImage: "tag")
                    }.accessibilityIdentifier("cast.aliases")
                }
                Spacer()
                if cast.profile.manual[role] != nil {
                    Button("恢复自动分配") { select(nil); showSelection() }
                } else {
                    Text("自动分配").foregroundStyle(.secondary)
                }
            }.font(.subheadline)
            if let issue = sample.errorMessage ?? sample.playbackNotice {
                Text(issue).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .background(CastStyle.color(role).opacity(0.09), in: RoundedRectangle(cornerRadius: 16))
    }

    @ViewBuilder private var choices: some View {
        VStack(spacing: 2) {
            switch source {
            case .system:
                row(.standard, "默认中文")
                ForEach(voices, id: \.identifier) { voice in
                    row(.system(voice.identifier, 100), voice.name, localeName(voice.language))
                }
            case .edge:
                ForEach(EdgeSpeechVoice.allCases) { voice in
                    row(.edge(voice.rawValue), voice.name)
                }
            case .offline:
                if offlineInstalled { row(.offline, OfflineSpeechSynthesizer.engineName) }
                ForEach(banks.installed) { bank in
                    let current = roleVoice(in: bank)
                    row(.bank(current), current.name)
                    if selection == .bank(current) {
                        VoiceNumberPicker(bank: bank, speaker: Binding(get: { current.speaker }, set: {
                            sample.stop()
                            select(.bank(OfflineVoice(bank: bank, speaker: $0)))
                        })).padding(.horizontal, 12)
                    }
                }
            case .http:
                ForEach(engines) { engine in
                    if case .http(let id, let token) = selection, id == engine.id {
                        row(selection, engine.name)
                        TextField("声音 ID（可选）", text: Binding(get: { token }, set: { select(.http(id, $0)) }))
                            .textInputAutocapitalization(.never).disableAutocorrection(true)
                            .textFieldStyle(.roundedBorder).padding(.horizontal, 12).padding(.bottom, 10)
                    } else {
                        row(.http(engine.id, ""), engine.name)
                    }
                }
            }
        }
        .padding(6)
        .background(ReadingTheme.groupedCanvas, in: RoundedRectangle(cornerRadius: 16))
    }

    private func roleVoice(in bank: VoiceBank) -> OfflineVoice {
        if case .bank(let voice) = selection, voice.bank == bank { return voice }
        return bank.preferred
    }

    private func localeName(_ locale: String) -> String {
        switch locale {
        case "zh-CN": return "普通话"
        case "zh-TW": return "台湾国语"
        case "zh-HK": return "粤语"
        default: return Locale(identifier: "zh-Hans").localizedString(forIdentifier: locale) ?? "中文"
        }
    }

    private func row(_ voice: CastVoice, _ title: String, _ subtitle: String? = nil) -> some View {
        let checked: Bool
        if case .system(let a, _) = voice, case .system(let b, _) = selection {
            checked = a == b
        } else { checked = voice == selection }
        return HStack(spacing: 0) {
            Button { if !checked { select(voice) } } label: {
                HStack(spacing: 12) {
                    Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(checked ? CastStyle.tint : Color.secondary.opacity(0.5))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title).font(.body.weight(checked ? .semibold : .regular))
                        if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary) }
                    }
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 48).padding(.vertical, 5).padding(.leading, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(checked ? [.isSelected] : [])
            playButton(checked ? selection : voice, titled: false)
        }
        .background(checked ? CastStyle.tint.opacity(0.11) : Color.clear, in: RoundedRectangle(cornerRadius: 12))
    }

    private func playButton(_ voice: CastVoice, titled: Bool) -> some View {
        let playing = sample.hasActivePlayback && audition == voice
        return Button {
            sample.stop()
            sample.clearError()
            audition = playing ? nil : voice
            if !playing { preview(voice) }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: playing ? "stop.fill" : "play.fill").font(.caption)
                if titled { Text(playing ? "停止" : "试听").font(.subheadline.weight(.medium)) }
            }
            .foregroundStyle(CastStyle.tint)
            .padding(.horizontal, titled ? 12 : 0)
            .frame(minWidth: 32, minHeight: 32)
            .background(CastStyle.tint.opacity(0.11), in: Capsule())
            .frame(minWidth: 48, minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(playing ? "停止试听" : titled ? "试听当前声音" : "试听\(voice.label(engines: engines))")
    }

    private func showSelection() {
        let current = Source(selection)
        source = sources.contains(current) ? current : .system
    }

    private func select(_ voice: CastVoice?) {
        sample.stop()
        sample.clearError()
        cast.assign(voice, to: role)
    }

    private var savedAliases: String {
        cast.profile.aliases.filter { $0.value == role.label }.keys.sorted().joined(separator: "、")
    }

    private func editNames() {
        sample.stop()
        aliases = savedAliases
        editingNames = true
    }

    private var nicknames: [String] {
        aliases.components(separatedBy: CharacterSet(charactersIn: "，,、"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0 != role.label }
    }

    private var aliasProblem: String? {
        if nicknames.count > 32 || nicknames.contains(where: { $0.count > 24 }) {
            return "最多 32 个别名，每个不超过 24 个字。"
        }
        for alias in nicknames {
            if let owner = cast.profile.aliases[alias], owner != role.label {
                return "「\(alias)」已经是「\(owner)」的别名。"
            }
            if cast.profile.aliases.values.contains(alias) {
                return "「\(alias)」也设置了别名，请先清除它的别名。"
            }
        }
        return nil
    }

    private var aliasEditor: some View {
        ReadingNavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                TextField("多个称呼用逗号隔开", text: $aliases)
                    .disableAutocorrection(true).padding()
                    .background(ReadingTheme.groupedCanvas, in: RoundedRectangle(cornerRadius: 14))
                Text("这些称呼将和「\(role.label)」共用一个声音。清空后保存可以移除别名。")
                    .font(.footnote).foregroundStyle(.secondary)
                if let aliasProblem { Text(aliasProblem).font(.footnote).foregroundStyle(.red) }
                Spacer()
            }
            .padding(20)
            .navigationTitle("编辑别名")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { editingNames = false } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        cast.add(role.label, aliases: nicknames)
                        editingNames = false
                        refresh()
                    }.disabled(aliasProblem != nil || aliases == savedAliases)
                }
            }
        }
        .interactiveDismissDisabled(aliases != savedAliases)
    }
}
