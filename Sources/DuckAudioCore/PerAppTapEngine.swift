import CoreAudio
import Dispatch
import Synchronization
import Foundation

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

    public init() {}
    deinit { try? stop() }

    public func start() throws {
        guard #available(macOS 14.2, *) else { throw Phase0Error.unsupportedOS }
        startUnduckTimer()
    }

    public func stop() throws {
        inCall = false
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
    public func rebuild(inCall: Bool, gains: ([TappedApp]) -> [AudioObjectID: Float]) throws {
        self.inCall = inCall
        guard #available(macOS 14.2, *) else { return }

        let output = try AudioDeviceProbe.defaultOutputDeviceInfo()
        guard let outputUID = output.uid else { throw ReplayProbeError.missingOutputDeviceUID }
        if !inCall || outputDeviceID != output.id { releaseProtection() }
        let idChanged = outputDeviceID != output.id
        outputDeviceID = output.id

        let me = (try? AudioProcessProbe.currentProcessObjectID()) ?? kAudioObjectUnknown
        // One scan answers both "who is playing" and "who still exists at all",
        // instead of paying for two separate process enumerations.
        //
        // A failed read must not be mistaken for "every app stopped playing" —
        // that would tear down every healthy pipeline over a transient HAL
        // hiccup. Keep what we have and wait for the next poll instead.
        let allProcesses = try AudioProcessProbe.allProcesses()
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
        let desiredProcesses = prioritized.filter { selected[$0.objectID] != nil }
        let desiredIDs = Set(desiredProcesses.map(\.objectID))

        let deviceChanged = idChanged || self.outputDeviceUID != outputUID
        self.outputDeviceUID = outputUID

        let existing = lock.withLock { pipelines }
        let removedIDs = deviceChanged ? Set(existing.keys) : Set(existing.keys).subtracting(desiredIDs)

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

            let pipeline = ProcessTapPipeline(
                processObjectID: process.objectID,
                outputDeviceID: output.id,
                outputDeviceUID: outputUID,
                sampleRate: output.nominalSampleRate ?? 48_000,
                initialGain: level
            )
            do {
                try pipeline.start()
                lock.withLock { pipelines[process.objectID] = pipeline }
            } catch {
                fputs("[engine] tap creation failed for process \(process.objectID): \(error)\n", stderr)
                if firstError == nil { firstError = error }
            }
        }


        applyUnduck()
        if let firstError { throw firstError }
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
        guard inCall else { return }
        if protectedDevice == nil, !activeIDs.isEmpty,
           Self.audioDeviceDuck?(outputDeviceID, 0.999, nil, 0) == noErr {
            protectedDevice = outputDeviceID
        }
        let aggregateIDs = lock.withLock { pipelines.values.map(\.aggregateDeviceID) }
        if protectedDevice == nil { writeDuckProperty(outputDeviceID) }
        for aggregateID in aggregateIDs { writeDuckProperty(aggregateID) }
    }

    private func writeDuckProperty(_ deviceID: AudioObjectID) {
        guard deviceID != kAudioObjectUnknown else { return }
        for scope in [kAudioDevicePropertyScopeOutput, kAudioObjectPropertyScopeGlobal] {
            var address = CoreAudioProperty.address(FourCC.make("duck"), scope: scope)
            guard AudioObjectHasProperty(deviceID, &address) else { continue }
            var settable: DarwinBoolean = false
            guard AudioObjectIsPropertySettable(deviceID, &address, &settable) == noErr,
                  settable.boolValue else { continue }
            var values: [Float32] = [1.0, 0.0, 0.0, 0.0]
            let size = UInt32(MemoryLayout<Float32>.stride * values.count)
            _ = values.withUnsafeMutableBufferPointer {
                AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, $0.baseAddress!)
            }
        }
    }

    private func startUnduckTimer() {
        let timer = DispatchSource.makeTimerSource(queue: .main)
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
    private let rampCoefficient: Float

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
        sampleRate: Float64,
        initialGain: Float
    ) {
        self.processObjectID = processObjectID
        self.outputDeviceID = outputDeviceID
        self.outputDeviceUID = outputDeviceUID
        self.rampCoefficient = 1 - exp(-1 / (Float(max(sampleRate, 1)) * 0.030))
        gain = initialGain
        currentGainStorage.initialize(to: initialGain)
    }

    deinit {
        try? stop()
        currentGainStorage.deinitialize(count: 1); currentGainStorage.deallocate()
    }

    func start() throws {
        guard #available(macOS 14.2, *) else { throw Phase0Error.unsupportedOS }

        let description = CATapDescription(stereoMixdownOfProcesses: [processObjectID])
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

            let aggregateDescription: [String: Any] = [
                kAudioAggregateDeviceUIDKey: "local.unduck.direct.process.\(UUID().uuidString)",
                kAudioAggregateDeviceNameKey: "Unduck Direct \(processObjectID)",
                kAudioAggregateDeviceIsPrivateKey: 1,
                kAudioAggregateDeviceIsStackedKey: 1,
                kAudioAggregateDeviceTapListKey: [[
                    kAudioSubTapUIDKey: description.uuid.uuidString,
                    kAudioSubTapDriftCompensationKey: 1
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

            let queue = DispatchQueue(label: "local.unduck.direct.process.\(processObjectID)", qos: .userInitiated)
            let block: AudioDeviceIOBlock = { [weak self] _, inputData, _, outputData, _ in
                self?.render(inputData: inputData, outputData: outputData)
            }
            try AudioHardwareError.check(
                AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateDeviceID, queue, block),
                operation: "AudioDeviceCreateIOProcIDWithBlock(\(processObjectID))"
            )
            try AudioHardwareError.check(
                AudioDeviceStart(aggregateDeviceID, ioProcID),
                operation: "AudioDeviceStart(\(processObjectID))"
            )
            isStarted = true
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
        guard let inputData else { peakValue.store(0, ordering: .relaxed); return }

        let inputs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
        guard !inputs.isEmpty, !outputs.isEmpty else { peakValue.store(0, ordering: .relaxed); return }

        let targetGain = isMuted ? 0 : gain
        var currentGain = currentGainStorage.pointee
        var peak: Float = 0

        for outputIndex in outputs.indices {
            guard let inputIndex = PerAppBufferRouting.inputIndex(
                inputBufferCount: inputs.count,
                outputBufferCount: outputs.count,
                outputIndex: outputIndex
            ),
                  let inputRaw = inputs[inputIndex].mData,
                  let outputRaw = outputs[outputIndex].mData else { continue }

            let input = inputs[inputIndex]
            let output = outputs[outputIndex]
            let inputChannels = max(1, Int(input.mNumberChannels))
            let outputChannels = max(1, Int(output.mNumberChannels))
            let inputSamples = Int(input.mDataByteSize) / MemoryLayout<Float>.stride
            let outputSamples = Int(output.mDataByteSize) / MemoryLayout<Float>.stride
            let frames = min(inputSamples / inputChannels, outputSamples / outputChannels)
            guard frames > 0 else { continue }

            let inputPointer = inputRaw.assumingMemoryBound(to: Float.self)
            let outputPointer = outputRaw.assumingMemoryBound(to: Float.self)
            for frame in 0..<frames {
                currentGain = abs(targetGain - currentGain) < 0.00015 ? targetGain : currentGain + (targetGain - currentGain) * rampCoefficient
                let inputBase = frame * inputChannels
                let outputBase = frame * outputChannels
                for channel in 0..<outputChannels {
                    let sourceChannel: Int
                    if inputChannels == 1 { sourceChannel = 0 }
                    else { sourceChannel = min(channel, inputChannels - 1) }
                    let source = inputPointer[inputBase + sourceChannel]
                    if abs(source) > peak { peak = abs(source) }
                    outputPointer[outputBase + channel] = DirectRoute.sample(source, gain: currentGain)
                }
            }
        }

        currentGainStorage.pointee = currentGain
        peakValue.store(peak, ordering: .relaxed)
    }
}
