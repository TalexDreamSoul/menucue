import Combine
import SwiftUI

/// Live system monitor tab. Sampling is tied to this view's lifetime so a closed
/// popover costs nothing.
struct StatusTabView: View {
  @Environment(\.menuCueMotion) private var motion
  @EnvironmentObject private var router: AppRouter
  @ObservedObject var model: AppModel
  @ObservedObject var metrics: SystemMetricsService
  @ObservedObject var diagnostics: PowerDiagnosticsService
  @ObservedObject var processEnergy: ProcessEnergyService
  @ObservedObject var processHealth: ProcessHealthService
  @ObservedObject private var quickActions: QuickActionService
  @ObservedObject private var powerHelper: PowerHelperManager
  @ObservedObject private var chargeLimit: BatteryChargeLimitService
  @ObservedObject private var agentGuard: AgentGuardService
  @ObservedObject private var popoverPresentation = PopoverPresentationState.shared
  /// Owned here rather than by the popover: hover detail is only meaningful while
  /// this tab is on screen, and tearing it down on exit stops every extra probe.
  @StateObject private var detail = SystemDetailService()
  @StateObject private var samplingController = VisibilityGate()
  /// Measured, because the panel can only be kept inside the popover if its height
  /// is known — a naive above/below flip pushed tall panels off the top edge.
  @State private var detailPanelHeight: CGFloat = 0
  @State private var showsPowerDetails = false
  @State private var isEnergySamplingActive = false
  @State private var didCopyAgentHook = false

  init(
    model: AppModel,
    metrics: SystemMetricsService,
    diagnostics: PowerDiagnosticsService? = nil,
    processEnergy: ProcessEnergyService? = nil,
    processHealth: ProcessHealthService? = nil
  ) {
    self.model = model
    self.metrics = metrics
    self.diagnostics = diagnostics ?? model.powerDiagnosticsService
    self.processEnergy = processEnergy ?? model.processEnergyService
    self.processHealth = processHealth ?? model.processHealthService
    self.quickActions = model.quickActionService
    self.powerHelper = model.quickActionService.powerHelperManager
    self.chargeLimit = model.chargeLimitService
    self.agentGuard = model.agentGuardService
  }

  var body: some View {
    PopoverHapticScrollView {
      VStack(spacing: PopoverMetrics.cardSpacing) {
        quickControlStrip

        SystemMetricsCards(
          metrics: metrics,
          detail: detail,
          networkHealth: model.networkHealthService
        )

        powerFlowSection

        agentGuardCard
      }
    }
    .overlayPreferenceValue(MetricDetailAnchorKey.self) { anchors in
      GeometryReader { proxy in
        if let target = detail.target, let anchor = anchors[target] {
          detailPanel(for: target, cardFrame: proxy[anchor], container: proxy.size)
        }
      }
      // The panel must never take hover away from the card that opened it.
      .allowsHitTesting(false)
    }
    .animation(motion.hoverAnimation, value: detail.target)
    .onAppear {
      samplingController.connect(
        to: popoverPresentation,
        onStart: {
          // Apply before retain() so the first timer uses the latest configured rate.
          metrics.applySamplingSettings(model.settings.metricsSampling)
          metrics.retain()
          diagnostics.retain()
          model.networkHealthService.refreshIfStale()
          updateEnergySampling(shouldRun: showsPowerDetails)
        },
        onStop: {
          metrics.release()
          diagnostics.release()
          updateEnergySampling(shouldRun: false)
          detail.hover(nil)
        }
      )
      model.quickActionService.refreshAll()
    }
    .onDisappear {
      samplingController.disconnect()
      updateEnergySampling(shouldRun: false)
    }
    .onChange(of: model.settings.metricsSampling) { sampling in
      metrics.applySamplingSettings(sampling)
    }
    .onChange(of: showsPowerDetails) { expanded in
      updateEnergySampling(shouldRun: expanded && popoverPresentation.isVisible)
    }
  }

  private func updateEnergySampling(shouldRun: Bool) {
    guard shouldRun != isEnergySamplingActive else { return }
    isEnergySamplingActive = shouldRun
    if shouldRun {
      processEnergy.retain()
    } else {
      processEnergy.release()
    }
  }

  // MARK: - Apple Control Strip (Replaces the Redundant Actions Tab)

  private var quickControlStrip: some View {
    HStack(spacing: 6) {
      controlTile(
        title: L10n.string("Dark"),
        icon: "moon.fill",
        tint: .indigo,
        isOn: quickActions.states[.darkMode]?.isOn == true
      ) {
        quickActions.perform(.builtIn(.darkMode))
      }

      controlTile(
        title: L10n.string("Awake"),
        icon: "cup.and.saucer.fill",
        tint: .orange,
        isOn: quickActions.states[.keepScreenOn]?.isOn == true || agentGuard.isKeepingAwake
      ) {
        quickActions.perform(.builtIn(.keepScreenOn))
      }

      controlTile(
        title: L10n.string("Clean"),
        icon: "sparkles",
        tint: .cyan,
        isOn: quickActions.states[.cleaningMode]?.isOn == true
      ) {
        quickActions.perform(.builtIn(.cleaningMode))
      }

      controlTile(
        title: L10n.string("Shelf"),
        icon: model.notchCueController.fileShelfStore.items.isEmpty
          ? "tray.and.arrow.down"
          : "tray.full.fill",
        tint: .teal,
        isOn: model.notchCueController.mode.isVisible
      ) {
        model.notchCueController.toggleFileShelf()
      }

      Menu {
        ForEach(quickActions.catalogItems) { item in
          Button {
            quickActions.perform(item.reference)
          } label: {
            Label(item.title, systemImage: item.systemImage)
          }
          .disabled(!item.state.availability.isAvailable)
        }
        Divider()
        Button(L10n.string("Manage Actions…")) {
          router.openSettings(pane: .actionCenter)
        }
      } label: {
        VStack(spacing: 3) {
          Image(systemName: "ellipsis.circle")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.secondary)
          Text(L10n.string("More"))
            .font(.system(size: 9.5, weight: .medium))
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 7)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
          RoundedRectangle(cornerRadius: 10, style: .continuous)
            .stroke(Color.primary.opacity(0.06), lineWidth: 0.8)
        )
      }
      .menuStyle(.borderlessButton)
      .menuIndicator(.hidden)
      .frame(width: 54)
    }
  }

  private func controlTile(
    title: String,
    icon: String,
    tint: Color,
    isOn: Bool,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      VStack(spacing: 3) {
        Image(systemName: icon)
          .font(.system(size: 13, weight: .semibold))
          .foregroundStyle(isOn ? tint : .secondary)
        Text(title)
          .font(.system(size: 9.5, weight: isOn ? .semibold : .medium))
          .foregroundStyle(isOn ? .primary : .secondary)
          .lineLimit(1)
      }
      .frame(maxWidth: .infinity)
      .padding(.vertical, 7)
      .background(
        isOn ? tint.opacity(0.16) : Color.primary.opacity(0.045),
        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
      )
      .overlay(
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .stroke(isOn ? tint.opacity(0.40) : Color.primary.opacity(0.06), lineWidth: 0.8)
      )
      .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
    .buttonStyle(PressableButtonStyle())
  }

  // MARK: - Unified Power Flow + Charge Limit + Expandable Diagnostics

  private var powerFlowSection: some View {
    let limitSettings = model.settings.chargeLimitSettings
    let activeLimit: Int? = limitSettings.isEnabled && !limitSettings.isTopUpActive
      ? limitSettings.limitPercent
      : nil
    let inhibited = powerHelper.chargeInhibited || chargeLimit.isHardwareInhibited

    return PopoverCard(title: "Battery Flow", systemImage: "battery.100percent", tint: .green) {
      HStack(spacing: 6) {
        if limitSettings.isEnabled {
          Button {
            model.updateSettings { $0.chargeLimitSettings.isTopUpActive.toggle() }
          } label: {
            Text(
              limitSettings.isTopUpActive
                ? L10n.string("Cancel Top-Up")
                : L10n.string("Top Up 100%")
            )
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(limitSettings.isTopUpActive ? .orange : Color.accentColor)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
              (limitSettings.isTopUpActive ? Color.orange : Color.accentColor).opacity(0.12),
              in: Capsule()
            )
          }
          .buttonStyle(.plain)
        }

        Button {
          router.openSettings(pane: .power)
        } label: {
          Image(systemName: "slider.horizontal.3")
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .help(L10n.string("Configure in Settings"))
      }
    } content: {
      if let battery = diagnostics.battery {
        HStack(alignment: .firstTextBaseline) {
          Text("\(battery.percentage)%")
            .font(.system(size: 26, weight: .semibold, design: .rounded))
            .monospacedDigit()

          if let formattedWatts = battery.formattedFlowWatts,
             let effectiveWatts = battery.effectiveFlowWatts
          {
            Text(formattedWatts)
              .font(.system(size: 11.5, weight: .semibold, design: .rounded))
              .monospacedDigit()
              .foregroundStyle(effectiveWatts < -0.5 ? .orange : (effectiveWatts > 0.5 ? .green : .secondary))
              .padding(.leading, 4)
          }

          Spacer()

          VStack(alignment: .trailing, spacing: 2) {
            Text(
              battery.isOnAC == true
                ? (battery.telemetry?.adapterRatedWatts.map { L10n.format("%dW AC Power", $0) }
                  ?? L10n.string("AC Power"))
                : L10n.string("Battery Power")
            )
              .font(.system(size: 10.5, weight: .semibold))
            if let minutes = battery.conservativeRuntimeMinutes {
              Text(L10n.format("Est. %@ left", String(format: "%d:%02d", minutes / 60, minutes % 60)))
                .font(.system(size: 9.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.tertiary)
            } else if let flow = battery.flow, abs(flow.percentPerHour) >= 0.5 {
              Text(String(format: "%+.1f%%/h", flow.percentPerHour))
                .font(.system(size: 9.5, weight: .medium, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.tertiary)
            }
          }
        }

        if let flowState = PowerFlowState.make(battery: battery) {
          PowerFlowView(
            state: flowState,
            batteryPercentage: battery.percentage,
            telemetry: battery.telemetry,
            chargeLimitPercent: activeLimit,
            isChargeInhibited: inhibited
          )
        } else {
          MetricBar(fraction: Double(battery.percentage) / 100, tint: .green)
        }
      } else {
        CardPlaceholder(message: "No internal battery")
      }

      Divider().opacity(0.35)

      Button {
        withAnimation(motion.stateAnimation) {
          showsPowerDetails.toggle()
        }
      } label: {
        HStack(spacing: 5) {
          Image(systemName: "bolt.circle")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.orange)
          Text(L10n.string("Energy & Wake Insights"))
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.secondary)
          if !diagnostics.snapshot.sleepBlockers.isEmpty {
            Text("\(diagnostics.snapshot.sleepBlockers.count)")
              .font(.system(size: 9, weight: .bold, design: .rounded))
              .foregroundStyle(.yellow)
              .padding(.horizontal, 5)
              .padding(.vertical, 1)
              .background(Color.yellow.opacity(0.16), in: Capsule())
          }
          Spacer()
          Image(systemName: showsPowerDetails ? "chevron.up" : "chevron.down")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)

      if showsPowerDetails {
        VStack(alignment: .leading, spacing: 8) {
          if let latest = diagnostics.snapshot.latestWake {
            HStack(spacing: 6) {
              Image(systemName: "sunrise.fill")
                .font(.system(size: 10))
                .foregroundStyle(.indigo)
              Text(
                L10n.format(
                  "Last woke at %@",
                  model.settings.formatDate(latest.event.timestamp, date: .omitted, time: .shortened)
                )
              )
              .font(.system(size: 10, weight: .semibold))
              Spacer()
              Button(L10n.string("Dashboard")) {
                router.openDashboard(section: .power)
              }
              .buttonStyle(.link)
              .font(.system(size: 9.5, weight: .semibold))
            }
            Text(latest.cause.sentence)
              .font(.system(size: 9.5))
              .foregroundStyle(.secondary)
              .lineLimit(2)
          }

          if !diagnostics.snapshot.sleepBlockers.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
              Text(L10n.string("Keeping Awake"))
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(.tertiary)
              ForEach(diagnostics.snapshot.sleepBlockers.prefix(3)) { assertion in
                HStack(spacing: 6) {
                  Text(assertion.process)
                    .font(.system(size: 10, weight: .semibold))
                    .lineLimit(1)
                  Text(assertion.localized ?? assertion.reason)
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                  Spacer(minLength: 4)
                  Text(assertion.heldDescription)
                    .font(.system(size: 9.5, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(assertion.heldSeconds >= 14_400 ? .red : .secondary)
                }
              }
            }
          }

          let topGroups = processEnergy.groups.prefix(4)
          if !topGroups.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
              HStack {
                Text(L10n.string("Energy Impact"))
                  .font(.system(size: 9.5, weight: .semibold))
                  .foregroundStyle(.tertiary)
                Spacer()
                Button(action: processHealth.analyze) {
                  Label(
                    processHealth.isAnalyzing ? L10n.string("Scanning…") : L10n.string("Scan Health"),
                    systemImage: "stethoscope"
                  )
                  .font(.system(size: 9.5, weight: .medium))
                }
                .buttonStyle(.link)
                .disabled(processHealth.isAnalyzing)
              }
              ForEach(Array(topGroups)) { group in
                HStack(spacing: 6) {
                  Text(group.name)
                    .font(.system(size: 10, weight: .medium))
                    .lineLimit(1)
                  Spacer(minLength: 4)
                  Text(String(format: "%.1f", group.energyImpact))
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(group.energyImpact >= 40 ? .orange : .secondary)
                }
              }
            }
          }

          if let health = processHealth.snapshot {
            HStack(spacing: 8) {
              Text(L10n.format("Processes %d · Zombies %d", health.processes.count, health.zombies.count))
                .font(.system(size: 9.5))
                .foregroundStyle(health.zombies.isEmpty ? Color.secondary : Color.red)
              Spacer()
            }
          }
        }
        .padding(.top, 2)
      }
    }
  }

  // MARK: - AI Agent Guard Card

  private var agentGuardCard: some View {
    let settings = model.settings.agentGuardSettings
    return PopoverCard(title: "AI Agent Guard", systemImage: "cpu.fill", tint: .purple) {
      HStack(spacing: 6) {
        if agentGuard.isKeepingAwake {
          HStack(spacing: 4) {
            Circle()
              .fill(.green)
              .frame(width: 5.5, height: 5.5)
            Text(L10n.string("Guarding"))
              .font(.system(size: 9.5, weight: .semibold))
              .foregroundStyle(.green)
          }
          .padding(.horizontal, 6)
          .padding(.vertical, 2)
          .background(Color.green.opacity(0.14), in: Capsule())
        } else if settings.isEnabled {
          Text(L10n.string("Standby"))
            .font(.system(size: 9.5, weight: .medium))
            .foregroundStyle(.tertiary)
        } else {
          Text(L10n.string("Off"))
            .font(.system(size: 9.5, weight: .medium))
            .foregroundStyle(.tertiary)
        }

        Button {
          router.openSettings(pane: .alerts)
        } label: {
          Image(systemName: "gearshape")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
      }
    } content: {
      if !settings.isEnabled {
        HStack {
          Text(L10n.string("Auto keep-awake and remote alerts for Claude Code, Codex & builds."))
            .font(.system(size: 10))
            .foregroundStyle(.secondary)
          Spacer()
          Button(L10n.string("Turn On")) {
            model.updateSettings { $0.agentGuardSettings.isEnabled = true }
          }
          .buttonStyle(.link)
          .font(.system(size: 10, weight: .semibold))
        }
      } else if !agentGuard.activeSessions.isEmpty {
        VStack(alignment: .leading, spacing: 6) {
          ForEach(agentGuard.activeSessions.prefix(4)) { session in
            HStack(spacing: 7) {
              Circle()
                .fill(session.state == .waitingInput ? Color.orange : Color.green)
                .frame(width: 6, height: 6)
              VStack(alignment: .leading, spacing: 1) {
                Text(session.name)
                  .font(.system(size: 11, weight: .semibold))
                  .lineLimit(1)
                if let task = session.taskSummary, !task.isEmpty {
                  Text(task)
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
              }
              Spacer(minLength: 6)
              if let quota = session.quotaRemainingPercent {
                Text("\(quota)%")
                  .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                  .foregroundStyle(.purple)
                  .padding(.horizontal, 5)
                  .padding(.vertical, 1)
                  .background(Color.purple.opacity(0.14), in: Capsule())
              }
              Text(
                session.state == .waitingInput
                  ? L10n.string("Waiting")
                  : AgentGuardService.formatDuration(Date().timeIntervalSince(session.startedAt))
              )
              .font(.system(size: 10, weight: .medium, design: .rounded))
              .monospacedDigit()
              .foregroundStyle(session.state == .waitingInput ? .orange : .secondary)
            }
          }
        }
      } else {
        HStack(alignment: .center, spacing: 8) {
          VStack(alignment: .leading, spacing: 2) {
            if let latest = agentGuard.recentEvents.first {
              Text(L10n.format("Last: %@", latest.agentName))
                .font(.system(size: 10.5, weight: .semibold))
              Text(
                latest.durationSeconds.map {
                  L10n.format("Finished · %@", AgentGuardService.formatDuration($0))
                } ?? L10n.string("Completed")
              )
              .font(.system(size: 9.5))
              .foregroundStyle(.secondary)
            } else {
              Text(L10n.string("Watching Claude, Codex, Swift & Cargo"))
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
              Text(L10n.string("Prevents sleep while running & notifies on finish."))
                .font(.system(size: 9.5))
                .foregroundStyle(.tertiary)
            }
          }
          Spacer(minLength: 4)
          Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(AgentGuardService.claudeHookSnippet, forType: .string)
            didCopyAgentHook = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
              didCopyAgentHook = false
            }
          } label: {
            Text(didCopyAgentHook ? L10n.string("Copied") : L10n.string("Copy Hook"))
              .font(.system(size: 9.5, weight: .semibold))
              .foregroundStyle(didCopyAgentHook ? .green : Color.accentColor)
              .padding(.horizontal, 7)
              .padding(.vertical, 3)
              .background(
                (didCopyAgentHook ? Color.green : Color.accentColor).opacity(0.12),
                in: Capsule()
              )
          }
          .buttonStyle(.plain)
        }
      }
    }
  }
}

extension StatusTabView {
  static let detailPanelWidth: CGFloat = 244
  static let detailPanelGap: CGFloat = 6

  /// Prefers below the card, flips above when that overflows, and finally clamps
  /// into the container so the panel is never cut off by the popover edge.
  @ViewBuilder
  fileprivate func detailPanel(
    for target: MetricDetailTarget,
    cardFrame: CGRect,
    container: CGSize
  ) -> some View {
    let origin = Self.panelOrigin(
      cardFrame: cardFrame, container: container, height: detailPanelHeight)
    let height = detailPanelHeight

    ZStack(alignment: .topLeading) {
      Color.clear
      MetricDetailPanel(target: target, detail: detail, snapshot: metrics.snapshot)
        .frame(width: Self.detailPanelWidth)
        .background(
          GeometryReader { panel in
            Color.clear.preference(
              key: MetricDetailHeightKey.self, value: panel.size.height)
          }
        )
        .offset(x: origin.x, y: origin.y)
        // The first frame has no measurement yet; showing it would flash at y = 0.
        .opacity(height > 0 ? 1 : 0)
    }
    .onPreferenceChange(MetricDetailHeightKey.self) { measured in
      detailPanelHeight = measured
    }
  }

  /// Prefers below, flips above when that overflows, and finally clamps into the
  /// container so a tall panel is never cut off by the popover edge.
  static func panelOrigin(cardFrame: CGRect, container: CGSize, height: CGFloat) -> CGPoint {
    let inset = PopoverMetrics.contentPadding
    let width = detailPanelWidth
    let x = clamp(
      cardFrame.midX - width / 2, lower: inset, upper: container.width - width - inset)

    let below = cardFrame.maxY + detailPanelGap
    let above = cardFrame.minY - detailPanelGap - height
    let lowestTop = container.height - height - inset

    if below <= lowestTop {
      return CGPoint(x: x, y: below)
    }
    if above >= inset {
      return CGPoint(x: x, y: above)
    }
    // Taller than the room on either side: clamp rather than run off an edge.
    return CGPoint(x: x, y: clamp(above, lower: inset, upper: max(inset, lowestTop)))
  }

  static func clamp(_ value: CGFloat, lower: CGFloat, upper: CGFloat) -> CGFloat {
    guard upper > lower else { return lower }
    return min(upper, max(lower, value))
  }
}

/// The card stack itself, kept separate from the scroll container so it can be
/// laid out and snapshot-rendered on its own.
struct SystemMetricsCards: View {
  @EnvironmentObject private var router: AppRouter
  @ObservedObject var metrics: SystemMetricsService
  @ObservedObject var detail: SystemDetailService
  @ObservedObject var networkHealth: NetworkHealthService

  private static let userColor = Color.accentColor
  private static let systemColor = Color.orange
  private static let idleColor = Color.secondary

  var body: some View {
    VStack(spacing: PopoverMetrics.cardSpacing) {
      cpuCard
        .metricDetailSource(.cpu, service: detail, open: link(.cpu))
      Grid(horizontalSpacing: PopoverMetrics.cardSpacing, verticalSpacing: PopoverMetrics.cardSpacing)
      {
        GridRow {
          memoryCard
            .metricDetailSource(.memory, service: detail, open: link(.memory))
          diskCard
            .metricDetailSource(.disk, service: detail, open: link(.disk))
        }
        // Fanless Macs (MacBook Air, Mac mini M-series) report no tachometers at all.
        if metrics.snapshot.fans.isEmpty {
          GridRow {
            networkCard
              .metricDetailSource(.network, service: detail, open: link(.network))
              .gridCellColumns(2)
          }
        } else {
          GridRow {
            fanCard
            .metricDetailSource(.fan, service: detail, open: link(.fan))
            networkCard
            .metricDetailSource(.network, service: detail, open: link(.network))
          }
        }
      }
    }
  }

  /// Opens the Dashboard window on the tab that expands this card.
  private func link(_ target: MetricDetailTarget) -> (() -> Void)? {
    { router.openDashboard(section: DashboardSection(target: target)) }
  }

  // MARK: - CPU

  private var cpuCard: some View {
    let snapshot = metrics.snapshot

    return PopoverCard(title: "CPU", systemImage: "cpu", tint: Self.userColor) {
      if let temperature = snapshot.cpuTemperature {
        Text(SystemMetricsFormatter.temperature(temperature))
          .font(.system(size: 13, weight: .bold, design: .rounded))
          .monospacedDigit()
          .foregroundStyle(temperatureColor(temperature))
          .menuCueNumericTransition(value: temperature)
      }
    } content: {
      HStack(alignment: .firstTextBaseline) {
        VStack(alignment: .leading, spacing: 1) {
          Text(metrics.hardware.chipName)
            .font(.system(size: 12, weight: .semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.7)
          if !metrics.hardware.coreSummary.isEmpty {
            Text(metrics.hardware.coreSummary)
              .font(.system(size: 9, weight: .medium))
              .foregroundStyle(.tertiary)
          }
        }
        Spacer(minLength: 8)
        Text(SystemMetricsFormatter.percent(snapshot.cpu.busy))
          .font(.system(size: 20, weight: .semibold, design: .rounded))
          .monospacedDigit()
          .menuCueNumericTransition(value: snapshot.cpu.busy, importance: .primary)
      }

      CPUUsageChart(
        samples: metrics.cpuHistory,
        capacity: metrics.historyCapacity,
        userColor: Self.userColor,
        systemColor: Self.systemColor
      )
      .frame(height: 62)

      HStack(spacing: 0) {
        LegendItem(
          color: Self.userColor,
          label: "User",
          value: SystemMetricsFormatter.percent(snapshot.cpu.userBand))
        Spacer(minLength: 6)
        LegendItem(
          color: Self.systemColor,
          label: "System",
          value: SystemMetricsFormatter.percent(snapshot.cpu.systemBand))
        Spacer(minLength: 6)
        LegendItem(
          color: Self.idleColor.opacity(0.4),
          label: "Idle",
          value: SystemMetricsFormatter.percent(snapshot.cpu.idle))
      }
    }
  }

  private func temperatureColor(_ celsius: Double) -> Color {
    switch celsius {
    case ..<65: return .green
    case ..<85: return .orange
    default: return .red
    }
  }

  // MARK: - Memory

  private var memoryCard: some View {
    let memory = metrics.snapshot.memory

    return PopoverCard(title: "Memory", systemImage: "memorychip", tint: .purple, fillsHeight: true) {
      Text(SystemMetricsFormatter.percent(memory.fraction))
        .font(.system(size: 11, weight: .bold, design: .rounded))
        .monospacedDigit()
        .foregroundStyle(.secondary)
    } content: {
      // Mirrors the Disk card's volume name so both bars land on the same line
      // when the two cards share a row.
      Text(L10n.string("Physical Memory"))
        .font(.system(size: 11, weight: .semibold))
        .lineLimit(1)
        .minimumScaleFactor(0.7)
      MetricBar(fraction: memory.fraction, tint: .purple)
      HStack(spacing: 4) {
        MetricReadout(label: "Used", value: SystemMetricsFormatter.capacity(memory.used))
        MetricReadout(
          label: "Total",
          value: SystemMetricsFormatter.capacity(memory.total),
          alignment: .trailing)
      }
    }
  }

  // MARK: - Disk

  private var diskCard: some View {
    let disk = metrics.snapshot.disk

    return PopoverCard(title: "Disk", systemImage: "internaldrive", tint: .teal, fillsHeight: true) {
      Text(SystemMetricsFormatter.percent(disk.fraction))
        .font(.system(size: 11, weight: .bold, design: .rounded))
        .monospacedDigit()
        .foregroundStyle(.secondary)
    } content: {
      Text(disk.volumeName)
        .font(.system(size: 11, weight: .semibold))
        .lineLimit(1)
        .minimumScaleFactor(0.7)
      MetricBar(fraction: disk.fraction, tint: .teal)
      HStack(spacing: 4) {
        MetricReadout(label: "Used", value: SystemMetricsFormatter.capacity(disk.used))
        MetricReadout(
          label: "Total",
          value: SystemMetricsFormatter.capacity(disk.total),
          alignment: .trailing)
      }
    }
  }

  // MARK: - Fans

  private var fanCard: some View {
    let fans = metrics.snapshot.fans

    return PopoverCard(title: "Fan", systemImage: "fanblades", tint: .cyan, fillsHeight: true) {
      Text(
        fans.count == 1
          ? L10n.string("1 fan")
          : L10n.format("%d fans", fans.count)
      )
        .font(.system(size: 10, weight: .medium))
        .foregroundStyle(.tertiary)
    } content: {
      ForEach(fans) { fan in
        VStack(alignment: .leading, spacing: 3) {
          HStack(spacing: 4) {
            Text(L10n.format("Fan %d", fan.index + 1))
              .font(.system(size: 10, weight: .medium))
              .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Text(L10n.format("%d RPM", Int(fan.currentRPM)))
              .font(.system(size: 12, weight: .semibold, design: .rounded))
              .monospacedDigit()
              .menuCueNumericTransition(value: fan.currentRPM)
          }
          if fan.maxRPM > fan.minRPM {
            MetricBar(fraction: fan.loadFraction, tint: .cyan, height: 4)
          }
        }
      }
    }
  }

  // MARK: - Network

  private var networkCard: some View {
    let network = metrics.snapshot.network
    let health = networkHealth.latest

    return PopoverCard(title: "Network", systemImage: "globe", tint: .blue, fillsHeight: true) {
      HStack(spacing: 4) {
        if let health, health.isAWDLChannelConflict {
          Image(systemName: "exclamationmark.triangle.fill")
            .font(.system(size: 9))
            .foregroundStyle(.orange)
            .help(health.gatewayDiagnosticHint)
        }
        if let interface = network.interfaceName {
          Text(interface)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.tertiary)
        }
      }
    } content: {
      HStack(spacing: 4) {
        MetricReadout(
          label: "Download",
          value: SystemMetricsFormatter.rate(network.downloadBytesPerSecond))
        MetricReadout(
          label: "Upload",
          value: SystemMetricsFormatter.rate(network.uploadBytesPerSecond),
          alignment: .trailing)
      }
      if let address = network.ipv4Address {
        HStack(spacing: 4) {
          Image(systemName: "arrow.left.arrow.right")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(.tertiary)
          Text(address)
            .font(.system(size: 11, weight: .semibold, design: .rounded))
            .foregroundStyle(.blue)
            .textSelection(.enabled)
        }
      } else {
        CardPlaceholder(message: "No IPv4 address")
      }
      if let health {
        HStack(spacing: 6) {
          if let ping = health.gatewayPing {
            let gwBad = ping.maxMs >= 80 || ping.packetLossPercent >= 10
            Text(L10n.format("GW %dms", Int(ping.avgMs.rounded())))
              .font(.system(size: 9.5, weight: .semibold, design: .rounded))
              .monospacedDigit()
              .foregroundStyle(gwBad ? Color.orange : Color.secondary)
          }
          if let proxy = health.proxy {
            let proxyBad = !proxy.reachable || (proxy.latencyMs ?? 0) >= 1_000
            let label = proxy.reachable
              ? proxy.latencyMs.map { L10n.format("Net %dms", Int($0.rounded())) } ?? "OK"
              : L10n.string("Timeout")
            Text(label)
              .font(.system(size: 9.5, weight: .semibold, design: .rounded))
              .monospacedDigit()
              .foregroundStyle(proxyBad ? Color.orange : Color.secondary)
          }
          Spacer(minLength: 0)
        }
      }
    }
  }
}
