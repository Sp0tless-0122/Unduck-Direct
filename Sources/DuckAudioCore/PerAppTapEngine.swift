import CoreAudio
import Dispatch
import Synchronization
import Foundation
import OSLog

/// nil means no tap. Slider position alone never selects a route.
public enum DirectRoute {
    public static func gain(mix: Bool, inCall: Bool, volume: Double, muted: Bool) -> Float? {
        if !mix { return inCall ? 1 : nil }
        return muted ? 0 : PerAppVolumeCurve.gain(forSliderValue: volume)
    }
    @inline(__always) public static func sample(_ input: Float, gain: Float) -> Float {
        let value = input * gain
        return value.isFinite ? value : 0
    }
}

/// A playing process. Also includes untapped sources so the user can switch back.
public struct TappedApp: Sendable, Equatable {
    public let index: Int
    public let processObjectID: AudioObjectID
    public let pid: pid_t
    public let bundleID: String?
    public let isCall: Bool
}

/// Deterministic aggregate-buffer mapping shared by the realtime callback and
/// the self-test. Aggregate tap streams are the trailing input streams.
public enum PerAppBufferRouting {
    public static func inputIndex(
        inputBufferCount: Int,
        outputBufferCount: Int,
        outputIndex: Int
    ) -> Int? {
        guard inputBufferCount > 0,
              outputBufferCount > 0,
              outputIndex >= 0,
              outputIndex < outputBufferCount else { return nil }
        let index = inputBufferCount > outputBufferCount
            ? inputBufferCount - outputBufferCount + outputIndex
            : outputIndex
        return index < inputBufferCount ? index : nil
    }
}

/// Per-process volume engine.
///
/// Each Core Audio process owns an independent tap, private aggregate device,
/// and IOProc. This is intentionally different from the original shared
/// aggregate: a shared aggregate exposes a stream-oriented buffer list whose
/// ordering is not a reliable process-to-slider mapping. Independent pipelines
/// make the routing unambiguous, so FaceTime and its helper processes can be
/// adjusted with the same gain path as browsers and media apps.
public final class PerAppTapEngine: @unchecked Sendable {
    private var inCall = false
    private var protectedDevice: AudioObjectID?
    private func releaseProtection() {
        if let device = protectedDevice {
            _ = Self.audioDeviceDuck?(device, 1, nil, 0)
            protectedDevice = nil
        }
    }
    public var activeIDs: Set<AudioObjectID> { lock.withLock { Set(pipelines.keys) } }

    private let lock = NSLock()
    private var pipelines: [AudioObjectID: ProcessTapPipeline] = [:]
    private var _tapped: [TappedApp] = []
    private var outputDeviceID: AudioObjectID = kAudioObjectUnknown
    private var outputDeviceUID: String?
    private var unduckTimer: DispatchSourceTimer?

    /// Process object IDs of apps actively participating in a call. They are
    /// tapped like other output processes, but flagged for UI grouping.
    public var excludedCallIDs: Set<AudioObjectID> = []
    /// Logical families (FaceTime, Zoom, Chrome/Meet…) currently using input.
    /// This associates output-only helpers with the process that owns the mic.
    public var activeCallFamilies: Set<String> = []

    private var lastStream: DeviceStream?
    private let verifyCopies: Bool
    private var compatibilityOnly: Set<AudioObjectID> = []
    private var blocked: Set<AudioObjectID> = []
    private let controlQueue:DispatchQueue
    private var duckResult = "待机"
    private let routeLog = Logger(subsystem:"local.unduck.direct",category:"route")
    public var duckStatus:String { lock.withLock { duckResult } }
    private func duckState(_ text:String) {
        let changed = lock.withLock {
            if duckResult == text { return false }
            duckResult = text
            return true
        }
        if changed { routeLog.notice("Duck request: \(text,privacy:.public)") }
    }
    public init(verifyCopies: Bool = false, controlQueue:DispatchQueue = .main) {
        self.verifyCopies = verifyCopies
        self.controlQueue = controlQueue
    }

    public var diagnostics: [AudioObjectID:RenderStats] {
        lock.withLock { pipelines.mapValues { $0.stats } }
    }
    public var faulted: Bool { lock.withLock { pipelines.values.contains { $0.unhealthy } } }
    public var bypassed: Bool { !blocked.isEmpty }
    deinit { try? stop() }

    public func start() throws {
        guard #available(macOS 14.2, *) else { throw Phase0Error.unsupportedOS }
        startUnduckTimer()
    }

    public func stop() throws {
        inCall = false
        duckState("待机")
        compatibilityOnly.removeAll()
        blocked.removeAll()
        lastStream = nil
        releaseProtection()
        unduckTimer?.cancel(); unduckTimer = nil

        let active = lock.withLock { () -> [ProcessTapPipeline] in
            let current = Array(pipelines.values)
            pipelines.removeAll()
            _tapped.removeAll()
            return current
        }
        var firstError: Error?
        for pipeline in active {
            do { try pipeline.stop() }
            catch { if firstError == nil { firstError = error } }
        }
        if let firstError { throw firstError }
    }

    public var tappedApps: [TappedApp] { lock.withLock { _tapped } }

    public func setGain(_ gain: Float, forProcess objectID: AudioObjectID) {
        lock.withLock { pipelines[objectID]?.gain = max(0, gain) }
    }

    public func setMuted(_ muted: Bool, forProcess objectID: AudioObjectID) {
        lock.withLock { pipelines[objectID]?.isMuted = muted }
    }

    public func capturedPeak(index: Int) -> Float {
        lock.withLock {
            guard let app = _tapped.first(where: { $0.index == index }) else { return 0 }
            return pipelines[app.processObjectID]?.capturedPeak ?? 0
        }
    }

    /// Diff the live process set. Existing pipelines stay running; only added,
    /// removed, or output-device-affected processes are touched. This prevents a
    /// FaceTime transition from tearing down YouTube's otherwise healthy tap.
    public func rebuild(inCall: Bool, snapshot:[AudioProcessInfo]? = nil,
                        expectedDevice:AudioDeviceID? = nil, expectedStream:DeviceStream? = nil,
                        gains: ([TappedApp]) -> [AudioObjectID: Float]) throws {
        guard #available(macOS 14.2, *) else { return }

        let output = try AudioDeviceProbe.defaultOutputDeviceInfo()
        guard let outputUID = output.uid else { throw ReplayProbeError.missingOutputDeviceUID }
        let outputStream = DeviceStream.read(output.id)
        if let expectedDevice, expectedDevice != output.id || expectedStream != outputStream {
            throw AudioHardwareError(operation:"Device changed during scan",status:kAudioHardwareBadDeviceError)
        }
        self.inCall = inCall
        if !inCall || outputDeviceID != output.id || outputDeviceUID != outputUID { releaseProtection() }
        let idChanged = outputDeviceID != output.id
        outputDeviceID = output.id

        let me = (try? AudioProcessProbe.currentProcessObjectID()) ?? kAudioObjectUnknown
        let allProcesses = try snapshot ?? AudioProcessProbe.allProcesses()
        let allOutputs = allProcesses.filter { process in
            process.pid != getpid() && process.isRunningOutput
                && process.objectID != me
                && (process.processName != nil || process.bundleID != nil)
        }
        let prioritized = allOutputs.sorted { lhs, rhs in
            let lhsCall = isLiveCallProcess(lhs)
            let rhsCall = isLiveCallProcess(rhs)
            if lhsCall != rhsCall { return lhsCall }
            return (lhs.bundleID ?? lhs.processName ?? "") < (rhs.bundleID ?? rhs.processName ?? "")
        }
        let listing = prioritized.enumerated().map { index, p in
            TappedApp(index: index, processObjectID: p.objectID, pid: p.pid ?? -1,
                      bundleID: p.bundleID, isCall: isLiveCallProcess(p))
        }
        lock.withLock { _tapped = listing }
        let selected = gains(listing)
        var invalidTarget = false
        let desiredProcesses = prioritized.filter { item in
            guard selected[item.objectID] != nil else { return false }
            guard outputStream?.singleStream == true,
                  OutputTargets.matches(OutputTargets.read(item.objectID),device:output.id) else {
                invalidTarget = true
                return false
            }
            return true
        }
        let desiredIDs = Set(desiredProcesses.map(\.objectID))

        let deviceChanged = idChanged || self.outputDeviceUID != outputUID || outputStream != lastStream
        lastStream = outputStream
        if deviceChanged { compatibilityOnly.removeAll(); blocked.removeAll() }
        compatibilityOnly.formIntersection(desiredIDs)
        blocked.formIntersection(desiredIDs)
        self.outputDeviceUID = outputUID

        let existing = lock.withLock { pipelines }
        var removedIDs = deviceChanged ? Set(existing.keys) : Set(existing.keys).subtracting(desiredIDs)

        // Never leave an app muted behind a broken route. One retry using
        // the compatibility tap, then release until the stream changes.
        if !deviceChanged {
            for (id, route) in existing where route.unhealthy && desiredIDs.contains(id) {
                removedIDs.insert(id)
                Logger(subsystem:"local.unduck.direct",category:"format").error("Invalid stream, releasing: \(route.stats.summary,privacy:.public)")
                if route.stats.native { compatibilityOnly.insert(id) }
                else { blocked.insert(id) }
            }
        }
        var firstError: Error?
        for objectID in removedIDs {
            guard let pipeline = lock.withLock({ pipelines.removeValue(forKey: objectID) }) else { continue }
            do { try pipeline.stop() }
            catch { if firstError == nil { firstError = error } }
        }

        for process in desiredProcesses {
            guard let level = selected[process.objectID] else { continue }
            if let existing = lock.withLock({ pipelines[process.objectID] }) {
                existing.gain = level
                continue
            }

            if blocked.contains(process.objectID) {
                if removedIDs.contains(process.objectID) { continue }
                blocked.remove(process.objectID)
                compatibilityOnly.remove(process.objectID)
            }
            let pipeline = ProcessTapPipeline(
                processObjectID: process.objectID,
                outputDeviceID: output.id,
                outputDeviceUID: outputUID,
                stream: outputStream,
                initialGain: level,
                verifyCopies: verifyCopies
            )
            do {
                try pipeline.start(allowNative: !compatibilityOnly.contains(process.objectID))
                lock.withLock { pipelines[process.objectID] = pipeline }
            } catch {
                fputs("[engine] tap creation failed for process \(process.objectID): \(error)\n", stderr)
                if firstError == nil { firstError = error }
            }
        }


        applyUnduck()
        if let firstError { throw firstError }
        if invalidTarget {
            throw AudioHardwareError(operation:"Unconfirmed process output or multiple streams",status:kAudioHardwareUnsupportedOperationError)
        }
    }

    private func isLiveCallProcess(_ process: AudioProcessInfo) -> Bool {
        if excludedCallIDs.contains(process.objectID) { return true }
        guard let family = process.callMatch?.family else { return false }
        return activeCallFamilies.contains(family)
    }

    // MARK: - Un-duck

    private typealias DuckFn = @convention(c)
        (AudioObjectID, Float32, UnsafePointer<AudioTimeStamp>?, Float32) -> OSStatus

    private static let audioDeviceDuck: DuckFn? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "AudioDeviceDuck") else { return nil }
        return unsafeBitCast(symbol, to: DuckFn.self)
    }()

    // A single near-unity duck request per call keeps the replayer out of
    // system ducking. Avoid issuing an audible reset every timer tick.
    private func applyUnduck() {
        guard inCall, !activeIDs.isEmpty else {
            releaseProtection()
            duckState("待机")
            return
        }
        if protectedDevice == nil, !activeIDs.isEmpty,
           Self.audioDeviceDuck?(outputDeviceID, 0.999, nil, 0) == noErr {
            protectedDevice = outputDeviceID
        }
        let aggregateIDs = lock.withLock { pipelines.values.map(\.aggregateDeviceID) }
        let accepted = protectedDevice != nil || writeDuckProperty(outputDeviceID)
        var fallback = false
        for aggregateID in aggregateIDs {
            if writeDuckProperty(aggregateID) { fallback = true }
        }
        duckState(accepted ? "系统已接受请求" : fallback ? "仅聚合设备接受请求" : "请求未获确认")
    }

    private func writeDuckProperty(_ deviceID: AudioObjectID) -> Bool {
        guard deviceID != kAudioObjectUnknown else { return false }
        var accepted = false
        for scope in [kAudioDevicePropertyScopeOutput, kAudioObjectPropertyScopeGlobal] {
            var address = CoreAudioProperty.address(FourCC.make("duck"), scope: scope)
            guard AudioObjectHasProperty(deviceID, &address) else { continue }
            var settable: DarwinBoolean = false
            guard AudioObjectIsPropertySettable(deviceID, &address, &settable) == noErr,
                  settable.boolValue else { continue }
            var values: [Float32] = [1.0, 0.0, 0.0, 0.0]
            let size = UInt32(MemoryLayout<Float32>.stride * values.count)
            let status = values.withUnsafeMutableBufferPointer {
                AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, $0.baseAddress!)
            }
            if status == noErr { accepted = true }
        }
        return accepted
    }

    private func startUnduckTimer() {
        let timer = DispatchSource.makeTimerSource(queue: controlQueue)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5, leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in self?.applyUnduck() }
        timer.resume()
        unduckTimer = timer
    }
}

/// Owns one unambiguous process → gain → output route.
private final class ProcessTapPipeline: @unchecked Sendable {
    let processObjectID: AudioObjectID
    let outputDeviceID: AudioObjectID
    let outputDeviceUID: String
    private var rampCoefficient: Float = 0
    private let stream: DeviceStream?
    private let verifyCopies: Bool
    private var native = false
    private var drift = true
    private var captureRate: Double = 0
    private var inputShape: StreamShape?
    private var sinkShape: StreamShape?
    private let copied = Atomic<Int>(0)
    private let processed = Atomic<Int>(0)
    private let faults = Atomic<Int>(0)
    private let copyErrors = Atomic<Int>(0)
    private let consecutive = Atomic<Int>(0)
    private let log = Logger(subsystem:"local.unduck.direct",category:"format")
    private var progress = RenderProgress()
    private let lastWasCopy = Atomic<Bool>(false)
    // All progress checks are serialized by the parent pipeline lock.
    var unhealthy: Bool {
        let total = copied.load(ordering:.relaxed) + processed.load(ordering:.relaxed)
        return consecutive.load(ordering:.relaxed) >= 5 || copyErrors.load(ordering:.relaxed) > 0 ||
            progress.stalled(blocks:total, now:ProcessInfo.processInfo.systemUptime)
    }
    var stats: RenderStats {
        RenderStats(native:native, tapRate:captureRate, rate:sinkShape?.rate ?? 0,
                    channels:sinkShape?.channels ?? 0, drift:drift, copying:lastWasCopy.load(ordering:.relaxed), copied:copied.load(ordering:.relaxed),
                    rendered:processed.load(ordering:.relaxed), faults:faults.load(ordering:.relaxed),
                    copyErrors:copyErrors.load(ordering:.relaxed))
    }

    private let level = Atomic<Float>(1)
    private let silent = Atomic<Bool>(false)
    private let peakValue = Atomic<Float>(0)
    private let currentGainStorage = UnsafeMutablePointer<Float>.allocate(capacity: 1)

    private var tapID: AudioObjectID = kAudioObjectUnknown
    private(set) var aggregateDeviceID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private var tapDescription: CATapDescription?
    private var isStarted = false

    var gain: Float {
        get { level.load(ordering: .relaxed) }
        set { level.store(min(1, max(0,newValue)), ordering: .relaxed) }
    }
    var isMuted: Bool {
        get { silent.load(ordering: .relaxed) }
        set { silent.store(newValue, ordering: .relaxed) }
    }
    var capturedPeak: Float { peakValue.load(ordering: .relaxed) }

    init(
        processObjectID: AudioObjectID,
        outputDeviceID: AudioObjectID,
        outputDeviceUID: String,
        stream: DeviceStream?,
        initialGain: Float,
        verifyCopies: Bool
    ) {
        self.processObjectID = processObjectID
        self.outputDeviceID = outputDeviceID
        self.outputDeviceUID = outputDeviceUID
        self.stream = stream
        self.verifyCopies = verifyCopies
        gain = initialGain
        currentGainStorage.initialize(to: initialGain)
    }

    deinit {
        try? stop()
        currentGainStorage.deinitialize(count: 1); currentGainStorage.deallocate()
    }

    func start(allowNative: Bool) throws {
        guard let stream, stream.canBind(processObjectID,to:outputDeviceID) else {
            throw AudioHardwareError(operation:"Process changed output",status:kAudioHardwareBadDeviceError)
        }
        if allowNative {
            do {
                try create(boundTo:stream)
                return
            } catch {
                log.notice("Device route unavailable: \(String(describing:error),privacy:.public), checking compatibility")
            }
        }
        guard stream.channels <= 2, stream.canBind(processObjectID,to:outputDeviceID),
              SystemVolume.defaultOutputDevice() == outputDeviceID else {
            throw AudioHardwareError(operation:"Cannot safely mix a different destination",status:kAudioHardwareUnsupportedOperationError)
        }
        try create(boundTo:nil)
    }

    private func create(boundTo deviceStream: DeviceStream?) throws {
        native = deviceStream != nil
        let description: CATapDescription
        if let stream = deviceStream {
            description = CATapDescription(processes:[processObjectID], deviceUID:outputDeviceUID, stream:UInt(stream.index))
        } else {
            description = CATapDescription(stereoMixdownOfProcesses:[processObjectID])
        }
        description.name = "Unduck Direct \(processObjectID)"
        description.uuid = UUID()
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        tapDescription = description

        do {
            try AudioHardwareError.check(
                AudioHardwareCreateProcessTap(description, &tapID),
                operation: "AudioHardwareCreateProcessTap(\(processObjectID))"
            )

            guard let tap = StreamShape.format(tapID,kAudioTapPropertyFormat), tap.usable else {
                throw AudioHardwareError(operation:"Unsupported tap format",status:kAudioHardwareUnsupportedOperationError)
            }
            captureRate = tap.rate
            if let stream = deviceStream,
               tap.rate != stream.rate || tap.channels != stream.channels {
                throw AudioHardwareError(operation:"Tap vs device format",status:kAudioHardwareUnsupportedOperationError)
            }
            // A matching nominal rate alone is not evidence of a shared clock.
            drift = !native || StreamShape.needsDriftCorrection(source:StreamShape.clock(tapID),
                device:StreamShape.clock(outputDeviceID),ratesMatch:tap.rate == deviceStream?.rate)
            let aggregateDescription: [String: Any] = [
                kAudioAggregateDeviceUIDKey: "local.unduck.direct.process.\(UUID().uuidString)",
                kAudioAggregateDeviceNameKey: "Unduck Direct \(processObjectID)",
                kAudioAggregateDeviceIsPrivateKey: 1,
                kAudioAggregateDeviceIsStackedKey: 1,
                kAudioAggregateDeviceTapListKey: [[
                    kAudioSubTapUIDKey: description.uuid.uuidString,
                    kAudioSubTapDriftCompensationKey: drift ? 1 : 0
                ]],
                kAudioAggregateDeviceTapAutoStartKey: 1,
                kAudioAggregateDeviceSubDeviceListKey: [[
                    kAudioSubDeviceUIDKey: outputDeviceUID,
                    kAudioSubDeviceDriftCompensationKey: 0
                ]],
                kAudioAggregateDeviceMainSubDeviceKey: outputDeviceUID,
                kAudioAggregateDeviceClockDeviceKey: outputDeviceUID
            ]
            try AudioHardwareError.check(
                AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &aggregateDeviceID),
                operation: "AudioHardwareCreateAggregateDevice(\(processObjectID))"
            )

            // Verify the aggregate's actual virtual IO formats, never the DAC's
            // physical representation. HAL may interleave a planar tap.
            let ins = StreamShape.streams(aggregateDeviceID,scope:kAudioObjectPropertyScopeInput)
            let outs = StreamShape.streams(aggregateDeviceID,scope:kAudioObjectPropertyScopeOutput)
            guard outs.count == 1, let last = ins.last, let first = outs.first,
                  let src = StreamShape.virtual(last), let dst = StreamShape.virtual(first),
                  src.usable, dst.usable, dst.channels == stream?.channels else {
                throw AudioHardwareError(operation:"Missing or ambiguous aggregate layout",status:kAudioHardwareUnsupportedOperationError)
            }
            guard src.rate == dst.rate,
                  dst.rate == stream?.rate, src.channels == tap.channels,
                  (!native || (src.channels == dst.channels && dst.rate == tap.rate)) else {
                throw AudioHardwareError(operation:"Aggregate mismatch tap=\(tap.rate)/\(tap.channels) input=\(src.rate)/\(src.channels) output=\(dst.rate)/\(dst.channels)",status:kAudioHardwareUnsupportedOperationError)
            }
            inputShape = src
            sinkShape = dst
            rampCoefficient = 1 - exp(-1 / (Float(dst.rate) * 0.030))
            let queue = DispatchQueue(label: "local.unduck.direct.process.\(processObjectID)", qos: .userInitiated)
            let block: AudioDeviceIOBlock = { [weak self] _, inputData, _, outputData, _ in
                self?.render(inputData: inputData, outputData: outputData)
            }
            try AudioHardwareError.check(
                AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateDeviceID, queue, block),
                operation: "AudioDeviceCreateIOProcIDWithBlock(\(processObjectID))"
            )
            guard SystemVolume.defaultOutputDevice() == outputDeviceID,
                  SystemVolume.uid(of:outputDeviceID) == outputDeviceUID,
                  stream == DeviceStream.read(outputDeviceID),
                  OutputTargets.matches(OutputTargets.read(processObjectID),device:outputDeviceID) else {
                throw AudioHardwareError(operation:"Output moved before audio start",status:kAudioHardwareBadDeviceError)
            }
            try AudioHardwareError.check(
                AudioDeviceStart(aggregateDeviceID, ioProcID),
                operation: "AudioDeviceStart(\(processObjectID))"
            )
            _ = progress.stalled(blocks:0,now:ProcessInfo.processInfo.systemUptime)
            isStarted = true
            log.notice("Opened \(self.stats.summary,privacy:.public) inPlanar=\(src.planar,privacy:.public) outPlanar=\(dst.planar,privacy:.public)")
        } catch {
            destroyResources()
            throw error
        }
    }

    func stop() throws {
        if let error = destroyResources() { throw error }
    }

    /// A Core Audio object that has already gone away is a *successful* cleanup,
    /// not a failure. When an app exits, its process object disappears before we
    /// get to tear its pipeline down, and reporting that as an error made
    /// `reconcileAudioState` log a scary "tap refresh failed" and schedule a
    /// pointless rebuild retry — extra churn for something that already worked.
    private static func cleanupError(_ status: OSStatus, operation: String) -> Error? {
        guard status != noErr, status != kAudioHardwareBadObjectError else { return nil }
        return AudioHardwareError(operation: operation, status: status)
    }

    @discardableResult
    private func destroyResources() -> Error? {
        var firstError: Error?

        func record(_ status: OSStatus, _ operation: String) {
            guard let error = Self.cleanupError(status, operation: operation) else { return }
            if firstError == nil { firstError = error }
        }

        if isStarted, aggregateDeviceID != kAudioObjectUnknown {
            record(AudioDeviceStop(aggregateDeviceID, ioProcID), "AudioDeviceStop")
            isStarted = false
        }
        if let ioProcID, aggregateDeviceID != kAudioObjectUnknown {
            record(AudioDeviceDestroyIOProcID(aggregateDeviceID, ioProcID), "AudioDeviceDestroyIOProcID")
        }
        ioProcID = nil
        if aggregateDeviceID != kAudioObjectUnknown {
            record(
                AudioHardwareDestroyAggregateDevice(aggregateDeviceID),
                "AudioHardwareDestroyAggregateDevice"
            )
            aggregateDeviceID = kAudioObjectUnknown
        }
        if #available(macOS 14.2, *), tapID != kAudioObjectUnknown {
            record(AudioHardwareDestroyProcessTap(tapID), "AudioHardwareDestroyProcessTap")
            tapID = kAudioObjectUnknown
        }
        tapDescription = nil
        return firstError
    }

    /// RT-safe render path. With one tap per aggregate there is no process-index
    /// lookup: the trailing input buffers are this process and map directly onto
    /// the aggregate's output buffers.
    private func render(
        inputData: UnsafePointer<AudioBufferList>?,
        outputData: UnsafeMutablePointer<AudioBufferList>?
    ) {
        guard let outputData else { return }
        let outputs = UnsafeMutableAudioBufferListPointer(outputData)
        for output in outputs where output.mData != nil {
            memset(output.mData!, 0, Int(output.mDataByteSize))
        }
        guard let inputData, let src = inputShape, let dst = sinkShape else {
            _ = faults.wrappingAdd(1,ordering:.relaxed)
            _ = consecutive.wrappingAdd(1,ordering:.relaxed)
            return
        }
        let inputs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating:inputData))
        var peak: Float = 0
        let result = PCMTransfer.run(input:inputs,output:outputs,
            channels:src.channels,outputChannels:dst.channels,planar:src.planar,
            mayCopy:src == dst && captureRate == dst.rate,
            verify:verifyCopies && copied.load(ordering:.relaxed) < 128,
            gain:&currentGainStorage.pointee,target:isMuted ? 0 : gain,
            smoothing:rampCoefficient,peak:&peak)
        switch result {
        case .copied: _ = copied.wrappingAdd(1,ordering:.relaxed)
        case .processed: _ = processed.wrappingAdd(1,ordering:.relaxed)
        case .mismatch:
            _ = faults.wrappingAdd(1,ordering:.relaxed)
            _ = consecutive.wrappingAdd(1,ordering:.relaxed)
            return
        case .copyError:
            _ = copyErrors.wrappingAdd(1,ordering:.relaxed)
            return
        }
        lastWasCopy.store(result == .copied,ordering:.relaxed)
        consecutive.store(0,ordering:.relaxed)
        peakValue.store(peak,ordering:.relaxed)
    }
}
