#if os(macOS)
import Darwin
import Foundation

extension DirectAddress {
    public struct LocalInterface: Hashable, Sendable {
        public let address: DirectAddress
        public let name: String
        public let isPointToPoint: Bool
    }

    /// Private addresses assigned to active Mac interfaces, with tunnel interfaces first.
    public static func localInterfaces() -> [LocalInterface] {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let interfaces else { return [] }
        defer { freeifaddrs(interfaces) }

        var candidates = Set<LocalInterface>()
        var current: UnsafeMutablePointer<ifaddrs>? = interfaces
        while let entry = current?.pointee {
            current = entry.ifa_next
            guard entry.ifa_flags & UInt32(IFF_UP) != 0,
                  let socket = entry.ifa_addr, let name = entry.ifa_name else { continue }
            let family = Int32(socket.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(socket, socklen_t(socket.pointee.sa_len), &buffer,
                              socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0,
                  let address = DirectAddress(host: String(decoding: buffer.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:)), as: UTF8.self)),
                  address.isPrivateIP else { continue }
            candidates.insert(LocalInterface(address: address, name: String(cString: name),
                                            isPointToPoint: entry.ifa_flags & UInt32(IFF_POINTOPOINT) != 0))
        }

        return candidates.sorted { lhs, rhs in
            if lhs.isPointToPoint != rhs.isPointToPoint { return lhs.isPointToPoint }
            if lhs.name != rhs.name { return lhs.name < rhs.name }
            return lhs.address.host < rhs.address.host
        }
    }
}
#endif
