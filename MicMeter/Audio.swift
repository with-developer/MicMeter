import Accelerate
import CoreAudio
import Foundation

private let systemObject = AudioObjectID(kAudioObjectSystemObject)

private func address(
    _ selector: AudioObjectPropertySelector,
    _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(
        mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

private func stringProperty(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
    var addr = address(selector)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    let status = withUnsafeMutablePointer(to: &value) {
        AudioObjectGetPropertyData(object, &addr, 0, nil, &size, $0)
    }
    guard status == noErr, let value else { return nil }
    return value.takeRetainedValue() as String
}

/// An audio device that can capture sound (has input channels).
struct InputDevice: Equatable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    /// Bluetooth (classic or LE). Opening such a mic switches headphones like AirPods
    /// to a low-quality call mode for every app, so it is never opened unasked.
    let isBluetooth: Bool

    static func all() -> [InputDevice] {
        var addr = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(systemObject, &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(systemObject, &addr, 0, nil, &size, &ids) == noErr else { return [] }

        return ids.compactMap { id in
            var streams = address(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput)
            var streamsSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &streamsSize) == noErr,
                streamsSize > 0,
                let uid = stringProperty(id, kAudioDevicePropertyDeviceUID),
                let name = stringProperty(id, kAudioObjectPropertyName)
            else { return nil }
            var transportAddr = address(kAudioDevicePropertyTransportType)
            var transport: UInt32 = 0
            var transportSize = UInt32(MemoryLayout<UInt32>.size)
            let isBluetooth =
                AudioObjectGetPropertyData(id, &transportAddr, 0, nil, &transportSize, &transport) == noErr
                && (transport == kAudioDeviceTransportTypeBluetooth
                    || transport == kAudioDeviceTransportTypeBluetoothLE)
            return InputDevice(id: id, uid: uid, name: name, isBluetooth: isBluetooth)
        }
    }

    /// Calls handler on the main queue whenever a device is connected or removed.
    static func onListChange(_ handler: @escaping () -> Void) {
        var addr = address(kAudioHardwarePropertyDevices)
        AudioObjectAddPropertyListenerBlock(systemObject, &addr, .main) { _, _ in handler() }
    }

    /// The system default input device, if there is one.
    static func defaultInputID() -> AudioDeviceID? {
        var addr = address(kAudioHardwarePropertyDefaultInputDevice)
        var id = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(systemObject, &addr, 0, nil, &size, &id) == noErr,
            id != kAudioObjectUnknown
        else { return nil }
        return id
    }

    /// Calls handler on the main queue whenever the system default input changes.
    static func onDefaultInputChange(_ handler: @escaping () -> Void) {
        var addr = address(kAudioHardwarePropertyDefaultInputDevice)
        AudioObjectAddPropertyListenerBlock(systemObject, &addr, .main) { _, _ in handler() }
    }
}

// MARK: - Input mute

extension InputDevice {
    private static var muteAddress: AudioObjectPropertyAddress {
        address(kAudioDevicePropertyMute, kAudioObjectPropertyScopeInput)
    }

    /// The input mute of a device: nil if the device has no input mute that can be changed.
    static func isMuted(_ id: AudioDeviceID) -> Bool? {
        var addr = muteAddress
        var settable: DarwinBoolean = false
        guard AudioObjectHasProperty(id, &addr),
            AudioObjectIsPropertySettable(id, &addr, &settable) == noErr, settable.boolValue
        else { return nil }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr else { return nil }
        return value != 0
    }

    /// Turns the input mute of a device on or off. Returns false if the device refused.
    static func setMuted(_ id: AudioDeviceID, _ muted: Bool) -> Bool {
        var addr = muteAddress
        var value: UInt32 = muted ? 1 : 0
        return AudioObjectSetPropertyData(
            id, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr
    }

    /// Calls handler on the main queue whenever the input mute of a device changes,
    /// until the returned listener is released.
    static func onMuteChange(_ id: AudioDeviceID, _ handler: @escaping () -> Void) -> PropertyListener? {
        PropertyListener(object: id, address: muteAddress, handler: handler)
    }
}

/// A property listener that is removed when this object is released.
final class PropertyListener {
    private let object: AudioObjectID
    private var addr: AudioObjectPropertyAddress
    private let block: AudioObjectPropertyListenerBlock

    init?(object: AudioObjectID, address: AudioObjectPropertyAddress, handler: @escaping () -> Void) {
        self.object = object
        self.addr = address
        self.block = { _, _ in handler() }
        guard AudioObjectAddPropertyListenerBlock(object, &addr, .main, block) == noErr else { return nil }
    }

    deinit {
        AudioObjectRemovePropertyListenerBlock(object, &addr, .main, block)
    }
}

// MARK: - Level reading

/// Continuously reads one input device and reports the largest sample magnitude.
final class LevelTap {
    private let lock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
    private let peak = UnsafeMutablePointer<Float>.allocate(capacity: 1)
    private var running: (device: AudioDeviceID, proc: AudioDeviceIOProcID)?

    init() {
        lock.initialize(to: os_unfair_lock())
        peak.initialize(to: 0)
    }

    deinit {
        stop()
        lock.deallocate()
        peak.deallocate()
    }

    func start(device: AudioDeviceID) -> Bool {
        stop()
        let lock = self.lock
        let peak = self.peak
        var proc: AudioDeviceIOProcID?
        let created = AudioDeviceCreateIOProcIDWithBlock(&proc, device, nil) { _, input, _, output, _ in
            var blockPeak: Float = 0
            for buffer in UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)) {
                let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
                guard count > 0, let data = buffer.mData else { continue }
                var bufferPeak: Float = 0
                vDSP_maxmgv(data.assumingMemoryBound(to: Float.self), 1, &bufferPeak, vDSP_Length(count))
                blockPeak = max(blockPeak, bufferPeak)
            }
            // Devices that also have outputs (such as BlackHole) only get silence.
            for buffer in UnsafeMutableAudioBufferListPointer(output) {
                if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
            }
            os_unfair_lock_lock(lock)
            peak.pointee = max(peak.pointee, blockPeak)
            os_unfair_lock_unlock(lock)
        }
        guard created == noErr, let proc else { return false }
        guard AudioDeviceStart(device, proc) == noErr else {
            AudioDeviceDestroyIOProcID(device, proc)
            return false
        }
        running = (device, proc)
        return true
    }

    func stop() {
        guard let running else { return }
        AudioDeviceStop(running.device, running.proc)
        AudioDeviceDestroyIOProcID(running.device, running.proc)
        self.running = nil
    }

    /// Largest sample magnitude since the last read (1.0 = 0 dBFS). Reading resets it to 0.
    func takePeak() -> Float {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        let value = peak.pointee
        peak.pointee = 0
        return value
    }
}
