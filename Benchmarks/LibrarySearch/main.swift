// Library search benchmark: String.contains (old) vs UTF-8 memmem (new).
// Standalone copy of the pure logic in Screendrop/CaptureLibrarySearch.swift.
// Run: swiftc -O main.swift -o /tmp/bench && /tmp/bench
// Linux Foundation (swift-corelibs) is not Apple's Foundation: timings and
// folding details differ from macOS, so treat the ratio as the signal.

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation

let folding: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]

func oldFold(_ text: String) -> String { text.folding(options: folding, locale: nil) }

func newFold(_ text: String) -> String {
    var folded = text.folding(options: folding, locale: nil).precomposedStringWithCanonicalMapping
    folded.makeContiguousUTF8()
    return folded
}

func tokens(_ query: String, fold: (String) -> String) -> [String] {
    fold(query).split(whereSeparator: \.isWhitespace).map(String.init)
}

func oldMatches(_ document: String, tokens: [String]) -> Bool { tokens.allSatisfy(document.contains) }

func newMatches(_ document: String, tokens: [String]) -> Bool {
    var document = document
    return document.withUTF8 { haystack in
        tokens.allSatisfy { token in
            var token = token
            return token.withUTF8 { needle in
                guard !needle.isEmpty else { return true }
                guard needle.count <= haystack.count,
                      let h = haystack.baseAddress, let n = needle.baseAddress else { return false }
                return memmem(h, haystack.count, n, needle.count) != nil
            }
        }
    }
}

// Deterministic corpus.
struct LCG { var s: UInt64; mutating func next() -> Int { s = s &* 6364136223846793005 &+ 1442695040888963407; return Int(s >> 33) } }
var lcg = LCG(s: 42)
let words = ["the", "invoice", "total", "amount", "settings", "window", "export", "button", "screenshot", "library",
             "Café", "naïve", "Résumé", "Zürich", "señor", "Ｆｕｌｌｗｉｄｔｈ", "user", "error", "network", "request",
             "func", "return", "let", "var", "import", "2026", "October", "Friday", "€42.00", "meeting", "agenda",
             "東京", "データ", "ünïcödé", "cafe\u{301}", "re\u{301}sume\u{301}", "dashboard", "profile", "account", "📸"]
func document(bytes: Int) -> String {
    var out = "Capture \(lcg.next() % 10000).png\nScreenshot\nSafari\nOctober 2026 Friday\n"
    while out.utf8.count < bytes {
        out += words[lcg.next() % words.count]
        out += lcg.next() % 12 == 0 ? "\n" : " "
    }
    return out
}

let queries = ["invoice total", "cafe", "CAFÉ", "cafe\u{301}", "resume", "zurich", "fullwidth", "東京",
               "zzzqqq nothing", "xylophone quartz", "settings", "📸", "e", "senor 2026"]

func time(_ body: () -> Int) -> (Double, Int) {
    var best = Double.infinity; var result = 0
    for _ in 0..<5 {
        let start = DispatchTime.now().uptimeNanoseconds
        result = body()
        best = min(best, Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
    }
    return (best, result)
}

for count in [1_000, 5_000] {
    let raw = (0..<count).map { _ in document(bytes: 4_096) }
    let oldDocs = raw.map(oldFold)
    let newDocs = raw.map(newFold)

    // Correctness: old matcher on old fold vs new matcher on new fold.
    var disagreements = 0, checks = 0
    for q in queries {
        let ot = tokens(q, fold: oldFold), nt = tokens(q, fold: newFold)
        for i in 0..<count {
            checks += 1
            if oldMatches(oldDocs[i], tokens: ot) != newMatches(newDocs[i], tokens: nt) {
                disagreements += 1
                if disagreements <= 3 { print("  disagree: query=\(q.debugDescription) doc=\(i)") }
            }
        }
    }
    print("\(count) docs × ~4 KB: \(checks) checks, \(disagreements) disagreements")

    print("  | query | old ms | new ms | speed-up | hits |")
    print("  |---|---:|---:|---:|---:|")
    var totalOld = 0.0, totalNew = 0.0
    for q in ["invoice total", "zzzqqq nothing", "cafe", "xylophone quartz", "e"] {
        let ot = tokens(q, fold: oldFold), nt = tokens(q, fold: newFold)
        let (o, oh) = time { oldDocs.filter { oldMatches($0, tokens: ot) }.count }
        let (n, nh) = time { newDocs.filter { newMatches($0, tokens: nt) }.count }
        totalOld += o; totalNew += n
        print(String(format: "  | %@ | %.1f | %.2f | %.0fx | %d/%d |", q, o, n, o / n, oh, nh))
    }
    let (fo, _) = time { raw.map(oldFold).count }
    let (fn, _) = time { raw.map(newFold).count }
    print(String(format: "  fold all docs (index build, off main): old %.1f ms, new %.1f ms", fo, fn))
}

// Accent / NFD sanity.
for (doc, q) in [("Café menu", "cafe"), ("cafe\u{301} menu", "café"), ("CAFÉ", "Cafe\u{301}"), ("Ｃａｆｅ", "cafe"), ("a\u{20DD}", "a")] {
    let o = oldMatches(oldFold(doc), tokens: tokens(q, fold: oldFold))
    let n = newMatches(newFold(doc), tokens: tokens(q, fold: newFold))
    print("\(doc.debugDescription) ∋ \(q.debugDescription): old=\(o) new=\(n)")
}
