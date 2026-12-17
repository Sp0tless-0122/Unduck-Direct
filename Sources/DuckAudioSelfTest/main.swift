import DuckAudioCore
import Darwin
import Foundation

@main
struct DuckAudioSelfTest {
    static func main() {
        var failures: [String] = []
        PCMTests.run(&failures)
        StabilityTests.run(&failures)
        var pin = OutputChoice()
        let jack = AudioOutputDevice(id:82, name:"外置耳机",uid:"jack")
        let bt = AudioOutputDevice(id:91, name:"蓝牙",uid:"bt")
        let both = [jack, bt]
        expect(pin.evaluate(actual:"bt", available:both, now:0) == .follow, "system follow by default", failures:&failures)
        pin.choose("jack")
        expect(pin.evaluate(actual:"bt",available:both,now:0) == .select(82), "explicit wired", failures:&failures)
        expect(pin.evaluate(actual:"bt",available:both,now:0.1) == .wait, "asynchronous property", failures:&failures)
        expect(pin.evaluate(actual:"jack",available:both,now:0.2) == .matched, "no redundant write", failures:&failures)
        expect(pin.evaluate(actual:"bt",available:both,now:0.8) == .select(82), "recover Bluetooth takeover", failures:&failures)
        let changed = [AudioOutputDevice(id:82,name:"蓝牙",uid:"bt"),AudioOutputDevice(id:92,name:"有线",uid:"jack")]
        expect(pin.evaluate(actual:"bt",available:changed,now:3) == .select(92), "UID survives identifier reuse", failures:&failures)
        expect(pin.evaluate(actual:"bt",available:[bt],now:4) == .wait, "brief disappearance", failures:&failures)
        expect(pin.evaluate(actual:"bt",available:[bt],now:5.5) == .disconnected && pin.uid == nil, "unplug", failures:&failures)
        pin.choose("jack")
        for n in 0..<5 {
            expect(pin.evaluate(actual:"bt",available:both,now:Double(n)) == .select(82), "retry",failures:&failures)
        }
        expect(pin.evaluate(actual:"bt",available:both,now:6) == .conflict && pin.uid == "jack", "retain choice during contention", failures:&failures)
        pin.choose("bt")
        expect(pin.evaluate(actual:"jack",available:both,now:8) == .select(91), "new selection wins",failures:&failures)
        pin.choose(nil)
        expect(pin.evaluate(actual:"jack",available:both,now:9) == .follow, "release manually",failures:&failures)
        var session = MixSession()
        let wechat = MixSetting(enabled: true, volume: 0.3)
        session.set(wechat, key: "wx")
        let saved = session.daily
        expect(session.setting("music").gain == nil, "new app direct", failures: &failures)
        session.update(detected: true)
        expect(session.setting("music").gain == 1 && session.setting("wx") == wechat, "call start", failures: &failures)
        session.set(MixSetting(enabled: true, volume: 0.2), key: "music")
        session.set(MixSetting(enabled: true, volume: 0.8), key: "wx")
        expect(session.setting("late").enabled && session.daily == saved, "new app and isolated call mix", failures: &failures)
        session.update(detected: false)
        expect(session.setting("music").gain == nil && session.setting("wx") == wechat && session.calls["music"]?.volume == 0.2, "hang up", failures: &failures)
        session.update(detected: false, choice: .on)
        for _ in 0..<5000 { session.update(detected: false) }
        expect(session.active, "no timeout", failures: &failures)
        session.update(detected: true)
        session.update(detected: false)
        expect(!session.active && session.control == .automatic, "expire manual on", failures: &failures)
        session.update(detected: true, choice: .off)
        session.update(detected: true)
        expect(!session.active, "manual off suppresses current call", failures: &failures)
        session.update(detected: false)
        session.update(detected: true)
        expect(session.active && session.control == .automatic, "next call", failures: &failures)
        let data = try! JSONEncoder().encode(session.daily)
        let restored = MixSession(daily: try! JSONDecoder().decode([String: MixSetting].self, from: data))
        expect(restored.setting("wx") == wechat && !restored.active, "relaunch", failures: &failures)
        // Use an isolated store. Never change the installed mixer's preferences.
        let domain = "local.unduck.tests." + UUID().uuidString
        let db = UserDefaults(suiteName:domain)!
        defer { db.removePersistentDomain(forName:domain) }
        db.set(data,forKey:"Daily")
        var memory = MixSession(restoring:db)
        expect(memory.setting("wx") == wechat, "migration from 1.1", failures:&failures)
        let normal = MixSetting(enabled:true,volume:0.37)
        memory.set(normal,key:"Com.Google.Chrome")
        try! memory.saveActive(to:db)
        memory.update(detected:true)
        expect(memory.setting("com.google.chrome.helper") == normal,"new call inherits active daily mix",failures:&failures)
        let meeting = MixSetting(enabled:true,volume:0.13)
        memory.set(meeting,key:"com.google.chrome.helper")
        memory.set(MixSetting(enabled:true,volume:0.46,muted:true),key:"wx")
        try! memory.saveActive(to:db)
        memory.update(detected:false)
        expect(memory.setting("com.google.chrome") == normal && memory.setting("wx") == wechat, "hangup restores daily",failures:&failures)
        memory.set(MixSetting(enabled:false,volume:0.37),key:"com.google.chrome")
        try! memory.saveActive(to:db)
        memory = MixSession(restoring:UserDefaults(suiteName:domain)!)
        expect(memory.setting("com.google.chrome").gain == nil && memory.setting("com.google.chrome").volume == 0.37, "direct retains level", failures:&failures)
        memory.update(detected:false, choice:.on)
        expect(memory.setting("COM.GOOGLE.CHROME") == meeting && memory.setting("wx").muted, "separate restored call profiles", failures:&failures)
        memory.update(detected:false, choice:.off)
        expect(memory.setting("wx") == wechat, "manual off restores saved daily",failures:&failures)
        memory.update(detected:true)
        expect(memory.setting("com.google.chrome.helper.renderer") == meeting,"automatic and manual share saved call level",failures:&failures)
        expect(memory.setting("other").volume == 1 && memory.setting("other").enabled,"new call source",failures:&failures)
        expect(MixSession.appKey("com.tencent.QQMusicMac") != MixSession.appKey("com.tencent.qq"),"separate Tencent applications",failures:&failures)
        let ramp = (0...100).map { MixSession.fade(from: 0, to: 1, elapsed: Double($0)/100) }
        expect(ramp == ramp.sorted() && ramp.first == 0 && ramp.last == 1 && ramp[50] == 0.5, "one second restoration", failures: &failures)
        let rules = CallRule.presets
        expect(rules.count == 14 && Set(rules.map(\.id)).count == 14, "14 presets", failures: &failures)
        expect(rules.contains { $0.matches(bundle:"com.google.Chrome.helper",process:"") }, "browser helper", failures: &failures)
        expect(!rules.contains { $0.matches(bundle:"com.tencent.QQMusic",process:"QQMusic") }, "QQ Music is not QQ", failures: &failures)
        for level in [0.0, 0.37, 1.0] {
            for mute in [false, true] {
                let routes = [false, true, false].map { DirectRoute.gain(mix: false, inCall: $0, volume: level, muted: mute) }
                expect(routes == [nil, 1, nil], "direct → call → direct", failures: &failures)
                for call in [false, true] {
                    let gain = DirectRoute.gain(mix: true, inCall: call, volume: level, muted: mute)
                    expect(gain == (mute ? 0 : Float(level * level)), "explicit mix retained", failures: &failures)
                }
            }
        }
        for s: Float in [-1, -0.95, 0, 0.95, 1] {
            expect(DirectRoute.sample(s, gain: 1) == s, "no 0.9 clamp", failures: &failures)
        }
        expect(DirectRoute.sample(.nan, gain: 1) == 0, "no NaN", failures: &failures)
        expect(KnownCallApp.match(bundleID: "com.tencent.xinWeChat", processName: nil) != nil, "WeChat call", failures: &failures)


        expect(
            HardLimiter(ceiling: 0.75).process([-2, -0.5, 0, 0.5, 2]) == [-0.75, -0.5, 0, 0.5, 0.75],
            "limiter clamps to configured ceiling",
            failures: &failures
        )

        expect(
            HardLimiter().process([.nan, .infinity, -.infinity, 0.25]) == [0, 0, 0, 0.25],
            "limiter converts non-finite samples to silence",
            failures: &failures
        )

        expect(PerAppVolumeCurve.gain(forSliderValue: 1) == 1,
               "per-app volume keeps 100 percent at unity", failures: &failures)
        expect(abs(PerAppVolumeCurve.gain(forSliderValue: 0.6) - 0.36) < 0.0001,
               "per-app volume makes 60 percent audibly distinct", failures: &failures)
        expect(abs(PerAppVolumeCurve.gain(forSliderValue: 0.3) - 0.09) < 0.0001,
               "per-app volume distributes control through the lower range", failures: &failures)
        expect(PerAppVolumeCurve.gain(forSliderValue: 0) == 0,
               "per-app volume makes zero exactly silent", failures: &failures)
        expect(PerAppVolumeCurve.gain(forSliderValue: -1) == 0
                && PerAppVolumeCurve.gain(forSliderValue: 2) == 1,
               "per-app volume clamps values to slider bounds", failures: &failures)

        var cappedStage = SafeGainStage(
            config: SafeGainConfig(
                maxGain: 4,
                maxGainStepPerBuffer: 10,
                limiter: HardLimiter(ceiling: 0.8)
            )
        )
        let capped = cappedStage.process(samples: [0.5, -0.5], requestedGain: 100)
        expect(capped.appliedGain == 4, "safe gain caps requested gain", failures: &failures)
        expect(capped.samples == [0.8, -0.8], "safe gain output is hard-limited", failures: &failures)
        expect(capped.outputLevels.peak <= 0.8, "safe gain measured peak respects ceiling", failures: &failures)

        var analysisStage = SafeGainStage(
            config: SafeGainConfig(
                maxGain: 4,
                maxGainStepPerBuffer: 10,
                limiter: HardLimiter(ceiling: 0.8)
            )
        )
        let analysisSamples: [Float32] = [0.5, -0.25, 0]
        let analysis = analysisSamples.withUnsafeBufferPointer { buffer in
            analysisStage.analyze(samples: buffer, requestedGain: 100)
        }
        expect(analysis.appliedGain == 4, "safe gain analysis caps requested gain", failures: &failures)
        expect(analysis.inputLevels.peak == 0.5, "safe gain analysis input peak", failures: &failures)
        expect(analysis.outputLevels.peak == 0.8, "safe gain analysis output peak is limited", failures: &failures)
        expect(analysis.sampleCount == 3, "safe gain analysis sample count", failures: &failures)
        expect(analysis.limitedSampleCount == 2, "safe gain analysis limited sample count", failures: &failures)

        var outputStage = SafeGainStage(
            config: SafeGainConfig(
                maxGain: 4,
                maxGainStepPerBuffer: 10,
                limiter: HardLimiter(ceiling: 0.8)
            )
        )
        let outputInput: [Float32] = [0.5, -0.25, 0]
        var outputSamples = [Float32](repeating: 99, count: 5)
        let outputResult = outputInput.withUnsafeBufferPointer { inputBuffer in
            outputSamples.withUnsafeMutableBufferPointer { outputBuffer in
                outputStage.process(input: inputBuffer, output: outputBuffer, requestedGain: 100)
            }
        }
        expect(outputResult.appliedGain == 4, "safe gain output path caps requested gain", failures: &failures)
        expect(Array(outputSamples.prefix(3)) == [0.8, -0.8, 0], "safe gain output path writes limited samples", failures: &failures)
        expect(Array(outputSamples.suffix(2)) == [0, 0], "safe gain output path clears extra output samples", failures: &failures)
        expect(outputResult.limitedSampleCount == 2, "safe gain output path limited sample count", failures: &failures)

        var slewStage = SafeGainStage(
            config: SafeGainConfig(
                maxGain: 10,
                maxGainStepPerBuffer: 0.5,
                limiter: HardLimiter()
            )
        )
        let first = slewStage.process(samples: [0.1], requestedGain: 8)
        let second = slewStage.process(samples: [0.1], requestedGain: 8)
        expect(first.appliedGain == 1.5, "safe gain first slew step", failures: &failures)
        expect(second.appliedGain == 2.0, "safe gain second slew step", failures: &failures)

        var fastFallStage = SafeGainStage(
            config: SafeGainConfig(
                maxGain: 10,
                maxGainStepPerBuffer: 0.5,
                maxGainFallPerBuffer: 10,
                limiter: HardLimiter()
            ),
            initialGain: 10
        )
        let fastFall = fastFallStage.process(samples: [0.1], requestedGain: 2)
        expect(fastFall.appliedGain == 2, "safe gain falls quickly for headroom", failures: &failures)

        let levels = LevelMeter.measure([1, -1, 0, 0])
        expect(levels.peak == 1, "level meter peak", failures: &failures)
        expect(abs(levels.rms - 0.70710677) < 0.0001, "level meter RMS", failures: &failures)

        // CallState tests
        let noCall = CallState.noCall
        expect(!noCall.isInCall, "noCall.isInCall is false", failures: &failures)
        expect(noCall.excludedObjectIDs.isEmpty, "noCall has no excluded IDs", failures: &failures)

        let proc1 = CallProcessInfo(objectID: 42, pid: 123, bundleID: "com.apple.FaceTime", matchedName: "FaceTime")
        let proc2 = CallProcessInfo(objectID: 99, pid: 456, bundleID: "avconferenced", matchedName: "FaceTime audio service")
        let inCall = CallState.inCall(processes: [proc1, proc2])
        expect(inCall.isInCall, "inCall.isInCall is true", failures: &failures)
        expect(inCall.excludedObjectIDs == Set([42, 99]), "inCall excludes correct IDs", failures: &failures)

        let familyCall = CallState.inCall(processes: [
            CallProcessInfo(objectID: 42, pid: 123, bundleID: "com.apple.FaceTime",
                            matchedName: "FaceTime", matchedFamily: "facetime"),
            CallProcessInfo(objectID: 99, pid: 456, bundleID: "avconferenced",
                            matchedName: "FaceTime audio service", matchedFamily: "facetime")
        ])
        expect(familyCall.activeFamilies == Set(["facetime"]),
               "FaceTime UI and audio helper share one call family", failures: &failures)

        // CallState equality
        let inCall2 = CallState.inCall(processes: [proc1, proc2])
        expect(inCall == inCall2, "identical inCall states are equal", failures: &failures)
        expect(noCall != inCall, "noCall != inCall", failures: &failures)

        let singleCall = CallState.inCall(processes: [proc1])
        expect(singleCall.excludedObjectIDs == Set([42]), "single process exclusion", failures: &failures)
        expect(singleCall != inCall, "different process counts not equal", failures: &failures)

        // The always-on watcher must derive call and output changes from one
        // process scan, including helpers while excluding our own process.
        let activityProcesses = [
            AudioProcessInfo(objectID: 10, pid: 10, bundleID: "dev.mrrockysl.duckaudio",
                             processName: "Unduck Pro", isRunning: true,
                             isRunningInput: false, isRunningOutput: true),
            AudioProcessInfo(objectID: 42, pid: 123, bundleID: "com.apple.FaceTime",
                             processName: "FaceTime", isRunning: true,
                             isRunningInput: true, isRunningOutput: true),
            AudioProcessInfo(objectID: 77, pid: 777, bundleID: "com.google.Chrome.helper",
                             processName: "Google Chrome Helper", isRunning: true,
                             isRunningInput: false, isRunningOutput: true),
            AudioProcessInfo(objectID: 88, pid: nil, bundleID: nil,
                             processName: nil, isRunning: true,
                             isRunningInput: false, isRunningOutput: true)
        ]
        let activity = CallWatcher.makeSnapshot(
            processes: activityProcesses,
            selfObjectID: 10,
            outputDeviceID: 501
        )
        expect(activity.callState.isInCall, "activity snapshot detects live call input", failures: &failures)
        expect(activity.callState.excludedObjectIDs == Set([42]),
               "activity snapshot identifies call process", failures: &failures)
        expect(activity.outputObjectIDs == Set([42, 77]),
               "activity snapshot tracks output apps and excludes self/background daemons", failures: &failures)
        expect(activity.outputDeviceID == 501,
               "activity snapshot tracks the default output device", failures: &failures)

        // Aggregate devices may prepend hardware input streams before tap
        // streams. The process tap must map from the trailing input buffers.
        expect(PerAppBufferRouting.inputIndex(inputBufferCount: 3, outputBufferCount: 1, outputIndex: 0) == 2,
               "single process tap uses the trailing aggregate input", failures: &failures)
        expect(PerAppBufferRouting.inputIndex(inputBufferCount: 4, outputBufferCount: 2, outputIndex: 0) == 2,
               "first output maps to first trailing tap stream", failures: &failures)
        expect(PerAppBufferRouting.inputIndex(inputBufferCount: 4, outputBufferCount: 2, outputIndex: 1) == 3,
               "second output maps to second trailing tap stream", failures: &failures)
        expect(PerAppBufferRouting.inputIndex(inputBufferCount: 1, outputBufferCount: 2, outputIndex: 1) == nil,
               "missing aggregate input maps to silence", failures: &failures)

        // TapEngineConfiguration defaults
        let defaultConfig = TapEngineConfiguration()
        expect(defaultConfig.callGain == 1, "default callGain is 1", failures: &failures)
        expect(defaultConfig.limiterCeiling == 0.90, "default limiter ceiling is 0.90", failures: &failures)
        expect(defaultConfig.autoHeadroom == true, "default autoHeadroom is true", failures: &failures)

        if failures.isEmpty {
            print("Duck Audio self-test passed")
        } else {
            for failure in failures {
                fputs("FAIL: \(failure)\n", stderr)
            }
            exit(1)
        }
    }

    private static func expect(_ condition: Bool, _ message: String, failures: inout [String]) {
        if !condition {
            failures.append(message)
        }
    }
}
