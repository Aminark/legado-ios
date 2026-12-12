import SwiftUI

struct ReadingStatisticsView: View {
    private static let weekdayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "EEE"
        return formatter
    }()

    @EnvironmentObject private var activity: ReadingActivityModel
    @ScaledMetric(relativeTo: .largeTitle) private var durationFontSize = 42
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.sizeCategory) private var sizeCategory

    var body: some View {
        let stats = activity.statistics
        let days = activity.heatmapDays()
        GeometryReader { geometry in
            let width = min(640, geometry.size.width - 40)
            ScrollView {
                VStack(spacing: 18) {
                    header
                    todayCard(stats, width: width)
                    overviewGrid(stats)
                    ReadingHeatmapCard(days: days, stats: stats, width: width)
                    weeklyCard(stats, chartHeight: max(96, min(148, geometry.size.height - 650)))
                    historyLink
                }
                .frame(maxWidth: 640)
                .padding(.horizontal, 20)
                .padding(.top, 18)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity)
            }
        }
        .background(ReadingTheme.canvas)
        .navigationBarHidden(true)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("阅读统计")
                .font(.largeTitle.bold())
                .foregroundStyle(ReadingTheme.ink)
                .accessibilityAddTraits(.isHeader)
            Text("每一页，都算数")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 8)
    }

    private func todayCard(_ stats: ReadingStatistics, width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("今日阅读")
                    .font(.subheadline)
                    .foregroundStyle(ReadingTheme.onAccent.opacity(0.95))
                Spacer()
                Text(Date.now.formatted(.dateTime.locale(Locale(identifier: "zh_CN")).month().day()))
                    .font(.caption)
                    .foregroundStyle(colorScheme == .dark ? Color.white : Color.black)
            }
            Text(duration(stats.todayReadTime, compact: false))
                .font(.system(size: durationFontSize, weight: .semibold))
                .foregroundStyle(ReadingTheme.onAccent)
                .readingNumericTransition()
                .minimumScaleFactor(0.6)
                .lineLimit(1)
                .shadow(color: .black.opacity(0.7), radius: 2, y: 1)
            Text(stats.todayReadTime == 0 ? "今天还没有阅读记录" : "已记录今天的阅读时长")
                .font(.caption)
                .foregroundStyle(ReadingTheme.onAccent.opacity(0.95))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(22)
        .frame(minHeight: max(0, width / 3.2), alignment: .topLeading)
        .background { todayCardBackground }
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("statistics.todayCard")
    }

    private var todayCardBackground: some View {
        GeometryReader { geometry in
            Image(decorative: "StatisticsBookArtwork")
                .resizable()
                .scaledToFill()
                .frame(width: geometry.size.width, height: geometry.size.height, alignment: .bottomTrailing)
        }
        .overlay {
            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0.22), location: 0),
                    .init(color: .black.opacity(0.31), location: 0.42),
                    .init(color: .clear, location: 0.65)
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
        }
        .overlay {
            if colorScheme == .dark {
                LinearGradient(
                    colors: [.black.opacity(0.64), .black.opacity(0.32)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
        }
        .accessibilityHidden(true)
    }

    private func overviewGrid(_ stats: ReadingStatistics) -> some View {
        ReadingSoftCard {
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    statisticTile(title: "累计阅读", value: duration(stats.totalReadTime, compact: true), icon: "clock")
                    statisticTile(title: "阅读书籍", value: "\(stats.bookCount) 本", icon: "books.vertical")
                }
                Rectangle().fill(ReadingTheme.separator.opacity(0.45)).frame(height: 0.5)
                HStack(spacing: 0) {
                    statisticTile(
                        title: "近 7 天",
                        value: duration(stats.recentDays.reduce(0) { $0 + $1.readTime }, compact: true),
                        icon: "calendar"
                    )
                    statisticTile(title: "连续阅读", value: "\(stats.currentStreak) 天", icon: "chart.bar")
                }
            }
            .overlay {
                Rectangle().fill(ReadingTheme.separator.opacity(0.45))
                    .frame(width: 0.5)
                    .padding(.vertical, 16)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 12)
        }
    }

    private func statisticTile(title: String, value: String, icon: String) -> some View {
        HStack(spacing: 12) {
            if !sizeCategory.isAccessibilityCategory {
                Image(systemName: icon)
                    .environment(\.symbolVariants, .none)
                    .font(.system(size: 20, weight: .regular))
                    .foregroundStyle(ReadingTheme.accent)
                    .frame(width: 38, height: 40)
                    .background(ReadingTheme.groupedCanvas, in: RoundedRectangle(cornerRadius: 14))
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(ReadingTheme.ink)
                    .readingNumericTransition()
                    .lineLimit(1)
                    .minimumScaleFactor(0.65)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title)，\(value)")
    }

    private func weeklyCard(_ stats: ReadingStatistics, chartHeight: CGFloat) -> some View {
        let maxDailyReadTime = max(stats.recentDays.map(\.readTime).max() ?? 0, 1)
        return ReadingSoftCard {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    Text("最近 7 天")
                        .font(.headline)
                        .foregroundStyle(ReadingTheme.ink)
                    Spacer()
                    Text("每日阅读时长")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                HStack(alignment: .bottom, spacing: 8) {
                    ForEach(stats.recentDays, id: \.date) { day in
                        let dayLabel = weekday(day.date)
                        VStack(spacing: 9) {
                            Text(barLabel(day.readTime))
                                .font(.system(size: 10).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                            Capsule()
                                .fill(day.readTime > 0 ? ReadingTheme.accent.opacity(Calendar.current.isDateInToday(day.date) ? 1 : 0.3) : ReadingTheme.accentSoft)
                                .frame(width: 24, height: barHeight(day.readTime, maximum: maxDailyReadTime, availableHeight: chartHeight))
                            Text(dayLabel)
                                .font(.system(size: 12))
                                .foregroundStyle(Calendar.current.isDateInToday(day.date) ? ReadingTheme.ink : .secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("\(dayLabel)，阅读 \(duration(day.readTime, compact: false))")
                    }
                }
                .frame(height: chartHeight, alignment: .bottom)
            }
            .padding(18)
        }
    }

    private var historyLink: some View {
        NavigationLink {
            ReadingHistoryView()
        } label: {
            ReadingSoftCard {
                HStack(spacing: 14) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 23))
                    Text("阅读记录").font(.system(size: 17, weight: .semibold))
                    Spacer()
                    Image(systemName: "chevron.right").font(.system(size: 14, weight: .medium))
                }
                .foregroundStyle(ReadingTheme.accent)
                .frame(minHeight: 24)
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("statistics.history")
    }

    private func barHeight(_ milliseconds: Int64, maximum: Int64, availableHeight: CGFloat) -> CGFloat {
        guard milliseconds > 0 else { return 4 }
        return max(6, (availableHeight - 48) * CGFloat(milliseconds) / CGFloat(maximum))
    }

    private func barLabel(_ milliseconds: Int64) -> String {
        guard milliseconds >= 60_000 else { return milliseconds > 0 ? "<1分" : "0秒" }
        if milliseconds < 3_600_000 { return "\(milliseconds / 60_000)分" }
        let hours = Double(milliseconds) / 3_600_000
        return String(format: "%.1f时", hours)
    }

    private func weekday(_ date: Date) -> String {
        Self.weekdayFormatter.string(from: date)
    }
}

private struct ReadingHeatmapCard: View {
    let days: [ReadingHeatmapDay]
    let stats: ReadingStatistics
    let width: CGFloat

    @EnvironmentObject private var activity: ReadingActivityModel
    @Environment(\.sizeCategory) private var sizeCategory
    @ScaledMetric(relativeTo: .caption) private var minimumCell: CGFloat = 24
    @State private var selectedKey: String?

    private var selection: ReadingHeatmapDay? {
        days.first { $0.id == selectedKey && !$0.isFuture } ?? days.last { !$0.isFuture }
    }

    var body: some View {
        let selected = selection
        ReadingSoftCard {
            VStack(alignment: .leading, spacing: 14) {
                if sizeCategory > .large || width < 320 {
                    VStack(alignment: .leading, spacing: 5) {
                        title
                        totals
                    }
                } else {
                    HStack(alignment: .firstTextBaseline) {
                        title
                        Spacer()
                        totals
                    }
                }
                calendar(selectedKey: selected?.id)
                legend
                Divider()
                if let selected { summary(selected) }
            }
            .padding(18)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("statistics.heatmap")
    }

    private var title: some View {
        Text("阅读热力图")
            .font(.headline)
            .foregroundStyle(ReadingTheme.ink)
            .accessibilityAddTraits(.isHeader)
    }

    private var totals: some View {
        Text("共读 \(stats.activeDays) 天 · 最长连续 \(stats.longestStreak) 天")
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private func calendar(selectedKey: String?) -> some View {
        let weeks = days.count / 7
        let cell = max(minimumCell, floor((width - 44) / CGFloat(weeks + 1)))
        return HStack(alignment: .bottom, spacing: 8) {
            VStack(spacing: 0) {
                ForEach(days.prefix(7)) { day in
                    Text(day.date, format: .dateTime.locale(Locale(identifier: "zh_CN")).weekday(.narrow))
                        .frame(width: cell, height: cell)
                }
            }
            .accessibilityHidden(true)
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .bottom, spacing: 0) {
                        ForEach(0..<weeks, id: \.self) { week in
                            let column = days[(week * 7)..<(week * 7 + 7)]
                            VStack(spacing: 0) {
                                monthLabel(column, cell: cell)
                                ForEach(column) { day in
                                    dayButton(day, size: cell, selected: day.id == selectedKey)
                                }
                            }
                            .id(week)
                        }
                    }
                }
                .onAppear {
                    if let index = days.firstIndex(where: { $0.id == selectedKey }) {
                        proxy.scrollTo(index / 7, anchor: .trailing)
                    }
                }
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
    }

    private func monthLabel(_ column: ArraySlice<ReadingHeatmapDay>, cell: CGFloat) -> some View {
        let calendar = Calendar.current
        let firstOfMonth = column.first { calendar.component(.day, from: $0.date) == 1 }
        // Leave room for a two-digit month even at the edges of the scroll view.
        let showFirst = column.startIndex == 0 && calendar.component(.day, from: days[0].date) <= 14
        return Color.clear.frame(width: cell, height: cell)
            .overlay(alignment: column.endIndex == days.count ? .trailing : .leading) {
                if let date = firstOfMonth?.date ?? (showFirst ? column.first?.date : nil) {
                    Text("\(calendar.component(.month, from: date))月")
                        .fixedSize()
                        .padding(.horizontal, 2)
                }
            }
            .accessibilityHidden(true)
    }

    private func dayButton(_ day: ReadingHeatmapDay, size: CGFloat, selected: Bool) -> some View {
        Button {
            selectedKey = day.id
        } label: {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(day.isFuture ? Color.clear : shade(day.intensity))
                .overlay {
                    if day.isFuture {
                        RoundedRectangle(cornerRadius: 4).strokeBorder(ReadingTheme.separator)
                    }
                }
                .padding(2.5)
                .frame(width: size, height: size)
                .overlay {
                    if selected {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(ReadingTheme.coral, lineWidth: 2)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(day.isFuture)
        .accessibilityHidden(day.isFuture)
        .accessibilityLabel(dateLabel(day.date))
        .accessibilityValue("阅读 \(duration(day.readTime, compact: false))")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func shade(_ intensity: Int) -> Color {
        ReadingTheme.accent.opacity([0.08, 0.27, 0.49, 0.72, 1][intensity])
    }

    private var legend: some View {
        HStack(spacing: 5) {
            Text("少")
            ForEach(0...4, id: \.self) { level in
                RoundedRectangle(cornerRadius: 3).fill(shade(level)).frame(width: 13, height: 13)
            }
            Text("多")
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("阅读时长由少到多，分界为 15、30、60 分钟")
    }

    private func summary(_ day: ReadingHeatmapDay) -> some View {
        let items = activity.timelineDays(dayKey: day.id).first?.items ?? []
        let books = Set(items.map(\.bookName)).count
        let chapters = items.filter { $0.chapterIndex != nil || $0.chapterTitle != nil }.count
        let count = chapters == 0 && books > 0 ? "\(books) 本 · 章节未记录" : "\(books) 本 · \(chapters) 章"
        return NavigationLink {
            ReadingHistoryView(initialMode: .timeline, initialDayKey: day.id)
        } label: {
            VStack(alignment: .leading, spacing: 7) {
                Text("\(dateLabel(day.date)) · \(duration(day.readTime, compact: false))")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ReadingTheme.ink)
                if sizeCategory.isAccessibilityCategory {
                    Text(count).font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    if !sizeCategory.isAccessibilityCategory {
                        Text(count).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 6)
                    Text("查看当日时间轴")
                    Image(systemName: "chevron.right").accessibilityHidden(true)
                }
                .font(.caption)
                .foregroundStyle(ReadingTheme.accent)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .id(day.id)
    }

    private func dateLabel(_ date: Date) -> String {
        date.formatted(.dateTime.locale(Locale(identifier: "zh_CN")).month().day().weekday())
    }
}

private func duration(_ milliseconds: Int64, compact: Bool) -> String {
    let value = max(milliseconds, 0)
    let hours = value / 3_600_000
    let minutes = value % 3_600_000 / 60_000
    if compact {
        if hours > 0 { return minutes > 0 ? "\(hours)时\(minutes)分" : "\(hours) 小时" }
        return "\(minutes) 分钟"
    }
    let seconds = value % 60_000 / 1_000
    if hours > 0 { return minutes > 0 ? "\(hours)小时 \(minutes)分钟" : "\(hours) 小时" }
    if minutes > 0 { return "\(minutes) 分钟" }
    return "\(seconds) 秒"
}
