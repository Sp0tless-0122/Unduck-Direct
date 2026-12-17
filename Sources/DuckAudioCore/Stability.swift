import Foundation
import CoreAudio

/// Monotonic time. Ignore a brief loss of microphone activity during a route change.
/// Only an observed call gets a grace period. A missing input never starts a call.
public struct CallDetection: Sendable {
    private var seen: Double?
    private var holdUntil: Double = 0
    public init() {}
    public mutating func update(input: Bool?, routeChanged: Bool, now: Double) -> Bool {
        if input == true { seen = now }
        guard let last = seen else { return false }
        if routeChanged { holdUntil = max(holdUntil, min(last + 8, now + 4)) }
        let deadline = max(holdUntil, last + (input == nil ? 4 : 1.25))
        if now < deadline { return true }
        seen = nil
        holdUntil = 0
        return false
    }
}

public struct RenderProgress: Sendable {
    private var last: Int = 0
    private var advanced: Double?
    public init() {}
    public mutating func stalled(blocks: Int, now: Double) -> Bool {
        if advanced == nil || last != blocks {
            last = blocks
            advanced = now
            return false
        }
        return now - (advanced ?? now) >= 2
    }
}

public struct RouteRetry: Sendable {
    public private(set) var next: Double = 0
    private var delay: Double = 0.25
    public init() {}
    public mutating func failed(now: Double) {
        next = now + delay
        delay = min(delay * 2, 8)
    }
}

public enum ChannelBalance {
    public static func scaled(left: Float, right: Float, to level: Float) -> (Float,Float) {
        let high = max(left,right)
        guard high > 0 else { return (level,level) }
        return (level * (left/high),level * (right/high))
    }
}

public enum OutputTargets {
    public static func read(_ process: AudioObjectID) -> Set<AudioDeviceID> {
        let ids = try? CoreAudioProperty.readAudioObjectIDs(objectID:process,
            address:CoreAudioProperty.address(kAudioProcessPropertyDevices,scope:kAudioObjectPropertyScopeOutput))
        return Set((ids ?? []).filter { $0 != kAudioObjectUnknown })
    }
    public static func matches(_ targets: Set<AudioDeviceID>, device: AudioDeviceID) -> Bool {
        device != kAudioObjectUnknown && targets == [device]
    }
}
