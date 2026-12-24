import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

@MainActor
enum LayoutSelfTester {
    private static var logLines: [String] = []

    private static func log(_ line: String) {
        let formatter = ISO8601DateFormatter()
        let entry = "[\(formatter.string(from: Date()))] \(line)"
        logLines.append(entry)
        print(entry)
    }

    private static func flushReport(to path: String) {
        let content = logLines.joined(separator: "\n") + "\n"
        try? content.write(toFile: path, atomically: true, encoding: .utf8)
    }

    static func run(reportPath: String) async {
        log("=== DisplaySwitch Fullscreen Layout Self-Test Started ===")
        let layout = WindowLayoutManager.shared
        let displays = DisplayManager.shared.refreshDisplays().filter(\.isOnline)

        layout.refreshAccessibilityStatus()
        log("AXIsProcessTrusted: \(layout.isAccessibilityTrusted)")

        guard layout.isAccessibilityTrusted else {
            log("ABORT: Accessibility permission is NOT granted to DisplaySwitch.app")
            flushReport(to: reportPath)
            return
        }

        let onlineScreens = NSScreen.screens
        log("Online NSScreens (\(onlineScreens.count)):")
        for s in onlineScreens {
            let id = (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
            log("  id=\(id) name=\(s.localizedName) visibleAX=\(fmt(layout.axFrame(for: s))) fullAX=\(fmt(layout.axFullFrame(for: s)))")
        }

        guard onlineScreens.count >= 2, displays.count >= 2 else {
            log("ABORT: Need at least 2 online displays for cross-screen self-test (found \(onlineScreens.count)).")
            flushReport(to: reportPath)
            return
        }

        // Order screens deterministically: Screen 1 = built-in/first, Screen 2 = external/second
        let sortedDisplays = displays.sorted { a, b in
            if a.isBuiltin != b.isBuiltin { return a.isBuiltin }
            return a.id < b.id
        }
        let disp1 = sortedDisplays[0]
        let disp2 = sortedDisplays[1]
        guard let screen1 = layout.screen(for: disp1.id),
              let screen2 = layout.screen(for: disp2.id) else {
            log("ABORT: Failed to map display IDs to NSScreen.")
            flushReport(to: reportPath)
            return
        }
        log("Test Screen 1: id=\(disp1.id) (\(disp1.titleText)) visibleAX=\(fmt(layout.axFrame(for: screen1))) fullAX=\(fmt(layout.axFullFrame(for: screen1)))")
        log("Test Screen 2: id=\(disp2.id) (\(disp2.titleText)) visibleAX=\(fmt(layout.axFrame(for: screen2))) fullAX=\(fmt(layout.axFullFrame(for: screen2)))")

        // Select 2 real running test apps with controllable windows, strictly excluding the active chat client & DisplaySwitch
        let excludedBundles: Set<String> = [
            "com.google.antigravity",
            "com.local.DisplaySwitch"
        ]
        let preferredBundles: [String] = [
            "com.google.antigravity-ide",
            "com.google.Chrome",
            "com.microsoft.VSCode",
            "com.apple.Terminal",
            "com.postmanlabs.mac",
            "com.apple.finder"
        ]

        let candidates = NSWorkspace.shared.runningApplications.filter { app in
            guard app.activationPolicy == .regular, !app.isTerminated else { return false }
            guard let bid = app.bundleIdentifier, !excludedBundles.contains(bid) else { return false }
            return true
        }
        .sorted { a, b in
            let ia = preferredBundles.firstIndex(of: a.bundleIdentifier ?? "") ?? Int.max
            let ib = preferredBundles.firstIndex(of: b.bundleIdentifier ?? "") ?? Int.max
            return ia < ib
        }

        struct ChosenApp {
            let app: NSRunningApplication
            let name: String
            let bundleID: String
            let pid: pid_t
            let targetID: String
            let windowID: CGWindowID?
            let initialFrame: CGRect?
            let initialFS: Bool
        }

        var chosen: [ChosenApp] = []
        layout.refreshTargets()

        for app in candidates {
            if chosen.count >= 2 { break }
            let pid = app.processIdentifier
            let name = app.localizedName ?? app.bundleIdentifier ?? "PID \(pid)"
            let bid = app.bundleIdentifier ?? "?"

            var wins = layout.fetchStandardWindows(for: pid)
            if wins.isEmpty {
                app.unhide()
                app.activate(options: [.activateIgnoringOtherApps])
                if let url = app.bundleURL {
                    let cfg = NSWorkspace.OpenConfiguration()
                    cfg.activates = true
                    cfg.createsNewApplicationInstance = false
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, _ in
                            cont.resume()
                        }
                    }
                }
                for _ in 0..<10 {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    wins = layout.fetchStandardWindows(for: pid)
                    if !wins.isEmpty { break }
                }
            }

            guard let w = wins.first else {
                log("Skip candidate \(name) (\(bid)): no manageable AX window")
                continue
            }

            let wid = layout.cgWindowID(for: w)
            let targetID = wins.count > 1 ? (wid.map { "win:\(pid):\($0)" } ?? "app:\(pid)") : "app:\(pid)"
            let initFrame = layout.currentAXFrame(of: w)
            let initFS = layout.isNativeFullscreen(window: w)

            chosen.append(
                ChosenApp(
                    app: app,
                    name: name,
                    bundleID: bid,
                    pid: pid,
                    targetID: targetID,
                    windowID: wid,
                    initialFrame: initFrame,
                    initialFS: initFS
                )
            )
            log("Chosen[\(chosen.count - 1)]: \(name) (\(bid), pid=\(pid), targetID=\(targetID)) initialFS=\(initFS) initialFrame=\(initFrame.map(fmt) ?? "nil")")
        }

        guard chosen.count == 2 else {
            log("ABORT: Need 2 controllable running test apps, found \(chosen.count).")
            flushReport(to: reportPath)
            return
        }

        let appA = chosen[0]
        let appB = chosen[1]
        layout.refreshTargets()

        var passedRounds = 0
        let totalRounds = 6

        func resolveWin(for c: ChosenApp) async -> AXUIElement? {
            var wins = layout.fetchStandardWindows(for: c.pid)
            if wins.isEmpty {
                c.app.unhide()
                c.app.activate(options: [.activateIgnoringOtherApps])
                if let url = c.app.bundleURL {
                    let cfg = NSWorkspace.OpenConfiguration()
                    cfg.activates = true
                    cfg.createsNewApplicationInstance = false
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, _ in
                            cont.resume()
                        }
                    }
                }
                for _ in 0..<8 {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    wins = layout.fetchStandardWindows(for: c.pid)
                    if !wins.isEmpty { break }
                }
            }
            if let wid = c.windowID, let exact = wins.first(where: { layout.cgWindowID(for: $0) == wid }) {
                return exact
            }
            return wins.first
        }

        func verifyAppFullscreen(_ c: ChosenApp, on disp: DisplayItem, screen: NSScreen) async -> (ok: Bool, detail: String) {
            guard let w = await resolveWin(for: c) else {
                return (false, "\(c.name): no AX window found")
            }
            let fs = layout.isNativeFullscreen(window: w)
            let minState = layout.isMinimized(window: w)
            guard let actual = layout.currentAXFrame(of: w) else {
                return (false, "\(c.name): frame unreadable (fs=\(fs), min=\(minState))")
            }
            let full = layout.axFullFrame(for: screen)
            let center = CGPoint(x: actual.midX, y: actual.midY)
            let onScreen = full.contains(center)
            // Chrome immersive fullscreen splits its tab/toolbar strip (~121pt) into a separate overlay window,
            // so the main content AX window spans the full width and touches the bottom edge of the monitor.
            let widthOK = actual.width >= full.width - 45
            let bottomOK = abs(actual.maxY - full.maxY) <= 45
            let heightOK = actual.height >= full.height * 0.72
            let sizeOK = widthOK && bottomOK && heightOK
            let ok = fs && !minState && onScreen && sizeOK
            let detail = "\(c.name) -> Screen \(disp.id)(\(disp.titleText)): fs=\(fs) min=\(minState) onScreen=\(onScreen) sizeOK=\(sizeOK) actual=\(fmt(actual)) fullTarget=\(fmt(full))"
            return (ok, detail)
        }

        func waitExitFullscreenIfNeeded(_ c: ChosenApp) async {
            if let w = await resolveWin(for: c), layout.isNativeFullscreen(window: w) {
                AXUIElementSetAttributeValue(w, "AXFullScreen" as CFString, kCFBooleanFalse)
                for _ in 0..<15 {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    if let cur = await resolveWin(for: c), !layout.isNativeFullscreen(window: cur) {
                        break
                    }
                }
                try? await Task.sleep(nanoseconds: 900_000_000)
            }
        }

        func shrinkTo(_ c: ChosenApp, size: CGSize) async {
            if let w = await resolveWin(for: c), !layout.isNativeFullscreen(window: w) {
                _ = layout.setWindowSize(w, size: size)
            }
        }

        func runRound(_ number: Int, title: String, setup: () async -> Void, assignments: [CGDirectDisplayID: String], repeatApplyCount: Int = 1) async {
            log("--- Round \(number): \(title) ---")
            await setup()

            var lastResult: LayoutApplyResult?
            for runIdx in 1...repeatApplyCount {
                let res = await layout.applyAssignments(assignments)
                lastResult = res
                log("  applyAssignments (call \(runIdx)/\(repeatApplyCount)): succeeded=\(res.succeededCount) failures=\(res.failedMessages)")
            }

            // Extra 1.0s post-apply settle delay to catch any delayed snap-back or Space conflict!
            try? await Task.sleep(nanoseconds: 1_000_000_000)

            var allOK = (lastResult?.failedMessages.isEmpty ?? false)
            for (did, tid) in assignments.sorted(by: { $0.key < $1.key }) {
                let c = (tid == appA.targetID) ? appA : appB
                let disp = (did == disp1.id) ? disp1 : disp2
                let scr = (did == disp1.id) ? screen1 : screen2
                let check = await verifyAppFullscreen(c, on: disp, screen: scr)
                log("  Verify \(check.ok ? "OK" : "BAD"): \(check.detail)")
                if !check.ok { allOK = false }
            }

            if allOK {
                passedRounds += 1
                log("RESULT Round \(number): PASS")
            } else {
                log("RESULT Round \(number): FAIL")
            }
            flushReport(to: reportPath)
        }

        // Round 1: Non-Fullscreen -> Dual Fullscreen Placement
        await runRound(
            1,
            title: "Non-Fullscreen -> Dual Fullscreen Placement (AppA->S1, AppB->S2)",
            setup: {
                await waitExitFullscreenIfNeeded(appA)
                await waitExitFullscreenIfNeeded(appB)
                await shrinkTo(appA, size: CGSize(width: 800, height: 600))
                await shrinkTo(appB, size: CGSize(width: 800, height: 600))
                try? await Task.sleep(nanoseconds: 250_000_000)
            },
            assignments: [disp1.id: appA.targetID, disp2.id: appB.targetID]
        )

        // Round 2: Dual Fullscreen Cross-Screen Swap (AppA FS on S1->S2, AppB FS on S2->S1)
        await runRound(
            2,
            title: "Dual Fullscreen Cross-Screen Swap (AppA FS S1->S2, AppB FS S2->S1)",
            setup: {},
            assignments: [disp2.id: appA.targetID, disp1.id: appB.targetID]
        )

        // Round 3: Same-Screen Already Fullscreen + Non-Fullscreen -> Fullscreen
        await runRound(
            3,
            title: "Same-Screen Already FS + Non-FS (AppA FS S2->S2, AppB non-FS->S1)",
            setup: {
                await waitExitFullscreenIfNeeded(appB)
                await shrinkTo(appB, size: CGSize(width: 800, height: 600))
                try? await Task.sleep(nanoseconds: 250_000_000)
            },
            assignments: [disp2.id: appA.targetID, disp1.id: appB.targetID]
        )

        // Round 4: Cross-Screen Single Fullscreen + Non-Fullscreen -> Fullscreen
        await runRound(
            4,
            title: "Cross-Screen Single FS + Non-FS (AppA FS S2->S1, AppB non-FS->S2)",
            setup: {
                await waitExitFullscreenIfNeeded(appB)
                await shrinkTo(appB, size: CGSize(width: 800, height: 600))
                try? await Task.sleep(nanoseconds: 250_000_000)
            },
            assignments: [disp1.id: appA.targetID, disp2.id: appB.targetID]
        )

        // Round 5: Minimized Window -> Restore, Move & Enter Fullscreen
        await runRound(
            5,
            title: "Minimized Window -> Restore, Move & Enter Fullscreen (AppA min->S2, AppB->S1)",
            setup: {
                await waitExitFullscreenIfNeeded(appA)
                if let w = await resolveWin(for: appA) {
                    AXUIElementSetAttributeValue(w, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
                    try? await Task.sleep(nanoseconds: 800_000_000)
                    let minNow = await resolveWin(for: appA).map { layout.isMinimized(window: $0) } ?? false
                    log("  Setup AppA minimized=\(minNow)")
                }
            },
            assignments: [disp2.id: appA.targetID, disp1.id: appB.targetID]
        )

        // Round 6: Repeated Idempotent Re-Apply While Already Fullscreen on Target Screens
        await runRound(
            6,
            title: "Repeated Idempotent Re-Apply While Already Fullscreen (AppA->S2, AppB->S1)",
            setup: {},
            assignments: [disp2.id: appA.targetID, disp1.id: appB.targetID],
            repeatApplyCount: 2
        )

        log("=== SUMMARY: \(passedRounds) / \(totalRounds) ROUNDS PASSED ===")

        // Post-test cleanup: restore initial non-fullscreen state so user's desktop isn't left in test fullscreen Spaces
        if !appA.initialFS {
            log("Cleanup: exiting fullscreen on \(appA.name) (initialFS=false)")
            await waitExitFullscreenIfNeeded(appA)
        }
        if !appB.initialFS {
            log("Cleanup: exiting fullscreen on \(appB.name) (initialFS=false)")
            await waitExitFullscreenIfNeeded(appB)
        }
        log("=== DisplaySwitch Fullscreen Layout Self-Test Finished ===")
        flushReport(to: reportPath)
    }

    private static func fmt(_ r: CGRect) -> String {
        "(\(Int(r.origin.x)), \(Int(r.origin.y)), \(Int(r.width))x\(Int(r.height)))"
    }
}
