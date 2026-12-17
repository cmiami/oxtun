// ControlPeer.swift — who is on the other end of a control connection.
//
// The tool sends private keys (import), so it must know it is talking to the
// real app and not to something else that got to the socket path first.

import Foundation
import Security
import OxtunKit

public enum ControlPeer {
    /// The peer runs as the current user.
    public static func requireSameUser(_ socket: Int32) throws {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(socket, &uid, &gid) == 0, uid == geteuid() else { throw ControlTransportError.untrustedPeer }
    }

    /// The peer runs as the current user and is the Oxtun app, signed by the
    /// same team as this process. Refuses when this process has no team of its
    /// own to compare with.
    public static func requireApp(_ socket: Int32) throws {
        try requireSameUser(socket)
        guard let team = ownTeamIdentifier,
              let requirement = appRequirement(team: team),
              peer(on: socket, satisfies: requirement) else {
            throw ControlTransportError.untrustedPeer
        }
    }

    /// Whether the running code of the process on the other end meets `requirement`.
    static func peer(on socket: Int32, satisfies requirement: SecRequirement) -> Bool {
        guard let peer = code(ofPeerOn: socket) else { return false }
        return SecCodeCheckValidity(peer, [], requirement) == errSecSuccess
    }

    /// The team that signed the running process, read from its own signature so
    /// no team identifier has to be written into the source.
    static let ownTeamIdentifier: String? = {
        var current: SecCode?
        guard SecCodeCopySelf([], &current) == errSecSuccess, let current,
              SecCodeCheckValidity(current, [], nil) == errSecSuccess else { return nil }
        var onDisk: SecStaticCode?
        guard SecCodeCopyStaticCode(current, [], &onDisk) == errSecSuccess, let onDisk else { return nil }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(onDisk, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let team = (information as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
              !team.isEmpty else { return nil }
        return team
    }()

    static func appRequirement(team: String) -> SecRequirement? {
        // The team goes into requirement source text, so it must be nothing but an identifier.
        guard !team.isEmpty, team.unicodeScalars.allSatisfy({ $0.isASCII && CharacterSet.alphanumerics.contains($0) }) else {
            return nil
        }
        let text = "anchor apple generic and identifier \"\(OxtunIdentifiers.appBundleID)\""
            + " and certificate leaf[subject.OU] = \"\(team)\""
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess else { return nil }
        return requirement
    }

    /// The peer's running code, found by audit token. A process id could be
    /// reused by another program between the lookup and the check; a token cannot.
    static func code(ofPeerOn socket: Int32) -> SecCode? {
        var token = audit_token_t()
        var length = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(socket, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0,
              length == socklen_t(MemoryLayout<audit_token_t>.size) else { return nil }
        let attributes = [kSecGuestAttributeAudit: Data(bytes: &token, count: MemoryLayout<audit_token_t>.size)] as CFDictionary
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess else { return nil }
        return code
    }
}
