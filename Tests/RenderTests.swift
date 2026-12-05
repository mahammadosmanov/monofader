import CoreAudio
import XCTest
@testable import monofader

final class RenderTests: XCTestCase {
    /// Runs one buffer through render and returns each output buffer's samples.
    private func run(_ inputs: [(channels: Int, samples: [Float])], outputs: [Int], skip: Int = 0,
                     gain: Float, frames: Int, eq: EQ = .flat) -> [[Float]] {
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
        state.initialize(to: RenderState(gain: gain, sampleRate: 48000, eq: eq))
        defer {
            for buffer in input { buffer.mData?.deallocate() }
            for buffer in output { buffer.mData?.deallocate() }
            free(input.unsafeMutablePointer)
            free(output.unsafeMutablePointer)
            state.pointee.deallocate()
            state.deallocate()
        }
        render(input.unsafePointer, output.unsafeMutablePointer, skip: skip, state: state)
        return output.map { Array(UnsafeBufferPointer(start: $0.mData!.assumingMemoryBound(to: Float.self), count: Int($0.mDataByteSize) / 4)) }
    }

    /// Steady-state gain of a sine through render with the given EQ.
    private func response(_ eq: EQ, hertz: Double, amplitude: Float = 0.1) -> Float {
        let frames = 48000
        let samples = (0..<frames).flatMap { i -> [Float] in
            let value = amplitude * Float(sin(2 * Double.pi * hertz * Double(i) / 48000))
            return [value, value]
        }
        // RMS, because the sampled peak of a high sine depends on its phase.
        let tail = run([(2, samples)], outputs: [2], gain: 1, frames: frames, eq: eq)[0].suffix(9600)
        return (tail.map { $0 * $0 }.reduce(0, +) / Float(tail.count)).squareRoot() * Float(2).squareRoot() / amplitude
    }

    func testEQShapesOnlyItsBand() {
        XCTAssertEqual(response(.moreBass, hertz: 20), 1.995, accuracy: 0.05)
        XCTAssertEqual(response(.moreBass, hertz: 5000), 1, accuracy: 0.02)
        XCTAssertEqual(response(.moreTreble, hertz: 16000), 1.995, accuracy: 0.06)
        XCTAssertEqual(response(.lessBass, hertz: 20), 0.398, accuracy: 0.02)
        XCTAssertEqual(response(.voice, hertz: 2500), 1.58, accuracy: 0.1)
    }

    func testBoostingEQIsLimitedAtUnityGain() {
        XCTAssertLessThanOrEqual(response(.moreBass, hertz: 40, amplitude: 0.9) * 0.9, 1) // sine RMS * √2 after limiting
    }

    func testMigrationKeepsOldSettings() {
        let result = AppSettings.migrate(volumes: ["a": 0.5, "b": 0.3], muted: ["a"], routes: ["b": "speaker"], defaultUID: "headset")
        XCTAssertEqual(result["a"], AppSettings(volumes: ["headset": 0.5], muted: true))
        XCTAssertEqual(result["b"], AppSettings(volumes: ["speaker": 0.3], route: "speaker"))
    }

    func testOnlyANewerReleaseIsAnUpdate() {
        XCTAssertEqual(Updates.newer("v0.10.0", than: "0.9.0"), "0.10.0")
        XCTAssertNil(Updates.newer("v0.4.0", than: "0.4.0"))
        XCTAssertNil(Updates.newer("v0.3.2", than: "0.4.0"))
        XCTAssertNil(Updates.newer("nightly", than: "0.4.0"))
    }

    func testTinyFilterStateIsFlushed() {
        var section = EQ.moreBass.bands[0].section(sampleRate: 48000)
        (section.l1, section.l2, section.r1, section.r2) = (1e-20, -1e-30, 0.5, 1e-16)
        section.flush()
        XCTAssertEqual([section.l1, section.l2, section.r1, section.r2], [0, 0, 0.5, 0])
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
