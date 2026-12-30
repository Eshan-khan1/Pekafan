import AppKit
import ServiceManagement

/// Persisted preferences for Pekafan.
enum AppSettings {
  private static let defaults = UserDefaults.standard
  private static let tempUnitKey = "TempUnit"
  private static let fanModeKey = "FanControlMode"
  private static let fullSpeedFKey = "FanFullSpeedF"
  private static let hardLimitFKey = "FanHardLimitF"
  private static let hardwareTrackingKey = "HardwareTrackingEnabled"

  enum TempUnit: String {
    case fahrenheit
    case celsius
  }

  enum FanControlMode: String {
    case manual
    case auto
  }

  static var tempUnit: TempUnit {
    get {
      if let raw = defaults.string(forKey: tempUnitKey), let u = TempUnit(rawValue: raw) {
        return u
      }
      return .fahrenheit
    }
    set { defaults.set(newValue.rawValue, forKey: tempUnitKey) }
  }

  static var fanControlMode: FanControlMode {
    get {
      if let raw = defaults.string(forKey: fanModeKey), let m = FanControlMode(rawValue: raw) {
        return m
      }
      // Thermal curve on by default — Manual only when the user chooses it.
      return .auto
    }
    set { defaults.set(newValue.rawValue, forKey: fanModeKey) }
  }

  /// One-shot: flip existing installs that still have the old Manual default onto Auto.
  static func migrateFanModeToAutoIfNeeded() {
    let flag = "FanControlModeMigratedAutoV1"
    guard !defaults.bool(forKey: flag) else { return }
    defaults.set(true, forKey: flag)
    // Only upgrade the implicit/old Manual default — leave an explicit future Manual choice alone
    // after this migration has run once.
    if defaults.string(forKey: fanModeKey) == FanControlMode.manual.rawValue
      || defaults.string(forKey: fanModeKey) == nil {
      fanControlMode = .auto
    }
  }

  /// Old defaults (full=124, hard=130) pinned fans at 100% whenever package sat ~126–130°F.
  /// Widen once so the linear band covers typical Apple Silicon package temps.
  static func migrateWiderFanCurveIfNeeded() {
    let flag = "FanCurveWiderMigratedV1"
    guard !defaults.bool(forKey: flag) else { return }
    defaults.set(true, forKey: flag)
    let full = defaults.object(forKey: fullSpeedFKey) as? Double
    let hard = defaults.object(forKey: hardLimitFKey) as? Double
    // Only rewrite the original shipping defaults (or unset).
    if full == nil || full == 124 {
      fullSpeedF = 140
    }
    if hard == nil || hard == 130 {
      hardLimitF = 150
    }
  }

  /// °F at which the auto curve reaches 100% (default 140).
  /// Linear band is rampStartF…fullSpeedF (40%→100%). Above this → hold 100%.
  static var fullSpeedF: Double {
    get {
      let v = defaults.object(forKey: fullSpeedFKey) as? Double ?? 140
      return min(max(v, 101), 200)
    }
    set { defaults.set(min(max(newValue, 101), 200), forKey: fullSpeedFKey) }
  }

  /// °F hard ceiling — force 100% + notify (default 150).
  static var hardLimitF: Double {
    get {
      let v = defaults.object(forKey: hardLimitFKey) as? Double ?? 150
      return min(max(v, fullSpeedF + 1), 220)
    }
    set { defaults.set(min(max(newValue, fullSpeedF + 1), 220), forKey: hardLimitFKey) }
  }

  /// Fixed ramp-start for the linear curve (°F).
  static let rampStartF: Double = 100

  /// When false, hardware samples are not appended. Existing log files stay on disk.
  /// Missing key stays on, so older installs keep recording until the user turns it off.
  static var hardwareTrackingEnabled: Bool {
    get {
      if defaults.object(forKey: hardwareTrackingKey) == nil { return true }
      return defaults.bool(forKey: hardwareTrackingKey)
    }
    set { defaults.set(newValue, forKey: hardwareTrackingKey) }
  }

  static var openAtLogin: Bool {
    get {
      SMAppService.mainApp.status == .enabled
    }
    set {
      do {
        if newValue {
          try SMAppService.mainApp.register()
        } else {
          try SMAppService.mainApp.unregister()
        }
      } catch {
        // Registration can fail outside a proper .app bundle (swift run).
      }
    }
  }

  /// Format a Celsius probe for display per the user’s unit preference.
  static func formatTemp(_ celsius: Double, decimals: Int = 1) -> String {
    let v: Double
    let suffix: String
    switch tempUnit {
    case .fahrenheit:
      v = celsius * 9 / 5 + 32
      suffix = "°F"
    case .celsius:
      v = celsius
      suffix = "°C"
    }
    return String(format: "%.\(decimals)f%@", v, suffix)
  }

  static func formatTempShort(_ celsius: Double) -> String {
    let v: Double
    switch tempUnit {
    case .fahrenheit: v = celsius * 9 / 5 + 32
    case .celsius: v = celsius
    }
    return "\(Int(v.rounded()))°"
  }

  /// Sparkline scale floor in display units (°F 194 / °C 90).
  static var tempGraphFloor: Double {
    tempUnit == .fahrenheit ? 194 : 90
  }

  static func displayValue(fromCelsius celsius: Double) -> Double {
    switch tempUnit {
    case .fahrenheit: return celsius * 9 / 5 + 32
    case .celsius: return celsius
    }
  }

  /// Convert a stored °F threshold for the Settings fields.
  /// Fahrenheit stays a whole number. Celsius uses one decimal unless the value is whole.
  /// `unit` defaults to the saved preference. Pass the popup’s unit while Settings is still open.
  static func formatThreshold(_ fahrenheit: Double, unit: TempUnit = AppSettings.tempUnit) -> String {
    switch unit {
    case .fahrenheit:
      return String(format: "%.0f", fahrenheit)
    case .celsius:
      let c = (fahrenheit - 32) * 5 / 9
      let oneDecimal = (c * 10).rounded() / 10
      if abs(oneDecimal - oneDecimal.rounded()) < 0.001 {
        return String(format: "%.0f", oneDecimal.rounded())
      }
      return String(format: "%.1f", oneDecimal)
    }
  }
}

/// Gear control covering macmon’s right-aligned version on the top border.
final class SettingsGearButton: NSView {
  var onClick: (() -> Void)?
  var font: NSFont = .monospacedSystemFont(ofSize: 12, weight: .regular)
  var baselineOffset: CGFloat = 3
  var hasUpdate = false { didSet { needsDisplay = true } }
  private var hovered = false { didSet { needsDisplay = true } }
  private var tracking: NSTrackingArea?

  /// Cells covered — hides “macmon v0.7.2”.
  static let widthInCells = 14

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = false
    autoresizingMask = []
    toolTip = "Settings"
  }

  required init?(coder: NSCoder) { fatalError() }

  override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
  override func cursorUpdate(with event: NSEvent) { NSCursor.pointingHand.set() }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let t = tracking { removeTrackingArea(t) }
    let t = NSTrackingArea(
      rect: bounds,
      options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
      owner: self
    )
    addTrackingArea(t)
    tracking = t
  }

  override func mouseEntered(with event: NSEvent) { hovered = true }
  override func mouseExited(with event: NSEvent) { hovered = false }
  override func mouseDown(with event: NSEvent) {}
  override func mouseUp(with event: NSEvent) {
    guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
    onClick?()
  }

  override func draw(_ dirtyRect: NSRect) {
    tuiBackground.setFill()
    bounds.fill()
    // Keep the top rule that the header bar draws, broken only under the label.
    if bounds.width > 2, bounds.height > 2 {
      tuiGreen.setStroke()
      let rule = NSBezierPath()
      rule.move(to: NSPoint(x: 0, y: bounds.midY))
      rule.line(to: NSPoint(x: bounds.width, y: bounds.midY))
      rule.lineWidth = 1
      rule.stroke()
    }

    let accent: NSColor = {
      if hasUpdate {
        return NSColor(calibratedRed: 0.98, green: 0.80, blue: 0.20, alpha: 1.0)
      }
      return tuiGreen.withAlphaComponent(hovered ? 1 : 0.85)
    }()
    let side = min(bounds.height - 2, bounds.width * 0.35, 14)
    let gearRect = NSRect(
      x: bounds.maxX - side - 2,
      y: bounds.minY + (bounds.height - side) / 2,
      width: side,
      height: side
    )
    let label = "Settings"
    let attrs: [NSAttributedString.Key: Any] = [
      .font: font,
      .foregroundColor: accent,
    ]
    let s = NSAttributedString(string: label, attributes: attrs)
    let size = s.size()
    let x = max(bounds.minX + 2, gearRect.minX - size.width - 6)
    tuiBackground.setFill()
    NSRect(x: x - 2, y: 0, width: size.width + 4, height: bounds.height).fill()
    NSRect(x: gearRect.minX - 1, y: 0, width: gearRect.width + 2, height: bounds.height).fill()
    drawGear(in: gearRect, color: accent)
    guard let ctx = NSGraphicsContext.current?.cgContext else { return }
    let line = CTLineCreateWithAttributedString(s)
    ctx.saveGState()
    ctx.textMatrix = .identity
    ctx.textPosition = CGPoint(x: x, y: bounds.minY + baselineOffset)
    CTLineDraw(line, ctx)
    ctx.restoreGState()
  }

  private func drawGear(in rect: NSRect, color: NSColor) {
    let cx = rect.midX
    let cy = rect.midY
    let outer = min(rect.width, rect.height) / 2
    let inner = outer * 0.62
    let hole = outer * 0.28
    let teeth = 8
    let path = NSBezierPath()
    for i in 0..<teeth {
      let a0 = Double(i) / Double(teeth) * .pi * 2 - .pi / 2
      let a1 = a0 + (.pi / Double(teeth))
      let aMid = (a0 + a1) / 2
      let tooth = outer
      let valley = inner
      if i == 0 {
        path.move(to: NSPoint(x: cx + CGFloat(cos(a0)) * valley, y: cy + CGFloat(sin(a0)) * valley))
      }
      path.line(to: NSPoint(x: cx + CGFloat(cos(a0 + 0.08)) * tooth, y: cy + CGFloat(sin(a0 + 0.08)) * tooth))
      path.line(to: NSPoint(x: cx + CGFloat(cos(aMid)) * tooth, y: cy + CGFloat(sin(aMid)) * tooth))
      path.line(to: NSPoint(x: cx + CGFloat(cos(a1 - 0.08)) * tooth, y: cy + CGFloat(sin(a1 - 0.08)) * tooth))
      path.line(to: NSPoint(x: cx + CGFloat(cos(a1)) * valley, y: cy + CGFloat(sin(a1)) * valley))
    }
    path.close()
    color.setFill()
    path.fill()
    // Hub hole
    let holePath = NSBezierPath(ovalIn: NSRect(x: cx - hole, y: cy - hole, width: hole * 2, height: hole * 2))
    tuiBackground.setFill()
    holePath.fill()
  }
}

/// True when this control (or its field editor) is first responder.
/// The ring stays on the current accent in both key and non-key windows.
private func settingsControlIsFocused(_ view: NSView) -> Bool {
  guard let window = view.window else { return false }
  if window.firstResponder === view { return true }
  if let field = view as? NSTextField,
     let editor = window.fieldEditor(false, for: field),
     window.firstResponder === editor {
    return true
  }
  return false
}

/// Accent keyboard-focus ring, drawn inside the control so it stays visible.
private func drawSettingsFocusRing(for view: NSView, in bounds: NSRect, radius: CGFloat) {
  guard settingsControlIsFocused(view) else { return }
  let ring = NSBezierPath(
    roundedRect: bounds.insetBy(dx: 1.5, dy: 1.5),
    xRadius: radius,
    yRadius: radius
  )
  ring.lineWidth = 2
  tuiGreen.setStroke()
  ring.stroke()
}

private func drawCenteredTitle(_ title: String, in bounds: NSRect, font: NSFont, color: NSColor) {
  let style = NSMutableParagraphStyle()
  style.alignment = .center
  style.lineBreakMode = .byTruncatingTail
  let attrs: [NSAttributedString.Key: Any] = [
    .font: font,
    .foregroundColor: color,
    .paragraphStyle: style,
  ]
  let s = NSAttributedString(string: title, attributes: attrs)
  let h = ceil(s.size().height)
  let rect = NSRect(
    x: bounds.minX + 6,
    y: bounds.minY + (bounds.height - h) / 2,
    width: max(0, bounds.width - 12),
    height: h
  )
  s.draw(in: rect)
}

/// Native chrome, or a theme-filled rounded button. Focus ring uses the current accent.
final class ThemeChromeButton: NSButton {
  /// When true, draw `tuiGreen` fill and `titleOnAccent` instead of the native bezel.
  var accentFill = false {
    didSet { needsDisplay = true }
  }
  /// When true, draw a dark checkbox with an accent-filled checked box.
  var themeCheckbox = false {
    didSet { needsDisplay = true }
  }

  override var focusRingType: NSFocusRingType {
    get { .none }
    set {}
  }

  override func becomeFirstResponder() -> Bool {
    let ok = super.becomeFirstResponder()
    needsDisplay = true
    return ok
  }

  override func resignFirstResponder() -> Bool {
    let ok = super.resignFirstResponder()
    needsDisplay = true
    return ok
  }

  override func draw(_ dirtyRect: NSRect) {
    if themeCheckbox {
      drawThemeCheckbox()
      drawSettingsFocusRing(for: self, in: bounds, radius: 4)
    } else if accentFill {
      let radius: CGFloat = 6
      let focused = settingsControlIsFocused(self)
      var fill = tuiGreen
      if !isEnabled {
        fill = tuiGreen.withAlphaComponent(0.45)
      } else if isHighlighted {
        fill = tuiGreen.blended(withFraction: 0.18, of: .black) ?? tuiGreen
      }
      // Leave a dark margin when focused so the accent ring stays visible on the fill.
      let inset: CGFloat = focused ? 3.5 : 0.5
      let path = NSBezierPath(
        roundedRect: bounds.insetBy(dx: inset, dy: inset),
        xRadius: radius,
        yRadius: radius
      )
      fill.setFill()
      path.fill()
      let font = self.font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize)
      drawCenteredTitle(title, in: bounds, font: font, color: OverlayTheme.titleOnAccent)
      drawSettingsFocusRing(for: self, in: bounds, radius: radius)
    } else {
      super.draw(dirtyRect)
      drawSettingsFocusRing(for: self, in: bounds, radius: 6)
    }
  }

  private func drawThemeCheckbox() {
    let boxSide: CGFloat = 14
    let box = NSRect(
      x: bounds.minX + 1,
      y: bounds.minY + (bounds.height - boxSide) / 2,
      width: boxSide,
      height: boxSide
    )
    let boxPath = NSBezierPath(roundedRect: box, xRadius: 3, yRadius: 3)
    if state == .on {
      tuiGreen.setFill()
      boxPath.fill()
      let check = NSBezierPath()
      check.lineWidth = 1.6
      check.lineCapStyle = .round
      check.lineJoinStyle = .round
      OverlayTheme.titleOnAccent.setStroke()
      // Layer-backed drawing can flip Y; keep the check upright either way.
      let flipped = isFlipped || (NSGraphicsContext.current?.isFlipped ?? false)
      func cy(_ fromBottom: CGFloat) -> CGFloat {
        flipped ? box.maxY - fromBottom : box.minY + fromBottom
      }
      check.move(to: NSPoint(x: box.minX + 3.0, y: cy(7.2)))
      check.line(to: NSPoint(x: box.minX + 5.7, y: cy(3.6)))
      check.line(to: NSPoint(x: box.maxX - 2.8, y: cy(10.6)))
      check.stroke()
    } else {
      (tuiBackground.blended(withFraction: 0.18, of: .white) ?? tuiBackground).setFill()
      boxPath.fill()
      tuiText.withAlphaComponent(0.28).setStroke()
      boxPath.lineWidth = 1
      boxPath.stroke()
    }

    let font = self.font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize)
    let attrs: [NSAttributedString.Key: Any] = [
      .font: font,
      .foregroundColor: tuiText,
    ]
    let label = attributedTitle.length > 0
      ? attributedTitle
      : NSAttributedString(string: title, attributes: attrs)
    let h = ceil(label.size().height)
    label.draw(in: NSRect(
      x: box.maxX + 6,
      y: bounds.minY + (bounds.height - h) / 2,
      width: max(0, bounds.maxX - box.maxX - 8),
      height: h
    ))
  }
}

/// Dark popup body with an accent arrow badge. The opened menu stays native.
final class ThemePopUpButton: NSPopUpButton {
  override var focusRingType: NSFocusRingType {
    get { .none }
    set {}
  }

  override func becomeFirstResponder() -> Bool {
    let ok = super.becomeFirstResponder()
    needsDisplay = true
    return ok
  }

  override func resignFirstResponder() -> Bool {
    let ok = super.resignFirstResponder()
    needsDisplay = true
    return ok
  }

  override func selectItem(at index: Int) {
    super.selectItem(at: index)
    needsDisplay = true
  }

  override func draw(_ dirtyRect: NSRect) {
    let radius: CGFloat = 6
    let body = NSBezierPath(
      roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
      xRadius: radius,
      yRadius: radius
    )
    let fill = tuiBackground.blended(withFraction: 0.12, of: .white) ?? tuiBackground
    fill.setFill()
    body.fill()
    tuiText.withAlphaComponent(0.18).setStroke()
    body.lineWidth = 1
    body.stroke()

    let badgeSide = min(18, bounds.height - 6)
    let badge = NSRect(
      x: bounds.maxX - badgeSide - 4,
      y: bounds.minY + (bounds.height - badgeSide) / 2,
      width: badgeSide,
      height: badgeSide
    )
    let badgePath = NSBezierPath(roundedRect: badge, xRadius: 4, yRadius: 4)
    tuiGreen.setFill()
    badgePath.fill()
    drawPopupChevrons(in: badge, color: OverlayTheme.titleOnAccent)

    let font = self.font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize)
    let titleRect = NSRect(
      x: bounds.minX + 8,
      y: bounds.minY,
      width: max(0, badge.minX - bounds.minX - 12),
      height: bounds.height
    )
    let style = NSMutableParagraphStyle()
    style.alignment = .left
    style.lineBreakMode = .byTruncatingTail
    let attrs: [NSAttributedString.Key: Any] = [
      .font: font,
      .foregroundColor: tuiText,
      .paragraphStyle: style,
    ]
    let s = NSAttributedString(string: title, attributes: attrs)
    let h = ceil(s.size().height)
    s.draw(in: NSRect(
      x: titleRect.minX,
      y: titleRect.minY + (titleRect.height - h) / 2,
      width: titleRect.width,
      height: h
    ))
    drawSettingsFocusRing(for: self, in: bounds, radius: radius)
  }

  private func drawPopupChevrons(in rect: NSRect, color: NSColor) {
    color.setStroke()
    let path = NSBezierPath()
    path.lineWidth = 1.4
    path.lineCapStyle = .round
    path.lineJoinStyle = .round
    let cx = rect.midX
    let cy = rect.midY
    path.move(to: NSPoint(x: cx - 3.4, y: cy + 1.1))
    path.line(to: NSPoint(x: cx, y: cy + 3.8))
    path.line(to: NSPoint(x: cx + 3.4, y: cy + 1.1))
    path.move(to: NSPoint(x: cx - 3.4, y: cy - 1.1))
    path.line(to: NSPoint(x: cx, y: cy - 3.8))
    path.line(to: NSPoint(x: cx + 3.4, y: cy - 1.1))
    path.stroke()
  }
}

/// Threshold field whose focus ring uses the current accent.
final class ThemeTextField: NSTextField {
  override var focusRingType: NSFocusRingType {
    get { .none }
    set {}
  }

  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    drawSettingsFocusRing(for: self, in: bounds, radius: 4)
  }
}

/// Modal settings panel (dark TUI-adjacent chrome).
final class SettingsPanelController: NSWindowController, NSWindowDelegate, NSTextFieldDelegate {
  private var unitPop: ThemePopUpButton!
  private var modePop: ThemePopUpButton!
  private var fullSpeedLabel: NSTextField!
  private var hardLimitLabel: NSTextField!
  private var fullSpeedField: ThemeTextField!
  private var hardLimitField: ThemeTextField!
  private var fullHint: NSTextField!
  /// Text first shown in each threshold field, so an unedited Save keeps the stored °F.
  private var shownFullSpeedText = ""
  private var shownHardLimitText = ""
  /// Unit the threshold fields are currently shown in. Save converts from this unit.
  private var shownTempUnit: AppSettings.TempUnit = .fahrenheit
  private var loginCheck: ThemeChromeButton!
  private var saveButton: ThemeChromeButton!
  private var cancelButton: ThemeChromeButton!
  private var reportBugButton: ThemeChromeButton!
  private var trackingStatusLabel: NSTextField!
  private var trackingDetailLabel: NSTextField!
  private var trackingPathLabel: NSTextField!
  private var trackingPulse: NSView!
  private var trackingBox: NSView!
  private var trackingToggle: ThemeChromeButton!
  private var revealButton: ThemeChromeButton!
  private var statusTimer: Timer?
  private var onApply: (() -> Void)?
  private var updateButton: ThemeChromeButton!
  private var updateStatusLabel: NSTextField!

  convenience init(onApply: @escaping () -> Void) {
    #if PEKAFAN_SHIP
    let panelHeight: CGFloat = 310
    #else
    let panelHeight: CGFloat = 444
    #endif
    let panel = NSPanel(
      contentRect: NSRect(x: 0, y: 0, width: 420, height: panelHeight),
      styleMask: [.titled, .closable],
      backing: .buffered,
      defer: false
    )
    panel.title = "Pekafan Settings"
    panel.isFloatingPanel = true
    panel.level = .floating
    panel.backgroundColor = tuiBackground
    panel.isReleasedWhenClosed = false
    self.init(window: panel)
    self.onApply = onApply
    panel.delegate = self
    buildUI(in: panel)
  }

  deinit {
    statusTimer?.invalidate()
  }

  private func buildUI(in panel: NSPanel) {
    let root = NSView(frame: panel.contentView?.bounds ?? .zero)
    root.autoresizingMask = [.width, .height]
    root.wantsLayer = true
    root.layer?.backgroundColor = tuiBackground.cgColor
    root.layer?.masksToBounds = false
    panel.contentView = root

    func label(_ text: String, y: CGFloat) -> NSTextField {
      let l = NSTextField(labelWithString: text)
      l.textColor = tuiText
      l.font = NSFont.systemFont(ofSize: 13)
      l.frame = NSRect(x: 24, y: y, width: 160, height: 20)
      root.addSubview(l)
      return l
    }

    #if PEKAFAN_SHIP
    let yShift: CGFloat = 0
    #else
    let yShift: CGFloat = 44
    #endif

    #if !PEKAFAN_SHIP
    // --- Hardware tracking status + on/off ---
    let trackBox = NSView(frame: NSRect(x: 20, y: 300 + yShift, width: 380, height: 78))
    trackingBox = trackBox
    trackBox.wantsLayer = true
    trackBox.layer?.backgroundColor = tuiGreen.withAlphaComponent(0.08).cgColor
    trackBox.layer?.cornerRadius = 6
    trackBox.layer?.borderWidth = 1
    trackBox.layer?.borderColor = tuiGreen.withAlphaComponent(0.35).cgColor
    root.addSubview(trackBox)

    trackingPulse = NSView(frame: NSRect(x: 12, y: 54, width: 10, height: 10))
    trackingPulse.wantsLayer = true
    trackingPulse.layer?.cornerRadius = 5
    trackingPulse.layer?.backgroundColor = tuiGreen.cgColor
    trackBox.addSubview(trackingPulse)

    trackingStatusLabel = NSTextField(labelWithString: "Hardware tracking ACTIVE")
    trackingStatusLabel.textColor = tuiGreen
    trackingStatusLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
    trackingStatusLabel.frame = NSRect(x: 28, y: 50, width: 200, height: 18)
    trackBox.addSubview(trackingStatusLabel)

    trackingToggle = ThemeChromeButton(title: "Turn off", target: self, action: #selector(toggleTracking))
    trackingToggle.bezelStyle = .rounded
    trackingToggle.frame = NSRect(x: 248, y: 46, width: 120, height: 24)
    trackBox.addSubview(trackingToggle)

    trackingDetailLabel = NSTextField(wrappingLabelWithString: "")
    trackingDetailLabel.textColor = tuiText.withAlphaComponent(0.85)
    trackingDetailLabel.font = NSFont.systemFont(ofSize: 11)
    trackingDetailLabel.frame = NSRect(x: 12, y: 22, width: 356, height: 28)
    trackingDetailLabel.maximumNumberOfLines = 2
    trackBox.addSubview(trackingDetailLabel)

    trackingPathLabel = NSTextField(labelWithString: "")
    trackingPathLabel.textColor = tuiText.withAlphaComponent(0.5)
    trackingPathLabel.font = NSFont.monospacedSystemFont(ofSize: 9, weight: .regular)
    trackingPathLabel.frame = NSRect(x: 12, y: 6, width: 356, height: 14)
    trackingPathLabel.lineBreakMode = .byTruncatingMiddle
    trackBox.addSubview(trackingPathLabel)
    #endif

    _ = label("Fan control", y: 268 + yShift)
    modePop = ThemePopUpButton(frame: NSRect(x: 190, y: 264 + yShift, width: 200, height: 26), pullsDown: false)
    modePop.addItems(withTitles: ["Manual (sliders)", "Auto (thermal curve)"])
    modePop.selectItem(at: AppSettings.fanControlMode == .auto ? 1 : 0)
    root.addSubview(modePop)

    shownTempUnit = AppSettings.tempUnit
    let unitSuffix = shownTempUnit == .fahrenheit ? "°F" : "°C"
    fullSpeedLabel = label("Full speed (\(unitSuffix))", y: 232 + yShift)
    shownFullSpeedText = AppSettings.formatThreshold(AppSettings.fullSpeedF)
    fullSpeedField = ThemeTextField(string: shownFullSpeedText)
    fullSpeedField.frame = NSRect(x: 190, y: 230 + yShift, width: 80, height: 24)
    fullSpeedField.font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
    fullSpeedField.delegate = self
    root.addSubview(fullSpeedField)
    fullHint = NSTextField(labelWithString: "100% at this \(unitSuffix)")
    fullHint.textColor = tuiText.withAlphaComponent(0.5)
    fullHint.font = NSFont.systemFont(ofSize: 11)
    fullHint.frame = NSRect(x: 280, y: 232 + yShift, width: 120, height: 18)
    root.addSubview(fullHint)

    hardLimitLabel = label("Hard limit (\(unitSuffix))", y: 196 + yShift)
    shownHardLimitText = AppSettings.formatThreshold(AppSettings.hardLimitF)
    hardLimitField = ThemeTextField(string: shownHardLimitText)
    hardLimitField.frame = NSRect(x: 190, y: 194 + yShift, width: 80, height: 24)
    hardLimitField.font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
    hardLimitField.delegate = self
    root.addSubview(hardLimitField)
    let hardHint = NSTextField(labelWithString: "force 100% + alert")
    hardHint.textColor = tuiText.withAlphaComponent(0.5)
    hardHint.font = NSFont.systemFont(ofSize: 11)
    hardHint.frame = NSRect(x: 280, y: 196 + yShift, width: 130, height: 18)
    root.addSubview(hardHint)

    _ = label("Temperature unit", y: 160 + yShift)
    unitPop = ThemePopUpButton(frame: NSRect(x: 190, y: 156 + yShift, width: 200, height: 26), pullsDown: false)
    unitPop.addItems(withTitles: ["Fahrenheit (°F)", "Celsius (°C)"])
    unitPop.selectItem(at: AppSettings.tempUnit == .fahrenheit ? 0 : 1)
    unitPop.target = self
    unitPop.action = #selector(unitChanged)
    root.addSubview(unitPop)

    loginCheck = ThemeChromeButton(
      checkboxWithTitle: "Open at login (menu bar)",
      target: nil,
      action: nil
    )
    loginCheck.frame = NSRect(x: 24, y: 118 + yShift, width: 280, height: 22)
    loginCheck.state = AppSettings.openAtLogin ? .on : .off
    loginCheck.themeCheckbox = true
    applyLoginCheckChrome()
    root.addSubview(loginCheck)

    #if !PEKAFAN_SHIP
    revealButton = ThemeChromeButton(title: "Show training folder", target: self, action: #selector(revealTrainingFolder))
    revealButton.bezelStyle = .rounded
    revealButton.frame = NSRect(x: 24, y: 112, width: 160, height: 28)
    root.addSubview(revealButton)
    #endif

    #if PEKAFAN_SHIP
    let buttonY: CGFloat = 72
    #else
    let buttonY: CGFloat = 68
    #endif
    saveButton = ThemeChromeButton(title: "Save", target: self, action: #selector(saveClicked))
    saveButton.bezelStyle = .rounded
    saveButton.accentFill = true
    saveButton.frame = NSRect(x: 300, y: buttonY, width: 90, height: 28)
    saveButton.keyEquivalent = "\r"
    root.addSubview(saveButton)

    cancelButton = ThemeChromeButton(title: "Cancel", target: self, action: #selector(cancelClicked))
    cancelButton.bezelStyle = .rounded
    cancelButton.frame = NSRect(x: 200, y: buttonY, width: 90, height: 28)
    cancelButton.keyEquivalent = "\u{1b}"
    root.addSubview(cancelButton)

    reportBugButton = ThemeChromeButton(title: "Report a bug", target: self, action: #selector(reportBugClicked))
    reportBugButton.bezelStyle = .rounded
    reportBugButton.frame = NSRect(x: 24, y: buttonY, width: 120, height: 28)
    root.addSubview(reportBugButton)

    updateButton = ThemeChromeButton(title: "Check for Updates", target: self, action: #selector(updateClicked))
    updateButton.bezelStyle = .rounded
    updateButton.frame = NSRect(x: 24, y: 24, width: 170, height: 28)
    root.addSubview(updateButton)

    updateStatusLabel = NSTextField(wrappingLabelWithString: "")
    updateStatusLabel.textColor = tuiText.withAlphaComponent(0.75)
    updateStatusLabel.font = NSFont.systemFont(ofSize: 11)
    updateStatusLabel.frame = NSRect(x: 204, y: 24, width: 192, height: 28)
    updateStatusLabel.maximumNumberOfLines = 2
    updateStatusLabel.lineBreakMode = .byTruncatingTail
    updateStatusLabel.cell?.truncatesLastVisibleLine = true
    root.addSubview(updateStatusLabel)

    applyUpdateState(UpdateManager.shared.state)

    #if !PEKAFAN_SHIP
    refreshTrackingStatus()
    #endif
  }

  /// Live Sparkle status from `UpdateManager` (init + AppDelegate callback).
  func applyUpdateState(_ state: UpdateManager.State) {
    guard updateButton != nil, updateStatusLabel != nil else { return }
    updateStatusLabel.toolTip = nil
    updateButton.frame = NSRect(x: 24, y: 24, width: 170, height: 28)
    updateStatusLabel.frame = NSRect(x: 204, y: 24, width: 192, height: 28)

    switch state {
    case .updateAvailable(let v):
      updateButton.title = "Update to v\(v)"
      updateButton.isEnabled = true
      applyUpdateButtonChrome(filled: true)
      updateStatusLabel.stringValue = ""
      updateStatusLabel.textColor = tuiText.withAlphaComponent(0.75)
    case .checking:
      updateButton.title = "Check for Updates"
      updateButton.isEnabled = false
      applyUpdateButtonChrome(filled: false)
      updateStatusLabel.stringValue = "Checking…"
      updateStatusLabel.textColor = tuiText.withAlphaComponent(0.75)
    case .downloading(let progress):
      updateButton.title = "Check for Updates"
      updateButton.isEnabled = false
      applyUpdateButtonChrome(filled: false)
      if let progress {
        updateStatusLabel.stringValue = "Downloading… \(Int((progress * 100).rounded()))%"
      } else {
        updateStatusLabel.stringValue = "Downloading…"
      }
      updateStatusLabel.textColor = tuiText.withAlphaComponent(0.75)
    case .extracting(let progress):
      updateButton.title = "Check for Updates"
      updateButton.isEnabled = false
      applyUpdateButtonChrome(filled: false)
      if let progress {
        updateStatusLabel.stringValue = "Extracting… \(Int((progress * 100).rounded()))%"
      } else {
        updateStatusLabel.stringValue = "Extracting…"
      }
      updateStatusLabel.textColor = tuiText.withAlphaComponent(0.75)
    case .installing:
      updateButton.title = "Check for Updates"
      updateButton.isEnabled = false
      applyUpdateButtonChrome(filled: false)
      updateStatusLabel.stringValue = "Installing…"
      updateStatusLabel.textColor = tuiText.withAlphaComponent(0.75)
    case .upToDate:
      let version = Self.installedVersionString()
      let title = version.isEmpty ? "Up to date" : "Up to date (v\(version))"
      updateButton.title = title
      updateButton.isEnabled = true
      applyUpdateButtonChrome(filled: false)
      let font = updateButton.font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize)
      let textWidth = ceil((title as NSString).size(withAttributes: [.font: font]).width)
      let width = max(CGFloat(170), textWidth + 24)
      updateButton.frame = NSRect(x: 24, y: 24, width: width, height: 28)
      let labelX = 24 + width + 10
      updateStatusLabel.frame = NSRect(x: labelX, y: 24, width: max(0, 396 - labelX), height: 28)
      updateStatusLabel.stringValue = ""
      updateStatusLabel.textColor = tuiText.withAlphaComponent(0.75)
    case .checkFailed(let msg):
      updateButton.title = "Check for Updates"
      updateButton.isEnabled = true
      applyUpdateButtonChrome(filled: false)
      updateStatusLabel.stringValue = "Couldn't check for updates"
      updateStatusLabel.textColor = NSColor.systemOrange
      updateStatusLabel.toolTip = msg
    case .error(let msg):
      updateButton.title = "Check for Updates"
      updateButton.isEnabled = true
      applyUpdateButtonChrome(filled: false)
      updateStatusLabel.stringValue = msg
      updateStatusLabel.textColor = NSColor.systemOrange
      updateStatusLabel.toolTip = msg
    case .idle:
      updateButton.title = "Check for Updates"
      updateButton.isEnabled = true
      applyUpdateButtonChrome(filled: false)
      updateStatusLabel.stringValue = ""
      updateStatusLabel.textColor = tuiText.withAlphaComponent(0.75)
    }
  }

  /// Recolor accents that were captured when the panel was built.
  func applyTheme() {
    applyLoginCheckChrome()
    saveButton?.needsDisplay = true
    modePop?.needsDisplay = true
    unitPop?.needsDisplay = true
    loginCheck?.needsDisplay = true
    fullSpeedField?.needsDisplay = true
    hardLimitField?.needsDisplay = true
    cancelButton?.needsDisplay = true
    reportBugButton?.needsDisplay = true
    #if !PEKAFAN_SHIP
    trackingToggle?.needsDisplay = true
    revealButton?.needsDisplay = true
    refreshTrackingStatus()
    #endif
    applyUpdateState(UpdateManager.shared.state)
    window?.contentView?.needsDisplay = true
  }

  private func applyLoginCheckChrome() {
    guard let loginCheck else { return }
    let font = loginCheck.font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize)
    loginCheck.attributedTitle = NSAttributedString(
      string: "Open at login (menu bar)",
      attributes: [
        .font: font,
        .foregroundColor: tuiText,
      ]
    )
    loginCheck.contentTintColor = tuiGreen
  }

  /// Installed app version from the bundle (`CFBundleShortVersionString`, else `CFBundleVersion`).
  private static func installedVersionString() -> String {
    let info = Bundle.main.infoDictionary
    let raw = (info?["CFBundleShortVersionString"] as? String)
      ?? (info?["CFBundleVersion"] as? String)
      ?? ""
    return raw.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// Filled accent when an update is ready; otherwise a normal rounded button.
  private func applyUpdateButtonChrome(filled: Bool) {
    let font = updateButton.font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize)
    updateButton.accentFill = filled
    if filled {
      updateButton.attributedTitle = NSAttributedString(
        string: updateButton.title,
        attributes: [
          .font: font,
          .foregroundColor: OverlayTheme.titleOnAccent,
        ]
      )
    } else {
      updateButton.attributedTitle = NSAttributedString(
        string: updateButton.title,
        attributes: [
          .font: font,
          .foregroundColor: NSColor.controlTextColor,
        ]
      )
    }
    updateButton.needsDisplay = true
  }

  @objc private func updateClicked() {
    if case .updateAvailable = UpdateManager.shared.state {
      UpdateManager.shared.installPendingUpdate()
    } else {
      UpdateManager.shared.checkManually(window: window)
    }
  }

  private func startStatusTimer() {
    statusTimer?.invalidate()
    statusTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
      self?.refreshTrackingStatus()
    }
    if let statusTimer {
      RunLoop.main.add(statusTimer, forMode: .common)
    }
  }

  private func refreshTrackingStatus() {
    #if PEKAFAN_SHIP
    return
    #else
    let s = MetricsLogger.trackingStatus()
    trackingStatusLabel.stringValue = s.active
      ? "Hardware tracking ACTIVE"
      : "Hardware tracking OFF"
    trackingStatusLabel.textColor = s.active ? tuiGreen : NSColor.systemOrange

    let ago: String = {
      guard let last = s.lastAt else { return "waiting for first sample…" }
      let sec = max(0, Int(Date().timeIntervalSince(last)))
      if sec <= 1 { return "last sample just now" }
      return "last sample \(sec)s ago"
    }()
    if s.active {
      trackingDetailLabel.stringValue =
        "Recording every tick: PMU package temps, fans, CPU/GPU load & power, battery, fan commands.  \(s.samples) total samples · \(ago)"
    } else {
      trackingDetailLabel.stringValue =
        "Paused. \(s.samples) saved samples stay in the training file. \(ago)"
    }
    trackingPathLabel.stringValue = "~/Library/Logs/Pekafan/thermal_samples.jsonl"
    trackingToggle.title = s.active ? "Turn off" : "Turn on"

    let fresh = s.lastAt.map { Date().timeIntervalSince($0) < 2.5 } ?? false
    let accent = s.active ? tuiGreen : NSColor.systemOrange
    trackingPulse.layer?.backgroundColor = (s.active && fresh)
      ? tuiGreen.cgColor
      : accent.withAlphaComponent(0.35).cgColor
    trackingPulse.alphaValue = (s.active && fresh) ? 1 : 0.55
    trackingBox.layer?.borderColor = accent.withAlphaComponent(0.35).cgColor
    trackingBox.layer?.backgroundColor = accent.withAlphaComponent(0.08).cgColor
    #endif
  }

  @objc private func toggleTracking() {
    MetricsLogger.setTrackingEnabled(!AppSettings.hardwareTrackingEnabled)
    refreshTrackingStatus()
  }

  @objc private func revealTrainingFolder() {
    let dir = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Logs/Pekafan", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    NSWorkspace.shared.open(dir)
  }

  @objc private func unitChanged() {
    let newUnit: AppSettings.TempUnit = unitPop.indexOfSelectedItem == 0 ? .fahrenheit : .celsius
    guard newUnit != shownTempUnit else { return }
    let unitSuffix = newUnit == .fahrenheit ? "°F" : "°C"
    fullSpeedLabel.stringValue = "Full speed (\(unitSuffix))"
    hardLimitLabel.stringValue = "Hard limit (\(unitSuffix))"
    fullHint.stringValue = "100% at this \(unitSuffix)"
    convertThresholdField(
      fullSpeedField,
      shownText: &shownFullSpeedText,
      storedF: AppSettings.fullSpeedF,
      to: newUnit
    )
    convertThresholdField(
      hardLimitField,
      shownText: &shownHardLimitText,
      storedF: AppSettings.hardLimitF,
      to: newUnit
    )
    shownTempUnit = newUnit
  }

  /// Unedited fields recompute from stored °F so switching units cannot drift.
  /// Edited fields convert the typed number. Shown text always becomes the stored
  /// value in the new unit, so Save still treats a converted edit as edited.
  private func convertThresholdField(
    _ field: NSTextField,
    shownText: inout String,
    storedF: Double,
    to newUnit: AppSettings.TempUnit
  ) {
    let text = field.stringValue.trimmingCharacters(in: .whitespaces)
    let edited = text != shownText.trimmingCharacters(in: .whitespaces)
    let storedText = AppSettings.formatThreshold(storedF, unit: newUnit)
    if !edited {
      shownText = storedText
      field.stringValue = storedText
      return
    }
    shownText = storedText
    guard let typed = Double(text) else { return }
    let typedF = shownTempUnit == .celsius ? fahrenheit(fromCelsius: typed) : typed
    field.stringValue = AppSettings.formatThreshold(typedF, unit: newUnit)
  }

  @objc private func saveClicked() {
    AppSettings.tempUnit = unitPop.indexOfSelectedItem == 0 ? .fahrenheit : .celsius
    AppSettings.fanControlMode = modePop.indexOfSelectedItem == 1 ? .auto : .manual
    let fullText = fullSpeedField.stringValue.trimmingCharacters(in: .whitespaces)
    if fullText != shownFullSpeedText.trimmingCharacters(in: .whitespaces),
       let full = Double(fullText) {
      let fullF = shownTempUnit == .celsius ? fahrenheit(fromCelsius: full) : full
      AppSettings.fullSpeedF = fullF
    }
    let hardText = hardLimitField.stringValue.trimmingCharacters(in: .whitespaces)
    if hardText != shownHardLimitText.trimmingCharacters(in: .whitespaces),
       let hard = Double(hardText) {
      let hardF = shownTempUnit == .celsius ? fahrenheit(fromCelsius: hard) : hard
      AppSettings.hardLimitF = max(hardF, AppSettings.fullSpeedF + 1)
    }
    let wantLogin = loginCheck.state == .on
    if wantLogin != AppSettings.openAtLogin {
      AppSettings.openAtLogin = wantLogin
    }
    onApply?()
    window?.close()
  }

  @objc private func cancelClicked() {
    window?.close()
  }

  @objc private func reportBugClicked() {
    NSWorkspace.shared.open(AppMenu.reportBugURL)
  }

  func windowWillClose(_ notification: Notification) {
    statusTimer?.invalidate()
    statusTimer = nil
  }

  func windowDidBecomeKey(_ notification: Notification) {
    window?.contentView?.needsDisplay = true
  }

  func windowDidResignKey(_ notification: Notification) {
    window?.contentView?.needsDisplay = true
  }

  func controlTextDidBeginEditing(_ obj: Notification) {
    (obj.object as? NSView)?.needsDisplay = true
  }

  func controlTextDidEndEditing(_ obj: Notification) {
    (obj.object as? NSView)?.needsDisplay = true
  }

  func show(relativeTo window: NSWindow?) {
    #if !PEKAFAN_SHIP
    refreshTrackingStatus()
    startStatusTimer()
    #endif
    applyTheme()
    if let window {
      self.window?.center()
      window.addChildWindow(self.window!, ordered: .above)
      self.window?.makeKeyAndOrderFront(nil)
    } else {
      self.window?.center()
      self.window?.makeKeyAndOrderFront(nil)
    }
    NSApp.activate(ignoringOtherApps: true)
  }
}
