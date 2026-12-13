import Foundation

public enum AudioChannelLabel: UInt32, Sendable {
  case unused = 0
  case left = 1
  case right = 2
  case center = 3
  case lfe = 4
  case leftSurround = 5
  case rightSurround = 6
  case leftCenter = 7
  case rightCenter = 8
  case centerSurround = 9
  case leftSurroundDirect = 10
  case rightSurroundDirect = 11
  case topCenterSurround = 12
  case heightLeft = 13
  case heightCenter = 14
  case heightRight = 15
  case topBackLeft = 16
  case topBackCenter = 17
  case topBackRight = 18
  case rearLeft = 33
  case rearRight = 34
  case leftWide = 35
  case rightWide = 36
  case lfe2 = 37
  case centerSurroundDirect = 44
  case leftTopMiddle = 49
  case rightTopMiddle = 51
  case leftTopRear = 52
  case centerTopRear = 53
  case rightTopRear = 54
  case leftSideSurround = 55
  case rightSideSurround = 56
  case ambisonicW = 200
  case ambisonicX = 201
  case ambisonicY = 202
  case ambisonicZ = 203
  case unknown = 0xFFFF_FFFF

  public static func discrete(_ index: Int) -> UInt32 {
    0x1_0000 + UInt32(index)
  }

  static func standardLayout(channelCount: Int) -> [UInt32] {
    let standard: [AudioChannelLabel]?
    switch channelCount {
    case 1: standard = [.center]
    case 2: standard = [.left, .right]
    case 3: standard = [.left, .right, .center]
    case 4: standard = [.left, .right, .leftSurround, .rightSurround]
    case 5: standard = [.left, .right, .center, .leftSurround, .rightSurround]
    case 6: standard = [.left, .right, .center, .lfe, .leftSurround, .rightSurround]
    case 7:
      standard = [
        .left, .right, .center, .lfe, .centerSurround,
        .leftSideSurround, .rightSideSurround,
      ]
    case 8:
      standard = [
        .left, .right, .center, .lfe, .leftSurround, .rightSurround,
        .leftSideSurround, .rightSideSurround,
      ]
    default: standard = nil
    }
    return standard?.map(\.rawValue)
      ?? (0..<max(channelCount, 0)).map(discrete)
  }
}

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
  public let channelLabels: [UInt32]

  public init(
    id: UUID = UUID(),
    url: URL,
    title: String,
    artist: String? = nil,
    album: String? = nil,
    startTime: TimeInterval = 0,
    duration: TimeInterval,
    sampleRate: Double = 48_000,
    channels: Int = 2,
    channelLabels: [UInt32]? = nil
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
    self.channelLabels = channelLabels ?? AudioChannelLabel.standardLayout(channelCount: channels)
  }

  public var displayName: String {
    guard let artist, !artist.isEmpty else { return title }
    return "\(artist) — \(title)"
  }
}
