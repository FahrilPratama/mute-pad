import CoreGraphics
import Foundation
import IOKit
import IOKit.hid
import os

/// Intercepts built-in trackpad pointer, click, drag, and scroll events exclusively at
/// `.cghidEventTap` using zero-allocation `CGEventField` inspection and real-time finger
/// contact state from `TrackpadTouchMonitor`, while keeping external mouse input stutter-free.
final class TrackpadBlocker {
    static let shared = TrackpadBlocker()

    struct Diagnostics {
        let tapCreationFailed: Bool
        let blockedEventCount: Int
    }

    private static let escapeKeyCode: Int64 = 53
    private static let gestureEventTypeRaw: UInt32 = 29
    private static let fluidGestureEventTypeRaw: UInt32 = 31
    private static let senderIDField = CGEventField(rawValue: 87)!
    private static let selfPID = Int64(ProcessInfo.processInfo.processIdentifier)

    private struct ConfigSnapshot {
        var isLocked: Bool = false
        var isSeized: Bool = false
        var tapCreationFailed: Bool = false
        var blockedEventCount: Int = 0
        var lastAllowedCursorPosition: CGPoint?
        var builtInTrackpadSenderIDs: Set<UInt64> = []
        var warpPending: Bool = false
    }

    private var configLock = os_unfair_lock_s()
    private var config = ConfigSnapshot()
    private let warpQueue = DispatchQueue(label: "MutePad.AnchorWarp", qos: .userInteractive)

    /// Tracks recent Escape key presses for the 3x-in-1s emergency unlock fail-safe.
    private var escapePressTimestamps: [CFAbsoluteTime] = []

    private var seizerManagers: [IOHIDManager] = []
    private var seizeRetryCount = 0
    private(set) var seizeStatusDetail: String = ""
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    var onTapCreationFailed: (() -> Void)?
    var onEmergencyUnlock: (() -> Void)?

    var isSeized: Bool {
        os_unfair_lock_lock(&configLock)
        let seized = config.isSeized
        os_unfair_lock_unlock(&configLock)
        return seized
    }

    var isTapActive: Bool {
        os_unfair_lock_lock(&configLock)
        let active = (eventTap != nil) && !config.tapCreationFailed
        os_unfair_lock_unlock(&configLock)
        return active
    }

    deinit {
        stop()
    }

    func diagnosticsSnapshot() -> Diagnostics {
        os_unfair_lock_lock(&configLock)
        let snapshot = Diagnostics(
            tapCreationFailed: config.tapCreationFailed,
            blockedEventCount: config.blockedEventCount
        )
        os_unfair_lock_unlock(&configLock)
        return snapshot
    }

    func updateBuiltInTrackpadSenderIDs(_ ids: Set<UInt64>) {
        os_unfair_lock_lock(&configLock)
        config.builtInTrackpadSenderIDs = ids
        os_unfair_lock_unlock(&configLock)
    }

    func updateState(isLocked: Bool) {
        os_unfair_lock_lock(&configLock)
        config.isLocked = isLocked
        if !isLocked {
            escapePressTimestamps.removeAll()
        }
        os_unfair_lock_unlock(&configLock)

        if isLocked {
            // Seize the built-in trackpad HID interface so touch input dies at the source.
            // Fall back to the event-tap path only when seizing is not possible.
            if !startSeize() {
                TrackpadTouchMonitor.shared.start()
            }
            ensureTapStarted()
        } else {
            stop()
        }
    }

    func ensureTapStarted() {
        guard eventTap == nil else {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return
        }

        let interceptedEvents: [CGEventType] = [
            .leftMouseDown,
            .leftMouseUp,
            .rightMouseDown,
            .rightMouseUp,
            .otherMouseDown,
            .otherMouseUp,
            .mouseMoved,
            .leftMouseDragged,
            .rightMouseDragged,
            .otherMouseDragged,
            .scrollWheel,
            .keyDown
        ]

        var eventMask: CGEventMask = interceptedEvents.reduce(0) { mask, type in
            mask | (1 << type.rawValue)
        }
        eventMask |= (1 << Self.gestureEventTypeRaw)
        eventMask |= (1 << Self.fluidGestureEventTypeRaw)

        let userInfo = Unmanaged.passUnretained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: { proxy, type, event, refcon -> Unmanaged<CGEvent>? in
                guard let refcon else {
                    return Unmanaged.passUnretained(event)
                }
                let blocker = Unmanaged<TrackpadBlocker>.fromOpaque(refcon).takeUnretainedValue()
                return blocker.handleEvent(proxy: proxy, type: type, event: event)
            },
            userInfo: userInfo
        ) else {
            os_unfair_lock_lock(&configLock)
            config.tapCreationFailed = true
            os_unfair_lock_unlock(&configLock)
            NSLog("MutePad: CGEvent.tapCreate(.cghidEventTap) returned nil.")
            DispatchQueue.main.async {
                self.onTapCreationFailed?()
            }
            return
        }

        os_unfair_lock_lock(&configLock)
        config.tapCreationFailed = false
        os_unfair_lock_unlock(&configLock)

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        eventTap = tap
        runLoopSource = source
    }

    /// Seizes the built-in trackpad HID interfaces at the source (kIOHIDOptionsTypeSeizeDevice)
    /// so touch movement, clicks, scrolls, and gestures never reach the system. Matching is by
    /// internal transport and HID usage - never by VendorID, which some models report as 0 for
    /// internal devices - and keyboard interfaces are excluded by usage so typing keeps working.
    /// Requires the Input Monitoring permission; when unavailable the event-tap fallback keeps
    /// the trackpad muted at the cost of possible mouse stutter. Returns true when at least one
    /// group is seized.
    @discardableResult
    private func startSeize() -> Bool {
        guard seizerManagers.isEmpty else { return true }
        // Seizing HID interfaces requires Input Monitoring. Ask once (the system shows the
        // prompt); until it is granted the event-tap fallback keeps the trackpad muted.
        if !CGPreflightListenEventAccess() {
            CGRequestListenEventAccess()
        }
        let pointerPairs: [[String: Any]] = (1...4).map { usage in
            [kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop, kIOHIDDeviceUsageKey: usage]
        } + (1...16).map { usage in
            [kIOHIDDeviceUsagePageKey: 0x0D, kIOHIDDeviceUsageKey: usage]
        }
        var details: [String] = []
        for transport in ["SPI", "FIFO"] {
            seize(match: [
                kIOHIDTransportKey: transport,
                kIOHIDDeviceUsagePairsKey: pointerPairs
            ], label: "ptr-" + transport, details: &details)
            seize(match: [
                kIOHIDTransportKey: transport,
                kIOHIDPrimaryUsagePageKey: 0xFF00
            ], label: "vnd-" + transport, details: &details)
        }
        seize(match: [
            kIOHIDBuiltInKey: true,
            kIOHIDDeviceUsagePairsKey: pointerPairs
        ], label: "ptr-builtin", details: &details)
        seize(match: [
            kIOHIDBuiltInKey: true,
            kIOHIDPrimaryUsagePageKey: 0xFF00
        ], label: "vnd-builtin", details: &details)
        let seized = !seizerManagers.isEmpty
        os_unfair_lock_lock(&configLock)
        config.isSeized = seized
        os_unfair_lock_unlock(&configLock)
        seizeStatusDetail = seized ? details.joined(separator: " ") : "no match [" + details.joined(separator: " ") + "]"
        if !seized {
            scheduleSeizeRetry()
        }
        return seized
    }

    /// Opens one seize manager for the given device matching and keeps it alive so the
    /// exclusive HID hold persists until stopSeize().
    private func seize(match: [String: Any], label: String, details: inout [String]) {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(manager, match as CFDictionary)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        let result = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
        if result == kIOReturnSuccess, let devices = IOHIDManagerCopyDevices(manager), CFSetGetCount(devices) > 0 {
            let count = CFSetGetCount(devices)
            NSLog("MutePad: seized %d trackpad interface(s) [%@]", count, label)
            seizerManagers.append(manager)
            details.append(label + "=" + String(count))
        } else {
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            NSLog("MutePad: trackpad HID seize unavailable [%@] status %d", label, result)
            details.append(label + "=0x" + String(UInt32(bitPattern: result), radix: 16))
        }
    }

    /// Retries a failed seize shortly after lock: on some machines HID enumeration
    /// completes a moment after the manager is opened.
    private func scheduleSeizeRetry() {
        guard seizeRetryCount < 3 else { return }
        seizeRetryCount += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            _ = self.startSeize()
        }
    }

    /// Re-attempts the HID seize when the trackpad is locked but seizing did not
    /// succeed yet (for example right after Input Monitoring has been granted).
    func retrySeizeIfNeeded() {
        os_unfair_lock_lock(&configLock)
        let isLocked = config.isLocked
        os_unfair_lock_unlock(&configLock)
        if isLocked {
            startSeize()
        }
    }

    private func stopSeize() {
        for manager in seizerManagers {
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        }
        seizerManagers.removeAll()
        seizeRetryCount = 0
        seizeStatusDetail = ""
        os_unfair_lock_lock(&configLock)
        config.isSeized = false
        os_unfair_lock_unlock(&configLock)
    }

    func stop() {
        stopSeize()
        TrackpadTouchMonitor.shared.stop()

        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            eventTap = nil
        }
    }

    // MARK: - Event Tap Callback

    private func handleEvent(
        proxy: CGEventTapProxy,
        type: CGEventType,
        event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        // Passive Escape (keyCode 53) emergency unlock: 3 presses within 1 second.
        if type == .keyDown {
            handlePassiveKeyDown(event)
            return Unmanaged.passUnretained(event)
        }

        os_unfair_lock_lock(&configLock)
        let isLocked = config.isLocked
        let isSeized = config.isSeized
        let lastAllowedPos = config.lastAllowedCursorPosition
        let senderID = UInt64(bitPattern: event.getIntegerValueField(Self.senderIDField))
        let hasSenderIDFilter = !config.builtInTrackpadSenderIDs.isEmpty && senderID != 0
        let isBuiltInSender = hasSenderIDFilter && config.builtInTrackpadSenderIDs.contains(senderID)
        if !isLocked {
            config.lastAllowedCursorPosition = event.location
        }
        os_unfair_lock_unlock(&configLock)

        guard isLocked else {
            return Unmanaged.passUnretained(event)
        }

        // Zero-allocation fast-path for driver-injected events (e.g. Logi Options+),
        // excluding MutePad's own CGWarpMouseCursorPosition events.
        let sourcePID = event.getIntegerValueField(.eventSourceUnixProcessID)
        if sourcePID > 0 && sourcePID != Self.selfPID {
            os_unfair_lock_lock(&configLock)
            config.lastAllowedCursorPosition = event.location
            os_unfair_lock_unlock(&configLock)
            return Unmanaged.passUnretained(event)
        }

        // Distinguish built-in trackpad events via CGEventField(87) when available so resting
        // a palm on the trackpad while typing never blocks external mouse input; fall back to
        // MultitouchSupport contact state if senderID metadata is unavailable.
        let isFromBuiltInTrackpad: Bool
        if hasSenderIDFilter {
            isFromBuiltInTrackpad = isBuiltInSender
        } else {
            isFromBuiltInTrackpad = TrackpadTouchMonitor.shared.currentTouchState().isTrackpadTouched
        }

        guard isFromBuiltInTrackpad else {
            os_unfair_lock_lock(&configLock)
            config.lastAllowedCursorPosition = event.location
            os_unfair_lock_unlock(&configLock)
            return Unmanaged.passUnretained(event)
        }

        os_unfair_lock_lock(&configLock)
        config.blockedEventCount += 1
        os_unfair_lock_unlock(&configLock)

        // Movement events move the cursor before this tap can drop them, so the cursor
        // must be pulled back to the last allowed position. The warp must not run inside
        // this callback: CGWarpMouseCursorPosition interleaved with event delivery resets
        // the HID system pending deltas and freezes or stutters a moving mouse. Run the
        // warp asynchronously on a dedicated queue instead, coalesced to one pending warp
        // that always targets the latest allowed cursor position. Clicks and scroll events
        // never move the cursor and need no correction.
        let isMovementEvent = (type == .mouseMoved || type == .leftMouseDragged ||
                               type == .rightMouseDragged || type == .otherMouseDragged)
        if isMovementEvent {
            os_unfair_lock_lock(&configLock)
            let scheduleWarp = !config.warpPending
            if scheduleWarp { config.warpPending = true }
            os_unfair_lock_unlock(&configLock)
            if scheduleWarp {
                warpQueue.async { [self] in
                    os_unfair_lock_lock(&configLock)
                    let target = config.lastAllowedCursorPosition
                    config.warpPending = false
                    os_unfair_lock_unlock(&configLock)
                    if let target {
                        CGWarpMouseCursorPosition(target)
                    }
                }
            }
        }
        return nil
    }

    private func handlePassiveKeyDown(_ event: CGEvent) {
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        guard keyCode == Self.escapeKeyCode else { return }

        let isAutoRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        guard !isAutoRepeat else { return }

        let now = CFAbsoluteTimeGetCurrent()
        var shouldEmergencyUnlock = false

        os_unfair_lock_lock(&configLock)
        if config.isLocked {
            escapePressTimestamps.append(now)
            escapePressTimestamps.removeAll { now - $0 > 1.0 }
            if escapePressTimestamps.count >= 3 {
                escapePressTimestamps.removeAll()
                config.isLocked = false
                shouldEmergencyUnlock = true
            }
        }
        os_unfair_lock_unlock(&configLock)

        if shouldEmergencyUnlock {
            DispatchQueue.main.async {
                self.onEmergencyUnlock?()
            }
        }
    }
}
