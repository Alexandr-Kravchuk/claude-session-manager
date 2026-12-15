import SwiftUI
import Combine

/// File-scope (not a static member of the @MainActor class) so it can be referenced from a
/// default parameter value — a static let on a @MainActor type is itself main-actor-isolated,
/// which a default-argument expression can't reference without a compiler warning.
private let normalPollInterval: TimeInterval = 300
/// Tighter cadence once a limit is close to the dialog thresholds, so a crossing is caught
/// sooner — without going so low it out-hammers an endpoint that already needs exponential
/// 429 backoff.
private let dangerZonePollInterval: TimeInterval = 120

@MainActor
final class UsageStore: ObservableObject {
    @Published var snapshot: UsageSnapshot?
    @Published var errorMessage: String?
    @Published var isLoading = false
    @Published var lastUpdated: Date?
    @Published var launchAtLogin: Bool = LaunchAtLogin.isEnabled
    /// When the user actually works, recomputed from history.jsonl on launch and on each
    /// new prompt. Feeds the Statistics window and the Recommender's off-hours discounting.
    @Published var activity: ActivityProfile = .empty

    /// Persisted quota-burn samples backing the Statistics window's "usage over time" chart.
    let history = UsageHistoryStore()

    /// Standard macOS banners when a limit crosses into attention-worthy territory.
    private let notifications = NotificationManager()

    /// Focus-stealing dialog for the last-resort case: a limit genuinely about to run out.
    private let limitAlerts = LimitAlertPresenter()

    private var timer: Timer?
    private var rateLimitedUntil: Date?
    private var retryTask: Task<Void, Never>?
    private var activityWatcher: ActivityWatcher?
    private var lastAttempt: Date?
    /// Consecutive 429 count. Drives the exponential backoff; reset to 0 on any success.
    private var rateLimitStreak = 0

    /// Which token source last returned 200, so the next fetch starts with it instead of
    /// always probing the desktop token first — saves the extra request while the desktop
    /// token is server-revoked (401) and we keep succeeding via the CLI keychain token.
    private enum TokenSource { case desktop, cli }
    private var preferredTokenSource: TokenSource?

    /// Backoff doubles with each consecutive 429 — 6 → 12 → 24 → 48 min, capped at 60 —
    /// instead of a flat 5 min. The old flat interval equalled the refresh cadence and
    /// livelocked: every refresh landed just as the window expired, re-probed the still-
    /// active server limit, and re-armed another 5 min, so it never cleared while the app
    /// ran. A base above the cadence plus exponential growth lets the window actually
    /// elapse between probes — even the first window (6 min) outlasts the 5-min timer.
    private static let rateLimitBackoffBase: TimeInterval = 6 * 60
    private static let rateLimitBackoffCap: TimeInterval = 60 * 60
    /// Stop counting consecutive 429s once the backoff has reached the cap (streak 5):
    /// further increments wouldn't change the wait, and this keeps the persisted counter
    /// small and the `1 <<` shift in rateLimitBackoff(forStreak:) safe from overflow.
    private static let maxRateLimitStreak = 6
    private static let staleThreshold: TimeInterval = 10 * 60
    #if DEBUG
    private static let fakeLimitDebugModeActive =
        ProcessInfo.processInfo.environment["CLAUDEBAR_FAKE_LIMIT"] != nil
    #endif
    /// Minimum gap between any two automatic fetches. Bounds every unforced path
    /// (timer, activity, retry) regardless of error state, so a sustained failure
    /// can't turn the 5s ActivityWatcher into an API hammer. Kept below the 60s
    /// scheduleRetry sleep so the token-expired retry is never swallowed by it.
    private static let minFetchInterval: TimeInterval = 45

    // Persisted across launches so a restart mid-window doesn't immediately re-probe.
    private static let rateLimitedUntilKey = "com.claudebar.rateLimitedUntil"
    private static let rateLimitStreakKey = "com.claudebar.rateLimitStreak"

    init() {
        loadPersistedRateLimit()
        reloadActivity()
        notifications.requestAuthorization()
        #if DEBUG
        // CLAUDEBAR_FAKE_LIMIT lets the limit dialog be verified on demand — the real
        // 10%/5% thresholds otherwise depend on actually running the account near empty.
        if ProcessInfo.processInfo.environment["CLAUDEBAR_FAKE_LIMIT"] != nil {
            injectFakeLimitSnapshot()
        }
        #endif
        // Skip the startup probe while a persisted backoff window is still active: probing
        // would hit the live limit and re-arm the backoff. Surface the remaining wait
        // instead; the timer probes once the window elapses.
        if let until = rateLimitedUntil, until > Date() {
            errorMessage = rateLimitedMessage(retryIn: until.timeIntervalSinceNow)
        } else {
            Task { await refresh() }
        }
        scheduleTimer()
        activityWatcher = ActivityWatcher { [weak self] in
            // @MainActor: this closure fires on a non-isolated FSEvents callback, so the Task
            // must opt into main-actor isolation to call these @MainActor members safely
            // (matches scheduleTimer's pattern).
            Task { @MainActor [weak self] in
                self?.reloadActivity()
                await self?.refreshOnActivity()
            }
        }
    }

    /// Re-derive the active-hours profile from history.jsonl. The parse (file read + per-line
    /// JSON) runs off the main actor so a large history file can't stutter the menubar; the
    /// result is assigned back on the main actor.
    func reloadActivity() {
        Task { [weak self] in
            let profile = await Task.detached(priority: .utility) { ActivityHistory.load() }.value
            self?.activity = profile
        }
    }

    deinit {
        timer?.invalidate()
        retryTask?.cancel()
    }

    /// ClaudeBar never refreshes OAuth tokens itself — it reads a token that something else
    /// keeps fresh: the Claude desktop app's encrypted token cache (primary) or the CLI's
    /// keychain token (fallback). See candidateTokens. We only read it and fetch usage.
    /// A manual Refresh (`force: true`) bypasses the usage-endpoint rate-limit backoff.
    func refresh(force: Bool = false) async {
        guard !isLoading else { return }
        #if DEBUG
        // While CLAUDEBAR_FAKE_LIMIT is verifying the dialog, a real fetch landing moments
        // later would find healthy usage and immediately close the fake dialog as
        // "recovered" — defeating the one thing this hook is for. Block every real refresh
        // (timer, activity, manual) for the rest of this debug process, not just the
        // startup one.
        guard !Self.fakeLimitDebugModeActive else { return }
        #endif

        if !force {
            if let until = rateLimitedUntil, until > Date() {
                errorMessage = rateLimitedMessage(retryIn: until.timeIntervalSinceNow)
                return
            }
            // Throttle on last *attempt*, not last success — a frozen lastUpdated
            // during a sustained error must not let callers slip through.
            if let lastAttempt, Date().timeIntervalSince(lastAttempt) < Self.minFetchInterval {
                return
            }
        }

        lastAttempt = Date()
        isLoading = true
        defer { isLoading = false }

        do {
            let response = try await fetchUsageTryingCandidates()
            // A 200 reached us, so we're no longer rate limited — reset the backoff even
            // if the body has no decodable session data.
            clearRateLimit()
            retryTask?.cancel()
            retryTask = nil
            if let snap = UsageSnapshot.from(response) {
                snapshot = snap
                lastUpdated = Date()
                errorMessage = nil
                history.record(snap)
                notifications.evaluate(recommendation)
                limitAlerts.evaluate(snap, weeklyLimitedSessionBudget: weeklyLimitedSessionBudget)
                rescheduleTimer(for: snap)
            } else {
                errorMessage = "No session data from API."
            }
        } catch APIError.unauthorized {
            errorMessage = APIError.unauthorized.errorDescription
        } catch APIError.rateLimited {
            // Only a 429 that starts a *new* window escalates the streak. A manual refresh
            // (force) probes inside an active window; counting those clicks would let the
            // user inflate their own backoff and make the displayed retry time dishonest.
            let now = Date()
            if let until = rateLimitedUntil, until > now {
                errorMessage = rateLimitedMessage(retryIn: until.timeIntervalSinceNow)
            } else {
                rateLimitStreak = min(rateLimitStreak + 1, Self.maxRateLimitStreak)
                let backoff = Self.rateLimitBackoff(forStreak: rateLimitStreak)
                rateLimitedUntil = now.addingTimeInterval(backoff)
                persistRateLimit()
                errorMessage = rateLimitedMessage(retryIn: backoff)
            }
        } catch APIError.tokenExpired {
            errorMessage = APIError.tokenExpired.errorDescription
            scheduleRetry()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Refresh when the menu opens if data is older than ~60s, so the popover shows
    /// fresh numbers without polling the API aggressively in the background.
    func refreshIfStale() async {
        if let lastUpdated, Date().timeIntervalSince(lastUpdated) < 60 { return }
        await refresh()
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try LaunchAtLogin.enable() }
            else { try LaunchAtLogin.disable() }
            launchAtLogin = LaunchAtLogin.isEnabled
        } catch {
            launchAtLogin = LaunchAtLogin.isEnabled
        }
    }

    /// So unchecking "Alert dialog on critical limits" closes an already-open dialog right
    /// away, instead of leaving it up until the next refresh happens to notice the setting.
    func setLimitDialogEnabled(_ enabled: Bool) {
        limitAlerts.settingChanged(enabled: enabled)
    }

    private func refreshOnActivity() async {
        guard retryTask == nil else { return }  // pending retry owns error recovery
        await refresh()  // refresh() self-throttles via lastAttempt, even on errors
    }

    /// The access tokens to try, in priority order: the token the Claude desktop app keeps
    /// continuously fresh in its own encrypted store (so we never refresh the rate-limited
    /// OAuth token endpoint ourselves), then the standalone CLI's keychain token. The
    /// desktop token's `expiresAt` reflects only its *local* clock — the server can revoke
    /// it early (e.g. a `claude login` rotates the session and kills the desktop token),
    /// after which it still looks valid here but returns 401. So we keep the CLI token as a
    /// live fallback instead of committing to the desktop token up front. De-duped, ordered.
    private func candidateTokens() -> [(source: TokenSource, token: String)] {
        var tokens: [(source: TokenSource, token: String)] = []
        // The desktop cache holds several tokens under different scopes; try them all, since
        // the server may have revoked one (e.g. the claude_code session scope after a re-login)
        // while another is still honoured. Without this we'd stop at the first 401 and fall
        // through to the CLI token — surfacing "token expired" with a working token in hand.
        for desktop in DesktopTokenReader.currentTokens() { tokens.append((.desktop, desktop)) }
        if let cli = try? KeychainReader.readCredentials().accessToken { tokens.append((.cli, cli)) }
        var seen = Set<String>()
        var deduped = tokens.filter { seen.insert($0.token).inserted }
        // Start with the source that last worked, so a server-revoked desktop token doesn't
        // cost a wasted 401 probe on every refresh once the CLI token is carrying us.
        if let pref = preferredTokenSource,
           let idx = deduped.firstIndex(where: { $0.source == pref }), idx != 0 {
            deduped.insert(deduped.remove(at: idx), at: 0)
        }
        return deduped
    }

    /// Fetch usage, trying each candidate token until one is accepted; remember the source
    /// that succeeded so the next fetch leads with it. Only an *auth* rejection (401) falls
    /// through to the next token — a 429 or network error is identical for every token, so it
    /// propagates immediately instead of being masked. With no token available at all,
    /// rethrow the keychain's own "run claude login" error.
    private func fetchUsageTryingCandidates() async throws -> OAuthUsageResponse {
        let tokens = candidateTokens()
        guard !tokens.isEmpty else {
            _ = try KeychainReader.readCredentials()   // throws .notFound → "run claude login"
            throw APIError.unauthorized
        }
        var authError = APIError.tokenExpired
        for candidate in tokens {
            do {
                let response = try await OAuthAPI.fetchUsage(accessToken: candidate.token)
                preferredTokenSource = candidate.source
                return response
            }
            catch APIError.tokenExpired { authError = .tokenExpired }
            catch APIError.unauthorized { authError = .unauthorized }
        }
        throw authError
    }

    private func scheduleRetry() {
        guard retryTask == nil else { return }  // already one pending — let it fire
        retryTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 60_000_000_000) } catch { return }
            self?.retryTask = nil   // clear before refresh so next failure can re-schedule
            await self?.refresh()
        }
    }

    /// Twice the dialog's own thresholds, so the faster poll engages a little before a
    /// crossing, not exactly at it. Derived from `LimitAlertPresenter`'s named constants
    /// rather than separate magic numbers, so the two can't silently drift apart.
    private static let dangerZoneSessionThreshold = LimitAlertPresenter.sessionThreshold * 2
    private static let dangerZoneWeeklyThreshold = LimitAlertPresenter.weeklyThreshold * 2

    private func scheduleTimer(interval: TimeInterval = normalPollInterval) {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in await self?.refresh() }
        }
    }

    /// Switches the polling cadence based on how close the latest snapshot is to the
    /// limit-dialog thresholds. Only reschedules when the tier actually changes, so a
    /// healthy run doesn't keep tearing down and rebuilding the same 300s timer. Skipped
    /// entirely when the dialog is disabled — the whole point of polling faster is to feed
    /// it sooner, so there's nothing to gain from the extra requests otherwise.
    private func rescheduleTimer(for snapshot: UsageSnapshot) {
        let nearDanger = LimitAlertPresenter.isEnabled && (
            snapshot.session.remainingPercent < Self.dangerZoneSessionThreshold
            || (snapshot.weekly?.remainingPercent ?? 100) < Self.dangerZoneWeeklyThreshold
            || (snapshot.scopedWeekly?.remainingPercent ?? 100) < Self.dangerZoneWeeklyThreshold
        )
        let target = nearDanger ? dangerZonePollInterval : normalPollInterval
        guard timer?.timeInterval != target else { return }
        scheduleTimer(interval: target)
    }

    /// Exponential backoff for the Nth consecutive 429: 6, 12, 24, 48 min, capped at 60.
    /// `streak` is bounded by maxRateLimitStreak, so the shift can't overflow.
    private static func rateLimitBackoff(forStreak streak: Int) -> TimeInterval {
        let multiplier = TimeInterval(1 << max(streak - 1, 0))
        return min(rateLimitBackoffBase * multiplier, rateLimitBackoffCap)
    }

    private func rateLimitedMessage(retryIn interval: TimeInterval) -> String {
        "Rate limited — retry in \(formatDuration(interval))"
    }

    /// Clear the backoff after a successful fetch so the next limit starts at the base.
    private func clearRateLimit() {
        guard rateLimitedUntil != nil || rateLimitStreak != 0 else { return }
        rateLimitedUntil = nil
        rateLimitStreak = 0
        clearPersistedRateLimit()
    }

    private func persistRateLimit() {
        guard let until = rateLimitedUntil else { return }
        let defaults = UserDefaults.standard
        defaults.set(until.timeIntervalSince1970, forKey: Self.rateLimitedUntilKey)
        defaults.set(rateLimitStreak, forKey: Self.rateLimitStreakKey)
    }

    private func clearPersistedRateLimit() {
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: Self.rateLimitedUntilKey)
        defaults.removeObject(forKey: Self.rateLimitStreakKey)
    }

    /// Restore a rate-limit window that outlived the previous process. If it already
    /// elapsed while we were closed, discard it so the next refresh probes normally.
    private func loadPersistedRateLimit() {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: Self.rateLimitedUntilKey) != nil else { return }
        let until = Date(timeIntervalSince1970: defaults.double(forKey: Self.rateLimitedUntilKey))
        guard until > Date() else {
            clearPersistedRateLimit()
            return
        }
        rateLimitedUntil = until
        rateLimitStreak = defaults.integer(forKey: Self.rateLimitStreakKey)
    }

    /// The "new pace UI" feature flag, shared with MenuView's @AppStorage. On by default.
    static let newPaceUIKey = "com.claudebar.newPaceUI"
    var newPaceUIEnabled: Bool {
        UserDefaults.standard.object(forKey: Self.newPaceUIKey) as? Bool ?? true
    }

    var recommendation: Recommendation? {
        snapshot.map { Recommender(snapshot: $0, newPaceUI: newPaceUIEnabled, activity: activity, weeklyLimitedSessionBudget: weeklyLimitedSessionBudget).recommend() }
    }

    /// The displayed snapshot is older than the staleness threshold, so its
    /// numbers can no longer be trusted as current.
    var isStale: Bool {
        guard let lastUpdated else { return false }
        return Date().timeIntervalSince(lastUpdated) > Self.staleThreshold
    }

    var weeklyLimitedSessionBudget: Double? {
        guard let snapshot, !isStale else { return nil }
        return weeklyLimitedSessionPoints(snapshot: snapshot, samples: history.samples)
    }

    var weeklyConversion: WeeklyConversion? {
        guard let snapshot, !isStale else { return nil }
        return conversionBetweenWindows(samples: history.samples, asOf: snapshot.fetchedAt)
    }

    /// We have data on screen but can't vouch for its freshness — show a warning
    /// rather than a confident health colour.
    var isDegraded: Bool {
        snapshot != nil && isStale
    }

    var menuBarText: String {
        guard let snap = snapshot else { return "C" }
        // Don't anchor on a stale percentage: an old session% for a window that has
        // since reset is exactly the kind of confident-but-wrong number we set out to fix.
        if isStale { return "—" }
        if let sessionRecovery = recoveryText(for: snap.session) {
            return sessionRecovery
        }
        let session = menuBarSegment(kind: .session, window: snap.session)
        // Weekly may be absent (e.g. older API shape); show session alone then.
        guard let weekly = snap.weekly else { return session }
        return "\(session) · \(menuBarSegment(kind: .weekly, window: weekly))"
    }

    var menuBarIcon: String {
        if snapshot == nil {
            return errorMessage == nil ? "bolt.horizontal.circle" : "exclamationmark.triangle.fill"
        }
        if isStale { return "exclamationmark.triangle.fill" }
        if let snap = snapshot, recoveryText(for: snap.session) != nil { return "sunrise.fill" }
        return recommendation?.statusSymbol ?? "bolt.horizontal.circle"
    }

    var statusColor: Color {
        if snapshot == nil || isStale { return .secondary }
        // Headroom = blue: the menubar distinguishes "capacity going to waste"
        // from on-track green.
        if recommendation?.isHeadroom == true { return .blue }
        switch recommendation?.urgency {
        case .low: return .green
        case .medium: return .yellow
        case .high: return .orange
        case .critical: return .red
        case nil: return .secondary
        }
    }

    struct MenuBarItem: Identifiable {
        let id: String
        let symbol: String
        let color: Color
        let text: String
    }

    /// One icon + text per window, each icon coloured by its own window's urgency.
    var menuBarItems: [MenuBarItem] {
        guard let snap = snapshot, !isStale, recoveryText(for: snap.session) == nil else {
            return [MenuBarItem(id: "status", symbol: menuBarIcon, color: statusColor, text: menuBarText)]
        }
        let urgencies = Recommender(snapshot: snap, newPaceUI: newPaceUIEnabled, activity: activity, weeklyLimitedSessionBudget: weeklyLimitedSessionBudget).windowUrgencies()
        var items = [MenuBarItem(
            id: "5h",
            symbol: urgencies.session.statusSymbol,
            color: Self.color(for: urgencies.session),
            text: menuBarSegment(kind: .session, window: snap.session)
        )]
        if let weekly = snap.weekly, let weeklyUrgency = urgencies.weekly {
            items.append(MenuBarItem(
                id: "7d",
                symbol: urgencies.weeklyHeadroom ? "arrow.up.circle.fill" : weeklyUrgency.statusSymbol,
                color: urgencies.weeklyHeadroom ? .blue : Self.color(for: weeklyUrgency),
                text: menuBarSegment(kind: .weekly, window: weekly)
            ))
        }
        return items
    }

    private static func color(for urgency: Urgency) -> Color {
        switch urgency {
        case .low: return .green
        case .medium: return .yellow
        case .high: return .orange
        case .critical: return .red
        }
    }

    private func menuBarSegment(kind: WindowKind, window: RateWindow) -> String {
        let remaining = window.remainingPercent
        switch kind {
        case .session:
            return "5h \(Int(remaining.rounded()))%"
        case .weekly:
            if let recovery = recoveryText(for: window) {
                return "7d \(recovery)"
            }
            if remaining > 0, remaining < 1 { return "7d <1%" }
            return "7d \(Int(remaining.rounded()))%"
        }
    }

    private func recoveryText(for window: RateWindow) -> String? {
        guard window.remainingPercent == 0,
              let resetsAt = window.resetsAt,
              let resetIn = window.timeUntilReset else { return nil }
        return "\(formatResetMoment(resetsAt)) (\(formatDuration(resetIn)))"
    }

    private func formatResetMoment(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.doesRelativeDateFormatting = false
        formatter.setLocalizedDateFormatFromTemplate(Calendar.autoupdatingCurrent.isDateInToday(date) ? "HHmm" : "dMMMHHmm")
        return formatter.string(from: date)
    }

    #if DEBUG
    /// Fabricates a snapshot with the session at 92% used and both weekly windows at 96%,
    /// so `LimitAlertPresenter.evaluate` fires the dialog without waiting on real usage.
    private func injectFakeLimitSnapshot() {
        let resetsAtSession = Date().addingTimeInterval(3600)
        let resetsAtWeekly = Date().addingTimeInterval(3 * 24 * 3600)
        let snap = UsageSnapshot(
            session: RateWindow(usedPercent: 92, windowDuration: 5 * 3600, resetsAt: resetsAtSession),
            weekly: RateWindow(usedPercent: 96, windowDuration: 168 * 3600, resetsAt: resetsAtWeekly),
            scopedWeekly: RateWindow(usedPercent: 96, windowDuration: 168 * 3600, resetsAt: resetsAtWeekly),
            scopedModelName: "Opus"
        )
        snapshot = snap
        lastUpdated = Date()
        limitAlerts.evaluate(snap, weeklyLimitedSessionBudget: weeklyLimitedSessionBudget)
        // Don't let a debug session leave fabricated suppression timestamps behind under
        // the same persisted keys real alerts use.
        limitAlerts.clearDebugState()
    }
    #endif
}
