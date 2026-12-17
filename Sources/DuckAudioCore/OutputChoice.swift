import CoreAudio
import Foundation

/// A manual selection is scoped to one connection. Device numbers can be
/// reused by a different endpoint, so the UID is the only persistent key here.
public struct OutputChoice: Sendable {
    public enum Decision: Equatable, Sendable {
        case follow, matched, wait, select(AudioDeviceID), disconnected, conflict
    }
    public private(set) var uid: String?
    private var attempts: [TimeInterval] = []
    private var missingSince: TimeInterval?
    public init() {}

    public mutating func choose(_ key: String?) {
        uid = key
        attempts = []
        missingSince = nil
    }

    public mutating func evaluate(actual: String?, available: [AudioOutputDevice], now: TimeInterval) -> Decision {
        guard let uid else { return .follow }
        if actual == uid { missingSince = nil; return .matched }
        guard let device = available.first(where: { $0.uid == uid }) else {
            // Device lists can be empty for a moment while Bluetooth renegotiates.
            if missingSince == nil { missingSince = now }
            if now - (missingSince ?? now) < 1.2 { return .wait }
            choose(nil)
            return .disconnected
        }
        missingSince = nil
        attempts.removeAll { now - $0 > 12 }
        // Core Audio changes are asynchronous. Give each one time to settle.
        if let last = attempts.last, now - last < 0.45 { return .wait }
        guard attempts.count < 5 else {
            choose(nil)
            return .conflict
        }
        attempts.append(now)
        return .select(device.id)
    }
}
