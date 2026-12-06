import AppKit
import SwiftUI

struct CalendarDayHoverContent: Equatable {
  let date: Date
  let dateTitle: String
  let distanceText: String
  let lunarText: String?
  let festivalBadge: String?
  let holidayBadge: String?
  let isMakeupWorkday: Bool
  let events: [CalendarEventInfo]
  let timeZone: TimeZone

  var hasHighlightableDetail: Bool {
    !events.isEmpty || festivalBadge != nil || holidayBadge != nil
  }
}

enum CalendarHoverPanelGeometry {
  static let horizontalGap: CGFloat = 10
  static let screenMargin: CGFloat = 8

  static func frame(
    popoverFrame: CGRect,
    screenVisibleFrame: CGRect,
    panelSize: CGSize
  ) -> CGRect {
    let leftX = popoverFrame.minX - panelSize.width - horizontalGap
    let rightX = popoverFrame.maxX + horizontalGap
    let x: CGFloat
    if leftX >= screenVisibleFrame.minX + screenMargin {
      x = leftX
    } else if rightX + panelSize.width <= screenVisibleFrame.maxX - screenMargin {
      x = rightX
    } else {
      x = max(screenVisibleFrame.minX + screenMargin, min(leftX, screenVisibleFrame.maxX - panelSize.width - screenMargin))
    }

    // Align comfortably beside the calendar grid band of the popover.
    let preferredTopY = popoverFrame.maxY - 120
    let preferredY = preferredTopY - panelSize.height
    let minY = screenVisibleFrame.minY + screenMargin
    let maxY = max(minY, screenVisibleFrame.maxY - panelSize.height - screenMargin)
    let y = min(max(preferredY, minY), maxY)

    return CGRect(
      x: x.rounded(),
      y: y.rounded(),
      width: panelSize.width,
      height: panelSize.height
    )
  }
}

/// Manages a lightweight floating glass side-panel docked beside the MenuCue popover
/// whenever the pointer hovers over a calendar day that carries holidays, solar terms,
/// or scheduled events. Strictly `orderOut(nil)` when idle for 0% background cost.
final class CalendarDayHoverPanelController: ObservableObject {
  @Published private(set) var content: CalendarDayHoverContent?

  private var panel: NSPanel?
  private var hostingView: NSHostingView<CalendarDayHoverCardView>?
  private var pendingWorkItem: DispatchWorkItem?
  private weak var anchorWindow: NSWindow?

  deinit {
    hide(animated: false)
    panel?.close()
  }

  func updateAnchorWindow(_ window: NSWindow?) {
    if let window {
      anchorWindow = window
    }
  }

  func updateHover(_ newContent: CalendarDayHoverContent?) {
    pendingWorkItem?.cancel()
    pendingWorkItem = nil

    guard let newContent, newContent.hasHighlightableDetail else {
      let item = DispatchWorkItem { [weak self] in
        self?.hide(animated: true)
      }
      pendingWorkItem = item
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.11, execute: item)
      return
    }

    let delay: TimeInterval = (panel?.isVisible == true) ? 0.02 : 0.075
    let item = DispatchWorkItem { [weak self] in
      self?.show(newContent)
    }
    pendingWorkItem = item
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
  }

  func hide(animated: Bool = false) {
    pendingWorkItem?.cancel()
    pendingWorkItem = nil
    content = nil
    guard let panel else { return }
    if animated && panel.isVisible {
      NSAnimationContext.runAnimationGroup({ ctx in
        ctx.duration = 0.12
        panel.animator().alphaValue = 0
      }, completionHandler: { [weak self, weak panel] in
        guard let self, self.content == nil else { return }
        panel?.orderOut(nil)
        panel?.alphaValue = 1
      })
    } else {
      panel.orderOut(nil)
      panel.alphaValue = 1
    }
  }

  private func show(_ newContent: CalendarDayHoverContent) {
    guard let popoverWindow = resolvedAnchorWindow(), popoverWindow.isVisible else {
      hide(animated: false)
      return
    }
    content = newContent
    ensurePanel()
    guard let panel, let hostingView else { return }

    hostingView.rootView = CalendarDayHoverCardView(content: newContent)
    let width: CGFloat = 252
    let fitting = hostingView.fittingSize
    let height = min(340, max(88, fitting.height))
    let screen = popoverWindow.screen ?? NSScreen.main ?? NSScreen.screens.first
    let visibleFrame = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
    let targetFrame = CalendarHoverPanelGeometry.frame(
      popoverFrame: popoverWindow.frame,
      screenVisibleFrame: visibleFrame,
      panelSize: CGSize(width: width, height: height)
    )
    panel.setFrame(targetFrame, display: true)
    if !panel.isVisible {
      panel.alphaValue = 0
      panel.orderFront(nil)
      NSAnimationContext.runAnimationGroup { ctx in
        ctx.duration = 0.14
        panel.animator().alphaValue = 1
      }
    } else {
      panel.alphaValue = 1
      panel.orderFront(nil)
    }
  }

  private func ensurePanel() {
    guard panel == nil else { return }
    let initial = NSRect(x: 0, y: 0, width: 252, height: 140)
    let panel = NSPanel(
      contentRect: initial,
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
    panel.backgroundColor = .clear
    panel.isOpaque = false
    panel.hasShadow = true
    panel.ignoresMouseEvents = true
    panel.level = .popUpMenu
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    panel.isReleasedWhenClosed = false

    let host = NSHostingView(rootView: CalendarDayHoverCardView(content: nil))
    host.frame = initial
    host.autoresizingMask = [.width, .height]
    panel.contentView = host

    self.panel = panel
    self.hostingView = host
  }

  private func resolvedAnchorWindow() -> NSWindow? {
    if let anchorWindow, anchorWindow.isVisible {
      return anchorWindow
    }
    return NSApp.windows.first { window in
      window.isVisible && String(describing: type(of: window)).contains("Popover")
    }
  }
}

/// Captures the hosting `NSWindow` of a SwiftUI view inside the popover without adding chrome.
struct PopoverWindowAccessor: NSViewRepresentable {
  let onWindow: (NSWindow?) -> Void

  func makeNSView(context: Context) -> NSView {
    let view = NSView()
    DispatchQueue.main.async {
      onWindow(view.window)
    }
    return view
  }

  func updateNSView(_ nsView: NSView, context: Context) {
    DispatchQueue.main.async {
      onWindow(nsView.window)
    }
  }
}

private struct CalendarDayHoverCardView: View {
  let content: CalendarDayHoverContent?

  private static let eventPalette: [Color] = [.orange, .purple, .blue, .green, .pink]

  var body: some View {
    if let content {
      VStack(alignment: .leading, spacing: 8) {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
          Text(content.dateTitle)
            .font(.system(size: 13, weight: .semibold))
            .lineLimit(1)
          Spacer(minLength: 4)
          Text(content.distanceText)
            .font(.system(size: 10, weight: .semibold, design: .rounded))
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.accentColor.opacity(0.14), in: Capsule())
            .lineLimit(1)
        }

        if content.lunarText != nil || content.festivalBadge != nil || content.holidayBadge != nil {
          VStack(alignment: .leading, spacing: 5) {
            if let lunar = content.lunarText {
              HStack(spacing: 5) {
                Image(systemName: "moon.stars.fill")
                  .font(.system(size: 9.5))
                  .foregroundStyle(.indigo)
                Text(lunar)
                  .font(.system(size: 11, weight: .medium))
                  .foregroundStyle(.secondary)
              }
            }

            HStack(spacing: 5) {
              if let holiday = content.holidayBadge {
                let tint: Color = content.isMakeupWorkday ? .orange : .green
                Label(holiday, systemImage: content.isMakeupWorkday ? "briefcase.fill" : "sparkles")
                  .font(.system(size: 10, weight: .semibold))
                  .foregroundStyle(tint)
                  .padding(.horizontal, 7)
                  .padding(.vertical, 3)
                  .background(tint.opacity(0.14), in: Capsule())
              }
              if let festival = content.festivalBadge,
                 content.holidayBadge?.contains(festival) != true
              {
                Label(festival, systemImage: "star.fill")
                  .font(.system(size: 10, weight: .semibold))
                  .foregroundStyle(Color.accentColor)
                  .padding(.horizontal, 7)
                  .padding(.vertical, 3)
                  .background(Color.accentColor.opacity(0.14), in: Capsule())
              }
            }
          }
        }

        if !content.events.isEmpty {
          Divider().opacity(0.45)

          VStack(alignment: .leading, spacing: 6) {
            ForEach(content.events.prefix(6)) { event in
              HStack(alignment: .top, spacing: 7) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                  .fill(accentColor(for: event))
                  .frame(width: 3, height: 24)
                  .padding(.top, 2)

                VStack(alignment: .leading, spacing: 1.5) {
                  Text(event.title)
                    .font(.system(size: 11.5, weight: .semibold))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                  HStack(spacing: 5) {
                    Text(timeRange(for: event, timeZone: content.timeZone))
                      .font(.system(size: 10, weight: .medium, design: .rounded))
                      .monospacedDigit()
                      .foregroundStyle(.secondary)
                    Text("·")
                      .foregroundStyle(.quaternary)
                    Text(event.calendarTitle)
                      .font(.system(size: 10))
                      .foregroundStyle(.tertiary)
                      .lineLimit(1)
                  }
                }
              }
            }

            if content.events.count > 6 {
              Text(L10n.format("and %d more", content.events.count - 6))
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.tertiary)
            }
          }
        }
      }
      .padding(12)
      .frame(width: 252, alignment: .leading)
      .background(
        VisualEffectBackground(material: .popover, blendingMode: .behindWindow, state: .active)
      )
      .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
      .overlay(
        RoundedRectangle(cornerRadius: 14, style: .continuous)
          .stroke(Color.primary.opacity(0.12), lineWidth: 0.9)
      )
    } else {
      EmptyView()
    }
  }

  private func accentColor(for event: CalendarEventInfo) -> Color {
    let total = event.calendarTitle.unicodeScalars.reduce(0) { $0 + Int($1.value) }
    return Self.eventPalette[total % Self.eventPalette.count]
  }

  private func timeRange(for event: CalendarEventInfo, timeZone: TimeZone) -> String {
    guard !event.isAllDay else { return L10n.string("All day") }
    let formatter = DateFormatter()
    formatter.locale = .autoupdatingCurrent
    formatter.timeZone = timeZone
    formatter.dateFormat = "HH:mm"
    return "\(formatter.string(from: event.startDate)) – \(formatter.string(from: event.endDate))"
  }
}
