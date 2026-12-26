import AppKit
import SwiftUI

private final class PlaybackPanel: NSPanel {
  override var canBecomeKey: Bool { true }
  var dismiss: (() -> Void)?
  override func cancelOperation(_ sender: Any?) { dismiss?() }

}

final class PlayerWindow {
  private let panel = PlaybackPanel(
    contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
    defer: false)
  private weak var button: NSStatusBarButton?
  private var host: NSHostingView<Panel>?
  private var monitor: Any?
  private var localMonitor: Any?
  var onClose: (() -> Void)?
  var isShown: Bool { panel.isVisible }
  var contentSize: CGSize { panel.frame.size }

  init() {
    panel.backgroundColor = .clear
    panel.isOpaque = false
    panel.hasShadow = false
    panel.hidesOnDeactivate = false
    panel.level = .popUpMenu
    panel.collectionBehavior = [.transient, .moveToActiveSpace, .fullScreenAuxiliary]
    panel.isReleasedWhenClosed = false
    let glass = NSVisualEffectView()
    glass.blendingMode = .behindWindow
    glass.material = .fullScreenUI
    glass.appearance = NSAppearance(named: .darkAqua)
    glass.state = .active
    glass.wantsLayer = true
    glass.layer?.cornerRadius = 24
    glass.layer?.cornerCurve = .continuous
    glass.layer?.masksToBounds = true
    panel.contentView = glass
    let shade = NSView(frame: glass.bounds)
    shade.wantsLayer = true
    shade.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.34).cgColor
    shade.autoresizingMask = [.width, .height]
    glass.addSubview(shade)
    panel.dismiss = { [weak self] in self?.close() }
  }
  func show(_ content: Panel, at anchor: NSStatusBarButton) {
    button = anchor
    let view = NSHostingView(rootView: content)
    view.sizingOptions = [.intrinsicContentSize]
    host = view
    view.autoresizingMask = [.width, .height]
    panel.contentView?.addSubview(view)
    layout()
    view.frame = panel.contentView?.bounds ?? .zero
    monitor = NSEvent.addGlobalMonitorForEvents(matching: [
      .leftMouseDown, .rightMouseDown, .otherMouseDown,
    ]) { [weak self] event in
      guard let self else { return }
      // 旧版系统会把这次点击继续转给按钮，避免刚收起又被重新打开。
      if #unavailable(macOS 27), let button = self.button, let window = button.window {
        let area = window.convertToScreen(button.convert(button.bounds, to: nil)).insetBy(
          dx: -2, dy: -5)
        if area.contains(event.locationInWindow) || area.contains(NSEvent.mouseLocation) { return }
      }
      self.close()
    }
    localMonitor = NSEvent.addLocalMonitorForEvents(matching: [
      .keyDown, .leftMouseDown, .rightMouseDown,
    ]) { [weak self] event in
      guard let self else { return event }
      if event.type == .keyDown && event.keyCode == 53 {
        self.close()
        return nil
      }
      if event.type != .keyDown && event.window !== self.panel
        && event.window !== self.button?.window
      {
        self.close()
      }
      return event
    }
    panel.alphaValue = 0
    panel.makeKeyAndOrderFront(nil)
    NSAnimationContext.runAnimationGroup { context in
      context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.14
      panel.animator().alphaValue = 1
    }
  }
  func layout() {
    guard let host, let button, let window = button.window, let screen = window.screen else {
      return
    }
    let anchor = window.convertToScreen(button.convert(button.bounds, to: nil))
    let size = host.fittingSize
    let x = max(
      screen.frame.minX + 6,
      min(screen.frame.maxX - size.width - 6, floor(anchor.midX - size.width / 2)))
    let menuHeight = max(
      NSStatusBar.system.thickness, screen.safeAreaInsets.top, (screen.frame.maxY - anchor.midY) * 2
    )
    let top = screen.frame.maxY - menuHeight - 1
    panel.setFrame(
      NSRect(x: x, y: top - size.height, width: size.width, height: size.height), display: true)
    // AppKit 把窗口高度取整到整点，原生卡片底边在 Retina 屏上落在半点处。
    let clip = CAShapeLayer()
    let rect = CGRect(x: 0, y: 0.5, width: size.width, height: size.height - 0.5)
    clip.path = RoundedRectangle(cornerRadius: 24, style: .continuous).path(in: rect).cgPath
    panel.contentView?.layer?.mask = clip
  }
  func close() {
    guard host != nil else { return }
    if let monitor {
      NSEvent.removeMonitor(monitor)
      self.monitor = nil
    }
    if let localMonitor {
      NSEvent.removeMonitor(localMonitor)
      self.localMonitor = nil
    }
    host?.removeFromSuperview()
    host = nil
    panel.orderOut(nil)
    onClose?()
  }
}
