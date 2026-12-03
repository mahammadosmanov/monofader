import CoreAudio
import Foundation

/// Reroutes one app through a private tap + aggregate device and applies a gain.
/// Destroying it gives the app its original audio back.
final class AppTap {
    static let uidPrefix = "io.github.monofader.tap."

    let processes: [AudioObjectID]
    var verified = false
    /// Written by the main thread, read by the audio thread. An aligned 32-bit
    /// store cannot tear, so the render callback needs no lock.
    private let target = UnsafeMutablePointer<Float>.allocate(capacity: 1)
    private let current = UnsafeMutablePointer<Float>.allocate(capacity: 1)
    /// [callback count, input peak] for the one-shot health check.
    private let stats = UnsafeMutablePointer<Float>.allocate(capacity: 2)
    private var tap = AudioObjectID(0)
    private var aggregate = AudioObjectID(0)
    private var proc: AudioDeviceIOProcID?

    var gain: Float {
        get { target.pointee }
        set { target.pointee = newValue }
    }

    /// False when the tap delivers nothing: without audio permission it mutes the app and yields silence.
    var hasSignal: Bool { stats[0] > 0 && stats[1] > 0 }

    init?(processes: [AudioObjectID], outputID: AudioObjectID, outputUID: String, gain: Float) {
        self.processes = processes
        target.initialize(to: gain)
        current.initialize(to: gain)
        stats.initialize(repeating: 0, count: 2)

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
        let target = target, current = current, stats = stats
        let status = AudioDeviceCreateIOProcIDWithBlock(&proc, aggregate, nil) { _, input, _, output, _ in
            render(input, output, skip: skip, target: target, current: current, stats: stats)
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
        target.deallocate()
        current.deallocate()
        stats.deallocate()
    }
}

/// Realtime thread: no allocation, locks, or logging. Core Audio's canonical
/// stream format is 32-bit float. The stereo tap goes to the first two output
/// channels; a mono output gets the average.
private func render(_ input: UnsafePointer<AudioBufferList>, _ output: UnsafeMutablePointer<AudioBufferList>,
                    skip: Int, target: UnsafeMutablePointer<Float>, current: UnsafeMutablePointer<Float>, stats: UnsafeMutablePointer<Float>) {
    let inputs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
    let outputs = UnsafeMutableAudioBufferListPointer(output)
    for buffer in outputs {
        if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
    }
    guard skip < inputs.count, let sourceData = inputs[skip].mData else { return }
    let inChannels = Int(inputs[skip].mNumberChannels)
    guard inChannels > 0 else { return }
    let source = sourceData.assumingMemoryBound(to: Float.self)
    let frames = Int(inputs[skip].mDataByteSize) / (MemoryLayout<Float>.size * inChannels)

    stats[0] += 1
    if stats[1] == 0 { // scan only until the first audible buffer
        for i in 0..<frames * inChannels where source[i] != 0 { stats[1] = abs(source[i]); break }
    }

    var totalChannels = 0
    for buffer in outputs { totalChannels += Int(buffer.mNumberChannels) }

    let start = current.pointee, end = target.pointee
    var first = 0
    for buffer in outputs {
        let channels = Int(buffer.mNumberChannels)
        defer { first += channels }
        guard channels > 0, let data = buffer.mData else { continue }
        let destination = data.assumingMemoryBound(to: Float.self)
        let count = min(frames, Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * channels))
        guard count > 0 else { continue }
        let step = (end - start) / Float(count)
        for channel in 0..<channels where first + channel < 2 {
            for frame in 0..<count {
                let left = source[frame * inChannels]
                let right = inChannels > 1 ? source[frame * inChannels + 1] : left
                let sample = totalChannels == 1 ? (left + right) * 0.5 : (first + channel == 0 ? left : right)
                // Ramp across the buffer to avoid clicks; clamp because boost can exceed full scale.
                destination[frame * channels + channel] = max(-1, min(1, sample * (start + step * Float(frame + 1))))
            }
        }
    }
    current.pointee = end
}
