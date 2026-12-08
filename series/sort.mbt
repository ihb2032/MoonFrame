// The single-column sort kernel: resolve a column into a typed key with a
// pre-computed missing mask, and compare two of its cells under a direction
// and a missing-placement rule. `Series::sort` and `frame`'s multi-key
// `DataFrame::sort` both build on this, so one column's ordering means the
// same thing either way; both then hand the comparator to the stable index
// sort, which knows nothing about columns.

///|
/// Resolve a column into a typed `SortKey`, matching on the concrete backing
/// array via `storage.data()` — `ColumnData`'s variant set is exhaustive,
/// so there's no fallback branch to `unwrap`.
/// Missingness (`Null` — a `Float` `NaN` is a value, ordered by the total
/// order, not missing) is pre-computed into a
/// dense `Array[Bool]` here, once per key, so the comparator reads it by
/// plain index instead of repeating a bitmap lookup on every comparison.
/// Takes the `Series` and reaches its storage here, so `frame`'s multi-key
/// sort hands over a column rather than a storage representation.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn Series::build_sort_key(
  self : Series,
  descending : Bool,
  nulls_last : Bool,
) -> SortKey {
  // `validity_bools` is total over both backends: a `Numeric` column carries
  // only `Int` / `Float` and is all-valid (mask all-`true`), while `Bool` /
  // `String` are always `Builtin`.
  let valid = self.validity_bools()
  let storage = self.storage
  match storage.data() {
    @column.ColumnData::I64(a) =>
      SortKey::Int(
        a,
        Array::makei(a.length(), i => !valid[i]),
        descending,
        nulls_last,
      )
    @column.ColumnData::F64(a) =>
      SortKey::Float(
        a,
        Array::makei(a.length(), i => !valid[i]),
        descending,
        nulls_last,
      )
    @column.ColumnData::Bool(a) =>
      SortKey::Bool(
        a,
        Array::makei(a.length(), i => !valid[i]),
        descending,
        nulls_last,
      )
    @column.ColumnData::Utf8(a) =>
      // Decoded once here: comparisons during the sort read the materialised
      // strings rather than decoding per comparison.
      SortKey::String(
        a.to_strings(),
        Array::makei(a.len(), i => !valid[i]),
        descending,
        nulls_last,
      )
    @column.ColumnData::Dec(a) =>
      SortKey::Dec(
        a,
        Array::makei(a.length(), i => !valid[i]),
        descending,
        nulls_last,
      )
    // A nested column has no one typed buffer to compare out of: its key
    // is the column's whole cells, ordered by the one total order the
    // extremum reducers read too (`cmp_scalar_total`).
    @column.ColumnData::List(_) | @column.ColumnData::Struct(_) =>
      SortKey::Nested(
        self.to_scalars(),
        Array::makei(self.len(), i => !valid[i]),
        descending,
        nulls_last,
      )
  }
}

// ── Internal: the resolved key and its comparator ─────────────────────

///|
/// Module-internal resolved form of a sort key — an engine seam, not a public
/// type: the variants stay unnameable outside this package, while `frame`'s
/// multi-key sort holds one to compare with. The raw data buffer, a
/// dense per-row `missing` mask (`Null` only — a `Float` `NaN` is a value
/// that stays in the buffer), and the
/// per-key direction / null placement (`descending`, `nulls_last`).
/// Pre-resolving missingness lets
/// the comparator stay branch-free per element type (no `Scalar` boxing,
/// no per-comparison bitmap lookup).
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub enum SortKey {
  Int(ArrayView[Int64], Array[Bool], Bool, Bool)
  Float(ArrayView[Double], Array[Bool], Bool, Bool)
  Bool(ArrayView[Bool], Array[Bool], Bool, Bool)
  String(ArrayView[String], Array[Bool], Bool, Bool)
  Dec(ArrayView[@types.Dec128], Array[Bool], Bool, Bool)
  Nested(Array[@types.Scalar], Array[Bool], Bool, Bool)
}

///|
/// Single-key comparison. The validity bitmap decides "missing"; missingness
/// combines with `nulls_last` to place missing cells, and only non-missing
/// pairs reach the value comparison + `descending` flip. A `Float` `NaN` is
/// not missing: it reaches the value comparison, where the IEEE total order
/// places it past every other value.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn SortKey::compare_one_key(self : SortKey, i : Int32, j : Int32) -> Int32 {
  match self {
    Int(data, missing, descending, nulls_last) => {
      // `missing` was materialised over `[0, n)`; `i`, `j` come from the
      // `[0, n)` permutation, so the index is in-bounds (like `data[i]`).
      let mi = missing[i]
      let mj = missing[j]
      compare_with_missing(mi, mj, nulls_last, descending, fn() {
        let a = data[i]
        let b = data[j]
        if a < b {
          -1
        } else if a > b {
          1
        } else {
          0
        }
      })
    }
    Float(data, missing, descending, nulls_last) => {
      let mi = missing[i]
      let mj = missing[j]
      compare_with_missing(mi, mj, nulls_last, descending, fn() {
        // The total order places `NaN` past every other value, so it trails
        // an ascending sort and leads a descending one — a value, ordered,
        // never re-routed through the missing-placement rule. The
        // `descending` flip is `compare_with_missing`'s, as for every arm.
        @numeric.cmp_double_total(data[i], data[j])
      })
    }
    Dec(data, missing, descending, nulls_last) => {
      let mi = missing[i]
      let mj = missing[j]
      compare_with_missing(mi, mj, nulls_last, descending, fn() {
        // The decimal total order — the Float arm's own shape: NaN past
        // everything (one bucket), −0 and +0 equal, magnitudes ascending.
        data[i].cmp_total(data[j])
      })
    }
    Bool(data, missing, descending, nulls_last) => {
      let mi = missing[i]
      let mj = missing[j]
      compare_with_missing(mi, mj, nulls_last, descending, fn() {
        let a = data[i]
        let b = data[j]
        // `false < true`, the Bool order the comparison kernel uses.
        if !a && b {
          -1
        } else if a && !b {
          1
        } else {
          0
        }
      })
    }
    String(data, missing, descending, nulls_last) => {
      let mi = missing[i]
      let mj = missing[j]
      compare_with_missing(mi, mj, nulls_last, descending, fn() {
        @text.compare_string_lex(data[i], data[j])
      })
    }
    Nested(data, missing, descending, nulls_last) => {
      let mi = missing[i]
      let mj = missing[j]
      compare_with_missing(mi, mj, nulls_last, descending, fn() {
        cmp_scalar_total(data[i], data[j])
      })
    }
  }
}

///|
/// Combine null missingness (`!valid[i]`), null placement, and
/// sort direction into a single -1 / 0 / 1 comparison result. `cmp_valid`
/// is only invoked when both sides are non-null (a `Float` or `Decimal` `NaN`
/// is a valid value ordered inside `cmp_valid`, not missing).
fn compare_with_missing(
  mi : Bool,
  mj : Bool,
  nulls_last : Bool,
  descending : Bool,
  cmp_valid : () -> Int32,
) -> Int32 {
  match (mi, mj) {
    (true, true) => 0
    // A missing-vs-present pair: the sign is the left-hand side's
    // perspective — missing sorts before non-missing when `nulls_last` is
    // false, after it when true.
    (true, false) => if nulls_last { 1 } else { -1 }
    (false, true) => if nulls_last { -1 } else { 1 }
    (false, false) => {
      let raw = cmp_valid()
      if descending {
        -raw
      } else {
        raw
      }
    }
  }
}

///|
/// Sort the series' own values, returning a new series with the same name.
/// `descending` defaults to ascending and `nulls_last` to `false` — which
/// places missing cells first in an ascending sort — and both mean exactly
/// what they mean for the corresponding `DataFrame::sort` key flags: the
/// same kernel resolves the column, so a `Float` `NaN` orders by the IEEE
/// total order — larger than every other value, trailing an ascending sort
/// and leading a descending one, never re-routed through the null
/// placement — and ties keep their input order — the sort is stable.
///
/// Near-total: every dtype has an order, and the permutation indexes the
/// series itself, so no *ordering* can fail — the one raise is the string
/// layout's payload bound (`gather_series`'s), reachable only re-ordering a
/// multi-gigabyte string column that already sits at the bound.
pub fn Series::sort(
  self : Series,
  descending~ : Bool = false,
  nulls_last~ : Bool = false,
) -> Series raise @types.DataError {
  let key = self.build_sort_key(descending, nulls_last)
  let perm = @order.stable_mergesort_indices(self.len(), (i, j) => {
    key.compare_one_key(i, j)
  })
  self.gather_series(perm)
}
