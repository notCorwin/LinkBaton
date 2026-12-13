import AppKit
import CoreLocation
import Foundation
import HotspotCore
import Network
import LinkBatonCore
import ServiceManagement
import SystemConfiguration

@MainActor
final class AppModel: NSObject, @preconcurrency CLLocationManagerDelegate {
    static let shared = AppModel()

    private(set) var config: AppConfig
    private var state = AppState()
    private var networks: [WiFiNetwork] = []

    private let store = AppStore(), locationManager = CLLocationManager()
    private let wifiMonitor = WiFiMonitor(), wifiRecovery = WiFiRecovery(), wifiControlLock = WiFiControlLock()
    private let hotspot = HotspotController(
        discovery: RemoteHotspotDiscovery(),
        joiner: WiFiJoiner(retryDelay: .zero, powerSettleDelay: .zero)
    )
    private let engineSnapshot = EngineSnapshot()
    private let pathQueue = DispatchQueue(label: "com.nowaywastaken.linkbaton.path")
    private var pathMonitor: NWPathMonitor?, pathMonitorGeneration: UInt64 = 0

    private var ownsWiFiControl = false, networkSleeping = false
    private var ownedHotspotSSID: String?, ownedHotspotBSSID: String?
    private var lastPathSignature: PathSignature?
    private var campusSearchTask: Task<Void, Never>?
    private var addressMonitor: SCDynamicStore?
    private var networkTimeout: Timer?
    private var started = false
    private var wifiRecoveryDetail = ""
    private var authStateContext: AutoLoginEngine.UpdateContext?
    private var configSaveTask: Task<Void, Error>?

    private lazy var engine = AutoLoginEngine(store: store, snapshot: engineSnapshot, onUpdate: { [weak self] state, context in
        DispatchQueue.main.async { [weak self] in
            guard let self, self.started, !self.networkSleeping,
                  context.isCurrent(snapshot: self.engineSnapshot, store: self.store) else { return }
            self.state = state
            self.authStateContext = context
            if selectNetwork(self.networks) != nil { self.updateNetworkTimeout() }
        }
    })

    private var isLocationAuthorized: Bool { locationManager.authorizationStatus == .authorized }
    private var isWiredEthernet: Bool { lastPathSignature?.satisfied == true && lastPathSignature?.usesEthernet == true }
    private var activeHotspotSSID: String? { verifiedHotspotSSID(ownedHotspotSSID, bssid: ownedHotspotBSSID, networks: networks) }
    private var hasCurrentAuthState: Bool { authStateContext?.isCurrent(snapshot: engineSnapshot, store: store) == true }

    override private init() {
        self.config = store.settings
        super.init()
        locationManager.delegate = self
    }

    func start() {
        guard !started else { return }
        started = true
        if let launchIssue = syncLaunchAtLogin(enabled: config.launchAtLogin) { NSLog("%@", launchIssue) }

        hotspot.changed = { [weak self] in
            guard let self else { return }
            switch self.hotspot.phase {
            case .confirming:
                // The address notification may have arrived before the join completed.
                Task { @MainActor [weak self] in self?.requestCheck() }
            case .retrying:
                // HotspotCore publishes this before scheduling its exponential retry.
                // Each new round must first confirm that campus Wi-Fi is still absent.
                self.wifiRecoveryDetail = self.hotspot.status
                self.hotspot.setEnabled(false)
            default: break
            }
        }
        wifiRecovery.onResult = { [weak self] result in
            guard let self, self.started, !self.networkSleeping else { return }
            self.refreshNetworks()
            defer { self.updateNetworkTimeout() }
            if selectNetwork(self.networks) != nil {
                Task { await self.engine.request() }
                return
            }
            guard self.canManageWiFi, self.campusSearchTask == nil else { return }
            if result.shouldTryHotspot {
                self.startHotspotIfAllowed()
            } else if result == .associationFailed {
                self.wifiRecoveryDetail = "已发现校园网，连接失败后将继续尝试"
            } else if case .failed(let message) = result {
                self.wifiRecoveryDetail = message
            }
        }
        wifiMonitor.onChange = { [weak self] in Task { @MainActor [weak self] in self?.requestCheck() } }
        wifiMonitor.onPowerChange = { [weak self] in
            Task { @MainActor [weak self] in self?.requestCheck(.pathChanged) }
        }
        wifiMonitor.onCampusAppeared = { [weak self] in
            Task { @MainActor [weak self] in self?.requestCheck(.campusAppeared) }
        }
        wifiMonitor.start()
        startAddressMonitoring()

        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(self, selector: #selector(networkWillSleep), name: NSWorkspace.willSleepNotification, object: nil)
        nc.addObserver(self, selector: #selector(networkDidWake), name: NSWorkspace.didWakeNotification, object: nil)

        startPathMonitoring()

        if locationManager.authorizationStatus == .notDetermined {
            NSApp.activate(ignoringOtherApps: true)
            locationManager.requestWhenInUseAuthorization()
        }
        if case .failure = store.effectiveConfig() {
            (NSApp.delegate as? AppDelegate)?.openSettingsWindow()
        }
    }

    func stop() async {
        guard started else { return }
        started = false
        networkTimeout?.invalidate()
        if let addressMonitor { SCDynamicStoreSetDispatchQueue(addressMonitor, nil) }
        addressMonitor = nil
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        stopPathMonitoring(); wifiRecovery.cancel(); campusSearchTask?.cancel()
        hotspot.setEnabled(false); wifiMonitor.stop()
        engineSnapshot.update(networks: [], permissionAuthorized: isLocationAuthorized, pathChanged: true)
        await engine.stop()
        if ownsWiFiControl {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                var done = false
                func finish() { guard !done else { return }; done = true; cont.resume() }
                let timeout = Task { @MainActor in guard (try? await Task.sleep(for: .seconds(5))) != nil else { return }; NSLog("等待 Wi-Fi 控制器空闲超时，强制继续退出。"); finish() }
                Task { @MainActor in await hotspot.waitUntilIdle(); await wifiRecovery.waitUntilIdle(); timeout.cancel(); finish() }
            }
            wifiControlLock.release(); ownsWiFiControl = false
        }
        // Let an in-flight Keychain and preferences write finish before the process exits.
        _ = await configSaveTask?.result
    }

    private func startAddressMonitoring() {
        // DHCP may complete without a change to the default route.
        // The C callback inherits MainActor isolation, checked before its body runs.
        guard let monitor = SCDynamicStoreCreate(nil, "LinkBaton" as CFString, { _, _, _ in
            AppModel.shared.requestCheck()
        }, nil) else { return }
        let patterns = ["State:/Network/Interface/[^/]+/IPv4"] as CFArray
        guard SCDynamicStoreSetNotificationKeys(monitor, nil, patterns),
              SCDynamicStoreSetDispatchQueue(monitor, .main) else { return }
        addressMonitor = monitor
    }

    private func startPathMonitoring() {
        let monitor = NWPathMonitor()
        let generation = pathMonitorGeneration
        monitor.pathUpdateHandler = { [weak self] path in
            let signature = PathSignature(path)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.started, !self.networkSleeping, self.pathMonitorGeneration == generation else { return }
                let pathChanged = self.lastPathSignature != signature
                self.lastPathSignature = signature
                self.requestCheck(pathChanged ? .pathChanged : .network)
            }
        }
        pathMonitor = monitor
        monitor.start(queue: pathQueue)
    }

    private func stopPathMonitoring() {
        pathMonitorGeneration &+= 1
        pathMonitor?.cancel()
        pathMonitor = nil
        lastPathSignature = nil
    }

    private var canManageWiFi: Bool {
        started && !networkSleeping && lastPathSignature != nil && !isWiredEthernet && isLocationAuthorized
    }

    private func clearOwnedHotspot() {
        ownedHotspotSSID = nil
        ownedHotspotBSSID = nil
    }

    private enum Trigger { case network, pathChanged, campusAppeared, credentials, timeout }

    private func requestCheck(_ trigger: Trigger = .network) {
        guard started, !networkSleeping, lastPathSignature != nil else { return }
        let previous = engineSnapshot.read().generation
        refreshNetworks(pathChanged: trigger == .pathChanged)
        let changed = engineSnapshot.read().generation != previous
        guard changed || trigger != .network else { return }

        if trigger == .campusAppeared && !changed && selectNetwork(networks) != nil { return }
        networkTimeout?.invalidate()
        recoverWiFiIfNeeded(campusAppeared: trigger == .campusAppeared)
        if changed || trigger == .credentials || trigger == .timeout {
            Task {
                if trigger == .credentials { await engine.checkNow() }
                else { await engine.request() }
            }
        }
        if selectNetwork(networks) == nil { updateNetworkTimeout() }
    }

    // A silent portal expiry or a missing scan event must not stop automatic recovery.
    // No timeout gates an event or runs on an unrelated Wi-Fi network.
    private func updateNetworkTimeout() {
        networkTimeout?.invalidate()
        if selectNetwork(networks) != nil {
            guard hasCurrentAuthState, !state.checking, state.phase != .configError else { return }
        } else {
            guard canManageWiFi, campusSearchTask == nil, wifiRecovery.canRequest,
                  hotspot.enabled || maySelectCampus(networks: networks, permissionAuthorized: true, ownedHotspotSSID: activeHotspotSSID)
            else { return }
        }
        let timer = Timer(timeInterval: 15, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.requestCheck(.timeout) }
        }
        networkTimeout = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func acquireWiFiControlIfNeeded() -> Bool {
        if ownsWiFiControl { return true }
        do {
            guard try wifiControlLock.tryAcquire() else {
                wifiRecoveryDetail = "其他应用正在控制 Wi‑Fi；请暂停 Sequoia Hotspot 后重试。"; return false
            }
            ownsWiFiControl = true; wifiRecoveryDetail = ""; return true
        } catch {
            wifiRecoveryDetail = "无法获取 Wi‑Fi 控制权；请检查应用权限后重试。"; return false
        }
    }

    private func startHotspotIfAllowed() {
        guard canManageWiFi, ownsWiFiControl, activeHotspotSSID == nil,
              maySelectCampus(networks: networks, permissionAuthorized: isLocationAuthorized, ownedHotspotSSID: nil) else { return }
        if !hotspot.enabled { hotspot.setEnabled(true) }
        hotspot.networkAvailable(false)
    }

    private func recoverWiFiIfNeeded(campusAppeared: Bool) {
        guard canManageWiFi, selectNetwork(networks) == nil else {
            wifiRecovery.cancel()
            if hotspot.enabled { hotspot.setEnabled(false) }
            return
        }
        if hotspot.busy {
            let linked = networks.filter { $0.ssid != nil || $0.bssid != nil || $0.ip != nil }
            if linked.isEmpty {
                if !campusAppeared { return }
            } else if linked.allSatisfy({ $0.ssid != nil && $0.ssid == hotspot.requestedSSID }) {
                // Confirm ownership before replacing an already associated hotspot.
                return
            }
        }
        guard maySelectCampus(networks: networks, permissionAuthorized: true, ownedHotspotSSID: activeHotspotSSID) else {
            wifiRecovery.cancel()
            if hotspot.enabled { hotspot.setEnabled(false) }
            if networks.contains(where: { $0.ssid != nil }) { clearOwnedHotspot() }
            return
        }
        guard campusSearchTask == nil, acquireWiFiControlIfNeeded() else { return }
        wifiRecoveryDetail = ""
        if hotspot.enabled { hotspot.setEnabled(false) }
        campusSearchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.hotspot.waitUntilIdle()
            // A changed path invalidates an ongoing scan. Use the latest snapshot once it exits.
            await self.wifiRecovery.waitUntilIdle()
            self.campusSearchTask = nil
            let verified = self.activeHotspotSSID
            guard !Task.isCancelled, self.canManageWiFi,
                  maySelectCampus(networks: self.networks, permissionAuthorized: self.isLocationAuthorized, ownedHotspotSSID: verified) else { return }
            self.wifiRecovery.request(snapshot: self.engineSnapshot, ownedHotspotSSID: verified)
        }
    }

    @objc private func networkWillSleep() {
        guard started, !networkSleeping else { return }
        networkSleeping = true
        networkTimeout?.invalidate()
        wifiRecovery.cancel()
        hotspot.suspend()
        hotspot.setEnabled(false)
        stopPathMonitoring()
        engineSnapshot.update(networks: [], permissionAuthorized: isLocationAuthorized, pathChanged: true)
        Task { await engine.request() }
    }

    @objc private func networkDidWake() {
        guard started, networkSleeping else { return }
        networkSleeping = false
        startPathMonitoring()
    }

    func saveConfig(_ newConfig: AppConfig) async -> Result<String, AppError> {
        guard started else { return .failure(AppError(message: "应用正在退出，请重新打开后保存。")) }
        guard configSaveTask == nil else { return .failure(AppError(message: "设置正在保存，请稍后重试。")) }
        let store = self.store
        let task = Task.detached(priority: .userInitiated) { try store.saveConfig(newConfig) }
        configSaveTask = task
        defer { configSaveTask = nil }
        do {
            try await task.value
        } catch AppStore.StoreError.invalidConfig(let message) {
            return .failure(AppError(message: message))
        } catch is SecretStoreError {
            return .failure(AppError(message: "无法保存校园网密码。请解锁系统钥匙串并允许本应用访问后重试。"))
        } catch {
            return .failure(AppError(message: "无法保存设置，请重新打开应用后重试。"))
        }

        let credentialsChanged = newConfig.username != config.username || newConfig.password != config.password
        config = newConfig
        guard started else { return .success("设置已保存。") }
        if credentialsChanged { requestCheck(.credentials) }
        if let launchIssue = syncLaunchAtLogin(enabled: newConfig.launchAtLogin) {
            return .failure(AppError(message: "设置已保存。\(launchIssue)"))
        }
        return .success(credentialsChanged ? "设置已保存，将重新确认校园网认证。" : "设置已保存。")
    }

    var status: String {
        if networkSleeping { return "系统休眠中" }
        guard isLocationAuthorized else { return "请在系统设置中允许定位，以识别校园网" }
        guard lastPathSignature != nil else { return "正在读取网络状态…" }
        if selectNetwork(networks) != nil {
            guard hasCurrentAuthState else { return "正在检查校园网…" }
            switch state.phase {
            case .online: return "校园网已登录"
            case .retry: return "校园网认证暂未成功，将自动重试"
            default: return state.detail
            }
        }
        if isWiredEthernet { return "正在使用有线网络" }
        if let name = activeHotspotSSID { return "个人热点 · \(name)" }
        if hotspot.enabled { return hotspot.status }
        if let name = networks.compactMap(\.ssid).first { return "Wi-Fi · \(name)" }
        return wifiRecoveryDetail.isEmpty ? "正在等待校园网…" : wifiRecoveryDetail
    }

    private func refreshNetworks(pathChanged: Bool = false) {
        let refreshed = wifiMonitor.networks()
        if let pending = hotspot.requestedSSID, hotspot.enabled,
           let connected = refreshed.first(where: { $0.ssid == pending && $0.ip != nil && $0.bssid != nil }),
           lastPathSignature?.satisfied == true, lastPathSignature?.usesWiFi == true {
            ownedHotspotSSID = pending; ownedHotspotBSSID = connected.bssid
            hotspot.networkAvailable(true)
        }
        networks = refreshed
        if selectNetwork(networks) != nil {
            clearOwnedHotspot()
            if hotspot.enabled { hotspot.setEnabled(false) }
        }
        engineSnapshot.update(networks: networks, permissionAuthorized: isLocationAuthorized, pathChanged: pathChanged)
    }

    private func syncLaunchAtLogin(enabled: Bool) -> String? {
        let service = SMAppService.mainApp
        let status = service.status
        let settingsHint = "“系统设置 → 通用 → 登录项与扩展”"
        let updateIssue = "macOS 登录项未能更新，请在\(settingsHint)中检查本应用。"
        do {
            if enabled {
                if status == .enabled { return nil }
                if status != .requiresApproval { try service.register() }
                switch service.status {
                case .enabled: return nil
                case .requiresApproval: return "请在\(settingsHint)中允许本应用自动启动。"
                default: return updateIssue
                }
            }
            if status == .enabled || status == .requiresApproval { try service.unregister() }
        } catch {
            return updateIssue
        }
        return nil
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        requestCheck()
    }
}
