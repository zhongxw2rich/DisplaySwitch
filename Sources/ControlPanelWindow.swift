import AppKit
import SwiftUI
import ServiceManagement

@MainActor
final class ControlPanelController: NSObject, NSWindowDelegate {
    static let shared = ControlPanelController()

    private var window: NSWindow?

    private override init() {
        super.init()
    }

    func showWindow() {
        DisplayManager.shared.refreshDisplays()

        if window == nil {
            let contentView = ControlPanelView()
            let hostingController = NSHostingController(rootView: contentView)

            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 540, height: 520),
                styleMask: [.titled, .closable, .miniaturizable],
                backing: .buffered,
                defer: false
            )
            win.title = "DisplaySwitch — 屏幕开关与自动守护"
            win.contentViewController = hostingController
            win.isReleasedWhenClosed = false
            win.delegate = self
            win.center()
            self.window = win
        }

        guard let win = window else { return }

        // Center on the currently active main screen so it always appears right in front of the user
        if let activeScreen = NSScreen.main ?? NSScreen.screens.first {
            let visible = activeScreen.visibleFrame
            let winSize = win.frame.size
            let x = visible.origin.x + (visible.width - winSize.width) / 2.0
            let y = visible.origin.y + (visible.height - winSize.height) / 2.0
            win.setFrameOrigin(NSPoint(x: x, y: y))
        }

        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
        win.orderFrontRegardless()
    }

    func windowWillClose(_ notification: Notification) {
        // Keep running quietly in background / status bar when window closes
    }
}

private struct ControlPanelView: View {
    @ObservedObject private var manager = DisplayManager.shared
    @State private var alertMessage: String?
    @State private var launchAtLoginEnabled: Bool = {
        if #available(macOS 13.0, *) {
            return SMAppService.mainApp.status == .enabled
        }
        return false
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Header
            HStack(spacing: 12) {
                Image(systemName: "display.2")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(.blue)

                VStack(alignment: .leading, spacing: 2) {
                    Text("DisplaySwitch 屏幕控制面板")
                        .font(.headline)
                    Text("状态：\(manager.lastActionStatus)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    AppAssignmentWindowController.shared.showWindow()
                } label: {
                    Label("应用分配", systemImage: "rectangle.split.2x1")
                }
                .controlSize(.small)

                Button {
                    manager.refreshDisplays()
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                .controlSize(.small)
            }

            Divider()

            // Screens List
            VStack(alignment: .leading, spacing: 10) {
                Text("已识别的显示器")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)

                let activeCount = manager.displays.filter { $0.isOnline && $0.isActive }.count
                let clamshellClosed = manager.isClamshellClosed() == true

                ForEach(manager.displays) { screen in
                    let isOnlyActive = screen.isOnline && screen.isActive && activeCount <= 1

                    HStack(spacing: 12) {
                        Image(systemName: screen.isBuiltin ? "laptopcomputer" : "display")
                            .font(.system(size: 22))
                            .foregroundStyle(screen.isOnline ? .primary : .secondary)
                            .frame(width: 30)

                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(screen.isOnline ? Color.green : Color.gray.opacity(0.6))
                                    .frame(width: 8, height: 8)

                                Text(screen.titleText)
                                    .font(.system(size: 14, weight: .semibold))

                                Text(screen.isDesignatedPrimary ? "主屏" : "副屏")
                                    .font(.system(size: 11, weight: .medium))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(
                                        (screen.isDesignatedPrimary ? Color.blue : Color.secondary)
                                            .opacity(0.16)
                                    )
                                    .foregroundStyle(screen.isDesignatedPrimary ? .blue : .secondary)
                                    .clipShape(Capsule())
                            }

                            HStack(spacing: 8) {
                                Text(screen.displayTypePrefix)
                                if let res = screen.resolutionText {
                                    Text("· \(res)")
                                }
                                if screen.isOnline {
                                    Text(isOnlyActive ? "· 已开启（唯一亮屏受保护）" : "· 已开启")
                                        .foregroundStyle(.green)
                                } else if screen.isBuiltin && clamshellClosed {
                                    Text("· 已关闭（盒盖状态）")
                                        .foregroundStyle(.orange)
                                } else {
                                    Text("· 已关闭")
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }

                        Spacer()

                        if !screen.isDesignatedPrimary {
                            Button("设为主屏") {
                                manager.designatedPrimaryHardwareKey = screen.hardwareKey
                            }
                            .controlSize(.small)
                        }

                        Button(screen.isOnline ? "关闭屏幕" : "开启屏幕") {
                            let res = manager.toggleDisplay(screen.id)
                            if case .failure(let err) = res {
                                alertMessage = err.localizedDescription
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(screen.isOnline ? .orange : .blue)
                        .disabled(isOnlyActive)
                    }
                    .padding(12)
                    .background(Color(NSColor.controlBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                    )
                }
            }

            // Quick Actions
            HStack(spacing: 10) {
                Button {
                    let res = manager.useSecondaryOnly()
                    if case .failure(let err) = res {
                        alertMessage = err.localizedDescription
                    }
                } label: {
                    Label("仅使用副屏", systemImage: "display")
                        .frame(maxWidth: .infinity)
                }
                .disabled(manager.secondaryDisplays.isEmpty)

                Button {
                    let res = manager.usePrimaryOnly()
                    if case .failure(let err) = res {
                        alertMessage = err.localizedDescription
                    }
                } label: {
                    Label("仅使用主屏", systemImage: "laptopcomputer")
                        .frame(maxWidth: .infinity)
                }
                .disabled(manager.secondaryDisplays.isEmpty)

                Button {
                    _ = manager.enableAllDisplays()
                } label: {
                    Label("开启所有屏幕", systemImage: "sun.max")
                        .frame(maxWidth: .infinity)
                }
            }

            Divider()

            // Automation Rules
            VStack(alignment: .leading, spacing: 8) {
                Text("自动化守护与设置")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)

                Toggle(
                    "副屏断开连接时自动打开主屏（拔掉外接显示器自动点亮主屏）",
                    isOn: Binding(
                        get: { manager.autoOpenPrimaryOnSecondaryDisconnect },
                        set: { manager.autoOpenPrimaryOnSecondaryDisconnect = $0 }
                    )
                )

                Toggle(
                    "副屏接入连接时自动关闭主屏（连上外接显示器自动关闭主屏）",
                    isOn: Binding(
                        get: { manager.autoClosePrimaryOnSecondaryConnect },
                        set: { manager.autoClosePrimaryOnSecondaryConnect = $0 }
                    )
                )

                Toggle(
                    "退出软件时自动恢复开启所有已关闭屏幕",
                    isOn: Binding(
                        get: { manager.restoreAllOnQuit },
                        set: { manager.restoreAllOnQuit = $0 }
                    )
                )

                if #available(macOS 13.0, *) {
                    Toggle(
                        "开机自动启动（需将应用放入 /Applications 目录）",
                        isOn: Binding(
                            get: { launchAtLoginEnabled },
                            set: { newValue in
                                do {
                                    if newValue {
                                        try SMAppService.mainApp.register()
                                    } else {
                                        try SMAppService.mainApp.unregister()
                                    }
                                    launchAtLoginEnabled = (SMAppService.mainApp.status == .enabled)
                                } catch {
                                    alertMessage = "设置开机自启失败：请先将 DisplaySwitch.app 复制到 /Applications 目录后再开启。\n(\(error.localizedDescription))"
                                    launchAtLoginEnabled = (SMAppService.mainApp.status == .enabled)
                                }
                            }
                        )
                    )
                }
            }
            .font(.system(size: 13))

            Spacer(minLength: 4)

            // Footer & Quit
            HStack {
                Text("提示：关闭此窗口后程序仍在后台守护运行。按 ⌃⌥⌘O 呼出面板，按 ⌃⌥⌘R 急救亮起所有屏幕。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                Spacer()

                Button("彻底退出") {
                    NSApplication.shared.terminate(nil)
                }
                .controlSize(.small)
            }
        }
        .padding(20)
        .frame(width: 540)
        .alert("DisplaySwitch 提示", isPresented: Binding(
            get: { alertMessage != nil },
            set: { if !$0 { alertMessage = nil } }
        )) {
            Button("知道了", role: .cancel) { alertMessage = nil }
        } message: {
            Text(alertMessage ?? "")
        }
    }
}
