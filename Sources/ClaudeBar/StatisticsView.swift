import SwiftUI

/// The Statistics window: a thin wrapper that loads the data from disk/store and hands it to
/// `StatisticsContent` to draw. Keeping the drawing pure (no environment, no IO) makes the
/// charts renderable in isolation for testing.
struct StatisticsView: View {
    @EnvironmentObject var store: UsageStore
    @Environment(\.dismiss) private var dismiss
    let openCount: Int

    var body: some View {
        StatisticsLiveContent(
            history: store.history,
            activity: store.activity,
            snapshot: store.snapshot,
            lastUpdated: store.lastUpdated,
            weeklyLimitedSessionBudget: store.weeklyLimitedSessionBudget,
            conversion: store.weeklyConversion,
            openCount: openCount
        )
        .onExitCommand { dismiss() }
    }
}

/// Observes the history store directly. A copy in `@State` only reflected the samples that
/// existed when the window opened, leaving the chart stale while the menubar kept updating.
private struct StatisticsLiveContent: View {
    @ObservedObject var history: UsageHistoryStore
    let activity: ActivityProfile
    let snapshot: UsageSnapshot?
    let lastUpdated: Date?
    let weeklyLimitedSessionBudget: Double?
    let conversion: WeeklyConversion?
    let openCount: Int

    var body: some View {
        StatisticsContent(
            activity: activity,
            samples: history.samples,
            snapshot: snapshot,
            lastUpdated: lastUpdated,
            weeklyLimitedSessionBudget: weeklyLimitedSessionBudget,
            conversion: conversion,
            openCount: openCount
        )
    }
}
