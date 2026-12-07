import CoreGraphics
import XCTest

@testable import MenuCue

/// AirPlay mirroring still renders locally, but synthesized local input cannot control the
/// receiver, so only a pointer on the mirror set pauses gesture automation.
final class TrackpadInputOwnershipPolicyTests: XCTestCase {
  func testOnlyAPointerOnTheMirrorSetIsOwnedByTheMirroredDisplay() {
    let mirroredDisplay = CGDirectDisplayID(42)
    let localDisplay = CGDirectDisplayID(43)
    let cases: [(name: String, pointerDisplayID: CGDirectDisplayID?, expected: TrackpadInputOwnership)] = [
      ("mirrored display", mirroredDisplay, .mirroredDisplay),
      ("non-mirrored display", localDisplay, .local),
      ("unknown display", nil, .local),
    ]

    for testCase in cases {
      XCTAssertEqual(
        TrackpadInputOwnershipPolicy.ownership(
          pointerDisplayID: testCase.pointerDisplayID,
          isInMirrorSet: { $0 == mirroredDisplay }
        ),
        testCase.expected,
        testCase.name
      )
    }
  }

  func testUniversalControlFilterStatePayloadDetectsActiveRedirection() {
    let inactive = Data([
      0x0a, 0x01, 0x00, 0x02,
      0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    ])
    let active = Data([
      0x0a, 0x01, 0x00, 0x02,
      0x48, 0x08, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00,
    ])
    XCTAssertFalse(TrackpadInputOwnershipPolicy.isUniversalControlFilterActive(nil))
    XCTAssertFalse(TrackpadInputOwnershipPolicy.isUniversalControlFilterActive(Data([0x0a, 0x01, 0x00, 0x02])))
    XCTAssertFalse(TrackpadInputOwnershipPolicy.isUniversalControlFilterActive(inactive))
    XCTAssertTrue(TrackpadInputOwnershipPolicy.isUniversalControlFilterActive(active))
  }

  func testOuterBoundaryDetectionMatchesClampedUniversalControlEdge() {
    let screens = [
      CGRect(x: 0, y: 0, width: 2056, height: 1329),
      CGRect(x: -2560, y: -111, width: 2560, height: 1440),
    ]
    XCTAssertTrue(
      TrackpadInputOwnershipPolicy.isPointerPinnedAtOuterBoundary(
        point: CGPoint(x: 2055.98, y: 448.23),
        displayBounds: screens
      )
    )
    XCTAssertTrue(
      TrackpadInputOwnershipPolicy.isPointerPinnedAtOuterBoundary(
        point: CGPoint(x: -2559.5, y: 500),
        displayBounds: screens
      )
    )
    XCTAssertFalse(
      TrackpadInputOwnershipPolicy.isPointerPinnedAtOuterBoundary(
        point: CGPoint(x: 1000, y: 600),
        displayBounds: screens
      )
    )
  }

  func testMirroredDisplayAndUniversalControlRespectSettingsPolicies() {
    XCTAssertTrue(
      TrackpadInputOwnership.mirroredDisplay.acceptsLocalAutomation(
        pauseDuringUniversalControl: true,
        pauseOnMirroredDisplay: false
      )
    )
    XCTAssertFalse(
      TrackpadInputOwnership.mirroredDisplay.acceptsLocalAutomation(
        pauseDuringUniversalControl: true,
        pauseOnMirroredDisplay: true
      )
    )
    XCTAssertFalse(
      TrackpadInputOwnership.universalControlRemote.acceptsLocalAutomation(
        pauseDuringUniversalControl: true,
        pauseOnMirroredDisplay: false
      )
    )
    XCTAssertTrue(
      TrackpadInputOwnership.universalControlRemote.acceptsLocalAutomation(
        pauseDuringUniversalControl: false,
        pauseOnMirroredDisplay: false
      )
    )
  }

  func testSidecarDisplayDetectionDistinguishesIPadFromBuiltInAndExternalMonitors() {
    XCTAssertTrue(
      TrackpadInputOwnershipPolicy.isSidecarDisplay(
        localizedName: "Sidecar Display",
        isBuiltIn: false,
        vendorNumber: 0x0610
      )
    )
    XCTAssertTrue(
      TrackpadInputOwnershipPolicy.isSidecarDisplay(
        localizedName: "iPad Pro",
        isBuiltIn: false,
        vendorNumber: 0x0610
      )
    )
    XCTAssertFalse(
      TrackpadInputOwnershipPolicy.isSidecarDisplay(
        localizedName: "Built-in Retina Display",
        isBuiltIn: true,
        vendorNumber: 0x0610
      )
    )
    XCTAssertFalse(
      TrackpadInputOwnershipPolicy.isSidecarDisplay(
        localizedName: "DELL D2720DS",
        isBuiltIn: false,
        vendorNumber: 4268
      )
    )
  }

  func testDisplayBrightnessTargetPolicyFallsBackToBuiltInOnSidecarAndExternalDisplay() {
    let builtIn = DisplayBrightnessTargetPolicy.Candidate(
      id: 1, isBuiltIn: true, supportsBrightness: true, isSidecar: false
    )
    let sidecar = DisplayBrightnessTargetPolicy.Candidate(
      id: 9, isBuiltIn: false, supportsBrightness: false, isSidecar: true
    )
    let dell = DisplayBrightnessTargetPolicy.Candidate(
      id: 3, isBuiltIn: false, supportsBrightness: false, isSidecar: false
    )

    XCTAssertEqual(
      DisplayBrightnessTargetPolicy.selectTarget(
        pointerDisplayID: builtIn.id,
        candidates: [builtIn, sidecar, dell],
        allowsBuiltInFallback: true
      ),
      .direct(builtIn.id)
    )
    XCTAssertEqual(
      DisplayBrightnessTargetPolicy.selectTarget(
        pointerDisplayID: sidecar.id,
        candidates: [builtIn, sidecar, dell],
        allowsBuiltInFallback: true
      ),
      .builtInFallback(builtIn.id)
    )
    XCTAssertEqual(
      DisplayBrightnessTargetPolicy.selectTarget(
        pointerDisplayID: dell.id,
        candidates: [builtIn, sidecar, dell],
        allowsBuiltInFallback: true
      ),
      .builtInFallback(builtIn.id)
    )
    XCTAssertEqual(
      DisplayBrightnessTargetPolicy.selectTarget(
        pointerDisplayID: sidecar.id,
        candidates: [builtIn, sidecar],
        allowsBuiltInFallback: false
      ),
      .unsupported(isSidecar: true)
    )
  }
}
