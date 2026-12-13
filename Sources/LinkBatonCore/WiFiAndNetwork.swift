import CoreWLAN
import Darwin
import Foundation
import Network
import Synchronization

struct UsableIPv4Address: Equatable, Sendable {
  let rawValue: String

  init?(_ rawValue: String) {
    let parts = rawValue.split(separator: ".", omittingEmptySubsequences: false)
    let octets = parts.compactMap { UInt8($0) }
    guard parts.count == 4, octets.count == 4 else { return nil }
    let first = octets[0]
    let second = octets[1]
    guard first != 0, first < 224, first != 127,
      !(first == 169 && second == 254),
      !(first == 198 && (second == 18 || second == 19))
    else { return nil }
    self.rawValue = rawValue
  }
}

public struct HotspotIdentity: Equatable, Sendable {
  let ssid: String
  let bssid: String
}

public struct WiFiNetwork: Equatable, Sendable {
  let interfaceName: String
  let ssid: String?
  let bssid: String?
  let address: UsableIPv4Address?

  var isLinked: Bool { ssid != nil || bssid != nil || address != nil }
  var isCampus: Bool { ssid == AppConstants.defaultCampusSSID }

  func canBeReplacedByCampus(ownedHotspotSSID: String?) -> Bool {
    ssid.map { $0 == ownedHotspotSSID } ?? (bssid == nil && address == nil)
  }
}

extension WiFiNetwork {
  init(interfaceName: String, ssid: String?, bssid: String?, ip: String?) {
    self.init(
      interfaceName: interfaceName, ssid: ssid, bssid: bssid,
      address: ip.flatMap(UsableIPv4Address.init))
  }
}

extension Collection where Element == WiFiNetwork {
  public var campusNetwork: WiFiNetwork? { first(where: \.isCampus) }
  public var firstSSID: String? { compactMap(\.ssid).first }

  public func confirmedHotspot(requestedSSID: String) -> HotspotIdentity? {
    first(where: { $0.ssid == requestedSSID && $0.address != nil && $0.bssid != nil })?
      .bssid.map { HotspotIdentity(ssid: requestedSSID, bssid: $0) }
  }

  public func verifiedHotspot(_ owned: HotspotIdentity?) -> String? {
    guard let owned, contains(where: { $0.ssid == owned.ssid && $0.bssid == owned.bssid }) else {
      return nil
    }
    return owned.ssid
  }

  public func canSwitchToCampus(permissionAuthorized: Bool, ownedHotspotSSID: String?) -> Bool {
    permissionAuthorized
      && allSatisfy { $0.canBeReplacedByCampus(ownedHotspotSSID: ownedHotspotSSID) }
  }

  public func isAwaitingHotspot(requestedSSID: String?, campusAppeared: Bool) -> Bool {
    let linked = filter(\.isLinked)
    if linked.isEmpty { return !campusAppeared }
    // Confirm ownership before replacing an already associated hotspot.
    return requestedSSID.map { ssid in linked.allSatisfy { $0.ssid == ssid } } ?? false
  }
}

struct InterfaceIPv4Entry: Equatable, Sendable {
  let interfaceName: String
  let ip: String
  let isUpAndRunning: Bool
}

func selectPrimaryIPv4Addresses(from entries: [InterfaceIPv4Entry]) -> [String: UsableIPv4Address] {
  Dictionary(
    entries.compactMap { entry in
      entry.isUpAndRunning
        ? UsableIPv4Address(entry.ip).map { (entry.interfaceName, $0) }
        : nil
    },
    uniquingKeysWith: { first, _ in first }
  )
}

private func interfaceUsableIPv4Addresses() -> [String: UsableIPv4Address] {
  var first: UnsafeMutablePointer<ifaddrs>?
  guard getifaddrs(&first) == 0, let head = first else { return [:] }
  defer { freeifaddrs(head) }
  let upMask = UInt32(IFF_UP | IFF_RUNNING)
  let entries: [InterfaceIPv4Entry] = sequence(first: head, next: \.pointee.ifa_next).compactMap {
    p in
    guard let addr = p.pointee.ifa_addr, addr.pointee.sa_family == sa_family_t(AF_INET) else {
      return nil
    }
    var ipv4 = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
    var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
    guard inet_ntop(AF_INET, &ipv4, &buffer, socklen_t(buffer.count)) != nil else { return nil }
    return InterfaceIPv4Entry(
      interfaceName: String(cString: p.pointee.ifa_name),
      ip: String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self),
      isUpAndRunning: (p.pointee.ifa_flags & upMask) == upMask
    )
  }
  return selectPrimaryIPv4Addresses(from: entries)
}

public final class WiFiMonitor: NSObject, CWEventDelegate, @unchecked Sendable {
  private let client = CWWiFiClient.shared()
  private let monitoring = Mutex(false)
  private var campusVisible = false
  public var onCampusAppeared: (@Sendable () -> Void)?
  public var onPowerChange: (@Sendable () -> Void)?
  public var onChange: (@Sendable () -> Void)?

  public override init() { super.init() }
  public func start() {
    monitoring.withLock { $0 = true }
    registerEvents()
    onChange?()
  }
  public func stop() {
    monitoring.withLock { $0 = false }
    _ = try? client.stopMonitoringAllEvents()
  }

  private func registerEvents() {
    client.delegate = self
    for event in [
      CWEventType.ssidDidChange, .bssidDidChange, .linkDidChange, .powerDidChange,
      .scanCacheUpdated,
    ] {
      _ = try? client.startMonitoringEvent(with: event)
    }
  }

  private func scheduleResubscribe() {
    DispatchQueue.main.async { [weak self] in
      guard let self, self.monitoring.withLock({ $0 }) else { return }
      self.registerEvents()
      self.onChange?()
    }
  }

  public func networks() -> [WiFiNetwork] {
    let addrs = interfaceUsableIPv4Addresses()
    return (client.interfaces() ?? []).compactMap { iface in
      iface.interfaceName.map {
        WiFiNetwork(interfaceName: $0, ssid: iface.ssid(), bssid: iface.bssid(), address: addrs[$0])
      }
    }
  }

  public func scanCacheUpdatedForWiFiInterface(withName name: String) {
    DispatchQueue.main.async { [weak self] in
      guard let self, self.monitoring.withLock({ $0 }),
        let results = self.client.interface(withName: name)?.cachedScanResults()
      else { return }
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
  public func powerStateDidChangeForWiFiInterface(withName _: String) {
    (onPowerChange ?? onChange)?()
  }
  public func clientConnectionInterrupted() { scheduleResubscribe() }
  public func clientConnectionInvalidated() { scheduleResubscribe() }
}

public struct PathSignature: Equatable, Sendable {
  private let satisfied: Bool
  private let usesWiFi: Bool
  private let usesEthernet: Bool
  private let interfaces: [String]
  private let gateways: [String]

  public var isWiredEthernet: Bool { satisfied && usesEthernet }
  public var isWiFiOnline: Bool { satisfied && usesWiFi }

  public init(_ path: NWPath) {
    satisfied = path.status == .satisfied
    usesWiFi = path.usesInterfaceType(.wifi)
    usesEthernet = path.usesInterfaceType(.wiredEthernet)
    interfaces = path.availableInterfaces.map(\.name).sorted()
    gateways = path.gateways.map(\.debugDescription).sorted()
  }
}

public enum CampusSearchResult: Equatable, Sendable {
  case connected, absent
  case failed(String)

  public static func searchAndJoin(
    snapshot: EngineSnapshot, expectedGeneration: UInt64, ownedHotspotSSID: String?
  ) async -> Self? {
    func stillNeeded() -> Bool {
      let s = snapshot.read()
      return !Task.isCancelled && s.generation == expectedGeneration
        && s.networks.canSwitchToCampus(
          permissionAuthorized: s.permissionAuthorized, ownedHotspotSSID: ownedHotspotSSID)
    }
    guard stillNeeded() else { return nil }
    let interfaces = CWWiFiClient().interfaces() ?? []
    guard !interfaces.isEmpty else { return .failed("未找到 Wi-Fi 接口，请检查系统网络设置。") }
    let campusSSID = AppConstants.defaultCampusSSID
    let campusSSIDData = Data(campusSSID.utf8)
    func canProceed() -> Bool {
      stillNeeded()
        && interfaces.allSatisfy { $0.ssid().map { $0 == ownedHotspotSSID } ?? ($0.bssid() == nil) }
    }
    var campusVisible = false
    var scanFailed = false
    for iface in interfaces {
      guard canProceed() else { return nil }
      do {
        if !iface.powerOn() {
          try iface.setPower(true)
          guard iface.powerOn() else { return nil }
        }
        guard canProceed() else { return nil }
        let matches = try iface.scanForNetworks(withSSID: campusSSIDData).filter {
          $0.ssid == campusSSID
        }
        guard !matches.isEmpty else { continue }
        // A visible SSID still rules out hotspot fallback if we cannot join it.
        campusVisible = true
        for net in matches.filter({ $0.supportsSecurity(.none) && !$0.ibss }).sorted(by: {
          $0.rssiValue > $1.rssiValue
        }) {
          guard canProceed() else { return nil }
          if (try? iface.associate(to: net, password: nil)) != nil { return .connected }
        }
      } catch { scanFailed = true }
    }
    guard stillNeeded() else { return nil }
    if campusVisible { return .failed("已发现校园网，连接失败后将继续尝试") }
    if scanFailed { return .failed("扫描校园 Wi-Fi 失败；请检查系统 Wi-Fi 设置与定位权限。") }
    return .absent
  }
}
