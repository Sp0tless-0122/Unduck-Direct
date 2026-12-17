import CoreAudio
import Foundation

/// Only compare HAL client formats. A physical DAC may consume integer samples;
/// the application renders to the virtual format of the aggregate stream.
public struct StreamShape: Equatable, Sendable {
    public let rate: Double
    public let channels: Int
    public let planar: Bool
    public let floats: Bool
    public init(_ f: AudioStreamBasicDescription) {
        rate = f.mSampleRate
        channels = Int(f.mChannelsPerFrame)
        planar = f.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        floats = f.mFormatID == kAudioFormatLinearPCM && f.mBitsPerChannel == 32 &&
            (f.mFormatFlags & kAudioFormatFlagIsFloat) != 0 &&
            (f.mFormatFlags & kAudioFormatFlagIsBigEndian) == 0 &&
            f.mBytesPerFrame == 4 * (planar ? 1 : f.mChannelsPerFrame)
    }
    public var usable: Bool {
        floats && rate.isFinite && rate > 0 && channels > 0 && channels <= 64
    }
    public static func format(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> Self? {
        var address = CoreAudioProperty.address(selector)
        var f = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout.size(ofValue:f))
        guard AudioObjectGetPropertyData(id,&address,0,nil,&size,&f) == noErr,
              size == MemoryLayout<AudioStreamBasicDescription>.size else { return nil }
        return Self(f)
    }
    static func streams(_ device: AudioDeviceID, scope: AudioObjectPropertyScope) -> [AudioObjectID] {
        (try? CoreAudioProperty.readAudioObjectIDs(objectID:device,
            address:CoreAudioProperty.address(kAudioDevicePropertyStreams,scope:scope))) ?? []
    }
    static func virtual(_ id:AudioObjectID) -> Self? { format(id,kAudioStreamPropertyVirtualFormat) }
    static func clock(_ id: AudioObjectID) -> UInt32? {
        let a = CoreAudioProperty.address(kAudioDevicePropertyClockDomain)
        guard CoreAudioProperty.hasProperty(objectID:id,address:a) else { return nil }
        return try? CoreAudioProperty.readUInt32(objectID:id,address:a)
    }
    public static func needsDriftCorrection(source: UInt32?, device: UInt32?, ratesMatch: Bool) -> Bool {
        guard let source, source != 0, source == device, ratesMatch else { return true }
        return false
    }
}

/// Capture one unambiguous output stream. For multi-stream hardware use the
/// compatibility route instead of guessing which bus the user is listening to.
public struct DeviceStream: Equatable, Sendable {
    let stream: AudioObjectID
    let index: Int
    let shape: StreamShape
    let count: Int
    public var singleStream: Bool { count == 1 }
    public var rate: Double { shape.rate }
    public var channels: Int { shape.channels }
    public static func read(_ id: AudioDeviceID) -> DeviceStream? {
        guard id != kAudioObjectUnknown else { return nil }
        let ids = StreamShape.streams(id,scope:kAudioObjectPropertyScopeOutput)
        for (i,s) in ids.enumerated() {
            guard let f = StreamShape.virtual(s), f.usable else { continue }
            return Self(stream:s,index:i,shape:f,count:ids.count)
        }
        return nil
    }
    func canBind(_ process: AudioObjectID, to device: AudioDeviceID) -> Bool {
        guard count == 1 else { return false }
        let targets = (try? CoreAudioProperty.readAudioObjectIDs(objectID:process,
            address:CoreAudioProperty.address(kAudioProcessPropertyDevices,scope:kAudioObjectPropertyScopeOutput))) ?? []
        return OutputTargets.matches(Set(targets),device:device)
    }
}

public struct RenderStats: Sendable {
    public let native: Bool
    public let tapRate: Double
    public let rate: Double
    public let channels: Int
    public let drift: Bool
    public let copying: Bool
    public let copied: Int
    public let rendered: Int
    public let faults: Int
    public let copyErrors: Int
    public var summary: String {
        "route=\(native ? "device" : "compatible") tapHz=\(tapRate) outHz=\(rate) channels=\(channels) drift=\(drift) copy=\(copied) rendered=\(rendered) faults=\(faults) copyMismatch=\(copyErrors)"
    }
}
