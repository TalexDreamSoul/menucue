import AppKit
import Combine
import EventKit
import Foundation

final class CalendarRefreshController {
    static let observedNames: [Notification.Name] = [
        .EKEventStoreChanged,
        .NSCalendarDayChanged,
        .NSSystemTimeZoneDidChange,
        .NSSystemClockDidChange,
        NSLocale.currentLocaleDidChangeNotification,
        // Coming back from System Settings is how a permission change reaches us; EventKit
        // does not announce one.
        NSApplication.didBecomeActiveNotification,
    ]

    private let notificationCenter: NotificationCenter
    private let workspaceNotificationCenter: NotificationCenter
    private let delay: TimeInterval
    private let action: () -> Void
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var workItem: DispatchWorkItem?

    init(
        notificationCenter: NotificationCenter = .default,
        workspaceNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        delay: TimeInterval = 0.2,
        action: @escaping () -> Void
    ) {
        self.notificationCenter = notificationCenter
        self.workspaceNotificationCenter = workspaceNotificationCenter
        self.delay = delay
        self.action = action
        start()
    }

    deinit {
        workItem?.cancel()
        for (center, token) in observers {
            center.removeObserver(token)
        }
    }

    private func start() {
        for name in Self.observedNames {
            let token = notificationCenter.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.schedule()
            }
            observers.append((notificationCenter, token))
        }

        let token = workspaceNotificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.schedule()
        }
        observers.append((workspaceNotificationCenter, token))
    }

    private func schedule() {
        workItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.action()
        }
        self.workItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }
}

final class AppModel: ObservableObject {
    @Published private(set) var settings: AppSettings
    @Published private(set) var authorizationState: CalendarAuthorizationState
    /// Set when a request came back without moving the state, meaning macOS declined to
    /// show its prompt and only System Settings can change the answer now.
    @Published private(set) var calendarPromptSuppressed = false
    @Published private(set) var calendars: [CalendarInfo] = []
    @Published private(set) var events: [CalendarEventInfo] = []
    @Published var errorMessage: String?
    @Published private(set) var launchAtLoginState: LaunchAtLoginState
    @Published var launchAtLoginErrorMessage: String?
    /// The last system-appearance write macOS refused, mirrored from the service so the
    /// appearance card redraws when a switch that looks on turns out not to have taken.
    @Published private(set) var systemAppearanceFailure: AppleScriptRunner.Failure?
    let quickActionService: QuickActionService
    let trackpadGestureService: TrackpadGestureService
    let hotkeyService: HotkeyService
    let preferenceSyncService: PreferenceSyncService
    /// One instance for the whole app. The popover, the Dashboard and the background
    /// backfill all read the same history; three services would mean three concurrent
    /// `pmset` runs over the same 24 MB log.
    let powerDiagnosticsService = PowerDiagnosticsService()
    /// Shared for the same reason: the popover, the Dashboard and the background
    /// sampler all contribute to and read one history.
    let processEnergyService = ProcessEnergyService()
    /// Explicit diagnostics only: scans run after a user request and are never persisted.
    let processHealthService = ProcessHealthService()
    /// Shared live network quality & Wi-Fi AWDL conflict state, fed by both the alert
    /// monitor and on-demand Dashboard/Status checks.
    let networkHealthService = NetworkHealthService()
    /// Event-driven SMC battery charge limit & thermal guard controller.
    let chargeLimitService: BatteryChargeLimitService
    /// Native in-process AI Agent & long-build guard with automatic Keep-Awake & remote push.
    let agentGuardService = AgentGuardService()
    /// Restrained, zero-idle-CPU Notch Cue & drag-to-top File Shelf controller.
    let notchCueController = NotchCueController()
    let notificationConfigurationService: NotificationConfigurationService
    let notificationRuntimeStore: NotificationRuntimeStore
    let notificationDeliveryDispatcher: NotificationDeliveryDispatcher
    let reminderScheduler: ReminderScheduler
    let alertMonitoringService: AlertMonitoringService
    let notificationRuntimeErrorMessage: String?
    private let settingsStore: SettingsStore
    private let calendarService: CalendarService
    private let appearanceService: AppearanceService
    private let launchAtLoginService: LaunchAtLoginManaging
    private var visibleCalendarMonthDate = Date()
    private var calendarRefreshController: CalendarRefreshController?
    private var calendarRefreshGeneration = 0


    init(
        settingsStore: SettingsStore,
        calendarService: CalendarService,
        appearanceService: AppearanceService,
        launchAtLoginService: LaunchAtLoginManaging = LaunchAtLoginService(),
        quickActionService: QuickActionService? = nil,
        trackpadGestureService: TrackpadGestureService? = nil,
        hotkeyService: HotkeyService? = nil,
        preferenceSyncService: PreferenceSyncService? = nil,
        notificationRuntimeStore: NotificationRuntimeStore? = nil,
        notificationRuntimeErrorMessage: String? = nil,
        notificationSecretStore: any NotificationSecretStoring = InMemoryNotificationSecretStore(),
        notificationHTTPTransport: any NotificationHTTPTransport = URLSessionNotificationHTTPTransport()
    ) {
        let loadedSettings = settingsStore.load()
        let runtimeStore = notificationRuntimeStore ?? Self.temporaryNotificationRuntimeStore()
        let configurationService = NotificationConfigurationService(
            secrets: notificationSecretStore,
            transport: notificationHTTPTransport
        )
        let deliveryDispatcher = NotificationDeliveryDispatcher(
            store: runtimeStore,
            configuration: configurationService
        )
        let reminderScheduler = ReminderScheduler(
            store: runtimeStore,
            dispatcher: deliveryDispatcher
        )
        let networkHealth = self.networkHealthService
        self.notificationRuntimeStore = runtimeStore
        self.notificationConfigurationService = configurationService
        self.notificationDeliveryDispatcher = deliveryDispatcher
        self.reminderScheduler = reminderScheduler
        self.notificationRuntimeErrorMessage = notificationRuntimeErrorMessage
        self.alertMonitoringService = AlertMonitoringService(
            store: runtimeStore,
            providers: AlertMonitoringService.liveProviders(
                onNetworkHealthSample: { [weak networkHealth] snapshot in
                    networkHealth?.publish(snapshot)
                }
            ),
            timeZone: loadedSettings.anchorTimeZone
        )
        self.settingsStore = settingsStore
        self.calendarService = calendarService
        self.appearanceService = appearanceService
        self.launchAtLoginService = launchAtLoginService
        let resolvedQuickActionService = quickActionService
            ?? QuickActionService(appearanceService: appearanceService)
        self.quickActionService = resolvedQuickActionService
        self.chargeLimitService = BatteryChargeLimitService(
            helper: resolvedQuickActionService.powerHelperManager
        )
        self.trackpadGestureService = trackpadGestureService
            ?? TrackpadGestureService(quickActionService: resolvedQuickActionService)
        self.hotkeyService = hotkeyService ?? HotkeyService()
        self.preferenceSyncService = preferenceSyncService ?? PreferenceSyncService()
        self.launchAtLoginState = launchAtLoginService.state
        self.settings = loadedSettings
        self.authorizationState = calendarService.authorizationState
        self.reminderScheduler.start(
            settings: loadedSettings.notificationSettings,
            deviceName: loadedSettings.notificationSettings.resolvedDeviceName(
                systemName: Host.current().localizedName
            ),
            timeZone: loadedSettings.anchorTimeZone
        )
        appearanceService.apply(settings: settings)
        self.trackpadGestureService.apply(settings: settings.trackpadGestureSettings)
        self.hotkeyService.configure { [weak self] binding in
            self?.runHotkeyBinding(binding)
        }
        self.hotkeyService.apply(bindings: settings.registeredHotkeyBindings)
        refreshCalendarData()

        self.preferenceSyncService.configure(
            localEnvelopeProvider: { [weak self] in
                self?.portableEnvelopes() ?? [:]
            },
            importHandler: { [weak self] envelopes, force in
                self?.importPortableEnvelopes(envelopes, force: force)
            }
        )
        self.preferenceSyncService.start(
            enabled: settings.preferenceSyncEnabled,
            onboardingCompleted: settings.preferenceSyncOnboardingCompleted,
            storedIdentityToken: settings.iCloudIdentityTokenData
        )
        calendarRefreshController = CalendarRefreshController { [weak self] in
            self?.refreshCalendarData()
        }
        configureNotificationServices(settings.notificationSettings)
        self.notchCueController.apply(settings: settings.notchCueSettings)
        self.chargeLimitService.configure(
            settings: settings.chargeLimitSettings,
            onSettingsMutation: { [weak self] mutate in
                self?.updateSettings { settings in
                    var updated = settings.chargeLimitSettings
                    mutate(&updated)
                    settings.chargeLimitSettings = updated.normalized
                }
            },
            onCue: { [weak self] title, detail, icon, isWarning in
                self?.notchCueController.present(
                    event: NotchCueEvent(
                        title: title,
                        detail: detail,
                        systemImage: icon,
                        tone: isWarning ? .warning : .teal
                    )
                )
            }
        )
        self.agentGuardService.configure(
            settings: settings.agentGuardSettings,
            onEvent: { [weak self] event in
                self?.handleAgentGuardEvent(event)
            }
        )
        // The service writes, the pane reads: mirroring the refusal is what makes a write
        // that macOS rejected show up in the row that asked for it.
        appearanceService.$systemWriteFailure.assign(to: &$systemAppearanceFailure)
    }

    func stop() {
        appearanceService.stop()
        reminderScheduler.stop()
        trackpadGestureService.stop()
        hotkeyService.stop()
        chargeLimitService.stop()
        agentGuardService.stop()
        notchCueController.stop()
    }

    deinit {
        reminderScheduler.stop()
        trackpadGestureService.stop()
        hotkeyService.stop()
        chargeLimitService.stop()
        agentGuardService.stop()
        notchCueController.stop()
    }

    func updateSettings(_ update: (inout AppSettings) -> Void) {
        let previousSettings = settings
        var nextSettings = previousSettings
        update(&nextSettings)
        guard nextSettings != previousSettings else { return }

        let changedPortableFields = PortableSettingField.allCases.filter { field in
            previousSettings.portableValue(for: field) != nextSettings.portableValue(for: field)
        }
        if !changedPortableFields.isEmpty {
            let modificationDate = Date()
            for field in changedPortableFields {
                nextSettings.portableModificationDates[field] = modificationDate
            }
        }

        applySettings(nextSettings)
        guard nextSettings.preferenceSyncEnabled else { return }
        preferenceSyncService.publishLocalChanges(
            Array(portableEnvelopes(for: changedPortableFields, settings: nextSettings).values)
        )
    }

    func updateTrackpadGestureSettings(_ settings: TrackpadGestureSettings) {
        updateSettings { $0.trackpadGestureSettings = settings.normalized }
    }

    func updateTrackpadGestureSettings(_ update: (inout TrackpadGestureSettings) -> Void) {
        updateSettings { settings in
            var trackpadSettings = settings.trackpadGestureSettings
            update(&trackpadSettings)
            settings.trackpadGestureSettings = trackpadSettings.normalized
        }
    }

    /// Saves an edited or newly recorded binding. The editor works on a draft, so this is
    /// the step that turns one into a stored shortcut — replacing its predecessor when the
    /// list still holds its identifier, and joining the end when it does not.
    func upsertHotkeyBinding(_ binding: HotkeyBinding) {
        updateSettings { settings in
            var bindings = settings.hotkeyBindings
            if let index = bindings.firstIndex(where: { $0.id == binding.id }) {
                bindings[index] = binding
            } else {
                bindings.append(binding)
            }
            settings.hotkeyBindings = AppSettings.normalizedHotkeyBindings(bindings)
        }
    }

    func removeHotkeyBinding(id: UUID) {
        updateSettings { settings in
            settings.hotkeyBindings.removeAll { $0.id == id }
        }
    }

    func setHotkeyBinding(id: UUID, isEnabled: Bool) {
        updateSettings { settings in
            guard let index = settings.hotkeyBindings.firstIndex(where: { $0.id == id }) else {
                return
            }
            settings.hotkeyBindings[index].isEnabled = isEnabled
        }
    }

    /// Re-runs the built-in defaults merge on demand, for shortcuts the user deleted or never
    /// received. Returns how many bindings came back, so the pane can say something truthful
    /// instead of silently doing nothing.
    @discardableResult
    func restoreBuiltInHotkeyDefaults() -> Int {
        let missing = HotkeyBuiltInDefaults.missing(from: settings.hotkeyBindings)
        guard !missing.isEmpty else { return 0 }
        updateSettings { settings in
            settings.hotkeyBindings = AppSettings.normalizedHotkeyBindings(
                settings.hotkeyBindings + missing
            )
        }
        return missing.count
    }

    /// A press runs through the same executor a gesture would, so a shortcut and a rule
    /// pointing at one action are indistinguishable once either has fired — down to the
    /// overlay and the haptic tap.
    private func runHotkeyBinding(_ binding: HotkeyBinding) {
        guard let route = ActionCatalog.route(forItemID: binding.actionItemID) else { return }
        trackpadGestureService.perform(
            route: route,
            feedbackHUDEnabled: settings.trackpadGestureSettings.feedbackHUDEnabled,
            hapticFeedbackEnabled: settings.trackpadGestureSettings.hapticFeedbackEnabled
        )
    }

    func setLaunchAtLoginEnabled(_ enabled: Bool) {
        do {
            try launchAtLoginService.setEnabled(enabled)
            launchAtLoginErrorMessage = nil
        } catch {
            launchAtLoginErrorMessage = L10n.format(
                "Could not update Launch at Login: %@",
                error.localizedDescription
            )
        }
        refreshLaunchAtLoginState()
    }

    func refreshLaunchAtLoginState() {
        launchAtLoginState = launchAtLoginService.state
    }

    func openLoginItemsSettings() {
        launchAtLoginService.openSystemSettings()
    }

    func addTimeZone(identifier: String) {
        updateSettings { settings in
            settings.addClock(identifier: identifier)
        }
    }

    func addSystemClock() {
        updateSettings { settings in
            settings.addSystemClock()
        }
    }

    func removeClock(id: String) {
        updateSettings { settings in
            settings.removeClock(id: id)
        }
    }

    func moveClock(id: String, by offset: Int) {
        updateSettings { settings in
            settings.moveClock(id: id, by: offset)
        }
    }

    func moveClocks(fromOffsets source: IndexSet, toOffset destination: Int) {
        updateSettings { settings in
            settings.moveClocks(fromOffsets: source, toOffset: destination)
        }
    }

    func movePopoverTabs(fromOffsets source: IndexSet, toOffset destination: Int) {
        updateSettings { settings in
            settings.movePopoverTabs(fromOffsets: source, toOffset: destination)
        }
    }

    func updateClockLabel(id: String, label: String?) {
        updateSettings { settings in
            settings.updateClockLabel(id: id, label: label)
        }
    }

    @discardableResult
    func updateMenuBarFormat(_ format: MenuBarFormatSettings) -> Bool {
        guard MenuBarClockRenderer.validation(for: format) == .valid else { return false }
        updateSettings { settings in
            settings.menuBarFormat = format
        }
        return true
    }

    func resetMenuBarFormat() {
        updateMenuBarFormat(.compatibilityDefault)
    }

    func completePreferenceSyncOnboarding(enable: Bool) {
        var nextSettings = settings
        nextSettings.preferenceSyncOnboardingCompleted = true
        nextSettings.preferenceSyncEnabled = enable
        if enable {
            nextSettings.iCloudIdentityTokenData = preferenceSyncService.currentIdentityTokenData
        }
        applySettings(nextSettings)
        preferenceSyncService.completeOnboarding(enable: enable)
    }

    func setPreferenceSyncEnabled(_ enabled: Bool) {
        var nextSettings = settings
        nextSettings.preferenceSyncOnboardingCompleted = true
        nextSettings.preferenceSyncEnabled = enabled
        if enabled {
            nextSettings.iCloudIdentityTokenData = preferenceSyncService.currentIdentityTokenData
        }
        applySettings(nextSettings)
        preferenceSyncService.setEnabled(enabled)
    }

    func chooseCloudPreferenceSettings() {
        preferenceSyncService.chooseCloudSettings()
        persistCurrentICloudIdentityToken()
    }

    func chooseLocalPreferenceSettings() {
        var nextSettings = settings
        let modificationDate = Date()
        for field in PortableSettingField.allCases {
            nextSettings.portableModificationDates[field] = modificationDate
        }
        nextSettings.iCloudIdentityTokenData = preferenceSyncService.currentIdentityTokenData
        applySettings(nextSettings)
        preferenceSyncService.chooseLocalSettings()
    }

    func retryPreferenceSync() {
        persistCurrentICloudIdentityToken()
        preferenceSyncService.retry()
    }

    /// The one way this preference changes, in either direction.
    ///
    /// Applying it here rather than only at launch is the point: persisting the
    /// preference alone meant the very session in which someone turned this on was the
    /// one session that did not backfill, and the promised "what woke my Mac overnight"
    /// only began working the *next* time the app started. Turning it off has to be
    /// just as immediate — the setting is the only thing standing between an idle Mac
    /// and a recurring `pmset -g log` plus `top`.
    ///
    /// Both samplers move together in both directions. Starting one alone leaves "what
    /// kept running" blank while "what woke my Mac" fills in; stopping one alone leaves
    /// the more expensive of the two running with the switch reading off.
    func setPowerMonitoring(enabled: Bool) {
        if settings.powerMonitoringEnabled != enabled {
            updateSettings { $0.powerMonitoringEnabled = enabled }
        }
        if enabled {
            powerDiagnosticsService.startBackgroundMonitoring()
            processEnergyService.startBackgroundSampling()
        } else {
            powerDiagnosticsService.stopBackgroundMonitoring()
            processEnergyService.stopBackgroundSampling()
        }
    }

    func updateNotificationSettings(_ update: (inout NotificationSettings) -> Void) {
        updateSettings { settings in
            update(&settings.notificationSettings)
        }
    }

    func saveNotificationSecret(_ value: String, for key: NotificationSecretKey) throws {
        try notificationConfigurationService.saveSecret(value, for: key)
        configureNotificationServices(settings.notificationSettings)
    }

    func removeNotificationSecret(_ key: NotificationSecretKey) throws {
        try notificationConfigurationService.removeSecret(key)
        configureNotificationServices(settings.notificationSettings)
    }

    func testNotificationChannel(_ kind: NotificationChannelKind) async {
        await notificationConfigurationService.testChannel(
            kind,
            settings: settings.notificationSettings,
            systemDeviceName: Host.current().localizedName
        )
    }

    func updateMetricsSampling(_ update: (inout MetricsSamplingSettings) -> Void) {
        updateSettings { settings in
            var sampling = settings.metricsSampling
            update(&sampling)
            settings.metricsSampling = sampling.normalized
        }
    }

    func addPinnedQuickAction(_ reference: QuickActionReference) {
        guard settings.pinnedQuickActions.count < 7 else { return }
        guard !settings.pinnedQuickActions.contains(reference) else { return }
        guard quickActionService.isAvailable(reference) else { return }
        updateSettings { settings in
            settings.pinnedQuickActions.append(reference)
        }
    }

    func removePinnedQuickAction(_ reference: QuickActionReference) {
        updateSettings { settings in
            settings.pinnedQuickActions.removeAll { $0 == reference }
        }
    }

    func movePinnedQuickAction(at index: Int, by offset: Int) {
        let destination = index + offset
        guard settings.pinnedQuickActions.indices.contains(index) else { return }
        guard settings.pinnedQuickActions.indices.contains(destination) else { return }
        updateSettings { settings in
            settings.pinnedQuickActions.swapAt(index, destination)
        }
    }

    func quickEventDraft(startDate: Date = Date()) -> QuickEventDraft {
        QuickEventDraft(
            startDate: startDate,
            calendarID: calendarService.defaultNewEventCalendarID,
            timeZone: settings.anchorTimeZone
        )
    }

    func createEvent(from draft: QuickEventDraft) {
        do {
            try calendarService.createEvent(from: draft, timeZone: settings.anchorTimeZone)
            errorMessage = nil
            refreshCalendarData()
        } catch {
            errorMessage = L10n.format("Could not save the event: %@", error.localizedDescription)
        }
    }


    func refreshCalendarData(visibleMonthDate: Date? = nil) {
        if let visibleMonthDate {
            self.visibleCalendarMonthDate = visibleMonthDate
        }
        authorizationState = calendarService.authorizationState
        // Once macOS has an answer on record, the suppressed-prompt hint is stale.
        if authorizationState != .notDetermined {
            calendarPromptSuppressed = false
        }

        calendarRefreshGeneration &+= 1
        let refreshGeneration = calendarRefreshGeneration
        guard authorizationState.canReadEvents else {
            calendars = []
            events = []
            return
        }

        let requestedSettings = settings
        let requestedMonth = visibleCalendarMonthDate
        calendarService.load(
            settings: requestedSettings,
            visibleMonthDate: requestedMonth
        ) { [weak self] calendars, events in
            guard let self,
                  self.calendarRefreshGeneration == refreshGeneration,
                  self.authorizationState.canReadEvents
            else {
                return
            }
            self.calendars = calendars
            self.events = events
        }
    }

    func setVisibleCalendarMonth(_ date: Date) {
        let timeZone = settings.anchorTimeZone
        let previous = CivilDateKey(date: visibleCalendarMonthDate, timeZone: timeZone)
        let next = CivilDateKey(date: date, timeZone: timeZone)
        guard previous.year != next.year || previous.month != next.month else { return }
        visibleCalendarMonthDate = date
        refreshEventsIfPossible()
    }

    func requestCalendarAccess() {
        calendarService.requestAccess { [weak self] state, error in
            DispatchQueue.main.async {
                guard let self else { return }
                self.authorizationState = state
                // A request that returns still-undecided means the prompt never reached the
                // user. Remember it, or the button we show them is one that does nothing.
                self.calendarPromptSuppressed = state == .notDetermined
                self.errorMessage = error.map {
                    L10n.format("Could not update Calendar access: %@", $0.localizedDescription)
                }
                self.refreshCalendarData()
            }
        }
    }

    var calendarPermissionGuidance: CalendarPermissionGuidance? {
        CalendarPermissionAdvisor.guidance(
            for: authorizationState,
            promptSuppressed: calendarPromptSuppressed
        )
    }

    func performCalendarPermissionAction(_ action: CalendarPermissionAction) {
        switch action {
        case .request:
            requestCalendarAccess()
        case .openSettings:
            NSWorkspace.shared.open(CalendarPermissionLinks.systemCalendarSettings)
        }
    }

    func refreshTimeDrivenState() {
        appearanceService.apply(settings: settings)
    }

    /// Re-applies the schedule now, which is what the appearance card's failure banner
    /// offers once the Automation grant has been added in System Settings.
    func retrySystemAppearance() {
        appearanceService.retrySystemAppearance(settings: settings)
    }

    private func applySettings(_ nextSettings: AppSettings) {
        let previousTrackpadSettings = settings.trackpadGestureSettings
        let previousHotkeyBindings = settings.registeredHotkeyBindings
        let previousChargeLimit = settings.chargeLimitSettings
        let previousAgentGuard = settings.agentGuardSettings
        let previousNotchCue = settings.notchCueSettings
        let timeZoneChanged = settings.anchorTimeZoneID != nextSettings.anchorTimeZoneID
        settings = nextSettings
        settingsStore.save(nextSettings)
        if timeZoneChanged {
            appearanceService.invalidateSchedule()
        }
        appearanceService.apply(settings: nextSettings)
        if previousTrackpadSettings != nextSettings.trackpadGestureSettings {
            trackpadGestureService.apply(settings: nextSettings.trackpadGestureSettings)
        }
        if previousHotkeyBindings != nextSettings.registeredHotkeyBindings {
            hotkeyService.apply(bindings: nextSettings.registeredHotkeyBindings)
        }
        if previousChargeLimit != nextSettings.chargeLimitSettings {
            chargeLimitService.apply(settings: nextSettings.chargeLimitSettings)
        }
        if previousAgentGuard != nextSettings.agentGuardSettings {
            agentGuardService.apply(settings: nextSettings.agentGuardSettings)
        }
        if previousNotchCue != nextSettings.notchCueSettings {
            notchCueController.apply(settings: nextSettings.notchCueSettings)
        }
        configureNotificationServices(nextSettings.notificationSettings)
        refreshCalendarData()
    }

    private func handleAgentGuardEvent(_ event: AgentGuardEvent) {
        let title: String
        let icon: String
        let tone: NotchCueTone
        switch event.state {
        case .waitingInput:
            title = L10n.format("%@ Needs Input", event.agentName)
            icon = "hand.raised.fill"
            tone = .warning
        case .failed:
            title = L10n.format("%@ Failed", event.agentName)
            icon = "exclamationmark.triangle.fill"
            tone = .critical
        case .completed, .running, .idle:
            title = L10n.format("%@ Finished", event.agentName)
            icon = "checkmark.seal.fill"
            tone = .success
        }

        var detailParts: [String] = []
        if let task = event.taskSummary, !task.isEmpty {
            detailParts.append(task)
        }
        if let duration = event.durationSeconds, duration >= 1 {
            detailParts.append(L10n.format("Ran for %@", AgentGuardService.formatDuration(duration)))
        }
        let detail = detailParts.isEmpty
            ? L10n.string("Auto Keep-Awake released safely.")
            : detailParts.joined(separator: " · ")

        notchCueController.present(
            event: NotchCueEvent(
                id: event.id,
                title: title,
                detail: detail,
                systemImage: icon,
                tone: tone
            )
        )

        let notificationSettings = settings.notificationSettings
        guard notificationSettings.isGloballyEnabled else { return }
        let enabledChannels = Set(
            NotificationChannelKind.allCases.filter { notificationSettings.channel($0).isEnabled }
        )
        let channels: Set<NotificationChannelKind> = enabledChannels.isEmpty ? [.system] : enabledChannels
        let deviceName = notificationSettings.resolvedDeviceName(
            systemName: Host.current().localizedName
        )
        let message = NotificationMessage(
            eventID: event.id,
            deviceName: deviceName,
            ruleID: "agent.guard.\(event.state.rawValue)",
            state: event.state == .failed ? .alert : .recovery,
            occurredAt: event.occurredAt,
            title: "[\(deviceName)] \(title)",
            body: detail,
            metric: nil
        )
        let store = notificationRuntimeStore
        let dispatcher = notificationDeliveryDispatcher
        Task {
            try? await store.enqueue(message: message, channels: channels)
            await dispatcher.kick()
        }
    }

    private func configureNotificationServices(_ notificationSettings: NotificationSettings) {
        let monitor = alertMonitoringService
        let dispatcher = notificationDeliveryDispatcher
        reminderScheduler.update(
            settings: notificationSettings,
            deviceName: notificationSettings.resolvedDeviceName(
                systemName: Host.current().localizedName
            ),
            timeZone: settings.anchorTimeZone
        )
        Task { @MainActor [weak self, weak monitor, weak dispatcher] in
            guard let self, let monitor, let dispatcher else { return }
            await dispatcher.update(settings: notificationSettings)
            await monitor.setTimeZone(self.settings.anchorTimeZone)
            await monitor.setGloballyEnabled(notificationSettings.isGloballyEnabled)
            await monitor.setDeviceName(
                notificationSettings.resolvedDeviceName(systemName: Host.current().localizedName)
            )
            await monitor.setDeliveryHandler { [weak dispatcher] in
                await dispatcher?.kick()
            }
            try? await monitor.updateRules(notificationSettings.rules)
            await monitor.start()
            self.configureDarkWakeBridge(
                enabled: notificationSettings.isGloballyEnabled
                    && notificationSettings.rules.contains {
                        $0.isEnabled && $0.metricID == "event.darkWake"
                    },
                monitor: monitor
            )
        }
    }

    private func configureDarkWakeBridge(
        enabled: Bool,
        monitor: AlertMonitoringService
    ) {
        if enabled {
            powerDiagnosticsService.setDarkWakeMonitoring(
                historyHandler: { [weak monitor] events in
                    Task { [weak monitor] in await monitor?.processDarkWakeEvents(events) }
                },
                onSleep: { [weak monitor] in
                    Task { [weak monitor] in await monitor?.handleSystemSleep() }
                },
                onWake: { [weak monitor] in
                    Task { [weak monitor] in await monitor?.handleSystemWake() }
                }
            )
        } else {
            powerDiagnosticsService.setDarkWakeMonitoring(historyHandler: nil)
        }
    }

    private static func temporaryNotificationRuntimeStore() -> NotificationRuntimeStore {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("MenuCue-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("notification-runtime-v1.json")
        return try! NotificationRuntimeStore(fileURL: url)
    }

    private func portableEnvelopes(
        for fields: [PortableSettingField] = PortableSettingField.allCases,
        settings: AppSettings? = nil
    ) -> [PortableSettingField: PortableSettingEnvelope] {
        let source = settings ?? self.settings
        return Dictionary(uniqueKeysWithValues: fields.map { field in
            let envelope = PortableSettingEnvelope(
                field: field,
                modifiedAt: source.portableModificationDates[field] ?? .distantPast,
                originDeviceID: source.syncDeviceID,
                value: source.portableValue(for: field)
            )
            return (field, envelope)
        })
    }

    private func importPortableEnvelopes(
        _ envelopes: [PortableSettingEnvelope],
        force: Bool
    ) {
        var nextSettings = settings
        var didApplyValue = false

        for envelope in envelopes where envelope.isCompatible {
            if !force,
               let localDate = nextSettings.portableModificationDates[envelope.field],
               envelope.modifiedAt <= localDate
            {
                continue
            }
            guard nextSettings.applyPortableValue(envelope.value, for: envelope.field) else {
                continue
            }
            nextSettings.portableModificationDates[envelope.field] = envelope.modifiedAt
            didApplyValue = true
        }

        guard didApplyValue else { return }
        applySettings(nextSettings)
    }

    private func persistCurrentICloudIdentityToken() {
        guard settings.iCloudIdentityTokenData != preferenceSyncService.currentIdentityTokenData else {
            return
        }
        var nextSettings = settings
        nextSettings.iCloudIdentityTokenData = preferenceSyncService.currentIdentityTokenData
        applySettings(nextSettings)
    }

    private func refreshEventsIfPossible() {
        calendarRefreshGeneration &+= 1
        let refreshGeneration = calendarRefreshGeneration
        guard authorizationState.canReadEvents else {
            events = []
            return
        }

        let requestedSettings = settings
        let requestedMonth = visibleCalendarMonthDate
        calendarService.loadEvents(
            settings: requestedSettings,
            visibleMonthDate: requestedMonth
        ) { [weak self] events in
            guard let self,
                  self.calendarRefreshGeneration == refreshGeneration,
                  self.authorizationState.canReadEvents
            else {
                return
            }
            self.events = events
        }
    }
}
