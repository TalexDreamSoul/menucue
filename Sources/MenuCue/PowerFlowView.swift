import SwiftUI

/// Redesigned obsidian-glass power-path diagram for the Battery Flow card.
///
/// Renders proportional Sankey energy ribbons between Adapter, Battery, and System
/// with distinct semantic palettes per path (amber for AC supply, emerald-teal for
/// charging, fresh green for battery draw, rose-amber for battery assist), a visible
/// standby bypass state when AC powers the Mac directly, live telemetry pills (PD
/// voltage, battery thermistor temperature, charge limit shield), and strict zero-CPU
/// animation pausing whenever the popover is hidden.
struct PowerFlowView: View {
  let state: PowerFlowState
  var batteryPercentage: Int? = nil
  var telemetry: PowerTelemetry? = nil
  var chargeLimitPercent: Int? = nil
  var isChargeInhibited: Bool = false

  @Environment(\.menuCueMotion) private var motion
  @Environment(\.colorScheme) private var colorScheme
  @ObservedObject private var popoverPresentation = PopoverPresentationState.shared

  private static let stageHeight: CGFloat = 112
  private static let nodeWidth: CGFloat = 56
  private static let minimumRibbonThickness: CGFloat = 12
  private static let edgeInset: CGFloat = 8
  private static let trunkGap: CGFloat = 4
  private static let bandBudget: CGFloat = 0.78
  private static let primaryChipHeight: CGFloat = 52
  private static let secondaryChipHeight: CGFloat = 42
  private static let chipGap: CGFloat = 6
  private static let shimmerPeriod: TimeInterval = 2.6

  enum RibbonPalette {
    case adapterSystem
    case adapterBattery
    case batterySystem
    case batteryAssist

    var startColor: Color {
      switch self {
      case .adapterSystem: return Color(red: 0.96, green: 0.62, blue: 0.04)
      case .adapterBattery: return Color(red: 0.06, green: 0.73, blue: 0.51)
      case .batterySystem: return Color(red: 0.13, green: 0.77, blue: 0.37)
      case .batteryAssist: return Color(red: 0.96, green: 0.25, blue: 0.37)
      }
    }

    var endColor: Color {
      switch self {
      case .adapterSystem: return Color(red: 0.98, green: 0.75, blue: 0.14)
      case .adapterBattery: return Color(red: 0.20, green: 0.83, blue: 0.60)
      case .batterySystem: return Color(red: 0.29, green: 0.87, blue: 0.50)
      case .batteryAssist: return Color(red: 0.98, green: 0.45, blue: 0.28)
      }
    }

    var coreGlow: Color {
      switch self {
      case .adapterSystem: return Color(red: 1.0, green: 0.93, blue: 0.68)
      case .adapterBattery: return Color(red: 0.76, green: 0.99, blue: 0.90)
      case .batterySystem: return Color(red: 0.80, green: 0.99, blue: 0.86)
      case .batteryAssist: return Color(red: 1.0, green: 0.82, blue: 0.85)
      }
    }
  }

  private enum NodeRole {
    case adapter
    case battery(resting: Bool)
    case system

    var accent: Color {
      switch self {
      case .adapter: return Color(red: 0.96, green: 0.65, blue: 0.12)
      case .battery(let resting): return resting ? .teal : Color(red: 0.16, green: 0.78, blue: 0.46)
      case .system: return Color(red: 0.22, green: 0.58, blue: 0.98)
      }
    }
  }

  private struct FlowNode: Identifiable {
    let id: String
    let role: NodeRole
    let symbol: String
    let label: String
    let value: String?
    let badge: String?
    let title: String
    var frame: CGRect
  }

  private struct FlowRibbon: Identifiable {
    let id: String
    let watts: Double
    let palette: RibbonPalette
    let start: CGPoint
    let startThickness: CGFloat
    let end: CGPoint
    let endThickness: CGFloat
  }

  private struct BypassArc {
    let start: CGPoint
    let end: CGPoint
    let badgeText: String
  }

  private var isChargeHoldVisible: Bool {
    if isChargeInhibited { return true }
    if case .directSupply = state,
       telemetry?.isSystemChargeHoldActive == true,
       let pct = batteryPercentage, pct < 99
    {
      return true
    }
    return false
  }

  var body: some View {
    VStack(spacing: 6) {
      headerStrip

      Group {
        if let frameInterval = motion.continuousFrameInterval {
          TimelineView(
            .animation(
              minimumInterval: frameInterval,
              paused: !popoverPresentation.isVisible
            )
          ) { context in
            stageCanvas(
              shimmerPhase: context.date.timeIntervalSinceReferenceDate
                .truncatingRemainder(dividingBy: Self.shimmerPeriod) / Self.shimmerPeriod
            )
          }
        } else {
          stageCanvas(shimmerPhase: nil)
        }
      }
      .frame(height: Self.stageHeight)

      footerTelemetryStrip
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(accessibilitySummary)
  }

  // MARK: - Header Mode Strip

  private var headerStrip: some View {
    HStack(spacing: 6) {
      HStack(spacing: 5) {
        Circle()
          .fill(modeAccentColor)
          .frame(width: 6, height: 6)
          .shadow(color: modeAccentColor.opacity(0.65), radius: 3)
        Text(modeHeadline)
          .font(.system(size: 10, weight: .semibold))
          .foregroundStyle(.primary)
          .lineLimit(1)
      }

      Spacer(minLength: 4)

      HStack(spacing: 4) {
        if let badge = chargeLimitChipText {
          telemetryPill(badge, icon: "shield.lefthalf.filled", tint: .teal)
        }
        if case .onBattery = state {
          EmptyView()
        } else if let voltage = telemetry?.adapterVoltageVolts, voltage >= 4.0 {
          telemetryPill(String(format: "%.1fV", voltage), icon: nil, tint: .orange)
        }
        if let temp = telemetry?.temperatureCelsius {
          telemetryPill(
            String(format: "%.1f°C", temp),
            icon: nil,
            tint: temp >= 42 ? .red : (temp >= 38 ? .orange : .secondary)
          )
        }
      }
    }
  }

  private func telemetryPill(_ text: String, icon: String?, tint: Color) -> some View {
    HStack(spacing: 3) {
      if let icon {
        Image(systemName: icon)
          .font(.system(size: 8, weight: .semibold))
      }
      Text(text)
        .font(.system(size: 9, weight: .semibold, design: .rounded))
        .monospacedDigit()
    }
    .foregroundStyle(tint == .secondary ? Color.secondary : tint)
    .padding(.horizontal, 5.5)
    .padding(.vertical, 2)
    .background(
      (tint == .secondary ? Color.primary.opacity(0.06) : tint.opacity(0.14)),
      in: Capsule()
    )
  }

  private var modeHeadline: String {
    switch state {
    case .charging:
      return L10n.string("Charging · Split Supply")
    case .directSupply:
      if isChargeHoldVisible {
        return L10n.string("Direct AC · Charge Hold")
      }
      return L10n.string("Direct AC · Battery Resting")
    case .batteryAssist:
      return L10n.string("Battery Assist · High Load")
    case .onBattery(let dischargeW):
      return dischargeW >= 0.05
        ? L10n.string("Discharging")
        : L10n.string("On Battery · Idle")
    }
  }

  private var modeAccentColor: Color {
    switch state {
    case .charging: return Color(red: 0.06, green: 0.73, blue: 0.51)
    case .directSupply: return isChargeHoldVisible ? .teal : Color(red: 0.96, green: 0.65, blue: 0.12)
    case .batteryAssist: return Color(red: 0.96, green: 0.25, blue: 0.37)
    case .onBattery: return Color(red: 0.13, green: 0.77, blue: 0.37)
    }
  }

  private var chargeLimitChipText: String? {
    if let limit = chargeLimitPercent {
      return L10n.format("Cap %d%%", limit)
    }
    if isChargeHoldVisible, let pct = batteryPercentage {
      return L10n.format("Hold %d%%", pct)
    }
    return nil
  }

  // MARK: - Sankey Stage

  private func stageCanvas(shimmerPhase: Double?) -> some View {
    GeometryReader { proxy in
      let layout = plan(in: proxy.size)
      ZStack(alignment: .topLeading) {
        stageBackdrop

        if let bypass = layout.bypass {
          bypassOverlay(bypass)
        }

        ForEach(layout.ribbons) { ribbon in
          let isIdleRibbon = ribbon.watts < 0.05
          let shape = RibbonShape(
            startX: ribbon.start.x, endX: ribbon.end.x,
            startY: ribbon.start.y, startThickness: ribbon.startThickness,
            endY: ribbon.end.y, endThickness: ribbon.endThickness
          )
          // Soft under-glow layer
          shape
            .fill(Self.haloGradient(for: ribbon.palette))
            .blur(radius: 4)
            .opacity(isIdleRibbon ? 0.12 : (colorScheme == .dark ? 0.55 : 0.30))

          // Core saturated energy band
          shape
            .fill(Self.ribbonGradient(for: ribbon.palette))
            .opacity(isIdleRibbon ? 0.38 : 1.0)

          // Hairline specular top edge
          RibbonEdgeShape(
            startX: ribbon.start.x, endX: ribbon.end.x,
            startY: ribbon.start.y - ribbon.startThickness / 2,
            endY: ribbon.end.y - ribbon.endThickness / 2
          )
          .stroke(
            ribbon.palette.coreGlow.opacity(isIdleRibbon ? 0.14 : (colorScheme == .dark ? 0.42 : 0.28)),
            lineWidth: 0.75
          )

          if let shimmerPhase, !isIdleRibbon {
            shape.fill(Self.shimmer(phase: shimmerPhase, palette: ribbon.palette))

            // Traveling energy pulse dot along the center S-curve
            let pulsePoint = Self.cubicPoint(
              t: shimmerPhase,
              start: ribbon.start,
              end: ribbon.end
            )
            let pulseAlpha = pow(sin(.pi * shimmerPhase), 1.6)
            Circle()
              .fill(ribbon.palette.coreGlow.opacity(0.9 * pulseAlpha))
              .frame(width: 5, height: 5)
              .shadow(color: ribbon.palette.coreGlow.opacity(0.8), radius: 3)
              .position(pulsePoint)
          }
        }

        ForEach(layout.nodes) { node in
          nodeCard(for: node)
            .frame(width: node.frame.width, height: node.frame.height)
            .position(x: node.frame.midX, y: node.frame.midY)
        }

        ForEach(layout.ribbons) { ribbon in
          wattageBadge(ribbon.watts, palette: ribbon.palette)
            .position(
              x: (ribbon.start.x + ribbon.end.x) / 2,
              y: (ribbon.start.y + ribbon.end.y) / 2
            )
        }
      }
      .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
      .animation(motion.barAnimation, value: state)
    }
  }

  private var stageBackdrop: some View {
    let dark = colorScheme == .dark
    return RoundedRectangle(cornerRadius: 11, style: .continuous)
      .fill(
        LinearGradient(
          colors: dark
            ? [Color(white: 0.09), Color(white: 0.06)]
            : [Color.primary.opacity(0.045), Color.primary.opacity(0.025)],
          startPoint: .topLeading,
          endPoint: .bottomTrailing
        )
      )
      .overlay(
        Canvas { context, size in
          let step: CGFloat = 14
          let dotColor = dark ? Color.white.opacity(0.05) : Color.black.opacity(0.045)
          var x: CGFloat = 10
          while x < size.width - 6 {
            var y: CGFloat = 10
            while y < size.height - 6 {
              context.fill(
                Path(ellipseIn: CGRect(x: x, y: y, width: 1.2, height: 1.2)),
                with: .color(dotColor)
              )
              y += step
            }
            x += step
          }
        }
        .allowsHitTesting(false)
      )
      .overlay(
        RoundedRectangle(cornerRadius: 11, style: .continuous)
          .stroke(
            LinearGradient(
              colors: [
                Color.primary.opacity(dark ? 0.14 : 0.10),
                Color.primary.opacity(dark ? 0.05 : 0.04),
              ],
              startPoint: .top,
              endPoint: .bottom
            ),
            lineWidth: 0.75
          )
      )
  }

  private func bypassOverlay(_ bypass: BypassArc) -> some View {
    ZStack {
      RibbonEdgeShape(
        startX: bypass.start.x,
        endX: bypass.end.x,
        startY: bypass.start.y,
        endY: bypass.end.y
      )
      .stroke(
        Color.teal.opacity(0.45),
        style: StrokeStyle(lineWidth: 1.2, lineCap: .round, dash: [3, 3.5])
      )

      Text(bypass.badgeText)
        .font(.system(size: 8.5, weight: .semibold, design: .rounded))
        .foregroundStyle(.teal)
        .padding(.horizontal, 5.5)
        .padding(.vertical, 2)
        .background(
          colorScheme == .dark ? Color(white: 0.10).opacity(0.92) : Color(nsColor: .windowBackgroundColor).opacity(0.92),
          in: Capsule()
        )
        .overlay(Capsule().stroke(Color.teal.opacity(0.35), lineWidth: 0.6))
        .position(
          x: (bypass.start.x + bypass.end.x) / 2,
          y: (bypass.start.y + bypass.end.y) / 2
        )
    }
  }

  private func nodeCard(for node: FlowNode) -> some View {
    let dark = colorScheme == .dark
    let isResting: Bool = {
      if case .battery(let resting) = node.role { return resting }
      return false
    }()
    let accent = node.role.accent
    return RoundedRectangle(cornerRadius: 9, style: .continuous)
      .fill(
        dark
          ? Color(white: isResting ? 0.11 : 0.13).opacity(isResting ? 0.85 : 0.96)
          : Color(nsColor: .controlBackgroundColor).opacity(isResting ? 0.78 : 0.96)
      )
      .overlay(
        RoundedRectangle(cornerRadius: 9, style: .continuous)
          .stroke(
            accent.opacity(isResting ? 0.28 : (dark ? 0.42 : 0.34)),
            lineWidth: isResting ? 0.75 : 1
          )
      )
      .overlay(
        VStack(spacing: 2) {
          HStack(spacing: 2) {
            Image(systemName: node.symbol)
              .font(.system(size: 12, weight: .semibold))
              .foregroundStyle(accent)
            if let badge = node.badge {
              Image(systemName: badge)
                .font(.system(size: 7.5, weight: .bold))
                .foregroundStyle(.teal)
            }
          }
          if let value = node.value {
            Text(value)
              .font(.system(size: 9.5, weight: .bold, design: .rounded))
              .monospacedDigit()
              .foregroundStyle(.primary)
              .lineLimit(1)
          }
          Text(node.label)
            .font(.system(size: 7.5, weight: .medium))
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        .padding(.horizontal, 3)
      )
      .shadow(color: accent.opacity(isResting ? 0.0 : (dark ? 0.16 : 0.08)), radius: 4, y: 1)
      .help(node.title)
  }

  private func wattageBadge(_ watts: Double, palette: RibbonPalette) -> some View {
    let dark = colorScheme == .dark
    let label = watts < 0.05 ? L10n.string("Idle") : String(format: "%.1f W", watts)
    return Text(label)
      .font(.system(size: 10.5, weight: .bold, design: .rounded))
      .monospacedDigit()
      .foregroundStyle(watts < 0.05 ? Color.secondary : (dark ? Color.white : Color.primary))
      .padding(.horizontal, 7)
      .padding(.vertical, 2.5)
      .background(
        (dark ? Color.black.opacity(0.62) : Color(nsColor: .windowBackgroundColor).opacity(0.90)),
        in: Capsule()
      )
      .overlay(
        Capsule()
          .stroke(palette.endColor.opacity(watts < 0.05 ? 0.22 : (dark ? 0.48 : 0.40)), lineWidth: 0.75)
      )
      .shadow(color: Color.black.opacity(dark ? 0.35 : 0.10), radius: 3, y: 1)
      .menuCueNumericTransition(value: watts, importance: .primary)
  }

  // MARK: - Footer Headroom & Health Strip

  @ViewBuilder
  private var footerTelemetryStrip: some View {
    let headroom = adapterHeadroom
    let healthText = batteryHealthSummary
    if headroom != nil || healthText != nil {
      HStack(spacing: 8) {
        if let headroom {
          HStack(spacing: 5) {
            GeometryReader { geo in
              ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                Capsule()
                  .fill(
                    LinearGradient(
                      colors: headroom.ratio > 0.85
                        ? [.orange, .red]
                        : [Color(red: 0.96, green: 0.65, blue: 0.12), Color(red: 0.98, green: 0.80, blue: 0.25)],
                      startPoint: .leading,
                      endPoint: .trailing
                    )
                  )
                  .frame(width: max(4, geo.size.width * headroom.ratio))
              }
            }
            .frame(width: 46, height: 4)

            Text(L10n.format("%@ / %dW", String(format: "%.0fW", headroom.used), headroom.rated))
              .font(.system(size: 9, weight: .medium, design: .rounded))
              .monospacedDigit()
              .foregroundStyle(.secondary)
          }
        }

        Spacer(minLength: 4)

        if let healthText {
          Text(healthText)
            .font(.system(size: 9, weight: .medium, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(.tertiary)
            .lineLimit(1)
        }
      }
    }
  }

  private var adapterHeadroom: (used: Double, rated: Int, ratio: Double)? {
    switch state {
    case .charging(let adapterW, _, _, let ratedW?),
         .directSupply(let adapterW, let ratedW?),
         .batteryAssist(let adapterW, _, _, let ratedW?):
      guard ratedW > 0 else { return nil }
      return (adapterW, ratedW, min(1, max(0, adapterW / Double(ratedW))))
    default:
      return nil
    }
  }

  private var batteryHealthSummary: String? {
    var parts: [String] = []
    if let health = telemetry?.healthPercent {
      parts.append(L10n.format("Health %d%%", health))
    }
    if let cycles = telemetry?.cycleCount {
      parts.append(L10n.format("%d cycles", cycles))
    }
    return parts.isEmpty ? nil : parts.joined(separator: " · ")
  }

  // MARK: - Layout Planner

  private func plan(
    in size: CGSize
  ) -> (nodes: [FlowNode], ribbons: [FlowRibbon], bypass: BypassArc?) {
    let height = size.height
    let leftX: CGFloat = 6
    let rightX = size.width - Self.nodeWidth - 6
    let ribbonStartX = leftX + Self.nodeWidth
    let ribbonEndX = rightX
    let fullThickness = min(38, (height - 2 * Self.edgeInset) * 0.44)

    switch state {
    case .charging(let adapterW, let batteryW, let systemW, let ratedW):
      let (batteryT, systemT) = bandThicknesses(batteryW, systemW, totalHeight: height)
      let trunkTop = (height - batteryT - systemT - Self.trunkGap) / 2
      let batteryY = Self.edgeInset + Self.secondaryChipHeight / 2 + 2
      let systemY = height - Self.edgeInset - Self.secondaryChipHeight / 2 - 2
      var battery = batteryNode(
        symbol: "battery.100percent.bolt",
        x: rightX,
        centerY: batteryY,
        height: height,
        resting: false
      )
      var system = systemNode(
        watts: systemW,
        x: rightX,
        centerY: systemY,
        height: height,
        chipHeight: Self.secondaryChipHeight
      )
      pushApart(&battery, &system, in: height)
      return (
        [plugNode(ratedW: ratedW, liveW: adapterW, x: leftX, centerY: height / 2, height: height), battery, system],
        [
          FlowRibbon(
            id: "adapter-battery", watts: batteryW, palette: .adapterBattery,
            start: CGPoint(x: ribbonStartX, y: trunkTop + batteryT / 2),
            startThickness: batteryT,
            end: CGPoint(x: ribbonEndX, y: battery.frame.midY),
            endThickness: batteryT
          ),
          FlowRibbon(
            id: "adapter-system", watts: systemW, palette: .adapterSystem,
            start: CGPoint(x: ribbonStartX, y: trunkTop + batteryT + Self.trunkGap + systemT / 2),
            startThickness: systemT,
            end: CGPoint(x: ribbonEndX, y: system.frame.midY),
            endThickness: systemT
          ),
        ],
        nil
      )

    case .directSupply(let systemW, let ratedW):
      // Place the active AC -> System stream in the lower-middle band and show the resting
      // Battery node softly parked at top-right with a dashed bypass line so users immediately
      // see that wall power is bypassing the battery cleanly.
      let batteryY = Self.edgeInset + Self.secondaryChipHeight / 2 + 1
      let systemY = height - Self.edgeInset - Self.secondaryChipHeight / 2 - 1
      var battery = batteryNode(
        symbol: isChargeHoldVisible ? "battery.75percent" : "battery.100percent",
        x: rightX,
        centerY: batteryY,
        height: height,
        resting: true
      )
      var system = systemNode(
        watts: systemW,
        x: rightX,
        centerY: systemY,
        height: height,
        chipHeight: Self.secondaryChipHeight
      )
      pushApart(&battery, &system, in: height)
      let plug = plugNode(
        ratedW: ratedW,
        liveW: systemW,
        x: leftX,
        centerY: height / 2,
        height: height
      )
      let bypassLabel = isChargeHoldVisible
        ? L10n.string("Charge Hold")
        : L10n.string("Bypass · 0 W")
      return (
        [plug, battery, system],
        [
          FlowRibbon(
            id: "adapter-system", watts: systemW, palette: .adapterSystem,
            start: CGPoint(x: ribbonStartX, y: plug.frame.midY + 6),
            startThickness: min(28, fullThickness),
            end: CGPoint(x: ribbonEndX, y: system.frame.midY),
            endThickness: min(28, fullThickness)
          )
        ],
        BypassArc(
          start: CGPoint(x: ribbonStartX, y: plug.frame.midY - 12),
          end: CGPoint(x: ribbonEndX, y: battery.frame.midY),
          badgeText: bypassLabel
        )
      )

    case .batteryAssist(let adapterW, let batteryW, let systemW, let ratedW):
      let (adapterT, batteryT) = bandThicknesses(adapterW, batteryW, totalHeight: height)
      let trunkTop = (height - adapterT - batteryT - Self.trunkGap) / 2
      let adapterY = Self.edgeInset + Self.secondaryChipHeight / 2 + 2
      let batteryY = height - Self.edgeInset - Self.secondaryChipHeight / 2 - 2
      var plug = plugNode(
        ratedW: ratedW,
        liveW: adapterW,
        x: leftX,
        centerY: adapterY,
        height: height,
        chipHeight: Self.secondaryChipHeight
      )
      var battery = batteryNode(
        symbol: "battery.50percent",
        x: leftX,
        centerY: batteryY,
        height: height,
        resting: false
      )
      pushApart(&plug, &battery, in: height)
      let system = systemNode(
        watts: systemW,
        x: rightX,
        centerY: height / 2,
        height: height,
        chipHeight: Self.primaryChipHeight
      )
      return (
        [plug, battery, system],
        [
          FlowRibbon(
            id: "adapter-system", watts: adapterW, palette: .adapterSystem,
            start: CGPoint(x: ribbonStartX, y: plug.frame.midY),
            startThickness: adapterT,
            end: CGPoint(x: ribbonEndX, y: trunkTop + adapterT / 2),
            endThickness: adapterT
          ),
          FlowRibbon(
            id: "battery-system", watts: batteryW, palette: .batteryAssist,
            start: CGPoint(x: ribbonStartX, y: battery.frame.midY),
            startThickness: batteryT,
            end: CGPoint(x: ribbonEndX, y: trunkTop + adapterT + Self.trunkGap + batteryT / 2),
            endThickness: batteryT
          ),
        ],
        nil
      )

    case .onBattery(let dischargeW):
      let battery = batteryNode(
        symbol: batterySymbol(for: batteryPercentage),
        x: leftX,
        centerY: height / 2,
        height: height,
        resting: false,
        chipHeight: Self.primaryChipHeight
      )
      let system = systemNode(
        watts: dischargeW,
        x: rightX,
        centerY: height / 2,
        height: height,
        chipHeight: Self.primaryChipHeight
      )
      return (
        [battery, system],
        [
          FlowRibbon(
            id: "battery-system", watts: dischargeW, palette: .batterySystem,
            start: CGPoint(x: ribbonStartX, y: height / 2),
            startThickness: fullThickness,
            end: CGPoint(x: ribbonEndX, y: height / 2),
            endThickness: fullThickness
          )
        ],
        nil
      )
    }
  }

  private func chipFrame(x: CGFloat, centerY: CGFloat, chipHeight: CGFloat, in height: CGFloat) -> CGRect {
    let y = min(max(centerY - chipHeight / 2, Self.edgeInset), height - chipHeight - Self.edgeInset)
    return CGRect(x: x, y: y, width: Self.nodeWidth, height: chipHeight)
  }

  private func pushApart(_ top: inout FlowNode, _ bottom: inout FlowNode, in height: CGFloat) {
    let overlap = top.frame.maxY + Self.chipGap - bottom.frame.minY
    guard overlap > 0 else { return }
    let drop = min(overlap - min(overlap / 2, top.frame.minY - Self.edgeInset), height - Self.edgeInset - bottom.frame.maxY)
    bottom.frame.origin.y += max(0, drop)
    top.frame.origin.y -= min(max(0, overlap - max(0, drop)), max(0, top.frame.minY - Self.edgeInset))
  }

  private func plugNode(
    ratedW: Int?,
    liveW: Double,
    x: CGFloat,
    centerY: CGFloat,
    height: CGFloat,
    chipHeight: CGFloat = primaryChipHeight
  ) -> FlowNode {
    let valueText = ratedW.map { "\($0)W" } ?? String(format: "%.0fW", liveW)
    return FlowNode(
      id: "plug",
      role: .adapter,
      symbol: "powerplug.fill",
      label: L10n.string("Adapter"),
      value: valueText,
      badge: nil,
      title: L10n.string("Adapter"),
      frame: chipFrame(x: x, centerY: centerY, chipHeight: chipHeight, in: height)
    )
  }

  private func batteryNode(
    symbol: String,
    x: CGFloat,
    centerY: CGFloat,
    height: CGFloat,
    resting: Bool,
    chipHeight: CGFloat = secondaryChipHeight
  ) -> FlowNode {
    let valueText = batteryPercentage.map { "\($0)%" }
    let badge = isChargeHoldVisible ? "shield.fill" : nil
    return FlowNode(
      id: "battery",
      role: .battery(resting: resting),
      symbol: symbol,
      label: L10n.string("Battery"),
      value: valueText,
      badge: badge,
      title: L10n.string("Battery"),
      frame: chipFrame(x: x, centerY: centerY, chipHeight: chipHeight, in: height)
    )
  }

  private func systemNode(
    watts: Double,
    x: CGFloat,
    centerY: CGFloat,
    height: CGFloat,
    chipHeight: CGFloat
  ) -> FlowNode {
    let valueText: String
    if watts < 0.05 {
      valueText = "—"
    } else if watts < 10 {
      valueText = String(format: "%.1fW", watts)
    } else {
      valueText = String(format: "%.0fW", watts)
    }
    return FlowNode(
      id: "system",
      role: .system,
      symbol: "laptopcomputer",
      label: L10n.string("System"),
      value: valueText,
      badge: nil,
      title: L10n.string("System"),
      frame: chipFrame(x: x, centerY: centerY, chipHeight: chipHeight, in: height)
    )
  }

  private func batterySymbol(for percentage: Int?) -> String {
    guard let percentage else { return "battery.75percent" }
    switch percentage {
    case 85...: return "battery.100percent"
    case 60..<85: return "battery.75percent"
    case 35..<60: return "battery.50percent"
    case 15..<35: return "battery.25percent"
    default: return "battery.0percent"
    }
  }

  private func bandThicknesses(
    _ firstWatts: Double, _ secondWatts: Double, totalHeight: CGFloat
  ) -> (CGFloat, CGFloat) {
    let usable = min(52, (totalHeight - 2 * Self.edgeInset - Self.trunkGap) * Self.bandBudget * 0.65)
    let sum = max(firstWatts + secondWatts, .leastNonzeroMagnitude)
    let proportional = usable * CGFloat(firstWatts / sum)
    let first = min(
      max(proportional, Self.minimumRibbonThickness),
      max(Self.minimumRibbonThickness, usable - Self.minimumRibbonThickness)
    )
    return (first, max(Self.minimumRibbonThickness, usable - first))
  }

  // MARK: - Gradients & Cubic Bezier Geometry

  private static func ribbonGradient(for palette: RibbonPalette) -> LinearGradient {
    LinearGradient(
      stops: [
        .init(color: palette.startColor.opacity(0.28), location: 0.0),
        .init(color: palette.startColor.opacity(0.86), location: 0.28),
        .init(color: palette.endColor.opacity(0.92), location: 0.56),
        .init(color: palette.endColor.opacity(0.42), location: 1.0),
      ],
      startPoint: .leading,
      endPoint: .trailing
    )
  }

  private static func haloGradient(for palette: RibbonPalette) -> LinearGradient {
    LinearGradient(
      colors: [palette.startColor.opacity(0.45), palette.endColor.opacity(0.45)],
      startPoint: .leading,
      endPoint: .trailing
    )
  }

  private static func shimmer(phase: Double, palette: RibbonPalette) -> LinearGradient {
    let strength = 0.62 * pow(sin(.pi * phase), 2)
    let center = min(max(phase, 0.001), 0.999)
    return LinearGradient(
      stops: [
        .init(color: .clear, location: max(0, center - 0.14)),
        .init(color: palette.coreGlow.opacity(strength), location: center),
        .init(color: .clear, location: min(1, center + 0.14)),
      ],
      startPoint: .leading,
      endPoint: .trailing
    )
  }

  private static func cubicPoint(t: Double, start: CGPoint, end: CGPoint) -> CGPoint {
    let u = 1.0 - t
    let midX = (start.x + end.x) / 2
    let p0 = start
    let p1 = CGPoint(x: midX, y: start.y)
    let p2 = CGPoint(x: midX, y: end.y)
    let p3 = end
    let x =
      u * u * u * p0.x
      + 3 * u * u * t * p1.x
      + 3 * u * t * t * p2.x
      + t * t * t * p3.x
    let y =
      u * u * u * p0.y
      + 3 * u * u * t * p1.y
      + 3 * u * t * t * p2.y
      + t * t * t * p3.y
    return CGPoint(x: x, y: y)
  }

  // MARK: - Accessibility

  private var accessibilitySummary: String {
    func watts(_ value: Double) -> String { String(format: "%.1f W", value) }
    switch state {
    case .charging(_, let batteryW, let systemW, _):
      return L10n.format(
        "Adapter supplying %1$@ to the system and %2$@ to the battery",
        watts(systemW), watts(batteryW)
      )
    case .directSupply(let systemW, _):
      return L10n.format("Adapter supplying %1$@ to the system", watts(systemW))
    case .batteryAssist(let adapterW, let batteryW, let systemW, _):
      return L10n.format(
        "System drawing %1$@, %2$@ from the adapter and %3$@ from the battery",
        watts(systemW), watts(adapterW), watts(batteryW)
      )
    case .onBattery(let dischargeW):
      return L10n.format("Battery supplying %1$@ to the system", watts(dischargeW))
    }
  }
}

private struct RibbonShape: Shape {
  var startX: CGFloat
  var endX: CGFloat
  var startY: CGFloat
  var startThickness: CGFloat
  var endY: CGFloat
  var endThickness: CGFloat

  var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<CGFloat, CGFloat>> {
    get { AnimatablePair(AnimatablePair(startY, startThickness), AnimatablePair(endY, endThickness)) }
    set {
      startY = newValue.first.first
      startThickness = newValue.first.second
      endY = newValue.second.first
      endThickness = newValue.second.second
    }
  }

  func path(in _: CGRect) -> Path {
    let midX = (startX + endX) / 2
    let sourceTop = CGPoint(x: startX, y: startY - startThickness / 2)
    let sourceBottom = CGPoint(x: startX, y: startY + startThickness / 2)
    let sinkTop = CGPoint(x: endX, y: endY - endThickness / 2)
    let sinkBottom = CGPoint(x: endX, y: endY + endThickness / 2)

    var path = Path()
    path.move(to: sourceTop)
    path.addCurve(
      to: sinkTop,
      control1: CGPoint(x: midX, y: sourceTop.y),
      control2: CGPoint(x: midX, y: sinkTop.y)
    )
    path.addLine(to: sinkBottom)
    path.addCurve(
      to: sourceBottom,
      control1: CGPoint(x: midX, y: sinkBottom.y),
      control2: CGPoint(x: midX, y: sourceBottom.y)
    )
    path.closeSubpath()
    return path
  }
}

private struct RibbonEdgeShape: Shape {
  var startX: CGFloat
  var endX: CGFloat
  var startY: CGFloat
  var endY: CGFloat

  func path(in _: CGRect) -> Path {
    let midX = (startX + endX) / 2
    var path = Path()
    path.move(to: CGPoint(x: startX, y: startY))
    path.addCurve(
      to: CGPoint(x: endX, y: endY),
      control1: CGPoint(x: midX, y: startY),
      control2: CGPoint(x: midX, y: endY)
    )
    return path
  }
}
