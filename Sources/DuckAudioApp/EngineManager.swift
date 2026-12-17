import UniformTypeIdentifiers
import AppKit
import SwiftUI
import CoreAudio
import ServiceManagement
import DuckAudioCore
import OSLog

// Only read this app's own AudioCapture status and show macOS's consent dialog.
// If the OS no longer exports these symbols, keep the native audio path.
@MainActor enum AudioConsent {
    private static let framework = dlopen("/System/Library/PrivateFrameworks/TCC.framework/TCC", RTLD_LAZY)
    private static let audio = "kTCCServiceAudioCapture" as CFString
    static func status() -> Int {
        typealias Check = @convention(c) (CFString, CFDictionary?) -> Int32
        guard let framework, let f = dlsym(framework, "TCCAccessPreflight") else { return -1 }
        return Int(unsafeBitCast(f, to: Check.self)(audio,nil))
    }
    static func request() {
        typealias Request = @convention(c) (CFString, CFDictionary?, @escaping @convention(block) (Bool) -> Void) -> Void
        if status() == 2, let framework, let f = dlsym(framework,"TCCAccessRequest") {
            unsafeBitCast(f, to: Request.self)(audio, nil) { _ in }
        } else if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture") {
            NSWorkspace.shared.open(url)
        }
    }
}

struct MixerApp: Identifiable {
    let id: String
    var name: String
    var icon: NSImage?
    var ids: [AudioObjectID] = []
}
private struct Identity {
    let key: String
    let name: String
    let app: NSRunningApplication?
}

@MainActor final class EngineManager: ObservableObject {
    @Published var session: MixSession
    @Published var rules: [CallRule]
    @Published var favorites: Set<String>
    @Published var apps: [MixerApp] = []
    @Published var available: [MixerApp] = []
    @Published var callers: [String] = []
    @Published var authorized = false
    @Published var returning = false
    @Published var issue = ""
    @Published var launchAtLogin = false
    @Published var systemVolume = 1.0
    @Published var systemMuted = false
    @Published var outputDeviceName = ""
    @Published var outputDevices: [AudioOutputDevice] = []
    @Published var outputDeviceID: AudioDeviceID = 0
    @Published var tapped: Set<AudioObjectID> = []
    var modeChanged: ((MixSession.Control, Bool, Bool) -> Void)?
    private let control = DispatchQueue(label:"local.unduck.direct.control",qos:.userInitiated)
    private lazy var engine = PerAppTapEngine(verifyCopies:true,controlQueue:control)
    private lazy var events = AudioEvents { [weak self] in self?.scanAfter = 0; self?.wake(after:0.025) }
    private var wakeup:Task<Void,Never>?
    private var wakeTime = Double.infinity
    private var detection = CallDetection()
    private var snapshot:[AudioProcessInfo] = []
    private var targets:[AudioObjectID:Set<AudioDeviceID>] = [:]
    private var settlingUntil:Double = 0
    private var retry = RouteRetry()
    private var rebuilding = false
    private var revision = 0
    @Published var volumeWritable = false
    @Published var muteWritable = false
    @Published var volumeReadable = false
    @Published var diagnostics:[AudioObjectID:RenderStats] = [:]
    @Published var duckStatus = "待机"
    private var now:Double { ProcessInfo.processInfo.systemUptime }

    private func wake(after seconds:Double) {
        let time = now + max(0.015,seconds)
        guard started, time < wakeTime else { return }
        wakeTime = time
        wakeup?.cancel()
        wakeup = Task { @MainActor [weak self] in
            try? await Task.sleep(for:.seconds(max(seconds,0.015)))
            guard !Task.isCancelled, let self else { return }
            self.wakeTime = .infinity
            self.poll()
        }
    }
    @Published var formatDescription = "直通"
    @Published var processingDescription = "当前没有应用由软件处理"
    private var liveStream: DeviceStream?
    private var reportedStats = Set<AudioObjectID>()
    private var started = false
    private var visible = false
    private var clock: Timer?
    private var fade: Task<Void,Never>?
    private var currentOutput: [AudioObjectID:String] = [:]
    private var currentDevice: AudioDeviceID = 0
    private var currentUID: String?
    private var outputChoice: OutputPolicy
    @Published private(set) var wiredPriority: Bool
    @Published private(set) var temporaryUID: String?
    var wiredDevice: AudioOutputDevice? { outputDevices.first { $0.port == .wired } }
    var currentEndpoint: AudioOutputDevice? { outputDevices.first { $0.id == outputDeviceID } }
    var rateLabel: String {
        guard let rate = liveStream?.rate else { return "" }
        return (rate / 1000).formatted(.number.precision(.fractionLength(0...2))) + " kHz"
    }
    private var scanAfter = 0.0
    private var temporaryEndpoint: AudioOutputDevice?
    private var routeListener: AudioObjectPropertyListenerBlock?
    private var verifyOutput: Task<Void,Never>?
    private var noticeExpiry = Date.distantPast
    @Published var pinnedUID: String?
    @Published private(set) var fixedOutput = false
    @Published var outputNotice = ""
    private var outputAddress = AudioObjectPropertyAddress(mSelector:kAudioHardwarePropertyDefaultOutputDevice,
        mScope:kAudioObjectPropertyScopeGlobal,mElement:kAudioObjectPropertyElementMain)
    private let hardware = AudioObjectID(kAudioObjectSystemObject)
    private var lastCheck = Date.distantPast
    private let store = UserDefaults.standard
    private let log = Logger(subsystem:"local.unduck.direct",category:"audio")
    private var previousReport = ""
    private var refreshNeeded = true

    init() {
        func load<T: Decodable>(_ key: String, _ fallback: T) -> T {
            guard let data = UserDefaults.standard.data(forKey:key) else { return fallback }
            return (try? JSONDecoder().decode(T.self,from:data)) ?? fallback
        }
        let prefer = store.object(forKey:"PreferBuiltInHeadphones") as? Bool ?? true
        wiredPriority = prefer
        outputChoice = OutputPolicy(enabled:prefer)
        session = MixSession(restoring: store)
        rules = load("Rules", CallRule.presets)
        favorites = load("Pins", Set<String>())
    }
    private func save<T: Encodable>(_ value: T, _ key: String) {
        if let data = try? JSONEncoder().encode(value) { store.set(data,forKey:key) }
    }
    func startEngine() {
        guard !started else { return }
        do { try engine.start() } catch { issue = "音频引擎启动失败"; return }
        started = true
        if CommandLine.arguments.contains("--login-on") { setLaunchAtLogin(true) }
        refreshLogin()
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _,_ in
            Task { @MainActor [weak self] in
                guard let self, self.started else { return }
                self.wake(after:0.025)
            }
        }
        if AudioObjectAddPropertyListenerBlock(hardware,&outputAddress,.main,listener) == noErr {
            routeListener = listener
        }
        poll()
        if AudioConsent.status() == 2 { AudioConsent.request() }
        let t = Timer(timeInterval:1.25,repeats:true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        t.tolerance = 0.06
        RunLoop.main.add(t, forMode: .common)
        clock = t
    }
    func stopEngine() {
        started = false
        store.synchronize()
        wakeup?.cancel()
        wakeTime = .infinity
        events.stop()
        verifyOutput?.cancel()
        if let listener = routeListener {
            AudioObjectRemovePropertyListenerBlock(hardware,&outputAddress,.main,listener)
            routeListener = nil
        }
        fade?.cancel()
        clock?.invalidate()
        let engine = self.engine
        control.sync { try? engine.stop() }
    }
    func menuDidOpen() {
        visible = true
        scanAfter = 0
        lastCheck = .distantPast
        refreshLogin()
        poll()
    }
    func menuDidClose() { visible = false }
    func refreshLogin() { launchAtLogin = SMAppService.mainApp.status == .enabled }
    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                if SMAppService.mainApp.status != .enabled { try SMAppService.mainApp.register() }
            } else { try SMAppService.mainApp.unregister() }
        } catch { log.error("Login: \(error.localizedDescription, privacy:.public)") }
        refreshLogin()
        if SMAppService.mainApp.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
    }

    private func identity(_ pid: pid_t, _ bid: String?, _ processName: String?) -> Identity {
        let parent = pid > 0 ? NSRunningApplication(processIdentifier:AudioAppMonitor.responsiblePID(for:pid)) : nil
        let child = pid > 0 ? NSRunningApplication(processIdentifier:pid) : nil
        let gui = child?.activationPolicy == .regular ? child : (parent?.activationPolicy == .regular ? parent : child)
        let bundle = MixSession.appKey(gui?.bundleIdentifier ?? bid ?? "")
        let name = gui?.localizedName ?? processName ?? bid ?? "进程 \(pid)"
        if bid?.lowercased().contains("avconferenced") == true || processName == "avconferenced" {
            return Identity(key:"com.apple.facetime",name:"FaceTime",app:gui)
        }
        return Identity(key:bundle.isEmpty ? "process."+name : bundle.lowercased(),name:name,app:gui)
    }

    private func poll() {
        guard started else { return }
        if Date().timeIntervalSince(lastCheck) >= 3 {
            lastCheck = Date()
            let ok = AudioConsent.status() == 0
            if ok != authorized {
                authorized = ok
                refreshNeeded = true
                revision += 1
                retry = RouteRetry()
                if !ok {
                    fade?.cancel(); returning = false
                    tapped = []; diagnostics = [:]
                    let engine = self.engine
                    control.async { try? engine.stop(); try? engine.start() }
                }
            }
        }
        let time = now
        let before = SystemVolume.defaultOutputDevice()
        let (device,uid) = resolveOutput()
        guard let processes = try? AudioProcessProbe.allProcesses() else {
            issue = "读取音频状态失败，正在重试"
            report()
            refreshNeeded = true
            return
        }
        let format = DeviceStream.read(device)
        events.observe(processes,device:device,outputs:outputDevices)
        let changed = device != currentDevice || uid != currentUID || format != liveStream
        let changingOutput = pinnedUID != nil && pinnedUID != uid
        let moving = changed || before != device || changingOutput
        if changingOutput && !outputChoice.fixed && outputDevices.contains(where:{ $0.uid == pinnedUID }) {
            settlingUntil = max(settlingUntil,time + 0.25)
            wake(after:0.26)
        }
        if changed {
            // A stable default already in use at launch needs no switch delay.
            let initial = currentUID == nil && currentDevice == 0 && before == device && time >= settlingUntil
            let delay = currentDevice != device && !initial ? 0.42 : 0.22
            settlingUntil = initial ? time : time + delay
            wake(after:delay + 0.01)
            if returning { fade?.cancel(); returning = false }
            reportedStats.removeAll()
            log.notice("Endpoint id=\(device,privacy:.public) rate=\(format?.rate ?? 0,privacy:.public) channels=\(format?.channels ?? 0,privacy:.public)")
        }
        var triggering = Set<String>()
        var unknownInput = false
        var routes:[AudioObjectID:Set<AudioDeviceID>] = [:]
        var outputs: [AudioObjectID:String] = [:]
        var info: [String:Identity] = [:]
        let me = (try? AudioProcessProbe.currentProcessObjectID()) ?? 0
        let previous = Dictionary(snapshot.map { ($0.objectID,$0) },uniquingKeysWith:{a,_ in a})
        snapshot = processes.map { p in
            if !p.outputKnown, let old = previous[p.objectID], old.pid == p.pid, old.isRunningOutput, old.outputKnown {
                return AudioProcessInfo(objectID:p.objectID,pid:p.pid,bundleID:p.bundleID,processName:p.processName,
                    isRunning:p.isRunning,isRunningInput:p.isRunningInput,isRunningOutput:true,inputKnown:p.inputKnown,outputKnown:false)
            }
            return p
        }
        for p in snapshot where p.pid != getpid() && p.objectID != me && (p.isRunningInput || p.isRunningOutput || !p.inputKnown) {
            let app = identity(p.pid ?? -1, p.bundleID, p.processName)
            if p.isRunningInput || !p.inputKnown {
                for rule in rules where rule.enabled {
                    if rule.matches(bundle:app.key,process:app.name) || rule.matches(bundle:p.bundleID ?? "",process:p.processName ?? "") {
                        if p.inputKnown { triggering.insert(rule.name) } else { unknownInput = true }
                    }
                }
            }
            if p.isRunningOutput {
                outputs[p.objectID] = app.key
                routes[p.objectID] = OutputTargets.read(p.objectID)
                info[app.key] = app
            }
        }
        let input:Bool? = !triggering.isEmpty ? true : (unknownInput ? nil : false)
        let detected = detection.update(input:input,routeChanged:moving,now:time)
        if detected && triggering.isEmpty { wake(after:0.32) }
        if !detected || !triggering.isEmpty {
            let names = triggering.sorted()
            if callers != names { callers = names }
        }
        if changed || outputs != currentOutput || routes != targets {
            if changed { tapped = []; diagnostics = [:] }
            currentUID = uid
            currentDevice = device
            liveStream = format
            currentOutput = outputs
            targets = routes
            retry = RouteRetry()
            revision += 1
            refreshNeeded = true
        }
        if detected != session.detected { transition(detected:detected) }
        if !rebuilding && engine.faulted {
            tapped = []
            issue = "通道停滞，正在恢复调音"
            reportedStats.removeAll()
            refreshNeeded = true
        }
        if refreshNeeded && !returning { reconcile() }
        if visible { updatePanel(info) }
        if visible || !tapped.isSubset(of:reportedStats) { updateDiagnostics() }
        report()
    }

    private func updateDiagnostics() {
        let values = engine.diagnostics
        for (id,stats) in values where !reportedStats.contains(id) {
            if stats.copied + stats.rendered >= 128 {
                let checked = min(stats.copied,128)
                log.notice("Audio check: \(stats.summary,privacy:.public) verifiedBlocks=\(checked,privacy:.public)")
                reportedStats.insert(id)
            }
        }
        guard visible else { return }
        diagnostics = values
        duckStatus = engine.duckStatus
        let hz = liveStream.map { "\(Int($0.rate)) Hz · \($0.channels) 声道" } ?? "等待设备"
        formatDescription = hz
        guard !values.isEmpty else {
            processingDescription = issue.isEmpty ? "当前直通，无接管通道" : issue
            return
        }
        let routes = values.values
        let native = routes.filter(\.native).count
        let faults = routes.reduce(0) { $0 + $1.faults + $1.copyErrors }
        let type = native == routes.count ? "设备流" : (native == 0 ? "兼容模式" : "混合模式")
        let sync = routes.contains { $0.drift } ? "漂移补偿开" : "漂移补偿关"
        processingDescription = "\(type) · Float32 · \(sync) · 缓冲异常 \(faults)"
    }

    func connected(_ app:MixerApp) -> Bool {
        authorized && !app.ids.isEmpty && app.ids.allSatisfy { id in
            guard tapped.contains(id), let stat = diagnostics[id],
                  OutputTargets.matches(targets[id] ?? [],device:currentDevice) else { return false }
            return stat.copied + stat.rendered > 0 && stat.copyErrors == 0 && stat.rate == liveStream?.rate
        }
    }
    func pathDescription(_ app:MixerApp) -> String {
        if app.ids.isEmpty { return "待播放" }
        if !session.setting(app.id).enabled {
            return app.ids.contains(where:tapped.contains) ? "恢复中" : "直通"
        }
        guard connected(app) else { return session.setting(app.id).gain == 0 ? "静音未生效" : "未接管" }
        let states = Set(app.ids.compactMap { id -> String? in
            guard let s = diagnostics[id] else { return nil }
            let type = s.native ? "设备流" : "兼容"
            let action = s.copying ? "复制" : (session.setting(app.id).gain == 0 ? "静音" : "调音")
            return "\(Int(s.tapRate))→\(Int(s.rate)) Hz · \(type) · \(action)"
        })
        return states.count == 1 ? states.first! : "多个通道 · 混合处理"
    }

    private func report() {
        let message = "wired=\(wiredPriority) jack=\(wiredDevice != nil) temporary=\(temporaryUID != nil) pinned=\(pinnedUID != nil) daily=\(session.daily.count) calls=\(session.calls.count) outputs=\(currentOutput.count) permission=\(authorized) login=\(launchAtLogin) call=\(session.active) override=\(session.control.rawValue) taps=\(engine.activeIDs.count) fade=\(returning) error=\(!issue.isEmpty)"
        guard message != previousReport else { return }
        previousReport = message
        log.notice("\(message,privacy:.public)")
        modeChanged?(session.control, session.active, authorized && issue.isEmpty)
    }
    private func updatePanel(_ info: [String:Identity]) {
        outputDeviceID = currentDevice
        outputDeviceName = SystemVolume.deviceName()
        systemMuted = SystemVolume.isMuted()
        volumeWritable = SystemVolume.canSetVolume(currentDevice)
        muteWritable = SystemVolume.canMute(currentDevice)
        let real = SystemVolume.volume()
        volumeReadable = real != nil
        systemVolume = Double(real ?? 0)
        var running: [String:MixerApp] = [:]
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            guard let bid = app.bundleIdentifier, app.processIdentifier != getpid() else { continue }
            let key = MixSession.appKey(bid)
            running[key] = MixerApp(id:key,name:app.localizedName ?? key,icon:app.icon)
        }
        var rows = running.filter { favorites.contains($0.key) }
        for (id,key) in currentOutput {
            if rows[key] == nil {
                rows[key] = running[key] ?? MixerApp(id:key,name:info[key]?.name ?? key,icon:info[key]?.app?.icon)
            }
            rows[key]?.ids.append(id)
        }
        apps = rows.values.sorted {
            if favorites.contains($0.id) != favorites.contains($1.id) { return favorites.contains($0.id) }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        available = running.values.filter { !favorites.contains($0.id) }.sorted { $0.name < $1.name }
    }
    private func reconcile() {
        refreshNeeded = true
        guard authorized else { tapped = []; refreshNeeded = false; return }
        if session.active {
            var copy = session
            if copy.rememberCallDefaults(currentOutput.values) {
                session = copy
                do { try session.saveActive(to:store) }
                catch { notice("通话音量未保存") }
            }
        }
        guard !rebuilding, !returning else { return }
        let gains = currentOutput.compactMapValues { session.setting($0).gain }
        let desired = Set(gains.keys)
        let device = currentDevice, format = liveStream
        let ready = format?.singleStream == true && device != 0 && currentUID != nil
        let pending = max(settlingUntil,retry.next) - now
        if pending > 0 && !desired.isEmpty {
            if now < settlingUntil { issue = "正在确认输出设备，调音暂未确认" }
            wake(after:pending + 0.01)
            return
        }
        let eligible = gains.filter { ready && OutputTargets.matches(targets[$0.key] ?? [],device:device) }
        let excluded = desired.subtracting(eligible.keys)
        let separate = excluded.contains { !(targets[$0] ?? []).isEmpty && targets[$0] != [device] }
        let unavailable = !excluded.isEmpty
        let version = revision
        let batch = snapshot
        let call = session.active
        let engine = self.engine
        refreshNeeded = false
        rebuilding = true
        if !desired.isSubset(of:tapped) && issue.isEmpty { issue = "通道连接中，静音与音量暂未确认" }
        control.async { [weak self] in
            let failure:String?
            do {
                if device == 0 || format == nil {
                    try engine.stop()
                    try engine.start()
                } else {
                    try engine.rebuild(inCall:call,snapshot:batch,expectedDevice:device,expectedStream:format) { _ in eligible }
                }
                failure = nil
            } catch { failure = String(describing:error) }
            let ids = engine.activeIDs
            Task { @MainActor [weak self] in
                guard let self, self.started else { return }
                self.rebuilding = false
                self.tapped = self.authorized ? ids : []
                self.reportedStats.formIntersection(self.tapped)
                guard self.authorized else { self.report(); return }
                if version != self.revision || self.refreshNeeded || self.returning {
                    self.refreshNeeded = true
                    if !self.returning { self.wake(after:0.015) }
                    return
                }
                // Edits can arrive during asynchronous route construction.
                for (id,key) in self.currentOutput {
                    if let gain = self.session.setting(key).gain { engine.setGain(gain,forProcess:id) }
                }
                if let failure { self.log.error("Route failed: \(failure,privacy:.public)") }
                if failure != nil || ids != desired || unavailable {
                    let hasMute = desired.subtracting(ids).contains { gains[$0] == 0 }
                    self.issue = hasMute ? "部分静音未生效，请检查播放设备" :
                        (separate ? "独立输出未接管，保留应用原设备" :
                        (format?.singleStream == false ? "多流设备暂不支持，已直通" : "部分调音未生效，正在重试"))
                    self.retry.failed(now:self.now)
                    self.refreshNeeded = true
                    self.wake(after:self.retry.next-self.now+0.01)
                } else {
                    self.retry = RouteRetry()
                    self.issue = ""
                }
                self.updateDiagnostics()
                self.report()
                self.wake(after:0.15)
            }
        }
    }

    func choose(_ mode: MixSession.Control) { transition(detected:session.detected,choice:mode) }
    private func transition(detected: Bool, choice: MixSession.Control? = nil) {
        let old = session
        session.update(detected:detected, choice:choice)
        revision += 1
        retry = RouteRetry()
        if session.active {
            fade?.cancel()
            returning = false
            reconcile()
        } else if old.active {
            restore(from:old)
        }
        report()
    }
    // Only adjust the tapped audio, never the system volume. Hold the old
    // pipelines through the fade and release only the ones that were direct.
    private func restore(from old: MixSession) {
        let ids = engine.activeIDs
        let ramps: [(AudioObjectID,Float,Float)] = currentOutput.compactMap { id,key in
            guard ids.contains(id) else { return nil }
            let a = old.setting(key).gain ?? 1, b = session.setting(key).gain ?? 1
            return a == b ? nil : (id,a,b)
        }
        guard !ramps.isEmpty else { reconcile(); return }
        returning = true
        fade?.cancel()
        fade = Task { @MainActor [weak self] in
            let start = ProcessInfo.processInfo.systemUptime
            while !Task.isCancelled {
                guard let self else { return }
                let t = ProcessInfo.processInfo.systemUptime - start
                for (id,a,b) in ramps {
                    self.engine.setGain(MixSession.fade(from:a,to:b,elapsed:t),forProcess:id)
                }
                if t >= 1 { break }
                try? await Task.sleep(for:.milliseconds(20))
            }
            guard !Task.isCancelled, let self else { return }
            self.returning = false
            self.reconcile()
        }
    }

    func edit(_ app: MixerApp, _ change: (inout MixSetting)->Void) {
        guard !returning else { return }
        let old = session
        var s = session.setting(app.id)
        let wasEnabled = s.enabled
        change(&s)
        session.set(s,key:app.id)
        do { try session.saveActive(to:store) }
        catch { notice("音量未保存，请再试一次") }
        if wasEnabled != s.enabled {
            revision += 1
            retry = RouteRetry()
            if s.enabled { reconcile() } else { restore(from:old) }
        } else if let gain = s.gain {
            for (id,key) in currentOutput where key == app.id { engine.setGain(gain,forProcess:id) }
        }
    }
    func pin(_ key: String) {
        if favorites.contains(key) { favorites.remove(key) } else { favorites.insert(key) }
        save(favorites,"Pins")
        poll()
    }
    func setRule(_ rule: CallRule, remove: Bool = false) {
        if remove { rules.removeAll { $0.id == rule.id } }
        else if let index = rules.firstIndex(where: {$0.id == rule.id}) { rules[index] = rule }
        else { rules.append(rule) }
        save(rules,"Rules")
        poll()
    }
    func resetRules() { rules = CallRule.presets; save(rules,"Rules"); poll() }
    func pickApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath:"/Applications")
        panel.prompt = "加入白名单"
        guard panel.runModal() == .OK, let url = panel.url, let id = Bundle(url:url)?.bundleIdentifier else { return }
        setRule(CallRule(url.deletingPathExtension().lastPathComponent,id))
    }
    func setSystemVolume(_ v: Double) {
        guard volumeWritable, SystemVolume.setVolume(Float(v),expected:outputDeviceID) else {
            notice("当前设备不能调整音量"); return
        }
        if let actual = SystemVolume.volume() { systemVolume = Double(actual) }
        wake(after:0.08)
    }
    func setWiredPriority(_ enabled: Bool) {
        wiredPriority = enabled
        store.set(enabled,forKey:"PreferBuiltInHeadphones")
        outputChoice.setPriority(enabled)
        setOutputDevice(nil)
    }

    func setOutputDevice(_ device: AudioOutputDevice?, pin: Bool = false) {
        verifyOutput?.cancel()
        outputChoice.choose(device,pin:pin)
        outputNotice = ""
        scanAfter = 0
        poll()
    }

    private func notice(_ text:String) {
        outputNotice = text
        noticeExpiry = Date().addingTimeInterval(6)
    }

    private func resolveOutput() -> (AudioDeviceID, String?) {
        var device = SystemVolume.defaultOutputDevice()
        var key = SystemVolume.uid(of:device)
        if !outputNotice.isEmpty && Date() > noticeExpiry { outputNotice = "" }
        let time = now
        if time >= scanAfter || key != currentUID || device != currentDevice || outputChoice.uid != nil && outputChoice.uid != key {
            let endpoints = SystemVolume.outputDevices()
            if endpoints != outputDevices { outputDevices = endpoints }
            scanAfter = time + 1.2
        }
        // During a headset profile change, never write to a device that
        // currently has no output stream. Wait for disconnect or reappearance.
        if let previous = temporaryEndpoint, previous.uid == outputChoice.temporaryUID,
           wiredDevice != nil, !outputDevices.contains(where:{ $0.uid == previous.uid }),
           SystemVolume.isStillConnected(previous) {
            return (device,key)
        }
        let decision = outputChoice.evaluate(actual:key,available:outputDevices,now:time)
        if let temp = outputChoice.temporaryUID {
            if let dev = outputDevices.first(where:{ $0.uid == temp }) { temporaryEndpoint = dev }
        } else { temporaryEndpoint = nil }
        if fixedOutput != outputChoice.fixed { fixedOutput = outputChoice.fixed }
        if let delay = outputChoice.releaseDelay(now:time) { wake(after:delay + 0.02) }
        if pinnedUID != outputChoice.uid { pinnedUID = outputChoice.uid }
        if temporaryUID != outputChoice.temporaryUID { temporaryUID = outputChoice.temporaryUID }
        switch decision {
        case .select(let id):
            guard let wanted = outputChoice.uid else { break }
            let status = SystemVolume.setDefaultOutputDevice(id,expectedUID:wanted)
            device = SystemVolume.defaultOutputDevice()
            key = SystemVolume.uid(of:device)
            log.notice("Output selection status=\(status,privacy:.public) verified=\(key == wanted,privacy:.public)")
            if status != noErr { notice("切换未成功，正在重试") }
            verifyOutput?.cancel()
            verifyOutput = Task { @MainActor [weak self] in
                try? await Task.sleep(for:.milliseconds(160))
                guard !Task.isCancelled, let self, self.started else { return }
                self.poll()
            }
        case .disconnected:
            pinnedUID = nil
            log.notice("Pinned output disconnected")
            notice("设备已断开，已切回跟随系统")
        case .conflict:
            log.notice("Output conflict, retaining choice")
            notice("设备切换冲突，保留选择并稍后重试")
        case .matched:
            if outputNotice.hasPrefix("切换未成功") || outputNotice.hasPrefix("设备切换冲突") { outputNotice = "" }
        case .follow, .wait: break
        }
        return (device,key)
    }
    func toggleSystemMute() {
        if !SystemVolume.setMuted(!SystemVolume.isMuted(),expected:outputDeviceID) { notice("设备不支持静音") }
        poll()
        wake(after:0.08)
    }
}
