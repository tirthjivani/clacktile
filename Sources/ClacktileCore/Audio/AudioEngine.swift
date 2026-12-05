// AudioEngine: CoreAudio output (AUHAL) + the C mixer + the keystroke trigger path.
//
// Threads and what each one may touch:
//
//  * Main thread - everything except trigger(): setup, start/stop, device
//    changes, pack loading, bank retirement.
//  * Event-tap thread - trigger(..., queue: KC_QUEUE_INPUT). Takes one
//    uncontended os_unfair_lock for a few dozen nanoseconds, does a table
//    lookup and some float math, pushes into a wait-free ring. No allocation,
//    no ARC traffic, no ObjC, no logging.
//  * CoreAudio I/O thread - clacktileRender(), a C-convention function whose
//    refCon is a manually allocated POD context (mixer pointer + scratch
//    buffer), never a Swift object, so the real-time thread never enters the
//    Swift runtime. It only calls kc_mixer_render().
//
// Memory: every allocation the steady state needs happens in init or in
// load(). Typing allocates nothing, so the footprint stays flat.

import AppKit          // NSWorkspace.didWakeNotification only
import AudioToolbox
import CoreAudio
import Foundation
import ClacktileDSP
import os

// MARK: - Public types

public struct LatencyReport: Sendable {
    public let deviceName: String
    public let isBluetooth: Bool
    public let sampleRate: Double
    public let bufferFrames: UInt32
    public let deviceLatencyFrames: UInt32
    public let safetyOffsetFrames: UInt32
    public let streamLatencyFrames: UInt32

    public init(deviceName: String, isBluetooth: Bool, sampleRate: Double, bufferFrames: UInt32,
                deviceLatencyFrames: UInt32, safetyOffsetFrames: UInt32, streamLatencyFrames: UInt32) {
        self.deviceName = deviceName
        self.isBluetooth = isBluetooth
        self.sampleRate = sampleRate
        self.bufferFrames = bufferFrames
        self.deviceLatencyFrames = deviceLatencyFrames
        self.safetyOffsetFrames = safetyOffsetFrames
        self.streamLatencyFrames = streamLatencyFrames
    }

    /// Worst case from key event to sound leaving the device: up to one buffer
    /// waiting for the next I/O cycle, one buffer being played, then the
    /// device's own latency, safety offset and stream latency. (Bluetooth
    /// codec/radio delay is not reported by the HAL and comes on top.)
    public var totalMilliseconds: Double {
        guard sampleRate > 0 else { return 0 }
        let frames = 2.0 * Double(bufferFrames) + Double(deviceLatencyFrames)
            + Double(safetyOffsetFrames) + Double(streamLatencyFrames)
        return frames / sampleRate * 1000.0
    }
}

public enum AudioEngineError: Error, LocalizedError {
    case noOutputDevice
    case coreAudio(operation: String, status: OSStatus)

    public var errorDescription: String? {
        switch self {
        case .noOutputDevice:
            return "No audio output device is available."
        case let .coreAudio(operation, status):
            return "Audio output failed (\(operation), error \(status))."
        }
    }
}

// MARK: - Real-time render callback

/// Largest slice handed to kc_mixer_render in one call, and the size of the
/// mono scratch buffer. AUHAL's MaximumFramesPerSlice is set to this, but a
/// device may still deliver larger slices; the callback then renders in chunks.
private let kMaxSliceFrames: UInt32 = 4096

/// POD context for the render callback. Manually allocated so its address is
/// stable and reading it involves no Swift object (no retain/release).
private struct RenderContext {
    var mixer: OpaquePointer
    /// kMaxSliceFrames floats; the right channel when the bus is mono.
    var scratch: UnsafeMutablePointer<Float>
}

/// AURenderCallback. Runs on the CoreAudio I/O thread: no allocation, no
/// locks, no Swift objects. UnsafeMutableAudioBufferListPointer is a plain
/// struct around the raw pointer, so indexing it allocates nothing.
private func clacktileRender(_ refCon: UnsafeMutableRawPointer,
                            _ ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                            _ inTimeStamp: UnsafePointer<AudioTimeStamp>,
                            _ inBusNumber: UInt32,
                            _ inNumberFrames: UInt32,
                            _ ioData: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
    guard let ioData else { return noErr }
    let ctx = refCon.assumingMemoryBound(to: RenderContext.self)
    let mixer = ctx.pointee.mixer
    let buffers = UnsafeMutableAudioBufferListPointer(ioData)
    let bufferCount = buffers.count
    guard bufferCount > 0 else { return noErr }

    // Never write past what CoreAudio actually gave us.
    let floatSize = UInt32(MemoryLayout<Float>.size)
    var frames = inNumberFrames
    for i in 0..<min(bufferCount, 2) {
        frames = min(frames, buffers[i].mDataByteSize / floatSize)
    }
    guard let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
          buffers[0].mNumberChannels == 1 else {
        // Not the non-interleaved format we configured: output silence
        // rather than guess at a layout.
        for i in 0..<bufferCount {
            if let p = buffers[i].mData { memset(p, 0, Int(buffers[i].mDataByteSize)) }
        }
        return noErr
    }

    if bufferCount >= 2, let right = buffers[1].mData?.assumingMemoryBound(to: Float.self) {
        var done: UInt32 = 0
        while done < frames {
            let n = min(frames - done, kMaxSliceFrames)
            kc_mixer_render(mixer, left + Int(done), right + Int(done), n)
            done += n
        }
        // Extra channels (only if CoreAudio ever hands us more than we asked for).
        if bufferCount > 2 {
            for i in 2..<bufferCount {
                if let p = buffers[i].mData { memset(p, 0, Int(buffers[i].mDataByteSize)) }
            }
        }
    } else {
        // Mono bus: render the right channel into scratch and fold down.
        // 0.7071 keeps a centre-panned key (equal-power, 0.707 per side) at
        // its original level.
        let scratch = ctx.pointee.scratch
        var done: UInt32 = 0
        while done < frames {
            let n = min(frames - done, kMaxSliceFrames)
            let l = left + Int(done)
            kc_mixer_render(mixer, l, scratch, n)
            for i in 0..<Int(n) { l[i] = (l[i] + scratch[i]) * 0.70710678 }
            done += n
        }
    }
    return noErr
}

private let log = Logger(subsystem: "Clacktile", category: "AudioEngine")

// MARK: - Engine

/// See the file header for the threading model. Marked @unchecked Sendable
/// because trigger() is deliberately callable from the event-tap thread; all
/// state it reads is behind `lock` or owned per queue.
public final class AudioEngine: @unchecked Sendable {

    // MARK: State shared with the trigger path (guarded by `lock`)

    /// Everything trigger() needs, copied out under the lock in one go.
    /// Plain old data (raw pointers, floats, bools) so copying it is just a
    /// memcpy - no retain/release on the tap thread.
    private struct HotState {
        var table: UnsafePointer<LookupEntry>?
        var indices: UnsafePointer<UInt32>?
        var voicing: Voicing
        /// True while the audio unit is (about to be) rendering. Triggers
        /// pushed while false would sit in the ring and burst out on restart.
        var rendering: Bool
        /// Low 32 bits of the generation of the bank `table`/`indices` belong
        /// to; every trigger carries it so the mixer never pairs an index with
        /// a different bank (see kc_trigger.generation).
        var generation: UInt32
    }

    private let lock: os_unfair_lock_t
    private let hot: UnsafeMutablePointer<HotState>

    // MARK: Per-queue state (each element touched only by its queue's thread)

    /// xorshift32 state, one per kc_queue_id.
    private let rngState: UnsafeMutablePointer<UInt32>
    /// Last variant chosen per (queue, slot), to avoid immediate repeats.
    /// Indexed queue * SoundBank.maxSlots + slot. Survives bank swaps on
    /// purpose: a stale value only means one repeat is not avoided.
    private let lastVariant: UnsafeMutablePointer<UInt16>

    // MARK: Main-thread state

    private let mixer: OpaquePointer
    private let renderContext: UnsafeMutablePointer<RenderContext>

    private var unit: AudioUnit?
    /// Device the AUHAL is currently configured for (unknown = needs configuring).
    private var configuredDevice = AudioObjectID(kAudioObjectUnknown)
    private var configuredRate: Double = 0
    private var deviceID = AudioObjectID(kAudioObjectUnknown)
    private var currentRate: Double = 48_000
    private var lastKnownBufferFrames: UInt32 = 0

    /// User intent: start() called and stop() not. The unit itself may be
    /// down temporarily (device switch, no device).
    private var wantsRunning = false
    private var unitRunning = false
    /// Bench/test mode: the caller renders the mixer itself (no audio unit).
    private var offlineRendering = false

    private var currentBank: SoundBank?
    private var currentGeneration: UInt64 = 0
    private var retiring: [(bank: SoundBank, generation: UInt64)] = []
    private var retireTimer: DispatchSourceTimer?

    private var defaultDeviceListener: AudioObjectPropertyListenerBlock?
    private var deviceListeners: [(selector: AudioObjectPropertySelector,
                                   block: AudioObjectPropertyListenerBlock)] = []
    private var listenedDevice = AudioObjectID(kAudioObjectUnknown)
    private var wakeObserver: NSObjectProtocol?

    // MARK: Public API

    /// Current device nominal rate (48000 if unknown).
    public var sampleRate: Double { currentRate }

    /// Main thread. Called when the output rate changes (new default device or
    /// the device's own rate changed). The engine keeps playing the old bank
    /// (slightly off pitch) until the app re-renders and calls load(_:).
    public var onFormatChange: ((Double) -> Void)?

    /// Requested I/O buffer size in frames (default 64). Applied live, clamped
    /// to the device's supported range; the stored value is the request, so a
    /// later device with a wider range gets what the user asked for.
    public var preferredBufferFrames: UInt32 = 64 {
        didSet {
            if preferredBufferFrames == 0 { preferredBufferFrames = 64 }
            applyBufferSize()
        }
    }

    /// 0...1, mapped to a squared taper with headroom: gain = 1.25 * v^2
    /// (+1.9 dB at 1.0, -4.3 dB at 0.7, -10 dB at 0.4). The cubic taper this
    /// replaced left the middle of the slider far too quiet.
    public var masterVolume: Float = 0.7 {
        didSet { kc_mixer_set_master_gain(mixer, Self.gain(forVolume: masterVolume)) }
    }

    public static func gain(forVolume volume: Float) -> Float {
        let v = min(max(volume.isFinite ? volume : 0, 0), 1)
        return 1.25 * v * v
    }

    public var isRunning: Bool { wantsRunning }
    public private(set) var loadedSetID: String?

    public init() {
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
        hot = .allocate(capacity: 1)
        hot.initialize(to: HotState(table: nil, indices: nil, voicing: Voicing(), rendering: false,
                                     generation: 0))

        let queues = Int(KC_QUEUE_COUNT.rawValue)
        rngState = .allocate(capacity: queues)
        for q in 0..<queues { (rngState + q).initialize(to: UInt32.random(in: 1...UInt32.max)) }
        lastVariant = .allocate(capacity: queues * SoundBank.maxSlots)
        lastVariant.initialize(repeating: UInt16.max, count: queues * SoundBank.maxSlots)

        if let dev = OutputDevice.defaultOutputDeviceID() {
            deviceID = dev
            currentRate = OutputDevice.nominalSampleRate(dev) ?? 48_000
        }
        guard let m = kc_mixer_create(48, 256, currentRate) else {
            fatalError("kc_mixer_create failed (out of memory)")
        }
        mixer = m
        let scratch = UnsafeMutablePointer<Float>.allocate(capacity: Int(kMaxSliceFrames))
        scratch.initialize(repeating: 0, count: Int(kMaxSliceFrames))
        renderContext = .allocate(capacity: 1)
        renderContext.initialize(to: RenderContext(mixer: m, scratch: scratch))

        kc_mixer_set_master_gain(mixer, Self.gain(forVolume: masterVolume))

        installSystemListener()
        if deviceID != kAudioObjectUnknown { installDeviceListeners(deviceID) }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.handleWake()
        }
    }

    deinit {
        retireTimer?.cancel()
        retireTimer = nil
        stopUnit()
        if let o = wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(o) }
        removeDeviceListeners()
        removeSystemListener()
        if let u = unit {
            AudioUnitUninitialize(u)
            AudioComponentInstanceDispose(u)
            unit = nil
        }
        // The AU is gone, so no thread can read the mixer or any bank now.
        kc_mixer_destroy(mixer)
        currentBank = nil
        retiring.removeAll()
        renderContext.pointee.scratch.deallocate()
        renderContext.deallocate()
        lastVariant.deallocate()
        rngState.deallocate()
        hot.deallocate()
        lock.deallocate()
    }

    public func setVoicing(_ v: Voicing) {
        os_unfair_lock_lock(lock)
        hot.pointee.voicing = v
        os_unfair_lock_unlock(lock)
    }

    /// Main thread. Starts continuous output on the default device. The unit
    /// keeps running while sounds are enabled: starting it per keystroke would
    /// cost tens of milliseconds.
    public func start() throws {
        dispatchPrecondition(condition: .onQueue(.main))
        precondition(!offlineRendering, "AudioEngine.start() during offline rendering")
        if wantsRunning && unitRunning { return }
        wantsRunning = true
        do {
            try startUnit()
        } catch {
            wantsRunning = false
            throw error
        }
    }

    /// Main thread.
    public func stop() {
        dispatchPrecondition(condition: .onQueue(.main))
        wantsRunning = false
        stopUnit()
    }

    /// Main thread. Copies `set` into fixed memory (resampling if its rate is
    /// not the device rate), publishes it to the mixer and the trigger path,
    /// and frees the previous bank once the render thread has let go of it.
    public func load(_ set: SoundSet) {
        dispatchPrecondition(condition: .onQueue(.main))
        let bank = SoundBank(set: set, targetRate: currentRate)

        // Publish to the mixer and to the tap thread in one critical section,
        // so after unlock no tap-thread lookup can see the old table.
        os_unfair_lock_lock(lock)
        let generation = kc_mixer_set_bank(mixer, bank.bank)
        hot.pointee.table = UnsafePointer(bank.table)
        hot.pointee.indices = UnsafePointer(bank.indices)
        hot.pointee.generation = UInt32(truncatingIfNeeded: generation)
        os_unfair_lock_unlock(lock)

        if let old = currentBank { retiring.append((old, currentGeneration)) }
        currentBank = bank
        currentGeneration = generation
        loadedSetID = set.id
        reapRetiredBanks()
    }

    /// HOT PATH - event-tap thread (KC_QUEUE_INPUT) or main thread (KC_QUEUE_UI).
    /// No allocation, no retain/release, one short uncontended lock.
    public func trigger(keyCode: UInt16, direction: KeyDirection, queue: kc_queue_id) {
        let q = Int(queue.rawValue)
        guard q < Int(KC_QUEUE_COUNT.rawValue) else { return }
        let row = keyCode < 128 ? Int(keyCode) : SoundBank.keyRows - 1
        let tableIndex = row * KeyDirection.count + direction.rawValue

        // The table and index list belong to the current SoundBank. Reading
        // them inside the lock is what makes freeing an old bank safe: load()
        // swaps the pointers under the same lock, and a bank is only freed
        // after that swap.
        os_unfair_lock_lock(lock)
        let state = hot.pointee
        guard state.rendering, let table = state.table, let indices = state.indices else {
            os_unfair_lock_unlock(lock)
            return
        }
        let entry = table[tableIndex]
        let count = Int(entry.count)
        if count == 0 || (direction == .up && !state.voicing.keyUpSounds) {
            os_unfair_lock_unlock(lock)
            return
        }
        let variant = pickVariant(queue: q, slot: Int(entry.slot), count: count)
        let sampleIndex = indices[Int(entry.start) + variant]

        let v = state.voicing
        // Volume jitter: uniform in ±2.5 dB × volumeVariation.
        let db = (randomUnit(q) * 2 - 1) * 2.5 * clamp01(v.volumeVariation)
        let gain = exp2f(db * 0.166_096_4)          // 10^(dB/20) = 2^(dB · log2(10)/20)
        // Pitch jitter: triangular in ±4% × pitchVariation (clusters near the
        // original pitch, occasional larger deviations - like real switches).
        let tri = randomUnit(q) + randomUnit(q) - 1
        let rate = 1 + tri * 0.04 * clamp01(v.pitchVariation)
        let pan = (entry.x * 2 - 1) * clamp01(v.stereoWidth)

        // The push stays inside the lock (it is a few wait-free stores): once
        // setHotRendering(false) returns, no trigger can reach the ring any
        // more, so nothing stale can be queued behind a stop. The lock only
        // orders this push before or after load()'s publish; it cannot stop
        // the render thread from draining an older push after it adopted the
        // newer bank. The generation tag is what keeps index and bank paired:
        // the mixer drops a trigger resolved against an older bank.
        _ = kc_mixer_push(mixer, queue, kc_trigger(sample_index: sampleIndex, gain: gain,
                                                   pan: pan, rate: rate,
                                                   generation: state.generation))
        os_unfair_lock_unlock(lock)
    }

    public func latencyReport() -> LatencyReport {
        let dev = deviceID
        guard dev != kAudioObjectUnknown else {
            return LatencyReport(deviceName: "No output device", isBluetooth: false,
                                 sampleRate: currentRate, bufferFrames: lastKnownBufferFrames,
                                 deviceLatencyFrames: 0, safetyOffsetFrames: 0, streamLatencyFrames: 0)
        }
        let frames = OutputDevice.bufferFrameSize(dev) ?? lastKnownBufferFrames
        return LatencyReport(deviceName: OutputDevice.name(dev),
                             isBluetooth: OutputDevice.isBluetooth(dev),
                             sampleRate: OutputDevice.nominalSampleRate(dev) ?? currentRate,
                             bufferFrames: frames,
                             deviceLatencyFrames: OutputDevice.deviceLatency(dev),
                             safetyOffsetFrames: OutputDevice.safetyOffset(dev),
                             streamLatencyFrames: OutputDevice.streamLatency(dev))
    }

    public func stats() -> kc_mixer_stats {
        kc_mixer_get_stats(mixer)
    }

    // MARK: - Offline rendering (benchmarks and self-tests)
    //
    // Lets a headless tool drive the real trigger path, bank publication and
    // retirement without an audio device: the caller plays the part of the
    // CoreAudio render thread. Not used by the app.

    /// Main thread. Puts the engine into offline mode: trigger() feeds the
    /// mixer and `renderOffline` consumes it. Returns false if the audio unit
    /// is running.
    @discardableResult
    public func beginOfflineRendering() -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !unitRunning, !wantsRunning else { return false }
        if offlineRendering { return true }
        offlineRendering = true
        kc_mixer_set_rendering(mixer, true)
        setHotRendering(true)
        return true
    }

    /// Renders `frames` of stereo output with the engine's own mixer. Only
    /// valid between beginOfflineRendering() and endOfflineRendering(), and
    /// only from one thread at a time (it stands in for the I/O thread).
    public func renderOffline(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>,
                              frames: UInt32) {
        guard offlineRendering else { return }
        kc_mixer_render(mixer, left, right, frames)
    }

    /// Main thread. Leaves offline mode and frees every retired bank.
    public func endOfflineRendering() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard offlineRendering else { return }
        setHotRendering(false)
        kc_mixer_set_rendering(mixer, false)
        offlineRendering = false
        reapRetiredBanks()
    }

    /// Main thread. Frees retired banks now and returns how many banks are
    /// still waiting for the render thread to let go of them. In offline mode
    /// nothing polls automatically; call this after rendering.
    @discardableResult
    public func collectRetiredBanks() -> Int {
        dispatchPrecondition(condition: .onQueue(.main))
        reapRetiredBanks()
        return retiring.count
    }

    // MARK: - Trigger helpers (tap/main thread, per queue)

    @inline(__always)
    private func nextRandom(_ q: Int) -> UInt32 {
        var x = rngState[q]
        x ^= x << 13
        x ^= x >> 17
        x ^= x << 5
        rngState[q] = x
        return x
    }

    /// Uniform in [0, 1).
    @inline(__always)
    private func randomUnit(_ q: Int) -> Float {
        Float(nextRandom(q) >> 8) * (1.0 / 16_777_216.0)
    }

    /// Uniform choice among `count` variants, never the one this queue played
    /// last for this slot (when there is a choice).
    @inline(__always)
    private func pickVariant(queue q: Int, slot: Int, count: Int) -> Int {
        guard count > 1 else { return 0 }
        let memo = lastVariant + (q * SoundBank.maxSlots + slot)
        let last = Int(memo.pointee)
        var v: Int
        if last < count {
            v = Int(nextRandom(q) % UInt32(count - 1))
            if v >= last { v += 1 }
        } else {
            v = Int(nextRandom(q) % UInt32(count))
        }
        memo.pointee = UInt16(v)
        return v
    }

    @inline(__always)
    private func clamp01(_ x: Float) -> Float { min(max(x, 0), 1) }

    // MARK: - Audio unit lifecycle (main thread)

    private func check(_ status: OSStatus, _ operation: String) throws {
        if status != noErr { throw AudioEngineError.coreAudio(operation: operation, status: status) }
    }

    private func createUnit() throws -> AudioUnit {
        if let u = unit { return u }
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output,
                                             componentSubType: kAudioUnitSubType_HALOutput,
                                             componentManufacturer: kAudioUnitManufacturer_Apple,
                                             componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &desc) else {
            throw AudioEngineError.coreAudio(operation: "find HAL output unit", status: -1)
        }
        var instance: AudioComponentInstance?
        try check(AudioComponentInstanceNew(component, &instance), "create HAL output unit")
        guard let u = instance else {
            throw AudioEngineError.coreAudio(operation: "create HAL output unit", status: -1)
        }
        do {
            var one: UInt32 = 1, zero: UInt32 = 0
            let u32 = UInt32(MemoryLayout<UInt32>.size)
            try check(AudioUnitSetProperty(u, kAudioOutputUnitProperty_EnableIO,
                                           kAudioUnitScope_Output, 0, &one, u32), "enable output")
            try check(AudioUnitSetProperty(u, kAudioOutputUnitProperty_EnableIO,
                                           kAudioUnitScope_Input, 1, &zero, u32), "disable input")
            var maxFrames = kMaxSliceFrames
            try check(AudioUnitSetProperty(u, kAudioUnitProperty_MaximumFramesPerSlice,
                                           kAudioUnitScope_Global, 0, &maxFrames, u32),
                      "set maximum frames per slice")
            var callback = AURenderCallbackStruct(inputProc: clacktileRender,
                                                  inputProcRefCon: UnsafeMutableRawPointer(renderContext))
            try check(AudioUnitSetProperty(u, kAudioUnitProperty_SetRenderCallback,
                                           kAudioUnitScope_Input, 0, &callback,
                                           UInt32(MemoryLayout<AURenderCallbackStruct>.size)),
                      "set render callback")
        } catch {
            AudioComponentInstanceDispose(u)
            throw error
        }
        unit = u
        return u
    }

    /// Binds the (stopped) unit to `device` with a stereo Float32
    /// non-interleaved client format at the device's own nominal rate, so the
    /// AUHAL never inserts its sample-rate converter (which adds latency and
    /// CPU).
    private func configureUnit(_ u: AudioUnit, device: AudioObjectID, rate: Double) throws {
        if configuredDevice == device && configuredRate == rate { return }
        AudioUnitUninitialize(u)
        configuredDevice = AudioObjectID(kAudioObjectUnknown)

        var dev = device
        try check(AudioUnitSetProperty(u, kAudioOutputUnitProperty_CurrentDevice,
                                       kAudioUnitScope_Global, 0, &dev,
                                       UInt32(MemoryLayout<AudioObjectID>.size)), "select output device")
        var format = AudioStreamBasicDescription(
            mSampleRate: rate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        try check(AudioUnitSetProperty(u, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                                       &format, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)),
                  "set stream format")
        try check(AudioUnitInitialize(u), "initialize output unit")
        configuredDevice = device
        configuredRate = rate
    }

    private func startUnit() throws {
        if unitRunning { return }
        guard deviceID != kAudioObjectUnknown else { throw AudioEngineError.noOutputDevice }
        let u = try createUnit()
        try configureUnit(u, device: deviceID, rate: currentRate)
        // After AudioUnitInitialize: initialising may reset the device's
        // buffer size to the AUHAL default, so the preference goes on last.
        applyBufferSize()

        // Accept triggers from now on; any that land before the first render
        // cycle simply start at frame 0 of that cycle.
        kc_mixer_set_rendering(mixer, true)
        setHotRendering(true)
        let status = AudioOutputUnitStart(u)
        if status != noErr {
            setHotRendering(false)
            kc_mixer_set_rendering(mixer, false)
            throw AudioEngineError.coreAudio(operation: "start output", status: status)
        }
        unitRunning = true
        reapRetiredBanks()
    }

    private func stopUnit() {
        guard unitRunning, let u = unit else { return }
        setHotRendering(false)        // stop feeding the rings first
        AudioOutputUnitStop(u)        // synchronous: the render thread is idle after this
        kc_mixer_set_rendering(mixer, false)
        unitRunning = false
        // set_rendering(false) makes the mixer discard cut-off voices on
        // restart, and set_rendering(true) in startUnit discards any trigger
        // still queued from before the stop. (No kc_mixer_panic here: its
        // flag would be consumed by the first render after the restart and
        // also eat the first keystrokes typed after it.)
        reapRetiredBanks()
    }

    private func setHotRendering(_ on: Bool) {
        os_unfair_lock_lock(lock)
        hot.pointee.rendering = on
        os_unfair_lock_unlock(lock)
    }

    private func applyBufferSize() {
        guard deviceID != kAudioObjectUnknown else { return }
        if let actual = OutputDevice.setBufferFrameSize(deviceID, preferredBufferFrames) {
            lastKnownBufferFrames = actual
        }
    }

    // MARK: - Bank retirement (main thread)

    /// Frees every retiring bank the mixer no longer reads. Keeps a 5 ms
    /// main-queue timer alive only while something is still retiring AND the
    /// unit is rendering (only the render thread can advance retirement), so
    /// there is never an idle timer.
    private func reapRetiredBanks() {
        if !retiring.isEmpty {
            // Dropping the last reference runs SoundBank.deinit, which frees
            // the sample block, descriptors and tables.
            retiring.removeAll { kc_mixer_bank_retired(mixer, $0.generation) }
        }
        if retiring.isEmpty || !unitRunning {
            retireTimer?.cancel()
            retireTimer = nil
            return
        }
        guard retireTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .milliseconds(5), repeating: .milliseconds(5),
                       leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in self?.reapRetiredBanks() }
        retireTimer = timer
        timer.resume()
    }

    // MARK: - Device changes (main thread)

    private func installSystemListener() {
        var addr = OutputDevice.address(kAudioHardwarePropertyDefaultOutputDevice)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.rebind(to: OutputDevice.defaultOutputDeviceID())
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr,
                                               DispatchQueue.main, block) == noErr {
            defaultDeviceListener = block
        }
    }

    private func removeSystemListener() {
        guard let block = defaultDeviceListener else { return }
        var addr = OutputDevice.address(kAudioHardwarePropertyDefaultOutputDevice)
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr,
                                               DispatchQueue.main, block)
        defaultDeviceListener = nil
    }

    private func installDeviceListeners(_ device: AudioObjectID) {
        removeDeviceListeners()
        let handlers: [(AudioObjectPropertySelector, AudioObjectPropertyListenerBlock)] = [
            (kAudioDevicePropertyNominalSampleRate, { [weak self] _, _ in
                self?.handleDevicePropertyChange(device, rateChanged: true)
            }),
            (kAudioDevicePropertyDeviceIsAlive, { [weak self] _, _ in
                self?.handleDevicePropertyChange(device, rateChanged: false)
            }),
            (kAudioDevicePropertyBufferFrameSize, { [weak self] _, _ in
                guard let self, self.deviceID == device else { return }
                // Re-read for the latency report (another part of the system,
                // or a device reconfiguration, can change it under us).
                if let f = OutputDevice.bufferFrameSize(device) { self.lastKnownBufferFrames = f }
            }),
        ]
        for (selector, block) in handlers {
            var addr = OutputDevice.address(selector)
            if AudioObjectAddPropertyListenerBlock(device, &addr, DispatchQueue.main, block) == noErr {
                // Keep the exact block: removal matches on block identity.
                deviceListeners.append((selector, block))
            }
        }
        listenedDevice = device
    }

    private func removeDeviceListeners() {
        for (selector, block) in deviceListeners {
            var addr = OutputDevice.address(selector)
            AudioObjectRemovePropertyListenerBlock(listenedDevice, &addr, DispatchQueue.main, block)
        }
        deviceListeners.removeAll()
        listenedDevice = AudioObjectID(kAudioObjectUnknown)
    }

    private func handleDevicePropertyChange(_ device: AudioObjectID, rateChanged: Bool) {
        guard device == deviceID else { return }
        if rateChanged {
            rebind(to: device)
        } else if !OutputDevice.isAlive(device) {
            // The device vanished (unplugged). The system normally also
            // publishes a new default; take it if it is already there.
            let fallback = OutputDevice.defaultOutputDeviceID()
            rebind(to: fallback == device ? nil : fallback)
        }
    }

    private func handleWake() {
        guard wantsRunning else { return }
        // Some devices come back from sleep with a stalled I/O cycle or a new
        // configuration; a full stop/rebind/start is the reliable fix.
        rebind(to: OutputDevice.defaultOutputDeviceID(), force: true)
    }

    /// Stop, re-point at `device` (nil = no output available), re-apply the
    /// buffer size and restart if the user wants sound. Calls onFormatChange
    /// if the output rate changed.
    private func rebind(to device: AudioObjectID?, force: Bool = false) {
        let newDevice = device ?? AudioObjectID(kAudioObjectUnknown)
        let newRate = device.flatMap { OutputDevice.nominalSampleRate($0) } ?? currentRate
        if !force && newDevice == deviceID && newRate == currentRate
            && (unitRunning == (wantsRunning && newDevice != kAudioObjectUnknown)) {
            return   // spurious notification (e.g. re-selecting the same device)
        }
        let oldRate = currentRate

        stopUnit()
        if newDevice != listenedDevice {
            removeDeviceListeners()
            if newDevice != kAudioObjectUnknown { installDeviceListeners(newDevice) }
        }
        deviceID = newDevice
        currentRate = newRate
        // Force a full reconfigure on the next start (format, device binding).
        configuredDevice = AudioObjectID(kAudioObjectUnknown)
        kc_mixer_set_sample_rate(mixer, currentRate)   // not rendering: safe

        if wantsRunning && newDevice != kAudioObjectUnknown {
            do {
                try startUnit()
            } catch {
                log.error("restart after device change failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        if currentRate != oldRate { onFormatChange?(currentRate) }
    }
}
