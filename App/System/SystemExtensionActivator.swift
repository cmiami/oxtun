import AppKit
import Observation
import os
import SystemExtensions
import OxtunKit

/// Installs and upgrades the tunnel system extension. There is no setup
/// screen: the first action that needs the extension triggers activation, and
/// the state is shown next to that action.
@MainActor
@Observable
final class SystemExtensionActivator: NSObject {
    enum State: Equatable {
        case unknown
        case notInstalled
        case activating
        /// macOS is waiting for the user in System Settings.
        case awaitingApproval
        case needsRestart
        case ready
        case failed(String)
    }

    struct ActivationError: UserFacingError {
        var message: String
        var errorDescription: String? { message }
    }

    private(set) var state: State = .unknown
    @ObservationIgnored private var pendingActivation: OSSystemExtensionRequest?
    @ObservationIgnored private var waiters: [CheckedContinuation<Void, Error>] = []
    @ObservationIgnored private var activeObserver: NSObjectProtocol?
    /// Awaited before a newer bundled extension replaces the running one, which stops its tunnels.
    @ObservationIgnored var willReplace: (() async -> Void)?
    /// Called once the replacement is active.
    @ObservationIgnored var didReplace: (() -> Void)?
    @ObservationIgnored private var replacing = false
    /// Asked for before the first look at what is installed came back.
    @ObservationIgnored private var activationWanted = false
    private static let log = Logger(subsystem: OxtunIdentifiers.appBundleID, category: "extension")

    static var restartHint: String { String(localized: "Restart this Mac to finish installing the network extension.") }
    static var approvalHint: String { String(localized: "Allow \(OxtunProduct.name) in System Settings \u{203A} General \u{203A} Login Items & Extensions", comment: "Notice in the main window and the menu bar menu while the network extension waits for the user\u{2019}s approval. The placeholder is the app\u{2019}s name. Use Apple\u{2019}s names for the System Settings panes.") }

    /// Text for the inline notice, nil when nothing needs the user's attention.
    var attentionMessage: String? {
        switch state {
        case .awaitingApproval: Self.approvalHint
        case .needsRestart: Self.restartHint
        case .failed(let message): message
        case .unknown, .notInstalled, .activating, .ready: nil
        }
    }

    /// Checks what is installed without prompting, and replaces an older build of the extension.
    func start() {
        refresh()
        // Approval happens in System Settings; look again when the user comes back.
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.state == .awaitingApproval else { return }
                if self.pendingActivation == nil { self.activate() }
            }
        }
    }

    private func refresh() {
        let request = OSSystemExtensionRequest.propertiesRequest(
            forExtensionWithIdentifier: OxtunIdentifiers.extensionBundleID, queue: .main)
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    /// Submits an activation request unless the extension is ready or one is in flight.
    func activate() {
        guard state != .ready, pendingActivation == nil else { return }
        // Until the first look at what is installed, an activation could not tell an upgrade, which stops
        // the running tunnels and resumes them after, from a first install.
        guard state != .unknown else {
            activationWanted = true
            return
        }
        activationWanted = false
        if state != .awaitingApproval { setState(.activating) }
        let request = OSSystemExtensionRequest.activationRequest(
            forExtensionWithIdentifier: OxtunIdentifiers.extensionBundleID, queue: .main)
        request.delegate = self
        pendingActivation = request
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    /// Returns once the extension is active. With `wait` it takes however long the user needs to
    /// approve it; without (the CLI, Shortcuts) it throws as soon as the user has to do something.
    func ensureReady(wait: Bool) async throws {
        if state == .ready { return }
        activate()
        if wait {
            try await withCheckedThrowingContinuation { waiters.append($0) }
            return
        }
        // An already approved extension activates within a moment; give it that.
        for _ in 0..<50 {
            if state == .ready { return }
            if let message = attentionMessage { throw ActivationError(message: message) }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw ActivationError(message: String(localized: "The network extension is still being installed. Try again in a moment."))
    }

    func openSystemSettings() {
        // Login Items & Extensions; falls back to the top level if the pane id changes.
        for string in ["x-apple.systempreferences:com.apple.LoginItems-Settings.extension", "x-apple.systempreferences:"] {
            if let url = URL(string: string), NSWorkspace.shared.open(url) { return }
        }
    }

    private func setState(_ newState: State) {
        state = newState
        let result: Result<Void, Error>
        switch newState {
        case .ready: result = .success(())
        case .failed(let message): result = .failure(ActivationError(message: message))
        case .needsRestart: result = .failure(ActivationError(message: Self.restartHint))
        case .unknown, .notInstalled, .activating, .awaitingApproval: return
        }
        let pending = waiters
        waiters = []
        for waiter in pending { waiter.resume(with: result) }
    }

    private var bundledVersion: (short: String, build: String)? {
        let url = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Library/SystemExtensions")
            .appendingPathComponent("\(OxtunIdentifiers.extensionBundleID).systemextension")
        guard let info = Bundle(url: url)?.infoDictionary,
              let short = info["CFBundleShortVersionString"] as? String,
              let build = info["CFBundleVersion"] as? String else { return nil }
        return (short, build)
    }

    private func handleProperties(_ found: [(short: String, build: String, enabled: Bool, awaiting: Bool, uninstalling: Bool)]) {
        // An activation asked for meanwhile goes ahead now, unless the replacement below makes it.
        defer { if activationWanted, !replacing { activate() } }
        let live = found.filter { !$0.uninstalling }
        guard let current = live.first(where: \.enabled) ?? live.first else {
            setState(.notInstalled)
            return
        }
        if current.awaiting {
            setState(.awaitingApproval)
        } else if current.enabled {
            if let bundled = bundledVersion, bundled.short != current.short || bundled.build != current.build {
                // Replace-on-upgrade: the app was updated but the old extension is still the active one.
                setState(.notInstalled)
                guard !replacing else { return }
                replacing = true
                Task {
                    await willReplace?()
                    activate()
                }
            } else {
                setState(.ready)
            }
        } else {
            setState(.notInstalled)
        }
    }

    /// Only failures the user can act on get their own wording; the rest are logged and share one line.
    private static func message(code: Int) -> String {
        switch OSSystemExtensionError.Code(rawValue: code) {
        case .unsupportedParentBundleLocation:
            String(localized: "Move \(OxtunProduct.name) to the Applications folder, then open it again.", comment: "Notice in the main window and the menu bar menu when the app is opened from outside the Applications folder. The placeholder is the app\u{2019}s name.")
        case .authorizationRequired, .forbiddenBySystemPolicy:
            String(localized: "An administrator has to allow the \(OxtunProduct.name) network extension on this Mac.", comment: "Notice in the main window and the menu bar menu when macOS requires an administrator to approve the network extension. The placeholder is the app\u{2019}s name.")
        default:
            String(localized: "Couldn\u{2019}t install the network extension.")
        }
    }

    private func handleFailure(code: Int, description: String) {
        pendingActivation = nil
        replacing = false
        Self.log.error("activation failed: code \(code), \(description, privacy: .public)")
        if OSSystemExtensionError.Code(rawValue: code) == .requestCanceled {
            // Nothing to tell the user: the control goes back to idle.
            state = .notInstalled
            let pending = waiters
            waiters = []
            for waiter in pending { waiter.resume(throwing: CancellationError()) }
        } else {
            setState(.failed(Self.message(code: code)))
        }
    }
}

// Requests are submitted with the main queue, so the callbacks arrive on the main thread.
extension SystemExtensionActivator: OSSystemExtensionRequestDelegate {
    nonisolated func request(_ request: OSSystemExtensionRequest,
                             actionForReplacingExtension existing: OSSystemExtensionProperties,
                             withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        // The extension inside the app is always the one that should run.
        .replace
    }

    nonisolated func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        MainActor.assumeIsolated { setState(.awaitingApproval) }
    }

    nonisolated func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        let needsRestart = result == .willCompleteAfterReboot
        let finished = ObjectIdentifier(request)
        MainActor.assumeIsolated {
            // Property requests finish through foundProperties, not here.
            guard pendingActivation.map(ObjectIdentifier.init) == finished else { return }
            pendingActivation = nil
            setState(needsRestart ? .needsRestart : .ready)
            if replacing {
                replacing = false
                if !needsRestart { didReplace?() }
            }
        }
    }

    nonisolated func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        let nsError = error as NSError
        let code = nsError.domain == OSSystemExtensionErrorDomain ? nsError.code : -1
        let description = nsError.localizedDescription
        let failed = ObjectIdentifier(request)
        MainActor.assumeIsolated {
            if pendingActivation.map(ObjectIdentifier.init) == failed {
                handleFailure(code: code, description: description)
            } else if state == .unknown {
                // The properties query failed: treated as nothing installed, so an activation asked for goes ahead.
                handleProperties([])
            }
        }
    }

    nonisolated func request(_ request: OSSystemExtensionRequest, foundProperties properties: [OSSystemExtensionProperties]) {
        let found = properties.map {
            (short: $0.bundleShortVersion, build: $0.bundleVersion, enabled: $0.isEnabled,
             awaiting: $0.isAwaitingUserApproval, uninstalling: $0.isUninstalling)
        }
        MainActor.assumeIsolated {
            // An activation in flight owns the state; do not overwrite it with a snapshot.
            guard pendingActivation == nil else { return }
            handleProperties(found)
        }
    }
}
