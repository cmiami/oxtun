import Darwin
import Foundation

/// Finds the utun socket NetworkExtension opened for this provider.
///
/// NEPacketTunnelProvider does not expose its file descriptor, so (like
/// wireguard-apple) we scan the process's descriptors for a kernel control
/// socket connected to UTUN_CONTROL_NAME.
struct UtunDiscovery {
    struct Interface: Sendable, Equatable {
        var fileDescriptor: Int32
        var name: String
    }

    /// CTLIOCGINFO, _IOWR('N', 3, struct ctl_info): a function-like macro Swift cannot import.
    private static let ctliocginfo: UInt = 0xc064_4e03

    /// Every utun control socket open in this process.
    let interfaces: [Interface]
    /// Open descriptors in this process, logged so leaks across sessions show up.
    let openDescriptors: Int

    /// One pass over the descriptor table.
    init() {
        var info = ctl_info()
        withUnsafeMutableBytes(of: &info.ctl_name) { $0.copyBytes(from: UTUN_CONTROL_NAME.utf8.prefix($0.count - 1)) }
        var interfaces: [Interface] = []
        var open = 0
        for fd in 0..<min(getdtablesize(), 4096) where fcntl(fd, F_GETFD) != -1 {
            open += 1
            var address = sockaddr_ctl()
            var length = socklen_t(MemoryLayout<sockaddr_ctl>.size)
            let result = withUnsafeMutablePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(fd, $0, &length) }
            }
            guard result == 0, Int32(address.sc_family) == AF_SYSTEM, Int32(address.ss_sysaddr) == AF_SYS_CONTROL else { continue }
            // Any kernel control socket can translate the name to an id.
            if info.ctl_id == 0, withUnsafeMutablePointer(to: &info, { ioctl(fd, Self.ctliocginfo, $0) }) != 0 { continue }
            guard address.sc_id == info.ctl_id, let name = Self.interfaceName(of: fd) else { continue }
            interfaces.append(Interface(fileDescriptor: fd, name: name))
        }
        self.interfaces = interfaces
        openDescriptors = open
    }

    /// The provider's utun, as a duplicate the caller closes once the engine
    /// has made its own: the original is NetworkExtension's, and if it closed
    /// meanwhile its number could be reused by something else.
    ///
    /// `name` is the provider's `virtualInterface` name; when the system
    /// supplies it, only that interface is accepted, because a reused
    /// extension process may still hold other utun descriptors. Without a name
    /// the choice is only safe when there is exactly one candidate.
    func claim(named name: String?, events: EventLog) throws -> Interface {
        let found: Interface?
        if let name {
            found = interfaces.first { $0.name == name }
        } else if interfaces.count > 1 {
            let names = interfaces.map(\.name).joined(separator: ", ")
            events.record(.error, "Several tunnel interfaces are open (\(names)) and the system did not say which is ours")
            found = nil
        } else {
            found = interfaces.first
        }
        guard let found else { throw TunnelError.utunNotFound }
        let copy = fcntl(found.fileDescriptor, F_DUPFD_CLOEXEC, 0)
        guard copy >= 0 else { throw TunnelError.utunNotFound }
        // Checked on the copy: it is what the engine gets.
        guard Self.interfaceName(of: copy) == found.name else {
            close(copy)
            throw TunnelError.utunNotFound
        }
        return Interface(fileDescriptor: copy, name: found.name)
    }

    /// The interface name if `fd` is a utun control socket.
    private static func interfaceName(of fd: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(IFNAMSIZ))
        var length = socklen_t(buffer.count)
        guard getsockopt(fd, SYSPROTO_CONTROL, UTUN_OPT_IFNAME, &buffer, &length) == 0 else { return nil }
        let bytes = buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
        let name = String(decoding: bytes, as: UTF8.self)
        return name.hasPrefix("utun") ? name : nil
    }
}
