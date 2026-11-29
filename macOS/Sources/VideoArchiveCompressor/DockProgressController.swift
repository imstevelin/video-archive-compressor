import AppKit
import Combine

struct DockProgressPresentation: Equatable {
  enum Phase: Equatable {
    case idle
    case running
    case paused
    case stopping
  }

  let progress: Double
  let phase: Phase

  var isVisible: Bool { phase != .idle }

  static func make(
    progress: Double,
    isRunning: Bool,
    isPaused: Bool,
    isStopping: Bool
  ) -> DockProgressPresentation {
    let normalizedProgress = progress.isFinite ? min(max(progress, 0), 1) : 0
    let phase: Phase
    if isStopping {
      phase = .stopping
    } else if isRunning && isPaused {
      phase = .paused
    } else if isRunning {
      phase = .running
    } else {
      phase = .idle
    }
    return DockProgressPresentation(progress: normalizedProgress, phase: phase)
  }
}

@MainActor
final class DockProgressController {
  private let dockTile: NSDockTile
  private let progressView = DockProgressView(frame: NSRect(x: 0, y: 0, width: 128, height: 128))
  private let iconProvider: @MainActor () -> NSImage?
  private var subscription: AnyCancellable?

  convenience init(store: CompressorStore) {
    self.init(
      store: store,
      dockTile: NSApplication.shared.dockTile,
      iconProvider: { NSApplication.shared.applicationIconImage }
    )
  }

  init(
    store: CompressorStore,
    dockTile: NSDockTile,
    iconProvider: @escaping @MainActor () -> NSImage?
  ) {
    self.dockTile = dockTile
    self.iconProvider = iconProvider

    subscription = Publishers.CombineLatest4(
      store.$jobs,
      store.$isRunning,
      store.$isPaused,
      store.$isStopping
    )
    .sink { [weak self, weak store] _, isRunning, isPaused, isStopping in
      guard let self, let store else { return }
      self.update(
        DockProgressPresentation.make(
          progress: store.overallProgress,
          isRunning: isRunning,
          isPaused: isPaused,
          isStopping: isStopping
        )
      )
    }
  }

  private func update(_ presentation: DockProgressPresentation) {
    guard presentation.isVisible else {
      if dockTile.contentView != nil {
        dockTile.contentView = nil
        dockTile.display()
      }
      return
    }

    progressView.icon = iconProvider()
    progressView.presentation = presentation
    if dockTile.contentView !== progressView {
      dockTile.contentView = progressView
    }
    dockTile.display()
  }
}

private final class DockProgressView: NSView {
  var icon: NSImage?
  var presentation = DockProgressPresentation(progress: 0, phase: .idle)

  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)

    icon?.draw(
      in: bounds,
      from: .zero,
      operation: .sourceOver,
      fraction: 1,
      respectFlipped: true,
      hints: [.interpolation: NSImageInterpolation.high]
    )

    guard presentation.isVisible else { return }
    let scale = min(bounds.width, bounds.height) / 128
    let trackRect = NSRect(
      x: bounds.minX + 13 * scale,
      y: bounds.minY + 10 * scale,
      width: bounds.width - 26 * scale,
      height: 14 * scale
    )
    let radius = trackRect.height / 2

    NSColor.black.withAlphaComponent(0.68).setFill()
    NSBezierPath(roundedRect: trackRect, xRadius: radius, yRadius: radius).fill()

    let inset = max(2, 2 * scale)
    let availableWidth = max(0, trackRect.width - inset * 2)
    let fillRect = NSRect(
      x: trackRect.minX + inset,
      y: trackRect.minY + inset,
      width: availableWidth * presentation.progress,
      height: max(0, trackRect.height - inset * 2)
    )
    guard fillRect.width > 0 else { return }

    switch presentation.phase {
    case .paused, .stopping:
      NSColor.systemOrange.setFill()
    case .running:
      NSColor.controlAccentColor.setFill()
    case .idle:
      return
    }
    let fillRadius = fillRect.height / 2
    NSBezierPath(roundedRect: fillRect, xRadius: fillRadius, yRadius: fillRadius).fill()
  }
}
