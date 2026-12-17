import Foundation
import AppKit
import CoreGraphics
import IOKit
import Combine

struct DisplayItem: Identifiable, Equatable {
    let id: CGDirectDisplayID
    let hardwareKey: String
    let name: String
    let isBuiltin: Bool
    let isOnline: Bool
    let isActive: Bool
    let isMainDesktop: Bool
    let isDesignatedPrimary: Bool
    let pixelWidth: Int
    let pixelHeight: Int
    let vendorID: UInt32
    let modelID: UInt32
    let serialNumber: UInt32

    var resolutionText: String? {
        guard pixelWidth > 0 && pixelHeight > 0 else { return nil }
        return "\(pixelWidth)×\(pixelHeight)"
    }

    var displayTypePrefix: String {
        isBuiltin ? "内置屏幕" : "外接屏幕"
    }

    var titleText: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return "\(displayTypePrefix) #\(id)"
        }
        return trimmed
    }
}

private struct CachedDisplayMetadata: Codable {
    let id: UInt32
    let hardwareKey: String
    let name: String
    let isBuiltin: Bool
    let pixelWidth: Int
    let pixelHeight: Int
    let vendorID: UInt32
    let modelID: UInt32
    let serialNumber: UInt32
}

/// Global C callback trampoline for `CGDisplayRegisterReconfigurationCallback`.
private let displayReconfigurationCallback: CGDisplayReconfigurationCallBack = { displayID, flags, _ in
    // Never trigger a new display transaction while WindowServer is mid-transaction (.beginConfigurationFlag).
    guard !flags.contains(.beginConfigurationFlag) else { return }

    let removed = flags.contains(.removeFlag)
    let added = flags.contains(.addFlag)
    let disabled = flags.contains(.disabledFlag)
    let enabled = flags.contains(.enabledFlag)

    DispatchQueue.main.async {
        DisplayManager.shared.handleSystemDisplayEvent(
            displayID: displayID,
            removed: removed,
            added: added,
            disabled: disabled,
            enabled: enabled
        )
    }
}

@MainActor
final class DisplayManager: ObservableObject {
    static let shared = DisplayManager()

    static let displaysDidUpdateNotification = Notification.Name("DisplaySwitch.displaysDidUpdate")
    static let statusMessageNotification = Notification.Name("DisplaySwitch.statusMessage")

    private let bridge = PrivateDisplayBridge.shared
    private let defaults = UserDefaults.standard

    private enum PrefKey {
        static let autoOpenPrimaryOnSecondaryDisconnect = "autoOpenPrimaryOnSecondaryDisconnect"
        static let autoClosePrimaryOnSecondaryConnect = "autoClosePrimaryOnSecondaryConnect"
        static let restoreAllOnQuit = "restoreAllOnQuit"
        static let designatedPrimaryHardwareKey = "designatedPrimaryHardwareKey"
        static let softDisabledMetadata = "softDisabledMetadata"
    }

    var autoOpenPrimaryOnSecondaryDisconnect: Bool {
        get {
            if defaults.object(forKey: PrefKey.autoOpenPrimaryOnSecondaryDisconnect) == nil {
                return true // Enabled by default per user requirement
            }
            return defaults.bool(forKey: PrefKey.autoOpenPrimaryOnSecondaryDisconnect)
        }
        set {
            defaults.set(newValue, forKey: PrefKey.autoOpenPrimaryOnSecondaryDisconnect)
            objectWillChange.send()
            notifyUpdate()
        }
    }

    var autoClosePrimaryOnSecondaryConnect: Bool {
        get { defaults.bool(forKey: PrefKey.autoClosePrimaryOnSecondaryConnect) }
        set {
            defaults.set(newValue, forKey: PrefKey.autoClosePrimaryOnSecondaryConnect)
            objectWillChange.send()
            notifyUpdate()
        }
    }

    var restoreAllOnQuit: Bool {
        get {
            if defaults.object(forKey: PrefKey.restoreAllOnQuit) == nil {
                return true
            }
            return defaults.bool(forKey: PrefKey.restoreAllOnQuit)
        }
        set {
            defaults.set(newValue, forKey: PrefKey.restoreAllOnQuit)
            objectWillChange.send()
            notifyUpdate()
        }
    }

    /// Empty string or nil means automatic (Built-in screen if present, else main screen).
    var designatedPrimaryHardwareKey: String? {
        get { defaults.string(forKey: PrefKey.designatedPrimaryHardwareKey) }
        set {
            defaults.set(newValue, forKey: PrefKey.designatedPrimaryHardwareKey)
            refreshDisplays()
        }
    }

    @Published private(set) var displays: [DisplayItem] = []
    @Published private(set) var lastActionStatus: String = "就绪"

    private var cachedMetadataByID: [CGDirectDisplayID: CachedDisplayMetadata] = [:]
    private var softDisabledIDs: Set<CGDirectDisplayID> = []
    private var appInitiatedDisablingIDs: Set<CGDirectDisplayID> = []
    private var appInitiatedEnablingIDs: Set<CGDirectDisplayID> = []
    private var previouslyOnlineIDs: Set<CGDirectDisplayID> = []

    private var monitoringStarted = false
    private var watchdogTimer: Timer?
    private var pendingRuleWorkItem: DispatchWorkItem?

    private init() {
        loadPersistedSoftDisabledMetadata()
        refreshDisplays()
        previouslyOnlineIDs = Set(bridge.getOnlineDisplayIDs())
    }

    // MARK: - Monitoring Lifecycle

    func startMonitoring() {
        guard !monitoringStarted else { return }
        monitoringStarted = true

        refreshDisplays()
        previouslyOnlineIDs = Set(bridge.getOnlineDisplayIDs())

        CGDisplayRegisterReconfigurationCallback(displayReconfigurationCallback, nil)

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.scheduleTopologyEvaluation(delay: 0.15, reason: "ScreenParametersChanged")
            }
        }

        let wsCenter = NSWorkspace.shared.notificationCenter
        wsCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.scheduleTopologyEvaluation(delay: 0.6, reason: "SystemDidWake")
            }
        }
        wsCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.scheduleTopologyEvaluation(delay: 0.5, reason: "ScreensDidWake")
            }
        }

        // Lightweight 1.5s watchdog ensures we never miss a sudden cable disconnect or zero-display state.
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.watchdogTick()
            }
        }
    }

    func handleApplicationWillTerminate() {
        if restoreAllOnQuit {
            let offlineTargets = displays.filter { !$0.isOnline }.map(\.id)
            if !offlineTargets.isEmpty {
                _ = bridge.forceEnableDisplayIDs(offlineTargets)
            }
        }
    }

    // MARK: - Discovery & Metadata

    @discardableResult
    func refreshDisplays() -> [DisplayItem] {
        let onlineSet = Set(bridge.getOnlineDisplayIDs())
        let activeSet = Set(bridge.getActiveDisplayIDs())
        let cgsIDs = bridge.getAllWindowServerDisplayIDs()

        // Map NSScreen localized names for currently active screens
        var nsScreenNames: [CGDirectDisplayID: String] = [:]
        var nsScreenSizes: [CGDirectDisplayID: (Int, Int)] = [:]
        for screen in NSScreen.screens {
            if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                let id = CGDirectDisplayID(num.uint32Value)
                nsScreenNames[id] = screen.localizedName
                let desc = screen.deviceDescription
                if let sizeVal = desc[.size] as? NSValue {
                    let sz = sizeVal.sizeValue
                    let scale = screen.backingScaleFactor
                    nsScreenSizes[id] = (Int(sz.width * scale), Int(sz.height * scale))
                }
            }
        }

        var candidateIDs = Set(cgsIDs)
        candidateIDs.formUnion(onlineSet)
        candidateIDs.formUnion(softDisabledIDs)

        struct RawEntry {
            let id: CGDirectDisplayID
            let hardwareKey: String
            let name: String
            let isBuiltin: Bool
            let isOnline: Bool
            let isActive: Bool
            let isMainDesktop: Bool
            let pixelWidth: Int
            let pixelHeight: Int
            let vendorID: UInt32
            let modelID: UInt32
            let serialNumber: UInt32
        }

        var rawEntries: [RawEntry] = []

        for id in candidateIDs.sorted() {
            let isOnline = onlineSet.contains(id) || (CGDisplayIsOnline(id) != 0)
            let isActive = activeSet.contains(id) || (CGDisplayIsActive(id) != 0)
            if isOnline {
                softDisabledIDs.remove(id)
            }

            let dict = bridge.getDisplayInfoDictionary(id)
            let rawBuiltin = (CGDisplayIsBuiltin(id) != 0)
            let rawVendor = CGDisplayVendorNumber(id)
            let rawModel = CGDisplayModelNumber(id)
            let rawSerial = CGDisplaySerialNumber(id)

            let dictVendor = (dict?["DisplayVendorID"] as? NSNumber)?.uint32Value ?? 0
            let dictModel = (dict?["DisplayProductID"] as? NSNumber)?.uint32Value ?? 0
            let dictSerial = (dict?["DisplaySerialNumber"] as? NSNumber)?.uint32Value ?? 0
            let dictWidth = (dict?["kCGDisplayPixelWidth"] as? NSNumber)?.intValue ?? 0
            let dictHeight = (dict?["kCGDisplayPixelHeight"] as? NSNumber)?.intValue ?? 0
            let dictUUID = dict?["kCGDisplayUUID"] as? String

            let cached = cachedMetadataByID[id]

            let isBuiltin = rawBuiltin || (cached?.isBuiltin ?? false)
            let vendor = rawVendor != 0 ? rawVendor : (dictVendor != 0 ? dictVendor : (cached?.vendorID ?? 0))
            let model = rawModel != 0 ? rawModel : (dictModel != 0 ? dictModel : (cached?.modelID ?? 0))
            let serial = rawSerial != 0 ? rawSerial : (dictSerial != 0 ? dictSerial : (cached?.serialNumber ?? 0))

            // Filter out empty WindowServer virtual framebuffer slots (like unused ID=3 with vendor=0, model=0, w=0)
            let hasHardwareIdentity = isBuiltin || isOnline || vendor != 0 || model != 0 || dictWidth > 0 || softDisabledIDs.contains(id)
            guard hasHardwareIdentity else { continue }

            var resolvedName = nsScreenNames[id] ?? ""
            if resolvedName.isEmpty,
               let namesDict = dict?["DisplayProductName"] as? [String: String] {
                resolvedName =
                    namesDict["zh_CN"] ??
                    namesDict["zh-Hans"] ??
                    namesDict["en_US"] ??
                    namesDict.values.first ??
                    ""
            }
            if resolvedName.isEmpty, let cachedName = cached?.name, !cachedName.isEmpty {
                resolvedName = cachedName
            }
            if resolvedName.isEmpty {
                resolvedName = isBuiltin ? "内置显示器" : "外接显示器 (\(id))"
            }

            let pixelWidth: Int
            let pixelHeight: Int
            if dictWidth > 0 && dictHeight > 0 {
                pixelWidth = dictWidth
                pixelHeight = dictHeight
            } else if let nsSize = nsScreenSizes[id], nsSize.0 > 0 {
                pixelWidth = nsSize.0
                pixelHeight = nsSize.1
            } else if isActive && CGDisplayPixelsWide(id) > 0 {
                pixelWidth = CGDisplayPixelsWide(id)
                pixelHeight = CGDisplayPixelsHigh(id)
            } else {
                pixelWidth = cached?.pixelWidth ?? 0
                pixelHeight = cached?.pixelHeight ?? 0
            }

            let hwKey: String
            if isBuiltin {
                hwKey = "builtin"
            } else if let uuid = dictUUID,
                      !uuid.isEmpty,
                      uuid != "00000000-0000-0000-0000-000000000000" {
                hwKey = "uuid:\(uuid)"
            } else if vendor != 0 || model != 0 || serial != 0 {
                hwKey = "vms:\(vendor)-\(model)-\(serial)"
            } else if let cachedKey = cached?.hardwareKey {
                hwKey = cachedKey
            } else {
                hwKey = "id:\(id)"
            }

            let metadata = CachedDisplayMetadata(
                id: id,
                hardwareKey: hwKey,
                name: resolvedName,
                isBuiltin: isBuiltin,
                pixelWidth: pixelWidth,
                pixelHeight: pixelHeight,
                vendorID: vendor,
                modelID: model,
                serialNumber: serial
            )
            cachedMetadataByID[id] = metadata

            rawEntries.append(
                RawEntry(
                    id: id,
                    hardwareKey: hwKey,
                    name: resolvedName,
                    isBuiltin: isBuiltin,
                    isOnline: isOnline,
                    isActive: isActive,
                    isMainDesktop: isOnline && (CGDisplayIsMain(id) != 0),
                    pixelWidth: pixelWidth,
                    pixelHeight: pixelHeight,
                    vendorID: vendor,
                    modelID: model,
                    serialNumber: serial
                )
            )
        }

        savePersistedSoftDisabledMetadata()

        // Resolve which display is designated as Primary ("主屏")
        let preferredKey = designatedPrimaryHardwareKey
        let resolvedPrimaryID: CGDirectDisplayID? = {
            if let key = preferredKey, !key.isEmpty,
               let match = rawEntries.first(where: { $0.hardwareKey == key }) {
                return match.id
            }
            if let builtin = rawEntries.first(where: { $0.isBuiltin }) {
                return builtin.id
            }
            if let mainDesktop = rawEntries.first(where: { $0.isMainDesktop }) {
                return mainDesktop.id
            }
            return rawEntries.first?.id
        }()

        // Sort: Designated Primary first, then Built-in, then Online displays, then by ID
        let sortedEntries = rawEntries.sorted { a, b in
            let aPrimary = (a.id == resolvedPrimaryID)
            let bPrimary = (b.id == resolvedPrimaryID)
            if aPrimary != bPrimary { return aPrimary }
            if a.isBuiltin != b.isBuiltin { return a.isBuiltin }
            if a.isOnline != b.isOnline { return a.isOnline }
            return a.id < b.id
        }

        displays = sortedEntries.map { entry in
            DisplayItem(
                id: entry.id,
                hardwareKey: entry.hardwareKey,
                name: entry.name,
                isBuiltin: entry.isBuiltin,
                isOnline: entry.isOnline,
                isActive: entry.isActive,
                isMainDesktop: entry.isMainDesktop,
                isDesignatedPrimary: entry.id == resolvedPrimaryID,
                pixelWidth: entry.pixelWidth,
                pixelHeight: entry.pixelHeight,
                vendorID: entry.vendorID,
                modelID: entry.modelID,
                serialNumber: entry.serialNumber
            )
        }

        notifyUpdate()
        return displays
    }

    var primaryDisplay: DisplayItem? {
        displays.first(where: \.isDesignatedPrimary)
    }

    var secondaryDisplays: [DisplayItem] {
        displays.filter { !$0.isDesignatedPrimary }
    }

    /// Reads MacBook lid clamshell state if available via IOKit (`true` = lid closed, `false` = lid open, `nil` = desktop Mac / unavailable).
    func isClamshellClosed() -> Bool? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let cfProp = IORegistryEntryCreateCFProperty(
            service,
            "AppleClamshellState" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() else {
            return nil
        }
        return cfProp as? Bool
    }

    // MARK: - User Actions (Enable / Disable / Toggle / Presets)

    @discardableResult
    func setDisplay(_ displayID: CGDirectDisplayID, enabled: Bool, userInitiated: Bool = true) -> Result<Void, DisplayBridgeError> {
        refreshDisplays()

        if !enabled {
            // Safety check: NEVER allow turning off the last remaining active/online screen!
            let otherActiveScreens = displays.filter { $0.id != displayID && $0.isOnline && $0.isActive }
            if otherActiveScreens.isEmpty {
                setStatus("已拦截：不能关闭最后一块亮着的屏幕")
                return .failure(.lastActiveDisplayProtected)
            }

            if userInitiated {
                appInitiatedDisablingIDs.insert(displayID)
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                    self?.appInitiatedDisablingIDs.remove(displayID)
                }
            }

            let res = bridge.setDisplayEnabled(displayID, enabled: false)
            switch res {
            case .success:
                softDisabledIDs.insert(displayID)
                savePersistedSoftDisabledMetadata()
                let title = displays.first(where: { $0.id == displayID })?.titleText ?? "屏幕 #\(displayID)"
                setStatus("已关闭：\(title)")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    guard let self else { return }
                    self.previouslyOnlineIDs = Set(self.bridge.getOnlineDisplayIDs())
                    self.refreshDisplays()
                }
                return .success(())
            case .failure(let err):
                appInitiatedDisablingIDs.remove(displayID)
                setStatus(err.localizedDescription)
                return .failure(err)
            }
        } else {
            if userInitiated {
                appInitiatedEnablingIDs.insert(displayID)
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                    self?.appInitiatedEnablingIDs.remove(displayID)
                }
            }

            let res = bridge.setDisplayEnabled(displayID, enabled: true)
            switch res {
            case .success:
                softDisabledIDs.remove(displayID)
                savePersistedSoftDisabledMetadata()
                let title = displays.first(where: { $0.id == displayID })?.titleText ?? "屏幕 #\(displayID)"
                setStatus("已开启：\(title)")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    guard let self else { return }
                    self.previouslyOnlineIDs = Set(self.bridge.getOnlineDisplayIDs())
                    self.refreshDisplays()
                }
                return .success(())
            case .failure(let err):
                appInitiatedEnablingIDs.remove(displayID)
                // If an external display was unplugged while soft-disabled, clean up stale soft-disabled entry
                if let item = displays.first(where: { $0.id == displayID }), !item.isBuiltin {
                    softDisabledIDs.remove(displayID)
                    cachedMetadataByID.removeValue(forKey: displayID)
                    savePersistedSoftDisabledMetadata()
                    refreshDisplays()
                }
                setStatus(err.localizedDescription)
                return .failure(err)
            }
        }
    }

    @discardableResult
    func toggleDisplay(_ displayID: CGDirectDisplayID) -> Result<Void, DisplayBridgeError> {
        refreshDisplays()
        guard let item = displays.first(where: { $0.id == displayID }) else {
            // Try enabling unknown ID directly as recovery
            return setDisplay(displayID, enabled: true)
        }
        return setDisplay(displayID, enabled: !item.isOnline)
    }

    /// Scene helper: Enable secondary screen(s) and turn off primary screen.
    @discardableResult
    func useSecondaryOnly() -> Result<Void, DisplayBridgeError> {
        refreshDisplays()
        guard let primary = primaryDisplay else {
            return .failure(.displayNotFound)
        }
        let secondaries = secondaryDisplays
        guard !secondaries.isEmpty else {
            return .failure(.lastActiveDisplayProtected)
        }

        // First wake any offline secondary displays
        for sec in secondaries where !sec.isOnline {
            _ = setDisplay(sec.id, enabled: true)
        }

        refreshDisplays()
        let activeSecondaries = secondaryDisplays.filter { $0.isOnline && $0.isActive }
        guard !activeSecondaries.isEmpty else {
            return .failure(.lastActiveDisplayProtected)
        }

        if primary.isOnline {
            return setDisplay(primary.id, enabled: false)
        }
        return .success(())
    }

    /// Scene helper: Enable primary screen and turn off all secondary screens.
    @discardableResult
    func usePrimaryOnly() -> Result<Void, DisplayBridgeError> {
        refreshDisplays()
        guard let primary = primaryDisplay else {
            return .failure(.displayNotFound)
        }

        if !primary.isOnline {
            let wakeRes = setDisplay(primary.id, enabled: true)
            if case .failure(let err) = wakeRes {
                return .failure(err)
            }
        }

        refreshDisplays()
        guard let refreshedPrimary = primaryDisplay, refreshedPrimary.isOnline else {
            return .failure(.lastActiveDisplayProtected)
        }

        for sec in secondaryDisplays where sec.isOnline {
            _ = setDisplay(sec.id, enabled: false)
        }
        return .success(())
    }

    /// Emergency / One-click recovery: Enables all known displays + WindowServer slots 1...12.
    @discardableResult
    func enableAllDisplays() -> Int {
        var candidates: [CGDirectDisplayID] = []
        candidates.append(contentsOf: displays.map(\.id))
        candidates.append(contentsOf: bridge.getAllWindowServerDisplayIDs())
        candidates.append(contentsOf: softDisabledIDs)
        for slot: UInt32 in 1...12 {
            candidates.append(slot)
        }

        var unique: [CGDirectDisplayID] = []
        var seen = Set<CGDirectDisplayID>()
        for id in candidates where id != 0 && !seen.contains(id) {
            seen.insert(id)
            unique.append(id)
        }

        let count = bridge.forceEnableDisplayIDs(unique)
        softDisabledIDs.removeAll()
        savePersistedSoftDisabledMetadata()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self else { return }
            self.previouslyOnlineIDs = Set(self.bridge.getOnlineDisplayIDs())
            self.refreshDisplays()
        }

        setStatus("已执行恢复所有屏幕")
        return count
    }

    // MARK: - Automatic Reconnection & Anti-Blackout Watchdog

    fileprivate func handleSystemDisplayEvent(
        displayID: CGDirectDisplayID,
        removed: Bool,
        added: Bool,
        disabled: Bool,
        enabled: Bool
    ) {
        let reason = "CGCallback(id=\(displayID),rm=\(removed),add=\(added),dis=\(disabled),en=\(enabled))"
        scheduleTopologyEvaluation(delay: 0.15, reason: reason)
    }

    private func watchdogTick() {
        let currentOnline = Set(bridge.getOnlineDisplayIDs())
        if currentOnline != previouslyOnlineIDs || currentOnline.isEmpty {
            evaluateTopologyAndApplyRules(reason: "Watchdog")
        }
    }

    private func scheduleTopologyEvaluation(delay: TimeInterval, reason: String) {
        pendingRuleWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                self?.evaluateTopologyAndApplyRules(reason: reason)
            }
        }
        pendingRuleWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func evaluateTopologyAndApplyRules(reason: String) {
        let currentOnline = Set(bridge.getOnlineDisplayIDs())
        let previousOnline = previouslyOnlineIDs
        previouslyOnlineIDs = currentOnline

        refreshDisplays()

        // 1. Emergency Anti-Blackout Guard: If 0 displays are currently online, immediately wake primary + all!
        if currentOnline.isEmpty {
            wakePrimaryWithRetries(reason: "检测到无活动屏幕，自动唤醒主屏", fallbackEnableAll: true)
            return
        }

        guard let primary = primaryDisplay else { return }

        // Identify secondary displays that physically disconnected (were online, now offline, NOT disabled by user in app)
        let droppedIDs = previousOnline.subtracting(currentOnline)
        let unexpectedSecondaryDrops = droppedIDs.filter { droppedID in
            droppedID != primary.id && !appInitiatedDisablingIDs.contains(droppedID)
        }

        // Also check: are ALL secondary displays currently offline while primary is STILL offline?
        let anySecondaryOnline = displays.contains { !$0.isDesignatedPrimary && $0.isOnline }

        // 2. Core User Requirement: 副屏断开连接时自动打开主屏
        if autoOpenPrimaryOnSecondaryDisconnect {
            if (!unexpectedSecondaryDrops.isEmpty || !anySecondaryOnline) && !primary.isOnline {
                // Clean up stale metadata for physically unplugged external screens
                for droppedID in unexpectedSecondaryDrops {
                    softDisabledIDs.remove(droppedID)
                }
                savePersistedSoftDisabledMetadata()
                wakePrimaryWithRetries(reason: "检测到副屏断开连接，已自动打开主屏", fallbackEnableAll: !anySecondaryOnline)
                return
            }
        }

        // 3. Optional Rule: 副屏连接时自动关闭主屏
        if autoClosePrimaryOnSecondaryConnect {
            let addedIDs = currentOnline.subtracting(previousOnline)
            let newlyConnectedSecondaries = addedIDs.filter { addedID in
                addedID != primary.id && !appInitiatedEnablingIDs.contains(addedID)
            }
            if !newlyConnectedSecondaries.isEmpty && primary.isOnline {
                // Wait 1.0s for newly connected external monitor to stabilize before disabling primary
                let targetPrimaryID = primary.id
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                    guard let self else { return }
                    self.refreshDisplays()
                    let activeSecondaries = self.displays.filter { !$0.isDesignatedPrimary && $0.isOnline && $0.isActive }
                    if !activeSecondaries.isEmpty,
                       let currentPrimary = self.primaryDisplay,
                       currentPrimary.id == targetPrimaryID,
                       currentPrimary.isOnline {
                        _ = self.setDisplay(targetPrimaryID, enabled: false, userInitiated: true)
                        self.setStatus("检测到副屏连接，已自动关闭主屏")
                    }
                }
            }
        }
    }

    private func wakePrimaryWithRetries(reason: String, fallbackEnableAll: Bool) {
        let retryDelays: [TimeInterval] = [0.0, 0.35, 1.0, 2.0]
        for (attempt, delay) in retryDelays.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                self.refreshDisplays()

                if let primary = self.primaryDisplay {
                    if primary.isOnline && primary.isActive {
                        return
                    }
                    _ = self.bridge.setDisplayEnabled(primary.id, enabled: true)
                    self.softDisabledIDs.remove(primary.id)
                    self.savePersistedSoftDisabledMetadata()
                    self.setStatus(reason)
                }

                // On retry attempts, if STILL 0 screens are online, force-enable every display slot
                if fallbackEnableAll && attempt >= 1 && self.bridge.getOnlineDisplayIDs().isEmpty {
                    _ = self.enableAllDisplays()
                } else {
                    self.previouslyOnlineIDs = Set(self.bridge.getOnlineDisplayIDs())
                    self.refreshDisplays()
                }
            }
        }
    }

    // MARK: - Persistence & Notifications

    private func loadPersistedSoftDisabledMetadata() {
        guard let data = defaults.data(forKey: PrefKey.softDisabledMetadata),
              let items = try? JSONDecoder().decode([CachedDisplayMetadata].self, from: data) else {
            return
        }
        for item in items {
            cachedMetadataByID[item.id] = item
            softDisabledIDs.insert(item.id)
        }
    }

    private func savePersistedSoftDisabledMetadata() {
        let items = softDisabledIDs.compactMap { cachedMetadataByID[$0] }
        if let data = try? JSONEncoder().encode(items) {
            defaults.set(data, forKey: PrefKey.softDisabledMetadata)
        }
    }

    private func setStatus(_ message: String) {
        lastActionStatus = message
        NotificationCenter.default.post(
            name: Self.statusMessageNotification,
            object: self,
            userInfo: ["message": message]
        )
    }

    private func notifyUpdate() {
        NotificationCenter.default.post(name: Self.displaysDidUpdateNotification, object: self)
    }
}
