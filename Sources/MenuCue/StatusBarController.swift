import AppKit
import Combine
import QuartzCore
import SwiftUI

@MainActor
final class PopoverPresentationState: ObservableObject {
  static let shared = PopoverPresentationState()
  @Published private(set) var isVisible = false

  func setVisible(_ visible: Bool) {
    guard visible != isVisible else { return }
    isVisible = visible
  }
}

enum StatusContextMenuItemFactory {
  @MainActor
  static func checkForUpdatesItem(
    target: AnyObject,
    action: Selector,
    isEnabled: Bool
  ) -> NSMenuItem {
    let item = NSMenuItem(
      title: L10n.string("Check for Updates"),
      action: action,
      keyEquivalent: ""
    )
    item.target = target
    item.isEnabled = isEnabled
    return item
  }
}

struct SettingsWindowDockController {
  private let setActivationPolicy: (NSApplication.ActivationPolicy) -> Bool

  init(
    setActivationPolicy: @escaping (NSApplication.ActivationPolicy) -> Bool = {
      NSApp.setActivationPolicy($0)
    }
  ) {
    self.setActivationPolicy = setActivationPolicy
  }

  @MainActor
  func settingsWillShow() {
    _ = setActivationPolicy(.regular)
  }

  @MainActor
  func settingsDidClose() {
    _ = setActivationPolicy(.accessory)
  }
}

/// Every input the date capsule is drawn from. `backingScale` is part of it because the
/// capsule is rasterised at the scale of whichever display carries the menu bar.
struct DateCapsuleKey: Hashable {
  let text: String
  let flag: String?
  let isDark: Bool
  let backingScale: CGFloat
}

/// The capsule shows a date, so its content turns over roughly once a day while the clock
/// redraws every second. Keeping the rendered capsules removes a bitmap context, two text
/// measurements and two draws from the per-second path.
///
/// A hit must return the *same* `NSAttributedString` instance, not an equal one:
/// `applyStatusTitle` skips the title assignment by comparing the built title against the
/// one on the button, and the capsule rides in that title as an `NSTextAttachment`, which
/// compares by identity. Re-wrapping a cached capsule in a fresh attachment would leave
/// every title unequal and silently turn that skip off.
final class DateCapsuleCache {
  /// The status bar rotates through the configured clocks, so the working set is one entry
  /// per clock — briefly two, while a date rollover crosses time zones. Sized well past any
  /// plausible clock count, because overflowing drops the hit rate to zero rather than
  /// degrading: eviction clears the whole table, and the rotation refills it immediately.
  static let capacity = 32

  private var entries: [DateCapsuleKey: NSAttributedString] = [:]

  func string(
    for key: DateCapsuleKey,
    make: (DateCapsuleKey) -> NSAttributedString
  ) -> NSAttributedString {
    if let cached = entries[key] { return cached }
    let rendered = make(key)
    if entries.count >= Self.capacity { entries.removeAll(keepingCapacity: true) }
    entries[key] = rendered
    return rendered
  }
}

/// Computes the coarsest safe status-bar timer cadence for the current format and carousel.
///
/// Waking every second when seconds are hidden and only one clock exists burns ~60x more
/// wakeups than necessary; icon-only mode only needs periodic time-zone appearance checks.
enum StatusBarTimerCadence {
  static func interval(format: MenuBarFormatSettings, clockCount: Int) -> TimeInterval {
    if format.statusItemContent == .icon {
      return 60
    }
    if clockCount > 1 {
      return 1
    }
    if format.mode == .structured {
      return format.showsSeconds ? 1 : 60
    }
    let pattern = format.advancedTimePattern
    if pattern.contains("s") || pattern.contains("S") {
      return 1
    }
    return 60
  }
}

final class StatusBarController: NSObject, NSPopoverDelegate, NSWindowDelegate {
  private enum PopoverAnchor: Equatable {
    case clock
    case status
  }

  private let statusItem: NSStatusItem
  private var statusMonitorItem: NSStatusItem?
  private var fileShelfStatusItem: NSStatusItem?
  private var statusMonitorInteractionView: StatusItemInteractionView?
  private var fileShelfInteractionView: StatusItemInteractionView?
  private var activePopoverAnchor: PopoverAnchor = .clock
  private var agentGuardCancellable: AnyCancellable?
  private var fileShelfCancellable: AnyCancellable?
  private let popover: NSPopover
  private let model: AppModel
  private let updateService: UpdateService
  private let languageService: AppLanguageService
  /// Every navigation state and request in the app. This controller is the end of the
  /// pipe: it turns a request into a window on screen and reports back which windows
  /// are up, and touches nothing else about where the user is.
  private let router: AppRouter
  private var settingsWindow: NSWindow?
  private var dashboardWindow: NSWindow?
  private var quickEventWindow: NSWindow?
  private var timer: Timer?
  private var activeTimerInterval: TimeInterval = 0
  private var lastAppearanceRefreshUptime: TimeInterval = -1_000
  private var lastPropagatedAppearance: NSAppearance?
  private var hasPropagatedAppearance = false
  private var settingsCancellable: AnyCancellable?
  private var syncStatusCancellable: AnyCancellable?
  private var routeCancellable: AnyCancellable?
  private var appearanceObserver: NSObjectProtocol?
  private var screenObserver: NSObjectProtocol?
  private var isPresentingSyncPrompt = false
  private var currentStatusClockID: String?
  private var clockSelection = StatusClockSelectionState()
  private let dateCapsuleCache = DateCapsuleCache()
  private var dateCapsuleImageCache: [DateCapsuleKey: NSImage] = [:]
  private var lastStatusVisualKey: StatusBarVisualKey?
  private var lastToolTip: String?
  private lazy var clockRenderer = MenuBarClockRenderer(format: model.settings.menuBarFormat)
  private let settingsWindowDockController = SettingsWindowDockController()
  private var interactionView: StatusItemInteractionView?
  private var accumulatedScrollDelta: CGFloat = 0
  private var didSwitchDuringGesture = false
  private var lastWheelSwitchDate = Date.distantPast
  private let preciseScrollThreshold: CGFloat = 12
  static let wheelSwitchCooldown: TimeInterval = 0.16
  private let preciseGestureResetInterval: TimeInterval = 0.35
  private var displayedStatusIcon: StatusBarIcon?

  private struct StatusBarVisualKey: Equatable {
    let dateText: String?
    let timeText: String
    let flag: String?
    let segmentOrder: MenuBarSegmentOrder
    let isDark: Bool
    let buttonIsDark: Bool
    let backingScale: CGFloat
  }


  @MainActor
  init(
    model: AppModel,
    updateService: UpdateService,
    languageService: AppLanguageService
  ) {
    self.model = model
    self.updateService = updateService
    self.languageService = languageService
    self.router = AppRouter()
    self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    self.popover = NSPopover()
    super.init()

    configureStatusItem()
    reconcileExtraStatusItems()
    configurePopover()
    configurePowerMonitoring()
    observeSettings()
    observeRoutes()
    observeSystemVisualChanges()
    observeExtraStatusBadges()
    startTimer()
    refreshClockTitle()
  }

  deinit {
    timer?.invalidate()
    if let statusMonitorItem {
      NSStatusBar.system.removeStatusItem(statusMonitorItem)
    }
    if let fileShelfStatusItem {
      NSStatusBar.system.removeStatusItem(fileShelfStatusItem)
    }
    if let appearanceObserver {
      DistributedNotificationCenter.default().removeObserver(appearanceObserver)
    }
    if let screenObserver {
      NotificationCenter.default.removeObserver(screenObserver)
    }
  }

  private func observeSystemVisualChanges() {
    appearanceObserver = DistributedNotificationCenter.default().addObserver(
      forName: Notification.Name("AppleInterfaceThemeChangedNotification"),
      object: nil,
      queue: .main
    ) { [weak self] _ in
      self?.lastStatusVisualKey = nil
      self?.refreshClockTitle()
    }
    screenObserver = NotificationCenter.default.addObserver(
      forName: NSApplication.didChangeScreenParametersNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      self?.lastStatusVisualKey = nil
      self?.refreshClockTitle()
    }
  }

  private func configureStatusItem() {
    guard let button = statusItem.button else { return }
    button.wantsLayer = true
    // AppKit layers do not clip by default, so an unclipped push would slide the outgoing
    // title straight over whatever menu bar item sits next to us.
    button.layer?.masksToBounds = true
    button.imagePosition = .imageLeading
    button.toolTip = L10n.string("MenuCue Clock — scroll to switch clocks")

    let interactionView = StatusItemInteractionView(frame: button.bounds)
    interactionView.autoresizingMask = [.width, .height]
    interactionView.onPrimaryClick = { [weak self] in
      Task { @MainActor [weak self] in
        self?.togglePopover(for: .clock)
      }
    }
    interactionView.onSecondaryClick = { [weak self, weak button] in
      guard let self, let button else { return }
      Task { @MainActor in
        self.showContextMenu(relativeTo: button)
      }
    }
    interactionView.onScroll = { [weak self] event in
      self?.handleStatusItemScroll(event)
    }
    button.addSubview(interactionView)
    self.interactionView = interactionView
  }

  private func reconcileExtraStatusItems() {
    if model.settings.showsStatusMenuBarItem {
      if statusMonitorItem == nil {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
          button.imagePosition = .imageOnly
          button.toolTip = L10n.string("MenuCue Status — System, Power & AI Guard")
          let view = StatusItemInteractionView(frame: button.bounds)
          view.autoresizingMask = [.width, .height]
          view.onPrimaryClick = { [weak self] in
            Task { @MainActor [weak self] in
              self?.togglePopover(for: .status)
            }
          }
          view.onSecondaryClick = { [weak self, weak button] in
            guard let self, let button else { return }
            Task { @MainActor in
              self.showContextMenu(relativeTo: button)
            }
          }
          button.addSubview(view)
          statusMonitorInteractionView = view
        }
        statusMonitorItem = item
        updateStatusMonitorGlyph()
      }
    } else if let existing = statusMonitorItem {
      if popover.isShown && activePopoverAnchor == .status {
        popover.performClose(nil)
      }
      NSStatusBar.system.removeStatusItem(existing)
      statusMonitorItem = nil
      statusMonitorInteractionView = nil
    }

    if model.settings.showsFileShelfMenuBarItem {
      if fileShelfStatusItem == nil {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
          button.imagePosition = .imageOnly
          button.toolTip = L10n.string("MenuCue File Shelf — Drop & Share")
          let view = StatusItemInteractionView(frame: button.bounds)
          view.autoresizingMask = [.width, .height]
          view.onPrimaryClick = { [weak self] in
            self?.model.notchCueController.toggleFileShelf()
          }
          view.onSecondaryClick = { [weak self, weak button] in
            guard let self, let button else { return }
            Task { @MainActor in
              self.showContextMenu(relativeTo: button)
            }
          }
          button.addSubview(view)
          fileShelfInteractionView = view
        }
        fileShelfStatusItem = item
        updateFileShelfGlyph()
      }
    } else if let existing = fileShelfStatusItem {
      NSStatusBar.system.removeStatusItem(existing)
      fileShelfStatusItem = nil
      fileShelfInteractionView = nil
    }
  }

  private func observeExtraStatusBadges() {
    agentGuardCancellable = model.agentGuardService.$isKeepingAwake
      .removeDuplicates()
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in
        self?.updateStatusMonitorGlyph()
      }
    fileShelfCancellable = model.notchCueController.fileShelfStore.$items
      .map(\.count)
      .removeDuplicates()
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in
        self?.updateFileShelfGlyph()
      }
  }

  private func updateStatusMonitorGlyph() {
    guard let button = statusMonitorItem?.button else { return }
    let guarding = model.agentGuardService.isKeepingAwake
    let symbolName = guarding ? "bolt.shield.fill" : "waveform.path.ecg"
    let image = NSImage(
      systemSymbolName: symbolName,
      accessibilityDescription: L10n.string("Status")
    )
    image?.isTemplate = true
    button.image = image
    button.toolTip = guarding
      ? L10n.string("MenuCue Status — AI Agent Guard Active")
      : L10n.string("MenuCue Status — System, Power & AI Guard")
  }

  private func updateFileShelfGlyph() {
    guard let button = fileShelfStatusItem?.button else { return }
    let hasFiles = !model.notchCueController.fileShelfStore.items.isEmpty
    let symbolName = hasFiles ? "tray.full.fill" : "tray.and.arrow.down"
    let image = NSImage(
      systemSymbolName: symbolName,
      accessibilityDescription: L10n.string("File Shelf")
    )
    image?.isTemplate = true
    button.image = image
  }

  /// Opens the popover without a click, so the swipe path can be exercised from a
  /// script. Gated on MENUCUE_SWIPE_LOG so it never runs in a shipped launch.
  func debugShowPopover() {
    guard let button = statusItem.button else { return }
    popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    if let win = popover.contentViewController?.view.window {
      FileHandle.standardError.write(Data("[swipe] popover window=\(win.frame)\n".utf8))
    }
  }

  /// Background wake backfill, once the user has opened the power feature.
  ///
  /// Nothing runs on a first launch — the setting defaults to false — so the app does
  /// not spawn `pmset` for a user who never looks at this.
  private func configurePowerMonitoring() {
    guard model.settings.powerMonitoringEnabled else { return }
    model.powerDiagnosticsService.startBackgroundMonitoring()
    // "What has been running" needs samples over a window, so this one accumulates
    // too — on a slower cadence, because each sample costs a second of `top`.
    model.processEnergyService.startBackgroundSampling()
  }

  private func configurePopover() {
    popover.behavior = .transient
    popover.delegate = self
    popover.contentSize = NSSize(width: PopoverMetrics.width, height: model.settings.popoverHeight)
    let relay = SwipeRelay()
    let hostingController = SwipeForwardingController(
      rootView: StatusPopoverView(
        model: model,
        checkForUpdates: { @MainActor [weak self] in
          self?.updateService.checkForUpdates()
        },
        quitApp: {
          NSApp.terminate(nil)
        },
        swipeRelay: relay
      )
      .environmentObject(router),
      relay: relay
    )
    hostingController.applyAppearance(NSApp.appearance)
    popover.contentViewController = hostingController
  }

  /// The router only records where something asked to go; putting that on screen is
  /// this controller's job, and this is the single place it happens.
  ///
  /// A request usually arrives from a button inside the popover, and presenting a window
  /// closes that popover — so the work waits for the next turn of the run loop rather
  /// than tearing down the view tree that is still handling the click.
  @MainActor
  private func observeRoutes() {
    routeCancellable = router.$route
      .compactMap { $0 }
      .sink { request in
        Task { @MainActor [weak self] in
          self?.perform(request.value)
        }
      }
  }

  @MainActor
  private func perform(_ route: AppRouter.Route) {
    switch route {
    case .popover(let tab):
      let anchor: PopoverAnchor = (tab == .status && statusMonitorItem != nil) ? .status : .clock
      showPopover(anchor: anchor, tab: tab)
    case .settings:
      presentSettingsWindow()
    case .dashboard:
      presentDashboardWindow()
    case .newEvent:
      showQuickEventWindow()
    }
  }

  private func observeSettings() {
    settingsCancellable = model.$settings.sink { [weak self] settings in
      guard let self else { return }
      let desiredSize = NSSize(width: PopoverMetrics.width, height: settings.popoverHeight)
      if self.popover.contentSize != desiredSize {
        self.popover.contentSize = desiredSize
      }
      self.reconcileExtraStatusItems()
      self.reconcileTimerCadence()
      self.hasPropagatedAppearance = false
      self.lastStatusVisualKey = nil
      self.refreshClockTitle()
    }
    syncStatusCancellable = model.preferenceSyncService.$status
      .removeDuplicates()
      .sink { [weak self] status in
        self?.handlePreferenceSyncStatus(status)
      }
  }

  private func handlePreferenceSyncStatus(_ status: PreferenceSyncStatus) {
    guard !isPresentingSyncPrompt else { return }
    switch status {
    case .needsOnboarding, .needsSourceDecision:
      DispatchQueue.main.async { [weak self] in
        self?.presentPreferenceSyncPrompt(for: status)
      }
    default:
      break
    }
  }

  private func presentPreferenceSyncPrompt(for status: PreferenceSyncStatus) {
    guard model.preferenceSyncService.status == status, !isPresentingSyncPrompt else { return }
    isPresentingSyncPrompt = true
    defer {
      isPresentingSyncPrompt = false
      let currentStatus = model.preferenceSyncService.status
      if currentStatus != status {
        handlePreferenceSyncStatus(currentStatus)
      }
    }

    NSApp.activate(ignoringOtherApps: true)
    let alert = NSAlert()
    alert.alertStyle = .informational

    switch status {
    case .needsOnboarding:
      alert.messageText = L10n.string("Sync MenuCue Settings with iCloud?")
      alert.informativeText = L10n.string(
        "Portable clock and appearance preferences can stay consistent across your Macs. Calendar access, Quick Actions, and system controls remain local."
      )
      alert.addButton(withTitle: L10n.string("Enable iCloud Sync"))
      alert.addButton(withTitle: L10n.string("Keep on This Mac"))
      let response = alert.runModal()
      model.completePreferenceSyncOnboarding(enable: response == .alertFirstButtonReturn)
    case let .needsSourceDecision(reason):
      alert.messageText = reason == .accountChanged
        ? L10n.string("iCloud Account Changed")
        : L10n.string("Choose Initial MenuCue Settings")
      alert.informativeText = status.message(timeZone: model.settings.anchorTimeZone)
      alert.addButton(withTitle: L10n.string("Use iCloud Settings"))
      alert.addButton(withTitle: L10n.string("Use This Mac's Settings"))
      let response = alert.runModal()
      if response == .alertFirstButtonReturn {
        model.chooseCloudPreferenceSettings()
      } else {
        model.chooseLocalPreferenceSettings()
      }
    default:
      break
    }
  }

  private func startTimer() {
    reconcileTimerCadence()
  }

  private func reconcileTimerCadence() {
    let desired = StatusBarTimerCadence.interval(
      format: model.settings.menuBarFormat,
      clockCount: model.settings.clockTimeZones.count
    )
    guard timer == nil || abs(activeTimerInterval - desired) > 0.01 else { return }
    timer?.invalidate()
    activeTimerInterval = desired

    let now = Date()
    let firstFire: Date
    if desired >= 60 {
      let secondsIntoMinute = now.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 60)
      let delay = max(0.05, 60 - secondsIntoMinute + 0.02)
      firstFire = now.addingTimeInterval(delay)
    } else {
      let frac = now.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1)
      let delay = max(0.02, 1.0 - frac + 0.01)
      firstFire = now.addingTimeInterval(delay)
    }

    let nextTimer = Timer(fire: firstFire, interval: desired, repeats: true) { [weak self] _ in
      guard let self else { return }
      self.refreshClockTitle()
      // Time-zone appearance schedules only change at 07:00 / 19:00; auditing every 15 s
      // avoids per-second UserDefaults/Calendar overhead without losing responsiveness.
      let uptime = ProcessInfo.processInfo.systemUptime
      if uptime - self.lastAppearanceRefreshUptime >= 15 {
        self.lastAppearanceRefreshUptime = uptime
        self.model.refreshTimeDrivenState()
      }
    }
    nextTimer.tolerance = desired >= 60 ? 1.0 : 0.08
    RunLoop.main.add(nextTimer, forMode: .common)
    timer = nextTimer
  }

  private func propagateAppearanceIfNeeded() {
    let appearance = NSApp.appearance
    guard !hasPropagatedAppearance || lastPropagatedAppearance !== appearance else { return }
    hasPropagatedAppearance = true
    lastPropagatedAppearance = appearance
    Self.apply(appearance, to: popover.contentViewController)
    Self.apply(appearance, to: settingsWindow?.contentViewController)
    Self.apply(appearance, to: dashboardWindow?.contentViewController)
    Self.apply(appearance, to: quickEventWindow?.contentViewController)
  }

  private func refreshClockTitle(transitionOrigin: ClockTransitionOrigin = .bottom) {
    propagateAppearanceIfNeeded()
    let now = Date()
    let clocks = model.settings.clockTimeZones
    let clock = currentStatusClock(at: now)
    if let button = statusItem.button {
      let nextToolTip = model.settings.menuBarFormat.statusItemContent == .icon
        ? L10n.string("MenuCue — click to open")
        : L10n.string("MenuCue Clock — scroll to switch clocks")
      if lastToolTip != nextToolTip {
        button.toolTip = nextToolTip
        lastToolTip = nextToolTip
      }
    }

    if model.settings.menuBarFormat.statusItemContent == .icon {
      applyStatusIcon(model.settings.menuBarFormat.statusItemIcon, clockID: clock.id)
    } else {
      clockRenderer.update(format: model.settings.menuBarFormat)
      let rendering = clockRenderer.render(date: now, clock: clock)
      let includeLabel = clocks.count > 1
      let flag = includeLabel ? clock.flag : nil
      let button = statusItem.button
      let backingScale = button?.window?.backingScaleFactor
        ?? NSScreen.main?.backingScaleFactor ?? 2
      let buttonIsDark = button.map {
        $0.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
      } ?? isDarkAppearanceActive

      let visualKey = StatusBarVisualKey(
        dateText: rendering.dateText,
        timeText: rendering.timeText,
        flag: flag,
        segmentOrder: rendering.segmentOrder,
        isDark: isDarkAppearanceActive,
        buttonIsDark: buttonIsDark,
        backingScale: backingScale
      )

      let isClockSwitch = currentStatusClockID != nil && currentStatusClockID != clock.id
      if visualKey == lastStatusVisualKey, displayedStatusIcon == nil {
        currentStatusClockID = clock.id
      } else {
        let shouldAnimate = isClockSwitch && lastStatusVisualKey != nil
        let image = renderStatusClockImage(for: visualKey, button: button)
        applyStatusClockImage(
          image,
          clockID: clock.id,
          visualKey: visualKey,
          animated: shouldAnimate,
          transitionOrigin: transitionOrigin
        )
      }
    }

    let buttonBounds = statusItem.button?.bounds ?? .zero
    if let interactionView, interactionView.frame != buttonBounds {
      interactionView.frame = buttonBounds
    }
  }

  private func applyStatusIcon(_ icon: StatusBarIcon, clockID: String) {
    guard let button = statusItem.button else { return }
    guard displayedStatusIcon != icon || button.image == nil else {
      currentStatusClockID = clockID
      return
    }

    lastStatusVisualKey = nil
    if statusItem.length != NSStatusItem.squareLength {
      statusItem.length = NSStatusItem.squareLength
    }
    button.image = statusItemImage(for: icon)
    button.imagePosition = .imageOnly
    if !button.attributedTitle.string.isEmpty {
      button.attributedTitle = NSAttributedString(string: "")
    }
    displayedStatusIcon = icon
    currentStatusClockID = clockID
  }

  private func statusItemImage(for icon: StatusBarIcon) -> NSImage? {
    if icon == .appIcon {
      guard let image = NSApp.applicationIconImage.copy() as? NSImage else { return nil }
      image.size = NSSize(width: 16, height: 16)
      return image
    }
    guard let systemImageName = icon.systemImageName else { return nil }
    let image = NSImage(
      systemSymbolName: systemImageName,
      accessibilityDescription: icon.title
    )
    image?.isTemplate = true
    return image
  }

  /// A `SwipeForwardingController` pins an appearance on the hosted view as well as on
  /// its container, and an explicitly pinned subview stops inheriting — so reaching only
  /// the container would leave the SwiftUI content in whichever appearance was in effect
  /// when the controller was built. That was survivable while these controllers were
  /// rebuilt on every open, and is not now that they are built once.
  private static func apply(_ appearance: NSAppearance?, to controller: NSViewController?) {
    guard let controller else { return }
    if let forwarding = controller as? AppearanceForwarding {
      forwarding.applyAppearance(appearance)
    } else {
      apply(appearance, to: controller.view)
    }
  }

  /// Setting `appearance` re-runs the appearance walk over the whole hosted view tree even
  /// when the value is unchanged, so the per-second refresh must compare first.
  private static func apply(_ appearance: NSAppearance?, to view: NSView?) {
    guard let view, view.appearance !== appearance else { return }
    view.appearance = appearance
  }

  private func currentStatusClock(at date: Date) -> ClockTimeZone {
    clockSelection.removeUnavailableClockIDs(
      validClockIDs: Set(model.settings.clockTimeZones.map(\.id))
    )
    return StatusClockResolver.clock(
      in: model.settings,
      manualClockID: clockSelection.persistentClockID,
      temporarySelection: clockSelection.temporarySelection,
      at: date
    )
  }

  // `labelColor` is a dynamic colour, so it still resolves against the appearance in effect
  // when the title is drawn — holding the attributes here only skips the font lookup.
  private static let baseTitleAttributes: [NSAttributedString.Key: Any] = [
    .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
    .foregroundColor: NSColor.labelColor,
    .kern: -0.2,
    .baselineOffset: -1.5,
  ]

  private static let timeTitleAttributes: [NSAttributedString.Key: Any] = [
    .font: NSFont.monospacedDigitSystemFont(ofSize: 13.5, weight: .semibold),
    .foregroundColor: NSColor.labelColor,
    .kern: -0.2,
    .baselineOffset: -1.5,
  ]

  private static let dateCapsuleFont = NSFont.monospacedDigitSystemFont(
    ofSize: 11.5, weight: .semibold)
  private static let dateCapsuleFlagFont = NSFont.systemFont(ofSize: 9.0, weight: .regular)

  private func applyStatusClockImage(
    _ image: NSImage,
    clockID: String,
    visualKey: StatusBarVisualKey,
    animated: Bool,
    transitionOrigin: ClockTransitionOrigin
  ) {
    guard let button = statusItem.button else { return }
    displayedStatusIcon = nil

    // Keeping a fixed numeric `statusItem.length` instead of `NSStatusItem.variableLength`
    // stops AppKit from running `-[NSStatusItem _adjustLength]` + CoreAutoLayout (`NSISEngine`)
    // on every 1 Hz tick, and blitting a pre-composited bitmap avoids CoreText +
    // NSTextAttachment software rasterization in `_updateReplicants` on multi-display Macs.
    let targetLength = ceil(image.size.width)
    if abs(statusItem.length - targetLength) > 0.5 {
      statusItem.length = targetLength
    }
    if button.imagePosition != .imageOnly {
      button.imagePosition = .imageOnly
    }
    if !button.attributedTitle.string.isEmpty {
      button.attributedTitle = NSAttributedString(string: "")
    }

    let motion = MotionProfile(
      quality: model.settings.animationQuality,
      reducesMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    )
    if animated, motion.statusClockMotion != .none, let layer = button.layer {
      let transition = CATransition()
      transition.type = .push
      transition.subtype = transitionOrigin == .bottom ? .fromBottom : .fromTop
      transition.duration = motion.statusClockTransitionDuration
      transition.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
      layer.add(transition, forKey: "statusClockSwitch")
    }
    button.image = image
    lastStatusVisualKey = visualKey
    currentStatusClockID = clockID
  }

  private func cachedDateCapsuleImage(for key: DateCapsuleKey) -> NSImage {
    if let cached = dateCapsuleImageCache[key] { return cached }
    let image = Self.drawDateCapsuleImage(key)
    if dateCapsuleImageCache.count >= DateCapsuleCache.capacity {
      dateCapsuleImageCache.removeAll(keepingCapacity: true)
    }
    dateCapsuleImageCache[key] = image
    return image
  }

  /// Renders `draw` once into a Retina `NSBitmapImageRep` so AppKit's multi-display
  /// status-item replicant snapshots blit pixels directly instead of re-invoking CoreText
  /// per display.
  private static func rasterizedImage(
    size: NSSize,
    scale: CGFloat,
    draw: () -> Void
  ) -> NSImage {
    let resolvedScale = max(1, scale)
    let pixelsWide = max(1, Int((size.width * resolvedScale).rounded(.up)))
    let pixelsHigh = max(1, Int((size.height * resolvedScale).rounded(.up)))
    guard let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil,
      pixelsWide: pixelsWide,
      pixelsHigh: pixelsHigh,
      bitsPerSample: 8,
      samplesPerPixel: 4,
      hasAlpha: true,
      isPlanar: false,
      colorSpaceName: .deviceRGB,
      bytesPerRow: 0,
      bitsPerPixel: 0
    ) else {
      let fallback = NSImage(size: size)
      fallback.lockFocus()
      draw()
      fallback.unlockFocus()
      fallback.isTemplate = false
      return fallback
    }
    rep.size = size
    NSGraphicsContext.saveGraphicsState()
    if let context = NSGraphicsContext(bitmapImageRep: rep) {
      NSGraphicsContext.current = context
      draw()
      context.flushGraphics()
    }
    NSGraphicsContext.restoreGraphicsState()

    let image = NSImage(size: size)
    image.addRepresentation(rep)
    image.isTemplate = false
    return image
  }

  private func renderStatusClockImage(
    for key: StatusBarVisualKey,
    button: NSStatusBarButton?
  ) -> NSImage {
    let horizontalInset: CGFloat = 5
    let segmentGap: CGFloat = 5
    let barHeight: CGFloat = 22

    let timeText: String
    let capsuleImage: NSImage?
    if let dateText = key.dateText {
      let capsuleKey = DateCapsuleKey(
        text: dateText,
        flag: key.flag,
        isDark: key.isDark,
        backingScale: key.backingScale
      )
      capsuleImage = cachedDateCapsuleImage(for: capsuleKey)
      timeText = key.timeText
    } else {
      capsuleImage = nil
      timeText = key.flag.map { "\($0) \(key.timeText)" } ?? key.timeText
    }

    let textColor: NSColor
    if let button {
      var resolved = NSColor.labelColor
      button.effectiveAppearance.performAsCurrentDrawingAppearance {
        resolved = NSColor.labelColor.usingColorSpace(.sRGB) ?? NSColor.labelColor
      }
      textColor = resolved
    } else {
      textColor = key.buttonIsDark ? .white : .black
    }

    let timeAttrs: [NSAttributedString.Key: Any] = [
      .font: NSFont.monospacedDigitSystemFont(ofSize: 13.5, weight: .semibold),
      .foregroundColor: textColor,
      .kern: -0.2,
    ]
    let timeSize = (timeText as NSString).size(withAttributes: timeAttrs)
    let capsuleWidth = capsuleImage?.size.width ?? 0
    let gap = capsuleImage == nil ? 0 : segmentGap
    let totalWidth = ceil(horizontalInset * 2 + capsuleWidth + gap + timeSize.width)
    let size = NSSize(width: max(22, totalWidth), height: barHeight)

    return Self.rasterizedImage(size: size, scale: key.backingScale) {
      var x = horizontalInset
      let timeY = floor((barHeight - timeSize.height) / 2)

      func drawCapsule() {
        guard let capsuleImage else { return }
        let capY = floor((barHeight - capsuleImage.size.height) / 2)
        capsuleImage.draw(
          in: NSRect(origin: NSPoint(x: x, y: capY), size: capsuleImage.size),
          from: .zero,
          operation: .sourceOver,
          fraction: 1.0
        )
        x += capsuleImage.size.width + segmentGap
      }

      func drawTime() {
        (timeText as NSString).draw(at: NSPoint(x: x, y: timeY), withAttributes: timeAttrs)
        x += timeSize.width + segmentGap
      }

      switch (capsuleImage, key.segmentOrder) {
      case (.some, .dateThenTime):
        drawCapsule()
        drawTime()
      case (.some, .timeThenDate):
        drawTime()
        drawCapsule()
      case (.none, _):
        drawTime()
      }
    }
  }

  private static func drawDateCapsuleImage(_ key: DateCapsuleKey) -> NSImage {
    let text = key.text
    let flag = key.flag
    let dateFont = dateCapsuleFont
    let horizontalPadding: CGFloat = 6
    let verticalPadding: CGFloat = 2.5
    let flagSpacing: CGFloat = flag == nil ? 0 : 3
    let dateAttributes: [NSAttributedString.Key: Any] = [
      .font: dateFont,
      .foregroundColor: NSColor.black,
      .kern: -0.2,
    ]
    let flagAttributes: [NSAttributedString.Key: Any] = [
      .font: dateCapsuleFlagFont
    ]
    let flagSize = flag.map { ($0 as NSString).size(withAttributes: flagAttributes) } ?? .zero
    let textSize = (text as NSString).size(withAttributes: dateAttributes)
    let imageSize = NSSize(
      width: ceil(flagSize.width + flagSpacing + textSize.width + horizontalPadding * 2),
      height: ceil(textSize.height + verticalPadding * 2)
    )
    return Self.rasterizedImage(size: imageSize, scale: key.backingScale) {
      let capsuleRect = NSRect(origin: .zero, size: imageSize)
      NSColor.white.withAlphaComponent(key.isDark ? 0.92 : 0.82).setFill()
      NSBezierPath(roundedRect: capsuleRect, xRadius: 5, yRadius: 5).fill()

      var drawX = horizontalPadding
      if let flag {
        (flag as NSString).draw(
          at: NSPoint(x: drawX, y: verticalPadding + 0.5),
          withAttributes: flagAttributes
        )
        drawX += flagSize.width + flagSpacing
      }

      if let context = NSGraphicsContext.current {
        context.saveGraphicsState()
        context.compositingOperation = .clear
        (text as NSString).draw(
          at: NSPoint(x: drawX, y: verticalPadding - 0.5),
          withAttributes: dateAttributes
        )
        context.restoreGraphicsState()
      }
    }
  }

  private static func drawDateCapsule(_ key: DateCapsuleKey) -> NSAttributedString {
    let image = drawDateCapsuleImage(key)
    let attachment = NSTextAttachment()
    attachment.image = image
    let baselineOffset = round((dateCapsuleFont.capHeight - image.size.height) / 2) - 1.5
    attachment.bounds = NSRect(
      x: 0, y: baselineOffset, width: image.size.width, height: image.size.height)
    return NSAttributedString(attachment: attachment)
  }

  private var isDarkAppearanceActive: Bool {
    switch model.settings.appearanceMode {
    case .system:
      return NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    case .light:
      return false
    case .dark:
      return true
    case .automaticByTimeZone:
      let hour =
        Calendar(identifier: .gregorian).dateComponents(
          in: model.settings.anchorTimeZone, from: Date()
        ).hour ?? 12
      return !(7..<19).contains(hour)
    }
  }


  private func handleStatusItemScroll(_ event: NSEvent) {
    if model.settings.clockTimeZones.count <= 1 {
      if event.phase.contains(.began) {
        MenuCueHaptics.performAlignment()
      }
      return
    }

    if event.phase.contains(.began) {
      accumulatedScrollDelta = 0
      didSwitchDuringGesture = false
    }
    if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
      accumulatedScrollDelta = 0
      didSwitchDuringGesture = false
      return
    }
    guard event.momentumPhase.isEmpty else { return }
    let eventDate = Date()
    if event.hasPreciseScrollingDeltas {
      if eventDate.timeIntervalSince(lastWheelSwitchDate) >= 0.22 {
        didSwitchDuringGesture = false
      }
    }
    guard !didSwitchDuringGesture else { return }
    let delta = event.scrollingDeltaY
    guard delta != 0 else { return }
    accumulatedScrollDelta += delta

    let threshold: CGFloat = event.hasPreciseScrollingDeltas ? 6 : 1
    guard abs(accumulatedScrollDelta) >= threshold else { return }
    if !event.hasPreciseScrollingDeltas,
       eventDate.timeIntervalSince(lastWheelSwitchDate) < Self.wheelSwitchCooldown
    {
      return
    }

    guard
      let scrollIntent = ClockCarouselScrollIntent(
        scrollingDeltaY: accumulatedScrollDelta,
        directionInvertedFromDevice: event.isDirectionInvertedFromDevice
      )
    else {
      return
    }
    selectAdjacentClock(
      step: scrollIntent.carouselStep,
      transitionOrigin: scrollIntent.transitionOrigin,
      at: eventDate
    )
    accumulatedScrollDelta = 0
    lastWheelSwitchDate = eventDate
    didSwitchDuringGesture = event.hasPreciseScrollingDeltas
  }

  private func selectAdjacentClock(
    step: Int,
    transitionOrigin: ClockTransitionOrigin,
    at date: Date
  ) {
    let clocks = model.settings.clockTimeZones
    let currentID = currentStatusClock(at: date).id
    guard let nextID = ClockCarouselNavigator.adjacentClockID(
      in: clocks,
      currentID: currentID,
      step: step
    ) else {
      return
    }
    clockSelection.selectTemporarily(
      clockID: nextID,
      at: date,
      duration: model.settings.statusBarSwitchIntervalSeconds
    )
    refreshClockTitle(transitionOrigin: transitionOrigin)
  }


  @MainActor
  private func showContextMenu(relativeTo button: NSStatusBarButton) {
    let menu = NSMenu()
    let overviewItem = NSMenuItem(
      title: L10n.string(popover.isShown ? "Hide Overview" : "Show Overview"),
      action: #selector(togglePopoverFromMenu(_:)),
      keyEquivalent: ""
    )
    overviewItem.target = self
    menu.addItem(overviewItem)

    let shelfItem = NSMenuItem(
      title: L10n.string("File Shelf"),
      action: #selector(toggleFileShelfFromMenu(_:)),
      keyEquivalent: ""
    )
    shelfItem.target = self
    menu.addItem(shelfItem)

    let settingsItem = NSMenuItem(
      title: L10n.string("Settings…"),
      action: #selector(openSettingsFromMenu(_:)),
      keyEquivalent: ","
    )
    settingsItem.target = self
    menu.addItem(settingsItem)

    menu.addItem(
      StatusContextMenuItemFactory.checkForUpdatesItem(
        target: self,
        action: #selector(checkForUpdatesFromMenu(_:)),
        isEnabled: updateService.canCheckForUpdates
      )
    )

    let newEventItem = NSMenuItem(
      title: L10n.string("New Event…"),
      action: #selector(openNewEventFromMenu(_:)),
      keyEquivalent: "n"
    )
    newEventItem.target = self
    newEventItem.isEnabled =
      model.authorizationState.canReadEvents || model.authorizationState == .notDetermined
    menu.addItem(newEventItem)

    menu.addItem(NSMenuItem.separator())
    let quickItem = NSMenuItem(
      title: L10n.string("Quick Time Zone"), action: nil, keyEquivalent: "")
    menu.setSubmenu(quickTimeZoneMenu(), for: quickItem)
    menu.addItem(quickItem)

    menu.addItem(NSMenuItem.separator())
    let exitItem = NSMenuItem(
      title: L10n.string("Exit MenuCue"),
      action: #selector(exitFromMenu(_:)),
      keyEquivalent: "q"
    )
    exitItem.target = self
    menu.addItem(exitItem)

    menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 2), in: button)
  }

  private func quickTimeZoneMenu() -> NSMenu {
    let menu = NSMenu()
    let autoItem = NSMenuItem(
      title: L10n.string("Auto Rotate"),
      action: #selector(clearManualClockSelection(_:)),
      keyEquivalent: ""
    )
    autoItem.target = self
    autoItem.state = clockSelection.persistentClockID == nil ? .on : .off
    menu.addItem(autoItem)
    menu.addItem(NSMenuItem.separator())

    for clock in model.settings.clockTimeZones {
      let item = NSMenuItem(
        title: "\(clock.flag) \(clock.title)", action: #selector(selectClockFromMenu(_:)),
        keyEquivalent: "")
      item.target = self
      item.representedObject = clock.id
      item.toolTip = clock.subtitle
      item.state = clockSelection.persistentClockID == clock.id ? .on : .off
      menu.addItem(item)
    }

    return menu
  }

  @MainActor
  @objc private func togglePopoverFromMenu(_ sender: NSMenuItem) {
    togglePopover(for: .clock)
  }

  @objc private func toggleFileShelfFromMenu(_ sender: NSMenuItem) {
    model.notchCueController.toggleFileShelf()
  }

  @MainActor
  @objc private func openSettingsFromMenu(_ sender: NSMenuItem) {
    // No pane named, so the window comes back on the one the user left it on.
    router.openSettings()
  }

  @MainActor
  @objc private func checkForUpdatesFromMenu(_ sender: NSMenuItem) {
    updateService.checkForUpdates()
  }

  @MainActor
  @objc private func openNewEventFromMenu(_ sender: NSMenuItem) {
    router.openNewEvent()
  }

  @objc private func clearManualClockSelection(_ sender: NSMenuItem) {
    clockSelection.resumeAutomaticRotation()
    refreshClockTitle()
  }

  @objc private func selectClockFromMenu(_ sender: NSMenuItem) {
    guard let clockID = sender.representedObject as? String else { return }
    clockSelection.selectPersistently(clockID: clockID)
    refreshClockTitle()
  }

  @objc private func exitFromMenu(_ sender: NSMenuItem) {
    NSApp.terminate(nil)
  }

  func popoverWillShow(_ notification: Notification) {
    PopoverPresentationState.shared.setVisible(true)
  }

  func popoverDidClose(_ notification: Notification) {
    PopoverPresentationState.shared.setVisible(false)
  }

  @MainActor
  func windowWillClose(_ notification: Notification) {
    guard let window = notification.object as? NSWindow,
      window === settingsWindow || window === dashboardWindow
    else { return }
    // Neither window is released when it closes, so its SwiftUI tree stays alive and
    // `onDisappear` need never run. Saying so here is what stops the work scoped to
    // the window: live readings, the trackpad preview, the `pmset` poll.
    router.setWindow(window === settingsWindow ? .settings : .dashboard, visible: false)
    // Both windows share one activation policy. Dropping back to accessory while the
    // other is still around would take the Dock tile and the menu bar out from under
    // it — and a miniaturized window with no Dock tile cannot be restored at all.
    let sibling = window === settingsWindow ? dashboardWindow : settingsWindow
    if let sibling, sibling.isVisible || sibling.isMiniaturized { return }
    settingsWindowDockController.settingsDidClose()
  }

  /// A window in the Dock is not on screen, and its readings are not being read.
  @MainActor
  func windowDidMiniaturize(_ notification: Notification) {
    guard let window = notification.object as? NSWindow else { return }
    if window === settingsWindow { router.setWindow(.settings, visible: false) }
    if window === dashboardWindow { router.setWindow(.dashboard, visible: false) }
  }

  @MainActor
  func windowDidDeminiaturize(_ notification: Notification) {
    guard let window = notification.object as? NSWindow else { return }
    if window === settingsWindow { router.setWindow(.settings, visible: true) }
    if window === dashboardWindow { router.setWindow(.dashboard, visible: true) }
  }

  /// Brings one of the reusable windows on screen.
  ///
  /// `makeKeyAndOrderFront` does not deminiaturize, so on its own a second deep link
  /// swaps the contents of a window that is still nothing but a tile in the Dock, and
  /// the click looks like it did nothing.
  @MainActor
  private func present(_ window: NSWindow) {
    Self.apply(NSApp.appearance, to: window.contentViewController)
    if window.isMiniaturized {
      window.deminiaturize(nil)
    }
    window.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  /// Puts the settings window on screen on whichever pane the router holds.
  ///
  /// The view tree is built once and never replaced. The old code rebuilt it on every
  /// call so that a repeat deep link would be noticed, and the price was that any
  /// settings entry point reset a window the user already had open back to its first
  /// pane. Repeats are now carried by `AppRouter`'s sequence number instead.
  @MainActor
  private func presentSettingsWindow() {
    popover.performClose(nil)
    settingsWindowDockController.settingsWillShow()
    model.refreshCalendarData()
    model.quickActionService.refreshAll()
    // The panes read these once when they appear, and a reused window does not appear
    // again — so what Settings shows is refreshed on the way in instead.
    model.refreshLaunchAtLoginState()

    let window: NSWindow
    if let settingsWindow {
      window = settingsWindow
    } else {
      let hostingController = NSHostingController(
        rootView: SettingsWindowView(
          model: model,
          updateService: updateService,
          languageService: languageService
        )
        .environmentObject(router)
      )
      hostingController.view.appearance = NSApp.appearance
      window = makeSettingsWindow(hostingController: hostingController)
      window.delegate = self
      settingsWindow = window
    }
    present(window)
    router.setWindow(.settings, visible: true)
  }

  private func makeSettingsWindow(hostingController: NSViewController) -> NSWindow {
    let window = NSWindow(contentViewController: hostingController)
    window.title = L10n.string("MenuCue Settings")
    window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
    window.tabbingMode = .disallowed
    window.setContentSize(NSSize(width: Self.settingsDefaultSize.width, height: Self.settingsDefaultSize.height))
    window.minSize = NSSize(width: 720, height: 540)
    let toolbar = NSToolbar(identifier: "MenuCueSettingsToolbar")
    toolbar.showsBaselineSeparator = false
    window.toolbar = toolbar
    window.toolbarStyle = .unified
    window.titleVisibility = .hidden
    window.titlebarAppearsTransparent = true
    window.titlebarSeparatorStyle = .none
    window.isReleasedWhenClosed = false
    // Order matters: naming the autosave first lets `setFrameUsingName` restore the
    // saved frame, and only a first run — where there is nothing to restore — gets
    // centred. Centring unconditionally is what threw the remembered size away.
    window.setFrameAutosaveName(Self.settingsFrameAutosaveName)
    if !window.setFrameUsingName(Self.settingsFrameAutosaveName) {
      window.center()
    }
    return window
  }

  /// The Dashboard, in a window of its own.
  ///
  /// It was the first item in the settings sidebar and held not one setting: seven
  /// tabs of live readings sitting where preferences are configured. As its own window
  /// it can also stay open next to Settings, which is what someone comparing a reading
  /// against a setting actually wants.
  ///
  /// Built once, like the settings window — which is also what lets the charts keep
  /// their history across a close and reopen.
  @MainActor
  private func presentDashboardWindow() {
    popover.performClose(nil)
    settingsWindowDockController.settingsWillShow()

    let window: NSWindow
    if let dashboardWindow {
      window = dashboardWindow
    } else {
      // The Dashboard's tabs answer to sideways flicks, so this window carries the
      // relay that used to belong to the settings window — where nothing consumed it.
      let relay = SwipeRelay()
      let hostingController = SwipeForwardingController(
        rootView: DashboardView(model: model, swipeRelay: relay)
          .environmentObject(router),
        relay: relay
      )
      hostingController.applyAppearance(NSApp.appearance)
      window = makeDashboardWindow(hostingController: hostingController)
      window.delegate = self
      dashboardWindow = window
    }
    present(window)
    router.setWindow(.dashboard, visible: true)
  }

  private func makeDashboardWindow(hostingController: NSViewController) -> NSWindow {
    let window = NSWindow(contentViewController: hostingController)
    window.title = L10n.string("Dashboard")
    // No `.fullSizeContentView` here: the settings window inherits its titlebar inset
    // from the split view, and this content has no sidebar to inset it.
    window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
    window.tabbingMode = .disallowed
    window.setContentSize(Self.settingsDefaultSize)
    window.minSize = NSSize(width: 720, height: 540)
    window.titlebarSeparatorStyle = .automatic
    window.isReleasedWhenClosed = false

    window.setFrameAutosaveName(Self.dashboardFrameAutosaveName)
    if !window.setFrameUsingName(Self.dashboardFrameAutosaveName) {
      window.center()
    }
    return window
  }

  private static let settingsFrameAutosaveName = "MenuCueSettingsWindow"
  private static let dashboardFrameAutosaveName = "MenuCueDashboardWindow"
  private static let settingsDefaultSize = CGSize(width: 900, height: 680)

  private func showQuickEventWindow() {
    if model.authorizationState == .notDetermined {
      model.requestCalendarAccess()
      return
    }
    guard model.authorizationState.canReadEvents else { return }
    popover.performClose(nil)
    model.refreshCalendarData()

    let hostingController = NSHostingController(
      rootView: QuickEventWindowView(model: model) { [weak self] in
        self?.quickEventWindow?.close()
      }
    )
    hostingController.view.appearance = NSApp.appearance

    let window = quickEventWindow ?? NSWindow(contentViewController: hostingController)
    if quickEventWindow != nil {
      window.contentViewController = hostingController
    } else {
      window.title = L10n.string("New Event")
      window.styleMask = [.titled, .closable]
      window.isReleasedWhenClosed = false
      window.center()
      quickEventWindow = window
    }
    window.contentViewController?.view.appearance = NSApp.appearance
    window.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  @MainActor
  private func togglePopover(for anchor: PopoverAnchor = .clock) {
    let targetTab: PopoverTab = anchor == .status ? .status : .calendar
    if popover.isShown {
      if activePopoverAnchor == anchor && (router.popoverTab ?? .calendar) == targetTab {
        popover.performClose(nil)
        return
      }
      // Clicking the sibling menu-bar icon re-anchors cleanly in one click.
      popover.performClose(nil)
    }
    showPopover(anchor: anchor, tab: targetTab)
  }

  /// Opening the popover refreshes the data behind it, so a popover that is already
  /// open stops here: a tab change routed through `AppRouter` must not cost a full
  /// calendar and action refresh.
  @MainActor
  private func showPopover(anchor: PopoverAnchor = .clock, tab: PopoverTab? = nil) {
    if let tab {
      router.popoverTab = tab
    }
    let anchorButton: NSStatusBarButton?
    switch anchor {
    case .status:
      anchorButton = statusMonitorItem?.button ?? statusItem.button
    case .clock:
      anchorButton = statusItem.button
    }
    guard let button = anchorButton, !popover.isShown else { return }
    activePopoverAnchor = (anchor == .status && statusMonitorItem?.button != nil) ? .status : .clock
    model.refreshCalendarData()
    model.quickActionService.refreshAll()
    refreshClockTitle()
    popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    NSApp.activate(ignoringOtherApps: true)
  }
}
