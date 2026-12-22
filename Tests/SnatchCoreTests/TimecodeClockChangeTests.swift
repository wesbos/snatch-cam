import CoreMedia
import Foundation
import Testing
@testable import SnatchCore

@Test func secondsSinceMidnightAreTheClockTimeOnADayTheClocksChange() {
    func at(_ iso: String, in zone: String = "America/Los_Angeles") -> Double {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: zone)!
        let f = ISO8601DateFormatter()
        f.formatOptions.insert(.withFractionalSeconds)
        return TakeOrigin(host: .zero, wall: f.date(from: iso)!).secondsSinceMidnight(in: cal)
    }
    // 10:00 in the morning after the clocks went forward, and after they went back.
    #expect(at("2026-03-08T17:00:00.000Z") == 10 * 3600)
    #expect(at("2026-11-01T18:00:00.000Z") == 10 * 3600)
    // 1:30 the second time round, once the clocks went back.
    #expect(at("2026-11-01T09:30:00.000Z") == 1.5 * 3600)
    // Where the clocks go forward at midnight, so the day starts at 1:00.
    #expect(at("2026-09-06T13:00:00.000Z", in: "America/Santiago") == 10 * 3600)
    #expect(at("2026-06-15T17:00:00.250Z") == 10 * 3600 + 0.25)
    // A hair short of a second stays in the second it is in.
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(secondsFromGMT: 3600)!
    let t = Double(536_870_912).nextDown
    #expect(TakeOrigin(host: .zero, wall: Date(timeIntervalSinceReferenceDate: t)).secondsSinceMidnight(in: cal) == 71_311 + (t - 536_870_911))
}
