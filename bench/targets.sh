#!/usr/bin/env bash
# Compare default and x86-64-v2 compiler targets in one counterbalanced series.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $(uname -m) != x86_64 ]]; then
    echo 'The instruction-set comparison requires an x86-64-v2 capable host.' >&2
    exit 2
fi
if [[ -n "${BENCH_STATE:-}" ]]; then
    mkdir -m 700 -- "$BENCH_STATE"
    work=$(realpath -- "$BENCH_STATE")
    export BENCH_STATE="$work"
else
    work=$(mktemp -d)
    trap 'rm -rf -- "$work"' EXIT
fi
for name in zig go; do
    source_dir=.
    if [[ $name == go ]]; then source_dir=${FLOCIGO:-../flocigo}; fi
    revision=$(git -C "$source_dir" rev-parse HEAD)
    printf '%s %s\n' "$name" "$revision" >&2
    mkdir "$work/$name"
    git -C "$source_dir" archive "$revision" | tar -x -C "$work/$name"
done
(
    cd "$work/zig"
    zig version
    go version
    zig build -Doptimize=ReleaseSafe --prefix "$work/zig-host"
    zig build -Doptimize=ReleaseSafe -Dcpu=x86_64_v2 --prefix "$work/zig-v2"
    GOAMD64=v1 go build -trimpath -o "$work/load" bench/*.go
    cd "$work/go"
    for cpu in v1 v2; do
        GOAMD64="$cpu" CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o "$work/go-$cpu" ./cmd/floci
    done
    sha256sum "$work"/zig-*/bin/region127 "$work"/go-v? "$work/load"
) >&2
{
    python3 "$work/zig/bench/targets.py" "$work/measurements.csv" --bin-dir "$work" >&2
    cat "$work/measurements.csv"
}
