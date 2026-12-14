import Accelerate
import AVFoundation
import AudioToolbox
import MediaToolbox

/// Shared by player items and both export paths. A processing tap supports
/// amplification above unity, unlike AVAudioMix's 0...1 volume parameter.
nonisolated enum RecordingAudioGain {
    static func normalized(_ volume: Double) -> Double {
        volume.isFinite ? min(2, max(0, volume)) : 1
    }

    /// The parameters that apply `volume` to each track; empty at unity,
    /// which needs none. Shared with mixes that carry other tracks too.
    static func inputParameters(tracks: [AVAssetTrack], volume: Double) -> [AVMutableAudioMixInputParameters] {
        let gain = Float(normalized(volume))
        guard gain != 1 else { return [] }
        return tracks.map { track in
            let parameters = AVMutableAudioMixInputParameters(track: track)
            if gain <= 1 {
                parameters.setVolume(gain, at: .zero)
            } else {
                parameters.audioTapProcessor = makeTap(gain: gain)
            }
            return parameters
        }
    }

    private final class State {
        let gain: Float
        var format = AudioStreamBasicDescription()
        init(gain: Float) { self.gain = gain }
    }

    static func makeTap(gain: Float) -> MTAudioProcessingTap? {
        let storage = Unmanaged.passRetained(State(gain: gain)).toOpaque()
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: storage,
            init: { _, clientInfo, tapStorage in tapStorage.pointee = clientInfo },
            finalize: { tap in
                Unmanaged<State>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
            },
            prepare: { tap, _, format in
                let state = Unmanaged<State>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                state.format = format.pointee
            },
            unprepare: nil,
            process: { tap, frames, _, buffers, framesOut, flagsOut in
                let status = MTAudioProcessingTapGetSourceAudio(tap, frames, buffers, flagsOut, nil, framesOut)
                guard status == noErr else { framesOut.pointee = 0; return }
                let state = Unmanaged<State>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                let format = state.format
                for buffer in UnsafeMutableAudioBufferListPointer(buffers) {
                    guard let data = buffer.mData else { continue }
                    let bytes = Int(buffer.mDataByteSize)
                    if format.mFormatFlags & kAudioFormatFlagIsFloat != 0 {
                        if format.mBitsPerChannel == 32 {
                            let samples = data.assumingMemoryBound(to: Float.self)
                            for i in 0..<(bytes / 4) { samples[i] = min(1, max(-1, samples[i] * state.gain)) }
                        } else if format.mBitsPerChannel == 64 {
                            let samples = data.assumingMemoryBound(to: Double.self)
                            for i in 0..<(bytes / 8) { samples[i] = min(1, max(-1, samples[i] * Double(state.gain))) }
                        }
                    } else if format.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0 {
                        if format.mBitsPerChannel == 16 {
                            let samples = data.assumingMemoryBound(to: Int16.self)
                            for i in 0..<(bytes / 2) {
                                samples[i] = Int16(min(Double(Int16.max), max(Double(Int16.min), Double(samples[i]) * Double(state.gain))))
                            }
                        } else if format.mBitsPerChannel == 32 {
                            let samples = data.assumingMemoryBound(to: Int32.self)
                            for i in 0..<(bytes / 4) {
                                samples[i] = Int32(min(Double(Int32.max), max(Double(Int32.min), Double(samples[i]) * Double(state.gain))))
                            }
                        }
                    }
                }
            }
        )
        var tap: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks,
                                               kMTAudioProcessingTapCreationFlag_PostEffects, &tap)
        guard status == noErr else {
            Unmanaged<State>.fromOpaque(storage).release()
            return nil
        }
        return tap
    }

    // MARK: Envelope

    /// A stretch of a track and the gain it plays at, sliding evenly from
    /// `startGain` to `endGain`.
    struct EnvelopeSpan: Sendable {
        var start: TimeInterval
        var end: TimeInterval
        var startGain: Float
        var endGain: Float
    }

    private final class EnvelopeState {
        let spans: [EnvelopeSpan]
        /// Spans whose gain never changes across them. A run of frames
        /// inside one takes a single lookup instead of one per frame.
        let isFlat: [Bool]
        /// True when every span ends before the next begins. Only then is
        /// a lookup's answer independent of where the cursor stood, which
        /// the flat-run shortcut relies on.
        let isOrdered: Bool
        var format = AudioStreamBasicDescription()
        /// Where the last lookup landed; audio arrives in order, so the
        /// next one is almost always the same span or the one after.
        var cursor = 0
        /// Each frame's gain for the buffer being processed, and the same
        /// widened for 64-bit audio. Sized in `prepare`, so the render
        /// callback never allocates.
        private(set) var capacity = 0
        private(set) var gains = UnsafeMutablePointer<Float>.allocate(capacity: 0)
        private(set) var wideGains = UnsafeMutablePointer<Double>.allocate(capacity: 0)

        init(spans: [EnvelopeSpan]) {
            self.spans = spans
            // -0 is left out: -0 + 0 is +0, so the ramp formula would not
            // return it unchanged.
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
            // Between two sounds there is nothing to play; before the
            // first and after the last, hold the nearest level.
            if time <= span.start { return span.startGain }
            if time >= span.end { return span.endGain }
            let progress = Float((time - span.start) / max(span.end - span.start, 0.000_001))
            return span.startGain + (span.endGain - span.startGain) * progress
        }

        /// Fills `gains[0..<count]` with the gain of frames `first...`,
        /// frame `f` sounding at `start + f * step`: exactly what calling
        /// `gain(at:)` for each frame gives. Reports whether any frame is
        /// at unity (left untouched) and whether any is not.
        func fillGains(first: Int, count: Int, start: Double, step: Double) -> (hasUnity: Bool, hasChange: Bool) {
            var hasUnity = false, hasChange = false
            var frame = 0
            while frame < count {
                let level = gain(at: start + Double(first + frame) * step)
                var end = frame + 1
                if isOrdered, !spans.isEmpty, isFlat[cursor] {
                    if cursor == spans.count - 1 {
                        // The last span holds its level for good.
                        end = count
                    } else {
                        // Every later frame before this span's end lands
                        // in it too. Guess where that is, then settle it
                        // with the same arithmetic the lookup uses.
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

    /// Calls `body` with each run `lower..<upper` of frames whose gain
    /// isn't 1. Unity frames are skipped, not multiplied by 1, so samples
    /// beyond -1...1 pass through them unclamped, as they always have.
    private static func forEachChangedRun(_ gains: UnsafePointer<Float>, count: Int, hasUnity: Bool,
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

    /// A tap that plays a track at a gain that changes over time, exact to
    /// the sample. The mix's own volume ramps can't do this: they smear a
    /// change over the audio around it, so a muted clip would fade into its
    /// neighbour instead of ending at the cut. Gains above 1 amplify.
    static func makeEnvelopeTap(spans: [EnvelopeSpan]) -> MTAudioProcessingTap? {
        let sorted = spans.filter { $0.end > $0.start }.sorted { $0.start < $1.start }
        let storage = Unmanaged.passRetained(EnvelopeState(spans: sorted)).toOpaque()
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: storage,
            init: { _, clientInfo, tapStorage in tapStorage.pointee = clientInfo },
            finalize: { tap in
                Unmanaged<EnvelopeState>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
            },
            prepare: { tap, maxFrames, format in
                let state = Unmanaged<EnvelopeState>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                state.format = format.pointee
                state.reserve(frames: Int(maxFrames))
            },
            unprepare: nil,
            process: { tap, frames, _, buffers, framesOut, flagsOut in
                var range = CMTimeRange.invalid
                let status = MTAudioProcessingTapGetSourceAudio(tap, frames, buffers, flagsOut, &range, framesOut)
                guard status == noErr else { framesOut.pointee = 0; return }
                let count = Int(framesOut.pointee)
                guard count > 0, range.start.isNumeric else { return }
                let state = Unmanaged<EnvelopeState>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                let format = state.format
                let start = range.start.seconds
                let duration = range.duration.isNumeric && range.duration.seconds > 0
                    ? range.duration.seconds
                    : Double(count) / max(format.mSampleRate, 1)
                let step = duration / Double(count)
                let isFloat = format.mFormatFlags & kAudioFormatFlagIsFloat != 0
                let isSigned = format.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0
                let bits = format.mBitsPerChannel

                let bytesPerSample = Int(bits / 8)
                guard bytesPerSample > 0 else { return }
                let bufferList = UnsafeMutableAudioBufferListPointer(buffers)

                // Gains are worked out once per frame and shared by every
                // buffer (one per channel when non-interleaved), in chunks
                // as long as the scratch space prepared for them.
                let chunkLength = max(state.capacity, 1)
                var chunkStart = 0
                while chunkStart < count {
                    let chunkCount = min(chunkLength, count - chunkStart)
                    let (hasUnity, hasChange) = state.fillGains(first: chunkStart, count: chunkCount,
                                                                start: start, step: step)
                    chunkStart += chunkCount
                    guard hasChange else { continue }
                    let first = chunkStart - chunkCount
                    let gains = state.gains

                    for buffer in bufferList {
                        guard let data = buffer.mData else { continue }
                        let channels = max(1, Int(buffer.mNumberChannels))
                        let available = Int(buffer.mDataByteSize) / (bytesPerSample * channels)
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
                                // Integer audio stays scalar (see `makeTap`).
                                for frame in lower..<upper {
                                    let gain = gains[frame]
                                    for channel in 0..<channels {
                                        let index = base + frame * channels + channel
                                        if isSigned, bits == 16 {
                                            let samples = data.assumingMemoryBound(to: Int16.self)
                                            samples[index] = Int16(min(Double(Int16.max), max(Double(Int16.min), Double(samples[index]) * Double(gain))))
                                        } else if isSigned, bits == 32 {
                                            let samples = data.assumingMemoryBound(to: Int32.self)
                                            samples[index] = Int32(min(Double(Int32.max), max(Double(Int32.min), Double(samples[index]) * Double(gain))))
                                        } else if gain < 0.000_1 {
                                            // A format this can't scale still goes
                                            // silent where it should: mute must never
                                            // let sound through.
                                            memset(data + index * bytesPerSample, 0, bytesPerSample)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        )
        var tap: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks,
                                               kMTAudioProcessingTapCreationFlag_PostEffects, &tap)
        guard status == noErr else {
            Unmanaged<EnvelopeState>.fromOpaque(storage).release()
            return nil
        }
        return tap
    }
}
