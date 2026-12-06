import AppKit
import Combine
import Foundation
import SwiftUI

struct NotchCueSettings: Codable, Equatable, Sendable {
  var isEnabled: Bool
  var showEventCues: Bool
  var enableFileShelf: Bool
  var autoHideSeconds: Double

  static let `default` = NotchCueSettings(
    isEnabled: true,
    showEventCues: true,
    enableFileShelf: true,
    autoHideSeconds: 5.0
  )

  init(
    isEnabled: Bool = true,
    showEventCues: Bool = true,
    enableFileShelf: Bool = true,
    autoHideSeconds: Double = 5.0
  ) {
    self.isEnabled = isEnabled
    self.showEventCues = showEventCues
    self.enableFileShelf = enableFileShelf
    self.autoHideSeconds = autoHideSeconds
  }

  private enum CodingKeys: String, CodingKey {
    case isEnabled
    case showEventCues
    case enableFileShelf
    case autoHideSeconds
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
    showEventCues = try container.decodeIfPresent(Bool.self, forKey: .showEventCues) ?? true
    enableFileShelf = try container.decodeIfPresent(Bool.self, forKey: .enableFileShelf) ?? true
    autoHideSeconds = try container.decodeIfPresent(Double.self, forKey: .autoHideSeconds) ?? 5.0
  }

  var normalized: NotchCueSettings {
    NotchCueSettings(
      isEnabled: isEnabled,
      showEventCues: showEventCues,
      enableFileShelf: enableFileShelf,
      autoHideSeconds: min(12.0, max(2.5, (autoHideSeconds * 2).rounded() / 2))
    )
  }
}

enum NotchCueTone: String, Equatable, Sendable {
  case accent
  case success
  case warning
  case critical
  case teal

  var color: Color {
    switch self {
    case .accent: return Color(red: 0.32, green: 0.62, blue: 1.0)
    case .success: return Color(red: 0.16, green: 0.80, blue: 0.46)
    case .warning: return Color(red: 0.98, green: 0.66, blue: 0.14)
    case .critical: return Color(red: 0.97, green: 0.30, blue: 0.36)
    case .teal: return Color(red: 0.14, green: 0.78, blue: 0.76)
    }
  }
}

struct NotchCueEvent: Identifiable, Equatable, Sendable {
  let id: String
  let title: String
  let detail: String
  let systemImage: String
  let tone: NotchCueTone
  let createdAt: Date

  init(
    id: String = UUID().uuidString,
    title: String,
    detail: String,
    systemImage: String,
    tone: NotchCueTone = .accent,
    createdAt: Date = Date()
  ) {
    self.id = id
    self.title = title
    self.detail = detail
    self.systemImage = systemImage
    self.tone = tone
    self.createdAt = createdAt
  }
}

struct FileShelfItem: Identifiable, Equatable, Sendable {
  let id: String
  let url: URL
  let name: String
  let sizeBytes: UInt64?
  let addedAt: Date

  init(url: URL, sizeBytes: UInt64? = nil, addedAt: Date = Date()) {
    let standardized = url.standardizedFileURL
    self.id = standardized.path
    self.url = standardized
    self.name = standardized.lastPathComponent
    self.sizeBytes = sizeBytes
    self.addedAt = addedAt
  }
}

/// Temporary drag-and-drop file tray owned by Notch Cue.
final class FileShelfStore: ObservableObject {
  static let maxItems = 12

  @Published private(set) var items: [FileShelfItem] = []

  func add(urls: [URL]) {
    let fm = FileManager.default
    var updated = items
    for rawURL in urls {
      guard rawURL.isFileURL else { continue }
      let standardized = rawURL.standardizedFileURL
      guard fm.fileExists(atPath: standardized.path) else { continue }
      updated.removeAll { $0.id == standardized.path }
      let attrs = try? fm.attributesOfItem(atPath: standardized.path)
      let size = attrs?[.size] as? UInt64
      updated.insert(FileShelfItem(url: standardized, sizeBytes: size), at: 0)
    }
    if updated.count > Self.maxItems {
      updated = Array(updated.prefix(Self.maxItems))
    }
    items = updated
  }

  /// Pure helper for testing without touching the filesystem.
  func insertForTesting(_ item: FileShelfItem) {
    var updated = items
    updated.removeAll { $0.id == item.id }
    updated.insert(item, at: 0)
    if updated.count > Self.maxItems {
      updated = Array(updated.prefix(Self.maxItems))
    }
    items = updated
  }

  func remove(id: String) {
    items.removeAll { $0.id == id }
  }

  func clear() {
    items.removeAll()
  }

  func revealInFinder(_ item: FileShelfItem) {
    NSWorkspace.shared.activateFileViewerSelecting([item.url])
  }

  func openItem(_ item: FileShelfItem) {
    NSWorkspace.shared.open(item.url)
  }

  func shareViaAirDrop(_ itemsToShare: [FileShelfItem]) {
    let urls = itemsToShare.map(\.url)
    guard !urls.isEmpty,
      let service = NSSharingService(named: .sendViaAirDrop)
    else { return }
    service.perform(withItems: urls)
  }
}

/// Pure screen-geometry calculator supporting both hardware-notched MacBooks and
/// non-notched external monitors.
enum NotchCueGeometry {
  struct Placement: Equatable {
    let frame: CGRect
    let anchoredToNotch: Bool
    let topNotchInset: CGFloat
  }

  static func placement(
    screenFrame: CGRect,
    visibleFrame: CGRect,
    safeAreaTop: CGFloat,
    auxiliaryTopLeft: CGRect?,
    auxiliaryTopRight: CGRect?,
    panelSize: CGSize
  ) -> Placement {
    let hasNotch = safeAreaTop > 0
    let centerX: CGFloat
    if hasNotch, let left = auxiliaryTopLeft, let right = auxiliaryTopRight,
       left.width > 0, right.width > 0
    {
      centerX = (left.maxX + right.minX) / 2
    } else {
      centerX = screenFrame.midX
    }

    let clampedWidth = min(panelSize.width, max(200, screenFrame.width - 24))
    let x = min(
      max(centerX - clampedWidth / 2, screenFrame.minX + 12),
      screenFrame.maxX - clampedWidth - 12
    )
    if hasNotch {
      let y = screenFrame.maxY - panelSize.height
      return Placement(
        frame: CGRect(x: x.rounded(), y: y.rounded(), width: clampedWidth, height: panelSize.height),
        anchoredToNotch: true,
        topNotchInset: safeAreaTop
      )
    } else {
      let topAnchor = min(visibleFrame.maxY, screenFrame.maxY - 24)
      let y = topAnchor - panelSize.height - 6
      return Placement(
        frame: CGRect(x: x.rounded(), y: y.rounded(), width: clampedWidth, height: panelSize.height),
        anchoredToNotch: false,
        topNotchInset: 0
      )
    }
  }

  static func isPointInDragHotZone(
    _ point: CGPoint,
    screenFrame: CGRect,
    safeAreaTop: CGFloat
  ) -> Bool {
    guard screenFrame.contains(point) else { return false }
    let hotHeight = max(38, safeAreaTop + 10)
    guard point.y >= screenFrame.maxY - hotHeight else { return false }
    return abs(point.x - screenFrame.midX) <= 185
  }
}

enum NotchCuePresentationMode: Equatable {
  case hidden
  case event(NotchCueEvent)
  case fileShelf(isDragTargeted: Bool)

  var isVisible: Bool {
    self != .hidden
  }
}

/// Restrained, zero-idle-CPU Notch Cue & File Shelf window controller.
///
/// When idle (`mode == .hidden`), the floating `NSPanel` is ordered completely out so
/// WindowServer performs zero compositing and SwiftUI performs zero redraws.
final class NotchCueController: ObservableObject {
  @Published private(set) var mode: NotchCuePresentationMode = .hidden
  @Published private(set) var anchoredToNotch = false
  @Published private(set) var topNotchInset: CGFloat = 0
  @Published var isPointerHovering = false

  let fileShelfStore: FileShelfStore

  private var settings: NotchCueSettings = .default
  private var panel: NSPanel?
  private var hostingView: NSHostingView<NotchCueHostView>?
  private var autoHideWorkItem: DispatchWorkItem?
  private var dragGlobalMonitor: Any?
  private var dragLocalMonitor: Any?
  private var dragSessionCheckedChangeCount: Int = -1
  private var dragSessionCarriesFiles = false
  private var screenObserver: NSObjectProtocol?

  init(fileShelfStore: FileShelfStore = FileShelfStore()) {
    self.fileShelfStore = fileShelfStore
    screenObserver = NotificationCenter.default.addObserver(
      forName: NSApplication.didChangeScreenParametersNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      guard let self, self.mode.isVisible else { return }
      self.repositionPanel(animated: false)
    }
  }

  deinit {
    stop()
    if let screenObserver {
      NotificationCenter.default.removeObserver(screenObserver)
    }
  }

  func apply(settings newSettings: NotchCueSettings) {
    let normalized = newSettings.normalized
    settings = normalized
    if !normalized.isEnabled {
      removeDragMonitors()
      dismiss(animated: false)
      return
    }
    if normalized.enableFileShelf {
      installDragMonitorsIfNeeded()
    } else {
      removeDragMonitors()
      if case .fileShelf = mode {
        dismiss(animated: false)
      }
    }
  }

  func present(event: NotchCueEvent, force: Bool = false) {
    guard force || (settings.isEnabled && settings.showEventCues) else { return }
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.autoHideWorkItem?.cancel()
      self.mode = .event(event)
      self.showPanelForCurrentMode()
      self.scheduleAutoHide(after: self.settings.autoHideSeconds)
    }
  }

  func openFileShelf(dragTargeted: Bool = false) {
    guard settings.isEnabled, settings.enableFileShelf else { return }
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.autoHideWorkItem?.cancel()
      self.mode = .fileShelf(isDragTargeted: dragTargeted)
      self.showPanelForCurrentMode()
    }
  }

  func toggleFileShelf() {
    if case .fileShelf = mode {
      dismiss()
    } else {
      openFileShelf(dragTargeted: false)
    }
  }

  func setHovering(_ hovering: Bool) {
    isPointerHovering = hovering
    if hovering {
      autoHideWorkItem?.cancel()
    } else if case .event = mode {
      scheduleAutoHide(after: 2.2)
    }
  }

  func handleDroppedFileURLs(_ urls: [URL]) {
    fileShelfStore.add(urls: urls)
    if !fileShelfStore.items.isEmpty {
      mode = .fileShelf(isDragTargeted: false)
      repositionPanel(animated: true)
    } else {
      dismiss()
    }
  }

  func dismiss(animated: Bool = true) {
    autoHideWorkItem?.cancel()
    autoHideWorkItem = nil
    isPointerHovering = false
    mode = .hidden
    guard let panel else { return }
    if animated {
      NSAnimationContext.runAnimationGroup({ ctx in
        ctx.duration = 0.16
        panel.animator().alphaValue = 0
      }, completionHandler: { [weak self, weak panel] in
        guard let self, self.mode == .hidden else { return }
        panel?.orderOut(nil)
        panel?.alphaValue = 1
      })
    } else {
      panel.orderOut(nil)
      panel.alphaValue = 1
    }
  }

  func stop() {
    removeDragMonitors()
    dismiss(animated: false)
    panel?.close()
    panel = nil
    hostingView = nil
  }

  // MARK: - Panel Lifecycle

  private func showPanelForCurrentMode() {
    ensurePanel()
    repositionPanel(animated: false)
    guard let panel else { return }
    if !panel.isVisible {
      panel.alphaValue = 0
      panel.orderFrontRegardless()
      NSAnimationContext.runAnimationGroup { ctx in
        ctx.duration = 0.20
        panel.animator().alphaValue = 1
      }
    } else {
      panel.alphaValue = 1
      panel.orderFrontRegardless()
    }
  }

  private func ensurePanel() {
    guard panel == nil else { return }
    let initialFrame = NSRect(x: 0, y: 0, width: 340, height: 84)
    let panel = NSPanel(
      contentRect: initialFrame,
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
    panel.backgroundColor = .clear
    panel.isOpaque = false
    panel.hasShadow = false
    panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 1)
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
    panel.isMovable = false
    panel.hidesOnDeactivate = false

    let host = NSHostingView(rootView: NotchCueHostView(controller: self, shelf: fileShelfStore))
    host.frame = initialFrame
    host.autoresizingMask = [.width, .height]
    panel.contentView = host

    self.panel = panel
    self.hostingView = host
  }

  private func preferredPanelSize(topNotchInset: CGFloat) -> CGSize {
    let notchPad = topNotchInset > 0 ? topNotchInset + 4 : 0
    switch mode {
    case .hidden:
      return CGSize(width: 240, height: 48)
    case .event:
      return CGSize(width: 356, height: 66 + notchPad)
    case .fileShelf:
      let hasItems = !fileShelfStore.items.isEmpty
      let width: CGFloat = hasItems ? 430 : 340
      let height: CGFloat = (hasItems ? 148 : 96) + notchPad
      return CGSize(width: width, height: height)
    }
  }

  private func repositionPanel(animated: Bool) {
    guard let panel else { return }
    let screen = activeTargetScreen() ?? NSScreen.main ?? NSScreen.screens.first
    guard let screen else { return }

    let safeTop = screen.safeAreaInsets.top
    let size = preferredPanelSize(topNotchInset: safeTop)
    let placement = NotchCueGeometry.placement(
      screenFrame: screen.frame,
      visibleFrame: screen.visibleFrame,
      safeAreaTop: safeTop,
      auxiliaryTopLeft: screen.auxiliaryTopLeftArea,
      auxiliaryTopRight: screen.auxiliaryTopRightArea,
      panelSize: size
    )
    anchoredToNotch = placement.anchoredToNotch
    topNotchInset = placement.topNotchInset
    panel.setFrame(placement.frame, display: true, animate: animated)
  }

  private func activeTargetScreen() -> NSScreen? {
    let mouse = NSEvent.mouseLocation
    if let hit = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) {
      return hit
    }
    return NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? NSScreen.main
  }

  private func scheduleAutoHide(after seconds: TimeInterval) {
    autoHideWorkItem?.cancel()
    let item = DispatchWorkItem { [weak self] in
      guard let self, !self.isPointerHovering else { return }
      if case .event = self.mode {
        self.dismiss(animated: true)
      }
    }
    autoHideWorkItem = item
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
  }

  // MARK: - Low-Overhead Global Drag Hot-Zone Monitor

  private func installDragMonitorsIfNeeded() {
    guard dragGlobalMonitor == nil else { return }
    dragGlobalMonitor = NSEvent.addGlobalMonitorForEvents(
      matching: [.leftMouseDragged, .leftMouseUp]
    ) { [weak self] event in
      self?.handleDragMonitorEvent(event)
    }
    dragLocalMonitor = NSEvent.addLocalMonitorForEvents(
      matching: [.leftMouseDragged, .leftMouseUp]
    ) { [weak self] event in
      self?.handleDragMonitorEvent(event)
      return event
    }
  }

  private func removeDragMonitors() {
    if let dragGlobalMonitor {
      NSEvent.removeMonitor(dragGlobalMonitor)
      self.dragGlobalMonitor = nil
    }
    if let dragLocalMonitor {
      NSEvent.removeMonitor(dragLocalMonitor)
      self.dragLocalMonitor = nil
    }
    dragSessionCheckedChangeCount = -1
    dragSessionCarriesFiles = false
  }

  private func handleDragMonitorEvent(_ event: NSEvent) {
    guard settings.isEnabled, settings.enableFileShelf else { return }

    if event.type == .leftMouseUp {
      dragSessionCheckedChangeCount = -1
      dragSessionCarriesFiles = false
      if case .fileShelf(let isDragTargeted) = mode, isDragTargeted, fileShelfStore.items.isEmpty {
        // Give drop delegate a brief moment to receive dropped files before collapsing.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
          guard let self else { return }
          if case .fileShelf = self.mode, self.fileShelfStore.items.isEmpty {
            self.dismiss(animated: true)
          }
        }
      }
      return
    }

    // Fast O(1) coordinate pre-filter: 99.9% of drags never even touch NSPasteboard.
    let mouse = NSEvent.mouseLocation
    guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }),
          NotchCueGeometry.isPointInDragHotZone(
            mouse,
            screenFrame: screen.frame,
            safeAreaTop: screen.safeAreaInsets.top
          )
    else { return }

    let pasteboard = NSPasteboard(name: .drag)
    if pasteboard.changeCount != dragSessionCheckedChangeCount {
      dragSessionCheckedChangeCount = pasteboard.changeCount
      dragSessionCarriesFiles =
        pasteboard.types?.contains(.fileURL) == true
        || pasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
    }
    guard dragSessionCarriesFiles else { return }
    if case .fileShelf(let targeted) = mode, targeted {
      return
    }
    openFileShelf(dragTargeted: true)
  }
}
