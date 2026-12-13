import Darwin
import Foundation
import SystemConfiguration

/// Read only the local TCP and UDP tables, off the UI thread. Each network gets a fresh baseline.
public actor PassiveConnectivity {
    public enum Status: Sendable { case unknown, responding, stalled }

    private var evidence = TrafficEvidence()

    public init() {}

    public func sample() -> Status {
        sampleWithOutageEvidence().status
    }

    public func sampleWithOutageEvidence() -> (status: Status, outage: Bool) {
        let status = evidence.observe(TCPConnection.snapshot(), udp: UDPConnection.snapshot(), at: .now)
        return (status, evidence.hasOutageEvidence)
    }
}

struct TrafficEvidence {
    private var previous: [UInt64: TCPConnection]?
    private var datagrams = UDPActivity()
    private var waitingSince: [UInt64: ContinuousClock.Instant] = [:]
    private var failures: [Int: ContinuousClock.Instant] = [:]
    private var lastResponse: ContinuousClock.Instant?
    private var stalled = false
    private(set) var hasOutageEvidence = false

    mutating func observe(_ connections: [UInt64: TCPConnection]?, udp: [UInt64: UDPConnection]? = nil,
                          at now: ContinuousClock.Instant) -> PassiveConnectivity.Status {
        guard connections != nil || udp != nil else {
            self = TrafficEvidence()
            return .unknown
        }

        // A reply from a background connection cannot cancel failures on other destinations.
        let tcp = observeTCP(connections, at: now)
        let udp = datagrams.observe(udp, at: now)
        failures = failures.filter { now - $0.value < .seconds(15) }
        for peer in udp.unanswered.union(tcp.unanswered) { failures[peer] = now }
        for peer in udp.replies.union(tcp.replies) { failures[peer] = nil }

        let responded = !tcp.replies.isEmpty || !udp.replies.isEmpty
        if responded { lastResponse = now }
        // After a quiet period, sustained healthy traffic can clear past failures
        // even if the affected clients never retry those exact destinations.
        if responded, let latest = failures.values.max(), now - latest >= .seconds(5) {
            failures.removeAll()
        }
        if failures.count >= 2 { stalled = true }
        else if responded { stalled = false }

        // A local proxy may multiplex all destinations through one public address.
        // Track requests still awaiting their first reply independently of that address.
        let waiting = waitingSince.filter { now - $0.value >= .seconds(3) }
        // The menu can flag partial failures. Switching networks requires fresh failures
        // and no recent public replies, even when the displayed warning is still latched.
        let recentReply = lastResponse.map { now - $0 < .seconds(30) } ?? false
        let waitingPeers = Set(waiting.keys.compactMap { connections?[$0]?.peer })
        hasOutageEvidence = !recentReply && waitingPeers.union(failures.keys).count >= 2
        if stalled || hasOutageEvidence || waiting.count >= 2 || waiting.values.contains(where: { now - $0 >= .seconds(6) }) {
            return .stalled
        }
        if recentReply { return .responding }
        return .unknown
    }

    private mutating func observeTCP(_ connections: [UInt64: TCPConnection]?, at now: ContinuousClock.Instant)
        -> (replies: Set<Int>, unanswered: Set<Int>) {
        defer { previous = connections }
        guard let connections else {
            waitingSince.removeAll()
            return ([], [])
        }
        var replies = Set<Int>(), unanswered = Set<Int>()
        waitingSince = waitingSince.filter { connections[$0.key]?.awaitingReply == true }
        for (id, connection) in connections {
            if connection.awaitingReply {
                if waitingSince[id] == nil { waitingSince[id] = now }
                continue
            }
            guard let previous else { continue }
            let old = previous[id]
            // An ACK on its own does not mean a request got a response.
            if connection.handshakeComplete && connection.backoff == 0 &&
                (old?.handshakeComplete != true || old?.received != connection.received) {
                replies.insert(connection.peer)
            }
            if connection.backoff >= 2 && connection.backoff > (old?.backoff ?? 0) {
                unanswered.insert(connection.peer)
            }
        }
        return (replies, unanswered)
    }
}

struct TCPConnection: Sendable {
    let peer: Int
    let handshakeComplete: Bool
    let received: UInt32
    let backoff: Int32
    var awaitingReply = false

    static func snapshot() -> [UInt64: TCPConnection]? {
        readSocketTable("net.inet.tcp.pcblist64") { parse($0, proxyPorts: localProxyPorts()) }
    }

    private static func localProxyPorts() -> Set<UInt16> {
        guard let settings = SCDynamicStoreCopyProxies(nil) as? [String: Any] else { return [] }
        var ports = Set<UInt16>()
        for scheme in ["HTTP", "HTTPS", "SOCKS"] {
            guard settings[scheme + "Enable"] as? Int == 1,
                  let host = settings[scheme + "Proxy"] as? String, ["127.0.0.1", "::1", "localhost"].contains(host),
                  let port = settings[scheme + "Port"] as? UInt16 else { continue }
            ports.insert(port)
        }
        return ports
    }

    static func parse(_ bytes: UnsafeRawBufferPointer) -> [UInt64: TCPConnection]? {
        parse(bytes, proxyPorts: [])
    }

    // The kernel wraps the connection records in two generation headers.
    static func parse(_ bytes: UnsafeRawBufferPointer, proxyPorts: Set<UInt16>) -> [UInt64: TCPConnection]? {
        let header = MemoryLayout<xinpgen>.size
        let size = MemoryLayout<xtcpcb64>.size
        guard bytes.count >= 2 * header, (bytes.count - 2 * header).isMultiple(of: size),
              bytes.loadUnaligned(as: xinpgen.self).xig_len == header,
              bytes.loadUnaligned(fromByteOffset: bytes.count - header, as: xinpgen.self).xig_len == header else { return nil }

        var connections: [UInt64: TCPConnection] = [:]
        for offset in stride(from: header, to: bytes.count - header, by: size) {
            let tcp = bytes.loadUnaligned(fromByteOffset: offset, as: xtcpcb64.self)
            guard tcp.xt_len == size else { return nil }
            // Short transfers can finish between samples. TIME_WAIT still records the completed handshake.
            guard tcp.t_state == TCPS_SYN_SENT || tcp.t_state == TCPS_ESTABLISHED || tcp.t_state == TCPS_TIME_WAIT else { continue }
            let socket = tcp.xt_inpcb
            let port = UInt16(bigEndian: socket.inp_fport)
            let proxy = proxyPorts.contains(port) && socket.isLoopback
            let web = port == 80 || port == 443 || proxy
            let sent = tcp.snd_max &- tcp.iss
            let received = tcp.rcv_nxt &- tcp.irs
            // Both initial sequence numbers include the SYN. Ignore idle preconnected sockets.
            let waiting = web && (tcp.t_state == TCPS_SYN_SENT ||
                (tcp.t_state == TCPS_ESTABLISHED && sent > 1 && received <= 1))
            // Only stalled client requests are relevant on loopback. A successful local
            // handshake or a proxy error page must never certify Internet connectivity.
            guard let peer = socket.publicPeer ?? (proxy && waiting ? port.hashValue : nil) else { continue }
            connections[socket.inp_gencnt] = TCPConnection(
                peer: peer, handshakeComplete: tcp.t_state != TCPS_SYN_SENT && (!web || received > 1),
                received: tcp.rcv_nxt, backoff: tcp.t_rxtshift, awaitingReply: waiting
            )
        }
        return connections
    }
}

func readSocketTable<T>(_ key: String, parse: (UnsafeRawBufferPointer) -> T?) -> T? {
    var length = 0
    guard sysctlbyname(key, nil, &length, nil, 0) == 0, length > 0 else { return nil }
    var data = Data(count: length)
    let result = data.withUnsafeMutableBytes { sysctlbyname(key, $0.baseAddress, &length, nil, 0) }
    guard result == 0, length <= data.count else { return nil }
    return data.withUnsafeBytes { parse(UnsafeRawBufferPointer(rebasing: $0.prefix(length))) }
}

extension xinpcb64 {
    var isLoopback: Bool {
        if Int32(inp_vflag) & INP_IPV4 != 0 {
            return UInt32(bigEndian: inp_dependfaddr.inp46_foreign.ia46_addr4.s_addr) >> 24 == 127
        }
        let v6 = inp_dependfaddr.inp6_foreign.__u6_addr.__u6_addr32
        return v6.0 == 0 && v6.1 == 0 && v6.2 == 0 && UInt32(bigEndian: v6.3) == 1
    }

    // Keep only a process-local hash. Loopback, LAN and proxy fake IPs are not internet responses.
    var publicPeer: Int? {
        let remote = inp_dependfaddr
        if Int32(inp_vflag) & INP_IPV4 != 0 {
            let address = UInt32(bigEndian: remote.inp46_foreign.ia46_addr4.s_addr)
            let a = address >> 24, b = address >> 16 & 255
            guard a != 0, a != 10, a != 127, a < 224,
                  !(a == 100 && (64...127).contains(b)),
                  !(a == 169 && b == 254), !(a == 172 && (16...31).contains(b)),
                  !(a == 192 && b == 168), !(a == 198 && (18...19).contains(b)) else { return nil }
            return address.hashValue
        }
        let address = remote.inp6_foreign.__u6_addr.__u6_addr32
        guard Int32(inp_vflag) & INP_IPV6 != 0, UInt32(bigEndian: address.0) >> 29 == 1 else { return nil }
        var hash = Hasher()
        hash.combine(address.0); hash.combine(address.1); hash.combine(address.2); hash.combine(address.3)
        return hash.finalize()
    }
}
