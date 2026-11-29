import AppKit
import SwiftUI

struct WindowConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        ArchiveWindowHostView()
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? ArchiveWindowHostView)?.fitInsideVisibleScreen()
    }
}

enum ArchiveWindowSizing {
    static let minimumFrameSize = NSSize(width: 840, height: 500)

    static func fittedFrame(_ frame: NSRect, inside visible: NSRect) -> NSRect {
        var result = frame
        result.size.width = min(result.width, visible.width)
        result.size.height = min(result.height, visible.height)
        result.origin.x = min(max(result.origin.x, visible.minX), visible.maxX - result.width)
        result.origin.y = min(max(result.origin.y, visible.minY), visible.maxY - result.height)
        return result
    }
}

private final class ArchiveWindowHostView: NSView {
    private var observations: [NSObjectProtocol] = []

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        installObserversIfNeeded()
        DispatchQueue.main.async { [weak self] in
            self?.fitInsideVisibleScreen()
        }
    }

    func fitInsideVisibleScreen() {
        guard let window, let screen = window.screen ?? NSScreen.main else { return }
        window.styleMask.insert(.resizable)
        window.styleMask.insert(.fullSizeContentView)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        // Keep the SwiftUI window available after the red close button is used.
        // The app delegate can then bring this same window back from the Dock.
        window.isReleasedWhenClosed = false
        window.minSize = ArchiveWindowSizing.minimumFrameSize
        window.contentMinSize = ArchiveWindowSizing.minimumFrameSize

        let visible = screen.visibleFrame
        let frame = ArchiveWindowSizing.fittedFrame(window.frame, inside: visible)
        if frame != window.frame {
            window.setFrame(frame, display: true)
        }
    }

    private func installObserversIfNeeded() {
        guard observations.isEmpty else { return }
        observations.append(
            NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeScreenNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in self?.fitInsideVisibleScreen() }
        )
        observations.append(
            NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in self?.fitInsideVisibleScreen() }
        )
    }

    deinit {
        observations.forEach(NotificationCenter.default.removeObserver)
    }
}
