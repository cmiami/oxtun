import SwiftUI
import UniformTypeIdentifiers
import OxtunKit

/// Report for bug reports, plus a quick DNS check through the system resolver.
struct DiagnosticsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    var tunnelID: UUID
    @State private var report = ""
    @State private var includeAddresses = false
    @State private var exporting = false
    @State private var dnsName = ""
    @State private var dnsResult: DNSTester.Result?
    @State private var resolving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("Diagnostics").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                if canIncludeAddresses {
                    Toggle("Include addresses and host names", isOn: $includeAddresses)
                }
            }
            if canIncludeAddresses {
                Text("Keys are removed.").font(.callout).foregroundStyle(Ink.secondary)
            }
            ScrollView {
                Text(report)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))

            HStack {
                TextField("DNS test", text: $dnsName, prompt: Text("Host name to resolve, for example intranet.example.com"))
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(resolve)
                    .fieldError(dnsResult?.error)
                    .onChange(of: dnsName) { dnsResult = nil }
                Button("Resolve", action: resolve)
                    .disabled(dnsName.trimmingCharacters(in: .whitespaces).isEmpty || resolving)
            }
            if let dnsResult {
                Text(Self.describe(dnsResult))
                    .font(.callout.monospaced())
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(Self.describe(dnsResult, spoken: true))
                    .textSelection(.enabled)
            }

            HStack {
                Button("Copy Report", systemImage: "doc.on.doc") { model.copy(report) }
                Button("Save Report\u{2026}", systemImage: "square.and.arrow.down") { exporting = true }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(minWidth: 620, minHeight: 520)
        .onExitCommand { dismiss() }
        .task {
            await model.store.refresh(tunnelID)
            buildReport()
        }
        .onChange(of: includeAddresses) { buildReport() }
        .fileExporter(isPresented: $exporting, document: TextDocument(text: report), contentType: .plainText,
                      defaultFilename: String(localized: "\(OxtunProduct.name) Diagnostics", comment: "Default file name of a saved diagnostics report. The placeholder is the app\u{2019}s name.")) { _ in }
    }

    /// An administrator's tunnel reports status and events only, so there is nothing to include.
    private var canIncludeAddresses: Bool {
        model.store.tunnel(tunnelID).map(model.store.canModify) ?? false
    }

    private func buildReport() {
        guard let tunnel = model.store.tunnel(tunnelID) else { return }
        report = Diagnostics.bundle(for: tunnel, live: model.store.live(tunnelID),
                                    includeConfiguration: model.store.canModify(tunnel), includeAddresses: includeAddresses)
    }

    private func resolve() {
        let name = dnsName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !resolving else { return }
        resolving = true
        Task {
            let result = await DNSTester.resolve(name)
            resolving = false
            guard name == dnsName.trimmingCharacters(in: .whitespaces) else { return }
            dnsResult = result
            announce(Self.describe(result, spoken: true))
        }
    }

    private static func describe(_ result: DNSTester.Result, spoken: Bool = false) -> String {
        let time = Duration.milliseconds(Int(result.milliseconds.rounded())).formatted(.units(allowed: [.milliseconds], width: spoken ? .wide : .abbreviated))
        if let error = result.error {
            return String(localized: "\(result.name): \(error) (\(time))", comment: "Diagnostics window, DNS test result when the lookup failed: the host name, the reason, then how long it took, such as \u{201C}12 ms\u{201D}.")
        }
        return String(localized: "\(result.name) (\(time))", comment: "Diagnostics window, DNS test result: the host name, then how long the lookup took, such as \u{201C}12 ms\u{201D}. The addresses follow on separate lines.")
            + "\n" + result.answers.joined(separator: "\n")
    }
}

private struct TextDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.plainText]
    var text: String

    init(text: String) { self.text = text }

    init(configuration: ReadConfiguration) throws {
        text = String(decoding: configuration.file.regularFileContents ?? Data(), as: UTF8.self)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}
