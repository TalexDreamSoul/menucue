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
    var filterSampledAt: CFAbsoluteTime = 0
    var filterActive = false
    var processSampledAt: CFAbsoluteTime = 0
    var processRunning = false
    var displayBoundsSampledAt: CFAbsoluteTime = 0
    var displayBounds: [(id: CGDirectDisplayID, bounds: CGRect)] = []
    /// Cached IOKit handle for the single HID service carrying `UniversalControlFilterState`
    /// so we never walk all `IOHIDEventService` entries repeatedly.
    var filterService: io_service_t = 0
    var filterServiceLookedUpAt: CFAbsoluteTime = 0
  }

  private static let cacheLock = NSLock()
  private static var cache = ProbeCache()
  private static let filterCacheTTL: CFAbsoluteTime = 0.35
  private static let processCacheTTL: CFAbsoluteTime = 10.0
  private static let displayBoundsCacheTTL: CFAbsoluteTime = 2.0
  private static let serviceLookupRetryTTL: CFAbsoluteTime = 15.0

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
    guard let pointerEvent = CGEvent(source: nil) else { return .local }
    let pointer = pointerEvent.location
    let activeDisplays = cachedActiveDisplayBounds()
    let cursorVisible = cursorIsVisibleFn?() ?? true
    let atOuterEdge = TrackpadInputOwnershipPolicy.isPointerPinnedAtOuterBoundary(
      point: pointer,
      displayBounds: activeDisplays.map(\.bounds),
      tolerance: 4.0
    )

    // Fast path (99.9% of local trackpad frames): when the local cursor is visible and
    // comfortably inside the desktop perimeter, and the last known state was local, avoid
    // any IOKit registry serialization or NSWorkspace process scans completely.
    let wasRemote = lastKnownFilterActive()
    if !cursorVisible || atOuterEdge || wasRemote {
      if cachedUniversalControlFilterActive() {
        return .universalControlRemote
      }
      if !cursorVisible, atOuterEdge, cachedUniversalControlProcessRunning() {
        return .universalControlRemote
      }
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

  private static func lastKnownFilterActive() -> Bool {
    cacheLock.lock()
    let value = cache.filterActive
    cacheLock.unlock()
    return value
  }

  private static func cachedActiveDisplayBounds() -> [(id: CGDirectDisplayID, bounds: CGRect)] {
    let now = CFAbsoluteTimeGetCurrent()
    cacheLock.lock()
    if !cache.displayBounds.isEmpty, now - cache.displayBoundsSampledAt < displayBoundsCacheTTL {
      let result = cache.displayBounds
      cacheLock.unlock()
      return result
    }
    cacheLock.unlock()

    var displayIDs = [CGDirectDisplayID](repeating: 0, count: 16)
    var count: UInt32 = 0
    guard CGGetActiveDisplayList(UInt32(displayIDs.count), &displayIDs, &count) == .success else {
      return []
    }
    let bounds = displayIDs.prefix(Int(count)).map { ($0, CGDisplayBounds($0)) }
    cacheLock.lock()
    cache.displayBounds = bounds
    cache.displayBoundsSampledAt = now
    cacheLock.unlock()
    return bounds
  }

  private static func cachedUniversalControlProcessRunning() -> Bool {
    let now = CFAbsoluteTimeGetCurrent()
    cacheLock.lock()
    if now - cache.processSampledAt < processCacheTTL {
      let running = cache.processRunning
      cacheLock.unlock()
      return running
    }
    cacheLock.unlock()

    let running = NSWorkspace.shared.runningApplications.contains {
      $0.bundleIdentifier == "com.apple.universalcontrol"
    }
    cacheLock.lock()
    cache.processSampledAt = now
    cache.processRunning = running
    cacheLock.unlock()
    return running
  }

  private static func cachedUniversalControlFilterActive() -> Bool {
    let now = CFAbsoluteTimeGetCurrent()
    cacheLock.lock()
    if now - cache.filterSampledAt < filterCacheTTL {
      let active = cache.filterActive
      cacheLock.unlock()
      return active
    }
    let existingService = cache.filterService
    let lastLookup = cache.filterServiceLookedUpAt
    cacheLock.unlock()

    if existingService != 0 {
      if let active = readFilterActive(from: existingService) {
        cacheLock.lock()
        cache.filterSampledAt = now
        cache.filterActive = active
        cacheLock.unlock()
        return active
      }
      // Cached service handle became invalid; release and re-discover below.
      cacheLock.lock()
      if cache.filterService == existingService {
        IOObjectRelease(cache.filterService)
        cache.filterService = 0
      }
      cacheLock.unlock()
    } else if now - lastLookup < serviceLookupRetryTTL {
      cacheLock.lock()
      cache.filterSampledAt = now
      cache.filterActive = false
      cacheLock.unlock()
      return false
    }

    let discovered = discoverUniversalControlFilterService()
    cacheLock.lock()
    cache.filterServiceLookedUpAt = now
    cache.filterSampledAt = now
    if cache.filterService != 0 {
      IOObjectRelease(cache.filterService)
    }
    cache.filterService = discovered.service
    cache.filterActive = discovered.active
    cacheLock.unlock()
    return discovered.active
  }

  private static func readFilterActive(from service: io_service_t) -> Bool? {
    guard
      let rawProps = IORegistryEntryCreateCFProperty(
        service,
        "HIDEventServiceProperties" as CFString,
        kCFAllocatorDefault,
        0
      )?.takeRetainedValue() as? [String: Any],
      let filterData = rawProps["UniversalControlFilterState"] as? Data
    else { return nil }
    return TrackpadInputOwnershipPolicy.isUniversalControlFilterActive(filterData)
  }

  /// Locates the single `IOHIDEventService` exposing `UniversalControlFilterState` and retains
  /// its handle so subsequent probes read only that entry instead of scanning the full HID tree.
  private static func discoverUniversalControlFilterService() -> (service: io_service_t, active: Bool) {
    guard let matching = IOServiceMatching("IOHIDEventService") else { return (0, false) }
    var iterator: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
      return (0, false)
    }
    defer { IOObjectRelease(iterator) }

    while case let service = IOIteratorNext(iterator), service != 0 {
      if let active = readFilterActive(from: service) {
        return (service, active)
      }
      IOObjectRelease(service)
    }
    return (0, false)
  }
}
