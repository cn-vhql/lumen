import Foundation
import CoreAudio

/// Reads and writes the system output volume / mute state through CoreAudio.
///
/// Verified working on macOS 27 with the built-in "Mac mini扬声器" output device using
/// the `'vmvc'` (virtual main volume) and `'mute'` property selectors.
final class AudioController {

    static let shared = AudioController()

    private let vmvc = AudioController.fourCC("vmvc")
    private let muteSelector = AudioController.fourCC("mute")
    private let defaultOutputSelector = AudioController.fourCC("dOut")
    private let nameSelector = AudioController.fourCC("lnam")
    private let deviceListSelector = AudioController.fourCC("dev#")

    private init() {}

    private static func fourCC(_ string: String) -> AudioObjectPropertySelector {
        var result: UInt32 = 0
        for byte in string.utf8 { result = (result << 8) + UInt32(byte) }
        return result
    }

    // MARK: - Devices

    /// One selectable output. `uid` is the stable identity — device IDs are reused
    /// when hardware reconnects, so menu items carry the UID instead.
    struct OutputDevice: Equatable {
        let id: AudioObjectID
        let name: String
        let uid: String
    }

    /// Every device that can play audio, built-in first (the usual fallback when
    /// headphones disconnect), then alphabetical.
    var outputDevices: [OutputDevice] {
        var address = AudioObjectPropertyAddress(
            mSelector: deviceListSelector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr,
              size > 0
        else { return [] }

        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr
        else { return [] }

        return ids.compactMap { id -> OutputDevice? in
            guard hasOutputStreams(id), let uid = string(id, kAudioDevicePropertyDeviceUID), !uid.isEmpty else {
                return nil
            }
            return OutputDevice(id: id, name: string(id, nameSelector) ?? "未知设备", uid: uid)
        }
        .sorted { lhs, rhs in
            let lhsBuiltIn = isBuiltIn(lhs.id)
            let rhsBuiltIn = isBuiltIn(rhs.id)
            if lhsBuiltIn != rhsBuiltIn { return lhsBuiltIn }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    /// Moves the system default output to a device. Bluetooth handsets take a moment
    /// to become the route, so callers should re-read the level afterwards.
    @discardableResult
    func selectOutputDevice(uid: String) -> Bool {
        guard let device = outputDevices.first(where: { $0.uid == uid }) else {
            Log.debug("audio: no device with uid \(uid)")
            return false
        }
        var id = device.id
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
            UInt32(MemoryLayout<AudioObjectID>.size), &id)
        Log.debug("audio: select \(device.name) -> \(status)")
        return status == noErr
    }

    private func hasOutputStreams(_ device: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr else { return false }
        return size > 0
    }

    private func isBuiltIn(_ device: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport) == noErr else { return false }
        return transport == kAudioDeviceTransportTypeBuiltIn
    }

    private func string(_ device: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(device, &address, 0, nil, &size, pointer)
        }
        guard status == noErr, let result = value as String?, !result.isEmpty else { return nil }
        return result
    }

    // MARK: - Device

    var defaultOutputDevice: AudioObjectID {
        var deviceID = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: defaultOutputSelector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID)
        return deviceID
    }

    var outputDeviceName: String {
        string(defaultOutputDevice, nameSelector) ?? "Unknown"
    }

    var defaultOutputUID: String? {
        string(defaultOutputDevice, kAudioDevicePropertyDeviceUID)
    }

    /// Whether the current default output is a display's speakers (HDMI / DisplayPort audio).
    /// Those devices usually expose no software volume at all — the level lives behind
    /// DDC/CI — so the caller has to route through the monitor instead.
    var isDefaultOutputDisplayAudio: Bool {
        guard let transport = defaultOutputTransport else { return false }
        return transport == kAudioDeviceTransportTypeDisplayPort
            || transport == kAudioDeviceTransportTypeHDMI
    }

    private var defaultOutputTransport: UInt32? {
        let device = defaultOutputDevice
        guard device != 0 else { return nil }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport) == noErr else { return nil }
        return transport
    }

    /// Whether the current default output exposes a software volume. Display speakers
    /// reached over HDMI/DP usually do not — their level lives in DDC instead — and the
    /// menu has to say so rather than show a slider that cannot move.
    var supportsVolume: Bool {
        hasVolume(defaultOutputDevice)
    }

    var supportsMute: Bool {
        let device = defaultOutputDevice
        guard device != 0 else { return false }
        var address = AudioObjectPropertyAddress(
            mSelector: muteSelector,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        return AudioObjectHasProperty(device, &address)
    }

    // MARK: - Volume

    private func hasVolume(_ device: AudioObjectID) -> Bool {
        guard device != 0 else { return false }
        var address = AudioObjectPropertyAddress(
            mSelector: vmvc,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        return AudioObjectHasProperty(device, &address)
    }

    var volume: Double? {
        let device = defaultOutputDevice
        guard hasVolume(device) else { return nil }
        var address = AudioObjectPropertyAddress(
            mSelector: vmvc,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr else { return nil }
        return Double(value)
    }

    @discardableResult
    func setVolume(_ value: Double) -> Bool {
        let device = defaultOutputDevice
        guard hasVolume(device) else { return false }
        var address = AudioObjectPropertyAddress(
            mSelector: vmvc,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        var clamped = Float32(min(1.0, max(0.0, value)))
        let size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectSetPropertyData(device, &address, 0, nil, size, &clamped) == noErr
    }

    func stepVolume(by delta: Double) {
        guard let current = volume else { return }
        setVolume(current + delta)
    }

    // MARK: - Mute

    var isMuted: Bool {
        let device = defaultOutputDevice
        guard device != 0 else { return false }
        var address = AudioObjectPropertyAddress(
            mSelector: muteSelector,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectHasProperty(device, &address) else { return false }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr else { return false }
        return value != 0
    }

    @discardableResult
    func setMuted(_ muted: Bool) -> Bool {
        let device = defaultOutputDevice
        guard device != 0 else { return false }
        var address = AudioObjectPropertyAddress(
            mSelector: muteSelector,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectHasProperty(device, &address) else { return false }
        var value: UInt32 = muted ? 1 : 0
        let size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectSetPropertyData(device, &address, 0, nil, size, &value) == noErr
    }

    func toggleMute() {
        setMuted(!isMuted)
    }
}
