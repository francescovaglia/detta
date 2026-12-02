import AVFoundation
import CoreAudio
import Foundation
import IOKit

/// Which microphone dictation records from.
///
/// Deliberately not "whatever the system default is", because that is the whole problem. When
/// the default input is a pair of AirPods, opening their microphone drags the Bluetooth link
/// out of music mode and into headset mode: anything playing turns to mush for as long as the
/// mic is open, and the renegotiation costs time at both ends. Recording from the built-in mic
/// leaves the headphones playing untouched, and transcribes better anyway, a headset mic being
/// narrowband voice-grade.
enum AudioDevice {
    struct Input: Identifiable, Hashable {
        var id: AudioObjectID
        var uid: String
        var name: String
        var isBluetooth: Bool
        var isBuiltIn: Bool
    }

    /// Stored as the device UID, never the AudioObjectID: the numeric id is handed out fresh
    /// every time a device reconnects, so a saved one points at nothing after unplugging.
    private static let key = "inputDeviceUID"

    /// Empty means automatic.
    static var selectedUID: String {
        get { UserDefaults.standard.string(forKey: key) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    /// The device to record from, or nil to follow the system default.
    ///
    /// A chosen device that is not connected right now resolves to nil rather than failing:
    /// unplugging the webcam must not stop dictation from working.
    static var selected: Input? {
        let available = inputs
        if !selectedUID.isEmpty, let match = available.first(where: { $0.uid == selectedUID }) {
            return match
        }
        guard let automatic = automatic(among: available) else { return nil }
        return available.first { $0.id == automatic }
    }

    /// The same choice as an `AVCaptureDevice`, which is what actually records. Capture devices
    /// carry the CoreAudio UID as their `uniqueID`, so the two enumerations line up; CoreAudio
    /// stays the source of truth because only it knows the transport type, and the transport is
    /// what the Bluetooth rule turns on.
    static var selectedCaptureDevice: AVCaptureDevice? {
        guard let uid = selected?.uid else { return nil }
        return AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        ).devices.first { $0.uniqueID == uid }
    }

    /// Follow the system default, unless it is Bluetooth and something wired is available.
    ///
    /// The Mac's own mic first, not merely the first thing that is not Bluetooth: that
    /// ordering handed dictation to a webcam sitting across the room, and a USB camera also
    /// costs ~270 ms to open against the built-in mic's ~40. Unless the lid is shut, in which
    /// case the built-in mic is not a microphone at all.
    static func automatic(among available: [Input] = inputs) -> AudioObjectID? {
        guard let current = defaultInput,
              let device = available.first(where: { $0.id == current }),
              device.isBluetooth
        else { return nil }
        let usable = available.filter { !$0.isBluetooth && !($0.isBuiltIn && isLidClosed) }
        // Nothing usable means staying on the Bluetooth default: a working mic that ruins the
        // music beats a silent one.
        return (usable.first { $0.isBuiltIn } ?? usable.first)?.id
    }

    /// True when the laptop lid is shut.
    ///
    /// macOS switches the built-in microphone off in clamshell, and CoreAudio keeps listing it
    /// as a perfectly good input while it hands out pure silence. Measured on this Mac with the
    /// lid down: two seconds of capture, peak amplitude 0.0 from the built-in mic against 0.21
    /// from the USB camera next to it. Nothing in the audio APIs says so, hence IOKit.
    static var isLidClosed: Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return false }
        defer { IOObjectRelease(service) }
        let value = IORegistryEntryCreateCFProperty(service, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)
        return (value?.takeRetainedValue() as? Bool) ?? false
    }

    /// Every device that can actually record, in the order CoreAudio reports them.
    static var inputs: [Input] {
        deviceIDs.compactMap { id in
            guard channels(id, scope: kAudioDevicePropertyScopeInput) > 0 else { return nil }
            guard let uid = string(id, kAudioDevicePropertyDeviceUID) else { return nil }
            let transport = transportType(id)
            return Input(
                id: id,
                uid: uid,
                name: string(id, kAudioObjectPropertyName) ?? uid,
                isBluetooth: transport == kAudioDeviceTransportTypeBluetooth
                    || transport == kAudioDeviceTransportTypeBluetoothLE,
                isBuiltIn: transport == kAudioDeviceTransportTypeBuiltIn
            )
        }
    }

    static var defaultInput: AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var id: AudioObjectID = 0
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr,
              id != kAudioObjectUnknown
        else { return nil }
        return id
    }

    // MARK: - CoreAudio

    private static var deviceIDs: [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    private static func channels(_ id: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func transportType(_ id: AudioObjectID) -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<UInt32>.size)
        var transport: UInt32 = 0
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &transport) == noErr else { return 0 }
        return transport
    }

    private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<CFString?>.size)
        var value: CFString?
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, $0)
        }
        guard status == noErr, let value else { return nil }
        return value as String
    }
}
