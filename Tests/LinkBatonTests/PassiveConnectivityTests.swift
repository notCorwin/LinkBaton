import Darwin
import Foundation
import Testing
@testable import LinkBatonCore

@Suite("Passive connectivity")
struct PassiveConnectivityTests {
    private let start = ContinuousClock.now

    private func timeout(_ peer: Int, _ count: Int32 = 2) -> TCPConnection {
        TCPConnection(peer: peer, handshakeComplete: false, received: 0, backoff: count)
    }

    private func connected(_ received: UInt32 = 1) -> TCPConnection {
        TCPConnection(peer: 3, handshakeComplete: true, received: received, backoff: 0)
    }

    @Test("A baseline and idle sockets cannot establish connectivity")
    func idle() {
        var monitor = TrafficEvidence()
        let sockets: [UInt64: TCPConnection] = [1: connected(), 2: timeout(2), 3: timeout(3)]
        #expect(monitor.observe(sockets, at: start) == .unknown)
        #expect(monitor.observe(sockets, at: start + .seconds(3)) == .unknown)
        #expect(monitor.observe([:], at: start + .seconds(12)) == .unknown)
    }

    @Test("A single destination, isolated losses and old timeouts do not indicate an outage")
    func isolatedFailures() {
        var monitor = TrafficEvidence()
        _ = monitor.observe([:], at: start)
        #expect(monitor.observe([1: timeout(1), 2: timeout(1), 3: timeout(2, 1)], at: start + .seconds(3)) == .unknown)
        #expect(monitor.observe([1: timeout(1), 3: timeout(2)], at: start + .seconds(20)) == .unknown)
        #expect(monitor.observe([1: timeout(1, 3), 3: timeout(2)], at: start + .seconds(23)) == .stalled)
    }

    @Test("Repeated timeouts across peers are cleared by a real response, not an idle socket")
    func recovery() {
        var monitor = TrafficEvidence()
        _ = monitor.observe([3: connected()], at: start)
        #expect(monitor.observe([1: timeout(1), 3: connected()], at: start + .seconds(3)) == .unknown)
        #expect(monitor.observe([2: timeout(2), 3: connected()], at: start + .seconds(6)) == .stalled)
        #expect(monitor.observe([3: connected()], at: start + .seconds(30)) == .stalled)
        #expect(monitor.observe([3: connected(2)], at: start + .seconds(33)) == .responding)
        #expect(monitor.observe([:], at: start + .seconds(64)) == .unknown)
    }

    @Test("Background traffic cannot mask simultaneous failures or revive expired ones")
    func concurrentFailures() {
        var monitor = TrafficEvidence()
        _ = monitor.observe([3: connected()], at: start)
        #expect(monitor.observe([1: timeout(1), 2: timeout(2), 3: connected(2)], at: start + .seconds(1)) == .stalled)
        #expect(monitor.observe([3: connected(3)], at: start + .seconds(2)) == .stalled)
        #expect(monitor.observe([3: connected(4)], at: start + .seconds(6)) == .responding)
        #expect(monitor.observe([3: connected(4)], at: start + .seconds(7)) == .responding)
    }

    @Test("Partial failures and stale warnings cannot justify switching to a hotspot")
    func outageEvidence() {
        var monitor = TrafficEvidence()
        _ = monitor.observe([:], at: start)
        #expect(!monitor.hasOutageEvidence)
        let failed: [UInt64: TCPConnection] = [1: timeout(1), 2: timeout(2)]
        #expect(monitor.observe(failed, at: start + .seconds(1)) == .stalled)
        #expect(monitor.hasOutageEvidence)
        #expect(monitor.observe([:], at: start + .seconds(17)) == .stalled)
        #expect(!monitor.hasOutageEvidence)

        var mixed = failed
        mixed[3] = connected()
        #expect(monitor.observe(mixed, at: start + .seconds(18)) == .stalled)
        #expect(!monitor.hasOutageEvidence)
        #expect(monitor.observe(failed, at: start + .seconds(19)) == .stalled)
        #expect(!monitor.hasOutageEvidence)
        #expect(monitor.observe(nil, at: start + .seconds(20)) == .unknown)
        #expect(!monitor.hasOutageEvidence)
    }

    @Test("Several blocked requests to one destination cannot trigger hotspot fallback")
    func waitingPeers() {
        var monitor = TrafficEvidence()
        var first = timeout(1)
        first.awaitingReply = true
        var second = timeout(2)
        second.awaitingReply = true
        _ = monitor.observe([1: first, 2: first], at: start)
        #expect(monitor.observe([1: first, 2: first], at: start + .seconds(5)) == .stalled)
        #expect(!monitor.hasOutageEvidence)
        _ = monitor.observe([1: first, 3: second], at: start + .seconds(6))
        _ = monitor.observe([1: first, 3: second], at: start + .seconds(10))
        #expect(monitor.hasOutageEvidence)
    }

    @Test("A matching reply clears the failure on its own destination")
    func matchedRecovery() {
        var monitor = TrafficEvidence()
        _ = monitor.observe([:], at: start)
        #expect(monitor.observe([2: timeout(2), 3: timeout(3)], at: start + .seconds(1)) == .stalled)
        #expect(monitor.observe([3: connected()], at: start + .seconds(2)) == .responding)
    }

    @Test("One proxy can carry several blocked requests despite background replies")
    func proxyWait() throws {
        let frameSize = MemoryLayout<xinpgen>.size
        var header = xinpgen()
        header.xig_len = UInt32(frameSize)
        let frame = withUnsafeBytes(of: header) { Data($0) }
        var record = xtcpcb64()
        record.xt_len = UInt32(MemoryLayout<xtcpcb64>.size)
        record.xt_inpcb.inp_gencnt = 1
        record.xt_inpcb.inp_vflag = UInt8(INP_IPV4)
        record.xt_inpcb.inp_dependfaddr.inp46_foreign.ia46_addr4.s_addr = inet_addr("127.0.0.1")
        record.xt_inpcb.inp_fport = UInt16(7897).bigEndian
        record.t_state = TCPS_ESTABLISHED
        record.snd_max = 1
        record.rcv_nxt = 1
        func parse(_ ports: Set<UInt16>) -> [UInt64: TCPConnection]? {
            let data = frame + withUnsafeBytes(of: record) { Data($0) } + frame
            return data.withUnsafeBytes { TCPConnection.parse($0, proxyPorts: ports) }
        }
        #expect(parse([7897])?.isEmpty == true)
        record.snd_max = 40
        #expect(parse([])?.isEmpty == true)
        let pending = try #require(parse([7897])?[1])
        #expect(pending.awaitingReply)
        var monitor = TrafficEvidence()
        _ = monitor.observe([1: pending, 2: pending], at: start)
        #expect(monitor.observe([1: pending, 2: pending, 3: connected()], at: start + .seconds(2)) == .responding)
        #expect(monitor.observe([1: pending, 2: pending, 3: connected(2)], at: start + .seconds(3)) == .stalled)
        #expect(monitor.observe([1: pending, 3: connected(3)], at: start + .seconds(6)) == .stalled)
        record.rcv_nxt = 500
        #expect(parse([7897])?.isEmpty == true)
        #expect(monitor.observe(parse([7897]), at: start + .seconds(7)) == .responding)
    }

    @Test("Local, private and fake-IP destinations are excluded from both outcomes")
    func addressScope() {
        func peer(_ address: String) -> Int? {
            var socket = xinpcb64()
            if address.contains(":") {
                socket.inp_vflag = UInt8(INP_IPV6)
                inet_pton(AF_INET6, address, &socket.inp_dependfaddr.inp6_foreign)
            } else {
                socket.inp_vflag = UInt8(INP_IPV4)
                inet_pton(AF_INET, address, &socket.inp_dependfaddr.inp46_foreign.ia46_addr4)
            }
            return socket.publicPeer
        }
        for address in ["127.0.0.1", "10.0.0.1", "100.64.1.1", "169.254.2.1", "172.31.1.1", "192.168.0.1",
                        "198.18.1.1", "198.19.1.1", "224.0.0.1", "::1", "fe80::1", "fd00::1"] {
            #expect(peer(address) == nil)
        }
        #expect(peer("1.1.1.1") != nil)
        #expect(peer("2606:4700:4700::1111") != nil)
    }

    @Test("Kernel records are bounded and malformed snapshots are discarded")
    func parsing() throws {
        var header = xinpgen()
        header.xig_len = UInt32(MemoryLayout<xinpgen>.size)
        var tcp = xtcpcb64()
        tcp.xt_len = UInt32(MemoryLayout<xtcpcb64>.size)
        tcp.xt_inpcb.inp_gencnt = 42
        tcp.xt_inpcb.inp_vflag = UInt8(INP_IPV4)
        tcp.xt_inpcb.inp_dependfaddr.inp46_foreign.ia46_addr4.s_addr = inet_addr("1.1.1.1")
        tcp.t_state = TCPS_SYN_SENT
        tcp.t_rxtshift = 3
        let frame = withUnsafeBytes(of: header) { Data($0) }
        var data = frame + withUnsafeBytes(of: tcp) { Data($0) } + frame
        let parsed = try #require(data.withUnsafeBytes(TCPConnection.parse))
        #expect(parsed[42]?.backoff == 3)
        #expect(parsed[42]?.handshakeComplete == false)
        tcp.t_state = TCPS_TIME_WAIT
        tcp.t_rxtshift = 0
        let closed = frame + withUnsafeBytes(of: tcp) { Data($0) } + frame
        let completed = try #require(closed.withUnsafeBytes(TCPConnection.parse))
        var monitor = TrafficEvidence()
        _ = monitor.observe(parsed, at: start)
        #expect(monitor.observe(completed, at: start + .seconds(3)) == .responding)

        data[frame.count] = 0
        #expect(data.withUnsafeBytes(TCPConnection.parse) == nil)
        data.removeLast()
        #expect(data.withUnsafeBytes(TCPConnection.parse) == nil)
    }
}
