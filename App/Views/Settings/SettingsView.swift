import SwiftUI
import OxtunKit

struct SettingsView: View {
    var body: some View {
        TabView {
            Tab("General", systemImage: "gearshape") { GeneralSettings() }
            Tab("About", systemImage: "info.circle") { AboutSettings() }
        }
        .background(HostLabel(label: OxtunProduct.name))
        .frame(width: 520)
        .frame(maxHeight: 560)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct GeneralSettings: View {
    @Environment(AppModel.self) private var model

    /// The CLI ships inside the app bundle.
    private var cliPath: String? {
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/\(OxtunProduct.commandName)")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url.path : nil
    }

    private static let cliLink = "/usr/local/bin/\(OxtunProduct.commandName)"
    @State private var cliInstalled = false
    @State private var cliCommand: String?
    @State private var notificationsDenied = false

    private func refreshCLI() {
        guard let cliPath else { return }
        cliInstalled = (try? FileManager.default.destinationOfSymbolicLink(atPath: Self.cliLink)) == cliPath
    }

    private func installCLI(from path: String) {
        // Only ever replace a link, never somebody else's file or folder.
        var info = stat()
        let isLink = lstat(Self.cliLink, &info) == 0 && info.st_mode & S_IFMT == S_IFLNK
        let removed = isLink && unlink(Self.cliLink) == 0
        if !isLink || removed, symlink(path, Self.cliLink) == 0 {
            cliCommand = nil
        } else {
            // The path is quoted for the shell, and ln without -f replaces nothing: rm removes only the link found here.
            let quoted = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
            let removal = isLink && !removed ? "sudo rm \(Self.cliLink) && " : ""
            cliCommand = "sudo mkdir -p /usr/local/bin && \(removal)sudo ln -s \(quoted) \(Self.cliLink)"
        }
        refreshCLI()
    }

    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Section {
                Toggle("Open at login", isOn: Binding(
                    get: { settings.launchAtLogin }, set: { settings.setLaunchAtLogin($0) }))
                    .fieldError(settings.launchAtLoginError)
                if let error = settings.launchAtLoginError {
                    Text(error).font(.callout).foregroundStyle(Ink.error)
                        .fixedSize(horizontal: false, vertical: true)
                        .onAppear { announce(error) }
                }
                Toggle("Show in Dock", isOn: $settings.showInDock)
            }
            Section {
                Toggle("Notify when a tunnel fails, stops answering or recovers", isOn: $settings.notifications)
                if settings.notifications, notificationsDenied {
                    LabeledContent("Notifications are turned off in System Settings.") {
                        Button("Open System Settings") { Self.openNotificationSettings() }
                    }
                }
            }
            if model.updates.isAvailable {
                Section("Updates") {
                    Toggle("Automatically check for updates", isOn: Binding(
                        get: { model.updates.automaticallyChecks }, set: { model.updates.setAutomaticallyChecks($0) }))
                    Toggle("Automatically download and install updates", isOn: Binding(
                        get: { model.updates.automaticallyInstalls }, set: { model.updates.setAutomaticallyInstalls($0) }))
                        .disabled(!model.updates.automaticallyChecks)
                    Button("Check for Updates\u{2026}") { model.updates.check() }
                        .disabled(!model.updates.canCheck)
                }
            }
            if let cliPath {
                Section("Command Line Tool") {
                    LabeledContent(cliInstalled ? "\(OxtunProduct.commandName) is installed in /usr/local/bin" : "Use \(OxtunProduct.commandName) in Terminal") {
                        Button(cliInstalled ? "Reinstall" : "Install") { installCLI(from: cliPath) }
                    }
                    if let cliCommand {
                        // /usr/local/bin is usually owned by root; the app does not ask for administrator rights.
                        Text("\(OxtunProduct.name) could not write to /usr/local/bin. Run this in Terminal instead:", comment: "Settings window. General tab, Command Line Tool section, when installing the tool failed; a Terminal command follows. The placeholder is the app\u{2019}s name.")
                            .foregroundStyle(Ink.secondary)
                        HStack {
                            Text(cliCommand).font(.callout.monospaced()).textSelection(.enabled)
                            Spacer()
                            Button("Copy Command", systemImage: "doc.on.doc") { model.copy(cliCommand) }
                                .labelStyle(.iconOnly)
                                .buttonStyle(.borderless)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            settings.refreshLaunchAtLogin()
            refreshCLI()
        }
        .task {
            // Sample runs never touch Notification Center.
            if model.activator != nil { notificationsDenied = await Notifier.isDenied() }
        }
    }

    private static func openNotificationSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(OxtunIdentifiers.appBundleID)") else { return }
        NSWorkspace.shared.open(url)
    }
}

private struct AboutSettings: View {
    var body: some View {
        Form {
            Section {
                LabeledContent(OxtunProduct.name, value: Diagnostics.appVersion)
            }
            Section("Acknowledgements") {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: "GotaTun").font(.headline).accessibilityAddTraits(.isHeader)
                    Text("The WireGuard implementation in the tunnel engine is GotaTun by Mullvad VPN AB, used under the Mozilla Public License 2.0.")
                        .foregroundStyle(Ink.secondary)
                    Link("Source code", destination: URL(string: "https://github.com/mullvad/gotatun")!)
                        .accessibilityLabel("Source code for GotaTun")
                    Link("Mozilla Public License 2.0", destination: URL(string: "https://www.mozilla.org/MPL/2.0/")!)
                }
            }
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: "Sparkle").font(.headline).accessibilityAddTraits(.isHeader)
                    Text("Updates are installed by Sparkle, used under the MIT License.")
                        .foregroundStyle(Ink.secondary)
                    Link("Source code", destination: URL(string: "https://github.com/sparkle-project/Sparkle")!)
                        .accessibilityLabel("Source code for Sparkle")
                    Link("License", destination: URL(string: "https://github.com/sparkle-project/Sparkle/blob/2.11.1/LICENSE")!)
                        .accessibilityLabel("Sparkle license")
                }
            }
            Section("Trademark") {
                Text("\u{201C}WireGuard\u{201D} is a registered trademark of Jason A. Donenfeld. This app is not affiliated with or endorsed by the WireGuard project.")
                    .foregroundStyle(Ink.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

#if DEBUG
#Preview("Settings") {
    SettingsView().environment(AppModel.preview())
}
#endif
