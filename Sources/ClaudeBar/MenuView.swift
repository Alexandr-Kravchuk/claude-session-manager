import SwiftUI

struct MenuView: View {
    let onOpenStatistics: () -> Void

    @EnvironmentObject var store: UsageStore
    @EnvironmentObject var updater: AutoUpdater
    @Environment(\.openWindow) private var openWindow
    @AppStorage("com.claudebar.fillBarsAsUsed") private var fillBars = false
    @AppStorage(UsageStore.newPaceUIKey) private var newPaceUI = true
    @AppStorage(AutoUpdater.autoUpdateKey) private var autoUpdate = true
    @AppStorage(NotificationManager.enabledKey) private var notificationsEnabled = true
    @AppStorage(LimitAlertPresenter.enabledKey) private var limitDialogEnabled = true

    @AppStorage(Telemetry.enabledKey) private var telemetryEnabled = false

    var body: some View {
        VStack(spacing: 0) {
            headerSection
            Divider()
            if let snap = store.snapshot {
                let weeklyBudget = store.weeklyLimitedSessionBudget
                windowRow(
                    title: "Session (5 hours)",
                    window: snap.session,
                    icon: "clock.fill",
                    kind: .session,
                    weeklyLimitAt: weeklyBudget.map { snap.session.usedPercent + $0 },
                    weeklyRunOut: weeklyRunsOutIn(session: snap.session, budget: weeklyBudget)
                )
                if let points = weeklyBudget {
                    WeeklySessionBudgetText(points: points)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)
                }
                if let weekly = snap.weekly {
                    Divider().padding(.horizontal, 16)
                    windowRow(title: "Weekly", window: weekly, icon: "calendar", kind: .weekly)
                }
                if let scoped = snap.scopedWeekly {
                    Divider().padding(.horizontal, 16)
                    let title = snap.scopedModelName.map { "\($0) (weekly)" } ?? "Model (weekly)"
                    windowRow(title: title, window: scoped, icon: "sparkle", kind: .weekly)
                }
            } else if let error = store.errorMessage {
                errorSection(message: error)
            } else {
                loadingSection
            }
            Divider()
            footerSection
        }
        .frame(width: 340)
        .background(Color(NSColor.windowBackgroundColor))
        .onAppear {
            Telemetry.feature("menu_opened")
            Task { await store.refreshIfStale() }
        }
        .onChange(of: fillBars) { Telemetry.setting("fill_bars_as_used", enabled: $0) }
        .onChange(of: newPaceUI) { Telemetry.setting("new_pace_ui", enabled: $0) }
        .onChange(of: notificationsEnabled) { Telemetry.setting("limit_notifications", enabled: $0) }
        .onChange(of: limitDialogEnabled) { Telemetry.setting("critical_limit_dialog", enabled: $0) }
        .onChange(of: autoUpdate) { Telemetry.setting("auto_update", enabled: $0) }
        .onChange(of: store.launchAtLogin) { Telemetry.setting("launch_at_login", enabled: $0) }
    }

    private var headerSection: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                if store.isDegraded {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                        .font(.system(size: 18))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Data may be outdated")
                            .font(.system(size: 13, weight: .semibold))
                        Group {
                            if let error = store.errorMessage {
                                Text(error)
                            } else if let updated = store.lastUpdated {
                                Text("Updated ") + Text(updated, style: .relative) + Text(" ago")
                            }
                        }
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                    }
                } else if let rec = store.recommendation {
                    Image(systemName: rec.statusSymbol)
                        .foregroundColor(store.statusColor)
                        .font(.system(size: 18))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(rec.headline)
                            .font(.system(size: 13, weight: .semibold))
                        if let modelLine = rec.modelLine {
                            Text(modelLine)
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                        }
                    }
                } else if store.isLoading {
                    ProgressView().scaleEffect(0.7)
                    Text("Loading…").font(.system(size: 13))
                } else {
                    Image(systemName: "bolt.horizontal.circle")
                        .font(.system(size: 18))
                        .foregroundColor(.secondary)
                    Text("Claude Code Limits").font(.system(size: 13, weight: .semibold))
                }
                Spacer()
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private func windowRow(
        title: String, window: RateWindow, icon: String, kind: WindowKind, weeklyLimitAt: Double? = nil,
        weeklyRunOut: TimeInterval? = nil
    ) -> some View {
        if newPaceUI {
            paceRow(title: title, window: window, icon: icon, kind: kind, weeklyLimitAt: weeklyLimitAt, weeklyRunOut: weeklyRunOut)
        } else {
            legacyRow(title: title, window: window, icon: icon, weeklyLimitAt: weeklyLimitAt, weeklyRunOut: weeklyRunOut)
        }
    }

    @ViewBuilder
    /// `reached`: the 5h forecast climbs to the marker before the window resets, so the weekly
    /// limit is the wall this session meets; otherwise the marker is drawn faint, like on the chart.
    private func weeklyLimitMarker(at usedPercent: Double?, reached: Bool, barWidth: CGFloat) -> some View {
        if let usedPercent {
            let barPercent = fillBars ? usedPercent : 100 - usedPercent
            let markerWidth: CGFloat = 3
            let x = barWidth * barPercent / 100 - markerWidth / 2
            Capsule()
                .fill(Color.orange.opacity(reached ? 1 : 0.4))
                .frame(width: markerWidth, height: 9)
                .offset(x: max(0, min(barWidth - markerWidth, x)))
                .help("Estimated weekly limit at ≈\(Int(usedPercent.rounded()))% of 5h used"
                    + (reached ? " — reached at this pace" : " — not reached at this pace"))
                .accessibilityHidden(true)
        }
    }

    // MARK: - New pace UI

    private func paceRow(
        title: String, window: RateWindow, icon: String, kind: WindowKind, weeklyLimitAt: Double?,
        weeklyRunOut: TimeInterval?
    ) -> some View {
        let tier = window.paceTier(kind: kind)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                Spacer(minLength: 4)
                paceChip(tier, window: window)
                // Always primary: the measured level is a fact, the pace verdict is a
                // forecast — they live in separate visual channels.
                Text("\(window.remainingLabel) left")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(.primary)
            }

            paceBar(window: window, tier: tier, weeklyLimitAt: weeklyLimitAt, weeklyLimitReached: weeklyRunOut != nil)

            if let resetIn = window.timeUntilReset {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 9))
                        .foregroundColor(.secondary)
                    Text("Resets in \(formatDuration(resetIn))")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                    Spacer()
                    forecastText(window: window, tier: tier, kind: kind, weeklyRunOut: weeklyRunOut)
                        .lineLimit(1)
                        .layoutPriority(1)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText(title: title, window: window, tier: tier, kind: kind))
    }

    private func paceChip(_ tier: PaceTier, window: RateWindow) -> some View {
        HStack(spacing: 3) {
            Image(systemName: tier.symbol)
                .font(.system(size: 8))
            Text(window.remainingPercent == 0 ? "Exhausted" : tier.word)
                .font(.system(size: 9, weight: .semibold))
        }
        .foregroundColor(tier.color)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Capsule().fill(tier.color.opacity(0.15)))
        .layoutPriority(1)
        .help(chipHelp(window, tier: tier))
    }

    private func chipHelp(_ window: RateWindow, tier: PaceTier) -> String {
        // Early-gated forecasts are deliberately untrusted — don't leak them here.
        guard tier != .early, let projected = window.projectedUsageAtReset else {
            return "Pace vs even burn — no forecast yet"
        }
        return "Pace vs even burn — projected to use \(Int(projected.rounded()))% of this window by reset, at average pace since window start"
    }

    /// The main track measures usage (or remaining quota). A separate thin strip
    /// shows the distance to even pace without extending or obscuring the fill.
    private func paceBar(window: RateWindow, tier: PaceTier, weeklyLimitAt: Double?, weeklyLimitReached: Bool) -> some View {
        GeometryReader { geo in
            let width = geo.size.width
            let fraction = min(1, max(0, window.usedPercent / 100))
            let edge = width * (fillBars ? fraction : 1 - fraction)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.secondary.opacity(0.16))
                    .frame(height: 6)
                Capsule()
                    .fill(tier == .runsOut ? Color.red : Color.primary.opacity(0.52))
                    .frame(width: edge, height: 6)

                if let elapsed = window.elapsedFraction {
                    let caret = width * (fillBars ? elapsed : 1 - elapsed)
                    if tier != .early {
                        Capsule()
                            .fill(fraction > elapsed ? Color.red : Color.green.opacity(0.65))
                            .frame(width: abs(edge - caret), height: 2)
                            .offset(x: min(edge, caret), y: 5)
                            .help("Gap to even pace — green is spare quota, red is excess usage")
                    }
                    Rectangle()
                        .fill(Color.primary.opacity(0.9))
                        .frame(width: 2, height: 12)
                        .offset(x: max(0, min(width - 2, caret - 1)))
                        .help("Even-pace mark — the fill should end near here")
                }
                weeklyLimitMarker(at: weeklyLimitAt, reached: weeklyLimitReached, barWidth: width)
            }
            .frame(height: 12)
            .animation(.easeInOut(duration: 0.4), value: window.remainingPercent)
        }
        .frame(height: 12)
    }

    /// Last hour of the session window with half the quota still projected unused.
    private func sessionLateHint(_ window: RateWindow) -> Bool {
        guard let resetIn = window.timeUntilReset, let left = window.projectedLeftAtReset else { return false }
        return resetIn <= 3600 && left >= 50
    }

    @ViewBuilder
    private func forecastText(window: RateWindow, tier: PaceTier, kind: WindowKind, weeklyRunOut: TimeInterval?) -> some View {
        let caption = Font.system(size: 10)
        if let weeklyRunOut {
            // The weekly quota stops this session first — the chart's "7d out" moment.
            Text(weeklyRunOut == 0 ? "Weekly exhausted" : "Weekly runs out in \(weeklyRunOut < 60 ? "<1m" : formatDuration(weeklyRunOut))")
                .font(caption)
                .foregroundColor(.orange)
        } else if kind == .session, sessionLateHint(window),
           let left = window.projectedLeftAtReset, let resetIn = window.timeUntilReset {
            Text("~\(Int(left.rounded()))% expires unused in \(formatDuration(resetIn))")
                .font(caption)
                .foregroundColor(.blue)
        } else {
            switch tier {
            case .early:
                Text("No forecast yet")
                    .font(caption)
                    .italic()
                    .foregroundColor(.secondary)
            case .idle:
                Text("~\(Int((window.projectedLeftAtReset ?? 0).rounded()))% will go unused")
                    .font(caption)
                    .foregroundColor(.blue)
            case .onPace, .hot:
                Text("~\(Int(max(0, window.projectedLeftAtReset ?? 0).rounded()))% left at reset")
                    .font(caption)
                    .foregroundColor(tier == .hot ? .orange : .secondary)
            case .runsOut:
                if window.remainingPercent > 0 {
                    Text(window.runsOutCaption)
                        .font(caption)
                        .foregroundColor(.red)
                }
            }
        }
    }

    private func accessibilityText(title: String, window: RateWindow, tier: PaceTier, kind: WindowKind) -> String {
        let pacePhrase: String
        switch tier {
        case .early: pacePhrase = "no forecast yet"
        case .idle: pacePhrase = "idle pace"
        case .onPace: pacePhrase = "on pace"
        case .hot: pacePhrase = "hot pace"
        case .runsOut: pacePhrase = window.runsOutCaption
        }
        var parts = [
            "\(title): \(window.remainingLabel) left",
            pacePhrase,
        ]
        if kind == .session, sessionLateHint(window), let left = window.projectedLeftAtReset {
            parts.append("about \(Int(left.rounded())) percent expires unused before reset")
        } else if tier != .early, tier != .runsOut, let left = window.projectedLeftAtReset {
            parts.append(left >= 0
                ? "about \(Int(left.rounded())) percent left at reset"
                : "projected to run out before reset")
        }
        return parts.joined(separator: ", ")
    }

    // MARK: - Legacy row

    private func legacyRow(
        title: String, window: RateWindow, icon: String, weeklyLimitAt: Double?, weeklyRunOut: TimeInterval?
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                Spacer()
                Text("\(Int(window.remainingPercent.rounded()))% left")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(colorForWindow(window))
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color.secondary.opacity(0.15))
                        .frame(height: 6)
                    let barPercent = min(100.0, max(0.0, fillBars ? window.usedPercent : window.remainingPercent))
                    RoundedRectangle(cornerRadius: 3)
                        .fill(colorForWindow(window))
                        .frame(width: geo.size.width * CGFloat(barPercent / 100), height: 6)
                        .animation(.easeInOut(duration: 0.4), value: window.remainingPercent)
                    if let projected = window.projectedUsageAtReset {
                        let markerPercent = min(100.0, max(0.0, fillBars ? projected : 100.0 - projected))
                        let markerX = geo.size.width * CGFloat(markerPercent / 100.0)
                        Rectangle()
                            .fill(Color.white.opacity(0.75))
                            .frame(width: 2, height: 9)
                            .offset(x: max(0, min(geo.size.width - 2, markerX - 1)))
                            .animation(.easeInOut(duration: 0.4), value: markerX)
                    }
                    weeklyLimitMarker(at: weeklyLimitAt, reached: weeklyRunOut != nil, barWidth: geo.size.width)
                }
            }
            .frame(height: 9)

            if let resetIn = window.timeUntilReset {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 9))
                        .foregroundColor(.secondary)
                    Text("Resets in \(formatDuration(resetIn))")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                    Spacer()
                    if let weeklyRunOut {
                        // The weekly quota stops this session before the reset this caption projects to.
                        Text(weeklyRunOut == 0 ? "Weekly exhausted" : "Weekly runs out in \(weeklyRunOut < 60 ? "<1m" : formatDuration(weeklyRunOut))")
                            .font(.system(size: 10))
                            .foregroundColor(.orange)
                    } else if let projected = window.projectedUsageAtReset {
                        let atReset = max(0, Int((100.0 - projected).rounded()))
                        Text("~\(atReset)% left at reset")
                            .font(.system(size: 10))
                            .foregroundColor(projected > 90 ? .orange : .secondary)
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func errorSection(message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundColor(.orange)
            Text(message)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var loadingSection: some View {
        HStack {
            ProgressView().scaleEffect(0.8)
            Text("Fetching data…")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
        }
        .padding(.vertical, 16)
    }

    private var footerSection: some View {
        VStack(spacing: 0) {
            HStack {
                Toggle(isOn: Binding(
                    get: { store.launchAtLogin },
                    set: { store.setLaunchAtLogin($0) }
                )) {
                    Text("Launch at Login")
                        .font(.system(size: 11))
                }
                .toggleStyle(.checkbox)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .padding(.bottom, 4)

            HStack {
                Toggle(isOn: $fillBars) {
                    Text("Fill bars as limit is used")
                        .font(.system(size: 11))
                }
                .toggleStyle(.checkbox)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 4)

            HStack {
                Toggle(isOn: Binding(
                    get: { newPaceUI },
                    set: { newPaceUI = $0; store.objectWillChange.send() }
                )) {
                    Text("New pace UI")
                        .font(.system(size: 11))
                }
                .toggleStyle(.checkbox)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 4)

            HStack {
                Toggle(isOn: $notificationsEnabled) {
                    Text("Notify on limit alerts")
                        .font(.system(size: 11))
                }
                .toggleStyle(.checkbox)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 4)

            HStack {
                Toggle(isOn: Binding(
                    get: { limitDialogEnabled },
                    set: { limitDialogEnabled = $0; store.setLimitDialogEnabled($0) }
                )) {
                    Text("Alert dialog on critical limits")
                        .font(.system(size: 11))
                }
                .toggleStyle(.checkbox)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 4)

            HStack {
                Toggle(isOn: Binding(
                    get: { autoUpdate },
                    set: {
                        autoUpdate = $0
                        if $0 { updater.startPeriodicCheck() }
                        else { updater.stopPeriodicCheck() }
                    }
                )) {
                    Text("Auto Update")
                        .font(.system(size: 11))
                }
                .toggleStyle(.checkbox)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 4)

            Divider().padding(.horizontal, 14)

            Toggle("Share anonymous usage statistics", isOn: $telemetryEnabled)
                .toggleStyle(.checkbox)
                .font(.system(size: 11))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)

            Button("About Usage Statistics…") { Telemetry.showDetails() }
                .buttonStyle(.plain)
                .font(.system(size: 10))
                .foregroundColor(.accentColor)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.bottom, 6)

            updateSection

            HStack(spacing: 4) {
                Text("v\(AutoUpdater.currentVersion)")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary.opacity(0.5))
                if let updated = store.lastUpdated {
                    let timeColor = store.isStale ? Color.orange.opacity(0.9) : Color.secondary.opacity(0.7)
                    HStack(spacing: 0) {
                        Text(updated, style: .relative)
                        Text(" ago")
                    }
                        .font(.system(size: 10))
                        .foregroundColor(timeColor)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                Spacer()
                Button {
                    Telemetry.feature("statistics_opened")
                    onOpenStatistics()
                    openWindow(id: StatisticsWindow.id)
                    NSApp.activate(ignoringOtherApps: true)
                } label: {
                    Label("Statistics", systemImage: "chart.bar.xaxis")
                        .font(.system(size: 11))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .buttonStyle(.plain)
                .foregroundColor(.accentColor)

                Divider().frame(height: 14)

                Button {
                    Telemetry.feature("manual_refresh")
                    Task { await store.refresh(force: true) }
                    Task { await updater.checkForUpdates(autoInstall: true) }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                        .font(.system(size: 11))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .buttonStyle(.plain)
                .foregroundColor(.accentColor)
                .disabled(store.isLoading)

                Divider().frame(height: 14)

                Button { NSApp.terminate(nil) } label: {
                    Label("Quit", systemImage: "power")
                        .font(.system(size: 11))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .buttonStyle(.plain)
                .foregroundColor(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }

    @ViewBuilder
    private var updateSection: some View {
        if updater.isUpdating, let progress = updater.progress {
            HStack(spacing: 6) {
                ProgressView().scaleEffect(0.5)
                Text(progress)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            Divider().padding(.horizontal, 14)
        } else if updater.updateAvailable, let version = updater.latestVersion {
            HStack {
                Image(systemName: "arrow.up.circle.fill")
                    .foregroundColor(.accentColor)
                    .font(.system(size: 12))
                Text("v\(version) available")
                    .font(.system(size: 11, weight: .medium))
                Spacer()
                Button("Update") {
                    Telemetry.feature("update_clicked")
                    Task { await updater.performUpdate() }
                }
                .font(.system(size: 11))
                .buttonStyle(.plain)
                .foregroundColor(.accentColor)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            Divider().padding(.horizontal, 14)
        } else if let error = updater.error {
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundColor(.orange)
                    .font(.system(size: 10))
                Text(error)
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                Spacer()
                Button {
                    Task { await updater.checkForUpdates() }
                } label: {
                    Text("Retry")
                        .font(.system(size: 10))
                }
                .buttonStyle(.plain)
                .foregroundColor(.accentColor)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 4)
            Divider().padding(.horizontal, 14)
        }
    }

    private func colorForWindow(_ window: RateWindow) -> Color {
        guard let projected = window.projectedUsageAtReset else { return .green }
        let leftAtReset = 100.0 - projected
        if leftAtReset < 0 { return .red }
        if leftAtReset < 5 { return .yellow }
        return .green
    }
}

extension PaceTier {
    var color: Color {
        switch self {
        case .early: return .secondary
        case .idle: return .blue
        case .onPace: return .green
        case .hot: return .orange
        case .runsOut: return .red
        }
    }
}
