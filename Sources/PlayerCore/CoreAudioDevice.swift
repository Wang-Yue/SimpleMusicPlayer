import CoreAudio
import Darwin
import Foundation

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
  case outputDeviceUnavailable(UInt32)
  case sampleRateChangeTimedOut(UInt32, Double)
  case deviceAlreadyHogged(UInt32, Int32)
  case deviceHogFailed(String, OSStatus)
  case deviceHogTimedOut(UInt32, String)
  case setupAndHogReleaseFailed(String, String)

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
    case .outputDeviceUnavailable(let id):
      "Core Audio output device \(id) is no longer available."
    case .sampleRateChangeTimedOut(let id, let sampleRate):
      "Core Audio output device \(id) did not switch to \(sampleRate) Hz."
    case .deviceAlreadyHogged(let id, let processID):
      "Core Audio output device \(id) is hogged by process \(processID)."
    case .deviceHogFailed(let operation, let status):
      "Could not \(operation) the Core Audio output device hog (status \(status))."
    case .deviceHogTimedOut(let id, let operation):
      "Timed out while \(operation) the hog for Core Audio output device \(id)."
    case .setupAndHogReleaseFailed(let setupError, let hogError):
      "Could not configure Core Audio output (\(setupError)) or release device hog (\(hogError))."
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

  static func readArray<T: BitwiseCopyable>(
    _ object: AudioObjectID,
    _ property: AudioObjectPropertyAddress,
    initial: T,
    label: String
  ) throws -> [T] {
    var property = property
    var size: UInt32 = 0
    var status = unsafe AudioObjectGetPropertyDataSize(object, &property, 0, nil, &size)
    guard status == noErr else {
      throw CoreAudioOutputError.propertyReadFailed(label, status)
    }
    let count = Int(size) / MemoryLayout<T>.stride
    guard count > 0 else { return [] }

    var items = [T](repeating: initial, count: count)
    status = items.withUnsafeMutableBufferPointer { buffer in
      guard let baseAddress = buffer.baseAddress else { return kAudioHardwareBadPropertySizeError }
      return unsafe AudioObjectGetPropertyData(object, &property, 0, nil, &size, baseAddress)
    }
    guard status == noErr else {
      throw CoreAudioOutputError.propertyReadFailed(label, status)
    }
    let actualCount = Int(size) / MemoryLayout<T>.stride
    if actualCount < items.count {
      items.removeLast(items.count - actualCount)
    }
    return items
  }

  static func outputStreams(for device: AudioDeviceID) throws -> [AudioStreamID] {
    try readArray(
      device,
      address(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput),
      initial: AudioStreamID(0),
      label: "output streams"
    )
  }

  static func deviceIDs() throws -> [AudioDeviceID] {
    try readArray(
      system,
      address(kAudioHardwarePropertyDevices),
      initial: AudioDeviceID(kAudioObjectUnknown),
      label: "device list"
    )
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
      guard let info = try outputInfo(for: device) else { continue }
      devices.append(
        CoreAudioOutputDevice(
          id: info.deviceID,
          name: info.deviceName,
          isDefault: device == defaultDevice
        ))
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

  static func supportsSampleRate(_ sampleRate: Double, on device: AudioDeviceID) throws -> Bool {
    let ranges = try readArray(
      device,
      address(kAudioDevicePropertyAvailableNominalSampleRates),
      initial: AudioValueRange(mMinimum: 0, mMaximum: 0),
      label: "available sample rates"
    )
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

  /// Switches the device to `desiredSampleRate` when supported; otherwise returns the device's
  /// active sample rate so the decoder can resample.
  static func resolveSampleRate(_ desiredSampleRate: Double, on device: AudioDeviceID) throws -> Double {
    let currentSampleRate = try read(
      device,
      address(kAudioDevicePropertyNominalSampleRate),
      initial: Float64(0)
    )
    guard currentSampleRate.isFinite, currentSampleRate > 0 else {
      throw CoreAudioOutputError.invalidSampleRate(currentSampleRate)
    }
    guard abs(currentSampleRate - desiredSampleRate) > 0.01 else {
      return currentSampleRate
    }
    guard try supportsSampleRate(desiredSampleRate, on: device) else {
      return currentSampleRate
    }

    try setSampleRate(desiredSampleRate, on: device)
    for _ in 0..<200 {
      let actual = try read(
        device,
        address(kAudioDevicePropertyNominalSampleRate),
        initial: Float64(0)
      )
      if abs(actual - desiredSampleRate) < 0.01 { return desiredSampleRate }
      Thread.sleep(forTimeInterval: 0.01)
    }
    throw CoreAudioOutputError.sampleRateChangeTimedOut(device, desiredSampleRate)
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

  private static func outputInfo(for device: AudioDeviceID) throws -> CoreAudioOutputInfo? {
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

final class CoreAudioDeviceHog {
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
