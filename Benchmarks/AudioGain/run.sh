#!/bin/sh
# Builds and runs the audio gain benchmark. On macOS it links Accelerate's
# real vDSP; elsewhere (e.g. `docker run swift:6.2-noble`) Shim.swift
# stands in for it. OPT=-Onone times a Debug-like build.
set -e
cd "$(dirname "$0")"
out="${TMPDIR:-/tmp}/audio-gain-bench"
swiftc "${OPT:--O}" -wmo Shim.swift main.swift -o "$out"
"$out"
