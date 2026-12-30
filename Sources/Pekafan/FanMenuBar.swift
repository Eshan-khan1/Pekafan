import AppKit

/// Menu-bar temperature + live fan speeds. Click opens fan controls; right-click opens dashboard / quit.
/// Stays alive after the main window closes so fans can be controlled in the background.
final class FanMenuBar: NSObject, NSPopoverDelegate {
  let overlay = CPUFanOverlayView(frame: NSRect(x: 8, y: 8, width: 264, height: 116))
  private let statusStrip = FanStatusStripView(frame: .zero)
  private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
  private let popover = NSPopover()
  private var shownText = ""
  private var lastFans: [FanReading] = []
  private var lastManual0: Double?
  private var lastManual1: Double?
  private var lastTempC: Double = 0
  private var lastTempSource = ""
  private var lastMode: AppSettings.FanControlMode = .manual
  /// Confirmed SMC fanless. Unknown and has-fans keep today's popover.
  private var confirmedFanless = false
  private var popoverHost: NSView?
  var onShowDashboard: (() -> Void)?
  /// Full process exit (app-menu Quit only parks to the menu bar).
  var onQuit: (() -> Void)?

  var isPopoverShown: Bool { popover.isShown }

  private let popoverWidth: CGFloat = 280
  private let fanHeight: CGFloat = 116
  private let stripHeight: CGFloat = 22
  private let pad: CGFloat = 8

  func install() {
    overlay.animationsEnabled = false
    overlay.showsPercent = false
    if let button = statusItem.button {
      button.image = nil
      button.imagePosition = .noImage
      button.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
      button.title = "--°"
      button.target = self
      button.action = #selector(statusClicked(_:))
      button.sendAction(on: [.leftMouseUp, .rightMouseUp])
      button.toolTip = "Pekafan — click for fans, right-click for menu"
    }

    let host = NSView(frame: NSRect(x: 0, y: 0, width: popoverWidth, height: fanPopoverHeight))
    host.wantsLayer = true
    host.layer?.backgroundColor = tuiBackground.cgColor

    // Status strip under the fans (AppKit y grows upward).
    statusStrip.autoresizingMask = [.width, .maxYMargin]
    host.addSubview(statusStrip)

    overlay.autoresizingMask = [.width, .maxYMargin]
    host.addSubview(overlay)
    popoverHost = host
    layoutPopover()

    let controller = NSViewController()
    controller.view = host
    popover.contentViewController = controller
    popover.contentSize = host.frame.size
    popover.behavior = .transient
    popover.appearance = NSAppearance(named: .darkAqua)
    popover.delegate = self
  }

  /// Hide fan controls in the menu-bar popover only after SMC confirms fanless.
  func applyFanHardware(_ hardware: FanHardware) {
    confirmedFanless = hardware == .fanless
    layoutPopover()
    refreshStatusTitle()
    if popover.isShown { refreshPopoverContents() }
  }

  private var fanPopoverHeight: CGFloat { pad + fanHeight + 4 + stripHeight + pad }
  private var tempPopoverHeight: CGFloat { pad + stripHeight + pad }

  private func layoutPopover() {
    guard let host = popoverHost else { return }
    let totalH = confirmedFanless ? tempPopoverHeight : fanPopoverHeight
    host.frame = NSRect(x: 0, y: 0, width: popoverWidth, height: totalH)
    statusStrip.showsFanControls = !confirmedFanless
    statusStrip.frame = NSRect(x: pad, y: pad, width: popoverWidth - pad * 2, height: stripHeight)
    overlay.isHidden = confirmedFanless
    overlay.frame = NSRect(
      x: pad, y: pad + stripHeight + 4,
      width: popoverWidth - pad * 2, height: fanHeight
    )
    popover.contentSize = host.frame.size
    if let button = statusItem.button {
      button.toolTip = confirmedFanless
        ? "Pekafan — click for temperature, right-click for menu"
        : "Pekafan — click for fans, right-click for menu"
    }
  }

  private func refreshPopoverContents() {
    if !confirmedFanless {
      overlay.animationsEnabled = true
      overlay.update(fans: lastFans, manual0: lastManual0, manual1: lastManual1, tempC: lastTempC)
    }
    statusStrip.update(
      fans: lastFans, tempC: lastTempC,
      manual0: lastManual0, manual1: lastManual1, mode: lastMode
    )
  }

  /// Title + tooltip always update; fan overlay + strip while the popover is open.
  func update(
    fans: [FanReading],
    manual0: Double?,
    manual1: Double?,
    tempC: Double,
    mode: AppSettings.FanControlMode = AppSettings.fanControlMode,
    tempSource: String = ""
  ) {
    lastFans = fans
    lastManual0 = manual0
    lastManual1 = manual1
    lastTempC = tempC
    lastTempSource = tempSource
    lastMode = mode
    if popover.isShown {
      refreshPopoverContents()
    }
    refreshStatusTitle()
  }

  /// Recolor popover labels, strips, and overlay after macmon’s `c` cycle.
  func applyTheme() {
    overlay.applyTheme()
    statusStrip.applyTheme()
    popover.contentViewController?.view.needsDisplay = true
  }

  private func refreshStatusTitle() {
    guard let button = statusItem.button else { return }
    // Menu bar shows temperature only; fan details stay in the popover / tooltip.
    let text = lastTempC > 1 ? AppSettings.formatTempShort(lastTempC) : "--°"
    if text != shownText {
      shownText = text
      button.title = text
    }

    var tip = lastTempC > 1
      ? "\(AppSettings.formatTemp(lastTempC)) · \(lastTempSource.isEmpty ? "PMU TP package" : lastTempSource)"
      : "Temperature"
    if confirmedFanless {
      tip += "\nClick: temperature · Right-click: menu"
    } else {
      tip += lastMode == .auto ? "\nMode: Auto (thermal curve)" : "\nMode: Manual"
      if !lastFans.isEmpty {
        tip += "\n" + lastFans.enumerated().map { i, f in
          let livePct = f.maxRpm > 0 ? Int((Double(f.rpm) / Double(f.maxRpm) * 100).rounded()) : 0
          let target: String = {
            let level = i == 0 ? lastManual0 : lastManual1
            if let level { return " · target \(Int((level * 100).rounded()))%" }
            return " · system auto"
          }()
          return "Fan \(i + 1): \(f.rpm) rpm (\(livePct)% live)\(target)"
        }.joined(separator: "\n")
      }
      tip += "\nClick: fans · Right-click: menu"
    }
    button.toolTip = tip
  }

  @objc private func statusClicked(_ sender: Any?) {
    let type = NSApp.currentEvent?.type
    if type == .rightMouseUp {
      if popover.isShown { popover.performClose(nil) }
      showStatusMenu()
      return
    }
    togglePopover()
  }

  private func togglePopover() {
    guard let button = statusItem.button else { return }
    if popover.isShown {
      popover.performClose(nil)
      return
    }
    refreshPopoverContents()
    overlay.needsLayout = true
    popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    popover.contentViewController?.view.window?.makeKey()
  }

  func popoverDidClose(_ notification: Notification) {
    overlay.animationsEnabled = false
  }

  private func showStatusMenu() {
    guard let button = statusItem.button else { return }
    let menu = NSMenu()
    menu.addItem(withTitle: "Show Dashboard", action: #selector(showDashboard), keyEquivalent: "")
    menu.addItem(.separator())
    menu.addItem(withTitle: "Quit Pekafan", action: #selector(quitApp), keyEquivalent: "")
    for item in menu.items { item.target = self }
    let loc = NSPoint(x: button.bounds.minX, y: button.bounds.minY - 2)
    menu.popUp(positioning: nil, at: loc, in: button)
  }

  @objc private func showDashboard() {
    onShowDashboard?()
  }

  @objc private func quitApp() {
    onQuit?()
  }
}

/// Single-line live readout under the fan sliders in the menu-bar popover.
final class FanStatusStripView: NSView {
  /// False on a confirmed fanless Mac: temperature only, no AUTO/MANUAL/target/fans.
  var showsFanControls = true
  private let line1 = NSTextField(labelWithString: "—")

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.backgroundColor = tuiBackground.cgColor
    line1.font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium)
    line1.textColor = tuiGreen
    line1.backgroundColor = .clear
    line1.isBezeled = false
    line1.isEditable = false
    line1.isSelectable = false
    line1.alignment = .center
    line1.lineBreakMode = .byClipping
    addSubview(line1)
  }

  required init?(coder: NSCoder) { fatalError() }

  override func layout() {
    super.layout()
    let h = bounds.height
    line1.frame = NSRect(x: 2, y: 2, width: bounds.width - 4, height: max(h - 4, 0))
  }

  func update(
    fans: [FanReading],
    tempC: Double,
    manual0: Double?,
    manual1: Double?,
    mode: AppSettings.FanControlMode
  ) {
    let temp = tempC > 1 ? AppSettings.formatTemp(tempC) : "--"
    if !showsFanControls {
      line1.stringValue = temp
      applyTheme()
      return
    }
    let modeStr = mode == .auto ? "AUTO" : "MANUAL"
    let tgt: String = {
      if let m0 = manual0 { return "tgt \(Int((m0 * 100).rounded()))%" }
      return "tgt sys"
    }()
    let fansNote = fans.isEmpty ? "  no fans" : ""
    line1.stringValue = "\(temp)  \(modeStr)  \(tgt)\(fansNote)"
    applyTheme()
  }

  func applyTheme() {
    line1.textColor = tuiGreen
    needsDisplay = true
  }

  override func draw(_ dirtyRect: NSRect) {
    tuiBackground.setFill()
    bounds.fill()
    tuiGreen.withAlphaComponent(0.35).setFill()
    NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
  }
}
