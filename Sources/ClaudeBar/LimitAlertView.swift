import SwiftUI

struct LimitAlertView: View {
    let entries: [LimitAlertEntry]
    let onDismiss: () -> Void
    let onSnooze: () -> Void

    /// Use the same critical remaining-budget threshold as the weekly dialog trigger.
    private var isCritical: Bool {
        entries.contains { $0.window.remainingPercent < LimitAlertPresenter.weeklyThreshold }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 22))
                    .foregroundColor(isCritical ? .red : .orange)
                Text(entries.count > 1 ? "Limits almost gone" : entries[0].title + " almost gone")
                    .font(.system(size: 14, weight: .semibold))
            }

            VStack(alignment: .leading, spacing: 8) {
                ForEach(entries) { entry in
                    row(for: entry)
                }
            }

            HStack {
                Button("Remind in 15 min", action: onSnooze)
                    .buttonStyle(.bordered)
                Spacer()
                Button("Dismiss", action: onDismiss)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 340)
    }

    private func row(for entry: LimitAlertEntry) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(entry.title)
                .font(.system(size: 12, weight: .medium))
            Text(detailLine(entry.window, weeklyRunsOutIn: entry.weeklyRunsOutIn))
                .font(.system(size: 11))
                .foregroundColor(.secondary)
            if let points = entry.weeklyLimitedSessionBudget {
                WeeklySessionBudgetText(points: points)
            }
        }
    }

    private func detailLine(_ window: RateWindow, weeklyRunsOutIn: TimeInterval?) -> String {
        var parts = [String(format: "%.0f%% left", window.remainingPercent)]
        if let resetIn = window.timeUntilReset {
            parts.append("resets in \(formatDuration(resetIn))")
        }
        // The weekly quota running out first at the current 5h pace is the earlier, real wall:
        // the same moment the menu and the chart name.
        if let weeklyRunsOutIn, weeklyRunsOutIn < (window.timeToExhaustion ?? .infinity) {
            parts.append("weekly runs out in ~\(formatDuration(weeklyRunsOutIn)) at this 5h pace")
        } else if let exhaustion = window.timeToExhaustion {
            parts.append("at this rate: ~\(formatDuration(exhaustion)) left")
        }
        return parts.joined(separator: " · ")
    }
}

struct WeeklySessionBudgetText: View {
    let points: Double

    var body: some View {
        let amount = points > 0 && points < 1 ? "<1" : "≈\(Int(points.rounded()))"
        return Text("Weekly limit leaves \(amount) pp of 5h usage")
            .font(.system(size: 11))
            .foregroundColor(.secondary)
            .accessibilityLabel("Weekly limit leaves \(points.formatted(.number.precision(.fractionLength(0...1)))) percentage points of 5-hour usage")
    }
}
