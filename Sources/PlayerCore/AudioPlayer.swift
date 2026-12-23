import AVFoundation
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
  private struct ScheduledSegment {
    let id: UInt64
    let trackIndex: Int
    let startOffset: TimeInterval
    let startPlayerFrame: Int64
    let frameCount: Int64
    let sampleRate: Double
  }

  private var playlist = PlaybackPlan()
  private var segments: [ScheduledSegment] = []
  private var nextSegmentID: UInt64 = 0

  private var currentIndex: Int?
  private var currentPosition: TimeInterval = 0
  private var isPlaying = false
  private var isPaused = false
  private var isStopping = false
  private var playbackGeneration: UInt64 = 0
  private var lastError: String?
  private var pendingFormatChangeTrackIndex: Int?

  private var output: CoreAudioOutputPlugin?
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
    stopPlayback(clearError: true, generation: generation)
    guard playbackGeneration == generation else { return }
    playlist.replace(with: newTracks)
    notifyObservers()
  }

  public func appendToLibrary(_ newTracks: [AudioTrack]) {
    playlist.append(newTracks)
    notifyObservers()
  }

  public func play(index: Int? = nil) async throws {
    guard !playlist.isEmpty else { return }
    let selected = index ?? currentIndex ?? 0
    guard playlist.contains(selected) else {
      throw AudioPlayerError.invalidTrackIndex(selected)
    }
    try await beginPlayback(index: selected, offset: 0)
  }

  public func togglePause() {
    guard isPlaying else { return }
    let targetPaused = !isPaused
    do {
      try output?.pause(targetPaused)
      isPaused = targetPaused
    } catch {
      lastError = error.localizedDescription
    }
    notifyObservers()
  }

  public func stop() async {
    let generation = advancePlaybackGeneration()
    stopPlayback(clearError: true, generation: generation)
    notifyObservers()
  }

  public func next() async throws {
    guard let nextIndex = playlist.nextManualIndex(after: currentIndex) else { return }
    try await beginPlayback(index: nextIndex, offset: 0)
  }

  public func previous() async throws {
    guard let previousIndex = playlist.previousManualIndex(before: currentIndex) else { return }
    try await beginPlayback(index: previousIndex, offset: 0)
  }

  public func seek(to position: TimeInterval) async throws {
    guard let currentIndex else { return }
    let target = min(max(position, 0), max(playlist.tracks[currentIndex].duration - 0.05, 0))
    try await beginPlayback(index: currentIndex, offset: target)
  }

  public func enqueue(index: Int) throws {
    try playlist.enqueue(index)
    notifyObservers()
  }

  public func removeQueued(at index: Int) {
    playlist.removeQueued(at: index)
    notifyObservers()
  }

  public func toggleShuffle() {
    playlist.shuffleEnabled.toggle()
    notifyObservers()
  }

  public func toggleRepeat() {
    playlist.repeatEnabled.toggle()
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
      tracks: playlist.tracks,
      queuedTracks: playlist.queuedTracks,
      currentIndex: currentIndex,
      isPlaying: isPlaying,
      isPaused: isPaused,
      position: currentPosition,
      shuffleEnabled: playlist.shuffleEnabled,
      repeatEnabled: playlist.repeatEnabled,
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
    if let stopError = stopPlayback(clearError: true, generation: generation) {
      guard playbackGeneration == generation else { return }
      throw AudioPlayerError.outputStopFailed(stopError)
    }
    guard playbackGeneration == generation else { return }
    isStopping = false

    playlist.start(from: index)
    _ = playlist.nextDecodeIndex(isFirstSegment: true)
    segments.removeAll(keepingCapacity: true)
    currentIndex = index
    currentPosition = offset
    lastError = nil

    let track = playlist.tracks[index]
    let file: AVAudioFile
    do {
      file = try AVAudioFile(forReading: track.url)
    } catch {
      currentIndex = nil
      throw AudioPlayerError.decodeFailed(error.localizedDescription)
    }

    let output: CoreAudioOutputPlugin
    do {
      output = try CoreAudioOutputPlugin(
        deviceID: selectedOutputDeviceID,
        sampleRate: track.sampleRate,
        format: file.processingFormat,
        hogDevice: hogDeviceEnabled
      )
    } catch {
      currentIndex = nil
      throw error
    }

    self.output = output

    do {
      try scheduleSegment(
        file: file,
        track: track,
        trackIndex: index,
        offset: offset,
        on: output,
        generation: generation
      )
      scheduleNextIfCompatible(on: output, generation: generation)
      try output.start(paused: startPaused)
      isPlaying = true
      isPaused = startPaused
      notifyObservers()
    } catch {
      stopPlayback(clearError: false, generation: generation)
      notifyObservers()
      throw error
    }
  }

  private func scheduleSegment(
    file: AVAudioFile,
    track: AudioTrack,
    trackIndex: Int,
    offset: TimeInterval,
    on output: CoreAudioOutputPlugin,
    generation: UInt64
  ) throws {
    let fileRate = file.processingFormat.sampleRate
    guard fileRate.isFinite, fileRate > 0 else {
      throw AudioPlayerError.unsupportedTrackFormat(track)
    }
    let startFrame = AVAudioFramePosition(((track.startTime + offset) * fileRate).rounded())
    let availableFrames = max(file.length - startFrame, 0)
    let desiredFrames = Int64(((track.duration - offset) * fileRate).rounded())
    let frameCount = min(max(desiredFrames, 1), availableFrames)
    guard frameCount > 0 else {
      throw AudioPlayerError.decodeFailed("Empty audio segment for \(track.title).")
    }

    nextSegmentID &+= 1
    let segmentID = nextSegmentID
    let startPlayerFrame = segments.last.map { $0.startPlayerFrame + $0.frameCount } ?? 0
    segments.append(
      ScheduledSegment(
        id: segmentID,
        trackIndex: trackIndex,
        startOffset: offset,
        startPlayerFrame: startPlayerFrame,
        frameCount: frameCount,
        sampleRate: fileRate
      )
    )

    output.scheduleSegment(
      file: file,
      startingFrame: startFrame,
      frameCount: AVAudioFrameCount(frameCount)
    ) { [weak self] in
      Task { await self?.segmentDidFinish(segmentID: segmentID, generation: generation) }
    }
  }

  private func scheduleNextIfCompatible(
    on output: CoreAudioOutputPlugin,
    generation: UInt64
  ) {
    guard generation == playbackGeneration,
      !isStopping,
      segments.count < 2,
      pendingFormatChangeTrackIndex == nil,
      let nextIndex = playlist.nextDecodeIndex(isFirstSegment: false)
    else {
      return
    }

    let track = playlist.tracks[nextIndex]
    do {
      let file = try AVAudioFile(forReading: track.url)
      guard file.processingFormat == output.format else {
        pendingFormatChangeTrackIndex = nextIndex
        return
      }
      try scheduleSegment(
        file: file,
        track: track,
        trackIndex: nextIndex,
        offset: 0,
        on: output,
        generation: generation
      )
    } catch {
      lastError = error.localizedDescription
      notifyObservers()
    }
  }

  private func segmentDidFinish(segmentID: UInt64, generation: UInt64) async {
    guard generation == playbackGeneration, !isStopping else { return }
    segments.removeAll { $0.id == segmentID }

    if !segments.isEmpty {
      refreshPosition()
      if let output {
        scheduleNextIfCompatible(on: output, generation: generation)
      }
      notifyObservers()
      return
    }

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
        guard playbackGeneration == newGeneration else { return }
        lastError = error.localizedDescription
        stopPlayback(clearError: false, generation: newGeneration)
        notifyObservers()
      }
      return
    }

    stopPlayback(clearError: true, generation: generation)
    notifyObservers()
  }

  private func refreshPosition() {
    guard let output, !segments.isEmpty else { return }
    let playedFrames = output.playedFrames

    while segments.count > 1,
      playedFrames >= segments[0].startPlayerFrame + segments[0].frameCount
    {
      segments.removeFirst()
    }

    let active = segments[0]
    let track = playlist.tracks[active.trackIndex]
    let framesIntoSegment = max(playedFrames - active.startPlayerFrame, 0)
    currentIndex = active.trackIndex
    currentPosition = min(
      track.duration,
      active.startOffset + Double(framesIntoSegment) / active.sampleRate
    )
  }

  @discardableResult
  private func stopPlayback(clearError: Bool, generation: UInt64) -> String? {
    guard playbackGeneration == generation else { return nil }
    isStopping = true
    var outputStopError: String?
    do {
      try output?.stop()
    } catch {
      outputStopError = error.localizedDescription
    }

    output = nil
    playlist.resetPlan()
    segments.removeAll(keepingCapacity: true)
    currentIndex = nil
    currentPosition = 0
    isPlaying = false
    isPaused = false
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
