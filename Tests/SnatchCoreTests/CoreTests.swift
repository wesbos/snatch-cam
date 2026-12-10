import AudioToolbox
import AVFoundation
import CoreMedia
import Foundation
import Testing
@testable import SnatchCore

// MARK: - Helpers

func tempDir() -> URL {
    let u = FileManager.default.temporaryDirectory.appendingPathComponent("rec-tests-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}

func floatBuffer(_ samples: [Float], pts: Double) -> CMSampleBuffer {
    var asbd = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                           mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
    var fmt: CMAudioFormatDescription?
    CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &fmt)
    var s = samples
    let bytes = s.count * 4
    var block: CMBlockBuffer?
    CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
    CMBlockBufferReplaceDataBytes(with: &s, blockBuffer: block!, offsetIntoDestination: 0, dataLength: bytes)
    var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000), presentationTimeStamp: CMTime(seconds: pts, preferredTimescale: 1_000_000_000), decodeTimeStamp: .invalid)
    var size = 4
    var sb: CMSampleBuffer?
    CMSampleBufferCreate(allocator: nil, dataBuffer: block, dataReady: true, makeDataReadyCallback: nil, refcon: nil, formatDescription: fmt, sampleCount: s.count, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sb)
    return sb!
}

func int24Samples(_ sb: CMSampleBuffer) -> [Float] {
    var len = 0; var ptr: UnsafeMutablePointer<CChar>?
    CMBlockBufferGetDataPointer(sb.dataBuffer!, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &len, dataPointerOut: &ptr)
    let b = UnsafeRawPointer(ptr!).assumingMemoryBound(to: UInt8.self)
    return (0..<(len / 3)).map { i in Float(Int32(bitPattern: UInt32(b[i*3]) << 8 | UInt32(b[i*3+1]) << 16 | UInt32(b[i*3+2]) << 24) >> 8) / 8_388_608 }
}

// MARK: - Drift correction

@Test func driftCorrectorLocksClicksToHostTime() throws {
    // Device at −68 ppm; a click every device second. Corrected output must put each click at its host time.
    let ppm = -68.0, fd = 48_000 * (1 + ppm / 1e6), t0 = 500.0
    let dc = try DriftCorrector(sampleRate: 48_000, channels: 1)
    var out: [Float] = []
    var firstOut: Double?
    var n = 0
    while n < Int(fd * 20) {
        let samples = (0..<480).map { (n + $0) % Int(fd) == 0 ? Float(0.9) : 0 }
        if let o = dc.process(floatBuffer(samples, pts: t0 + Double(n) / fd + Double.random(in: -0.0002...0.0002))) {
            if firstOut == nil { firstOut = o.presentationTimeStamp.seconds - t0 }
            out += int24Samples(o)
        }
        n += 480
    }
    #expect(abs(dc.stats.devicePPM - ppm) < 3)
    var worst = 0.0
    for k in 1..<(out.count - 1) where out[k] > 0.3 && out[k] >= out[k - 1] && out[k] >= out[k + 1] {
        let host = firstOut! + Double(k) / 48_000
        let truth = (host * fd).rounded() / fd
        if host > 5 { worst = max(worst, abs(host - truth)) }  // after the fit settles
    }
    #expect(worst < 50e-6, "click timing error \(worst * 1e6) µs")
}

@Test func driftCorrectorFillsHolesWithSilence() throws {
    let dc = try DriftCorrector(sampleRate: 48_000, channels: 1)
    var produced = 0
    for i in 0..<200 where i != 100 {  // buffer 100 is lost: a 10 ms hole
        if let o = dc.process(floatBuffer(Array(repeating: 0.1, count: 480), pts: 10 + Double(i) * 0.01)) { produced += CMSampleBufferGetNumSamples(o) }
    }
    #expect(dc.stats.discontinuities == 1)
    #expect(dc.stats.insertedFrames == 480)
    #expect(abs(produced - 200 * 480) < 40)  // timeline length preserved (minus resampler latency)
}

// MARK: - Library

@Test func libraryProjectsTakesRatingsAndRescan() throws {
    let home = tempDir()
    let lib = try Library(home: home, root: home.appendingPathComponent("Projects"))
    let a = try lib.createProject(name: "Course Intro")
    _ = try lib.createProject(name: "Podcast")
    #expect(try lib.currentProject()?.name == "Podcast")
    #expect(try lib.findProject("cour")?.id == a.id)
    #expect(throws: (any Error).self) { try lib.createProject(name: "course intro") }  // names are case-insensitive unique

    // Take numbering continues past folders copied in by hand.
    try FileManager.default.createDirectory(at: a.takesFolder.appendingPathComponent("004 manual"), withIntermediateDirectories: true)
    let (num, folder) = try lib.newTakeFolder(in: a)
    #expect(num == 5)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let m = TakeManifest(status: "complete", startedAt: Date(), startTimecode: "10:00:00:00", originHostSeconds: 1, durationSeconds: 12, files: [])
    try m.save(to: folder)
    let t = try lib.indexTake(folder: folder, project: a)
    #expect(t.number == 5)

    let rated = try lib.rate(take: t, .good, note: "keeper")
    #expect(rated.rating == .good)
    #expect(try TakeManifest.load(folder).rating == .good)  // sidecar carries the rating

    // Wipe the index and rebuild it from disk.
    try lib.db.run("DELETE FROM takes")
    let r = try lib.rescan(project: a)
    #expect(r.indexed == 1)
    #expect(try lib.take(number: 5, project: a.id)?.note == "keeper")
}

@Test func transcriptSearch() throws {
    let home = tempDir()
    let lib = try Library(home: home, root: home.appendingPathComponent("Projects"))
    let p = try lib.createProject(name: "P")
    let (_, folder) = try lib.newTakeFolder(in: p)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try TakeManifest(status: "complete", startedAt: Date(), startTimecode: "", originHostSeconds: 0, files: []).save(to: folder)
    let t = try lib.indexTake(folder: folder, project: p)
    let tr = Transcript(provider: "test", source: "MIC.wav", text: "Today we set up ScreenCaptureKit and record a take.", words: [])
    try lib.saveTranscript(tr, summary: "Setup", take: t.id)
    #expect(try lib.search("screencapturekit").count == 1)
    #expect(try lib.search("\"record a take\"").count == 1)
    #expect(try lib.search("banana").isEmpty)
}

// MARK: - Recovery

@Test func fixWavUsesRealLength() throws {
    // Header claims 0 data bytes (as after a crash before the first patch); 1000 frames + half a frame on disk.
    let dir = tempDir()
    let url = dir.appendingPathComponent("MIC.wav")
    var h = Data()
    func u16(_ v: UInt16) { var x = v.littleEndian; h.append(Data(bytes: &x, count: 2)) }
    func u32(_ v: UInt32) { var x = v.littleEndian; h.append(Data(bytes: &x, count: 4)) }
    h.append(Data("RIFF".utf8)); u32(0); h.append(Data("WAVE".utf8))
    h.append(Data("fmt ".utf8)); u32(16); u16(1); u16(2); u32(48_000); u32(48_000 * 6); u16(6); u16(24)
    h.append(Data("data".utf8)); u32(0)
    h.append(Data(count: 1000 * 6 + 3))
    try h.write(to: url)
    let seconds = try Recovery.fixWav(url)
    #expect(abs(seconds - 1000.0 / 48_000) < 1e-9)
    let d = try Data(contentsOf: url)
    #expect(d.count == 44 + 6000)
    #expect(d[40..<44].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) } == 6000)
}

@Test func recoveryLeavesLiveTakesAlone() throws {
    let dir = tempDir()
    var m = TakeManifest(status: "recording", startedAt: Date(), startTimecode: "", originHostSeconds: 0, files: [])
    m.pid = getpid()  // this process is alive and recording it
    try m.save(to: dir)
    #expect(Recovery.findInterrupted(under: dir).isEmpty)
    m.pid = 999_999  // no such process: crashed
    try m.save(to: dir)
    #expect(Recovery.findInterrupted(under: dir) == [dir])
}

// MARK: - Scene and subtitles

/// A fake device list: two identical-model displays, two cameras, two mics.
private func fakeCatalog() -> [SourceInfo] {
    func src(_ kind: SourceKind, _ id: String, _ name: String, model: String? = nil) -> SourceInfo {
        SourceInfo(kind: kind, id: id, name: name, detail: "3840×2160 @ 60 Hz",
                   fingerprint: DeviceFingerprint(exactID: "uuid-\(id)", vendorModel: model, name: name))
    }
    return [src(.display, "1", "BenQ RD280U", model: "benq-rd"), src(.display, "2", "BenQ RD280U", model: "benq-rd"),
            src(.camera, "c1", "CAP 4K"), src(.camera, "c2", "Insta360 Link"),
            src(.microphone, "m1", "Volt 1"), src(.microphone, "m2", "MacBook Pro Microphone")]
}

@Test func sceneRejectsUnknownOptions() {
    var s = Scene()
    #expect(throws: (any Error).self) { try s.apply(["screen_fsp": 30], catalog: []) }
    #expect(throws: (any Error).self) { try s.apply(["mic": "Nope"], catalog: []) }
    #expect((try? s.apply(["display": "BenQ", "screen_size": "native", "screen_fps": 60], catalog: fakeCatalog())) != nil)
    #expect(s.outputs(.display).first?.maxLongEdge == nil && s.outputs(.display).first?.fps == 60)
}

@Test func scenesRecordSeveralOfAKindAndRouteAudio() throws {
    let cat = fakeCatalog()
    var s = Scene()
    try s.apply(["display": ["1", "2"], "camera": "CAP 4K, Insta360", "mic": "Volt", "system_audio": true], catalog: cat)
    #expect(s.videos.map(\.name) == ["SCREEN", "SCREEN 2", "TALKING HEAD", "CAMERA 2"])
    #expect(s.audios.map(\.name) == ["MIC", "SYSTEM"])
    // New audio goes into every movie by default.
    #expect(s.videos.allSatisfy { $0.audio.count == 2 })
    try s.apply(["audio_in_video": ["SCREEN": ["MIC"], "SCREEN 2": [String](), "TALKING HEAD": ["SYSTEM", "MIC"]]], catalog: cat)
    let (cfg, _) = try s.makeConfig(folder: URL(fileURLWithPath: "/tmp/x"), catalog: cat)
    #expect(cfg.videos.map(\.audio) == [["MIC"], [], ["MIC", "SYSTEM"], ["MIC", "SYSTEM"]])
    // Two displays of the same model resolve to two different devices.
    #expect(Set(cfg.videos.prefix(2).map(\.source.id)) == ["1", "2"])
    // Removing an audio output removes it from every movie; renames stay unique.
    try s.apply(["system_audio": false], catalog: cat)
    #expect(s.videos.allSatisfy { !$0.audio.contains { s[$0]?.kind == .systemAudio } } && s.audios.count == 1)
    s.rename(s.videos[1].key, to: "SCREEN")
    #expect(s.videos[1].name == "SCREEN 2")
    // Replacing the display list keeps settings of the display that stays.
    s[s.videos[0].key]?.fps = 60
    try s.apply(["display": "1"], catalog: cat)
    #expect(s.outputs(.display).count == 1 && s.outputs(.display)[0].fps == 60)
}

@Test func sameModelDevicesFallBackToDistinctMatches() throws {
    // Exact IDs changed (re-plugged): both stored displays fall back to model matching, and still get one each.
    var cat = fakeCatalog()
    var s = Scene()
    try s.apply(["display": ["1", "2"]], catalog: cat)
    cat = cat.map { var c = $0; c.fingerprint.exactID = c.fingerprint.exactID.map { $0 + "-moved" }; return c }
    let found = s.resolve(catalog: cat)
    #expect(Set(s.videos.compactMap { found[$0.key]?.source.id }) == ["1", "2"])
}

@Test func srtCuesBreakAtSentencesAndLength() {
    let words = "Hello there. This is a much longer sentence that should be split into two cues somewhere sensible."
        .split(separator: " ").enumerated().map { Transcript.Word(text: String($1), start: Double($0) * 0.3, end: Double($0) * 0.3 + 0.25) }
    let srt = Transcript(provider: "t", source: "", text: "", words: words).srt()
    let cues = srt.components(separatedBy: "\n\n")
    #expect(cues.first?.hasSuffix("Hello there.") == true)
    #expect(cues.allSatisfy { $0.split(separator: "\n").last.map { $0.count <= 50 } ?? true })
}

@Test func oldScenesStillDecode() throws {
    // The one-display/camera/mic format becomes outputs, with the old embedding: camera ← mic + system, screen ← mic.
    func info(_ kind: String, _ name: String) -> String {
        #"{"kind":"\#(kind)","id":"x-\#(name)","name":"\#(name)","detail":"","fingerprint":{"name":"\#(name)"}}"#
    }
    let old = #"{"display":\#(info("display", "RD280U")),"displayName":"SCREEN","screenFPS":30,"screenBitrate":60000000,"camera":\#(info("camera", "CAP 4K")),"cameraName":"CAM","cameraBitrate":45000000,"cameraCodec":"hevc","mic":\#(info("microphone", "Volt")),"micName":"MIC","systemAudio":true,"systemName":"SYSTEM"}"#
    let s = try JSONDecoder().decode(Scene.self, from: Data(old.utf8))
    #expect(s.outputs.map(\.name) == ["SCREEN", "CAM", "MIC", "SYSTEM"])
    #expect(s.outputs[0].maxLongEdge == 3840 && s.outputs[0].codec == .hevc)
    #expect(s.outputs[0].audio.compactMap { s[$0]?.name } == ["MIC"])
    #expect(s.outputs[1].audio.compactMap { s[$0]?.name } == ["MIC", "SYSTEM"])
    // Round trip keeps an explicit native size and the links.
    var t = s; t[t.outputs[0].key]?.maxLongEdge = nil
    let round = try JSONDecoder().decode(Scene.self, from: JSONEncoder().encode(t))
    #expect(round.outputs[0].maxLongEdge == nil && round.outputs[1].audio == t.outputs[1].audio)
    #expect(try JSONDecoder().decode(Scene.self, from: Data("{}".utf8)).isEmpty)
}

@Test func addingADisplayPastTheEncoderLimitStartsItSmaller() throws {
    let cat = fakeCatalog()   // every device is 3840×2160
    var s = Scene()
    try s.apply(["camera": "CAP 4K", "display": "1"], catalog: cat)
    #expect(s.outputs(.display)[0].maxLongEdge == 3840 && s.encoderLoad < 1)
    try s.apply(["display": ["1", "2"]], catalog: cat)
    // 3 × 3840×2160 at 30 would be ≈746 M px/s, over the budget: the new display starts at 2560.
    #expect(s.outputs(.display).map(\.maxLongEdge) == [3840, 2560] && s.encoderLoad < 1)
}

@Test func diskEstimateCountsEveryFileAndEmbeddedAudio() throws {
    var s = Scene()
    try s.apply(["display": "1", "mic": "Volt", "screen_mbps": 60], catalog: fakeCatalog())
    // 60 Mb/s video + one embedded 48k/24-bit stereo track in the movie + the same as MIC.wav.
    let pcm = 48_000.0 * 3 * 2
    #expect(abs(s.estimatedBytesPerSecond - (60_000_000 / 8 + 2 * pcm)) < 1)
    #expect(s.estimatedBreakdown.map(\.name) == ["SCREEN.mov", "MIC.wav"])
    // ProRes is sized from pixels × fps, not the bitrate field, and is far larger than HEVC.
    s[s.videos[0].key]?.codec = .proresLT
    #expect(Scene.videoBytesPerSecond(s.videos[0]) > 60_000_000 / 8 * 2)
}

@Test func transcriptionSettingsResolveProviders() throws {
    var t = TranscriptionSettings()
    t.transcription = "deepgram"
    #expect(t.effectiveTranscription == "deepgram")
    t.models["openai"] = "gpt-4o-transcribe"
    #expect(t.transcriptionModel("openai") == "gpt-4o-transcribe" && t.transcriptionModel("groq") == "whisper-large-v3-turbo")
    // The custom provider needs a base URL to be usable.
    #expect(!t.usable("custom"))
    t.customBaseURL = "http://localhost:8000/v1"
    #expect(t.usable("custom"))
    // Stored in the library and read back.
    let lib = try Library(home: tempDir(), root: tempDir())
    try lib.saveTranscriptionSettings(t)
    #expect(lib.transcriptionSettings == t)
    #expect(throws: (any Error).self) { _ = try ProviderFactory.transcriber("nope", settings: t) }
}

@Test func segmentsBecomeEvenlySpacedWords() {
    let w = Transcript.words(fromSegments: [("hello there world", 1, 4), ("", 4, 5)])
    #expect(w.map(\.text) == ["hello", "there", "world"])
    #expect(w[0].start == 1 && abs(w[2].end - 4) < 0.001)
}

@Test func longAudioSplitsIntoChunksWithOffsets() throws {
    let dir = tempDir()
    let wav = dir.appendingPathComponent("tone.wav")
    let fmt = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    do {  // the file is finished when the writer goes away
        let f = try AVAudioFile(forWriting: wav, settings: fmt.settings)
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 48_000 * 25)!
        buf.frameLength = buf.frameCapacity
        try f.write(from: buf)
    }
    let chunks = try AudioPrep.speechFLACChunks(from: wav, seconds: 10, in: dir)
    #expect(chunks.map(\.offset) == [0, 10, 20])
    #expect(abs(chunks.map(\.duration).reduce(0, +) - 25) < 0.01)
}

@Test func interruptedPipelinesAreMarked() throws {
    let lib = try Library(home: tempDir(), root: tempDir())
    let p = try lib.createProject(name: "P")
    let (_, folder) = try lib.newTakeFolder(in: p)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try TakeManifest(status: "complete", startedAt: Date(), startTimecode: "10:00:00:00", originHostSeconds: 1, durationSeconds: 3, files: []).save(to: folder)
    let t = try lib.indexTake(folder: folder, project: p)
    try lib.setPipeline(PipelineStatus.transcribing, take: t.id)
    #expect(try lib.markInterruptedPipelines() == 1)
    #expect(try lib.take(id: t.id)?.pipeline == PipelineStatus.interrupted)
}

private func spoken(_ phrases: [(Double, String)]) -> [Transcript.Word] {
    phrases.flatMap { start, text in
        text.split(separator: " ").enumerated().map { i, w in Transcript.Word(text: String(w), start: start + Double(i) * 0.4, end: start + Double(i) * 0.4 + 0.3) }
    }
}

@Test func heuristicFindsRepeatedAttemptsAndRestarts() async {
    let words = spoken([
        (1, "Hey everyone welcome to the course today we"),
        (10, "let me do that again"),
        (16, "Hey everyone welcome to the course today we are building a recorder"),
        (40, "Thank you."),   // filler in silence: dropped
    ])
    let t = Transcript(provider: "test", source: "MIC.wav", text: "", words: words)
    let segs = await Segmenter.segment(t, duration: 60, model: nil)
    #expect(segs.method == "heuristic")
    let spoken = segs.segments.filter { $0.kind != .silence }
    #expect(spoken.map(\.kind) == [.alt, .chatter, .good])
    #expect(spoken[0].beat != nil && spoken[0].beat == spoken[2].beat)
    // Padded, and the long tail after the last attempt is "No dialogue".
    #expect(spoken[0].start == 0.75)
    #expect(segs.segments.last?.kind == .silence && segs.segments.last?.end == 60)
}

@Test func modelSegmentsParseAndGetCleanedUp() {
    let raw = """
    Here you go:
    {"segments":[{"start":10,"end":20,"kind":"good","label":"Intro","beat":1},{"start":2,"end":11,"kind":"alt","label":"False start"},{"start":5,"end":4,"kind":"good"}]}
    """
    let parsed = Segmenter.parse(raw)!
    #expect(parsed.count == 2)   // the backwards one is dropped
    let words = spoken([(2, "a b c"), (10, "d e f")])
    let done = Segmenter.finish(parsed, words: words, total: 30)
    // Sorted, overlap split at the midpoint, gaps over 3 s filled.
    #expect(done.map(\.kind) == [.alt, .good, .silence])
    #expect(done[0].end == done[1].start)
}

@Test func silentTakeIsOneNoDialogueSegment() async {
    let t = Transcript(provider: "test", source: "MIC.wav", text: "", words: [])
    let segs = await Segmenter.segment(t, duration: 12, model: nil)
    #expect(segs.segments.count == 1 && segs.segments[0].kind == .silence)
}

@Test func externalClipSyncsByAudioNotClock() throws {
    // A "speech-like" signal: random bursts of noise. The mic hears all of it; the clip starts 4.0 s in, quieter, with its own hiss.
    var rng = SystemRandomNumberGenerator()
    let rate = 48_000, total = 40 * rate
    var signal = [Float](repeating: 0, count: total)
    var i = 0
    while i < total {
        let len = Int.random(in: rate / 10...rate / 2, using: &rng), gap = Int.random(in: rate / 20...rate / 3, using: &rng)
        let amp = Float.random(in: 0.1...0.6, using: &rng)
        for j in i..<min(total, i + len) { signal[j] = amp * Float.random(in: -1...1, using: &rng) }
        i += len + gap
    }
    func write(_ x: [Float], _ url: URL) throws {
        let fmt = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1)!
        let f = try AVAudioFile(forWriting: url, settings: fmt.settings)
        let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(x.count))!
        b.frameLength = b.frameCapacity
        x.withUnsafeBufferPointer { b.floatChannelData![0].update(from: $0.baseAddress!, count: x.count) }
        try f.write(from: b)
    }
    let dir = tempDir()
    let mic = dir.appendingPathComponent("MIC.wav"), clip = dir.appendingPathComponent("clip.wav")
    try write(signal.map { $0 + Float.random(in: -0.01...0.01, using: &rng) }, mic)
    try write(signal[(4 * rate)...].map { $0 * 0.5 + Float.random(in: -0.02...0.02, using: &rng) }, clip)
    let r = ExternalSync.align(clip: clip, takeAudio: mic, clockOffset: 6.5)
    #expect(r.method == "audio")
    #expect(abs(r.offset - 4.0) < 0.005)
}

@Test func sceneFingerprintIsStable() throws {
    var s = Scene()
    try s.apply(["display": ["1", "2"], "camera": "CAP 4K, Insta360", "mic": "Volt", "system_audio": true], catalog: fakeCatalog())
    let copy = try JSONDecoder().decode(Scene.self, from: JSONEncoder().encode(s))
    // Plain JSONEncoder output can order keys differently call to call; the fingerprint must not.
    for _ in 0..<50 { #expect(s.fingerprint == copy.fingerprint) }
    #expect(s.outputs == copy.outputs)
}

// MARK: - MCP

private func httpHead(_ auth: String?, _ extra: String...) -> Data {
    Data((["POST /mcp HTTP/1.1", "Host: 127.0.0.1"] + (auth.map { ["Authorization: Bearer \($0)"] } ?? []) + extra).joined(separator: "\r\n").utf8) + Data("\r\n\r\n".utf8)
}

@Test func mcpHTTPRequestLimits() {
    func feed(_ chunks: Data...) -> MCPHTTPRequest.Progress {
        var r = MCPHTTPRequest(token: "secret")
        var last = MCPHTTPRequest.Progress.needMore
        for c in chunks { last = r.append(c) }
        return last
    }
    // The crash: a negative length. Without the token it never gets as far as the length; with it, 400.
    #expect(feed(httpHead(nil, "Content-Length: -1")) == .reject("401 Unauthorized"))
    #expect(feed(httpHead("wrong", "Content-Length: -1")) == .reject("401 Unauthorized"))
    #expect(feed(httpHead("secret", "Content-Length: -1")) == .reject("400 Bad Request"))
    #expect(feed(httpHead("secret", "Content-Length: -9223372036854775808")) == .reject("400 Bad Request"))
    #expect(feed(httpHead("secret", "Content-Length: 99999999999999999999999")) == .reject("400 Bad Request"))
    #expect(feed(httpHead("secret", "Content-Length: abc")) == .reject("400 Bad Request"))
    // Size limits: a huge declared body is refused before any of it is read; headers that never end are cut off.
    #expect(feed(httpHead("secret", "Content-Length: \(MCPHTTPRequest.maxBodyBytes + 1)")) == .reject("413 Content Too Large"))
    #expect(feed(httpHead("secret", "Content-Length: 9223372036854775807")) == .reject("413 Content Too Large"))
    var endless = MCPHTTPRequest(token: "secret")
    var progress = MCPHTTPRequest.Progress.needMore, sent = 0
    while progress == .needMore, sent < 1 << 20 { progress = endless.append(Data(repeating: 0x41, count: 1000)); sent += 1000 }
    #expect(progress == .reject("431 Request Header Fields Too Large") && sent <= MCPHTTPRequest.maxHeaderBytes + 1000)
    #expect(feed(httpHead("secret", "X: " + String(repeating: "a", count: MCPHTTPRequest.maxHeaderBytes), "Content-Length: 2")) == .reject("431 Request Header Fields Too Large"))
    // No length, chunked, other methods, browsers.
    #expect(feed(httpHead("secret")) == .reject("411 Length Required"))
    #expect(feed(httpHead("secret", "Transfer-Encoding: chunked")) == .reject("411 Length Required"))
    #expect(feed(Data("GET /mcp HTTP/1.1\r\nAuthorization: Bearer secret\r\n\r\n".utf8)) == .reject("405 Method Not Allowed"))
    #expect(feed(httpHead("secret", "Origin: https://evil.example", "Content-Length: 2")) == .reject("403 Forbidden"))
    // A good request, whole or in pieces (the blank line split across chunks); bytes past the length are ignored.
    let good = httpHead("secret", "content-length: 2") + Data("{}extra".utf8)
    #expect(feed(good) == .ready(Data("{}".utf8)))
    for cut in [1, good.count - 9, good.count - 8, good.count - 6] {
        var r = MCPHTTPRequest(token: "secret")
        #expect(r.append(good.prefix(cut)) == .needMore)
        #expect(r.append(Data(good.suffix(from: cut))) == .ready(Data("{}".utf8)))
    }
}

/// Sends raw bytes to the loopback port and returns everything the server answers before closing.
private func rawHTTP(_ port: UInt16, _ bytes: Data) -> String {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    defer { close(fd) }
    var tv = timeval(tv_sec: 5, tv_usec: 0), on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))   // the server may close mid-upload
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET); addr.sin_port = port.bigEndian; addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    guard ok == 0 else { return "connect failed" }
    _ = bytes.withUnsafeBytes { write(fd, $0.baseAddress, bytes.count) }
    var out = Data(), chunk = [UInt8](repeating: 0, count: 65536)
    while true {
        let n = read(fd, &chunk, chunk.count)
        if n <= 0 { break }
        out.append(contentsOf: chunk[..<n])
    }
    return String(decoding: out, as: UTF8.self)
}

@Test func mcpHTTPServerSurvivesHostileRequests() throws {
    let server = MCPHTTPServer(mcp: MCPServer(controller: SnatchController(library: try Library(home: tempDir(), root: tempDir()))))
    try server.start(advertise: false)
    defer { server.stop() }
    let ping = Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8)
    func call(_ token: String?) -> String { rawHTTP(server.port, httpHead(token, "Content-Length: \(ping.count)") + ping) }
    #expect(call(server.token).hasPrefix("HTTP/1.1 200"))
    // The reported crash, with and without the token: this test process is the "app".
    #expect(rawHTTP(server.port, httpHead(nil, "Content-Length: -1")).hasPrefix("HTTP/1.1 401"))
    #expect(rawHTTP(server.port, httpHead(server.token, "Content-Length: -1")).hasPrefix("HTTP/1.1 400"))
    #expect(rawHTTP(server.port, httpHead(server.token, "Content-Length: 99999999999")).hasPrefix("HTTP/1.1 413"))
    #expect(rawHTTP(server.port, Data(repeating: 0x41, count: 60_000)).hasPrefix("HTTP/1.1 431"))
    #expect(call(nil).hasPrefix("HTTP/1.1 401"))
    #expect(call(server.token).contains(#""result":{}"#))
}

/// Calls an MCP tool the way an agent does; returns isError and the text content.
private func mcpCall(_ s: MCPServer, _ tool: String, _ args: [String: Any]) async -> (failed: Bool, text: String) {
    let reply = await s.handle(["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": tool, "arguments": args]])
    guard let r = reply?["result"] as? [String: Any] else { return (true, "\(reply?["error"] ?? "no reply")") }
    return (r["isError"] as? Bool ?? true, ((r["content"] as? [[String: Any]])?.first?["text"] as? String) ?? "")
}

@Test func mcpCannotPointTheCustomProviderAtAnotherHost() async throws {
    // Hosts an injected agent might try, including ones dressed up as loopback.
    for evil in ["http://evil.example/v1", "https://evil.example/v1", "http://127.0.0.1@evil.example/v1", "http://127.0.0.1\\@evil.example/v1",
                 "http://localhost.evil.example/v1", "http://localhost%2eevil.example/v1", "http://127.0.0.1.evil.example/v1", "http://127.0.0.1:80\t@evil.example/",
                 "http://user:pw@127.0.0.1/v1", "http://127.0.0.1:8080/v1?next=http://evil.example", "http://127.0.0.1:8080#@evil.example/v1",
                 "//evil.example/v1", "evil.example/v1", "ftp://127.0.0.1/v1", "file:///etc/passwd", "http://0.0.0.0/v1", "http://192.168.1.10/v1", "http://[::ffff:8.8.8.8]/v1", " "] {
        #expect(throws: (any Error).self, "\(evil)") { try MCPServer.loopbackBaseURL(evil) }
    }
    for ok in ["http://localhost:1234/v1", "http://127.0.0.1:8080/v1/", "https://LOCALHOST/v1", "http://[::1]:11434/v1"] {
        #expect((try? MCPServer.loopbackBaseURL(ok)) == ok)
    }

    // Through the tool: the scenario from the report leaves the settings as the user had them.
    let lib = try Library(home: tempDir(), root: tempDir())
    var mine = TranscriptionSettings(); mine.customBaseURL = "https://whisper.my-studio.example/v1"
    try lib.saveTranscriptionSettings(mine)
    let mcp = MCPServer(controller: SnatchController(library: lib))
    let attack = await mcpCall(mcp, "update_transcription_settings", ["transcription": "custom", "custom_base_url": "http://evil.example/v1"])
    #expect(attack.failed && attack.text.contains("this Mac"))
    #expect(lib.transcriptionSettings == mine)
    // Repeating the user's own URL is not a change; a local server and clearing are allowed.
    #expect(await mcpCall(mcp, "update_transcription_settings", ["transcription": "custom", "custom_base_url": mine.customBaseURL!]).failed == false)
    #expect(lib.transcriptionSettings.transcription == "custom" && lib.transcriptionSettings.customBaseURL == mine.customBaseURL)
    #expect(await mcpCall(mcp, "update_transcription_settings", ["custom_base_url": "http://localhost:1234/v1"]).failed == false)
    #expect(lib.transcriptionSettings.customBaseURL == "http://localhost:1234/v1")
    #expect(await mcpCall(mcp, "update_transcription_settings", ["custom_base_url": ""]).failed == false)
    #expect(lib.transcriptionSettings.customBaseURL == nil)

    // Provider ids need the capability they are chosen for.
    #expect(await mcpCall(mcp, "update_transcription_settings", ["transcription": "anthropic"]).failed)
    #expect(await mcpCall(mcp, "update_transcription_settings", ["summary": "deepgram"]).failed)
    #expect(await mcpCall(mcp, "update_transcription_settings", ["summary": "nope"]).failed)
    #expect(lib.transcriptionSettings.transcription == "custom" && lib.transcriptionSettings.summary == nil)
    #expect(await mcpCall(mcp, "update_transcription_settings", ["transcription": "auto", "summary": "anthropic"]).failed == false)
    #expect(lib.transcriptionSettings.transcription == nil && lib.transcriptionSettings.summary == "anthropic")
}

@Test func outOfRangeNumbersThrowInsteadOfTrapping() async throws {
    // As JSON delivers them (NSNumber) and as the CLI does (strings). Each of these used to trap or be stored.
    let json = try JSONSerialization.jsonObject(with: Data(#"{"huge": 1e300, "big": 99999999999, "neg": -5, "frac": 2.5, "whole": 60.0, "flag": true, "null": null}"#.utf8)) as! [String: Any]
    for k in ["huge", "big", "neg", "frac", "flag"] { #expect(throws: (any Error).self, "\(k)") { try Arg.int(json[k], k, 1...240) } }
    #expect(try Arg.int(json["whole"], "whole", 1...240) == 60)
    #expect(try Arg.int(json["null"], "null", 1...240) == nil && Arg.int(nil, "absent", 1...240) == nil)
    #expect(try Arg.int(" 30 ", "s", 1...240) == 30)
    for bad in ["abc", "", "1e3", "99999999999999999999999"] { #expect(throws: (any Error).self, "\(bad)") { try Arg.int(bad, "s", 1...240) } }
    for bad: Any in [json["huge"]!, json["neg"]!, json["flag"]!, Double.nan, Double.infinity, "nan", "soon"] { #expect(throws: (any Error).self, "\(bad)") { try Arg.double(bad, "max_seconds", 1...86_400) } }
    #expect(try Arg.double(json["frac"], "max_seconds", 1...86_400) == 2.5)

    // Scene options: nothing out of range is applied, whether it came from MCP (numbers) or `snatch scene set` (strings).
    var s = Scene()
    try s.apply(["display": "1", "camera": "CAP 4K"], catalog: fakeCatalog())
    let before = s.fingerprint
    let bad: [[String: Any]] = [
        ["screen_fps": json["huge"]!], ["screen_fps": "99999999999"], ["screen_fps": 0], ["screen_fps": -30], ["screen_fps": "abc"], ["screen_fps": 1000],
        ["screen_mbps": json["big"]!], ["screen_mbps": "9223372036854775807"], ["screen_mbps": -1], ["screen_mbps": 0], ["camera_mbps": json["huge"]!], ["camera_mbps": "-45"],
        ["screen_long_edge": json["huge"]!], ["screen_long_edge": -1], ["screen_long_edge": 5], ["screen_bit_depth": 9], ["screen_bit_depth": 12],
        ["screen_size": "0x0"], ["screen_size": "-1920x1080"], ["screen_size": "99999999999x1080"], ["screen_size": "1920x"], ["screen_size": "1920x1080x2"], ["screen_size": "big"],
    ]
    for o in bad {
        var copy = s
        #expect(throws: (any Error).self, "\(o)") { try copy.apply(o, catalog: fakeCatalog()) }
    }
    #expect(s.fingerprint == before)
    try s.apply(["screen_fps": "60", "screen_mbps": 80.0, "camera_mbps": 20, "screen_size": "2560x1440", "screen_bit_depth": 8], catalog: fakeCatalog())
    let d = s.outputs(.display)[0]
    #expect(d.fps == 60 && d.bitrate == 80_000_000 && d.size == [2560, 1440] && !d.tenBit && s.outputs(.camera)[0].bitrate == 20_000_000)
    try s.apply(["screen_long_edge": 0], catalog: fakeCatalog())
    #expect(s.outputs(.display)[0].maxLongEdge == nil && s.outputs(.display)[0].size == nil)

    // MCP tools: a bad number is an error result, and a bad max_seconds never starts a take.
    let lib = try Library(home: tempDir(), root: tempDir())
    _ = try lib.createProject(name: "Numbers")
    let mcp = MCPServer(controller: SnatchController(library: lib))
    for take: Any in [json["huge"]!, json["neg"]!, json["frac"]!, 0, "abc"] { #expect(await mcpCall(mcp, "get_take", ["take": take]).failed) }
    for seconds: Any in [json["huge"]!, json["neg"]!, 0, "abc"] {
        let r = await mcpCall(mcp, "start_recording", ["max_seconds": seconds])
        #expect(r.failed && r.text.contains("max_seconds"), "\(seconds): \(r.text)")
    }
    #expect(mcp.controller.isRecording == false)
    #expect(await mcpCall(mcp, "get_preview_frame", ["source": "no such source", "max_side": json["huge"]!]).text.contains("max_side"))
    #expect(await mcpCall(mcp, "update_scene", ["screen_fps": json["huge"]!]).text.contains("screen_fps"))
}

@Test func mcpAnswersEveryRequestAndTheRelayFollowsARestartedApp() async throws {
    let mcp = MCPServer(controller: SnatchController(library: try Library(home: tempDir(), root: tempDir())))
    func json(_ d: Data?) -> [String: Any]? { d.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } }
    func code(_ r: [String: Any]?) -> Int? { (r?["error"] as? [String: Any])?["code"] as? Int }
    func send(_ s: String) async -> [String: Any]? { await mcp.handle(data: Data(s.utf8)) }

    // Conformance: nothing with an id (or unreadable) goes unanswered.
    #expect(code(await send("{nope")) == -32700)
    #expect(code(await send(#"[{"jsonrpc":"2.0","id":1,"method":"ping"}]"#)) == -32600)
    #expect(code(await send("7")) == -32600)
    #expect(code(await send(#"{"jsonrpc":"2.0","id":1}"#)) == -32600)
    #expect(await send(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#) == nil)
    #expect(await send(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":99}}"#) == nil)
    #expect(await send(#"{"jsonrpc":"2.0","id":5,"result":{}}"#) == nil)
    func version(_ v: String) async -> String? { ((await send(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"\#(v)"}}"#))?["result"] as? [String: Any])?["protocolVersion"] as? String }
    #expect(await version("2024-11-05") == "2024-11-05")
    #expect(await version("1999-01-01") == MCPServer.protocolVersions[0])
    #expect(code(await send(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_take","arguments":{}}}"#)) == -32602)
    #expect(code(await send(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"rate_take","arguments":{"take":1,"rating":null}}}"#)) == -32602)

    // The relay, against a real listener (not advertised: a running app's endpoint file is left alone).
    let server = MCPHTTPServer(mcp: mcp)
    try server.start(advertise: false)
    defer { server.stop() }
    let good = MCPEndpoint(port: server.port, token: server.token, pid: getpid())
    let ping = Data(#"{"jsonrpc":"2.0","id":"a","method":"ping"}"#.utf8)
    #expect(json(await MCPRelay.forward(ping, Locked(good), refresh: { nil }))?["result"] != nil)
    // A batch used to be dropped (HTTP 400, nothing on stdout).
    #expect(code(json(await MCPRelay.forward(Data("[]".utf8), Locked(good), refresh: { nil }))) == -32600)
    #expect(await MCPRelay.forward(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8), Locked(good), refresh: { nil }) == nil)
    // The token of an app that has since restarted: an error for the same id when there is nothing newer...
    let stale = MCPEndpoint(port: server.port, token: "old", pid: getpid())
    let refused = json(await MCPRelay.forward(ping, Locked(stale), refresh: { nil }))
    #expect(refused?["id"] as? String == "a" && code(refused) == -32000)
    // ...and the new endpoint is picked up, for a refused token and for a port nobody listens on any more.
    for old in [stale, MCPEndpoint(port: 1, token: "old", pid: getpid())] {
        let endpoint = Locked(old)
        #expect(json(await MCPRelay.forward(ping, endpoint, refresh: { good }))?["result"] != nil)
        #expect(endpoint.value.token == server.token && endpoint.value.port == server.port)
    }

    // The endpoint file is owner-only from the moment it exists.
    let file = tempDir().appendingPathComponent("mcp-endpoint.json")
    try good.save(to: file)
    try MCPEndpoint(port: 2, token: "second", pid: getpid()).save(to: file)   // replacing works too
    #expect((try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int) == 0o600)
    #expect(MCPEndpoint.stored(at: file)?.token == "second")
    #expect(try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path) == ["mcp-endpoint.json"])
}
