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
    case .matte: return Color(red: 0.08, green: 0.09, blue: 0.11)
    case .bright: return Color(red: 0.96, green: 0.965, blue: 0.975)
    }
  }

  var isLightSurface: Bool { self == .bright }

  var swatchColor: Color {
    switch self {
    case .obsidian: return Color(white: 0.06)
    case .matte: return Color(red: 0.22, green: 0.24, blue: 0.28)
    case .bright: return Color(white: 0.93)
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

/// Minimalist Apple-inspired full-screen cleaning overlay.
///
/// Keeps the cleaning canvas pure and unobstructed (no heavy boxed card), fades softly
/// while wiping so smudges remain clearly visible, and guarantees that tapping the
/// minimized bottom capsule always restores the full overlay rather than exiting.
struct CleaningOverlayView: View {
  @ObservedObject var controller: CleaningModeController

  @State private var pointerHoldProgress: Double = 0
  @State private var activePointerSource: CleaningHoldSource = .none
  @State private var pointerProgressTimer: Timer?

  private var surface: CleaningSurfaceStyle { controller.surfaceStyle }
  private var primaryInk: Color { surface.isLightSurface ? Color(white: 0.10) : Color.white }
  private var secondaryInk: Color {
    surface.isLightSurface ? Color(white: 0.38) : Color.white.opacity(0.55)
  }
  private var tertiaryInk: Color {
    surface.isLightSurface ? Color(white: 0.55) : Color.white.opacity(0.32)
  }
  private var pillFill: Color {
    surface.isLightSurface
      ? Color.white.opacity(0.86)
      : Color(white: 0.11).opacity(0.84)
  }
  private var pillStroke: Color {
    surface.isLightSurface ? Color.black.opacity(0.10) : Color.white.opacity(0.12)
  }
  private var accentTint: Color {
    if activeHoldSource != .none {
      return Color(red: 0.98, green: 0.42, blue: 0.34)
    }
    return controller.isCountdownPaused
      ? Color(red: 0.20, green: 0.78, blue: 0.74)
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

  var body: some View {
    ZStack {
      // Pure uninterrupted canvas — long-press empty space for 3s also acts as fail-safe exit.
      surface.backgroundColor
        .ignoresSafeArea()
        .contentShape(Rectangle())
        .gesture(canvasLongHoldGesture)
        .animation(.easeInOut(duration: 0.22), value: surface)

      // Centerpiece: shown when not minimized, OR momentarily while holding Esc/screen to release.
      if !controller.isHUDMinimized || activeHoldSource == .escapeKey || activeHoldSource == .screenHold {
        minimalistCenterRing
          .opacity(centerRingOpacity)
          .animation(.easeInOut(duration: 0.22), value: centerRingOpacity)
          .allowsHitTesting(false)
          .transition(.opacity.combined(with: .scale(scale: 0.96)))
      }

      // Bottom control bar — always cleanly layered above the canvas gesture.
      VStack {
        Spacer()
        if controller.isHUDMinimized {
          minimizedRestorePill
            .transition(.opacity.combined(with: .move(edge: .bottom)))
        } else {
          minimalistBottomDock
            .opacity(controller.isCountdownPaused && activeHoldSource == .none ? 0.38 : 0.96)
            .animation(.easeInOut(duration: 0.22), value: controller.isCountdownPaused)
            .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
      }
      .padding(.bottom, 36)
    }
    .animation(.easeInOut(duration: 0.20), value: controller.isHUDMinimized)
    .onDisappear {
      cancelPointerHold()
    }
  }

  private var centerRingOpacity: Double {
    if activeHoldSource != .none { return 1.0 }
    return controller.isCountdownPaused ? 0.26 : 0.92
  }

  // MARK: - Minimalist Center Dial (No Box / No Chrome)

  private var minimalistCenterRing: some View {
    let isHolding = activeHoldSource != .none
    let progress = isHolding ? activeHoldProgress : remainingTimeFraction

    return VStack(spacing: 14) {
      ZStack {
        Circle()
          .stroke(primaryInk.opacity(surface.isLightSurface ? 0.08 : 0.09), lineWidth: 2.5)
          .frame(width: 112, height: 112)

        Circle()
          .trim(from: 0, to: max(0.002, progress))
          .stroke(
            accentTint,
            style: StrokeStyle(lineWidth: 2.5, lineCap: .round)
          )
          .rotationEffect(.degrees(-90))
          .frame(width: 112, height: 112)
          .animation(.linear(duration: isHolding ? 0.05 : 0.35), value: progress)

        VStack(spacing: 3) {
          if isHolding {
            let remaining = max(0, holdDurationForActiveSource * (1 - activeHoldProgress))
            Text(String(format: "%.1fs", remaining))
              .font(.system(size: 26, weight: .light, design: .rounded))
              .monospacedDigit()
              .foregroundStyle(accentTint)
            Text(L10n.string("Keep holding"))
              .font(.system(size: 10, weight: .medium))
              .foregroundStyle(secondaryInk)
          } else {
            Text(countdownText)
              .font(.system(size: 27, weight: .light, design: .rounded))
              .monospacedDigit()
              .foregroundStyle(primaryInk)
            Text(
              controller.isCountdownPaused
                ? L10n.string("Wiping · Paused")
                : L10n.string("Keyboard Locked")
            )
            .font(.system(size: 9.5, weight: .medium))
            .foregroundStyle(secondaryInk)
          }
        }
      }

      if !isHolding {
        Text(L10n.string("Hold Esc for 3 seconds to exit"))
          .font(.system(size: 11, weight: .regular))
          .foregroundStyle(tertiaryInk)
      }
    }
  }

  // MARK: - Slim Bottom Floating Dock

  private var minimalistBottomDock: some View {
    let isPillHolding = activePointerSource == .exitPill
    let fillFraction = isPillHolding ? pointerHoldProgress : 0

    return HStack(spacing: 12) {
      // Three pure surface dots — no text clutter
      HStack(spacing: 7) {
        ForEach(CleaningSurfaceStyle.allCases) { style in
          Button {
            controller.setSurfaceStyle(style)
          } label: {
            Circle()
              .fill(style.swatchColor)
              .frame(width: 14, height: 14)
              .overlay(
                Circle()
                  .strokeBorder(
                    style == surface ? accentTint : primaryInk.opacity(0.28),
                    lineWidth: style == surface ? 2 : 0.9
                  )
              )
              .padding(3)
              .contentShape(Circle())
          }
          .buttonStyle(.plain)
          .help(style.title)
        }
      }

      dockDivider

      // Minimize to unobstructed canvas
      Button {
        cancelPointerHold()
        controller.setHUDMinimized(true)
      } label: {
        Image(systemName: "eye.slash")
          .font(.system(size: 11.5, weight: .medium))
          .foregroundStyle(secondaryInk)
          .frame(width: 26, height: 26)
          .contentShape(Circle())
      }
      .buttonStyle(.plain)
      .help(L10n.string("Minimize Cleaning Overlay"))

      dockDivider

      // Deliberate 1.5s hold-to-exit capsule
      ZStack(alignment: .leading) {
        Capsule(style: .continuous)
          .fill(primaryInk.opacity(surface.isLightSurface ? 0.06 : 0.09))

        GeometryReader { proxy in
          Capsule(style: .continuous)
            .fill(accentTint.opacity(surface.isLightSurface ? 0.28 : 0.42))
            .frame(width: proxy.size.width * fillFraction)
            .animation(.linear(duration: 0.05), value: fillFraction)
        }

        HStack(spacing: 5) {
          Image(systemName: isPillHolding ? "lock.open.fill" : "xmark")
            .font(.system(size: 10, weight: .semibold))
          Text(
            isPillHolding
              ? L10n.string("Releasing…")
              : L10n.string("Hold to Exit")
          )
          .font(.system(size: 11.5, weight: .medium))
          .lineLimit(1)
        }
        .foregroundStyle(isPillHolding ? accentTint : primaryInk)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
      .frame(width: 110, height: 28)
      .clipShape(Capsule(style: .continuous))
      .contentShape(Capsule(style: .continuous))
      .highPriorityGesture(exitPillHoldGesture)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 8)
    .background(
      Capsule(style: .continuous)
        .fill(pillFill)
        .overlay(Capsule(style: .continuous).strokeBorder(pillStroke, lineWidth: 0.8))
        .shadow(color: .black.opacity(surface.isLightSurface ? 0.10 : 0.45), radius: 18, y: 6)
    )
  }

  private var dockDivider: some View {
    Rectangle()
      .fill(primaryInk.opacity(0.14))
      .frame(width: 1, height: 14)
  }

  // MARK: - Minimized Restore Pill (Tap Anywhere Restores, Never Exits)

  private var minimizedRestorePill: some View {
    Button {
      cancelPointerHold()
      controller.setHUDMinimized(false)
    } label: {
      HStack(spacing: 8) {
        Circle()
          .fill(accentTint)
          .frame(width: 5.5, height: 5.5)
        Text(countdownText)
          .font(.system(size: 11.5, weight: .medium, design: .rounded))
          .monospacedDigit()
          .foregroundStyle(primaryInk)
        Text("·")
          .foregroundStyle(tertiaryInk)
        HStack(spacing: 4) {
          Image(systemName: "arrow.up.left.and.arrow.down.right")
            .font(.system(size: 9.5, weight: .semibold))
          Text(L10n.string("Expand"))
            .font(.system(size: 11, weight: .medium))
        }
        .foregroundStyle(secondaryInk)
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 8)
      .background(
        Capsule(style: .continuous)
          .fill(pillFill)
          .overlay(Capsule(style: .continuous).strokeBorder(pillStroke, lineWidth: 0.8))
      )
      .contentShape(Capsule(style: .continuous))
    }
    .buttonStyle(.plain)
    .highPriorityGesture(
      TapGesture().onEnded {
        cancelPointerHold()
        controller.setHUDMinimized(false)
      }
    )
    .opacity(0.72)
    .help(L10n.string("Show Cleaning Overlay"))
  }

  // MARK: - Hold Gestures

  private var canvasLongHoldGesture: some Gesture {
    DragGesture(minimumDistance: 0)
      .onChanged { value in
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
    activePointerSource = .none
    pointerHoldProgress = 0
  }

  private var countdownText: String {
    String(format: "%02d:%02d", controller.secondsRemaining / 60, controller.secondsRemaining % 60)
  }
}
