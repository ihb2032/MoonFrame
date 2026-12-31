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
/// dense `@buffer.Bitmap` here, once per key, so the comparator reads it by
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
  // `storage.validity()` is total over both backends: a `Numeric` column
  // carries only `Int` / `Float` and is all-valid, while `Bool` / `String`
  // are `Builtin`.
  let valid = self.storage.validity()
  let storage = self.storage
  match storage {
    @column.ColumnStorage::Dictionary(d) => {
      let rank = dictionary_rank_of_codes(d)
      SortKey::Dictionary(
        d.codes(),
        rank.exact_view(),
        valid,
        descending,
        nulls_last,
      )
    }
    @column.ColumnStorage::Builtin(_)
    | @column.ColumnStorage::Numeric(_)
    | @column.ColumnStorage::Constant(_) =>
      match storage.data() {
        @column.ColumnData::I64(a) =>
          SortKey::Int(a, valid, descending, nulls_last)
        @column.ColumnData::F64(a) =>
          SortKey::Float(a, valid, descending, nulls_last)
        @column.ColumnData::Bool(a) =>
          SortKey::Bool(a, valid, descending, nulls_last)
        @column.ColumnData::Utf8(a) =>
          // The view-array stays zero-copy: comparisons run on the 16-byte
          // cells (prefix first), never on a decoded String array.
          SortKey::String(a, valid, descending, nulls_last)
        @column.ColumnData::Dec(a) =>
          SortKey::Dec(a, valid, descending, nulls_last)
        // A nested column has no one typed buffer to compare out of: its key
        // is the column's whole cells, ordered by the one total order the
        // extremum reducers read too (`cmp_scalar_total`).
        @column.ColumnData::List(_) | @column.ColumnData::Struct(_) =>
          SortKey::Nested(self.to_scalars(), valid, descending, nulls_last)
      }
  }
}

///|
#coverage.skip
/// The `SortKey` over a dictionary's own value set (all valid, ascending).
/// A dictionary value set is flat by construction; the nested arm only
/// completes the match.
fn dictionary_sort_key(
  d : @column.DictionaryColumn,
  valid : @buffer.Bitmap,
) -> SortKey {
  match d.dictionary_data() {
    @column.ColumnData::I64(a) => SortKey::Int(a, valid, false, true)
    @column.ColumnData::F64(a) => SortKey::Float(a, valid, false, true)
    @column.ColumnData::Bool(a) => SortKey::Bool(a, valid, false, true)
    @column.ColumnData::Utf8(a) => SortKey::String(a, valid, false, true)
    @column.ColumnData::Dec(a) => SortKey::Dec(a, valid, false, true)
    @column.ColumnData::List(_) | @column.ColumnData::Struct(_) => {
      let empty : Array[@types.Scalar] = []
      SortKey::Nested(empty, valid, false, true)
    }
  }
}

///|
/// Sort the small value set once and invert the permutation into a dense
/// ascending rank per code; equal dictionary values share a rank so rows of
/// duplicate entries still tie and keep input order.
fn dictionary_rank_of_codes(d : @column.DictionaryColumn) -> Array[Int32] {
  let k = d.dictionary_len()
  if k == 0 {
    return []
  }
  let key = dictionary_sort_key(d, @buffer.Bitmap::all_valid(k))
  let perm : Array[Int32] = match key {
    Int(data, valid, _, _) => @order.sort_i64_indices(data, valid, false, true)
    Float(data, valid, _, _) =>
      @order.sort_f64_indices(data, valid, false, true)
    Bool(data, valid, _, _) =>
      @order.sort_bool_indices(data, valid, false, true)
    String(_, _, _, _)
    | Dec(_, _, _, _)
    | Nested(_, _, _, _)
    | Dictionary(_, _, _, _, _) =>
      @order.stable_mergesort_indices(k, (i, j) => key.compare_one_key(i, j))
  }
  let rank = Array::make(k, 0)
  let mut r = -1
  for pos in 0..<k {
    let code = perm[pos]
    if pos == 0 || key.compare_one_key(perm[pos - 1], code) != 0 {
      r = r + 1
    }
    rank.unsafe_set(code, r)
  }
  rank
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
  Int(ArrayView[Int64], @buffer.Bitmap, Bool, Bool)
  Float(ArrayView[Double], @buffer.Bitmap, Bool, Bool)
  Bool(ArrayView[Bool], @buffer.Bitmap, Bool, Bool)
  String(@buffer.StringViewArray, @buffer.Bitmap, Bool, Bool)
  Dec(ArrayView[@types.Dec128], @buffer.Bitmap, Bool, Bool)
  Nested(Array[@types.Scalar], @buffer.Bitmap, Bool, Bool)
  // Dictionary-backed key: row codes plus each code's dense ascending rank
  // in the value set; comparisons order ranks, never expanded values.
  Dictionary(ArrayView[Int32], ArrayView[Int32], @buffer.Bitmap, Bool, Bool)
}

///|
/// Single-key comparison. The validity bitmap decides "missing"; missingness
/// combines with `nulls_last` to place missing cells, and only non-missing
/// pairs reach the value comparison + `descending` flip. A `Float` `NaN` is
/// not missing: it reaches the value comparison, where the IEEE total order
/// places it past every other value.
fn SortKey::compare_one_key(self : SortKey, i : Int32, j : Int32) -> Int32 {
  match self {
    Int(data, valid, descending, nulls_last) => {
      // `missing` was materialised over `[0, n)`; `i`, `j` come from the
      // `[0, n)` permutation, so the index is in-bounds (like `data[i]`).
      let mi = !@buffer.Bitmap::is_valid_total(valid, i)
      let mj = !@buffer.Bitmap::is_valid_total(valid, j)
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
    Float(data, valid, descending, nulls_last) => {
      let mi = !@buffer.Bitmap::is_valid_total(valid, i)
      let mj = !@buffer.Bitmap::is_valid_total(valid, j)
      compare_with_missing(mi, mj, nulls_last, descending, fn() {
        // The total order places `NaN` past every other value, so it trails
        // an ascending sort and leads a descending one — a value, ordered,
        // never re-routed through the missing-placement rule. The
        // `descending` flip is `compare_with_missing`'s, as for every arm.
        @numeric.cmp_double_total(data[i], data[j])
      })
    }
    Dec(data, valid, descending, nulls_last) => {
      let mi = !@buffer.Bitmap::is_valid_total(valid, i)
      let mj = !@buffer.Bitmap::is_valid_total(valid, j)
      compare_with_missing(mi, mj, nulls_last, descending, fn() {
        // The decimal total order — the Float arm's own shape: NaN past
        // everything (one bucket), −0 and +0 equal, magnitudes ascending.
        data[i].cmp_total(data[j])
      })
    }
    Bool(data, valid, descending, nulls_last) => {
      let mi = !@buffer.Bitmap::is_valid_total(valid, i)
      let mj = !@buffer.Bitmap::is_valid_total(valid, j)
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
    String(data, valid, descending, nulls_last) => {
      let mi = !@buffer.Bitmap::is_valid_total(valid, i)
      let mj = !@buffer.Bitmap::is_valid_total(valid, j)
      compare_with_missing(mi, mj, nulls_last, descending, fn() {
        data.cell_cmp(i, data, j)
      })
    }
    Dictionary(codes, rank, valid, descending, nulls_last) => {
      let mi = !@buffer.Bitmap::is_valid_total(valid, i)
      let mj = !@buffer.Bitmap::is_valid_total(valid, j)
      compare_with_missing(mi, mj, nulls_last, descending, fn() {
        let a = rank[codes[i]]
        let b = rank[codes[j]]
        if a < b {
          -1
        } else if a > b {
          1
        } else {
          0
        }
      })
    }
    Nested(data, valid, descending, nulls_last) => {
      let mi = !@buffer.Bitmap::is_valid_total(valid, i)
      let mj = !@buffer.Bitmap::is_valid_total(valid, j)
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
/// Whether a key is one the multi-key radix passes order: a fixed-width
/// buffer (or a dictionary's dense code rank) with a 64-bit order key.
fn SortKey::radix_sortable(self : SortKey) -> Bool {
  match self {
    Int(_, _, _, _)
    | Float(_, _, _, _)
    | Bool(_, _, _, _)
    | Dictionary(_, _, _, _, _) => true
    String(_, _, _, _) | Dec(_, _, _, _) | Nested(_, _, _, _) => false
  }
}

///|
/// One stable pass of the multi-key radix sort over `order`: `Some` for a
/// fixed-width key, `None` for the keys only the comparator sort orders.
fn sort_order_by_radix_key(
  order : Array[Int32],
  key : SortKey,
) -> Array[Int32]? {
  match key {
    Int(data, valid, descending, nulls_last) =>
      Some(
        @order.sort_order_i64_indices(
          order, data, valid, descending, nulls_last,
        ),
      )
    Float(data, valid, descending, nulls_last) =>
      Some(
        @order.sort_order_f64_indices(
          order, data, valid, descending, nulls_last,
        ),
      )
    Bool(data, valid, descending, nulls_last) =>
      Some(
        @order.sort_order_bool_indices(
          order, data, valid, descending, nulls_last,
        ),
      )
    Dictionary(codes, rank, valid, descending, nulls_last) =>
      Some(
        @order.sort_order_dictionary_indices(
          order, codes, rank, valid, descending, nulls_last,
        ),
      )
    String(_, _, _, _) | Dec(_, _, _, _) | Nested(_, _, _, _) => None
  }
}

///|
/// The row permutation for one or more resolved sort keys. A single
/// `Int` / `Float` / `Bool` key runs the typed radix/insertion permutation
/// directly from its buffer; a multi-key list whose keys all have a 64-bit
/// order key runs one stable pass per key, from the last key to the first
/// (the same insertion/radix core each pass); every other shape (one
/// String / Decimal / nested key, or a key list naming one) falls back to
/// the stable merge sort over `compare_one_key`.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn sort_keys_permutation(keys : Array[SortKey], n : Int32) -> Array[Int32] {
  if keys.length() == 1 {
    match keys[0] {
      Int(data, valid, descending, nulls_last) =>
        @order.sort_i64_indices(data, valid, descending, nulls_last)
      Float(data, valid, descending, nulls_last) =>
        @order.sort_f64_indices(data, valid, descending, nulls_last)
      Bool(data, valid, descending, nulls_last) =>
        @order.sort_bool_indices(data, valid, descending, nulls_last)
      Dictionary(codes, rank, valid, descending, nulls_last) =>
        @order.sort_dictionary_indices(
          codes, rank, valid, descending, nulls_last,
        )
      String(_, _, _, _) | Dec(_, _, _, _) | Nested(_, _, _, _) =>
        @order.stable_mergesort_indices(n, (i, j) => {
          keys[0].compare_one_key(i, j)
        })
    }
  } else if keys.all(key => key.radix_sortable()) {
    let mut order : Array[Int32] = Array::makei(n, i => i)
    for k = keys.length() - 1; k >= 0; k = k - 1 {
      order = sort_order_by_radix_key(order, keys[k]).unwrap_or(order)
    }
    order
  } else {
    @order.stable_mergesort_indices(n, (i, j) => {
      for k in 0..<keys.length() {
        let c = keys[k].compare_one_key(i, j)
        if c != 0 {
          return c
        }
      }
      0
    })
  }
}

///|
/// The single-key top-k comparator for an `Int64`-backed key, inline over
/// the buffer and validity bitmap (null placement first, then direction).
fn cmp_i64_top(
  data : ArrayView[Int64],
  valid : @buffer.Bitmap,
  descending : Bool,
  nulls_last : Bool,
  i : Int32,
  j : Int32,
) -> Int32 {
  let mi = !@buffer.Bitmap::is_valid_total(valid, i)
  let mj = !@buffer.Bitmap::is_valid_total(valid, j)
  if mi {
    if mj {
      0
    } else if nulls_last {
      1
    } else {
      -1
    }
  } else if mj {
    if nulls_last {
      -1
    } else {
      1
    }
  } else {
    let a = data.unsafe_get(i)
    let b = data.unsafe_get(j)
    let raw = if a < b { -1 } else if a > b { 1 } else { 0 }
    if descending {
      -raw
    } else {
      raw
    }
  }
}

///|
fn cmp_f64_top(
  data : ArrayView[Double],
  valid : @buffer.Bitmap,
  descending : Bool,
  nulls_last : Bool,
  i : Int32,
  j : Int32,
) -> Int32 {
  let mi = !@buffer.Bitmap::is_valid_total(valid, i)
  let mj = !@buffer.Bitmap::is_valid_total(valid, j)
  if mi {
    if mj {
      0
    } else if nulls_last {
      1
    } else {
      -1
    }
  } else if mj {
    if nulls_last {
      -1
    } else {
      1
    }
  } else {
    let raw = @numeric.cmp_double_total(data.unsafe_get(i), data.unsafe_get(j))
    if descending {
      -raw
    } else {
      raw
    }
  }
}

///|
fn cmp_bool_top(
  data : ArrayView[Bool],
  valid : @buffer.Bitmap,
  descending : Bool,
  nulls_last : Bool,
  i : Int32,
  j : Int32,
) -> Int32 {
  let mi = !@buffer.Bitmap::is_valid_total(valid, i)
  let mj = !@buffer.Bitmap::is_valid_total(valid, j)
  if mi {
    if mj {
      0
    } else if nulls_last {
      1
    } else {
      -1
    }
  } else if mj {
    if nulls_last {
      -1
    } else {
      1
    }
  } else {
    let a = data.unsafe_get(i)
    let b = data.unsafe_get(j)
    let raw = if !a && b { -1 } else if a && !b { 1 } else { 0 }
    if descending {
      -raw
    } else {
      raw
    }
  }
}

///|
/// The first `k` row indices of the stable multi-key order: an `O(n log k)`
/// bounded max-heap selection with input-index ties (equal to the prefix of
/// `sort_keys_permutation`), falling back to the full permutation once
/// `k >= n` and answering empty for `k <= 0`.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn sort_keys_top_k(
  keys : Array[SortKey],
  n : Int32,
  k : Int32,
) -> Array[Int32] {
  if k <= 0 || n <= 0 {
    return []
  }
  if k >= n {
    return sort_keys_permutation(keys, n)
  }
  if keys.length() == 1 {
    match keys[0] {
      Int(data, valid, descending, nulls_last) =>
        return @order.stable_top_k_indices(n, k, (i, j) => {
          cmp_i64_top(data, valid, descending, nulls_last, i, j)
        })
      Float(data, valid, descending, nulls_last) =>
        return @order.stable_top_k_indices(n, k, (i, j) => {
          cmp_f64_top(data, valid, descending, nulls_last, i, j)
        })
      Bool(data, valid, descending, nulls_last) =>
        return @order.stable_top_k_indices(n, k, (i, j) => {
          cmp_bool_top(data, valid, descending, nulls_last, i, j)
        })
      String(_, _, _, _)
      | Dec(_, _, _, _)
      | Nested(_, _, _, _)
      | Dictionary(_, _, _, _, _) => ()
    }
  }
  @order.stable_top_k_indices(n, k, (i, j) => {
    for key_idx in 0..<keys.length() {
      let c = keys[key_idx].compare_one_key(i, j)
      if c != 0 {
        return c
      }
    }
    0
  })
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
  let perm = sort_keys_permutation([key], self.len())
  self.gather_series(perm)
}
