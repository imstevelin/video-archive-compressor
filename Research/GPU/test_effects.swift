// LGPL-2.1-or-later. Independent Double oracle and GPU boundary checks.
import Foundation
import Metal
typealias Pixel = SIMD4<Float>
struct ColorShape {
    var width,height,stride,reserved0: UInt32
    var exposure,contrast,saturation,reserved: Float
}
struct BlurShape {
    var width,height,stride,radius,vertical: UInt32
    var amount: Float
    var reserved0,reserved1: UInt32
}
let device = MTLCreateSystemDefaultDevice()!
let queue = device.makeCommandQueue()!
let library = try device.makeLibrary(source: String(contentsOfFile: CommandLine.arguments[1],encoding: .utf8),options: nil)
let pipelines = try ["color709","gaussianRGB","unsharpRGB"].map { try device.makeComputePipelineState(function: library.makeFunction(name: $0)!) }
let width=13,height=9,stride=17,guardPixel=Pixel(repeating: 9)
var source=[Pixel](repeating:guardPixel,count:stride*height)
for y in 0..<height {for x in 0..<width {source[y*stride+x]=Pixel(Float(x)/12,Float(y)/8,Float((x*7+y*3)%19)/18,Float(x+y)/22)}}
var cases=[String](),gpuSeconds=0.0
func buffer<T>(_ values:[T])->MTLBuffer {values.withUnsafeBytes {device.makeBuffer(bytes:$0.baseAddress!,length:$0.count,options:.storageModeShared)!}}
func pixels(_ buffer:MTLBuffer)->[Pixel] {Array(UnsafeBufferPointer(start:buffer.contents().assumingMemoryBound(to:Pixel.self),count:stride*height))}
func finish(_ cmd:MTLCommandBuffer) {
    cmd.commit();cmd.waitUntilCompleted();precondition(cmd.status == .completed,"GPU command failed: \(String(describing:cmd.error))")
    gpuSeconds += cmd.gpuEndTime-cmd.gpuStartTime
}
func dispatch(_ encoder:MTLComputeCommandEncoder) {
    encoder.dispatchThreads(MTLSize(width:width,height:height,depth:1),threadsPerThreadgroup:MTLSize(width:8,height:8,depth:1));encoder.endEncoding()
}
func check(_ actual:[Pixel],_ expected:[Pixel],_ name:String,tolerance:Float=0.00002) {
    for y in 0..<height {for x in 0..<stride {for c in 0..<4 {
        let a=actual[y*stride+x][c],b=expected[y*stride+x][c]
        precondition(a.isFinite && abs(a-b)<=tolerance,"\(name) mismatch x=\(x) y=\(y) channel=\(c) gpu=\(a) oracle=\(b)")
    }}}
    cases.append(name)
}
func transfer(_ v:Double,inverse:Bool)->Double {
    let a=abs(v),sign=v<0 ? -1.0:1.0
    return sign*(inverse ? (a<0.081 ? a/4.5 : pow((a+0.099)/1.099,1/0.45)) : (a<0.018 ? 4.5*a : 1.099*pow(a,0.45)-0.099))
}
func colorCase(_ name:String,exposure:Float=0,contrast:Float=1,saturation:Float=1) {
    var shape=ColorShape(width:UInt32(width),height:UInt32(height),stride:UInt32(stride),reserved0:0,
        exposure:exposure,contrast:contrast,saturation:saturation,reserved:0)
    let input=buffer(source),output=buffer([Pixel](repeating:guardPixel,count:source.count))
    let cmd=queue.makeCommandBuffer()!,enc=cmd.makeComputeCommandEncoder()!
    enc.setComputePipelineState(pipelines[0]);enc.setBuffer(input,offset:0,index:0);enc.setBuffer(output,offset:0,index:1)
    enc.setBytes(&shape,length:MemoryLayout<ColorShape>.stride,index:2);dispatch(enc);finish(cmd)
    var expected=source
    for y in 0..<height {for x in 0..<width {
        let index=y*stride+x;var rgb=(0..<3).map {Double(source[index][$0])}
        if exposure != 0 {rgb=rgb.map {transfer(transfer($0,inverse:true)*pow(2,Double(exposure)),inverse:false)}}
        if contrast != 1 {rgb=rgb.map {($0-0.5)*Double(contrast)+0.5}}
        if saturation != 1 {let luma=rgb[0]*0.2126+rgb[1]*0.7152+rgb[2]*0.0722;rgb=rgb.map {luma+($0-luma)*Double(saturation)}}
        for c in 0..<3 {expected[index][c]=Float(rgb[c])}
    }}
    check(pixels(output),expected,name,tolerance:name=="neutral" ? 0:0.00002)
    precondition(pixels(input)==source,"Input mutation")
}
colorCase("neutral");colorCase("exposure +2",exposure:2);colorCase("exposure -3",exposure:-3)
colorCase("contrast",contrast:1.6);colorCase("grayscale",saturation:0);colorCase("saturation",saturation:1.7)
colorCase("combined color",exposure:0.5,contrast:0.8,saturation:0.7)

func spatialCase(_ name:String,_ inputPixels:[Pixel],radius:Int,amount:Float) {
    let sigma=1.2,weightsD=(-radius...radius).map {exp(-Double($0*$0)/(2*sigma*sigma))}
    let sum=weightsD.reduce(0,+),weights=weightsD.map {Float($0/sum)}
    let input=buffer(inputPixels),horizontal=buffer([Pixel](repeating:guardPixel,count:source.count)),blurred=buffer([Pixel](repeating:guardPixel,count:source.count)),output=buffer([Pixel](repeating:guardPixel,count:source.count)),table=buffer(weights)
    var shape=BlurShape(width:UInt32(width),height:UInt32(height),stride:UInt32(stride),radius:UInt32(radius),vertical:0,amount:amount,reserved0:0,reserved1:0)
    let cmd=queue.makeCommandBuffer()!
    for pass in 0..<2 {
        shape.vertical=UInt32(pass);let enc=cmd.makeComputeCommandEncoder()!
        enc.setComputePipelineState(pipelines[1]);enc.setBuffer(pass==0 ? input:horizontal,offset:0,index:0);enc.setBuffer(pass==0 ? horizontal:blurred,offset:0,index:1)
        enc.setBytes(&shape,length:MemoryLayout<BlurShape>.stride,index:2);enc.setBuffer(table,offset:0,index:3);dispatch(enc)
    }
    let enc=cmd.makeComputeCommandEncoder()!;enc.setComputePipelineState(pipelines[2]);enc.setBuffer(input,offset:0,index:0);enc.setBuffer(blurred,offset:0,index:1);enc.setBuffer(output,offset:0,index:2);enc.setBytes(&shape,length:MemoryLayout<BlurShape>.stride,index:3);dispatch(enc);finish(cmd)
    // Direct two-dimensional Double convolution, not the GPU's separable passes.
    var expectedBlur=inputPixels,expectedSharp=inputPixels
    for y in 0..<height {for x in 0..<width {for c in 0..<3 {
        var value=0.0
        for dy in -radius...radius {for dx in -radius...radius {
            let xx=min(width-1,max(0,x+dx)),yy=min(height-1,max(0,y+dy))
            value+=Double(inputPixels[yy*stride+xx][c])*weightsD[dx+radius]*weightsD[dy+radius]/(sum*sum)
        }}
        let i=y*stride+x;expectedBlur[i][c]=Float(value);expectedSharp[i][c]=Float(Double(inputPixels[i][c])+Double(amount)*(Double(inputPixels[i][c])-value))
    }}}
    check(pixels(blurred),expectedBlur,name+" blur");check(pixels(output),expectedSharp,name+" sharpen")
    precondition(pixels(input)==inputPixels,"Input mutation")
}
spatialCase("gradient and edges",source,radius:3,amount:1.4)
var constant=source
for y in 0..<height {for x in 0..<width {constant[y*stride+x]=Pixel(0.2,0.5,0.8,0.7)}}
spatialCase("constant preservation",constant,radius:3,amount:2)
var impulse=constant
for y in 0..<height {for x in 0..<width {impulse[y*stride+x]=Pixel(0,0,0,0.4)}}
impulse[4*stride+6]=Pixel(1,0.5,0.25,0.4);spatialCase("impulse",impulse,radius:3,amount:0.75)
spatialCase("zero radius and zero strength",source,radius:0,amount:0)
let report:[String:Any] = ["scope":"SDR encoded Rec.709 float RGB kernels only; not yet FFmpeg/App integrated; no performance claim","passed":cases,"gpu_seconds":gpuSeconds,"size":[width,height],"stride":stride,"device":device.name,"tolerance":0.00002]
if CommandLine.arguments.count>2 {try JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]).write(to:URL(fileURLWithPath:CommandLine.arguments[2]))}
print("PASS: \(cases.count) Metal color/blur/sharpen checks, neutral exact, alpha/padding/source preserved")
