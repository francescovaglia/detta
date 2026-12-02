import AppKit
import CoreAudio

/// Start/stop chimes. Names resolve through `NSSound(named:)`, which searches
/// `~/Library/Sounds` before `/System/Library/Sounds`: drop any .aiff or .wav in there
/// (a Thock click, say) and it shows up in the picker without touching the app.
enum Feedback {
    private static let enabledKey = "soundEnabled"
    private static let startKey = "startSound"
    private static let stopKey = "stopSound"

    static let none = "None"

    static var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    static var startSound: String {
        get { UserDefaults.standard.string(forKey: startKey) ?? "Soft Pock" }
        set { UserDefaults.standard.set(newValue, forKey: startKey) }
    }

    static var stopSound: String {
        get { UserDefaults.standard.string(forKey: stopKey) ?? "Soft Thud" }
        set { UserDefaults.standard.set(newValue, forKey: stopKey) }
    }

    /// Deliberately a different sound from start and stop: it fires up to 20 seconds after
    /// the dictation it belongs to, so it has to be recognisable on its own.
    static var learnedSound: String {
        get { UserDefaults.standard.string(forKey: learnedKey) ?? "Glass" }
        set { UserDefaults.standard.set(newValue, forKey: learnedKey) }
    }

    private static let learnedKey = "learnedSound"

    static func playStart() { play(startSound) }
    static func playStop() { play(stopSound) }
    static func playLearned() { play(learnedSound) }

    /// Serial, and off the main thread, because `NSSound.play()` blocks the caller while it
    /// opens the output route: measured at 206-329 ms cold against 18-80 ms warm. That block
    /// used to sit in front of the recording badge, which is what made the badge feel late.
    /// Serial rather than concurrent so the shared instance is never started and stopped at
    /// once by the start and stop chimes.
    private static let queue = DispatchQueue(label: "io.tild.detta.feedback", qos: .userInitiated)

    /// Also used to preview a choice in Settings, where the enabled switch should not apply.
    static func play(_ name: String, force: Bool = false) {
        guard force || isEnabled, name != none, !name.isEmpty else { return }
        let level = Float(volume)
        queue.async {
            guard let sound = NSSound(named: name) else { return }
            sound.stop() // NSSound(named:) hands back a shared instance; restart it
            sound.volume = level
            // Set every time: the instance is shared, so a stale route would stick.
            sound.playbackDeviceIdentifier = ChimeRoute.device()
            sound.play()
        }
    }

    /// 0...1. The bundled sounds are level-matched, so this is the only loudness control.
    static var volume: Double {
        get { UserDefaults.standard.object(forKey: volumeKey) as? Double ?? 0.7 }
        set { UserDefaults.standard.set(newValue, forKey: volumeKey) }
    }

    private static let volumeKey = "soundVolume"

    /// Every sound macOS can resolve by name, user library first.
    static var available: [String] {
        let directories = [
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Sounds"),
            URL(fileURLWithPath: "/System/Library/Sounds"),
            URL(fileURLWithPath: "/Library/Sounds"),
        ]
        var names: Set<String> = []
        for directory in directories {
            let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            for file in files where !file.lastPathComponent.hasPrefix(".") {
                names.insert(file.deletingPathExtension().lastPathComponent)
            }
        }
        return [none] + names.sorted()
    }
}

/// Where the chimes play. On the user's own ears (built-in speakers, wired or Bluetooth
/// headphones) they follow the system output; on anything the room hears (a HomePod over
/// AirPlay, a Bluetooth speaker, the monitor over HDMI) they go to the MacBook speakers,
/// so dictating never clicks through the living room.
enum ChimeRoute {
    /// Core Audio UID of the device to play on, or nil for the system default.
    static func device() -> String? {
        guard let output = defaultOutput(), !isPersonal(output),
              let speakers = builtInOutput() else { return nil }
        return string(speakers, kAudioDevicePropertyDeviceUID)
    }

    private static func isPersonal(_ device: AudioObjectID) -> Bool {
        switch transport(device) {
        case kAudioDeviceTransportTypeBuiltIn:
            return true // the internal speakers, or headphones in the jack
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            // macOS takes the terminal type from the device's Bluetooth class. A speaker that
            // declares itself headphones (IKEA's ENEBY 20 does) still counts as headphones here.
            return terminalTypes(device).contains(kAudioStreamTerminalTypeHeadphones)
        default:
            return false
        }
    }

    private static func defaultOutput() -> AudioObjectID? {
        let id: AudioObjectID = value(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, 0)
        return id == kAudioObjectUnknown ? nil : id
    }

    private static func builtInOutput() -> AudioObjectID? {
        devices().first { transport($0) == kAudioDeviceTransportTypeBuiltIn && !terminalTypes($0).isEmpty }
    }

    private static func transport(_ device: AudioObjectID) -> UInt32 {
        value(device, kAudioDevicePropertyTransportType, 0)
    }

    private static func devices() -> [AudioObjectID] {
        array(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal)
    }

    private static func terminalTypes(_ device: AudioObjectID) -> [UInt32] {
        let streams: [AudioStreamID] = array(device, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput)
        return streams.map { value($0, kAudioStreamPropertyTerminalType, 0) }
    }

    private static func address(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func value<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ fallback: T) -> T {
        var addr = address(selector, kAudioObjectPropertyScopeGlobal)
        var result = fallback
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &result) == noErr ? result : fallback
    }

    private static func array<T: FixedWidthInteger>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> [T] {
        var addr = address(selector, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var items = [T](repeating: 0, count: Int(size) / MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &items) == noErr ? items : []
    }

    private static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = address(selector, kAudioObjectPropertyScopeGlobal)
        var result: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &result) == noErr else { return nil }
        return result?.takeRetainedValue() as String?
    }
}
