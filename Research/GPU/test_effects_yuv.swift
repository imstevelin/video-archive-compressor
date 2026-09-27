// LGPL-2.1-or-later. Double matrix oracle, chroma placement and guarded strides.
import Foundation
import Metal
struct YuvShape {
    var width,height,depth,vshift,yOffset,uOffset,vOffset,yStride,cStride,fullRange:UInt32
    var kr,kb,chromaX,chromaY:Float
}
let device=MTLCreateSystemDefaultDevice()!,queue=device.makeCommandQueue()!
let library=try device.makeLibrary(source:String(contentsOfFile:CommandLine.arguments[1],encoding:.utf8),options:nil)
let pipelines=try ["yuv8ToRGB","yuv10ToRGB","rgbToYuv8","rgbToYuv10"].map {try device.makeComputePipelineState(function:library.makeFunction(name:$0)!)}
let w=18,h=10,cw=w/2
var passed=0,gpuSeconds=0.0,maxError=0.0
func buffer<T>(_ values:[T])->MTLBuffer {values.withUnsafeBytes {device.makeBuffer(bytes:$0.baseAddress!,length:$0.count,options:.storageModeShared)!}}
func sample(_ plane:[Double],_ x:Double,_ y:Double,_ height:Int)->Double {
    let xx=min(Double(cw-1),max(0,x)),yy=min(Double(height-1),max(0,y)),x0=Int(floor(xx)),y0=Int(floor(yy)),fx=xx-Double(x0),fy=yy-Double(y0)
    var sum=0.0
    for dy in 0...1 {for dx in 0...1 {sum+=plane[min(height-1,y0+dy)*cw+min(cw-1,x0+dx)]*(dx==0 ? 1-fx:fx)*(dy==0 ? 1-fy:fy)}}
    return sum
}
for depth in [8,10] {for shift in [0,1] {for full in [0,1] {for location in [0,1,2] {for matrix in [0,1,2] {
    let ch=h>>shift,maxValue=(1<<depth)-1,scale=Double(1<<(depth-8)),mid=Double(1<<(depth-1))
    let yMin=full==1 ? 0:16*scale,ySpan=full==1 ? Double(maxValue):219*scale,cSpan=full==1 ? Double(maxValue):224*scale
    let kr=[0.2126,0.299,0.2627][matrix],kb=[0.0722,0.114,0.0593][matrix]
    let cx=location==1 ? 0.5:0,cy=shift==0 || location==2 ? 0:0.5
    let ys=w+4,cs=cw+3,yo=5,uo=yo+ys*h+7,vo=uo+cs*ch+7,count=vo+cs*ch+11
    var shape=YuvShape(width:UInt32(w),height:UInt32(h),depth:UInt32(depth),vshift:UInt32(shift),yOffset:UInt32(yo),uOffset:UInt32(uo),vOffset:UInt32(vo),yStride:UInt32(ys),cStride:UInt32(cs),fullRange:UInt32(full),kr:Float(kr),kb:Float(kb),chromaX:Float(cx),chromaY:Float(cy))
    var values=[UInt16](repeating:UInt16(depth==8 ? 223:777),count:count),luma=[Double](),u=[Double](),v=[Double]()
    for y in 0..<h {for x in 0..<w {let value=(x*37+y*71)%(maxValue+1);values[yo+y*ys+x]=UInt16(value);luma.append(Double(value))}}
    for y in 0..<ch {for x in 0..<cw {let a=(x*61+y*43+31)%(maxValue+1),b=(x*17+y*97+81)%(maxValue+1);values[uo+y*cs+x]=UInt16(a);values[vo+y*cs+x]=UInt16(b);u.append(Double(a));v.append(Double(b))}}
    let input=depth==8 ? buffer(values.map {UInt8($0)}):buffer(values)
    let rgb=buffer([SIMD4<Float>](repeating:SIMD4<Float>(repeating:9),count:w*h+16))
    let cmd=queue.makeCommandBuffer()!,enc=cmd.makeComputeCommandEncoder()!
    enc.setComputePipelineState(pipelines[depth==8 ? 0:1]);enc.setBuffer(input,offset:0,index:0);enc.setBuffer(rgb,offset:0,index:1);enc.setBytes(&shape,length:MemoryLayout<YuvShape>.stride,index:2)
    enc.dispatchThreads(MTLSize(width:w,height:h,depth:1),threadsPerThreadgroup:MTLSize(width:16,height:8,depth:1));enc.endEncoding();cmd.commit();cmd.waitUntilCompleted();precondition(cmd.status == .completed);gpuSeconds+=cmd.gpuEndTime-cmd.gpuStartTime
    let actual=rgb.contents().assumingMemoryBound(to:SIMD4<Float>.self);var expected=[SIMD3<Double>]()
    for y in 0..<h {for x in 0..<w {
        let yy=(luma[y*w+x]-yMin)/ySpan,cb=(sample(u,(Double(x)-cx)/2,(Double(y)-cy)/Double(1<<shift),ch)-mid)/cSpan,cr=(sample(v,(Double(x)-cx)/2,(Double(y)-cy)/Double(1<<shift),ch)-mid)/cSpan
        let r=yy+2*(1-kr)*cr,b=yy+2*(1-kb)*cb,g=(yy-kr*r-kb*b)/(1-kr-kb),pixel=SIMD3<Double>(r,g,b);expected.append(pixel)
        for c in 0..<3 {let error=abs(Double(actual[y*w+x][c])-pixel[c]);maxError=max(maxError,error);precondition(error<0.000002,"Decode matrix/range/location mismatch")}
        precondition(actual[y*w+x].w==1)
    }}
    for i in w*h..<w*h+16 {precondition(actual[i]==SIMD4<Float>(repeating:9),"RGB guard overwritten")}
    // Encode the decoded float result into different padded output strides.
    let oys=w+2,ocs=cw+2,oyo=3,ouo=oyo+oys*h+3,ovo=ouo+ocs*ch+3,outCount=ovo+ocs*ch+7
    var outShape=shape;outShape.yStride=UInt32(oys);outShape.cStride=UInt32(ocs);outShape.yOffset=UInt32(oyo);outShape.uOffset=UInt32(ouo);outShape.vOffset=UInt32(ovo)
    let guardValue=depth==8 ? 223:777
    let output=depth==8 ? buffer([UInt8](repeating:UInt8(guardValue),count:outCount)):buffer([UInt16](repeating:UInt16(guardValue),count:outCount))
    let encode=queue.makeCommandBuffer()!,e=encode.makeComputeCommandEncoder()!
    e.setComputePipelineState(pipelines[depth==8 ? 2:3]);e.setBuffer(rgb,offset:0,index:0);e.setBuffer(output,offset:0,index:1);e.setBytes(&outShape,length:MemoryLayout<YuvShape>.stride,index:2)
    e.dispatchThreads(MTLSize(width:w,height:h,depth:1),threadsPerThreadgroup:MTLSize(width:16,height:8,depth:1));e.endEncoding();encode.commit();encode.waitUntilCompleted();precondition(encode.status == .completed);gpuSeconds+=encode.gpuEndTime-encode.gpuStartTime
    func result(_ i:Int)->Int {depth==8 ? Int(output.contents().assumingMemoryBound(to:UInt8.self)[i]):Int(output.contents().assumingMemoryBound(to:UInt16.self)[i])}
    func quantize(_ v:Double)->Int {min(maxValue,max(0,Int(v.rounded())))}
    var touched=Set<Int>()
    for y in 0..<h {for x in 0..<w {
        let p=expected[y*w+x],yy=kr*p.x+(1-kr-kb)*p.y+kb*p.z,index=oyo+y*oys+x;touched.insert(index)
        precondition(abs(result(index)-quantize(yy*ySpan+yMin))<=1,"Encode luma mismatch")
        if x%2==0 && y%(1<<shift)==0 {
            var mean=SIMD3<Double>(repeating:0)
            for dy in 0..<(1<<shift) {for dx in 0..<2 {mean+=expected[(y+dy)*w+x+dx]}}
            mean/=Double(2*(1<<shift));let cy=kr*mean.x+(1-kr-kb)*mean.y+kb*mean.z,ci=(y>>shift)*ocs+x/2
            touched.insert(ouo+ci);touched.insert(ovo+ci)
            precondition(abs(result(ouo+ci)-quantize((mean.z-cy)/(2*(1-kb))*cSpan+mid))<=1,"Encode Cb mismatch")
            precondition(abs(result(ovo+ci)-quantize((mean.x-cy)/(2*(1-kr))*cSpan+mid))<=1,"Encode Cr mismatch")
        }
    }}
    for i in 0..<outCount where !touched.contains(i) {precondition(result(i)==guardValue,"YUV padding overwritten")}
    passed+=1
}}}}}
let report:[String:Any]=["scope":"Metal YUV/RGB kernels only; matrix/range/chroma/strides; no performance claim","cases":passed,"decode_tolerance":0.000002,"decode_max_error":maxError,"encode_tolerance_lsb":1,"gpu_seconds":gpuSeconds]
if CommandLine.arguments.count>2 {try JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]).write(to:URL(fileURLWithPath:CommandLine.arguments[2]))}
print("PASS: \(passed) GPU YUV/RGB decode and encode cases, padded strides and guards")
