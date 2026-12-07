import Foundation

enum WakeEventKind: String, Codable, CaseIterable {
  case sleep
  case darkWake
  case wake
}

struct WakeStatistics: Equatable, Codable {
  let sleepCount: Int
  let darkWakeCount: Int
  let userWakeCount: Int
}

struct WakeEvent: Identifiable, Equatable, Hashable, Codable {
  let timestamp: Date
  let kind: WakeEventKind
  let reason: String
  let occurrence: Int
  /// The UTC offset in force where and when this happened.
  ///
  /// Optional so files written before this existed still decode. Daily buckets used
  /// `Calendar.current` at *load* time, so flying somewhere re-dated every historical
  /// event; bucketing by the offset that was recorded keeps a night in Shanghai a
  /// night in Shanghai.
  var utcOffsetSeconds: Int?

  /// Identity that survives a parser change.
  ///
  /// `reason` used to be part of this. That made the id a hostage to the parsing: any
  /// improvement to how a reason is derived silently orphaned every record already on
  /// disk, because the same event would no longer match itself. `occurrence` is
  /// counted per (timestamp, kind), which is what keeps two different events in the
  /// same second distinct without depending on their text.
  var id: String {
    let millis = Int64((timestamp.timeIntervalSince1970 * 1_000).rounded())
    return "\(millis)|\(kind.rawValue)|\(occurrence)"
  }
}

struct WakeDailySummary: Identifiable, Equatable, Codable {
  let day: Date
  let sleepCount: Int
  let darkWakeCount: Int
  let userWakeCount: Int

  var id: Date { day }
}

enum PowerMode: Equatable, Codable {
  case normal
  case low
  case high
  case other(Int)
}

struct PowerProfile: Equatable, Codable {
  var powerMode: PowerMode?
  var powerNap: Bool?
  var wakeOnNetwork: Bool?
  var standby: Bool?
  var tcpKeepalive: Bool?
  var diskSleepMinutes: Int?
  var displaySleepMinutes: Int?
}

struct PowerProfiles: Equatable, Codable {
  var battery: PowerProfile?
  var ac: PowerProfile?
  var ups: PowerProfile?
}

struct BatteryFlow: Equatable, Codable {
  let watts: Double
  let percentPerHour: Double
}

/// Live power-path telemetry from AppleSmartBattery. All fields optional because
/// availability differs by hardware: `PowerTelemetryData` is Apple-Silicon-only, and
/// `AdapterDetails.Watts` exists only while an adapter is attached.
struct PowerTelemetry: Equatable, Codable {
  /// `AdapterDetails.Watts` — the adapter's rated output. 0/absent maps to nil.
  var adapterRatedWatts: Int?
  /// `PowerTelemetryData.SystemPowerIn`, converted from milliwatts.
  var systemInWatts: Double?
  /// `PowerTelemetryData.SystemLoad`, converted from milliwatts.
  var systemLoadWatts: Double?
  /// `PowerTelemetryData.SystemVoltageIn` (or `AdapterDetails.AdapterVoltage`), in volts.
  var adapterVoltageVolts: Double? = nil
  /// Battery pack temperature in Celsius (from `AppleSmartBattery` or SMC `TB0T`–`TB2T`).
  var temperatureCelsius: Double? = nil
  /// Battery charge cycle count from `AppleSmartBattery.CycleCount`.
  var cycleCount: Int? = nil
  /// Maximum capacity ratio relative to design capacity (0–100%).
  var healthPercent: Int? = nil
  /// `ChargerData.NotChargingReason` bitmask (e.g. `0x01000000` when native/SMC charge limit holds).
  var notChargingReason: Int? = nil
  /// Real-time total system power (`PSTR`) in watts from AppleSMC — stays live immediately
  /// after unplugging even while `InstantAmperage` and `PowerTelemetryData.SystemLoad` report 0.
  var smcSystemPowerWatts: Double? = nil

  /// True when macOS or SMC is actively holding charge below 100% while on AC.
  var isSystemChargeHoldActive: Bool {
    guard let reason = notChargingReason else { return false }
    return reason != 0
  }

  /// Best live system load in watts across `PowerTelemetryData.SystemLoad` and SMC `PSTR`.
  var liveSystemLoadWatts: Double? {
    if let load = systemLoadWatts, load > 0.5 { return load }
    if let smc = smcSystemPowerWatts, smc > 0.5 { return smc }
    return systemLoadWatts
  }
}

/// Which way power is moving right now, classified for the Battery Flow card's
/// Sankey view. `nil` from `make` means telemetry is insufficient and the card keeps
/// its flat-bar layout.
enum PowerFlowState: Equatable {
  case charging(adapterW: Double, batteryW: Double, systemW: Double, ratedW: Int?)
  case directSupply(systemW: Double, ratedW: Int?)
  case batteryAssist(adapterW: Double, batteryW: Double, systemW: Double, ratedW: Int?)
  case onBattery(dischargeW: Double)

  /// Battery branch watts come from `flow.watts` (InstantAmperage × Voltage), whose
  /// sign convention the existing parser proves; telemetry's `BatteryPower` field is
  /// deliberately unused because its sign semantics are unverified. The ±0.5 W band
  /// keeps trickle noise from flapping the layout between states.
  static func make(battery: BatteryStatus) -> PowerFlowState? {
    guard let isOnAC = battery.isOnAC else { return nil }
    if !isOnAC {
      guard let flow = battery.flow else {
        if let liveLoad = battery.telemetry?.liveSystemLoadWatts, liveLoad > 0.5 {
          return .onBattery(dischargeW: liveLoad)
        }
        return nil
      }
      // Right after unplugging (or during brief discharge switches), Apple Silicon SMC keeps
      // `InstantAmperage` at 0 mA for 15–30s and drops `PowerTelemetryData.SystemLoad` to 0.
      // Fall back to live SMC `PSTR` (`smcSystemPowerWatts`) / `SystemLoad` so we immediately
      // show real battery draw instead of an empty "0.0 W / Idle" card.
      let measuredDischarge = flow.watts < -0.05 ? -flow.watts : 0
      if measuredDischarge > 0.05 {
        return .onBattery(dischargeW: measuredDischarge)
      }
      if let liveLoad = battery.telemetry?.liveSystemLoadWatts, liveLoad > 0.5 {
        return .onBattery(dischargeW: liveLoad)
      }
      return .onBattery(dischargeW: 0)
    }
    guard let flow = battery.flow,
      let telemetry = battery.telemetry,
      let systemLoad = telemetry.liveSystemLoadWatts
    else { return nil }
    let rated = telemetry.adapterRatedWatts
    let systemIn = telemetry.systemInWatts.flatMap { $0 > 0.5 ? $0 : nil }
    if flow.watts > 0.5 {
      return .charging(
        adapterW: systemIn ?? (systemLoad + flow.watts),
        batteryW: flow.watts,
        systemW: systemLoad,
        ratedW: rated)
    }
    if flow.watts < -0.5 {
      let discharge = -flow.watts
      return .batteryAssist(
        adapterW: systemIn ?? max(0, systemLoad - discharge),
        batteryW: discharge,
        systemW: systemLoad,
        ratedW: rated)
    }
    return .directSupply(systemW: systemIn ?? systemLoad, ratedW: rated)
  }
}

extension BatteryStatus {
  /// Signed battery flow wattage for header readouts. Uses live SMC `PSTR` / `SystemLoad`
  /// when running on battery while `InstantAmperage` still lags at 0 mA.
  var effectiveFlowWatts: Double? {
    if isOnAC == false {
      if let flow, flow.watts < -0.05 {
        return flow.watts
      }
      if let liveLoad = telemetry?.liveSystemLoadWatts, liveLoad > 0.5 {
        return -liveLoad
      }
    }
    return flow?.watts
  }

  /// Formatted battery flow readout that avoids misleading signed zero (`+0.0 W` / `-0.0 W`).
  var formattedFlowWatts: String? {
    guard let watts = effectiveFlowWatts else { return nil }
    if abs(watts) < 0.05 {
      return "0.0 W"
    }
    return String(format: "%+.1f W", watts)
  }
  /// Runtime estimate for the card header, deliberately pessimistic: naive
  /// percentage-over-rate projections and the OS's own figure both run optimistic, and
  /// an estimate that under-promises reads as honest. Takes the smaller of the two
  /// sources, then a further 10% haircut. nil while charging, while drain is inside
  /// the trickle band, or beyond 24 h — an idle-noise projection, not a runtime.
  var conservativeRuntimeMinutes: Int? {
    guard isCharging != true else { return nil }
    var candidates: [Double] = []
    if let minutes = timeRemainingMinutes { candidates.append(Double(minutes)) }
    if let rate = flow?.percentPerHour, rate < -0.1 {
      candidates.append(Double(percentage) / -rate * 60)
    }
    guard let smallest = candidates.min() else { return nil }
    let discounted = Int(smallest * 0.9)
    return discounted <= 1_440 ? discounted : nil
  }
}

struct PowerDiagnosticsSnapshot: Equatable {
  var wakeStatistics: WakeStatistics?
  var events: [WakeEvent] = []
  var dailySummaries: [WakeDailySummary] = []
  var profiles = PowerProfiles()
  var batteryFlow: BatteryFlow?
  /// Currently held power assertions — what is keeping this Mac awake right now.
  var assertions: [SleepAssertion] = []
  /// Wakes the system planned. Never rendered as wakes that happened; used only to
  /// attribute the ones that did.
  var scheduledWakes: [ScheduledWake] = []
  var refreshedAt: Date?
  var errorMessage: String?

  /// The most recent thing that actually woke the Mac, with the best cause available.
  var latestWake: (event: WakeEvent, cause: WakeCause)? {
    guard let event = events.last(where: { $0.kind != .sleep }) else { return nil }
    return (
      event,
      PowerAttributionParser.attribute(
        wakeAt: event.timestamp, interruptToken: event.reason, scheduled: scheduledWakes)
    )
  }

  /// Assertions that stop the machine sleeping, longest-held first — the ones worth
  /// telling someone about.
  var sleepBlockers: [SleepAssertion] {
    assertions.filter(\.preventsSystemSleep).sorted { $0.heldSeconds > $1.heldSeconds }
  }

  /// `nil` when there is no record for that day at all.
  ///
  /// The old `?? 0` rendered "0 dark wakes today" whether the Mac genuinely had none
  /// or the history simply had not been read — indistinguishable, and the second is
  /// what every user saw while the log was blowing the size cap.
  func darkWakeCount(on date: Date, calendar: Calendar) -> Int? {
    var count: Int?
    for event in events where calendar.isDate(event.timestamp, inSameDayAs: date) {
      count = (count ?? 0) + (event.kind == .darkWake ? 1 : 0)
    }
    return count
  }
}

enum PowerDiagnosticsParseError: LocalizedError {
  case missingField(String)
  case malformed(String)

  var errorDescription: String? {
    switch self {
    case .missingField(let field): return "Missing power diagnostics field: \(field)"
    case .malformed(let source): return "Could not parse power diagnostics output: \(source)"
    }
  }
}

enum PowerDiagnosticsParser {
  private enum ProfileSection {
    case battery
    case ac
    case ups
  }

  static func parseWakeStats(_ text: String) throws -> WakeStatistics {
    func value(_ label: String) throws -> Int {
      guard
        let line = text.split(whereSeparator: \.isNewline).first(where: {
          $0.trimmingCharacters(in: .whitespaces).hasPrefix(label + ":")
        }),
        let separator = line.firstIndex(of: ":"),
        let result = Int(line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces))
      else { throw PowerDiagnosticsParseError.missingField(label) }
      return result
    }

    return try WakeStatistics(
      sleepCount: value("Sleep Count"),
      darkWakeCount: value("Dark Wake Count"),
      userWakeCount: value("User Wake Count")
    )
  }

  /// Matches only the domains that record something which *happened*.
  ///
  /// The `(?!\s+Requests)` is the whole point. `pmset` pads its domain column, so a
  /// bare `Wake\s+` also matches the `Wake Requests` domain — lines written at *sleep*
  /// time listing wakes scheduled for the *future*. Around 30% of what this parser
  /// returned were those: shown as wakes that had occurred, counted in the daily
  /// totals, and persisted with a 500-character blob as their reason.
  ///
  /// Scheduled wakes now parse separately into `ScheduledWake`, so they cannot reach
  /// `WakeEvent` by any path — the defect is structurally impossible rather than fixed.
  static let wakeEventPattern =
    #"^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})\s+([+-]\d{4})\s+(Sleep|DarkWake|Wake)(?!\s+Requests)\s+(.+)$"#

  /// True when a raw log line is one this feature reads at all.
  ///
  /// Used as the streaming filter, which is what keeps the 23.9 MB of `Assertions`
  /// lines out of memory entirely.
  static func isInterestingLogLine(_ line: String) -> Bool {
    isInterestingLogLine(Data(line.utf8)[...])
  }

  /// Byte-level form, used as the streaming filter. Runs on every one of the ~105,000
  /// lines `pmset -g log` emits, so it never allocates.
  static func isInterestingLogLine(_ line: Data.SubSequence) -> Bool {
    // The domain column starts after "yyyy-MM-dd HH:mm:ss ±ZZZZ ".
    let prefixLength = 26
    guard line.count > prefixLength else { return false }
    let domainStart = line.index(line.startIndex, offsetBy: prefixLength)
    let domain = line[domainStart...]
    return domain.starts(with: sleepPrefix) || domain.starts(with: wakePrefix)
      || domain.starts(with: darkWakePrefix)
  }

  private static let sleepPrefix = Array("Sleep".utf8)
  private static let wakePrefix = Array("Wake".utf8)
  private static let darkWakePrefix = Array("DarkWake".utf8)

  static func parseWakeEvents(_ text: String) throws -> [WakeEvent] {
    let expression = try NSRegularExpression(pattern: wakeEventPattern)
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss Z"

    var occurrences: [String: Int] = [:]
    var events: [WakeEvent] = []
    for line in text.split(whereSeparator: \.isNewline).map(String.init) {
      let range = NSRange(line.startIndex..<line.endIndex, in: line)
      guard let match = expression.firstMatch(in: line, range: range), match.numberOfRanges == 5,
        let dateRange = Range(match.range(at: 1), in: line),
        let zoneRange = Range(match.range(at: 2), in: line),
        let kindRange = Range(match.range(at: 3), in: line),
        let messageRange = Range(match.range(at: 4), in: line),
        let date = formatter.date(from: "\(line[dateRange]) \(line[zoneRange])")
      else { continue }

      let kind: WakeEventKind
      switch line[kindRange] {
      case "Sleep": kind = .sleep
      case "DarkWake": kind = .darkWake
      case "Wake": kind = .wake
      default: continue
      }
      let reason = wakeReason(from: String(line[messageRange]))
      // Keyed without the reason, matching `id`: two events of the same kind in the
      // same second are distinguished by order, not by what they say.
      let signature = "\(date.timeIntervalSince1970)|\(kind.rawValue)"
      let occurrence = occurrences[signature, default: 0]
      occurrences[signature] = occurrence + 1
      // The log line carries its own offset, so a historical event keeps the zone it
      // actually happened in even after the user travels.
      let offsetText = String(line[zoneRange])
      let offsetSeconds = Int(offsetText.prefix(3)).map { hours in
        let minutes = Int(offsetText.suffix(2)) ?? 0
        return hours * 3_600 + (hours < 0 ? -minutes : minutes) * 60
      }
      events.append(
        WakeEvent(
          timestamp: date, kind: kind, reason: reason, occurrence: occurrence,
          utcOffsetSeconds: offsetSeconds))
    }
    return events.sorted { lhs, rhs in
      if lhs.timestamp != rhs.timestamp { return lhs.timestamp < rhs.timestamp }
      return lhs.occurrence < rhs.occurrence
    }
  }

  static func parsePowerProfiles(_ text: String) throws -> PowerProfiles {
    var section: ProfileSection?
    var profiles = PowerProfiles()

    for rawLine in text.split(whereSeparator: \.isNewline) {
      let line = rawLine.trimmingCharacters(in: .whitespaces)
      switch line {
      case "Battery Power:": section = .battery; if profiles.battery == nil { profiles.battery = PowerProfile() }
      case "AC Power:": section = .ac; if profiles.ac == nil { profiles.ac = PowerProfile() }
      case "UPS Power:": section = .ups; if profiles.ups == nil { profiles.ups = PowerProfile() }
      default:
        guard let section else { continue }
        let fields = line.split(whereSeparator: \.isWhitespace)
        guard fields.count >= 2 else { continue }
        let key = String(fields[0]).lowercased()
        let value = Int(fields[1])
        mutateProfile(in: &profiles, section: section) { profile in
          switch key {
          case "powermode", "lowpowermode":
            if let value { profile.powerMode = powerMode(value) }
          case "powernap": profile.powerNap = bool(value)
          case "womp": profile.wakeOnNetwork = bool(value)
          case "standby": profile.standby = bool(value)
          case "tcpkeepalive": profile.tcpKeepalive = bool(value)
          case "disksleep": profile.diskSleepMinutes = value
          case "displaysleep": profile.displaySleepMinutes = value
          default: break
          }
        }
      }
    }

    guard profiles.battery != nil || profiles.ac != nil || profiles.ups != nil else {
      throw PowerDiagnosticsParseError.malformed("pmset -g custom")
    }
    return profiles
  }

  /// Captures the single-line inline dictionary of a **top-level** property.
  static func inlineDictionary(_ key: String, in text: String) -> String? {
    let escaped = NSRegularExpression.escapedPattern(for: key)
    let pattern = "^[\\s|+\\-]*\\\"\(escaped)\\\" = \\{(.*)$"
    guard
      let expression = try? NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines]),
      let match = expression.firstMatch(
        in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)),
      let payloadRange = Range(match.range(at: 1), in: text)
    else { return nil }
    return String(text[payloadRange])
  }

  /// Reads one `"Key"=value` entry inside a captured payload.
  static func dictionarySigned(_ key: String, in payload: String) -> Int64? {
    let escaped = NSRegularExpression.escapedPattern(for: key)
    let pattern = "\\\"\(escaped)\\\"=(-?\\d+)"
    guard
      let expression = try? NSRegularExpression(pattern: pattern),
      let match = expression.firstMatch(
        in: payload, range: NSRange(payload.startIndex..<payload.endIndex, in: payload)),
      let valueRange = Range(match.range(at: 1), in: payload)
    else { return nil }
    let literal = String(payload[valueRange])
    if let value = Int64(literal) { return value }
    if let unsigned = UInt64(literal) { return Int64(bitPattern: unsigned) }
    return nil
  }

  static func parseBatteryRegistry(_ text: String) throws -> BatteryFlow {
    func signed(_ key: String) throws -> Int64 {
      let escaped = NSRegularExpression.escapedPattern(for: key)
      let pattern = "^[\\s|+\\-]*\\\"\(escaped)\\\" = (-?\\d+)\\s*$"
      let expression = try NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines])
      let range = NSRange(text.startIndex..<text.endIndex, in: text)
      guard let match = expression.firstMatch(in: text, range: range),
        let valueRange = Range(match.range(at: 1), in: text)
      else { throw PowerDiagnosticsParseError.missingField(key) }

      let literal = String(text[valueRange])
      if let value = Int64(literal) { return value }
      guard let unsigned = UInt64(literal) else {
        throw PowerDiagnosticsParseError.malformed(key)
      }
      return Int64(bitPattern: unsigned)
    }

    let amperage = try signed("InstantAmperage")
    let voltage = try signed("Voltage")
    let capacity: Int64
    if let rawCapacity = try? signed("AppleRawMaxCapacity") {
      capacity = rawCapacity
    } else if let dict = inlineDictionary("BatteryData", in: text),
              let nominal = dictionarySigned("NominalChargeCapacity", in: dict) ?? dictionarySigned("DesignCapacity", in: dict) {
      capacity = nominal
    } else {
      throw PowerDiagnosticsParseError.missingField("AppleRawMaxCapacity")
    }
    guard capacity > 0 else { throw PowerDiagnosticsParseError.malformed("battery capacity") }
    return BatteryFlow(
      watts: Double(voltage) / 1_000 * Double(amperage) / 1_000,
      percentPerHour: Double(amperage) / Double(capacity) * 100
    )
  }

  /// Reads adapter and power-path telemetry from the same `ioreg -rn AppleSmartBattery`
  /// output `parseBatteryRegistry` consumes. Returns nil only when nothing useful was
  /// found; individual fields stay optional because availability differs by hardware.
  static func parsePowerTelemetry(_ text: String) -> PowerTelemetry? {
    func field(_ payload: String, _ key: String) -> Int64? {
      let escaped = NSRegularExpression.escapedPattern(for: key)
      let pattern = "\\\"\(escaped)\\\"=(\\d+)"
      guard
        let expression = try? NSRegularExpression(pattern: pattern),
        let match = expression.firstMatch(
          in: payload, range: NSRange(payload.startIndex..<payload.endIndex, in: payload)),
        let valueRange = Range(match.range(at: 1), in: payload)
      else { return nil }
      return Int64(payload[valueRange])
    }

    var telemetry = PowerTelemetry()
    if let adapter = inlineDictionary("AdapterDetails", in: text),
      let watts = field(adapter, "Watts"), watts > 0
    {
      telemetry.adapterRatedWatts = Int(watts)
    }
    if let payload = inlineDictionary("PowerTelemetryData", in: text) {
      if let milliwatts = field(payload, "SystemPowerIn") {
        telemetry.systemInWatts = Double(milliwatts) / 1_000
      }
      if let milliwatts = field(payload, "SystemLoad") {
        telemetry.systemLoadWatts = Double(milliwatts) / 1_000
      }
    }
    return telemetry == PowerTelemetry() ? nil : telemetry
  }

  private static func wakeReason(from message: String) -> String {
    guard let range = message.range(of: "due to ") else {
      return message.trimmingCharacters(in: .whitespaces)
    }
    var reason = String(message[range.upperBound...])
    if reason.first == "'", let close = reason.dropFirst().firstIndex(of: "'") {
      return String(reason[reason.index(after: reason.startIndex)..<close])
        .trimmingCharacters(in: .whitespaces)
    }
    if let usingRange = reason.range(of: " Using") {
      reason = String(reason[..<usingRange.lowerBound])
    }
    return reason.trimmingCharacters(in: .whitespaces)
  }

  private static func bool(_ value: Int?) -> Bool? {
    guard let value, value == 0 || value == 1 else { return nil }
    return value == 1
  }

  private static func powerMode(_ value: Int) -> PowerMode {
    switch value {
    case 0: return .normal
    case 1: return .low
    case 2: return .high
    default: return .other(value)
    }
  }

  private static func mutateProfile(
    in profiles: inout PowerProfiles,
    section: ProfileSection,
    mutation: (inout PowerProfile) -> Void
  ) {
    switch section {
    case .battery: mutation(&profiles.battery!)
    case .ac: mutation(&profiles.ac!)
    case .ups: mutation(&profiles.ups!)
    }
  }
}
