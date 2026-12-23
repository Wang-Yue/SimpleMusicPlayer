import Foundation
import PlayerCore
import Testing

@Suite struct AudioToolboxDecoderTests {
  @Test func decodesGeneratedWaveFile() throws {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("simple-music-player-\(UUID().uuidString).wav")
    defer { try? FileManager.default.removeItem(at: url) }
    try makeWaveFile(at: url)

    let metadata = try AudioToolboxDecoder.metadata(for: url)
    let track = AudioTrack(
      url: url,
      title: "Test tone",
      duration: metadata.duration,
      sampleRate: metadata.sampleRate,
      channels: metadata.channels,
      channelLabels: metadata.channelLabels
    )
    var samples: [Double] = []
    try AudioToolboxDecoder.decode(track, startingAt: 0) { chunk, sampleCount in
      samples.append(contentsOf: copySamples(chunk, count: sampleCount))
    }

    #expect(abs(metadata.duration - 0.01) < 0.001)
    #expect(metadata.sampleRate == 48_000)
    #expect(metadata.channels == 2)
    #expect(samples.count == 480 * 2)
    #expect(samples.contains { abs($0) > 0.01 })
  }

  @Test func seeksAccuratelyWithinWaveFile() throws {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("simple-music-player-\(UUID().uuidString).wav")
    defer { try? FileManager.default.removeItem(at: url) }
    try makeWaveFile(at: url)

    let metadata = try AudioToolboxDecoder.metadata(for: url)
    let track = AudioTrack(
      url: url,
      title: "Test tone",
      startTime: 0.003,
      duration: 0.007,
      sampleRate: metadata.sampleRate,
      channels: metadata.channels,
      channelLabels: metadata.channelLabels
    )
    var samples: [Double] = []
    try AudioToolboxDecoder.decode(track, startingAt: 0.002) { chunk, sampleCount in
      samples.append(contentsOf: copySamples(chunk, count: sampleCount))
    }

    #expect(abs(metadata.duration - 0.01) < 0.001)
    #expect(samples.count == 240 * 2)
    #expect(samples.first.map { abs($0) > 0.2 } ?? false)
  }

  @Test func decodesFLAC() throws {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("simple-music-player-\(UUID().uuidString).flac")
    defer { try? FileManager.default.removeItem(at: url) }
    try AudioToolboxTestFixtures.writeFLAC(to: url, channels: 2)

    let metadata = try AudioToolboxDecoder.metadata(for: url)
    let track = AudioTrack(
      url: url,
      title: "Test tone",
      duration: metadata.duration,
      sampleRate: metadata.sampleRate,
      channels: metadata.channels,
      channelLabels: metadata.channelLabels
    )
    var samples: [Double] = []
    try AudioToolboxDecoder.decode(track, startingAt: 0) { chunk, sampleCount in
      samples.append(contentsOf: copySamples(chunk, count: sampleCount))
    }

    #expect(abs(metadata.duration - 0.1) < 0.001)
    #expect(metadata.sampleRate == 48_000)
    #expect(metadata.channels == 2)
    #expect(samples.count == 4_800 * 2)
    #expect(samples.contains { abs($0) > 0.01 })
  }

  @Test func seeksAccuratelyWithinFLAC() throws {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("simple-music-player-\(UUID().uuidString).flac")
    defer { try? FileManager.default.removeItem(at: url) }
    try AudioToolboxTestFixtures.writeFLAC(to: url, channels: 2)

    let metadata = try AudioToolboxDecoder.metadata(for: url)
    let track = AudioTrack(
      url: url,
      title: "Test tone",
      startTime: 0.003,
      duration: 0.007,
      sampleRate: metadata.sampleRate,
      channels: metadata.channels,
      channelLabels: metadata.channelLabels
    )
    var samples: [Double] = []
    try AudioToolboxDecoder.decode(track, startingAt: 0.002) { chunk, sampleCount in
      samples.append(contentsOf: copySamples(chunk, count: sampleCount))
    }

    #expect(samples.count == 240 * 2)
    #expect(samples.first.map { abs($0) > 0.05 } ?? false)
  }

  @Test func decodesMonoFLACWithoutExpandingChannels() throws {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("simple-music-player-\(UUID().uuidString).flac")
    defer { try? FileManager.default.removeItem(at: url) }
    try AudioToolboxTestFixtures.writeFLAC(to: url, channels: 1)

    let metadata = try AudioToolboxDecoder.metadata(for: url)
    let track = AudioTrack(
      url: url,
      title: "Mono tone",
      duration: metadata.duration,
      sampleRate: metadata.sampleRate,
      channels: metadata.channels,
      channelLabels: metadata.channelLabels
    )
    var decodedSampleCount = 0
    try AudioToolboxDecoder.decode(track, startingAt: 0) { _, sampleCount in
      decodedSampleCount += sampleCount
    }

    #expect(metadata.channels == 1)
    #expect(metadata.channelLabels == [AudioChannelLabel.center.rawValue])
    #expect(decodedSampleCount == 4_800)
  }

  @Test func decodesMonoWithoutExpandingChannels() throws {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("simple-music-player-\(UUID().uuidString).wav")
    defer { try? FileManager.default.removeItem(at: url) }
    try makeWaveFile(at: url, channels: 1)

    let metadata = try AudioToolboxDecoder.metadata(for: url)
    let track = AudioTrack(
      url: url,
      title: "Mono tone",
      duration: metadata.duration,
      sampleRate: metadata.sampleRate,
      channels: metadata.channels,
      channelLabels: metadata.channelLabels
    )
    var decodedSampleCount = 0
    try AudioToolboxDecoder.decode(track, startingAt: 0) { _, sampleCount in
      decodedSampleCount += sampleCount
    }

    #expect(metadata.channels == 1)
    #expect(metadata.channelLabels.count == 1)
    #expect(decodedSampleCount == 480)
  }

  @Test func preservesSurroundChannelLabelsAndSamples() throws {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("simple-music-player-\(UUID().uuidString).wav")
    defer { try? FileManager.default.removeItem(at: url) }
    try makeWaveFile(at: url, channels: 6)

    let metadata = try AudioToolboxDecoder.metadata(for: url)
    let track = AudioTrack(
      url: url,
      title: "Surround tone",
      duration: metadata.duration,
      sampleRate: metadata.sampleRate,
      channels: metadata.channels,
      channelLabels: metadata.channelLabels
    )
    var decodedSampleCount = 0
    try AudioToolboxDecoder.decode(track, startingAt: 0) { _, sampleCount in
      decodedSampleCount += sampleCount
    }

    #expect(metadata.channels == 6)
    #expect(metadata.channelLabels == [1, 2, 3, 4, 5, 6])
    #expect(decodedSampleCount == 480 * 6)
  }

  @Test func resamplesWhenOutputSampleRateDiffers() throws {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("simple-music-player-\(UUID().uuidString).wav")
    defer { try? FileManager.default.removeItem(at: url) }
    try makeWaveFile(at: url)

    let metadata = try AudioToolboxDecoder.metadata(for: url)
    let track = AudioTrack(
      url: url,
      title: "Test tone",
      duration: metadata.duration,
      sampleRate: metadata.sampleRate,
      channels: metadata.channels,
      channelLabels: metadata.channelLabels
    )
    var decodedSampleCount = 0
    try AudioToolboxDecoder.decode(track, startingAt: 0, outputSampleRate: 44_100) { _, sampleCount in
      decodedSampleCount += sampleCount
    }

    #expect(decodedSampleCount == 441 * 2)
  }

  private func makeWaveFile(at url: URL, channels: UInt16 = 2) throws {
    let sampleRate: UInt32 = 48_000
    let sampleCount: UInt32 = 480
    let dataSize = sampleCount * UInt32(channels) * 2
    let blockAlign = channels * 2
    let extensible = channels > 2
    let formatChunkSize: UInt32 = extensible ? 40 : 16
    var data = Data()
    data.append(contentsOf: "RIFF".utf8)
    data.appendLE(20 + formatChunkSize + dataSize)
    data.append(contentsOf: "WAVEfmt ".utf8)
    data.appendLE(formatChunkSize)
    data.appendLE(extensible ? UInt16(0xFFFE) : UInt16(1))
    data.appendLE(channels)
    data.appendLE(sampleRate)
    data.appendLE(sampleRate * UInt32(blockAlign))
    data.appendLE(blockAlign)
    data.appendLE(UInt16(16))
    if extensible {
      data.appendLE(UInt16(22))
      data.appendLE(UInt16(16))
      data.appendLE(channels == 6 ? UInt32(0x3F) : UInt32(0))
      data.appendLE(UInt32(1))
      data.appendLE(UInt16(0))
      data.appendLE(UInt16(0x10))
      data.append(contentsOf: [0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71])
    }
    data.append(contentsOf: "data".utf8)
    data.appendLE(dataSize)
    for index in 0..<sampleCount {
      let sample = Int16(12_000 * sin(2 * Double.pi * 440 * Double(index) / Double(sampleRate)))
      for _ in 0..<channels {
        data.appendLE(UInt16(bitPattern: sample))
      }
    }
    try data.write(to: url)
  }
}

private func copySamples(_ samples: Span<Double>, count: Int) -> [Double] {
  precondition(count >= 0 && count <= samples.count)
  var copy: [Double] = []
  copy.reserveCapacity(count)
  for index in 0..<count {
    copy.append(samples[index])
  }
  return copy
}

private extension Data {
  mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
    for offset in 0..<MemoryLayout<T>.size {
      append(UInt8(truncatingIfNeeded: value >> (offset * 8)))
    }
  }
}
