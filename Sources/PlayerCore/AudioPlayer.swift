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
  private struct DecodedSegment {
    let id: UInt64
    let trackIndex: Int
    let startOffset: TimeInterval
    let startRingFrame: Int
    var decodedFrames: Int = 0
    var isComplete: Bool = false
  }

  private var tracks: [AudioTrack] = []
  private var queue: [Int] = []
  private var plan: [Int] = []
  private var planCursor = 0
  private var segments: [DecodedSegment] = []
  private var nextSegmentID: UInt64 = 0

  private var currentIndex: Int?
  private var currentPosition: TimeInterval = 0
  private var shuffleEnabled = false
  private var repeatEnabled = false
  private var isPlaying = false
  private var isPaused = false
  private var isStopping = false
  private var playbackGeneration: UInt64 = 0
  private var decoderFinished = true
  private var lastError: String?

  private var activeSampleRate: Double?
  private var activeChannels: Int?
  private var activeChannelLabels: [UInt32]?
  private var pendingFormatChangeTrackIndex: Int?

  private var ring: AudioSampleRing?
  private var output: CoreAudioOutputPlugin?
  private var decoderTask: Task<Void, Never>?
  private var drainTask: Task<Void, Never>?

  private var selectedOutputDeviceID: UInt32?
  private var selectedOutputDevice: CoreAudioOutputDevice?
  private var hogDeviceEnabled = false

  private var snapshotContinuations: [UUID: AsyncStream<PlayerSnapshot>.Continuation] = [:]

  public init() {}

  public func snapshots() -> AsyncStream<PlayerSnapshot> {
    let id = UUID()
    let current = snapshot()
    return AsyncStream { continuation in
      snapshotContinuations[id] = continuation
      continuation.yield(current)
      continuation.onTermination = { [weak self] _ in
        Task { await self?.removeContinuation(id) }
      }
    }
  }

  private func removeContinuation(_ id: UUID) {
    snapshotContinuations.removeValue(forKey: id)
  }

  private func notifyObservers() {
    guard !snapshotContinuations.isEmpty else { return }
    let current = buildSnapshot()
    for continuation in snapshotContinuations.values {
      continuation.yield(current)
    }
  }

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
    } else {
      notifyObservers()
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
    } else {
      notifyObservers()
    }
  }

  public func replaceLibrary(with newTracks: [AudioTrack]) async {
    let generation = advancePlaybackGeneration()
    await stopPlayback(clearError: true, generation: generation)
    guard playbackGeneration == generation else { return }
    tracks = newTracks
    queue.removeAll(keepingCapacity: true)
    notifyObservers()
  }

  public func appendToLibrary(_ newTracks: [AudioTrack]) {
    tracks.append(contentsOf: newTracks)
    notifyObservers()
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
    notifyObservers()
  }

  public func stop() async {
    let generation = advancePlaybackGeneration()
    await stopPlayback(clearError: true, generation: generation)
    notifyObservers()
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
    notifyObservers()
  }

  public func removeQueued(at index: Int) {
    guard queue.indices.contains(index) else { return }
    queue.remove(at: index)
    notifyObservers()
  }

  public func toggleShuffle() {
    shuffleEnabled.toggle()
    notifyObservers()
  }

  public func toggleRepeat() {
    repeatEnabled.toggle()
    notifyObservers()
  }

  public func snapshot() -> PlayerSnapshot {
    let previousIndex = currentIndex
    refreshPosition()
    if currentIndex != previousIndex {
      notifyObservers()
    }
    return buildSnapshot()
  }

  private func buildSnapshot() -> PlayerSnapshot {
    PlayerSnapshot(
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
    plan = (shuffleEnabled && !remainingIndices.isEmpty)
      ? [index] + remainingIndices.shuffled()
      : [index] + remainingIndices
    planCursor = 0
    segments.removeAll(keepingCapacity: true)
    currentIndex = index
    currentPosition = offset
    decoderFinished = false
    lastError = nil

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
      capacity: Int(max(track.sampleRate, 48_000) * 4),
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
    } catch {
      currentIndex = nil
      decoderFinished = true
      throw error
    }

    let outputInfo = output.info
    self.ring = ring
    self.output = output
    activeSampleRate = outputInfo.sampleRate
    activeChannels = track.channels
    activeChannelLabels = track.channelLabels

    startDecoder(
      ring: ring,
      initialOffset: offset,
      outputSampleRate: outputInfo.sampleRate,
      generation: generation
    )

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
      notifyObservers()
      throw AudioPlayerError.decodeFailed(decodeError)
    }

    do {
      try output.start()
      if startPaused {
        output.pause(true)
      }
      isPlaying = true
      isPaused = startPaused
      notifyObservers()
    } catch {
      await stopPlayback(clearError: false, generation: generation)
      guard playbackGeneration == generation else { return }
      notifyObservers()
      throw error
    }
  }

  private func startDecoder(
    ring: AudioSampleRing,
    initialOffset: TimeInterval,
    outputSampleRate: Double,
    generation: UInt64
  ) {
    decoderTask = Task.detached(priority: .userInitiated) { [weak self] in
      var isFirstTrack = true
      while !Task.isCancelled {
        let trackOffset = isFirstTrack ? initialOffset : 0
        guard let segmentInfo = await self?.nextTrackForDecoding(
          offset: trackOffset,
          ringWriteFrame: ring.framesWritten,
          generation: generation
        ) else {
          break
        }
        isFirstTrack = false
        let (segmentID, track) = segmentInfo
        var framesForTrack = 0
        do {
          try AudioToolboxDecoder.decode(
            track,
            startingAt: trackOffset,
            outputSampleRate: outputSampleRate
          ) { samples, sampleCount in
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
                framesForTrack += framesWritten
              }
            }
          }
          await self?.markSegmentComplete(
            segmentID: segmentID,
            decodedFrames: framesForTrack,
            generation: generation
          )
        } catch {
          await self?.markSegmentComplete(
            segmentID: segmentID,
            decodedFrames: framesForTrack,
            generation: generation
          )
          if !Task.isCancelled {
            await self?.decoderFailed(error.localizedDescription, generation: generation)
          }
          break
        }
      }
      await self?.decoderDidFinish(generation: generation)
    }
  }

  private func nextTrackForDecoding(
    offset: TimeInterval,
    ringWriteFrame: Int,
    generation: UInt64
  ) -> (UInt64, AudioTrack)? {
    guard generation == playbackGeneration, !isStopping else { return nil }
    let nextIndex: Int
    if segments.isEmpty, planCursor < plan.count {
      nextIndex = plan[planCursor]
      planCursor += 1
    } else if !queue.isEmpty {
      nextIndex = queue.removeFirst()
    } else if planCursor < plan.count {
      nextIndex = plan[planCursor]
      planCursor += 1
    } else if repeatEnabled, !tracks.isEmpty {
      plan = shuffleEnabled ? Array(tracks.indices).shuffled() : Array(tracks.indices)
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

    if let activeSampleRate,
      let activeChannels,
      let activeChannelLabels
    {
      let deviceID = output?.info.deviceID
      let deviceSupportsTrackRate = deviceID.flatMap {
        try? CoreAudioProperties.supportsSampleRate(track.sampleRate, on: $0)
      } ?? false
      let needsRateSwitch = deviceSupportsTrackRate && abs(track.sampleRate - activeSampleRate) > 0.01
      if needsRateSwitch
        || track.channels != activeChannels
        || track.channelLabels != activeChannelLabels
      {
        pendingFormatChangeTrackIndex = nextIndex
        return nil
      }
    }

    nextSegmentID &+= 1
    let segmentID = nextSegmentID
    segments.append(
      DecodedSegment(
        id: segmentID,
        trackIndex: nextIndex,
        startOffset: offset,
        startRingFrame: ringWriteFrame
      )
    )
    return (segmentID, track)
  }

  private func markSegmentComplete(
    segmentID: UInt64,
    decodedFrames: Int,
    generation: UInt64
  ) {
    guard generation == playbackGeneration,
      let index = segments.firstIndex(where: { $0.id == segmentID })
    else { return }
    segments[index].decodedFrames = decodedFrames
    segments[index].isComplete = true
  }

  private func decoderFailed(_ message: String, generation: UInt64) {
    guard generation == playbackGeneration else { return }
    lastError = message
    notifyObservers()
  }

  private func decoderDidFinish(generation: UInt64) {
    guard generation == playbackGeneration else { return }
    decoderFinished = true
    scheduleDrainMonitor(generation: generation)
  }

  private func scheduleDrainMonitor(generation: UInt64) {
    drainTask?.cancel()
    drainTask = Task { [weak self] in
      while !Task.isCancelled {
        guard let self else { return }
        let shouldContinue = await self.pollDrain(generation: generation)
        if !shouldContinue { return }
        try? await Task.sleep(for: .milliseconds(20))
      }
    }
  }

  private func pollDrain(generation: UInt64) async -> Bool {
    guard generation == playbackGeneration, !isStopping, isPlaying else { return false }
    guard let ring, ring.framesAvailable == 0 else { return true }

    if let nextIndex = pendingFormatChangeTrackIndex {
      pendingFormatChangeTrackIndex = nil
      let newGeneration = advancePlaybackGeneration()
      do {
        try await beginPlayback(
          index: nextIndex,
          offset: 0,
          startPaused: isPaused,
          generation: newGeneration
        )
      } catch {
        guard playbackGeneration == newGeneration else { return false }
        lastError = error.localizedDescription
        await stopPlayback(clearError: false, generation: newGeneration)
        notifyObservers()
      }
      return false
    }

    do {
      try output?.stop()
    } catch {
      lastError = error.localizedDescription
    }
    isPlaying = false
    isPaused = false
    currentIndex = nil
    currentPosition = 0
    notifyObservers()
    return false
  }

  private func refreshPosition() {
    guard let ring, let activeSampleRate, !segments.isEmpty else { return }
    let playedFrames = ring.framesRead

    while segments.count > 1,
      segments[0].isComplete,
      playedFrames >= segments[0].startRingFrame + segments[0].decodedFrames
    {
      segments.removeFirst()
    }

    let active = segments[0]
    let track = tracks[active.trackIndex]
    let framesIntoSegment = max(playedFrames - active.startRingFrame, 0)
    currentIndex = active.trackIndex
    currentPosition = min(
      track.duration,
      active.startOffset + Double(framesIntoSegment) / activeSampleRate
    )
  }

  @discardableResult
  private func stopPlayback(clearError: Bool, generation: UInt64) async -> String? {
    guard playbackGeneration == generation else { return nil }
    isStopping = true
    drainTask?.cancel()
    drainTask = nil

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
    segments.removeAll(keepingCapacity: true)
    currentIndex = nil
    currentPosition = 0
    isPlaying = false
    isPaused = false
    decoderFinished = true
    activeSampleRate = nil
    activeChannels = nil
    activeChannelLabels = nil
    pendingFormatChangeTrackIndex = nil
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
