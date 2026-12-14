// Portable stand-ins for the vDSP calls RecordingAudioGain uses, with the
// same signatures and the same element-wise arithmetic, so the tap code can
// be compiled and checked off macOS. Plain loops the optimizer vectorizes;
// they are a proxy for vDSP's speed, not a measurement of it.
#if canImport(Accelerate)
@_exported import Accelerate
#else
typealias vDSP_Length = UInt
typealias vDSP_Stride = Int

@inline(__always)
func vDSP_vmul(_ a: UnsafePointer<Float>, _ ia: vDSP_Stride, _ b: UnsafePointer<Float>, _ ib: vDSP_Stride,
               _ c: UnsafeMutablePointer<Float>, _ ic: vDSP_Stride, _ n: vDSP_Length) {
    if ia == 1, ib == 1, ic == 1 {
        for i in 0..<Int(n) { c[i] = a[i] * b[i] }
    } else {
        for i in 0..<Int(n) { c[i * ic] = a[i * ia] * b[i * ib] }
    }
}

@inline(__always)
func vDSP_vmulD(_ a: UnsafePointer<Double>, _ ia: vDSP_Stride, _ b: UnsafePointer<Double>, _ ib: vDSP_Stride,
                _ c: UnsafeMutablePointer<Double>, _ ic: vDSP_Stride, _ n: vDSP_Length) {
    if ia == 1, ib == 1, ic == 1 {
        for i in 0..<Int(n) { c[i] = a[i] * b[i] }
    } else {
        for i in 0..<Int(n) { c[i * ic] = a[i * ia] * b[i * ib] }
    }
}

@inline(__always)
func vDSP_vsmul(_ a: UnsafePointer<Float>, _ ia: vDSP_Stride, _ b: UnsafePointer<Float>,
                _ c: UnsafeMutablePointer<Float>, _ ic: vDSP_Stride, _ n: vDSP_Length) {
    let s = b.pointee
    for i in 0..<Int(n) { c[i * ic] = a[i * ia] * s }
}

@inline(__always)
func vDSP_vsmulD(_ a: UnsafePointer<Double>, _ ia: vDSP_Stride, _ b: UnsafePointer<Double>,
                 _ c: UnsafeMutablePointer<Double>, _ ic: vDSP_Stride, _ n: vDSP_Length) {
    let s = b.pointee
    for i in 0..<Int(n) { c[i * ic] = a[i * ia] * s }
}

/// vDSP_vclip's documented rule: below low → low, above high → high.
@inline(__always)
func vDSP_vclip(_ a: UnsafePointer<Float>, _ ia: vDSP_Stride, _ low: UnsafePointer<Float>, _ high: UnsafePointer<Float>,
                _ c: UnsafeMutablePointer<Float>, _ ic: vDSP_Stride, _ n: vDSP_Length) {
    let lo = low.pointee, hi = high.pointee
    for i in 0..<Int(n) { let v = a[i * ia]; c[i * ic] = v < lo ? lo : (v > hi ? hi : v) }
}

@inline(__always)
func vDSP_vclipD(_ a: UnsafePointer<Double>, _ ia: vDSP_Stride, _ low: UnsafePointer<Double>, _ high: UnsafePointer<Double>,
                 _ c: UnsafeMutablePointer<Double>, _ ic: vDSP_Stride, _ n: vDSP_Length) {
    let lo = low.pointee, hi = high.pointee
    for i in 0..<Int(n) { let v = a[i * ia]; c[i * ic] = v < lo ? lo : (v > hi ? hi : v) }
}

@inline(__always)
func vDSP_vfill(_ a: UnsafePointer<Float>, _ c: UnsafeMutablePointer<Float>, _ ic: vDSP_Stride, _ n: vDSP_Length) {
    let v = a.pointee
    for i in 0..<Int(n) { c[i * ic] = v }
}

@inline(__always)
func vDSP_vspdp(_ a: UnsafePointer<Float>, _ ia: vDSP_Stride, _ c: UnsafeMutablePointer<Double>, _ ic: vDSP_Stride, _ n: vDSP_Length) {
    for i in 0..<Int(n) { c[i * ic] = Double(a[i * ia]) }
}
#endif
