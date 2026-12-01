import Foundation

enum MacUpdateInstaller {
    struct Prepared { let script: URL; let staged: URL; let work: URL }
    static func shellQuote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    static func run(_ command: String, _ args: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command); process.arguments = args
        let pipe = Pipe(); process.standardOutput = pipe; process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw UpdateFailure.invalid("更新驗證失敗：\(String(decoding: data.prefix(2000), as: UTF8.self))") }
        return String(decoding: data, as: UTF8.self)
    }
    static func prepare(archive: URL, work: URL, target: URL, version: String) throws -> Prepared {
        guard target.pathExtension == "app", FileManager.default.isWritableFile(atPath: target.deletingLastPathComponent().path) else {
            throw UpdateFailure.invalid("目前安裝位置無法寫入，請將 App 移至可寫入的位置後重試。")
        }
        let entries = try run("/usr/bin/unzip", ["-Z1", archive.path]).split(separator: "\n")
        guard !entries.isEmpty, entries.allSatisfy({ entry in
            !entry.hasPrefix("/") && !entry.split(separator: "/").contains("..")
        }) else { throw UpdateFailure.invalid("安裝壓縮檔包含無效路徑。") }
        let unpack = work.appendingPathComponent("unpacked")
        try FileManager.default.createDirectory(at: unpack, withIntermediateDirectories: true)
        _ = try run("/usr/bin/ditto", ["-x", "-k", archive.path, unpack.path])
        let apps = try FileManager.default.contentsOfDirectory(at: unpack, includingPropertiesForKeys: nil).filter { $0.pathExtension == "app" }
        guard apps.count == 1, let app = apps.first, let bundle = Bundle(url: app),
              bundle.bundleIdentifier == "local.videotools.archive-compressor",
              bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == version else {
            throw UpdateFailure.invalid("安裝檔的 App 識別或版本不符。")
        }
        if let minimum = bundle.object(forInfoDictionaryKey: "LSMinimumSystemVersion") as? String {
            let parts = minimum.split(separator: ".").compactMap { Int($0) }
            guard !parts.isEmpty, ProcessInfo.processInfo.isOperatingSystemAtLeast(
                OperatingSystemVersion(majorVersion: parts[0], minorVersion: parts.count > 1 ? parts[1] : 0,
                    patchVersion: parts.count > 2 ? parts[2] : 0)) else {
                throw UpdateFailure.invalid("此版本需要 macOS \(minimum) 或更新版本。")
            }
        }
        _ = try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
        let identifier = UUID().uuidString
        let staged = target.deletingLastPathComponent().appendingPathComponent(".archive-update-\(identifier).app")
        let backup = target.deletingLastPathComponent().appendingPathComponent(".archive-backup-\(identifier).app")
        do {
            _ = try run("/usr/bin/ditto", [app.path, staged.path])
            _ = try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", staged.path])
            let script = work.appendingPathComponent("install.sh")
            let text = """
            #!/bin/sh
            exec >>\(shellQuote(work.appendingPathComponent("install.log").path)) 2>&1
            target=\(shellQuote(target.path))
            staged=\(shellQuote(staged.path))
            backup=\(shellQuote(backup.path))
            count=0
            while kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null; do
              count=$((count + 1))
              if [ "$count" -gt 120 ]; then echo 'ERROR: application did not exit'; exit 1; fi
              sleep 1
            done
            if ! /bin/mv "$target" "$backup"; then echo 'ERROR: cannot back up application'; exit 1; fi
            if ! /bin/mv "$staged" "$target"; then
              /bin/mv "$backup" "$target"
              /usr/bin/open "$target"
              echo 'ERROR: restored original application'
              exit 1
            fi
            if ! /usr/bin/open "$target"; then
              /bin/mv "$target" "$staged"
              /bin/mv "$backup" "$target"
              /usr/bin/open "$target"
              echo 'ERROR: launch failed; restored original application'
              exit 1
            fi
            echo 'SUCCESS: updated application; previous version retained at' "$backup"
            """
            try text.write(to: script, atomically: true, encoding: .utf8)
            return Prepared(script: script, staged: staged, work: work)
        } catch { try? FileManager.default.removeItem(at: staged); throw error }
    }
    static func launch(helper: Prepared) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [helper.script.path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run()
    }
}
