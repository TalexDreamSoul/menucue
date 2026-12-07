import Darwin
import Foundation
import IOKit
import IOKit.ps

struct BatteryStatus: Equatable {
  let percentage: Int
  let isCharging: Bool?
  let isOnAC: Bool?
  let timeRemainingMinutes: Int?
  let flow: BatteryFlow?
  /// Defaulted so construction sites without telemetry keep compiling unchanged.
  var telemetry: PowerTelemetry? = nil
}

struct CommandOutput {
  let standardOutput: String
  let standardError: String
}

enum FixedCommandError: LocalizedError {
  case missingExecutable(String)
  case timedOut(String)
  case failed(String)
  case outputTooLarge(String)

  var errorDescription: String? {
    switch self {
    case .missingExecutable(let path): return "Required system tool is unavailable: \(path)"
    case .timedOut(let name): return "\(name) timed out."
    case .failed(let message): return message
    case .outputTooLarge(let name): return "\(name) returned too much data."
    }
  }
}

private final class BoundedPipeCapture: @unchecked Sendable {
  private let maximumBytes: Int
  private let lock = NSLock()
  private var storage = Data()
  private(set) var overflowed = false

  init(maximumBytes: Int) {
    self.maximumBytes = maximumBytes
  }

  func read(from handle: FileHandle) {
    while true {
      let chunk = handle.readData(ofLength: 64 * 1_024)
      guard !chunk.isEmpty else { return }
      lock.lock()
      if storage.count + chunk.count > maximumBytes {
        overflowed = true
        lock.unlock()
        return
      }
      storage.append(chunk)
      lock.unlock()
    }
  }

  func snapshot() -> (data: Data, overflowed: Bool) {
    lock.lock()
    defer { lock.unlock() }
    return (storage, overflowed)
  }
}

/// Keeps only the lines a predicate accepts, so a command whose output is far larger
/// than the interesting part never has to fit in memory.
///
/// `pmset -g log` is 23.9 MB on a Mac with a few days of uptime, of which 98.6% is the
/// `Assertions` domain this app does not read from the log at all. Buffering the whole
/// thing is what made the wake list permanently empty: it blew the cap, the command was
/// killed, and the pane showed a raw error instead of any history.
final class LineFilteringCapture: @unchecked Sendable {
  /// Applied to the raw bytes. Deliberately not `(String) -> Bool`: building a `String`
  /// for all 105,000 lines to discard 98.6% of them cost 31 s on top of `pmset`'s own
  /// 5.4 s. Only lines that pass are materialized.
  private let keepLine: @Sendable (Data.SubSequence) -> Bool
  /// Guards against a single pathological line growing without bound.
  private let maximumLineBytes: Int
  private let lock = NSLock()
  private var pending = Data()
  private var kept: [String] = []
  private(set) var droppedOversizedLine = false
  private var totalBytesSeen = 0

  init(
    maximumLineBytes: Int = 1_024 * 1_024,
    keepLine: @escaping @Sendable (Data.SubSequence) -> Bool
  ) {
    self.maximumLineBytes = maximumLineBytes
    self.keepLine = keepLine
  }

  func read(from handle: FileHandle) {
    while true {
      let chunk = handle.readData(ofLength: 256 * 1_024)
      guard !chunk.isEmpty else { break }
      lock.lock()
      totalBytesSeen += chunk.count
      pending.append(chunk)
      consumeCompleteLines()
      lock.unlock()
    }
    lock.lock()
    // A trailing line with no newline is still a line.
    if !pending.isEmpty {
      offer(pending[pending.startIndex..<pending.endIndex])
      pending.removeAll(keepingCapacity: false)
    }
    lock.unlock()
  }

  /// Called with the lock held.
  ///
  /// Splits the whole buffer once and keeps only the trailing partial line. Removing
  /// each line from the front instead is O(n) per line, which turned a 24 MB stream
  /// into quadratic work — measured at over 12 s against `pmset`'s own 5.4 s.
  private func consumeCompleteLines() {
    let newline = UInt8(ascii: "\n")
    guard let lastNewline = pending.lastIndex(of: newline) else {
      if pending.count > maximumLineBytes {
        // Never seen in practice; dropping beats growing without bound.
        droppedOversizedLine = true
        pending.removeAll(keepingCapacity: false)
      }
      return
    }

    var lineStart = pending.startIndex
    var index = pending.startIndex
    while index < lastNewline {
      if pending[index] == newline {
        offer(pending[lineStart..<index])
        lineStart = pending.index(after: index)
      }
      index = pending.index(after: index)
    }
    offer(pending[lineStart..<lastNewline])
    pending = Data(pending[pending.index(after: lastNewline)...])
  }

  /// Called with the lock held.
  private func offer(_ line: Data.SubSequence) {
    guard !line.isEmpty, keepLine(line) else { return }
    kept.append(String(decoding: line, as: UTF8.self))
  }

  func snapshot() -> (lines: [String], bytesSeen: Int, droppedOversizedLine: Bool) {
    lock.lock()
    defer { lock.unlock() }
    return (kept, totalBytesSeen, droppedOversizedLine)
  }
}

/// Result of a streamed command: the lines that survived the filter, plus how much was
/// read to find them.
struct StreamedCommandOutput {
  let lines: [String]
  let bytesRead: Int
  /// True when a line was too long to hold; the result is usable but incomplete.
  let isPartial: Bool
}

struct FixedCommandRunner {
  var timeout: TimeInterval = 12
  var maximumOutputBytes = 16 * 1_024 * 1_024

  func run(_ executablePath: String, arguments: [String]) throws -> CommandOutput {
    guard FileManager.default.isExecutableFile(atPath: executablePath) else {
      throw FixedCommandError.missingExecutable(executablePath)
    }

    let process = Process()
    let output = Pipe()
    let errorPipe = Pipe()
    process.executableURL = URL(fileURLWithPath: executablePath)
    process.arguments = arguments
    process.environment = ProcessInfo.processInfo.environment.merging(["LC_ALL": "C"]) { _, fixed in fixed }
    process.standardOutput = output
    process.standardError = errorPipe

    let group = DispatchGroup()
    let outputCapture = BoundedPipeCapture(maximumBytes: maximumOutputBytes)
    let errorCapture = BoundedPipeCapture(maximumBytes: maximumOutputBytes)
    group.enter()
    DispatchQueue.global(qos: .utility).async {
      outputCapture.read(from: output.fileHandleForReading)
      group.leave()
    }
    group.enter()
    DispatchQueue.global(qos: .utility).async {
      errorCapture.read(from: errorPipe.fileHandleForReading)
      group.leave()
    }

    do {
      try process.run()
    } catch {
      output.fileHandleForWriting.closeFile()
      errorPipe.fileHandleForWriting.closeFile()
      group.wait()
      throw error
    }

    let deadline = DispatchTime.now() + timeout
    var timedOut = false
    var outputTooLarge = false
    while process.isRunning {
      if outputCapture.snapshot().overflowed || errorCapture.snapshot().overflowed {
        outputTooLarge = true
        break
      }
      if DispatchTime.now() >= deadline {
        timedOut = true
        break
      }
      Thread.sleep(forTimeInterval: 0.05)
    }
    if process.isRunning {
      process.terminate()
      let terminationDeadline = DispatchTime.now() + 1
      while process.isRunning, DispatchTime.now() < terminationDeadline {
        Thread.sleep(forTimeInterval: 0.02)
      }
      if process.isRunning {
        Darwin.kill(process.processIdentifier, SIGKILL)
      }
    }
    process.waitUntilExit()
    group.wait()

    let capturedOutput = outputCapture.snapshot()
    let capturedError = errorCapture.snapshot()
    let name = URL(fileURLWithPath: executablePath).lastPathComponent
    if timedOut { throw FixedCommandError.timedOut(name) }
    if outputTooLarge || capturedOutput.overflowed || capturedError.overflowed {
      throw FixedCommandError.outputTooLarge(name)
    }
    let stdout = String(decoding: capturedOutput.data, as: UTF8.self)
    let stderr = String(decoding: capturedError.data, as: UTF8.self)
    guard process.terminationStatus == 0 else {
      let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
      throw FixedCommandError.failed(
        detail.isEmpty ? "\(name) failed with status \(process.terminationStatus)." : detail)
    }
    return CommandOutput(standardOutput: stdout, standardError: stderr)
  }

  /// Runs a command and keeps only the lines `keepLine` accepts.
  ///
  /// Unlike `run`, output size is bounded by what is *kept*, not by what is produced,
  /// so a command that emits tens of megabytes costs whatever the caller asked for.
  func runStreaming(
    _ executablePath: String,
    arguments: [String],
    keepLine: @escaping @Sendable (Data.SubSequence) -> Bool
  ) throws -> StreamedCommandOutput {
    guard FileManager.default.isExecutableFile(atPath: executablePath) else {
      throw FixedCommandError.missingExecutable(executablePath)
    }

    let process = Process()
    let output = Pipe()
    let errorPipe = Pipe()
    process.executableURL = URL(fileURLWithPath: executablePath)
    process.arguments = arguments
    process.environment = ProcessInfo.processInfo.environment
      .merging(["LC_ALL": "C"]) { _, fixed in fixed }
    process.standardOutput = output
    process.standardError = errorPipe

    let group = DispatchGroup()
    let capture = LineFilteringCapture(keepLine: keepLine)
    // stderr stays bounded and buffered: it is short, and its content is the error text.
    let errorCapture = BoundedPipeCapture(maximumBytes: 256 * 1_024)
    group.enter()
    DispatchQueue.global(qos: .utility).async {
      capture.read(from: output.fileHandleForReading)
      group.leave()
    }
    group.enter()
    DispatchQueue.global(qos: .utility).async {
      errorCapture.read(from: errorPipe.fileHandleForReading)
      group.leave()
    }

    do {
      try process.run()
    } catch {
      output.fileHandleForWriting.closeFile()
      errorPipe.fileHandleForWriting.closeFile()
      group.wait()
      throw error
    }

    let deadline = DispatchTime.now() + timeout
    var timedOut = false
    while process.isRunning {
      if DispatchTime.now() >= deadline {
        timedOut = true
        break
      }
      Thread.sleep(forTimeInterval: 0.05)
    }
    if process.isRunning {
      process.terminate()
      let terminationDeadline = DispatchTime.now() + 1
      while process.isRunning, DispatchTime.now() < terminationDeadline {
        Thread.sleep(forTimeInterval: 0.02)
      }
      if process.isRunning {
        Darwin.kill(process.processIdentifier, SIGKILL)
      }
    }
    process.waitUntilExit()
    group.wait()

    let name = URL(fileURLWithPath: executablePath).lastPathComponent
    if timedOut { throw FixedCommandError.timedOut(name) }

    let result = capture.snapshot()
    guard process.terminationStatus == 0 else {
      let detail = String(decoding: errorCapture.snapshot().data, as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      throw FixedCommandError.failed(
        detail.isEmpty ? "\(name) failed with status \(process.terminationStatus)." : detail)
    }
    return StreamedCommandOutput(
      lines: result.lines,
      bytesRead: result.bytesSeen,
      isPartial: result.droppedOversizedLine
    )
  }
}

protocol PowerDiagnosticsProbing {
  func batteryStatus() throws -> BatteryStatus?
  func wakeStatistics() throws -> WakeStatistics
  func wakeEvents() throws -> [WakeEvent]
  func powerProfiles() throws -> PowerProfiles
  func sleepAssertions() throws -> [SleepAssertion]
  func scheduledWakes() throws -> [ScheduledWake]
  /// Both halves of the wake picture from **one** read of the log.
  func wakeLog() throws -> WakeLogReading
}

/// What one pass over `pmset -g log` yields.
struct WakeLogReading {
  var events: [WakeEvent] = []
  var scheduled: [ScheduledWake] = []
  var bytesRead = 0
}

extension PowerDiagnosticsProbing {
  // Defaulted so existing test doubles keep compiling; the real probe overrides them.
  func sleepAssertions() throws -> [SleepAssertion] { [] }
  func scheduledWakes() throws -> [ScheduledWake] { [] }
  func wakeLog() throws -> WakeLogReading {
    WakeLogReading(events: try wakeEvents(), scheduled: try scheduledWakes())
  }
}

struct SystemPowerDiagnosticsProbe: PowerDiagnosticsProbing {
  private let runner = FixedCommandRunner()

  func batteryStatus() throws -> BatteryStatus? {
    guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
      let sources = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef]
    else { return nil }

    for source in sources {
      guard let values = IOPSGetPowerSourceDescription(blob, source)?.takeUnretainedValue()
        as? [String: Any],
        values[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
        let current = values[kIOPSCurrentCapacityKey] as? Int,
        let maximum = values[kIOPSMaxCapacityKey] as? Int,
        maximum > 0
      else { continue }

      let sourceState = values[kIOPSPowerSourceStateKey] as? String
      let iopsOnAC = sourceState.map { $0 == kIOPSACPowerValue }
      let charging = values[kIOPSIsChargingKey] as? Bool
      let time = values[kIOPSTimeToEmptyKey] as? Int
      // Read AppleSmartBattery directly in-process via IOKit (~0.3 ms, zero fork/pipe).
      // Only fall back to `/usr/sbin/ioreg` if the IOKit dictionary is unavailable.
      let flow: BatteryFlow?
      var telemetry: PowerTelemetry?
      var externalConnected: Bool?
      if let props = Self.readSmartBatteryProperties() {
        flow = Self.parseBatteryFlow(from: props)
        telemetry = Self.parsePowerTelemetry(from: props)
        externalConnected = props["ExternalConnected"] as? Bool
      } else {
        let registry = try? runner.run("/usr/sbin/ioreg", arguments: ["-rn", "AppleSmartBattery"])
        flow = registry.flatMap { try? PowerDiagnosticsParser.parseBatteryRegistry($0.standardOutput) }
        telemetry = registry.flatMap { PowerDiagnosticsParser.parsePowerTelemetry($0.standardOutput) }
      }
      let smcSystemPower = SystemSensorReader.readSystemTotalPowerWatts()
      let smcAdapterPower = SystemSensorReader.readAdapterInputPowerWatts()
      if let smcSystemPower {
        if telemetry == nil {
          telemetry = PowerTelemetry(smcSystemPowerWatts: smcSystemPower)
        } else {
          telemetry?.smcSystemPowerWatts = smcSystemPower
        }
      }
      if let smcAdapterPower, smcAdapterPower > 0.5, (telemetry?.systemInWatts ?? 0) <= 0.5 {
        if telemetry == nil {
          telemetry = PowerTelemetry(systemInWatts: smcAdapterPower)
        } else {
          telemetry?.systemInWatts = smcAdapterPower
        }
      }
      let onAC = Self.reconcileIsOnAC(
        iopsOnAC: iopsOnAC,
        externalConnected: externalConnected,
        systemInWatts: telemetry?.systemInWatts ?? smcAdapterPower
      )
      if let smcTemp = SystemSensorReader.readBatteryTemperatureCelsius() {
        if telemetry == nil {
          telemetry = PowerTelemetry(temperatureCelsius: smcTemp)
        } else if telemetry?.temperatureCelsius == nil {
          telemetry?.temperatureCelsius = smcTemp
        }
      }
      return BatteryStatus(
        percentage: min(100, max(0, Int((Double(current) / Double(maximum) * 100).rounded()))),
        isCharging: charging,
        isOnAC: onAC,
        timeRemainingMinutes: (time ?? 0) > 0 ? time : nil,
        flow: flow,
        telemetry: telemetry)
    }
    return nil
  }

  /// Reconciles IOPS's cached `Power Source State` with live `AppleSmartBattery` hardware
  /// flags so brief USB-C PD handshakes or IOPS lag never report an AC-powered Mac as on battery.
  static func reconcileIsOnAC(
    iopsOnAC: Bool?,
    externalConnected: Bool?,
    systemInWatts: Double?
  ) -> Bool? {
    if iopsOnAC == false, externalConnected == true, (systemInWatts ?? 0) > 0.5 {
      return true
    }
    return iopsOnAC ?? externalConnected
  }

  static func readSmartBatteryProperties() -> [String: Any]? {
    let service = IOServiceGetMatchingService(
      kIOMainPortDefault,
      IOServiceMatching("AppleSmartBattery")
    )
    guard service != 0 else { return nil }
    defer { IOObjectRelease(service) }
    var unmanaged: Unmanaged<CFMutableDictionary>?
    guard
      IORegistryEntryCreateCFProperties(service, &unmanaged, kCFAllocatorDefault, 0) == KERN_SUCCESS,
      let dict = unmanaged?.takeRetainedValue() as? [String: Any]
    else { return nil }
    return dict
  }

  static func parseBatteryFlow(from properties: [String: Any]) -> BatteryFlow? {
    func signedInt64(_ raw: Any?) -> Int64? {
      guard let number = raw as? NSNumber else { return nil }
      return number.int64Value
    }

    guard let amperage = signedInt64(properties["InstantAmperage"]),
      let voltage = signedInt64(properties["Voltage"])
    else { return nil }

    let batteryData = properties["BatteryData"] as? [String: Any]
    let capacity =
      signedInt64(properties["AppleRawMaxCapacity"])
      ?? signedInt64(batteryData?["NominalChargeCapacity"])
      ?? signedInt64(batteryData?["DesignCapacity"])
      ?? signedInt64(properties["NominalChargeCapacity"])
      ?? signedInt64(properties["DesignCapacity"])
    guard let capacity, capacity > 0 else { return nil }

    return BatteryFlow(
      watts: Double(voltage) / 1_000 * Double(amperage) / 1_000,
      percentPerHour: Double(amperage) / Double(capacity) * 100
    )
  }

  static func parsePowerTelemetry(from properties: [String: Any]) -> PowerTelemetry? {
    func unsignedInt64(_ raw: Any?) -> Int64? {
      guard let number = raw as? NSNumber else { return nil }
      return number.int64Value
    }

    var telemetry = PowerTelemetry()
    if let adapter = properties["AdapterDetails"] as? [String: Any] {
      if let watts = unsignedInt64(adapter["Watts"]), watts > 0 {
        telemetry.adapterRatedWatts = Int(watts)
      }
      if let millivolts = unsignedInt64(adapter["AdapterVoltage"]), millivolts > 0 {
        telemetry.adapterVoltageVolts = Double(millivolts) / 1_000
      }
    }
    if let payload = properties["PowerTelemetryData"] as? [String: Any] {
      if let milliwatts = unsignedInt64(payload["SystemPowerIn"]) {
        telemetry.systemInWatts = Double(milliwatts) / 1_000
      }
      if let milliwatts = unsignedInt64(payload["SystemLoad"]) {
        telemetry.systemLoadWatts = Double(milliwatts) / 1_000
      }
      if let millivolts = unsignedInt64(payload["SystemVoltageIn"]), millivolts > 0 {
        telemetry.adapterVoltageVolts = Double(millivolts) / 1_000
      }
    }
    if let tempRaw = unsignedInt64(properties["Temperature"]), tempRaw > 500, tempRaw < 9_000 {
      telemetry.temperatureCelsius = Double(tempRaw) / 100
    }
    if let cycles = unsignedInt64(properties["CycleCount"]), cycles >= 0 {
      telemetry.cycleCount = Int(cycles)
    }
    let batteryData = properties["BatteryData"] as? [String: Any]
    let design = unsignedInt64(batteryData?["DesignCapacity"]) ?? unsignedInt64(properties["DesignCapacity"])
    let nominal =
      unsignedInt64(batteryData?["NominalChargeCapacity"])
      ?? unsignedInt64(properties["NominalChargeCapacity"])
      ?? unsignedInt64(properties["AppleRawMaxCapacity"])
    if let design, let nominal, design > 0, nominal > 0 {
      telemetry.healthPercent = min(100, max(1, Int((Double(nominal) / Double(design) * 100).rounded())))
    }
    if let charger = properties["ChargerData"] as? [String: Any],
      let reason = unsignedInt64(charger["NotChargingReason"])
    {
      telemetry.notChargingReason = Int(reason)
    }
    return telemetry == PowerTelemetry() ? nil : telemetry
  }

  func wakeStatistics() throws -> WakeStatistics {
    let output = try runner.run("/usr/bin/pmset", arguments: ["-g", "stats"])
    return try PowerDiagnosticsParser.parseWakeStats(output.standardOutput)
  }

  /// One pass, both results.
  ///
  /// `wakeEvents()` and `scheduledWakes()` each spawned their own `pmset -g log`,
  /// which on this Mac is 25 MB and several seconds *each*, repeated on every refresh
  /// and every background backfill. They read the same file for adjacent domains, so
  /// there was never a reason for two.
  func wakeLog() throws -> WakeLogReading {
    var reader = runner
    reader.timeout = 45
    let output = try reader.runStreaming("/usr/bin/pmset", arguments: ["-g", "log"]) { line in
      PowerDiagnosticsParser.isInterestingLogLine(line)
        || PowerAttributionParser.isWakeRequestLine(line)
    }
    let text = output.lines.joined(separator: "\n")
    return WakeLogReading(
      events: try PowerDiagnosticsParser.parseWakeEvents(text),
      scheduled: PowerAttributionParser.parseScheduledWakes(text),
      bytesRead: output.bytesRead
    )
  }

  func wakeEvents() throws -> [WakeEvent] {
    // Streamed, not buffered: `pmset -g log` is tens of megabytes and almost all of it
    // is the Assertions domain, which this call does not read.
    // `pmset -g log` itself takes 5.4 s on this Mac and grows with uptime, so the
    // 12 s default leaves too little headroom. This runs on a background queue.
    var reader = runner
    reader.timeout = 45
    let output = try reader.runStreaming(
      "/usr/bin/pmset",
      arguments: ["-g", "log"],
      keepLine: { PowerDiagnosticsParser.isInterestingLogLine($0) }
    )
    return try PowerDiagnosticsParser.parseWakeEvents(output.lines.joined(separator: "\n"))
  }

  func sleepAssertions() throws -> [SleepAssertion] {
    let output = try runner.run("/usr/bin/pmset", arguments: ["-g", "assertions"])
    return PowerAttributionParser.parseAssertions(output.standardOutput)
  }

  func scheduledWakes() throws -> [ScheduledWake] {
    var reader = runner
    reader.timeout = 45
    let output = try reader.runStreaming("/usr/bin/pmset", arguments: ["-g", "log"]) { line in
      let prefix = 26
      guard line.count > prefix else { return false }
      return line[line.index(line.startIndex, offsetBy: prefix)...]
        .starts(with: Array("Wake Requests".utf8))
    }
    return PowerAttributionParser.parseScheduledWakes(output.lines.joined(separator: "\n"))
  }

  func powerProfiles() throws -> PowerProfiles {
    let output = try runner.run("/usr/bin/pmset", arguments: ["-g", "custom"])
    return try PowerDiagnosticsParser.parsePowerProfiles(output.standardOutput)
  }
}
