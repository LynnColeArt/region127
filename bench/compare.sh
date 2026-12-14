#!/usr/bin/env bash
# Rebuild all three committed sources without changing any checkout.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -n "${BENCH_STATE:-}" ]]; then
    mkdir -m 700 -- "$BENCH_STATE"
    work=$(realpath -- "$BENCH_STATE")
    export BENCH_STATE="$work"
else
    work=$(mktemp -d)
    trap 'rm -rf -- "$work"' EXIT
fi
archive_repo() {
    local name=$1 repo=$2 revision
    revision=$(git -C "$repo" rev-parse HEAD)
    printf '%s %s\n' "$name" "$revision" >&2
    mkdir "$work/$name"
    git -C "$repo" archive "$revision" | tar -x -C "$work/$name"
}
archive_repo zig .
archive_repo go "${FLOCIGO:-../flocigo}"
java_repo=${FLOCI:-../floci}
archive_repo java "$java_repo"
args=()
rounds=${ROUNDS:-6}
if [[ -n "${FLOCI_NATIVE_DIR:-}" ]]; then
    native=$(realpath -- "$FLOCI_NATIVE_DIR")
    if [[ ! -x "$native/floci" || $(cat "$native/revision") != "$(git -C "$java_repo" rev-parse HEAD)" ]]; then
        echo "Build the native package with bench/build-native.sh from the same Floci revision" >&2
        exit 2
    fi
    cat "$native/compiler.txt" >&2
    sha256sum "$native/floci" >&2
    args+=(--native "$native/floci")
    rounds=${ROUNDS:-8}
fi
uname -rm >&2
zig version >&2
go version >&2
go env GOAMD64 >&2
java -version >&2
python3 --version >&2
(cd "$work/zig" && zig build -Doptimize=ReleaseSafe && go build -trimpath -o "$work/load" bench/*.go) >&2
(cd "$work/go" && CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o "$work/flocigo" ./cmd/floci) >&2
sha256sum "$work/zig/zig-out/bin/region127" "$work/flocigo" "$work/load" >&2
(cd "$work/java" && ./mvnw -q -DskipTests package) >&2
printf 'JVM application files: %s\n' "$(find "$work/java/target/quarkus-app" -type f | wc -l)" >&2
# Parse the entire measurement and export phase before starting the driver.
{
    python3 "$work/zig/bench/run.py" "$work/zig/zig-out/bin/region127" "$work/flocigo" \
        "$work/java/target/quarkus-app" "$work/load" --rounds "$rounds" "${args[@]}" > "$work/measurements.csv"
    python3 "$work/zig/bench/summary.py" "$work/measurements.csv" "$rounds" >&2
    cat "$work/measurements.csv"
}
