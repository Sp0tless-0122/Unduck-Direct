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
    private let engine = PerAppTapEngine(verifyCopies:true)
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
    private var outputChoice = OutputChoice()
    private var routeListener: AudioObjectPropertyListenerBlock?
    private var verifyOutput: Task<Void,Never>?
    private var noticeExpiry = Date.distantPast
    @Published var pinnedUID: String?
    @Published var outputNotice = ""
    private var outputAddress = AudioObjectPropertyAddress(mSelector:kAudioHardwarePropertyDefaultOutputDevice,
        mScope:kAudioObjectPropertyScopeGlobal,mElement:kAudioObjectPropertyElementMain)
    private let hardware = AudioObjectID(kAudioObjectSystemObject)
    private var lastDetection = Date.distantPast
    private var lastCheck = Date.distantPast
    private var lastDrag = Date.distantPast
    private let store = UserDefaults.standard
    private let log = Logger(subsystem:"local.unduck.direct",category:"audio")
    private var previousReport = ""
    private var refreshNeeded = true

    init() {
        func load<T: Decodable>(_ key: String, _ fallback: T) -> T {
            guard let data = UserDefaults.standard.data(forKey:key) else { return fallback }
            return (try? JSONDecoder().decode(T.self,from:data)) ?? fallback
        }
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
                self.poll()
            }
        }
        if AudioObjectAddPropertyListenerBlock(hardware,&outputAddress,.main,listener) == noErr {
            routeListener = listener
        }
        // The updater may explicitly retain a wired headset already in use.
        if CommandLine.arguments.contains("--keep-wired"),
           let wired = SystemVolume.outputDevices().first(where: { $0.id == SystemVolume.defaultOutputDevice() && $0.icon == "headphones" }) {
            outputChoice.choose(wired.uid)
            pinnedUID = wired.uid
            log.notice("Wired output selected at launch")
        }
        poll()
        if AudioConsent.status() == 2 { AudioConsent.request() }
        let t = Timer(timeInterval:0.6,repeats:true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        t.tolerance = 0.06
        RunLoop.main.add(t, forMode: .common)
        clock = t
    }
    func stopEngine() {
        started = false
        store.synchronize()
        verifyOutput?.cancel()
        if let listener = routeListener {
            AudioObjectRemovePropertyListenerBlock(hardware,&outputAddress,.main,listener)
            routeListener = nil
        }
        fade?.cancel()
        clock?.invalidate()
        try? engine.stop()
    }
    func menuDidOpen() {
        visible = true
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
                if !ok { fade?.cancel(); returning = false; try? engine.stop(); try? engine.start() }
            }
        }
        guard let processes = try? AudioProcessProbe.allProcesses() else {
            issue = "读取音频状态失败，正在重试"
            refreshNeeded = true
            return
        }
        var triggering = Set<String>()
        var outputs: [AudioObjectID:String] = [:]
        var info: [String:Identity] = [:]
        let me = (try? AudioProcessProbe.currentProcessObjectID()) ?? 0
        for p in processes where p.pid != getpid() && p.objectID != me && (p.isRunningInput || p.isRunningOutput) {
            let app = identity(p.pid ?? -1, p.bundleID, p.processName)
            if p.isRunningInput {
                for rule in rules where rule.enabled {
                    if rule.matches(bundle:app.key,process:app.name) || rule.matches(bundle:p.bundleID ?? "",process:p.processName ?? "") {
                        triggering.insert(rule.name)
                    }
                }
            }
            if p.isRunningOutput {
                outputs[p.objectID] = app.key
                info[app.key] = app
            }
        }
        if !triggering.isEmpty { lastDetection = Date() }
        let detected = !triggering.isEmpty || Date().timeIntervalSince(lastDetection) < 1.25
        if !detected || !triggering.isEmpty {
            let names = triggering.sorted()
            if callers != names { callers = names }
        }
        let (device, uid) = resolveOutput()
        let format = DeviceStream.read(device)
        if format != liveStream || engine.faulted {
            liveStream = format
            reportedStats.removeAll()
            refreshNeeded = true
        }
        if outputs != currentOutput || currentDevice != device || currentUID != uid {
            // Restore the same saved level on a restarted stream or endpoint,
            // even on a quick disconnect/reconnect within the release ramp.
            if returning && (currentDevice != device || currentUID != uid) {
                fade?.cancel()
                returning = false
            }
            if currentDevice != device || currentUID != uid { lastDrag = .distantPast }
            currentUID = uid
            currentDevice = device
            currentOutput = outputs
            refreshNeeded = true
        }
        if detected != session.detected { transition(detected:detected) }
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
        let hz = liveStream.map { "\(Int($0.rate)) Hz · \($0.channels) 声道" } ?? "等待设备"
        formatDescription = hz
        guard !values.isEmpty else {
            processingDescription = engine.bypassed ? "格式不兼容，已恢复直通" : "当前直通，无接管通道"
            return
        }
        let routes = values.values
        let native = routes.filter(\.native).count
        let faults = routes.reduce(0) { $0 + $1.faults + $1.copyErrors }
        let type = native == routes.count ? "设备流" : (native == 0 ? "兼容模式" : "混合模式")
        let sync = routes.contains { $0.drift } ? "漂移补偿开" : "漂移补偿关"
        processingDescription = "\(type) · Float32 · \(sync) · 缓冲异常 \(faults)"
    }

    private func report() {
        let message = "pinned=\(pinnedUID != nil) daily=\(session.daily.count) calls=\(session.calls.count) outputs=\(currentOutput.count) permission=\(authorized) login=\(launchAtLogin) call=\(session.active) override=\(session.control.rawValue) taps=\(engine.activeIDs.count) fade=\(returning) error=\(!issue.isEmpty)"
        guard message != previousReport else { return }
        previousReport = message
        log.notice("\(message,privacy:.public)")
        modeChanged?(session.control, session.active, authorized && issue.isEmpty)
    }
    private func updatePanel(_ info: [String:Identity]) {
        outputDeviceID = currentDevice
        outputDeviceName = SystemVolume.deviceName()
        if outputChoice.uid == nil { outputDevices = SystemVolume.outputDevices() }
        systemMuted = SystemVolume.isMuted()
        if Date().timeIntervalSince(lastDrag) > 0.9, let v = SystemVolume.volume() { systemVolume = Double(v) }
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
        refreshNeeded = false
        guard authorized else { tapped = []; return }
        do {
            try engine.rebuild(inCall:session.active) { listing in
                var result: [AudioObjectID:Float] = [:]
                for item in listing {
                    let id = item.processObjectID
                    let key = currentOutput[id] ?? identity(item.pid,item.bundleID,nil).key
                    result[id] = session.setting(key).gain
                }
                return result
            }
            issue = engine.bypassed ? "部分应用格式异常，已恢复直通" : ""
        } catch {
            log.error("Route failed: \(String(describing:error),privacy:.public)")
            issue = "部分音频通道未就绪，正在重试"
            refreshNeeded = true
        }
        tapped = engine.activeIDs
        reportedStats.formIntersection(tapped)
        report()
    }

    func choose(_ mode: MixSession.Control) { transition(detected:session.detected,choice:mode) }
    private func transition(detected: Bool, choice: MixSession.Control? = nil) {
        let old = session
        session.update(detected:detected, choice:choice)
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
        lastDrag = Date()
        SystemVolume.setVolume(Float(v))
        systemVolume = v
    }
    func setOutputDevice(_ device: AudioOutputDevice?) {
        verifyOutput?.cancel()
        outputChoice.choose(device?.uid)
        pinnedUID = device?.uid
        outputNotice = ""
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
        guard let wanted = outputChoice.uid else { return (device,key) }
        // In steady state (including a closed panel) only compare stable identifiers.
        if !visible && key == wanted {
            _ = outputChoice.evaluate(actual:key,available:[],now:ProcessInfo.processInfo.systemUptime)
            return (device,key)
        }
        let endpoints = SystemVolume.outputDevices()
        if visible && endpoints != outputDevices { outputDevices = endpoints }
        switch outputChoice.evaluate(actual:key,available:endpoints,now:ProcessInfo.processInfo.systemUptime) {
        case .select(let id):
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
            pinnedUID = nil
            log.notice("Output conflict, follow system")
            notice("无法固定输出，已跟随系统，请重新选择")
        case .matched:
            if !outputNotice.isEmpty { outputNotice = "" }
        case .follow, .wait: break
        }
        return (device,key)
    }
    func toggleSystemMute() { SystemVolume.setMuted(!systemMuted); poll() }
}
