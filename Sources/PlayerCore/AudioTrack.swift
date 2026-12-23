import Foundation

public struct AudioTrack: Identifiable, Sendable, Equatable {
  public let id: UUID
  public let url: URL
  public let title: String
  public let artist: String?
  public let album: String?
  public let startTime: TimeInterval
  public let duration: TimeInterval
  public let sampleRate: Double
  public let channels: Int

  public init(
    id: UUID = UUID(),
    url: URL,
    title: String,
    artist: String? = nil,
    album: String? = nil,
    startTime: TimeInterval = 0,
    duration: TimeInterval,
    sampleRate: Double = 48_000,
    channels: Int = 2
  ) {
    self.id = id
    self.url = url
    self.title = title
    self.artist = artist
    self.album = album
    self.startTime = startTime
    self.duration = duration
    self.sampleRate = sampleRate
    self.channels = channels
  }

  public var displayName: String {
    guard let artist, !artist.isEmpty else { return title }
    return "\(artist) — \(title)"
  }
}
