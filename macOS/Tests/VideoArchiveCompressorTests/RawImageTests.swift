import Foundation
import XCTest
@testable import VideoArchiveCompressor

final class RawImageTests: XCTestCase {
    func testProjectRawSamples() async throws {
        guard let path = ProcessInfo.processInfo.environment["RAW_BENCHMARK_DIRECTORY"] else {
            throw XCTSkip("Set RAW_BENCHMARK_DIRECTORY to an isolated directory of RAW test copies")
        }
        let root = URL(fileURLWithPath: path)
        let filter = ProcessInfo.processInfo.environment["RAW_BENCHMARK_FILTER"]
        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { RawImageSupport.contains($0) && (filter == nil || $0.pathExtension.lowercased() == filter!) }.sorted { $0.path < $1.path }
        XCTAssertFalse(files.isEmpty)
        let outputs = root.appendingPathComponent("results")
        try FileManager.default.createDirectory(at: outputs, withIntermediateDirectories: true)
        let report = outputs.appendingPathComponent("benchmark.json")
        let previous = (try? JSONSerialization.jsonObject(with: Data(contentsOf: report))) as? [[String: Any]] ?? []
        let names = Set(files.map(\.lastPathComponent))
        var results = previous.filter { !names.contains($0["source"] as? String ?? "") }
        for input in files {
            let original = try Data(contentsOf: input)
            for recipe in EncodingRecipe.allCases {
                let target = outputs.appendingPathComponent(input.lastPathComponent + "-" + recipe.id)
                    .appendingPathExtension(RawImageSupport.outputExtension(recipe))
                try? FileManager.default.removeItem(at: target)
                var result: [String: Any] = ["source": input.lastPathComponent, "recipe": recipe.id, "input_bytes": original.count]
                do {
                    try await RawImageCompressionService.compress(input: input, output: target, recipe: recipe, runner: FFmpegService())
                    let size = try target.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                    result["encoded_bytes"] = size
                    result["would_keep_original"] = !RawImageSupport.meetsSavings(inputBytes: Int64(original.count), outputBytes: Int64(size))
                    print("PROJECT RAW \(input.lastPathComponent) \(recipe): \(original.count) → \(size) bytes")
                } catch {
                    result["fallback_reason"] = error.localizedDescription
                    result["would_keep_original"] = true
                    print("PROJECT RAW \(input.lastPathComponent) \(recipe): fallback \(error.localizedDescription)")
                }
                results.append(result)
                try JSONSerialization.data(withJSONObject: results, options: [.prettyPrinted, .sortedKeys])
                    .write(to: outputs.appendingPathComponent("benchmark.json"), options: .atomic)
            }
            // Compare the original requested rendered-lossless .jxl on the same actual photo.
            if ProcessInfo.processInfo.environment["COMPARE_RENDERED_JXL"] == "1", input.pathExtension.lowercased() == "arw" {
                let raster = outputs.appendingPathComponent(input.lastPathComponent + "-rendered.ppm")
                let jxl = outputs.appendingPathComponent(input.lastPathComponent + "-rendered-lossless.jxl")
                let runner = FFmpegService()
                try? FileManager.default.removeItem(at: raster)
                try? FileManager.default.removeItem(at: jxl)
                try await runner.runHelper(executable: RawImageCompressionService.tool("dnglab"), arguments: ["process-raw",
                    "--color-space", "srgb", "--denoise-luma", "0", "--denoise-chroma", "0", "--sharpen", "0", input.path, raster.path])
                try await runner.runHelper(executable: RawImageCompressionService.tool("cjxl"),
                    arguments: [raster.path, jxl.path, "--distance", "0", "--effort", "7", "--container=1"])
                let bytes = try jxl.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                results.append(["source": input.lastPathComponent, "recipe": "rendered_lossless_jxl_comparison",
                    "input_bytes": original.count, "encoded_bytes": bytes, "would_keep_original": bytes >= original.count])
                try? FileManager.default.removeItem(at: raster)
            }
            XCTAssertEqual(try Data(contentsOf: input), original)
            try JSONSerialization.data(withJSONObject: results, options: [.prettyPrinted, .sortedKeys])
                .write(to: outputs.appendingPathComponent("benchmark.json"), options: .atomic)
        }
    }

    @MainActor
    func testRawEstimatesRespectPresetOverheadActualResultsAndMixedSelection() {
        let source = SourceFolder(url: URL(fileURLWithPath: "/estimate"))
        var raw = VideoJob(sourceFolder: source, sourceURL: source.url.appendingPathComponent("photo.ARW"), relativePath: "photo.ARW", originalBytes: 25_000_000)
        let jpeg = VideoJob(sourceFolder: source, sourceURL: source.url.appendingPathComponent("photo.jpg"), relativePath: "photo.jpg", originalBytes: 2_000_000)
        let attachment = VideoJob(sourceFolder: source, sourceURL: source.url.appendingPathComponent("notes.txt"), relativePath: "notes.txt", originalBytes: 1_000_000)
        var settings = CompressionSettings()
        var estimates: [Int64] = []
        for recipe in EncodingRecipe.allCases {
            settings.qualityRecipe = recipe
            estimates.append(SmartCompressionPlanner.estimatedOutputBytes(for: raw, baseSettings: settings))
            XCTAssertEqual(SmartCompressionPlanner.estimatedOutputBytes(for: jpeg, baseSettings: settings), jpeg.originalBytes)
            XCTAssertEqual(SmartCompressionPlanner.estimatedOutputBytes(for: attachment, baseSettings: settings), attachment.originalBytes)
            XCTAssertEqual(RawImageSupport.estimatedOutputBytes(originalBytes: 100_000, recipe: recipe), 100_000)
            XCTAssertEqual(RawImageSupport.estimatedOutputBytes(originalBytes: 170_000, recipe: recipe), 170_000)
            XCTAssertEqual(RawImageSupport.estimatedOutputBytes(originalBytes: 0, recipe: recipe), 0)
            let large = RawImageSupport.estimatedOutputBytes(originalBytes: .max, recipe: recipe)
            XCTAssertGreaterThan(large, 0); XCTAssertLessThan(large, Int64.max)
        }
        XCTAssertEqual(estimates, [13_750_000, 8_750_000, 4_500_000, 8_750_000])
        let store = CompressorStore(sessionURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json"))
        store.jobs = [raw, jpeg, attachment]
        store.settings.qualityRecipe = .balanced
        XCTAssertEqual(store.totalInputBytes, 28_000_000)
        XCTAssertEqual(store.estimatedOutputBytes, 11_750_000)
        store.settings.qualityRecipe = .spaceSaver
        XCTAssertEqual(store.estimatedOutputBytes, 7_500_000)
        raw.state = .completed; raw.outputBytes = 7_563_388
        XCTAssertEqual(SmartCompressionPlanner.estimatedOutputBytes(for: raw, baseSettings: settings), 7_563_388)
        raw.outputBytes = raw.originalBytes // The encoder copied an unsupported/ineffective source.
        XCTAssertEqual(SmartCompressionPlanner.estimatedOutputBytes(for: raw, baseSettings: settings), raw.originalBytes)
    }

    func testRawPresetParametersAndSavingsBoundary() {
        XCTAssertEqual(EncodingRecipe.allCases.map { RawImageSupport.distance($0) }, ["0.2", "0.5", "1.0", "0.5"])
        for recipe in EncodingRecipe.allCases {
            XCTAssertEqual(RawImageSupport.outputExtension(recipe), "dng")
            XCTAssertTrue(RawImageSupport.summary(recipe).contains("有損 DNG"))
        }
        XCTAssertTrue(RawImageSupport.meetsSavings(inputBytes: 100, outputBytes: 95))
        XCTAssertFalse(RawImageSupport.meetsSavings(inputBytes: 100, outputBytes: 96))
        XCTAssertTrue(RawImageSupport.meetsSavings(inputBytes: 101, outputBytes: 95))
        XCTAssertFalse(RawImageSupport.meetsSavings(inputBytes: 101, outputBytes: 96))
        XCTAssertFalse(RawImageSupport.meetsSavings(inputBytes: 100, outputBytes: 0))
        XCTAssertFalse(RawImageSupport.meetsSavings(inputBytes: 0, outputBytes: 1))
        XCTAssertTrue(RawImageSupport.meetsSavings(inputBytes: .max, outputBytes: .max / 2))
        XCTAssertFalse(RawImageSupport.meetsSavings(inputBytes: .max, outputBytes: .max))
    }

    @MainActor
    func testRawArchivePublishesDNGAndRejectsOnlyFourPercentSavings() async throws {
        guard ProcessInfo.processInfo.environment["RUN_RAW_TESTS"] == "1" else { throw XCTSkip("Enable RAW integration runtime") }
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Tests/Fixtures/synthetic-bayer.dng")
        let data = try Data(contentsOf: fixture)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("RAW capacity \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for recipe in EncodingRecipe.allCases {
            let trial = directory.appendingPathComponent("trial-" + recipe.id + ".dng")
            try await RawImageCompressionService.compress(input: fixture, output: trial, recipe: recipe, runner: FFmpegService())
            let encodedSize = try trial.resourceValues(forKeys: [.fileSizeKey]).fileSize!
            let source = directory.appendingPathComponent("source-" + recipe.id)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            var padded = data
            padded.append(Data(repeating: 0, count: 512 * 1024))
            try padded.write(to: source.appendingPathComponent("photo.dng"))
            var near = data
            near.append(Data(repeating: 0, count: max(0, Int(ceil(Double(encodedSize) / 0.96)) - data.count)))
            try near.write(to: source.appendingPathComponent("near.dng"))
            let store = CompressorStore(sessionURL: directory.appendingPathComponent(recipe.id + ".json"))
            store.settings.qualityRecipe = recipe
            store.addSourceFolders([source]); store.scan()
            while store.isScanning { try await Task.sleep(for: .milliseconds(20)) }
            store.start()
            while store.isRunning { try await Task.sleep(for: .milliseconds(20)) }
            let photo = try XCTUnwrap(store.jobs.first { $0.displayName == "photo.dng" })
            let output = try XCTUnwrap(photo.outputURL)
            XCTAssertEqual(photo.state, .completed)
            XCTAssertTrue(output.lastPathComponent.contains("lossy-dng-d" + RawImageSupport.distance(recipe)))
            XCTAssertTrue(RawImageSupport.meetsSavings(inputBytes: photo.originalBytes, outputBytes: photo.outputBytes!))
            let kept = try XCTUnwrap(store.jobs.first { $0.displayName == "near.dng" })
            XCTAssertEqual(kept.state, .completed)
            XCTAssertEqual(kept.outputURL?.lastPathComponent, "near.dng")
            XCTAssertTrue(kept.message?.contains("容量無改善") == true, kept.message ?? "")
            XCTAssertEqual(try Data(contentsOf: kept.outputURL!), near)
            XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent("photo.dng")), padded)
        }
    }

    func testRawExtensionsAndRecipeDescriptions() {
        for ext in ["ARW", "cr3", "nef", "raf", "orf", "rw2", "pef", "dng"] {
            let url = URL(fileURLWithPath: "/photos/test.\(ext)")
            XCTAssertTrue(RawImageSupport.contains(url))
            XCTAssertTrue(ImageFileSupport.isSupported(url))
        }
        XCTAssertFalse(RawImageSupport.contains(URL(fileURLWithPath: "/photos/test.jpg")))
        XCTAssertEqual(RawImageSupport.outputExtension(.highQuality), "dng")
        XCTAssertEqual(RawImageSupport.outputExtension(.balanced), "dng")
        XCTAssertTrue(RawImageSupport.summary(.balanced).contains("保留 RAW 調整能力"))
    }

    func testRawPlansUseDistinctExtensionsAndProtectSources() {
        let source = SourceFolder(url: URL(fileURLWithPath: "/photos"))
        let root = URL(fileURLWithPath: "/archive")
        for ext in ["arw", "nef", "cr3", "dng"] {
            let job = VideoJob(sourceFolder: source, sourceURL: source.url.appendingPathComponent("sub/photo.\(ext)"),
                relativePath: "sub/photo.\(ext)", originalBytes: 100000)
            XCTAssertEqual(job.mediaRole, .image)
            XCTAssertTrue(job.mediaRole.protectsOriginalFromAutomaticDeletion)
            for recipe in EncodingRecipe.allCases {
                var settings = CompressionSettings()
                settings.qualityRecipe = recipe
                let plan = SmartCompressionPlanner.plan(for: job, baseSettings: settings)
                XCTAssertEqual(plan.rawRecipe, recipe)
                let path = OutputPathBuilder.finalURL(for: job, root: root, plan: plan)
                XCTAssertEqual(path.pathExtension, RawImageSupport.outputExtension(recipe))
                XCTAssertTrue(path.path.contains("/archive/sub/photo.\(ext)-"))
                XCTAssertNotEqual(path.lastPathComponent, job.sourceURL.lastPathComponent)
            }
        }
    }

    @MainActor
    func testRawArchiveFallbackKeepsOriginalNameAndContent() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("RAW fallback \(UUID().uuidString)")
        let source = directory.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = source.appendingPathComponent("unsupported.ARW")
        let data = Data("unsupported raw payload".utf8)
        try data.write(to: input)
        let store = CompressorStore(sessionURL: directory.appendingPathComponent("session.json"))
        store.addSourceFolders([source])
        store.scan()
        while store.isScanning { try await Task.sleep(for: .milliseconds(20)) }
        store.start()
        while store.isRunning { try await Task.sleep(for: .milliseconds(20)) }
        let job = try XCTUnwrap(store.jobs.first)
        XCTAssertEqual(job.state, .completed)
        let output = try XCTUnwrap(job.outputURL)
        XCTAssertEqual(output.lastPathComponent, input.lastPathComponent)
        XCTAssertEqual(try Data(contentsOf: output), data)
        XCTAssertEqual(try Data(contentsOf: input), data)
    }

    func testAllRawRecipesEncodeAndDecode() async throws {
        guard ProcessInfo.processInfo.environment["RUN_RAW_TESTS"] == "1" else {
            throw XCTSkip("Set RUN_RAW_TESTS=1 with the packaged RAW runtime to run codec integration tests")
        }
        let defaultFixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Tests/Fixtures/synthetic-bayer.dng")
        let fixture = ProcessInfo.processInfo.environment["RAW_TEST_INPUT"].map { URL(fileURLWithPath: $0) } ?? defaultFixture
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("RAW 測試 \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let before = try Data(contentsOf: fixture)
        for recipe in EncodingRecipe.allCases {
            let output = directory.appendingPathComponent(recipe.id).appendingPathExtension(RawImageSupport.outputExtension(recipe))
            try await RawImageCompressionService.compress(input: fixture, output: output, recipe: recipe, runner: FFmpegService())
            let count = try Data(contentsOf: output).count
            XCTAssertGreaterThan(count, 100)
            XCTAssertEqual(output.pathExtension, "dng")
            print("RAW \(fixture.lastPathComponent) \(recipe): \(before.count) → \(count) bytes")
        }
        XCTAssertEqual(try Data(contentsOf: fixture), before)
        let invalid = directory.appendingPathComponent("invalid.ARW")
        try Data("not a raw file".utf8).write(to: invalid)
        do {
            try await RawImageCompressionService.compress(input: invalid,
                output: directory.appendingPathComponent("invalid.dng"), recipe: .balanced, runner: FFmpegService())
            XCTFail("Invalid RAW must fail and allow the archive engine to copy the original")
        } catch { }
    }
}
