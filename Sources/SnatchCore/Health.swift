import Foundation

/// A once-a-second picture of a running take: what the health bar, the CLI status line and MCP `get_status` show.
public struct TakeHealth: Codable, Sendable {
    public struct Video: Codable, Sendable {
        public var name: String
        /// Frames the source delivered in the last interval. For a screen this is the *content* rate: low just means
        /// nothing moved, which is fine.
        public var deliveredFPS: Double
        public var writtenFPS: Double
        /// Frames waiting for the encoder right now. Above ~half a second of frames means it is falling behind.
        public var encoderBacklog: Int
        public var encoderStalls: Int
        public var longestStallMs: Int
        public var dropped: Int
    }
    public struct Audio: Codable, Sendable {
        public var name: String
        public var peakDBFS: [Double]
        public var clippedSamples: Int
        public var devicePPM: Double
        public var discontinuities: Int
    }
    public var elapsedSeconds: Double
    public var video: [Video] = []
    public var audio: [Audio] = []
    public var diskFreeBytes: Int64?
    /// At the current total data rate.
    public var diskMinutesLeft: Double?
    public var dataRateMBps: Double = 0
    /// Things to fix now. Empty when all is well.
    public var warnings: [String] = []
}

/// Turns cumulative engine counters into per-interval rates and warnings.
public final class HealthMonitor {
    private var last: [String: Int] = [:]
    private var lastTime: Double?
    /// Counts consecutive intervals a condition held, so one-off blips don't warn.
    private var streak: [String: Int] = [:]

    /// Forgets every baseline: the next read starts fresh (a take beginning on captures that were already running).
    func reset() { last = [:]; lastTime = nil; streak = [:] }

    /// Sets a baseline without reading it, so the next delta counts from here.
    func baseline(_ key: String, _ value: Int) { last[key] = value }

    func delta(_ key: String, _ value: Int) -> Int {
        defer { last[key] = value }
        return value - (last[key] ?? 0)
    }

    /// Seconds since the previous read, never counting time before `notBefore` (the take's t0: nothing is
    /// written before it, so including it would understate rates).
    func interval(now: Double, notBefore: Double? = nil) -> Double {
        defer { lastTime = now }
        guard let last = lastTime else { return 1 }
        return max(0.001, now - max(last, notBefore ?? last))
    }

    /// True once `condition` has held for `n` consecutive reads.
    func sustained(_ key: String, _ condition: Bool, _ n: Int = 2) -> Bool {
        streak[key] = condition ? (streak[key] ?? 0) + 1 : 0
        return streak[key]! >= n
    }

    static func folderBytes(_ folder: URL) -> Int64 {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files.reduce(Int64(0)) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    public static func diskFree(_ url: URL) -> Int64? {
        let v = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        return v?.volumeAvailableCapacityForImportantUsage ?? v?.volumeAvailableCapacity.map(Int64.init)
    }
}
