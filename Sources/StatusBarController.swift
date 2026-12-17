import AppKit
import Carbon
import ServiceManagement

@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    private let manager = DisplayManager.shared

    override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu

        updateStatusBarIcon()
        rebuildMenu()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDisplaysUpdated),
            name: DisplayManager.displaysDidUpdateNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDisplaysUpdated),
            name: DisplayManager.statusMessageNotification,
            object: nil
        )
    }

    @objc private func handleDisplaysUpdated() {
        updateStatusBarIcon()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        manager.refreshDisplays()
        updateStatusBarIcon()
        rebuildMenu()
    }

    private func updateStatusBarIcon() {
        guard let button = statusItem.button else { return }
        let total = manager.displays.count
        let symbolName = total > 1 ? "display.2" : "display"

        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "DisplaySwitch") {
            let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
            let configured = img.withSymbolConfiguration(config) ?? img
            configured.isTemplate = true
            button.image = configured
            button.title = ""
        } else {
            button.title = "🖥"
        }
        button.toolTip = "DisplaySwitch — 屏幕独立开关与自动守护"
    }

    private func rebuildMenu() {
        menu.removeAllItems()

        let openPanelItem = NSMenuItem(
            title: "打开屏幕控制面板...",
            action: #selector(handleOpenControlPanel),
            keyEquivalent: "o"
        )
        openPanelItem.keyEquivalentModifierMask = [.control, .option, .command]
        openPanelItem.target = self
        if let icon = NSImage(systemSymbolName: "macwindow", accessibilityDescription: nil) {
            icon.isTemplate = true
            openPanelItem.image = icon
        }
        menu.addItem(openPanelItem)
        menu.addItem(.separator())

        // Title header
        let headerItem = NSMenuItem(title: "屏幕列表（点击切换开/关）", action: nil, keyEquivalent: "")
        headerItem.isEnabled = false
        menu.addItem(headerItem)

        let screens = manager.displays
        let activeCount = screens.filter { $0.isOnline && $0.isActive }.count
        let clamshellClosed = manager.isClamshellClosed() == true

        if screens.isEmpty {
            let emptyItem = NSMenuItem(title: "未检测到显示器", action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            menu.addItem(emptyItem)
        } else {
            for screen in screens {
                let isOnlyActive = screen.isOnline && screen.isActive && activeCount <= 1
                var tags: [String] = []
                if screen.isDesignatedPrimary {
                    tags.append("主屏")
                } else {
                    tags.append("副屏")
                }
                if let res = screen.resolutionText {
                    tags.append(res)
                }

                let stateLabel: String
                if screen.isOnline {
                    stateLabel = isOnlyActive ? "已开启 · 唯一亮屏保护" : "已开启（点击关闭）"
                } else if screen.isBuiltin && clamshellClosed {
                    stateLabel = "已关闭 · 盒盖状态（点击开启）"
                } else {
                    stateLabel = "已关闭（点击开启）"
                }

                let tagStr = tags.isEmpty ? "" : " [\(tags.joined(separator: " · "))]"
                let title = "\(screen.titleText)\(tagStr) — \(stateLabel)"

                let item = NSMenuItem(
                    title: title,
                    action: #selector(handleToggleScreen(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.tag = Int(screen.id)
                item.state = screen.isOnline ? .on : .off

                let symbolName = screen.isBuiltin ? "laptopcomputer" : "display"
                if let icon = NSImage(systemSymbolName: symbolName, accessibilityDescription: screen.titleText) {
                    icon.isTemplate = true
                    item.image = icon
                }
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())

        // Quick Scene Actions
        let hasSecondary = !manager.secondaryDisplays.isEmpty

        let secOnlyItem = NSMenuItem(
            title: "仅使用副屏（关闭主屏）",
            action: #selector(handleUseSecondaryOnly),
            keyEquivalent: ""
        )
        secOnlyItem.target = self
        secOnlyItem.isEnabled = hasSecondary
        if let icon = NSImage(systemSymbolName: "display", accessibilityDescription: nil) {
            icon.isTemplate = true
            secOnlyItem.image = icon
        }
        menu.addItem(secOnlyItem)

        let priOnlyItem = NSMenuItem(
            title: "仅使用主屏（关闭所有副屏）",
            action: #selector(handleUsePrimaryOnly),
            keyEquivalent: ""
        )
        priOnlyItem.target = self
        priOnlyItem.isEnabled = hasSecondary
        if let icon = NSImage(systemSymbolName: "laptopcomputer", accessibilityDescription: nil) {
            icon.isTemplate = true
            priOnlyItem.image = icon
        }
        menu.addItem(priOnlyItem)

        let togglePriItem = NSMenuItem(
            title: "快速切换主屏开/关",
            action: #selector(handleTogglePrimary),
            keyEquivalent: "p"
        )
        togglePriItem.keyEquivalentModifierMask = [.control, .option, .command]
        togglePriItem.target = self
        togglePriItem.isEnabled = manager.primaryDisplay != nil
        if let icon = NSImage(systemSymbolName: "power", accessibilityDescription: nil) {
            icon.isTemplate = true
            togglePriItem.image = icon
        }
        menu.addItem(togglePriItem)

        let restoreAllItem = NSMenuItem(
            title: "恢复开启所有屏幕（防黑屏急救）",
            action: #selector(handleEnableAll),
            keyEquivalent: "r"
        )
        restoreAllItem.keyEquivalentModifierMask = [.control, .option, .command]
        restoreAllItem.target = self
        if let icon = NSImage(systemSymbolName: "sun.max", accessibilityDescription: nil) {
            icon.isTemplate = true
            restoreAllItem.image = icon
        }
        menu.addItem(restoreAllItem)

        menu.addItem(.separator())

        // Automation Rules Section
        let rulesHeader = NSMenuItem(title: "自动化规则", action: nil, keyEquivalent: "")
        rulesHeader.isEnabled = false
        menu.addItem(rulesHeader)

        let autoOpenItem = NSMenuItem(
            title: "副屏断开连接时自动打开主屏",
            action: #selector(handleToggleAutoOpenPrimary),
            keyEquivalent: ""
        )
        autoOpenItem.target = self
        autoOpenItem.state = manager.autoOpenPrimaryOnSecondaryDisconnect ? .on : .off
        menu.addItem(autoOpenItem)

        let autoCloseItem = NSMenuItem(
            title: "副屏接入连接时自动关闭主屏",
            action: #selector(handleToggleAutoClosePrimary),
            keyEquivalent: ""
        )
        autoCloseItem.target = self
        autoCloseItem.state = manager.autoClosePrimaryOnSecondaryConnect ? .on : .off
        menu.addItem(autoCloseItem)

        let restoreQuitItem = NSMenuItem(
            title: "退出软件时自动恢复所有已关闭屏幕",
            action: #selector(handleToggleRestoreOnQuit),
            keyEquivalent: ""
        )
        restoreQuitItem.target = self
        restoreQuitItem.state = manager.restoreAllOnQuit ? .on : .off
        menu.addItem(restoreQuitItem)

        // Primary Display Selector Submenu
        let primarySubmenuItem = NSMenuItem(title: "指定主屏（守护目标）", action: nil, keyEquivalent: "")
        let primarySubmenu = NSMenu()
        primarySubmenu.autoenablesItems = false

        let autoPrimaryItem = NSMenuItem(
            title: "自动（默认内置屏幕）",
            action: #selector(handleSelectPrimaryKey(_:)),
            keyEquivalent: ""
        )
        autoPrimaryItem.target = self
        autoPrimaryItem.representedObject = ""
        let currentPrefKey = manager.designatedPrimaryHardwareKey ?? ""
        autoPrimaryItem.state = currentPrefKey.isEmpty ? .on : .off
        primarySubmenu.addItem(autoPrimaryItem)
        primarySubmenu.addItem(.separator())

        for screen in screens {
            let choice = NSMenuItem(
                title: "\(screen.titleText) (\(screen.displayTypePrefix))",
                action: #selector(handleSelectPrimaryKey(_:)),
                keyEquivalent: ""
            )
            choice.target = self
            choice.representedObject = screen.hardwareKey
            choice.state = (currentPrefKey == screen.hardwareKey) ? .on : .off
            primarySubmenu.addItem(choice)
        }
        primarySubmenuItem.submenu = primarySubmenu
        menu.addItem(primarySubmenuItem)

        // Launch at Login
        if #available(macOS 13.0, *) {
            let loginItem = NSMenuItem(
                title: "开机自动启动",
                action: #selector(handleToggleLaunchAtLogin),
                keyEquivalent: ""
            )
            loginItem.target = self
            loginItem.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
            menu.addItem(loginItem)
        }

        menu.addItem(.separator())

        // Status & Quit
        let statusLine = NSMenuItem(
            title: "状态：\(manager.lastActionStatus)",
            action: nil,
            keyEquivalent: ""
        )
        statusLine.isEnabled = false
        menu.addItem(statusLine)

        let refreshItem = NSMenuItem(
            title: "刷新显示器列表",
            action: #selector(handleManualRefresh),
            keyEquivalent: ""
        )
        refreshItem.target = self
        menu.addItem(refreshItem)

        let quitItem = NSMenuItem(
            title: "退出 DisplaySwitch",
            action: #selector(handleQuit),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)
    }

    // MARK: - Menu Actions

    @objc private func handleOpenControlPanel() {
        ControlPanelController.shared.showWindow()
    }

    @objc private func handleToggleScreen(_ sender: NSMenuItem) {
        let displayID = CGDirectDisplayID(sender.tag)
        let res = manager.toggleDisplay(displayID)
        if case .failure(let err) = res {
            showErrorAlert(err.localizedDescription)
        }
    }

    @objc private func handleUseSecondaryOnly() {
        let res = manager.useSecondaryOnly()
        if case .failure(let err) = res {
            showErrorAlert(err.localizedDescription)
        }
    }

    @objc private func handleUsePrimaryOnly() {
        let res = manager.usePrimaryOnly()
        if case .failure(let err) = res {
            showErrorAlert(err.localizedDescription)
        }
    }

    @objc private func handleTogglePrimary() {
        guard let primary = manager.primaryDisplay else { return }
        let res = manager.toggleDisplay(primary.id)
        if case .failure(let err) = res {
            showErrorAlert(err.localizedDescription)
        }
    }

    @objc private func handleEnableAll() {
        _ = manager.enableAllDisplays()
    }

    @objc private func handleToggleAutoOpenPrimary() {
        manager.autoOpenPrimaryOnSecondaryDisconnect.toggle()
    }

    @objc private func handleToggleAutoClosePrimary() {
        manager.autoClosePrimaryOnSecondaryConnect.toggle()
    }

    @objc private func handleToggleRestoreOnQuit() {
        manager.restoreAllOnQuit.toggle()
    }

    @objc private func handleSelectPrimaryKey(_ sender: NSMenuItem) {
        let key = (sender.representedObject as? String) ?? ""
        manager.designatedPrimaryHardwareKey = key.isEmpty ? nil : key
    }

    @objc private func handleToggleLaunchAtLogin() {
        guard #available(macOS 13.0, *) else { return }
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            showErrorAlert("设置开机自启失败：请先将 DisplaySwitch.app 移动到 /Applications（应用程序）目录后再试。\n(\(error.localizedDescription))")
        }
    }

    @objc private func handleManualRefresh() {
        manager.refreshDisplays()
    }

    @objc private func handleQuit() {
        NSApplication.shared.terminate(nil)
    }

    private func showErrorAlert(_ message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "DisplaySwitch 提示"
        alert.informativeText = message
        alert.addButton(withTitle: "知道了")
        alert.runModal()
    }
}
