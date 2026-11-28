import Accelerate
import Foundation

/// Queue-confined acoustic clustering. Times are positions in the original 16 kHz stream.
final class SpeakerDiarizer {
    private static let size = 512
    private let fft = vDSP_create_fftsetup(9, FFTRadix(kFFTRadix2))!
    private var frame = [Float](repeating: 0, count: size)
    private var window = [Float](repeating: 0, count: size)
    private var real = [Float](repeating: 0, count: size)
    private var imag = [Float](repeating: 0, count: size)
    private var halfRate = [Float](repeating: 0, count: size / 2)
    private var correlation = [Float](repeating: 0, count: 108)
    private var fill = 0
    private var panSum: Float = 0

    // Ten log bands, log pitch, squared log pitch (converted to deviation), centroid, tilt and pan.
    private var sum = [Float](repeating: 0, count: 15)
    private let edges = [2, 6, 10, 16, 24, 34, 48, 68, 96, 144, 256]
    private var count = 0
    private var centroids: [[Float]] = []
    private var active: Int?
    private var lastVoiced: Double = -.infinity
    private var windowStart: Double = 0
    private var frameEnd: Double = 0

    private struct Turn {
        var start: Double
        var end: Double
        var voice: Int
    }
    private var turns: [Turn] = []

    init() {
        vDSP_hann_window(&window, vDSP_Length(Self.size), Int32(vDSP_HANN_NORM))
    }

    deinit { vDSP_destroy_fftsetup(fft) }

    func consume(_ samples: UnsafeBufferPointer<Float>, pan: Float = 0) {
        guard let base = samples.baseAddress else { return }
        var pos = 0
        while pos < samples.count {
            let n = min(Self.size - fill, samples.count - pos)
            frame.withUnsafeMutableBufferPointer { $0.baseAddress!.advanced(by: fill).update(from: base + pos, count: n) }
            fill += n
            panSum += pan * Float(n)
            pos += n
            if fill == Self.size {
                frameEnd += 0.032
                analyzeFrame()
                fill = 0
                panSum = 0
            }
        }
    }

    /// Close any short window at a known file boundary, keeping learned voices across the file.
    func beginSegment(at start: Double) {
        fill = 0
        panSum = 0
        frameEnd = start
        resetWindow()
        turns.removeAll(keepingCapacity: true)
    }

    func finishSegment(from start: Double) -> Int? {
        classifyWindow()
        return voice(from: start, through: frameEnd)
    }

    /// Weight by voiced overlap so delayed ASR finals retain their original speaker.
    func voice(from start: Double, through end: Double) -> Int? {
        var weights = [Double](repeating: 0, count: 8)
        for turn in turns.reversed() {
            if turn.end <= start { break }
            weights[turn.voice - 1] += max(0, min(end, turn.end) - max(start, turn.start))
        }
        if count > 0 {
            let candidate = closest(signature()).id ?? active ?? 1
            weights[candidate - 1] += max(0, min(end, lastVoiced) - max(start, windowStart))
        }
        guard let i = weights.indices.max(by: { weights[$0] < weights[$1] }), weights[i] > 0 else { return active }
        return i + 1
    }

    private func analyzeFrame() {
        let n = Self.size
        var rms: Float = 0
        vDSP_rmsqv(frame, 1, &rms, vDSP_Length(n))
        guard rms > 0.0025, let pitch = pitchEstimate() else {
            if frameEnd - lastVoiced >= 0.18 { classifyWindow() }
            return
        }
        if count == 0 { windowStart = frameEnd - 0.032 }
        vDSP_vmul(frame, 1, window, 1, &real, 1, vDSP_Length(n))
        vDSP_vclr(&imag, 1, vDSP_Length(n))
        real.withUnsafeMutableBufferPointer { re in
            imag.withUnsafeMutableBufferPointer { im in
                var z = DSPSplitComplex(realp: re.baseAddress!, imagp: im.baseAddress!)
                vDSP_fft_zip(fft, &z, 1, 9, FFTDirection(FFT_FORWARD))
            }
        }
        var total: Float = 0
        var moment: Float = 0
        var high: Float = 0
        var logs: Float = 0
        for band in 0..<10 {
            var energy: Float = 0
            for k in edges[band]..<edges[band + 1] {
                let power = real[k] * real[k] + imag[k] * imag[k]
                energy += power
                moment += power * Float(k)
            }
            total += energy
            if band >= 6 { high += energy }
            // Relative noise floor preserves gain invariance even in very quiet bands.
            let level = log(max(energy, rms * rms * 0.1))
            sum[band] += level
            logs += level
        }
        for band in 0..<10 { sum[band] -= logs / 10 }
        let f = log2(pitch / 150)
        sum[10] += f
        sum[11] += f * f
        sum[12] += log2(max(1, moment / max(total, 1e-12)))
        sum[13] += log2((high + total * 0.001) / max(total - high + total * 0.001, 1e-12))
        sum[14] += panSum / Float(n)
        lastVoiced = frameEnd
        count += 1
        if count >= 20 { classifyWindow() }
    }

    private func pitchEstimate() -> Float? {
        for i in halfRate.indices { halfRate[i] = (frame[2 * i] + frame[2 * i + 1]) * 0.5 }
        var best: Float = 0
        halfRate.withUnsafeBufferPointer { buffer in
            let x = buffer.baseAddress!
            for lag in 19...107 {
                let n = vDSP_Length(buffer.count - lag)
                var cross: Float = 0, a: Float = 0, b: Float = 0
                vDSP_dotpr(x, 1, x + lag, 1, &cross, n)
                vDSP_svesq(x, 1, &a, n)
                vDSP_svesq(x + lag, 1, &b, n)
                correlation[lag] = cross / max(1e-12, sqrt(a * b))
                if (20...106).contains(lag) { best = max(best, correlation[lag]) }
            }
        }
        guard best >= 0.60 else { return nil }
        for lag in 20...106 where correlation[lag] >= best * 0.93
            && correlation[lag] >= correlation[lag - 1] && correlation[lag] >= correlation[lag + 1] {
            return 8_000 / Float(lag)
        }
        return nil
    }

    private func signature() -> [Float] {
        var f = sum.map { $0 / Float(count) }
        f[11] = sqrt(max(0, f[11] - f[10] * f[10]))
        return f
    }

    private func distance(_ a: [Float], _ b: [Float]) -> Float {
        var bands: Float = 0
        for i in 0..<10 { bands += min(2, abs(a[i] - b[i]) / 3) }
        return 0.37 * bands / 10 + 0.33 * abs(a[10] - b[10])
            + 0.04 * abs(a[11] - b[11]) + 0.09 * abs(a[12] - b[12])
            + 0.05 * min(2, abs(a[13] - b[13]) / 3) + 0.12 * abs(a[14] - b[14])
    }

    private func closest(_ f: [Float]) -> (id: Int?, distance: Float) {
        var best: (Int?, Float) = (nil, .infinity)
        for i in centroids.indices {
            let cost = distance(f, centroids[i])
            if cost < best.1 { best = (i + 1, cost) }
        }
        return best
    }

    private var previousEnd: Double = -.infinity

    private func classifyWindow() {
        guard count > 0 else { return }
        let f = signature()
        let best = closest(f)
        let continuous = windowStart - previousEnd < 1.2
        let threshold: Float = continuous ? 0.47 : 0.40
        var id = best.id ?? 1
        if count >= 15 && centroids.count < 8 && best.distance > threshold {
            centroids.append(f)
            id = centroids.count
        } else if continuous, let active, active <= centroids.count,
                  distance(f, centroids[active - 1]) < min(threshold, best.distance + 0.09) {
            id = active
        }
        if count >= 15 && id <= centroids.count && distance(f, centroids[id - 1]) <= threshold {
            for i in f.indices { centroids[id - 1][i] += 0.12 * (f[i] - centroids[id - 1][i]) }
        }
        active = id
        if let last = turns.last, last.voice == id && windowStart - last.end < 0.12 {
            turns[turns.count - 1].end = lastVoiced
        } else {
            turns.append(Turn(start: windowStart, end: lastVoiced, voice: id))
        }
        if turns.count > 256 { turns.removeFirst(64) }
        previousEnd = lastVoiced
        resetWindow()
    }

    private func resetWindow() {
        count = 0
        for i in sum.indices { sum[i] = 0 }
    }
}
