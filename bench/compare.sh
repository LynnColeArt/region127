#!/usr/bin/env bash
# Rebuild all three committed sources without changing any checkout.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
archive_repo() {
    local name=$1 repo=$2 revision
    revision=$(git -C "$repo" rev-parse HEAD)
    printf '%s %s\n' "$name" "$revision" >&2
    mkdir "$work/$name"
    git -C "$repo" archive "$revision" | tar -x -C "$work/$name"
}
archive_repo zig .
archive_repo go "${FLOCIGO:-../flocigo}"
archive_repo java "${FLOCI:-../floci}"
uname -rm >&2
zig version >&2
go version >&2
java -version >&2
python3 --version >&2
(cd "$work/zig" && zig build -Doptimize=ReleaseSafe && go build -o "$work/load" bench/*.go) >&2
(cd "$work/go" && CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o "$work/flocigo" ./cmd/floci) >&2
(cd "$work/java" && ./mvnw -q -DskipTests package) >&2
python3 "$work/zig/bench/run.py" "$work/zig/zig-out/bin/flocizig" "$work/flocigo" \
    "$work/java/target/quarkus-app" "$work/load" > "$work/measurements.csv"
python3 "$work/zig/bench/summary.py" "$work/measurements.csv" "${ROUNDS:-6}" >&2
cat "$work/measurements.csv"
