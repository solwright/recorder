import AVFoundation
import VideoToolbox

// MARK: the cameras you can pick
/// Only a Mac's own camera can film upright, and not on every Mac. Anything else sends a wide picture, which gets cut to fit.
struct Cam: Identifiable, Equatable {
  let id, name, model: String; let laptop: Bool
  private static let builtIn: Int32 = 0x626c746e, usb: Int32 = 0x75736220
  static func mics() -> [AVCaptureDevice] {
    AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified).devices
  }
  /// The Mac's own is first, so that's the one it falls back on.
  static func all() -> [Cam] {
    AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external], mediaType: .video, position: .unspecified).devices
      .map { Cam(id: $0.uniqueID, name: $0.localizedName, model: $0.modelID, laptop: $0.transportType == builtIn) }.sorted { $0.laptop && !$1.laptop }
  }
  /// A plugged-in mic first, then the one on the camera you've picked, so your lips match, then the Mac's own.
  /// Bluetooth is never picked for you, because it sounds worse, and nor is the mic on a camera you're not using.
  static func bestMic(for id: String) -> AVCaptureDevice? {
    let all = mics(), cams = AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .video, position: .unspecified).devices
    func on(_ c: AVCaptureDevice, _ m: AVCaptureDevice) -> Bool { m.localizedName == c.localizedName || c.linkedDevices.contains { $0.uniqueID == m.uniqueID } }
    return all.first { m in m.transportType == usb && !cams.contains { on($0, m) } }
      ?? all.first { m in cams.contains { $0.uniqueID == id && on($0, m) } }
      ?? all.first { $0.transportType == builtIn } ?? all.first
  }
}

// MARK: which of a camera's pictures to ask for
struct Offer { let w, h: Int32; let rates: [(low: Double, high: Double)] }
/// How far the nearest speed is from 30 a second.
private func off(_ r: (low: Double, high: Double)) -> Double { max(r.low - 30, 30 - r.high, 0) }
/// The smallest picture that fills the film without being blown up, or the nearest there is. A slow one only wins if they're all slow.
func best(_ all: [Offer], for w: Int32, _ h: Int32) -> Int? {
  func score(_ o: Offer) -> (Int, Double, Int, Double) {
    let slow = o.rates.map(off).min() ?? 30
    return (slow > 6 ? 1 : 0, max(1, Double(w) / Double(o.w), Double(h) / Double(o.h)), Int(o.w) * Int(o.h), slow)
  }
  return all.indices.min { score(all[$0]) < score(all[$1]) }
}
/// The picture to ask for, and if it needs cutting. A Mac's own camera gives its real shape if it's got one.
func plan(_ all: [Offer], for w: Int32, _ h: Int32, laptop: Bool) -> (at: Int, cut: Bool)? {
  if laptop, let n = all.firstIndex(where: { $0.w == w && $0.h == h }) { return (n, false) }
  return best(all, for: w, h).map { ($0, true) }
}
extension AVCaptureDevice.Format {
  var offer: Offer { let d = CMVideoFormatDescriptionGetDimensions(formatDescription); return Offer(w: d.width, h: d.height, rates: videoSupportedFrameRateRanges.map { ($0.minFrameRate, $0.maxFrameRate) }) }
  /// As near to 30 a second as it goes. Asking for a speed it hasn't got closes the app.
  var pace: CMTime? {
    guard let r = videoSupportedFrameRateRanges.min(by: { off(($0.minFrameRate, $0.maxFrameRate)) < off(($1.minFrameRate, $1.maxFrameRate)) }) else { return nil }
    return r.minFrameRate > 30 ? r.maxFrameDuration : r.maxFrameRate < 30 ? r.minFrameDuration : CMTime(value: 1, timescale: 30)
  }
}

// MARK: cuts the middle out of a wide picture
/// Makes every picture exactly the size the film needs. Used for any camera that can't film that shape itself.
final class Cutter {
  private let w, h: Int32
  private var mover: VTPixelTransferSession?, pool: CVPixelBufferPool?
  init(_ w: Int32, _ h: Int32) {
    self.w = w; self.h = h
    VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &mover)
    if let mover { VTSessionSetProperty(mover, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Trim) }
    CVPixelBufferPoolCreate(nil, nil, [kCVPixelBufferWidthKey: w, kCVPixelBufferHeightKey: h, kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pool)
  }
  func cut(_ b: CMSampleBuffer) -> CMSampleBuffer? {
    guard let from = CMSampleBufferGetImageBuffer(b) else { return nil }
    if CVPixelBufferGetWidth(from) == Int(w), CVPixelBufferGetHeight(from) == Int(h) { return b }
    var to: CVPixelBuffer?
    guard let mover, let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &to) == kCVReturnSuccess, let to, VTPixelTransferSessionTransferImage(mover, from: from, to: to) == noErr,
      let when = try? b.sampleTimingInfos().first, let f = try? CMVideoFormatDescription(imageBuffer: to) else { return nil }
    return try? CMSampleBuffer(imageBuffer: to, formatDescription: f, sampleTiming: when)
  }
}
