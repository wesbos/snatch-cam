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

    /// Seconds since local midnight at the take's start, as the clock reads: on the day the clocks change, 10:00 is
    /// 10 hours in, not the 9 or 11 that have passed since midnight.
    public var secondsSinceMidnight: Double { secondsSinceMidnight(in: .current) }

    func secondsSinceMidnight(in cal: Calendar) -> Double {
        // The clock's fields from the whole second, so a time just short of the next second is not rounded up into it.
        let t = wall.timeIntervalSinceReferenceDate, whole = t.rounded(.down)
        let c = cal.dateComponents([.hour, .minute, .second], from: Date(timeIntervalSinceReferenceDate: whole))
        return Double(c.hour! * 3600 + c.minute! * 60 + c.second!) + (t - whole)
    }

    /// The exact rate behind a nominal one: 29.97 and 59.94 are 30000/1001 and 60000/1001, not their rounded decimals.
    public static func exactRate(_ fps: Double) -> Double {
        TakeSession.isNTSC(fps) ? (fps * 1.001).rounded() * 1000 / 1001 : fps
    }

    /// Frames since midnight at `rate` real frames per second. At an NTSC rate this is seconds × 30000/1001, so the
    /// non-drop label it makes runs 0.1% behind the wall clock, as every 29.97 timecode does.
    public func timecodeFrame(rate: Double) -> Int {
        Int((secondsSinceMidnight * Self.exactRate(rate) + 1e-6).rounded(.down))
    }

    /// Real seconds since midnight at the start of the timecode frame. Audio files carry this (as samples), so an
    /// editor converting it back to frames lands on the same label as the movies.
    public func timeReferenceSeconds(rate: Double) -> Double {
        let r = Self.exactRate(rate)
        return r > 0 ? Double(timecodeFrame(rate: rate)) / r : secondsSinceMidnight
    }

    /// Non-drop-frame timecode string for a rate (29.97 counts 30 frames per label second).
    public func timecodeString(rate: Double) -> String {
        let fps = max(1, Int(rate.rounded()))
        let total = timecodeFrame(rate: rate)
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
