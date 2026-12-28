import AppKit
import SwiftUI

@main
struct MackerApp: App {
    static let windowID = "manager"
    @NSApplicationDelegateAdaptor(DesktopAppDelegate.self) private var appDelegate
    @State private var model: DesktopModel

    init() {
        DesktopPreferences.registerDefaults()
        _model = State(initialValue: DesktopModel())
    }

    var body: some Scene {
        Window("Macker", id: Self.windowID) {
            ManagerWindow(model: model, appDelegate: appDelegate)
        }
        .defaultSize(width: 950, height: 590)
        .commands {
            CommandGroup(after: .appSettings) {
                Button("Show in Menu Bar") { model.setShowInMenuBar(true) }
                    .disabled(model.showInMenuBar)
            }
            CommandGroup(after: .toolbar) {
                Button("Refresh Resources") { model.refresh() }
                    .keyboardShortcut("r")
                    .disabled(model.isRefreshing)
            }
        }

        WindowGroup("Container Logs", id: ContainerLogsView.windowID, for: String.self) { $containerID in
            if let containerID {
                let name = model.resources[.containers]?.first { $0.id == containerID }?.name
                ContainerLogsView(model: model, containerID: containerID, showsWindowButton: false)
                    .navigationTitle(name.map { "\($0) Logs" } ?? "Container Logs")
                    .frame(minWidth: 420, minHeight: 240)
            }
        }
        .defaultSize(width: 760, height: 480)
        // Opened only from a container; an empty File > New window would have nothing to show.
        .commandsRemoved()

        Settings {
            SettingsView(model: model)
        }
    }
}

private struct ManagerWindow: View {
    let model: DesktopModel
    let appDelegate: DesktopAppDelegate
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        ContentView(model: model)
            .onAppear {
                let openWindow = self.openWindow
                let openSettings = self.openSettings
                appDelegate.configureStatusMenu(
                    model: model,
                    openManager: { openWindow(id: MackerApp.windowID) },
                    openSettings: { openSettings() }
                )
                model.refresh()
            }
    }
}

private final class DesktopAppDelegate: NSObject, NSApplicationDelegate {
    private var statusMenu: DesktopStatusMenu?
    private weak var model: DesktopModel?

    func configureStatusMenu(
        model: DesktopModel,
        openManager: @escaping () -> Void,
        openSettings: @escaping () -> Void
    ) {
        self.model = model
        if let statusMenu {
            statusMenu.openManager = openManager
            statusMenu.openSettings = openSettings
        } else {
            statusMenu = DesktopStatusMenu(
                model: model, openManager: openManager, openSettings: openSettings
            )
        }
        model.startMonitoring()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        model?.stopBundledDaemon()
    }
}
