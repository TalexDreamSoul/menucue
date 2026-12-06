import AppKit
import Combine
import Foundation
import IOKit.ps
import MenuCueHelperProtocol

struct ChargeLimitSettings: Codable, Equatable, Sendable {
  var isEnabled: Bool
  var limitPercent: Int
  var sailingDeltaPercent: Int
  var pauseOnHighTemperatureCelsius: Double
  var notifyOnLimitOrHeat: Bool
  var isTopUpActive: Bool

  static let `default` = ChargeLimitSettings(
    isEnabled: false,
    limitPercent: 80,
    sailingDeltaPercent: 5,
    pauseOnHighTemperatureCelsius: 40,
    notifyOnLimitOrHeat: true,
    isTopUpActive: false
  )

  init(
    isEnabled: Bool = false,
    limitPercent: Int = 80,
    sailingDeltaPercent: Int = 5,
    pauseOnHighTemperatureCelsius: Double = 40,
    notifyOnLimitOrHeat: Bool = true,
    isTopUpActive: Bool = false
  ) {
    self.isEnabled = isEnabled
    self.limitPercent = limitPercent
    self.sailingDeltaPercent = sailingDeltaPercent
    self.pauseOnHighTemperatureCelsius = pauseOnHighTemperatureCelsius
    self.notifyOnLimitOrHeat = notifyOnLimitOrHeat
    self.isTopUpActive = isTopUpActive
  }

  private enum CodingKeys: String, CodingKey {
    case isEnabled
    case limitPercent
    case sailingDeltaPercent
    case pauseOnHighTemperatureCelsius
    case notifyOnLimitOrHeat
    case isTopUpActive
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? false
    limitPercent = try container.decodeIfPresent(Int.self, forKey: .limitPercent) ?? 80
    sailingDeltaPercent = try container.decodeIfPresent(Int.self, forKey: .sailingDeltaPercent) ?? 5
    pauseOnHighTemperatureCelsius =
      try container.decodeIfPresent(Double.self, forKey: .pauseOnHighTemperatureCelsius) ?? 40
    notifyOnLimitOrHeat =
      try container.decodeIfPresent(Bool.self, forKey: .notifyOnLimitOrHeat) ?? true
    isTopUpActive = try container.decodeIfPresent(Bool.self, forKey: .isTopUpActive) ?? false
  }

  var normalized: ChargeLimitSettings {
    let clampedLimit = ChargeLimitCommand.clampedLimitPercent(limitPercent)
    let clampedDelta = min(15, max(0, sailingDeltaPercent))
    let clampedTemp: Double
    if pauseOnHighTemperatureCelsius <= 0 {
      clampedTemp = 0
    } else {
      clampedTemp = min(48, max(35, pauseOnHighTemperatureCelsius.rounded()))
    }
    return ChargeLimitSettings(
      isEnabled: isEnabled,
      limitPercent: clampedLimit,
      sailingDeltaPercent: clampedDelta,
      pauseOnHighTemperatureCelsius: clampedTemp,
      notifyOnLimitOrHeat: notifyOnLimitOrHeat,
      isTopUpActive: isEnabled ? isTopUpActive : false
    )
  }

  /// Lower sailing resume threshold (`limitPercent - sailingDeltaPercent`), floored at 50%.
  var resumePercent: Int {
    max(50, normalized.limitPercent - normalized.sailingDeltaPercent)
  }
}

enum ChargeLimitInhibitReason: Equatable, Sendable {
  case limitReached
  case highTemperature(Double)
}

enum ChargeLimitAllowReason: Equatable, Sendable {
  case disabled
  case topUpActive
  case onBattery
  case belowResumeThreshold
  case cooledDown
}

enum ChargeLimitDecision: Equatable, Sendable {
  case inhibit(ChargeLimitInhibitReason)
  case allow(ChargeLimitAllowReason)
  case keep

  var targetInhibited: Bool? {
    switch self {
    case .inhibit: return true
    case .allow: return false
    case .keep: return nil
    }
  }
}

/// Pure, deterministic evaluator for charge limiting, sailing hysteresis, thermal protection,
/// and one-shot top-up overrides.
enum ChargeLimitEvaluator {
  static func shouldAutoClearTopUp(battery: BatteryStatus, settings: ChargeLimitSettings) -> Bool {
    guard settings.isTopUpActive else { return false }
    if battery.isOnAC == false { return true }
    if battery.percentage >= 99 { return true }
    return false
  }

  static func evaluate(
    battery: BatteryStatus,
    settings: ChargeLimitSettings,
    currentlyInhibited: Bool
  ) -> ChargeLimitDecision {
    let normalized = settings.normalized
    guard normalized.isEnabled else {
      return .allow(.disabled)
    }
    guard battery.isOnAC == true else {
      return .allow(.onBattery)
    }
    if normalized.pauseOnHighTemperatureCelsius > 0,
       let temp = battery.telemetry?.temperatureCelsius
    {
      if temp >= normalized.pauseOnHighTemperatureCelsius {
        return .inhibit(.highTemperature(temp))
      }
      // Require 2°C hysteresis before resuming after thermal pause.
      if currentlyInhibited && temp > normalized.pauseOnHighTemperatureCelsius - 2.0
        && battery.percentage < normalized.limitPercent
      {
        return .keep
      }
    }
    if normalized.isTopUpActive {
      return .allow(.topUpActive)
    }
    if battery.percentage >= normalized.limitPercent {
      return .inhibit(.limitReached)
    }
    if currentlyInhibited {
      if battery.percentage <= normalized.resumePercent {
        return .allow(.belowResumeThreshold)
      }
      return .keep
    }
    return .allow(.belowResumeThreshold)
  }
}

/// Event-driven battery charge limit & thermal guard service.
///
/// Reacts to macOS `IOPSNotificationCreateRunLoopSource` power-source changes with zero
/// background polling overhead. Drives `MenuCueHelper`'s verified SMC backends (`CHTE`,
/// `CH0B/CH0C`, `BCLM`) when available, and degrades honestly to smart guard notifications
/// + macOS native Battery Settings guidance on firmware-locked macOS 27+ Macs.
final class BatteryChargeLimitService: ObservableObject {
  @Published private(set) var lastDecision: ChargeLimitDecision = .allow(.disabled)
  @Published private(set) var isHardwareInhibited = false
  @Published private(set) var lastStatusMessage: String?

  private let helper: PowerHelperManager
  private let batteryProvider: () -> BatteryStatus?
  private var settings: ChargeLimitSettings = .default
  private var powerSourceRunLoopSource: CFRunLoopSource?
  private var lastNotifiedLimitKey: String?
  private var onSettingsMutation: (((inout ChargeLimitSettings) -> Void) -> Void)?
  private var onCue: ((_ title: String, _ detail: String, _ icon: String, _ isWarning: Bool) -> Void)?

  init(
    helper: PowerHelperManager,
    batteryProvider: @escaping () -> BatteryStatus? = {
      try? SystemPowerDiagnosticsProbe().batteryStatus()
    }
  ) {
    self.helper = helper
    self.batteryProvider = batteryProvider
  }

  deinit {
    stopObservingPowerSource()
  }

  func configure(
    settings: ChargeLimitSettings,
    onSettingsMutation: @escaping ((inout ChargeLimitSettings) -> Void) -> Void,
    onCue: @escaping (_ title: String, _ detail: String, _ icon: String, _ isWarning: Bool) -> Void
  ) {
    self.onSettingsMutation = onSettingsMutation
    self.onCue = onCue
    apply(settings: settings)
  }

  func apply(settings newSettings: ChargeLimitSettings) {
    let normalized = newSettings.normalized
    let previous = self.settings
    self.settings = normalized

    if normalized.isEnabled {
      startObservingPowerSource()
      if helper.registrationState.isEnabled, helper.supportsChargeLimit, helper.chargeLimitSupported == nil {
        helper.queryChargeLimitState { [weak self] _ in
          self?.evaluateNow()
        }
      } else {
        evaluateNow()
      }
    } else {
      stopObservingPowerSource()
      lastNotifiedLimitKey = nil
      lastDecision = .allow(.disabled)
      if previous.isEnabled || helper.chargeInhibited || isHardwareInhibited {
        releaseHardwareInhibitIfNeeded()
      }
    }
  }

  func evaluate(battery: BatteryStatus? = nil) {
    guard let current = battery ?? batteryProvider() else { return }

    if ChargeLimitEvaluator.shouldAutoClearTopUp(battery: current, settings: settings) {
      let reachedFull = current.percentage >= 99 && current.isOnAC == true
      settings.isTopUpActive = false
      onSettingsMutation? { $0.isTopUpActive = false }
      if reachedFull, settings.notifyOnLimitOrHeat {
        onCue?(
          L10n.string("Top-Up Complete"),
          L10n.format("Battery reached %d%%. Charge limit resumed.", current.percentage),
          "battery.100percent.bolt",
          false
        )
      }
    }

    let currentlyInhibited = helper.chargeInhibited || isHardwareInhibited
    let decision = ChargeLimitEvaluator.evaluate(
      battery: current,
      settings: settings,
      currentlyInhibited: currentlyInhibited
    )
    lastDecision = decision

    guard let wantInhibited = decision.targetInhibited else { return }

    if wantInhibited {
      maybeEmitCue(for: decision, battery: current)
    } else if current.isOnAC == false {
      lastNotifiedLimitKey = nil
    }

    guard helper.registrationState.isEnabled,
          helper.supportsChargeLimit,
          helper.chargeLimitSupported != false
    else { return }

    if wantInhibited != currentlyInhibited {
      helper.setChargeInhibited(wantInhibited, limitPercent: settings.limitPercent) { [weak self] result in
        guard let self else { return }
        switch result {
        case .success(let observed):
          self.isHardwareInhibited = observed
          self.lastStatusMessage = nil
        case .failure(let error):
          self.lastStatusMessage = error.localizedDescription
        }
      }
    }
  }

  func evaluateNow() {
    evaluate(battery: nil)
  }

  func stop() {
    stopObservingPowerSource()
    releaseHardwareInhibitIfNeeded()
  }

  static func openSystemBatterySettings() {
    let urls = [
      "x-apple.systempreferences:com.apple.Battery-Settings.extension",
      "x-apple.systempreferences:com.apple.preference.battery",
    ]
    for raw in urls {
      if let url = URL(string: raw), NSWorkspace.shared.open(url) {
        return
      }
    }
  }

  private func releaseHardwareInhibitIfNeeded() {
    isHardwareInhibited = false
    guard helper.registrationState.isEnabled,
          helper.supportsChargeLimit,
          helper.chargeLimitSupported == true,
          helper.chargeInhibited
    else { return }
    helper.setChargeInhibited(false, limitPercent: 100) { [weak self] _ in
      self?.isHardwareInhibited = false
    }
  }

  private func maybeEmitCue(for decision: ChargeLimitDecision, battery: BatteryStatus) {
    guard settings.notifyOnLimitOrHeat else { return }
    switch decision {
    case .inhibit(.limitReached):
      let key = "limit-\(settings.limitPercent)"
      guard lastNotifiedLimitKey != key else { return }
      lastNotifiedLimitKey = key
      if helper.chargeLimitSupported == true {
        onCue?(
          L10n.format("Charge Limit Active (%d%%)", settings.limitPercent),
          L10n.string("Switching to direct AC power to protect battery health."),
          "bolt.shield.fill",
          false
        )
      } else {
        onCue?(
          L10n.format("Battery Reached %d%%", battery.percentage),
          L10n.string("Unplug or enable native macOS Charge Limit (80%) in Battery Settings."),
          "battery.75percent",
          false
        )
      }
    case .inhibit(.highTemperature(let temp)):
      let key = "heat-\(Int(settings.pauseOnHighTemperatureCelsius))"
      guard lastNotifiedLimitKey != key else { return }
      lastNotifiedLimitKey = key
      onCue?(
        L10n.string("Battery Thermal Guard"),
        L10n.format("Battery temperature reached %@. Charging paused for safety.", String(format: "%.1f°C", temp)),
        "thermometer.high",
        true
      )
    case .allow, .keep:
      break
    }
  }

  private func startObservingPowerSource() {
    guard powerSourceRunLoopSource == nil else { return }
    let context = Unmanaged.passUnretained(self).toOpaque()
    guard let source = IOPSNotificationCreateRunLoopSource(
      { rawContext in
        guard let rawContext else { return }
        let service = Unmanaged<BatteryChargeLimitService>.fromOpaque(rawContext).takeUnretainedValue()
        DispatchQueue.main.async {
          service.evaluateNow()
        }
      },
      context
    )?.takeRetainedValue() else { return }
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    powerSourceRunLoopSource = source
  }

  private func stopObservingPowerSource() {
    guard let source = powerSourceRunLoopSource else { return }
    CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
    powerSourceRunLoopSource = nil
  }
}
