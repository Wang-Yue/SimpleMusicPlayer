import AVFoundation
import CoreAudio
import Foundation

final class CoreAudioOutputPlugin {
  let info: CoreAudioOutputInfo
  let format: AVAudioFormat
  private let engine = AVAudioEngine()
  private let playerNode = AVAudioPlayerNode()
  private let deviceHog: CoreAudioDeviceHog?
  private var isRunning = false

  init(
    deviceID: UInt32? = nil,
    sampleRate: Double,
    format: AVAudioFormat,
    hogDevice: Bool = false
  ) throws {
    let (device, deviceInfo) = try CoreAudioProperties.outputInfo(for: deviceID)
    let hog = try hogDevice ? CoreAudioDeviceHog(device: device) : nil
    let activeSampleRate: Double
    do {
      activeSampleRate = try CoreAudioProperties.resolveSampleRate(sampleRate, on: device)
      try engine.outputNode.withAUAudioUnit { auAudioUnit in
        try auAudioUnit.setDeviceID(device)
      }
      engine.attach(playerNode)
      try engine.connectNode(playerNode, to: engine.mainMixerNode, format: format)
      engine.prepare()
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

    self.format = format
    self.deviceHog = hog
    self.info = CoreAudioOutputInfo(
      deviceID: deviceInfo.deviceID,
      deviceName: deviceInfo.deviceName,
      sampleRate: activeSampleRate,
      channels: deviceInfo.channels,
      bufferFrames: deviceInfo.bufferFrames
    )
  }

  static func availableDevices() throws -> [CoreAudioOutputDevice] {
    try CoreAudioProperties.availableOutputDevices()
  }

  var playedFrames: Int64 {
    guard let nodeTime = playerNode.lastRenderTime,
      let playerTime = playerNode.playerTime(forNodeTime: nodeTime)
    else {
      return 0
    }
    return max(playerTime.sampleTime, 0)
  }

  func scheduleSegment(
    file: AVAudioFile,
    startingFrame: AVAudioFramePosition,
    frameCount: AVAudioFrameCount,
    onPlayedBack: @escaping @Sendable () -> Void
  ) {
    playerNode.scheduleSegment(
      file,
      startingFrame: startingFrame,
      frameCount: frameCount,
      at: nil,
      completionCallbackType: .dataPlayedBack
    ) { _ in
      onPlayedBack()
    }
  }

  func start(paused: Bool = false) throws {
    if !engine.isRunning {
      try engine.start()
    }
    isRunning = true
    if !paused {
      try playerNode.playAudio()
    }
  }

  func pause(_ paused: Bool) throws {
    guard isRunning else { return }
    if paused {
      playerNode.pause()
    } else {
      try playerNode.playAudio()
    }
  }

  func stop() throws {
    playerNode.stop()
    if engine.isRunning {
      engine.stop()
    }
    isRunning = false
    try deviceHog?.release()
  }

  deinit {
    try? stop()
  }
}
