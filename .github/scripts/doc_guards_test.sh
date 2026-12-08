#!/bin/sh
# Self-test for the documentation guards. A guard that cannot fail is worse
# than no guard — it reads as a passing check while nothing is verified — so
# each one is run here against fixtures that must trip it, and against the
# repository itself, which must stay clean.
#
# What it costs, because the answer differs by platform enough to look like a
# hang: a single guard over this repository is seconds, but this runs ~190 cases,
# most of them a whole guard over a fixture tree, so it is thousands of
# processes. On Linux that is cheap — CI runs this and all nine guards in one
# step, under a minute on `ubuntu-latest`. Under Windows Git Bash / MSYS, where
# `fork` is emulated, a measured run of the 145 cases this had at the time took
# 24m30s wall (17m of it system time) and passed every one: slow, not stuck.
# While iterating on one guard, run
# that guard directly — each is seconds — and leave the sweep to a push or CI.
#
# Usage: .github/scripts/doc_guards_test.sh [repo-root]
# Exit 0 when every case behaves, 1 on the first that does not.

set -eu

root=$(cd "${1:-.}" && pwd)
scripts="$root/.github/scripts"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT INT TERM

cases=0
expect() {
  # expect <want-exit> <label> <command…>
  want=$1
  label=$2
  shift 2
  got=0
  "$@" >"$work/out" 2>&1 || got=$?
  cases=$((cases + 1))
  if [ "$got" -ne "$want" ]; then
    printf 'FAIL %s: expected exit %s, got %s\n' "$label" "$want" "$got"
    sed 's/^/     /' "$work/out"
    exit 1
  fi
}

expect_out() {
  # expect_out <want-exit> <substring> <label> <command…>
  # For guards that check several things: an exit code alone cannot tell which
  # one fired, and a case that passes for the wrong reason is a case that has
  # stopped testing anything.
  want=$1
  needle=$2
  label=$3
  shift 3
  got=0
  "$@" >"$work/out" 2>&1 || got=$?
  cases=$((cases + 1))
  if [ "$got" -ne "$want" ] || ! grep -qF -- "$needle" "$work/out"; then
    printf 'FAIL %s: expected exit %s mentioning "%s", got %s\n' \
      "$label" "$want" "$needle" "$got"
    sed 's/^/     /' "$work/out"
    exit 1
  fi
}

# ── version identity ──────────────────────────────────────────────────────
mkgit() {
  # mkgit <dir> — a work tree, so a guard reading `git ls-files` sees exactly
  # the fixture's own files and never walks up into a surrounding repository.
  (cd "$1" && git init -q . && git config user.email t@t &&
    git config user.name t && git config core.autocrlf false &&
    git add -A && git commit -qm f)
}

mkfixture() {
  # mkfixture <dir> <mod-version> <migration-heading>
  # Two files name a release and nobody else does: the manifest and the
  # migration guide. The guides describe `main` and promise the facade
  # surface, so there is no version in them to keep in step. The heading
  # carries both numbers that matter — the arrow's target is the release
  # being described, and the arrow's source is the published version
  # `moon.mod` is held to while the target is marked `(unreleased)`.
  mkdir -p "$1/docs"
  printf 'name = "x"\n\nversion = "%s"\n' "$2" >"$1/moon.mod"
  printf '# Migration\n\n%s\n' "$3" >"$1/docs/migration.md"
  mkgit "$1"
}

mkfixture "$work/v_released" 0.6.0 '## v0.5.8 → v0.6.0'
expect 0 'version: released and consistent' \
  sh "$scripts/check_version_identity.sh" "$work/v_released"

mkfixture "$work/v_unreleased" 0.5.8 '## v0.5.8 → v0.6.0 (unreleased)'
expect 0 'version: unreleased, moon.mod still on the published version' \
  sh "$scripts/check_version_identity.sh" "$work/v_unreleased"

mkfixture "$work/v_silent" 0.5.8 '## v0.5.8 → v0.6.0'
expect 1 'version: moon.mod lagging with no marker' \
  sh "$scripts/check_version_identity.sh" "$work/v_silent"

mkfixture "$work/v_stale_marker" 0.6.0 '## v0.5.8 → v0.6.0 (unreleased)'
expect 1 'version: published but still marked unreleased' \
  sh "$scripts/check_version_identity.sh" "$work/v_stale_marker"

# The false negative an equality check alone leaves open: `moon.mod` naming a
# version that is neither the release being prepared nor the one published.
mkfixture "$work/v_unreleased_ahead" 9.9.9 '## v0.5.8 → v0.6.0 (unreleased)'
expect 1 'version: unreleased, moon.mod ahead of the release being prepared' \
  sh "$scripts/check_version_identity.sh" "$work/v_unreleased_ahead"

mkfixture "$work/v_unreleased_behind" 0.5.7 '## v0.5.8 → v0.6.0 (unreleased)'
expect 1 'version: unreleased, moon.mod behind the published version' \
  sh "$scripts/check_version_identity.sh" "$work/v_unreleased_behind"

# First release: no source side on the arrow, so there is no published
# version to hold `moon.mod` to.
mkdir -p "$work/v_first/docs"
printf 'name = "x"\n\nversion = "0.0.0"\n' >"$work/v_first/moon.mod"
printf '# Migration\n\n## → v0.1.0 (unreleased)\n' >"$work/v_first/docs/migration.md"
mkgit "$work/v_first"
expect 0 'version: first release has no published predecessor' \
  sh "$scripts/check_version_identity.sh" "$work/v_first"

# The newest section must be the *first* one. Appended at the bottom, a new
# heading used to escape the arithmetic entirely: the guard read the top
# heading (already released, no marker), matched it against `moon.mod`, and
# never consulted the appended section — whose `(unreleased)` target and
# published source went unchecked. The top section is what `moon.mod` pairs
# with, and both agree here, so only the position check can refuse.
mkfixture "$work/v_tail" 0.6.0 '## v0.5.8 → v0.6.0

### Removed

Nothing.

## v0.6.0 → v0.7.0 (unreleased)'
expect_out 1 'below the top heading' \
  'version: a new section appended at the bottom is refused' \
  sh "$scripts/check_version_identity.sh" "$work/v_tail"

# The same document with the new section on top is the ordinary shape: the
# marker sits on the first heading, history below it, `moon.mod` still on
# the published version.
mkfixture "$work/v_top" 0.6.0 '## v0.6.0 → v0.7.0 (unreleased)

### Removed

Nothing.

## v0.5.8 → v0.6.0'
expect 0 'version: the newest section on top, history below' \
  sh "$scripts/check_version_identity.sh" "$work/v_top"

# The other half of the rule: no third place names a release. The fixtures
# above are already the clean case — each passes with only the two homes
# tracked — so what is left is a stray, and the third-party versions that
# must *not* read as one.
addfile() {
  # addfile <dir> <path> <content>
  mkdir -p "$1/$(dirname "$2")"
  printf '%s\n' "$3" >"$1/$2"
  (cd "$1" && git add -A && git commit -qm f)
}

mkfixture "$work/v_stray_md" 0.5.8 '## v0.5.8 → v0.6.0 (unreleased)'
addfile "$work/v_stray_md" README.md 'Install MoonFrame v0.6.0 to follow along.'
expect_out 1 'names a release' 'version: a guide names a release' \
  sh "$scripts/check_version_identity.sh" "$work/v_stray_md"

mkfixture "$work/v_stray_comment" 0.5.8 '## v0.5.8 → v0.6.0 (unreleased)'
addfile "$work/v_stray_comment" src/a.mbt '/// Added in v0.4.2.
fn f() -> Int { 1 }'
expect_out 1 'names a release' 'version: a docstring names a release' \
  sh "$scripts/check_version_identity.sh" "$work/v_stray_comment"

# A code line is not prose: a version-shaped string literal is data, and a
# parser test is entitled to one.
mkfixture "$work/v_code_literal" 0.5.8 '## v0.5.8 → v0.6.0 (unreleased)'
addfile "$work/v_code_literal" src/a.mbt 'fn f() -> String { "1.2.3" }'
expect 0 'version: a string literal in code is not a release name' \
  sh "$scripts/check_version_identity.sh" "$work/v_code_literal"

# Third-party versions, each excluded by the token its own line carries.
mkfixture "$work/v_third_party" 0.5.8 '## v0.5.8 → v0.6.0 (unreleased)'
addfile "$work/v_third_party" README.md 'MoonBit v0.10.4 changed the manifest.'
addfile "$work/v_third_party" .github/workflows/ci.yml '  MOONBIT_INSTALL_VERSION: "0.10.4+2cc641edf"
      - uses: actions/checkout@fbc6f39 # v5.1.0'
addfile "$work/v_third_party" moon.pkg '# depends on "moonbitlang/x@0.5.6"'
expect 0 'version: third-party versions are not this project'"'"'s release' \
  sh "$scripts/check_version_identity.sh" "$work/v_third_party"

# The owner list is explicit: a self-coordinate pin is a release name, not a
# third-party version, in prose and in a manifest alike.
mkfixture "$work/v_self_pin" 0.5.8 '## v0.5.8 → v0.6.0 (unreleased)'
addfile "$work/v_self_pin" README.md 'Run `moon add ihb2032/MoonFrame@0.9.0` to pin it.'
expect_out 1 'names a release' 'version: a self-coordinate pin is not third party' \
  sh "$scripts/check_version_identity.sh" "$work/v_self_pin"

# Every manifest is scanned, nested fixtures included — a dependency pin or
# a comment there is still a release name.
mkfixture "$work/v_nested_mod" 0.5.8 '## v0.5.8 → v0.6.0 (unreleased)'
addfile "$work/v_nested_mod" .github/fixtures/smoke/moon.mod \
  'name = "smoke"
version = "0.1.0"
import {
  "ihb2032/MoonFrame@0.7.0",
}'
expect_out 1 'names a release' 'version: a nested manifest is scanned' \
  sh "$scripts/check_version_identity.sh" "$work/v_nested_mod"

# A nested module's own `version =` key is that module's version, not this
# project's release, so it is the one line the nested scan leaves out.
mkfixture "$work/v_nested_version" 0.5.8 '## v0.5.8 → v0.6.0 (unreleased)'
addfile "$work/v_nested_version" .github/fixtures/smoke/moon.mod \
  'name = "smoke"
version = "0.1.0"'
expect 0 'version: a nested module own version is not this project'"'"'s' \
  sh "$scripts/check_version_identity.sh" "$work/v_nested_version"

# The escape hatch, shared with the stale-name guard: a line that must name a
# past release says so.
mkfixture "$work/v_historical" 0.5.8 '## v0.5.8 → v0.6.0 (unreleased)'
addfile "$work/v_historical" README.md 'Read from v0.5.0 on. <!-- doc-guard: historical -->'
expect 0 'version: a marked line may name a past release' \
  sh "$scripts/check_version_identity.sh" "$work/v_historical"

# Each exclusion is exactly as wide as it is written. Both of these were widened
# once by stripping the reason at whitespace instead of at the `#`: `MoonBit v`
# became a bare `MoonBit`, waving through any sentence that mentions the
# language, and `doc-guard: historical` became `doc-guard:`, letting the *other*
# marker silence a version too.
mkfixture "$work/v_narrow" 0.5.8 '## v0.5.8 → v0.6.0 (unreleased)'
addfile "$work/v_narrow" README.md 'A MoonBit dataframe library, v0.4.0.
Also v0.3.0. <!-- doc-guard: unresolved -->'
expect_out 1 'names a release' 'version: the third-party exclusions stay narrow' \
  sh "$scripts/check_version_identity.sh" "$work/v_narrow"

# The exemption masks the third-party version, not the line it rides on: a
# sentence carrying both the language's version and this project's must
# still answer for its own. The whole-line drop used to wave both through.
mkfixture "$work/v_mixed_line" 0.5.8 '## v0.5.8 → v0.6.0 (unreleased)'
addfile "$work/v_mixed_line" docs/performance.md \
  'Measured on MoonBit v0.10.17 against the v0.5.2 baseline.'
expect_out 1 'names a release' \
  'version: a third-party token exempts its own version, not the line' \
  sh "$scripts/check_version_identity.sh" "$work/v_mixed_line"

# A guard that cannot read the file list must not report success.
mkdir -p "$work/v_no_git/docs"
printf 'name = "x"\n\nversion = "0.6.0"\n' >"$work/v_no_git/moon.mod"
printf '# Migration\n\n## v0.5.8 → v0.6.0\n' >"$work/v_no_git/docs/migration.md"
expect_out 1 'no work tree' 'version: the scan cannot be skipped silently' \
  env GIT_CEILING_DIRECTORIES="$work" sh "$scripts/check_version_identity.sh" \
  "$work/v_no_git"

# ── stale names ───────────────────────────────────────────────────────────
mkstale() {
  # mkstale <dir> <file> <content>
  # The two files the scoped entries pin — `internal/buffer/bitmap.mbt`,
  # `internal/kernel/numeric.mbt` — are created in every fixture: without
  # them the run would fail on the dead-scope rule instead of the case the
  # fixture exists to test.
  mkdir -p "$1/docs" "$1/$(dirname "$2")" "$1/internal/buffer" "$1/internal/kernel"
  (cd "$1" && git init -q . && git config user.email t@t &&
    git config user.name t && git config core.autocrlf false)
  printf '///|\nfn bitmap_helpers_live_here() -> Int { 0 }\n' \
    >"$1/internal/buffer/bitmap.mbt"
  printf '///|\nfn numeric_helpers_live_here() -> Int { 0 }\n' \
    >"$1/internal/kernel/numeric.mbt"
  printf '%s\n' "$3" >"$1/$2"
  (cd "$1" && git add -A && git commit -qm f)
}

mkstale "$work/s_clean" README.md 'Build with `DataFrame::DataFrame([])`.'
expect 0 'stale: clean tree' sh "$scripts/check_stale_names.sh" "$work/s_clean"

# An empty tree is not a clean tree: no tracked file means the scan could
# not run, which must not read as "nothing is stale".
mkdir -p "$work/s_empty"
(cd "$work/s_empty" && git init -q . && git config user.email t@t &&
  git config user.name t && git commit -qm empty --allow-empty)
expect_out 1 'no tracked prose or source files' \
  'stale names: an empty tree is not a clean tree' \
  sh "$scripts/check_stale_names.sh" "$work/s_empty"

mkstale "$work/s_dirty" README.md 'Build with `DataFrame::new([])`.'
expect 1 'stale: removed name in prose' \
  sh "$scripts/check_stale_names.sh" "$work/s_dirty"

mkstale "$work/s_marked" README.md 'It replaced `DataFrame::new`. doc-guard: historical'
expect 0 'stale: removed name behind the historical marker' \
  sh "$scripts/check_stale_names.sh" "$work/s_marked"

mkstale "$work/s_history" docs/migration.md '`DataFrame::new` is gone.'
expect 0 'stale: the migration guide is exempt' \
  sh "$scripts/check_stale_names.sh" "$work/s_history"

# A file-scoped entry (`path:name`) is what makes a bare name pinnable: the
# repository has live symbols of the same short name, so the pattern must fire
# in the one file that used to own the deleted one and nowhere else. The scope
# path is the file's *current* home — the column/buffer restructure moved it,
# and three entries pointed at the old path for exactly as long as nothing
# checked that a scope file exists.
mkstale "$work/s_scoped" internal/buffer/bitmap.mbt \
  '/// packs validity like `from_bools` did.'
expect_out 1 'from_bools' 'stale: a bare name in the file it is scoped to' \
  sh "$scripts/check_stale_names.sh" "$work/s_scoped"

mkstale "$work/s_scoped_elsewhere" series/series.mbt \
  '/// `Series::from_bools` builds a Bool column.'
expect 0 'stale: the same bare name outside that file is untouched' \
  sh "$scripts/check_stale_names.sh" "$work/s_scoped_elsewhere"

# The reverse check: a scoped entry whose scope file is not tracked pins
# nothing and fails nobody — a pin nobody has re-read since the file moved
# out from under it. (The fixture carries the kernel scope file but not the
# buffer one, so only the buffer entries are dead.)
mkdir -p "$work/s_dead_scope/docs" "$work/s_dead_scope/internal/kernel"
(cd "$work/s_dead_scope" && git init -q . && git config user.email t@t &&
  git config user.name t && git config core.autocrlf false)
printf '# Clean prose\n' >"$work/s_dead_scope/README.md"
printf '///|\nfn numeric_helpers_live_here() -> Int { 0 }\n' \
  >"$work/s_dead_scope/internal/kernel/numeric.mbt"
(cd "$work/s_dead_scope" && git add -A && git commit -qm f)
expect_out 1 'the scope file is not tracked' \
  'stale: a scoped entry whose scope file is gone' \
  sh "$scripts/check_stale_names.sh" "$work/s_dead_scope"

# ── enum surface ──────────────────────────────────────────────────────────
mkenum() {
  # mkenum <dir> <mbti-path> <mbti-body> <snapshot-body|-->
  # `--` as the snapshot writes no snapshot file (the missing-snapshot case).
  mkdir -p "$1/$(dirname "$2")" "$1/.github/scripts"
  (cd "$1" && git init -q . && git config user.email t@t &&
    git config user.name t && git config core.autocrlf false)
  printf '%s\n' "$3" >"$1/$2"
  if [ "$4" != "--" ]; then
    printf '%s\n' "$4" >"$1/.github/scripts/enum_surface.snapshot"
  fi
  (cd "$1" && git add -A && git commit -qm f)
}

enum_mbti='pub(all) enum Color {
  Red
  Green
} derive(Eq)'
# The extracted surface is sorted, so Green precedes Red.
enum_snap='Color | enum | Green
Color | enum | Red'

mkenum "$work/e_ok" types/pkg.generated.mbti "$enum_mbti" "$enum_snap"
expect 0 'enum: surface matches the snapshot' \
  sh "$scripts/check_enum_surface.sh" "$work/e_ok"

mkenum "$work/e_added" types/pkg.generated.mbti 'pub(all) enum Color {
  Red
  Green
  Blue
} derive(Eq)' "$enum_snap"
expect 1 'enum: a variant added since the snapshot' \
  sh "$scripts/check_enum_surface.sh" "$work/e_added"

mkenum "$work/e_removed" types/pkg.generated.mbti 'pub(all) enum Color {
  Red
} derive(Eq)' "$enum_snap"
expect 1 'enum: a variant removed since the snapshot' \
  sh "$scripts/check_enum_surface.sh" "$work/e_removed"

mkenum "$work/e_missing" types/pkg.generated.mbti "$enum_mbti" --
expect 1 'enum: snapshot absent' \
  sh "$scripts/check_enum_surface.sh" "$work/e_missing"

# A plain `pub enum` exposes no variants, and an `internal/` package carries no
# promise — neither is locked, so both leave an empty surface matching an empty
# snapshot.
mkenum "$work/e_internal" internal/col/pkg.generated.mbti "$enum_mbti" ''
expect 0 'enum: internal packages are not locked' \
  sh "$scripts/check_enum_surface.sh" "$work/e_internal"

mkenum "$work/e_opaque" types/pkg.generated.mbti 'pub enum Color {
  Red
  Green
}' ''
expect 0 'enum: a plain pub enum is not matchable, so not locked' \
  sh "$scripts/check_enum_surface.sh" "$work/e_opaque"

# A variant payload can hand a mutable container to the caller just as a
# public field can. The array-payload rule needs an explicit allowlist
# entry, and a stale entry fails so the list cannot rot.
mkenum "$work/e_array_ok" types/pkg.generated.mbti 'pub(all) enum Bag {
  Values(Array[Int])
}' 'Bag | enum | Values(Array[Int])'
printf '%s\n' 'Bag::Values — test fixture' \
  >"$work/e_array_ok/.github/scripts/enum_array_payloads.allowlist"
expect 0 'enum: an allowlisted array payload passes' \
  sh "$scripts/check_enum_surface.sh" "$work/e_array_ok"

mkenum "$work/e_array_unlisted" types/pkg.generated.mbti 'pub(all) enum Bag {
  Values(Array[Int])
}' 'Bag | enum | Values(Array[Int])'
expect_out 1 'mutable container' 'enum: an unlisted array payload fails' \
  sh "$scripts/check_enum_surface.sh" "$work/e_array_unlisted"

# The rule runs before the snapshot is written: --write cannot legalize an
# unlisted array payload, and a clean fixture still regenerates.
mkenum "$work/e_array_write" types/pkg.generated.mbti 'pub(all) enum Bag {
  Values(Array[Int])
}' --
expect_out 1 'mutable container' \
  'enum: --write still refuses an unlisted array payload' \
  sh "$scripts/check_enum_surface.sh" --write "$work/e_array_write"

mkenum "$work/e_write_ok" types/pkg.generated.mbti "$enum_mbti" --
expect 0 'enum: --write regenerates a clean surface' \
  sh "$scripts/check_enum_surface.sh" --write "$work/e_write_ok"
expect 0 'enum: a written snapshot then matches' \
  sh "$scripts/check_enum_surface.sh" "$work/e_write_ok"

mkenum "$work/e_array_stale" types/pkg.generated.mbti 'pub(all) enum Bag {
  Plain
}' 'Bag | enum | Plain'
printf '%s\n' 'Bag::Values — gone by now' \
  >"$work/e_array_stale/.github/scripts/enum_array_payloads.allowlist"
expect_out 1 'stale allowlist' 'enum: a stale array-payload entry fails' \
  sh "$scripts/check_enum_surface.sh" "$work/e_array_stale"

# ── facade surface ────────────────────────────────────────────────────────
mkfacadesurface() {
  # mkfacadesurface <dir> <root-mbti> <frame-mbti> <snapshot-body|--> [facade-source] [io-mbti]
  # `--` as the snapshot writes no snapshot file (the missing-snapshot case).
  # The guard reads every tracked public interface, so the fixture is a git
  # repository with a root facade and one public package — plus, when a case
  # needs a second one, an `io`. The facade *source* is read too, for which
  # package each re-exported free function comes from.
  mkdir -p "$1/.github/scripts" "$1/frame"
  (cd "$1" && git init -q . && git config user.email t@t &&
    git config user.name t && git config core.autocrlf false)
  printf '%s\n' "$2" >"$1/pkg.generated.mbti"
  printf '%s\n' "$3" >"$1/frame/pkg.generated.mbti"
  if [ "$4" != "--" ]; then
    printf '%s\n' "$4" >"$1/.github/scripts/facade_surface.snapshot"
  fi
  if [ $# -ge 5 ]; then
    printf '%s\n' "$5" >"$1/moonframe.mbt"
  else
    printf 'pub using @frame {type DataFrame, type HtmlOptions}\n' \
      >"$1/moonframe.mbt"
  fi
  if [ $# -ge 6 ]; then
    mkdir -p "$1/io"
    printf '%s\n' "$6" >"$1/io/pkg.generated.mbti"
  fi
  if [ $# -ge 7 ]; then
    mkdir -p "$1/chart"
    printf '%s\n' "$7" >"$1/chart/pkg.generated.mbti"
  fi
  (cd "$1" && git add -A && git commit -qm f)
}

fs_root='#alias(column)
pub fn col(String) -> @expr.Expr
pub using @frame {type DataFrame}
pub using @frame {type HtmlOptions}'
# `DataFrame` is re-exported and `GroupedDataFrame` is not: the fluent-chain
# intermediate a caller reaches by chaining off `group_by`, never by name.
fs_frame='pub struct DataFrame {
  // private fields
} derive(Eq, @debug.Debug)
pub fn DataFrame::DataFrame(Array[@series.Series]) -> Self
pub fn DataFrame::filter(Self) -> Self
#alias(limit)
pub fn DataFrame::head(Self, Int) -> Self
pub impl Eq for DataFrame
pub struct GroupedDataFrame {
  // private fields
}
pub fn GroupedDataFrame::agg(Self) -> DataFrame
pub struct HtmlOptions {
  escape : Bool
} derive(Eq)'
# The extracted surface is sorted, so the kinds group alphabetically. Each
# callable carries its whole signature: a caller breaks on a parameter type, a
# return type, an optional parameter becoming required, or a `raise` appearing,
# and none of those changes a name.
fs_snap='alias DataFrame::limit <- frame
alias column <- root
ctor DataFrame::DataFrame(Array[@series.Series]) -> Self <- frame
field HtmlOptions.escape : Bool <- frame
fn col(String) -> @expr.Expr <- root
impl Eq for DataFrame <- frame
intermediate GroupedDataFrame <- frame
method DataFrame::filter(Self) -> Self <- frame
method DataFrame::head(Self, Int) -> Self <- frame
method GroupedDataFrame::agg(Self) -> DataFrame <- frame
type DataFrame <- frame
type HtmlOptions <- frame'

mkfacadesurface "$work/fs_ok" "$fs_root" "$fs_frame" "$fs_snap"
expect 0 'facade surface: matches the snapshot' \
  sh "$scripts/check_facade_surface.sh" "$work/fs_ok"

# `pub type` is a public type like the others, and the extractor used to read
# only `struct` / `enum` / `suberror` / `trait` — so one could appear in a
# public package, reach callers, and never enter the snapshot or the
# not-re-exported check.
mkfacadesurface "$work/fs_type" "$fs_root" "$fs_frame
pub type RowKey Int" "$fs_snap"
expect_out 1 'RowKey' 'facade surface: a new pub type is not invisible' \
  sh "$scripts/check_facade_surface.sh" "$work/fs_type"

# And one the facade does re-export is classified as a type, not an
# unaccounted-for intermediate.
mkfacadesurface "$work/fs_type_named" "$fs_root
pub using @frame {type RowKey}" "$fs_frame
pub type RowKey Int" "$fs_snap
type RowKey <- frame"
expect 0 'facade surface: a re-exported pub type is a facade type' \
  sh "$scripts/check_facade_surface.sh" "$work/fs_type_named"

# The visibility qualifiers beyond pub / pub(all) — pub(open), pub(abstract),
# pub(sealed) — all publish a type, so all of them reach the pin; the old
# `pub(\(all\))?` pattern silently matched none of them, and a type carrying
# one would have fallen out of the snapshot in a single release. A qualifier
# outside the set fails out loud instead, because a pattern widened to any
# `pub(…)` could not fail and so could not be taught.
mkfacadesurface "$work/fs_open_struct" "$fs_root
pub using @frame {type Pane}" "$fs_frame
pub(open) struct Pane {
  // private fields
}
pub fn Pane::width(Self) -> Int" "$(printf '%s\n' "$fs_snap" \
  'method Pane::width(Self) -> Int <- frame' 'type Pane <- frame' | LC_ALL=C sort)"
expect 0 'facade surface: a pub(open) type is pinned like any other' \
  sh "$scripts/check_facade_surface.sh" "$work/fs_open_struct"

mkfacadesurface "$work/fs_sealed_enum" "$fs_root
pub using @frame {type Tone}" "$fs_frame
pub(sealed) enum Tone {
  Quiet
}" "$(printf '%s\n' "$fs_snap" 'type Tone <- frame' | LC_ALL=C sort)"
expect 0 'facade surface: a pub(sealed) enum is pinned like any other' \
  sh "$scripts/check_facade_surface.sh" "$work/fs_sealed_enum"

mkfacadesurface "$work/fs_abstract_type" "$fs_root
pub using @frame {type Opaque}" "$fs_frame
pub(abstract) type Opaque Int" "$(printf '%s\n' "$fs_snap" 'type Opaque <- frame' | LC_ALL=C sort)"
expect 0 'facade surface: a pub(abstract) type is pinned like any other' \
  sh "$scripts/check_facade_surface.sh" "$work/fs_abstract_type"

mkfacadesurface "$work/fs_unknown_qualifier" "$fs_root" "$fs_frame
pub(broken) struct Ghost {
  // private fields
}" "$fs_snap"
expect_out 1 'qualifier the extractor does not know' \
  'facade surface: an unknown pub(…) qualifier fails out loud' \
  sh "$scripts/check_facade_surface.sh" "$work/fs_unknown_qualifier"

# The gap a root-file-only lock left open: a method added to a re-exported
# type reaches callers as `@moonframe.DataFrame::debug_storage` while the
# facade's own free functions and type names are untouched.
mkfacadesurface "$work/fs_method" "$fs_root" "$fs_frame
pub fn DataFrame::debug_storage(Self) -> Int" "$fs_snap"
expect 1 'facade surface: a method added to a re-exported type' \
  sh "$scripts/check_facade_surface.sh" "$work/fs_method"

mkfacadesurface "$work/fs_impl" "$fs_root" "$fs_frame
pub impl Show for DataFrame" "$fs_snap"
expect 1 'facade surface: a trait impl added to a re-exported type' \
  sh "$scripts/check_facade_surface.sh" "$work/fs_impl"

# The four shapes a name-only lock waved through. Each keeps every symbol name
# in place and breaks a caller anyway.
mkfacadesurface "$work/fs_param" "$fs_root" \
  "$(printf '%s\n' "$fs_frame" | sed 's/head(Self, Int)/head(Self, Int64)/')" \
  "$fs_snap"
expect 1 'facade surface: a parameter type changed' \
  sh "$scripts/check_facade_surface.sh" "$work/fs_param"

mkfacadesurface "$work/fs_return" "$fs_root" \
  "$(printf '%s\n' "$fs_frame" |
    sed 's/^pub fn DataFrame::filter(Self) -> Self$/pub fn DataFrame::filter(Self) -> GroupedDataFrame/')" \
  "$fs_snap"
expect 1 'facade surface: a return type changed' \
  sh "$scripts/check_facade_surface.sh" "$work/fs_return"

mkfacadesurface "$work/fs_raise" "$fs_root" \
  "$(printf '%s\n' "$fs_frame" |
    sed 's/^pub fn DataFrame::filter(Self) -> Self$/pub fn DataFrame::filter(Self) -> Self raise @types.DataError/')" \
  "$fs_snap"
expect 1 'facade surface: a raise effect appeared' \
  sh "$scripts/check_facade_surface.sh" "$work/fs_raise"

mkfacadesurface "$work/fs_field_type" "$fs_root" \
  "$(printf '%s\n' "$fs_frame" | sed 's/^  escape : Bool$/  escape : Bool?/')" \
  "$fs_snap"
expect 1 'facade surface: a public field type changed' \
  sh "$scripts/check_facade_surface.sh" "$work/fs_field_type"

# A mutable container in a public field is refused outright, not snapshotted:
# the snapshot below lists it, and the rule fires anyway.
# A free function has no chain to be reached through, so one the facade omits
# is either unreachable through the supported surface or should not be `pub`.
mkfacadesurface "$work/fs_unexported_fn" "$fs_root" "$fs_frame
pub fn helper(String) -> Int" "$fs_snap
fn helper(String) -> Int <- frame"
expect_out 1 'helper (in frame)' \
  'facade surface: a package free function the facade does not re-export' \
  sh "$scripts/check_facade_surface.sh" "$work/fs_unexported_fn"

# A public top-level value is reachable the same way a free function is, and
# invisible to the lock until the extractor knows the shape.
mkfacadesurface "$work/fs_value" "$fs_root" "$fs_frame
pub const MAX_ROWS : Int = 1000" "$fs_snap
value const MAX_ROWS : Int = 1000 <- frame"
expect_out 1 'MAX_ROWS (in frame)' \
  'facade surface: a public constant the facade does not re-export' \
  sh "$scripts/check_facade_surface.sh" "$work/fs_value"

mkfacadesurface "$work/fs_value_mutable" "$fs_root" "$fs_frame
pub let DEFAULTS : Array[String] = []" "$fs_snap
value let DEFAULTS : Array[String] = [] <- frame" 'pub using @frame {type DataFrame, type HtmlOptions, DEFAULTS}'
expect_out 1 'holding a mutable container' \
  'facade surface: a public top-level value holding a mutable container' \
  sh "$scripts/check_facade_surface.sh" "$work/fs_value_mutable"

# Both rules match on package *and* name. A bare-name rule would let a second
# package publish a symbol and ride on the facade entry that belongs to the
# first: `frame` growing its own `col`, or `io` its own `WhenThen`.
mkfacadesurface "$work/fs_fn_collision" "$fs_root" "$fs_frame
pub fn col(String) -> @expr.Expr" "$fs_snap
fn col(String) -> @expr.Expr <- frame" 'pub using @expr {col}
pub using @frame {type DataFrame, type HtmlOptions}'
expect_out 1 'col (in frame)' \
  'facade surface: a second package publishing a facade function name' \
  sh "$scripts/check_facade_surface.sh" "$work/fs_fn_collision"

mkfacadesurface "$work/fs_type_collision" "$fs_root" "$fs_frame" "$fs_snap
intermediate WhenThen <- io
method WhenThen::then(Self) -> Self <- io" '' 'pub struct WhenThen {
  // private fields
}
pub fn WhenThen::then(Self) -> Self'
expect_out 1 'WhenThen (in io)' \
  'facade surface: an allowed intermediate name in the wrong package' \
  sh "$scripts/check_facade_surface.sh" "$work/fs_type_collision"

mkfacadesurface "$work/fs_mutable_field" "$fs_root" \
  "$(printf '%s\n' "$fs_frame" |
    awk '{ print } /^  escape : Bool$/ { print "  classes : Array[String]" }')" \
  "$fs_snap
field HtmlOptions.classes : Array[String] <- frame"
expect_out 1 'field HtmlOptions.classes : Array[String]' \
  'facade surface: a public field holding a mutable array' \
  sh "$scripts/check_facade_surface.sh" "$work/fs_mutable_field"

# `mut` on a public field is the same leak without the container, and it used to
# be doubly invisible: the field extractor matched only the plain `name : Type`
# form, so such a field entered neither the snapshot nor any rule. The snapshot
# here lists it — as the mutable-container case above does — so the case can only
# pass by the rule firing.
mkfacadesurface "$work/fs_mut_field" "$fs_root" \
  "$(printf '%s\n' "$fs_frame" | sed 's/^  escape : Bool$/  mut escape : Bool/')" \
  "$(printf '%s\n' "$fs_snap" |
    sed 's/^field HtmlOptions\.escape : Bool <- frame$/field HtmlOptions.mut escape : Bool <- frame/')"
expect_out 1 'a public `mut` field' \
  'facade surface: a public field is mutable' \
  sh "$scripts/check_facade_surface.sh" "$work/fs_mut_field"

# The constructor case is the same shape, and the one most easily mistaken for
# additive: an optional parameter with a default becoming required.
mkfacadesurface "$work/fs_required" "$fs_root" \
  "$(printf '%s\n' "$fs_frame" |
    sed 's/^pub fn DataFrame::DataFrame(Array\[@series.Series\]) -> Self$/pub fn DataFrame::DataFrame(Array[@series.Series], strict : Bool) -> Self/')" \
  "$fs_snap"
expect 1 'facade surface: a constructor gained a required parameter' \
  sh "$scripts/check_facade_surface.sh" "$work/fs_required"

mkfacadesurface "$work/fs_field" "$fs_root" \
  "$(printf '%s\n' "$fs_frame" |
    awk '{ print } /^  escape : Bool/ { print "  max_rows : Int?" }')" \
  "$fs_snap"
expect 1 'facade surface: a field added to a re-exported struct' \
  sh "$scripts/check_facade_surface.sh" "$work/fs_field"

# An `#alias` is a second callable spelling, so dropping it retracts a name.
mkfacadesurface "$work/fs_alias" "$fs_root" \
  "$(printf '%s\n' "$fs_frame" | grep -v '^#alias')" "$fs_snap"
expect 1 'facade surface: a method alias dropped' \
  sh "$scripts/check_facade_surface.sh" "$work/fs_alias"

# Reclassification, in both directions: a re-exported type demoted to a
# fluent-chain intermediate is as much a break as a new export.
mkfacadesurface "$work/fs_unexported" \
  "$(printf '%s\n' "$fs_root" | grep -v 'HtmlOptions')" "$fs_frame" "$fs_snap"
expect 1 'facade surface: a type no longer re-exported by the facade' \
  sh "$scripts/check_facade_surface.sh" "$work/fs_unexported"

mkfacadesurface "$work/fs_removed" \
  "$(printf '%s\n' "$fs_root" | grep -v -e 'pub fn col' -e '^#alias')" \
  "$fs_frame" "$fs_snap"
expect 1 'facade surface: a free function removed since the snapshot' \
  sh "$scripts/check_facade_surface.sh" "$work/fs_removed"

mkfacadesurface "$work/fs_moved" \
  "$(printf '%s\n' "$fs_root" | sed 's/@frame {type DataFrame}/@lazy {type DataFrame}/')" \
  "$fs_frame" "$fs_snap"
expect 1 'facade surface: a type changed source package' \
  sh "$scripts/check_facade_surface.sh" "$work/fs_moved"

mkfacadesurface "$work/fs_missing" "$fs_root" "$fs_frame" --
expect 1 'facade surface: snapshot absent' \
  sh "$scripts/check_facade_surface.sh" "$work/fs_missing"

# The allowlist is checked ahead of the snapshot, so a leaked public type fails
# even once someone has regenerated the snapshot over it — which is exactly the
# hole a regenerable-everything lock leaves.
mkfacadesurface "$work/fs_leak" "$fs_root" "$fs_frame
pub struct LeakedHelper {
  // private fields
}
pub fn LeakedHelper::run(Self) -> Int" "$fs_snap
intermediate LeakedHelper <- frame
method LeakedHelper::run <- frame"
expect 1 'facade surface: a public type outside the intermediate allowlist' \
  sh "$scripts/check_facade_surface.sh" "$work/fs_leak"

# The chart mirror keeps two surfaces: a main face on the facade and a deep
# spec-object family reached through `@chart` qualification, with chart_main
# pinning both directions. The fixture chart carries exactly the main-surface
# set — every name the real list pins — plus one deep tree (VegaScale, as a
# type, a method, and a free function) the pin must leave qualified, and the
# two chain steps (`FramePlot`, `Plot`) the intermediates list classifies
# ahead of the chart bucketing. The facade's type re-exports are read from
# the root interface (one exploded `pub using @chart {type X}` line per
# type) and its function re-exports from the facade source, so the fixture
# carries both.
fs_chart_types="Chart ChartKind ChartSpec VegaAggregate VegaAutoSize VegaBin VegaBinParams VegaChannel VegaChannelSort VegaExtent VegaPadding VegaRepeatRef VegaSort VegaSortChannel VegaStack VegaTimeUnit VegaType"
fs_chart_mbti="$(
  for t in $fs_chart_types; do
    printf 'pub struct %s {\n  // private fields\n}\n' "$t"
  done
  printf '%s\n' 'pub fn field(String) -> VegaChannel'
  printf '%s\n' 'pub fn constant(Json) -> VegaChannel'
  printf '%s\n' 'pub fn datum(Json) -> VegaChannel'
  printf '%s\n' 'pub fn format_vega_html(String) -> String'
  printf '%s\n' 'pub fn format_vega_lite(String) -> String'
  printf '%s\n' 'pub fn plot(String) -> FramePlot'
  printf '%s\n' 'pub fn write_vega_html(String) -> Unit'
  printf '%s\n' 'pub fn write_vega_lite(String) -> Unit'
  printf '%s\n' 'pub struct FramePlot {
  // private fields
}'
  printf '%s\n' 'pub struct Plot {
  // private fields
}'
  printf '%s\n' 'pub struct VegaScale {
  // private fields
}'
  printf '%s\n' 'pub fn VegaScale::log(Self) -> Self'
  printf '%s\n' 'pub fn scale_key(String) -> Int'
)"
fs_chart_root="$fs_root
$(for t in $fs_chart_types; do printf 'pub using @chart {type %s}\n' "$t"; done)"
fs_chart_facade="$fs_chart_root
$(for fn in field constant datum format_vega_html format_vega_lite plot write_vega_html write_vega_lite; do printf 'pub using @chart {%s}\n' "$fn"; done)"
fs_chart_snap="$( {
    printf '%s\n' "$fs_snap"
    for t in $fs_chart_types; do printf 'type %s <- chart\n' "$t"; done
    printf '%s\n' 'fn field(String) -> VegaChannel <- chart' \
      'fn constant(Json) -> VegaChannel <- chart' \
      'fn datum(Json) -> VegaChannel <- chart' \
      'fn format_vega_html(String) -> String <- chart' \
      'fn format_vega_lite(String) -> String <- chart' \
      'fn plot(String) -> FramePlot <- chart' \
      'fn write_vega_html(String) -> Unit <- chart' \
      'fn write_vega_lite(String) -> Unit <- chart' \
      'intermediate FramePlot <- chart' \
      'intermediate Plot <- chart' \
      'qualified VegaScale <- chart' \
      'method VegaScale::log(Self) -> Self <- chart' \
      'fn scale_key(String) -> Int <- chart'
  } | LC_ALL=C sort -u
)"

mkfacadesurface "$work/fs_chart_ok" "$fs_chart_root" "$fs_frame" "$fs_chart_snap" \
  "$fs_chart_facade" '' "$fs_chart_mbti"
expect 0 'facade surface: chart deep family stays qualified, main face rides the facade' \
  sh "$scripts/check_facade_surface.sh" "$work/fs_chart_ok"

# A deep tree name re-exported bare promises a facade symbol the chart_main
# line never drew — the quiet way the qualified family erodes. The snapshot
# line flips to a facade type along with the re-export, so it is the rule,
# not the diff, that refuses it.
mkfacadesurface "$work/fs_chart_bare" "$fs_chart_root
pub using @chart {type VegaScale}" "$fs_frame" \
  "$(printf '%s\n' "$fs_chart_snap" | sed 's/^qualified VegaScale <- chart$/type VegaScale <- chart/')" \
  "$fs_chart_facade
pub using @chart {type VegaScale}" '' "$fs_chart_mbti"
expect_out 1 'VegaScale' 'facade surface: a chart deep name on the facade' \
  sh "$scripts/check_facade_surface.sh" "$work/fs_chart_bare"

# Dropping a main-surface re-export while the list keeps the name: the type
# lands as an unreexported public type, and the pin's message names both
# directions.
mkfacadesurface "$work/fs_chart_dropped" \
  "$(printf '%s\n' "$fs_chart_root" | grep -v '{type ChartSpec}')" "$fs_frame" \
  "$(printf '%s\n' "$fs_chart_snap" | sed 's/^type ChartSpec <- chart$/intermediate ChartSpec <- chart/')" \
  "$(printf '%s\n' "$fs_chart_facade" | grep -v '{type ChartSpec}')" '' "$fs_chart_mbti"
expect_out 1 'ChartSpec' 'facade surface: a chart main type off the facade' \
  sh "$scripts/check_facade_surface.sh" "$work/fs_chart_dropped"

# ── internal package manifest ─────────────────────────────────────────────
mkinternal() {
  # mkinternal <dir> <disk-packages> <readme-body>
  # `<disk-packages>` is a space-separated list of `internal/<name>` packages
  # to create, each as a bare build manifest.
  mkdir -p "$1"
  (cd "$1" && git init -q . && git config user.email t@t &&
    git config user.name t && git config core.autocrlf false)
  for pkg in $2; do
    mkdir -p "$1/internal/$pkg"
    printf 'import {}\n' >"$1/internal/$pkg/moon.pkg"
  done
  printf '%s\n' "$3" >"$1/README.md"
  (cd "$1" && git add -A && git commit -qm f)
}

ip_readme='types/      value types
internal/column/   Arrow-style storage
internal/kernel/   vectorized expression kernels'

mkinternal "$work/ip_ok" "column kernel" "$ip_readme"
expect 0 'internal packages: doc and tree agree' \
  sh "$scripts/check_internal_packages.sh" "$work/ip_ok"

# An empty tree is not a clean tree: no manifest means the scan could not
# run, not that the tree agrees with the README.
mkdir -p "$work/ip_empty"
(cd "$work/ip_empty" && git init -q . && git config user.email t@t &&
  git config user.name t && git commit -qm empty --allow-empty)
expect_out 1 'no internal package manifests' \
  'internal packages: an empty tree is not a clean tree' \
  sh "$scripts/check_internal_packages.sh" "$work/ip_empty"

# The drift this exists for: a package extracted without saying what belongs
# in it, so the doc still describes the architecture it replaced.
mkinternal "$work/ip_undocumented" "column kernel text" "$ip_readme"
expect 1 'internal packages: a package the doc never mentions' \
  sh "$scripts/check_internal_packages.sh" "$work/ip_undocumented"

# A package named in prose but not as an inventory line: the structure block's
# `internal/<name>/` line start is what counts, so a prose mention does not
# document it.
mkinternal "$work/ip_prose_only" "column kernel" 'types/    value types
Storage (`internal/column`) and the expression kernels live in
module-internal packages a downstream module cannot import at all.'
expect 1 'internal packages: a package missing from the structure block' \
  sh "$scripts/check_internal_packages.sh" "$work/ip_prose_only"

mkinternal "$work/ip_stale" "column" "$ip_readme"
expect 1 'internal packages: a documented package that no longer exists' \
  sh "$scripts/check_internal_packages.sh" "$work/ip_stale"

# A nested home is the same architectural fact the README owes a line: the
# disk-side glob used to see one level only, so `internal/column/vector/`
# existed unlisted without a word from this guard. The README pattern takes
# the whole path, digits included — `vector32` below pins both halves.
mkinternal "$work/ip_nested" "column kernel column/vector32" \
'types/      value types
internal/column/   Arrow-style storage
internal/column/vector32/   vectorized kernels for one dtype family
internal/kernel/   vectorized expression kernels'
expect 0 'internal packages: a nested package documented by its full path' \
  sh "$scripts/check_internal_packages.sh" "$work/ip_nested"

mkinternal "$work/ip_nested_missing" "column kernel column/vector32" \
'types/      value types
internal/column/   Arrow-style storage
internal/kernel/   vectorized expression kernels'
expect 1 'internal packages: a nested package the doc never mentions' \
  sh "$scripts/check_internal_packages.sh" "$work/ip_nested_missing"

# ── production layering ───────────────────────────────────────────────────
mklayering() {
  # mklayering <dir> <frame-manifest> <internal-kernel-manifest> <root-manifest>
  # A miniature of the real graph: a root facade over seven public packages, a
  # `series` that owns the column, and the two internal layers below it. The
  # edge snapshot is generated from the fixture itself — these cases are about
  # the *rules*, and a rule violation must fail before the snapshot is even
  # consulted, so writing one that matches proves exactly that.
  mkdir -p "$1"
  (cd "$1" && git init -q . && git config user.email t@t &&
    git config user.name t && git config core.autocrlf false)
  for pkg in chart expr io types; do
    mkdir -p "$1/$pkg"
    # `types` is the bottom of the stack and depends on nothing in the module;
    # the rest sit on it.
    if [ "$pkg" = types ]; then
      printf 'import {\n}\n' >"$1/$pkg/moon.pkg"
    else
      printf 'import {\n  "ihb2032/MoonFrame/types",\n}\n' >"$1/$pkg/moon.pkg"
    fi
    printf 'package "ihb2032/MoonFrame/%s"\n' "$pkg" \
      >"$1/$pkg/pkg.generated.mbti"
  done
  mkdir -p "$1/series" "$1/frame" "$1/internal/column" "$1/internal/kernel"
  printf 'import {\n  "ihb2032/MoonFrame/internal/column",\n}\n' \
    >"$1/series/moon.pkg"
  printf 'import {\n  "ihb2032/MoonFrame/types",\n}\n' \
    >"$1/internal/column/moon.pkg"
  printf 'package "ihb2032/MoonFrame/series"\n' >"$1/series/pkg.generated.mbti"
  printf '%s\n' "$2" >"$1/frame/moon.pkg"
  printf '%s\n' "$3" >"$1/internal/kernel/moon.pkg"
  printf '%s\n' "$4" >"$1/moon.pkg"
  printf 'package "ihb2032/MoonFrame/frame"\n' >"$1/frame/pkg.generated.mbti"
  mkdir -p "$1/.github/scripts"
  (cd "$1" && git add -A && git commit -qm f)
  sh "$scripts/check_layering.sh" "$1" --write >/dev/null 2>&1 || true
}

# `frame` reaches the column only through `series`; its *test* block names the
# storage layer deliberately, which is the distinction the guard must draw.
ly_frame='import {
  "ihb2032/MoonFrame/series",
  "ihb2032/MoonFrame/internal/kernel",
}

import {
  "ihb2032/MoonFrame/internal/column",
} for "test"'
ly_kernel='import {
  "ihb2032/MoonFrame/internal/column",
  "ihb2032/MoonFrame/series",
}'
ly_root='import {
  "ihb2032/MoonFrame/chart",
  "ihb2032/MoonFrame/expr",
  "ihb2032/MoonFrame/frame",
  "ihb2032/MoonFrame/io",
  "ihb2032/MoonFrame/series",
  "ihb2032/MoonFrame/types",
}'

mklayering "$work/ly_ok" "$ly_frame" "$ly_kernel" "$ly_root"
expect 0 'layering: production graph obeys the rules (test imports reach further)' \
  sh "$scripts/check_layering.sh" "$work/ly_ok"

# A comment must not be able to disguise a production import block as a
# test-only one: the `for "test"` marker is read off the comment-stripped
# closer, so `} // for "test"` is a production block wearing a comment.
ly_disguised='import {
  "ihb2032/MoonFrame/internal/column",
} // for "test" — legacy spelling'
mklayering "$work/ly_disguised" "$ly_disguised" "$ly_kernel" "$ly_root"
expect_out 1 'imports internal/column' \
  'layering: a comment cannot disguise a production block as test-only' \
  sh "$scripts/check_layering.sh" "$work/ly_disguised"

mklayering "$work/ly_column" 'import {
  "ihb2032/MoonFrame/series",
  "ihb2032/MoonFrame/internal/column",
}' "$ly_kernel" "$ly_root"
expect_out 1 'imports internal/column' 'layering: frame imports the physical column layer' \
  sh "$scripts/check_layering.sh" "$work/ly_column"

# The execution engine's machinery is `frame`'s to drive: another public
# package reaching past it for the kernel routes computation around the layer
# that decides what a verb means.
mklayering "$work/ly_kernel_importer" "$ly_frame" "$ly_kernel" "$ly_root"
printf 'import {\n  "ihb2032/MoonFrame/types",\n  "ihb2032/MoonFrame/internal/kernel",\n}\n' \
  >"$work/ly_kernel_importer/io/moon.pkg"
(cd "$work/ly_kernel_importer" && git add -A && git commit -qm kernel)
expect_out 1 'imports internal/kernel' 'layering: a public package other than frame imports the kernel' \
  sh "$scripts/check_layering.sh" "$work/ly_kernel_importer"

mklayering "$work/ly_reverse" "$ly_frame" 'import {
  "ihb2032/MoonFrame/internal/column",
  "ihb2032/MoonFrame/frame",
}' "$ly_root"
expect_out 1 'stays below the verbs' 'layering: an internal package imports a verb package' \
  sh "$scripts/check_layering.sh" "$work/ly_reverse"

mklayering "$work/ly_root_dep" "$ly_frame" "$ly_kernel" 'import {
  "ihb2032/MoonFrame/chart",
  "ihb2032/MoonFrame/expr",
  "ihb2032/MoonFrame/frame",
  "ihb2032/MoonFrame/io",
  "ihb2032/MoonFrame/series",
  "ihb2032/MoonFrame/types",
  "ihb2032/MoonFrame/internal/kernel",
}'
expect_out 1 'the root facade imports' 'layering: the facade imports beyond the public packages' \
  sh "$scripts/check_layering.sh" "$work/ly_root_dep"

# The other direction, and the one the edge extractor could not see: the facade
# package's path *is* the module name, with no `/` after it, so an import of it
# read as no edge at all — leaving the one dependency that closes a loop through
# every package the facade re-exports invisible to all five rules above.
mklayering "$work/ly_imports_root" 'import {
  "ihb2032/MoonFrame/series",
  "ihb2032/MoonFrame/internal/kernel",
  "ihb2032/MoonFrame",
}' "$ly_kernel" "$ly_root"
expect_out 1 'imports the root facade' \
  'layering: a package below the facade imports it' \
  sh "$scripts/check_layering.sh" "$work/ly_imports_root"

mklayering "$work/ly_leak" "$ly_frame" "$ly_kernel" "$ly_root"
printf 'package "ihb2032/MoonFrame/frame"\n\nimport {\n  "ihb2032/MoonFrame/internal/column",\n}\n' \
  >"$work/ly_leak/frame/pkg.generated.mbti"
(cd "$work/ly_leak" && git add -A && git commit -qm leak)
expect_out 1 'names an internal package' 'layering: an internal package named in a public interface' \
  sh "$scripts/check_layering.sh" "$work/ly_leak"

# Direction, which a snapshot cannot hold: `types` depending on `series` is a
# reversal of the stack, not a new edge to consider.
mklayering "$work/ly_reversed" "$ly_frame" "$ly_kernel" "$ly_root"
printf 'import {\n  "ihb2032/MoonFrame/series",\n}\n' \
  >"$work/ly_reversed/types/moon.pkg"
(cd "$work/ly_reversed" && git add -A && git commit -qm reversed)
expect_out 1 'not in its allowed set' 'layering: a package depending upward' \
  sh "$scripts/check_layering.sh" "$work/ly_reversed"

# And the property that gives direction its meaning. This cycle runs the long
# way round — `expr` through `types` and back — so no single edge looks wrong.
mklayering "$work/ly_cycle" "$ly_frame" "$ly_kernel" "$ly_root"
printf 'import {\n  "ihb2032/MoonFrame/expr",\n}\n' \
  >"$work/ly_cycle/types/moon.pkg"
printf 'import {\n  "ihb2032/MoonFrame/types",\n}\n' >"$work/ly_cycle/expr/moon.pkg"
(cd "$work/ly_cycle" && git add -A && git commit -qm cycle)
expect_out 1 'has a cycle' 'layering: a dependency cycle' \
  sh "$scripts/check_layering.sh" "$work/ly_cycle"

# Everything the rules do not forbid is still pinned: a new edge between two
# packages breaks no rule, and is exactly the structural decision the snapshot
# is there to surface.
mklayering "$work/ly_new_edge" "$ly_frame" "$ly_kernel" "$ly_root"
printf 'import {\n  "ihb2032/MoonFrame/types",\n  "ihb2032/MoonFrame/series",\n}\n' \
  >"$work/ly_new_edge/expr/moon.pkg"
(cd "$work/ly_new_edge" && git add -A && git commit -qm edge)
expect_out 1 'dependency graph changed' 'layering: a new production edge the rules allow' \
  sh "$scripts/check_layering.sh" "$work/ly_new_edge"

mklayering "$work/ly_no_snapshot" "$ly_frame" "$ly_kernel" "$ly_root"
rm -f "$work/ly_no_snapshot/.github/scripts/layering.snapshot"
expect_out 1 'snapshot' 'layering: snapshot absent' \
  sh "$scripts/check_layering.sh" "$work/ly_no_snapshot"

# The way past every rule above: declare the imports in the legacy JSON
# manifest, which nothing here parses. The fixture's own JSON manifest is
# exempt — it belongs to a separate module built against the published facade.
mklayering "$work/ly_json" "$ly_frame" "$ly_kernel" "$ly_root"
mkdir -p "$work/ly_json/sneaky"
printf '{ "import": ["ihb2032/MoonFrame/frame"] }\n' \
  >"$work/ly_json/sneaky/moon.pkg.json"
(cd "$work/ly_json" && git add -A && git commit -qm json)
expect_out 1 'legacy JSON manifest' 'layering: a package outside the parsed manifests' \
  sh "$scripts/check_layering.sh" "$work/ly_json"

# A whitebox-test import is test configuration, exactly like a blackbox one.
# Reading it as a production edge would put a test-only dependency into the
# graph the rules are checked against — and `internal/column` carries such a
# block now, so this is one manifest away from mattering.
mklayering "$work/ly_wbtest" "$ly_frame" "$ly_kernel" "$ly_root"
printf 'import {\n}\n\nimport {\n  "ihb2032/MoonFrame/frame",\n} for "wbtest"\n' \
  >"$work/ly_wbtest/types/moon.pkg"
(cd "$work/ly_wbtest" && git add -A && git commit -qm wbtest)
expect 0 'layering: a whitebox-test import is not a production edge' \
  sh "$scripts/check_layering.sh" "$work/ly_wbtest"

mklayering "$work/ly_json_fixture" "$ly_frame" "$ly_kernel" "$ly_root"
mkdir -p "$work/ly_json_fixture/.github/fixtures/smoke"
printf '{ "import": ["ihb2032/MoonFrame"] }\n' \
  >"$work/ly_json_fixture/.github/fixtures/smoke/moon.pkg.json"
(cd "$work/ly_json_fixture" && git add -A && git commit -qm fixture)
expect 0 'layering: the CI fixture keeps its JSON manifest' \
  sh "$scripts/check_layering.sh" "$work/ly_json_fixture"

# The import reader (lib_moon_pkg.sh) refuses what it cannot parse, out loud —
# and reads the one-line spelling instead of dropping it. Each manifest below
# is a shape the old three-line awk read wrongly: silently (a single-line
# block vanished from the graph, taking its rules with it) or not at all (an
# indented closer left the block open, a dependency keyword it had never been
# told about never entered it). The single-line case carries an edge the rules
# must still refuse, so the fixture proves the edge survived the reader.
mklayering "$work/ly_single_line" 'import { "ihb2032/MoonFrame/internal/column" }' \
  "$ly_kernel" "$ly_root"
expect_out 1 'imports internal/column' \
  'layering: a single-line import block is read, not dropped' \
  sh "$scripts/check_layering.sh" "$work/ly_single_line"

mklayering "$work/ly_indented_close" 'import {
  "ihb2032/MoonFrame/series",
  }' "$ly_kernel" "$ly_root"
expect_out 1 'import reader refuses' \
  'layering: a block closed by an indented brace is refused' \
  sh "$scripts/check_layering.sh" "$work/ly_indented_close"

mklayering "$work/ly_preload" 'preload {
  "ihb2032/MoonFrame/internal/column",
}' "$ly_kernel" "$ly_root"
expect_out 1 'unrecognised statement `preload`' \
  'layering: a dependency keyword the reader does not know is refused' \
  sh "$scripts/check_layering.sh" "$work/ly_preload"

# ── engine seams ──────────────────────────────────────────────────────────
mkseams() {
  # mkseams <dir> <series-source> <snapshot-body|--> [test-source] [allowlist]
  # The optional fourth argument lands in a `_wbtest.mbt`, which the guard must
  # skip: a whitebox test compiles inside its own package, so a `pub` helper
  # there is not an external symbol at all. The fifth is the allowlist of seams
  # allowed to have no production caller (absent file = nothing allowed).
  #
  # Every fixture gets an `io` package that imports `series` and calls the
  # seams, because a seam nothing outside its package calls is a failure now:
  # without a consumer these fixtures would all trip that rule instead of
  # testing what they are named for. `io` and not `frame`, so the two fixtures
  # that write their own `frame` keep saying only what they mean to.
  mkdir -p "$1/series" "$1/io" "$1/.github/scripts"
  (cd "$1" && git init -q . && git config user.email t@t &&
    git config user.name t && git config core.autocrlf false)
  printf '%s\n' "$2" >"$1/series/series.mbt"
  printf 'import {\n  "ihb2032/MoonFrame/series",\n}\n' >"$1/io/moon.pkg"
  printf '///|\npub fn consume(c : Series) -> Int {\n  ignore(validity_bools(c))\n  ignore(reducer_for(c, ReduceOp::Sum))\n  ignore(after_the_value(c))\n  ignore(bool_cells(c))\n  0\n}\n' \
    >"$1/io/io.mbt"
  if [ "$3" != "--" ]; then
    printf '%s\n' "$3" >"$1/.github/scripts/engine_seams.snapshot"
  fi
  if [ $# -ge 4 ] && [ -n "$4" ]; then
    printf '%s\n' "$4" >"$1/series/series_wbtest.mbt"
  fi
  if [ $# -ge 5 ]; then
    printf '%s\n' "$5" >"$1/.github/scripts/engine_seams.allowlist"
  fi
  (cd "$1" && git add -A && git commit -qm f)
}

es_source='///|
/// A public constructor, no attributes: ordinary API, not a seam.
pub fn Series::from_ints(name : String, values : Array[Int64]) -> Series {
  ignore(name)
}

///|
/// A seam: shared across packages, hidden from the interface.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn validity_bools(column : Series) -> Array[Bool] {
  ignore(column)
}

///|
/// A wrapped signature, which the extractor joins into one line.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn reducer_for(
  column : Series,
  op : ReduceOp,
) -> (Int, @types.DataType) {
  ignore(column)
}

///|
/// A hidden enum two packages share: matchable and constructible by both, and
/// absent from every `.mbti`, so its variants ride in this snapshot.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub(all) enum ReduceOp {
  Sum
  Mean
}'
es_snap='series | doc_hidden internal_engine | pub fn reducer_for( column : Series, op : ReduceOp, ) -> (Int, @types.DataType) | used by: io
series | doc_hidden internal_engine | pub fn validity_bools(column : Series) -> Array[Bool] | used by: io
series | doc_hidden internal_engine | pub(all) enum ReduceOp
series | doc_hidden internal_engine | variant ReduceOp::Mean
series | doc_hidden internal_engine | variant ReduceOp::Sum'

es_orphan="$es_source

///|
#doc(hidden)
#internal(engine, \"MoonFrame execution engine API\")
pub fn Series::is_canonical(self : Series) -> Bool {
  ignore(self)
}"
es_orphan_snap="series | doc_hidden internal_engine | pub fn Series::is_canonical(self : Series) -> Bool | used by: (no production caller outside series)
$es_snap"


mkseams "$work/es_ok" "$es_source" "$es_snap"
expect 0 'engine seams: match the snapshot (an unattributed pub is not a seam)' \
  sh "$scripts/check_engine_seams.sh" "$work/es_ok"

mkseams "$work/es_added" "$es_source

///|
#doc(hidden)
#internal(engine, \"MoonFrame execution engine API\")
pub fn bool_cells(column : Series) -> Array[Bool]? {
  ignore(column)
}" "$es_snap"
expect_out 1 'hidden cross-package surface changed' 'engine seams: a new hidden seam' \
  sh "$scripts/check_engine_seams.sh" "$work/es_added"

# The widening this exists for: same name, same visibility, a return type that
# now hands another package a live buffer.
mkseams "$work/es_widened" \
  "$(printf '%s\n' "$es_source" |
    sed 's/-> Array\[Bool\] {/-> (Array[Bool], @column.Bitmap) {/')" \
  "$es_snap"
expect_out 1 'hidden cross-package surface changed' 'engine seams: a seam signature widened' \
  sh "$scripts/check_engine_seams.sh" "$work/es_widened"

# The attributes are a pair, and each half alone fails: an alert on a symbol
# the interface still publishes, or a symbol hidden from the interface — and so
# from every guard that reads one — with nothing stopping a downstream call.
# Adding a variant to a hidden shared enum widens the seam as surely as a
# signature change, and no `.mbti` records it.
mkseams "$work/es_variant" \
  "$(printf '%s\n' "$es_source" | awk '{ print } /^  Mean$/ { print "  Product" }')" \
  "$es_snap"
expect_out 1 'variant ReduceOp::Product' 'engine seams: a hidden enum gained a variant' \
  sh "$scripts/check_engine_seams.sh" "$work/es_variant"

mkseams "$work/es_unpaired" \
  "$(printf '%s\n' "$es_source" | grep -v '^#doc(hidden)$')" "$es_snap"
expect_out 1 'only one of the two attributes' \
  'engine seams: an alert without the interface hide' \
  sh "$scripts/check_engine_seams.sh" "$work/es_unpaired"

mkseams "$work/es_hidden_only" \
  "$(printf '%s\n' "$es_source" | grep -v '^#internal(engine')" "$es_snap"
expect_out 1 'only one of the two attributes' \
  'engine seams: hidden from the interface with no alert' \
  sh "$scripts/check_engine_seams.sh" "$work/es_hidden_only"

# A top-level value opens no body, so the signature joiner must take it as it
# stands — otherwise it swallows every declaration up to the next brace, and
# the seam after this one disappears from the snapshot.
mkseams "$work/es_value" "$es_source

///|
#doc(hidden)
#internal(engine, \"MoonFrame execution engine API\")
pub let seam_limit : Int = 3

///|
#doc(hidden)
#internal(engine, \"MoonFrame execution engine API\")
pub fn after_the_value(column : Series) -> Int {
  ignore(column)
}" 'series | doc_hidden internal_engine | pub fn after_the_value(column : Series) -> Int | used by: io
series | doc_hidden internal_engine | pub fn reducer_for( column : Series, op : ReduceOp, ) -> (Int, @types.DataType) | used by: io
series | doc_hidden internal_engine | pub fn validity_bools(column : Series) -> Array[Bool] | used by: io
series | doc_hidden internal_engine | pub let seam_limit : Int = 3
series | doc_hidden internal_engine | pub(all) enum ReduceOp
series | doc_hidden internal_engine | variant ReduceOp::Mean
series | doc_hidden internal_engine | variant ReduceOp::Sum'
expect 0 'engine seams: a top-level value seam, and the one after it' \
  sh "$scripts/check_engine_seams.sh" "$work/es_value"

# The caller scan reads a name, so two things have to keep it honest: a package
# that cannot import the declaring one is not searched at all, and a
# declaration of the same name is not a call. Both fixtures would otherwise
# report `frame` as a consumer and hide a seam nothing calls.
mkseams "$work/es_same_name" "$es_source" "$es_snap"
mkdir -p "$work/es_same_name/frame"
printf 'import {\n}\n' >"$work/es_same_name/frame/moon.pkg"
printf '///|\npub fn DataFrame::validity_bools(self : DataFrame) -> Int {\n  0\n}\n' \
  >"$work/es_same_name/frame/frame.mbt"
(cd "$work/es_same_name" && git add -A && git commit -qm samename)
expect 0 'engine seams: a same-named symbol in a package that cannot import the seam' \
  sh "$scripts/check_engine_seams.sh" "$work/es_same_name"

mkseams "$work/es_decl_only" "$es_source" "$es_snap"
mkdir -p "$work/es_decl_only/frame"
printf 'import {\n  "ihb2032/MoonFrame/series",\n}\n' \
  >"$work/es_decl_only/frame/moon.pkg"
printf '///|\npub fn DataFrame::validity_bools(self : DataFrame) -> Int {\n  0\n}\n' \
  >"$work/es_decl_only/frame/frame.mbt"
(cd "$work/es_decl_only" && git add -A && git commit -qm declonly)
expect 0 'engine seams: a declaration of the same name is not a call' \
  sh "$scripts/check_engine_seams.sh" "$work/es_decl_only"

# How the symbol is spelled at the call site carries the rest of the weight. A
# free function is never reached through a receiver, so `c.validity_bools(` is
# a method on something else — counting it would report a seam as live while
# nothing calls it, which is the false negative that lets a dead seam stay.
# A name inside a string or after `//` is not a call. It matters more here than
# anywhere: a seam credited with a caller it does not have slips past the "no
# production caller" rule and keeps a `pub` nobody needs. Each of these hides
# the seam's name where a raw grep would still find it, including the escaped
# quote a regex-based stripper mis-cuts.
for hidden_case in 'let msg = "validity_bools("' \
  'ignore(after_the_value(c)) // validity_bools(' \
  'let msg = "prefix \" validity_bools("' \
  'let msg = "// validity_bools("'; do
  mkseams "$work/es_hidden_call" "$es_source" "$es_snap"
  printf '///|\npub fn consume(c : Series) -> Int {\n  %s\n  ignore(reducer_for(c, ReduceOp::Sum))\n  ignore(after_the_value(c))\n  ignore(bool_cells(c))\n  0\n}\n' \
    "$hidden_case" >"$work/es_hidden_call/io/io.mbt"
  (cd "$work/es_hidden_call" && git add -A && git commit -qm hidden)
  expect_out 1 'no production caller outside its package' \
    "engine seams: a name hidden in text is not a call — $hidden_case" \
    sh "$scripts/check_engine_seams.sh" "$work/es_hidden_call"
  rm -rf "$work/es_hidden_call"
done

mkseams "$work/es_receiver" "$es_source" "$es_snap"
printf '///|\npub fn consume(c : Series) -> Int {\n  ignore(c.validity_bools())\n  ignore(reducer_for(c, ReduceOp::Sum))\n  ignore(after_the_value(c))\n  ignore(bool_cells(c))\n  0\n}\n' \
  >"$work/es_receiver/io/io.mbt"
(cd "$work/es_receiver" && git add -A && git commit -qm receiver)
expect_out 1 'no production caller outside its package' \
  'engine seams: a receiver call is not a call to the free function' \
  sh "$scripts/check_engine_seams.sh" "$work/es_receiver"

# The two spellings that *are* calls: package-qualified for a free function,
# and through the owning type for a method.
mkseams "$work/es_qualified" "$es_source" "$es_snap"
printf '///|\npub fn consume(c : Series) -> Int {\n  ignore(@series.validity_bools(c))\n  ignore(reducer_for(c, ReduceOp::Sum))\n  ignore(after_the_value(c))\n  ignore(bool_cells(c))\n  0\n}\n' \
  >"$work/es_qualified/io/io.mbt"
(cd "$work/es_qualified" && git add -A && git commit -qm qualified)
expect 0 'engine seams: a package-qualified free call counts' \
  sh "$scripts/check_engine_seams.sh" "$work/es_qualified"

mkseams "$work/es_type_call" "$es_orphan" "$(printf '%s\n' "$es_orphan_snap" |
  sed 's/pub fn Series::is_canonical(self : Series) -> Bool | used by: (no production caller outside series)/pub fn Series::is_canonical(self : Series) -> Bool | used by: io/')"
printf '///|\npub fn consume(c : Series) -> Int {\n  ignore(Series::is_canonical(c))\n  ignore(validity_bools(c))\n  ignore(reducer_for(c, ReduceOp::Sum))\n  ignore(after_the_value(c))\n  ignore(bool_cells(c))\n  0\n}\n' \
  >"$work/es_type_call/io/io.mbt"
(cd "$work/es_type_call" && git add -A && git commit -qm typecall)
expect 0 'engine seams: a Type::method call counts' \
  sh "$scripts/check_engine_seams.sh" "$work/es_type_call"

# A consumer writing into a buffer the seam handed it. Nothing about this
# shows up in an import, a signature, or a snapshot — the whole point of
# checking it here.
mkseams "$work/es_mutation" "$es_source" "$es_snap"
printf '///|\npub fn consume(c : Series) -> Int {\n  match c.storage().data() {\n    ColumnData::Int(a) => a[0] = 1L\n    _ => ()\n  }\n  ignore(validity_bools(c))\n  ignore(reducer_for(c, ReduceOp::Sum))\n  ignore(after_the_value(c))\n  ignore(bool_cells(c))\n  0\n}\n' \
  >"$work/es_mutation/io/io.mbt"
(cd "$work/es_mutation" && git add -A && git commit -qm mutation)
expect_out 1 'writes into a live column buffer' \
  'engine seams: a consumer mutating a column buffer' \
  sh "$scripts/check_engine_seams.sh" "$work/es_mutation"

# Writing into an array the consumer built itself is ordinary code, and a
# rule that cannot tell the two apart would just be turned off.
mkseams "$work/es_own_array" "$es_source" "$es_snap"
printf '///|\npub fn consume(c : Series) -> Int {\n  let out : Array[Int64] = [0L]\n  match c.storage().data() {\n    ColumnData::Int(a) => out[0] = a[0]\n    _ => ()\n  }\n  ignore(validity_bools(c))\n  ignore(reducer_for(c, ReduceOp::Sum))\n  ignore(after_the_value(c))\n  ignore(bool_cells(c))\n  0\n}\n' \
  >"$work/es_own_array/io/io.mbt"
(cd "$work/es_own_array" && git add -A && git commit -qm ownarray)
expect 0 'engine seams: writing into a locally built array is fine' \
  sh "$scripts/check_engine_seams.sh" "$work/es_own_array"

# An index assignment is the obvious way to write through the name and not the
# only one: `push` grows the column's own array just as destructively.
mkseams "$work/es_mutating_method" "$es_source" "$es_snap"
printf '///|\npub fn consume(c : Series) -> Int {\n  match c.storage().data() {\n    ColumnData::Int(a) => a.push(1L)\n    _ => ()\n  }\n  ignore(validity_bools(c))\n  ignore(reducer_for(c, ReduceOp::Sum))\n  ignore(after_the_value(c))\n  ignore(bool_cells(c))\n  0\n}\n' \
  >"$work/es_mutating_method/io/io.mbt"
(cd "$work/es_mutating_method" && git add -A && git commit -qm pushcase)
expect_out 1 'mutates a buffer the column owns' \
  'engine seams: a mutating method on a column buffer' \
  sh "$scripts/check_engine_seams.sh" "$work/es_mutating_method"

# And giving the buffer a second name does not make it a different buffer.
mkseams "$work/es_alias" "$es_source" "$es_snap"
printf '///|\npub fn consume(c : Series) -> Int {\n  match c.storage().data() {\n    ColumnData::Int(a) => {\n      let alias = a\n      alias[0] = 1L\n    }\n    _ => ()\n  }\n  ignore(validity_bools(c))\n  ignore(reducer_for(c, ReduceOp::Sum))\n  ignore(after_the_value(c))\n  ignore(bool_cells(c))\n  0\n}\n' \
  >"$work/es_alias/io/io.mbt"
(cd "$work/es_alias" && git add -A && git commit -qm aliascase)
expect_out 1 'writes into a live column buffer' \
  'engine seams: a one-hop alias of a column buffer' \
  sh "$scripts/check_engine_seams.sh" "$work/es_alias"

# The in-place method family is wider than push: the real core spellings
# (`rev_in_place`, the method-form setter) are mutations too, and a list that
# named dead spellings instead (`reverse`, `map_inplace`) never saw any of
# them.
mkseams "$work/es_in_place_family" "$es_source" "$es_snap"
printf '///|\npub fn consume(c : Series) -> Int {\n  match c.storage().data() {\n    ColumnData::Int(a) => {\n      a.set(0, 1L)\n      a.rev_in_place()\n      a.map_in_place(x => x)\n      a.truncate(1)\n      a.dedup()\n      a.drain(0, 1)\n      a.blit_to(a, 0, 0, 0)\n    }\n    _ => ()\n  }\n  ignore(validity_bools(c))\n  ignore(reducer_for(c, ReduceOp::Sum))\n  ignore(after_the_value(c))\n  ignore(bool_cells(c))\n  0\n}\n' \
  >"$work/es_in_place_family/io/io.mbt"
(cd "$work/es_in_place_family" && git add -A && git commit -qm inplacefamily)
expect_out 1 'rev_in_place(` mutates a buffer the column owns' \
  'engine seams: the in-place method family beyond push' \
  sh "$scripts/check_engine_seams.sh" "$work/es_in_place_family"

# A second alias is not a second buffer either. Names are collected in source
# order, and MoonBit will not let one be used before it is bound, so a chain is
# followed to whatever depth someone writes — the rule's own comment used to
# claim otherwise.
mkseams "$work/es_alias_chain" "$es_source" "$es_snap"
printf '///|\npub fn consume(c : Series) -> Int {\n  match c.storage().data() {\n    ColumnData::Int(a) => {\n      let one = a\n      let two = one\n      let three = two\n      three[0] = 1L\n    }\n    _ => ()\n  }\n  ignore(validity_bools(c))\n  ignore(reducer_for(c, ReduceOp::Sum))\n  ignore(after_the_value(c))\n  ignore(bool_cells(c))\n  0\n}\n' \
  >"$work/es_alias_chain/io/io.mbt"
(cd "$work/es_alias_chain" && git add -A && git commit -qm aliaschain)
expect_out 1 'writes into a live column buffer' \
  'engine seams: an alias chain is still the same buffer' \
  sh "$scripts/check_engine_seams.sh" "$work/es_alias_chain"

# A closure body is text in the same file, so a mutation hidden inside one is
# read like any other.
mkseams "$work/es_closure" "$es_source" "$es_snap"
printf '///|\npub fn consume(c : Series) -> Int {\n  match c.storage().data() {\n    ColumnData::Int(a) => {\n      let write = () => a.push(2L)\n      write()\n    }\n    _ => ()\n  }\n  ignore(validity_bools(c))\n  ignore(reducer_for(c, ReduceOp::Sum))\n  ignore(after_the_value(c))\n  ignore(bool_cells(c))\n  0\n}\n' \
  >"$work/es_closure/io/io.mbt"
(cd "$work/es_closure" && git add -A && git commit -qm closurecase)
expect_out 1 'mutates a buffer the column owns' \
  'engine seams: a mutation inside a closure is still a mutation' \
  sh "$scripts/check_engine_seams.sh" "$work/es_closure"

# `series` owns the column and not the buffers inside it, which is why its
# exemption was dropped. This is what dropping it bought.
mkseams "$work/es_series_writes" "$es_source

///|
pub fn tamper(c : Series) -> Unit {
  match c.storage().data() {
    ColumnData::Int(a) => a[0] = 9L
    _ => ()
  }
}" "$es_snap"
expect_out 1 'writes into a live column buffer' \
  'engine seams: the owning package is not exempt either' \
  sh "$scripts/check_engine_seams.sh" "$work/es_series_writes"

# The limit that matters, pinned rather than described: hand the buffer to a
# function and the write happens under a name this rule never saw bound. No
# reading of lines finds that one — a seam that hands back a read-only view
# instead of the array is what would, and that is an API change.
mkseams "$work/es_helper" "$es_source" "$es_snap"
printf '///|\nfn scribble(target : Array[Int64]) -> Unit {\n  target[0] = 1L\n}\n\n///|\npub fn consume(c : Series) -> Int {\n  match c.storage().data() {\n    ColumnData::Int(a) => scribble(a)\n    _ => ()\n  }\n  ignore(validity_bools(c))\n  ignore(reducer_for(c, ReduceOp::Sum))\n  ignore(after_the_value(c))\n  ignore(bool_cells(c))\n  0\n}\n' \
  >"$work/es_helper/io/io.mbt"
(cd "$work/es_helper" && git add -A && git commit -qm helpercase)
expect 0 'engine seams: a buffer mutated through a helper parameter escapes (known limit)' \
  sh "$scripts/check_engine_seams.sh" "$work/es_helper"

# The numeric fast path has its own reader, `numeric_data()`, handing back the
# same live arrays under a different enum. The rule knew one enum and its
# comment claimed it covered the buffers.
mkseams "$work/es_numeric_data" "$es_source" "$es_snap"
printf '///|\npub fn consume(c : Series) -> Int {\n  match c.storage().numeric_data() {\n    NumericData::Int(values) => values[0] = 0L\n    _ => ()\n  }\n  ignore(validity_bools(c))\n  ignore(reducer_for(c, ReduceOp::Sum))\n  ignore(after_the_value(c))\n  ignore(bool_cells(c))\n  0\n}\n' \
  >"$work/es_numeric_data/io/io.mbt"
(cd "$work/es_numeric_data" && git add -A && git commit -qm numericdata)
expect_out 1 'writes into a live column buffer' \
  'engine seams: the numeric buffer is a column buffer too' \
  sh "$scripts/check_engine_seams.sh" "$work/es_numeric_data"

# The limit, pinned rather than described. Two types can carry the same method
# name, and a receiver call cannot say which one it reached: here `io` calls
# `something.reducer_for(` on its own type, and the seam of that name is
# credited to `io` anyway. A clean caller list therefore means "nothing is
# obviously uncalled", not "everything left is needed" — if that ever changes,
# this case is what says so.
mkseams "$work/es_ambiguous" "$es_orphan" "$(printf '%s\n' "$es_orphan_snap" |
  sed 's/pub fn Series::is_canonical(self : Series) -> Bool | used by: (no production caller outside series)/pub fn Series::is_canonical(self : Series) -> Bool | used by: io/')"
printf '///|\npub struct Report {\n  n : Int\n}\n\n///|\npub fn Report::is_canonical(self : Report) -> Bool {\n  ignore(self)\n  true\n}\n\n///|\npub fn consume(c : Series, r : Report) -> Int {\n  ignore(r.is_canonical())\n  ignore(validity_bools(c))\n  ignore(reducer_for(c, ReduceOp::Sum))\n  ignore(after_the_value(c))\n  ignore(bool_cells(c))\n  0\n}\n' \
  >"$work/es_ambiguous/io/io.mbt"
(cd "$work/es_ambiguous" && git add -A && git commit -qm ambiguous)
expect 0 'engine seams: a same-named method on another type still counts (known limit)' \
  sh "$scripts/check_engine_seams.sh" "$work/es_ambiguous"

mkseams "$work/es_missing" "$es_source" --
expect_out 1 'snapshot' 'engine seams: snapshot absent' \
  sh "$scripts/check_engine_seams.sh" "$work/es_missing"

# The rule the allowlist exists for. A seam nothing outside its package calls
# is `pub` for no reason the architecture can state, and the snapshot used to
# record that quietly — which is how five of them survived a release cycle.
mkseams "$work/es_orphan" "$es_orphan" "$es_orphan_snap"
expect_out 1 'no production caller outside its package' \
  'engine seams: a seam nothing outside the package calls' \
  sh "$scripts/check_engine_seams.sh" "$work/es_orphan"

# The remediation has to name the file to edit. It said "add it to the list in
# this script" while the list had already moved to its own file, which sends a
# maintainer to fix the guard that just fired at them.
expect_out 1 '.github/scripts/engine_seams.allowlist' \
  'engine seams: the fix names the allowlist file' \
  sh "$scripts/check_engine_seams.sh" "$work/es_orphan"

# Listed, with a reason, in a file `--write` does not touch: allowed. This is
# also what pins the key spelling — `pkg/Symbol`, the reason after an em dash.
mkseams "$work/es_allowed" "$es_orphan" "$es_orphan_snap" '' \
  '# a comment, and a blank line, are both fine

series/Series::is_canonical — asserted by another package, which has no other way to see it'
expect 0 'engine seams: a caller-less seam listed with its reason' \
  sh "$scripts/check_engine_seams.sh" "$work/es_allowed"

# Regenerating must not be a way to accept one: the rule runs before --write.
mkseams "$work/es_orphan_write" "$es_orphan" "$es_orphan_snap"
expect_out 1 'no production caller outside its package' \
  'engine seams: --write does not launder a caller-less seam' \
  sh "$scripts/check_engine_seams.sh" "$work/es_orphan_write" --write

# And the list stays honest the other way: an entry for a seam that has a
# caller now (or was renamed, or deleted) is an exception nobody re-read.
mkseams "$work/es_stale_allow" "$es_source" "$es_snap" '' \
  'series/validity_bools — a reason that stopped being true when io started calling it'
expect_out 1 'an exception that is no longer needed' \
  'engine seams: an allowlist entry whose seam gained a caller' \
  sh "$scripts/check_engine_seams.sh" "$work/es_stale_allow"

expect_out 1 '.github/scripts/engine_seams.allowlist' \
  'engine seams: dropping a stale entry names the allowlist file' \
  sh "$scripts/check_engine_seams.sh" "$work/es_stale_allow"

# A test-only helper carrying the seam attributes is not part of the surface,
# in either test spelling. Left in scope it would land in the snapshot and fail
# CI over a symbol no caller outside its own package can name.
mkseams "$work/es_wbtest" "$es_source" "$es_snap" '///|
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn test_only_probe(column : Series) -> Int {
  ignore(column)
}'
expect 0 'engine seams: a whitebox test declaration is out of scope' \
  sh "$scripts/check_engine_seams.sh" "$work/es_wbtest"

# Both attributes on one line are both read. The pair rule used to see only
# whichever attribute opened the line, so `#doc(hidden) #internal(engine, …)`
# read as half-marked — the louder failure of the two directions, since the
# seam then failed as unpaired while carrying both attributes in the source.
es_inline=$(printf '%s\n' "$es_source" |
  sed -e 's|^#doc(hidden)$|#doc(hidden) #internal(engine, "MoonFrame execution engine API")|' \
    -e '/^#internal(engine/d')
mkseams "$work/es_attrs_inline" "$es_inline" "$es_snap"
expect 0 'engine seams: both attributes on one line are both read' \
  sh "$scripts/check_engine_seams.sh" "$work/es_attrs_inline"

# The manifest reader is wired into the caller scan: a manifest it refuses
# fails the run before any seam is credited or discredited, and the one-line
# import spelling still carries the edge that credits `io` with the calls —
# without it every seam here would read as caller-less instead.
mkseams "$work/es_manifest_single" "$es_source" "$es_snap"
printf 'import { "ihb2032/MoonFrame/series" }\n' \
  >"$work/es_manifest_single/io/moon.pkg"
(cd "$work/es_manifest_single" && git add -A && git commit -qm single)
expect 0 'engine seams: a single-line import block still credits the importer' \
  sh "$scripts/check_engine_seams.sh" "$work/es_manifest_single"

mkseams "$work/es_manifest_refused" "$es_source" "$es_snap"
printf 'preload {\n  "ihb2032/MoonFrame/series",\n}\n' \
  >"$work/es_manifest_refused/io/moon.pkg"
(cd "$work/es_manifest_refused" && git add -A && git commit -qm preload)
expect_out 1 'import reader refuses' \
  'engine seams: a manifest the import reader refuses fails the run' \
  sh "$scripts/check_engine_seams.sh" "$work/es_manifest_refused"

# ── internal surface ──────────────────────────────────────────────────────
mksurface() {
  # mksurface <dir> <internal-column-source> [allowlist] [kernel-source]
  # `series` imports `internal/column` and is where a legitimate caller lives;
  # the optional kernel source is a second consumer, for the case where the
  # only use is a function *passed* rather than called.
  mkdir -p "$1/internal/column" "$1/series" "$1/.github/scripts"
  (cd "$1" && git init -q . && git config user.email t@t &&
    git config user.name t && git config core.autocrlf false)
  printf 'import {\n}\n' >"$1/internal/column/moon.pkg"
  printf '%s\n' "$2" >"$1/internal/column/column.mbt"
  printf 'import {\n  "ihb2032/MoonFrame/internal/column",\n}\n' \
    >"$1/series/moon.pkg"
  printf '%s\n' "${4:-///|
pub fn read(c : BuiltinColumn) -> Int {
  ignore(c.len())
  0
}}" >"$1/series/series.mbt"
  if [ $# -ge 3 ] && [ -n "$3" ]; then
    printf '%s\n' "$3" >"$1/.github/scripts/internal_surface.allowlist"
  fi
  # The audit reads what the package publishes, so a fixture has to publish
  # something. Everything `pub` in the source is in the interface here, which
  # is the ordinary case; the fixtures that need the two to disagree overwrite
  # this file afterwards.
  {
    printf 'package "ihb2032/MoonFrame/internal/column"\n\n// Values\n'
    grep -E '^pub fn|^pub(\(all\))? (struct|enum|type|suberror) ' \
      "$1/internal/column/column.mbt" || true
  } >"$1/internal/column/pkg.generated.mbti"
  (cd "$1" && git add -A && git commit -qm f)
}

is_source='///|
/// Called from `series`: reachable, and stays `pub`.
pub fn BuiltinColumn::len(self : BuiltinColumn) -> Int {
  ignore(self)
}

///|
/// Nothing outside this package names it.
pub fn BuiltinColumn::placeholders_normalized(self : BuiltinColumn) -> Bool {
  ignore(self)
}'

mksurface "$work/is_unreachable" "$is_source"
expect_out 1 'nothing outside its package calls' \
  'internal surface: a pub nothing outside its package calls' \
  sh "$scripts/check_internal_surface.sh" "$work/is_unreachable"

# The module that owns the guard must carry its generated snapshot; the
# synthetic fixture trees have no moon.mod and are exempt (their interfaces
# cannot be regenerated without running the audit itself).
mksurface "$work/is_missing_snapshot" "$is_source"
printf 'name = "ihb2032/MoonFrame"\n' >"$work/is_missing_snapshot/moon.mod"
(cd "$work/is_missing_snapshot" && git add -A && git commit -qm moon)
expect_out 1 'internal_generated.snapshot is missing' \
  'internal surface: the module without its generated snapshot' \
  sh "$scripts/check_internal_surface.sh" "$work/is_missing_snapshot"

# An empty tree is not a clean audit.
mkdir -p "$work/is_empty"
(cd "$work/is_empty" && git init -q . && git config user.email t@t &&
  git config user.name t && git commit -qm empty --allow-empty)
expect_out 1 'no production MoonBit sources' \
  'internal surface: an empty tree is not a clean audit' \
  sh "$scripts/check_internal_surface.sh" "$work/is_empty"

mksurface "$work/is_listed" "$is_source" \
  '# a comment

internal/column/BuiltinColumn::placeholders_normalized — an invariant that exists to be asserted'
expect 0 'internal surface: an unreachable pub listed with its reason' \
  sh "$scripts/check_internal_surface.sh" "$work/is_listed"

# An entry for a symbol that has a caller now is an exception nobody re-read.
mksurface "$work/is_stale" "$is_source" \
  'internal/column/BuiltinColumn::placeholders_normalized — an invariant that exists to be asserted
internal/column/BuiltinColumn::len — a reason that stopped being true when series started calling it'
expect_out 1 'no longer needed' \
  'internal surface: an entry whose symbol gained a caller' \
  sh "$scripts/check_internal_surface.sh" "$work/is_stale"

# A free function handed to a higher-order kernel is used, though the call site
# never spells a parenthesis after its name — the false positive that made two
# real helpers look unreachable.
mksurface "$work/is_passed" '///|
pub fn BuiltinColumn::len(self : BuiltinColumn) -> Int {
  ignore(self)
}

///|
pub fn sign_i64(a : Int64) -> Int64 {
  a
}' '' '///|
pub fn read(c : BuiltinColumn) -> Int {
  ignore(c.len())
  apply(@column.sign_i64)
}'
expect 0 'internal surface: a function passed rather than called is used' \
  sh "$scripts/check_internal_surface.sh" "$work/is_passed"

# `pub fn[T]` is a declaration the audit has to see. Matching only the
# ungenerified spelling skipped every generic function silently — the audit
# reported a clean surface while one `pub` had never been looked at.
is_generic_source='///|
pub fn BuiltinColumn::len(self : BuiltinColumn) -> Int {
  ignore(self)
}

///|
pub fn[T] Bitmap::from_options(values : Array[T?]) -> Bitmap {
  ignore(values)
}'

mksurface "$work/is_generic" "$is_generic_source"
expect_out 1 'internal/column/Bitmap::from_options' \
  'internal surface: an unreachable generic pub fn' \
  sh "$scripts/check_internal_surface.sh" "$work/is_generic"

mksurface "$work/is_generic_listed" "$is_generic_source" \
  'internal/column/Bitmap::from_options — a reason, for the generic case'
expect 0 'internal surface: a listed generic pub fn' \
  sh "$scripts/check_internal_surface.sh" "$work/is_generic_listed"

# The stale half has to read the generic spelling too, or an entry for a
# generic function reads as "no such `pub fn`" and fails for the wrong reason.
mksurface "$work/is_generic_stale" '///|
pub fn BuiltinColumn::len(self : BuiltinColumn) -> Int {
  ignore(self)
}

///|
pub fn[T] Bitmap::from_options(values : Array[T?]) -> Bitmap {
  ignore(values)
}' 'internal/column/Bitmap::from_options — a reason that stopped being true' '///|
pub fn read(c : BuiltinColumn) -> Int {
  ignore(c.len())
  ignore(Bitmap::from_options([Some(1)]))
  0
}'
expect_out 1 'has a caller now' \
  'internal surface: a listed generic that gained a caller' \
  sh "$scripts/check_internal_surface.sh" "$work/is_generic_stale"
# A published field is the layout itself becoming reachable, so the interface
# of an internal package must not carry one. Written straight into the fixture
# rather than through the source builder: the rule reads the generated
# interface, which is what a reviewer sees.
mkmbti() {
  # mkmbti <dir> <struct-body>
  mkdir -p "$1/internal/column" "$1/.github/scripts"
  (cd "$1" && git init -q . && git config user.email t@t &&
    git config user.name t && git config core.autocrlf false)
  printf 'import {\n}\n' >"$1/internal/column/moon.pkg"
  printf '///|\nfn unused() -> Int {\n  0\n}\n' >"$1/internal/column/column.mbt"
  printf 'package "ihb2032/MoonFrame/internal/column"\n\n// Types and methods\npub struct Bitmap {\n%s} derive(Eq)\npub fn Bitmap::len(Self) -> Int\n' \
    "$2" >"$1/internal/column/pkg.generated.mbti"
  # A consumer, so the only thing this fixture can fail on is the field rule:
  # a type nothing outside names is a finding of its own.
  mkdir -p "$1/series"
  printf 'import {\n  "ihb2032/MoonFrame/internal/column",\n}\n' \
    >"$1/series/moon.pkg"
  printf '///|\nfn read(b : Bitmap) -> Int {\n  ignore(b)\n  0\n}\n' \
    >"$1/series/series.mbt"
  (cd "$1" && git add -A && git commit -qm f)
}

mkmbti "$work/is_field" '  bits : Bytes
  len : Int
'
expect_out 1 'a published field in an internal package' \
  'internal surface: a field in an internal interface' \
  sh "$scripts/check_internal_surface.sh" "$work/is_field"

mkmbti "$work/is_no_field" '  // private fields
'
expect 0 'internal surface: private fields leave the interface clean' \
  sh "$scripts/check_internal_surface.sh" "$work/is_no_field"

# `mut <name> : <type>` is a published field too, and the worst kind — the layer
# above could write through it. The pattern used to match only the plain form,
# so the one field shape most worth catching was the one it could not see.
mkmbti "$work/is_mut_field" '  mut len : Int
'
expect_out 1 'a published field in an internal package' \
  'internal surface: a mutable field in an internal interface' \
  sh "$scripts/check_internal_surface.sh" "$work/is_mut_field"

# Types are audited too: a `pub(all) enum` nobody outside names is capability
# handed over — the power to match and construct every variant — for no reason.
is_type_source='///|
pub fn BuiltinColumn::len(self : BuiltinColumn) -> Int {
  ignore(self)
}

///|
pub(all) enum Spare {
  One
  Two
}'

# A type's own methods and impls name it by construction, so accepting any
# mention of it in the package's interface let a type prove its own necessity:
# `pub fn Spare::equal` says Spare must be public because Spare's method needs
# it. Only another declaration carrying the type is evidence.
is_circular_source='///|
pub fn BuiltinColumn::len(self : BuiltinColumn) -> Int {
  ignore(self)
}

///|
pub(all) enum Spare {
  A
} derive(Eq)'

mksurface "$work/is_circular" "$is_circular_source"
printf 'package "ihb2032/MoonFrame/internal/column"\n\n// Types and methods\npub(all) enum Spare {\n  A\n} derive(Eq)\npub fn Spare::equal(Self, Self) -> Bool\npub fn Spare::not_equal(Self, Self) -> Bool\npub impl Eq for Spare\npub fn BuiltinColumn::len(Self) -> Int\n' \
  >"$work/is_circular/internal/column/pkg.generated.mbti"
(cd "$work/is_circular" && git add -A && git commit -qm circular)
expect_out 1 'internal/column/Spare' \
  'internal surface: a type carried only by its own methods is not justified' \
  sh "$scripts/check_internal_surface.sh" "$work/is_circular"

# Carried by another declaration — that is what forces `pub`, since a public
# definition cannot depend on a private type.
mksurface "$work/is_carried" "$is_circular_source"
printf 'package "ihb2032/MoonFrame/internal/column"\n\n// Types and methods\npub(all) enum Spare {\n  A\n} derive(Eq)\npub fn Spare::equal(Self, Self) -> Bool\npub impl Eq for Spare\npub fn BuiltinColumn::len(Self) -> Int\npub fn BuiltinColumn::spare(Self) -> Spare\n' \
  >"$work/is_carried/internal/column/pkg.generated.mbti"
(cd "$work/is_carried" && git add -A && git commit -qm carried)
expect 0 'internal surface: a type another declaration carries is justified' \
  sh "$scripts/check_internal_surface.sh" "$work/is_carried"

mksurface "$work/is_type" "$is_type_source"
expect_out 1 'internal/column/Spare' \
  'internal surface: a public type nobody outside names' \
  sh "$scripts/check_internal_surface.sh" "$work/is_type"

mksurface "$work/is_type_used" "$is_type_source" '' '///|
pub fn read(c : BuiltinColumn, s : Spare) -> Int {
  ignore(c.len())
  ignore(s)
  0
}'
expect 0 'internal surface: a type another package names is used' \
  sh "$scripts/check_internal_surface.sh" "$work/is_type_used"

# A name in a trailing comment or inside a string is not a use. Both kept a
# type alive that nothing called, which is the wrong direction for an audit
# whose job is finding the unused.
mksurface "$work/is_type_comment" "$is_type_source" '' '///|
pub fn read(c : BuiltinColumn) -> Int {
  ignore(c.len()) // a Spare would go here one day
  0
}'
expect_out 1 'internal/column/Spare' \
  'internal surface: a type named only in a trailing comment' \
  sh "$scripts/check_internal_surface.sh" "$work/is_type_comment"

mksurface "$work/is_type_string" "$is_type_source" '' '///|
pub fn read(c : BuiltinColumn) -> String {
  ignore(c.len())
  "Spare"
}'
expect_out 1 'internal/column/Spare' \
  'internal surface: a type named only inside a string' \
  sh "$scripts/check_internal_surface.sh" "$work/is_type_string"

# The escaped quote is where a regex-based stripper fails in the dangerous
# direction: it reads `"prefix \"` as the whole string and leaves the rest
# standing as code, inventing a use. Each of these hides the name in a string
# that a naive `"[^"]*"` would mis-cut.
for esc_case in 'let m = "prefix \" Spare"' \
  'let m = "prefix \\\\" + "x"' \
  'let m = "// Spare"' \
  'let m = "prefix \" // Spare"'; do
  mksurface "$work/is_type_escape" "$is_type_source" '' "///|
pub fn read(c : BuiltinColumn) -> Int {
  ignore(c.len())
  $esc_case
  0
}"
  expect_out 1 'internal/column/Spare' \
    "internal surface: a type hidden in a string — $esc_case" \
    sh "$scripts/check_internal_surface.sh" "$work/is_type_escape"
  rm -rf "$work/is_type_escape"
done

# A free function has the same ambiguity in its own shape: a bare token is how
# a caller passes one as a value, and also how a local of that name reads.
mksurface "$work/is_free_bare" '///|
pub fn BuiltinColumn::len(self : BuiltinColumn) -> Int {
  ignore(self)
}

///|
pub fn sign_i64(a : Int64) -> Int64 {
  a
}' '' '///|
pub fn read(c : BuiltinColumn) -> Int {
  ignore(c.len())
  let sign_i64 = 0
  sign_i64
}'
# The set that can only be credited by name is pinned, so the fixture writes it
# once before asserting on the report — the same two steps a maintainer takes.
sh "$scripts/check_internal_surface.sh" "$work/is_free_bare" --write >/dev/null
expect_out 0 'bare-name evidence only' \
  'internal surface: a free function credited by a bare token is reported' \
  sh "$scripts/check_internal_surface.sh" "$work/is_free_bare"

expect_out 0 'symbols audited' \
  'internal surface: the summary says audited, not reachable' \
  sh "$scripts/check_internal_surface.sh" "$work/is_free_bare"

# The limit of matching a method by short name, pinned rather than described:
# two types carry a `len`, only one is called from outside, and the audit
# credits both. A clean run means "nothing is obviously unreachable", not
# "everything left is needed" — if that ever changes, this case says so.
mksurface "$work/is_same_name" '///|
pub fn BuiltinColumn::len(self : BuiltinColumn) -> Int {
  ignore(self)
}

///|
pub fn Bitmap::len(self : Bitmap) -> Int {
  ignore(self)
}'
sh "$scripts/check_internal_surface.sh" "$work/is_same_name" --write >/dev/null
expect 0 'internal surface: a same-named method on another type still counts (known limit)' \
  sh "$scripts/check_internal_surface.sh" "$work/is_same_name"

# …and says so. Passing quietly and being checked should not look the same, so
# a credit that rests on a shared short name is listed as what it is.
expect_out 0 'credited by a shared name' \
  'internal surface: an ambiguous credit is reported, not implied' \
  sh "$scripts/check_internal_surface.sh" "$work/is_same_name"

# The set is pinned, so one more symbol falling into "cannot tell" is a diff
# somebody approves rather than a line in a passing run. Adding a second
# shared-name method to the same fixture changes the set.
printf '///|\npub fn Bitmap::get(self : Bitmap, i : Int) -> Int {\n  ignore(self)\n  i\n}\n\n///|\npub fn BuiltinColumn::get(self : BuiltinColumn, i : Int) -> Int {\n  ignore(self)\n  i\n}\n' \
  >>"$work/is_same_name/internal/column/column.mbt"
printf '///|\npub fn read2(c : BuiltinColumn) -> Int {\n  c.get(0)\n}\n' \
  >>"$work/is_same_name/series/series.mbt"
printf 'pub fn Bitmap::get(Self, Int) -> Int\npub fn BuiltinColumn::get(Self, Int) -> Int\n' \
  >>"$work/is_same_name/internal/column/pkg.generated.mbti"
(cd "$work/is_same_name" && git add -A && git commit -qm grew)
expect_out 1 'the set credited by name only changed' \
  'internal surface: a new unsettleable credit is a diff, not a footnote' \
  sh "$scripts/check_internal_surface.sh" "$work/is_same_name"

# The audit reads the interface, so a symbol kept out of it is a symbol the
# audit cannot see — and inside an internal package hiding one buys nothing the
# module boundary has not already bought.
mksurface "$work/is_hidden" "$is_source"
printf 'package "ihb2032/MoonFrame/internal/column"\n\n// Values\npub fn BuiltinColumn::len(Self) -> Int\n' \
  >"$work/is_hidden/internal/column/pkg.generated.mbti"
(cd "$work/is_hidden" && git add -A && git commit -qm hidden)
expect_out 1 'the generated interface does not carry' \
  'internal surface: a pub the interface omits is reported' \
  sh "$scripts/check_internal_surface.sh" "$work/is_hidden"

# The other direction: an interface entry with no source declaration is what a
# `derive` produces. It is real surface and it is counted, but no name-based
# rule can find its callers — so it is not audited, and an uncalled one is not
# a failure.
mksurface "$work/is_derived" "$is_source
"
printf 'pub fn BuiltinColumn::equal(Self, Self) -> Bool\npub impl Eq for BuiltinColumn\n' \
  >>"$work/is_derived/internal/column/pkg.generated.mbti"
printf '%s\n' 'internal/column/BuiltinColumn::placeholders_normalized — an invariant that exists to be asserted' \
  >"$work/is_derived/.github/scripts/internal_surface.allowlist"
(cd "$work/is_derived" && git add -A && git commit -qm derived)
expect_out 0 'derived / impl symbols' \
  'internal surface: a derived symbol is counted, not audited' \
  sh "$scripts/check_internal_surface.sh" "$work/is_derived"

# A caller that names the owner is exact, so it is not listed as ambiguous
# even when the short name is shared.
mksurface "$work/is_qualified" '///|
pub fn BuiltinColumn::len(self : BuiltinColumn) -> Int {
  ignore(self)
}

///|
pub fn Bitmap::len(self : Bitmap) -> Int {
  ignore(self)
}' '' '///|
pub fn read(c : BuiltinColumn, b : Bitmap) -> Int {
  ignore(BuiltinColumn::len(c))
  ignore(Bitmap::len(b))
  0
}'
got_out=$(sh "$scripts/check_internal_surface.sh" "$work/is_qualified" 2>&1 || true)
cases=$((cases + 1))
if printf '%s' "$got_out" | grep -q 'credited by a shared name'; then
  printf 'FAIL internal surface: an owner-qualified call is not ambiguous\n'
  printf '%s\n' "$got_out" | sed 's/^/     /'
  exit 1
fi

# The manifest reader, wired into the audit: the one-line import spelling
# still tells it who may call what (so `len` finds its caller and the run is
# clean), and a refused manifest fails the run before any symbol is called
# unreachable — an audit over an under-read graph searched no one.
mksurface "$work/is_manifest_single" '///|
pub fn BuiltinColumn::len(self : BuiltinColumn) -> Int {
  ignore(self)
}'
printf 'import { "ihb2032/MoonFrame/internal/column" }\n' \
  >"$work/is_manifest_single/series/moon.pkg"
(cd "$work/is_manifest_single" && git add -A && git commit -qm single)
expect 0 'internal surface: a single-line import block still finds the caller' \
  sh "$scripts/check_internal_surface.sh" "$work/is_manifest_single"

mksurface "$work/is_manifest_refused" "$is_source"
printf 'preload {\n  "ihb2032/MoonFrame/internal/column",\n}\n' \
  >"$work/is_manifest_refused/series/moon.pkg"
(cd "$work/is_manifest_refused" && git add -A && git commit -qm preload)
expect_out 1 'import reader refuses' \
  'internal surface: a refused manifest fails before any verdict' \
  sh "$scripts/check_internal_surface.sh" "$work/is_manifest_refused"

# ── comment references ────────────────────────────────────────────────────
# A fixture module with one package that declares things, one that names them
# in comments, and a prose file — the three places a reference can sit.
mkrefs() {
  # mkrefs <dir> <comment-carrying source> [prose]
  mkdir -p "$1/series" "$1/frame" "$1/docs"
  (cd "$1" && git init -q . && git config user.email t@t &&
    git config user.name t && git config core.autocrlf false)
  printf 'import {\n}\n' >"$1/series/moon.pkg"
  # The type is declared here, not merely carried by a method: a pair is only
  # checked when this module defines its owner, which is what keeps
  # `Double::to_string` out of the audit.
  printf '///|\npub struct Series {\n  n : Int\n}\n\n///|\npub fn gather_series(n : Int) -> Int {\n  n\n}\n\n///|\npub fn Series::len(self : Series) -> Int {\n  self.n\n}\n' \
    >"$1/series/series.mbt"
  printf 'import {\n  "ihb2032/MoonFrame/series",\n}\n' >"$1/frame/moon.pkg"
  printf '%s\n' "$2" >"$1/frame/frame.mbt"
  printf '%s\n' "${3:-# Guide}" >"$1/docs/guide.md"
  (cd "$1" && git add -A && git commit -qm f)
}

mkrefs "$work/cr_ok" '///|
/// Calls `@series.gather_series` and `Series::len`.
pub fn use_it() -> Int {
  0
}'
expect_out 0 'resolve' 'comment references: every reference resolves' \
  sh "$scripts/check_comment_references.sh" "$work/cr_ok"

# The layout rule: a comment may not navigate to a file even one that exists
# — resolvable is not the bar, absent is.
mkrefs "$work/cr_layout" '///|
/// Calls `@series.gather_series`, described in `series/series.mbt`.
pub fn use_it() -> Int {
  0
}'
expect_out 1 'navigates instead of explaining' \
  'comment references: a comment navigates to a file that is there' \
  sh "$scripts/check_comment_references.sh" "$work/cr_layout"

mkrefs "$work/cr_layout_self" '///|
/// This is the only place this file builds it.
pub fn use_it() -> Int {
  0
}'
expect_out 1 'points at its own file' \
  'comment references: a self-pointing comment' \
  sh "$scripts/check_comment_references.sh" "$work/cr_layout_self"

# A trailing comment is a comment: a reference riding after code on the same
# line is read exactly like one that leads the line, and a `//` inside a
# string literal opens nothing.
mkrefs "$work/cr_trailing_ref" 'pub fn use_it() -> Int {
  // see `@series.vanished_fn` — formerly here
  let url = "http://example.com/x"
  0
}'
expect_out 1 'does not declare' \
  'comment references: a trailing comment names a dead symbol' \
  sh "$scripts/check_comment_references.sh" "$work/cr_trailing_ref"

mkrefs "$work/cr_trailing_code_ref" 'pub fn use_it() -> Int {
  let n = 1 // `@series.gather_series` is fine; `@series.vanished_fn` is not
  n
}'
expect_out 1 'does not declare' \
  'comment references: a reference after code on the same line' \
  sh "$scripts/check_comment_references.sh" "$work/cr_trailing_code_ref"

mkrefs "$work/cr_trailing_layout" 'pub fn use_it() -> Int {
  let n = 1 // the shape lives in `series/series.mbt`
  n
}'
expect_out 1 'navigates instead of explaining' \
  'comment references: a trailing comment navigates to a file' \
  sh "$scripts/check_comment_references.sh" "$work/cr_trailing_layout"

# Two packages sharing a basename would make `@name` ambiguous; the guard
# refuses to run over an ambiguous module rather than resolve to whichever
# it saw last.
mkrefs "$work/cr_ambig" '///|
/// Calls `@series.gather_series`.
pub fn use_it() -> Int {
  0
}'
mkdir -p "$work/cr_ambig/internal/series"
printf 'import {\n}\n' >"$work/cr_ambig/internal/series/moon.pkg"
(cd "$work/cr_ambig" && git add -A && git commit -qm ambig)
expect_out 1 'ambiguous package qualifier' \
  'comment references: two packages sharing a basename' \
  sh "$scripts/check_comment_references.sh" "$work/cr_ambig"

mkrefs "$work/cr_pkg" '///|
/// Calls `@series.vanished_fn`.
pub fn use_it() -> Int {
  0
}'
expect_out 1 'does not declare' \
  'comment references: a package that does not declare the name' \
  sh "$scripts/check_comment_references.sh" "$work/cr_pkg"

# The qualified pair form names both halves: the type alone resolving is
# not evidence for the method, so the method half must be checked too.
mkrefs "$work/cr_pkg_method" '///|
/// Reads `@series.Series::vanished`.
pub fn use_it() -> Int {
  0
}'
expect_out 1 'does not declare' \
  'comment references: a package-qualified method the type does not have' \
  sh "$scripts/check_comment_references.sh" "$work/cr_pkg_method"

mkrefs "$work/cr_method" '///|
/// Reads `Series::vanished`.
pub fn use_it() -> Int {
  0
}'
expect_out 1 'has no such method' \
  'comment references: a method the type does not have' \
  sh "$scripts/check_comment_references.sh" "$work/cr_method"

# The standard library is not read here, so a pair whose owner this module does
# not define says nothing either way — flagging it would make the guard cry
# wolf on every `Double::to_string` in a doc comment.
mkrefs "$work/cr_stdlib" '///|
/// Formats with `Double::to_string` and clamps at `Int::MAX`.
pub fn use_it() -> Int {
  0
}'
expect 0 'comment references: a standard-library method is not this module'"'"'s to check' \
  sh "$scripts/check_comment_references.sh" "$work/cr_stdlib"

mkrefs "$work/cr_file" '///|
/// See `series/gone.mbt`.
pub fn use_it() -> Int {
  0
}'
expect_out 1 'no such file' 'comment references: a file that is not there' \
  sh "$scripts/check_comment_references.sh" "$work/cr_file"

# Evidence is code, never another comment: two comments naming the same dead
# symbol must not vouch for each other.
mkrefs "$work/cr_circular" '///|
/// One comment names `@series.ghost_fn`.
pub fn use_it() -> Int {
  0
}

///|
/// Another comment names `@series.ghost_fn` too.
pub fn use_it_again() -> Int {
  0
}'
expect_out 1 'does not declare' \
  'comment references: a second comment is not evidence for the first' \
  sh "$scripts/check_comment_references.sh" "$work/cr_circular"

mkrefs "$work/cr_marked" '///|
/// There is no dedicated `frame/frame_test.mbt`. (doc-guard: unresolved)
pub fn use_it() -> Int {
  0
}'
expect 0 'comment references: a deliberate absence carries its marker' \
  sh "$scripts/check_comment_references.sh" "$work/cr_marked"

# Prose is checked the same way, and its marker hides in an HTML comment so a
# reader of the rendered page never sees the machinery.
mkrefs "$work/cr_prose" '///|
/// Fine.
pub fn use_it() -> Int {
  0
}' '# Guide

The verb is `@series.gather_series`, and `@series.gone_fn` is not.'
expect_out 1 'does not declare' 'comment references: prose is checked too' \
  sh "$scripts/check_comment_references.sh" "$work/cr_prose"

mkrefs "$work/cr_prose_marked" '///|
/// Fine.
pub fn use_it() -> Int {
  0
}' '# Guide

There is no `@series.gone_fn`. <!-- doc-guard: unresolved -->'
expect 0 'comment references: a marker in prose hides from the reader' \
  sh "$scripts/check_comment_references.sh" "$work/cr_prose_marked"

# Code is not scanned — only comments. A symbol a package legitimately calls
# is not a reference to check, and a string that looks like one is not either.
mkrefs "$work/cr_code" '///|
/// Fine.
pub fn use_it() -> String {
  "@series.not_a_reference"
}'
expect 0 'comment references: code and strings are not comments' \
  sh "$scripts/check_comment_references.sh" "$work/cr_code"

# A block-string segment (`#|` after only whitespace) is neither comment nor
# code: a `//` inside one is text rather than a comment opener, so a dead
# reference riding one is not a claim being checked — and prose inside one is
# not *evidence* either, which is the half the declaration index used to get
# wrong: a `Type::method` pair spelled in a literal vouched for comments that
# named it, and two strings agreeing is not a declaration.
mkrefs "$work/cr_block_string" 'pub fn use_it() -> String {
  let s = #| see http://example.com//x — `@series.vanished_fn` rode here
  s
}'
expect 0 'comment references: a block-string line is not a comment' \
  sh "$scripts/check_comment_references.sh" "$work/cr_block_string"

mkrefs "$work/cr_block_evidence" '///|
/// Reads `Series::vanished`.
pub fn use_it() -> Int {
  0
}'
printf '///|\npub fn blocky() -> String {\n  let s = #| Series::vanished\n  s\n}\n' \
  >>"$work/cr_block_evidence/series/series.mbt"
(cd "$work/cr_block_evidence" && git add -A && git commit -qm blockstring)
expect_out 1 'has no such method' \
  'comment references: prose inside a block string is not declaration evidence' \
  sh "$scripts/check_comment_references.sh" "$work/cr_block_evidence"

# An ordinary string literal is no more a declaration than a block string:
# the same `Type::method` spelled inside `"..."` must not vouch for a comment.
mkrefs "$work/cr_string_evidence" '///|
/// Reads `Series::vanished`.
pub fn use_it() -> Int {
  0
}'
printf '///|\npub fn stringy() -> String {\n  let s = "Series::vanished"\n  s\n}\n' \
  >>"$work/cr_string_evidence/series/series.mbt"
(cd "$work/cr_string_evidence" && git add -A && git commit -qm string)
expect_out 1 'has no such method' \
  'comment references: prose inside a string is not declaration evidence' \
  sh "$scripts/check_comment_references.sh" "$work/cr_string_evidence"

# ── the repository itself ─────────────────────────────────────────────────
expect 0 'repo: version identity' sh "$scripts/check_version_identity.sh" "$root"
expect 0 'repo: stale names' sh "$scripts/check_stale_names.sh" "$root"
expect 0 'repo: enum surface' sh "$scripts/check_enum_surface.sh" "$root"
expect 0 'repo: facade surface' sh "$scripts/check_facade_surface.sh" "$root"
expect 0 'repo: internal packages' \
  sh "$scripts/check_internal_packages.sh" "$root"
expect 0 'repo: layering' sh "$scripts/check_layering.sh" "$root"
expect 0 'repo: engine seams' sh "$scripts/check_engine_seams.sh" "$root"
# The half no name-based rule can audit — a derived `equal` is reached through
# `==` — is pinned instead of counted, so one appearing is a diff. A review had
# to read every internal interface by hand to find thirteen published only
# because a test wanted an operator; this is what makes the fourteenth cheap.
mksurface "$work/is_derived_snap" "$is_source" \
  'internal/column/BuiltinColumn::placeholders_normalized — an invariant that exists to be asserted'
printf 'pub fn BuiltinColumn::equal(Self, Self) -> Bool\npub impl Eq for BuiltinColumn\n' \
  >>"$work/is_derived_snap/internal/column/pkg.generated.mbti"
(cd "$work/is_derived_snap" && git add -A && git commit -qm derived)
sh "$scripts/check_internal_surface.sh" "$work/is_derived_snap" --write >/dev/null
expect 0 'internal surface: the derived surface matches its snapshot' \
  sh "$scripts/check_internal_surface.sh" "$work/is_derived_snap"
printf 'pub fn Bitmap::equal(Self, Self) -> Bool\n' \
  >>"$work/is_derived_snap/internal/column/pkg.generated.mbti"
(cd "$work/is_derived_snap" && git add -A && git commit -qm grew)
expect_out 1 'derived / impl surface changed' \
  'internal surface: a new derived symbol is a diff, not a count' \
  sh "$scripts/check_internal_surface.sh" "$work/is_derived_snap"

expect 0 'repo: internal surface' \
  sh "$scripts/check_internal_surface.sh" "$root"
expect 0 'repo: comment references' \
  sh "$scripts/check_comment_references.sh" "$root"

printf 'doc guards: %s cases pass\n' "$cases"
