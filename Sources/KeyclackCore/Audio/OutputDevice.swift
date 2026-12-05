// Thin, allocation-light wrappers over the CoreAudio HAL property API for the
// handful of output-device facts the engine needs: which device is the system
// default, what rate it runs at, how big its I/O buffer is, and how much
// latency it adds after our render callback returns.
//
// Everything here is called on the main thread (setup, device changes, the
// latency report). Nothing here is used on the event-tap or render threads.

import CoreAudio
import Foundation

enum OutputDevice {

    // MARK: - Generic property access

    @inline(__always)
    static func address(_ selector: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                        _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain)
        -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    /// Reads a fixed-size (plain old data) property. Returns nil if the object
    /// does not have it or the HAL reports an error.
    static func get<T>(_ object: AudioObjectID,
                       _ selector: AudioObjectPropertySelector,
                       scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                       initial: T) -> T? {
        var addr = address(selector, scope)
        guard AudioObjectHasProperty(object, &addr) else { return nil }
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &addr, 0, nil, &size, $0)
        }
        guard status == noErr, size == UInt32(MemoryLayout<T>.size) else { return nil }
        return value
    }

    @discardableResult
    static func set<T>(_ object: AudioObjectID,
                       _ selector: AudioObjectPropertySelector,
                       scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                       _ value: T) -> OSStatus {
        var addr = address(selector, scope)
        var v = value
        return withUnsafePointer(to: &v) {
            AudioObjectSetPropertyData(object, &addr, 0, nil, UInt32(MemoryLayout<T>.size), $0)
        }
    }

    // MARK: - Device facts

    /// The system default output device, or nil if there is none (e.g. every
    /// output has been unplugged / disabled).
    static func defaultOutputDeviceID() -> AudioObjectID? {
        guard let id = get(AudioObjectID(kAudioObjectSystemObject),
                           kAudioHardwarePropertyDefaultOutputDevice,
                           initial: AudioObjectID(kAudioObjectUnknown)),
              id != kAudioObjectUnknown else { return nil }
        return id
    }

    static func name(_ device: AudioObjectID) -> String {
        var addr = address(kAudioObjectPropertyName)
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &name) {
            AudioObjectGetPropertyData(device, &addr, 0, nil, &size, $0)
        }
        guard status == noErr, let cf = name?.takeRetainedValue() else { return "Unknown device" }
        return cf as String
    }

    static func transportType(_ device: AudioObjectID) -> UInt32 {
        get(device, kAudioDevicePropertyTransportType, initial: UInt32(0)) ?? 0
    }

    /// Bluetooth adds 100-200 ms of codec + radio latency that no buffer
    /// setting can remove; the UI warns about it.
    static func isBluetooth(_ device: AudioObjectID) -> Bool {
        let t = transportType(device)
        return t == kAudioDeviceTransportTypeBluetooth || t == kAudioDeviceTransportTypeBluetoothLE
    }

    static func isAlive(_ device: AudioObjectID) -> Bool {
        (get(device, kAudioDevicePropertyDeviceIsAlive, initial: UInt32(0)) ?? 0) != 0
    }

    static func nominalSampleRate(_ device: AudioObjectID) -> Double? {
        guard let r = get(device, kAudioDevicePropertyNominalSampleRate, initial: Float64(0)),
              r.isFinite, r >= 8_000, r <= 768_000 else { return nil }
        return r
    }

    static func bufferFrameSize(_ device: AudioObjectID) -> UInt32? {
        get(device, kAudioDevicePropertyBufferFrameSize, initial: UInt32(0))
    }

    static func bufferFrameSizeRange(_ device: AudioObjectID) -> ClosedRange<UInt32>? {
        guard let r = get(device, kAudioDevicePropertyBufferFrameSizeRange,
                          initial: AudioValueRange(mMinimum: 0, mMaximum: 0)),
              r.mMinimum >= 1, r.mMaximum >= r.mMinimum else { return nil }
        return UInt32(r.mMinimum)...UInt32(r.mMaximum)
    }

    /// Asks the device for `frames` (clamped to its supported range). The HAL
    /// gives each client process its own I/O size, so this does not disturb
    /// other apps. Returns the size the device actually reports afterwards.
    @discardableResult
    static func setBufferFrameSize(_ device: AudioObjectID, _ frames: UInt32) -> UInt32? {
        var target = max(frames, 1)
        if let range = bufferFrameSizeRange(device) {
            target = min(max(target, range.lowerBound), range.upperBound)
        }
        if bufferFrameSize(device) != target {
            set(device, kAudioDevicePropertyBufferFrameSize, target)
        }
        return bufferFrameSize(device)
    }

    /// Hardware/driver latency on the output side, in frames.
    static func deviceLatency(_ device: AudioObjectID) -> UInt32 {
        get(device, kAudioDevicePropertyLatency, scope: kAudioObjectPropertyScopeOutput,
            initial: UInt32(0)) ?? 0
    }

    /// How far ahead of the hardware the HAL writes, in frames.
    static func safetyOffset(_ device: AudioObjectID) -> UInt32 {
        get(device, kAudioDevicePropertySafetyOffset, scope: kAudioObjectPropertyScopeOutput,
            initial: UInt32(0)) ?? 0
    }

    /// Latency of the first output stream (kAudioStreamPropertyLatency), in frames.
    static func streamLatency(_ device: AudioObjectID) -> UInt32 {
        var addr = address(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioStreamID>.size) else { return 0 }
        // Only the first stream is needed, but the HAL wants room for all of
        // them. Main thread only, so a small temporary array is fine here.
        let count = Int(size) / MemoryLayout<AudioStreamID>.size
        var streams = [AudioStreamID](repeating: 0, count: count)
        let status = streams.withUnsafeMutableBufferPointer {
            AudioObjectGetPropertyData(device, &addr, 0, nil, &size, $0.baseAddress!)
        }
        guard status == noErr, let first = streams.first, first != 0 else { return 0 }
        return get(first, kAudioStreamPropertyLatency, initial: UInt32(0)) ?? 0
    }
}
