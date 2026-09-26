// Streaming integer pixel comparison: bounded memory, no Python per-sample loop.
import Foundation
let args = CommandLine.arguments
guard args.count == 3 else { fatalError("Usage: compare-pixels original.yuv optimized.yuv") }
let first = try FileHandle(forReadingFrom: URL(fileURLWithPath: args[1]))
let second = try FileHandle(forReadingFrom: URL(fileURLWithPath: args[2]))
var maximum = 0
var absolute: UInt64 = 0
var samples: UInt64 = 0
var changed: UInt64 = 0
while let original = try first.read(upToCount: 1024 * 1024), !original.isEmpty {
    guard let optimized = try second.read(upToCount: original.count), original.count == optimized.count,
          original.count % 2 == 0 else { fatalError("Raw stream size mismatch") }
    original.withUnsafeBytes { left in
        optimized.withUnsafeBytes { right in
            let a = left.bindMemory(to: UInt16.self), b = right.bindMemory(to: UInt16.self)
            for index in 0..<a.count {
                let difference = abs(Int(UInt16(littleEndian: a[index])) - Int(UInt16(littleEndian: b[index])))
                maximum = max(maximum, difference)
                absolute += UInt64(difference)
                if difference != 0 { changed += 1 }
            }
            samples += UInt64(a.count)
        }
    }
}
guard samples > 0, (try second.read(upToCount: 1))?.isEmpty != false else { fatalError("Empty/mismatched stream") }
let report: [String: Any] = ["max_10bit_units": maximum, "mean_10bit_units": Double(absolute) / Double(samples),
                           "changed_fraction": Double(changed) / Double(samples), "samples": samples]
FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: report, options: .sortedKeys))
FileHandle.standardOutput.write(Data("\n".utf8))
