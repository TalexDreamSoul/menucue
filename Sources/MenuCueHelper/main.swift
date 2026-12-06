import Darwin
import Foundation
import IOKit
import Security
import MenuCueHelperProtocol

private struct PowerState {
  let lowPowerEnabled: Bool
  let sleepDisabled: Bool
}

private struct ProcessResult {
  let status: Int32
  let output: String
  let error: String
}

private enum HelperError: LocalizedError {
  case notRoot
  case unsupportedPowerMode
  case invalidTimeZone(String)
  case invalidManagedPowerSetting
  case staleProcess
  case invalidNiceDelta
  case timeZoneMismatch(expected: String, observed: String?)
  case commandFailed(String)

  var errorDescription: String? {
    switch self {
    case .notRoot:
      return "MenuCueHelper must run as a root LaunchDaemon."
    case .unsupportedPowerMode:
      return "This Mac does not expose a supported Low Power Mode pmset key."
    case .invalidTimeZone(let identifier):
      return "Unsupported system time zone: \(identifier)"
    case .invalidManagedPowerSetting:
      return "Unsupported power setting or power source."
    case .staleProcess:
      return "The process identity changed before the action could run."
    case .invalidNiceDelta:
      return "The priority adjustment must be between -1 and 1."
    case .timeZoneMismatch(let expected, let observed):
      return "Expected system time zone \(expected), observed \(observed ?? "unknown")."
    case .commandFailed(let message):
      return message
    }
  }
}

private enum HelperPreferenceKey {
  static let managesSleepDisabled = "managesSleepDisabled"
  static let previousSleepDisabled = "previousSleepDisabled"
  static let managesChargeInhibit = "managesChargeInhibit"
}

/// Safe, multi-generation AppleSMC battery charge-inhibit controller using an explicit
/// 80-byte C-ABI packet (immune to Swift struct layout differences).
///
/// Supports:
/// - `CHTE` (4 bytes, Apple Silicon macOS Sequoia 15.5+ / Tahoe 26.x)
/// - `CH0B` + `CH0C` (1 byte each, Apple Silicon M1–M3)
/// - `BCLM` (1 byte percentage cap, Intel Macs)
///
/// Fails closed and reports an explicit diagnostic on desktop Macs without batteries or
/// macOS 27+ firmwares that lock third-party SMC charge keys behind private entitlements.
private final class AppleSMCChargeController {
  enum Backend: String {
    case chte = "CHTE"
    case ch0bCh0c = "CH0B/CH0C"
    case bclm = "BCLM"
  }

  private struct SMCPacket {
    var raw = [UInt8](repeating: 0, count: 80)

    var key: UInt32 {
      get { raw.withUnsafeBytes { $0.load(fromByteOffset: 0, as: UInt32.self) } }
      set {
        var value = newValue
        withUnsafeBytes(of: &value) { raw.replaceSubrange(0..<4, with: $0) }
      }
    }

    var dataSize: UInt32 {
      get { raw.withUnsafeBytes { $0.load(fromByteOffset: 28, as: UInt32.self) } }
      set {
        var value = newValue
        withUnsafeBytes(of: &value) { raw.replaceSubrange(28..<32, with: $0) }
      }
    }

    var dataAttributes: UInt8 { raw[36] }
    var result: UInt8 { raw[40] }

    var data8: UInt8 {
      get { raw[42] }
      set { raw[42] = newValue }
    }

    var payload: [UInt8] {
      get { Array(raw[48..<80]) }
      set {
        let count = min(newValue.count, 32)
        for i in 0..<32 {
          raw[48 + i] = i < count ? newValue[i] : 0
        }
      }
    }
  }

  private struct KeyInfo {
    let size: UInt32
    let attributes: UInt8
    var isWritable: Bool { (attributes & 0x40) != 0 }
  }

  private let lock = NSLock()
  private var connection: io_connect_t = 0
  private var cachedBackend: Backend?
  private var hasProbed = false

  deinit {
    if connection != 0 {
      IOServiceClose(connection)
    }
  }

  func queryState() -> (supported: Bool, inhibited: Bool, backend: String?, reason: String?) {
    lock.lock()
    defer { lock.unlock() }

    guard hasInternalBattery() else {
      return (false, false, nil, "No internal battery detected on this Mac.")
    }
    guard let backend = resolveBackend() else {
      return (
        false,
        false,
        nil,
        "This Mac's firmware locks third-party SMC charge keys; use System Settings → Battery for macOS native 80% Charge Limit."
      )
    }
    let inhibited = readInhibited(backend: backend) ?? false
    return (true, inhibited, backend.rawValue, nil)
  }

  func setInhibited(
    _ inhibited: Bool,
    limitPercent: Int
  ) -> (success: Bool, observedInhibited: Bool, backend: String?, error: String?) {
    lock.lock()
    defer { lock.unlock() }

    guard hasInternalBattery() else {
      return (false, false, nil, "No internal battery detected on this Mac.")
    }
    guard let backend = resolveBackend() else {
      return (
        false,
        false,
        nil,
        "This Mac's firmware locks third-party SMC charge keys; use System Settings → Battery for macOS native 80% Charge Limit."
      )
    }

    let clamped = ChargeLimitCommand.clampedLimitPercent(limitPercent)
    let writeSucceeded: Bool
    switch backend {
    case .chte:
      let bytes: [UInt8] = inhibited ? [0x01, 0x00, 0x00, 0x00] : [0x00, 0x00, 0x00, 0x00]
      writeSucceeded = writeKey("CHTE", bytes: bytes)
    case .ch0bCh0c:
      let byte: UInt8 = inhibited ? 0x02 : 0x00
      let okB = writeKey("CH0B", bytes: [byte])
      let okC = writeKey("CH0C", bytes: [byte])
      writeSucceeded = okB && okC
    case .bclm:
      let targetByte = UInt8(inhibited ? clamped : 100)
      writeSucceeded = writeKey("BCLM", bytes: [targetByte])
    }

    let observed = readInhibited(backend: backend) ?? false
    guard writeSucceeded else {
      return (
        false,
        observed,
        backend.rawValue,
        "AppleSMC rejected the charge-control write on \(backend.rawValue)."
      )
    }
    guard observed == inhibited else {
      return (
        false,
        observed,
        backend.rawValue,
        "AppleSMC did not retain the requested charge state on \(backend.rawValue)."
      )
    }
    return (true, observed, backend.rawValue, nil)
  }

  private func hasInternalBattery() -> Bool {
    let service = IOServiceGetMatchingService(
      kIOMainPortDefault,
      IOServiceMatching("AppleSmartBattery")
    )
    guard service != 0 else { return false }
    IOObjectRelease(service)
    return true
  }

  private func resolveBackend() -> Backend? {
    if hasProbed { return cachedBackend }
    hasProbed = true
    guard openIfNeeded() else { return nil }

    if let info = keyInfo("CHTE"), info.size == 4, info.isWritable {
      cachedBackend = .chte
      return .chte
    }
    if let b = keyInfo("CH0B"), let c = keyInfo("CH0C"),
      b.size == 1, c.size == 1, b.isWritable, c.isWritable
    {
      cachedBackend = .ch0bCh0c
      return .ch0bCh0c
    }
    if let info = keyInfo("BCLM"), info.size == 1, info.isWritable {
      cachedBackend = .bclm
      return .bclm
    }
    cachedBackend = nil
    return nil
  }

  private func readInhibited(backend: Backend) -> Bool? {
    switch backend {
    case .chte:
      guard let bytes = readKey("CHTE", size: 4), bytes.count == 4 else { return nil }
      return bytes[0] != 0
    case .ch0bCh0c:
      guard let b = readKey("CH0B", size: 1)?.first,
        let c = readKey("CH0C", size: 1)?.first
      else { return nil }
      return b != 0 || c != 0
    case .bclm:
      guard let value = readKey("BCLM", size: 1)?.first else { return nil }
      return value < 100
    }
  }

  private func openIfNeeded() -> Bool {
    if connection != 0 { return true }
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
    guard service != 0 else { return false }
    defer { IOObjectRelease(service) }
    var handle: io_connect_t = 0
    guard IOServiceOpen(service, mach_task_self_, 0, &handle) == KERN_SUCCESS else {
      return false
    }
    connection = handle
    return true
  }

  private func call(_ input: SMCPacket) -> SMCPacket? {
    guard openIfNeeded() else { return nil }
    var output = SMCPacket()
    var outputSize = 80
    let kr = input.raw.withUnsafeBytes { inPtr in
      output.raw.withUnsafeMutableBytes { outPtr in
        IOConnectCallStructMethod(
          connection,
          2,
          inPtr.baseAddress!,
          80,
          outPtr.baseAddress!,
          &outputSize
        )
      }
    }
    guard kr == KERN_SUCCESS, output.result == 0 else { return nil }
    return output
  }

  private func keyInfo(_ key: String) -> KeyInfo? {
    guard let code = Self.fourCC(key) else { return nil }
    var packet = SMCPacket()
    packet.key = code
    packet.data8 = 9 // kSMCGetKeyInfo
    guard let output = call(packet), output.dataSize > 0, output.dataSize <= 32 else {
      return nil
    }
    return KeyInfo(size: output.dataSize, attributes: output.dataAttributes)
  }

  private func readKey(_ key: String, size: UInt32) -> [UInt8]? {
    guard let code = Self.fourCC(key) else { return nil }
    var packet = SMCPacket()
    packet.key = code
    packet.dataSize = size
    packet.data8 = 5 // kSMCReadKey
    guard let output = call(packet) else { return nil }
    return Array(output.payload.prefix(Int(size)))
  }

  private func writeKey(_ key: String, bytes: [UInt8]) -> Bool {
    guard let code = Self.fourCC(key), !bytes.isEmpty, bytes.count <= 32 else { return false }
    var packet = SMCPacket()
    packet.key = code
    packet.dataSize = UInt32(bytes.count)
    packet.data8 = 6 // kSMCWriteKey
    packet.payload = bytes
    return call(packet) != nil
  }

  private static func fourCC(_ key: String) -> UInt32? {
    let utf8 = Array(key.utf8)
    guard utf8.count == 4 else { return nil }
    return (UInt32(utf8[0]) << 24)
      | (UInt32(utf8[1]) << 16)
      | (UInt32(utf8[2]) << 8)
      | UInt32(utf8[3])
  }
}

private final class PowerHelperService: NSObject, PowerHelperProtocol {
  private let defaults =
    UserDefaults(suiteName: PowerHelperConstants.daemonLabel) ?? .standard
  private let chargeController = AppleSMCChargeController()

  func queryProtocolInfo(reply: @escaping (Int, UInt64) -> Void) {
    reply(
      PowerHelperProtocolInfo.currentVersion,
      PowerHelperProtocolInfo.currentCapabilities.rawValue
    )
  }

  func queryPowerState(
    reply: @escaping (Bool, Bool, Bool, String?) -> Void
  ) {
    respond(reply: reply) {
      try self.queryState()
    }
  }

  func setLowPowerMode(
    _ enabled: Bool,
    reply: @escaping (Bool, Bool, Bool, String?) -> Void
  ) {
    respond(reply: reply) {
      let custom = try self.runPMSet(["-g", "custom"]).output
      let key = try self.powerModeKey(from: custom)
      _ = try self.runPMSet(["-a", key, enabled ? "1" : "0"])
      return try self.queryState()
    }
  }

  func setSleepDisabled(
    _ enabled: Bool,
    reply: @escaping (Bool, Bool, Bool, String?) -> Void
  ) {
    respond(reply: reply) {
      if enabled {
        let currentState = try self.queryState()
        if !self.defaults.bool(forKey: HelperPreferenceKey.managesSleepDisabled) {
          self.defaults.set(
            currentState.sleepDisabled,
            forKey: HelperPreferenceKey.previousSleepDisabled
          )
          self.defaults.set(true, forKey: HelperPreferenceKey.managesSleepDisabled)
        }
        _ = try self.runPMSet(["-a", "disablesleep", "1"])
      } else {
        _ = try self.runPMSet(["-a", "disablesleep", "0"])
        self.clearManagedSleepState()
      }
      return try self.queryState()
    }
  }

  func querySystemTimeZone(
    reply: @escaping (Bool, String?, String?) -> Void
  ) {
    do {
      guard getuid() == 0 else { throw HelperError.notRoot }
      let output = try runSystemSetup(["-gettimezone"]).output
      guard let identifier = SystemTimeZoneCommand.observedIdentifier(from: output) else {
        throw HelperError.commandFailed("systemsetup returned an unreadable time zone.")
      }
      reply(true, identifier, nil)
    } catch {
      reply(false, nil, error.localizedDescription)
    }
  }

  func setSystemTimeZone(
    _ identifier: String,
    reply: @escaping (Bool, String?, String?) -> Void
  ) {
    do {
      guard getuid() == 0 else { throw HelperError.notRoot }
      guard let arguments = SystemTimeZoneCommand.arguments(for: identifier) else {
        throw HelperError.invalidTimeZone(identifier)
      }
      _ = try runSystemSetup(arguments)
      let output = try runSystemSetup(["-gettimezone"]).output
      let observed = SystemTimeZoneCommand.observedIdentifier(from: output)
      guard observed == identifier else {
        throw HelperError.timeZoneMismatch(expected: identifier, observed: observed)
      }
      reply(true, observed, nil)
    } catch {
      let observed = try? observedSystemTimeZone()
      reply(false, observed, error.localizedDescription)
    }
  }

  func setManagedPowerSetting(
    _ settingRawValue: Int,
    sourceRawValue: Int,
    enabled: Bool,
    reply: @escaping (Bool, String?) -> Void
  ) {
    do {
      guard getuid() == 0 else { throw HelperError.notRoot }
      guard let setting = ManagedPowerSetting(rawValue: settingRawValue),
        let source = ManagedPowerSource(rawValue: sourceRawValue),
        let arguments = ManagedPowerSettingCommand.arguments(
          settingRawValue: settingRawValue,
          sourceRawValue: sourceRawValue,
          enabled: enabled)
      else { throw HelperError.invalidManagedPowerSetting }

      _ = try runPMSet(arguments)
      let observed = try runPMSet(["-g", "custom"]).output
      guard ManagedPowerSettingCommand.observedValueMatches(
        settingRawValue: setting.rawValue,
        sourceRawValue: source.rawValue,
        enabled: enabled,
        customOutput: observed)
      else {
        throw HelperError.commandFailed("pmset did not retain the requested power setting.")
      }
      reply(true, nil)
    } catch {
      reply(false, error.localizedDescription)
    }
  }

  func terminateProcess(
    _ pid: Int32,
    startTimeMicroseconds: Int64,
    ownerUID: UInt32,
    executablePath: String,
    reply: @escaping (Bool, String?) -> Void
  ) {
    do {
      guard getuid() == 0 else { throw HelperError.notRoot }
      try validateProcess(
        pid: pid,
        startTimeMicroseconds: startTimeMicroseconds,
        ownerUID: ownerUID,
        executablePath: executablePath)
      guard Darwin.kill(pid, SIGTERM) == 0 else {
        throw HelperError.commandFailed(String(cString: strerror(errno)))
      }
      reply(true, nil)
    } catch {
      reply(false, error.localizedDescription)
    }
  }

  func reniceProcess(
    _ pid: Int32,
    startTimeMicroseconds: Int64,
    ownerUID: UInt32,
    executablePath: String,
    delta: Int,
    reply: @escaping (Bool, Int, String?) -> Void
  ) {
    do {
      guard getuid() == 0 else { throw HelperError.notRoot }
      try validateProcess(
        pid: pid,
        startTimeMicroseconds: startTimeMicroseconds,
        ownerUID: ownerUID,
        executablePath: executablePath)
      errno = 0
      let current = getpriority(PRIO_PROCESS, UInt32(pid))
      guard errno == 0 else { throw HelperError.commandFailed(String(cString: strerror(errno))) }
      guard let target = ProcessControlCommand.relativeNiceTarget(
        current: Int(current), delta: delta)
      else { throw HelperError.invalidNiceDelta }
      guard setpriority(PRIO_PROCESS, UInt32(pid), Int32(target)) == 0 else {
        throw HelperError.commandFailed(String(cString: strerror(errno)))
      }
      errno = 0
      let observed = getpriority(PRIO_PROCESS, UInt32(pid))
      guard errno == 0 else { throw HelperError.commandFailed(String(cString: strerror(errno))) }
      guard Int(observed) == target else {
        throw HelperError.commandFailed("renice did not retain the requested priority.")
      }
      reply(true, target, nil)
    } catch {
      reply(false, 0, error.localizedDescription)
    }
  }

  func queryChargeLimitState(
    reply: @escaping (Bool, Bool, String?, String?) -> Void
  ) {
    guard getuid() == 0 else {
      reply(false, false, nil, HelperError.notRoot.localizedDescription)
      return
    }
    let state = chargeController.queryState()
    reply(state.supported, state.inhibited, state.backend, state.reason)
  }

  func setChargeInhibited(
    _ inhibited: Bool,
    limitPercent: Int,
    reply: @escaping (Bool, Bool, String?, String?) -> Void
  ) {
    guard getuid() == 0 else {
      reply(false, false, nil, HelperError.notRoot.localizedDescription)
      return
    }
    let result = chargeController.setInhibited(inhibited, limitPercent: limitPercent)
    if result.success {
      if inhibited {
        defaults.set(true, forKey: HelperPreferenceKey.managesChargeInhibit)
      } else {
        defaults.removeObject(forKey: HelperPreferenceKey.managesChargeInhibit)
      }
    }
    reply(result.success, result.observedInhibited, result.backend, result.error)
  }

  func prepareForRemoval(
    reply: @escaping (Bool, Bool, Bool, String?) -> Void
  ) {
    respond(reply: reply) {
      if self.defaults.bool(forKey: HelperPreferenceKey.managesChargeInhibit) {
        _ = self.chargeController.setInhibited(false, limitPercent: 100)
        self.defaults.removeObject(forKey: HelperPreferenceKey.managesChargeInhibit)
      }
      if self.defaults.bool(forKey: HelperPreferenceKey.managesSleepDisabled) {
        let previousValue = self.defaults.bool(
          forKey: HelperPreferenceKey.previousSleepDisabled
        )
        _ = try self.runPMSet([
          "-a", "disablesleep", previousValue ? "1" : "0",
        ])
        self.clearManagedSleepState()
      }
      return try self.queryState()
    }
  }

  private func respond(
    reply: @escaping (Bool, Bool, Bool, String?) -> Void,
    operation: () throws -> PowerState
  ) {
    do {
      guard getuid() == 0 else { throw HelperError.notRoot }
      let state = try operation()
      reply(true, state.lowPowerEnabled, state.sleepDisabled, nil)
    } catch {
      let fallback = try? queryState()
      reply(
        false,
        fallback?.lowPowerEnabled ?? false,
        fallback?.sleepDisabled ?? false,
        error.localizedDescription
      )
    }
  }

  private func validateProcess(
    pid: Int32,
    startTimeMicroseconds: Int64,
    ownerUID: UInt32,
    executablePath: String
  ) throws {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else {
      throw HelperError.staleProcess
    }
    var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
    guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else {
      throw HelperError.staleProcess
    }
    let observedMicroseconds = Int64(info.pbi_start_tvsec) * 1_000_000
      + Int64(info.pbi_start_tvusec)
    guard observedMicroseconds == startTimeMicroseconds,
      info.pbi_uid == ownerUID,
      String(cString: path) == executablePath
    else { throw HelperError.staleProcess }
  }

  private func clearManagedSleepState() {
    defaults.removeObject(forKey: HelperPreferenceKey.managesSleepDisabled)
    defaults.removeObject(forKey: HelperPreferenceKey.previousSleepDisabled)
  }

  private func queryState() throws -> PowerState {
    let custom = try runPMSet(["-g", "custom"]).output
    let powerSource = try runPMSet(["-g", "ps"]).output
    let system = try runPMSet(["-g"]).output
    let key = try powerModeKey(from: custom)
    let sourceHeader =
      powerSource.localizedCaseInsensitiveContains("Battery Power")
      ? "Battery Power:" : "AC Power:"
    let currentMode =
      value(for: key, in: custom, section: sourceHeader)
      ?? firstValue(for: key, in: custom)
      ?? 0
    let sleepDisabled = firstValue(for: "SleepDisabled", in: system) == 1

    return PowerState(
      lowPowerEnabled: currentMode == 1,
      sleepDisabled: sleepDisabled
    )
  }

  private func powerModeKey(from output: String) throws -> String {
    if firstValue(for: "powermode", in: output) != nil {
      return "powermode"
    }
    if firstValue(for: "lowpowermode", in: output) != nil {
      return "lowpowermode"
    }
    throw HelperError.unsupportedPowerMode
  }

  private func value(for key: String, in output: String, section: String) -> Int? {
    var isInSection = false
    for line in output.split(whereSeparator: \.isNewline) {
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if trimmed.hasSuffix("Power:") {
        isInSection = trimmed == section
        continue
      }
      if isInSection, let value = parsedValue(for: key, line: trimmed) {
        return value
      }
    }
    return nil
  }

  private func firstValue(for key: String, in output: String) -> Int? {
    for line in output.split(whereSeparator: \.isNewline) {
      if let value = parsedValue(for: key, line: String(line)) {
        return value
      }
    }
    return nil
  }

  private func parsedValue(for key: String, line: String) -> Int? {
    let fields = line.split(whereSeparator: \.isWhitespace)
    guard fields.count >= 2 else { return nil }
    guard fields[0].caseInsensitiveCompare(key) == .orderedSame else { return nil }
    return Int(fields[1])
  }

  private func observedSystemTimeZone() throws -> String {
    let output = try runSystemSetup(["-gettimezone"]).output
    guard let identifier = SystemTimeZoneCommand.observedIdentifier(from: output) else {
      throw HelperError.commandFailed("systemsetup returned an unreadable time zone.")
    }
    return identifier
  }

  private func runPMSet(_ arguments: [String]) throws -> ProcessResult {
    try runProcess(executablePath: "/usr/bin/pmset", arguments: arguments)
  }

  private func runSystemSetup(_ arguments: [String]) throws -> ProcessResult {
    try runProcess(executablePath: SystemTimeZoneCommand.executablePath, arguments: arguments)
  }

  private func runProcess(executablePath: String, arguments: [String]) throws -> ProcessResult {
    let process = Process()
    let outputPipe = Pipe()
    let errorPipe = Pipe()
    process.executableURL = URL(fileURLWithPath: executablePath)
    process.arguments = arguments
    process.standardOutput = outputPipe
    process.standardError = errorPipe
    try process.run()

    let group = DispatchGroup()
    let lock = NSLock()
    var outputData = Data()
    var errorData = Data()
    group.enter()
    DispatchQueue.global(qos: .utility).async {
      let data = outputPipe.fileHandleForReading.readDataToEndOfFile()
      lock.lock(); outputData = data; lock.unlock()
      group.leave()
    }
    group.enter()
    DispatchQueue.global(qos: .utility).async {
      let data = errorPipe.fileHandleForReading.readDataToEndOfFile()
      lock.lock(); errorData = data; lock.unlock()
      group.leave()
    }
    process.waitUntilExit()
    group.wait()
    lock.lock()
    let capturedOutput = outputData
    let capturedError = errorData
    lock.unlock()

    let result = ProcessResult(
      status: process.terminationStatus,
      output: String(decoding: capturedOutput, as: UTF8.self),
      error: String(decoding: capturedError, as: UTF8.self)
    )
    guard result.status == 0 else {
      let message = result.error.trimmingCharacters(in: .whitespacesAndNewlines)
      let executableName = URL(fileURLWithPath: executablePath).lastPathComponent
      throw HelperError.commandFailed(
        message.isEmpty ? "\(executableName) failed with status \(result.status)." : message
      )
    }
    return result
  }
}

private final class PowerHelperListenerDelegate: NSObject, NSXPCListenerDelegate {
  private struct ClientRequirement {
    let codeRequirement: SecRequirement
    let teamIdentifier: String?
  }

  private let expectedClientRequirement: ClientRequirement?

  override init() {
    self.expectedClientRequirement = Self.loadExpectedClientRequirement()
    super.init()
  }

  func listener(
    _ listener: NSXPCListener,
    shouldAcceptNewConnection connection: NSXPCConnection
  ) -> Bool {
    guard let expectedClientRequirement else {
      NSLog("MenuCueHelper rejected XPC connection: missing client requirement")
      return false
    }
    guard Self.validate(connection: connection, expected: expectedClientRequirement) else {
      NSLog(
        "MenuCueHelper rejected unauthorized XPC client pid %d",
        connection.processIdentifier
      )
      return false
    }

    connection.exportedInterface = NSXPCInterface(with: PowerHelperProtocol.self)
    connection.exportedObject = PowerHelperService()
    connection.invalidationHandler = {
      NSLog("MenuCueHelper XPC connection invalidated")
    }
    connection.interruptionHandler = {
      NSLog("MenuCueHelper XPC connection interrupted")
    }
    connection.resume()
    return true
  }

  private static func loadExpectedClientRequirement() -> ClientRequirement? {
    guard
      let helperURL = PowerHelperExecutableLocation.currentExecutableURL()
    else { return nil }
    let mainExecutableURL = PowerHelperConstants.mainExecutableURL(
      forHelperExecutable: helperURL
    )

    var staticCode: SecStaticCode?
    guard SecStaticCodeCreateWithPath(mainExecutableURL as CFURL, [], &staticCode) == errSecSuccess,
      let staticCode
    else {
      return nil
    }

    var signingInfo: CFDictionary?
    guard SecCodeCopySigningInformation(
      staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &signingInfo) == errSecSuccess,
      let info = signingInfo as? [String: Any],
      info[kSecCodeInfoIdentifier as String] as? String == PowerHelperConstants.mainAppBundleIdentifier
    else { return nil }
    let appTeamIdentifier = info[kSecCodeInfoTeamIdentifier as String] as? String

    var helperCode: SecStaticCode?
    var helperSigningInfo: CFDictionary?
    guard SecStaticCodeCreateWithPath(helperURL as CFURL, [], &helperCode) == errSecSuccess,
      let helperCode,
      SecCodeCopySigningInformation(
        helperCode, SecCSFlags(rawValue: kSecCSSigningInformation), &helperSigningInfo) == errSecSuccess
    else { return nil }
    let helperTeamIdentifier = (helperSigningInfo as? [String: Any])?[
      kSecCodeInfoTeamIdentifier as String] as? String
    if let helperTeamIdentifier, appTeamIdentifier != helperTeamIdentifier { return nil }

    var requirement: SecRequirement?
    guard SecCodeCopyDesignatedRequirement(staticCode, [], &requirement) == errSecSuccess,
      let requirement
    else { return nil }
    return ClientRequirement(
      codeRequirement: requirement,
      teamIdentifier: helperTeamIdentifier ?? appTeamIdentifier)
  }

  private static func validate(
    connection: NSXPCConnection,
    expected: ClientRequirement
  ) -> Bool {
    let attributes =
      [
        kSecGuestAttributePid as String: NSNumber(value: connection.processIdentifier)
      ] as CFDictionary
    var guestCode: SecCode?
    guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &guestCode) == errSecSuccess,
      let guestCode
    else {
      return false
    }
    guard SecCodeCheckValidity(guestCode, [], expected.codeRequirement) == errSecSuccess else {
      return false
    }
    var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
    guard proc_pidpath(connection.processIdentifier, &path, UInt32(path.count)) > 0 else {
      return false
    }
    let guestURL = URL(fileURLWithPath: String(cString: path))
    var staticGuestCode: SecStaticCode?
    var signingInfo: CFDictionary?
    guard SecStaticCodeCreateWithPath(guestURL as CFURL, [], &staticGuestCode) == errSecSuccess,
      let staticGuestCode,
      SecCodeCopySigningInformation(
        staticGuestCode, SecCSFlags(rawValue: kSecCSSigningInformation), &signingInfo) == errSecSuccess,
      let info = signingInfo as? [String: Any],
      info[kSecCodeInfoIdentifier as String] as? String == PowerHelperConstants.mainAppBundleIdentifier
    else { return false }
    guard let expectedTeam = expected.teamIdentifier else { return true }
    return info[kSecCodeInfoTeamIdentifier as String] as? String == expectedTeam
  }
}

if CommandLine.arguments.dropFirst().contains("--print-executable-path") {
  guard let executableURL = PowerHelperExecutableLocation.currentExecutableURL() else {
    exit(EXIT_FAILURE)
  }
  print(executableURL.path)
  exit(EXIT_SUCCESS)
}

private let delegate = PowerHelperListenerDelegate()
private let listener = NSXPCListener(
  machServiceName: PowerHelperConstants.machServiceName
)
listener.delegate = delegate
listener.resume()
RunLoop.current.run()
