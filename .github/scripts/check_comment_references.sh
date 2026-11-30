#!/bin/sh
# A comment that names something is making a claim, and the two claims a
# machine can check are the ones that break silently: *where* a thing lives,
# and *whether it still exists*. Code that moves takes its own call sites with
# it and leaves every sentence about it behind — a file header describing an
# algorithm that moved a layer down, a note pointing at a test that was renamed
# when it moved, a cross-reference to a package that no longer holds the symbol.
# Nothing fails, so nothing says so, and the next reader is told something
# untrue by the file they opened to learn from.
#
# Scope: tracked Markdown, and comment lines in tracked `*.mbt` outside
# `examples/`. Those are the files whose prose describes MoonBit symbols, and the
# `.mbti` interfaces supply the index of what exists. Comments in the guard
# scripts, the CI workflow and the package manifests are *not* scanned — a
# reference that breaks there breaks silently, which is how this guard's own
# header once came to describe a mechanism the script below had replaced. If a
# shell or YAML comment starts carrying symbol references worth checking, widen
# the two file lists rather than the sentence above.
#
# Three reference shapes are checked, in those files:
#
#   * `@pkg.Name` / `@pkg.Type::method` — the package must be one of this
#     module's, and it must actually declare that name. A qualifier this module
#     does not define is external (`@debug`, `@string`, …) and is skipped, since
#     nothing here can say what it holds.
#   * `Type::method` — that exact pair must exist. A method renamed or moved to
#     another type breaks it; the type existing is not enough.
#   * `path/to/file.mbt`, `.md` or `.sh` — the file must exist. Resolution tries
#     the naming file's own directory first (a sibling), then the repository
#     root, then `docs/`, `.github/` and `.github/scripts/` — so a bare
#     `performance.md` or `check_layering.sh` resolves from anywhere, while a
#     source file has to say which package.
#
# A fourth rule sits after the resolution passes: a comment line in a tracked
# `*.mbt` (examples included) may not carry an internal `.mbt` path or a
# "this file" pointer at all — comments describe behaviour, not layout, and
# navigation is the prose that rots first. Prose keeps the linking convention;
# the two markers exempt a line here as everywhere.
#
# Evidence comes from code, never from other comments: a symbol two comments
# agree on and no declaration carries is exactly the drift being looked for.
#
# What it cannot check is the sentence around the name — a comment can name
# only living symbols and still describe behaviour that changed. That kind is
# found by reading, and by asking of every claim "what would prove this false".
# Neither can it see a reference in a file it does not read; the scope above is
# the whole of what a green run says.
#
# `docs/migration.md` is exempt: naming what was
# removed is its content. Elsewhere two markers skip a line, and which one
# to reach for is the difference between two claims. `doc-guard: historical`
# — the marker the stale-name guard also honours — says the name *was* real:
# this line is about the past. `doc-guard: unresolved` says the name is not
# meant to resolve at all: a convention every package follows (`deprecated.mbt`),
# a file deliberately absent ("no dedicated `foo_test.mbt`"), a basename four
# packages share. Both are claims a reader can check; neither is a way to
# silence a reference that simply broke.
#
# Usage: .github/scripts/check_comment_references.sh [repo-root]
# Exit 0 when every checked reference resolves; 1 otherwise.

set -eu

root="."
for arg in "$@"; do
  case "$arg" in
    *) root="$arg" ;;
  esac
done
cd "$root"

sources=$(git ls-files '*.mbt' | grep -v '^examples/' || true)
prose=$(git ls-files '*.md' | grep -v '^docs/migration\.md$' || true)
interfaces=$(git ls-files '*.mbti' | grep -v '^examples/' || true)

# The packages this module defines, by their qualifier — the last path segment,
# which is how a caller spells `@column` for `internal/column`.
pkg_dirs=$(git ls-files '*moon.pkg' | grep -v '^examples/' |
  while IFS= read -r m; do
    d=$(dirname "$m")
    [ "$d" != "." ] || d=""
    printf '%s\t%s\n' "${d##*/}" "$d"
  done | LC_ALL=C sort -u)

# The qualifier is the last path segment, so two packages sharing a basename
# would make `@name` resolve to whichever the lookup saw last — wrong in
# either direction. Refuse to run over an ambiguous module rather than pick.
pkg_dupes=$(printf '%s\n' "$pkg_dirs" | grep . | cut -f1 |
  LC_ALL=C sort | LC_ALL=C uniq -d)
if [ -n "$pkg_dupes" ]; then
  printf 'comment references: ambiguous package qualifier(s) — two packages share the basename:\n'
  printf '%s\n' "$pkg_dupes" | sed 's/^/  @/'
  exit 1
fi

# Everything below runs as three `awk` passes over file *lists*, not as a
# pipeline per file or per line. Written the obvious way — a `grep` and a `sed`
# for each of two hundred files, then one lookup per reference — this took long
# enough that nobody would run it locally, which is the same as not having it.
index=$(mktemp)
pairs=$(mktemp)
refs=$(mktemp)
paths=$(mktemp)
pkgmap=$(mktemp)
trap 'rm -f "$index" "$pairs" "$refs" "$paths" "$pkgmap" "$types"' EXIT INT TERM

# Pass 1 — what the code declares, by package directory. Comment lines are
# stripped first: a name two comments agree on and no declaration carries is
# exactly the drift being looked for, so it must not count as evidence. A
# line carrying a block-string segment marker (`#|` / `$|` — the multi-line
# literal syntax, the same rule lib_moonbit_source.sh's strip_noncode applies)
# is stripped with them, marker anywhere on the line: its text is a string, so
# a `Type::method` spelled inside one is a *quotation*, not a declaration, and
# the code before the marker is a `let` binding at most, never a declaration.
printf '%s\n%s\n' "$sources" "$interfaces" | grep . |
  xargs awk '
    function strip_strings(line,   out, i, n, c, in_string) {
      out = ""
      in_string = 0
      n = length(line)
      for (i = 1; i <= n; i++) {
        c = substr(line, i, 1)
        if (in_string) {
          if (c == "\\") { i++; continue }
          if (c == "\"") { in_string = 0; out = out "\"" }
          continue
        }
        if (c == "\"") { in_string = 1; out = out "\""; continue }
        out = out c
      }
      return out
    }
    FNR == 1 {
      dir = FILENAME
      if (!sub(/\/[^\/]*$/, "", dir)) dir = ""
      code = (FILENAME ~ /\.mbti$/)
    }
    !code && /^[[:space:]]*(\/\/\/|\/\/)/ { next }
    !code && /[#$]\|/ { next }
    {
      line = strip_strings($0)
      while (match(line, /[A-Za-z_][A-Za-z0-9_]*/)) {
        print dir "\t" substr(line, RSTART, RLENGTH)
        line = substr(line, RSTART + RLENGTH)
      }
    }
  ' | LC_ALL=C sort -u >"$index"

# The types this module defines. A pair whose owner is not one of them is a
# standard-library method (`Double::to_string`, `Int::MAX`): unreadable from
# here, so a miss would say nothing.
types=$(mktemp)
printf '%s\n%s\n' "$sources" "$interfaces" | grep . |
  xargs grep -hoE '^(pub(\(all\))? )?(priv )?(struct|enum|type|suberror) [A-Z][A-Za-z0-9_]*' |
  sed 's/.* //' | LC_ALL=C sort -u >"$types"

# Pass 2 — the `Type::method` pairs the code spells out, same rule — comments
# and block-string lines are not code, so neither can vouch for a pair (the
# block-string half is what a fixture pins: prose inside a literal is
# quotation, exactly like prose after `//`).
printf '%s\n%s\n' "$sources" "$interfaces" | grep . |
  xargs awk '
    function strip_strings(line,   out, i, n, c, in_string) {
      out = ""
      in_string = 0
      n = length(line)
      for (i = 1; i <= n; i++) {
        c = substr(line, i, 1)
        if (in_string) {
          if (c == "\\") { i++; continue }
          if (c == "\"") { in_string = 0; out = out "\"" }
          continue
        }
        if (c == "\"") { in_string = 1; out = out "\""; continue }
        out = out c
      }
      return out
    }
    FNR == 1 { code = (FILENAME ~ /\.mbti$/) }
    !code && /^[[:space:]]*(\/\/\/|\/\/)/ { next }
    !code && /[#$]\|/ { next }
    {
      line = strip_strings($0)
      # `#alias(short)` gives a method a second spelling, and a comment may
      # use either. The attribute sits above the declaration it renames, so
      # the name is held until that line arrives.
      if (match(line, /#alias\([[:space:]]*[A-Za-z_][A-Za-z0-9_]*[[:space:]]*\)/)) {
        pending = substr(line, RSTART, RLENGTH)
        gsub(/[^A-Za-z0-9_]/, "", pending)
        sub(/^alias/, "", pending)
        next
      }
      if (pending != "" && match(line, /fn[[:space:]]+[A-Z][A-Za-z0-9_]*::/)) {
        owner = substr(line, RSTART, RLENGTH)
        sub(/^fn[[:space:]]+/, "", owner)
        sub(/::$/, "", owner)
        print owner "::" pending
        pending = ""
      }
      while (match(line, /[A-Z][A-Za-z0-9_]*::[A-Za-z_][A-Za-z0-9_]*/)) {
        print substr(line, RSTART, RLENGTH)
        line = substr(line, RSTART + RLENGTH)
      }
    }
  ' | LC_ALL=C sort -u >"$pairs"

# Pass 3 — every backticked reference a comment carries. In source only comment
# lines can hold one; in prose every line can. A trailing comment — code,
# then `// …` — is read too: the comment part starts at the first `//`
# outside a string literal (a `"http://…"` inside one is not a comment),
# so a reference hiding after code on the same line cannot escape by
# spelling.
printf '%s\n' "$prose" | grep . >"$refs.prose" || true
printf '%s\n%s\n' "$sources" "$prose" | grep . |
  xargs awk -v proselist="$refs.prose" '
    BEGIN {
      while ((getline p < proselist) > 0) isprose[p] = 1
    }
    FNR == 1 { prose = (FILENAME in isprose) }
    function comment_part(line,    i, j, n, c, d) {
      n = length(line)
      i = 1
      while (i <= n) {
        c = substr(line, i, 1)
        if (c == "\"") {
          j = i + 1
          while (j <= n) {
            d = substr(line, j, 1)
            if (d == "\\") { j += 2; continue }
            if (d == "\"") break
            j++
          }
          i = j + 1
        } else if (c == "#" && substr(line, i + 1, 1) == "|") {
          # A block-string segment starts here and runs to end of line: what
          # follows is text, so a `//` further on opens no comment and a
          # backticked reference riding it is not a claim.
          return ""
        } else if (c == "$" && substr(line, i + 1, 1) == "|") {
          return ""
        } else if (c == "/" && substr(line, i + 1, 1) == "/") {
          return substr(line, i)
        } else {
          i++
        }
      }
      return ""
    }
    {
      if (prose) {
        line = $0
      } else {
        line = comment_part($0)
        if (line == "") next
      }
      if (line ~ /doc-guard: (historical|unresolved)/) next
      while (match(line, /`[^`]+`/)) {
        ref = substr(line, RSTART + 1, RLENGTH - 2)
        print FILENAME "\t" FNR "\t" ref
        line = substr(line, RSTART + RLENGTH)
      }
    }
  ' >"$refs"
rm -f "$refs.prose"

git ls-files >"$paths"
printf '%s\n' "$pkg_dirs" >"$pkgmap"

result=$(awk -F'\t' '
  FILENAME == idx  { declared[$1 "\t" $2] = 1; next }
  FILENAME == prs  { pair[$0] = 1; next }
  FILENAME == pth  { exists[$0] = 1; next }
  FILENAME == pmap { if ($1 != "") { pkgdir[$1] = $2; known[$1] = 1 } next }
  FILENAME == typ  { types[$0] = 1; next }
  {
    file = $1; no = $2; ref = $3
    if (ref == "") next
    dir = file
    if (!sub(/\/[^\/]*$/, "", dir)) dir = ""
    if (substr(ref, 1, 1) == "@" && index(ref, ".") > 0) {
      qual = substr(ref, 2, index(ref, ".") - 2)
      rest = substr(ref, index(ref, ".") + 1)
      bare = rest; sub(/\(.*/, "", bare)
      name = bare; sub(/::.*/, "", name)
      if (name == "" || qual ~ /[^A-Za-z0-9_]/ || name ~ /[^A-Za-z0-9_]/) next
      if (!(qual in known) && qual != "moonframe") { external++; next }
      d = (qual in pkgdir) ? pkgdir[qual] : ""
      checked++
      if (index(bare, "::") > 0) {
        # A qualified pair: the type must be declared by the package and
        # the Type::method pair must be spelled by code somewhere. The
        # type alone is no evidence for the method.
        if (!((d "\t" name) in declared) || !(bare in pair))
          printf "%s:%s: `%s` — `%s` does not declare `%s`\n", file, no, ref, qual, bare
      } else if (!((d "\t" name) in declared)) {
        printf "%s:%s: `%s` — `%s` does not declare `%s`\n", file, no, ref, qual, name
      }
      next
    }
    if (ref ~ /^[A-Z][A-Za-z0-9_]*::[A-Za-z_][A-Za-z0-9_]*$/) {
      # Only a type this module defines can be asked what methods it has.
      # `Double::to_string` and `Int::MAX` belong to the standard library,
      # which is not read here, so a miss would say nothing about the comment.
      owner = ref; sub(/::.*/, "", owner)
      if (!(owner in types)) { external++; next }
      checked++
      if (!(ref in pair))
        printf "%s:%s: `%s` — `%s` has no such method\n", file, no, ref, owner
      next
    }
    if (ref ~ /\.(mbt|md|sh)$/) {
      if (ref ~ /[^A-Za-z0-9_.\/-]/ || ref ~ /^[_.]/) next
      checked++
      if (!(ref in exists) && !(((dir == "") ? ref : dir "/" ref) in exists) &&
          !((".github/" ref) in exists) && !((".github/scripts/" ref) in exists) &&
          !(("docs/" ref) in exists))
        printf "%s:%s: `%s` — no such file\n", file, no, ref
      next
    }
  }
  END { printf "%%counts%%\t%d\t%d\n", checked, external }
' idx="$index" prs="$pairs" pth="$paths" pmap="$pkgmap" typ="$types" \
  "$index" "$pairs" "$paths" "$pkgmap" "$types" "$refs")

counts=$(printf '%s\n' "$result" | grep '^%counts%' || true)
bad=$(printf '%s\n' "$result" | grep -v '^%counts%' | grep . || true)
checked=$(printf '%s' "$counts" | cut -f2)
external=$(printf '%s' "$counts" | cut -f3)

# Pass 4 — comments describe behaviour, not layout. An internal `.mbt` path
# or a "this file" pointer navigates instead of explains, and navigational
# prose is the kind that rots first: the code moves, the sentence stays, and
# the next reader is told where something *used* to be. The behaviour-only
# sweep removed these by hand once; this pass is the fence. Unlike the
# resolution passes it covers `examples/` too — a pairing note there
# navigates just the same — but only comment lines in `*.mbt`: prose keeps
# the repository's linking convention (a guide may point at a file; a
# comment explains code). The two markers skip a line here as everywhere:
# `doc-guard: unresolved` for the convention notes that must name a
# test-file shape ("no dedicated `foo_test.mbt`"), `doc-guard: historical`
# for the past.
layout=$(git ls-files '*.mbt' | grep . |
  xargs awk '
    function comment_part(line,    i, j, n, c, d) {
      n = length(line)
      i = 1
      while (i <= n) {
        c = substr(line, i, 1)
        if (c == "\"") {
          j = i + 1
          while (j <= n) {
            d = substr(line, j, 1)
            if (d == "\\") { j += 2; continue }
            if (d == "\"") break
            j++
          }
          i = j + 1
        } else if (c == "#" && substr(line, i + 1, 1) == "|") {
          return ""
        } else if (c == "$" && substr(line, i + 1, 1) == "|") {
          return ""
        } else if (c == "/" && substr(line, i + 1, 1) == "/") {
          return substr(line, i)
        } else {
          i++
        }
      }
      return ""
    }
    {
      # The same block-string rule as the resolution passes, inside
      # comment_part: a segment is text, so a `.mbt` path or "this file"
      # inside one navigates nowhere.
      line = comment_part($0)
      if (line == "") next
      if (line ~ /doc-guard: (historical|unresolved)/) next
      while (match(line, /[A-Za-z0-9_.\/-]+\.mbt/)) {
        print FILENAME ":" FNR ": `" substr(line, RSTART, RLENGTH) "` — a comment navigates to a file; describe the behaviour instead"
        line = substr(line, RSTART + RLENGTH)
      }
      if (line ~ /this file/)
        print FILENAME ":" FNR ": a comment points at its own file; describe the behaviour instead"
    }
  ' || true)

if [ -n "$bad" ]; then
  printf 'comment references: a comment names something that is not there:\n'
  printf '%s\n' "$bad" | sed 's/^/  /'
  printf '  The name moved, was renamed, or is gone, and the sentence around it\n'
  printf '  is describing a repository that no longer exists. Fix the claim,\n'
  printf '  not just the name — what a comment gets wrong about *where* code\n'
  printf '  lives, it usually also gets wrong about what the code does. A line\n'
  printf '  that must name something removed carries `doc-guard: historical`.\n'
  exit 1
fi

if [ -n "$layout" ]; then
  printf 'comment references: a comment navigates instead of explaining:\n'
  printf '%s\n' "$layout" | sed 's/^/  /'
  printf '  Name the behaviour or the symbol that carries it, not the file it\n'
  printf '  sits in. A line that must name a file shape carries\n'
  printf '  `doc-guard: unresolved`.\n'
  exit 1
fi

printf 'comment references: %s resolve (%s external qualifiers skipped)\n' \
  "$checked" "$external"
