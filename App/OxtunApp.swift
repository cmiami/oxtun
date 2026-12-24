import AppKit
import SwiftUI
import OxtunKit

@main
struct OxtunApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel.shared

    var body: some Scene {
        MenuBarExtra {
            MenuBarView().environment(model)
        } label: {
            MenuBarLabel().environment(model)
        }
        .menuBarExtraStyle(.window)

        Window(OxtunProduct.name, id: WindowID.dashboard) {
            DashboardView()
                .environment(model)
                .onOpenURL { model.open([$0]) }
        }
        .defaultSize(width: 940, height: 600)
        // A menu bar app starts quietly; the window opens on demand.
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commands {
            CommandGroup(after: .appInfo) {
                if model.updates.isAvailable {
                    Button("Check for Updates\u{2026}") { model.updates.check() }
                        .disabled(!model.updates.canCheck)
                }
            }
            CommandGroup(replacing: .newItem) {
                if model.store.canEditTunnels {
                    Button("New Empty Tunnel") { model.newEmptyTunnel() }
                        .keyboardShortcut("n")
                    Button("Paste Tunnel from Clipboard") { model.importer.pasteFromClipboard() }
                        .keyboardShortcut("v", modifiers: [.command, .shift])
                    Button("Scan QR Code on Screen\u{2026}") { model.importer.scanScreen() }
                }
            }
        }

        Settings {
            SettingsView().environment(model)
        }
        .windowToolbarStyle(.unified(showsTitle: false))
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        AppModel.shared.start()
    }

    /// .conf files opened from Finder arrive here even when no window exists.
    func application(_ application: NSApplication, open urls: [URL]) {
        AppModel.shared.open(urls)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { AppModel.shared.openDashboard() }
        return true
    }
}
