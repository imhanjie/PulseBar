import AppKit
import Combine

final class BarSignal: ObservableObject {
  @Published var levels = [CGFloat](repeating: 0, count: 6)
  @Published var colors = Array(repeating: NSColor.lightGray, count: 6)
  func color(at index: Int) -> NSColor { colors[index] }

  // 只调整显示幅度，让播放检测仍使用原始频谱。弱音不额外放大，强音接近上限时减缓增幅。
  private static let boost: [CGFloat] = [0.44, 0.55, 0.55, 0.55, 0.30, 0.29]
  static func displayLevel(_ level: CGFloat, band: Int) -> CGFloat {
    // 115–290 Hz 在轻声段的底部偏高，压低中弱音，同时保留重拍的峰值。
    let base = band == 1 ? level * sqrt(level) : level
    let lift = max(0, base - 0.15) * boost[band]
    return base + min(lift, (1 - base) * 0.64)
  }
}

final class Pill: NSObject {
  // 每个屏幕复用一份图层树。封面和底图不随频谱变化，只有六根柱子的高度会变。
  private final class FrameLayer: CALayer {
    private static let ranges: [CGFloat] = [11.5, 13, 15, 15, 14, 11.5]
    private var columns = [CALayer]()

    func configure() {
      bounds = CGRect(origin: .zero, size: Pill.size)
      contentsScale = 2
      zPosition = 1
      autoresizingMask = [.layerMinXMargin, .layerMaxXMargin, .layerMinYMargin, .layerMaxYMargin]
      for i in Self.ranges.indices {
        let column = CALayer()
        column.position = CGPoint(x: 36.875 + CGFloat(i) * 2.85, y: Pill.size.height / 2)
        column.cornerRadius = 0.875
        column.allowsEdgeAntialiasing = true
        column.contentsScale = 2
        addSublayer(column)
        columns.append(column)
      }
    }

    func update(image: CGImage?, showBars: Bool, colors: [NSColor], levels: [CGFloat]) {
      if (contents as AnyObject?) !== image {
        contents = image
        for (i, column) in columns.enumerated() {
          column.isHidden = !showBars
          if showBars { column.backgroundColor = colors[i].cgColor }
        }
      }
      guard showBars else { return }
      for (i, column) in columns.enumerated() {
        let height = min(16, 1.75 + levels[i] * Self.ranges[i])
        if column.bounds.height != height {
          column.bounds = CGRect(x: 0, y: 0, width: 1.75, height: height)
        }
      }
    }
  }
  private weak var button: NSStatusBarButton?
  static let size = NSSize(width: 59, height: 24)
  private let bounds = NSRect(origin: .zero, size: Pill.size)
  let signal = BarSignal()
  private var background: CGImage?
  private lazy var arrow = bitmap { drawCover(expanded: true) }
  private var bars = [CGFloat](repeating: 0, count: 6)

  var cover: NSImage? {
    didSet {
      guard oldValue !== cover else { return }
      signal.colors = artworkColors()
      redrawBackground()
    }
  }
  // 在换歌时一次计算六个采样区，让横向渐变跟随封面，不在音频回调里读图。
  private func artworkColors() -> [NSColor] {
    let fallback = Array(repeating: NSColor(white: 0.78, alpha: 1), count: 6)
    guard let cover,
      let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 12, pixelsHigh: 12, bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
      )
    else { return fallback }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGraphicsContext.current?.imageInterpolation = .high
    cover.draw(in: NSRect(x: 0, y: 0, width: 12, height: 12))
    NSGraphicsContext.restoreGraphicsState()
    var samples = [SIMD3<Double>](repeating: .zero, count: 6)
    var weights = [Double](repeating: 0, count: 6)
    for y in 0..<12 {
      for x in 0..<12 {
        guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
        let rgb = SIMD3(Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent))
        for i in samples.indices {
          let dx = (Double(x) + 0.5) / 12 - (0.1 + Double(i) * 0.16)
          let dy = (Double(y) + 0.5) / 12 - 0.5
          let weight = exp(-4 * (dx * dx + dy * dy))
          weights[i] += weight
          samples[i] += rgb * weight
        }
      }
    }
    for i in samples.indices { samples[i] /= max(weights[i], 0.001) }
    let mean = samples.reduce(.zero, +) / 6
    let maxValue = max(mean.max(), 0.001)
    let saturation = 1 - mean.min() / maxValue
    let vivid = min(1, max(0, (saturation - 0.22) / 0.24))
    let target = min(0.76 + vivid * 0.17, max(0.56 + vivid * 0.20, maxValue * 1.27 + 0.06))
    return samples.map { sample in
      let tone = sample * 0.72 + mean * 0.28
      let rgb = (tone + (tone - tone.max()) * (0.12 * vivid)) * (target / maxValue)
      let light = max(rgb.max(), 0.001)
      let floor = light * 0.34
      return NSColor(
        srgbRed: min(1, max(floor, rgb.x)), green: min(1, max(floor, rgb.y)),
        blue: min(1, max(floor, rgb.z)), alpha: 1)
    }
  }
  var expanded = false {
    didSet {
      signal.levels = bars
      present()
      if #unavailable(macOS 27) { button?.highlight(expanded) }
    }
  }

  private(set) var drawsWithoutHover = 0
  func attach(to button: NSStatusBarButton) {
    self.button = button
    // 暂停时没有音频帧，新接入的屏幕也要能显示上一帧。
    NotificationCenter.default.addObserver(
      self, selector: #selector(windowUpdated), name: NSWindow.didUpdateNotification, object: nil)
    redrawBackground()
  }
  func refresh(_ levels: [Float]?) {
    var changed = false
    for i in bars.indices {
      let target = BarSignal.displayLevel(CGFloat(levels?[i] ?? 0), band: i)
      let last = bars[i]
      bars[i] = levels == nil ? 0 : last + (target - last) * (target > last ? 0.67 : 0.46)
      if bars[i] < 0.003 { bars[i] = 0 }
      changed = changed || last != bars[i]
    }
    if changed {
      if expanded { signal.levels = bars }
      present()
    }
  }

  private func bitmap(_ draw: () -> Void) -> CGImage? {
    let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: Int(bounds.width * 2), pixelsHigh: Int(bounds.height * 2),
      bitsPerSample: 8, samplesPerPixel: 4,
      hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = bounds.size
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    draw()
    NSGraphicsContext.restoreGraphicsState()
    return rep.cgImage
  }
  private func redrawBackground() {
    background = bitmap { drawCover(expanded: false) }
    present()
  }

  // PulseBar 只有一个状态项。AppKit 为它创建多个窗口，只有活动窗口包含真正的按钮。
  // 在各个窗口的内容层展示频谱，点击仍交给系统处理。
  private func present() {
    guard let main = button?.window else { return }
    if !expanded && !main.frame.contains(NSEvent.mouseLocation) {
      drawsWithoutHover &+= 1
    }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for window in NSApp.windows where type(of: window) == type(of: main) {
      display(in: window, active: window === main)
    }
    CATransaction.commit()
  }

  @objc private func windowUpdated(_ note: Notification) {
    guard let window = note.object as? NSWindow, let main = button?.window,
      type(of: window) == type(of: main)
    else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    display(in: window, active: window === main)
    CATransaction.commit()
  }

  private func display(in window: NSWindow, active: Bool) {
    guard let host = window.contentView?.layer else { return }
    let layer: FrameLayer
    if let existing = host.sublayers?.first(where: { $0 is FrameLayer }) as? FrameLayer {
      layer = existing
    } else {
      layer = FrameLayer()
      layer.configure()
      host.addSublayer(layer)
    }
    let center = CGPoint(x: host.bounds.midX, y: host.bounds.midY)
    if layer.position != center { layer.position = center }
    let showArrow = active && expanded
    layer.update(image: showArrow ? arrow : background, showBars: !showArrow,
      colors: signal.colors, levels: bars)
  }

  private func drawCover(expanded: Bool) {
    if expanded {
      let arrow = NSBezierPath()
      arrow.move(to: NSPoint(x: 24.25, y: 10))
      arrow.line(to: NSPoint(x: 29.5, y: 15.25))
      arrow.line(to: NSPoint(x: 34.75, y: 10))
      arrow.lineJoinStyle = .round
      arrow.lineCapStyle = .round
      arrow.lineWidth = 1.65
      NSColor(white: 1, alpha: 0.85).setStroke()
      arrow.stroke()
      return
    }
    let h = bounds.height
    let rect = bounds
    let path = NSBezierPath(roundedRect: rect, xRadius: h / 2, yRadius: h / 2)
    NSColor(white: 0, alpha: 0.70).setFill()
    path.fill()
    let rim = NSBezierPath(
      roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: h / 2 - 0.5, yRadius: h / 2 - 0.5)
    rim.lineWidth = 1
    NSColor(srgbRed: 0.165, green: 0.165, blue: 0.165, alpha: 1).setStroke()
    rim.stroke()
    let s = min(16, h - 4)
    let artRect = NSRect(x: rect.minX + 8, y: rect.midY - s / 2, width: s, height: s)
    NSGraphicsContext.saveGraphicsState()
    NSBezierPath(roundedRect: artRect, xRadius: 3, yRadius: 3).addClip()
    if let cover, cover.size.width > 0, cover.size.height > 0 {
      let size = cover.size
      let side = min(size.width, size.height)
      cover.draw(
        in: artRect,
        from: NSRect(
          x: (size.width - side) / 2, y: (size.height - side) / 2, width: side, height: side),
        operation: .sourceOver, fraction: 1)
    } else {
      NSColor(white: 0.19, alpha: 1).setFill()
      artRect.fill()
      let note = NSImage(systemSymbolName: "music.note", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(paletteColors: [.white]))
      note?.draw(in: artRect.insetBy(dx: 3, dy: 2))
    }
    NSGraphicsContext.restoreGraphicsState()
  }
}
