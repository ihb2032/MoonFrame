// The join verb: matching two frames' rows on composite keys across every
// `how`. Two phases, so each reads on its own — `plan_join_rows` builds the
// output rows as parallel optional-index vectors (a `Cross` join is the
// keyless Cartesian product; a key join hashes one side's key tuples and
// probes with the other), and `assemble_join_output` gathers both frames'
// columns into the planned rows, coalescing key columns where the options
// and `how` allow. Key spelling — `on` vs `left_on` / `right_on`, the
// bare-column checks, suffix pairs — is resolved by `resolve_join_keys` and
// its helpers under the record contract `JoinOptions` owns.

///|
/// Probe `row` of the key columns `keys` against a built row table and its
/// group chains. A row with any null key cell matches nothing; a non-null
/// row looks up its group with the row table's canonical equality and, when
/// found, `buf` is filled with that group's ascending build rows. Returns
/// whether a match exists.
fn probe_group(
  table : @rowhash.RowTable,
  index : @rowhash.GroupIndex,
  keys : ArrayView[@series.Series],
  row : Int32,
  buf : Array[Int32],
) -> Bool {
  if @rowhash.row_has_null(keys, row) {
    return false
  }
  let gid = table.probe(keys, row)
  if gid < 0 {
    return false
  }
  fill_group_rows(index, gid, buf)
  true
}

///|
/// A probe side's batch dynamic-filter result: `allowed[i]` marks the rows
/// that pass the null rule, the table's `[min, max]` range and its
/// cache-line blocked Bloom filter; `hashes[i]` is the row's combined hash
/// so the table probe reuses it without hashing again.
priv struct ProbeFilter {
  allowed : FixedArray[Bool]
  hashes : FixedArray[UInt64]
}

///|
/// Prepare the batch dynamic filter for a join probe side: `None` when the
/// table carries no filter (direct perfect-hash or dictionary grouping),
/// so the ordinary per-row `probe_group` path runs; otherwise the columnar
/// `row_hashes` pass plus `filter_probe_rows` rejects misses before any
/// table probe.
fn prepare_probe_filter(
  table : @rowhash.RowTable,
  keys : ArrayView[@series.Series],
  nrows : Int32,
) -> ProbeFilter? {
  if !table.has_dynamic_filter() {
    return None
  }
  let hashes = @rowhash.row_hashes(keys, nrows)
  let allowed = table.filter_probe_rows(keys, nrows, hashes)
  Some({ allowed, hashes, })
}

///|
/// Probe one row through a prepared batch filter: an allowed row reuses
/// the precomputed hash and skips the per-row null check (the filter
/// already rejected null keys); a rejected row answers `false` without
/// touching the table.
fn probe_group_filtered(
  table : @rowhash.RowTable,
  index : @rowhash.GroupIndex,
  keys : ArrayView[@series.Series],
  row : Int32,
  buf : Array[Int32],
  filter : ProbeFilter?,
) -> Bool {
  match filter {
    None => probe_group(table, index, keys, row, buf)
    Some(f) =>
      if !f.allowed.unsafe_get(row) {
        false
      } else {
        let gid = table.probe_prefiltered(keys, row, f.hashes.unsafe_get(row))
        if gid < 0 {
          false
        } else {
          fill_group_rows(index, gid, buf)
          true
        }
      }
  }
}

///|
/// Equi-join `self` (the left frame) with `other` (the right frame) on the
/// key **expressions** the options carry — `JoinOptions::on(keys)`, or the
/// paired `JoinOptions::left_on(keys, right_on=keys)` — producing a new
/// `DataFrame`.
///
/// Each key is an arbitrary expression, evaluated over the whole frame
/// under the evaluator's shared rules, exactly like a `sort` / `group_by`
/// key: an `on` key is applied to both frames (a bare `col("id")` joins on
/// an existing column, a derived key such as `col("ts") / lit_int(86400)`
/// joins on the computed value), while a sided pair evaluates
/// position-paired keys on the left and right frame respectively (for
/// differently-named or differently-derived keys). A key that reduces to a
/// single cell (a literal, or an aggregation) broadcasts over the frame.
/// Reading back what an options value carries is `on_keys()` /
/// `left_keys()` / `right_keys()`, each returning a copy.
///
/// Two rows match when every key holds an equal value, under the same
/// per-column normalization `group_by` keys on (the row table hashes and
/// compares each key column directly). The one deliberate difference
/// from `group_by`: a **null** key
/// cell matches **nothing** (`null != null`) —
/// such an unmatched row is dropped by `Inner` and kept (with the other
/// side's columns null) by `Left` / `Right` / `Outer`. A `Float` `NaN` key
/// is *not* null, so — as in `group_by`, where `NaN` compares equal — all
/// `NaN` keys match each other.
///
/// `how` selects which unmatched rows survive:
///   * `Inner` — only matched pairs.
///   * `Left` — matched pairs plus every unmatched **left** row (right
///     columns null).
///   * `Right` — matched pairs plus every unmatched **right** row (left
///     columns null); the mirror of `Left`.
///   * `Outer` — matched pairs plus every unmatched row from **both** sides.
///   * `Cross` — the keyless Cartesian product (see below).
///   * `Semi` — left rows that have at least one match in the right frame
///     (emitted once, left columns only).
///   * `Anti` — left rows that have no match in the right frame (left columns
///     only).
///
/// Output shape:
///   * **columns** = for `Inner` / `Left` / `Outer` / `Cross`, the left columns
///     (original order and names) followed by the right frame's columns
///     (original order), suffixing any clashing right column with
///     `options.suffix` (e.g. `id_right`); for `Right`, the **right** columns
///     lead and any clashing **left** column is suffixed; for `Semi` / `Anti`,
///     only the left frame's columns appear. Coalescing applies
///     only to an `on` join whose every key is a bare `col(...)` (the only
///     shape where a key names the same column on both sides); `left_on` /
///     `right_on` and any derived key never coalesce. Whether an eligible
///     secondary key column is kept is then governed by `options.coalesce`
///     (`None` = auto by `how`: an inner / left / right join
///     coalesces, an outer join does not). When coalesced, the key appears
///     once at the leading side's key position (left for `Inner` / `Left` /
///     `Outer`, right for `Right`), taking each row's value from
///     whichever side is present (the left on `Inner` / `Left`, the right
///     on `Right`, the present side per row on `Outer` — the two are equal
///     on a matched pair); the trailing side's key column is dropped. When not
///     coalesced, the trailing key column is kept too — it clashes with the
///     leading key name, so it gains `options.suffix` and is
///     null wherever its row had no match. Any other trailing column whose
///     name occurs in the leading frame is likewise suffixed; the leading column
///     keeps its name. (A derived key contributes no column of its own — it
///     only decides which rows pair — so the output is just the two frames'
///     columns, the trailing side suffixed on a clash.)
///   * **rows** = left rows in their original order (each with its right
///     matches in ascending right-row order, then — for `Left` / `Outer` —
///     unmatched left rows in place with null right columns), followed for
///     `Outer` by the unmatched right rows in right-row order. A `Right`
///     join instead emits every right row in right-row order (each with its
///     left matches in ascending left-row order, else the right row alone
///     with null left columns). The order is fully determined by the input
///     order, so results are snapshot-stable.
///
/// `how = Cross` is the **Cartesian product** (every left row paired with
/// every right row); it takes no keys, ignores `coalesce`, and keeps all
/// columns of both frames (suffixing a right column that clashes with a
/// left name). It is the explicit form of what `group_by([])`'s
/// grand-total group is for aggregation.
///
/// The output height is the row plan's own length, never inferred from the
/// assembled columns, so a join between two column-less frames keeps its
/// rows: `2×0` cross `3×0` is the `6×0` frame, not `0×0`.
///
/// The five merging joins route through `DataFrame::from_parts`, so they
/// satisfy `check_invariants()`; the `Semi` / `Anti` filters keep the left
/// schema and rebuild through the same-schema row gather, which satisfies
/// the invariants by construction (the names were already unique, the
/// gather preserves dtypes, and the height is the row plan's own length).
///
/// Raises:
/// - `ColumnNotFound(name)` — a key expression references an absent column.
///   Reported on the first offending key, in key order, evaluating the left
///   frame's key before the right's.
/// - `TypeMismatch(detail)` — a key's left and right dtypes differ, or a
///   derived key's own dtypes don't unify. The per-key dtype equality is
///   the key encoding's requirement, not a comparison claim (the comparison
///   kernel equates any two numerics): a join key hashes through the row table,
///   whose per-dtype cell hash never equates an Int and a Float, so a mixed-dtype key
///   pair would silently match nothing even at equal values — the check
///   makes that loud and names the cast. Reported on the first such key, in
///   key order.
/// - `InvalidOperation(detail)` — no keys for a non-`Cross` join (use
///   `how = Cross` for a Cartesian product), any keys on a `Cross` join
///   (which takes none), or a sided pair of unequal length. (Mixing shared
///   and sided keys is a fourth case the engine still checks, though the
///   three constructors make it unspellable from outside `frame`.)
/// - `DuplicateColumn(name)` — either a repeated shared key that names a
///   column twice (only an `on` join of bare `col` keys is deduplicated, so
///   only that form can reach this, like `group_by([col("id"), col("id")])`),
///   or two output columns still
///   colliding after suffixing (e.g. the left frame already has both
///   `value` and `value_right`, and the right contributes a non-key
///   `value`; surfaced by `DataFrame::from_parts`).
/// - `LengthMismatch` — a `lit_series(s)` key whose embedded series is
///   neither length 1 nor the frame's height (the evaluator's broadcast
///   rule, surfacing through key evaluation).
pub fn DataFrame::join(
  self : DataFrame,
  other : DataFrame,
  options : JoinOptions,
) -> DataFrame raise @types.DataError {
  let (left_rows, right_rows) = self.plan_join_rows(other, options)
  // The existence filters (`Semi` / `Anti`) plan their surviving rows in
  // the same left-row vector and assemble the left frame alone — no right
  // columns to gather, no coalescing, no suffix. Every planned row is
  // `Some` (the plan pushed only matches / survivors), so the optional
  // gather never sees a `-1` — it is used purely as the left-column
  // gather `assemble_join_output` itself runs.
  match options.how {
    Semi | Anti => {
      let new_cols = self.columns.map(c => {
        c.gather_series_opt(left_rows, c.name())
      })
      self.with_same_schema(new_cols, left_rows.length())
    }
    Inner | Left | Right | Outer | Cross =>
      self.assemble_join_output(other, options, left_rows, right_rows)
  }
}

///|
/// Phase 1 of `join`: build the output row plan as parallel optional-index
/// vectors — for output row `r`, `left_rows[r]` is its left row (`-1` = a
/// right row kept with no left match) and `right_rows[r]` its right row
/// (`-1` = a left row kept with no right match). At least one side is
/// always `Some`. A `Cross` join is the keyless Cartesian product; the key
/// joins hash one frame by key and probe it with the other. Row planning
/// and the column assembly are kept as separate phases, so each
/// reads on its own.
fn DataFrame::plan_join_rows(
  self : DataFrame,
  other : DataFrame,
  options : JoinOptions,
) -> (FixedArray[Int32], FixedArray[Int32]) raise @types.DataError {
  let left_rows : Array[Int32] = []
  let right_rows : Array[Int32] = []
  match options.how {
    Semi | Anti => {
      // The existence filters: probe each left row's key against the right
      // frame's row table and plan the row into `left_rows` alone — kept
      // under `Semi`, absent under `Anti` (a null left key matches nothing,
      // so it lands in `Anti`). `right_rows` stays empty: the assembly above
      // gathers the left frame by itself.
      let want_match = options.how is Semi
      let (left_keys, right_keys) = self.resolve_join_keys(other, options)
      let table = @rowhash.RowTable::build(right_keys, other.nrows())
      let index = table.group_index()
      let filter = prepare_probe_filter(table, left_keys, self.nrows())
      let buf : Array[Int32] = []
      for i in 0..<self.nrows() {
        let matched = probe_group_filtered(
          table, index, left_keys, i, buf, filter,
        )
        if matched == want_match {
          left_rows.push(i)
        }
      }
    }
    Cross => {
      // A cross join takes no keys.
      if !options.on.is_empty() ||
        !options.left_on.is_empty() ||
        !options.right_on.is_empty() {
        raise @types.DataError::InvalidOperation(
          "cross join takes no key columns",
        )
      }
      // Every left row paired with every right row, both in input order.
      for i in 0..<self.nrows() {
        for j in 0..<other.nrows() {
          left_rows.push(i)
          right_rows.push(j)
        }
      }
    }
    Right => {
      // Mirror of `Left`: build the LEFT frame's row table by key, then
      // probe it with each right row in order. The row set is every right
      // row — its left matches (in ascending left-row order), else the right
      // row alone with null left columns. The output leads with the right
      // columns and the left non-key columns follow, a clashing left one
      // suffixed — the column layout the left join's own mirror gives (see
      // `assemble_join_output`).
      let (left_keys, right_keys) = self.resolve_join_keys(other, options)
      let table = @rowhash.RowTable::build(left_keys, self.nrows())
      let index = table.group_index()
      let filter = prepare_probe_filter(table, right_keys, other.nrows())
      let buf : Array[Int32] = []
      for j in 0..<other.nrows() {
        if probe_group_filtered(table, index, right_keys, j, buf, filter) {
          for i in buf {
            left_rows.push(i)
            right_rows.push(j)
          }
        } else {
          left_rows.push(-1)
          right_rows.push(j)
        }
      }
    }
    Inner | Left | Outer => {
      let (left_keys, right_keys) = self.resolve_join_keys(other, options)
      let ln = self.nrows()
      let rn = other.nrows()
      // An inner join builds the smaller side's row table. Building the
      // left side probes right rows in right order, so the matched pairs
      // are counting-sorted back into left-major order (left rows
      // ascending, each group's right matches ascending) — the exact
      // output order the right-built path produces.
      if options.how is Inner && ln < rn {
        let table = @rowhash.RowTable::build(left_keys, ln)
        let index = table.group_index()
        let filter = prepare_probe_filter(table, right_keys, rn)
        let buf : Array[Int32] = []
        let pair_left : Array[Int32] = []
        let pair_right : Array[Int32] = []
        let counts = FixedArray::make(ln, 0)
        for j in 0..<rn {
          if probe_group_filtered(table, index, right_keys, j, buf, filter) {
            for i in buf {
              pair_left.push(i)
              pair_right.push(j)
              counts.unsafe_set(i, counts.unsafe_get(i) + 1)
            }
          }
        }
        let total = pair_left.length()
        let cursor = FixedArray::make(ln, 0)
        let mut running = 0
        for i in 0..<ln {
          cursor.unsafe_set(i, running)
          running = running + counts.unsafe_get(i)
        }
        let out_left : Array[Int32] = Array::make(total, 0)
        let out_right : Array[Int32] = Array::make(total, 0)
        for k in 0..<total {
          let i = pair_left[k]
          let pos = cursor.unsafe_get(i)
          out_left.unsafe_set(pos, i)
          out_right.unsafe_set(pos, pair_right[k])
          cursor.unsafe_set(i, pos + 1)
        }
        return (
          FixedArray::from_array(out_left.exact_view()),
          FixedArray::from_array(out_right.exact_view()),
        )
      }
      // Build the right frame's row table: probe each left row in order.
      // `Left` / `Outer` keep an unmatched left row (null right); `Inner`
      // drops it. `Outer` additionally appends the unmatched right rows.
      let table = @rowhash.RowTable::build(right_keys, rn)
      let index = table.group_index()
      let filter = prepare_probe_filter(table, left_keys, ln)
      let keep_unmatched_left = options.how is Left || options.how is Outer
      let emit_unmatched_right = options.how is Outer
      let right_matched = if emit_unmatched_right {
        Array::make(rn, false)
      } else {
        []
      }
      let buf : Array[Int32] = []
      for i in 0..<ln {
        if probe_group_filtered(table, index, left_keys, i, buf, filter) {
          for j in buf {
            left_rows.push(i)
            right_rows.push(j)
            if emit_unmatched_right {
              right_matched[j] = true
            }
          }
        } else if keep_unmatched_left {
          left_rows.push(i)
          right_rows.push(-1)
        }
      }
      // Full outer: append every right row that never paired, in right-row
      // order, with null left columns.
      if emit_unmatched_right {
        for j in 0..<rn {
          if !right_matched[j] {
            left_rows.push(-1)
            right_rows.push(j)
          }
        }
      }
    }
  }
  (
    FixedArray::from_array(left_rows.exact_view()),
    FixedArray::from_array(right_rows.exact_view()),
  )
}

///|
/// Phase 2 of `join`: materialise the output columns from the row plan —
/// key coalescing, per-column gathers (`-1 -> null`), right-column
/// suffixing on a name clash with the left frame, and per-column backend
/// re-convergence (`preserve_backend`). The row planning is a separate
/// phase, so each phase reads on its own.
///
/// The height is the plan's — `left_rows.length()`, which every gather above
/// produces a column of — rather than the assembled columns'. The two agree
/// wherever a column exists, and where none does (both frames column-less)
/// only the plan carries the height.
fn DataFrame::assemble_join_output(
  self : DataFrame,
  other : DataFrame,
  options : JoinOptions,
  left_rows : FixedArray[Int32],
  right_rows : FixedArray[Int32],
) -> DataFrame raise @types.DataError {
  // Resolve key coalescing. Only an `on` join whose every key is a bare
  // `col(...)` can coalesce — that is the one shape where a key names the
  // same column on both sides (`coalesce_key_names` returns those names);
  // `left_on` / `right_on` and derived keys turn coalescing off. When
  // eligible, an explicit `coalesce` argument wins, else it is auto by `how`
  // (inner / left / right coalesce → key once; outer / cross do not).
  // `on_set` is the set of names to
  // coalesce — empty whenever coalescing is off, so the assembly below
  // keeps every column.
  let coalesce_names = options.coalesce_key_names()
  let coalesce = if coalesce_names is Some(_) {
    options.coalesce.unwrap_or(
      match options.how {
        Inner | Left | Right => true
        Outer | Cross | Semi | Anti => false
      },
    )
  } else {
    false
  }
  let on_set : @flat_map.FlatHashSet[String] = @flat_map.FlatHashSet::FlatHashSet([],
  )
  if coalesce_names is Some(names) {
    for k in names {
      ignore(on_set.insert(k))
    }
  }
  let out_cols : Array[Series] = []
  // A right join leads with the right frame's columns: the right schema
  // (key included, values from the right) comes first in right order and
  // the left frame's non-key columns follow in left order, a clashing left
  // column taking the suffix — the left join's own layout with the two
  // sides exchanged, which is what the shared emission below spells with
  // the lead and follow roles handed the right frame first.
  if options.how is Right {
    emit_join_columns(
      other,
      self,
      right_rows,
      left_rows,
      coalesce,
      on_set,
      options.suffix,
      out_cols,
    )
    return DataFrame::from_parts(out_cols, left_rows.length())
  }
  emit_join_columns(
    self,
    other,
    left_rows,
    right_rows,
    coalesce,
    on_set,
    options.suffix,
    out_cols,
  )
  // The row plan fixes the height: every gathered column is `left_rows` long
  // (`right_rows` is parallel to it), and when neither frame has a column to
  // infer from, the plan is the only thing that still knows how many rows the
  // join produced — `2×0` cross `3×0` is `6×0`.
  DataFrame::from_parts(out_cols, left_rows.length())
}

///|
/// Emit a join's output columns: the lead frame's columns first — a
/// coalesced key sits at the lead frame's key position, merging the follow
/// frame's key into it — then the follow frame's non-key columns, a name
/// clashing with a lead column taking the suffix. Both join layouts (the
/// general left-lead one and the right join's mirrored right-lead one) are
/// this one emission with the sides exchanged.
///
/// A join is a row rebuild, so each output column canonicalises onto the
/// backend its own gathered cells imply (the documented row-rebuild
/// classification): all-valid numeric cells land on `Numeric`, and a column
/// that picks up a null from an unmatched row's `-1` is nullable and
/// stays `Builtin`. `gather_series_opt` already does that — the
/// `preserve_backend` wrapper is the belt to its braces, a no-op on a
/// canonicalised result either way, kept so a future gather that stops
/// canonicalising cannot silently demote a `Numeric` source here. The
/// coalesced key follows the **lead** key column's backend (its values
/// share the pre-checked-equal key dtype), and the follow frame bears the
/// key too (validated before assembly), so the follow-side `get_column`'s
/// `ColumnNotFound` is forwarded but never taken.
fn emit_join_columns(
  lead : DataFrame,
  follow : DataFrame,
  lead_rows : FixedArray[Int32],
  follow_rows : FixedArray[Int32],
  coalesce : Bool,
  on_set : @flat_map.FlatHashSet[String],
  suffix : String,
  out_cols : Array[Series],
) -> Unit raise @types.DataError {
  let lead_names : @flat_map.FlatHashSet[String] = @flat_map.FlatHashSet::FlatHashSet([],
  )
  for n in lead.columns() {
    ignore(lead_names.insert(n))
  }
  for col in lead.column_series() {
    if coalesce && on_set.contains(col.name()) {
      let lead_key = col.gather_series_opt(lead_rows, col.name())
      let follow_key = follow
        .get_column(col.name())
        .gather_series_opt(follow_rows, col.name())
      let merged = lead_key.coalesce_columns(follow_key, col.name())
      out_cols.push(col.preserve_backend(merged))
    } else {
      out_cols.push(
        col.preserve_backend(col.gather_series_opt(lead_rows, col.name())),
      )
    }
  }
  // The follow frame's columns are gathered with `-1 -> null` and renamed
  // on a name collision with the lead frame. A follow key column is dropped
  // only when coalescing (its values are already in the kept key);
  // otherwise every follow column is emitted, suffixed on a clash — a kept
  // key column always clashes, so it becomes `<key><suffix>`.
  for col in follow.column_series() {
    if !(coalesce && on_set.contains(col.name())) {
      let out_name = if lead_names.contains(col.name()) {
        col.name() + suffix
      } else {
        col.name()
      }
      out_cols.push(
        col.preserve_backend(col.gather_series_opt(follow_rows, out_name)),
      )
    }
  }
}

///|
/// Resolve and materialise the join key columns of both frames. Picks the
/// effective key expressions (`join_key_exprs`: `on` applied to both sides,
/// or the paired `left_on` / `right_on`), evaluates each over its own frame
/// (broadcasting a length-1 key up to frame height, like `sort` /
/// `group_by`), checks the left and right dtypes agree per key — the key
/// table's requirement, not a comparison claim: the row table's per-dtype
/// cell hashing never equates an `Int` cell and a `Float` cell, so a
/// mixed-dtype key would silently match nothing — and returns the per-key
/// left and right key columns. Shared by
/// the `Right`, `Semi` / `Anti`, and `Inner` / `Left` / `Outer` row planners.
///
/// Raises:
/// - `InvalidOperation(detail)` — no keys at all, both `on` and
///   `left_on` / `right_on` given, or `left_on` / `right_on` of unequal
///   length (all via `join_key_exprs`).
/// - `DuplicateColumn(name)` — a bare `col(name)` key is repeated on an `on`
///   join. Reported at the repeat, in key order, mirroring `group_by`'s
///   key-list contract (a repeated bare `on` key would otherwise be silently
///   redundant). A `left_on` / `right_on` join does *not* check this — a
///   repeated left key is a valid multi-condition join (`a == b AND a == c`).
///   Only bare-`col` keys are checked: derived keys contribute no output
///   column, so two distinct derived keys sharing a leftmost name are different
///   keys, not a collision. Checked before that key is evaluated, so a
///   *missing* repeated key still surfaces as `ColumnNotFound` at its first
///   appearance.
/// - `ColumnNotFound(name)` — a key expression references an absent column,
///   first offending key in key order (the left key evaluated before the
///   right).
/// - `TypeMismatch(detail)` — a key whose left and right dtypes differ (or
///   whose own derived dtypes don't unify), first such key in key order.
/// - `LengthMismatch` — a `lit_series(s)` key whose embedded series is
///   neither length 1 nor the frame's height (the evaluator's broadcast
///   rule).
fn DataFrame::resolve_join_keys(
  self : DataFrame,
  right : DataFrame,
  options : JoinOptions,
) -> (Array[Series], Array[Series]) raise @types.DataError {
  let (left_exprs, right_exprs) = options.join_key_exprs()
  if left_exprs.is_empty() {
    raise @types.DataError::InvalidOperation(
      "a non-cross join requires at least one key column; use how = Cross for a Cartesian product",
    )
  }
  let ln = self.nrows()
  let rn = right.nrows()
  let lscope = identity_scope(ln)
  let rscope = identity_scope(rn)
  let left_key_columns : Array[Series] = []
  let right_key_columns : Array[Series] = []
  // The running `seen` set raises `DuplicateColumn` at a bare-`col` key
  // repeated by name — before that key is evaluated a second time — so an `on`
  // join matches `group_by`'s "no duplicate keys" contract instead of silently
  // treating two equal keys as one. This applies to `on` only (`dedup`): with
  // `left_on` / `right_on`, a repeated *left* key is a legitimate
  // multi-condition join (`left_on([a, a]).right_on([b, c])` means `a == b AND
  // a == c`) — the left and right key columns carry their
  // own names, so there is no output-column collision to pre-empt. Only a bare
  // `col(name)` participates even on the `on` path: a *derived* key (any
  // non-`Col` expression) contributes no output column — the output is the two
  // frames' own columns, never the key expressions — so two distinct derived
  // keys that share a leftmost-column name (`col("ts") / day` and
  // `col("ts") % day`) are legitimately different keys and must not collide.
  // Checked before evaluation, so a *missing* repeated key still surfaces as
  // `ColumnNotFound` at its first appearance (its own evaluation fails before
  // the repeat is reached).
  let dedup = options.left_on.is_empty()
  let seen : @flat_map.FlatHashSet[String] = @flat_map.FlatHashSet::FlatHashSet([],
  )
  for i in 0..<left_exprs.length() {
    let name = left_exprs[i].output_name()
    if dedup && left_exprs[i].node() is @ir.ExprNode::Col(_) {
      if seen.contains(name) {
        raise @types.DataError::DuplicateColumn(name)
      }
      ignore(seen.insert(name))
    }
    let lcol = @kernel.broadcast_series(
      eval_expr(left_exprs[i], self, lscope),
      ln,
    )
    let rcol = @kernel.broadcast_series(
      eval_expr(right_exprs[i], right, rscope),
      rn,
    )
    if lcol.dtype() != rcol.dtype() {
      // For `left_on` / `right_on` the two keys can be named differently, so
      // name both sides; an `on` join shares one name and keeps the short form.
      let where_ = if options.left_on.is_empty() {
        "join key \"\{name}\""
      } else {
        "join key \"\{name}\" (left) / \"\{right_exprs[i].output_name()}\" (right)"
      }
      // The remedy names the real reason a mixed pair cannot join: keys
      // match through the row table, whose per-dtype cell hashing never equates
      // an Int and a Float, so a pair the comparison kernel would
      // equate (any two numerics — see `comparable_with`) still matches
      // nothing.
      raise @types.DataError::TypeMismatch(
        @types.TypeMismatchDetail::Message(
          "\{where_} has dtype \{lcol.dtype()} on the left but \{rcol.dtype()} on the right; join keys hash by their own dtype, so cells of two dtypes never match even at equal values — cast both sides to one dtype first",
        ),
      )
    }
    left_key_columns.push(lcol)
    right_key_columns.push(rcol)
  }
  (left_key_columns, right_key_columns)
}

///|
/// Choose the effective `(left_keys, right_keys)` expression lists for a
/// non-cross join: `on` is the shorthand for "the same keys on both sides",
/// while `left_on` / `right_on` pair differently-named or -derived keys.
/// The two forms are mutually exclusive, and a `left_on` / `right_on` pair
/// must name the same number of keys. The empty-key case is left to
/// `resolve_join_keys` (which knows the `how = Cross` hint to suggest).
///
/// Raises `InvalidOperation` when both `on` and `left_on` / `right_on` are
/// given, or when `left_on` and `right_on` differ in length.
fn JoinOptions::join_key_exprs(
  self : JoinOptions,
) -> (Array[@expr.Expr], Array[@expr.Expr]) raise @types.DataError {
  let has_on = !self.on.is_empty()
  let has_sided = !self.left_on.is_empty() || !self.right_on.is_empty()
  if has_on && has_sided {
    raise @types.DataError::InvalidOperation(
      "join takes either `on` or `left_on` / `right_on`, not both",
    )
  }
  if has_on {
    (self.on, self.on)
  } else {
    if self.left_on.length() != self.right_on.length() {
      raise @types.DataError::InvalidOperation(
        "left_on and right_on must name the same number of keys; got \{self.left_on.length()} and \{self.right_on.length()}",
      )
    }
    (self.left_on, self.right_on)
  }
}

///|
/// The bare-column key names eligible for coalescing, or `None` when this
/// join cannot coalesce. Only an `on` join whose every key is a bare
/// `col(...)` reads the same-named column from both frames — the
/// precondition for merging a key into one output column. `left_on` /
/// `right_on` (paired, possibly differently-named keys) and any derived
/// `on` key turn coalescing off, so both key columns are kept.
fn JoinOptions::coalesce_key_names(self : JoinOptions) -> Array[String]? {
  if !self.left_on.is_empty() || !self.right_on.is_empty() {
    return None
  }
  let names = []
  for k in self.on {
    match k.node() {
      @ir.ExprNode::Col(name) => names.push(name)
      _ => return None
    }
  }
  Some(names)
}
