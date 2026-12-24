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
        where name.hasSuffix(Self.temporarySuffix) {
            unlink(directory.appendingPathComponent(name).path)
        }
        let target = fileURL(for: tunnelID)
        let temporary = directory.appendingPathComponent(".\(UUID().uuidString)\(Self.temporarySuffix)")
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

    /// Deletes every copy that is neither in `tunnelIDs` nor written at or after `date`, and what
    /// interrupted saves left. Goes through all files, then throws the first failure.
    ///
    /// The files are only unlinked. Overwriting them first would promise nothing: neither APFS
    /// (snapshots, clones) nor the SSD guarantees that new data lands on the old blocks.
    /// - Returns: the number of files deleted.
    @discardableResult
    func prune(keeping tunnelIDs: Set<UUID>, writtenBefore date: TimeInterval) throws -> Int {
        try Self.turns.withLock {
            guard access(directory.path, F_OK) == 0 else {
                if errno == ENOENT { return 0 }
                throw posixError()
            }
            var deleted = 0
            var failure: NSError?
            for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) {
                let path = directory.appendingPathComponent(name).path
                if !name.hasSuffix(Self.temporarySuffix) {
                    let file = name as NSString
                    guard file.pathExtension == Self.fileExtension,
                          let id = UUID(uuidString: file.deletingPathExtension), !tunnelIDs.contains(id) else { continue }
                    var info = stat()
                    guard lstat(path, &info) == 0 else {
                        failure = failure ?? posixError()
                        continue
                    }
                    let written = TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1e9
                    guard written < date else { continue }
                }
                if unlink(path) == 0 { deleted += 1 } else if errno != ENOENT { failure = failure ?? posixError() }
            }
            if let failure { throw failure }
            return deleted
        }
    }

    private static let fileExtension = "conf"
    private static let temporarySuffix = ".tmp"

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
