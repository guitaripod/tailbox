import Foundation
import NIOCore

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Which peers may reach the daemon at all: this machine, and the tailnet's own address space. Anything
/// else (the LAN, the internet through a forwarded port) is dropped before a request is read.
enum PeerRange {
    static func isAllowed(_ address: SocketAddress?) -> Bool {
        guard let address else { return false }
        switch address {
        case .v4(let v4):
            return allowed(v4: UInt32(bigEndian: v4.address.sin_addr.s_addr))
        case .v6(let v6):
            return withUnsafeBytes(of: v6.address.sin6_addr) { allowed(v6: Array($0)) }
        case .unixDomainSocket:
            return false
        }
    }

    static func isLoopback(_ address: SocketAddress?) -> Bool {
        guard let address else { return false }
        switch address {
        case .v4(let v4):
            return UInt32(bigEndian: v4.address.sin_addr.s_addr) >> 24 == 127
        case .v6(let v6):
            let bytes = withUnsafeBytes(of: v6.address.sin6_addr) { Array($0) }
            if bytes.prefix(15).allSatisfy({ $0 == 0 }) && bytes[15] == 1 { return true }
            if let mapped = mappedV4(bytes) { return mapped >> 24 == 127 }
            return false
        case .unixDomainSocket:
            return false
        }
    }

    static func allowed(v4 value: UInt32) -> Bool {
        value >> 24 == 127 || value & 0xFFC0_0000 == 0x6440_0000
    }

    static func allowed(v6 bytes: [UInt8]) -> Bool {
        guard bytes.count == 16 else { return false }
        if bytes.prefix(15).allSatisfy({ $0 == 0 }) && bytes[15] == 1 { return true }
        if let mapped = mappedV4(bytes) { return allowed(v4: mapped) }
        return Array(bytes.prefix(6)) == [0xFD, 0x7A, 0x11, 0x5C, 0xA1, 0xE0]
    }

    static func mappedV4(_ bytes: [UInt8]) -> UInt32? {
        guard bytes.count == 16, bytes.prefix(10).allSatisfy({ $0 == 0 }), bytes[10] == 0xFF, bytes[11] == 0xFF else { return nil }
        return bytes[12...15].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
    }
}

/// Closes a connection from outside the allowed range the moment it opens, before the HTTP layer sees a byte.
final class PeerGateHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = NIOAny

    func handlerAdded(context: ChannelHandlerContext) {
        if context.channel.isActive { verify(context) }
    }

    func channelActive(context: ChannelHandlerContext) {
        verify(context)
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard PeerRange.isAllowed(context.channel.remoteAddress) else {
            context.close(promise: nil)
            return
        }
        context.fireChannelRead(data)
    }

    private func verify(_ context: ChannelHandlerContext) {
        if !PeerRange.isAllowed(context.channel.remoteAddress) { context.close(promise: nil) }
    }
}

/// Defence against a web page talking to the daemon through the user's browser: the names a browser can
/// reach it by are the tailnet's, the machine's own and bare IPs. A rebinding attack arrives under a name
/// that is none of these.
struct HostPolicy: Sendable {
    var machineNames: Set<String>
    var extraHosts: [String]

    private static let suffixes = [".ts.net", ".local", ".lan", ".home.arpa", ".internal"]

    func allows(hostHeader: String) -> Bool {
        var host = hostHeader.lowercased()
        if host.hasPrefix("[") { return host.contains("]") }
        if let colon = host.lastIndex(of: ":"), host.filter({ $0 == ":" }).count == 1 {
            host = String(host[..<colon])
        }
        if host.isEmpty { return false }
        if host == "localhost" || machineNames.contains(host) { return true }
        if !host.contains(".") { return true }
        if host.allSatisfy({ $0.isNumber || $0 == "." }) { return host.split(separator: ".").count == 4 }
        if Self.suffixes.contains(where: { host.hasSuffix($0) }) { return true }
        return extraHosts.contains { rule in
            let rule = rule.lowercased()
            if rule.hasPrefix("*.") { return host.hasSuffix(rule.dropFirst()) }
            return host == rule
        }
    }
}
