import Foundation

final class SettingsStore {
    private enum Key {
        static let menuBarFormat = "menuBarFormat.v1"
        static let clockEntries = "clockEntries.v1"
        static let statusBarSwitchIntervalSeconds = "statusBarSwitchIntervalSeconds"
        static let appearanceMode = "appearanceMode"
        static let appearanceTimeZoneID = "appearanceTimeZoneID"
        static let appliesSystemAppearance = "appliesSystemAppearance"
        static let overviewTimeZoneID = "overviewTimeZoneID"
        static let calendarWeekStartDay = "calendarWeekStartDay"
        static let showsLunarCalendar = "showsLunarCalendar.v1"
        static let allDayEventDatePolicy = "allDayEventDatePolicy.v1"
        static let calendarShowsDateDistance = "calendarShowsDateDistance.v1"
        static let calendarShowsMonthStats = "calendarShowsMonthStats.v1"
        static let calendarWorkdayScheme = "calendarWorkdayScheme.v1"
        static let calendarSelectionMode = "calendarSelectionMode"
        static let selectedCalendarIDs = "selectedCalendarIDs"
        static let pinnedQuickActions = "pinnedQuickActions"
        static let popoverTabOrder = "popoverTabOrder.v1"
        static let overviewWidgets = "overviewWidgets.v1"
        static let metricsSampling = "metricsSampling.v1"
        static let animationQuality = "animationQuality.v1"
        static let trackpadGestureSettings = "trackpadGestureSettings.v1"
        static let hotkeysGloballyEnabled = "hotkeysGloballyEnabled.v1"
        static let hotkeyBindings = "hotkeyBindings.v1"
        static let hotkeyBuiltInDefaultsVersion = "hotkeyBuiltInDefaultsVersion.v1"
        static let powerMonitoringEnabled = "powerMonitoringEnabled.v1"
        static let notificationSettings = "notificationSettings.v1"
        static let chargeLimitSettings = "chargeLimitSettings.v1"
        static let agentGuardSettings = "agentGuardSettings.v1"
        static let notchCueSettings = "notchCueSettings.v1"
        static let showsStatusMenuBarItem = "showsStatusMenuBarItem.v1"
        static let showsFileShelfMenuBarItem = "showsFileShelfMenuBarItem.v1"
        static let alertBuiltInDefaultsVersion = "alertBuiltInDefaultsVersion.v1"
        static let preferenceSyncEnabled = "preferenceSyncEnabled"
        static let preferenceSyncOnboardingCompleted = "preferenceSyncOnboardingCompleted"
        static let portableModificationDates = "portableModificationDates.v1"
        static let iCloudIdentityTokenData = "iCloudIdentityTokenData"
        static let syncDeviceID = "syncDeviceID"
        static let popoverHeight = "popoverHeight.v1"

        static let legacyDisplayTimeZoneMode = "displayTimeZoneMode"
        static let legacyCustomDisplayTimeZoneID = "customDisplayTimeZoneID"
        static let legacyShowsSystemTimeZone = "showsSystemTimeZone"
        static let legacySelectedTimeZoneIDs = "selectedTimeZoneIDs"
    }

    private let defaults: UserDefaults
    private let regionCodeProvider: () -> String?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(
        defaults: UserDefaults = .standard,
        regionCodeProvider: @escaping () -> String? = {
            Locale.autoupdatingCurrent.region?.identifier
        }
    ) {
        self.defaults = defaults
        self.regionCodeProvider = regionCodeProvider
    }

    func load() -> AppSettings {
        let systemTimeZoneID = TimeZone.autoupdatingCurrent.identifier
        let legacyMode = TimeZoneMode(
            rawValue: defaults.string(forKey: Key.legacyDisplayTimeZoneMode) ?? ""
        ) ?? .system
        let legacyCustomTimeZoneID =
            defaults.string(forKey: Key.legacyCustomDisplayTimeZoneID) ?? systemTimeZoneID
        let legacySelectedTimeZoneIDs =
            defaults.stringArray(forKey: Key.legacySelectedTimeZoneIDs)
            ?? defaultSelectedTimeZoneIDs(
                legacyMode: legacyMode,
                legacyCustomTimeZoneID: legacyCustomTimeZoneID,
                systemTimeZoneID: systemTimeZoneID
            )

        return AppSettings(
            menuBarFormat: loadMenuBarFormat(),
            clockEntries: loadClockEntries(
                legacySelectedTimeZoneIDs: legacySelectedTimeZoneIDs,
                systemTimeZoneID: systemTimeZoneID
            ),
            statusBarSwitchIntervalSeconds: loadStatusBarSwitchIntervalSeconds(defaultValue: 5),
            appearanceMode: AppearanceMode(
                rawValue: defaults.string(forKey: Key.appearanceMode) ?? ""
            ) ?? .system,
            appliesSystemAppearance: defaults.bool(forKey: Key.appliesSystemAppearance),
            anchorTimeZoneID: defaults.string(forKey: Key.overviewTimeZoneID) ?? systemTimeZoneID,
            calendarWeekStartDay: loadCalendarWeekStartDay(defaultValue: .monday),
            showsLunarCalendar: loadShowsLunarCalendar(),
            allDayEventDatePolicy: loadAllDayEventDatePolicy(),
            calendarShowsDateDistance: loadBool(
                forKey: Key.calendarShowsDateDistance, defaultValue: true
            ),
            calendarShowsMonthStats: loadBool(
                forKey: Key.calendarShowsMonthStats, defaultValue: true
            ),
            calendarWorkdayScheme: loadWorkdayScheme(),
            calendarSelectionMode: CalendarSelectionMode(
                rawValue: defaults.string(forKey: Key.calendarSelectionMode) ?? ""
            ) ?? .all,
            selectedCalendarIDs: Set(defaults.stringArray(forKey: Key.selectedCalendarIDs) ?? []),
            pinnedQuickActions: loadPinnedQuickActions(),
            popoverTabOrder: loadPopoverTabOrder(),
            overviewWidgets: loadOverviewWidgets(),
            metricsSampling: loadMetricsSampling(),
            animationQuality: loadAnimationQuality(),
            trackpadGestureSettings: loadTrackpadGestureSettings(),
            hotkeysGloballyEnabled: loadHotkeysGloballyEnabled(),
            hotkeyBindings: loadHotkeyBindings(),
            powerMonitoringEnabled: defaults.bool(forKey: Key.powerMonitoringEnabled),
            notificationSettings: loadNotificationSettings(),
            chargeLimitSettings: loadChargeLimitSettings(),
            agentGuardSettings: loadAgentGuardSettings(),
            notchCueSettings: loadNotchCueSettings(),
            showsStatusMenuBarItem: loadBool(
                forKey: Key.showsStatusMenuBarItem, defaultValue: true
            ),
            showsFileShelfMenuBarItem: loadBool(
                forKey: Key.showsFileShelfMenuBarItem, defaultValue: false
            ),
            preferenceSyncEnabled: defaults.bool(forKey: Key.preferenceSyncEnabled),
            preferenceSyncOnboardingCompleted: defaults.bool(
                forKey: Key.preferenceSyncOnboardingCompleted
            ),
            portableModificationDates: loadPortableModificationDates(),
            iCloudIdentityTokenData: defaults.data(forKey: Key.iCloudIdentityTokenData),
            syncDeviceID: loadSyncDeviceID(),
            popoverHeight: defaults.double(forKey: Key.popoverHeight) > 300 ? CGFloat(defaults.double(forKey: Key.popoverHeight)) : 680
        )
    }

    func save(_ settings: AppSettings) {
        if let data = try? encoder.encode(settings.menuBarFormat) {
            defaults.set(data, forKey: Key.menuBarFormat)
        }
        if let data = try? encoder.encode(settings.clockEntries) {
            defaults.set(data, forKey: Key.clockEntries)
        }
        defaults.set(settings.statusBarSwitchIntervalSeconds, forKey: Key.statusBarSwitchIntervalSeconds)
        defaults.set(settings.appearanceMode.rawValue, forKey: Key.appearanceMode)
        defaults.set(settings.appliesSystemAppearance, forKey: Key.appliesSystemAppearance)
        defaults.set(settings.anchorTimeZoneID, forKey: Key.overviewTimeZoneID)
        defaults.removeObject(forKey: Key.appearanceTimeZoneID)
        defaults.set(settings.calendarWeekStartDay.rawValue, forKey: Key.calendarWeekStartDay)
        defaults.set(settings.showsLunarCalendar, forKey: Key.showsLunarCalendar)
        defaults.set(settings.allDayEventDatePolicy.rawValue, forKey: Key.allDayEventDatePolicy)
        defaults.set(settings.calendarShowsDateDistance, forKey: Key.calendarShowsDateDistance)
        defaults.set(settings.calendarShowsMonthStats, forKey: Key.calendarShowsMonthStats)
        defaults.set(settings.calendarWorkdayScheme.rawValue, forKey: Key.calendarWorkdayScheme)
        defaults.set(settings.calendarSelectionMode.rawValue, forKey: Key.calendarSelectionMode)
        defaults.set(Array(settings.selectedCalendarIDs).sorted(), forKey: Key.selectedCalendarIDs)
        defaults.set(settings.pinnedQuickActions.map(\.storageValue), forKey: Key.pinnedQuickActions)
        defaults.set(Double(settings.popoverHeight), forKey: Key.popoverHeight)
        defaults.set(settings.popoverTabOrder.map(\.rawValue), forKey: Key.popoverTabOrder)
        if let data = try? encoder.encode(settings.overviewWidgets) {
            defaults.set(data, forKey: Key.overviewWidgets)
        }
        defaults.set(settings.powerMonitoringEnabled, forKey: Key.powerMonitoringEnabled)
        if let data = try? encoder.encode(settings.notificationSettings) {
            defaults.set(data, forKey: Key.notificationSettings)
        }
        if let data = try? encoder.encode(settings.chargeLimitSettings.normalized) {
            defaults.set(data, forKey: Key.chargeLimitSettings)
        }
        if let data = try? encoder.encode(settings.agentGuardSettings.normalized) {
            defaults.set(data, forKey: Key.agentGuardSettings)
        }
        if let data = try? encoder.encode(settings.notchCueSettings.normalized) {
            defaults.set(data, forKey: Key.notchCueSettings)
        }
        defaults.set(settings.showsStatusMenuBarItem, forKey: Key.showsStatusMenuBarItem)
        defaults.set(settings.showsFileShelfMenuBarItem, forKey: Key.showsFileShelfMenuBarItem)
        if let data = try? encoder.encode(settings.metricsSampling) {
            defaults.set(data, forKey: Key.metricsSampling)
        }
        defaults.set(settings.animationQuality.rawValue, forKey: Key.animationQuality)
        if let data = try? encoder.encode(settings.trackpadGestureSettings.normalized) {
            defaults.set(data, forKey: Key.trackpadGestureSettings)
        }
        defaults.set(settings.hotkeysGloballyEnabled, forKey: Key.hotkeysGloballyEnabled)
        if let data = try? encoder.encode(
            AppSettings.normalizedHotkeyBindings(settings.hotkeyBindings)
        ) {
            defaults.set(data, forKey: Key.hotkeyBindings)
        }
        defaults.set(settings.preferenceSyncEnabled, forKey: Key.preferenceSyncEnabled)
        defaults.set(
            settings.preferenceSyncOnboardingCompleted,
            forKey: Key.preferenceSyncOnboardingCompleted
        )
        defaults.set(
            Dictionary(uniqueKeysWithValues: settings.portableModificationDates.map {
                ($0.key.rawValue, $0.value.timeIntervalSinceReferenceDate)
            }),
            forKey: Key.portableModificationDates
        )
        defaults.set(settings.iCloudIdentityTokenData, forKey: Key.iCloudIdentityTokenData)
        defaults.set(settings.syncDeviceID, forKey: Key.syncDeviceID)
    }

    private func loadNotificationSettings() -> NotificationSettings {
        guard let data = defaults.data(forKey: Key.notificationSettings),
              var settings = try? decoder.decode(NotificationSettings.self, from: data)
        else {
            defaults.set(
                DefaultAlertRules.currentBuiltInDefaultsVersion,
                forKey: Key.alertBuiltInDefaultsVersion
            )
            return .default
        }
        if settings.rules.isEmpty {
            settings.rules = DefaultAlertRules.systemNotifications()
            defaults.set(
                DefaultAlertRules.currentBuiltInDefaultsVersion,
                forKey: Key.alertBuiltInDefaultsVersion
            )
            return settings
        }
        if defaults.integer(forKey: Key.alertBuiltInDefaultsVersion)
            < DefaultAlertRules.currentBuiltInDefaultsVersion
        {
            if DefaultAlertRules.containsLegacyBuiltInRule(settings.rules) {
                let enabledChannels = Set(
                    NotificationChannelKind.allCases.filter { settings.channel($0).isEnabled }
                )
                let targetChannels: Set<NotificationChannelKind> =
                    enabledChannels.isEmpty ? [.system] : enabledChannels
                let merged = DefaultAlertRules.mergingNetworkHealthDefaults(
                    into: settings.rules,
                    channels: targetChannels
                )
                if merged != settings.rules {
                    settings.rules = merged
                    if let encoded = try? encoder.encode(settings) {
                        defaults.set(encoded, forKey: Key.notificationSettings)
                    }
                }
            }
            defaults.set(
                DefaultAlertRules.currentBuiltInDefaultsVersion,
                forKey: Key.alertBuiltInDefaultsVersion
            )
        }
        return settings
    }

    private func loadChargeLimitSettings() -> ChargeLimitSettings {
        guard let data = defaults.data(forKey: Key.chargeLimitSettings),
              let settings = try? decoder.decode(ChargeLimitSettings.self, from: data)
        else {
            return .default
        }
        return settings.normalized
    }

    private func loadAgentGuardSettings() -> AgentGuardSettings {
        guard let data = defaults.data(forKey: Key.agentGuardSettings),
              let settings = try? decoder.decode(AgentGuardSettings.self, from: data)
        else {
            return .default
        }
        return settings.normalized
    }

    private func loadNotchCueSettings() -> NotchCueSettings {
        guard let data = defaults.data(forKey: Key.notchCueSettings),
              let settings = try? decoder.decode(NotchCueSettings.self, from: data)
        else {
            return .default
        }
        return settings.normalized
    }

    private func loadMetricsSampling() -> MetricsSamplingSettings {
        guard let data = defaults.data(forKey: Key.metricsSampling),
              let settings = try? decoder.decode(MetricsSamplingSettings.self, from: data)
        else {
            return .default
        }
        return settings.normalized
    }

    private func loadAnimationQuality() -> AnimationQuality {
        guard let rawValue = defaults.string(forKey: Key.animationQuality) else {
            return .elegant
        }
        return AnimationQuality(rawValue: rawValue) ?? .elegant
    }
    private func loadTrackpadGestureSettings() -> TrackpadGestureSettings {
        guard let data = defaults.data(forKey: Key.trackpadGestureSettings),
              let settings = try? decoder.decode(TrackpadGestureSettings.self, from: data)
        else {
            return .default
        }
        return settings.normalized
    }

    /// Absent means enabled: the switch arrived after shortcuts already worked, and a stored
    /// list must not turn itself off just because nobody ever touched the new toggle.
    private func loadHotkeysGloballyEnabled() -> Bool {
        guard let stored = defaults.object(forKey: Key.hotkeysGloballyEnabled) as? Bool else {
            return true
        }
        return stored
    }

    private func loadHotkeyBindings() -> [HotkeyBinding] {
        let stored: [HotkeyBinding]
        if let data = defaults.data(forKey: Key.hotkeyBindings),
           let decoded = try? decoder.decode([HotkeyBinding].self, from: data) {
            stored = AppSettings.normalizedHotkeyBindings(decoded)
        } else {
            stored = []
        }
        guard defaults.integer(forKey: Key.hotkeyBuiltInDefaultsVersion) < HotkeyBuiltInDefaults.currentVersion else {
            return stored
        }
        let merged = HotkeyBuiltInDefaults.merged(with: stored)
        if let data = try? encoder.encode(merged) {
            defaults.set(data, forKey: Key.hotkeyBindings)
        }
        defaults.set(HotkeyBuiltInDefaults.currentVersion, forKey: Key.hotkeyBuiltInDefaultsVersion)
        return merged
    }


    private func loadMenuBarFormat() -> MenuBarFormatSettings {
        guard let data = defaults.data(forKey: Key.menuBarFormat),
              let format = try? decoder.decode(MenuBarFormatSettings.self, from: data),
              MenuBarClockRenderer.validation(for: format) == .valid
        else {
            return .compatibilityDefault
        }
        return format
    }

    private func loadClockEntries(
        legacySelectedTimeZoneIDs: [String],
        systemTimeZoneID: String
    ) -> [ClockEntry] {
        if defaults.object(forKey: Key.clockEntries) != nil {
            guard let data = defaults.data(forKey: Key.clockEntries),
                  let entries = try? decoder.decode([ClockEntry].self, from: data)
            else {
                return [.system()]
            }
            return entries
        }

        var entries: [ClockEntry] = []
        let includesSystem = loadLegacyShowsSystemTimeZone(defaultValue: true)
        if includesSystem {
            entries.append(.system())
        }

        var seen = Set(entries.map(\.id))
        for identifier in legacySelectedTimeZoneIDs {
            guard !(includesSystem && identifier == systemTimeZoneID) else { continue }
            guard seen.insert(identifier).inserted else { continue }
            guard let entry = ClockEntry.custom(identifier: identifier) else { continue }
            entries.append(entry)
        }
        return entries.isEmpty ? [.system()] : entries
    }

    private func loadLegacyShowsSystemTimeZone(defaultValue: Bool) -> Bool {
        guard defaults.object(forKey: Key.legacyShowsSystemTimeZone) != nil else {
            return defaultValue
        }
        return defaults.bool(forKey: Key.legacyShowsSystemTimeZone)
    }

    private func loadStatusBarSwitchIntervalSeconds(defaultValue: TimeInterval) -> TimeInterval {
        guard defaults.object(forKey: Key.statusBarSwitchIntervalSeconds) != nil else {
            return defaultValue
        }
        return min(30, max(2, defaults.double(forKey: Key.statusBarSwitchIntervalSeconds)))
    }

    private func loadShowsLunarCalendar() -> Bool {
        if defaults.object(forKey: Key.showsLunarCalendar) != nil {
            return defaults.bool(forKey: Key.showsLunarCalendar)
        }
        let enabledRegions: Set<String> = ["CN", "HK", "MO", "TW", "SG"]
        let defaultValue = regionCodeProvider().map { enabledRegions.contains($0.uppercased()) } ?? false
        defaults.set(defaultValue, forKey: Key.showsLunarCalendar)
        return defaultValue
    }

    private func loadAllDayEventDatePolicy() -> AllDayEventDatePolicy {
        guard let rawValue = defaults.string(forKey: Key.allDayEventDatePolicy),
              let policy = AllDayEventDatePolicy(rawValue: rawValue)
        else {
            return .preserveSource
        }
        return policy
    }

    private func loadWorkdayScheme() -> WorkdayScheme {
        guard let rawValue = defaults.string(forKey: Key.calendarWorkdayScheme),
              let scheme = WorkdayScheme(rawValue: rawValue)
        else {
            return .chineseStatutory
        }
        return scheme
    }

    /// `bool(forKey:)` cannot tell "off" from "never set", which matters for the
    /// preferences that default to on.
    private func loadBool(forKey key: String, defaultValue: Bool) -> Bool {
        guard defaults.object(forKey: key) != nil else { return defaultValue }
        return defaults.bool(forKey: key)
    }

    private func loadCalendarWeekStartDay(defaultValue: WeekStartDay) -> WeekStartDay {
        guard defaults.object(forKey: Key.calendarWeekStartDay) != nil else {
            return defaultValue
        }
        return WeekStartDay(rawValue: defaults.integer(forKey: Key.calendarWeekStartDay))
            ?? defaultValue
    }

    private func loadPopoverTabOrder() -> [PopoverTab] {
        guard defaults.object(forKey: Key.popoverTabOrder) != nil else {
            return PopoverTab.allCases
        }
        return PopoverTab.normalizedOrder(
            rawValues: defaults.stringArray(forKey: Key.popoverTabOrder) ?? []
        )
    }
    private func loadOverviewWidgets() -> [OverviewWidgetConfig] {
        guard let data = defaults.data(forKey: Key.overviewWidgets),
              let configs = try? decoder.decode([OverviewWidgetConfig].self, from: data)
        else {
            return OverviewWidgetConfig.default
        }
        return OverviewWidgetConfig.normalized(from: configs)
    }

    private func loadPinnedQuickActions() -> [QuickActionReference] {
        guard defaults.object(forKey: Key.pinnedQuickActions) != nil else {
            return BuiltInQuickActionID.defaultPinned
        }

        var seen = Set<QuickActionReference>()
        var references: [QuickActionReference] = []
        for storageValue in defaults.stringArray(forKey: Key.pinnedQuickActions) ?? [] {
            guard let reference = QuickActionReference(storageValue: storageValue) else { continue }
            guard seen.insert(reference).inserted else { continue }
            references.append(reference)
            if references.count == 7 { break }
        }
        return references
    }

    private func loadPortableModificationDates() -> [PortableSettingField: Date] {
        guard let stored = defaults.dictionary(
            forKey: Key.portableModificationDates
        ) as? [String: TimeInterval] else {
            return [:]
        }

        var result: [PortableSettingField: Date] = [:]
        for (rawField, timestamp) in stored {
            guard let field = PortableSettingField(rawValue: rawField),
                  timestamp.isFinite
            else {
                continue
            }
            result[field] = Date(timeIntervalSinceReferenceDate: timestamp)
        }
        return result
    }

    private func loadSyncDeviceID() -> String {
        if let existing = defaults.string(forKey: Key.syncDeviceID), !existing.isEmpty {
            return existing
        }
        let identifier = UUID().uuidString
        defaults.set(identifier, forKey: Key.syncDeviceID)
        return identifier
    }

    private func defaultSelectedTimeZoneIDs(
        legacyMode: TimeZoneMode,
        legacyCustomTimeZoneID: String,
        systemTimeZoneID: String
    ) -> [String] {
        guard legacyMode == .custom, legacyCustomTimeZoneID != systemTimeZoneID else {
            return []
        }
        return TimeZone(identifier: legacyCustomTimeZoneID) == nil
            ? [] : [legacyCustomTimeZoneID]
    }
}
