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
