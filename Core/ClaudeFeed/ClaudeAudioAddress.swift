import Foundation

/// Audit 2 #20: the server checked the audio link's address when Claude sent it, but the iPhone
/// resolves the name again when it downloads. A name can answer publicly for the server and then
/// with a private address (DNS rebinding), so the iPhone checks the address itself, at fetch time.
enum ClaudeAudioAddress {
    static let rejection = ClaudeFeedRejection(reason: "The audio link must point to a public internet address.")

    /// Every address the name resolves to must be public. Throws the rejection otherwise.
    static func check(host: String) async throws {
        let addresses = try await Task.detached { try ClaudeAudioAddress.resolve(host) }.value
        guard !addresses.isEmpty, addresses.allSatisfy(isPublic) else { throw rejection }
    }

    /// IPv4 (4 bytes) and IPv6 (16 bytes) answers for `host`, as the system resolver gives them now.
    static func resolve(_ host: String) throws -> [[UInt8]] {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC; hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, "443", &hints, &result) == 0, let first = result else { throw rejection }
        defer { freeaddrinfo(first) }
        var addresses: [[UInt8]] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let info = cursor {
            if let address = info.pointee.ai_addr {
                if Int32(address.pointee.sa_family) == AF_INET {
                    let v4 = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                    addresses.append(withUnsafeBytes(of: v4) { Array($0) })
                } else if Int32(address.pointee.sa_family) == AF_INET6 {
                    let v6 = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
                    addresses.append(withUnsafeBytes(of: v6) { Array($0) })
                }
            }
            cursor = info.pointee.ai_next
        }
        return addresses
    }

    /// The bytes of a numeric address such as URLSessionTaskTransactionMetrics.remoteAddress.
    static func bytes(_ text: String) -> [UInt8]? {
        var v4 = in_addr()
        if inet_pton(AF_INET, text, &v4) == 1 { return withUnsafeBytes(of: v4) { Array($0) } }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, text, &v6) == 1 { return withUnsafeBytes(of: v6) { Array($0) } }
        return nil
    }

    /// False for private, loopback, link-local, shared (CGNAT), multicast, documentation and reserved ranges.
    static func isPublic(_ b: [UInt8]) -> Bool {
        if b.count == 4 {
            switch (b[0], b[1], b[2]) {
            case (0, _, _), (10, _, _), (127, _, _): return false
            case (100, 64...127, _): return false                  // shared address space (CGNAT)
            case (169, 254, _): return false                       // link-local
            case (172, 16...31, _), (192, 168, _): return false    // private
            case (192, 0, 0), (192, 0, 2), (198, 51, 100), (203, 0, 113): return false
            case (198, 18...19, _): return false                   // benchmarking
            default: return b[0] < 224                             // multicast and reserved
            }
        }
        guard b.count == 16 else { return false }
        // IPv4-mapped (::ffff:a.b.c.d) and NAT64 (64:ff9b::a.b.c.d, used on IPv6-only networks): the IPv4 inside decides.
        if b[0..<10].allSatisfy({ $0 == 0 }) && b[10] == 0xff && b[11] == 0xff { return isPublic(Array(b[12...])) }
        if Array(b[0..<12]) == [0x00, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0] { return isPublic(Array(b[12...])) }
        // 6to4 (2002::/16) embeds an IPv4 address too.
        if b[0] == 0x20 && b[1] == 0x02 { return isPublic(Array(b[2..<6])) }
        if b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x0d && b[3] == 0xb8 { return false } // documentation
        // Only global unicast (2000::/3) is public; this leaves out ::, ::1, ULA (fc00::/7),
        // link-local (fe80::/10) and multicast (ff00::/8).
        return b[0] & 0xe0 == 0x20
    }
}
