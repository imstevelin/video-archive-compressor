import Darwin
import Foundation

// Verifies the actual bundle backend using the same service as the GUI.
// Explicit CLI inputs only; never restores or starts a saved queue.
enum GPUAppDiagnostics {
    static func run(input: URL, output: URL) async -> Never {
        do {
            let service = FFmpegService(searchDirectories: [])
            guard service.metalFFmpegURL != nil else {
                throw FFmpegServiceError.launchFailed("GPU helper not bundled")
            }
            let source = try await service.probe(input)
            var settings = CompressionSettings()
            settings.enableMetalSoftwareScaling = true
            guard FFmpegService.canUseMetalScaling(settings: settings, input: source) else {
                throw FFmpegServiceError.validationFailed("Diagnostic input must support GPU downscaling")
            }
            try await service.transcode(input: input, output: output, settings: settings,
                inputMetadata: source, duration: source.duration, progress: { _ in })
            let result = try await service.probe(output)
            guard result.codec == "hevc", result.width == 1920, result.height == 1080,
                  result.isHigherThanEightBit == source.isHigherThanEightBit,
                  (result.pixelFormat?.contains("422") == source.pixelFormat?.contains("422")),
                  result.audioStreamCount == source.audioStreamCount,
                  result.colorRange == source.colorRange,
                  result.colorTransfer == source.colorTransfer,
                  result.colorPrimaries == source.colorPrimaries,
                  result.colorMatrix == source.colorMatrix else {
                throw FFmpegServiceError.validationFailed("Bundle output failed metadata validation")
            }
            let report: [String: Any] = ["bundle": Bundle.main.bundleIdentifier ?? "", "encoder": "libx265",
                "filter": "metal_scale", "width": result.width!, "height": result.height!,
                "input_pixel_format": source.pixelFormat ?? "", "pixel_format": result.pixelFormat ?? "", "audio_streams": result.audioStreamCount,
                "duration": result.duration ?? 0, "color_transfer": result.colorTransfer ?? ""]
            let data = try JSONSerialization.data(withJSONObject: report, options: .sortedKeys)
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data("\n".utf8))
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("GPU bundle diagnostic failed: \(error)\n".utf8))
            exit(1)
        }
    }
}
