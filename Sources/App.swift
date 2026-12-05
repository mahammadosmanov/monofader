import ServiceManagement
import SwiftUI

@main
struct MonofaderApp: App {
    @StateObject private var mixer = Mixer()
    @StateObject private var updates = Updates()

    var body: some Scene {
        MenuBarExtra {
            MixerView(mixer: mixer, updates: updates)
        } label: {
            Image(systemName: mixer.input.muted ? "mic.slash.fill" : "slider.vertical.3")
                .accessibilityLabel(mixer.input.muted ? "monofader, microphone muted" : "monofader")
        }
        .menuBarExtraStyle(.window)
    }
}

struct MixerView: View {
    @ObservedObject var mixer: Mixer
    @ObservedObject var updates: Updates
    @State private var presetName: String?
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            deviceSection("Output", mixer.output, .output, "speaker.wave.2.fill", "speaker.slash.fill")
            deviceSection("Input", mixer.input, .input, "mic.fill", "mic.slash.fill")
            Divider()
            VStack(spacing: 10) { ForEach(mixer.apps) { appRow($0) } }
            if !mixer.failed.isEmpty {
                HStack {
                    Text("Cannot control \(mixer.apps.filter { mixer.failed.contains($0.id) }.map(\.name).joined(separator: ", ")). Allow audio recording in System Settings.")
                        .font(.caption).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Retry") { mixer.retry() }
                }
            }
            Divider()
            if let version = updates.available {
                Button("Get monofader \(version)…") { updates.open() }.controlSize(.small)
            }
            presetBar
            footer
        }
        .padding(16)
        .frame(width: 364)
    }

    private func deviceSection(_ title: String, _ level: Level, _ direction: Direction, _ icon: String, _ mutedIcon: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker(title, selection: Binding(get: { level.selected }, set: { mixer.select($0, direction) })) {
                ForEach(level.devices) { Text($0.name).tag($0.id) }
            }
            HStack(spacing: 8) {
                muteButton(level.muted ? mutedIcon : icon, "Mute \(title.lowercased())") { mixer.toggleMute(direction) }
                    .disabled(!level.hasMute)
                if level.hasVolume {
                    Slider(value: Binding(get: { level.volume }, set: { mixer.setVolume($0, direction) }), in: 0...1)
                        .accessibilityLabel("\(title) volume")
                    percent(Double(level.volume))
                } else {
                    Text("This device has fixed volume").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                }
            }
        }
    }

    private func appRow(_ app: AudioApp) -> some View {
        let isMuted = mixer.isMuted(app.id)
        return HStack(spacing: 8) {
            Button { mixer.toggleMute(app: app.id) } label: {
                Image(nsImage: app.icon ?? NSImage())
                    .resizable().frame(width: 20, height: 20)
                    .saturation(isMuted ? 0 : 1)
                    .overlay { if isMuted { Image(systemName: "speaker.slash.fill").foregroundStyle(.primary) } }
                    .opacity(isMuted ? 0.6 : 1)
            }
            .buttonStyle(.plain)
            .help("\(isMuted ? "Unmute" : "Mute") \(app.name)")
            .accessibilityLabel("\(isMuted ? "Unmute" : "Mute") \(app.name)")
            Text(app.name).lineLimit(1).frame(width: 124, alignment: .leading).help(app.name)
                .foregroundStyle(app.isPlaying ? .primary : .secondary)
            Slider(value: Binding(get: { mixer.volume(app.id) }, set: { mixer.setVolume($0, app: app.id) }), in: 0...2)
                .accessibilityLabel("\(app.name) volume")
                .opacity(isMuted ? 0.4 : 1)
            percent(mixer.volume(app.id))
            routeMenu(app)
        }
    }

    private func routeMenu(_ app: AudioApp) -> some View {
        let route = mixer.settings[app.id]?.route
        let eq = mixer.settings[app.id]?.eq ?? .flat
        let changed = route != nil || eq != .flat
        return Menu {
            Picker("Output for \(app.name)", selection: Binding(get: { route }, set: { mixer.setRoute($0, app: app.id) })) {
                Text("System default").tag(String?.none)
                ForEach(mixer.output.devices) { Text($0.name).tag(String?.some($0.uid)) }
            }
            .pickerStyle(.inline)
            Picker("EQ", selection: Binding(get: { eq }, set: { mixer.setEQ($0, app: app.id) })) {
                ForEach(EQ.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline)
        } label: {
            Image(systemName: changed ? "hifispeaker.fill" : "hifispeaker")
                .foregroundStyle(changed ? Color.accentColor : Color.secondary)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 22)
        .help("Output and EQ for \(app.name)")
        .accessibilityLabel("Output and EQ for \(app.name)")
    }

    private func muteButton(_ icon: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).frame(width: 20, height: 20) }
            .buttonStyle(.plain).help(label).accessibilityLabel(label)
    }

    private func percent(_ value: Double) -> some View {
        Text("\(Int((value * 100).rounded()))%")
            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            .frame(width: 36, alignment: .trailing)
    }

    @ViewBuilder private var presetBar: some View {
        if let name = presetName {
            HStack {
                TextField("Preset name", text: Binding(get: { name }, set: { presetName = $0 }))
                    .onSubmit { mixer.savePreset(name); presetName = nil }
                Button("Save") { mixer.savePreset(name); presetName = nil }
                Button("Cancel") { presetName = nil }
            }
            .controlSize(.small)
        } else {
            let names = mixer.presets.keys.sorted()
            Menu("Presets") {
                ForEach(names, id: \.self) { name in Button(name) { mixer.applyPreset(name) } }
                if !names.isEmpty { Divider() }
                Button("Save Current…") { presetName = "" }
                if !names.isEmpty {
                    Menu("Delete") { ForEach(names, id: \.self) { name in Button(name) { mixer.deletePreset(name) } } }
                }
            }
            .controlSize(.small)
            .fixedSize()
        }
    }

    private var footer: some View {
        HStack {
            Toggle("Open at login", isOn: Binding(get: { launchAtLogin }, set: { on in
                if on { try? SMAppService.mainApp.register() } else { try? SMAppService.mainApp.unregister() }
                launchAtLogin = SMAppService.mainApp.status == .enabled
            }))
            .toggleStyle(.checkbox)
            Spacer()
            Menu {
                Text("monofader \(Updates.current)")
                if let status = updates.status { Text(status) }
                Button("Check for Updates") { Task { await updates.check() } }
                Toggle("Check Automatically", isOn: $updates.automatic)
                Divider()
                // A submenu, so one stray click cannot erase saved settings.
                Menu("Reset All App Settings") { Button("Reset Now", role: .destructive) { mixer.reset() } }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("More options")
            Button("Quit") { NSApp.terminate(nil) }.keyboardShortcut("q")
        }
        .controlSize(.small)
    }
}
