import Foundation

enum PopoverTab: String, CaseIterable, Codable, Identifiable {
  case calendar
  case status

  var id: String { rawValue }

  /// Migrates legacy tab identifiers (`overview`, `power`, `actions`) cleanly onto `.status`
  /// so previously saved preferences, deep links, and shortcuts keep working seamlessly.
  static func migrating(rawValue: String) -> PopoverTab? {
    switch rawValue {
    case "calendar":
      return .calendar
    case "status", "overview", "power", "actions":
      return .status
    default:
      return nil
    }
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    let raw = try container.decode(String.self)
    guard let mapped = Self.migrating(rawValue: raw) else {
      throw DecodingError.dataCorruptedError(
        in: container,
        debugDescription: "Unknown PopoverTab rawValue: \(raw)"
      )
    }
    self = mapped
  }

  static func normalizedOrder(rawValues: [String]) -> [PopoverTab] {
    var seen = Set<PopoverTab>()
    var tabs = rawValues.compactMap(Self.migrating(rawValue:)).filter {
      seen.insert($0).inserted
    }
    for tab in allCases where !seen.contains(tab) {
      if let index = allCases.firstIndex(of: tab) {
        let insertIndex = min(index, tabs.count)
        tabs.insert(tab, at: insertIndex)
      } else {
        tabs.append(tab)
      }
      seen.insert(tab)
    }
    return tabs
  }

  func moving(by offset: Int) -> PopoverTab {
    moving(by: offset, in: Self.allCases)
  }

  func moving(by offset: Int, in tabs: [PopoverTab]) -> PopoverTab {
    let normalizedTabs = Self.normalizedOrder(rawValues: tabs.map(\.rawValue))
    guard let index = normalizedTabs.firstIndex(of: self) else {
      return normalizedTabs.first ?? self
    }
    let destination = (index + offset) % normalizedTabs.count
    return normalizedTabs[destination >= 0 ? destination : destination + normalizedTabs.count]
  }
}
