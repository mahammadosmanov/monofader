import CoreAudio
import XCTest
@testable import monofader

final class RenderTests: XCTestCase {
    /// Runs one buffer through render and returns each output buffer's samples.
    private func run(_ inputs: [(channels: Int, samples: [Float])], outputs: [Int], skip: Int = 0,
                     gain: Float, frames: Int) -> [[Float]] {
        func list(_ buffers: [(Int, [Float])]) -> UnsafeMutableAudioBufferListPointer {
            let result = AudioBufferList.allocate(maximumBuffers: buffers.count)
            for (index, (channels, samples)) in buffers.enumerated() {
                let data = UnsafeMutablePointer<Float>.allocate(capacity: samples.count)
                data.initialize(from: samples, count: samples.count)
                result[index] = AudioBuffer(mNumberChannels: UInt32(channels), mDataByteSize: UInt32(samples.count * 4), mData: data)
            }
            return result
        }
        let input = list(inputs.map { ($0.channels, $0.samples) })
        let output = list(outputs.map { ($0, [Float](repeating: 9, count: $0 * frames)) })
        let state = UnsafeMutablePointer<RenderState>.allocate(capacity: 1)
        state.initialize(to: RenderState(gain: gain, sampleRate: 48000))
        defer {
            for buffer in input { buffer.mData?.deallocate() }
            for buffer in output { buffer.mData?.deallocate() }
            free(input.unsafeMutablePointer)
            free(output.unsafeMutablePointer)
            state.deallocate()
        }
        render(input.unsafePointer, output.unsafeMutablePointer, skip: skip, state: state)
        return output.map { Array(UnsafeBufferPointer(start: $0.mData!.assumingMemoryBound(to: Float.self), count: Int($0.mDataByteSize) / 4)) }
    }

    func testGainAndMute() {
        XCTAssertEqual(run([(2, [0.4, -0.2])], outputs: [2], gain: 0.5, frames: 1), [[0.2, -0.1]])
        XCTAssertEqual(run([(2, [0.4, -0.2])], outputs: [2], gain: 0, frames: 1), [[0, 0]])
    }

    func testMonoOutputAveragesAndExtraChannelsStaySilent() {
        XCTAssertEqual(run([(2, [0.4, 0.2])], outputs: [1], gain: 1, frames: 1)[0][0], 0.3, accuracy: 1e-6)
        XCTAssertEqual(run([(2, [0.4, 0.2])], outputs: [4], gain: 1, frames: 1), [[0.4, 0.2, 0, 0]])
        XCTAssertEqual(run([(2, [0.4, 0.2])], outputs: [1, 1], gain: 1, frames: 1), [[0.4], [0.2]])
    }

    func testSkipsDeviceInputStreams() {
        XCTAssertEqual(run([(1, [0.9]), (2, [0.1, 0.1])], outputs: [2], skip: 1, gain: 1, frames: 1), [[0.1, 0.1]])
    }

    func testBoostIsLimitedAndKeepsBalance() {
        let loud = run([(2, [0.8, 0.4])], outputs: [2], gain: 2, frames: 1)[0]
        XCTAssertEqual(loud[0], limiterCeiling, accuracy: 1e-5)
        XCTAssertEqual(loud[1] / loud[0], 0.5, accuracy: 1e-5)
        XCTAssertEqual(run([(2, [0.01, 0.01])], outputs: [2], gain: 2, frames: 1)[0][0], 0.02, accuracy: 1e-7)
    }

    func testFullScaleAtUnityIsUntouched() {
        XCTAssertEqual(run([(2, [1, -1])], outputs: [2], gain: 1, frames: 1), [[1, -1]])
    }
}
