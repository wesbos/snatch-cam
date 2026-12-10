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

// MARK: - Providers, keys, telemetry

@Test func customBaseURLIsValidatedNotForceUnwrapped() throws {
    #expect(try TranscriptionSettings.validBaseURL(" http://localhost:8000/v1/ ") == "http://localhost:8000/v1")
    #expect(try ProviderInfo.endpoint("https://example.com/v1/", "/models").absoluteString == "https://example.com/v1/models")
    for bad in ["http://exa mple.com/v1", "http://[::1/v1", "localhost:8000/v1", "ftp://example.com", "https://", "",
                "https://example.com/v1?x=1", "https://user:secret@example.com/v1"] {
        #expect(throws: SnatchError.self) { try TranscriptionSettings.validBaseURL(bad) }
        #expect(throws: SnatchError.self) { try ProviderInfo.endpoint(bad, "/chat/completions") }
    }
    // Saving refuses a malformed URL (so the CLI and MCP cannot store one) and keeps what was there.
    let lib = try Library(home: tempDir(), root: tempDir())
    var s = TranscriptionSettings(); s.customBaseURL = "http://localhost:8000/v1/"
    try lib.saveTranscriptionSettings(s)
    #expect(lib.transcriptionSettings.customBaseURL == "http://localhost:8000/v1")
    s.customBaseURL = "http://exa mple.com/v1"
    #expect(throws: SnatchError.self) { try lib.saveTranscriptionSettings(s) }
    #expect(lib.transcriptionSettings.customBaseURL == "http://localhost:8000/v1")
    // One stored by an older build makes the provider unusable, not a crash.
    #expect(!s.usable("custom"))
}

@Test func malformedBaseURLThrowsFromTheProviders() async throws {
    let t = OpenAICompatibleSummarizer(name: "custom", baseURL: "http://exa mple.com/v1", key: nil, model: "m")
    await #expect(throws: SnatchError.self) { try await t.complete(system: "s", user: "u") }
}

let fakeKey = "FAKE-key-0123456789abcdef"

/// A take with a manifest (one mic file) in a throwaway library.
func testTake(_ lib: Library, duration: Double = 12) throws -> TakeRecord {
    let p = try lib.currentProject() ?? lib.createProject(name: "P")
    let (_, folder) = try lib.newTakeFolder(in: p)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try TakeManifest(status: "complete", startedAt: Date(), startTimecode: "", originHostSeconds: 0, durationSeconds: duration,
                     files: [.init(name: "MIC.wav", kind: "audio")]).save(to: folder)
    return try lib.indexTake(folder: folder, project: p)
}

struct FakeTranscriber: TranscriptionProvider {
    let name = "fake"
    var run: @Sendable () async throws -> Transcript = { Transcript(provider: "fake", source: "MIC.wav", text: "one two three four five six", words: []) }
    func transcribe(_ audio: URL, language: String?) async throws -> Transcript { try await run() }
}

/// What URLSession throws when offline: "\(error)" prints the failing URL, query and all.
func offlineError(url: String) -> URLError {
    URLError(.notConnectedToInternet, userInfo: ["NSErrorFailingURLStringKey": url, NSURLErrorFailingURLErrorKey: URL(string: url)!,
                                                 NSLocalizedDescriptionKey: "The Internet connection appears to be offline."])
}

func response(_ req: URLRequest, _ code: Int, headers: [String: String] = [:]) -> URLResponse {
    HTTPURLResponse(url: req.url!, statusCode: code, httpVersion: nil, headerFields: headers)!
}

@Test func googleKeyTravelsInAHeaderNotTheURL() throws {
    for req in [GoogleSpeechTranscriber.request("speech:longrunningrecognize", key: fakeKey), try #require(try ProviderCheck.request("google", key: fakeKey))] {
        #expect(!req.url!.absoluteString.contains(fakeKey))
        #expect(!(req.url!.query ?? "").contains("key="))
        #expect(req.value(forHTTPHeaderField: "X-Goog-Api-Key") == fakeKey)
    }
    // No provider's key check puts the key in its URL.
    for p in Providers.all where p.needsKey {
        let req = try ProviderCheck.request(p.id, key: fakeKey, baseURL: "http://localhost:1/v1")
        #expect(req?.url?.absoluteString.contains(fakeKey) == false)
    }
}

@Test func redactRemovesKeysAndURLQueries() {
    let dump = "Error Domain=NSURLErrorDomain Code=-1009 \"offline\" UserInfo={NSErrorFailingURLStringKey=https://speech.googleapis.com/v1/operations?key=\(fakeKey)&pageSize=1, NSErrorFailingURLKey=https://speech.googleapis.com/v1/operations?key=\(fakeKey)&pageSize=1}"
    let clean = Redact.text(dump, secrets: [])
    #expect(!clean.contains(fakeKey) && !clean.contains("key="))
    #expect(clean.contains("https://speech.googleapis.com/v1/operations"))
    // A known key is removed wherever it is, percent-encoded too; key-shaped strings and auth headers without knowing them.
    #expect(Redact.text("rejected \(fakeKey).", secrets: [fakeKey]) == "rejected [redacted].")
    #expect(!Redact.text("k=a%2Fb%2Bsecret99", secrets: ["a/b+secret99"]).contains("secret99"))
    for leak in ["Incorrect API key provided: sk-proj-abcdefghijklmnop1234", "Authorization: Bearer abcdef0123456789", "{\"x-api-key\": \"abcdef0123456789\"}",
                 "api_key=abcdef0123456789&x=1", "xi-api-key=abcdef0123456789", "AIzaSyA-abcdefghijklmnop_1234567890 is invalid"] {
        let out = Redact.text(leak, secrets: [])
        #expect(!out.contains("abcdef0123456789") && !out.contains("abcdefghijklmnop"), "\(out)")
    }
    // Ordinary error text is left alone.
    #expect(Redact.text("writer: Deepgram HTTP 402: out of credit", secrets: [fakeKey]) == "writer: Deepgram HTTP 402: out of credit")
    // NSErrors give their description, not their userInfo.
    let e = offlineError(url: "https://example.com/v1/x?key=\(fakeKey)")
    #expect("\(e)".contains(fakeKey))  // the leak this guards against
    #expect(Redact.describe(e, secrets: []) == "The Internet connection appears to be offline. [NSURLErrorDomain -1009]")
    #expect(!"\(Redact.sanitized(e, secrets: []))".contains(fakeKey))
    #expect(!Redact.sanitized(e, secrets: []).localizedDescription.contains(fakeKey))
}

@Test func transportAndServerErrorsNeverCarryTheKey() async throws {
    var req = URLRequest(url: URL(string: "https://example.com/v1/thing?key=\(fakeKey)")!)
    req.setValue("Bearer \(fakeKey)", forHTTPHeaderField: "Authorization")
    // Offline: the NSError names the failing URL.
    let offline: HTTP.Transport = { r, _ in throw offlineError(url: r.url!.absoluteString) }
    // A server (or proxy) that quotes the key and the request back.
    let echo: HTTP.Transport = { r, _ in (Data("bad key \(fakeKey) for \(r.url!.absoluteString), Authorization: Bearer \(fakeKey)".utf8), response(r, 401)) }
    let noSleep: @Sendable (Double) async throws -> Void = { _ in }  // being offline is retried: don't wait for it here
    for t in [offline, echo] {
        await Poll.$sleep.withValue(noSleep) { await HTTP.$transport.withValue(t) {
            do { _ = try await HTTP.send(req, "Example"); Issue.record("should throw") } catch {
                #expect(error is SnatchError)
                #expect(!"\(error)".contains(fakeKey) && !error.localizedDescription.contains(fakeKey), "\(error)")
                #expect("\(error)".contains("Example"))
            }
            // The Settings "Test" button.
            guard case .failure(let e) = await ProviderCheck.test("google", key: fakeKey) else { Issue.record("should fail"); return }
            #expect(!"\(e)".contains(fakeKey) && !Redact.describe(e).contains(fakeKey), "\(e)")
        } }
    }
}

@Test func failedTakeStatusAndThrownErrorAreScrubbed() async throws {
    let lib = try Library(home: tempDir(), root: tempDir())
    let take = try testTake(lib)
    let pipeline = PostTakePipeline(library: lib)
    // A provider that leaks the way URLSession does: the raw NSError with ?key= in its failing URL.
    pipeline.providers = (FakeTranscriber(run: { throw offlineError(url: "https://speech.googleapis.com/v1/speech:longrunningrecognize?key=\(fakeKey)") }), nil)
    do { _ = try await pipeline.process(take); Issue.record("should throw") } catch {
        #expect(!"\(error)".contains(fakeKey) && !error.localizedDescription.contains(fakeKey), "\(error)")  // what MCP returns and the CLI prints
    }
    let status = try #require(try lib.take(id: take.id)?.pipeline)
    #expect(status.hasPrefix(PipelineStatus.failedPrefix) && status.contains("offline"))
    #expect(!status.contains(fakeKey) && !status.contains("key="))
    // A status stored by an older build is cleaned when the library is next opened by a pipeline.
    try lib.setPipeline("failed: Error Domain=NSURLErrorDomain Code=-1009 UserInfo={NSErrorFailingURLStringKey=https://speech.googleapis.com/v1/operations/1?key=\(fakeKey)}", take: take.id)
    _ = PostTakePipeline(library: lib)
    let cleaned = try #require(try lib.take(id: take.id)?.pipeline)
    #expect(cleaned.hasPrefix("failed: ") && !cleaned.contains(fakeKey))
}

/// A second of silence as a WAV, for providers that convert before uploading.
func shortWav(_ dir: URL = tempDir(), seconds: Double = 1) throws -> URL {
    let wav = dir.appendingPathComponent("MIC.wav")
    let fmt = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
    let f = try AVAudioFile(forWriting: wav, settings: fmt.settings)
    let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(16_000 * seconds))!
    buf.frameLength = buf.frameCapacity
    try f.write(from: buf)
    return wav
}

@Test func pollingGivesUpInsteadOfLoopingForever() async throws {
    let noSleep: @Sendable (Double) async throws -> Void = { _ in }
    try await Poll.$sleep.withValue(noSleep) {
        // A job that never leaves "processing".
        let polls = Locked(0)
        await #expect(throws: SnatchError.self) {
            _ = try await Poll.until("Job", every: 3, deadline: 60) { () -> Poll.Step<Int> in polls.mutate { $0 += 1 }; return .pending }
        }
        #expect(polls.value == 20)
        // A status this code does not know (renamed or missing field): an error after a few polls, well before the deadline.
        polls.mutate { $0 = 0 }
        do { _ = try await Poll.until("Job", every: 3, deadline: 3600) { () -> Poll.Step<Int> in polls.mutate { $0 += 1 }; return .unknown("\"paused\"") }; Issue.record("should throw") }
        catch { #expect("\(error)".contains("paused")) }
        #expect(polls.value == 5)
        // Pending, then done.
        polls.mutate { $0 = 0 }
        let v = try await Poll.until("Job", every: 3, deadline: 60) { () -> Poll.Step<Int> in polls.mutate { $0 += 1; return $0 } >= 3 ? .done(7) : .pending }
        #expect(v == 7)
    }
}

@Test func providersWithStuckJobsFail() async throws {
    let wav = try shortWav()
    let noSleep: @Sendable (Double) async throws -> Void = { _ in }
    // Google: the operation never becomes done. AssemblyAI: the status field is gone.
    let stuck: HTTP.Transport = { req, _ in
        let path = req.url!.path
        let json = path.hasSuffix("/upload") ? #"{"upload_url":"https://cdn.example/x"}"# : path.hasSuffix("/transcript") ? #"{"id":"t1"}"#
            : path.contains("/transcript/") ? #"{"state":"processing"}"# : #"{"name":"123"}"#
        return (Data(json.utf8), response(req, 200))
    }
    try await Poll.$sleep.withValue(noSleep) {
        try await HTTP.$transport.withValue(stuck) {
            do { _ = try await GoogleSpeechTranscriber(key: fakeKey, model: "latest_long").transcribe(wav, language: "en"); Issue.record("should throw") }
            catch { #expect("\(error)".contains("still not finished"), "\(error)") }
            do { _ = try await AssemblyAITranscriber(key: fakeKey, model: "universal").transcribe(wav, language: "en"); Issue.record("should throw") }
            catch { #expect("\(error)".contains("unexpected status"), "\(error)") }
        }
    }
}

@Test func deadlineStopsWorkThatNeverFinishes() async throws {
    let started = Date()
    do { _ = try await Deadline.run(seconds: 0.1, "job") { try await Task.sleep(for: .seconds(60)); return 1 }; Issue.record("should throw") }
    catch { #expect("\(error)".contains("took longer")) }
    // Work that ignores cancellation is abandoned, not awaited.
    await #expect(throws: SnatchError.self) { _ = try await Deadline.run(seconds: 0.1, "job") { Thread.sleep(forTimeInterval: 3); return 1 } }
    #expect(Date().timeIntervalSince(started) < 2)
    #expect(try await Deadline.run(seconds: 5, "job") { 42 } == 42)
    // Cancelling the caller cancels the work and returns at once.
    let outer = Task { try await Deadline.run(seconds: 60, "job") { try await Task.sleep(for: .seconds(60)); return 1 } }
    outer.cancel()
    await #expect(throws: CancellationError.self) { _ = try await outer.value }
    #expect(Date().timeIntervalSince(started) < 2)
}

/// Holds transcriptions until released, and counts them.
final class Gate: @unchecked Sendable {
    let runs = Locked(0)
    private let open = Locked(false)
    func release() { open.mutate { $0 = true } }
    func transcriber() -> FakeTranscriber {
        FakeTranscriber(run: { [self] in
            runs.mutate { $0 += 1 }
            while !open.value { try await Task.sleep(for: .milliseconds(5)) }
            return Transcript(provider: "fake", source: "MIC.wav", text: "", words: [])
        })
    }
}

func waitUntil(_ what: @autoclosure () -> Bool) async throws {
    for _ in 0..<1000 where !what() { try await Task.sleep(for: .milliseconds(5)) }
    #expect(what())
}

@Test func queuingATakeTwiceRunsItOnce() async throws {
    let lib = try Library(home: tempDir(), root: tempDir())
    let a = try testTake(lib), b = try testTake(lib)
    let controller = SnatchController(library: lib)
    let gate = Gate()
    controller.pipeline.providers = (gate.transcriber(), nil)
    // Two callers handed the result of the same stop both queue the take; so does a batch that includes it.
    controller.processInBackground(folder: a.folder)
    controller.processInBackground(folder: a.folder)
    controller.processInBackground(folder: b.folder)
    #expect(controller.pipeline.enqueue(folder: a.folder) == false)
    #expect(controller.pipeline.enqueue(folder: b.folder) == false)
    try await waitUntil(gate.runs.value == 1)
    #expect(try lib.take(id: a.id)?.pipeline == PipelineStatus.transcribing)
    #expect(try lib.take(id: b.id)?.pipeline == PipelineStatus.queued)
    // A direct run (MCP's transcribe_take) of a take that is queued or running is refused and leaves its status alone.
    await #expect(throws: SnatchError.self) { _ = try await controller.pipeline.process(a) }
    await #expect(throws: SnatchError.self) { _ = try await controller.pipeline.process(b) }
    #expect(try lib.take(id: a.id)?.pipeline == PipelineStatus.transcribing)
    #expect(try lib.take(id: b.id)?.pipeline == PipelineStatus.queued)
    gate.release()
    await controller.waitForBackgroundWork()
    #expect(gate.runs.value == 2)
    #expect(try lib.take(id: a.id)?.pipeline == PipelineStatus.noSpeech)
    #expect(try lib.take(id: b.id)?.pipeline == PipelineStatus.noSpeech)
    // Once finished, a take can be queued again (re-transcribe).
    #expect(controller.pipeline.enqueue(folder: a.folder))
    await controller.waitForBackgroundWork()
    #expect(gate.runs.value == 3)
    #expect(!controller.pipeline.isBusy(folder: a.folder))
}

@Test func aStuckTakeTimesOutAndTheNextOneRuns() async throws {
    let lib = try Library(home: tempDir(), root: tempDir())
    let a = try testTake(lib), b = try testTake(lib)
    let pipeline = PostTakePipeline(library: lib)
    let n = Locked(0)
    pipeline.providers = (FakeTranscriber(run: {
        if n.mutate({ $0 += 1; return $0 }) == 1 { try await Task.sleep(for: .seconds(600)) }  // the first take's provider never answers
        return Transcript(provider: "fake", source: "MIC.wav", text: "", words: [])
    }), nil)
    pipeline.deadline = { _ in 0.2 }
    pipeline.enqueue(folder: a.folder)
    pipeline.enqueue(folder: b.folder)
    await pipeline.waitForQueue()
    let failed = try #require(try lib.take(id: a.id)?.pipeline)
    #expect(failed.hasPrefix(PipelineStatus.failedPrefix) && failed.contains("took longer"))
    #expect(try lib.take(id: b.id)?.pipeline == PipelineStatus.noSpeech)
}

@Test func queuedAndRunningTakesCanBeCancelled() async throws {
    let lib = try Library(home: tempDir(), root: tempDir())
    let a = try testTake(lib), b = try testTake(lib), c = try testTake(lib)
    let pipeline = PostTakePipeline(library: lib)
    let gate = Gate()
    pipeline.providers = (gate.transcriber(), nil)
    for t in [a, b, c] { pipeline.enqueue(folder: t.folder) }
    try await waitUntil(gate.runs.value == 1)
    // Waiting: leaves the queue at once and can be queued again.
    #expect(pipeline.cancel(folder: b.folder))
    #expect(try lib.take(id: b.id)?.pipeline == PipelineStatus.interrupted)
    #expect(!pipeline.isBusy(folder: b.folder))
    // Running: stopped, marked interrupted (not failed), and the queue moves on.
    #expect(pipeline.cancel(folder: a.folder))
    try await waitUntil(gate.runs.value == 2)
    #expect(try lib.take(id: a.id)?.pipeline == PipelineStatus.interrupted)
    gate.release()
    await pipeline.waitForQueue()
    #expect(try lib.take(id: c.id)?.pipeline == PipelineStatus.noSpeech)
    #expect(gate.runs.value == 2)
    #expect(pipeline.cancel(folder: a.folder) == false)
}

@Test func pipelinesOfDeadProcessesAreMarkedInterrupted() throws {
    let lib = try Library(home: tempDir(), root: tempDir())
    let dead = try testTake(lib), live = try testTake(lib), idle = try testTake(lib)
    // A pid that existed and is gone.
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/true"); try p.run(); p.waitUntilExit()
    try lib.setPipeline(PipelineStatus.transcribing, take: dead.id); lib.setPipelineOwner(p.processIdentifier, take: dead.id)
    try lib.setPipeline(PipelineStatus.transcribing, take: live.id); lib.setPipelineOwner(1, take: live.id)  // launchd: always alive
    try lib.setPipeline(PipelineStatus.done, take: idle.id); lib.setPipelineOwner(p.processIdentifier, take: idle.id)
    #expect(lib.markAbandonedPipelines() == 1)
    #expect(try lib.take(id: dead.id)?.pipeline == PipelineStatus.interrupted)
    #expect(try lib.take(id: live.id)?.pipeline == PipelineStatus.transcribing)
    #expect(try lib.take(id: idle.id)?.pipeline == PipelineStatus.done)
    #expect(lib.pipelineOwner(take: dead.id) == nil && lib.pipelineOwner(take: live.id) == 1)
    // A take another live process is transcribing is not started a second time here, and keeps its status.
    let pipeline = PostTakePipeline(library: lib)
    #expect(pipeline.enqueue(folder: live.folder) == false)
    #expect(try lib.take(id: live.id)?.pipeline == PipelineStatus.transcribing)
}

/// A Keychain in memory. `stamp` stands for the item's modification date.
final class FakeStore: SecretStore, @unchecked Sendable {
    struct Item { var secret: String; var stamp: Date }
    let items = Locked<[String: Item]>([:])
    let failSaves = Locked(false), denyReads = Locked(false), reads = Locked(0)
    private let clock = Locked(Date(timeIntervalSince1970: 1_000_000))
    private func tick() -> Date { clock.mutate { $0 += 1; return $0 } }

    func modified(_ service: String) -> Date? { items.value[service]?.stamp }
    func read(_ service: String) -> SecretRead {
        reads.mutate { $0 += 1 }
        if denyReads.value { return .denied(-128) }
        return items.value[service].map { .found($0.secret) } ?? .missing
    }
    func save(_ secret: String, service: String) throws {
        if failSaves.value { throw SnatchError.permission("keychain -25308") }
        let stamp = tick()
        items.mutate { $0[service] = Item(secret: secret, stamp: stamp) }
    }
    func delete(_ service: String) throws { items.mutate { $0[service] = nil } }
}

@Test func aFailedKeySaveKeepsTheOldKey() throws {
    let store = FakeStore(), vault = Credentials.Vault(store: store, env: [:])
    try Credentials.$vault.withValue(vault) {
        try Credentials.setKey("old-key-111111", for: "deepgram")
        #expect(Credentials.key("deepgram") == "old-key-111111")
        store.failSaves.mutate { $0 = true }
        #expect(throws: SnatchError.self) { try Credentials.setKey("new-key-222222", for: "deepgram") }
        // Still in the store, and memory does not claim the new one.
        #expect(store.items.value[Credentials.service("deepgram")]?.secret == "old-key-111111")
        #expect(Credentials.key("deepgram") == "old-key-111111" && Credentials.hasKey("deepgram"))
        store.failSaves.mutate { $0 = false }
        try Credentials.setKey(nil, for: "deepgram")
        #expect(Credentials.key("deepgram") == nil && !Credentials.hasKey("deepgram"))
        try Credentials.setKey(nil, for: "deepgram")  // removing nothing is fine
    }
}

@Test func keyCacheFollowsTheKeychain() throws {
    let store = FakeStore(), vault = Credentials.Vault(store: store, env: [:], deniedFor: 0)
    let service = Credentials.service("openai")
    try Credentials.$vault.withValue(vault) {
        // "No key" is not remembered: one saved by the CLI while the app runs is found.
        #expect(Credentials.key("openai") == nil)
        try store.save("first-key-111111", service: service)
        #expect(Credentials.key("openai") == "first-key-111111")
        // The secret is read once while the item is unchanged (each read by an unlisted program is a prompt).
        let reads = store.reads.value
        for _ in 0..<5 { #expect(Credentials.key("openai") == "first-key-111111") }
        #expect(store.reads.value == reads)
        // Replaced or removed by the other program: seen at the next use.
        try store.save("second-key-222222", service: service)
        #expect(Credentials.key("openai") == "second-key-222222")
        try store.delete(service)
        #expect(Credentials.key("openai") == nil && !Credentials.hasKey("openai"))
        // A refused prompt is not "no key" for the rest of the session.
        try store.save("third-key-333333", service: service)
        store.denyReads.mutate { $0 = true }
        #expect(Credentials.key("openai") == nil && Credentials.hasKey("openai"))
        store.denyReads.mutate { $0 = false }
        #expect(Credentials.key("openai") == "third-key-333333")
        // Keys held in memory are what error text is scrubbed of.
        #expect(Credentials.loadedSecrets == ["third-key-333333"])
        #expect(Redact.text("HTTP 401: bad key third-key-333333") == "HTTP 401: bad key [redacted]")
    }
    // The environment wins, and an empty variable is not a key.
    let env = Credentials.Vault(store: store, env: ["OPENAI_API_KEY": "env-key-444444", "DEEPGRAM_API_KEY": ""])
    Credentials.$vault.withValue(env) {
        #expect(Credentials.key("openai") == "env-key-444444" && Credentials.keyFromEnvironment("openai"))
        #expect(Credentials.key("deepgram") == nil && !Credentials.keyFromEnvironment("deepgram"))
    }
}

@Test func legacyKeyIsOnlyRemovedOnceMoved() throws {
    let store = FakeStore(), vault = Credentials.Vault(store: store, env: [:])
    try store.save("legacy-key-555555", service: Credentials.legacyService)
    try Credentials.$vault.withValue(vault) {
        store.failSaves.mutate { $0 = true }
        #expect(Credentials.key("xai") == "legacy-key-555555")
        #expect(store.items.value[Credentials.legacyService] != nil)  // the move failed: the only copy stays
        store.failSaves.mutate { $0 = false }
        #expect(Credentials.key("xai") == "legacy-key-555555")
        #expect(store.items.value[Credentials.legacyService] == nil)
        #expect(store.items.value[Credentials.service("xai")]?.secret == "legacy-key-555555")
    }
}

@Test func throwawayLibrariesCannotChangeSavedKeys() throws {
    let store = FakeStore()
    try store.save("real-key-666666", service: Credentials.service("groq"))
    try Credentials.$vault.withValue(Credentials.Vault(store: store, env: ["SNATCH_HOME": "/tmp/x"])) {
        #expect(Credentials.key("groq") == "real-key-666666")
        #expect(throws: SnatchError.self) { try Credentials.setKey("other-key-777777", for: "groq") }
        #expect(throws: SnatchError.self) { try Credentials.setKey(nil, for: "groq") }
        #expect(store.items.value[Credentials.service("groq")]?.secret == "real-key-666666")
    }
}

@Test func rateLimitsAndServerErrorsAreRetriedWithBackoff() async throws {
    let req = URLRequest(url: URL(string: "https://example.com/v1/x")!)
    /// Answers with `script` in order (a status, or an error to throw), then 200; returns the attempts and the pauses.
    func run(_ script: [Any], headers: [String: String] = [:]) async -> (result: Result<Data, Error>, attempts: Int, pauses: [Double]) {
        let attempts = Locked(0), pauses = Locked<[Double]>([])
        nonisolated(unsafe) let script = script
        let transport: HTTP.Transport = { r, _ in
            let i = attempts.mutate { $0 += 1; return $0 } - 1
            if i < script.count, let e = script[i] as? Error { throw e }
            let code = i < script.count ? script[i] as! Int : 200
            return (Data("body \(code)".utf8), response(r, code, headers: headers))
        }
        let sleep: @Sendable (Double) async throws -> Void = { s in pauses.mutate { $0.append(s) } }
        let result: Result<Data, Error> = await Poll.$sleep.withValue(sleep) {
            await HTTP.$transport.withValue(transport) {
                do { return .success(try await HTTP.send(req, "Example")) } catch { return .failure(error) }
            }
        }
        return (result, attempts.value, pauses.value)
    }
    // One busy moment does not fail the take.
    var r = await run([429, 503])
    #expect(try r.result.get() == Data("body 200".utf8) && r.attempts == 3 && r.pauses == [2, 6])
    // The server's Retry-After is honoured, up to a minute.
    r = await run([429], headers: ["Retry-After": "30"])
    #expect(r.pauses == [30])
    r = await run([429], headers: ["Retry-After": "3600"])
    #expect(r.pauses == [60])
    // Bounded: three retries, then the error.
    r = await run([500, 502, 503, 504])
    #expect(r.attempts == 4 && r.pauses == [2, 6, 18])
    #expect(throws: SnatchError.self) { try r.result.get() }
    // A request the server rejects is not sent again; nor is one that timed out after minutes.
    r = await run([401])
    #expect(r.attempts == 1 && r.pauses.isEmpty)
    r = await run([URLError(.timedOut)])
    #expect(r.attempts == 1)
    // A dropped connection is.
    r = await run([URLError(.networkConnectionLost)])
    #expect(try r.result.get() == Data("body 200".utf8) && r.attempts == 2)
}

@Test func uploadsAreStreamedFromDisk() async throws {
    let dir = tempDir(), audio = dir.appendingPathComponent("a.flac")
    let payload = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0) })
    try payload.write(to: audio)
    var form = HTTP.Multipart()
    form.field("model", "m")
    form.file("file", filename: "audio.flac", type: "audio/flac", url: audio)
    let seen = Locked<(body: Data, type: String?, fromFile: Bool)?>(nil)
    let transport: HTTP.Transport = { r, body in
        if case .file(let url) = body { seen.mutate { $0 = (try! Data(contentsOf: url), r.value(forHTTPHeaderField: "Content-Type"), true) } }
        return (Data("{}".utf8), response(r, 200))
    }
    _ = try await HTTP.$transport.withValue(transport) { try await form.send(URLRequest(url: URL(string: "https://example.com/up")!), "Example") }
    let got = try #require(seen.value)
    let head = "--\(form.boundary)\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\nm\r\n--\(form.boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.flac\"\r\nContent-Type: audio/flac\r\n\r\n"
    #expect(got.fromFile && got.type == form.contentType)
    #expect(got.body == Data(head.utf8) + payload + Data("\r\n--\(form.boundary)--\r\n".utf8))
    // The temporary form file is gone afterwards.
    #expect(try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path).filter { $0.hasPrefix("snatch-form-") && $0.contains(form.boundary) }.isEmpty)
}

@Test func chunksAreCutInPausesNotMidWord() throws {
    // 25 s of "speech" (noise) with pauses at 8.0–8.6 s and 17.0–17.6 s; 10 s chunks.
    let rate = 16_000, dir = tempDir(), wav = dir.appendingPathComponent("talk.wav")
    var rng = SystemRandomNumberGenerator()
    var x = (0..<rate * 25).map { _ in Float.random(in: -0.3...0.3, using: &rng) }
    for (a, b) in [(8.0, 8.6), (17.0, 17.6)] { for i in Int(a * Double(rate))..<Int(b * Double(rate)) { x[i] = 0 } }
    let fmt = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1)!
    do {
        let f = try AVAudioFile(forWriting: wav, settings: fmt.settings)
        let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(x.count))!
        b.frameLength = b.frameCapacity
        x.withUnsafeBufferPointer { b.floatChannelData![0].update(from: $0.baseAddress!, count: x.count) }
        try f.write(from: b)
    }
    let chunks = try AudioPrep.speechFLACChunks(from: wav, seconds: 10, in: dir)
    #expect(chunks.count == 3)
    #expect(chunks[1].offset > 8.05 && chunks[1].offset < 8.55, "\(chunks.map(\.offset))")
    #expect(chunks[2].offset > 17.05 && chunks[2].offset < 17.55, "\(chunks.map(\.offset))")
    // Nothing lost, nothing twice: each chunk starts where the last one ended, and holds the audio from there.
    for i in 1..<chunks.count { #expect(abs(chunks[i].offset - (chunks[i - 1].offset + chunks[i - 1].duration)) < 0.001) }
    #expect(abs(chunks.map(\.duration).reduce(0, +) - 25) < 0.01)
    for c in chunks {
        #expect(c.duration <= 10.001)
        let f = try AVAudioFile(forReading: c.url)
        #expect(abs(Double(f.length) / 16_000 - c.duration) < 0.001)
        let b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: 1600)!
        try f.read(into: b, frameCount: 1600)
        let want = x[Int(c.offset * 16_000)..<Int(c.offset * 16_000) + 1600]
        let diff = zip(want, UnsafeBufferPointer(start: b.floatChannelData![0], count: 1600)).map { abs($0 - $1) }.max() ?? 1
        #expect(diff < 0.001, "chunk at \(c.offset) does not start with the audio from that time")
    }
}

@Test func textWithoutTimingsStillGetsWordsAndSegments() async throws {
    // What the gpt-4o transcribe models return: text, no words.
    let wav = try shortWav(seconds: 25)
    let t = try await Chunked.transcribe(wav, chunkSeconds: 10, name: "openai") { _ in ("We set up the camera and record a take.", [], "en") }
    #expect(t.words.count == 27)
    #expect(t.words.first?.start == 0 && abs((t.words.last?.end ?? 0) - 25) < 0.01)
    #expect(t.words[9].start >= 10 && t.words[9].start < 11)  // the second chunk's words lie in the second chunk
    let segs = await Segmenter.segment(t, duration: 25, model: nil)
    #expect(segs.segments.contains { $0.kind != .silence })
    #expect(!t.srt().isEmpty)
    // Providers that are not chunked: the pipeline spreads the words over the take.
    let plain = Transcript(provider: "x", source: "MIC.wav", text: "one two three four", words: []).withCoarseWords(duration: 8)
    #expect(plain.words.map(\.text) == ["one", "two", "three", "four"] && plain.words[3].end == 8)
    #expect(Transcript(provider: "x", source: "MIC.wav", text: "", words: []).withCoarseWords(duration: 8).words.isEmpty)
}

struct LanguageSpy: TranscriptionProvider {
    let name = "spy"
    let seen: Locked<[String?]>
    func transcribe(_ audio: URL, language: String?) async throws -> Transcript {
        seen.mutate { $0.append(language) }
        return Transcript(provider: name, source: "MIC.wav", text: "", words: [])
    }
}

@Test func languageIsASettingAndCanBeAuto() async throws {
    let mac = Locale.current.language.languageCode?.identifier ?? "en"
    var s = TranscriptionSettings()
    #expect(s.languageCode == mac)
    s.language = "auto"; #expect(s.languageCode == nil)
    s.language = " FR "; #expect(s.languageCode == "fr")
    // Settings saved before the language existed still load.
    let old = try JSONDecoder().decode(TranscriptionSettings.self, from: Data(#"{"models":{},"summaryModels":{},"transcription":"deepgram"}"#.utf8))
    #expect(old.language == nil && old.transcription == "deepgram")

    let lib = try Library(home: tempDir(), root: tempDir())
    let take = try testTake(lib)
    let pipeline = PostTakePipeline(library: lib), seen = Locked<[String?]>([])
    pipeline.providers = (LanguageSpy(seen: seen), nil)
    _ = try await pipeline.process(take)
    s.language = "auto"; try lib.saveTranscriptionSettings(s)
    _ = try await pipeline.process(take)
    s.language = "de"; try lib.saveTranscriptionSettings(s)
    _ = try await pipeline.process(take)
    pipeline.language = "auto"
    _ = try await pipeline.process(take)
    #expect(seen.value == [mac, nil, "de", nil])
}

@Test func telemetryTextIsScrubbed() {
    let names = [(name: "Jane’s AirPods Pro", placeholder: "[microphone]"), (name: "Insta360 Link", placeholder: "[camera]"),
                 (name: "Insta360 Link Microphone", placeholder: "[microphone]"), (name: "Janes-MacBook-Pro", placeholder: "[computer]")]
    func scrub(_ s: String) -> String { Redact.personal(s, names: names, home: "/Users/jane", user: "jane", fullName: "Jane Appleseed", secrets: [fakeKey]) }
    #expect(scrub("capture: Jane’s AirPods Pro is in use by Zoom") == "capture: [microphone] is in use by Zoom")
    #expect(scrub("Insta360 Link Microphone went silent; insta360 link dropped 12 frames") == "[microphone] went silent; [camera] dropped 12 frames")
    #expect(scrub("can't write /Users/jane/Movies/Snatch Cam/P/001/MIC.wav") == "can't write ~/Movies/Snatch Cam/P/001/MIC.wav")
    #expect(scrub("moved to /Users/sam/Desktop/x and /Volumes/Jane SSD/DCIM/1.mov") == "moved to /Users/[user]/Desktop/x and /Volumes/[volume]/DCIM/1.mov")
    // A device that is not (or no longer) in the list, named after its owner.
    #expect(scrub("mic \"Sam's iPhone Microphone\" disconnected") == "mic \"[device]\" disconnected")
    #expect(scrub("recorded by Jane Appleseed (jane) on Janes-MacBook-Pro") == "recorded by [user] ([user]) on [computer]")
    #expect(scrub("janet's lowest setting") == "janet's lowest setting")  // whole words only
    #expect(!scrub("HTTP 401 for key \(fakeKey) at https://x.example/v1?key=abc").contains(fakeKey))
    #expect(!scrub("https://x.example/v1?key=abc123456").contains("abc123456"))
    #expect(scrub("writer: Deepgram HTTP 500: upstream error") == "writer: Deepgram HTTP 500: upstream error")
}

@Test func telemetryOptOutAndDSNResolution() {
    let built = "https://abc@o1.ingest.sentry.io/42"
    // An empty or blank SENTRY_DSN is "not set": the built-in DSN, or the local receiver, still applies.
    for blank in ["", "  ", "\n"] {
        #expect(TelemetryConfig.resolve(env: ["SENTRY_DSN": blank], builtInDSN: built, disabled: false)?.dsn == built)
        let local = TelemetryConfig.resolve(env: ["SENTRY_DSN": blank], builtInDSN: blank, disabled: false)
        #expect(local?.dsn == TelemetryConfig.localDSN && local?.hosted == false && local?.spotlight == true)
    }
    let env = TelemetryConfig.resolve(env: ["SENTRY_DSN": " https://x@o2.ingest.sentry.io/7 "], builtInDSN: built, disabled: false)
    #expect(env?.dsn == "https://x@o2.ingest.sentry.io/7" && env?.hosted == true && env?.spotlight == false)
    // The opt-out wins over everything.
    #expect(TelemetryConfig.resolve(env: ["SENTRY_DSN": built], builtInDSN: built, disabled: true) == nil)
    // The unscrubbed local copy can only go to this Mac.
    let away = TelemetryConfig.resolve(env: ["SENTRY_SPOTLIGHT": "https://collector.example.com/stream"], builtInDSN: nil, disabled: false)
    #expect(away?.spotlightURL == TelemetryConfig.localSpotlight)
    let here = TelemetryConfig.resolve(env: ["SENTRY_SPOTLIGHT": "http://127.0.0.1:9000/stream"], builtInDSN: built, disabled: false)
    #expect(here?.spotlightURL == "http://127.0.0.1:9000/stream" && here?.spotlight == true)
    // Errors that are the app working as intended are not reported.
    #expect(TelemetryConfig.isExpected(SnatchError.capture("project \"P\" already exists")))
    #expect(TelemetryConfig.isExpected(SnatchError.permission("no Deepgram API key")))
    #expect(TelemetryConfig.isExpected(CancellationError()))
    #expect(!TelemetryConfig.isExpected(SnatchError.writer("Deepgram HTTP 500")))
    #expect(!TelemetryConfig.isExpected(SnatchError.capture("the encoder stopped")))
    #expect(!TelemetryConfig.isExpected(URLError(.badServerResponse)))
}
