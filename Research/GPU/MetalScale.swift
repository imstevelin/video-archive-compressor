// Research-only planar 10-bit YUV scaler. GPU compute + FFmpeg software encoding.
import Foundation
import Metal
import Darwin

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}
func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000 }
let started = now()
let args = CommandLine.arguments
guard (args.count == 5 || args.count == 7),
      let iw = Int(args[1]), let ih = Int(args[2]),
      let ow = Int(args[3]), let oh = Int(args[4]),
      [iw, ih, ow, oh].allSatisfy({ $0 > 0 && $0 <= 8192 && $0 % 4 == 0 }),
      ow <= iw, oh <= ih else {
    fail("Usage: metal-scale inputWidth inputHeight outputWidth outputHeight [--buffers 1..3] (multiples of 4, <=8192, downscale only)")
}
let bufferCount = args.count == 7 ? Int(args[6]) ?? 0 : 3
guard (1...3).contains(bufferCount), args.count != 7 || args[5] == "--buffers" else { fail("--buffers must be 1..3") }
signal(SIGPIPE, SIG_IGN)
guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
    fail("A Metal GPU is required; CPU fallback is intentionally disabled")
}
let source = """
#include <metal_stdlib>
using namespace metal;
struct Dimensions { uint iw; uint ih; uint ow; uint oh; uint taps; };
struct Tap { uint index; float weight; };
kernel void horizontal(device const ushort *src [[buffer(0)]], device float *dst [[buffer(1)]],
                       constant Dimensions &d [[buffer(2)]], device const Tap *table [[buffer(3)]],
                       uint2 p [[thread_position_in_grid]]) {
    if (p.x >= d.ow || p.y >= d.ih) return;
    float total=0;
    for(uint t=0; t<d.taps; ++t) {
        Tap tap=table[p.x*d.taps+t];
        total += float(src[p.y*d.iw+tap.index])*tap.weight;
    }
    dst[p.y*d.ow+p.x]=total;
}
kernel void vertical(device const float *src [[buffer(0)]], device ushort *dst [[buffer(1)]],
                     constant Dimensions &d [[buffer(2)]], device const Tap *table [[buffer(3)]],
                     uint2 p [[thread_position_in_grid]]) {
    if (p.x >= d.ow || p.y >= d.oh) return;
    float total=0;
    for(uint t=0; t<d.taps; ++t) {
        Tap tap=table[p.y*d.taps+t];
        total += src[tap.index*d.ow+p.x]*tap.weight;
    }
    dst[p.y*d.ow+p.x]=ushort(clamp(round(total),0.0f,1023.0f));
}
"""
let horizontal: MTLComputePipelineState
let vertical: MTLComputePipelineState
do {
    let library = try device.makeLibrary(source: source, options: nil)
    horizontal = try device.makeComputePipelineState(function: library.makeFunction(name: "horizontal")!)
    vertical = try device.makeComputePipelineState(function: library.makeFunction(name: "vertical")!)
} catch { fail("Metal compile failed: \(error)") }
struct Tap { var index: UInt32; var weight: Float }
struct AxisTable { let buffer: MTLBuffer; let taps: Int }
func axisTable(input: Int, output: Int) -> AxisTable {
    // Geometry is constant across frames. Calculate normalized Lanczos taps only once.
    let scale = Float(input) / Float(output)
    let count = Int(ceil(6 * scale)) + 1
    var taps = [Tap]()
    taps.reserveCapacity(output * count)
    func sinc(_ x: Float) -> Float { abs(x) < 0.00001 ? 1 : sin(Float.pi * x) / (Float.pi * x) }
    for destination in 0..<output {
        let center = (Float(destination) + 0.5) * scale - 0.5
        let first = Int(ceil(center - 3 * scale))
        var weights = [Float]()
        for t in 0..<count {
            let x = Float(first + t)
            let distance = (x - center) / scale
            weights.append(abs(distance) < 3 ? sinc(distance) * sinc(distance / 3) : 0)
        }
        let sum = weights.reduce(0, +)
        for t in 0..<count {
            taps.append(Tap(index: UInt32(min(input - 1, max(0, first + t))), weight: weights[t] / sum))
        }
    }
    let buffer = taps.withUnsafeBytes { raw in
        device.makeBuffer(bytes: raw.baseAddress!, length: raw.count, options: .storageModeShared)
    }
    guard let buffer else { fail("GPU weight table allocation failed") }
    return AxisTable(buffer: buffer, taps: count)
}
let tables = [(axisTable(input: iw, output: ow), axisTable(input: ih, output: oh)),
              (axisTable(input: iw / 2, output: ow / 2), axisTable(input: ih / 2, output: oh / 2))]
let inputBytes = iw * ih * 3
let outputBytes = ow * oh * 3
final class Slot {
    let input: MTLBuffer
    let output: MTLBuffer
    let scratch: MTLBuffer
    let available = DispatchSemaphore(value: 1)
    init(device: MTLDevice, inputBytes: Int, outputBytes: Int, scratchBytes: Int) {
        guard let input = device.makeBuffer(length: inputBytes, options: .storageModeShared),
              let output = device.makeBuffer(length: outputBytes, options: .storageModeShared),
              let scratch = device.makeBuffer(length: scratchBytes, options: .storageModePrivate) else {
            fail("GPU buffer allocation failed")
        }
        self.input = input; self.output = output; self.scratch = scratch
    }
}
let slots = (0..<bufferCount).map { _ in Slot(device: device, inputBytes: inputBytes, outputBytes: outputBytes, scratchBytes: ow * ih * 4) }
let setupSeconds = now() - started
let outputQueue = DispatchQueue(label: "gpu-scale.ordered-output")
let outputGroup = DispatchGroup()
// Output metrics are accessed only on outputQueue, then after outputGroup.wait().
final class OutputMetrics {
    var frames = 0
    var gpuSeconds = 0.0
    var gpuWaitSeconds = 0.0
    var writeSeconds = 0.0
}
let metrics = OutputMetrics()
var submitted = 0
var readSeconds = 0.0
var slotWaitSeconds = 0.0
var encodeCommandsSeconds = 0.0
while true {
    let slot = slots[submitted % bufferCount]
    var time = now()
    slot.available.wait()
    slotWaitSeconds += now() - time
    time = now()
    // Read directly into Metal shared storage: no Foundation Data allocation or memcpy.
    var filled = 0
    while filled < inputBytes {
        let count = Darwin.read(STDIN_FILENO, slot.input.contents().advanced(by: filled), inputBytes - filled)
        if count == 0 { break }
        if count < 0 {
            if errno == EINTR { continue }
            fail("Raw input failed: \(String(cString: strerror(errno)))")
        }
        filled += count
    }
    readSeconds += now() - time
    if filled == 0 { slot.available.signal(); break }
    guard filled == inputBytes else { fail("Truncated raw frame; expected \(inputBytes), received \(filled)") }
    time = now()
    guard let command = queue.makeCommandBuffer() else { fail("Cannot create GPU command") }
    var inputOffset = 0
    var outputOffset = 0
    for plane in 0..<3 {
        let divisor = plane == 0 ? 1 : 2
        let pw = iw / divisor, ph = ih / divisor
        let qw = ow / divisor, qh = oh / divisor
        let axis = tables[plane == 0 ? 0 : 1]
        for (pipeline, height, first, second, firstOffset, secondOffset, table) in [
            (horizontal, ph, slot.input, slot.scratch, inputOffset, 0, axis.0),
            (vertical, qh, slot.scratch, slot.output, 0, outputOffset, axis.1)
        ] {
            let dimensions = [UInt32(pw), UInt32(ph), UInt32(qw), UInt32(qh), UInt32(table.taps)]
            guard let encoder = command.makeComputeCommandEncoder() else { fail("Cannot create GPU encoder") }
            encoder.setComputePipelineState(pipeline)
            encoder.setBuffer(first, offset: firstOffset, index: 0)
            encoder.setBuffer(second, offset: secondOffset, index: 1)
            dimensions.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 2) }
            encoder.setBuffer(table.buffer, offset: 0, index: 3)
            encoder.dispatchThreads(MTLSize(width: qw, height: height, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: 16, height: 8, depth: 1))
            encoder.endEncoding()
        }
        inputOffset += pw * ph * 2
        outputOffset += qw * qh * 2
    }
    command.commit()
    encodeCommandsSeconds += now() - time
    submitted += 1
    outputGroup.enter()
    outputQueue.async {
        // Wait off the producer thread; slots remain owned until ordered output completes.
        var time = now()
        command.waitUntilCompleted()
        metrics.gpuWaitSeconds += now() - time
        guard command.status == .completed else { fail("GPU command failed: \(String(describing: command.error))") }
        metrics.gpuSeconds += max(0, command.gpuEndTime - command.gpuStartTime)
        time = now()
        var written = 0
        while written < outputBytes {
            let count = Darwin.write(STDOUT_FILENO, slot.output.contents().advanced(by: written), outputBytes - written)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { fail("Raw output failed: \(String(cString: strerror(errno)))") }
            written += count
        }
        metrics.writeSeconds += now() - time
        metrics.frames += 1
        slot.available.signal()
        outputGroup.leave()
    }
}
outputGroup.wait()
let report: [String: Any] = ["device": device.name, "frames": metrics.frames, "gpu_seconds": metrics.gpuSeconds,
    "wall_seconds": now() - started, "setup_seconds": setupSeconds, "read_seconds": readSeconds,
    "slot_wait_seconds": slotWaitSeconds, "command_encoding_seconds": encodeCommandsSeconds,
    "gpu_wait_seconds": metrics.gpuWaitSeconds, "write_seconds": metrics.writeSeconds,
    "format": "yuv420p10le", "cpu_fallback": false, "buffers": bufferCount,
    "optimizations": ["cached_lanczos_weights", "direct_shared_buffer_io", "ordered_buffer_pool"]]
let json = try JSONSerialization.data(withJSONObject: report, options: .sortedKeys)
FileHandle.standardError.write(json)
FileHandle.standardError.write(Data("\n".utf8))
