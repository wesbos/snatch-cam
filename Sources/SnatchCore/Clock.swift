import CoreMedia
import Foundation

/// Every sample in a take is timestamped on the host clock (mach absolute time).
public enum HostClock {
    public static let clock: CMClock = CMClockGetHostTimeClock()
    public static func now() -> CMTime { CMClockGetTime(clock) }
    public static func fromHostTime(_ t: UInt64) -> CMTime { CMClockMakeHostTimeFromSystemUnits(t) }
}

/// A take's master start time, as host time and as wall-clock time of day (for timecode).
public struct TakeOrigin: Sendable {
    public let host: CMTime
    public let wall: Date

    public static func now() -> TakeOrigin { TakeOrigin(host: HostClock.now(), wall: Date()) }

    /// Seconds since local midnight at the take's start.
    public var secondsSinceMidnight: Double {
        let cal = Calendar.current
        return wall.timeIntervalSince(cal.startOfDay(for: wall))
    }

    /// Non-drop-frame timecode string at the given integer rate.
    public func timecodeString(fps: Int) -> String {
        let total = Int((secondsSinceMidnight * Double(fps)).rounded(.down))
        let f = total % fps, s = (total / fps) % 60, m = (total / fps / 60) % 60, h = (total / fps / 3600) % 24
        return String(format: "%02d:%02d:%02d:%02d", h, m, s, f)
    }
}

/// Measures how far an audio device's sample clock drifts from the host clock.
public struct AudioClockStats: Codable, Sendable {
    public var sampleRate: Double = 0
    public var samples: Int64 = 0
    public var firstHostSeconds: Double?
    public var lastHostEndSeconds: Double = 0

    mutating func record(pts: CMTime, frames: Int, sampleRate sr: Double) {
        sampleRate = sr
        let start = pts.seconds
        if firstHostSeconds == nil { firstHostSeconds = start }
        samples += Int64(frames)
        lastHostEndSeconds = start + Double(frames) / sr
    }

    /// Positive ppm: the device delivered more samples than host time elapsed (its clock runs fast).
    public var driftPPM: Double? {
        guard let first = firstHostSeconds, sampleRate > 0 else { return nil }
        let hostElapsed = lastHostEndSeconds - first
        guard hostElapsed > 1 else { return nil }
        let audioElapsed = Double(samples) / sampleRate
        return (audioElapsed - hostElapsed) / hostElapsed * 1_000_000
    }
}
