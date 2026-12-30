import AppKit
import Darwin

/// Amber accent for the RAM title-row toggle (reads as a button, not TUI text).
let buttonAmber = NSColor(srgbRed: 225 / 255, green: 190 / 255, blue: 30 / 255, alpha: 1)

/// Process + memory ranking for the RAM panel SHOW list.
enum RamMemory {
  struct ProcInfo {
    var pid: pid_t
    var ppid: pid_t
    var uid: uid_t
    var path: String
    var name: String { (path as NSString).lastPathComponent }
  }

  struct AppEntry {
    var name: String
    var bytes: UInt64
    var percent: Double
  }

  /// All processes via sysctl, with full executable paths.
  static func allProcesses() -> [ProcInfo] {
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
    var size = 0
    guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else { return [] }
    let count = size / MemoryLayout<kinfo_proc>.stride + 16
    var procs = [kinfo_proc](repeating: kinfo_proc(), count: count)
    size = count * MemoryLayout<kinfo_proc>.stride
    guard sysctl(&mib, 4, &procs, &size, nil, 0) == 0 else { return [] }
    let n = size / MemoryLayout<kinfo_proc>.stride
    var out: [ProcInfo] = []
    out.reserveCapacity(n)
    var buf = [CChar](repeating: 0, count: Int(4 * MAXPATHLEN))
    for i in 0..<n {
      let p = procs[i]
      let pid = p.kp_proc.p_pid
      guard pid > 0 else { continue }
      let len = proc_pidpath(pid, &buf, UInt32(buf.count))
      let path = len > 0 ? String(cString: buf) : ""
      out.append(ProcInfo(pid: pid, ppid: p.kp_eproc.e_ppid, uid: p.kp_eproc.e_ucred.cr_uid, path: path))
    }
    return out
  }

  /// Top apps by physical footprint, helpers rolled into their parent `.app`.
  static func topApps(limit: Int = 15) -> [AppEntry] {
    let total = max(ProcessInfo.processInfo.physicalMemory, 1)
    let me = ProcessInfo.processInfo.processIdentifier
    let apps = NSWorkspace.shared.runningApplications
    var bundles: [(path: String, name: String)] = []
    bundles.reserveCapacity(apps.count)
    for app in apps {
      guard let url = app.bundleURL else { continue }
      let name = app.localizedName
        ?? (url.deletingPathExtension().lastPathComponent)
      // Skip Helper/XPC app registrations so they roll into the parent .app.
      if name.localizedCaseInsensitiveContains("Helper") { continue }
      if url.path.localizedCaseInsensitiveContains("/Helpers/") { continue }
      bundles.append((url.path, name))
    }
    // Longest path first so nested helpers match the tightest parent.
    bundles.sort { $0.path.count > $1.path.count }

    struct Row {
      var pid: pid_t
      var ppid: pid_t
      var name: String
      var bytes: UInt64
    }
    var rows: [Row] = []
    rows.reserveCapacity(256)
    for p in allProcesses() {
      guard p.pid != me else { continue }
      let bytes = memoryBytes(pid: p.pid)
      guard bytes > 0 else { continue }
      let name = groupName(path: p.path, basename: p.name, bundles: bundles)
      rows.append(Row(pid: p.pid, ppid: p.ppid, name: name, bytes: bytes))
    }

    // Fold WebKit/XPC-style names into their parent app when we know it.
    var nameByPid: [pid_t: String] = [:]
    var ppidByPid: [pid_t: pid_t] = [:]
    for r in rows {
      nameByPid[r.pid] = r.name
      ppidByPid[r.pid] = r.ppid
    }
    for i in rows.indices where shouldFoldIntoParent(rows[i].name) {
      var pid = rows[i].ppid
      for _ in 0..<8 {
        guard let parentName = nameByPid[pid] else { break }
        if !shouldFoldIntoParent(parentName) {
          rows[i].name = parentName
          break
        }
        guard let next = ppidByPid[pid], next > 0, next != pid else { break }
        pid = next
      }
    }

    var byName: [String: UInt64] = [:]
    for r in rows {
      byName[r.name, default: 0] += r.bytes
    }

    return byName
      .map { AppEntry(name: $0.key, bytes: $0.value, percent: Double($0.value) / Double(total) * 100) }
      .sorted { $0.bytes > $1.bytes }
      .prefix(limit)
      .map { $0 }
  }

  private static func shouldFoldIntoParent(_ name: String) -> Bool {
    if name.hasPrefix("com.apple.WebKit") { return true }
    if name.hasPrefix("com.apple.") && name.contains("XPC") { return true }
    return false
  }

  private static func memoryBytes(pid: pid_t) -> UInt64 {
    var info = rusage_info_v4()
    let rc = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
        proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
      }
    }
    if rc == 0, info.ri_phys_footprint > 0 {
      return info.ri_phys_footprint
    }
    var ti = proc_taskinfo()
    let sz = Int32(MemoryLayout<proc_taskinfo>.stride)
    guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &ti, sz) == sz else { return 0 }
    return ti.pti_resident_size
  }

  private static func groupName(
    path: String,
    basename: String,
    bundles: [(path: String, name: String)]
  ) -> String {
    if !path.isEmpty {
      for b in bundles where path.hasPrefix(b.path + "/") || path == b.path {
        return b.name
      }
      // Walk real ".app/" bundle segments (not the ".app" inside ".apple").
      var best: String?
      var search = path.startIndex
      while let r = path.range(of: ".app/", options: [], range: search..<path.endIndex) {
        let appEnd = path.index(r.upperBound, offsetBy: -1) // points at trailing '/'
        let appPath = String(path[path.startIndex..<appEnd])
        let leaf = ((appPath as NSString).lastPathComponent as NSString).deletingPathExtension
        if !leaf.localizedCaseInsensitiveContains("Helper") {
          best = leaf
        } else if best == nil {
          best = stripHelperSuffix(leaf)
        }
        search = r.upperBound
      }
      if let best { return best }
    }
    return stripHelperSuffix(basename.isEmpty ? "Unknown" : basename)
  }

  private static func stripHelperSuffix(_ name: String) -> String {
    // "Foo Helper (Renderer)", "Foo Helper: shared-process", "Foo Helper"
    let markers = [" Helper (", " Helper(", " Helper:", " Helper"]
    for m in markers {
      if let r = name.range(of: m, options: .caseInsensitive) {
        let base = String(name[..<r.lowerBound])
        return base.isEmpty ? name : base
      }
    }
    return name
  }

  static func formatBytes(_ bytes: UInt64) -> String {
    let gb = Double(bytes) / 1_073_741_824
    if gb >= 1 {
      return String(format: "%.2f GB", gb)
    }
    let mb = Double(bytes) / 1_048_576
    if mb >= 10 {
      return String(format: "%.0f MB", mb)
    }
    return String(format: "%.1f MB", mb)
  }
}

/// Text button ("SHOW" / "HIDE") in a small rounded box on the RAM title row.
final class RamToggleButton: NSView {
  var onClick: (() -> Void)?
  var label = "SHOW" { didSet { needsDisplay = true } }
  var font: NSFont = .monospacedSystemFont(ofSize: 12, weight: .regular)
  var baselineOffset: CGFloat = 3
  var cellW: CGFloat = 7
  private var hovered = false { didSet { needsDisplay = true } }
  private var tracking: NSTrackingArea?

  /// Width in terminal cells: 1 pad + text + 1 pad.
  var widthInCells: Int { label.count + 2 }

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = false
    autoresizingMask = []
    toolTip = "Show top memory apps (m)"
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
    guard let ctx = NSGraphicsContext.current?.cgContext else { return }
    tuiBackground.setFill()
    bounds.fill()

    let accent = buttonAmber
    let box = bounds.insetBy(dx: 0.5, dy: 0.5)
    let path = NSBezierPath(roundedRect: box, xRadius: 3, yRadius: 3)
    path.lineWidth = 1
    if hovered {
      accent.setFill()
      path.fill()
    } else {
      accent.setStroke()
      path.stroke()
    }

    let textColor: NSColor = hovered ? .black : accent
    let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: textColor]
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: label, attributes: attrs))
    ctx.saveGState()
    ctx.textMatrix = .identity
    ctx.textPosition = CGPoint(x: bounds.minX + cellW, y: bounds.minY + baselineOffset)
    CTLineDraw(line, ctx)
    ctx.restoreGState()
  }
}

/// Covers the RAM graph cells with a top-apps memory list.
/// Drag or click to select; ⌘C copies the selection.
final class RamAppsListView: NSView {
  private struct Caret: Equatable {
    var row: Int
    var col: Int
  }

  private struct Line {
    var text: String
    var baseline: CGFloat
  }

  var entries: [RamMemory.AppEntry] = [] {
    didSet { needsDisplay = true }
  }
  var font: NSFont = .monospacedSystemFont(ofSize: 12, weight: .regular)
  var baselineOffset: CGFloat = 3
  var cellH: CGFloat = 16
  var cellW: CGFloat = 7

  private var anchor = Caret(row: 0, col: 0)
  private var head = Caret(row: 0, col: 0)
  private var downCaret = Caret(row: 0, col: 0)
  private var hasSelection = false
  private var dragMoved = false

  override init(frame: NSRect) {
    super.init(frame: frame)
    // Layer-backed clipping is required — clipsToBounds alone does not clip
    // Core Text text on a non-layer NSView, which is what caused the leak.
    wantsLayer = true
    layer?.backgroundColor = tuiBackground.cgColor
    clipsToBounds = true
    autoresizingMask = []
    isHidden = true
  }

  required init?(coder: NSCoder) { fatalError() }

  override func hitTest(_ point: NSPoint) -> NSView? {
    // `point` is in the superview. bounds is local, so compare against frame.
    guard !isHidden, let superview, frame.contains(point) else { return nil }
    return bounds.contains(convert(point, from: superview)) ? self : nil
  }

  override func resetCursorRects() {
    addCursorRect(bounds, cursor: .iBeam)
  }

  func clearSelection() {
    guard hasSelection else { return }
    hasSelection = false
    needsDisplay = true
  }

  override func mouseDown(with event: NSEvent) {
    let lines = layoutLines()
    let caret = caret(at: convert(event.locationInWindow, from: nil))
    downCaret = caret
    if lines.indices.contains(caret.row) {
      anchor = Caret(row: caret.row, col: 0)
      head = Caret(row: caret.row, col: lines[caret.row].text.count)
    } else {
      anchor = caret
      head = caret
    }
    dragMoved = false
    hasSelection = true
    needsDisplay = true
  }

  override func mouseDragged(with event: NSEvent) {
    dragMoved = true
    anchor = downCaret
    head = caret(at: convert(event.locationInWindow, from: nil))
    needsDisplay = true
  }

  override func mouseUp(with event: NSEvent) {
    let lines = layoutLines()
    guard lines.indices.contains(anchor.row) else { return }
    if event.clickCount >= 2 {
      selectWord(in: lines, row: anchor.row, col: anchor.col)
    } else if !dragMoved {
      anchor = Caret(row: anchor.row, col: 0)
      head = Caret(row: anchor.row, col: lines[anchor.row].text.count)
    }
    hasSelection = true
    needsDisplay = true
  }

  override func rightMouseDown(with event: NSEvent) {
    let lines = layoutLines()
    let caret = caret(at: convert(event.locationInWindow, from: nil))
    if !selectionContains(caret) {
      if lines.indices.contains(caret.row) {
        anchor = Caret(row: caret.row, col: 0)
        head = Caret(row: caret.row, col: lines[caret.row].text.count)
        hasSelection = true
        needsDisplay = true
      }
    }
    let menu = NSMenu()
    menu.addItem(withTitle: "Copy", action: #selector(copy(_:)), keyEquivalent: "")
    NSMenu.popUpContextMenu(menu, with: event, for: self)
  }

  /// Puts the selection on the pasteboard. False when nothing is selected.
  @discardableResult
  func copySelectionIfAny() -> Bool {
    let text = selectedText()
    guard !text.isEmpty else { return false }
    let pb = NSPasteboard.general
    pb.clearContents()
    pb.setString(text, forType: .string)
    return true
  }

  @objc func copy(_ sender: Any?) {
    _ = copySelectionIfAny()
  }

  func selectAllRows() {
    let lines = layoutLines()
    guard let last = lines.indices.last else { return }
    anchor = Caret(row: 0, col: 0)
    head = Caret(row: last, col: lines[last].text.count)
    hasSelection = true
    needsDisplay = true
  }

  override func draw(_ dirtyRect: NSRect) {
    layer?.backgroundColor = tuiBackground.cgColor
    tuiBackground.setFill()
    bounds.fill()
    guard let ctx = NSGraphicsContext.current?.cgContext else { return }

    let lines = layoutLines()
    guard !lines.isEmpty else { return }
    let h = max(cellH, 1)
    let w = max(cellW, 1)
    let originX = bounds.minX + w

    ctx.saveGState()
    ctx.clip(to: bounds)
    ctx.textMatrix = .identity
    let base: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: tuiGreen]
    for (i, line) in lines.enumerated() {
      let y = bounds.maxY - CGFloat(i + 1) * h
      if let span = selectedColumns(row: i, count: line.text.count) {
        tuiGreen.setFill()
        NSRect(
          x: originX + CGFloat(span.lowerBound) * w,
          y: y,
          width: CGFloat(span.count) * w,
          height: h
        ).fill()
      }
      let attr = NSMutableAttributedString(string: line.text, attributes: base)
      if let span = selectedColumns(row: i, count: line.text.count), !span.isEmpty {
        attr.addAttribute(
          .foregroundColor,
          value: tuiBackground,
          range: NSRange(location: span.lowerBound, length: span.count)
        )
      }
      let ct = CTLineCreateWithAttributedString(attr)
      ctx.textPosition = CGPoint(x: originX, y: line.baseline)
      CTLineDraw(ct, ctx)
    }
    ctx.restoreGState()
  }

  /// Same strings the view draws, so a click lands on the glyph under the pointer.
  private func layoutLines() -> [Line] {
    let h = max(cellH, 1)
    let w = max(cellW, 1)
    let rows = max(Int(floor(bounds.height / h)) - 2, 0)
    let cols = max(Int(floor(bounds.width / w)) - 2, 0)
    let count = min(entries.count, rows, 15)
    guard count > 0, cols > 10 else { return [] }

    let sizeW = 8
    let pctW = 5
    let nameW = max(cols - sizeW - pctW - 2, 4)
    let maxTextW = CGFloat(cols) * w
    let measure: [NSAttributedString.Key: Any] = [.font: font]

    var lines: [Line] = []
    for i in 0..<count {
      let e = entries[i]
      let size = fit(RamMemory.formatBytes(e.bytes), width: sizeW, right: true)
      let pct = fit(String(format: "%4.1f%%", e.percent), width: pctW, right: true)
      var shrink = nameW
      var lineText = "\(fit(e.name, width: shrink)) \(size) \(pct)"
      var textW = width(of: lineText, attrs: measure)
      while textW > maxTextW, shrink > 4 {
        shrink -= 1
        lineText = "\(fit(e.name, width: shrink)) \(size) \(pct)"
        textW = width(of: lineText, attrs: measure)
      }
      let baseline = bounds.maxY - CGFloat(i + 1) * h + baselineOffset
      guard baseline >= h * 0.25, baseline < bounds.maxY else { continue }
      lines.append(Line(text: lineText, baseline: baseline))
    }
    return lines
  }

  private func width(of text: String, attrs: [NSAttributedString.Key: Any]) -> CGFloat {
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
    return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
  }

  private func caret(at point: NSPoint) -> Caret {
    let lines = layoutLines()
    guard !lines.isEmpty else { return Caret(row: 0, col: 0) }
    let h = max(cellH, 1)
    let w = max(cellW, 1)
    let originX = bounds.minX + w
    let row = min(max(Int(floor((bounds.maxY - point.y) / h)), 0), lines.count - 1)
    let col = min(max(Int(((point.x - originX) / w).rounded()), 0), lines[row].text.count)
    return Caret(row: row, col: col)
  }

  private func orderedEnds() -> (Caret, Caret) {
    if anchor.row < head.row || (anchor.row == head.row && anchor.col <= head.col) {
      return (anchor, head)
    }
    return (head, anchor)
  }

  private func selectedColumns(row: Int, count: Int) -> Range<Int>? {
    guard hasSelection, count > 0 else { return nil }
    let (start, end) = orderedEnds()
    guard row >= start.row, row <= end.row else { return nil }
    let lo = row == start.row ? min(start.col, count) : 0
    let hi = row == end.row ? min(end.col, count) : count
    guard lo < hi else { return nil }
    return lo..<hi
  }

  private func selectionContains(_ caret: Caret) -> Bool {
    selectedColumns(row: caret.row, count: Int.max) != nil
      && caret.col >= (selectedColumns(row: caret.row, count: Int.max)?.lowerBound ?? 0)
      && caret.col < (selectedColumns(row: caret.row, count: Int.max)?.upperBound ?? 0)
  }

  private func selectWord(in lines: [Line], row: Int, col: Int) {
    let text = lines[row].text
    guard !text.isEmpty else { return }
    let chars = Array(text)
    var i = min(max(col, 0), chars.count - 1)
    if chars[i] == " ", i > 0 { i -= 1 }
    var lo = i
    var hi = i + 1
    while lo > 0, chars[lo - 1] != " " { lo -= 1 }
    while hi < chars.count, chars[hi] != " " { hi += 1 }
    anchor = Caret(row: row, col: lo)
    head = Caret(row: row, col: hi)
  }

  private func selectedText() -> String {
    let lines = layoutLines()
    guard hasSelection, !lines.isEmpty else { return "" }
    let (start, end) = orderedEnds()
    var rows: [String] = []
    for row in start.row...end.row where lines.indices.contains(row) {
      guard let span = selectedColumns(row: row, count: lines[row].text.count) else { continue }
      let s = lines[row].text
      let a = s.index(s.startIndex, offsetBy: span.lowerBound)
      let b = s.index(s.startIndex, offsetBy: span.upperBound)
      rows.append(String(s[a..<b]).trimmingCharacters(in: .whitespaces))
    }
    return rows.filter { !$0.isEmpty }.joined(separator: "\n")
  }

  private func fit(_ s: String, width: Int, right: Bool = false) -> String {
    if width <= 0 { return "" }
    if s.count == width { return s }
    if s.count < width {
      let pad = String(repeating: " ", count: width - s.count)
      return right ? pad + s : s + pad
    }
    if width == 1 { return String(s.prefix(1)) }
    // ASCII ellipsis — one cell wide in SF Mono / Menlo.
    return String(s.prefix(width - 1)) + "."
  }
}
