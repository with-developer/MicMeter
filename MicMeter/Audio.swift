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

private func transportType(_ device: AudioDeviceID) -> UInt32 {
    var addr = address(kAudioDevicePropertyTransportType)
    var transport: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    let status = AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &transport)
    return status == noErr ? transport : kAudioDeviceTransportTypeUnknown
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
    /// Made by software such as BlackHole, to pass on what other apps play or record.
    let isVirtual: Bool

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
            let transport = transportType(id)
            return InputDevice(
                id: id, uid: uid, name: name,
                isBluetooth: transport == kAudioDeviceTransportTypeBluetooth
                    || transport == kAudioDeviceTransportTypeBluetoothLE,
                isVirtual: transport == kAudioDeviceTransportTypeVirtual)
        }
    }

    /// The device saved as `uid`. A USB mic's UID can hold the port it was plugged into, so a
    /// mic of the same model stands in for one that is not connected, unless there are several.
    static func find(_ uid: String, in inputs: [InputDevice]) -> InputDevice? {
        if let exact = inputs.first(where: { $0.uid == uid }) { return exact }
        guard let model = usbModel(uid) else { return nil }
        let sameModel = inputs.filter { usbModel($0.uid) == model }
        return sameModel.count == 1 ? sameModel[0] : nil
    }

    /// "AppleUSBAudioEngine:maker:product:port or serial number:interfaces" without its fourth part.
    private static func usbModel(_ uid: String) -> [Substring]? {
        var parts = uid.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.first == "AppleUSBAudioEngine", parts.count >= 5 else { return nil }
        parts.remove(at: parts.count - 2)
        return parts
    }

    // The listeners below call handler on the main queue until they are released.

    /// A device was connected or removed.
    static func onListChange(_ handler: @escaping () -> Void) -> PropertyListener? {
        PropertyListener(
            object: systemObject, address: address(kAudioHardwarePropertyDevices), handler: handler)
    }

    /// The system default input, if it is one of the connected input devices.
    static func defaultInput(in inputs: [InputDevice]) -> InputDevice? {
        var addr = address(kAudioHardwarePropertyDefaultInputDevice)
        var id = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(systemObject, &addr, 0, nil, &size, &id) == noErr else { return nil }
        return inputs.first { $0.id == id }
    }

    /// The system default input changed.
    static func onDefaultInputChange(_ handler: @escaping () -> Void) -> PropertyListener? {
        PropertyListener(
            object: systemObject, address: address(kAudioHardwarePropertyDefaultInputDevice),
            handler: handler)
    }

    /// The system's audio service restarted. That drops every other listener and the reading of
    /// levels, which must be set up again.
    static func onServiceRestart(_ handler: @escaping () -> Void) -> PropertyListener? {
        PropertyListener(
            object: systemObject, address: address(kAudioHardwarePropertyServiceRestarted),
            handler: handler)
    }

    /// Lets the Mac go to sleep by itself while this app reads a mic, which by default keeps it
    /// awake. A call or a recording in another app still does. Forgotten when the audio service
    /// restarts.
    static func allowIdleSleep() {
        var addr = address(kAudioHardwarePropertySleepingIsAllowed)
        var value: UInt32 = 1
        AudioObjectSetPropertyData(
            systemObject, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value)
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

    /// Calls handler on the main queue whenever the input mute of a device changes, until the
    /// returned listener is released.
    static func onMuteChange(_ id: AudioDeviceID, _ handler: @escaping () -> Void) -> PropertyListener? {
        PropertyListener(object: id, address: muteAddress, handler: handler)
    }
}

/// Calls handler on the main queue when a property changes, until this object is released.
final class PropertyListener {
    private let handler: () -> Void

    init?(object: AudioObjectID, address: AudioObjectPropertyAddress, handler: @escaping () -> Void) {
        self.handler = handler
        var addr = address
        // Removing the block has no effect: Swift hands CoreAudio a new copy in each call, so it
        // does not find the one that was added. The block stays, and does nothing after release.
        let status = AudioObjectAddPropertyListenerBlock(object, &addr, .main) { [weak self] _, _ in
            self?.handler()
        }
        guard status == noErr else { return nil }
    }
}

// MARK: - Level reading

/// The two input channels to measure, counted from 0, or nil to measure all of them.
///
/// Audio interfaces can add inputs that carry what the Mac plays (loopback) after those of their
/// mics, which would move the gauge while nobody speaks. So of three or more inputs only the pair
/// that macOS uses for stereo is measured, normally the first two. All channels count in a virtual
/// device, which carries nothing but sound from apps, and in an aggregate, which joins the inputs
/// of several devices.
func measuredChannels(of device: AudioDeviceID) -> (Int, Int)? {
    switch transportType(device) {
    case kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate,
        kAudioDeviceTransportTypeAutoAggregate:
        return nil
    default: break
    }
    var streams = address(kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(device, &streams, 0, nil, &size) == noErr, size > 0 else { return nil }
    let list = UnsafeMutableRawPointer.allocate(
        byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
    defer { list.deallocate() }
    guard AudioObjectGetPropertyData(device, &streams, 0, nil, &size, list) == noErr else { return nil }
    let buffers = UnsafeMutableAudioBufferListPointer(list.assumingMemoryBound(to: AudioBufferList.self))
    let channelCount = buffers.reduce(0) { $0 + Int($1.mNumberChannels) }

    var stereo = address(kAudioDevicePropertyPreferredChannelsForStereo, kAudioObjectPropertyScopeInput)
    var numbers: [UInt32] = [0, 0]
    size = UInt32(MemoryLayout<UInt32>.size * numbers.count)
    let status = AudioObjectGetPropertyData(device, &stereo, 0, nil, &size, &numbers)
    return measuredChannels(channelCount: channelCount, stereoPair: status == noErr ? numbers.map(Int.init) : [])
}

/// `stereoPair` holds what macOS answers, counted from 1. An answer that makes no sense stands for
/// the first two inputs.
func measuredChannels(channelCount: Int, stereoPair: [Int]) -> (Int, Int)? {
    guard channelCount > 2 else { return nil }
    guard stereoPair.count == 2, stereoPair[0] != stereoPair[1],
        stereoPair.allSatisfy({ (1...channelCount).contains($0) })
    else { return (0, 1) }
    return (stereoPair[0] - 1, stereoPair[1] - 1)
}

/// The largest sample magnitude in the given channels, or in all of them for nil.
/// Runs on the audio thread, so it must not allocate.
func peakMagnitude(in buffers: UnsafeMutableAudioBufferListPointer, channels: (Int, Int)?) -> Float {
    var peak: Float = 0
    var firstChannel = 0
    for buffer in buffers {
        // A buffer holds one or more channels, their samples taking turns.
        let width = max(1, Int(buffer.mNumberChannels))
        let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
        if count > 0, let data = buffer.mData?.assumingMemoryBound(to: Float.self) {
            let stride = channels == nil ? 1 : width
            for offset in 0..<stride {
                if let channels, firstChannel + offset != channels.0, firstChannel + offset != channels.1 {
                    continue
                }
                var channelPeak: Float = 0
                vDSP_maxmgv(data + offset, stride, &channelPeak, vDSP_Length(count / stride))
                peak = max(peak, channelPeak)
            }
        }
        firstChannel += width
    }
    return peak
}

/// Continuously reads one input device and reports the largest sample magnitude.
final class LevelTap {
    private let lock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
    private let peak = UnsafeMutablePointer<Float>.allocate(capacity: 1)
    private let hasInput = UnsafeMutablePointer<Bool>.allocate(capacity: 1)
    private var running: (device: AudioDeviceID, proc: AudioDeviceIOProcID)?

    init() {
        lock.initialize(to: os_unfair_lock())
        peak.initialize(to: 0)
        hasInput.initialize(to: false)
    }

    deinit {
        stop()
        lock.deallocate()
        peak.deallocate()
        hasInput.deallocate()
    }

    func start(device: AudioDeviceID) -> Bool {
        stop()
        let lock = self.lock
        let peak = self.peak
        let hasInput = self.hasInput
        let channels = measuredChannels(of: device)
        var proc: AudioDeviceIOProcID?
        let created = AudioDeviceCreateIOProcIDWithBlock(&proc, device, nil) { _, input, _, output, _ in
            let blockPeak = peakMagnitude(
                in: UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)),
                channels: channels)
            // Devices that also have outputs (such as BlackHole) only get silence.
            for buffer in UnsafeMutableAudioBufferListPointer(output) {
                if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
            }
            os_unfair_lock_lock(lock)
            peak.pointee = max(peak.pointee, blockPeak)
            hasInput.pointee = true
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

    /// Whether the device sent anything, silence included, since the last call.
    func takeHasInput() -> Bool {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        let value = hasInput.pointee
        hasInput.pointee = false
        return value
    }
}
