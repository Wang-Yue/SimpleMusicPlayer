import Testing
@testable import PlayerCore

@Suite struct AudioSampleRingTests {
  @Test func batchWritesRemainAlignedAcrossWraparoundAndBackpressure() {
    let ring = AudioSampleRing(capacity: 2, channels: 2)
    let samples: [Float] = [0.25, -0.5, 0.75, -1.0, 0.125, -0.25]

    #expect(ring.writeFrames(samples, startingAtSample: 0) == 2)
    #expect(ring.sample(frameOffset: 0, channel: 0, startingAt: 0) == 0.25)
    #expect(ring.sample(frameOffset: 0, channel: 1, startingAt: 0) == -0.5)

    ring.consume(1)
    #expect(ring.writeFrames(samples, startingAtSample: 4) == 1)
    let read = ring.readIndexSnapshot
    #expect(ring.sample(frameOffset: 0, channel: 0, startingAt: read) == 0.75)
    #expect(ring.sample(frameOffset: 0, channel: 1, startingAt: read) == -1)
    #expect(ring.sample(frameOffset: 1, channel: 0, startingAt: read) == 0.125)
    #expect(ring.sample(frameOffset: 1, channel: 1, startingAt: read) == -0.25)
  }

  @Test func batchWritesSupportMonoAndSurroundChannelCounts() {
    for channelCount in [1, 6] {
      let ring = AudioSampleRing(capacity: 2, channels: channelCount)
      let samples = (0..<(channelCount * 2)).map(Float.init)

      #expect(ring.writeFrames(samples, startingAtSample: 0) == 2)
      for channel in 0..<channelCount {
        #expect(ring.sample(frameOffset: 0, channel: channel, startingAt: 0) == Float(channel))
        #expect(
          ring.sample(frameOffset: 1, channel: channel, startingAt: 0)
            == Float(channelCount + channel)
        )
      }
    }
  }

  @Test func spanWritesUseOnlyTheDecodedSampleCount() {
    let ring = AudioSampleRing(capacity: 2, channels: 2)
    let samples: [Float] = [0.25, -0.5, 0.75, -1.0]

    #expect(ring.writeFrames(samples.span, sampleCount: 2, startingAtSample: 0) == 1)
    #expect(ring.framesAvailable == 1)
    #expect(ring.sample(frameOffset: 0, channel: 0, startingAt: 0) == 0.25)
    #expect(ring.sample(frameOffset: 0, channel: 1, startingAt: 0) == -0.5)
  }

  @Test func renderCopiesAllSourceChannelsInFrameOrder() {
    let ring = AudioSampleRing(capacity: 2, channels: 3)
    let input: [Float] = [0.1, 0.2, 0.3, 0.4, 0.5, 0.6]
    #expect(ring.writeFrames(input, startingAtSample: 0) == 2)

    var output = [Float](repeating: 0, count: input.count)
    output.withUnsafeMutableBufferPointer { buffer in
      var span = unsafe buffer.mutableSpan
      ring.renderFrames(
        2,
        availableFrames: 2,
        startingAt: 0,
        outputChannels: 3,
        firstOutputChannel: 0,
        into: &span
      )
    }

    #expect(output == input)
  }

  @Test func channelMapUsesSpeakerLabelsRatherThanInputOrder() {
    #expect(
      AudioChannelMapping.sourceIndices(
        sourceLabels: [AudioChannelLabel.left.rawValue, AudioChannelLabel.right.rawValue],
        destinationLabels: [AudioChannelLabel.right.rawValue, AudioChannelLabel.left.rawValue]
      ) == [1, 0]
    )
    #expect(
      AudioChannelMapping.sourceIndices(
        sourceLabels: [AudioChannelLabel.left.rawValue],
        destinationLabels: [AudioChannelLabel.right.rawValue]
      ) == nil
    )
    #expect(AudioChannelMapping.sourceIndices(sourceLabels: [1, 1], destinationLabels: [1, 1]) == [0, 1])
  }
}
