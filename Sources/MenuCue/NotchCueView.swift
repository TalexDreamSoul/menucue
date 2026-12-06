import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct NotchCueHostView: View {
  @ObservedObject var controller: NotchCueController
  @ObservedObject var shelf: FileShelfStore
  @State private var isDropTargeted = false

  var body: some View {
    Group {
      switch controller.mode {
      case .hidden:
        Color.clear
      case .event(let event):
        eventCapsule(event)
      case .fileShelf(let dragTargeted):
        fileShelfCapsule(isTargeted: dragTargeted || isDropTargeted)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    .onHover { hovering in
      controller.setHovering(hovering)
    }
  }

  // MARK: - Event Cue Capsule

  private func eventCapsule(_ event: NotchCueEvent) -> some View {
    VStack(spacing: 0) {
      if controller.anchoredToNotch {
        Spacer().frame(height: max(4, controller.topNotchInset - 4))
      }

      HStack(spacing: 10) {
        ZStack {
          Circle()
            .fill(event.tone.color.opacity(0.20))
            .frame(width: 30, height: 30)
          Image(systemName: event.systemImage)
            .font(.system(size: 13.5, weight: .semibold))
            .foregroundStyle(event.tone.color)
        }

        VStack(alignment: .leading, spacing: 2) {
          Text(event.title)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.white)
            .lineLimit(1)
          Text(event.detail)
            .font(.system(size: 10.5))
            .foregroundStyle(Color.white.opacity(0.72))
            .lineLimit(2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)

        Button {
          controller.dismiss(animated: true)
        } label: {
          Image(systemName: "xmark")
            .font(.system(size: 9.5, weight: .bold))
            .foregroundStyle(Color.white.opacity(0.55))
            .frame(width: 20, height: 20)
            .background(Color.white.opacity(0.08), in: Circle())
        }
        .buttonStyle(.plain)
        .help(L10n.string("Dismiss"))
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 10)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    .background(obsidianBackground(accent: event.tone.color))
    .padding(.horizontal, 6)
    .padding(.bottom, 6)
  }

  // MARK: - Drag-to-Notch File Shelf

  private func fileShelfCapsule(isTargeted: Bool) -> some View {
    VStack(spacing: 8) {
      if controller.anchoredToNotch {
        Spacer().frame(height: max(2, controller.topNotchInset - 4))
      }

      HStack(spacing: 8) {
        Image(systemName: "tray.and.arrow.down.fill")
          .font(.system(size: 11.5, weight: .semibold))
          .foregroundStyle(isTargeted ? Color.cyan : Color.white.opacity(0.85))
        Text(L10n.string("File Shelf"))
          .font(.system(size: 11.5, weight: .semibold))
          .foregroundStyle(.white)
        if !shelf.items.isEmpty {
          Text("\(shelf.items.count)")
            .font(.system(size: 9.5, weight: .bold, design: .rounded))
            .foregroundStyle(.cyan)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 1)
            .background(Color.cyan.opacity(0.18), in: Capsule())
        }
        Spacer()
        if !shelf.items.isEmpty {
          Button {
            shelf.shareViaAirDrop(shelf.items)
          } label: {
            HStack(spacing: 3) {
              Image(systemName: "airplayaudio")
                .font(.system(size: 9, weight: .semibold))
              Text(L10n.string("AirDrop"))
                .font(.system(size: 9.5, weight: .semibold))
            }
            .foregroundStyle(.cyan)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Color.cyan.opacity(0.16), in: Capsule())
          }
          .buttonStyle(.plain)

          Button {
            shelf.clear()
          } label: {
            Text(L10n.string("Clear"))
              .font(.system(size: 9.5, weight: .medium))
              .foregroundStyle(Color.white.opacity(0.65))
          }
          .buttonStyle(.plain)
        }
        Button {
          controller.dismiss(animated: true)
        } label: {
          Image(systemName: "xmark")
            .font(.system(size: 9.5, weight: .bold))
            .foregroundStyle(Color.white.opacity(0.55))
            .frame(width: 20, height: 20)
            .background(Color.white.opacity(0.08), in: Circle())
        }
        .buttonStyle(.plain)
      }
      .padding(.horizontal, 14)
      .padding(.top, controller.anchoredToNotch ? 4 : 10)

      if shelf.items.isEmpty {
        HStack(spacing: 8) {
          Image(systemName: "arrow.down.doc.fill")
            .font(.system(size: 16, weight: .medium))
            .foregroundStyle(isTargeted ? .cyan : Color.white.opacity(0.55))
          Text(L10n.string("Drop files here to stash, drag out to any app, or AirDrop"))
            .font(.system(size: 10.5))
            .foregroundStyle(Color.white.opacity(0.75))
            .lineLimit(2)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .padding(.horizontal, 12)
        .background(
          RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(
              isTargeted ? Color.cyan : Color.white.opacity(0.20),
              style: StrokeStyle(lineWidth: 1.2, dash: [4, 4])
            )
            .background(
              RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isTargeted ? Color.cyan.opacity(0.10) : Color.white.opacity(0.03))
            )
        )
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
      } else {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 8) {
            ForEach(shelf.items) { item in
              fileTile(item)
            }
          }
          .padding(.horizontal, 12)
        }
        .padding(.bottom, 10)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    .background(obsidianBackground(accent: isTargeted ? .cyan : Color.white.opacity(0.22)))
    .padding(.horizontal, 6)
    .padding(.bottom, 6)
    .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
      handleDrop(providers: providers)
    }
  }

  private func fileTile(_ item: FileShelfItem) -> some View {
    VStack(spacing: 4) {
      ZStack(alignment: .topTrailing) {
        Image(nsImage: NSWorkspace.shared.icon(forFile: item.url.path))
          .resizable()
          .interpolation(.high)
          .frame(width: 34, height: 34)
          .padding(.top, 4)

        Button {
          shelf.remove(id: item.id)
        } label: {
          Image(systemName: "xmark.circle.fill")
            .font(.system(size: 11))
            .foregroundStyle(Color.white.opacity(0.75), Color.black.opacity(0.8))
        }
        .buttonStyle(.plain)
        .offset(x: 8, y: -1)
      }

      Text(item.name)
        .font(.system(size: 9.5, weight: .medium))
        .foregroundStyle(.white)
        .lineLimit(1)
        .truncationMode(.middle)
        .frame(width: 68)

      if let size = item.sizeBytes {
        Text(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
          .font(.system(size: 8))
          .foregroundStyle(Color.white.opacity(0.55))
          .lineLimit(1)
      }
    }
    .padding(.horizontal, 6)
    .padding(.vertical, 6)
    .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 9, style: .continuous)
        .stroke(Color.white.opacity(0.10), lineWidth: 0.6)
    )
    .onTapGesture(count: 2) {
      shelf.openItem(item)
    }
    .contextMenu {
      Button(L10n.string("Open")) { shelf.openItem(item) }
      Button(L10n.string("Reveal in Finder")) { shelf.revealInFinder(item) }
      Button(L10n.string("AirDrop")) { shelf.shareViaAirDrop([item]) }
      Divider()
      Button(L10n.string("Remove"), role: .destructive) { shelf.remove(id: item.id) }
    }
    .onDrag {
      NSItemProvider(object: item.url as NSURL)
    }
    .help(item.url.path)
  }

  private func obsidianBackground(accent: Color) -> some View {
    let shape = NotchCapsuleShape(anchoredToNotch: controller.anchoredToNotch)
    return shape
      .fill(Color(red: 0.05, green: 0.055, blue: 0.065).opacity(0.96))
      .overlay(
        shape
          .stroke(
            LinearGradient(
              colors: [accent.opacity(0.45), Color.white.opacity(0.10)],
              startPoint: .top,
              endPoint: .bottom
            ),
            lineWidth: 0.9
          )
      )
      .shadow(color: Color.black.opacity(0.45), radius: 14, y: 6)
  }

  private func handleDrop(providers: [NSItemProvider]) -> Bool {
    let matching = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
    guard !matching.isEmpty else { return false }

    let group = DispatchGroup()
    let lock = NSLock()
    var collected: [URL] = []

    for provider in matching {
      group.enter()
      provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
        defer { group.leave() }
        var resolved: URL?
        if let data = item as? Data {
          resolved = URL(dataRepresentation: data, relativeTo: nil)
        } else if let url = item as? URL {
          resolved = url
        } else if let nsurl = item as? NSURL {
          resolved = nsurl as URL
        }
        if let resolved {
          lock.lock()
          collected.append(resolved)
          lock.unlock()
        }
      }
    }

    group.notify(queue: .main) {
      controller.handleDroppedFileURLs(collected)
    }
    return true
  }
}

private struct NotchCapsuleShape: Shape {
  let anchoredToNotch: Bool

  func path(in rect: CGRect) -> Path {
    let bottomRadius: CGFloat = 18
    let topRadius: CGFloat = anchoredToNotch ? 6 : 18
    var path = Path()
    path.move(to: CGPoint(x: rect.minX + topRadius, y: rect.minY))
    path.addLine(to: CGPoint(x: rect.maxX - topRadius, y: rect.minY))
    path.addQuadCurve(
      to: CGPoint(x: rect.maxX, y: rect.minY + topRadius),
      control: CGPoint(x: rect.maxX, y: rect.minY)
    )
    path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - bottomRadius))
    path.addQuadCurve(
      to: CGPoint(x: rect.maxX - bottomRadius, y: rect.maxY),
      control: CGPoint(x: rect.maxX, y: rect.maxY)
    )
    path.addLine(to: CGPoint(x: rect.minX + bottomRadius, y: rect.maxY))
    path.addQuadCurve(
      to: CGPoint(x: rect.minX, y: rect.maxY - bottomRadius),
      control: CGPoint(x: rect.minX, y: rect.maxY)
    )
    path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + topRadius))
    path.addQuadCurve(
      to: CGPoint(x: rect.minX + topRadius, y: rect.minY),
      control: CGPoint(x: rect.minX, y: rect.minY)
    )
    path.closeSubpath()
    return path
  }
}
