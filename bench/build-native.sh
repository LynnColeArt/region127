#!/usr/bin/env bash
# Build the Java native profile from the same Git source used for the JVM.
# The result directory lets a long native-image build be reused across runs.
set -euo pipefail
if [[ $# != 1 || -e $1 ]]; then
    printf 'Usage: JAVA_HOME=/path/to/mandrel-24 %s NEW_OUTPUT_DIRECTORY\n' "$0" >&2
    exit 2
fi
out=$(realpath -m -- "$1")
cd "$(dirname "$0")/.."
JAVA_HOME=$(realpath -- "${JAVA_HOME:?Set JAVA_HOME to a Mandrel JDK with native-image}")
export JAVA_HOME
export PATH="$JAVA_HOME/bin:$PATH"
repo=${FLOCI:-../floci}
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
mkdir "$work/source" "$work/package"
revision=$(git -C "$repo" rev-parse HEAD)
printf '%s\n' "$revision" > "$work/package/revision"
"$JAVA_HOME/bin/native-image" --version 2>&1 | tee "$work/package/compiler.txt" >&2
git -C "$repo" archive "$revision" | tar -x -C "$work/source"
(
    cd "$work/source"
    # Same architecture as Floci's amd64 release. Bound build CPU and heap
    # separately from the generated executable.
    ./mvnw -B -Dnative -DskipTests package \
        -Dquarkus.native.native-image-xmx=8g \
        -Dquarkus.native.additional-build-args-append="-march=x86-64-v2,--parallelism=4"
    cp target/*-runner "$work/package/floci"
    shopt -s nullglob
    for file in target/*.so target/*.properties; do
        cp "$file" "$work/package/"
    done
)
mkdir -- "$out"
cp -a "$work/package/." "$out/"
printf 'Built Floci at %s from %s\n' "$out/floci" "$revision" >&2
