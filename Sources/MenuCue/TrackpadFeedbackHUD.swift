import AppKit

/// Where the panel sits on a given screen and how its content scales cleanly for both
/// continuous level readouts and short status/alert toasts. Kept apart from the panel
/// itself because the geometry is pure and testable without conjuring extra displays.
enum TrackpadFeedbackHUDLayout {
  static let panelSize = CGSize(width: 236, height: 64)
  static let levelPanelSize = CGSize(width: 256, height: 66)
  static let minimumToastWidth: CGFloat = 172
  static let maximumToastWidth: CGFloat = 376
  static let singleLineToastHeight: CGFloat = 48
  static let twoLineToastHeight: CGFloat = 62

  /// Matches the radius AppKit gives its own HUD panels; a smaller one reads as a plain
  /// rectangle at this size.
  static let cornerRadius: CGFloat = 17
  static let levelCornerRadius: CGFloat = 20
  static let padding: CGFloat = 16
  static let iconSize: CGFloat = 22

  /// Height above the usable area the panel floats at, in the band the system volume
  /// bezel uses. Measured from `visibleFrame`, so a Dock along the bottom pushes the
  /// panel up with it instead of hiding behind it.
  static let bottomInset: CGFloat = 96

  /// Bottom-centred inside `visibleFrame`, in the same global coordinates AppKit hands
  /// out — a screen left of the main one has a negative origin, and the result follows it
  /// there. `visibleFrame` already excludes the menu bar and the Dock on whichever side
  /// it sits, so no edge needs naming here.
  static func origin(panelSize: CGSize, in visibleFrame: CGRect) -> CGPoint {
    // A panel that cannot fit is pinned to the near corner rather than centred out of
    // view; clamping to a negative span would otherwise put it off-screen.
    let furthestX = max(visibleFrame.minX, visibleFrame.maxX - panelSize.width)
    let furthestY = max(visibleFrame.minY, visibleFrame.maxY - panelSize.height)
    return CGPoint(
      x: min(max(visibleFrame.midX - panelSize.width / 2, visibleFrame.minX), furthestX),
      y: min(max(visibleFrame.minY + bottomInset, visibleFrame.minY), furthestY)
    )
  }

  /// With a level to draw, the readout becomes a labelled bar and the icon takes the left
  /// column. Without one it is a single centred sentence, because there is nothing to
  /// align a column to.
  static func contentFrames(showingLevel: Bool) -> (icon: CGRect, label: CGRect, bar: CGRect) {
    let width = panelSize.width
    let height = panelSize.height
    guard showingLevel else {
      return (
        icon: .zero,
        label: CGRect(x: padding, y: 14, width: width - padding * 2, height: height - 28),
        bar: .zero
      )
    }
    let contentX = padding + iconSize + 12
    let contentWidth = width - contentX - padding
    return (
      icon: CGRect(x: padding, y: (height - iconSize) / 2, width: iconSize, height: iconSize),
      label: CGRect(x: contentX, y: 33, width: contentWidth, height: 18),
      bar: CGRect(x: contentX, y: 21, width: contentWidth, height: 6)
    )
  }

  /// Splits `"亮度 76%"` or `"Built-in Brightness 76%"` into a clean title + trailing
  /// tabular percentage readout so the level HUD can right-align the numeric value.
  static func parseLevelReadout(_ message: String) -> (title: String, value: String?) {
    let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let splitIndex = trimmed.lastIndex(where: \.isWhitespace) else {
      return (trimmed, nil)
    }
    let tail = String(trimmed[trimmed.index(after: splitIndex)...])
    let head = String(trimmed[..<splitIndex]).trimmingCharacters(in: .whitespaces)
    guard !head.isEmpty, tail.hasSuffix("%"), tail.dropLast().allSatisfy(\.isNumber),
      tail.count >= 2
    else {
      return (trimmed, nil)
    }
    return (head, tail)
  }

  /// Computes a sleek adaptive capsule size for a non-level status or warning toast so
  /// Chinese and English messages never truncate with ellipses or leave empty voids.
  static func adaptiveToastSize(
    singleLineTextWidth: CGFloat,
    hasIcon: Bool
  ) -> (size: CGSize, wrapsToTwoLines: Bool) {
    let leadingInset: CGFloat = hasIcon ? 12 : 18
    let iconBadgeWidth: CGFloat = hasIcon ? 28 : 0
    let iconGap: CGFloat = hasIcon ? 10 : 0
    let trailingInset: CGFloat = 18
    let chromeWidth = leadingInset + iconBadgeWidth + iconGap + trailingInset
    let neededWidth = ceil(chromeWidth + singleLineTextWidth + 4)

    if neededWidth <= maximumToastWidth {
      return (
        size: CGSize(
          width: max(minimumToastWidth, neededWidth),
          height: singleLineToastHeight
        ),
        wrapsToTwoLines: false
      )
    }
    return (
      size: CGSize(width: maximumToastWidth, height: twoLineToastHeight),
      wrapsToTwoLines: true
    )
  }

  /// Edge-inclusive screen selection with nearest-screen fallback. AppKit's `CGRect.contains`
  /// is half-open on `maxX`/`maxY`, which misses pointers resting on the right or top edge
  /// of Sidecar or multi-display setups.
  static func screenIndexContainingOrNearest(point: CGPoint, in frames: [CGRect]) -> Int? {
    guard !frames.isEmpty else { return nil }
    if let exact = frames.firstIndex(where: { rect in
      point.x >= rect.minX && point.x <= rect.maxX
        && point.y >= rect.minY && point.y <= rect.maxY
    }) {
      return exact
    }
    var bestIndex = 0
    var bestDistance = CGFloat.greatestFiniteMagnitude
    for (index, rect) in frames.enumerated() {
      let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
      let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
      let distanceSq = dx * dx + dy * dy
      if distanceSq < bestDistance {
        bestDistance = distanceSq
        bestIndex = index
      }
    }
    return bestIndex
  }
}

/// Visual tone for the HUD's icon badge and progress bar.
private enum TrackpadFeedbackTone {
  case brightness
  case volume
  case muted
  case warning
  case error
  case success

  static func resolve(isFailure: Bool, level: Double?, symbolName: String?) -> Self {
    if isFailure {
      if let symbolName, symbolName.contains("trianglebadge") || symbolName.contains("display") {
        return .warning
      }
      return .warning
    }
    if let symbolName {
      if symbolName.contains("sun") { return .brightness }
      if symbolName.contains("slash") { return .muted }
      if symbolName.contains("speaker") { return .volume }
    }
    if let level, level <= 0.001 {
      return .muted
    }
    return level != nil ? .volume : .success
  }

  var badgeTint: NSColor {
    switch self {
    case .brightness: return .systemOrange
    case .volume: return .controlAccentColor
    case .muted: return .secondaryLabelColor
    case .warning: return .systemOrange
    case .error: return .systemRed
    case .success: return .systemGreen
    }
  }

  var barStartColor: NSColor {
    switch self {
    case .brightness: return NSColor(calibratedRed: 0.98, green: 0.67, blue: 0.14, alpha: 1)
    case .volume: return .controlAccentColor
    case .muted: return .secondaryLabelColor
    case .warning: return .systemOrange
    case .error: return .systemRed
    case .success: return .systemGreen
    }
  }

  var barEndColor: NSColor {
    switch self {
    case .brightness: return NSColor(calibratedRed: 1.0, green: 0.84, blue: 0.34, alpha: 1)
    case .volume: return NSColor.controlAccentColor.blended(withFraction: 0.25, of: .white) ?? .controlAccentColor
    case .muted: return .tertiaryLabelColor
    case .warning: return .systemYellow
    case .error: return .systemOrange
    case .success: return .systemTeal
    }
  }
}

/// Hairline specular rim painted around the frosted glass capsule so it lifts cleanly off
/// both dark wallpapers and bright light-mode windows.
private final class TrackpadFeedbackGlassRimView: NSView {
  var cornerRadius: CGFloat = TrackpadFeedbackHUDLayout.levelCornerRadius {
    didSet {
      guard cornerRadius != oldValue else { return }
      needsDisplay = true
    }
  }

  override var isOpaque: Bool { false }

  override func draw(_ dirtyRect: NSRect) {
    let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    let strokeRect = bounds.insetBy(dx: 0.5, dy: 0.5)
    let path = NSBezierPath(
      roundedRect: strokeRect,
      xRadius: max(0, cornerRadius - 0.5),
      yRadius: max(0, cornerRadius - 0.5)
    )
    path.lineWidth = 1.0
    let strokeColor = isDark
      ? NSColor.white.withAlphaComponent(0.18)
      : NSColor.black.withAlphaComponent(0.09)
    strokeColor.setStroke()
    path.stroke()
  }
}

/// Circular tinted disc holding a crisp SF Symbol icon.
private final class TrackpadFeedbackIconBadgeView: NSView {
  private let imageView = NSImageView()
  private var tint: NSColor = .controlAccentColor

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    imageView.imageScaling = .scaleNone
    imageView.alignment = .center
    addSubview(imageView)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  override func layout() {
    super.layout()
    imageView.frame = bounds
  }

  func configure(symbolName: String, tint: NSColor, pointSize: CGFloat) {
    self.tint = tint
    let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
    imageView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
      .withSymbolConfiguration(config)
    imageView.contentTintColor = tint
    needsDisplay = true
  }

  override func draw(_ dirtyRect: NSRect) {
    let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    let disc = NSBezierPath(ovalIn: bounds.insetBy(dx: 0.5, dy: 0.5))
    tint.withAlphaComponent(isDark ? 0.22 : 0.14).setFill()
    disc.fill()
    tint.withAlphaComponent(isDark ? 0.34 : 0.22).setStroke()
    disc.lineWidth = 0.75
    disc.stroke()
  }
}

/// The filled track under the readout. Drawn directly so it can be repainted at 60 Hz
/// without the animation latency `NSProgressIndicator` insists on running between values.
final class TrackpadFeedbackLevelBar: NSView {
  var level: Double = 0 {
    didSet {
      guard level != oldValue else { return }
      needsDisplay = true
    }
  }

  fileprivate var tone: TrackpadFeedbackTone = .volume {
    didSet {
      guard tone != oldValue else { return }
      needsDisplay = true
    }
  }

  override func draw(_ dirtyRect: NSRect) {
    let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    let radius = bounds.height / 2
    NSColor.labelColor.withAlphaComponent(isDark ? 0.16 : 0.11).setFill()
    NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()

    let clamped = CGFloat(min(max(level, 0), 1))
    let filledWidth = bounds.width * clamped
    guard filledWidth > 0 else { return }
    let filled = NSRect(x: 0, y: 0, width: max(filledWidth, bounds.height), height: bounds.height)
    let path = NSBezierPath(roundedRect: filled, xRadius: radius, yRadius: radius)
    if let gradient = NSGradient(starting: tone.barStartColor, ending: tone.barEndColor) {
      gradient.draw(in: path, angle: 0)
    } else {
      tone.barStartColor.setFill()
      path.fill()
    }
  }
}

/// The floating frosted-glass capsule a trackpad gesture uses to report what it just did.
/// Sits bottom-centred on whichever screen the pointer is on, adapts width to long messages
/// without truncation, and separates title + tabular percentage on level adjustments.
final class TrackpadFeedbackHUD {
  static let shared = TrackpadFeedbackHUD()
  private static let visibleDuration: TimeInterval = 1.65
  private static let fadeDuration: TimeInterval = 0.18

  private var panel: NSPanel?
  private var effectView: NSVisualEffectView?
  private var rimView: TrackpadFeedbackGlassRimView?
  private var iconBadge: TrackpadFeedbackIconBadgeView?
  private var label: NSTextField?
  private var valueLabel: NSTextField?
  private var levelBar: TrackpadFeedbackLevelBar?
  private var dismissWorkItem: DispatchWorkItem?
  private var cachedMaskRadius: CGFloat = -1

  deinit {
    dismissWorkItem?.cancel()
    panel?.orderOut(nil)
  }

  /// `level` is 0...1 for an adjustment that landed somewhere on a scale. It gets a slim
  /// glowing capsule bar with split title + right-aligned tabular percentage; status and
  /// alert messages get a compact frosted pill with a semantic icon badge and zero truncation.
  func show(_ message: String, isFailure: Bool, level: Double? = nil, symbolName: String? = nil) {
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      let panel = self.panel ?? self.makePanel()
      guard
        let effectView = self.effectView,
        let rimView = self.rimView,
        let iconBadge = self.iconBadge,
        let label = self.label,
        let valueLabel = self.valueLabel,
        let levelBar = self.levelBar
      else {
        return
      }

      let resolvedSymbol = symbolName ?? (isFailure
        ? "exclamationmark.circle.fill"
        : (level != nil ? "slider.horizontal.3" : "checkmark.circle.fill"))
      let tone = TrackpadFeedbackTone.resolve(
        isFailure: isFailure,
        level: level,
        symbolName: resolvedSymbol
      )

      let targetSize: CGSize
      let targetRadius: CGFloat

      if let level {
        targetSize = TrackpadFeedbackHUDLayout.levelPanelSize
        targetRadius = TrackpadFeedbackHUDLayout.levelCornerRadius

        let parsed = TrackpadFeedbackHUDLayout.parseLevelReadout(message)
        let badgeSize: CGFloat = 34
        let leading: CGFloat = 15
        let trailing: CGFloat = 16
        let contentX = leading + badgeSize + 12
        let contentWidth = targetSize.width - contentX - trailing

        iconBadge.isHidden = false
        iconBadge.frame = CGRect(
          x: leading,
          y: (targetSize.height - badgeSize) / 2,
          width: badgeSize,
          height: badgeSize
        )
        iconBadge.configure(symbolName: resolvedSymbol, tint: tone.badgeTint, pointSize: 15)

        label.font = .systemFont(ofSize: 12.5, weight: .semibold)
        label.textColor = .labelColor
        label.alignment = .left
        label.maximumNumberOfLines = 1
        label.lineBreakMode = .byTruncatingTail
        label.stringValue = parsed.title

        if let percentText = parsed.value {
          valueLabel.isHidden = false
          valueLabel.stringValue = percentText
          let valueWidth: CGFloat = 46
          valueLabel.frame = CGRect(
            x: targetSize.width - trailing - valueWidth,
            y: 36,
            width: valueWidth,
            height: 17
          )
          label.frame = CGRect(
            x: contentX,
            y: 36,
            width: max(40, contentWidth - valueWidth - 6),
            height: 17
          )
        } else {
          valueLabel.isHidden = true
          label.frame = CGRect(x: contentX, y: 36, width: contentWidth, height: 17)
        }

        levelBar.isHidden = false
        levelBar.tone = tone
        levelBar.level = min(max(level, 0), 1)
        levelBar.frame = CGRect(x: contentX, y: 19, width: contentWidth, height: 5)
      } else {
        let font = NSFont.systemFont(ofSize: 13, weight: .medium)
        let measuredSingleLine = ceil((message as NSString).size(withAttributes: [.font: font]).width)
        let toastLayout = TrackpadFeedbackHUDLayout.adaptiveToastSize(
          singleLineTextWidth: measuredSingleLine,
          hasIcon: true
        )
        targetSize = toastLayout.size
        targetRadius = toastLayout.wrapsToTwoLines ? 18 : targetSize.height / 2

        let badgeSize: CGFloat = 28
        let leading: CGFloat = 12
        let trailing: CGFloat = 18
        let contentX = leading + badgeSize + 10
        let contentWidth = targetSize.width - contentX - trailing

        iconBadge.isHidden = false
        iconBadge.frame = CGRect(
          x: leading,
          y: (targetSize.height - badgeSize) / 2,
          width: badgeSize,
          height: badgeSize
        )
        iconBadge.configure(symbolName: resolvedSymbol, tint: tone.badgeTint, pointSize: 13.5)

        label.font = font
        label.textColor = .labelColor
        label.alignment = .left
        label.maximumNumberOfLines = toastLayout.wrapsToTwoLines ? 2 : 1
        label.lineBreakMode = toastLayout.wrapsToTwoLines ? .byWordWrapping : .byTruncatingTail
        label.stringValue = message

        let boundingHeight = label.cell?.cellSize(
          forBounds: NSRect(x: 0, y: 0, width: contentWidth, height: targetSize.height - 12)
        ).height ?? 18
        let clampedHeight = min(targetSize.height - 12, ceil(boundingHeight))
        label.frame = CGRect(
          x: contentX,
          y: floor((targetSize.height - clampedHeight) / 2),
          width: contentWidth,
          height: clampedHeight
        )

        valueLabel.isHidden = true
        levelBar.isHidden = true
      }

      self.applyGeometry(size: targetSize, cornerRadius: targetRadius, panel: panel, effectView: effectView, rimView: rimView)
      self.position(panel)

      // Only the first appearance fades in. A continuous gesture calls this many times a
      // second, and restarting the animation on each one is a strobe.
      if !panel.isVisible {
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
          context.duration = Self.fadeDuration
          panel.animator().alphaValue = 1
        }
      } else {
        panel.alphaValue = 1
        panel.orderFrontRegardless()
      }
      self.scheduleDismiss(panel)
    }
  }

  private func applyGeometry(
    size: CGSize,
    cornerRadius: CGFloat,
    panel: NSPanel,
    effectView: NSVisualEffectView,
    rimView: TrackpadFeedbackGlassRimView
  ) {
    if panel.frame.size != size {
      panel.setContentSize(size)
    }
    let bounds = NSRect(origin: .zero, size: size)
    effectView.frame = bounds
    rimView.frame = bounds
    rimView.cornerRadius = cornerRadius
    effectView.layer?.cornerRadius = cornerRadius

    if abs(cachedMaskRadius - cornerRadius) > 0.25 {
      cachedMaskRadius = cornerRadius
      let maskEdge = cornerRadius * 2 + 1
      let mask = NSImage(
        size: NSSize(width: maskEdge, height: maskEdge),
        flipped: false
      ) { rect in
        NSColor.black.setFill()
        NSBezierPath(roundedRect: rect, xRadius: cornerRadius, yRadius: cornerRadius).fill()
        return true
      }
      mask.capInsets = NSEdgeInsets(
        top: cornerRadius, left: cornerRadius, bottom: cornerRadius, right: cornerRadius
      )
      mask.resizingMode = .stretch
      effectView.maskImage = mask
    }
  }

  private func scheduleDismiss(_ panel: NSPanel) {
    dismissWorkItem?.cancel()
    let workItem = DispatchWorkItem { [weak panel] in
      guard let panel else { return }
      NSAnimationContext.runAnimationGroup { context in
        context.duration = Self.fadeDuration
        panel.animator().alphaValue = 0
      } completionHandler: {
        // A step that arrived while this was fading takes the panel back to full opacity,
        // and must not be hidden by the fade it interrupted.
        if panel.alphaValue == 0 { panel.orderOut(nil) }
      }
    }
    dismissWorkItem = workItem
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.visibleDuration, execute: workItem)
  }

  private func makePanel() -> NSPanel {
    let size = TrackpadFeedbackHUDLayout.levelPanelSize
    let panel = NSPanel(
      contentRect: NSRect(origin: .zero, size: size),
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.level = .statusBar
    panel.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]
    panel.isReleasedWhenClosed = false

    let effectView = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
    effectView.material = .hudWindow
    effectView.blendingMode = .behindWindow
    effectView.state = .active
    effectView.autoresizingMask = [.width, .height]
    effectView.wantsLayer = true
    effectView.layer?.cornerRadius = TrackpadFeedbackHUDLayout.levelCornerRadius
    effectView.layer?.masksToBounds = true
    if #available(macOS 14.0, *) {
      effectView.layer?.cornerCurve = .continuous
    }

    let rimView = TrackpadFeedbackGlassRimView(frame: NSRect(origin: .zero, size: size))
    rimView.autoresizingMask = [.width, .height]
    effectView.addSubview(rimView)

    let iconBadge = TrackpadFeedbackIconBadgeView(frame: .zero)
    effectView.addSubview(iconBadge)

    let label = NSTextField(labelWithString: "")
    label.font = .systemFont(ofSize: 13, weight: .medium)
    label.alignment = .left
    label.maximumNumberOfLines = 1
    label.lineBreakMode = .byTruncatingTail
    effectView.addSubview(label)

    let valueLabel = NSTextField(labelWithString: "")
    valueLabel.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)
    valueLabel.textColor = .secondaryLabelColor
    valueLabel.alignment = .right
    valueLabel.maximumNumberOfLines = 1
    valueLabel.isHidden = true
    effectView.addSubview(valueLabel)

    let levelBar = TrackpadFeedbackLevelBar(frame: .zero)
    levelBar.isHidden = true
    effectView.addSubview(levelBar)

    panel.contentView = effectView
    self.panel = panel
    self.effectView = effectView
    self.rimView = rimView
    self.iconBadge = iconBadge
    self.label = label
    self.valueLabel = valueLabel
    self.levelBar = levelBar
    return panel
  }

  /// Edge-inclusive display lookup so a pointer resting on the border of Sidecar or an
  /// external monitor still places the HUD cleanly on that screen.
  private func position(_ panel: NSPanel) {
    let point = NSEvent.mouseLocation
    let screens = NSScreen.screens
    let screen: NSScreen?
    if let index = TrackpadFeedbackHUDLayout.screenIndexContainingOrNearest(
      point: point,
      in: screens.map(\.frame)
    ) {
      screen = screens[index]
    } else {
      screen = NSScreen.main
    }
    guard let screen else { return }
    panel.setFrameOrigin(
      TrackpadFeedbackHUDLayout.origin(panelSize: panel.frame.size, in: screen.visibleFrame)
    )
  }
}
