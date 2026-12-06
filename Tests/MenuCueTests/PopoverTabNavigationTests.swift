import XCTest

@testable import MenuCue

final class PopoverTabNavigationTests: XCTestCase {
  func testMovingForwardCyclesThroughTabsAndWraps() {
    XCTAssertEqual(PopoverTab.calendar.moving(by: 1), .status)
    XCTAssertEqual(PopoverTab.status.moving(by: 1), .calendar)
  }

  func testMovingBackwardCyclesThroughTabsAndWraps() {
    XCTAssertEqual(PopoverTab.calendar.moving(by: -1), .status)
    XCTAssertEqual(PopoverTab.status.moving(by: -1), .calendar)
  }

  func testLegacyTabsMigrateCleanlyIntoStatusWithoutDuplicates() {
    XCTAssertEqual(PopoverTab.migrating(rawValue: "overview"), .status)
    XCTAssertEqual(PopoverTab.migrating(rawValue: "power"), .status)
    XCTAssertEqual(PopoverTab.migrating(rawValue: "actions"), .status)
    XCTAssertEqual(PopoverTab.migrating(rawValue: "calendar"), .calendar)
    XCTAssertEqual(
      PopoverTab.normalizedOrder(rawValues: ["status", "calendar", "overview", "power", "actions"]),
      [.status, .calendar]
    )
  }

  func testOnlyUserShortcutModifiersBlockArrowNavigation() {
    XCTAssertTrue(PopoverTab.allowsNavigation(modifiers: []))
    XCTAssertTrue(PopoverTab.allowsNavigation(modifiers: [.capsLock, .numericPad]))

    XCTAssertFalse(PopoverTab.allowsNavigation(modifiers: [.shift]))
    XCTAssertFalse(PopoverTab.allowsNavigation(modifiers: [.control]))
    XCTAssertFalse(PopoverTab.allowsNavigation(modifiers: [.option]))
    XCTAssertFalse(PopoverTab.allowsNavigation(modifiers: [.command]))
  }
}
