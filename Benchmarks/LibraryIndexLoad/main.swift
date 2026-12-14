// Standalone benchmark for CaptureLibraryIndexStore.loadAll(): the serial
// loop it replaced against the parallel decodeAll(_:). Never launches
// Screendrop or reads a real Library index; it writes synthetic index files
// to a temporary folder. The Codable types below copy the shape of
// CaptureAnalysis (CaptureLibraryAnalysis.swift) so the JSON and the decode
// work match the app's.
//
//   swiftc -O -parse-as-library main.swift -o bench && ./bench [--cold] [count...]
//
// Runs on macOS or Linux (swift:6.2 Docker image). --cold drops the page
// cache before every timed load; it needs Linux and root (a --privileged
// container). On macOS, `sudo purge` between runs is the nearest equivalent.
import Dispatch
import Foundation
import Synchronization

#if !canImport(ObjectiveC)
@inline(__always) func autoreleasepool<T>(invoking body: () throws -> T) rethrows -> T { try body() }
#endif

// MARK: - Copies of the app's types

enum CaptureCategory: String, Codable, CaseIterable, Sendable {
    case code, design, website, document, chat, email, data, error, receipt, social, media, settings, other
}

struct CaptureTextLine: Codable, Sendable, Equatable {
    var text: String
    var box: CGRect?
}

struct CaptureTextLines: Codable, Sendable, Equatable, RandomAccessCollection {
    private(set) var text = ""
    private var ends: [UInt32] = []
    private var boxes: [Float] = []

    init() {}

    init(_ lines: [CaptureTextLine]) {
        text = lines.map(\.text).joined(separator: "\n")
        ends.reserveCapacity(lines.count)
        boxes.reserveCapacity(lines.count * 4)
        var offset = 0
        for line in lines {
            offset += line.text.utf8.count
            ends.append(UInt32(offset))
            let box = line.box
            boxes += box.map { [Float($0.minX), Float($0.minY), Float($0.width), Float($0.height)] } ?? [.nan, .nan, .nan, .nan]
            offset += 1
        }
    }

    init(from decoder: Decoder) throws {
        self.init(try [CaptureTextLine](from: decoder))
    }

    func encode(to encoder: Encoder) throws {
        try Array(self).encode(to: encoder)
    }

    var startIndex: Int { 0 }
    var endIndex: Int { ends.count }

    subscript(position: Int) -> CaptureTextLine {
        let utf8 = text.utf8
        let start = position == 0 ? 0 : Int(ends[position - 1]) + 1
        let lower = utf8.index(utf8.startIndex, offsetBy: start)
        let upper = utf8.index(lower, offsetBy: Int(ends[position]) - start)
        let i = position * 4
        let box = boxes[i].isNaN ? nil : CGRect(x: CGFloat(boxes[i]), y: CGFloat(boxes[i + 1]),
                                                width: CGFloat(boxes[i + 2]), height: CGFloat(boxes[i + 3]))
        return CaptureTextLine(text: String(decoding: utf8[lower..<upper], as: UTF8.self), box: box)
    }

    // NaN boxes make the synthesized == false for lines without a box; the
    // equality check below compares lines instead.
    static func == (a: Self, b: Self) -> Bool { Array(a) == Array(b) }
}

struct CaptureAnalysis: Codable, Sendable, Equatable {
    enum Classifier: String, Codable, Sendable { case model, rules }
    static let currentVersion = 1

    var id: String
    var version = Self.currentVersion
    var fingerprint: String
    var lines = CaptureTextLines()
    var transcript: String?
    var category: CaptureCategory?
    var title: String?
    var keywords: [String] = []
    var classifier: Classifier?
    var modelDeclined = false
    var hasFeaturePrint = false
}

// MARK: - Before and after

/// The loop loadAll() ran before the change.
func loadSerial(_ files: [URL]) -> [String: CaptureAnalysis] {
    let decoder = JSONDecoder()
    var result: [String: CaptureAnalysis] = [:]
    for file in files where file.pathExtension == "json" {
        guard let data = try? Data(contentsOf: file),
              let analysis = try? decoder.decode(CaptureAnalysis.self, from: data) else { continue }
        result[analysis.id] = analysis
    }
    return result
}

/// Verbatim copy of CaptureLibraryIndexStore.decodeAll(_:).
func decodeAll(_ files: [URL]) -> [String: CaptureAnalysis] {
    let runCount = min(files.count, ProcessInfo.processInfo.activeProcessorCount * 4)
    guard runCount > 0 else { return [:] }
    let runLength = (files.count + runCount - 1) / runCount
    let runs = Mutex([[CaptureAnalysis]](repeating: [], count: runCount))
    DispatchQueue.concurrentPerform(iterations: runCount) { run in
        let decoder = JSONDecoder()
        var decoded: [CaptureAnalysis] = []
        for file in files[min(run * runLength, files.count)..<min((run + 1) * runLength, files.count)] {
            guard let analysis = autoreleasepool(invoking: {
                (try? Data(contentsOf: file)).flatMap { try? decoder.decode(CaptureAnalysis.self, from: $0) }
            }) else { continue }
            decoded.append(analysis)
        }
        runs.withLock { $0[run] = decoded }
    }
    return runs.withLock { runs in
        var result: [String: CaptureAnalysis] = [:]
        result.reserveCapacity(runs.reduce(0) { $0 + $1.count })
        for run in runs {
            for analysis in run { result[analysis.id] = analysis }
        }
        runs = []
        return result
    }
}

func loadParallel(_ directory: URL) -> [String: CaptureAnalysis] {
    let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
    return decodeAll(files.filter { $0.pathExtension == "json" })
}

func loadOld(_ directory: URL) -> [String: CaptureAnalysis] {
    let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
    return loadSerial(files)
}

// MARK: - Synthetic index

struct Generator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state >> 33
    }
    mutating func int(_ range: ClosedRange<Int>) -> Int { range.lowerBound + Int(next() % UInt64(range.count)) }
    mutating func unit() -> Double { Double(next() % 1_000_000) / 1_000_000 }
    mutating func pick<T>(_ items: [T]) -> T { items[int(0...items.count - 1)] }
}

let words = ["func", "return", "let", "error", "build", "failed", "Library", "capture", "screenshot", "invoice",
             "total", "Settings", "General", "Privacy", "Messages", "today", "meeting", "design", "Figma", "layer",
             "frame", "component", "variant", "€42.00", "Order", "#1234", "https://example.com/path", "Swift",
             "Xcode", "warning:", "deprecated", "café", "naïve", "日本語", "Ünïcødé", "👍", "localhost:8080",
             "SELECT", "FROM", "users", "WHERE", "id", "=", "42", "Dashboard", "Revenue", "Q3", "2026"]

/// Roughly what the analyzer writes: most captures have a few dozen OCR
/// lines with boxes, a few are text-heavy, recordings carry a transcript.
func makeAnalysis(_ index: Int, _ g: inout Generator) -> CaptureAnalysis {
    let isRecording = index % 7 == 0
    let lineCount = g.unit() < 0.1 ? g.int(150...400) : g.int(0...60)
    var lines: [CaptureTextLine] = []
    for _ in 0..<lineCount {
        let text = (0..<g.int(1...10)).map { _ in g.pick(words) }.joined(separator: " ")
        let box = isRecording && g.unit() < 0.3 ? nil
            : CGRect(x: g.unit(), y: g.unit(), width: g.unit() * 0.5, height: 0.01 + g.unit() * 0.03)
        lines.append(CaptureTextLine(text: text, box: box))
    }
    let path = "/Users/someone/Library/Application Support/Screendrop/History/Screenshot \(index).png"
    var analysis = CaptureAnalysis(id: isRecording ? "recording:\(path).screendroprec" : "history:\(path)",
                                   fingerprint: "\(path)|\(700_000_000 + Double(index) * 13.25)",
                                   lines: CaptureTextLines(lines))
    if isRecording { analysis.transcript = (0..<g.int(50...600)).map { _ in g.pick(words) }.joined(separator: " ") }
    analysis.category = g.pick(CaptureCategory.allCases)
    if g.unit() < 0.6 {
        analysis.title = (0..<g.int(3...8)).map { _ in g.pick(words) }.joined(separator: " ")
        analysis.keywords = (0..<g.int(2...6)).map { _ in g.pick(words) }
        analysis.classifier = .model
    } else {
        analysis.classifier = .rules
    }
    analysis.modelDeclined = g.unit() < 0.05
    analysis.hasFeaturePrint = true
    return analysis
}

func writeIndex(count: Int, to directory: URL) throws -> Int {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    var g = Generator(state: UInt64(count))
    var bytes = 0
    let encoder = JSONEncoder()
    for index in 0..<count {
        let data = try encoder.encode(makeAnalysis(index, &g))
        bytes += data.count
        let name = String(format: "%016llx%016llx", g.next() &* 2654435761, g.next())
        try data.write(to: directory.appendingPathComponent(name).appendingPathExtension("json"), options: .atomic)
        if index % 10 == 0 { // The real folder also holds each capture's feature print.
            try Data(count: 2_100).write(to: directory.appendingPathComponent(name).appendingPathExtension("print"))
        }
    }
    // A damaged file the loader must skip.
    try Data("{ not json".utf8).write(to: directory.appendingPathComponent("broken.json"))
    return bytes
}

// MARK: - Timing

func milliseconds(_ body: () -> Void) -> Double {
    let start = DispatchTime.now().uptimeNanoseconds
    body()
    return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
}

/// Empties the page cache so the next load reads from disk.
func dropCaches() {
    sync()
    guard (try? "3".write(toFile: "/proc/sys/vm/drop_caches", atomically: false, encoding: .utf8)) != nil else {
        fatalError("--cold needs Linux and root")
    }
}

func median(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }

@main
struct LibraryIndexLoadBenchmark {
    static func main() throws {
        let args = CommandLine.arguments.dropFirst()
        let cold = args.contains("--cold")
        let sizes = args.compactMap(Int.init)
        let counts = sizes.isEmpty ? [1_000, 5_000] : sizes
        let repeats = 7
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LibraryIndexLoad-\(getpid())")
        defer { try? FileManager.default.removeItem(at: root) }
        print("cores: \(ProcessInfo.processInfo.activeProcessorCount)")
        for count in counts {
            let directory = root.appendingPathComponent("\(count)")
            let bytes = try writeIndex(count: count, to: directory)
            // Correctness: both loaders give the same dictionary.
            let old = loadOld(directory), new = loadParallel(directory)
            precondition(old.count == count, "serial loaded \(old.count) of \(count)")
            precondition(old == new, "serial and parallel results differ")
            var serial: [Double] = [], parallel: [Double] = []
            for _ in 0..<repeats { // Interleaved so drift hits both equally.
                if cold { dropCaches() }
                serial.append(milliseconds { _ = loadOld(directory) })
                if cold { dropCaches() }
                parallel.append(milliseconds { _ = loadParallel(directory) })
            }
            let s = median(serial), p = median(parallel)
            print(String(format: "%5d files, %5.1f MB: serial %7.1f ms, parallel %7.1f ms, %.2fx (median of %d, ", count, Double(bytes) / 1_000_000, s, p, s / p, repeats) + (cold ? "cold" : "warm") + " cache, results identical)")
        }
    }
}
