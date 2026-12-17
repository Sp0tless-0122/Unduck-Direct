import AppKit
import DuckAudioCore
import SwiftUI

// Let AppKit refract the desktop once. The inner groups use a light fill
// instead of stacking multiple glass surfaces over the same content.
private struct Surface: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var opaque
    var radius: CGFloat
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius:radius,style:.continuous)
        let fill = opaque || contrast == .increased ? Color(nsColor:.controlBackgroundColor)
            : Color.white.opacity(scheme == .dark ? 0.09 : 0.40)
        content.background(fill,in:shape)
            .overlay(shape.strokeBorder(LinearGradient(colors:[.white.opacity(0.42),.white.opacity(0.06)],
                startPoint:.top,endPoint:.bottom),lineWidth:0.8).allowsHitTesting(false))
    }
}
private extension View {
    func surface(_ radius:CGFloat = 21) -> some View { modifier(Surface(radius:radius)) }
}

struct ContentView: View {
    @ObservedObject var manager:EngineManager
    var heightLimit:CGFloat
    var onLayoutChange:()->Void
    private enum Page { case mixer, devices, settings }
    @State private var page = Page.mixer
    @State private var confirmReset = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var opaque

    private var active:Bool { manager.session.active }
    private var title:String {
        switch page {
        case .mixer: "Unduck Direct"
        case .devices: "播放设备"
        case .settings: "设置"
        }
    }
    private var background:Color {
        if opaque || contrast == .increased { return Color(nsColor:.windowBackgroundColor) }
        return scheme == .dark ? Color(red:0.065,green:0.09,blue:0.15).opacity(0.30) : Color(red:0.94,green:0.97,blue:1).opacity(0.32)
    }
    private var warning:String {
        if !manager.authorized { return "点此允许系统音频录制，启用应用调音" }
        if !manager.issue.isEmpty { return manager.issue }
        return manager.outputNotice
    }
    private var callStatus:String {
        if manager.returning { return "恢复日常音量中" }
        if manager.session.control == .off { return "本次已关闭" }
        if manager.session.control == .on { return "手动开启" }
        if !active { return "等待通话" }
        let names = manager.callers.joined(separator:"、")
        return names.isEmpty ? "通话中" : names + "通话中"
    }
    private var space:CGFloat { max(140,heightLimit - (warning.isEmpty ? 72 : 109)) }

    private func navigate(_ next:Page) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration:0.20)) { page = next }
    }

    private func slide(_ dx:CGFloat) -> AnyTransition {
        reduceMotion ? .identity : .offset(x:dx).combined(with:.opacity)
    }

    var body:some View {
        VStack(spacing:0) {
            HStack(spacing:9) {
                if page != .mixer {
                    iconButton("chevron.left","返回") { navigate(.mixer); confirmReset = false }
                }
                Text(title).font(.system(size:17,weight:.semibold)).contentTransition(.opacity)
                Spacer()
                if page == .mixer { iconButton("gearshape","设置") { navigate(.settings) } }
            }
            .padding(.horizontal,5).frame(height:30).padding(.bottom,11)
            if !warning.isEmpty {
                Button {
                    if !manager.authorized { AudioConsent.request() }
                } label: {
                    Label(warning,systemImage:manager.authorized ? "exclamationmark.triangle.fill" : "lock.open")
                        .lineLimit(1).font(.system(size:12,weight:.medium)).frame(maxWidth:.infinity,alignment:.leading)
                        .padding(.horizontal,10).frame(height:29).background(.orange.opacity(0.22),in:Capsule())
                }.buttonStyle(.plain).help(warning).padding(.bottom,8)
            }
            ZStack(alignment:.top) {
                switch page {
                case .mixer: mixer.transition(slide(-22))
                case .devices: devicePage.transition(slide(29))
                case .settings: VStack(spacing:0) { settings }.transition(slide(29))
                }
            }.clipped()
        }
        .padding(14).frame(width:376)
        .background(background,in:RoundedRectangle(cornerRadius:PanelSurface.radius,style:.continuous))
        .foregroundStyle(scheme == .dark ? Color.white : Color.black.opacity(0.90))
        .tint(.blue)
        .onGeometryChange(for:CGSize.self) { $0.size } action: { _ in onLayoutChange() }
    }

    private func iconButton(_ icon:String,_ text:String,_ action:@escaping ()->Void) -> some View {
        Button(action:action) {
            Image(systemName:icon).font(.system(size:16,weight:.medium)).frame(width:30,height:30)
                .surface(15).contentShape(Circle())
        }.buttonStyle(.plain).help(text).accessibilityLabel(text)
    }
    private var routeState:String {
        if let key = manager.pinnedUID, key != manager.currentEndpoint?.uid { return "正在切换输出…" }
        if manager.temporaryUID != nil {
            return manager.currentEndpoint?.port == .bluetooth ? "临时使用蓝牙" : "临时使用其他输出"
        }
        if manager.wiredPriority && manager.wiredDevice != nil { return "有线优先" }
        return manager.fixedOutput ? "已固定" : "跟随系统"
    }
    private var master:some View {
        VStack(spacing:12) {
            HStack(spacing:10) {
                Button { navigate(.devices) } label: {
                    HStack(spacing:10) {
                        Image(systemName:manager.currentEndpoint?.icon ?? "speaker.wave.2.fill")
                            .font(.system(size:20,weight:.medium)).foregroundStyle(.white)
                            .frame(width:38,height:38).background(.blue.gradient,in:Circle())
                        VStack(alignment:.leading,spacing:2) {
                            HStack(spacing:5) {
                                Text(manager.outputDeviceName).font(.system(size:14,weight:.semibold))
                                    .lineLimit(1).truncationMode(.middle)
                                Image(systemName:"chevron.right").font(.system(size:10,weight:.bold)).foregroundStyle(.secondary)
                            }
                            Text([routeState,manager.rateLabel].filter{ !$0.isEmpty }.joined(separator:" · "))
                                .font(.system(size:12)).foregroundStyle(.primary.opacity(0.78)).lineLimit(1)
                        }
                        Spacer(minLength:0)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).help("选择播放设备或设置有线耳机优先")
                Text(manager.systemMuted ? "静音" : manager.volumeReadable ? percent(manager.systemVolume) : "—")
                    .font(.system(size:19,weight:.semibold).monospacedDigit()).fixedSize()
            }
            MasterVolume(manager:manager)
        }.padding(.vertical,13).padding(.horizontal,14).surface()
    }

    private var mixer:some View {
        VStack(spacing:0) {
            master
            HStack(spacing:5) {
                Text("通话模式").font(.system(size:14,weight:.semibold)).fixedSize()
                Spacer(minLength:5)
                if active { Image(systemName:"phone.fill").foregroundStyle(.green) }
                Text(callStatus).lineLimit(1).help(callStatus)
            }
            .font(.system(size:12,weight:.medium)).padding(.horizontal,7).padding(.top,15).padding(.bottom,9)
            HStack(spacing:2) {
                ForEach(MixSession.Control.allCases,id:\.self) { mode in
                    let selected = manager.session.control == mode
                    Button { manager.choose(mode) } label: {
                        Text(mode.rawValue).font(.system(size:12.5,weight:selected ? .semibold : .medium))
                            .frame(maxWidth:.infinity).frame(height:27)
                            .background {
                                if selected {
                                    Capsule().fill(scheme == .dark ? Color.white.opacity(0.25) : Color.white.opacity(0.9))
                                        .overlay(Capsule().strokeBorder(.white.opacity(0.46),lineWidth:0.8))
                                        .shadow(color:.black.opacity(0.13),radius:2,y:1)
                                }
                            }
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(3).background(.black.opacity(scheme == .dark ? 0.22 : 0.1),in:Capsule())
            .animation(reduceMotion ? nil : .easeOut(duration:0.14),value:manager.session.control)
            .help("手动选择在本次通话结束后复原。未识别到通话时，手动开启会保持至手动关闭。")
            HStack(spacing:6) {
                Text("应用音量").font(.system(size:14,weight:.semibold))
                Spacer()
                Text(active ? "通话时全部接管" : "日常音量").font(.system(size:11.5)).foregroundStyle(.primary.opacity(0.76))
                Menu {
                    if manager.available.isEmpty { Text("没有可固定的应用") }
                    ForEach(manager.available) { item in Button(item.name) { manager.pin(item.id) } }
                } label: { Image(systemName:"plus.circle").font(.system(size:14)) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("固定已打开的应用").accessibilityLabel("固定应用")
            }.padding(.horizontal,6).padding(.top,16).padding(.bottom,8)
            if manager.apps.isEmpty {
                VStack(spacing:6) {
                    Image(systemName:"waveform").font(.title2).foregroundStyle(.secondary)
                    Text("播放音频或点 ＋ 固定应用").font(.system(size:13,weight:.medium))
                    Text("日常默认直通，开启接管后可单独调音").font(.system(size:11)).foregroundStyle(.secondary)
                }.frame(maxWidth:.infinity).frame(height:102).surface()
            } else {
                ScrollView {
                    VStack(spacing:0) {
                        ForEach(manager.apps) { item in
                            ChannelRow(manager:manager,app:item)
                                .overlay(alignment:.bottom) { if item.id != manager.apps.last?.id { Divider() } }
                        }
                    }.padding(.horizontal,13)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height:min(CGFloat(manager.apps.count)*73,365,max(73,space-230)))
                .clipShape(RoundedRectangle(cornerRadius:21,style:.continuous)).surface()
            }
        }
    }

    private var devicePage:some View {
        let resume = manager.temporaryUID != nil
        let automatic = manager.wiredPriority && manager.wiredDevice != nil
        return VStack(spacing:12) {
            HStack {
                VStack(alignment:.leading,spacing:3) {
                    Text("有线耳机优先").fontWeight(.medium)
                    Text("自动选择 Mac 的 3.5 mm 耳机").font(.system(size:11.5)).foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("有线耳机优先",isOn:Binding(get:{manager.wiredPriority},set:{manager.setWiredPriority($0)}))
                    .labelsHidden().toggleStyle(.switch)
            }.padding(.horizontal,14).frame(height:59).surface()
            HStack {
                Text("声音输出").fontWeight(.semibold)
                Spacer()
                if !automatic, let current = manager.currentEndpoint {
                    if manager.fixedOutput {
                        Button("取消固定") { manager.setOutputDevice(nil) }.buttonStyle(.link)
                    } else {
                        Button("固定当前设备") { manager.setOutputDevice(current,pin:true) }.buttonStyle(.link)
                    }
                }
            }.padding(.horizontal,6).frame(height:18)
            if manager.outputDevices.isEmpty {
                Text("正在查找播放设备…").frame(maxWidth:.infinity).frame(height:55).surface()
            } else {
                ScrollView {
                    VStack(spacing:0) {
                        ForEach(manager.outputDevices,id:\.uid) { device in
                            outputRow(device)
                                .overlay(alignment:.bottom) { if device.uid != manager.outputDevices.last?.uid { Divider() } }
                        }
                    }.padding(.horizontal,14)
                }.scrollBounceBehavior(.basedOnSize)
                    .frame(height:min(CGFloat(manager.outputDevices.count)*54,270,max(54,space-235)))
                    .clipShape(RoundedRectangle(cornerRadius:21,style:.continuous)).surface()
            }
            if resume {
                Button("恢复有线优先") { manager.setOutputDevice(nil); navigate(.mixer) }
                    .buttonStyle(.bordered).controlSize(.large)
            }
            Text(deviceHint).font(.system(size:12)).foregroundStyle(.primary.opacity(0.8))
                .fixedSize(horizontal:false,vertical:true).frame(maxWidth:.infinity,alignment:.leading).padding(.horizontal,7)
        }
    }
    private var deviceHint:String {
        if manager.temporaryUID != nil { return "当前为临时选择。设备断开、重新插线或重启软件后恢复有线优先。" }
        if manager.wiredPriority { return "插线时优先使用有线耳机。要临时改用蓝牙，请在此选择。蓝牙断开再连接后仍使用有线。" }
        if manager.fixedOutput { return "正在固定当前设备。要从控制中心切换，请先取消固定。" }
        return "点选仅切换一次，随后跟随系统。需要持续使用同一设备时，点「固定当前设备」。"
    }
    private func outputRow(_ device:AudioOutputDevice) -> some View {
        let selected = device.id == manager.outputDeviceID
        let pinned = device.uid == manager.pinnedUID
        let port = device.port == .wired ? "3.5 mm" : device.port == .bluetooth ? "蓝牙" : "已连接"
        let detail = selected ? routeState : pinned ? "等待切换" : port
        return Button { manager.setOutputDevice(device); navigate(.mixer) } label: {
            HStack(spacing:11) {
                Image(systemName:device.icon).font(.system(size:18)).frame(width:25)
                VStack(alignment:.leading,spacing:2) {
                    Text(device.name).lineLimit(1).truncationMode(.middle).fontWeight(.medium)
                    Text(detail).font(.system(size:11.5)).foregroundStyle(.secondary)
                }
                Spacer()
                if pinned && manager.fixedOutput {
                    Image(systemName:"pin.fill").foregroundStyle(.secondary)
                }
                if selected { Image(systemName:"checkmark").fontWeight(.bold).foregroundStyle(.blue) }
            }.frame(height:54).contentShape(Rectangle())
        }.buttonStyle(.plain).help(device.name).accessibilityLabel(device.name + (selected ? "，当前输出" : "") + "，" + detail)
    }

    @ViewBuilder private var settings:some View {
        ScrollView {
            VStack(alignment:.leading,spacing:12) {
                HStack {
                    Text("登录时启动")
                    Spacer()
                    Toggle("登录时启动",isOn:Binding(get:{manager.launchAtLogin},set:{manager.setLaunchAtLogin($0)}))
                        .toggleStyle(.switch).labelsHidden()
                }.padding(.horizontal,14).frame(height:47).surface()
                HStack {
                    Text("音频诊断").font(.headline)
                    Spacer()
                    Text(manager.formatDescription).font(.system(size:12)).monospacedDigit()
                }.padding(.horizontal,6)
                VStack(alignment:.leading,spacing:6) {
                    Text(manager.processingDescription).fixedSize(horizontal:false,vertical:true)
                    Text("解除闪避 · \(manager.duckStatus)").foregroundStyle(.secondary)
                    ForEach(manager.apps) { item in
                        Divider()
                        HStack {
                            Text(item.name).lineLimit(1).frame(maxWidth:104,alignment:.leading).help(item.name)
                            Spacer(minLength:3)
                            Text(manager.pathDescription(item)).lineLimit(1).minimumScaleFactor(0.78)
                        }
                    }
                }.font(.system(size:12)).frame(maxWidth:.infinity,alignment:.leading).padding(13).surface()
                HStack {
                    Text("通话白名单").font(.headline)
                    Spacer()
                    Button { manager.pickApp() } label: { Label("添加应用",systemImage:"plus") }.buttonStyle(.link)
                }.padding(.horizontal,6)
                Text("勾选的应用使用麦克风时自动进入通话模式。网页录音和语音消息也可能触发。")
                    .font(.system(size:12)).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true).padding(.horizontal,6)
                VStack(spacing:0) {
                    ForEach(manager.rules) { rule in
                        HStack {
                            Toggle(rule.name,isOn:Binding(get:{rule.enabled},set:{ val in
                                var r = rule; r.enabled = val; manager.setRule(r)
                            })).toggleStyle(.checkbox).lineLimit(1)
                            Spacer()
                            Button { manager.setRule(rule,remove:true) } label: {
                                Image(systemName:"minus.circle").foregroundStyle(.secondary)
                            }.buttonStyle(.plain).help("移除" + rule.name).accessibilityLabel("移除" + rule.name)
                        }.frame(height:31)
                    }
                }.padding(.horizontal,14).padding(.vertical,6).surface()
                Button(confirmReset ? "再次点击以恢复默认白名单" : "恢复默认白名单") {
                    if confirmReset { manager.resetRules() }
                    confirmReset.toggle()
                }.buttonStyle(.link).padding(.leading,6)
                Link("基于 MrRockySL 的 Unduck Pro 2.3 · MIT 许可",
                     destination:URL(string:"https://github.com/MrRockySL/Unduck-Pro/tree/v2.3")!)
                    .font(.caption).padding(.leading,6)
            }
        }.frame(height:min(456,max(120,space-47)))
        Divider().padding(.vertical,8)
        HStack {
            Text("Unduck Direct " + (Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "")).font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button { NSApp.terminate(nil) } label: { Label("退出", systemImage:"power") }.buttonStyle(.plain)
        }.padding(.horizontal,7).frame(height:26)
    }
}

private func percent(_ value:Double) -> String { "\(Int((100 * value).rounded()))%" }

private struct MasterVolume: View {
    @ObservedObject var manager:EngineManager
    @Environment(\.colorScheme) private var scheme
    private var binding:Binding<Double> {
        Binding(get:{manager.systemVolume},set:{manager.setSystemVolume($0)})
    }
    var body:some View {
        ZStack(alignment:.leading) {
            GeometryReader { geo in
                let width = max(1,geo.size.width)
                ZStack(alignment:.leading) {
                    Capsule().fill(.black.opacity(scheme == .dark ? 0.36 : 0.18))
                    Rectangle().fill(.white.opacity(0.96))
                        .frame(width:manager.systemMuted ? 0 : manager.systemVolume*width)
                }
                .clipShape(Capsule()).contentShape(Capsule())
                .gesture(DragGesture(minimumDistance:0).onChanged { event in
                    guard manager.volumeWritable else { return }
                    binding.wrappedValue = min(1,max(0,event.location.x/width))
                })
                .accessibilityRepresentation {
                    Slider(value:binding,in:0...1,step:0.01) { Text("总音量") }.disabled(!manager.volumeWritable)
                }
                .focusable(manager.volumeWritable)
                .onKeyPress(.leftArrow) { binding.wrappedValue = max(0,manager.systemVolume-0.01); return .handled }
                .onKeyPress(.rightArrow) { binding.wrappedValue = min(1,manager.systemVolume+0.01); return .handled }
                .opacity(manager.volumeWritable ? 1 : 0.48)
            }
            Button { manager.toggleSystemMute() } label: {
                Image(systemName:manager.systemMuted ? "speaker.slash.fill" : manager.systemVolume == 0 ? "speaker.fill" : "speaker.wave.2.fill")
                    .font(.system(size:13,weight:.semibold))
                    .foregroundStyle(manager.systemMuted || manager.systemVolume < 0.08 ? Color.primary : Color.black.opacity(0.62))
                    .frame(width:32,height:30).contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(!manager.muteWritable)
            .help(manager.systemMuted ? "取消静音" : "系统静音").accessibilityLabel(manager.systemMuted ? "取消静音" : "系统静音")
        }.frame(height:30)
    }
}

private struct ChannelRow: View {
    @ObservedObject var manager: EngineManager
    let app: MixerApp
    private var setting: MixSetting { manager.session.setting(app.id) }
    private var call: Bool { manager.session.active }
    private var favorite: Bool { manager.favorites.contains(app.id) }
    private var missing: Bool { setting.enabled && !app.ids.isEmpty && !manager.connected(app) }
    private var canAdjust: Bool { manager.authorized && !manager.returning && setting.enabled && !missing }
    private var state: String {
        if manager.returning && app.ids.contains(where:manager.tapped.contains) { return "恢复中" }
        if !setting.enabled { return app.ids.contains(where:manager.tapped.contains) ? "释放中" : "直通" }
        if app.ids.isEmpty { return "待播放" }
        if missing { return setting.gain == 0 ? "静音未生效" : "未接管" }
        if setting.gain == 0 { return "已静音" }
        if app.ids.allSatisfy({ manager.diagnostics[$0]?.copying == true }) { return "原样复制" }
        return "调音中"
    }
    var body: some View {
        HStack(spacing:10) {
            if let icon = app.icon {
                Image(nsImage:icon).resizable().frame(width:43,height:43).padding(.horizontal,-4)
            } else { Image(systemName:"app").font(.title).frame(width:35) }
            VStack(spacing:5) {
                HStack(spacing:5) {
                    Text(app.name).lineLimit(1).font(.system(size:13,weight:.semibold)).help(app.name)
                    Button { manager.pin(app.id) } label: {
                        Image(systemName:favorite ? "star.fill":"star").font(.system(size:11))
                            .foregroundStyle(favorite ? Color.orange : Color.secondary).frame(width:18,height:20)
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).help("固定或取消固定").accessibilityLabel((favorite ? "取消固定" : "固定") + app.name)
                    Spacer(minLength:2)
                    Text(state).font(.system(size:11.5)).fixedSize()
                        .foregroundStyle(missing ? Color.orange : Color.primary.opacity(0.76))
                    Toggle("接管" + app.name,isOn:Binding(get:{setting.enabled},set:{ v in manager.edit(app){$0.enabled = v} }))
                        .labelsHidden().toggleStyle(.switch).controlSize(.small)
                        .disabled(call || manager.returning || !manager.authorized)
                        .help(call ? "通话期间统一接管" : "关闭后恢复应用原音量")
                }
                HStack(spacing:5) {
                    Button { manager.edit(app){$0.muted.toggle()} } label: {
                        Image(systemName:missing ? "exclamationmark.triangle" : setting.enabled && setting.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.system(size:12)).frame(width:22,height:22)
                            .foregroundStyle(setting.enabled && setting.muted ? Color.orange : Color.primary.opacity(0.76))
                    }.buttonStyle(.plain).disabled(!canAdjust).help("静音或取消静音")
                        .accessibilityLabel(app.name + (setting.muted ? "取消静音" : "静音"))
                    Slider(value:Binding(get:{setting.volume},set:{ v in
                        if canAdjust { manager.edit(app){$0.volume = PerAppVolumeCurve.snapped(v)} }
                    }),in:0...1) { Text(app.name+"音量") }
                    .labelsHidden().disabled(!canAdjust).opacity(setting.enabled && setting.muted ? 0.5 : 1)
                    Text(setting.enabled ? percent(setting.volume) : "原声")
                        .font(.system(size:12,weight:.medium).monospacedDigit()).frame(width:38,alignment:.trailing)
                }
            }
        }.frame(height:73)
    }
}
