import CoreAudio
import Foundation

/// Allocation-free, shared by the real callback and deterministic tests.
/// IO is native-endian Float32. Never interpret preceding hardware inputs
/// (including microphones) as channels of a process tap.
public enum PCMTransfer {
    public enum Result: Equatable { case copied, processed, mismatch, copyError }
    @inline(__always)
    public static func run(input: UnsafeMutableAudioBufferListPointer,
                           output: UnsafeMutableAudioBufferListPointer,
                           channels: Int, outputChannels: Int,
                           planar: Bool, mayCopy: Bool, verify: Bool = false,
                           gain: inout Float, target: Float, smoothing: Float,
                           peak: inout Float) -> Result {
        let sourceCount = planar ? channels : 1
        guard channels > 0, outputChannels > 0, sourceCount <= input.count,
              channels <= 64, outputChannels <= 64, !output.isEmpty else { return .mismatch }
        let first = input.count - sourceCount
        let sourceWidth = planar ? 1 : channels
        let frames = Int(input[first].mDataByteSize) / (4 * sourceWidth)
        guard frames > 0 else { return .mismatch }
        for i in first..<input.count {
            let b = input[i]
            guard b.mData != nil, b.mNumberChannels == sourceWidth,
                  Int(b.mDataByteSize) == frames * 4 * sourceWidth else { return .mismatch }
        }
        var width = 0
        var identical = mayCopy && channels == outputChannels && output.count == sourceCount && target == 1 && gain == 1
        var used = 0
        for i in output.indices {
            if width == outputChannels { return .mismatch }
            used += 1
            let o = output[i]
            let n = Int(o.mNumberChannels)
            guard n > 0, n <= 64, o.mData != nil, Int(o.mDataByteSize) == frames * n * 4 else { return .mismatch }
            width += n
            if n != sourceWidth { identical = false }
        }
        guard width == outputChannels else { return .mismatch }
        peak = 0
        if identical {
            for i in 0..<used {
                let src = input[first+i].mData!, dst = output[i].mData!
                let bytes = Int(output[i].mDataByteSize)
                if dst != src { memcpy(dst,src,bytes) }
                if verify && memcmp(src,dst,bytes) != 0 { return .copyError }
                let values = src.assumingMemoryBound(to:Float.self)
                let result = dst.assumingMemoryBound(to:Float.self)
                for j in 0..<(bytes/4) {
                    let sample = values[j]
                    if !sample.isFinite { result[j] = 0; continue }
                    peak = max(peak,abs(sample))
                }
            }
            return .copied
        }

        // One gain per frame, shared by L/R (also with split buffers).
        for f in 0..<frames {
            if gain != target {
                let next = gain + (target-gain)*smoothing
                gain = next == gain || abs(target-gain) < 0.00015 ? target : next
            }
            var base = 0
            for i in 0..<used {
                let buf = output[i]
                let n = Int(buf.mNumberChannels)
                let dst = buf.mData!.assumingMemoryBound(to:Float.self)
                for c in 0..<n {
                    let ch = base + c
                    var v:Float = 0
                    if ch < channels || channels == 1 {
                        let lane = channels == 1 ? 0 : ch
                        let src = input[first+(planar ? lane : 0)].mData!.assumingMemoryBound(to:Float.self)
                        v = src[f*sourceWidth+(planar ? 0 : lane)]
                    }
                    if channels == 2 && outputChannels == 1 {
                        let right = input[first+(planar ? 1 : 0)].mData!.assumingMemoryBound(to:Float.self)
                        v = 0.5*v + 0.5*right[f*sourceWidth+(planar ? 0 : 1)]
                    }
                    peak = max(peak,abs(v))
                    dst[f*n+c] = DirectRoute.sample(v,gain:gain)
                }
                base += n
            }
        }
        return .processed
    }
}
