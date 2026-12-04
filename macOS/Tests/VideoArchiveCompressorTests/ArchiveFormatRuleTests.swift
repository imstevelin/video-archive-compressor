import XCTest
@testable import VideoArchiveCompressor

final class ArchiveFormatRuleTests: XCTestCase {
    func testFormatOverridesSurvivePersistenceAndResetIndependently() throws {
        let source = SourceFolder(url: URL(fileURLWithPath: "/synthetic/project"))
        func job(_ name: String) -> VideoJob {
            VideoJob(sourceFolder: source, sourceURL: source.url.appendingPathComponent(name),
                relativePath: name, originalBytes: 10_000_000)
        }
        var settings = CompressionSettings()
        settings.apply(.custom)
        settings.archiveProfiles = [
            EncodingRecipe.custom.rawValue: [
                "mov": ArchiveFormatRule(videoEncoder: .h264X264, container: .mkv, crf: 19),
                "mp4": ArchiveFormatRule(action: .copy),
                "wav": ArchiveFormatRule(standaloneCodec: .opus, standaloneBitrate: 128),
                "flac": ArchiveFormatRule(action: .encode, standaloneCodec: .wavPack),
                "dng": ArchiveFormatRule(rawDistance: 0.8, rawEffort: 6),
                "jpg": ArchiveFormatRule(imageQuality: 72)
            ],
            EncodingRecipe.highQuality.rawValue: ["mov": ArchiveFormatRule(crf: 15)]
        ]
        let data = try JSONEncoder().encode(settings)
        settings = try JSONDecoder().decode(CompressionSettings.self, from: data)
        func plan(_ name: String) -> SmartJobPlan { SmartCompressionPlanner.plan(for: job(name), baseSettings: settings) }

        let mov = plan("camera.MOV")
        XCTAssertEqual(mov.videoSettings?.videoEncoder, .h264X264)
        XCTAssertEqual(mov.videoSettings?.container, .mkv)
        XCTAssertEqual(mov.videoSettings?.crf, 19)
        XCTAssertEqual(plan("clip.mp4").actionKind, .copy)
        XCTAssertEqual(plan("clip.mkv").videoSettings?.container, .mp4)
        XCTAssertEqual(plan("clip.wav").audioSettings?.bitrateKbps, 128)
        XCTAssertEqual(plan("clip.flac").audioSettings?.codec, .wavPack)
        XCTAssertEqual(plan("clip.mp3").actionKind, .copy)
        XCTAssertEqual(plan("photo.jpg").imageQuality, 72)
        let raw = plan("photo.dng")
        XCTAssertEqual(raw.rawDistance, 0.8)
        XCTAssertEqual(raw.rawEffort, 6)
        XCTAssertTrue(OutputPathBuilder.finalURL(for: job("photo.dng"), root: source.url, plan: raw)
            .lastPathComponent.contains("d0.8"))
        XCTAssertEqual(plan("notes.txt").actionKind, .copy)

        settings.apply(.highQuality)
        XCTAssertEqual(plan("clip.mov").videoSettings?.crf, 15)
        XCTAssertEqual(plan("clip.mp4").actionKind, .videoTranscode)
        settings.apply(.custom)
        settings.archiveProfiles?[EncodingRecipe.custom.rawValue]?["mov"] = nil
        XCTAssertEqual(plan("clip.mov").videoSettings?.crf, 22)
        XCTAssertEqual(plan("clip.mp4").actionKind, .copy)
        settings.archiveProfiles?[EncodingRecipe.custom.rawValue] = nil
        XCTAssertEqual(plan("clip.mp4").actionKind, .videoTranscode)
        XCTAssertEqual(plan("clip.wav").audioSettings?.bitrateKbps, 96)
    }

    func testLegacyVideoAndAudioPreferencesMigrateToThePreviouslySelectedRecipe() throws {
        var legacy = try JSONDecoder().decode(CompressionSettings.self, from: JSONEncoder().encode(CompressionSettings()))
        legacy.apply(.spaceSaver)
        legacy.videoEncoder = .av1SVT
        legacy.frameRate = .fps60
        legacy.preserveMetadata = false
        legacy.migrateLegacyFormatSettings()
        XCTAssertEqual(legacy.formatRule(for: "mov")?.videoEncoder, .av1SVT)
        XCTAssertEqual(legacy.formatRule(for: "mp4")?.frameRate, .fps60)
        XCTAssertEqual(legacy.formatRule(for: "wav")?.preserveMetadata, false)
        legacy.apply(.custom)
        XCTAssertNil(legacy.formatRule(for: "mov"))
        XCTAssertTrue(legacy.preserveMetadata)
    }
}
