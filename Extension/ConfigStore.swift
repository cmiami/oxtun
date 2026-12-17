import Foundation
import os
import OxtunKit

/// The extension's own copy of each tunnel's wg-quick text, kept so that
/// on-demand and system-initiated starts (which carry no start options) can
/// bring a tunnel up without the app.
///
/// The VPN configuration itself is no place for it: macOS stores that in a
/// world-readable preferences file. These files hold private keys, so the
/// directory is 0700 and each file 0600, owned by the user the extension runs
/// as (root for a system extension).
struct ConfigStore: Sendable {
    let directory: URL

    /// Starts and app messages arrive concurrently; changes take turns, so a
    /// temporary file present while a change runs is never another's.
    private static let turns = OSAllocatedUnfairLock()

    /// Application Support of the running user. In the sandboxed system
    /// extension that is inside root's container for this bundle.
    static func standard() throws -> ConfigStore {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return ConfigStore(directory: base
            .appendingPathComponent(OxtunIdentifiers.extensionBundleID, isDirectory: true)
            .appendingPathComponent("TunnelConfigs", isDirectory: true))
    }

    /// Replaces any stored copy for `tunnelID`.
    func save(_ wgQuick: String, tunnelID: UUID) throws {
        try Self.turns.withLock { try write(wgQuick, tunnelID: tunnelID) }
    }

    private func write(_ wgQuick: String, tunnelID: UUID) throws {
        try prepareDirectory()
        // Left by an interrupted save: they may hold a private key.
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        where name.hasSuffix(".tmp") {
            unlink(directory.appendingPathComponent(name).path)
        }
        let target = fileURL(for: tunnelID)
        let temporary = directory.appendingPathComponent(".\(UUID().uuidString).tmp")
        // Created 0600 from the first byte, then renamed over the old copy, so
        // there is never a readable or half-written file under the final name.
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw posixError() }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: Data(wgQuick.utf8))
            try handle.synchronize()
            try handle.close()
            guard rename(temporary.path, target.path) == 0 else { throw posixError() }
        } catch {
            unlink(temporary.path)
            throw error
        }
    }

    /// nil when there is no stored copy.
    func load(tunnelID: UUID) -> String? {
        guard let data = try? Data(contentsOf: fileURL(for: tunnelID)),
              let text = String(data: data, encoding: .utf8), !text.isEmpty else { return nil }
        return text
    }

    /// Deletes the stored copy for `tunnelID`, if there is one.
    func erase(tunnelID: UUID) throws {
        try Self.turns.withLock {
            guard unlink(fileURL(for: tunnelID).path) == 0 || errno == ENOENT else { throw posixError() }
        }
    }

    private static let fileExtension = "conf"

    /// The file name is rebuilt from the parsed UUID, so a tunnel id can never
    /// name a path outside the directory.
    private func fileURL(for tunnelID: UUID) -> URL {
        directory.appendingPathComponent("\(tunnelID.uuidString).\(Self.fileExtension)")
    }

    private func prepareDirectory() throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // An existing directory keeps its old mode; force it.
        guard chmod(directory.path, 0o700) == 0 else { throw posixError() }
    }

    private func posixError() -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
}
