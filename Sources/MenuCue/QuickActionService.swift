import AppKit
import ApplicationServices
import Combine
import Foundation
import SwiftUI

private struct QuickActionProcessResult {
  let status: Int32
  let standardOutput: String
  let standardError: String
}

private enum QuickActionExecutionError: LocalizedError {
  case missingExecutable(String)
  case processFailed(String)
  case permissionRequired(String)
  case unavailable(String)

  var errorDescription: String? {
    switch self {
    case .missingExecutable(let path):
      return L10n.format("Required system tool is unavailable: %@", path)
    case .processFailed(let message):
      return L10n.format("Action failed: %@", message)
    case .permissionRequired(let message):
      return L10n.format("Permission required: %@", message)
    case .unavailable(let message):
      return L10n.format("%@", message)
    }
  }
}

protocol AccessibilityPermissionRequesting {
  var status: AccessibilityPermissionStatus { get }
  var accessibilitySettingsURL: URL { get }

  func requestAccess() -> Bool
}

extension AccessibilityPermissionRequesting {
  var status: AccessibilityPermissionStatus { .denied }

  var accessibilitySettingsURL: URL {
    SystemAccessibilityPermissionRequester.privacyAccessibilitySettingsURL
  }
}

struct SystemAccessibilityPermissionRequester: AccessibilityPermissionRequesting {
  static let privacyAccessibilitySettingsURL = URL(
    string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
  )!

  var status: AccessibilityPermissionStatus {
    AXIsProcessTrusted() ? .granted : .denied
  }

  var accessibilitySettingsURL: URL { Self.privacyAccessibilitySettingsURL }

  func requestAccess() -> Bool {
    let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
    let options = [promptKey: true] as CFDictionary
    return AXIsProcessTrustedWithOptions(options)
  }
}

protocol KeyboardEventBlocking: AnyObject {
  func start(
    accessibilityPermissionRequester: AccessibilityPermissionRequesting,
    onEscapeHeld: @escaping () -> Void
  ) -> KeyboardEventBlockerStartResult
  func stop()
}

final class QuickActionService: ObservableObject {
  @Published private(set) var states: [BuiltInQuickActionID: QuickActionState]
  @Published private(set) var shortcuts: [String] = []
  @Published private(set) var feedbackMessage: String?

  private let appearanceService: AppearanceService
  private let accessibilityPermissionRequester: AccessibilityPermissionRequesting
  let powerHelperManager: PowerHelperManager
  private var keepAwakeProcess: Process?

  /// The pid of the `caffeinate` this app started, or `nil` when Keep Awake is off.
  ///
  /// Published so the power pane can say "this is us" rather than reporting our own
  /// assertion as some unidentified program holding the Mac awake.
  @Published private(set) var keepAwakePID: Int32?
  private var appearanceObserver: NSObjectProtocol?
  private let cleaningController: CleaningModeController
  private var cancellables: Set<AnyCancellable> = []

  init(
    appearanceService: AppearanceService,
    accessibilityPermissionRequester: AccessibilityPermissionRequesting =
      SystemAccessibilityPermissionRequester(),
    keyboardEventBlockerFactory: (() -> any KeyboardEventBlocking)? = nil
  ) {
    self.appearanceService = appearanceService
    self.accessibilityPermissionRequester = accessibilityPermissionRequester
    self.cleaningController = CleaningModeController(
      accessibilityPermissionRequester: accessibilityPermissionRequester,
      keyboardEventBlockerFactory: keyboardEventBlockerFactory ?? { KeyboardEventBlocker() }
    )
    self.powerHelperManager = PowerHelperManager()
    self.states = Dictionary(
      uniqueKeysWithValues: BuiltInQuickActionID.allCases.map { ($0, .available) }
    )
    cleaningController.onStateChange = { [weak self] in
      self?.refreshCleaningStates()
    }
    appearanceObserver = DistributedNotificationCenter.default.addObserver(
      forName: Notification.Name("AppleInterfaceThemeChangedNotification"),
      object: nil,
      queue: .main
    ) { [weak self] _ in
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
        self?.refreshDarkModeState()
      }
    }
    powerHelperManager.objectWillChange
      .sink { [weak self] _ in
        DispatchQueue.main.async {
          self?.refreshPowerStates()
        }
      }
      .store(in: &cancellables)
    refreshAll()
  }

  deinit {
    if let appearanceObserver {
      DistributedNotificationCenter.default.removeObserver(appearanceObserver)
    }
    keepAwakeProcess?.terminate()
    cleaningController.stop()
  }

  var accessibilityPermissionStatus: AccessibilityPermissionStatus {
    accessibilityPermissionRequester.status
  }

  var accessibilitySettingsURL: URL {
    accessibilityPermissionRequester.accessibilitySettingsURL
  }

  var catalogItems: [QuickActionItem] {
    ActionCatalog
      .quickActionReferences(surface: .panel, shortcuts: shortcuts)
      .map(item(for:))
  }

  func pinnedItems(for references: [QuickActionReference]) -> [QuickActionItem] {
    references.map(item(for:))
  }

  func item(for reference: QuickActionReference) -> QuickActionItem {
    switch reference {
    case .builtIn(let actionID):
      return QuickActionItem(
        reference: reference,
        title: actionID.title,
        systemImage: actionID.systemImage,
        kind: actionID.kind,
        isDestructive: actionID.isDestructive,
        state: states[actionID] ?? .available
      )
    case .shortcut(let name):
      let exists = shortcuts.contains(name)
      let availability =
        exists
        ? QuickActionAvailability.available
        : .unavailable(L10n.string("This Shortcut was renamed or deleted in Apple Shortcuts."))
      return QuickActionItem(
        reference: reference,
        title: name,
        systemImage: "command.square.fill",
        kind: .button,
        isDestructive: false,
        state: QuickActionState(
          availability: availability,
          isOn: nil,
          isRunning: false
        )
      )
    }
  }

  func isAvailable(_ reference: QuickActionReference) -> Bool {
    item(for: reference).state.availability.isAvailable
  }

  func refreshAll() {
    powerHelperManager.refreshStatus()
    refreshImmediateStates()
    DispatchQueue.global(qos: .utility).async {
      let snapshot = Self.loadSystemSnapshot()
      DispatchQueue.main.async { [weak self] in
        self?.apply(snapshot)
      }
    }
  }

  func perform(_ reference: QuickActionReference) {
    if case .builtIn(let actionID) = reference,
      actionID == .lowPowerMode || actionID == .preventLidSleep,
      !powerHelperManager.registrationState.isEnabled
    {
      powerHelperManager.requestRegistration()
      refreshPowerStates()
      setFeedback(powerHelperManager.registrationState.detail)
      return
    }
    let selectedItem = item(for: reference)
    guard selectedItem.state.availability.isAvailable else {
      if let settingsURL = selectedItem.state.availability.settingsURL {
        WorkspaceOpener.openSettings(settingsURL)
      }
      setFeedback(
        selectedItem.state.availability.reason ?? L10n.string("This action is unavailable.")
      )
      return
    }

    switch reference {
    case .shortcut(let name):
      performProcessBacked(reference: reference) {
        _ = try Self.runProcess("/usr/bin/shortcuts", arguments: ["run", name])
        return L10n.format("Ran %@.", name)
      }
    case .builtIn(let actionID):
      perform(actionID)
    }
  }

  func openRemediation(for actionID: BuiltInQuickActionID) {
    if actionID == .lowPowerMode || actionID == .preventLidSleep {
      powerHelperManager.requestRegistration()
      refreshPowerStates()
      return
    }
    guard let settingsURL = states[actionID]?.availability.settingsURL else { return }
    WorkspaceOpener.openSettings(settingsURL)
  }

  private func perform(_ actionID: BuiltInQuickActionID) {
    switch actionID {
    case .turnOffDisplays:
      performProcessBacked(reference: .builtIn(actionID)) {
        _ = try Self.runProcess("/usr/bin/pmset", arguments: ["displaysleepnow"])
        return L10n.string("Displays are sleeping.")
      }
    case .lowPowerMode:
      performPowerToggle(actionID, target: !powerHelperManager.lowPowerModeEnabled)
    case .preventLidSleep:
      let target = !powerHelperManager.sleepDisabled
      guard !target || confirmLidSleepRisk() else { return }
      performPowerToggle(actionID, target: target)
    case .hideNotch:
      let availability = states[actionID]?.availability
      if let settingsURL = availability?.settingsURL {
        WorkspaceOpener.openSettings(settingsURL)
      }
      setFeedback(availability?.reason ?? L10n.string("This action is unavailable."))
    case .darkMode:
      let target = !(states[actionID]?.isOn ?? false)
      appearanceService.setSystemDarkMode(target)
      refreshDarkModeState()
      setFeedback(
        target
          ? L10n.string("Dark Mode enabled.")
          : L10n.string("Dark Mode disabled.")
      )
    case .lockScreen:
      guard accessibilityPermissionRequester.status == .granted else {
        refreshLockScreenState()
        setFeedback(lockScreenAccessibilityDeniedMessage)
        return
      }
      performProcessBacked(reference: .builtIn(actionID)) {
        let source =
          "tell application \"System Events\" to keystroke \"q\" using {control down, command down}"
        try Self.runAppleScript(source)
        return L10n.string("Screen locked.")
      }
    case .keepScreenOn:
      toggleKeepAwake()
    case .screenSaver:
      startScreenSaver()
    case .hideDesktopIcons:
      togglePreference(
        actionID: actionID,
        domain: "com.apple.finder",
        key: "CreateDesktop",
        processToRestart: "Finder",
        storedValueWhenOn: false
      )
    case .autoHideDock:
      togglePreference(
        actionID: actionID,
        domain: "com.apple.dock",
        key: "autohide",
        processToRestart: "Dock",
        storedValueWhenOn: true
      )
    case .autoHideMenuBar:
      togglePreference(
        actionID: actionID,
        domain: "NSGlobalDomain",
        key: "_HIHideMenuBar",
        processToRestart: "SystemUIServer",
        storedValueWhenOn: true
      )
    case .cleaningMode:
      if cleaningController.isActive && cleaningController.isHUDMinimized {
        cleaningController.setHUDMinimized(false)
        refreshCleaningStates()
        return
      }
      switch cleaningController.start() {
      case .started:
        refreshCleaningStates()
      case .accessibilityDenied:
        refreshCleaningStates()
        setFeedback(cleaningModeAccessibilityDeniedMessage)
      case .eventTapUnavailable:
        refreshCleaningStates()
        setFeedback(L10n.string("Cleaning Mode could not start because macOS did not make the keyboard event tap available."))
      }
    case .emptyTrash:
      performProcessBacked(reference: .builtIn(actionID)) {
        let removedCount = try Self.emptyUserTrash()
        return removedCount == 1
          ? L10n.string("Removed 1 trash item.")
          : L10n.format("Removed %d trash items.", removedCount)
      }
    }
  }

  private func toggleKeepAwake() {
    if let process = keepAwakeProcess, process.isRunning {
      keepAwakePID = nil
      process.terminate()
      keepAwakeProcess = nil
      setState(.keepScreenOn, isOn: false, isRunning: false)
      setFeedback(L10n.string("Keep Screen On disabled."))
      return
    }

    guard FileManager.default.isExecutableFile(atPath: "/usr/bin/caffeinate") else {
      setFeedback(L10n.string("The caffeinate system tool is unavailable."))
      return
    }

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
    process.arguments = ["-di"]
    process.terminationHandler = { [weak self, weak process] _ in
      DispatchQueue.main.async {
        guard self?.keepAwakeProcess === process else { return }
        self?.keepAwakeProcess = nil
        self?.keepAwakePID = nil
        self?.setState(.keepScreenOn, isOn: false, isRunning: false)
      }
    }

    do {
      try process.run()
      keepAwakeProcess = process
      keepAwakePID = process.processIdentifier
      setState(.keepScreenOn, isOn: true, isRunning: false)
      setFeedback(L10n.string("Keep Screen On enabled."))
    } catch {
      setFeedback(Self.localizedActionError(error))
    }
  }

  private func startScreenSaver() {
    let candidatePaths = [
      "/System/Library/CoreServices/ScreenSaverEngine.app",
      "/System/Library/Frameworks/ScreenSaver.framework/Versions/A/Resources/ScreenSaverEngine.app",
    ]
    guard let path = candidatePaths.first(where: { FileManager.default.fileExists(atPath: $0) })
    else {
      setFeedback(L10n.string("Screen Saver is unavailable on this macOS version."))
      return
    }
    WorkspaceOpener.openApplication(at: URL(fileURLWithPath: path)) { [weak self] error in
      DispatchQueue.main.async {
        if let error {
          self?.setFeedback(Self.localizedActionError(error))
        }
      }
    }
  }

  private func togglePreference(
    actionID: BuiltInQuickActionID,
    domain: String,
    key: String,
    processToRestart: String,
    storedValueWhenOn: Bool
  ) {
    let currentOn = states[actionID]?.isOn ?? false
    let targetOn = !currentOn
    let storedTarget = targetOn == storedValueWhenOn
    performProcessBacked(reference: .builtIn(actionID)) {
      _ = try Self.runProcess(
        "/usr/bin/defaults",
        arguments: ["write", domain, key, "-bool", storedTarget ? "true" : "false"]
      )
      _ = try? Self.runProcess("/usr/bin/killall", arguments: [processToRestart])
      return targetOn
        ? L10n.format("%@ enabled.", actionID.title)
        : L10n.format("%@ disabled.", actionID.title)
    }
  }

  private func performProcessBacked(
    reference: QuickActionReference,
    operation: @escaping () throws -> String
  ) {
    setRunning(reference, true)
    DispatchQueue.global(qos: .userInitiated).async {
      do {
        let message = try operation()
        DispatchQueue.main.async { [weak self] in
          self?.setFeedback(message)
          self?.setRunning(reference, false)
          self?.refreshAll()
        }
      } catch {
        DispatchQueue.main.async { [weak self] in
          self?.setFeedback(Self.localizedActionError(error))
          self?.setRunning(reference, false)
          self?.refreshAll()
        }
      }
    }
  }

  private func refreshImmediateStates() {
    refreshDarkModeState()
    refreshLockScreenState()
    setState(.keepScreenOn, isOn: keepAwakeProcess?.isRunning == true, isRunning: false)
    refreshCleaningStates()

    refreshPowerStates()

    let hasNotchedDisplay = NSScreen.screens.contains { $0.safeAreaInsets.top > 0 }
    let notchReason =
      hasNotchedDisplay
      ? L10n.string("This build has no reliable public system-wide notch-hiding mechanism.")
      : L10n.string("No notched built-in display is connected.")
    states[.hideNotch] = QuickActionState(
      availability: .unavailable(
        notchReason,
        settingsURL: URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension")
      ),
      isOn: false,
      isRunning: false
    )
  }

  private func refreshPowerStates() {
    let availability: QuickActionAvailability
    if powerHelperManager.registrationState.isEnabled {
      availability = .available
    } else {
      availability = .unavailable(powerHelperManager.registrationState.detail)
    }

    states[.lowPowerMode] = QuickActionState(
      availability: availability,
      isOn: powerHelperManager.registrationState.isEnabled
        ? powerHelperManager.lowPowerModeEnabled
        : ProcessInfo.processInfo.isLowPowerModeEnabled,
      isRunning: powerHelperManager.isWorking
    )
    states[.preventLidSleep] = QuickActionState(
      availability: availability,
      isOn: powerHelperManager.sleepDisabled,
      isRunning: powerHelperManager.isWorking
    )
  }

  private func performPowerToggle(_ actionID: BuiltInQuickActionID, target: Bool) {
    setRunning(.builtIn(actionID), true)
    let completion: (Result<Void, Error>) -> Void = { [weak self] result in
      guard let self else { return }
      self.refreshPowerStates()
      switch result {
      case .success:
        let actionName = actionID.title
        self.setFeedback(
          target
            ? L10n.format("%@ enabled.", actionName)
            : L10n.format("%@ disabled.", actionName)
        )
      case .failure(let error):
        self.setFeedback(Self.localizedActionError(error))
      }
    }

    if actionID == .lowPowerMode {
      powerHelperManager.setLowPowerMode(target, completion: completion)
    } else {
      powerHelperManager.setSleepDisabled(target, completion: completion)
    }
  }

  private func confirmLidSleepRisk() -> Bool {
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = L10n.string("Keep Running With the Lid Closed?")
    alert.informativeText = L10n.string(
      "This prevents system sleep and can increase heat and battery use. Keep your Mac ventilated and do not place it in a bag while enabled."
    )
    alert.addButton(withTitle: L10n.string("Enable"))
    alert.addButton(withTitle: L10n.string("Cancel"))
    return alert.runModal() == .alertFirstButtonReturn
  }

  private func refreshDarkModeState() {
    setState(
      .darkMode,
      isOn: appearanceService.currentSystemDarkMode,
      isRunning: false
    )
  }

  private func refreshLockScreenState() {
    setState(
      .lockScreen,
      availability: lockScreenAvailability,
      isOn: nil,
      isRunning: false
    )
  }

  private var lockScreenAvailability: QuickActionAvailability {
    switch accessibilityPermissionRequester.status {
    case .granted:
      return .available
    case .denied:
      return .unavailable(
        lockScreenAccessibilityDeniedMessage,
        settingsURL: accessibilityPermissionRequester.accessibilitySettingsURL
      )
    }
  }

  private var lockScreenAccessibilityDeniedMessage: String {
    L10n.string(
      "Lock Screen requires Accessibility access. Open System Settings and turn on MenuCue under Privacy & Security → Accessibility."
    )
  }

  private func refreshCleaningStates() {
    setState(
      .cleaningMode,
      availability: cleaningModeAvailability,
      isOn: cleaningController.isActive,
      isRunning: false
    )
  }

  private var cleaningModeAvailability: QuickActionAvailability {
    switch accessibilityPermissionRequester.status {
    case .denied:
      return .unavailable(
        cleaningModeAccessibilityDeniedMessage,
        settingsURL: accessibilityPermissionRequester.accessibilitySettingsURL
      )
    case .granted:
      return .available
    }
  }

  private var cleaningModeAccessibilityDeniedMessage: String {
    L10n.string(
      "Cleaning Mode requires Accessibility access. Open System Settings and turn on MenuCue under Privacy & Security → Accessibility."
    )
  }

  private func apply(_ snapshot: QuickActionSystemSnapshot) {
    shortcuts = snapshot.shortcuts
    setState(.hideDesktopIcons, isOn: snapshot.desktopIconsHidden, isRunning: false)
    setState(.autoHideDock, isOn: snapshot.dockAutoHidden, isRunning: false)
    setState(.autoHideMenuBar, isOn: snapshot.menuBarAutoHidden, isRunning: false)
  }

  private func setState(
    _ actionID: BuiltInQuickActionID,
    availability: QuickActionAvailability? = nil,
    isOn: Bool?,
    isRunning: Bool
  ) {
    var state = states[actionID] ?? .available
    if let availability {
      state.availability = availability
    }
    state.isOn = isOn
    state.isRunning = isRunning
    states[actionID] = state
  }

  private func setRunning(_ reference: QuickActionReference, _ isRunning: Bool) {
    guard case .builtIn(let actionID) = reference else { return }
    var state = states[actionID] ?? .available
    state.isRunning = isRunning
    states[actionID] = state
  }

  private func setFeedback(_ message: String) {
    feedbackMessage = message
    DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
      guard self?.feedbackMessage == message else { return }
      self?.feedbackMessage = nil
    }
  }

  private static func loadSystemSnapshot() -> QuickActionSystemSnapshot {
    let createDesktop = readBooleanPreference(
      domain: "com.apple.finder",
      key: "CreateDesktop",
      defaultValue: true
    )
    let dockAutoHidden = readBooleanPreference(
      domain: "com.apple.dock",
      key: "autohide",
      defaultValue: false
    )
    let menuBarAutoHidden = readBooleanPreference(
      domain: "NSGlobalDomain",
      key: "_HIHideMenuBar",
      defaultValue: false
    )
    let shortcutResult = try? runProcess("/usr/bin/shortcuts", arguments: ["list"])
    let shortcuts =
      shortcutResult?.standardOutput
      .split(whereSeparator: \.isNewline)
      .map(String.init)
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
      .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending } ?? []

    return QuickActionSystemSnapshot(
      desktopIconsHidden: !createDesktop,
      dockAutoHidden: dockAutoHidden,
      menuBarAutoHidden: menuBarAutoHidden,
      shortcuts: shortcuts
    )
  }

  private static func readBooleanPreference(
    domain: String,
    key: String,
    defaultValue: Bool
  ) -> Bool {
    guard
      let result = try? runProcess(
        "/usr/bin/defaults",
        arguments: ["read", domain, key]
      ), result.status == 0
    else {
      return defaultValue
    }
    let normalized = result.standardOutput
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
    return ["1", "true", "yes"].contains(normalized)
  }

  private static func runProcess(
    _ executablePath: String,
    arguments: [String]
  ) throws -> QuickActionProcessResult {
    guard FileManager.default.isExecutableFile(atPath: executablePath) else {
      throw QuickActionExecutionError.missingExecutable(executablePath)
    }

    let process = Process()
    let standardOutput = Pipe()
    let standardError = Pipe()
    process.executableURL = URL(fileURLWithPath: executablePath)
    process.arguments = arguments
    process.standardOutput = standardOutput
    process.standardError = standardError
    try process.run()
    process.waitUntilExit()

    let outputData = standardOutput.fileHandleForReading.readDataToEndOfFile()
    let errorData = standardError.fileHandleForReading.readDataToEndOfFile()
    let result = QuickActionProcessResult(
      status: process.terminationStatus,
      standardOutput: String(decoding: outputData, as: UTF8.self),
      standardError: String(decoding: errorData, as: UTF8.self)
    )

    guard result.status == 0 else {
      let message = result.standardError.trimmingCharacters(in: .whitespacesAndNewlines)
      throw QuickActionExecutionError.processFailed(
        message.isEmpty
          ? L10n.format("%@ failed.", URL(fileURLWithPath: executablePath).lastPathComponent)
          : message
      )
    }
    return result
  }

  private static func runAppleScript(_ source: String) throws {
    guard case .failure(let failure) = AppleScriptRunner.run(source) else { return }
    // A script macOS refused is a permission problem the user can act on; one that would
    // not compile is not, so it is not dressed up as one.
    throw failure.isPermissionRelated
      ? QuickActionExecutionError.permissionRequired(failure.message)
      : QuickActionExecutionError.unavailable(failure.message)
  }

  private static func localizedActionError(_ error: Error) -> String {
    if error is QuickActionExecutionError {
      return L10n.format("%@", error.localizedDescription)
    }
    return L10n.format("Action failed: %@", error.localizedDescription)
  }

  private static func emptyUserTrash() throws -> Int {
    guard
      let trashURL = FileManager.default.urls(
        for: .trashDirectory,
        in: .userDomainMask
      ).first
    else {
      throw QuickActionExecutionError.unavailable(
        L10n.string("The user Trash folder is unavailable.")
      )
    }

    let items = try FileManager.default.contentsOfDirectory(
      at: trashURL,
      includingPropertiesForKeys: nil,
      options: []
    )
    for item in items {
      try FileManager.default.removeItem(at: item)
    }
    return items.count
  }
}

private struct QuickActionSystemSnapshot {
  let desktopIconsHidden: Bool
  let dockAutoHidden: Bool
  let menuBarAutoHidden: Bool
  let shortcuts: [String]
}

enum CleaningModePolicy {
  static let durationSeconds = 10 * 60
  static let escapeHoldDurationSeconds: TimeInterval = 3.0
  static let exitButtonHoldSeconds: TimeInterval = 1.5
}

final class CleaningModeController: ObservableObject {
  @Published private(set) var isActive = false
  @Published private(set) var secondsRemaining = 0
  @Published private(set) var isCountdownPaused = false
  @Published private(set) var escapeHoldProgress: Double = 0
  @Published private(set) var surfaceStyle: CleaningSurfaceStyle = .obsidian
  @Published private(set) var isHUDMinimized = false
  var onStateChange: (() -> Void)?
  private let accessibilityPermissionRequester: AccessibilityPermissionRequesting
  private let keyboardEventBlockerFactory: () -> any KeyboardEventBlocking
  private let isEscapePhysicallyHeld: () -> Bool

  init(
    accessibilityPermissionRequester: AccessibilityPermissionRequesting,
    keyboardEventBlockerFactory: @escaping () -> any KeyboardEventBlocking,
    isEscapePhysicallyHeld: @escaping () -> Bool = {
      CGEventSource.keyState(.hidSystemState, key: 53)
    }
  ) {
    self.accessibilityPermissionRequester = accessibilityPermissionRequester
    self.keyboardEventBlockerFactory = keyboardEventBlockerFactory
    self.isEscapePhysicallyHeld = isEscapePhysicallyHeld
  }

  private lazy var displayOverlays = CleaningDisplayOverlayCoordinator<NSWindow>(
    notificationCenter: .default,
    changeNotification: NSApplication.didChangeScreenParametersNotification,
    displays: {
      NSScreen.screens.compactMap { CleaningDisplaySnapshot(screen: $0) }
    },
    makeOverlay: { [weak self] display in
      self?.makeOverlayWindow(for: display)
    },
    updateOverlay: { window, display in
      window.setFrame(display.frame, display: true)
      window.orderFront(nil)
    },
    removeOverlay: { window in
      window.orderOut(nil)
    }
  )
  private var countdownTimer: Timer?
  private var escapePollTimer: Timer?
  private var escapeHoldTracker = CleaningHoldTracker(
    requiredDuration: CleaningModePolicy.escapeHoldDurationSeconds
  )
  private var keyboardBlocker: (any KeyboardEventBlocking)?
  private var activityMonitor: Any?
  private var lastActivityAt: Date?

  func setSurfaceStyle(_ style: CleaningSurfaceStyle) {
    guard surfaceStyle != style else { return }
    surfaceStyle = style
  }

  func setHUDMinimized(_ minimized: Bool) {
    guard isHUDMinimized != minimized else { return }
    isHUDMinimized = minimized
    if !minimized, isActive {
      NSApp.activate(ignoringOtherApps: true)
    }
  }

  func toggleHUDMinimized() {
    setHUDMinimized(!isHUDMinimized)
  }

  @discardableResult
  func start() -> KeyboardEventBlockerStartResult {
    stop()

    let blocker = keyboardEventBlockerFactory()
    let result = blocker.start(
      accessibilityPermissionRequester: accessibilityPermissionRequester,
      onEscapeHeld: { [weak self] in
        MenuCueHaptics.performAlignment()
        self?.stop()
      }
    )
    guard result == .started else { return result }
    keyboardBlocker = blocker

    isActive = true
    secondsRemaining = CleaningModePolicy.durationSeconds
    isCountdownPaused = false
    escapeHoldProgress = 0
    isHUDMinimized = false
    escapeHoldTracker.reset()
    lastActivityAt = Date()
    activityMonitor = NSEvent.addGlobalMonitorForEvents(
      matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel]
    ) { [weak self] _ in
      self?.noteActivity()
    }
    displayOverlays.start()
    NSApp.activate(ignoringOtherApps: true)

    let timer = Timer(timeInterval: 1, repeats: true) { [weak self] timer in
      guard let self else {
        timer.invalidate()
        return
      }
      let isRecentlyActive = lastActivityAt.map { Date().timeIntervalSince($0) < 3 } ?? false
      isCountdownPaused = isRecentlyActive
      guard !isRecentlyActive else { return }
      secondsRemaining -= 1
      if secondsRemaining <= 0 {
        stop()
      }
    }
    timer.tolerance = 0.08
    RunLoop.main.add(timer, forMode: .common)
    countdownTimer = timer

    // Poll physical HID Esc state at 20 Hz while Cleaning Mode is active so the on-screen
    // hold ring animates smoothly and Esc exit still works even if another IME/app event tap
    // modifies or drops keyDown autorepeat events.
    let pollTimer = Timer(timeInterval: 0.05, repeats: true) { [weak self] timer in
      guard let self, self.isActive else {
        timer.invalidate()
        return
      }
      let completed = self.escapeHoldTracker.update(
        isHeld: self.isEscapePhysicallyHeld(),
        at: Date()
      )
      if abs(self.escapeHoldProgress - self.escapeHoldTracker.progress) > 0.005
        || (self.escapeHoldTracker.progress == 0 && self.escapeHoldProgress != 0)
      {
        self.escapeHoldProgress = self.escapeHoldTracker.progress
      }
      if completed {
        MenuCueHaptics.performAlignment()
        self.stop()
      }
    }
    pollTimer.tolerance = 0.015
    RunLoop.main.add(pollTimer, forMode: .common)
    escapePollTimer = pollTimer

    onStateChange?()
    return .started
  }

  private func noteActivity() {
    guard isActive else { return }
    lastActivityAt = Date()
  }

  func stop() {
    countdownTimer?.invalidate()
    countdownTimer = nil
    escapePollTimer?.invalidate()
    escapePollTimer = nil
    escapeHoldTracker.reset()
    escapeHoldProgress = 0
    if let activityMonitor {
      NSEvent.removeMonitor(activityMonitor)
    }
    activityMonitor = nil
    lastActivityAt = nil
    keyboardBlocker?.stop()
    keyboardBlocker = nil
    displayOverlays.stop()
    let wasActive = isActive
    isActive = false
    isCountdownPaused = false
    isHUDMinimized = false
    secondsRemaining = 0
    if wasActive {
      onStateChange?()
    }
  }

  private func makeOverlayWindow(for display: CleaningDisplaySnapshot) -> NSWindow? {
    guard let window = CleaningOverlayWindowFactory.makeWindow(for: display) else {
      return nil
    }
    window.contentView = NSHostingView(rootView: CleaningOverlayView(controller: self))
    window.makeKeyAndOrderFront(nil)
    return window
  }
}

private final class KeyboardEventBlocker: KeyboardEventBlocking {
  private var eventTap: CFMachPort?
  private var runLoopSource: CFRunLoopSource?
  private var escapeHoldTimer: Timer?
  private var onEscapeHeld: (() -> Void)?

  func start(
    accessibilityPermissionRequester: AccessibilityPermissionRequesting,
    onEscapeHeld: @escaping () -> Void
  ) -> KeyboardEventBlockerStartResult {
    guard accessibilityPermissionRequester.status == .granted else {
      return .accessibilityDenied
    }

    self.onEscapeHeld = onEscapeHeld
    let mask =
      CGEventMask(1 << CGEventType.keyDown.rawValue)
      | CGEventMask(1 << CGEventType.keyUp.rawValue)
      | CGEventMask(1 << CGEventType.flagsChanged.rawValue)
    let userInfo = Unmanaged.passUnretained(self).toOpaque()
    guard
      let eventTap = CGEvent.tapCreate(
        tap: .cgSessionEventTap,
        place: .headInsertEventTap,
        options: .defaultTap,
        eventsOfInterest: mask,
        callback: { _, type, event, userInfo in
          guard let userInfo else { return Unmanaged.passUnretained(event) }
          let blocker = Unmanaged<KeyboardEventBlocker>
            .fromOpaque(userInfo)
            .takeUnretainedValue()
          return blocker.handle(type: type, event: event)
        },
        userInfo: userInfo
      )
    else {
      self.onEscapeHeld = nil
      return .eventTapUnavailable
    }

    self.eventTap = eventTap
    let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, eventTap, 0)
    runLoopSource = source
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    CGEvent.tapEnable(tap: eventTap, enable: true)
    return .started
  }

  func stop() {
    escapeHoldTimer?.invalidate()
    escapeHoldTimer = nil
    if let eventTap {
      CGEvent.tapEnable(tap: eventTap, enable: false)
      CFMachPortInvalidate(eventTap)
    }
    if let runLoopSource {
      CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
    }
    eventTap = nil
    runLoopSource = nil
    onEscapeHeld = nil
  }

  private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      if let eventTap {
        CGEvent.tapEnable(tap: eventTap, enable: true)
      }
      return Unmanaged.passUnretained(event)
    }

    let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
    if keyCode == 53 {
      if type == .keyDown && escapeHoldTimer == nil {
        // Start on any Esc keyDown when idle (even if an upstream IME tap dropped the
        // initial autorepeat == 0 event) and never reset while held.
        let holdTimer = Timer(
          timeInterval: CleaningModePolicy.escapeHoldDurationSeconds,
          repeats: false
        ) { [weak self] _ in
          self?.onEscapeHeld?()
        }
        escapeHoldTimer = holdTimer
        RunLoop.main.add(holdTimer, forMode: .common)
      } else if type == .keyUp {
        escapeHoldTimer?.invalidate()
        escapeHoldTimer = nil
      }
    }
    return nil
  }
}
