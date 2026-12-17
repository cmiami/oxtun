import Foundation
import OxtunKit

/// The CLI's view of the store. Tunnel references are a name or a UUID string.
/// Replies written here are command-line output and stay in English, like the rest of the tool's.
extension TunnelStore: ControlHandling {
    func handle(_ request: ControlRequest) async -> ControlResponse {
        await refreshPolicy()
        await ensureLoaded()
        switch request {
        case .list:
            return .tunnels(summaries)

        case .status(let reference):
            guard let reference else { return .tunnels(summaries) }
            guard let tunnel = tunnel(matching: reference) else { return notFound(reference) }
            return .tunnels([summary(tunnel)])

        case .up(let reference), .down(let reference), .reconnect(let reference):
            guard canToggle else { return managed }
            guard let tunnel = tunnel(matching: reference) else { return notFound(reference) }
            // Each action clears the tunnel's error first, so an error now is this action's.
            let doing: String
            switch request {
            case .up: await connect(tunnel.id, interactive: false); doing = "Connecting"
            case .down: await disconnect(tunnel.id); doing = "Disconnecting"
            default: await reconnect(tunnel.id, interactive: false); doing = "Reconnecting"
            }
            if let error = self.tunnel(tunnel.id)?.lastError { return .failure(message: error) }
            return .ok(message: "\(doing) \(tunnel.name)")

        case .importConfig(let name, let wgQuick, let replace):
            guard canEditTunnels else { return managed }
            let existing = tunnels.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
            if existing != nil, !replace {
                return .failure(message: "A tunnel named \"\(name)\" already exists. Pass --replace to overwrite it.")
            }
            // The command line speaks English: problems with the file are reported in the kit's wording.
            let finalName = existing?.name ?? name
            let check = TunnelConfig.importCheck(wgQuick: wgQuick, name: finalName)
            if let problem = check.errors.first {
                return .failure(message: problem.line.map { "Line \($0): \(problem.message)" } ?? problem.message)
            }
            do {
                try await save(id: existing?.id, name: finalName, wgQuick: wgQuick, interactive: false)
                // The tool has already shown the warnings, from its own check of the file.
                return .ok(message: existing == nil ? "Imported \(name)" : "Replaced \(name)")
            } catch {
                return .failure(message: error.localizedDescription)
            }

        case .remove(let reference):
            guard canEditTunnels else { return managed }
            guard let tunnel = tunnel(matching: reference) else { return notFound(reference) }
            do {
                try await delete(tunnel.id)
                return .ok(message: "Removed \(tunnel.name)")
            } catch {
                return .failure(message: error.localizedDescription)
            }

        case .diagnostics(let reference):
            guard let tunnel = tunnel(matching: reference) else { return notFound(reference) }
            await refresh(tunnel.id)
            let current = self.tunnel(tunnel.id) ?? tunnel
            return .diagnostics(Diagnostics.bundle(for: current, live: live(tunnel.id), includeConfiguration: canModify(current)))
        }
    }

    private var managed: ControlResponse {
        .failure(message: BackendError.managed.errorDescription ?? "")
    }

    private func notFound(_ reference: String) -> ControlResponse {
        .failure(message: "No tunnel named \"\(reference)\".")
    }
}
