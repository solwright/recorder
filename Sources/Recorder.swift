import SwiftUI
import AVFoundation
import AppKit
import UniformTypeIdentifiers

// MARK: the script
struct Line: Codable { let say: String; let note: String; let hold: Bool }
struct Job: Codable, Identifiable, Equatable {
  let id, title, sub: String; let wide: Bool; let seconds: Int; let lines: [Line]
  static func == (a: Job, b: Job) -> Bool { a.id == b.id }
  /// The id's the start of a clip's file name, so nothing in it can point at another folder.
  var safe: Bool { !id.isEmpty && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") } }
}
/// What it's been up to, for when something goes wrong. It never leaves your Mac.
var logFile = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Recorder.log")
/// A made-up script that comes with the app. Only the checks and pictures use it.
let sample = Bundle.main.url(forResource: "sample", withExtension: "json")
func loadJobs() -> [Job] {
  guard let sample, let d = try? Data(contentsOf: sample), let j = try? JSONDecoder().decode([Job].self, from: d) else { print("sample.json isn't in the app. Build it again with make.sh."); exit(1) }
  return j
}
func takeNumbers(of job: Job, in dir: URL) -> [Int] {
  let all = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
  return all.compactMap { n -> Int? in
    guard n.hasPrefix(job.id + "-"), n.hasSuffix(".mov") else { return nil }
    return Int(n.dropFirst(job.id.count + 1).dropLast(4)).flatMap { (1..<1_000_000).contains($0) ? $0 : nil }
  }.sorted()
}
func takes(of job: Job, in dir: URL) -> Int { takeNumbers(of: job, in: dir).last ?? 0 }
/// The bit of a take where one line was said.
struct Clip: Equatable { let url: URL; let take, cue: Int; let from: Double; let to: Double? }
struct Cue: Codable {
  let line: Int; let at: Double; let say: String; var binned: Bool?
  static func file(_ take: URL) -> URL { take.deletingPathExtension().appendingPathExtension("json") }
  /// Anything that couldn't be real is left out, in case the film's come from somebody else.
  static func read(_ take: URL) -> [Cue] { ((try? JSONDecoder().decode([Cue].self, from: Data(contentsOf: file(take)))) ?? []).filter { (1..<1_000_000).contains($0.line) && (0..<1_000_000).contains($0.at) } }
  static func write(_ c: [Cue], _ take: URL) throws { let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]; try e.encode(c).write(to: file(take), options: .atomic) }
}
/// Every line's newest clip that hasn't been deleted. If a line was said twice in one take, it's the second go.
func newestClips(of job: Job, in dir: URL) -> [Int: Clip] {
  var out: [Int: Clip] = [:]
  for n in takeNumbers(of: job, in: dir) {
    let url = dir.appendingPathComponent("\(job.id)-\(n).mov"), cues = Cue.read(url)
    for (i, c) in cues.enumerated() where c.binned != true {
      // It goes with its words, so a clip follows its line if the script's changed around it.
      let to = i + 1 < cues.count ? cues[i + 1].at : nil, same = job.lines.indices.contains(c.line - 1) && job.lines[c.line - 1].say == c.say
      guard let i0 = job.lines.isEmpty ? 0 : same ? c.line - 1 : job.lines.firstIndex(where: { $0.say == c.say }), (to ?? .infinity) - c.at >= 0.5 else { continue }
      out[i0] = Clip(url: url, take: n, cue: i, from: c.at, to: to)
    }
  }
  return out
}
/// Deleting a clip only marks its bit of the film. Once there's nothing left in a take, the whole film goes in the Mac's Bin.
/// Gives back how to undo it.
func bin(_ c: Clip) throws -> () -> Void {
  var cues = Cue.read(c.url); let before = cues
  guard cues.indices.contains(c.cue) else { throw CocoaError(.fileReadCorruptFile) }
  cues[c.cue].binned = true
  let left = cues.indices.contains { cues[$0].binned != true && ($0 + 1 < cues.count ? cues[$0 + 1].at : .infinity) - cues[$0].at >= 0.5 }
  if left { try Cue.write(cues, c.url); return { try? Cue.write(before, c.url) } }
  return try trash([c.url, Cue.file(c.url)])
}
func clock(_ s: Double) -> String { String(format: "%d:%02d", Int(s) / 60, Int(s) % 60) }
func note(_ s: String) {
  let u = logFile, row = "\(Date()) \(s)\n"
  if let h = try? FileHandle(forWritingTo: u) { h.seekToEndOfFile(); h.write(row.data(using: .utf8)!); try? h.close() }
  else { try? row.write(to: u, atomically: true, encoding: .utf8) }
}

// MARK: moving on when you pause
/// Fed the mic level ten times a second. Says yes once you've said about enough of the line and then stopped.
struct Pace {
  var floor: Float = -50, spoken = 0.0, quiet = 0.0
  static let pause = 0.9
  static func need(_ say: String) -> Double { max(0.6, Double(say.split(separator: " ").count) / 212 * 60 * 0.6) }
  mutating func reset() { spoken = 0; quiet = 0 }
  mutating func hear(_ db: Float, need: Double, step: Double = 0.1) -> Bool {
    let level = max(db, -60)
    floor = level < floor ? floor + (level - floor) * 0.3 : min(floor + 0.05, -30)
    if level > floor + 12 { spoken += step; quiet = 0 } else { quiet += step }
    return spoken >= need && quiet >= Self.pause
  }
}

// MARK: one take, written straight from the pictures and sound as they come in
/// The camera's never touched to start or stop a take. Letting macOS record the file itself flipped the camera back to wide.
final class Take {
  let url: URL
  private var writer: AVAssetWriter?, video: AVAssetWriterInput?, audio: AVAssetWriterInput?, from = CMTime.invalid
  private(set) var dropped = 0, problem: Error?
  /// While it's held nothing's written, and what comes after is moved up so there's no hole in the film.
  private var held = false, back = false, gap = CMTime.zero, last = CMTime.zero, heardTo = CMTime.zero, soundFrom = CMTime.zero
  init(_ url: URL) { self.url = url }

  func picture(_ b: CMSampleBuffer) {
    guard problem == nil, !held, let f = CMSampleBufferGetFormatDescription(b) else { return }
    let at = CMSampleBufferGetPresentationTimeStamp(b)
    if writer == nil { do { try open(f, at: at) } catch { problem = error; return } }
    else if back { let next = last + CMTime(value: 1, timescale: 30); gap = at - next; soundFrom = max(heardTo, next) }
    back = false; last = at - gap
    add(b, to: video)
  }
  func hold() { held = true }
  func carryOn() { held = false; back = true }
  private func moved(_ b: CMSampleBuffer) -> CMSampleBuffer? {
    if gap == .zero { return b }
    guard let t = try? b.sampleTimingInfos() else { return nil }
    return try? CMSampleBuffer(copying: b, withNewTiming: t.map { .init(duration: $0.duration, presentationTimeStamp: $0.presentationTimeStamp - gap, decodeTimeStamp: .invalid) })
  }
  func sound(_ b: CMSampleBuffer) {
    let at = CMSampleBufferGetPresentationTimeStamp(b)
    guard problem == nil, writer != nil, !held, !back, at >= from, at - gap >= soundFrom else { return }
    heardTo = at - gap + CMSampleBufferGetDuration(b)
    add(b, to: audio)
  }
  private func open(_ f: CMFormatDescription, at t: CMTime) throws {
    let d = CMVideoFormatDescriptionGetDimensions(f), w = try AVAssetWriter(outputURL: url, fileType: .mov)
    let v = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: Int(d.width), AVVideoHeightKey: Int(d.height),
      AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 60_000_000, AVVideoExpectedSourceFrameRateKey: 30]], sourceFormatHint: f)
    let a = AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 192_000])
    for i in [v, a] { i.expectsMediaDataInRealTime = true; w.add(i) }
    // Saved in pieces, so a take survives the app being closed halfway through.
    w.movieFragmentInterval = CMTime(value: 2, timescale: 1)
    guard w.startWriting() else { throw w.error ?? CocoaError(.fileWriteUnknown) }
    w.startSession(atSourceTime: t); from = t; writer = w; video = v; audio = a
  }
  private func add(_ b: CMSampleBuffer, to i: AVAssetWriterInput?) {
    guard let i, let b = moved(b) else { return }
    if i.isReadyForMoreMediaData { if !i.append(b) { problem = writer?.error } } else { dropped += 1 }
  }
  func finish(_ then: @escaping (URL, Error?) -> Void) {
    guard let w = writer, problem == nil else { return then(url, problem ?? CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: "No picture came in."])) }
    video?.markAsFinished(); audio?.markAsFinished()
    w.finishWriting { then(self.url, w.status == .completed ? nil : w.error) }
  }
}

// MARK: the camera
final class Camera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
  let session = AVCaptureSession(), pictures = AVCaptureVideoDataOutput(), sound = AVCaptureAudioDataOutput()
  private let frames = DispatchQueue(label: "frames", qos: .userInteractive)
  private var take: Take?, seen = CMVideoDimensions(width: 0, height: 0), locked = false
  /// The shape of the pictures going into the film, and what the camera's really sending, not what it says it's set to.
  var shaped: ((_ film: CMVideoDimensions, _ sent: CMVideoDimensions) -> Void)?
  /// A take's gone wrong halfway through, like a full disk or a drive that's been pulled out.
  var failed: (() -> Void)?
  private var cutter: Cutter?
  let queue = DispatchQueue(label: "camera")
  private var device: AVCaptureDevice?, camInput: AVCaptureDeviceInput?, micInput: AVCaptureDeviceInput?
  /// Every screen draws its own picture from what's coming in. One shared picture went blank when it moved between screens.
  private let screens = NSHashTable<AVSampleBufferDisplayLayer>.weakObjects()
  func show(on l: AVSampleBufferDisplayLayer) { frames.async { self.screens.add(l) } }
  private func draw(_ b: CMSampleBuffer) {
    guard let px = CMSampleBufferGetImageBuffer(b), let f = CMSampleBufferGetFormatDescription(b), !screens.allObjects.isEmpty else { return }
    var t = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(b), decodeTimeStamp: .invalid), copy: CMSampleBuffer?
    CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: px, formatDescription: f, sampleTiming: &t, sampleBufferOut: &copy)
    guard let copy, let a = CMSampleBufferGetSampleAttachmentsArray(copy, createIfNecessary: true) as? [NSMutableDictionary] else { return }
    a.first?[kCMSampleAttachmentKey_DisplayImmediately] = true
    for l in screens.allObjects { if l.status == .failed { l.flush() }; l.enqueue(copy) }
  }
  /// A made-up camera, for rehearsing. Set to nil, it's the real one.
  let pretend: Pretend?
  init(pretend: Pretend? = nil) { self.pretend = pretend; super.init(); pretend?.start(on: frames, picture: { [weak self] in self?.got(picture: $0) }, sound: { [weak self] in self?.take?.sound($0) }) }
  /// Turns on the camera and mic that are picked, the right way up. Does nothing it's already done.
  func open(wide: Bool, camera: Cam, mic: String, then: @escaping (String?) -> Void) {
    let w: Int32 = wide ? 1920 : 1080, h: Int32 = wide ? 1080 : 1920
    if let pretend { return frames.async {
      pretend.laptop = camera.laptop
      guard let p = plan(pretend.offers, for: w, h, laptop: camera.laptop) else { return then("This camera can't film \(w) x \(h).") }
      pretend.own = p.at; self.seen = .init(width: 0, height: 0); self.cutter = p.cut ? Cutter(w, h) : nil; pretend.on = true; then(nil)
    } }
    queue.async {
      if let t = self.swap(to: camera) { return then(t) }
      if self.session.outputs.isEmpty {
        AVCaptureDevice.centerStageControlMode = .app
        AVCaptureDevice.isCenterStageEnabled = false
        self.session.beginConfiguration()
        guard self.session.canAddOutput(self.pictures), self.session.canAddOutput(self.sound) else { self.session.commitConfiguration(); return then("The camera won't open. Close anything else that's using it.") }
        self.session.addOutput(self.pictures); self.session.addOutput(self.sound)
        self.pictures.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        self.pictures.alwaysDiscardsLateVideoFrames = false
        self.sound.audioSettings = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false]
        self.pictures.setSampleBufferDelegate(self, queue: self.frames); self.sound.setSampleBufferDelegate(self, queue: self.frames)
        self.session.commitConfiguration()
      }
      self.swapMic(mic)
      then(self.shape(w, h, laptop: camera.laptop))
    }
  }
  private func swap(to c: Cam) -> String? {
    if let device, device.uniqueID == c.id, device.isConnected { return nil }
    guard let cam = AVCaptureDevice(uniqueID: c.id) else { return "I can’t find \(c.name). Check it’s plugged in and switched on." }
    if session.isRunning { session.stopRunning() }
    if locked { device?.unlockForConfiguration(); locked = false }
    session.beginConfiguration(); defer { session.commitConfiguration() }
    if let old = camInput { session.removeInput(old); camInput = nil; device = nil }
    do {
      let i = try AVCaptureDeviceInput(device: cam)
      guard session.canAddInput(i) else { return "\(c.name) won’t open. Close anything else that’s using it." }
      session.addInput(i); camInput = i; device = cam; note("camera is \(c.name), \(c.model)"); return nil
    } catch { note("open: \(error)"); return "\(c.name) won’t open. \(error.localizedDescription)" }
  }
  private func swapMic(_ id: String) {
    if let m = micInput?.device, m.uniqueID == id, m.isConnected { return }
    session.beginConfiguration(); defer { session.commitConfiguration() }
    if let old = micInput { session.removeInput(old); micInput = nil }
    guard let mic = AVCaptureDevice(uniqueID: id), let i = try? AVCaptureDeviceInput(device: mic), session.canAddInput(i) else { return }
    session.addInput(i); micInput = i
  }
  /// Upright is the Mac camera's own 1080 x 1920 if it's got one, not a slice of the wide picture. If it hasn't, or it's another camera, it's cut.
  /// macOS puts the format back unless the camera stays locked while the session starts.
  private func shape(_ w: Int32, _ h: Int32, laptop: Bool) -> String? {
    guard let cam = device else { return "The camera isn't open." }
    guard let p = plan(cam.formats.map(\.offer), for: w, h, laptop: laptop) else { return "This camera can't film \(w) x \(h)." }
    let f = cam.formats[p.at]
    if session.isRunning { session.stopRunning() }
    if locked { cam.unlockForConfiguration(); locked = false }
    frames.sync { seen = .init(width: 0, height: 0); cutter = p.cut ? Cutter(w, h) : nil }
    do {
      // Kept locked the whole time it's filming, because that's what stops macOS picking its own shape.
      try cam.lockForConfiguration(); locked = true
      cam.activeFormat = f
      if let t = f.pace { cam.activeVideoMinFrameDuration = t; cam.activeVideoMaxFrameDuration = t }
      session.startRunning()
    } catch { note("shape: \(error)"); return "The camera's busy. Close anything else that's using it." }
    let now = CMVideoFormatDescriptionGetDimensions(cam.activeFormat.formatDescription)
    note("camera \(now.width)x\(now.height), running \(session.isRunning)")
    return now.width == w || p.cut ? nil : "The camera's stuck on \(now.width) x \(now.height)."
  }
  /// Off, light and all.
  func sleep() {
    if let pretend { frames.async { pretend.on = false }; return }
    queue.async { if self.session.isRunning { self.session.stopRunning(); note("camera off") } }
  }

  func hold() { frames.async { self.take?.hold() } }
  func carryOn() { frames.async { self.take?.carryOn() } }
  func start(_ url: URL) { frames.async { self.take = Take(url) } }
  func stop(_ then: @escaping (URL, Error?) -> Void) {
    frames.async {
      guard let t = self.take else { return }
      self.take = nil; if t.dropped > 0 { note("\(t.dropped) pictures dropped") }; t.finish(then)
    }
  }
  func captureOutput(_ o: AVCaptureOutput, didOutput b: CMSampleBuffer, from c: AVCaptureConnection) {
    if o === sound { take?.sound(b); return }
    got(picture: b)
  }
  private func got(picture sent: CMSampleBuffer) {
    guard let b = cutter == nil ? sent : cutter?.cut(sent), let was = CMSampleBufferGetFormatDescription(sent), let now = CMSampleBufferGetFormatDescription(b) else { return }
    let d = CMVideoFormatDescriptionGetDimensions(was)
    if d.width != seen.width || d.height != seen.height { seen = d; note("pictures coming in at \(d.width)x\(d.height)"); shaped?(CMVideoFormatDescriptionGetDimensions(now), d) }
    draw(b); take?.picture(b)
    if take?.problem != nil { failed?() }
  }
  var level: Float { if let pretend { return pretend.level }; return sound.connection(with: .audio)?.audioChannels.map(\.averagePowerLevel).max() ?? -90 }
}

// MARK: a made-up camera and mic, so the whole app can be rehearsed without filming anyone
final class Pretend {
  var on = false, level: Float = -55
  /// The other one's here to be plugged in and pulled out. It sends wide pictures, whatever's being filmed.
  var laptop = true, cams = [Cam(id: "a", name: "MacBook Camera", model: "a", laptop: true)], sends = (3840, 2160)
  static let other = Cam(id: "b", name: "4K Camera", model: "b", laptop: false)
  /// What the camera can do, which one's been asked for, and if it's a Mac that can film upright.
  var own = 0, upright = true
  var offers: [Offer] { (laptop ? [(1280, 720), (1920, 1080)] + (upright ? [(1080, 1920)] : []) : [sends]).map { Offer(w: Int32($0.0), h: Int32($0.1), rates: [(30, 30)]) } }
  private var clock: DispatchSourceTimer?, n = 0
  func start(on q: DispatchQueue, picture: @escaping (CMSampleBuffer) -> Void, sound: @escaping (CMSampleBuffer) -> Void) {
    let t = DispatchSource.makeTimerSource(flags: .strict, queue: q), zero = CMClockGetTime(CMClockGetHostTimeClock())
    t.schedule(deadline: .now(), repeating: .nanoseconds(33_333_333), leeway: .milliseconds(1))
    t.setEventHandler { [unowned self] in
      guard self.on else { self.n = Int(CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()) - zero) * 30); return }
      let at = zero + CMTime(value: CMTimeValue(self.n), timescale: 30), loud = self.level > -40
      let all = self.offers, o = all[min(self.own, all.count - 1)], (w, h) = (Int(o.w), Int(o.h))
      picture(Self.picture(w, h, self.n, at)); sound(Self.sound(loud ? 9000 : 0, self.n, at)); self.n += 1
    }
    t.resume(); clock = t
  }
  /// Grey, with a bright bar that moves down one step a frame, so a frozen or missing picture is easy to spot.
  static func picture(_ w: Int, _ h: Int, _ n: Int, _ at: CMTime) -> CMSampleBuffer {
    var px: CVPixelBuffer?, f: CMVideoFormatDescription?, b: CMSampleBuffer?
    CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &px)
    CVPixelBufferLockBaseAddress(px!, [])
    let y = CVPixelBufferGetBaseAddressOfPlane(px!, 0)!, row = CVPixelBufferGetBytesPerRowOfPlane(px!, 0)
    memset(y, 90, row * h); memset(y + row * (n * 8 % (h - 80)), 220, row * 80)
    memset(CVPixelBufferGetBaseAddressOfPlane(px!, 1), 128, CVPixelBufferGetBytesPerRowOfPlane(px!, 1) * h / 2); CVPixelBufferUnlockBaseAddress(px!, [])
    CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: px!, formatDescriptionOut: &f)
    var t = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30), presentationTimeStamp: at, decodeTimeStamp: .invalid)
    CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: px!, formatDescription: f!, sampleTiming: &t, sampleBufferOut: &b)
    return b!
  }
  static func sound(_ loud: Double, _ n: Int, _ at: CMTime) -> CMSampleBuffer {
    var f: CMAudioFormatDescription?, block: CMBlockBuffer?, b: CMSampleBuffer?, bytes = 2
    var pcm = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
    CMAudioFormatDescriptionCreate(allocator: nil, asbd: &pcm, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &f)
    let tone = (0..<1600).map { Int16(loud * sin(Double(n * 1600 + $0) * 2 * .pi * 440 / 48_000)) }
    CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: 3200, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: 3200, flags: 0, blockBufferOut: &block)
    tone.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block!, offsetIntoDestination: 0, dataLength: 3200) }
    var t = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000), presentationTimeStamp: at, decodeTimeStamp: .invalid)
    CMSampleBufferCreateReady(allocator: nil, dataBuffer: block!, formatDescription: f!, sampleCount: 1600, sampleTimingEntryCount: 1, sampleTimingArray: &t, sampleSizeEntryCount: 1, sampleSizeArray: &bytes, sampleBufferOut: &b)
    return b!
  }
}

// MARK: what's going on
final class Studio: ObservableObject {
  enum Stage: Equatable { case ready, count(Int), rolling, paused, saving }
  enum Page { case home, film, new, edit }
  @Published var page = Page.home
  /// Every film, for the home page, with a picture of each.
  @Published var shelves: [Shelf] = []
  @Published var covers: [URL: (clip: Clip, image: NSImage)] = [:]
  @Published var looked = false
  /// You picked a folder and it's not there, so the drive's probably not plugged in.
  @Published var lost = false
  @Published var gone: (text: String, undo: () -> Void)?
  @Published var fresh = Draft()
  @Published var change = Draft()
  @Published var problem: String?
  /// The film that's open.
  @Published var film: Film?
  @Published var jobs: [Job] = []
  @Published var job = Job(id: "none", title: "", sub: "", wide: false, seconds: 0, lines: [])
  @Published var stage = Stage.ready
  @Published var at = 0
  @Published var time = 0.0
  @Published var level: Float = -90
  @Published var heard = false
  @Published var trouble: String?
  @Published var isOpen = false
  /// The size going into the film, and the size the camera's sending.
  @Published var size = CGSize.zero
  @Published var sent = CGSize.zero
  var want: CGSize { job.wide ? .init(width: 1920, height: 1080) : .init(width: 1080, height: 1920) }
  var canFilm: Bool { trouble == nil && isOpen && size == want }
  @Published var effects: [String] = []
  @Published var cams: [Cam] = []
  @Published var camID = ""
  var camera: Cam? { cams.first { $0.id == camID } }
  /// The model that was picked last, because a camera's id changes with the socket it's in.
  private lazy var liked = cam.pretend == nil ? UserDefaults.standard.string(forKey: "camera") : nil
  /// A slow cable or a camera left on 1080 still films, so it has to say so.
  var soft: String? {
    guard let camera, size == want, max(want.width / sent.width, want.height / sent.height) > 1.01 else { return nil }
    if camera.laptop { return job.wide ? "Only sends \(Int(sent.width)) x \(Int(sent.height)), so it’ll look soft" : "Cut from a wide picture, so it’ll look a bit soft" }
    return "Only sending \(Int(sent.width)) x \(Int(sent.height)), so it’ll look soft. \(sent.height < 1080 ? "Try a faster cable" : "Set it to 4K if it can")"
  }
  @Published var mics: [AVCaptureDevice] = []
  @Published var micID = ""
  @Published var movesOn = true
  @Published var saved: (url: URL, text: String, bad: Bool)?
  @Published var counts: [String: Int] = [:]
  /// Each line's newest clip, a small picture of it, and the one being looked at.
  @Published var clips: [Int: Clip] = [:]
  @Published var thumbs: [Int: NSImage] = [:]
  /// The line that's picked. It might not have a clip yet.
  @Published var shown: Int?
  var clip: Clip? { shown.flatMap { clips[$0] } }
  /// The first and last lines this take covers: all of them, a run of them, or just the one being filmed again.
  private(set) var first = 0, last = 0
  @Published var playing = false
  /// What was just deleted, and how to get it back.
  @Published var binned: (text: String, undo: () -> Void)?
  let player = AVPlayer()
  let cam: Camera, demo: Bool
  /// Somebody to sit in the pictures made by --shots, where there's no camera. The top of their head's halfway down.
  static let standIn = NSImage(size: .init(width: 540, height: 960), flipped: false) { _ in
    NSColor(white: 0.5, alpha: 1).setFill()
    NSBezierPath(ovalIn: .init(x: 185, y: 260, width: 170, height: 220)).fill()
    NSBezierPath(roundedRect: .init(x: 65, y: -200, width: 410, height: 430), xRadius: 130, yRadius: 130).fill(); return true
  }
  private var pace = Pace(), tick: Timer?, began = Date(), cues: [Cue] = [], ending: Date?, awake: NSObjectProtocol?, before = 0.0, talked = 0.0, resuming = false, stuck = false
  /// When to look at what's plugged in. A camera and its mic turn up a moment apart.
  private(set) var look: Date?

  /// Spelled out, because Apple's tools call them different things in different years.
  static let pluggedIn = Notification.Name("AVCaptureDeviceWasConnectedNotification"), pulledOut = Notification.Name("AVCaptureDeviceWasDisconnectedNotification")

  init(demo: Bool = false, pretend: Pretend? = nil) {
    self.demo = demo; cam = Camera(pretend: pretend); player.isMuted = pretend != nil
    if demo { cams = Pretend().cams; camID = "a"; film = Film(title: "A proper cup of tea", jobs: loadJobs()); jobs = film!.jobs; job = jobs[0]; page = .film; return }
    cam.shaped = { [weak self] d, sent in DispatchQueue.main.async {
      guard let self else { return }
      self.size = .init(width: Int(d.width), height: Int(d.height)); self.sent = .init(width: Int(sent.width), height: Int(sent.height))
      if self.stuck, self.size == self.want { self.stuck = false; self.trouble = nil }
      // Changing shape halfway through would spoil the take, so stop and say so.
      if self.filming, self.size != self.want { self.stop() }
    } }
    cam.failed = { [weak self] in DispatchQueue.main.async { if let self, self.filming { self.stop() } } }
    tick = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.beat() }
    RunLoop.main.add(tick!, forMode: .common)
    for n in [Studio.pluggedIn, Studio.pulledOut] {
      NotificationCenter.default.addObserver(forName: n, object: nil, queue: .main) { [weak self] n in self?.plugs(gone: n.name == Studio.pulledOut ? (n.object as? AVCaptureDevice)?.uniqueID : nil) }
    }
    lookAround()
  }
  // MARK: home
  func lookAround() {
    DispatchQueue.global(qos: .userInitiated).async {
      let all = Film.all().map(\.shelf), lost = filmsPicked && !FileManager.default.fileExists(atPath: filmsHome.path)
      DispatchQueue.main.async {
        self.looked = true; if lost != self.lost { self.lost = lost }; if all != self.shelves { self.shelves = all }
        for f in all where f.cover != self.covers[f.url]?.clip {
          guard let c = f.cover else { self.covers[f.url] = nil; continue }
          Task { if let i = await still(c, 640) { await MainActor.run { self.covers[f.url] = (c, i) } } }
        }
      }
    }
  }
  func open(_ url: URL, at part: String? = nil) {
    guard stage == .ready, let f = Film.read(url) else { return }
    film = f; jobs = f.jobs; job = jobs.first { $0.id == part } ?? jobs[0]
    at = 0; saved = nil; binned = nil; gone = nil; problem = nil; page = .film; recount(); findClips(); wake()
  }
  private func leave(to p: Page) { show(nil, play: false); saved = nil; binned = nil; problem = nil; heard = false; pace = Pace(); page = p; size = .zero; cam.sleep(); if p == .home { lookAround() } }
  func back() {
    guard stage == .ready else { return }
    if page == .edit, let film { open(film.url, at: job.id) } else { leave(to: .home) }
  }
  func reading(_ isNew: Bool) -> (title: String?, lines: [Line]) { isNew ? readScript(fresh.text) : readScript(change.text, keeping: job.lines) }
  /// What it'll be called: what's typed, or its heading, or how it starts.
  func name(_ isNew: Bool) -> String {
    let typed = (isNew ? fresh : change).title.trimmingCharacters(in: .whitespacesAndNewlines); if !typed.isEmpty { return typed }
    if !isNew { return film?.title ?? "" }
    let r = readScript(fresh.text); return r.title ?? r.lines.first.map { $0.say.split(separator: " ").prefix(6).joined(separator: " ").trimmingCharacters(in: .punctuationCharacters) } ?? "What’s it called?"
  }
  /// Which script's half changed, and how it was. It's kept if you go away and come back, like a new one is.
  private var changing: (film: URL, part: String, was: Draft)?
  private var asItIs: Draft { Draft(title: film?.title ?? "", text: scriptText(job.lines), wide: job.wide) }
  var halfChanged: Bool { changing.map { $0.film == film?.url && $0.part == job.id && $0.was == asItIs && change != $0.was } ?? false }
  func startEdit() {
    guard stage == .ready, let film, !job.lines.isEmpty else { return }
    if !halfChanged { change = asItIs; changing = (film.url, job.id, change) }
    leave(to: .edit)
  }
  func save(_ isNew: Bool) {
    let lines = reading(isNew).lines, title = name(isNew); guard !lines.isEmpty else { return }
    do {
      if isNew { let f = try Film.add(title, Film.parts(lines, wide: fresh.wide)); fresh = Draft(); note("new film \(f.url.lastPathComponent), \(lines.count) lines"); open(f.url) }
      else if var f = film {
        f.title = title; f.jobs = f.jobs.map { $0.id == job.id ? Job(id: $0.id, title: $0.title, sub: $0.sub, wide: $0.wide, seconds: 0, lines: lines) : $0 }
        try f.write(); changing = nil; open(f.url, at: job.id)
      }
    } catch { note("save: \(error)"); problem = "I couldn’t save it. \(error.localizedDescription)" }
  }
  func load(_ file: URL) {
    page = .new
    do {
      let t = try words(in: file), r = readScript(t); guard !r.lines.isEmpty else { problem = "There aren’t any words in that file."; return }
      problem = nil; fresh.text = t.trimmingCharacters(in: .whitespacesAndNewlines); fresh.title = r.title ?? file.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "[-_]+", with: " ", options: .regularExpression)
    } catch { note("import: \(error)"); problem = error.localizedDescription }
  }
  func chooseFolder() {
    let p = NSOpenPanel(); p.canChooseFiles = false; p.canChooseDirectories = true; p.canCreateDirectories = true; p.prompt = "Keep them here"
    p.directoryURL = filmsHome; p.message = "Your films are in \((filmsHome.path as NSString).abbreviatingWithTildeInPath). If you pick somewhere else, the ones you’ve got stay where they are."
    if p.runModal() == .OK, let u = p.url { keep(in: u) }
  }
  func keep(in folder: URL) {
    filmsHome = folder; filmsPicked = true; if cam.pretend == nil { UserDefaults.standard.set(folder.path, forKey: "films") }
    gone = nil; lookAround()
  }
  func chooseFile() {
    let p = NSOpenPanel(); p.allowedContentTypes = scriptFiles.compactMap { UTType(filenameExtension: $0) }; p.message = "Pick a script"
    if p.runModal() == .OK, let u = p.url { load(u) }
  }
  func deleteFilm() {
    guard stage == .ready, let film else { return }
    do { let undo = try trash([film.url]); note("deleted film \(film.url.lastPathComponent)"); leave(to: .home); gone = ("\(film.title) deleted", { [weak self] in undo(); self?.gone = nil; self?.lookAround() }) }
    catch { note("delete film: \(error)"); problem = "I couldn’t delete it. \(error.localizedDescription)" }
  }
  var takesDir: URL { film?.takes ?? filmsHome }
  func recount() { for j in jobs { counts[j.id] = newestClips(of: j, in: takesDir).count } }
  func findClips(from take: Int? = nil) {
    clips = newestClips(of: job, in: takesDir); thumbs = [:]
    let mine = clips
    show(mine.keys.sorted().first { take == nil || mine[$0]?.take == take }, play: false)
    for (i, c) in mine {
      Task {
        guard let p = await still(c, 240) else { return }
        await MainActor.run { if self.clips[i] == c { self.thumbs[i] = p } }
      }
    }
  }
  func show(_ i: Int?, play: Bool) {
    shown = i
    guard let i, let c = clips[i] else { player.pause(); player.replaceCurrentItem(with: nil); return }
    let item = AVPlayerItem(url: c.url)
    if let to = c.to { item.forwardPlaybackEndTime = CMTime(seconds: to, preferredTimescale: 600) }
    player.replaceCurrentItem(with: item); rewind(play: play)
  }
  private func rewind(play: Bool) {
    guard let i = shown, let c = clips[i] else { return }
    player.pause()
    player.seek(to: CMTime(seconds: c.from, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in DispatchQueue.main.async { if play, self?.stage == .ready { self?.player.play() } } }
  }
  func nextClip(_ by: Int) {
    let all = clips.keys.sorted()
    if let to = shown.map({ i in by > 0 ? all.first { $0 > i } : all.last { $0 < i } }) ?? all.first { show(to, play: true) }
  }
  func name(_ i: Int, _ c: Clip) -> String { job.lines.isEmpty ? "Take \(c.take)" : "Line \(i + 1), take \(c.take)" }
  func deleteClip() {
    guard stage == .ready, let i = shown, let c = clips[i] else { return }
    player.pause(); player.replaceCurrentItem(with: nil)
    do {
      let undo = try bin(c); note("deleted \(c.url.lastPathComponent) \(name(i, c))")
      refresh(near: i); binned = ("\(name(i, c)) deleted", { [weak self] in undo(); self?.binned = nil; self?.refresh(near: i) })
    } catch { note("delete: \(error)"); refresh(near: i); binned = nil; saved = (c.url, "I couldn’t delete that clip. \(error.localizedDescription)", true) }
  }
  /// Stays on the same line if there's an older clip of it, or goes to the nearest one that's left.
  private func refresh(near i: Int) { saved = nil; recount(); findClips(); show(clips.keys.min { (abs($0 - i), $0) < (abs($1 - i), $1) }, play: false) }
  func playOrPause() {
    guard let i = shown, let c = clips[i] else { return }
    if player.rate > 0 { return player.pause() }
    let end = c.to ?? player.currentItem?.duration.seconds ?? .infinity
    if player.currentTime().seconds >= end - 0.1 { rewind(play: true) } else { player.play() }
  }
  private var asking = false
  /// Turns the camera on, the right way up for what's picked.
  private func wake() {
    guard !demo else { return }
    size = .zero; stuck = false; if !asking { trouble = nil }
    if isOpen { turnOn { t, _ in if self.page == .film { self.trouble = t } } } else if !asking { asking = true; ask() }
  }
  private func turnOn(_ then: @escaping (String?, Bool) -> Void) {
    guard let c = camera else { return then("I can’t find a camera.", true) }
    let w = job.wide, m = micID
    cam.open(wide: w, camera: c, mic: m) { t in DispatchQueue.main.async { then(t, w == self.job.wide && c.id == self.camID && m == self.micID) } }
  }
  private func opened(_ t: String?, _ same: Bool) { asking = false; trouble = t; isOpen = t == nil; if page != .film { cam.sleep() } else if !same { wake() } }
  /// The camera picked last comes back by itself, and the Mac's own takes over when it's gone. Says if anything's changed.
  @discardableResult private func choose() -> Bool {
    let was = [camID, micID]
    cams = cam.pretend?.cams ?? Cam.all(); mics = cam.pretend == nil ? Cam.mics() : []
    let c = (cams.first { $0.model == liked } ?? cams.first)?.id ?? ""
    if c != camID { camID = c; micID = "" }
    if cam.pretend == nil, !mics.contains(where: { $0.uniqueID == micID }) { micID = Cam.bestMic(for: c)?.uniqueID ?? "" }
    return was != [camID, micID]
  }
  /// Something's been plugged in or pulled out. If it's the camera or mic that's filming, what's been filmed is kept.
  func plugs(gone: String?) {
    look = Date().addingTimeInterval(0.5)
    guard let gone, gone == camID || gone == micID else { return }
    // Forgotten, so it's opened again from scratch even if it's straight back in.
    note("\(gone == camID ? "camera" : "mic") pulled out"); if gone == camID { camID = "" } else { micID = "" }; size = .zero
    if filming { stop() } else if stage != .saving, stage != .ready { startOrStop() }
  }
  private func ask() {
    if cam.pretend != nil { choose(); return turnOn(opened) }
    AVCaptureDevice.requestAccess(for: .video) { v in
      AVCaptureDevice.requestAccess(for: .audio) { a in
        DispatchQueue.main.async {
          guard v, a else {
            self.asking = false; self.trouble = "I need the \(v ? "microphone" : "camera"). Turn Recorder on in System Settings, Privacy & Security, \(v ? "Microphone" : "Camera"), then open me again."
            return
          }
          self.choose(); self.turnOn(self.opened)
        }
      }
    }
  }
  func pick(_ j: Job) {
    guard stage == .ready, j != job else { return }
    let turn = j.wide != job.wide
    job = j; at = 0; saved = nil; binned = nil; if !demo { findClips() }
    if turn { wake() }
  }
  func pick(mic id: String) {
    guard stage == .ready, id != micID else { return }
    micID = id; heard = false; wake()
  }
  func pick(camera id: String) {
    guard stage == .ready, let c = cams.first(where: { $0.id == id }), id != camID else { return }
    liked = c.model; if cam.pretend == nil { UserDefaults.standard.set(c.model, forKey: "camera") }
    if choose() { heard = false; wake() }
  }
  var line: Line? { job.lines.indices.contains(at) ? job.lines[at] : nil }

  /// A take's open, even if it's paused.
  var filming: Bool { if case .count = stage { return resuming }; return stage == .rolling || stage == .paused }
  /// What the big button films: the picked line on its own if it's been shot, or from there to the next one that has.
  var next: ClosedRange<Int> {
    guard let i = shown, !job.lines.isEmpty else { return 0...max(0, job.lines.count - 1) }
    return clips[i] != nil ? i...i : gap(from: i)
  }
  func gap(from i: Int) -> ClosedRange<Int> { i...((i..<job.lines.count).prefix { clips[$0] == nil }.last ?? i) }
  /// The first line that hasn't been shot, once some have.
  var toDo: Int? { clips.isEmpty ? nil : job.lines.indices.first { clips[$0] == nil } }
  func title(_ r: ClosedRange<Int>) -> String {
    if job.lines.isEmpty || (shown == nil && clips.isEmpty) { return clips.isEmpty ? "Film it" : "Film it again" }
    return r.count > 1 ? "Film from line \(r.lowerBound + 1)" : clips[r.lowerBound] == nil ? "Film line \(r.lowerBound + 1)" : "Film line \(r.lowerBound + 1) again"
  }
  func film(_ from: Int, _ to: Int) {
    guard stage == .ready, canFilm else { return }
    player.pause(); saved = nil; binned = nil; first = from; last = to; at = from; time = 0; resuming = false
    count(from: from == 0 ? 5 : 3)
  }
  func startOrStop() {
    switch stage {
    case .ready: let r = next; film(r.lowerBound, r.upperBound)
    case .count: stage = resuming ? .paused : .ready
    case .rolling, .paused: stop()
    case .saving: break
    }
  }
  /// Pausing keeps it all in one film. Carrying on starts the same line again.
  func pauseOrCarryOn() {
    if stage == .rolling, !job.lines.isEmpty { cam.hold(); before = time; ending = nil; stage = .paused; note("paused at \(clock(time))") }
    else if stage == .paused { resuming = true; count(from: 3) }
  }
  private var counting = 0, waited = 0.0
  private func count(from n: Int) { counting += 1; countDown(n, counting) }
  private func countDown(_ n: Int, _ mine: Int) {
    stage = .count(n); note("count \(n)")
    if cam.pretend == nil { Self.tock?.stop(); Self.tock?.play() }
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
      guard mine == self.counting, case .count = self.stage else { return }
      if n > 1 { self.countDown(n - 1, mine) } else if self.resuming { self.rollAgain() } else { self.roll() }
    }
  }
  /// Heard on each number, so you can look at the camera while it counts. It's finished before filming starts.
  private static let tock = NSSound(named: "Tink")
  private func rollAgain() { began = Date(); pace.reset(); stage = .rolling; cue(); cam.carryOn() }
  private func roll() {
    let dir = takesDir
    do { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
    catch { trouble = "I can't make the folder for your takes."; stage = .ready; return }
    let url = dir.appendingPathComponent("\(job.id)-\(takes(of: job, in: dir) + 1).mov")
    awake = ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled, .userInitiated], reason: "Filming")
    began = Date(); before = 0; talked = 0; time = 0; cues = []; ending = nil; pace.reset(); stage = .rolling
    cue(); cam.start(url)
  }
  private func cue() { cues.append(Cue(line: at + 1, at: ((before + Date().timeIntervalSince(began)) * 10).rounded() / 10, say: line?.say ?? "")) }
  func move(_ by: Int) {
    guard stage == .rolling || stage == .paused, !job.lines.isEmpty else { return }
    let to = at + by
    if stage == .paused { if (first...last).contains(to) { at = to }; return }
    if to > last { if ending == nil { ending = Date() }; return }
    if to < first { return }
    at = to; ending = nil; pace.reset(); cue()
  }
  func stop() { if stage == .rolling { time = before + Date().timeIntervalSince(began) }; stage = .saving; cam.stop { u, e in DispatchQueue.main.async { self.finished(u, e) } } }
  private var beats = 0
  private func beat() {
    // At home it looks for films --add's put in. The camera's off, so there's nothing to listen to.
    beats += 1; if page != .film { if page == .home, beats % 30 == 0 { lookAround() }; return }
    let v = cam.level
    if stage == .ready, let l = look, l < Date() { look = nil; if choose() { heard = false; wake() } }
    level = v; if playing != (player.rate > 0) { playing.toggle() }
    if isOpen, trouble == nil, size != want { waited += 0.1; if waited > 6 { stuck = true; trouble = camera?.laptop == false ? "I’m not getting a picture from \(camera!.name). Check it’s switched on, and set to USB streaming if it’s got that." : "The camera’s stuck on \(Int(size.width)) x \(Int(size.height)). Close me and open me again."; note("stuck on \(size), wanted \(want)") } } else { waited = 0 }
    if stage == .ready {
      // Half a second of talking, not one click of a key.
      if v > -89, !playing { _ = pace.hear(v, need: 99); if pace.spoken >= 0.5 { if !heard { heard = true } } else if pace.quiet > 2 { pace.spoken = 0 } }
      var on: [String] = []
      if AVCaptureDevice.isPortraitEffectEnabled { on.append("Portrait") }
      if AVCaptureDevice.isStudioLightEnabled { on.append("Studio Light") }
      if AVCaptureDevice.reactionEffectsEnabled && AVCaptureDevice.reactionEffectGesturesEnabled { on.append("Reactions") }
      if on != effects { effects = on }
    }
    guard stage == .rolling else { return }
    time = before + Date().timeIntervalSince(began)
    if job.seconds > 0 { if time >= Double(job.seconds) + 0.5 { stop() }; return }
    if let e = ending { if Date().timeIntervalSince(e) >= 2.5 { stop() }; return }
    guard let l = line else { return }
    let was = pace.spoken, done = pace.hear(v, need: Pace.need(l.say)); talked += pace.spoken - was
    if movesOn, !l.hold, done { move(1) }
  }
  private func finished(_ url: URL, _ error: Error?) {
    if let a = awake { ProcessInfo.processInfo.endActivity(a); awake = nil }
    if let error { note("recording: \(error)"); stage = .ready; at = 0; saved = (url, "I’ve stopped, because that take isn’t saving. \(error.localizedDescription)", true); return }
    do { try Cue.write(cues, url) } catch { note("cues: \(error)") }
    let want = want
    Task {
      let a = AVURLAsset(url: url)
      let v = try? await a.loadTracks(withMediaType: .video).first, s = try? await a.loadTracks(withMediaType: .audio).first
      let size = (try? await v?.load(.naturalSize)) ?? .zero, long = (try? await a.load(.duration).seconds) ?? 0
      await MainActor.run {
        note("\(url.lastPathComponent) \(Int(size.width))x\(Int(size.height)) \(clock(long)) sound \(s != nil), talking \(Int(self.talked))s")
        let silent = !self.job.lines.isEmpty && self.talked < (self.first == self.last ? 0.3 : 1), bad = size != want || s == nil || silent
        self.saved = (url, s == nil ? "Saved, but there's no sound on it" : size != want ? "Saved, but it's \(Int(size.width)) x \(Int(size.height))" : silent ? "Saved, but I couldn’t hear you talking" : "Saved, \(Int(size.width)) x \(Int(size.height)), \(clock(long))", bad)
        self.recount(); self.stage = .ready; self.at = 0; self.pace.reset()
        self.findClips(from: Int(url.deletingPathExtension().lastPathComponent.dropFirst(self.job.id.count + 1)))
      }
    }
  }
}

// MARK: how it looks. Every colour, size and gap comes from Tokens.swift.
extension Text {
  func style(_ t: T.Style, _ w: Font.Weight = .regular) -> some View { font(.system(size: t.size, weight: w)).tracking(t.tracking).lineSpacing(max(0, t.line - t.size * 1.2)) }
}
/// A view that's just one video layer, filling it.
final class LayerView: NSView {
  let video: CALayer
  init(_ l: CALayer) { video = l; super.init(frame: .zero); wantsLayer = true; layer?.addSublayer(l) }
  required init?(coder: NSCoder) { nil }
  override func layout() { super.layout(); CATransaction.begin(); CATransaction.setDisableActions(true); video.bounds = bounds; video.position = .init(x: bounds.midX, y: bounds.midY); CATransaction.commit() }
}
struct Preview: NSViewRepresentable {
  let cam: Camera
  func makeNSView(context: Context) -> LayerView {
    let l = AVSampleBufferDisplayLayer(); l.videoGravity = .resizeAspect
    // Like a mirror, only on the screen. The film's the right way round.
    l.setAffineTransform(.init(scaleX: -1, y: 1)); cam.show(on: l); return LayerView(l)
  }
  func updateNSView(_ v: LayerView, context: Context) {}
}
struct Playing: NSViewRepresentable {
  let player: AVPlayer
  func makeNSView(context: Context) -> LayerView { let l = AVPlayerLayer(player: player); l.videoGravity = .resizeAspect; return LayerView(l) }
  func updateNSView(_ v: LayerView, context: Context) {}
}
struct Pill: View {
  let title: String; var main = false, on = true; let act: () -> Void
  var body: some View {
    Button(action: act) {
      Text(title).style(T.bodyStyle, .semibold).frame(maxWidth: .infinity, minHeight: T.buttonHeight)
        .foregroundStyle(!on ? T.disabledText : main ? T.buttonInk : T.text).background(!on ? T.disabled : main ? T.buttonFill : T.surfaceSecondary, in: Capsule()).contentShape(Capsule())
    }.buttonStyle(.plain).allowsHitTesting(on)
  }
}
/// The clip of one line, with arrows either side of its name.
struct ClipView: View {
  @ObservedObject var s: Studio
  let line: Int, clip: Clip
  func arrow(_ by: Int) -> some View {
    let all = s.clips.keys.sorted(), on = by < 0 ? all.first != line : all.last != line
    return Round(icon: by < 0 ? "chevron.left" : "chevron.right", on: on) { s.nextClip(by) }
  }
  var body: some View {
    VStack(spacing: T.smd) {
      ZStack {
        if s.demo { T.surfaceSecondary.overlay { if let t = s.thumbs[line] { Image(nsImage: t).resizable().scaledToFill() } } } else { Playing(player: s.player).background(T.surface) }
        if !s.playing { Image(systemName: "play.fill").font(.system(size: T.titleStyle.size)).foregroundStyle(T.fillForeground).frame(width: 72, height: 72).background(T.fill, in: Circle()) }
      }
      .aspectRatio(s.job.wide ? 16 / 9 : 9 / 16, contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: T.radiusXl, style: .continuous))
      .contentShape(Rectangle()).onTapGesture { s.playOrPause() }
      HStack(spacing: T.md) { arrow(-1); Text(s.name(line, clip)).style(T.bodyStyle, .semibold); arrow(1); Round(icon: "trash") { s.deleteClip() }.help("Delete this clip") }
    }
  }
}
struct Picture: View {
  @ObservedObject var s: Studio
  var guide = true
  var body: some View {
    ZStack {
      if s.demo {
        T.surfaceSecondary
        GeometryReader { g in
          let w = s.job.wide ? g.size.height * 0.8 : g.size.width
          Image(nsImage: Studio.standIn).resizable().frame(width: w, height: w * 16 / 9).position(x: g.size.width / 2, y: g.size.height * (s.job.wide ? 0.3 : 0.5))
        }
      } else { Preview(cam: s.cam).background(T.surface) }
      if guide { GeometryReader { g in
        let y = g.size.height * (s.job.wide ? 0.3 : 0.5)
        Path { p in p.move(to: .init(x: 0, y: y)); p.addLine(to: .init(x: g.size.width, y: y)) }.stroke(T.fill, style: .init(lineWidth: 2, dash: [T.sm, T.sm]))
        Text("Top of your head here").style(T.bodySmallStyle, .semibold).foregroundStyle(T.fillForeground).padding(.horizontal, T.smd).padding(.vertical, T.xs).background(T.fill, in: Capsule()).position(x: g.size.width / 2, y: y - T.lg)
      } }
    }
    .aspectRatio(s.job.wide ? 16 / 9 : 9 / 16, contentMode: .fit)
    .clipShape(RoundedRectangle(cornerRadius: T.radiusXl, style: .continuous))
  }
}
/// Rows on one surface with a hairline between them.
struct Card<C: View>: View {
  @ViewBuilder var rows: C
  var body: some View { VStack(spacing: 0) { rows }.background(T.surface, in: RoundedRectangle(cornerRadius: T.radiusLg, style: .continuous)) }
}
struct Row<Trailing: View>: View {
  let title: String; var sub: String? = nil; var last = false
  @ViewBuilder var trailing: Trailing
  var body: some View {
    HStack(spacing: T.md) {
      VStack(alignment: .leading, spacing: 2) {
        Text(title).font(.system(size: T.rowTitle)).foregroundStyle(T.text).fixedSize(horizontal: false, vertical: true)
        if let sub { Text(sub).style(T.bodySmallStyle).foregroundStyle(T.textSecondary).fixedSize(horizontal: false, vertical: true) }
      }
      Spacer(minLength: 0); trailing
    }.padding(.horizontal, T.rowInset).padding(.vertical, T.smd).frame(minHeight: 56).contentShape(Rectangle())
      .overlay(alignment: .bottom) { if !last { T.divider.frame(height: 1).padding(.leading, T.rowInset) } }
  }
}
struct Tick: View {
  var body: some View { Image(systemName: "checkmark").font(.system(size: 12, weight: .heavy)).foregroundStyle(T.fillForeground).frame(width: 24, height: 24).background(T.fill, in: Circle()) }
}
struct Ready: View {
  @ObservedObject var s: Studio
  var live: Bool { s.canFilm || (s.demo && s.trouble == nil) }
  var body: some View {
    HStack(alignment: .top, spacing: s.clip == nil ? T.xxl : T.xl) {
      VStack(alignment: .leading, spacing: T.md) {
        HStack(spacing: T.md) { Round(icon: "chevron.left") { s.back() }.help("All your films"); Text(s.film?.title ?? "").style(T.titleStyle, .bold).lineLimit(2).minimumScaleFactor(0.7) }.frame(minHeight: 44)
        Card { ForEach(s.jobs) { j in
          Button { s.pick(j) } label: {
            Row(title: j.title, sub: [j.sub, (s.counts[j.id] ?? 0) == 0 ? nil : j.lines.isEmpty ? "filmed" : "\(s.counts[j.id]!) of \(j.lines.count) filmed"].compactMap { $0 }.joined(separator: ", "), last: j == s.jobs.last) { if j == s.job { Tick() } }
          }.buttonStyle(.plain)
        } }
        if !s.job.lines.isEmpty {
          HStack { Text("What you’ll say").style(T.subtitleStyle, .semibold); Spacer(); Underlined(title: s.halfChanged ? "Carry on changing" : "Change") { s.startEdit() } }.padding(.top, T.sm)
          ScrollViewReader { go in
            ScrollView { VStack(alignment: .leading, spacing: 0) { ForEach(s.job.lines.indices, id: \.self) { i in
              Button { s.show(i, play: true) } label: { HStack(alignment: .top, spacing: T.smd) {
                Text("\(i + 1)").style(T.bodyStyle).foregroundStyle(T.textSecondary).frame(width: 20, alignment: .trailing)
                Text(s.job.lines[i].say).style(T.bodyStyle).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                if let t = s.thumbs[i] { Image(nsImage: t).resizable().scaledToFill().frame(width: s.job.wide ? 72 : 40, height: s.job.wide ? 40 : 72).clipShape(RoundedRectangle(cornerRadius: T.radiusSm, style: .continuous)) }
              }.padding(T.sm).background(s.shown == i ? T.surfaceSecondary : .clear, in: RoundedRectangle(cornerRadius: T.radiusMd, style: .continuous))
                .contentShape(Rectangle()) }.buttonStyle(.plain).id(i)
            } } }.scrollIndicators(.never).onChange(of: s.shown) { _, i in if let i { withAnimation(.easeOut(duration: 0.2)) { go.scrollTo(i, anchor: .center) } } }
          }
        }
      }.frame(width: 320)
      let both = s.job.wide ? AnyLayout(VStackLayout(spacing: T.lg)) : AnyLayout(HStackLayout(alignment: .top, spacing: T.lg))
      both {
        // Your clip's on the left, next to the line it belongs to.
        if let i = s.shown, let c = s.clips[i] { ClipView(s: s, line: i, clip: c) }
        VStack(spacing: T.smd) { Picture(s: s); if s.clip != nil { Text("You, now").style(T.bodyStyle, .semibold).frame(height: 44) } }
      }.frame(maxWidth: .infinity, maxHeight: .infinity)
      VStack(alignment: .leading, spacing: T.md) {
        Text("Before you start").style(T.titleStyle, .bold).frame(height: 44)
        Card {
          Row(title: s.heard ? "I can hear you" : "Say something", sub: s.heard ? nil : "So I know the mic’s on") {
            GeometryReader { g in Capsule().fill(T.disabled).overlay(alignment: .leading) { Capsule().fill(T.fill).frame(width: g.size.width * CGFloat(max(0, min(1, (s.level + 60) / 60)))) } }.frame(width: 72, height: T.sm)
          }
          Row(title: "Camera", sub: s.soft) { Picker("", selection: Binding(get: { s.camID }, set: { s.pick(camera: $0) })) { ForEach(s.cams) { Text($0.name).tag($0.id) } }.labelsHidden().frame(maxWidth: 170) }
          if s.mics.count > 1 {
            Row(title: "Mic") { Picker("", selection: Binding(get: { s.micID }, set: { s.pick(mic: $0) })) { ForEach(s.mics, id: \.uniqueID) { Text($0.localizedName).tag($0.uniqueID) } }.labelsHidden().frame(maxWidth: 170) }
          }
          if s.effects.isEmpty { Row(title: "No effects on the picture") { Tick() } }
          else { Row(title: "Turn off \(s.effects.formatted(.list(type: .and)))", sub: "It’s in the green menu at the top of the screen") { Image(systemName: "exclamationmark.circle.fill").font(.system(size: 22)).foregroundStyle(T.warning) } }
          Row(title: "Move on when I pause", last: true) { Toggle("", isOn: $s.movesOn).labelsHidden().toggleStyle(Switch()) }
        }
        Spacer(minLength: 0)
        if let t = s.trouble { Text(t).style(T.bodyStyle).foregroundStyle(T.warning).fixedSize(horizontal: false, vertical: true) }
        if let b = s.binned { Deleted(what: b) }
        if let v = s.saved {
          VStack(alignment: .leading, spacing: T.sm) {
            Text(v.text).style(T.bodyStyle, .semibold).foregroundStyle(v.bad ? T.warning : T.text).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: T.lg) {
              Button { NSWorkspace.shared.open(v.url) } label: { Text("Play it").underline().font(.system(size: T.bodyStyle.size)) }
              Button { NSWorkspace.shared.activateFileViewerSelecting([v.url]) } label: { Text("Show the file").underline().font(.system(size: T.bodyStyle.size)) }
            }.buttonStyle(.plain).foregroundStyle(T.text)
          }
        }
        Pill(title: s.title(s.next), main: true, on: live) { s.startOrStop() }
        if let n = s.toDo, n != s.shown { let r = s.gap(from: n); Pill(title: r.count > 1 ? "Carry on from line \(n + 1)" : "Film line \(n + 1)", on: live) { s.film(r.lowerBound, r.upperBound) } }
        Text(live || s.trouble != nil ? (s.clips.isEmpty ? "Or press Return. It counts you in from five." : "Return presses the green button. The side arrows go through your clips, space plays one, and the delete key bins it.") : "Getting the camera ready").style(T.bodySmallStyle).foregroundStyle(T.textSecondary)
        if !s.clips.isEmpty, s.job.lines.count > 1 { Button { s.film(0, s.job.lines.count - 1) } label: { Text("Film all \(s.job.lines.count) from the start").underline().font(.system(size: T.bodyStyle.size)) }.buttonStyle(.plain).foregroundStyle(live ? T.text : T.disabledText).allowsHitTesting(live) }
      }.frame(width: s.clip == nil ? 320 : 280)
    }.padding(.horizontal, s.clip == nil ? T.xxl : T.xl).padding(.top, T.xxl).padding(.bottom, T.xl)
  }
}
struct Switch: ToggleStyle {
  func makeBody(configuration c: Configuration) -> some View {
    Capsule().fill(c.isOn ? T.fill : T.textSecondary).frame(width: 51, height: 31)
      .overlay(alignment: c.isOn ? .trailing : .leading) { Circle().fill(.white).padding(2) }
      .animation(.easeOut(duration: 0.2), value: c.isOn).onTapGesture { c.isOn.toggle() }.accessibilityAddTraits(.isButton)
  }
}
/// The words sit right under the camera, small and in a narrow column, so nobody can see your eyes move.
struct Reader: View {
  @ObservedObject var s: Studio
  func size(_ t: String) -> T.Style { t.count <= 160 ? T.titleStyle : T.subtitleStyle }
  var counting: Int? { if case .count(let n) = s.stage { n } else { nil } }
  /// Every line's laid out unseen, so the space for the words is always as tall as the longest one and your picture never jumps.
  var words: some View {
    ZStack(alignment: .top) {
      ForEach(s.job.lines.indices, id: \.self) { big(s.job.lines[$0].say).hidden() }
      if let l = s.line { big(l.say).foregroundStyle(s.stage == .rolling ? T.text : T.textSecondary) }
      else { Text(counting == nil ? "Stay out of the picture" : "Get out of the picture").style(T.figureStyle, .bold) }
    }
  }
  func big(_ t: String) -> some View { Text(t).style(size(t), .bold).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).frame(maxWidth: 400) }
  var body: some View {
    VStack(spacing: T.md) {
      // The only big words on the screen are the ones to say. They're grey until it's filming.
      words
      HStack(alignment: .bottom, spacing: T.lg) {
        VStack(alignment: .leading, spacing: T.md) {
          if s.stage == .paused { Text(s.first == s.last ? "Carry on starts this line again." : "Carry on starts this line again. The side arrows pick another one.").style(T.bodyStyle).fixedSize(horizontal: false, vertical: true) }
          if let l = s.line {
            if !l.note.isEmpty { VStack(alignment: .leading, spacing: 2) {
              Text("What to do, don’t read it out").style(T.bodySmallStyle).foregroundStyle(T.textSecondary)
              Text(l.note).style(T.bodyStyle).foregroundStyle(T.textSecondary).fixedSize(horizontal: false, vertical: true)
            } }
            if s.stage == .rolling { Text(l.hold || !s.movesOn ? (s.at == s.last ? "Press the right arrow when you’re done" : "Press the right arrow for the next bit") : s.at == s.last ? "Stop talking and it stops by itself" : "Stop talking and the next bit comes up").style(T.bodySmallStyle).foregroundStyle(T.textSecondary) }
          }
          if s.filming || s.stage == .saving {
            HStack(spacing: T.smd) {
              if s.stage == .rolling { Circle().fill(T.error).frame(width: T.smd, height: T.smd) }
              Text(s.stage == .saving ? "Saving" : s.stage == .rolling ? "Filming" : "Paused").style(T.subtitleStyle, .semibold)
              Text(clock(s.time)).style(T.subtitleStyle, .semibold).monospacedDigit()
              if !s.job.lines.isEmpty { Text(s.first == s.last ? "Line \(s.at + 1)" : "\(s.at + 1) of \(s.job.lines.count)").style(T.subtitleStyle).foregroundStyle(T.textSecondary) }
            }
          }
        }.frame(width: 260, alignment: .leading)
        Picture(s: s, guide: false).overlay(alignment: s.job.wide ? .topLeading : .top) {
          // In the empty bit above your head, so it never covers your face.
          if let n = counting {
            VStack(spacing: T.sm) {
              Text(s.filming ? "Carrying on in" : s.first == s.last && s.line != nil ? "Filming line \(s.at + 1) in" : "Filming in").style(T.subtitleStyle, .semibold).padding(.horizontal, T.md).padding(.vertical, T.xs).background(T.background, in: Capsule())
              Text("\(n)").font(.system(size: T.figureStyle.size * 1.75, weight: .bold)).monospacedDigit().foregroundStyle(T.fillForeground).frame(width: 144, height: 144).background(T.fill, in: Circle())
            }.padding(T.lg)
          }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
        VStack(spacing: T.smd) {
          if counting != nil { Pill(title: "Cancel") { s.startOrStop() } }
          else {
            if !s.job.lines.isEmpty { Pill(title: s.stage == .paused ? "Carry on" : "Pause", main: s.stage == .paused, on: s.stage != .saving) { s.pauseOrCarryOn() } }
            Pill(title: "Stop", on: s.stage != .saving) { s.startOrStop() }
          }
          Text(counting != nil || s.job.lines.isEmpty ? "Or press Return" : s.stage == .paused ? "Space carries on, Return stops" : "Space pauses, Return stops").style(T.bodySmallStyle).foregroundStyle(T.textSecondary)
        }.frame(width: 260)
      }
    }.padding(.top, T.smd).padding(.bottom, T.lg).padding(.horizontal, T.lg).frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}
struct Main: View {
  @ObservedObject var s: Studio
  var body: some View {
    // Drawn at a size everything fits in, then shrunk to the window if the screen's smaller than that.
    GeometryReader { g in
      let k = min(1, g.size.width / 1360, g.size.height / 780), w = g.size.width / k, h = g.size.height / k
      Group { if s.stage != .ready { Reader(s: s) } else { switch s.page { case .home: Home(s: s); case .film: Ready(s: s); case .new: Write(s: s, isNew: true); case .edit: Write(s: s, isNew: false) } } }.frame(width: w, height: h).scaleEffect(k, anchor: .topLeading).frame(width: g.size.width, height: g.size.height, alignment: .topLeading)
    }.background(T.background.ignoresSafeArea()).foregroundStyle(T.text).preferredColorScheme(.dark)
  }
}

// MARK: checks that never touch the camera
func selfTest() -> Never {
  var bad = 0
  func ok(_ c: Bool, _ t: String) { print(c ? "ok  " : "FAIL", t); if !c { bad += 1 } }
  let jobs = loadJobs()
  ok(jobs.count == 5, "five things to film")
  ok(jobs.first?.lines.count == 10, "ten lines")
  ok(jobs.allSatisfy { $0.seconds > 0 || !$0.lines.isEmpty }, "everything has words or a length")
  func run(_ say: String, _ levels: [(Float, Double)], room: Float = -55) -> Double? {
    var p = Pace(), t = 0.0
    for _ in 0..<30 { _ = p.hear(room, need: 99) }; p.reset()
    for (db, secs) in levels { for i in 0..<Int(secs * 10) { t += 0.1; if p.hear(db + Float(i % 3), need: Pace.need(say)) { return t } } }
    return nil
  }
  let ten = jobs[0].lines[1].say, words = Double(ten.split(separator: " ").count) / 212 * 60
  if let t = run(ten, [(-22, words), (-55, 3)]) { ok(abs(t - words - Pace.pause) < 0.35, "moves on about a second after you stop") } else { ok(false, "moves on after you stop") }
  ok(run(ten, [(-55, 20)]) == nil, "silence never moves it on")
  ok(run(ten, [(-22, 1), (-55, 4)]) == nil, "a false start doesn't move it on")
  ok(run(ten, [(-22, words / 2), (-55, 0.5), (-22, words / 2)]) == nil, "a breath doesn't move it on")
  if let t = run(ten, [(-38, words), (-55, 3)]) { ok(t > words, "works when you talk quietly") } else { ok(false, "works when you talk quietly") }
  if let t = run(ten, [(-20, words), (-44, 3)], room: -44) { ok(abs(t - words - Pace.pause) < 0.35, "works with a fan going") } else { ok(false, "works with a fan going") }
  ok(jobs.flatMap { j in j.lines.filter { !$0.hold } }.allSatisfy { l in run(l.say, [(-24, Double(l.say.split(separator: " ").count) / 212 * 60), (-55, 3)]) != nil }, "moves on after every single line")
  let d = FileManager.default.temporaryDirectory.appendingPathComponent("rec-\(UUID())")
  try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
  for n in ["short-1.mov", "short-10.mov", "short-1.json", "extra-lines-3.mov"] { FileManager.default.createFile(atPath: d.appendingPathComponent(n).path, contents: nil) }
  ok(takes(of: jobs[0], in: d) == 10 && takes(of: jobs[1], in: d) == 3 && takes(of: jobs[2], in: d) == 0, "never films over an old take")
  try? FileManager.default.removeItem(at: d)
  cameraTest(ok); scriptTest(ok); exit(bad == 0 ? 0 : 1)
}
func cameraTest(_ ok: (Bool, String) -> Void) {
  func o(_ w: Int32, _ h: Int32, _ r: Double...) -> Offer { Offer(w: w, h: h, rates: r.map { ($0, $0) }) }
  let usb = [o(1280, 720, 30), o(1920, 1080, 25, 30, 60), o(3840, 2160, 15), o(3840, 2160, 25, 30)], phone = [Offer(w: 1920, h: 1080, rates: [(1, 60)]), Offer(w: 1920, h: 1440, rates: [(1, 30)])]
  ok(best(usb, for: 1080, 1920) == 3 && best(usb, for: 1920, 1080) == 1, "4K for upright, 1080 for wide, and never the slow one")
  ok(best(phone, for: 1080, 1920) == 1 && best([o(1280, 720, 30)], for: 1080, 1920) == 0 && best([], for: 1080, 1920) == nil, "the nearest there is when nothing's big enough")
  let new = [o(1920, 1080, 30), o(1080, 1920, 30)], old = [o(640, 480, 30), o(1280, 720, 30), o(1920, 1080, 30)]
  func is_(_ p: (at: Int, cut: Bool)?, _ at: Int, _ cut: Bool) -> Bool { p?.at == at && p?.cut == cut }
  ok(is_(plan(new, for: 1080, 1920, laptop: true), 1, false) && is_(plan(new, for: 1920, 1080, laptop: true), 0, false), "a Mac that can film upright does, with nothing cut")
  ok(is_(plan(old, for: 1080, 1920, laptop: true), 2, true) && is_(plan(old, for: 1920, 1080, laptop: true), 2, false) && plan([], for: 1080, 1920, laptop: true) == nil, "one that can't gets the middle of its biggest wide picture")
  // Dark on the left, bright in the middle, grey on the right. Cut upright, only the middle should be left.
  let b = Pretend.picture(3840, 2160, 0, CMTime(value: 7, timescale: 30)), px = CMSampleBufferGetImageBuffer(b)!
  CVPixelBufferLockBaseAddress(px, []); let y = CVPixelBufferGetBaseAddressOfPlane(px, 0)!, row = CVPixelBufferGetBytesPerRowOfPlane(px, 0)
  for r in 0..<2160 { memset(y + r * row, 30, 1300); memset(y + r * row + 1300, r < 1080 ? 200 : 150, 1240); memset(y + r * row + 2540, 90, 1300) }
  CVPixelBufferUnlockBaseAddress(px, [])
  let colour = [(kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2), (kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2), (kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2)]
  for (k, v) in colour { CVBufferSetAttachment(px, k, v, .shouldPropagate) }
  let c = Cutter(1080, 1920), began = Date(); var out: CMSampleBuffer?
  for _ in 0..<60 { out = c.cut(b) }
  let each = Date().timeIntervalSince(began) / 60 * 1000
  guard let out, let q = CMSampleBufferGetImageBuffer(out) else { return ok(false, "cuts a wide picture upright") }
  CVPixelBufferLockBaseAddress(q, .readOnly); let z = CVPixelBufferGetBaseAddressOfPlane(q, 0)!.assumingMemoryBound(to: UInt8.self), zr = CVPixelBufferGetBytesPerRowOfPlane(q, 0)
  func at(_ x: Int, _ y: Int) -> Int { Int(z[y * zr + x]) }
  func near(_ a: Int, _ b: Int) -> Bool { abs(a - b) <= 2 }
  let whole = CVPixelBufferGetWidth(q) == 1080 && CVPixelBufferGetHeight(q) == 1920 && [20, 540, 1059].allSatisfy { near(at($0, 100), 200) && near(at($0, 1800), 150) }
  ok(whole && CMSampleBufferGetPresentationTimeStamp(out) == CMTime(value: 7, timescale: 30), "cuts the middle out of a 4K picture, the right way up, at the same moment")
  CVPixelBufferUnlockBaseAddress(q, .readOnly)
  ok(colour.allSatisfy { CVBufferCopyAttachment(q, $0.0, nil).map { "\($0)" } == "\($0.1)" }, "with the same colours")
  ok(each < 15, String(format: "and quickly, %.1f thousandths of a second each", each))
}
func scriptTest(_ ok: (Bool, String) -> Void) {
  let r = readScript("# Three questions\r\n\r\n1. If you’re making tea, I’ve got **three questions** for you.\r\n[Hold the mug up]\r\n- Boil the kettle. [point] Get a mug.\r\n---\r\n(sit back)\r\n10 cups, same three questions.\r\n## The end\r\nThat’s “tea”.")
  ok(r.title == "Three questions" && r.lines.map(\.say) == ["If you’re making tea, I’ve got three questions for you.", "Boil the kettle. Get a mug.", "10 cups, same three questions.", "That’s “tea”."], "reads the words, not the numbers, dashes or headings")
  ok(r.lines.map(\.note) == ["", "Hold the mug up. point", "sit back", "The end"], "what to do goes with the line after it")
  let long = readScript((0..<4).map { "This is sentence number \($0) and it has exactly twelve words in it." }.joined(separator: " ")).lines, comma = readScript(Array(repeating: "one two three four five six,", count: 12).joined(separator: " ")).lines, none = readScript(Array(repeating: "word", count: 95).joined(separator: " ")).lines
  ok(long.count == 2 && long.allSatisfy { $0.say.hasSuffix("it.") } && comma.allSatisfy { $0.say.hasSuffix(",") && $0.say.split(separator: " ").count <= 30 } && none.count == 3, "splits long bits at a full stop, then a comma, then anywhere")
  ok(readScript("\n \n--\n[only a note]\n").lines.isEmpty, "nothing to say means no lines")
  for j in loadJobs() where !j.lines.isEmpty { let back = readScript(scriptText(j.lines), keeping: j.lines).lines; ok(zip(back, j.lines).allSatisfy { $0.say == $1.say && $0.note == $1.note && $0.hold == $1.hold } && back.count == j.lines.count, "changing \(j.title.lowercased()) and saving it straight back leaves it the same") }
  let was = filmsHome, dir = FileManager.default.temporaryDirectory.appendingPathComponent("films-\(UUID())"); filmsHome = dir; defer { filmsHome = was; try? FileManager.default.removeItem(at: dir) }
  do {
    let a = try Film.add("Nan’s 3 questions: \"where?\" / £££", Film.parts(r.lines, wide: false)), b = try Film.add("Nan’s 3 questions: \"where?\" / £££", Film.parts(r.lines, wide: true)), c = try Film.add("🔌🔌", Film.parts(r.lines, wide: false))
    ok(a.url.lastPathComponent == "nans-3-questions-where" && b.url.lastPathComponent == "nans-3-questions-where-2" && c.url.lastPathComponent == "film" && Film.all().count == 3, "two films with the same name never share a folder")
    let bad = a.takes.appendingPathComponent("script-7.mov"); FileManager.default.createFile(atPath: bad.path, contents: nil); try Cue.write([Cue(line: .min, at: 0, say: "x"), Cue(line: 1, at: 1e300, say: "y")], bad)
    FileManager.default.createFile(atPath: a.takes.appendingPathComponent("script-\(Int.max).mov").path, contents: nil)
    ok(newestClips(of: a.jobs[0], in: a.takes).isEmpty && takes(of: a.jobs[0], in: a.takes) == 7, "impossible numbers in somebody else's film don't close the app"); try FileManager.default.removeItem(at: bad)
    // Shot as line 2, then a line's put in above it.
    let film = a.takes.appendingPathComponent("script-1.mov"); FileManager.default.createFile(atPath: film.path, contents: nil); try Cue.write([Cue(line: 2, at: 0, say: r.lines[1].say)], film)
    let more = Job(id: "script", title: "", sub: "", wide: false, seconds: 0, lines: [Line(say: "New line.", note: "", hold: false)] + r.lines)
    ok(newestClips(of: a.jobs[0], in: a.takes).keys.sorted() == [1] && newestClips(of: more, in: a.takes).keys.sorted() == [2], "a clip follows its words when the script changes")
    let word = dir.appendingPathComponent("My script.docx"), plain = dir.appendingPathComponent("p.txt"); try "First thing to say.\n[wave]\nSecond thing, it’s £50.".write(to: plain, atomically: true, encoding: .utf8)
    let t = Process(); t.executableURL = URL(fileURLWithPath: "/usr/bin/textutil"); t.arguments = ["-convert", "docx", "-inputencoding", "UTF-8", "-output", word.path, plain.path]; try t.run(); t.waitUntilExit()
    ok(try readScript(words(in: word)).lines.map(\.say) == ["First thing to say.", "Second thing, it’s £50."], "reads a Word file")
    ok((try? words(in: dir.appendingPathComponent("x.pages"))) == nil, "says no to a file it can't read")
    let page = "<html><body><p>Not a Word file.</p></body></html>"
    ok(try wordFiles.keys.filter { $0 != "rtfd" }.allSatisfy { let f = dir.appendingPathComponent("web.\($0)"); try page.write(to: f, atomically: true, encoding: .utf8); return ((try? words(in: f)) ?? "").isEmpty }, "never opens a web page that's called a Word file")
    var odd = a; odd.jobs = [Job(id: "../../out", title: "", sub: "", wide: false, seconds: 0, lines: r.lines)]; odd.url = dir.appendingPathComponent("odd"); try odd.write()
    ok(Film.read(odd.url) == nil && Film.read(a.url) != nil, "won't open a film that'd save outside its own folder")
  } catch { ok(false, "films: \(error)") }
}
/// Three seconds, a three-second pause, then two more. The film should be five seconds with the sound still lined up.
func writeTest(_ dir: String) -> Never {
  for (name, w, h) in [("upright", 1080, 1920), ("wide", 1920, 1080)] {
    let t = Take(URL(fileURLWithPath: "\(dir)/\(name).mov")), wait = DispatchSemaphore(value: 0)
    for i in 0..<240 {
      if i == 90 { t.hold() }; if i == 180 { t.carryOn() }
      let at = CMTime(value: CMTimeValue(1000 + i), timescale: 30)
      // Loud for the first second, during the pause, and for the last second.
      t.picture(Pretend.picture(w, h, i, at)); t.sound(Pretend.sound(i < 30 || (90..<180).contains(i) || i >= 210 ? 9000 : 0, i, at)); usleep(16_000)
    }
    t.finish { _, e in print(name, e.map { "FAIL \($0)" } ?? "written", "dropped", t.dropped); wait.signal() }
    wait.wait()
  }
  exit(0)
}
@MainActor func shots(_ dir: String, _ w: CGFloat, _ h: CGFloat) -> Never {
  func snap(_ name: String, _ set: (Studio) -> Void) {
    let s = Studio(demo: true); set(s)
    let v = NSHostingView(rootView: Main(s: s).frame(width: w, height: h)); v.frame = .init(x: 0, y: 0, width: w, height: h)
    let win = NSWindow(contentRect: v.frame, styleMask: .borderless, backing: .buffered, defer: false); win.appearance = NSAppearance(named: .darkAqua); win.contentView = v
    v.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    let r = v.bitmapImageRepForCachingDisplay(in: v.bounds)!; v.cacheDisplay(in: v.bounds, to: r)
    try? r.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
  }
  snap("ready") { $0.level = -25; $0.heard = true }
  snap("saved") { $0.effects = ["Portrait", "Reactions"]; $0.level = -45; $0.counts = ["short": 2]; $0.saved = (URL(fileURLWithPath: "/"), "Saved, 1080 x 1920, 0:58", false) }
  snap("wide") { $0.job = $0.jobs[2]; $0.trouble = "I need the camera. Turn Recorder on in System Settings, Privacy & Security, Camera, then open me again." }
  snap("count") { $0.stage = .count(3) }
  snap("paused") { $0.stage = .paused; $0.at = 3; $0.time = 23 }
  for (n, j) in [("clips", 0), ("clips-wide", 2)] { snap(n) { s in s.job = s.jobs[j]; s.heard = true; s.level = -25
    for i in s.job.lines.indices { s.clips[i] = Clip(url: URL(fileURLWithPath: "/"), take: 1, cue: 0, from: 0, to: 1); s.thumbs[i] = Studio.standIn }; s.shown = 2; s.saved = (URL(fileURLWithPath: "/"), "Saved, 1080 x 1920, 0:58", false) } }
  for i in loadJobs()[0].lines.indices { snap("short-\(i + 1)") { $0.stage = .rolling; $0.at = i; $0.time = 23 } }
  for i in loadJobs()[2].lines.indices { snap("long-\(i + 1)") { $0.job = $0.jobs[2]; $0.stage = .rolling; $0.at = i; $0.time = 83 } }
  snap("chair") { $0.job = $0.jobs[3]; $0.stage = .rolling; $0.time = 4 }
  exit(0)
}

/// macOS drags windows back onto the screen, so a rehearsal's window has to refuse, or it lands on top of what you're doing.
final class Hidden: NSWindow { override func constrainFrameRect(_ r: NSRect, to screen: NSScreen?) -> NSRect { r } }
/// Runs the real screens and keys with a made-up camera, off to the side of the screen, and keeps a picture of every step.
@MainActor func rehearse(_ d: App, _ dir: String, _ part: String?) async {
  let s = d.studio!, cam = d.pretend!, began = Date()
  func wait(_ t: Double) async { try? await Task.sleep(nanoseconds: UInt64(t * 1e9)) }
  func key(_ c: UInt16) { for t in [NSEvent.EventType.keyDown, .keyUp] { NSApp.postEvent(NSEvent.keyEvent(with: t, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: d.win.windowNumber, context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: c)!, atStart: false) } }
  func snap(_ n: String) {
    print(String(format: "%5.1f", Date().timeIntervalSince(began)), n, "|", s.stage, "| line", s.at + 1, "| clip", s.shown.map { "\($0 + 1)" } ?? "none", s.playing ? "playing" : "still")
    if d.win.frame.maxX > -1000 { print("FAIL it's on the screen") }
    if d.win.frame.size != d.pretendSize { print("FAIL the window's grown to", d.win.frame.size) }
    if let i = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(d.win.windowNumber), [.boundsIgnoreFraming, .nominalResolution]) { try? NSBitmapImageRep(cgImage: i).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(dir)/\(n).png")) } else { print("no picture") }
  }
  /// Buttons are measured up from the bottom right corner of the page.
  func click(_ up: Double) { let k = min(1, d.win.frame.width / 1360, (d.win.frame.height - 28) / 780); clickAt(d.win.frame.width - 154 * k, up * k) }
  func clickAt(_ x: Double, _ y: Double) { let at = NSPoint(x: x, y: y)
    for t in [NSEvent.EventType.leftMouseDown, .leftMouseUp] { NSApp.postEvent(NSEvent.mouseEvent(with: t, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: d.win.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!, atStart: false) } }
  func say(_ t: Double) async { cam.level = -20; await wait(t); cam.level = -55; await wait(1.3) }
  await wait(1.5)
  func check(_ ok: Bool, _ t: String) { print(ok ? "  ok  " : "FAIL", t) }
  /// Finds the box you type in, so a rehearsal types into the real one.
  func box(_ v: NSView? = nil) -> NSTextView? { let v = v ?? d.win.contentView!; if let t = v as? NSTextView, t.isEditable, !t.isFieldEditor { return t }; for x in v.subviews { if let t = box(x) { return t } }; return nil }
  if part == "home" {
    // Where things are on the page, which is shrunk by k on a small screen.
    let W = Double(d.win.frame.width), H = Double(d.win.frame.height) - 28, k = min(1, min(W / 1360, H / 780)), pw = W / k, ph = H / k
    let across = ((pw - 72) / 264).rounded(.down), tile = (pw - 72) / across - 24
    snap("30-empty"); check(s.page == .home && s.shelves.isEmpty && !cam.on, "starts at home with the camera off")
    clickAt(W / 2, ((ph - 136) / 2 - 54) * k); await wait(0.6); check(s.page == .new, "New film opens the script page")
    key(36); key(51); key(49); await wait(0.4); check(s.stage == .ready && s.page == .new, "typing keys never start filming"); snap("31-new")
    guard let t = box() else { print("FAIL no box to type in"); exit(1) }
    t.insertText("[Look down the lens]\nThis is the first thing I’d say.\nThen this is the second.\n\nAnd the third one, to finish.", replacementRange: t.selectedRange()); await wait(0.6); snap("32-pasted")
    check(s.reading(true).lines.count == 3 && s.name(true) == "This is the first thing I’d", "what's typed turns into three lines")
    key(53); await wait(0.5); check(s.page == .home, "Esc goes home"); s.page = .new; await wait(0.4); check(box()?.string.contains("second") == true, "and what you'd typed is still there"); s.fresh.title = "A quick one"
    clickAt(W - 268 * k, 60 * k); await wait(1.2); snap("33-saved"); check(s.page == .film && s.film?.title == "A quick one" && s.canFilm && cam.on, "Save it opens the film, camera on")
    let folder = s.film!.url; check(FileManager.default.fileExists(atPath: folder.appendingPathComponent("film.json").path), "it's in its own folder")
    key(36); await wait(5.8); await say(2.2); await say(2); await say(2.4); await wait(3.6); check(s.stage == .ready && s.clips.count == 3, "three lines filmed into it"); snap("34-filmed")
    key(53); await wait(1); snap("35-home"); check(s.page == .home && !cam.on && s.shelves.first?.done == 3 && s.covers.count == 1, "Esc goes home, camera off, with its picture and how much is filmed")
    // Another program puts one in while the app's open.
    let p = Process(); p.executableURL = Bundle.main.executableURL; p.arguments = ["--add", sample!.path, "--title", "How to make a proper cup of tea every single time", "--films", filmsHome.path]; try? p.run(); await wait(4)
    check(p.terminationStatus == 0 && s.shelves.count == 2 && s.shelves[0].total == 20, "a film loaded in from outside shows up by itself")
    let q = Process(); q.executableURL = p.executableURL; q.arguments = p.arguments; try? q.run(); q.waitUntilExit(); check(q.terminationStatus == 1 && Film.all().count == 2, "and loading it twice doesn't make two")
    let word = URL(fileURLWithPath: dir).appendingPathComponent("The coffee one.docx"), plain = URL(fileURLWithPath: dir).appendingPathComponent("coffee.txt"), t2 = Process()
    try? "[Sit down first]\nCoffee’s a lot more complicated.\nYou need a grinder.\nYou need scales.\nAnd you need to care.".write(to: plain, atomically: true, encoding: .utf8)
    t2.executableURL = URL(fileURLWithPath: "/usr/bin/textutil"); t2.arguments = ["-convert", "docx", "-inputencoding", "UTF-8", "-output", word.path, plain.path]; try? t2.run(); t2.waitUntilExit()
    s.load(word); await wait(0.5); snap("36-word-file"); check(s.page == .new && s.fresh.title == "The coffee one" && s.reading(true).lines.count == 4, "a Word file fills the page in")
    s.load(URL(fileURLWithPath: "/tmp/nothing.pages")); await wait(0.3); snap("37-wrong-file"); check(s.problem != nil && s.fresh.title == "The coffee one", "a file it can't read says so and leaves the script alone")
    s.fresh = Draft(); s.back(); await wait(0.6)
    // Back into the first one, off the grid, to change a line.
    let shelf = s.shelves.firstIndex { $0.url.path == folder.path }; check(shelf == 1, "newest first"); clickAt((72 + tile * 1.5) * k, (ph - 236) * k); await wait(1.2); check(s.film?.url.path == folder.path && s.clips.count == 3 && s.canFilm, "clicking a film opens it with its clips")
    s.startEdit(); await wait(0.6); snap("38-change"); check(!cam.on && s.change.text.hasPrefix("[Look down the lens] This is"), "Change opens the script as it was")
    s.change.text += "\nHalf a thought"; key(53); await wait(0.8); check(s.page == .film && s.halfChanged, "Esc halfway through changing it goes back"); snap("38b-half-changed"); s.startEdit(); await wait(0.5); check(s.change.text.hasSuffix("Half a thought"), "and what you'd changed is still there")
    s.change.text = s.change.text.replacingOccurrences(of: "\nHalf a thought", with: "")
    s.change.text = "A new first line.\n" + s.change.text.replacingOccurrences(of: "second", with: "2nd"); s.save(false); await wait(1.2); snap("39-changed")
    check(s.clips.keys.sorted() == [1, 3] && s.toDo == 0, "lines that didn't change keep their clips"); check(s.job.lines[1].note == "Look down the lens", "and what to do")
    s.startEdit(); await wait(0.3); s.deleteFilm(); await wait(1); snap("40-deleted"); check(s.page == .home && s.shelves.count == 1 && !FileManager.default.fileExists(atPath: folder.path), "deleting a film takes it off the page")
    s.gone?.undo(); await wait(1); check(s.shelves.count == 2, "undo brings it back")
    for i in 1...14 { _ = try? Film.add(i % 3 == 0 ? "A much longer name for a film than anybody would really give it, number \(i)" : "Film \(i)", Film.parts(readScript("Something to say for number \(i), which goes on a bit so you can see how it looks.").lines, wide: i % 4 == 0)) }
    await wait(3.5); snap("41-lots"); check(s.shelves.count == 16, "sixteen films")
    let was = filmsHome; s.keep(in: URL(fileURLWithPath: dir).appendingPathComponent("elsewhere")); await wait(0.6); snap("42-lost"); check(s.shelves.isEmpty && s.lost, "a folder that's not there says so")
    try? FileManager.default.createDirectory(at: filmsHome, withIntermediateDirectories: true); await wait(3.2); check(s.shelves.isEmpty && !s.lost, "and once it is, it starts with an empty page")
    s.keep(in: was); await wait(0.6); check(s.shelves.count == 16, "and going back finds the ones that were there")
    exit(0)
  }
  s.open(try! Film.add("A proper cup of tea", loadJobs()).url); await wait(1)
  if part == "cams" {
    func shot() async -> CGSize { guard let u = s.saved?.url, let v = try? await AVURLAsset(url: u).loadTracks(withMediaType: .video).first else { return .zero }; return (try? await v.load(.naturalSize)) ?? .zero }
    snap("50-laptop"); check(s.camera?.laptop == true && s.cams.count == 1 && s.canFilm, "starts on the Mac's own camera")
    cam.cams.append(Pretend.other); s.plugs(gone: nil); await wait(1); snap("51-plugged-in"); check(s.cams.count == 2 && s.camera?.laptop == true && s.canFilm, "plugging another in puts it on the list and changes nothing else")
    s.pick(camera: "b"); await wait(0.6); snap("52-picked"); check(s.camera?.id == "b" && s.canFilm && s.sent.width == 3840 && s.size == s.want && s.soft == nil, "picking it films upright from a 4K picture")
    key(36); await wait(5.8); await say(2.2); key(36); await wait(1.5); snap("53-filmed"); check(await shot() == .init(width: 1080, height: 1920) && s.saved?.bad == false, "the film's 1080 x 1920")
    cam.sends = (1920, 1080); await wait(0.5); snap("54-left-on-1080"); check(s.canFilm && s.soft?.contains("4K") == true, "left on 1080 it still films, and says to set it to 4K")
    cam.sends = (1280, 720); await wait(0.5); snap("55-slow-cable"); check(s.canFilm && s.soft?.contains("cable") == true, "a slow cable says so"); cam.sends = (3840, 2160)
    s.pick(s.jobs[2]); await wait(0.8); cam.sends = (1920, 1080); await wait(0.5); snap("56-wide"); check(s.canFilm && s.size.width == 1920 && s.soft == nil, "wide films straight from 1080"); s.pick(s.jobs[0]); cam.sends = (3840, 2160); await wait(0.8)
    // Pulled out halfway through a take.
    s.saved = nil; s.film(1, 3); await wait(3.6); await say(1.5); check(s.stage == .rolling, "filming on it again")
    cam.on = false; cam.cams.removeLast(); s.plugs(gone: "b"); await wait(2.2); snap("57-pulled-out"); check(s.stage == .ready && s.camera?.laptop == true && s.canFilm, "pulled out halfway, it stops and goes back to the Mac's own")
    check(await shot() == .init(width: 1080, height: 1920), "and what was filmed is kept")
    cam.cams.append(Pretend.other); s.plugs(gone: nil); await wait(1.2); check(s.camera?.id == "b" && s.canFilm, "plugged back in, it comes back by itself")
    // Out and straight back in, then out while it's counting, then while the app's at home.
    s.plugs(gone: "b"); check(!s.canFilm, "can't film the moment it's gone"); await wait(1.2); check(s.camera?.id == "b" && s.canFilm, "a loose cable sorts itself out")
    key(36); await wait(1.5); cam.cams.removeLast(); s.plugs(gone: "b"); await wait(1.2); check(s.stage == .ready && s.camera?.laptop == true && s.canFilm, "pulled out during the count, it doesn't film")
    let film = s.film!.url; key(53); await wait(0.5); cam.cams.append(Pretend.other); s.plugs(gone: nil); await wait(1); check(s.page == .home && !cam.on, "plugged in at home, the camera stays off")
    s.open(film); await wait(1.2); check(s.camera?.id == "b" && s.canFilm, "and it's there when the film's opened")
    // Plugged in, but not sending anything.
    s.pick(camera: "a"); await wait(0.6); check(s.camera?.laptop == true && s.canFilm && s.sent == s.size, "picking the Mac's goes back to its own upright picture")
    s.pick(camera: "b"); try? await Task.sleep(nanoseconds: 50_000_000); cam.on = false; s.size = .zero; await wait(7); snap("58-no-picture"); check(s.trouble?.contains("USB streaming") == true && !s.canFilm, "no picture from it says what to check")
    cam.sends = (1920, 1080); cam.on = true; await wait(0.6); check(s.trouble == nil && s.canFilm, "and clears by itself when the picture comes")
    // A Mac whose own camera only films wide.
    cam.upright = false; s.pick(camera: "a"); await wait(0.8); snap("59-cut-upright"); check(s.camera?.laptop == true && s.canFilm && s.sent == .init(width: 1920, height: 1080) && s.soft?.contains("Cut") == true, "a Mac that can't film upright cuts its wide picture, and says so")
    s.saved = nil; s.film(4, 4); await wait(3.6); await say(2.2); s.stop(); await wait(1.5); check(await shot() == .init(width: 1080, height: 1920) && s.saved?.bad == false, "and that film's 1080 x 1920 too")
    s.pick(s.jobs[2]); await wait(0.8); check(s.canFilm && s.sent == s.size && s.soft == nil, "wide on it isn't cut at all")
    exit(0)
  }
  if part == "clips" {
    // Four quick lines to work with, moved on with the arrow.
    key(36); await wait(5.8); cam.level = -20
    for _ in 0..<3 { await wait(0.9); key(124) }
    await wait(0.9); cam.level = -55; key(36); await wait(1.2)
    check(s.clips.keys.sorted() == [0, 1, 2, 3], "four lines filmed, four clips"); guard let film = s.clips[1]?.url else { exit(1) }
    let there = { FileManager.default.fileExists(atPath: film.path) }
    s.show(1, play: false); key(51); await wait(0.6); snap("15b-deleted"); check(s.clips.keys.sorted() == [0, 2, 3] && there(), "deleting one clip leaves the rest of the film")
    s.binned?.undo(); await wait(0.6); snap("15c-undone"); check(s.clips.count == 4 && s.shown == 1, "undo brings it back")
    // Go back to line 1 with a click, then film line 2 on its own.
    if d.win.frame.width == 1710 { clickAt(190, 433); await wait(0.6); check(s.shown == 0 && s.playing, "clicking a line in the script goes back to its clip and plays it"); clickAt(323, 176); await wait(0.6); check(s.shown == 2 && s.playing, "clicking a small picture does too"); s.show(1, play: false) }
    await wait(0.4); snap("20-picked"); check(s.title(s.next) == "Film line 2 again" && s.toDo == 4, "the button films line 2 again, the other carries on from line 5")
    key(36); await wait(1); snap("21-count"); await wait(2.4); await say(4.5); snap("22-just-line-2"); await wait(3.4); snap("23-reshot")
    check(s.stage == .ready && s.shown == 1 && s.clips[1]?.take == 2 && Cue.read(s.clips[1]!.url).count == 1, "it stops by itself, and line 2 has its new clip")
    check([0, 2, 3].allSatisfy { s.clips[$0]?.take == 1 }, "the other lines keep theirs")
    key(51); await wait(0.5); check(s.clips[1]?.take == 1, "deleting the new one brings the old one back"); s.binned?.undo(); await wait(0.4)
    s.film(4, s.gap(from: 4).upperBound); await wait(3.4); cam.level = -20; await wait(1); key(123); await wait(0.3); check(s.at == 4, "carrying on starts at line 5 and won't go back before it"); key(36); await wait(1.2); cam.level = -55
    snap("24-carried-on"); check(s.clips[4]?.take == 3 && s.counts[s.job.id] == 5, "line 5's been added")
    s.show(7, play: false); await wait(0.4); snap("25-not-shot-yet"); check(s.title(s.next) == "Film from line 8", "a line that's not been shot can be picked too")
    // Deleting the lot.
    s.show(0, play: false); while s.clip != nil { s.deleteClip(); await wait(0.15) }
    await wait(0.4); snap("26-all-gone"); check(!there() && s.counts[s.job.id] == 0, "with every clip deleted, the films are in the Bin")
    s.binned?.undo(); await wait(0.5); check(s.clip != nil, "undo brings the last one back out of the Bin")
    exit(0)
  }
  snap("01-setup")
  key(36); await wait(0.5); snap("02-count"); await wait(2); snap("03-count"); await wait(3); snap("04-filming")
  await say(4); snap("05-next-line"); await say(5.5); snap("06-next-line")
  cam.level = -20; await wait(1); key(49); await wait(0.5); snap("07-paused"); await wait(2)
  key(49); await wait(0.5); snap("08-carry-on"); await wait(3); snap("09-filming-again")
  await say(2); key(36); await wait(1.5); snap("10-back")
  key(124); await wait(0.7); snap("11-right"); key(124); await wait(0.7); snap("12-right"); key(123); await wait(0.7); snap("13-left"); await wait(7.5); snap("14-clip-over")
  key(49); await wait(0.7); snap("15-space-plays-again")
  let early = s.clips[2]!; s.show(2, play: false); s.deleteClip(); await wait(0.3); check(s.clips[2] != nil && s.clips[2]!.cue < early.cue, "with the second go deleted, the first go shows")
  s.pick(s.jobs[2]); await wait(1); snap("16-wide"); key(36); await wait(6); snap("17-wide-filming"); await say(4); key(124); await wait(1); click(152); await wait(0.5); snap("17b-pause-button"); click(84); await wait(1.5); snap("18-wide-back")
  exit(0)
}

final class App: NSObject, NSApplicationDelegate {
  var win: NSWindow!, studio: Studio!, pretend: Pretend?
  func applicationDidFinishLaunching(_ n: Notification) {
    studio = Studio(pretend: pretend)
    win = (pretend == nil ? NSWindow.self : Hidden.self).init(contentRect: .init(x: 0, y: 0, width: 1200, height: 700), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
    win.title = "Recorder"; win.appearance = NSAppearance(named: .darkAqua); win.titleVisibility = .hidden; win.titlebarAppearsTransparent = true; win.isReleasedWhenClosed = false
    // The window decides how big the page is. Left alone, the page stretched the window to 5,000 points tall, and most of it was off the screen.
    let page = NSHostingView(rootView: Main(s: studio)); page.sizingOptions = []; page.autoresizingMask = [.width, .height]
    let box = NSView(frame: win.contentLayoutRect); page.frame = box.bounds; box.addSubview(page); win.contentView = box
    fit()
    if pretend == nil { win.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) } else { win.orderFrontRegardless() }
    NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in self?.fit() }
    NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
      guard let s = self?.studio, !e.modifierFlags.contains(.command) else { return e }
      // Away from a film, the keys are for typing.
      if s.page != .film { if e.keyCode == 53, s.page != .home { s.back(); return nil }; return e }
      switch e.keyCode {
      case 36, 76: if !e.isARepeat { s.startOrStop() }; return nil
      case 53: if !e.isARepeat { if s.stage != .ready { s.startOrStop() } else { s.back() } }; return nil
      case 51, 117: if !e.isARepeat { s.deleteClip() }; return nil
      case 49: if !e.isARepeat { if s.stage == .ready { s.playOrPause() } else { s.pauseOrCarryOn() } }; return nil
      case 124, 123:
        let by = e.keyCode == 124 ? 1 : -1
        if s.stage == .ready { s.nextClip(by) } else { s.move(by) }
        return nil
      default: return e
      }
    }
  }
  /// Fills whatever screen it's on, between the menu bar and the Dock.
  func fit() {
    guard let r = (win.screen ?? NSScreen.main)?.visibleFrame else { return }
    win.setFrame(pretendSize.map { .init(x: -6000, y: r.minY, width: $0.width, height: $0.height) } ?? r, display: true)
    note("window \(Int(win.frame.width))x\(Int(win.frame.height)) on a \(Int(r.width))x\(Int(r.height)) screen")
  }
  var pretendSize: CGSize?
  func applicationShouldTerminateAfterLastWindowClosed(_ a: NSApplication) -> Bool { true }
  /// Quitting halfway through a take saves it first.
  func applicationShouldTerminate(_ a: NSApplication) -> NSApplication.TerminateReply {
    guard let studio, studio.filming || studio.stage == .saving else { return .terminateNow }
    if studio.filming { studio.stop() }
    func wait(_ n: Int) { DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { if studio.stage == .ready || n > 50 { a.reply(toApplicationShouldTerminate: true) } else { wait(n + 1) } } }
    wait(0); return .terminateLater
  }
}
@main struct Go {
  @MainActor static func main() {
    let a = CommandLine.arguments
    for (k, n) in [("--films", 1), ("--write-test", 1), ("--shots", 3), ("--rehearse", 3)] { if let i = a.firstIndex(of: k), a.count <= i + n { print("\(k) needs \(n == 1 ? "a folder" : "a folder, a width and a height") after it."); exit(1) } }
    if let i = a.firstIndex(of: "--films") { filmsHome = URL(fileURLWithPath: a[i + 1]) }
    if a.contains("--add") { addFilm(a) }
    if a.contains("--test") { selfTest() }
    if let i = a.firstIndex(of: "--write-test") { writeTest(a[i + 1]) }
    if let n = try? logFile.resourceValues(forKeys: [.fileSizeKey]).fileSize, n > 1_000_000 { try? FileManager.default.removeItem(at: logFile) }
    let app = NSApplication.shared
    if let i = a.firstIndex(of: "--shots") { app.setActivationPolicy(.prohibited); shots(a[i + 1], CGFloat(Double(a[i + 2])!), CGFloat(Double(a[i + 3])!)) }
    let d = App(); app.delegate = d; app.setActivationPolicy(.regular)
    if let i = a.firstIndex(of: "--rehearse") {
      setvbuf(stdout, nil, _IOLBF, 0); app.setActivationPolicy(.accessory); d.pretend = Pretend(); d.pretendSize = .init(width: Double(a[i + 2])!, height: Double(a[i + 3])!)
      filmsHome = URL(fileURLWithPath: a[i + 1]).appendingPathComponent("films"); logFile = URL(fileURLWithPath: a[i + 1]).appendingPathComponent("log.txt"); binHome = URL(fileURLWithPath: a[i + 1])
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { Task { await rehearse(d, a[i + 1], a.count > i + 4 ? a[i + 4] : nil) } }
    }
    let menu = NSMenu(), top = NSMenuItem(), sub = NSMenu(); menu.addItem(top); top.submenu = sub
    sub.addItem(withTitle: "Quit Recorder", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"); app.mainMenu = menu
    // Without this, pasting a script in does nothing.
    let edit = NSMenuItem(), e = NSMenu(title: "Edit"); menu.addItem(edit); edit.submenu = e
    for (t, a, k) in [("Undo", "undo:", "z"), ("Redo", "redo:", "Z"), ("Cut", "cut:", "x"), ("Copy", "copy:", "c"), ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a")] { e.addItem(withTitle: t, action: Selector(a), keyEquivalent: k) }
    withExtendedLifetime(d) { app.run() }
  }
}
