import AudioToolbox
import CoreFoundation
import Foundation

enum AudioToolboxTestFixtures {
  enum FixtureError: Error, LocalizedError {
    case invalidChannelCount
    case operationFailed(String, OSStatus)

    var errorDescription: String? {
      switch self {
      case .invalidChannelCount:
        "The FLAC test fixture channel count is invalid."
      case .operationFailed(let operation, let status):
        "AudioToolbox \(operation) failed (status \(status))."
      }
    }
  }

  static func writeFLAC(to url: URL, channels: Int) throws {
    guard (1...8).contains(channels) else {
      throw FixtureError.invalidChannelCount
    }
    try writeFLAC(to: url, channels: UInt32(channels))
  }

  private static func writeFLAC(to url: URL, channels: UInt32) throws {
    let sampleRate = 48_000.0
    let frameCount: UInt32 = 4_800
    var fileFormat = AudioStreamBasicDescription()
    fileFormat.mSampleRate = sampleRate
    fileFormat.mFormatID = kAudioFormatFLAC
    fileFormat.mChannelsPerFrame = channels

    var outputFile: ExtAudioFileRef?
    let createStatus = unsafe ExtAudioFileCreateWithURL(
      url as CFURL,
      kAudioFileFLACType,
      &fileFormat,
      nil,
      0,
      &outputFile
    )
    guard createStatus == noErr, let outputFile = unsafe outputFile else {
      throw FixtureError.operationFailed("creating FLAC fixture", createStatus)
    }
    var needsDispose = true
    defer {
      if needsDispose {
        unsafe ExtAudioFileDispose(outputFile)
      }
    }

    var clientFormat = AudioStreamBasicDescription()
    clientFormat.mSampleRate = sampleRate
    clientFormat.mFormatID = kAudioFormatLinearPCM
    clientFormat.mFormatFlags =
      kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | kAudioFormatFlagsNativeEndian
    clientFormat.mBytesPerPacket = channels * UInt32(MemoryLayout<Int16>.size)
    clientFormat.mFramesPerPacket = 1
    clientFormat.mBytesPerFrame = clientFormat.mBytesPerPacket
    clientFormat.mChannelsPerFrame = channels
    clientFormat.mBitsPerChannel = UInt32(8 * MemoryLayout<Int16>.size)
    let formatStatus = withUnsafePointer(to: &clientFormat) { format in
      unsafe ExtAudioFileSetProperty(
        outputFile,
        kExtAudioFileProperty_ClientDataFormat,
        UInt32(MemoryLayout<AudioStreamBasicDescription>.size),
        format
      )
    }
    guard formatStatus == noErr else {
      throw FixtureError.operationFailed("setting FLAC fixture input format", formatStatus)
    }

    var samples = [Int16](repeating: 0, count: Int(frameCount * channels))
    for frame in 0..<Int(frameCount) {
      let sample = Int16(
        (12_000 * sin(2 * Double.pi * 440 * Double(frame) / sampleRate))
          .rounded(.toNearestOrEven)
      )
      for channel in 0..<Int(channels) {
        samples[frame * Int(channels) + channel] = sample
      }
    }
    let writeStatus = samples.withUnsafeBufferPointer { source in
      guard let baseAddress = source.baseAddress else { return kAudio_ParamError }
      var bufferList = unsafe AudioBufferList(
        mNumberBuffers: 1,
        mBuffers: AudioBuffer(
          mNumberChannels: channels,
          mDataByteSize: UInt32(samples.count * MemoryLayout<Int16>.size),
          mData: UnsafeMutableRawPointer(mutating: baseAddress)
        )
      )
      return unsafe ExtAudioFileWrite(outputFile, frameCount, &bufferList)
    }
    guard writeStatus == noErr else {
      throw FixtureError.operationFailed("writing FLAC fixture samples", writeStatus)
    }

    let disposeStatus = unsafe ExtAudioFileDispose(outputFile)
    needsDispose = false
    guard disposeStatus == noErr else {
      throw FixtureError.operationFailed("finalizing FLAC fixture", disposeStatus)
    }
  }
}
