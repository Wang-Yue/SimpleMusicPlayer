import Foundation
import AudioToolbox
import CoreFoundation

private enum AudioToolboxFileDecoderError: Error, LocalizedError {
  case operationFailed(String, OSStatus)
  case unsupportedFormat(String)
  case invalidPosition
  case invalidReadRequest

  var errorDescription: String? {
    switch self {
    case .operationFailed(let operation, let status):
      "AudioToolbox \(operation) failed (status \(status))."
    case .unsupportedFormat(let details):
      "The audio file has an unsupported format or channel layout: \(details)"
    case .invalidPosition:
      "The requested AudioToolbox seek position is invalid."
    case .invalidReadRequest:
      "The requested AudioToolbox read buffer is invalid."
    }
  }
}

@safe
private final class AudioToolboxFileDecoder {
  private static let maximumChannels = 256
  let url: URL
  let duration: TimeInterval
  let sampleRate: Double
  let channels: Int
  let channelLabels: [UInt32]
  let title: String?
  let artist: String?
  let album: String?

  private var file: ExtAudioFileRef?

  init(url: URL, outputSampleRate: Double? = nil) throws {
    self.url = url
    var openedFile: ExtAudioFileRef?
    let openStatus = unsafe ExtAudioFileOpenURL(url as CFURL, &openedFile)
    guard openStatus == noErr, let openedFile = unsafe openedFile else {
      throw AudioToolboxFileDecoderError.operationFailed("opening file", openStatus)
    }
    unsafe file = openedFile

    do {
      let format = try unsafe Self.property(
        openedFile,
        kExtAudioFileProperty_FileDataFormat,
        initial: AudioStreamBasicDescription()
      )
      let fileFrames = try unsafe Self.property(
        openedFile,
        kExtAudioFileProperty_FileLengthFrames,
        initial: Int64(0)
      )
      let decodedChannels = Int(format.mChannelsPerFrame)
      let decodedSampleRate = format.mSampleRate
      guard decodedChannels > 0, decodedChannels <= Self.maximumChannels,
        format.mSampleRate.isFinite, format.mSampleRate > 0,
        fileFrames > 0
      else {
        throw AudioToolboxFileDecoderError.unsupportedFormat(
          "channels=\(decodedChannels), sampleRate=\(format.mSampleRate), frames=\(fileFrames)"
        )
      }

      let layoutData = try unsafe Self.fileChannelLayout(openedFile)
      let layoutLabels: [UInt32]?
      if let layoutData {
        layoutLabels = try unsafe CoreAudioProperties.channelLabels(fromLayoutData: layoutData)
      } else {
        layoutLabels = nil
      }
      let labels = layoutLabels.flatMap { $0.count == decodedChannels ? $0 : nil }
        ?? AudioChannelLabel.standardLayout(channelCount: decodedChannels)
      guard labels.count == decodedChannels,
        labels.allSatisfy({ $0 != AudioChannelLabel.unknown.rawValue })
      else {
        throw AudioToolboxFileDecoderError.unsupportedFormat(
          "channel labels \(labels) do not match \(decodedChannels) channels"
        )
      }

      let targetSampleRate = outputSampleRate ?? decodedSampleRate
      guard targetSampleRate.isFinite, targetSampleRate > 0 else {
        throw AudioToolboxFileDecoderError.unsupportedFormat(
          "invalid output sampleRate=\(targetSampleRate)"
        )
      }

      var clientFormat = AudioStreamBasicDescription()
      clientFormat.mSampleRate = targetSampleRate
      clientFormat.mFormatID = kAudioFormatLinearPCM
      clientFormat.mFormatFlags = kAudioFormatFlagsNativeFloatPacked
      clientFormat.mBytesPerPacket = UInt32(decodedChannels * MemoryLayout<Double>.size)
      clientFormat.mFramesPerPacket = 1
      clientFormat.mBytesPerFrame = UInt32(decodedChannels * MemoryLayout<Double>.size)
      clientFormat.mChannelsPerFrame = UInt32(decodedChannels)
      clientFormat.mBitsPerChannel = UInt32(8 * MemoryLayout<Double>.size)
      try unsafe Self.setProperty(
        openedFile,
        kExtAudioFileProperty_ClientDataFormat,
        value: &clientFormat
      )

      if let layoutData {
        try unsafe Self.setChannelLayout(layoutData, on: openedFile)
      }

      duration = Double(fileFrames) / format.mSampleRate
      sampleRate = decodedSampleRate
      channels = decodedChannels
      channelLabels = labels
      let tags = unsafe Self.metadata(for: openedFile)
      title = tags.title
      artist = tags.artist
      album = tags.album
    } catch {
      unsafe ExtAudioFileDispose(openedFile)
      unsafe file = nil
      throw error
    }
  }

  deinit {
    if let file = unsafe file {
      unsafe ExtAudioFileDispose(file)
    }
  }

  func seek(to seconds: TimeInterval) throws {
    guard seconds.isFinite, seconds >= 0, seconds <= duration,
      let file = unsafe file
    else {
      throw AudioToolboxFileDecoderError.invalidPosition
    }
    let frameOffset = Int64((seconds * sampleRate).rounded())
    let status = unsafe ExtAudioFileSeek(file, frameOffset)
    guard status == noErr else {
      throw AudioToolboxFileDecoderError.operationFailed("seeking", status)
    }
  }

  func read(into samples: inout [Double], maxFrames: Int) throws -> Int {
    guard maxFrames > 0, channels > 0,
      maxFrames <= Int.max / channels,
      maxFrames <= Int(UInt32.max),
      maxFrames * channels <= Int(UInt32.max) / MemoryLayout<Double>.size,
      samples.count >= maxFrames * channels,
      let file = unsafe file
    else {
      throw AudioToolboxFileDecoderError.invalidReadRequest
    }

    var framesRead = UInt32(maxFrames)
    let status = samples.withUnsafeMutableBufferPointer { output in
      guard let baseAddress = output.baseAddress else { return kAudio_ParamError }
      var bufferList = unsafe AudioBufferList(
        mNumberBuffers: 1,
        mBuffers: AudioBuffer(
          mNumberChannels: UInt32(channels),
          mDataByteSize: UInt32(maxFrames * channels * MemoryLayout<Double>.size),
          mData: UnsafeMutableRawPointer(baseAddress)
        )
      )
      return unsafe ExtAudioFileRead(file, &framesRead, &bufferList)
    }
    guard status == noErr else {
      throw AudioToolboxFileDecoderError.operationFailed("decoding audio", status)
    }
    return Int(framesRead)
  }

  @unsafe private static func property<T: BitwiseCopyable>(
    _ file: ExtAudioFileRef,
    _ propertyID: ExtAudioFilePropertyID,
    initial: T
  ) throws -> T {
    var value = initial
    var size = UInt32(MemoryLayout<T>.size)
    let status = unsafe ExtAudioFileGetProperty(file, propertyID, &size, &value)
    guard status == noErr, size == UInt32(MemoryLayout<T>.size) else {
      throw AudioToolboxFileDecoderError.operationFailed(
        "reading file property \(propertyID)",
        status
      )
    }
    return value
  }

  @unsafe private static func fileChannelLayout(_ file: ExtAudioFileRef) throws -> [UInt8]? {
    var size: UInt32 = 0
    let infoStatus = unsafe ExtAudioFileGetPropertyInfo(
      file,
      kExtAudioFileProperty_FileChannelLayout,
      &size,
      nil
    )
    guard infoStatus == noErr else { return nil }
    guard size >= UInt32(MemoryLayout<AudioChannelLayout>.size
      - MemoryLayout<AudioChannelDescription>.stride)
    else {
      return nil
    }

    var data = [UInt8](repeating: 0, count: Int(size))
    let readStatus = data.withUnsafeMutableBytes { bytes in
      guard let baseAddress = bytes.baseAddress else { return kAudio_ParamError }
      return unsafe ExtAudioFileGetProperty(
        file,
        kExtAudioFileProperty_FileChannelLayout,
        &size,
        baseAddress
      )
    }
    guard readStatus == noErr else {
      throw AudioToolboxFileDecoderError.operationFailed(
        "reading file channel layout",
        readStatus
      )
    }
    return data
  }

  @unsafe private static func setProperty<T>(
    _ file: ExtAudioFileRef,
    _ propertyID: ExtAudioFilePropertyID,
    value: inout T
  ) throws {
    let status = withUnsafePointer(to: &value) { pointer in
      unsafe ExtAudioFileSetProperty(
        file,
        propertyID,
        UInt32(MemoryLayout<T>.size),
        pointer
      )
    }
    guard status == noErr else {
      throw AudioToolboxFileDecoderError.operationFailed(
        "setting file property \(propertyID)",
        status
      )
    }
  }

  @unsafe private static func setChannelLayout(
    _ data: [UInt8],
    on file: ExtAudioFileRef
  ) throws {
    let status = data.withUnsafeBytes { bytes in
      guard let baseAddress = bytes.baseAddress else { return kAudio_ParamError }
      return unsafe ExtAudioFileSetProperty(
        file,
        kExtAudioFileProperty_ClientChannelLayout,
        UInt32(data.count),
        baseAddress
      )
    }
    guard status == noErr else {
      throw AudioToolboxFileDecoderError.operationFailed(
        "setting client channel layout",
        status
      )
    }
  }

  @unsafe private static func metadata(for file: ExtAudioFileRef)
    -> (title: String?, artist: String?, album: String?)
  {
    var audioFile: AudioFileID?
    var audioFileSize = UInt32(MemoryLayout<UInt>.size)
    let audioFileStatus = unsafe ExtAudioFileGetProperty(
      file,
      kExtAudioFileProperty_AudioFile,
      &audioFileSize,
      &audioFile
    )
    guard audioFileStatus == noErr, let audioFile = unsafe audioFile else {
      return (nil, nil, nil)
    }

    var infoSize: UInt32 = 0
    let infoStatus = unsafe AudioFileGetPropertyInfo(
      audioFile,
      kAudioFilePropertyInfoDictionary,
      &infoSize,
      nil
    )
    guard infoStatus == noErr, infoSize >= UInt32(MemoryLayout<UInt>.size) else {
      return (nil, nil, nil)
    }

    var dictionaryPointer: UnsafeMutableRawPointer?
    let readStatus = withUnsafeMutablePointer(to: &dictionaryPointer) { pointer in
      unsafe AudioFileGetProperty(
        audioFile,
        kAudioFilePropertyInfoDictionary,
        &infoSize,
        UnsafeMutableRawPointer(pointer)
      )
    }
    guard readStatus == noErr, let dictionaryPointer = unsafe dictionaryPointer else {
      return (nil, nil, nil)
    }
    let dictionary = unsafe Unmanaged<CFDictionary>.fromOpaque(dictionaryPointer)
      .takeRetainedValue()
      as NSDictionary
    return (
      dictionary["title"] as? String,
      dictionary["artist"] as? String,
      dictionary["album"] as? String
    )
  }
}

public struct AudioFileMetadata: Sendable {
  public let title: String?
  public let artist: String?
  public let album: String?
  public let duration: TimeInterval
  public let sampleRate: Double
  public let channels: Int
  public let channelLabels: [UInt32]

  public init(
    title: String? = nil,
    artist: String? = nil,
    album: String? = nil,
    duration: TimeInterval,
    sampleRate: Double,
    channels: Int,
    channelLabels: [UInt32]? = nil
  ) {
    self.title = title
    self.artist = artist
    self.album = album
    self.duration = duration
    self.sampleRate = sampleRate
    self.channels = channels
    self.channelLabels = channelLabels ?? AudioChannelLabel.standardLayout(channelCount: channels)
  }
}

public enum AudioToolboxDecoder {
  private static let readFrames = 4096

  public static let supportedExtensions: Set<String> = [
    "3g2", "3gp", "3gp2", "3gpp", "aac", "ac3", "adts", "aif", "aiff",
    "aifc", "amr", "au", "awb", "caf", "caff", "ec3", "eac3", "fla",
    "flac", "latm", "loas", "m1a", "m2a", "m4a", "m4b", "m4p", "m4r",
    "mp1", "mp2", "mp3", "mp4", "mpa", "mpeg", "oga", "ogg", "opus",
    "sd2", "snd", "wav", "wave", "xhe",
  ]

  public static func supports(_ url: URL) -> Bool {
    supportedExtensions.contains(url.pathExtension.lowercased())
  }

  public static func metadata(for url: URL) throws -> AudioFileMetadata {
    let decoder: AudioToolboxFileDecoder
    do {
      decoder = try AudioToolboxFileDecoder(url: url)
    } catch {
      throw AudioDecodingError.openFailed(url, error.localizedDescription)
    }
    guard decoder.duration.isFinite, decoder.duration > 0, decoder.sampleRate > 0,
      decoder.channels > 0, decoder.channels <= 256,
      decoder.channelLabels.count == decoder.channels
    else {
      throw AudioDecodingError.invalidMetadata(url)
    }
    guard decoder.channelLabels.allSatisfy({ $0 != AudioChannelLabel.unknown.rawValue }) else {
      throw AudioDecodingError.invalidMetadata(url)
    }
    return AudioFileMetadata(
      title: decoder.title,
      artist: decoder.artist,
      album: decoder.album,
      duration: decoder.duration,
      sampleRate: decoder.sampleRate,
      channels: decoder.channels,
      channelLabels: decoder.channelLabels
    )
  }

  public static func decode(
    _ track: AudioTrack,
    startingAt offset: TimeInterval,
    outputSampleRate: Double? = nil,
    emit: (Span<Double>, Int) throws -> Void
  ) throws {
    guard offset.isFinite, offset >= 0, offset < track.duration else {
      throw AudioDecodingError.invalidTrackOffset(track.url, offset)
    }

    let targetSampleRate = outputSampleRate ?? track.sampleRate
    guard targetSampleRate.isFinite, targetSampleRate > 0 else {
      throw AudioDecodingError.invalidMetadata(track.url)
    }

    let decoder: AudioToolboxFileDecoder
    do {
      decoder = try AudioToolboxFileDecoder(url: track.url, outputSampleRate: targetSampleRate)
    } catch {
      throw AudioDecodingError.openFailed(track.url, error.localizedDescription)
    }
    guard track.channelLabels.count == track.channels else {
      throw AudioDecodingError.invalidChannelLayout(track.url)
    }
    guard decoder.sampleRate == track.sampleRate,
      decoder.channels == track.channels,
      decoder.channelLabels == track.channelLabels
    else {
      throw AudioDecodingError.sourceFormatChanged(track.url)
    }

    let absoluteStartTime = track.startTime + offset
    if absoluteStartTime > 0 {
      do {
        try decoder.seek(to: absoluteStartTime)
      } catch {
        throw AudioDecodingError.seekFailed(track.url, error.localizedDescription)
      }
    }

    var framesRemaining = Int(((track.duration - offset) * targetSampleRate).rounded())
    var samples = [Double](repeating: 0, count: readFrames * track.channels)
    while framesRemaining > 0 && !Task.isCancelled {
      let request = min(framesRemaining, readFrames)
      let framesRead: Int
      do {
        framesRead = try decoder.read(into: &samples, maxFrames: request)
      } catch {
        throw AudioDecodingError.readFailed(track.url)
      }
      if framesRead == 0 { break }

      try emit(samples.span, framesRead * track.channels)
      framesRemaining -= framesRead
    }
  }
}

public enum AudioDecodingError: Error, LocalizedError {
  case invalidMetadata(URL)
  case invalidTrackOffset(URL, Double)
  case sourceFormatChanged(URL)
  case openFailed(URL, String)
  case seekFailed(URL, String)
  case readFailed(URL)
  case malformedPCM(URL)
  case invalidChannelLayout(URL)

  public var errorDescription: String? {
    switch self {
    case .invalidMetadata(let url):
      "AudioToolbox could not determine the duration of \(url.lastPathComponent)."
    case .invalidTrackOffset(let url, let offset):
      "Invalid seek position \(offset) for \(url.lastPathComponent)."
    case .sourceFormatChanged(let url):
      "The audio format changed while opening \(url.lastPathComponent)."
    case .openFailed(let url, let message):
      "Could not open \(url.lastPathComponent): \(message)"
    case .seekFailed(let url, let message):
      "Could not seek in \(url.lastPathComponent): \(message)"
    case .readFailed(let url):
      "Audio decoding failed for \(url.lastPathComponent)."
    case .malformedPCM(let url):
      "The decoder returned malformed PCM frames for \(url.lastPathComponent)."
    case .invalidChannelLayout(let url):
      "The audio channel layout is invalid for \(url.lastPathComponent)."
    }
  }
}
