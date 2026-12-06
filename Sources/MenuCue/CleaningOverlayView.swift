import AppKit
import SwiftUI

enum CleaningSurfaceStyle: String, CaseIterable, Identifiable, Sendable {
  case obsidian
  case matte
  case bright

  var id: String { rawValue }

  var title: String {
    switch self {
    case .obsidian: return L10n.string("Black")
    case .matte: return L10n.string("Matte")
    case .bright: return L10n.string("White")
    }
  }

  var backgroundColor: Color {
    switch self {
    case .obsidian: return .black
    case .matte: return Color(red: 0.085, green: 0.095, blue: 0.115)
    case .bright: return Color(red: 0.95, green: 0.955, blue: 0.965)
    }
  }

  var isLightSurface: Bool { self == .bright }

  var swatchColor: Color {
    switch self {
    case .obsidian: return Color(white: 0.06)
    case .matte: return Color(red: 0.19, green: 0.21, blue: 0.25)
    case .bright: return Color(white: 0.92)
    }
  }
}

enum CleaningHoldSource: Equatable, Sendable {
  case none
  case escapeKey
  case screenHold
  case exitPill
}

/// Deterministic hold-to-exit accumulator shared by physical Esc polling and pointer holds.
struct CleaningHoldTracker: Equatable, Sendable {
  private(set) var startedAt: Date?
  private(set) var progress: Double = 0
  let requiredDuration: TimeInterval

  init(requiredDuration: TimeInterval) {
    self.requiredDuration = max(0.1, requiredDuration)
  }

  /// Advances or resets the hold. Returns `true` the instant the required duration is met.
  @discardableResult
  mutating func update(isHeld: Bool, at now: Date) -> Bool {
    guard isHeld else {
      reset()
      return false
    }
    if startedAt == nil {
      startedAt = now
      progress = 0
      return false
    }
    let elapsed = max(0, now.timeIntervalSince(startedAt!))
    progress = min(1, elapsed / requiredDuration)
    return elapsed >= requiredDuration
  }

  mutating func reset() {
    startedAt = nil
    progress = 0
  }
}

struct CleaningOverlayView: View {
  @ObservedObject var controller: CleaningModeController

  @State private var screenPressStart: Date?
  @State private var pillPressStart: Date?
  @State private var pointerHoldProgress: Double = 0
  @State private var activePointerSource: CleaningHoldSource = .none
  @State private var pointerProgressTimer: Timer?

  private var surface: CleaningSurfaceStyle { controller.surfaceStyle }
  private var primaryInk: Color { surface.isLightSurface ? Color(white: 0.10) : Color.white }
  private var secondaryInk: Color {
    surface.isLightSurface ? Color(white: 0.36) : Color.white.opacity(0.62)
  }
  private var tertiaryInk: Color {
    surface.isLightSurface ? Color(white: 0.50) : Color.white.opacity(0.42)
  }
  private var cardFill: Color {
    surface.isLightSurface
      ? Color.white.opacity(0.86)
      : Color(red: 0.06, green: 0.065, blue: 0.08).opacity(0.88)
  }
  private var cardStroke: Color {
    surface.isLightSurface ? Color.black.opacity(0.10) : Color.white.opacity(0.11)
  }
  private var accentTint: Color {
    if activeHoldSource != .none {
      return Color(red: 0.98, green: 0.45, blue: 0.36)
    }
    return controller.isCountdownPaused
      ? Color(red: 0.22, green: 0.78, blue: 0.74)
      : Color(red: 0.35, green: 0.65, blue: 1.0)
  }

  private var activeHoldSource: CleaningHoldSource {
    if controller.escapeHoldProgress > 0 { return .escapeKey }
    return activePointerSource
  }

  private var activeHoldProgress: Double {
    max(controller.escapeHoldProgress, pointerHoldProgress)
  }

  private var holdDurationForActiveSource: TimeInterval {
    switch activeHoldSource {
    case .exitPill: return CleaningModePolicy.exitButtonHoldSeconds
    case .escapeKey, .screenHold, .none: return CleaningModePolicy.escapeHoldDurationSeconds
    }
  }

  private var remainingTimeFraction: Double {
    guard CleaningModePolicy.durationSeconds > 0 else { return 0 }
    return min(1, max(0, Double(controller.secondsRemaining) / Double(CleaningModePolicy.durationSeconds)))
  }

  private var hudOpacity: Double {
    if activeHoldSource != .none { return 1.0 }
    if controller.isHUDMinimized { return 0.32 }
    return controller.isCountdownPaused ? 0.42 : 1.0
  }

  var body: some View {
    ZStack {
      surface.backgroundColor
        .ignoresSafeArea()
        .contentShape(Rectangle())
        .gesture(canvasLongHoldGesture)
        .animation(.easeInOut(duration: 0.22), value: surface)

      if controller.isHUDMinimized && activeHoldSource == .none {
        minimizedHUD
          .transition(.opacity.combined(with: .scale(scale: 0.94)))
      } else {
        mainHUDCard
          .opacity(hudOpacity)
          .animation(.easeInOut(duration: 0.25), value: hudOpacity)
          .transition(.opacity.combined(with: .scale(scale: 0.96)))
      }
    }
    .animation(.easeInOut(duration: 0.2), value: controller.isHUDMinimized)
    .onDisappear {
      cancelPointerHold()
    }
  }

  // MARK: - Main Obsidian Card

  private var mainHUDCard: some View {
    VStack(spacing: 20) {
      headerRow

      progressDial

      exitHoldButton

      bottomControlBar
    }
    .padding(.horizontal, 24)
    .padding(.vertical, 22)
    .frame(width: 328)
    .background(
      RoundedRectangle(cornerRadius: 24, style: .continuous)
        .fill(cardFill)
        .shadow(
          color: surface.isLightSurface ? .black.opacity(0.10) : .black.opacity(0.55),
          radius: 36,
          y: 16
        )
    )
    .overlay(
      RoundedRectangle(cornerRadius: 24, style: .continuous)
        .strokeBorder(cardStroke, lineWidth: 1)
    )
  }

  private var headerRow: some View {
    HStack(spacing: 8) {
      HStack(spacing: 6) {
        Image(systemName: "lock.fill")
          .font(.system(size: 10.5, weight: .semibold))
          .foregroundStyle(accentTint)
        Text(L10n.string("Cleaning Mode"))
          .font(.system(size: 13, weight: .semibold))
          .foregroundStyle(primaryInk)
      }

      Spacer(minLength: 8)

      HStack(spacing: 5) {
        Circle()
          .fill(accentTint)
          .frame(width: 6.5, height: 6.5)
        Text(statusBadgeText)
          .font(.system(size: 10.5, weight: .medium))
          .foregroundStyle(secondaryInk)
      }
      .padding(.horizontal, 9)
      .padding(.vertical, 4)
      .background(
        Capsule(style: .continuous)
          .fill(primaryInk.opacity(surface.isLightSurface ? 0.06 : 0.08))
      )
    }
  }

  private var statusBadgeText: String {
    if activeHoldSource != .none {
      return L10n.string("Releasing…")
    }
    if controller.isCountdownPaused {
      return L10n.string("Wiping · Paused")
    }
    return L10n.string("Keyboard Locked")
  }

  private var progressDial: some View {
    let isHolding = activeHoldSource != .none
    let ringProgress = isHolding ? activeHoldProgress : remainingTimeFraction

    return ZStack {
      Circle()
        .stroke(primaryInk.opacity(surface.isLightSurface ? 0.08 : 0.10), lineWidth: 5)
        .frame(width: 126, height: 126)

      Circle()
        .trim(from: 0, to: max(0.001, ringProgress))
        .stroke(
          accentTint,
          style: StrokeStyle(lineWidth: 5, lineCap: .round)
        )
        .rotationEffect(.degrees(-90))
        .frame(width: 126, height: 126)
        .animation(.linear(duration: isHolding ? 0.06 : 0.35), value: ringProgress)

      VStack(spacing: 4) {
        if isHolding {
          let remaining = max(0, holdDurationForActiveSource * (1 - activeHoldProgress))
          Text(String(format: "%.1fs", remaining))
            .font(.system(size: 28, weight: .semibold, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(accentTint)
          Text(L10n.string("Keep holding"))
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(secondaryInk)
        } else {
          Text(countdownText)
            .font(.system(size: 30, weight: .semibold, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(primaryInk)
          Text(
            controller.isCountdownPaused
              ? L10n.string("Wiping detected; countdown paused.")
              : L10n.string("Auto-exit timer")
          )
          .font(.system(size: 10, weight: .medium))
          .foregroundStyle(secondaryInk)
          .lineLimit(1)
          .minimumScaleFactor(0.75)
          .frame(maxWidth: 102)
        }
      }
    }
    .padding(.vertical, 2)
  }

  /// Deliberate 1.5 s press-and-hold exit pill so a microfiber cloth wiping across the
  /// trackpad cannot accidentally dismiss Cleaning Mode with a stray tap.
  private var exitHoldButton: some View {
    let isPillHolding = activePointerSource == .exitPill
    let fillFraction = isPillHolding ? pointerHoldProgress : 0

    return VStack(spacing: 8) {
      GeometryReader { proxy in
        ZStack(alignment: .leading) {
          RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(primaryInk.opacity(surface.isLightSurface ? 0.07 : 0.10))

          RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(accentTint.opacity(surface.isLightSurface ? 0.25 : 0.38))
            .frame(width: proxy.size.width * fillFraction)
            .animation(.linear(duration: 0.05), value: fillFraction)

          HStack(spacing: 7) {
            Image(systemName: isPillHolding ? "lock.open.fill" : "power")
              .font(.system(size: 12, weight: .semibold))
            Text(
              isPillHolding
                ? L10n.string("Keep holding to exit…")
                : L10n.string("Hold to Exit Cleaning Mode")
            )
            .font(.system(size: 12.5, weight: .semibold))
          }
          .foregroundStyle(isPillHolding ? accentTint : primaryInk)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .overlay(
          RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(
              isPillHolding ? accentTint.opacity(0.6) : cardStroke,
              lineWidth: 1
            )
        )
      }
      .frame(height: 38)
      .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
      .gesture(exitPillHoldGesture)

      Text(L10n.string("Hold Esc or press and hold the screen for 3 seconds to exit."))
        .font(.system(size: 10.5))
        .foregroundStyle(tertiaryInk)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  private var bottomControlBar: some View {
    HStack(spacing: 10) {
      HStack(spacing: 6) {
        ForEach(CleaningSurfaceStyle.allCases) { style in
          Button {
            controller.setSurfaceStyle(style)
          } label: {
            HStack(spacing: 4) {
              Circle()
                .fill(style.swatchColor)
                .frame(width: 11, height: 11)
                .overlay(
                  Circle()
                    .strokeBorder(
                      style == surface ? accentTint : primaryInk.opacity(0.28),
                      lineWidth: style == surface ? 1.8 : 0.8
                    )
                )
              Text(style.title)
                .font(.system(size: 10.5, weight: style == surface ? .semibold : .medium))
                .foregroundStyle(style == surface ? primaryInk : secondaryInk)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
              Capsule(style: .continuous)
                .fill(
                  style == surface
                    ? primaryInk.opacity(surface.isLightSurface ? 0.09 : 0.12)
                    : Color.clear
                )
            )
          }
          .buttonStyle(.plain)
        }
      }

      Spacer(minLength: 4)

      Button {
        controller.toggleHUDMinimized()
      } label: {
        Image(systemName: "eye.slash")
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(secondaryInk)
          .frame(width: 28, height: 26)
          .background(
            Capsule(style: .continuous)
              .fill(primaryInk.opacity(surface.isLightSurface ? 0.06 : 0.08))
          )
      }
      .buttonStyle(.plain)
      .help(L10n.string("Minimize Cleaning Overlay"))
    }
    .padding(.top, 2)
  }

  // MARK: - Minimized Ghost Pill

  private var minimizedHUD: some View {
    VStack {
      Spacer()
      HStack(spacing: 10) {
        Circle()
          .fill(accentTint)
          .frame(width: 6, height: 6)
        Text(L10n.string("Cleaning Mode"))
          .font(.system(size: 11.5, weight: .semibold))
          .foregroundStyle(primaryInk)
        Text(countdownText)
          .font(.system(size: 11.5, weight: .medium, design: .rounded))
          .monospacedDigit()
          .foregroundStyle(secondaryInk)
        Divider()
          .frame(height: 12)
        Button {
          controller.toggleHUDMinimized()
        } label: {
          Image(systemName: "eye")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(secondaryInk)
        }
        .buttonStyle(.plain)
        .help(L10n.string("Show Cleaning Overlay"))
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 8)
      .background(
        Capsule(style: .continuous)
          .fill(cardFill)
          .overlay(Capsule(style: .continuous).strokeBorder(cardStroke, lineWidth: 1))
      )
      .opacity(hudOpacity)
      .padding(.bottom, 34)
    }
  }

  // MARK: - Hold Gestures (Zero Accidental Tap Dismissal)

  private var canvasLongHoldGesture: some Gesture {
    DragGesture(minimumDistance: 0)
      .onChanged { value in
        // Moving more than 18 pt means wiping, not a deliberate stationary hold.
        let distance = hypot(value.translation.width, value.translation.height)
        if distance > 18 {
          if activePointerSource == .screenHold {
            cancelPointerHold()
          }
          return
        }
        if activePointerSource == .none {
          beginPointerHold(source: .screenHold, duration: CleaningModePolicy.escapeHoldDurationSeconds)
        }
      }
      .onEnded { _ in
        if activePointerSource == .screenHold {
          cancelPointerHold()
        }
      }
  }

  private var exitPillHoldGesture: some Gesture {
    DragGesture(minimumDistance: 0)
      .onChanged { value in
        let distance = hypot(value.translation.width, value.translation.height)
        if distance > 28 {
          if activePointerSource == .exitPill {
            cancelPointerHold()
          }
          return
        }
        if activePointerSource != .exitPill {
          beginPointerHold(source: .exitPill, duration: CleaningModePolicy.exitButtonHoldSeconds)
        }
      }
      .onEnded { _ in
        if activePointerSource == .exitPill {
          cancelPointerHold()
        }
      }
  }

  private func beginPointerHold(source: CleaningHoldSource, duration: TimeInterval) {
    cancelPointerHold()
    let start = Date()
    activePointerSource = source
    if source == .exitPill {
      pillPressStart = start
    } else {
      screenPressStart = start
    }
    pointerHoldProgress = 0.01

    let timer = Timer(timeInterval: 0.04, repeats: true) { _ in
      let elapsed = Date().timeIntervalSince(start)
      let fraction = min(1, elapsed / duration)
      pointerHoldProgress = fraction
      if elapsed >= duration {
        cancelPointerHold()
        MenuCueHaptics.performAlignment()
        controller.stop()
      }
    }
    timer.tolerance = 0.01
    RunLoop.main.add(timer, forMode: .common)
    pointerProgressTimer = timer
  }

  private func cancelPointerHold() {
    pointerProgressTimer?.invalidate()
    pointerProgressTimer = nil
    screenPressStart = nil
    pillPressStart = nil
    activePointerSource = .none
    pointerHoldProgress = 0
  }

  private var countdownText: String {
    String(format: "%02d:%02d", controller.secondsRemaining / 60, controller.secondsRemaining % 60)
  }
}
