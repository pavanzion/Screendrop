# Audio gain benchmark

Times the gain taps in `Screendrop/RecordingAudioGain.swift` before and after
the envelope tap moved to vDSP, and checks they produce the same bits.

```sh
Benchmarks/AudioGain/run.sh            # macOS: links the real Accelerate
docker run --rm -v "$PWD":/src -w /src swift:6.2-noble Benchmarks/AudioGain/run.sh
OPT=-Onone Benchmarks/AudioGain/run.sh # Debug-like build
```

`main.swift` carries a copy of the old scalar loops and of the new code
(the same logic, minus the Core Audio types). Off macOS, `Shim.swift` stands
in for the vDSP calls with plain loops the compiler vectorizes, so Linux
numbers measure the new code's structure, not Apple's vDSP. Keep the copy in
step with the app if the tap changes.

It runs two things:

- **Edge-case check.** 3,000 random envelopes (gaps, spans shorter than a
  frame, unity holds, mutes, ramps, boundaries landing exactly on frame
  times), interleaved and planar buffers, odd buffer lengths, three sample
  rates, and a scratch space smaller than the buffer. Old and new must match
  bit for bit. Changing `<` to `<=` at a span end makes it fail.
- **Timing.** 10 minutes of 48 kHz stereo in 4,096-frame tap calls, best of
  five, each run on a fresh copy of the input. Samples are noise in
  -1.25...1.25, so clamping and the unclamped pass-through of unity frames
  both run.

## Results (Linux x86-64, Swift 6.2.4, -O, vDSP shim)

| Case | Before (ms) | After (ms) | Speed-up | Output |
| --- | ---: | ---: | ---: | --- |
| Constant gain 1.5, Float32 non-interleaved | 22.2 | 29.2 | 0.8x | bit-exact |
| Constant gain 1.5, Float32 interleaved | 22.2 | 26.9 | 0.8x | bit-exact |
| Constant gain 1.5, Float64 non-interleaved | 47.4 | 54.2 | 0.9x | bit-exact |
| Envelope, Studio-like (60 spans), Float32 non-interleaved | 280.3 | 23.5 | 11.9x | bit-exact |
| Envelope, Studio-like (60 spans), Float32 interleaved | 175.0 | 32.8 | 5.3x | bit-exact |
| Envelope, all ramps (600 fades), Float32 non-interleaved | 285.3 | 146.4 | 1.9x | bit-exact |
| Envelope, Studio-like, Float64 non-interleaved | 301.9 | 43.4 | 7.0x | bit-exact |
| Envelope, Studio-like, Int16 interleaved (scalar both) | 266.1 | 125.7 | 2.1x | bit-exact |

The constant tap was left scalar: its loop already vectorizes under -O and
makes one pass, where multiply-then-clip makes two. It is also unused today.

Most of the envelope's gain comes from looking a flat span's gain up once
per run of frames, and once per frame rather than once per frame per
channel buffer, not from the arithmetic. The all-ramps case, where every
frame still needs its own lookup, shows the floor.

**Not measured:** Apple's vDSP on macOS. Run `run.sh` on a Mac for those
numbers.
