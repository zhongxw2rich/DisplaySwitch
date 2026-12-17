import Foundation
import CoreGraphics

/// Low-level dynamic bridge to macOS CoreGraphics / SkyLight / CoreDisplay private symbols.
/// Uses `dlsym` so no private framework linking headers are required, and uses `.forSession`
/// so display changes revert safely on logout/reboot if anything ever goes wrong.
final class PrivateDisplayBridge {
    static let shared = PrivateDisplayBridge()

    private typealias ConfigureDisplayEnabledFn = @convention(c) (
        CGDisplayConfigRef?,
        CGDirectDisplayID,
        Bool
    ) -> CGError

    private typealias GetDisplayListFn = @convention(c) (
        UInt32,
        UnsafeMutablePointer<CGDirectDisplayID>?,
        UnsafeMutablePointer<UInt32>?
    ) -> CGError

    private typealias CreateInfoDictionaryFn = @convention(c) (
        CGDirectDisplayID
    ) -> Unmanaged<CFDictionary>?

    private var cgHandle: UnsafeMutableRawPointer?
    private var slHandle: UnsafeMutableRawPointer?
    private var cdHandle: UnsafeMutableRawPointer?

    private var configureEnabledFn: ConfigureDisplayEnabledFn?
    private var getDisplayListFn: GetDisplayListFn?
    private var createInfoDictFn: CreateInfoDictionaryFn?

    private init() {
        cgHandle = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY)
        slHandle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
        cdHandle = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY)

        if let sym = resolveSymbol(["CGSConfigureDisplayEnabled", "SLSConfigureDisplayEnabled"]) {
            configureEnabledFn = unsafeBitCast(sym, to: ConfigureDisplayEnabledFn.self)
        }
        if let sym = resolveSymbol(["CGSGetDisplayList", "SLSGetDisplayList"]) {
            getDisplayListFn = unsafeBitCast(sym, to: GetDisplayListFn.self)
        }
        if let cd = cdHandle, let sym = dlsym(cd, "CoreDisplay_DisplayCreateInfoDictionary") {
            createInfoDictFn = unsafeBitCast(sym, to: CreateInfoDictionaryFn.self)
        } else if let sym = resolveSymbol(["CoreDisplay_DisplayCreateInfoDictionary"]) {
            createInfoDictFn = unsafeBitCast(sym, to: CreateInfoDictionaryFn.self)
        }
    }

    private func resolveSymbol(_ names: [String]) -> UnsafeMutableRawPointer? {
        for name in names {
            if let cg = cgHandle, let sym = dlsym(cg, name) {
                return sym
            }
            if let sl = slHandle, let sym = dlsym(sl, name) {
                return sym
            }
        }
        return nil
    }

    var isAvailable: Bool {
        configureEnabledFn != nil
    }

    /// Returns all display slots known to WindowServer, including soft-disabled displays.
    func getAllWindowServerDisplayIDs() -> [CGDirectDisplayID] {
        if let getList = getDisplayListFn {
            var count: UInt32 = 0
            let err1 = getList(0, nil, &count)
            if err1 == .success, count > 0 {
                let capacity = max(count + 4, 16)
                var ids = [CGDirectDisplayID](repeating: 0, count: Int(capacity))
                var actualCount: UInt32 = 0
                let err2 = getList(capacity, &ids, &actualCount)
                if err2 == .success {
                    return Array(ids.prefix(Int(actualCount))).filter { $0 != 0 }
                }
            }
        }
        return getOnlineDisplayIDs()
    }

    /// Returns currently online (connected & enabled) display IDs.
    func getOnlineDisplayIDs() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else {
            return []
        }
        let capacity = max(count + 4, 16)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(capacity))
        var actualCount: UInt32 = 0
        guard CGGetOnlineDisplayList(capacity, &ids, &actualCount) == .success else {
            return []
        }
        return Array(ids.prefix(Int(actualCount))).filter { $0 != 0 }
    }

    /// Returns currently active (rendering desktop) display IDs.
    func getActiveDisplayIDs() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else {
            return []
        }
        let capacity = max(count + 4, 16)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(capacity))
        var actualCount: UInt32 = 0
        guard CGGetActiveDisplayList(capacity, &ids, &actualCount) == .success else {
            return []
        }
        return Array(ids.prefix(Int(actualCount))).filter { $0 != 0 }
    }

    /// Queries CoreDisplay dictionary for localized display name, pixel dimensions, and UUID.
    func getDisplayInfoDictionary(_ displayID: CGDirectDisplayID) -> [String: Any]? {
        guard let fn = createInfoDictFn,
              let unmanaged = fn(displayID) else {
            return nil
        }
        return unmanaged.takeRetainedValue() as? [String: Any]
    }

    /// Enables or disables a specific display for the current login session (`.forSession`).
    @discardableResult
    func setDisplayEnabled(_ displayID: CGDirectDisplayID, enabled: Bool) -> Result<Void, DisplayBridgeError> {
        guard let configureFn = configureEnabledFn else {
            return .failure(.privateSymbolUnavailable)
        }

        var configRef: CGDisplayConfigRef?
        let beginErr = CGBeginDisplayConfiguration(&configRef)
        guard beginErr == .success, let config = configRef else {
            return .failure(.beginConfigurationFailed(beginErr))
        }

        let cfgErr = configureFn(config, displayID, enabled)
        guard cfgErr == .success else {
            CGCancelDisplayConfiguration(config)
            return .failure(.configureFailed(cfgErr))
        }

        // Use .forSession so macOS automatically resets on logout/reboot as a hardware fail-safe.
        let completeErr = CGCompleteDisplayConfiguration(config, .forSession)
        guard completeErr == .success else {
            return .failure(.completeConfigurationFailed(completeErr))
        }

        return .success(())
    }

    /// Emergency recovery: attempts to enable all known display IDs and slots 1...12 in a single or per-slot transaction.
    @discardableResult
    func forceEnableDisplayIDs(_ candidateIDs: [CGDirectDisplayID]) -> Int {
        guard let configureFn = configureEnabledFn else { return 0 }
        var enabledCount = 0

        for id in candidateIDs where id != 0 {
            if CGDisplayIsOnline(id) != 0 && CGDisplayIsActive(id) != 0 {
                continue
            }
            var configRef: CGDisplayConfigRef?
            guard CGBeginDisplayConfiguration(&configRef) == .success, let config = configRef else {
                continue
            }
            if configureFn(config, id, true) == .success {
                if CGCompleteDisplayConfiguration(config, .forSession) == .success {
                    enabledCount += 1
                }
            } else {
                CGCancelDisplayConfiguration(config)
            }
        }
        return enabledCount
    }
}

enum DisplayBridgeError: LocalizedError {
    case privateSymbolUnavailable
    case lastActiveDisplayProtected
    case displayNotFound
    case beginConfigurationFailed(CGError)
    case configureFailed(CGError)
    case completeConfigurationFailed(CGError)

    var errorDescription: String? {
        switch self {
        case .privateSymbolUnavailable:
            return "当前 macOS 版本未找到 CGSConfigureDisplayEnabled 屏幕控制接口。"
        case .lastActiveDisplayProtected:
            return "安全保护：不能关闭最后一块正在显示的屏幕，否则会导致所有屏幕黑屏。"
        case .displayNotFound:
            return "未找到目标显示器，可能已物理断开连接。"
        case .beginConfigurationFailed(let err):
            return "无法开启屏幕配置事务 (CGError: \(err.rawValue))。"
        case .configureFailed(let err):
            return "切换屏幕状态失败，该屏幕可能已物理拔出或正处于盒盖休眠状态 (CGError: \(err.rawValue))。"
        case .completeConfigurationFailed(let err):
            return "提交屏幕配置失败 (CGError: \(err.rawValue))。"
        }
    }
}
