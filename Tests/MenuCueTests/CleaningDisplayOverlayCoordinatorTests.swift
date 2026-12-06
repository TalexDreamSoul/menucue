import AppKit
import XCTest
@testable import MenuCue

final class CleaningDisplayOverlayCoordinatorTests: XCTestCase {
  func testStartCreatesOneOverlayPerDisplay() {
    let displays = [
      CleaningDisplaySnapshot(id: 1, frame: NSRect(x: 0, y: 0, width: 1440, height: 900)),
      CleaningDisplaySnapshot(id: 2, frame: NSRect(x: 1440, y: 0, width: 1920, height: 1080)),
    ]
    let harness = OverlayCoordinatorHarness(displays: displays)

    harness.coordinator.start()

    XCTAssertEqual(harness.created.map(\.displayID), [1, 2])
    XCTAssertEqual(harness.coordinator.overlayCount, 2)
  }

  func testDisplayChangeReconcilesRemovedRetainedAndAddedDisplays() {
    let harness = OverlayCoordinatorHarness(displays: [
      CleaningDisplaySnapshot(id: 1, frame: NSRect(x: 0, y: 0, width: 1440, height: 900)),
      CleaningDisplaySnapshot(id: 2, frame: NSRect(x: 1440, y: 0, width: 1920, height: 1080)),
    ])
    harness.coordinator.start()
    let retainedOverlay = harness.created[1]

    harness.displays = [
      CleaningDisplaySnapshot(id: 2, frame: NSRect(x: 0, y: 0, width: 1728, height: 1117)),
      CleaningDisplaySnapshot(id: 3, frame: NSRect(x: -1280, y: 0, width: 1280, height: 720)),
    ]
    harness.notificationCenter.post(name: harness.changeNotification, object: nil)

    XCTAssertEqual(harness.created.map(\.displayID), [1, 2, 3])
    XCTAssertEqual(harness.removed.map(\.displayID), [1])
    XCTAssertTrue(
      harness.updated.contains { overlay, display in
        overlay === retainedOverlay && display.id == 2
          && display.frame == harness.displays[0].frame
      }
    )
    XCTAssertEqual(harness.coordinator.overlayCount, 2)
  }

  func testInitialWindowContentRectUsesScreenLocalCoordinates() {
    let display = CleaningDisplaySnapshot(
      id: 11,
      frame: NSRect(x: 2056, y: 137, width: 1590, height: 1192)
    )

    XCTAssertEqual(
      CleaningOverlayWindowFactory.contentRect(for: display),
      NSRect(x: 0, y: 0, width: 1590, height: 1192)
    )
  }

  @MainActor
  func testWindowTargetsConnectedNonPrimaryScreenWithoutDoubleApplyingItsOrigin() throws {
    _ = NSApplication.shared
    guard let screen = NSScreen.screens.first(where: { $0.frame.origin != .zero }) else {
      throw XCTSkip("No connected non-primary display")
    }
    let display = try XCTUnwrap(CleaningDisplaySnapshot(screen: screen))

    let window = try XCTUnwrap(CleaningOverlayWindowFactory.makeWindow(for: display))
    defer { window.close() }

    XCTAssertFalse(window.isVisible, "factory must not present test windows")
    XCTAssertEqual(window.frame, screen.frame)
    XCTAssertEqual(CleaningDisplaySnapshot(screen: try XCTUnwrap(window.screen))?.id, display.id)
    XCTAssertEqual(window.level, .screenSaver)
    XCTAssertTrue(window.collectionBehavior.contains(.canJoinAllSpaces))
    XCTAssertTrue(window.collectionBehavior.contains(.fullScreenAuxiliary))
    XCTAssertTrue(window.collectionBehavior.contains(.stationary))
    XCTAssertEqual(window.backgroundColor, .black)
    XCTAssertTrue(window.isOpaque)
    XCTAssertFalse(window.hasShadow)
    XCTAssertFalse(window.isReleasedWhenClosed)
  }

  func testStopRemovesOverlaysAndDisplayObserver() {
    let harness = OverlayCoordinatorHarness(displays: [
      CleaningDisplaySnapshot(id: 1, frame: NSRect(x: 0, y: 0, width: 1440, height: 900))
    ])
    harness.coordinator.start()

    harness.coordinator.stop()
    harness.displays = [
      CleaningDisplaySnapshot(id: 2, frame: NSRect(x: 0, y: 0, width: 1920, height: 1080))
    ]
    harness.notificationCenter.post(name: harness.changeNotification, object: nil)

    XCTAssertEqual(harness.removed.map(\.displayID), [1])
    XCTAssertEqual(harness.created.map(\.displayID), [1])
    XCTAssertEqual(harness.coordinator.overlayCount, 0)
  }

  func testHoldTrackerAdvancesResetsAndCompletesDeterministically() {
    var tracker = CleaningHoldTracker(requiredDuration: 3.0)
    let start = Date(timeIntervalSince1970: 1_000)

    XCTAssertFalse(tracker.update(isHeld: false, at: start))
    XCTAssertEqual(tracker.progress, 0)

    XCTAssertFalse(tracker.update(isHeld: true, at: start))
    XCTAssertEqual(tracker.progress, 0, accuracy: 0.001)

    XCTAssertFalse(tracker.update(isHeld: true, at: start.addingTimeInterval(1.5)))
    XCTAssertEqual(tracker.progress, 0.5, accuracy: 0.001)

    // Releasing early must reset cleanly without completing.
    XCTAssertFalse(tracker.update(isHeld: false, at: start.addingTimeInterval(2.0)))
    XCTAssertEqual(tracker.progress, 0)

    // Fresh continuous 3-second hold reaches 1.0 and signals completion.
    let secondStart = start.addingTimeInterval(5.0)
    XCTAssertFalse(tracker.update(isHeld: true, at: secondStart))
    XCTAssertFalse(tracker.update(isHeld: true, at: secondStart.addingTimeInterval(2.9)))
    XCTAssertTrue(tracker.update(isHeld: true, at: secondStart.addingTimeInterval(3.0)))
    XCTAssertEqual(tracker.progress, 1.0, accuracy: 0.001)
  }

  func testCleaningSurfaceStylesCoverDarkAndLightInspectionSurfaces() {
    XCTAssertEqual(CleaningSurfaceStyle.allCases, [.obsidian, .matte, .bright])
    XCTAssertFalse(CleaningSurfaceStyle.obsidian.isLightSurface)
    XCTAssertFalse(CleaningSurfaceStyle.matte.isLightSurface)
    XCTAssertTrue(CleaningSurfaceStyle.bright.isLightSurface)
  }
}

private final class OverlayCoordinatorHarness {
  let notificationCenter = NotificationCenter()
  let changeNotification = Notification.Name("CleaningDisplayOverlayCoordinatorTests.change")
  var displays: [CleaningDisplaySnapshot]
  var created: [FakeCleaningOverlay] = []
  var updated: [(FakeCleaningOverlay, CleaningDisplaySnapshot)] = []
  var removed: [FakeCleaningOverlay] = []

  lazy var coordinator = CleaningDisplayOverlayCoordinator<FakeCleaningOverlay>(
    notificationCenter: notificationCenter,
    changeNotification: changeNotification,
    displays: { [unowned self] in displays },
    makeOverlay: { [unowned self] display in
      let overlay = FakeCleaningOverlay(displayID: display.id)
      created.append(overlay)
      return overlay
    },
    updateOverlay: { [unowned self] overlay, display in
      updated.append((overlay, display))
    },
    removeOverlay: { [unowned self] overlay in
      removed.append(overlay)
    }
  )

  init(displays: [CleaningDisplaySnapshot]) {
    self.displays = displays
  }
}

private final class FakeCleaningOverlay {
  let displayID: CGDirectDisplayID

  init(displayID: CGDirectDisplayID) {
    self.displayID = displayID
  }
}
