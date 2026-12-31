import SwiftUI
import AppKit

@MainActor
final class SettingsWindowManager {
    static let shared = SettingsWindowManager()

    private var windowController: NSWindowController?

    func show(coordinator: MenuBarCoordinator) {
        let windowSize = NSSize(width: 420, height: 530)

        if windowController == nil {
            let hostingController = NSHostingController(rootView: SettingsWindowView(coordinator: coordinator))
            let window = NSWindow(contentViewController: hostingController)
            window.title = "Settings"
            window.styleMask = [.titled, .closable]
            window.setContentSize(windowSize)
            window.minSize = windowSize
            window.isReleasedWhenClosed = false
            windowController = NSWindowController(window: window)
        }

        windowController?.window?.setContentSize(windowSize)
        windowController?.window?.center()
        NSApp.activate()
        windowController?.showWindow(nil)
        windowController?.window?.makeKeyAndOrderFront(nil)
    }
}

private struct MenuBarLabelView: View {
    let state: RecordingState
    let menuTitle: String

    var body: some View {
        HStack(spacing: 6) {
            MenuBarIconView(state: state)
            if !menuTitle.isEmpty {
                Text(menuTitle)
            }
        }
    }
}

@main
struct TokDownApp: App {
    @State private var coordinator: MenuBarCoordinator

    init() {
        let coordinator = MenuBarCoordinator(settingsStore: SettingsStore())
        _coordinator = State(wrappedValue: coordinator)
        Task { await coordinator.recoverInterruptedSessions() }
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarContentView()
                .environment(coordinator)
        } label: {
            MenuBarLabelView(
                state: coordinator.state,
                menuTitle: coordinator.menuTitle
            )
        }
        .menuBarExtraStyle(.menu)
    }
}
