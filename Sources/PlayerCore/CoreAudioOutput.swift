import AudioToolbox
import CoreAudio
import Foundation
import Synchronization

@safe
private struct OutputBuffers: ~Copyable {
  private let list: UnsafeMutableAudioBufferListPointer
  let frames: Int

  fileprivate init(_ list: UnsafeMutablePointer<AudioBufferList>, frames: Int) {
    let list = unsafe UnsafeMutableAudioBufferListPointer(list)
    self.list = list
    self.frames = frames
    for index in list.indices {
      let channels = Int(unsafe list[index].mNumberChannels)
      unsafe list[index].mDataByteSize =
        UInt32(frames * channels * MemoryLayout<Double>.size)
    }
  }

  func forEach(
    _ body: (_ samples: inout MutableSpan<Double>, _ channels: Int, _ firstChannel: Int) -> Void
  ) {
    var firstChannel = 0
    for unsafe buffer in list {
      let channels = Int(unsafe buffer.mNumberChannels)
      if let data = unsafe buffer.mData, channels > 0 {
        let count = Int(unsafe buffer.mDataByteSize) / MemoryLayout<Double>.size
        let pointer = unsafe UnsafeMutableBufferPointer(
          start: data.assumingMemoryBound(to: Double.self),
          count: count
        )
        var samples = unsafe pointer.mutableSpan
        body(&samples, channels, firstChannel)
      }
      firstChannel += channels
    }
  }

  func silence() {
    forEach { samples, _, _ in samples.update(repeating: 0) }
  }
}

private final class PlaybackRenderState: Sendable {
  let ring: AudioSampleRing
  let active = Atomic<Bool>(false)

  init(ring: AudioSampleRing) {
    self.ring = ring
  }

  func render(_ output: borrowing OutputBuffers) {
    guard active.load(ordering: .relaxed) else {
      output.silence()
      return
    }
    let frames = output.frames
    let available = min(frames, ring.framesAvailable)
    let readStart = ring.readIndexSnapshot
    output.forEach { samples, channels, firstChannel in
      ring.renderFrames(
        frames,
        availableFrames: available,
        startingAt: readStart,
        outputChannels: channels,
        firstOutputChannel: firstChannel,
        into: &samples
      )
    }
    ring.consume(available)
  }
}

@safe
private final class CoreAudioOutputUnit {
  private let audioUnit: AudioUnit
  private var running = false
  private var initialized = false

  init(
    device: AudioDeviceID,
    info: CoreAudioOutputInfo,
    channels: Int,
    channelLabels: [UInt32],
    outputChannelLabels: [UInt32]?,
    state: PlaybackRenderState
  ) throws {
    var description = AudioComponentDescription(
      componentType: kAudioUnitType_Output,
      componentSubType: kAudioUnitSubType_HALOutput,
      componentManufacturer: kAudioUnitManufacturer_Apple,
      componentFlags: 0,
      componentFlagsMask: 0
    )
    guard let component = unsafe AudioComponentFindNext(nil, &description) else {
      throw CoreAudioOutputError.outputUnitFailed("HAL output discovery", kAudio_ParamError)
    }

    var createdUnit: AudioUnit?
    let creationStatus = unsafe AudioComponentInstanceNew(component, &createdUnit)
    guard creationStatus == noErr, let unit = unsafe createdUnit else {
      throw CoreAudioOutputError.outputUnitFailed("HAL output creation", creationStatus)
    }

    var keepUnit = false
    defer {
      if !keepUnit {
        _ = unsafe AudioComponentInstanceDispose(unit)
      }
    }

    var disabled: UInt32 = 0
    try unsafe Self.set(
      unit,
      property: kAudioOutputUnitProperty_EnableIO,
      scope: kAudioUnitScope_Input,
      element: 1,
      value: &disabled,
      operation: "disabling input"
    )
    var enabled: UInt32 = 1
    try unsafe Self.set(
      unit,
      property: kAudioOutputUnitProperty_EnableIO,
      scope: kAudioUnitScope_Output,
      element: 0,
      value: &enabled,
      operation: "enabling output"
    )

    var selectedDevice = device
    try unsafe Self.set(
      unit,
      property: kAudioOutputUnitProperty_CurrentDevice,
      scope: kAudioUnitScope_Global,
      element: 0,
      value: &selectedDevice,
      operation: "selecting output device"
    )

    var format = AudioStreamBasicDescription()
    format.mSampleRate = info.sampleRate
    format.mFormatID = kAudioFormatLinearPCM
    format.mFormatFlags = kAudioFormatFlagsNativeFloatPacked
    format.mBytesPerPacket = UInt32(channels * MemoryLayout<Double>.size)
    format.mFramesPerPacket = 1
    format.mBytesPerFrame = UInt32(channels * MemoryLayout<Double>.size)
    format.mChannelsPerFrame = UInt32(channels)
    format.mBitsPerChannel = 8 * UInt32(MemoryLayout<Double>.size)
    try unsafe Self.set(
      unit,
      property: kAudioUnitProperty_StreamFormat,
      scope: kAudioUnitScope_Input,
      element: 0,
      value: &format,
      operation: "configuring output format"
    )
    try unsafe Self.setChannelLayout(unit, labels: channelLabels)
    if let outputChannelLabels,
      outputChannelLabels.count == channelLabels.count,
      let channelMap = AudioChannelMapping.sourceIndices(
        sourceLabels: channelLabels,
        destinationLabels: outputChannelLabels
      )
    {
      try unsafe Self.setChannelMap(unit, channelMap: channelMap)
    }

    var callback = unsafe AURenderCallbackStruct(
      inputProc: { refCon, _, _, _, frameCount, outputList in
        guard let outputList = unsafe outputList else { return noErr }
        let renderState = unsafe Unmanaged<PlaybackRenderState>
          .fromOpaque(refCon)
          .takeUnretainedValue()
        unsafe renderState.render(OutputBuffers(outputList, frames: Int(frameCount)))
        return noErr
      },
      inputProcRefCon: unsafe Unmanaged.passUnretained(state).toOpaque()
    )
    try unsafe Self.set(
      unit,
      property: kAudioUnitProperty_SetRenderCallback,
      scope: kAudioUnitScope_Input,
      element: 0,
      value: &callback,
      operation: "installing render callback"
    )

    let initializeStatus = unsafe AudioUnitInitialize(unit)
    guard initializeStatus == noErr else {
      throw CoreAudioOutputError.outputUnitFailed("initialization", initializeStatus)
    }
    initialized = true
    unsafe audioUnit = unit
    keepUnit = true
  }

  @unsafe private static func setChannelLayout(_ unit: AudioUnit, labels: [UInt32]) throws {
    guard !labels.isEmpty, labels.count <= 256 else {
      throw CoreAudioOutputError.invalidChannelLayout(labels.count)
    }
    let headerSize = MemoryLayout<AudioChannelLayout>.size
      - MemoryLayout<AudioChannelDescription>.stride
    let descriptionStride = MemoryLayout<AudioChannelDescription>.stride
    let size = headerSize + labels.count * descriptionStride
    let layout = UnsafeMutableRawPointer.allocate(
      byteCount: size,
      alignment: MemoryLayout<AudioChannelLayout>.alignment
    )
    defer { unsafe layout.deallocate() }
    unsafe layout.initializeMemory(as: UInt8.self, repeating: 0, count: size)
    unsafe layout.storeBytes(
      of: kAudioChannelLayoutTag_UseChannelDescriptions,
      toByteOffset: 0,
      as: AudioChannelLayoutTag.self
    )
    unsafe layout.storeBytes(
      of: UInt32(0),
      toByteOffset: MemoryLayout<AudioChannelLayoutTag>.size,
      as: UInt32.self
    )
    unsafe layout.storeBytes(
      of: UInt32(labels.count),
      toByteOffset: MemoryLayout<AudioChannelLayoutTag>.size + MemoryLayout<AudioChannelBitmap>.size,
      as: UInt32.self
    )
    for (index, label) in labels.enumerated() {
      unsafe layout.storeBytes(
        of: label,
        toByteOffset: headerSize + index * descriptionStride,
        as: UInt32.self
      )
    }
    let validationStatus = unsafe AudioFormatGetProperty(
      kAudioFormatProperty_ValidateChannelLayout,
      UInt32(size),
      layout,
      nil,
      nil
    )
    guard validationStatus == noErr else {
      throw CoreAudioOutputError.outputUnitFailed(
        "validating source channel layout",
        validationStatus
      )
    }
    let status = unsafe AudioUnitSetProperty(
      unit,
      kAudioUnitProperty_AudioChannelLayout,
      kAudioUnitScope_Input,
      0,
      layout,
      UInt32(size)
    )
    guard status == noErr else {
      throw CoreAudioOutputError.outputUnitFailed("setting source channel layout", status)
    }
  }

  @unsafe private static func setChannelMap(_ unit: AudioUnit, channelMap: [Int32]) throws {
    let status = channelMap.withUnsafeBufferPointer { buffer in
      guard let baseAddress = buffer.baseAddress else { return kAudio_ParamError }
      return unsafe AudioUnitSetProperty(
        unit,
        kAudioOutputUnitProperty_ChannelMap,
        kAudioUnitScope_Output,
        0,
        baseAddress,
        UInt32(buffer.count * MemoryLayout<Int32>.size)
      )
    }
    guard status == noErr else {
      throw CoreAudioOutputError.outputUnitFailed("setting output channel map", status)
    }
  }

  deinit {
    if running {
      _ = unsafe AudioOutputUnitStop(audioUnit)
    }
    if initialized {
      _ = unsafe AudioUnitUninitialize(audioUnit)
    }
    _ = unsafe AudioComponentInstanceDispose(audioUnit)
  }

  func start() throws {
    guard !running else { return }
    if !initialized {
      try initialize()
    }

    var status = unsafe AudioOutputUnitStart(audioUnit)
    if status == kAudioUnitErr_Uninitialized {
      if initialized {
        let uninitializeStatus = unsafe AudioUnitUninitialize(audioUnit)
        guard uninitializeStatus == noErr || uninitializeStatus == kAudioUnitErr_Uninitialized else {
          throw CoreAudioOutputError.outputUnitFailed(
            "resetting after an uninitialized start",
            uninitializeStatus
          )
        }
        initialized = false
      }
      try initialize()
      status = unsafe AudioOutputUnitStart(audioUnit)
    }
    guard status == noErr else {
      throw CoreAudioOutputError.outputUnitFailed("start", status)
    }
    running = true
  }

  func stop() throws {
    if running {
      let status = unsafe AudioOutputUnitStop(audioUnit)
      guard status == noErr || status == kAudioUnitErr_Uninitialized else {
        throw CoreAudioOutputError.outputUnitFailed("stop", status)
      }
      running = false
    }
    if initialized {
      let status = unsafe AudioUnitUninitialize(audioUnit)
      guard status == noErr || status == kAudioUnitErr_Uninitialized else {
        throw CoreAudioOutputError.outputUnitFailed("uninitialization", status)
      }
      initialized = false
    }
  }

  private func initialize() throws {
    let status = unsafe AudioUnitInitialize(audioUnit)
    guard status == noErr else {
      throw CoreAudioOutputError.outputUnitFailed("initialization", status)
    }
    initialized = true
  }

  @unsafe private static func set<T: BitwiseCopyable>(
    _ unit: AudioUnit,
    property: AudioUnitPropertyID,
    scope: AudioUnitScope,
    element: AudioUnitElement,
    value: inout T,
    operation: String
  ) throws {
    let status = unsafe AudioUnitSetProperty(
      unit,
      property,
      scope,
      element,
      &value,
      UInt32(MemoryLayout<T>.size)
    )
    guard status == noErr else {
      throw CoreAudioOutputError.outputUnitFailed(operation, status)
    }
  }
}

final class CoreAudioOutputPlugin {
  let info: CoreAudioOutputInfo
  private let renderState: PlaybackRenderState
  private let outputUnit: CoreAudioOutputUnit
  private let deviceHog: CoreAudioDeviceHog?

  init(
    ring: AudioSampleRing,
    deviceID: UInt32? = nil,
    sampleRate: Double,
    channels: Int,
    channelLabels: [UInt32],
    hogDevice: Bool = false
  ) throws {
    let (device, deviceInfo) = try CoreAudioProperties.outputInfo(for: deviceID)
    guard channels == ring.channels, channelLabels.count == channels else {
      throw CoreAudioOutputError.invalidChannelLayout(channels)
    }
    let deviceChannelLabels = try CoreAudioProperties.preferredOutputChannelLabels(for: device)
    let outputChannelLabels = deviceChannelLabels?.count == deviceInfo.channels
      ? deviceChannelLabels
      : nil
    let hog = try hogDevice ? CoreAudioDeviceHog(device: device) : nil
    let state = PlaybackRenderState(ring: ring)
    let activeSampleRate: Double
    let unit: CoreAudioOutputUnit
    let playbackInfo: CoreAudioOutputInfo
    do {
      activeSampleRate = try CoreAudioProperties.resolveSampleRate(sampleRate, on: device)
      playbackInfo = CoreAudioOutputInfo(
        deviceID: deviceInfo.deviceID,
        deviceName: deviceInfo.deviceName,
        sampleRate: activeSampleRate,
        channels: deviceInfo.channels,
        bufferFrames: deviceInfo.bufferFrames
      )
      unit = try CoreAudioOutputUnit(
        device: device,
        info: playbackInfo,
        channels: channels,
        channelLabels: channelLabels,
        outputChannelLabels: outputChannelLabels,
        state: state
      )
    } catch {
      let setupError = error.localizedDescription
      do {
        try hog?.release()
      } catch {
        throw CoreAudioOutputError.setupAndHogReleaseFailed(
          setupError,
          error.localizedDescription
        )
      }
      throw error
    }
    info = playbackInfo
    renderState = state
    outputUnit = unit
    deviceHog = hog
  }

  static func availableDevices() throws -> [CoreAudioOutputDevice] {
    try CoreAudioProperties.availableOutputDevices()
  }

  func start() throws {
    renderState.active.store(true, ordering: .releasing)
    do {
      try outputUnit.start()
    } catch {
      renderState.active.store(false, ordering: .releasing)
      throw error
    }
  }

  func pause(_ paused: Bool) {
    renderState.active.store(!paused, ordering: .releasing)
  }

  func stop() throws {
    renderState.active.store(false, ordering: .releasing)
    var stopError: Error?
    do {
      try outputUnit.stop()
    } catch {
      stopError = error
    }
    do {
      try deviceHog?.release()
    } catch {
      if let stopError {
        throw CoreAudioOutputError.outputStopAndHogReleaseFailed(
          stopError.localizedDescription,
          error.localizedDescription
        )
      }
      throw error
    }
    if let stopError { throw stopError }
  }

  deinit {
    try? stop()
  }
}
