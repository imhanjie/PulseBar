import Accelerate
import Foundation

// 约 43 ms 的 Hann 窗，每半窗更新一次。回调只写固定大小的缓冲区。
final class Spectrum {
  static let count = 6
  private let n = 2048
  private let plan = vDSP_create_fftsetup(11, FFTRadix(kFFTRadix2))!
  private var samples = [Float](repeating: 0, count: 2048)
  private var window = [Float](repeating: 0, count: 2048)
  private var real = [Float](repeating: 0, count: 2048)
  private var imag = [Float](repeating: 0, count: 2048)
  private var power = [Float](repeating: 0, count: 1024)
  private var filled = 0
  private let bins: [Int]
  // 网易云 80% 与 100% 的实测振幅比约为 0.8。固定校准六个频段，让满音量对应原来的 80%。
  private static let calibrationDB: Float = 20 * log10f(0.8)
  // 按原生面板实测柱高调整低频与高频的相对权重。各段共用基准，避免弱音被各自的峰值放大。
  private static let bandGainDB: [Float] = [-7, -4, 0, 4, 9, 10]
  private let lock = NSLock()
  private var levels = SIMD8<Float>.zero
  private var time = 0.0
  private let rate: Double
  // 只缓存带时间戳的六段柱高。48 kHz 下 128 个半窗约为 2.7 秒。
  private struct Frame {
    var center: Int64 = 0
    var values = SIMD8<Float>.zero
  }
  private var history = [Frame](repeating: Frame(), count: 128)
  private var head = 0
  private var pending = 0
  private var playhead: Double?
  private var expectedStart: Int64?

  init(rate: Double) {
    self.rate = rate
    bins = [35.0, 115, 290, 720, 1800, 4500, 15500].map {
      max(1, min(1024, Int(($0 * 2048 / rate).rounded(.up))))
    }
    vDSP_hann_window(&window, 2048, Int32(vDSP_HANN_NORM))
  }
  deinit { vDSP_destroy_fftsetup(plan) }

  func push(_ ptr: UnsafePointer<Float>, frames: Int, channels: Int, startingAt start: Int64? = nil) {
    // 暂停后可能跳过整段静音，不跨越时间断点拼接 FFT 窗口。
    if start != expectedStart { filled = 0 }
    expectedStart = start.map { $0 + Int64(frames) }
    for i in 0..<frames {
      let j = i * channels
      samples[filled] = channels > 1 ? (ptr[j] + ptr[j + 1]) * 0.5 : ptr[j]
      filled += 1
      if filled == n {
        transform(center: start.map { $0 + Int64(i + 1 - n / 2) })
        for k in 0..<(n / 2) { samples[k] = samples[k + n / 2] }
        filled = n / 2
      }
    }
  }
  private func transform(center: Int64?) {
    vDSP_vmul(samples, 1, window, 1, &real, 1, 2048)
    vDSP_vclr(&imag, 1, 2048)
    real.withUnsafeMutableBufferPointer { r in
      imag.withUnsafeMutableBufferPointer { i in
        var split = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
        vDSP_fft_zip(plan, &split, 1, 11, FFTDirection(FFT_FORWARD))
        vDSP_zvmags(&split, 1, &power, 1, 1024)
      }
    }
    var values = SIMD8<Float>.zero
    for i in 0..<Self.count {
      var energy: Float = 0
      for k in bins[i]..<bins[i + 1] { energy += power[k] }
      let db = 10 * log10f(max(1e-12, energy / 393216)) + Self.calibrationDB
      let amplitude = min(1, max(0, 1 + (db + Self.bandGainDB[i]) / 42))
      values[i] = amplitude * amplitude
    }
    guard lock.try() else { return }
    defer { lock.unlock() }
    if let center {
      if pending == history.count { discardOldest() }
      history[(head + pending) % history.count] = Frame(center: center, values: values)
      pending += 1
    } else {
      levels = values
      time = ProcessInfo.processInfo.systemUptime
    }
  }

  private func discardOldest() {
    head = (head + 1) % history.count
    pending -= 1
  }

  // 复用转播线程已经读取的播放时钟，界面线程不访问音频渲染器。
  func advance(to seconds: Double, at now: TimeInterval) {
    guard seconds.isFinite, seconds > 0, lock.try() else { return }
    playhead = seconds
    time = now
    lock.unlock()
  }

  func resetTimeline() {
    filled = 0
    expectedStart = nil
    lock.lock()
    head = 0
    pending = 0
    playhead = nil
    levels = .zero
    time = 0
    lock.unlock()
  }

  func read() -> [Float] { display().levels }

  func display(at now: TimeInterval = ProcessInfo.processInfo.systemUptime)
    -> (levels: [Float], drained: Bool) {
    lock.lock()
    let age = max(0, now - time)
    var values = SIMD8<Float>.zero
    if let playhead, age <= 0.25 {
      // 两次时钟读取间最多外推一次调度周期。选距当前采样位置最近的窗中心。
      let position = (playhead + min(age, 0.016)) * rate
      let halfHop = Double(n) / 4
      while pending > 0 && Double(history[head].center) + halfHop <= position {
        discardOldest()
      }
      if pending > 0 && Double(history[head].center) - halfHop <= position {
        values = history[head].values
      }
    } else if playhead == nil && age <= 0.25 {
      values = levels
    }
    let drained = pending == 0
    lock.unlock()
    return ((0..<Self.count).map { values[$0] }, drained)
  }
}
