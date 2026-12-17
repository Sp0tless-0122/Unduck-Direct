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
    private var retryAfter: Double = 0
    private var cooldown: Double = 2
    private var missingSince: TimeInterval?
    public init() {}

    public mutating func choose(_ key: String?) {
        uid = key
        retryAfter = 0
        cooldown = 2
        attempts = []
        missingSince = nil
    }

    public mutating func evaluate(actual: String?, available: [AudioOutputDevice], now: TimeInterval) -> Decision {
        guard let uid else { return .follow }
        if actual == uid {
            missingSince = nil
            if let last = attempts.last, now - last > 12 { attempts = []; cooldown = 2; retryAfter = 0 }
            return .matched
        }
        guard let device = available.first(where: { $0.uid == uid }) else {
            // Device lists can be empty for a moment while Bluetooth renegotiates.
            if missingSince == nil { missingSince = now }
            if now - (missingSince ?? now) < 1.2 { return .wait }
            choose(nil)
            return .disconnected
        }
        missingSince = nil
        if now < retryAfter { return .wait }
        attempts.removeAll { now - $0 > 12 }
        // Core Audio changes are asynchronous. Give each one time to settle.
        if let last = attempts.last, now - last < 0.45 { return .wait }
        guard attempts.count < 5 else {
            // Keep the UID through contention. Retry one write at a time after the burst.
            retryAfter = now + cooldown
            cooldown = min(cooldown * 2, 16)
            attempts.removeFirst()
            return .conflict
        }
        if cooldown > 2 {
            retryAfter = now + cooldown
            cooldown = min(cooldown * 2,16)
        }
        attempts.append(now)
        return .select(device.id)
    }
}

/// Resolves connection-scoped user choices before applying OutputChoice's
/// bounded retries. Only "enabled" belongs in preferences.
public struct OutputPolicy: Sendable {
    public private(set) var enabled: Bool
    public private(set) var wiredUID: String?
    public private(set) var temporaryUID: String?
    private var choice = OutputChoice()
    public var uid: String? { choice.uid }
    public init(enabled: Bool = true) { self.enabled = enabled }

    public mutating func setPriority(_ on: Bool) {
        enabled = on
        choose(nil)
    }

    public mutating func choose(_ device: AudioOutputDevice?) {
        temporaryUID = nil
        if enabled, let wiredUID {
            if let device, device.uid != wiredUID { temporaryUID = device.uid }
            choice.choose(temporaryUID ?? wiredUID)
        } else {
            choice.choose(device?.uid)
        }
    }

    public mutating func evaluate(actual: String?, available: [AudioOutputDevice],
                                  now: TimeInterval) -> OutputChoice.Decision {
        // An empty HAL snapshot can be an in-progress refresh, not a disconnect.
        guard !available.isEmpty else { return .wait }
        let wire = available.first { $0.port == .wired }?.uid
        let changed = wire != wiredUID
        wiredUID = wire
        if enabled {
            // A valid list without the manually chosen device ends its exception
            // even when the default output property still points to its old UID.
            let lost = temporaryUID.map { key in !available.contains { $0.uid == key } } ?? false
            if changed || lost { choose(nil) }
        }
        return choice.evaluate(actual:actual,available:available,now:now)
    }
}
