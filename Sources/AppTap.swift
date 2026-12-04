import CoreAudio
import Foundation

/// Reroutes one app through a private tap + aggregate device and applies a gain.
/// Destroying it gives the app its original audio back.
final class AppTap {
    static let uidPrefix = "io.github.monofader.tap."

    let processes: [AudioObjectID]
    /// Device UID and sample rate this tap was built for.
    let key: String
    let eq: EQ
    var verified = false
    private let state = UnsafeMutablePointer<RenderState>.allocate(capacity: 1)
    private var tap = AudioObjectID(0)
    private var aggregate = AudioObjectID(0)
    private var proc: AudioDeviceIOProcID?

    var gain: Float {
        get { state.pointee.target }
        set { state.pointee.target = newValue }
    }

    /// False when the tap delivers nothing: without audio permission it mutes the app and yields silence.
    var hasSignal: Bool { state.pointee.callbacks > 0 && state.pointee.peak > 0 }

    static func key(_ id: AudioObjectID, _ uid: String) -> String {
        "\(uid) \(HAL.get(id, HAL.address(kAudioDevicePropertyNominalSampleRate), Double(0)) ?? 0)"
    }

    init?(processes: [AudioObjectID], outputID: AudioObjectID, outputUID: String, gain: Float, eq: EQ) {
        self.eq = eq
        self.processes = processes
        key = Self.key(outputID, outputUID)
        let rate = HAL.get(outputID, HAL.address(kAudioDevicePropertyNominalSampleRate), Double(0)) ?? 48000
        state.initialize(to: RenderState(gain: gain, sampleRate: rate, eq: eq))

        let description = CATapDescription(stereoMixdownOfProcesses: processes)
        description.uuid = UUID()
        description.name = "monofader"
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        guard AudioHardwareCreateProcessTap(description, &tap) == noErr else { return nil }

        let composition: [String: Any] = [
            kAudioAggregateDeviceNameKey: "monofader",
            kAudioAggregateDeviceUIDKey: Self.uidPrefix + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString,
                                               kAudioSubTapDriftCompensationKey: true]],
        ]
        guard AudioHardwareCreateAggregateDevice(composition as CFDictionary, &aggregate) == noErr else { return nil }

        // A headset's own microphone streams come before the tap in the input list.
        let skip = HAL.ids(outputID, HAL.address(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput)).count
        let state = state
        let status = AudioDeviceCreateIOProcIDWithBlock(&proc, aggregate, nil) { _, input, _, output, _ in
            render(input, output, skip: skip, state: state)
        }
        guard status == noErr, AudioDeviceStart(aggregate, proc) == noErr else { return nil }
    }

    deinit {
        if let proc {
            AudioDeviceStop(aggregate, proc)
            AudioDeviceDestroyIOProcID(aggregate, proc)
        }
        if aggregate != 0 { AudioHardwareDestroyAggregateDevice(aggregate) }
        if tap != 0 { AudioHardwareDestroyProcessTap(tap) }
        state.pointee.deallocate()
        state.deallocate()
    }
}
