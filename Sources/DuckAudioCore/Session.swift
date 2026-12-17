import Foundation

public struct MixSetting: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var volume: Double
    public var muted: Bool
    public init(enabled: Bool = false, volume: Double = 1, muted: Bool = false) {
        self.enabled = enabled
        self.volume = PerAppVolumeCurve.snapped(volume)
        self.muted = muted
    }
    public var gain: Float? {
        DirectRoute.gain(mix: enabled, inCall: false, volume: volume, muted: muted)
    }

    public var duringCall: Self {
        enabled ? self : Self(enabled: true)
    }
}

public struct MixSession: Sendable {
    public enum Control: String, CaseIterable, Sendable {
        case automatic = "自动", on = "手动开启", off = "手动关闭"
    }
    public private(set) var daily: [String: MixSetting]
    public private(set) var calls: [String: MixSetting]
    public private(set) var detected = false
    public private(set) var control: Control = .automatic
    public init(daily: [String: MixSetting] = [:], calls: [String: MixSetting] = [:]) {
        func normalized(_ value: MixSetting) -> MixSetting {
            MixSetting(enabled:value.enabled, volume:value.volume, muted:value.muted)
        }
        self.daily = daily.mapValues(normalized)
        self.calls = calls.mapValues(normalized)
    }
    public init(restoring store: UserDefaults) {
        func read(_ key: String) -> [String: MixSetting] {
            guard let data = store.data(forKey:key) else { return [:] }
            return (try? JSONDecoder().decode([String:MixSetting].self,from:data)) ?? [:]
        }
        // Preserve pre-1.2 daily preferences on the first and subsequent launches.
        self.init(daily:read("Daily"),calls:read("CallMix"))
    }
    public func saveActive(to store: UserDefaults) throws {
        let data = try JSONEncoder().encode(active ? calls : daily)
        store.set(data, forKey:active ? "CallMix" : "Daily")
    }
    // Normalize child process variants even when the parent GUI app is
    // temporarily unavailable during a track or output change.
    public static func appKey(_ raw: String) -> String {
        let id = raw.lowercased()
        if let suffix = id.range(of:".helper"), suffix.upperBound == id.endIndex || id[suffix.upperBound] == "." {
            return String(id[..<suffix.lowerBound])
        }
        return id
    }
    public var active: Bool { control == .on || (control == .automatic && detected) }

    // Don't expire a manual override unless a real detection has ended.
    public mutating func update(detected next: Bool, choice: Control? = nil) {
        if detected && !next { control = .automatic }
        detected = next
        if let choice { control = choice == .off && !next ? .automatic : choice }
    }

    public func setting(_ key: String) -> MixSetting {
        let canonical = Self.appKey(key)
        let normal = daily[canonical] ?? daily[key] ?? MixSetting()
        guard active else { return normal }
        return calls[canonical] ?? calls[key] ?? normal.duringCall
    }

    @discardableResult public mutating func rememberCallDefaults<S: Sequence>(_ keys:S) -> Bool where S.Element == String {
        guard active else { return false }
        var changed = false
        for raw in keys {
            let key = Self.appKey(raw)
            guard calls[key] == nil else { continue }
            calls[key] = setting(key)
            changed = true
        }
        return changed
    }

    public mutating func set(_ value: MixSetting, key: String) {
        let key = Self.appKey(key)
        let value = MixSetting(enabled:value.enabled,volume:value.volume,muted:value.muted)
        if active {
            var call = value
            call.enabled = true
            calls[key] = call
        } else { daily[key] = value }
    }

    public static func fade(from: Float, to: Float, elapsed: Double) -> Float {
        let t = Float(min(1, max(0, elapsed)))
        return from + (to - from) * t * t * (3 - 2 * t)
    }
}

public struct CallRule: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let aliases: [String]
    public var enabled = true
    public init(_ name: String, _ id: String, _ aliases: [String] = []) {
        self.name = name
        self.id = id.lowercased()
        self.aliases = aliases.map { $0.lowercased() }
    }
    public static let presets = [
        Self("微信", "com.tencent.xinWeChat", ["WeChat", "Weixin"]),
        Self("QQ", "com.tencent.qq", ["QQ"]),
        Self("FaceTime", "com.apple.FaceTime", ["avconferenced", "com.apple.avconferenced"]),
        Self("Discord", "com.hnc.Discord", ["discordcanary", "com.hnc.discordptb"]),
        Self("KOOK", "cn.kook.app", ["com.kook.app","cn.kaiheila.app","kaiheila","com.kaiheila.app","开黑啦"]),
        Self("YY", "com.yy.mac", ["com.yy.yy","YY语音","YYMac","com.duowan.yy"]),
        Self("腾讯会议", "com.tencent.meeting", ["wemeetapp","com.tencent.wemeetapp","Tencent Meeting"]),
        Self("飞书", "com.electron.lark", ["com.bytedance.lark","Lark","Feishu"]),
        Self("钉钉", "com.alibaba.DingTalkMac", ["DingTalk","com.alibaba.dingtalk"]),
        Self("Zoom", "us.zoom.xos", ["zoom.us","Zoom Workplace"]),
        Self("Teams", "com.microsoft.teams2", ["com.microsoft.teams","Microsoft Teams"]),
        Self("Safari", "com.apple.Safari"),
        Self("Chrome", "com.google.Chrome", ["Google Chrome"]),
        Self("Edge", "com.microsoft.edgemac", ["Microsoft Edge"])
    ]
    public func matches(bundle: String, process: String) -> Bool {
        let b = bundle.lowercased(), p = process.lowercased()
        func match(_ str: String) -> Bool {
            !str.isEmpty && (b == str || b.hasPrefix(str + ".") || p == str || p.hasPrefix(str + " helper"))
        }
        return match(id) || match(name.lowercased()) || aliases.contains(where: match)
    }
}
