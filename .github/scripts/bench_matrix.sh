#!/bin/sh
# Run the benchmark suite on each backend in release mode and print one
# bench x backend matrix of mean times, normalised to microseconds.
#
#   sh .github/scripts/bench_matrix.sh [TARGET...]
#
# Targets default to all four backends (`native wasm wasm-gc js`); pass a
# subset to run only those. Rows are sorted slowest-first by the first target
# of the list. Bench names must not contain whitespace, so the parser can
# separate a name from its timing columns.
#
# This is a local comparison aid, not a CI gate: timings are machine-dependent
# and no pass/fail threshold is applied. Run it before and after a change and
# quote the same-machine numbers in the PR body.
#
# Set BENCH_TARGET_DIR to pass `--target-dir` through to `moon bench` when the
# same checkout is benched from another environment (for example a Linux shell
# over a mounted Windows drive, where sharing the host build directory would
# mix artifacts).

set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
cd "$root"

if [ "$#" -gt 0 ]; then
  targets="$*"
else
  targets="native wasm wasm-gc js"
fi

tmp="${TMPDIR:-/tmp}/moonframe-bench-matrix.$$"
mkdir -p "$tmp"
trap 'rm -rf "$tmp"' 0 1 2 3 15

run_bench() {
  if [ -n "${BENCH_TARGET_DIR:-}" ]; then
    moon bench --release --target "$1" --target-dir "$BENCH_TARGET_DIR" \
      > "$2"
  else
    moon bench --release --target "$1" > "$2"
  fi
}

outputs=""
ran_targets=""
failed_targets=""
for target in $targets; do
  printf 'bench_matrix: running moon bench --release --target %s\n' "$target" >&2
  if run_bench "$target" "$tmp/$target.out"; then
    outputs="$outputs $tmp/$target.out"
    ran_targets="$ran_targets $target"
  else
    printf 'bench_matrix: moon bench failed for target %s (skipped)\n' \
      "$target" >&2
    failed_targets="$failed_targets $target"
  fi
done

ran_targets=${ran_targets# }
if [ -z "$ran_targets" ]; then
  printf 'bench_matrix: no target completed\n' >&2
  exit 1
fi

# shellcheck disable=SC2086 # `outputs` is a space-separated file list.
awk -v targets="$ran_targets" '
BEGIN {
  nt = split(targets, target_list, " ")
}
FNR == 1 {
  ti++
}
/±/ && !/^name[[:space:]]/ {
  p = index($0, " ± ")
  if (p == 0) next
  left = substr($0, 1, p - 1)
  sub(/[[:space:]]+$/, "", left)
  n = split(left, parts, /[[:space:]]+/)
  if (n < 3) next
  unit = parts[n]
  value = parts[n - 1] + 0
  name = left
  sub(/[[:space:]]+[0-9.]+[[:space:]]+[^[:space:]]+$/, "", name)
  if (unit == "ns") {
    us = value / 1000
  } else if (unit == "ms") {
    us = value * 1000
  } else if (unit == "s") {
    us = value * 1000000
  } else {
    us = value
  }
  target = target_list[ti]
  value_by[target, name] = us
  if (!(name in seen)) {
    seen[name] = 1
    names[++count] = name
  }
}
END {
  if (count == 0) {
    print "bench_matrix: no benchmark rows found" > "/dev/stderr"
    exit 1
  }
  # Insertion sort — slowest-first on the first requested target.
  sort_target = target_list[1]
  for (i = 2; i <= count; i++) {
    cur = names[i]
    cur_key = value_by[sort_target, cur] + 0
    j = i - 1
    while (j >= 1 && value_by[sort_target, names[j]] + 0 < cur_key) {
      names[j + 1] = names[j]
      j--
    }
    names[j + 1] = cur
  }
  printf "Benchmark matrix (mean time in µs), sorted slowest-first by %s:\n\n", sort_target
  printf "| bench |"
  for (i = 1; i <= nt; i++) printf " %s (µs) |", target_list[i]
  printf "\n|---|"
  for (i = 1; i <= nt; i++) printf "---:|"
  printf "\n"
  for (i = 1; i <= count; i++) {
    name = names[i]
    printf "| %s |", name
    for (j = 1; j <= nt; j++) {
      t = target_list[j]
      key = t SUBSEP name
      if (key in value_by) {
        printf " %.2f |", value_by[t, name]
      } else {
        printf " - |"
      }
    }
    printf "\n"
  }
}
' $outputs

if [ -n "$failed_targets" ]; then
  printf 'bench_matrix: completed %s; skipped:%s\n' \
    "$ran_targets" "$failed_targets" >&2
  exit 1
fi
