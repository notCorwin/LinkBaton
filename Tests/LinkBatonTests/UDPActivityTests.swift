import Darwin
import Foundation
import Testing
@testable import LinkBatonCore

@Suite("Passive UDP connectivity")
struct UDPActivityTests {
    private let start = ContinuousClock.now

    private func flow(_ peer: Int, port: UInt16 = 443, sent: UInt64, received: UInt64 = 0) -> UDPConnection {
        UDPConnection(peer: peer, port: port, received: received, sent: sent)
    }

    @Test("UDP alone can indicate stalled traffic and a new reply restores connectivity")
    func recovery() {
        var monitor = TrafficEvidence()
        _ = monitor.observe(nil, udp: [:], at: start)
        for step in 1...3 {
            let sample = [UInt64(1): flow(1, port: 53, sent: UInt64(step)), 2: flow(2, sent: UInt64(step))]
            let result = monitor.observe(nil, udp: sample, at: start + .seconds(step * 3))
            #expect(result == (step == 3 ? .stalled : .unknown))
        }
        #expect(monitor.observe(nil, udp: [2: flow(2, sent: 3, received: 1)], at: start + .seconds(12)) == .responding)
    }

    @Test("Parallel sockets, one-way traffic, isolated bursts and idle counters do not imply an outage")
    func insufficientEvidence() {
        var monitor = TrafficEvidence()
        _ = monitor.observe([:], udp: [:], at: start)
        for step in 1...6 {
            let sent = UInt64(step)
            let sample: [UInt64: UDPConnection] = [
                1: flow(1, sent: sent), 2: flow(1, port: 53, sent: sent),
                3: flow(2, port: 5004, sent: sent), 4: flow(3, sent: 100),
                5: flow(4, port: 853, sent: step == 6 ? 3 : min(2, sent))
            ]
            #expect(monitor.observe([:], udp: sample, at: start + .seconds(step * 3)) == .unknown)
        }
    }

    @Test("Pre-existing and reassigned counters are not new replies")
    func baseline() {
        var monitor = TrafficEvidence()
        let baseline = flow(1, sent: 5, received: 5)
        #expect(monitor.observe(nil, udp: [1: baseline], at: start) == .unknown)
        #expect(monitor.observe(nil, udp: [1: baseline], at: start + .seconds(3)) == .unknown)
        #expect(monitor.observe(nil, udp: [1: flow(2, sent: 6, received: 6)], at: start + .seconds(6)) == .unknown)
        #expect(monitor.observe(nil, udp: [1: flow(2, sent: 1, received: 1)], at: start + .seconds(9)) == .unknown)
        #expect(monitor.observe(nil, udp: [2: flow(3, sent: 0, received: 4)], at: start + .seconds(12)) == .unknown)
    }

    @Test("TCP and UDP count each host once and ignore unrelated replies")
    func mixed() {
        func timeout(_ peer: Int) -> TCPConnection {
            TCPConnection(peer: peer, handshakeComplete: false, received: 0, backoff: 2)
        }
        var monitor = TrafficEvidence()
        _ = monitor.observe([:], udp: [:], at: start)
        for step in 1...3 {
            let sample = [UInt64(step): flow(1, port: 853, sent: 1)]
            #expect(monitor.observe([1: timeout(1)], udp: sample, at: start + .seconds(step * 3)) == .unknown)
        }
        #expect(monitor.observe([2: timeout(2)], udp: [:], at: start + .seconds(12)) == .stalled)
        let reply = flow(5, port: 9000, sent: 1, received: 1)
        #expect(monitor.observe([3: timeout(3), 4: timeout(4)], udp: [4: reply], at: start + .seconds(15)) == .stalled)
        let tcp = TCPConnection(peer: 5, handshakeComplete: true, received: 2, backoff: 0)
        #expect(monitor.observe([5: tcp], udp: nil, at: start + .seconds(20)) == .responding)
    }

    @Test("DNS and QUIC retries survive unrelated replies at one-second intervals")
    func backgroundTraffic() {
        var monitor = TrafficEvidence()
        _ = monitor.observe([:], udp: [:], at: start)
        for step in 1...3 {
            let count = UInt64(step)
            let udp: [UInt64: UDPConnection] = [
                1: flow(1, port: 53, sent: count), 2: flow(2, sent: count),
                3: flow(3, port: 5004, sent: count, received: count)
            ]
            let status = monitor.observe([:], udp: udp, at: start + .seconds(step))
            #expect(status == (step == 3 ? .stalled : .responding))
        }
        #expect(monitor.observe([:], udp: [2: flow(2, sent: 3, received: 1)], at: start + .seconds(4)) == .responding)
    }

    @Test("Only the data counters of connected public UDP sockets are counted")
    func kernelRecords() throws {
        let size = MemoryLayout<xinpgen>.size
        var header = xinpgen()
        header.xig_len = UInt32(size)
        let frame = withUnsafeBytes(of: header) { Data($0) }
        var record = Data(count: 104 + 32 + 136)
        func put<T>(_ value: T, _ offset: Int) {
            withUnsafeBytes(of: value) { record.replaceSubrange(offset..<(offset + $0.count), with: $0) }
        }
        put(UInt32(104), 0); put(UInt32(16), 4)
        put(UInt16(443).bigEndian, 16); put(UInt64(987), 28)
        put(UInt8(INP_IPV4), 44); put(inet_addr("1.1.1.1"), 60)
        put(UInt32(32), 104); put(UInt32(2), 108)
        put(UInt32(136), 136); put(UInt32(8), 140)
        put(UInt64(3), 144); put(UInt64(5), 160)
        func parsed() -> [UInt64: UDPConnection]? {
            (frame + record + frame).withUnsafeBytes(UDPConnection.parse)
        }
        let result = try #require(parsed()?[987])
        #expect(result.port == 443 && result.received == 3 && result.sent == 5)
        var ipv4 = xinpcb64()
        ipv4.inp_vflag = UInt8(INP_IPV4)
        ipv4.inp_dependfaddr.inp46_foreign.ia46_addr4.s_addr = inet_addr("1.1.1.1")
        #expect(result.peer == ipv4.publicPeer)
        put(inet_addr("127.0.0.1"), 60)
        #expect(parsed()?.isEmpty == true)
        put(inet_addr("1.1.1.1"), 60); put(UInt16(0), 16)
        #expect(parsed()?.isEmpty == true)
        put(UInt32.max, 136)
        #expect(parsed() == nil)
        put(UInt32(136), 136)
        record.removeLast()
        #expect(parsed() == nil)
    }
}
