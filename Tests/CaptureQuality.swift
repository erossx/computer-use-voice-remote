import AVFoundation
// Live signed Airo test target. No screen output or audio files.
// Prime silent AUHAL output before capturing Airo Mic via ScreenCaptureKit.
import Cocoa
import CoreAudio
import ScreenCaptureKit

final class AudioProbe: NSObject, SCStreamOutput, SCStreamDelegate {
  var active = 0
  var frames = 0, peak: Float = 0
  func stream(
    _ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType
  ) {
    guard type == .microphone, let format = buffer.formatDescription?.audioStreamBasicDescription
    else { return }
    if frames == 0 {
      print(
        format.mSampleRate, format.mChannelsPerFrame, format.mBitsPerChannel, format.mFormatFlags)
    }
    frames += buffer.numSamples
    try? buffer.withAudioBufferList { list, _ in
      for b in list {
        guard let ptr = b.mData else { continue }
        if format.mBitsPerChannel == 32 {
          for x in UnsafeBufferPointer(
            start: ptr.assumingMemoryBound(to: Float.self), count: Int(b.mDataByteSize) / 4)
          {
            peak = max(peak, abs(x))
            if abs(x) > 0.01 { active += 1 }
          }
        } else if format.mBitsPerChannel == 16 {
          for x in UnsafeBufferPointer(
            start: ptr.assumingMemoryBound(to: Int16.self), count: Int(b.mDataByteSize) / 2)
          { peak = max(peak, abs(Float(x) / 32768)) }
        }
      }
    }
  }
}
enum CheckError: Error { case deviceBusy, noDisplay, noCapture, audioMismatch }
@main struct CaptureQuality {
  static func main() async { do { try await run() } catch { print("FAIL",error); exit(1) } }
  static func run() async throws {
    let v = virtualMicID
    guard v != 0, ids(v, kAudioDevicePropertyDeviceIsRunningSomewhere) == [0], currentInput != v
    else { throw CheckError.deviceBusy }
    let old = currentInput
    let sink = Sink()
    defer { sink.stop() }
    let content = try await SCShareableContent.excludingDesktopWindows(
      true, onScreenWindowsOnly: true)
    guard let display = content.displays.first else { throw CheckError.noDisplay }
    let filter = SCContentFilter(display: display, including: [])
    let config = SCStreamConfiguration()
    config.width = 2
    config.height = 2
    config.capturesAudio = false
    config.captureMicrophone = true
    config.microphoneCaptureDeviceID = VirtualMic.uid
    let probe = AudioProbe()
    let queue = DispatchQueue(label: "test")
    let stream = SCStream(filter: filter, configuration: config, delegate: probe)
    try stream.addStreamOutput(probe, type: .microphone, sampleHandlerQueue: queue)
    try sink.start(device: v)
    try await Task.sleep(for: .milliseconds(500))
    try await stream.startCapture()
    try await Task.sleep(for: .seconds(1))
    guard capturing(v) else {
      try await stream.stopCapture()
      throw CheckError.noCapture
    }
    var packet = Data()
    for i in 0..<960 {
      var x = Int16(sin(Double(i) * Double.pi / 24) * 8192)
      withUnsafeBytes(of: &x) { packet.append(contentsOf: $0) }
    }
    let origin = ProcessInfo.processInfo.systemUptime
    for i in 0..<100 {
      sink.push48(packet)
      let pause =
        origin + Double(i + 1) * 0.02 + (i % 10 == 6 ? 0.065 : 0.0)
        - ProcessInfo.processInfo.systemUptime
      if pause > 0 { try await Task.sleep(for: .seconds(pause)) }
    }
    print("underruns", sink.outputGaps)
    let interruptions = sink.outputGaps
    try await Task.sleep(for: .milliseconds(350))
    sink.silence()
    try await stream.stopCapture()
    sink.stop()
    let (frames, peak, active) = queue.sync { (probe.frames, probe.peak, probe.active) }
    print("frames", frames, "peak", peak, "nonzero", active)
    guard currentInput == old, (0.24...0.26).contains(peak), active >= 183950, interruptions == 0
    else { throw CheckError.audioMismatch }
    print("PASS 48 kHz across processes with repeated 65 ms delivery delays")
  }
}
