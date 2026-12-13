import Foundation

public struct PlayerSnapshot: Sendable {
  public let tracks: [AudioTrack]
  public let queuedTracks: [AudioTrack]
  public let currentIndex: Int?
  public let isPlaying: Bool
  public let isPaused: Bool
  public let position: TimeInterval
  public let shuffleEnabled: Bool
  public let repeatEnabled: Bool
  public let outputDevice: String?
  public let error: String?

  public init(
    tracks: [AudioTrack] = [],
    queuedTracks: [AudioTrack] = [],
    currentIndex: Int? = nil,
    isPlaying: Bool = false,
    isPaused: Bool = false,
    position: TimeInterval = 0,
    shuffleEnabled: Bool = false,
    repeatEnabled: Bool = false,
    outputDevice: String? = nil,
    error: String? = nil
  ) {
    self.tracks = tracks
    self.queuedTracks = queuedTracks
    self.currentIndex = currentIndex
    self.isPlaying = isPlaying
    self.isPaused = isPaused
    self.position = position
    self.shuffleEnabled = shuffleEnabled
    self.repeatEnabled = repeatEnabled
    self.outputDevice = outputDevice
    self.error = error
  }

  public var currentTrack: AudioTrack? {
    guard let currentIndex, tracks.indices.contains(currentIndex) else { return nil }
    return tracks[currentIndex]
  }
}

public actor AudioPlayer {
  private var tracks: [AudioTrack] = []
  private var queue: [Int] = []
  private var plan: [Int] = []
  private var planCursor = 0
  private var emittedTrackIndices: [Int] = []
  private var emittedBaseFrames = 0
  private var currentIndex: Int?
  private var currentPosition: TimeInterval = 0
  private var initialOffset: TimeInterval = 0
  private var shuffleEnabled = false
  private var repeatEnabled = false
  private var isPlaying = false
  private var isPaused = false
  private var isStopping = false
  private var isSwitchingSampleRate = false
  private var playbackGeneration: UInt64 = 0
  private var decoderFinished = true
  private var lastError: String?
  private var playbackSampleRate: Double?
  private var playbackChannelLabels: [UInt32]?
  private var pendingSampleRateTrackIndex: Int?
  private var ring: AudioSampleRing?
  private var output: CoreAudioOutputPlugin?
  private var decoderTask: Task<Void, Never>?
  private var selectedOutputDeviceID: UInt32?
  private var selectedOutputDevice: CoreAudioOutputDevice?
  private var hogDeviceEnabled = false

  public init() {}

  public func availableOutputDevices() throws -> [CoreAudioOutputDevice] {
    try CoreAudioOutputPlugin.availableDevices()
  }

  public func setOutputDevice(_ deviceID: UInt32) async throws {
    let devices = try availableOutputDevices()
    guard let device = devices.first(where: { $0.id == deviceID }) else {
      throw CoreAudioOutputError.outputDeviceUnavailable(deviceID)
    }
    guard selectedOutputDeviceID != device.id else {
      selectedOutputDevice = device
      return
    }

    refreshPosition()
    let resumeIndex = currentIndex
    let resumePosition = currentPosition
    let wasPlaying = isPlaying
    let wasPaused = isPaused
    selectedOutputDeviceID = device.id
    selectedOutputDevice = device

    if wasPlaying, let resumeIndex {
      try await beginPlayback(
        index: resumeIndex,
        offset: resumePosition,
        startPaused: wasPaused
      )
    }
  }

  public func setHogDeviceEnabled(_ enabled: Bool) async throws {
    guard enabled != hogDeviceEnabled else { return }
    refreshPosition()
    let resumeIndex = currentIndex
    let resumePosition = currentPosition
    let wasPlaying = isPlaying
    let wasPaused = isPaused
    let previousSetting = hogDeviceEnabled
    hogDeviceEnabled = enabled

    if wasPlaying, let resumeIndex {
      do {
        try await beginPlayback(
          index: resumeIndex,
          offset: resumePosition,
          startPaused: wasPaused
        )
      } catch {
        hogDeviceEnabled = previousSetting
        throw error
      }
    }
  }

  public func replaceLibrary(with newTracks: [AudioTrack]) async {
    let generation = advancePlaybackGeneration()
    await stopPlayback(clearError: true, generation: generation)
    guard playbackGeneration == generation else { return }
    tracks = newTracks
    queue.removeAll(keepingCapacity: true)
  }

  public func appendToLibrary(_ newTracks: [AudioTrack]) {
    tracks.append(contentsOf: newTracks)
  }

  public func play(index: Int? = nil) async throws {
    guard !tracks.isEmpty else { return }
    let selected = index ?? currentIndex ?? 0
    guard tracks.indices.contains(selected) else {
      throw AudioPlayerError.invalidTrackIndex(selected)
    }
    try await beginPlayback(index: selected, offset: 0)
  }

  public func togglePause() {
    guard isPlaying else { return }
    isPaused.toggle()
    output?.pause(isPaused)
  }

  public func stop() async {
    let generation = advancePlaybackGeneration()
    await stopPlayback(clearError: true, generation: generation)
  }

  public func next() async throws {
    guard !tracks.isEmpty else { return }
    let nextIndex: Int
    if let queued = queue.first {
      queue.removeFirst()
      nextIndex = queued
    } else if let currentIndex {
      nextIndex = (currentIndex + 1) % tracks.count
    } else {
      nextIndex = 0
    }
    try await beginPlayback(index: nextIndex, offset: 0)
  }

  public func previous() async throws {
    guard !tracks.isEmpty else { return }
    let previousIndex: Int
    if let currentIndex {
      previousIndex = currentIndex == 0 ? tracks.count - 1 : currentIndex - 1
    } else {
      previousIndex = 0
    }
    try await beginPlayback(index: previousIndex, offset: 0)
  }

  public func seek(to position: TimeInterval) async throws {
    guard let currentIndex else { return }
    let target = min(max(position, 0), max(tracks[currentIndex].duration - 0.05, 0))
    try await beginPlayback(index: currentIndex, offset: target)
  }

  public func enqueue(index: Int) throws {
    guard tracks.indices.contains(index) else {
      throw AudioPlayerError.invalidTrackIndex(index)
    }
    queue.append(index)
  }

  public func removeQueued(at index: Int) {
    guard queue.indices.contains(index) else { return }
    queue.remove(at: index)
  }

  public func toggleShuffle() {
    shuffleEnabled.toggle()
  }

  public func toggleRepeat() {
    repeatEnabled.toggle()
  }

  public func snapshot() -> PlayerSnapshot {
    refreshPosition()
    if !isStopping, decoderFinished, let ring, ring.framesAvailable == 0, isPlaying {
      if let pendingSampleRateTrackIndex, !isSwitchingSampleRate {
        self.pendingSampleRateTrackIndex = nil
        isSwitchingSampleRate = true
        let generation = advancePlaybackGeneration()
        Task {
          do {
            try await beginPlayback(
              index: pendingSampleRateTrackIndex,
              offset: 0,
              startPaused: isPaused,
              generation: generation
            )
          } catch {
            guard playbackGeneration == generation else { return }
            isSwitchingSampleRate = false
            lastError = error.localizedDescription
            await stopPlayback(clearError: false, generation: generation)
          }
        }
      } else if pendingSampleRateTrackIndex == nil {
        do {
          try output?.stop()
        } catch {
          lastError = error.localizedDescription
        }
        isPlaying = false
        isPaused = false
        currentIndex = nil
        currentPosition = 0
      }
    }
    return PlayerSnapshot(
      tracks: tracks,
      queuedTracks: queue.compactMap { tracks.indices.contains($0) ? tracks[$0] : nil },
      currentIndex: currentIndex,
      isPlaying: isPlaying,
      isPaused: isPaused,
      position: currentPosition,
      shuffleEnabled: shuffleEnabled,
      repeatEnabled: repeatEnabled,
      outputDevice: output?.info.deviceName ?? selectedOutputDevice?.name,
      error: lastError
    )
  }

  private func beginPlayback(
    index: Int,
    offset: TimeInterval,
    startPaused: Bool = false,
    generation requestedGeneration: UInt64? = nil
  ) async throws {
    let generation = requestedGeneration ?? advancePlaybackGeneration()
    guard playbackGeneration == generation else { return }
    if let stopError = await stopPlayback(clearError: true, generation: generation) {
      guard playbackGeneration == generation else { return }
      throw AudioPlayerError.outputStopFailed(stopError)
    }
    guard playbackGeneration == generation else { return }
    isStopping = false

    let remainingIndices = Array(tracks.indices.dropFirst(index + 1))
    if shuffleEnabled && !remainingIndices.isEmpty {
      plan = [index] + remainingIndices.shuffled()
    } else {
      plan = [index] + remainingIndices
    }
    planCursor = 0
    emittedTrackIndices.removeAll(keepingCapacity: true)
    emittedBaseFrames = 0
    initialOffset = offset
    currentIndex = index
    currentPosition = offset
    decoderFinished = false
    lastError = nil

    let outputInfo: CoreAudioOutputInfo
    let track = tracks[index]
    guard track.channels > 0,
      track.channelLabels.count == track.channels,
      track.sampleRate.isFinite,
      track.sampleRate > 0
    else {
      currentIndex = nil
      decoderFinished = true
      throw AudioPlayerError.unsupportedTrackFormat(track)
    }
    let ring = AudioSampleRing(
      capacity: Int(track.sampleRate * 4),
      channels: track.channels
    )
    let output: CoreAudioOutputPlugin
    do {
      output = try CoreAudioOutputPlugin(
        ring: ring,
        deviceID: selectedOutputDeviceID,
        sampleRate: track.sampleRate,
        channels: track.channels,
        channelLabels: track.channelLabels,
        hogDevice: hogDeviceEnabled
      )
      outputInfo = output.info
    } catch {
      currentIndex = nil
      decoderFinished = true
      throw error
    }

    self.ring = ring
    self.output = output
    playbackSampleRate = track.sampleRate
    playbackChannelLabels = track.channelLabels
    startDecoder(ring: ring, generation: generation)

    let prerollFrames = max(outputInfo.bufferFrames * 3, Int(outputInfo.sampleRate * 0.1))
    for _ in 0..<200 {
      guard playbackGeneration == generation, self.output === output, !isStopping else {
        return
      }
      if ring.framesAvailable >= prerollFrames || decoderFinished || lastError != nil {
        break
      }
      try? await Task.sleep(for: .milliseconds(10))
    }
    guard playbackGeneration == generation, self.output === output, !isStopping else {
      return
    }
    if let lastError {
      let decodeError = lastError
      await stopPlayback(clearError: false, generation: generation)
      guard playbackGeneration == generation else { return }
      throw AudioPlayerError.decodeFailed(decodeError)
    }

    do {
      try output.start()
      if startPaused {
        output.pause(true)
      }
      isPlaying = true
      isPaused = startPaused
    } catch {
      await stopPlayback(clearError: false, generation: generation)
      guard playbackGeneration == generation else { return }
      throw error
    }
  }

  private func startDecoder(ring: AudioSampleRing, generation: UInt64) {
    let firstTrackOffset = initialOffset
    decoderTask = Task.detached(priority: .userInitiated) { [weak self] in
      var isFirstTrack = true
      while !Task.isCancelled {
        let trackOffset = isFirstTrack ? firstTrackOffset : 0
        guard let track = await self?.nextTrackForDecoding(generation: generation) else { break }
        isFirstTrack = false
        do {
          try AudioToolboxDecoder.decode(track, startingAt: trackOffset) { samples, sampleCount in
            guard track.channels > 0,
              sampleCount <= samples.count,
              sampleCount.isMultiple(of: track.channels)
            else {
              throw AudioDecodingError.malformedPCM(track.url)
            }
            var sampleOffset = 0
            while sampleOffset < sampleCount {
              if Task.isCancelled { throw CancellationError() }
              let framesWritten = ring.writeFrames(
                samples,
                sampleCount: sampleCount,
                startingAtSample: sampleOffset
              )
              if framesWritten == 0 {
                Thread.sleep(forTimeInterval: 0.002)
              } else {
                sampleOffset += framesWritten * track.channels
              }
            }
          }
        } catch {
          if !Task.isCancelled {
            await self?.decoderFailed(error.localizedDescription, generation: generation)
          }
          break
        }
      }
      await self?.decoderDidFinish(generation: generation)
    }
  }

  private func nextTrackForDecoding(generation: UInt64) -> AudioTrack? {
    guard generation == playbackGeneration, !isStopping else { return nil }
    let nextIndex: Int
    if emittedTrackIndices.isEmpty, planCursor < plan.count {
      nextIndex = plan[planCursor]
      planCursor += 1
    } else if !queue.isEmpty {
      nextIndex = queue.removeFirst()
    } else if planCursor < plan.count {
      nextIndex = plan[planCursor]
      planCursor += 1
    } else if repeatEnabled, !tracks.isEmpty {
      if shuffleEnabled {
        plan = Array(tracks.indices).shuffled()
      } else {
        plan = Array(tracks.indices)
      }
      planCursor = min(1, plan.count)
      nextIndex = plan[0]
    } else {
      return nil
    }
    let track = tracks[nextIndex]
    guard track.channels > 0, track.channelLabels.count == track.channels else {
      decoderFailed(
        "The audio channel layout is invalid: \(track.url.lastPathComponent).",
        generation: generation
      )
      return nil
    }
    if let playbackSampleRate,
      (track.sampleRate != playbackSampleRate
        || track.channelLabels != playbackChannelLabels)
    {
      pendingSampleRateTrackIndex = nextIndex
      return nil
    }
    emittedTrackIndices.append(nextIndex)
    return track
  }

  private func decoderFailed(_ message: String, generation: UInt64) {
    guard generation == playbackGeneration else { return }
    lastError = message
  }

  private func decoderDidFinish(generation: UInt64) {
    guard generation == playbackGeneration else { return }
    decoderFinished = true
  }

  private func refreshPosition() {
    guard let ring, let output, !emittedTrackIndices.isEmpty else { return }
    let sampleRate = output.info.sampleRate
    var remainingFrames = max(ring.framesRead - emittedBaseFrames, 0)
    var traversedFrames = 0

    var foundTrack: (position: Int, index: Int, playedFrames: Int)?
    for position in emittedTrackIndices.indices {
      let index = emittedTrackIndices[position]
      let track = tracks[index]
      let segmentDuration = track.duration - (position == 0 ? initialOffset : 0)
      let segmentFrames = max(Int((segmentDuration * sampleRate).rounded()), 1)
      if remainingFrames < segmentFrames {
        foundTrack = (position, index, remainingFrames)
        break
      }
      remainingFrames -= segmentFrames
      traversedFrames += segmentFrames
    }

    if let foundTrack {
      if foundTrack.position > 0 {
        emittedTrackIndices.removeFirst(foundTrack.position)
        emittedBaseFrames += traversedFrames
        initialOffset = 0
      }
      currentIndex = foundTrack.index
      currentPosition = min(
        tracks[foundTrack.index].duration,
        (foundTrack.position == 0 ? initialOffset : 0)
          + Double(foundTrack.playedFrames) / sampleRate
      )
      return
    }

    if let lastIndex = emittedTrackIndices.last {
      currentIndex = lastIndex
      currentPosition = tracks[lastIndex].duration
    }
  }

  @discardableResult
  private func stopPlayback(clearError: Bool, generation: UInt64) async -> String? {
    guard playbackGeneration == generation else { return nil }
    isStopping = true
    isSwitchingSampleRate = false
    var outputStopError: String?
    do {
      try output?.stop()
    } catch {
      outputStopError = error.localizedDescription
    }
    let taskToCancel = decoderTask
    taskToCancel?.cancel()
    if let taskToCancel {
      await taskToCancel.value
    }
    guard playbackGeneration == generation else { return outputStopError }
    decoderTask = nil
    output = nil
    ring?.reset()
    ring = nil
    plan.removeAll(keepingCapacity: true)
    planCursor = 0
    emittedTrackIndices.removeAll(keepingCapacity: true)
    emittedBaseFrames = 0
    currentIndex = nil
    currentPosition = 0
    initialOffset = 0
    isPlaying = false
    isPaused = false
    decoderFinished = true
    playbackSampleRate = nil
    playbackChannelLabels = nil
    pendingSampleRateTrackIndex = nil
    if clearError { lastError = outputStopError }
    else if let outputStopError { lastError = outputStopError }
    return outputStopError
  }

  private func advancePlaybackGeneration() -> UInt64 {
    playbackGeneration &+= 1
    return playbackGeneration
  }
}

public enum AudioPlayerError: Error, LocalizedError {
  case invalidTrackIndex(Int)
  case decodeFailed(String)
  case unsupportedTrackFormat(AudioTrack)
  case outputStopFailed(String)

  public var errorDescription: String? {
    switch self {
    case .invalidTrackIndex(let index):
      "Track index \(index + 1) is outside the library."
    case .decodeFailed(let message):
      "Could not start playback: \(message)"
    case .unsupportedTrackFormat(let track):
      "The audio format or channel layout is unsupported: \(track.url.lastPathComponent)."
    case .outputStopFailed(let message):
      "Could not stop the previous Core Audio output: \(message)"
    }
  }
}
