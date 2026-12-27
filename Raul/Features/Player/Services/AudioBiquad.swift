import Foundation

struct AudioBiquad {
    var b0: Double
    var b1: Double
    var b2: Double
    var a1: Double
    var a2: Double

    static let identity = Self(b0: 1, b1: 0, b2: 0, a1: 0, a2: 0)

    static func highPass(frequency: Double, sampleRate: Double) -> Self {
        let omega = angularFrequency(frequency, sampleRate: sampleRate)
        let cosine = cos(omega)
        let alpha = sin(omega) / sqrt(2)
        return normalized(
            (1 + cosine) / 2, -(1 + cosine), (1 + cosine) / 2,
            1 + alpha, -2 * cosine, 1 - alpha
        )
    }

    static func peak(frequency: Double, gainDecibels: Double, q: Double, sampleRate: Double) -> Self {
        guard abs(gainDecibels) > 0.01 else { return .identity }
        let a = pow(10, gainDecibels / 40)
        let omega = angularFrequency(frequency, sampleRate: sampleRate)
        let cosine = cos(omega)
        let alpha = sin(omega) / (2 * q)
        return normalized(
            1 + alpha * a, -2 * cosine, 1 - alpha * a,
            1 + alpha / a, -2 * cosine, 1 - alpha / a
        )
    }

    static func shelf(frequency: Double, gainDecibels: Double, sampleRate: Double, high: Bool) -> Self {
        guard abs(gainDecibels) > 0.01 else { return .identity }
        let a = pow(10, gainDecibels / 40)
        let omega = angularFrequency(frequency, sampleRate: sampleRate)
        // A high shelf is a low shelf with the cosine mirrored.
        let cosine = high ? -cos(omega) : cos(omega)
        let mirror: Double = high ? -1 : 1
        let beta = 2 * sqrt(a) * sin(omega) / sqrt(2)
        return normalized(
            a * ((a + 1) - (a - 1) * cosine + beta),
            mirror * 2 * a * ((a - 1) - (a + 1) * cosine),
            a * ((a + 1) - (a - 1) * cosine - beta),
            (a + 1) + (a - 1) * cosine + beta,
            mirror * -2 * ((a - 1) + (a + 1) * cosine),
            (a + 1) + (a - 1) * cosine - beta
        )
    }

    /// Keeps the corner below Nyquist for low-sample-rate feeds.
    private static func angularFrequency(_ frequency: Double, sampleRate: Double) -> Double {
        let rate = max(sampleRate, 8_000)
        return 2 * Double.pi * min(frequency, rate * 0.45) / rate
    }

    private static func normalized(
        _ b0: Double, _ b1: Double, _ b2: Double,
        _ a0: Double, _ a1: Double, _ a2: Double
    ) -> Self {
        Self(b0: b0 / a0, b1: b1 / a0, b2: b2 / a0, a1: a1 / a0, a2: a2 / a0)
    }
}

struct AudioBiquadState {
    private var z1: Double = 0
    private var z2: Double = 0

    @inline(__always)
    mutating func process(_ input: Double, _ filter: AudioBiquad) -> Double {
        let output = filter.b0 * input + z1
        z1 = filter.b1 * input - filter.a1 * output + z2
        z2 = filter.b2 * input - filter.a2 * output
        return output
    }
}
