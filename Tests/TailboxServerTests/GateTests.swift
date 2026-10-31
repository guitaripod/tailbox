import NIOCore
import Testing

@testable import TailboxServer

@Suite struct GateTests {
    private func v4(_ text: String) throws -> SocketAddress {
        try SocketAddress(ipAddress: text, port: 1)
    }

    @Test func onlyLoopbackAndTheTailnetMayConnect() throws {
        for allowed in ["127.0.0.1", "127.3.4.5", "100.64.0.1", "100.91.211.44", "100.127.255.254", "::1", "fd7a:115c:a1e0::1", "fd7a:115c:a1e0:ab12::9", "::ffff:100.64.1.2", "::ffff:127.0.0.1"] {
            #expect(PeerRange.isAllowed(try v4(allowed)), "\(allowed) should be allowed")
        }
        for refused in ["192.168.1.58", "10.0.0.5", "100.63.255.255", "100.128.0.1", "8.8.8.8", "169.254.1.1", "fe80::1", "fd7a:115c:a1e1::1", "2001:db8::1", "::ffff:192.168.1.5", "::"] {
            #expect(!PeerRange.isAllowed(try v4(refused)), "\(refused) should be refused")
        }
        #expect(!PeerRange.isAllowed(nil))
        #expect(!PeerRange.isAllowed(try SocketAddress(unixDomainSocketPath: "/tmp/x.sock")))
    }

    @Test func adminRoutesNeedLoopbackNotJustTheTailnet() throws {
        #expect(PeerRange.isLoopback(try v4("127.0.0.1")))
        #expect(PeerRange.isLoopback(try v4("::1")))
        #expect(PeerRange.isLoopback(try v4("::ffff:127.0.0.1")))
        #expect(!PeerRange.isLoopback(try v4("100.64.0.1")))
        #expect(!PeerRange.isLoopback(try v4("fd7a:115c:a1e0::1")))
    }

    @Test func hostNamesAreFilteredAgainstRebinding() {
        let policy = HostPolicy(machineNames: ["arch"], extraHosts: ["files.example.org", "*.corp.example"])
        for good in ["localhost:47380", "arch", "arch:47380", "macbook.taila1a09.ts.net:47380", "100.91.211.44:47380", "[fd7a:115c:a1e0::1]:47380", "nas.local", "printer.lan", "files.example.org", "wiki.corp.example", "ARCH"] {
            #expect(policy.allows(hostHeader: good), "\(good) should be allowed")
        }
        for bad in ["evil.example.com", "100.64.0.1.evil.com", "arch.evil.com", "", "attacker.net:47380", "corp.example.evil.net"] {
            #expect(!policy.allows(hostHeader: bad), "\(bad) should be refused")
        }
    }
}
