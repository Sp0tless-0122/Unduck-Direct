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

/// HAL does not identify who made a change. Protect a new connection or
/// explicit click briefly, then honor switches between established devices.
public struct OutputPolicy: Sendable {
    public private(set) var enabled: Bool
    public private(set) var wiredUID: String?
    public private(set) var temporaryUID: String?
    public private(set) var fixed = false
    private var choice = OutputChoice()
    private var seen = Set<String>()
    private var connectedAt = [String:TimeInterval]()
    private var protectUntil: TimeInterval = 0
    private var pending = false
    public var uid: String? { choice.uid }
    public init(enabled: Bool = true) { self.enabled = enabled }

    public mutating func setPriority(_ on: Bool) {
        enabled = on
        choose(nil)
    }

    public mutating func choose(_ device: AudioOutputDevice?, pin: Bool = false) {
        temporaryUID = nil
        fixed = false
        if enabled, let wiredUID {
            if let device, device.uid != wiredUID { temporaryUID = device.uid }
            choice.choose(temporaryUID ?? wiredUID)
        } else {
            choice.choose(device?.uid)
            fixed = pin && device != nil
        }
        pending = true
    }

    public mutating func evaluate(actual: String?, available: [AudioOutputDevice],
                                  now: TimeInterval) -> OutputChoice.Decision {
        guard !available.isEmpty else { return .wait }
        let wire = available.first { $0.port == .wired }?.uid
        let changed = wire != wiredUID
        wiredUID = wire
        let keys = Set(available.map(\.uid))
        for key in keys.subtracting(seen) { connectedAt[key] = now }
        for key in seen.subtracting(keys) { connectedAt.removeValue(forKey:key) }
        seen = keys

        if enabled {
            let lost = temporaryUID.map { !keys.contains($0) } ?? false
            if changed || lost { choose(nil) }
        }
        if pending {
            protectUntil = now + 2.2
            pending = false
        }
        if !fixed && now >= protectUntil {
            if !enabled || wire == nil {
                if choice.uid != nil { choice.choose(nil) }
                return .follow
            }
            // A Bluetooth device taking over as it connects is automatic.
            // A later switch between existing endpoints is treated as intentional.
            if let actual, actual != choice.uid, keys.contains(actual) {
                let established = now - (connectedAt[actual] ?? now) >= 3
                if actual == wire || established {
                    temporaryUID = actual == wire ? nil : actual
                    choice.choose(actual)
                    protectUntil = now + 0.75
                }
            }
        }
        let result = choice.evaluate(actual:actual,available:available,now:now)
        if result == .disconnected { fixed = false }
        if result == .matched && !fixed {
            if !enabled || wire == nil {
                choice.choose(nil)
            } else {
                protectUntil = min(protectUntil,now + 0.65)
            }
        }
        return result
    }

    public func releaseDelay(now:TimeInterval) -> TimeInterval? {
        guard !fixed, uid != nil, !enabled || wiredUID == nil else { return nil }
        return max(0,protectUntil-now)
    }
}
