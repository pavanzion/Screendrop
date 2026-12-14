# Library search benchmark

Standalone copy of the matching logic in `Screendrop/CaptureLibrarySearch.swift`:
`String.contains` per token (old) against UTF-8 `memmem` over NFC-folded text (new).
It builds 1,000 and 5,000 synthetic captures of ~4 KB OCR-like text (with accents,
full-width, CJK, emoji and NFD spellings), checks both matchers agree on every
document for 14 queries, then times matching and non-matching queries (best of 5).

```bash
swiftc -O main.swift -o /tmp/bench && /tmp/bench
# or without a local toolchain:
docker run --rm -v "$PWD":/src -w /src swift:6.2-noble bash -c "swiftc -O main.swift -o /tmp/bench && /tmp/bench"
```

On Linux this uses swift-corelibs-foundation, not Apple's Foundation, so absolute
numbers (and `folding` edge cases) differ from macOS; the ratio is the signal.
