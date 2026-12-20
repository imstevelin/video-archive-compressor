import AppKit
import SwiftUI

@MainActor
final class AppUpdates: ObservableObject {
    @Published var automaticallyChecks: Bool {
        didSet { defaults.set(automaticallyChecks, forKey: "updates.autoCheck") }
    }
    @Published var status = "查看目前版本或檢查更新。"
    @Published var busy = false
    @Published var installing = false
    @Published var progress: Double = 0
    @Published var available: ReleaseUpdate?
    @Published var showConsent = false
    private var task: Task<Void, Never>?
    private let defaults: UserDefaults
    let installed = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        automaticallyChecks = defaults.object(forKey: "updates.autoCheck") as? Bool ?? true
    }
    func automaticCheck() {
        guard automaticallyChecks, !busy else { return }
        let last = defaults.object(forKey: "updates.lastCheck") as? Date ?? .distantPast
        if Date().timeIntervalSince(last) >= 86400 { check(manual: false) }
    }
    func check(manual: Bool = true) {
        guard !busy else { return }
        busy = true; status = "正在檢查新版本…"
        task = Task {
            defer { busy = false }
            do {
                let result = try await ReleaseUpdater().check(installed: installed, token: nil)
                defaults.set(Date(), forKey: "updates.lastCheck")
                available = result
                if let result {
                    status = "發現新版本 \(result.version)。"
                    showConsent = true
                } else { status = "目前已是最新正式版本（\(installed)）。" }
            } catch {
                status = "檢查失敗：\(error.localizedDescription)"
                // Throttle failed automatic requests, too. Manual checks always remain available.
                if !manual { defaults.set(Date(), forKey: "updates.lastCheck") }
            }
        }
    }
    func install(store: CompressorStore) {
        guard let update = available, !busy else { return }
        guard !store.isRunning, !store.isScanning, !store.isRelinking, !store.isStopping else {
            status = "請先完成或停止目前工作，再安裝更新。"; return
        }
        busy = true; installing = true; progress = 0
        task = Task {
            defer { busy = false; installing = false }
            var folder: URL?
            var staged: URL?
            do {
                let work = FileManager.default.temporaryDirectory.appendingPathComponent("ArchiveUpdate-" + UUID().uuidString)
                folder = work
                try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
                let archive = work.appendingPathComponent("update.zip")
                status = "正在下載 \(update.version)…"
                let updater = ReleaseUpdater { [weak self] value in
                    Task { @MainActor [weak self] in self?.progress = value }
                }
                try await updater.download(update, token: nil, to: archive)
                try Task.checkCancellation()
                status = "正在驗證並準備安裝…"
                let target = Bundle.main.bundleURL
                let helper = try await Task.detached {
                    try MacUpdateInstaller.prepare(archive: archive, work: work, target: target, version: update.version)
                }.value
                staged = helper.staged
                // Work may have started while the file downloaded. Never interrupt an archive job.
                guard !store.isRunning, !store.isScanning, !store.isRelinking, !store.isStopping else {
                    try? FileManager.default.removeItem(at: helper.staged)
                    throw UpdateFailure.invalid("目前有工作正在執行，已取消安裝。請在工作結束後重試。")
                }
                try Task.checkCancellation()
                store.saveSessionNow()
                try MacUpdateInstaller.launch(helper: helper)
                staged = nil
                folder = nil // helper owns its files until the next launch; logs/backup survive failures.
                NSApplication.shared.terminate(nil)
            } catch {
                status = Task.isCancelled ? "已取消下載更新。" : "更新失敗：\(error.localizedDescription)"
            }
            if let staged { try? FileManager.default.removeItem(at: staged) }
            if let folder { try? FileManager.default.removeItem(at: folder) }
        }
    }
    func cancel() { task?.cancel() }
}

struct AboutView: View {
    @EnvironmentObject private var updates: AppUpdates
    @EnvironmentObject private var store: CompressorStore
    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                VStack(spacing: 9) {
                    Image(nsImage: NSApplication.shared.applicationIconImage)
                        .resizable().frame(width: 104, height: 104)
                        .accessibilityHidden(true)
                    Text("媒體專案壓縮工具").font(.largeTitle.bold())
                    Text("版本 \(updates.installed)")
                        .font(.callout.monospacedDigit().weight(.medium))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 12).padding(.vertical, 4)
                        .background(Color.accentColor.opacity(0.1), in: Capsule())
                        .textSelection(.enabled)
                    Text("封存影片、音訊、照片與 RAW，保留專案結構與附件，並驗證輸出。")
                        .foregroundStyle(.secondary).multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 4)
                }
                .padding(.vertical, 10)

                GroupBox {
                    HStack {
                        Text(updates.status).textSelection(.enabled)
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        if updates.installing {
                            Button("取消下載") { updates.cancel() }
                        } else {
                            Button("檢查版本更新") { updates.check() }.disabled(updates.busy)
                            if updates.available != nil {
                                Button("下載並安裝…") { updates.showConsent = true }
                                    .applyingProminentGlassButtonStyle().disabled(updates.busy)
                            }
                        }
                    }
                    if updates.installing { ProgressView(value: updates.progress) }
                    Divider()
                    Toggle(isOn: $updates.automaticallyChecks) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("自動檢查版本更新")
                            Text("每天檢查一次，安裝前會詢問。更新後保留設定與工作紀錄。")
                                .font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .toggleStyle(.switch)
                    .onChange(of: updates.automaticallyChecks) { _, enabled in
                        if enabled { updates.automaticCheck() }
                    }
                } label: {
                    Label("版本更新", systemImage: "arrow.triangle.2.circlepath")
                }

                GroupBox {
                    LabeledContent("作者", value: "林久翔")
                    Divider()
                    LabeledContent("聯絡信箱") {
                        Link("imstevelin@gmail.com", destination: URL(string: "mailto:imstevelin@gmail.com")!)
                    }
                    Divider()
                    LabeledContent("專案網站") {
                        Link(destination: URL(string: ReleaseProtocol.project)!) {
                            Label("GitHub 專案", systemImage: "arrow.up.right.square")
                        }
                    }
                } label: {
                    Label("開發者與支援", systemImage: "person.crop.circle")
                }
            }
            .frame(maxWidth: 600)
            .padding(28)
            .frame(maxWidth: .infinity)
        }
        .background(LinearGradient(colors: [Color.accentColor.opacity(0.08), .clear], startPoint: .top, endPoint: .center))
    }
}
