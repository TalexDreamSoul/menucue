import Combine
import SwiftUI
import UniformTypeIdentifiers

/// Everything that shapes the menu-bar popover: which tabs it has and in what order,
/// how often it samples this Mac, and where the animation-quality control lives now.
struct PanelSettingsView: View {
  @EnvironmentObject private var router: AppRouter
  @ObservedObject var model: AppModel
  @State private var powerSource: PowerSourceState = .unknown
  /// The row a drag started on, so a drop knows what to move. SwiftUI hands the drop
  /// target the item providers, not the row the drag came from.
  @State private var draggedTab: PopoverTab?
  @StateObject private var powerPollGate = VisibilityGate()
  @State private var powerSourceTimer: Timer?

  var body: some View {
    VStack(alignment: .leading, spacing: 24) {
      notchCueCard
      popoverTabsCard
      popoverDimensionCard
      samplingCard
    }
    .onAppear {
      powerSource = PowerSourceReader.current()
      powerPollGate.connect(
        to: router.visibility(of: .settings),
        onStart: {
          powerSource = PowerSourceReader.current()
          startPowerSourceTimer()
        },
        onStop: {
          stopPowerSourceTimer()
        }
      )
    }
    .onDisappear {
      powerPollGate.disconnect()
      stopPowerSourceTimer()
    }
  }

  private func startPowerSourceTimer() {
    guard powerSourceTimer == nil else { return }
    let timer = Timer(timeInterval: 15, repeats: true) { _ in
      let current = PowerSourceReader.current()
      if current != powerSource {
        powerSource = current
      }
    }
    timer.tolerance = 2
    RunLoop.main.add(timer, forMode: .common)
    powerSourceTimer = timer
  }

  private func stopPowerSourceTimer() {
    powerSourceTimer?.invalidate()
    powerSourceTimer = nil
  }

  // MARK: - Notch Cue & File Shelf

  private var notchCueCard: some View {
    let cue = model.settings.notchCueSettings
    return SettingsCard(
      L10n.string("Notch Cue & File Shelf"),
      desc: L10n.string(
        "Restrained event-driven capsule anchored to the MacBook notch (or top-center pill on external displays). Stays ordered out with zero idle CPU."
      ),
      action: {
        Button(L10n.string("Preview Cue")) {
          model.notchCueController.present(
            event: NotchCueEvent(
              title: L10n.string("Notch Cue Ready"),
              detail: L10n.string("Stays invisible with zero idle CPU until an event or file drag occurs."),
              systemImage: "sparkles",
              tone: .accent
            ),
            force: true
          )
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
      }
    ) {
      SettingsRows {
        SettingsRowToggle(
          L10n.string("Enable Notch Cue"),
          desc: L10n.string("Master switch for both event cues and the drag-to-notch File Shelf."),
          isOn: Binding(
            get: { cue.isEnabled },
            set: { value in model.updateSettings { $0.notchCueSettings.isEnabled = value } }
          )
        )
        if cue.isEnabled {
          SettingsRowToggle(
            L10n.string("Show event cues"),
            desc: L10n.string(
              "Briefly expands when AI Agent tasks finish, battery thermal guard triggers, or charge limit activates."
            ),
            isOn: Binding(
              get: { cue.showEventCues },
              set: { value in model.updateSettings { $0.notchCueSettings.showEventCues = value } }
            )
          )

          SettingsRowToggle(
            L10n.string("Enable drag-to-notch File Shelf"),
            desc: L10n.string(
              "Drag any file to the top-center notch edge to stash, drag out to another app, or share via AirDrop."
            ),
            isOn: Binding(
              get: { cue.enableFileShelf },
              set: { value in model.updateSettings { $0.notchCueSettings.enableFileShelf = value } }
            )
          )

          if cue.showEventCues {
            SettingsRow(
              L10n.string("Auto-hide event cues"),
              desc: L10n.string("Pauses automatically while the pointer hovers over the capsule.")
            ) {
              HStack(spacing: 10) {
                Text(String(format: "%.1fs", cue.autoHideSeconds))
                  .font(.system(size: 12, design: .rounded))
                  .monospacedDigit()
                  .frame(width: 44, alignment: .trailing)
                Stepper(
                  "",
                  onIncrement: {
                    model.updateSettings { $0.notchCueSettings.autoHideSeconds = min(12, $0.notchCueSettings.autoHideSeconds + 0.5) }
                  },
                  onDecrement: {
                    model.updateSettings { $0.notchCueSettings.autoHideSeconds = max(2.5, $0.notchCueSettings.autoHideSeconds - 0.5) }
                  }
                )
                .labelsHidden()
              }
            }
          }
        }
      }
    }
  }

  // MARK: - Popover tabs

  private var popoverTabsCard: some View {
    SettingsCard(
      L10n.string("Popover tabs"),
      desc: L10n.string(
        "Drag to set the tab order. The first tab opens after launch; horizontal swipes follow this order."
      ),
      action: {
        HStack(spacing: 8) {
          Button(L10n.string("Reset Tab Order")) {
            model.updateSettings { $0.resetPopoverTabs() }
          }
          .buttonStyle(.bordered)
          .controlSize(.small)

          SettingsChip(L10n.format("%d tabs · all shown", model.settings.popoverTabOrder.count))
        }
      }
    ) {
      SettingsTable(columns: [
        SettingsTableColumn(L10n.string("Tab"), weight: 170),
        SettingsTableColumn(L10n.string("Description"), weight: 340),
        SettingsTableColumn(L10n.string("Order"), weight: 78, alignment: .trailing),
      ]) {
        ForEach(Array(tabs.enumerated()), id: \.element.id) { index, tab in
          tabRow(tab, isFirst: index == 0)
        }
      }
    }
  }
  // MARK: - Overview widgets

  private var overviewWidgetsCard: some View {
    SettingsCard(
      L10n.string("Overview Widgets"),
      desc: L10n.string("Customize which widgets appear in the Overview tab and in what order."),
      action: {
        HStack(spacing: 8) {
          Button(L10n.string("Reset Widgets")) {
            model.updateSettings { $0.resetOverviewWidgets() }
          }
          .buttonStyle(.bordered)
          .controlSize(.small)

          let enabledCount = model.settings.overviewWidgets.filter(\.isEnabled).count
          SettingsChip(L10n.format("%d of %d enabled", enabledCount, model.settings.overviewWidgets.count))
        }
      }
    ) {
      SettingsTable(columns: [
        SettingsTableColumn(L10n.string("Widget"), weight: 170),
        SettingsTableColumn(L10n.string("Description"), weight: 300),
        SettingsTableColumn(L10n.string("Status"), weight: 70),
        SettingsTableColumn(L10n.string("Order"), weight: 78, alignment: .trailing),
      ]) {
        ForEach(Array(model.settings.overviewWidgets.enumerated()), id: \.element.id) { index, widget in
          widgetRow(widget, index: index)
        }
      }
    }
  }

  private func widgetRow(_ widget: OverviewWidgetConfig, index: Int) -> some View {
    SettingsTableRow {
      HStack(spacing: 8) {
        Image(systemName: widget.kind.systemImage)
          .font(.system(size: 13))
          .foregroundStyle(widget.kind.accentTint)
          .frame(width: 18)
        Text(widget.kind.title)
          .font(.system(size: 13, weight: .medium))
      }
      .frame(maxWidth: .infinity, alignment: .leading)

      Text(widget.kind.subtitle)
        .font(.system(size: 11))
        .foregroundStyle(.tertiary)
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)

      Toggle("", isOn: Binding(
        get: { widget.isEnabled },
        set: { _ in
          model.updateSettings { $0.toggleOverviewWidget(widget.kind) }
        }
      ))
      .labelsHidden()
      .toggleStyle(.switch)
      .controlSize(.mini)
      .frame(maxWidth: .infinity, alignment: .leading)

      HStack(spacing: 6) {
        Button {
          guard index > 0 else { return }
          model.updateSettings {
            $0.moveOverviewWidgets(fromOffsets: IndexSet(integer: index), toOffset: index - 1)
          }
        } label: {
          Image(systemName: "chevron.up")
            .font(.system(size: 10, weight: .semibold))
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
        .disabled(index == 0)

        Button {
          guard index < model.settings.overviewWidgets.count - 1 else { return }
          model.updateSettings {
            $0.moveOverviewWidgets(fromOffsets: IndexSet(integer: index), toOffset: index + 2)
          }
        } label: {
          Image(systemName: "chevron.down")
            .font(.system(size: 10, weight: .semibold))
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
        .disabled(index == model.settings.overviewWidgets.count - 1)
      }
      .frame(maxWidth: .infinity, alignment: .trailing)
    }
  }
  private var popoverDimensionCard: some View {
    SettingsCard(L10n.string("Popover Dimensions")) {
      SettingsRows {
        SettingsRowSelect(
          L10n.string("Popover Height"),
          desc: L10n.string("Adjust the popover height to fit more content comfortably."),
          selection: model.settingsBinding(\.popoverHeight),
          options: [
            (value: 560, label: L10n.string("Compact (560 pt)")),
            (value: 620, label: L10n.string("Standard (620 pt)")),
            (value: 680, label: L10n.string("Expanded (680 pt)")),
            (value: 760, label: L10n.string("Tall (760 pt)"))
          ]
        )
      }
    }
  }

  private var tabs: [PopoverTab] { model.settings.popoverTabOrder }

  private func tabRow(_ tab: PopoverTab, isFirst: Bool) -> some View {
    SettingsTableRow {
      HStack(spacing: 8) {
        Image(systemName: "line.3.horizontal")
          .font(.system(size: 13))
          .foregroundStyle(.tertiary)
        Image(systemName: tab.systemImage)
          .font(.system(size: 14))
          .foregroundStyle(.secondary)
          .frame(width: 18)
        HStack(spacing: 4) {
          Text(tab.title)
            .font(.system(size: 13, weight: .medium))
          if isFirst {
            SettingsChip(L10n.string("Default"), prominent: true)
              .padding(.leading, -4)
          }
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)

      Text(summary(for: tab))
        .font(.system(size: 11))
        .foregroundStyle(.tertiary)
        .lineLimit(1)
        .help(summary(for: tab))
        .frame(maxWidth: .infinity, alignment: .leading)

      HStack(spacing: 6) {
        orderButton(for: tab, offset: -1, systemImage: "chevron.up")
        orderButton(for: tab, offset: 1, systemImage: "chevron.down")
      }
      .frame(maxWidth: .infinity, alignment: .trailing)
    }
    .onDrag {
      draggedTab = tab
      return NSItemProvider(object: tab.rawValue as NSString)
    }
    .onDrop(of: [.text], delegate: TabOrderDropDelegate(target: tab, dragged: $draggedTab) { dragged in
      move(dragged, onto: tab)
    })
  }

  /// Reorders the dragged row onto the row it was dropped on. `toOffset` is read against
  /// the list with the dragged row already taken out, so a downward move lands one place
  /// past the row it was dropped on.
  private func move(_ dragged: PopoverTab, onto target: PopoverTab) {
    guard
      let origin = tabs.firstIndex(of: dragged),
      let destination = tabs.firstIndex(of: target),
      origin != destination
    else { return }
    model.movePopoverTabs(
      fromOffsets: IndexSet(integer: origin),
      toOffset: destination > origin ? destination + 1 : destination
    )
  }

  /// The design document's one-line description of what each tab shows.
  private func summary(for tab: PopoverTab) -> String {
    switch tab {
    case .calendar: return L10n.string("World clocks, month grid, holiday hover details, and events")
    case .status: return L10n.string("System monitor, Power Flow, Charge Guard, AI Agent Guard & quick controls")
    }
  }

  private func orderButton(for tab: PopoverTab, offset: Int, systemImage: String) -> some View {
    let title = offset < 0 ? L10n.string("Move up") : L10n.string("Move down")
    return Button {
      move(tab, by: offset)
    } label: {
      Image(systemName: systemImage)
        .font(.system(size: 11, weight: .semibold))
    }
    .buttonStyle(.borderless)
    .controlSize(.small)
    .disabled(!canMove(tab, by: offset))
    .help(title)
    .accessibilityLabel(title)
  }

  private func canMove(_ tab: PopoverTab, by offset: Int) -> Bool {
    guard let index = tabs.firstIndex(of: tab) else { return false }
    return tabs.indices.contains(index + offset)
  }

  private func move(_ tab: PopoverTab, by offset: Int) {
    guard let index = tabs.firstIndex(of: tab), tabs.indices.contains(index + offset) else { return }
    // `toOffset` is read against the list with the moved row already removed, so a
    // downward move lands one place past the neighbour it swaps with.
    model.movePopoverTabs(
      fromOffsets: IndexSet(integer: index),
      toOffset: offset > 0 ? index + 2 : index - 1
    )
  }

  // MARK: - Sampling

  private var sampling: MetricsSamplingSettings { model.settings.metricsSampling }

  private var samplingCard: some View {
    SettingsCard(
      L10n.string("Sampling"),
      desc: L10n.string(
        "Adaptive sampling runs fastest on wall power and eases off as the battery drains, so a long unplugged session costs less."
      )
    ) {
      SettingsRows {
        SettingsRowToggle(
          L10n.string("Adapt sampling rate to battery level"),
          isOn: Binding(
            get: { sampling.isAdaptive },
            set: { value in model.updateMetricsSampling { $0.isAdaptive = value } }
          )
        )

        SettingsRow(L10n.string("Current")) {
          HStack(spacing: 6) {
            SettingsChip(powerSourceText, systemImage: powerSourceIcon)
            SettingsChip(
              L10n.format("Now sampling every %@", AdaptiveSamplingPolicy.describe(effectiveInterval)),
              systemImage: "activity",
              prominent: true
            )
          }
        }

        intervalStepper(
          title: L10n.string("On wall power / full battery"),
          desc: L10n.string("0.5–30 seconds, in 0.5-second steps."),
          value: sampling.fastestIntervalSeconds,
          onChange: { delta in
            model.updateMetricsSampling { settings in
              settings.fastestIntervalSeconds += delta
            }
          }
        )
        intervalStepper(
          title: L10n.string("At low battery"),
          desc: L10n.string("0.5–30 seconds; never shorter than the fastest interval."),
          value: sampling.slowestIntervalSeconds,
          onChange: { delta in
            model.updateMetricsSampling { settings in
              settings.slowestIntervalSeconds += delta
            }
          }
        )
        .disabled(!sampling.isAdaptive)

        percentStepper(
          title: L10n.string("Full-speed above"),
          desc: L10n.string("5%–95%; must stay above the low-battery threshold."),
          value: sampling.highBatteryPercent,
          onChange: { delta in
            model.updateMetricsSampling { settings in
              settings.highBatteryPercent += delta
            }
          }
        )
        .disabled(!sampling.isAdaptive)

        percentStepper(
          title: L10n.string("Slowest at or below"),
          desc: L10n.string("5%–95%; must stay below the full-speed threshold."),
          value: sampling.lowBatteryPercent,
          onChange: { delta in
            model.updateMetricsSampling { settings in
              settings.lowBatteryPercent += delta
            }
          }
        )
        .disabled(!sampling.isAdaptive)

        if !sampling.isAdaptive {
          SettingsRow(
            L10n.string("When adaptive sampling is off"),
            desc: L10n.string(
              "The four values above stop applying; the popover samples at a fixed interval."
            )
          ) {
            SettingsChip(
              L10n.format(
                "Fixed %@",
                AdaptiveSamplingPolicy.describe(sampling.fastestIntervalSeconds)
              )
            )
          }
        }
      }
    }
  }

  private var effectiveInterval: TimeInterval {
    AdaptiveSamplingPolicy.interval(
      for: powerSource,
      isLowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
      settings: sampling
    )
  }

  private var powerSourceText: String {
    if ProcessInfo.processInfo.isLowPowerModeEnabled { return L10n.string("Low Power Mode") }
    switch powerSource {
    case .wallPower: return L10n.string("Wall power")
    case let .battery(percent): return L10n.format("Battery %d%%", percent)
    case .unknown: return L10n.string("No battery")
    }
  }

  private var powerSourceIcon: String {
    switch powerSource {
    case .wallPower: return "powerplug.fill"
    case let .battery(percent): return percent <= sampling.lowBatteryPercent
      ? "battery.25" : "battery.100"
    case .unknown: return "desktopcomputer"
    }
  }

  private func intervalStepper(
    title: String,
    desc: String,
    value: TimeInterval,
    onChange: @escaping (TimeInterval) -> Void
  ) -> some View {
    SettingsRow(title, desc: desc) {
      HStack(spacing: 10) {
        Text(AdaptiveSamplingPolicy.describe(value))
          .font(.system(size: 12))
          .monospacedDigit()
          .frame(width: 52, alignment: .trailing)
        Stepper(
          title,
          onIncrement: { onChange(0.5) },
          onDecrement: { onChange(-0.5) }
        )
        .labelsHidden()
      }
    }
  }

  private func percentStepper(
    title: String,
    desc: String,
    value: Int,
    onChange: @escaping (Int) -> Void
  ) -> some View {
    SettingsRow(title, desc: desc) {
      HStack(spacing: 10) {
        Text("\(value)%")
          .font(.system(size: 12))
          .monospacedDigit()
          .frame(width: 52, alignment: .trailing)
        Stepper(
          title,
          onIncrement: { onChange(5) },
          onDecrement: { onChange(-5) }
        )
        .labelsHidden()
      }
    }
  }

}

/// Reorders the popover tabs when one row is dropped on another. The dragged row is kept
/// in the pane's state because the drop callback is handed item providers, not the row
/// the drag started from.
private struct TabOrderDropDelegate: DropDelegate {
  let target: PopoverTab
  @Binding var dragged: PopoverTab?
  let drop: (PopoverTab) -> Void

  func dropUpdated(info: DropInfo) -> DropProposal? {
    DropProposal(operation: .move)
  }

  func performDrop(info: DropInfo) -> Bool {
    defer { dragged = nil }
    guard let dragged, dragged != target else { return false }
    drop(dragged)
    return true
  }
}
