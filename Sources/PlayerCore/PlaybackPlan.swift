import Foundation

struct PlaybackPlan: Sendable {
  private(set) var tracks: [AudioTrack] = []
  private var queue: [Int] = []
  private var plan: [Int] = []
  private var cursor = 0
  var shuffleEnabled = false
  var repeatEnabled = false

  var isEmpty: Bool { tracks.isEmpty }

  var queuedTracks: [AudioTrack] {
    queue.compactMap { tracks.indices.contains($0) ? tracks[$0] : nil }
  }

  func contains(_ index: Int) -> Bool {
    tracks.indices.contains(index)
  }

  mutating func replace(with newTracks: [AudioTrack]) {
    tracks = newTracks
    queue.removeAll(keepingCapacity: true)
    resetPlan()
  }

  mutating func append(_ newTracks: [AudioTrack]) {
    tracks.append(contentsOf: newTracks)
  }

  mutating func enqueue(_ index: Int) throws {
    guard tracks.indices.contains(index) else {
      throw AudioPlayerError.invalidTrackIndex(index)
    }
    queue.append(index)
  }

  mutating func removeQueued(at index: Int) {
    guard queue.indices.contains(index) else { return }
    queue.remove(at: index)
  }

  mutating func start(from index: Int) {
    let remaining = Array(tracks.indices.dropFirst(index + 1))
    plan = (shuffleEnabled && !remaining.isEmpty)
      ? [index] + remaining.shuffled()
      : [index] + remaining
    cursor = 0
  }

  mutating func resetPlan() {
    plan.removeAll(keepingCapacity: true)
    cursor = 0
  }

  mutating func nextManualIndex(after currentIndex: Int?) -> Int? {
    guard !tracks.isEmpty else { return nil }
    if let queued = queue.first {
      queue.removeFirst()
      return queued
    }
    if let currentIndex {
      return (currentIndex + 1) % tracks.count
    }
    return 0
  }

  func previousManualIndex(before currentIndex: Int?) -> Int? {
    guard !tracks.isEmpty else { return nil }
    guard let currentIndex else { return 0 }
    return currentIndex == 0 ? tracks.count - 1 : currentIndex - 1
  }

  mutating func nextDecodeIndex(isFirstSegment: Bool) -> Int? {
    if isFirstSegment, cursor < plan.count {
      let index = plan[cursor]
      cursor += 1
      return index
    }
    if !queue.isEmpty {
      return queue.removeFirst()
    }
    if cursor < plan.count {
      let index = plan[cursor]
      cursor += 1
      return index
    }
    if repeatEnabled, !tracks.isEmpty {
      plan = shuffleEnabled ? Array(tracks.indices).shuffled() : Array(tracks.indices)
      cursor = min(1, plan.count)
      return plan[0]
    }
    return nil
  }
}
