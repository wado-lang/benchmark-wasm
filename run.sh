#!/usr/bin/env bash
# One benchmark's rows, each built the way its toolchain would ship it:
# `bash run.sh <benchmark>`, where the directory `<benchmark>` holds
# `<benchmark>.c`, `<benchmark>.rs`, `<benchmark>.wado`, and optionally
# `<benchmark>_linear.wado`. Every Wasm row runs on wasmtime and again on Node.

set -e

BUILD=build
mkdir -p "$BUILD"

# Every Wasm row runs on one wasmtime, the version Wado embeds, under one set of
# flags. Spectre mitigation is off, as `benchmark/` runs Wado: the native rows
# run unguarded. The GC flags are what `wado run` sets and only reach a module
# that uses GC; the rest enable what a Wado component imports.
WASMTIME_FLAGS="-C cranelift-enable_heap_access_spectre_mitigation=false \
    -C collector=copying -O gc-heap-initial-size=268435456 -O memory-reservation-for-growth=1099511627776 \
    -S p3=y -W gc=y,function-references=y,wide-arithmetic=y,branch-hinting=y \
    -W component-model-gc=y,component-model-async=y,component-model-more-async-builtins=y,component-model-async-stackful=y \
    $WASMTIME_EXTRA_FLAGS"

# The C rows both build with clang, though not one version: wasi-sdk's clang,
# first on the path here, has no native backend.
NATIVE_CC=${NATIVE_CC:-/usr/bin/clang}

RUST_FLAGS="--edition 2024 -C opt-level=3 -C codegen-units=1 -C panic=abort -C strip=debuginfo"

# `WADO_BIN` replaces the released compiler, to measure another build of it.
WADO=${WADO_BIN:-wado}

b=$1
echo "=== Compiling $b ==="
"$NATIVE_CC" -O3 -o "$BUILD/${b}_c" "$b/$b.c" -lm
rustc $RUST_FLAGS -o "$BUILD/${b}_rs" "$b/$b.rs"
clang --target=wasm32-wasip1 -O3 -msimd128 -o "$BUILD/${b}_c.wasm" "$b/$b.c"
rustc $RUST_FLAGS --target wasm32-wasip1 -C target-feature=+simd128 -o "$BUILD/${b}_rs.wasm" "$b/$b.rs"
# A failed check traps without a message, as C's code has none to give: the
# call that reports one makes the loop around it slower, which measures the
# message rather than the check. No profile, as C and Rust have none.
WADO_FLAGS="-O2 -f bare-asserts -f no-pgo"
"$WADO" compile $WADO_FLAGS -o "$BUILD/${b}_wado.wasm" "$b/$b.wado"
# Where the data fits a linear array, a row runs the same Wado program over
# `LinearArray` in place of `List`.
LINEAR="$b/${b}_linear.wado"
if [ -f "$LINEAR" ]; then
    "$WADO" compile $WADO_FLAGS -o "$BUILD/${b}_wado_linear.wasm" "$LINEAR"
fi
# On Node, Wado runs as JS that jco transpiles the component to, and V8 has no
# wide-arithmetic, so that build leaves it out.
SUFFIXES=""
[ -f "$LINEAR" ] && SUFFIXES="_linear"
for s in "" $SUFFIXES; do
    n="${b}_wado${s}_node"
    "$WADO" compile $WADO_FLAGS -f no-wide-arithmetic -o "$BUILD/$n.wasm" "$b/$b$s.wado"
    node common/transpile.mjs "$BUILD/$n.wasm" "$BUILD/$n"
done

# Each row's figures, as JSON objects. Every harness prints the line
# `core:benchmark` prints, which is the only output a Wado row's harness has, so
# the figures are read from that line for every row alike.
ROWS=()

# `row <name> <command...>`: runs one row, prints its output, and records it.
row() {
    local name=$1 out line rate="" ms="" iters="" result=""
    shift
    echo "=== $name ==="
    out=$("$@")
    printf '%s\n' "$out"
    while IFS= read -r line; do
        if [[ $line =~ ^\ +(.+/s)\ +\(([0-9.]+)\ ms/iter,\ ([0-9]+)\ iter\)$ ]]; then
            rate=${BASH_REMATCH[1]}
            ms=${BASH_REMATCH[2]}
            iters=${BASH_REMATCH[3]}
        elif [[ $line =~ ^\ +result:\ (.*)$ ]]; then
            result=${BASH_REMATCH[1]}
        fi
    done <<< "$out"
    if [ -z "$ms" ] || [ -z "$result" ]; then
        echo "$name printed no throughput line or no result" >&2
        exit 1
    fi
    ROWS+=("{\"name\": \"$name\", \"rate\": \"$rate\", \"ms_per_iter\": $ms, \"iterations\": $iters, \"result\": \"$result\"}")
}

row "C (native)" "$BUILD/${b}_c"
row "Rust (native)" "$BUILD/${b}_rs"
row "C (wasmtime)" wasmtime run $WASMTIME_FLAGS "$BUILD/${b}_c.wasm"
row "Rust (wasmtime)" wasmtime run $WASMTIME_FLAGS "$BUILD/${b}_rs.wasm"
row "Wado (wasmtime)" wasmtime run $WASMTIME_FLAGS "$BUILD/${b}_wado.wasm"
if [ -f "$LINEAR" ]; then
    row "Wado (wasmtime, LinearArray)" wasmtime run $WASMTIME_FLAGS "$BUILD/${b}_wado_linear.wasm"
fi
row "C (Node)" node --no-warnings common/wasi.mjs "$BUILD/${b}_c.wasm"
row "Rust (Node)" node --no-warnings common/wasi.mjs "$BUILD/${b}_rs.wasm"
row "Wado (Node)" node common/jco.mjs "$BUILD/${b}_wado_node/${b}_wado_node.js"
if [ -f "$LINEAR" ]; then
    row "Wado (Node, LinearArray)" node common/jco.mjs "$BUILD/${b}_wado_linear_node/${b}_wado_linear_node.js"
fi

# One file per run, so `mise run update-readme` can take the fastest of several.
RESULTS="$BUILD/results"
mkdir -p "$RESULTS"
OUT="$RESULTS/$b-$(date -u +%Y%m%dT%H%M%SZ).json"
{
    printf '{"benchmark": "%s", "rows": [\n' "$b"
    for i in "${!ROWS[@]}"; do
        [ "$i" -gt 0 ] && printf ',\n'
        printf '  %s' "${ROWS[$i]}"
    done
    printf '\n]}\n'
} > "$OUT"
echo "=== Results: $OUT ==="
