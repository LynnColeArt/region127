#!/usr/bin/env bash
# Rebuild from clean committed sources without changing either sibling.
set -euo pipefail
cd "$(dirname "$0")/.."
go_repo=${FLOCIGO:-../flocigo}
java_repo=${FLOCI:-../floci}
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
mkdir "$work/go" "$work/java"
for repo in "$go_repo" "$java_repo"; do
    git -C "$repo" log -1 --format='%H %s' >&2
done
git -C "$go_repo" archive HEAD | tar -x -C "$work/go"
git -C "$java_repo" archive HEAD | tar -x -C "$work/java"
zig version >&2
go version >&2
java -version >&2
zig build -Doptimize=ReleaseSafe
(cd "$work/go" && CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o "$work/flocigo" ./cmd/floci)
(cd "$work/java" && ./mvnw -q -DskipTests package) >&2
go build -o "$work/load" bench/load.go
python3 bench/run.py "$work/flocigo" "$work/java/target/quarkus-app" "$work/load"
