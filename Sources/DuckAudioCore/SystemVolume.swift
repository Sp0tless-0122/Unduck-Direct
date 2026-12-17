import CoreAudio
import Foundation

/// A selectable hardware output (built-in speakers, AirPods, external DAC, …).
public struct AudioOutputDevice: Identifiable, Equatable, Sendable {
    public let id: AudioDeviceID
    public let name: String
    public let uid: String
    public let icon: String
    public init(id: AudioDeviceID, name: String, uid: String, icon: String = "speaker.wave.2") {
        self.id = id; self.name = name; self.uid = uid; self.icon = icon
    }
}

/// Reads/sets the real macOS system output volume + device name — for the
/// master "System Output" row at the top of the mixer.
public enum SystemVolume {
    private static let system = AudioObjectID(kAudioObjectSystemObject)

    private static func addr(_ selector: AudioObjectPropertySelector,
                             _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                             _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    public static func defaultOutputDevice() -> AudioDeviceID {
        var dev = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var a = addr(kAudioHardwarePropertyDefaultOutputDevice)
        AudioObjectGetPropertyData(system, &a, 0, nil, &size, &dev)
        return dev
    }

    public static func uid(of id: AudioDeviceID) -> String? {
        guard id != kAudioObjectUnknown else { return nil }
        return try? CoreAudioProperty.readCFString(objectID:id, address:addr(kAudioDevicePropertyDeviceUID))
    }

    public static func deviceName() -> String {
        let dev = defaultOutputDevice()
        guard dev != kAudioObjectUnknown else { return "Output" }
        return name(of: dev) ?? "Output"
    }

    private static func name(of dev: AudioDeviceID) -> String? {
        var a = addr(kAudioObjectPropertyName)
        var size = UInt32(MemoryLayout<CFString?>.size)
        var name: Unmanaged<CFString>?
        guard AudioObjectGetPropertyData(dev, &a, 0, nil, &size, &name) == noErr, let name else { return nil }
        return name.takeRetainedValue() as String
    }

    /// Does this device have at least one output channel?
    private static func hasOutput(_ dev: AudioDeviceID) -> Bool {
        var a = addr(kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeOutput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(dev, &a, 0, nil, &size) == noErr, size > 0 else { return false }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size),
                                                    alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(dev, &a, 0, nil, &size, raw) == noErr else { return false }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) } > 0
    }

    private static func transportType(_ dev: AudioDeviceID) -> UInt32 {
        var a = addr(kAudioDevicePropertyTransportType)
        var t: UInt32 = 0; var size = UInt32(4)
        AudioObjectGetPropertyData(dev, &a, 0, nil, &size, &t)
        return t
    }

    private static func isHidden(_ dev: AudioDeviceID) -> Bool {
        var a = addr(kAudioDevicePropertyIsHidden)
        guard AudioObjectHasProperty(dev, &a) else { return false }
        var h: UInt32 = 0; var size = UInt32(4)
        AudioObjectGetPropertyData(dev, &a, 0, nil, &size, &h)
        return h != 0
    }

    /// Real, user-selectable output devices — matches what macOS Sound settings
    /// lists (built-in, AirPods, USB/HDMI…). Hides virtual/aggregate/loopback
    /// drivers (NoMachine, BlackHole, our own private aggregate, etc.).
    public static func outputDevices() -> [AudioOutputDevice] {
        var a = addr(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &a, 0, nil, &size) == noErr else { return [] }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(system, &a, 0, nil, &size, &ids) == noErr else { return [] }

        let hiddenTransports: Set<UInt32> = [
            kAudioDeviceTransportTypeVirtual,
            kAudioDeviceTransportTypeAggregate,
            kAudioDeviceTransportTypeAutoAggregate
        ]
        return ids.compactMap { dev in
            guard hasOutput(dev), !isHidden(dev),
                  !hiddenTransports.contains(transportType(dev)),
                  let n = name(of: dev), let key = uid(of:dev), !key.isEmpty else { return nil }
            let icon: String
            switch transportType(dev) {
            case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
                icon = "antenna.radiowaves.left.and.right"
            case kAudioDeviceTransportTypeBuiltIn:
                let jack = key.lowercased().contains("headphone") || n.contains("耳机") || n.lowercased().contains("headphone")
                icon = jack ? "headphones" : "laptopcomputer"
            case kAudioDeviceTransportTypeAirPlay: icon = "airplayaudio"
            case kAudioDeviceTransportTypeUSB: icon = "cable.connector"
            default: icon = "speaker.wave.2"
            }
            return AudioOutputDevice(id: dev, name: n, uid:key, icon:icon)
        }
    }

    /// Switch the macOS default output device (so audio actually moves there).
    @discardableResult public static func setDefaultOutputDevice(_ id: AudioDeviceID, expectedUID: String) -> OSStatus {
        guard uid(of:id) == expectedUID, hasOutput(id) else { return kAudioHardwareBadDeviceError }
        var a = addr(kAudioHardwarePropertyDefaultOutputDevice)
        var dev = id
        return AudioObjectSetPropertyData(system, &a, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &dev)
    }

    private static func writable(_ dev:AudioDeviceID, _ selector:UInt32, _ channel:UInt32 = 0) -> Bool {
        var a = addr(selector,kAudioObjectPropertyScopeOutput,channel)
        var flag:DarwinBoolean = false
        return AudioObjectHasProperty(dev,&a) && AudioObjectIsPropertySettable(dev,&a,&flag) == noErr && flag.boolValue
    }
    private static func scalar(_ dev:AudioDeviceID,_ channel:UInt32) -> Float? {
        var a = addr(kAudioDevicePropertyVolumeScalar,kAudioObjectPropertyScopeOutput,channel)
        var value:Float = 0, size:UInt32 = 4
        guard AudioObjectHasProperty(dev,&a), AudioObjectGetPropertyData(dev,&a,0,nil,&size,&value) == noErr,
              value.isFinite, (0...1).contains(value) else { return nil }
        return value
    }
    public static func canMute(_ dev:AudioDeviceID) -> Bool { writable(dev,kAudioDevicePropertyMute) }
    public static func canSetVolume(_ dev:AudioDeviceID) -> Bool {
        let sel = kAudioDevicePropertyVolumeScalar
        if scalar(dev,0) != nil { return writable(dev,sel) }
        return writable(dev,sel,1) && writable(dev,sel,2) && scalar(dev,1) != nil && scalar(dev,2) != nil
    }
    public static func volume() -> Float? {
        let dev = defaultOutputDevice()
        if let v = scalar(dev,0) { return v }
        guard let l = scalar(dev,1), let r = scalar(dev,2) else { return nil }
        return max(l,r)
    }
    @MainActor private static var zeroBalance:[String:(Float,Float)] = [:]
    @MainActor @discardableResult public static func setVolume(_ value:Float, expected:AudioDeviceID? = nil) -> Bool {
        let dev = defaultOutputDevice()
        guard expected == nil || expected == dev, canSetVolume(dev) else { return false }
        let v = min(1,max(0,value))
        func write(_ channel:UInt32,_ value:Float) -> Bool {
            var a = addr(kAudioDevicePropertyVolumeScalar,kAudioObjectPropertyScopeOutput,channel)
            var x = value
            return AudioObjectSetPropertyData(dev,&a,0,nil,4,&x) == noErr
        }
        if writable(dev,kAudioDevicePropertyVolumeScalar) { return write(0,v) }
        guard let l = scalar(dev,1), let r = scalar(dev,2),let key = uid(of:dev) else { return false }
        if max(l,r) > 0 { zeroBalance[key] = (l,r) }
        let old = zeroBalance[key] ?? (l,r)
        let pair = ChannelBalance.scaled(left:old.0,right:old.1,to:v)
        guard write(1,pair.0) else { return false }
        if !write(2,pair.1) { _ = write(1,l); return false }
        return true
    }

    public static func isMuted() -> Bool {
        let dev = defaultOutputDevice()
        guard dev != kAudioObjectUnknown else { return false }
        var a = addr(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput)
        guard AudioObjectHasProperty(dev, &a) else { return false }
        var m: UInt32 = 0; var z = UInt32(4)
        AudioObjectGetPropertyData(dev, &a, 0, nil, &z, &m)
        return m != 0
    }

    @discardableResult public static func setMuted(_ muted:Bool, expected:AudioDeviceID? = nil) -> Bool {
        let dev = defaultOutputDevice()
        guard expected == nil || dev == expected, canMute(dev) else { return false }
        var a = addr(kAudioDevicePropertyMute,kAudioObjectPropertyScopeOutput)
        var m:UInt32 = muted ? 1 : 0
        return AudioObjectSetPropertyData(dev,&a,0,nil,4,&m) == noErr
    }
}
