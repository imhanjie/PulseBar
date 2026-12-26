import AVFoundation
import XCTest

final class SpatialOutputTests: XCTestCase {
  func testSpectrumFollowsPlaybackInsteadOfLatestPacket() {
    for rate in [44_100.0, 48_000.0] {
      let live = Spectrum(rate: rate)
      let delayed = Spectrum(rate: rate)
      let samples = (0..<2048).map { Float(0.1 * sin(2 * .pi * 500 * Double($0) / rate)) }
      live.push(samples, frames: 2048, channels: 1)
      let expected = live.read()
      XCTAssertGreaterThan(expected[2], 0)
      // 时间戳从预热帧之后开始。FFT 跨越了两个不同大小的音频块。
      delayed.push(samples, frames: 512, channels: 1, startingAt: 1)
      delayed.push(Array(samples.dropFirst(512)), frames: 1536, channels: 1, startingAt: 513)
      let silence = [Float](repeating: 0, count: 16_384)
      delayed.push(silence, frames: silence.count, channels: 1, startingAt: 2049)
      let zeros = [Float](repeating: 0, count: 6)
      XCTAssertEqual(delayed.read(), zeros)
      delayed.advance(to: 1 / rate, at: 10)
      XCTAssertEqual(delayed.display(at: 10).levels, zeros)
      delayed.advance(to: 1025 / rate, at: 11)
      XCTAssertEqual(delayed.display(at: 11).levels, expected)
      XCTAssertFalse(delayed.display(at: 11).drained)
      delayed.advance(to: 4097 / rate, at: 12)
      XCTAssertEqual(delayed.display(at: 12).levels, zeros)
      delayed.advance(to: 18433 / rate, at: 13)
      XCTAssertTrue(delayed.display(at: 13).drained)
    }
  }

  func testSpectrumPauseGapResetAndStalledClock() {
    let s = Spectrum(rate: 48_000)
    let input = (0..<2048).map { Float(0.15 * sin(Double($0) * 0.3)) }
    let zero = [Float](repeating: 0, count: 6)
    s.push(input, frames: 2048, channels: 1, startingAt: 0)
    s.advance(to: 0.021, at: 1)
    XCTAssertNotEqual(s.display(at: 1).levels, zero)
    XCTAssertEqual(s.display(at: 1.3).levels, zero)
    s.push(input, frames: 1024, channels: 1, startingAt: 48_000)
    s.advance(to: 1, at: 2)
    XCTAssertTrue(s.display(at: 2).drained)
    s.push(input, frames: 1024, channels: 1, startingAt: 49_024)
    XCTAssertEqual(s.display(at: 2).levels, zero)
    s.advance(to: 1.021, at: 2.021)
    XCTAssertNotEqual(s.display(at: 2.021).levels, zero)
    s.resetTimeline()
    XCTAssertTrue(s.display(at: 3).drained)
    s.push(input, frames: 1024, channels: 1, startingAt: 0)
    s.advance(to: 0.021, at: 4)
    XCTAssertEqual(s.display(at: 4).levels, zero)
  }

  func testSpectrumHistoryStaysBoundedAndRecoversAfterClockJump() {
    let s = Spectrum(rate: 48_000)
    let input = (0..<1024).map { Float(0.15 * sin(Double($0) * 0.3)) }
    for i in 0..<160 {
      s.push(input, frames: 1024, channels: 1, startingAt: Int64(i * 1024))
    }
    s.advance(to: 1024 / 48_000, at: 1)
    XCTAssertEqual(s.display(at: 1).levels, [Float](repeating: 0, count: 6))
    s.advance(to: 159 * 1024 / 48_000, at: 2)
    XCTAssertGreaterThan(s.display(at: 2).levels.max()!, 0)
    s.advance(to: 160 * 1024 / 48_000, at: 3)
    XCTAssertTrue(s.display(at: 3).drained)
  }

  func testRepeatedPauseNotificationsDoNotProlongWarmup() {
    var state = SpatialPause()
    state.setPaused(true, at: 1)
    XCTAssertTrue(state.isPaused)
    state.setPaused(true, at: 2.5)
    XCTAssertFalse(state.shouldRest(at: 7, hasAudio: false))
    XCTAssertFalse(state.shouldRest(at: 30, hasAudio: false))
    XCTAssertTrue(state.shouldRest(at: 31, hasAudio: false))
    XCTAssertFalse(state.shouldRest(at: 32, hasAudio: true))
    XCTAssertFalse(state.shouldRest(at: 32.01, hasAudio: false))
    state.setPaused(false, at: 33)
    XCTAssertFalse(state.shouldRest(at: 33, hasAudio: false))
    XCTAssertFalse(state.isPaused)
    state.setPaused(true, at: 34)
    XCTAssertFalse(state.shouldRest(at: 34.1, hasAudio: false))
  }

  func testResumeBeforePlaybackNotificationDetectsEitherChannel() throws {
    let format = try XCTUnwrap(AVAudioFormat(
      commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: true))
    let block = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 128))
    block.frameLength = 128
    let data = try XCTUnwrap(block.floatChannelData)[0]
    data.initialize(repeating: 0, count: 256)
    XCTAssertFalse(SpatialOutput.hasAudio(block))
    data[255] = 0.00001
    XCTAssertTrue(SpatialOutput.hasAudio(block))
    data[255] = 0
    data[0] = -0.01
    XCTAssertTrue(SpatialOutput.hasAudio(block))
  }

  func testRestoreWaitsForContinuousOutput() {
    var probe = SpatialRestore()
    let route = SpatialRoute(process: 7, source: "max", output: "max", rate: 48_000)
    XCTAssertFalse(probe.ready(nil, at: 1))
    XCTAssertFalse(probe.ready(route, at: 2))
    XCTAssertFalse(probe.ready(nil, at: 2.5))
    XCTAssertFalse(probe.ready(route, at: 3))
    XCTAssertFalse(probe.ready(route, at: 3.32))
    XCTAssertTrue(probe.ready(route, at: 3.64))
  }

  func testRestoreRestartsWaitWhenRouteChanges() {
    var probe = SpatialRestore()
    let routes = [
      SpatialRoute(process: 7, source: "usb", output: "max", rate: 48_000),
      SpatialRoute(process: 8, source: "usb", output: "max", rate: 48_000),
      SpatialRoute(process: 8, source: "max", output: "max", rate: 48_000),
      SpatialRoute(process: 8, source: "max", output: "pro", rate: 48_000),
      SpatialRoute(process: 8, source: "max", output: "pro", rate: 44_100),
    ]
    for (index, route) in routes.enumerated() {
      XCTAssertFalse(probe.ready(route, at: Double(index)))
    }
    XCTAssertTrue(probe.ready(routes.last, at: 5))
  }

  func testBluetoothStartupAndUnderrun() {
    // 实机蓝牙输出初次启动时，已排队约 320 ms，而播放时钟还停在零。
    XCTAssertFalse(SpatialOutput.needsRestart(queuedUntil: 0.32, playhead: 0))
    XCTAssertFalse(SpatialOutput.needsRestart(queuedUntil: 2.31, playhead: 2))
    XCTAssertFalse(SpatialOutput.needsRestart(queuedUntil: 3, playhead: 3.01))
    XCTAssertTrue(SpatialOutput.needsRestart(queuedUntil: 3, playhead: 3.2))
  }

  func testPrimingIsSilentAndPreservesFirstRealPacket() throws {
    for rate in [44_100.0, 48_000.0] {
      let format = try XCTUnwrap(AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: true))
      let queue = try StereoQueue(format: format, capacity: 1)
      let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1))
      input.frameLength = 1
      let data = try XCTUnwrap(input.floatChannelData)[0]
      data[0] = 0.25
      data[1] = -0.75
      let priming = try queue.primingPacket()
      XCTAssertEqual(priming.numSamples, 1)
      XCTAssertEqual(priming.presentationTimeStamp, .zero)
      XCTAssertTrue(queue.write(input.audioBufferList))
      try priming.copyPCMData(fromRange: 0..<1, into: input.mutableAudioBufferList)
      XCTAssertEqual(data[0], 0)
      XCTAssertEqual(data[1], 0)
      let received = try queue.consume { block in
        let packet = try queue.packet(block, start: Int64(priming.numSamples))
        XCTAssertEqual(packet.presentationTimeStamp, priming.duration)
        try packet.copyPCMData(fromRange: 0..<1, into: input.mutableAudioBufferList)
        XCTAssertEqual(data[0], 0.25)
        XCTAssertEqual(data[1], -0.75)
      }
      XCTAssertTrue(received)
    }
  }

  func testStereoFormatsAndPacketTiming() throws {
    for interleaved in [false, true] {
      let format = try XCTUnwrap(AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: interleaved))
      let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 256))
      input.frameLength = 256
      let channels = try XCTUnwrap(input.floatChannelData)
      for i in 0..<256 {
        channels[0][i * input.stride] = Float(i) / 256
        channels[interleaved ? 0 : 1][i * input.stride + (interleaved ? 1 : 0)] = -Float(i) / 512
      }
      let stereo = try XCTUnwrap(AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: true))
      let queue = try StereoQueue(format: stereo, capacity: 1)
      XCTAssertTrue(queue.write(input.audioBufferList))
      XCTAssertFalse(queue.write(input.audioBufferList))
      var saved: CMSampleBuffer?
      let consumed = try queue.consume { block in
        saved = try queue.packet(block, start: 24_000)
      }
      XCTAssertTrue(consumed)
      XCTAssertFalse(queue.consume { _ in XCTFail() })
      let sample = try XCTUnwrap(saved)
      XCTAssertTrue(sample.dataReadiness == .ready)
      XCTAssertEqual(sample.numSamples, 256)
      XCTAssertEqual(sample.presentationTimeStamp.seconds, 0.5)
      XCTAssertEqual(sample.duration.seconds, 256.0 / 48_000, accuracy: 1e-8)
      let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: stereo, frameCapacity: 256))
      output.frameLength = 256
      try sample.copyPCMData(fromRange: 0..<256, into: output.mutableAudioBufferList)
      let result = try XCTUnwrap(output.floatChannelData)
      for i in 0..<256 {
        XCTAssertEqual(result[0][i * 2], Float(i) / 256)
        XCTAssertEqual(result[0][i * 2 + 1], -Float(i) / 512)
      }
      XCTAssertTrue(queue.write(input.audioBufferList))
    }
  }

  func testBatchesAreLosslessAcrossRingWrapAndPreserveTiming() throws {
    let format = try XCTUnwrap(AVAudioFormat(
      commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: true))
    let queue = try StereoQueue(format: format, capacity: 3)
    let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096))
    var written = 0
    var read = 0
    func send(_ frames: Int) {
      input.frameLength = AVAudioFrameCount(frames)
      let samples = input.floatChannelData![0]
      for i in 0..<(frames * 2) { samples[i] = Float(written * 2 + i) / 65536 }
      XCTAssertTrue(queue.write(input.audioBufferList))
      written += frames
    }
    func receive(_ frames: Int) throws {
      let didRead = try queue.consume { block in
        XCTAssertEqual(Int(block.frameLength), frames)
        let packet = try queue.packet(block, start: Int64(read))
        XCTAssertEqual(packet.presentationTimeStamp, CMTime(value: Int64(read), timescale: 48_000))
        XCTAssertEqual(packet.numSamples, frames)
        let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096))
        output.frameLength = AVAudioFrameCount(frames)
        try packet.copyPCMData(fromRange: 0..<frames, into: output.mutableAudioBufferList)
        let data = output.floatChannelData![0]
        XCTAssertTrue((0..<(frames * 2)).allSatisfy { data[$0] == Float(read * 2 + $0) / 65536 })
        read += frames
      }
      XCTAssertTrue(didRead)
    }
    send(128)
    try receive(128) // 单块立即提交
    send(256)
    send(256)
    send(512)
    try receive(1024) // 跨环形队列末尾
    send(128)
    send(4096)
    send(256)
    try receive(128)
    try receive(4096)
    try receive(256)
    XCTAssertEqual(written, read)
    XCTAssertFalse(queue.consume { _ in XCTFail() })
  }

  func testRejectEmptyAndMonoInput() throws {
    let stereo = try XCTUnwrap(AVAudioFormat(
      commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 2, interleaved: true))
    let queue = try StereoQueue(format: stereo)
    let empty = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: stereo, frameCapacity: 32))
    XCTAssertFalse(queue.write(empty.audioBufferList))
    let mono = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
    let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: 32))
    input.frameLength = 32
    XCTAssertFalse(queue.write(input.audioBufferList))
  }
}
