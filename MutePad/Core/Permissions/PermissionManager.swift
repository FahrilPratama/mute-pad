import AppKit
import ApplicationServices
import Combine
import CoreGraphics

/// Monitors and requests macOS Accessibility permission, and automatically clears
/// stale ad-hoc TCC entries when the app binary changes during upgrades.
@MainActor
final class PermissionManager: ObservableObject {
    @Published private(set) var isAccessibilityGranted: Bool = false
    @Published private(set) var isInputMonitoringGranted: Bool = false

    private static let lastExecutableSignatureKey = "MutePad.LastExecutableSignature"
    private var pollTimer: Timer?

    var allPermissionsGranted: Bool {
        isAccessibilityGranted && isInputMonitoringGranted
    }

    init() {
        refreshStatus()
    }

    deinit {
        pollTimer?.invalidate()
    }

    /// Detects when an ad-hoc signed app binary was updated/rebuilt and clears stale TCC
    /// entries (Accessibility, Input Monitoring) whose stored CDHash no longer matches,
    /// avoiding ghost toggles that look granted but do not apply to the new binary.
    func resetStalePermissionsIfBinaryChanged() {
        let currentSignature = executableSignature()
        let previousSignature = UserDefaults.standard.string(forKey: Self.lastExecutableSignatureKey)

        if !currentSignature.isEmpty {
            UserDefaults.standard.set(currentSignature, forKey: Self.lastExecutableSignatureKey)
        }

        guard let previousSignature,
              !currentSignature.isEmpty,
              previousSignature != currentSignature else {
            return
        }

        if !AXIsProcessTrusted(), !TrackpadBlocker.shared.isTapActive {
            resetTCCEntry(service: "Accessibility")
        }
        if !CGPreflightListenEventAccess(), !TrackpadBlocker.shared.isSeized {
            resetTCCEntry(service: "ListenEvent")
        }
        refreshStatus()
    }

    /// Re-evaluates Accessibility permission without emitting redundant Combine notifications.
    func refreshStatus() {
        let axGranted = AXIsProcessTrusted() || TrackpadBlocker.shared.isTapActive
        if isAccessibilityGranted != axGranted {
            isAccessibilityGranted = axGranted
        }
        let inputGranted = CGPreflightListenEventAccess() || TrackpadBlocker.shared.isSeized
        if isInputMonitoringGranted != inputGranted {
            isInputMonitoringGranted = inputGranted
        }
    }

    /// Starts periodic polling while Accessibility permission is missing so UI updates automatically once granted.
    func startPollingIfNeeded() {
        refreshStatus()
        guard !allPermissionsGranted else {
            stopPolling()
            return
        }
        guard pollTimer == nil else { return }

        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshStatus()
                if self.allPermissionsGranted {
                    self.stopPolling()
                }
            }
        }
    }

    func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    /// Prompts the system Accessibility dialog (which provides its own "Open System Settings" button).
    func requestAccessibilityPermission() {
        if !AXIsProcessTrusted() {
            resetTCCEntry(service: "Accessibility")
        }
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        startPollingIfNeeded()
    }

    /// Requests Input Monitoring permission and opens the corresponding System Settings
    /// pane: the TCC prompt alone does not reliably register ad-hoc builds, so the pane
    /// allows enabling MutePad manually when it is missing from the list.
    func requestInputMonitoringPermission() {
        if !CGPreflightListenEventAccess() {
            // Clear any stale entry first: a checked-but-outdated entry suppresses the
            // system prompt and can never be granted for the current binary until it is
            // removed and re-created.
            resetTCCEntry(service: "ListenEvent")
            _ = CGRequestListenEventAccess()
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
                NSWorkspace.shared.open(url)
            }
        }
        startPollingIfNeeded()
    }

    func resetTCCEntry(service: String) {
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        process.arguments = ["reset", service, bundleID]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            NSLog("MutePad: Failed to run tccutil reset: %@", error.localizedDescription)
        }
    }

    private func executableSignature() -> String {
        guard let executablePath = Bundle.main.executableURL?.path,
              let attrs = try? FileManager.default.attributesOfItem(atPath: executablePath) else {
            return ""
        }
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let modTime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        return "\(version)|\(size)|\(Int64(modTime))"
    }
}
