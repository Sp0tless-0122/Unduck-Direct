import CoreAudio
import SwiftUI
import AppKit
import DuckAudioCore

/// Unduck Direct is menu-bar only: every piece of its UI lives in the custom
/// panel owned by `StatusBarController`, so it runs on a plain AppKit entry
/// point instead of the SwiftUI `App` lifecycle.
///
/// It used to declare `Settings { EmptyView() }` purely to satisfy SwiftUI's
/// rule that an `App` must have at least one scene. macOS opened that scene on
/// launch, so an empty "Unduck Direct Settings" window appeared every time and had
/// to be closed by hand. With no scene graph there is no window for the system
/// to open or restore.
@main
@MainActor
enum DuckAudioMain {
    /// `NSApplication` holds its delegate weakly, so it is retained here.
    private static var appDelegate: DuckAudioAppDelegate?

    static func main() {


        let application = NSApplication.shared
        let delegate = DuckAudioAppDelegate()
        appDelegate = delegate
        application.delegate = delegate
        application.run()
    }

}
// MARK: - Theme (Option B · "Levels")

enum Theme {
    static let glassTop = Color(red: 13/255, green: 53/255, blue: 53/255)
    static let glassBot = Color(red: 7/255,  green: 31/255, blue: 33/255)

    static let ink  = Color.white.opacity(0.96)
    static let ink2 = Color(red: 214/255, green: 235/255, blue: 232/255).opacity(0.60)
    static let ink3 = Color(red: 214/255, green: 235/255, blue: 232/255).opacity(0.40)
    static let hair = Color.white.opacity(0.10)

    static let gold   = Color(red: 255/255, green: 194/255, blue: 75/255)
    static let goldHi = Color(red: 255/255, green: 228/255, blue: 145/255)
    static let teal   = Color(red: 25/255,  green: 192/255, blue: 171/255)
    static let teal2  = Color(red: 52/255,  green: 224/255, blue: 200/255)
    static let green  = Color(red: 61/255,  green: 224/255, blue: 138/255)

    static let tealFill   = LinearGradient(colors: [teal, teal2], startPoint: .leading, endPoint: .trailing)
    static let boostFill   = LinearGradient(
        stops: [.init(color: teal, location: 0), .init(color: teal2, location: 0.55),
                .init(color: gold, location: 0.80), .init(color: goldHi, location: 1.0)],
        startPoint: .leading, endPoint: .trailing)
    static let goldButton = LinearGradient(colors: [gold, goldHi], startPoint: .topLeading, endPoint: .bottomTrailing)
}

// MARK: - Duck glyph (drawn from the same primitives as the SVG logo)

struct DuckGlyph: View {
    var bodyColor: Color
    var billColor: Color
    var eyeColor: Color?

    var body: some View {
        Canvas { ctx, size in
            let s = size.width / 24.0
            // body
            let body = CGRect(x: (10 - 7.7) * s, y: (14.6 - 5.3) * s, width: 7.7 * 2 * s, height: 5.3 * 2 * s)
            ctx.fill(Path(ellipseIn: body), with: .color(bodyColor))
            // head
            let head = CGRect(x: (14.3 - 4.7) * s, y: (9 - 4.7) * s, width: 4.7 * 2 * s, height: 4.7 * 2 * s)
            ctx.fill(Path(ellipseIn: head), with: .color(bodyColor))
            // bill (rotated -7° about 16.3,9.4)
            var bill = Path(roundedRect: CGRect(x: 16.3 * s, y: 7.7 * s, width: 6.6 * s, height: 3.1 * s),
                            cornerRadius: 1.55 * s)
            let ax = 16.3 * s, ay = 9.4 * s
            let tf = CGAffineTransform(translationX: ax, y: ay)
                .rotated(by: -7 * .pi / 180)
                .translatedBy(x: -ax, y: -ay)
            bill = bill.applying(tf)
            ctx.fill(bill, with: .color(billColor))
            // eye
            if let eyeColor {
                let eye = CGRect(x: (14.7 - 1.05) * s, y: (8.5 - 1.05) * s, width: 1.05 * 2 * s, height: 1.05 * 2 * s)
                ctx.fill(Path(ellipseIn: eye), with: .color(eyeColor))
            }
        }
        .aspectRatio(24.0 / 24.0, contentMode: .fit)
    }
}

// MARK: - Menu-bar glyph (template NSImage — same duck primitives)

enum MenuBarGlyph {
    static let image: NSImage = make()

    static func make(tint: NSColor? = nil) -> NSImage {
        let unit: CGFloat = 24
        let target: CGFloat = 18
        let img = NSImage(size: NSSize(width: target, height: target), flipped: true) { _ in
            let s = target / unit
            func r(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> NSRect {
                NSRect(x: x * s, y: y * s, width: w * s, height: h * s)
            }
            (tint ?? NSColor.black).setFill()
            // body
            NSBezierPath(ovalIn: r(10 - 7.7, 14.6 - 5.3, 15.4, 10.6)).fill()
            // head
            NSBezierPath(ovalIn: r(14.3 - 4.7, 9 - 4.7, 9.4, 9.4)).fill()
            // bill (7° tilt is imperceptible at this size → drawn flat)
            NSBezierPath(roundedRect: r(16.3, 7.7, 6.6, 3.1), xRadius: 1.55 * s, yRadius: 1.55 * s).fill()
            return true
        }
        img.isTemplate = tint == nil   // adapts to light/dark menu bars
        return img
    }
}

// MARK: - Custom slider (track + tick + boost coloring + knob)

struct GlassSlider: View {
    @Binding var value: Double
    var range: ClosedRange<Double>
    var showTick: Bool = false

    private var boosted: Bool { range.upperBound > 1.0 && value > 1.0 }

    private let knob: CGFloat = 15

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let span = range.upperBound - range.lowerBound
            let frac = max(0, min(1, (value - range.lowerBound) / span))
            let r = knob / 2
            let usable = max(1, w - knob)          // keep the knob fully inside the track
            let knobX = r + frac * usable          // knob centre

            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.12)).frame(height: 5)
                Capsule().fill(boosted ? Theme.boostFill : Theme.tealFill)
                    .frame(width: max(5, knobX), height: 5)
                Circle().fill(Color.white)
                    .frame(width: knob, height: knob)
                    .overlay(boosted ? Circle().strokeBorder(Theme.gold, lineWidth: 2) : nil)
                    .shadow(color: .black.opacity(0.5), radius: 2.5, y: 2)
                    .offset(x: knobX - r)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        let f = max(0, min(1, (g.location.x - r) / usable))
                        value = range.lowerBound + f * span
                    }
            )
        }
        .frame(height: 16)
    }
}

struct MasterRow: View {
    @ObservedObject var manager: EngineManager
    var deviceMenuOpen: Bool = false
    var onDeviceTap: () -> Void = {}

    var body: some View {
        VStack(spacing: 11) {
            HStack(spacing: 10) {
                Image(systemName: "speaker.wave.2.fill").font(.system(size: 15)).foregroundStyle(Theme.teal2)
                    .frame(width: 20)
                Button(action: onDeviceTap) {
                    HStack(spacing: 5) {
                        Text(manager.outputDeviceName).font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(Theme.ink).lineLimit(1)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.ink3)
                            .rotationEffect(.degrees(deviceMenuOpen ? 180 : 0))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Text(manager.pinnedUID == nil ? "输出" : (manager.outputDevices.first { $0.id == manager.outputDeviceID }?.uid == manager.pinnedUID ? "已固定" : "切换中")).font(.system(size: 9, weight: .heavy)).tracking(0.8)
                    .foregroundStyle(Theme.teal2)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Theme.teal.opacity(0.14)))
                Spacer(minLength: 4)
                Text(manager.volumeReadable ? "\(Int((manager.systemVolume * 100).rounded()))%" : "—")
                    .font(.system(size: 13, weight: .bold).monospacedDigit()).foregroundStyle(Theme.ink)
                Button { manager.toggleSystemMute() } label: {
                    Image(systemName: manager.systemMuted ? "speaker.slash.fill" : "speaker.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(manager.systemMuted ? Color(red: 1, green: 0.48, blue: 0.48) : Theme.ink2)
                        .frame(width: 28, height: 28)
                        .background(RoundedRectangle(cornerRadius: 9).fill(Color.white.opacity(0.06)))
                }
                .buttonStyle(.plain).disabled(!manager.muteWritable)
            }
            GlassSlider(value: Binding(get: { manager.systemVolume }, set: { manager.setSystemVolume($0) }),
                        range: 0...1)
                .allowsHitTesting(manager.volumeWritable).opacity(manager.volumeWritable ? 1 : 0.35)
        }
        .padding(.horizontal, 14).padding(.vertical, 13)
        .background(
            RoundedRectangle(cornerRadius: 15)
                .fill(LinearGradient(colors: [Theme.teal.opacity(0.10), Theme.teal.opacity(0.03)],
                                     startPoint: .top, endPoint: .bottom))
        )
        .overlay(RoundedRectangle(cornerRadius: 15).strokeBorder(Theme.teal.opacity(0.28)))
    }
}


/// The checkmark always tracks the actual HAL default. The pin is the user's choice.
struct OutputPicker: View {
    let devices: [AudioOutputDevice]
    let current: AudioDeviceID
    let pinned: String?
    let choose: (AudioOutputDevice?) -> Void
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("播放设备").font(.system(size:12,weight:.semibold)).foregroundStyle(Theme.ink2)
                Spacer()
                Button { choose(nil) } label: {
                    HStack(spacing:4) {
                        Image(systemName: pinned == nil ? "checkmark.circle.fill" : "arrow.triangle.2.circlepath")
                        Text("跟随系统")
                    }
                    .font(.system(size:11,weight:.semibold))
                    .foregroundStyle(pinned == nil ? Theme.teal2 : Theme.ink)
                    .padding(.horizontal,8).frame(height:23)
                    .background(.white.opacity(0.065),in:Capsule())
                }.buttonStyle(.plain).help("取消固定，允许 macOS 自动切换输出")
            }
            .padding(.horizontal,8).frame(height:32)
            Rectangle().fill(Theme.hair).frame(height:1).padding(.horizontal,8).padding(.vertical,4)
            if devices.isEmpty {
                Text("正在查找播放设备…").foregroundStyle(Theme.ink2).frame(height:36)
            } else {
                ScrollView {
                    VStack(spacing:2) {
                        ForEach(devices,id:\.uid) { dev in
                            row(dev)
                        }
                    }
                }
                .frame(height:min(CGFloat(devices.count)*38-2,112))
            }
        }
        .padding(7)
        .frame(maxWidth:.infinity)
        .background(RoundedRectangle(cornerRadius:15,style:.continuous)
            .fill(LinearGradient(colors:[Theme.teal.opacity(0.09),Theme.teal.opacity(0.025)],startPoint:.top,endPoint:.bottom)))
        .overlay(RoundedRectangle(cornerRadius:15,style:.continuous).strokeBorder(Theme.teal.opacity(0.32),lineWidth:1))
    }

    private func row(_ device: AudioOutputDevice) -> some View {
        let selected = current == device.id
        let fixed = pinned == device.uid
        return Button { choose(device) } label: {
            HStack(spacing:9) {
                Image(systemName:device.icon).frame(width:20)
                    .foregroundStyle(selected ? Theme.teal2 : Theme.ink2)
                Text(device.name).font(.system(size:13,weight:selected ? .semibold : .medium))
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength:4)
                if fixed {
                    Image(systemName:"pin.fill").font(.system(size:11)).foregroundStyle(Theme.teal2)
                }
                if selected {
                    Image(systemName:"checkmark").font(.system(size:13,weight:.bold)).foregroundStyle(Theme.teal2)
                }
            }.padding(.horizontal,10).frame(height:36)
                .background(selected ? Theme.teal.opacity(0.14) : Color.clear,in:RoundedRectangle(cornerRadius:9))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(device.name + (selected ? "，当前输出" : "") + (fixed ? "，已固定" : ""))
        .help("优先使用" + device.name + "，断开连接后跟随系统")
    }
}

struct ContentView: View {
    @ObservedObject var manager: EngineManager
    var onLayoutChange: () -> Void
    @State private var settings = false
    @State private var devices = false
    @State private var confirmReset = false
    private var active: Bool { manager.session.active }
    private var mode: MixSession.Control { manager.session.control }
    private var accent: Color { mode != .automatic ? Theme.gold : active ? Theme.green : Theme.teal2 }
    private var detail: String {
        if !manager.authorized { return "未授权 · 点此允许系统音频录制" }
        if !manager.issue.isEmpty { return manager.issue }
        if !manager.outputNotice.isEmpty { return manager.outputNotice }
        if let key = manager.pinnedUID, !manager.outputDevices.contains(where: { $0.uid == key && $0.id == manager.outputDeviceID }) {
            return "正在等待固定设备，稍后自动重试"
        }
        if manager.returning { return "正在恢复日常音量…" }
        if mode == .off { return "本次已关闭 · 挂断后恢复自动识别" }
        if mode == .on && !manager.session.detected { return "手动接管中 · 未检测到通话，请手动关闭" }
        if active { return "通话中 · " + manager.callers.joined(separator:"、") }
        return manager.tapped.isEmpty ? "全部直通 · 等待通话" : "日常调音 · 仅接管已开启的应用"
    }

    var body: some View {
        VStack(spacing:14) {
            HStack(spacing:10) {
                DuckGlyph(bodyColor: Theme.gold, billColor: .orange, eyeColor: Theme.glassBot)
                    .frame(width:32,height:32)
                VStack(alignment:.leading,spacing:2) {
                    Text(settings ? "设置" : "Unduck Direct").font(.system(size:17,weight:.bold))
                    Text(settings ? "通话识别与启动" : active ? "通话调音" : "日常调音")
                        .font(.system(size:11,weight:.medium)).foregroundStyle(accent)
                }
                Spacer()
                Button { settings.toggle(); devices = false; confirmReset = false } label: {
                    Image(systemName:settings ? "checkmark" : "gearshape.fill")
                        .frame(width:30,height:30).background(.white.opacity(0.09),in:RoundedRectangle(cornerRadius:10))
                }.help(settings ? "完成" : "设置")
            }
            if settings { preferences } else { mixer }
            Divider()
            HStack {
                Text("基于 Unduck Pro 2.3 · MrRockySL").font(.system(size:10))
                Spacer()
                Button { NSApp.terminate(nil) } label: { Label("退出",systemImage:"power") }
            }.font(.system(size:12)).foregroundStyle(Theme.ink2)
        }
        .padding(18).frame(width:396)
        .foregroundStyle(Theme.ink).buttonStyle(.plain)
        .background(LinearGradient(colors:[Theme.glassTop,Theme.glassBot],startPoint:.topLeading,endPoint:.bottomTrailing))
        .environment(\.colorScheme,.dark)
        .onChange(of:settings) { _,_ in onLayoutChange() }
        .onChange(of:devices) { _,_ in onLayoutChange() }
        .onChange(of:manager.outputDevices.count) { _,_ in onLayoutChange() }
        .onChange(of:manager.apps.count) { _,_ in onLayoutChange() }
        .onChange(of:manager.rules.count) { _,_ in onLayoutChange() }
    }

    private var mixer: some View {
        VStack(spacing:12) {
            HStack(spacing:3) {
                ForEach(MixSession.Control.allCases,id:\.self) { c in
                    Button { manager.choose(c) } label: {
                        Text(c.rawValue).font(.system(size:13,weight:.semibold))
                            .frame(maxWidth:.infinity).frame(height:30)
                            .foregroundStyle(mode == c ? Theme.glassBot : Theme.ink2)
                            .background(mode == c ? accent : Color.clear,in:RoundedRectangle(cornerRadius:8))
                            .contentShape(Rectangle())
                    }
                }
            }.padding(3).background(.black.opacity(0.23),in:RoundedRectangle(cornerRadius:11))
            Button { if !manager.authorized { AudioConsent.request() } } label: {
                HStack(spacing:7) {
                    Circle().fill(manager.authorized && manager.issue.isEmpty ? accent : .orange).frame(width:7,height:7)
                    Text(detail).lineLimit(1).font(.system(size:12))
                    Spacer()
                    if !manager.authorized { Image(systemName:"arrow.up.right") }
                }.contentShape(Rectangle())
            }.help(detail)
            MasterRow(manager:manager,deviceMenuOpen:devices,onDeviceTap:{ devices.toggle() })
            if devices {
                OutputPicker(devices:manager.outputDevices,current:manager.outputDeviceID,
                             pinned:manager.pinnedUID) { choice in
                    manager.setOutputDevice(choice)
                    devices = false
                }
            }
            HStack {
                Text(active ? "通话音量 · 自动保存" : "日常音量 · 自动保存").font(.system(size:12,weight:.bold))
                Spacer()
                Menu {
                    ForEach(manager.available) { item in
                        Button(item.name) { manager.pin(item.id) }
                    }
                } label: { Label("固定应用",systemImage:"plus") }
                    .menuStyle(.borderlessButton).fixedSize().foregroundStyle(Theme.teal2)
            }
            if manager.apps.isEmpty {
                VStack(spacing:8) {
                    Image(systemName:"waveform").font(.title).foregroundStyle(Theme.teal2)
                    Text("播放音乐或固定一个已打开的应用").font(.system(size:13))
                    Text("新应用默认直通，开启接管后即可单独调音。").font(.system(size:11)).foregroundStyle(Theme.ink2)
                }.frame(maxWidth:.infinity).frame(height:108).background(.white.opacity(0.04),in:RoundedRectangle(cornerRadius:12))
            } else {
                ScrollView {
                    VStack(spacing:6) {
                        ForEach(manager.apps) { app in
                            ChannelRow(manager:manager,app:app)
                        }
                    }
                }.frame(height:min(devices ? 146 : 302,CGFloat(manager.apps.count)*76-6))
            }
        }
    }

    private var preferences: some View {
        VStack(alignment:.leading,spacing:12) {
            Toggle("登录时启动",isOn:Binding(get:{manager.launchAtLogin},set:{manager.setLaunchAtLogin($0)}))
                .toggleStyle(.switch).tint(Theme.teal)
            VStack(alignment:.leading,spacing:5) {
                HStack {
                    Label("音频诊断",systemImage:"waveform").font(.system(size:12,weight:.semibold))
                    Spacer()
                    Text(manager.formatDescription).foregroundStyle(Theme.teal2).monospacedDigit()
                }
                Text(manager.processingDescription).font(.system(size:11)).foregroundStyle(Theme.ink2)
                    .lineLimit(1).minimumScaleFactor(0.85)
                Text("解除闪避 · \(manager.duckStatus)").font(.system(size:11)).foregroundStyle(Theme.ink2)
                if !manager.apps.isEmpty {
                    ScrollView {
                        VStack(spacing:4) {
                            ForEach(manager.apps) { item in
                                HStack {
                                    Text(item.name).lineLimit(1).frame(maxWidth:95,alignment:.leading)
                                    Spacer(minLength:2)
                                    Text(manager.pathDescription(item)).lineLimit(1).minimumScaleFactor(0.75)
                                        .foregroundStyle(Theme.teal2)
                                }.frame(height:16)
                            }
                        }
                    }.frame(height:min(56,CGFloat(manager.apps.count)*20-4))
                }
            }
            .font(.system(size:12)).padding(10)
            .background(Theme.teal.opacity(0.08),in:RoundedRectangle(cornerRadius:12))
            .overlay(RoundedRectangle(cornerRadius:12).strokeBorder(Theme.teal.opacity(0.26)))
            HStack {
                Text("通话白名单").font(.headline)
                Spacer()
                Button { manager.pickApp() } label: { Label("添加应用",systemImage:"plus") }.foregroundStyle(Theme.teal2)
            }
            Text("勾选的应用使用麦克风时会自动接管全部音频。网页录音和语音消息也可能触发。")
                .font(.system(size:12)).foregroundStyle(Theme.ink2).fixedSize(horizontal:false,vertical:true)
            ScrollView {
                VStack(spacing:4) {
                    ForEach(manager.rules) { rule in
                        HStack {
                            Toggle(rule.name,isOn:Binding(get:{rule.enabled},set:{ val in
                                var r = rule; r.enabled = val; manager.setRule(r)
                            })).toggleStyle(.checkbox).tint(Theme.teal)
                            Spacer()
                            Button { manager.setRule(rule,remove:true) } label: {
                                Image(systemName:"minus.circle").foregroundStyle(Theme.ink2)
                            }.help("移除" + rule.name)
                        }.padding(.horizontal,10).frame(height:32).background(.white.opacity(0.045),in:RoundedRectangle(cornerRadius:8))
                    }
                }
            }.frame(height:158)
            Button(confirmReset ? "再次点击以恢复 14 项默认白名单" : "恢复默认白名单") {
                if confirmReset { manager.resetRules() }
                confirmReset.toggle()
            }.foregroundStyle(Theme.gold).font(.system(size:12))
        }
    }
}

struct ChannelRow: View {
    @ObservedObject var manager: EngineManager
    let app: MixerApp
    private var setting: MixSetting { manager.session.setting(app.id) }
    private var call: Bool { manager.session.active }
    private var missing: Bool { setting.enabled && !app.ids.isEmpty && !manager.connected(app) }
    private var canAdjust: Bool { manager.authorized && !manager.returning && setting.enabled && !missing }
    private var state: String {
        if manager.returning && app.ids.contains(where:manager.tapped.contains) { return "恢复中" }
        if !setting.enabled { return app.ids.contains(where:manager.tapped.contains) ? "释放中" : "直通" }
        if app.ids.isEmpty { return "待播放" }
        if missing { return setting.gain == 0 ? "静音未生效" : "未接管" }
        if setting.gain == 0 { return "已静音" }
        if app.ids.allSatisfy({ manager.diagnostics[$0]?.copying == true }) { return "原样复制" }
        return call ? "通话" : "接管"
    }
    var body: some View {
        HStack(spacing:9) {
            Button { manager.pin(app.id) } label: {
                Image(systemName:manager.favorites.contains(app.id) ? "star.fill":"star")
                    .foregroundStyle(manager.favorites.contains(app.id) ? Theme.gold : Theme.ink3)
            }.help("固定或取消固定")
            if let icon = app.icon {
                Image(nsImage:icon).resizable().frame(width:30,height:30)
            } else { Image(systemName:"app").frame(width:30) }
            VStack(spacing:6) {
                HStack(spacing:6) {
                    Text(app.name).lineLimit(1).font(.system(size:13,weight:.semibold)).help(app.name)
                    Spacer(minLength:2)
                    Text(state).font(.system(size:11)).foregroundStyle(missing ? Theme.gold : setting.enabled ? Theme.teal2 : Theme.ink2)
                    Toggle("接管",isOn:Binding(get:{setting.enabled},set:{ v in manager.edit(app){$0.enabled = v} }))
                        .labelsHidden().toggleStyle(.switch).controlSize(.small).tint(Theme.teal)
                        .disabled(call || manager.returning || !manager.authorized)
                        .help(call ? "通话期间统一接管" : "关闭后恢复应用原音量")
                }
                HStack(spacing:8) {
                    Button { manager.edit(app){$0.muted.toggle()} } label: {
                        Image(systemName:missing ? "exclamationmark.triangle" : setting.muted && setting.enabled ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.system(size:12)).frame(width:19,height:18)
                            .foregroundStyle(setting.muted && setting.enabled ? Theme.gold : Theme.ink2)
                    }.disabled(!canAdjust).help("静音或取消静音")
                    GlassSlider(value:Binding(get:{setting.volume},set:{ v in
                        if canAdjust { manager.edit(app){$0.volume = PerAppVolumeCurve.snapped(v)} }
                    }),range:0...1)
                    .allowsHitTesting(canAdjust).opacity(canAdjust && !setting.muted ? 1 : 0.24)
                    Text(setting.enabled ? "\(Int((setting.volume * 100).rounded()))%" : "原声")
                        .monospacedDigit().font(.system(size:11)).frame(width:36,alignment:.trailing)
                }
            }
        }.padding(.horizontal,10).frame(height:70)
            .background(.white.opacity(0.05),in:RoundedRectangle(cornerRadius:12))
    }
}
