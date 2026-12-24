import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers
import OxtunKit
import OxtunQR

/// Every way a configuration can arrive (file picker, drop, paste, Finder,
/// a QR code in an image or on the screen) funnels through here, independent of which window is open.
@MainActor
@Observable
final class ImportCoordinator {
    struct Notice: Identifiable, Equatable {
        let id = UUID()
        var title: String
        var message: String
        var fromClipboard = false

        var description: String { message.isEmpty ? title : title + "\n" + message }
    }

    /// Shown as an alert by whichever surface is visible.
    var notice: Notice? {
        didSet {
            // The system announces modal alerts. Empty surfaces show the error inline.
            if let notice, store.tunnels.isEmpty, store.loadError == nil { announce(notice.description) }
        }
    }

    func inlineError(fromClipboard: Bool) -> String? {
        guard store.tunnels.isEmpty, notice?.fromClipboard == fromClipboard else { return nil }
        return notice?.description
    }

    /// Set after a successful import so the dashboard can select the new tunnel.
    var lastImported: UUID?

    @ObservationIgnored private let store: TunnelStore
    @ObservationIgnored private let screen = ScreenPicker()

    /// `.conf` has no system-declared type; accept it by extension plus plain text,
    /// and images for the QR codes in them.
    static let contentTypes: [UTType] = {
        var types: [UTType] = [.plainText, .text, .image]
        if let conf = UTType(filenameExtension: "conf") { types.insert(conf, at: 0) }
        return types
    }()

    init(store: TunnelStore) {
        self.store = store
    }

    func picked(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls): open(urls)
        case .failure(let error):
            if (error as NSError).code != NSUserCancelledError {
                notice = Notice(title: String(localized: "Could not import the tunnel"), message: error.localizedDescription)
            }
        }
    }

    func open(_ urls: [URL]) {
        Task { await open(urls) }
    }

    func open(_ urls: [URL]) async {
        guard store.canEditTunnels else {
            notice = Notice(title: BackendError.managed.errorDescription ?? "", message: "")
            return
        }
        notice = nil
        var imported: [String] = []
        var failures: [String] = []
        var warnings: [String] = []
        for url in urls {
            guard url.isFileURL else { continue }
            let name = url.deletingPathExtension().lastPathComponent
            do {
                for text in try await Self.configurations(in: url) {
                    let result = try await importText(text, name: name)
                    imported.append(result.name)
                    warnings += result.warnings
                }
            } catch {
                failures.append(String(localized: "\(url.lastPathComponent): \(error.localizedDescription)", comment: "A name, then what is said about it. Used for a file that could not be imported and the reason (import alert), and for a tunnel and its status (answer to Get Tunnel Status in Shortcuts). The second placeholder may already end in a full stop."))
            }
        }
        if !failures.isEmpty {
            notice = Notice(title: String(localized: "Could not import \(failures.count) tunnels"),
                            message: failures.joined(separator: "\n"))
        } else if !warnings.isEmpty {
            notice = Notice(title: String(localized: "Imported \(imported.count) tunnels"), message: warnings.joined(separator: "\n"))
        } else if imported.count > 1 {
            notice = Notice(title: String(localized: "Imported \(imported.count) tunnels"), message: imported.formatted(.list(type: .and)))
        }
    }

    /// Imports wg-quick text under a valid, unique name derived from `name`. Returns the name used and
    /// what the user should know about the configuration (settings that are ignored, for instance).
    @discardableResult
    func importText(_ text: String, name: String) async throws -> (name: String, warnings: [String]) {
        let finalName = store.uniqueName(name)
        let id = try await store.save(name: finalName, wgQuick: text)
        lastImported = id
        let check = TunnelConfig.importCheck(wgQuick: text, name: finalName, localNetworks: LocalNetworks.current())
        return (finalName, check.warnings.filter { !$0.isInformational }.map(\.localizedText))
    }

    func pasteFromClipboard() {
        guard store.canEditTunnels else { return }
        notice = nil
        let pasteboard = NSPasteboard.general
        guard let text = pasteboard.string(forType: .string), text.utf8.count <= Self.sizeLimit,
              text.localizedCaseInsensitiveContains("[Interface]") else {
            // Files copied in Finder come before pictures: Finder adds a picture of their icon.
            let files = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
            if !files.isEmpty { return open(files) }
            if let image = pasteboard.data(forType: .png) ?? pasteboard.data(forType: .tiff) {
                Task { await importCodes(name: Self.pastedName, fromClipboard: true) { await Self.codes(in: image) } }
                return
            }
            notice = Notice(title: String(localized: "No configuration on the clipboard"),
                            message: String(localized: "Copy the text of a WireGuard configuration (it starts with [Interface]) and try again.", comment: "Message of the alert when Paste Tunnel from Clipboard finds no configuration. Do not translate [Interface]."), fromClipboard: true)
            return
        }
        Task {
            do {
                let result = try await importText(text, name: Self.pastedName)
                if !result.warnings.isEmpty {
                    notice = Notice(title: String(localized: "Imported \(1) tunnels"), message: result.warnings.joined(separator: "\n"))
                }
            } catch {
                notice = Notice(title: String(localized: "Could not import the tunnel"), message: error.localizedDescription, fromClipboard: true)
            }
        }
    }

    private static var pastedName: String {
        String(localized: "Pasted Tunnel", comment: "Name given to a tunnel imported with Paste Tunnel from Clipboard.")
    }

    /// Lets the user choose a window or display and imports the QR code shown there.
    func scanScreen() {
        guard store.canEditTunnels else { return }
        notice = nil
        let name = String(localized: "Scanned Tunnel", comment: "Name given to a tunnel imported from a QR code on the screen.")
        Task {
            await importCodes(name: name) {
                guard let image = try await screen.image() else { return nil }
                return await Self.codes(in: image)
            }
        }
    }

    /// Imports what `read` finds; nil means the user changed their mind.
    private func importCodes(name: String, fromClipboard: Bool = false, _ read: () async throws -> [String]?) async {
        do {
            guard let texts = try await read() else { return }
            if texts.isEmpty { throw Self.noCode }
            var warnings: [String] = []
            for text in texts { warnings += try await importText(text, name: name).warnings }
            if !warnings.isEmpty {
                notice = Notice(title: String(localized: "Imported \(texts.count) tunnels"), message: warnings.joined(separator: "\n"))
            }
        } catch {
            notice = Notice(title: String(localized: "Could not import the tunnel"), message: error.localizedDescription, fromClipboard: fromClipboard)
        }
    }

    nonisolated private static var noCode: BackendError {
        .message(String(localized: "No WireGuard QR code was found in the image.", comment: "Message of the alert when a picture, or the window or display the user chose, shows no QR code of a WireGuard configuration."))
    }

    @concurrent nonisolated private static func codes(in data: Data) async -> [String] { QRConfigurations.read(data) }
    @concurrent nonisolated private static func codes(in image: CGImage) async -> [String] { QRConfigurations.read(image) }

    /// Far more than any configuration needs.
    nonisolated private static let sizeLimit = 1_000_000

    /// The text of a file, or the configurations in the QR codes an image shows.
    @concurrent nonisolated private static func configurations(in url: URL) async throws -> [String] {
        if UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true {
            let codes = QRConfigurations.read(try read(url, limit: QRConfigurations.maximumImageBytes) ?? Data())
            if codes.isEmpty { throw noCode }
            return codes
        }
        guard let data = try read(url, limit: sizeLimit), let text = String(data: data, encoding: .utf8) else {
            throw BackendError.message(String(localized: "This is not a WireGuard configuration. Choose a .conf file."))
        }
        return [text]
    }

    /// From one opened file that has to be a regular one (a pipe or a device could block or never end),
    /// and never more than the limit: nil for anything else.
    nonisolated private static func read(_ url: URL, limit: Int) throws -> Data? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              let data = try file.read(upToCount: limit + 1), data.count <= limit else { return nil }
        return data
    }

    /// A fresh configuration with a new key pair, ready for the editor.
    static func emptyTunnelText() -> String {
        ["[Interface]", "PrivateKey = \(WGKey.generatePrivate().base64)", "Address = ",
         "", "[Peer]", "PublicKey = ", "Endpoint = ", "AllowedIPs = "].joined(separator: "\n") + "\n"
    }
}

/// A tunnel's wg-quick text for fileExporter. Contains the private key.
struct ConfDocument: FileDocument {
    static let confType = UTType(filenameExtension: "conf") ?? .plainText
    static let readableContentTypes: [UTType] = [confType, .plainText]
    static let writableContentTypes: [UTType] = [confType]
    var text: String

    init(text: String) { self.text = text }

    init(configuration: ReadConfiguration) throws {
        text = String(decoding: configuration.file.regularFileContents ?? Data(), as: UTF8.self)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        let wrapper = FileWrapper(regularFileWithContents: Data(text.utf8))
        // Private key inside: owner-only, like wg-quick expects.
        wrapper.fileAttributes[FileAttributeKey.posixPermissions.rawValue] = 0o600
        return wrapper
    }
}
