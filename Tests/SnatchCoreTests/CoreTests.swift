import AudioToolbox
import AVFoundation
import CoreMedia
import Foundation
import Testing
@testable import SnatchCore

// MARK: - Helpers

/// Everything the tests write goes under one folder per run, removed when the process exits (and, for a run that
/// was killed, by the next run): a run leaves about 20 MB otherwise.
let testRoot: URL = {
    let tmp = FileManager.default.temporaryDirectory
    for old in (try? FileManager.default.contentsOfDirectory(at: tmp, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
    where old.lastPathComponent.hasPrefix("rec-tests-") {
        let age = (try? old.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate).map { -$0.timeIntervalSinceNow } ?? 0
        if age > 3600 { try? FileManager.default.removeItem(at: old) }
    }
    atexit { try? FileManager.default.removeItem(at: testRoot) }
    return tmp.appendingPathComponent("rec-tests-\(getpid())")
}()

func tempDir() -> URL {
    let u = testRoot.appendingPathComponent(UUID().uuidString)
    try! FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}

/// A fixed-seed generator (SplitMix64): a test that fails on its random input fails the same way every run.
struct SeededRNG: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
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
    var rng = SeededRNG(seed: 68)
    while n < Int(fd * 20) {
        let samples = (0..<480).map { (n + $0) % Int(fd) == 0 ? Float(0.9) : 0 }
        if let o = dc.process(floatBuffer(samples, pts: t0 + Double(n) / fd + Double.random(in: -0.0002...0.0002, using: &rng))) {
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

@Test func driftCountersCarryOverWhenTheCorrectorIsReplaced() {
    // System audio starts a new corrector when the output device changes. Before, the report subtracted the old
    // corrector's counters (at frame zero) from the new one's and showed -3 discontinuities, -13324 frames inserted.
    var before = DriftStats(); before.discontinuities = 3; before.insertedFrames = 13_324; before.maxJitterMs = 2; before.devicePPM = 25
    var after = DriftStats(); after.discontinuities = 1; after.insertedFrames = 100; after.maxJitterMs = 0.5; after.devicePPM = 28
    let total = after.continuing(before)
    #expect(total.discontinuities == 4 && total.insertedFrames == 13_424 && total.maxJitterMs == 2 && total.devicePPM == 28)
    #expect(total.discontinuities - before.discontinuities == 1 && total.insertedFrames - before.insertedFrames == 100)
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
    // The 16-word sentence does not fit one cue: it must come out as at least two, with every word kept in order.
    let text = cues.compactMap { $0.split(separator: "\n").last.map(String.init) }.filter { !$0.isEmpty }
    #expect(text.count >= 3)
    #expect(text.joined(separator: " ") == words.map(\.text).joined(separator: " "))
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
    #expect(abs(spoken[0].start - 0.75) < 1e-9)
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

@Test func externalClipSyncsByAudioNotClock() async throws {
    // A "speech-like" signal: random bursts of noise. The mic hears all of it; the clip starts 4.0 s in, quieter, with its own hiss.
    var rng = SeededRNG(seed: 4)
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
    let r = await ExternalSync.align(clip: clip, takeAudio: mic, clockOffset: 6.5)
    #expect(r.method == "audio")
    #expect(abs(r.offset - 4.0) < 0.005)
}

@Test func clipAudioIsStreamedInBuffersNotLoadedWhole() async throws {
    let rate = 16_000.0, seconds = 30
    let fmt = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
    let url = tempDir().appendingPathComponent("long.wav")
    do {
        let f = try AVAudioFile(forWriting: url, settings: fmt.settings)
        let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(rate))!
        b.frameLength = b.frameCapacity
        for i in 0..<Int(rate) { b.floatChannelData![0][i] = sin(Float(i) * 0.05) * 0.3 }
        for _ in 0..<seconds { try f.write(from: b) }
    }
    var buffers = 0, total = 0, biggest = 0
    try await ExternalSync.readMono(url, rate: rate) { buffers += 1; total += $0.count; biggest = max(biggest, $0.count) }
    #expect(total == seconds * Int(rate))
    #expect(buffers > 1 && biggest < total / 4)   // never more than a fraction of the file at once
    #expect(try await ExternalSync.monoSamples(url, rate: rate, start: 10, duration: 5).count == 5 * Int(rate))
    // A file without sound is an error, not an empty success.
    let silent = tempDir().appendingPathComponent("not-media.wav")
    try Data("not audio".utf8).write(to: silent)
    await #expect(throws: (any Error).self) { try await ExternalSync.readMono(silent, rate: rate) { _ in } }
}

@Test func sceneFingerprintIsStable() throws {
    var s = Scene()
    try s.apply(["display": ["1", "2"], "camera": "CAP 4K, Insta360", "mic": "Volt", "system_audio": true], catalog: fakeCatalog())
    let copy = try JSONDecoder().decode(Scene.self, from: JSONEncoder().encode(s))
    // The fingerprint is the scene's content, not one encoding of it: a round trip must not change it,
    // and a real change must.
    #expect(s.fingerprint == copy.fingerprint)
    #expect(s.outputs == copy.outputs)
    var other = copy
    other.remove(other.outputs[0].key)
    #expect(other.fingerprint != s.fingerprint)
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
/// The socket calls block, so they run on a GCD thread: the server answers from a Swift task, and a test that held a
/// concurrency thread while it waited could starve it on a runner with few cores.
private func rawHTTP(_ port: UInt16, _ bytes: Data) async -> String {
    await withCheckedContinuation { c in DispatchQueue.global().async { c.resume(returning: rawHTTPBlocking(port, bytes)) } }
}

private func rawHTTPBlocking(_ port: UInt16, _ bytes: Data) -> String {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    defer { close(fd) }
    // Generous: a busy runner can take seconds to schedule the server's task. A hang still ends.
    var tv = timeval(tv_sec: 30, tv_usec: 0), on: Int32 = 1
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

@Test func mcpHTTPServerSurvivesHostileRequests() async throws {
    let server = MCPHTTPServer(mcp: MCPServer(controller: SnatchController(library: try Library(home: tempDir(), root: tempDir()))))
    try server.start(advertise: false)
    defer { server.stop() }
    let ping = Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8)
    func call(_ token: String?) async -> String { await rawHTTP(server.port, httpHead(token, "Content-Length: \(ping.count)") + ping) }
    #expect(await call(server.token).hasPrefix("HTTP/1.1 200"))
    // The reported crash, with and without the token: this test process is the "app".
    #expect(await rawHTTP(server.port, httpHead(nil, "Content-Length: -1")).hasPrefix("HTTP/1.1 401"))
    #expect(await rawHTTP(server.port, httpHead(server.token, "Content-Length: -1")).hasPrefix("HTTP/1.1 400"))
    #expect(await rawHTTP(server.port, httpHead(server.token, "Content-Length: 99999999999")).hasPrefix("HTTP/1.1 413"))
    #expect(await rawHTTP(server.port, Data(repeating: 0x41, count: 60_000)).hasPrefix("HTTP/1.1 431"))
    #expect(await call(nil).hasPrefix("HTTP/1.1 401"))
    #expect(await call(server.token).contains(#""result":{}"#))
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

// MARK: - Migrations

@Test func migrationsAreAtomicAndResumeFromHalfDoneDatabases() throws {
    // A step that fails part-way leaves neither its tables nor its version behind.
    let db = try Database(path: tempDir().appendingPathComponent("a.sqlite").path)
    struct Boom: Error {}
    #expect(throws: Boom.self) {
        try Library.migrate(db, steps: [(1, { try $0.exec("CREATE TABLE one (x)") }), (2, { try $0.exec("CREATE TABLE two (x)"); throw Boom() })])
    }
    #expect(try db.userVersion() == 1)
    #expect(try db.query("SELECT name FROM sqlite_master WHERE name = 'two'").isEmpty)

    // An older build died after "ALTER TABLE takes ADD COLUMN pipeline" with the version still 1: it must open again.
    let home = tempDir()
    let old = try Database(path: home.appendingPathComponent("snatch.sqlite").path)
    try Library.migrate(old, steps: Array(Library.migrations.prefix(1)))
    try old.exec("ALTER TABLE takes ADD COLUMN pipeline TEXT")
    #expect(try old.userVersion() == 1)
    let lib = try Library(home: home, root: home.appendingPathComponent("Projects"))
    #expect(try lib.db.userVersion() == Library.migrations.last!.version)
    #expect(try lib.importedClips(volume: "none").isEmpty)   // the imports table is part of the schema now
    // Opening again (as a second process would) is a no-op.
    #expect(try Library(home: home, root: home.appendingPathComponent("Projects")).projects().isEmpty)
}

// MARK: - Search

@Test func searchTreatsPunctuationAsText() throws {
    #expect(Library.ftsQuery("don't re-take") == #""don't" "re-take""#)
    #expect(Library.ftsQuery(#"say "exact phrase" scre*"#) == #""say" "exact phrase" "scre"*"#)
    #expect(Library.ftsQuery(#"an "unbalanced quote"#) == #""an" """unbalanced" "quote""#)
    #expect(Library.ftsQuery(" ? * -- ") == nil)

    let lib = try Library(home: tempDir(), root: tempDir())
    let p = try lib.createProject(name: "P")
    let (_, folder) = try lib.newTakeFolder(in: p)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try TakeManifest(status: "complete", startedAt: Date(), startTimecode: "", originHostSeconds: 0, files: []).save(to: folder)
    let t = try lib.indexTake(folder: folder, project: p)
    let said = "Don't re-take this: what is C++ and why? Meet at 10:30, rock AND roll."
    try lib.saveTranscript(Transcript(provider: "test", source: "MIC.wav", text: said, words: []), summary: nil, take: t.id)
    // Every one of these was an FTS5 syntax error (or "no such column") when passed through as typed.
    for q in ["don't", "re-take", "what?", "c++", "10:30", "AND", "\"rock", "rock AND roll", "(why", "take:", "ro*", "\"re-take this\""] {
        #expect(try lib.search(q).map(\.id) == [t.id], "query \(q)")
    }
    #expect(try lib.search("banana").isEmpty && lib.search("?").isEmpty)
    // FTS5 syntax is still there when asked for, and a mistake in it is an error rather than "no results".
    #expect(try lib.search("banana OR roll", raw: true).count == 1)
    #expect(throws: (any Error).self) { try lib.search("re-take", raw: true) }
}

// MARK: - Projects

@Test func projectNamesStayInsideTheProjectsFolder() throws {
    let home = tempDir()
    let lib = try Library(home: home, root: home.appendingPathComponent("Projects"))
    for bad in ["..", ".", ".hidden", "a/b", "../up", "  ", "new\nline"] {
        #expect(throws: (any Error).self, "name \(bad.debugDescription)") { try lib.createProject(name: bad) }
    }
    #expect(try lib.projects().isEmpty)
    #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent("takes").path))   // what ".." used to create
    // The same name in another case or Unicode form is the same folder on a Mac.
    _ = try lib.createProject(name: "Caf\u{E9}")
    #expect(throws: (any Error).self) { try lib.createProject(name: "CAFE\u{301}") }
    #expect(throws: (any Error).self) { try lib.createProject(name: "Other", folder: lib.root.appendingPathComponent("CAF\u{C9}")) }
    #expect(try lib.project(named: "cafe\u{301}") != nil)
}

@Test func projectFolderIsEnoughToGetAProjectBack() throws {
    let home = tempDir()
    let lib = try Library(home: home, root: home.appendingPathComponent("Projects"))
    let a = try lib.createProject(name: "Course")
    var scene = Scene()
    try scene.apply(["mic": "Volt"], catalog: fakeCatalog())
    try lib.updateScene(scene, project: a.id)
    let (_, folder) = try lib.newTakeFolder(in: a)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try TakeManifest(status: "complete", startedAt: Date(), startTimecode: "", originHostSeconds: 0, durationSeconds: 3, files: []).save(to: folder)
    _ = try lib.createProject(name: "Empty")   // a different current project, with a different (empty) scene
    try lib.updateScene(Scene(), project: lib.currentProject()!.id)

    // One row whose scene this build can't decode doesn't hide the others; its scene comes from project.json.
    try lib.db.run("UPDATE projects SET scene = '{\"outputs\": 7}' WHERE id = ?", [a.id])
    #expect(try lib.projects().count == 2)
    #expect(try lib.project(id: a.id)?.scene.audios.map(\.name) == ["MIC"])

    // The database is lost: the folder alone brings back the name, the scene and the takes.
    try lib.db.run("DELETE FROM projects")
    let back = try lib.openProject(folder: URL(fileURLWithPath: a.folder))
    #expect(back.name == "Course" && back.scene.audios.map(\.name) == ["MIC"])
    #expect(try lib.takes(project: back.id).map(\.number) == [1])
    #expect(throws: (any Error).self) { try lib.openProject(folder: home) }   // no project.json there

    // Asking for that folder under another name doesn't rename the project in its project.json.
    try lib.db.run("DELETE FROM projects WHERE id = ?", [back.id])
    #expect(throws: (any Error).self) { try lib.createProject(name: "Other", folder: URL(fileURLWithPath: a.folder)) }
    #expect(try lib.openProject(folder: URL(fileURLWithPath: a.folder)).name == "Course")
}

@Test func agentsCanOnlyPutProjectsInNewEmptyOrProjectFolders() throws {
    let base = tempDir()
    let fm = FileManager.default
    #expect(throws: (any Error).self) { try MCPServer.agentProjectFolder("relative/path") }
    #expect(try MCPServer.agentProjectFolder(base.path + "/new/../New") == base.appendingPathComponent("New").standardizedFileURL)
    try fm.createDirectory(at: base.appendingPathComponent("Empty"), withIntermediateDirectories: true)
    try Data().write(to: base.appendingPathComponent("Empty/.DS_Store"))
    #expect((try? MCPServer.agentProjectFolder(base.appendingPathComponent("Empty").path)) != nil)
    try fm.createDirectory(at: base.appendingPathComponent("Documents"), withIntermediateDirectories: true)
    try Data("tax".utf8).write(to: base.appendingPathComponent("Documents/2026.pdf"))
    #expect(throws: (any Error).self) { try MCPServer.agentProjectFolder(base.appendingPathComponent("Documents").path) }
    #expect(throws: (any Error).self) { try MCPServer.agentProjectFolder(base.appendingPathComponent("Documents/2026.pdf").path) }
    try Data("{}".utf8).write(to: base.appendingPathComponent("Documents/project.json"))
    #expect((try? MCPServer.agentProjectFolder(base.appendingPathComponent("Documents").path)) != nil)
}

@Test func takeNumbersAreReservedOnDisk() throws {
    let lib = try Library(home: tempDir(), root: tempDir())
    let p = try lib.createProject(name: "P")
    try Data().write(to: p.takesFolder.appendingPathComponent("2026 notes.txt"))   // a file, not take 2026
    #expect(try lib.newTakeFolder(in: p).number == 1)
    // That start failed (no folder was made): the same process gets the number again instead of skipping it.
    #expect(try lib.newTakeFolder(in: p).number == 1)
    // Another live process holds 1 (launchd stands in for it): this one gets 2.
    try "1".write(to: p.takesFolder.appendingPathComponent(".take-1"), atomically: true, encoding: .utf8)
    let (n, folder) = try lib.newTakeFolder(in: p)
    #expect(n == 2)
    // A marker left by a process that is gone doesn't hold its number.
    try "999999".write(to: p.takesFolder.appendingPathComponent(".take-2"), atomically: true, encoding: .utf8)
    #expect(try lib.newTakeFolder(in: p).number == 2)
    // Once the take exists, its marker (and older ones) are cleaned up by the next reservation.
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    #expect(try lib.newTakeFolder(in: p).number == 3)
    #expect(try FileManager.default.contentsOfDirectory(atPath: p.takesFolder.path).filter { $0.hasPrefix(".take-") } == [".take-3"])

    // Another process has just created the marker and not written its pid yet: that number is taken.
    try Data().write(to: p.takesFolder.appendingPathComponent(".take-4"))
    let fresh = try lib.newTakeFolder(in: p)
    #expect(fresh.number == 3)   // our own claim on 3 is reused
    try FileManager.default.createDirectory(at: fresh.folder, withIntermediateDirectories: true)
    #expect(try lib.newTakeFolder(in: p).number == 5)
    // An empty marker that has stayed empty is from a process that died in between: its number is reused.
    try Data().write(to: p.takesFolder.appendingPathComponent(".take-6"))
    try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-Library.markerGrace - 1)],
                                          ofItemAtPath: p.takesFolder.appendingPathComponent(".take-4").path)
    try FileManager.default.removeItem(at: p.takesFolder.appendingPathComponent(".take-5"))
    #expect(try lib.newTakeFolder(in: p).number == 4)
}

@Test func legacyRecorderFolderIsOnlyMovedWhenItIsOurs() throws {
    let fm = FileManager.default
    // Someone else's ~/Movies/Recorder stays where it is.
    var base = tempDir()
    try fm.createDirectory(at: base.appendingPathComponent("Movies/Recorder/Screen grabs"), withIntermediateDirectories: true)
    Library.moveLegacyFolders(home: base.appendingPathComponent("AS/Snatch Cam"), root: base.appendingPathComponent("Movies/Snatch Cam"))
    #expect(fm.fileExists(atPath: base.appendingPathComponent("Movies/Recorder").path))
    // Ours (project folders with takes/) moves.
    base = tempDir()
    try fm.createDirectory(at: base.appendingPathComponent("Movies/Recorder/Course/takes"), withIntermediateDirectories: true)
    Library.moveLegacyFolders(home: base.appendingPathComponent("AS/Snatch Cam"), root: base.appendingPathComponent("Movies/Snatch Cam"))
    #expect(fm.fileExists(atPath: base.appendingPathComponent("Movies/Snatch Cam/Course/takes").path))

    // Stored paths follow, however often it runs, and `_` in the path is not a wildcard.
    let lib = try Library(home: tempDir(), root: tempDir())
    let now = Date()
    for (name, folder) in [("A", "/Users/w_b/Movies/Recorder/A"), ("B", "/Users/wxb/Movies/Recorder/B")] {
        try lib.db.run("INSERT INTO projects (name, folder, scene, created) VALUES (?, ?, '{}', ?)", [name, folder, now])
    }
    for _ in 0..<2 { try lib.rewriteFolders(from: "/Users/w_b/Movies/Recorder", to: "/Users/w_b/Movies/Snatch Cam") }
    #expect(try lib.projects().map(\.folder).sorted() == ["/Users/w_b/Movies/Snatch Cam/A", "/Users/wxb/Movies/Recorder/B"])
}

// MARK: - Rescan

@Test func rescanFollowsRenamesReportsCopiesAndRefusesAMissingDrive() throws {
    let fm = FileManager.default
    let lib = try Library(home: tempDir(), root: tempDir())
    let p = try lib.createProject(name: "P")
    func take(_ name: String, started: Date) throws -> URL {
        let folder = p.takesFolder.appendingPathComponent(name)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try TakeManifest(status: "complete", startedAt: started, startTimecode: "", originHostSeconds: 0, durationSeconds: 5, files: []).save(to: folder)
        return folder
    }
    let six = try take("006 2026-12-08 14.00.00", started: Date(timeIntervalSince1970: 1_000))
    let seven = try take("007 2026-12-08 14.22.10", started: Date(timeIntervalSince1970: 2_000))
    _ = try lib.indexTake(folder: six, project: p)
    let t7 = try lib.indexTake(folder: seven, project: p)
    let said = Transcript(provider: "test", source: "MIC.wav", text: "the intro take", words: [])
    try said.write(to: seven)
    try lib.saveTranscript(said, summary: nil, take: t7.id)
    try lib.setPipeline(PipelineStatus.noSpeech, take: t7.id)

    // Renamed by hand: still take 7, with the same row (so its status and transcript stay), in one rescan.
    let renamed = p.takesFolder.appendingPathComponent("007 intro")
    try fm.moveItem(at: seven, to: renamed)
    var r = try lib.rescan(project: p)
    #expect(r.indexed == 2 && r.removed == 0 && r.skipped.isEmpty)
    let after = try #require(try lib.take(number: 7, project: p.id))
    #expect(after.id == t7.id && after.folder == renamed.path && after.pipeline == PipelineStatus.noSpeech)
    #expect(try lib.search("intro").map(\.id) == [t7.id])

    // A copy has the same number: it is reported, not silently dropped, and the original stays.
    try fm.copyItem(at: renamed, to: p.takesFolder.appendingPathComponent("007 intro copy"))
    r = try lib.rescan(project: p)
    #expect(r.indexed == 2 && r.skipped.count == 1 && r.skipped[0].hasPrefix("007 intro copy"))
    #expect(try lib.take(number: 7, project: p.id)?.folder == renamed.path)
    try fm.removeItem(at: p.takesFolder.appendingPathComponent("007 intro copy"))

    // The drive is unplugged: an error, and the index is untouched.
    let away = URL(fileURLWithPath: p.folder + " (ejected)")
    try fm.moveItem(at: URL(fileURLWithPath: p.folder), to: away)
    #expect(throws: (any Error).self) { try lib.rescan(project: p) }
    #expect(try lib.takes(project: p.id).count == 2)
    try fm.moveItem(at: away, to: URL(fileURLWithPath: p.folder))

    // A deleted folder is removed; an index rebuilt from nothing knows which takes have a transcript.
    try fm.removeItem(at: six)
    #expect(try lib.rescan(project: p).removed == 1)
    try lib.db.run("DELETE FROM takes")
    #expect(try lib.rescan(project: p).indexed == 1)
    #expect(try lib.take(number: 7, project: p.id)?.pipeline == PipelineStatus.done)
}

// MARK: - Import

@Test func importNeverReplacesADifferentClipWithTheSameName() async throws {
    let fm = FileManager.default
    let lib = try Library(home: tempDir(), root: tempDir())
    let p = try lib.createProject(name: "P")
    // Three cards (or one card, formatted in between): each has its own C0001.MP4.
    func clip(_ content: String, card uuid: String) throws -> (ExternalMedia.Suggestion, ExternalMedia.Card) {
        let volume = tempDir()
        let file = volume.appendingPathComponent("DCIM/100MEDIA/C0001.MP4")
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: file)
        let c = ExternalMedia.Clip(path: file.path, name: "C0001.MP4", size: Int64(content.utf8.count))
        return (ExternalMedia.Suggestion(clip: c, imported: false), ExternalMedia.Card(volume: volume, volumeName: "Untitled", volumeUUID: uuid, camera: "Camera", clips: [c]))
    }
    func bring(_ c: (ExternalMedia.Suggestion, ExternalMedia.Card), _ shot: ExternalSync.ShotType = .broll) async throws -> URL {
        try await ExternalMedia.importClip(c.0, shot: shot, card: c.1, project: p, library: lib, progress: nil)
    }
    func text(_ u: URL) -> String? { try? String(contentsOf: u, encoding: .utf8) }
    let lastWeek = try clip("last week", card: "A"), today = try clip("today, longer", card: "B"), sameSize = try clip("LAST WEEK", card: "C")
    let dir = URL(fileURLWithPath: p.folder).appendingPathComponent("external/Camera/b-roll")

    let first = try await bring(lastWeek), second = try await bring(today), third = try await bring(sameSize)
    #expect(Set([first, second, third].map(\.lastPathComponent)) == ["C0001.MP4", "C0001 2.MP4", "C0001 3.MP4"])
    #expect(text(first) == "last week" && text(second) == "today, longer" && text(third) == "LAST WEEK")
    // The same clip again is the copy that is already there, not a fourth file.
    let again = try await bring(lastWeek), againSame = try await bring(sameSize)
    #expect(again == first && againSame == third)
    #expect(try fm.contentsOfDirectory(atPath: dir.path).sorted() == ["C0001 2.MP4", "C0001 3.MP4", "C0001.MP4"])   // and no temp files
    #expect(try lib.importedClips(volume: "A") == ["C0001.MP4|9"])

    // Filed under another shot type: the copy moves there instead of leaving the old one behind; other clips stay.
    let moved = try await bring(today, .angle)
    #expect(moved.path.hasSuffix("external/Camera/angle/C0001.MP4") && text(moved) == "today, longer")
    #expect(try fm.contentsOfDirectory(atPath: dir.path).sorted() == ["C0001 3.MP4", "C0001.MP4"])

    // A copy that fails (card pulled) leaves nothing behind.
    try fm.removeItem(atPath: today.0.clip.path)
    await #expect(throws: (any Error).self) { try await bring(today, .talkingHead) }
    #expect(try fm.contentsOfDirectory(atPath: URL(fileURLWithPath: p.folder).appendingPathComponent("external/Camera/talking-head").path).isEmpty)

    // In a take, both clips become angles; the second doesn't push the first out of take.json.
    let (_, folder) = try lib.newTakeFolder(in: p)
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    try TakeManifest(status: "complete", startedAt: Date(), startTimecode: "", originHostSeconds: 0, durationSeconds: 60, files: []).save(to: folder)
    var a = lastWeek, b = sameSize
    a.0.take = try lib.indexTake(folder: folder, project: p); b.0.take = a.0.take
    _ = try await bring(a, .angle); _ = try await bring(b, .angle); _ = try await bring(a, .angle)
    #expect(try TakeManifest.load(folder).files.map(\.name) == ["external/Camera/angle/C0001 2.MP4", "external/Camera/angle/C0001.MP4"])
}

// MARK: - External clips

@Test func clipsMatchTakesOnlyWhenTheyReallyOverlap() throws {
    let lib = try Library(home: tempDir(), root: tempDir())
    func at(_ s: Double) -> Date { Date(timeIntervalSince1970: 1_800_000_000 + s) }
    func take(_ n: Int, _ start: Double, _ dur: Double) -> TakeRecord {
        TakeRecord(id: n, projectID: 1, number: n, folder: "/takes/\(n)", startedAt: at(start), durationSeconds: dur, status: "complete", problems: 0, files: [])
    }
    func clip(_ name: String, _ start: Double, _ dur: Double) -> ExternalMedia.Clip {
        var c = ExternalMedia.Clip(path: "/Volumes/X/DCIM/\(name)", name: name, size: 1); c.start = at(start); c.duration = dur; return c
    }
    func suggest(_ clips: [ExternalMedia.Clip]) -> [String: ExternalMedia.Suggestion] {
        let card = ExternalMedia.Card(volume: URL(fileURLWithPath: "/Volumes/X"), volumeName: "X", volumeUUID: "X", camera: "Camera", clips: clips)
        return Dictionary(uniqueKeysWithValues: ExternalMedia.suggest(card, takes: takes, library: lib).map { ($0.clip.name, $0) })
    }
    let takes = [take(3, 10_000, 600), take(4, 11_000, 300), take(5, 12_000, 300)]

    // Five minutes of b-roll that ended 100 s before take 3 is not an angle of take 3.
    var s = suggest([clip("broll", 9_600, 300), clip("inside", 10_100, 60), clip("rolling", 10_900, 1_500)])
    #expect(s["broll"]?.take == nil && s["broll"]?.offset == nil)
    #expect(s["inside"]?.take?.number == 3 && s["inside"]?.offset == 100 && s["inside"]?.volumeUUID == "X")
    // A camera left rolling through two takes says so.
    #expect(s["rolling"]?.take?.number == 4 && s["rolling"]?.alsoIn.map(\.number) == [5])

    // A camera whose clock is a minute slow: started with take 3, but the clocks say it ended before the take began.
    // One shift for the whole card puts it in the take; it does not pull the b-roll in with it.
    s = suggest([clip("slow clock", 9_940, 30), clip("broll", 9_540, 300)])
    #expect(s["slow clock"]?.take?.number == 3 && s["slow clock"]?.offset == 0)
    #expect(s["broll"]?.take == nil)
    // Further out than the tolerance is not the same moment.
    #expect(suggest([clip("yesterday", 10_000 - 86_400, 30)])["yesterday"]?.take == nil)
}

@Test func externalClipSyncsWhenTheClockIsFarOffAndItStartsSilent() async throws {
    var rng = SeededRNG(seed: 4)
    let rate = 48_000, total = 60 * rate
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
    // The clip starts 4.0 s into the take and hears nothing but hiss for its first 12 s (the camera was across the room).
    var heard = signal[(4 * rate)...].map { $0 * 0.5 + Float.random(in: -0.02...0.02, using: &rng) }
    for j in 0..<(12 * rate) { heard[j] = Float.random(in: -0.02...0.02, using: &rng) }
    try write(heard, clip)
    // The camera's clock is 100 s out: inside the matching tolerance, far outside the old ±15 s search.
    let r = await ExternalSync.align(clip: clip, takeAudio: mic, clockOffset: 104, window: ExternalMedia.clockTolerance)
    #expect(r.method == "audio")
    #expect(abs(r.offset - 4.0) < 0.005, "offset \(r.offset)")
}

@Test func clipDriftIsMeasuredAtBothEndsOfTheOverlap() async throws {
    var rng = SeededRNG(seed: 9)
    let rate = 8_000, seconds = 420
    var signal = [Float](repeating: 0, count: seconds * rate)
    var i = 0
    while i < signal.count {
        let len = Int.random(in: rate / 10...rate / 2, using: &rng), gap = Int.random(in: rate / 20...rate / 3, using: &rng)
        let amp = Float.random(in: 0.1...0.6, using: &rng)
        for j in i..<min(signal.count, i + len) { signal[j] = amp * Float.random(in: -1...1, using: &rng) }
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
    try write(signal, mic)
    // The clip starts 5 s into the take and its clock runs 300 ppm fast: clip second t is take second 5 + t·(1 + 300e-6).
    let d = 300e-6, clipLength = 400.0
    let clipSamples = (0..<Int(clipLength) * rate).map { k -> Float in
        let x = (5 + Double(k) / Double(rate) * (1 + d)) * Double(rate)
        let k0 = Int(x), frac = Float(x - Double(k0))
        guard k0 + 1 < signal.count else { return 0 }
        return (signal[k0] * (1 - frac) + signal[k0 + 1] * frac) * 0.5 + Float.random(in: -0.01...0.01, using: &rng)
    }
    try write(clipSamples, clip)
    let measured = try #require(await ExternalSync.drift(clip: clip, takeAudio: mic, offset: 5, clipDuration: clipLength, takeDuration: Double(seconds)))
    #expect(abs(measured - d) < 20e-6, "measured \(measured * 1e6) ppm")
    // Too short an overlap to tell drift from noise: no figure at all.
    #expect(await ExternalSync.drift(clip: clip, takeAudio: mic, offset: 5, clipDuration: 200, takeDuration: Double(seconds)) == nil)
    // A frame or more apart by the end is worth a note on the take; a few milliseconds is not.
    #expect(ExternalMedia.driftWarning(clip: "a.mov", drift: 300e-6, overlap: 395) == "a.mov: its clock drifts +300 ppm against the take's mic, so it is in sync at the start and 118 ms early by the end")
    #expect(ExternalMedia.driftWarning(clip: "a.mov", drift: 20e-6, overlap: 600) == nil)
}

@Test func sleepIsWatchedWithoutAnAppKitRunLoop() {
    #expect(SleepWatcher.event(for: SleepWatcher.systemWillSleep) == .willSleep)
    #expect(SleepWatcher.event(for: SleepWatcher.systemHasPoweredOn) == .didWake)
    #expect(SleepWatcher.event(for: SleepWatcher.canSystemSleep) == nil)   // only a question; acknowledged, not a sleep
    // Registering works in a plain process (this test runner has no NSApplication), and tears down cleanly.
    var w = SleepWatcher { _ in }
    #expect(w != nil)
    w = nil
}

@Test func trashingATakeWhoseFolderIsGoneDropsOnlyItsRow() throws {
    let lib = try Library(home: tempDir(), root: tempDir())
    let t = try testTake(lib)
    try FileManager.default.removeItem(atPath: t.folder)   // deleted by hand in the Finder
    #expect(try lib.trash(take: t) == nil)
    #expect(try lib.take(id: t.id) == nil)
    // A take on a drive that is not mounted stays listed: its folder's parent is missing too.
    let away = try testTake(lib)
    try FileManager.default.removeItem(at: URL(fileURLWithPath: away.folder).deletingLastPathComponent())
    #expect(throws: (any Error).self) { try lib.trash(take: away) }
    #expect(try lib.take(id: away.id) != nil)
}

// MARK: - Recovery outcomes

@Test func recoveryOnlyMarksATakeRecoveredWhenItWas() async throws {
    let fm = FileManager.default
    let dir = tempDir()
    // A WAV whose header was never patched (1000 frames on disk), and a movie.
    var h = Data()
    func u16(_ v: UInt16) { var x = v.littleEndian; h.append(Data(bytes: &x, count: 2)) }
    func u32(_ v: UInt32) { var x = v.littleEndian; h.append(Data(bytes: &x, count: 4)) }
    h.append(Data("RIFF".utf8)); u32(0); h.append(Data("WAVE".utf8))
    h.append(Data("fmt ".utf8)); u32(16); u16(1); u16(2); u32(48_000); u32(48_000 * 6); u16(6); u16(24)
    h.append(Data("data".utf8)); u32(0)
    h.append(Data(count: 1000 * 6))
    try h.write(to: dir.appendingPathComponent("MIC.wav"))
    try Data("fragments".utf8).write(to: dir.appendingPathComponent("SCREEN.mov"))
    try Data().write(to: dir.appendingPathComponent("SYSTEM.wav"))   // opened, never written to
    var m = TakeManifest(status: "recording", startedAt: Date(), startTimecode: "", originHostSeconds: 0,
                         files: [.init(name: "SCREEN.mov", kind: "video"), .init(name: "MIC.wav", kind: "audio"), .init(name: "SYSTEM.wav", kind: "audio")])
    m.pid = 999_999
    try m.save(to: dir)

    // The disk is full: the movie can't be finished. The take must stay retryable, however often that happens.
    struct DiskFull: Error {}
    for _ in 0..<2 {
        await #expect(throws: (any Error).self) { try await Recovery.recover(dir, force: false) { _ in throw DiskFull() } }
    }
    m = try TakeManifest.load(dir)
    #expect(m.status == "recording")
    #expect(m.report?.problems.filter { $0.hasPrefix(Recovery.failedPrefix) }.count == 1)   // the reason, once
    #expect(Recovery.findInterrupted(under: dir) == [dir])

    // Another process is recovering it right now: hands off.
    let fd = open(dir.appendingPathComponent(".recovery.lock").path, O_CREAT | O_RDWR, 0o644)
    #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)
    await #expect(throws: Recovery.Busy.self) { try await Recovery.recover(dir, force: false) { _ in 12 } }
    #expect(try TakeManifest.load(dir).status == "recording")
    flock(fd, LOCK_UN); close(fd)

    // Space was made. The WAV was already fixed by the first attempt and keeps its length; the empty one is a note.
    let r = try await Recovery.recover(dir, force: false) { _ in 12 }
    #expect(r.files["SCREEN.mov"] == 12 && abs((r.files["MIC.wav"] ?? 0) - 1000.0 / 48_000) < 1e-9 && r.files["SYSTEM.wav"] == nil)
    m = try TakeManifest.load(dir)
    #expect(m.status == "recovered" && m.durationSeconds == r.durationSeconds)
    #expect(m.report?.problems.contains { $0.hasPrefix(Recovery.failedPrefix) } == false)
    #expect(m.report?.problems.contains { $0.hasPrefix("SYSTEM.wav") } == true)
    #expect(try fm.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix(".") }.isEmpty)   // no lock, progress or temp files
    await #expect(throws: Recovery.Busy.self) { try await Recovery.recover(dir) }   // not interrupted any more
}

@Test func recoveryPassReportsFailuresAndKeepsGoing() async throws {
    struct DiskFull: Error {}
    let a = URL(fileURLWithPath: "/x/001"), b = URL(fileURLWithPath: "/x/002"), c = URL(fileURLWithPath: "/x/003")
    var indexed: [URL] = []
    let s = await Recovery.recover([a, b, c], with: { t in
        switch t {
        case a: throw DiskFull()
        case b: throw Recovery.Busy(description: "being recovered by another process")
        default: return Recovery.Result(folder: t.path, durationSeconds: 5)
        }
    }, after: { indexed.append($0) })
    #expect(s.recovered.map(\.folder) == [c.path])
    #expect(s.failed.count == 1 && s.failed[0].hasPrefix("001: "))   // the busy one is nobody's failure
    #expect(indexed == [a, b, c])   // every take is re-indexed, whatever happened to it
}

@Test func reusedPidsDoNotBlockRecovery() throws {
    #expect(Recovery.isAlive(getpid(), since: Date()))
    // A take from last year can't be being recorded by a process that started today, whatever its pid.
    #expect(!Recovery.isAlive(getpid(), since: Date(timeIntervalSinceNow: -365 * 86_400)))
    // launchd is alive, but it is not this user's recorder.
    #expect(!Recovery.isAlive(1))
    // --force lists takes whose recorder looks alive too.
    let dir = tempDir()
    var m = TakeManifest(status: "recording", startedAt: Date(), startTimecode: "", originHostSeconds: 0, files: [])
    m.pid = getpid()
    try m.save(to: dir)
    #expect(Recovery.findInterrupted(under: dir).isEmpty && Recovery.findInterrupted(under: dir, includingLive: true) == [dir])
}

// MARK: - The take being recorded

@Test func takeBeingRecordedKeepsItsRatingAndCannotBeTrashed() async throws {
    let lib = try Library(home: tempDir(), root: tempDir())
    let p = try lib.createProject(name: "P")
    let (_, folder) = try lib.newTakeFolder(in: p)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    // What a running TakeSession has on disk, and keeps in memory: no rating in it.
    var session = TakeManifest(status: "recording", startedAt: Date(), startTimecode: "", originHostSeconds: 0, files: [])
    session.pid = getpid()
    try session.save(to: folder)
    let t = try lib.indexTake(folder: folder, project: p)
    #expect(lib.isBeingRecorded(folder))

    // B is pressed on it in the Takes list (or an agent calls rate_take).
    #expect(try lib.rate(take: t, .bad, note: "coughed").rating == .bad)
    #expect(try TakeManifest.load(folder).rating == nil)   // take.json is the recorder's until it stops
    #expect(throws: (any Error).self) { try lib.trash(take: t) }
    #expect(FileManager.default.fileExists(atPath: folder.path))
    #expect(try lib.take(id: t.id) != nil)
    // Nor is it sent for transcription while its files are still growing (queued from the app, or transcribe_take).
    let pipeline = PostTakePipeline(library: lib)
    pipeline.providers = (FakeTranscriber(), nil)
    #expect(pipeline.enqueue(folder: t.folder) == false)
    await #expect(throws: (any Error).self) { try await pipeline.process(t) }
    #expect(try lib.take(id: t.id)?.pipeline == nil)

    // A marker rewrites take.json from the session's copy; a re-index in between keeps the rating.
    session.markers = [.init(seconds: 3, label: nil)]
    try session.save(to: folder)
    #expect(try lib.indexTake(folder: folder, project: p).rating == .bad)

    // Stop: the session writes its final manifest (still without a rating), then the take is indexed again.
    session.status = "complete"; session.durationSeconds = 9
    try session.save(to: folder)
    let done = try lib.indexTake(folder: folder, project: p)
    #expect(done.status == "complete" && done.rating == .bad && done.note == "coughed")
    let saved = try TakeManifest.load(folder)
    #expect(saved.rating == .bad && saved.note == "coughed" && saved.markers?.count == 1)   // and it is in the sidecar now

    // From here take.json is the truth again: clearing the rating sticks.
    #expect(try lib.rate(take: done, nil).rating == nil)
    #expect(try lib.indexTake(folder: folder, project: p).rating == nil)
}

// MARK: - Errors that used to vanish

@Test func titleErrorsAndUnindexedTakesAreNotLost() throws {
    let lib = try Library(home: tempDir(), root: tempDir())
    let p = try lib.createProject(name: "P")
    let (_, folder) = try lib.newTakeFolder(in: p)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try TakeManifest(status: "complete", startedAt: Date(), startTimecode: "", originHostSeconds: 0, durationSeconds: 3, files: []).save(to: folder)
    // Indexing failed when the take stopped: the transcription queue can still find the take by its folder.
    #expect(try lib.take(folder: folder.path) == nil)
    let t = try lib.indexTake(at: folder.path)
    #expect(t.projectID == p.id && t.number == 1)
    #expect(throws: (any Error).self) { try lib.indexTake(at: "/nowhere/001 x") }
    // A title that failed stays on the take, through a re-index, until the next run clears it.
    try lib.setTitleError("xAI: 401 unauthorized", take: t.id)
    #expect(try lib.indexTake(folder: folder, project: p).titleError == "xAI: 401 unauthorized")
    try lib.setTitleError(nil, take: t.id)
    #expect(try lib.take(id: t.id)?.titleError == nil)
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
    await Poll.$sleep.withValue(noSleep) {
        await HTTP.$transport.withValue(stuck) {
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
    await #expect(throws: SnatchError.self) { _ = try await Deadline.run(seconds: 0.1, "job") { await blockedCall(seconds: 30); return 1 } }
    // Far below the work's 30 s and the sleeps' 60 s, with room for a busy runner to schedule the test.
    #expect(Date().timeIntervalSince(started) < 20)
    #expect(try await Deadline.run(seconds: 5, "job") { 42 } == 42)
    // Cancelling the caller cancels the work and returns at once.
    let outer = Task { try await Deadline.run(seconds: 60, "job") { try await Task.sleep(for: .seconds(60)); return 1 } }
    outer.cancel()
    await #expect(throws: CancellationError.self) { _ = try await outer.value }
    #expect(Date().timeIntervalSince(started) < 20)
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

/// Work that ignores cancellation, as a provider stuck in a blocking call would. It blocks a GCD thread, not a Swift
/// concurrency one: with only a few of those (a 3-core CI runner), a test holding one starves the code it tests.
func blockedCall(seconds: Double) async {
    await withCheckedContinuation { c in DispatchQueue.global().async { usleep(useconds_t(seconds * 1_000_000)); c.resume() } }
}

/// A summarizer that ignores cancellation, as a provider stuck in a blocking call would.
struct StubbornSummarizer: Summarizer {
    let name = "stubborn"
    func complete(system: String, user: String) async throws -> String { await blockedCall(seconds: 0.6); return "# A title\n\nWhat was said." }
}

@Test func aJobPastItsDeadlineWritesNothingMore() async throws {
    let lib = try Library(home: tempDir(), root: tempDir())
    let t = try testTake(lib)
    let pipeline = PostTakePipeline(library: lib)
    pipeline.providers = (FakeTranscriber(), StubbornSummarizer())
    pipeline.deadline = { _ in 0.2 }
    pipeline.enqueue(folder: t.folder)
    await pipeline.waitForQueue()
    try await Task.sleep(for: .seconds(1))   // the abandoned worker has come back from its summarizer by now
    let folder = URL(fileURLWithPath: t.folder)
    #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("summary.md").path))
    #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("segments.json").path))
    #expect(try lib.take(id: t.id)?.pipeline?.contains("took longer") == true)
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
    Credentials.$vault.withValue(vault) {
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
    Credentials.$vault.withValue(Credentials.Vault(store: store, env: ["SNATCH_HOME": "/tmp/x"])) {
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

// MARK: - Coverage for small pure pieces (#83)

@Test func titleRepliesBecomeOneCleanTitleLine() {
    #expect(SummaryPrompt.markdown(fromReply: "Setting Up The Camera Rig") == "## Title\nSetting Up The Camera Rig\n")
    // Models wrap titles in quotes, Markdown and trailing periods, or put a heading first.
    #expect(SummaryPrompt.markdown(fromReply: "\"Fixing the audio sync.\"") == "## Title\nFixing the audio sync\n")
    #expect(SummaryPrompt.markdown(fromReply: "# Title\n\n**Intro to the course**\nMore text") == "## Title\nIntro to the course\n")
    #expect(SummaryPrompt.markdown(fromReply: "  \n  Title: Wrap up  ") == "## Title\nTitle: Wrap up\n")
}

@Test func displaysAreEncodedAtTheirSizeOrScaledToTheLongEdge() {
    var o = SceneOutput(source: fakeCatalog()[0], name: "SCREEN")
    o.maxLongEdge = nil
    #expect(Scene.encodedSize(o, native: (5120, 2880)) == (5120, 2880))           // native
    o.maxLongEdge = 3840
    #expect(Scene.encodedSize(o, native: (5120, 2880)) == (3840, 2160))           // scaled, aspect kept
    #expect(Scene.encodedSize(o, native: (1920, 1080)) == (1920, 1080))           // never scaled up
    #expect(Scene.encodedSize(o, native: (1440, 2560)) == (1440, 2560))           // portrait under the edge
    o.size = [1280, 720]
    #expect(Scene.encodedSize(o, native: (5120, 2880)) == (1280, 720))            // an explicit size wins
}

@Test func projectQueriesMatchOnlyWhenThereIsOneCandidate() throws {
    let lib = try Library(home: tempDir(), root: tempDir())
    let course = try lib.createProject(name: "Course Intro"), outro = try lib.createProject(name: "Course Outro")
    let podcast = try lib.createProject(name: "Podcast")
    #expect(try lib.findProject("course intro")?.id == course.id)   // exact, any case
    #expect(try lib.findProject("Course") == nil)                    // a prefix of two: ambiguous, not the first
    #expect(try lib.findProject("outro")?.id == outro.id)            // a unique substring
    #expect(try lib.findProject("pod")?.id == podcast.id)
    #expect(try lib.findProject("o") == nil)                         // in all three
    #expect(try lib.findProject("nothing") == nil)
}

@Test func movieTimecodeSampleCarriesTheFrameNumber() throws {
    let origin = TakeOrigin(host: CMTime(seconds: 100, preferredTimescale: 1_000_000_000), wall: Date())
    let frame = CMTime(value: 1001, timescale: 30000)
    let (input, sample) = try VideoFileWriter.makeTimecode(origin: origin, fps: 30, frameDuration: frame, frameNumber: 1_234_567)
    #expect(input.mediaType == .timecode)
    #expect(sample.presentationTimeStamp == origin.host && sample.duration == frame)
    var raw = Int32(0)
    let block = try #require(sample.dataBuffer)
    #expect(CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: 4, destination: &raw) == noErr)
    #expect(Int32(bigEndian: raw) == 1_234_567)   // stored big-endian, as QuickTime wants
    let desc = try #require(sample.formatDescription)
    #expect(CMTimeCodeFormatDescriptionGetFrameQuanta(desc) == 30)
    #expect(CMTimeCodeFormatDescriptionGetFrameDuration(desc) == frame)
}

@Test func syncFallsBackToTheClockWhenTheSoundDoesNotMatch() async throws {
    var rng = SeededRNG(seed: 11)
    let rate = 8_000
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
    // Two unrelated recordings: steady hiss on one, a tone on the other. Nothing to line up.
    try write((0..<(30 * rate)).map { _ in Float.random(in: -0.05...0.05, using: &rng) }, mic)
    try write((0..<(20 * rate)).map { Float(sin(Double($0) * 0.2)) * 0.3 }, clip)
    let r = await ExternalSync.align(clip: clip, takeAudio: mic, clockOffset: 3.25)
    #expect(r.method == "clock" && r.offset == 3.25)
    // A clip with no sound at all is the same.
    let silent = dir.appendingPathComponent("silent.mov")
    try Data().write(to: silent)
    #expect(await ExternalSync.align(clip: silent, takeAudio: mic, clockOffset: -2).method == "clock")
}
