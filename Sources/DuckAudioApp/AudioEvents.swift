import DuckAudioCore
import CoreAudio
import Foundation

/// Keep a slow fallback poll for devices without working property listeners.
@MainActor final class AudioEvents {
    private struct Watch:Hashable {
        let id:AudioObjectID
        let selector:AudioObjectPropertySelector
        var scope:AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
        var address:AudioObjectPropertyAddress { CoreAudioProperty.address(selector,scope:scope) }
    }
    private var watches = Set<Watch>()
    private let block: AudioObjectPropertyListenerBlock
    init(_ notify:@escaping @MainActor @Sendable () -> Void) {
        block = { _,_ in Task { @MainActor in notify() } }
    }
    func observe(_ processes:[AudioProcessInfo], device:AudioDeviceID, outputs:[AudioOutputDevice]) {
        var next:Set<Watch> = [Watch(id:1,selector:kAudioHardwarePropertyProcessObjectList),
                               Watch(id:1,selector:kAudioHardwarePropertyDevices)]
        if device != 0 { next.insert(Watch(id:device,selector:kAudioDevicePropertyNominalSampleRate)) }
        for output in outputs {
            next.insert(Watch(id:output.id,selector:kAudioDevicePropertyDeviceIsAlive))
            if output.port == .wired || output.port == .builtIn {
                for selector in [kAudioDevicePropertyDataSource,kAudioDevicePropertyJackIsConnected] {
                    let watch = Watch(id:output.id,selector:selector,scope:kAudioObjectPropertyScopeOutput)
                    if CoreAudioProperty.hasProperty(objectID:output.id,address:watch.address) { next.insert(watch) }
                }
            }
        }
        for p in processes where p.pid != getpid() && p.objectID != 0 {
            next.insert(Watch(id:p.objectID,selector:kAudioProcessPropertyIsRunningInput))
            next.insert(Watch(id:p.objectID,selector:kAudioProcessPropertyIsRunningOutput))
            next.insert(Watch(id:p.objectID,selector:kAudioProcessPropertyDevices,scope:kAudioObjectPropertyScopeOutput))
        }
        replace(next)
    }
    func stop() { replace([]) }
    private func replace(_ next:Set<Watch>) {
        for watch in watches.subtracting(next) {
            var a = watch.address
            AudioObjectRemovePropertyListenerBlock(watch.id,&a,.main,block)
            watches.remove(watch)
        }
        for watch in next.subtracting(watches) {
            var a = watch.address
            if AudioObjectAddPropertyListenerBlock(watch.id,&a,.main,block) == noErr { watches.insert(watch) }
        }
    }
}
