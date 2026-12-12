import SwiftUI

struct ReadingHistoryView: View {
    enum Mode: Hashable {
        case books
        case timeline
    }

    @EnvironmentObject private var activity: ReadingActivityModel
    @EnvironmentObject private var books: BookLibraryModel
    @EnvironmentObject private var sources: SourceLibraryModel
    @Environment(\.sizeCategory) private var sizeCategory
    @AppStorage("enableReadRecord") private var enableReadRecord = true
    @AppStorage("readRecordSort") private var sortMode = 0
    @State private var mode: Mode
    @State private var selectedDayKey: String?
    @State private var searchText = ""
    @State private var confirmsClear = false
    @State private var pendingDelete: String?

    init(initialMode: Mode = .books, initialDayKey: String? = nil) {
        _mode = State(initialValue: initialMode)
        _selectedDayKey = State(initialValue: initialDayKey)
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("阅读记录视图", selection: $mode) {
                Text("按书籍").tag(Mode.books)
                Text("时间轴").tag(Mode.timeline)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 20)
            .padding(.top, 12)
            ReadingPillSearchField(placeholder: mode == .timeline ? "搜索书名或章节" : "搜索", text: $searchText)
            if mode == .timeline, let selectedDayKey {
                dayFilter(selectedDayKey)
            }
            if activity.readRecords.isEmpty {
                ReadingIllustratedEmptyState(
                    artwork: "HistoryEmptyArtwork",
                    title: "还没有阅读记录",
                    message: enableReadRecord ? "翻页后会按设备累计阅读时长" : "阅读记录当前已关闭"
                ) { EmptyView() }
            } else {
                List {
                    switch mode {
                    case .books: bookSections
                    case .timeline: timelineSections
                    }
                }
                .listStyle(.insetGrouped)
                .readingScrollContentBackgroundHidden()
                .readingScrollDismissesKeyboard()
            }
        }
        .navigationTitle("阅读记录")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarHidden(false)
        .background(ReadingTheme.canvas)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu("阅读记录选项", systemImage: "ellipsis") {
                    Toggle("记录阅读时长", isOn: $enableReadRecord)
                    if mode == .books {
                        Section("排序") {
                            sortButton("书名", value: 0)
                            sortButton("阅读时长", value: 1)
                            sortButton("最后阅读", value: 2)
                        }
                    }
                    if !activity.readRecords.isEmpty {
                        Button("清空", systemImage: "trash", role: .destructive) { confirmsClear = true }
                    }
                }
            }
        }
        .alert("清空阅读记录", isPresented: $confirmsClear) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) { Task { await activity.clearHistory() } }
        } message: {
            Text("确定删除全部阅读记录吗？")
        }
        .alert("删除阅读记录", isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        )) {
            Button("取消", role: .cancel) { pendingDelete = nil }
            Button("删除", role: .destructive) {
                guard let bookName = pendingDelete else { return }
                pendingDelete = nil
                Task { await activity.removeHistory(bookName: bookName) }
            }
        } message: {
            Text("确定删除“\(pendingDelete ?? "")”的全部阅读记录吗？")
        }
    }

    private func dayFilter(_ key: String) -> some View {
        Button {
            selectedDayKey = nil
        } label: {
            HStack {
                Label(key, systemImage: "calendar")
                Spacer()
                Text("清除")
                Image(systemName: "xmark.circle.fill").accessibilityHidden(true)
            }
            .font(.subheadline)
            .foregroundStyle(ReadingTheme.accent)
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .background(ReadingTheme.accentSoft, in: RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("清除日期筛选，\(key)")
        .padding(.horizontal, 20)
    }

    @ViewBuilder private var bookSections: some View {
        let summaries = activity.summaries
        let records = activity.summaries(searchKey: searchText, sortMode: sortMode)
        Section {
            ReadingLabeledContent("累计阅读", value: duration(summaries.reduce(0) { $0 + $1.readTime }))
            ReadingLabeledContent("读过", value: "\(summaries.count) 本")
        }
        if records.isEmpty {
            ReadingUnavailableView.search(text: searchText)
        } else {
            ForEach(records) { record in
                NavigationLink {
                    destination(for: record.bookName)
                } label: {
                    HStack(spacing: 13) {
                        Image(systemName: "book.closed.fill")
                            .foregroundStyle(ReadingTheme.accent)
                            .frame(width: 38, height: 38)
                            .background(ReadingTheme.accentSoft.opacity(0.55), in: RoundedRectangle(cornerRadius: 11))
                        VStack(alignment: .leading, spacing: 4) {
                            Text(record.bookName).font(.headline)
                            Text(duration(record.readTime))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(date(record.lastRead)).font(.caption).foregroundStyle(.tertiary)
                    }
                }
                .swipeActions {
                    Button("删除", role: .destructive) { pendingDelete = record.bookName }
                }
            }
        }
    }

    @ViewBuilder private var timelineSections: some View {
        let days = activity.timelineDays(dayKey: selectedDayKey, searchKey: searchText)
        if days.isEmpty {
            if !searchText.isEmpty {
                ReadingUnavailableView.search(text: searchText)
            } else if selectedDayKey != nil {
                ReadingUnavailableView("当天没有阅读记录", systemImage: "calendar")
            } else {
                ReadingUnavailableView(
                    "暂无按日记录",
                    systemImage: "calendar",
                    description: Text("没有日期的阅读记录可在“按书籍”中查看。")
                )
            }
        } else {
            ForEach(days) { day in
                Section {
                    ForEach(day.items) { item in
                        NavigationLink {
                            destination(for: item.bookName)
                        } label: {
                            timelineRow(item)
                        }
                        .swipeActions {
                            Button("删除整本记录", role: .destructive) { pendingDelete = item.bookName }
                        }
                    }
                } header: {
                    Text("\(dayTitle(day.date)) · \(duration(day.totalReadTime))")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(ReadingTheme.accent)
                }
            }
        }
    }

    private func timelineRow(_ item: ReadingTimelineItem) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text(item.bookName).font(.headline).foregroundStyle(ReadingTheme.ink)
                if let title = item.chapterTitle, !title.isEmpty {
                    Text(title).font(.subheadline).foregroundStyle(.secondary)
                } else if let index = item.chapterIndex, index >= 0, index < Int.max {
                    Text("第 \(index + 1) 章").font(.subheadline).foregroundStyle(.secondary)
                }
                if sizeCategory.isAccessibilityCategory {
                    timelineTiming(item, alignment: .leading)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !sizeCategory.isAccessibilityCategory {
                timelineTiming(item, alignment: .trailing)
            }
        }
        .padding(.vertical, 5)
        .accessibilityElement(children: .combine)
    }

    private func timelineTiming(_ item: ReadingTimelineItem, alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 5) {
            Text(duration(item.readTime)).font(.subheadline.weight(.medium))
            if item.lastRead > 0 {
                let time = Date(timeIntervalSince1970: Double(item.lastRead) / 1_000)
                Text(time, format: .dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func dayTitle(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "今天" }
        let style = Date.FormatStyle.dateTime.locale(Locale(identifier: "zh_CN")).month().day()
        return date.formatted(calendar.isDate(date, equalTo: .now, toGranularity: .year) ? style : style.year())
    }

    @ViewBuilder private func destination(for bookName: String) -> some View {
        if let book = books.books.first(where: { $0.name == bookName }) {
            BookshelfReadView(
                book: book,
                source: sources.sources.first(where: { $0.bookSourceUrl == book.origin }),
                coordinator: books.updateCoordinator
            )
        } else {
            SearchView(initialKeyword: bookName)
        }
    }

    @ViewBuilder private func sortButton(_ title: String, value: Int) -> some View {
        Button {
            sortMode = value
        } label: {
            if sortMode == value { Label(title, systemImage: "checkmark") }
            else { Text(title) }
        }
    }

    private func duration(_ milliseconds: Int64) -> String {
        let value = max(milliseconds, 0)
        let days = value / 86_400_000
        let hours = value % 86_400_000 / 3_600_000
        let minutes = value % 3_600_000 / 60_000
        let seconds = value % 60_000 / 1_000
        var result = ""
        if days > 0 { result += "\(days)天" }
        if hours > 0 { result += "\(hours)小时" }
        if minutes > 0 { result += "\(minutes)分钟" }
        if seconds > 0 { result += "\(seconds)秒" }
        return result.isEmpty ? "0秒" : result
    }

    private func date(_ milliseconds: Int64) -> String {
        let formatter = DateFormatter()
        guard milliseconds > 0 else { return "" }
        formatter.locale = .current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: Date(timeIntervalSince1970: Double(milliseconds) / 1_000))
    }
}
