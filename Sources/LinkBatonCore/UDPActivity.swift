import Darwin

struct UDPActivity {
    private var previous: [UInt64: UDPConnection]?
    private var pending: [Int: [ContinuousClock.Instant]] = [:]

    mutating func observe(_ current: [UInt64: UDPConnection]?, at now: ContinuousClock.Instant)
        -> (replies: Set<Int>, unanswered: Set<Int>) {
        defer { previous = current }
        guard let previous, let current else {
            pending.removeAll()
            return ([], [])
        }

        var sent = Set<Int>(), replies = Set<Int>()
        for (id, socket) in current {
            let old = previous[id]
            if let old {
                // Reconnected sockets can carry counters from their former peer.
                guard socket.peer == old.peer, socket.port == old.port,
                      socket.sent >= old.sent, socket.received >= old.received else { continue }
            }
            guard socket.sent > 0 else { continue }
            if socket.received > (old?.received ?? 0) { replies.insert(socket.peer) }
            // Only infer silence for likely request/response traffic (DNS, QUIC, DoQ).
            if socket.sent > (old?.sent ?? 0), [53, 443, 853].contains(socket.port) {
                sent.insert(socket.peer)
            }
        }

        // A burst or many simultaneous sockets to one host count as a single observation.
        pending = pending.compactMapValues { times in
            let recent = times.filter { now - $0 < .seconds(15) }
            return recent.isEmpty ? nil : recent
        }
        var unanswered = Set<Int>()
        for peer in replies { pending[peer] = nil }
        for peer in sent.subtracting(replies) {
            pending[peer, default: []].append(now)
            if let times = pending[peer], times.count >= 3, let first = times.first, now - first >= .seconds(2) {
                unanswered.insert(peer)
            }
        }
        return (replies, unanswered)
    }
}

struct UDPConnection: Sendable {
    let peer: Int
    let port: UInt16
    let received, sent: UInt64

    static func snapshot() -> [UInt64: UDPConnection]? {
        readSocketTable("net.inet.udp.pcblist_n", parse: parse)
    }

    // XNU bsd/netinet/in_pcb.h (xinpcb_n) and bsd/sys/socketvar.h (xsockstat_n).
    // The public SDK omits these packed records. Reject unfamiliar layouts without affecting TCP.
    static func parse(_ bytes: UnsafeRawBufferPointer) -> [UInt64: UDPConnection]? {
        let header = MemoryLayout<xinpgen>.size
        let end = bytes.count - header
        guard end >= header, bytes.loadUnaligned(as: xinpgen.self).xig_len == header,
              bytes.loadUnaligned(fromByteOffset: end, as: xinpgen.self).xig_len == header else { return nil }

        var sockets: [UInt64: UDPConnection] = [:]
        var endpoint: (id: UInt64, peer: Int?, port: UInt16)?
        var offset = header
        while offset < end {
            guard end - offset >= 8 else { return nil }
            let length = Int(bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
            let kind = bytes.loadUnaligned(fromByteOffset: offset + 4, as: UInt32.self)
            let stride = (length + 7) & ~7
            guard length >= 8, stride <= end - offset else { return nil }
            switch kind {
            case 0x10: // XSO_INPCB
                guard length == 104, endpoint == nil else { return nil }
                let port = UInt16(bigEndian: bytes.loadUnaligned(fromByteOffset: offset + 16, as: UInt16.self))
                let id = bytes.loadUnaligned(fromByteOffset: offset + 28, as: UInt64.self)
                var socket = xinpcb64()
                socket.inp_vflag = bytes[offset + 44]
                socket.inp_dependfaddr.inp6_foreign = bytes.loadUnaligned(fromByteOffset: offset + 48, as: in6_addr.self)
                endpoint = (id, socket.publicPeer, port)
            case 0x08: // XSO_STATS, first data_stats entry contains packet totals.
                guard length == 136, let info = endpoint else { return nil }
                if info.port != 0, let peer = info.peer {
                    sockets[info.id] = UDPConnection(
                        peer: peer, port: info.port,
                        received: bytes.loadUnaligned(fromByteOffset: offset + 8, as: UInt64.self),
                        sent: bytes.loadUnaligned(fromByteOffset: offset + 24, as: UInt64.self)
                    )
                }
                endpoint = nil
            default: break
            }
            offset += stride
        }
        return endpoint == nil ? sockets : nil
    }
}
