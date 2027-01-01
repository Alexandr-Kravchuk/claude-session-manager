import SwiftUI
import Charts

/// Pure presentation of the activity profile and recorded quota-burn samples. Takes its data
/// as plain values so it remains independently previewable and testable.
struct StatisticsContent: View {
    let activity: ActivityProfile
    let samples: [UsageSample]
    let snapshot: UsageSnapshot?
    let lastUpdated: Date?
    let weeklyLimitedSessionBudget: Double?
    let conversion: WeeklyConversion?
    let openCount: Int

    @State private var tab: StatisticsTab = .usage
    @AppStorage("com.claudebar.historyRange") private var range: HistoryRange = HistoryRange(rawValue: "oneDay")!

    private let weekdayOrder = [1, 2, 3, 4, 5, 6, 0]
    private let weekdayNames = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()

            Group {
                switch tab {
                case .usage: usageTab
                case .activity: activityTab
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .onChange(of: tab) { Telemetry.feature("statistics_tab", value: $0.rawValue) }
        .frame(minWidth: 760, minHeight: 570)
        .background(Color(NSColor.windowBackgroundColor))
    }

    private var header: some View {
        HStack(spacing: 18) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Statistics")
                    .font(.system(size: 22, weight: .bold))
                if let lastUpdated {
                    Text("Live usage updated \(lastUpdated, style: .relative) ago")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                } else {
                    Text("Waiting for the first usage update")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
            }

            Spacer()

            Picker("Section", selection: $tab) {
                ForEach(StatisticsTab.allCases) { item in
                    Label(item.title, systemImage: item.icon).tag(item)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(width: 260)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 18)
    }

    // MARK: - Usage

    private var usageTab: some View {
        GeometryReader { geo in
            // The subtracted slab covers everything the chart shares the tab with: cards, section
            // header, scrubber, the three legend rows, the forecast summary and the footnote.
            // Understate it and the summary and footnote fall below the fold — which is exactly
            // where they must not be, being the written form of the projection.
            usageTabContent(chartHeight: min(580, max(290, geo.size.height - 430)))
        }
    }

    private func usageTabContent(chartHeight: CGFloat) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                currentUsageCards

                HStack {
                    sectionHeader("Quota burn", systemImage: "chart.xyaxis.line")
                    Spacer()
                    Slider(value: Binding(
                        get: { Double(range.index) },
                        set: { range = HistoryRange(index: Int($0.rounded())) }
                    ), in: 0...Double(HistoryRange.steps.count - 1), step: 1) {
                        Text("History range")
                    } minimumValueLabel: {
                        Text("6h")
                    } maximumValueLabel: {
                        Text("30d")
                    } onEditingChanged: { editing in
                        if !editing { Telemetry.feature("history_range", value: range.rawValue) }
                    }
                    .labelsHidden()
                    .font(.caption)
                    .frame(width: 270)
                    .accessibilityValue(Text(range.title))
                    Text(range.title)
                        .monospacedDigit()
                        .frame(width: 62, alignment: .trailing)
                }

                if chartSamples.count < 2 {
                    emptyState("Collecting history. The graph fills in while ClaudeBar runs.")
                } else {
                    BurnChartView(
                        samples: chartSamples,
                        snapshot: snapshot,
                        weeklyLimitedSessionBudget: weeklyLimitedSessionBudget,
                        conversion: conversion,
                        range: range,
                        chartHeight: chartHeight
                    )
                    .id(openCount)
                    HStack(spacing: 6) {
                        Image(systemName: "info.circle")
                        Text("Lines show percent used; drops to zero are quota-window resets; dots are the latest recorded values. Drag the chart sideways to move through time — right of NOW is the projected run-out.")
                    }
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                }
            }
            .padding(24)
        }
    }

    @ViewBuilder
    private var currentUsageCards: some View {
        if let snapshot {
            HStack(spacing: 12) {
                usageCard(title: "Session", subtitle: "5 hours", window: snapshot.session, color: .blue)
                if let weekly = snapshot.weekly {
                    usageCard(title: "Weekly", subtitle: "7 days", window: weekly, color: .green)
                }
                if let scoped = snapshot.scopedWeekly {
                    usageCard(
                        title: snapshot.scopedModelName ?? "Model",
                        subtitle: "7 days",
                        window: scoped,
                        color: .purple
                    )
                }
            }
        } else {
            emptyState("Waiting for current quota data.")
        }
    }

    private func usageCard(title: String, subtitle: String, window: RateWindow, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 14, weight: .semibold))
                    Text(subtitle).font(.system(size: 10)).foregroundColor(.secondary)
                }
                Spacer()
                Text("\(Int(window.usedPercent.rounded()))%")
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                    .foregroundColor(color)
            }

            ProgressView(value: min(100, max(0, window.usedPercent)), total: 100)
                .tint(color)

            HStack {
                Text("used")
                Spacer()
                Text("\(Int(window.remainingPercent.rounded()))% left")
            }
            .font(.system(size: 11))
            .foregroundColor(.secondary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, minHeight: 112)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.secondary.opacity(0.07))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.secondary.opacity(0.12), lineWidth: 1)
        )
    }

    /// Chart-feeding samples: the full retained history (bounded to 30 days by the store),
    /// decimated to a per-range density so a single visible window draws a few hundred marks.
    /// Depends only on `samples` and `range` — never on the chart's scroll position — so panning
    /// through history never re-runs it; `BurnChartView` crops this to the visible window.
    /// A reset of any window (a drop, or the peak right before it) and the latest sample are
    /// always kept so resets stay sharp — and so an off-schedule weekly reset is still found by
    /// `offScheduleResets` at the coarse 14d/30d densities.
    private var chartSamples: [UsageSample] {
        // Aim for ~this many points across one visible window: smooth lines without flooding
        // Charts. Over the widest window (30d) this alone bounds the set; narrower windows lean
        // on BurnChartView's crop instead, so their minGap can stay below the ~4-min sampling.
        let minGap = range.interval / 400
        func drops(_ a: UsageSample, _ b: UsageSample) -> Bool {
            b.session < a.session || (b.weekly ?? 0) < (a.weekly ?? 0) || (b.scoped ?? 0) < (a.scoped ?? 0)
        }
        var kept: [UsageSample] = []
        for (i, sample) in samples.enumerated() {
            let isLast = i == samples.count - 1
            let dropsNext = !isLast && drops(sample, samples[i + 1])
            let droppedFromPrev = i > 0 && drops(samples[i - 1], sample)
            if let last = kept.last, !isLast, !dropsNext, !droppedFromPrev,
               sample.date.timeIntervalSince(last.date) < minGap { continue }
            kept.append(sample)
        }
        return kept
    }

    // MARK: - Activity

    private var activityTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 6) {
                    sectionHeader("When you use Claude Code", systemImage: "clock.badge.checkmark")
                    Text(activitySummary)
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if activity.totalPrompts == 0 {
                    emptyState("No prompt history found in ~/.claude/history.jsonl yet.")
                } else {
                    chartCard(title: "Prompts by hour", caption: "Blue marks your active hours; grey marks rarely used hours.") {
                        hourlyChart
                    }
                    chartCard(title: "Weekly rhythm", caption: "Darker cells mean more prompts in that weekday and hour.") {
                        heatmap
                    }
                }
            }
            .padding(24)
        }
    }

    private var activitySummary: String {
        guard activity.totalPrompts > 0 else { return "No activity recorded yet." }
        var parts = ["\(activity.totalPrompts) prompts across \(activity.distinctDays) active day(s)."]
        if activity.hasEnoughData {
            if let dead = activity.deadRangeDescription {
                parts.append("You are rarely active \(dead); quota forecasts discount resets in this window.")
            } else {
                parts.append("Your activity is spread fairly evenly through the day.")
            }
        } else {
            parts.append("About 5 days and 40 prompts are needed to detect off-hours reliably.")
        }
        return parts.joined(separator: " ")
    }

    private func chartCard<Content: View>(
        title: String,
        caption: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.system(size: 14, weight: .semibold))
            content()
            Text(caption).font(.system(size: 11)).foregroundColor(.secondary)
        }
        .padding(18)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.06)))
    }

    private var hourlyChart: some View {
        VStack(spacing: 6) {
            HStack(alignment: .bottom, spacing: 4) {
                ForEach(0..<24, id: \.self) { hour in
                    let count = activity.hourCounts[hour]
                    let height = count > 0 ? max(4, CGFloat(min(1.0, activity.intensity(hour: hour))) * 150) : 0
                    RoundedRectangle(cornerRadius: 3)
                        .fill(activity.isActive(hour: hour) ? Color.accentColor : Color.secondary.opacity(0.32))
                        .frame(height: height)
                        .frame(maxWidth: .infinity)
                        .help("\(hour):00 — \(count) prompt(s)")
                }
            }
            .frame(height: 150, alignment: .bottom)

            HStack(spacing: 4) {
                ForEach(0..<24, id: \.self) { hour in
                    Text(hour % 3 == 0 ? "\(hour)" : "")
                        .font(.system(size: 9))
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity)
                }
            }
        }
    }

    private var heatmap: some View {
        let maxCell = max(1, activity.weekdayHourCounts.flatMap { $0 }.max() ?? 0)
        return VStack(spacing: 5) {
            ForEach(Array(weekdayOrder.enumerated()), id: \.offset) { row, dayIndex in
                HStack(spacing: 4) {
                    Text(weekdayNames[row])
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(.secondary)
                        .frame(width: 34, alignment: .trailing)
                    ForEach(0..<24, id: \.self) { hour in
                        let count = activity.weekdayHourCounts[dayIndex][hour]
                        RoundedRectangle(cornerRadius: 3)
                            .fill(cellColor(count: count, max: maxCell))
                            .frame(height: 22)
                            .frame(maxWidth: .infinity)
                            .help("\(weekdayNames[row]) \(hour):00 — \(count) prompt(s)")
                    }
                }
            }
            HStack(spacing: 4) {
                Spacer().frame(width: 34)
                ForEach(0..<24, id: \.self) { hour in
                    Text(hour % 3 == 0 ? "\(hour)" : "")
                        .font(.system(size: 9))
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity)
                }
            }
        }
    }

    private func cellColor(count: Int, max: Int) -> Color {
        guard count > 0 else { return Color.secondary.opacity(0.08) }
        let intensity = Double(count) / Double(max)
        return Color.accentColor.opacity(0.18 + 0.82 * intensity)
    }

    // MARK: - Shared

    private func sectionHeader(_ title: String, systemImage: String) -> some View {
        HStack(spacing: 9) {
            Image(systemName: systemImage)
                .foregroundColor(.accentColor)
                .font(.system(size: 16))
            Text(title).font(.system(size: 17, weight: .semibold))
        }
    }

    private func emptyState(_ message: String) -> some View {
        Text(message)
            .font(.system(size: 12))
            .foregroundColor(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.06)))
    }
}

/// The quota-burn chart plus its own horizontal navigation. Takes the already-decimated,
/// full-history samples from the parent (so panning never re-runs that work) and owns only the
/// visible-window position. Grabbing the plot and dragging moves through time at a fixed zoom —
/// the visible window's width is always exactly `range.interval`, so the scale is preserved
/// wherever you drag it, back through history or forward into the forecast. The chart renders only
/// the visible window (plus a small buffer for line continuity), so panning stays cheap no matter
/// how much history has accumulated. Uses `chartXScale` (macOS 13+) driven by a `chartOverlay` drag
/// gesture, not the scrollable-axis APIs (macOS 14+), which are above this app's deployment target.
private struct BurnChartView: View {
    let samples: [UsageSample]        // decimated to the range's density; full retained history
    let snapshot: UsageSnapshot?
    let weeklyLimitedSessionBudget: Double?
    let conversion: WeeklyConversion?
    let range: HistoryRange
    let chartHeight: CGFloat

    @AppStorage("weeklyPaceExcludeWeekends") private var excludeWeekends = true
    @AppStorage("weeklyPaceExcludeNights") private var excludeNights = false

    /// Left edge of the visible window. `nil` is not "some position" — it means *latched to live*:
    /// the window follows `defaultStart` as new samples land. Any non-nil value pins an absolute
    /// date and stops following, which is why `onEnded` re-latches when a drag lands back on the
    /// live position (see `endPan`). Reset to live each time the chart appears.
    @State private var windowStart: Date?

    /// `effectiveStart` captured when the current drag began. Held for the whole gesture because
    /// `DragGesture.translation` is cumulative from its start, not a per-frame delta.
    @State private var panAnchor: Date?

    /// Cursor position over the plot, in the chart overlay's coordinates; nil once it leaves.
    @State private var hoverLocation: CGPoint?

    // Background band tints. Kept subtle on-chart (they cover a large area); the legend
    // swatches use a stronger opacity so a small chip stays legible.
    private let workHourTint = Color.secondary
    private let overRateTint = Color.red

    /// Ranges zoomed in enough for 5h-session detail to read: work-hour bands, the over-rate
    /// highlight, and per-session ideal-pace lines. On 14d/30d a 5h window is a few percent of
    /// the chart width, so those marks collapse into noise and are hidden.
    private var isShortRange: Bool {
        range.hours <= 7 * 24
    }

    private var dataStart: Date { samples.first?.date ?? Date() }
    private var dataEnd: Date { samples.last?.date ?? Date() }

    /// "Now": the boundary between recorded history and projection, and the anchor every
    /// forecast line starts from. The later of the last recorded sample and the live snapshot's
    /// fetch time, so the dashed projections begin where the solid lines stop rather than a
    /// step behind them.
    private var nowAnchor: Date { max(dataEnd, snapshot?.fetchedAt ?? dataEnd) }

    /// Right end of the scrollable timeline: the last reset any live forecast reaches, plus a
    /// sliver of padding so the final marks don't sit flush against the edge. Nothing past it
    /// is worth reaching — beyond the final reset there is neither a forecast nor an ideal-pace
    /// line left to draw (`periodicWindowStarts` walks backwards from the reset).
    private var timelineEnd: Date {
        guard let furthest = chartForecasts.map(\.resetsAt).max() else { return nowAnchor }
        return max(nowAnchor, furthest.addingTimeInterval(range.interval * 0.05))
    }

    /// The window the chart opens on: NOW in the middle, recent history on the left and the
    /// near forecast on the right. Scrolling right from here walks further into the forecast.
    private var defaultStart: Date { defaultStart(interval: range.interval) }
    private func defaultStart(interval: TimeInterval) -> Date { nowAnchor.addingTimeInterval(-interval / 2) }

    /// Pan bounds. The lower one dips below `dataStart` when history is shorter than the selected
    /// range, so the window keeps its full width (and therefore its scale) instead of squeezing to
    /// fit whatever has been recorded so far. Parameterised by window width so a zoom change can
    /// still evaluate the bounds of the range it is leaving.
    private func panMin(interval: TimeInterval) -> Date { min(dataStart, nowAnchor.addingTimeInterval(-interval)) }
    private func panMax(interval: TimeInterval) -> Date {
        max(defaultStart(interval: interval), timelineEnd.addingTimeInterval(-interval))
    }
    private var panMin: Date { panMin(interval: range.interval) }
    private var panMax: Date { panMax(interval: range.interval) }

    /// Whether the window can actually move; gates both the drag gesture and the navigation row.
    private var canPan: Bool { panMax > panMin }

    private func clamp(_ start: Date) -> Date { clamp(start, interval: range.interval) }
    private func clamp(_ start: Date, interval: TimeInterval) -> Date {
        min(max(start, panMin(interval: interval)), panMax(interval: interval))
    }

    private var effectiveStart: Date { clamp(windowStart ?? defaultStart) }

    // Visible X-domain: always exactly `range.interval` wide, so the scale is preserved wherever
    // the window sits — over history, over the forecast, or straddling both.
    private var domainStart: Date { effectiveStart }
    private var domainEnd: Date { effectiveStart.addingTimeInterval(range.interval) }

    /// Samples inside the visible window, plus a small buffer each side so lines reach the edges
    /// instead of stopping at the last in-window point. Cheap: a date filter over the decimated
    /// set, the only per-scroll work of consequence. Empty once scrolled past `nowAnchor` — out
    /// there the forecast lines are all there is.
    private var visibleSamples: [UsageSample] {
        let buffer = range.interval * 0.05
        let lo = domainStart.addingTimeInterval(-buffer)
        let hi = domainEnd.addingTimeInterval(buffer)
        return samples.filter { $0.date >= lo && $0.date <= hi }
    }

    /// Projected continuations for the two shared limits, in legend order. Built from the live
    /// snapshot's own pace figures rather than a second derivation of the burn rate, so the chart
    /// can never quote a different forecast than the menu does. The per-model scoped window is
    /// left out for the same reason it has no ideal-pace line: it tracks the weekly closely, and
    /// a third dashed pair would only crowd the chart.
    private var forecasts: [BurnForecast] {
        guard let snapshot else { return [] }
        let anchor = nowAnchor
        return [
            burnForecast(series: "Session (5h)", window: snapshot.session, kind: .session, now: anchor).map(cappedByWeekly),
            snapshot.weekly.flatMap { burnForecast(series: "Weekly", window: $0, kind: .weekly, now: anchor) }
        ].compactMap { $0 }
    }

    /// The 5-hour line stops where the weekly quota runs out: from there the session quota is no
    /// longer the limit, so the line goes flat instead of climbing on to 100 %. Applies only while
    /// the weekly quota is the binding limit, the same condition as the orange threshold.
    private func cappedByWeekly(_ forecast: BurnForecast) -> BurnForecast {
        guard let snapshot, let budget = weeklyLimitedSessionBudget else { return forecast }
        let level = snapshot.session.usedPercent + budget
        guard level < 100, let crossing = crossingDate(of: level, in: forecast.points) else { return forecast }
        var points = forecast.points.filter { $0.0 < crossing }
        points.append((crossing, level))
        if crossing < forecast.resetsAt { points.append((forecast.resetsAt, level)) }
        return BurnForecast(
            series: forecast.series, points: points, exhaustsAt: crossing, resetsAt: forecast.resetsAt,
            percentAtReset: level, timeToExhaust: crossing.timeIntervalSince(nowAnchor),
            paceKnown: forecast.paceKnown, cappedByWeekly: true
        )
    }

    /// First moment the polyline reaches `level`, interpolated between its points.
    private func crossingDate(of level: Double, in points: [(Date, Double)]) -> Date? {
        guard let first = points.first else { return nil }
        if first.1 >= level { return first.0 }
        for (from, to) in zip(points, points.dropFirst()) where to.1 >= level {
            let rise = to.1 - from.1
            guard rise > 0 else { return to.0 }
            let fraction = (level - from.1) / rise
            return from.0.addingTimeInterval(to.0.timeIntervalSince(from.0) * fraction)
        }
        return nil
    }

    /// The weekly line if the 5-hour window keeps its average burn: the weekly percentage grows at
    /// the observed conversion rate times the 5-hour burn rate, and stops at 100 %. Empty while
    /// there is no trustworthy 5-hour pace or no conversion yet.
    private var weeklyAtSessionPace: [(Date, Double)] {
        guard let snapshot, let weekly = snapshot.weekly, let resetsAt = weekly.resetsAt,
              let conversion, let rate = snapshot.session.burnRatePerHour,
              snapshot.session.paceTier(kind: .session) != .early else { return [] }
        let perHour = rate * conversion.weeklyPerSession
        let start = nowAnchor
        let used = min(100, weekly.usedPercent)
        guard perHour > 0, used < 100, resetsAt > start else { return [] }
        let hitsLimit = start.addingTimeInterval((100 - used) / perHour * 3600)
        if hitsLimit < resetsAt { return [(start, used), (hitsLimit, 100), (resetsAt, 100)] }
        let atReset = used + perHour * resetsAt.timeIntervalSince(start) / 3600
        return [(start, used), (resetsAt, min(100, atReset))]
    }

    /// The exchange rate in plain numbers, with its spread across the two halves of the week.
    private var conversionLine: String? {
        guard let conversion, conversion.weeklyPerSession > 0 else { return nil }
        var text = String(format: "Conversion: 1%% of 7d ≈ %.1f%% of 5h", 1 / conversion.weeklyPerSession)
        if let range = conversion.halfWeekRange {
            let low = String(format: "%.1f", 1 / range.upperBound)
            let high = String(format: "%.1f", 1 / range.lowerBound)
            // "6.5–6.5 %" reads as a typo: when both halves round alike, say they agree.
            text += low == high ? ", the same in both halves of the week" : ", \(low)–\(high)% across the two halves of the week"
        }
        return text + " · all models"
    }

    /// Weekly headroom counted in whole 5-hour windows, at the average size of a completed window.
    private var headroomLine: String? {
        guard let conversion, conversion.weeklyPerSession > 0,
              let peak = conversion.averageWindowPeak, peak > 0,
              let weekly = snapshot?.weekly else { return nil }
        let windows = weekly.remainingPercent / conversion.weeklyPerSession / peak
        return String(format: "7d left ≈ %.1f full 5h windows at an average window of %.0f%%", windows, peak)
    }

    /// Later 5-hour windows, each with the 5-hour level at which the weekly quota runs out inside it.
    /// The weekly quota is projected at the current 5-hour pace through the observed conversion, so a
    /// window starts from whatever weekly quota the windows before it leave behind. Windows whose
    /// level reaches 100 % are left out: the weekly quota does not bind there. `reached` says whether
    /// the window's own 5h usage at the current pace climbs to its ceiling — the ceiling is active.
    private var futureWeeklyCeilings: [(start: Date, end: Date, level: Double, reached: Bool)] {
        guard let snapshot, let weekly = snapshot.weekly, let weeklyReset = weekly.resetsAt,
              let sessionReset = snapshot.session.resetsAt, sessionReset > nowAnchor,
              let conversion, conversion.weeklyPerSession > 0,
              let rate = snapshot.session.burnRatePerHour,
              snapshot.session.paceTier(kind: .session) != .early else { return [] }
        let perHour = rate * conversion.weeklyPerSession
        let now = nowAnchor
        let window: TimeInterval = 5 * 3600
        var result: [(start: Date, end: Date, level: Double, reached: Bool)] = []
        var start = sessionReset
        while start < weeklyReset, result.count < 12 {
            let weeklyAtStart = weekly.usedPercent + perHour * start.timeIntervalSince(now) / 3600
            // Weekly usage only rises along the pace, so once it reaches 100 every later window is empty.
            if weeklyAtStart >= 100 { break }
            let level = (100 - weeklyAtStart) / conversion.weeklyPerSession
            if level < 100 {
                let end = min(start.addingTimeInterval(window), weeklyReset)
                let usage = rate * end.timeIntervalSince(start) / 3600
                result.append((start, end, level, usage >= level))
            }
            start = start.addingTimeInterval(window)
        }
        return result
    }

    /// The next window the 7d quota caps, written out so the dashes on the chart have a figure to check.
    private var ceilingLine: String? {
        let ceilings = futureWeeklyCeilings
        guard isShortRange, let next = ceilings.first else { return nil }
        var text = "Next capped 5h window: 7d ceiling ≈\(Int(next.level.rounded()))% of 5h, \(stamp(next.start))–\(stamp(next.end))"
        if next.reached {
            text += ", reached at this pace"
        } else if let reached = ceilings.first(where: { $0.reached }) {
            text += ", not reached at this pace; first reached \(stamp(reached.start))–\(stamp(reached.end)) at ≈\(Int(reached.level.rounded()))%"
        } else {
            text += ", not reached at this pace"
        }
        return text + " · faint = not reached · assumes the current 5h pace holds and a new window starts at each reset"
    }

    /// The current window's 7d threshold is active when the 5h forecast reaches it: the forecast
    /// is then cut there, the same condition that marks "7d out".
    private var currentThresholdReached: Bool {
        forecasts.contains { $0.cappedByWeekly }
    }

    /// The forecasts the chart actually draws. On 14d/30d a 5-hour window is a fraction of a
    /// percent of the chart's width: the session projection collapses to a vertical tick and its
    /// label spills off the plot onto the axis — the same reason `isShortRange` withholds the
    /// ideal-pace and over-rate marks there. The weekly projection spans days, so it stays.
    /// The written summary below the chart still reports both, where width costs nothing.
    private var chartForecasts: [BurnForecast] {
        isShortRange ? forecasts : forecasts.filter { $0.series != "Session (5h)" }
    }

    /// Window position that brings the projected finish line into view — centred on the first
    /// run-out the chart draws, or on the furthest reset when nothing runs out. nil when there is
    /// nothing to jump to, or when it is already on screen in the default view.
    private var forecastFocusStart: Date? {
        guard canPan, !chartForecasts.isEmpty else { return nil }
        let target = chartForecasts.compactMap(\.exhaustsAt).min() ?? chartForecasts.map(\.resetsAt).max()
        guard let target, target > nowAnchor else { return nil }
        let centred = clamp(target.addingTimeInterval(-range.interval / 2))
        return centred > clamp(defaultStart) ? centred : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            burnChart.frame(height: chartHeight)
            if canPan { navigationRow }
            HStack(spacing: 16) {
                Text("Weekly ideal pace:")
                    .foregroundColor(.secondary)
                Toggle("Exclude weekends", isOn: $excludeWeekends)
                    .help("Keep the green ideal-pace line flat on Saturday and Sunday")
                Toggle("Exclude nights (00:00–08:00)", isOn: $excludeNights)
                    .help("Keep the green ideal-pace line flat from midnight to 08:00 in your local time zone")
            }
            .toggleStyle(.checkbox)
            .font(.system(size: 11))
            chartLegend
            forecastSummary
        }
        // Every opening of the window starts at the live position (NOW centred), not wherever
        // the chart was last dragged to.
        .onAppear {
            panAnchor = nil
            windowStart = nil
        }
        // The capture list pins the range being left, so the zoom can be measured from it.
        .onChange(of: range) { [range] newRange in
            panAnchor = nil
            windowStart = zoomedStart(from: range.interval, to: newRange.interval)
        }
    }

    /// Window start after a zoom change that keeps NOW at the same spot on screen. Latched to live
    /// stays latched (NOW in the middle either way). With NOW panned out of view there is no
    /// spot to keep, so the zoom centres on the middle of the window instead.
    private func zoomedStart(from oldInterval: TimeInterval, to newInterval: TimeInterval) -> Date? {
        guard let pinned = windowStart else { return nil }
        let start = clamp(pinned, interval: oldInterval)
        let nowOffset = nowAnchor.timeIntervalSince(start)
        let zoomed: Date
        if (0...oldInterval).contains(nowOffset) {
            zoomed = nowAnchor.addingTimeInterval(-nowOffset / oldInterval * newInterval)
        } else {
            zoomed = start.addingTimeInterval((oldInterval - newInterval) / 2)
        }
        let clamped = clamp(zoomed, interval: newInterval)
        let live = clamp(defaultStart(interval: newInterval), interval: newInterval)
        return abs(clamped.timeIntervalSince(live)) <= Self.relatchTolerance ? nil : clamped
    }

    /// Which slice is on screen, plus the two jumps a drag can't do quickly: back to the live edge,
    /// and ahead to the projected finish line. The drag gesture handles everything in between, so
    /// there is no slider here.
    private var navigationRow: some View {
        HStack(spacing: 12) {
            HStack(spacing: 5) {
                Image(systemName: "hand.draw")
                Text("Drag the chart to move through time")
            }
            .font(.system(size: 11))
            .foregroundColor(.secondary)

            Spacer()

            Text(windowLabel)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .monospacedDigit()

            // Latched-to-live is a state, not a position: disable on `windowStart == nil` rather
            // than on a Date comparison, which a drag can land arbitrarily close to but never on.
            Button {
                windowStart = nil
            } label: {
                Label("Now", systemImage: "clock.arrow.circlepath")
                    .font(.system(size: 11))
            }
            .buttonStyle(.borderless)
            .disabled(windowStart == nil)
            .help("Jump back to the current time and follow it")

            // Without this the feature is unusable on the short ranges: at 6h the weekly run-out
            // can sit dozens of window-widths to the right — a long way to drag.
            Button {
                if let start = forecastFocusStart { windowStart = start }
            } label: {
                Label("Run-out", systemImage: "flag.checkered")
                    .font(.system(size: 11))
            }
            .buttonStyle(.borderless)
            .disabled(forecastFocusStart == nil)
            .help("Jump ahead to the projected finish line")
        }
    }

    /// Drag-to-pan, laid over the plot area. Uses `proxy.plotAreaSize.width`, not the view's width:
    /// the Y-axis gutter is real width the X-domain does not span, so measuring the whole view
    /// would pan a few percent off-scale — 100 points of drag moving more than 100 points' worth
    /// of time.
    private func panGesture(plotWidth: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { value in
                let base = panAnchor ?? effectiveStart
                if panAnchor == nil { panAnchor = base }
                NSCursor.closedHand.set()
                windowStart = clamp(pannedStart(
                    base: base,
                    translationX: value.translation.width,
                    plotWidth: plotWidth,
                    interval: range.interval
                ))
            }
            .onEnded { _ in
                panAnchor = nil
                NSCursor.openHand.set()
                endPan()
            }
    }

    /// Re-latch to live when a drag finishes at (or all but at) the live position. Without this
    /// the chart would *look* live while being pinned to an absolute date, and would appear to
    /// drift left on its own as each new sample advanced `defaultStart`.
    private func endPan() {
        guard let pinned = windowStart else { return }
        let live = clamp(defaultStart)
        if abs(pinned.timeIntervalSince(live)) <= Self.relatchTolerance { windowStart = nil }
    }

    /// One sampling interval's worth of slack: closer to the live edge than the next sample will
    /// move it, so "near enough" really is indistinguishable from latched.
    private static let relatchTolerance: TimeInterval = 4 * 60

    /// Visible span, with the time included on ranges of a day or less — scrolled into the
    /// forecast, a bare "Jul 28 – Jul 28" says nothing about where you are.
    private var windowLabel: String {
        let dayMonth: Date.FormatStyle = .dateTime.month(.abbreviated).day()
        guard range.interval <= 86400 else {
            return "\(domainStart.formatted(dayMonth)) – \(domainEnd.formatted(dayMonth))"
        }
        let stamped: Date.FormatStyle = .dateTime.month(.abbreviated).day().hour().minute()
        let sameDay = Calendar.current.isDate(domainStart, inSameDayAs: domainEnd)
        let end = sameDay
            ? domainEnd.formatted(.dateTime.hour().minute())
            : domainEnd.formatted(stamped)
        return "\(domainStart.formatted(stamped)) – \(end)"
    }

    /// Split into one `@ChartContentBuilder` group per layer, bottom to top. Not organisational
    /// taste: as a single literal body this exceeded what the type-checker will solve, and Charts
    /// reports that as a hard "unable to type-check in reasonable time" error.
    private var burnChart: some View {
        Chart {
            workHourBandMarks
            dayDividerMarks
            idealPaceMarks
            seriesMarks
            overRateMarks
            latestPointMarks
            forecastMarks
            weeklyPaceMarks
            futureWeeklyCeilingMarks
            finishLineMarks
            nowDividerMark
            weeklySessionThresholdMark
        }
        .chartYScale(domain: 0...100)
        .chartXScale(domain: domainStart ... domainEnd)
        .chartYAxis {
            AxisMarks(values: [0, 25, 50, 75, 100]) { value in
                AxisGridLine()
                AxisValueLabel {
                    if let percent = value.as(Int.self) { Text("\(percent)%") }
                }
                .font(.system(size: 10))
            }
        }
        .chartXAxis {
            let axis = xAxisStyle
            AxisMarks(values: xAxisTicks) { value in
                AxisGridLine()
                AxisValueLabel {
                    if let date = value.as(Date.self), shouldLabelTick(date) {
                        if usesDayLabels {
                            // Day labels have their own pass below (at midnight), so the
                            // 9:00/18:00 hour ticks only need the time, not a repeated date.
                            Text(date, format: .dateTime.hour().minute())
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        } else {
                            VStack(spacing: 1) {
                                Text(date, format: .dateTime.month(.abbreviated).day())
                                if axis.showTime {
                                    Text(date, format: .dateTime.hour().minute())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .font(.system(size: 10))
                        }
                    }
                }
            }
            if usesDayLabels {
                AxisMarks(values: dayLabelTicks) { value in
                    AxisValueLabel {
                        if let date = value.as(Date.self) {
                            Text(date, format: .dateTime.month(.abbreviated).day())
                                .font(.system(size: 10))
                        }
                    }
                }
            }
        }
        .chartLegend(.hidden)   // replaced by the unified custom legend below the chart
        .chartForegroundStyleScale(domain: seriesLegendOrder, range: seriesLegendOrder.map(color(forSeries:)))
        .chartOverlay { proxy in
            // A transparent hit area over the marks. `chartOverlay` (not a plain `.gesture` on the
            // Chart) both sits above the marks and hands us the plot geometry the pan needs.
            GeometryReader { geo in
                let plot = geo[proxy.plotAreaFrame]
                ZStack(alignment: .topLeading) {
                    Rectangle()
                        .fill(Color.clear)
                        .contentShape(Rectangle())
                        .gesture(panGesture(plotWidth: proxy.plotAreaSize.width), including: canPan ? .all : .none)
                        .onHover { inside in
                            // Signals "this is draggable" before the user tries. push/pop pairs with
                            // enter/exit; the drag callbacks use `.set()` so they don't nest a second push.
                            if inside { NSCursor.openHand.push() } else { NSCursor.pop() }
                        }
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let location): hoverLocation = location
                            case .ended: hoverLocation = nil
                            }
                        }
                    // Hidden mid-drag: the window is moving under the cursor, so a readout would
                    // only flicker between whatever lines pass by.
                    if panAnchor == nil, let location = hoverLocation,
                       let hit = hoverHit(at: location, plot: plot, proxy: proxy) {
                        hoverReadout(hit, plot: plot)
                    }
                }
            }
        }
    }

    /// How close (in points, vertically) the cursor must be to a line for the readout to latch on.
    private static let hoverSnapDistance: CGFloat = 10

    private struct HoverHit {
        let date: Date
        let percent: Double
        let series: String
        let point: CGPoint      // overlay coordinates of the snapped point on the line
    }

    /// Every polyline the chart draws that is worth reading a value off, in the same series
    /// naming `color(forSeries:)` understands. The over-rate overlay is left out: it traces the
    /// session line exactly, so the session line already answers for it.
    private var hoverableLines: [(series: String, points: [(Date, Double)])] {
        var lines: [(series: String, points: [(Date, Double)])] = []
        let recorded = Dictionary(grouping: visibleBurnSeries, by: \.series)
        for series in seriesLegendOrder {
            if let points = recorded[series] { lines.append((series, points.map { ($0.date, $0.percent) })) }
        }
        for forecast in chartForecasts { lines.append((forecast.series, forecast.points)) }
        lines.append(contentsOf: idealPaceLines)
        return lines
    }

    /// The line point nearest the cursor vertically at the cursor's time, if one is within
    /// `hoverSnapDistance`. Ties go to the earlier line in `hoverableLines`, i.e. recorded data
    /// over projections over the ideal-pace reference.
    private func hoverHit(at location: CGPoint, plot: CGRect, proxy: ChartProxy) -> HoverHit? {
        guard plot.contains(location),
              let date: Date = proxy.value(atX: location.x - plot.minX) else { return nil }
        var best: HoverHit?
        var bestDistance = Self.hoverSnapDistance
        for line in hoverableLines {
            guard let percent = interpolatedPercent(line.points, at: date),
                  let y = proxy.position(forY: percent) else { continue }
            let distance = abs(plot.minY + y - location.y)
            if distance < bestDistance {
                bestDistance = distance
                best = HoverHit(date: date, percent: percent, series: line.series,
                                point: CGPoint(x: location.x, y: plot.minY + y))
            }
        }
        return best
    }

    /// Crosshair through the snapped point, with the exact value badged on the right edge of the
    /// plot (over the Y-axis labels) and the exact time badged under it (over the X-axis labels).
    @ViewBuilder
    private func hoverReadout(_ hit: HoverHit, plot: CGRect) -> some View {
        let tint = color(forSeries: hit.series)
        Path { path in
            path.move(to: CGPoint(x: hit.point.x, y: plot.minY))
            path.addLine(to: CGPoint(x: hit.point.x, y: plot.maxY))
            path.move(to: CGPoint(x: plot.minX, y: hit.point.y))
            path.addLine(to: CGPoint(x: plot.maxX, y: hit.point.y))
        }
        .stroke(tint.opacity(0.6), style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
        .allowsHitTesting(false)

        Circle()
            .fill(tint)
            .frame(width: 7, height: 7)
            .position(hit.point)
            .allowsHitTesting(false)

        hoverBadge(String(format: "%.1f%%", hit.percent), tint: tint)
            .fixedSize()
            .alignmentGuide(.leading) { _ in -(plot.maxX + 2) }
            .alignmentGuide(.top) { d in -(hit.point.y - d.height / 2) }
            .allowsHitTesting(false)

        hoverBadge(hit.date.formatted(.dateTime.month(.abbreviated).day().hour().minute()), tint: tint)
            .fixedSize()
            .alignmentGuide(.leading) { d in -(hit.point.x - d.width / 2) }
            .alignmentGuide(.top) { _ in -(plot.maxY + 2) }
            .allowsHitTesting(false)
    }

    private func hoverBadge(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .monospacedDigit()
            .foregroundColor(.white)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 4).fill(tint))
    }

    @ChartContentBuilder
    private var workHourBandMarks: some ChartContent {
        ForEach(workHourBands, id: \.start) { band in
            RectangleMark(
                xStart: .value("Start", band.start),
                xEnd: .value("End", band.end),
                yStart: .value("Low", 0),
                yEnd: .value("High", 100)
            )
            .foregroundStyle(workHourTint.opacity(0.09))
        }
    }

    @ChartContentBuilder
    private var dayDividerMarks: some ChartContent {
        ForEach(usesDayLabels ? dayLabelTicks : [], id: \.self) { day in
            RuleMark(x: .value("Day", day))
                .foregroundStyle(Color.secondary.opacity(0.4))
                .lineStyle(StrokeStyle(lineWidth: 1))
        }
    }

    /// Dashed "ideal pace" reference per window — rising from 0 % at the window's start to 100 %
    /// at its reset (weekly exclusions are configurable). Under the real series.
    @ChartContentBuilder
    private var idealPaceMarks: some ChartContent {
        ForEach(Array(idealPaceLines.enumerated()), id: \.offset) { index, line in
            ForEach(line.points, id: \.0) { point in
                LineMark(
                    x: .value("Time", point.0),
                    y: .value("Used %", point.1),
                    series: .value("Window", "ideal-\(index)")
                )
                .foregroundStyle(color(forSeries: line.series).opacity(0.4))
                .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [4, 4]))
            }
        }
    }

    @ChartContentBuilder
    private var seriesMarks: some ChartContent {
        ForEach(visibleBurnSeries) { point in
            LineMark(
                x: .value("Time", point.date),
                y: .value("Used %", point.percent),
                series: .value("Window", point.series)
            )
            .foregroundStyle(by: .value("Window", point.series))
            .interpolationMethod(.linear)
        }
    }

    /// Thick red overlay on the Session (5h) line where it climbed faster than normal, drawn after
    /// the series lines so it sits on top. Each segment gets its own series id so contiguous
    /// segments don't get bridged across gaps.
    @ChartContentBuilder
    private var overRateMarks: some ChartContent {
        ForEach(Array(overRateSegments.enumerated()), id: \.offset) { index, segment in
            ForEach([segment.start, segment.end], id: \.date) { sample in
                LineMark(
                    x: .value("Time", sample.date),
                    y: .value("Used %", sample.session),
                    series: .value("Window", "over-rate-\(index)")
                )
                .foregroundStyle(overRateTint)
                .lineStyle(StrokeStyle(lineWidth: 4, lineCap: .round))
            }
        }
    }

    @ChartContentBuilder
    private var latestPointMarks: some ChartContent {
        ForEach(latestBurnPoints) { point in
            PointMark(
                x: .value("Time", point.date),
                y: .value("Used %", point.percent)
            )
            .foregroundStyle(by: .value("Window", point.series))
            .symbolSize(42)
        }
    }

    /// Where each live window is headed from "now" on, at the pace measured so far. Thicker and far
    /// more opaque than the ideal-pace dashes, and on a longer dash, so the two never read as the
    /// same line where they overlap to the right of "now".
    @ChartContentBuilder
    private var forecastMarks: some ChartContent {
        ForEach(chartForecasts) { forecast in
            ForEach(forecast.points, id: \.0) { point in
                LineMark(
                    x: .value("Time", point.0),
                    y: .value("Used %", point.1),
                    series: .value("Window", "forecast-\(forecast.series)")
                )
                .foregroundStyle(color(forSeries: forecast.series).opacity(0.85))
                .lineStyle(StrokeStyle(lineWidth: 2.5, lineCap: .round, dash: [8, 4]))
            }
        }
    }

    @ChartContentBuilder
    private var weeklySessionThresholdMark: some ChartContent {
        if let snapshot, let weeklyLimitedSessionBudget,
           let sessionReset = snapshot.session.resetsAt, let weeklyReset = snapshot.weekly?.resetsAt {
            // The threshold describes only the two current quota windows.
            let start = max(domainStart, nowAnchor)
            let end = min(domainEnd, sessionReset, weeklyReset)
            if start < end {
                let percent = snapshot.session.usedPercent + weeklyLimitedSessionBudget
                // Active when the 5h forecast actually climbs to the threshold; otherwise it is a
                // limit this window will not meet at the current pace, drawn faint.
                let active = weeklyLimitedSessionBudget == 0 || currentThresholdReached
                RuleMark(
                    xStart: .value("Start", start),
                    xEnd: .value("End", end),
                    y: .value("5h threshold for 7d exhaustion", percent)
                )
                .foregroundStyle(Color.orange.opacity(active ? 1 : 0.4))
                .lineStyle(StrokeStyle(lineWidth: active ? 1.5 : 1, dash: [2, 3]))
                .annotation(position: percent >= 90 ? .bottom : .top, spacing: 4) {
                    Text(weeklyLimitedSessionBudget == 0
                        ? "7d already exhausted"
                        : active
                            ? "7d runs out at ≈\(Int(percent.rounded()))% of 5h"
                            : "7d limit at ≈\(Int(percent.rounded()))% of 5h · not reached at this pace")
                        .foregroundColor(active ? .primary : .secondary)
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 4).fill(Color(NSColor.windowBackgroundColor)))
                }
            }
        }
    }

    /// The 7d ceiling of each later 5-hour window, as an orange dashed segment across that window.
    /// Only on the short ranges, where a 5-hour window is wide enough to read.
    @ChartContentBuilder
    private var futureWeeklyCeilingMarks: some ChartContent {
        if isShortRange {
            ForEach(Array(futureWeeklyCeilings.enumerated()), id: \.offset) { index, ceiling in
                // Faint where the window's 5h usage at the current pace stays below its ceiling.
                LineMark(
                    x: .value("Time", ceiling.start),
                    y: .value("7d ceiling %", ceiling.level),
                    series: .value("Window", "ceiling-\(index)")
                )
                .foregroundStyle(Color.orange.opacity(ceiling.reached ? 0.85 : 0.45))
                .lineStyle(StrokeStyle(lineWidth: ceiling.reached ? 1.5 : 1, dash: [2, 3]))
                LineMark(
                    x: .value("Time", ceiling.end),
                    y: .value("7d ceiling %", ceiling.level),
                    series: .value("Window", "ceiling-\(index)")
                )
                .foregroundStyle(Color.orange.opacity(ceiling.reached ? 0.85 : 0.45))
                .lineStyle(StrokeStyle(lineWidth: ceiling.reached ? 1.5 : 1, dash: [2, 3]))
            }
        }
    }

    /// The weekly line at the 5-hour pace. Dotted, so it reads as a scenario beside the solid recorded
    /// line and the dashed API forecast.
    @ChartContentBuilder
    private var weeklyPaceMarks: some ChartContent {
        ForEach(Array(weeklyAtSessionPace.enumerated()), id: \.offset) { _, point in
            LineMark(
                x: .value("Time", point.0),
                y: .value("Used %", point.1),
                series: .value("Window", "weekly-at-session-pace")
            )
            .foregroundStyle(Color.green.opacity(0.85))
            .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, dash: [2, 3]))
        }
    }

    /// The finish line itself: a vertical rule where a window is projected to hit 100 %, with the
    /// clock time called out at the crossing.
    @ChartContentBuilder
    private var finishLineMarks: some ChartContent {
        ForEach(Array(chartForecasts.filter { $0.exhaustsAt != nil }.enumerated()), id: \.element.id) { index, forecast in
            let runOut = forecast.exhaustsAt ?? nowAnchor
            RuleMark(x: .value("Runs out", runOut))
                .foregroundStyle(color(forSeries: forecast.series).opacity(0.55))
                .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [3, 4]))
            PointMark(x: .value("Runs out", runOut), y: .value("Used %", forecast.cappedByWeekly ? forecast.percentAtReset : 100))
                .foregroundStyle(forecast.cappedByWeekly ? Color.orange : color(forSeries: forecast.series))
                .symbol(.diamond)
                .symbolSize(58)
                // Each finish line's label sits a row lower than the last, so two windows that
                // run out at nearly the same time don't print over each other.
                .annotation(position: .bottomTrailing, spacing: 6 + CGFloat(index) * 18) {
                    // Down-and-right of the 100 % crossing: down keeps the label inside the plot
                    // (the macOS 14 overflow-resolution API is off-limits at this deployment
                    // target), and right keeps it off the climbing line, which approaches from
                    // the left. Past the crossing the forecast runs flat along 100 %, well above.
                    Text(forecast.cappedByWeekly
                        ? "7d out \(runOut, format: .dateTime.hour().minute())"
                        : "\(forecast.shortName) out \(runOut, format: .dateTime.hour().minute())")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(forecast.cappedByWeekly ? Color.orange : color(forSeries: forecast.series))
                }
        }
    }

    /// The current time, and with it the boundary between what was recorded and what is merely
    /// projected. Deliberately the most emphatic vertical on the chart: solid and full-contrast
    /// against the dashed, muted gridlines, and badged rather than plain-labeled. Once the chart
    /// pans freely, "where am I relative to now" stops being obvious from position alone, and a
    /// dashed line sitting at 100 % must never read as something that already happened.
    @ChartContentBuilder
    private var nowDividerMark: some ChartContent {
        RuleMark(x: .value("Now", nowAnchor))
            .foregroundStyle(Color.primary.opacity(0.55))
            .lineStyle(StrokeStyle(lineWidth: 1.5))
            .annotation(position: .top, spacing: 3) {
                Text("NOW \(nowAnchor, format: .dateTime.hour().minute())")
                    .font(.system(size: 9, weight: .semibold))
                    .monospacedDigit()
                    .foregroundColor(.primary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(
                        Capsule().fill(Color.primary.opacity(0.12))
                    )
                    .overlay(
                        Capsule().stroke(Color.primary.opacity(0.28), lineWidth: 0.5)
                    )
            }
    }

    /// One legend for everything the chart draws — line series and background bands — so every
    /// color is spelled out in a single place under the chart. Band swatches only appear when
    /// that band can be drawn for the current range.
    private var chartLegend: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 16) {
                ForEach(seriesLegendOrder, id: \.self) { series in
                    legendItem(Circle().fill(color(forSeries: series)).frame(width: 9, height: 9), series)
                }
            }
            HStack(spacing: 16) {
                if isShortRange {
                    legendItem(bandSwatch(workHourTint.opacity(0.18)), "Work hours (9:00–18:00)")
                    legendItem(
                        Capsule().fill(overRateTint).frame(width: 18, height: 4),
                        "Faster than normal (>20 %/h)"
                    )
                }
                legendItem(
                    HStack(spacing: 2) {
                        ForEach(0..<3, id: \.self) { _ in
                            Capsule().fill(Color.secondary).frame(width: 4, height: 2)
                        }
                    },
                    "Ideal pace (100 % at reset)"
                )
            }
            if !chartForecasts.isEmpty {
                HStack(spacing: 16) {
                    legendItem(
                        HStack(spacing: 3) {
                            ForEach(0..<2, id: \.self) { _ in
                                Capsule().fill(Color.secondary).frame(width: 8, height: 2.5)
                            }
                        },
                        "Forecast at the current pace"
                    )
                    if isShortRange, !futureWeeklyCeilings.isEmpty {
                        legendItem(
                            HStack(spacing: 2) {
                                ForEach(0..<3, id: \.self) { _ in
                                    Capsule().fill(Color.orange).frame(width: 3, height: 2)
                                }
                            },
                            "7d ceiling (later 5h)"
                        )
                    }
                    if !weeklyAtSessionPace.isEmpty {
                        legendItem(
                            HStack(spacing: 2) {
                                ForEach(0..<3, id: \.self) { _ in
                                    Capsule().fill(Color.green).frame(width: 3, height: 2)
                                }
                            },
                            "Weekly at the 5h pace"
                        )
                    }
                    legendItem(
                        Rectangle().fill(Color.secondary).frame(width: 1.5, height: 11),
                        "Projected run-out (◆ = hits 100 %)"
                    )
                }
            }
        }
    }

    /// The projection in plain text, so the forecast is readable without scrolling to it — and so
    /// the run-out time on the chart has a written figure to be checked against.
    @ViewBuilder
    private var forecastSummary: some View {
        if !forecasts.isEmpty || conversionLine != nil || ceilingLine != nil {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(forecasts) { forecast in
                    HStack(spacing: 6) {
                        Image(systemName: forecastSymbol(forecast))
                            .font(.system(size: 10))
                            .foregroundColor(color(forSeries: forecast.series))
                            .frame(width: 12)
                        Text(forecastLine(forecast))
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                }
                if let conversionLine {
                    Text(conversionLine).font(.system(size: 11)).foregroundColor(.secondary)
                }
                if let headroomLine {
                    Text(headroomLine).font(.system(size: 11)).foregroundColor(.secondary)
                }
                if let ceilingLine {
                    Text(ceilingLine).font(.system(size: 11)).foregroundColor(.secondary)
                }
            }
        }
    }

    private func forecastSymbol(_ forecast: BurnForecast) -> String {
        if !forecast.paceKnown { return "minus.circle" }
        return forecast.exhaustsAt == nil ? "checkmark.circle" : "flame.fill"
    }

    private func forecastLine(_ forecast: BurnForecast) -> String {
        if forecast.cappedByWeekly, let runOut = forecast.exhaustsAt {
            return "\(forecast.series): at the current 5h pace, 7d runs out first at \(stamp(runOut)), holding it at \(Int(forecast.percentAtReset.rounded()))% of 5h."
        }
        let line = ownPaceLine(forecast)
        // Two weekly run-outs on one chart read as a contradiction unless each names its pace.
        guard forecast.series == "Weekly", let paceRunOut = weeklyPaceRunOut,
              forecast.exhaustsAt.map({ paceRunOut < $0 }) ?? true else { return line }
        return "\(line) That is the week's average pace; at the current 5h pace it runs out \(stamp(paceRunOut))."
    }

    /// Where the weekly line at the 5h pace reaches 100 %, if it does before the weekly reset.
    private var weeklyPaceRunOut: Date? {
        weeklyAtSessionPace.first { $0.1 >= 100 }?.0
    }

    private func ownPaceLine(_ forecast: BurnForecast) -> String {
        // Matches the menu's "Early" chip: no pace worth trusting yet, so claim nothing beyond
        // where the window resets.
        guard forecast.paceKnown else {
            return "\(forecast.series): too early to project a run-out — resets \(stamp(forecast.resetsAt))."
        }
        guard let runOut = forecast.exhaustsAt else {
            return "\(forecast.series): lands at \(Int(forecast.percentAtReset.rounded()))% by \(stamp(forecast.resetsAt)) — won't run out."
        }
        guard let inTime = forecast.timeToExhaust, inTime > 0 else {
            return "\(forecast.series): exhausted — refills \(stamp(forecast.resetsAt))."
        }
        let early = forecast.resetsAt.timeIntervalSince(runOut)
        return "\(forecast.series): runs out \(stamp(runOut)) — in \(formatDuration(inTime)), \(formatDuration(early)) before its reset."
    }

    /// Clock time for anything inside the next day, date and time beyond it — a weekly reset five
    /// days out needs the day, a session run-out in 40 minutes does not.
    private func stamp(_ date: Date) -> String {
        Calendar.current.isDateInToday(date)
            ? date.formatted(.dateTime.hour().minute())
            : date.formatted(.dateTime.weekday(.abbreviated).hour().minute())
    }

    private func legendItem(_ swatch: some View, _ label: String) -> some View {
        HStack(spacing: 6) {
            swatch
            Text(label).font(.system(size: 11)).foregroundColor(.secondary)
        }
    }

    private func bandSwatch(_ fill: Color) -> some View {
        RoundedRectangle(cornerRadius: 2)
            .fill(fill)
            .frame(width: 18, height: 11)
            .overlay(RoundedRectangle(cornerRadius: 2).stroke(Color.secondary.opacity(0.3), lineWidth: 0.5))
    }

    /// Grey bands over 9:00–18:00 each day, so the burn curve reads against work hours at a
    /// glance. Ranges up to a week are zoomed in enough for day-by-day
    /// banding to mean anything. Spans the visible domain, not the data, so bands fill the whole
    /// window even when scrolled to a region with sparse samples.
    private var workHourBands: [(start: Date, end: Date)] {
        guard isShortRange else { return [] }
        let lo = domainStart, hi = domainEnd
        guard hi > lo else { return [] }
        let calendar = Calendar.current
        var bands: [(start: Date, end: Date)] = []
        var day = calendar.startOfDay(for: lo)
        while day <= hi {
            if let start = calendar.date(byAdding: .hour, value: 9, to: day),
               let end = calendar.date(byAdding: .hour, value: 18, to: day),
               start < hi, end > lo {
                bands.append((max(start, lo), min(end, hi)))
            }
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        return bands
    }

    /// Stretches where the 5h session line climbed faster than "normal", highlighted on the
    /// line itself. Hidden on 14d/30d, where any active climb exceeds the threshold and the
    /// highlight would swallow the whole line.
    private var overRateSegments: [(start: UsageSample, end: UsageSample)] {
        isShortRange ? fastBurnSegments(in: visibleSamples) : []
    }

    /// "Ideal pace" polylines for every quota window visible in the sampled history — a dashed
    /// reference rising from 0 % at a window's start to 100 % at its reset. 5h session windows
    /// open on activity, so their starts come from the recorded samples; 7d windows reset on a
    /// fixed schedule, so past ones sit at exact multiples of the duration back from the known
    /// reset. Points beyond the visible domain are left in — `chartXScale` clips them, and the
    /// off-screen neighbour keeps the slope correct where a line enters/leaves the window.
    private var idealPaceLines: [(series: String, points: [(Date, Double)])] {
        let lo = domainStart, hi = domainEnd
        guard hi > lo else { return [] }
        var lines: [(series: String, points: [(Date, Double)])] = []

        // Straight 0→100 % line: the right reference for a 5h session, which is spent within a
        // single day with no weekend to account for.
        func addLinear(_ series: String, windowStart: Date, duration: TimeInterval) {
            let end = windowStart.addingTimeInterval(duration)
            guard end > lo, windowStart < hi else { return }
            lines.append((series, [(windowStart, 0), (end, 100)]))
        }

        // Weekly reference uses the selected calendar exclusions, with a linear fallback.
        // `cutAt` ends the line early where the window was reset before its schedule.
        func addWeekdayPaced(_ series: String, windowStart: Date, duration: TimeInterval, cutAt: Date? = nil) {
            let end = min(cutAt ?? .distantFuture, windowStart.addingTimeInterval(duration))
            guard end > lo, windowStart < hi else { return }
            let points = weekdayPacedPoints(windowStart: windowStart, duration: duration,
                                            excludeWeekends: excludeWeekends, excludeNights: excludeNights)?
                .map { ($0.date, $0.percent) }
                ?? [(windowStart, 0), (windowStart.addingTimeInterval(duration), 100)]
            lines.append((series, cutPolyline(points, at: end)))
        }

        // Per-session ideal lines only where a 5h window is wide enough to read; on 14d/30d
        // they would be dozens of near-vertical dashes across the whole chart.
        if isShortRange {
            let sessionDuration: TimeInterval = 5 * 3600
            let sessionResets = snapshot?.session.resetsAt
            var windows = sessionWindows(in: visibleSamples, duration: sessionDuration, lastResetsAt: sessionResets)
            // Scrolled into the forecast there are no samples left, so the call above yields
            // nothing — yet the open window's ideal pace is exactly what the projection is meant
            // to be compared against out there. Take it straight from the known reset.
            if let reset = sessionResets, !windows.contains(where: { $0.end == reset }) {
                windows.append((reset.addingTimeInterval(-sessionDuration), reset))
            }
            for window in windows {
                addLinear("Session (5h)", windowStart: window.start, duration: sessionDuration)
            }
        }

        // A weekly window reset ahead of its schedule (a quota grant) keeps the schedule: the
        // next reset is still the old one. So the window splits at the observed drop — the old
        // reference stops there, and a fresh one climbs from 0 % at the drop to 100 % at the
        // scheduled reset. Without this the line ran on from the scheduled start, sitting at
        // ~50 % right where the real usage restarted from zero.
        func addPeriodic(_ series: String, _ window: RateWindow?) {
            guard let window, let resetsAt = window.resetsAt else { return }
            let duration = window.windowDuration
            let early = offScheduleResets(samples.compactMap { s in s.weekly.map { (s.date, $0) } },
                                          resetsAt: resetsAt, duration: duration)
            for windowStart in periodicWindowStarts(resetsAt: resetsAt, duration: duration, visibleFrom: lo, visibleTo: hi) {
                let windowEnd = windowStart.addingTimeInterval(duration)
                var paceStart = windowStart
                for cut in early.filter({ $0 > windowStart && $0 < windowEnd }) + [windowEnd] {
                    addWeekdayPaced(series, windowStart: paceStart,
                                    duration: windowEnd.timeIntervalSince(paceStart), cutAt: cut)
                    paceStart = cut
                }
            }
        }
        // Only the two shared limits get an ideal-pace reference: the 5h session (above) and the
        // overall 7d weekly. The per-model scoped window (e.g. Fable) is deliberately left without
        // one — its line would just crowd the chart alongside the weekly it tracks closely.
        addPeriodic("Weekly", snapshot?.weekly)
        return lines
    }

    /// Ticks anchored at midnight and stepped by `xAxisStyle`, instead of Charts' automatic
    /// `.stride`, which anchors wherever the data happens to start — an arbitrary offset that
    /// would just as often miss 9:00/18:00 as hit them. Anchoring at midnight with a stride
    /// that divides both 9 and 24 (3h, used for 1d/7d) makes those work-hour band edges land
    /// exactly on a tick every time, and keeps every other tick evenly spaced around them.
    /// Spans the visible domain so ticks stay put as the window scrolls.
    private var xAxisTicks: [Date] {
        let lo = domainStart, hi = domainEnd
        guard hi > lo else { return [] }
        let calendar = Calendar.current
        let axis = xAxisStyle
        var tick = calendar.startOfDay(for: lo)
        var ticks: [Date] = []
        while tick <= hi {
            if tick >= lo { ticks.append(tick) }
            guard let next = calendar.date(byAdding: axis.unit, value: axis.count, to: tick) else { break }
            tick = next
        }
        return ticks
    }

    /// Multi-day labels, kept as their own axis pass at midnight — 2 ticks (6h) clear of the
    /// previous day's 18:00 and 3 ticks (9h) clear of this day's 9:00 — so they read as a
    /// separate "which day" row instead of colliding with the hour labels.
    private var dayLabelTicks: [Date] {
        xAxisTicks.filter { Calendar.current.component(.hour, from: $0) == 0 }
    }

    /// Tick stride keyed off the fixed visible window width (`range.interval`), so labels never
    /// collapse to a repeated date the way an auto `.stride` would over a ~1-day span. Short
    /// windows also show the time so ticks within one day stay distinct.
    private var xAxisStyle: (unit: Calendar.Component, count: Int, showTime: Bool) {
        switch range.hours {
        case ...9: return (.hour, 1, true)
        case ...168: return (.hour, 3, true)
        case ...288: return (.day, 1, false)
        case ...480: return (.day, 2, false)
        default: return (.day, 3, false)
        }
    }

    // On multi-day hourly grids, label only midnight and the two work-hour edges.
    private var usesDayLabels: Bool { isShortRange && range.hours > 36 }

    private func shouldLabelTick(_ date: Date) -> Bool {
        guard usesDayLabels else { return true }
        let hour = Calendar.current.component(.hour, from: date)
        return hour == 9 || hour == 18
    }

    /// Fixed per-role colors so a series keeps its color across range filters. Without this,
    /// SwiftUI Charts assigns colors positionally from the default palette based on which
    /// series happen to be present — the scoped-model line would jump between orange and
    /// purple depending on whether legacy "Sonnet (7d)"/"Opus (7d)" samples fall in range.
    private func color(forSeries series: String) -> Color {
        switch series {
        case "Session (5h)": return .blue
        case "Weekly": return .green
        case "Sonnet (7d)": return .orange
        case "Opus (7d)": return .red
        default: return .purple // scoped-model line, e.g. "Fable (7d)" — matches the card above
        }
    }

    /// Which series ever appear across the whole recorded history — computed from the full
    /// (not the visible) set so the legend and color scale stay stable while scrolling.
    private var presentSeries: Set<String> {
        var present: Set<String> = ["Session (5h)"]
        for sample in samples {
            if sample.weekly != nil { present.insert("Weekly") }
            if sample.opus != nil { present.insert("Opus (7d)") }
            if sample.sonnet != nil { present.insert("Sonnet (7d)") }
            if sample.scoped != nil {
                present.insert(sample.scopedModel.map { "\($0) (7d)" } ?? "Model (7d)")
            }
        }
        return present
    }

    /// Stable legend order: fixed windows first, then any per-model series present.
    private var seriesLegendOrder: [String] {
        let fixed = ["Session (5h)", "Weekly", "Opus (7d)", "Sonnet (7d)"]
        let present = presentSeries
        var order = fixed.filter(present.contains)
        order.append(contentsOf: present.subtracting(fixed).sorted())
        return order
    }

    /// Burn points for the visible window only — the lines the chart draws while scrolled to
    /// this slice.
    private var visibleBurnSeries: [BurnPoint] {
        var points: [BurnPoint] = []
        for sample in visibleSamples {
            points.append(BurnPoint(date: sample.date, series: "Session (5h)", percent: sample.session))
            if let weekly = sample.weekly {
                points.append(BurnPoint(date: sample.date, series: "Weekly", percent: weekly))
            }
            if let opus = sample.opus {
                points.append(BurnPoint(date: sample.date, series: "Opus (7d)", percent: opus))
            }
            if let sonnet = sample.sonnet {
                points.append(BurnPoint(date: sample.date, series: "Sonnet (7d)", percent: sonnet))
            }
            if let scoped = sample.scoped {
                let label = sample.scopedModel.map { "\($0) (7d)" } ?? "Model (7d)"
                points.append(BurnPoint(date: sample.date, series: label, percent: scoped))
            }
        }
        // A series with a single in-window point can't draw a line — it would only add a
        // stray legend entry and a lone dot.
        let counts = Dictionary(grouping: points, by: \.series).mapValues(\.count)
        return points.filter { counts[$0.series, default: 0] >= 2 }
    }

    /// Dots at the most recent recorded value per series. Only computed while that reading is
    /// inside the visible window — scrolled away from it, into history or into the forecast, the
    /// domain would clip these anyway, so there is nothing to draw.
    private var latestBurnPoints: [BurnPoint] {
        guard let last = samples.last, last.date >= domainStart, last.date <= domainEnd else { return [] }
        var points = [BurnPoint(date: last.date, series: "Session (5h)", percent: last.session)]
        if let weekly = last.weekly {
            points.append(BurnPoint(date: last.date, series: "Weekly", percent: weekly))
        }
        if let opus = last.opus {
            points.append(BurnPoint(date: last.date, series: "Opus (7d)", percent: opus))
        }
        if let sonnet = last.sonnet {
            points.append(BurnPoint(date: last.date, series: "Sonnet (7d)", percent: sonnet))
        }
        if let scoped = last.scoped {
            let label = last.scopedModel.map { "\($0) (7d)" } ?? "Model (7d)"
            points.append(BurnPoint(date: last.date, series: label, percent: scoped))
        }
        return points
    }
}

private enum StatisticsTab: String, CaseIterable, Identifiable {
    case usage
    case activity

    var id: Self { self }
    var title: String { self == .usage ? "Usage" : "Activity" }
    var icon: String { self == .usage ? "chart.xyaxis.line" : "clock" }
}

private struct HistoryRange: RawRepresentable, Equatable {
    // Give each scale a similar amount of slider travel.
    static let steps = Array(6...48)
        + Array(stride(from: 51, through: 168, by: 3))
        + Array(stride(from: 180, through: 720, by: 12))

    let index: Int
    var hours: Int { Self.steps[index] }
    var interval: TimeInterval { Double(hours) * 3600 }
    var title: String {
        let days = hours / 24, remainder = hours % 24
        if days == 0 { return "\(hours)h" }
        return remainder == 0 ? "\(days)d" : "\(days)d \(remainder)h"
    }

    init(index: Int) { self.index = index }

    // Preserve stored presets and their existing telemetry values.
    private static let presets = ["sixHours": 6, "twelveHours": 12, "oneDay": 24,
                                  "sevenDays": 168, "fourteenDays": 336, "thirtyDays": 720]
    var rawValue: String { Self.presets.first { $0.value == hours }?.key ?? String(hours) }

    init?(rawValue: String) {
        guard let hours = Self.presets[rawValue] ?? Int(rawValue),
              let index = Self.steps.firstIndex(of: hours) else { return nil }
        self.index = index
    }
}

struct BurnPoint: Identifiable {
    let id = UUID()
    let date: Date
    let series: String
    let percent: Double
}

/// New left edge of the visible window after dragging `translationX` points horizontally, at a
/// fixed zoom of `interval` seconds across `plotWidth` points. Dragging **right** pulls earlier
/// time into view, so the window moves *backwards* — the content follows the cursor, as with any
/// grab-and-move surface. `base` is the window start captured when the gesture began, since
/// `DragGesture.translation` is cumulative from that instant rather than a per-frame delta.
/// A zero or negative plot width (a chart laid out at zero size) yields `base` unchanged, which
/// keeps a divide-by-zero from throwing the window to a nonsense date.
func pannedStart(base: Date, translationX: CGFloat, plotWidth: CGFloat, interval: TimeInterval) -> Date {
    guard plotWidth > 0 else { return base }
    let secondsPerPoint = interval / Double(plotWidth)
    return base.addingTimeInterval(-Double(translationX) * secondsPerPoint)
}

/// Value of a date-ordered polyline at `date`, linearly interpolated between its neighbouring
/// vertices — what the chart draws there with `.linear` interpolation. nil outside the line's
/// span, so a line that starts or stops mid-chart never answers for time it does not cover.
func interpolatedPercent(_ points: [(Date, Double)], at date: Date) -> Double? {
    guard let first = points.first, let last = points.last,
          date >= first.0, date <= last.0 else { return nil }
    guard let upper = points.firstIndex(where: { $0.0 >= date }) else { return nil }
    if upper == 0 { return first.1 }
    let (d0, v0) = points[upper - 1]
    let (d1, v1) = points[upper]
    let span = d1.timeIntervalSince(d0)
    guard span > 0 else { return v1 }
    return v0 + (v1 - v0) * date.timeIntervalSince(d0) / span
}

/// Where one quota window is headed, as a polyline the chart can draw to the right of "now".
/// `points` are unlabeled `(Date, Double)` pairs to match `idealPaceLines`, which Charts' `ForEach`
/// keys by `\.0`.
struct BurnForecast: Identifiable {
    let series: String
    let points: [(Date, Double)]
    /// When the line reaches 100 % — the projected finish line. nil when the window is projected
    /// to survive all the way to its reset.
    let exhaustsAt: Date?
    let resetsAt: Date
    let percentAtReset: Double
    /// Time from the anchor to exhaustion, so captions can quote the same figure the menu does.
    let timeToExhaust: TimeInterval?
    /// False when there is no trustworthy pace to extrapolate from — either the window is minutes
    /// old, or its tier is still `.early`. The line is then flat at the current level and marks
    /// only where the reset falls, so captions must not present it as a projection.
    let paceKnown: Bool
    /// True when the weekly quota runs out before this window would: the line is then cut at the
    /// level where the weekly quota is spent, and `exhaustsAt` marks that moment.
    var cappedByWeekly: Bool = false

    var id: String { series }

    /// Short label for on-chart annotations, where "Session (5h)" is more than fits.
    var shortName: String { series.split(separator: " ").first.map(String.init) ?? series }
}

/// Build a forecast straight off a live `RateWindow`, reusing its own pace figures rather than
/// re-deriving them — that way the chart's run-out time and the menu's "exhausts in …" are the
/// same number by construction, not by coincidence.
///
/// The same applies to *withholding* a forecast: while `paceTier` is `.early` the whole-window
/// average is noise on a tiny denominator, and `Recommender` deliberately makes no exhaustion
/// claim. Minutes into a window the burn rate is already non-nil, so without this gate the chart
/// would plant a confident finish line at the exact moment the menu shows an "Early" chip and says
/// nothing — a contradiction that would appear at the start of every single session.
func burnForecast(series: String, window: RateWindow, kind: WindowKind, now: Date) -> BurnForecast? {
    guard let resetsAt = window.resetsAt else { return nil }
    let trusted = window.paceTier(kind: kind) != .early
    return burnForecastShape(
        series: series,
        usedPercent: window.usedPercent,
        timeToExhaustion: trusted ? window.timeToExhaustion : nil,
        projectedUsageAtReset: trusted ? window.projectedUsageAtReset : nil,
        resetsAt: resetsAt,
        now: now
    )
}

/// Shape of a projected line: from the last measurement forward, climbing at the pace implied by
/// `timeToExhaustion` until it hits 100 %, then flat along 100 % up to the reset — which is what
/// actually happens, since a spent quota stays spent until it refills. A window projected to
/// survive simply ends at its reset at `projectedUsageAtReset`, with no finish line. With no
/// measurable rate yet the line is flat at the current level: still worth drawing, because it
/// marks where the reset falls. Returns nil when the reset is already behind `now` (a stale
/// snapshot) — there is nothing left to project.
func burnForecastShape(
    series: String,
    usedPercent: Double,
    timeToExhaustion: TimeInterval?,
    projectedUsageAtReset: Double?,
    resetsAt: Date,
    now: Date
) -> BurnForecast? {
    guard resetsAt > now else { return nil }
    let used = min(100, max(0, usedPercent))

    // Already spent: a measured fact, not a forecast, so the finish line is behind us not ahead.
    if used >= 100 {
        return BurnForecast(series: series, points: [(now, 100), (resetsAt, 100)],
                            exhaustsAt: now, resetsAt: resetsAt, percentAtReset: 100,
                            timeToExhaust: 0, paceKnown: true)
    }

    if let remaining = timeToExhaustion, remaining >= 0 {
        let exhaustsAt = now.addingTimeInterval(remaining)
        if exhaustsAt <= resetsAt {
            var points: [(Date, Double)] = [(now, used), (exhaustsAt, 100)]
            if exhaustsAt < resetsAt { points.append((resetsAt, 100)) }
            return BurnForecast(series: series, points: points, exhaustsAt: exhaustsAt,
                                resetsAt: resetsAt, percentAtReset: 100,
                                timeToExhaust: remaining, paceKnown: true)
        }
    }

    let atReset = min(100, max(used, projectedUsageAtReset ?? used))
    return BurnForecast(series: series, points: [(now, used), (resetsAt, atReset)],
                        exhaustsAt: nil, resetsAt: resetsAt, percentAtReset: atReset,
                        timeToExhaust: nil,
                        paceKnown: timeToExhaustion != nil || projectedUsageAtReset != nil)
}

/// Stretches where the 5h-session line rose faster than "normal" — normal being the pace that
/// spends the whole 5h window over exactly 5h of wall-clock (burn rate 1.0 = 20 %/h). Slope is
/// measured between consecutive samples; a drop in percent is a window reset, which breaks the
/// segment (no segment spans a reset). `samples` is expected chronological (the history store is
/// append-only and keeps timestamps in place).
func fastBurnSegments(in samples: [UsageSample], ratePerHour: Double = 20) -> [(start: UsageSample, end: UsageSample)] {
    var segments: [(start: UsageSample, end: UsageSample)] = []
    for (a, b) in zip(samples, samples.dropFirst()) {
        let dtHours = (b.t - a.t) / 3600
        guard dtHours > 0 else { continue }
        let delta = b.session - a.session
        guard delta > 0 else { continue }           // reset or flat — not a segment
        if delta / dtHours > ratePerHour { segments.append((a, b)) }
    }
    return segments
}

/// Estimated span of every 5h session window visible in `samples`. A drop in the session
/// percent is a reset — the precisely observable END of a window — so completed windows
/// anchor there (midpoint of the two samples around the drop) and extend exactly `duration`
/// back. The still-open window at the tail has no drop yet: its end is the API-reported
/// `lastResetsAt` when available, otherwise its start is back-projected from the first
/// sample where the percent begins to climb. Flat tail runs with no reset date yield nothing.
///
/// A drop only counts as a reset if the session had climbed to at least `minResetPeak` first:
/// the endpoint occasionally reports a lone 1 % blip during an idle stretch, and treating that
/// as a reset would draw a full 5-hour ideal-pace diagonal back across hours of genuine
/// inactivity — a session that never happened.
func sessionWindows(
    in samples: [UsageSample],
    duration: TimeInterval = 5 * 3600,
    lastResetsAt: Date? = nil,
    minResetPeak: Double = 5
) -> [(start: Date, end: Date)] {
    var windows: [(start: Date, end: Date)] = []
    var runStart = 0
    for i in samples.indices {
        let isTail = i == samples.count - 1
        let drops = !isTail && samples[i + 1].session < samples[i].session && samples[i].session >= minResetPeak
        guard drops || isTail else { continue }
        if drops {
            let gap = samples[i + 1].date.timeIntervalSince(samples[i].date)
            let reset = samples[i].date.addingTimeInterval(gap / 2)
            windows.append((reset.addingTimeInterval(-duration), reset))
            runStart = i + 1
        } else if let reset = lastResetsAt {
            windows.append((reset.addingTimeInterval(-duration), reset))
        } else if let climb = (runStart..<i).first(where: { samples[$0 + 1].session > samples[$0].session }) {
            let anchor = samples[climb]
            let start = anchor.date.addingTimeInterval(-anchor.session / 100 * duration)
            windows.append((start, start.addingTimeInterval(duration)))
        }
    }
    return windows
}

/// Spread 100 % over eligible seconds, keeping excluded local calendar periods flat.
/// Calendar boundaries preserve midnight/08:00 through daylight-saving transitions.
/// Returns nil if there is no eligible time, allowing a linear fallback.
func weekdayPacedPoints(windowStart: Date, duration: TimeInterval,
                        excludeWeekends: Bool = true, excludeNights: Bool = false,
                        calendar cal: Calendar = .current) -> [(date: Date, percent: Double)]? {
    let windowEnd = windowStart.addingTimeInterval(duration)
    var segments: [(end: Date, excluded: Bool)] = []
    var t = windowStart
    while t < windowEnd {
        let dayStart = cal.startOfDay(for: t)
        guard let nextDay = cal.date(byAdding: .day, value: 1, to: dayStart), nextDay > t else { return nil }
        let morning = cal.date(bySettingHour: 8, minute: 0, second: 0, of: dayStart)!
        let boundary = excludeNights && t < morning ? morning : nextDay
        let segEnd = min(boundary, windowEnd)
        let weekday = cal.component(.weekday, from: t)
        let excluded = (excludeWeekends && (weekday == 1 || weekday == 7))
            || (excludeNights && t < morning)
        segments.append((segEnd, excluded))
        t = segEnd
    }
    var segStart = windowStart
    var workSeconds = 0.0
    for seg in segments {
        if !seg.excluded { workSeconds += seg.end.timeIntervalSince(segStart) }
        segStart = seg.end
    }
    guard workSeconds > 0 else { return nil }
    var points: [(date: Date, percent: Double)] = [(windowStart, 0)]
    var cum = 0.0
    segStart = windowStart
    for seg in segments {
        if !seg.excluded { cum += seg.end.timeIntervalSince(segStart) / workSeconds * 100 }
        points.append((seg.end, cum))
        segStart = seg.end
    }
    return points
}

/// Starts of every `duration`-long window whose span overlaps the visible range, walking back
/// from a known `resetsAt`. The stop test is `end > visibleFrom` (not `end - duration <
/// visibleTo`): when the visible range is scrolled entirely into the past, the newest windows
/// sit to its right and must be stepped over rather than ending the walk — otherwise the window
/// actually on screen is missed and its ideal-pace line disappears.
func periodicWindowStarts(resetsAt: Date, duration: TimeInterval, visibleFrom: Date, visibleTo: Date) -> [Date] {
    guard duration > 0 else { return [] }
    var starts: [Date] = []
    var end = resetsAt
    while end > visibleFrom {
        let windowStart = end.addingTimeInterval(-duration)
        if windowStart < visibleTo { starts.append(windowStart) }
        end = end.addingTimeInterval(-duration)
    }
    return starts
}

/// Resets of a fixed-schedule window that happened off its schedule: a drop in percent from at
/// least `minPeak`, placed at the midpoint between the two samples, and farther than `tolerance`
/// from every scheduled boundary (multiples of `duration` from `resetsAt`). Scheduled resets are
/// already handled by `periodicWindowStarts`; the tolerance absorbs the sampling gap around them.
func offScheduleResets(_ points: [(Date, Double)], resetsAt: Date, duration: TimeInterval,
                       minPeak: Double = 5, tolerance: TimeInterval = 2 * 3600) -> [Date] {
    guard duration > 0, points.count > 1 else { return [] }
    var resets: [Date] = []
    for i in 1..<points.count where points[i].1 < points[i - 1].1 && points[i - 1].1 >= minPeak {
        let gap = points[i].0.timeIntervalSince(points[i - 1].0)
        let reset = points[i - 1].0.addingTimeInterval(gap / 2)
        let phase = reset.timeIntervalSince(resetsAt).truncatingRemainder(dividingBy: duration)
        let fromBoundary = min(abs(phase), duration - abs(phase))
        if fromBoundary > max(tolerance, gap / 2) { resets.append(reset) }
    }
    return resets
}

/// A date-ordered polyline ending at `date`: vertices past it dropped, the last one placed on
/// `date` at the interpolated value. Unchanged when `date` is at or beyond its end.
func cutPolyline(_ points: [(Date, Double)], at date: Date) -> [(Date, Double)] {
    guard let last = points.last, date < last.0,
          let value = interpolatedPercent(points, at: date) else { return points }
    return points.filter { $0.0 < date } + [(date, value)]
}

#if DEBUG
/// Sanity-checks the slope/reset logic on synthetic samples; called once at launch in DEBUG.
func runFastBurnSegmentsSelfCheck() {
    func s(_ minutes: Double, _ pct: Double) -> UsageSample {
        UsageSample(t: minutes * 60, session: pct, weekly: nil, scoped: nil,
                    scopedModel: nil, sonnet: nil, opus: nil, sessionResetsAt: nil, weeklyResetsAt: nil)
    }
    // 0→5 % in 4 min = 75 %/h (fires); then 5→1 % is a reset, so exactly one segment.
    assert(fastBurnSegments(in: [s(0, 0), s(4, 5), s(8, 1)]).count == 1)
    // 1 % in 4 min = 15 %/h — below the 20 %/h normal, so no segment.
    assert(fastBurnSegments(in: [s(0, 0), s(4, 1)]).isEmpty)

    // Reset at 5→1 (between minutes 4 and 8) ends a completed window anchored at the drop
    // midpoint (minute 6); the tail run has no reset date and no climb, so nothing more.
    let dur: TimeInterval = 300 * 60
    let completed = sessionWindows(in: [s(0, 0), s(4, 5), s(8, 1)], duration: dur)
    assert(completed.count == 1)
    assert(completed[0].end == Date(timeIntervalSince1970: 6 * 60))
    assert(completed[0].start == completed[0].end.addingTimeInterval(-dur))
    // With the API reset known, the open tail window anchors exactly there.
    let reset = Date(timeIntervalSince1970: 200 * 60)
    let open = sessionWindows(in: [s(0, 0), s(4, 5)], duration: dur, lastResetsAt: reset)
    assert(open.count == 1 && open[0].end == reset)
    // No reset date: the tail back-projects 1 % → 3 min before the climb sample.
    let projected = sessionWindows(in: [s(0, 1), s(4, 5)], duration: dur)
    assert(projected.count == 1)
    assert(projected[0].start == Date(timeIntervalSince1970: -3 * 60))
    // Flat run, no reset date — no window.
    assert(sessionWindows(in: [s(0, 3), s(4, 3)]).isEmpty)
    // A lone 1 % blip dropping back to 0 is NOT a reset (peak 1 % < 5 %), so it adds no
    // completed window — only the API-known tail window remains. Without the peak gate this
    // would be 2 windows, the spurious one drawing a 5h diagonal across an idle stretch.
    let blip = sessionWindows(in: [s(0, 0), s(4, 1), s(8, 0)], duration: dur, lastResetsAt: reset)
    assert(blip.count == 1 && blip[0].end == reset)
    // A real drop from a meaningful peak (50 % → 0) still counts as a reset.
    let real = sessionWindows(in: [s(0, 0), s(4, 50), s(8, 0)], duration: dur, lastResetsAt: reset)
    assert(real.count == 2)

    // offScheduleResets: the scheduled weekly drop (5 min after the boundary) is ignored, an
    // early drop mid-window (quota grant, 100 % → 0) is reported at the samples' midpoint.
    let weekDur: TimeInterval = 7 * 86400
    let sched = Date(timeIntervalSince1970: 1_700_000_000)
    let weekPts: [(Date, Double)] = [
        (sched.addingTimeInterval(-600), 96), (sched.addingTimeInterval(300), 0),
        (sched.addingTimeInterval(3 * 86400), 100), (sched.addingTimeInterval(3 * 86400 + 900), 0),
        (sched.addingTimeInterval(3 * 86400 + 1800), 1)
    ]
    let early = offScheduleResets(weekPts, resetsAt: sched.addingTimeInterval(weekDur), duration: weekDur)
    assert(early == [sched.addingTimeInterval(3 * 86400 + 450)])
    // cutPolyline ends a line at the cut, interpolating the last vertex.
    let cut = cutPolyline([(sched, 0), (sched.addingTimeInterval(100), 100)], at: sched.addingTimeInterval(25))
    assert(cut.count == 2 && abs(cut[1].1 - 25) < 1e-9)
    assert(cutPolyline([(sched, 0), (sched.addingTimeInterval(100), 100)], at: sched.addingTimeInterval(200)).count == 2)

    // Weekend-aware weekly pacing — structural invariants only, so the check is timezone-robust
    // (no absolute-percentage assumptions that depend on the machine's calendar/zone).
    let cal = Calendar.current
    let wkStart = cal.startOfDay(for: Date(timeIntervalSince1970: 1_700_000_000))
    let wk = weekdayPacedPoints(windowStart: wkStart, duration: 7 * 86400)!
    assert(wk.first!.percent == 0)                                   // starts at 0
    assert(abs(wk.last!.percent - 100) < 0.001)                      // reaches exactly 100 at reset
    assert(zip(wk, wk.dropFirst()).allSatisfy { $0.percent <= $1.percent + 1e-9 })  // never decreases
    // The climb accumulated over segments that begin on a Sat/Sun is ~0 (those days are flat),
    // while the whole line climbs 100 — so the weekend really is where it plateaus.
    let weekendClimb = zip(wk, wk.dropFirst()).reduce(0.0) { acc, pair in
        let weekday = cal.component(.weekday, from: pair.0.date)
        return acc + (weekday == 1 || weekday == 7 ? pair.1.percent - pair.0.percent : 0)
    }
    assert(weekendClimb < 0.001)

    // periodicWindowStarts: a visible range scrolled entirely into the PAST of the reset still
    // yields the window covering it. This is the regression that once drew nothing when scrolled
    // back — the walk must step over the newer windows sitting to the range's right.
    let wReset = Date(timeIntervalSince1970: 1_700_000_000)
    let wDur: TimeInterval = 7 * 86400
    let from = wReset.addingTimeInterval(-14 * 86400), to = wReset.addingTimeInterval(-13 * 86400)
    let starts = periodicWindowStarts(resetsAt: wReset, duration: wDur, visibleFrom: from, visibleTo: to)
    assert(!starts.isEmpty)
    assert(starts.allSatisfy { $0 < to && $0.addingTimeInterval(wDur) > from })   // each overlaps the range

    // Drag-to-pan conversion. Sign first: dragging right pulls earlier time into view, so the
    // window start moves BACKWARDS — get this backwards and the chart fights the cursor.
    let panBase = Date(timeIntervalSince1970: 1_700_000_000)
    let sixHours: TimeInterval = 6 * 3600
    assert(pannedStart(base: panBase, translationX: 100, plotWidth: 800, interval: sixHours) < panBase)
    assert(pannedStart(base: panBase, translationX: -100, plotWidth: 800, interval: sixHours) > panBase)
    // Scale: half the plot width is half the visible interval, exactly.
    assert(pannedStart(base: panBase, translationX: 400, plotWidth: 800, interval: sixHours)
           == panBase.addingTimeInterval(-sixHours / 2))
    // A full plot width pans by exactly one window, whatever the zoom.
    for interval in [sixHours, 86400, 30 * 86400] as [TimeInterval] {
        assert(pannedStart(base: panBase, translationX: -640, plotWidth: 640, interval: interval)
               == panBase.addingTimeInterval(interval))
    }
    assert(pannedStart(base: panBase, translationX: 0, plotWidth: 800, interval: sixHours) == panBase)
    // Zero-width plot: no movement, rather than a divide-by-zero flinging the window to a bad date.
    assert(pannedStart(base: panBase, translationX: 250, plotWidth: 0, interval: sixHours) == panBase)

    // Forecast shapes — the lines the chart draws to the right of "now".
    let fNow = Date(timeIntervalSince1970: 1_700_000_000)
    let fReset = fNow.addingTimeInterval(4 * 3600)
    // Projected to run out: rises to 100 % at the run-out instant, then flat to the reset.
    let runsOut = burnForecastShape(series: "Session (5h)", usedPercent: 50,
                                    timeToExhaustion: 3600, projectedUsageAtReset: 150,
                                    resetsAt: fReset, now: fNow)!
    assert(runsOut.exhaustsAt == fNow.addingTimeInterval(3600))
    assert(runsOut.timeToExhaust == 3600)
    assert(runsOut.points.count == 3)
    assert(runsOut.points[0].1 == 50 && runsOut.points[1].1 == 100 && runsOut.points[2].1 == 100)
    assert(runsOut.points[2].0 == fReset)
    assert(runsOut.shortName == "Session")
    // Survives the window: one segment ending at the reset, no finish line.
    let survives = burnForecastShape(series: "Weekly", usedPercent: 40,
                                     timeToExhaustion: 40 * 3600, projectedUsageAtReset: 62,
                                     resetsAt: fReset, now: fNow)!
    assert(survives.exhaustsAt == nil && survives.timeToExhaust == nil)
    assert(survives.points.count == 2 && abs(survives.points[1].1 - 62) < 1e-9)
    // Exhaustion landing exactly on the reset is not a flat tail — just the two points.
    let exact = burnForecastShape(series: "Weekly", usedPercent: 40, timeToExhaustion: 4 * 3600,
                                  projectedUsageAtReset: 100, resetsAt: fReset, now: fNow)!
    assert(exact.exhaustsAt == fReset && exact.points.count == 2)
    // Already spent: flat at 100 %, and the finish line is now rather than a future instant.
    let spent = burnForecastShape(series: "Weekly", usedPercent: 100, timeToExhaustion: 0,
                                  projectedUsageAtReset: 100, resetsAt: fReset, now: fNow)!
    assert(spent.exhaustsAt == fNow && spent.points.allSatisfy { $0.1 == 100 })
    // No measurable rate yet — flat at the current level, still marking where the reset falls.
    let flat = burnForecastShape(series: "Session (5h)", usedPercent: 12, timeToExhaustion: nil,
                                 projectedUsageAtReset: nil, resetsAt: fReset, now: fNow)!
    assert(flat.exhaustsAt == nil && !flat.paceKnown)
    assert(flat.points.count == 2 && flat.points[0].1 == 12 && flat.points[1].1 == 12)
    assert(runsOut.paceKnown && survives.paceKnown && spent.paceKnown)
    // A reset already behind us is a stale snapshot — nothing to project.
    assert(burnForecastShape(series: "Weekly", usedPercent: 10, timeToExhaustion: 3600,
                             projectedUsageAtReset: 20,
                             resetsAt: fNow.addingTimeInterval(-60), now: fNow) == nil)
    // The early-warmup gate. Minutes into a 5h window a burn rate already exists, but the menu
    // withholds every exhaustion claim while the tier is `.early` — so the chart must withhold its
    // finish line too. This is the state at the start of every single session.
    let fresh = RateWindow(usedPercent: 8, windowDuration: 5 * 3600,
                           resetsAt: Date().addingTimeInterval(4 * 3600 + 50 * 60))  // ~10m elapsed
    assert(fresh.paceTier(kind: .session) == .early)
    assert(fresh.timeToExhaustion != nil)   // a rate exists — the tier gate is what withholds, not nil-ness
    let freshForecast = burnForecast(series: "Session (5h)", window: fresh, kind: .session, now: Date())!
    assert(freshForecast.exhaustsAt == nil && !freshForecast.paceKnown)
    // Past the gate the same window does get a finish line.
    let mature = RateWindow(usedPercent: 90, windowDuration: 5 * 3600,
                            resetsAt: Date().addingTimeInterval(3600))               // 4h elapsed
    assert(mature.paceTier(kind: .session) != .early)
    let matureForecast = burnForecast(series: "Session (5h)", window: mature, kind: .session, now: Date())!
    assert(matureForecast.paceKnown && matureForecast.exhaustsAt != nil)

    // Wired to a live RateWindow, the forecast stays inside that window: it never projects past
    // the window's own reset, and the line never falls. Asserted as invariants rather than exact
    // figures — `RateWindow`'s pace properties read the wall clock, so two reads of the same
    // property differ by microseconds and an equality check on them would flake.
    let live = RateWindow(usedPercent: 60, windowDuration: 5 * 3600,
                          resetsAt: Date().addingTimeInterval(2 * 3600))
    let liveReset = live.resetsAt!
    let liveForecast = burnForecast(series: "Session (5h)", window: live, kind: .session, now: Date())!
    assert(liveForecast.resetsAt == liveReset)
    assert(liveForecast.points.allSatisfy { $0.0 <= liveReset })
    assert((liveForecast.exhaustsAt ?? liveReset) <= liveReset)
    assert(liveForecast.points.count >= 2)
    assert(zip(liveForecast.points, liveForecast.points.dropFirst()).allSatisfy { $0.1 <= $1.1 + 1e-9 })
}
#endif
