import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class AppAssignmentWindowController: NSObject, NSWindowDelegate {
    static let shared = AppAssignmentWindowController()

    private var window: NSWindow?

    private override init() {
        super.init()
    }

    func showWindow() {
        DisplayManager.shared.refreshDisplays()
        WindowLayoutManager.shared.refreshAccessibilityStatus()
        WindowLayoutManager.shared.refreshTargets()
        ScreenPreviewManager.shared.refreshPreviews()

        if window == nil {
            let contentView = AppAssignmentView()
            let hostingController = NSHostingController(rootView: contentView)
            if #available(macOS 13.0, *) {
                hostingController.sizingOptions = []
            }

            let activeVisible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
                ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            // ~4x area compared to original 740x520 (roughly 2x width x 2x height), clamped to 88% of current screen
            let targetWidth = min(max(activeVisible.width * 0.85, 960), 1440)
            let targetHeight = min(max(activeVisible.height * 0.85, 680), 980)

            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: targetWidth, height: targetHeight),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            win.minSize = NSSize(width: 720, height: 480)
            win.title = "DisplaySwitch — 屏幕应用分配"
            win.contentViewController = hostingController
            win.setContentSize(NSSize(width: targetWidth, height: targetHeight))
            win.isReleasedWhenClosed = false
            win.delegate = self
            win.center()
            self.window = win
        }

        guard let win = window else { return }

        if let activeScreen = NSScreen.main ?? NSScreen.screens.first {
            let visible = activeScreen.visibleFrame
            let clampedWidth = min(win.frame.size.width, visible.width * 0.92)
            let clampedHeight = min(win.frame.size.height, visible.height * 0.92)
            let x = visible.origin.x + (visible.width - clampedWidth) / 2.0
            let y = visible.origin.y + (visible.height - clampedHeight) / 2.0
            win.setFrame(NSRect(x: x, y: y, width: clampedWidth, height: clampedHeight), display: true)
        }

        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
        win.orderFrontRegardless()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        DisplayManager.shared.refreshDisplays()
        WindowLayoutManager.shared.refreshAccessibilityStatus()
        WindowLayoutManager.shared.refreshTargets()
        ScreenPreviewManager.shared.refreshPreviews()
    }
}

private struct AppAssignmentView: View {
    @ObservedObject private var displayManager = DisplayManager.shared
    @ObservedObject private var layoutManager = WindowLayoutManager.shared
    @ObservedObject private var previewManager = ScreenPreviewManager.shared

    /// Maps target `CGDirectDisplayID` -> assigned `AssignableTargetItem.id`.
    @State private var assignments: [CGDirectDisplayID: String] = [:]
    @State private var searchText: String = ""
    @State private var feedbackMessage: String = "将右侧应用或窗口拖到左侧屏幕卡片中，然后点击「应用」"
    @State private var feedbackIsError: Bool = false
    @State private var isApplying: Bool = false

    private var filteredTargets: [AssignableTargetItem] {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return layoutManager.targetItems }
        return layoutManager.targetItems.filter { item in
            item.appName.localizedCaseInsensitiveContains(trimmed) ||
            (item.windowTitle?.localizedCaseInsensitiveContains(trimmed) ?? false)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 12) {
                Image(systemName: "rectangle.split.2x1")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(.blue)

                VStack(alignment: .leading, spacing: 2) {
                    Text("屏幕应用分配（全屏显示）")
                        .font(.headline)
                    Text("支持多窗口/多实例（如多个 Chrome 窗口分别分配到不同屏幕），最近使用的排在顶部")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    refreshAll()
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .fixedSize(horizontal: false, vertical: true)

            // Accessibility Permission Banner
            if !layoutManager.isAccessibilityTrusted {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text("移动、全屏显示及识别多窗口（如多个 Chrome 窗口）需要「辅助功能」权限。")
                        .font(.caption)
                    Spacer()
                    Button("前往授权") {
                        layoutManager.requestAccessibilityPermission()
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.12))
            }

            Divider()

            // Main Two-Column Content: Left = Screens, Right = Open Apps & Windows
            HStack(spacing: 0) {
                // Left Column: Screens
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("屏幕列表")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(displayManager.displays.filter(\.isOnline).count) 块已开启")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)

                    if displayManager.displays.count <= 3 && !displayManager.displays.isEmpty {
                        VStack(spacing: 12) {
                            ForEach(displayManager.displays) { screen in
                                ScreenDropCard(
                                    screen: screen,
                                    assignedTarget: assignedTarget(for: screen.id),
                                    previewImage: previewManager.previews[screen.id],
                                    hasScreenRecordingPermission: previewManager.hasScreenRecordingPermission,
                                    fillVerticalSpace: true,
                                    onRequestPreviewPermission: {
                                        previewManager.requestScreenRecordingPermission()
                                    },
                                    onDropTargetID: { targetID in
                                        assign(targetID: targetID, to: screen.id)
                                    },
                                    onClear: {
                                        assignments.removeValue(forKey: screen.id)
                                    }
                                )
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 14)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ScrollView {
                            VStack(spacing: 12) {
                                ForEach(displayManager.displays) { screen in
                                    ScreenDropCard(
                                        screen: screen,
                                        assignedTarget: assignedTarget(for: screen.id),
                                        previewImage: previewManager.previews[screen.id],
                                        hasScreenRecordingPermission: previewManager.hasScreenRecordingPermission,
                                        fillVerticalSpace: false,
                                        onRequestPreviewPermission: {
                                            previewManager.requestScreenRecordingPermission()
                                        },
                                        onDropTargetID: { targetID in
                                            assign(targetID: targetID, to: screen.id)
                                        },
                                        onClear: {
                                            assignments.removeValue(forKey: screen.id)
                                        }
                                    )
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.bottom, 14)
                        }
                    }
                }
                .frame(minWidth: 320, maxWidth: .infinity)

                Divider()

                // Right Column: Running Apps / Windows
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("已打开的应用 / 窗口（最近使用优先）")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(layoutManager.targetItems.count) 项")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)

                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(.secondary)
                        TextField("搜索应用名或窗口标题...", text: $searchText)
                            .textFieldStyle(.plain)
                        if !searchText.isEmpty {
                            Button {
                                searchText = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color(NSColor.controlBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                    )
                    .padding(.horizontal, 16)

                    ScrollView {
                        LazyVStack(spacing: 6) {
                            if filteredTargets.isEmpty {
                                Text("没有匹配的已打开应用或窗口")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .center)
                                    .padding(.top, 30)
                            } else {
                                ForEach(filteredTargets) { item in
                                    DraggableTargetRow(
                                        item: item,
                                        assignedScreenName: assignedScreenName(for: item.id)
                                    )
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 14)
                    }
                }
                .frame(minWidth: 300, maxWidth: .infinity)
            }

            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .layoutPriority(1)

            Divider()

            // Footer Bar
            HStack(spacing: 12) {
                Image(systemName: feedbackIsError ? "exclamationmark.circle.fill" : "info.circle")
                    .foregroundStyle(feedbackIsError ? .orange : .secondary)

                Text(feedbackMessage)
                    .font(.callout)
                    .foregroundStyle(feedbackIsError ? .orange : .secondary)
                    .lineLimit(2)

                Spacer()

                Button("清空分配") {
                    assignments.removeAll()
                    feedbackIsError = false
                    feedbackMessage = "已清空屏幕应用分配"
                }
                .controlSize(.large)
                .disabled(assignments.isEmpty || isApplying)

                Button(isApplying ? "正在应用..." : "应用") {
                    applyCurrentAssignments()
                }
                .controlSize(.large)
                .buttonStyle(.borderedProminent)
                .disabled(assignments.isEmpty || isApplying)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            .background(Color(NSColor.windowBackgroundColor))
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            refreshAll()
        }
    }

    private func refreshAll() {
        displayManager.refreshDisplays()
        layoutManager.refreshAccessibilityStatus()
        layoutManager.refreshTargets()
        previewManager.refreshPreviews()

        let validTargetIDs = Set(layoutManager.targetItems.map(\.id))
        let validPIDs = Set(layoutManager.targetItems.map(\.pid))
        let onlineScreenIDs = Set(displayManager.displays.filter(\.isOnline).map(\.id))
        assignments = assignments.filter { displayID, targetID in
            guard onlineScreenIDs.contains(displayID) else { return false }
            if validTargetIDs.contains(targetID) { return true }
            if let parsed = WindowLayoutManager.parseTargetID(targetID), validPIDs.contains(parsed.pid) {
                return true
            }
            return false
        }
    }

    private func assign(targetID: String, to displayID: CGDirectDisplayID) {
        for (existingDisplayID, existingTargetID) in assignments where existingTargetID == targetID {
            assignments.removeValue(forKey: existingDisplayID)
        }
        assignments[displayID] = targetID

        let label = layoutManager.targetItems.first(where: { $0.id == targetID })?.displayLabel ?? "窗口"
        let screenName = displayManager.displays.first(where: { $0.id == displayID })?.titleText ?? "屏幕"
        feedbackIsError = false
        feedbackMessage = "已将「\(label)」分配到「\(screenName)」，点击「应用」生效"
    }

    private func assignedTarget(for displayID: CGDirectDisplayID) -> AssignableTargetItem? {
        guard let targetID = assignments[displayID] else { return nil }
        if let exact = layoutManager.targetItems.first(where: { $0.id == targetID }) {
            return exact
        }
        if let parsed = WindowLayoutManager.parseTargetID(targetID) {
            let samePIDItems = layoutManager.targetItems.filter { $0.pid == parsed.pid }
            if samePIDItems.count == 1 {
                return samePIDItems[0]
            }
            if let wid = parsed.windowID, let winMatch = samePIDItems.first(where: { $0.windowID == wid }) {
                return winMatch
            }
        }
        return nil
    }

    private func assignedScreenName(for targetID: String) -> String? {
        guard let pair = assignments.first(where: { $0.value == targetID }) else { return nil }
        return displayManager.displays.first(where: { $0.id == pair.key })?.titleText
    }

    private func applyCurrentAssignments() {
        layoutManager.refreshAccessibilityStatus()
        if !layoutManager.isAccessibilityTrusted {
            layoutManager.requestAccessibilityPermission()
            feedbackIsError = true
            feedbackMessage = "请先在系统设置中允许 DisplaySwitch 使用「辅助功能」权限，然后再次点击「应用」"
            return
        }

        isApplying = true
        feedbackIsError = false
        feedbackMessage = "正在调整窗口布局..."

        let currentAssignments = assignments
        Task { @MainActor in
            let result = await layoutManager.applyAssignments(currentAssignments)
            isApplying = false

            if result.failedMessages.isEmpty {
                feedbackIsError = false
                feedbackMessage = "已成功将 \(result.succeededCount) 个窗口在对应屏幕全屏显示"
            } else if result.succeededCount > 0 {
                feedbackIsError = true
                feedbackMessage = "已应用 \(result.succeededCount) 个；部分未成功：\(result.failedMessages.joined(separator: "；"))"
            } else {
                feedbackIsError = true
                feedbackMessage = result.failedMessages.joined(separator: "；")
            }

            if result.succeededCount > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                    previewManager.refreshPreviews()
                }
            }
        }
    }
}

private struct ScreenDropCard: View {
    let screen: DisplayItem
    let assignedTarget: AssignableTargetItem?
    let previewImage: NSImage?
    let hasScreenRecordingPermission: Bool
    let fillVerticalSpace: Bool
    let onRequestPreviewPermission: () -> Void
    let onDropTargetID: (String) -> Void
    let onClear: () -> Void

    @State private var isTargeted: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: screen.isBuiltin ? "laptopcomputer" : "display")
                    .font(.system(size: 18))
                    .foregroundStyle(screen.isOnline ? .blue : .secondary)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(screen.titleText)
                            .font(.system(size: 14, weight: .semibold))
                            .lineLimit(1)

                        Text(screen.isDesignatedPrimary ? "主屏" : "副屏")
                            .font(.system(size: 10, weight: .medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background((screen.isDesignatedPrimary ? Color.blue : Color.secondary).opacity(0.16))
                            .foregroundStyle(screen.isDesignatedPrimary ? .blue : .secondary)
                            .clipShape(Capsule())
                    }

                    HStack(spacing: 6) {
                        Text(screen.displayTypePrefix)
                        if let res = screen.resolutionText {
                            Text("· \(res)")
                        }
                        Text(screen.isOnline ? "· 已开启" : "· 已关闭")
                            .foregroundStyle(screen.isOnline ? .green : .secondary)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Spacer()

                if screen.isOnline && !hasScreenRecordingPermission {
                    Button {
                        onRequestPreviewPermission()
                    } label: {
                        Label("开启实时画面预览", systemImage: "eye")
                    }
                    .controlSize(.small)
                }
            }

            // Live Screen Preview + Drop Zone
            if !screen.isOnline {
                VStack(spacing: 6) {
                    Image(systemName: "moon.zzz")
                        .font(.system(size: 22))
                        .foregroundStyle(.secondary)
                    Text("屏幕当前已关闭，请先开启屏幕后再分配应用")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 90, maxHeight: fillVerticalSpace ? .infinity : nil, alignment: .center)
                .padding(.horizontal, 12)
                .background(Color.secondary.opacity(0.06))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else {
                ZStack {
                    // Background: Live monitor screenshot preview (or subtle drop-zone background)
                    if let previewImage {
                        GeometryReader { geo in
                            Image(nsImage: previewImage)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .frame(width: geo.size.width, height: geo.size.height)
                                .clipped()
                        }
                        .overlay(
                            Color.black.opacity(isTargeted ? 0.35 : (assignedTarget != nil ? 0.22 : 0.08))
                        )
                    } else {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(isTargeted ? Color.blue.opacity(0.12) : Color.primary.opacity(0.03))
                    }

                    // Foreground overlay: Assigned app pill OR drop hint
                    if let item = assignedTarget {
                        HStack(spacing: 12) {
                            Image(nsImage: item.icon)
                                .resizable()
                                .frame(width: 36, height: 36)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.primaryTitle)
                                    .font(.system(size: 14, weight: .semibold))
                                    .lineLimit(1)
                                if let sub = item.subtitle {
                                    Text(sub)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Text("点击「应用」后将在该屏幕全屏显示")
                                    .font(.caption2)
                                    .foregroundStyle(.blue)
                            }

                            Spacer()

                            Button {
                                onClear()
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 18))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("移除此屏幕的应用分配")
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(.ultraThinMaterial)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(Color.blue.opacity(0.55), lineWidth: 1)
                        )
                        .padding(14)
                    } else if isTargeted {
                        VStack(spacing: 8) {
                            Image(systemName: "arrow.down.doc.fill")
                                .font(.system(size: 26))
                                .foregroundStyle(.white)
                            Text("松开鼠标即可分配到此屏幕")
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(.white)
                        }
                        .padding(.horizontal, 18)
                        .padding(.vertical, 12)
                        .background(Color.blue.opacity(0.82))
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    } else if previewImage == nil {
                        VStack(spacing: 8) {
                            Image(systemName: "arrow.down.doc")
                                .font(.system(size: 24))
                                .foregroundStyle(.secondary)
                            Text("将右侧应用或窗口拖到这里")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        // Subtle bottom badge when preview is visible and nothing assigned yet
                        VStack {
                            Spacer()
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.down.doc")
                                Text("将右侧应用或窗口拖到此屏幕画面内")
                            }
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial)
                            .clipShape(Capsule())
                            .padding(.bottom, 10)
                        }
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 110, maxHeight: fillVerticalSpace ? .infinity : 190)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(
                            isTargeted ? Color.blue : (previewImage != nil ? Color.primary.opacity(0.18) : Color.secondary.opacity(0.35)),
                            style: StrokeStyle(
                                lineWidth: isTargeted ? 2.5 : 1,
                                dash: previewImage != nil && !isTargeted ? [] : [6, 5]
                            )
                        )
                )
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: fillVerticalSpace ? .infinity : nil, alignment: .topLeading)
        .background(Color(NSColor.controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(isTargeted ? Color.blue : Color.primary.opacity(0.08), lineWidth: isTargeted ? 2 : 1)
        )
        .opacity(screen.isOnline ? 1.0 : 0.65)
        .onDrop(of: [.plainText], isTargeted: $isTargeted) { providers in
            guard screen.isOnline, let provider = providers.first else { return false }
            provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, _ in
                let rawString: String?
                if let data = item as? Data {
                    rawString = String(data: data, encoding: .utf8)
                } else if let str = item as? String {
                    rawString = str
                } else if let nsStr = item as? NSString {
                    rawString = nsStr as String
                } else {
                    rawString = nil
                }

                if let targetID = rawString?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !targetID.isEmpty {
                    DispatchQueue.main.async {
                        onDropTargetID(targetID)
                    }
                }
            }
            return true
        }
    }
}

private struct DraggableTargetRow: View {
    let item: AssignableTargetItem
    let assignedScreenName: String?

    var body: some View {
        HStack(spacing: 10) {
            Image(nsImage: item.icon)
                .resizable()
                .frame(width: 24, height: 24)

            VStack(alignment: .leading, spacing: 1) {
                Text(item.primaryTitle)
                    .font(.system(size: 13))
                    .lineLimit(1)

                if let sub = item.subtitle {
                    Text(sub)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer()

            if let screenName = assignedScreenName {
                Text("→ \(screenName)")
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.blue.opacity(0.12))
                    .foregroundStyle(.blue)
                    .clipShape(Capsule())
                    .lineLimit(1)
            }

            Image(systemName: "line.3.horizontal")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color(NSColor.controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color.primary.opacity(0.07), lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onDrag {
            NSItemProvider(object: item.id as NSString)
        }
    }
}
