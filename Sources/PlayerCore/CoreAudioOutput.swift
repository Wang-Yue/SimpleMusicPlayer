import AudioToolbox
import CoreAudio
import Darwin
import Foundation
import Synchronization

public struct CoreAudioOutputInfo: Sendable {
  public let deviceID: UInt32
  public let deviceName: String
  public let sampleRate: Double
  public let channels: Int
  public let bufferFrames: Int
}

public struct CoreAudioOutputDevice: Identifiable, Hashable, Sendable {
  public let id: UInt32
  public let name: String
  public let isDefault: Bool
}

public enum CoreAudioOutputError: Error, LocalizedError {
  case noDefaultOutput
  case noOutputDevice
  case invalidSampleRate(Double)
  case propertyReadFailed(String, OSStatus)
  case outputUnitFailed(String, OSStatus)
  case outputDeviceUnavailable(UInt32)
  case unsupportedSampleRate(UInt32, Double)
  case sampleRateChangeTimedOut(UInt32, Double)
  case deviceAlreadyHogged(UInt32, Int32)
  case deviceHogFailed(String, OSStatus)
  case deviceHogTimedOut(UInt32, String)
  case outputStopAndHogReleaseFailed(String, String)
  case setupAndHogReleaseFailed(String, String)
  case invalidChannelLayout(Int)

  public var errorDescription: String? {
    switch self {
    case .noDefaultOutput:
      "No default Core Audio output device is available."
    case .noOutputDevice:
      "The selected Core Audio device has no output channels."
    case .invalidSampleRate(let sampleRate):
      "The selected Core Audio device has an invalid sample rate: \(sampleRate)."
    case .propertyReadFailed(let property, let status):
      "Could not read Core Audio property \(property) (status \(status))."
    case .outputUnitFailed(let operation, let status):
      "Core Audio \(operation) failed (status \(status))."
    case .outputDeviceUnavailable(let id):
      "Core Audio output device \(id) is no longer available."
    case .unsupportedSampleRate(let id, let sampleRate):
      "Core Audio output device \(id) does not support \(sampleRate) Hz."
    case .sampleRateChangeTimedOut(let id, let sampleRate):
      "Core Audio output device \(id) did not switch to \(sampleRate) Hz."
    case .deviceAlreadyHogged(let id, let processID):
      "Core Audio output device \(id) is hogged by process \(processID)."
    case .deviceHogFailed(let operation, let status):
      "Could not \(operation) the Core Audio output device hog (status \(status))."
    case .deviceHogTimedOut(let id, let operation):
      "Timed out while \(operation) the hog for Core Audio output device \(id)."
    case .outputStopAndHogReleaseFailed(let stopError, let hogError):
      "Could not stop Core Audio output (\(stopError)) or release device hog (\(hogError))."
    case .setupAndHogReleaseFailed(let setupError, let hogError):
      "Could not configure Core Audio output (\(setupError)) or release device hog (\(hogError))."
    case .invalidChannelLayout(let channels):
      "Could not describe the \(channels)-channel audio layout to Core Audio."
    }
  }
}

enum CoreAudioProperties {
  static let system = AudioObjectID(kAudioObjectSystemObject)

  static func address(
    _ selector: AudioObjectPropertySelector,
    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
  ) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(
      mSelector: selector,
      mScope: scope,
      mElement: kAudioObjectPropertyElementMain
    )
  }

  static func read<T: BitwiseCopyable>(
    _ object: AudioObjectID,
    _ property: AudioObjectPropertyAddress,
    initial: T
  ) throws -> T {
    var property = property
    var value = initial
    var size = UInt32(MemoryLayout<T>.size)
    let status = unsafe AudioObjectGetPropertyData(object, &property, 0, nil, &size, &value)
    guard status == noErr, size == UInt32(MemoryLayout<T>.size) else {
      throw CoreAudioOutputError.propertyReadFailed(
        String(describing: property.mSelector),
        status
      )
    }
    return value
  }

  static func outputStreams(for device: AudioDeviceID) throws -> [AudioStreamID] {
    var property = address(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
    var size: UInt32 = 0
    var status = unsafe AudioObjectGetPropertyDataSize(device, &property, 0, nil, &size)
    guard status == noErr else {
      throw CoreAudioOutputError.propertyReadFailed("output streams", status)
    }
    let count = Int(size) / MemoryLayout<AudioStreamID>.stride
    guard count > 0 else { return [] }

    var streams = [AudioStreamID](repeating: 0, count: count)
    status = streams.withUnsafeMutableBufferPointer { buffer in
      guard let baseAddress = buffer.baseAddress else { return kAudioHardwareBadPropertySizeError }
      return unsafe AudioObjectGetPropertyData(device, &property, 0, nil, &size, baseAddress)
    }
    guard status == noErr else {
      throw CoreAudioOutputError.propertyReadFailed("output streams", status)
    }
    streams.removeLast(streams.count - Int(size) / MemoryLayout<AudioStreamID>.stride)
    return streams
  }

  static func deviceIDs() throws -> [AudioDeviceID] {
    var property = address(kAudioHardwarePropertyDevices)
    var size: UInt32 = 0
    var status = unsafe AudioObjectGetPropertyDataSize(system, &property, 0, nil, &size)
    guard status == noErr else {
      throw CoreAudioOutputError.propertyReadFailed("device list", status)
    }
    let count = Int(size) / MemoryLayout<AudioDeviceID>.stride
    guard count > 0 else { return [] }

    var devices = [AudioDeviceID](repeating: kAudioObjectUnknown, count: count)
    status = devices.withUnsafeMutableBufferPointer { buffer in
      guard let baseAddress = buffer.baseAddress else { return kAudioHardwareBadPropertySizeError }
      return unsafe AudioObjectGetPropertyData(
        system, &property, 0, nil, &size, baseAddress
      )
    }
    guard status == noErr else {
      throw CoreAudioOutputError.propertyReadFailed("device list", status)
    }
    devices.removeLast(devices.count - Int(size) / MemoryLayout<AudioDeviceID>.stride)
    return devices
  }

  static func defaultOutputDevice() throws -> AudioDeviceID {
    let device: AudioDeviceID
    do {
      device = try read(
        system,
        address(kAudioHardwarePropertyDefaultOutputDevice),
        initial: AudioDeviceID(0)
      )
    } catch {
      throw CoreAudioOutputError.noDefaultOutput
    }
    guard device != kAudioObjectUnknown else {
      throw CoreAudioOutputError.noDefaultOutput
    }
    return device
  }

  static func availableOutputDevices() throws -> [CoreAudioOutputDevice] {
    let defaultDevice = try defaultOutputDevice()
    var devices: [CoreAudioOutputDevice] = []
    for device in try deviceIDs() {
      do {
        guard let info = try outputInfo(for: device) else { continue }
        devices.append(
          CoreAudioOutputDevice(
            id: info.deviceID,
            name: info.deviceName,
            isDefault: device == defaultDevice
          ))
      }
    }
    return devices
  }

  static func outputInfo(for requestedDevice: AudioDeviceID?) throws
    -> (device: AudioDeviceID, info: CoreAudioOutputInfo)
  {
    let device = try requestedDevice ?? defaultOutputDevice()
    guard let info = try outputInfo(for: device) else {
      throw CoreAudioOutputError.noOutputDevice
    }
    return (device, info)
  }

  static func preferredOutputChannelLabels(for device: AudioDeviceID) throws -> [UInt32]? {
    var property = address(
      kAudioDevicePropertyPreferredChannelLayout,
      scope: kAudioObjectPropertyScopeOutput
    )
    var size: UInt32 = 0
    let sizeStatus = unsafe AudioObjectGetPropertyDataSize(device, &property, 0, nil, &size)
    if sizeStatus == kAudioHardwareUnknownPropertyError || size == 0 { return nil }
    guard sizeStatus == noErr else {
      throw CoreAudioOutputError.propertyReadFailed("preferred output channel layout", sizeStatus)
    }

    var bytes = [UInt8](repeating: 0, count: Int(size))
    let readStatus = bytes.withUnsafeMutableBytes { buffer in
      guard let baseAddress = buffer.baseAddress else { return kAudioHardwareBadPropertySizeError }
      return unsafe AudioObjectGetPropertyData(
        device, &property, 0, nil, &size, baseAddress
      )
    }
    guard readStatus == noErr else {
      throw CoreAudioOutputError.propertyReadFailed("preferred output channel layout", readStatus)
    }
    return try unsafe channelLabels(fromLayoutData: bytes)
  }

  @unsafe static func channelLabels(fromLayoutData bytes: [UInt8]) throws -> [UInt32]? {
    let headerSize = MemoryLayout<AudioChannelLayout>.size
      - MemoryLayout<AudioChannelDescription>.stride
    guard bytes.count >= headerSize else { return nil }
    let layoutTag = bytes.withUnsafeBytes { raw in
      unsafe raw.loadUnaligned(fromByteOffset: 0, as: AudioChannelLayoutTag.self)
    }
    let bitmap = bytes.withUnsafeBytes { raw in
      unsafe raw.loadUnaligned(
        fromByteOffset: MemoryLayout<AudioChannelLayoutTag>.size,
        as: UInt32.self
      )
    }
    let descriptionCount = bytes.withUnsafeBytes { raw in
      unsafe raw.loadUnaligned(
        fromByteOffset: MemoryLayout<AudioChannelLayoutTag>.size + MemoryLayout<AudioChannelBitmap>.size,
        as: UInt32.self
      )
    }

    if layoutTag == kAudioChannelLayoutTag_UseChannelDescriptions {
      guard descriptionCount <= 256 else { return nil }
      let requiredSize = headerSize
        + Int(truncatingIfNeeded: descriptionCount) * MemoryLayout<AudioChannelDescription>.stride
      guard requiredSize <= bytes.count else { return nil }
      return bytes.withUnsafeBytes { raw in
        (0..<Int(truncatingIfNeeded: descriptionCount)).map { index in
          let description = unsafe raw.loadUnaligned(
            fromByteOffset: headerSize + index * MemoryLayout<AudioChannelDescription>.stride,
            as: AudioChannelDescription.self
          )
          return description.mChannelLabel
        }
      }
    }

    let propertyID: AudioFormatPropertyID
    let specifierSize: UInt32
    var specifier: UInt32
    if layoutTag == kAudioChannelLayoutTag_UseChannelBitmap {
      propertyID = kAudioFormatProperty_ChannelLayoutForBitmap
      specifier = bitmap
      specifierSize = UInt32(MemoryLayout<UInt32>.size)
    } else {
      propertyID = kAudioFormatProperty_ChannelLayoutForTag
      specifier = UInt32(layoutTag)
      specifierSize = UInt32(MemoryLayout<AudioChannelLayoutTag>.size)
    }

    var expandedSize: UInt32 = 0
    let infoStatus = withUnsafePointer(to: &specifier) { pointer in
      unsafe AudioFormatGetPropertyInfo(propertyID, specifierSize, pointer, &expandedSize)
    }
    guard infoStatus == noErr, expandedSize >= UInt32(headerSize) else { return nil }

    var expanded = [UInt8](repeating: 0, count: Int(expandedSize))
    let expandedStatus = expanded.withUnsafeMutableBytes { destination in
      guard let baseAddress = destination.baseAddress else { return kAudioFormatBadPropertySizeError }
      return withUnsafePointer(to: &specifier) { pointer in
        unsafe AudioFormatGetProperty(
          propertyID,
          specifierSize,
          pointer,
          &expandedSize,
          baseAddress
        )
      }
    }
    guard expandedStatus == noErr else { return nil }
    let expandedTag = expanded.withUnsafeBytes { raw in
      unsafe raw.loadUnaligned(fromByteOffset: 0, as: AudioChannelLayoutTag.self)
    }
    guard expandedTag == kAudioChannelLayoutTag_UseChannelDescriptions else {
      let channelCount = Int(expandedTag & 0xFFFF)
      guard channelCount > 0, channelCount <= 256 else { return nil }
      return AudioChannelLabel.standardLayout(channelCount: channelCount)
    }
    return try unsafe channelLabels(fromLayoutData: expanded)
  }

  static func supportsSampleRate(_ sampleRate: Double, on device: AudioDeviceID) throws -> Bool {
    var property = address(kAudioDevicePropertyAvailableNominalSampleRates)
    var size: UInt32 = 0
    var status = unsafe AudioObjectGetPropertyDataSize(device, &property, 0, nil, &size)
    guard status == noErr else {
      throw CoreAudioOutputError.propertyReadFailed("available sample rates", status)
    }
    let count = Int(size) / MemoryLayout<AudioValueRange>.stride
    guard count > 0 else { return false }

    var ranges = [AudioValueRange](
      repeating: AudioValueRange(mMinimum: 0, mMaximum: 0),
      count: count
    )
    status = ranges.withUnsafeMutableBufferPointer { buffer in
      guard let baseAddress = buffer.baseAddress else { return kAudioHardwareBadPropertySizeError }
      return unsafe AudioObjectGetPropertyData(
        device, &property, 0, nil, &size, baseAddress
      )
    }
    guard status == noErr else {
      throw CoreAudioOutputError.propertyReadFailed("available sample rates", status)
    }
    return ranges.contains {
      sampleRate >= $0.mMinimum && sampleRate <= $0.mMaximum
    }
  }

  static func setSampleRate(_ sampleRate: Double, on device: AudioDeviceID) throws {
    var property = address(kAudioDevicePropertyNominalSampleRate)
    var sampleRate = sampleRate
    let status = unsafe AudioObjectSetPropertyData(
      device,
      &property,
      0,
      nil,
      UInt32(MemoryLayout<Float64>.size),
      &sampleRate
    )
    guard status == noErr else {
      throw CoreAudioOutputError.propertyReadFailed("setting nominal sample rate", status)
    }
  }

  static func setSampleRateIfNeeded(_ sampleRate: Double, on device: AudioDeviceID) throws {
    let currentSampleRate = try read(
      device,
      address(kAudioDevicePropertyNominalSampleRate),
      initial: Float64(0)
    )
    guard abs(currentSampleRate - sampleRate) > 0.01 else { return }
    guard try supportsSampleRate(sampleRate, on: device) else {
      throw CoreAudioOutputError.unsupportedSampleRate(device, sampleRate)
    }

    try setSampleRate(sampleRate, on: device)
    for _ in 0..<200 {
      let actual = try read(
        device,
        address(kAudioDevicePropertyNominalSampleRate),
        initial: Float64(0)
      )
      if abs(actual - sampleRate) < 0.01 { return }
      Thread.sleep(forTimeInterval: 0.01)
    }
    throw CoreAudioOutputError.sampleRateChangeTimedOut(device, sampleRate)
  }

  static func hogOwner(for device: AudioDeviceID) throws -> pid_t {
    try read(
      device,
      address(kAudioDevicePropertyHogMode),
      initial: pid_t(-1)
    )
  }

  static func setHogOwner(_ processID: pid_t, on device: AudioDeviceID) throws {
    var property = address(kAudioDevicePropertyHogMode)
    var processID = processID
    let status = unsafe AudioObjectSetPropertyData(
      device,
      &property,
      0,
      nil,
      UInt32(MemoryLayout<pid_t>.size),
      &processID
    )
    guard status == noErr else {
      throw CoreAudioOutputError.deviceHogFailed(
        processID == -1 ? "release" : "acquire",
        status
      )
    }
  }

  private static func outputInfo(for device: AudioDeviceID) throws
    -> CoreAudioOutputInfo?
  {
    let streams = try outputStreams(for: device)
    guard !streams.isEmpty else { return nil }
    let sampleRate = try read(
      device,
      address(kAudioDevicePropertyNominalSampleRate),
      initial: Float64(0)
    )
    let bufferFrames = try read(
      device,
      address(kAudioDevicePropertyBufferFrameSize, scope: kAudioObjectPropertyScopeOutput),
      initial: UInt32(512)
    )
    var channels = 0
    for stream in streams {
      let format: AudioStreamBasicDescription = try read(
        stream,
        address(kAudioStreamPropertyVirtualFormat),
        initial: AudioStreamBasicDescription()
      )
      channels += Int(format.mChannelsPerFrame)
    }
    guard channels > 0 else { return nil }
    guard sampleRate.isFinite, sampleRate > 0 else {
      throw CoreAudioOutputError.invalidSampleRate(sampleRate)
    }

    var nameAddress = address(kAudioObjectPropertyName)
    var name: CFString? = nil
    var nameSize = UInt32(MemoryLayout<CFString?>.size)
    let nameStatus = withUnsafeMutablePointer(to: &name) { pointer in
      unsafe AudioObjectGetPropertyData(device, &nameAddress, 0, nil, &nameSize, pointer)
    }
    let deviceName = nameStatus == noErr ? (name as String? ?? "Core Audio output") : "Core Audio output"
    return CoreAudioOutputInfo(
      deviceID: device,
      deviceName: deviceName,
      sampleRate: sampleRate,
      channels: channels,
      bufferFrames: Int(bufferFrames)
    )
  }
}

enum AudioChannelMapping {
  static func sourceIndices(
    sourceLabels: [UInt32],
    destinationLabels: [UInt32]
  ) -> [Int32]? {
    var indices: [Int32] = []
    indices.reserveCapacity(destinationLabels.count)
    var usedSources = Set<Int>()
    for label in destinationLabels {
      guard let index = sourceLabels.indices.first(where: {
        !usedSources.contains($0) && sourceLabels[$0] == label
      }) else {
        return nil
      }
      usedSources.insert(index)
      indices.append(Int32(index))
    }
    return indices
  }
}

private final class CoreAudioDeviceHog {
  private let device: AudioDeviceID
  private let processID = getpid()
  private var isHeld = true

  init(device: AudioDeviceID) throws {
    self.device = device
    let owner = try CoreAudioProperties.hogOwner(for: device)
    guard owner == -1 || owner == processID else {
      throw CoreAudioOutputError.deviceAlreadyHogged(device, owner)
    }

    if owner != processID {
      try CoreAudioProperties.setHogOwner(processID, on: device)
    }
    do {
      for _ in 0..<200 {
        let currentOwner = try CoreAudioProperties.hogOwner(for: device)
        if currentOwner == processID { return }
        guard currentOwner == -1 else {
          throw CoreAudioOutputError.deviceAlreadyHogged(device, currentOwner)
        }
        Thread.sleep(forTimeInterval: 0.01)
      }
      throw CoreAudioOutputError.deviceHogTimedOut(device, "acquiring")
    } catch {
      if owner == -1 {
        let acquisitionError = error.localizedDescription
        do {
          try release()
        } catch {
          throw CoreAudioOutputError.setupAndHogReleaseFailed(
            acquisitionError,
            error.localizedDescription
          )
        }
      }
      throw error
    }
  }

  func release() throws {
    guard isHeld else { return }
    let owner = try CoreAudioProperties.hogOwner(for: device)
    guard owner == processID else {
      isHeld = false
      return
    }

    try CoreAudioProperties.setHogOwner(-1, on: device)
    for _ in 0..<200 {
      let currentOwner = try CoreAudioProperties.hogOwner(for: device)
      if currentOwner != processID {
        isHeld = false
        return
      }
      Thread.sleep(forTimeInterval: 0.01)
    }
    throw CoreAudioOutputError.deviceHogTimedOut(device, "releasing")
  }

  deinit {
    try? release()
  }
}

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
    let playbackInfo = CoreAudioOutputInfo(
      deviceID: deviceInfo.deviceID,
      deviceName: deviceInfo.deviceName,
      sampleRate: sampleRate,
      channels: deviceInfo.channels,
      bufferFrames: deviceInfo.bufferFrames
    )
    let state = PlaybackRenderState(ring: ring)
    let unit: CoreAudioOutputUnit
    do {
      try CoreAudioProperties.setSampleRateIfNeeded(sampleRate, on: device)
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
