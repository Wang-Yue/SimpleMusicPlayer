import Foundation
import Observation
import PlayerCore

@MainActor
@Observable
final class PlayerViewModel {
  let player = AudioPlayer()
  var snapshot = PlayerSnapshot()
  var playbackPosition: TimeInterval = 0
  var outputDevices: [CoreAudioOutputDevice] = []
  var selectedOutputDeviceID: UInt32?
  var hogDeviceEnabled = false
  var isImporting = false
  var isScanning = false
  var errorMessage: String?

  @ObservationIgnored private var positionTask: Task<Void, Never>?
  @ObservationIgnored private var observerTask: Task<Void, Never>?
  @ObservationIgnored private var didLoadCommandLinePaths = false

  deinit {
    positionTask?.cancel()
    observerTask?.cancel()
  }

  func initialize() async {
    startObservingPlayer()
    await loadOutputDevices()
    guard !didLoadCommandLinePaths else { return }
    didLoadCommandLinePaths = true
    await loadCommandLinePaths()
  }

  private func startObservingPlayer() {
    guard observerTask == nil else { return }
    observerTask = Task { [weak self] in
      guard let self else { return }
      let stream = await player.snapshots()
      for await updated in stream {
        guard !Task.isCancelled else { break }
        self.apply(updated)
      }
    }
  }

  private func apply(_ updated: PlayerSnapshot) {
    snapshot = updated
    playbackPosition = updated.position
    if let error = updated.error {
      errorMessage = error
    }
    updatePositionTask()
  }

  func loadCommandLinePaths() async {
    let paths = Array(CommandLine.arguments.dropFirst()).map { URL(fileURLWithPath: $0) }
    if !paths.isEmpty {
      await open(paths: paths)
    }
  }

  func open(paths: [URL]) async {
    guard !paths.isEmpty else { return }
    isScanning = true
    defer { isScanning = false }
    do {
      let result = try await MediaLibrary.scan(paths: paths)
      guard !result.tracks.isEmpty else {
        await player.replaceLibrary(with: [])
        await refresh()
        errorMessage = result.warnings.isEmpty
          ? "No supported audio files were found."
          : result.warnings.joined(separator: "\n")
        return
      }

      await player.replaceLibrary(with: result.tracks)
      try await player.play(index: 0)
      if !result.warnings.isEmpty {
        errorMessage = result.warnings.joined(separator: "\n")
      }
      await refresh()
    } catch {
      errorMessage = error.localizedDescription
      await refresh()
    }
  }

  func togglePlayback() async {
    if snapshot.isPlaying || snapshot.isPaused {
      await player.togglePause()
    } else {
      do {
        try await player.play()
      } catch {
        errorMessage = error.localizedDescription
      }
    }
    await refresh()
  }

  func playTrack(at index: Int) async {
    do {
      try await player.play(index: index)
    } catch {
      errorMessage = error.localizedDescription
    }
    await refresh()
  }

  func next() async {
    do {
      try await player.next()
    } catch {
      errorMessage = error.localizedDescription
    }
    await refresh()
  }

  func previous() async {
    do {
      try await player.previous()
    } catch {
      errorMessage = error.localizedDescription
    }
    await refresh()
  }

  func seek(to position: TimeInterval) async {
    do {
      try await player.seek(to: position)
    } catch {
      errorMessage = error.localizedDescription
    }
    await refresh()
  }

  func selectOutputDevice(_ device: CoreAudioOutputDevice) async {
    do {
      try await player.setOutputDevice(device.id)
      selectedOutputDeviceID = device.id
      await refresh()
    } catch {
      errorMessage = error.localizedDescription
    }
  }

  func setHogDeviceEnabled(_ enabled: Bool) async {
    do {
      try await player.setHogDeviceEnabled(enabled)
      hogDeviceEnabled = enabled
      await refresh()
    } catch {
      errorMessage = error.localizedDescription
      await refresh()
    }
  }

  func stop() async {
    await player.stop()
    await refresh()
  }

  func refresh() async {
    snapshot = await player.snapshot()
    playbackPosition = snapshot.position
    updatePositionTask()
  }

  private func loadOutputDevices() async {
    do {
      outputDevices = try await player.availableOutputDevices()
      if let device = outputDevices.first(where: { $0.id == selectedOutputDeviceID })
        ?? outputDevices.first(where: \.isDefault)
        ?? outputDevices.first
      {
        try await player.setOutputDevice(device.id)
        selectedOutputDeviceID = device.id
      }
      await refresh()
    } catch {
      errorMessage = error.localizedDescription
    }
  }

  private func refreshPlaybackPosition() async {
    let updated = await player.snapshot()
    playbackPosition = updated.position
    if updated.currentIndex != snapshot.currentIndex
      || updated.isPlaying != snapshot.isPlaying
      || updated.isPaused != snapshot.isPaused
    {
      snapshot = updated
    }
    updatePositionTask()
  }

  private func updatePositionTask() {
    guard snapshot.isPlaying && !snapshot.isPaused else {
      positionTask?.cancel()
      positionTask = nil
      return
    }
    guard positionTask == nil else { return }
    positionTask = Task { [weak self] in
      while !Task.isCancelled {
        do {
          try await Task.sleep(for: .milliseconds(1000))
        } catch {
          break
        }
        guard let self else { break }
        await self.refreshPlaybackPosition()
      }
    }
  }
}
