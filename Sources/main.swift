import AppKit
import Foundation

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusBarController: StatusBarController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Prevent duplicate menu bar instances
        if let bundleID = Bundle.main.bundleIdentifier {
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            let currentPID = ProcessInfo.processInfo.processIdentifier
            if running.contains(where: { $0.processIdentifier != currentPID }) {
                NSApplication.shared.terminate(nil)
                return
            }
        }

        DisplayManager.shared.startMonitoring()
        _ = WindowLayoutManager.shared
        HotKeyManager.shared.registerDefaultHotKeys()
        statusBarController = StatusBarController()

        // Automated self-test mode: `--self-test <reportPath>`
        if let flagIdx = CommandLine.arguments.firstIndex(of: "--self-test") {
            let reportPath = (flagIdx + 1 < CommandLine.arguments.count)
                ? CommandLine.arguments[flagIdx + 1]
                : "/tmp/displayswitch_selftest.txt"
            Task { @MainActor in
                await LayoutSelfTester.run(reportPath: reportPath)
                NSApplication.shared.terminate(nil)
            }
            return
        }

        // Show visual Control Panel window immediately on launch unless --silent is passed
        if !CommandLine.arguments.contains("--silent") {
            ControlPanelController.shared.showWindow()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        ControlPanelController.shared.showWindow()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        DisplayManager.shared.handleApplicationWillTerminate()
    }
}

@MainActor
private func runCLI(args: [String]) -> Int32? {
    guard let firstFlag = args.first(where: {
        ["--list", "-l", "--on", "--off", "--toggle", "--restore-all", "--help", "-h"].contains($0)
    }) else {
        return nil
    }

    let manager = DisplayManager.shared
    let screens = manager.refreshDisplays()

    func resolveTarget(_ token: String) -> CGDirectDisplayID? {
        let lower = token.lowercased()
        if lower == "primary" || lower == "main" {
            return manager.primaryDisplay?.id
        }
        if lower == "builtin" || lower == "internal" {
            return screens.first(where: \.isBuiltin)?.id
        }
        if let numeric = UInt32(token) {
            return numeric
        }
        return screens.first(where: { $0.titleText.localizedCaseInsensitiveContains(token) })?.id
    }

    switch firstFlag {
    case "--help", "-h":
        print("""
        DisplaySwitch — 轻量级 macOS 屏幕独立开关与主屏自动守护工具

        用法:
          DisplaySwitch                     启动顶部菜单栏常驻应用
          DisplaySwitch --list              列出所有已识别屏幕（含已软关闭屏幕）
          DisplaySwitch --on <目标>         开启指定屏幕 (<ID> | primary | builtin | all | 名称关键字)
          DisplaySwitch --off <目标>        关闭指定屏幕 (<ID> | primary | builtin | 名称关键字)
          DisplaySwitch --toggle <目标>     切换指定屏幕开/关状态
          DisplaySwitch --restore-all       紧急恢复开启所有屏幕

        全局快捷键（菜单栏运行时生效）:
          ⌃⌥⌘P (Ctrl+Opt+Cmd+P)            快速切换主屏开/关
          ⌃⌥⌘R (Ctrl+Opt+Cmd+R)            恢复开启所有屏幕（防黑屏急救）
        """)
        return 0

    case "--list", "-l":
        if screens.isEmpty {
            print("未检测到显示器")
            return 0
        }
        for s in screens {
            let role = s.isDesignatedPrimary ? "主屏" : "副屏"
            let kind = s.isBuiltin ? "内置" : "外接"
            let status = s.isOnline ? "已开启" : "已关闭"
            let res = s.resolutionText ?? "未知分辨率"
            print("ID=\(s.id)\t[\(status)]\t[\(role)/\(kind)]\t\(s.titleText)\t(\(res))")
        }
        return 0

    case "--restore-all":
        let count = manager.enableAllDisplays()
        print("已发送全屏恢复指令 (唤醒屏幕数: \(count))")
        return 0

    case "--on", "--off", "--toggle":
        guard let idx = args.firstIndex(of: firstFlag), idx + 1 < args.count else {
            fputs("错误: \(firstFlag) 需要提供目标参数（如 primary、builtin、all 或显示器 ID）。\n", stderr)
            return 1
        }
        let targetToken = args[idx + 1]
        if firstFlag == "--on" && targetToken.lowercased() == "all" {
            let count = manager.enableAllDisplays()
            print("已恢复开启所有屏幕 (唤醒屏幕数: \(count))")
            return 0
        }
        guard let targetID = resolveTarget(targetToken) else {
            fputs("错误: 未找到匹配的显示器 '\(targetToken)'。请运行 --list 查看可用屏幕。\n", stderr)
            return 1
        }

        let result: Result<Void, DisplayBridgeError>
        if firstFlag == "--on" {
            result = manager.setDisplay(targetID, enabled: true)
        } else if firstFlag == "--off" {
            result = manager.setDisplay(targetID, enabled: false)
        } else {
            result = manager.toggleDisplay(targetID)
        }

        switch result {
        case .success:
            print(manager.lastActionStatus)
            return 0
        case .failure(let err):
            fputs("错误: \(err.localizedDescription)\n", stderr)
            return 2
        }

    default:
        return nil
    }
}

let cliArgs = Array(CommandLine.arguments.dropFirst())
if let exitCode = MainActor.assumeIsolated({ runCLI(args: cliArgs) }) {
    exit(exitCode)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = AppDelegate()
    app.delegate = delegate
    withExtendedLifetime(delegate) {
        app.run()
    }
}
