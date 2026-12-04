import Combine
import Foundation

/// Completed work / total planned work. Weights stay fixed during a batch;
/// elapsed time and adaptive ETA estimates do not change completed work.
enum WorkloadProgress {
    static func fraction(
        for jobs: [VideoJob],
        progress: (VideoJob) -> Double = { $0.progress },
        weight: (VideoJob) -> Double
    ) -> Double {
        let selected = jobs.filter(\.isSelected)
        guard !selected.isEmpty else { return 0 }
        if selected.allSatisfy({ $0.state == .completed || $0.state == .skipped }) {
            return 1
        }

        let weights = selected.map { job -> Double in
            let value = weight(job)
            return value.isFinite && value > 0 ? value : 1
        }
        // Normalize before summing to avoid overflow with large workloads.
        let scale = weights.max() ?? 1
        var total = 0.0
        var completed = 0.0
        for (job, rawWeight) in zip(selected, weights) {
            let normalizedWeight = rawWeight / scale
            let fraction: Double
            switch job.state {
            case .completed, .skipped:
                fraction = 1
            case .compressing, .paused:
                let value = progress(job)
                fraction = value.isFinite ? min(1, max(0, value)) : 0
            default:
                fraction = 0
            }
            total += normalizedWeight
            completed += normalizedWeight * fraction
        }
        // Reserve 100% for successful completion/skip, including validation and
        // final output delivery. Failed/cancelled items remain unfinished work.
        return min(1.0.nextDown, max(0, completed / total))
    }
}

@MainActor
final class ArchiveJobProgress: ObservableObject {
    @Published var fraction = 0.0
    @Published var message: String?
}

final class ArchiveProgressGate: @unchecked Sendable {
    private let lock = NSLock()
    private var lastUpdate: TimeInterval = -.infinity

    func shouldSend() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastUpdate >= 0.2 else { return false }
        lastUpdate = now
        return true
    }
}
