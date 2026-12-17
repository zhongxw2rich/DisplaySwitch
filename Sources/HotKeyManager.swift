import Foundation
import Carbon

/// Registers global keyboard shortcuts via Carbon HIToolbox (`RegisterEventHotKey`),
/// which works natively on macOS without requiring Accessibility / Input Monitoring permissions.
@MainActor
final class HotKeyManager {
    static let shared = HotKeyManager()

    private var eventHandlerRef: EventHandlerRef?
    private var restoreAllHotKeyRef: EventHotKeyRef?
    private var togglePrimaryHotKeyRef: EventHotKeyRef?
    private var openPanelHotKeyRef: EventHotKeyRef?

    private enum HotKeyID: UInt32 {
        case restoreAll = 1
        case togglePrimary = 2
        case openPanel = 3
    }

    private init() {}

    func registerDefaultHotKeys() {
        guard eventHandlerRef == nil else { return }

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, _ -> OSStatus in
                guard let event else { return noErr }
                var hotKeyID = EventHotKeyID()
                let err = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                if err == noErr {
                    let idValue = hotKeyID.id
                    DispatchQueue.main.async {
                        HotKeyManager.shared.handleHotKey(id: idValue)
                    }
                }
                return noErr
            },
            1,
            &eventType,
            nil,
            &eventHandlerRef
        )

        guard status == noErr else { return }

        let modifiers = UInt32(cmdKey | optionKey | controlKey)
        let signature = OSType(0x44535754) // 'DSWT'

        // ⌃⌥⌘R -> Restore / Enable All Displays (kVK_ANSI_R = 0x0F)
        let restoreID = EventHotKeyID(signature: signature, id: HotKeyID.restoreAll.rawValue)
        RegisterEventHotKey(
            UInt32(kVK_ANSI_R),
            modifiers,
            restoreID,
            GetApplicationEventTarget(),
            0,
            &restoreAllHotKeyRef
        )

        // ⌃⌥⌘P -> Toggle Primary Display (kVK_ANSI_P = 0x23)
        let togglePrimaryID = EventHotKeyID(signature: signature, id: HotKeyID.togglePrimary.rawValue)
        RegisterEventHotKey(
            UInt32(kVK_ANSI_P),
            modifiers,
            togglePrimaryID,
            GetApplicationEventTarget(),
            0,
            &togglePrimaryHotKeyRef
        )

        // ⌃⌥⌘O -> Open Control Panel Window (kVK_ANSI_O = 0x1F)
        let openPanelID = EventHotKeyID(signature: signature, id: HotKeyID.openPanel.rawValue)
        RegisterEventHotKey(
            UInt32(kVK_ANSI_O),
            modifiers,
            openPanelID,
            GetApplicationEventTarget(),
            0,
            &openPanelHotKeyRef
        )
    }

    private func handleHotKey(id: UInt32) {
        switch HotKeyID(rawValue: id) {
        case .restoreAll:
            _ = DisplayManager.shared.enableAllDisplays()
        case .togglePrimary:
            if let primary = DisplayManager.shared.primaryDisplay {
                _ = DisplayManager.shared.toggleDisplay(primary.id)
            }
        case .openPanel:
            ControlPanelController.shared.showWindow()
        case .none:
            break
        }
    }
}
