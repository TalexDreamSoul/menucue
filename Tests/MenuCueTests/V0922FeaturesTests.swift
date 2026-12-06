import Foundation
import MenuCueHelperProtocol
import XCTest

@testable import MenuCue

final class V0922FeaturesTests: XCTestCase {
  // MARK: - PowerHelper v4 & Charge Limit Evaluator

  func testProtocolV4AdvertisesChargeLimitCapabilityAndClampsRange() {
    XCTAssertGreaterThanOrEqual(PowerHelperProtocolInfo.currentVersion, 4)
    XCTAssertTrue(PowerHelperProtocolInfo.currentCapabilities.contains(.chargeLimit))
    XCTAssertEqual(ChargeLimitCommand.clampedLimitPercent(30), 60)
    XCTAssertEqual(ChargeLimitCommand.clampedLimitPercent(80), 80)
    XCTAssertEqual(ChargeLimitCommand.clampedLimitPercent(100), 95)
  }

  func testChargeLimitSailingHysteresisAndThermalProtection() {
    let settings = ChargeLimitSettings(
      isEnabled: true,
      limitPercent: 80,
      sailingDeltaPercent: 5,
      pauseOnHighTemperatureCelsius: 40,
      notifyOnLimitOrHeat: true,
      isTopUpActive: false
    )

    func battery(_ pct: Int, onAC: Bool = true, temp: Double? = 32) -> BatteryStatus {
      BatteryStatus(
        percentage: pct,
        isCharging: onAC && pct < 80,
        isOnAC: onAC,
        timeRemainingMinutes: nil,
        flow: BatteryFlow(watts: 0, percentPerHour: 0),
        telemetry: PowerTelemetry(adapterRatedWatts: 140, systemInWatts: 30, systemLoadWatts: 30, temperatureCelsius: temp)
      )
    }

    // Reaches 80% -> inhibit
    XCTAssertEqual(
      ChargeLimitEvaluator.evaluate(battery: battery(80), settings: settings, currentlyInhibited: false),
      .inhibit(.limitReached)
    )
    // Inside Sailing band (77%, resume is 75%) while inhibited -> keep inhibited
    XCTAssertEqual(
      ChargeLimitEvaluator.evaluate(battery: battery(77), settings: settings, currentlyInhibited: true),
      .keep
    )
    // Drops to 75% -> allow charging again
    XCTAssertEqual(
      ChargeLimitEvaluator.evaluate(battery: battery(75), settings: settings, currentlyInhibited: true),
      .allow(.belowResumeThreshold)
    )
    // High battery temperature >= 40°C -> thermal pause even at 50%
    XCTAssertEqual(
      ChargeLimitEvaluator.evaluate(battery: battery(50, temp: 41.2), settings: settings, currentlyInhibited: false),
      .inhibit(.highTemperature(41.2))
    )
    // Top-up override allows charging past 80% and auto-clears at 99% or unplug
    var topUp = settings
    topUp.isTopUpActive = true
    XCTAssertEqual(
      ChargeLimitEvaluator.evaluate(battery: battery(85), settings: topUp, currentlyInhibited: true),
      .allow(.topUpActive)
    )
    XCTAssertTrue(ChargeLimitEvaluator.shouldAutoClearTopUp(battery: battery(99), settings: topUp))
    XCTAssertTrue(ChargeLimitEvaluator.shouldAutoClearTopUp(battery: battery(82, onAC: false), settings: topUp))
    XCTAssertFalse(ChargeLimitEvaluator.shouldAutoClearTopUp(battery: battery(85, onAC: true), settings: topUp))
  }

  // MARK: - AI Agent Guard Tracker

  func testAgentGuardTracksProcessLifecycleFiltersShortRunsAndDedupsHook() {
    var tracker = AgentGuardTracker()
    let t0 = Date(timeIntervalSince1970: 1_000)

    // Short 5s run should not emit a noisy alert when minimum is 20s
    let step1 = tracker.step(
      processes: [DetectedAgentProcess(pid: 101, executableName: "claude")],
      hookPayload: nil,
      hookFileModificationDate: nil,
      now: t0,
      minimumRunSeconds: 20
    )
    XCTAssertTrue(step1.shouldKeepAwake)
    XCTAssertEqual(step1.sessions.count, 1)
    XCTAssertEqual(step1.sessions.first?.name, "Claude Code")
    XCTAssertTrue(step1.events.isEmpty)

    let stepShortExit = tracker.step(
      processes: [],
      hookPayload: nil,
      hookFileModificationDate: nil,
      now: t0.addingTimeInterval(5),
      minimumRunSeconds: 20
    )
    XCTAssertFalse(stepShortExit.shouldKeepAwake)
    XCTAssertTrue(stepShortExit.events.isEmpty)

    // Long 45s Codex run should hold keep-awake and emit a completion event
    let stepLongStart = tracker.step(
      processes: [DetectedAgentProcess(pid: 202, executableName: "codex")],
      hookPayload: nil,
      hookFileModificationDate: nil,
      now: t0.addingTimeInterval(10),
      minimumRunSeconds: 20
    )
    XCTAssertTrue(stepLongStart.shouldKeepAwake)

    let stepLongDone = tracker.step(
      processes: [],
      hookPayload: nil,
      hookFileModificationDate: nil,
      now: t0.addingTimeInterval(55),
      minimumRunSeconds: 20
    )
    XCTAssertFalse(stepLongDone.shouldKeepAwake)
    XCTAssertEqual(stepLongDone.events.count, 1)
    XCTAssertEqual(stepLongDone.events.first?.agentName, "Codex")
    XCTAssertEqual(stepLongDone.events.first?.state, .completed)

    // Hook waiting_input emits once and dedups identical repeat polls
    let hookTime = t0.addingTimeInterval(60)
    let hook = AgentHookPayload(
      agent: "claude",
      state: .waitingInput,
      task: "Approve migration",
      quotaRemainingPercent: 78,
      resetAt: nil,
      updatedAt: hookTime
    )
    let stepHook1 = tracker.step(
      processes: [],
      hookPayload: hook,
      hookFileModificationDate: hookTime,
      now: hookTime.addingTimeInterval(2),
      minimumRunSeconds: 20
    )
    XCTAssertEqual(stepHook1.events.count, 1)
    XCTAssertEqual(stepHook1.events.first?.state, .waitingInput)

    let stepHook2 = tracker.step(
      processes: [],
      hookPayload: hook,
      hookFileModificationDate: hookTime,
      now: hookTime.addingTimeInterval(14),
      minimumRunSeconds: 20
    )
    XCTAssertTrue(stepHook2.events.isEmpty)
  }

  // MARK: - Notch Cue Geometry & File Shelf Store

  func testNotchCueGeometryHandlesNotchedAndNonNotchedDisplays() {
    let notched = NotchCueGeometry.placement(
      screenFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
      visibleFrame: CGRect(x: 0, y: 60, width: 1512, height: 884),
      safeAreaTop: 38,
      auxiliaryTopLeft: CGRect(x: 0, y: 944, width: 656, height: 38),
      auxiliaryTopRight: CGRect(x: 856, y: 944, width: 656, height: 38),
      panelSize: CGSize(width: 356, height: 108)
    )
    XCTAssertTrue(notched.anchoredToNotch)
    XCTAssertEqual(notched.frame.maxY, 982)
    XCTAssertEqual(notched.frame.midX, 756, accuracy: 1)

    let external = NotchCueGeometry.placement(
      screenFrame: CGRect(x: 0, y: 0, width: 2560, height: 1440),
      visibleFrame: CGRect(x: 0, y: 60, width: 2560, height: 1355),
      safeAreaTop: 0,
      auxiliaryTopLeft: nil,
      auxiliaryTopRight: nil,
      panelSize: CGSize(width: 356, height: 66)
    )
    XCTAssertFalse(external.anchoredToNotch)
    XCTAssertEqual(external.frame.maxY, 1409)

    XCTAssertTrue(
      NotchCueGeometry.isPointInDragHotZone(
        CGPoint(x: 756, y: 970),
        screenFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
        safeAreaTop: 38
      )
    )
    XCTAssertFalse(
      NotchCueGeometry.isPointInDragHotZone(
        CGPoint(x: 756, y: 500),
        screenFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
        safeAreaTop: 38
      )
    )
  }

  func testFileShelfStoreDeduplicatesAndCapsItems() {
    let store = FileShelfStore()
    for i in 1...15 {
      store.insertForTesting(FileShelfItem(url: URL(fileURLWithPath: "/tmp/file-\(i).txt"), sizeBytes: UInt64(i * 100)))
    }
    XCTAssertEqual(store.items.count, FileShelfStore.maxItems)
    XCTAssertEqual(store.items.first?.name, "file-15.txt")

    // Re-inserting moves existing item to top without duplicating
    store.insertForTesting(FileShelfItem(url: URL(fileURLWithPath: "/tmp/file-10.txt"), sizeBytes: 1000))
    XCTAssertEqual(store.items.count, FileShelfStore.maxItems)
    XCTAssertEqual(store.items.first?.name, "file-10.txt")

    store.remove(id: "/tmp/file-10.txt")
    XCTAssertEqual(store.items.count, FileShelfStore.maxItems - 1)

    store.clear()
    XCTAssertTrue(store.items.isEmpty)
  }

  // MARK: - Calendar Hover Side Panel Geometry

  func testCalendarHoverPanelPlacesLeftByDefaultAndFlipsRightNearLeftEdge() {
    let screen = CGRect(x: 0, y: 0, width: 1512, height: 940)
    let panelSize = CGSize(width: 252, height: 180)

    // Standard right-side menu bar popover -> side panel sits cleanly to the LEFT
    let rightPopover = CGRect(x: 1120, y: 260, width: 360, height: 680)
    let leftFrame = CalendarHoverPanelGeometry.frame(
      popoverFrame: rightPopover,
      screenVisibleFrame: screen,
      panelSize: panelSize
    )
    XCTAssertEqual(leftFrame.maxX, rightPopover.minX - CalendarHoverPanelGeometry.horizontalGap)

    // Popover close to left edge -> flips cleanly to the RIGHT
    let leftEdgePopover = CGRect(x: 40, y: 260, width: 360, height: 680)
    let flippedFrame = CalendarHoverPanelGeometry.frame(
      popoverFrame: leftEdgePopover,
      screenVisibleFrame: screen,
      panelSize: panelSize
    )
    XCTAssertEqual(flippedFrame.minX, leftEdgePopover.maxX + CalendarHoverPanelGeometry.horizontalGap)
  }

  // MARK: - Cleaning Mode Minimized Restore Safety

  func testCleaningModeSetHUDMinimizedTogglesWithoutStoppingSession() {
    let controller = CleaningModeController(
      accessibilityPermissionRequester: GrantedAccessibilityStub(),
      keyboardEventBlockerFactory: { NoOpKeyboardBlockerStub() },
      isEscapePhysicallyHeld: { false }
    )
    controller.setHUDMinimized(true)
    XCTAssertTrue(controller.isHUDMinimized)
    controller.setHUDMinimized(false)
    XCTAssertFalse(controller.isHUDMinimized)
  }
}

private struct GrantedAccessibilityStub: AccessibilityPermissionRequesting {
  var status: AccessibilityPermissionStatus { .granted }
  func requestAccess() -> Bool { true }
}

private final class NoOpKeyboardBlockerStub: KeyboardEventBlocking {
  func start(
    accessibilityPermissionRequester: AccessibilityPermissionRequesting,
    onEscapeHeld: @escaping () -> Void
  ) -> KeyboardEventBlockerStartResult { .started }
  func stop() {}
}
