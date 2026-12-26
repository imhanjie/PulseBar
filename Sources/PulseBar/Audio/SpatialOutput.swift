import AVFoundation
import AudioToolbox
import CoreAudio
import os

enum SpatialError: Error {
  case headphones, player, format, stalled
}

struct SpatialRoute: Equatable {
  let process: AudioObjectID
  let source: String
  let output: String
  let rate: Double
}

// 启动时先保持播放器原声，等同一进程和耳机路由稳定后再交给渲染器。
struct SpatialRestore {
  private var candidate: SpatialRoute?
  private var since: TimeInterval = 0

  mutating func ready(_ route: SpatialRoute?, at time: TimeInterval) -> Bool {
    if candidate != route {
      candidate = route
      since = time
    }
    return route != nil && time - since >= 0.6
  }
}

// 播放器暂停时，音频回调可能仍然发送静音块。短暂停顿保持渲染，长暂停只保留采集。
struct SpatialPause {
  static let warmInterval: TimeInterval = 30
  private var pausedAt: TimeInterval?
  var isPaused: Bool { pausedAt != nil }

  mutating func setPaused(_ paused: Bool, at time: TimeInterval) {
    guard paused != isPaused else { return }
    pausedAt = paused ? time : nil
  }

  mutating func shouldRest(at time: TimeInterval, hasAudio: @autoclosure () -> Bool) -> Bool {
    guard let pausedAt else { return false }
    guard time - pausedAt >= Self.warmInterval else { return false }
    // 一旦开始接收实音，后续的空白帧也属于同一段音频，不要反复清空队列。
    if hasAudio() {
      self.pausedAt = time
      return false
    }
    return true
  }
}

// 采集和渲染各有一个串行队列。只在建立连接时分配音频块，采集回调不等待渲染器。
final class StereoQueue {
  private let blocks: [AVAudioPCMBuffer]
  private let description: CMAudioFormatDescription
  private let scale: CMTimeScale
  private let free: DispatchSemaphore
  private let ready = DispatchSemaphore(value: 0)
  private var writeIndex = 0
  private var readIndex = 0

  init(format: AVAudioFormat, capacity: Int = 16) throws {
    description = format.formatDescription
    scale = CMTimeScale(format.sampleRate.rounded())
    free = DispatchSemaphore(value: 0)
    for _ in 0..<capacity { free.signal() }
    blocks = try (0..<capacity).map { _ in
      guard let block = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) else {
        throw SpatialError.format
      }
      return block
    }
  }

  @discardableResult
  func write(_ input: UnsafePointer<AudioBufferList>) -> Bool {
    let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
    guard let first = list.first, let data = first.mData, first.mDataByteSize > 0 else { return false }
    let planar = list.count == 2 && list[0].mNumberChannels == 1 && list[1].mNumberChannels == 1
    guard planar || (list.count == 1 && first.mNumberChannels == 2) else { return false }
    let frames = first.mDataByteSize / (4 * first.mNumberChannels)
    let block = blocks[writeIndex]
    guard frames > 0, frames <= block.frameCapacity,
      frames * 4 * first.mNumberChannels == first.mDataByteSize,
      !planar || (list[1].mData != nil && list[1].mDataByteSize == first.mDataByteSize),
      free.wait(timeout: .now()) == .success
    else { return false }
    block.frameLength = frames
    let dst = block.floatChannelData![0]
    let left = data.assumingMemoryBound(to: Float.self)
    if planar {
      let right = list[1].mData!.assumingMemoryBound(to: Float.self)
      for i in 0..<Int(frames) {
        dst[2 * i] = left[i]
        dst[2 * i + 1] = right[i]
      }
    } else {
      dst.update(from: left, count: Int(frames) * 2)
    }
    writeIndex = (writeIndex + 1) % blocks.count
    ready.signal()
    return true
  }

  func consume(_ body: (AVAudioPCMBuffer) throws -> Void) rethrows -> Bool {
    guard ready.wait(timeout: .now()) == .success else { return false }
    // 只合并已到达的相邻数据，不等待下一帧。消费结束前保留所有槽位，
    // 避免环形队列写回时覆盖仍在封包的首块。
    let block = blocks[readIndex]
    var count = 1
    defer {
      readIndex = (readIndex + count) % blocks.count
      for _ in 0..<count { free.signal() }
    }
    while block.frameLength < 1024 && ready.wait(timeout: .now()) == .success {
      let next = blocks[(readIndex + count) % blocks.count]
      let end = block.frameLength + next.frameLength
      guard end <= 1024 else {
        ready.signal()
        break
      }
      let offset = Int(block.frameLength) * 2
      block.frameLength = end
      block.floatChannelData![0].advanced(by: offset).update(
        from: next.floatChannelData![0], count: Int(next.frameLength) * 2)
      count += 1
    }
    try body(block)
    return true
  }

  func packet(_ block: AVAudioPCMBuffer, start: Int64) throws -> CMSampleBuffer {
    let samples = block.audioBufferList.pointee.mBuffers
    let bytes = UnsafeRawBufferPointer(start: samples.mData, count: Int(samples.mDataByteSize))
    let data = try CMBlockBuffer(length: bytes.count)
    try data.replaceDataBytes(with: bytes)
    let timing = CMSampleTimingInfo(
      duration: CMTime(value: 1, timescale: scale),
      presentationTimeStamp: CMTime(value: start, timescale: scale), decodeTimeStamp: .invalid)
    return try CMSampleBuffer(
      dataBuffer: data, formatDescription: description,
      numSamples: Int(block.frameLength), sampleTimings: [timing], sampleSizes: [8])
  }

  func primingPacket() throws -> CMSampleBuffer {
    guard let silence = AVAudioPCMBuffer(pcmFormat: blocks[0].format, frameCapacity: 1) else {
      throw SpatialError.format
    }
    silence.frameLength = 1
    silence.floatChannelData![0].initialize(repeating: 0, count: 2)
    return try packet(silence, start: 0)
  }
}

final class SpatialOutput {
  private let worker = DispatchQueue(label: "local.hanjie.PulseBar.spatial", qos: .userInitiated)
  private let renderer = AVSampleBufferAudioRenderer()
  private let clock = AVSampleBufferRenderSynchronizer()
  private let rate: Double
  private let device: String
  private let fail: () -> Void
  private let analyzer: Spectrum
  private var pump: DispatchSourceTimer?
  private var observers: [NSObjectProtocol] = []
  private var next: Int64 = 0
  private var previousTime = 0.0
  private var previousEnd: Int64 = 0
  private var lastProgress = 0.0
  private var verified = false
  private var leadSum = 0.0
  private var leadSamples = 0
  private var pause = SpatialPause()
  let audio: StereoQueue

  init(rate: Double, device: String, analyzer: Spectrum, fail: @escaping () -> Void) throws {
    guard let format = AVAudioFormat(
      commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: true)
    else { throw SpatialError.format }
    self.rate = rate
    self.device = device
    self.analyzer = analyzer
    self.fail = fail
    audio = try StereoQueue(format: format)
    renderer.allowedAudioSpatializationFormats = .monoAndStereo
    renderer.audioOutputDeviceUniqueID = device
    renderer.audioTimePitchAlgorithm = .varispeed
    clock.addRenderer(renderer)
    clock.setRate(0, time: .zero)
    clock.delaysRateChangeUntilHasSufficientMediaData = false
  }

  // 首次提交 PCM 时系统会创建空间混音器。在播放器仍输出原声时准备好同一个
  // 渲染器，保持时钟停止，避免初始化期间的实音挤满采集队列。
  func prepare(then ready: @escaping () -> Void) {
    worker.async { [weak self] in
      guard let self else { return }
      do {
        let packet = try self.audio.primingPacket()
        self.renderer.enqueue(packet)
        guard self.renderer.status != .failed else { throw SpatialError.stalled }
        self.next = Int64(packet.numSamples)
        DispatchQueue.main.async(execute: ready)
      } catch {
        log.error("Spatial preparation failed: \(String(describing: error), privacy: .public)")
        DispatchQueue.main.async(execute: self.fail)
      }
    }
  }

  func start() {
    let timer = DispatchSource.makeTimerSource(queue: worker)
    // 预热期间的暂停通知也在 worker 上修改 lastProgress。
    worker.sync {
      pump = timer
      lastProgress = ProcessInfo.processInfo.systemUptime
    }
    for event in [Notification.Name.AVSampleBufferAudioRendererOutputConfigurationDidChange,
                  .AVSampleBufferAudioRendererWasFlushedAutomatically] {
      observers.append(NotificationCenter.default.addObserver(
        forName: event, object: renderer, queue: nil
      ) { [weak self] _ in
        self?.worker.async { [weak self] in self?.resetClock() }
      })
    }
    timer.setEventHandler { [weak self] in self?.render() }
    timer.schedule(deadline: .now(), repeating: .milliseconds(16), leeway: .milliseconds(1))
    timer.resume()
  }

  private func resetClock() {
    guard pump != nil else { return }
    clock.setRate(0, time: .zero)
    renderer.flush()
    analyzer.resetTimeline()
    next = 0
    previousEnd = 0
    previousTime = 0
    leadSamples = 0
    leadSum = 0
  }

  static func needsRestart(queuedUntil: Double, playhead: Double) -> Bool {
    playhead > queuedUntil + 0.08
  }

  func setPaused(_ paused: Bool) {
    worker.async { [weak self] in
      // 预热期间也可能收到暂停通知。
      guard let self, self.pause.isPaused != paused else { return }
      let now = ProcessInfo.processInfo.systemUptime
      self.pause.setPaused(paused, at: now)
      self.lastProgress = now
      if !paused { self.verified = false }
      log.notice("Spatial tap retained. Paused: \(paused, privacy: .public)")
    }
  }

  private func render() {
    guard pump != nil else { return }
    let now = ProcessInfo.processInfo.systemUptime
    do {
      guard renderer.status != .failed, pause.isPaused || now - lastProgress < 4 else {
        throw SpatialError.stalled
      }
      var running = clock.rate > 0
      let seconds = running ? clock.currentTime().seconds : 0
      if running && seconds.isFinite {
        // 蓝牙管线启动期间时钟会暂时保持在零，排队时长包含硬件延迟。
        // 仅当系统播放头越过已提交的音频时重建时间线。
        if Self.needsRestart(queuedUntil: Double(next) / rate, playhead: seconds) {
          resetClock()
          running = false
        } else if seconds > previousTime && next > previousEnd && renderer.status == .rendering {
          // 跳过启动首秒，只统计约 10 秒的队列与播放时钟差，包含系统输出管线。
          if leadSamples < 625 && seconds >= 1 {
            leadSum += Double(next) / rate - seconds
            leadSamples += 1
            if leadSamples == 625 {
              let mean = leadSum * 1000 / Double(leadSamples)
              log.notice("Spatial timing: mean lead \(mean, privacy: .public) ms")
            }
          }
          previousEnd = next
          previousTime = seconds
          lastProgress = now
          if !verified {
            verified = true
            log.notice("Spatial stereo playback advancing at \(self.rate, privacy: .public) Hz")
          }
        }
        // 暂停后可能没有新输入，已提交音频的播放头仍会前进。
        if running { analyzer.advance(to: seconds, at: now) }
      }
      while renderer.isReadyForMoreMediaData {
        let consumed = try audio.consume { block in
          // 实际声音可能先于 MediaRemote 的恢复通知到来，首个非静音块也必须送进转播。
          if pause.shouldRest(at: now, hasAudio: Self.hasAudio(block)) {
            if next > 0 {
              resetClock()
              running = false
            }
            return
          }
          let packet = try audio.packet(block, start: next)
          renderer.enqueue(packet)
          if !pause.isPaused || Self.hasAudio(block) {
            analyzer.push(block.floatChannelData![0], frames: Int(block.frameLength), channels: 2,
              startingAt: next)
          }
          next += Int64(block.frameLength)
        }
        if !consumed { break }
      }
      // 为蓝牙输出和调度抖动预留约 60 ms。用连续采样数定位，避免回调时间误差累积。
      if !running && Double(next) >= rate * 0.06 {
        clock.setRate(1, time: .zero)
        let buffered = Double(next) * 1000 / rate
        log.notice("Spatial start: \(buffered, privacy: .public) ms buffered")
      }
    } catch {
      log.error("Spatial output stopped: \(String(describing: error), privacy: .public)")
      pump?.cancel()
      pump = nil
      DispatchQueue.main.async(execute: fail)
    }
  }

  static func hasAudio(_ block: AVAudioPCMBuffer) -> Bool {
    let samples = UnsafeBufferPointer(start: block.floatChannelData![0], count: Int(block.frameLength) * 2)
    return samples.contains { $0 != 0 }
  }

  // 蓝牙服务按进程挑选可控的音频流。把普通静音队列放在主进程里会覆盖
  // 转播的空间化标志，另建空间渲染器则会阻塞主队列。短任务只输出零值。
  private static let refreshQueue = DispatchQueue(label: "local.hanjie.PulseBar.selection", qos: .utility)

  func refreshSpatialSelection() {
    let device = device, rate = rate
    Self.refreshQueue.async { [weak self] in
      guard self != nil, let executable = Bundle.main.executableURL else { return }
      let helper = Process()
      helper.executableURL = executable
      helper.arguments = ["--refresh-spatial-selection"]
      helper.environment = ["PULSEBAR_OUTPUT": device, "PULSEBAR_RATE": String(rate)]
      do {
        try helper.run()
        helper.waitUntilExit()
      } catch {
        log.error("Spatial selection refresh failed: \(error.localizedDescription, privacy: .public)")
      }
    }
  }

  // 在初始化 NSApplication 前执行，不建立菜单项、不采集播放器的音频。
  static func refreshFromHelper() {
    let env = ProcessInfo.processInfo.environment
    guard let device = env["PULSEBAR_OUTPUT"], let rate = Double(env["PULSEBAR_RATE"] ?? ""),
      (8000...384000).contains(rate), let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: true) else { return }
    let done = DispatchSemaphore(value: 0)
    var ref: AudioQueueRef?
    guard AudioQueueNewOutputWithDispatchQueue(&ref, format.streamDescription, 0,
      DispatchQueue.global(qos: .utility), { _, _ in done.signal() }) == noErr, let queue = ref
    else { return }
    defer { AudioQueueDispose(queue, true) }
    let outputUID = device as CFString
    defer { withExtendedLifetime(outputUID) {} }
    var uid = Unmanaged.passUnretained(outputUID)
    let bytes: UInt32 = 4096 * format.streamDescription.pointee.mBytesPerFrame
    var buffer: AudioQueueBufferRef?
    guard AudioQueueSetProperty(queue, kAudioQueueProperty_CurrentDevice,
      &uid, UInt32(MemoryLayout.size(ofValue: uid))) == noErr,
      AudioQueueAllocateBuffer(queue, bytes, &buffer) == noErr, let buffer else { return }
    memset(buffer.pointee.mAudioData, 0, Int(bytes))
    buffer.pointee.mAudioDataByteSize = bytes
    guard AudioQueueEnqueueBuffer(queue, buffer, 0, nil) == noErr,
      AudioQueueStart(queue, nil) == noErr else { return }
    log.notice("Requested spatial selection refresh via PCM queue")
    _ = done.wait(timeout: .now() + 1)
  }

  func stop() {
    for observer in observers { NotificationCenter.default.removeObserver(observer) }
    observers.removeAll()
    worker.sync {
      pump?.cancel()
      pump = nil
      clock.setRate(0, time: .invalid)
      renderer.flush()
      clock.removeRenderer(renderer, at: .invalid)
    }
  }
}
