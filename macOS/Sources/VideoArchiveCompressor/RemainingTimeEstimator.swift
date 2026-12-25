import Foundation

enum EstimatedWorkload: Hashable {
    case video(VideoEncoder)
    case audio(StandaloneAudioCodec)
    case image(raw: Bool)
    case copy
}

struct RemainingTimeBaselineInput {
    let workload: EstimatedWorkload
    let duration: TimeInterval?
    let frameRate: Double?
    let targetPixelCount: Int?
    let inputBytes: Int64
    let estimatedOutputBytes: Int64
    let sourceIsRemote: Bool
    let destinationIsRemote: Bool
    let stagesRemoteOutputLocally: Bool
    let encodingSpeed: EncodingSpeed
    let resourceUsageMode: ResourceUsageMode
}

struct RemainingTimeBaseline {
    let workload: EstimatedWorkload
    let seconds: TimeInterval
}

// Weight observations by work done, with a small prior for startup overhead.
struct WorkloadCalibration {
    private var expected = 5.0
    private var actual = 5.0
    var multiplier: Double { actual / expected }

    mutating func add(expected work: Double, elapsed: Double) {
        guard work > 0, elapsed > 0 else { return }
        let weight = min(work, 300)
        let decay = min(1, 900 / expected)
        expected = expected * decay + weight
        actual = actual * decay + weight * min(30, max(0.01, elapsed / work))
    }
}

enum RemainingTimeEstimator {
    private static let localReadBytesPerSecond = 350_000_000.0
    private static let localWriteBytesPerSecond = 300_000_000.0
    private static let remoteReadBytesPerSecond = 70_000_000.0
    private static let remoteWriteBytesPerSecond = 55_000_000.0

    static func baseline(for input: RemainingTimeBaselineInput) -> RemainingTimeBaseline {
        let readRate = input.sourceIsRemote
            ? remoteReadBytesPerSecond
            : localReadBytesPerSecond
        let writeRate = input.destinationIsRemote
            ? remoteWriteBytesPerSecond
            : localWriteBytesPerSecond
        let readSeconds = Double(max(0, input.inputBytes)) / readRate
        let writeSeconds = Double(max(0, input.estimatedOutputBytes)) / writeRate
        let seconds: TimeInterval

        switch input.workload {
        case .image(let raw):
            seconds = max(raw ? 2 : 0.4, readSeconds + writeSeconds)

        case .copy:
            let transferRate = min(readRate, writeRate)
            seconds = max(1, Double(max(0, input.inputBytes)) / transferRate)

        case .audio(let codec):
            let realtimeMultiple = codec == .wavPack ? 9.0 : 22.0
            let processingSeconds = (input.duration ?? 0) / realtimeMultiple
            let regularWork = max(processingSeconds, readSeconds, writeSeconds)
            seconds = max(2, regularWork * 1.08)

        case .video(let encoder):
            let duration = input.duration ?? 0
            let frameRate = max(1, input.frameRate ?? 30)
            let frameCount = duration * frameRate
            let pixels = Double(input.targetPixelCount ?? 1_920 * 1_080)
            let pixelFactor = min(4, max(0.2, pixels / Double(1_920 * 1_080)))
            let processingFPS: Double
            switch encoder {
            case .hevcX265: processingFPS = 24
            case .h264X264: processingFPS = 45
            case .av1SVT: processingFPS = 12
            case .hevcVideoToolbox: processingFPS = 90
            }
            let speedFactor: Double
            switch input.encodingSpeed {
            case .fastest: speedFactor = 1.8
            case .fast: speedFactor = 1.35
            case .balanced: speedFactor = 1
            case .quality: speedFactor = 0.7
            case .maximumQuality: speedFactor = 0.5
            }
            let resourceFactor: Double
            switch input.resourceUsageMode {
            case .responsive: resourceFactor = 0.8
            case .balanced: resourceFactor = 1
            case .maximum: resourceFactor = 1.15
            }
            let computeSeconds = frameCount > 0
                ? frameCount / (processingFPS * speedFactor * resourceFactor) * pixelFactor
                : max(readSeconds, 5)
            let encodeAndRead = max(computeSeconds, readSeconds)
            if input.stagesRemoteOutputLocally && input.destinationIsRemote {
                // Encoding and the final NAS write are serial when local staging is enabled.
                seconds = max(5, encodeAndRead + writeSeconds) * 1.06
            } else {
                // Direct output overlaps encoding with reads/writes; the slowest path dominates.
                seconds = max(5, encodeAndRead, writeSeconds) * 1.06
            }
        }

        return RemainingTimeBaseline(workload: input.workload, seconds: seconds)
    }

    static func observedTotalSeconds(
        baselineSeconds: TimeInterval,
        progress: Double,
        activeElapsed: TimeInterval
    ) -> TimeInterval? {
        guard baselineSeconds > 0, activeElapsed >= 3, progress >= 0.01 else { return nil }
        return activeElapsed / min(0.995, progress)
    }

    static func queueRemainingSeconds(
        individualRemainingSeconds: [TimeInterval],
        concurrency: Int
    ) -> TimeInterval? {
        let remaining = individualRemainingSeconds.filter { $0.isFinite && $0 > 0 }
        guard !remaining.isEmpty else { return nil }
        let lanes = max(1, concurrency)
        return max(remaining.max() ?? 0, remaining.reduce(0, +) / Double(lanes))
    }
}

enum RemainingTimeFormatter {
    static func string(from seconds: TimeInterval) -> String {
        let seconds = max(0, seconds)
        if seconds < 60 { return "少於 1 分鐘" }
        let minutes = Int(ceil(seconds / 60))
        if minutes < 60 { return "約 \(minutes) 分鐘" }
        let hours = minutes / 60
        let remainingMinutes = minutes % 60
        if remainingMinutes == 0 { return "約 \(hours) 小時" }
        return "約 \(hours) 小時 \(remainingMinutes) 分鐘"
    }
}
