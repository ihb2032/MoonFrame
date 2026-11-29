#!/bin/sh
# Stale API names: an identifier that no longer exists must not appear in
# current-state prose — README, the guides, or a source comment. Naming a
# removed function is worse than saying nothing: it reads as instruction.
#
# Scope. Tracked `*.md`, `*.mbt`, the CI workflow (`*.yml`) and the package
# manifests — everywhere a removed name can explain something wrongly — minus:
#   docs/migration.md                     history — old names are the content
#   .github/scripts/                       this list itself
# Untracked scratch (PLAN_*.md and friends) is never scanned: the file list
# comes from `git ls-files`.
#
# A line that genuinely needs to name a removed identifier — explaining what
# something replaced — opts out with the marker `doc-guard: historical` on the
# same line.
#
# Only identifiers are checked, and only ones with a distinctive spelling. Two
# things this cannot do, both learned the hard way:
#
#   * A *claim* that drifts — "its fields stay readable", "adding a field is
#     therefore additive" — wraps across lines, has no fixed spelling, and is
#     wrong only relative to the interface. When a symbol's visibility changes,
#     re-read the sections that describe it; no guard here will.
#   * A bare word, repository-wide. `take` became `Series::gather` in v0.6, but
#     `take` also names live methods (`ColumnStorage::take`, `Bitmap::take_view`)
#     and is an ordinary English verb, so pinning it everywhere would fire on
#     prose. Where a bare name is worth pinning in *one* file — the file that
#     used to own the symbol, whose comments are the ones that will name it —
#     write the entry as `path/to/file.mbt:name` and it is checked there alone.
#     That is how the `Bitmap` comments in `internal/buffer/bitmap.mbt` naming
#     its own deleted constructors are held, while `Series::from_bools` goes
#     on living. A scoped entry whose file is not tracked fails the run: when
#     the file moves, the pin must move with it, or it quietly guards nothing
#     — which is exactly how the column/buffer restructure left three entries
#     pointing at a path nothing would ever read again.
#
# Usage: .github/scripts/check_stale_names.sh [repo-root]
# Exit 0 when clean, 1 when a removed name is found.

set -eu

root="${1:-.}"
cd "$root"

if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  printf 'stale names: not inside a git work tree\n'
  exit 1
fi

# Removed in v0.6 unless noted. Keep one per line, most specific first.
patterns='DataFrame::new
Schema::new
Field::new
Field::with_nullable
Options::default(
lazy_frame(
Expr::explain
ScanCsv
ScanNdjson
NdjsonReadOptions
parse_json_records_str
format_json_records
write_json_records
_with_options
str_contains_regex
str_replace_regex
str_replace_all_regex
DataFrame::storage_kinds
DataFrame::take
Series::to_numeric
Series::to_builtin
DataFrame::to_numeric
DataFrame::to_builtin
ColumnStorage::to_numeric
ColumnStorage::to_string_column
Bitmap::all_null
Bitmap::bit_and
Bitmap::from_bools
int_values
float_values
bool_values
string_values
numeric_test.mbt
bitmap_test.mbt
builtin_test.mbt
storage_test.mbt
LazyFrame::from
Expr::col
Expr::lit
JoinOptions::with_
ChartSpec::with_
HtmlOptions::with_
color_type
to_markdown_with_limit
to_html_with_options
coalesce_into
internal/buffer/bitmap.mbt:from_bools
internal/buffer/bitmap.mbt:bit_and
internal/buffer/bitmap.mbt:all_null
internal/kernel/numeric.mbt:expr_eval.mbt
# Removed with the column/buffer restructure (unreleased): the physical
# mapping moved into the dtype registry (@types.DataType::physical).
internal/column/bitmap.mbt
physical_type
# Removed with the scan-driver seam (unreleased): the four pruned / projected
# engine seams collapsed into the io scan drivers (csv_scan_driver /
# ndjson_scan_driver).
read_csv_pruned
read_csv_projected
read_ndjson_pruned
read_ndjson_projected
# Removed with the AggOp-to-ReduceOp convergence (unreleased): the AST Agg
# node carries @series.ReduceOp directly, so the mirror enum and the frame
# translation layer are gone.
AggOp
reduce_op_of_agg
# Removed with the frame cache consolidation (unreleased): the schema index
# is the only name-to-position map.
name_to_index
index_by_name
# Removed with the types-surface convergence (unreleased): a single-variant
# dtype check is a pattern match (`dtype is Int`), and the two derivable
# scalar comparisons compose from eq / lt. Bare `is_bool` / `is_float` are
# deliberately not pinned: the io labeled parameters spell the same words.
DataType::is_bool
DataType::is_float
DataType::is_integer
DataType::is_string
Scalar::lte
Scalar::gte
# Removed with the scalar-comparison convergence (unreleased): a cell
# comparison is a column concern — the expression verbs and the comparison
# kernel, where the exact Int/Float matrix has its one home. Bare eq / lt /
# gt are deliberately not pinned: they name the live expression verbs.
Scalar::eq
Scalar::lt
Scalar::gt
# Removed with the sort-flag convergence (unreleased): direction and null
# placement are the Polars descending / nulls_last bools. The variant
# spellings NullsFirst / NullsLast are deliberately not pinned: they live
# on as the display words of the plan renderer.
SortOrder
NullOrder
# Removed with the decimal128 reshape (unreleased): the fixed-point
# Decimal(scale) dtype and its scale parsers / value fence retired. A
# decimal is one value type (Dec128) with no scale parameter; the value
# arithmetic and comparison are total over NaN / ±∞.
Decimal(scale)
Decimal(2)
Decimal(3)
check_decimal_scale
parse_decimal_unscaled_opt
Series::from_decimal_options
may_carry_decimal
expr_has_decimal_checked_op'

# `|| true`: a `grep` that filters everything out exits 1, which `set -e` would
# turn into a silent failure of the whole script.
# Prose and MoonBit sources, plus the files that carry normative comments about
# them: the CI workflow and the package manifests. A removed name explains
# something just as wrongly from a YAML comment as from a docstring — and the
# manifests are where a package's dependencies are justified in words. The
# guard scripts themselves are excluded, since the list below *is* removed
# names, and the migration guide because old names are its content.
files=$(git ls-files '*.md' '*.mbt' '*.yml' '*.yaml' 'moon.mod' '*moon.pkg' |
  grep -v '^docs/migration\.md$' |
  grep -v '^\.github/scripts/' || true)

if [ -z "$files" ]; then
  printf 'stale names: no tracked prose or source files to scan\n'
  exit 1
fi

fail=0
# The loop body runs in a subshell (the pipe), so the exit status has to ride
# out through a file rather than a variable. mktemp rather than a PID-keyed
# name: a stale file from a killed earlier run must never look like this run's
# verdict, and a PID is only unique among *live* processes.
flag=$(mktemp)
trap 'rm -f "$flag"' EXIT INT TERM
printf '%s\n' "$patterns" | while IFS= read -r pattern; do
  [ -n "$pattern" ] || continue
  # The list's own comments (`# Removed with …`) explain a group of names;
  # scanned as patterns they would one day match a docstring that quotes
  # the explanation verbatim, pointing the guard at a sentence instead of
  # an identifier.
  case "$pattern" in
    '#'*) continue ;;
  esac
  # A pattern written `path/to/file.mbt:name` is checked in that file alone.
  # This is what makes a *bare* name pinnable: `from_bools` was deleted from
  # `Bitmap` while `Series::from_bools` and `BuiltinColumn::from_bools` are
  # live, so a repository-wide entry would fire on every one of them — and the
  # comment that named the deleted one, in the file that used to own it, went
  # unnoticed for exactly that reason.
  scope=""
  case "$pattern" in
    *.mbt:* | *.md:*)
      scope=${pattern%%:*}
      pattern=${pattern#*:}
      ;;
  esac
  if [ -n "$scope" ]; then
    scoped=$(printf '%s\n' "$files" | grep -x -F -- "$scope" || true)
    if [ -z "$scoped" ]; then
      # The reverse check, aligned with the stale-entry rules the engine-seam
      # and internal-surface guards run: a scoped entry whose scope file is
      # not tracked pins nothing and fails nobody — it is a pin nobody has
      # re-read since the file moved out from under it.
      printf '  scoped entry "%s:%s": the scope file is not tracked\n' \
        "$scope" "$pattern"
      printf '    Move the entry to the file'"'"'s current path, or drop it if the\n'
      printf '    pin is no longer worth anything.\n'
      fail=1
      continue
    fi
  else
    scoped=$files
  fi
  hits=$(printf '%s\n' "$scoped" | tr '\n' '\0' |
    xargs -0 grep -n -F -- "$pattern" 2>/dev/null |
    grep -v 'doc-guard: historical' || true)
  if [ -n "$hits" ]; then
    printf '  removed name "%s":\n' "$pattern"
    printf '%s\n' "$hits" | sed 's/^/    /'
    fail=1
  fi
  # The loop body runs in a subshell (the pipe), so the exit status rides out
  # through the flag file named above.
  [ "$fail" -eq 0 ] || echo dirty >"$flag"
done

if [ -s "$flag" ]; then
  printf 'stale names: found\n'
  exit 1
fi
printf 'stale names: none in %s tracked files\n' "$(printf '%s\n' "$files" | wc -l | tr -d ' ')"
