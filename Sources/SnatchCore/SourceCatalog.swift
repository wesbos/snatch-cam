import AppKit
import IOKit
import AVFoundation
import CoreGraphics
import Foundation

public enum SourceKind: String, Codable, Sendable { case display, camera, microphone, systemAudio }

/// A capturable device plus the identifiers used to find it again when its USB location or display ID changes.
public struct SourceInfo: Codable, Sendable {
    public var kind: SourceKind
    /// Session-local ID: CGDirectDisplayID for displays, AVCaptureDevice.uniqueID otherwise.
    public var id: String
    public var name: String
    public var detail: String
    public var fingerprint: DeviceFingerprint
    /// Listed, but won't send anything now (e.g. a virtual camera whose app isn't running). Not saved with scenes.
    public var unavailable: String? = nil

    enum CodingKeys: String, CodingKey { case kind, id, name, detail, fingerprint }
}

public struct DeviceFingerprint: Codable, Sendable, Hashable {
    /// Tier 1: exact (display UUID, or AVCaptureDevice.uniqueID which embeds the USB location for USB devices).
    public var exactID: String?
    /// Tier 2: vendor + model (+ serial when exposed).
    public var vendorModel: String?
    /// Tier 3: the human name.
    public var name: String
}

public enum MatchTier: String, Codable, Sendable { case exact, vendorModel, name, fuzzyName }

public enum SourceCatalog {
    public static func all() -> [SourceInfo] {
        displays() + cameras() + microphones() + [systemAudio()]
    }

    public static func displays() -> [SourceInfo] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        return ids.map { id in
            let mode = CGDisplayCopyDisplayMode(id)
            let w = mode?.pixelWidth ?? Int(CGDisplayPixelsWide(id))
            let h = mode?.pixelHeight ?? Int(CGDisplayPixelsHigh(id))
            let hz = mode?.refreshRate ?? 0
            let rotation = Int(CGDisplayRotation(id))
            let uuid = CGDisplayCreateUUIDFromDisplayID(id).flatMap { CFUUIDCreateString(nil, $0.takeRetainedValue()) as String? }
            let vendor = CGDisplayVendorNumber(id), model = CGDisplayModelNumber(id), serial = CGDisplaySerialNumber(id)
            let name = displayName(id) ?? "Display \(id)"
            // Display modes already report rotated (as-seen) pixel sizes.
            let (pw, ph) = (w, h)
            return SourceInfo(
                kind: .display, id: String(id), name: name,
                detail: "\(pw)×\(ph) @ \(Int(hz.rounded())) Hz" + (rotation != 0 ? " · rotated \(rotation)°" : "") + (CGDisplayIsMain(id) != 0 ? " · main" : ""),
                fingerprint: DeviceFingerprint(exactID: uuid, vendorModel: "\(vendor):\(model):\(serial)", name: name))
        }
    }

    static func displayName(_ id: CGDirectDisplayID) -> String? {
        NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
        }?.localizedName
    }

    public static func cameras() -> [SourceInfo] {
        let s = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.external, .builtInWideAngleCamera, .continuityCamera, .deskViewCamera],
            mediaType: .video, position: .unspecified)
        // A built-in camera with the lid closed is "suspended" and sends nothing: leave it out, like other apps do.
        return s.devices.filter { !$0.isSuspended }.map { d in
            let dims: [CMVideoDimensions] = d.formats.map { CMVideoFormatDescriptionGetDimensions($0.formatDescription) }
            let best: CMVideoDimensions? = dims.max { a, b in Int(a.width) * Int(a.height) < Int(b.width) * Int(b.height) }
            var parts: [String] = []
            if let best { parts.append("up to \(best.width)×\(best.height)") }
            if !d.manufacturer.isEmpty { parts.append(d.manufacturer) }
            return SourceInfo(
                kind: .camera, id: d.uniqueID, name: d.localizedName,
                detail: parts.joined(separator: " · "),
                fingerprint: DeviceFingerprint(exactID: d.uniqueID, vendorModel: d.modelID, name: d.localizedName),
                unavailable: virtualCameraAppMissing(d.localizedName))
        }
    }

    /// Whether the MacBook's lid is closed (its built-in camera and mic are then off).
    public static var lidClosed: Bool {
        let entry = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        defer { IOObjectRelease(entry) }
        return (IORegistryEntryCreateCFProperty(entry, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool) ?? false
    }

    /// Virtual cameras are always "connected" but only send frames while their app runs. `softwareOnly`: the maker
    /// sells no cameras, so any camera carrying the name is its app's. The others make real cameras too (Elgato
    /// Facecam, Insta360 Link 2; "OBSBOT" starts with "OBS"): only a name that says "virtual" is the app's.
    static let virtualCameraApps: [(match: String, app: String, bundles: [String], softwareOnly: Bool)] = [
        ("OBS", "OBS", ["com.obsproject.obs-studio"], false),
        ("Elgato", "Camera Hub", ["com.elgato.CameraHub"], false),
        ("Insta360", "Insta360 Link Controller", ["com.insta360.linkcontroller", "com.insta360.InsightStudio"], false),
        ("Camo", "Camo", ["com.reincubate.macos.cam"], true),
        ("mmhmm", "mmhmm", ["app.mmhmm.app"], true),
        ("Snap Camera", "Snap Camera", ["com.snap.SnapCamera"], true),
        ("Ecamm", "Ecamm Live", ["com.ecamm.EcammLive"], true),
    ]

    /// The app a camera of this name needs running, when the name is a virtual camera's.
    static func virtualCameraApp(_ name: String) -> (match: String, app: String, bundles: [String], softwareOnly: Bool)? {
        let saysVirtual = name.localizedCaseInsensitiveContains("virtual")
        return virtualCameraApps.first { saysVirtual ? name.localizedCaseInsensitiveContains($0.match) : $0.softwareOnly && name.hasPrefix($0.match) }
    }

    static func virtualCameraAppMissing(_ name: String) -> String? {
        guard let entry = virtualCameraApp(name) else { return nil }
        let running = NSWorkspace.shared.runningApplications
        let found = running.contains { app in
            entry.bundles.contains(app.bundleIdentifier ?? "") || (app.localizedName ?? "").localizedCaseInsensitiveContains(entry.match)
        }
        return found ? nil : "\(entry.app) isn't running"
    }

    public static func microphones() -> [SourceInfo] {
        let s = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
        // Our own private system-audio aggregate is visible to this process; it is not a microphone.
        return s.devices.filter { $0.localizedName != "Snatch Cam Tap" }.map { d in
            SourceInfo(kind: .microphone, id: d.uniqueID, name: d.localizedName,
                       detail: d.manufacturer,
                       fingerprint: DeviceFingerprint(exactID: d.uniqueID, vendorModel: d.modelID, name: d.localizedName))
        }
    }

    public static func systemAudio() -> SourceInfo {
        SourceInfo(kind: .systemAudio, id: "system", name: "System Audio", detail: "Core Audio process tap",
                   fingerprint: DeviceFingerprint(exactID: "system", vendorModel: nil, name: "System Audio"))
    }
}

public enum DeviceMatcher {
    /// Finds the best candidate for a stored fingerprint. Returns nil when nothing matches,
    /// and `ambiguous` when the best tier has more than one candidate (e.g. two identical webcams).
    public static func match(_ fp: DeviceFingerprint, in candidates: [SourceInfo]) -> (source: SourceInfo, tier: MatchTier, ambiguous: Bool)? {
        func pick(_ tier: MatchTier, _ pred: (SourceInfo) -> Bool) -> (SourceInfo, MatchTier, Bool)? {
            let hits = candidates.filter(pred)
            return hits.first.map { ($0, tier, hits.count > 1) }
        }
        if let id = fp.exactID, let r = pick(.exact, { $0.fingerprint.exactID == id }) { return r }
        if let vm = fp.vendorModel, !vm.isEmpty, let r = pick(.vendorModel, { $0.fingerprint.vendorModel == vm && $0.fingerprint.name == fp.name }) { return r }
        if let r = pick(.name, { $0.name == fp.name }) { return r }
        let n = normalize(fp.name)
        return pick(.fuzzyName, { normalize($0.name) == n || normalize($0.name).contains(n) || n.contains(normalize($0.name)) })
    }

    /// Matches a free-text query typed by the user (CLI / MCP): exact id, exact name, then substring.
    public static func find(_ query: String, kind: SourceKind, in candidates: [SourceInfo]) -> SourceInfo? {
        let pool = candidates.filter { $0.kind == kind }
        let q = query.lowercased()
        return pool.first { $0.id == query }
            ?? pool.first { $0.name.lowercased() == q }
            ?? pool.first { $0.name.lowercased().contains(q) }
    }

    static func normalize(_ s: String) -> String {
        s.lowercased()
            .replacingOccurrences(of: #"\s*\(\d+\)$"#, with: "", options: .regularExpression)
            .filter { $0.isLetter || $0.isNumber }
    }
}
