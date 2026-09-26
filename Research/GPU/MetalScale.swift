// Research-only planar 10-bit YUV scaler. No VideoToolbox encoder or decoder.
import Foundation
import Metal
import Darwin

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}
let args = CommandLine.arguments
guard args.count == 5,
      let iw = Int(args[1]), let ih = Int(args[2]),
      let ow = Int(args[3]), let oh = Int(args[4]),
      [iw, ih, ow, oh].allSatisfy({ $0 > 0 && $0 <= 8192 && $0 % 4 == 0 }),
      ow <= iw, oh <= ih else { fail("Usage: metal-scale inputWidth inputHeight outputWidth outputHeight (multiples of 4, <=8192, downscale only)") }
signal(SIGPIPE, SIG_IGN)
guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
    fail("A Metal GPU is required; CPU fallback is intentionally disabled")
}
let source = """
#include <metal_stdlib>
using namespace metal;
struct Dimensions { uint iw; uint ih; uint ow; uint oh; };
float sinc(float x) { return abs(x) < 0.00001f ? 1.0f : sin(M_PI_F*x)/(M_PI_F*x); }
float lanczos(float x) { return abs(x) < 3.0f ? sinc(x)*sinc(x/3.0f) : 0.0f; }
kernel void horizontal(device const ushort *src [[buffer(0)]], device float *dst [[buffer(1)]],
                       constant Dimensions &d [[buffer(2)]], uint2 p [[thread_position_in_grid]]) {
    if (p.x >= d.ow || p.y >= d.ih) return;
    float scale = float(d.iw)/d.ow;
    float center = (float(p.x)+0.5f)*scale-0.5f;
    float total=0, weight=0;
    int first=int(ceil(center-3*scale)), last=int(floor(center+3*scale));
    for(int x=first; x<=last; ++x) {
        float w=lanczos((float(x)-center)/scale);
        total += float(src[p.y*d.iw+uint(clamp(x,0,int(d.iw)-1))])*w; weight+=w;
    }
    dst[p.y*d.ow+p.x]=total/weight;
}
kernel void vertical(device const float *src [[buffer(0)]], device ushort *dst [[buffer(1)]],
                     constant Dimensions &d [[buffer(2)]], uint2 p [[thread_position_in_grid]]) {
    if (p.x >= d.ow || p.y >= d.oh) return;
    float scale=float(d.ih)/d.oh;
    float center=(float(p.y)+0.5f)*scale-0.5f;
    float total=0, weight=0;
    int first=int(ceil(center-3*scale)), last=int(floor(center+3*scale));
    for(int y=first; y<=last; ++y) {
        float w=lanczos((float(y)-center)/scale);
        total += src[uint(clamp(y,0,int(d.ih)-1))*d.ow+p.x]*w; weight+=w;
    }
    dst[p.y*d.ow+p.x]=ushort(clamp(round(total/weight),0.0f,1023.0f));
}
"""
let library: MTLLibrary
let horizontal: MTLComputePipelineState
let vertical: MTLComputePipelineState
do {
    library = try device.makeLibrary(source: source, options: nil)
    horizontal = try device.makeComputePipelineState(function: library.makeFunction(name: "horizontal")!)
    vertical = try device.makeComputePipelineState(function: library.makeFunction(name: "vertical")!)
} catch { fail("Metal compile failed: \(error)") }
let inputBytes = iw * ih * 3
let outputBytes = ow * oh * 3
guard let input = device.makeBuffer(length: inputBytes, options: .storageModeShared),
      let output = device.makeBuffer(length: outputBytes, options: .storageModeShared),
      let scratch = device.makeBuffer(length: ow * ih * 4, options: .storageModeShared) else { fail("GPU buffer allocation failed") }
var frames = 0
var gpuSeconds = 0.0
let started = Date()
do {
    while true {
        var data = Data()
        while data.count < inputBytes {
            guard let chunk = try FileHandle.standardInput.read(upToCount: inputBytes - data.count), !chunk.isEmpty else { break }
            data.append(chunk)
        }
        if data.isEmpty { break }
        guard data.count == inputBytes else { fail("Truncated raw frame; expected \(inputBytes), received \(data.count)") }
        data.withUnsafeBytes { raw in input.contents().copyMemory(from: raw.baseAddress!, byteCount: inputBytes) }
        guard let command = queue.makeCommandBuffer() else { fail("Cannot create GPU command") }
        var inputOffset = 0
        var outputOffset = 0
        for plane in 0..<3 {
            let divisor = plane == 0 ? 1 : 2
            let pw = iw / divisor, ph = ih / divisor
            let qw = ow / divisor, qh = oh / divisor
            let dimensions = [UInt32(pw), UInt32(ph), UInt32(qw), UInt32(qh)]
            for (pipeline, height, first, second, firstOffset, secondOffset) in [
                (horizontal, ph, input, scratch, inputOffset, 0),
                (vertical, qh, scratch, output, 0, outputOffset)
            ] {
                guard let encoder = command.makeComputeCommandEncoder() else { fail("Cannot create GPU encoder") }
                encoder.setComputePipelineState(pipeline)
                encoder.setBuffer(first, offset: firstOffset, index: 0)
                encoder.setBuffer(second, offset: secondOffset, index: 1)
                dimensions.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 2) }
                encoder.dispatchThreads(MTLSize(width: qw, height: height, depth: 1),
                                        threadsPerThreadgroup: MTLSize(width: 16, height: 8, depth: 1))
                encoder.endEncoding()
            }
            inputOffset += pw * ph * 2
            outputOffset += qw * qh * 2
        }
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else { fail("GPU command failed: \(String(describing: command.error))") }
        gpuSeconds += max(0, command.gpuEndTime - command.gpuStartTime)
        try FileHandle.standardOutput.write(contentsOf: Data(bytes: output.contents(), count: outputBytes))
        frames += 1
    }
} catch { fail("Raw stream I/O failed: \(error)") }
let report: [String: Any] = ["device": device.name, "frames": frames, "gpu_seconds": gpuSeconds,
    "wall_seconds": Date().timeIntervalSince(started), "format": "yuv420p10le", "cpu_fallback": false]
let json = try JSONSerialization.data(withJSONObject: report, options: .sortedKeys)
FileHandle.standardError.write(json)
FileHandle.standardError.write(Data("\n".utf8))
