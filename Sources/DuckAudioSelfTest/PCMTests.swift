import Foundation
import CoreAudio
import DuckAudioCore

private final class Bank {
    let buffers: UnsafeMutableAudioBufferListPointer
    init(_ layouts: [[Float]], _ widths: [Int]) {
        buffers = AudioBufferList.allocate(maximumBuffers:layouts.count)
        buffers.unsafeMutablePointer.pointee.mNumberBuffers = UInt32(layouts.count)
        for (i,src) in layouts.enumerated() {
            let ptr = UnsafeMutablePointer<Float>.allocate(capacity:src.count)
            src.withUnsafeBufferPointer { ptr.initialize(from:$0.baseAddress!,count:src.count) }
            buffers[i] = AudioBuffer(mNumberChannels:UInt32(widths[i]),mDataByteSize:UInt32(src.count*4),mData:ptr)
        }
    }
    func read(_ n:Int) -> [Float] {
        let b = buffers[n]
        return Array(UnsafeBufferPointer(start:b.mData!.assumingMemoryBound(to:Float.self),count:Int(b.mDataByteSize)/4))
    }
    deinit {
        for b in buffers { b.mData!.assumingMemoryBound(to:Float.self).deallocate() }
        free(buffers.unsafeMutablePointer)
    }
}

enum PCMTests {
    static func run(_ failures:inout [String]) {
        var samples = 0, count = 0, mismatches = 0
        func check(_ ok:Bool,_ message:String) { if !ok { failures.append(message) } }
        func compare(_ received:[Float], _ reference:[Float]) {
            let bad = zip(received,reference).reduce(0) { $0 + ($1.0.bitPattern == $1.1.bitPattern ? 0:1) } + abs(received.count-reference.count)
            samples += reference.count; mismatches += bad
            check(bad == 0, "digital comparison: \(bad) errors in \(reference.count)")
        }
        func run(_ src:Bank,_ dst:Bank,_ c:Int,_ planar:Bool,_ scale:Float=1,
                 to:Float?=nil, copy:Bool=true) -> PCMTransfer.Result {
            var g = scale, peak:Float = 0
            count += 1
            return PCMTransfer.run(input:src.buffers,output:dst.buffers,channels:c,outputChannels:c,
                 planar:planar,mayCopy:copy,verify:true,gain:&g,target:to ?? scale,smoothing:0.04,peak:&peak)
        }
        for rate in [44100,48000,96000,192000] {
            for n in [1, 31, 128, 256, 512, 2048, 4096] {
                let step = 2*Double.pi/Double(rate)
                var left = (0..<n).map{ Float(0.971 * sin(Double($0)*997*step)) }
                var right = (0..<n).map{ Float(0.000005 * cos(Double($0)*11003*step)) }
                left[0] = -1; right[n-1] = 1
                if n > 8 { left[2] = 1.04; right[5] = -0.0 }
                let stereo = zip(left,right).flatMap { [$0.0,$0.1] }
                let spare = [Float](repeating:0.35,count:n)
                let zero = [Float](repeating:0,count:n)
                let src = Bank([spare,stereo],[1,2])
                let dst = Bank([zero+zero],[2])
                check(run(src,dst,2,false) == .copied,"interleaved fast path")
                compare(dst.read(0),stereo)
                let planar = Bank([spare,left,right],[1,1,1])
                let split = Bank([zero,zero],[1,1])
                check(run(planar,split,2,true) == .copied,"split fast path")
                compare(split.read(0),left); compare(split.read(1),right)
                check(run(planar,dst,2,true,copy:false) == .processed,"interleave")
                compare(dst.read(0),stereo)
                check(run(src,split,2,false,copy:false) == .processed,"deinterleave")
                compare(split.read(0),left); compare(split.read(1),right)
                let level = PerAppVolumeCurve.gain(forSliderValue:0.5)
                check(run(src,dst,2,false,level) == .processed,"50% path")
                compare(dst.read(0),stereo.map{$0*0.25})
                _ = run(src,dst,2,false,0)
                check(dst.read(0).allSatisfy{$0 == 0},"mute")
            }
        }
        let lane = [Float](repeating:1,count:128)
        let split = Bank([lane,lane],[1,1])
        let result = Bank([lane,lane],[1,1])
        _ = run(split,result,2,true,0,to:1)
        check(result.read(0) == result.read(1) && result.read(0) == result.read(0).sorted(),"phase-matched ramp")
        let surround = (0..<6*128).map{Float($0 % 6)*0.1}
        let six = Bank([surround],[6])
        let sixOut = Bank([[Float](repeating:0,count:surround.count)],[6])
        check(run(six,sixOut,6,false) == .copied,"preserve 6-channel order")
        compare(sixOut.read(0),surround)
        let special = Bank([[Float.nan, .infinity, 1.04,-0.0]],[2])
        let clean = Bank([[Float](repeating:0,count:4)],[2])
        check(run(special,clean,2,false) == .copied,"copy exceptional samples")
        compare(clean.read(0),[0,0,1.04,-0.0])
        let pair = Bank([lane,lane],[1,1])
        let stereoInput = Bank([lane+lane],[2])
        var scale: Float = 1, peak:Float = 0
        check(PCMTransfer.run(input:stereoInput.buffers,output:pair.buffers,channels:2,outputChannels:1,
                planar:false,mayCopy:true,gain:&scale,target:1,smoothing:0.04,peak:&peak) == .mismatch,"reject ambiguous outputs")
        for hz:Float in [44100,48000,96000,176400,192000] {
            scale = 0.25
            var last = PCMTransfer.Result.processed
            for _ in 0...Int(hz/128) {
                last = PCMTransfer.run(input:stereoInput.buffers,output:pair.buffers,channels:2,outputChannels:2,
                   planar:false,mayCopy:false,gain:&scale,target:1,smoothing:1-exp(-1/(hz*0.03)),peak:&peak)
            }
            check(last == .processed && scale == 1,"real time smoothing \(hz)")
            check(run(stereoInput,sixOut,2,false,scale) == .mismatch,"reject wrong layout \(hz)")
            let same = Bank([lane+lane],[2])
            check(run(stereoInput,same,2,false,scale) == .copied,"resume fast path at \(hz)")
        }
        let short = Bank([[0,0]],[2])
        check(run(short,sixOut,6,false) == .mismatch,"unsafe width")
        check(run(short,result,2,false) == .mismatch,"short frame guard")
        check(StreamShape.needsDriftCorrection(source:nil,device:nil,ratesMatch:true),"unknown clocks")
        check(StreamShape.needsDriftCorrection(source:0,device:0,ratesMatch:true),"zero clock")
        check(StreamShape.needsDriftCorrection(source:2,device:3,ratesMatch:true),"asynchronous clocks")
        check(StreamShape.needsDriftCorrection(source:2,device:2,ratesMatch:false),"rate differs")
        check(!StreamShape.needsDriftCorrection(source:2,device:2,ratesMatch:true),"matched nonzero clocks")
        print("PCM regression: \(count) blocks, \(samples) reference samples, \(mismatches) bit mismatches")
    }
}
