import Foundation
import Combine

/// One persisted observation of quota utilization. Appended on each successful refresh so
/// the Statistics window can chart how the 5-hour and weekly windows burn over time — data
/// the OAuth endpoint only ever exposes as a single current value, never as a history.
struct UsageSample: Codable {
    let t: Double            // epoch seconds
    let session: Double      // % of the 5-hour window used
    let weekly: Double?      // % of the weekly window used, if present
    let scoped: Double?      // % of the per-model (weekly_scoped) window
    let scopedModel: String? // display name of the scoped model, e.g. "Fable"
    // Legacy per-model fields: kept only so pre-Sonnet-5 history still decodes and charts.
    // New samples never write them (the endpoint stopped populating the fixed windows).
    let sonnet: Double?
    let opus: Double?
    // Older history entries predate reset timestamps.
    let sessionResetsAt: Date?
    let weeklyResetsAt: Date?

    var date: Date { Date(timeIntervalSince1970: t) }
}

/// Append-only log of `UsageSample`s at
/// ~/Library/Application Support/ClaudeBar/usage-history.jsonl. There is no retroactive
/// data — the quota-burn chart fills in as ClaudeBar keeps running.
@MainActor
final class UsageHistoryStore: ObservableObject {
    @Published private(set) var samples: [UsageSample] = []
    private let fileURL: URL

    /// Record at most one sample per this interval. Activity-driven refreshes can fire
    /// every ~45s; without this the log would bloat without adding any shape to the curve.
    private static let minRecordInterval: TimeInterval = 4 * 60
    /// Keep at most this much history; older samples are pruned when the file is loaded.
    private static let retention: TimeInterval = 30 * 86400

    init() {
        let base = (try? FileManager.default.url(for: .applicationSupportDirectory,
                                                 in: .userDomainMask,
                                                 appropriateFor: nil, create: true))
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = base.appendingPathComponent("ClaudeBar", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appendingPathComponent("usage-history.jsonl")
        load()
    }

    /// Append a sample for this snapshot unless the previous one is too recent.
    func record(_ snapshot: UsageSnapshot) {
        let sample = UsageSample(
            t: snapshot.fetchedAt.timeIntervalSince1970,
            session: snapshot.session.usedPercent,
            weekly: snapshot.weekly?.usedPercent,
            scoped: snapshot.scopedWeekly?.usedPercent,
            scopedModel: snapshot.scopedModelName,
            sonnet: nil,
            opus: nil,
            sessionResetsAt: snapshot.session.resetsAt,
            weeklyResetsAt: snapshot.weekly?.resetsAt
        )

        if let last = samples.last,
           snapshot.fetchedAt.timeIntervalSince(last.date) < Self.minRecordInterval {
            // Keep an open Statistics window current without bloating the persisted log.
            // Retain the previous timestamp so the next observation after the four-minute
            // boundary is still appended to disk instead of postponing persistence forever.
            samples[samples.count - 1] = UsageSample(
                t: last.t,
                session: sample.session,
                weekly: sample.weekly,
                scoped: sample.scoped,
                scopedModel: sample.scopedModel,
                sonnet: sample.sonnet,
                opus: sample.opus,
                sessionResetsAt: sample.sessionResetsAt,
                weeklyResetsAt: sample.weeklyResetsAt
            )
            return
        }
        samples.append(sample)
        append(sample)
    }

    func samples(since: Date) -> [UsageSample] { samples.filter { $0.date >= since } }

    // MARK: - Persistence

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let text = String(data: data, encoding: .utf8) else { return }
        let cutoff = Date().addingTimeInterval(-Self.retention)
        let decoder = JSONDecoder()
        var loaded: [UsageSample] = []
        var lineCount = 0
        for line in text.split(separator: "\n") {
            lineCount += 1
            guard let lineData = line.data(using: .utf8),
                  let sample = try? decoder.decode(UsageSample.self, from: lineData) else { continue }
            if sample.date >= cutoff { loaded.append(sample) }
        }
        samples = loaded.sorted { $0.t < $1.t }
        // Compact the file if we dropped expired or unparsable lines, keeping it bounded.
        if samples.count != lineCount { rewrite() }
    }

    private func append(_ sample: UsageSample) {
        guard let encoded = try? JSONEncoder().encode(sample),
              var line = String(data: encoded, encoding: .utf8) else { return }
        line += "\n"
        guard let lineData = line.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: fileURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: lineData)
        } else if !FileManager.default.fileExists(atPath: fileURL.path) {
            // The file is genuinely absent (first write): create it. We only take this path
            // when the file does NOT exist — a transient open failure on an existing file
            // must not fall through to a single-line write that would truncate weeks of data.
            try? lineData.write(to: fileURL, options: .atomic)
        }
    }

    private func rewrite() {
        let encoder = JSONEncoder()
        let lines = samples
            .compactMap { try? encoder.encode($0) }
            .compactMap { String(data: $0, encoding: .utf8) }
        let blob = lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
        // Atomic: an interrupted write (crash/power loss mid-compaction) must never leave a
        // truncated or empty file in place of the accumulated history.
        try? blob.data(using: .utf8)?.write(to: fileURL, options: .atomic)
    }
}

/// Additional 5h percentage points the general weekly quota can cover at the observed
/// conversion rate. Compare the remaining budgets while both live windows are active.
func weeklyLimitedSessionPoints(snapshot: UsageSnapshot, samples: [UsageSample], now: Date = Date()) -> Double? {
    guard let weekly = snapshot.weekly,
          let sessionReset = snapshot.session.resetsAt, sessionReset > now,
          let weeklyReset = weekly.resetsAt, weeklyReset > now,
          let ratio = weeklyPointsPerSessionPoint(samples: samples, asOf: snapshot.fetchedAt) else { return nil }

    let points = weekly.remainingPercent / ratio
    return points < snapshot.session.remainingPercent ? points : nil
}

/// Time until the weekly quota runs out at the current 5-hour burn rate, when that comes before
/// the 5-hour window resets. `budget` is `weeklyLimitedSessionPoints`: the 5h points the weekly
/// quota still covers. Nil while the weekly limit does not bind, or while the 5h pace is too early
/// to trust — the same gate the 5h forecast uses in the menu and on the chart, so all three agree.
func weeklyRunsOutIn(session: RateWindow, budget: Double?) -> TimeInterval? {
    guard let budget, session.paceTier(kind: .session) != .early,
          let rate = session.burnRatePerHour, rate > 0,
          let resetIn = session.timeUntilReset else { return nil }
    let runsOutIn = budget / rate * 3600
    return runsOutIn < resetIn ? runsOutIn : nil
}

/// What the 5-hour and weekly windows are worth in each other, measured from the recorded history.
struct WeeklyConversion {
    /// Weekly percentage points per 5-hour percentage point over the last 7 days.
    let weeklyPerSession: Double
    /// Lowest and highest estimate from the two halves of the same week, when both can be measured.
    let halfWeekRange: ClosedRange<Double>?
    /// Mean peak of the completed 5-hour windows in the same week.
    let averageWindowPeak: Double?
}

func conversionBetweenWindows(samples: [UsageSample], asOf: Date) -> WeeklyConversion? {
    let week: TimeInterval = 7 * 86400
    let half = week / 2
    guard let whole = weeklyPointsPerSessionPoint(samples: samples, asOf: asOf, window: week) else { return nil }
    var range: ClosedRange<Double>?
    if let early = weeklyPointsPerSessionPoint(samples: samples, asOf: asOf - half, window: half),
       let late = weeklyPointsPerSessionPoint(samples: samples, asOf: asOf, window: half) {
        range = min(early, late)...max(early, late)
    }
    return WeeklyConversion(weeklyPerSession: whole, halfWeekRange: range,
                            averageWindowPeak: averageCompletedPeak(samples: samples, asOf: asOf))
}

/// Mean peak of the 5-hour windows that reset within the last 7 days. A reset is a drop in the
/// session percentage from at least 5 %, the same rule `sessionWindows` applies.
private func averageCompletedPeak(samples: [UsageSample], asOf: Date) -> Double? {
    let cutoff = asOf.addingTimeInterval(-7 * 86400)
    var peaks: [Double] = []
    for (before, after) in zip(samples, samples.dropFirst())
    where before.date >= cutoff && after.date <= asOf && after.session < before.session && before.session >= 5 {
        peaks.append(before.session)
    }
    guard !peaks.isEmpty else { return nil }
    return peaks.reduce(0, +) / Double(peaks.count)
}

func weeklyPointsPerSessionPoint(samples: [UsageSample], asOf: Date, window: TimeInterval = 7 * 86400) -> Double? {
    let cutoff = asOf.addingTimeInterval(-window)
    var sessionPoints = 0.0
    var weeklyPoints = 0.0
    var weeklyIncreases = 0

    for (previous, current) in zip(samples.reversed().dropFirst(), samples.reversed()) {
        guard previous.date >= cutoff else { break }
        let gap = current.t - previous.t
        guard current.date <= asOf, gap > 0, gap <= 15 * 60,
              let previousWeekly = previous.weekly, let currentWeekly = current.weekly,
              previous.session >= 0, current.session >= previous.session, current.session < 100,
              previousWeekly >= 0, currentWeekly >= previousWeekly, currentWeekly < 100,
              staysInWindow(previous.sessionResetsAt, current.sessionResetsAt, at: current.date),
              staysInWindow(previous.weeklyResetsAt, current.weeklyResetsAt, at: current.date) else { continue }

        // Include intervals where just one counter moved: quota percentages can update
        // in separate steps. Dividing the totals avoids overweighting those small changes.
        sessionPoints += current.session - previous.session
        weeklyPoints += currentWeekly - previousWeekly
        if currentWeekly > previousWeekly { weeklyIncreases += 1 }
    }

    guard weeklyIncreases >= 3, weeklyPoints >= 3, sessionPoints >= 30 else { return nil }
    return weeklyPoints / sessionPoints
}

/// The endpoint derives each reset time from the request's own clock, so one window comes back
/// with a reset that drifts by milliseconds between fetches. Exact equality would reject nearly
/// every interval, which is why the tolerance is needed: real window boundaries are hours apart.
private let resetTolerance: TimeInterval = 120

private func staysInWindow(_ previousReset: Date?, _ currentReset: Date?, at date: Date) -> Bool {
    // Legacy samples can only use the nondecreasing counter check above.
    guard let previousReset else { return true }
    guard let currentReset else { return previousReset > date }
    return previousReset > date && abs(currentReset.timeIntervalSince(previousReset)) <= resetTolerance
}
