import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ windowID: UnsafeMutablePointer<CGWindowID>) -> AXError

/// Represents either a specific window of a running app (when multi-window / AX accessible)
/// or the running app as a whole (when single-window or before AX exposes off-screen Space windows).
struct AssignableTargetItem: Identifiable, Equatable {
    /// Stable string ID used for SwiftUI identity and drag-and-drop payload:
    /// - `"app:<pid>"` for single-window apps (stable across Space switches & fullscreen exits)
    /// - `"win:<pid>:<cgWindowID>"` for a specific window when an app has multiple windows / instances
    /// - `"winidx:<pid>:<index>"` for a specific AX window without CGWindowID
    let id: String
    let pid: pid_t
    let windowID: CGWindowID?
    let bundleIdentifier: String
    let appName: String
    let windowTitle: String?
    let isMultiWindowInstance: Bool
    let icon: NSImage

    var primaryTitle: String {
        if let title = windowTitle, !title.isEmpty, isMultiWindowInstance {
            return title
        }
        return appName
    }

    var subtitle: String? {
        if isMultiWindowInstance {
            return appName
        }
        if let title = windowTitle, !title.isEmpty, title != appName {
            return title
        }
        return nil
    }

    var displayLabel: String {
        if let title = windowTitle, !title.isEmpty, isMultiWindowInstance {
            return "\(appName) · \(title)"
        }
        return appName
    }

    static func == (lhs: AssignableTargetItem, rhs: AssignableTargetItem) -> Bool {
        lhs.id == rhs.id &&
        lhs.pid == rhs.pid &&
        lhs.windowID == rhs.windowID &&
        lhs.appName == rhs.appName &&
        lhs.windowTitle == rhs.windowTitle &&
        lhs.isMultiWindowInstance == rhs.isMultiWindowInstance
    }
}

struct ParsedTargetID {
    let pid: pid_t
    let windowID: CGWindowID?
    let windowIndex: Int?
}

struct LayoutApplyResult {
    let succeededCount: Int
    let failedMessages: [String]
}

private enum WindowApplyOutcome {
    case succeeded
    case failed(String)
}

@MainActor
final class WindowLayoutManager: ObservableObject {
    static let shared = WindowLayoutManager()

    @Published private(set) var targetItems: [AssignableTargetItem] = []
    @Published private(set) var isAccessibilityTrusted: Bool = AXIsProcessTrusted()

    /// Tracks real-time app activation order (higher sequence number = more recently used).
    private var activationOrderByPID: [pid_t: Int] = [:]
    private var activationSequence: Int = 0

    /// Cached live `AXUIElement` references keyed by `AssignableTargetItem.id`.
    private var axWindowByTargetID: [String: AXUIElement] = [:]

    /// Suppresses `didActivateApplicationNotification`-driven target refreshes while applying layouts.
    private var isApplyingLayout: Bool = false

    private init() {
        startTrackingAppActivation()
        refreshTargets()
        refreshAccessibilityStatus()
    }

    private func startTrackingAppActivation() {
        let myPID = ProcessInfo.processInfo.processIdentifier
        if let frontApp = NSWorkspace.shared.frontmostApplication,
           frontApp.activationPolicy == .regular,
           frontApp.processIdentifier != myPID {
            recordActivation(pid: frontApp.processIdentifier)
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.activationPolicy == .regular else {
                return
            }
            let pid = app.processIdentifier
            Task { @MainActor in
                guard let self, pid != myPID else { return }
                self.recordActivation(pid: pid)
                if !self.isApplyingLayout {
                    self.refreshTargets()
                }
            }
        }
    }

    private func recordActivation(pid: pid_t) {
        activationSequence += 1
        activationOrderByPID[pid] = activationSequence
    }

    static func parseTargetID(_ targetID: String) -> ParsedTargetID? {
        let parts = targetID.split(separator: ":").map(String.init)
        guard parts.count >= 2 else { return nil }

        switch parts[0] {
        case "app":
            guard let pid = pid_t(parts[1]) else { return nil }
            return ParsedTargetID(pid: pid, windowID: nil, windowIndex: nil)
        case "win":
            guard parts.count >= 3, let pid = pid_t(parts[1]) else { return nil }
            let wid = CGWindowID(parts[2])
            return ParsedTargetID(pid: pid, windowID: wid, windowIndex: nil)
        case "winidx":
            guard parts.count >= 3, let pid = pid_t(parts[1]) else { return nil }
            let idx = Int(parts[2])
            return ParsedTargetID(pid: pid, windowID: nil, windowIndex: idx)
        default:
            if let pid = pid_t(targetID) {
                return ParsedTargetID(pid: pid, windowID: nil, windowIndex: nil)
            }
            return nil
        }
    }

    func refreshAccessibilityStatus() {
        let trusted = AXIsProcessTrusted()
        if trusted != isAccessibilityTrusted {
            isAccessibilityTrusted = trusted
            if !isApplyingLayout {
                refreshTargets()
            }
        } else {
            isAccessibilityTrusted = trusted
        }
    }

    func requestAccessibilityPermission() {
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [promptKey: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        refreshAccessibilityStatus()

        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Reads front-to-back window Z-order from WindowServer for both individual windows (`CGWindowID`) and owner PIDs.
    private func currentWindowZOrder() -> (byWindowID: [CGWindowID: Int], byPID: [pid_t: Int]) {
        guard let windowList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return ([:], [:])
        }

        var rankByWindowID: [CGWindowID: Int] = [:]
        var rankByPID: [pid_t: Int] = [:]
        var rank = 0

        for info in windowList {
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            guard layer == 0 else { continue }

            if let winNum = info[kCGWindowNumber as String] as? NSNumber {
                let winID = CGWindowID(winNum.uint32Value)
                if rankByWindowID[winID] == nil {
                    rankByWindowID[winID] = rank
                }
            }
            if let pidNum = info[kCGWindowOwnerPID as String] as? NSNumber {
                let pid = pid_t(pidNum.int32Value)
                if rankByPID[pid] == nil {
                    rankByPID[pid] = rank
                }
            }
            rank += 1
        }
        return (rankByWindowID, rankByPID)
    }

    func refreshTargets() {
        isAccessibilityTrusted = AXIsProcessTrusted()

        let myPID = ProcessInfo.processInfo.processIdentifier
        let apps = NSWorkspace.shared.runningApplications.filter { app in
            guard app.activationPolicy == .regular else { return false }
            guard !app.isTerminated else { return false }
            guard app.processIdentifier != myPID else { return false }
            return true
        }

        let zOrder = currentWindowZOrder()

        // Prune terminated PIDs from activation history
        let alivePIDs = Set(apps.map(\.processIdentifier))
        activationOrderByPID = activationOrderByPID.filter { alivePIDs.contains($0.key) }

        // Detect duplicate app names (e.g. multiple separate Chrome process instances)
        var nameCounts: [String: Int] = [:]
        for app in apps {
            let name = app.localizedName ?? app.bundleIdentifier ?? "App"
            nameCounts[name, default: 0] += 1
        }

        var newAXCache: [String: AXUIElement] = [:]
        var items: [AssignableTargetItem] = []

        for app in apps {
            let pid = app.processIdentifier
            let appName = app.localizedName ?? app.bundleIdentifier ?? "App (\(pid))"
            let bundleID = app.bundleIdentifier ?? "pid:\(pid)"
            let icon = app.icon ?? NSImage(systemSymbolName: "app.fill", accessibilityDescription: appName) ?? NSImage()
            let hasDuplicateProcess = (nameCounts[appName] ?? 0) > 1

            let standardWindows: [AXUIElement] = isAccessibilityTrusted ? fetchStandardWindows(for: pid) : []

            if standardWindows.count > 1 || (hasDuplicateProcess && !standardWindows.isEmpty) {
                for (index, axWin) in standardWindows.enumerated() {
                    let cgWinID = cgWindowID(for: axWin)
                    let targetID: String
                    if let wid = cgWinID {
                        targetID = "win:\(pid):\(wid)"
                    } else {
                        targetID = "winidx:\(pid):\(index)"
                    }

                    let rawTitle = windowTitle(for: axWin)
                    let displayTitle: String
                    if let t = rawTitle, !t.isEmpty {
                        displayTitle = hasDuplicateProcess ? "\(t) (PID \(pid))" : t
                    } else {
                        displayTitle = hasDuplicateProcess ? "窗口 \(index + 1) (PID \(pid))" : "窗口 \(index + 1)"
                    }

                    newAXCache[targetID] = axWin
                    items.append(
                        AssignableTargetItem(
                            id: targetID,
                            pid: pid,
                            windowID: cgWinID,
                            bundleIdentifier: bundleID,
                            appName: appName,
                            windowTitle: displayTitle,
                            isMultiWindowInstance: true,
                            icon: icon
                        )
                    )
                }
            } else {
                // Single-window apps always use stable "app:<pid>" so their ID never mutates across Space switches or fullscreen transitions.
                let firstWin = standardWindows.first
                let cgWinID = firstWin.flatMap { cgWindowID(for: $0) }
                let rawTitle = firstWin.flatMap { windowTitle(for: $0) }
                let targetID = "app:\(pid)"
                if let win = firstWin {
                    newAXCache[targetID] = win
                }

                let subtitleTitle: String?
                if hasDuplicateProcess {
                    if let t = rawTitle, !t.isEmpty {
                        subtitleTitle = "\(t) (PID \(pid))"
                    } else {
                        subtitleTitle = "进程实例 (PID \(pid))"
                    }
                } else {
                    subtitleTitle = rawTitle
                }

                items.append(
                    AssignableTargetItem(
                        id: targetID,
                        pid: pid,
                        windowID: cgWinID,
                        bundleIdentifier: bundleID,
                        appName: appName,
                        windowTitle: subtitleTitle,
                        isMultiWindowInstance: hasDuplicateProcess,
                        icon: icon
                    )
                )
            }
        }

        axWindowByTargetID = newAXCache

        // Sort: Most recently used first (activation order -> window Z-order -> PID Z-order -> name)
        targetItems = items.sorted { lhs, rhs in
            let lhsAct = activationOrderByPID[lhs.pid]
            let rhsAct = activationOrderByPID[rhs.pid]
            if lhsAct != rhsAct {
                if let l = lhsAct, let r = rhsAct {
                    return l > r
                }
                return lhsAct != nil
            }

            let lhsWinZ = lhs.windowID.flatMap { zOrder.byWindowID[$0] } ?? Int.max
            let rhsWinZ = rhs.windowID.flatMap { zOrder.byWindowID[$0] } ?? Int.max
            if lhsWinZ != rhsWinZ {
                return lhsWinZ < rhsWinZ
            }

            let lhsPidZ = zOrder.byPID[lhs.pid] ?? Int.max
            let rhsPidZ = zOrder.byPID[rhs.pid] ?? Int.max
            if lhsPidZ != rhsPidZ {
                return lhsPidZ < rhsPidZ
            }

            return lhs.displayLabel.localizedCaseInsensitiveCompare(rhs.displayLabel) == .orderedAscending
        }
    }

    /// Applies assignments: `[CGDirectDisplayID: targetID]`, enforcing:
    /// - Same-screen fullscreen: activate/switch to the existing fullscreen Space on that display
    /// - Cross-screen fullscreen: exit fullscreen -> move to target screen -> enter native fullscreen
    /// - Non-fullscreen / minimized: restore -> move to target screen -> enter native fullscreen
    ///   (falls back to desktop maximize only if a window does not support native fullscreen)
    func applyAssignments(_ assignments: [CGDirectDisplayID: String]) async -> LayoutApplyResult {
        refreshAccessibilityStatus()
        guard isAccessibilityTrusted else {
            return LayoutApplyResult(
                succeededCount: 0,
                failedMessages: ["尚未授予「辅助功能」权限，无法移动和全屏显示其他应用窗口。"]
            )
        }

        guard !assignments.isEmpty else {
            return LayoutApplyResult(
                succeededCount: 0,
                failedMessages: ["请先将右侧应用或窗口拖拽到左侧对应屏幕内。"]
            )
        }

        isApplyingLayout = true
        defer {
            isApplyingLayout = false
            refreshTargets()
        }

        struct PendingTask {
            let displayID: CGDirectDisplayID
            let targetScreen: NSScreen
            let targetID: String
            let label: String
            let pid: pid_t
            let preferredWindowID: CGWindowID?
            let preferredWindowIndex: Int?
            let runningApp: NSRunningApplication
            var axWindow: AXUIElement?
            var alreadyFullscreenOnTarget: Bool = false
            var readyForFullscreen: Bool = false
        }

        var succeeded = 0
        var failures: [String] = []
        var tasks: [PendingTask] = []

        for (displayID, targetID) in assignments {
            guard let targetScreen = screen(for: displayID) else {
                failures.append("屏幕 #\(displayID) 当前未开启或不可用")
                continue
            }

            let item = targetItems.first(where: { $0.id == targetID })
            let parsed = Self.parseTargetID(targetID)

            guard let pid = item?.pid ?? parsed?.pid else {
                failures.append("目标窗口标识无效")
                continue
            }

            guard let runningApp = NSRunningApplication(processIdentifier: pid), !runningApp.isTerminated else {
                let fallbackLabel = item?.displayLabel ?? "PID \(pid)"
                failures.append("「\(fallbackLabel)」已退出")
                continue
            }

            let preferredWinID = item?.windowID ?? parsed?.windowID
            let preferredWinIndex = parsed?.windowIndex
            let label = item?.displayLabel ?? runningApp.localizedName ?? "PID \(pid)"

            tasks.append(
                PendingTask(
                    displayID: displayID,
                    targetScreen: targetScreen,
                    targetID: targetID,
                    label: label,
                    pid: pid,
                    preferredWindowID: preferredWinID,
                    preferredWindowIndex: preferredWinIndex,
                    runningApp: runningApp,
                    axWindow: nil
                )
            )
        }

        // Phase 1: Resolve windows & exit native fullscreen ONLY for cross-screen fullscreen windows.
        for i in tasks.indices {
            guard let accessibleWin = await ensureWindowAccessible(
                app: tasks[i].runningApp,
                targetID: tasks[i].targetID,
                preferredWindowID: tasks[i].preferredWindowID,
                preferredWindowIndex: tasks[i].preferredWindowIndex
            ) else {
                failures.append("「\(tasks[i].label)」当前没有可控制的打开窗口")
                continue
            }

            if isNativeFullscreen(window: accessibleWin) {
                if isWindow(accessibleWin, onScreen: tasks[i].targetScreen) {
                    tasks[i].alreadyFullscreenOnTarget = true
                    tasks[i].axWindow = accessibleWin
                } else {
                    let exited = await exitNativeFullscreenAndWait(
                        app: tasks[i].runningApp,
                        initialWindow: accessibleWin,
                        preferredWindowID: tasks[i].preferredWindowID,
                        preferredWindowIndex: tasks[i].preferredWindowIndex
                    )
                    guard let settledWin = exited else {
                        failures.append("「\(tasks[i].label)」无法退出原屏幕全屏状态")
                        tasks[i].axWindow = nil
                        continue
                    }
                    tasks[i].axWindow = settledWin
                }
            } else {
                tasks[i].axWindow = accessibleWin
            }
        }

        // Phase 2: Position & maximize non-fullscreen windows onto their target screen's Desktop Space.
        var movedAny = false
        for i in tasks.indices {
            guard tasks[i].axWindow != nil && !tasks[i].alreadyFullscreenOnTarget else { continue }

            let outcome = await moveMaximizeAndVerify(
                app: tasks[i].runningApp,
                targetID: tasks[i].targetID,
                preferredWindowID: tasks[i].preferredWindowID,
                preferredWindowIndex: tasks[i].preferredWindowIndex,
                label: tasks[i].label,
                onto: tasks[i].targetScreen
            )

            switch outcome {
            case .succeeded:
                tasks[i].readyForFullscreen = true
                movedAny = true
            case .failed(let message):
                failures.append(message)
            }
        }

        if movedAny {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }

        // Phase 3: Enter / activate macOS Native Fullscreen on each task's target screen.
        for i in tasks.indices {
            guard tasks[i].alreadyFullscreenOnTarget || tasks[i].readyForFullscreen else { continue }

            let outcome = await enterNativeFullscreenAndWait(
                app: tasks[i].runningApp,
                targetID: tasks[i].targetID,
                preferredWindowID: tasks[i].preferredWindowID,
                preferredWindowIndex: tasks[i].preferredWindowIndex,
                label: tasks[i].label,
                onto: tasks[i].targetScreen
            )

            switch outcome {
            case .succeeded:
                succeeded += 1
            case .failed(let message):
                failures.append(message)
            }
        }

        return LayoutApplyResult(succeededCount: succeeded, failedMessages: failures)
    }

    // MARK: - Window Access & Fullscreen Exit Helpers

    private func ensureWindowAccessible(
        app: NSRunningApplication,
        targetID: String,
        preferredWindowID: CGWindowID?,
        preferredWindowIndex: Int?
    ) async -> AXUIElement? {
        if app.isHidden {
            app.unhide()
            try? await Task.sleep(nanoseconds: 200_000_000)
        }

        if let existing = findBestWindow(
            pid: app.processIdentifier,
            cachedID: targetID,
            preferredWindowID: preferredWindowID,
            preferredWindowIndex: preferredWindowIndex
        ) {
            return existing
        }

        // Window is likely in another Space / Native Fullscreen Space: activate and reopen to reveal it to AX.
        app.activate(options: [.activateIgnoringOtherApps])
        await openApplicationReopen(app)

        for _ in 0..<16 {
            try? await Task.sleep(nanoseconds: 150_000_000)
            if let win = findBestWindow(
                pid: app.processIdentifier,
                cachedID: targetID,
                preferredWindowID: preferredWindowID,
                preferredWindowIndex: preferredWindowIndex
            ) {
                // Allow Space-enter slide animation to settle before mutating AXFullScreen or geometry.
                try? await Task.sleep(nanoseconds: 250_000_000)
                return findBestWindow(
                    pid: app.processIdentifier,
                    cachedID: targetID,
                    preferredWindowID: preferredWindowID,
                    preferredWindowIndex: preferredWindowIndex
                ) ?? win
            }
        }

        return nil
    }

    private func exitNativeFullscreenAndWait(
        app: NSRunningApplication,
        initialWindow: AXUIElement,
        preferredWindowID: CGWindowID?,
        preferredWindowIndex: Int?
    ) async -> AXUIElement? {
        let pid = app.processIdentifier
        let targetWinID = preferredWindowID ?? cgWindowID(for: initialWindow)

        if app.isHidden {
            app.unhide()
        }
        app.activate(options: [.activateIgnoringOtherApps])
        AXUIElementPerformAction(initialWindow, kAXRaiseAction as CFString)

        // First attempt: AXFullScreen = false
        let setErr = AXUIElementSetAttributeValue(initialWindow, "AXFullScreen" as CFString, kCFBooleanFalse)
        try? await Task.sleep(nanoseconds: 450_000_000)

        var currentWin = findBestWindow(
            pid: pid,
            cachedID: nil,
            preferredWindowID: targetWinID,
            preferredWindowIndex: preferredWindowIndex
        ) ?? initialWindow

        // If still fullscreen after 450ms (e.g. app was in inactive Space), reopen + retry AXFullScreen=false + press fullscreen button.
        if isNativeFullscreen(window: currentWin) || setErr != .success {
            await openApplicationReopen(app)
            try? await Task.sleep(nanoseconds: 450_000_000)

            currentWin = findBestWindow(
                pid: pid,
                cachedID: nil,
                preferredWindowID: targetWinID,
                preferredWindowIndex: preferredWindowIndex
            ) ?? currentWin

            if isNativeFullscreen(window: currentWin) {
                AXUIElementSetAttributeValue(currentWin, "AXFullScreen" as CFString, kCFBooleanFalse)
                pressFullscreenButton(on: currentWin)
            }
        }

        // Wait a minimum of 850ms so macOS finishes destroying the fullscreen Space before we apply geometry.
        try? await Task.sleep(nanoseconds: 850_000_000)

        // Poll until !isNativeFullscreen, position is settable, and 2 consecutive frames match within 2pt.
        var previousFrame: CGRect?
        var stableFrameCount = 0

        for _ in 0..<15 {
            if let win = findBestWindow(
                pid: pid,
                cachedID: nil,
                preferredWindowID: targetWinID,
                preferredWindowIndex: preferredWindowIndex
            ) {
                currentWin = win
                let stillFS = isNativeFullscreen(window: win)
                let posSettable = isAttributeSettable(win, attribute: kAXPositionAttribute as String)
                let frame = currentAXFrame(of: win)

                if !stillFS && posSettable, let f = frame {
                    if let prev = previousFrame, framesApproximatelyEqual(prev, f, tolerance: 2.0) {
                        stableFrameCount += 1
                        if stableFrameCount >= 1 {
                            return win
                        }
                    } else {
                        stableFrameCount = 0
                    }
                    previousFrame = f
                } else if stillFS {
                    // Retry exit if still stubbornly fullscreen
                    AXUIElementSetAttributeValue(win, "AXFullScreen" as CFString, kCFBooleanFalse)
                    previousFrame = nil
                    stableFrameCount = 0
                } else {
                    previousFrame = nil
                    stableFrameCount = 0
                }
            }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }

        // Return latest window only if it actually exited fullscreen
        if !isNativeFullscreen(window: currentWin) {
            return currentWin
        }
        return nil
    }

    private func pressFullscreenButton(on window: AXUIElement) {
        var btnRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(window, kAXFullScreenButtonAttribute as CFString, &btnRef) == .success,
           let btn = btnRef,
           CFGetTypeID(btn) == AXUIElementGetTypeID() {
            let btnElement = unsafeBitCast(btn, to: AXUIElement.self)
            AXUIElementPerformAction(btnElement, kAXPressAction as CFString)
        }
    }

    private func isWindow(_ window: AXUIElement, onScreen screen: NSScreen) -> Bool {
        guard let frame = currentAXFrame(of: window) else { return false }
        let center = CGPoint(x: frame.midX, y: frame.midY)
        return axFullFrame(for: screen).contains(center)
    }

    private func supportsNativeFullscreen(window: AXUIElement) -> Bool {
        if isAttributeSettable(window, attribute: "AXFullScreen") {
            return true
        }
        var btnRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(window, kAXFullScreenButtonAttribute as CFString, &btnRef) == .success,
           let btn = btnRef,
           CFGetTypeID(btn) == AXUIElementGetTypeID() {
            let btnElement = unsafeBitCast(btn, to: AXUIElement.self)
            var enabledRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(btnElement, kAXEnabledAttribute as CFString, &enabledRef) == .success,
               let isEnabled = enabledRef as? Bool {
                return isEnabled
            }
            return true
        }
        return false
    }

    private func enterNativeFullscreenAndWait(
        app: NSRunningApplication,
        targetID: String,
        preferredWindowID: CGWindowID?,
        preferredWindowIndex: Int?,
        label: String,
        onto screen: NSScreen
    ) async -> WindowApplyOutcome {
        let pid = app.processIdentifier
        let targetFrame = axFrame(for: screen)
        let targetFullFrame = axFullFrame(for: screen)

        for attempt in 1...3 {
            guard var win = findBestWindow(
                pid: pid,
                cachedID: targetID,
                preferredWindowID: preferredWindowID,
                preferredWindowIndex: preferredWindowIndex
            ) else {
                await openApplicationReopen(app)
                try? await Task.sleep(nanoseconds: 350_000_000)
                continue
            }

            if isNativeFullscreen(window: win) {
                if isWindow(win, onScreen: screen) {
                    if app.isHidden { app.unhide() }
                    app.activate(options: [.activateIgnoringOtherApps])
                    await openApplicationReopen(app)
                    AXUIElementPerformAction(win, kAXRaiseAction as CFString)
                    try? await Task.sleep(nanoseconds: 450_000_000)
                    return .succeeded
                } else {
                    if let exited = await exitNativeFullscreenAndWait(
                        app: app,
                        initialWindow: win,
                        preferredWindowID: preferredWindowID,
                        preferredWindowIndex: preferredWindowIndex
                    ) {
                        win = exited
                    } else {
                        continue
                    }
                }
            }

            if !isWindow(win, onScreen: screen) {
                performFourStepMoveAndMaximize(
                    window: win,
                    app: app,
                    targetFrame: targetFrame,
                    targetFullFrame: targetFullFrame
                )
                try? await Task.sleep(nanoseconds: 250_000_000)
                if let refreshed = findBestWindow(
                    pid: pid,
                    cachedID: targetID,
                    preferredWindowID: preferredWindowID,
                    preferredWindowIndex: preferredWindowIndex
                ) {
                    win = refreshed
                }
            }

            // Graceful fallback for utility windows that do not support macOS native fullscreen
            if !supportsNativeFullscreen(window: win) {
                if verifyWindowOnScreenAndMaximized(
                    window: win,
                    targetFrame: targetFrame,
                    targetFullFrame: targetFullFrame,
                    allowSizeConstraintCheck: true
                ) {
                    return .succeeded
                }
            }

            if app.isHidden { app.unhide() }
            app.activate(options: [.activateIgnoringOtherApps])
            AXUIElementPerformAction(win, kAXRaiseAction as CFString)
            try? await Task.sleep(nanoseconds: 120_000_000)

            let setErr = AXUIElementSetAttributeValue(win, "AXFullScreen" as CFString, kCFBooleanTrue)
            if setErr != .success {
                pressFullscreenButton(on: win)
            }

            for poll in 1...14 {
                try? await Task.sleep(nanoseconds: 150_000_000)
                guard let curWin = findBestWindow(
                    pid: pid,
                    cachedID: targetID,
                    preferredWindowID: preferredWindowID,
                    preferredWindowIndex: preferredWindowIndex
                ) else {
                    continue
                }

                if isNativeFullscreen(window: curWin) {
                    // Allow macOS fullscreen Space creation animation to finish
                    try? await Task.sleep(nanoseconds: 700_000_000)
                    let settledWin = findBestWindow(
                        pid: pid,
                        cachedID: targetID,
                        preferredWindowID: preferredWindowID,
                        preferredWindowIndex: preferredWindowIndex
                    ) ?? curWin

                    if isNativeFullscreen(window: settledWin) {
                        if isWindow(settledWin, onScreen: screen) {
                            return .succeeded
                        } else {
                            // Fullscreen engaged on the wrong monitor -> exit, move back, and retry
                            if let exited = await exitNativeFullscreenAndWait(
                                app: app,
                                initialWindow: settledWin,
                                preferredWindowID: preferredWindowID,
                                preferredWindowIndex: preferredWindowIndex
                            ) {
                                performFourStepMoveAndMaximize(
                                    window: exited,
                                    app: app,
                                    targetFrame: targetFrame,
                                    targetFullFrame: targetFullFrame
                                )
                                try? await Task.sleep(nanoseconds: 250_000_000)
                            }
                            break
                        }
                    }
                } else if poll == 5 {
                    pressFullscreenButton(on: curWin)
                }
            }

            if attempt < 3 {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }

        return .failed("「\(label)」未能进入目标屏幕全屏状态")
    }

    private func openApplicationReopen(_ app: NSRunningApplication) async {
        guard let bundleURL = app.bundleURL else { return }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.createsNewApplicationInstance = false
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            NSWorkspace.shared.openApplication(at: bundleURL, configuration: config) { _, _ in
                continuation.resume()
            }
        }
    }

    // MARK: - 4-Step Move, Maximize & Verification

    private func moveMaximizeAndVerify(
        app: NSRunningApplication,
        targetID: String,
        preferredWindowID: CGWindowID?,
        preferredWindowIndex: Int?,
        label: String,
        onto screen: NSScreen
    ) async -> WindowApplyOutcome {
        let pid = app.processIdentifier
        let appElement = AXUIElementCreateApplication(pid)

        // Disable AXEnhancedUserInterface on Chromium / Electron apps so they don't fight cross-display AX geometry updates.
        disableEnhancedUserInterfaceIfNeeded(on: appElement)

        guard var win = findBestWindow(
            pid: pid,
            cachedID: targetID,
            preferredWindowID: preferredWindowID,
            preferredWindowIndex: preferredWindowIndex
        ) else {
            return .failed("「\(label)」无法获取目标窗口")
        }

        // Restore if minimized in Dock
        if isMinimized(window: win) {
            AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            for _ in 0..<10 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                if let refreshed = findBestWindow(
                    pid: pid,
                    cachedID: targetID,
                    preferredWindowID: preferredWindowID,
                    preferredWindowIndex: preferredWindowIndex
                ) {
                    win = refreshed
                }
                if !isMinimized(window: win) {
                    break
                }
            }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }

        let targetFrame = axFrame(for: screen)
        let targetFullFrame = axFullFrame(for: screen)
        var lastFrame: CGRect?

        for attempt in 1...5 {
            if let fresh = findBestWindow(
                pid: pid,
                cachedID: targetID,
                preferredWindowID: preferredWindowID,
                preferredWindowIndex: preferredWindowIndex
            ) {
                win = fresh
            }

            // Guard against fullscreen re-engaging unexpectedly
            if isNativeFullscreen(window: win) {
                if let exited = await exitNativeFullscreenAndWait(
                    app: app,
                    initialWindow: win,
                    preferredWindowID: preferredWindowID,
                    preferredWindowIndex: preferredWindowIndex
                ) {
                    win = exited
                } else {
                    continue
                }
            }

            performFourStepMoveAndMaximize(
                window: win,
                app: app,
                targetFrame: targetFrame,
                targetFullFrame: targetFullFrame
            )

            try? await Task.sleep(nanoseconds: 150_000_000)

            // Second pin pass handles apps that clamp size during the first cross-display jump
            _ = setWindowPosition(win, point: targetFrame.origin)
            _ = setWindowSize(win, size: targetFrame.size)
            try? await Task.sleep(nanoseconds: 100_000_000)

            if verifyWindowOnScreenAndMaximized(
                window: win,
                targetFrame: targetFrame,
                targetFullFrame: targetFullFrame,
                allowSizeConstraintCheck: true
            ) {
                return .succeeded
            }

            lastFrame = currentAXFrame(of: win)
            if attempt < 5 {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }

        if let f = lastFrame {
            return .failed("无法调整「\(label)」到目标屏幕（当前 \(Int(f.origin.x)),\(Int(f.origin.y)) \(Int(f.width))×\(Int(f.height))）")
        }
        return .failed("无法调整「\(label)」到目标屏幕")
    }

    private func performFourStepMoveAndMaximize(
        window: AXUIElement,
        app: NSRunningApplication,
        targetFrame: CGRect,
        targetFullFrame: CGRect
    ) {
        if app.isHidden {
            app.unhide()
        }
        app.activate(options: [.activateIgnoringOtherApps])
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)

        let curFrame = currentAXFrame(of: window)
        let needsPreShrink: Bool
        if let cur = curFrame {
            let centerOnTarget = targetFullFrame.contains(CGPoint(x: cur.midX, y: cur.midY))
            needsPreShrink = !centerOnTarget || cur.width > targetFrame.width || cur.height > targetFrame.height
        } else {
            needsPreShrink = true
        }

        // Step A: Pre-shrink before moving across monitors to avoid WindowServer clamping
        if needsPreShrink {
            let shrinkSize = CGSize(
                width: min(max(targetFrame.width * 0.6, 480), targetFrame.width),
                height: min(max(targetFrame.height * 0.6, 360), targetFrame.height)
            )
            _ = setWindowSize(window, size: shrinkSize)
        }

        // Step B: Move to target visible origin
        _ = setWindowPosition(window, point: targetFrame.origin)
        // Step C: Expand to target visible size
        _ = setWindowSize(window, size: targetFrame.size)
        // Step D: Re-pin origin and size
        _ = setWindowPosition(window, point: targetFrame.origin)
        _ = setWindowSize(window, size: targetFrame.size)
    }

    private func verifyWindowOnScreenAndMaximized(
        window: AXUIElement,
        targetFrame: CGRect,
        targetFullFrame: CGRect,
        allowSizeConstraintCheck: Bool
    ) -> Bool {
        guard !isNativeFullscreen(window: window) else { return false }
        guard let verified = currentAXFrame(of: window) else { return false }

        let center = CGPoint(x: verified.midX, y: verified.midY)
        guard targetFullFrame.contains(center) else { return false }

        // Standard maximized check
        let standardOK =
            abs(verified.minX - targetFrame.minX) <= 30 &&
            abs(verified.minY - targetFrame.minY) <= 55 &&
            verified.width >= targetFrame.width - 45 &&
            verified.height >= targetFrame.height - 70
        if standardOK {
            return true
        }

        // Constrained-window match (e.g. Terminal grid rounding or fixed max size)
        if allowSizeConstraintCheck &&
            abs(verified.minX - targetFrame.minX) <= 40 &&
            abs(verified.minY - targetFrame.minY) <= 60 {
            if !isAttributeSettable(window, attribute: kAXSizeAttribute as String) {
                return true
            }
            _ = setWindowSize(window, size: targetFrame.size)
            if let afterRetry = currentAXFrame(of: window),
               abs(afterRetry.width - verified.width) <= 2 &&
               abs(afterRetry.height - verified.height) <= 2 &&
               verified.width >= min(500, targetFrame.width * 0.5) {
                return true
            }
        }

        return false
    }

    private func disableEnhancedUserInterfaceIfNeeded(on appElement: AXUIElement) {
        var enhancedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, &enhancedRef) == .success,
           let isEnhanced = enhancedRef as? Bool,
           isEnhanced {
            AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse)
        }
    }

    // MARK: - Window Discovery & Filtering

    private func findBestWindow(
        pid: pid_t,
        cachedID: String?,
        preferredWindowID: CGWindowID?,
        preferredWindowIndex: Int?
    ) -> AXUIElement? {
        let windows = fetchStandardWindows(for: pid)

        // 1. Exact CGWindowID match (most reliable)
        if let targetWinID = preferredWindowID,
           let exact = windows.first(where: { cgWindowID(for: $0) == targetWinID }) {
            return exact
        }

        // 2. Cached AXUIElement match (only if still valid)
        if let cachedID,
           let cached = axWindowByTargetID[cachedID],
           isValidManageableWindow(cached) {
            return cached
        }

        // 3. Window index match (for multi-window apps without CGWindowID)
        if let idx = preferredWindowIndex, idx >= 0, idx < windows.count {
            return windows[idx]
        }

        // 4. Focused / Main / largest window
        return pickTargetWindow(for: AXUIElementCreateApplication(pid), preloadedWindows: windows)
    }

    func fetchStandardWindows(for pid: pid_t) -> [AXUIElement] {
        let appElement = AXUIElementCreateApplication(pid)
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement] else {
            return []
        }

        return windows.filter { isValidManageableWindow($0) }
    }

    private func pickTargetWindow(for appElement: AXUIElement, preloadedWindows: [AXUIElement]? = nil) -> AXUIElement? {
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &focusedRef) == .success,
           let focused = focusedRef,
           CFGetTypeID(focused) == AXUIElementGetTypeID() {
            let win = unsafeBitCast(focused, to: AXUIElement.self)
            if isValidManageableWindow(win) {
                return win
            }
        }

        var mainRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXMainWindowAttribute as CFString, &mainRef) == .success,
           let main = mainRef,
           CFGetTypeID(main) == AXUIElementGetTypeID() {
            let win = unsafeBitCast(main, to: AXUIElement.self)
            if isValidManageableWindow(win) {
                return win
            }
        }

        let candidates: [AXUIElement]
        if let preloaded = preloadedWindows {
            candidates = preloaded
        } else {
            var windowsRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success,
               let windows = windowsRef as? [AXUIElement] {
                candidates = windows.filter { isValidManageableWindow($0) }
            } else {
                candidates = []
            }
        }

        // Prefer fullscreen windows first, then largest area so main browser/IDE window always beats auxiliary panes.
        return candidates.sorted { a, b in
            let aFS = isNativeFullscreen(window: a)
            let bFS = isNativeFullscreen(window: b)
            if aFS != bFS { return aFS }
            let aArea = currentAXFrame(of: a).map { $0.width * $0.height } ?? 0
            let bArea = currentAXFrame(of: b).map { $0.width * $0.height } ?? 0
            return aArea > bArea
        }.first
    }

    /// Strict filter that excludes Chrome's tiny immersive-fullscreen toolbars/strips (89pt, 46pt, 41pt, 37pt, 24pt, 54×54pt) and non-standard panels.
    private func isValidManageableWindow(_ window: AXUIElement) -> Bool {
        var roleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(window, kAXRoleAttribute as CFString, &roleRef) == .success,
           let role = roleRef as? String,
           role != (kAXWindowRole as String) {
            return false
        }

        let isMin = isMinimized(window: window)
        let isFS = isNativeFullscreen(window: window)

        var subroleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(window, kAXSubroleAttribute as CFString, &subroleRef) == .success,
           let subrole = subroleRef as? String {
            if !isFS && subrole != (kAXStandardWindowSubrole as String) {
                return false
            }
        } else if !isFS {
            if !isAttributeSettable(window, attribute: kAXPositionAttribute as String) {
                return false
            }
        }

        if !isMin && !isFS {
            guard let frame = currentAXFrame(of: window),
                  frame.width >= 180 && frame.height >= 150 else {
                return false
            }
        }

        return true
    }

    // MARK: - Low-level AX Geometry & State Helpers

    func cgWindowID(for window: AXUIElement) -> CGWindowID? {
        var wid: CGWindowID = 0
        let err = _AXUIElementGetWindow(window, &wid)
        return (err == .success && wid != 0) ? wid : nil
    }

    func windowTitle(for window: AXUIElement) -> String? {
        var titleRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &titleRef) == .success,
              let title = titleRef as? String else {
            return nil
        }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func screen(for displayID: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { screen in
            guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return false
            }
            return CGDirectDisplayID(num.uint32Value) == displayID
        }
    }

    /// Converts AppKit `visibleFrame` (origin at bottom-left of primary screen) to AX top-left coordinates.
    func axFrame(for screen: NSScreen) -> CGRect {
        let primaryScreen = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.screens.first
        let primaryHeight = primaryScreen?.frame.height ?? screen.frame.height
        let vf = screen.visibleFrame
        let axX = vf.minX
        let axY = primaryHeight - vf.maxY
        return CGRect(x: axX, y: axY, width: vf.width, height: vf.height)
    }

    /// Full screen bounds (including menu bar / dock area) in AX top-left coordinates.
    func axFullFrame(for screen: NSScreen) -> CGRect {
        let primaryScreen = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.screens.first
        let primaryHeight = primaryScreen?.frame.height ?? screen.frame.height
        let f = screen.frame
        return CGRect(x: f.minX, y: primaryHeight - f.maxY, width: f.width, height: f.height)
    }

    func currentAXFrame(of window: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef,
              let sizeVal = sizeRef,
              CFGetTypeID(posVal) == AXValueGetTypeID(),
              CFGetTypeID(sizeVal) == AXValueGetTypeID() else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        AXValueGetValue(posVal as! AXValue, .cgPoint, &pt)
        AXValueGetValue(sizeVal as! AXValue, .cgSize, &sz)
        return CGRect(origin: pt, size: sz)
    }

    func isNativeFullscreen(window: AXUIElement) -> Bool {
        var fsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(window, "AXFullScreen" as CFString, &fsRef) == .success,
           let isFS = fsRef as? Bool {
            return isFS
        }
        return false
    }

    func isMinimized(window: AXUIElement) -> Bool {
        var minRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &minRef) == .success,
           let isMin = minRef as? Bool {
            return isMin
        }
        return false
    }

    private func isAttributeSettable(_ element: AXUIElement, attribute: String) -> Bool {
        var settable: DarwinBoolean = false
        let err = AXUIElementIsAttributeSettable(element, attribute as CFString, &settable)
        return err == .success && settable.boolValue
    }

    private func framesApproximatelyEqual(_ a: CGRect, _ b: CGRect, tolerance: CGFloat) -> Bool {
        abs(a.minX - b.minX) <= tolerance &&
        abs(a.minY - b.minY) <= tolerance &&
        abs(a.width - b.width) <= tolerance &&
        abs(a.height - b.height) <= tolerance
    }

    @discardableResult
    func setWindowPosition(_ window: AXUIElement, point: CGPoint) -> Bool {
        var pt = point
        guard let value = AXValueCreate(.cgPoint, &pt) else { return false }
        return AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value) == .success
    }

    @discardableResult
    func setWindowSize(_ window: AXUIElement, size: CGSize) -> Bool {
        var sz = size
        guard let value = AXValueCreate(.cgSize, &sz) else { return false }
        return AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, value) == .success
    }
}
