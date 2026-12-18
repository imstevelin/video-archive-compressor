import AppKit
import Network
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
    @StateObject private var remote: RemoteControl
    @StateObject private var updates = AppUpdates()
    private let dockProgressController: DockProgressController

    init() {
        let environment = ProcessInfo.processInfo.environment
        let sessionURL = environment["VIDEO_ARCHIVE_DATA_DIR"].flatMap { path in
            path.isEmpty ? nil : URL(fileURLWithPath: path, isDirectory: true)
                .appendingPathComponent("compression-session.json")
        } ?? CompressionSessionPersistence.defaultFileURL()
        let loopbackOnly = environment["VIDEO_ARCHIVE_REMOTE_LOOPBACK_ONLY"] == "1"
        let testPort = loopbackOnly ? environment["VIDEO_ARCHIVE_REMOTE_LOOPBACK_PORT"]
            .flatMap(UInt16.init).flatMap(NWEndpoint.Port.init(rawValue:)) : nil
        let store = CompressorStore(sessionURL: sessionURL)
        _store = StateObject(wrappedValue: store)
        _remote = StateObject(wrappedValue: RemoteControl(
            store: store, directory: sessionURL.deletingLastPathComponent()
                .appendingPathComponent("RemoteControl", isDirectory: true),
            port: testPort ?? RemoteTransport.port,
            bindHost: loopbackOnly ? "127.0.0.1" : nil
        ))
        dockProgressController = DockProgressController(store: store)
    }

    var body: some Scene {
        Window("媒體專案壓縮工具", id: "main") {
            ContentView()
                .environmentObject(store)
                .environmentObject(updates)
                .environmentObject(remote)
                .task { updates.automaticCheck() }
                .onReceive(Timer.publish(every: 3600, on: .main, in: .common).autoconnect()) { _ in updates.automaticCheck() }
                .alert("發現新版本", isPresented: $updates.showConsent) {
                    Button("稍後", role: .cancel) {}
                    Button("下載並安裝") { updates.install(store: store) }
                        .disabled(store.isRunning || store.isScanning || store.isRelinking || updates.busy)
                } message: {
                    Text("版本 \(updates.available?.version ?? "")\n\(String((updates.available?.notes ?? "").prefix(2500)))\n\n同意後將下載、驗證安裝檔，關閉並重新開啟軟體。請先停止工作。")
                }
                .frame(minWidth: 840, minHeight: 500)
        }
        .defaultSize(width: 1_180, height: 760)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("關於媒體專案壓縮工具") { ArchiveWindowCoordinator.shared.openMainWindow?(); NSApp.activate(ignoringOtherApps: true); NotificationCenter.default.post(name: .showArchiveAbout, object: nil) }
                Button("檢查版本更新…") { ArchiveWindowCoordinator.shared.openMainWindow?(); NotificationCenter.default.post(name: .showArchiveAbout, object: nil); updates.check() }.disabled(updates.busy)
            }
            CommandGroup(replacing: .newItem) {
                Button(action: store.chooseSourceFolders) {
                    Label("加入封存專案資料夾…", systemImage: "folder.badge.plus")
                }
                    .keyboardShortcut("o", modifiers: .command)
                    .disabled(store.isRunning || store.isScanning)
            }
            CommandMenu("處理") {
                Button(action: store.scan) {
                    Label("掃描所有專案檔案", systemImage: "magnifyingglass")
                }
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(
                        store.sourceFolders.isEmpty
                            || store.isScanning
                            || store.isRunning
                    )
                Divider()
                Button(action: store.start) {
                    Label("開始封存已選取的檔案", systemImage: "play.fill")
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

extension Notification.Name { static let showArchiveAbout = Notification.Name("showArchiveAbout") }
