import Synchronization

private final class AudioSampleBlock: Sendable {
  static let size = 256
  let samples: InlineArray<256, Atomic<UInt64>>

  init() {
    samples = InlineArray { _ in Atomic(0) }
  }
}

final class AudioSampleRing: Sendable {
  private static let maximumSampleStorage = 4 * 1024 * 1024
  private let capacity: Int
  private let frameMask: Int
  let channels: Int
  private let blocks: ContiguousArray<AudioSampleBlock>
  private let writeIndex = Atomic<Int>(0)
  private let readIndex = Atomic<Int>(0)

  init(capacity: Int, channels: Int) {
    precondition(channels > 0)
    let boundedCapacity = min(
      max(capacity, 1),
      max(Self.maximumSampleStorage / channels, 1)
    )
    var roundedCapacity = 1
    while roundedCapacity < boundedCapacity {
      roundedCapacity <<= 1
    }
    if roundedCapacity > boundedCapacity {
      roundedCapacity >>= 1
    }
    self.capacity = roundedCapacity
    frameMask = roundedCapacity - 1
    self.channels = channels
    let blockCount =
      (roundedCapacity * channels + AudioSampleBlock.size - 1) / AudioSampleBlock.size
    blocks = ContiguousArray((0..<blockCount).map { _ in AudioSampleBlock() })
  }

  var framesAvailable: Int {
    writeIndex.load(ordering: .acquiring) &- readIndex.load(ordering: .relaxed)
  }

  var framesWritten: Int {
    writeIndex.load(ordering: .acquiring)
  }

  var framesRead: Int {
    readIndex.load(ordering: .acquiring)
  }

  @inline(__always)
  func writeFrames(
    _ samples: borrowing Span<Double>,
    sampleCount: Int,
    startingAtSample sampleOffset: Int
  ) -> Int {
    guard sampleCount >= 0,
      sampleCount <= samples.count,
      sampleOffset >= 0,
      sampleOffset <= sampleCount,
      sampleOffset.isMultiple(of: channels),
      (sampleCount - sampleOffset).isMultiple(of: channels)
    else {
      return 0
    }

    let remainingFrames = (sampleCount - sampleOffset) / channels
    guard remainingFrames > 0 else { return 0 }

    let write = writeIndex.load(ordering: .relaxed)
    let read = readIndex.load(ordering: .acquiring)
    let queuedFrames = write &- read
    let frameCount = min(remainingFrames, capacity - queuedFrames)
    guard frameCount > 0 else { return 0 }

    withBlocks { blocks in
      for frameOffset in 0..<frameCount {
        let sourceOffset = sampleOffset + frameOffset * channels
        let frame = write &+ frameOffset
        for channel in 0..<channels {
          store(
            samples[sourceOffset + channel].bitPattern,
            frame: frame,
            channel: channel,
            in: blocks
          )
        }
      }
    }
    writeIndex.store(write &+ frameCount, ordering: .releasing)
    return frameCount
  }

  @inline(__always)
  func writeFrames(
    _ samples: borrowing [Double],
    startingAtSample sampleOffset: Int
  ) -> Int {
    writeFrames(samples.span, sampleCount: samples.count, startingAtSample: sampleOffset)
  }

  @inline(__always)
  func sample(frameOffset: Int, channel: Int, startingAt read: Int) -> Double {
    precondition(channel >= 0 && channel < channels)
    return withBlocks { blocks in
      Double(bitPattern: load(frame: read &+ frameOffset, channel: channel, in: blocks))
    }
  }

  @inline(__always)
  func renderFrames(
    _ frameCount: Int,
    availableFrames: Int,
    startingAt read: Int,
    outputChannels: Int,
    firstOutputChannel: Int,
    into output: inout MutableSpan<Double>
  ) {
    guard outputChannels > 0 else { return }
    let frames = min(frameCount, output.count / outputChannels)
    let available = min(frames, availableFrames)
    withBlocks { blocks in
      for frame in 0..<frames {
        for lane in 0..<outputChannels {
          let sourceChannel = firstOutputChannel + lane
          let sampleIndex = frame * outputChannels + lane
          output[sampleIndex] = frame < available && sourceChannel < channels
            ? Double(
              bitPattern: load(
                frame: read &+ frame,
                channel: sourceChannel,
                in: blocks
              )
            )
            : 0
        }
      }
    }
  }

  var readIndexSnapshot: Int {
    readIndex.load(ordering: .relaxed)
  }

  func consume(_ frames: Int) {
    readIndex.wrappingAdd(frames, ordering: .releasing)
  }

  func reset() {
    readIndex.store(0, ordering: .relaxed)
    writeIndex.store(0, ordering: .relaxed)
  }

  @inline(__always)
  private func cell(frame: Int, channel: Int) -> Int {
    (frame & frameMask) * channels + channel
  }

  @inline(__always)
  private func store(
    _ value: UInt64,
    frame: Int,
    channel: Int,
    in blocks: Span<AudioSampleBlock>
  ) {
    let index = cell(frame: frame, channel: channel)
    blocks[index >> 8].samples[index & 255].store(value, ordering: .relaxed)
  }

  @inline(__always)
  private func load(frame: Int, channel: Int, in blocks: Span<AudioSampleBlock>) -> UInt64 {
    let index = cell(frame: frame, channel: channel)
    return blocks[index >> 8].samples[index & 255].load(ordering: .relaxed)
  }

  @inline(__always)
  private func withBlocks<R>(_ body: (Span<AudioSampleBlock>) -> R) -> R {
    Self.borrow(blocks, body)
  }

  @inline(__always)
  private static func borrow<R>(
    _ blocks: borrowing ContiguousArray<AudioSampleBlock>,
    _ body: (Span<AudioSampleBlock>) -> R
  ) -> R {
    body(blocks.span)
  }
}
