import AppKit
import SwiftUI

@MainActor
final class ArchiveWindowCoordinator {
    static let shared = ArchiveWindowCoordinator()

    var openMainWindow: (() -> Void)?

    private init() {}
}

final class ArchiveApplicationDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        guard !flag else { return true }

        if let window = sender.windows.first(where: { $0.canBecomeMain && !$0.isVisible }) {
            window.makeKeyAndOrderFront(nil)
            sender.activate(ignoringOtherApps: true)
        } else {
            ArchiveWindowCoordinator.shared.openMainWindow?()
            sender.activate(ignoringOtherApps: true)
        }
        return true
    }
}

@main
struct VideoArchiveCompressorApp: App {
    @NSApplicationDelegateAdaptor(ArchiveApplicationDelegate.self) private var appDelegate
    @StateObject private var store: CompressorStore
    private let dockProgressController: DockProgressController

    init() {
        let arguments = CommandLine.arguments
        let diagnostic = arguments.count == 4 && arguments[1] == "--gpu-self-test"
        let store = diagnostic
            ? CompressorStore(sessionURL: FileManager.default.temporaryDirectory.appendingPathComponent("gpu-diagnostic-\(UUID().uuidString).json"))
            : CompressorStore()
        _store = StateObject(wrappedValue: store)
        dockProgressController = DockProgressController(store: store)
        if diagnostic {
            Task {
                await GPUAppDiagnostics.run(input: URL(fileURLWithPath: arguments[2]), output: URL(fileURLWithPath: arguments[3]))
            }
        }
    }

    var body: some Scene {
        Window(Bundle.main.bundleIdentifier?.hasSuffix(".gpu-research") == true ? "智慧影音封存 — GPU 研究版" : "智慧影音封存", id: "main") {
            ContentView()
                .environmentObject(store)
                .frame(minWidth: 840, minHeight: 500)
        }
        .defaultSize(width: 1_180, height: 760)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button(action: store.chooseSourceFolders) {
                    Label("加入影音專案資料夾…", systemImage: "folder.badge.plus")
                }
                    .keyboardShortcut("o", modifiers: .command)
                    .disabled(store.isRunning || store.isScanning)
            }
            CommandMenu("處理") {
                Button(action: store.scan) {
                    Label("掃描來源資料夾中的影音", systemImage: "magnifyingglass")
                }
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(
                        store.sourceFolders.isEmpty
                            || store.isScanning
                            || store.isRunning
                    )
                Divider()
                Button(action: store.start) {
                    Label("開始智慧壓縮已選取的影音", systemImage: "play.fill")
                }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!store.canStartSelectedJobs)
                if store.isPaused || (!store.isRunning && store.hasPausedJobs) {
                    Button("繼續壓縮", action: store.resume)
                        .keyboardShortcut(.return, modifiers: [.command, .shift])
                        .disabled(!store.canResume)
                } else {
                    Button("暫停壓縮", action: store.pause)
                        .keyboardShortcut(".", modifiers: .command)
                        .disabled(!store.isRunning || store.isStopping)
                }
            }
        }
    }
}
