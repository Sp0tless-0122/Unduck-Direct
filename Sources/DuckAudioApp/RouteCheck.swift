import Foundation
import DuckAudioCore
import OSLog

// One-shot integration check. Uses only a freshly launched, silent child.
// No recording, no real apps selected, no system or stored volume changes.
@MainActor enum RouteCheck {
    static func run() async {
        let log = Logger(subsystem: "local.unduck.direct", category:"check")
        for _ in 0..<300 {
            if AudioConsent.status() == 0 { break }
            try? await Task.sleep(for:.seconds(1))
        }
        guard AudioConsent.status() == 0 else { log.notice("Route test deferred: permission missing"); return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".wav")
        let player = Process()
        let probe = PerAppTapEngine(verifyCopies:true)
        defer {
            try? probe.stop()
            if player.isRunning { player.terminate() }
            try? FileManager.default.removeItem(at:url)
        }
        do {
            var wav = Data("RIFF".utf8)
            let size: UInt32 = 48000 * 4 * 5
            func put<T: FixedWidthInteger>(_ value:T) {
                withUnsafeBytes(of:value.littleEndian) { wav.append(contentsOf:$0) }
            }
            put(size+36); wav.append(Data("WAVEfmt ".utf8)); put(UInt32(16))
            put(UInt16(1)); put(UInt16(2)); put(UInt32(48000)); put(UInt32(192000))
            put(UInt16(4)); put(UInt16(16)); wav.append(Data("data".utf8)); put(size)
            wav.append(Data(count:Int(size)))
            try wav.write(to:url,options:.withoutOverwriting)
            player.executableURL = URL(fileURLWithPath:"/usr/bin/afplay")
            player.arguments = [url.path]
            try player.run()
            try probe.start()
            for _ in 0..<15 {
                if try AudioProcessProbe.outputRunningProcesses().contains(where:{$0.pid == player.processIdentifier}) { break }
                try await Task.sleep(for:.milliseconds(100))
            }
            var counts: [Int] = []
            for mix in [false,true,false] {
                var found = false
                try probe.rebuild(inCall:false) { items in
                    guard let entry = items.first(where:{$0.pid == player.processIdentifier}) else { return [:] }
                    found = true
                    guard let level = MixSetting(enabled:mix,volume:1).gain else { return [:] }
                    return [entry.processObjectID:level]
                }
                guard found else { log.error("Silent child unavailable"); return }
                counts.append(probe.activeIDs.count)
                try await Task.sleep(for:.milliseconds(mix ? 1000 : 290))
                if mix, let stats = probe.diagnostics.values.first {
                    log.notice("Test route: \(stats.summary,privacy:.public)")
                }
            }
            log.notice("Silent test direct-mix100-direct taps=\(String(describing:counts),privacy:.public)")
        } catch { log.error("Route check: \(String(describing:error),privacy:.public)") }
    }
}
