import SwiftUI
import OxtunKit

struct TunnelEditorView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.layoutDirection) private var direction
    @Environment(\.dismiss) private var dismiss
    @State private var editor: EditorModel
    @State private var showPrivateKey = false
    @State private var saving = false
    @State private var saveError: String?
    @State private var localNetworks: [IPCIDR] = []

    init(request: EditorRequest) {
        _editor = State(initialValue: EditorModel(request: request))
    }

    var body: some View {
        @Bindable var editor = editor
        let conflict = model.store.nameConflict(editor.trimmedName, excluding: editor.tunnelID)
        let (validation, errors) = editor.validate(localNetworks: localNetworks, conflict: conflict)
        let title = editor.tunnelID == nil ? String(localized: "New Tunnel") : String(localized: "Edit Tunnel")
        VStack(spacing: 0) {
            HStack {
                Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Picker("Editor mode", selection: $editor.mode) {
                    ForEach(EditorModel.Mode.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .focusable()
                .onKeyPress(keys: [.leftArrow, .rightArrow]) { key in
                    let forward = key.key == (direction == .leftToRight ? .rightArrow : .leftArrow)
                    editor.mode = forward ? .text : .form
                    return .handled
                }
                .labelsHidden()
                .fixedSize()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            Divider()

            switch editor.mode {
            case .form: form(errors)
            case .text: textEditor(errors)
            }

            Divider()
            footer(validation)
        }
        .fontWeight(.semibold)
        .background(HostLabel(label: title))
        .frame(minWidth: 560, idealWidth: 620, minHeight: 520, idealHeight: 660)
        .task(id: validation.errors) {
            guard !validation.errors.isEmpty else { return }
            // Wait for a pause in typing, especially while a key is incomplete.
            do { try await Task.sleep(for: .milliseconds(700)) } catch { return }
            announce(validation.errors.map(\.localizedText).joined(separator: "\n"))
        }
        .task { localNetworks = LocalNetworks.current() }
    }

    // MARK: Form

    private func form(_ errors: [EditorModel.Field: String]) -> some View {
        @Bindable var editor = editor
        return Form {
            Section {
                TextField("Name", text: $editor.name).fieldError(errors[.name])
                TextField("Group", text: Binding(
                    get: { editor.preferences.group ?? "" },
                    set: { editor.preferences.group = $0.isEmpty ? nil : $0 }
                ), prompt: Text("None"))
            }

            Section("Interface") {
                LabeledContent("Private Key") {
                    HStack(spacing: 6) {
                        Group {
                            if showPrivateKey {
                                TextField("Private Key", text: $editor.privateKey)
                            } else {
                                SecureField("Private Key", text: $editor.privateKey)
                            }
                        }
                        .labelsHidden()
                        .fieldError(errors[.interface("privatekey")])
                        .font(.body.monospaced())
                        Button(showPrivateKey ? "Hide Private Key" : "Show Private Key",
                               systemImage: showPrivateKey ? "eye.slash" : "eye") { showPrivateKey.toggle() }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                        Button("Generate New Key Pair", systemImage: "arrow.triangle.2.circlepath") { editor.generateKeyPair() }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .help("Generate a new key pair. The peer must be given the new public key.")
                    }
                }
                LabeledContent("Public Key") {
                    HStack(spacing: 6) {
                        Text(editor.publicKey ?? String(localized: "Enter a valid private key"))
                            .font(.callout.monospaced())
                            .foregroundStyle(editor.publicKey == nil ? AnyShapeStyle(Ink.secondary) : AnyShapeStyle(.primary))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        if let key = editor.publicKey {
                            Button("Copy Public Key", systemImage: "doc.on.doc") { model.copy(key) }
                                .labelStyle(.iconOnly)
                                .buttonStyle(.borderless)
                        }
                    }
                }
                LabeledContent("Addresses") {
                    TokenField(title: "Addresses", tokens: $editor.addresses, error: errors[.interface("address")], prompt: Text(verbatim: "10.0.0.2/32")) { IPCIDR($0) != nil }
                }
                dnsRows(errors)
                TextField("MTU", text: $editor.mtu, prompt: Text("Automatic"))
                    .fieldError(errors[.interface("mtu")])
                TextField("Listen Port", text: $editor.listenPort, prompt: Text("Automatic"))
                    .fieldError(errors[.interface("listenport")])
            }

            ForEach($editor.peers) { $peer in
                let number = (editor.peers.firstIndex { $0.id == peer.id } ?? 0) + 1
                Section {
                    LabeledContent("Public Key") {
                        TextField("Public Key", text: $peer.publicKey).labelsHidden().font(.body.monospaced())
                            .fieldError(errors[.peer(number, "publickey")])
                    }
                    SecureField("Preshared Key", text: $peer.presharedKey, prompt: Text("Optional"))
                        .fieldError(errors[.peer(number, "presharedkey")])
                    TextField("Endpoint", text: $peer.endpoint, prompt: Text(verbatim: "vpn.example.com:51820"))
                        .fieldError(errors[.peer(number, "endpoint")])
                    Picker("Routing", selection: Binding(
                        get: { peer.routesEverything },
                        set: { editor.setRoutesEverything($0, for: peer.id) }
                    )) {
                        Text("Listed subnets only").tag(false)
                        Text("All traffic").tag(true)
                    }
                    // A menu takes the width of its longest title; segments would cut a long translation off.
                    .pickerStyle(.menu)
                    LabeledContent("Allowed IPs") {
                        TokenField(title: "Allowed IPs", tokens: $peer.allowedIPs, error: errors[.peer(number, "allowedips")], prompt: Text(verbatim: "10.0.0.0/16")) { IPCIDR($0) != nil }
                    }
                    TextField("Keepalive", text: $peer.keepalive, prompt: Text("Off (seconds)"))
                        .fieldError(errors[.peer(number, "persistentkeepalive")])
                } header: {
                    HStack {
                        Text(editor.peers.count == 1 ? "Peer" : "Peer \(number)")
                            .accessibilityAddTraits(.isHeader)
                        Spacer()
                        Button("Remove Peer", systemImage: "minus.circle") {
                            editor.peers.removeAll { $0.id == peer.id }
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove Peer \(number)")
                    }
                }
            }

            Section {
                Button("Add Peer", systemImage: "plus") { editor.peers.append(PeerDraft()) }
                    .fieldError(errors[.addPeer])
            }

            Section("On Demand") {
                Toggle("Connect automatically on Wi-Fi", isOn: $editor.preferences.onDemand)
                if editor.preferences.onDemand {
                    Toggle("Also on Ethernet", isOn: $editor.preferences.onDemandEthernet)
                    let only = editor.preferences.onDemandOnlyListed
                    Picker("Wi-Fi networks", selection: $editor.preferences.onDemandOnlyListed) {
                        Text("All except those listed").tag(false)
                        Text("Only those listed").tag(true)
                    }
                    .pickerStyle(.menu)
                    LabeledContent(only ? "Connect only on these Wi-Fi networks" : "Stay off on these Wi-Fi networks") {
                        TokenField(title: only ? "Wi-Fi networks to connect on" : "Wi-Fi networks to stay off on",
                                   tokens: $editor.preferences.trustedSSIDs, prompt: Text("Network name"),
                                   // A network name can contain spaces and commas; Return ends it.
                                   isSeparator: \.isNewline)
                    }
                    if only { caption("On any other Wi-Fi network the tunnel is disconnected, even if you connect it yourself.") }
                }
            }

            Section("Kill Switch") {
                let required = model.store.policy.requiresBlocking
                Toggle("Block connections outside the tunnel", isOn: required ? .constant(true) : $editor.preferences.blockOutsideTunnel)
                    .disabled(required)
                if required { caption("Required by your organization.") }
                if required || editor.preferences.blockOutsideTunnel {
                    Toggle("Allow local network", isOn: $editor.preferences.allowLocalNetwork)
                    if editor.blockingNeedsDNS {
                        caption("Add a DNS server that is reachable through the tunnel. Without one, names may not resolve while other connections are blocked.")
                    }
                }
                caption(editor.blocksAllNetworks
                    ? "Other connections are blocked while the tunnel is on, even when its peers do not answer."
                    : "The listed subnets are never reached outside the tunnel while it is on. Other connections are not affected.")
                caption("Nothing is blocked while the tunnel is off, including where On Demand keeps it off.")
            }
        }
        .formStyle(.grouped)
    }

    /// Explains the setting above it. Visible text, so VoiceOver reads it as its own stop.
    private func caption(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.callout).foregroundStyle(Ink.secondary).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func dnsRows(_ errors: [EditorModel.Field: String]) -> some View {
        @Bindable var editor = editor
        Picker("DNS", selection: $editor.encryptsDNS) {
            Text("From configuration (plain)").tag(false)
            Text("Encrypted").tag(true)
        }
        .pickerStyle(.menu)
        if editor.encryptsDNS {
            Picker("DNS Provider", selection: $editor.dnsPreset) {
                ForEach(EncryptedDNS.presets) { Text(verbatim: $0.name).tag(Optional($0)) }
                Divider()
                Text("Custom…").tag(EncryptedDNS.Preset?.none)
            }
            .pickerStyle(.menu)
            if editor.dnsPreset == nil {
                LabeledContent("Encrypted DNS Server") {
                    TextField("Encrypted DNS Server", text: $editor.customDNS, prompt: Text(verbatim: "https://dns.example.com/dns-query"))
                        .labelsHidden()
                        .autocorrectionDisabled()
                        .help("An https:// address or tls:// and a host name. The server\u{2019}s IP addresses can follow, separated by commas.")
                        .accessibilityHint("An https:// address or tls:// and a host name. The server\u{2019}s IP addresses can follow, separated by commas.")
                        .fieldError(errors[.interface("#encrypteddns")])
                }
            }
        } else {
            LabeledContent("DNS Servers") {
                TokenField(title: "DNS Servers", tokens: $editor.dns, error: errors[.interface("dns")], prompt: Text("Server address or search domain"))
            }
        }
        if editor.encryptsDNS || !editor.dns.isEmpty || !editor.dnsMatchDomains.isEmpty {
            LabeledContent("Use DNS Only For") {
                TokenField(title: "Use DNS Only For", tokens: $editor.dnsMatchDomains,
                           error: errors[.interface("#dnsmatchdomains")], prompt: Text("All domains"))
            }
        }
    }

    // MARK: Text

    private func textEditor(_ errors: [EditorModel.Field: String]) -> some View {
        @Bindable var editor = editor
        return VStack(alignment: .leading, spacing: 8) {
            TextField("Name", text: $editor.name).textFieldStyle(.roundedBorder).fieldError(errors[.name])
            TextEditor(text: $editor.rawText)
                .font(.body.monospaced())
                .autocorrectionDisabled()
                .scrollContentBackground(.hidden)
                .padding(6)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))
                .keyboardOutline()
                .onKeyPress(keys: [.tab]) { key in
                    if key.modifiers.contains(.shift) { NSApp.keyWindow?.selectPreviousKeyView(nil) }
                    else { NSApp.keyWindow?.selectNextKeyView(nil) }
                    return .handled
                }
                .accessibilityLabel("Configuration text")
                .fieldError(errors[.text])
        }
        .padding(20)
    }

    // MARK: Footer

    private func footer(_ validation: ImportCheck) -> some View {
        let messages = VStack(alignment: .leading, spacing: 4) {
            if let saveError { issueLabel(saveError, isError: true) }
            ForEach(validation.issues) { issue in
                issueLabel(issue.localizedText, isError: issue.severity == .error)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        return HStack(alignment: .top, spacing: 12) {
            ViewThatFits(in: .vertical) {
                messages
                ScrollView { messages }.frame(height: 120)
            }
            .frame(maxHeight: 140)
            .fixedSize(horizontal: false, vertical: true)
            Button("Cancel", role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("Save") { save() }
                .keyboardShortcut(.defaultAction)
                .disabled(!validation.canSave || saving)
                .fieldError(saveError)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private func issueLabel(_ text: String, isError: Bool) -> some View {
        Label {
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: isError ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(isError ? Ink.error : .warning)
                .accessibilityLabel(isError ? "Error" : "Warning")
        }
        .accessibilityElement(children: .combine)
    }

    private func save() {
        saving = true
        saveError = nil
        Task {
            do {
                let id = try await model.store.save(id: editor.tunnelID, name: editor.trimmedName,
                                                    wgQuick: editor.currentText, preferences: editor.preferences)
                model.selection = id
                dismiss()
            } catch {
                saveError = error.localizedDescription
                announce(error.localizedDescription)
            }
            saving = false
        }
    }
}

#if DEBUG
#Preview("Editor") {
    let model = AppModel.preview()
    TunnelEditorView(request: EditorRequest(tunnelID: nil, name: "Office",
                                            wgQuick: ImportCoordinator.emptyTunnelText(),
                                            preferences: TunnelPreferences()))
        .environment(model)
}
#endif
