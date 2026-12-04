import AppKit
import CoreAudio
import os

struct AudioApp: Identifiable, Equatable {
    let id: String
    let name: String
    let icon: NSImage?
    var processes: [AudioObjectID]
    var isPlaying: Bool
}

struct Level: Equatable {
    var devices: [Device] = []
    var selected: AudioObjectID = 0
    var volume: Float = 0
    var muted = false
    var hasVolume = false
    var hasMute = false
}

/// All state. Event driven: Core Audio listeners trigger refreshes, nothing polls.
@MainActor
final class Mixer: ObservableObject {
    @Published private(set) var output = Level()
    @Published private(set) var input = Level()
    @Published private(set) var apps: [AudioApp] = []
    @Published private(set) var settings: [String: AppSettings] = [:]
    @Published private(set) var presets: [String: Preset] = [:]
    @Published private(set) var failed: Set<String> = []
    private var lastFrontmost: String?
    /// Cached: the preflight call is too slow (about 2 ms) for every slider tick.
    private var permission = AudioPermission.status

    private var taps: [String: AppTap] = [:]
    private var defaultOutput = ""
    private var watched: [AudioObjectID: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)]] = [:]
    private var pending = false
    private let defaults = UserDefaults.standard

    init() {
        load()
        lastFrontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        watch(HAL.system, [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice,
                           kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDefaultSystemOutputDevice,
                           kAudioHardwarePropertyProcessObjectList]
            .map { HAL.address($0) })
        // Aggregates can stall across sleep, so rebuild them on wake.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.retry() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let id = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
            MainActor.assumeIsolated {
                if let id, id != Bundle.main.bundleIdentifier { self?.lastFrontmost = id }
            }
        }
        let log = Logger(subsystem: "io.github.mahammadosmanov.monofader", category: "launch")
        log.notice("audio permission: \(String(describing: AudioPermission.status), privacy: .public)")
        let taken = HotKeys.register { [weak self] in self?.perform($0) }
        log.notice("hotkeys not registered: \(taken.count)")
        refresh()
    }

    /// Shortcut target: the microphone, or the frontmost app if it is in the list.
    func perform(_ action: HotKeys.Action) {
        if action == .microphone { return toggleMute(.input) }
        guard let id = lastFrontmost, apps.contains(where: { $0.id == id }) else { return }
        switch action {
        case .louder: setVolume(min(2, volume(id) + 0.1), app: id)
        case .quieter: setVolume(max(0, volume(id) - 0.1), app: id)
        case .mute: toggleMute(app: id)
        case .microphone: break
        }
    }

    // MARK: - Devices

    func select(_ id: AudioObjectID, _ direction: Direction) {
        HAL.set(HAL.system, HAL.address(direction.defaultSelector), id)
        if direction == .output { HAL.set(HAL.system, HAL.address(kAudioHardwarePropertyDefaultSystemOutputDevice), id) }
    }

    func setVolume(_ value: Float, _ direction: Direction) {
        let id = Device.defaultID(direction)
        for element in Device.elements(id, kAudioDevicePropertyVolumeScalar, direction) {
            HAL.set(id, HAL.address(kAudioDevicePropertyVolumeScalar, direction.scope, element), value)
        }
        if value > 0, level(direction).muted { toggleMute(direction) }
        if direction == .output { output.volume = value } else { input.volume = value }
    }

    func toggleMute(_ direction: Direction) {
        guard level(direction).hasMute else { return }
        let muted = !level(direction).muted
        Device.setMute(Device.defaultID(direction), direction, muted)
        if direction == .output { output.muted = muted } else { input.muted = muted }
    }

    private func level(_ direction: Direction) -> Level { direction == .output ? output : input }

    private func readLevel(_ direction: Direction) -> Level {
        var level = Level(devices: Device.all(direction), selected: Device.defaultID(direction))
        let id = level.selected
        let volumeElements = Device.elements(id, kAudioDevicePropertyVolumeScalar, direction)
        let muteElements = Device.elements(id, kAudioDevicePropertyMute, direction)
        level.hasVolume = !volumeElements.isEmpty
        level.hasMute = !muteElements.isEmpty
        if let e = volumeElements.first {
            level.volume = HAL.get(id, HAL.address(kAudioDevicePropertyVolumeScalar, direction.scope, e), Float(0)) ?? 0
        }
        if let e = muteElements.first {
            level.muted = HAL.get(id, HAL.address(kAudioDevicePropertyMute, direction.scope, e), UInt32(0)) == 1
        }
        watch(id, (volumeElements.map { HAL.address(kAudioDevicePropertyVolumeScalar, direction.scope, $0) })
            + muteElements.map { HAL.address(kAudioDevicePropertyMute, direction.scope, $0) }) { $0.readValues(direction) }
        watch(id, [HAL.address(kAudioDevicePropertyNominalSampleRate)])
        return level
    }

    /// Cheap path for volume and mute notifications: no device or process enumeration.
    private func readValues(_ direction: Direction) {
        var level = level(direction)
        let id = level.selected
        if let e = Device.elements(id, kAudioDevicePropertyVolumeScalar, direction).first,
           let v = HAL.get(id, HAL.address(kAudioDevicePropertyVolumeScalar, direction.scope, e), Float(0)) { level.volume = v }
        if let e = Device.elements(id, kAudioDevicePropertyMute, direction).first {
            level.muted = HAL.get(id, HAL.address(kAudioDevicePropertyMute, direction.scope, e), UInt32(0)) == 1
        }
        if direction == .output, level != output { output = level }
        if direction == .input, level != input { input = level }
    }

    // MARK: - Apps

    /// The device an app plays on: its route if that device is present, else the default.
    private func device(for id: String) -> Device? {
        let fallback = id == Self.systemSounds ? HAL.get(HAL.system, HAL.address(kAudioHardwarePropertyDefaultSystemOutputDevice), AudioObjectID(0)) : output.selected
        return output.devices.first { $0.uid == settings[id]?.route }
            ?? output.devices.first { $0.id == fallback }
            ?? output.devices.first { $0.id == output.selected }
    }

    func volume(_ id: String) -> Double {
        device(for: id).flatMap { settings[id]?.volumes[$0.uid] } ?? 1
    }

    func isMuted(_ id: String) -> Bool { settings[id]?.muted ?? false }

    private func update(_ id: String, _ change: (inout AppSettings) -> Void) {
        var value = settings[id] ?? AppSettings()
        change(&value)
        settings[id] = value.isDefault ? nil : value
        failed.remove(id)
        save()
        reconcile()
    }

    func setVolume(_ value: Double, app id: String) {
        guard let uid = device(for: id)?.uid else { return }
        update(id) {
            // Snap to 100 % so the app can return to its untouched route.
            $0.volumes[uid] = abs(value - 1) < 0.03 ? nil : value
            $0.muted = false
        }
    }

    func toggleMute(app id: String) { update(id) { $0.muted.toggle() } }

    func setRoute(_ uid: String?, app id: String) {
        let isDefault = output.devices.first { $0.id == output.selected }?.uid == uid
        update(id) { $0.route = isDefault ? nil : uid }
    }

    func setEQ(_ eq: EQ, app id: String) { update(id) { $0.eq = eq } }

    // MARK: - Presets

    func savePreset(_ name: String) {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        presets[name] = settings
        save()
    }

    func applyPreset(_ name: String) {
        guard let preset = presets[name] else { return }
        settings = preset
        save()
        retry()
    }

    func deletePreset(_ name: String) {
        presets[name] = nil
        save()
    }

    func retry() {
        failed = []
        taps = [:]
        refresh()
    }

    func reset() {
        settings = [:]
        save()
        retry()
    }

    private func load() {
        func decode<T: Decodable>(_ key: String) -> T? {
            defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
        }
        presets = decode("presets") ?? [:]
        if let saved: [String: AppSettings] = decode("settings") {
            settings = saved
            return
        }
        let uid = HAL.string(Device.defaultID(.output), kAudioDevicePropertyDeviceUID) ?? ""
        settings = AppSettings.migrate(volumes: defaults.dictionary(forKey: "volumes") as? [String: Double] ?? [:],
                                       muted: defaults.stringArray(forKey: "muted") ?? [],
                                       routes: defaults.dictionary(forKey: "routes") as? [String: String] ?? [:],
                                       defaultUID: uid)
        save()
        for key in ["volumes", "muted", "routes"] { defaults.removeObject(forKey: key) }
    }

    private func save() {
        defaults.set(try? JSONEncoder().encode(settings), forKey: "settings")
        defaults.set(try? JSONEncoder().encode(presets), forKey: "presets")
    }

    /// A tap exists only while an app differs from its untouched state:
    /// 100 %, unmuted, default output, flat EQ.
    private func reconcile() {
        guard let standard = output.devices.first(where: { $0.id == output.selected }) else { taps = [:]; return }
        if standard.uid != defaultOutput { failed = []; defaultOutput = standard.uid }
        taps = taps.filter { id, _ in apps.contains { $0.id == id } }
        for app in apps {
            let saved = settings[app.id] ?? AppSettings()
            let gain = saved.muted ? 0 : Float(volume(app.id))
            let device = device(for: app.id) ?? standard
            if app.processes.isEmpty || (gain == 1 && saved.route == nil && saved.eq == .flat) {
                taps[app.id] = nil
            } else if permission == .denied {
                // A tap without permission would mute the app.
                taps[app.id] = nil
                failed.insert(app.id)
            } else if let tap = taps[app.id], tap.processes == app.processes, tap.eq == saved.eq,
                      tap.key == AppTap.key(device.id, device.uid) {
                tap.gain = gain
                if app.isPlaying && !tap.verified && permission == .unknown { verify(app.id) }
            } else if !failed.contains(app.id) {
                taps[app.id] = nil
                taps[app.id] = AppTap(processes: app.processes, outputID: device.id, outputUID: device.uid, gain: gain, eq: saved.eq)
                if taps[app.id] == nil { failed.insert(app.id) } else if app.isPlaying && permission == .unknown { verify(app.id) }
            }
        }
    }

    /// Only while the permission is unknown. A few delayed checks, not a poll: wait about
    /// 30 s for an open permission prompt, then drop a silent tap so the app is not left muted.
    private func verify(_ id: String, attempt: Int = 0) {
        guard let tap = taps[id] else { return }
        tap.verified = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self, weak tap] in
            guard let self, let tap, self.taps[id] === tap,
                  !self.taps.values.contains(where: \.hasSignal),
                  self.apps.first(where: { $0.id == id })?.isPlaying == true else { return }
            self.permission = AudioPermission.status
            switch self.permission {
            case .authorized: // granted after this tap was built: rebuild once
                self.taps[id] = nil
                self.reconcile()
            case .unknown where attempt < 14:
                self.verify(id, attempt: attempt + 1)
            default:
                self.taps[id] = nil
                self.failed.insert(id)
            }
        }
    }

    func hasSignal(_ id: String) -> Bool? { taps[id]?.hasSignal }

    /// The daemon that plays alerts and notification sounds. It starts on demand.
    static let systemSounds = "systemsoundserverd"

    private func readApps() -> [AudioApp] {
        var found: [String: AudioApp] = [
            Self.systemSounds: AudioApp(id: Self.systemSounds, name: "System Sounds",
                                        icon: NSImage(systemSymbolName: "bell.fill", accessibilityDescription: nil),
                                        processes: [], isPlaying: false),
        ]
        let own = ProcessInfo.processInfo.processIdentifier
        for object in HAL.ids(HAL.system, HAL.address(kAudioHardwarePropertyProcessObjectList)) {
            guard let pid = HAL.get(object, HAL.address(kAudioProcessPropertyPID), pid_t(0)), pid != own else { continue }
            let id: String
            if HAL.string(object, kAudioProcessPropertyBundleID) == Self.systemSounds {
                id = Self.systemSounds
            } else if let app = Self.owner(of: pid), let bundle = app.bundleIdentifier, bundle != Bundle.main.bundleIdentifier {
                id = bundle
                if found[id] == nil {
                    found[id] = AudioApp(id: id, name: app.localizedName ?? id, icon: app.icon, processes: [], isPlaying: false)
                }
            } else {
                continue
            }
            // macOS posts changes for IsRunning only; IsRunningOutput is read but never notified.
            watch(object, [HAL.address(kAudioProcessPropertyIsRunning), HAL.address(kAudioProcessPropertyIsRunningOutput),
                           HAL.address(kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput)])
            found[id]?.processes.append(object)
            if HAL.get(object, HAL.address(kAudioProcessPropertyIsRunningOutput), UInt32(0)) == 1 { found[id]?.isPlaying = true }
        }
        // Show apps that play now or carry a saved setting; system sounds always, last.
        return found.values
            .filter { $0.id == Self.systemSounds || $0.isPlaying || settings[$0.id] != nil }
            .map { var app = $0; app.processes.sort(); return app }
            .sorted {
                if ($0.id == Self.systemSounds) != ($1.id == Self.systemSounds) { return $1.id == Self.systemSounds }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
    }

    /// Maps a helper process (browser renderers and the like) to its parent app.
    private static func owner(of pid: pid_t) -> NSRunningApplication? {
        let direct = NSRunningApplication(processIdentifier: pid)
        if direct?.activationPolicy == .regular { return direct }
        if let responsible, case let parent = responsible(pid), parent > 0, parent != pid,
           let app = NSRunningApplication(processIdentifier: parent), app.activationPolicy != .prohibited {
            return app
        }
        return direct?.activationPolicy == .accessory ? direct : nil
    }

    /// Private libsystem call; if it disappears, helpers are simply not grouped.
    private static let responsible: (@convention(c) (pid_t) -> pid_t)? = dlsym(dlopen(nil, RTLD_NOW), "responsibility_get_pid_responsible_for_pid")
        .map { unsafeBitCast($0, to: (@convention(c) (pid_t) -> pid_t).self) }

    // MARK: - Events

    private func watch(_ id: AudioObjectID, _ addresses: [AudioObjectPropertyAddress], handler: ((Mixer) -> Void)? = nil) {
        for var address in addresses {
            if watched[id]?.contains(where: { $0.0.mSelector == address.mSelector && $0.0.mScope == address.mScope && $0.0.mElement == address.mElement }) == true { continue }
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if let handler { handler(self) } else { self.scheduleRefresh() }
                }
            }
            if AudioObjectAddPropertyListenerBlock(id, &address, .main, block) == noErr {
                watched[id, default: []].append((address, block))
            }
        }
    }

    /// Coalesces bursts of notifications into one pass.
    private func scheduleRefresh() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.pending = false
            self?.refresh()
        }
    }

    private func refresh() {
        // Drop bookkeeping for objects that no longer exist; Core Audio removes their listeners.
        let alive = Set([HAL.system]
            + HAL.ids(HAL.system, HAL.address(kAudioHardwarePropertyDevices))
            + HAL.ids(HAL.system, HAL.address(kAudioHardwarePropertyProcessObjectList)))
        watched = watched.filter { alive.contains($0.key) }

        permission = AudioPermission.status
        let out = readLevel(.output), inp = readLevel(.input), list = readApps()
        for device in out.devices { watch(device.id, [HAL.address(kAudioDevicePropertyNominalSampleRate)]) }
        if out != output { output = out }
        if inp != input { input = inp }
        if list != apps { apps = list }
        reconcile()
    }
}
