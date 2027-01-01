import SwiftUI
import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        // SwiftUI can retain the Window content after close. Track the AppKit window
        // so minimizing keeps the Dock icon and closing always removes it.
        for event in [NSWindow.didBecomeKeyNotification, NSWindow.willCloseNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(statisticsWindowChanged),
                                                   name: event, object: nil)
        }
        Telemetry.requestConsentIfNeeded()
        Telemetry.start()
        #if DEBUG
        runFastBurnSegmentsSelfCheck()
        #endif
    }

    @objc private func statisticsWindowChanged(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              window.identifier?.rawValue == StatisticsWindow.id else { return }
        let closing = notification.name == NSWindow.willCloseNotification
        NSApp.setActivationPolicy(closing ? .accessory : .regular)
    }
}

@main
struct ClaudeBarApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var store = UsageStore()
    @StateObject private var updater = AutoUpdater()
    @State private var statisticsOpenCount = 0

    var body: some Scene {
        MenuBarExtra {
            MenuView { statisticsOpenCount += 1 }
                .environmentObject(store)
                .environmentObject(updater)
        } label: {
            Image(nsImage: MenuBarLabel.render(store.menuBarItems))
        }
        .menuBarExtraStyle(.window)

        Window("Claude Code Statistics", id: StatisticsWindow.id) {
            StatisticsView(openCount: statisticsOpenCount)
                .environmentObject(store)
        }
        .windowResizability(.contentMinSize)
    }
}

/// MenuBarExtra keeps only the first Image and Text of its label, so a per-window
/// icon + text row has to reach the menubar as one pre-rendered image.
@MainActor
enum MenuBarLabel {
    static func render(_ items: [UsageStore.MenuBarItem]) -> NSImage {
        let content = HStack(spacing: 6) {
            ForEach(items) { item in
                HStack(spacing: 3) {
                    Image(systemName: item.symbol)
                        .font(.system(size: 13))
                    Text(item.text)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                }
            }
        }
        .foregroundColor(.black)
        .frame(height: 18)
        .fixedSize()

        let renderer = ImageRenderer(content: content)
        renderer.scale = NSScreen.main?.backingScaleFactor ?? 2
        let image = renderer.nsImage ?? NSImage()
        // Template: the menubar tints it for light/dark, like the system's own items.
        image.isTemplate = true
        return image
    }
}

enum StatisticsWindow {
    static let id = "statistics"
}
