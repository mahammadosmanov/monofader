import CoreAudio
import Foundation

/// Thin wrappers over the AudioObject property API.
enum HAL {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    static func address(_ selector: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                        _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    static func get<T>(_ id: AudioObjectID, _ addr: AudioObjectPropertyAddress, _ initial: T) -> T? {
        var addr = addr, value = initial
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(id, &addr, 0, nil, &size, $0)
        }
        return status == noErr ? value : nil
    }

    @discardableResult
    static func set<T>(_ id: AudioObjectID, _ addr: AudioObjectPropertyAddress, _ value: T) -> Bool {
        var addr = addr, value = value
        return withUnsafePointer(to: &value) {
            AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<T>.size), $0) == noErr
        }
    }

    static func ids(_ id: AudioObjectID, _ addr: AudioObjectPropertyAddress) -> [AudioObjectID] {
        var addr = addr, size = UInt32(0)
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var result = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &result) == noErr else { return [] }
        return Array(result.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        get(id, address(selector), nil as Unmanaged<CFString>?)??.takeRetainedValue() as String?
    }

    static func isSettable(_ id: AudioObjectID, _ addr: AudioObjectPropertyAddress) -> Bool {
        var addr = addr
        var settable = DarwinBoolean(false)
        return AudioObjectHasProperty(id, &addr)
            && AudioObjectIsPropertySettable(id, &addr, &settable) == noErr && settable.boolValue
    }
}

enum Direction {
    case output, input

    var scope: AudioObjectPropertyScope {
        self == .output ? kAudioObjectPropertyScopeOutput : kAudioObjectPropertyScopeInput
    }
    var defaultSelector: AudioObjectPropertySelector {
        self == .output ? kAudioHardwarePropertyDefaultOutputDevice : kAudioHardwarePropertyDefaultInputDevice
    }
}

struct Device: Identifiable, Equatable {
    let id: AudioObjectID
    let uid: String
    let name: String

    static func all(_ direction: Direction) -> [Device] {
        HAL.ids(HAL.system, HAL.address(kAudioHardwarePropertyDevices)).compactMap { id in
            guard !HAL.ids(id, HAL.address(kAudioDevicePropertyStreams, direction.scope)).isEmpty,
                  HAL.get(id, HAL.address(kAudioDevicePropertyDeviceCanBeDefaultDevice, direction.scope), UInt32(0)) != 0,
                  let uid = HAL.string(id, kAudioDevicePropertyDeviceUID),
                  !uid.hasPrefix(AppTap.uidPrefix) else { return nil }
            return Device(id: id, uid: uid, name: HAL.string(id, kAudioObjectPropertyName) ?? uid)
        }
    }

    static func setMute(_ id: AudioObjectID, _ direction: Direction, _ muted: Bool) {
        for element in elements(id, kAudioDevicePropertyMute, direction) {
            HAL.set(id, HAL.address(kAudioDevicePropertyMute, direction.scope, element), UInt32(muted ? 1 : 0))
        }
    }

    static func defaultID(_ direction: Direction) -> AudioObjectID {
        HAL.get(HAL.system, HAL.address(direction.defaultSelector), AudioObjectID(0)) ?? 0
    }

    /// Elements that carry a settable property: the main one, else channels 1 and 2.
    static func elements(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, _ direction: Direction) -> [AudioObjectPropertyElement] {
        if HAL.isSettable(id, HAL.address(selector, direction.scope)) { return [kAudioObjectPropertyElementMain] }
        return [1, 2].filter { HAL.isSettable(id, HAL.address(selector, direction.scope, $0)) }
    }
}
