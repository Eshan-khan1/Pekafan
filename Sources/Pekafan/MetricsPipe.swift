import Foundation
import os.log

private let log = Logger(subsystem: "com.local.pekafan", category: "Metrics")

struct FanReading: Equatable {
  var name: String
  var rpm: Int
  var maxRpm: Int
}

struct LiveMetrics: Equatable {
  var fans: [FanReading] = []
  /// macmon CPU/GPU averages (kept for reference; UI uses package probes).
  var cpuTemp: Double = 0
  var gpuTemp: Double = 0
  /// PMU TP*s / TP*g package probes (°C), filled by TempProbe.
  var packageS: Double = 0
  var packageG: Double = 0
  /// Battery pack temperature (°C) from gas-gauge sensors.
  var batteryTemp: Double = 0
  /// Display-only die-sensor average when package `PMU TP*s/g` are absent.
  var dieFallbackTemp: Double = 0
  /// Display-only average of other real non-calibration IOHID sensors.
  var otherFallbackTemp: Double = 0
  var cpuPower: Double = 0
  var gpuPower: Double = 0
  var anePower: Double = 0
  var allPower: Double = 0
  var sysPower: Double = 0
  /// 0…1 from macmon10 `cpu_usage_pct` (already a fraction).
  var cpuUsage: Double = 0
  /// Efficiency-cluster load (0…1) and frequency.
  var eUsage: Double = 0
  var eFreqMhz: Int = 0
  /// Performance-cluster load (0…1) and frequency.
  var pUsage: Double = 0
  var pFreqMhz: Int = 0
  /// 0…1 from macmon10 `gpu_scaled_ratio` (or `gpu_usage[1]`).
  var gpuUsage: Double = 0
  var gpuFreqMhz: Int = 0
  /// Bytes from the same macmon10 sample as CPU/GPU/power (`memory` object).
  var ramUsed: Double = 0
  var ramTotal: Double = 0
  var swapUsed: Double = 0
  var swapTotal: Double = 0

  /// Hotter package probe — fan control and the Temp panel. Fallbacks stay out of this.
  var displayTemp: Double {
    let hot = max(packageS, packageG)
    return hot > 1 ? hot : max(cpuTemp, gpuTemp)
  }

  /// Menu-bar cascade: package/macmon first, then real-sensor display fallbacks.
  var menuBarTemp: Double {
    if displayTemp > 1 { return displayTemp }
    if dieFallbackTemp > 1 { return dieFallbackTemp }
    if otherFallbackTemp > 1 { return otherFallbackTemp }
    if batteryTemp > 1 { return batteryTemp }
    return 0
  }

  /// Tooltip label for `menuBarTemp`. Empty when no real reading is available.
  var menuBarTempSource: String {
    if displayTemp > 1 {
      return max(packageS, packageG) > 1 ? "PMU TP package" : "CPU/GPU avg"
    }
    if dieFallbackTemp > 1 { return "Die sensor" }
    if otherFallbackTemp > 1 { return "System sensor" }
    if batteryTemp > 1 { return "Battery sensor" }
    return ""
  }
}

/// Shared refresh cadence for the TUI and the overlay metrics pipe (ms).
enum MetricsCadence {
  /// Dashboard visible — match macmon’s default (1000 ms).
  static let foregroundMs = 1000
  /// Menu-bar only — temp/fans need far less often.
  static let backgroundMs = 4000
  /// Live pipe interval (foreground dashboard or background menu-bar).
  static var intervalMs = foregroundMs
  /// Last interval chosen with macmon `-` / `+` while the dashboard is up.
  static var dashboardMs = foregroundMs

  /// Match macmon 0.7.2 `dec_interval` (250 ms steps, floor 250).
  static func decDashboard() {
    let step = 250
    let raw = max(0, dashboardMs - step)
    let aligned = ((raw + step - 1) / step) * step
    dashboardMs = max(aligned, step)
  }

  /// Match macmon 0.7.2 `inc_interval` (250 ms steps, cap 10_000).
  static func incDashboard() {
    let step = 250
    dashboardMs = min(((dashboardMs + step) / step) * step, 10_000)
  }
}

/// Single macmon10 `pipe` reader for fans + power; merges TempProbe on the same tick.
final class MetricsPipe {
  private var process: Process?
  private var stdout: Pipe?
  private var buffer = Data()
  private let lock = NSLock()
  /// Serial enrichment so each UI tick is one complete snapshot (no out-of-order temps).
  private let enrichQueue = DispatchQueue(label: "com.local.pekafan.metrics", qos: .utility)
  private var tick = 0
  private var generation = 0
  private var path: String?
  private var intervalMs = MetricsCadence.foregroundMs
  var onUpdate: ((LiveMetrics) -> Void)?
  /// Fires on the main thread when the pipe dies on its own (not a restart we asked for).
  var onUnexpectedExit: (() -> Void)?

  var currentIntervalMs: Int { intervalMs }
  var isRunning: Bool { process?.isRunning == true }

  func start(macmon10Path: String, intervalMs: Int = MetricsCadence.intervalMs) {
    path = macmon10Path
    // macmon’s floor is 250 ms; keep the pipe on the same ladder.
    self.intervalMs = max(intervalMs, 250)
    MetricsCadence.intervalMs = self.intervalMs
    generation &+= 1
    let generation = self.generation
    stopProcessOnly()
    let out = Pipe()
    let proc = Process()
    proc.terminationHandler = { [weak self] _ in
      DispatchQueue.main.async {
        guard let self, self.generation == generation else { return }
        self.onUnexpectedExit?()
      }
    }
    proc.executableURL = URL(fileURLWithPath: macmon10Path)
    proc.arguments = ["pipe", "-i", "\(self.intervalMs)"]
    proc.qualityOfService = .utility
    proc.standardOutput = out
    proc.standardError = FileHandle.nullDevice
    var env = ProcessInfo.processInfo.environment
    env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
    proc.environment = env

    out.fileHandleForReading.readabilityHandler = { [weak self] handle in
      let chunk = handle.availableData
      guard !chunk.isEmpty else { return }
      self?.consume(chunk)
    }

    do { try proc.run() } catch {
      log.error("metrics pipe failed \(error.localizedDescription)")
      out.fileHandleForReading.readabilityHandler = nil
      return
    }
    process = proc
    stdout = out
  }

  /// Switch sampling rate without dropping the onUpdate handler (e.g. window closed).
  func setIntervalMs(_ ms: Int) {
    let next = max(ms, 250)
    guard next != intervalMs, let path else { return }
    start(macmon10Path: path, intervalMs: next)
  }

  /// Restart even when the interval is unchanged (align with a fresh macmon TUI clock).
  func realign(intervalMs: Int) {
    guard let path else { return }
    start(macmon10Path: path, intervalMs: max(intervalMs, 250))
  }

  func stop() {
    path = nil
    stopProcessOnly()
  }

  private func stopProcessOnly() {
    stdout?.fileHandleForReading.readabilityHandler = nil
    if let proc = process, proc.isRunning {
      proc.terminate()
      proc.waitUntilExit()
    }
    process = nil
    stdout = nil
    lock.lock(); buffer.removeAll(); tick = 0; lock.unlock()
  }

  private func consume(_ chunk: Data) {
    lock.lock()
    buffer.append(chunk)
    var lines: [Data] = []
    while let range = buffer.range(of: Data([0x0A])) {
      lines.append(buffer.subdata(in: buffer.startIndex..<range.lowerBound))
      buffer.removeSubrange(buffer.startIndex...range.lowerBound)
    }
    lock.unlock()
    // Keep only the freshest pipe line if several arrived in one chunk.
    guard let line = lines.last, let parsed = Self.parse(line) else { return }
    enrichQueue.async { [weak self] in
      guard let self else { return }
      self.lock.lock()
      self.tick &+= 1
      let myTick = self.tick
      self.lock.unlock()

      var m = parsed
      let pkg = TempProbe.sample()
      m.packageS = pkg.tps
      m.packageG = pkg.tpg
      m.batteryTemp = pkg.battery
      m.dieFallbackTemp = pkg.dieFallback
      m.otherFallbackTemp = pkg.otherFallback

      self.lock.lock()
      let stillLatest = self.tick == myTick
      self.lock.unlock()
      guard stillLatest else { return }

      DispatchQueue.main.async { [weak self] in
        self?.onUpdate?(m)
      }
    }
  }

  private static func parse(_ line: Data) -> LiveMetrics? {
    guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
      return nil
    }
    var m = LiveMetrics()
    if let arr = obj["fans"] as? [[String: Any]] {
      m.fans = arr.compactMap { f in
        guard let name = f["name"] as? String else { return nil }
        return FanReading(name: name, rpm: num(f["rpm"]), maxRpm: num(f["max_rpm"]))
      }
    }
    if let temp = obj["temp"] as? [String: Any] {
      m.cpuTemp = dbl(temp["cpu_temp_avg"])
      m.gpuTemp = dbl(temp["gpu_temp_avg"])
    }
    m.cpuPower = dbl(obj["cpu_power"])
    m.gpuPower = dbl(obj["gpu_power"])
    m.anePower = dbl(obj["ane_power"])
    m.allPower = dbl(obj["all_power"])
    m.sysPower = dbl(obj["sys_power"])
    // macmon10 reports these as 0…1 fractions (not 0…100).
    m.cpuUsage = min(max(dbl(obj["cpu_usage_pct"]), 0), 1)
    let e = Self.tier(obj, freqKey: "ecpu_freq_mhz", ratioKey: "ecpu_scaled_ratio", pairKey: "ecpu_usage")
    let p = Self.tier(obj, freqKey: "pcpu_freq_mhz", ratioKey: "pcpu_scaled_ratio", pairKey: "pcpu_usage")
    let g = Self.tier(obj, freqKey: "gpu_freq_mhz", ratioKey: "gpu_scaled_ratio", pairKey: "gpu_usage")
    m.eFreqMhz = e.freq
    m.eUsage = e.ratio
    m.pFreqMhz = p.freq
    m.pUsage = p.ratio
    m.gpuFreqMhz = g.freq
    m.gpuUsage = g.ratio
    if let mem = obj["memory"] as? [String: Any] {
      m.ramUsed = dbl(mem["ram_usage"])
      m.ramTotal = dbl(mem["ram_total"])
      m.swapUsed = dbl(mem["swap_usage"])
      m.swapTotal = dbl(mem["swap_total"])
    }
    return m
  }

  /// macmon10 publishes each tier as both flat fields and a `[freq, ratio]` pair.
  private static func tier(
    _ obj: [String: Any],
    freqKey: String,
    ratioKey: String,
    pairKey: String
  ) -> (freq: Int, ratio: Double) {
    var freq = num(obj[freqKey])
    var ratio = dbl(obj[ratioKey])
    if let arr = obj[pairKey] as? [Any], arr.count >= 2 {
      if freq == 0 { freq = num(arr[0]) }
      if ratio == 0 { ratio = dbl(arr[1]) }
    }
    return (freq, min(max(ratio, 0), 1))
  }

  private static func num(_ any: Any?) -> Int {
    if let i = any as? Int { return i }
    if let n = any as? NSNumber { return n.intValue }
    if let d = any as? Double { return Int(d) }
    return 0
  }

  private static func dbl(_ any: Any?) -> Double {
    if let d = any as? Double { return d }
    if let n = any as? NSNumber { return n.doubleValue }
    if let i = any as? Int { return Double(i) }
    return 0
  }
}
