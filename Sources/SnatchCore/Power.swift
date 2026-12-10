import Foundation
import IOKit.pwr_mgt

/// Keeps the Mac and its displays awake while recording. A display that sleeps mid-take stops screen capture,
/// and a sleeping display doesn't even appear in the display list, so a take could not start.
public final class PowerAssertion: @unchecked Sendable {
    private var ids: [IOPMAssertionID] = []

    public init(reason: String) {
        for type in [kIOPMAssertionTypePreventUserIdleDisplaySleep, kIOPMAssertionTypePreventUserIdleSystemSleep] {
            var id = IOPMAssertionID(0)
            if IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), reason as CFString, &id) == kIOReturnSuccess {
                ids.append(id)
            }
        }
    }

    public func release() {
        for id in ids { IOPMAssertionRelease(id) }
        ids = []
    }

    deinit { release() }

    private static let userActivity = Locked(IOPMAssertionID(0))

    /// Wakes sleeping displays (like touching the trackpad). Returns once they are back, or after `timeout`.
    @discardableResult
    public static func wakeDisplays(expecting count: Int = 1, timeout: Double = 3) async -> Bool {
        // One assertion for the life of the process: passing the previous id back renews it instead of making another.
        userActivity.mutate { id in _ = IOPMAssertionDeclareUserActivity("Snatch Cam starting a take" as CFString, kIOPMUserActiveLocal, &id) }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if SourceCatalog.displays().count >= count { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }
}

/// System sleep and wake, from IOKit on a dispatch queue. NSWorkspace's sleep notifications only arrive where there is
/// an AppKit run loop, so `snatch record` never saw them; this works in any process. A sleep is acknowledged only after
/// the handler has run, so a take's marker is on disk before the Mac goes down.
public final class SleepWatcher: @unchecked Sendable {
    public enum Event: Sendable, Equatable { case willSleep, didWake }

    // IOMessage.h builds these with a function-like macro, which Swift does not import.
    static let canSystemSleep: UInt32 = 0xE000_0270
    static let systemWillSleep: UInt32 = 0xE000_0280
    static let systemHasPoweredOn: UInt32 = 0xE000_0300

    private let handler: @Sendable (Event) -> Void
    private let queue = DispatchQueue(label: "snatch.sleep")
    private var port: IONotificationPortRef?
    private var notifier: io_object_t = 0
    private var root: io_connect_t = 0

    /// nil if the power notifications can't be registered for.
    public init?(_ handler: @escaping @Sendable (Event) -> Void) {
        self.handler = handler
        root = IORegisterForSystemPower(Unmanaged.passUnretained(self).toOpaque(), &port, { refcon, _, message, argument in
            guard let refcon else { return }
            Unmanaged<SleepWatcher>.fromOpaque(refcon).takeUnretainedValue().received(message, argument)
        }, &notifier)
        guard root != 0, let port else { return nil }
        IONotificationPortSetDispatchQueue(port, queue)
    }

    deinit {
        if notifier != 0 { IODeregisterForSystemPower(&notifier) }
        if let port { IONotificationPortDestroy(port) }
        if root != 0 { IOServiceClose(root) }
    }

    /// What a power message means for a take, if anything.
    static func event(for message: UInt32) -> Event? {
        switch message {
        case systemWillSleep: .willSleep
        case systemHasPoweredOn: .didWake
        default: nil
        }
    }

    private func received(_ message: UInt32, _ argument: UnsafeMutableRawPointer?) {
        if let e = Self.event(for: message) { handler(e) }
        // Unanswered, these hold the sleep up for 30 s. A take never vetoes it: the user (or the battery) decides.
        if message == Self.canSystemSleep || message == Self.systemWillSleep { IOAllowPowerChange(root, Int(bitPattern: argument)) }
    }
}
