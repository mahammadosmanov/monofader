import Foundation

/// Fixed tone curves. Filters follow the W3C Audio EQ Cookbook:
/// https://www.w3.org/TR/audio-eq-cookbook/
enum EQ: String, Codable, CaseIterable {
    case flat, moreBass, lessBass, moreTreble, voice

    var title: String {
        switch self {
        case .flat: "Flat"
        case .moreBass: "More bass"
        case .lessBass: "Less bass"
        case .moreTreble: "More treble"
        case .voice: "Voice"
        }
    }

    var bands: [Band] {
        switch self {
        case .flat: []
        case .moreBass: [Band(.lowShelf, 120, 6)]
        case .lessBass: [Band(.lowShelf, 120, -8)]
        case .moreTreble: [Band(.highShelf, 6000, 6)]
        case .voice: [Band(.lowShelf, 150, -6), Band(.peak, 2500, 4), Band(.highShelf, 8000, -3)]
        }
    }

    var boosts: Bool { bands.contains { $0.decibels > 0 } }
}

struct Band {
    enum Kind { case lowShelf, peak, highShelf }
    let kind: Kind
    let frequency: Double
    let decibels: Double

    init(_ kind: Kind, _ frequency: Double, _ decibels: Double) {
        (self.kind, self.frequency, self.decibels) = (kind, frequency, decibels)
    }

    func section(sampleRate: Double) -> Section {
        let a = pow(10, decibels / 40)
        let w = 2 * Double.pi * min(frequency, sampleRate * 0.45) / sampleRate
        let c = cos(w)
        let alpha = sin(w) / (2 * (kind == .peak ? 1 : 0.7071))
        let k = 2 * a.squareRoot() * alpha
        let b0, b1, b2, a0, a1, a2: Double
        switch kind {
        case .peak:
            (b0, b1, b2) = (1 + alpha * a, -2 * c, 1 - alpha * a)
            (a0, a1, a2) = (1 + alpha / a, -2 * c, 1 - alpha / a)
        case .lowShelf:
            (b0, b1, b2) = (a * ((a + 1) - (a - 1) * c + k), 2 * a * ((a - 1) - (a + 1) * c), a * ((a + 1) - (a - 1) * c - k))
            (a0, a1, a2) = ((a + 1) + (a - 1) * c + k, -2 * ((a - 1) + (a + 1) * c), (a + 1) + (a - 1) * c - k)
        case .highShelf:
            (b0, b1, b2) = (a * ((a + 1) + (a - 1) * c + k), -2 * a * ((a - 1) + (a + 1) * c), a * ((a + 1) + (a - 1) * c - k))
            (a0, a1, a2) = ((a + 1) - (a - 1) * c + k, 2 * ((a - 1) - (a + 1) * c), (a + 1) - (a - 1) * c - k)
        }
        return Section(b0: Float(b0 / a0), b1: Float(b1 / a0), b2: Float(b2 / a0), a1: Float(a1 / a0), a2: Float(a2 / a0))
    }
}

/// One biquad with its stereo delay line (transposed direct form II).
struct Section {
    let b0, b1, b2, a1, a2: Float
    var l1: Float = 0, l2: Float = 0, r1: Float = 0, r2: Float = 0

    mutating func flush() {
        if abs(l1) < 1e-15 { l1 = 0 }
        if abs(l2) < 1e-15 { l2 = 0 }
        if abs(r1) < 1e-15 { r1 = 0 }
        if abs(r2) < 1e-15 { r2 = 0 }
    }

    @inline(__always)
    mutating func process(_ left: inout Float, _ right: inout Float) {
        let l = b0 * left + l1
        l1 = b1 * left - a1 * l + l2
        l2 = b2 * left - a2 * l
        left = l
        let r = b0 * right + r1
        r1 = b1 * right - a1 * r + r2
        r2 = b2 * right - a2 * r
        right = r
    }
}
