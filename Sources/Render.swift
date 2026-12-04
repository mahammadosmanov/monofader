import CoreAudio
import Foundation

/// Shared with the audio thread. Aligned 32-bit stores cannot tear, so no lock is needed.
struct RenderState {
    var target: Float
    var current: Float
    var envelope: Float = 0
    /// Per-sample decay of the limiter envelope.
    var release: Float
    var callbacks: Float = 0
    var peak: Float = 0
    /// EQ filters, fixed for the life of a tap. Release with deallocate().
    let sections: UnsafeMutablePointer<Section>?
    let sectionCount: Int
    let boosts: Bool

    func deallocate() { sections?.deallocate() }

    init(gain: Float, sampleRate: Double, eq: EQ = .flat) {
        let filters = eq.bands.map { $0.section(sampleRate: max(sampleRate, 8000)) }
        sectionCount = filters.count
        boosts = eq.boosts
        if filters.isEmpty {
            sections = nil
        } else {
            let memory = UnsafeMutablePointer<Section>.allocate(capacity: filters.count)
            memory.initialize(from: filters, count: filters.count)
            sections = memory
        }
        target = gain
        current = gain
        release = Float(exp(-1 / (0.16 * max(sampleRate, 8000))))
    }
}

let limiterCeiling: Float = 0.944

/// Realtime thread: no allocation, locks, or logging. Core Audio's canonical
/// stream format is 32-bit float. The stereo tap goes to the first two output
/// channels; a mono output gets the average. Boost is limited, not clipped.
func render(_ input: UnsafePointer<AudioBufferList>, _ output: UnsafeMutablePointer<AudioBufferList>,
            skip: Int, state: UnsafeMutablePointer<RenderState>) {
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
    guard frames > 0 else { return }

    state.pointee.callbacks += 1
    if state.pointee.peak == 0 { // scan only until the first audible buffer
        for i in 0..<frames * inChannels where source[i] != 0 { state.pointee.peak = abs(source[i]); break }
    }

    var totalChannels = 0
    for buffer in outputs { totalChannels += Int(buffer.mNumberChannels) }

    let start = state.pointee.current, end = state.pointee.target
    let step = (end - start) / Float(frames) // ramp across the buffer to avoid clicks
    let release = state.pointee.release
    var envelope = state.pointee.envelope
    let sections = state.pointee.sections, sectionCount = state.pointee.sectionCount, boosts = state.pointee.boosts
    for frame in 0..<frames {
        let gain = start + step * Float(frame + 1)
        var left = source[frame * inChannels]
        var right = inChannels > 1 ? source[frame * inChannels + 1] : left
        if let sections {
            for i in 0..<sectionCount { sections[i].process(&left, &right) }
        }
        left *= gain
        right *= gain
        // One factor for both channels keeps the stereo image: instant attack, slow release.
        envelope = max(abs(left), abs(right), envelope * release)
        if gain > 1 || boosts, envelope > limiterCeiling {
            let limit = limiterCeiling / envelope
            left *= limit
            right *= limit
        }
        var first = 0
        for buffer in outputs {
            let channels = Int(buffer.mNumberChannels)
            defer { first += channels }
            guard channels > 0, let data = buffer.mData,
                  frame < Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * channels) else { continue }
            let destination = data.assumingMemoryBound(to: Float.self)
            for channel in 0..<channels where first + channel < 2 {
                let sample = totalChannels == 1 ? (left + right) * 0.5 : (first + channel == 0 ? left : right)
                destination[frame * channels + channel] = max(-1, min(1, sample))
            }
        }
    }
    // Decaying filter state turns into denormal floats in silence, which are slow on Intel.
    if let sections {
        for i in 0..<sectionCount { sections[i].flush() }
    }
    state.pointee.current = end
    state.pointee.envelope = envelope
}
