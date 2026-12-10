import Foundation
import Testing
@testable import SnatchCore

// Logic the app's window leans on that lives in SnatchCore.

@Test func onlyVirtualCamerasNeedTheirApp() {
    // Real cameras from makers that also ship a virtual one, and one whose name merely starts like an app's.
    for hardware in ["Insta360 Link", "Insta360 Link 2", "Elgato Facecam", "Elgato Facecam Pro", "OBSBOT Tiny 2", "FaceTime HD Camera", "CAP 4K"] {
        #expect(SourceCatalog.virtualCameraApp(hardware) == nil, "\(hardware) is hardware")
    }
    #expect(SourceCatalog.virtualCameraApp("OBS Virtual Camera")?.app == "OBS")
    #expect(SourceCatalog.virtualCameraApp("Elgato Virtual Camera")?.app == "Camera Hub")
    #expect(SourceCatalog.virtualCameraApp("Insta360 Virtual Camera")?.app == "Insta360 Link Controller")
    // Makers with no hardware: the name alone is enough.
    #expect(SourceCatalog.virtualCameraApp("Camo")?.app == "Camo")
    #expect(SourceCatalog.virtualCameraApp("mmhmm Camera")?.app == "mmhmm")
    #expect(SourceCatalog.virtualCameraApp("Snap Camera")?.app == "Snap Camera")
    // A virtual camera from an app that isn't listed: nothing to say about it.
    #expect(SourceCatalog.virtualCameraApp("Some Virtual Webcam") == nil)
}

@Test func storagePerHourCountsProResDisplays() throws {
    let display = SourceInfo(kind: .display, id: "1", name: "Studio Display", detail: "5120×2880 @ 60 Hz",
                             fingerprint: DeviceFingerprint(exactID: "d1", vendorModel: nil, name: "Studio Display"))
    var s = Scene()
    let key = s.add(display).key
    s[key]?.codec = .hevc; s[key]?.bitrate = 80_000_000
    // HEVC: the bitrate. 80 Mb/s is 36 GB an hour.
    #expect(abs(s.gigabytesPerHour - 36) < 0.01)
    // ProRes used to count as nothing for a display; it is far more than HEVC, and grows with the picture.
    s[key]?.codec = .proresProxy
    let capped = s.gigabytesPerHour
    #expect(capped > 36)
    s[key]?.maxLongEdge = nil
    #expect(s.gigabytesPerHour > capped)
    // The label and the footer's estimate are one number.
    #expect(s.gigabytesPerHour == s.estimatedBytesPerSecond * 3600 / 1e9)
}
