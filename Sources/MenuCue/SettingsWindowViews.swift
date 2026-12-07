import AppKit
import SwiftUI

/// Sidebar grouping for the settings window: four runs of panes, each under a small
/// header, the way System Settings separates unrelated families of preferences.
/// Group order and membership come from the v1.0.0 design document.
enum SettingsPaneGroup: String, CaseIterable, Identifiable {
  case display
  case interaction
  case alerts
  case system

  var id: String { rawValue }

  var title: String {
    switch self {
    // One key holds one translation, so a group never borrows the wording of the pane
    // it contains: "Alerts" is the pane, "Notifications" is the group that holds it.
    case .display: return L10n.string("Display")
    case .interaction: return L10n.string("Interaction and Actions")
    case .alerts: return L10n.string("Notifications")
    case .system: return L10n.string("System")
    }
  }

  var panes: [SettingsPane] {
    SettingsPane.allCases.filter { $0.group == self }
  }
}

enum SettingsPane: String, CaseIterable, Identifiable {
  case menuBar
  case panel
  case calendar
  case trackpad
  case hotkeys
  case actionCenter
  case alerts
  case power
  case timeZone
  case general
  case about

  var id: String { rawValue }

  var group: SettingsPaneGroup {
    switch self {
    case .menuBar, .panel, .calendar: return .display
    case .trackpad, .hotkeys, .actionCenter: return .interaction
    case .alerts: return .alerts
    case .power, .timeZone, .general, .about: return .system
    }
  }

  /// Maps a pane identifier written before the reorganization onto its new home, so an
  /// old deep link keeps landing on the pane that now owns the setting it pointed at.
  /// Returns nil when the destination is no longer a settings pane at all.
  static func migrating(rawValue: String) -> SettingsPane? {
    switch rawValue {
    // The Dashboard is read-only and has never held a setting; it is its own window
    // now, so `AppRouter.route(forIdentifier:)` sends that link to the window instead.
    case "dashboard": return nil
    case "overview": return .panel
    // The pane that owned "date and time" still owns the clock *format*; only its time
    // zones moved out, and those identifiers resolve below.
    case "dateAndTime": return .menuBar
    case "quickActions": return .actionCenter
    case "notifications": return .alerts
    case "timezone", "timeZone", "region", "timeAndRegion", "languageRegion": return .timeZone
    // The app's own language stayed in General; only the macOS language row moved.
    case "appearance", "iCloud", "language": return .general
    default: return SettingsPane(rawValue: rawValue)
    }
  }

  var title: String {
    switch self {
    case .menuBar: return L10n.string("Menu Bar")
    case .panel: return L10n.string("Panel")
    case .calendar: return L10n.string("Calendar")
    case .trackpad: return L10n.string("Trackpad")
    // Not "Shortcuts": that key already names Apple's Shortcuts app in the action
    // catalog, and one key cannot hold two translations.
    case .hotkeys: return L10n.string("Keyboard Shortcuts")
    case .actionCenter: return L10n.string("Action Library")
    case .alerts: return L10n.string("Alert Rules")
    case .power: return L10n.string("Power")
    case .timeZone: return L10n.string("Time & Region")
    case .general: return L10n.string("General")
    case .about: return L10n.string("About")
    }
  }

  var subtitle: String {
    switch self {
    case .menuBar:
      return L10n.string("Status-bar clock, its format, and the clock carousel.")
    case .panel:
      return L10n.string("Popover tab order, sampling behavior, and animation effects.")
    case .calendar:
      return L10n.string("Event sources, month-view layout, and calendar access.")
    case .trackpad:
      return L10n.string("Build gesture rules from live touch input and run actions on this Mac.")
    case .hotkeys:
      return L10n.string("Global keyboard shortcuts that run any action on this Mac.")
    case .actionCenter:
      return L10n.string("Every action MenuCue can run, where it appears, and what references it.")
    case .alerts:
      return L10n.string("External channels, system alert rules, and message templates.")
    case .power:
      return L10n.string("Power Helper, system power settings, and wake history.")
    case .timeZone:
      return L10n.string("MenuCue's anchor time zone, the macOS system time zone, and system language and region.")
    case .general:
      return L10n.string("Startup, updates, appearance, language, and iCloud sync.")
    case .about:
      return L10n.string("Version, GitHub releases, and project links.")
    }
  }

  var systemImage: String {
    switch self {
    case .menuBar: return "menubar.rectangle"
    case .panel: return "macwindow"
    case .calendar: return "calendar"
    case .trackpad: return "hand.tap"
    case .hotkeys: return "keyboard"
    case .actionCenter: return "square.grid.2x2"
    case .alerts: return "bell.badge"
    case .power: return "bolt"
    case .timeZone: return "globe"
    case .general: return "gearshape"
    case .about: return "info.circle"
    }
  }

  var accentColor: Color {
    switch self {
    case .menuBar: return Color(red: 0.04, green: 0.52, blue: 1.0)
    case .panel: return Color(red: 0.37, green: 0.36, blue: 0.90)
    case .calendar: return Color(red: 1.0, green: 0.27, blue: 0.23)
    case .trackpad: return Color(red: 0.19, green: 0.69, blue: 0.78)
    case .hotkeys: return Color(red: 0.69, green: 0.32, blue: 0.87)
    case .actionCenter: return Color(red: 1.0, green: 0.62, blue: 0.04)
    case .alerts: return Color(red: 1.0, green: 0.22, blue: 0.37)
    case .power: return Color(red: 0.19, green: 0.82, blue: 0.35)
    case .timeZone: return Color(red: 0.20, green: 0.68, blue: 0.90)
    case .general: return Color(red: 0.56, green: 0.56, blue: 0.58)
    case .about: return Color(red: 0.42, green: 0.48, blue: 0.58)
    }
  }

  /// Keywords that make the sidebar search box feel instant across both Chinese and English terms.
  var searchKeywords: [String] {
    switch self {
    case .menuBar:
      return ["clock", "status", "icon", "format", "carousel", "shelf", "时钟", "状态栏", "图标", "格式", "轮播", "暂存架"]
    case .panel:
      return ["popover", "notch", "shelf", "tab", "sampling", "刘海", "暂存架", "弹窗", "面板", "采样", "标签"]
    case .calendar:
      return ["event", "lunar", "holiday", "workday", "month", "日历", "日程", "农历", "节日", "工作日"]
    case .trackpad:
      return ["gesture", "sidecar", "universal control", "brightness", "volume", "hud", "触控板", "手势", "随航", "通用控制", "横跨", "亮度", "音量"]
    case .hotkeys:
      return ["shortcut", "keyboard", "global", "key", "快捷键", "热键", "键盘"]
    case .actionCenter:
      return ["quick", "action", "clean", "sleep", "lock", "动作", "快捷操作", "清洁"]
    case .alerts:
      return ["notification", "agent", "claude", "codex", "webhook", "telegram", "告警", "通知", "护航", "AI", "提醒"]
    case .power:
      return ["battery", "charge", "limit", "helper", "wake", "thermal", "电源", "电池", "充电上限", "温控", "唤醒"]
    case .timeZone:
      return ["timezone", "anchor", "region", "language", "时区", "锚点", "区域", "语言"]
    case .general:
      return ["login", "update", "appearance", "theme", "icloud", "sync", "animation", "通用", "开机", "更新", "外观", "深色", "语言", "同步"]
    case .about:
      return ["version", "github", "release", "changelog", "关于", "版本", "更新日志"]
    }
  }

  func matches(query: String) -> Bool {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return true }
    if title.localizedCaseInsensitiveContains(trimmed)
      || subtitle.localizedCaseInsensitiveContains(trimmed)
      || group.title.localizedCaseInsensitiveContains(trimmed)
    {
      return true
    }
    return searchKeywords.contains { $0.localizedCaseInsensitiveContains(trimmed) }
  }
}

struct SettingsWindowView: View {
  @EnvironmentObject private var router: AppRouter
  @ObservedObject var model: AppModel
  @ObservedObject var updateService: UpdateService
  @ObservedObject var languageService: AppLanguageService
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var searchQuery = ""

  var body: some View {
    NavigationSplitView {
      VStack(spacing: 0) {
        sidebarSearchField
        List(selection: $router.settingsPane) {
          ForEach(filteredGroups, id: \.group.id) { entry in
            Section(entry.group.title) {
              ForEach(entry.panes) { pane in
                sidebarRow(for: pane)
                  .tag(pane)
              }
            }
          }
        }
        .listStyle(.sidebar)
      }
      .navigationTitle(L10n.string("Settings"))
      .navigationSplitViewColumnWidth(min: 205, ideal: 228, max: 270)
      // System Settings never offers to hide its sidebar; without this the split
      // view puts a lone toggle in an otherwise empty toolbar band.
      .menuCueHideSidebarToggle()
    } detail: {
      SettingsContentView(
        model: model,
        updateService: updateService,
        languageService: languageService,
        pane: router.settingsPane
      )
    }
    .navigationSplitViewStyle(.balanced)
    // All three of min/ideal/max are needed. `ideal` is what NSHostingController
    // reports as the window's fitting size — drop it and the controller asks for the
    // full height of the tallest pane's content (measured at 2736pt), which is how a
    // scroll view ends up laid out taller than the window with nothing to scroll.
    // `max` is what lets the split view follow the window when it is resized.
    .frame(
      minWidth: 760, idealWidth: 920, maxWidth: .infinity,
      minHeight: 560, idealHeight: 700, maxHeight: .infinity
    )
    .environment(\.menuCueMotion, motion)
    .environment(\.timeZone, model.settings.anchorTimeZone)
    .environment(\.calendar, model.settings.anchorCalendar)
  }

  private var filteredGroups: [(group: SettingsPaneGroup, panes: [SettingsPane])] {
    SettingsPaneGroup.allCases.compactMap { group in
      let matching = group.panes.filter { $0.matches(query: searchQuery) }
      return matching.isEmpty ? nil : (group, matching)
    }
  }

  private var sidebarSearchField: some View {
    HStack(spacing: 6) {
      Image(systemName: "magnifyingglass")
        .font(.system(size: 11.5, weight: .medium))
        .foregroundStyle(.tertiary)
      TextField(L10n.string("Search Settings"), text: $searchQuery)
        .textFieldStyle(.plain)
        .font(.system(size: 12))
      if !searchQuery.isEmpty {
        Button {
          searchQuery = ""
        } label: {
          Image(systemName: "xmark.circle.fill")
            .font(.system(size: 11))
            .foregroundStyle(.tertiary)
        }
        .buttonStyle(.plain)
      }
    }
    .padding(.horizontal, 8)
    .padding(.vertical, 5.5)
    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 7, style: .continuous)
        .stroke(Color.primary.opacity(0.07), lineWidth: 0.5)
    )
    .padding(.horizontal, 12)
    .padding(.top, 8)
    .padding(.bottom, 6)
  }

  private func sidebarRow(for pane: SettingsPane) -> some View {
    HStack(spacing: 9) {
      SettingsIconBadge(systemImage: pane.systemImage, tint: pane.accentColor, size: 20)
      Text(pane.title)
        .font(.system(size: 13))
        .lineLimit(1)
      Spacer(minLength: 4)
      if let dotTint = sidebarStatusDotTint(for: pane) {
        Circle()
          .fill(dotTint)
          .frame(width: 6, height: 6)
      }
    }
    .padding(.vertical, 1)
  }

  private func sidebarStatusDotTint(for pane: SettingsPane) -> Color? {
    switch pane {
    case .trackpad:
      if !model.settings.trackpadGestureSettings.isEnabled { return nil }
      return model.trackpadGestureService.inputOwnership == .universalControlRemote ? .orange : .green
    case .hotkeys:
      return model.settings.hotkeysGloballyEnabled ? .green : nil
    case .alerts:
      return (model.settings.notificationSettings.isGloballyEnabled || model.settings.agentGuardSettings.isEnabled)
        ? .green : nil
    case .power:
      return (model.settings.chargeLimitSettings.isEnabled || model.settings.powerMonitoringEnabled)
        ? .green : nil
    default:
      return nil
    }
  }

  private var motion: MotionProfile {
    MotionProfile(quality: model.settings.animationQuality, reducesMotion: reduceMotion)
  }
}

private struct SettingsContentView: View {
  @ObservedObject var model: AppModel
  @ObservedObject var updateService: UpdateService
  @ObservedObject var languageService: AppLanguageService
  let pane: SettingsPane

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: SettingsMetrics.cardSpacing * 1.4) {
        SettingsPaneHeader(
          pane.title,
          subtitle: pane.subtitle,
          systemImage: pane.systemImage,
          tint: pane.accentColor
        ) {
          headerStatusChip
        }
        selectedPaneContent
      }
      .frame(maxWidth: 740, alignment: .leading)
      .padding(24)
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .background(Color(nsColor: .windowBackgroundColor))
  }

  @ViewBuilder
  private var headerStatusChip: some View {
    switch pane {
    case .trackpad:
      let enabled = model.settings.trackpadGestureSettings.isEnabled
      SettingsChip(
        enabled ? L10n.string("Active") : L10n.string("Off"),
        systemImage: enabled ? "checkmark.circle.fill" : "pause.circle",
        tint: enabled ? .green : .secondary
      )
    case .hotkeys:
      let enabled = model.settings.hotkeysGloballyEnabled
      SettingsChip(
        enabled ? L10n.string("Enabled") : L10n.string("Off"),
        systemImage: enabled ? "checkmark.circle.fill" : "pause.circle",
        tint: enabled ? .green : .secondary
      )
    case .alerts:
      let guardOn = model.settings.agentGuardSettings.isEnabled
      let alertsOn = model.settings.notificationSettings.isGloballyEnabled
      if guardOn || alertsOn {
        SettingsChip(
          guardOn ? L10n.string("AI Guard On") : L10n.string("Sampling"),
          systemImage: guardOn ? "cpu.fill" : "bell.badge.fill",
          tint: .green
        )
      }
    case .power:
      if model.settings.chargeLimitSettings.isEnabled {
        SettingsChip(
          L10n.format("Cap %d%%", model.settings.chargeLimitSettings.limitPercent),
          systemImage: "shield.lefthalf.filled",
          tint: .teal
        )
      }
    default:
      EmptyView()
    }
  }

  @ViewBuilder
  private var selectedPaneContent: some View {
    switch pane {
    case .menuBar:
      MenuBarSettingsView(model: model)
    case .panel:
      PanelSettingsView(model: model)
    case .calendar:
      CalendarSettingsView(model: model)
    case .trackpad:
      TrackpadSettingsView(model: model)
    case .hotkeys:
      HotkeySettingsView(model: model)
    case .actionCenter:
      ActionCenterSettingsView(model: model)
    case .alerts:
      NotificationSettingsView(model: model)
    case .power:
      PowerSettingsView(model: model)
    case .timeZone:
      TimeZoneSettingsView(model: model)
    case .general:
      GeneralSettingsView(
        model: model,
        updateService: updateService,
        languageService: languageService
      )
    case .about:
      AboutSettingsView()
    }
  }
}

/// About pane: what this build is and where it came from. Launch at Login and the
/// update controls that used to live here now belong to General.
struct AboutSettingsView: View {
  var body: some View {
    VStack(alignment: .leading, spacing: SettingsMetrics.cardSpacing) {
      SettingsCard(ProductBrand.displayName) {
        SettingsRows {
          AboutBrandRow(version: L10n.format("Version %@", appVersion))
        }
      }

      SettingsCard(L10n.string("Links")) {
        SettingsRows {
          SettingsRowButton(
            L10n.string("Source and Issues"),
            buttonTitle: L10n.string("GitHub Repository"),
            kind: .link
          ) {
            SettingsLinkOpener.open(Self.repositoryURL)
          }
          SettingsRowButton(
            L10n.string("Changelog"),
            buttonTitle: L10n.string("Release Notes"),
            kind: .link
          ) {
            SettingsLinkOpener.open(Self.releaseNotesURL)
          }
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private static let repositoryURL = "https://github.com/TalexDreamSoul/menucue"
  private static let releaseNotesURL = "https://github.com/TalexDreamSoul/menucue/releases"

  private var appVersion: String {
    Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.4.4"
  }
}

/// The About pane's identity block: the installed build's own app icon beside its version.
///
/// `SettingsRow` is shaped for a label with a control opposite it, which this block is
/// not. Reusing the row's metrics and its card surface is what matters: the surface is
/// what occludes the separator layer `SettingsRows` paints behind every row, so a block
/// that skips it would punch a hairline-width hole through the card.
private struct AboutBrandRow: View {
  @Environment(\.settingsSurface) private var surface
  let version: String

  var body: some View {
    HStack(alignment: .center, spacing: SettingsMetrics.rowSpacing) {
      Image(nsImage: NSApp.applicationIconImage)
        .resizable()
        .interpolation(.high)
        .frame(width: 52, height: 52)
        .accessibilityHidden(true)

      Text(version)
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    .padding(.horizontal, SettingsMetrics.rowPaddingH)
    .padding(.vertical, SettingsMetrics.rowPaddingV)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(surface)
  }
}

enum SettingsLinkOpener {
  static func open(_ urlString: String) {
    guard let url = URL(string: urlString) else { return }
    NSWorkspace.shared.open(url)
  }
}

extension AppModel {
  /// Two-way binding onto one stored setting. Writes funnel through `updateSettings`
  /// so persistence and observers fire exactly as they do for every other write.
  func settingsBinding<Value>(
    _ keyPath: WritableKeyPath<AppSettings, Value>
  ) -> Binding<Value> {
    Binding(
      get: { self.settings[keyPath: keyPath] },
      set: { newValue in
        self.updateSettings { settings in
          settings[keyPath: keyPath] = newValue
        }
      }
    )
  }
}

struct TimeZonePicker: View {
  let title: String
  @Binding var selection: String
  var identifiers: [String] = TimeZoneCatalog.identifiers

  var body: some View {
    Picker(title, selection: $selection) {
      ForEach(identifiers, id: \.self) { identifier in
        Text(TimeZoneCatalog.displayName(for: identifier)).tag(identifier)
      }
    }
  }
}
