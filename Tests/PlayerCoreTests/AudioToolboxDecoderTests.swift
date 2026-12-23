import Foundation
@testable import PlayerCore
import Testing

@Suite struct AudioMetadataTests {
  @Test func readsWaveMetadata() async throws {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("simple-music-player-\(UUID().uuidString).wav")
    defer { try? FileManager.default.removeItem(at: url) }
    try makeWaveFile(at: url, channels: 2)

    let metadata = try await MediaLibrary.metadata(for: url)
    #expect(abs(metadata.duration - 0.01) < 0.001)
    #expect(metadata.sampleRate == 48_000)
    #expect(metadata.channels == 2)
  }

  @Test func readsFLACMetadata() async throws {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("simple-music-player-\(UUID().uuidString).flac")
    defer { try? FileManager.default.removeItem(at: url) }
    try AudioToolboxTestFixtures.writeFLAC(to: url, channels: 2)

    let metadata = try await MediaLibrary.metadata(for: url)
    #expect(abs(metadata.duration - 0.1) < 0.001)
    #expect(metadata.sampleRate == 48_000)
    #expect(metadata.channels == 2)
  }

  @Test func readsMonoAndSurroundChannelCounts() async throws {
    let monoURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("simple-music-player-\(UUID().uuidString).flac")
    let surroundURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("simple-music-player-\(UUID().uuidString).wav")
    defer {
      try? FileManager.default.removeItem(at: monoURL)
      try? FileManager.default.removeItem(at: surroundURL)
    }
    try AudioToolboxTestFixtures.writeFLAC(to: monoURL, channels: 1)
    try makeWaveFile(at: surroundURL, channels: 6)

    let mono = try await MediaLibrary.metadata(for: monoURL)
    let surround = try await MediaLibrary.metadata(for: surroundURL)
    #expect(mono.channels == 1)
    #expect(surround.channels == 6)
  }

  @Test func scansCueSheetWithFLACAudio() async throws {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("simple-music-player-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let flacURL = dir.appendingPathComponent("disc.flac")
    try AudioToolboxTestFixtures.writeFLAC(to: flacURL, channels: 2)
    let cueURL = dir.appendingPathComponent("disc.cue")
    let cueText = """
      PERFORMER "Artist"
      TITLE "Album"
      FILE "disc.flac" WAVE
        TRACK 01 AUDIO
          TITLE "Track One"
          INDEX 01 00:00:00
        TRACK 02 AUDIO
          TITLE "Track Two"
          INDEX 01 00:00:03
      """
    try cueText.write(to: cueURL, atomically: true, encoding: .utf8)

    let result = try await MediaLibrary.scan(paths: [dir])
    #expect(result.warnings.isEmpty)
    #expect(result.tracks.count == 2)
    #expect(result.tracks[0].title == "Track One")
    #expect(result.tracks[0].album == "Album")
    #expect(result.tracks[0].artist == "Artist")
    #expect(abs(result.tracks[0].duration - 0.04) < 0.001)
    #expect(abs(result.tracks[1].duration - 0.06) < 0.001)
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

private extension Data {
  mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
    for offset in 0..<MemoryLayout<T>.size {
      append(UInt8(truncatingIfNeeded: value >> (offset * 8)))
    }
  }
}
