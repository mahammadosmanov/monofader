import AppKit
import CoreAudio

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
    @Published private(set) var volumes: [String: Double]
    @Published private(set) var muted: Set<String>
    @Published private(set) var failed: Set<String> = []

    private var taps: [String: AppTap] = [:]
    private var tapOutput = ""
    /// Set once any tap delivers audio. From then on silence means silence, not a missing permission.
    private var permitted = false
    private var watched: [AudioObjectID: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)]] = [:]
    private var pending = false
    private let defaults = UserDefaults.standard

    init() {
        volumes = defaults.dictionary(forKey: "volumes") as? [String: Double] ?? [:]
        muted = Set(defaults.stringArray(forKey: "muted") ?? [])
        watch(HAL.system, [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice,
                           kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyProcessObjectList]
            .map { HAL.address($0) })
        // Aggregates can stall across sleep, so rebuild them on wake.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.retry() }
        }
        refresh()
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
        let id = Device.defaultID(direction)
        let value: UInt32 = level(direction).muted ? 0 : 1
        for element in Device.elements(id, kAudioDevicePropertyMute, direction) {
            HAL.set(id, HAL.address(kAudioDevicePropertyMute, direction.scope, element), value)
        }
        if direction == .output { output.muted = value == 1 } else { input.muted = value == 1 }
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

    func volume(_ id: String) -> Double { volumes[id] ?? 1 }

    func setVolume(_ value: Double, app id: String) {
        // Snap to 100 % so the app can return to its untouched route.
        volumes[id] = abs(value - 1) < 0.03 ? nil : value
        muted.remove(id)
        failed.remove(id)
        save()
        reconcile()
    }

    func toggleMute(app id: String) {
        if muted.remove(id) == nil { muted.insert(id) }
        failed.remove(id)
        save()
        reconcile()
    }

    func retry() {
        failed = []
        taps = [:]
        refresh()
    }

    func reset() {
        volumes = [:]
        muted = []
        save()
        retry()
    }

    private func save() {
        defaults.set(volumes, forKey: "volumes")
        defaults.set(Array(muted), forKey: "muted")
    }

    /// A tap exists only while an app differs from 100 % and unmuted.
    private func reconcile() {
        let outputID = output.selected
        guard let outputUID = HAL.string(outputID, kAudioDevicePropertyDeviceUID) else { taps = [:]; return }
        let rate = HAL.get(outputID, HAL.address(kAudioDevicePropertyNominalSampleRate), Double(0)) ?? 0
        let key = "\(outputUID) \(rate)"
        if key != tapOutput { taps = [:]; failed = []; tapOutput = key }
        taps = taps.filter { id, _ in apps.contains { $0.id == id } }
        for app in apps {
            let gain = muted.contains(app.id) ? 0 : Float(volume(app.id))
            if gain == 1 {
                taps[app.id] = nil
            } else if let tap = taps[app.id], tap.processes == app.processes {
                tap.gain = gain
                if app.isPlaying && !tap.verified { verify(app.id) }
            } else if !failed.contains(app.id) {
                taps[app.id] = nil
                taps[app.id] = AppTap(processes: app.processes, outputID: outputID, outputUID: outputUID, gain: gain)
                if taps[app.id] == nil { failed.insert(app.id) } else if app.isPlaying { verify(app.id) }
            }
        }
    }

    /// One check, not a poll: drop a tap that stays silent so the app is not left muted.
    private func verify(_ id: String) {
        guard let tap = taps[id] else { return }
        tap.verified = true
        permitted = permitted || taps.values.contains { $0.hasSignal }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self, weak tap] in
            guard let self, let tap, self.taps[id] === tap else { return }
            if tap.hasSignal { self.permitted = true }
            guard !self.permitted, self.apps.first(where: { $0.id == id })?.isPlaying == true else { return }
            self.taps[id] = nil
            self.failed.insert(id)
        }
    }

    func hasSignal(_ id: String) -> Bool? { taps[id]?.hasSignal }

    private func readApps() -> [AudioApp] {
        var found: [String: AudioApp] = [:]
        let own = ProcessInfo.processInfo.processIdentifier
        for object in HAL.ids(HAL.system, HAL.address(kAudioHardwarePropertyProcessObjectList)) {
            guard let pid = HAL.get(object, HAL.address(kAudioProcessPropertyPID), pid_t(0)), pid != own,
                  let app = Self.owner(of: pid), let id = app.bundleIdentifier,
                  id != Bundle.main.bundleIdentifier else { continue }
            watch(object, [HAL.address(kAudioProcessPropertyIsRunningOutput)])
            let playing = HAL.get(object, HAL.address(kAudioProcessPropertyIsRunningOutput), UInt32(0)) == 1
            if found[id] == nil {
                found[id] = AudioApp(id: id, name: app.localizedName ?? id, icon: app.icon, processes: [], isPlaying: false)
            }
            found[id]?.processes.append(object)
            if playing { found[id]?.isPlaying = true }
        }
        // Show apps that play now, or that carry a saved setting.
        return found.values
            .filter { $0.isPlaying || volumes[$0.id] != nil || muted.contains($0.id) }
            .map { var app = $0; app.processes.sort(); return app }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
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

        let out = readLevel(.output), inp = readLevel(.input), list = readApps()
        if out != output { output = out }
        if inp != input { input = inp }
        if list != apps { apps = list }
        reconcile()
    }
}
