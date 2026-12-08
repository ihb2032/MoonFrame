# Project Agents.md Guide

This is a [MoonBit](https://docs.moonbitlang.com) project.

You can browse and install extra skills here:
<https://github.com/moonbitlang/skills>

## Project Structure

- MoonBit packages are organized per directory; each directory contains a
  `moon.pkg` file listing its dependencies. Each package has its files and
  blackbox test files (ending in `_test.mbt`) and whitebox test files (ending in
  `_wbtest.mbt`).

- In the toplevel directory, there is a `moon.mod` file listing module
  metadata.

## Coding convention

- MoonBit code is organized in block style, each block is separated by `///|`,
  the order of each block is irrelevant. In some refactorings, you can process
  block by block independently.

- Try to keep deprecated blocks in file called `deprecated.mbt` in each <!-- doc-guard: unresolved -->
  directory.

## Tooling

- `moon fmt` is used to format your code properly.

- `moon ide` provides project navigation helpers like `peek-def`, `outline`, and
  `find-references`. See $moonbit-agent-guide for details.

- `moon doc` generates the HTML API reference from the docstrings into
  `_build/doc` (`--serve` for a local preview server, at the address it
  prints) — the MoonBit counterpart of a Doxygen run. One source, three
  readers: the published reference on mooncakes.io and the GitHub Pages
  site (`docs.yml` deploys `_build/doc` to
  `https://ihb2032.github.io/MoonFrame/` on every merge to `main`) are both
  generated from the same docstrings, so a local run is a preview, never a
  second copy to maintain — and per-symbol detail belongs in the docstring,
  which every reader then picks up. The Windows local run is not
  trustworthy (it can report success while leaving the output incomplete),
  so the deploy workflow's Linux run is the word on whether the docs build.

- `moon info` is used to update the generated interface of the package, each
  package has a generated interface file `.mbti`, it is a brief formal
  description of the package. If nothing in `.mbti` changes, this means your
  change does not bring the visible changes to the external package users, it is
  typically a safe refactoring.

- In the last step, run `moon info && moon fmt` to update the interface and
  format the code. Check the diffs of `.mbti` file to see if the changes are
  expected.

- Run `moon test` to check tests pass. MoonBit supports snapshot testing; when
  changes affect outputs, run `moon test --update` to refresh snapshots.

- Prefer `assert_eq` or `assert_true(pattern is Pattern(...))` for results that
  are stable or very unlikely to change. Use snapshot tests to record current
  behavior. For solid, well-defined results (e.g. scientific computations),
  prefer assertion tests. You can use `moon coverage analyze > uncovered.log` to
  see which parts of your code are not covered by tests.

## One fact, one home

Every drift this repository has had came from the same shape: a fact written in
two places, changed in one. The equality contract lived in a docstring and in
the API guide; the import allowlist lived in three documents and a script; a
release number lived on six pages. Each time, the copy nobody edited became a
confident, wrong instruction.

So a fact gets one home, and everything else points at it. Where it goes:

| Fact | Home |
| --- | --- |
| A rule CI enforces (imports, seams, surfaces) | the guard script that enforces it — it cannot silently stop being true |
| The structural invariants of a `DataFrame` | `frame/invariants.mbt` (INV1–INV5) |
| What one symbol does | its docstring — the reference on mooncakes.io / GitHub Pages is generated from it |
| A cross-cutting contract (the error model, the optimizer's) | the docstring of the symbol that owns it — `DataError` for errors, `LazyFrame::collect` for the optimizer |
| Cost and complexity | `docs/performance.md` |
| How MoonFrame differs from Polars / pandas | `docs/comparison.md` |
| How to upgrade | `docs/migration.md` |
| What a release changed | the GitHub release notes, written when the release is cut |
| What each guard governs and how to run it | this file |

A pointer is not a copy: "the import allowlist is in `check_layering.sh`" stays
true when the allowlist changes, while "`internal/column` is imported by
`series` and `internal/kernel`" does not. Prefer describing *why* something is
where it is — that is what a second file can add without duplicating the fact —
and leave the enumerable part to its home. When you catch yourself restating a
rule for the reader's convenience, link instead.

## Documentation guards

CI protects prose the way it protects code, for the parts of it that can be
checked mechanically. Run them the same way CI does — from Git Bash or WSL on
Windows, where `sh` is not on the default PowerShell `PATH`:

```sh
sh .github/scripts/doc_guards_test.sh      # the guards' own self-test
sh .github/scripts/check_version_identity.sh
sh .github/scripts/check_stale_names.sh
sh .github/scripts/check_enum_surface.sh
sh .github/scripts/check_facade_surface.sh
sh .github/scripts/check_internal_packages.sh
sh .github/scripts/check_layering.sh
sh .github/scripts/check_engine_seams.sh
sh .github/scripts/check_internal_surface.sh
sh .github/scripts/check_comment_references.sh
```

The self-test is the slow one, and slow enough on Windows to look stuck: it runs
~190 cases, most of them a whole guard over a fixture tree, which is under a
minute on the Linux runner and around 25 on Git Bash, where `fork` is emulated.
While iterating on one guard, run that guard alone — each is seconds — and leave
the sweep to the push.

- **Version identity** — `moon.mod` and `docs/migration.md` must name one
  release, and nothing else names one at all:
  the guides describe `main` and promise the facade surface, so a reader never
  has to reconcile two numbers, and prose never goes stale for saying which
  release it belongs to. Both halves are enforced — the two are compared, and
  every other tracked piece of prose (Markdown, the workflow and every
  manifest — a nested fixture manifest included, except that fixture module's
  own `version` key, which is not MoonFrame's release — and
  comment lines in sources) is scanned for a release-shaped version, with
  third-party versions excluded by a list in the guard and a past release opting
  out through `doc-guard: historical`. (Per-release history is the GitHub
  release notes, written when each release is cut — not tracked prose, so not a
  home the guard reads.) While a release is being prepared on
  `main`, the migration guide's newest heading carries `(unreleased)` and
  `moon.mod` still publishes the arrow's source version; **cutting the release
  means dropping that marker and bumping `moon.mod` together**, which is what
  the guard enforces.
- **Enum surface** — the exact variant set of every public `pub(all)` enum /
  suberror is pinned in `.github/scripts/enum_surface.snapshot`. Adding,
  removing, or renaming a variant is source-breaking under exhaustive `match`,
  so it fails here until the snapshot is regenerated deliberately
  (`sh .github/scripts/check_enum_surface.sh --write`). The two error-detail
  enums are the exception — they carry `#non_exhaustive`, so adding a shape
  there breaks no downstream match, but it still regenerates this snapshot:
  the lock is what makes the addition deliberate, not what makes it breaking.
  The attribute also has an in-module cost the snapshot cannot see: a `match`
  on a `#non_exhaustive` enum outside its defining package must carry a `..`
  arm, unreachable while the variant set is closed and so uncoverable — which
  is why only an enum whose exhaustive matches all live in its own package
  can take it (`DataError` cannot: `suberror` rejects the attribute, and
  `DataType` / `Scalar` are matched across the engine). A variant payload is
  a public field in every way that matters — a caller constructs it with its
  own container and matches it back out — so the guard also refuses a
  mutable container in a `pub(all)` variant unless the variant is listed in
  `.github/scripts/enum_array_payloads.allowlist` with its reason (the chart
  mirror's array-carrying variants are listed: the builders copy, and a
  direct variant construction is explicit AST ownership).
- **Facade surface** — the whole callable surface the facade promises is
  pinned in `.github/scripts/facade_surface.snapshot`, **with signatures**.
  Re-exporting a *type* carries everything callable on it — constructors,
  methods (including the ones `pub extend` exposes), `#alias` spellings, trait
  impls, public fields — so the snapshot covers every public package's symbols,
  tagged with its source package and with whether the facade names the type or
  leaves it a fluent-chain intermediate. Signatures matter because half of what
  breaks a caller leaves the names alone: a parameter type, a `raise`
  appearing, an optional parameter becoming required, a field widening to `?`.
  Four rules sit ahead of the snapshot, so regenerating cannot legalize them:
  only the fluent-chain types on the guard's intermediates list may be public
  without being re-exported — chart's `FramePlot` / `Plot` among them, which
  is why the intermediates list is consulted ahead of the chart bucketing
  below; every public free function or top-level value must have a facade
  counterpart
  (nothing chains to one, so one the facade omits is unreachable through the
  supported surface) — the one deliberate exception being `io`'s string-level
  serialiser family, reached through `@io` qualification the way the chain
  steps are reached by chaining; **no public field may hold a mutable container** (`Array` /
  `Map` / …) — reading one hands the container itself to the caller; and **no
  public field may be `mut`**, which would let a caller write through it. Keep a
  container field `priv` behind an accessor that copies, as
  `CsvReadOptions::null_values` and `JoinOptions::on_keys` do. `moon info` and the downstream fixture catch
  under-exports and interface drift; this catches an *over-export* — a symbol
  that reaches callers as `@moonframe.Type::method` without any facade change, <!-- doc-guard: unresolved -->
  and becomes a breaking change once published. Any add / remove /
  reclassification / source-package change fails until the snapshot is
  regenerated (`sh .github/scripts/check_facade_surface.sh --write`). The
  chart package is a deliberate two-way exception to "every public type
  rides the facade": its **main face** (the spec type, the mark enum, the
  channel family and its builders, the `plot` entry — the `chart_main` list
  in the guard) is
  re-exported, and its **deep mirror family** (the spec-object trees:
  scales, axes, legends, header, projection, title parameters, transforms,
  params, and config) is
  reached through `@chart` qualification, the io string-serialiser
  precedent widened to a package. The pin holds both directions: a
  `chart_main` name off the facade fails, a deep name on it fails, a list
  entry whose symbol vanished fails, and deep types are tagged `qualified`
  in the snapshot rather than `intermediate`.
- **Stale names** — a removed identifier must not appear in current-state prose
  or in a comment that explains something: tracked `*.md`, `*.mbt`, the CI
  workflow and the package manifests. The guard scripts are not scanned — the
  list of removed names lives in one of them. `docs/migration.md`
  is exempt (history is its content); a line that must
  name one takes the marker
  `doc-guard: historical`. It matches distinctive spellings only — a bare word
  like `take` names live methods too — and it cannot see a *claim* that drifted
  rather than a name. **When a symbol's visibility or representation changes,
  re-read the migration sections that describe it**: those are
  current-state prose that no guard scans, and they have shipped statements
  contradicting the interface they document.
- **Internal packages** — the set of `internal/` package *names* on disk (at
  any nesting depth) must
  equal the set README's repository-structure block names.
  They have no public surface, so no guard but layering notices one appearing or
  disappearing (and layering sees the edges, not the prose) — and an internal
  package is where a whole class of work is
  supposed to live, so one the doc never mentions gets bypassed. It checks
  names, not whether the descriptions are accurate.
- **Layering** — the production package graph, read off the `moon.pkg`
  manifests. Which package may import which is written once, in the guard that
  enforces it (`.github/scripts/check_layering.sh`) — the import allowlists,
  the packages that may reach the storage and kernel layers, the facade's exact
  dependency set, and the ban on an internal type in a public
  `pkg.generated.mbti`. Two rules hold the *direction* the snapshot cannot: each package
  declares what it may depend on, and the graph must stay acyclic — a
  reversal or a cycle is not a new edge to accept but a change of what the
  stack means. Every other production edge is pinned in
  `.github/scripts/layering.snapshot`, so a new dependency lands deliberately
  (`sh .github/scripts/check_layering.sh --write`). Test-only import blocks are
  exempt by design (`frame`'s tests name `StorageKind`). Changing the layering
  means changing the rule in the guard first, then updating `README.mbt.md` if
  the layer overview changes.
- **Engine seams** — every `pub` symbol in a public package carrying
  `#internal(engine, …)` / `#doc(hidden)`, with its normalised signature,
  pinned in `.github/scripts/engine_seams.snapshot`, including the variants of
  a hidden `pub(all)` enum, which the enum-surface lock cannot see either.
  `#doc(hidden)` keeps these out of the generated interface, which is exactly
  why the facade lock cannot see them; this is where adding one — or widening
  one, a seam that starts handing another package a mutable buffer — has to be
  noticed
  (`sh .github/scripts/check_engine_seams.sh --write`). The two attributes are
  a pair and either half alone is rejected outright: an alert on a symbol the
  interface still publishes, or — the quieter mistake — a symbol hidden from
  the interface, and so from every guard that reads one, with nothing stopping
  a downstream call. The snapshot doubles as a count to watch at release time:
  the seams have grown a steady two or three per operator family, and only a
  deliberate consolidation pass has ever reversed the line — a release that
  bumps the count owes the diff a look.
- **Internal surface** — the same question, asked inside the module. A `pub`
  function or type in an `internal/` package must be used by another package;
  otherwise it is package-private (its tests move in with it, as `_wbtest.mbt`)
  or deleted. One that could be neither — an invariant predicate exists to be
  asserted, so it has no caller and `unused_value` refuses to let it be private —
  would take a line with its reason in
  `.github/scripts/internal_surface.allowlist`; the guard reports how many are
  in there. The symbols come from the
  package's generated interface rather than its source, which is what makes the
  count complete: a `derive`'s methods and every `pub impl` are in it. A source
  `pub fn` the interface does *not* carry fails outright — inside an internal
  package `#doc(hidden)` buys nothing the module boundary has not already
  bought, and it hides the symbol from every reader of the interface, this
  audit included. Fields never appear in one either: a field publishes the
  layout where the methods beside it publish what a consumer needs. Callers are
  matched by spelling, and where a spelling cannot say *which* symbol was meant
  (`.len(`, or a bare free-function token), the compiler is asked instead — the
  symbol is made private, the module is type-checked, and a diagnostic in
  another package proves the call. Probes run one batch per package, with a
  second pass alone for whatever the batch left unproven, since the first
  package to fail blocks the ones above it. Where no toolchain is available the
  unsettled set is pinned in `.github/scripts/internal_surface.ambiguous`
  instead (`sh .github/scripts/check_internal_surface.sh --write`). The methods
  a `derive` generates and the `pub impl` / `pub extend` lines stay outside the
  audit — a derived `equal` is reached through `==` and through the `derive` of
  any type embedding this one, neither of which writes its name — so they are
  **pinned** in `.github/scripts/internal_generated.snapshot` rather than
  audited. A count going up says something grew without saying what; the
  snapshot makes the next one a question to answer — but the question is about
  the *impl*, not the method beside it. MoonBit promotes a trait impl's methods
  to regular methods ([0079]), and neither half of that can be declined: leaving
  the `pub extend` out is a deprecation error, and writing a non-`pub` one makes
  `equal` an unused function. So an impl a package must keep visible publishes
  `equal` / `not_equal` / `to_repr` with it, and every such line in the snapshot
  is forced by an impl above it: `ColumnStorage`'s content equality (which
  `Series` and `DataFrame` compare through), the `Debug` chain their `derive`
  needs down to the buffers, `StorageKind`'s reader for `frame`'s
  backend assertions, the AST tags whose `Eq` the node comparison in
  `internal/ir/equality_wbtest.mbt` consumes, and the internal codec tag enums
  (`internal/avro`'s `Codec` and `internal/iceberg`'s `IcebergFileKind` /
  `IcebergTransform`). The answer to "does this need to be
  here" is therefore whether *production* needs that impl at all: if only a test
  wants the operator, the impl belongs in a `_wbtest.mbt`, which compiles inside
  its package and publishes nothing — that is where the column and AST
  equalities live, after a review found thirteen of them in the interfaces, and
  where `Bitmap`'s went once it turned out that only a test ever compared two
  validity buffers. If nothing needs it, the impl goes: `PhysicalType` carries no
  trait at all, because a caller matches on the tag. **A clean run means nothing
  is provably unused, not that everything left is needed.**

- **Comment references** — a comment that names something is making a claim,
  and three shapes of those a machine can check: `@pkg.Name` must be a name that
  package declares, `Type::method` must be a pair that exists, and a file path
  (`path/file.mbt` / `.md` / `.sh`) <!-- doc-guard: unresolved -->
  must be a file — resolved as a sibling, then from the root, then from `docs/`,
  `.github/`, and `.github/scripts/` (so a bare doc or guard filename resolves
  from anywhere, while a source file has to say which package); a fourth pass
  also rejects `.mbt` paths and `"this file"` pointers inside comments of
  tracked `.mbt` files. Evidence comes from code
  only: two comments naming the same dead symbol are the drift, not proof of
  each other. A qualifier this module does not define (`@debug`, `@string`) is
  external and skipped, as is a `Type::method` whose type the module does not
  declare — the standard library is not read here, so a miss there would say
  nothing. Two markers skip a line, and choosing between them is choosing what
  you are claiming: `doc-guard: historical` says the name *was* real, and
  `doc-guard: unresolved` says it was never meant to resolve — a convention
  (`deprecated.mbt`), a deliberate absence ("no dedicated `foo_test.mbt`"), a <!-- doc-guard: unresolved -->
  basename several packages share. In Markdown the marker goes in an HTML
  comment so a reader of the rendered page never sees it. **What no guard can
  check is the sentence around the name**: every comment corrected in this
  repository so far named only living symbols and still described something
  that had changed.

One more pass, `review_absolute_wording.sh`, annotates absolute claims ("all",
"every", "never", "always", "total", "only", "full surface") in prose a PR adds.
It never fails the build — it
asks a human to confirm the claim still holds, because that is the wording this
repository's documentation drifts on.

## Array ownership guard

A public function that takes an `Array[...]` must not retain the caller's array:
the caller still holds it, so a frame or an expression built from one would
change under later mutation. Copy at the boundary, and keep the `.copy()`
*visible there* — one hidden a call away is invisible to the check and to the
reader. Two things enforce it, and neither subsumes the other:

```sh
python -B .github/scripts/check_array_copy_boundaries_test.py   # the guard's own cases
python -B .github/scripts/check_array_copy_boundaries.py        # the guard
```

The guard is a deliberately small lexical pass over one `///|` block at a time —
every `pub fn` signature in the block, not just the first — and it reads public
`Array` parameters (positional, `subset?`, `keys~`, `_`-prefixed spellings
included) and rejects retaining one in a field or a constructor payload without
a copy, treating
`Some` / `Ok` / `Err` as transparent (nested transparently too), and reading
the same retention through a same-block alias (`let v2 = values`, or the same
right-hand side wrapped as `Some(values)` / `(values)`), a plain
`=` assignment (`self.field = values`, `stash = values`), a conditional
assignment whose branch expression names the parameter (`self.f = if c {
values } else { other }`), or a method call whose argument is the parameter
(`stash.push(values)`, `self.init(values)`) — all like the record
literal it abbreviates. A record field whose value is a `match` / `if`
naming the parameter (`row: match row { Some(a) => Some(a.copy()) … }`) is
read too: the match must show a visible `.copy()`, since the field
otherwise keeps the caller's array. Being lexical, it is conservative: it can
reject a shape that is actually safe — a read-only method handed the array is
flagged too, because which callee keeps its argument is behaviour, not text —
which is a prompt to make the copy visible
rather than to weaken the rule. What it cannot see is behaviour, so the runtime
side is the root `array_ownership_test.mbt` (and `expr/expr_test.mbt` for
`Expr::is_in`, pinned beside its own package) — mutate the array you passed in,
then assert the built value did not move. The same rule covers the reading side:
**no public field may hold an `Array` / `Map`**, since reading one hands over the
container itself (the facade-surface guard enforces that half).

## Dtype wildcard guard

```sh
python -B .github/scripts/check_dtype_wildcards.py
```

Adding a variant to a dtype-carrying enum (`Scalar` / `DataType` / `ColumnData`
/ their kin) fails every exhaustive match at compile time — that half needs no
guard. The **wildcard arms** are the half nothing forces anyone to re-read: a
new variant falls in silently, and the wildcard's verdict for the old variants
becomes an unreviewed default for the new one. The guard is a lexical scan over
the match blocks in production sources (tests excluded — a wildcard there
fails loud at assert time), attributing every catch-all arm — `_` / `..`, a
bare lowercase binding (`other =>`, semantically the same catch-all), the
`|`-continuation of either, including mid-alternation (`Int | _ =>`, the
catch-all one alternative among several), a tuple whose every slot is a catch-all (`(_, _)`,
the shape a two-enum scrutinee reaches for; a tuple naming a concrete variant
in any slot pins that slot and is not one), including the `;`-separated arms
of a single-line match — inside a block that names a dtype enum to its
enclosing function. Every hit must be registered in
`.github/scripts/dtype_wildcards.allowlist` as `path function-name reason`,
**one line per arm** — a function with several catch-alls carries several
lines, so the arm set cannot silently grow inside an already-registered
function. An unregistered wildcard fails, and so does a stale or surplus
entry, so the list cannot rot. The guard's own cases run first in CI
(`check_dtype_wildcards_test.py`), so a scanner that has stopped catching a
shape fails there instead of passing vacuously. The allowlist is the fixed
inventory of the silent swallow-points — when the variant set grows, it is the
review list, and each line's reason is the claim to re-check, not just the
line. The
registered reasons fall into recognisable families: a fast path declining to a
general path that handles any variant, an inner gate that raises (loud), a
result-shape contract (`Float|Null`) whose wildcard is the raise arm, and a
few documented invariants. A wildcard that is none of these is a prompt to
make the match exhaustive, not to write a new reason. Being lexical, it also
flags closure-parameter lines inside a match block's span (`fold(_, _ =>
false)` and the `k => …` readers that lead an arm body's line); those are
registered with that stated reason, the same
conservative-by-design trade the array-boundary guard makes.

## Vega corpus guard

```sh
python -B .github/scripts/check_vega_corpus.py --self-test   # the walker's own cases
python -B .github/scripts/check_vega_corpus.py               # the corpus
```

The chart export is a hand-written typed mirror of Vega-Lite v6, and a hand
mirror drifts the way no compiler catches: a key spelled wrong, an enum
string the schema never listed, a property moved to a channel whose field
definition does not carry it (the corpus caught exactly that in its first
run — `type` on a secondary channel, `format` on a position channel). The
facts of the format have one home — the vendored
`.github/fixtures/vega_lite_v6_5_0.schema.json`, pinned to the exact
Vega-Lite 6.5.0 release — and the guard is a draft-07-subset walker
(`$ref` / `type` / `enum` / `const` / `pattern` / `items` / `properties` /
`required` / `additionalProperties` / `anyOf`-any-branch / `allOf` /
`minimum` / `maximum`;
deliberately not a full validator) that walks every committed spec in
`chart/corpus/` against it. The corpus itself is golden: `moon test`
re-emits each spec and compares byte for byte, so it cannot fall behind
the emitter; refresh after an intended emission change with
`MOONFRAME_VEGA_CORPUS_REFRESH=1 moon test -p ihb2032/MoonFrame/chart`
and review the diffs like a snapshot diff. A new mirror feature grows a
corpus spec in the same change — the guard's spec count is the number to
watch.

## Completion Requirements

- Keep test coverage at 100%. Before finishing a change, run
  `moon coverage analyze` and require it to report that all source files are
  fully covered.

- When implementing work from a design or plan document, update the
  corresponding document after the implementation is complete. Also update
  user-facing documentation whenever behavior or public APIs change.

- Each commit must contain only files changed for the current task. Stage files
  explicitly; never include unrelated or pre-existing working-tree changes.
