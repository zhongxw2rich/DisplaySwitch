import AppKit
import Carbon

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

        let assignAppItem = NSMenuItem(
            title: "屏幕应用分配（全屏显示）...",
            action: #selector(handleOpenAppAssignment),
            keyEquivalent: ""
        )
        assignAppItem.target = self
        if let icon = NSImage(systemSymbolName: "rectangle.split.2x1", accessibilityDescription: nil) {
            icon.isTemplate = true
            assignAppItem.image = icon
        }
        menu.addItem(assignAppItem)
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

        // Quick Actions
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
    }

    // MARK: - Menu Actions

    @objc private func handleOpenControlPanel() {
        ControlPanelController.shared.showWindow()
    }

    @objc private func handleOpenAppAssignment() {
        AppAssignmentWindowController.shared.showWindow()
    }

    @objc private func handleToggleScreen(_ sender: NSMenuItem) {
        let displayID = CGDirectDisplayID(sender.tag)
        let res = manager.toggleDisplay(displayID)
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
