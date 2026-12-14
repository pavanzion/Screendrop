// Benchmarks the gain taps in Screendrop/RecordingAudioGain.swift: the old
// scalar per-sample loops against the vectorized rewrite, on the same input,
// and checks the outputs match bit for bit.
//
// Runs anywhere Swift does. Off macOS, Shim.swift stands in for vDSP, so the
// "after" numbers measure the rewrite's structure (one gain lookup per frame
// run, contiguous multiply + clamp) with auto-vectorized loops, NOT Apple's
// vDSP. See README.md.
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

// MARK: Simulated tap input

struct Buffer {
    var data: UnsafeMutableRawPointer
    var channels: Int
    var byteSize: Int
}

struct Format {
    var isFloat: Bool
    var isSigned: Bool
    var bits: Int
}

struct EnvelopeSpan {
    var start: Double
    var end: Double
    var startGain: Float
    var endGain: Float
}

// MARK: Before (verbatim logic from the scalar taps)

func constantBefore(_ buffers: [Buffer], format: Format, gain: Float) {
    for buffer in buffers {
        let data = buffer.data
        let bytes = buffer.byteSize
        if format.isFloat {
            if format.bits == 32 {
                let samples = data.assumingMemoryBound(to: Float.self)
                for i in 0..<(bytes / 4) { samples[i] = min(1, max(-1, samples[i] * gain)) }
            } else if format.bits == 64 {
                let samples = data.assumingMemoryBound(to: Double.self)
                for i in 0..<(bytes / 8) { samples[i] = min(1, max(-1, samples[i] * Double(gain))) }
            }
        }
    }
}

final class OldEnvelopeState {
    let spans: [EnvelopeSpan]
    var cursor = 0
    init(spans: [EnvelopeSpan]) { self.spans = spans }

    func gain(at time: Double) -> Float {
        guard !spans.isEmpty else { return 1 }
        if cursor >= spans.count || time < spans[cursor].start { cursor = 0 }
        while cursor < spans.count - 1, time >= spans[cursor].end { cursor += 1 }
        let span = spans[cursor]
        if time <= span.start { return span.startGain }
        if time >= span.end { return span.endGain }
        let progress = Float((time - span.start) / max(span.end - span.start, 0.000_001))
        return span.startGain + (span.endGain - span.startGain) * progress
    }
}

func envelopeBefore(_ buffers: [Buffer], format: Format, state: OldEnvelopeState, count: Int, start: Double, step: Double) {
    let isFloat = format.isFloat, isSigned = format.isSigned, bits = format.bits
    for buffer in buffers {
        let data = buffer.data
        let channels = max(1, buffer.channels)
        let bytesPerSample = bits / 8
        guard bytesPerSample > 0 else { continue }
        let available = buffer.byteSize / (bytesPerSample * channels)
        for frame in 0..<min(count, available) {
            let gain = state.gain(at: start + Double(frame) * step)
            if gain == 1 { continue }
            for channel in 0..<channels {
                let index = frame * channels + channel
                if isFloat, bits == 32 {
                    let samples = data.assumingMemoryBound(to: Float.self)
                    samples[index] = min(1, max(-1, samples[index] * gain))
                } else if isFloat, bits == 64 {
                    let samples = data.assumingMemoryBound(to: Double.self)
                    samples[index] = min(1, max(-1, samples[index] * Double(gain)))
                } else if isSigned, bits == 16 {
                    let samples = data.assumingMemoryBound(to: Int16.self)
                    samples[index] = Int16(min(Double(Int16.max), max(Double(Int16.min), Double(samples[index]) * Double(gain))))
                } else if gain < 0.000_1 {
                    memset(data + index * bytesPerSample, 0, bytesPerSample)
                }
            }
        }
    }
}

// MARK: After (same code as the rewritten taps, minus the Core Audio types)

/// The vDSP form of the constant tap. Measured, not shipped: the scalar
/// loop already vectorizes under -O and makes one pass where this makes two.
func constantAfter(_ buffers: [Buffer], format: Format, gain: Float) {
    for buffer in buffers {
        let data = buffer.data
        let bytes = buffer.byteSize
        if format.isFloat {
            var low: Float = -1, high: Float = 1, gain = gain
            if format.bits == 32 {
                let samples = data.assumingMemoryBound(to: Float.self)
                let length = vDSP_Length(bytes / 4)
                vDSP_vsmul(samples, 1, &gain, samples, 1, length)
                vDSP_vclip(samples, 1, &low, &high, samples, 1, length)
            } else if format.bits == 64 {
                let samples = data.assumingMemoryBound(to: Double.self)
                let length = vDSP_Length(bytes / 8)
                var wideGain = Double(gain), wideLow = -1.0, wideHigh = 1.0
                vDSP_vsmulD(samples, 1, &wideGain, samples, 1, length)
                vDSP_vclipD(samples, 1, &wideLow, &wideHigh, samples, 1, length)
            }
        }
    }
}

final class EnvelopeState {
    let spans: [EnvelopeSpan]
    let isFlat: [Bool]
    let isOrdered: Bool
    var cursor = 0
    var capacity = 0
    private(set) var gains = UnsafeMutablePointer<Float>.allocate(capacity: 0)
    private(set) var wideGains = UnsafeMutablePointer<Double>.allocate(capacity: 0)

    init(spans: [EnvelopeSpan]) {
        self.spans = spans
        isFlat = spans.map { $0.startGain == $0.endGain && !($0.startGain == 0 && $0.startGain.sign == .minus) }
        isOrdered = zip(spans, spans.dropFirst()).allSatisfy { $0.end <= $1.start }
        reserve(frames: 4096)
    }

    deinit {
        gains.deallocate()
        wideGains.deallocate()
    }

    func reserve(frames: Int) {
        guard frames > capacity else { return }
        gains.deallocate()
        wideGains.deallocate()
        gains = .allocate(capacity: frames)
        wideGains = .allocate(capacity: frames)
        capacity = frames
    }

    func gain(at time: Double) -> Float {
        guard !spans.isEmpty else { return 1 }
        if cursor >= spans.count || time < spans[cursor].start { cursor = 0 }
        while cursor < spans.count - 1, time >= spans[cursor].end { cursor += 1 }
        let span = spans[cursor]
        if time <= span.start { return span.startGain }
        if time >= span.end { return span.endGain }
        let progress = Float((time - span.start) / max(span.end - span.start, 0.000_001))
        return span.startGain + (span.endGain - span.startGain) * progress
    }

    func fillGains(first: Int, count: Int, start: Double, step: Double) -> (hasUnity: Bool, hasChange: Bool) {
        var hasUnity = false, hasChange = false
        var frame = 0
        while frame < count {
            let level = gain(at: start + Double(first + frame) * step)
            var end = frame + 1
            if isOrdered, !spans.isEmpty, isFlat[cursor] {
                if cursor == spans.count - 1 {
                    end = count
                } else {
                    let limit = spans[cursor].end
                    let estimate = ((limit - start) / step).rounded(.up) - Double(first)
                    var guess = estimate.isFinite ? Int(min(Double(count), max(Double(end), estimate))) : count
                    while guess > end, start + Double(first + guess - 1) * step >= limit { guess -= 1 }
                    while guess < count, start + Double(first + guess) * step < limit { guess += 1 }
                    end = guess
                }
            }
            if end - frame == 1 {
                gains[frame] = level
            } else {
                var value = level
                vDSP_vfill(&value, gains + frame, 1, vDSP_Length(end - frame))
            }
            if level == 1 { hasUnity = true } else { hasChange = true }
            frame = end
        }
        return (hasUnity, hasChange)
    }
}

func forEachChangedRun(_ gains: UnsafePointer<Float>, count: Int, hasUnity: Bool,
                       _ body: (_ lower: Int, _ upper: Int) -> Void) {
    guard hasUnity else { body(0, count); return }
    var frame = 0
    while frame < count {
        while frame < count, gains[frame] == 1 { frame += 1 }
        let lower = frame
        while frame < count, gains[frame] != 1 { frame += 1 }
        if frame > lower { body(lower, frame) }
    }
}

func envelopeAfter(_ bufferList: [Buffer], format: Format, state: EnvelopeState, count: Int, start: Double, step: Double) {
    let isFloat = format.isFloat, isSigned = format.isSigned, bits = format.bits
    let bytesPerSample = bits / 8
    guard bytesPerSample > 0 else { return }
    let chunkLength = max(state.capacity, 1)
    var chunkStart = 0
    while chunkStart < count {
        let chunkCount = min(chunkLength, count - chunkStart)
        let (hasUnity, hasChange) = state.fillGains(first: chunkStart, count: chunkCount, start: start, step: step)
        chunkStart += chunkCount
        guard hasChange else { continue }
        let first = chunkStart - chunkCount
        let gains = state.gains
        for buffer in bufferList {
            let data = buffer.data
            let channels = max(1, buffer.channels)
            let available = buffer.byteSize / (bytesPerSample * channels)
            let usable = min(chunkCount, available - first)
            guard usable > 0 else { continue }
            let base = first * channels
            forEachChangedRun(gains, count: usable, hasUnity: hasUnity) { lower, upper in
                let length = upper - lower
                let offset = base + lower * channels
                if isFloat, bits == 32 {
                    let samples = data.assumingMemoryBound(to: Float.self) + offset
                    for channel in 0..<channels {
                        vDSP_vmul(samples + channel, channels, gains + lower, 1,
                                  samples + channel, channels, vDSP_Length(length))
                    }
                    var low: Float = -1, high: Float = 1
                    vDSP_vclip(samples, 1, &low, &high, samples, 1, vDSP_Length(length * channels))
                } else if isFloat, bits == 64 {
                    let samples = data.assumingMemoryBound(to: Double.self) + offset
                    let wide = state.wideGains + lower
                    vDSP_vspdp(gains + lower, 1, wide, 1, vDSP_Length(length))
                    for channel in 0..<channels {
                        vDSP_vmulD(samples + channel, channels, wide, 1,
                                   samples + channel, channels, vDSP_Length(length))
                    }
                    var low = -1.0, high = 1.0
                    vDSP_vclipD(samples, 1, &low, &high, samples, 1, vDSP_Length(length * channels))
                } else {
                    for frame in lower..<upper {
                        let gain = gains[frame]
                        for channel in 0..<channels {
                            let index = base + frame * channels + channel
                            if isSigned, bits == 16 {
                                let samples = data.assumingMemoryBound(to: Int16.self)
                                samples[index] = Int16(min(Double(Int16.max), max(Double(Int16.min), Double(samples[index]) * Double(gain))))
                            } else if gain < 0.000_1 {
                                memset(data + index * bytesPerSample, 0, bytesPerSample)
                            }
                        }
                    }
                }
            }
        }
    }
}

// MARK: Harness

let sampleRate = 48_000.0
let framesPerBuffer = 4096
let seconds = 600.0
let totalFrames = Int(seconds * sampleRate)
let channelCount = 2

/// Deterministic noise in -1.25...1.25, so clamping and the unclamped
/// pass-through of unity frames both get exercised.
struct Noise {
    var state: UInt64 = 0x9E37_79B9_7F4A_7C15
    mutating func next() -> Float {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return (Float(state >> 40) / Float(1 << 24)) * 2.5 - 1.25
    }
}

/// One whole track as `channelCount` planes (non-interleaved) or one
/// interleaved plane, carved into 4096-frame tap calls.
struct Track<T> {
    var planes: [UnsafeMutablePointer<T>]
    let interleaved: Bool

    init(interleaved: Bool, make: () -> T) {
        self.interleaved = interleaved
        let planeCount = interleaved ? 1 : channelCount
        let perPlane = interleaved ? totalFrames * channelCount : totalFrames
        planes = (0..<planeCount).map { _ in
            let p = UnsafeMutablePointer<T>.allocate(capacity: perPlane)
            for i in 0..<perPlane { p[i] = make() }
            return p
        }
    }

    func copy() -> Track<T> {
        var other = self
        let perPlane = interleaved ? totalFrames * channelCount : totalFrames
        other.planes = planes.map { source in
            let p = UnsafeMutablePointer<T>.allocate(capacity: perPlane)
            p.update(from: source, count: perPlane)
            return p
        }
        return other
    }

    func buffers(frame: Int, count: Int) -> [Buffer] {
        let channels = interleaved ? channelCount : 1
        return planes.map { plane in
            Buffer(data: UnsafeMutableRawPointer(plane + frame * channels), channels: channels,
                   byteSize: count * channels * MemoryLayout<T>.stride)
        }
    }

    func free() { planes.forEach { $0.deallocate() } }
}

func bitsEqual<T>(_ a: Track<T>, _ b: Track<T>) -> (equal: Bool, mismatches: Int) {
    let bytes = (a.interleaved ? totalFrames * channelCount : totalFrames) * MemoryLayout<T>.stride
    var mismatches = 0
    for (x, y) in zip(a.planes, b.planes) where memcmp(x, y, bytes) != 0 {
        let xb = UnsafeRawPointer(x).assumingMemoryBound(to: UInt8.self)
        let yb = UnsafeRawPointer(y).assumingMemoryBound(to: UInt8.self)
        for i in 0..<bytes where xb[i] != yb[i] { mismatches += 1 }
    }
    return (mismatches == 0, mismatches)
}

func now() -> Double {
    var ts = timespec()
    clock_gettime(CLOCK_MONOTONIC, &ts)
    return Double(ts.tv_sec) + Double(ts.tv_nsec) / 1e9
}

/// Runs `body` over the whole track one tap call at a time; the best of
/// `repeats` runs, each on a fresh copy of the input.
func time<T>(_ source: Track<T>, repeats: Int, keep: inout Track<T>?,
             _ body: (_ buffers: [Buffer], _ firstFrame: Int, _ count: Int) -> Void) -> Double {
    var best = Double.infinity
    for run in 0..<repeats {
        let work = source.copy()
        let t0 = now()
        var frame = 0
        while frame < totalFrames {
            let count = min(framesPerBuffer, totalFrames - frame)
            body(work.buffers(frame: frame, count: count), frame, count)
            frame += count
        }
        best = min(best, now() - t0)
        if run == repeats - 1 { keep?.free(); keep = work } else { work.free() }
    }
    return best
}

/// A realistic envelope: 20 placements of 30 s, each a hold at its level
/// with a 4 ms ramp at every cut (StudioAudioComposer.cutRamp), and a
/// 1 s fade in and out on a few. Some hold at unity, some are muted.
func studioSpans() -> [EnvelopeSpan] {
    var spans: [EnvelopeSpan] = []
    let levels: [Float] = [0.8, 1, 0, 1.4, 0.5, 1, 0.25, 1, 0, 0.9]
    for index in 0..<20 {
        let start = Double(index) * 30, end = start + 30
        let level = levels[index % levels.count]
        let fadeIn = index % 4 == 0 ? 1.0 : 0.004
        let fadeOut = index % 5 == 0 ? 1.0 : 0.004
        spans.append(.init(start: start, end: start + fadeIn, startGain: 0, endGain: level))
        spans.append(.init(start: start + fadeIn, end: end - fadeOut, startGain: level, endGain: level))
        spans.append(.init(start: end - fadeOut, end: end, startGain: level, endGain: 0))
    }
    return spans
}

/// A stress envelope: 600 one-second fades (every frame on a ramp).
func rampSpans() -> [EnvelopeSpan] {
    (0..<600).map { (i: Int) -> EnvelopeSpan in
        let up = i % 2 == 0
        let low: Float = 0, high: Float = 1.5
        return EnvelopeSpan(start: Double(i), end: Double(i + 1), startGain: up ? low : high, endGain: up ? high : low)
    }
}

struct Row { var name: String; var before: Double; var after: Double; var match: String }
var rows: [Row] = []
let repeats = 5

func runConstant(interleaved: Bool) {
    var noise = Noise()
    let source = Track<Float>(interleaved: interleaved) { noise.next() }
    let format = Format(isFloat: true, isSigned: false, bits: 32)
    var a: Track<Float>?, b: Track<Float>?
    let before = time(source, repeats: repeats, keep: &a) { buffers, _, _ in constantBefore(buffers, format: format, gain: 1.5) }
    let after = time(source, repeats: repeats, keep: &b) { buffers, _, _ in constantAfter(buffers, format: format, gain: 1.5) }
    let check = bitsEqual(a!, b!)
    rows.append(Row(name: "Constant gain 1.5, Float32 \(interleaved ? "interleaved" : "non-interleaved")",
                    before: before, after: after, match: check.equal ? "bit-exact" : "\(check.mismatches) bytes differ"))
    source.free(); a!.free(); b!.free()
}

func runConstantDouble() {
    var noise = Noise()
    let source = Track<Double>(interleaved: false) { Double(noise.next()) }
    let format = Format(isFloat: true, isSigned: false, bits: 64)
    var a: Track<Double>?, b: Track<Double>?
    let before = time(source, repeats: repeats, keep: &a) { buffers, _, _ in constantBefore(buffers, format: format, gain: 1.5) }
    let after = time(source, repeats: repeats, keep: &b) { buffers, _, _ in constantAfter(buffers, format: format, gain: 1.5) }
    let check = bitsEqual(a!, b!)
    rows.append(Row(name: "Constant gain 1.5, Float64 non-interleaved", before: before, after: after,
                    match: check.equal ? "bit-exact" : "\(check.mismatches) bytes differ"))
    source.free(); a!.free(); b!.free()
}

func runEnvelope<T>(_ label: String, spans: [EnvelopeSpan], interleaved: Bool, format: Format, make: @escaping () -> T) {
    let source = Track<T>(interleaved: interleaved, make: make)
    let step = 1 / sampleRate
    var a: Track<T>?, b: Track<T>?
    let oldState = OldEnvelopeState(spans: spans)
    let before = time(source, repeats: repeats, keep: &a) { buffers, first, count in
        envelopeBefore(buffers, format: format, state: oldState, count: count, start: Double(first) / sampleRate, step: step)
    }
    let newState = EnvelopeState(spans: spans)
    let after = time(source, repeats: repeats, keep: &b) { buffers, first, count in
        envelopeAfter(buffers, format: format, state: newState, count: count, start: Double(first) / sampleRate, step: step)
    }
    let check = bitsEqual(a!, b!)
    rows.append(Row(name: label, before: before, after: after, match: check.equal ? "bit-exact" : "\(check.mismatches) bytes differ"))
    source.free(); a!.free(); b!.free()
}

runConstant(interleaved: false)
runConstant(interleaved: true)
runConstantDouble()
let f32 = Format(isFloat: true, isSigned: false, bits: 32)
do { var n = Noise(); runEnvelope("Envelope, Studio-like (60 spans), Float32 non-interleaved", spans: studioSpans(), interleaved: false, format: f32) { n.next() } }
do { var n = Noise(); runEnvelope("Envelope, Studio-like (60 spans), Float32 interleaved", spans: studioSpans(), interleaved: true, format: f32) { n.next() } }
do { var n = Noise(); runEnvelope("Envelope, all ramps (600 fades), Float32 non-interleaved", spans: rampSpans(), interleaved: false, format: f32) { n.next() } }
do { var n = Noise(); runEnvelope("Envelope, Studio-like, Float64 non-interleaved", spans: studioSpans(), interleaved: false,
                                  format: Format(isFloat: true, isSigned: false, bits: 64)) { Double(n.next()) } }
do { var n = Noise(); runEnvelope("Envelope, Studio-like, Int16 interleaved (scalar both)", spans: studioSpans(), interleaved: true,
                                  format: Format(isFloat: false, isSigned: true, bits: 16)) { Int16(truncatingIfNeeded: Int(n.next() * 30000)) } }

// MARK: Edge-case check

/// Random envelopes (gaps, spans shorter than a frame, unity holds, ramps,
/// an empty list), odd buffer lengths and timings, and a scratch space
/// smaller than the buffer so the chunked path runs. Old and new must agree
/// bit for bit.
func fuzz() -> (cases: Int, failures: Int) {
    var rng = Noise(state: 42)
    var failures = 0
    let cases = 3000
    for _ in 0..<cases {
        let interleaved = rng.next() > 0
        let channels = interleaved ? 2 : 1
        let planes = interleaved ? 1 : 2
        let calls = 6
        let framesPerCall = 1 + Int((rng.next() + 1.25) * 400)
        let total = calls * framesPerCall * channels
        let rate = [44_100.0, 48_000.0, 22_050.0][Int((rng.next() + 1.25) * 1.19)]
        let offset = Double(rng.next()) * 0.003
        let step = (Double(framesPerCall) / rate) / Double(framesPerCall)
        func callStart(_ call: Int) -> Double { offset + Double(call * framesPerCall) / rate }
        /// Half the envelopes put their boundaries exactly on frame times,
        /// computed as the tap computes them, to catch off-by-one ends.
        let snap = rng.next() > 0
        func snapped(_ time: Double) -> Double {
            guard snap else { return time }
            let frame = max(0, Int(((time - offset) * rate).rounded()))
            let call = min(calls - 1, frame / framesPerCall)
            return callStart(call) + Double(frame - call * framesPerCall) * step
        }

        var spans: [EnvelopeSpan] = []
        var t = Double(rng.next() + 1.25) * 0.01
        let spanCount = Int((rng.next() + 1.25) * 4)
        for _ in 0..<spanCount {
            let length = rng.next() > 0.8 ? 0.000_01 : Double(rng.next() + 1.26) * 0.004
            let flat = rng.next() > -0.25
            let pick: () -> Float = { let r = rng.next(); return r > 0.5 ? 1 : (r < -0.75 ? 0 : (r + 1.25) * 0.8) }
            let g0 = pick()
            let s0 = snapped(t), s1 = snapped(t + length)
            spans.append(.init(start: s0, end: s1, startGain: g0, endGain: flat ? g0 : pick()))
            t += length + (rng.next() > 0.3 ? 0 : Double(rng.next() + 1.25) * 0.002)
        }
        let sorted = spans.filter { $0.end > $0.start }.sorted { $0.start < $1.start }
        var a = (0..<planes).map { _ in (0..<total).map { _ in rng.next() } }
        var b = a
        let oldState = OldEnvelopeState(spans: sorted)
        let newState = EnvelopeState(spans: sorted)
        if rng.next() > 0 { newState.capacity = max(1, framesPerCall / 3) } // chunked path (scratch is 4096)
        let format = Format(isFloat: true, isSigned: false, bits: 32)
        for call in 0..<calls {
            let first = call * framesPerCall
            let start = callStart(call)
            a.withUnsafeMutableBufferPointer { pa in
                let buffers = pa.indices.map { i in
                    pa[i].withUnsafeMutableBufferPointer { Buffer(data: UnsafeMutableRawPointer($0.baseAddress! + first * channels), channels: channels, byteSize: framesPerCall * channels * 4) }
                }
                envelopeBefore(buffers, format: format, state: oldState, count: framesPerCall, start: start, step: step)
            }
            b.withUnsafeMutableBufferPointer { pb in
                let buffers = pb.indices.map { i in
                    pb[i].withUnsafeMutableBufferPointer { Buffer(data: UnsafeMutableRawPointer($0.baseAddress! + first * channels), channels: channels, byteSize: framesPerCall * channels * 4) }
                }
                envelopeAfter(buffers, format: format, state: newState, count: framesPerCall, start: start, step: step)
            }
        }
        let same = zip(a, b).allSatisfy { x, y in zip(x, y).allSatisfy { $0.bitPattern == $1.bitPattern } }
        if !same { failures += 1 }
    }
    return (cases, failures)
}

let fuzzResult = fuzz()
print("Edge-case check: \(fuzzResult.cases) random envelopes, \(fuzzResult.failures) mismatches.")
print("")
print("10 min of 48 kHz stereo in \(framesPerBuffer)-frame tap calls; best of \(repeats).")
print("")
print("| Case | Before (ms) | After (ms) | Speed-up | Output |")
print("| --- | ---: | ---: | ---: | --- |")
for row in rows {
    let b = (row.before * 1000 * 10).rounded() / 10, a = (row.after * 1000 * 10).rounded() / 10
    let s = (row.before / row.after * 10).rounded() / 10
    print("| \(row.name) | \(b) | \(a) | \(s)x | \(row.match) |")
}
