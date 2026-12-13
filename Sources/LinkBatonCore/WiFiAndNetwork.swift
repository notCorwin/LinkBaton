import CoreWLAN
import Darwin
import Foundation
import Network

struct UsableIPv4Address: Equatable, Sendable {
    let rawValue: String

    init?(_ rawValue: String) {
        let parts = rawValue.split(separator: ".", omittingEmptySubsequences: false)
        let octets = parts.compactMap { UInt8($0) }
        guard parts.count == 4, octets.count == 4 else { return nil }

        let first = octets[0], second = octets[1]
        guard first != 0, first < 224, first != 127,
              !(first == 169 && second == 254),
              !(first == 198 && (second == 18 || second == 19)) else { return nil }
        self.rawValue = rawValue
    }
}

public struct WiFiNetwork: Equatable, Sendable {
    public let interfaceName: String, ssid: String?, bssid: String?, ip: String?
    let usableAddress: UsableIPv4Address?
    public var key: String { "\(interfaceName) / \(bssid ?? "未知 BSSID") / \(ip ?? "未分配 IPv4")" }

    init(interfaceName: String, ssid: String?, bssid: String?, ip: String?) {
        self.init(interfaceName: interfaceName, ssid: ssid, bssid: bssid, ip: ip,
                  usableAddress: ip.flatMap(UsableIPv4Address.init))
    }

    fileprivate init(interfaceName: String, ssid: String?, bssid: String?, usableAddress: UsableIPv4Address?) {
        self.init(interfaceName: interfaceName, ssid: ssid, bssid: bssid, ip: usableAddress?.rawValue,
                  usableAddress: usableAddress)
    }

    private init(interfaceName: String, ssid: String?, bssid: String?, ip: String?, usableAddress: UsableIPv4Address?) {
        self.interfaceName = interfaceName
        self.ssid = ssid
        self.bssid = bssid
        self.ip = ip
        self.usableAddress = usableAddress
    }
}

public func usableIPv4(_ value: String) -> Bool {
    UsableIPv4Address(value) != nil
}

public func selectNetwork(_ networks: [WiFiNetwork]) -> WiFiNetwork? {
    networks.first { $0.ssid == AppConstants.defaultCampusSSID }
}

struct InterfaceIPv4Entry: Equatable, Sendable { let interfaceName, ip: String; let isUpAndRunning: Bool }

func selectPrimaryIPv4Addresses(from entries: [InterfaceIPv4Entry]) -> [String: UsableIPv4Address] {
    var result: [String: UsableIPv4Address] = [:]
    for entry in entries where entry.isUpAndRunning && result[entry.interfaceName] == nil {
        result[entry.interfaceName] = UsableIPv4Address(entry.ip)
    }
    return result
}

public func interfaceIPv4Addresses() -> [String: String] {
    interfaceUsableIPv4Addresses().mapValues(\.rawValue)
}

private func interfaceUsableIPv4Addresses() -> [String: UsableIPv4Address] {
    var entries: [InterfaceIPv4Entry] = [], first: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&first) == 0, let head = first else { return [:] }
    defer { freeifaddrs(head) }
    var cur: UnsafeMutablePointer<ifaddrs>? = head
    while let p = cur {
        cur = p.pointee.ifa_next
        guard let addr = p.pointee.ifa_addr, addr.pointee.sa_family == sa_family_t(AF_INET) else { continue }
        let up = (p.pointee.ifa_flags & UInt32(IFF_UP | IFF_RUNNING)) == UInt32(IFF_UP | IFF_RUNNING)
        var ipv4 = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        let ip = buffer.withUnsafeMutableBufferPointer { buffer -> String? in
            guard let text = inet_ntop(AF_INET, &ipv4, buffer.baseAddress, socklen_t(buffer.count)) else { return nil }
            return String(cString: text)
        }
        guard let ip else { continue }
        entries.append(.init(interfaceName: String(cString: p.pointee.ifa_name), ip: ip, isUpAndRunning: up))
    }
    return selectPrimaryIPv4Addresses(from: entries)
}

public final class WiFiMonitor: NSObject, CWEventDelegate, @unchecked Sendable {
    private let client = CWWiFiClient.shared(), lock = NSLock()
    private var monitoring = false
    private var campusVisible = false
    public var onCampusAppeared: (@Sendable () -> Void)?
    public var onPowerChange: (@Sendable () -> Void)?
    public var onChange: (@Sendable () -> Void)?

    public override init() { super.init() }
    public func start() { lock.withLock { monitoring = true }; registerEvents(); onChange?() }
    public func stop() { lock.withLock { monitoring = false }; _ = try? client.stopMonitoringAllEvents() }

    private func registerEvents() {
        client.delegate = self
        for e in [CWEventType.ssidDidChange, .bssidDidChange, .linkDidChange, .powerDidChange, .scanCacheUpdated] { _ = try? client.startMonitoringEvent(with: e) }
    }

    private func scheduleResubscribe() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.lock.withLock({ self.monitoring }) else { return }
            self.registerEvents(); self.onChange?()
        }
    }

    public func networks() -> [WiFiNetwork] {
        let addrs = interfaceUsableIPv4Addresses()
        return (client.interfaces() ?? []).compactMap { i in
            i.interfaceName.map { WiFiNetwork(interfaceName: $0, ssid: i.ssid(), bssid: i.bssid(), usableAddress: addrs[$0]) }
        }
    }

    public func scanCacheUpdatedForWiFiInterface(withName name: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.lock.withLock({ self.monitoring }),
                  let results = self.client.interface(withName: name)?.cachedScanResults() else { return }
            let visible = results.contains { $0.ssid == AppConstants.defaultCampusSSID }
            // React only to an appearance. Our own scans also update this cache.
            let appeared = visible && !self.campusVisible
            self.campusVisible = visible
            if appeared { self.onCampusAppeared?() }
        }
    }

    public func ssidDidChangeForWiFiInterface(withName _: String) { onChange?() }
    public func bssidDidChangeForWiFiInterface(withName _: String) { onChange?() }
    public func linkDidChangeForWiFiInterface(withName _: String) { onChange?() }
    public func powerStateDidChangeForWiFiInterface(withName _: String) { (onPowerChange ?? onChange)?() }
    public func clientConnectionInterrupted() { scheduleResubscribe() }
    public func clientConnectionInvalidated() { scheduleResubscribe() }
}

public struct PathSignature: Equatable, Sendable {
    public let satisfied, usesWiFi, usesEthernet: Bool
    public let interfaces, gateways: [String]
    public init(_ path: NWPath) {
        satisfied = path.status == .satisfied; usesWiFi = path.usesInterfaceType(.wifi)
        usesEthernet = path.usesInterfaceType(.wiredEthernet)
        interfaces = path.availableInterfaces.map(\.name).sorted(); gateways = path.gateways.map(\.debugDescription).sorted()
    }
}

public func maySelectCampus(networks: [WiFiNetwork], permissionAuthorized: Bool, ownedHotspotSSID: String?) -> Bool {
    permissionAuthorized && networks.allSatisfy { $0.ssid.map { $0 == ownedHotspotSSID } ?? ($0.bssid == nil && $0.ip == nil) }
}
public func verifiedHotspotSSID(_ ssid: String?, bssid: String?, networks: [WiFiNetwork]) -> String? {
    guard let ssid, let bssid, networks.contains(where: { $0.ssid == ssid && $0.bssid == bssid }) else { return nil }
    return ssid
}

public enum CampusSearchResult: Equatable, Sendable {
    case connected, absent, associationFailed, failed(String), cancelled

    public var shouldTryHotspot: Bool { self == .absent }
}

@MainActor
public final class WiFiRecovery {
    private var inFlightTask: Task<Void, Never>?
    public var onResult: ((CampusSearchResult) -> Void)?
    public var canRequest: Bool { inFlightTask == nil }

    public init() {}
    public func cancel() { inFlightTask?.cancel() }
    public func waitUntilIdle() async { await inFlightTask?.value }

    public func request(snapshot: EngineSnapshot, ownedHotspotSSID: String?) {
        let current = snapshot.read()
        guard canRequest, maySelectCampus(networks: current.networks, permissionAuthorized: current.permissionAuthorized, ownedHotspotSSID: ownedHotspotSSID) else { return }
        let gen = current.generation
        let stillNeeded: @Sendable () -> Bool = {
            let s = snapshot.read()
            return !Task.isCancelled && s.generation == gen && maySelectCampus(networks: s.networks, permissionAuthorized: s.permissionAuthorized, ownedHotspotSSID: ownedHotspotSSID)
        }
        inFlightTask = Task { @MainActor [weak self] in
            let result = await Self.connect(ownedHotspotSSID: ownedHotspotSSID, stillNeeded: stillNeeded)
            guard let self else { return }
            self.inFlightTask = nil
            guard !Task.isCancelled, result == .connected || stillNeeded() else { return }
            self.onResult?(result)
        }
    }

    nonisolated private static func connect(ownedHotspotSSID: String?, stillNeeded: @escaping @Sendable () -> Bool) async -> CampusSearchResult {
        guard stillNeeded() else { return .cancelled }
        let interfaces = CWWiFiClient().interfaces() ?? []
        guard !interfaces.isEmpty else { return .failed("未找到 Wi-Fi 接口，请检查系统网络设置。") }
        let campusSSID = AppConstants.defaultCampusSSID
        let campusSSIDData = Data(campusSSID.utf8)
        func mayReplace() -> Bool { interfaces.allSatisfy { $0.ssid().map { $0 == ownedHotspotSSID } ?? ($0.bssid() == nil) } }
        var campusVisible = false
        var scanFailed = false
        for iface in interfaces {
            guard stillNeeded(), mayReplace() else { return .cancelled }
            do {
                if !iface.powerOn() {
                    try iface.setPower(true)
                    guard iface.powerOn() else { return .cancelled }
                }
                guard stillNeeded(), mayReplace() else { return .cancelled }
                let matches = try iface.scanForNetworks(withSSID: campusSSIDData)
                    .filter { $0.ssid == campusSSID }
                guard !matches.isEmpty else { continue }
                // A visible SSID still rules out hotspot fallback if we cannot join it.
                campusVisible = true
                let candidates = matches.filter { $0.supportsSecurity(.none) && !$0.ibss }
                    .sorted { $0.rssiValue > $1.rssiValue }
                for net in candidates {
                    guard stillNeeded(), mayReplace() else { return .cancelled }
                    do {
                        try iface.associate(to: net, password: nil)
                        return .connected
                    } catch { continue }
                }
            } catch { scanFailed = true }
        }
        guard stillNeeded() else { return .cancelled }
        if campusVisible { return .associationFailed }
        if scanFailed { return .failed("扫描校园 Wi-Fi 失败；请检查系统 Wi-Fi 设置与定位权限。") }
        return .absent
    }
}
