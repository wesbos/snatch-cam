import AVFoundation
import CoreImage
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// Still frames of a source as JPEG, for agents checking framing (MCP `get_preview_frame`) and for thumbnails.
public enum Preview {
    static let ci = CIContext()

    /// A display, via ScreenCaptureKit's screenshot API (works while a recording stream runs).
    public static func display(_ id: CGDirectDisplayID, maxSide: Int = 1280) async throws -> Data {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == id }) else { throw SnatchError.notFound("display \(id)") }
        let cfg = SCStreamConfiguration()
        let scale = min(1, Double(maxSide) / Double(max(display.width, display.height)))
        cfg.width = Int(Double(display.width) * scale * 2)   // display.width is in points; ×2 for Retina detail
        cfg.height = Int(Double(display.height) * scale * 2)
        cfg.showsCursor = true
        let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: display, excludingWindows: []), configuration: cfg)
        return try jpeg(image, maxSide: maxSide)
    }

    /// One frame from a camera, opening it briefly. While a take is recording, use the session's latest frame instead.
    public static func camera(uniqueID: String, maxSide: Int = 1280) async throws -> Data {
        guard let device = AVCaptureDevice(uniqueID: uniqueID) else { throw SnatchError.notFound("camera \(uniqueID)") }
        let grabber = FrameGrabber()
        let session = AVCaptureSession()
        session.beginConfiguration()
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else { throw SnatchError.capture("camera busy") }
        session.addInput(input)
        let out = AVCaptureVideoDataOutput()
        out.setSampleBufferDelegate(grabber, queue: grabber.queue)
        guard session.canAddOutput(out) else { throw SnatchError.capture("camera output") }
        session.addOutput(out)
        session.commitConfiguration()
        session.startRunning()
        defer { session.stopRunning() }
        // Skip the first frames: many cameras deliver dark frames while auto-exposure settles.
        let pb = try await grabber.frame(after: 10, timeout: 5)
        return try jpeg(pixelBuffer: pb, maxSide: maxSide)
    }

    public static func jpeg(pixelBuffer pb: CVPixelBuffer, maxSide: Int) throws -> Data {
        guard let cg = ci.createCGImage(CIImage(cvPixelBuffer: pb), from: CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(pb), height: CVPixelBufferGetHeight(pb))) else {
            throw SnatchError.capture("could not convert frame")
        }
        return try jpeg(cg, maxSide: maxSide)
    }

    static func jpeg(_ image: CGImage, maxSide: Int) throws -> Data {
        var img = CIImage(cgImage: image)
        let scale = min(1, Double(maxSide) / Double(max(image.width, image.height)))
        if scale < 1 { img = img.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) }
        guard let cg = ci.createCGImage(img, from: img.extent) else { throw SnatchError.capture("scale") }
        let data = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { throw SnatchError.capture("jpeg") }
        CGImageDestinationAddImage(dst, cg, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(dst) else { throw SnatchError.capture("jpeg encode") }
        return data as Data
    }
}

final class FrameGrabber: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "preview.grab")
    private var count = 0
    private var latest: CVPixelBuffer?

    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        count += 1
        latest = sb.imageBuffer
    }

    func frame(after n: Int, timeout: Double) async throws -> CVPixelBuffer {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let pb: CVPixelBuffer = queue.sync(execute: { count >= n ? latest : nil }) { return pb }
            try await Task.sleep(for: .milliseconds(30))
        }
        if let pb: CVPixelBuffer = queue.sync(execute: { latest }) { return pb }
        throw SnatchError.capture("camera delivered no frames")
    }
}
