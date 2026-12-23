import AVFoundation
import CoreAudio
import Foundation
@testable import PlayerCore
import Synchronization
import Testing

@Suite struct BitCorrectnessTests {
  private final class SampleCollector: Sendable {
    private let storage = Mutex<[[UInt32]]>([])

    init(channelCount: Int) {
      storage.withLock { $0 = Array(repeating: [], count: channelCount) }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
      let frameLength = Int(buffer.frameLength)
      let channelCount = Int(buffer.format.channelCount)
      guard frameLength > 0, let channelData = unsafe buffer.floatChannelData else { return }
      let captured = (0..<channelCount).map { channel in
        let pointer = unsafe channelData[channel]
        return (0..<frameLength).map { unsafe pointer[$0].bitPattern }
      }
      storage.withLock { channels in
        for channel in 0..<min(channels.count, captured.count) {
          channels[channel].append(contentsOf: captured[channel])
        }
      }
    }

    func snapshot() -> [[UInt32]] {
      storage.withLock { $0 }
    }

    func hasCapturedAtLeast(_ requiredFrames: Int, afterFirstNonZeroIn channelCount: Int) -> Bool {
      storage.withLock { channels in
        guard channels.count >= channelCount else { return false }
        for channel in 0..<channelCount {
          guard let firstNonZero = channels[channel].firstIndex(where: { $0 != 0 }) else {
            return false
          }
          if channels[channel].count - firstNonZero < requiredFrames {
            return false
          }
        }
        return true
      }
    }
  }

  @Test func preservesBitsWithoutResamplingForSupportedDeviceFormat() async throws {
    let device: AudioDeviceID
    let deviceInfo: CoreAudioOutputInfo
    do {
      (device, deviceInfo) = try CoreAudioProperties.outputInfo(for: nil)
    } catch CoreAudioOutputError.noDefaultOutput, CoreAudioOutputError.noOutputDevice {
      return
    }

    let originalRate = deviceInfo.sampleRate
    defer {
      try? CoreAudioProperties.setSampleRate(originalRate, on: device)
    }

    let supportedRate = try chooseSupportedSampleRate(for: device, preferred: originalRate)
    let channelCount = 2
    let frameCount = 4_096

    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("simple-music-player-bitcheck-\(UUID().uuidString).wav")
    defer { try? FileManager.default.removeItem(at: url) }
    try makeDeterministicWaveFile(
      at: url,
      sampleRate: UInt32(supportedRate.rounded()),
      channels: UInt16(channelCount),
      frameCount: UInt32(frameCount)
    )

    let expectedFile = try AVAudioFile(forReading: url)
    let format = expectedFile.processingFormat
    #expect(format.sampleRate == supportedRate)
    #expect(Int(format.channelCount) == channelCount)

    let expectedBuffer = try #require(
      AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount))
    )
    try expectedFile.read(into: expectedBuffer)
    #expect(Int(expectedBuffer.frameLength) == frameCount)

    let expectedBits = extractBitPatterns(from: expectedBuffer)

    let output = try CoreAudioOutputPlugin(
      deviceID: device,
      sampleRate: format.sampleRate,
      format: format
    )
    defer { try? output.stop() }

    // Verify no sample-rate mismatch anywhere in the output chain.
    #expect(abs(output.info.sampleRate - format.sampleRate) < 0.01)
    #expect(abs(output.mixerOutputFormat.sampleRate - format.sampleRate) < 0.01)
    #expect(abs(output.outputNodeInputFormat.sampleRate - format.sampleRate) < 0.01)
    #expect(abs(output.outputNodeOutputFormat.sampleRate - format.sampleRate) < 0.01)
    let actualDeviceRate = try CoreAudioProperties.read(
      device,
      CoreAudioProperties.address(kAudioDevicePropertyNominalSampleRate),
      initial: Float64(0)
    )
    #expect(abs(actualDeviceRate - format.sampleRate) < 0.01)

    let collector = SampleCollector(channelCount: Int(output.mixerOutputFormat.channelCount))
    try output.installMixerTap(bufferSize: 1024) { buffer in
      collector.append(buffer)
    }
    defer { output.removeMixerTap() }

    let playbackFile = try AVAudioFile(forReading: url)
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      let resumed = Mutex(false)
      output.scheduleSegment(
        file: playbackFile,
        startingFrame: 0,
        frameCount: AVAudioFrameCount(frameCount)
      ) {
        let shouldResume = resumed.withLock { flag in
          if flag { return false }
          flag = true
          return true
        }
        if shouldResume {
          continuation.resume()
        }
      }

      do {
        try output.start()
      } catch {
        let shouldResume = resumed.withLock { flag in
          if flag { return false }
          flag = true
          return true
        }
        if shouldResume {
          continuation.resume(throwing: error)
        }
      }
    }

    // Wait for the tap to flush the final rendered buffer before stopping.
    for _ in 0..<200 {
      if collector.hasCapturedAtLeast(frameCount, afterFirstNonZeroIn: channelCount) {
        break
      }
      try await Task.sleep(for: .milliseconds(10))
    }
    try output.stop()

    let capturedBits = collector.snapshot()
    try #require(capturedBits.count >= channelCount)

    for channel in 0..<channelCount {
      let recorded = capturedBits[channel]
      let firstNonZero = try #require(
        recorded.firstIndex(where: { $0 != 0 }),
        "Expected non-zero audio samples on channel \(channel), got \(recorded.count) frames."
      )
      try #require(
        recorded.count - firstNonZero >= frameCount,
        "Captured \(recorded.count - firstNonZero) frames after start, expected at least \(frameCount)."
      )
      let slice = Array(recorded[firstNonZero..<(firstNonZero + frameCount)])
      #expect(
        slice == expectedBits[channel],
        "Channel \(channel) samples differed from source bits (possible resampling or gain alteration)."
      )
    }
  }

  private func chooseSupportedSampleRate(for device: AudioDeviceID, preferred: Double) throws -> Double {
    if try CoreAudioProperties.supportsSampleRate(preferred, on: device) {
      return preferred
    }
    let candidates = [48_000.0, 44_100.0, 96_000.0, 88_200.0]
    for rate in candidates where try CoreAudioProperties.supportsSampleRate(rate, on: device) {
      return rate
    }
    return preferred
  }

  private func extractBitPatterns(from buffer: AVAudioPCMBuffer) -> [[UInt32]] {
    let frames = Int(buffer.frameLength)
    let channels = Int(buffer.format.channelCount)
    guard let channelData = unsafe buffer.floatChannelData else { return [] }
    return (0..<channels).map { channel in
      let pointer = unsafe channelData[channel]
      return (0..<frames).map { unsafe pointer[$0].bitPattern }
    }
  }

  private func makeDeterministicWaveFile(
    at url: URL,
    sampleRate: UInt32,
    channels: UInt16,
    frameCount: UInt32
  ) throws {
    let blockAlign = channels * 2
    let dataSize = frameCount * UInt32(blockAlign)
    var data = Data()
    data.append(contentsOf: "RIFF".utf8)
    data.appendLE(36 + dataSize)
    data.append(contentsOf: "WAVEfmt ".utf8)
    data.appendLE(UInt32(16))
    data.appendLE(UInt16(1))
    data.appendLE(channels)
    data.appendLE(sampleRate)
    data.appendLE(sampleRate * UInt32(blockAlign))
    data.appendLE(blockAlign)
    data.appendLE(UInt16(16))
    data.append(contentsOf: "data".utf8)
    data.appendLE(dataSize)

    // Low-amplitude (-66 dBFS), non-zero, non-periodic step pattern so any
    // interpolation/resampling alters sample values while staying quiet.
    for frame in 0..<frameCount {
      for channel in 0..<channels {
        let magnitude = Int16((Int(frame) * 7 + Int(channel) * 3) % 15) + 1
        let sample: Int16 = frame.isMultiple(of: 2) ? magnitude : -magnitude
        data.appendLE(UInt16(bitPattern: sample))
      }
    }
    try data.write(to: url)
  }
}

private extension CoreAudioOutputPlugin {
  var mixerOutputFormat: AVAudioFormat {
    engine.mainMixerNode.outputFormat(forBus: 0)
  }

  var outputNodeInputFormat: AVAudioFormat {
    engine.outputNode.inputFormat(forBus: 0)
  }

  var outputNodeOutputFormat: AVAudioFormat {
    engine.outputNode.outputFormat(forBus: 0)
  }

  func installMixerTap(
    bufferSize: AVAudioFrameCount = 1024,
    handler: @escaping @Sendable (AVAudioPCMBuffer) -> Void
  ) throws {
    try engine.mainMixerNode.__installTap(
      onBus: 0,
      bufferSize: bufferSize,
      format: nil,
      error: ()
    ) { buffer, _ in
      handler(buffer)
    }
  }

  func removeMixerTap() {
    engine.mainMixerNode.removeTap(onBus: 0)
  }
}

private extension Data {
  mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
    for offset in 0..<MemoryLayout<T>.size {
      append(UInt8(truncatingIfNeeded: value >> (offset * 8)))
    }
  }
}
