import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit

@MainActor
final class ScreenPreviewManager: ObservableObject {
    static let shared = ScreenPreviewManager()

    @Published private(set) var previews: [CGDirectDisplayID: NSImage] = [:]
    @Published private(set) var hasScreenRecordingPermission: Bool = CGPreflightScreenCaptureAccess()
    @Published private(set) var isCapturing: Bool = false

    private var captureTask: Task<Void, Never>?

    private init() {}

    func refreshPermissionStatus() {
        hasScreenRecordingPermission = CGPreflightScreenCaptureAccess()
    }

    func requestScreenRecordingPermission() {
        _ = CGRequestScreenCaptureAccess()
        refreshPermissionStatus()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    func refreshPreviews() {
        refreshPermissionStatus()
        guard hasScreenRecordingPermission else {
            return
        }

        captureTask?.cancel()
        captureTask = Task { [weak self] in
            guard let self else { return }
            self.isCapturing = true
            defer { self.isCapturing = false }

            if #available(macOS 14.0, *) {
                await self.captureWithScreenCaptureKit()
            }
        }
    }

    @available(macOS 14.0, *)
    private func captureWithScreenCaptureKit() async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: true
            )
            if Task.isCancelled { return }

            let myPID = ProcessInfo.processInfo.processIdentifier
            let excludedApps = content.applications.filter { $0.processID == myPID }

            var captured: [CGDirectDisplayID: NSImage] = [:]

            for scDisplay in content.displays {
                if Task.isCancelled { return }

                let filter = SCContentFilter(
                    display: scDisplay,
                    excludingApplications: excludedApps,
                    exceptingWindows: []
                )

                let width = max(scDisplay.width, 1)
                let height = max(scDisplay.height, 1)
                let targetWidth = min(width, 720)
                let targetHeight = max(Int(Double(targetWidth) * Double(height) / Double(width)), 1)

                let config = SCStreamConfiguration()
                config.width = targetWidth
                config.height = targetHeight
                config.showsCursor = false
                config.capturesAudio = false

                if let cgImage = try? await SCScreenshotManager.captureImage(
                    contentFilter: filter,
                    configuration: config
                ) {
                    captured[scDisplay.displayID] = NSImage(
                        cgImage: cgImage,
                        size: NSSize(width: cgImage.width, height: cgImage.height)
                    )
                }
            }

            if !Task.isCancelled {
                self.previews = captured
            }
        } catch {
            // Permission may have been revoked or display temporarily transitioning
            self.refreshPermissionStatus()
        }
    }
}
