#!/bin/sh
# Compares the CEL grammar of src/protovalidate/cel with cel-go's parser, text by text
# (decision 56).
#
#   tools/cel_grammar_check.sh [seed...]
#
# The texts are the expressions of src/protovalidate/cel/cel_vectors.txt, which the Lean model
# wrote, and for each seed, 1 when none is given, CEL_GRAMMAR_COUNT random texts that
# tools/cel_grammar/generate.py writes, 20000 by default. `zig build cel-grammar-runner` builds the
# program that prints the grammar's tree of each text, and tools/cel_grammar/reference prints
# cel-go's, at the cel-go that protovalidate-go v1.4.1 runs, with no macros.
# tools/cel_grammar/compare.py compares the two, and fails on a difference that
# tools/cel_grammar/known.txt does not hold. It needs python3 and go.
set -eu
cd "$(dirname "$0")/.."
count="${CEL_GRAMMAR_COUNT:-20000}"
[ "$#" -ne 0 ] || set -- 1
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

zig build cel-grammar-runner
(cd tools/cel_grammar/reference && go build -o "${work}/reference" .)
status=0

# Prints the comparison of the texts of the file $2, which $1 names.
compare_file() {
    zig-out/bin/cel-grammar-runner "$2" >"${work}/zig.txt"
    "${work}/reference" "$2" >"${work}/go.txt"
    echo "$1:"
    python3 tools/cel_grammar/compare.py "$2" "${work}/zig.txt" "${work}/go.txt" tools/cel_grammar/known.txt || status=1
}

# The vector file's first line says what it holds. Each other line is a text, a tab, and a tree.
tail -n +2 src/protovalidate/cel/cel_vectors.txt | cut -f 1 >"${work}/vectors.txt"
compare_file "the Lean model's vectors" "${work}/vectors.txt"
for seed in "$@"; do
    python3 tools/cel_grammar/generate.py "${seed}" "${count}" "${work}/random.txt"
    compare_file "seed ${seed}" "${work}/random.txt"
done
exit "${status}"
