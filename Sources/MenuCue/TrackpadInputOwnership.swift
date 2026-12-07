import AppKit
import CoreGraphics
import Foundation
import IOKit

/// Which system currently owns the pointer's display surface.
enum TrackpadInputOwnership: Equatable {
  case local
  /// The pointer is on a mirrored display set (e.g. AirPlay mirroring or Sidecar mirroring).
  case mirroredDisplay
  /// Apple Universal Control is actively steering a remote Mac or iPad across the screen edge.
  case universalControlRemote
  /// Pointer coordinates sit outside every local display and cannot be attributed locally.
  case remoteOrUnknown

  var acceptsLocalAutomation: Bool { self == .local }

  func acceptsLocalAutomation(
    pauseDuringUniversalControl: Bool,
    pauseOnMirroredDisplay: Bool
  ) -> Bool {
    switch self {
    case .local:
      return true
    case .mirroredDisplay:
      return !pauseOnMirroredDisplay
    case .universalControlRemote:
      return !pauseDuringUniversalControl
    case .remoteOrUnknown:
      return false
    }
  }
}

/// Live snapshot of connected multi-display / Sidecar / Universal Control state for Diagnostics.
struct TrackpadDisplayEnvironment: Equatable {
  let activeDisplayCount: Int
  let hasSidecarDisplay: Bool
  let isUniversalControlRunning: Bool
  let isMirroredDisplay: Bool

  static func current() -> Self {
    let screens = NSScreen.screens
    var hasSidecar = false
    var isMirrored = false
    let screenNumberKey = NSDeviceDescriptionKey("NSScreenNumber")
    for screen in screens {
      guard let number = screen.deviceDescription[screenNumberKey] as? NSNumber else { continue }
      let displayID = CGDirectDisplayID(number.uint32Value)
      let isBuiltIn = CGDisplayIsBuiltin(displayID) != 0
      if CGDisplayIsInMirrorSet(displayID) != 0 {
        isMirrored = true
      }
      if TrackpadInputOwnershipPolicy.isSidecarDisplay(
        localizedName: screen.localizedName,
        isBuiltIn: isBuiltIn,
        vendorNumber: CGDisplayVendorNumber(displayID)
      ) {
        hasSidecar = true
      }
    }
    let ucRunning = NSWorkspace.shared.runningApplications.contains {
      $0.bundleIdentifier == "com.apple.universalcontrol"
    }
    return Self(
      activeDisplayCount: screens.count,
      hasSidecarDisplay: hasSidecar,
      isUniversalControlRunning: ucRunning,
      isMirroredDisplay: isMirrored
    )
  }
}

enum TrackpadInputOwnershipPolicy {
  static func ownership(
    pointerDisplayID: CGDirectDisplayID?,
    isInMirrorSet: (CGDirectDisplayID) -> Bool
  ) -> TrackpadInputOwnership {
    guard let pointerDisplayID, isInMirrorSet(pointerDisplayID) else { return .local }
    return .mirroredDisplay
  }

  /// macOS's `UniversalControlServiceFilter.plugin` publishes a 28-byte `UniversalControlFilterState`
  /// buffer under `IOHIDEventService`'s `HIDEventServiceProperties`. Bytes 0...3 are the fixed
  /// header (`0a 01 00 02`); any non-zero byte in the remaining mask payload indicates active
  /// Universal Control HID event redirection to a remote Mac or iPad.
  static func isUniversalControlFilterActive(_ filterStateData: Data?) -> Bool {
    guard let data = filterStateData, data.count > 4 else { return false }
    return data.dropFirst(4).contains { $0 != 0 }
  }

  /// True when a point is clamped to the outermost perimeter of the combined desktop bounds,
  /// which is where macOS WindowServer parks the local cursor after Universal Control crosses
  /// onto another Mac or iPad.
  static func isPointerPinnedAtOuterBoundary(
    point: CGPoint,
    displayBounds: [CGRect],
    tolerance: CGFloat = 2.0
  ) -> Bool {
    guard !displayBounds.isEmpty else { return false }
    let minX = displayBounds.map(\.minX).min() ?? 0
    let maxX = displayBounds.map(\.maxX).max() ?? 0
    let minY = displayBounds.map(\.minY).min() ?? 0
    let maxY = displayBounds.map(\.maxY).max() ?? 0
    return abs(point.x - minX) <= tolerance
      || abs(point.x - maxX) <= tolerance
      || abs(point.y - minY) <= tolerance
      || abs(point.y - maxY) <= tolerance
  }

  /// Identifies Sidecar iPad displays without falsely matching built-in panels or Apple Studio/Pro
  /// external monitors.
  static func isSidecarDisplay(
    localizedName: String,
    isBuiltIn: Bool,
    vendorNumber: UInt32
  ) -> Bool {
    guard !isBuiltIn else { return false }
    if localizedName.localizedCaseInsensitiveContains("Sidecar")
      || localizedName.localizedCaseInsensitiveContains("iPad")
    {
      return true
    }
    // Apple AirPlay / Sidecar virtual displays sometimes localize with "AirPlay" under vendor 0x0610.
    if vendorNumber == 0x0610 && localizedName.localizedCaseInsensitiveContains("AirPlay") {
      return true
    }
    return false
  }
}

enum SystemTrackpadInputOwnership {
  private struct ProbeCache {
    var sampledAt: CFAbsoluteTime = 0
    var universalControlFilterActive = false
    var universalControlProcessRunning = false
  }

  private static let cacheLock = NSLock()
  private static var cache = ProbeCache()
  private static let cacheTTL: CFAbsoluteTime = 0.08

  private static let cursorIsVisibleFn: (@convention(c) () -> Bool)? = {
    guard
      let handle = dlopen(
        "/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices",
        RTLD_LAZY | RTLD_LOCAL
      ),
      let sym = dlsym(handle, "CGCursorIsVisible")
    else { return nil }
    return unsafeBitCast(sym, to: (@convention(c) () -> Bool).self)
  }()

  static func current() -> TrackpadInputOwnership {
    let ucState = cachedUniversalControlState()
    if ucState.filterActive {
      return .universalControlRemote
    }

    guard let pointerEvent = CGEvent(source: nil) else { return .local }
    let pointer = pointerEvent.location

    let activeDisplays = activeDisplayBounds()
    if ucState.processRunning,
      let isCursorVisible = cursorIsVisibleFn,
      !isCursorVisible(),
      TrackpadInputOwnershipPolicy.isPointerPinnedAtOuterBoundary(
        point: pointer,
        displayBounds: activeDisplays.map(\.bounds)
      )
    {
      return .universalControlRemote
    }

    var displayID = CGDirectDisplayID()
    var displayCount: UInt32 = 0
    if CGGetDisplaysWithPoint(pointer, 1, &displayID, &displayCount) == .success,
      displayCount == 1
    {
      return TrackpadInputOwnershipPolicy.ownership(
        pointerDisplayID: displayID,
        isInMirrorSet: { CGDisplayIsInMirrorSet($0) != 0 }
      )
    }

    // `CGGetDisplaysWithPoint` uses half-open bounds and misses a pointer sitting exactly on
    // `maxX`/`maxY` (common along Sidecar and multi-display borders). Check inclusive bounds
    // before concluding the pointer left every local display.
    if let matched = activeDisplays.first(where: { item in
      pointer.x >= item.bounds.minX && pointer.x <= item.bounds.maxX
        && pointer.y >= item.bounds.minY && pointer.y <= item.bounds.maxY
    }) {
      return TrackpadInputOwnershipPolicy.ownership(
        pointerDisplayID: matched.id,
        isInMirrorSet: { CGDisplayIsInMirrorSet($0) != 0 }
      )
    }

    return .remoteOrUnknown
  }

  private static func activeDisplayBounds() -> [(id: CGDirectDisplayID, bounds: CGRect)] {
    var displayIDs = [CGDirectDisplayID](repeating: 0, count: 16)
    var count: UInt32 = 0
    guard CGGetActiveDisplayList(UInt32(displayIDs.count), &displayIDs, &count) == .success else {
      return []
    }
    return displayIDs.prefix(Int(count)).map { ($0, CGDisplayBounds($0)) }
  }

  private static func cachedUniversalControlState() -> (filterActive: Bool, processRunning: Bool) {
    let now = CFAbsoluteTimeGetCurrent()
    cacheLock.lock()
    if now - cache.sampledAt < cacheTTL {
      let result = (cache.universalControlFilterActive, cache.universalControlProcessRunning)
      cacheLock.unlock()
      return result
    }
    cacheLock.unlock()

    let filterActive = readUniversalControlFilterActive()
    let running = NSWorkspace.shared.runningApplications.contains {
      $0.bundleIdentifier == "com.apple.universalcontrol"
    }

    cacheLock.lock()
    cache.sampledAt = now
    cache.universalControlFilterActive = filterActive
    cache.universalControlProcessRunning = running
    cacheLock.unlock()
    return (filterActive, running)
  }

  /// Reads `HIDEventServiceProperties["UniversalControlFilterState"]` in-process via IOKit
  /// (~0.1 ms, zero subprocesses) to detect active Universal Control HID stream redirection.
  private static func readUniversalControlFilterActive() -> Bool {
    guard let matching = IOServiceMatching("IOHIDEventService") else { return false }
    var iterator: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
      return false
    }
    defer { IOObjectRelease(iterator) }

    while case let service = IOIteratorNext(iterator), service != 0 {
      defer { IOObjectRelease(service) }
      guard
        let rawProps = IORegistryEntryCreateCFProperty(
          service,
          "HIDEventServiceProperties" as CFString,
          kCFAllocatorDefault,
          0
        )?.takeRetainedValue() as? [String: Any],
        let filterData = rawProps["UniversalControlFilterState"] as? Data
      else { continue }

      if TrackpadInputOwnershipPolicy.isUniversalControlFilterActive(filterData) {
        return true
      }
    }
    return false
  }
}
