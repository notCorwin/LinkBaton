import AppKit
import CoreLocation
import Foundation
import HotspotCore
import LinkBatonCore
import Network
import ServiceManagement
import SystemConfiguration

@MainActor
final class AppModel: NSObject, @preconcurrency CLLocationManagerDelegate {
    static let shared = AppModel()

    private enum Lifecycle {
        case stopped, sleeping, running(PathSignature?)
        var isActive: Bool { if case .stopped = self { false } else { true } }
        var isRunning: Bool { if case .running = self { true } else { false } }
        var path: PathSignature? { if case .running(let path) = self { path } else { nil } }
    }

    private enum Trigger { case network, pathChanged, campusAppeared, credentials, timeout }

    private let store = AppStore()
    private let locationManager = CLLocationManager()
    private let wifiMonitor = WiFiMonitor()
    private let wifiRecovery = WiFiRecovery()
    private let wifiControlLock = WiFiControlLock()
    private let hotspot = HotspotController(
        discovery: RemoteHotspotDiscovery(),
        joiner: WiFiJoiner(retryDelay: .zero, powerSettleDelay: .zero)
    )
    private let engineSnapshot = EngineSnapshot()
    private let pathQueue = DispatchQueue(label: "com.nowaywastaken.linkbaton.path")

    private var lifecycle: Lifecycle = .stopped
    private var networks: [WiFiNetwork] = []
    private var authUpdate: (state: AuthState, context: AutoLoginEngine.UpdateContext)?
    private var ownedHotspot: HotspotIdentity?
    private var ownsWiFiControl = false
    private var wifiRecoveryDetail = ""
    private var pathMonitor: NWPathMonitor?
    private var addressMonitor: SCDynamicStore?
    private var campusSearchTask: Task<Void, Never>?
    private var networkTimeout: Task<Void, Never>?
    private var configSaveTask: Task<Void, Error>?

    private lazy var engine = AutoLoginEngine(store: store, snapshot: engineSnapshot, onUpdate: { [weak self] state, context in
        DispatchQueue.main.async { [weak self] in
            guard let self, self.lifecycle.isRunning,
                  context.isCurrent(snapshot: self.engineSnapshot, store: self.store) else { return }
            self.authUpdate = (state, context)
            if self.onCampus { self.updateNetworkTimeout() }
        }
    })

    var config: AppConfig { store.settings }
    var isSavingConfig: Bool { configSaveTask != nil }

    private var isLocationAuthorized: Bool { locationManager.authorizationStatus == .authorized }
    private var isWiredEthernet: Bool { lifecycle.path?.satisfied == true && lifecycle.path?.usesEthernet == true }
    private var onCampus: Bool { networks.campusNetwork != nil }
    private var canManageWiFi: Bool { lifecycle.path != nil && !isWiredEthernet && isLocationAuthorized }
    private var activeHotspotSSID: String? { networks.verifiedHotspot(ownedHotspot) }
    private var mayReplaceWithCampus: Bool { networks.canSwitchToCampus(permissionAuthorized: isLocationAuthorized, ownedHotspotSSID: activeHotspotSSID) }
    private var currentAuthState: AuthState? {
        authUpdate.flatMap { $0.context.isCurrent(snapshot: engineSnapshot, store: store) ? $0.state : nil }
    }

    override private init() {
        super.init()
        locationManager.delegate = self
    }

    func start() {
        guard case .stopped = lifecycle else { return }
        lifecycle = .running(nil)
        if let launchIssue = syncLaunchAtLogin(enabled: config.launchAtLogin) { NSLog("%@", launchIssue) }

        hotspot.changed = { [weak self] in
            guard let self else { return }
            switch self.hotspot.phase {
            case .confirming:
                // The address notification may have arrived before the join completed.
                self.scheduleCheck()
            case .retrying:
                // HotspotCore publishes this before scheduling its exponential retry.
                // Each new round must first confirm that campus Wi-Fi is still absent.
                self.wifiRecoveryDetail = self.hotspot.status
                self.hotspot.setEnabled(false)
            default: break
            }
        }
        wifiRecovery.onResult = { [weak self] result in
            guard let self, self.lifecycle.isRunning else { return }
            self.refreshNetworks()
            defer { self.updateNetworkTimeout() }
            if self.onCampus {
                Task { await self.engine.request() }
                return
            }
            guard self.canManageWiFi, self.campusSearchTask == nil else { return }
            switch result {
            case .absent:
                if self.ownsWiFiControl, self.activeHotspotSSID == nil, self.mayReplaceWithCampus {
                    if !self.hotspot.enabled { self.hotspot.setEnabled(true) }
                    self.hotspot.networkAvailable(false)
                }
            case .associationFailed:
                self.wifiRecoveryDetail = "已发现校园网，连接失败后将继续尝试"
            case .failed(let message):
                self.wifiRecoveryDetail = message
            case .connected, .cancelled:
                break
            }
        }
        wifiMonitor.onChange = { [weak self] in self?.scheduleCheck() }
        wifiMonitor.onPowerChange = { [weak self] in self?.scheduleCheck(.pathChanged) }
        wifiMonitor.onCampusAppeared = { [weak self] in self?.scheduleCheck(.campusAppeared) }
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
        guard lifecycle.isActive else { return }
        lifecycle = .stopped
        pauseNetworking()
        if let addressMonitor { SCDynamicStoreSetDispatchQueue(addressMonitor, nil) }
        addressMonitor = nil
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        hotspot.setEnabled(false)
        wifiMonitor.stop()
        await engine.stop()
        if ownsWiFiControl {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                var done = false
                func finish() { guard !done else { return }; done = true; cont.resume() }
                let timeout = Task { @MainActor in guard (try? await Task.sleep(for: .seconds(5))) != nil else { return }; NSLog("等待 Wi-Fi 控制器空闲超时，强制继续退出。"); finish() }
                Task { @MainActor in await hotspot.waitUntilIdle(); await wifiRecovery.waitUntilIdle(); timeout.cancel(); finish() }
            }
            wifiControlLock.release()
            ownsWiFiControl = false
        }
        // Let an in-flight Keychain and preferences write finish before the process exits.
        _ = await configSaveTask?.result
    }

    private nonisolated func scheduleCheck(_ trigger: Trigger = .network) {
        Task { @MainActor [weak self] in self?.requestCheck(trigger) }
    }

    private func pauseNetworking() {
        networkTimeout?.cancel()
        networkTimeout = nil
        campusSearchTask?.cancel()
        campusSearchTask = nil
        wifiRecovery.cancel()
        pathMonitor?.cancel()
        pathMonitor = nil
        engineSnapshot.update(networks: [], permissionAuthorized: isLocationAuthorized, pathChanged: true)
    }

    private func disableHotspot() { if hotspot.enabled { hotspot.setEnabled(false) } }
    private func stopRecovery() { wifiRecovery.cancel(); disableHotspot() }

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
        let token = ObjectIdentifier(monitor)
        monitor.pathUpdateHandler = { [weak self] path in
            let signature = PathSignature(path)
            DispatchQueue.main.async { [weak self] in
                guard let self, case .running(let previous) = self.lifecycle,
                      self.pathMonitor.map(ObjectIdentifier.init) == token else { return }
                self.lifecycle = .running(signature)
                self.requestCheck(previous != signature ? .pathChanged : .network)
            }
        }
        pathMonitor = monitor
        monitor.start(queue: pathQueue)
    }

    private func requestCheck(_ trigger: Trigger = .network) {
        guard lifecycle.path != nil else { return }
        let previous = engineSnapshot.read().generation
        refreshNetworks(pathChanged: trigger == .pathChanged)
        let changed = engineSnapshot.read().generation != previous
        guard changed || trigger != .network else { return }

        if trigger == .campusAppeared && !changed && onCampus { return }
        networkTimeout?.cancel()
        networkTimeout = nil
        recoverWiFiIfNeeded(campusAppeared: trigger == .campusAppeared)
        if changed || trigger == .credentials || trigger == .timeout {
            Task { trigger == .credentials ? await engine.checkNow() : await engine.request() }
        }
        if !onCampus { updateNetworkTimeout() }
    }

    // A silent portal expiry or a missing scan event must not stop automatic recovery.
    // No timeout gates an event or runs on an unrelated Wi-Fi network.
    private func updateNetworkTimeout() {
        networkTimeout?.cancel()
        let shouldArm = if onCampus {
            currentAuthState?.allowsTimeout == true
        } else {
            canManageWiFi && campusSearchTask == nil && wifiRecovery.canRequest && (hotspot.enabled || mayReplaceWithCampus)
        }
        guard shouldArm else {
            networkTimeout = nil
            return
        }
        networkTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(15))
            guard !Task.isCancelled else { return }
            self?.requestCheck(.timeout)
        }
    }

    private func acquireWiFiControlIfNeeded() -> Bool {
        if ownsWiFiControl { return true }
        do {
            guard try wifiControlLock.tryAcquire() else {
                wifiRecoveryDetail = "其他应用正在控制 Wi‑Fi；请暂停 Sequoia Hotspot 后重试。"
                return false
            }
            ownsWiFiControl = true
            wifiRecoveryDetail = ""
            return true
        } catch {
            wifiRecoveryDetail = "无法获取 Wi‑Fi 控制权；请检查应用权限后重试。"
            return false
        }
    }

    private func recoverWiFiIfNeeded(campusAppeared: Bool) {
        guard canManageWiFi, !onCampus else {
            stopRecovery()
            return
        }
        if hotspot.busy, networks.isAwaitingHotspot(requestedSSID: hotspot.requestedSSID, campusAppeared: campusAppeared) {
            return
        }
        guard mayReplaceWithCampus else {
            stopRecovery()
            if networks.firstSSID != nil { ownedHotspot = nil }
            return
        }
        guard campusSearchTask == nil, acquireWiFiControlIfNeeded() else { return }
        wifiRecoveryDetail = ""
        disableHotspot()
        campusSearchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.hotspot.waitUntilIdle()
            // A changed path invalidates an ongoing scan. Use the latest snapshot once it exits.
            await self.wifiRecovery.waitUntilIdle()
            self.campusSearchTask = nil
            guard !Task.isCancelled, self.canManageWiFi, self.mayReplaceWithCampus else { return }
            self.wifiRecovery.request(snapshot: self.engineSnapshot, ownedHotspotSSID: self.activeHotspotSSID)
        }
    }

    @objc private func networkWillSleep() {
        guard lifecycle.isRunning else { return }
        lifecycle = .sleeping
        pauseNetworking()
        hotspot.suspend()
        hotspot.setEnabled(false)
        Task { await engine.request() }
    }

    @objc private func networkDidWake() {
        guard case .sleeping = lifecycle else { return }
        lifecycle = .running(nil)
        startPathMonitoring()
    }

    func saveConfig(_ newConfig: AppConfig) async -> Result<String, AppError> {
        guard lifecycle.isActive else { return .failure(AppError(message: "应用正在退出，请重新打开后保存。")) }
        guard configSaveTask == nil else { return .failure(AppError(message: "设置正在保存，请稍后重试。")) }
        let previous = store.settings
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

        let credentialsChanged = newConfig.username != previous.username || newConfig.password != previous.password
        guard lifecycle.isActive else { return .success("设置已保存。") }
        if credentialsChanged { requestCheck(.credentials) }
        if let launchIssue = syncLaunchAtLogin(enabled: newConfig.launchAtLogin) {
            return .failure(AppError(message: "设置已保存。\(launchIssue)"))
        }
        return .success(credentialsChanged ? "设置已保存，将重新确认校园网认证。" : "设置已保存。")
    }

    var status: String {
        if case .sleeping = lifecycle { return "系统休眠中" }
        guard isLocationAuthorized else { return "请在系统设置中允许定位，以识别校园网" }
        guard lifecycle.path != nil else { return "正在读取网络状态…" }
        if onCampus { return currentAuthState?.statusText ?? "正在检查校园网…" }
        if isWiredEthernet { return "正在使用有线网络" }
        if let name = activeHotspotSSID { return "个人热点 · \(name)" }
        if hotspot.enabled { return hotspot.status }
        if let name = networks.firstSSID { return "Wi-Fi · \(name)" }
        return wifiRecoveryDetail.isEmpty ? "正在等待校园网…" : wifiRecoveryDetail
    }

    private func refreshNetworks(pathChanged: Bool = false) {
        networks = wifiMonitor.networks()
        if let pending = hotspot.requestedSSID, hotspot.enabled,
           let bssid = networks.first(where: { $0.ssid == pending && $0.ip != nil && $0.bssid != nil })?.bssid,
           lifecycle.path?.satisfied == true, lifecycle.path?.usesWiFi == true {
            ownedHotspot = HotspotIdentity(ssid: pending, bssid: bssid)
            hotspot.networkAvailable(true)
        }
        if onCampus {
            ownedHotspot = nil
            disableHotspot()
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
                return switch service.status {
                case .enabled: nil
                case .requiresApproval: "请在\(settingsHint)中允许本应用自动启动。"
                default: updateIssue
                }
            }
            if status == .enabled || status == .requiresApproval { try service.unregister() }
            return nil
        } catch {
            return updateIssue
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) { requestCheck() }
}
