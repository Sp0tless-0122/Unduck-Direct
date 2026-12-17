import Foundation
import DuckAudioCore

enum StabilityTests {
    static func run(_ failures:inout [String]) {
        var checks = 0
        func check(_ result:Bool, _ name:String) {
            checks += 1
            if !result { failures.append(name) }
        }
        var pin = OutputChoice()
        pin.choose("wire")
        let wired = AudioOutputDevice(id:82,name:"wired",uid:"wire")
        for i in 0..<5 {
            let t = Double(i)
            check(pin.evaluate(actual:"bt",available:[wired],now:t) == .select(82),"contention write")
            check(pin.evaluate(actual:"wire",available:[wired],now:t+0.1) == .matched,"contention matched")
        }
        check(pin.evaluate(actual:"bt",available:[wired],now:5) == .conflict && pin.uid == "wire","retain choice")
        check(pin.evaluate(actual:"bt",available:[wired],now:6) == .wait,"backoff")
        check(pin.evaluate(actual:"bt",available:[wired],now:7) == .select(82),"recover choice")
        check(pin.evaluate(actual:"bt",available:[],now:7.2) == .wait,"loss during backoff")
        check(pin.evaluate(actual:"bt",available:[],now:9) == .disconnected && pin.uid == nil,"real unplug")
        var call = CallDetection()
        check(!call.update(input:nil,routeChanged:true,now:0),"no false start")
        check(call.update(input:true,routeChanged:false,now:1),"real start")
        check(call.update(input:nil,routeChanged:false,now:2.5),"unreliable input")
        check(call.update(input:false,routeChanged:true,now:3),"device renegotiating")
        check(call.update(input:false,routeChanged:false,now:6.9),"retain detection")
        check(!call.update(input:false,routeChanged:true,now:9.2),"bounded release")
        check(call.update(input:true,routeChanged:false,now:10),"restart")
        check(!call.update(input:false,routeChanged:false,now:11.3),"normal release")
        var progress = RenderProgress()
        check(!progress.stalled(blocks:0,now:0),"warmup")
        check(progress.stalled(blocks:0,now:2.1),"no IO")
        check(!progress.stalled(blocks:1,now:3),"one good block")
        check(progress.stalled(blocks:1,now:5.1),"midstream stall")
        check(!progress.stalled(blocks:300,now:5.2),"progress")
        var retry = RouteRetry()
        for i in 0..<10 { retry.failed(now:Double(i)) }
        check(retry.next == 17,"bounded retry delay")
        check(OutputTargets.matches([82],device:82),"same destination")
        check(!OutputTargets.matches([91],device:82),"different destination")
        check(!OutputTargets.matches([91,82],device:82),"multiple destinations")
        check(!OutputTargets.matches([],device:82),"unknown destination")
        let lr = ChannelBalance.scaled(left:0.4,right:0.8,to:0.6)
        check(lr.0 == 0.3 && lr.1 == 0.6,"relative channel balance")
        var session = MixSession()
        session.set(MixSetting(enabled:true,volume:0.3),key:"a")
        session.update(detected:true)
        check(session.rememberCallDefaults(["a","b"]),"persist first call")
        session.update(detected:false)
        session.set(MixSetting(enabled:true,volume:0.7),key:"a")
        session.update(detected:true)
        check(!session.rememberCallDefaults(["a","b"]) && session.setting("a").volume == 0.3 && session.setting("b").volume == 1,"independent defaults")
        session.update(detected:false)
        check(session.setting("a").volume == 0.7 && session.setting("b").gain == nil,"return direct")
        for v in [0.0,0.004,0.005,0.5,0.994,0.995,0.996,1.0] {
            let g = PerAppVolumeCurve.gain(forSliderValue:v)
            let shown = Int((v*100).rounded())
            check((shown == 0) == (g == 0) && (shown == 100) == (g == 1),"slider edge \(v)")
        }
        print("Stability regression: \(checks) checks")
    }
}
